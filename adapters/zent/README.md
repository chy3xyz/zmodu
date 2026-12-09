# `zmodu_zent` — zmodu + zent adapter

Best-practice glue for apps that combine **zmodu** (HTTP / JWT / modules) with
**zent** (schema-as-code ORM). The framework core stays free of a zent
dependency; this package is opt-in.

Pin the same **zent** tag the adapter uses (currently **v0.99.0**). See
[`docs/reference/ZENT.md`](../../docs/reference/ZENT.md) § Adapter.

## Depend

```zon
.dependencies = .{
    .zmodu = .{ .path = "…" }, // or git tag
    .zent = .{
        .url = "git+https://github.com/chy3xyz/zent?ref=v0.99.0#193ee212b8e000ea570e3543a77c664707ced852",
        .hash = "zent-0.99.0-oiur-zS8NAD88Cw22EerNdKwQyNZxdjiPox_Rdq6Z0Hr",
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
| `StoreEnv` / `TestEnv` / … | Re-export of `zent.helpers` |

## Startup (recommended)

```zig
zmodu_zent.installStdLog(infos, &client);
zmodu_zent.installZentErrorMapExtra(&.{
    .{ .err = error.InvalidQuantity, .status = 400 },
});
```

## Rules that stay in force

- Never share a transaction or driver between zent and `data.sqlx`.
- Production CRUD: `tenant_source = .attr` (audit b22 rejects `.query`).
- `getOwned` rows belong to the request allocator — do not `deinitRow` them.
- `Scan` / `ScanStrict` → `respondScan` / `deinitScanRows`; `ScanIn*` →
  `arena.deinit()` only (never mix).
- Modify-joined tables are unscoped by default — prefer `joinEdge`, else
  `zent.scope.appendForClient`.
