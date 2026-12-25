//! High-concurrency sharded in-process cache with O(1) sampled LRU/TTL eviction,
//! built-in Singleflight (anti-stampede), negative caching (anti-penetration),
//! TTL jitter (anti-avalanche), and multi-tenant namespace isolation (`TenantCache`).
//!
//! Designed for multi-core request paths where a single global mutex (`Lru.Cache`)
//! or an O(N) full-table eviction scan (`CacheManager`) becomes a bottleneck.
//! Every `get` returns an owned copy allocated with the caller's allocator (e.g.
//! request arena), eliminating dangling-pointer hazards after lock release.

const std = @import("std");
const Time = @import("../core/Time.zig");

pub const default_shard_count: usize = 32;
const eviction_sample_size: usize = 8;

pub const Config = struct {
    /// Approximate total entry budget across all shards (`0` disables storing).
    max_entries: usize = 16_384,
    /// Default positive TTL in milliseconds (`0` = no expiration).
    default_ttl_ms: i64 = 60_000,
    /// Default negative-entry (not-found tombstone) TTL in milliseconds.
    default_negative_ttl_ms: i64 = 5_000,
    /// Optional TTL jitter percentage (`0..=50`). Spreads expiry across
    /// `[ttl_ms, ttl_ms + ttl_ms * jitter_pct / 100]` to prevent synchronized expiry.
    jitter_pct: u8 = 0,
};

pub const LoadOptions = struct {
    /// Override positive TTL in milliseconds (`null` = use `Config.default_ttl_ms`).
    ttl_ms: ?i64 = null,
    /// Negative cache TTL in milliseconds when the loader returns `null`
    /// (`0` disables negative caching; `null` uses `Config.default_negative_ttl_ms`).
    negative_ttl_ms: ?i64 = null,
};

pub const LookupResult = union(enum) {
    miss,
    negative,
    hit: []u8,
};

pub const Stats = struct {
    entries: usize,
    hits: u64,
    misses: u64,
    negative_hits: u64,
    evictions: u64,
    singleflight_shared: u64,
};

pub const ShardedCache = ShardedCacheN(default_shard_count);

