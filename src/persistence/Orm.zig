//! Unified ORM layer with comptime Backend abstraction
//!
//! This ORM is designed to be backend-agnostic. The default implementation
//! uses sqlx (src/persistence/backends/SqlxBackend.zig), but any type
//! satisfying the Backend trait can be plugged in at compile time.

const std = @import("std");
const EvalQuota = @import("../core/EvalQuota.zig");
const sqlx = @import("../sqlx/sqlx.zig");
const bulk = @import("../sqlx/Bulk.zig");
const Time = @import("../core/Time.zig");

/// Common value representation for ORM parameter binding
pub const OrmValue = union(enum) {
    null,
    int: i64,
    float: f64,
    string: []const u8,
    bool: bool,
};

/// Convert a primitive value to OrmValue
pub fn toOrmValue(v: anytype) OrmValue {
    const T = @TypeOf(v);
    return switch (@typeInfo(T)) {
        .int, .comptime_int => .{ .int = @intCast(v) },
        .float, .comptime_float => .{ .float = v },
        .bool => .{ .bool = v },
        .optional => {
            if (v) |payload| {
                return toOrmValue(payload);
            }
            return .null;
        },
        else => blk: {
            if (T == []const u8 or T == []u8 or T == [:0]const u8) {
                break :blk .{ .string = v };
            }
            @compileError("Unsupported ORM value type: " ++ @typeName(T));
        },
    };
}

fn assertBackend(comptime B: type) void {
    if (!@hasField(B, "allocator")) @compileError("Backend must have 'allocator' field");
    if (!@hasDecl(B, "Value")) @compileError("Backend must declare Value type");
    if (!@hasDecl(B, "ExecResult")) @compileError("Backend must declare ExecResult type");
    if (!@hasDecl(B, "Tx")) @compileError("Backend must declare Tx type");
    if (!@hasDecl(B, "queryRow")) @compileError("Backend must declare queryRow");
    if (!@hasDecl(B, "queryRows")) @compileError("Backend must declare queryRows");
    if (!@hasDecl(B, "exec")) @compileError("Backend must declare exec");
    if (!@hasDecl(B, "beginTx")) @compileError("Backend must declare beginTx");
    if (!@hasDecl(B, "commitTx")) @compileError("Backend must declare commitTx");
    if (!@hasDecl(B, "rollbackTx")) @compileError("Backend must declare rollbackTx");
    if (!@hasDecl(B, "execTx")) @compileError("Backend must declare execTx");
    if (!@hasDecl(B, "queryRowTx")) @compileError("Backend must declare queryRowTx");
    if (!@hasDecl(B, "queryRowsTx")) @compileError("Backend must declare queryRowsTx");
    if (!@hasDecl(B, "fromOrmValue")) @compileError("Backend must declare fromOrmValue");
}

fn snakeCase(comptime name: []const u8) []const u8 {
    const idx = std.mem.lastIndexOf(u8, name, ".") orelse return name;
    return name[idx + 1 ..];
}

/// Convert camelCase to snake_case at comptime.
/// e.g. "userName" → "user_name", "deptId" → "dept_id", "id" → "id"
pub fn camelToSnake(comptime input: []const u8) []const u8 {
    @setEvalBranchQuota(2000);
    var buf: [256]u8 = @splat(0);
    var idx: usize = 0;
    for (input) |c| {
        if (c >= 'A' and c <= 'Z') {
            buf[idx] = '_';
            idx += 1;
            buf[idx] = c + ('a' - 'A');
        } else {
            buf[idx] = c;
        }
        idx += 1;
    }
    const out: [idx]u8 = buf[0..idx].*;
    return out[0..];
}

/// Convert snake_case to camelCase at comptime.
/// e.g. "tenant_id" → "tenantId", "app_id" → "appId", "id" → "id"
pub fn snakeToCamel(comptime input: []const u8) []const u8 {
    @setEvalBranchQuota(2000);
    var buf: [256]u8 = @splat(0);
    var idx: usize = 0;
    var upper_next = false;
    for (input) |c| {
        if (c == '_') {
            upper_next = true;
        } else if (upper_next) {
            buf[idx] = if (c >= 'a' and c <= 'z') c - ('a' - 'A') else c;
            idx += 1;
            upper_next = false;
        } else {
            buf[idx] = c;
            idx += 1;
        }
    }
    const out: [idx]u8 = buf[0..idx].*;
    return out[0..];
}

fn isReservedSqlIdent(name: []const u8) bool {
    // Innermost quota wins: a 12-column tenant model quotes every identifier
    // through this loop, which blows Zig's default 1000-branch budget.
    @setEvalBranchQuota(20_000);
    const reserved = [_][]const u8{
        "order",  "group",   "user",    "table",   "index",      "select",     "from",   "where",
        "check",  "default", "primary", "foreign", "references", "constraint", "unique", "limit",
        "offset", "join",    "left",    "right",   "inner",      "outer",      "into",   "values",
        "set",    "by",      "having",  "union",   "all",        "distinct",   "null",
    };
    for (reserved) |word| {
        if (std.ascii.eqlIgnoreCase(name, word)) return true;
    }
    return false;
}

fn comptimeSqlIdent(comptime name: []const u8) []const u8 {
    if (name.len >= 2 and ((name[0] == '"' and name[name.len - 1] == '"') or (name[0] == '`' and name[name.len - 1] == '`'))) return name;
    if (!isReservedSqlIdent(name)) return name;
    return "\"" ++ name ++ "\"";
}

fn appendSqlIdent(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, name: []const u8) !void {
    if (!isReservedSqlIdent(name)) {
        try buf.appendSlice(allocator, name);
        return;
    }
    try buf.append(allocator, '"');
    try buf.appendSlice(allocator, name);
    try buf.append(allocator, '"');
}

fn runtimeSqlIdent(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    if (!isReservedSqlIdent(name)) return allocator.dupe(u8, name);
    return allocator.print("\"{s}\"", .{name});
}

/// Check if the model type has sql_column_style = .camelCase
fn isCamelCaseModel(comptime T: type) bool {
    return @hasDecl(T, "sql_column_style") and T.sql_column_style == .camelCase;
}

/// Model metadata extracted at compile time from a struct
pub fn Model(comptime T: type) type {
    const info = @typeInfo(T);
    if (info != .@"struct") @compileError("Model only supports structs");
    const camel = comptime isCamelCaseModel(T);

    return struct {
        /// Explicit SQL table name (snake_case). When present on `T`, used instead of the type name.
        /// zmodu-generated models set this to match `CREATE TABLE` names.
        pub const table_name = if (@hasDecl(T, "sql_table_name"))
            T.sql_table_name
        else blk: {
            const raw = snakeCase(@typeName(T));
            break :blk raw;
        };

        /// Whether this model uses camelCase fields (mapped to snake_case columns)
        pub const camel_case = camel;

        /// Tenant column this model opted into, or `null` when the model did
        /// not declare `sql_tenant_column` (the default — an absent decl keeps
        /// every pre-existing model byte-for-byte unaffected).
        ///
        /// When set, every unscoped `Repository(T)` method is a compile error
        /// and only the `*ForTenant` / `*Unscoped` names are callable.
        pub const tenant_column: ?[]const u8 = blk: {
            if (!@hasDecl(T, "sql_tenant_column")) break :blk null;
            const declared: ?[]const u8 = T.sql_tenant_column;
            if (declared) |col| {
                // `col` is a SQL column; on camelCase models the struct field
                // is the camelCase spelling of it.
                const field = if (camel) snakeToCamel(col) else col;
                if (!@hasField(T, field)) {
                    @compileError("model '" ++ @typeName(T) ++ "' declares `sql_tenant_column = \"" ++ col ++ "\"` but has no field '" ++ field ++ "' — add the field or drop the decl");
                }
            }
            break :blk declared;
        };

        pub const primary_key = blk: {
            if (@hasDecl(T, "sql_primary_key")) {
                const declared: []const u8 = T.sql_primary_key;
                if (camel and !@hasField(T, declared) and @hasField(T, snakeToCamel(declared))) {
                    break :blk snakeToCamel(declared);
                }
                break :blk declared;
            }
            for (info.@"struct".field_names) |fname| {
                if (std.mem.eql(u8, fname, "id")) break :blk "id";
            }
            for (info.@"struct".field_names) |fname| {
                if (fname.len > 3 and std.mem.endsWith(u8, fname, "_id")) break :blk fname;
            }
            break :blk info.@"struct".field_names[0];
        };

        /// SQL column name for the primary key (snake_case for camelCase models).
        /// Always use this when constructing SQL; use `primary_key` for `@field`.
        pub const primary_key_column = if (camel) camelToSnake(primary_key) else primary_key;

        /// Struct field names (camelCase if model uses camelCase, otherwise snake_case)
        pub const fields = blk: {
            var names: []const []const u8 = &[_][]const u8{};
            for (info.@"struct".field_names) |fname| {
                names = names ++ .{fname};
            }
            break :blk names;
        };

        /// SQL column names (always snake_case for camelCase models, otherwise same as fields)
        pub const sql_columns = if (camel) blk: {
            var names: []const []const u8 = &[_][]const u8{};
            for (info.@"struct".field_names) |fname| {
                names = names ++ .{camelToSnake(fname)};
            }
            break :blk names;
        } else fields;
    };
}

fn fieldToBackendValue(comptime B: type, value: anytype) B.Value {
    return B.fromOrmValue(toOrmValue(value));
}

fn structToBackendArgs(comptime B: type, comptime T: type, allocator: std.mem.Allocator, entity: T) ![]B.Value {
    const info = @typeInfo(T).@"struct";
    const args = try allocator.alloc(B.Value, info.field_names.len);
    errdefer allocator.free(args);
    inline for (info.field_names, 0..) |fname, i| {
        args[i] = fieldToBackendValue(B, @field(entity, fname));
    }
    return args;
}

fn structToBackendArgsWithId(comptime B: type, comptime T: type, allocator: std.mem.Allocator, entity: T, comptime pk: []const u8) ![]B.Value {
    const info = @typeInfo(T).@"struct";
    const args = try allocator.alloc(B.Value, info.field_names.len);
    errdefer allocator.free(args);
    var idx: usize = 0;
    inline for (info.field_names) |fname| {
        const is_pk = comptime std.mem.eql(u8, fname, pk);
        if (!is_pk) {
            args[idx] = fieldToBackendValue(B, @field(entity, fname));
            idx += 1;
        }
    }
    args[idx] = fieldToBackendValue(B, @field(entity, pk));
    idx += 1;
    return args;
}

// ==================== SQL Builders ====================
// For camelCase models, sql_cols are snake_case (actual DB columns), fields are camelCase.
// SELECT uses "sql_col AS field" so Row.scan matches struct field names.

fn comptimeColumnList(comptime sql_cols: []const []const u8, comptime fields: []const []const u8, comptime camel: bool) []const u8 {
    comptime {
        @setEvalBranchQuota(20_000 + sql_cols.len * 2_000);
        var result: []const u8 = "";
        for (sql_cols, 0..) |col, i| {
            if (i > 0) result = result ++ ", ";
            result = result ++ comptimeSqlIdent(col);
            if (camel and !std.mem.eql(u8, col, fields[i])) {
                result = result ++ " AS \"" ++ fields[i] ++ "\"";
            }
        }
        return result;
    }
}

fn comptimeSelectById(
    comptime table: []const u8,
    comptime sql_cols: []const []const u8,
    comptime fields: []const []const u8,
    comptime pk: []const u8,
    comptime camel: bool,
    comptime soft_delete: bool,
) []const u8 {
    return "SELECT " ++ comptimeColumnList(sql_cols, fields, camel) ++ " FROM " ++ comptimeSqlIdent(table) ++ " WHERE " ++ comptimeSqlIdent(pk) ++ " = ?" ++ (if (soft_delete) " AND deleted = 0" else "");
}

fn comptimeSelectAll(
    comptime table: []const u8,
    comptime sql_cols: []const []const u8,
    comptime fields: []const []const u8,
    comptime camel: bool,
    comptime soft_delete: bool,
) []const u8 {
    return "SELECT " ++ comptimeColumnList(sql_cols, fields, camel) ++ " FROM " ++ comptimeSqlIdent(table) ++ (if (soft_delete) " WHERE deleted = 0" else "");
}

fn comptimeSelectAllForTenant(
    comptime table: []const u8,
    comptime sql_cols: []const []const u8,
    comptime fields: []const []const u8,
    comptime camel: bool,
    comptime col: []const u8,
    comptime soft_delete: bool,
) []const u8 {
    return "SELECT " ++ comptimeColumnList(sql_cols, fields, camel) ++ " FROM " ++ comptimeSqlIdent(table) ++ " WHERE " ++ comptimeSqlIdent(col) ++ " = ?" ++ (if (soft_delete) " AND deleted = 0" else "");
}

fn comptimeCount(comptime table: []const u8, comptime soft_delete: bool) []const u8 {
    return "SELECT COUNT(*) AS count FROM " ++ comptimeSqlIdent(table) ++ (if (soft_delete) " WHERE deleted = 0" else "");
}

fn comptimeSelectPage(
    comptime table: []const u8,
    comptime sql_cols: []const []const u8,
    comptime fields: []const []const u8,
    comptime camel: bool,
    comptime soft_delete: bool,
) []const u8 {
    return "SELECT " ++ comptimeColumnList(sql_cols, fields, camel) ++ " FROM " ++ comptimeSqlIdent(table) ++ (if (soft_delete) " WHERE deleted = 0" else "") ++ " LIMIT ? OFFSET ?";
}

fn comptimeSelectPageForTenant(
    comptime table: []const u8,
    comptime sql_cols: []const []const u8,
    comptime fields: []const []const u8,
    comptime camel: bool,
    comptime col: []const u8,
    comptime soft_delete: bool,
) []const u8 {
    return "SELECT " ++ comptimeColumnList(sql_cols, fields, camel) ++ " FROM " ++ comptimeSqlIdent(table) ++ " WHERE " ++ comptimeSqlIdent(col) ++ " = ?" ++ (if (soft_delete) " AND deleted = 0" else "") ++ " LIMIT ? OFFSET ?";
}

fn comptimeCountForTenant(comptime table: []const u8, comptime col: []const u8, comptime soft_delete: bool) []const u8 {
    return "SELECT COUNT(*) AS count FROM " ++ comptimeSqlIdent(table) ++ " WHERE " ++ comptimeSqlIdent(col) ++ " = ?" ++ (if (soft_delete) " AND deleted = 0" else "");
}

/// Tenant-scoped repository methods filter by `col` (a SQL column name, e.g.
/// `"tenant_id"` / `"app_id"`); fail at compile time when the model lacks the
/// tenant field instead of silently skipping the filter. `camel` models map
/// camelCase fields to snake_case columns, so the field name is derived.
fn comptimeRequireTenantField(comptime T: type, comptime col: []const u8, comptime camel: bool) void {
    const field = if (camel) snakeToCamel(col) else col;
    if (!@hasField(T, field)) {
        @compileError("tenant-scoped repository method called for model without field '" ++ field ++ "' (column '" ++ col ++ "') — add the tenant column to the model or use the non-tenant variant");
    }
}

/// Human-readable reason a name is unavailable, plus the two ways out.
/// Split out so the wording is testable and so every guard says the same thing.
fn tenantScopeMessage(
    comptime model_name: []const u8,
    comptime col: []const u8,
    comptime method: []const u8,
    comptime scoped_alt: []const u8,
) []const u8 {
    const why = "model '" ++ model_name ++ "' declares `sql_tenant_column = \"" ++ col ++
        "\"`, so an unscoped `" ++ method ++ "` would read/write rows belonging to every tenant. ";
    if (scoped_alt.len == 0) {
        return why ++ "There is no tenant-scoped counterpart for this write (the tenant column rides on the row itself, so no SQL predicate can check it): validate it against the caller's tenant, then call `" ++ method ++ "Unscoped` to make that choice explicit.";
    }
    return why ++ "Use `" ++ scoped_alt ++ "` for the tenant-scoped call, or `" ++ method ++
        "Unscoped` when cross-tenant access is intentional (admin / audit / export).";
}

/// Fail the build when an unscoped repository method is called on a model that
/// opted into tenant isolation via `sql_tenant_column`. The error trace's next
/// frame is the call site, so the message names the method and its two exits
/// rather than the guard.
///
/// Models without the decl short-circuit on `orelse return`, so this costs
/// nothing and changes nothing for every pre-existing consumer.
fn comptimeGuardTenantScope(comptime T: type, comptime method: []const u8, comptime scoped_alt: []const u8) void {
    const col = Model(T).tenant_column orelse return;
    @compileError(tenantScopeMessage(@typeName(T), col, method, scoped_alt));
}

/// Offset just past a leading `WHERE` keyword (case-insensitive, and only when
/// a token boundary follows so a column named `where_clause` is not mistaken for
/// it), or `null` when the clause does not open with one.
fn skipLeadingWhere(where_sql: []const u8) ?usize {
    var i: usize = 0;
    while (i < where_sql.len and std.ascii.isWhitespace(where_sql[i])) i += 1;
    const kw = "WHERE";
    if (where_sql.len - i < kw.len) return null;
    if (!std.ascii.eqlIgnoreCase(where_sql[i .. i + kw.len], kw)) return null;
    const after = i + kw.len;
    if (after == where_sql.len) return after; // bare "WHERE"
    if (!std.ascii.isWhitespace(where_sql[after]) and where_sql[after] != '(') return null;
    return after;
}

/// The predicate inside a caller's `where_sql` ("WHERE …", possibly empty),
/// with the `WHERE` keyword removed. Empty when there is no predicate at all.
fn wherePredicate(where_sql: []const u8) []const u8 {
    const start = skipLeadingWhere(where_sql) orelse 0;
    return std.mem.trim(u8, where_sql[start..], " \t\n\r");
}

/// Build `WHERE {col} = ?` (no caller predicate) or
/// `WHERE ({predicate}) AND {col} = ?`.
///
/// The caller's predicate is **parenthesised** before `AND {col} = ?` is
/// appended. `AND` binds tighter than `OR`, so without the parentheses a
/// caller-side `OR` (e.g. `WHERE owner_id = ? OR is_public = 1`) would leave the
/// tenant predicate attached to its last branch only —
/// `owner_id = ? OR (is_public = 1 AND tenant_id = ?)` — and the row would come
/// back for the other tenant through the first branch. Wrapping makes the
/// appended `AND` apply to the whole predicate; the parentheses are the caller's
/// own if it already wrote them, and nesting them again is still valid on every
/// dialect. Caller owns the returned slice.
fn tenantClause(allocator: std.mem.Allocator, comptime col: []const u8, where_sql: []const u8) ![]const u8 {
    const quoted = comptime comptimeSqlIdent(col);
    const predicate = wherePredicate(where_sql);
    if (predicate.len == 0) {
        return allocator.print("WHERE {s} = ?", .{quoted});
    }
    return allocator.print("WHERE ({s}) AND {s} = ?", .{ predicate, quoted });
}

