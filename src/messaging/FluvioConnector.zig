//! Fluvio streaming platform connector.
//!
//! Interfaces with Fluvio via the `fluvio` CLI binary, or via an injected
//! `Transport` (see `FluvioNative.zig`). Without either, every operation
//! returns `error.FluvioUnavailable` — there is no log-and-succeed stub
//! (same honesty contract as the removed `MessageQueue` redis/kafka arms).
//!
//! Fluvio produces key-value records to topics; this connector wraps
//! produce, consume, and topic management operations.

const std = @import("std");
const builtin = @import("builtin");
const Time = @import("../core/Time.zig");

pub const Record = struct {
    key: []const u8,
    value: []const u8,
    offset: i64,
    timestamp: i64,
};

pub const FluvioConfig = struct {
    /// Fluvio cluster URL (for HTTP fallback / profile selection)
    url: ?[]const u8 = null,
    /// Fluvio profile name to use with `fluvio profile`
    profile: ?[]const u8 = null,
    /// Timeout for CLI operations in milliseconds (not enforced)
    timeout_ms: u64 = 10_000,
};

/// Pluggable delivery transport. `null` uses the `fluvio` CLI; apps can
/// inject a native transport (see `FluvioNative.zig`) or their own protocol
/// implementation (e.g. the full Fluvio SC/SPU wire protocol).
pub const Transport = struct {
    ptr: *anyopaque,
    produceFn: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, topic: []const u8, key: []const u8, value: []const u8) anyerror!void,
    consumeFn: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, topic: []const u8, offset: i64) anyerror![]Record,
    listTopicsFn: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io) anyerror![]const []const u8,
    createTopicFn: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, name: []const u8, partitions: u16) anyerror!void,
};

