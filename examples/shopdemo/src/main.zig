const std = @import("std");
const zmodu = @import("zmodu");

const order_module = @import("modules/order/module.zig");
const order_mod = @import("modules/order/root.zig");
const db_backend = @import("db/backend.zig");
const schema = @import("db/schema.zig");

/// Set when `CONFIG_ADMIN_TOKEN` is non-empty — POST /admin/runtime-config.
var runtime_cfg_server: ?*zmodu.http.Server = null;
var runtime_cfg_token: []const u8 = "";

fn postRuntimeConfig(ctx: *zmodu.http.Context) !void {
    const srv = runtime_cfg_server orelse {
        try ctx.json(503, "{\"error\":\"unavailable\"}");
        return;
    };
    if (runtime_cfg_token.len == 0) {
        try ctx.json(404, "{\"error\":\"not_enabled\"}");
        return;
    }
    const got = ctx.header("x-config-token") orelse "";
    if (!std.mem.eql(u8, got, runtime_cfg_token)) {
        try ctx.json(401, "{\"error\":\"unauthorized\"}");
        return;
    }
    const body = ctx.body orelse "";
    const n = zmodu.AppSettings.applyJsonBodyToHttp(srv, ctx.allocator, body) catch {
        try ctx.json(400, "{\"error\":\"invalid_json\"}");
        return;
    };
    var buf: [64]u8 = undefined;
    const msg = try std.fmt.bufPrint(&buf, "{{\"applied\":{d}}}", .{n});
    try ctx.json(200, msg);
}

pub fn main(init: std.process.Init) !void {
    // Concurrent connection fibers: prefer smp_allocator over GPA (lock convoy under wrk).
    const allocator = std.heap.smp_allocator;
    const io = init.io;

    std.log.info("╔══════════════════════════════════════════╗", .{});
    std.log.info("║  ShopDemo — Single Order Module           ║", .{});
    std.log.info("║  zmodu Minimal Runnable Example         ║", .{});
    std.log.info("╚══════════════════════════════════════════╝", .{});

    // Standard keys: docs/guide/APP_CONFIG.md — AppSettings; DB_SQLITE wins over SHOPDEMO_SQLITE.
    const settings = zmodu.AppSettings.load(init.environ_map, .{
        .default_http_port = 8080,
        .legacy_sqlite_keys = &.{"SHOPDEMO_SQLITE"},
    });
    const sqlx_f = settings.toSqlx();
    var db_client = zmodu.data.Client.init(allocator, io, .{
        .driver = .sqlite,
        .sqlite_path = sqlx_f.sqlite_path,
        .max_open_conns = sqlx_f.max_open_conns,
        .max_idle_conns = sqlx_f.max_idle_conns,
    });
    defer db_client.deinit();
    try db_client.connect();
    try schema.apply(&db_client);
    std.log.info("[main] SQLite ready at {s}", .{sqlx_f.sqlite_path});

    var builder = zmodu.builder(allocator, io);
    _ = builder.withName("shopdemo");
    _ = builder.withValidation(true);
    var app = try builder.build(.{order_module});
    defer app.deinit();
    try app.start();
    defer app.stop();
    std.log.info("[main] Application '{s}' started", .{app.config.name});

    // Shared event bus from the application registry (ThreadSafeEventBus):
    // the order service publishes, this listener handles side effects.
    const order_bus = try app.eventBus(order_mod.service.OrderEvent);
    try order_bus.subscribe(struct {
        fn onOrderEvent(e: order_mod.service.OrderEvent) void {
            switch (e) {
                .created => |c| std.log.info("[event] order created id={d}", .{c.id}),
                .updated => |u| std.log.info("[event] order updated id={d}", .{u.id}),
                .deleted => |d| std.log.info("[event] order deleted id={d}", .{d.id}),
            }
        }
    }.onOrderEvent);

    const Backend = db_backend.Backend;
    _ = Backend;

    const backend = zmodu.data.SqlxBackend{
        .allocator = allocator,
        .client = &db_client,
    };
    var order_persist = order_mod.persistence.OrderPersistence.init(backend);
    var order_svc = order_mod.service.OrderService.init(&order_persist);
    order_svc.withEvents(order_bus);
    var order_api = order_mod.api.OrderApi.init(&order_svc);

    const port = settings.http.port;

    var server = zmodu.http.Server.init(io, allocator, port);
    defer server.deinit();
    settings.applyHttp(&server, .{});
    server.withGracefulDrain(zmodu.getInFlightCounter());

    // Hot-reload HTTP limits (not port/DSN/cluster). Missing file → empty map.
    // Sample: cp ../_shared/config.runtime.example.json ./config.runtime.json
    // Override path: CONFIG_RUNTIME=/path/to.json  — docs/guide/APP_CONFIG.md §4
    var ext = zmodu.ExternalizedConfig.init(allocator, io);
    defer ext.deinit();
    const runtime_path = init.environ_map.get("CONFIG_RUNTIME") orelse "config.runtime.json";
    try ext.watchFile(runtime_path, zmodu.jsonFlatFileLoader);
    try ext.addListener(&server, zmodu.http.Server.externalizedConfigListener);
    try ext.watch(.{ .interval_ms = 1000 });
    defer ext.stopWatching();
    std.log.info("[config] watching {s} for HTTP limit hot-reload", .{runtime_path});

    // Runtime scope: routes land in the trie and in the scope middleware
    // chain. They are outside the comptime catalog (no auth metadata), which
    // is the same contract `server.group` had.
    var app_state: void = {};
    var router = zmodu.http.Router(void).init(io, allocator, &server, &app_state);
    defer router.deinit();
    var v1 = router.scope("/api/v1");
    try order_api.registerRoutes(&v1);

    try server.addRoute(.{
        .method = .GET,
        .path = "health/live",
        .handler = struct {
            fn handle(ctx: *zmodu.http.Context) !void {
                try ctx.json(200, "{\"status\":\"UP\"}");
            }
        }.handle,
    });

    // Admin push (opt-in): CONFIG_ADMIN_TOKEN=… then
    //   curl -H 'x-config-token: …' -H 'content-type: application/json' \
    //     -d '{"http":{"max_connections":512}}' http://127.0.0.1:8080/admin/runtime-config
    // Production: prefer JWT+permission catalog route — docs/guide/APP_CONFIG.md §4.4
    runtime_cfg_token = init.environ_map.get("CONFIG_ADMIN_TOKEN") orelse "";
    if (runtime_cfg_token.len > 0) {
        runtime_cfg_server = &server;
        try server.addRoute(.{
            .method = .POST,
            .path = "admin/runtime-config",
            .handler = postRuntimeConfig,
        });
        std.log.info("[config] POST /admin/runtime-config enabled (x-config-token)", .{});
    }

    std.log.info("[main] HTTP server listening on http://0.0.0.0:{d}", .{port});
    std.log.info("[main] API v1: http://localhost:{d}/api/v1/orders", .{port});
    std.log.info("[main] Health: http://localhost:{d}/health/live", .{port});

    try server.start();
}
