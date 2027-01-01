//! Stack-specific SQL decision cards for generated `SKILL.md` and `AGENTS.md` (#56).
//! Pure `std` so cards can be unit-tested with a standalone `zig test`.

const std = @import("std");

pub const StackKind = enum { sqlx, zent, mixed };

/// Master `SKILL.md` SQL decision card section (ends with a trailing newline).
pub fn sqlSection(stack: StackKind) []const u8 {
    return switch (stack) {
        .sqlx =>
        \\## SQL decision card (built-in sqlx stack)
        \\- Static single-table CRUD -> `data.Repository(T)` / scaffold templates; model declares `sql_tenant_column`, use `*ForTenant` or explicit `*Unscoped`.
        \\- Dynamic conditions -> `data.scopedQuery(T, exec, tenant_id)` (comptime column checks, mandatory tenant filter, bound args; `update`/`delete` need a non-tenant predicate or `.unsafeTenantWide()`).
        \\- Multi-step write -> `backend.withTx(ctx.sqlContext(), R, fn(*sqlx.Transaction) !R)`; inside pass `tx` to `scopedQuery`, never call outer `db.exec`.
        \\- Unavoidable raw SQL -> `*data.Client` + `?` bound args + `queryRowOptional` / `queryRowPartialOptional`; `// audit: ignore b3 <reason>` only for non-injectable constants.
        \\
        \\
        ,
        .zent =>
        \\## SQL decision card (zent stack)
        \\- Schema precheck (small first): `zig build export-schema -- --search <kw>` then `zig build export-schema -- --table <name>`; trust `column_name` and `zig_type` in output.
        \\- Typed queries: `zent.codegen.QueryOptions` + `QueryBuilder.apply` (column names must match schema); updates use `setFields` (`.field = null` writes SQL NULL). Single-row writes expecting one row use `try u.SaveOne()` / `try d.ExecOne()` (`!void`).
        \\- Leases and pagination: borrow leases via `pool.leaseCtx`; `paged()` never adds ORDER BY, so always pass `order_by` with a unique tiebreaker such as `id`; apply `withPrivacyFromCtx` and `zent.scope` for tenant/privacy scope.
        \\- Raw SQL: one `?` template — prefer `zent.scope.renderScoped(scope, alloc, sql_tpl, head_args, has_where)` (rebases PG `$n` automatically; avoids `$1` collision between head and scope args); for bare Zig/`?T` values use `zent.sql_statement.renderArgs`. If combining `render` + `withClause` manually, pass `.arg_index = head_args.len + 1` on scope. Check with `check_sql --preview` and `check-ai-sql.sh` (`limit-without-order` default on).
        \\- Ownership (pick one, never mix): `deinitRows` / `deinitRow` on driver-scanned rows, `deinitRowWith(allocator, ...)` on `getOwned` rows, `AllOwned.deinit` on `AllOwned` lists, `PagedResult.deinit` on `paged()` results, or `arena.deinit` only on `*In(arena)` results (never `deinitRow`).
        \\- Entity to plain DTO / Sensitive: deep-copy via `zent.dto.dupeRow` + `zent.dto.freeRowStrings` (keeps `null`, supports rename); `.Sensitive()` does NOT mask `ctx.json`/`jsonStruct`/`std.json` — return `try client.<entity>.toMaskedJson(allocator, &e)` or a DTO without sensitive fields.
        \\- Decimal and retries: `field.Decimal` is a decimal-text string slice (not `f64`) — compute with `zent.decimal.parseCents`/`formatCents`; retry deadlocks/serialization failures via `zent.sql_driver.retryTx` (idempotent body, side effects after commit) and map HTTP status with `classify`.
        \\- Transactions: use zent `tx` with `defer tx.deinit()` and `errdefer` rollback; NEVER mix zent transactions with `data.sqlx` transactions.
        \\
        \\
        ,
        .mixed =>
        \\## SQL decision card (mixed sqlx + zent)
        \\Choose ONE backend per module. NEVER share or mix transactions across stacks (never pass a zent `tx` into sqlx or a sqlx `tx` into zent).
        \\
        \\### sqlx sub-card
        \\- CRUD: `data.Repository(T)` with `sql_tenant_column` (`*ForTenant` / `*Unscoped`).
        \\- Dynamic filters: `data.scopedQuery(T, exec, tenant_id)` with a non-tenant predicate on update/delete.
        \\- Multi-step write: `backend.withTx(ctx.sqlContext(), R, fn)` passing `tx` to `scopedQuery`.
        \\
        \\### zent sub-card (v1.3.0+)
        \\- Schema via `zig build export-schema -- --search <kw>` then `--table <name>`; query with `zent.codegen.QueryOptions` + `QueryBuilder.apply` and update with `setFields` (`null` writes SQL NULL).
        \\- Use `pool.leaseCtx` leases; `paged()` requires `order_by` with a unique tiebreaker; apply `withPrivacyFromCtx` / `zent.scope`; raw SQL prefers `zent.scope.renderScoped` (auto `$n` rebase) or `renderArgs`.
        \\- Entity to plain DTO: `zent.dto.dupeRow` + `freeRowStrings`; sensitive fields: `client.<entity>.toMaskedJson` (`.Sensitive()` alone still leaks via JSON).
        \\- Ownership: `deinitRows`/`deinitRow`, `AllOwned.deinit`, `PagedResult.deinit`, or `arena.deinit` for `*In(arena)`. Single-row write: `SaveOne()` / `ExecOne()`. Never mix with `data.sqlx` transactions.
        \\
        \\
        ,
    };
}