pub const FluvioConnector = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    io: std.Io,
    config: FluvioConfig,
    cli_available: bool = false,
    /// When set, all operations go through this transport instead of the CLI.
    transport: ?Transport = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: FluvioConfig) !Self {
        var self = Self{
            .allocator = allocator,
            .io = io,
            .config = config,
        };
        self.cli_available = detectFluvioCli(allocator, io);
        return self;
    }

    pub fn deinit(self: *Self) void {
        self.* = undefined;
    }

    /// Check whether the fluvio CLI is available.
    pub fn isAvailable(self: *const Self) bool {
        return self.cli_available;
    }

    /// Produce a record to a topic. Format: key \t value per line on stdin.
    ///
    /// CLI path uses `fluvio produce <topic>` with an argv array and pipes the
    /// record on stdin — never `sh -c` interpolation (key/value/topic are
    /// untrusted application data).
    pub fn produce(self: *Self, topic: []const u8, key: []const u8, value: []const u8) !void {
        if (self.transport) |t| {
            return t.produceFn(t.ptr, self.allocator, self.io, topic, key, value);
        }
        if (!self.cli_available) return error.FluvioUnavailable;
        if (std.mem.indexOfAny(u8, topic, "\x00\r\n") != null or
            std.mem.indexOfAny(u8, key, "\x00\t\r\n") != null or
            std.mem.indexOfAny(u8, value, "\x00\r\n") != null)
            return error.FluvioInvalidArgument;

        const line = try self.allocator.print("{s}\t{s}\n", .{ key, value });
        defer self.allocator.free(line);

        const result = try runWithStdin(self.allocator, self.io, &.{ "fluvio", "produce", topic }, line);
        defer {
            self.allocator.free(result.stdout);
            self.allocator.free(result.stderr);
        }

        if (!result.term.success()) {
            std.log.err("[Fluvio] produce failed: {s}", .{result.stderr});
            return error.FluvioError;
        }
    }

    /// Consume records from a topic starting at the given offset.
    /// Uses `fluvio consume <topic> -B -o <offset>` (from-beginning + offset).
    /// Caller owns returned memory.
    pub fn consume(self: *Self, topic: []const u8, offset: i64) ![]Record {
        if (self.transport) |t| {
            return t.consumeFn(t.ptr, self.allocator, self.io, topic, offset);
        }
        if (!self.cli_available) return error.FluvioUnavailable;

        var offset_buf: [32]u8 = undefined;
        const offset_str = try std.fmt.bufPrint(&offset_buf, "{d}", .{offset});

        const result = try std.process.run(self.allocator, self.io, .{
            .argv = &.{ "fluvio", "consume", topic, "-B", "-o", offset_str },
        });
        defer {
            self.allocator.free(result.stdout);
            self.allocator.free(result.stderr);
        }

        if (!result.term.success()) {
            std.log.err("[Fluvio] consume failed: {s}", .{result.stderr});
            return error.FluvioError;
        }

        return parseConsumeOutput(self.allocator, result.stdout);
    }

    /// List all topics.
    /// Caller owns returned memory.
    pub fn listTopics(self: *Self) ![]const []const u8 {
        if (self.transport) |t| {
            return t.listTopicsFn(t.ptr, self.allocator, self.io);
        }
        if (!self.cli_available) return error.FluvioUnavailable;

        const result = try std.process.run(self.allocator, self.io, .{
            .argv = &.{ "fluvio", "topic", "list" },
        });
        defer {
            self.allocator.free(result.stdout);
            self.allocator.free(result.stderr);
        }

        if (!result.term.success()) {
            std.log.err("[Fluvio] listTopics failed: {s}", .{result.stderr});
            return error.FluvioError;
        }

        return parseTopicList(self.allocator, result.stdout);
    }

    /// Create a new topic with the given number of partitions.
    pub fn createTopic(self: *Self, name: []const u8, partitions: u16) !void {
        if (self.transport) |t| {
            return t.createTopicFn(t.ptr, self.allocator, self.io, name, partitions);
        }
        if (!self.cli_available) return error.FluvioUnavailable;

        var part_buf: [16]u8 = undefined;
        const part_str = try std.fmt.bufPrint(&part_buf, "{d}", .{partitions});

        const result = try std.process.run(self.allocator, self.io, .{
            .argv = &.{ "fluvio", "topic", "create", name, "-p", part_str },
        });
        defer {
            self.allocator.free(result.stdout);
            self.allocator.free(result.stderr);
        }

        if (!result.term.success()) {
            std.log.err("[Fluvio] createTopic failed: {s}", .{result.stderr});
            return error.FluvioError;
        }
    }

    fn detectFluvioCli(allocator: std.mem.Allocator, io: std.Io) bool {
        const result = std.process.run(allocator, io, .{
            .argv = &.{ "which", "fluvio" },
        }) catch return false;
        defer {
            allocator.free(result.stdout);
            allocator.free(result.stderr);
        }
        return result.term.success() and result.stdout.len > 0;
    }
};

