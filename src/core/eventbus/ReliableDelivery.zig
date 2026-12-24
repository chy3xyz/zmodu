//! Opt-in at-least-once helper for `DistributedEventBus` (GitHub #16 / 1.0).
//!
//! **Phase 1 (landed):** in-memory `InflightWindow` + `__bus_ack` / retry.
//! Process restart drops unacked frames. Default bus path stays at-most-once;
//! enable via `OutboundConfig.delivery = .at_least_once`.
//!
//! **Phase 2:** `DurableInflight` journal via `OutboundConfig.durable_inflight_path`
//! (still opt-in); bus `admitSeq` + app `SourceSeqGate` for `(source, seq)`
//! idempotency — see `docs/reference/DISTRIBUTED.md`.
//!
//! Caps/acks also work on the **bare** (unauthenticated) path when both peers
//! enable at-least-once — trusted VPC / loopback only; production should use MAC.

const std = @import("std");
const Time = @import("../Time.zig");

pub const DeliveryMode = enum {
    /// Today's semantics: publish/enqueue success ≠ peer delivered.
    at_most_once,
    /// Keep frames until `__bus_ack` or retries exhausted (in-memory).
    at_least_once,
};

pub const InflightFrame = struct {
    seq: u64,
    topic: []u8,
    payload: []u8,
    timestamp: i64,
    peer_id: []u8,
    attempts: u32,
    next_attempt_ms: i64,

    pub fn deinit(self: InflightFrame, allocator: std.mem.Allocator) void {
        allocator.free(self.topic);
        allocator.free(self.payload);
        allocator.free(self.peer_id);
    }
};

/// Bounded map seq → inflight frame for one bus. Not thread-safe — callers
/// serialize with the bus write / drain path.
pub const InflightWindow = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    /// Max concurrent unacked frames (hard cap).
    max_inflight: u32,
    max_retries: u32,
    ack_timeout_ms: u32,
    by_seq: std.AutoHashMap(u64, InflightFrame),
    acked_total: u64 = 0,
    retry_total: u64 = 0,
    expired_total: u64 = 0,

    pub fn init(
        allocator: std.mem.Allocator,
        max_inflight: u32,
        max_retries: u32,
        ack_timeout_ms: u32,
    ) Self {
        return .{
            .allocator = allocator,
            .max_inflight = if (max_inflight == 0) 64 else max_inflight,
            .max_retries = if (max_retries == 0) 8 else max_retries,
            .ack_timeout_ms = if (ack_timeout_ms == 0) 1000 else ack_timeout_ms,
            .by_seq = std.AutoHashMap(u64, InflightFrame).init(allocator),
        };
    }

    pub fn deinit(self: *Self) void {
        var it = self.by_seq.iterator();
        while (it.next()) |e| e.value_ptr.deinit(self.allocator);
        self.by_seq.deinit();
        self.* = undefined;
    }

    pub fn depth(self: *const Self) u32 {
        return @intCast(self.by_seq.count());
    }

    /// Track a frame that just left the wire. Returns false if the window is full
    /// (caller keeps at-most-once for that frame — fail-open on capacity).
    pub fn track(
        self: *Self,
        seq: u64,
        peer_id: []const u8,
        topic: []const u8,
        payload: []const u8,
        timestamp: i64,
    ) !bool {
        if (self.by_seq.count() >= self.max_inflight) return false;
        if (self.by_seq.contains(seq)) return true;

        const peer_copy = try self.allocator.dupe(u8, peer_id);
        errdefer self.allocator.free(peer_copy);
        const topic_copy = try self.allocator.dupe(u8, topic);
        errdefer self.allocator.free(topic_copy);
        const payload_copy = try self.allocator.dupe(u8, payload);
        errdefer self.allocator.free(payload_copy);

        const now = Time.monotonicNowMilliseconds();
        const frame: InflightFrame = .{
            .seq = seq,
            .topic = topic_copy,
            .payload = payload_copy,
            .timestamp = timestamp,
            .peer_id = peer_copy,
            .attempts = 1,
            .next_attempt_ms = now +| @as(i64, self.ack_timeout_ms),
        };
        try self.by_seq.put(seq, frame);
        return true;
    }

    /// Clear one seq on `__bus_ack`. Returns true if it was tracked.
    pub fn ack(self: *Self, seq: u64) bool {
        if (self.by_seq.fetchRemove(seq)) |kv| {
            var frame = kv.value;
            frame.deinit(self.allocator);
            self.acked_total += 1;
            return true;
        }
        return false;
    }

    pub const Due = struct {
        seq: u64,
        peer_id: []const u8,
        topic: []const u8,
        payload: []const u8,
        timestamp: i64,
    };

    pub const CollectResult = struct {
        due: usize,
        expired: usize,
    };

    /// Collect frames whose `next_attempt_ms` has passed. Bumps attempts; removes
    /// entries that exceed `max_retries` (counts as expired). Caller must not
    /// free the returned slices — they still live in the map (or were freed on expire).
    /// `out` capacity should be >= depth. `expired_out` receives removed seqs
    /// (for durable journal tombstones); may be empty.
    pub fn collectDue(self: *Self, now_ms: i64, out: []Due, expired_out: []u64) CollectResult {
        var n: usize = 0;
        var expired_seqs: std.ArrayList(u64) = .empty;
        defer expired_seqs.deinit(self.allocator);

        var it = self.by_seq.iterator();
        while (it.next()) |e| {
            const f = e.value_ptr;
            if (f.next_attempt_ms > now_ms) continue;
            if (f.attempts >= self.max_retries) {
                expired_seqs.append(self.allocator, f.seq) catch |err| {
                    std.log.debug("[reliable] expired seq list append failed: {}", .{err});
                    continue;
                };
                continue;
            }
            if (n >= out.len) continue;
            f.attempts += 1;
            f.next_attempt_ms = now_ms +| @as(i64, self.ack_timeout_ms);
            self.retry_total += 1;
            out[n] = .{
                .seq = f.seq,
                .peer_id = f.peer_id,
                .topic = f.topic,
                .payload = f.payload,
                .timestamp = f.timestamp,
            };
            n += 1;
        }
        var expired_n: usize = 0;
        for (expired_seqs.items) |seq| {
            if (self.by_seq.fetchRemove(seq)) |kv| {
                var frame = kv.value;
                frame.deinit(self.allocator);
                self.expired_total += 1;
                if (expired_n < expired_out.len) {
                    expired_out[expired_n] = seq;
                }
                expired_n += 1;
            }
        }
        return .{ .due = n, .expired = expired_n };
    }
};

