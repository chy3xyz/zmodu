//! `zmodu saas` — turn a SaaS business model (JSON) into a zmodu backend
//! module. Emits a tenant-scoped schema (`org_id` by default, or
//! `--tenant-column`) that is fed to the canonical `zmodu orm` pipeline:
//! model/persistence/service/api with ComptimeRouter routes, layered per
//! MODULE_LAYERS.md.
//!
//! Model shape (shared with the SolidStart frontend generator):
//!   { "entities": [ {
//!       "name": "orders",                                  // table + module
//!       "writeRole": "admin",                              // member | admin
//!       "fields": [ { "name": "customer", "type": "string", "required": true } ]
//!   } ] }
//! Field types: string | text | number | boolean | date

const std = @import("std");

const SqlType = enum { text, integer, real };

/// Target database for `emitSchemaSqlFor`. Auto-increment syntax and the
/// numeric types differ per server, and nothing downstream rewrites the DDL.
pub const Dialect = enum { sqlite, postgres, mysql };

const TypeMap = struct {
    auto_id: []const u8,
    text: []const u8,
    integer: []const u8,
    real: []const u8,
};

fn typeMapFor(dialect: Dialect) TypeMap {
    return switch (dialect) {
        .sqlite => .{
            .auto_id = "INTEGER PRIMARY KEY AUTOINCREMENT",
            .text = "TEXT",
            .integer = "INTEGER",
            .real = "REAL",
        },
        .postgres => .{
            .auto_id = "BIGSERIAL PRIMARY KEY",
            .text = "TEXT",
            .integer = "BIGINT",
            .real = "DOUBLE PRECISION",
        },
        .mysql => .{
            .auto_id = "BIGINT AUTO_INCREMENT PRIMARY KEY",
            .text = "TEXT",
            .integer = "BIGINT",
            .real = "DOUBLE",
        },
    };
}

fn sqlTypeFor(field_type: []const u8) !SqlType {
    if (std.mem.eql(u8, field_type, "string") or std.mem.eql(u8, field_type, "text")) return .text;
    // date is an i64 epoch in the generated model, so the column is INTEGER.
    if (std.mem.eql(u8, field_type, "number") or std.mem.eql(u8, field_type, "boolean") or std.mem.eql(u8, field_type, "date")) return .integer;
    return error.UnsupportedFieldType;
}

fn isIntField(field_type: []const u8) bool {
    return std.mem.eql(u8, field_type, "number") or std.mem.eql(u8, field_type, "date");
}

fn isIntegerLiteral(s: []const u8) bool {
    if (s.len == 0) return false;
    const digits = if (s[0] == '-') s[1..] else s;
    if (digits.len == 0) return false;
    if (digits.len > 1 and digits[0] == '0') return false;
    _ = std.fmt.parseInt(i64, s, 10) catch return false;
    return true;
}

fn validateFieldDefault(field_type: []const u8, default_value: []const u8) !void {
    if (isIntField(field_type)) {
        if (!isIntegerLiteral(default_value)) return error.InvalidModel;
        return;
    }
    if (std.mem.eql(u8, field_type, "boolean")) {
        if (!std.mem.eql(u8, default_value, "true") and !std.mem.eql(u8, default_value, "false")) return error.InvalidModel;
        return;
    }
    for (default_value) |c| {
        if (c == '"' or c == '\\' or c == '\n' or c == '\r') return error.InvalidModel;
    }
}