pub fn ShardedCacheN(comptime shard_count: usize) type {
    comptime {
        if (shard_count == 0 or (shard_count & (shard_count - 1)) != 0) {
            @compileError("ShardedCacheN shard_count must be a non-zero power of two");
        }
    }

    return struct {
        const Self = @This();

        const Entry = struct {
            value: ?[]u8,
            expires_at_ms: i64,
            lru_tick: u64,
            is_negative: bool,
        };

        const Flight = struct {
            ref_count: usize = 1,
            done: bool = false,
            result: ?[]u8 = null,
            is_negative: bool = false,
            err: ?anyerror = null,
        };

        const Shard = struct {
            mu: std.Io.Mutex align(64) = .init,
            entries: std.StringHashMap(Entry),
            lru_clock: u64 = 0,
            evict_cursor: usize = 0,
            max_entries: usize,

            flight_mu: std.Io.Mutex = .init,
            flight_cond: std.Io.Condition = .init,
            in_flight: std.StringHashMap(*Flight),

            fn init(allocator: std.mem.Allocator, max_entries: usize) Shard {
                return .{
                    .entries = std.StringHashMap(Entry).init(allocator),
                    .max_entries = max_entries,
                    .in_flight = std.StringHashMap(*Flight).init(allocator),
                };
            }

            fn deinit(self: *Shard, allocator: std.mem.Allocator, io: std.Io) void {
                self.mu.lockUncancelable(io);
                var it = self.entries.iterator();
                while (it.next()) |e| {
                    allocator.free(e.key_ptr.*);
                    if (e.value_ptr.value) |v| allocator.free(v);
                }
                self.entries.deinit();
                self.mu.unlock(io);

                self.flight_mu.lockUncancelable(io);
                var fit = self.in_flight.iterator();
                while (fit.next()) |fe| {
                    allocator.free(fe.key_ptr.*);
                    const fl = fe.value_ptr.*;
                    if (fl.result) |r| allocator.free(r);
                    allocator.destroy(fl);
                }
                self.in_flight.deinit();
                self.flight_mu.unlock(io);
            }

            fn evictSampledLocked(self: *Shard, allocator: std.mem.Allocator, now_ms: i64) bool {
                const n = self.entries.count();
                if (self.max_entries == 0 or n < self.max_entries) return false;

                const skip = if (n > 0) self.evict_cursor % n else 0;
                self.evict_cursor +%= eviction_sample_size;

                var victim_key: ?[]const u8 = null;
                var min_tick: u64 = std.math.maxInt(u64);
                var seen: usize = 0;
                var checked: usize = 0;

                var it = self.entries.iterator();
                while (it.next()) |e| {
                    if (seen < skip) {
                        seen += 1;
                        continue;
                    }
                    checked += 1;
                    if (e.value_ptr.expires_at_ms != std.math.maxInt(i64) and now_ms > e.value_ptr.expires_at_ms) {
                        victim_key = e.key_ptr.*;
                        break;
                    }
                    if (e.value_ptr.lru_tick < min_tick) {
                        min_tick = e.value_ptr.lru_tick;
                        victim_key = e.key_ptr.*;
                    }
                    if (checked >= eviction_sample_size) break;
                }

                // Wrap-around fallback if skip landed near the end of iteration.
                if (victim_key == null) {
                    var wrap_it = self.entries.iterator();
                    while (wrap_it.next()) |e| {
                        if (e.value_ptr.expires_at_ms != std.math.maxInt(i64) and now_ms > e.value_ptr.expires_at_ms) {
                            victim_key = e.key_ptr.*;
                            break;
                        }
                        if (e.value_ptr.lru_tick < min_tick) {
                            min_tick = e.value_ptr.lru_tick;
                            victim_key = e.key_ptr.*;
                        }
                        checked += 1;
                        if (checked >= eviction_sample_size) break;
                    }
                }

                if (victim_key) |vk| {
                    if (self.entries.fetchRemove(vk)) |removed| {
                        allocator.free(removed.key);
                        if (removed.value.value) |v| allocator.free(v);
                        return true;
                    }
                }
                return false;
            }
        };

        allocator: std.mem.Allocator,
        io: std.Io,
        config: Config,
        shards: [shard_count]Shard,
        hits: std.atomic.Value(u64) = .init(0),
        misses: std.atomic.Value(u64) = .init(0),
        negative_hits: std.atomic.Value(u64) = .init(0),
        evictions: std.atomic.Value(u64) = .init(0),
        singleflight_shared: std.atomic.Value(u64) = .init(0),
        jitter_seq: std.atomic.Value(u64) = .init(1),

        pub fn init(allocator: std.mem.Allocator, io: std.Io, config: Config) Self {
            const per_shard: usize = if (config.max_entries == 0)
                0
            else
                @max(@as(usize, 1), (config.max_entries +| (shard_count - 1)) / shard_count);

            var self = Self{
                .allocator = allocator,
                .io = io,
                .config = config,
                .shards = undefined,
            };
            for (&self.shards) |*s| {
                s.* = Shard.init(allocator, per_shard);
            }
            return self;
        }

        pub fn deinit(self: *Self) void {
            for (&self.shards) |*s| {
                s.deinit(self.allocator, self.io);
            }
            self.* = undefined;
        }

        fn shardIndex(key: []const u8) usize {
            return @as(usize, @truncate(std.hash.Wyhash.hash(0, key))) & (shard_count - 1);
        }

        fn computeExpiryMs(self: *Self, key: []const u8, ttl_ms: i64) i64 {
            if (ttl_ms == 0) return std.math.maxInt(i64);
            const now_ms = Time.monotonicNowMilliseconds();
            if (ttl_ms < 0) return now_ms +| ttl_ms;

            const pct: u8 = @min(self.config.jitter_pct, 50);
            if (pct == 0) return now_ms +| ttl_ms;

            const max_extra: u64 = (@as(u64, @intCast(ttl_ms)) * @as(u64, pct)) / 100;
            if (max_extra == 0) return now_ms +| ttl_ms;

            // Deterministic SplitMix64 hash over key + atomic counter for non-security TTL spreading.
            const seq = self.jitter_seq.fetchAdd(1, .monotonic);
            var z = std.hash.Wyhash.hash(seq, key) ^ @as(u64, @bitCast(now_ms));
            z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
            z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
            z = z ^ (z >> 31);
            const extra: i64 = @intCast(z % (max_extra + 1));
            return now_ms +| ttl_ms +| extra;
        }

        /// Lookup key, distinguishing `.miss`, `.negative` (cached not-found), and `.hit`.
        /// On `.hit`, caller owns the returned slice (allocated from `out_allocator`).
        pub fn getLookup(self: *Self, out_allocator: std.mem.Allocator, key: []const u8) !LookupResult {
            const shard = &self.shards[shardIndex(key)];
            shard.mu.lockUncancelable(self.io);
            defer shard.mu.unlock(self.io);

            const entry = shard.entries.getEntry(key) orelse {
                _ = self.misses.fetchAdd(1, .monotonic);
                return .miss;
            };

            const now_ms = Time.monotonicNowMilliseconds();
            if (entry.value_ptr.expires_at_ms != std.math.maxInt(i64) and now_ms > entry.value_ptr.expires_at_ms) {
                const k = entry.key_ptr.*;
                const v = entry.value_ptr.value;
                _ = shard.entries.removeByPtr(entry.key_ptr);
                self.allocator.free(k);
                if (v) |bytes| self.allocator.free(bytes);
                _ = self.misses.fetchAdd(1, .monotonic);
                return .miss;
            }

            shard.lru_clock +|= 1;
            entry.value_ptr.lru_tick = shard.lru_clock;

            if (entry.value_ptr.is_negative) {
                _ = self.negative_hits.fetchAdd(1, .monotonic);
                return .negative;
            }

            const bytes = entry.value_ptr.value orelse {
                _ = self.negative_hits.fetchAdd(1, .monotonic);
                return .negative;
            };
            const copy = try out_allocator.dupe(u8, bytes);
            _ = self.hits.fetchAdd(1, .monotonic);
            return .{ .hit = copy };
        }

        /// Convenience lookup returning owned copy on hit, or `null` on miss / negative hit.
        pub fn get(self: *Self, out_allocator: std.mem.Allocator, key: []const u8) !?[]u8 {
            return switch (try self.getLookup(out_allocator, key)) {
                .hit => |bytes| bytes,
                .miss, .negative => null,
            };
        }

        /// Store a positive value with optional TTL override (`null` = `Config.default_ttl_ms`).
        pub fn set(self: *Self, key: []const u8, value: []const u8, ttl_ms_override: ?i64) !void {
            if (self.config.max_entries == 0) return;
            const ttl_ms = ttl_ms_override orelse self.config.default_ttl_ms;
            const expires_at = self.computeExpiryMs(key, ttl_ms);
            const now_ms = Time.monotonicNowMilliseconds();

            const val_copy = try self.allocator.dupe(u8, value);
            errdefer self.allocator.free(val_copy);

            const shard = &self.shards[shardIndex(key)];
            shard.mu.lockUncancelable(self.io);
            defer shard.mu.unlock(self.io);

            if (shard.entries.getPtr(key)) |existing| {
                if (existing.value) |old| self.allocator.free(old);
                shard.lru_clock +|= 1;
                existing.* = .{
                    .value = val_copy,
                    .expires_at_ms = expires_at,
                    .lru_tick = shard.lru_clock,
                    .is_negative = false,
                };
                return;
            }

            if (shard.evictSampledLocked(self.allocator, now_ms)) {
                _ = self.evictions.fetchAdd(1, .monotonic);
            }

            const key_copy = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(key_copy);

            shard.lru_clock +|= 1;
            try shard.entries.put(key_copy, .{
                .value = val_copy,
                .expires_at_ms = expires_at,
                .lru_tick = shard.lru_clock,
                .is_negative = false,
            });
        }

        /// Store a short-lived negative tombstone ("not found") to defend against cache penetration.
        pub fn setNegative(self: *Self, key: []const u8, ttl_ms_override: ?i64) !void {
            if (self.config.max_entries == 0) return;
            const ttl_ms = ttl_ms_override orelse self.config.default_negative_ttl_ms;
            if (ttl_ms <= 0) return;
            const expires_at = self.computeExpiryMs(key, ttl_ms);
            const now_ms = Time.monotonicNowMilliseconds();

            const shard = &self.shards[shardIndex(key)];
            shard.mu.lockUncancelable(self.io);
            defer shard.mu.unlock(self.io);

            if (shard.entries.getPtr(key)) |existing| {
                if (existing.value) |old| self.allocator.free(old);
                shard.lru_clock +|= 1;
                existing.* = .{
                    .value = null,
                    .expires_at_ms = expires_at,
                    .lru_tick = shard.lru_clock,
                    .is_negative = true,
                };
                return;
            }

            if (shard.evictSampledLocked(self.allocator, now_ms)) {
                _ = self.evictions.fetchAdd(1, .monotonic);
            }

            const key_copy = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(key_copy);

            shard.lru_clock +|= 1;
            try shard.entries.put(key_copy, .{
                .value = null,
                .expires_at_ms = expires_at,
                .lru_tick = shard.lru_clock,
                .is_negative = true,
            });
        }

        /// Delete a single key.
        pub fn del(self: *Self, key: []const u8) bool {
            const shard = &self.shards[shardIndex(key)];
            shard.mu.lockUncancelable(self.io);
            defer shard.mu.unlock(self.io);

            const removed = shard.entries.fetchRemove(key) orelse return false;
            self.allocator.free(removed.key);
            if (removed.value.value) |v| self.allocator.free(v);
            return true;
        }

        /// Delete all entries whose keys start with `prefix` across every shard.
        /// Returns the number of entries removed.
        pub fn delByPrefix(self: *Self, prefix: []const u8) usize {
            var removed_total: usize = 0;
            for (&self.shards) |*shard| {
                shard.mu.lockUncancelable(self.io);
                defer shard.mu.unlock(self.io);

                // Collect matching keys before removal to avoid mutating during iteration.
                var to_remove = std.ArrayList([]const u8).empty;
                defer to_remove.deinit(self.allocator);

                var it = shard.entries.keyIterator();
                while (it.next()) |kp| {
                    if (std.mem.startsWith(u8, kp.*, prefix)) {
                        to_remove.append(self.allocator, kp.*) catch break;
                    }
                }
                for (to_remove.items) |k| {
                    if (shard.entries.fetchRemove(k)) |removed| {
                        self.allocator.free(removed.key);
                        if (removed.value.value) |v| self.allocator.free(v);
                        removed_total += 1;
                    }
                }
            }
            return removed_total;
        }

        /// Clear every shard.
        pub fn clear(self: *Self) void {
            for (&self.shards) |*shard| {
                shard.mu.lockUncancelable(self.io);
                var it = shard.entries.iterator();
                while (it.next()) |e| {
                    self.allocator.free(e.key_ptr.*);
                    if (e.value_ptr.value) |v| self.allocator.free(v);
                }
                shard.entries.clearRetainingCapacity();
                shard.mu.unlock(self.io);
            }
        }

        /// Singleflight read-through loader:
        /// - Returns immediately on cache hit or cached negative tombstone.
        /// - On miss, coalesces concurrent callers for the same `key` so `loader`
        ///   runs **once** (outside all locks) and every waiter receives a copy of the result.
        ///
        /// `loader` signature: `fn (ctx: Ctx, allocator: std.mem.Allocator, key: []const u8) anyerror!?[]u8`
        /// The returned `[]u8` (if non-null) is owned by `allocator` (`self.allocator`) and freed
        /// automatically by `getOrLoad`. Caller owns the returned `?[]u8` allocated via `out_allocator`.
        pub fn getOrLoad(
            self: *Self,
            out_allocator: std.mem.Allocator,
            key: []const u8,
            ctx: anytype,
            comptime loader: fn (@TypeOf(ctx), std.mem.Allocator, []const u8) anyerror!?[]u8,
            opts: LoadOptions,
        ) anyerror!?[]u8 {
            // Fast path: check cache first.
            switch (try self.getLookup(out_allocator, key)) {
                .hit => |bytes| return bytes,
                .negative => return null,
                .miss => {},
            }

            const shard = &self.shards[shardIndex(key)];

            // Join an existing in-flight load, or register ourselves as the leader.
            shard.flight_mu.lockUncancelable(self.io);
            if (shard.in_flight.get(key)) |existing| {
                existing.ref_count += 1;
                _ = self.singleflight_shared.fetchAdd(1, .monotonic);
                while (!existing.done) {
                    shard.flight_cond.waitUncancelable(self.io, &shard.flight_mu);
                }
                shard.flight_mu.unlock(self.io);

                // `existing` is immutable while our ref_count >= 1; clone outside the lock.
                defer self.releaseFlight(shard, existing);
                if (existing.err) |e| return e;
                if (existing.is_negative) return null;
                if (existing.result) |bytes| return try out_allocator.dupe(u8, bytes);
                return null;
            }

            // Become leader.
            const flight = self.allocator.create(Flight) catch |err| {
                shard.flight_mu.unlock(self.io);
                return err;
            };
            flight.* = .{};
            const key_copy = self.allocator.dupe(u8, key) catch |err| {
                self.allocator.destroy(flight);
                shard.flight_mu.unlock(self.io);
                return err;
            };
            shard.in_flight.put(key_copy, flight) catch |err| {
                self.allocator.free(key_copy);
                self.allocator.destroy(flight);
                shard.flight_mu.unlock(self.io);
                return err;
            };
            shard.flight_mu.unlock(self.io);

            // Run the user loader OUTSIDE any lock so slow DB/RPC calls never block other keys.
            var loaded: ?[]u8 = null;
            var load_err: ?anyerror = null;
            var is_neg = false;

            if (loader(ctx, self.allocator, key)) |maybe_val| {
                if (maybe_val) |val| {
                    loaded = val;
                    self.set(key, val, opts.ttl_ms) catch |set_err| {
                        std.log.warn("[ShardedCache] cache backfill failed: {s}", .{@errorName(set_err)});
                    };
                } else {
                    is_neg = true;
                    const neg_ttl = opts.negative_ttl_ms orelse self.config.default_negative_ttl_ms;
                    if (neg_ttl > 0) {
                        self.setNegative(key, neg_ttl) catch |set_err| {
                            std.log.warn("[ShardedCache] negative cache backfill failed: {s}", .{@errorName(set_err)});
                        };
                    }
                }
            } else |err| {
                load_err = err;
            }

            // Publish result to waiters and detach from `in_flight`.
            shard.flight_mu.lockUncancelable(self.io);
            flight.result = loaded;
            flight.is_negative = is_neg;
            flight.err = load_err;
            flight.done = true;
            if (shard.in_flight.fetchRemove(key)) |removed| {
                self.allocator.free(removed.key);
            }
            shard.flight_cond.broadcast(self.io);
            shard.flight_mu.unlock(self.io);

            defer self.releaseFlight(shard, flight);
            if (load_err) |e| return e;
            if (is_neg) return null;
            if (loaded) |bytes| return try out_allocator.dupe(u8, bytes);
            return null;
        }

        fn releaseFlight(self: *Self, shard: *Shard, flight: *Flight) void {
            shard.flight_mu.lockUncancelable(self.io);
            flight.ref_count -= 1;
            const last = (flight.ref_count == 0);
            shard.flight_mu.unlock(self.io);
            if (last) {
                if (flight.result) |bytes| self.allocator.free(bytes);
                self.allocator.destroy(flight);
            }
        }

        pub fn stats(self: *Self) Stats {
            var total_entries: usize = 0;
            for (&self.shards) |*shard| {
                shard.mu.lockUncancelable(self.io);
                total_entries += shard.entries.count();
                shard.mu.unlock(self.io);
            }
            return .{
                .entries = total_entries,
                .hits = self.hits.load(.monotonic),
                .misses = self.misses.load(.monotonic),
                .negative_hits = self.negative_hits.load(.monotonic),
                .evictions = self.evictions.load(.monotonic),
                .singleflight_shared = self.singleflight_shared.load(.monotonic),
            };
        }
    };
}

