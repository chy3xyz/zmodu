//! One-time DID authentication challenges (anti-replay): the server issues a
//! short-lived random challenge to a DID, the client signs it and returns it;
//! `verifyAndConsume` accepts each challenge exactly once. Wire into
//! `DidAuthConfig.challenge_store` to prevent signature replay attacks.
//!
//! The store is bounded (`max_entries`, default 10k): `issue` sweeps expired
//! entries on every call and refuses new DIDs once full, and
//! `verifyAndConsume` drops an expired entry on sight — a public issuance
//! endpoint cannot grow the map without bound.

const std = @import("std");
const Time = @import("../core/Time.zig");

pub const ChallengeStore = struct {
    const Self = @This();
    const Entry = struct {
        challenge: []u8,
        expires_at: i64,
    };

    allocator: std.mem.Allocator,
    io: std.Io,
    map: std.StringHashMap(Entry),
    mutex: std.Io.Mutex = .init,
    ttl_s: i64 = 300,
    /// Hard cap on live entries. `issue` sweeps expired entries first and
    /// refuses with `error.ChallengeStoreFull` when the store is still full —
    /// a public issuance endpoint would otherwise pin one entry per fresh DID
    /// forever, growing the map without bound.
    max_entries: usize = 10_000,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Self {
        return .{ .allocator = allocator, .io = io, .map = std.StringHashMap(Entry).init(allocator) };
    }

    pub fn deinit(self: *Self) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            self.allocator.free(e.value_ptr.challenge);
        }
        self.map.deinit();
        self.* = undefined;
    }

    /// Issue a fresh random challenge for `did` (replaces any previous one).
    /// The caller owns the returned string.
    ///
    /// The nonce comes from the OS entropy source via `std.Io.randomSecure`,
    /// never from a seeded PRNG: a predictable challenge is one an attacker can
    /// sign for a DID it does not control. A failing entropy source surfaces as
    /// `error.EntropyUnavailable` instead of a degraded challenge — new in this
    /// function's inferred error set, which otherwise holds `error.OutOfMemory`,
    /// `error.ChallengeStoreFull` (store still at `max_entries` after the
    /// expired-entry sweep) and the `error.Canceled` of a canceled lock wait
    /// (`std.Io.Mutex.lock` fails with nothing else; the old
    /// `catch return error.LockFailed` named lock-machinery failure for a
    /// cancelation). Red:
    /// `web4.challenge.test.issue reports a canceled lock wait as error.Canceled`
    /// reads `expected error.Canceled, found error.LockFailed`.
    pub fn issue(self: *Self, allocator: std.mem.Allocator, did: []const u8) ![]const u8 {
        var buf: [8]u8 = undefined;
        try std.Io.randomSecure(self.io, &buf);
        const n = std.mem.readInt(u64, &buf, .little);
        const challenge = try allocator.print("challenge-{x}", .{n});
        errdefer allocator.free(challenge);

        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (self.map.fetchRemove(did)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value.challenge);
        }
        self.sweepExpiredLocked(Time.monotonicNowSeconds());
        if (self.map.count() >= self.max_entries) return error.ChallengeStoreFull;
        // Map-owned copies MUST use `self.allocator` (not the caller's
        // `allocator`, which may be a request arena), because `deinit`,
        // `verifyAndConsume`, and `sweepExpiredLocked` all free with
        // `self.allocator`.
        const key = try self.allocator.dupe(u8, did);
        errdefer self.allocator.free(key);
        const stored = try self.allocator.dupe(u8, challenge);
        errdefer self.allocator.free(stored);
        try self.map.put(key, .{
            .challenge = stored,
            .expires_at = Time.monotonicNowSeconds() +| self.ttl_s,
        });
        return challenge;
    }

    /// Accept `challenge` for `did` exactly once. Expired or unknown
    /// challenges are rejected; an expired entry is dropped on the way out so
    /// it stops occupying the bounded map.
    pub fn verifyAndConsume(self: *Self, allocator: std.mem.Allocator, did: []const u8, challenge: []const u8) bool {
        _ = allocator;
        // Deliberately `false` on a canceled wait — the one wait in this file that
        // is not made uncancelable: entering the critical section *consumes* the
        // one-time challenge, so waiting would burn the nonce for a request that is
        // being canceled and force the client to re-issue and re-sign. `false` is
        // fail-closed (the middleware answers 401, byte-identical to a bad
        // signature) and spends nothing, so a retry carrying the same live
        // challenge still succeeds — pinned by
        // `web4.challenge.test.canceled lock wait leaves the challenge to be
        // retried`.
        self.mutex.lock(self.io) catch return false;
        defer self.mutex.unlock(self.io);
        const entry = self.map.getPtr(did) orelse return false;
        if (entry.expires_at < Time.monotonicNowSeconds()) {
            // Expired: reject, and drop the entry now instead of leaving one
            // stale record per DID pinned in the map until the next sweep.
            if (self.map.fetchRemove(did)) |old| {
                self.allocator.free(old.key);
                self.allocator.free(old.value.challenge);
            }
            return false;
        }
        if (!constantTimeEql(entry.challenge, challenge)) return false;
        // Consume: remove the challenge so a replayed signature fails.
        if (self.map.fetchRemove(did)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value.challenge);
        }
        return true;
    }

    fn constantTimeEql(a: []const u8, b: []const u8) bool {
        if (a.len != b.len) return false;
        var diff: u8 = 0;
        for (a, b) |x, y| diff |= x ^ y;
        return diff == 0;
    }

    /// Drop every entry past its TTL. Runs under the mutex from `issue`;
    /// best-effort on allocation failure — the `max_entries` check after it
    /// still bounds growth either way.
    fn sweepExpiredLocked(self: *Self, now: i64) void {
        var expired: usize = 0;
        var count_it = self.map.iterator();
        while (count_it.next()) |e| {
            if (e.value_ptr.expires_at < now) expired += 1;
        }
        if (expired == 0) return;
        // Collect-then-remove: removal invalidates a live iterator.
        const keys = self.allocator.alloc([]const u8, expired) catch return;
        defer self.allocator.free(keys);
        var n: usize = 0;
        var it = self.map.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.expires_at < now) {
                keys[n] = e.key_ptr.*;
                n += 1;
            }
        }
        for (keys[0..n]) |k| {
            if (self.map.fetchRemove(k)) |old| {
                self.allocator.free(old.key);
                self.allocator.free(old.value.challenge);
            }
        }
    }
};