fn isSafeIdent(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    const c0 = name[0];
    if (!((c0 >= 'A' and c0 <= 'Z') or (c0 >= 'a' and c0 <= 'z') or c0 == '_')) return false;
    for (name[1..]) |c| {
        if (!((c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_')) return false;
    }
    return true;
}

pub fn isZigReserved(name: []const u8) bool {
    const keywords = [_][]const u8{ "addrspace", "align", "allowzero", "and", "anyframe", "anytype", "asm", "async", "await", "break", "callconv", "catch", "comptime", "const", "continue", "defer", "else", "enum", "errdefer", "error", "export", "extern", "fn", "for", "if", "inline", "linksection", "noalias", "nosuspend", "opaque", "or", "orelse", "packed", "pub", "resume", "return", "struct", "suspend", "switch", "test", "threadlocal", "try", "union", "unreachable", "usingnamespace", "var", "volatile", "while" };
    for (keywords) |kw| {
        if (std.mem.eql(u8, name, kw)) return true;
    }
    return false;
}

fn isBuiltinField(name: []const u8, tenant_column: []const u8) bool {
    return std.mem.eql(u8, name, "id") or
        std.mem.eql(u8, name, tenant_column) or
        std.mem.eql(u8, name, "created_at") or
        std.mem.eql(u8, name, "updated_at");
}

fn isReservedSqlIdent(name: []const u8) bool {
    const reserved = [_][]const u8{
        "order",  "group",   "user",    "table",   "index",      "select",     "from",   "where",
        "check",  "default", "primary", "foreign", "references", "constraint", "unique", "limit",
        "offset", "join",    "left",    "right",   "inner",      "outer",      "into",   "values",
        "set",    "by",      "having",  "union",   "all",        "distinct",   "null",   "on",
        "as",     "and",     "or",      "not",     "in",         "is",
    };
    for (reserved) |word| {
        if (std.ascii.eqlIgnoreCase(name, word)) return true;
    }
    return false;
}

fn identQuoteChar(dialect: Dialect) u8 {
    return if (dialect == .mysql) '`' else '"';
}

fn appendSqlIdent(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, dialect: Dialect, name: []const u8) !void {
    if (!isReservedSqlIdent(name)) {
        try buf.appendSlice(allocator, name);
        return;
    }
    const q = identQuoteChar(dialect);
    try buf.append(allocator, q);
    try buf.appendSlice(allocator, name);
    try buf.append(allocator, q);
}

fn appendSqlIdentZig(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, dialect: Dialect, name: []const u8) !void {
    if (!isReservedSqlIdent(name)) {
        try buf.appendSlice(allocator, name);
        return;
    }
    if (dialect == .mysql) {
        try buf.append(allocator, '`');
        try buf.appendSlice(allocator, name);
        try buf.append(allocator, '`');
        return;
    }
    try buf.appendSlice(allocator, "\\\"");
    try buf.appendSlice(allocator, name);
    try buf.appendSlice(allocator, "\\\"");
}

fn entityHasOwnerUserId(e: *const Entity, tenant_column: []const u8) bool {
    if (std.mem.eql(u8, tenant_column, "user_id")) return false;
    for (e.fields) |f| {
        if (std.mem.eql(u8, f.name, "user_id") and std.mem.eql(u8, f.field_type, "number")) return true;
    }
    return false;
}

/// Credential-like columns must not enter the default CRUD projection. This
/// generator has no DTO split, so reject the model instead of returning it.
fn isSensitiveSaasColumn(name: []const u8) bool {
    var buf: [128]u8 = undefined;
    if (name.len == 0 or name.len > buf.len) return true;
    for (name, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    const n = buf[0..name.len];
    if (std.mem.indexOf(u8, n, "password") != null) return true;
    if (std.mem.eql(u8, n, "passwd") or std.mem.endsWith(u8, n, "_passwd")) return true;
    if (std.mem.eql(u8, n, "pwd") or std.mem.endsWith(u8, n, "_pwd")) return true;
    if (std.mem.eql(u8, n, "ssn") or std.mem.endsWith(u8, n, "_ssn")) return true;
    if (std.mem.eql(u8, n, "secret") or std.mem.startsWith(u8, n, "secret_") or std.mem.endsWith(u8, n, "_secret")) return true;
    if (std.mem.indexOf(u8, n, "_secret_") != null) return true;
    if (std.mem.eql(u8, n, "token") or std.mem.eql(u8, n, "salt") or std.mem.eql(u8, n, "otp")) return true;
    if (std.mem.eql(u8, n, "api_key") or std.mem.eql(u8, n, "private_key")) return true;
    if (std.mem.eql(u8, n, "access_token") or std.mem.eql(u8, n, "refresh_token")) return true;
    if (std.mem.endsWith(u8, n, "_token") or std.mem.endsWith(u8, n, "_salt")) return true;
    var compact_buf: [128]u8 = undefined;
    var compact_len: usize = 0;
    for (n) |c| {
        if (c == '_') continue;
        compact_buf[compact_len] = c;
        compact_len += 1;
    }
    const compact = compact_buf[0..compact_len];
    if (std.mem.indexOf(u8, compact, "secret") != null) return true;
    if (std.mem.indexOf(u8, compact, "password") != null or std.mem.indexOf(u8, compact, "passwd") != null) return true;
    if (std.mem.eql(u8, compact, "pwd") or std.mem.endsWith(u8, compact, "pwd")) return true;
    if (std.mem.indexOf(u8, compact, "pwdhash") != null or std.mem.indexOf(u8, compact, "tokenhash") != null) return true;
    if (std.mem.eql(u8, compact, "ssn") or std.mem.endsWith(u8, compact, "ssn")) return true;
    if (std.mem.indexOf(u8, compact, "apikey") != null or std.mem.indexOf(u8, compact, "privatekey") != null) return true;
    if (std.mem.indexOf(u8, compact, "accesstoken") != null or std.mem.indexOf(u8, compact, "refreshtoken") != null) return true;
    if (std.mem.eql(u8, n, "pin") or std.mem.startsWith(u8, n, "pin_") or std.mem.endsWith(u8, n, "_pin")) return true;
    if (std.mem.eql(u8, compact, "pincode") or std.mem.startsWith(u8, compact, "pincode")) return true;
    if (std.mem.eql(u8, n, "cvv") or std.mem.startsWith(u8, n, "cvv") or std.mem.endsWith(u8, n, "_cvv")) return true;
    if (std.mem.eql(u8, n, "cvc") or std.mem.startsWith(u8, n, "cvc") or std.mem.endsWith(u8, n, "_cvc")) return true;
    if (std.mem.eql(u8, n, "jwt") or std.mem.endsWith(u8, n, "_jwt")) return true;
    if (std.mem.indexOf(u8, n, "passphrase") != null) return true;
    return false;
}
fn validateFieldName(name: []const u8, tenant_column: []const u8) !void {
    if (!isSafeIdent(name)) return error.InvalidModel;
    if (isZigReserved(name) or isBuiltinField(name, tenant_column)) return error.InvalidModel;
}

/// Convert a business model JSON document into CREATE TABLE SQL for the
/// `zmodu orm` pipeline, in SQLite's dialect (the historical default).
pub fn emitSchemaSql(allocator: std.mem.Allocator, model_json: []const u8) ![]const u8 {
    return emitSchemaSqlFor(allocator, model_json, .sqlite);
}

/// Convert a business model JSON document into CREATE TABLE SQL for `dialect`.
/// Each entity gets `org_id` as the tenant column.
pub fn emitSchemaSqlFor(allocator: std.mem.Allocator, model_json: []const u8, dialect: Dialect) ![]const u8 {
    return emitSchemaSqlForColumn(allocator, model_json, dialect, "org_id");
}

/// Convert a business model JSON document into CREATE TABLE SQL for `dialect`.
/// Each entity gets `tenant_column` as the tenant column.
///
/// The schema is applied by the application, not by the generator, so it has to
/// speak the server's dialect: `INTEGER PRIMARY KEY AUTOINCREMENT` is SQLite's
/// spelling and PostgreSQL / MySQL reject it (`zmodu saas --dialect postgres`).
pub fn emitSchemaSqlForColumn(allocator: std.mem.Allocator, model_json: []const u8, dialect: Dialect, tenant_column: []const u8) ![]const u8 {
    if (!isSafeIdent(tenant_column) or isZigReserved(tenant_column)) return error.InvalidModel;
    const types = typeMapFor(dialect);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, model_json, .{});
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return error.InvalidModel;
    const entities = root.object.get("entities") orelse return error.InvalidModel;
    if (entities != .array or entities.array.items.len == 0) return error.InvalidModel;

    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    for (entities.array.items, 0..) |ent, ei| {
        if (ent != .object) return error.InvalidModel;
        const name_v = ent.object.get("name") orelse return error.InvalidModel;
        if (name_v != .string) return error.InvalidModel;
        if (!isSafeIdent(name_v.string)) return error.InvalidModel;
        const fields_v = ent.object.get("fields") orelse return error.InvalidModel;
        if (fields_v != .array) return error.InvalidModel;
        for (entities.array.items[0..ei]) |prev| {
            if (prev != .object) continue;
            const prev_name = prev.object.get("name") orelse continue;
            if (prev_name == .string and std.mem.eql(u8, prev_name.string, name_v.string)) return error.InvalidModel;
        }

        try buf.appendSlice(allocator, "CREATE TABLE ");
        try appendSqlIdent(&buf, allocator, dialect, name_v.string);
        try buf.appendSlice(allocator, " (\n  id ");
        try buf.appendSlice(allocator, types.auto_id);
        try buf.appendSlice(allocator, ",\n  ");
        try appendSqlIdent(&buf, allocator, dialect, tenant_column);
        try buf.appendSlice(allocator, " ");
        try buf.appendSlice(allocator, types.integer);
        try buf.appendSlice(allocator, " NOT NULL,\n");
        for (fields_v.array.items, 0..) |f, fi| {
            if (f != .object) return error.InvalidModel;
            const fname = f.object.get("name") orelse return error.InvalidModel;
            const ftype = f.object.get("type") orelse return error.InvalidModel;
            if (fname != .string or ftype != .string) return error.InvalidModel;
            try validateFieldName(fname.string, tenant_column);
            for (fields_v.array.items[0..fi]) |prev_f| {
                if (prev_f != .object) continue;
                const prev_name = prev_f.object.get("name") orelse continue;
                if (prev_name == .string and std.mem.eql(u8, prev_name.string, fname.string)) return error.InvalidModel;
            }
            _ = try zigFieldType(ftype.string);
            if (f.object.get("default")) |d| {
                if (d != .string) return error.InvalidModel;
                try validateFieldDefault(ftype.string, d.string);
            }
            const sql_type = try sqlTypeFor(ftype.string);
            try buf.appendSlice(allocator, "  ");
            try appendSqlIdent(&buf, allocator, dialect, fname.string);
            try buf.appendSlice(allocator, " ");
            try buf.appendSlice(allocator, switch (sql_type) {
                .text => types.text,
                .integer => types.integer,
                .real => types.real,
            });
            // Generated models use non-optional fields with Zig defaults, so
            // every business column is NOT NULL. Optional SQL columns would
            // scan as NULL and fail the non-optional field type.
            try buf.appendSlice(allocator, " NOT NULL");
            try buf.appendSlice(allocator, ",\n");
        }
        try buf.appendSlice(allocator, "  created_at ");
        try buf.appendSlice(allocator, types.integer);
        try buf.appendSlice(allocator, " NOT NULL,\n  updated_at ");
        try buf.appendSlice(allocator, types.integer);
        try buf.appendSlice(allocator, " NOT NULL\n);\n\n");
    }
    return buf.toOwnedSlice(allocator);
}

fn appendPrint(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) !void {
    const s = try allocator.print(fmt, args);
    defer allocator.free(s);
    try buf.appendSlice(allocator, s);
}

fn zigFieldType(field_type: []const u8) ![]const u8 {
    if (std.mem.eql(u8, field_type, "string") or std.mem.eql(u8, field_type, "text")) return "[]const u8";
    if (std.mem.eql(u8, field_type, "number")) return "i64";
    if (std.mem.eql(u8, field_type, "boolean")) return "bool";
    if (std.mem.eql(u8, field_type, "date")) return "i64";
    return error.UnsupportedFieldType;
}

const Entity = struct {
    name: []const u8, // owned
    fields: []Field, // owned
};
const Field = struct {
    name: []const u8, // owned
    field_type: []const u8, // owned
    required: bool,
    default: ?[]const u8 = null, // owned when set
};

fn parseModel(allocator: std.mem.Allocator, model_json: []const u8) ![]Entity {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, model_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidModel;
    const entities_v = parsed.value.object.get("entities") orelse return error.InvalidModel;
    if (entities_v != .array) return error.InvalidModel;
    const entities = entities_v.array;
    var out = std.ArrayList(Entity).empty;
    errdefer {
        for (out.items) |*e| {
            allocator.free(e.name);
            for (e.fields) |f| {
                allocator.free(f.name);
                allocator.free(f.field_type);
                if (f.default) |d| allocator.free(d);
            }
            allocator.free(e.fields);
        }
        out.deinit(allocator);
    }
    for (entities.items) |ent| {
        if (ent != .object) return error.InvalidModel;
        const name_v = ent.object.get("name") orelse return error.InvalidModel;
        if (name_v != .string) return error.InvalidModel;
        if (!isSafeIdent(name_v.string)) return error.InvalidModel;
        const farr_v = ent.object.get("fields") orelse return error.InvalidModel;
        if (farr_v != .array) return error.InvalidModel;
        for (out.items) |prev| {
            if (std.mem.eql(u8, prev.name, name_v.string)) return error.InvalidModel;
        }
        const name = try allocator.dupe(u8, name_v.string);
        errdefer allocator.free(name);
        const farr = farr_v.array;
        const fields = try allocator.alloc(Field, farr.items.len);
        errdefer allocator.free(fields);
        var done: usize = 0;
        errdefer for (fields[0..done]) |f| {
            allocator.free(f.name);
            allocator.free(f.field_type);
            if (f.default) |d| allocator.free(d);
        };
        for (farr.items, 0..) |f, i| {
            if (f != .object) return error.InvalidModel;
            const fname_v = f.object.get("name") orelse return error.InvalidModel;
            const ftype_v = f.object.get("type") orelse return error.InvalidModel;
            if (fname_v != .string or ftype_v != .string) return error.InvalidModel;
            if (!isSafeIdent(fname_v.string) or isZigReserved(fname_v.string)) return error.InvalidModel;
            if (isSensitiveSaasColumn(fname_v.string)) return error.SensitiveColumnUnsupported;
            if (std.mem.eql(u8, fname_v.string, "id") or std.mem.eql(u8, fname_v.string, "created_at") or std.mem.eql(u8, fname_v.string, "updated_at")) return error.InvalidModel;
            for (fields[0..i]) |prev| {
                if (std.mem.eql(u8, prev.name, fname_v.string)) return error.InvalidModel;
            }
            _ = try zigFieldType(ftype_v.string);
            const fname = try allocator.dupe(u8, fname_v.string);
            errdefer allocator.free(fname);
            const ftype = try allocator.dupe(u8, ftype_v.string);
            errdefer allocator.free(ftype);
            var def: ?[]const u8 = null;
            if (f.object.get("default")) |d| {
                if (d != .string) return error.InvalidModel;
                try validateFieldDefault(ftype, d.string);
                def = try allocator.dupe(u8, d.string);
            }
            fields[i] = .{
                .name = fname,
                .field_type = ftype,
                .required = if (f.object.get("required")) |r| (r == .bool and r.bool) else false,
                .default = def,
            };
            done = i + 1;
        }
        try out.append(allocator, .{ .name = name, .fields = fields });
    }
    return out.toOwnedSlice(allocator);
}

fn pascal(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    var cap_next = true;
    for (name) |c| {
        if (c == '-' or c == '_') {
            cap_next = true;
            continue;
        }
        try buf.append(allocator, if (cap_next) std.ascii.toUpper(c) else c);
        cap_next = false;
    }
    return buf.toOwnedSlice(allocator);
}

fn emitModel(allocator: std.mem.Allocator, e: *const Entity, P: []const u8, tenant_column: []const u8) ![]const u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "//! Generated by zmodu saas — ");
    try buf.appendSlice(allocator, e.name);
    try buf.appendSlice(allocator, " model\nconst std = @import(\"std\");\n\npub const ");
    try buf.appendSlice(allocator, P);
    try buf.appendSlice(allocator, " = struct {\n    pub const sql_tenant_column: ?[]const u8 = \"");
    try buf.appendSlice(allocator, tenant_column);
    try buf.appendSlice(allocator, "\";\n    id: i64 = 0,\n    ");
    try buf.appendSlice(allocator, tenant_column);
    try buf.appendSlice(allocator, ": i64 = 0,\n");
    for (e.fields) |f| {
        try buf.appendSlice(allocator, "    ");
        try buf.appendSlice(allocator, f.name);
        try buf.appendSlice(allocator, ": ");
        try buf.appendSlice(allocator, try zigFieldType(f.field_type));
        if (f.default) |d| {
            if (std.mem.eql(u8, f.field_type, "boolean")) {
                try buf.appendSlice(allocator, " = ");
                try buf.appendSlice(allocator, if (std.mem.eql(u8, d, "true")) "true" else "false");
            } else if (isIntField(f.field_type)) {
                try buf.appendSlice(allocator, " = ");
                try buf.appendSlice(allocator, d);
            } else {
                try buf.appendSlice(allocator, " = \"");
                try buf.appendSlice(allocator, d);
                try buf.appendSlice(allocator, "\"");
            }
        } else if (std.mem.eql(u8, f.field_type, "boolean")) {
            try buf.appendSlice(allocator, " = false");
        } else if (std.mem.eql(u8, f.field_type, "number") or std.mem.eql(u8, f.field_type, "date")) {
            try buf.appendSlice(allocator, " = 0");
        } else if (std.mem.eql(u8, f.field_type, "text") or std.mem.eql(u8, f.field_type, "string")) {
            try buf.appendSlice(allocator, " = \"\"");
        }
        try buf.appendSlice(allocator, ",\n");
    }
    try buf.appendSlice(allocator, "    created_at: i64 = 0,\n    updated_at: i64 = 0,\n};\n");
    return buf.toOwnedSlice(allocator);
}

/// Generate a scan expression for one field at `row.values[idx]`:
/// returns the Zig expression producing the field value (owned via allocator).
fn emitPersistence(allocator: std.mem.Allocator, e: *const Entity, P: []const u8, tenant_column: []const u8, dialect: Dialect) ![]const u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    const col_list = blk: {
        var cb = std.ArrayList(u8).empty;
        errdefer cb.deinit(allocator);
        for (e.fields, 0..) |f, i| {
            if (i > 0) try cb.appendSlice(allocator, ", ");
            try appendSqlIdentZig(&cb, allocator, dialect, f.name);
        }
        break :blk try cb.toOwnedSlice(allocator);
    };
    const table_sql = blk: {
        var tb = std.ArrayList(u8).empty;
        errdefer tb.deinit(allocator);
        try appendSqlIdentZig(&tb, allocator, dialect, e.name);
        break :blk try tb.toOwnedSlice(allocator);
    };
    defer allocator.free(table_sql);
    const tenant_sql = blk: {
        var tb = std.ArrayList(u8).empty;
        errdefer tb.deinit(allocator);
        try appendSqlIdentZig(&tb, allocator, dialect, tenant_column);
        break :blk try tb.toOwnedSlice(allocator);
    };
    defer allocator.free(tenant_sql);
    defer allocator.free(col_list);

    try appendPrint(allocator, &buf, "//! Generated by zmodu saas — {s} persistence (tenant-scoped, parameterized)\n", .{e.name});
    try buf.appendSlice(allocator,
        \\const std = @import("std");
        \\const data = @import("zmodu").data;
        \\const Time = @import("zmodu").Time;
        \\const model = @import("model.zig");
        \\
        \\pub const
    );
    try buf.appendSlice(allocator, " ");
    try buf.appendSlice(allocator, P);
    try buf.appendSlice(allocator, "Persistence = struct {\n    backend: *data.SqlxBackend,\n\n    pub fn init(b: *data.SqlxBackend) ");
    try buf.appendSlice(allocator, P);
    try buf.appendSlice(allocator, "Persistence {\n");
    try buf.appendSlice(allocator, "        return .{ .backend = b };\n");
    try buf.appendSlice(allocator, "    }\n\n");

    // list
    try appendPrint(allocator, &buf, "    pub fn list(self: *@This(), org_id: i64, page: usize, size: usize, sort: ?data.SortSpec) !data.ResultSet(model.{s}) {{\n", .{P});
    try buf.appendSlice(allocator, "        const total = (try self.backend.client.queryRow(struct { total: i64 }, \"SELECT COUNT(*) AS total FROM ");
    try buf.appendSlice(allocator, table_sql);
    try buf.appendSlice(allocator, " WHERE ");
    try buf.appendSlice(allocator, tenant_sql);
    try buf.appendSlice(allocator, " = ?\", &.{ .{ .int = org_id } })).total;\n");
    try buf.appendSlice(allocator, "        var sql_buf: [512]u8 = undefined;\n        const sql = if (sort) |s| blk: {\n            break :blk std.fmt.bufPrint(&sql_buf, \"SELECT id, ");
    try buf.appendSlice(allocator, tenant_sql);
    try buf.appendSlice(allocator, ", ");
    try buf.appendSlice(allocator, col_list);
    try buf.appendSlice(allocator, ", created_at, updated_at FROM ");
    try buf.appendSlice(allocator, table_sql);
    try buf.appendSlice(allocator, " WHERE ");
    try buf.appendSlice(allocator, tenant_sql);
    try buf.appendSlice(allocator, " = ? ORDER BY {s} {s} LIMIT ? OFFSET ?\", .{ s.column, if (s.desc) \"DESC\" else \"ASC\" }) catch return error.InvalidInput;\n        } else \"SELECT id, ");
    try buf.appendSlice(allocator, tenant_sql);
    try buf.appendSlice(allocator, ", ");
    try buf.appendSlice(allocator, col_list);
    try buf.appendSlice(allocator, ", created_at, updated_at FROM ");
    try buf.appendSlice(allocator, table_sql);
    try buf.appendSlice(allocator, " WHERE ");
    try buf.appendSlice(allocator, tenant_sql);
    try buf.appendSlice(allocator, " = ? ORDER BY id DESC LIMIT ? OFFSET ?\";\n");
    try buf.appendSlice(allocator, "        var result = try self.backend.client.queryRows(model.");
    try buf.appendSlice(allocator, P);
    try buf.appendSlice(allocator, ", sql, &.{ .{ .int = org_id }, .{ .int = @intCast(size) }, .{ .int = @intCast((page -| 1) * size) } });\n");
    try buf.appendSlice(allocator,
        \\        const take = result.take();
        \\        return .{ .items = take.items, .total = @intCast(total), .arena = take.arena };
        \\    }
        \\
    );

    if (entityHasOwnerUserId(e, tenant_column)) {
        try appendPrint(allocator, &buf, "    pub fn listByUser(self: *@This(), org_id: i64, page: usize, size: usize, sort: ?data.SortSpec, user_id: i64) !data.ResultSet(model.{s}) {{\n", .{P});
        try buf.appendSlice(allocator, "        const total = (try self.backend.client.queryRow(struct { total: i64 }, \"SELECT COUNT(*) AS total FROM ");
        try buf.appendSlice(allocator, table_sql);
        try buf.appendSlice(allocator, " WHERE ");
        try buf.appendSlice(allocator, tenant_sql);
        try buf.appendSlice(allocator, " = ? AND user_id = ?\", &.{ .{ .int = org_id }, .{ .int = user_id } })).total;\n");
        try buf.appendSlice(allocator, "        var sql_buf: [768]u8 = undefined;\n        const sql = if (sort) |s| blk: {\n            break :blk std.fmt.bufPrint(&sql_buf, \"SELECT id, ");
        try buf.appendSlice(allocator, tenant_sql);
        try buf.appendSlice(allocator, ", ");
        try buf.appendSlice(allocator, col_list);
        try buf.appendSlice(allocator, ", created_at, updated_at FROM ");
        try buf.appendSlice(allocator, table_sql);
        try buf.appendSlice(allocator, " WHERE ");
        try buf.appendSlice(allocator, tenant_sql);
        try buf.appendSlice(allocator, " = ? AND user_id = ? ORDER BY {s} {s} LIMIT ? OFFSET ?\", .{ s.column, if (s.desc) \"DESC\" else \"ASC\" }) catch return error.InvalidInput;\n        } else \"SELECT id, ");
        try buf.appendSlice(allocator, tenant_sql);
        try buf.appendSlice(allocator, ", ");
        try buf.appendSlice(allocator, col_list);
        try buf.appendSlice(allocator, ", created_at, updated_at FROM ");
        try buf.appendSlice(allocator, table_sql);
        try buf.appendSlice(allocator, " WHERE ");
        try buf.appendSlice(allocator, tenant_sql);
        try buf.appendSlice(allocator, " = ? AND user_id = ? ORDER BY id DESC LIMIT ? OFFSET ?\";\n");
        try buf.appendSlice(allocator, "        var result = try self.backend.client.queryRows(model.");
        try buf.appendSlice(allocator, P);
        try buf.appendSlice(allocator, ", sql, &.{ .{ .int = org_id }, .{ .int = user_id }, .{ .int = @intCast(size) }, .{ .int = @intCast((page -| 1) * size) } });\n");
        try buf.appendSlice(allocator,
            \\        const take = result.take();
            \\        return .{ .items = take.items, .total = @intCast(total), .arena = take.arena };
            \\    }
            \\
        );
    }

    // get
    try appendPrint(allocator, &buf, "    pub fn get(self: *@This(), allocator: std.mem.Allocator, org_id: i64, id: i64) !?model.{s} {{\n", .{P});
    try buf.appendSlice(allocator,
        \\        const rows = try self.backend.client.queryRowsSlice(allocator, model.
    );
    try buf.appendSlice(allocator, P);
    try buf.appendSlice(allocator, ", \"SELECT id, ");
    try buf.appendSlice(allocator, tenant_sql);
    try buf.appendSlice(allocator, ", ");
    try buf.appendSlice(allocator, col_list);
    try buf.appendSlice(allocator, ", created_at, updated_at FROM ");
    try buf.appendSlice(allocator, table_sql);
    try buf.appendSlice(allocator, " WHERE ");
    try buf.appendSlice(allocator, tenant_sql);
    try buf.appendSlice(allocator, " = ? AND id = ? LIMIT 1\", &.{ .{ .int = org_id }, .{ .int = id } });\n");
    try buf.appendSlice(allocator,
        \\        if (rows.len == 0) {
        \\            allocator.free(rows);
        \\            return null;
        \\        }
        \\        const result = rows[0];
        \\        for (rows[1..]) |item| data.sqlx.freeScanned(allocator, model.
    );
    try buf.appendSlice(allocator, P);
    try buf.appendSlice(allocator, ", item);\n        allocator.free(rows);\n        return result;\n    }\n\n");

    // create
    try appendPrint(allocator, &buf, "    pub fn create(self: *@This(), e: model.{s}) !i64 {{\n", .{P});
    try buf.appendSlice(allocator, "        const now = Time.wallClockSeconds(self.backend.client.io);\n        const result = try self.backend.client.exec(\"INSERT INTO ");
    try buf.appendSlice(allocator, table_sql);
    try buf.appendSlice(allocator, " (");
    try buf.appendSlice(allocator, tenant_sql);
    try buf.appendSlice(allocator, ", ");
    try buf.appendSlice(allocator, col_list);
    try buf.appendSlice(allocator, ", created_at, updated_at) VALUES (?, ");
    for (e.fields) |_| try buf.appendSlice(allocator, "?, ");
    try buf.appendSlice(allocator, "?, ?)\", &.{ .{ .int = e.");
    try buf.appendSlice(allocator, tenant_column);
    try buf.appendSlice(allocator, " }");
    for (e.fields) |f| {
        if (isIntField(f.field_type)) {
            try buf.appendSlice(allocator, ", .{ .int = e.");
            try buf.appendSlice(allocator, f.name);
            try buf.appendSlice(allocator, " }");
        } else if (std.mem.eql(u8, f.field_type, "boolean")) {
            try buf.appendSlice(allocator, ", .{ .bool = e.");
            try buf.appendSlice(allocator, f.name);
            try buf.appendSlice(allocator, " }");
        } else {
            try buf.appendSlice(allocator, ", .{ .string = e.");
            try buf.appendSlice(allocator, f.name);
            try buf.appendSlice(allocator, " }");
        }
    }
    try buf.appendSlice(allocator, ", .{ .int = now }, .{ .int = now } });\n        return result.last_insert_id orelse 0;\n    }\n\n");

    // update
    try appendPrint(allocator, &buf, "    pub fn update(self: *@This(), e: model.{s}, org_id: i64) !void {{\n", .{P});
    try buf.appendSlice(allocator, "        const now = Time.wallClockSeconds(self.backend.client.io);\n        _ = try self.backend.client.exec(\"UPDATE ");
    try buf.appendSlice(allocator, table_sql);
    try buf.appendSlice(allocator, " SET ");
    for (e.fields, 0..) |f, i| {
        if (i > 0) try buf.appendSlice(allocator, ", ");
        try appendSqlIdentZig(&buf, allocator, dialect, f.name);
        try buf.appendSlice(allocator, " = ?");
    }
    try buf.appendSlice(allocator, ", updated_at = ? WHERE id = ? AND ");
    try buf.appendSlice(allocator, tenant_sql);
    try buf.appendSlice(allocator, " = ?\", &.{");
    for (e.fields) |f| {
        if (isIntField(f.field_type)) {
            try buf.appendSlice(allocator, " .{ .int = e.");
            try buf.appendSlice(allocator, f.name);
            try buf.appendSlice(allocator, " },");
        } else if (std.mem.eql(u8, f.field_type, "boolean")) {
            try buf.appendSlice(allocator, " .{ .bool = e.");
            try buf.appendSlice(allocator, f.name);
            try buf.appendSlice(allocator, " },");
        } else {
            try buf.appendSlice(allocator, " .{ .string = e.");
            try buf.appendSlice(allocator, f.name);
            try buf.appendSlice(allocator, " },");
        }
    }
    try buf.appendSlice(allocator, " .{ .int = now }, .{ .int = e.id }, .{ .int = org_id } });\n    }\n\n");

    // delete
    try appendPrint(allocator, &buf, "    pub fn delete(self: *@This(), org_id: i64, id: i64) !void {{\n", .{});
    try buf.appendSlice(allocator, "        _ = try self.backend.client.exec(\"DELETE FROM ");
    try buf.appendSlice(allocator, table_sql);
    try buf.appendSlice(allocator, " WHERE id = ? AND ");
    try buf.appendSlice(allocator, tenant_sql);
    try buf.appendSlice(allocator, " = ?\", &.{ .{ .int = id }, .{ .int = org_id } });\n    }\n\n");

    try buf.appendSlice(allocator, "};\n");
    return buf.toOwnedSlice(allocator);
}

fn emitService(allocator: std.mem.Allocator, e: *const Entity, P: []const u8, tenant_column: []const u8) ![]const u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try appendPrint(allocator, &buf, "//! Generated by zmodu saas — {s} service (CrudService event-source composition)\n", .{e.name});
    try buf.appendSlice(allocator,
        \\const std = @import("std");
        \\const zmodu = @import("zmodu");
        \\const model = @import("model.zig");
        \\const persistence = @import("persistence.zig");
        \\
        \\pub const
    );
    try buf.appendSlice(allocator, " ");
    try buf.appendSlice(allocator, P);
    try buf.appendSlice(allocator, "Service = struct {\n");
    try appendPrint(allocator, &buf, "    pub const module_name = \"{s}\";\n", .{e.name});
    try appendPrint(allocator, &buf, "    pub const nest = .{{\"{s}\"}};\n", .{e.name});
    try appendPrint(allocator, &buf, "    pub const impl = zmodu.data.CrudService(model.{s}, persistence.{s}Persistence);\n", .{ P, P });
    try buf.appendSlice(allocator, "    crud: impl,\n    persistence: *persistence.");
    try buf.appendSlice(allocator, P);
    try buf.appendSlice(allocator, "Persistence,\n\n");
    try buf.appendSlice(allocator, "    pub fn init(p: *persistence.");
    try buf.appendSlice(allocator, P);
    try buf.appendSlice(allocator, "Persistence) @This() {\n        var self: @This() = .{ .crud = impl.init(p), .persistence = p };\n        self.crud.validate = &validate;\n        return self;\n    }\n\n");
    if (entityHasOwnerUserId(e, tenant_column)) {
        try appendPrint(allocator, &buf, "    pub fn listByUser(self: *@This(), org_id: i64, page: usize, size: usize, sort: ?zmodu.data.SortSpec, user_id: i64) !zmodu.data.ResultSet(model.{s}) {{\n", .{P});
        try buf.appendSlice(allocator, "        return self.persistence.listByUser(org_id, page, size, sort, user_id);\n    }\n\n");
    }

    try appendPrint(allocator, &buf, "    pub fn validate(e: model.{s}) anyerror!void {{\n", .{P});
    var uses_entity = false;
    for (e.fields) |f| {
        if (f.required and (std.mem.eql(u8, f.field_type, "string") or std.mem.eql(u8, f.field_type, "text"))) {
            uses_entity = true;
            try buf.appendSlice(allocator, "        if (e.");
            try buf.appendSlice(allocator, f.name);
            try buf.appendSlice(allocator, ".len == 0) return error.ValidationFailed;\n");
        }
    }
    if (!uses_entity) try buf.appendSlice(allocator, "        _ = e;\n");
    try buf.appendSlice(allocator,
        \\    }
        \\
        \\    /// Multi-statement atomic writes: runs `f` inside a transaction
        \\    /// (rollback on error) — custom business methods needing cross-table
        \\    /// consistency use this instead of hand-rolling begin/commit/rollback.
        \\    pub fn transact(self: *@This(), comptime T: type, f: *const fn (*zmodu.data.sqlx.Transaction) zmodu.ZmoduError!T) zmodu.ZmoduError!T {
        \\        return self.persistence.backend.client.transact(T, f);
        \\    }
        \\    pub fn transactWith(self: *@This(), comptime T: type, comptime Ctx: type, ctx: Ctx, f: *const fn (*zmodu.data.sqlx.Transaction, Ctx) zmodu.ZmoduError!T) zmodu.ZmoduError!T {
        \\        return self.persistence.backend.client.transactWith(T, Ctx, ctx, f);
        \\    }
        \\};
        \\
    );
    return buf.toOwnedSlice(allocator);
}