/// App-side receive dedupe helper (#16 Phase 2). The bus already drops
/// duplicate wire seqs via `acceptSeq` before subscriber dispatch; use this
/// when a handler has side effects keyed by `(source, seq)` outside that path
/// (e.g. after buffering, or for domain ids mirrored into seq).
pub const SourceSeqGate = struct {
    const Self = @This();
    allocator: std.mem.Allocator,
    high: std.StringHashMap(u64),

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{ .allocator = allocator, .high = std.StringHashMap(u64).init(allocator) };
    }

    pub fn deinit(self: *Self) void {
        var it = self.high.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.high.deinit();
        self.* = undefined;
    }

    /// Returns true if `seq` is strictly ahead of the last accepted for `source`
    /// (and records it). False = duplicate / replay — skip side effects.
    pub fn admit(self: *Self, source: []const u8, seq: u64) !bool {
        if (self.high.getPtr(source)) |prev| {
            if (seq <= prev.*) return false;
            prev.* = seq;
            return true;
        }
        const key = try self.allocator.dupe(u8, source);
        errdefer self.allocator.free(key);
        try self.high.put(key, seq);
        return true;
    }
};

/// Wire topic for end-to-end ack (#16). Payload is decimal `seq`.
pub const ack_topic = "__bus_ack";

/// Control topic: peer advertises wire capabilities after handshake (#21).
/// Payload `ack_v1` means the peer will emit `__bus_ack` when delivery is
/// at-least-once. Older peers ignore unknown topics; we never enter inflight
/// until we see this advertisement (avoids retry storms on mixed meshes).
pub const caps_topic = "__bus_caps";
pub const caps_payload_ack_v1 = "ack_v1";

pub fn parseAckPayload(payload: []const u8) ?u64 {
    if (payload.len == 0) return null;
    return std.fmt.parseInt(u64, payload, 10) catch null;
}

pub fn formatAckPayload(buf: *[32]u8, seq: u64) []const u8 {
    return std.fmt.bufPrint(buf, "{d}", .{seq}) catch "0";
}

test "InflightWindow track ack expire" {
    const allocator = std.testing.allocator;
    var w = InflightWindow.init(allocator, 2, 2, 10);
    defer w.deinit();

    try std.testing.expect(try w.track(1, "p", "t", "a", 0));
    try std.testing.expect(try w.track(2, "p", "t", "b", 0));
    try std.testing.expect(!(try w.track(3, "p", "t", "c", 0))); // full

    try std.testing.expect(w.ack(1));
    try std.testing.expect(!w.ack(1));
    try std.testing.expectEqual(@as(u32, 1), w.depth());

    // Force due: set next_attempt in the past via collectDue after timeout.
    // Manually age by collecting with large now.
    var due_buf: [4]InflightWindow.Due = undefined;
    // attempts starts at 1; max_retries=2 → one retry then expire
    var expired_buf: [4]u64 = undefined;
    const r1 = w.collectDue(Time.monotonicNowMilliseconds() + 100_000, &due_buf, &expired_buf);
    try std.testing.expect(r1.due == 1);
    // attempts was 1; after due → 2; next collect sees attempts>=max_retries → expire
    const r2 = w.collectDue(Time.monotonicNowMilliseconds() + 200_000, &due_buf, &expired_buf);
    try std.testing.expectEqual(@as(u32, 0), w.depth());
    try std.testing.expect(w.expired_total >= 1);
    try std.testing.expect(r2.expired >= 1);
}

test "parseAckPayload" {
    try std.testing.expectEqual(@as(?u64, 42), parseAckPayload("42"));
    try std.testing.expect(parseAckPayload("x") == null);
}

test "SourceSeqGate admit" {
    const allocator = std.testing.allocator;
    var g = SourceSeqGate.init(allocator);
    defer g.deinit();
    try std.testing.expect(try g.admit("a", 1));
    try std.testing.expect(!(try g.admit("a", 1)));
    try std.testing.expect(try g.admit("a", 2));
    try std.testing.expect(try g.admit("b", 1));
}