/// Runtime WHERE fragment for filtered reads: caller's `where_sql` plus
/// soft-delete. Returns an owned slice when the model has a `deleted` field
/// (caller frees); otherwise returns `where_sql` borrowed (no free).
/// Parenthesised for the same reason as `tenantClause`: `AND deleted = 0`
/// must bind to the whole caller predicate, not to its last `OR` branch.
fn effectiveWhere(allocator: std.mem.Allocator, comptime T: type, where_sql: []const u8) ![]const u8 {
    if (!@hasField(T, "deleted")) return where_sql;
    const predicate = wherePredicate(where_sql);
    if (predicate.len == 0) return try allocator.dupe(u8, "WHERE deleted = 0");
    return try allocator.print("WHERE ({s}) AND deleted = 0", .{predicate});
}

fn isCreateTimeField(comptime fname: []const u8) bool {
    return std.mem.eql(u8, fname, "create_time") or std.mem.eql(u8, fname, "createTime");
}

fn isUpdateTimeField(comptime fname: []const u8) bool {
    return std.mem.eql(u8, fname, "update_time") or std.mem.eql(u8, fname, "updateTime");
}

fn comptimeSkipInsertField(comptime fname: []const u8, comptime auto_ts: bool) bool {
    return std.mem.eql(u8, fname, "id") or
        std.mem.eql(u8, fname, "creator") or
        std.mem.eql(u8, fname, "updater") or
        std.mem.eql(u8, fname, "deleted") or
        ((isCreateTimeField(fname) or isUpdateTimeField(fname)) and !auto_ts);
}

fn backendNowSeconds(backend: anytype) i64 {
    const B = @TypeOf(backend);
    if (comptime @hasDecl(B, "nowSeconds")) {
        return backend.nowSeconds();
    }
    return Time.monotonicNowSeconds();
}

const CountRow = struct { count: i64 };

fn safeCount(row: ?CountRow) usize {
    const r = row orelse return 0;
    if (r.count <= 0) return 0;
    return @intCast(r.count);
}

fn safePageLimitOffset(page: usize, size: usize) !struct { limit: i64, offset: i64 } {
    const limit = std.math.cast(i64, size) orelse return error.InvalidInput;
    const raw_offset = if (page > 0)
        std.math.mul(usize, page - 1, size) catch return error.InvalidInput
    else
        0;
    const offset = std.math.cast(i64, raw_offset) orelse return error.InvalidInput;
    return .{ .limit = limit, .offset = offset };
}

fn modelPrimaryKeyField(comptime T: type) []const u8 {
    const camel = isCamelCaseModel(T);
    if (@hasDecl(T, "sql_primary_key")) {
        const declared: []const u8 = T.sql_primary_key;
        if (camel and !@hasField(T, declared) and @hasField(T, snakeToCamel(declared))) {
            return snakeToCamel(declared);
        }
        return declared;
    }
    if (@hasField(T, "id")) return "id";
    return "id";
}

fn pgReturningId(comptime pk_column: []const u8) []const u8 {
    if (std.mem.eql(u8, pk_column, "id")) return " RETURNING id";
    return " RETURNING " ++ comptimeSqlIdent(pk_column) ++ " AS id";
}

fn pkFieldIsInt(comptime T: type) bool {
    const pk = modelPrimaryKeyField(T);
    if (!@hasField(T, pk)) return false;
    const F = @TypeOf(@field(@as(T, undefined), pk));
    return switch (@typeInfo(F)) {
        .int => true,
        .optional => @typeInfo(@typeInfo(F).optional.child) == .int,
        else => false,
    };
}

fn assignInsertedId(comptime T: type, e: *T, id: i64) void {
    const pk = comptime modelPrimaryKeyField(T);
    if (!@hasField(T, pk)) return;
    const IdT = @TypeOf(@field(e.*, pk));
    if (@typeInfo(IdT) == .optional) {
        const Child = @typeInfo(IdT).optional.child;
        if (@typeInfo(Child) == .int) {
            if (std.math.cast(Child, id)) |casted| @field(e.*, pk) = casted;
        }
    } else if (@typeInfo(IdT) == .int) {
        if (std.math.cast(IdT, id)) |casted| @field(e.*, pk) = casted;
    }
}

/// Whether a struct field's type is optional (`?T`). Compile-time only — the
/// undefined operand is never evaluated.
fn isNullableField(comptime T: type, comptime fname: []const u8) bool {
    const F = @TypeOf(@field(@as(T, undefined), fname));
    return @typeInfo(F) == .optional;
}

fn comptimeInsertArgCount(comptime fields: []const []const u8, comptime auto_ts: bool) usize {
    @setEvalBranchQuota(EvalQuota.forUnits(fields.len));
    comptime {
        var n: usize = 0;
        for (fields) |fname| {
            if (!comptimeSkipInsertField(fname, auto_ts)) n += 1;
        }
        return n;
    }
}

fn comptimeInsertArgCountUpsert(comptime fields: []const []const u8) usize {
    @setEvalBranchQuota(100_000);
    comptime {
        var n: usize = 0;
        for (fields) |fname| {
            if (!comptimeSkipUpsertField(fname)) n += 1;
        }
        return n;
    }
}

/// SQL columns actually written by INSERT (field order preserved, skipping
/// generated/audit fields like id/create_time).
fn comptimeInsertColumns(
    comptime sql_cols: []const []const u8,
    comptime fields: []const []const u8,
    comptime auto_ts: bool,
) []const []const u8 {
    comptime {
        var result: []const []const u8 = &.{};
        for (fields, 0..) |fname, i| {
            if (comptimeSkipInsertField(fname, auto_ts)) continue;
            result = result ++ &[_][]const u8{sql_cols[i]};
        }
        return result;
    }
}

/// Upsert writes the conflict key too (id), so ON CONFLICT can match; only
/// audit columns (create_time/update_time/creator/updater/deleted) are
/// skipped.
fn comptimeSkipUpsertField(comptime fname: []const u8) bool {
    return isCreateTimeField(fname) or
        isUpdateTimeField(fname) or
        std.mem.eql(u8, fname, "creator") or
        std.mem.eql(u8, fname, "updater") or
        std.mem.eql(u8, fname, "deleted");
}

fn comptimeUpsertColumns(
    comptime sql_cols: []const []const u8,
    comptime fields: []const []const u8,
) []const []const u8 {
    comptime {
        var result: []const []const u8 = &.{};
        for (fields, 0..) |fname, i| {
            if (comptimeSkipUpsertField(fname)) continue;
            result = result ++ &[_][]const u8{sql_cols[i]};
        }
        return result;
    }
}

fn comptimeInsert(
    comptime table: []const u8,
    comptime sql_cols: []const []const u8,
    comptime fields: []const []const u8,
    comptime auto_ts: bool,
) []const u8 {
    comptime {
        var cols: []const u8 = "";
        var placeholders: []const u8 = "";
        var first = true;
        for (fields, 0..) |fname, i| {
            if (comptimeSkipInsertField(fname, auto_ts)) continue;
            if (!first) {
                cols = cols ++ ", ";
                placeholders = placeholders ++ ", ";
            }
            first = false;
            cols = cols ++ comptimeSqlIdent(sql_cols[i]);
            placeholders = placeholders ++ "?";
        }
        if (first) return "INSERT INTO " ++ comptimeSqlIdent(table) ++ " DEFAULT VALUES";
        return "INSERT INTO " ++ comptimeSqlIdent(table) ++ " (" ++ cols ++ ") VALUES (" ++ placeholders ++ ")";
    }
}

fn comptimeUpdate(
    comptime table: []const u8,
    comptime sql_cols: []const []const u8,
    comptime pk: []const u8,
) []const u8 {
    comptime {
        var set_clause: []const u8 = "";
        var first = true;
        for (sql_cols) |col| {
            if (std.mem.eql(u8, col, pk)) continue;
            if (!first) set_clause = set_clause ++ ", ";
            first = false;
            set_clause = set_clause ++ comptimeSqlIdent(col) ++ " = ?";
        }
        return "UPDATE " ++ comptimeSqlIdent(table) ++ " SET " ++ set_clause ++ " WHERE " ++ comptimeSqlIdent(pk) ++ " = ?";
    }
}

fn comptimeDelete(comptime table: []const u8, comptime pk: []const u8) []const u8 {
    return "DELETE FROM " ++ comptimeSqlIdent(table) ++ " WHERE " ++ comptimeSqlIdent(pk) ++ " = ?";
}

fn appendColumnList(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, sql_cols: []const []const u8, fields: []const []const u8, camel: bool) !void {
    for (sql_cols, 0..) |col, i| {
        if (i > 0) try buf.appendSlice(allocator, ", ");
        try appendSqlIdent(buf, allocator, col);
        if (camel and !std.mem.eql(u8, col, fields[i])) {
            try buf.appendSlice(allocator, " AS \"");
            try buf.appendSlice(allocator, fields[i]);
            try buf.appendSlice(allocator, "\"");
        }
    }
}

fn buildSelectById(allocator: std.mem.Allocator, table: []const u8, sql_cols: []const []const u8, fields: []const []const u8, pk: []const u8, camel: bool) ![]u8 {
    var buf: std.ArrayList(u8) = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, "SELECT ");
    try appendColumnList(&buf, allocator, sql_cols, fields, camel);
    try buf.appendSlice(allocator, " FROM ");
    try appendSqlIdent(&buf, allocator, table);
    try buf.appendSlice(allocator, " WHERE ");
    try appendSqlIdent(&buf, allocator, pk);
    try buf.appendSlice(allocator, " = ?");
    return allocator.dupe(u8, buf.items);
}

fn buildSelectAll(allocator: std.mem.Allocator, table: []const u8, sql_cols: []const []const u8, fields: []const []const u8, camel: bool) ![]u8 {
    var buf: std.ArrayList(u8) = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, "SELECT ");
    try appendColumnList(&buf, allocator, sql_cols, fields, camel);
    try buf.appendSlice(allocator, " FROM ");
    try appendSqlIdent(&buf, allocator, table);
    return allocator.dupe(u8, buf.items);
}

fn buildInsert(allocator: std.mem.Allocator, table: []const u8, sql_cols: []const []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, "INSERT INTO ");
    try appendSqlIdent(&buf, allocator, table);
    try buf.appendSlice(allocator, " (");
    for (sql_cols, 0..) |col, i| {
        if (i > 0) try buf.appendSlice(allocator, ", ");
        try appendSqlIdent(&buf, allocator, col);
    }
    try buf.appendSlice(allocator, ") VALUES (");
    for (0..sql_cols.len) |i| {
        if (i > 0) try buf.appendSlice(allocator, ", ");
        try buf.appendSlice(allocator, "?");
    }
    try buf.appendSlice(allocator, ")");
    return allocator.dupe(u8, buf.items);
}

fn buildUpdate(allocator: std.mem.Allocator, table: []const u8, sql_cols: []const []const u8, pk: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, "UPDATE ");
    try appendSqlIdent(&buf, allocator, table);
    try buf.appendSlice(allocator, " SET ");
    var first = true;
    for (sql_cols) |col| {
        if (std.mem.eql(u8, col, pk)) continue;
        if (!first) try buf.appendSlice(allocator, ", ");
        first = false;
        try appendSqlIdent(&buf, allocator, col);
        try buf.appendSlice(allocator, " = ?");
    }
    try buf.appendSlice(allocator, " WHERE ");
    try appendSqlIdent(&buf, allocator, pk);
    try buf.appendSlice(allocator, " = ?");
    return allocator.dupe(u8, buf.items);
}

fn buildSelectPage(allocator: std.mem.Allocator, table: []const u8, sql_cols: []const []const u8, fields: []const []const u8, page: usize, size: usize, camel: bool) ![]u8 {
    var buf: std.ArrayList(u8) = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, "SELECT ");
    try appendColumnList(&buf, allocator, sql_cols, fields, camel);
    const offset = if (page > 0) (page - 1) * size else 0;
    try buf.appendSlice(allocator, " FROM ");
    try appendSqlIdent(&buf, allocator, table);
    try buf.print(allocator, " LIMIT {d} OFFSET {d}", .{ size, offset });
    return allocator.dupe(u8, buf.items);
}

fn buildCount(allocator: std.mem.Allocator, table: []const u8) ![]u8 {
    const quoted = try runtimeSqlIdent(allocator, table);
    defer allocator.free(quoted);
    return allocator.print("SELECT COUNT(*) as count FROM {s}", .{quoted});
}

fn buildDelete(allocator: std.mem.Allocator, table: []const u8, pk: []const u8) ![]u8 {
    const quoted_table = try runtimeSqlIdent(allocator, table);
    defer allocator.free(quoted_table);
    const quoted_pk = try runtimeSqlIdent(allocator, pk);
    defer allocator.free(quoted_pk);
    return allocator.print("DELETE FROM {s} WHERE {s} = ?", .{ quoted_table, quoted_pk });
}

// ==================== Pagination ====================

pub fn PageResult(comptime T: type) type {
    return struct {
        items: []T,
        page: usize,
        size: usize,
        total: usize,
        total_page: usize,
        /// When set, owns string data (and items slice) via QueryResult arena transfer.
        /// Skips JSON serialization (contains comptime-only Allocator).
        arena: ?std.heap.ArenaAllocator = null,

        /// Returns true if there is a previous page.
        pub fn hasPrevious(self: *const @This()) bool {
            return self.page > 1;
        }

        /// Returns true if there is a next page.
        pub fn hasNext(self: *const @This()) bool {
            return self.page < self.total_page;
        }

        /// Custom JSON serialization: skips the internal `arena` field
        /// (which holds a comptime-only std.mem.Allocator) so `jsonStruct`
        /// works under Zig 0.17's stricter comptime checks.
        pub fn jsonStringify(self: *const @This(), jws: anytype) !void {
            try jws.beginObject();
            try jws.objectField("items");
            try jws.write(self.items);
            try jws.objectField("page");
            try jws.write(self.page);
            try jws.objectField("size");
            try jws.write(self.size);
            try jws.objectField("total");
            try jws.write(self.total);
            try jws.objectField("total_page");
            try jws.write(self.total_page);
            try jws.endObject();
        }

        /// Free owned memory (arena preferred; else per-string freeScanned).
        ///
        /// Prefer `deinitArena()` when the result came from `findPage` /
        /// `findAll` / any `queryRowsOwned` path: those return an arena captured
        /// from the **client** allocator, so there is no allocator for the caller
        /// to get wrong. Passing a different one here is a misuse — the arena
        /// still frees through its own backing allocator, so the argument is
        /// silently ignored on the arena path and only bites on the slice path.
        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            if (self.arena) |*a| {
                a.deinit();
                self.arena = null;
                self.items = &.{};
                return;
            }
            for (self.items) |item| sqlx.freeScanned(allocator, T, item);
            allocator.free(self.items);
            self.items = &.{};
        }

        /// Free an arena-backed PageResult without taking an allocator.
        /// The arena's backing allocator — captured at scan time — releases its
        /// buffer, so the caller cannot confuse the free path.
        ///
        /// Calling this on a slice-backed result (arena == null) is a bug:
        /// per-row strings would leak. Debug-panic to surface it loudly rather
        /// than silently leak.
        pub fn deinitArena(self: *@This()) void {
            if (self.arena) |*a| {
                a.deinit();
                self.arena = null;
                self.items = &.{};
                return;
            }
            @panic("deinitArena called on a slice-backed PageResult (arena == null); " ++ "use deinit(allocator) for the slice path");
        }
    };
}

/// Transaction wrapper exposed to user callbacks
pub fn Tx(comptime B: type) type {
    return struct {
        backend: *B,
        tx: *B.Tx,

        pub fn exec(self: @This(), sql: []const u8, args: []const B.Value) !B.ExecResult {
            return self.backend.execTx(self.tx, sql, args);
        }

        pub fn queryRow(self: @This(), comptime T: type, sql: []const u8, args: []const B.Value) !?T {
            return self.backend.queryRowTx(self.tx, T, sql, args);
        }

        pub fn queryRows(self: @This(), comptime T: type, sql: []const u8, args: []const B.Value) !sqlx.QueryResult(T) {
            return self.backend.queryRowsTx(self.tx, T, sql, args);
        }

        /// Transactional tenant-scoped delete: `DELETE FROM {t} WHERE pk = ?
        /// AND {col} = ?`. Returns rows affected — 0 when the row belongs to
        /// another tenant (guarded no-op). `col` is the SQL tenant column
        /// name; compile-time error when the model lacks that field.
        pub fn deleteForTenant(self: @This(), comptime T: type, comptime col: []const u8, tenant_id: i64, id: anytype) !u64 {
            const meta = Model(T);
            comptime comptimeRequireTenantField(T, col, meta.camel_case);
            const sql = comptime comptimeDelete(meta.table_name, meta.primary_key_column) ++ " AND " ++ comptimeSqlIdent(col) ++ " = ?";
            var args = [_]B.Value{ B.fromOrmValue(toOrmValue(id)), B.fromOrmValue(.{ .int = tenant_id }) };
            const res = try self.exec(sql, &args);
            return res.rows_affected;
        }

        /// Transactional tenant-scoped update: `UPDATE {t} SET … WHERE pk = ?
        /// AND {col} = ?`. Returns rows affected — 0 when the row belongs to
        /// another tenant (guarded no-op).
        pub fn updateForTenant(self: @This(), comptime T: type, comptime col: []const u8, tenant_id: i64, entity: T) !u64 {
            const meta = Model(T);
            comptime comptimeRequireTenantField(T, col, meta.camel_case);
            const auto_ts = comptime @hasDecl(T, "sql_auto_timestamps") and T.sql_auto_timestamps;
            const sql = comptime comptimeUpdate(meta.table_name, meta.sql_columns, meta.primary_key_column) ++ " AND " ++ comptimeSqlIdent(col) ++ " = ?";
            const n = @typeInfo(T).@"struct".field_names.len;
            var args: [n + 1]B.Value = undefined;
            var idx: usize = 0;
            const now = backendNowSeconds(self.backend.*);
            inline for (@typeInfo(T).@"struct".field_names) |fname| {
                const is_pk = comptime std.mem.eql(u8, fname, meta.primary_key);
                if (!is_pk) {
                    if (auto_ts and isUpdateTimeField(fname)) {
                        args[idx] = B.fromOrmValue(.{ .int = now });
                    } else {
                        args[idx] = fieldToBackendValue(B, @field(entity, fname));
                    }
                    idx += 1;
                }
            }
            args[idx] = fieldToBackendValue(B, @field(entity, meta.primary_key));
            idx += 1;
            args[idx] = B.fromOrmValue(.{ .int = tenant_id });
            idx += 1;
            const res = try self.exec(sql, args[0..idx]);
            return res.rows_affected;
        }
    };
}

