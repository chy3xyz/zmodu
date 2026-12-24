//! Write-Ahead Log (WAL) for DistributedEventBus
//!
//! Durable message storage with segment-based rotation and binary serialization.
//! Uses std.Io.Dir / std.Io.File for Zig 0.16 compatibility.
//!
//! Key features:
//! - Segment-based storage with automatic rotation
//! - Sequence numbers for idempotent delivery
//! - Binary format: [seq][timestamp][topic_len][topic][payload_len][payload][source_len][source]
//! - fsync for durability per sync_mode config

const std = @import("std");
const Time = @import("../Time.zig");

pub const MAX_SEGMENT_SIZE: u64 = 64 * 1024 * 1024; // 64MB

pub const WALConfig = struct {
    dir_path: []const u8 = "data/wal",
    max_segment_size: u64 = MAX_SEGMENT_SIZE,
    max_segments: usize = 0,
    sync_mode: SyncMode = .fsync,
};

pub const SyncMode = enum { fsync, segment_sync, none };

pub const WAL = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    io: std.Io,
    config: WALConfig,

    segments: std.ArrayList(*Segment),
    current_segment: *Segment,
    next_segment_id: u64,
    wal_index: u64 = 0,
    committed_index: u64 = 0,

    pub const Segment = struct {
        id: u64,
        file: std.Io.File,
        path: []const u8,
        start_index: u64,
        end_index: u64,
        size_bytes: u64,
    };

    pub const Entry = struct {
        index: u64,
        timestamp_ms: i64,
        topic: []const u8,
        payload: []const u8,
        source_node: []const u8,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: WALConfig) !Self {
        // Ensure directory exists
        std.Io.Dir.cwd().createDirPath(io, config.dir_path) catch |err| {
            if (err != error.PathAlreadyExists) return err;
        };

        const segments = std.ArrayList(*Segment).empty;

        // Create initial segment
        const current = try createSegment(allocator, io, config.dir_path, 0);

        return .{
            .allocator = allocator,
            .io = io,
            .config = config,
            .segments = segments,
            .current_segment = current,
            .next_segment_id = 1,
            .wal_index = 0,
        };
    }

    pub fn deinit(self: *Self) void {
        for (self.segments.items) |seg| {
            seg.file.sync(self.io) catch |err| std.log.warn("[WAL] Failed to sync segment {d}: {}", .{ seg.id, err });
            seg.file.close(self.io);
            self.allocator.free(seg.path);
            self.allocator.destroy(seg);
        }
        self.current_segment.file.sync(self.io) catch |err| std.log.warn("[WAL] Failed to sync current segment: {}", .{err});
        self.current_segment.file.close(self.io);
        self.allocator.free(self.current_segment.path);
        self.allocator.destroy(self.current_segment);
        self.segments.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn append(self: *Self, entry: WALEntry) !u64 {
        self.wal_index +%= 1;
        const seq = self.wal_index;

        var buffer = std.ArrayList(u8).empty;
        defer buffer.deinit(self.allocator);
        try serializeEntry(entry, seq, self.allocator, &buffer);

        try self.current_segment.file.writePositionalAll(self.io, buffer.items, self.current_segment.size_bytes);
        self.current_segment.end_index = seq;
        self.current_segment.size_bytes +%= buffer.items.len;

        if (self.config.sync_mode == .fsync) {
            try self.current_segment.file.sync(self.io);
        }

        if (self.current_segment.size_bytes >= self.config.max_segment_size) {
            try self.rotateSegment();
        }

        return seq;
    }

    pub fn markCommitted(self: *Self, seq: u64) void {
        self.committed_index = @max(self.committed_index, seq);
    }

    pub fn lastIndex(self: Self) u64 {
        return self.wal_index;
    }

    pub fn lastCommittedIndex(self: Self) u64 {
        return self.committed_index;
    }

    pub fn readFrom(self: *Self, start_seq: u64) ![]Entry {
        var result = std.ArrayList(Entry).empty;
        errdefer {
            for (result.items) |entry| {
                self.allocator.free(entry.topic);
                self.allocator.free(entry.payload);
                self.allocator.free(entry.source_node);
            }
            result.deinit(self.allocator);
        }

        // Read closed segments first, then the active segment.
        for (self.segments.items) |seg| {
            try self.readSegmentEntries(seg, start_seq, &result);
        }
        try self.readSegmentEntries(self.current_segment, start_seq, &result);

        return try result.toOwnedSlice(self.allocator);
    }

    fn readSegmentEntries(self: *Self, seg: *Segment, start_seq: u64, result: *std.ArrayList(Entry)) !void {
        if (seg.size_bytes == 0) return;

        const content = try self.allocator.alloc(u8, seg.size_bytes);
        defer self.allocator.free(content);

        const read_len = try seg.file.readPositionalAll(self.io, content, 0);
        var offset: usize = 0;
        while (offset + @sizeOf(WALEntryHeader) <= read_len) {
            const header: WALEntryHeader = @bitCast(content[offset..][0..@sizeOf(WALEntryHeader)].*);
            // Widen u32 fields to usize with checked addition so corrupt headers
            // cannot overflow u32/usize and panic during crash recovery.
            const t_len: usize = header.topic_len;
            const p_len: usize = header.payload_len;
            const s_len: usize = header.source_len;
            const payload_total = std.math.add(usize, t_len, p_len) catch break;
            const body_total = std.math.add(usize, payload_total, s_len) catch break;
            const entry_size = std.math.add(usize, @sizeOf(WALEntryHeader), body_total) catch break;
            if (read_len - offset < entry_size) break;

            if (header.seq >= start_seq) {
                const topic = try self.allocator.dupe(u8, content[offset + @sizeOf(WALEntryHeader) ..][0..t_len]);
                errdefer self.allocator.free(topic);
                const payload = try self.allocator.dupe(u8, content[offset + @sizeOf(WALEntryHeader) + t_len ..][0..p_len]);
                errdefer self.allocator.free(payload);
                const source = try self.allocator.dupe(u8, content[offset + @sizeOf(WALEntryHeader) + t_len + p_len ..][0..s_len]);
                errdefer self.allocator.free(source);
                try result.append(self.allocator, .{
                    .index = header.seq,
                    .timestamp_ms = header.timestamp_ms,
                    .topic = topic,
                    .payload = payload,
                    .source_node = source,
                });
            }
            offset += entry_size;
        }
    }

    pub fn getUncommittedEntries(self: *Self) ![]Entry {
        const next_seq = std.math.add(u64, self.committed_index, 1) catch return try self.allocator.alloc(Entry, 0);
        return self.readFrom(next_seq);
    }

    pub fn cleanup(self: *Self, before_seq: u64) !usize {
        var removed: usize = 0;
        while (self.segments.items.len > 1) {
            const oldest = self.segments.items[0];
            if (oldest.end_index >= before_seq) break;
            if (oldest == self.current_segment) break;
            _ = self.segments.orderedRemove(0);
            try removeSegment(self.allocator, self.io, oldest);
            removed += 1;
        }
        return removed;
    }

    // ── private ──

    fn rotateSegment(self: *Self) !void {
        try self.current_segment.file.sync(self.io);

        // Keep `current_segment.file` open while it lives in `self.segments` so
        // `readFrom` can still read it and `removeSegment`/`deinit` close the fd
        // exactly once (closing here caused EBADF on readFrom and double-close on deinit).
        const new_seg = try createSegment(self.allocator, self.io, self.config.dir_path, self.next_segment_id);
        errdefer {
            new_seg.file.close(self.io);
            self.allocator.free(new_seg.path);
            self.allocator.destroy(new_seg);
        }
        try self.segments.append(self.allocator, self.current_segment);
        self.next_segment_id +%= 1;
        self.current_segment = new_seg;

        while (self.config.max_segments > 0 and self.segments.items.len >= self.config.max_segments) {
            const oldest = self.segments.orderedRemove(0);
            try removeSegment(self.allocator, self.io, oldest);
        }
    }
};

