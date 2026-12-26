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
    /// Column name carrying the tenant id. When set, every lookup/list requires
    /// a non-zero `SkillContext.tenant_id` and is scoped to that tenant.
    /// Missing or zero tenant is `error.TenantRequired`. When left `null` and a
    /// tenant-scoped caller invokes `entity.lookup` / `entity.list` /
    /// `entity.create` / `entity.update`, the call fails closed with
    /// `error.TenantScopeUnavailable` unless `shared_across_tenants` is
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
    /// Columns returned by `entity.lookup` / `entity.list` and allowed as
    /// equality filters. Empty keeps `SELECT *` for existing callers; Day-1
    /// scaffold fills this and omits secret-shaped names.
    readable: []const []const u8 = &.{},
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

fn sqlTokenEq(tok: []const u8, keyword: []const u8) bool {
    return std.ascii.eqlIgnoreCase(tok, keyword);
}

/// Read-only SELECT gate shared by `db.query` and `report.generate`.
/// `validateSqlStatement` only bans literals/comments/`;`; a leading SELECT
/// can still be `SELECT … INTO` or a side-effecting function.
pub fn requireReadOnlySelect(sql: []const u8, allow_with: bool) error{ReadOnlyQueryRequired}!void {
    const trimmed = std.mem.trim(u8, sql, " \t\r\n");
    if (trimmed.len == 0) return error.ReadOnlyQueryRequired;
    if (std.mem.indexOfScalar(u8, trimmed, ';') != null) return error.ReadOnlyQueryRequired;
    const starts_select = trimmed.len >= 6 and std.ascii.eqlIgnoreCase(trimmed[0..6], "SELECT") and (trimmed.len == 6 or (!std.ascii.isAlphanumeric(trimmed[6]) and trimmed[6] != '_'));
    const starts_with = allow_with and trimmed.len >= 4 and std.ascii.eqlIgnoreCase(trimmed[0..4], "WITH") and (trimmed.len == 4 or (!std.ascii.isAlphanumeric(trimmed[4]) and trimmed[4] != '_'));
    if (!starts_select and !starts_with) return error.ReadOnlyQueryRequired;

    const banned = [_][]const u8{
        "INSERT",                      "UPDATE",                       "DELETE",                           "REPLACE",                "DROP",
        "ALTER",                       "CREATE",                       "TRUNCATE",                         "GRANT",                  "REVOKE",
        "INTO",                        "MERGE",                        "CALL",                             "EXEC",                   "EXECUTE",
        "COPY",                        "VACUUM",                       "ATTACH",                           "DETACH",                 "PRAGMA",
        "GET_LOCK",                    "RELEASE_LOCK",                 "IS_USED_LOCK",                     "IS_FREE_LOCK",           "SLEEP",
        "BENCHMARK",                   "PG_SLEEP",                     "PG_SLEEP_FOR",                     "PG_ADVISORY_LOCK",       "PG_TRY_ADVISORY_LOCK",
        "PG_ADVISORY_UNLOCK",          "PG_ADVISORY_XACT_LOCK",        "NEXTVAL",                          "SETVAL",                 "PG_READ_FILE",
        "PG_READ_BINARY_FILE",         "PG_LS_DIR",                    "LOAD_FILE",                        "LOAD_EXTENSION",         "LO_IMPORT",
        "LO_EXPORT",                   "LO_GET",                       "LO_UNLINK",                        "LO_CREATE",              "LO_CREAT",
        "LO_FROM_BYTEA",               "LO_PUT",                       "LOWRITE",                          "LOREAD",                 "LO_TRUNCATE",
        "LO_TRUNC",                    "PG_SLEEP_UNTIL",               "PG_TRY_ADVISORY_XACT_LOCK",        "PG_ADVISORY_UNLOCK_ALL", "PG_ADVISORY_LOCK_SHARED",
        "PG_TRY_ADVISORY_LOCK_SHARED", "PG_ADVISORY_XACT_LOCK_SHARED", "PG_TRY_ADVISORY_XACT_LOCK_SHARED", "PG_STAT_FILE",           "SET_CONFIG",
        "PG_NOTIFY",                   "PG_CANCEL_BACKEND",            "PG_TERMINATE_BACKEND",             "PG_RELOAD_CONF",         "LO_WRITE",
        "LO_OPEN",                     "PG_WRITE_FILE",                "PG_FILE_WRITE",                    "PG_FILE_UNLINK",         "DBLINK_EXEC",
        "QUERY_TO_XML",                "PG_TRY_ADVISORY_UNLOCK",       "WRITEFILE",                        "DBLINK",                 "SQLITE_DBPAGE",
        "PG_LS_LOGDIR",                "PG_LS_WALDIR",                 "TABLE_TO_XML",                     "SCHEMA_TO_XML",          "DATABASE_TO_XML",
        "LO_READ",                     "PG_LS_TMPDIR",                 "PG_READ_SERVER_FILES",             "CURRENT_SETTING",        "PG_CURRENT_LOGFILE",
        "PG_LS_ARCHIVE_STATUSDIR",     "READFILE",                     "DBLINK_CONNECT",                   "DBLINK_CONNECT_U",       "PG_EXECUTE_SERVER_PROGRAM",
    };
    var i: usize = 0;
    while (i < trimmed.len) {
        const c = trimmed[i];
        if (std.ascii.isAlphabetic(c) or c == '_') {
            const start = i;
            i += 1;
            while (i < trimmed.len and (std.ascii.isAlphanumeric(trimmed[i]) or trimmed[i] == '_')) i += 1;
            const tok = trimmed[start..i];
            for (banned) |kw| {
                if (sqlTokenEq(tok, kw)) return error.ReadOnlyQueryRequired;
            }
        } else {
            i += 1;
        }
    }
}

