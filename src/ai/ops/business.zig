//! Built-in business skills for AI Agents.
//!
//! Follows the framework's controlled-execution posture (docs/ai/AI.md):
//! - `db.query`  — read-only, parameterized SELECT only, row-capped, and
//!   tenant-scoped by the framework whenever a tenant context is present;
//! - `entity.lookup` / `entity.list` — queries against an app-registered
//!   entity whitelist (no free-form SQL; tenant-scoped when configured);
//! - every handler checks the deadline and refuses to cross tenant/user
//!   boundaries encoded in `SkillContext`.
//!
//! `db.query` takes SQL *text* from the model, and the framework cannot prove
//! what tables or rows that text reads. So with a tenant context it is
//! *refused* (`error.TenantScopeUnavailable`) rather than wrapped: an outer
//! `WHERE <tenant_col> = ?` filters on the statement's result columns, which the
//! model chooses, so a crafted alias defeats it. Tenant-scoped reads go through
//! the registered entities (`entity.lookup` / `entity.list`).

const std = @import("std");
const SqlxBackend = @import("../../data.zig").SqlxBackend;
const sqlx = @import("../../data.zig").sqlx;
const SkillRegistry = @import("../skill.zig").SkillRegistry;
const SkillContext = @import("../skill.zig").SkillContext;
const freeValue = @import("../skill.zig").freeValue;
const putJsonField = @import("../skill.zig").putJsonField;
const json_shape = @import("../json_shape.zig");

pub const max_rows: usize = 100;
pub const default_limit: usize = 20;

/// Whitelisted business entity descriptor for `entity.lookup` / `entity.list`.
/// The LLM may only reference entities registered here — never free-form
/// table names.
pub const EntitySpec = struct {
    name: []const u8,
    table: []const u8,
    pk: []const u8 = "id",
    /// Column name carrying the tenant id. When set and the SkillContext has a
    /// tenant_id, every lookup/list is automatically scoped to that tenant.
    /// When left `null` and a tenant-scoped caller invokes `entity.lookup` /
    /// `entity.list` / `entity.create` / `entity.update`, the call fails closed
    /// with `error.TenantScopeUnavailable` unless `shared_across_tenants` is
    /// explicitly set to `true`.
    tenant_column: ?[]const u8 = null,
    /// Opt-in for global reference tables (e.g. currencies, countries) that
    /// have no `tenant_column` and are intentionally readable/writable by
    /// tenant-scoped callers. Leave `false` (default) so forgetting
    /// `tenant_column` on a multi-tenant table fails closed instead of leaking
    /// cross-tenant rows.
    shared_across_tenants: bool = false,
    /// Columns the LLM may write via `entity.create` / `entity.update`
    /// (whitelist; empty = no write access). The tenant column is always
    /// forced by the framework, never accepted from the model.
    writable: []const []const u8 = &.{},
};

/// Identifier for the parts of a statement that are *not* bound with `?`
/// (table, primary key, update keys). Delegates to the framework gate
/// `sqlx.validateIdentifier` (`[A-Za-z_][A-Za-z0-9_.]*`, ≤128) instead of
/// re-deriving the rules — this local copy had already drifted weaker than
/// that gate (it accepted a leading digit and had no length cap), which is
/// exactly what a second implementation buys you. The module keeps its own
/// `error.UnsafeSqlIdentifier` name so callers are unaffected.
fn isValidIdentifier(s: []const u8) bool {
    sqlx.validateIdentifier(s) catch return false;
    return true;
}

/// Ensure parentheses are balanced and never dip below zero outside quoted
/// identifiers/strings so `sql` cannot break out of the outer
/// `SELECT * FROM (<sql>) AS _zt_tenant_scope WHERE ...` tenant wrapper.
fn hasBalancedParens(sql: []const u8) bool {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < sql.len) : (i += 1) {
        const ch = sql[i];
        if (ch == '"' or ch == '`' or ch == '\'') {
            const quote = ch;
            i += 1;
            var closed = false;
            while (i < sql.len) : (i += 1) {
                if (sql[i] == quote) {
                    if (i + 1 < sql.len and sql[i + 1] == quote) {
                        i += 1;
                        continue;
                    }
                    closed = true;
                    break;
                }
            }
            if (!closed) return false;
            continue;
        }
        if (ch == '(') {
            depth += 1;
        } else if (ch == ')') {
            if (depth == 0) return false;
            depth -= 1;
        }
    }
    return depth == 0;
}

fn jsonToValue(v: std.json.Value) error{InvalidArguments}!sqlx.Value {
    return switch (v) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .integer => |i| .{ .int = i },
        .float => |f| .{ .float = f },
        .string => |s| .{ .string = s },
        else => error.InvalidArguments,
    };
}

fn valueToJson(v: ?sqlx.Value) std.json.Value {
    return switch (v orelse .null) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .int => |i| .{ .integer = i },
        .float => |f| .{ .float = f },
        .string => |s| .{ .string = s },
    };
}

