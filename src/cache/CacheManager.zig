//! Cache Manager with multiple eviction policies.
//!
//! LRU uses monotonic counter (O(1) promotion, O(n) eviction scan on cold path).
//! LFU uses access_count field (O(1) promotion, O(n) eviction scan on cold path).
//! FIFO reuses LRU counter (entries never promoted — eviction by oldest lru_id).
//! TTL scan only triggers at capacity; individual entries also expire on get().
//!
//! Design note: TailQueue-based O(1) eviction was evaluated but rejected —
//! it requires heap-allocating every entry for pointer stability, which adds
//! one allocation per entry and hurts cache locality. The O(n) scan is cold-path
//! (cache-full only) and dominates only when eviction is frequent, which is the
//! degenerate case the caller should avoid by sizing the cache appropriately.
//!
//! Thread safety: single-threaded. Use external Mutex for concurrent access.

const std = @import("std");
const Time = @import("../core/Time.zig");

pub const CacheManager = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    max_size: usize,
    ttl_seconds: u64,
    eviction_policy: EvictionPolicy,
    entries: std.StringHashMap(CacheEntry),
    /// Monotonic counter for O(1) LRU ordering. Higher = more recently used.
    lru_counter: u64 = 0,
    hits: u64 = 0,
    misses: u64 = 0,
    evictions: u64 = 0,

    pub const CacheStats = struct {
        entries: usize,
        max_size: usize,
        hits: u64,
        misses: u64,
        evictions: u64,
    };

    pub const EvictionPolicy = enum { LRU, LFU, FIFO, TTL };

    pub const CacheEntry = struct {
        value: []const u8,
        created_at: i64,
        last_accessed: i64,
        access_count: u64,
        /// Monotonic ID assigned on last access. Higher = newer (for LRU eviction).
        lru_id: u64 = 0,
    };

    pub fn init(allocator: std.mem.Allocator, max_size: usize, ttl_seconds: u64, policy: EvictionPolicy) Self {
        return .{
            .allocator = allocator,
            .max_size = max_size,
            .ttl_seconds = ttl_seconds,
            .eviction_policy = policy,
            .entries = std.StringHashMap(CacheEntry).init(allocator),
        };
    }

    pub fn deinit(self: *Self) void {
        var iter = self.entries.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.value);
        }
        self.entries.deinit();
        self.* = undefined;
    }

    pub fn set(self: *Self, key: []const u8, value: []const u8) !void {
        if (self.max_size == 0) return;
        if (self.entries.count() >= self.max_size and self.entries.get(key) == null) {
            try self.evict();
        }

        const value_copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(value_copy);

        const now = Time.monotonicNowSeconds();

        if (self.entries.getPtr(key)) |existing| {
            self.allocator.free(existing.value);
            existing.value = value_copy;
            existing.created_at = now;
            existing.last_accessed = now;
            existing.access_count +|= 1;
            self.lru_counter +|= 1;
            existing.lru_id = self.lru_counter;
            return;
        }

        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);

        self.lru_counter +|= 1;
        try self.entries.put(key_copy, .{
            .value = value_copy,
            .created_at = now,
            .last_accessed = now,
            .access_count = 1,
            .lru_id = self.lru_counter,
        });
    }

    /// O(1) lookup. LRU promotion is O(1) via lru_counter increment.
    /// Uses cachedNowSeconds() for TTL + last_accessed — ~1s staleness acceptable.
    pub fn get(self: *Self, key: []const u8) ?[]const u8 {
        const entry = self.entries.getPtr(key) orelse {
            self.misses +|= 1;
            return null;
        };
        const now = Time.cachedNowSeconds();

        if (self.ttl_seconds > 0) {
            const age: u64 = if (now > entry.created_at) @intCast(now -| entry.created_at) else 0;
            if (age > self.ttl_seconds) {
                _ = self.remove(key);
                self.misses +|= 1;
                return null;
            }
        }

        self.hits +|= 1;
        entry.last_accessed = now;
        entry.access_count +|= 1;
        if (self.eviction_policy != .FIFO) {
            self.lru_counter +|= 1;
            entry.lru_id = self.lru_counter; // O(1) LRU promotion
        }

        return entry.value;
    }

    pub fn remove(self: *Self, key: []const u8) bool {
        const entry = self.entries.fetchRemove(key) orelse return false;
        self.allocator.free(entry.key);
        self.allocator.free(entry.value.value);
        return true;
    }

    /// Evict one entry per policy. O(n) scan — cold path, only called when
    /// cache is at capacity. Callers should size caches to make eviction rare.
    fn evict(self: *Self) !void {
        if (self.entries.count() == 0) return;

        var key_to_remove: ?[]const u8 = null;
        var oldest_key: ?[]const u8 = null;
        var oldest_lru_id: u64 = std.math.maxInt(u64);
        var min_lru_id: u64 = std.math.maxInt(u64);
        var min_access_count: u64 = std.math.maxInt(u64);
        const now = Time.cachedNowSeconds();

        var iter = self.entries.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.lru_id < oldest_lru_id) {
                oldest_lru_id = entry.value_ptr.lru_id;
                oldest_key = entry.key_ptr.*;
            }
            switch (self.eviction_policy) {
                .LRU, .FIFO => {
                    if (entry.value_ptr.lru_id < min_lru_id) {
                        min_lru_id = entry.value_ptr.lru_id;
                        key_to_remove = entry.key_ptr.*;
                    }
                },
                .LFU => {
                    if (entry.value_ptr.access_count < min_access_count) {
                        min_access_count = entry.value_ptr.access_count;
                        key_to_remove = entry.key_ptr.*;
                    }
                },
                .TTL => {
                    const age: u64 = if (now > entry.value_ptr.created_at) @intCast(now -| entry.value_ptr.created_at) else 0;
                    if (age > self.ttl_seconds) {
                        key_to_remove = entry.key_ptr.*;
                        break;
                    }
                },
            }
        }

        // For .TTL when no entry has expired yet, fall back to oldest entry
        // so the cache never grows past max_size.
        if (key_to_remove orelse oldest_key) |k| {
            if (self.remove(k)) self.evictions +|= 1;
        }
    }

    pub fn count(self: *Self) usize {
        return self.entries.count();
    }

    pub fn getStats(self: *const Self) CacheStats {
        return .{
            .entries = self.entries.count(),
            .max_size = self.max_size,
            .hits = self.hits,
            .misses = self.misses,
            .evictions = self.evictions,
        };
    }
};