/// Main ORM container parameterized by Backend type
pub fn Orm(comptime B: type) type {
    assertBackend(B);

    return struct {
        const Self = @This();
        backend: B,

        /// Returns a copy of this ORM whose backend carries `ctx` — the request
        /// budget. Every repository built from the copy inherits it, so wiring
        /// the deadline is **one line per request**, not one per query:
        ///
        /// ```zig
        /// var scoped = self.persistence.orm.withContext(ctx.sqlContext());
        /// const repo = data.Repository(Row){ .orm = &scoped };
        /// ```
        ///
        /// Keep the copy alive for as long as repositories built from it are
        /// used (`repo.orm` points at it). `SqlContext{}` (the default) means
        /// "no deadline", so an ORM that never sees this call behaves exactly
        /// as before.
        ///
        /// The capability lives on the backend, not here: a backend without a
        /// `ctx` field is told so at compile time rather than silently ignoring
        /// the deadline.
        pub fn withContext(self: Self, ctx: sqlx.SqlContext) Self {
            comptime if (!@hasField(B, "ctx")) {
                @compileError("Orm.withContext: backend '" ++ @typeName(B) ++ "' has no `ctx` field — add `ctx: sqlx.SqlContext = .{}` to it (see SqlxBackend) and route its client calls through the *Ctx variants, or pass the deadline per call");
            };
            var out = self;
            out.backend.ctx = ctx;
            return out;
        }

        pub fn Repository(comptime T: type) type {
            const meta = Model(T);

            return struct {
                orm: *Self,

                /// Tenant-safe lookup. On a model that declares
                /// `sql_tenant_column` this is a **compile error** — a row id
                /// alone does not identify a tenant. Call
                /// `findByIdForTenant(col, tenant_id, id)`, or the deliberate
                /// escape hatch `findByIdUnscoped`.
                pub fn findById(self: @This(), id: anytype) !?T {
                    comptime comptimeGuardTenantScope(T, "findById", "findByIdForTenant");
                    return self.findByIdUnscoped(id);
                }

                /// Unscoped escape hatch: the lookup **without** any tenant
                /// filter — it happily returns another tenant's row. For admin
                /// / audit / reconciliation paths only.
                pub fn findByIdUnscoped(self: @This(), id: anytype) !?T {
                    const sql = comptime comptimeSelectById(meta.table_name, meta.sql_columns, meta.fields, meta.primary_key_column, meta.camel_case, @hasField(T, "deleted"));
                    var args = [_]B.Value{B.fromOrmValue(toOrmValue(id))};
                    return self.orm.backend.queryRow(T, sql, &args);
                }

                /// Soft-delete escape hatch: like `findById` but WITHOUT the
                /// `AND deleted = 0` filter — returns soft-deleted rows too.
                /// Use for restore / audit queries; the normal read paths keep
                /// filtering automatically. Tenant-isolated models must call
                /// `findByIdIgnoringSoftDeleteUnscoped` (there is no scoped
                /// variant: filtering is up to the caller's WHERE clause).
                pub fn findByIdIgnoringSoftDelete(self: @This(), id: anytype) !?T {
                    comptime comptimeGuardTenantScope(T, "findByIdIgnoringSoftDelete", "");
                    return self.findByIdIgnoringSoftDeleteUnscoped(id);
                }

                /// Unscoped escape hatch: soft-deleted rows too, and **without**
                /// any tenant filter. Admin / audit / restore paths only.
                pub fn findByIdIgnoringSoftDeleteUnscoped(self: @This(), id: anytype) !?T {
                    const sql = comptime comptimeSelectById(meta.table_name, meta.sql_columns, meta.fields, meta.primary_key_column, meta.camel_case, false);
                    var args = [_]B.Value{B.fromOrmValue(toOrmValue(id))};
                    return self.orm.backend.queryRow(T, sql, &args);
                }

                /// Tenant-scoped single lookup: `WHERE pk = ? AND {col} = ?`.
                /// `col` is the tenant column name; compile-time error when the
                /// model lacks that field.
                pub fn findByIdForTenant(self: @This(), comptime col: []const u8, tenant_id: i64, id: anytype) !?T {
                    comptime comptimeRequireTenantField(T, col, meta.camel_case);
                    const sql = comptime comptimeSelectById(meta.table_name, meta.sql_columns, meta.fields, meta.primary_key_column, meta.camel_case, @hasField(T, "deleted")) ++ " AND " ++ comptimeSqlIdent(col) ++ " = ?";
                    var args = [_]B.Value{ B.fromOrmValue(toOrmValue(id)), B.fromOrmValue(.{ .int = tenant_id }) };
                    return self.orm.backend.queryRow(T, sql, &args);
                }

                /// Batch lookup: `WHERE pk IN (?,?,…)` in one round-trip.
                /// Result order follows the DB, not the input order.
                /// Tenant-isolated models must use `findByIdsForTenant` or the
                /// deliberate `findByIdsUnscoped`.
                pub fn findByIds(self: @This(), allocator: std.mem.Allocator, ids: []const i64) !sqlx.QueryResult(T) {
                    comptime comptimeGuardTenantScope(T, "findByIds", "findByIdsForTenant");
                    return self.findByIdsUnscoped(allocator, ids);
                }

                /// Unscoped escape hatch: batch lookup **without** a tenant
                /// filter — another tenant's rows come back too.
                pub fn findByIdsUnscoped(self: @This(), allocator: std.mem.Allocator, ids: []const i64) !sqlx.QueryResult(T) {
                    if (ids.len == 0) return error.EmptyIds;
                    const cols = comptime comptimeColumnList(meta.sql_columns, meta.fields, meta.camel_case);
                    var buf = std.ArrayList(u8).empty;
                    defer buf.deinit(allocator);
                    try buf.appendSlice(allocator, "SELECT ");
                    try buf.appendSlice(allocator, cols);
                    try buf.appendSlice(allocator, " FROM ");
                    try appendSqlIdent(&buf, allocator, meta.table_name);
                    try buf.appendSlice(allocator, " WHERE ");
                    try appendSqlIdent(&buf, allocator, meta.primary_key_column);
                    try buf.appendSlice(allocator, " IN (");
                    for (0..ids.len) |i| {
                        if (i > 0) try buf.appendSlice(allocator, ",");
                        try buf.appendSlice(allocator, "?");
                    }
                    try buf.appendSlice(allocator, ")");
                    if (@hasField(T, "deleted")) try buf.appendSlice(allocator, " AND deleted = 0");
                    const args = try allocator.alloc(B.Value, ids.len);
                    defer allocator.free(args);
                    for (0..ids.len) |i| args[i] = B.fromOrmValue(toOrmValue(ids[i]));
                    return self.orm.backend.queryRows(T, buf.items, args);
                }

                /// Tenant-scoped batch lookup: `WHERE pk IN (?,…) AND {col} = ?`.
                /// `col` is the tenant column name (`"tenant_id"` or `"app_id"`);
                /// compile-time error when the model lacks that field.
                pub fn findByIdsForTenant(self: @This(), comptime col: []const u8, allocator: std.mem.Allocator, tenant_id: i64, ids: []const i64) !sqlx.QueryResult(T) {
                    comptime comptimeRequireTenantField(T, col, meta.camel_case);
                    if (ids.len == 0) return error.EmptyIds;
                    const cols = comptime comptimeColumnList(meta.sql_columns, meta.fields, meta.camel_case);
                    var buf = std.ArrayList(u8).empty;
                    defer buf.deinit(allocator);
                    try buf.appendSlice(allocator, "SELECT ");
                    try buf.appendSlice(allocator, cols);
                    try buf.appendSlice(allocator, " FROM ");
                    try appendSqlIdent(&buf, allocator, meta.table_name);
                    try buf.appendSlice(allocator, " WHERE ");
                    try appendSqlIdent(&buf, allocator, meta.primary_key_column);
                    try buf.appendSlice(allocator, " IN (");
                    for (0..ids.len) |i| {
                        if (i > 0) try buf.appendSlice(allocator, ",");
                        try buf.appendSlice(allocator, "?");
                    }
                    try buf.appendSlice(allocator, ") AND ");
                    try appendSqlIdent(&buf, allocator, col);
                    try buf.appendSlice(allocator, " = ?");
                    if (@hasField(T, "deleted")) try buf.appendSlice(allocator, " AND deleted = 0");
                    const args = try allocator.alloc(B.Value, ids.len + 1);
                    defer allocator.free(args);
                    for (0..ids.len) |i| args[i] = B.fromOrmValue(toOrmValue(ids[i]));
                    args[ids.len] = B.fromOrmValue(.{ .int = tenant_id });
                    return self.orm.backend.queryRows(T, buf.items, args);
                }

                /// Full-table scan. On a tenant-isolated model this is a
                /// compile error: it reads every tenant's rows. Use
                /// `findAllForTenant(col, tenant_id)`, or the deliberate
                /// `findAllUnscoped`.
                pub fn findAll(self: @This()) !sqlx.QueryResult(T) {
                    comptime comptimeGuardTenantScope(T, "findAll", "findAllForTenant");
                    return self.findAllUnscoped();
                }

                /// Unscoped escape hatch: the full-table scan **without** a
                /// tenant filter. Admin / export paths only.
                pub fn findAllUnscoped(self: @This()) !sqlx.QueryResult(T) {
                    const sql = comptime comptimeSelectAll(meta.table_name, meta.sql_columns, meta.fields, meta.camel_case, @hasField(T, "deleted"));
                    return self.orm.backend.queryRows(T, sql, &.{});
                }

                /// Soft-delete escape hatch: like `findAll` but WITHOUT the
                /// `WHERE deleted = 0` filter — includes soft-deleted rows.
                /// Use for restore / audit queries. Tenant-isolated models must
                /// use `findAllIncludingSoftDeleteUnscoped` (no scoped variant).
                pub fn findAllIncludingSoftDelete(self: @This()) !sqlx.QueryResult(T) {
                    comptime comptimeGuardTenantScope(T, "findAllIncludingSoftDelete", "");
                    return self.findAllIncludingSoftDeleteUnscoped();
                }

                /// Unscoped escape hatch: soft-deleted rows too, and **no**
                /// tenant filter. Restore / audit paths only.
                pub fn findAllIncludingSoftDeleteUnscoped(self: @This()) !sqlx.QueryResult(T) {
                    const sql = comptime comptimeSelectAll(meta.table_name, meta.sql_columns, meta.fields, meta.camel_case, false);
                    return self.orm.backend.queryRows(T, sql, &.{});
                }

                /// Tenant-scoped full scan: `SELECT … FROM {t} WHERE {col} = ?`.
                pub fn findAllForTenant(self: @This(), comptime col: []const u8, tenant_id: i64) !sqlx.QueryResult(T) {
                    comptime comptimeRequireTenantField(T, col, meta.camel_case);
                    const sql = comptime comptimeSelectAllForTenant(meta.table_name, meta.sql_columns, meta.fields, meta.camel_case, col, @hasField(T, "deleted"));
                    var args = [_]B.Value{B.fromOrmValue(.{ .int = tenant_id })};
                    return self.orm.backend.queryRows(T, sql, &args);
                }

                /// Row count. On a tenant-isolated model this is a compile
                /// error: it counts every tenant's rows. Use
                /// `countForTenant(col, tenant_id)` or `countUnscoped`.
                pub fn count(self: @This()) !usize {
                    comptime comptimeGuardTenantScope(T, "count", "countForTenant");
                    return self.countUnscoped();
                }

                /// Unscoped escape hatch: counts rows of **every** tenant.
                /// Platform metrics / reconciliation only.
                pub fn countUnscoped(self: @This()) !usize {
                    const sql = comptime comptimeCount(meta.table_name, @hasField(T, "deleted"));
                    const result = try self.orm.backend.queryRow(CountRow, sql, &.{});
                    return safeCount(result);
                }

                /// Paginated scan. On a tenant-isolated model this is a compile
                /// error — a page of every tenant's rows. Use
                /// `findPageForTenant(col, tenant_id, page, size)` or
                /// `findPageUnscoped`.
                pub fn findPage(self: @This(), page: usize, size: usize) !PageResult(T) {
                    comptime comptimeGuardTenantScope(T, "findPage", "findPageForTenant");
                    return self.findPageUnscoped(page, size);
                }

                /// Unscoped escape hatch: pages over **every** tenant's rows,
                /// with an unscoped COUNT for `total`.
                pub fn findPageUnscoped(self: @This(), page: usize, size: usize) !PageResult(T) {
                    const sql = comptime comptimeSelectPage(meta.table_name, meta.sql_columns, meta.fields, meta.camel_case, @hasField(T, "deleted"));
                    const lo = try safePageLimitOffset(page, size);
                    // Count first so a failing count never leaks an already-taken QueryResult.
                    const total = try self.countUnscoped();
                    var args = [_]B.Value{
                        B.fromOrmValue(.{ .int = lo.limit }),
                        B.fromOrmValue(.{ .int = lo.offset }),
                    };
                    var result = try self.orm.backend.queryRows(T, sql, &args);
                    const owned = result.take();
                    const total_page = if (size > 0) @divCeil(total, size) else 0;
                    return .{
                        .items = owned.items,
                        .arena = owned.arena,
                        .page = page,
                        .size = size,
                        .total = total,
                        .total_page = total_page,
                    };
                }

                /// Tenant-scoped pagination: `SELECT … WHERE {col} = ? LIMIT ?
                /// OFFSET ?` plus a tenant-scoped COUNT for `total`. `col` is
                /// the tenant column name (`"tenant_id"` or `"app_id"`);
                /// compile-time error when the model lacks that field.
                pub fn findPageForTenant(self: @This(), comptime col: []const u8, tenant_id: i64, page: usize, size: usize) !PageResult(T) {
                    comptime comptimeRequireTenantField(T, col, meta.camel_case);
                    const sql = comptime comptimeSelectPageForTenant(meta.table_name, meta.sql_columns, meta.fields, meta.camel_case, col, @hasField(T, "deleted"));
                    const lo = try safePageLimitOffset(page, size);
                    const total = try self.countForTenant(col, tenant_id);
                    var args = [_]B.Value{
                        B.fromOrmValue(.{ .int = tenant_id }),
                        B.fromOrmValue(.{ .int = lo.limit }),
                        B.fromOrmValue(.{ .int = lo.offset }),
                    };
                    var result = try self.orm.backend.queryRows(T, sql, &args);
                    const owned = result.take();
                    const total_page = if (size > 0) @divCeil(total, size) else 0;
                    return .{
                        .items = owned.items,
                        .arena = owned.arena,
                        .page = page,
                        .size = size,
                        .total = total,
                        .total_page = total_page,
                    };
                }

                /// Tenant-scoped row count: `SELECT COUNT(*) FROM {t} WHERE {col} = ?`.
                pub fn countForTenant(self: @This(), comptime col: []const u8, tenant_id: i64) !usize {
                    comptime comptimeRequireTenantField(T, col, meta.camel_case);
                    const sql = comptime comptimeCountForTenant(meta.table_name, col, @hasField(T, "deleted"));
                    var args = [_]B.Value{B.fromOrmValue(.{ .int = tenant_id })};
                    const result = try self.orm.backend.queryRow(CountRow, sql, &args);
                    return safeCount(result);
                }

                /// Filtered pagination with custom WHERE clause and args.
                /// `where_sql` must not contain string literals/comments/`;` —
                /// pass values via `?` placeholders + `args` (see sqlx.validateSqlFragment).
                /// LIMIT/OFFSET are appended as bound parameters (portable across SQLite/PG/MySQL).
                ///
                /// It cannot check the caller's `where_sql`, so on a
                /// tenant-isolated model it is a compile error: use
                /// `findPageFilteredForTenant(col, alloc, tenant_id, …)` (which
                /// prepends `col = ?`), or `findPageFilteredUnscoped` when the
                /// WHERE clause already pins the tenant.
                pub fn findPageFiltered(self: @This(), alloc: std.mem.Allocator, where_sql: []const u8, args: []const B.Value, page: usize, size: usize) !PageResult(T) {
                    comptime comptimeGuardTenantScope(T, "findPageFiltered", "findPageFilteredForTenant");
                    return self.findPageFilteredUnscoped(alloc, where_sql, args, page, size);
                }

                /// Unscoped escape hatch: the caller's WHERE clause is used
                /// as-is — **no** tenant filter is added. Only safe when the
                /// clause itself pins the tenant (`WHERE tenant_id = ?`). On a
                /// soft-delete model the appended `AND deleted = 0` is applied
                /// to the whole caller predicate, not to its last `OR` branch.
                pub fn findPageFilteredUnscoped(self: @This(), alloc: std.mem.Allocator, where_sql: []const u8, args: []const B.Value, page: usize, size: usize) !PageResult(T) {
                    try sqlx.validateSqlFragment(where_sql);
                    const col_list = comptime comptimeColumnList(meta.sql_columns, meta.fields, meta.camel_case);

                    const eff_where = try effectiveWhere(alloc, T, where_sql);
                    defer if (@hasField(T, "deleted")) alloc.free(eff_where);
                    const quoted_table = try runtimeSqlIdent(alloc, meta.table_name);
                    defer alloc.free(quoted_table);
                    const quoted_pk = try runtimeSqlIdent(alloc, meta.primary_key_column);
                    defer alloc.free(quoted_pk);
                    const count_sql = try alloc.print("SELECT COUNT(*) AS count FROM {s} {s}", .{ quoted_table, eff_where });
                    defer alloc.free(count_sql);
                    const count_row = try self.orm.backend.queryRow(CountRow, count_sql, args);
                    const total = safeCount(count_row);

                    const lo = try safePageLimitOffset(page, size);
                    const data_sql = try alloc.print(
                        "SELECT {s} FROM {s} {s} ORDER BY {s} DESC LIMIT ? OFFSET ?",
                        .{ col_list, quoted_table, eff_where, quoted_pk },
                    );
                    defer alloc.free(data_sql);

                    const all_args = try alloc.alloc(B.Value, args.len + 2);
                    defer alloc.free(all_args);
                    if (args.len > 0) @memcpy(all_args[0..args.len], args);
                    all_args[args.len] = B.fromOrmValue(.{ .int = lo.limit });
                    all_args[args.len + 1] = B.fromOrmValue(.{ .int = lo.offset });

                    var result = try self.orm.backend.queryRows(T, data_sql, all_args);
                    const owned = result.take();
                    const total_page = if (size > 0) @divCeil(total, size) else 0;
                    return .{
                        .items = owned.items,
                        .arena = owned.arena,
                        .page = page,
                        .size = size,
                        .total = total,
                        .total_page = total_page,
                    };
                }

                /// Tenant-scoped filtered pagination: prepends `{col} = ?` to
                /// the WHERE clause (when `where_sql` is empty, filters only by
                /// tenant). The caller's predicate is parenthesised, so the
                /// tenant check applies to the whole of it — an `OR` in
                /// `where_sql` cannot let a row through. Same `where_sql`
                /// contract as `findPageFiltered` (full `WHERE …` clause, may be
                /// empty; values via `?` placeholders + args). `col` is the
                /// tenant column name; compile-time error when the model lacks
                /// that field.
                pub fn findPageFilteredForTenant(self: @This(), comptime col: []const u8, alloc: std.mem.Allocator, tenant_id: i64, where_sql: []const u8, args: []const B.Value, page: usize, size: usize) !PageResult(T) {
                    comptime comptimeRequireTenantField(T, col, meta.camel_case);
                    try sqlx.validateSqlFragment(where_sql);
                    const col_list = comptime comptimeColumnList(meta.sql_columns, meta.fields, meta.camel_case);

                    const count_clause = try tenantClause(alloc, col, where_sql);
                    defer alloc.free(count_clause);
                    const eff_where = try effectiveWhere(alloc, T, count_clause);
                    defer if (@hasField(T, "deleted")) alloc.free(eff_where);
                    const quoted_table = try runtimeSqlIdent(alloc, meta.table_name);
                    defer alloc.free(quoted_table);
                    const quoted_pk = try runtimeSqlIdent(alloc, meta.primary_key_column);
                    defer alloc.free(quoted_pk);
                    const count_sql = try alloc.print("SELECT COUNT(*) AS count FROM {s} {s}", .{ quoted_table, eff_where });
                    defer alloc.free(count_sql);
                    const count_args = try alloc.alloc(B.Value, args.len + 1);
                    defer alloc.free(count_args);
                    if (args.len > 0) @memcpy(count_args[0..args.len], args);
                    count_args[args.len] = B.fromOrmValue(.{ .int = tenant_id });
                    const count_row = try self.orm.backend.queryRow(CountRow, count_sql, count_args);
                    const total = safeCount(count_row);

                    const lo = try safePageLimitOffset(page, size);
                    const data_sql = try alloc.print(
                        "SELECT {s} FROM {s} {s} ORDER BY {s} DESC LIMIT ? OFFSET ?",
                        .{ col_list, quoted_table, eff_where, quoted_pk },
                    );
                    defer alloc.free(data_sql);

                    const all_args = try alloc.alloc(B.Value, args.len + 3);
                    defer alloc.free(all_args);
                    if (args.len > 0) @memcpy(all_args[0..args.len], args);
                    all_args[args.len] = B.fromOrmValue(.{ .int = tenant_id });
                    all_args[args.len + 1] = B.fromOrmValue(.{ .int = lo.limit });
                    all_args[args.len + 2] = B.fromOrmValue(.{ .int = lo.offset });

                    var result = try self.orm.backend.queryRows(T, data_sql, all_args);
                    const owned = result.take();
                    const total_page = if (size > 0) @divCeil(total, size) else 0;
                    return .{
                        .items = owned.items,
                        .arena = owned.arena,
                        .page = page,
                        .size = size,
                        .total = total,
                        .total_page = total_page,
                    };
                }

                /// Write the DB-generated primary key back into `e.id` after an
                /// INSERT. SQLite/MySQL populate `ExecResult.last_insert_id`.
                /// PostgreSQL uses `INSERT ... RETURNING id` directly on the
                /// same statement and connection (never a separate `lastval()`
                /// call, which would race across pooled connections).
                fn writeBackInsertedId(self: @This(), e: *T, exec_result: anytype) void {
                    _ = self;
                    if (exec_result.last_insert_id) |id| {
                        assignInsertedId(T, e, id);
                    }
                }

                /// INSERT one row. On a tenant-isolated model this is a compile
                /// error: the row carries its own tenant column, so no SQL
                /// predicate can check it — validate the column against the
                /// caller's tenant here, then call `insertUnscoped`.
                pub fn insert(self: @This(), entity: T) !T {
                    comptime comptimeGuardTenantScope(T, "insert", "");
                    return self.insertUnscoped(entity);
                }

                /// Unscoped escape hatch: inserts `entity` **without** checking
                /// its tenant column — the row lands under whatever tenant the
                /// caller put in it.
                pub fn insertUnscoped(self: @This(), entity: T) !T {
                    const auto_ts = comptime @hasDecl(T, "sql_auto_timestamps") and T.sql_auto_timestamps;
                    var e = entity;
                    const sql = comptime comptimeInsert(meta.table_name, meta.sql_columns, meta.fields, auto_ts);
                    const n = comptime comptimeInsertArgCount(meta.fields, auto_ts);
                    var args: [n]B.Value = undefined;
                    var idx: usize = 0;
                    const now = backendNowSeconds(self.orm.backend);
                    inline for (@typeInfo(T).@"struct".field_names) |fname| {
                        if (comptime comptimeSkipInsertField(fname, auto_ts)) continue;
                        if (auto_ts and (isCreateTimeField(fname) or isUpdateTimeField(fname))) {
                            args[idx] = B.fromOrmValue(.{ .int = now });
                        } else {
                            args[idx] = fieldToBackendValue(B, @field(e, fname));
                        }
                        idx += 1;
                    }
                    const is_pg_returning = if (comptime @hasDecl(B, "dialect") and pkFieldIsInt(T))
                        self.orm.backend.dialect() == .postgres
                    else
                        false;
                    if (is_pg_returning) {
                        const pg_sql = comptime sql ++ pgReturningId(meta.primary_key_column);
                        const Wrapper = struct { id: i64 };
                        const row = (try self.orm.backend.queryRow(Wrapper, pg_sql, args[0..idx])) orelse Wrapper{ .id = 0 };
                        if (row.id > 0) assignInsertedId(T, &e, row.id);
                    } else {
                        const exec_result = try self.orm.backend.exec(sql, args[0..idx]);
                        self.writeBackInsertedId(&e, exec_result);
                    }
                    if (auto_ts) {
                        if (@hasField(T, "create_time")) e.create_time = now;
                        if (@hasField(T, "update_time")) e.update_time = now;
                        if (@hasField(T, "createTime")) e.createTime = now;
                        if (@hasField(T, "updateTime")) e.updateTime = now;
                    }
                    return e;
                }

                /// INSERT that omits columns whose value is null — letting the
                /// DB `DEFAULT` (if any) take over. Non-nullable fields are
                /// always written. This is opt-in: the default `insert` keeps
                /// writing explicit NULLs (full-coverage semantics).
                /// Tenant-isolated models must call `insertOmitNullsUnscoped`
                /// after checking the tenant column themselves.
                pub fn insertOmitNulls(self: @This(), allocator: std.mem.Allocator, entity: T) !T {
                    comptime comptimeGuardTenantScope(T, "insertOmitNulls", "");
                    return self.insertOmitNullsUnscoped(allocator, entity);
                }

                /// Unscoped escape hatch: the null-omitting INSERT, with **no**
                /// check of the row's tenant column.
                pub fn insertOmitNullsUnscoped(self: @This(), allocator: std.mem.Allocator, entity: T) !T {
                    const auto_ts = comptime @hasDecl(T, "sql_auto_timestamps") and T.sql_auto_timestamps;
                    var e = entity;
                    var cols = std.ArrayList(u8).empty;
                    defer cols.deinit(allocator);
                    var vals = std.ArrayList(u8).empty;
                    defer vals.deinit(allocator);
                    var args = std.ArrayList(B.Value).empty;
                    defer args.deinit(allocator);
                    const now = backendNowSeconds(self.orm.backend);
                    inline for (@typeInfo(T).@"struct".field_names, 0..) |fname, i| {
                        if (comptime comptimeSkipInsertField(fname, auto_ts)) continue;
                        const val = @field(e, fname);
                        const write_it = if (comptime isNullableField(T, fname)) val != null else true;
                        if (write_it) {
                            if (cols.items.len > 0) {
                                try cols.appendSlice(allocator, ", ");
                                try vals.appendSlice(allocator, ", ");
                            }
                            try appendSqlIdent(&cols, allocator, meta.sql_columns[i]);
                            try vals.appendSlice(allocator, "?");
                            if (auto_ts and (isCreateTimeField(fname) or isUpdateTimeField(fname))) {
                                try args.append(allocator, B.fromOrmValue(.{ .int = now }));
                            } else {
                                try args.append(allocator, fieldToBackendValue(B, val));
                            }
                        }
                    }
                    const dialect = if (comptime @hasDecl(B, "dialect")) self.orm.backend.dialect() else sqlx.Driver.sqlite;
                    const is_pg_returning = comptime (@hasDecl(B, "dialect") and pkFieldIsInt(T));
                    const returning_suffix: []const u8 = if (is_pg_returning and dialect == .postgres) comptime pgReturningId(meta.primary_key_column) else "";
                    const quoted_table = try runtimeSqlIdent(allocator, meta.table_name);
                    defer allocator.free(quoted_table);
                    const sql = if (cols.items.len == 0)
                        if (dialect == .mysql)
                            try allocator.print("INSERT INTO {s} () VALUES ()", .{quoted_table})
                        else
                            try allocator.print("INSERT INTO {s} DEFAULT VALUES{s}", .{ quoted_table, returning_suffix })
                    else
                        try allocator.print("INSERT INTO {s} ({s}) VALUES ({s}){s}", .{ quoted_table, cols.items, vals.items, returning_suffix });
                    defer allocator.free(sql);

                    if (is_pg_returning and dialect == .postgres) {
                        const Wrapper = struct { id: i64 };
                        const row = (try self.orm.backend.queryRow(Wrapper, sql, args.items)) orelse Wrapper{ .id = 0 };
                        if (row.id > 0) assignInsertedId(T, &e, row.id);
                    } else {
                        const exec_result = try self.orm.backend.exec(sql, args.items);
                        self.writeBackInsertedId(&e, exec_result);
                    }
                    if (auto_ts) {
                        if (@hasField(T, "create_time")) e.create_time = now;
                        if (@hasField(T, "update_time")) e.update_time = now;
                        if (@hasField(T, "createTime")) e.createTime = now;
                        if (@hasField(T, "updateTime")) e.updateTime = now;
                    }
                    return e;
                }

                /// Multi-row INSERT in one round-trip (VALUES (?,?),(?,?)…).
                /// Tenant-isolated models must call `insertManyUnscoped` after
                /// checking every row's tenant column themselves.
                pub fn insertMany(self: @This(), allocator: std.mem.Allocator, entities: []const T) !void {
                    comptime comptimeGuardTenantScope(T, "insertMany", "");
                    return self.insertManyUnscoped(allocator, entities);
                }

                /// Unscoped escape hatch: bulk INSERT with **no** tenant check
                /// on any row.
                pub fn insertManyUnscoped(self: @This(), allocator: std.mem.Allocator, entities: []const T) !void {
                    if (entities.len == 0) return;
                    const columns = comptime comptimeInsertColumns(meta.sql_columns, meta.fields, false);
                    const rows = try self.rowsFromEntities(allocator, entities);
                    defer {
                        for (rows) |r| allocator.free(r);
                        allocator.free(rows);
                    }
                    const dialect = if (comptime @hasDecl(B, "dialect")) self.orm.backend.dialect() else sqlx.Driver.sqlite;
                    _ = try bulk.insertMany(allocator, self.orm.backend, meta.table_name, columns, rows, dialect, null);
                }

                /// Multi-row upsert (INSERT … ON CONFLICT DO UPDATE /
                /// ON DUPLICATE KEY UPDATE) in one round-trip. Requires a
                /// backend exposing `dialect()` (e.g. data.SqlxBackend).
                /// Tenant-isolated models must call `upsertManyUnscoped` after
                /// checking every row's tenant column themselves.
                pub fn upsertMany(
                    self: @This(),
                    allocator: std.mem.Allocator,
                    entities: []const T,
                    conflict_columns: []const []const u8,
                ) !void {
                    comptime comptimeGuardTenantScope(T, "upsertMany", "");
                    return self.upsertManyUnscoped(allocator, entities, conflict_columns);
                }

                /// Unscoped escape hatch: bulk upsert with **no** tenant check
                /// — an entity carrying another tenant's key can overwrite that
                /// tenant's row.
                pub fn upsertManyUnscoped(
                    self: @This(),
                    allocator: std.mem.Allocator,
                    entities: []const T,
                    conflict_columns: []const []const u8,
                ) !void {
                    if (entities.len == 0) return;
                    if (!@hasDecl(@TypeOf(self.orm.backend), "dialect")) {
                        @compileError("upsertMany requires a backend exposing dialect() (e.g. data.SqlxBackend)");
                    }
                    const columns = comptime comptimeUpsertColumns(meta.sql_columns, meta.fields);
                    const rows = try self.rowsFromEntitiesUpsert(allocator, entities);
                    defer {
                        for (rows) |r| allocator.free(r);
                        allocator.free(rows);
                    }
                    _ = try bulk.insertMany(
                        allocator,
                        self.orm.backend,
                        meta.table_name,
                        columns,
                        rows,
                        self.orm.backend.dialect(),
                        .{ .conflict_columns = conflict_columns },
                    );
                }

                /// Build one Value slice per entity (insert-column order).
                fn rowsFromEntities(self: @This(), allocator: std.mem.Allocator, entities: []const T) ![]const []const B.Value {
                    _ = self;
                    const n_cols = comptime comptimeInsertArgCount(meta.fields, false);
                    const rows = try allocator.alloc([]const B.Value, entities.len);
                    var filled: usize = 0;
                    errdefer {
                        for (rows[0..filled]) |r| allocator.free(r);
                        allocator.free(rows);
                    }
                    for (entities, 0..) |e, i| {
                        const row = try allocator.alloc(B.Value, n_cols);
                        var idx: usize = 0;
                        inline for (@typeInfo(T).@"struct".field_names) |fname| {
                            if (comptime comptimeSkipInsertField(fname, false)) continue;
                            row[idx] = fieldToBackendValue(B, @field(e, fname));
                            idx += 1;
                        }
                        rows[i] = row;
                        filled += 1;
                    }
                    return rows;
                }

                /// Like rowsFromEntities but keeps the conflict key (id) and
                /// only skips audit columns — order matches
                /// comptimeUpsertColumns.
                fn rowsFromEntitiesUpsert(self: @This(), allocator: std.mem.Allocator, entities: []const T) ![]const []const B.Value {
                    _ = self;
                    const n_cols = comptime comptimeInsertArgCountUpsert(meta.fields);
                    const rows = try allocator.alloc([]const B.Value, entities.len);
                    var filled: usize = 0;
                    errdefer {
                        for (rows[0..filled]) |r| allocator.free(r);
                        allocator.free(rows);
                    }
                    for (entities, 0..) |e, i| {
                        const row = try allocator.alloc(B.Value, n_cols);
                        var idx: usize = 0;
                        inline for (@typeInfo(T).@"struct".field_names) |fname| {
                            if (comptime comptimeSkipUpsertField(fname)) continue;
                            row[idx] = fieldToBackendValue(B, @field(e, fname));
                            idx += 1;
                        }
                        rows[i] = row;
                        filled += 1;
                    }
                    return rows;
                }

                /// Full-row UPDATE by primary key. On a tenant-isolated model
                /// this is a compile error: the id alone does not prove the row
                /// belongs to the caller's tenant. Use
                /// `updateForTenant(col, tenant_id, entity)`, or
                /// `updateUnscoped` when the tenant column is verified upstream.
                pub fn update(self: @This(), entity: T) !void {
                    comptime comptimeGuardTenantScope(T, "update", "updateForTenant");
                    return self.updateUnscoped(entity);
                }

                /// Unscoped escape hatch: full-row UPDATE with **no** tenant
                /// predicate — it can rewrite another tenant's row.
                pub fn updateUnscoped(self: @This(), entity: T) !void {
                    const auto_ts = comptime @hasDecl(T, "sql_auto_timestamps") and T.sql_auto_timestamps;
                    const sql = comptime comptimeUpdate(meta.table_name, meta.sql_columns, meta.primary_key_column);
                    const n = @typeInfo(T).@"struct".field_names.len;
                    var args: [n]B.Value = undefined;
                    var idx: usize = 0;
                    const now = backendNowSeconds(self.orm.backend);
                    inline for (@typeInfo(T).@"struct".field_names) |fname| {
                        const is_pk = comptime std.mem.eql(u8, fname, meta.primary_key);
                        if (!is_pk) {
                            if (auto_ts and isUpdateTimeField(fname)) {
                                args[idx] = B.fromOrmValue(.{ .int = now });
                            } else {
                                args[idx] = fieldToBackendValue(B, @field(entity, fname));
                            }
                            idx += 1;
                        }
                    }
                    args[idx] = fieldToBackendValue(B, @field(entity, meta.primary_key));
                    idx += 1;
                    _ = try self.orm.backend.exec(sql, args[0..idx]);
                }

                /// UPDATE returning rows affected — 0 means the primary key did
                /// not match any row (enables optimistic-lock / NotFound checks
                /// without a separate read). Mirrors `updateForTenant`.
                /// Tenant-isolated models must use
                /// `updateForTenant(col, tenant_id, entity)` or
                /// `updateReturningUnscoped`.
                pub fn updateReturning(self: @This(), entity: T) !u64 {
                    comptime comptimeGuardTenantScope(T, "updateReturning", "updateForTenant");
                    return self.updateReturningUnscoped(entity);
                }

                /// Unscoped escape hatch: the affected-rows UPDATE, with **no**
                /// tenant predicate.
                pub fn updateReturningUnscoped(self: @This(), entity: T) !u64 {
                    const auto_ts = comptime @hasDecl(T, "sql_auto_timestamps") and T.sql_auto_timestamps;
                    const sql = comptime comptimeUpdate(meta.table_name, meta.sql_columns, meta.primary_key_column);
                    const n = @typeInfo(T).@"struct".field_names.len;
                    var args: [n]B.Value = undefined;
                    var idx: usize = 0;
                    const now = backendNowSeconds(self.orm.backend);
                    inline for (@typeInfo(T).@"struct".field_names) |fname| {
                        const is_pk = comptime std.mem.eql(u8, fname, meta.primary_key);
                        if (!is_pk) {
                            if (auto_ts and isUpdateTimeField(fname)) {
                                args[idx] = B.fromOrmValue(.{ .int = now });
                            } else {
                                args[idx] = fieldToBackendValue(B, @field(entity, fname));
                            }
                            idx += 1;
                        }
                    }
                    args[idx] = fieldToBackendValue(B, @field(entity, meta.primary_key));
                    idx += 1;
                    const res = try self.orm.backend.exec(sql, args[0..idx]);
                    return res.rows_affected;
                }

                /// Partial UPDATE: only SET columns whose value is non-null —
                /// nullable fields left null keep their current DB value. The
                /// primary key is always used for the WHERE clause. Opt-in; the
                /// default `update` keeps full-coverage (null clears) semantics.
                /// Tenant-isolated models must use
                /// `updateForTenant(col, tenant_id, entity)` or
                /// `updatePartialUnscoped`.
                pub fn updatePartial(self: @This(), allocator: std.mem.Allocator, entity: T) !void {
                    comptime comptimeGuardTenantScope(T, "updatePartial", "updateForTenant");
                    return self.updatePartialUnscoped(allocator, entity);
                }

                /// Unscoped escape hatch: partial UPDATE keyed on the primary
                /// key alone — **no** tenant predicate.
                pub fn updatePartialUnscoped(self: @This(), allocator: std.mem.Allocator, entity: T) !void {
                    const auto_ts = comptime @hasDecl(T, "sql_auto_timestamps") and T.sql_auto_timestamps;
                    var set_clause = std.ArrayList(u8).empty;
                    defer set_clause.deinit(allocator);
                    var args = std.ArrayList(B.Value).empty;
                    defer args.deinit(allocator);
                    const now = backendNowSeconds(self.orm.backend);
                    inline for (@typeInfo(T).@"struct".field_names, 0..) |fname, i| {
                        const is_pk = comptime std.mem.eql(u8, fname, meta.primary_key);
                        if (is_pk) continue;
                        const val = @field(entity, fname);
                        const write_it = if (comptime isNullableField(T, fname)) val != null else true;
                        if (write_it) {
                            if (set_clause.items.len > 0) try set_clause.appendSlice(allocator, ", ");
                            try appendSqlIdent(&set_clause, allocator, meta.sql_columns[i]);
                            try set_clause.appendSlice(allocator, " = ?");
                            if (auto_ts and isUpdateTimeField(fname)) {
                                try args.append(allocator, B.fromOrmValue(.{ .int = now }));
                            } else {
                                try args.append(allocator, fieldToBackendValue(B, val));
                            }
                        }
                    }
                    if (set_clause.items.len == 0) return; // nothing to update
                    try args.append(allocator, fieldToBackendValue(B, @field(entity, meta.primary_key)));
                    const quoted_table = try runtimeSqlIdent(allocator, meta.table_name);
                    defer allocator.free(quoted_table);
                    const quoted_pk = try runtimeSqlIdent(allocator, meta.primary_key_column);
                    defer allocator.free(quoted_pk);
                    const sql = try allocator.print("UPDATE {s} SET {s} WHERE {s} = ?", .{ quoted_table, set_clause.items, quoted_pk });
                    defer allocator.free(sql);
                    _ = try self.orm.backend.exec(sql, args.items);
                }

                /// Tenant-scoped update: `UPDATE {t} SET … WHERE pk = ? AND {col} = ?`.
                /// Returns rows affected — 0 when the row belongs to another
                /// tenant (guarded no-op), so callers can `if (== 0) return
                /// error.NotFound;` style-guard their migrations.
                pub fn updateForTenant(self: @This(), comptime col: []const u8, tenant_id: i64, entity: T) !u64 {
                    comptime comptimeRequireTenantField(T, col, meta.camel_case);
                    const auto_ts = comptime @hasDecl(T, "sql_auto_timestamps") and T.sql_auto_timestamps;
                    const sql = comptime comptimeUpdate(meta.table_name, meta.sql_columns, meta.primary_key_column) ++ " AND " ++ comptimeSqlIdent(col) ++ " = ?";
                    const n = @typeInfo(T).@"struct".field_names.len;
                    var args: [n + 1]B.Value = undefined;
                    var idx: usize = 0;
                    const now = backendNowSeconds(self.orm.backend);
                    inline for (@typeInfo(T).@"struct".field_names) |fname| {
                        const is_pk = comptime std.mem.eql(u8, fname, meta.primary_key);
                        if (!is_pk) {
                            if (auto_ts and isUpdateTimeField(fname)) {
                                args[idx] = B.fromOrmValue(.{ .int = now });
                            } else {
                                args[idx] = fieldToBackendValue(B, @field(entity, fname));
                            }
                            idx += 1;
                        }
                    }
                    args[idx] = fieldToBackendValue(B, @field(entity, meta.primary_key));
                    idx += 1;
                    args[idx] = B.fromOrmValue(.{ .int = tenant_id });
                    idx += 1;
                    const res = try self.orm.backend.exec(sql, args[0..idx]);
                    return res.rows_affected;
                }

                /// DELETE by primary key. On a tenant-isolated model this is a
                /// compile error — the id alone does not prove ownership. Use
                /// `deleteForTenant(col, tenant_id, id)`, or `deleteUnscoped`
                /// when the caller already checked the row's tenant.
                pub fn delete(self: @This(), id: anytype) !void {
                    comptime comptimeGuardTenantScope(T, "delete", "deleteForTenant");
                    return self.deleteUnscoped(id);
                }

                /// Unscoped escape hatch: DELETE by primary key with **no**
                /// tenant predicate — it can drop another tenant's row.
                pub fn deleteUnscoped(self: @This(), id: anytype) !void {
                    const sql = comptime comptimeDelete(meta.table_name, meta.primary_key_column);
                    var args = [_]B.Value{B.fromOrmValue(toOrmValue(id))};
                    _ = try self.orm.backend.exec(sql, &args);
                }

                /// DELETE returning rows affected — 0 means the primary key did
                /// not match any row. Mirrors `deleteForTenant`.
                /// Tenant-isolated models must use
                /// `deleteForTenant(col, tenant_id, id)` or
                /// `deleteByIdReturningUnscoped`.
                pub fn deleteByIdReturning(self: @This(), id: anytype) !u64 {
                    comptime comptimeGuardTenantScope(T, "deleteByIdReturning", "deleteForTenant");
                    return self.deleteByIdReturningUnscoped(id);
                }

                /// Unscoped escape hatch: the affected-rows DELETE, with **no**
                /// tenant predicate.
                pub fn deleteByIdReturningUnscoped(self: @This(), id: anytype) !u64 {
                    const sql = comptime comptimeDelete(meta.table_name, meta.primary_key_column);
                    var args = [_]B.Value{B.fromOrmValue(toOrmValue(id))};
                    const res = try self.orm.backend.exec(sql, &args);
                    return res.rows_affected;
                }

                /// Tenant-scoped delete: `DELETE FROM {t} WHERE pk = ? AND {col} = ?`.
                /// Returns rows affected — 0 when the row belongs to another
                /// tenant (guarded no-op).
                pub fn deleteForTenant(self: @This(), comptime col: []const u8, tenant_id: i64, id: anytype) !u64 {
                    comptime comptimeRequireTenantField(T, col, meta.camel_case);
                    const sql = comptime comptimeDelete(meta.table_name, meta.primary_key_column) ++ " AND " ++ comptimeSqlIdent(col) ++ " = ?";
                    var args = [_]B.Value{ B.fromOrmValue(toOrmValue(id)), B.fromOrmValue(.{ .int = tenant_id }) };
                    const res = try self.orm.backend.exec(sql, &args);
                    return res.rows_affected;
                }

                pub fn transact(self: @This(), comptime R: type, fn_tx: *const fn (*Tx(B)) anyerror!R) !R {
                    var tx = try self.orm.backend.beginTx();
                    var committed = false;
                    errdefer if (!committed) {
                        self.orm.backend.rollbackTx(&tx) catch |err| std.log.warn("[Orm] tx rollback failed: {}", .{err});
                    };
                    var wrapper = Tx(B){ .backend = &self.orm.backend, .tx = &tx };
                    const result = try fn_tx(&wrapper);
                    try self.orm.backend.commitTx(&tx);
                    committed = true;
                    return result;
                }
            };
        }
    };
}