/// Convert a JSON `args` array into sqlx values (caller owns the slice).
fn readArgs(ctx: *SkillContext, v: ?std.json.Value) ![]sqlx.Value {
    const arr = if (v) |args| json_shape.array(args) catch return error.InvalidArguments else return &.{};
    const out = try ctx.allocator.alloc(sqlx.Value, arr.items.len);
    errdefer ctx.allocator.free(out);
    for (arr.items, 0..) |item, i| out[i] = try jsonToValue(item);
    return out;
}

fn rowToJson(row: *sqlx.Row, allocator: std.mem.Allocator) !std.json.Value {
    var obj = std.json.ObjectMap{};
    // ObjectMap neither copies keys nor frees them on deinit, so every key and
    // string value has to be a copy this tree owns; `putJsonField` makes that
    // copy and releases it again if the map refuses the field. The guard covers
    // the columns already placed when a later column fails, and it is disarmed
    // by the `return` below.
    errdefer freeValue(allocator, .{ .object = obj });
    for (row.columns, 0..) |col, i| {
        const v = valueToJson(row.values[i]);
        if (v == .string) {
            try putJsonField(allocator, &obj, col, .{ .string = v.string });
        } else {
            try putJsonField(allocator, &obj, col, v);
        }
    }
    return .{ .object = obj };
}

fn findEntity(entities: []const EntitySpec, name: []const u8) ?EntitySpec {
    for (entities) |e| {
        if (std.mem.eql(u8, e.name, name)) return e;
    }
    return null;
}

/// Application-declared configuration for the built-in business skills.
pub const BusinessSkillsConfig = struct {
    /// Deprecated and ignored. It used to name the column for a tenant wrapper
    /// around model-written `db.query` SQL, which could be bypassed by aliasing
    /// the column in the statement's own projection. A tenant-scoped `db.query`
    /// is now always refused (`error.TenantScopeUnavailable`); use the entity
    /// skills, whose `tenant_column` is filtered inside the statement.
    db_query_tenant_column: ?[]const u8 = null,
};

/// Register the built-in business skills (`db.query`, `entity.lookup`,
/// `entity.list`) with default configuration. `backend` must point at a
/// connected sqlx Client; `entities` is borrowed (keep it alive for the
/// registry's lifetime).
pub fn registerBusinessSkills(
    registry: *SkillRegistry,
    comptime entities: []const EntitySpec,
) !void {
    try registerBusinessSkillsWith(registry, entities, .{});
}

