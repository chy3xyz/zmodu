# Declarative Routing & Authentication (`ComptimeRouter`)

This reference defines zmodu's compile-time HTTP routing (`Router(State)` + `RouteSpec`), Path A catalog JWT authentication, RBAC permission gates, WebSocket/SSE route tables, and production server profiles.

## 1. Recommended Stack vs Legacy Middleware

| Feature | `ComptimeRouter` + Path A (Recommended) | Legacy Auth Middleware |
|---------|-----------------------------------------|------------------------|
| Route declaration | `pub const routes = [_]http.RouteSpec(State){ ... }` | Runtime `router.scope(p).get(...)` |
| JWT verification | `http.jwtAuthFromCatalogWithPermissions` | `security.auth.jwtAuth*` / `rbacJwtMiddleware*` |
| Authorization gate | `http.permissionGateWith(&slot, .{ .mode = .rbac })` | `ctx.auth_info` + manual `requirePermission` |
| Handler state | `ctx.user_data` holds `*State` (read via `ctx.state(T)`) | `ctx.user_data` untouched (`AuthInfo` in `ctx.auth_info`) |
| Identity attributes | `ctx.userId()`, `ctx.tenantId()`, `ctx.permissionMatches(...)` | `ctx.authInfo()` |

Use the **left column** (`ComptimeRouter` + Path A catalog JWT/RBAC) for all new applications and `zmodu scaffold --with-auth` projects.

## 2. Core Routing Types

### 2.1 `RouteMeta` and `Auth`

```zig
pub const Auth = enum { inherit, public, optional, jwt };

pub const RouteMeta = struct {
    auth: Auth = .inherit,
    /// Permission code (`|` = OR); checked when `permissionGateWith` runs in `.mode = .rbac`
    permission: ?[]const u8 = null,
    /// Coarse portal/role name (`|` = OR); checked before `permission`
    roles: ?[]const u8 = null,
    /// Defaults to the mounted module's `module_name`
    module: ?[]const u8 = null,
    /// OpenAPI annotations (do not affect runtime authentication)
    summary: ?[]const u8 = null,
    description: ?[]const u8 = null,
    request_body: ?[]const u8 = null,
    sse: bool = false,
    openapi_params: []const http.ApiParam = &.{},
};
```

### 2.2 `RouteSpec(State)`

```zig
pub fn RouteSpec(comptime State: type) type {
    return struct {
        method: http.Method,
        /// Relative path without leading slash (e.g. "{id}" or "login")
        path: []const u8,
        /// Typed handler receiving `*http.Context` and `*State`
        handler: *const fn (*http.Context, *State) anyerror!void,
        meta: RouteMeta = .{},
    };
}
```

Path parameter limit: each route supports up to **8** `{...}` segments (`RouteParams.MAX`). Exceeding 8 parameters returns `error.TooManyRouteParams` at route registration time.

### 2.3 Module Route Table Contract

```zig
const http = @import("zmodu").http;

pub fn OrderApi(comptime Service: type) type {
    return struct {
        const Self = @This();
        service: *Service,

        pub const module_name = "order";
        pub const nest = .{"orders"};
        pub const State = Self;

        pub const routes = [_]http.RouteSpec(State){
            .{ .method = .GET, .path = "{id}", .handler = getOrder, .meta = .{ .auth = .jwt } },
            .{ .method = .DELETE, .path = "{id}", .handler = cancelOrder, .meta = .{ .permission = "order:cancel" } },
            .{ .method = .POST, .path = "login", .handler = login, .meta = .{ .auth = .public } },
        };

        // WebSocket routes MUST explicitly set `.meta.auth = .public` (enforced at compile time)
        pub const ws_routes = [_]http.WsSpec(State){
            .{
                .path = "ws",
                .on_connect = onConnect,
                .on_message = onMessage,
                .on_close = onClose,
                .meta = .{ .auth = .public, .module = "order" },
            },
        };

        fn getOrder(ctx: *http.Context, self: *State) !void {
            const id = try ctx.paramInt(i64, "id");
            _ = self;
            try ctx.jsonStruct(200, .{ .id = id, .tenant = ctx.tenantId() });
        }

        fn cancelOrder(ctx: *http.Context, _: *State) !void {
            try ctx.jsonStruct(200, .{ .cancelled = true });
        }

        fn login(ctx: *http.Context, _: *State) !void {
            try ctx.jsonStruct(200, .{ .token = "..." });
        }
    };
}
```

### 2.3.1 WebSocket callbacks: state lives on the session

`on_connect` is the only WebSocket callback that receives `*Context`. At that point `ctx.user_data` is the route's state pointer (`WsSpec.user_data` when set, otherwise the pointer passed to `mount`), so `ctx.state(State)` works there, as do `ctx.query` and headers for the handshake. `on_message` and `on_close` receive only the pointer `on_connect` returned.