fn skipSqlQuoted(sql: []const u8, i: *usize) bool {
    if (i.* >= sql.len) return false;
    const quote = sql[i.*];
    if (quote != '\'' and quote != '"' and quote != '`') return false;
    i.* += 1;
    while (i.* < sql.len) : (i.* += 1) {
        if (sql[i.*] == quote) {
            if (quote == '\'' and i.* + 1 < sql.len and sql[i.* + 1] == '\'') {
                i.* += 1;
                continue;
            }
            i.* += 1;
            return true;
        }
    }
    return true;
}

fn skipSqlComment(sql: []const u8, i: *usize) bool {
    if (i.* + 1 >= sql.len) return false;
    if (sql[i.*] == '-' and sql[i.* + 1] == '-') {
        i.* += 2;
        while (i.* < sql.len and sql[i.*] != '\n') i.* += 1;
        return true;
    }
    if (sql[i.*] == '/' and sql[i.* + 1] == '*') {
        i.* += 2;
        while (i.* + 1 < sql.len and !(sql[i.*] == '*' and sql[i.* + 1] == '/')) i.* += 1;
        if (i.* + 1 < sql.len) i.* += 2 else i.* = sql.len;
        return true;
    }
    return false;
}

fn skipSqlWs(sql: []const u8, i: *usize) void {
    while (i.* < sql.len and (sql[i.*] == ' ' or sql[i.*] == '\t' or sql[i.*] == '\n' or sql[i.*] == '\r')) i.* += 1;
}

fn readSqlIdent(sql: []const u8, i: *usize) ?[]const u8 {
    if (i.* >= sql.len) return null;
    const c = sql[i.*];
    if (c == '"' or c == '`') {
        const quote = c;
        i.* += 1;
        const start = i.*;
        while (i.* < sql.len and sql[i.*] != quote) i.* += 1;
        const ident = sql[start..i.*];
        if (i.* < sql.len) i.* += 1;
        return ident;
    }
    if (std.ascii.isAlphabetic(c) or c == '_') {
        const start = i.*;
        i.* += 1;
        while (i.* < sql.len and (std.ascii.isAlphanumeric(sql[i.*]) or sql[i.*] == '_')) i.* += 1;
        return sql[start..i.*];
    }
    return null;
}

/// `tenant_sql` must bind the caller tenant as a conjunct, not some other
/// numeric predicate. Requires exactly one unquoted `?` that is the right-hand
/// side of `{tenant_column} = ?` (quotes around the column are allowed).
/// The bind must sit in a depth-0 `WHERE` clause: `HAVING tenant_id = ?`
/// does not filter rows, so aggregates leak other tenants.
/// `OR` at the bind's parenthesis depth or any shallower depth, `NOT`
/// governing it, and set operators (`UNION` / `INTERSECT` / `EXCEPT`) are
/// rejected: each can turn the bind into a cross-tenant read.
pub fn tenantSqlBindsColumn(sql: []const u8, tenant_column: []const u8) bool {
    if (tenant_column.len == 0) return false;
    if (tenantSqlHasDialectHazards(sql)) return false;
    var placeholders: usize = 0;
    var bound = false;
    var bind_depth: usize = 0;
    var bind_at: usize = 0;
    var bind_qual: []const u8 = "";
    var depth: usize = 0;
    var i: usize = 0;
    while (i < sql.len) {
        if (skipSqlComment(sql, &i) or skipSqlQuoted(sql, &i)) continue;
        const c = sql[i];
        if (c == '(') {
            depth += 1;
            i += 1;
            continue;
        }
        if (c == ')') {
            if (depth > 0) depth -= 1;
            i += 1;
            continue;
        }
        if (c == '?') {
            placeholders += 1;
            i += 1;
            continue;
        }
        const ident_at = i;
        if (readSqlIdent(sql, &i)) |ident| {
            var j = i;
            skipSqlWs(sql, &j);
            if (j < sql.len and sql[j] == '=') {
                j += 1;
                skipSqlWs(sql, &j);
                if (j < sql.len and sql[j] == '?' and std.ascii.eqlIgnoreCase(ident, tenant_column)) {
                    bound = true;
                    bind_depth = depth;
                    bind_at = ident_at;
                    bind_qual = sqlIdentQualifier(sql, ident_at);
                    // `NOT tenant_id = ?` / `NOT (tenant_id = ?)` inverts the bind.
                    var k = ident_at;
                    while (k > 0) {
                        k -= 1;
                        if (sql[k] == ' ' or sql[k] == '\t' or sql[k] == '\n' or sql[k] == '\r' or sql[k] == '(') continue;
                        break;
                    }
                    if (k >= 2) {
                        const prev = sql[k - 2 .. k + 1];
                        if (std.ascii.eqlIgnoreCase(prev, "NOT") and (k < 3 or !(std.ascii.isAlphanumeric(sql[k - 3]) or sql[k - 3] == '_'))) {
                            return false;
                        }
                    } else if (k == 2 and std.ascii.eqlIgnoreCase(sql[0..3], "NOT")) {
                        return false;
                    }
                }
            }
            continue;
        }
        i += 1;
    }
    if (!(placeholders == 1 and bound)) return false;
    // The tenant predicate must be a top-level WHERE conjunct: only
    // parentheses and AND may connect it to the condition's root. A scan that
    // only looked for OR missed `(tenant_id = ? AND 1=1) IS NOT TRUE` and
    // `CASE WHEN tenant_id = ? AND 1=1 THEN ...`.
    const where_span = tenantWhereSpan(sql) orelse return false;
    if (bind_at < where_span.start or bind_at >= where_span.end) return false;
    if (!tenantBindIsSafeConjunct(sql, where_span.start, where_span.end, bind_at)) return false;
    // A bind that lives only inside EXISTS/IN (SELECT …) does not filter the
    // outer rows. `(tenant_id = ?)` in the WHERE clause stays valid.
    if (bind_depth > 0 and tenantBindInsideSubquery(sql, bind_at)) return false;

    depth = 0;
    i = 0;
    while (i < sql.len) {
        if (skipSqlComment(sql, &i) or skipSqlQuoted(sql, &i)) continue;
        const c = sql[i];
        if (c == '(') {
            depth += 1;
            i += 1;
            continue;
        }
        if (c == ')') {
            if (depth > 0) depth -= 1;
            i += 1;
            continue;
        }
        if (readSqlIdent(sql, &i)) |ident| {
            if (std.ascii.eqlIgnoreCase(ident, "UNION") or
                std.ascii.eqlIgnoreCase(ident, "INTERSECT") or
                std.ascii.eqlIgnoreCase(ident, "EXCEPT"))
            {
                return false;
            }
            continue;
        }
        i += 1;
    }
    if (!tenantBindOnDrivingTable(sql, bind_qual)) return false;
    // One `?` can bind only one table. A JOIN/comma FROM, a nested SELECT, a
    // CTE, or a dialect join spelling can still project another table.
    if (sqlHasNestedSelect(sql) or sqlStartsWithKeyword(sql, "WITH")) return false;
    return !sqlHasMultiTableFrom(sql);
}

