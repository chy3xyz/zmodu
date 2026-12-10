const std = @import("std");
const zmodu = @import("zmodu");
const zent = @import("zent");
const zmodu_zent = @import("zmodu_zent");
const dev_auth = @import("dev_auth.zig");
const outbox_demo = @import("outbox_demo.zig");
const data_scope_demo = @import("data_scope_demo.zig");
const features_demo = @import("features_demo.zig");
const tx_demo = @import("tx_demo.zig");

const catalog_module = @import("modules/catalog/module.zig");
const catalog = @import("modules/catalog/root.zig");

/// Set by the SIGINT/SIGTERM handler. The handler itself does nothing else —
/// it must stay async-signal-safe — and the main thread (blocked in the
/// poll loop just below `server.runInBackground`) reacts to it.
var shutdown_requested = std.atomic.Value(bool).init(false);

fn onShutdownSignal(_: std.posix.SIG) callconv(.c) void {
    shutdown_requested.store(true, .release);
}

/// One connection to our own port, made after `running` is cleared: it wakes
/// the accept loop's blocked `accept4()` with a valid fd so `start()` can
/// unwind on its own thread and run its `closeListener` defer there. Closing
/// the listener from another thread instead (i.e. `server.stop()`) makes the
/// woken syscall return EBADF, which std.Io.Threaded reports as errnoBug →
/// panic in Debug.
fn wakeBlockedAccept(port: u16) void {
    const fd = std.c.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    if (fd < 0) return;
    defer _ = std.c.close(fd);
    var sa: std.posix.sockaddr.in = .{
        .family = std.posix.AF.INET,
        .port = std.mem.nativeToBig(u16, port),
        .addr = std.mem.nativeToBig(u32, 0x7f000001), // 127.0.0.1
        .zero = std.mem.zeroes([8]u8),
    };
    _ = std.c.connect(fd, @ptrCast(&sa), @sizeOf(std.posix.sockaddr.in));
}

// ═══════════════════════════════════════════════════
// zmodu Application + zent (ent-style) data layer
// See docs/ZENT.md · ComptimeRouter: docs/ROUTE_TABLE.md
//
// Run (requires sibling checkout of chy3xyz/zent):
//   cd examples/zent-modulith && HTTP_PORT=18100 zig build run
// ═══════════════════════════════════════════════════