/// Like `std.process.run`, but feeds `stdin_bytes` on a pipe then closes it
/// before draining stdout/stderr. Used so produce never builds a shell string.
fn runWithStdin(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    stdin_bytes: []const u8,
) !std.process.RunResult {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    // Reap on any early return; after a successful `wait` this is a no-op.
    defer child.kill(io);

    // Close stdin immediately after writing so the child observes EOF before
    // we drain stdout/stderr (leaving it deferred until function exit deadlocks
    // any child that reads stdin until EOF, such as `fluvio produce`).
    {
        const stdin = child.stdin orelse return error.FluvioError;
        child.stdin = null;
        defer stdin.close(io);
        try stdin.writeStreamingAll(io, stdin_bytes);
    }

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(allocator, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    while (multi_reader.fill(64, .none)) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try multi_reader.checkAnyError();

    const term = try child.wait(io);
    const stdout_slice = try multi_reader.toOwnedSlice(0);
    errdefer allocator.free(stdout_slice);
    const stderr_slice = try multi_reader.toOwnedSlice(1);
    errdefer allocator.free(stderr_slice);

    return .{
        .stdout = stdout_slice,
        .stderr = stderr_slice,
        .term = term,
    };
}

// ── CLI output parsers ──

/// Parse `fluvio consume` output into Record slices.
/// Expected format: lines like `key\tvalue` or `[timestamp] key\tvalue`.
fn parseConsumeOutput(allocator: std.mem.Allocator, stdout: []const u8) ![]Record {
    var records = std.ArrayList(Record).empty;
    errdefer {
        for (records.items) |r| {
            allocator.free(r.key);
            allocator.free(r.value);
        }
        records.deinit(allocator);
    }

    var offset_counter: i64 = 0;

    var line_iter = std.mem.splitScalar(u8, stdout, '\n');
    while (line_iter.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \r\t");
        if (line.len == 0) continue;

        // Try to parse "[timestamp] key\tvalue" or just "key\tvalue"
        var key: []const u8 = undefined;
        var value: []const u8 = undefined;
        var timestamp: i64 = Time.monotonicNowMilliseconds();

        if (line[0] == '[') {
            // [timestamp] rest
            const bracket_end = std.mem.indexOfScalar(u8, line, ']') orelse continue;
            const ts_str = line[1..bracket_end];
            timestamp = std.fmt.parseInt(i64, ts_str, 10) catch timestamp;
            const rest = std.mem.trim(u8, line[bracket_end + 1 ..], " \t");
            if (std.mem.indexOfScalar(u8, rest, '\t')) |tab_idx| {
                key = rest[0..tab_idx];
                value = rest[tab_idx + 1 ..];
            } else {
                key = rest;
                value = "";
            }
        } else {
            if (std.mem.indexOfScalar(u8, line, '\t')) |tab_idx| {
                key = line[0..tab_idx];
                value = line[tab_idx + 1 ..];
            } else {
                key = "";
                value = line;
            }
        }

        // Dupe into locals first: inline in `append`'s argument list, a
        // failing second dupe (or the append's own growth) stranded the
        // first copy — nothing still named it.
        const key_copy = try allocator.dupe(u8, key);
        errdefer allocator.free(key_copy);
        const value_copy = try allocator.dupe(u8, value);
        errdefer allocator.free(value_copy);
        try records.append(allocator, .{
            .key = key_copy,
            .value = value_copy,
            .offset = offset_counter,
            .timestamp = timestamp,
        });
        offset_counter += 1;
    }

    return try records.toOwnedSlice(allocator);
}

/// Parse `fluvio topic list` output into topic name slices.
fn parseTopicList(allocator: std.mem.Allocator, stdout: []const u8) ![]const []const u8 {
    var topics = std.ArrayList([]const u8).empty;
    errdefer {
        for (topics.items) |t| allocator.free(t);
        topics.deinit(allocator);
    }

    var line_iter = std.mem.splitScalar(u8, stdout, '\n');
    while (line_iter.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \r\t");
        if (line.len == 0) continue;
        // Skip header lines
        if (std.mem.startsWith(u8, line, "NAME")) continue;

        // First whitespace-delimited token is the topic name
        const name_end = std.mem.indexOfAnyPos(u8, line, 0, " \t") orelse line.len;
        const name = line[0..name_end];
        if (name.len > 0) {
            const copy = try allocator.dupe(u8, name);
            errdefer allocator.free(copy);
            try topics.append(allocator, copy);
        }
    }

    return try topics.toOwnedSlice(allocator);
}

// ── Tests ──

test "FluvioConnector init and deinit" {
    const allocator = std.testing.allocator;
    var connector = try FluvioConnector.init(allocator, std.testing.io, .{});
    defer connector.deinit();
    // Availability depends on whether fluvio CLI is installed
    _ = connector.isAvailable();
}

test "FluvioConnector fails closed without CLI or transport" {
    const allocator = std.testing.allocator;
    var connector = try FluvioConnector.init(allocator, std.testing.io, .{});
    defer connector.deinit();
    // Force the no-backend shape even when a host happens to have `fluvio`.
    connector.cli_available = false;
    connector.transport = null;

    try std.testing.expectError(error.FluvioUnavailable, connector.produce("t", "k", "v"));
    try std.testing.expectError(error.FluvioUnavailable, connector.consume("t", 0));
    try std.testing.expectError(error.FluvioUnavailable, connector.listTopics());
    try std.testing.expectError(error.FluvioUnavailable, connector.createTopic("t", 1));
}

test "FluvioConnector produce rejects NUL in topic/key/value before spawning" {
    const allocator = std.testing.allocator;
    var connector = try FluvioConnector.init(allocator, std.testing.io, .{});
    defer connector.deinit();
    // Pretend CLI is present so we exercise the argument gate, not Unavailable.
    connector.cli_available = true;
    connector.transport = null;

    try std.testing.expectError(error.FluvioInvalidArgument, connector.produce("t\x00x", "k", "v"));
    try std.testing.expectError(error.FluvioInvalidArgument, connector.produce("t", "k\x00", "v"));
    try std.testing.expectError(error.FluvioInvalidArgument, connector.produce("t", "k", "v\x00"));
}

test "FluvioConnector produce via transport never shells out" {
    const allocator = std.testing.allocator;
    const Ctx = struct {
        topic: []const u8 = "",
        key: []const u8 = "",
        value: []const u8 = "",
        fn produce(ptr: *anyopaque, _: std.mem.Allocator, _: std.Io, topic: []const u8, key: []const u8, value: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.topic = topic;
            self.key = key;
            self.value = value;
        }
        fn consume(_: *anyopaque, _: std.mem.Allocator, _: std.Io, _: []const u8, _: i64) anyerror![]Record {
            return error.FluvioUnavailable;
        }
        fn listTopics(_: *anyopaque, _: std.mem.Allocator, _: std.Io) anyerror![]const []const u8 {
            return error.FluvioUnavailable;
        }
        fn createTopic(_: *anyopaque, _: std.mem.Allocator, _: std.Io, _: []const u8, _: u16) anyerror!void {
            return error.FluvioUnavailable;
        }
    };
    var ctx: Ctx = .{};
    var connector = try FluvioConnector.init(allocator, std.testing.io, .{});
    defer connector.deinit();
    connector.cli_available = false;
    connector.transport = .{
        .ptr = &ctx,
        .produceFn = Ctx.produce,
        .consumeFn = Ctx.consume,
        .listTopicsFn = Ctx.listTopics,
        .createTopicFn = Ctx.createTopic,
    };
    // Metacharacters that would be dangerous under `sh -c` must arrive intact.
    try connector.produce("orders; rm -rf /", "k`id`", "v$(whoami)");
    try std.testing.expectEqualStrings("orders; rm -rf /", ctx.topic);
    try std.testing.expectEqualStrings("k`id`", ctx.key);
    try std.testing.expectEqualStrings("v$(whoami)", ctx.value);
}

test "FluvioConnector list topics" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const fluvio_url = if (std.c.getenv("FLUVIO_URL")) |ptr| std.mem.span(ptr) else null;
    if (fluvio_url == null or fluvio_url.?.len == 0) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var connector = try FluvioConnector.init(allocator, std.testing.io, .{});
    defer connector.deinit();

    if (!connector.isAvailable()) return error.SkipZigTest;

    const topics = try connector.listTopics();
    defer {
        for (topics) |t| allocator.free(t);
        allocator.free(topics);
    }
}