/// Multi-tenant namespace wrapper over `ShardedCache`.
/// Enforces a validated `tenant_id` on every operation and automatically prefixes
/// keys with `t:<tenant_id>:<key>`, preventing cross-tenant cache key collisions.
pub const TenantCache = struct {
    cache: *ShardedCache,

    pub const Error = error{
        InvalidTenantId,
    };

    pub fn init(cache: *ShardedCache) TenantCache {
        return .{ .cache = cache };
    }

    fn validateTenantId(tenant_id: []const u8) Error!void {
        if (tenant_id.len == 0) return error.InvalidTenantId;
        for (tenant_id) |c| {
            if (c == ':' or c == 0 or c == '\r' or c == '\n') return error.InvalidTenantId;
        }
    }

    const KeyBuf = struct {
        stack: [256]u8 = undefined,
        heap: ?[]u8 = null,
        slice: []const u8 = "",

        fn deinit(self: *KeyBuf, allocator: std.mem.Allocator) void {
            if (self.heap) |h| allocator.free(h);
        }
    };

    fn formatKey(self: *const TenantCache, buf: *KeyBuf, tenant_id: []const u8, key: []const u8) ![]const u8 {
        try validateTenantId(tenant_id);
        const total = std.math.add(usize, 3, std.math.add(usize, tenant_id.len, key.len) catch return error.OutOfMemory) catch return error.OutOfMemory;
        if (total <= buf.stack.len) {
            const out = std.fmt.bufPrint(&buf.stack, "t:{s}:{s}", .{ tenant_id, key }) catch return error.OutOfMemory;
            buf.slice = out;
            return out;
        }
        const owned = try self.cache.allocator.print("t:{s}:{s}", .{ tenant_id, key });
        buf.heap = owned;
        buf.slice = owned;
        return owned;
    }

    pub fn get(self: *const TenantCache, out_allocator: std.mem.Allocator, tenant_id: []const u8, key: []const u8) !?[]u8 {
        var kb = KeyBuf{};
        defer kb.deinit(self.cache.allocator);
        const scoped = try self.formatKey(&kb, tenant_id, key);
        return self.cache.get(out_allocator, scoped);
    }

    pub fn getLookup(self: *const TenantCache, out_allocator: std.mem.Allocator, tenant_id: []const u8, key: []const u8) !LookupResult {
        var kb = KeyBuf{};
        defer kb.deinit(self.cache.allocator);
        const scoped = try self.formatKey(&kb, tenant_id, key);
        return self.cache.getLookup(out_allocator, scoped);
    }

    pub fn set(self: *const TenantCache, tenant_id: []const u8, key: []const u8, value: []const u8, ttl_ms: ?i64) !void {
        var kb = KeyBuf{};
        defer kb.deinit(self.cache.allocator);
        const scoped = try self.formatKey(&kb, tenant_id, key);
        return self.cache.set(scoped, value, ttl_ms);
    }

    pub fn setNegative(self: *const TenantCache, tenant_id: []const u8, key: []const u8, ttl_ms: ?i64) !void {
        var kb = KeyBuf{};
        defer kb.deinit(self.cache.allocator);
        const scoped = try self.formatKey(&kb, tenant_id, key);
        return self.cache.setNegative(scoped, ttl_ms);
    }

    pub fn del(self: *const TenantCache, tenant_id: []const u8, key: []const u8) !bool {
        var kb = KeyBuf{};
        defer kb.deinit(self.cache.allocator);
        const scoped = try self.formatKey(&kb, tenant_id, key);
        return self.cache.del(scoped);
    }

    pub fn getOrLoad(
        self: *const TenantCache,
        out_allocator: std.mem.Allocator,
        tenant_id: []const u8,
        key: []const u8,
        ctx: anytype,
        comptime loader: fn (@TypeOf(ctx), std.mem.Allocator, []const u8) anyerror!?[]u8,
        opts: LoadOptions,
    ) anyerror!?[]u8 {
        var kb = KeyBuf{};
        defer kb.deinit(self.cache.allocator);
        const scoped = try self.formatKey(&kb, tenant_id, key);

        // Pass the unscoped logical key to the caller's loader so business code stays clean.
        const Wrapper = struct {
            inner_ctx: @TypeOf(ctx),
            raw_key: []const u8,

            fn run(w: @This(), alloc: std.mem.Allocator, _: []const u8) anyerror!?[]u8 {
                return loader(w.inner_ctx, alloc, w.raw_key);
            }
        };
        return self.cache.getOrLoad(out_allocator, scoped, Wrapper{
            .inner_ctx = ctx,
            .raw_key = key,
        }, Wrapper.run, opts);
    }

    /// Purge all cached entries belonging to `tenant_id`.
    pub fn invalidateTenant(self: *const TenantCache, tenant_id: []const u8) !usize {
        try validateTenantId(tenant_id);
        var kb = KeyBuf{};
        defer kb.deinit(self.cache.allocator);
        const prefix = try self.formatKey(&kb, tenant_id, "");
        return self.cache.delByPrefix(prefix);
    }
};

