const std = @import("std");
const Time = @import("../core/Time.zig");

/// One stored idempotency key entry
pub const IdempotencyEntry = struct {
    key: []const u8,
    response: []const u8,
    status_code: u16,
    created_at: i64,
    expires_at: i64,
};

/// Idempotency middleware configuration.
///
/// Lives on `IdempotencyStore.config` and is consumed by
/// `idempotencyMiddleware` (and the manual `wrapContextWithIdempotency`
/// placeholder path): `header_name` picks the request header carrying the
/// key and `ttl_seconds` decides how long a stored response is replayed.
/// `max_entries` duplicates the capacity already set through
/// `IdempotencyStore.init` — keep the two consistent when overriding it.
pub const IdempotencyConfig = struct {
    /// Default lifetime of an idempotency key (seconds)
    ttl_seconds: u64 = 24 * 60 * 60, // 24 hours
    /// Maximum number of entries kept in the store
    max_entries: usize = 100_000,
    /// Name of the HTTP header carrying the idempotency key
    /// (matched case-insensitively, RFC 9110)
    header_name: []const u8 = "Idempotency-Key",
};

/// Idempotency store
/// Can be swapped for a Redis / SQLite / Memory implementation
pub const IdempotencyStore = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    entries: std.StringHashMap(IdempotencyEntry),
    /// Keys whose request is currently executing. A duplicate that arrives in
    /// that window is refused (409) instead of running the business handler a
    /// second time — the stored response does not exist yet, so a replay lookup
    /// alone cannot stop it.
    in_flight: std.StringHashMap(void),
    max_entries: usize,
    /// Spinlock serializing concurrent HTTP worker access to `entries` and `in_flight`.
    mu: std.atomic.Value(bool) = .init(false),
    /// Middleware behavior consumed by `idempotencyMiddleware`: which request
    /// header carries the key (`header_name`) and how long stored entries stay
    /// replayable (`ttl_seconds`). Mutate before `addMiddleware`; defaults are
    /// the `Idempotency-Key` header and a 24 h TTL.
    config: IdempotencyConfig = .{},

    pub fn init(allocator: std.mem.Allocator, max_entries: usize) Self {
        return .{
            .allocator = allocator,
            .entries = std.StringHashMap(IdempotencyEntry).init(allocator),
            .in_flight = std.StringHashMap(void).init(allocator),
            .max_entries = max_entries,
            .config = .{},
        };
    }

    /// Marks `key` as executing. Returns false when another request already holds
    /// it; the caller must then refuse rather than run the handler. Pair every
    /// `true` with `endInFlight`.
    pub fn beginInFlight(self: *Self, key: []const u8) !bool {
        self.lock();
        defer self.unlock();
        if (self.in_flight.contains(key)) return false;
        const owned = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned);
        try self.in_flight.put(owned, {});
        return true;
    }

    /// Releases a key taken by `beginInFlight`. Safe to call once per `true`.
    pub fn endInFlight(self: *Self, key: []const u8) void {
        self.lock();
        defer self.unlock();
        if (self.in_flight.fetchRemove(key)) |removed| {
            self.allocator.free(removed.key);
        }
    }

    fn lock(self: *Self) void {
        while (self.mu.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *Self) void {
        self.mu.store(false, .release);
    }

    pub fn deinit(self: *Self) void {
        self.lock();
        var iter = self.entries.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.value_ptr.key);
            self.allocator.free(entry.value_ptr.response);
        }
        self.entries.deinit();
        var flight_iter = self.in_flight.keyIterator();
        while (flight_iter.next()) |key| self.allocator.free(key.*);
        self.in_flight.deinit();
        self.unlock();
        self.* = undefined;
    }

    /// Stores the response produced for an idempotency key.
    /// Replacing an existing key frees the previous owned copies without leaking.
    pub fn store(self: *Self, key: []const u8, response: []const u8, status_code: u16, ttl_seconds: u64) !void {
        self.lock();
        defer self.unlock();

        if (self.max_entries == 0) return;

        const now = Time.monotonicNowSeconds();
        const ttl_i64 = std.math.cast(i64, ttl_seconds) orelse std.math.maxInt(i64);
        const expires_at = std.math.add(i64, now, ttl_i64) catch std.math.maxInt(i64);

        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);

        const resp_copy = try self.allocator.dupe(u8, response);
        errdefer self.allocator.free(resp_copy);

        if (self.entries.fetchRemove(key)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value.response);
        } else if (self.entries.count() >= self.max_entries) {
            // Evict the oldest entry once the store is full
            self.evictOldest();
        }

        try self.entries.put(key_copy, .{
            .key = key_copy,
            .response = resp_copy,
            .status_code = status_code,
            .created_at = now,
            .expires_at = expires_at,
        });
    }

    /// Looks up an existing idempotency response (borrowed view; for concurrent
    /// callers prefer `getOwned` so eviction cannot invalidate the slice).
    pub fn get(self: *Self, key: []const u8) ?IdempotencyEntry {
        self.lock();
        defer self.unlock();
        return self.getUnlocked(key);
    }

    /// Thread-safe lookup returning an owned copy of the stored response body.
    pub const OwnedReplay = struct {
        response: []u8,
        status_code: u16,
    };

    pub fn getOwned(self: *Self, allocator: std.mem.Allocator, key: []const u8) !?OwnedReplay {
        self.lock();
        defer self.unlock();
        const entry = self.getUnlocked(key) orelse return null;
        const copy = try allocator.dupe(u8, entry.response);
        return .{ .response = copy, .status_code = entry.status_code };
    }

    fn getUnlocked(self: *Self, key: []const u8) ?IdempotencyEntry {
        const entry_ptr = self.entries.getPtr(key) orelse return null;

        const now = Time.monotonicNowSeconds();
        if (now >= entry_ptr.expires_at) {
            // Expired — hold on to the owned pointers before removing the entry
            const owned_key = entry_ptr.key;
            const owned_resp = entry_ptr.response;
            _ = self.entries.remove(key);
            self.allocator.free(owned_key);
            self.allocator.free(owned_resp);
            return null;
        }

        return IdempotencyEntry{
            .key = entry_ptr.key,
            .response = entry_ptr.response,
            .status_code = entry_ptr.status_code,
            .created_at = entry_ptr.created_at,
            .expires_at = entry_ptr.expires_at,
        };
    }

    /// Checks whether the key exists and is not expired
    pub fn has(self: *Self, key: []const u8) bool {
        return self.get(key) != null;
    }

    /// Purges expired entries, returning how many were removed
    pub fn purgeExpired(self: *Self) !usize {
        self.lock();
        defer self.unlock();
        const now = Time.monotonicNowSeconds();
        var purged: usize = 0;

        var iter = self.entries.iterator();
        while (iter.next()) |entry| {
            if (now >= entry.value_ptr.expires_at) {
                const owned_key = entry.value_ptr.key;
                const owned_resp = entry.value_ptr.response;
                _ = self.entries.remove(entry.key_ptr.*);
                self.allocator.free(owned_key);
                self.allocator.free(owned_resp);
                purged += 1;
            }
        }

        return purged;
    }

    fn evictOldest(self: *Self) void {
        var oldest_key: ?[]const u8 = null;
        var oldest_time: i64 = std.math.maxInt(i64);

        var iter = self.entries.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.created_at < oldest_time) {
                oldest_time = entry.value_ptr.created_at;
                oldest_key = entry.key_ptr.*;
            }
        }

        if (oldest_key) |key| {
            if (self.entries.fetchRemove(key)) |removed| {
                self.allocator.free(removed.key);
                self.allocator.free(removed.value.response);
            }
        }
    }
};