/// Register the built-in business skills with explicit configuration — see
/// `BusinessSkillsConfig.db_query_tenant_column`.
pub fn registerBusinessSkillsWith(
    registry: *SkillRegistry,
    comptime entities: []const EntitySpec,
    comptime config: BusinessSkillsConfig,
) !void {
    // `db_query_tenant_column` is deprecated and no longer changes behaviour;
    // the parameter stays so existing call sites keep compiling.
    _ = config;
    try registry.register(.{
        .name = "db.query",
        .action = .read,
        .description = "Run a read-only parameterized SQL SELECT against the business database. Use ? placeholders and pass values in args. Row count is capped. Not available to tenant-scoped callers (refused); use entity.lookup / entity.list for tenant data.",
        .parameters = &.{
            .{ .name = "sql", .type = .string, .description = "SELECT statement with ? placeholders (no literals, no ;)", .required = true },
            .{ .name = "args", .type = .array, .description = "Values for ? placeholders in order", .required = false },
            .{ .name = "limit", .type = .number, .description = "Max rows (default 20, cap 100)", .required = false },
        },
        .handler = struct {
            fn h(ctx: *SkillContext, args: std.json.Value) anyerror!std.json.Value {
                try ctx.checkDeadline();
                const b: *SqlxBackend = @ptrCast(@alignCast(ctx.backend_ptr orelse return error.BackendNotConfigured));
                const obj = try json_shape.object(args);
                const sql_value = obj.get("sql") orelse return error.InvalidArguments;
                const sql = std.mem.trim(u8, try json_shape.string(sql_value), " \t\r\n");
                if (sql.len < 6 or !std.ascii.eqlIgnoreCase(sql[0..6], "SELECT")) return error.ReadOnlyQueryRequired;
                try sqlx.validateSqlStatement(sql); // rejects literals/comments/`;` — forces ? args
                if (!hasBalancedParens(sql)) return error.UnsafeSqlFragment;

                // The declaration is `.number`, so `{"limit":-1}` is well-typed
                // and `@intCast(usize)` of it is a checked panic. A negative
                // limit is not a small limit.
                const limit = (json_shape.getCount(obj, "limit", max_rows) catch return error.InvalidArguments) orelse default_limit;

                const sql_args = try readArgs(ctx, obj.get("args"));
                defer ctx.allocator.free(sql_args);

                // A tenant-scoped caller cannot run model-written SQL at all. Any
                // wrapper around the statement has to reference the statement's
                // *result* columns, and the model chooses those: `SELECT 1 AS
                // tenant_id FROM other_tenant_table` satisfies the outer filter
                // while reading every tenant's rows. Refuse instead; tenant-scoped
                // reads go through `entity.lookup` / `entity.list`, which filter
                // on the registered `tenant_column` inside the statement.
                if (ctx.tenant_id != null) return error.TenantScopeUnavailable;

                var args_list = std.ArrayList(sqlx.Value).empty;
                defer args_list.deinit(ctx.allocator);
                try args_list.appendSlice(ctx.allocator, sql_args);

                var cursor = try b.client.queryCursorEx(sql, args_list.items, .{});
                defer cursor.deinit();

                var count: usize = 0;
                const rows = blk: {
                    var list = std.json.Array.init(ctx.allocator);
                    // Covers the rows already placed when a later row (or the
                    // append handing one over) fails; the `break` is the
                    // hand-over and disarms it — a guard that lived past this
                    // block would free what `out` is about to own.
                    errdefer freeValue(ctx.allocator, .{ .array = list });
                    while (try cursor.next()) |row| {
                        if (count >= limit) break;
                        const tree = try rowToJson(row, ctx.allocator);
                        // Freed only when its own append fails: the loop body
                        // ends right after the hand-over, so the guard is gone
                        // exactly when `list` takes ownership of the row.
                        errdefer freeValue(ctx.allocator, tree);
                        try list.append(tree);
                        count += 1;
                    }
                    break :blk list;
                };
                var out = std.json.ObjectMap{};
                // `out` owns every key and value placed from here; the guard is
                // disarmed by the `return` that hands the tree to the caller.
                errdefer freeValue(ctx.allocator, .{ .object = out });
                // putJsonField copies the key itself and consumes the array
                // even when the put fails — a key dupe built as the `put`
                // argument was stranded whenever the map refused the field, and
                // the whole rows tree went with it.
                try putJsonField(ctx.allocator, &out, "rows", .{ .array = rows });
                try putJsonField(ctx.allocator, &out, "count", .{ .integer = @intCast(count) });
                return .{ .object = out };
            }
        }.h,
    });

    try registry.register(.{
        .name = "entity.lookup",
        .action = .read,
        .description = "Look up one registered business entity by primary key. Returns null when not found.",
        .parameters = &.{
            .{ .name = "entity", .type = .string, .description = "Entity name from the registered whitelist", .required = true },
            .{ .name = "id", .type = .string, .description = "Primary key value", .required = true },
        },
        .handler = struct {
            fn h(ctx: *SkillContext, args: std.json.Value) anyerror!std.json.Value {
                try ctx.checkDeadline();
                const b: *SqlxBackend = @ptrCast(@alignCast(ctx.backend_ptr orelse return error.BackendNotConfigured));
                const obj = try json_shape.object(args);
                const ent_v = obj.get("entity") orelse return error.InvalidArguments;
                const id_v = obj.get("id") orelse return error.InvalidArguments;
                if (ent_v != .string or (id_v != .string and id_v != .integer)) return error.InvalidArguments;
                const spec = findEntity(entities, ent_v.string) orelse return error.UnknownEntity;
                if (!isValidIdentifier(spec.table) or !isValidIdentifier(spec.pk)) return error.UnsafeSqlIdentifier;

                var sql_buf = std.ArrayList(u8).empty;
                defer sql_buf.deinit(ctx.allocator);
                try sql_buf.appendSlice(ctx.allocator, "SELECT * FROM ");
                try sql_buf.appendSlice(ctx.allocator, spec.table);
                try sql_buf.appendSlice(ctx.allocator, " WHERE ");
                try sql_buf.appendSlice(ctx.allocator, spec.pk);
                try sql_buf.appendSlice(ctx.allocator, " = ?");

                var args_list = std.ArrayList(sqlx.Value).empty;
                defer args_list.deinit(ctx.allocator);
                try args_list.append(ctx.allocator, try jsonToValue(id_v));

                if (spec.tenant_column) |tc| {
                    if (!isValidIdentifier(tc)) return error.UnsafeSqlIdentifier;
                    if (ctx.tenant_id) |tid| {
                        try sql_buf.appendSlice(ctx.allocator, " AND ");
                        try sql_buf.appendSlice(ctx.allocator, tc);
                        try sql_buf.appendSlice(ctx.allocator, " = ?");
                        try args_list.append(ctx.allocator, .{ .int = tid });
                    }
                } else if (ctx.tenant_id != null and !spec.shared_across_tenants) {
                    return error.TenantScopeUnavailable;
                }

                var cursor = try b.client.queryCursorEx(sql_buf.items, args_list.items, .{});
                defer cursor.deinit();
                const row = (try cursor.next()) orelse return .{ .object = .{} };
                return rowToJson(row, ctx.allocator);
            }
        }.h,
    });

    try registry.register(.{
        .name = "entity.list",
        .action = .read,
        .description = "List registered business entities with optional equality filters. Row count is capped.",
        .parameters = &.{
            .{ .name = "entity", .type = .string, .description = "Entity name from the registered whitelist", .required = true },
            .{ .name = "filters", .type = .object, .description = "Column → value equality filters", .required = false },
            .{ .name = "limit", .type = .number, .description = "Max rows (default 20, cap 100)", .required = false },
        },
        .handler = struct {
            fn h(ctx: *SkillContext, args: std.json.Value) anyerror!std.json.Value {
                try ctx.checkDeadline();
                const b: *SqlxBackend = @ptrCast(@alignCast(ctx.backend_ptr orelse return error.BackendNotConfigured));
                const obj = try json_shape.object(args);
                const ent_v = obj.get("entity") orelse return error.InvalidArguments;
                if (ent_v != .string) return error.InvalidArguments;
                const spec = findEntity(entities, ent_v.string) orelse return error.UnknownEntity;
                if (!isValidIdentifier(spec.table)) return error.UnsafeSqlIdentifier;

                const limit = (json_shape.getCount(obj, "limit", max_rows) catch return error.InvalidArguments) orelse default_limit;

                var sql_buf = std.ArrayList(u8).empty;
                defer sql_buf.deinit(ctx.allocator);
                try sql_buf.appendSlice(ctx.allocator, "SELECT * FROM ");
                try sql_buf.appendSlice(ctx.allocator, spec.table);
                try sql_buf.appendSlice(ctx.allocator, " WHERE 1=1");

                var args_list = std.ArrayList(sqlx.Value).empty;
                defer args_list.deinit(ctx.allocator);

                if (obj.get("filters")) |fv| {
                    if (fv != .object) return error.InvalidArguments;
                    var it = fv.object.iterator();
                    while (it.next()) |entry| {
                        if (!isValidIdentifier(entry.key_ptr.*)) return error.UnsafeSqlIdentifier;
                        try sql_buf.appendSlice(ctx.allocator, " AND ");
                        try sql_buf.appendSlice(ctx.allocator, entry.key_ptr.*);
                        try sql_buf.appendSlice(ctx.allocator, " = ?");
                        try args_list.append(ctx.allocator, try jsonToValue(entry.value_ptr.*));
                    }
                }
                if (spec.tenant_column) |tc| {
                    if (!isValidIdentifier(tc)) return error.UnsafeSqlIdentifier;
                    if (ctx.tenant_id) |tid| {
                        try sql_buf.appendSlice(ctx.allocator, " AND ");
                        try sql_buf.appendSlice(ctx.allocator, tc);
                        try sql_buf.appendSlice(ctx.allocator, " = ?");
                        try args_list.append(ctx.allocator, .{ .int = tid });
                    }
                } else if (ctx.tenant_id != null and !spec.shared_across_tenants) {
                    return error.TenantScopeUnavailable;
                }

                var limit_buf: [16]u8 = undefined;
                const limit_str = try std.fmt.bufPrint(&limit_buf, " LIMIT {d}", .{limit});
                try sql_buf.appendSlice(ctx.allocator, limit_str);

                var cursor = try b.client.queryCursorEx(sql_buf.items, args_list.items, .{});
                defer cursor.deinit();

                var count: usize = 0;
                const rows = blk: {
                    var list = std.json.Array.init(ctx.allocator);
                    // Covers the rows already placed when a later row (or the
                    // append handing one over) fails; the `break` is the
                    // hand-over and disarms it — a guard that lived past this
                    // block would free what `out` is about to own.
                    errdefer freeValue(ctx.allocator, .{ .array = list });
                    while (try cursor.next()) |row| {
                        if (count >= limit) break;
                        const tree = try rowToJson(row, ctx.allocator);
                        // Freed only when its own append fails: the loop body
                        // ends right after the hand-over, so the guard is gone
                        // exactly when `list` takes ownership of the row.
                        errdefer freeValue(ctx.allocator, tree);
                        try list.append(tree);
                        count += 1;
                    }
                    break :blk list;
                };
                var out = std.json.ObjectMap{};
                // `out` owns every key and value placed from here; the guard is
                // disarmed by the `return` that hands the tree to the caller.
                errdefer freeValue(ctx.allocator, .{ .object = out });
                // putJsonField copies the key itself and consumes the array
                // even when the put fails — a key dupe built as the `put`
                // argument was stranded whenever the map refused the field, and
                // the whole rows tree went with it.
                try putJsonField(ctx.allocator, &out, "rows", .{ .array = rows });
                try putJsonField(ctx.allocator, &out, "count", .{ .integer = @intCast(count) });
                return .{ .object = out };
            }
        }.h,
    });
}