test "ChallengeStore issues and consumes exactly once" {
    const allocator = std.testing.allocator;
    var store = ChallengeStore.init(allocator, std.testing.io);
    defer store.deinit();

    const ch = try store.issue(allocator, "did:key:z6MkA");
    defer allocator.free(ch);
    try std.testing.expect(store.verifyAndConsume(allocator, "did:key:z6MkA", ch));
    // Replay of the same challenge is rejected.
    try std.testing.expect(!store.verifyAndConsume(allocator, "did:key:z6MkA", ch));
    // Unknown DID is rejected.
    try std.testing.expect(!store.verifyAndConsume(allocator, "did:key:z6MkB", "challenge-x"));
}

test "ChallengeStore re-issuing for the same DID yields a different challenge" {
    const allocator = std.testing.allocator;
    var store = ChallengeStore.init(allocator, std.testing.io);
    defer store.deinit();

    // Same slice → same DoS-visible inputs. A clock/pointer-seeded PRNG draws
    // the identical nonce twice here, which re-issues the challenge an attacker
    // already captured a signature for; OS entropy cannot.
    const did = "did:key:z6MkA";
    const first = try store.issue(allocator, did);
    defer allocator.free(first);
    const second = try store.issue(allocator, did);
    defer allocator.free(second);
    try std.testing.expect(!std.mem.eql(u8, first, second));
}

test "ChallengeStore.verifyAndConsume drops expired entries" {
    const allocator = std.testing.allocator;
    var store = ChallengeStore.init(allocator, std.testing.io);
    defer store.deinit();
    store.ttl_s = -1; // issued challenges are already expired

    const ch = try store.issue(allocator, "did:key:stale");
    defer allocator.free(ch);
    try std.testing.expectEqual(@as(usize, 1), store.map.count());
    // Expired → rejected, and the entry is removed instead of lingering.
    try std.testing.expect(!store.verifyAndConsume(allocator, "did:key:stale", ch));
    try std.testing.expectEqual(@as(usize, 0), store.map.count());
}

