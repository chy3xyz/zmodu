# `zmodu_zent` — zmodu + zent adapter

Best-practice glue for apps that combine **zmodu** (HTTP / JWT / modules) with
**zent** (schema-as-code ORM). The framework core stays free of a zent
dependency; this package is opt-in.

Pin the same **zent** tag the adapter uses (currently **v0.97.4**). See
[`docs/reference/ZENT.md`](../../docs/reference/ZENT.md) § Adapter.

## Depend

```zon
.dependencies = .{
    .zmodu = .{ .path = "…" }, // or git tag
    .zent = .{
        .url = "git+https://github.com/chy3xyz/zent?ref=v0.97.4#1934308bf5ba64ed04b755bb485ce4ff2ee14fc4",
        .hash = "zent-0.97.4-oiur-2LkMACO4I0SLxKdALnXhAzqzuhHvLH8vLeFWgN_",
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
| `zmodu_zent.crud.CrudApi` | Five ComptimeRouter CRUD routes over `zent.crud.CrudService` |
| `zmodu_zent.privacy.privacyFromCtx` | JWT attrs → `PrivacyContext` |
| `zmodu_zent.json.respondMasked` / `maskedArrayJson` | `Sensitive()`-safe JSON |
| `zmodu_zent.log.installStdLog` | `SetLogger` → `std.log` |
| `zmodu_zent.bulk.setMoneyFields` / `centsToDecimalText` | BulkInsert Decimal + cents |
| `zmodu_zent.StoreEnv` / `TestEnv` / … | Re-export of `zent.helpers` |

## Rules that stay in force

- Never share a transaction or driver between zent and `data.sqlx`.
- Production CRUD: `tenant_source = .attr` (audit b22 rejects `.query`).
- `getOwned` rows belong to the request allocator — do not `deinitRow` them.
