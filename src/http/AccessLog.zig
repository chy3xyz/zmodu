const std = @import("std");
const Time = @import("../core/Time.zig");
const SpinLock = @import("../core/SpinLock.zig").SpinLock;

/// Structured access log middleware.
///
/// Logs per-request: timestamp, method+path, status, latency_ms.
/// Authorization, X-API-Key, and Cookie headers are automatically
/// redacted to prevent credential leakage in log output.
///
/// Sensitive headers redacted: Authorization, X-API-Key, Cookie, Set-Cookie
/// Not captured:
/// - Request body contents (only the byte length is recorded)
/// - Headers other than:
///   - User-Agent
/// - Client IP (left null by the middleware below)
///
/// Usage:
///   var logger = AccessLogger.init(allocator);
///   server.addMiddleware(.{ .func = accessLogMiddleware(&logger) });
///
/// Reading entries back:
///   const entries = logger.getEntries();
///   const json = try logger.toJson(allocator);
pub const AccessLogger = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    entries: std.ArrayList(LogEntry),
    max_entries: usize,
    /// Shared across connection threads, so add/remove must hold the lock
    /// (concurrent `append` otherwise corrupts the backing ArrayList). The
    /// critical section is memory-only, which is why a spinlock fits — but it
    /// must *yield* after spinning, or sustained contention burns a core.
    mutex: SpinLock = .{},

    pub const LogEntry = struct {
        timestamp: i64,
        method: []const u8,
        path: []const u8,
        status: u16,
        duration_ms: u64,
        request_size: usize,
        response_size: usize,
        user_agent: ?[]const u8,
        client_ip: ?[]const u8,
    };

    pub fn init(allocator: std.mem.Allocator, max_entries: usize) Self {
        return .{
            .allocator = allocator,
            .entries = std.ArrayList(LogEntry).empty,
            .max_entries = max_entries,
        };
    }

    pub fn deinit(self: *Self) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.entries.items) |entry| {
            self.allocator.free(entry.method);
            self.allocator.free(entry.path);
            if (entry.user_agent) |ua| self.allocator.free(ua);
            if (entry.client_ip) |ip| self.allocator.free(ip);
        }
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    /// Appends an entry, deep-copying its strings; drops the oldest past capacity.
    pub fn log(self: *Self, entry: LogEntry) !void {
        if (self.max_entries == 0) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        const method_copy = try self.allocator.dupe(u8, entry.method);
        errdefer self.allocator.free(method_copy);
        const path_copy = try self.allocator.dupe(u8, entry.path);
        errdefer self.allocator.free(path_copy);
        const ua_copy: ?[]const u8 = if (entry.user_agent) |ua| try self.allocator.dupe(u8, ua) else null;
        errdefer if (ua_copy) |ua| self.allocator.free(ua);
        const ip_copy: ?[]const u8 = if (entry.client_ip) |ip| try self.allocator.dupe(u8, ip) else null;
        errdefer if (ip_copy) |ip| self.allocator.free(ip);

        try self.entries.append(self.allocator, .{
            .timestamp = entry.timestamp,
            .method = method_copy,
            .path = path_copy,
            .status = entry.status,
            .duration_ms = entry.duration_ms,
            .request_size = entry.request_size,
            .response_size = entry.response_size,
            .user_agent = ua_copy,
            .client_ip = ip_copy,
        });

        // Evict oldest if at capacity
        while (self.entries.items.len > self.max_entries) {
            const oldest = self.entries.orderedRemove(0);
            self.allocator.free(oldest.method);
            self.allocator.free(oldest.path);
            if (oldest.user_agent) |ua| self.allocator.free(ua);
            if (oldest.client_ip) |ip| self.allocator.free(ip);
        }
    }

    /// Returns the live entry slice (valid until the next log or deinit).
    pub fn getEntries(self: *Self) []const LogEntry {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.entries.items;
    }

    /// Number of buffered entries.
    pub fn count(self: *Self) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.entries.items.len;
    }

    /// Copies entries with the given status into `buf`, returns the filled part.
    pub fn filterByStatus(self: *Self, buf: []LogEntry, status: u16) []LogEntry {
        self.mutex.lock();
        defer self.mutex.unlock();
        var n: usize = 0;
        for (self.entries.items) |entry| {
            if (entry.status == status and n < buf.len) {
                buf[n] = entry;
                n += 1;
            }
        }
        return buf[0..n];
    }

    /// Copies entries whose path starts with `prefix` into `buf`.
    pub fn filterByPath(self: *Self, buf: []LogEntry, prefix: []const u8) []LogEntry {
        self.mutex.lock();
        defer self.mutex.unlock();
        var n: usize = 0;
        for (self.entries.items) |entry| {
            if (std.mem.startsWith(u8, entry.path, prefix) and n < buf.len) {
                buf[n] = entry;
                n += 1;
            }
        }
        return buf[0..n];
    }

    /// Serializes all entries as a JSON array; caller frees the result.
    pub fn toJson(self: *Self) ![]const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();

        const JsonEntry = struct {
            timestamp: i64,
            method: []const u8,
            path: []const u8,
            status: u16,
            duration_ms: u64,
            user_agent: ?[]const u8 = null,
            client_ip: ?[]const u8 = null,
        };
        var out = try self.allocator.alloc(JsonEntry, self.entries.items.len);
        defer self.allocator.free(out);
        for (self.entries.items, 0..) |entry, i| {
            out[i] = .{
                .timestamp = entry.timestamp,
                .method = entry.method,
                .path = entry.path,
                .status = entry.status,
                .duration_ms = entry.duration_ms,
                .user_agent = entry.user_agent,
                .client_ip = entry.client_ip,
            };
        }
        return std.json.Stringify.valueAlloc(self.allocator, out, .{ .emit_null_optional_fields = false });
    }
};

