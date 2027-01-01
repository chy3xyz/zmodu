# zmodu with zent

zent ([chy3xyz/zent](https://github.com/chy3xyz/zent)) is an ent-style, schema-as-code ORM for Zig. This page covers how to use it in zmodu modules and where it stops.

- zent **v1.3.0** (pinned by both examples and `adapters/zent`), zmodu **v0.46.0+**, Zig **0.17.1**
- Reference implementation: [`examples/zent-modulith/`](../../examples/zent-modulith/); upstream examples: `zig build run-start` / `run-complex` / `run-pool`
- Related: [MODULE_LAYERS.md](../guide/MODULE_LAYERS.md) · [MODULITH.md](../guide/MODULITH.md) · [BEST_PRACTICES.md](../guide/BEST_PRACTICES.md) · [SQLX_DRIVERS.md](../guide/SQLX_DRIVERS.md)

## 1. Orthogonal stacks

The framework default is sqlx, not zent. Use zent per module; never mix drivers in one transaction.

- `data.SqlxBackend` is the default backend; `data.Repository(T)` is `orm.Orm(SqlxBackend).Repository` ([`src/data.zig`](../../src/data.zig)).
- `build.zig.zon` has `.dependencies = .{}`, so zent is not a framework dependency; applications pin it by git tag (§11). "Commerce and social projects default to zent" is a selection recommendation (§2, §4.8), not a framework default.

| Layer | zmodu | zent |
|-------|-------|------|
| HTTP, middleware, module lifecycle | `http.Server` / `Application` | no |
| Schema-as-code, relations, generated client | no (or hand-written sqlx structs) | `Schema` + `makeClient` |
| Parameterized SQL CRUD | `data.sqlx` / `Repository` | fluent query/create builders |
| Redis, metrics, JWT, outbox | yes | no |

Never put a `zent.sql_driver.Driver` inside `zmodu.data.Client`. Pools, dialects and migration tables stay separate. Best-practice HTTP/privacy/JSON/log/bulk glue lives in the opt-in package [`adapters/zent`](../../adapters/zent/) (`@import("zmodu_zent")`) — see **§ Adapter** below. `examples/_shared/zent_helpers.zig` still forwards `zent.helpers` for older paths; new apps should prefer `zmodu_zent`.

## 2. When to use zent, when to use sqlx

| Requirement | Choice |
|-------------|--------|
| Commerce (catalog, orders, stock, multi-shop) | **zent**: dense graph, exact money (`field.Decimal`), idempotent upsert, row isolation |
| Social (follows, feed, likes, DMs) | **zent**: edges as first-class, eager load/filter/sort, privacy visibility |
| Plain CRUD, existing SQL, reports, complex hand-written queries | **sqlx** (`zmodu.data`) |
| Both stacks in one process | **per module** (§3) |

Orchestration and messaging belong to zmodu; the domain graph and row policies to zent; simple tables and existing SQL to sqlx.

Multi-tenancy: `TenantContext` (JWT or middleware → runtime id) is engine-neutral and used by both. Row isolation follows one engine's idiom, never both: sqlx modules use `TenantInterceptor` / `DataPermission` (`zmodu.tenant`, `zmodu.datapermission`); zent modules use a privacy filter or an explicit `tenant_id` predicate (§8, §9). Doing both gives two sources of truth.

## 3. Choosing per module

Different modules may pick different stacks. That is the recommended arrangement, not a workaround.

| Allowed | Not allowed |
|---------|-------------|
| Module A uses a zent `Client`, module B uses `data.sqlx` | Two drivers in one `Transaction` |
| Separate migrate runs and pools | A zent driver inside a sqlx client |
| Services exchange DTOs or interfaces | Expecting one DB transaction to span stacks |

Same-database strong consistency means the same stack, or writes funneled through one persistence layer. Cross-domain side effects use the event bus or outbox. The only shared inputs are `allocator`, `io` and the HTTP context. Keep drivers inside `persistence.zig`; `api` and `service` must not leak `zent.*` or `sqlx.*` types.

## 4. Capability value and scenarios

### 4.1 Edges

O2M/M2O/M2M navigation replaces hand-written joins and junction tables. Use it for order → line → product → tag, org trees, follow graphs and RBAC; skip it for single-table CRUD and warehouse queries.

### 4.2 Codegen client

Typed `client.product.Query()` / `Create()` and predicates, with migrations that track the graph. Use it with many entities and several schema editors; skip it with a large hand-written SQL surface or DBA-owned migrations.

### 4.3 Privacy and tenant source

Reads and writes carry allow/deny/filter policies; a configured policy without `withContext` returns `PrivacyDenied`. `CrudApiOpts.tenant_source`:

| Value | Meaning | When |
|-------|---------|------|
| `.attr` (recommended) | Tenant from request context, injected by JWT middleware from the `aud` claim. Missing, non-numeric, or `<= 0` is `Unauthorized`. | production only |
| `.query` | Tenant from a URL query parameter | public demos only |

`.query` lets the client declare its own tenant: changing `?tenant_id=` reads another tenant. `zmodu audit` rule b22 rejects it. Reference: `examples/zent-modulith/src/main.zig` (`.attr` + `jwtAuthFromCatalog`; the dev token route exists only with `ZENT_DEV_TOKEN=1`).

### 4.4 Hooks

Before/after validation, audit, soft delete and defaults; `before` can cancel a write. Use it for soft delete, audit rows, `updated_at` and one-step state checks; keep cross-service orchestration, sagas and heavy rules in services.

### 4.5 Scenario map

Simple CRUD, existing SQL and reports go to sqlx; dense graphs with tenant row isolation and write-side cross-cutting rules go to zent; order/payment/outbox, BFF and rate limiting stay ORM-neutral in zmodu. `tenant-shop` (orchestration and messaging) fits sqlx; "product–category–tag, staff edit only their shop, soft delete and audit" is a zent module.

### 4.6 Feature reference (v0.20–v0.74)

| Scenario | Usage | Notes |
|----------|-------|-------|
| Eager loads and joins | `q.WithEdge("posts.comments")`, `q.WithEdgeOptions("payment", .{ .join = .inner })`, `edge.To(...).OrderBy("created_at").Desc().Limit(10)` | One neighbor query per level; a third level is a compile error. Inner joins keep `Limit` after edge filtering. Per-parent `LIMIT` uses `ROW_NUMBER() OVER (PARTITION BY fk …)`; M2M/M2O limits return `UnsupportedEdgeLimit`. |
| Edge filtering | `edge.To(...).WhereRaw("\"hidden\" = ?", &.{.{ .bool = false }})` | Filters before ordering and limiting. |
| Follows, friends, likes | `edge.To/From` + `graph.neighbors` | M2M neighbor queries with has/with predicates. |
| Keyset cursor | `q.CursorKeyset("created_at", .{.int = ts}, id, desc)` + `Limit(n)` | Ties within a second do not drop rows across pages. |
| Timestamps / audit / validation | `TimeMixin`, `AuditMixin`, `NotEmpty/Length/Email/Phone/Custom` | Epoch defaults and automatic `updated_at`; `created_by`/`updated_by` come from `PrivacyContext.user_id`; Create/Update validate automatically. |
| Nested transactions | `beginTx` inside `beginTx` | Degrades to `SAVEPOINT`; an inner rollback reverts inner writes only. |
| Post-commit callbacks | `tx.afterCommit(...)` + `enqueueEvent` / `takePendingEvents` | Delivered after commit; rollback fires nothing. |
| Distributed IDs | `core.id.uuidv4()` / `uuidv7(now_ms)` + `field.UUID("id")` | Shard-safe, time-ordered for cursors. |
| Masking and projection | `zent.codegen.toMaskedJson(...)`, `q.Select(&.{"id","name"})` | `Sensitive()` renders `"***"`; projection skips large text/blob columns. |
| Restore and bulk delete | `DeleteBuilder.Restore(id)` / `BulkDelete` + `IN` | Restore clears `deleted_at`; bulk soft delete is one UPDATE. |
| Transaction from a pool | `zent.codegen.beginTxFromDriver(infos, pool.asDriver(), alloc)` | Typed `TxClient` without a root client; re-entry degrades to savepoint (§6.4). |
| Per-request query stats (v1.1.0) | `q.withStats(&stats)` on `Query` / `Create` / `BulkInsert` / `Update` / `Delete` / `BulkUpdate` / `BulkDelete` | `zent.sql_driver.QueryStats` counts `queries` / `execs`, `query_us` / `wait_us`, and `tx_begin` / `tx_commit` / `tx_rollback` for pooled drivers (`Lease` and pooled transactions included). Attach before execution; read after the request (§6.3). |
| Windowed paging (v1.1.0) | `q.paged(page, page_size)` | Eligible single-table queries fold `COUNT(*) OVER()` into one statement; other shapes (and empty pages past the first) fall back to `Count()` + `All()`. Offsets saturate instead of overflowing. `Modify` still returns `PagedIncompatibleWithModify`. |
| Runtime query options (v1.2.0) | `q.apply(.{ .where = …, .order_by = …, .limit = …, .stats = &stats })` | From request params or a named filter struct; `null` optional fields are skipped, unknown field names are a compile error. Prefer `crud_helpers` for plain single-table CRUD and direct fluent methods for comptime-shaped queries. Discard the builder via `defer q.deinit()` on error (§6.5). |
| Multi-field writes (v1.2.0) | `Create/Update/BulkInsert/BulkUpdate.setFields(.{ … })` | Routes every field through `setFieldValue` (compile-time name/type checks, JSON/Vector encoding, immutable-field rejection). `null` writes SQL NULL (not "skip"); strings are borrowed until `Save()`; bulk rows must set the same fields in the same order. |
| Aggregate DTO columns | `sql.SelectExpr("COUNT(*)", "like_count")` + `Selector.addColumn` + `Row.columnIndex("like_count")` | Counts return with the main query; pair with `sql.OrderExprSql`. Prefer **v0.97.5** `GroupBy`+`Aggregate`+`ScanStrict` for multi-agg DTOs. |
| Report Modify / Scan (v0.97.5) | `Query.Modify` + `Scan`/`ScanStrict`/`ScanInt`; `Update.Modify` + `as`/`join`; `zent.scope.appendForClient` | Ent-style reports without JoinRow; joined tables opt-in scoped. Free with `respondScan` / `deinitScanRows` (not on `ScanIn`). |
| Request-scoped entities | `codegen.ManagedEntity` / `managedEntity` + `dupeEntityTo(arena, …)` | Allocator-bound entities; deep copies (typed JSON, two edge levels) live in the request arena. |
| NULL-safe reads | `Row.tryGetInt/tryGetText/…` | Returns `error.NullColumn` instead of a silent zero. |
| Owned strings and LIKE escaping | `crud_helpers.freeOwnedStrings`, `ContainsEscaped` | Frees owned strings in batches; MySQL ESCAPE is `!` because `\` is MySQL's string escape and corrupts patterns. |

### 4.7 Reports and the join boundary

zent is ent-style: relations use edge preloading, not ad-hoc cross-table joins. Prefer `client.product.Query()` plus `WithEdge`, or single-table aggregates (`CountBy`, `Sum`, `GroupBy`). Same-table or admissible-edge report DTOs (v0.97.5+): `GroupBy`+`Aggregate`+`Scan`, or `Query().Modify(…).Scan(Row)` / `joinEdge`+`GroupBy`+`Aggregate`+`Scan`. For still-arbitrary SQL use zent driver raw (`client.driver.query(...)`) or a separate zmodu `data.sqlx` connection, never sharing a transaction across stacks. Give reports their own `report/` module with its own `sqlx.Client`.

**Report recipe (v0.97.5+, handler-side via adapter):**

```zig
const Report = struct { tenant_id: i64, n: i64 = 0 };
var products = try zmodu_zent.withPrivacyFromCtx(client.product, ctx, .{});
var q = products.Query();
defer q.deinit();
_ = try q.GroupBy(&.{"tenant_id"});
_ = try q.Aggregate(&.{zent.codegen.AggExpr.count("n")});
var rows = try q.ScanStrict(Report); // prefer Strict for report DTOs
try zmodu_zent.respondScan(ctx, 200, Report, &rows);
// Scan / ScanStrict → respondScan (or deinitScanRows). ScanIn → arena.deinit only.
```

`Modify` joins are **not** auto-scoped (ent parity). Prefer `joinEdge` when the edge is admissible; otherwise opt in with `zent.scope.appendForClient(infos, "order", &client.order, selector, .{ .alias = "o" })` inside the Modify callback (mirror `appendUpdateForClient` for `Update.Modify`). Do not call `paged` after registering a Modify (`error.PagedIncompatibleWithModify`).

Raw SQL does not carry soft-delete, privacy or interceptor predicates, so `client.driver.query()` silently skips tenant filtering. Splice the same contract in with `zent.scope`:

```zig
const scope = zent.scope.forClient(persist.infos, "product", &client.product, .{});
const frag = try scope.withClause(allocator);   // soft delete -> privacy -> interceptors
defer allocator.free(frag);
const sql = try std.fmt.allocPrint(allocator, "SELECT id, name FROM product WHERE 1=1 {s} ORDER BY id", .{frag});
```

A policy table without `privacy_ctx` returns `error.PrivacyDenied` from `withClause` instead of unfiltered SQL. `:alias` qualifies every injected predicate; `table` is comptime, so a wrong table name is a compile error.

### 4.8 Commerce and social matrix (v0.30–v0.74)

| Scenario | Usage | Notes |
|----------|-------|-------|
| Exact money | `field.Decimal("price")` | PG `NUMERIC`, MySQL `DECIMAL(38,10)`, SQLite `TEXT`; scanned as `[]const u8`, never truncated to f64. Float migration follows zent's `UPGRADING.md`. |
| Atomic stock decrement | `u.setExprArgs("stock", "stock - ?", &.{.{.int = n}})` + `Where(idEQ, stockGTE)` | `rows_affected == 0` means insufficient stock; prefer it over version-based read-modify-write at high concurrency. |
| Idempotent upsert and batch write | `SaveOrUpdateOn(&.{"order_no"})`, `SaveOrUpdateOnWith`, `SaveIgnore()`, `BulkInsertBuilder.SaveOrUpdate`, `data.bulk.insertMany` (sqlx) | `ON CONFLICT (cols) DO UPDATE` / ODKU with an explicit target; `SaveIgnore` uses `INSERT IGNORE` / `ON CONFLICT DO NOTHING`; batch writes turn N round trips into one. |
| Optimistic locking | `field.Version()` | Update/delete add `WHERE version = ?` and `version = version + 1`; conflicts return `OptimisticLockConflict`. |

## 5. Layer mapping

| zmodu file | zent usage | Responsibility |
|------------|------------|----------------|
| `model.zig` | `Schema` + `field.*` + `edge.*` + optional policies/hooks | Shape and relations; no HTTP, no SQL strings |
| `persistence.zig` | Holds `Client(infos)`; `Create`/`Query`/`beginTx` | No business `if`; returns DTOs |
| `service.zig` | Validation, commands, orchestration; may `beginTx` | No `Context`, no SQL |
| `api.zig` | Calls services only; `ctx.json` | No `zent.sql_*` imports |
| `module.zig` | zmodu `info` / `init` / `deinit` | Independent of the data stack |

For one transaction across entities use `zent.codegen.client.beginTx`, not two driver transactions. Duplicate into plain DTOs in persistence (`zent-modulith` does this) so `Managed` and `deinitEntity` never reach HTTP.

### 5.1 Write-mode differences

| | zmodu (sqlx `Repository`) | zent (create/update builders) |
|---|---|---|
| Write mode | Whole entity: `insert(entity)` writes every column | Builder: `Create.setFieldValue` / `Update.set` write only set fields |
| nullable + null | Writes `NULL`, overriding the DB default | Not written, so the default applies |
| Partial INSERT | `insertOmitNulls(allocator, entity)` | Native |
| Partial UPDATE | `updatePartial(allocator, entity)` | Native |

zent's `CreateBuilder.saveInternal` iterates only explicitly set values, so the default-override problem does not exist there. On the zmodu side `insert`/`update` keep whole-field semantics (`null` explicitly clears); opt in for defaults or partial updates:

```zig
_ = try repo.insertOmitNulls(allocator, entity); // nullable-null columns take the DB default
try repo.updatePartial(allocator, entity);       // only non-null fields change
```

## 6. Startup pipeline

Env / pool knobs shared with sqlx apps: [`docs/guide/APP_CONFIG.md`](../guide/APP_CONFIG.md) §1.1–1.2 (`DB_*`, `ZENT_POOL_*`, `loadZentPool`, `loadReplicaDsn`). Prefer `ZENT_POOL_PRESET=production` then zent ≥0.99.1 `Options.productionRecommended().with(.{…})` for field overlays (pool size / `connect` = restart-only).

Minimal path:

```zig
const graph = comptime zent.codegen.graph.buildGraph(&.{ Tenant, Product });
// Prefer the adapter wrapper so `strict_numeric_text` (default on since zent
// v0.97.5) stays visible at the call site:
var drv = try zmodu_zent.sqlite.open(alloc, path);
defer drv.close();
try zent.sql_schema.migrateSchema(alloc, drv.asDriver(), graph.types);
var client = zent.codegen.client.makeClient(graph.types, alloc, drv.asDriver());
zmodu_zent.installStdLog(graph.types, &client);
zmodu_zent.installZentErrorMap(); // PrivacyDenied→403, UniqueViolation→409, …
```

Production: use `ConnPool` (prefer `Options.productionRecommended()` from zent ≥0.98; zent ≥1.1 sets `health_check_interval_ms = 5_000` so a request-scoped `Lease` skips redundant borrow pings) and pass `asDriver()` to `makeClient`; wire `zent.sql_pool_metrics.Bridge` (and `writePrometheusLabeled` from ≥0.99 when you label pool/role/replica/shard) when you scrape pool health. zent ≥1.1 also emits `zent_pool_ping_total`, `zent_pool_last_health_check_age_ms`, `zent_pool_borrow_hold_ms`, prepared-statement cache counters, and `zent_slow_query_*` (slow queries now cover `Lease` and pooled transactions; set `slow_query_threshold_ms` + `Metrics.onSlowQuery`). `ReadWritePool` / `PoolSet` circuits (≥0.99) keep replica/shard failure local — handle `ReplicaUnavailable` / `ShardUnavailable`. Migrations are conservative by default (`drop_columns` and `allow_data_loss` need explicit `MigrateOptions`; opt in `reject_cross_graph_edges = true` when a single-graph migration must fail closed). `:memory:` means one connection. Order: open/pool → `migrateSchema` → `makeClient` → `installStdLog` / `installZentErrorMap` → inject persistence → start modules → listen.

### 6.1 Testing

`TestEnv` creates one in-memory SQLite per test; `reset()` drops schema tables and re-migrates. Prefer `zmodu_zent.TestEnv` (re-export of `zent.helpers`); the old `examples/_shared/zent_helpers` forwarder remains for compatibility and still does not pull zent into zmodu core.

```zig
const zmodu_zent = @import("zmodu_zent");
const Env = zmodu_zent.TestEnv(infos);
var env = try Env.init(std.testing.allocator);
defer env.deinit();
try env.reset(); // next assertions start from a fresh schema
```

### 6.2 Production connection pool

```zig
// `openDb(a) !SQLiteDriver` wraps SQLiteDriver.open(a, "app.db").
var pool = try Pool.init(allocator, .{ .io = io, .min_connections = 2, .max_connections = 8, .connect = openDb });
defer pool.deinit();
try zent.sql_schema.migrateSchema(allocator, pool.asDriver(), infos);
var client = zent.codegen.client.makeClient(infos, allocator, pool.asDriver());
```

Do not leak individual pooled connections to modules. Ensure no borrow or query is in flight before closing the pool.

On zent ≥1.1, `health_check_interval_ms` (default `0`; `productionRecommended()` sets `5_000`) skips the borrow ping when the connection was checked within the window. zmodu apps configure it with `ZENT_POOL_HEALTH_CHECK_INTERVAL_MS` via `loadZentPool` / `zmodu_zent.optionsFromZentPool` (see [APP_CONFIG.md](../guide/APP_CONFIG.md) §1.2).

### 6.3 Observability

`sql_logger.Logger` callbacks take no context, so forward to `std.log` (or an application `StructuredLogger`). Prefer the adapter one-liner:

```zig
zmodu_zent.installStdLog(infos, &client);
// equivalent hand-roll:
// zent.codegen.client.SetLogger(infos, &client, zmodu_zent.stdLogLogger());
```

Log metadata only; never log passwords, tokens or sensitive values. Put the application trace id in `LogContext.trace_id`.

Per-request query accounting (zent ≥1.1): attach one `QueryStats` to every builder the request executes, then read it after the handler finishes:

```zig
var stats: zent.sql_driver.QueryStats = .{};
_ = try q.withStats(&stats).All();
// create/update/delete/bulk builders accept the same `.withStats(&stats)`.
std.log.info("queries={d} execs={d} query_us={d} wait_us={d} tx={d}/{d}/{d}", .{
    stats.queries, stats.execs, stats.query_us, stats.wait_us,
    stats.tx_begin, stats.tx_commit, stats.tx_rollback,
});
```

Counters only advance through pooled drivers (`ConnPool` / `Lease` / pooled transactions); direct single-connection drivers ignore `stats`. `QueryStats.reset()` reuses the struct on a worker thread.

### 6.4 Transactions

zent v0.31+ opens a typed transaction from a shared driver or pool: `zent.codegen.beginTxFromDriver(infos, pool.asDriver(), alloc)`; re-entry degrades to a savepoint. Use it for cron jobs and event consumers.

Use one `TxClient` for cross-entity writes. For a partial rollback, run savepoints on the underlying `Tx`, then commit or roll back exactly once and `deinit` once:

```zig
var tx = try zent.codegen.client.beginTx(infos, client);
defer tx.deinit();
_ = try tx.tx.exec("SAVEPOINT order_item", &.{});
// tx.client.order.Create() / tx.client.order_item.Create() ...
_ = try tx.tx.exec("RELEASE SAVEPOINT order_item", &.{});
try tx.commit();
```

On an unrecoverable error call `tx.rollback()` and never `commit()`. Savepoints do not replace the outer commit or rollback.

### 6.5 Request-level query shape (zent ≥1.2)

Prefer one request-scoped `Lease` plus `QueryStats` and `paged()` / `apply()` / `setFields()` over assembling ad-hoc option chains across helper functions:

```zig
const ListUsers = struct {
    where: ?zent.sql.Predicate = null,
    order_by: ?[]const zent.sql.Order = null,
    limit: ?usize = null,
    offset: ?usize = null,
    with_trashed: bool = false,
    stats: ?*zent.sql_driver.QueryStats = null,
};

var lease = try pool.leaseCtx(&ctx);
defer lease.release();
var stats: zent.sql_driver.QueryStats = .{};
var q = client.user.Query();
defer q.deinit();
try q.apply(ListUsers{
    .where = client.user.predicates.app_idEQ(.{ .int = tenant_id }),
    .order_by = &.{zent.sql.OrderDesc("create_time")},
    .stats = &stats,
});
var page = try q.paged(page_num, page_size);
defer page.deinit();
```

Rules that prevent subtle bugs:

- `apply()` skips `null` optional fields but unknown field names are a compile error. If a later option errors, previously applied options stay on the builder; `defer q.deinit()` and discard it rather than reusing it.
- `setFields()` routes each field through `setFieldValue` (compile-time name/type check, JSON/Vector encoding, immutable-field rejection). **`null` writes SQL NULL, it is not "skip"**: for partial updates, include only provided fields in a patch struct or call `setFieldValue` conditionally. String inputs are borrowed until `Save()`; bulk rows must set the same fields in the same order or `Save()` returns `error.InconsistentRowFields`.
- `paged()` folds `COUNT(*) OVER()` into the page statement for eligible single-table reads (fallback `Count()` + `All()`), and saturates overflowing offsets instead of panicking.
- Prepared statements across connection releases: PostgreSQL `resetSession` now folds `DEALLOCATE ALL` into one round trip; if pooled borrowers never change `search_path`/role and never use TEMP objects or DDL, `ZENT_POOL_PRESERVE_PREPARED_ON_RESET=true` (mapped to `Options.preserve_prepared_on_reset` by `optionsFromZentPool`) reuses cached statements across leases. Keep the default `false` otherwise to avoid stale relation OIDs; SQLite already preserves, MySQL cannot.

**zent ≥1.3.0 — AI SQL contract (upstream `AI_SQL_CONTRACT.md（zent 上游）` / `SQL_COOKBOOK.md（zent 上游）`):**

- Schema lookup small-first: `zig build export-schema -- --search <kw>` to find table names, then `zig build export-schema -- --table <name>` (repeatable `--table` prints compact field JSON; library APIs `toJsonDocFiltered` / `toCompactTablesJson`) instead of reading the whole `schema.json`. Trust physical `column_name` and `zig_type` (notably `field.Decimal` has `zig_type` as a decimal-text string slice, not `f64`).
- Declarative queries use `zent.codegen.QueryOptions` + `QueryBuilder.apply(opts)` (completion-checked fields; `UnknownField` closest-name hints); multi-field writes use `setFields` (`null` writes SQL NULL). Single-row writes expecting exactly one row use `try u.SaveOne()` / `try d.ExecOne()` (`!void`: `NotFound` / `NotSingular` / `RowsAffectedUnknown`). Copy golden patterns from `examples/sql_patterns/main.zig` / `SQL_COOKBOOK.md（zent 上游）` instead of inventing API spellings.
- Raw SQL: one `?` template. **Prefer `zent.scope.renderScoped(scope, alloc, template, head_args, has_where)`** when combining with a `forClient`/`forTable` scope: it runs the head `render` and automatically rebases the scope's PG `$n` numbers past `head_args`, eliminating the `$1` collision that can bind head parameters into the tenant predicate. For plain Zig / `?T` tuples or slices use `zent.sql_statement.renderArgs(dialect, alloc, template, args)` (`null` → SQL NULL, `r.deinit(alloc)` frees wrapper args). If combining `render` + `withClause` manually, `scope.forClient` **must** pass `.arg_index = head_args.len + 1`. Legit non-tenant raw calls use `// zent-scope: pass-through <reason>`.
- Entity → plain DTO: use `zent.dto.dupeRow` / `dupeRowOpts` + `zent.dto.freeRowStrings` (deep-copies strings and optionals, keeps `null`, `names` rename, `.null_policy = .zero|.strict`) or `pageResult` (`page.free()`) — never serialize borrowed `Extract.toDto` strings after `deinitEntity`, and never `dupe(...) catch ""`.
- Sensitive fields: `.Sensitive()` masks query logs / `formatEntity` only — `std.json` / `ctx.json` / `ctx.jsonStruct` still serialize raw values. Return sensitive entities via `try client.<entity>.toMaskedJson(allocator, &e)` (or flat `zent.toMaskedJson`) or a `zent.dto` DTO omitting sensitive fields.
- Decimal & concurrency: compute `field.Decimal` with `zent.decimal.parseCents` / `parseScaledInt` / `formatCents` (integer cents/fixed-point, never `f64 * 100`). For deadlocks/serialization failures wrap the whole reentrant body with `zent.sql_driver.retryTx` / `retryTxCtx` (never put external HTTP/payment side effects inside the retried body; place them after commit), check wider error sets with `zent.sql_driver.isRetryable(err)` (`anyerror`), and map HTTP status codes with `zent.sql_driver.classify(err)` (`classify` classes).
- Verify offline first: `check_sql --preview --sql "…" --param N`, then `$ZENT_HOME/scripts/check-ai-sql.sh` (`limit-without-order` runs by default; `--check-pagination` also checks unique tiebreakers; exemptions `// pagination: deterministic <reason>` or `--no-pagination`) / `ai-sql-review.sh`, and `zent.sql_testing.withSqliteMemory` for leak-checked SQL tests (published zent package omits `examples/` / `scripts/`, so those CLIs live in a zent checkout via `ZENT_HOME`).

## 7. Schema and edges

```zig
const field = zent.core.field;
const Schema = zent.core.schema.Schema;

pub const Product = Schema("Product", .{
    .fields = &.{ field.Int("tenant_id"), field.String("name"), field.Int("price_cents") },
});

// With edges: register both sides in the graph and use edge.To / From / M2M.
// pub const edges = &.{ edge.To("products", Product) };
```

- Table and entity names are stable. Renaming is a migration, never a silent change.
- Every tenant-scoped model declares `tenant_id` or carries a privacy filter; at least one.
- Indexes, enums, JSON and `TimeMixin` use the zent schema API, never ad-hoc DDL in services.

## 8. Persistence contract

```zig
const graph = zent.codegen.graph.buildGraph(&.{ model.Tenant, model.Product });
pub const infos = graph.types;
pub const Client = zent.codegen.client.Client(infos);

pub const CatalogStore = struct {
    allocator: std.mem.Allocator,
    client: Client,
    pub fn createProduct(self: *CatalogStore, tenant_id: i64, name: []const u8, price_cents: i64) !i64 {
        var b = try self.client.product.Create();
        defer b.deinit();
        _ = try b.setFieldValue("tenant_id", tenant_id);
        _ = try b.setFieldValue("name", name);
        _ = try b.setFieldValue("price_cents", price_cents);
        const row = try b.Save();
        return row.id;
    }
    pub fn listProducts(self: *CatalogStore, tenant_id: i64) ![]ProductRow {
        var q = self.client.product.Query();
        defer q.deinit();
        _ = try q.Where(.{self.client.product.predicates.tenant_idEQ(.{ .int = tenant_id })});
        var found = try q.All();
        defer self.client.product.deinitRows(&found); // page release, zent >= 0.40
        // duplicate into ProductRow DTOs ...
    }
};
```

| Prefix | Semantics |
|--------|-----------|
| `find*` | `!?T` (null when absent) |
| `get*` / `list*` | `!T` / `![]T` |
| Result release | `client.<entity>.deinitRow(&e)` / `deinitRows(&rows)` (zent ≥ 0.40); the list must be `var` because the helper empties it |
| Tenant filter | Predicate or privacy policy, always present |
| Public return | DTOs; state who frees what |

## 9. Privacy and hooks

- Attach `policy` to the schema; inject `PrivacyContext` (roles, tenant, viewer) on the request path.
- Rules are allow / deny / filter; filters suit "only rows of my shop".
- Test with no context, a wrong tenant and cross-tenant reads; all must fail or return nothing.
- `before` returns `ValidationFailed` / `Forbidden` to cancel a write; `after` does audit and cache invalidation only.
- Never open a second driver transaction or make a blocking remote call inside a hook.

## 10. Memory and errors

| Object | Rule |
|--------|------|
| `Query().All()` | `Managed(Entity)`; prefer `client.<entity>.deinitRows(&rows)`; `deinitEntity(infos, info, &e, alloc)` + `list.deinit()` still works |
| `AllIn` / `FirstIn` / `OnlyIn` / `SaveIn` | Arena-owned; `arena.deinit()` releases — do **not** call `deinitEntity` / `deinitRows` on the result |
| `Create()` builder | `defer builder.deinit()` |
| `driver.Tx` / `TxClient` | Exactly one `deinit` after commit or rollback |
| `deinitEntity` | Pass a mutable pointer (`&entity`) |
| DTO strings | Duplicate in persistence; free in the caller |
| Request-scoped copies | `dupeEntityTo(req_arena, …)` deep-copies fields, typed JSON and two edge levels; `managedEntity` binds the owning allocator |

Persistence raises domain and driver errors; `api` maps them to HTTP status and text without swallowing I/O or DB errors.

## 11. Dependency wiring

zent ships a `build.zig.zon` module named `zent`. Pin a git tag in production; a path dependency replaces the URL for local work.

```zon
.zent = .{
    .url = "git+https://github.com/chy3xyz/zent?ref=v1.3.0#38d5107b216412476397c252f7d7fba48c843a70",
    .hash = "zent-1.3.0-oiur--KQSACj6AElGn7C8y8Xf_e7QNynQ6j5KpoE0wBj",
},
```

```zig
const zent_dep = b.dependency("zent", .{
    .target = target,
    .optimize = optimize,
    .pg = false,    // zent >= v0.76.0: skip translate-c for drivers you do not import
    .mysql = false,
});
exe_mod.addImport("zent", zent_dep.module("zent"));
```

Disabling a driver you do import fails at first use (`no module named 'pg_c'`), never silently. `zent-modulith` disables pg and mysql; `metaverse-creative` disables mysql only. End-to-end cost on a developer machine was unchanged (763 MiB / 80 s vs 723 MiB / 82 s), because the skipped steps run in parallel with the SQLite step.

On the zmodu side, path dependencies still `addImport("zmodu")` and use `db_link.Features.sqlite_only` so zmodu's sqlx does not link libpq or mysql. Full rules: [SQLX_DRIVERS.md](../guide/SQLX_DRIVERS.md) §8.

Upgrade procedure: change the pin → delete `.zig-cache` and `zig-pkg/` → rebuild. Zig 0.17 incremental caches reuse the previously fetched module, so "it compiled" may still be the old version. v1.0.0 → v1.1.0 → v1.1.1 → v1.2.0 → v1.2.1 → v1.3.0 was verified this way for `adapters/zent`, `zent-modulith` (45/45 smoke), and `metaverse-creative`.

## Adapter (`zmodu_zent`)

Opt-in package at [`adapters/zent`](../../adapters/zent/). **Not** part of zmodu core: root `build.zig.zon` stays `.dependencies = .{}` so fetch-only-zmodu users never pull zent. Apps that want the combo depend on **three** packages and share the same `zmodu` / `zent` module instances (type identity for `http.Context`).

```zon
.zmodu = .{ .path = "…" },
.zent = .{ .url = "git+https://github.com/chy3xyz/zent?ref=v1.3.0#38d5107b216412476397c252f7d7fba48c843a70", .hash = "zent-1.3.0-oiur--KQSACj6AElGn7C8y8Xf_e7QNynQ6j5KpoE0wBj" },
.zmodu_zent = .{ .path = "…/adapters/zent" },
```

| API | Role |
|-----|------|
| `CrudApi` / `CrudApiOpts` | Five ComptimeRouter CRUD routes over `zent.crud.CrudService` (sqlx `http.CrudApi` counterpart). Default `tenant_source = .attr`. |
| `privacyFromCtx` / `withPrivacyFromCtx` | JWT/catalog attrs → `PrivacyContext`; latter returns `accessor.withContext(...)` |
| `installZentErrorMap` / `installZentErrorMapExtra` | zent/driver → HTTP; Extra merges comptime app rows (do not `setErrorMap` after) |
| `respondScan` / `respondScanOne` / `deinitScanRows` | `Scan`/`ScanStrict` pages and single-row ownership helpers |
| `respondMasked` / `maskedArrayJson` | `Sensitive()`-safe JSON (`CrudApi` get/list use these) |
| `installStdLog` / `stdLogLogger` | `SetLogger` → `std.log` |
| `setMoneyFields` / `setMoneyFieldsNamed` / `centsToDecimalText` | BulkInsert / Create: cents + Decimal text |
| `sqlite.open` / `openWithOptions` | SQLite open with explicit `strict_numeric_text` (default on) |
| `StoreEnv` / `TestEnv` / `PooledEnv` / `ShardedEnv` | Re-exports of `zent.helpers` |
| `openPooledSqlite` / `openPooledSqliteFromSettings` | File SQLite + `AppSettings.zent_pool` → `PooledEnv`；`:memory:` → use `StoreEnv` |
| `optionsFromZentPool` / `optionsFromSettings` | Map `ZentPool` onto `ConnPool.Options` (full idle/wait/health interval when self-init; `health_check_interval_ms` only when the Options shape has it, i.e. zent ≥1.1) |
| `sqlxClient` / `sqlxClientFromPool` / `sqlxClientFromEnv` | Wrap a zent `Driver` / `ConnPool` / `StoreEnv` / `PooledEnv` into `zmodu.data.sqlx.Client` (via `Client.openExternal`), so zmodu's SQL-backed components (`DistributedLock.SqlLock`, `Outbox`, `CatalogPermDb`, `TransactionJournal`, `X402Store`, AI `RunAuditStore` / `PersistentApprovalQueue` / `BusinessAlert` / `kpi`) reuse zent's connection/pool with **zero native sqlx drivers** (`.db = "none"`). Uses zent's `Row.columnType` hook for exact cell typing and translates `?` → `$N` on PostgreSQL. |

Reference wiring: [`examples/zent-modulith`](../../examples/zent-modulith/) (`installStdLog`, `installZentErrorMapExtra`, `CrudApi` masked list/get, `products/counts` via Aggregate+`ScanStrict`, `setMoneyFields`). Business entity transactions and framework-component calls remain separate transactions even when sharing a zent `ConnPool` via `sqlxClientFromEnv`.

### zent CLI via `zmodu zent`

zent v1.3.0 ships `gen_schema` and `check_sql` only in a git checkout (`examples/` is omitted from the published package). `zmodu` does **not** link zent. It forwards arguments to those binaries:

```bash
# After `zig build` in a zent v1.3.0 checkout:
export ZENT_HOME=/path/to/zent
# or point at the binaries directly:
# export ZENT_GEN_SCHEMA=/path/to/zent/zig-out/bin/gen_schema
# export ZENT_CHECK_SQL=/path/to/zent/zig-out/bin/check_sql

zmodu zent gen-schema --sql schema.sql -o src/schema.zig
zmodu zent check-sql --help
```

Lookup order: `ZENT_GEN_SCHEMA` / `ZENT_CHECK_SQL`, then `$ZENT_HOME/zig-out/bin/<name>`, then `PATH`. `zmodu orm --backend zent` remains the zmodu-owned template path; `zmodu zent gen-schema` is the compatibility bridge when you want zent's own generator.

## 12. Anti-patterns

| Anti-pattern | Correct approach |
|--------------|------------------|
| Building queries in `api` with `import zent` | Call a service, then persistence |
| Mixing a zent driver and a sqlx client, or one transaction across stacks | Separate pools and modules; same stack or an outbox |
| Missing `deinitEntity` on a list | Fixed `defer` template |
| `deinitScanRows` on a `ScanIn` page (or `freeDto` after arena) | Arena pages: `arena.deinit()` only; Managed pages: `respondScan` / `deinitScanRows` |
| `All` / `paged` after `Aggregate` / Modify | Use `Scan` / `ScanStrict`; `paged` + Modify → `PagedIncompatibleWithModify` |
| Modify JOIN without scope | Prefer `joinEdge`; else `zent.scope.appendForClient` / `appendUpdateForClient` |
| Business workflow entirely in hooks | Hooks are cross-cutting; orchestration lives in services |
| No privacy policy and no `tenant_id` | Enforce one of the two |
| `allow_data_loss` by default | Explicit, auditable `MigrateOptions` |
| Multi-connection `:memory:` | One connection, or a file/server database |

## 13. Checklist

- [ ] Schema lives in `model.zig`; HTTP does not import `zent.sql_*`
- [ ] Startup: open/pool → `migrateSchema` → `makeClient` → `installStdLog` + `installZentErrorMap`/`Extra`; production uses `ConnPool` and conservative migrations
- [ ] SQLite via `zmodu_zent.sqlite.open` (or accept `strict_numeric_text` default on)
- [ ] Lists: `deinitRows` / `respondScan`+`deinitScanRows` / `ScanIn`+`arena.deinit` — never mix
- [ ] Tenant: predicate or `PrivacyContext` (`withPrivacyFromCtx`); CRUD `tenant_source = .attr`
- [ ] Public JSON: DTOs or `respondMasked` / `maskedArrayJson` (not raw `jsonStruct` on entities)
- [ ] No zent driver passed into a sqlx client
- [ ] Same transaction across modules means the same stack; cross-domain uses the event bus or outbox

## 14. Upgrade contracts

Run these before reading the table:

```bash
zmodu audit .                 # tenant source / bare panic / shared maps / alignCast / allocator ownership / entropy (b19-b24)
zig build check-production    # bare catch / catch unreachable
zig build test                # shape and error-set snapshots, including doc-code consistency
```

| Version | Contract | Consumer action |
|---------|----------|-----------------|
| v1.3.0 | **低 token 契约摘要 + 安全作用域渲染 + 官方实体 DTO 深拷贝 + 敏感字段序列化红线** — `export-schema -- --search/--table`（`toJsonDocFiltered` / `toCompactTablesJson`）；`zent.scope.renderScoped` 自动重编号 PG `$n`（修复 `render` + `withClause` 手工拼接时 `$1` 撞号导致跨租户参数错绑的风险）；`zent.sql_statement.renderArgs`（裸 Zig/`?T` 值转 `Value`）；`zent.dto.dupeRow` / `dupeRowOpts` / `freeRowStrings` / `pageResult`；`client.<entity>.toMaskedJson`（明确 `.Sensitive()` 不挡 `std.json`）；`zent.decimal`（`parseCents`/`formatCents` 等）；`isRetryable(anyerror)` / `retryTx` / `classify` 指引；`check-ai-sql.sh` 默认开启 `limit-without-order`。 | Non-breaking from v1.2.1。重新 pin 后删除 `.zig-cache` 与 `zig-pkg/` 再构建。AI 规则卡同步改为小查 schema、裸 SQL 优先 `renderScoped`、实体转纯 DTO 用 `zent.dto`、敏感实体用 `toMaskedJson`；池 `ZENT_POOL_*` 选项与 `optionsFromZentPool` 不变。 |
| v1.2.1 | **AI SQL contract + portable raw-SQL rendering + offline preview/lint** — `AI_SQL_CONTRACT.md（zent 上游）` and `SQL_COOKBOOK.md（zent 上游）`; `zent.sql_statement.render(dialect, alloc, "… ? …", args)` translates `?` → `$N` on PostgreSQL and checks `error.ParamCountMismatch` / `error.MixedPlaceholders`; `check_sql --preview`, `scripts/check-ai-sql.sh`, `scripts/ai-sql-review.sh`, `zig build export-schema` (`toJsonDoc`) and `zent.sql_testing.withSqliteMemory`; `zent.codegen.QueryOptions` for completion-checked `QueryBuilder.apply` + `UnknownField` closest-name hints; `$` inside PG identifiers no longer fakes mixed placeholders. | Non-breaking from v1.2.0. Repin, delete `.zig-cache` + `zig-pkg/`, rebuild. For AI-written SQL, follow the zent branch of the SQL decision card (`zmodu context --json` / `.agents/skills/zmodu/SKILL.md`): export schema JSON first, use `QueryOptions`, `render` + `zent.scope` for raw SQL, and run offline preview / scope lint. |
| v1.2.0 | **`QueryBuilder.apply` + `setFields` + PG prepared-cache reset fix** — `apply` configures runtime query options from one struct (`where`, `where_entql`, `order_by`, `group_by`, `having`, `limit`, `offset`, `distinct`, `with_trashed`, `for_update*`, `timeout_ms`, `stats`), skipping `null` optionals and rejecting unknown fields at comptime; `Create` / `Update` / `BulkInsert` / `BulkUpdate` `setFields` sets multiple entity fields via `setFieldValue`; PG `resetSession` folds `DEALLOCATE ALL` into the existing cleanup round trip (1 instead of N+1). `ConnPool.Options.preserve_prepared_on_reset` (default `false`, PG only) keeps cached named statements across release resets; SQLite already preserves, MySQL cannot. | Non-breaking from v1.1.1. Repin, delete `.zig-cache` + `zig-pkg/`, rebuild. For PG pools with stable `search_path`/role and no TEMP objects/DDL, opt into `ZENT_POOL_PRESERVE_PREPARED_ON_RESET=true` via `optionsFromZentPool`; keep `false` by default. |
| v1.1.1 | **Pool metric monotonicity + lease ping timestamp** — `ConnPool.Stats.cache_*` (and `zent_pool_prepare_*` / `zent_pool_statement_*` counters) retire closed connections' counters into lifetime totals so exported `*_total` series never go backwards on idle reap, max-lifetime eviction, or dead-connection drop; `Lease.asDriver().ping()` now stamps `last_health_check_at`, so `last_health_check_age_ms` and `health_check_interval_ms` observe explicit lease pings. | Non-breaking from v1.1.0. Repin, delete `.zig-cache` + `zig-pkg/`, rebuild; no code change required. |
| v1.1.0 | **Per-request query accounting + pool observability + windowed `paged()`** — `sql_driver.QueryStats` + `.withStats(&stats)` on every builder (`Query`, `Create`, `BulkInsert`, `Update`, `Delete`, `BulkUpdate`, `BulkDelete`), `driver.retryTxCtx`; `QueryBuilder.paged()` folds `COUNT(*) OVER()` into one statement where eligible (fallback `Count`+`All`), overflowing `Page()`/`paged()` offsets saturate; `ConnPool.Options.health_check_interval_ms` (default `0`; `productionRecommended()` sets `5_000`), `Stats` adds `ping_total` / `last_health_check_age_ms` / prepared-cache counters, `Metrics.onBorrowHold` / `onSlowQuery`, `sql_pool_metrics.Bridge` emits the new `zent_pool_*` / `zent_slow_query_*` families; slow-query metrics cover `Lease` and pooled transactions. | Non-breaking from v1.0.0. Repin, delete `.zig-cache`, rebuild. Adopt `ZENT_POOL_HEALTH_CHECK_INTERVAL_MS` (or `productionRecommended()`), attach `withStats` per request, and scrape the new bridge metrics. |
| v1.0.0 | **1.0.0 GA — Round-4 bug sweep (57 verified fixes)** across PG/MySQL/SQLite drivers (`PQprepare` eviction, savepoint release, `BIGINT UNSIGNED` guard, SQLite expired context), graph/DDL (one-sided M2M `Through`, keyless views, soft-delete column everywhere), query (`QueryIterator` UAF fix, `CursorKeyset` UUID/String PK, `First`/`Exist` `Limit(0)`), mutations & CRUD services (UUID/String PK edges, `insertMany`/`upsertMany` mixed `TimeMixin`). | Non-breaking from v0.99.7. Repin, delete `.zig-cache`, rebuild. |
| v0.99.7 | **Fail-closed multi-tenant scoping + pool/driver hardening (v0.99.2–v0.99.7)** — `driver.classify` splits `.constraint`/`.statement` out of `.client`; `ConnPool` defaults `statement_cache = true`, `reset_session_on_release = true` (PG evicts prepared statements on release), adds `pool.lease()`, `ensureMinConnections()`, `ReadWritePool.lsn_wait_ms`, and `driverInTransaction` no longer blocks on `borrow()` (nested savepoint `beginTx` must pass `tx.client`, not the pool client); `DataScopePolicy` / `scope` / `Restore` / `OrderByEdgeCount` / `EntQL` fail-closed; soft-delete enforced on `Update`/`BulkUpdate`. | Nested `beginTx` on a pooled client must pass `tx.client` so it reuses the outer connection as a `SAVEPOINT`; exhaustive switches on `driver.Class` need `.constraint`/`.statement`. Repin, delete `.zig-cache`, rebuild. |
| v0.99.1 | **Consumer pool env interop + `Options.with` (#8)** — documents `ZENT_POOL_*` / `DB_REPLICA_URL`·`PG_REPLICA_DSN` as app-side keys; `ConnPool.Options.with(.{…})` overlays onto `productionRecommended()` without reading env. Pool size / `connect` restart-only. | Optional: adopt `.with` overlays from `loadZentPool`; align health key to `ZENT_POOL_HEALTH_CHECK_ON_BORROW`. Repin. |
| v0.99.0 | **`ReadWritePool` replica circuit + `PoolSet` shard circuit** — `Options.on_replica_error` (`.fallback_primary` / `.fail` / `.retry_other_replica`) with per-replica streak/cooldown; `noteReplicaFailure` / `noteReplicaSuccess` / `probeReplicas`. **`read()` / `readIndex()` are now fallible** (`error.ReplicaUnavailable`). `PoolSet` has matching shard circuit (`error.ShardUnavailable`, `poolForTenantChecked` / `driverForTenant`) without cross-shard fallback. `Bridge.writePrometheusLabeled` + `Labels{ pool, role, replica, shard }`. | If you call `ReadWritePool.read()` / `readIndex()` from 0.98, add `try` / handle `ReplicaUnavailable`. Optional: wire replica/shard circuits + labeled metrics. Fluent CRUD unchanged. Repin and rebuild. |
| v0.98.0 | **Pool production preset + metrics** — `ConnPool(D).Options.productionRecommended()` (`max_wait_ms=2000`, borrow health check, idle/lifetime caps); `zent.sql_pool_metrics.Bridge` → `zent_pool_*` OpenMetrics. **`StringShardRouter` + `PoolSet`** (string-key FNV routing; i64 `ShardRouter`/`ShardSet` unchanged). **`ReadWritePool`** — explicit `write()`/`read()`/`readYourWrites()` (fluent CRUD not auto-routed). **PG fix**: `exec`/`query`/`ping` mark lost connections `dead` on NULL libpq / failed ping (pool no longer recycles corpses). | Optional: adopt `productionRecommended` + scrape bridge in production; use `StringShardRouter`/`ReadWritePool` when needed. Repin and rebuild; no fluent API break. |
| v0.97.6 | **`sql/scan.zig` comptime branch quota** — row scanners (`scanRow*`, `zeroInit`/`defaultInit`, `freeScannedFields`/`freeDto`, …) set `@setEvalBranchQuota(budget.flat)` so wide `Scan` DTOs (≈120 fields) no longer fail with `evaluation exceeded 1000 backwards branches`. | None; repin and rebuild. Wide-struct `Scan`/`ScanStrict` pages that failed comptime on 0.97.5 should compile. |
| v0.97.5 | **`Query.Modify` / `Scan` / `ScanStrict` / `GroupBy`+`Aggregate`+`Scan`**, `Update.Modify` / `setExpr`, `select_values` + `zent.selectValue`, opt-in `zent.scope.appendToSelector` / `appendToUpdate` for Modify-joined neighbours. `QueryError` / `Update.Save` gain Modify/Aggregate members (`ModifyRemovedPredicates`, `ModifyFailed`, `AggregateRequiresScan`, `PagedIncompatibleWithModify`; `JoinWithGroupBy` now only when `joinEdge`+`GroupBy` without `Aggregate`). **SQLite `strict_numeric_text` defaults to on** (`open` / `openWithOptions(.{})`). Optional `MigrateOptions.reject_cross_graph_edges`. | Exhaustive `QueryError` / `Save` switches need new arms (or `else`). If you relied on SQLite coercing `"12.34"` → `12` into an integer field, pass `.{ .strict_numeric_text = false }` or fix the DTO. Prefer `Modify`+`Scan` for report DTOs instead of inventing JoinRow. |
| v0.97.4 | **`OnlyIn(arena)`** (arena twin of `Only`, same contract as `AllIn`/`FirstIn`/`SaveIn` — do not `deinitEntity` the result). Pool no longer holds its mutex across leak-`ROLLBACK` / idle `ping` / `close()` (v0.97.3's remaining stall). `Only()` + `joinEdge` loads the eager edge before the singularity step (SQLite/MySQL used to drop it). `PreparedCache.takeOrPrepare` inserts on cold miss (SELECT hit rate was 0% with cache attached). String defaults with `'` are DDL-safe; Through edges outside the graph warn; alter/drop column SQL quotes identifiers. Zig pin **0.17.1**. | Prefer `OnlyIn` for arena scopes; if you use `Only`+`joinEdge`, re-check eager payloads after upgrade. |
| v0.97.3 | Pool `Stats.oldest_borrow_ms` + clearer "no connection handed out" warnings (distinguish undersized pool vs abandoned borrow). | Optional ops metric; release before borrowing again. |
| v0.97.2 | **The pool no longer holds its mutex across a connection handshake.** Opening a connection used to run under the pool mutex, so one slow handshake froze every borrower *and every `release`* — the shape where a request that already committed hangs after the commit, with the process idle and nothing in flight in PG. The ceiling is kept via a `pending_connects` reservation taken under the mutex and released before connecting. | None; repin and rebuild. |
| v0.97.1 | Outbox clock reads are fail-closed: a failed `clock_gettime` now returns `error.ClockUnavailable` from `claim` / `requeueStale` instead of stamping `created_at = 0` (which sorted a row behind every other row forever). SQLite views converge when `view_sql` changes: dropped and re-created only if the stored definition differs. New public `zent.walltime.nowMilliChecked()`. | No API change for consumers; adopt `nowMilliChecked` where stamping 0 would be a data bug. |
| v0.97 | Package graph is a DAG; export paths unchanged (`zent.base`, `zent.services`, `zent.migrate` are new names); comptime budgets centralized in `base/budget.zig` (`flat`, `graph(tables)`). | None; repin and rebuild. |
| v0.96 | Each migration plan statement runs in a savepoint (PG/SQLite); rejected statements roll back alone and return `error.MigrationStatementRejected`; classified errors pass through. Raw `?` SQL on PG needs `sql_dialect.translatePlaceholdersAlloc`. Cross-graph edge targets no longer guess table names or emit constraints. | Add a `switch` arm; translate raw SQL on PG. |
| v0.93–v0.95 | PG catalog reads degrade when `pg_am` / `pg_proc` / `pg_extension` are missing (`error.IndexCatalogUnavailable`, `error.ForeignKeyCatalogUnavailable`); migration double-free fixed. `zent.walltime` for wall-clock timestamps (durations stay on `sql_logger.nowUs()`); `Row.textDup/blobDup` plus the borrowed-row lifetime contract; `ownedCopy` / `client.<entity>.ownedCopy`; `migrateSchemaInTx` (caller owns the transaction); PG extension precheck (`error.MissingPostgresExtension`) with zero DDL executed. | Add `MissingPostgresExtension` to `CreateTablesError` switches. |
| v0.88–v0.92 | `QueryBuilder.joinEdge` for m2o/o2o edges with the FK in this table (o2m/m2m rejected at compile time; `JoinWithGroupBy`); `field.Vector` + distance predicates (PG-only); `field.Other` / `.SqlType`; index `.Using/.Method/.OpClass`; `add_missing_foreign_keys`; PG `field.Bytes` fixed both ways. | None beyond error-set review. |
| v0.84–v0.86 | EntQL addresses fields by name first (`UnknownField` otherwise); `ShardSet` borrows a `ShardRouter` (breaking ownership); `field.String.VarChar(n)` rejects overlong values on every dialect; `client.<entity>.AllOwned(allocator)`. | Hold and `deinit` the router; do not mutate a copied router after `init`. |
| v0.78–v0.82 | `insertMany` / `upsertMany` take `tenant_id` as a parameter and ignore the entity's tenant column (breaking signature); `cursorPage` rejects nullable integer cursor columns (`error.NullableCursorColumn`); Zig is pinned to 0.17.0 stable via `minimum_zig_version`, and consumer code migrates `std.builtin` → `std.lang` and `builtin.os.tag` → `builtin.target.os.tag`. Single-value aggregates (`Sum`, `Avg`, `Max`, `Min`, `SumOrZero`, `AggregateOne`, `AggregateText`) reject `GROUP BY` (`error.GroupByNotSupported`); `SaveOne`/`ExecOne`/`ForceExecOne` report `RowsAffectedUnknown` instead of `NotFound` when a driver has no count. | Pass the tenant; make cursor columns non-nullable; upgrade the toolchain; use `AggregateBy` / `GroupCount` for grouped aggregates. |
| v0.73–v0.76 | `CrudService.get` is now `getOwned`; free those rows with `deinitRowWith(allocator, &e)`. Empty `Sum`/`Avg` return `EmptyAggregate`; EntQL rejects unknown fields before lowering. A junction name colliding with an entity table reports `junction_name_collision` as read-breaking (`migrateSchema` only warns). OOM leaks fixed in `Builder.initCapacity`, `Builder.takeQuery`, `Selector.init`. | Rename call sites and use the matching deinit; rename one colliding side. |
| v0.67–v0.72 | SQLite enforces foreign keys (`PRAGMA foreign_keys = ON`, read back per connection); dangling references fail and cascades run. PG `23502`/`23503` no longer map to `UniqueViolation`. `Restore` applies policies and interceptors; `queryTargets*` report mid-read failures instead of a short page. Missing `last_insert_id` returns `error.MissingLastInsertId` instead of `0`, MySQL bulk insert runs one statement per row, `SaveError` gains `InconsistentRowFields` / `MissingPrimaryKey`, and eager-load targets project columns in scan order so `ALTER TABLE ... ADD COLUMN` cannot shift values. | Adjust test and cleanup order (children first); handle the error and add `switch` arms; opt out per connection with `.{ .enforce_foreign_keys = false }`. |
| v0.54–v0.66 | `CrudService.create(entity, tenant_id)` takes the tenant as a parameter; `driver.Error` gained `ParamCountMismatch` and `PoolWaitTimeout`; MySQL `String`/`Enum` become `VARCHAR(255)`; empty `dept_ids` materializes `1 = 0`; `BulkDelete` without a predicate returns `error.NoPredicate`. | Update signatures, exhaustive switches and call sites that relied on empty-list or no-predicate behavior. |
| v0.38–v0.41 | `queryTargets*` fail closed (`*Unscoped` variants opt out explicitly); `zent.scope` renders the read contract for raw SQL; lenient scanners exist for LEFT JOIN and DTO output; `deinitRows` accepts value, pointer and `*const`. | Rewrite raw SQL with `zent.scope`. |
| v0.34–v0.37 | `sql.RawArgs` (`error.RawArgCountMismatch`); aggregate helpers; outbox `claim` plus `requeueStale`; `max_wait_ms` actually waits (`PoolExhausted` after the budget); nested eager loads cost one query per level. | Add `requeueStale` sweepers; size `max_wait_ms`. |
| v0.13–v0.30 | `withTimeout(ms)` maps to `statement_timeout` (PG), `MAX_EXECUTION_TIME` (MySQL) or a deadline (SQLite). JSON from query paths is owned by the per-entity arena. `field.Time` is BIGINT epoch seconds on every dialect (existing PG tables need a column migration). `SaveOrUpdateOn` / `SaveIgnore`, `Row.tryGet*`; MySQL `ContainsEscaped` uses `!`. | Migrate PG time columns; do not free scanned JSON. |

Two traps this repository hit:

- **Allocator mismatch on `getOwned` rows.** Rows produced by a function that takes an allocator (the `get` / `getOwned` family, `queryRowOwned`, `scanRowsToOwned`, `AllIn(arena)`) are freed with `deinitRowWith(allocator, &e)` or by the arena. Only driver-scanned rows (`Query().All()`, builder `Save()`) go to `deinitRow(&e)`. Mixing them is a cross-allocator free that kills the process; `zmodu audit` b23 catches it.
- **Stale incremental cache.** After a pin change, `rm -rf .zig-cache` (and stale `zig-pkg/<old version>` directories) before building, or you validate the old module.

## 15. Practical boundaries

| Capability | Use it when | Avoid it when / traps |
|------------|-------------|-----------------------|
| `sql.RawArgs(sql_text, args)` (0.34) and typed predicates `In`/`NotIn`/`IsNull`/`NotNil`/`HasPrefix`/`HasSuffix`/`ContainsFold`/`EQFold` (0.35) | `BETWEEN`, function calls, complex `IN`, and user-input matching | Raw-arg count mismatches are runtime `error.RawArgCountMismatch`; LIKE variants escape wildcards, so `%` means the input is not user input. |
| `SumOrZero` / `AggregateOne` / `AggregateText` / `AggregateBy` (0.34) | Empty sets must be 0, single-value aggregates, exact money via `AggregateText` | No `AggregateBy` for money (f64 rounding); free `Managed(GroupMetric)` with `freeGroupMetrics`. |
| `SaveOrUpdateOnWith` (0.34) | Upsert with expressions such as `{t:receive_num} + 1` | On SQLite an expression switches from `INSERT OR REPLACE` (breaks FKs/ROWID) to `ON CONFLICT DO UPDATE`. |
| Edge writes `AddEdgeIDs` / `RemoveEdgeIDs` / `SetEdgeIDs` / `ClearEdge` (0.35) | Maintaining junctions or moving o2m/o2o foreign keys | Not atomic on their own; wrap in `beginTx`. Non-null FKs reject detach at compile time. |
| `Outbox.claim` + `requeueStale` (0.35/0.36) | Multiple dispatchers; recover rows left `processing` by a crash | `pending` becomes read-only; the stale threshold must exceed the longest publish (examples use 300 s). |
| Migration lock + checksum (0.36) | Multiple instances starting during a rollover | Without advisory-lock rights, PG degrades to a warning; never edit an applied migration (`error.MigrationChecksumMismatch`). |
| `StorageKey` (0.36) | Existing column names do not match field names | Field names drive predicates and DDL; check `codegen.graph.columnName` when debugging. |
| `crud_helpers.queryRows` (0.41) and `zent.scope.forClient` + `withClause` (0.39) | Hand-written SQL, with `zent.scope` splicing tenant and privacy filters | `queryRows` is a raw path with no soft delete, privacy or interceptors; `withClause` is not optional (a policy table without context returns `PrivacyDenied`), and `table` is comptime. |
| `queryTargets` / `queryTargetsByValue` (0.36–0.38, fail-closed) | Batch neighbor reads with the same scope as `WithEdge`, including UUID/text keys | Needing no isolation means renaming to `*Unscoped` and justifying it in review. |
| Lenient scanners (0.38/0.39) | LEFT JOIN, aggregate output, nullable DTOs | Entity reads stay strict; a NULL in a non-null column means the row violates the schema. |
| `BulkInsert` + `chunkRows(n)` (0.36) | Very large inserts (SQLite <3.32 allows 999 parameters; MySQL `max_allowed_packet`) | Chunking still means multiple statements: wrap in a transaction or accept partial success. |
| Pool wait `max_wait_ms` (0.37) | Queueing is acceptable (3–5 s budget plus metrics) | Default `0` is non-blocking. `ConnPool.deinit` requires a quiet period. |
| Nested eager load (0.37) | Two-level loads like `WithEdge("posts.comments")` that used to be N+1 | Preload targets filter soft deletes only, without tenant or row policy; add predicates explicitly. |

## Reference

| Resource | Purpose |
|----------|---------|
| [`examples/zent-modulith/`](../../examples/zent-modulith/) | zmodu HTTP + zent layering smoke test |
| [`examples/tenant-shop/`](../../examples/tenant-shop/) | sqlx + transaction/outbox flagship path |
| [MODULE_LAYERS.md](../guide/MODULE_LAYERS.md) | model / persistence / service rules |
| [chy3xyz/zent](https://github.com/chy3xyz/zent) | The ORM itself, with `run-complex` / `run-pool` |