/// HTTP Idempotency middleware
/// Prevent duplicate processing of same request for write methods.
///
/// Usage:
///   var store = http.IdempotencyStore.init(allocator, 10_000);
///   try server.addMiddleware(http.idempotencyMiddleware(&store));
///
/// The client must send the configured header (default `Idempotency-Key`).
/// Behavior comes from `store.config` (`IdempotencyConfig`): set
/// `store.config.header_name` / `store.config.ttl_seconds` before
/// `addMiddleware` to override the header and the 24 h default lifetime.
pub fn idempotencyMiddleware(store: *IdempotencyStore) api.Middleware {
    const S = struct {
        fn handler(ctx: *api.Context, next: api.HandlerFn, user_data: ?*anyopaque) anyerror!void {
            const s: *IdempotencyStore = @ptrCast(@alignCast(user_data orelse return error.InternalError));
            const cfg = s.config;

            const method = ctx.method.toString();
            const is_write = std.mem.eql(u8, method, "POST") or
                std.mem.eql(u8, method, "PUT") or
                std.mem.eql(u8, method, "PATCH") or
                std.mem.eql(u8, method, "DELETE");

            if (!is_write) {
                try next(ctx);
                return;
            }

            const raw_key = ctx.header(cfg.header_name) orelse {
                try next(ctx);
                return;
            };

            // The client's key is only meaningful inside the caller's own
            // namespace. Without the tenant, user, method and path in the key,
            // one caller who learns another's `Idempotency-Key` gets that
            // caller's stored response (and its data) back.
            const key = try scopedKey(ctx, raw_key);
            defer ctx.allocator.free(key);

            if (try s.getOwned(ctx.allocator, key)) |existing| {
                defer ctx.allocator.free(existing.response);
                try ctx.json(existing.status_code, existing.response);
                return;
            }

            // A duplicate that arrives while the first request is still running
            // has nothing stored yet to replay; running it would execute the
            // business action twice.
            if (!try s.beginInFlight(key)) {
                try ctx.sendError(409, "A request with this Idempotency-Key is already in progress");
                return;
            }
            defer s.endInFlight(key);

            try next(ctx);

            // Only a 2xx answer is replayed. A 4xx/5xx is a failure the client
            // should be allowed to retry — caching it pins a transient error
            // (503, 429, a validation fault) to the key for the whole TTL.
            if (ctx.responded and ctx.status_code >= 200 and ctx.status_code < 300 and ctx.response_body.items.len > 0) {
                s.store(key, ctx.response_body.items, ctx.status_code, cfg.ttl_seconds) catch |err| {
                    std.log.warn("idempotency store failed: {s}", .{@errorName(err)});
                };
            }
        }
    };
    return .{ .func = S.handler, .user_data = @ptrCast(store) };
}