// ─────────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────────

test "ShardedCache basic set/get/del/ttl and bounded sampled eviction" {
    const allocator = std.testing.allocator;
    var cache = ShardedCacheN(4).init(allocator, std.testing.io, .{
        .max_entries = 16, // 4 per shard
        .default_ttl_ms = 5_000,
        .jitter_pct = 20,
    });
    defer cache.deinit();

    try cache.set("k1", "v1", null);
    const hit = (try cache.get(allocator, "k1")).?;
    defer allocator.free(hit);
    try std.testing.expectEqualStrings("v1", hit);

    // Overwrite frees old value cleanly.
    try cache.set("k1", "v1-new", null);
    const hit2 = (try cache.get(allocator, "k1")).?;
    defer allocator.free(hit2);
    try std.testing.expectEqualStrings("v1-new", hit2);

    // Negative TTL expires immediately on get.
    try cache.set("stale", "x", -10);
    try std.testing.expect((try cache.get(allocator, "stale")) == null);

    // Delete works.
    try std.testing.expect(cache.del("k1"));
    try std.testing.expect((try cache.get(allocator, "k1")) == null);

    // Insert 100 keys into a 16-entry cache: eviction keeps total <= 16.
    for (0..100) |i| {
        var kbuf: [32]u8 = undefined;
        const k = try std.fmt.bufPrint(&kbuf, "item-{d}", .{i});
        try cache.set(k, "payload", null);
    }
    const st = cache.stats();
    try std.testing.expect(st.entries <= 16);
    try std.testing.expect(st.evictions > 0);
}

