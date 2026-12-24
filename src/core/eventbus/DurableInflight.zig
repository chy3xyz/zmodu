//! Opt-in durable journal for at-least-once inflight (#16 Phase 2).
//!
//! Append-only file of track/ack/expire records. On open, replay rebuilds an
//! `InflightWindow`. Compaction rewrites only live tracks. Never the default —
//! enable via `OutboundConfig.durable_inflight_path`.

const std = @import("std");
const Reliable = @import("ReliableDelivery.zig");

const InflightWindow = Reliable.InflightWindow;
const InflightFrame = Reliable.InflightFrame;

pub const magic: [4]u8 = .{ 'Z', 'M', 'R', 'I' };
pub const version: u16 = 1;

const Tag = enum(u8) {
    track = 1,
    ack = 2,
    expire = 3,
};

pub const DurableInflight = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    io: std.Io,
    path: []u8,
    file: std.Io.File,
    /// Bytes written since last compact (soft trigger).
    bytes_since_compact: u64 = 0,
    compact_after_bytes: u64 = 256 * 1024,

    pub fn open(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !Self {
        const owned = try allocator.dupe(u8, path);
        errdefer allocator.free(owned);

        // Ensure parent directory exists when path contains a slash.
        if (std.fs.path.dirname(path)) |dir| {
            std.Io.Dir.cwd().createDirPath(io, dir) catch |err| {
                if (err != error.PathAlreadyExists) return err;
            };
        }

        const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .read = true });
        errdefer file.close(io);

        const size = try file.length(io);
        if (size == 0) {
            var hdr: [6]u8 = undefined;
            @memcpy(hdr[0..4], &magic);
            std.mem.writeInt(u16, hdr[4..6], version, .little);
            try file.writeStreamingAll(io, &hdr);
            try file.sync(io);
        } else {
            var hdr: [6]u8 = undefined;
            const n = try file.readPositionalAll(io, &hdr, 0);
            if (n < 6 or !std.mem.eql(u8, hdr[0..4], &magic)) return error.BadDurableInflightMagic;
            const ver = std.mem.readInt(u16, hdr[4..6], .little);
            if (ver != version) return error.UnsupportedDurableInflightVersion;
        }

        return .{
            .allocator = allocator,
            .io = io,
            .path = owned,
            .file = file,
        };
    }

    pub fn deinit(self: *Self) void {
        self.file.sync(self.io) catch |err| {
            std.log.debug("[durable-inflight] sync on deinit: {}", .{err});
        };
        self.file.close(self.io);
        self.allocator.free(self.path);
        self.* = undefined;
    }

    pub fn appendTrack(
        self: *Self,
        seq: u64,
        peer_id: []const u8,
        topic: []const u8,
        payload: []const u8,
        timestamp: i64,
        attempts: u32,
        next_attempt_ms: i64,
    ) !void {
        if (peer_id.len > std.math.maxInt(u16) or topic.len > std.math.maxInt(u16) or payload.len > std.math.maxInt(u32))
            return error.RecordTooLarge;

        var list: std.ArrayList(u8) = .empty;
        defer list.deinit(self.allocator);
        try list.ensureTotalCapacity(self.allocator, 1 + 8 + 8 + 4 + 8 + 2 + 2 + 4 + peer_id.len + topic.len + payload.len);
        try list.append(self.allocator, @backingInt(Tag.track));
        try appendU64(&list, self.allocator, seq);
        try appendI64(&list, self.allocator, timestamp);
        try appendU32(&list, self.allocator, attempts);
        try appendI64(&list, self.allocator, next_attempt_ms);
        try appendU16(&list, self.allocator, @intCast(peer_id.len));
        try appendU16(&list, self.allocator, @intCast(topic.len));
        try appendU32(&list, self.allocator, @intCast(payload.len));
        try list.appendSlice(self.allocator, peer_id);
        try list.appendSlice(self.allocator, topic);
        try list.appendSlice(self.allocator, payload);
        try self.writeRecord(list.items);
    }

    pub fn appendAck(self: *Self, seq: u64) !void {
        var buf: [1 + 8]u8 = undefined;
        buf[0] = @backingInt(Tag.ack);
        std.mem.writeInt(u64, buf[1..9], seq, .little);
        try self.writeRecord(&buf);
    }

    pub fn appendExpire(self: *Self, seq: u64) !void {
        var buf: [1 + 8]u8 = undefined;
        buf[0] = @backingInt(Tag.expire);
        std.mem.writeInt(u64, buf[1..9], seq, .little);
        try self.writeRecord(&buf);
    }

    fn writeRecord(self: *Self, bytes: []const u8) !void {
        const end = try self.file.length(self.io);
        try self.file.writePositionalAll(self.io, bytes, end);
        try self.file.sync(self.io);
        self.bytes_since_compact += bytes.len;
    }

    /// Replay journal into an empty window (caller owns window).
    /// Returns how many frames were restored into `window`.
    pub fn recoverInto(self: *Self, window: *InflightWindow) !usize {
        const size = try self.file.length(self.io);
        if (size <= 6) return 0;
        const content = try self.allocator.alloc(u8, size);
        defer self.allocator.free(content);
        const n = try self.file.readPositionalAll(self.io, content, 0);
        if (n < 6) return 0;

        // seq → provisional frame (duped into window.allocator on commit to map)
        var live: std.AutoHashMap(u64, InflightFrame) = .init(self.allocator);
        defer {
            var it = live.iterator();
            while (it.next()) |e| e.value_ptr.deinit(self.allocator);
            live.deinit();
        }

        var off: usize = 6;
        while (off < n) {
            const tag = std.enums.fromInt(Tag, content[off]) orelse break;
            off += 1;
            switch (tag) {
                .track => {
                    if (n - off < 8 + 8 + 4 + 8 + 2 + 2 + 4) break;
                    const seq = std.mem.readInt(u64, content[off..][0..8], .little);
                    off += 8;
                    const timestamp = std.mem.readInt(i64, content[off..][0..8], .little);
                    off += 8;
                    const attempts = std.mem.readInt(u32, content[off..][0..4], .little);
                    off += 4;
                    const next_attempt_ms = std.mem.readInt(i64, content[off..][0..8], .little);
                    off += 8;
                    const peer_len = std.mem.readInt(u16, content[off..][0..2], .little);
                    off += 2;
                    const topic_len = std.mem.readInt(u16, content[off..][0..2], .little);
                    off += 2;
                    const payload_len = std.mem.readInt(u32, content[off..][0..4], .little);
                    off += 4;
                    const body_len = @as(usize, peer_len) + @as(usize, topic_len) + @as(usize, payload_len);
                    if (body_len > n - off) break;
                    const peer = content[off .. off + peer_len];
                    off += peer_len;
                    const topic = content[off .. off + topic_len];
                    off += topic_len;
                    const payload = content[off .. off + payload_len];
                    off += payload_len;

                    if (live.fetchRemove(seq)) |old| {
                        var f = old.value;
                        f.deinit(self.allocator);
                    }
                    const peer_copy = try self.allocator.dupe(u8, peer);
                    errdefer self.allocator.free(peer_copy);
                    const topic_copy = try self.allocator.dupe(u8, topic);
                    errdefer self.allocator.free(topic_copy);
                    const payload_copy = try self.allocator.dupe(u8, payload);
                    errdefer self.allocator.free(payload_copy);
                    try live.put(seq, .{
                        .seq = seq,
                        .topic = topic_copy,
                        .payload = payload_copy,
                        .timestamp = timestamp,
                        .peer_id = peer_copy,
                        .attempts = attempts,
                        .next_attempt_ms = next_attempt_ms,
                    });
                },
                .ack, .expire => {
                    if (off + 8 > n) break;
                    const seq = std.mem.readInt(u64, content[off..][0..8], .little);
                    off += 8;
                    if (live.fetchRemove(seq)) |old| {
                        var f = old.value;
                        f.deinit(self.allocator);
                    }
                },
            }
        }

        var restored: usize = 0;
        var it = live.iterator();
        while (it.next()) |e| {
            if (window.by_seq.count() >= window.max_inflight) break;
            const f = e.value_ptr.*;
            // Move ownership into window allocator (same allocator typically).
            const peer_copy = try window.allocator.dupe(u8, f.peer_id);
            errdefer window.allocator.free(peer_copy);
            const topic_copy = try window.allocator.dupe(u8, f.topic);
            errdefer window.allocator.free(topic_copy);
            const payload_copy = try window.allocator.dupe(u8, f.payload);
            errdefer window.allocator.free(payload_copy);
            if (window.by_seq.fetchRemove(f.seq)) |old| {
                var old_f = old.value;
                old_f.deinit(window.allocator);
            }
            try window.by_seq.put(f.seq, .{
                .seq = f.seq,
                .topic = topic_copy,
                .payload = payload_copy,
                .timestamp = f.timestamp,
                .peer_id = peer_copy,
                .attempts = f.attempts,
                .next_attempt_ms = f.next_attempt_ms,
            });
            restored += 1;
        }
        return restored;
    }

    /// Rewrite file with only frames still in `window`.
    pub fn compact(self: *Self, window: *const InflightWindow) !void {
        const tmp_path = try self.allocator.print("{s}.tmp", .{self.path});
        defer self.allocator.free(tmp_path);

        const cwd = std.Io.Dir.cwd();
        {
            const tmp = try cwd.createFile(self.io, tmp_path, .{ .truncate = true, .read = true });
            var tmp_open = true;
            errdefer {
                if (tmp_open) tmp.close(self.io);
                cwd.deleteFile(self.io, tmp_path) catch |err| {
                    std.log.debug("[durable-inflight] delete tmp on compact err: {}", .{err});
                };
            }

            var hdr: [6]u8 = undefined;
            @memcpy(hdr[0..4], &magic);
            std.mem.writeInt(u16, hdr[4..6], version, .little);
            try tmp.writeStreamingAll(self.io, &hdr);

            var it = window.by_seq.iterator();
            while (it.next()) |e| {
                const f = e.value_ptr;
                var list: std.ArrayList(u8) = .empty;
                defer list.deinit(self.allocator);
                try list.append(self.allocator, @backingInt(Tag.track));
                try appendU64(&list, self.allocator, f.seq);
                try appendI64(&list, self.allocator, f.timestamp);
                try appendU32(&list, self.allocator, f.attempts);
                try appendI64(&list, self.allocator, f.next_attempt_ms);
                try appendU16(&list, self.allocator, @intCast(f.peer_id.len));
                try appendU16(&list, self.allocator, @intCast(f.topic.len));
                try appendU32(&list, self.allocator, @intCast(f.payload.len));
                try list.appendSlice(self.allocator, f.peer_id);
                try list.appendSlice(self.allocator, f.topic);
                try list.appendSlice(self.allocator, f.payload);
                try tmp.writeStreamingAll(self.io, list.items);
            }
            try tmp.sync(self.io);
            tmp_open = false;
            tmp.close(self.io);
        }
        errdefer cwd.deleteFile(self.io, tmp_path) catch |err| {
            std.log.debug("[durable-inflight] delete tmp after rename err: {}", .{err});
        };

        // Atomically replace `self.path` before closing the old fd so a failed
        // rename or reopen never leaves `self.file` closed (double-close on
        // `deinit`) or deletes the old journal without its replacement.
        try std.Io.Dir.rename(cwd, tmp_path, cwd, self.path, self.io);
        const new_file = try cwd.createFile(self.io, self.path, .{ .truncate = false, .read = true });
        self.file.close(self.io);
        self.file = new_file;
        self.bytes_since_compact = 0;
    }

    /// Returns true when a compact completed successfully.
    pub fn maybeCompact(self: *Self, window: *const InflightWindow) bool {
        if (self.bytes_since_compact < self.compact_after_bytes) return false;
        self.compact(window) catch |err| {
            std.log.warn("[durable-inflight] compact failed: {}", .{err});
            return false;
        };
        return true;
    }
};