test "db.query runs a parameterized SELECT and caps rows" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, tenant_id INTEGER)", &.{});
    _ = try client.exec("INSERT INTO users (name, tenant_id) VALUES ('alice', 1), ('bob', 2), ('carol', 1)", &.{});

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    try registerBusinessSkills(&registry, &.{});

    // No tenant context: the statement runs as written.
    var ctx = SkillContext{ .allocator = a, .backend_ptr = &backend, .tenant_id = null };

    var args_map = std.json.ObjectMap{};
    try args_map.put(a, "sql", .{ .string = "SELECT id, name, tenant_id FROM users WHERE tenant_id = ?" });
    var args_arr = std.json.Array.init(a);
    try args_arr.append(.{ .integer = 1 });
    try args_map.put(a, "args", .{ .array = args_arr });

    const res = try registry.dispatch("db.query", &ctx, .{ .object = args_map });
    try std.testing.expectEqual(@as(i64, 2), res.object.get("count").?.integer);
    const rows = res.object.get("rows").?.array.items;
    try std.testing.expectEqualStrings("alice", rows[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("carol", rows[1].object.get("name").?.string);

    // The same statement from a tenant-scoped caller is refused outright.
    ctx.tenant_id = 1;
    try std.testing.expectError(error.TenantScopeUnavailable, registry.dispatch("db.query", &ctx, .{ .object = args_map }));
}

test "db.query refuses a negative limit and a wrong-shaped args value" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, tenant_id INTEGER)", &.{});
    _ = try client.exec("INSERT INTO users (name, tenant_id) VALUES ('alice', 1)", &.{});

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    try registerBusinessSkillsWith(&registry, &.{}, .{ .db_query_tenant_column = "tenant_id" });
    var ctx = SkillContext{ .allocator = a, .backend_ptr = &backend, .tenant_id = 1 };

    // `limit` is declared `.number`, so a negative one is well-typed all the way
    // into the handler, where `@intCast(usize)` of it is a checked panic.
    {
        const bad = try std.json.parseFromSlice(std.json.Value, a, "{\"sql\":\"SELECT id FROM users WHERE tenant_id = ?\",\"limit\":-1,\"args\":[1]}", .{});
        defer bad.deinit();
        try std.testing.expectError(error.InvalidArguments, registry.dispatch("db.query", &ctx, bad.value));
    }
    // `args` is declared `.array`: a scalar there is refused before the handler
    // reads `.array` off it.
    {
        const bad = try std.json.parseFromSlice(std.json.Value, a, "{\"sql\":\"SELECT id FROM users\",\"args\":5}", .{});
        defer bad.deinit();
        try std.testing.expectError(error.InvalidToolArgType, registry.dispatch("db.query", &ctx, bad.value));
    }
}