That is intentional. With `setWsUring`, the connection fiber returns right after `on_connect` and the HTTP `Context` is released; the ring keeps only the session pointer and the two callbacks. A `*Context` handed to `on_message` would dangle on that path.

Put whatever `on_message` / `on_close` need on the session in `on_connect`:

```zig
const Session = struct {
    user_id: u64,
    service: *ImService, // captured while `ctx` is still alive
};

fn onConnect(ctx: *http.Context, framer: *anyopaque) ?*anyopaque {
    _ = framer;
    const self = ctx.state(ImApi) catch return null;
    const user_id = verifyBearer(ctx) orelse return null; // identity is checked here, not by RouteMeta
    const session = self.service.allocator.create(Session) catch return null;
    session.* = .{ .user_id = user_id, .service = self.service };
    return session;
}

fn onMessage(session_ptr: ?*anyopaque, msg: []const u8, kind: http.WsFrameKind) void {
    const session: *Session = @ptrCast(@alignCast(session_ptr orelse return));
    session.service.onFrame(session.user_id, msg, kind);
}

fn onClose(session_ptr: ?*anyopaque) void {
    const session: *Session = @ptrCast(@alignCast(session_ptr orelse return));
    session.service.unregister(session.user_id);
    session.service.allocator.destroy(session);
}
```

A module-level `var` holding the service is the wrong substitute: it is shared by every `Application` instance in the process, and a forgotten assignment makes `on_close` drop the connection on the floor. The scaffolded IM gateway does this correctly — `WsSession.gateway` is set in `ImGateway.accept`, and `onMessage` / `onClose` read it back from the session.

### 2.4 Mounting Modules & Compile-Time Duplicate Detection

```zig
comptime http.assertNoDupes(.{ OrderApi, UserApi });

var router = http.Router(AppState).init(init.io, allocator, &server, &app_state);
defer router.deinit();

var api_v1 = router.scope("/api/v1");
try api_v1.mountAll(.{
    .{ .Mod = OrderApi, .state = &order_api },
    .{ .Mod = UserApi, .state = &user_api },
});

catalog_slot.set(try router.finish());
```

For dynamic runtime routes (plugins, ad-hoc admin endpoints), use `router.scope("/api").get("ping", handler, null)`. Runtime routes do not enter `RouteCatalog` and are not inspected by `permissionGate`, OpenAPI export, or `Testkit.auditAuthCoverage`.

## 3. Path A Authentication & Multi-Portal RBAC

### 3.1 Wiring Catalog JWT + RBAC Gate

```zig
var catalog_slot = http.CatalogSlot.init();
defer catalog_slot.deinit(allocator);

const table = security.Rbac.RolePermissionTable{
    .rows = &.{
        .{ .role = "admin", .permissions = &.{ "tenant:suspend", "tenant:write" } },
        .{ .role = "user", .permissions = &.{"tenant:read"} },
    },
};

try server.addMiddleware(try http.jwtAuthFromCatalogWithPermissions(
    &sec,
    &catalog_slot,
    try http.catalogLoaderFromTable(&table),
    .{},
));
try server.addMiddleware(try http.moduleGate(&catalog_slot, .{ .unknown = .allow }));
try server.addMiddleware(try http.permissionGateWith(&catalog_slot, .{ .mode = .rbac }));

// Mount all modules, then populate catalog_slot:
try api_v1.mountAll(.{ ... });
catalog_slot.set(try router.finish());
```

For database-backed role permissions, pass `try zmodu.security.CatalogPermDb.loaderFromClient(&db_client)`.

Seed the catalog with `CatalogPermDb.ensureSchema(&db_client)` + `CatalogPermDb.grant(&db_client, role, permission)` once at startup; both are dialect-aware, so the same call works on SQLite, PostgreSQL and MySQL (`grant` is idempotent — re-running it is a no-op).

### 3.2 Multi-Portal Identity & Custom Permission Loaders

zmodu does not add a custom `type` enum to `JwtPayload`. Instead, map multi-portal identities (e.g., storefront customer, merchant staff, supplier, platform admin) onto standard JWT claims:

| Concept | JWT / Framework Slot | Rule |
|---------|----------------------|------|
| User ID | JWT `sub` → attr `"user_id"` | Read via `ctx.userId()` / `ctx.requireUserId()` |
| Tenant / Store ID | JWT `aud` → attr `"tenant_id"` | Mint with `generateTokenWithTenant(sub, roles, aud)`; read via `ctx.tenantId()` |
| Portal / Coarse Role | JWT `roles` → attr `"roles"` | Gate with `RouteMeta.roles = "shop\|admin"` |
| Fine-Grained RBAC | `CatalogPermissionLoader` → attr `"permissions"` (CSV) | Gate with `RouteMeta.permission = "order:cancel"` |
| Route Handler State | `ctx.user_data` (`*State`) | Read via `ctx.state(T)`; never store `AuthInfo` in `user_data` |