fn emitApi(allocator: std.mem.Allocator, e: *const Entity, P: []const u8, tenant_column: []const u8) ![]const u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try appendPrint(allocator, &buf, "//! Generated by zmodu saas — {s} API (autoCrud: tenant-scoped CRUD, JWT, paged)\n", .{e.name});
    try buf.appendSlice(allocator,
        \\const zmodu = @import("zmodu");
        \\const model = @import("model.zig");
        \\const service = @import("service.zig");
        \\
        \\pub const
    );
    try buf.appendSlice(allocator, " ");
    try buf.appendSlice(allocator, P);
    try buf.appendSlice(allocator, "Api = zmodu.http.CrudApi(model.");
    try buf.appendSlice(allocator, P);
    try buf.appendSlice(allocator, ", service.");
    try buf.appendSlice(allocator, P);
    try buf.appendSlice(allocator, "Service, ");
    if (entityHasOwnerUserId(e, tenant_column)) {
        try buf.appendSlice(allocator, ".{ .owner_user = true }");
    } else {
        try buf.appendSlice(allocator, ".{}");
    }
    try buf.appendSlice(allocator, ");\n");
    return buf.toOwnedSlice(allocator);
}

fn emitTests(allocator: std.mem.Allocator, e: *const Entity, P: []const u8, tenant_column: []const u8) ![]const u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try appendPrint(allocator, &buf, "//! Generated by zmodu saas — {s} smoke test (in-memory sqlite)\n", .{e.name});
    try buf.appendSlice(allocator,
        \\const std = @import("std");
        \\const zmodu = @import("zmodu");
        \\const model = @import("model.zig");
        \\const persistence = @import("persistence.zig");
        \\const service = @import("service.zig");
        \\
    );
    try appendPrint(allocator, &buf, "test \"{s} persistence + CrudService round-trip\" {{\n", .{e.name});
    try buf.appendSlice(allocator,
        \\    const allocator = std.testing.allocator;
        \\    var client = zmodu.data.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
        \\    defer client.deinit();
        \\    try client.connect();
        \\    _ = try client.exec("CREATE TABLE
    );
    try buf.appendSlice(allocator, " ");
    try appendSqlIdentZig(&buf, allocator, .sqlite, e.name);
    try buf.appendSlice(allocator, " (id INTEGER PRIMARY KEY AUTOINCREMENT, ");
    try appendSqlIdentZig(&buf, allocator, .sqlite, tenant_column);
    try buf.appendSlice(allocator, " INTEGER NOT NULL, ");
    for (e.fields) |f| {
        try appendSqlIdentZig(&buf, allocator, .sqlite, f.name);
        try buf.appendSlice(allocator, " ");
        if (isIntField(f.field_type) or std.mem.eql(u8, f.field_type, "boolean")) {
            try buf.appendSlice(allocator, "INTEGER");
        } else {
            try buf.appendSlice(allocator, "TEXT");
        }
        try buf.appendSlice(allocator, " NOT NULL, ");
    }
    try buf.appendSlice(allocator, "created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL)\", &.{});\n\n");
    try buf.appendSlice(allocator,
        \\    var backend = zmodu.data.SqlxBackend{ .allocator = allocator, .client = &client };
        \\    var persist = persistence.
    );
    try buf.appendSlice(allocator, P);
    try buf.appendSlice(allocator, "Persistence.init(&backend);\n    var svc = service.");
    try buf.appendSlice(allocator, P);
    try buf.appendSlice(allocator, "Service.init(&persist);\n\n");
    try buf.appendSlice(allocator,
        \\    var bus = zmodu.ThreadSafeEventBus(zmodu.data.CrudEvent(model.
    );
    try buf.appendSlice(allocator, P);
    try buf.appendSlice(allocator,
        \\)).init(allocator, std.testing.io);
        \\    defer bus.deinit();
        \\    svc.crud.setEventBus(&bus);
        \\
    );
    // create with sample values (validate hook runs for required strings)
    try buf.appendSlice(allocator, "    const id = try svc.crud.create(.{ .");
    try buf.appendSlice(allocator, tenant_column);
    try buf.appendSlice(allocator, " = 1, ");
    for (e.fields) |f| {
        try buf.appendSlice(allocator, ".");
        try buf.appendSlice(allocator, f.name);
        try buf.appendSlice(allocator, " = ");
        if (isIntField(f.field_type)) {
            try buf.appendSlice(allocator, "100");
        } else if (std.mem.eql(u8, f.field_type, "boolean")) {
            try buf.appendSlice(allocator, "true");
        } else {
            try buf.appendSlice(allocator, "\"alice\"");
        }
        try buf.appendSlice(allocator, ", ");
    }
    try buf.appendSlice(allocator, "});\n");
    try buf.appendSlice(allocator,
        \\    try std.testing.expect(id > 0);
        \\    try std.testing.expectEqual(@as(u64, 1), bus.publishedCount());
        \\
        \\    var items = try svc.crud.list(1, 1, 10, null);
        \\    defer items.deinit(allocator);
        \\    try std.testing.expectEqual(@as(usize, 1), items.items.len);
        \\
        \\    const got = (try svc.crud.get(allocator, 1, id)).?;
        \\    defer zmodu.data.sqlx.freeScanned(allocator, model.
    );
    try buf.appendSlice(allocator, P);
    try buf.appendSlice(allocator,
        \\, got);
        \\    try std.testing.expectEqual(id, got.id);
        \\
        \\    var updated = got;
        \\    updated.
    );
    try buf.appendSlice(allocator, tenant_column);
    try buf.appendSlice(allocator,
        \\ = 1;
        \\    try svc.crud.update(updated, 1);
        \\    try std.testing.expectEqual(@as(u64, 2), bus.publishedCount());
        \\
        \\    try svc.crud.delete(1, id);
        \\    try std.testing.expectEqual(@as(u64, 3), bus.publishedCount());
        \\
        \\    const tx_id = try svc.transact(i64, struct {
        \\        fn f(tx: *zmodu.data.sqlx.Transaction) zmodu.ZmoduError!i64 {
        \\            _ = tx;
        \\            return 42;
        \\        }
        \\    }.f);
        \\    try std.testing.expectEqual(@as(i64, 42), tx_id);
        \\}
        \\
    );
    // negative validation test when a required string/text field exists
    var has_required_string = false;
    for (e.fields) |f| {
        if (f.required and (std.mem.eql(u8, f.field_type, "string") or std.mem.eql(u8, f.field_type, "text"))) {
            has_required_string = true;
            break;
        }
    }
    if (has_required_string) {
        var required_field: []const u8 = "";
        for (e.fields) |f| {
            if (f.required and (std.mem.eql(u8, f.field_type, "string") or std.mem.eql(u8, f.field_type, "text"))) {
                required_field = f.name;
                break;
            }
        }
        try appendPrint(allocator, &buf, "test \"{s} validate rejects empty required fields\" {{\n", .{e.name});
        try buf.appendSlice(allocator,
            \\    const allocator = std.testing.allocator;
            \\    var client = zmodu.data.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
            \\    defer client.deinit();
            \\    try client.connect();
            \\    var backend = zmodu.data.SqlxBackend{ .allocator = allocator, .client = &client };
            \\    var persist = persistence.
        );
        try buf.appendSlice(allocator, P);
        try buf.appendSlice(allocator, "Persistence.init(&backend);\n    var svc = service.");
        try buf.appendSlice(allocator, P);
        try buf.appendSlice(allocator,
            \\Service.init(&persist);
            \\    try std.testing.expectError(error.ValidationFailed, svc.crud.create(.{ .
        );
        try buf.appendSlice(allocator, tenant_column);
        try buf.appendSlice(allocator,
            \\ = 1, .
        );
        try buf.appendSlice(allocator, required_field);
        try buf.appendSlice(allocator,
            \\ = "" }));
            \\}
            \\
        );
    }
    return buf.toOwnedSlice(allocator);
}