/// `AGENTS.md` SQL decision card section (ends with a trailing newline before `## IM Module`).
pub fn agentsSqlCard(stack: StackKind) []const u8 {
    return switch (stack) {
        .sqlx =>
        \\## SQL decision card (built-in sqlx stack)
        \\- **Built-in sqlx** (this scaffold): `Repository(T)` / `ScopedQuery(T, exec, tenant_id)` / `SqlxBackend.withTx(ctx.sqlContext(), R, fn)`; model declares `sql_tenant_column`; `update`/`delete` need a non-tenant predicate or `.unsafeTenantWide()`; raw SQL uses `?` bound args + `queryRowOptional` / `queryRowPartialOptional`.
        \\- Never mix stacks' transactions: keep every multi-step write inside one `backend.withTx` and pass `tx` to `scopedQuery`.
        \\
        \\
        ,
        .zent =>
        \\## SQL decision card (zent stack)
        \\- **Zent (detected in src/)** (zent >=1.3.0): `zmodu_zent` adapter (`.db = "none"` on `zmodu`); schema precheck via `zig build export-schema -- --search <kw>` then `--table <name>`, then `zent.codegen.QueryOptions` + `QueryBuilder.apply` / `setFields` (`null` = SQL NULL) / `pool.leaseCtx` / `paged()` with unique `order_by` tiebreaker / `withPrivacyFromCtx` / `zent.scope`; raw SQL prefers `zent.scope.renderScoped` (auto PG `$n` rebase) or `renderArgs`, verified by `check_sql --preview`.
        \\- Ownership & DTO: `deinitRows`/`deinitRow` or `AllOwned.deinit` or `PagedResult.deinit` or `arena.deinit` for `*In(arena)`; entity to plain DTO via `zent.dto.dupeRow` + `freeRowStrings`; `.Sensitive()` needs `client.<entity>.toMaskedJson` before JSON; `SaveOne()`/`ExecOne()` for single-row writes. Never mix zent transactions with `data.sqlx` transactions.
        \\
        \\
        ,
        .mixed =>
        \\## SQL decision card (mixed sqlx + zent)
        \\This project uses both stacks in `src/` — choose one backend per module and NEVER share or mix transactions across stacks.
        \\- **Built-in sqlx**: `Repository(T)` / `ScopedQuery(T, exec, tenant_id)` / `SqlxBackend.withTx(ctx.sqlContext(), R, fn)`; `sql_tenant_column` on models.
        \\- **zent**: `zig build export-schema` + `zent.codegen.QueryOptions` / `QueryBuilder.apply` / `setFields` / `pool.leaseCtx` / `paged()` (unique `order_by` tiebreaker) / `withPrivacyFromCtx` / `zent.scope`; raw SQL via `zent.scope.renderScoped` (or `renderArgs`) + `zent.dto`/`toMaskedJson` for DTO/sensitive output.
        \\
        \\
        ,
    };
}

test "skill_cards sqlSection sqlx has sqlx rules and no zent QueryBuilder" {
    const s = sqlSection(.sqlx);
    try std.testing.expect(std.mem.indexOf(u8, s, "## SQL decision card (built-in sqlx stack)") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "data.Repository(T)") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "data.scopedQuery") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "sql_tenant_column") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "QueryBuilder.apply") == null);
    try std.testing.expect(std.mem.indexOf(u8, s, "QueryOptions") == null);
    try std.testing.expect(std.mem.endsWith(u8, s, "\n\n"));
}

test "skill_cards sqlSection zent has zent contract and no sqlx CRUD" {
    const s = sqlSection(.zent);
    try std.testing.expect(std.mem.indexOf(u8, s, "## SQL decision card (zent stack)") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "export-schema") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "QueryOptions") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "QueryBuilder.apply") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "setFields") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "SaveOne()") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "deinitRows") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "AllOwned.deinit") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "PagedResult.deinit") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "data.scopedQuery") == null);
    try std.testing.expect(std.mem.indexOf(u8, s, "data.Repository(T)") == null);
}

test "skill_cards sqlSection mixed has both stacks and cross-stack tx warning" {
    const s = sqlSection(.mixed);
    try std.testing.expect(std.mem.indexOf(u8, s, "## SQL decision card (mixed sqlx + zent)") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "data.scopedQuery") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "QueryBuilder.apply") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "mix transactions across stacks") != null);
}

test "skill_cards agentsSqlCard switches label by stack" {
    try std.testing.expect(std.mem.indexOf(u8, agentsSqlCard(.sqlx), "**Built-in sqlx** (this scaffold)") != null);
    try std.testing.expect(std.mem.indexOf(u8, agentsSqlCard(.zent), "Zent (detected in src/)") != null);
    try std.testing.expect(std.mem.indexOf(u8, agentsSqlCard(.mixed), "mix transactions across stacks") != null);
}