test "ShardedCache negative caching prevents repeated DB misses" {
    const allocator = std.testing.allocator;
    var cache = ShardedCache.init(allocator, std.testing.io, .{
        .max_entries = 64,
        .default_ttl_ms = 10_000,
        .default_negative_ttl_ms = 5_000,
    });
    defer cache.deinit();

    var calls: usize = 0;
    const Loader = struct {
        fn load(counter: *usize, _: std.mem.Allocator, _: []const u8) anyerror!?[]u8 {
            counter.* += 1;
            return null;
        }
    };

    try std.testing.expect((try cache.getOrLoad(allocator, "missing:42", &calls, Loader.load, .{})) == null);
    try std.testing.expectEqual(@as(usize, 1), calls);

    // Second call hits negative tombstone: loader is NOT invoked again.
    try std.testing.expect((try cache.getOrLoad(allocator, "missing:42", &calls, Loader.load, .{})) == null);
    try std.testing.expectEqual(@as(usize, 1), calls);
    try std.testing.expectEqual(@as(u64, 1), cache.stats().negative_hits);
}

test "ShardedCache Singleflight coalesces concurrent misses into one load" {
    const allocator = std.testing.allocator;
    var cache = ShardedCache.init(allocator, std.testing.io, .{
        .max_entries = 128,
        .default_ttl_ms = 30_000,
    });
    defer cache.deinit();

    const Shared = struct {
        cache: *ShardedCache,
        io: std.Io,
        load_calls: std.atomic.Value(usize) = .init(0),
        ready: std.atomic.Value(usize) = .init(0),
        go: std.atomic.Value(bool) = .init(false),
        ok_count: std.atomic.Value(usize) = .init(0),

        fn load(self: *@This(), alloc: std.mem.Allocator, key: []const u8) anyerror!?[]u8 {
            _ = self.load_calls.fetchAdd(1, .monotonic);
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(30), .awake) catch |err| return err;
            return try alloc.print("loaded:{s}", .{key});
        }

        fn worker(self: *@This()) void {
            _ = self.ready.fetchAdd(1, .release);
            while (!self.go.load(.acquire)) {
                std.atomic.spinLoopHint();
            }
            const val = self.cache.getOrLoad(std.testing.allocator, "hot:product:99", self, load, .{}) catch return;
            if (val) |bytes| {
                defer std.testing.allocator.free(bytes);
                if (std.mem.eql(u8, bytes, "loaded:hot:product:99")) {
                    _ = self.ok_count.fetchAdd(1, .monotonic);
                }
            }
        }
    };

    var shared = Shared{ .cache = &cache, .io = std.testing.io };
    const n_threads = 8;
    var threads: [n_threads]std.Thread = undefined;
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, Shared.worker, .{&shared});
    }
    while (shared.ready.load(.acquire) < n_threads) {
        std.atomic.spinLoopHint();
    }
    shared.go.store(true, .release);
    for (&threads) |*t| t.join();

    try std.testing.expectEqual(@as(usize, n_threads), shared.ok_count.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), shared.load_calls.load(.monotonic));
    try std.testing.expect(cache.stats().singleflight_shared >= 1);
}

