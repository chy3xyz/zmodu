//! HTTP Server Stress Test
//!
//! This example demonstrates HTTP server load testing with concurrent clients.
//! Run with: cd examples/http-stress-test && zig build run

const std = @import("std");
const zmodu = @import("zmodu");

const http = zmodu.http;

const Server = http.Server;
const Context = http.Context;

const NUM_CLIENTS: u32 = 32;
const REQUESTS_PER_CLIENT: u32 = 50;

const ClientTask = struct {
    io: std.Io,
    port: u16,
    completed: *std.atomic.Value(u32),
    errors: *std.atomic.Value(u32),
    request_body: []const u8,

    fn run(self: *ClientTask) void {
        var write_buf: [1024]u8 = undefined;
        var read_buf: [8192]u8 = undefined;

        var address = std.Io.net.IpAddress.parseIp4("127.0.0.1", self.port) catch {
            _ = self.errors.fetchAdd(1, .monotonic);
            return;
        };

        var conn = address.connect(self.io, .{ .mode = .stream }) catch {
            _ = self.errors.fetchAdd(1, .monotonic);
            return;
        };
        defer conn.close(self.io);

        var writer = conn.writer(self.io, &write_buf);
        writer.interface.writeAll(self.request_body) catch {
            _ = self.errors.fetchAdd(1, .monotonic);
            return;
        };
        writer.interface.flush() catch {
            _ = self.errors.fetchAdd(1, .monotonic);
            return;
        };

        // Drain the response so the server side can complete its write cleanly.
        var reader = conn.reader(self.io, &read_buf);
        var total_read: usize = 0;
        while (true) {
            const n = reader.interface.readSliceShort(&read_buf) catch {
                _ = self.errors.fetchAdd(1, .monotonic);
                return;
            };
            if (n == 0) break;
            total_read += n;
            if (total_read > 1024 * 1024) break; // safety cap
        }

        _ = self.completed.fetchAdd(1, .monotonic);
    }
};

pub fn main(init: std.process.Init) !void {
    // Concurrent accept + connection fibers allocate heavily; `smp_allocator`
    // avoids the GPA lock convoy that lighting measured under wrk (see
    // jiacai2050/lighting bottleneck notes). Server default
    // `socket_buffer_bytes = 2048` matched the best loopback wrk numbers.
    const allocator = std.heap.smp_allocator;

    // Give the stress test enough fibers for the accept loop + all clients + server
    // connection fibers so scheduling does not degrade to inline execution under the
    // default `CPU-1` limit.
    var threaded = std.Io.Threaded.init(allocator, .{
        .async_limit = .limited(64),
    });
    defer threaded.deinit();

    var io = threaded.io();

    try mainFiber(&io, allocator, init.environ_map);
}