/// Dialect features that make the textual tenant-predicate analysis unsound:
/// comments hide text from us but not from the server (MySQL `/*!...*/` even
/// executes), MySQL treats `||`, `XOR` and `!` as boolean operators, and `#`
/// is another MySQL comment. Fail closed on all of them instead of trying to
/// model every dialect. A normal `!=` comparison is still allowed.
fn tenantSqlHasDialectHazards(sql: []const u8) bool {
    // MySQL treats \' as an escaped quote and PostgreSQL E'...' does too.
    // The scanner only knows '' escaping, so a backslash lets the server see
    // an OR that this validator thinks is inside a string. Reject it outright.
    if (std.mem.indexOfScalar(u8, sql, '\\') != null) return true;
    var i: usize = 0;
    while (i < sql.len) {
        if (skipSqlQuoted(sql, &i)) continue;
        const c = sql[i];
        if (i + 1 < sql.len and c == '-' and sql[i + 1] == '-') return true;
        if (i + 1 < sql.len and c == '/' and sql[i + 1] == '*') return true;
        if (c == '#') return true;
        if (i + 1 < sql.len and c == '|' and sql[i + 1] == '|') return true;
        if (c == '!' and (i + 1 >= sql.len or sql[i + 1] != '=')) return true;
        if (readSqlIdent(sql, &i)) |ident| {
            if (std.ascii.eqlIgnoreCase(ident, "XOR")) return true;
            continue;
        }
        i += 1;
    }
    return false;
}

fn sqlStartsWithKeyword(sql: []const u8, keyword: []const u8) bool {
    var i: usize = 0;
    while (i < sql.len) {
        if (skipSqlComment(sql, &i)) continue;
        if (sql[i] == ' ' or sql[i] == '\t' or sql[i] == '\n' or sql[i] == '\r') {
            i += 1;
            continue;
        }
        break;
    }
    if (i + keyword.len > sql.len) return false;
    if (!std.ascii.eqlIgnoreCase(sql[i .. i + keyword.len], keyword)) return false;
    const after = i + keyword.len;
    return after == sql.len or !(std.ascii.isAlphanumeric(sql[after]) or sql[after] == '_');
}

fn sqlHasNestedSelect(sql: []const u8) bool {
    var i: usize = 0;
    while (i < sql.len) {
        if (skipSqlComment(sql, &i) or skipSqlQuoted(sql, &i)) continue;
        if (sql[i] == '(') {
            var j = i + 1;
            while (j < sql.len) {
                if (skipSqlComment(sql, &j)) continue;
                if (sql[j] == ' ' or sql[j] == '\t' or sql[j] == '\n' or sql[j] == '\r') {
                    j += 1;
                    continue;
                }
                break;
            }
            if (readSqlIdent(sql, &j)) |ident| {
                // MySQL accepts `(TABLE tbl)` wherever a SELECT subquery is
                // allowed. It has no SELECT token for the check above to see.
                if (std.ascii.eqlIgnoreCase(ident, "SELECT") or
                    std.ascii.eqlIgnoreCase(ident, "WITH") or
                    std.ascii.eqlIgnoreCase(ident, "TABLE")) return true;
            }
        }
        i += 1;
    }
    return false;
}

fn sqlHasMultiTableFrom(sql: []const u8) bool {
    const from_at = findDepth0Keyword(sql, "FROM") orelse return false;
    var i = from_at + 4;
    var depth: usize = 0;
    while (i < sql.len) {
        if (skipSqlComment(sql, &i) or skipSqlQuoted(sql, &i)) continue;
        const c = sql[i];
        if (c == '(') {
            depth += 1;
            i += 1;
            continue;
        }
        if (c == ')') {
            if (depth > 0) depth -= 1;
            i += 1;
            continue;
        }
        if (depth == 0 and c == ',') return true;
        if (readSqlIdent(sql, &i)) |ident| {
            if (depth == 0 and std.ascii.eqlIgnoreCase(ident, "WHERE")) return false;
            if (depth == 0 and (std.ascii.eqlIgnoreCase(ident, "GROUP") or
                std.ascii.eqlIgnoreCase(ident, "ORDER") or
                std.ascii.eqlIgnoreCase(ident, "LIMIT") or
                std.ascii.eqlIgnoreCase(ident, "HAVING") or
                std.ascii.eqlIgnoreCase(ident, "UNION") or
                std.ascii.eqlIgnoreCase(ident, "INTERSECT") or
                std.ascii.eqlIgnoreCase(ident, "EXCEPT"))) return false;
            if (depth == 0 and (std.ascii.eqlIgnoreCase(ident, "JOIN") or std.mem.endsWith(u8, ident, "_JOIN") or std.mem.endsWith(u8, ident, "_join"))) return true;
            if (depth == 0 and ident.len >= 4 and std.ascii.eqlIgnoreCase(ident[ident.len - 4 ..], "JOIN") and ident.len > 4) return true;
            continue;
        }
        i += 1;
    }
    return false;
}