test "db.query refuses every tenant-scoped call, including aliased tenant columns" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, tenant_id INTEGER)", &.{});
    _ = try client.exec("INSERT INTO users (name, tenant_id) VALUES ('alice', 1), ('bob', 2), ('carol', 1)", &.{});

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    try registerBusinessSkillsWith(&registry, &.{}, .{ .db_query_tenant_column = "tenant_id" });

    // Even a statement that reads only its own tenant's rows is refused: the
    // framework cannot verify that from model-written text.
    var scoped = std.json.ObjectMap{};
    try scoped.put(a, "sql", .{ .string = "SELECT id, name, tenant_id FROM users WHERE tenant_id = 1" });
    var ctx = SkillContext{ .allocator = a, .backend_ptr = &backend, .tenant_id = 1 };
    try std.testing.expectError(error.TenantScopeUnavailable, registry.dispatch("db.query", &ctx, .{ .object = scoped }));

    // The bypass: a model-chosen alias satisfies a result-column filter while
    // the statement reads every tenant's rows. It is refused before any row is
    // read, so no tenant-2 row reaches the tenant-1 caller.
    var aliased = std.json.ObjectMap{};
    try aliased.put(a, "sql", .{ .string = "SELECT id, name, 1 AS tenant_id FROM users" });
    try std.testing.expectError(error.TenantScopeUnavailable, registry.dispatch("db.query", &ctx, .{ .object = aliased }));

    // Without a tenant context the statement runs as written, unfiltered.
    ctx.tenant_id = null;
    const res = try registry.dispatch("db.query", &ctx, .{ .object = aliased });
    try std.testing.expectEqual(@as(i64, 3), res.object.get("count").?.integer);
}

test "db.query refuses a tenant-scoped call and runs untenanted calls as written" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, tenant_id INTEGER)", &.{});
    _ = try client.exec("INSERT INTO users (name, tenant_id) VALUES ('alice', 1), ('bob', 2)", &.{});

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    try registerBusinessSkills(&registry, &.{}); // no db_query_tenant_column

    var args_map = std.json.ObjectMap{};
    try args_map.put(a, "sql", .{ .string = "SELECT id, name FROM users" });

    var ctx = SkillContext{ .allocator = a, .backend_ptr = &backend, .tenant_id = 1 };
    const err = registry.dispatch("db.query", &ctx, .{ .object = args_map }) catch |e| e;
    try std.testing.expectEqual(error.TenantScopeUnavailable, err);

    // Without a tenant context there is no boundary to enforce, so the same
    // registration still runs the statement as written.
    ctx.tenant_id = null;
    const res = try registry.dispatch("db.query", &ctx, .{ .object = args_map });
    try std.testing.expectEqual(@as(i64, 2), res.object.get("count").?.integer);
}

