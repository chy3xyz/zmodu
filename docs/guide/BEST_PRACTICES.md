# Engineering Best Practices

Version: zmodu **v0.47.0** · Zig 0.17.1

This guide consolidates the architectural, security, concurrency, resilience, and testing practices for building production services with zmodu.

## 1. Progressive Architecture Evolution

zmodu scales along two independent axes: the **Application Plane** (modules, HTTP fibers, database pools, distributed messaging) and the **Execution Plane** (stateful workers, bounded mailboxes, lock-free queues).

### 1.1 Application Plane Scaling Stages

| Stage | Scale | Architecture & Key Practices |
|-------|-------|------------------------------|
| **A1: Single Node** | 0–1k DAU | Single binary modulith, SQLite or single PostgreSQL/MySQL, compile-time module graph (`ApplicationBuilder.build`), in-process `ThreadSafeEventBus`. |
| **A2: Vertical Scale** | 1k–10k DAU | Configure `ConnPool` (`max_open`, `max_idle`), LRU `CacheManager`, request-scoped arena allocation, and `http.productionProfile`. |
| **A3: Horizontal Scale** | 10k–100k DAU | Stateless replicas behind a load balancer, externalized Redis cache and `redis_rate_limit`, transactional outbox (`zmodu.outbox.*`), and `DistributedLock` for cron/migrations. |
| **A4: Service Governance** | 100k–1M DAU | Per-dependency `CircuitBreaker`, `AdaptiveShedder`, `Bulkhead`, OpenTelemetry tracing (`OtlpExporter`), and bounded Prometheus label cardinality. |
| **A5: Distributed / Multi-Cluster** | 1M+ DAU | Tenant-aware `ShardRouter` (explicit `assignTenant` bindings), Kafka/RobustMQ event streaming, and optional service extraction for modules with divergent resource profiles. |

### 1.2 When to Enable the Execution Plane (`app.runtime()`)

Do not use `app.runtime()` for standard CRUD HTTP endpoints; the fiber server and database pool already handle request-response workloads without extra threads.

Enable `app.runtime()` when:
1. A component owns in-memory mutable state mutated sequentially by high-frequency events (order books, matching engines, session state machines).
2. You need bounded mailbox backpressure (`error.Full`) below the HTTP layer.
3. You need lock-free `HotBus` fan-out, millisecond/microsecond timers (`TimerWheel` / `PrecisionTimer`), supervision trees, or deterministic `ZDL1` delivery replay.

Execution location selection:

| Workload | Configuration |
|----------|---------------|
| Latency-critical stateful loop | `.mode = .dedicated` (1 worker = 1 OS thread) |
| Many low-duty-cycle message actors | `.mode = .pooled` + `withMaxPooledWorkers(N)` |
| Synchronous external I/O or slow syscalls | `.execution_class = .blocking` + `withBlockingThreads(N)` |
| Standard HTTP CRUD | Default HTTP fiber server (do not spawn a worker) |

## 2. Module & Data Layer Conventions

### 2.1 Five-File Module Discipline

Every domain module under `src/modules/<name>/` separates concerns across five files:
- `model.zig`: Struct definitions, `pub const sql_table_name`, and `pub const sql_tenant_column: ?[]const u8 = "tenant_id"`.
- `persistence.zig`: Parameterized SQL (`?` placeholders only) and `pub const Tx` for multi-table transactions.
- `service.zig`: Business validation, transaction boundaries (`beginTx` / `commit` / `rollback`), outbox writes, and event emission.
- `api.zig`: Declarative `pub const routes` (or `http.CrudApi`) and thin HTTP handlers.
- `module.zig`: `pub const info` and `init` / `initWith` / `deinit`.

### 2.2 Selecting `data.sqlx` vs `zent`