test "ChallengeStore.issue sweeps expired entries before enforcing the cap" {
    const allocator = std.testing.allocator;
    var store = ChallengeStore.init(allocator, std.testing.io);
    defer store.deinit();
    store.ttl_s = -1; // everything expires on arrival
    store.max_entries = 1; // only the sweep keeps issuance possible at all

    const a = try store.issue(allocator, "did:key:a");
    defer allocator.free(a);
    try std.testing.expectEqual(@as(usize, 1), store.map.count());
    // Issuing for another DID sweeps the expired one first; without the sweep
    // this second issue would hit the cap.
    const b = try store.issue(allocator, "did:key:b");
    defer allocator.free(b);
    try std.testing.expectEqual(@as(usize, 1), store.map.count());
    try std.testing.expect(store.map.get("did:key:a") == null);
    try std.testing.expect(store.map.get("did:key:b") != null);

    // A live entry survives the sweep on the next issue.
    store.ttl_s = 300;
    store.max_entries = 10;
    const c = try store.issue(allocator, "did:key:c"); // sweeps expired b
    defer allocator.free(c);
    const d = try store.issue(allocator, "did:key:d"); // sweeps nothing
    defer allocator.free(d);
    try std.testing.expect(store.map.get("did:key:c") != null);
    try std.testing.expect(store.map.get("did:key:d") != null);
    try std.testing.expectEqual(@as(usize, 2), store.map.count());
}

test "ChallengeStore.issue refuses new DIDs once full" {
    const allocator = std.testing.allocator;
    var store = ChallengeStore.init(allocator, std.testing.io);
    defer store.deinit();
    store.max_entries = 2;

    const c1 = try store.issue(allocator, "did:key:1");
    defer allocator.free(c1);
    const c2 = try store.issue(allocator, "did:key:2");
    defer allocator.free(c2);
    try std.testing.expectError(error.ChallengeStoreFull, store.issue(allocator, "did:key:3"));
    // Re-issuing an existing DID replaces in place — the cap must not refuse it.
    const c1b = try store.issue(allocator, "did:key:1");
    defer allocator.free(c1b);
    try std.testing.expectEqual(@as(usize, 2), store.map.count());
}

// `issue` built the entry's two copies inline in the `put` call, so the DID key
// was reachable only through that call's argument list: when the second dupe or
// the insert itself failed, `error.OutOfMemory` was all the caller saw and the
// already-copied key stayed allocated with nobody left to free it. Held in
// locals, each copy has an error path that releases it.
//
// The loop walks every allocation of the call — the printed challenge, the two
// copies, and the map's own storage (the store is built on the failing allocator
// so its bucket array can fail too) — and asserts after each attempt that the
// call gave every byte back. Red evidence: without the two `errdefer`s the
// iteration whose failure lands on the second copy reports
// `leaked [addr: …, len: 13 (0xd) align: 1]` (the `did`) and the byte check reads
// `expected 181, found 168`.
test "ChallengeStore.issue frees the partial copies when an allocation fails" {
    const did = "did:key:z6MkA";

    for (0..8) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        var store = ChallengeStore.init(failing.allocator(), std.testing.io);
        if (store.issue(failing.allocator(), did)) |challenge| {
            failing.allocator().free(challenge);
        } else |err| {
            try std.testing.expectEqual(@as(anyerror, error.OutOfMemory), err);
            // A failed issue wrote nothing, so the DID is left without a
            // challenge rather than with half an entry.
            try std.testing.expectEqual(@as(usize, 0), store.map.count());
        }
        store.deinit();
        // The challenge string, the key/challenge copies and the map's storage
        // all went back — nothing of this attempt is left to the harness.
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

// `issue` answered a canceled lock with `error.LockFailed`. Nothing is fabricated
// by that name — no challenge is stored — but it is the wrong fact:
// `std.Io.Mutex.lock` fails only with `error.Canceled`, so a cancelation was
// reported as lock-machinery failure, and a caller cannot tell "unwind, you were
// canceled" from "this store's lock is broken". The error set is inferred and the
// freshly printed challenge is freed by the `errdefer` either way, so naming the
// truth costs no call site.
//
// Red evidence: with the old `catch return error.LockFailed` the assertion below
// reads `expected error.Canceled, found error.LockFailed`.
test "issue reports a canceled lock wait as error.Canceled" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const Task = struct {
        var store: *ChallengeStore = undefined;
        var err: ?anyerror = null;
        var entered = std.atomic.Value(bool).init(false);
        var open = std.atomic.Value(bool).init(false);

        fn body() void {
            entered.store(true, .release);
            while (!open.load(.acquire)) std.atomic.spinLoopHint();
            const challenge = store.issue(std.testing.allocator, "did:key:z6MkA") catch |e| {
                err = e;
                return;
            };
            std.testing.allocator.free(challenge);
        }

        fn cancel(thread_io: std.Io, fut: *std.Io.Future(void)) void {
            fut.cancel(thread_io);
        }
    };

    var store = ChallengeStore.init(allocator, io);
    defer store.deinit();
    Task.store = &store;

    Task.err = null;
    Task.entered.store(false, .monotonic);
    Task.open.store(false, .monotonic);

    // Parked on the store mutex this thread holds, with the cancelation delivered
    // there — the idiom the framework's canceled-lock-wait tests share.
    try store.mutex.lock(io);
    var task_fut = try io.concurrent(Task.body, .{});
    while (!Task.entered.load(.acquire)) std.atomic.spinLoopHint();

    var cancel_fut = try io.concurrent(Task.cancel, .{ io, &task_fut });
    try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake);

    Task.open.store(true, .release);
    while (store.mutex.state.load(.monotonic) != .contended) std.atomic.spinLoopHint();
    store.mutex.unlock(io);
    cancel_fut.await(io);
    task_fut.await(io);

    try std.testing.expectEqual(@as(?anyerror, error.Canceled), Task.err);
    // The failure was real: nothing was stored for the DID.
    try std.testing.expectEqual(@as(usize, 0), store.map.count());
}