fn appendU64(list: *std.ArrayList(u8), allocator: std.mem.Allocator, v: u64) !void {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, v, .little);
    try list.appendSlice(allocator, &b);
}
fn appendI64(list: *std.ArrayList(u8), allocator: std.mem.Allocator, v: i64) !void {
    try appendU64(list, allocator, @bitCast(v));
}
fn appendU32(list: *std.ArrayList(u8), allocator: std.mem.Allocator, v: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    try list.appendSlice(allocator, &b);
}
fn appendU16(list: *std.ArrayList(u8), allocator: std.mem.Allocator, v: u16) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, v, .little);
    try list.appendSlice(allocator, &b);
}

test "DurableInflight track ack recover" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const path = "zmodu_test_durable_inflight.jrnl";
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};
    std.Io.Dir.cwd().deleteFile(io, path) catch {};

    {
        var d = try DurableInflight.open(allocator, io, path);
        defer d.deinit();
        try d.appendTrack(7, "peer-a", "orders", "body", 100, 1, 200);
        try d.appendTrack(8, "peer-a", "orders", "x", 101, 1, 201);
        try d.appendAck(7);
    }

    var window = InflightWindow.init(allocator, 64, 8, 1000);
    defer window.deinit();
    {
        var d = try DurableInflight.open(allocator, io, path);
        defer d.deinit();
        const n = try d.recoverInto(&window);
        try std.testing.expectEqual(@as(usize, 1), n);
    }
    try std.testing.expectEqual(@as(u32, 1), window.depth());
    try std.testing.expect(window.by_seq.contains(8));
    try std.testing.expect(!window.by_seq.contains(7));
}

