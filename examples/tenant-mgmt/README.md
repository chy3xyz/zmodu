# Multi-Tenant Management System — zmodu Best Practice Demo

A complete multi-tenant SaaS management system built with **zmodu v0.39.11** / **Zig 0.17**, demonstrating framework best practices. This is the **flagship runnable example** (see `scripts/ci-integration.sh`).

> **多租户是可选项。** 本示例演示 Tenant → JWT → DataPermission 中间链 + 表级 `tenant_id` 隔离。单租户应用可省略租户中间件，见 [`docs/reference/ARCHITECTURE.md`](../../docs/reference/ARCHITECTURE.md) § Multi-Tenancy (Optional) 与 [`examples/basic/`](../basic/)。

## Architecture

```
HTTP Request
  ↓
Middleware Chain (Tenant → JWT → DataPermission)
  ↓
API Routes (/api/v1/...)
  ↓
Service Layer (business logic + validation)
  ↓
Persistence Layer (SQLx/ORM repository)
  ↓
Database (tenants / users / subscriptions / plans)
```

## Module Structure (3 modules)

```
src/modules/
├── tenant/         # Tenant CRUD, tier management, status
│   ├── module.zig  # Declaration: name, dependencies, init/deinit
│   ├── model.zig   # Data structures + sql_table_name
│   ├── persistence.zig  # ORM repository (SQLx)
│   ├── service.zig      # Business logic + validation
│   ├── api.zig          # HTTP routes + JSON handlers
│   └── root.zig         # Barrel exports
├── user/           # User management, tenant-isolated queries
│   └── ... (same 6 files)
└── subscription/   # Plans, subscriptions, billing
    └── ... (same 6 files)
```

## Best Practices Demonstrated

| Practice | Implementation |
|----------|---------------|
| **Module System** | 3 modules, each with 6 standardized files |
| **Comptime Generics** | `TenantService(comptime Persistence: type)` |
| **Tenant Isolation** | All queries scoped by `tenant_id`; tenant context from JWT `aud` or `X-Tenant-ID` header (never URL query) |
| **Error Handling** | 统一错误信封 `ctx.sendErrorResponse(code, 0, msg)`；新应用默认 RFC 7807（`http.useRfc7807Errors` + `http.respondErr`） |
| **Middleware Chain** | JWT(+role→perm) → Tenant resolution → ModuleGate → PermissionGate(rbac) → DataPermission |
| **API Versioning** | `/api/v1/` prefix via `router.scope("/api/v1")` |
| **ComptimeRouter** | All 3 modules: `routes` + `mountAll`; catalog drives JWT/ModuleGate/PermissionGate |
| **RBAC** | `RolePermissionTable` (or `CatalogPermDb` for SQLite): JWT role → permission codes |
| **OpenAPI** | Live `openApiFromCatalog` → `GET /openapi.json` |
| **Health Probes** | `/health/live` for K8s liveness |
| **Dashboard** | `/dashboard` 占位文本路由；`productionProfile` 内建仪表盘本示例显式关闭（`.dashboard = false`） |
| **Business Enums** | Type-safe `TenantTier`, `UserRole`, `SubscriptionStatus` |
| **Lifecycle** | `scanModules` → `validateModules` → `startAll` / `stopAll` |
| **Dependency Injection** | Persistence → Service → API chain assembly |
| **Module Declaration** | Each module declares dependencies explicitly |

## Quick Start

```bash
# 1. Navigate
cd examples/tenant-mgmt

# 2. Set environment (default 18080 if unset; avoid conflicting with :8080)
export HTTP_PORT=18080
export JWT_SECRET=dev-secret          # HS256 signing key (AppSecurity + wall clock)
export TENANT_MGMT_SQLITE=:memory:   # or path to file

# 3. Run (sqlite-only by default via -Ddb=; see docs/guide/SQLX_DRIVERS.md)
zig build -Ddb=sqlite run
# → Server starts on http://localhost:18080

# 4. Get a JWT for API calls (from repo root)
# cd ../.. && zig build gen-jwt-token && JWT_SECRET=dev-secret ./zig-out/bin/gen-jwt-token

# 5. Explore
open http://localhost:18080/dashboard
curl -s http://localhost:18080/openapi.json | head
# JWT with roles (admin/owner map to tenant:suspend):
# JWT_SECRET=dev-secret JWT_ROLES=admin,user ./zig-out/bin/gen-jwt-token
# JWT_SECRET=dev-secret JWT_ROLES=user ./zig-out/bin/gen-jwt-token  # DELETE → 403
```