// ── file helpers ──

fn createSegment(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, id: u64) !*WAL.Segment {
    const path = try allocator.print("{s}/{:0>20}.wal", .{ dir, id });
    errdefer allocator.free(path);

    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .read = true });
    errdefer file.close(io);

    const seg = try allocator.create(WAL.Segment);
    seg.* = .{ .id = id, .file = file, .path = path, .start_index = 0, .end_index = 0, .size_bytes = 0 };
    return seg;
}

fn removeSegment(allocator: std.mem.Allocator, io: std.Io, seg: *WAL.Segment) !void {
    seg.file.close(io);
    std.Io.Dir.cwd().deleteFile(io, seg.path) catch |err| std.log.warn("[WAL] segment delete failed: {}", .{err});
    allocator.free(seg.path);
    allocator.destroy(seg);
}

/// Packed binary header for WAL entries (32 bytes with padding).
/// Zig 0.16 @sizeOf rounds packed structs to ABI alignment (8 bytes),
/// so we pad to 32 bytes for @bitCast compatibility.
const WALEntryHeader = packed struct {
    seq: u64,
    timestamp_ms: i64,
    topic_len: u32,
    payload_len: u32,
    source_len: u32,
    _pad: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(WALEntryHeader) == 32);
        std.debug.assert(@offsetOf(WALEntryHeader, "seq") == 0);
        std.debug.assert(@offsetOf(WALEntryHeader, "_pad") == 28);
    }
};

