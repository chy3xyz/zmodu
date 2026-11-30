# Zent ORM templates (`zmodu orm --backend zent`)

Embedded by `orm_tpl.zig` (`expandOrm`) via `@embedFile` (paths relative to `tools/zmodu/src/`).

For HTTP CRUD / JWT→privacy / masked JSON / BulkInsert Decimal helpers, depend on
the opt-in adapter package [`adapters/zent`](../../../../adapters/zent/)
(`@import("zmodu_zent")`) — see `docs/reference/ZENT.md` § Adapter. These
templates generate schema/client/module shells only; wiring `zmodu_zent.CrudApi`
is application-side.

## Placeholders

| Token | Example |
|-------|---------|
| `<<MODULE_NAME>>` | `user` |
| `<<PASCAL_MODULE>>` | `User` |

Table/schema bodies are still generated in `main.zig` from parsed SQL; only headers, imports, and client shell live here.

**Foreign keys → edges:** table-level `FOREIGN KEY (col) REFERENCES t(...)` and
inline `col TYPE [NOT NULL] REFERENCES t(...)` both become an explicit
`edge.From("<name>", RefSchema).Field("col")` in the generated `schema.zig`
(edge name = FK column with a `_id` suffix stripped). The referenced schema
must exist in the same module; drop the edge if you intentionally want it out
of the graph.

**Relations:** generated `schema.zig` does not import `zent.core.edge` by default (avoids unused-import warnings). When you add `.edges` to a schema, add `const edge = zent.core.edge;` next to the other imports in `schema.zig` (or extend `schema_imports.zig.tpl` in this repo if you want it always-on).

Edit files here, then `zig build` the zigmodu repo to rebuild the `zmodu` CLI.