// `rowToJson` reads exactly a row's `columns` / `values` pair, so the scan can
// drive it with a hand-built row instead of a live cursor: every allocation
// point is a key or value copy, the map growth behind them and the string.
test "rowToJson hands back its object at every allocation point (OOM scan)" {
    const allocator = std.testing.allocator;
    const columns = [_][]const u8{ "run_id", "amount", "note" };
    const values = [_]?sqlx.Value{ .{ .string = "run-1" }, .{ .int = 7 }, .null };

    const Scan = struct {
        fn run(a: std.mem.Allocator, cols: []const []const u8, vals: []const ?sqlx.Value) !void {
            var row = sqlx.Row{ .columns = cols, .values = vals };
            const value = try rowToJson(&row, a);
            defer freeValue(a, value);
            try std.testing.expectEqualStrings("run-1", value.object.get("run_id").?.string);
            try std.testing.expectEqual(@as(i64, 7), value.object.get("amount").?.integer);
            try std.testing.expect(value.object.get("note").? == .null);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{ &columns, &values });
}

test "db.query/entity.list results are freeValue-safe (no literal keys)" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, tenant_id INTEGER)", &.{});
    _ = try client.exec("INSERT INTO users (name, tenant_id) VALUES ('alice', 1), ('bob', 2)", &.{});

    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    const entities = [_]EntitySpec{.{ .name = "user", .table = "users", .pk = "id", .tenant_column = "tenant_id" }};
    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    try registerBusinessSkillsWith(&registry, &entities, .{ .db_query_tenant_column = "tenant_id" });

    // ctx.allocator must be a real tracking allocator (not an arena) so
    // freeValue on the result exercises every key/value ownership.
    var ctx = SkillContext{ .allocator = allocator, .backend_ptr = &backend, .tenant_id = 1 };
    // db.query is refused for a tenant-scoped caller, so its row path runs untenanted.
    var untenanted = SkillContext{ .allocator = allocator, .backend_ptr = &backend, .tenant_id = null };

    var db_args = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        "{\"sql\":\"SELECT name, tenant_id FROM users WHERE tenant_id = ?\",\"args\":[1]}",
        .{},
    );
    defer db_args.deinit();
    const q = try registry.dispatch("db.query", &untenanted, db_args.value);
    defer freeValue(allocator, q);
    try std.testing.expectEqual(@as(i64, 1), q.object.get("count").?.integer);
    try std.testing.expectEqualStrings("alice", q.object.get("rows").?.array.items[0].object.get("name").?.string);

    var list_args = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        "{\"entity\":\"user\",\"filters\":{\"name\":\"alice\"}}",
        .{},
    );
    defer list_args.deinit();
    const l = try registry.dispatch("entity.list", &ctx, list_args.value);
    defer freeValue(allocator, l);
    try std.testing.expectEqual(@as(i64, 1), l.object.get("count").?.integer);
}

// The table, backend and registry are built with the test allocator before the
// scan; the failing allocator is the skill context's own, so the scan walks
// every handler-side copy: the statement text, the bound arguments,
// each row tree, the rows array behind them and the result map.
//
// Red before the fix: a row tree built as the `append` argument was stranded
// when the append failed, and the rows array (plus the `rows`/`count` key
// copies) had no owner when a later put failed.
test "db.query hands back its rows at every allocation point (OOM scan)" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, tenant_id INTEGER)", &.{});
    _ = try client.exec("INSERT INTO users (name, tenant_id) VALUES ('alice', 1), ('bob', 2), ('carol', 1)", &.{});

    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    try registerBusinessSkillsWith(&registry, &.{}, .{ .db_query_tenant_column = "tenant_id" });
    var base_ctx = SkillContext{ .allocator = allocator, .backend_ptr = &backend, .tenant_id = null };

    const Scan = struct {
        fn run(a: std.mem.Allocator, reg: *SkillRegistry, base: *SkillContext) !void {
            var ctx = base.*;
            ctx.allocator = a;
            var args = std.json.ObjectMap{};
            defer freeValue(a, .{ .object = args });
            try putJsonField(a, &args, "sql", .{ .string = "SELECT id, name, tenant_id FROM users WHERE id > ?" });
            // Bound arguments go through `readArgs`, which allocates — the
            // array is consumed by `putJsonField` even when the put fails, so
            // its guard ends at the labeled block's `break`.
            const sql_args = blk: {
                var arr = std.json.Array.init(a);
                errdefer freeValue(a, .{ .array = arr });
                try arr.append(.{ .integer = 0 });
                break :blk arr;
            };
            try putJsonField(a, &args, "args", .{ .array = sql_args });
            const res = try reg.dispatch("db.query", &ctx, .{ .object = args });
            defer freeValue(a, res);
            try std.testing.expectEqual(@as(i64, 3), res.object.get("count").?.integer);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{ &registry, &base_ctx });
}