/// The store key for a request: the client's key qualified by who sent it and
/// what it asked for. Each component is length-prefixed so no two different
/// requests can produce the same string. Caller frees.
fn scopedKey(ctx: *api.Context, raw_key: []const u8) ![]u8 {
    const tenant = ctx.tenantId() orelse "";
    const user = ctx.userId() orelse "";
    return ctx.allocator.print("{d}:{s}|{d}:{s}|{s}|{d}:{s}|{d}:{s}", .{
        tenant.len,            tenant,
        user.len,              user,
        ctx.method.toString(), ctx.path.len,
        ctx.path,              raw_key.len,
        raw_key,
    });
}

/// Extends the Context for the idempotency middleware so it can capture the response body.
///
/// Manual placeholder path, kept consistent with `idempotencyMiddleware`:
/// reads the key from `store.config.header_name` and stores the placeholder
/// with `store.config.ttl_seconds`. Pair with `recordIdempotencyResponse`
/// once the handler is done.
///
/// Keys here are stored exactly as the client sent them. The middleware scopes
/// its keys by tenant, user, method and path; callers of this manual path must
/// build their own scoped key (and pass that to both helpers) to get the same
/// isolation.
pub fn wrapContextWithIdempotency(ctx: *api.Context, store: *IdempotencyStore) !void {
    const key = ctx.header(store.config.header_name) orelse return;

    // Check the store first to avoid a race
    if (store.has(key)) return;

    // Store a placeholder marking the request as being processed
    _ = try store.store(key, "", 202, store.config.ttl_seconds);
}

/// Records the idempotency response (call once the handler is done).
/// Pass `store.config.ttl_seconds` to stay consistent with the middleware.
pub fn recordIdempotencyResponse(store: *IdempotencyStore, key: []const u8, response_body: []const u8, status_code: u16, ttl_seconds: u64) !void {
    try store.store(key, response_body, status_code, ttl_seconds);
}

const api = @import("../api/Server.zig");

// ─────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────

test "IdempotencyStore store and get" {
    const allocator = std.testing.allocator;
    var store = IdempotencyStore.init(allocator, 100);
    defer store.deinit();

    try store.store("key-001", "{\"result\":\"ok\"}", 200, 3600);

    const entry = store.get("key-001").?;
    try std.testing.expectEqualStrings("{\"result\":\"ok\"}", entry.response);
    try std.testing.expectEqual(@as(u16, 200), entry.status_code);
}

test "IdempotencyStore expired entry returns null" {
    const allocator = std.testing.allocator;
    var store = IdempotencyStore.init(allocator, 100);
    defer store.deinit();

    // Store with 0 TTL (immediately expired)
    try store.store("key-ephemeral", "data", 200, 0);

    const entry = store.get("key-ephemeral");
    try std.testing.expect(entry == null);
}