// ==================== Tests ====================

// ==================== Model-aware chainable queries ====================

fn comptimeColumnExists(comptime T: type, comptime col: []const u8) void {
    comptime {
        const meta = Model(T);
        var found = false;
        var available: []const u8 = "";
        for (meta.sql_columns) |c| {
            if (std.mem.eql(u8, c, col)) found = true;
            available = available ++ (if (available.len == 0) "" else ", ") ++ c;
        }
        if (!found) {
            @compileError("ScopedQuery: column '" ++ col ++ "' does not exist on model '" ++ @typeName(T) ++ "' (available: " ++ available ++ "; for zent use QueryBuilder.apply / setFields instead)");
        }
    }
}

fn sqlxValueFromOrm(v: anytype) sqlx.Value {
    return switch (toOrmValue(v)) {
        .null => .null,
        .int => |i| .{ .int = i },
        .float => |f| .{ .float = f },
        .string => |s| .{ .string = s },
        .bool => |b| .{ .bool = b },
    };
}

fn comptimeStructHasField(comptime E: type, comptime name: []const u8) bool {
    const info = @typeInfo(E);
    const s = switch (info) {
        .@"struct" => info.@"struct",
        .pointer => |p| switch (@typeInfo(p.child)) {
            .@"struct" => |child| child,
            else => return false,
        },
        else => return false,
    };
    var found = false;
    inline for (s.field_names) |f| {
        if (std.mem.eql(u8, f, name)) found = true;
    }
    return found;
}