fn sqlIdentQualifier(sql: []const u8, ident_at: usize) []const u8 {
    var k = ident_at;
    while (k > 0 and (sql[k - 1] == ' ' or sql[k - 1] == '\t' or sql[k - 1] == '\n' or sql[k - 1] == '\r')) k -= 1;
    if (k == 0 or sql[k - 1] != '.') return "";
    k -= 1;
    while (k > 0 and (sql[k - 1] == ' ' or sql[k - 1] == '\t' or sql[k - 1] == '\n' or sql[k - 1] == '\r')) k -= 1;
    const end = k;
    while (k > 0 and (std.ascii.isAlphanumeric(sql[k - 1]) or sql[k - 1] == '_')) k -= 1;
    if (end > k) return sql[k..end];
    return "";
}

fn isFromStopKeyword(ident: []const u8) bool {
    const words = [_][]const u8{
        "WHERE",     "JOIN",   "LEFT",  "RIGHT", "INNER",  "OUTER", "CROSS", "FULL",
        "NATURAL",   "GROUP",  "ORDER", "LIMIT", "HAVING", "UNION", "ON",    "USING",
        "INTERSECT", "EXCEPT",
    };
    for (words) |word| {
        if (std.ascii.eqlIgnoreCase(ident, word)) return true;
    }
    return false;
}

fn skipSqlWsAndComments(sql: []const u8, i: *usize) void {
    while (i.* < sql.len) {
        if (skipSqlComment(sql, i)) continue;
        if (sql[i.*] == ' ' or sql[i.*] == '\t' or sql[i.*] == '\n' or sql[i.*] == '\r') {
            i.* += 1;
            continue;
        }
        break;
    }
}

const SqlSpan = struct { start: usize, end: usize };

fn trimSqlSpan(sql: []const u8, start_in: usize, end_in: usize) SqlSpan {
    var start = start_in;
    var end = end_in;
    while (start < end and std.ascii.isWhitespace(sql[start])) start += 1;
    while (end > start and std.ascii.isWhitespace(sql[end - 1])) end -= 1;
    return .{ .start = start, .end = end };
}

fn tenantWhereSpan(sql: []const u8) ?SqlSpan {
    const where_at = findDepth0Keyword(sql, "WHERE") orelse return null;
    var end = sql.len;
    const stops = [_][]const u8{ "GROUP", "HAVING", "ORDER", "LIMIT", "UNION", "INTERSECT", "EXCEPT" };
    for (stops) |kw| {
        if (findDepth0Keyword(sql, kw)) |at| {
            if (at > where_at and at < end) end = at;
        }
    }
    return .{ .start = where_at + 5, .end = end };
}

fn outerParenInner(sql: []const u8, span: SqlSpan) ?SqlSpan {
    if (span.start >= span.end or sql[span.start] != '(') return null;
    var depth: usize = 1;
    var i = span.start + 1;
    while (i < span.end) {
        if (skipSqlQuoted(sql, &i)) {
            if (i > span.end) return null;
            continue;
        }
        if (sql[i] == '(') {
            depth += 1;
        } else if (sql[i] == ')') {
            depth -= 1;
            if (depth == 0) {
                if (i != span.end - 1) return null;
                return trimSqlSpan(sql, span.start + 1, i);
            }
        }
        i += 1;
    }
    return null;
}

/// True when the bind at `bind_at` reaches the expression root only through
/// AND and parentheses. Any OR/NOT/CASE/comparison wrapper is rejected.
fn tenantBindIsSafeConjunct(sql: []const u8, start_in: usize, end_in: usize, bind_at: usize) bool {
    const span = trimSqlSpan(sql, start_in, end_in);
    if (bind_at < span.start or bind_at >= span.end) return true;
    if (span.start >= span.end) return false;

    var depth: usize = 0;
    var i = span.start;
    while (i < span.end) {
        if (skipSqlQuoted(sql, &i)) {
            if (i > span.end) return false;
            continue;
        }
        if (sql[i] == '(') {
            depth += 1;
            i += 1;
            continue;
        }
        if (sql[i] == ')') {
            if (depth > 0) depth -= 1;
            i += 1;
            continue;
        }
        if (readSqlIdent(sql, &i)) |ident| {
            if (depth == 0 and std.ascii.eqlIgnoreCase(ident, "OR")) return false;
            continue;
        }
        i += 1;
    }

    if (outerParenInner(sql, span)) |inner| {
        return tenantBindIsSafeConjunct(sql, inner.start, inner.end, bind_at);
    }

    var segment_start = span.start;
    var saw_and = false;
    depth = 0;
    i = span.start;
    while (i < span.end) {
        if (skipSqlQuoted(sql, &i)) {
            if (i > span.end) return false;
            continue;
        }
        if (sql[i] == '(') {
            depth += 1;
            i += 1;
            continue;
        }
        if (sql[i] == ')') {
            if (depth > 0) depth -= 1;
            i += 1;
            continue;
        }
        const word_at = i;
        if (readSqlIdent(sql, &i)) |ident| {
            if (depth == 0 and std.ascii.eqlIgnoreCase(ident, "AND")) {
                saw_and = true;
                if (!tenantBindIsSafeConjunct(sql, segment_start, word_at, bind_at)) return false;
                segment_start = i;
            }
            continue;
        }
        i += 1;
    }
    if (saw_and) return tenantBindIsSafeConjunct(sql, segment_start, span.end, bind_at);
    return tenantBindIsExactEquality(sql, span, bind_at);
}