test "IdempotencyStore purge expired" {
    const allocator = std.testing.allocator;
    var store = IdempotencyStore.init(allocator, 100);
    defer store.deinit();

    try store.store("key-purge", "data", 200, 0);
    try store.store("key-valid", "data2", 200, 3600);

    const purged = try store.purgeExpired();
    try std.testing.expect(purged >= 1);
    try std.testing.expect(store.has("key-valid"));
    try std.testing.expect(!store.has("key-purge"));
}

test "IdempotencyStore eviction under max" {
    const allocator = std.testing.allocator;
    var store = IdempotencyStore.init(allocator, 3);
    defer store.deinit();

    try store.store("k1", "v1", 200, 3600);
    try store.store("k2", "v2", 200, 3600);
    try store.store("k3", "v3", 200, 3600);
    try store.store("k4", "v4", 200, 3600);

    // k1 should have been evicted (oldest)
    try std.testing.expect(!store.has("k1"));
    try std.testing.expect(store.has("k4"));
}

test "IdempotencyStore has" {
    const allocator = std.testing.allocator;
    var store = IdempotencyStore.init(allocator, 100);
    defer store.deinit();

    try std.testing.expect(!store.has("nonexistent"));
    try store.store("exists", "v", 200, 3600);
    try std.testing.expect(store.has("exists"));
}

// ─────────────────────────────────────────────────
// Middleware config wiring tests
// ─────────────────────────────────────────────────

/// Sequential test runner: plain counter for "did the business handler run".
var handler_calls: usize = 0;

fn countingHandler(ctx: *api.Context) anyerror!void {
    handler_calls += 1;
    try ctx.json(200, "{\"ran\":true}");
}

fn putRequestHeader(ctx: *api.Context, key: []const u8, value: []const u8) !void {
    try ctx.putRequestHeader(key, value);
}

test "idempotencyMiddleware default config replays on Idempotency-Key header" {
    const allocator = std.testing.allocator;
    var store = IdempotencyStore.init(allocator, 100);
    defer store.deinit();

    // Pin the defaults the regression guards: default header + 24 h TTL.
    try std.testing.expectEqualStrings("Idempotency-Key", (IdempotencyConfig{}).header_name);
    try std.testing.expectEqual(@as(u64, 24 * 60 * 60), (IdempotencyConfig{}).ttl_seconds);

    const mw = idempotencyMiddleware(&store);
    handler_calls = 0;

    var ctx1 = try api.Context.init(allocator, .POST, "/orders");
    defer ctx1.deinit();
    try putRequestHeader(&ctx1, "idempotency-key", "k-default");
    try mw.func(&ctx1, countingHandler, mw.user_data);
    try std.testing.expectEqual(@as(usize, 1), handler_calls);
    try std.testing.expectEqualStrings("{\"ran\":true}", ctx1.response_body.items);

    // Replay: cached response is returned, the handler does not run again.
    var ctx2 = try api.Context.init(allocator, .POST, "/orders");
    defer ctx2.deinit();
    try putRequestHeader(&ctx2, "idempotency-key", "k-default");
    try mw.func(&ctx2, countingHandler, mw.user_data);
    try std.testing.expectEqual(@as(usize, 1), handler_calls);
    try std.testing.expectEqualStrings("{\"ran\":true}", ctx2.response_body.items);
}

test "idempotencyMiddleware honors store.config.header_name" {
    const allocator = std.testing.allocator;
    var store = IdempotencyStore.init(allocator, 100);
    defer store.deinit();
    store.config = .{ .header_name = "x-req-key" };

    const mw = idempotencyMiddleware(&store);
    handler_calls = 0;

    // First request with the custom header runs the handler and gets stored.
    var ctx1 = try api.Context.init(allocator, .POST, "/orders");
    defer ctx1.deinit();
    try putRequestHeader(&ctx1, "x-req-key", "k-custom");
    try mw.func(&ctx1, countingHandler, mw.user_data);
    try std.testing.expectEqual(@as(usize, 1), handler_calls);

    // Retry with the same custom header: replayed from the store.
    var ctx2 = try api.Context.init(allocator, .POST, "/orders");
    defer ctx2.deinit();
    try putRequestHeader(&ctx2, "x-req-key", "k-custom");
    try mw.func(&ctx2, countingHandler, mw.user_data);
    try std.testing.expectEqual(@as(usize, 1), handler_calls);
    try std.testing.expectEqualStrings("{\"ran\":true}", ctx2.response_body.items);

    // Same key value under the DEFAULT header name is not consulted:
    // it falls through to the handler.
    var ctx3 = try api.Context.init(allocator, .POST, "/orders");
    defer ctx3.deinit();
    try putRequestHeader(&ctx3, "idempotency-key", "k-custom");
    try mw.func(&ctx3, countingHandler, mw.user_data);
    try std.testing.expectEqual(@as(usize, 2), handler_calls);
}