pub fn main(init: std.process.Init) !void {
    // Concurrent connection fibers: prefer smp_allocator over GPA (lock convoy under wrk).
    const allocator = std.heap.smp_allocator;
    const io = init.io;

    std.log.info("zent-modulith: zmodu + zent demo starting (ComptimeRouter)", .{});

    // --- zent: open SQLite + migrate schema-as-code ---
    // Same DB_* / JWT / HTTP keys as sqlx apps (docs/guide/APP_CONFIG.md).
    // DB_SQLITE wins over legacy ZENT_SQLITE; only sqlite_path is used for zent SQLite.
    const settings = zmodu.AppSettings.load(init.environ_map, .{
        .default_http_port = 18100,
        .legacy_sqlite_keys = &.{"ZENT_SQLITE"},
        .default_jwt_secret = "dev-secret-change-me",
    });
    // :memory: → StoreEnv (single conn). File DB → PooledEnv + ZENT_POOL_* (APP_CONFIG §1.2 / ZENT §6.2).
    const StoreEnvT = zmodu_zent.StoreEnv(zent.sql_sqlite.SQLiteDriver, catalog.persistence.infos);
    const PooledEnvT = zmodu_zent.PooledEnv(zent.sql_sqlite.SQLiteDriver, catalog.persistence.infos);
    const ClientT = catalog.persistence.Client;
    const use_pool = !zmodu.app_settings.isMemorySqlite(settings.database.sqlite_path);

    var store_holder: ?StoreEnvT = null;
    var pool_holder: ?PooledEnvT = null;
    defer {
        if (pool_holder) |*e| e.deinit();
        if (store_holder) |*e| e.deinit();
    }

    const client: *ClientT = if (use_pool) blk: {
        const zent_pool = settings.zent_pool;
        pool_holder = try zmodu_zent.openPooledSqliteFromSettings(
            catalog.persistence.infos,
            allocator,
            settings,
        );
        std.log.info("[zent] ConnPool open min={d} max={d} wait_ms={d} preset_prod={} at {s}", .{
            zent_pool.min_connections,
            zent_pool.max_connections,
            zent_pool.max_wait_ms,
            zent_pool.production_preset,
            settings.database.sqlite_path,
        });
        break :blk &pool_holder.?.client;
    } else blk: {
        store_holder = try StoreEnvT.open(allocator, settings.database.sqlite_path);
        break :blk &store_holder.?.client;
    };

    const env_driver = if (use_pool) pool_holder.?.pool.asDriver() else store_holder.?.driver();

    zmodu_zent.installStdLog(catalog.persistence.infos, client);
    zmodu_zent.installZentErrorMapExtra(&[_]zmodu.http.ErrorMapping{
        .{ .err = error.InvalidQuantity, .status = 400 },
        .{ .err = error.InvalidScope, .status = 400 },
    });
    std.log.info("[zent] migrated schema at {s}", .{settings.database.sqlite_path});

    var store = catalog.persistence.CatalogStore.init(allocator, client.*);
    var catalog_svc = catalog.service.CatalogService.init(&store);
    const CatalogApiT = catalog.api.CatalogApi(@TypeOf(catalog_svc));
    var catalog_api = CatalogApiT.init(&catalog_svc);

    // Generic CRUD via zmodu_zent.CrudApi. Tenant from JWT aud → tenant_id attr
    // (jwtAuthFromCatalog below). PrivacyContext seeds AuditMixin created_by.
    const ProductCrud = zent.crud.CrudService(catalog.persistence.infos, catalog.persistence.ProductInfo, "tenant_id");
    var product_crud = ProductCrud.init(allocator, store.client.product.withContext(.{ .user_id = 1 }));
    const ProductApiT = zmodu_zent.CrudApi(catalog.persistence.infos, catalog.persistence.ProductInfo, .{
        .module_name = "catalog",
        .nest = &.{"products"},
        .tenant_col = "tenant_id",
        .tenant_source = .attr,
    });
    var product_api = ProductApiT.init(&product_crud);

    // Data-scope demo: Doc carries zent.data_scope.Policy, so creates need a
    // context (seed with an .all scope; real requests get one from the
    // scope middleware).
    var seed_scope = zent.data_scope.DataScopeFilter.init("dept_id", "owner_id", .all, .{});
    const seed_doc = client.doc.withContext(seed_scope.context(.{ .tenant_id = 1 }));
    inline for (.{ .{ 1, 1, 3, "alice-notes" }, .{ 1, 1, 3, "alice-roi" }, .{ 1, 2, 9, "bob-report" } }) |seed| {
        var b = try seed_doc.Create();
        defer b.deinit();
        _ = try b.setFieldValue("tenant_id", @as(i64, seed[0]));
        _ = try b.setFieldValue("owner_id", @as(i64, seed[1]));
        _ = try b.setFieldValue("dept_id", @as(i64, seed[2]));
        _ = try b.setFieldValue("title", seed[3]);
        var row = try b.Save();
        client.doc.deinitRow(&row); // zent v0.40+: one-call release
    }

    // Commerce + social demos: Inventory (atomic stock decrement) and a
    // two-level feed (Author -> posts -> comments).
    const alice_id = id: {
        var b = try client.author.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "alice");
        var row = try b.Save();
        defer client.author.deinitRow(&row);
        break :id row.id;
    };
    const post_a = id: {
        var b = try client.post.Create();
        defer b.deinit();
        _ = try b.setFieldValue("author_id", alice_id);
        _ = try b.setFieldValue("title", "hello-zent");
        var row = try b.Save();
        defer client.post.deinitRow(&row);
        break :id row.id;
    };
    const post_b = id: {
        var b = try client.post.Create();
        defer b.deinit();
        _ = try b.setFieldValue("author_id", alice_id);
        _ = try b.setFieldValue("title", "nested-edges");
        var row = try b.Save();
        defer client.post.deinitRow(&row);
        break :id row.id;
    };
    // Comments carry explicit created_at values so the keyset-cursor demo has
    // same-second ties, and one hidden "spam" comment so the eager edge
    // filter (WhereRaw hidden=false) is observable.
    inline for (.{ .{ post_a, "nice post", 100, false }, .{ post_a, "thanks", 100, false }, .{ post_b, "cool", 200, false } }) |seed| {
        var b = try client.comment.Create();
        defer b.deinit();
        _ = try b.setFieldValue("post_id", seed[0]);
        _ = try b.setFieldValue("body", seed[1]);
        _ = try b.setFieldValue("created_at", @as(i64, seed[2]));
        _ = try b.setFieldValue("hidden", @as(bool, seed[3]));
        var row = try b.Save();
        client.comment.deinitRow(&row);
    }
    // Third visible comment on post_a so the edge Limit(2) is observable
    // (newest two visible only)…
    {
        var b = try client.comment.Create();
        defer b.deinit();
        _ = try b.setFieldValue("post_id", post_a);
        _ = try b.setFieldValue("body", "third");
        _ = try b.setFieldValue("created_at", @as(i64, 300));
        _ = try b.setFieldValue("hidden", @as(bool, false));
        var row = try b.Save();
        client.comment.deinitRow(&row);
    }
    // …and a hidden "spam" comment that must never be eager-loaded.
    {
        var b = try client.comment.Create();
        defer b.deinit();
        _ = try b.setFieldValue("post_id", post_a);
        _ = try b.setFieldValue("body", "spam");
        _ = try b.setFieldValue("created_at", @as(i64, 400));
        _ = try b.setFieldValue("hidden", @as(bool, true));
        var row = try b.Save();
        client.comment.deinitRow(&row);
    }
    {
        var b = try client.inventory.Create();
        defer b.deinit();
        _ = try b.setFieldValue("product_id", @as(i64, 1));
        _ = try b.setFieldValue("stock", @as(i64, 100));
        var row = try b.Save();
        client.inventory.deinitRow(&row);
    }
    // Distributed-id demo: account with a time-ordered uuidv7 primary key and
    // a Sensitive api_key (never serialized raw).
    {
        var uuid_buf: [36]u8 = undefined;
        const ts = std.Io.Timestamp.now(init.io, .real);
        const now_ms: i64 = @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_ms));
        const id_str = zent.core.id.format(zent.core.id.uuidv7(now_ms), &uuid_buf);
        var b = try client.account.Create();
        defer b.deinit();
        _ = try b.setFieldValue("id", id_str);
        _ = try b.setFieldValue("name", "alice-api");
        _ = try b.setFieldValue("api_key", "sk-live-secret-123");
        var row = try b.Save();
        client.account.deinitRow(&row);
        std.log.info("[seed] account id={s} (api_key masked on read)", .{id_str});
    }

    const InventoryApiT = features_demo.InventoryApi(ClientT);
    var inventory_api = InventoryApiT.init(client);
    const FeedApiT = features_demo.FeedApi(ClientT);
    var feed_api = FeedApiT.init(client);
    const SummaryApiT = features_demo.SummaryApi(ClientT);
    var summary_api = SummaryApiT.init(client);
    const BatchApiT = features_demo.BatchApi(@TypeOf(product_crud));
    var batch_api = BatchApiT.init(&product_crud);
    const UpsertApiT = features_demo.UpsertApi(ClientT);
    var upsert_api = UpsertApiT.init(client);
    const FeedModernApiT = features_demo.FeedModernApi(ClientT);
    var feed_modern_api = FeedModernApiT.init(client);
    const FeedJoinApiT = features_demo.FeedJoinApi(ClientT);
    var feed_join_api = FeedJoinApiT.init(client);
    const OrderApiT = tx_demo.OrderApi(ClientT);
    var order_api = OrderApiT.init(client);
    const AccountApiT = tx_demo.AccountApi(ClientT);
    var account_api = AccountApiT.init(client, io);

    // Interceptor demo (zent v0.33): a DEDICATED client over the same driver
    // whose interceptor carries a fixed sentinel tenant — omitted tenant_id
    // is filled on create, queries are transparently scoped. The shared
    // client above keeps explicit-tenant semantics for the other routes.
    var injection_client = zent.codegen.client.makeClient(catalog.persistence.infos, allocator, env_driver);
    const injection_tenant: i64 = features_demo.InterceptorApi(@TypeOf(injection_client)).sentinel_tenant;
    try zent.codegen.client.UseInterceptor(
        catalog.persistence.infos,
        &injection_client,
        features_demo.InterceptorApi(@TypeOf(injection_client)).interceptor(&injection_tenant),
    );
    // UseInterceptor heap-allocates the chain on this root client value; the
    // matching DeinitClient frees it at shutdown (after the server thread is
    // joined below, since interceptor_api serves requests until then).
    defer zent.codegen.client.DeinitClient(catalog.persistence.infos, &injection_client);
    const InterceptorApiT = features_demo.InterceptorApi(@TypeOf(injection_client));
    var interceptor_api = InterceptorApiT.init(&injection_client);

    // Outbox demo: transactional enqueue + on-demand/cron dispatch.
    var outbox_dispatcher = outbox_demo.Dispatcher{
        .allocator = allocator,
        .client = client,
        .io = io,
    };
    const OutboxApiT = outbox_demo.OutboxDemoApi();
    var outbox_api = OutboxApiT.init(&outbox_dispatcher);

    // Data-scope demo API (scope middleware fills attrs; handler queries
    // through the scoped zent client).
    const DocApiT = data_scope_demo.DocApi(ClientT);
    var doc_api = DocApiT.init(client);

    // Outbox cron: dispatch pending events every minute. The background
    // thread uses its OWN connection (file-backed SQLite only), so it never
    // shares a driver with request fibers.
    var cron_driver: ?zent.sql_sqlite.SQLiteDriver = null;
    var cron_client: ?catalog.persistence.Client = null;
    if (std.mem.eql(u8, settings.database.sqlite_path, ":memory:")) {
        std.log.warn("[cron] in-memory DB: outbox cron disabled (set DB_SQLITE=/path/db.sqlite to enable)", .{});
    } else {
        cron_driver = try zmodu_zent.sqlite.open(allocator, settings.database.sqlite_path);
        cron_client = zent.codegen.client.makeClient(catalog.persistence.infos, allocator, cron_driver.?.asDriver());
    }
    const CronCtx = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        client: ?*catalog.persistence.Client,
    };
    var cron_ctx = CronCtx{
        .allocator = allocator,
        .io = io,
        .client = if (cron_client) |*c| c else null,
    };
    var cron = zmodu.cron.Scheduler.init(allocator, io);
    defer cron.deinit();
    try cron.addJob("outbox-dispatch", try zmodu.cron.Expression.parse("* * * * *"), struct {
        fn run(ctx: ?*anyopaque) void {
            const c: *CronCtx = @ptrCast(@alignCast(ctx.?));
            if (c.client) |cl| {
                var disp = outbox_demo.Dispatcher{ .allocator = c.allocator, .client = cl, .io = c.io };
                _ = disp.dispatchOnce() catch |err| std.log.err("[cron] outbox dispatch failed: {s}", .{@errorName(err)});
            }
        }
    }.run, &cron_ctx);
    try cron.start();

    // --- zmodu modules ---
    var modules = try zmodu.scanModules(allocator, .{catalog_module});
    defer modules.deinit();
    try zmodu.validateModules(&modules);
    try zmodu.startAll(&modules);
    defer zmodu.stopAll(&modules);

    const port = settings.http.port;

    var server = zmodu.http.Server.init(io, allocator, port);
    defer server.deinit();
    settings.applyHttp(&server, .{});

    var profile_state = zmodu.http.HttpProfileState.init(allocator);
    defer profile_state.deinit(allocator);
    try zmodu.http.applyHttpDefaults(&server, .{
        .security_basics = true,
        .access_log = false, // quieter for local demo
        .metrics = false,
    }, &profile_state);

    var catalog_slot: zmodu.http.CatalogSlot = .{};
    defer catalog_slot.deinit();

    // JWT stack: verifies Bearer tokens on non-public routes and writes the
    // `tenant_id` attr from the token `aud` claim — the only tenant source the
    // products CRUD trusts.
    var app_sec = zmodu.security.AppSecurity.init(allocator, io, .{ .jwt_secret = settings.jwt.secret });
    try server.addMiddleware(try zmodu.http.jwtAuthFromCatalog(&app_sec.module, &catalog_slot, .{}));

    try server.addMiddleware(try zmodu.http.moduleGate(&catalog_slot, .{ .unknown = .allow }));

    // Dev token mint — a backdoor by construction, so it only exists when
    // ZENT_DEV_TOKEN=1. See dev_auth.zig.
    const dev_token_enabled = std.mem.eql(u8, init.environ_map.get("ZENT_DEV_TOKEN") orelse "", "1");
    const DevAuthApiT = dev_auth.DevAuthApi(@TypeOf(app_sec.module));
    var dev_auth_api = DevAuthApiT.init(&app_sec.module);

    comptime zmodu.http.assertNoDupes(.{ CatalogApiT, ProductApiT, OutboxApiT, DocApiT, InventoryApiT, FeedApiT, SummaryApiT, BatchApiT, UpsertApiT, FeedModernApiT, FeedJoinApiT, OrderApiT, AccountApiT, DevAuthApiT });

    const AppState = struct {};
    var app_state: AppState = .{};
    var router = zmodu.http.Router(AppState).init(io, allocator, &server, &app_state);
    defer router.deinit();
    router.default_auth = .public;

    var api_v1 = router.scope("/api/v1");
    try api_v1.mountAll(.{
        .{ .Mod = CatalogApiT, .state = &catalog_api },
        .{ .Mod = ProductApiT, .state = &product_api },
        .{ .Mod = OutboxApiT, .state = &outbox_api },
        .{ .Mod = InventoryApiT, .state = &inventory_api },
        .{ .Mod = FeedApiT, .state = &feed_api },
        .{ .Mod = SummaryApiT, .state = &summary_api },
        .{ .Mod = BatchApiT, .state = &batch_api },
        .{ .Mod = UpsertApiT, .state = &upsert_api },
        .{ .Mod = FeedModernApiT, .state = &feed_modern_api },
        .{ .Mod = FeedJoinApiT, .state = &feed_join_api },
        .{ .Mod = OrderApiT, .state = &order_api },
        .{ .Mod = AccountApiT, .state = &account_api },
        .{ .Mod = InterceptorApiT, .state = &interceptor_api },
    });
    var docs_scope = try api_v1.use(.{ .func = data_scope_demo.scopeMiddleware });
    try docs_scope.mount(DocApiT, &doc_api);
    if (dev_token_enabled) try api_v1.mount(DevAuthApiT, &dev_auth_api);
    catalog_slot.set(try router.finish());

    try server.addRoute(.{
        .method = .GET,
        .path = "openapi.json",
        .handler = try zmodu.http.openApiFromCatalog(&catalog_slot, .{
            .title = "zent-modulith",
            .version = "0.1.0",
            .description = "ComptimeRouter + zent catalog",
        }),
    });

    try server.addRoute(.{
        .method = .GET,
        .path = "health/live",
        .handler = struct {
            fn handle(ctx: *zmodu.http.Context) !void {
                try ctx.json(200, "{\"status\":\"UP\",\"data\":\"zent\"}");
            }
        }.handle,
    });

    std.log.info("[main] route catalog: {d} entries", .{catalog_slot.get().?.entries.len});
    std.log.info("[main] listening http://127.0.0.1:{d}", .{port});
    std.log.info("[main] POST /api/v1/tenants?name=&domain=", .{});
    std.log.info("[main] CrudApi: GET/POST /api/v1/products (Bearer token; tenant from JWT aud)", .{});
    std.log.info("[main] CrudApi: GET/PUT/DELETE /api/v1/products/<id> (Bearer token)", .{});
    if (dev_token_enabled) {
        std.log.warn("[main] dev token mint ENABLED: POST /api/v1/dev/token?tenant_id=1&sub=1 (never enable in production)", .{});
    } else {
        std.log.info("[main] products routes need a Bearer token; set ZENT_DEV_TOKEN=1 to expose POST /api/v1/dev/token", .{});
    }
    std.log.info("[main] POST /api/v1/outbox/enqueue?aggregate_type=&aggregate_id=&event_type=&payload=", .{});
    std.log.info("[main] POST /api/v1/outbox/dispatch (manual; cron every minute when file-backed)", .{});
    std.log.info("[main] GET  /api/v1/docs?user_id=&tenant_id=&scope=self_|dept_only|dept_custom&dept_ids=", .{});
    std.log.info("[main] POST /api/v1/inventory/decrement?product_id=1&qty= (atomic stock, oversell-safe)", .{});
    std.log.info("[main] GET  /api/v1/feed/authors (two-level WithEdge posts.comments)", .{});
    std.log.info("[main] GET  /api/v1/feed/comments?cursor_ts=&cursor_id=&page_size=&desc= (composite keyset)", .{});
    std.log.info("[main] POST /api/v1/feed/bulk-delete (body {{\"ids\":[...]}}) (bulk soft delete)", .{});
    std.log.info("[main] POST /api/v1/orders?product_id=1&qty= (tx: order + savepoint stock + afterCommit events)", .{});
    std.log.info("[main] GET  /api/v1/orders/<id>", .{});
    std.log.info("[main] POST /api/v1/accounts?name=&api_key= (uuidv7 id)", .{});
    std.log.info("[main] GET  /api/v1/accounts/<uuid> (toMaskedJson)", .{});
    std.log.info("[main] GET  /api/v1/events (SSE)", .{});
    std.log.info("[main] PUT  /api/v1/sku-stock (v0.30 SaveOrUpdateOn upsert + v0.31 field.Decimal)", .{});
    std.log.info("[main] GET  /api/v1/feed2/authors-with-posts (v0.31 WithEdgeOptions inner join, arena copies)", .{});
    std.log.info("[main] GET  /api/v1/feed3/posts-with-author (v0.88 joinEdge 单语句内联 author)", .{});
    std.log.info("[main] OpenAPI: http://127.0.0.1:{d}/openapi.json", .{port});

    // Graceful shutdown: smoke.sh ends the run with SIGTERM and the process
    // must return from main so the debug SafeAllocator's leak report reaches
    // the log (it only prints when main returns). The handler just sets a
    // flag; this thread flips `running` and dials the port once to wake the
    // accept loop — see wakeBlockedAccept for why stop() is not used here.
    const shutdown_handler = std.posix.Sigaction{
        .handler = .{ .handler = onShutdownSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &shutdown_handler, null);
    std.posix.sigaction(std.posix.SIG.TERM, &shutdown_handler, null);

    const server_thread = try server.runInBackground();
    while (!shutdown_requested.load(.acquire)) {
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 50 * std.time.ns_per_ms }, null);
    }
    server.running.store(false, .monotonic);
    wakeBlockedAccept(port);
    server_thread.join();
}