| Criteria | `data.sqlx` / `data.Repository` (Built-in) | `zent` ORM (External Package) |
|----------|--------------------------------------------|-------------------------------|
| Schema definition | SQL DDL + Zig structs (`zmodu scaffold`) | Schema-as-code in Zig (`zent` codegen) |
| Query style | Parameterized SQL + `Repository(T)` + `Tx` | Fluent type-safe query builder + `joinEdge` / `Modify`+`Scan` (v0.97.5+) |
| Transactions | `client.beginTx()` (`sqlx.Transaction`) | `zent` client transactions (do not mix with `sqlx` transactions) |
| Driver linking | `-Ddb=sqlite\|postgres\|mysql\|all` | Set `.db = "none"` on `zmodu` dependency if all DB access goes through `zent` |
| HTTP CRUD / privacy / masked JSON | `http.CrudApi` + sqlx | Prefer opt-in [`adapters/zent`](../../adapters/zent/) (`zmodu_zent`) — see [`ZENT.md`](../reference/ZENT.md) § Adapter |
| Report DTOs | Hand-written SQL + `queryRows` | `GroupBy`+`Aggregate`+`ScanStrict` or `Modify`+`Scan`; respond with `zmodu_zent.respondScan` |
| Error → HTTP | Built-in `respondErr` + app `setErrorMap` | Also call `zmodu_zent.installZentErrorMap()` (privacy / constraints / pool / Modify) |
| SQLite TEXT numerics | Driver-specific | zent ≥0.97.5: `strict_numeric_text` **on** by default; open via `zmodu_zent.sqlite.open` |

**sqlx CRUD default path:** `zmodu scaffold --sql ...` emits `model.sql_tenant_column` + `data.orm.Orm(data.SqlxBackend)` + `data.Repository(T)`; multi-tenant code uses `*ForTenant` / explicit `*Unscoped` (unscoped methods are compile errors on tenant models) and passes `ctx.sqlContext()` through the ORM for request deadlines. Dynamic conditions use `data.scopedQuery(T, exec, tenant_id)` (comptime column checks, mandatory tenant filter, bound values) inside `backend.withTx(ctx.sqlContext(), R, fn)`; unavoidable raw SQL uses `*data.Client` with `?` bound parameters, `queryRowPartialOptional` instead of `catch |err| switch`, and `defer` on `QueryResult` / `Transaction`. `zmodu audit` b3 messages now point to the two-stack decision card in `.agents/skills/zmodu/SKILL.md` (sqlx vs zent), b27 flags a manual sqlx `beginTx()` without a nearby `errdefer rollback` (prefer `backend.withTx`; covers `service_*.zig` / `persistence_*.zig` shards), b28 does the same for zent `beginTx` / `beginTxCtx` (hint: `defer tx.deinit()` + `errdefer tx.rollback()`), and b29 flags `dupe(u8, ...) catch ""` / `catch .{}` OOM swallowing (blocking). `b30` (`.paged` without `ORDER BY`) and `b31` (guarded `.Save()` discard) are **advisory warnings** (`severity: "warning"` in JSON, `// audit: ignore bNN` supported): they never fail `zmodu ci` and never enter the baseline. b3 also exempts fixed format literals in known PG functions (`to_char`/`to_date`/`to_timestamp`/`string_agg` 2nd arg, `date_trunc`/`to_regclass` 1st arg, `extract(... from ...)`, tunable via `rules.b3.allow_format_literals`), and b27/b28 recognize multi-line `errdefer { ... rollback ... }` blocks at the same block depth before `commit`. See [`API.md`](../reference/API.md) §17 and [`MODULE_LAYERS.md`](./MODULE_LAYERS.md) §3.

**zent handler checklist (adapter):** `installStdLog` + `installZentErrorMap` at startup → `withPrivacyFromCtx` per request → typed `Query` / `ScanStrict` → `respondScan` or `respondMasked`. Never mix `Scan` ownership with `ScanIn` arenas. Full recipes: [`ZENT.md`](../reference/ZENT.md) §4.7 / §6 / § Adapter.

**zent ≥1.3.0 AI SQL contract & request path:** entity DTOs must own their strings — `Extract.toDto` borrows and for zent prefer `zent.dto.dupeRow` + `freeRowStrings` (never free rows before serializing); `paged()` never adds `ORDER BY` (always pass `order_by` ending in a unique tiebreaker like `id`); single-row writes expecting one row use `SaveOne()` / `ExecOne()` (`!void`). Query schema small-first: `zig build export-schema -- --search <kw>` then `--table <name>` (check `column_name` and `zig_type`), prefer `zent.codegen.QueryOptions` + `QueryBuilder.apply(opts)` and copy golden patterns from `SQL_COOKBOOK.md（zent 上游）` / `examples/sql_patterns/main.zig`; `pool.leaseCtx` + `withStats(&stats)` + `paged()`, `setFields()` writes `null` as SQL NULL. Unavoidable raw SQL: one `?` template — prefer `zent.scope.renderScoped(scope, alloc, template, head_args, has_where)` (automatically rebases PG `$n` past `head_args`, avoiding `$1` collision / cross-tenant parameter misbinding) or `renderArgs` for plain Zig/`?T` values; manual `render` + `withClause` must set `.arg_index = head_args.len + 1` (or `// zent-scope: pass-through <reason>`). `.Sensitive()` does not mask JSON — use `client.<entity>.toMaskedJson` or a `zent.dto` DTO for API responses. Decimal uses `zent.decimal` integer math (never `f64`). Verify offline with `check_sql --preview` and `$ZENT_HOME/scripts/check-ai-sql.sh` (`limit-without-order` on by default). Ownership is four-way (`deinitRows`/`deinitRow`, `AllOwned.deinit`, `PagedResult.deinit`, `*In(arena)` only `arena.deinit`). Pool health checks use `ZENT_POOL_HEALTH_CHECK_INTERVAL_MS` (`production` → 5000 ms); PostgreSQL `ZENT_POOL_PRESERVE_PREPARED_ON_RESET=true` is opt-in only for stable `search_path`/role with no TEMP/DDL. See [`ZENT.md`](../reference/ZENT.md) §6.2 / §6.3 / §6.5.