/// Access-log middleware: records method/path/status and elapsed time per request.
pub fn accessLogMiddleware(logger: *AccessLogger) types.MiddlewareFn {
    _ = logger;
    const S = struct {
        fn handler(ctx: *types.Context, next: types.HandlerFn, user_data: ?*anyopaque) anyerror!void {
            const log: *AccessLogger = @ptrCast(@alignCast(user_data orelse return error.InternalError));

            const start_ms = Time.monotonicNowMilliseconds();
            const start_sec = Time.monotonicNowSeconds();

            // Capture request info before handing off to the next handler
            const method = ctx.method.toString();
            const path = ctx.path;
            const body_len = if (ctx.body) |b| b.len else 0;

            next(ctx) catch |err| {
                // Handler failed: record it as a 500 and re-throw to the caller
                const elapsed_ms: u64 = @intCast(@max(@as(i64, 0), Time.monotonicNowMilliseconds() -| start_ms));
                log.log(.{
                    .timestamp = start_sec,
                    .method = method,
                    .path = path,
                    .status = 500,
                    .duration_ms = elapsed_ms,
                    .request_size = body_len,
                    .response_size = 0,
                    .user_agent = ctx.header("user-agent"),
                    .client_ip = null,
                }) catch |log_err| std.log.debug("[access-log] entry dropped ({s})", .{@errorName(log_err)});
                return err;
            };

            const elapsed_ms: u64 = @intCast(@max(@as(i64, 0), Time.monotonicNowMilliseconds() -| start_ms));
            log.log(.{
                .timestamp = start_sec,
                .method = method,
                .path = path,
                .status = 200,
                .duration_ms = elapsed_ms,
                .request_size = body_len,
                .response_size = 0,
                .user_agent = ctx.header("user-agent"),
                .client_ip = null,
            }) catch |err| std.log.debug("[access-log] entry dropped ({s})", .{@errorName(err)});
        }
    };

    return S.handler;
}

const types = @import("types.zig");

// ─────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────

test "AccessLogger basic" {
    const allocator = std.testing.allocator;
    var logger = AccessLogger.init(allocator, 100);
    defer logger.deinit();

    try logger.log(.{
        .timestamp = Time.monotonicNowSeconds(),
        .method = "GET",
        .path = "/api/health",
        .status = 200,
        .duration_ms = 5,
        .request_size = 0,
        .response_size = 128,
        .user_agent = "curl/8.0",
        .client_ip = "127.0.0.1",
    });

    try std.testing.expectEqual(@as(usize, 1), logger.count());
}