/// Chainable, model-aware query over `E = data.SqlxBackend` or `E = *data.sqlx.Transaction`.
///
/// Constructed through `scopedQuery(T, exec, tenant_id)`: when `T` declares
/// `sql_tenant_column`, the tenant predicate and its first bound value are
/// injected automatically, so a caller cannot forget the tenant filter or
/// misorder its `?` arguments. Column names are validated at comptime; chain
/// methods latch allocation errors and terminators (`first`, `all`, `count`,
/// `update`, `delete`) surface them and own all cleanup.
pub fn ScopedQuery(comptime T: type, comptime E: type) type {
    const meta = Model(T);
    comptime if (meta.tenant_column == null) {
        @compileError("ScopedQuery requires `pub const sql_tenant_column: ?[]const u8 = \"tenant_id\";` on model '" ++ @typeName(T) ++ "' (or use data.Repository(T) / zent withPrivacyFromCtx)");
    };
    comptime if (!comptimeStructHasField(E, "allocator")) {
        @compileError("ScopedQuery exec type '" ++ @typeName(E) ++ "' must expose an `allocator` field");
    };

    return struct {
        const Self = @This();
        const tenant_col_sql = comptimeSqlIdent(meta.tenant_column.?);
        const tenant_where = tenant_col_sql ++ " = ?";
        const select_cols = comptimeColumnList(meta.sql_columns, meta.fields, meta.camel_case);
        const is_backend = comptimeStructHasField(E, "client");
        pub const Order = enum { asc, desc };

        allocator: std.mem.Allocator,
        exec: E,
        where_clauses: std.ArrayList([]const u8) = .empty,
        where_args: std.ArrayList(sqlx.Value) = .empty,
        set_clauses: std.ArrayList([]const u8) = .empty,
        set_args: std.ArrayList(sqlx.Value) = .empty,
        order_col: ?[]const u8 = null,
        order_desc: bool = false,
        limit_val: ?usize = null,
        offset_val: ?usize = null,
        allow_tenant_wide: bool = false,
        pending_error: ?std.mem.Allocator.Error = null,

        pub fn init(exec: E, tenant_id: i64) Self {
            var q = Self{ .allocator = exec.allocator, .exec = exec };
            comptime {
                const tenant_col = meta.tenant_column.?;
                comptimeColumnExists(T, tenant_col);
            }
            q.appendWhere(tenant_where, .{ .int = tenant_id });
            return q;
        }

        pub fn deinit(self: *Self) void {
            self.where_clauses.deinit(self.allocator);
            self.where_args.deinit(self.allocator);
            self.set_clauses.deinit(self.allocator);
            self.set_args.deinit(self.allocator);
            self.* = undefined;
        }

        fn latch(self: *Self, err: std.mem.Allocator.Error) void {
            if (self.pending_error == null) self.pending_error = err;
        }

        fn checkPending(self: *const Self) !void {
            if (self.pending_error) |err| return err;
        }

        fn appendWhere(self: *Self, clause: []const u8, value: sqlx.Value) void {
            self.where_clauses.append(self.allocator, clause) catch |err| {
                self.latch(err);
                return;
            };
            self.where_args.append(self.allocator, value) catch |err| self.latch(err);
        }

        /// Add a comptime-checked equality predicate and bind its value in the
        /// same call: `whereEq("status", 1)` → `status = ?` + `.{ .int = 1 }`.
        pub fn whereEq(self: *Self, comptime col: []const u8, value: anytype) *Self {
            comptime {
                comptimeColumnExists(T, col);
            }
            const clause = comptime comptimeSqlIdent(col) ++ " = ?";
            self.appendWhere(clause, sqlxValueFromOrm(value));
            return self;
        }

        /// Add a `SET` assignment for `update()`; values are bound before WHERE
        /// arguments regardless of the order `whereEq` / `set` were chained.
        pub fn set(self: *Self, comptime col: []const u8, value: anytype) *Self {
            comptime {
                comptimeColumnExists(T, col);
            }
            const clause = comptime comptimeSqlIdent(col) ++ " = ?";
            self.set_clauses.append(self.allocator, clause) catch |err| {
                self.latch(err);
                return self;
            };
            self.set_args.append(self.allocator, sqlxValueFromOrm(value)) catch |err| self.latch(err);
            return self;
        }

        pub fn orderBy(self: *Self, comptime col: []const u8, dir: Order) *Self {
            comptime {
                comptimeColumnExists(T, col);
            }
            self.order_col = comptime comptimeSqlIdent(col);
            self.order_desc = dir == .desc;
            return self;
        }

        pub fn limit(self: *Self, n: usize) *Self {
            self.limit_val = n;
            return self;
        }

        pub fn offset(self: *Self, n: usize) *Self {
            self.offset_val = n;
            return self;
        }

        /// Deliberate escape hatch for tenant-wide UPDATE / DELETE. By default
        /// both terminators require at least one predicate beyond the injected
        /// tenant filter, so an AI-generated `.delete()` cannot wipe a tenant.
        pub fn unsafeTenantWide(self: *Self) *Self {
            self.allow_tenant_wide = true;
            return self;
        }

        fn checkWriteScope(self: *const Self) !void {
            // Index 0 is always the constructor's tenant predicate.
            if (!self.allow_tenant_wide and self.where_clauses.items.len <= 1) {
                return error.TenantWideWriteRequiresPredicate;
            }
        }

        fn buildWhere(self: *const Self, buf: *std.ArrayList(u8)) !void {
            try buf.appendSlice(self.allocator, " WHERE ");
            for (self.where_clauses.items, 0..) |clause, i| {
                if (i > 0) try buf.appendSlice(self.allocator, " AND ");
                try buf.appendSlice(self.allocator, clause);
            }
        }

        fn buildArgs(self: *const Self, include_set: bool) ![]sqlx.Value {
            var out = std.ArrayList(sqlx.Value).empty;
            errdefer out.deinit(self.allocator);
            if (include_set) try out.appendSlice(self.allocator, self.set_args.items);
            try out.appendSlice(self.allocator, self.where_args.items);
            return out.toOwnedSlice(self.allocator);
        }

        fn buildSelectSql(self: *const Self, force_one: bool) ![]u8 {
            var buf = std.ArrayList(u8).empty;
            errdefer buf.deinit(self.allocator);
            try buf.appendSlice(self.allocator, "SELECT ");
            try buf.appendSlice(self.allocator, select_cols);
            try buf.appendSlice(self.allocator, " FROM ");
            try buf.appendSlice(self.allocator, comptimeSqlIdent(meta.table_name));
            try self.buildWhere(&buf);
            if (self.order_col) |col| {
                try buf.appendSlice(self.allocator, " ORDER BY ");
                try buf.appendSlice(self.allocator, col);
                try buf.appendSlice(self.allocator, if (self.order_desc) " DESC" else " ASC");
            }
            const lim = if (force_one) 1 else self.limit_val;
            if (lim) |n| try buf.print(self.allocator, " LIMIT {d}", .{n});
            if (self.offset_val) |n| try buf.print(self.allocator, " OFFSET {d}", .{n});
            return buf.toOwnedSlice(self.allocator);
        }

        fn rawQuery(self: *const Self, sql: []const u8, args: []const sqlx.Value) !sqlx.Rows {
            if (is_backend) {
                if (self.exec.ctx.isDone()) return error.Timeout;
                return self.exec.client.query(sql, args);
            } else {
                return self.exec.*.query(self.allocator, sql, args);
            }
        }

        fn rawExec(self: *const Self, sql: []const u8, args: []const sqlx.Value) !sqlx.ExecResult {
            if (is_backend) {
                return self.exec.client.execCtx(self.exec.ctx, sql, args);
            } else {
                return self.exec.*.exec(sql, args);
            }
        }

        /// First matching row, or `null` (NotFound is handled internally).
        pub fn first(self: *const Self) !?T {
            try self.checkPending();
            const sql = try self.buildSelectSql(true);
            defer self.allocator.free(sql);
            const args = try self.buildArgs(false);
            defer self.allocator.free(args);
            var rows = try self.rawQuery(sql, args);
            defer rows.deinit();
            if (rows.rows.len == 0) return null;
            return try rows.rows[0].scan(self.allocator, T);
        }

        /// All matching rows; caller owns `QueryResult.deinit(allocator)`.
        pub fn all(self: *const Self) !sqlx.QueryResult(T) {
            try self.checkPending();
            const sql = try self.buildSelectSql(false);
            defer self.allocator.free(sql);
            const args = try self.buildArgs(false);
            defer self.allocator.free(args);
            var rows = try self.rawQuery(sql, args);
            return sqlx.scanRowsToOwned(T, &rows, false) catch |err| {
                rows.deinit();
                return err;
            };
        }

        pub fn count(self: *const Self) !usize {
            try self.checkPending();
            var buf = std.ArrayList(u8).empty;
            defer buf.deinit(self.allocator);
            try buf.appendSlice(self.allocator, "SELECT COUNT(*) AS n FROM ");
            try buf.appendSlice(self.allocator, comptimeSqlIdent(meta.table_name));
            try self.buildWhere(&buf);
            const args = try self.buildArgs(false);
            defer self.allocator.free(args);
            var rows = try self.rawQuery(buf.items, args);
            defer rows.deinit();
            if (rows.rows.len == 0) return 0;
            var row = rows.rows[0];
            const v = row.get("n") orelse return 0;
            return switch (v) {
                .int => |i| if (i > 0) @intCast(i) else 0,
                .string => |s| std.fmt.parseInt(usize, s, 10) catch 0,
                else => 0,
            };
        }

        /// Execute an UPDATE built from `set(...)` + `whereEq(...)`; returns affected rows.
        /// Requires a non-tenant predicate unless `.unsafeTenantWide()` was called.
        pub fn update(self: *const Self) !u64 {
            try self.checkPending();
            if (self.set_clauses.items.len == 0) return error.NoFieldsToUpdate;
            try self.checkWriteScope();
            var buf = std.ArrayList(u8).empty;
            defer buf.deinit(self.allocator);
            try buf.appendSlice(self.allocator, "UPDATE ");
            try buf.appendSlice(self.allocator, comptimeSqlIdent(meta.table_name));
            try buf.appendSlice(self.allocator, " SET ");
            for (self.set_clauses.items, 0..) |clause, i| {
                if (i > 0) try buf.appendSlice(self.allocator, ", ");
                try buf.appendSlice(self.allocator, clause);
            }
            try self.buildWhere(&buf);
            const args = try self.buildArgs(true);
            defer self.allocator.free(args);
            const res = try self.rawExec(buf.items, args);
            return res.rows_affected;
        }

        /// Execute a DELETE scoped by the tenant + chained predicates; returns affected rows.
        /// Requires a non-tenant predicate unless `.unsafeTenantWide()` was called.
        pub fn delete(self: *const Self) !u64 {
            try self.checkPending();
            try self.checkWriteScope();
            var buf = std.ArrayList(u8).empty;
            defer buf.deinit(self.allocator);
            try buf.appendSlice(self.allocator, "DELETE FROM ");
            try buf.appendSlice(self.allocator, comptimeSqlIdent(meta.table_name));
            try self.buildWhere(&buf);
            const args = try self.buildArgs(false);
            defer self.allocator.free(args);
            const res = try self.rawExec(buf.items, args);
            return res.rows_affected;
        }
    };
}