// Same harness as the db.query scan; here the filter loop and the tenant
// predicate add their own buffer growth ahead of the row loop.
test "entity.list hands back its rows at every allocation point (OOM scan)" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, tenant_id INTEGER)", &.{});
    _ = try client.exec("INSERT INTO users (name, tenant_id) VALUES ('alice', 1), ('bob', 2)", &.{});

    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    const entities = [_]EntitySpec{.{ .name = "user", .table = "users", .pk = "id", .tenant_column = "tenant_id" }};
    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    try registerBusinessSkillsWith(&registry, &entities, .{});
    var base_ctx = SkillContext{ .allocator = allocator, .backend_ptr = &backend, .tenant_id = 1 };

    const Scan = struct {
        fn run(a: std.mem.Allocator, reg: *SkillRegistry, base: *SkillContext) !void {
            var ctx = base.*;
            ctx.allocator = a;
            var args = std.json.ObjectMap{};
            defer freeValue(a, .{ .object = args });
            try putJsonField(a, &args, "entity", .{ .string = "user" });
            // The transfer is the very next statement after the block, and
            // `putJsonField` consumes the object even when the put fails — so
            // `filters` needs no guard of its own past this point, and none may
            // outlive the put (that would free what `args` owns).
            const filters = blk: {
                var map = std.json.ObjectMap{};
                errdefer freeValue(a, .{ .object = map });
                try putJsonField(a, &map, "name", .{ .string = "alice" });
                break :blk map;
            };
            try putJsonField(a, &args, "filters", .{ .object = filters });
            const res = try reg.dispatch("entity.list", &ctx, .{ .object = args });
            defer freeValue(a, res);
            try std.testing.expectEqual(@as(i64, 1), res.object.get("count").?.integer);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{ &registry, &base_ctx });
}

test "db.query rejects non-SELECT and free-form literals" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    try registerBusinessSkills(&registry, &.{});
    var ctx = SkillContext{ .allocator = a, .backend_ptr = &backend };

    var m1 = std.json.ObjectMap{};
    try m1.put(a, "sql", .{ .string = "DELETE FROM users" });
    const e1 = registry.dispatch("db.query", &ctx, .{ .object = m1 }) catch |e| e;
    try std.testing.expectEqual(error.ReadOnlyQueryRequired, e1);

    var m2 = std.json.ObjectMap{};
    try m2.put(a, "sql", .{ .string = "SELECT * FROM users WHERE name = 'alice'" });
    const e2 = registry.dispatch("db.query", &ctx, .{ .object = m2 }) catch |e| e;
    try std.testing.expectEqual(error.UnsafeSqlFragment, e2);
}

test "entity.lookup/list are whitelisted and tenant-scoped" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, tenant_id INTEGER)", &.{});
    _ = try client.exec("INSERT INTO users (name, tenant_id) VALUES ('alice', 1), ('bob', 2)", &.{});

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    const entities = [_]EntitySpec{.{ .name = "user", .table = "users", .pk = "id", .tenant_column = "tenant_id" }};
    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    try registerBusinessSkills(&registry, &entities);

    var ctx = SkillContext{ .allocator = a, .backend_ptr = &backend, .tenant_id = 1 };

    // lookup within tenant 1 finds alice (id=1); tenant 2 cannot see her.
    var m = std.json.ObjectMap{};
    try m.put(a, "entity", .{ .string = "user" });
    try m.put(a, "id", .{ .integer = 1 });
    const found = try registry.dispatch("entity.lookup", &ctx, .{ .object = m });
    try std.testing.expectEqualStrings("alice", found.object.get("name").?.string);

    ctx.tenant_id = 2;
    const hidden = try registry.dispatch("entity.lookup", &ctx, .{ .object = m });
    try std.testing.expect(hidden.object.count() == 0);

    // Unknown entity is rejected (whitelist).
    var m2 = std.json.ObjectMap{};
    try m2.put(a, "entity", .{ .string = "orders" });
    try m2.put(a, "id", .{ .integer = 1 });
    const err = registry.dispatch("entity.lookup", &ctx, .{ .object = m2 }) catch |e| e;
    try std.testing.expectEqual(error.UnknownEntity, err);

    // list with an equality filter within tenant 1.
    ctx.tenant_id = 1;
    var lm = std.json.ObjectMap{};
    try lm.put(a, "entity", .{ .string = "user" });
    var filters = std.json.ObjectMap{};
    try filters.put(a, "name", .{ .string = "alice" });
    try lm.put(a, "filters", .{ .object = filters });
    const list = try registry.dispatch("entity.list", &ctx, .{ .object = lm });
    try std.testing.expectEqual(@as(i64, 1), list.object.get("count").?.integer);
}