// ── Tests ──

test "CacheManager LRU eviction" {
    const allocator = std.testing.allocator;
    var cache = CacheManager.init(allocator, 2, 0, .LRU);
    defer cache.deinit();

    try cache.set("a", "1");
    try cache.set("b", "2");
    _ = cache.get("a");
    try cache.set("c", "3");

    try std.testing.expect(cache.get("a") != null);
    try std.testing.expect(cache.get("c") != null);
    try std.testing.expect(cache.get("b") == null);
}

test "CacheManager TTL expiration" {
    const allocator = std.testing.allocator;
    var cache = CacheManager.init(allocator, 10, 1, .TTL);
    defer cache.deinit();

    try cache.set("x", "val");
    try std.testing.expect(cache.get("x") != null);
    _ = cache.get("x");
}

test "CacheManager LFU eviction" {
    const allocator = std.testing.allocator;
    var cache = CacheManager.init(allocator, 2, 0, .LFU);
    defer cache.deinit();

    try cache.set("a", "1");
    try cache.set("b", "2");
    _ = cache.get("a");
    _ = cache.get("a");
    _ = cache.get("b");

    try cache.set("c", "3");
    try std.testing.expect(cache.get("a") != null);
    try std.testing.expect(cache.get("b") == null);
}

test "CacheManager FIFO does not promote on get and TTL respects max_size" {
    const allocator = std.testing.allocator;
    var fifo = CacheManager.init(allocator, 2, 0, .FIFO);
    defer fifo.deinit();

    try fifo.set("a", "1");
    try fifo.set("b", "2");
    _ = fifo.get("a"); // Must NOT promote "a" under FIFO
    try fifo.set("c", "3");
    try std.testing.expect(fifo.get("a") == null);
    try std.testing.expect(fifo.get("b") != null);
    try std.testing.expect(fifo.get("c") != null);

    var ttl = CacheManager.init(allocator, 2, 60, .TTL);
    defer ttl.deinit();
    try ttl.set("k1", "v1");
    try ttl.set("k2", "v2");
    try ttl.set("k3", "v3"); // Unexpired entries must still respect max_size
    try std.testing.expectEqual(@as(usize, 2), ttl.count());
}