test "DurableInflight compact drops acked" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const path = "zmodu_test_durable_compact.jrnl";
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};
    std.Io.Dir.cwd().deleteFile(io, path) catch {};

    var d = try DurableInflight.open(allocator, io, path);
    defer d.deinit();
    try d.appendTrack(1, "p", "t", "a", 1, 1, 10);
    try d.appendTrack(2, "p", "t", "b", 2, 1, 20);
    try d.appendAck(1);

    var window = InflightWindow.init(allocator, 64, 8, 1000);
    defer window.deinit();
    try std.testing.expectEqual(@as(usize, 1), try d.recoverInto(&window));
    try std.testing.expectEqual(@as(u32, 1), window.depth());
    try d.compact(&window);

    var window2 = InflightWindow.init(allocator, 64, 8, 1000);
    defer window2.deinit();
    try std.testing.expectEqual(@as(usize, 1), try d.recoverInto(&window2));
    try std.testing.expectEqual(@as(u32, 1), window2.depth());
    try std.testing.expect(window2.by_seq.contains(2));
}

test "DurableInflight recoverInto stops cleanly on corrupt tag byte" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const path = "zmodu_test_durable_corrupt.jrnl";
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};
    std.Io.Dir.cwd().deleteFile(io, path) catch {};

    {
        var d = try DurableInflight.open(allocator, io, path);
        defer d.deinit();
        try d.appendTrack(11, "p", "t", "ok", 1, 1, 10);
        // Append an invalid record tag byte (0xFF) simulating tail corruption.
        try d.writeRecord(&.{0xFF});
    }

    var window = InflightWindow.init(allocator, 64, 8, 1000);
    defer window.deinit();
    var d = try DurableInflight.open(allocator, io, path);
    defer d.deinit();
    try std.testing.expectEqual(@as(usize, 1), try d.recoverInto(&window));
    try std.testing.expect(window.by_seq.contains(11));
}