test "db.query rejects parenthesis-escape tenant bypass" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, tenant_id INTEGER)", &.{});
    _ = try client.exec("INSERT INTO users (name, tenant_id) VALUES ('alice', 1), ('bob', 2)", &.{});

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    try registerBusinessSkillsWith(&registry, &.{}, .{ .db_query_tenant_column = "tenant_id" });

    var ctx = SkillContext{ .allocator = a, .backend_ptr = &backend, .tenant_id = 1 };

    // Breakout payload closes the outer `SELECT * FROM (` wrapper and UNIONs
    // an unfiltered scan of every tenant's rows.
    var bad = std.json.ObjectMap{};
    try bad.put(a, "sql", .{ .string = "SELECT id, name, tenant_id FROM users) AS _a UNION SELECT id, name, tenant_id FROM (SELECT id, name, tenant_id FROM users" });
    try std.testing.expectError(error.UnsafeSqlFragment, registry.dispatch("db.query", &ctx, .{ .object = bad }));

    // Balanced parentheses pass the syntax check, but a tenant-scoped caller is
    // refused before the statement runs.
    var ok = std.json.ObjectMap{};
    try ok.put(a, "sql", .{ .string = "SELECT id, name, tenant_id FROM users WHERE id IN (?, ?)" });
    var args_arr = std.json.Array.init(a);
    try args_arr.append(.{ .integer = 1 });
    try args_arr.append(.{ .integer = 2 });
    try ok.put(a, "args", .{ .array = args_arr });
    try std.testing.expectError(error.TenantScopeUnavailable, registry.dispatch("db.query", &ctx, .{ .object = ok }));

    // Without a tenant context the same statement runs as written.
    ctx.tenant_id = null;
    const res = try registry.dispatch("db.query", &ctx, .{ .object = ok });
    try std.testing.expectEqual(@as(i64, 2), res.object.get("count").?.integer);
    try std.testing.expectEqualStrings("alice", res.object.get("rows").?.array.items[0].object.get("name").?.string);
}

test "entity.lookup and entity.list reject unsafe tenant_column identifiers" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, tenant_id INTEGER)", &.{});

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    const entities = [_]EntitySpec{.{ .name = "user", .table = "users", .pk = "id", .tenant_column = "tenant_id OR 1=1" }};
    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    try registerBusinessSkills(&registry, &entities);

    var ctx = SkillContext{ .allocator = a, .backend_ptr = &backend, .tenant_id = 1 };

    var lookup_args = std.json.ObjectMap{};
    try lookup_args.put(a, "entity", .{ .string = "user" });
    try lookup_args.put(a, "id", .{ .integer = 1 });
    try std.testing.expectError(error.UnsafeSqlIdentifier, registry.dispatch("entity.lookup", &ctx, .{ .object = lookup_args }));

    var list_args = std.json.ObjectMap{};
    try list_args.put(a, "entity", .{ .string = "user" });
    try std.testing.expectError(error.UnsafeSqlIdentifier, registry.dispatch("entity.list", &ctx, .{ .object = list_args }));
}

test "entity.lookup and entity.list fail closed when tenant_column is omitted for a tenant-scoped caller" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE secrets (id INTEGER PRIMARY KEY, label TEXT)", &.{});
    _ = try client.exec("INSERT INTO secrets (label) VALUES ('t1-secret'), ('t2-secret')", &.{});
    _ = try client.exec("CREATE TABLE currencies (id INTEGER PRIMARY KEY, code TEXT)", &.{});
    _ = try client.exec("INSERT INTO currencies (code) VALUES ('USD'), ('EUR')", &.{});

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    const entities = [_]EntitySpec{
        // Misconfigured multi-tenant table: forgot `tenant_column`.
        .{ .name = "secret", .table = "secrets", .pk = "id" },
        // Explicit global reference table: opted in via `shared_across_tenants`.
        .{ .name = "currency", .table = "currencies", .pk = "id", .shared_across_tenants = true },
    };
    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    try registerBusinessSkills(&registry, &entities);

    var tenant_ctx = SkillContext{ .allocator = a, .backend_ptr = &backend, .tenant_id = 1 };

    // Tenant-scoped calls against an entity with no `tenant_column` must fail closed.
    var lookup_secret = std.json.ObjectMap{};
    try lookup_secret.put(a, "entity", .{ .string = "secret" });
    try lookup_secret.put(a, "id", .{ .integer = 1 });
    try std.testing.expectError(error.TenantScopeUnavailable, registry.dispatch("entity.lookup", &tenant_ctx, .{ .object = lookup_secret }));

    var list_secret = std.json.ObjectMap{};
    try list_secret.put(a, "entity", .{ .string = "secret" });
    try std.testing.expectError(error.TenantScopeUnavailable, registry.dispatch("entity.list", &tenant_ctx, .{ .object = list_secret }));

    // An entity explicitly marked `shared_across_tenants` stays readable by tenant-scoped callers.
    var lookup_currency = std.json.ObjectMap{};
    try lookup_currency.put(a, "entity", .{ .string = "currency" });
    try lookup_currency.put(a, "id", .{ .integer = 1 });
    const found = try registry.dispatch("entity.lookup", &tenant_ctx, .{ .object = lookup_currency });
    try std.testing.expectEqualStrings("USD", found.object.get("code").?.string);

    var list_currency = std.json.ObjectMap{};
    try list_currency.put(a, "entity", .{ .string = "currency" });
    const listed = try registry.dispatch("entity.list", &tenant_ctx, .{ .object = list_currency });
    try std.testing.expectEqual(@as(i64, 2), listed.object.get("count").?.integer);

    // Untenanted (admin/system) callers can still read entities without `tenant_column`.
    var admin_ctx = SkillContext{ .allocator = a, .backend_ptr = &backend, .tenant_id = null };
    const admin_row = try registry.dispatch("entity.lookup", &admin_ctx, .{ .object = lookup_secret });
    try std.testing.expectEqualStrings("t1-secret", admin_row.object.get("label").?.string);
}