fn emitModuleAndRoot(allocator: std.mem.Allocator, e: *const Entity) !struct { module: []const u8, root: []const u8 } {
    var mb = std.ArrayList(u8).empty;
    errdefer mb.deinit(allocator);
    try appendPrint(allocator, &mb, "//! Generated by zmodu saas — {s} module\n", .{e.name});
    try mb.appendSlice(allocator, "const zmodu = @import(\"zmodu\");\npub const info = zmodu.api.Module{\n    .name = \"");
    try mb.appendSlice(allocator, e.name);
    try mb.appendSlice(allocator, "\",\n    .description = \"");
    try mb.appendSlice(allocator, e.name);
    try mb.appendSlice(allocator, " business module\",\n    .dependencies = &.{},\n};\npub fn init() !void {}\npub fn deinit() void {}\n");
    var rb = std.ArrayList(u8).empty;
    errdefer rb.deinit(allocator);
    try rb.appendSlice(allocator,
        \\pub const model = @import("model.zig");
        \\pub const persistence = @import("persistence.zig");
        \\pub const service = @import("service.zig");
        \\pub const api = @import("api.zig");
        \\
    );
    return .{ .module = try mb.toOwnedSlice(allocator), .root = try rb.toOwnedSlice(allocator) };
}

/// Generate the six-file business module for one entity into `out_dir/<name>/`.
pub fn generateModule(
    io: std.Io,
    allocator: std.mem.Allocator,
    model_json: []const u8,
    out_dir: []const u8,
    tenant_column: []const u8,
    dialect: Dialect,
    force: bool,
) !void {
    if (!isSafeIdent(tenant_column) or isZigReserved(tenant_column)) return error.InvalidModel;
    const entities = try parseModel(allocator, model_json);
    defer {
        for (entities) |*e| {
            allocator.free(e.name);
            for (e.fields) |f| {
                allocator.free(f.name);
                allocator.free(f.field_type);
                if (f.default) |d| allocator.free(d);
            }
            allocator.free(e.fields);
        }
        allocator.free(entities);
    }
    for (entities) |e| {
        for (e.fields) |f| try validateFieldName(f.name, tenant_column);
    }

    for (entities) |*e| {
        const P = try pascal(allocator, e.name);
        defer allocator.free(P);
        const mod_dir = try std.fs.path.join(allocator, &.{ out_dir, e.name });
        defer allocator.free(mod_dir);
        // Best-effort: the createFile per member below fails with the same
        // underlying error and the full path in hand.
        std.Io.Dir.cwd().createDirPath(io, mod_dir) catch |err| {
            std.log.debug("zmodu saas: createDirPath({s}) failed ({s})", .{ mod_dir, @errorName(err) });
        };

        try writeModFile(io, allocator, mod_dir, "model.zig", try emitModel(allocator, e, P, tenant_column), force);
        try writeModFile(io, allocator, mod_dir, "persistence.zig", try emitPersistence(allocator, e, P, tenant_column, dialect), force);
        try writeModFile(io, allocator, mod_dir, "service.zig", try emitService(allocator, e, P, tenant_column), force);
        try writeModFile(io, allocator, mod_dir, "api.zig", try emitApi(allocator, e, P, tenant_column), force);
        try writeModFile(io, allocator, mod_dir, "tests.zig", try emitTests(allocator, e, P, tenant_column), force);

        const mr = try emitModuleAndRoot(allocator, e);
        errdefer {
            allocator.free(mr.module);
            allocator.free(mr.root);
        }
        {
            const mp = try std.fs.path.join(allocator, &.{ mod_dir, "module.zig" });
            defer allocator.free(mp);
            if (!force) {
                const existing = std.Io.Dir.cwd().openFile(io, mp, .{}) catch null;
                if (existing) |f| {
                    f.close(io);
                    allocator.free(mr.module);
                    allocator.free(mr.root);
                    return error.RefuseOverwrite;
                }
            }
            const mf = try std.Io.Dir.cwd().createFile(io, mp, .{});
            defer mf.close(io);
            try mf.writeStreamingAll(io, mr.module);
        }
        {
            const rp = try std.fs.path.join(allocator, &.{ mod_dir, "root.zig" });
            defer allocator.free(rp);
            if (!force) {
                const existing = std.Io.Dir.cwd().openFile(io, rp, .{}) catch null;
                if (existing) |f| {
                    f.close(io);
                    allocator.free(mr.root);
                    return error.RefuseOverwrite;
                }
            }
            const rf = try std.Io.Dir.cwd().createFile(io, rp, .{});
            defer rf.close(io);
            try rf.writeStreamingAll(io, mr.root);
        }
        allocator.free(mr.module);
        allocator.free(mr.root);
        std.log.info("saas: generated module {s} -> {s}", .{ e.name, mod_dir });
    }
}