test "idempotencyMiddleware honors store.config.ttl_seconds" {
    const allocator = std.testing.allocator;
    var store = IdempotencyStore.init(allocator, 100);
    defer store.deinit();
    store.config = .{ .ttl_seconds = 0 }; // entries expire immediately

    const mw = idempotencyMiddleware(&store);
    handler_calls = 0;

    var ctx1 = try api.Context.init(allocator, .POST, "/orders");
    defer ctx1.deinit();
    try putRequestHeader(&ctx1, "idempotency-key", "k-ttl");
    try mw.func(&ctx1, countingHandler, mw.user_data);
    try std.testing.expectEqual(@as(usize, 1), handler_calls);

    // The stored entry is already expired, so the retry re-runs the handler
    // instead of replaying — proves cfg.ttl_seconds reaches the store path.
    var ctx2 = try api.Context.init(allocator, .POST, "/orders");
    defer ctx2.deinit();
    try putRequestHeader(&ctx2, "idempotency-key", "k-ttl");
    try mw.func(&ctx2, countingHandler, mw.user_data);
    try std.testing.expectEqual(@as(usize, 2), handler_calls);
}

test "idempotency replay is scoped to the caller: another user's key runs its own request" {
    const allocator = std.testing.allocator;
    var store = IdempotencyStore.init(allocator, 100);
    defer store.deinit();
    const mw = idempotencyMiddleware(&store);
    handler_calls = 0;

    // Alice's first request stores a response under the key.
    var alice = try api.Context.init(allocator, .POST, "/payments");
    defer alice.deinit();
    try alice.setAttr("user_id", "alice");
    try putRequestHeader(&alice, "idempotency-key", "shared-key");
    try mw.func(&alice, countingHandler, mw.user_data);
    try std.testing.expectEqual(@as(usize, 1), handler_calls);

    // Mallory sends the same key and must not receive Alice's stored body.
    var mallory = try api.Context.init(allocator, .POST, "/payments");
    defer mallory.deinit();
    try mallory.setAttr("user_id", "mallory");
    try putRequestHeader(&mallory, "idempotency-key", "shared-key");
    try mw.func(&mallory, countingHandler, mw.user_data);
    try std.testing.expectEqual(@as(usize, 2), handler_calls);

    // Alice's own retry still replays.
    var alice_retry = try api.Context.init(allocator, .POST, "/payments");
    defer alice_retry.deinit();
    try alice_retry.setAttr("user_id", "alice");
    try putRequestHeader(&alice_retry, "idempotency-key", "shared-key");
    try mw.func(&alice_retry, countingHandler, mw.user_data);
    try std.testing.expectEqual(@as(usize, 2), handler_calls);
}

test "idempotency replay is scoped to the route: same key on another path runs" {
    const allocator = std.testing.allocator;
    var store = IdempotencyStore.init(allocator, 100);
    defer store.deinit();
    const mw = idempotencyMiddleware(&store);
    handler_calls = 0;

    var first = try api.Context.init(allocator, .POST, "/orders");
    defer first.deinit();
    try putRequestHeader(&first, "idempotency-key", "k-route");
    try mw.func(&first, countingHandler, mw.user_data);

    var other = try api.Context.init(allocator, .POST, "/refunds");
    defer other.deinit();
    try putRequestHeader(&other, "idempotency-key", "k-route");
    try mw.func(&other, countingHandler, mw.user_data);
    try std.testing.expectEqual(@as(usize, 2), handler_calls);
}

fn failingHandler(ctx: *api.Context) anyerror!void {
    handler_calls += 1;
    try ctx.sendError(503, "try again");
}

test "idempotency does not pin a failed response: a retry runs the handler again" {
    const allocator = std.testing.allocator;
    var store = IdempotencyStore.init(allocator, 100);
    defer store.deinit();
    const mw = idempotencyMiddleware(&store);
    handler_calls = 0;

    var first = try api.Context.init(allocator, .POST, "/orders");
    defer first.deinit();
    try putRequestHeader(&first, "idempotency-key", "k-fail");
    try mw.func(&first, failingHandler, mw.user_data);
    try std.testing.expectEqual(@as(u16, 503), first.status_code);

    var retry = try api.Context.init(allocator, .POST, "/orders");
    defer retry.deinit();
    try putRequestHeader(&retry, "idempotency-key", "k-fail");
    try mw.func(&retry, countingHandler, mw.user_data);
    try std.testing.expectEqual(@as(usize, 2), handler_calls);
    try std.testing.expectEqual(@as(u16, 200), retry.status_code);
}