### 2.3 Propagating Request Deadlines to SQL

`Server.Config.request_timeout_ms` bounds handler execution time, but a slow query will continue running unless the SQL layer receives the deadline. Pass `ctx.sqlContext()` to ORM or SQLx calls:

```zig
const scoped_orm = orm.withContext(ctx.sqlContext());
```

### 2.4 Compile-Time Multi-Tenant Isolation

Declare `pub const sql_tenant_column: ?[]const u8 = "tenant_id"` on tenant-scoped models. Calling unscoped repository methods on a tenant model fails at compile time; use `*ForTenant` methods for normal queries and `*Unscoped` (`findByIdUnscoped`, etc.) only when cross-tenant access is intentional.

Never read `tenant_id` or `user_id` from query, form, body, or path as the caller's identity. Derive them from verified JWT `aud` / subject attributes (`.tenant_source = .attr`). `zmodu audit` rule `b22` and `zmodu harden` (`tenant-from-query`, `tenant-from-body`, `tenant-from-path`) both fail those reads. A path id is allowed only when the same file also compares it with `tenantId()` / `requireUserId()` or the matching helpers. A tenant id taken from a request header is not a harden blocking finding.

## 3. HTTP Routing, Authentication & Security

### 3.1 Path A Authentication Stack (Default for All New Apps)

1. **Issue tokens with tenant and portal roles**: Use `AppSecurity.generateTokenWithTenant(sub, roles, aud)` where `sub` is the user ID, `aud` is the tenant ID, and `roles` identifies the portal (e.g., `"shop"`, `"admin"`).
2. **Mount catalog JWT + RBAC middleware**:
   - `http.jwtAuthFromCatalogWithPermissions(&sec, &slot, loader, .{})` verifies the token, loads fine-grained permissions via `CatalogPermissionLoader`, and writes `user_id`, `tenant_id`, and `permissions` into `ctx.attributes`.
   - `http.permissionGateWith(&slot, .{ .mode = .rbac })` checks `RouteMeta.roles` and `RouteMeta.permission` (supports `|` OR expressions such as `"portal:user|portal:shop"`).
3. **Orthogonal context slots**:
   - `ctx.user_data` holds `*State` for `ComptimeRouter` handlers (access via `ctx.state(T)`).
   - `ctx.attributes` holds `user_id`, `tenant_id`, `roles`, and `permissions` (access via `ctx.userId()`, `ctx.requireUserId()`, `ctx.tenantId()`, `ctx.permissionMatches(...)`).
   - Never `@ptrCast(ctx.user_data)` to `AuthInfo` and never re-parse Bearer tokens inside handlers.
4. **Optional authentication**: Use `.meta = .{ .auth = .optional }` for public endpoints that personalize responses when a valid token is present.
5. **JWT key rotation**: Attach a `JwksKeyRing` via `app_sec.module.setKeyring(&ring)` so tokens carry a `kid` header and old keys verify during rotation windows.

### 3.2 File Uploads & Multipart Limits

Always pair `Server.Config.max_body_size` with `Multipart.Config.forBodyLimit(n)` and validate uploaded content with `http.UploadGuard`:

```zig
const form = try http.extractMultipart(ctx, http.Multipart.Config.forBodyLimit(max_bytes));
defer form.deinit();
try http.UploadGuard.checkForm(&form, .{
    .max_files = 5,
    .max_file_bytes = 2 * 1024 * 1024,
});
```