fn mainFiber(io: *std.Io, allocator: std.mem.Allocator, environ: *const std.process.Environ.Map) !void {
    const total_requests = NUM_CLIENTS * REQUESTS_PER_CLIENT;

    std.log.info("=== HTTP Server Stress Test ===", .{});
    std.log.info("Concurrent clients: {}", .{NUM_CLIENTS});
    std.log.info("Requests per client: {}", .{REQUESTS_PER_CLIENT});
    std.log.info("Total requests: {}", .{total_requests});
    std.log.info("================================", .{});

    // Initialize server (HTTP_PORT overrides; BENCH_HOLD=1 serves forever for external benches).
    const listen_port: u16 = blk: {
        if (environ.get("HTTP_PORT")) |p| {
            break :blk std.fmt.parseInt(u16, p, 10) catch 8080;
        }
        break :blk 8080;
    };
    const io_mode: Server.IoMode = if (environ.get("HTTP_IO_MODE")) |m|
        if (std.ascii.eqlIgnoreCase(m, "reactor")) .reactor else .threaded
    else
        .threaded;
    const reactor_shards: usize = if (environ.get("HTTP_REACTOR_SHARDS")) |s|
        std.fmt.parseInt(usize, s, 10) catch 0
    else
        0;
    const reactor_workers: usize = if (environ.get("HTTP_REACTOR_WORKERS")) |s|
        std.fmt.parseInt(usize, s, 10) catch 0
    else
        0;
    var server = Server.initWithConfig(io.*, allocator, .{
        .port = listen_port,
        .max_requests_per_conn = 100_000,
        .io_mode = io_mode,
        .reactor_shards = reactor_shards,
        .reactor_worker_threads = reactor_workers,
    });
    defer server.deinit();

    // Same one-call production wiring as flagship apps (must land before
    // `addRoute`: middleware is snapshotted at registration). Quiet access log
    // for CI; CORS origin set so the profile does not warn on `*`.
    var profile = http.ProductionProfileState.init(allocator);
    defer profile.deinit(allocator);
    try http.productionProfile(&server, .{
        .max_connections = 4096,
        .over_limit_response = .close,
        .header_timeout_ms = 10_000,
        .idle_timeout_ms = 60_000,
        .body_timeout_ms = 30_000,
        .response_write_timeout_ms = 30_000,
        .http = .{
            .cors_origin = "http://127.0.0.1",
            .access_log = false,
            .metrics = true,
        },
        .dashboard = false,
        .tracing = true,
    }, &profile);

    server.setHttp2Enabled(true);

    // Setup routes
    try server.addRoute(.{
        .method = .GET,
        .path = "/json",
        .handler = struct {
            fn handle(ctx: *Context) anyerror!void {
                try ctx.jsonBorrowed(200, "{\"status\":\"ok\",\"message\":\"Hello from stress test\"}");
            }
        }.handle,
    });

    try server.addRoute(.{
        .method = .GET,
        .path = "/ping",
        .handler = struct {
            fn handle(ctx: *Context) anyerror!void {
                try ctx.textBorrowed(200, "pong");
            }
        }.handle,
    });

    // Multi-header echo for ConnReadBuf / zero-copy head A/B (`scripts/bench-http-ab.sh`).
    try server.addRoute(.{
        .method = .GET,
        .path = "/headers",
        .handler = struct {
            fn handle(ctx: *Context) anyerror!void {
                var n: usize = 0;
                var it = ctx.headers.iterator();
                while (it.next()) |_| n += 1;
                var buf: [32]u8 = undefined;
                const body = try std.fmt.bufPrint(&buf, "{d}", .{n});
                try ctx.text(200, body);
            }
        }.handle,
    });

    // POST body borrow / cross-buffer path A/B (`scripts/bench-http-ab.sh` WITH_POST).
    try server.addRoute(.{
        .method = .POST,
        .path = "/echo",
        .handler = struct {
            fn handle(ctx: *Context) anyerror!void {
                const body = ctx.body orelse "";
                // Borrow request body as the response when it outlives writeResponse
                // (ConnReadBuf borrow is valid until dropBorrowedConnSlices after write).
                if (ctx.body_borrowed) {
                    try ctx.setBodyBorrowed(body);
                    ctx.status_code = 200;
                    try ctx.setHeader("Content-Type", "application/octet-stream");
                } else {
                    try ctx.text(200, body);
                }
            }
        }.handle,
    });

    // Spawn server + client fibers inside a single group so all their
    // futures are released deterministically before main returns.
    var server_group: std.Io.Group = .init;
    defer server_group.await(io.*) catch {};

    var client_group: std.Io.Group = .init;
    defer client_group.await(io.*) catch {};

    // `concurrent`, NOT `async`: the dispatched body is `Server.start()`, whose
    // accept loop is a `while (self.running.load(...))` that only returns once
    // another thread calls `server.stop()`. `Group.async` is a *bounded* queue —
    // past `async_limit` it runs the body on the **calling** thread
    // (`groupAsyncEager`, `std/Io/Threaded.zig`), so on a machine where the pool
    // is already saturated this line would run the accept loop here and `main`
    // would never reach the clients, the stop, or the results (measured:
    // `timeout 25` → `EXIT=124`, log frozen at "Server listening on port ...").
    // `concurrent` has no eager path: if it cannot be dispatched at all it
    // returns `error.ConcurrencyUnavailable` and we fail loudly.
    server_group.concurrent(io.*, struct {
        fn run(s: *Server) void {
            s.start() catch |err| std.log.err("Server error: {}", .{err});
        }
    }.run, .{&server}) catch |err| {
        // Nothing to roll back: the listener is created *inside* the body, so a
        // dispatch that never happened left the server unstarted and the port
        // unbound. `defer server.deinit()` and the group awaits below still hold.
        std.log.err("Server start fiber not dispatched: {}", .{err});
        return err;
    };

    const port = server.port;
    std.log.info("Server listening on port {} (http2/h2c enabled)", .{port});

    // Wait for server to be ready
    var attempts: u32 = 0;
    while (attempts < 200) : (attempts += 1) {
        var address = std.Io.net.IpAddress.parseIp4("127.0.0.1", port) catch {
            try std.Io.sleep(io.*, .{ .nanoseconds = 10 * std.time.ns_per_ms }, .real);
            continue;
        };
        var conn = address.connect(io.*, .{ .mode = .stream }) catch {
            try std.Io.sleep(io.*, .{ .nanoseconds = 10 * std.time.ns_per_ms }, .real);
            continue;
        };
        conn.close(io.*);
        break;
    }

    if (environ.get("BENCH_HOLD") != null) {
        std.log.info("BENCH_HOLD: serving until killed", .{});
        while (true) {
            try std.Io.sleep(io.*, .{ .nanoseconds = 1 * std.time.ns_per_s }, .real);
        }
    }

    // Prepare client tasks
    var completed = std.atomic.Value(u32).init(0);
    var errors = std.atomic.Value(u32).init(0);

    const request_get = "GET /json HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";
    const request_ping = "GET /ping HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";

    std.log.info("Starting stress test...", .{});

    const start_time = std.Io.Timestamp.now(io.*, .real).nanoseconds;

    var tasks: [NUM_CLIENTS * REQUESTS_PER_CLIENT]ClientTask = undefined;
    for (0..total_requests) |idx| {
        const i: u32 = @intCast(idx);
        const req = if (i % 3 == 0) request_ping else request_get;
        tasks[idx] = .{
            .io = io.*,
            .port = port,
            .completed = &completed,
            .errors = &errors,
            .request_body = req,
        };
        client_group.async(io.*, ClientTask.run, .{&tasks[idx]});
    }

    // Wait until all clients complete
    while ((completed.load(.monotonic) + errors.load(.monotonic)) < total_requests) {
        try std.Io.sleep(io.*, .{ .nanoseconds = 1 * std.time.ns_per_ms }, .real);
    }

    const end_time = std.Io.Timestamp.now(io.*, .real).nanoseconds;
    const duration_secs = @as(f64, @floatFromInt(end_time - start_time)) / 1e9;

    // Stop server
    server.stop();

    // Give accept loop a moment to observe stop
    try std.Io.sleep(io.*, .{ .nanoseconds = 10 * std.time.ns_per_ms }, .real);

    // Report results
    const completed_n = completed.load(.monotonic);
    const errors_n = errors.load(.monotonic);
    const rps = @as(f64, completed_n) / duration_secs;

    std.log.info("================================", .{});
    std.log.info("=== Stress Test Results ===", .{});
    std.log.info("Duration: {d:.2}s", .{duration_secs});
    std.log.info("Total requests: {}", .{total_requests});
    std.log.info("Completed: {}", .{completed_n});
    std.log.info("Errors: {}", .{errors_n});
    std.log.info("Requests/sec: {d:.2}", .{rps});
    std.log.info("Success rate: {d:.1}%", .{
        if (total_requests > 0) @as(f64, completed_n) / @as(f64, total_requests) * 100 else 0,
    });
    std.log.info("================================", .{});

    if (errors_n > 0) {
        std.log.err("Stress test FAILED with {} errors", .{errors_n});
        return error.TestFailed;
    }

    std.log.info("Stress test PASSED - Server handled {d} requests/sec", .{rps});
}
