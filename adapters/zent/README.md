# `zmodu_zent` — zmodu + zent adapter

Best-practice glue for apps that combine **zmodu** (HTTP / JWT / modules) with
**zent** (schema-as-code ORM). The framework core stays free of a zent
dependency; this package is opt-in.

Pin the same **zent** commit the adapter uses (currently **v1.1.1**, `54a4ca43`). See
[`docs/reference/ZENT.md`](../../docs/reference/ZENT.md) § Adapter.

zent's published package does not include `gen_schema` / `check_sql`. Build those
CLIs from a v1.1.1 checkout and invoke them through `zmodu zent gen-schema` /
`zmodu zent check-sql` (`ZENT_HOME` or `ZENT_GEN_SCHEMA` / `ZENT_CHECK_SQL`).

## Depend

```zon
.dependencies = .{
    .zmodu = .{ .path = "…" }, // or git tag (with .db = "none" when zent owns the DB)
    .zent = .{
        .url = "git+https://github.com/chy3xyz/zent?ref=v1.1.1#54a4ca4339de1d746527912393e8c989fd0008ac",
        .hash = "zent-1.1.1-oiur-9O4RgA_EFqNJ2-vJ9CSSp4FBXKJ8l-SKHkvvRwE",
    },
    .zmodu_zent = .{ .path = "…/adapters/zent" },
},
```

```zig
const zmodu_zent = b.dependency("zmodu_zent", .{ .target = target, .optimize = optimize });
exe_mod.addImport("zmodu", zmodu_dep.module("zmodu"));
exe_mod.addImport("zent", zent_dep.module("zent"));
exe_mod.addImport("zmodu_zent", zmodu_zent.module("zmodu_zent"));
```

Use the **same** `zmodu` / `zent` dependency instances the adapter resolves so
`http.Context` types match across packages.

## API surface

| Import | Role |
|--------|------|
| `CrudApi` | Five ComptimeRouter CRUD routes (get/list masked) |
| `privacyFromCtx` / `withPrivacyFromCtx` | JWT attrs → `PrivacyContext` / accessor |
| `installZentErrorMap` / `installZentErrorMapExtra` | zent/driver (+ app) → HTTP |
| `respondScan` / `respondScanOne` / `deinitScanRows` | `Scan`/`ScanStrict` ownership + JSON |
| `respondMasked` / `maskedArrayJson` | `Sensitive()`-safe JSON |
| `installStdLog` | `SetLogger` → `std.log` |
| `setMoneyFields` / `setMoneyFieldsNamed` | BulkInsert Decimal + cents |
| `sqlite.open` | SQLite (`strict_numeric_text` on by default) |
| `optionsFromZentPool` / `optionsFromSettings` | `AppSettings.zent_pool` → `ConnPool.Options` (incl. `health_check_interval_ms` on zent ≥1.1) |
| `openPooledSqlite` / `openPooledSqliteFromSettings` | 文件库 → `PooledEnv` + `ZENT_POOL_*`；`:memory:` → `error.MemorySqliteNeedsStoreEnv` |
| `requireFileSqlite` | 池化前守卫（拒绝 `:memory:`） |
| `dbCheckPing` / `dbCheckFn` | Preflight probes without sqlx `queryRows` |
| `sqlxClient` / `sqlxClientFromPool` / `sqlxClientFromEnv` | Wrap a zent `Driver` / `ConnPool` / `StoreEnv` / `PooledEnv` as `zmodu.data.sqlx.Client` (via `openExternal`), enabling AI / DistributedLock / Outbox / CatalogPermDb / TransactionJournal / X402Store to share zent's DB even with `zmodu` `.db = "none"` |
| `StoreEnv` / `TestEnv` / … | Re-export of `zent.helpers` |

## Bridging zmodu SQL components onto zent

```zig
var sqlx_client = zmodu_zent.sqlxClientFromEnv(allocator, io, &env);
defer sqlx_client.deinit();

var backend = zmodu.data.SqlxBackend{ .client = &sqlx_client, .allocator = allocator };
var audit = zmodu.ai.run_audit.RunAuditStore.init(allocator, &backend);
const LockT = zmodu.DistributedLock.SqlLock(zmodu.data.sqlx.Client);
var lock = try LockT.init(allocator, io, &sqlx_client, "zmodu_locks", .sqlite);
defer lock.deinit();
```

Uses zent's `Row.columnType` hook for exact SQL cell typing (numeric `TEXT` stays `.string`), translates `?` → `$N` on PostgreSQL, and maps zent driver errors to `sqlx.errors.Error`. Keep business entity transactions on zent and framework component calls on the bridged client separate (do not interleave one open transaction across both APIs).

## Startup (recommended)

```zig
zmodu_zent.installStdLog(infos, &client);
zmodu_zent.installZentErrorMapExtra(&.{
    .{ .err = error.InvalidQuantity, .status = 400 },
});
```

## Rules that stay in force

- Never share a transaction or driver between zent and `data.sqlx`.
- Production CRUD: `tenant_source = .attr` (audit b22 rejects `.query`). Attr tenant and `privacyFromCtx` reject tenant / user `<= 0`.
- `getOwned` rows belong to the request allocator — do not `deinitRow` them.
- `Scan` / `ScanStrict` → `respondScan` / `deinitScanRows`; `ScanIn*` →
  `arena.deinit()` only (never mix).
- Modify-joined tables are unscoped by default — prefer `joinEdge`, else
  `zent.scope.appendForClient`.
