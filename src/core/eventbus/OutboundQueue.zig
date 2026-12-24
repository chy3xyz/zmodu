//! Per-peer bounded outbound queue for `DistributedEventBus` (GitHub #11 / 1.1-A).
//!
//! Runtime-sized ring (not comptime `Mailbox`): peer count is dynamic and capacity
//! comes from `OutboundConfig`. Producers `enqueue`; a single shared drain fiber
//! `tryPop`s. Overflow never grows the ring.

const std = @import("std");
const Time = @import("../Time.zig");

pub const OverflowPolicy = enum {
    /// Evict the head frame, then push the new one.
    drop_oldest,
    /// Leave the queue unchanged; caller frees the rejected frame.
    drop_newest,
    /// Same as `drop_newest`, plus signal the bus to isolate the peer.
    disconnect,
};

pub const Frame = struct {
    topic: []u8,
    payload: []u8,
    timestamp: i64,
    enqueued_ms: i64,

    pub fn deinit(self: Frame, allocator: std.mem.Allocator) void {
        allocator.free(self.topic);
        allocator.free(self.payload);
    }
};

pub const EnqueueResult = enum {
    queued,
    /// New frame rejected (`drop_newest` / `disconnect`); caller must `Frame.deinit`.
    rejected_newest,
    /// Head was freed to make room (`drop_oldest`); new frame is queued.
    evicted_oldest,
};

pub const OutboundQueue = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    io: std.Io,
    slots: []Frame,
    capacity: usize,
    head: usize = 0,
    len: usize = 0,
    mu: std.Io.Mutex = .init,
    closed: bool = false,
    dropped_full: std.atomic.Value(u64) = .init(0),

    /// `capacity` must be >= 2. Caller rounds up to power-of-two if desired.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, capacity: usize) !Self {
        if (capacity < 2) return error.CapacityTooSmall;
        const slots = try allocator.alloc(Frame, capacity);
        return .{
            .allocator = allocator,
            .io = io,
            .slots = slots,
            .capacity = capacity,
        };
    }

    pub fn deinit(self: *Self) void {
        self.mu.lock(self.io) catch {
            // Best-effort free without the lock if cancelable lock fails at teardown.
            self.freeAllUnlocked();
            self.allocator.free(self.slots);
            self.* = undefined;
            return;
        };
        self.closed = true;
        self.freeAllUnlocked();
        self.mu.unlock(self.io);
        self.allocator.free(self.slots);
        self.* = undefined;
    }

    pub fn close(self: *Self) void {
        self.mu.lock(self.io) catch return;
        defer self.mu.unlock(self.io);
        self.closed = true;
    }

    pub fn depth(self: *Self) usize {
        self.mu.lock(self.io) catch return 0;
        defer self.mu.unlock(self.io);
        return self.len;
    }

    /// Milliseconds the current head has waited, or null if empty.
    pub fn oldestQueuedMs(self: *Self, now_ms: i64) ?u64 {
        self.mu.lock(self.io) catch return null;
        defer self.mu.unlock(self.io);
        if (self.len == 0) return null;
        const enq = self.slots[self.head].enqueued_ms;
        if (now_ms <= enq) return 0;
        return @intCast(now_ms -| enq);
    }

    /// Push `frame`. On `rejected_newest`, ownership stays with the caller.
    /// On `queued` / `evicted_oldest`, the queue owns `frame` (and any evicted head is freed).
    pub fn enqueue(self: *Self, frame: Frame, policy: OverflowPolicy) EnqueueResult {
        self.mu.lock(self.io) catch {
            return .rejected_newest;
        };
        defer self.mu.unlock(self.io);

        if (self.closed) return .rejected_newest;

        if (self.len < self.capacity) {
            const idx = (self.head + self.len) % self.capacity;
            self.slots[idx] = frame;
            self.len += 1;
            return .queued;
        }

        _ = self.dropped_full.fetchAdd(1, .monotonic);
        switch (policy) {
            .drop_oldest => {
                const old = self.slots[self.head];
                old.deinit(self.allocator);
                self.head = (self.head + 1) % self.capacity;
                // len stays at capacity after replace
                const idx = (self.head + self.len - 1) % self.capacity;
                self.slots[idx] = frame;
                return .evicted_oldest;
            },
            .drop_newest, .disconnect => return .rejected_newest,
        }
    }

    pub fn tryPop(self: *Self) ?Frame {
        self.mu.lock(self.io) catch return null;
        defer self.mu.unlock(self.io);
        if (self.len == 0) return null;
        const frame = self.slots[self.head];
        self.head = (self.head + 1) % self.capacity;
        self.len -= 1;
        return frame;
    }

    fn freeAllUnlocked(self: *Self) void {
        var i: usize = 0;
        while (i < self.len) : (i += 1) {
            const idx = (self.head + i) % self.capacity;
            self.slots[idx].deinit(self.allocator);
        }
        self.head = 0;
        self.len = 0;
    }
};