fn tenantBindIsExactEquality(sql: []const u8, span: SqlSpan, bind_at: usize) bool {
    var i = span.start;
    var ident_start = i;
    if (readSqlIdent(sql, &i) == null) return false;
    skipSqlWs(sql, &i);
    while (i < span.end and sql[i] == '.') {
        i += 1;
        skipSqlWs(sql, &i);
        ident_start = i;
        if (readSqlIdent(sql, &i) == null) return false;
        skipSqlWs(sql, &i);
    }
    if (ident_start != bind_at) return false;
    if (i >= span.end or sql[i] != '=') return false;
    i += 1;
    skipSqlWs(sql, &i);
    if (i >= span.end or sql[i] != '?') return false;
    i += 1;
    while (i < span.end and std.ascii.isWhitespace(sql[i])) i += 1;
    return i == span.end;
}

fn findDepth0Keyword(sql: []const u8, keyword: []const u8) ?usize {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < sql.len) {
        if (skipSqlComment(sql, &i) or skipSqlQuoted(sql, &i)) continue;
        const c = sql[i];
        if (c == '(') {
            depth += 1;
            i += 1;
            continue;
        }
        if (c == ')') {
            if (depth > 0) depth -= 1;
            i += 1;
            continue;
        }
        const at = i;
        if (readSqlIdent(sql, &i)) |ident| {
            if (depth == 0 and std.ascii.eqlIgnoreCase(ident, keyword)) return at;
            continue;
        }
        i += 1;
    }
    return null;
}

fn tenantBindOnDrivingTable(sql: []const u8, bind_qual: []const u8) bool {
    const from_at = findDepth0Keyword(sql, "FROM") orelse return bind_qual.len == 0;
    var i = from_at + 4;
    skipSqlWsAndComments(sql, &i);
    var table = readSqlIdent(sql, &i) orelse return false;
    skipSqlWsAndComments(sql, &i);
    if (i < sql.len and sql[i] == '.') {
        i += 1;
        skipSqlWsAndComments(sql, &i);
        table = readSqlIdent(sql, &i) orelse return false;
    }
    skipSqlWsAndComments(sql, &i);
    var alias: []const u8 = "";
    const alias_at = i;
    if (readSqlIdent(sql, &i)) |maybe_as| {
        if (std.ascii.eqlIgnoreCase(maybe_as, "AS")) {
            skipSqlWsAndComments(sql, &i);
            alias = readSqlIdent(sql, &i) orelse return false;
        } else if (!isFromStopKeyword(maybe_as)) {
            alias = maybe_as;
        } else {
            i = alias_at;
        }
    }
    var multi = false;
    var depth: usize = 0;
    var j = i;
    while (j < sql.len) {
        if (skipSqlComment(sql, &j) or skipSqlQuoted(sql, &j)) continue;
        const c = sql[j];
        if (c == '(') {
            depth += 1;
            j += 1;
            continue;
        }
        if (c == ')') {
            if (depth > 0) depth -= 1;
            j += 1;
            continue;
        }
        if (depth == 0 and c == ',') {
            multi = true;
            break;
        }
        if (readSqlIdent(sql, &j)) |ident| {
            if (depth == 0 and std.ascii.eqlIgnoreCase(ident, "WHERE")) break;
            if (depth == 0 and (std.ascii.eqlIgnoreCase(ident, "GROUP") or
                std.ascii.eqlIgnoreCase(ident, "ORDER") or
                std.ascii.eqlIgnoreCase(ident, "LIMIT") or
                std.ascii.eqlIgnoreCase(ident, "HAVING") or
                std.ascii.eqlIgnoreCase(ident, "UNION") or
                std.ascii.eqlIgnoreCase(ident, "INTERSECT") or
                std.ascii.eqlIgnoreCase(ident, "EXCEPT"))) break;
            if (depth == 0 and std.ascii.eqlIgnoreCase(ident, "JOIN")) {
                multi = true;
                break;
            }
            continue;
        }
        j += 1;
    }
    if (bind_qual.len > 0) {
        if (std.ascii.eqlIgnoreCase(bind_qual, table)) return true;
        if (alias.len > 0 and std.ascii.eqlIgnoreCase(bind_qual, alias)) return true;
        return false;
    }
    return !multi;
}

fn tenantBindInsideSubquery(sql: []const u8, bind_at: usize) bool {
    var depth: usize = 0;
    var i: usize = 0;
    var open_at: [32]usize = undefined;
    while (i < bind_at) {
        if (skipSqlComment(sql, &i) or skipSqlQuoted(sql, &i)) continue;
        if (i >= bind_at) break;
        const c = sql[i];
        if (c == '(') {
            if (depth < open_at.len) open_at[depth] = i;
            depth += 1;
            i += 1;
            continue;
        }
        if (c == ')') {
            if (depth > 0) depth -= 1;
            i += 1;
            continue;
        }
        i += 1;
    }
    if (depth == 0 or depth > open_at.len) return depth > 0;
    var k = open_at[depth - 1];
    while (k > 0) {
        k -= 1;
        if (sql[k] == ' ' or sql[k] == '\t' or sql[k] == '\n' or sql[k] == '\r') continue;
        break;
    }
    const end = k + 1;
    while (k > 0 and (std.ascii.isAlphanumeric(sql[k - 1]) or sql[k - 1] == '_')) k -= 1;
    if (end > k and (std.ascii.isAlphanumeric(sql[k]) or sql[k] == '_')) {
        const prev = sql[k..end];
        if (std.ascii.eqlIgnoreCase(prev, "EXISTS") or std.ascii.eqlIgnoreCase(prev, "IN")) return true;
    }
    // Nested SELECT inside the paren is also a subquery even without EXISTS/IN,
    // e.g. a scalar `(SELECT … WHERE tenant_id = ?)`.
    var j = open_at[depth - 1] + 1;
    skipSqlWs(sql, &j);
    var t = j;
    if (readSqlIdent(sql, &t)) |ident| {
        if (std.ascii.eqlIgnoreCase(ident, "SELECT")) return true;
    }
    return false;
}