fn writeModFile(io: std.Io, allocator: std.mem.Allocator, mod_dir: []const u8, name: []const u8, content: []const u8, force: bool) !void {
    defer allocator.free(content);
    const file_path = try std.fs.path.join(allocator, &.{ mod_dir, name });
    defer allocator.free(file_path);
    if (!force) {
        const existing = std.Io.Dir.cwd().openFile(io, file_path, .{}) catch null;
        if (existing) |f| {
            f.close(io);
            return error.RefuseOverwrite;
        }
    }
    const file = try std.Io.Dir.cwd().createFile(io, file_path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, content);
}

// ── tests ─────────────────────────────────────────────────────────────────

test "emitSchemaSql produces org-scoped CREATE TABLE" {
    const allocator = std.testing.allocator;
    const model =
        \\{"entities":[{"name":"orders","fields":[
        \\  {"name":"customer","type":"string","required":true},
        \\  {"name":"amount","type":"number"},
        \\  {"name":"status","type":"string","default":"pending"}
        \\]}]}
    ;
    const sql = try emitSchemaSql(allocator, model);
    defer allocator.free(sql);
    try std.testing.expect(std.mem.indexOf(u8, sql, "CREATE TABLE orders") != null);
    try std.testing.expect(std.mem.indexOf(u8, sql, "org_id INTEGER NOT NULL") != null);
    try std.testing.expect(std.mem.indexOf(u8, sql, "customer TEXT NOT NULL") != null);
    try std.testing.expect(std.mem.indexOf(u8, sql, "amount INTEGER") != null);
    try std.testing.expect(std.mem.indexOf(u8, sql, "created_at INTEGER NOT NULL") != null);
}