/// Round up to the next power of two, minimum 2 (clamped at 2^31 to prevent u32 overflow).
pub fn roundCapacity(requested: u32) u32 {
    if (requested <= 2) return 2;
    const max_pow2: u32 = @as(u32, 1) << 31;
    if (requested >= max_pow2) return max_pow2;
    var n = requested - 1;
    n |= n >> 1;
    n |= n >> 2;
    n |= n >> 4;
    n |= n >> 8;
    n |= n >> 16;
    return n + 1;
}

test "OutboundQueue drop_oldest caps depth" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var q = try OutboundQueue.init(allocator, io, 4);
    defer q.deinit();

    var i: usize = 0;
    while (i < 8) : (i += 1) {
        const topic = try allocator.dupe(u8, "t");
        errdefer allocator.free(topic);
        const payload = try allocator.print("{d}", .{i});
        errdefer allocator.free(payload);
        const frame: Frame = .{
            .topic = topic,
            .payload = payload,
            .timestamp = 0,
            .enqueued_ms = Time.monotonicNowMilliseconds(),
        };
        const r = q.enqueue(frame, .drop_oldest);
        try std.testing.expect(r == .queued or r == .evicted_oldest);
    }
    try std.testing.expectEqual(@as(usize, 4), q.depth());
    try std.testing.expect(q.dropped_full.load(.monotonic) >= 4);

    // Oldest remaining should be payloads 4..7
    const first = q.tryPop().?;
    defer first.deinit(allocator);
    try std.testing.expectEqualStrings("4", first.payload);
}

test "OutboundQueue drop_newest rejects without evict" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var q = try OutboundQueue.init(allocator, io, 2);
    defer q.deinit();

    const f0: Frame = .{
        .topic = try allocator.dupe(u8, "t"),
        .payload = try allocator.dupe(u8, "a"),
        .timestamp = 0,
        .enqueued_ms = 0,
    };
    try std.testing.expectEqual(EnqueueResult.queued, q.enqueue(f0, .drop_newest));

    const f1: Frame = .{
        .topic = try allocator.dupe(u8, "t"),
        .payload = try allocator.dupe(u8, "b"),
        .timestamp = 0,
        .enqueued_ms = 0,
    };
    try std.testing.expectEqual(EnqueueResult.queued, q.enqueue(f1, .drop_newest));

    const f2: Frame = .{
        .topic = try allocator.dupe(u8, "t"),
        .payload = try allocator.dupe(u8, "c"),
        .timestamp = 0,
        .enqueued_ms = 0,
    };
    try std.testing.expectEqual(EnqueueResult.rejected_newest, q.enqueue(f2, .drop_newest));
    f2.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 2), q.depth());
    const head = q.tryPop().?;
    defer head.deinit(allocator);
    try std.testing.expectEqualStrings("a", head.payload);
}

test "roundCapacity" {
    try std.testing.expectEqual(@as(u32, 2), roundCapacity(0));
    try std.testing.expectEqual(@as(u32, 2), roundCapacity(1));
    try std.testing.expectEqual(@as(u32, 2), roundCapacity(2));
    try std.testing.expectEqual(@as(u32, 4), roundCapacity(3));
    try std.testing.expectEqual(@as(u32, 8), roundCapacity(5));
    try std.testing.expectEqual(@as(u32, 1024), roundCapacity(1000));
    try std.testing.expectEqual(@as(u32, 1) << 31, roundCapacity(std.math.maxInt(u32)));
}
