const std = @import("std");
const sockread = @import("../core/sockread.zig");
const Time = @import("../core/Time.zig");
const Application = @import("../Application.zig").Application;
const ApplicationModules = @import("../core/Module.zig").ApplicationModules;
const ModuleInfo = @import("../core/Module.zig").ModuleInfo;

/// Web interface for module monitoring
pub const WebMonitor = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    io: std.Io,
    port: u16,
    /// Bind address; defaults to loopback (`127.0.0.1`) so the monitor is not
    /// exposed on all network interfaces unless explicitly opted in via `setHost`.
    host: []const u8 = "127.0.0.1",
    /// Optional Bearer token required in `Authorization: Bearer <token>`.
    auth_token: ?[]const u8 = null,
    server: ?std.Io.net.Server,
    is_running: bool,
    stopping: std.atomic.Value(bool) = .init(false),
    /// The accept loop's thread, kept so `stop()` can join it: only after the
    /// join is closing the listener fd race-free (an accept already past the
    /// `is_running` check would otherwise land on a closed fd, and std answers
    /// that EBADF with a panic — see `sockread.wakeListener`).
    server_thread: ?std.Thread,
    modules: ?*ApplicationModules,
    buf: [8192]u8,
    /// Upper bound on concurrent handler threads; connections above this cap
    /// are closed immediately to prevent unbounded OS thread exhaustion.
    max_connections: usize = 32,
    active_connections: std.atomic.Value(usize) = .init(0),
    /// Read timeout for the HTTP request head (milliseconds; 0 = unbounded).
    read_timeout_ms: u32 = 5_000,
    /// Send bound for every response this monitor writes (`SO_SNDTIMEO` armed
    /// around the write). Each connection is handled by a **detached thread**, so
    /// a browser tab that stops reading would otherwise hold that thread for as
    /// long as it likes — and nobody joins these threads, so there is no other
    /// place to bound it. 0 = unbounded.
    write_timeout_ms: u32 = 30_000,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, port: u16) Self {
        return .{
            .allocator = allocator,
            .io = io,
            .port = port,
            .server = null,
            .is_running = false,
            .server_thread = null,
            .modules = null,
            .buf = undefined,
        };
    }

    /// Override the bind address before `start()` (default `"127.0.0.1"`).
    pub fn setHost(self: *Self, host: []const u8) void {
        self.host = host;
    }

    /// Require `Authorization: Bearer <token>` on every request.
    pub fn setAuthToken(self: *Self, token: ?[]const u8) void {
        self.auth_token = token;
    }

    /// Override maximum concurrent connections (default 32).
    pub fn setMaxConnections(self: *Self, limit: usize) void {
        self.max_connections = @max(1, limit);
    }

    /// Override the request head read bound (`read_timeout_ms`; 0 = unbounded).
    pub fn setReadTimeout(self: *Self, timeout_ms: u32) void {
        self.read_timeout_ms = timeout_ms;
    }

    /// Override the response send bound (`write_timeout_ms`; 0 = unbounded).
    pub fn setWriteTimeout(self: *Self, timeout_ms: u32) void {
        self.write_timeout_ms = timeout_ms;
    }

    /// Write one response with the send bound armed.
    ///
    /// Raw syscalls, not `stream.writer(io, …)`, for two reasons: the io writer
    /// cannot express the bound at all (it answers a timed-out send with
    /// `errnoBug`, which is `unreachable`), and — as these five handlers found out
    /// the hard way — `Writer.writeAll` only *buffers* what fits, so a response
    /// smaller than the buffer needs a `flush` this file never had: the bytes died
    /// with the local writer, the client got an empty socket, and nothing was
    /// logged (the old code's `catch` only ever saw a *socket* error, and there
    /// was none). `sockread.writeFullBounded` writes and flushes in one step, so
    /// delivery and the bound are the same call.
    fn writeResponse(self: *Self, stream: std.Io.net.Stream, response: []const u8) void {
        sockread.writeFullBounded(stream, response, self.write_timeout_ms) catch |err| {
            std.log.debug("[web-monitor] response write failed (peer gone or not reading?): {s}", .{@errorName(err)});
        };
    }

    pub fn deinit(self: *Self) void {
        self.stop();
        self.* = undefined;
    }

    /// Start the web server
    pub fn start(self: *Self, modules: *ApplicationModules) !void {
        if (self.is_running) return;

        self.modules = modules;

        var address = try std.Io.net.IpAddress.parseIp4(self.host, self.port);
        self.server = try address.listen(self.io, .{
            .reuse_address = true,
        });
        errdefer {
            self.is_running = false;
            if (self.server) |*s| {
                s.deinit(self.io);
                self.server = null;
            }
        }

        self.stopping.store(false, .release);
        self.is_running = true;
        std.log.info("[WebMonitor] Server started on http://{s}:{d}", .{ self.host, self.port });

        // Start server loop. The handle is kept (not detached) so `stop()` can
        // join the loop before it closes the listener — see `stop()`.
        self.server_thread = try std.Thread.spawn(.{}, serverLoop, .{self});
    }

    pub fn stop(self: *Self) void {
        self.stopping.store(true, .release);
        self.is_running = false;
        if (self.server) |*s| {
            // Wake only: `shutdown` ends the blocked `accept` (EINVAL) without
            // closing the fd — closing now would race an accept that already
            // passed the `is_running` check into an EBADF, which `std.Io`
            // punishes with a panic, not an error (`sockread.wakeListener`).
            sockread.wakeListener(s);
        }
        // The join is what makes the close below race-free: after it, no
        // `accept` can still be in flight on the listener.
        if (self.server_thread) |thread| {
            thread.join();
            self.server_thread = null;
        }
        if (self.server) |*s| {
            s.deinit(self.io);
            self.server = null;
        }
    }

    fn tryAcquireSlot(self: *Self) bool {
        while (true) {
            const cur = self.active_connections.load(.acquire);
            if (cur >= self.max_connections) return false;
            if (self.active_connections.cmpxchgWeak(cur, cur + 1, .acq_rel, .acquire) == null) {
                return true;
            }
        }
    }

    fn serverLoop(self: *Self) void {
        while (!self.stopping.load(.acquire)) {
            if (self.server) |*s| {
                const conn = s.accept(self.io) catch |err| {
                    if (!self.stopping.load(.acquire)) {
                        std.log.err("[WebMonitor] Accept error: {}", .{err});
                    }
                    continue;
                };

                if (!self.tryAcquireSlot()) {
                    std.log.warn("[WebMonitor] Connection cap ({d}) reached; rejecting client", .{self.max_connections});
                    conn.close(self.io);
                    continue;
                }

                // Handle request
                const thread = std.Thread.spawn(.{}, handleRequest, .{ self, conn }) catch |err| {
                    std.log.err("[WebMonitor] Failed to spawn thread: {}", .{err});
                    _ = self.active_connections.fetchSub(1, .release);
                    conn.close(self.io);
                    continue;
                };
                thread.detach();
            }
        }
    }

    fn readRequestHead(fd: std.posix.socket_t, buf: []u8, timeout_ms: u32) ?usize {
        const deadline_ms: ?i64 = if (timeout_ms > 0)
            Time.monotonicNowMilliseconds() +| @as(i64, timeout_ms)
        else
            null;

        var got: usize = 0;
        while (got < buf.len) {
            const poll_ms: i32 = if (deadline_ms) |dl| blk: {
                const rem = dl -| Time.monotonicNowMilliseconds();
                if (rem <= 0) return if (got > 0) got else null;
                break :blk @intCast(@min(rem, std.math.maxInt(i32)));
            } else -1;

            var pfd = [_]std.posix.pollfd{.{
                .fd = fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const ready = std.posix.poll(&pfd, poll_ms) catch return null;
            if (ready == 0) return if (got > 0) got else null;

            const n = std.posix.read(fd, buf[got..]) catch return null;
            if (n == 0) break;
            got += n;
            if (std.mem.indexOf(u8, buf[0..got], "\r\n\r\n") != null) break;
        }
        return if (got > 0) got else null;
    }

    fn isAuthorized(self: *const Self, request: []const u8) bool {
        const expected = self.auth_token orelse return true;
        var lines = std.mem.splitSequence(u8, request, "\r\n");
        _ = lines.first(); // skip request line
        while (lines.next()) |line| {
            if (line.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const name = std.mem.trim(u8, line[0..colon], " \t");
            if (!std.ascii.eqlIgnoreCase(name, "authorization")) continue;
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            const prefix = "Bearer ";
            if (value.len <= prefix.len or !std.mem.startsWith(u8, value, prefix)) return false;
            return constantTimeEql(value[prefix.len..], expected);
        }
        return false;
    }

    fn constantTimeEql(a: []const u8, b: []const u8) bool {
        if (a.len != b.len) return false;
        var diff: u8 = 0;
        for (a, b) |x, y| diff |= x ^ y;
        return diff == 0;
    }

    fn handleRequest(self: *Self, conn: std.Io.net.Stream) void {
        defer {
            conn.close(self.io);
            _ = self.active_connections.fetchSub(1, .release);
        }

        var buf: [4096]u8 = undefined;
        const bytes_read = readRequestHead(conn.socket.handle, &buf, self.read_timeout_ms) orelse return;
        const request = buf[0..bytes_read];

        if (!self.isAuthorized(request)) {
            self.handle401(conn);
            return;
        }

        // Simple HTTP parsing
        var lines = std.mem.splitSequence(u8, request, "\r\n");
        const first_line = lines.first();

        var parts = std.mem.splitSequence(u8, first_line, " ");
        _ = parts.first(); // method (GET, POST, etc.)
        const raw_path = parts.next() orelse "/";
        const path = if (std.mem.indexOfScalar(u8, raw_path, '?')) |q| raw_path[0..q] else raw_path;

        // Route request
        if (std.mem.eql(u8, path, "/")) {
            self.handleIndex(conn);
        } else if (std.mem.eql(u8, path, "/api/modules")) {
            self.handleModules(conn);
        } else if (std.mem.eql(u8, path, "/api/health")) {
            self.handleHealth(conn);
        } else if (std.mem.eql(u8, path, "/api/metrics")) {
            self.handleMetrics(conn);
        } else {
            self.handle404(conn);
        }
    }

    fn handleIndex(self: *Self, stream: std.Io.net.Stream) void {
        const html =
            \\<!DOCTYPE html>
            \\<html>
            \\<head>
            \\    <title>zmodu Monitor</title>
            \\    <style>
            \\        body { font-family: sans-serif; margin: 40px; }
            \\        h1 { color: #333; }
            \\        .endpoint { background: #f5f5f5; padding: 10px; margin: 10px 0; border-radius: 5px; }
            \\        code { background: #e0e0e0; padding: 2px 6px; border-radius: 3px; }
            \\    </style>
            \\</head>
            \\<body>
            \\    <h1>zmodu Module Monitor</h1>
            \\    <p>Real-time monitoring interface for zmodu framework</p>
            \\
            \\    <h2>API Endpoints</h2>
            \\    <div class="endpoint">
            \\        <code>GET /api/modules</code> - List all modules
            \\    </div>
            \\    <div class="endpoint">
            \\        <code>GET /api/health</code> - System health check
            \\    </div>
            \\    <div class="endpoint">
            \\        <code>GET /api/metrics</code> - System metrics
            \\    </div>
            \\</body>
            \\</html>
        ;

        var response_buf: [2048]u8 = undefined;
        const response = std.fmt.bufPrint(&response_buf, "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nX-Content-Type-Options: nosniff\r\nContent-Length: {d}\r\n\r\n{s}", .{ html.len, html }) catch return;

        self.writeResponse(stream, response);
    }

    fn appendJsonEscaped(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
        try out.append(allocator, '"');
        for (s) |c| {
            switch (c) {
                '"' => try out.appendSlice(allocator, "\\\""),
                '\\' => try out.appendSlice(allocator, "\\\\"),
                '\n' => try out.appendSlice(allocator, "\\n"),
                '\r' => try out.appendSlice(allocator, "\\r"),
                '\t' => try out.appendSlice(allocator, "\\t"),
                0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => {
                    var esc: [6]u8 = undefined;
                    const formatted = std.fmt.bufPrint(&esc, "\\u{x:0>4}", .{c}) catch return error.OutOfMemory;
                    try out.appendSlice(allocator, formatted);
                },
                else => try out.append(allocator, c),
            }
        }
        try out.append(allocator, '"');
    }

    fn handleModules(self: *Self, stream: std.Io.net.Stream) void {
        var json: std.ArrayList(u8) = .empty;
        defer json.deinit(self.allocator);

        json.appendSlice(self.allocator, "{\"modules\":[") catch return;

        if (self.modules) |modules| {
            var first = true;
            var iter = modules.modules.iterator();
            while (iter.next()) |entry| {
                if (!first) json.append(self.allocator, ',') catch return;
                first = false;

                json.appendSlice(self.allocator, "{\"name\":") catch return;
                appendJsonEscaped(&json, self.allocator, entry.key_ptr.*) catch return;
                json.appendSlice(self.allocator, ",\"description\":") catch return;
                appendJsonEscaped(&json, self.allocator, entry.value_ptr.desc) catch return;
                json.append(self.allocator, '}') catch return;
            }
        }

        json.appendSlice(self.allocator, "]}") catch return;

        var head_buf: [256]u8 = undefined;
        const head = std.fmt.bufPrint(&head_buf, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nX-Content-Type-Options: nosniff\r\nContent-Length: {d}\r\n\r\n", .{json.items.len}) catch return;

        self.writeResponse(stream, head);
        self.writeResponse(stream, json.items);
    }

    fn handleHealth(self: *Self, stream: std.Io.net.Stream) void {
        const json = "{\"status\":\"healthy\",\"timestamp\":0}";

        var response_buf: [256]u8 = undefined;
        const response = std.fmt.bufPrint(&response_buf, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nX-Content-Type-Options: nosniff\r\nContent-Length: {d}\r\n\r\n{s}", .{ json.len, json }) catch return;

        self.writeResponse(stream, response);
    }

    fn handleMetrics(self: *Self, stream: std.Io.net.Stream) void {
        var json_buf: [256]u8 = undefined;
        var response_buf: [1024]u8 = undefined;

        const module_count = if (self.modules) |m| m.modules.count() else 0;

        const json = std.fmt.bufPrint(&json_buf, "{{\"module_count\":{d},\"uptime\":0,\"memory_usage\":0}}", .{module_count}) catch return;

        const response = std.fmt.bufPrint(&response_buf, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nX-Content-Type-Options: nosniff\r\nContent-Length: {d}\r\n\r\n{s}", .{ json.len, json }) catch return;

        self.writeResponse(stream, response);
    }

    fn handle401(self: *Self, stream: std.Io.net.Stream) void {
        const body = "Unauthorized";

        var response_buf: [256]u8 = undefined;
        const response = std.fmt.bufPrint(&response_buf, "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Bearer\r\nContent-Type: text/plain\r\nX-Content-Type-Options: nosniff\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body }) catch return;

        self.writeResponse(stream, response);
    }

    fn handle404(self: *Self, stream: std.Io.net.Stream) void {
        const body = "Not Found";

        var response_buf: [256]u8 = undefined;
        const response = std.fmt.bufPrint(&response_buf, "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nX-Content-Type-Options: nosniff\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body }) catch return;

        self.writeResponse(stream, response);
    }
};

test "WebMonitor init stop" {
    const allocator = std.testing.allocator;
    var monitor = WebMonitor.init(allocator, std.testing.io, 19999);
    defer monitor.deinit();

    try std.testing.expectEqual(@as(u16, 19999), monitor.port);
    try std.testing.expect(!monitor.is_running);
}

test "a monitor response reaches the socket instead of dying in the writer's buffer" {
    // Red, measured on the previous implementation: every handler wrote through
    // `stream.writer(io, &buf)` + `Writer.writeAll` and **never flushed**, so a
    // response smaller than the buffer was dropped — the client got an empty
    // socket and nothing was logged, because the `catch` there only ever saw
    // socket errors and there was none. (`extensions/WebSocket.zig` carries the
    // same warning about the flush being the delivery; these five sites had
    // missed it.)
    const allocator = std.testing.allocator;
    var fds: [2]std.posix.socket_t = undefined;
    const rc = std.posix.system.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds);
    switch (std.posix.errno(rc)) {
        .SUCCESS => {},
        else => return error.SkipZigTest,
    }
    const server_side = std.Io.net.Stream{ .socket = .{ .handle = fds[0], .address = undefined } };
    defer _ = std.posix.system.close(fds[0]);
    defer _ = std.posix.system.close(fds[1]);

    var monitor = WebMonitor.init(allocator, std.testing.io, 0);

    // Three handlers on one socket, in order: the field section of each has to be
    // on the wire.
    monitor.handleIndex(server_side);
    monitor.handleMetrics(server_side);
    monitor.handle404(server_side);

    var buf: [8192]u8 = undefined;
    var got: usize = 0;
    var polls = [_]std.posix.pollfd{.{ .fd = fds[1], .events = std.posix.POLL.IN, .revents = 0 }};
    while (got < buf.len) {
        const ready = std.posix.poll(&polls, 200) catch break;
        if (ready == 0) break;
        const n = std.posix.read(fds[1], buf[got..]) catch break;
        if (n == 0) break;
        got += n;
    }
    const wire = buf[0..got];
    try std.testing.expect(std.mem.indexOf(u8, wire, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "<html>") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "zmodu Module Monitor") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "{\"module_count\":0,\"uptime\":0,\"memory_usage\":0}") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "HTTP/1.1 404 Not Found") != null);
}

test "WebMonitor: defaults to loopback, enforces Bearer token and connection cap, escapes module JSON, and times out silent peers" {
    const allocator = std.testing.allocator;
    var monitor = WebMonitor.init(allocator, std.testing.io, 0);
    defer monitor.deinit();

    // Safe defaults: loopback-only bind & bounded concurrency.
    try std.testing.expectEqualStrings("127.0.0.1", monitor.host);
    try std.testing.expectEqual(@as(usize, 32), monitor.max_connections);

    // Bearer auth enforcement.
    monitor.setAuthToken("s3cr3t-token");
    try std.testing.expect(!monitor.isAuthorized("GET /api/metrics HTTP/1.1\r\nHost: localhost\r\n\r\n"));
    try std.testing.expect(!monitor.isAuthorized("GET /api/metrics HTTP/1.1\r\nAuthorization: Bearer wrong\r\n\r\n"));
    try std.testing.expect(monitor.isAuthorized("GET /api/metrics HTTP/1.1\r\nAuthorization: Bearer s3cr3t-token\r\n\r\n"));

    // Connection slot cap.
    monitor.setMaxConnections(2);
    try std.testing.expect(monitor.tryAcquireSlot());
    try std.testing.expect(monitor.tryAcquireSlot());
    try std.testing.expect(!monitor.tryAcquireSlot());
    _ = monitor.active_connections.fetchSub(2, .release);

    // JSON escaping for module names/descriptions containing quotes, backslashes, and newlines.
    var escaped: std.ArrayList(u8) = .empty;
    defer escaped.deinit(allocator);
    try WebMonitor.appendJsonEscaped(&escaped, allocator, "a\"b\\c\nd");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\"", escaped.items);

    // Silent peer read timeout: must return null promptly instead of hanging forever.
    var fds: [2]std.posix.socket_t = undefined;
    const rc = std.posix.system.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds);
    switch (std.posix.errno(rc)) {
        .SUCCESS => {},
        else => return error.SkipZigTest,
    }
    defer _ = std.posix.system.close(fds[0]);
    defer _ = std.posix.system.close(fds[1]);

    var read_buf: [256]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, null), WebMonitor.readRequestHead(fds[0], &read_buf, 30));
}