test "emitSchemaSqlFor speaks each target dialect" {
    const allocator = std.testing.allocator;
    const model =
        \\{"entities":[{"name":"orders","fields":[
        \\  {"name":"customer","type":"string","required":true},
        \\  {"name":"amount","type":"number"},
        \\  {"name":"ratio","type":"number"}
        \\]}]}
    ;

    // PostgreSQL and MySQL reject SQLite's `AUTOINCREMENT`, so the id column is
    // the part that must never be shared verbatim.
    const pg = try emitSchemaSqlFor(allocator, model, .postgres);
    defer allocator.free(pg);
    try std.testing.expect(std.mem.indexOf(u8, pg, "id BIGSERIAL PRIMARY KEY") != null);
    try std.testing.expect(std.mem.indexOf(u8, pg, "amount BIGINT") != null);
    try std.testing.expect(std.mem.indexOf(u8, pg, "AUTOINCREMENT") == null);
    try std.testing.expect(std.mem.indexOf(u8, pg, "AUTO_INCREMENT") == null);

    const my = try emitSchemaSqlFor(allocator, model, .mysql);
    defer allocator.free(my);
    try std.testing.expect(std.mem.indexOf(u8, my, "id BIGINT AUTO_INCREMENT PRIMARY KEY") != null);
    try std.testing.expect(std.mem.indexOf(u8, my, "AUTOINCREMENT") == null);

    // The historical entry point keeps answering SQLite DDL.
    const lite = try emitSchemaSql(allocator, model);
    defer allocator.free(lite);
    const lite_explicit = try emitSchemaSqlFor(allocator, model, .sqlite);
    defer allocator.free(lite_explicit);
    try std.testing.expect(std.mem.indexOf(u8, lite, "id INTEGER PRIMARY KEY AUTOINCREMENT") != null);
    try std.testing.expectEqualStrings(lite, lite_explicit);
}