`UploadGuard` verifies magic bytes against the declared `Content-Type`, rejects path traversal in filenames, and blocks active script containers such as `image/svg+xml` by default.

### 3.3 Cryptographic Randomness (CSPRNG)

Always use `std.Io.randomSecure(io, buf)` for salts, tokens, nonces, and challenges. It fails closed with `error.EntropyUnavailable` if the OS CSPRNG fails. Never use `std.Io.random` (which falls back to PID + clock) or seed `std.Random.DefaultPrng` (`Xoshiro256`) for security-sensitive values.

## 4. Resilience, Backpressure & Production Readiness

### 4.1 One-Line Production Profile

Mount `http.productionProfile` **before** registering any routes (`addRoute` / `mountAll`):

```zig
pub const panic = zmodu.panicHook;

var profile = http.ProductionProfileState.init(allocator);
defer profile.deinit(allocator);
try http.productionProfile(&server, .{
    .max_connections = 4096,
    .over_limit_response = .close,
    .header_timeout_ms = 10_000,
    .body_timeout_ms = 30_000,
    .request_timeout_ms = 30_000,
}, &profile);
```

### 4.2 Unified Error Envelopes (RFC 7807)

Call `http.useRfc7807Errors()` at startup (or pass `.reject = http.problemReject` to individual gates) so middleware rejections, 404s, and `http.respondErr` all emit RFC 7807 `application/problem+json` responses. Validation failures return HTTP `422` with a non-zero error code.

### 4.3 Application configuration keys

Use the standard env key table in [`APP_CONFIG.md`](APP_CONFIG.md) (`DB_*`, `REDIS_*`, `CACHE_PREFIX`, `JWT_SECRET`, `HTTP_PORT`) for both **sqlx** and **zent**. Prefer **`zmodu.AppSettings.load`** (or scaffold `src/env_settings.zig` re-export) over inventing per-app names; keep legacy `*_SQLITE` only as fallbacks. Optional TOML overlay: `examples/_shared/config.example.toml` via `ConfigManager` + `TomlLoader`.

### 4.4 Startup Preflight (`zmodu.Preflight`)

Run `zmodu.Preflight.run(...)` before `server.start()` to verify required environment variables, reject placeholder JWT secrets, ping the database, check pending migrations, validate system clock sanity, and (on Darwin) warn when `max_connections` can hit the Threaded-Io task-thread ceiling (`threadedIoBudgetCheck` / `zmodu.OsLimits`).

### 4.5 Multi-Replica Background Tasks & Distributed Transactions

- **Cron and Migrations**: Attach `zmodu.DistributedLock` via `cron.setLock(&lock)` and `migration_runner.setLock(&lock)` so only one replica executes scheduled jobs or DDL migrations at a time.
- **2PC Recovery**: Attach `zmodu.TransactionJournal.initWithBackend(allocator, backend)` to `TwoPhaseCommit` and call `recover()` on startup to surface in-doubt (`prepared`) transactions for operator resolution.
- **Saga Step Timeouts**: Always set a non-zero `SagaStep.timeout_seconds`.

## 5. Memory Management & Error Handling (Zig 0.17)