Custom `CatalogPermissionLoader` signature:

```zig
// CatalogPermLoadInput = struct { sub: []const u8, aud: []const u8, roles: []const []const u8 }
pub const CatalogPermissionLoader = *const fn (
    allocator: std.mem.Allocator,
    input: http.CatalogPermLoadInput,
) anyerror![]u8;
```

### 3.3 Pluggable `AuthBackend`, Envelopes & CI Coverage Audit

- **Custom auth backends**: Use `http.authFromCatalog(&slot, backend, .{})` to wrap non-JWT backends (session stores, Redis tokens) while keeping `RouteMeta.auth == .public` as the single bypass source of truth.
- **Response envelope dialects**: Call `ctx.setEnvelope(.thinkphp | .ruoyi | .default)` and use `ctx.okValue(v)`, `ctx.fail(msg)`, `ctx.failCode(code, msg)`, `ctx.unauth(msg)`, and `ctx.paginated(items, total)`.
- **CI auth coverage audit**: Call `http.Testkit.auditAuthCoverage(allocator, &server, &slot)` in tests to dispatch unauthenticated requests to every catalog route and verify that all non-public routes return `401` and all `.public` routes do not return `401`.

## 4. Extractors, `resultHandler`, and SSE

### 4.1 Typed Request Extractors

```zig
const id = (try http.extractPath(ctx, .{ .id = u64 })).id;
const query = try http.extractQuery(ctx, .{ .page = u32, .size = u32 });
const body = try http.extractJsonValidated(ctx, CreateOrderDto, order_rules);
```

### 4.2 Thin Handlers with `http.resultHandler`

Wrap handlers that return a value directly so the framework serializes the `200 OK` envelope automatically:

```zig
fn getUser(ctx: *http.Context, self: *State) !UserDto {
    const id = try ctx.paramInt(i64, "id");
    return self.svc.findUser(id);
}

pub const routes = [_]http.RouteSpec(State){
    .{ .method = .GET, .path = "{id}", .handler = http.resultHandler(State, UserDto, getUser) },
};
```

### 4.3 Server-Sent Events (SSE)

Declare SSE routes in `pub const sse_routes = [_]http.SseSpec(State){ ... }` (or set `.meta = .{ .sse = true }`). Inside the handler:

```zig
var sse = try http.sse(ctx);
if (http.lastEventId(ctx)) |last_id| {
    _ = last_id;
}
try sse.sendEvent("update", "{\"progress\":50}");
try sse.done();
```

## 5. Production Profile & Backpressure Ordering

Mount `http.productionProfile` **before** registering any routes:

| Layer | Configuration Field | Protection |
|-------|---------------------|------------|
| Connection limit | `max_connections` / `over_limit_response` | Prevents file descriptor and memory exhaustion under connection floods |
| Header deadline | `header_timeout_ms` | Guards against Slowloris attacks; cleared once headers are parsed |
| Body deadline | `body_timeout_ms` (default 30s) | Guards against Slow-POST attacks; returns HTTP `408` on timeout |
| HTTP/2 limits | Inherited via `Server.http2ServeOptions` | Applies `max_body_size`, 16 KiB / 100 header limits (`SETTINGS_MAX_HEADER_LIST_SIZE`), and idle read timeout to h2c/HTTP/2 |
| Handler timeout | `request_timeout_ms` | Bounds handler execution duration |
| Probe fast path | `liveness_bypass_middleware` (default `true`) | `/health/live` skips the middleware chain (`Route.bypass_middleware`); `/health/ready` keeps it |
| WebSocket outbound | `ws_write_timeout_ms` + `WsFramer.isWritable()` | Prevents slow WebSocket readers from blocking writer threads |

### 5.1 HTTP / WebSocket capacity contract (planning)