test "FluvioConnector produce and consume" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const fluvio_url = if (std.c.getenv("FLUVIO_URL")) |ptr| std.mem.span(ptr) else null;
    if (fluvio_url == null or fluvio_url.?.len == 0) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var connector = try FluvioConnector.init(allocator, std.testing.io, .{});
    defer connector.deinit();

    if (!connector.isAvailable()) return error.SkipZigTest;

    const test_topic = "zmodu-test";

    // Create topic (ignore if already exists)
    connector.createTopic(test_topic, 1) catch {};

    // Produce a record
    try connector.produce(test_topic, "hello", "world");

    // Consume from offset 0
    const records = try connector.consume(test_topic, 0);
    defer {
        for (records) |r| {
            allocator.free(r.key);
            allocator.free(r.value);
        }
        allocator.free(records);
    }

    // At minimum, our produced record should be there
    try std.testing.expect(records.len >= 1);
}

test "parseConsumeOutput - basic" {
    const allocator = std.testing.allocator;
    const output = "key1\tvalue1\nkey2\tvalue2\n";
    const records = try parseConsumeOutput(allocator, output);
    defer {
        for (records) |r| {
            allocator.free(r.key);
            allocator.free(r.value);
        }
        allocator.free(records);
    }
    try std.testing.expectEqual(@as(usize, 2), records.len);
    try std.testing.expectEqualStrings("key1", records[0].key);
    try std.testing.expectEqualStrings("value1", records[0].value);
    try std.testing.expectEqualStrings("key2", records[1].key);
    try std.testing.expectEqualStrings("value2", records[1].value);
}

