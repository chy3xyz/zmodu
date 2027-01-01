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
        \\- Schema precheck: run `zig build export-schema` before writing queries and verify column names from its output.
        \\- Typed queries: `zent.codegen.QueryOptions` + `QueryBuilder.apply` (column names must match schema); updates use `setFields` (`.field = null` writes SQL NULL).
        \\- Leases and pagination: borrow leases via `pool.leaseCtx`; `paged()` never adds ORDER BY, so always pass `order_by` with a unique tiebreaker such as `id`; apply `withPrivacyFromCtx` and `zent.scope` for tenant/privacy scope.
        \\- Raw SQL: build one `?` template with `zent.sql_statement.render` + `zent.scope`, and check it with `check_sql --preview` / `check-ai-sql.sh` (never concatenate user input).
        \\- Ownership (pick one, never mix): `deinitRows` / `deinitRow` on driver-scanned rows, `deinitRowWith(allocator, ...)` on `getOwned` rows, `AllOwned.deinit` on `AllOwned` lists, `PagedResult.deinit` on `paged()` results, or `arena.deinit` only on `*In(arena)` results (never `deinitRow`).
        \\- Single-row updates use `SaveOne()` (`!void`; 0 rows -> `error.NotFound`). Use zent `tx` with `defer tx.deinit()` and `errdefer` rollback; NEVER mix zent transactions with `data.sqlx` transactions.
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
        \\### zent sub-card
        \\- Run `zig build export-schema`; query with `zent.codegen.QueryOptions` + `QueryBuilder.apply` and update with `setFields` (`null` writes SQL NULL).
        \\- Use `pool.leaseCtx` leases; `paged()` requires `order_by` with a unique tiebreaker; apply `withPrivacyFromCtx` / `zent.scope`; raw SQL via `zent.sql_statement.render` + `zent.scope`.
        \\- Ownership: `deinitRows`/`deinitRow`, `AllOwned.deinit`, `PagedResult.deinit`, or `arena.deinit` for `*In(arena)`. Single-row update: `SaveOne()`. Never mix with `data.sqlx` transactions.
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
        \\- **Zent (detected in src/)**: `zmodu_zent` adapter (`.db = "none"` on `zmodu`); run `zig build export-schema` precheck, then `zent.codegen.QueryOptions` + `QueryBuilder.apply` / `setFields` (`null` = SQL NULL) / `pool.leaseCtx` / `paged()` with unique `order_by` tiebreaker / `withPrivacyFromCtx` / `zent.scope`; raw SQL via `zent.sql_statement.render` + `zent.scope` + `check_sql --preview`.
        \\- Ownership: `deinitRows`/`deinitRow` or `AllOwned.deinit` or `PagedResult.deinit` or `arena.deinit` for `*In(arena)`; `SaveOne()` for single-row updates. Never mix zent transactions with `data.sqlx` transactions.
        \\
        \\
        ,
        .mixed =>
        \\## SQL decision card (mixed sqlx + zent)
        \\This project uses both stacks in `src/` — choose one backend per module and NEVER share or mix transactions across stacks.
        \\- **Built-in sqlx**: `Repository(T)` / `ScopedQuery(T, exec, tenant_id)` / `SqlxBackend.withTx(ctx.sqlContext(), R, fn)`; `sql_tenant_column` on models.
        \\- **zent**: `zig build export-schema` + `zent.codegen.QueryOptions` / `QueryBuilder.apply` / `setFields` / `pool.leaseCtx` / `paged()` (unique `order_by` tiebreaker) / `withPrivacyFromCtx` / `zent.scope`; raw SQL via `zent.sql_statement.render` + `zent.scope`.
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
