//! Minimal WebSocket capacity server for GitHub #14 (OrbStack / Linux soak).
//!
//!   zig build ws-capacity -Doptimize=ReleaseFast
//!   zig build ws-capacity -Doptimize=ReleaseFast -Dtarget=aarch64-linux-gnu.2.34 -Ddb=none
//!
//! Env / flags:
//!   --port / HTTP_PORT                 listen (default 8080)
//!   --max-connections / HTTP_MAX_CONNECTIONS
//!   --ws-pool / WS_BUFFER_POOL_MAX     shared 4 KiB read buffers (default 4096)
//!
//! Endpoints: `GET /ws` (public upgrade, idle hold), `GET /metrics`, `GET /health/live`.

const std = @import("std");
const zmodu = @import("zmodu");

const http = zmodu.http;
const Server = http.Server;
const Context = http.Context;
const RouteRegistrar = http.RouteRegistrar;

const Cfg = struct {
    port: u16 = 8080,
    max_connections: usize = 12_000,
    ws_pool: usize = 4096,
};

fn parseArgs(init: std.process.Init) !Cfg {
    const allocator = init.gpa;
    var cfg: Cfg = .{};
    if (init.environ_map.get("HTTP_PORT")) |p| {
        cfg.port = std.fmt.parseInt(u16, p, 10) catch cfg.port;
    }
    if (init.environ_map.get("HTTP_MAX_CONNECTIONS")) |p| {
        cfg.max_connections = std.fmt.parseInt(usize, p, 10) catch cfg.max_connections;
    }
    if (init.environ_map.get("WS_BUFFER_POOL_MAX")) |p| {
        cfg.ws_pool = std.fmt.parseInt(usize, p, 10) catch cfg.ws_pool;
    }

    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(allocator);
    {
        var iter = try init.minimal.args.iterateAllocator(allocator);
        defer iter.deinit();
        _ = iter.next(); // argv0
        while (iter.next()) |a| {
            try list.append(allocator, a);
        }
    }
    var i: usize = 0;
    while (i < list.items.len) : (i += 1) {
        const a = list.items[i];
        if (std.mem.eql(u8, a, "--port") and i + 1 < list.items.len) {
            i += 1;
            cfg.port = try std.fmt.parseInt(u16, list.items[i], 10);
        } else if (std.mem.eql(u8, a, "--max-connections") and i + 1 < list.items.len) {
            i += 1;
            cfg.max_connections = try std.fmt.parseInt(usize, list.items[i], 10);
        } else if (std.mem.eql(u8, a, "--ws-pool") and i + 1 < list.items.len) {
            i += 1;
            cfg.ws_pool = try std.fmt.parseInt(usize, list.items[i], 10);
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            std.log.info("ws-capacity [--port N] [--max-connections N] [--ws-pool N]", .{});
            std.process.exit(0);
        }
    }
    return cfg;
}

fn onConnect(_: *Context, _: *anyopaque) ?*anyopaque {
    // Non-null session = accept. Opaque 1 is enough for idle soak.
    return @ptrFromInt(1);
}

fn onMessage(_: ?*anyopaque, _: []const u8, _: http.WsFrameKind) void {}

fn onClose(_: ?*anyopaque) void {}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.smp_allocator;
    const cfg = try parseArgs(init);

    var threaded = std.Io.Threaded.init(allocator, .{
        .async_limit = .unlimited,
        .concurrent_limit = .unlimited,
    });
    defer threaded.deinit();
    const io = threaded.io();

    var server = Server.initWithConfig(io, allocator, .{
        .port = cfg.port,
        .max_connections = cfg.max_connections,
        .over_limit_response = .close,
        .header_timeout_ms = 10_000,
        .idle_timeout_ms = 0, // inherit header budget only for HTTP; WS stays until peer closes
        .ws_write_timeout_ms = 5_000,
        .socket_buffer_bytes = 2048,
    });
    defer server.deinit();

    var profile = http.ProductionProfileState.init(allocator);
    defer profile.deinit(allocator);
    try http.productionProfile(&server, .{
        .max_connections = cfg.max_connections,
        .over_limit_response = .close,
        .header_timeout_ms = 10_000,
        .ws_write_timeout_ms = 5_000,
        .ws_buffer_pool_max = cfg.ws_pool,
        .socket_buffer_bytes = 2048,
        .prometheus = true,
        .health = true,
        .tracing = false,
        // Capacity soak: skip CORS wildcard warn; still get recover + request-id.
        .http = .{ .security_basics = true, .access_log = false, .metrics = false, .cors_origin = "http://ws-capacity.local" },
    }, &profile);

    var routes = RouteRegistrar.init(&server, "");
    try routes.ws("ws", onConnect, onMessage, onClose, null);

    std.log.info(
        "ws-capacity listening :{d} max_connections={d} ws_pool={d}",
        .{ cfg.port, cfg.max_connections, cfg.ws_pool },
    );
    if (zmodu.OsLimits.taskThreadLimit()) |limit| {
        const plan = zmodu.OsLimits.recommendedMaxConnections() orelse limit;
        std.log.warn(
            "Darwin host: kern.num_taskthreads={d}; plan max_connections≤{d} under Threaded Io. Multi-k soak → bash scripts/ws-capacity-orbstack.sh",
            .{ limit, plan },
        );
    }
    try server.start();
}