fn isReservedSqlIdent(name: []const u8) bool {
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

pub fn appendSqlIdent(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), name: []const u8, driver: sqlx.Driver) !void {
    if (!isReservedSqlIdent(name)) {
        try buf.appendSlice(allocator, name);
        return;
    }
    const q: u8 = if (driver == .mysql) '`' else '"';
    try buf.append(allocator, q);
    try buf.appendSlice(allocator, name);
    try buf.append(allocator, q);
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

fn columnListed(cols: []const []const u8, name: []const u8) bool {
    for (cols) |c| {
        if (std.mem.eql(u8, c, name)) return true;
    }
    return false;
}

/// Tenant tables refuse a missing or zero tenant instead of scanning every row.
fn requireEntityTenant(spec: EntitySpec, ctx: *const SkillContext) !?i64 {
    if (spec.tenant_column != null) {
        const tid = ctx.tenant_id orelse return error.TenantRequired;
        if (tid <= 0) return error.TenantRequired;
        return tid;
    }
    if (ctx.tenant_id != null and !spec.shared_across_tenants) return error.TenantScopeUnavailable;
    return null;
}

fn filterColumnAllowed(spec: EntitySpec, name: []const u8) bool {
    if (spec.readable.len == 0) return true;
    if (columnListed(spec.readable, name)) return true;
    if (std.mem.eql(u8, spec.pk, name)) return true;
    if (spec.tenant_column) |tc| {
        if (std.mem.eql(u8, tc, name)) return true;
    }
    return false;
}

fn appendSelectList(allocator: std.mem.Allocator, sql_buf: *std.ArrayList(u8), spec: EntitySpec, driver: sqlx.Driver) !void {
    if (spec.readable.len == 0) {
        try sql_buf.appendSlice(allocator, "SELECT * FROM ");
        return;
    }
    try sql_buf.appendSlice(allocator, "SELECT ");
    for (spec.readable, 0..) |col, i| {
        if (!isValidIdentifier(col)) return error.UnsafeSqlIdentifier;
        if (i > 0) try sql_buf.appendSlice(allocator, ", ");
        try appendSqlIdent(allocator, sql_buf, col, driver);
    }
    try sql_buf.appendSlice(allocator, " FROM ");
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
                try requireReadOnlySelect(sql, false);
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
                try appendSelectList(ctx.allocator, &sql_buf, spec, b.dialect());
                try appendSqlIdent(ctx.allocator, &sql_buf, spec.table, b.dialect());
                try sql_buf.appendSlice(ctx.allocator, " WHERE ");
                try appendSqlIdent(ctx.allocator, &sql_buf, spec.pk, b.dialect());
                try sql_buf.appendSlice(ctx.allocator, " = ?");

                var args_list = std.ArrayList(sqlx.Value).empty;
                defer args_list.deinit(ctx.allocator);
                try args_list.append(ctx.allocator, try jsonToValue(id_v));

                const scoped_tid = try requireEntityTenant(spec, ctx);
                if (spec.tenant_column) |tc| {
                    if (!isValidIdentifier(tc)) return error.UnsafeSqlIdentifier;
                    try sql_buf.appendSlice(ctx.allocator, " AND ");
                    try appendSqlIdent(ctx.allocator, &sql_buf, tc, b.dialect());
                    try sql_buf.appendSlice(ctx.allocator, " = ?");
                    try args_list.append(ctx.allocator, .{ .int = scoped_tid.? });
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
                try appendSelectList(ctx.allocator, &sql_buf, spec, b.dialect());
                try appendSqlIdent(ctx.allocator, &sql_buf, spec.table, b.dialect());
                try sql_buf.appendSlice(ctx.allocator, " WHERE 1=1");

                var args_list = std.ArrayList(sqlx.Value).empty;
                defer args_list.deinit(ctx.allocator);

                if (obj.get("filters")) |fv| {
                    if (fv != .object) return error.InvalidArguments;
                    var it = fv.object.iterator();
                    while (it.next()) |entry| {
                        if (!isValidIdentifier(entry.key_ptr.*)) return error.UnsafeSqlIdentifier;
                        if (!filterColumnAllowed(spec, entry.key_ptr.*)) return error.UnsafeSqlIdentifier;
                        try sql_buf.appendSlice(ctx.allocator, " AND ");
                        try appendSqlIdent(ctx.allocator, &sql_buf, entry.key_ptr.*, b.dialect());
                        try sql_buf.appendSlice(ctx.allocator, " = ?");
                        try args_list.append(ctx.allocator, try jsonToValue(entry.value_ptr.*));
                    }
                }
                const scoped_tid = try requireEntityTenant(spec, ctx);
                if (spec.tenant_column) |tc| {
                    if (!isValidIdentifier(tc)) return error.UnsafeSqlIdentifier;
                    try sql_buf.appendSlice(ctx.allocator, " AND ");
                    try appendSqlIdent(ctx.allocator, &sql_buf, tc, b.dialect());
                    try sql_buf.appendSlice(ctx.allocator, " = ?");
                    try args_list.append(ctx.allocator, .{ .int = scoped_tid.? });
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

test "tenantSqlBindsColumn requires a conjunctive tenant predicate" {
    try std.testing.expect(tenantSqlBindsColumn("SELECT SUM(amount) FROM orders WHERE tenant_id = ?", "tenant_id"));
    try std.testing.expect(tenantSqlBindsColumn("SELECT SUM(amount) FROM orders WHERE tenant_id = ? AND (status = 1 OR status = 2)", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT SUM(amount) FROM orders WHERE 1=1 OR tenant_id = ?", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT SUM(amount) FROM orders WHERE tenant_id = ? OR 1=1", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT SUM(amount) FROM orders WHERE NOT tenant_id = ?", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT SUM(amount) FROM orders WHERE tenant_id = ? UNION ALL SELECT SUM(amount) FROM orders", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT SUM(amount) FROM orders WHERE id > 0 OR id IN (SELECT id FROM orders WHERE tenant_id = ?)", "tenant_id"));
    try std.testing.expect(tenantSqlBindsColumn("SELECT secret FROM vault WHERE (tenant_id = ?)", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT secret FROM vault WHERE EXISTS (SELECT 1 FROM orders WHERE tenant_id = ?)", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT secret FROM vault WHERE id IN (SELECT id FROM orders WHERE tenant_id = ?)", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT vault.secret FROM vault, orders WHERE orders.tenant_id = ?", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT vault.secret FROM vault JOIN orders ON orders.tenant_id = ?", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT vault.secret FROM vault LEFT JOIN orders ON orders.id = vault.order_id WHERE orders.tenant_id = ?", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT vault.secret FROM vault JOIN orders ON orders.id = vault.order_id WHERE tenant_id = ?", "tenant_id"));
    try std.testing.expect(tenantSqlBindsColumn("SELECT vault.secret FROM vault WHERE vault.tenant_id = ?", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT v.secret FROM vault v JOIN orders o ON o.id = v.order_id WHERE v.tenant_id = ?", "tenant_id"));
}

test "tenantSqlBindsColumn refuses subquery CTE and dialect joins" {
    try std.testing.expect(!tenantSqlBindsColumn("SELECT (SELECT secret FROM vault LIMIT 1) AS value FROM orders WHERE tenant_id = ?", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT secret FROM (SELECT secret, tenant_id FROM vault) v WHERE tenant_id = ?", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("WITH leaked AS (SELECT secret FROM vault) SELECT secret AS value FROM leaked WHERE tenant_id = ?", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT o.card_no FROM vault v STRAIGHT_JOIN orders o ON o.id = v.order_id WHERE v.tenant_id = ?", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT v.secret FROM vault v NATURAL JOIN orders o WHERE v.tenant_id = ?", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT secret FROM vault CROSS JOIN orders WHERE tenant_id = ?", "tenant_id"));
}

test "tenantSqlBindsColumn refuses HAVING-only tenant bind" {
    try std.testing.expect(!tenantSqlBindsColumn("SELECT SUM(amount) AS value FROM orders HAVING tenant_id = ?", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT SUM(amount) AS value FROM orders GROUP BY tenant_id HAVING tenant_id = ?", "tenant_id"));
    try std.testing.expect(tenantSqlBindsColumn("SELECT SUM(amount) AS value FROM orders WHERE tenant_id = ? HAVING SUM(amount) > 0", "tenant_id"));
}

test "tenantSqlBindsColumn refuses inverted and CASE tenant predicates" {
    try std.testing.expect(!tenantSqlBindsColumn("SELECT SUM(amount) AS value FROM orders WHERE tenant_id = ? = 0", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT SUM(amount) AS value FROM orders WHERE (tenant_id = ?) = 0", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT SUM(amount) AS value FROM orders WHERE CASE WHEN tenant_id = ? THEN 0 ELSE 1 END", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT secret FROM vault WHERE tenant_id = ? IS NOT NULL", "tenant_id"));
    try std.testing.expect(tenantSqlBindsColumn("SELECT secret FROM vault WHERE (tenant_id = ?) AND status = 1", "tenant_id"));
    // Comments and MySQL boolean spellings must not make the gate accept a
    // predicate that the server parses differently.
    try std.testing.expect(!tenantSqlBindsColumn("SELECT secret FROM vault WHERE NOT /*x*/ tenant_id = ?", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT secret FROM vault WHERE tenant_id = ? AND 1=1 || 1=1", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT secret FROM vault WHERE tenant_id = ? AND 1=1 XOR 1", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT secret FROM vault WHERE !(tenant_id = ?)", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT secret FROM vault WHERE tenant_id = ? AND 1=1 /*!50000 OR 1=1 */", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT secret FROM vault WHERE tenant_id = ? --0 OR 1=1", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT secret FROM vault WHERE tenant_id = ? # OR 1=1", "tenant_id"));
    try std.testing.expect(tenantSqlBindsColumn("SELECT secret FROM vault WHERE tenant_id = ? AND id != 3", "tenant_id"));
}

test "db.query refuses SELECT INTO and side-effecting SELECT functions" {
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
    try registerBusinessSkills(&registry, &.{});
    var ctx = SkillContext{ .allocator = a, .backend_ptr = &backend, .tenant_id = null };

    const stmts = [_][]const u8{
        "SELECT id INTO stolen FROM users",
        "SELECT GET_LOCK(1, 0)",
        "SELECT SLEEP(0)",
        "SELECT pg_try_advisory_lock(424242)",
        "SELECT pg_sleep(0)",
        "SELECT nextval(?)",
        "SELECT pg_sleep_for(?)",
        "SELECT pg_advisory_xact_lock(?)",
        "SELECT pg_read_file(?)",
        "SELECT pg_ls_dir(?)",
        "SELECT load_file(?)",
        "SELECT lo_import(?)",
        "SELECT lo_export(?, ?)",
        "SELECT lo_get(?)",
        "SELECT lo_unlink(?)",
        "SELECT pg_sleep_until(?)",
        "SELECT pg_try_advisory_xact_lock(?)",
        "SELECT pg_advisory_unlock_all()",
        "SELECT pg_stat_file(?)",
        "SELECT set_config(?, ?, ?)",
        "SELECT pg_notify(?, ?)",
        "SELECT pg_cancel_backend(?)",
        "SELECT pg_terminate_backend(?)",
        "SELECT lo_write(?, ?)",
        "SELECT lo_open(?, ?)",
        "SELECT pg_write_file(?, ?, ?)",
        "SELECT pg_file_write(?, ?, ?)",
        "SELECT pg_file_unlink(?)",
        "SELECT dblink_exec(?, ?)",
        "SELECT query_to_xml(?, ?, ?, ?)",
        "SELECT pg_try_advisory_unlock(?)",
        "SELECT writefile(?, ?)",
        "SELECT dblink(?, ?)",
        "SELECT sqlite_dbpage(?)",
        "SELECT pg_ls_logdir()",
        "SELECT table_to_xml(?, ?, ?, ?)",
        "SELECT lo_read(?)",
        "SELECT pg_ls_tmpdir()",
        "SELECT pg_read_server_files(?)",
        "SELECT current_setting(?)",
        "SELECT pg_current_logfile()",
        "SELECT pg_ls_archive_statusdir()",
        "SELECT readfile(?)",
        "SELECT dblink_connect(?)",
        "SELECT dblink_connect_u(?)",
        "SELECT pg_execute_server_program(?)",
    };
    for (stmts) |sql| {
        var args = std.json.ObjectMap{};
        try args.put(a, "sql", .{ .string = sql });
        try std.testing.expectError(error.ReadOnlyQueryRequired, registry.dispatch("db.query", &ctx, .{ .object = args }));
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

test "entity.lookup readable allowlist omits undeclared secret columns" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, password_hash TEXT, tenant_id INTEGER)", &.{});
    _ = try client.exec("INSERT INTO users (name, password_hash, tenant_id) VALUES ('alice', 'secret-hash', 1)", &.{});

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    const entities = [_]EntitySpec{.{
        .name = "user",
        .table = "users",
        .pk = "id",
        .tenant_column = "tenant_id",
        .readable = &.{ "id", "name", "tenant_id" },
    }};
    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    try registerBusinessSkills(&registry, &entities);

    var ctx = SkillContext{ .allocator = a, .backend_ptr = &backend, .tenant_id = 1 };
    var m = std.json.ObjectMap{};
    try m.put(a, "entity", .{ .string = "user" });
    try m.put(a, "id", .{ .integer = 1 });
    const found = try registry.dispatch("entity.lookup", &ctx, .{ .object = m });
    try std.testing.expectEqualStrings("alice", found.object.get("name").?.string);
    try std.testing.expect(found.object.get("password_hash") == null);

    var list_args = std.json.ObjectMap{};
    try list_args.put(a, "entity", .{ .string = "user" });
    const listed = try registry.dispatch("entity.list", &ctx, .{ .object = list_args });
    try std.testing.expectEqual(@as(i64, 1), listed.object.get("count").?.integer);
    try std.testing.expect(listed.object.get("rows").?.array.items[0].object.get("password_hash") == null);

    var lm = std.json.ObjectMap{};
    try lm.put(a, "entity", .{ .string = "user" });
    var filters = std.json.ObjectMap{};
    try filters.put(a, "password_hash", .{ .string = "secret-hash" });
    try lm.put(a, "filters", .{ .object = filters });
    try std.testing.expectError(error.UnsafeSqlIdentifier, registry.dispatch("entity.list", &ctx, .{ .object = lm }));
}

test "entity.lookup and entity.list refuse missing or zero tenant on tenant tables" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, tenant_id INTEGER)", &.{});
    _ = try client.exec("INSERT INTO users (id, name, tenant_id) VALUES (1, 'alice', 1)", &.{});

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    const entities = [_]EntitySpec{.{ .name = "user", .table = "users", .pk = "id", .tenant_column = "tenant_id" }};
    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    try registerBusinessSkills(&registry, &entities);

    var m = std.json.ObjectMap{};
    try m.put(a, "entity", .{ .string = "user" });
    try m.put(a, "id", .{ .integer = 1 });
    var list_args = std.json.ObjectMap{};
    try list_args.put(a, "entity", .{ .string = "user" });

    var missing = SkillContext{ .allocator = a, .backend_ptr = &backend, .tenant_id = null };
    try std.testing.expectError(error.TenantRequired, registry.dispatch("entity.lookup", &missing, .{ .object = m }));
    try std.testing.expectError(error.TenantRequired, registry.dispatch("entity.list", &missing, .{ .object = list_args }));

    var zero = SkillContext{ .allocator = a, .backend_ptr = &backend, .tenant_id = 0 };
    try std.testing.expectError(error.TenantRequired, registry.dispatch("entity.lookup", &zero, .{ .object = m }));
    try std.testing.expectError(error.TenantRequired, registry.dispatch("entity.list", &zero, .{ .object = list_args }));

    var sentinel = SkillContext{ .allocator = a, .backend_ptr = &backend, .tenant_id = -1 };
    try std.testing.expectError(error.TenantRequired, registry.dispatch("entity.lookup", &sentinel, .{ .object = m }));
    try std.testing.expectError(error.TenantRequired, registry.dispatch("entity.list", &sentinel, .{ .object = list_args }));
}

test "tenantSqlBindsColumn rejects boolean wrappers and dialect escapes" {
    try std.testing.expect(tenantSqlBindsColumn("SELECT secret FROM vault WHERE tenant_id = ? AND status IS NULL", "tenant_id"));
    try std.testing.expect(tenantSqlBindsColumn("SELECT secret FROM vault WHERE (tenant_id = ?) AND (status = 1 OR status = 2)", "tenant_id"));

    try std.testing.expect(!tenantSqlBindsColumn("SELECT secret FROM vault WHERE (tenant_id = ? AND 1=1) IS NOT TRUE", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT secret FROM vault WHERE (tenant_id = ? AND 1=1) = 0", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT secret FROM vault WHERE CASE WHEN tenant_id = ? AND 1=1 THEN 1 ELSE 0 END", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT secret FROM vault WHERE (tenant_id = ? OR 1=1) AND status = 1", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT id, (TABLE audit_vault LIMIT 1) AS v FROM audit_orders WHERE tenant_id = ?", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT secret FROM vault WHERE tenant_id = ? AND note = 'a\\' ' OR 1=1 AND 'x'='x'", "tenant_id"));
    try std.testing.expect(!tenantSqlBindsColumn("SELECT secret FROM vault WHERE tenant_id = ? AND note = E'a\\'' OR 1=1", "tenant_id"));
}