/// Start a tenant-scoped chain on `exec` (`data.SqlxBackend` or `*data.sqlx.Transaction`).
/// `defer q.deinit()` releases the accumulated clauses and bound values.
pub fn scopedQuery(comptime T: type, exec: anytype, tenant_id: i64) ScopedQuery(T, @TypeOf(exec)) {
    return ScopedQuery(T, @TypeOf(exec)).init(exec, tenant_id);
}

test "ScopedQuery chain enforces tenant scope and binds values (sqlite)" {
    const allocator = std.testing.allocator;
    const data = @import("../data.zig");

    const Item = struct {
        pub const sql_table_name: []const u8 = "sq_item";
        pub const sql_tenant_column: ?[]const u8 = "tenant_id";
        id: i64,
        tenant_id: i64,
        name: []const u8,
        status: i64,
    };

    var client = try data.Client.open(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    _ = try client.exec(
        "CREATE TABLE sq_item (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, name TEXT NOT NULL, status INTEGER NOT NULL)",
        &.{},
    );
    _ = try client.exec(
        "INSERT INTO sq_item (id, tenant_id, name, status) VALUES (1, 1, 'a', 1), (2, 1, 'b', 2), (3, 2, 'c', 1)",
        &.{},
    );
    const backend = data.SqlxBackend{ .allocator = allocator, .client = &client };

    var q = data.scopedQuery(Item, backend, 1);
    defer q.deinit();
    const first = (try q.whereEq("status", 1).orderBy("id", .desc).first()).?;
    defer allocator.free(first.name);
    try std.testing.expectEqual(@as(i64, 1), first.id);

    var q_offset = data.scopedQuery(Item, backend, 1);
    defer q_offset.deinit();
    const second = (try q_offset.orderBy("id", .asc).offset(1).first()).?;
    defer allocator.free(second.name);
    try std.testing.expectEqual(@as(i64, 2), second.id);

    var q_count = data.scopedQuery(Item, backend, 1);
    defer q_count.deinit();
    try std.testing.expectEqual(@as(usize, 2), try q_count.count());

    var q_all = data.scopedQuery(Item, backend, 1);
    defer q_all.deinit();
    var rows = try q_all.orderBy("id", .asc).all();
    defer rows.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), rows.items.len);

    // SET args are bound before WHERE args; cross-tenant update affects 0 rows.
    var q_update = data.scopedQuery(Item, backend, 1);
    defer q_update.deinit();
    try std.testing.expectEqual(@as(u64, 1), try q_update.set("status", 9).whereEq("id", 2).update());
    var q_cross = data.scopedQuery(Item, backend, 2);
    defer q_cross.deinit();
    try std.testing.expectEqual(@as(u64, 0), try q_cross.set("status", 9).whereEq("id", 1).update());

    var q_verify = data.scopedQuery(Item, backend, 1);
    defer q_verify.deinit();
    const updated = (try q_verify.whereEq("id", 2).first()).?;
    defer allocator.free(updated.name);
    try std.testing.expectEqual(@as(i64, 9), updated.status);

    // A tenant-only DELETE / UPDATE is refused unless explicitly marked wide.
    var q_wide = data.scopedQuery(Item, backend, 1);
    defer q_wide.deinit();
    try std.testing.expectError(error.TenantWideWriteRequiresPredicate, q_wide.delete());
    try std.testing.expectError(error.TenantWideWriteRequiresPredicate, q_wide.set("status", 0).update());

    var q_delete = data.scopedQuery(Item, backend, 1);
    defer q_delete.deinit();
    try std.testing.expectEqual(@as(u64, 2), try q_delete.unsafeTenantWide().delete());
}