var reentrant_mw: api.Middleware = undefined;
var reentrant_inner_status: u16 = 0;

/// Runs while the outer request holds the key: a duplicate arrives now.
fn reentrantHandler(ctx: *api.Context) anyerror!void {
    handler_calls += 1;
    var inner = try api.Context.init(std.testing.allocator, .POST, "/orders");
    defer inner.deinit();
    try putRequestHeader(&inner, "idempotency-key", "k-inflight");
    try reentrant_mw.func(&inner, countingHandler, reentrant_mw.user_data);
    reentrant_inner_status = inner.status_code;
    try ctx.json(200, "{\"ran\":true}");
}

test "a duplicate arriving while the first request is in flight gets 409, not a second run" {
    const allocator = std.testing.allocator;
    var store = IdempotencyStore.init(allocator, 100);
    defer store.deinit();
    reentrant_mw = idempotencyMiddleware(&store);
    handler_calls = 0;
    reentrant_inner_status = 0;

    var outer = try api.Context.init(allocator, .POST, "/orders");
    defer outer.deinit();
    try putRequestHeader(&outer, "idempotency-key", "k-inflight");
    try reentrant_mw.func(&outer, reentrantHandler, reentrant_mw.user_data);

    try std.testing.expectEqual(@as(usize, 1), handler_calls);
    try std.testing.expectEqual(@as(u16, 409), reentrant_inner_status);
    // The in-flight marker is released once the outer request finishes.
    try std.testing.expectEqual(@as(usize, 0), store.in_flight.count());
}

test "wrapContextWithIdempotency and recordIdempotencyResponse use store.config" {
    const allocator = std.testing.allocator;
    var store = IdempotencyStore.init(allocator, 100);
    defer store.deinit();
    store.config = .{ .header_name = "x-req-key", .ttl_seconds = 3600 };

    // No configured header → no placeholder.
    var ctx1 = try api.Context.init(allocator, .POST, "/orders");
    defer ctx1.deinit();
    try wrapContextWithIdempotency(&ctx1, &store);
    try std.testing.expectEqual(@as(usize, 0), store.entries.count());

    // The default header name is ignored when a custom one is configured.
    var ctx2 = try api.Context.init(allocator, .POST, "/orders");
    defer ctx2.deinit();
    try putRequestHeader(&ctx2, "idempotency-key", "k-wrap-default");
    try wrapContextWithIdempotency(&ctx2, &store);
    try std.testing.expect(!store.has("k-wrap-default"));

    // Custom header → placeholder stored, then replaced by the real response.
    var ctx3 = try api.Context.init(allocator, .POST, "/orders");
    defer ctx3.deinit();
    try putRequestHeader(&ctx3, "x-req-key", "k-wrap");
    try wrapContextWithIdempotency(&ctx3, &store);
    try std.testing.expect(store.has("k-wrap"));

    try recordIdempotencyResponse(&store, "k-wrap", "{\"ok\":true}", 201, store.config.ttl_seconds);
    const entry = store.get("k-wrap").?;
    try std.testing.expectEqualStrings("{\"ok\":true}", entry.response);
    try std.testing.expectEqual(@as(u16, 201), entry.status_code);
}

test "IdempotencyStore overwrite does not leak, max_entries=0 is respected, huge ttl saturates" {
    const allocator = std.testing.allocator;
    var store = IdempotencyStore.init(allocator, 2);
    defer store.deinit();

    // Overwriting the same key must free old copies and must not evict unrelated keys.
    try store.store("k1", "v1", 200, 3600);
    try store.store("k2", "v2", 200, 3600);
    try store.store("k1", "v1-updated", 201, std.math.maxInt(u64));
    try std.testing.expect(store.has("k2"));
    const got = (try store.getOwned(allocator, "k1")).?;
    defer allocator.free(got.response);
    try std.testing.expectEqualStrings("v1-updated", got.response);
    try std.testing.expectEqual(@as(u16, 201), got.status_code);

    var zero = IdempotencyStore.init(allocator, 0);
    defer zero.deinit();
    try zero.store("k", "v", 200, 60);
    try std.testing.expect(!zero.has("k"));
}