test "parseConsumeOutput - with timestamps" {
    const allocator = std.testing.allocator;
    const output = "[1234567890] key1\tvalue1\n";
    const records = try parseConsumeOutput(allocator, output);
    defer {
        for (records) |r| {
            allocator.free(r.key);
            allocator.free(r.value);
        }
        allocator.free(records);
    }
    try std.testing.expectEqual(@as(usize, 1), records.len);
    try std.testing.expectEqualStrings("key1", records[0].key);
    try std.testing.expectEqualStrings("value1", records[0].value);
    try std.testing.expectEqual(@as(i64, 1234567890), records[0].timestamp);
}

// The record copies were made inline in `append`'s argument list, so a failing
// second dupe (or the append's own growth) stranded the first copy — only
// `error.OutOfMemory` reached the caller and nothing still named the leaked
// key. Held in locals with errdefers, every failure point gives the bytes back.
test "parseConsumeOutput frees partial copies when an allocation fails" {
    const output = "key1\tvalue1\nkey2\tvalue2\n";
    for (0..16) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        if (parseConsumeOutput(failing.allocator(), output)) |records| {
            for (records) |r| {
                failing.allocator().free(r.key);
                failing.allocator().free(r.value);
            }
            failing.allocator().free(records);
        } else |err| {
            try std.testing.expectEqual(@as(anyerror, error.OutOfMemory), err);
        }
        // Every allocation of this attempt came back, whichever copy failed.
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "parseTopicList - basic" {
    const allocator = std.testing.allocator;
    const output = "my-topic\nother-topic\n";
    const topics = try parseTopicList(allocator, output);
    defer {
        for (topics) |t| allocator.free(t);
        allocator.free(topics);
    }
    try std.testing.expectEqual(@as(usize, 2), topics.len);
    try std.testing.expectEqualStrings("my-topic", topics[0]);
    try std.testing.expectEqualStrings("other-topic", topics[1]);
}

test "FluvioConnector parse empty consume" {
    const allocator = std.testing.allocator;
    const records = try parseConsumeOutput(allocator, "");
    defer {
        for (records) |r| {
            allocator.free(r.key);
            allocator.free(r.value);
        }
        allocator.free(records);
    }
    try std.testing.expectEqual(@as(usize, 0), records.len);
}

test "FluvioConnector runWithStdin closes stdin before draining stdout" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const res = try runWithStdin(allocator, std.testing.io, &.{"cat"}, "hello\tworld\n");
    defer {
        allocator.free(res.stdout);
        allocator.free(res.stderr);
    }
    try std.testing.expect(res.term.success());
    try std.testing.expectEqualStrings("hello\tworld\n", res.stdout);
}

test "FluvioConnector produce rejects newline and tab smuggling" {
    const allocator = std.testing.allocator;
    var connector = try FluvioConnector.init(allocator, std.testing.io, .{});
    defer connector.deinit();
    connector.cli_available = true;
    connector.transport = null;

    try std.testing.expectError(error.FluvioInvalidArgument, connector.produce("t", "k\tbad", "v"));
    try std.testing.expectError(error.FluvioInvalidArgument, connector.produce("t", "k", "v\ninjected"));
    try std.testing.expectError(error.FluvioInvalidArgument, connector.produce("t\nbad", "k", "v"));
}