test "emitSchemaSql rejects unsupported types" {
    const allocator = std.testing.allocator;
    const model = "{\"entities\":[{\"name\":\"x\",\"fields\":[{\"name\":\"a\",\"type\":\"blob\"}]}]}";
    try std.testing.expectError(error.UnsupportedFieldType, emitSchemaSql(allocator, model));
}

test "parseModel rejects malformed JSON without panicking or leaking" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidModel, parseModel(allocator, "[]"));
    try std.testing.expectError(error.InvalidModel, parseModel(allocator, "{\"entities\":1}"));
    try std.testing.expectError(error.InvalidModel, parseModel(allocator, "{\"entities\":[{\"name\":\"orders\",\"fields\":[{\"name\":\"a\",\"type\":\"string\"},{\"name\":123}]}]}"));
}

test "parseModel rejects credential-like columns instead of exposing them via CRUD" {
    const allocator = std.testing.allocator;
    const models = [_][]const u8{
        "{\"entities\":[{\"name\":\"accounts\",\"fields\":[{\"name\":\"email\",\"type\":\"string\"},{\"name\":\"password_hash\",\"type\":\"string\"}]}]}",
        "{\"entities\":[{\"name\":\"accounts\",\"fields\":[{\"name\":\"api_key\",\"type\":\"string\"}]}]}",
        "{\"entities\":[{\"name\":\"accounts\",\"fields\":[{\"name\":\"apiKey\",\"type\":\"string\"}]}]}",
        "{\"entities\":[{\"name\":\"accounts\",\"fields\":[{\"name\":\"ssn\",\"type\":\"string\"}]}]}",
    };
    for (models) |model| try std.testing.expectError(error.SensitiveColumnUnsupported, parseModel(allocator, model));
}