These are **planning defaults**, not a published 10k/50k bench result (GitHub #14).
Measure on your host with `examples/http-stress-test` (HTTP) and
`bash scripts/ws-capacity-notes.sh` (knobs + formula; `PRINT_LINUX_SOAK=1` for the
10k/50k recipe).

**Evidence status (2026-12-10)**

| Host | Result | Claim |
|------|--------|-------|
| zim macOS Intel ReleaseFast | 1,100/1,100 WS soak 10m, 0 errors, p99 handshake 33 ms | Baseline only — **not** a 10k claim |
| macOS native `ws-capacity` (Threaded Io) | handshake_ok ≈ **4095**, then `ConcurrencyUnavailable` shed; `http_connections_rejected_total` matches handshake_err | **Platform ceiling** — Darwin `kern.num_taskthreads` (often 4096) + one OS thread per blocked conn (#24). Not a framework soft-cap. |
| OrbStack Docker Linux aarch64 (`7.0.14-orbstack`, ~10 CPU / 12 GiB), `ReleaseFast`, `-Ddb=none` | **10 000/10 000** idle hold 60 s + **10 000×1 msg/s** hold 30 s: handshake_err=0, dropped=0, p99 handshake ≈ 7 ms; peak ≈ 10 004 fd, ≈ 2.9 GiB RSS, `http_connections_rejected_total=0` | **OrbStack VM 10k evidence** — not bare-metal; see `bash scripts/ws-capacity-orbstack.sh` |
| Linux bare-metal 10k / 50k | *not run* | Optional; 50k ≈ 线性外推需 ≳14 GiB RSS on this build |
| Nightly CI 10k WS | deferred until a runner class matches the baseline host | — |

**macOS vs Linux:** production multi-k WS = **Linux** (`ws_uring` / no per-connection fiber). On Darwin, `std.Io.Threaded` + `conn_group.concurrent` holds an OS thread for each blocked connection; past `kern.num_taskthreads` the accept loop sheds with `http_connections_rejected_total` (+ optional raw 503 when `over_limit_response = .unavailable`). Do not treat ~4095 as a zmodu knob — raise host thread budget, split processes, or run on Linux. Probe: `zmodu.OsLimits.recommendedMaxConnections()`; warn at boot with `Preflight.threadedIoBudgetCheck` (and `Server.start` once when over budget).

**OrbStack formula (this build, pool ≥ concurrent WS):** ≈ **290 KiB RSS / idle WS** + small baseline; **≈ 1 fd / connection**.  
`ws_buffer_pool_max` **must be ≥ concurrent WS** — otherwise `acquire` fails and the read loop ends (first 10k attempt capped at ~4096 alive).

| Knob | Default / note | Capacity meaning |
|------|----------------|------------------|
| `max_connections` | `0` = unlimited (set explicitly in production) | Hard accept cap; over → `over_limit_response` |
| `over_limit_response` | `.close` | `.close` = TCP close, **no** HTTP bytes; `.unavailable` = raw `503` then close (**no** `Retry-After`) |
| `ws_buffer_pool_max` | via `productionProfile` | Shared 4 KiB WS read buffers; omit → per-connection alloc |
| `ws_write_timeout_ms` | `0` inherits `response_write_timeout_ms` (30 s) | Slow reader: write fails / socket shut down — stalls **that** connection's writer fiber only; fan-out should `WsFramer.isWritable()` then drop |
| `socket_buffer_bytes` | `2048` | OS send buffer hint; `0` = OS default |
| `header_timeout_ms` / `body_timeout_ms` / `idle_timeout_ms` | see `Server.Config` | slowloris / Slow-POST / keep-alive idle |

**Rough fd / RSS budget** (order-of-magnitude for capacity planning; validate locally):

- Each accepted TCP/WS connection ≈ **1 fd** on the server (+ client side elsewhere).
- With `ws_buffer_pool_max = N`, steady WS read buffers ≈ `min(live_ws, N) × 4 KiB` plus
  per-connection control structs (typically low hundreds of bytes to a few KiB — profile
  with your handler state).
- Rule of thumb for planning: **~1k idle WS ≈ 1k fd + (pool hit × 4 KiB) + app state**.
  For 10k–50k targets, raise `ulimit -n`, kernel `somaxconn` / backlog, and set
  `max_connections` below the fd ceiling with headroom for dial-out and DB pools.
- TLS: terminate at LB/sidecar for capacity runs unless you explicitly need process-local
  TLS; framework HTTP TLS is not the default production path (see `examples/production-deploy/`).

**Overload + metrics** (`productionProfile` with `prometheus = true`):

| Series | Meaning |
|--------|---------|
| `http_active_connections` | Current accepts being served (`Server.active_connections`) |
| `http_connections_rejected_total` | Shed by `max_connections` **or** `conn_group.concurrent` backpressure |

Prefer `.close` under flood (cheap). Prefer `.unavailable` when clients must see 503.
There is **no** `Retry-After` on the over-limit path (accept-thread raw write).

**Linux / OrbStack soak (in-tree):**

```bash
bash scripts/ws-capacity-orbstack.sh                 # default 1k idle
CONNS=10000 HOLD=60 RATE=0 bash scripts/ws-capacity-orbstack.sh
CONNS=10000 HOLD=30 RATE=1 bash scripts/ws-capacity-orbstack.sh
```

Builds `zig build ws-capacity -Dtarget=aarch64-linux-gnu.2.34 -Doptimize=ReleaseFast -Ddb=none`,
runs server+client in one Linux container (`zmodu-ws-capacity-runner:local`).  
Client-only: `python3 scripts/ws-capacity-client.py …`. Notes: `PRINT_LINUX_SOAK=1 bash scripts/ws-capacity-notes.sh`.