fn serializeEntry(entry: WALEntry, seq: u64, alloc: std.mem.Allocator, buf: *std.ArrayList(u8)) !void {
    const header = WALEntryHeader{
        .seq = seq,
        .timestamp_ms = entry.timestamp_ms,
        .topic_len = std.math.cast(u32, entry.topic.len) orelse return error.EntryTooLarge,
        .payload_len = std.math.cast(u32, entry.payload.len) orelse return error.EntryTooLarge,
        .source_len = std.math.cast(u32, entry.source_node.len) orelse return error.EntryTooLarge,
    };
    const header_bytes: [@sizeOf(WALEntryHeader)]u8 = @bitCast(header);
    try buf.appendSlice(alloc, &header_bytes);
    try buf.appendSlice(alloc, entry.topic);
    try buf.appendSlice(alloc, entry.payload);
    try buf.appendSlice(alloc, entry.source_node);
}

pub const WALEntry = struct {
    topic: []const u8,
    payload: []const u8,
    source_node: []const u8,
    timestamp_ms: i64 = 0,
};

// ── Tests ──

/// Unique per process: `zig build test` runs its six test binaries in parallel,
/// and two of them sharing a fixed relative directory delete each other's
/// segments mid-test (observed as `error.FileNotFound` from `createSegment`).
fn testWalDir(comptime base: []const u8, buf: *[64]u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "{s}_{d}", .{ base, std.c.getpid() });
}

fn scrubTestWalDir(path: []const u8) void {
    std.Io.Dir.cwd().deleteTree(std.testing.io, path) catch |err| {
        std.log.debug("test wal dir cleanup failed ({s}): {s}", .{ path, @errorName(err) });
    };
}

test "WAL init and basic append" {
    const allocator = std.testing.allocator;

    var dir_buf: [64]u8 = undefined;
    const wal_dir = try testWalDir("wal_test", &dir_buf);
    scrubTestWalDir(wal_dir);
    defer scrubTestWalDir(wal_dir);

    const config = WALConfig{ .dir_path = wal_dir, .max_segment_size = 1024 * 1024 };
    var wal = try WAL.init(allocator, std.testing.io, config);
    defer wal.deinit();

    try std.testing.expectEqual(@as(u64, 0), wal.lastIndex());

    const seq = try wal.append(.{ .topic = "test", .payload = "hello", .source_node = "n1" });
    try std.testing.expectEqual(@as(u64, 1), seq);
}