// `verifyAndConsume` is the one canceled lock wait in this file that does NOT wait
// uncancelably. It cannot: entering the critical section *consumes* the one-time
// challenge, so waiting would burn the nonce for a request that is being canceled
// and force the client to re-issue and re-sign. `false` is fail-closed (the
// middleware answers 401, byte-identical to a bad signature) and spends nothing,
// so a retry carrying the same live challenge still succeeds — which is what this
// test pins.
test "canceled lock wait leaves the challenge to be retried" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const did = "did:key:z6MkA";

    const Task = struct {
        var store: *ChallengeStore = undefined;
        var challenge: []const u8 = undefined;
        var result: ?bool = null;
        var entered = std.atomic.Value(bool).init(false);
        var open = std.atomic.Value(bool).init(false);

        fn body() void {
            entered.store(true, .release);
            while (!open.load(.acquire)) std.atomic.spinLoopHint();
            result = store.verifyAndConsume(std.testing.allocator, did, challenge);
        }

        fn cancel(thread_io: std.Io, fut: *std.Io.Future(void)) void {
            fut.cancel(thread_io);
        }
    };

    var store = ChallengeStore.init(allocator, io);
    defer store.deinit();
    const challenge = try store.issue(allocator, did);
    defer allocator.free(challenge);

    Task.store = &store;
    Task.challenge = challenge;
    Task.result = null;
    Task.entered.store(false, .monotonic);
    Task.open.store(false, .monotonic);

    try store.mutex.lock(io);
    var task_fut = try io.concurrent(Task.body, .{});
    while (!Task.entered.load(.acquire)) std.atomic.spinLoopHint();

    var cancel_fut = try io.concurrent(Task.cancel, .{ io, &task_fut });
    try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake);

    Task.open.store(true, .release);
    while (store.mutex.state.load(.monotonic) != .contended) std.atomic.spinLoopHint();
    store.mutex.unlock(io);
    cancel_fut.await(io);
    task_fut.await(io);

    try std.testing.expectEqual(@as(?bool, false), Task.result);
    // Nothing was spent, so the client's retry with the same challenge passes.
    try std.testing.expectEqual(@as(usize, 1), store.map.count());
    try std.testing.expect(store.verifyAndConsume(allocator, did, challenge));
}

test "ChallengeStore.issue keeps map entries on store allocator when caller uses an arena" {
    var store = ChallengeStore.init(std.testing.allocator, std.testing.io);
    defer store.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // Returned challenge lives on caller's arena; map entries must live on
    // `store.allocator` so re-issue / verifyAndConsume / deinit never cross-free.
    const c1 = try store.issue(arena.allocator(), "did:key:arena");
    _ = c1;
    const c2 = try store.issue(arena.allocator(), "did:key:arena");
    try std.testing.expect(store.verifyAndConsume(arena.allocator(), "did:key:arena", c2));
}