1. **No inline allocations in arguments**: Never pass `try allocator.dupe(...)` or `try allocator.print(...)` directly as a function argument (e.g., `try map.put(allocator, try allocator.dupe(u8, k), try allocator.dupe(u8, v))`). If the second allocation or `put` fails, the first allocation leaks. Bind each allocation to a local variable with `errdefer allocator.free(...)`. Both `zig build check` (`INLINE_ALLOC_ENFORCED`) and `zmodu audit` rule `b25` enforce this rule.
2. **No silent error swallowing**: Do not write bare `catch {}` on I/O, database, or hot-path calls. In cleanup blocks (`errdefer` or rollback), capture the error (`catch |err| std.log.debug(...)`) so both `zig build check` and `zmodu audit` rule `b10` pass.
3. **No `@panic` or `catch unreachable` in request paths**: Enforced by `zmodu audit` rules `b19`–`b21`.
4. **Freeze shared maps before serving**: Use `zmodu.FrozenMap` / `FrozenStringMap` for shared registries initialized at boot and read concurrently by workers or request fibers.
5. **Lock discipline**: Never perform network I/O, disk I/O, or unbounded allocations while holding a mutex.
6. **High-QPS process root**: use `std.heap.smp_allocator` (not `init.gpa`) when many `std.Io` connection fibers allocate concurrently — GPA lock convoy shows up under `wrk` before route logic does. Flagship / HTTP examples and `zmodu scaffold` already do. Keep the default `Server.Config.socket_buffer_bytes = 2048` unless large responses need OS-sized send buffers (`0`). Set `idle_timeout_ms` (or `ProductionConfig.idle_timeout_ms` via `productionProfile`) above `header_timeout_ms` for long keep-alive clients (`0` inherits the header budget). Wire Slow-POST / write / WS budgets through `ProductionConfig.body_timeout_ms` / `response_write_timeout_ms` / `socket_buffer_bytes` / `ws_write_timeout_ms` (`null` keeps Server defaults). Apps with WebSocket traffic should also set `ws_buffer_pool_max` so `productionProfile` owns a shared 4 KiB read-buffer pool (`Server.setWsBufferPool`); omit it for pure HTTP.
7. **HTTP throughput expectations**: the big loopback win is writev + `smp_allocator` + `socket_buffer_bytes=2048` (v0.43.7). Connection-buffer zero-copy parse (v0.43.8+) mainly helps multi-header / pipelined loads; warm tiny `/ping` is often already ceiling-bound — use `textBorrowed`/`jsonBorrowed` for static bodies to skip the ArrayList copy. Compare with `bash scripts/bench-http-ab.sh` (default `BASE_REF=v0.43.8`; reports `/ping` `/json` `/headers` plus optional `/echo` + pipelined `/ping`).
8. **Borrowed request headers**: after H1 zero-copy parse, mutate with `ctx.putRequestHeader` (or `ensureHeadersOwned` first). Bare `headers.put` of owned slices while `headers_borrowed` mixes lifetimes.
9. **WS / connection capacity planning**: set an explicit `max_connections` below `ulimit -n` with headroom for outbound DB/cluster dials; set `ws_buffer_pool_max` **≥ concurrent WS** (pool exhaustion ends the read loop); keep `ws_write_timeout_ms` finite so slow clients fail closed instead of pinning writer fibers. Formula + OrbStack 10k evidence: [`ROUTE_TABLE.md` §5.1](../reference/ROUTE_TABLE.md) + `bash scripts/ws-capacity-orbstack.sh`. Label OrbStack numbers as VM evidence, not bare-metal. **macOS native** tops near ~4095 concurrent under `std.Io.Threaded` (`kern.num_taskthreads`); scrape `http_connections_rejected_total` — multi-k production stays on Linux.

## 6. Testing & Verification

### Running Focused Tests

Do not use `zig build test -- --test-filter X` (Zig 0.17's build runner ignores arguments after `--`). Use `scripts/test-fast.sh`:

```bash
# Run only tests matching a substring (fails with exit code 2 if 0 tests match)
bash scripts/test-fast.sh --db all --filter "RaftElection"

# Force execution even when Zig's test cache is warm
bash scripts/test-fast.sh --force-run
```

### Application gates

| Command | What it checks | Fail |
|---------|----------------|------|
| `zmodu doctor` | Module graph, public-surface imports, `Module.domains` | exit 1 |
| `zmodu audit` | SQL, Bearer, layering, and the older `b` rules | new findings |
| `zmodu harden` | Auth install, tenant source, uploads, entropy, timeouts, `productionProfile` order, x402 fail-closed | blocking findings, exit 1 |
| `zmodu ci` | `build` → `fmt` → `verify` → `audit` → `deadcode` → `doctor` → `harden` | any blocking step |

`harden` advisory findings (`production-profile`, `preflight`, `allocator`, `panic-hook`, `conn-cap`) print and do not fail. A project with no HTTP server reports production-wiring rules as `n/a`. Comments do not count as installed auth, `productionProfile`, or `UploadGuard`.

### Pre-Release Checklist

- [ ] `ZIG_GLOBAL_CACHE_DIR=.zig-global-cache zig build test` passes with `-Ddb=all`.
- [ ] `zig build fmt-check && zig build check && zig build check-api` pass.
- [ ] `bash scripts/check-deadcode.sh && bash scripts/check-doc-paths.sh && bash scripts/check-version.sh` pass.
- [ ] `zmodu doctor` passes on the target application repository.
- [ ] `zmodu ci` passes on the target application repository.
- [ ] `zmodu harden` reports no blocking findings. Missing `productionProfile`, `panicHook`, or `Preflight` is advisory today; the checklist still expects those three in `src/main.zig`.

---
Version: zmodu **v0.47.0**