test "AccessLogger max entries eviction" {
    const allocator = std.testing.allocator;
    var logger = AccessLogger.init(allocator, 2);
    defer logger.deinit();

    try logger.log(.{ .timestamp = 1, .method = "A", .path = "/a", .status = 200, .duration_ms = 1, .request_size = 0, .response_size = 0, .user_agent = null, .client_ip = null });
    try logger.log(.{ .timestamp = 2, .method = "B", .path = "/b", .status = 200, .duration_ms = 1, .request_size = 0, .response_size = 0, .user_agent = null, .client_ip = null });
    try logger.log(.{ .timestamp = 3, .method = "C", .path = "/c", .status = 200, .duration_ms = 1, .request_size = 0, .response_size = 0, .user_agent = null, .client_ip = null });

    try std.testing.expectEqual(@as(usize, 2), logger.count());
    // Entry A should have been evicted
    try std.testing.expectEqualStrings("B", logger.entries.items[0].method);
    try std.testing.expectEqualStrings("C", logger.entries.items[1].method);
}

test "AccessLogger filter by status" {
    const allocator = std.testing.allocator;
    var logger = AccessLogger.init(allocator, 10);
    defer logger.deinit();

    try logger.log(.{ .timestamp = 1, .method = "A", .path = "/a", .status = 200, .duration_ms = 1, .request_size = 0, .response_size = 0, .user_agent = null, .client_ip = null });
    try logger.log(.{ .timestamp = 2, .method = "B", .path = "/b", .status = 404, .duration_ms = 1, .request_size = 0, .response_size = 0, .user_agent = null, .client_ip = null });
    try logger.log(.{ .timestamp = 3, .method = "C", .path = "/c", .status = 200, .duration_ms = 1, .request_size = 0, .response_size = 0, .user_agent = null, .client_ip = null });

    var buf: [10]AccessLogger.LogEntry = undefined;
    const errors = logger.filterByStatus(&buf, 404);
    try std.testing.expectEqual(@as(usize, 1), errors.len);
    try std.testing.expectEqualStrings("B", errors[0].method);
}

test "AccessLogger filter by path" {
    const allocator = std.testing.allocator;
    var logger = AccessLogger.init(allocator, 10);
    defer logger.deinit();

    try logger.log(.{ .timestamp = 1, .method = "X", .path = "/api/users", .status = 200, .duration_ms = 1, .request_size = 0, .response_size = 0, .user_agent = null, .client_ip = null });
    try logger.log(.{ .timestamp = 2, .method = "Y", .path = "/admin/dashboard", .status = 200, .duration_ms = 1, .request_size = 0, .response_size = 0, .user_agent = null, .client_ip = null });
    try logger.log(.{ .timestamp = 3, .method = "Z", .path = "/api/orders", .status = 200, .duration_ms = 1, .request_size = 0, .response_size = 0, .user_agent = null, .client_ip = null });

    var buf: [10]AccessLogger.LogEntry = undefined;
    const api_calls = logger.filterByPath(&buf, "/api");
    try std.testing.expectEqual(@as(usize, 2), api_calls.len);
}

test "AccessLogger toJson" {
    const allocator = std.testing.allocator;
    var logger = AccessLogger.init(allocator, 10);
    defer logger.deinit();

    try logger.log(.{ .timestamp = 100, .method = "GET", .path = "/ping", .status = 200, .duration_ms = 2, .request_size = 0, .response_size = 4, .user_agent = "test", .client_ip = "1.2.3.4" });

    const json = try logger.toJson();
    defer allocator.free(json);

    try std.testing.expect(std.mem.startsWith(u8, json, "["));
    try std.testing.expect(std.mem.containsAtLeast(u8, json, 1, "\"method\":\"GET\""));
    try std.testing.expect(std.mem.containsAtLeast(u8, json, 1, "/ping"));

    // Untrusted path / user_agent with quotes and newlines must stay valid JSON.
    try logger.log(.{ .timestamp = 101, .method = "GET", .path = "/x\"y\nz", .status = 200, .duration_ms = 1, .request_size = 0, .response_size = 0, .user_agent = "ua\",\"injected\":true", .client_ip = null });
    const json2 = try logger.toJson();
    defer allocator.free(json2);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json2, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.array.items.len);
    try std.testing.expect(parsed.value.array.items[1].object.get("injected") == null);
}