test "ScopedQuery works on a sqlx.Transaction" {
    const allocator = std.testing.allocator;
    const data = @import("../data.zig");

    const Item = struct {
        pub const sql_table_name: []const u8 = "sq_tx_item";
        pub const sql_tenant_column: ?[]const u8 = "tenant_id";
        id: i64,
        tenant_id: i64,
        status: i64,
    };

    var client = try data.Client.open(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    _ = try client.exec(
        "CREATE TABLE sq_tx_item (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, status INTEGER NOT NULL)",
        &.{},
    );
    _ = try client.exec("INSERT INTO sq_tx_item (id, tenant_id, status) VALUES (1, 1, 1), (2, 2, 1)", &.{});
    const backend = data.SqlxBackend{ .allocator = allocator, .client = &client };

    var tx = try client.beginTx();
    {
        var q = data.scopedQuery(Item, &tx, 1);
        defer q.deinit();
        try std.testing.expectEqual(@as(u64, 1), try q.set("status", 7).whereEq("id", 1).update());
    }
    try tx.commit();

    var q = data.scopedQuery(Item, backend, 1);
    defer q.deinit();
    const row = (try q.first()).?;
    try std.testing.expectEqual(@as(i64, 7), row.status);
}

test "Model metadata extraction" {
    const User = struct {
        pub const sql_table_name: []const u8 = "users";
        id: i64,
        name: []const u8,
        email: []const u8,
    };

    const meta = Model(User);
    try std.testing.expectEqualStrings("users", meta.table_name);
    try std.testing.expectEqualStrings("id", meta.primary_key);
    try std.testing.expectEqual(@as(usize, 3), meta.fields.len);
}

test "Model table name defaults to type name without sql_table_name" {
    const Account = struct {
        id: i64,
    };
    const meta = Model(Account);
    try std.testing.expectEqualStrings("Account", meta.table_name);
}

test "Model.tenant_column derives from the sql_tenant_column opt-in" {
    const OptedIn = struct {
        pub const sql_table_name: []const u8 = "opted_in";
        pub const sql_tenant_column: ?[]const u8 = "tenant_id";
        id: i64,
        tenant_id: i64,
    };
    const OptedOutExplicitly = struct {
        pub const sql_tenant_column: ?[]const u8 = null;
        id: i64,
    };
    const NeverDeclared = struct {
        id: i64,
        tenant_id: i64, // a tenant column alone does not opt in
    };
    const CamelOptedIn = struct {
        pub const sql_column_style: enum { snake, camelCase } = .camelCase;
        pub const sql_tenant_column: ?[]const u8 = "tenant_id";
        id: i64,
        tenantId: i64,
    };

    try std.testing.expectEqualStrings("tenant_id", Model(OptedIn).tenant_column.?);
    try std.testing.expectEqual(@as(?[]const u8, null), Model(OptedOutExplicitly).tenant_column);
    try std.testing.expectEqual(@as(?[]const u8, null), Model(NeverDeclared).tenant_column);
    // camelCase models spell the field `tenantId` but keep the SQL column name.
    try std.testing.expectEqualStrings("tenant_id", Model(CamelOptedIn).tenant_column.?);
}

test "tenantScopeMessage names the model, the replacement and the escape hatch" {
    const msg = comptime tenantScopeMessage("Row", "tenant_id", "findById", "findByIdForTenant");
    try std.testing.expect(std.mem.indexOf(u8, msg, "sql_tenant_column = \"tenant_id\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "belonging to every tenant") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "findByIdForTenant") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "findByIdUnscoped") != null);

    // Writes with no scoped counterpart get the "validate it yourself" wording
    // instead of a dead `*ForTenant` pointer.
    const write_msg = comptime tenantScopeMessage("Row", "tenant_id", "insert", "");
    try std.testing.expect(std.mem.indexOf(u8, write_msg, "insertUnscoped") != null);
    try std.testing.expect(std.mem.indexOf(u8, write_msg, "no tenant-scoped counterpart") != null);
}

test "SQL builders" {
    const allocator = std.testing.allocator;

    const fields = &.{ "id", "name", "email" };

    const select_id = try buildSelectById(allocator, "users", fields, fields, "id", false);
    defer allocator.free(select_id);
    try std.testing.expectEqualStrings("SELECT id, name, email FROM users WHERE id = ?", select_id);

    const select_all = try buildSelectAll(allocator, "users", fields, fields, false);
    defer allocator.free(select_all);
    try std.testing.expectEqualStrings("SELECT id, name, email FROM users", select_all);

    const insert = try buildInsert(allocator, "users", fields);
    defer allocator.free(insert);
    try std.testing.expectEqualStrings("INSERT INTO users (id, name, email) VALUES (?, ?, ?)", insert);

    const update = try buildUpdate(allocator, "users", fields, "id");
    defer allocator.free(update);
    try std.testing.expectEqualStrings("UPDATE users SET name = ?, email = ? WHERE id = ?", update);

    const del = try buildDelete(allocator, "users", "id");
    defer allocator.free(del);
    try std.testing.expectEqualStrings("DELETE FROM users WHERE id = ?", del);

    const order_select = try buildSelectAll(allocator, "order", &.{"id"}, &.{"id"}, false);
    defer allocator.free(order_select);
    try std.testing.expectEqualStrings("SELECT id FROM \"order\"", order_select);
}

test "Repository findByIdForTenant compiles on a 12-column tenant model" {
    const allocator = std.testing.allocator;
    const data = @import("../data.zig");

    const Wide = struct {
        pub const sql_table_name: []const u8 = "wide";
        pub const sql_tenant_column: ?[]const u8 = "tenant_id";
        id: i64 = 0,
        tenant_id: i64,
        c0: []const u8,
        c1: []const u8,
        c2: []const u8,
        c3: []const u8,
        c4: []const u8,
        c5: []const u8,
        c6: []const u8,
        c7: []const u8,
        c8: []const u8,
        c9: []const u8,
    };

    var client = try data.Client.open(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    _ = try client.exec(
        \\CREATE TABLE wide (
        \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\  tenant_id INTEGER NOT NULL,
        \\  c0 TEXT NOT NULL, c1 TEXT NOT NULL, c2 TEXT NOT NULL, c3 TEXT NOT NULL, c4 TEXT NOT NULL,
        \\  c5 TEXT NOT NULL, c6 TEXT NOT NULL, c7 TEXT NOT NULL, c8 TEXT NOT NULL, c9 TEXT NOT NULL
        \\)
    , &.{});

    const backend = data.SqlxBackend{ .allocator = allocator, .client = &client };
    var orm: data.orm.Orm(data.SqlxBackend) = undefined;
    orm.backend = backend;
    const repo = data.Repository(Wide){ .orm = &orm };

    const inserted = try repo.insertUnscoped(.{
        .tenant_id = 1,
        .c0 = "a",
        .c1 = "b",
        .c2 = "c",
        .c3 = "d",
        .c4 = "e",
        .c5 = "f",
        .c6 = "g",
        .c7 = "h",
        .c8 = "i",
        .c9 = "j",
    });
    const fetched = (try repo.findByIdForTenant("tenant_id", 1, inserted.id)) orelse return error.RowNotFound;
    defer data.sqlx.freeScanned(allocator, Wide, fetched);
    try std.testing.expectEqualStrings("a", fetched.c0);
}

test "Repository list works on reserved table name order" {
    const allocator = std.testing.allocator;
    const data = @import("../data.zig");

    const OrderRow = struct {
        pub const sql_table_name: []const u8 = "order";
        id: i64 = 0,
        amount: i64,
    };

    var client = try data.Client.open(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    _ = try client.exec("CREATE TABLE \"order\" (id INTEGER PRIMARY KEY AUTOINCREMENT, amount INTEGER NOT NULL)", &.{});

    const backend = data.SqlxBackend{ .allocator = allocator, .client = &client };
    var orm: data.orm.Orm(data.SqlxBackend) = undefined;
    orm.backend = backend;
    const repo = data.Repository(OrderRow){ .orm = &orm };

    const inserted = try repo.insert(.{ .amount = 9 });
    try std.testing.expect(inserted.id > 0);
    var rows = try repo.findAll();
    defer rows.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), rows.items.len);
    try std.testing.expectEqual(@as(i64, 9), rows.items[0].amount);
}

test "Repository insert quotes a reserved column named null" {
    const allocator = std.testing.allocator;
    const data = @import("../data.zig");

    const Item = struct {
        pub const sql_table_name: []const u8 = "items";
        id: i64 = 0,
        null: []const u8,
    };

    var client = try data.Client.open(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    _ = try client.exec("CREATE TABLE items (id INTEGER PRIMARY KEY AUTOINCREMENT, \"null\" TEXT NOT NULL)", &.{});

    const backend = data.SqlxBackend{ .allocator = allocator, .client = &client };
    var orm: data.orm.Orm(data.SqlxBackend) = undefined;
    orm.backend = backend;
    const repo = data.Repository(Item){ .orm = &orm };

    const inserted = try repo.insert(.{ .null = "ok" });
    try std.testing.expect(inserted.id > 0);
    const fetched = (try repo.findById(inserted.id)) orelse return error.RowNotFound;
    defer data.sqlx.freeScanned(allocator, Item, fetched);
    try std.testing.expectEqualStrings("ok", fetched.null);
}

test "Repository insertMany / upsertMany / findByIds end-to-end (sqlite)" {
    const allocator = std.testing.allocator;
    const data = @import("../data.zig");

    const Product = struct {
        pub const sql_table_name: []const u8 = "bulk_product";
        id: i64,
        sku: []const u8,
        price_cents: i64,
    };

    var client = try data.Client.open(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    _ = try client.exec(
        "CREATE TABLE bulk_product (id INTEGER PRIMARY KEY, sku TEXT NOT NULL, price_cents INTEGER NOT NULL)",
        &.{},
    );
    const backend = data.SqlxBackend{ .allocator = allocator, .client = &client };
    var orm: data.orm.Orm(data.SqlxBackend) = undefined;
    orm.backend = backend;
    const Repo = data.Repository(Product);
    const repo = Repo{ .orm = &orm };

    // Multi-row insert in one round-trip.
    const products = [_]Product{
        .{ .id = 0, .sku = "SKU-1", .price_cents = 100 },
        .{ .id = 0, .sku = "SKU-2", .price_cents = 200 },
        .{ .id = 0, .sku = "SKU-3", .price_cents = 300 },
    };
    try repo.insertMany(allocator, &products);
    try std.testing.expectEqual(@as(usize, 3), try repo.count());

    // Batch lookup in one round-trip.
    var found = try repo.findByIds(allocator, &.{ @as(i64, 2), @as(i64, 1) });
    defer found.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), found.items.len);

    // Upsert: update SKU-2, insert SKU-4 (single statement).
    const upserts = [_]Product{
        .{ .id = 2, .sku = "SKU-2", .price_cents = 250 },
        .{ .id = 4, .sku = "SKU-4", .price_cents = 400 },
    };
    try repo.upsertMany(allocator, &upserts, &.{"id"});
    try std.testing.expectEqual(@as(usize, 4), try repo.count());

    const by_id = (try repo.findById(@as(i64, 2))).?;
    try std.testing.expectEqual(@as(i64, 250), by_id.price_cents);
    std.testing.allocator.free(by_id.sku);
}

test "Repository insertOmitNulls lets DB DEFAULT take over (sqlite)" {
    const allocator = std.testing.allocator;
    const data = @import("../data.zig");

    const NullableRow = struct {
        pub const sql_table_name: []const u8 = "nullable_row";
        id: i64,
        name: ?[]const u8,
        note: ?[]const u8,
    };

    var client = try data.Client.open(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    _ = try client.exec("CREATE TABLE nullable_row (id INTEGER PRIMARY KEY, name TEXT DEFAULT 'anon', note TEXT)", &.{});
    _ = try client.exec("INSERT INTO nullable_row (id, name, note) VALUES (1, 'orig', 'n1')", &.{});

    const backend = data.SqlxBackend{ .allocator = allocator, .client = &client };
    var orm: data.orm.Orm(data.SqlxBackend) = undefined;
    orm.backend = backend;
    const Repo = data.Repository(NullableRow);
    const repo = Repo{ .orm = &orm };

    // insertOmitNulls: name=null → column omitted → DB DEFAULT 'anon' applies.
    const e = NullableRow{ .id = 2, .name = null, .note = "n2" };
    _ = try repo.insertOmitNulls(allocator, e);
    const got = (try repo.findById(@as(i64, 2))).?;
    defer {
        if (got.name) |s| allocator.free(s);
        if (got.note) |s| allocator.free(s);
    }
    try std.testing.expectEqualStrings("anon", got.name.?);
    try std.testing.expectEqualStrings("n2", got.note.?);

    // updatePartial: note=null → name kept at current value; note stays.
    const e2 = NullableRow{ .id = 2, .name = null, .note = "updated" };
    try repo.updatePartial(allocator, e2);
    const got2 = (try repo.findById(@as(i64, 2))).?;
    defer {
        if (got2.name) |s| allocator.free(s);
        if (got2.note) |s| allocator.free(s);
    }
    try std.testing.expectEqualStrings("anon", got2.name.?); // untouched
    try std.testing.expectEqualStrings("updated", got2.note.?);
}

test "Repository insert writes back a non-id integer primary key (sqlite)" {
    const allocator = std.testing.allocator;
    const data = @import("../data.zig");

    const Ticket = struct {
        pub const sql_table_name: []const u8 = "tickets";
        pub const sql_primary_key: []const u8 = "ticket_id";
        ticket_id: ?i64 = null,
        title: []const u8,
    };

    var client = try data.Client.open(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    _ = try client.exec("CREATE TABLE tickets (ticket_id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT NOT NULL)", &.{});

    const backend = data.SqlxBackend{ .allocator = allocator, .client = &client };
    var orm: data.orm.Orm(data.SqlxBackend) = undefined;
    orm.backend = backend;
    const repo = data.Repository(Ticket){ .orm = &orm };

    const inserted = try repo.insert(.{ .title = "a" });
    try std.testing.expect(inserted.ticket_id != null);
    try std.testing.expect(inserted.ticket_id.? > 0);
    const got = (try repo.findById(inserted.ticket_id.?)).?;
    defer allocator.free(got.title);
    try std.testing.expectEqualStrings("a", got.title);
}

test "Repository insert writes back DB-generated id (sqlite)" {
    const allocator = std.testing.allocator;
    const data = @import("../data.zig");

    const AutoRow = struct {
        pub const sql_table_name: []const u8 = "auto_row";
        id: i64,
        name: []const u8,
    };

    var client = try data.Client.open(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    _ = try client.exec("CREATE TABLE auto_row (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL)", &.{});

    const backend = data.SqlxBackend{ .allocator = allocator, .client = &client };
    var orm: data.orm.Orm(data.SqlxBackend) = undefined;
    orm.backend = backend;
    const Repo = data.Repository(AutoRow);
    const repo = Repo{ .orm = &orm };

    const inserted = try repo.insert(.{ .id = 0, .name = "a" });
    try std.testing.expect(inserted.id > 0); // last_insert_id written back
    const got = (try repo.findById(inserted.id)).?;
    defer allocator.free(got.name);
    try std.testing.expectEqualStrings("a", got.name);

    const inserted2 = try repo.insertOmitNulls(allocator, .{ .id = 0, .name = "b" });
    try std.testing.expect(inserted2.id > inserted.id);
}

test "Repository tenant-scoped methods filter by tenant column (sqlite)" {
    const allocator = std.testing.allocator;
    const data = @import("../data.zig");

    const TenantProduct = struct {
        pub const sql_table_name: []const u8 = "tenant_product";
        id: i64,
        sku: []const u8,
        price_cents: i64,
        tenant_id: i64,
    };

    var client = try data.Client.open(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    _ = try client.exec(
        "CREATE TABLE tenant_product (id INTEGER PRIMARY KEY, sku TEXT NOT NULL, price_cents INTEGER NOT NULL, tenant_id INTEGER NOT NULL)",
        &.{},
    );
    const rows = [_]struct { id: i64, sku: []const u8, price: i64, tenant: i64 }{
        .{ .id = 1, .sku = "T1-A", .price = 100, .tenant = 1 },
        .{ .id = 2, .sku = "T1-B", .price = 200, .tenant = 1 },
        .{ .id = 3, .sku = "T2-A", .price = 100, .tenant = 2 },
        .{ .id = 4, .sku = "T2-B", .price = 200, .tenant = 2 },
    };
    for (rows) |r| {
        _ = try client.exec(
            "INSERT INTO tenant_product (id, sku, price_cents, tenant_id) VALUES (?1, ?2, ?3, ?4)",
            &.{ .{ .int = r.id }, .{ .string = r.sku }, .{ .int = r.price }, .{ .int = r.tenant } },
        );
    }

    const backend = data.SqlxBackend{ .allocator = allocator, .client = &client };
    var orm: data.orm.Orm(data.SqlxBackend) = undefined;
    orm.backend = backend;
    const Repo = data.Repository(TenantProduct);
    const repo = Repo{ .orm = &orm };

    // findPageForTenant: rows and total are tenant-scoped.
    var page = try repo.findPageForTenant("tenant_id", 1, 1, 10);
    defer if (page.arena) |*a| a.deinit();
    try std.testing.expectEqual(@as(usize, 2), page.items.len);
    try std.testing.expectEqual(@as(usize, 2), page.total);

    // countForTenant.
    try std.testing.expectEqual(@as(usize, 2), try repo.countForTenant("tenant_id", 1));
    try std.testing.expectEqual(@as(usize, 2), try repo.countForTenant("tenant_id", 2));

    // findByIdsForTenant: ids from other tenants are not returned.
    var found = try repo.findByIdsForTenant("tenant_id", allocator, 1, &.{ @as(i64, 1), @as(i64, 3) });
    defer found.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), found.items.len);
    try std.testing.expectEqual(@as(i64, 1), found.items[0].id);

    // findPageFilteredForTenant: WHERE + tenant combine.
    var filtered = try repo.findPageFilteredForTenant("tenant_id", allocator, 1, "WHERE price_cents > ?", &.{.{ .int = 100 }}, 1, 10);
    defer if (filtered.arena) |*a| a.deinit();
    try std.testing.expectEqual(@as(usize, 1), filtered.items.len);
    try std.testing.expectEqualStrings("T1-B", filtered.items[0].sku);
    try std.testing.expectEqual(@as(usize, 1), filtered.total);
}

test "Repository tenant methods work with camelCase models" {
    const allocator = std.testing.allocator;
    const data = @import("../data.zig");

    // camelCase field `tenantId` maps to snake_case column `tenant_id`.
    const CamelProduct = struct {
        pub const sql_table_name: []const u8 = "camel_product";
        pub const sql_column_style = .camelCase;
        id: i64,
        sku: []const u8,
        tenantId: i64,
    };

    var client = try data.Client.open(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    _ = try client.exec(
        "CREATE TABLE camel_product (id INTEGER PRIMARY KEY, sku TEXT NOT NULL, tenant_id INTEGER NOT NULL)",
        &.{},
    );
    const rows = [_]struct { id: i64, sku: []const u8, tenant: i64 }{
        .{ .id = 1, .sku = "C-T1", .tenant = 1 },
        .{ .id = 2, .sku = "C-T2", .tenant = 2 },
    };
    for (rows) |r| {
        _ = try client.exec(
            "INSERT INTO camel_product (id, sku, tenant_id) VALUES (?1, ?2, ?3)",
            &.{ .{ .int = r.id }, .{ .string = r.sku }, .{ .int = r.tenant } },
        );
    }

    const backend = data.SqlxBackend{ .allocator = allocator, .client = &client };
    var orm: data.orm.Orm(data.SqlxBackend) = undefined;
    orm.backend = backend;
    const Repo = data.Repository(CamelProduct);
    const repo = Repo{ .orm = &orm };

    // `col` is the SQL column name; the field check derives `tenantId`.
    var page = try repo.findPageForTenant("tenant_id", 1, 1, 10);
    defer if (page.arena) |*a| a.deinit();
    try std.testing.expectEqual(@as(usize, 1), page.items.len);
    try std.testing.expectEqualStrings("C-T1", page.items[0].sku);
    try std.testing.expectEqual(@as(usize, 1), page.total);

    try std.testing.expectEqual(@as(usize, 1), try repo.countForTenant("tenant_id", 1));

    var found = try repo.findByIdsForTenant("tenant_id", allocator, 1, &.{ @as(i64, 1), @as(i64, 2) });
    defer found.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), found.items.len);
    try std.testing.expectEqual(@as(i64, 1), found.items[0].id);

    // findByIdForTenant: row belongs to tenant 1; tenant 2 must not see it.
    const by_id = (try repo.findByIdForTenant("tenant_id", 1, @as(i64, 1))).?;
    try std.testing.expectEqualStrings("C-T1", by_id.sku);
    allocator.free(by_id.sku);
    try std.testing.expect((try repo.findByIdForTenant("tenant_id", 2, @as(i64, 1))) == null);

    // findAllForTenant: only that tenant's rows.
    var all = try repo.findAllForTenant("tenant_id", 2);
    defer all.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), all.items.len);
    try std.testing.expectEqualStrings("C-T2", all.items[0].sku);

    // updateForTenant: cross-tenant update must not touch the row (0 rows).
    try std.testing.expectEqual(@as(u64, 0), try repo.updateForTenant("tenant_id", 1, .{ .id = 2, .sku = "HACK", .tenantId = 1 }));
    const row2 = (try repo.findByIdForTenant("tenant_id", 2, @as(i64, 2))).?;
    try std.testing.expectEqualStrings("C-T2", row2.sku);
    allocator.free(row2.sku);
    // In-tenant update applies (1 row).
    try std.testing.expectEqual(@as(u64, 1), try repo.updateForTenant("tenant_id", 2, .{ .id = 2, .sku = "C-T2b", .tenantId = 2 }));
    const row2b = (try repo.findByIdForTenant("tenant_id", 2, @as(i64, 2))).?;
    try std.testing.expectEqualStrings("C-T2b", row2b.sku);
    allocator.free(row2b.sku);

    // deleteForTenant: cross-tenant delete is a guarded no-op (0 rows)…
    try std.testing.expectEqual(@as(u64, 0), try repo.deleteForTenant("tenant_id", 1, @as(i64, 2)));
    const still = try repo.findByIdForTenant("tenant_id", 2, @as(i64, 2));
    try std.testing.expect(still != null);
    if (still) |s| allocator.free(s.sku);
    // …in-tenant delete removes it (1 row).
    try std.testing.expectEqual(@as(u64, 1), try repo.deleteForTenant("tenant_id", 2, @as(i64, 2)));
    try std.testing.expect((try repo.findByIdForTenant("tenant_id", 2, @as(i64, 2))) == null);

    // Transactional variants keep the same guard semantics inside a tx.
    try repo.transact(void, struct {
        fn f(tx: *data.orm.Tx(data.SqlxBackend)) anyerror!void {
            // cross-tenant delete in tx → 0 rows.
            try std.testing.expectEqual(@as(u64, 0), try tx.deleteForTenant(CamelProduct, "tenant_id", 2, @as(i64, 1)));
            // in-tenant update in tx → 1 row.
            try std.testing.expectEqual(@as(u64, 1), try tx.updateForTenant(CamelProduct, "tenant_id", 1, .{ .id = 1, .sku = "C-T1x", .tenantId = 1 }));
        }
    }.f);
    const updated = (try repo.findByIdForTenant("tenant_id", 1, @as(i64, 1))).?;
    try std.testing.expectEqualStrings("C-T1x", updated.sku);
    allocator.free(updated.sku);
}

test "Repository soft-delete filters deleted rows from reads" {
    const allocator = std.testing.allocator;
    const data = @import("../data.zig");

    // Model with a `deleted` audit column → reads append AND deleted = 0.
    const SoftTask = struct {
        pub const sql_table_name: []const u8 = "soft_task";
        id: i64,
        title: []const u8,
        deleted: i64,
    };

    var client = try data.Client.open(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    _ = try client.exec(
        "CREATE TABLE soft_task (id INTEGER PRIMARY KEY, title TEXT NOT NULL, deleted INTEGER NOT NULL DEFAULT 0)",
        &.{},
    );
    const rows = [_]struct { id: i64, title: []const u8, deleted: i64 }{
        .{ .id = 1, .title = "live-1", .deleted = 0 },
        .{ .id = 2, .title = "gone-2", .deleted = 1 },
        .{ .id = 3, .title = "live-3", .deleted = 0 },
    };
    for (rows) |r| {
        _ = try client.exec(
            "INSERT INTO soft_task (id, title, deleted) VALUES (?1, ?2, ?3)",
            &.{ .{ .int = r.id }, .{ .string = r.title }, .{ .int = r.deleted } },
        );
    }

    const backend = data.SqlxBackend{ .allocator = allocator, .client = &client };
    var orm: data.orm.Orm(data.SqlxBackend) = undefined;
    orm.backend = backend;
    const Repo = data.Repository(SoftTask);
    const repo = Repo{ .orm = &orm };

    // findById skips soft-deleted rows.
    try std.testing.expect((try repo.findById(@as(i64, 2))) == null);
    const live = (try repo.findById(@as(i64, 1))).?;
    try std.testing.expectEqualStrings("live-1", live.title);
    allocator.free(live.title);

    // findByIds / findAll / count all exclude deleted.
    var by_ids = try repo.findByIds(allocator, &.{ @as(i64, 1), @as(i64, 2), @as(i64, 3) });
    defer by_ids.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), by_ids.items.len);

    var all = try repo.findAll();
    defer all.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), all.items.len);
    try std.testing.expectEqual(@as(usize, 2), try repo.count());

    // findPage / findPageFiltered exclude deleted.
    var page = try repo.findPage(1, 10);
    defer if (page.arena) |*a| a.deinit();
    try std.testing.expectEqual(@as(usize, 2), page.items.len);
    try std.testing.expectEqual(@as(usize, 2), page.total);

    // Soft-delete escape hatches see deleted rows (restore / audit path).
    const gone = (try repo.findByIdIgnoringSoftDelete(@as(i64, 2))).?;
    try std.testing.expectEqualStrings("gone-2", gone.title);
    allocator.free(gone.title);
    var all_incl = try repo.findAllIncludingSoftDelete();
    defer all_incl.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), all_incl.items.len);

    var filtered = try repo.findPageFiltered(allocator, "WHERE id > ?", &.{.{ .int = 0 }}, 1, 10);
    defer if (filtered.arena) |*a| a.deinit();
    try std.testing.expectEqual(@as(usize, 2), filtered.items.len);
    try std.testing.expectEqual(@as(usize, 2), filtered.total);

    // Tenant variant also filters deleted (model has tenant field here).
    const SoftTenant = struct {
        pub const sql_table_name: []const u8 = "soft_tenant";
        id: i64,
        title: []const u8,
        deleted: i64,
        tenant_id: i64,
    };
    _ = try client.exec(
        "CREATE TABLE soft_tenant (id INTEGER PRIMARY KEY, title TEXT NOT NULL, deleted INTEGER NOT NULL DEFAULT 0, tenant_id INTEGER NOT NULL)",
        &.{},
    );
    for (rows) |r| {
        _ = try client.exec(
            "INSERT INTO soft_tenant (id, title, deleted, tenant_id) VALUES (?1, ?2, ?3, ?4)",
            &.{ .{ .int = r.id }, .{ .string = r.title }, .{ .int = r.deleted }, .{ .int = 7 } },
        );
    }
    const RepoT = data.Repository(SoftTenant);
    const repoT = RepoT{ .orm = &orm };
    var tpage = try repoT.findPageForTenant("tenant_id", 7, 1, 10);
    defer if (tpage.arena) |*a| a.deinit();
    try std.testing.expectEqual(@as(usize, 2), tpage.items.len);
    try std.testing.expectEqual(@as(usize, 2), tpage.total);
    try std.testing.expectEqual(@as(usize, 2), try repoT.countForTenant("tenant_id", 7));
    try std.testing.expect((try repoT.findByIdForTenant("tenant_id", 7, @as(i64, 2))) == null);
}

test "Repository soft-delete opt-out: models without deleted are unaffected" {
    const allocator = std.testing.allocator;
    const data = @import("../data.zig");

    const Plain = struct {
        pub const sql_table_name: []const u8 = "plain_row";
        id: i64,
        title: []const u8,
    };

    var client = try data.Client.open(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    _ = try client.exec("CREATE TABLE plain_row (id INTEGER PRIMARY KEY, title TEXT NOT NULL)", &.{});
    _ = try client.exec("INSERT INTO plain_row (id, title) VALUES (?1, ?2)", &.{ .{ .int = 1 }, .{ .string = "x" } });

    const backend = data.SqlxBackend{ .allocator = allocator, .client = &client };
    var orm: data.orm.Orm(data.SqlxBackend) = undefined;
    orm.backend = backend;
    const repo = data.Repository(Plain){ .orm = &orm };

    try std.testing.expectEqual(@as(usize, 1), try repo.count());
    const all = try repo.findAll();
    defer all.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), all.items.len);
}