## Tests

```bash
cd examples/tenant-mgmt
zig build test   # module graph + routed catalog, no HTTP server started
```

## API Reference

### Tenants
| Method | Endpoint | Description |
|--------|----------|-------------|
| `GET` | `/api/v1/tenants` | List all active tenants |
| `POST` | `/api/v1/tenants?name=X&domain=Y&tier=free` | Create tenant |
| `GET` | `/api/v1/tenants/{id}` | Get tenant details |
| `PUT` | `/api/v1/tenants/{id}/tier?tier=pro` | Upgrade/downgrade tier |
| `DELETE` | `/api/v1/tenants/{id}` | Suspend tenant (`permission=tenant:suspend`) |

### Users
Tenant context comes from JWT `aud` or the `X-Tenant-ID` header (never `?tenant_id=` — client-tamperable):

| Method | Endpoint | Description |
|--------|----------|-------------|
| `GET` | `/api/v1/users` + `X-Tenant-ID: 1` | List users in tenant |
| `POST` | `/api/v1/users?username=X&email=Y&role=admin` + `X-Tenant-ID: 1` | Create user |
| `GET` | `/api/v1/users/{id}` + `X-Tenant-ID: 1` | Get user (tenant-isolated) |

### Subscriptions
| Method | Endpoint | Description |
|--------|----------|-------------|
| `GET` | `/api/v1/plans` | List available plans |
| `POST` | `/api/v1/subscriptions?plan_id=2` + `X-Tenant-ID: 1` | Subscribe tenant |
| `GET` | `/api/v1/subscriptions/{tenant_id}` + matching tenant context | Get tenant subscription (403 on cross-tenant) |
| `DELETE` | `/api/v1/subscriptions/{id}` | Cancel subscription |

### System
| Method | Endpoint | Description |
|--------|----------|-------------|
| `GET` | `/health/live` | K8s liveness probe（productionProfile 挂出） |
| `GET` | `/health/ready` | Readiness probe（productionProfile 挂出） |
| `GET` | `/metrics` | Prometheus 黄金信号（productionProfile 挂出） |
| `GET` | `/openapi.json` | OpenAPI live from catalog |
| `GET` | `/dashboard` | 占位文本路由（非交互仪表盘） |

## Production Deployment

```bash
# Docker
docker compose -f ../../docker-compose.yml up -d

# Or standalone binary (sqlite-only — see docs/guide/SQLX_DRIVERS.md)
zig build -Doptimize=ReleaseSafe -Ddb=sqlite
./zig-out/bin/tenant-mgmt
```

## Configuration notes

Standard keys: [`docs/guide/APP_CONFIG.md`](../../docs/guide/APP_CONFIG.md) via
`zmodu.AppSettings.load`（`DB_*` / `HTTP_*` / `JWT_*`；历史别名 `TENANT_MGMT_SQLITE`）。

**Redis / Cache**：[`.env.example`](.env.example) 已预留 `REDIS_*` 与 `CACHE_PREFIX`，
`AppSettings` 可 `load` 出结构体；本示例请求路径**尚未**打开 Redis 客户端或挂
`CACHE_PREFIX`——需要缓存时按 APP_CONFIG §3 接线，否则可忽略这些键。

**HTTP 热更**：启动后 watch `config.runtime.json`（或 `CONFIG_RUNTIME=…`），与
`shopdemo` 同形；样例见 [`../_shared/config.runtime.example.json`](../_shared/config.runtime.example.json)。

## File Count

```
30 files total (excluding .DS_Store):
  6 files/tenant module       (model, persistence, service, api, module, root)
  6 files/user module
  6 files/subscription module
  2 db wiring                 (src/db/backend.zig, src/db/schema.zig)
  1 business enums            (src/business/enums.zig)
  1 middleware                (src/middleware/root.zig)
  1 main.zig
  1 tests.zig                 (module graph + routed catalog)
  1 build.zig + 1 build.zig.zon
  1 init.sql
  1 README.md
  1 .env.example
  1 .zmodu/audit-baseline.json
```
