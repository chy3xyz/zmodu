const std = @import("std");
const zmodu = @import("zmodu");

// ═══════════════════════════════════════════════════
// Multi-Tenant Management System
// zmodu Best Practice Demo
//
// Architecture:
//   HTTP → Middleware (JWT/Tenant/DataPermission) → API (Tenant/User/Subscription) → Service → Persistence → DB
//
// Run:
//   cd examples/tenant-mgmt && zig build run
//
// API Endpoints:
//   GET  /api/v1/tenants              → List all tenants
//   POST /api/v1/tenants              → Create tenant (name, domain, tier)
//   GET  /api/v1/tenants/{id}         → Get tenant detail
//   PUT  /api/v1/tenants/{id}/tier    → Update tenant tier
//   DEL  /api/v1/tenants/{id}         → Suspend tenant
//   GET  /api/v1/users              → List users in tenant (X-Tenant-ID / JWT aud)
//   POST /api/v1/users              → Create user in tenant
//   GET  /api/v1/users/{id}         → Get user (isolated by tenant context)
//   GET  /api/v1/plans                → List available plans
//   POST /api/v1/subscriptions        → Create subscription
//   GET  /api/v1/subscriptions/{id}   → Get tenant subscription
//   DEL  /api/v1/subscriptions/{id}   → Cancel subscription
//   GET  /health/live                 → Liveness probe
//   GET  /dashboard                   → HTMX dashboard
// ═══════════════════════════════════════════════════

// ── Module declarations (for scanModules) ──────────
const tenant_module = @import("modules/tenant/module.zig");
const user_module = @import("modules/user/module.zig");
const subscription_module = @import("modules/subscription/module.zig");

// ── Full module APIs (for persistence/service/api) ──
const tenant_mod = @import("modules/tenant/root.zig");
const user_mod = @import("modules/user/root.zig");
const subscription_mod = @import("modules/subscription/root.zig");
const middleware = @import("middleware/root.zig");
const db_backend = @import("db/backend.zig");
const schema = @import("db/schema.zig");