test "Repository auto timestamps fill create_time/update_time (opt-in)" {
    const allocator = std.testing.allocator;
    const data = @import("../data.zig");

    const Audited = struct {
        pub const sql_table_name: []const u8 = "audited_row";
        pub const sql_auto_timestamps = true;
        id: i64,
        title: []const u8,
        create_time: i64,
        update_time: i64,
    };

    var client = try data.Client.open(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    _ = try client.exec(
        "CREATE TABLE audited_row (id INTEGER PRIMARY KEY, title TEXT NOT NULL, create_time INTEGER NOT NULL DEFAULT 0, update_time INTEGER NOT NULL DEFAULT 0)",
        &.{},
    );

    const backend = data.SqlxBackend{ .allocator = allocator, .client = &client };
    var orm: data.orm.Orm(data.SqlxBackend) = undefined;
    orm.backend = backend;
    const Repo = data.Repository(Audited);
    const repo = Repo{ .orm = &orm };

    // insert fills create_time/update_time from the clock.
    const inserted = try repo.insert(.{ .id = 1, .title = "a", .create_time = 0, .update_time = 0 });
    try std.testing.expect(inserted.create_time > 0);
    try std.testing.expect(inserted.update_time > 0);
    try std.testing.expectEqual(inserted.create_time, inserted.update_time);

    const after_insert = (try repo.findById(@as(i64, 1))).?;
    try std.testing.expect(after_insert.create_time > 0);
    try std.testing.expectEqual(after_insert.create_time, after_insert.update_time);
    allocator.free(after_insert.title);

    // update refreshes update_time only; create_time stays.
    const orig_create = inserted.create_time;
    try repo.update(.{ .id = 1, .title = "a2", .create_time = orig_create, .update_time = 0 });
    const after_update = (try repo.findById(@as(i64, 1))).?;
    try std.testing.expect(after_update.update_time >= after_update.create_time);
    try std.testing.expectEqual(orig_create, after_update.create_time);
    allocator.free(after_update.title);
}

test "PageResult deinitArena frees the arena captured from the client allocator" {
    const allocator = std.testing.allocator;
    const data = @import("../data.zig");

    const ArenaRow = struct {
        pub const sql_table_name: []const u8 = "arena_row";
        id: i64,
        title: []const u8,
    };

    var client = try data.Client.open(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    _ = try client.exec("CREATE TABLE arena_row (id INTEGER PRIMARY KEY, title TEXT NOT NULL)", &.{});
    _ = try client.exec("INSERT INTO arena_row (id, title) VALUES (1, 'a'), (2, 'b')", &.{});

    const backend = data.SqlxBackend{ .allocator = allocator, .client = &client };
    var orm_instance: data.orm.Orm(data.SqlxBackend) = undefined;
    orm_instance.backend = backend;
    const Repo = data.Repository(ArenaRow);
    const repo = Repo{ .orm = &orm_instance };

    // findPage hands back an arena rooted in the client allocator — the request
    // arena cannot reclaim it, which is why `deinitArena` exists.
    var page = try repo.findPage(1, 10);
    try std.testing.expect(page.arena != null);
    try std.testing.expectEqual(@as(usize, 2), page.items.len);
    try std.testing.expectEqual(@as(usize, 2), page.total);

    page.deinitArena();
    try std.testing.expect(page.arena == null);
    try std.testing.expectEqual(@as(usize, 0), page.items.len);

    // Like `QueryResult.deinitArena`, this is NOT idempotent: a freed result has
    // `arena == null`, which is indistinguishable from slice-backed, so a second
    // call panics. Call it exactly once.
}

test "tenantClause parenthesises the caller predicate" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { where_sql: []const u8, expected: []const u8 }{
        // No caller predicate at all → tenant only.
        .{ .where_sql = "", .expected = "WHERE tenant_id = ?" },
        .{ .where_sql = "WHERE", .expected = "WHERE tenant_id = ?" },
        .{ .where_sql = "WHERE   ", .expected = "WHERE tenant_id = ?" },
        // Plain predicate.
        .{ .where_sql = "WHERE price_cents > ?", .expected = "WHERE (price_cents > ?) AND tenant_id = ?" },
        // The `OR` the fix is about: it must stay inside the parentheses, so
        // `AND tenant_id = ?` applies to the whole predicate.
        .{ .where_sql = "WHERE owner_id = ? OR is_public = 1", .expected = "WHERE (owner_id = ? OR is_public = 1) AND tenant_id = ?" },
        // Keyword casing and a missing space are the caller's business; the
        // caller's own parentheses stay where they are and simply nest.
        .{ .where_sql = "where owner_id = ?", .expected = "WHERE (owner_id = ?) AND tenant_id = ?" },
        .{ .where_sql = "WHERE(owner_id = ?)", .expected = "WHERE ((owner_id = ?)) AND tenant_id = ?" },
        // Already parenthesised → nested once more, still valid.
        .{ .where_sql = "WHERE (a = ? OR b = 1)", .expected = "WHERE ((a = ? OR b = 1)) AND tenant_id = ?" },
        // A column that merely starts with the keyword is not the keyword.
        .{ .where_sql = "WHERE_clause = ?", .expected = "WHERE (WHERE_clause = ?) AND tenant_id = ?" },
    };
    for (cases) |case| {
        const clause = try tenantClause(allocator, "tenant_id", case.where_sql);
        defer allocator.free(clause);
        try std.testing.expectEqualStrings(case.expected, clause);
    }
}

test "effectiveWhere parenthesises the caller predicate for soft delete" {
    const allocator = std.testing.allocator;
    const WithDeleted = struct {
        id: i64,
        deleted: i64,
    };
    const Plain = struct { id: i64 };

    // No predicate → soft-delete only.
    {
        const eff = try effectiveWhere(allocator, WithDeleted, "");
        defer allocator.free(eff);
        try std.testing.expectEqualStrings("WHERE deleted = 0", eff);
    }
    // Predicate without the keyword is wrapped the same way.
    {
        const eff = try effectiveWhere(allocator, WithDeleted, "WHERE owner_id = ? OR is_public = 1");
        defer allocator.free(eff);
        try std.testing.expectEqualStrings("WHERE (owner_id = ? OR is_public = 1) AND deleted = 0", eff);
    }
    // Models without the column are untouched (borrowed, no allocation).
    {
        const eff = try effectiveWhere(allocator, Plain, "WHERE owner_id = ? OR is_public = 1");
        try std.testing.expectEqualStrings("WHERE owner_id = ? OR is_public = 1", eff);
    }
}

test "findPageFilteredForTenant keeps the tenant predicate on every OR branch (sqlite)" {
    const allocator = std.testing.allocator;
    const data = @import("../data.zig");

    const SharedDoc = struct {
        pub const sql_table_name: []const u8 = "shared_doc";
        id: i64,
        owner_id: i64,
        is_public: i64,
        title: []const u8,
        tenant_id: i64,
    };

    var client = try data.Client.open(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    _ = try client.exec(
        "CREATE TABLE shared_doc (id INTEGER PRIMARY KEY, owner_id INTEGER NOT NULL, is_public INTEGER NOT NULL, title TEXT NOT NULL, tenant_id INTEGER NOT NULL)",
        &.{},
    );
    const rows = [_]struct { id: i64, owner: i64, public: i64, title: []const u8, tenant: i64 }{
        .{ .id = 1, .owner = 7, .public = 0, .title = "t1-mine", .tenant = 1 },
        .{ .id = 2, .owner = 8, .public = 1, .title = "t1-public", .tenant = 1 },
        // Same owner id, other tenant: the `OR owner_id = ?` branch must not
        // reach it.
        .{ .id = 3, .owner = 7, .public = 1, .title = "t2-same-owner", .tenant = 2 },
    };
    for (rows) |r| {
        _ = try client.exec(
            "INSERT INTO shared_doc (id, owner_id, is_public, title, tenant_id) VALUES (?1, ?2, ?3, ?4, ?5)",
            &.{ .{ .int = r.id }, .{ .int = r.owner }, .{ .int = r.public }, .{ .string = r.title }, .{ .int = r.tenant } },
        );
    }

    const backend = data.SqlxBackend{ .allocator = allocator, .client = &client };
    var orm: data.orm.Orm(data.SqlxBackend) = undefined;
    orm.backend = backend;
    const repo = data.Repository(SharedDoc){ .orm = &orm };

    var filtered = try repo.findPageFilteredForTenant(
        "tenant_id",
        allocator,
        1,
        "WHERE owner_id = ? OR is_public = 1",
        &.{.{ .int = 7 }},
        1,
        10,
    );
    defer if (filtered.arena) |*a| a.deinit();
    // Before the parentheses, `AND tenant_id = ?` bound to `is_public = 1` only,
    // so row 3 came back through `owner_id = ?`.
    try std.testing.expectEqual(@as(usize, 2), filtered.items.len);
    try std.testing.expectEqual(@as(usize, 2), filtered.total);
    for (filtered.items) |item| try std.testing.expectEqual(@as(i64, 1), item.tenant_id);
}

test "findPageFilteredUnscoped keeps the soft-delete predicate on every OR branch (sqlite)" {
    const allocator = std.testing.allocator;
    const data = @import("../data.zig");

    const SoftDoc = struct {
        pub const sql_table_name: []const u8 = "soft_doc";
        id: i64,
        owner_id: i64,
        is_public: i64,
        deleted: i64,
    };

    var client = try data.Client.open(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    _ = try client.exec(
        "CREATE TABLE soft_doc (id INTEGER PRIMARY KEY, owner_id INTEGER NOT NULL, is_public INTEGER NOT NULL, deleted INTEGER NOT NULL DEFAULT 0)",
        &.{},
    );
    _ = try client.exec(
        "INSERT INTO soft_doc (id, owner_id, is_public, deleted) VALUES (1, 7, 0, 0), (2, 7, 0, 1), (3, 8, 1, 0)",
        &.{},
    );

    const backend = data.SqlxBackend{ .allocator = allocator, .client = &client };
    var orm: data.orm.Orm(data.SqlxBackend) = undefined;
    orm.backend = backend;
    const repo = data.Repository(SoftDoc){ .orm = &orm };

    var filtered = try repo.findPageFiltered(allocator, "WHERE owner_id = ? OR is_public = 1", &.{.{ .int = 7 }}, 1, 10);
    defer if (filtered.arena) |*a| a.deinit();
    // Before the parentheses, row 2 (soft-deleted, same owner) came back through
    // the `owner_id = ?` branch.
    try std.testing.expectEqual(@as(usize, 2), filtered.items.len);
    for (filtered.items) |item| try std.testing.expectEqual(@as(i64, 0), item.deleted);
}

test "findAllForTenant works on soft-delete tenant models without duplicate WHERE (sqlite)" {
    const allocator = std.testing.allocator;
    const data = @import("../data.zig");

    const SoftTenantDoc = struct {
        pub const sql_table_name: []const u8 = "soft_tenant_doc";
        pub const sql_tenant_column: ?[]const u8 = "tenant_id";
        id: i64,
        tenant_id: i64,
        title: []const u8,
        deleted: i64,
    };

    var client = try data.Client.open(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    _ = try client.exec(
        "CREATE TABLE soft_tenant_doc (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, title TEXT NOT NULL, deleted INTEGER NOT NULL DEFAULT 0)",
        &.{},
    );
    _ = try client.exec(
        "INSERT INTO soft_tenant_doc (id, tenant_id, title, deleted) VALUES (1, 10, 'alive', 0), (2, 10, 'gone', 1), (3, 20, 'other', 0)",
        &.{},
    );

    const backend = data.SqlxBackend{ .allocator = allocator, .client = &client };
    var orm: data.orm.Orm(data.SqlxBackend) = undefined;
    orm.backend = backend;
    const repo = data.Repository(SoftTenantDoc){ .orm = &orm };

    var rows = try repo.findAllForTenant("tenant_id", 10);
    defer rows.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), rows.items.len);
    try std.testing.expectEqualStrings("alive", rows.items[0].title);
}

test "camelCase model with non-id primary key generates snake_case SQL across CRUD (sqlite)" {
    const allocator = std.testing.allocator;
    const data = @import("../data.zig");

    const CamelUser = struct {
        pub const sql_table_name: []const u8 = "camel_users";
        pub const sql_column_style = .camelCase;
        pub const sql_primary_key: []const u8 = "userId";
        userId: i64,
        displayName: []const u8,
        tenantId: i64,
    };

    const meta = Model(CamelUser);
    try std.testing.expectEqualStrings("userId", meta.primary_key);
    try std.testing.expectEqualStrings("user_id", meta.primary_key_column);

    var client = try data.Client.open(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    _ = try client.exec(
        "CREATE TABLE camel_users (user_id INTEGER PRIMARY KEY, display_name TEXT NOT NULL, tenant_id INTEGER NOT NULL)",
        &.{},
    );

    const backend = data.SqlxBackend{ .allocator = allocator, .client = &client };
    var orm: data.orm.Orm(data.SqlxBackend) = undefined;
    orm.backend = backend;
    const repo = data.Repository(CamelUser){ .orm = &orm };

    _ = try repo.insert(.{ .userId = 42, .displayName = "Alice", .tenantId = 7 });
    const found = (try repo.findById(@as(i64, 42))).?;
    defer allocator.free(found.displayName);
    try std.testing.expectEqual(@as(i64, 42), found.userId);
    try std.testing.expectEqualStrings("Alice", found.displayName);

    try repo.update(.{ .userId = 42, .displayName = "Alice Updated", .tenantId = 7 });
    const updated = (try repo.findByIdForTenant("tenant_id", 7, @as(i64, 42))).?;
    defer allocator.free(updated.displayName);
    try std.testing.expectEqualStrings("Alice Updated", updated.displayName);

    var batch = try repo.findByIds(allocator, &.{42});
    defer batch.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), batch.items.len);

    var page = try repo.findPageFiltered(allocator, "", &.{}, 1, 10);
    defer if (page.arena) |*a| a.deinit();
    try std.testing.expectEqual(@as(usize, 1), page.items.len);

    const del_n = try repo.deleteForTenant("tenant_id", 7, @as(i64, 42));
    try std.testing.expectEqual(@as(u64, 1), del_n);
}

test "sql_auto_timestamps persists wall-clock Unix seconds via SqlxBackend (sqlite)" {
    const allocator = std.testing.allocator;
    const data = @import("../data.zig");

    const AuditRow = struct {
        pub const sql_table_name: []const u8 = "audit_wall";
        pub const sql_auto_timestamps: bool = true;
        id: i64 = 0,
        note: []const u8,
        create_time: i64 = 0,
        update_time: i64 = 0,
    };

    var client = try data.Client.open(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    _ = try client.exec(
        "CREATE TABLE audit_wall (id INTEGER PRIMARY KEY AUTOINCREMENT, note TEXT NOT NULL, create_time INTEGER NOT NULL, update_time INTEGER NOT NULL)",
        &.{},
    );

    const backend = data.SqlxBackend{ .allocator = allocator, .client = &client };
    var orm: data.orm.Orm(data.SqlxBackend) = undefined;
    orm.backend = backend;
    const repo = data.Repository(AuditRow){ .orm = &orm };

    const wall_before = Time.wallClockSeconds(std.testing.io);
    const ins = try repo.insert(.{ .note = "hello" });
    const wall_after = Time.wallClockSeconds(std.testing.io);
    // Must be a real Unix epoch timestamp (>= 2023-11-14), never system uptime.
    try std.testing.expect(ins.create_time >= 1_700_000_000);
    try std.testing.expect(ins.create_time >= wall_before and ins.create_time <= wall_after + 1);
    try std.testing.expectEqual(ins.create_time, ins.update_time);
}

test "insertOmitNulls with all-null optional fields uses DEFAULT VALUES (sqlite)" {
    const allocator = std.testing.allocator;
    const data = @import("../data.zig");

    const AllOptional = struct {
        pub const sql_table_name: []const u8 = "all_opt";
        id: i64 = 0,
        label: ?[]const u8 = null,
    };

    var client = try data.Client.open(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    _ = try client.exec(
        "CREATE TABLE all_opt (id INTEGER PRIMARY KEY AUTOINCREMENT, label TEXT DEFAULT 'fallback')",
        &.{},
    );

    const backend = data.SqlxBackend{ .allocator = allocator, .client = &client };
    var orm: data.orm.Orm(data.SqlxBackend) = undefined;
    orm.backend = backend;
    const repo = data.Repository(AllOptional){ .orm = &orm };

    const inserted = try repo.insertOmitNulls(allocator, .{});
    try std.testing.expectEqual(@as(i64, 1), inserted.id);
    const found = (try repo.findById(@as(i64, 1))).?;
    defer if (found.label) |s| allocator.free(s);
    try std.testing.expectEqualStrings("fallback", found.label.?);
}

test "findPage rejects overflowing page/size without panicking and PostgreSQL insert uses RETURNING id" {
    const allocator = std.testing.allocator;
    const data = @import("../data.zig");

    const Item = struct {
        pub const sql_table_name: []const u8 = "items";
        id: i64 = 0,
        name: []const u8,
    };

    var client = try data.Client.open(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    _ = try client.exec("CREATE TABLE items (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL)", &.{});

    const backend = data.SqlxBackend{ .allocator = allocator, .client = &client };
    var orm: data.orm.Orm(data.SqlxBackend) = undefined;
    orm.backend = backend;
    const repo = data.Repository(Item){ .orm = &orm };

    try std.testing.expectError(error.InvalidInput, repo.findPage(std.math.maxInt(usize), 10));
    try std.testing.expectError(error.InvalidInput, repo.findPage(2, std.math.maxInt(usize)));

    // Verify PostgreSQL insert uses single-statement `INSERT ... RETURNING id`
    // rather than a separate cross-connection `SELECT lastval()`.
    const DummyTx = struct {};
    const PgCaptureBackend = struct {
        last_sql: ?[]const u8 = null,
        pub const Value = sqlx.Value;
        pub const ExecResult = sqlx.ExecResult;
        pub const Tx = DummyTx;
        pub fn fromOrmValue(v: OrmValue) Value {
            return switch (v) {
                .null => .null,
                .int => |i| .{ .int = i },
                .float => |f| .{ .float = f },
                .string => |s| .{ .string = s },
                .bool => |b| .{ .bool = b },
            };
        }
        pub fn dialect(_: @This()) sqlx.Driver {
            return .postgres;
        }
        pub fn queryRow(self: *@This(), comptime R: type, sql_str: []const u8, _: []const Value) !?R {
            self.last_sql = sql_str;
            if (@hasField(R, "id")) return R{ .id = 99 };
            return null;
        }
        pub fn queryRows(_: @This(), comptime R: type, _: []const u8, _: []const Value) !sqlx.QueryResult(R) {
            return error.NotImplemented;
        }
        pub fn exec(_: @This(), _: []const u8, _: []const Value) !ExecResult {
            return error.UnexpectedExecInsteadOfReturning;
        }
        pub fn beginTx(_: @This()) !DummyTx {
            return .{};
        }
        pub fn commitTx(_: @This(), _: *DummyTx) !void {}
        pub fn rollbackTx(_: @This(), _: *DummyTx) !void {}
        pub fn execTx(_: @This(), _: *DummyTx, _: []const u8, _: []const Value) !ExecResult {
            return .{ .rows_affected = 0, .last_insert_id = null };
        }
        pub fn queryRowTx(_: @This(), _: *DummyTx, comptime R: type, _: []const u8, _: []const Value) !?R {
            return null;
        }
        pub fn queryRowsTx(_: @This(), _: *DummyTx, comptime R: type, _: []const u8, _: []const Value) !sqlx.QueryResult(R) {
            return error.NotImplemented;
        }
    };
    const PgRefBackend = struct {
        allocator: std.mem.Allocator,
        inner: *PgCaptureBackend,
        pub const Value = sqlx.Value;
        pub const ExecResult = sqlx.ExecResult;
        pub const Tx = DummyTx;
        pub fn fromOrmValue(v: OrmValue) Value {
            return PgCaptureBackend.fromOrmValue(v);
        }
        pub fn dialect(self: @This()) sqlx.Driver {
            return self.inner.dialect();
        }
        pub fn queryRow(self: @This(), comptime R: type, sql_str: []const u8, args: []const Value) !?R {
            return self.inner.queryRow(R, sql_str, args);
        }
        pub fn queryRows(self: @This(), comptime R: type, sql_str: []const u8, args: []const Value) !sqlx.QueryResult(R) {
            return self.inner.queryRows(R, sql_str, args);
        }
        pub fn exec(self: @This(), sql_str: []const u8, args: []const Value) !ExecResult {
            return self.inner.exec(sql_str, args);
        }
        pub fn beginTx(self: @This()) !DummyTx {
            return self.inner.beginTx();
        }
        pub fn commitTx(self: @This(), tx: *DummyTx) !void {
            return self.inner.commitTx(tx);
        }
        pub fn rollbackTx(self: @This(), tx: *DummyTx) !void {
            return self.inner.rollbackTx(tx);
        }
        pub fn execTx(self: @This(), tx: *DummyTx, sql_str: []const u8, args: []const Value) !ExecResult {
            return self.inner.execTx(tx, sql_str, args);
        }
        pub fn queryRowTx(self: @This(), tx: *DummyTx, comptime R: type, sql_str: []const u8, args: []const Value) !?R {
            return self.inner.queryRowTx(tx, R, sql_str, args);
        }
        pub fn queryRowsTx(self: @This(), tx: *DummyTx, comptime R: type, sql_str: []const u8, args: []const Value) !sqlx.QueryResult(R) {
            return self.inner.queryRowsTx(tx, R, sql_str, args);
        }
    };
    var cap = PgCaptureBackend{};
    var pg_orm = Orm(PgRefBackend){ .backend = .{ .allocator = allocator, .inner = &cap } };
    const pg_repo = Orm(PgRefBackend).Repository(Item){ .orm = &pg_orm };
    const pg_row = try pg_repo.insert(.{ .name = "pg" });
    try std.testing.expectEqual(@as(i64, 99), pg_row.id);
    try std.testing.expect(cap.last_sql != null);
    try std.testing.expect(std.mem.endsWith(u8, cap.last_sql.?, " RETURNING id"));
}