test "WAL multi-append and commit tracking" {
    const allocator = std.testing.allocator;

    var dir_buf: [64]u8 = undefined;
    const wal_dir = try testWalDir("wal_test2", &dir_buf);
    scrubTestWalDir(wal_dir);
    defer scrubTestWalDir(wal_dir);

    const config = WALConfig{ .dir_path = wal_dir, .max_segment_size = 1024 * 1024 };
    var wal = try WAL.init(allocator, std.testing.io, config);
    defer wal.deinit();

    for (0..5) |i| {
        const payload = try allocator.print("msg-{d}", .{i});
        defer allocator.free(payload);
        _ = try wal.append(.{ .topic = "test", .payload = payload, .source_node = "n1" });
    }

    try std.testing.expectEqual(@as(u64, 5), wal.lastIndex());

    wal.markCommitted(3);
    try std.testing.expectEqual(@as(u64, 3), wal.lastCommittedIndex());
}

test "WAL readFrom replays entries from start sequence" {
    const allocator = std.testing.allocator;

    var dir_buf: [64]u8 = undefined;
    const wal_dir = try testWalDir("wal_test_replay", &dir_buf);
    scrubTestWalDir(wal_dir);
    defer scrubTestWalDir(wal_dir);

    const config = WALConfig{ .dir_path = wal_dir, .max_segment_size = 1024 * 1024 };
    var wal = try WAL.init(allocator, std.testing.io, config);
    defer wal.deinit();

    _ = try wal.append(.{ .topic = "orders", .payload = "a", .source_node = "n1" });
    _ = try wal.append(.{ .topic = "orders", .payload = "b", .source_node = "n1" });
    _ = try wal.append(.{ .topic = "orders", .payload = "c", .source_node = "n1" });

    wal.markCommitted(1);

    const entries = try wal.readFrom(wal.lastCommittedIndex() + 1);
    defer {
        for (entries) |entry| {
            allocator.free(entry.topic);
            allocator.free(entry.payload);
            allocator.free(entry.source_node);
        }
        allocator.free(entries);
    }

    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("b", entries[0].payload);
    try std.testing.expectEqualStrings("c", entries[1].payload);
}

test "WAL rotation keeps rotated segments readable and deinit does not double-close fds" {
    const allocator = std.testing.allocator;

    var dir_buf: [64]u8 = undefined;
    const wal_dir = try testWalDir("wal_test_rotate", &dir_buf);
    scrubTestWalDir(wal_dir);
    defer scrubTestWalDir(wal_dir);

    // Tiny max_segment_size forces rotation after every single append.
    const config = WALConfig{ .dir_path = wal_dir, .max_segment_size = 32, .sync_mode = .none };
    var wal = try WAL.init(allocator, std.testing.io, config);
    defer wal.deinit();

    _ = try wal.append(.{ .topic = "t", .payload = "one", .source_node = "n1" });
    _ = try wal.append(.{ .topic = "t", .payload = "two", .source_node = "n1" });
    _ = try wal.append(.{ .topic = "t", .payload = "three", .source_node = "n1" });
    try std.testing.expect(wal.segments.items.len >= 2);

    // Previously failed with EBADF because rotateSegment closed the rotated file.
    const entries = try wal.readFrom(1);
    defer {
        for (entries) |entry| {
            allocator.free(entry.topic);
            allocator.free(entry.payload);
            allocator.free(entry.source_node);
        }
        allocator.free(entries);
    }
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqualStrings("one", entries[0].payload);
    try std.testing.expectEqualStrings("two", entries[1].payload);
    try std.testing.expectEqualStrings("three", entries[2].payload);
}