test "TenantCache isolates tenants, validates tenant_id, and invalidates one tenant cleanly" {
    const allocator = std.testing.allocator;
    var base = ShardedCache.init(allocator, std.testing.io, .{ .max_entries = 128 });
    defer base.deinit();
    const tc = TenantCache.init(&base);

    // Invalid tenant IDs are rejected (prevent prefix injection like "a:b").
    try std.testing.expectError(error.InvalidTenantId, tc.set("", "k", "v", null));
    try std.testing.expectError(error.InvalidTenantId, tc.set("t1:evil", "k", "v", null));

    try tc.set("acme", "product:1", "acme-price-100", null);
    try tc.set("globex", "product:1", "globex-price-200", null);

    const a = (try tc.get(allocator, "acme", "product:1")).?;
    defer allocator.free(a);
    const b = (try tc.get(allocator, "globex", "product:1")).?;
    defer allocator.free(b);
    try std.testing.expectEqualStrings("acme-price-100", a);
    try std.testing.expectEqualStrings("globex-price-200", b);

    // Loader receives the logical unscoped key ("product:2").
    const Ctx = struct {
        fn load(_: void, alloc: std.mem.Allocator, raw_key: []const u8) anyerror!?[]u8 {
            return try alloc.print("val:{s}", .{raw_key});
        }
    };
    const loaded = (try tc.getOrLoad(allocator, "acme", "product:2", {}, Ctx.load, .{})).?;
    defer allocator.free(loaded);
    try std.testing.expectEqualStrings("val:product:2", loaded);

    // Invalidate only tenant "acme"; "globex" remains intact.
    const purged = try tc.invalidateTenant("acme");
    try std.testing.expectEqual(@as(usize, 2), purged);
    try std.testing.expect((try tc.get(allocator, "acme", "product:1")) == null);
    const b2 = (try tc.get(allocator, "globex", "product:1")).?;
    defer allocator.free(b2);
    try std.testing.expectEqualStrings("globex-price-200", b2);
}