pub fn main(init: std.process.Init) !void {
    // Many connection fibers allocate concurrently; smp_allocator avoids the
    // GPA lock convoy lighting measured under wrk (see AGENTS / BEST_PRACTICES).
    const allocator = std.heap.smp_allocator;
    const io = init.io;

    std.log.info("╔══════════════════════════════════════════╗", .{});
    std.log.info("║  Multi-Tenant Management System          ║", .{});
    std.log.info("║  zmodu — Best Practice Demo (ComptimeRouter: 3 modules)   ║", .{});
    std.log.info("╚══════════════════════════════════════════╝", .{});

    // Standard keys: docs/guide/APP_CONFIG.md — AppSettings; DB_SQLITE wins over TENANT_MGMT_SQLITE.
    const settings = zmodu.AppSettings.load(init.environ_map, .{
        .default_http_port = 18080,
        .legacy_sqlite_keys = &.{"TENANT_MGMT_SQLITE"},
        .default_jwt_secret = "dev-secret",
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

    // ── 启动预检：宁可拒绝启动，也不要带着缺失的依赖 / 坏时钟上线 ──
    // 预检失败只记录 finding（不 panic），最后统一决定是否继续。
    var env_ctx = zmodu.Preflight.EnvCheck.fromMap(
        init.environ_map,
        &.{"JWT_SECRET"},
    );
    var secret_ctx = zmodu.Preflight.SecretCheck{ .secret = settings.jwt.secret };
    var clock_ctx = zmodu.Preflight.ClockCheck{ .io = io };
    var secret_probe = zmodu.Preflight.secretCheck(&secret_ctx);
    // 演示与 CI 以 dev-secret 启动（README 同款指令）：占位 secret 记 warn
    // （会进启动日志）；生产部署保持默认 .fatal，占位值即拒绝启动。
    secret_probe.severity = .warn;
    var preflight = zmodu.Preflight.run(allocator, &.{
        zmodu.Preflight.envCheck(&env_ctx),
        secret_probe,
        zmodu.Preflight.clockCheck(&clock_ctx),
    });
    defer preflight.deinit();
    preflight.log();
    if (!preflight.ok()) return error.PreflightFailed;

    try schema.apply(&db_client);
    try zmodu.security.CatalogPermDb.ensureSchema(&db_client);
    try zmodu.security.CatalogPermDb.grant(&db_client, "admin", zmodu.security.Rbac.Permissions.tenant_read);
    try zmodu.security.CatalogPermDb.grant(&db_client, "admin", zmodu.security.Rbac.Permissions.tenant_write);
    try zmodu.security.CatalogPermDb.grant(&db_client, "admin", zmodu.security.Rbac.Permissions.tenant_suspend);
    try zmodu.security.CatalogPermDb.grant(&db_client, "owner", zmodu.security.Rbac.Permissions.tenant_read);
    try zmodu.security.CatalogPermDb.grant(&db_client, "owner", zmodu.security.Rbac.Permissions.tenant_write);
    try zmodu.security.CatalogPermDb.grant(&db_client, "owner", zmodu.security.Rbac.Permissions.tenant_suspend);
    try zmodu.security.CatalogPermDb.grant(&db_client, "user", zmodu.security.Rbac.Permissions.tenant_read);
    std.log.info("[main] SQLite ready at {s}", .{sqlx_f.sqlite_path});

    // ── 1. Scan modules ────────────────────────────
    var modules = try zmodu.scanModules(allocator, .{
        tenant_module,
        user_module,
        subscription_module,
    });
    defer modules.deinit();

    // ── 2. Validate dependencies ────────────────────
    try zmodu.validateModules(&modules);
    std.log.info("[main] Module validation passed", .{});

    // ── 3. Start lifecycle ─────────────────────────
    try zmodu.startAll(&modules);
    defer zmodu.stopAll(&modules);
    std.log.info("[main] All modules started", .{});

    // ── 4. Assemble dependency chain ────────────────
    // Persistence → Service → API → HTTP Server

    const Backend = db_backend.Backend;
    const tenant_persist = tenant_mod.persistence.TenantPersistence(Backend).init(allocator, &db_client);
    const user_persist = user_mod.persistence.UserPersistence(Backend).init(&db_client);
    const sub_persist = subscription_mod.persistence.SubscriptionPersistence(Backend).init(&db_client);

    // Service layer
    var tenant_svc = tenant_mod.service.TenantService(@TypeOf(tenant_persist)).init(allocator, tenant_persist);
    var user_svc = user_mod.service.UserService(@TypeOf(user_persist)).init(user_persist);
    var sub_svc = subscription_mod.service.SubscriptionService(@TypeOf(sub_persist)).init(sub_persist);

    // API layer
    var tenant_api = tenant_mod.api.TenantApi(@TypeOf(tenant_svc)).init(&tenant_svc);
    var user_api = user_mod.api.UserApi(@TypeOf(user_svc)).init(&user_svc);
    var sub_api = subscription_mod.api.SubscriptionApi(@TypeOf(sub_svc)).init(&sub_svc);

    // ── 5. HTTP Server ──────────────────────────────
    const port = settings.http.port;

    var server = zmodu.http.Server.init(io, allocator, port);
    defer server.deinit();
    // Align with Server.fromEnv / docs/guide/APP_CONFIG.md §1.3 (env overrides defaults).
    settings.applyHttp(&server, .{ .default_max_connections = 4096 });
    // Darwin Threaded-Io ceiling (#24): warn when accept budget can hit kern.num_taskthreads.
    var budget_ctx = zmodu.Preflight.ThreadedIoBudgetCheck{ .max_connections = server.max_connections };
    var budget_report = zmodu.Preflight.run(allocator, &.{
        zmodu.Preflight.threadedIoBudgetCheck(&budget_ctx),
    });
    defer budget_report.deinit();
    budget_report.log();

    // HTTP limit hot-reload (not port/DSN/cluster). APP_CONFIG.md §4
    var ext = zmodu.ExternalizedConfig.init(allocator, io);
    defer ext.deinit();
    const runtime_path = init.environ_map.get("CONFIG_RUNTIME") orelse "config.runtime.json";
    try ext.watchFile(runtime_path, zmodu.jsonFlatFileLoader);
    try ext.addListener(&server, zmodu.http.Server.externalizedConfigListener);
    try ext.watch(.{ .interval_ms = 1000 });
    defer ext.stopWatching();
    std.log.info("[config] watching {s} for HTTP limit hot-reload", .{runtime_path});

    // ── 5b. 生产一行接入（必须在任何 addRoute / mountAll 之前）──
    //    连接背压 + 安全/观测中间件 + GET /metrics（按路由模板的黄金信号）
    //    + GET /health/live + /health/ready。见 docs/ROUTE_TABLE.md §7.4。
    var profile = zmodu.http.ProductionProfileState.init(allocator);
    defer profile.deinit(allocator);
    try zmodu.http.productionProfile(&server, .{
        .max_connections = server.max_connections,
        .over_limit_response = .close,
        .header_timeout_ms = server.header_timeout_ms,
        .http = .{
            // 显式列出来源：生产别用 "*"（profile 会告警）。
            .cors_origin = "http://localhost:5173",
            .access_log = false, // CI 集成测试里保持安静
            .metrics = true,
        },
        .dashboard = false, // 本示例自己有 /dashboard 路由
    }, &profile);

    // ── 6. Global Middleware (catalog slot filled after mount) ──
    var app_sec = zmodu.security.AppSecurity.init(allocator, io, .{ .jwt_secret = settings.jwt.secret });
    var catalog_slot: zmodu.http.CatalogSlot = .{};
    defer catalog_slot.deinit();
    // Order: trace id → JWT(from catalog) → tenant resolution → ModuleGate → RBAC → data permission
    // The framework's own middleware: it now stamps the request (not just the
    // response header), so the handler's log scope picks the id up for free.
    try server.addMiddleware(zmodu.http.tracingMiddleware());
    try server.addMiddleware(try middleware.jwtAuthMiddleware(&app_sec.module, &catalog_slot, &db_client));
    try server.addMiddleware(middleware.tenantMiddleware());
    try server.addMiddleware(try middleware.moduleGateMiddleware(&catalog_slot));
    try server.addMiddleware(try middleware.permissionGateMiddleware(&catalog_slot));
    try server.addMiddleware(middleware.dataPermissionMiddleware());

    // ── 7. API Routes (v1) — all modules via ComptimeRouter ──
    const AppState = struct {};
    var app_state: AppState = .{};
    const TenantApiT = @TypeOf(tenant_api);
    const UserApiT = @TypeOf(user_api);
    const SubApiT = @TypeOf(sub_api);
    comptime zmodu.http.assertNoDupes(.{ TenantApiT, UserApiT, SubApiT });

    var router = zmodu.http.Router(AppState).init(io, allocator, &server, &app_state);
    defer router.deinit();

    var api_v1 = router.scope("/api/v1");
    try api_v1.mountAll(.{
        .{ .Mod = TenantApiT, .state = &tenant_api },
        .{ .Mod = UserApiT, .state = &user_api },
        .{ .Mod = SubApiT, .state = &sub_api },
    });

    catalog_slot.set(try router.finish());
    std.log.info("[main] route catalog: {d} entries; tenants={s} users={s} plans={s}", .{
        catalog_slot.get().?.entries.len,
        catalog_slot.get().?.moduleFor("/api/v1/tenants") orelse "?",
        catalog_slot.get().?.moduleFor("/api/v1/users") orelse "?",
        catalog_slot.get().?.moduleFor("/api/v1/plans") orelse "?",
    });

    // OpenAPI live from catalog (regenerates each request)
    try server.addRoute(.{
        .method = .GET,
        .path = "openapi.json",
        .handler = try zmodu.http.openApiFromCatalog(&catalog_slot, .{
            .title = "tenant-mgmt",
            .version = "0.1.0",
            .description = "ComptimeRouter catalog (live)",
        }),
    });

    // ── 8. Health endpoints ─────────────────────────
    // 由 productionProfile 挂出：GET /health/live（进程）+ GET /health/ready（依赖）。

    // ── 9. Dashboard ────────────────────────────────
    zmodu.http.Dashboard.system_info.module_count = 3;
    zmodu.http.Dashboard.system_info.test_passed = 413;
    zmodu.http.Dashboard.system_info.started_at = zmodu.time.monotonicNowSeconds();
    // Dashboard routes
    try server.addRoute(.{ .method = .GET, .path = "dashboard", .handler = struct {
        fn handle(ctx: *zmodu.http.Context) !void {
            try ctx.text(200, "Dashboard");
        }
    }.handle });

    // ── 10. Start server ────────────────────────────
    std.log.info("[main] HTTP server listening on http://0.0.0.0:{d}", .{port});
    std.log.info("[main] Dashboard: http://localhost:{d}/dashboard", .{port});
    std.log.info("[main] API v1:    http://localhost:{d}/api/v1/tenants", .{port});
    std.log.info("[main] Health:    http://localhost:{d}/health/live", .{port});

    try server.start();
}
