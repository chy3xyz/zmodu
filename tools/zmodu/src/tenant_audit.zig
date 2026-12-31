//! Pure-std helpers for tenant isolation audit rules (issue #53, b22/b32/b33).
//!
//! This module intentionally imports nothing from `audit.zig` or `harden.zig`
//! so it can be shared by both and unit-tested in isolation.

const std = @import("std");

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Return the byte offset of a `//` line comment outside string/char literals.
fn findLineComment(line: []const u8) ?usize {
    var i: usize = 0;
    var in_str = false;
    var in_char = false;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (in_str) {
            if (c == '\\') {
                i += 1;
                continue;
            }
            if (c == '"') in_str = false;
            continue;
        }
        if (in_char) {
            if (c == '\\') {
                i += 1;
                continue;
            }
            if (c == '\'') in_char = false;
            continue;
        }
        if (c == '"') {
            in_str = true;
            continue;
        }
        if (c == '\'') {
            in_char = true;
            continue;
        }
        if (c == '/' and i + 1 < line.len and line[i + 1] == '/') return i;
    }
    return null;
}

fn isMultilineStringLine(line: []const u8) bool {
    return std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t\r"), "\\\\");
}

/// Count `{`/`}` braces on one line, skipping strings, char literals and `//` comments.
fn countBraces(line: []const u8, depth: *i32, seen_open: *bool) void {
    if (isMultilineStringLine(line)) return;
    var i: usize = 0;
    var in_str = false;
    var in_char = false;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (in_str) {
            if (c == '\\') {
                i += 1;
                continue;
            }
            if (c == '"') in_str = false;
            continue;
        }
        if (in_char) {
            if (c == '\\') {
                i += 1;
                continue;
            }
            if (c == '\'') in_char = false;
            continue;
        }
        if (c == '"') {
            in_str = true;
            continue;
        }
        if (c == '\'') {
            in_char = true;
            continue;
        }
        if (c == '/' and i + 1 < line.len and line[i + 1] == '/') return;
        if (c == '{') {
            depth.* += 1;
            seen_open.* = true;
        } else if (c == '}') {
            depth.* -= 1;
            if (seen_open.* and depth.* <= 0) return;
        }
    }
}

/// 1-based closed interval `[start_line, end_line]` of the nearest enclosing `fn`.
pub fn enclosingFnRange(content: []const u8, line_1based: usize) ?[2]usize {
    if (line_1based == 0) return null;
    var start_line: ?usize = null;
    var cur: usize = 0;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        cur += 1;
        if (cur > line_1based) break;
        if (isMultilineStringLine(line)) continue;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "//")) continue;
        const code = line[0 .. findLineComment(line) orelse line.len];
        if (findFnKeyword(code) != null) start_line = cur;
    }
    const start = start_line orelse return null;

    var end_line: usize = start;
    var depth: i32 = 0;
    var seen_open = false;
    cur = 0;
    it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        cur += 1;
        if (cur < start) continue;
        countBraces(line, &depth, &seen_open);
        end_line = cur;
        if (seen_open and depth <= 0) break;
    }
    if (line_1based > end_line) return null;
    return .{ start, end_line };
}

fn findFnKeyword(code: []const u8) ?usize {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, code, from, "fn ")) |at| {
        const ok_before = at == 0 or code[at - 1] == ' ' or code[at - 1] == '\t' or code[at - 1] == '(';
        if (ok_before) return at;
        from = at + 3;
    }
    return null;
}

fn containsWord(text: []const u8, word: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, word)) |at| {
        const before_ok = at == 0 or !isIdentChar(text[at - 1]);
        const after = at + word.len;
        const after_ok = after >= text.len or !isIdentChar(text[after]);
        if (before_ok and after_ok) return true;
        from = at + 1;
    }
    return false;
}

fn lineAt(content: []const u8, target: usize) ?[]const u8 {
    var cur: usize = 0;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        cur += 1;
        if (cur == target) return line;
    }
    return null;
}

fn stripLineComment(line: []const u8) []const u8 {
    const end = findLineComment(line) orelse line.len;
    return line[0..end];
}

/// True when the enclosing function has a platform/super-admin guard.
pub fn hasSuperAdminGuard(content: []const u8, line_1based: usize) bool {
    const range = enclosingFnRange(content, line_1based) orelse return false;
    const words = [_][]const u8{
        "requireSuperAdmin",
        "requirePlatformAdmin",
        "requireAdmin",
        "requireOnboardingAccess",
    };
    var ln = range[0];
    while (ln <= range[1]) : (ln += 1) {
        const raw = lineAt(content, ln) orelse break;
        if (isMultilineStringLine(raw)) continue;
        const code = stripLineComment(raw);
        for (words) |w| {
            if (containsWord(code, w)) return true;
        }
        if (containsWord(code, "isSuperAdmin")) {
            // `isSuperAdmin` counts when paired with a nearby early `return`
            // (same line or up to two lines below for multi-line `if` bodies).
            var look: usize = ln;
            while (look <= range[1] and look <= ln + 2) : (look += 1) {
                const rraw = lineAt(content, look) orelse break;
                const rcode = if (isMultilineStringLine(rraw)) rraw else stripLineComment(rraw);
                if (containsWord(rcode, "return")) return true;
            }
        }
    }
    return false;
}

fn hasAssignmentTo(line: []const u8, field: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, line, from, field)) |at| {
        const before_ok = at == 0 or (!isIdentChar(line[at - 1]) and line[at - 1] != '.');
        const after = at + field.len;
        if (before_ok and after < line.len and (line[after] == ' ' or line[after] == '=')) {
            var j = after;
            while (j < line.len and (line[j] == ' ' or line[j] == '\t')) : (j += 1) {}
            if (j < line.len and line[j] == '=' and (j + 1 >= line.len or line[j + 1] != '=')) return true;
        }
        from = at + field.len;
    }
    return false;
}

/// Distinguish "query another user's status" (`?userId=123`) from assigning a
/// tenant/user identity into `tenant_id` (which stays high risk).
pub fn isNonIdentityTargetParam(line: []const u8) bool {
    const code = stripLineComment(line);
    const trimmed = std.mem.trim(u8, code, " \t\r");
    if (std.mem.startsWith(u8, trimmed, "//")) return false;

    if (std.mem.indexOf(u8, code, "const tenant_id") != null or
        std.mem.indexOf(u8, code, "var tenant_id") != null or
        std.mem.indexOf(u8, code, "const tenantId") != null or
        std.mem.indexOf(u8, code, "var tenantId") != null or
        std.mem.indexOf(u8, code, ".tenant_id =") != null or
        std.mem.indexOf(u8, code, ".tenant_id=") != null or
        std.mem.indexOf(u8, code, ".tenantId =") != null or
        std.mem.indexOf(u8, code, ".tenantId=") != null or
        hasAssignmentTo(code, "tenant_id") or
        hasAssignmentTo(code, "tenantId"))
    {
        return false;
    }
    // Reading a tenant id itself from the query is still an identity source.
    if (std.mem.indexOf(u8, code, "\"tenant_id\"") != null or
        std.mem.indexOf(u8, code, "\"tenantId\"") != null)
    {
        return false;
    }

    const calls = [_][]const u8{ "queryInt", "queryParam", "query.get", "query(", "requestParam" };
    var has_call = false;
    for (calls) |c| {
        if (std.mem.indexOf(u8, code, c)) |at| {
            if (at == 0 or !isIdentChar(code[at - 1])) {
                has_call = true;
                break;
            }
        }
    }
    if (!has_call) return false;

    const target_keys = [_][]const u8{ "\"userId\"", "\"user_id\"", "\"uid\"" };
    for (target_keys) |k| {
        if (std.mem.indexOf(u8, code, k) != null) return true;
    }
    return false;
}

pub const TenantTable = struct {
    name: []u8,
    tenant_col: []u8,
};

pub fn deinitTenantTables(allocator: std.mem.Allocator, tables: []TenantTable) void {
    for (tables) |t| {
        allocator.free(t.name);
        allocator.free(t.tenant_col);
    }
    allocator.free(tables);
}

fn hasFieldNamed(body: []const u8, field: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, body, from, field)) |at| {
        const before_ok = at == 0 or !isIdentChar(body[at - 1]);
        var j = at + field.len;
        while (j < body.len and (body[j] == ' ' or body[j] == '\t' or body[j] == '\r' or body[j] == '\n')) : (j += 1) {}
        if (before_ok and j < body.len and body[j] == ':') return true;
        from = at + field.len;
    }
    return false;
}

fn extractQuotedAfter(code: []const u8, key: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, code, key) orelse return null;
    const rest = code[at + key.len ..];
    const eq = std.mem.indexOfScalar(u8, rest, '=') orelse return null;
    var v = std.mem.trimStart(u8, rest[eq + 1 ..], " \t\r\n");
    if (v.len == 0 or v[0] != '"') return null;
    v = v[1..];
    const close = std.mem.indexOfScalar(u8, v, '"') orelse return null;
    return v[0..close];
}

fn sqlTenantColumnIsNull(body: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, body, from, "sql_tenant_column")) |at| {
        const rest = body[at + "sql_tenant_column".len ..];
        if (std.mem.indexOfScalar(u8, rest, '=')) |eq| {
            const v = std.mem.trimStart(u8, rest[eq + 1 ..], " \t\r\n");
            if (std.mem.startsWith(u8, v, "null")) {
                const after = v["null".len..];
                if (after.len == 0 or !isIdentChar(after[0])) return true;
            }
        }
        from = at + "sql_tenant_column".len;
    }
    return false;
}

fn findMatchingBrace(code: []const u8, open: usize) ?usize {
    var depth: i32 = 0;
    var i = open;
    while (i < code.len) : (i += 1) {
        const c = code[i];
        if (c == '"') {
            i += 1;
            while (i < code.len and code[i] != '"') : (i += 1) {
                if (code[i] == '\\') i += 1;
            }
            continue;
        }
        if (c == '/' and i + 1 < code.len and code[i + 1] == '/') {
            while (i < code.len and code[i] != '\n') : (i += 1) {}
            continue;
        }
        if (c == '{') depth += 1;
        if (c == '}') {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

fn tableAlreadyCollected(tables: []const TenantTable, name: []const u8) bool {
    for (tables) |t| {
        if (std.ascii.eqlIgnoreCase(t.name, name)) return true;
    }
    return false;
}

fn collectTablesFromContent(allocator: std.mem.Allocator, content: []const u8, out: *std.ArrayList(TenantTable)) !void {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, content, from, "struct")) |at| {
        const before_ok = at == 0 or !isIdentChar(content[at - 1]);
        if (!before_ok) {
            from = at + "struct".len;
            continue;
        }
        var p = at + "struct".len;
        while (p < content.len and (content[p] == ' ' or content[p] == '\t' or content[p] == '\n')) : (p += 1) {}
        if (p >= content.len or content[p] != '{') {
            from = at + "struct".len;
            continue;
        }
        const close = findMatchingBrace(content, p) orelse break;
        const body = content[p .. close + 1];
        from = close + 1;

        if (sqlTenantColumnIsNull(body)) continue;
        const table_name = extractQuotedAfter(body, "sql_table_name") orelse continue;
        var tenant_col: []const u8 = undefined;
        if (extractQuotedAfter(body, "sql_tenant_column")) |col| {
            tenant_col = col;
        } else if (hasFieldNamed(body, "tenant_id")) {
            tenant_col = "tenant_id";
        } else continue;

        if (tableAlreadyCollected(out.items, table_name)) continue;
        const name_copy = try allocator.dupe(u8, table_name);
        errdefer allocator.free(name_copy);
        const col_copy = try allocator.dupe(u8, tenant_col);
        errdefer allocator.free(col_copy);
        try out.append(allocator, .{ .name = name_copy, .tenant_col = col_copy });
    }
}

/// Recursively collect tenant-bearing tables under `src_dir` from model structs.
/// Caller owns the result and must call `deinitTenantTables`.
pub fn collectTenantTables(allocator: std.mem.Allocator, io: std.Io, src_dir: []const u8) ![]TenantTable {
    var out: std.ArrayList(TenantTable) = .empty;
    errdefer {
        for (out.items) |t| {
            allocator.free(t.name);
            allocator.free(t.tenant_col);
        }
        out.deinit(allocator);
    }

    var dir = std.Io.Dir.cwd().openDir(io, src_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return allocator.alloc(TenantTable, 0),
        else => return err,
    };
    defer dir.close(io);

    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const full = try std.fs.path.join(allocator, &.{ src_dir, entry.path });
        defer allocator.free(full);
        const content = std.Io.Dir.cwd().readFileAlloc(io, full, allocator, .limited(4 * 1024 * 1024)) catch |err| {
            if (err == error.OutOfMemory) return err;
            continue;
        };
        defer allocator.free(content);
        try collectTablesFromContent(allocator, content, &out);
    }
    return out.toOwnedSlice(allocator);
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn findWordIgnoreCase(text: []const u8, word: []const u8, start: usize) ?usize {
    var from = start;
    while (from < text.len) {
        const at = indexOfIgnoreCase(text[from..], word) orelse return null;
        const pos = from + at;
        const before_ok = pos == 0 or !isIdentChar(text[pos - 1]);
        const after = pos + word.len;
        const after_ok = after >= text.len or !isIdentChar(text[after]);
        if (before_ok and after_ok) return pos;
        from = pos + word.len;
    }
    return null;
}

fn skipSpaces(text: []const u8, mut_i: usize) usize {
    var i = mut_i;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\r' or text[i] == '\n')) : (i += 1) {}
    return i;
}

/// Match `<table>` (optionally quoted with `"` or `` ` ``) at position `i` followed by a non-identifier boundary.
fn matchTableAt(text: []const u8, start: usize, table_name: []const u8) ?usize {
    const i = skipSpaces(text, start);
    if (i >= text.len) return null;
    var pos = i;
    const quote: u8 = if (text[pos] == '`' or text[pos] == '"') text[pos] else 0;
    if (quote != 0) pos += 1;
    if (pos + table_name.len > text.len) return null;
    if (!std.ascii.eqlIgnoreCase(text[pos .. pos + table_name.len], table_name)) return null;
    pos += table_name.len;
    if (quote != 0) {
        if (pos >= text.len or text[pos] != quote) return null;
        pos += 1;
    }
    if (pos < text.len and isIdentChar(text[pos])) return null;
    return pos;
}

fn findTableRef(sql: []const u8, keyword: []const u8, table_name: []const u8) ?usize {
    var from: usize = 0;
    while (findWordIgnoreCase(sql, keyword, from)) |at| {
        const after_kw = skipSpaces(sql, at + keyword.len);
        if (std.mem.eql(u8, keyword, "DELETE")) {
            if (findWordIgnoreCase(sql, "FROM", after_kw)) |from_kw| {
                if (from_kw == after_kw) {
                    if (matchTableAt(sql, from_kw + 4, table_name)) |end_pos| return end_pos;
                }
            }
        } else if (matchTableAt(sql, after_kw, table_name)) |end_pos| {
            return end_pos;
        }
        from = at + keyword.len;
    }
    return null;
}

fn hasIdPredicate(where_part: []const u8, table_name: []const u8) bool {
    if (findWordIgnoreCase(where_part, "id", 0) != null) return true;
    var buf: [256]u8 = undefined;
    if (table_name.len + 3 <= buf.len) {
        const col = std.fmt.bufPrint(&buf, "{s}_id", .{table_name}) catch return false;
        if (findWordIgnoreCase(where_part, col, 0) != null) return true;
    }
    return false;
}

/// True when SQL on a tenant table filters by primary key (or updates/deletes)
/// without constraining `tenant_col` in the `WHERE` clause.
pub fn isTenantTableUnscopedSql(sql_line: []const u8, table_name: []const u8, tenant_col: []const u8) bool {
    if (std.mem.indexOf(u8, sql_line, "// tenant: global") != null or
        std.mem.indexOf(u8, sql_line, "-- tenant: global") != null)
    {
        return false;
    }

    var is_target = false;
    var is_select = false;
    if (findTableRef(sql_line, "UPDATE", table_name)) |after_ref| {
        is_target = true;
        if (findWordIgnoreCase(sql_line, "SET", after_ref) == null and findWordIgnoreCase(sql_line, "WHERE", after_ref) == null) {
            // Malformed fragment without SET/WHERE is not an actionable statement.
            if (std.mem.indexOfScalar(u8, sql_line, ';') == null) return false;
        }
    } else if (findTableRef(sql_line, "DELETE", table_name)) |after_ref| {
        is_target = true;
        _ = after_ref;
    } else if (findTableRef(sql_line, "FROM", table_name)) |after_ref| {
        if (findWordIgnoreCase(sql_line, "SELECT", 0)) |sel_pos| {
            if (sel_pos < after_ref) {
                is_target = true;
                is_select = true;
            }
        }
    }
    if (!is_target) return false;

    const where_pos = findWordIgnoreCase(sql_line, "WHERE", 0) orelse {
        // No WHERE at all on an UPDATE/DELETE of a tenant table is definitely unscoped.
        return !is_select;
    };
    var end = sql_line.len;
    const stop_words = [_][]const u8{ "ORDER BY", "ORDER", "LIMIT", "RETURNING" };
    for (stop_words) |sw| {
        if (findWordIgnoreCase(sql_line, sw, where_pos + 5)) |sp| {
            if (sp < end) end = sp;
        }
    }
    const where_part = std.mem.trim(u8, sqlLineStripComment(sql_line[where_pos + 5 .. end]), " \t\r\n;");

    if (is_select and !hasIdPredicate(where_part, table_name)) return false;

    return indexOfIgnoreCase(where_part, tenant_col) == null;
}

fn sqlLineStripComment(line: []const u8) []const u8 {
    if (std.mem.indexOf(u8, line, "//")) |at| return line[0..at];
    if (std.mem.indexOf(u8, line, "--")) |at| return line[0..at];
    return line;
}

/// True for repository by-id write calls (`findById`/`update`/`updatePartial`/`delete`).
pub fn hasRepoByIdWrite(content_line: []const u8) bool {
    const code = stripLineComment(content_line);
    if (indexOfIgnoreCase(code, "repo") == null) return false;
    if (std.mem.indexOf(u8, code, ".findById(") != null or
        std.mem.indexOf(u8, code, ".update(") != null or
        std.mem.indexOf(u8, code, ".updatePartial(") != null)
    {
        return true;
    }
    // Exact `.delete(` (not `.deleteWhere(` or `.deleteAll(`).
    return std.mem.indexOf(u8, code, ".delete(") != null;
}

/// True when a model struct declares `tenant_id:` but no `sql_tenant_column`.
pub fn modelDeclaresTenantWithoutColumn(model_content: []const u8) bool {
    return hasFieldNamed(model_content, "tenant_id") and
        std.mem.indexOf(u8, model_content, "sql_tenant_column") == null;
}

fn matchNumberFollowedByNonDigit(text: []const u8, token: []const u8, num: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, token)) |at| {
        const num_start = skipSpaces(text, at + token.len);
        if (num_start + num.len <= text.len and std.mem.eql(u8, text[num_start .. num_start + num.len], num)) {
            const after = num_start + num.len;
            if (after >= text.len or !std.ascii.isDigit(text[after])) return true;
        }
        from = at + token.len;
    }
    return false;
}

/// Detect `catch 1` / `orelse 1` / `return 1` default-tenant fallbacks in a tenant context.
pub fn isTenantDefaultOneFallback(content: []const u8, line_1based: usize) bool {
    const raw = lineAt(content, line_1based) orelse return false;
    if (isMultilineStringLine(raw)) return false;
    const code = stripLineComment(raw);

    const has_fallback = matchNumberFollowedByNonDigit(code, "catch", "1") or
        matchNumberFollowedByNonDigit(code, "orelse", "1") or
        matchNumberFollowedByNonDigit(code, "return", "1");
    if (!has_fallback) return false;

    const line_ctx = std.mem.indexOf(u8, code, "getTenantId") != null or
        std.mem.indexOf(u8, code, "tenant_id") != null or
        std.mem.indexOf(u8, code, "tenantId") != null;
    if (line_ctx) return true;

    if (enclosingFnRange(content, line_1based)) |range| {
        const header = lineAt(content, range[0]) orelse return false;
        if (std.mem.indexOf(u8, header, "getTenantId") != null or
            std.mem.indexOf(u8, header, "tenantId") != null or
            std.mem.indexOf(u8, header, "resolveTenant") != null)
        {
            return true;
        }
    }
    return false;
}

test "#53 tenant enclosingFnRange and superadmin guard" {
    const src =
        \\const x = 1;
        \\pub fn handler(ctx: *Ctx) !void {
        \\    const body = "{ not brace }"; // } comment
        \\    try requireSuperAdmin(ctx);
        \\    const tid = ctx.queryParam("tenant_id");
        \\}
        \\pub fn normal(ctx: *Ctx) !void {
        \\    // requireSuperAdmin in comment must not count
        \\    const tid = ctx.queryParam("tenant_id");
        \\}
        \\const top_level = 42;
    ;
    try std.testing.expectEqual(@as(?[2]usize, .{ 2, 6 }), enclosingFnRange(src, 5));
    try std.testing.expectEqual(@as(?[2]usize, .{ 7, 10 }), enclosingFnRange(src, 9));
    try std.testing.expectEqual(@as(?[2]usize, null), enclosingFnRange(src, 1));
    try std.testing.expectEqual(@as(?[2]usize, null), enclosingFnRange(src, 11));
    try std.testing.expect(hasSuperAdminGuard(src, 5));
    try std.testing.expect(!hasSuperAdminGuard(src, 9));

    const src_is_admin =
        \\fn check(ctx: *Ctx) !void {
        \\    if (!isSuperAdmin(ctx)) {
        \\        return error.Forbidden;
        \\    }
        \\    const t = 1;
        \\}
    ;
    try std.testing.expect(hasSuperAdminGuard(src_is_admin, 4));
}

test "#53 tenant isNonIdentityTargetParam separates target from tenant identity" {
    try std.testing.expect(isNonIdentityTargetParam("const uid = ctx.queryInt(\"userId\", 0);"));
    try std.testing.expect(isNonIdentityTargetParam("const id = ctx.queryParam(\"uid\") orelse 0;"));
    try std.testing.expect(isNonIdentityTargetParam("const v = ctx.requestParam(\"user_id\");"));
    try std.testing.expect(!isNonIdentityTargetParam("const t = ctx.queryParam(\"tenant_id\");"));
    try std.testing.expect(!isNonIdentityTargetParam("const t = ctx.queryParam(\"tenantId\");"));
    try std.testing.expect(!isNonIdentityTargetParam(".tenant_id = ctx.queryParam(\"userId\"),"));
    try std.testing.expect(!isNonIdentityTargetParam("const tenant_id = try ctx.queryInt(\"user_id\", 1);"));
    try std.testing.expect(!isNonIdentityTargetParam("const uid = body.userId;"));
}

test "#53 tenant b32 unscoped SQL detection" {
    try std.testing.expect(isTenantTableUnscopedSql("UPDATE member_user SET status = 1 WHERE id = ?", "member_user", "tenant_id"));
    try std.testing.expect(!isTenantTableUnscopedSql("UPDATE member_user SET status = 1 WHERE id = ? AND tenant_id = ?", "member_user", "tenant_id"));
    try std.testing.expect(isTenantTableUnscopedSql("update \"member_user\" set name = ? where id=?", "member_user", "tenant_id"));
    try std.testing.expect(isTenantTableUnscopedSql("UPDATE member_user AS m SET x = 1 WHERE m.id = ?", "member_user", "tenant_id"));
    try std.testing.expect(isTenantTableUnscopedSql("DELETE FROM member_user WHERE id = ?", "member_user", "tenant_id"));
    try std.testing.expect(!isTenantTableUnscopedSql("DELETE FROM member_user WHERE id = ? AND TENANT_ID = ?", "member_user", "tenant_id"));
    try std.testing.expect(isTenantTableUnscopedSql("SELECT * FROM member_user WHERE member_user_id = ? ORDER BY id", "member_user", "tenant_id"));
    try std.testing.expect(!isTenantTableUnscopedSql("SELECT * FROM member_user WHERE id = ? AND tenant_id = ? LIMIT 1", "member_user", "tenant_id"));
    try std.testing.expect(!isTenantTableUnscopedSql("SELECT * FROM member_address WHERE id = ? AND tenant_id = ?", "member_address", "tenant_id"));
    // Different table on line: not our table.
    try std.testing.expect(!isTenantTableUnscopedSql("UPDATE member_user2 SET x=1 WHERE id = ?", "member_user", "tenant_id"));
    // Exemption marker.
    try std.testing.expect(!isTenantTableUnscopedSql("DELETE FROM member_user WHERE id = ?; // tenant: global", "member_user", "tenant_id"));
    // Non-id where on SELECT is not flagged by b32 point-lookup shape.
    try std.testing.expect(!isTenantTableUnscopedSql("SELECT * FROM member_user WHERE status = 1", "member_user", "tenant_id"));
    // No WHERE on UPDATE is unscoped.
    try std.testing.expect(isTenantTableUnscopedSql("DELETE FROM member_user;", "member_user", "tenant_id"));
}

test "#53 tenant collectTenantTables scans structs and honors null global" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "modules/user");
    try tmp.dir.writeFile(io, .{ .sub_path = "modules/user/model.zig", .data =
        \\pub const MemberUser = struct {
        \\    id: i64,
        \\    tenant_id: i64,
        \\    pub const sql_table_name = "member_user";
        \\};
        \\pub const GlobalCfg = struct {
        \\    id: i64,
        \\    pub const sql_table_name = "global_cfg";
        \\    pub const sql_tenant_column: ?[]const u8 = null;
        \\};
        \\pub const CustomCol = struct {
        \\    id: i64,
        \\    org: i64,
        \\    pub const sql_table_name = "custom_col";
        \\    pub const sql_tenant_column = "org";
        \\};
        \\pub const Plain = struct { id: i64 };
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "modules/user/repo.zig", .data = "pub const x = 1;\n" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path_buf);
    const tables = try collectTenantTables(allocator, io, path_buf[0..len]);
    defer deinitTenantTables(allocator, tables);

    try std.testing.expectEqual(@as(usize, 2), tables.len);
    var found_user = false;
    var found_custom = false;
    for (tables) |t| {
        if (std.mem.eql(u8, t.name, "member_user")) {
            found_user = true;
            try std.testing.expectEqualStrings("tenant_id", t.tenant_col);
        }
        if (std.mem.eql(u8, t.name, "custom_col")) {
            found_custom = true;
            try std.testing.expectEqualStrings("org", t.tenant_col);
        }
    }
    try std.testing.expect(found_user and found_custom);
}

test "#53 tenant repo writes, model column and default-one fallback" {
    try std.testing.expect(hasRepoByIdWrite("const m = try self.user_repo.findById(id);"));
    try std.testing.expect(hasRepoByIdWrite("try repository.update(m);"));
    try std.testing.expect(hasRepoByIdWrite("try self.repo.updatePartial(m, fields);"));
    try std.testing.expect(hasRepoByIdWrite("try userRepo.delete(id);"));
    try std.testing.expect(!hasRepoByIdWrite("try repo.deleteWhere(.{});"));
    try std.testing.expect(!hasRepoByIdWrite("try db.delete(row);"));

    try std.testing.expect(modelDeclaresTenantWithoutColumn("pub const M = struct {\n tenant_id: i64,\n};"));
    try std.testing.expect(!modelDeclaresTenantWithoutColumn("pub const M = struct {\n tenant_id: i64,\n pub const sql_tenant_column = \"tenant_id\";\n};"));
    try std.testing.expect(!modelDeclaresTenantWithoutColumn("pub const M = struct {\n id: i64,\n};"));

    const src =
        \\pub fn getTenantId(ctx: *Ctx) i64 {
        \\    const a = ctx.jwtTenant() catch 1;
        \\    const b = a orelse 1;
        \\    return 1;
        \\}
        \\pub fn getTenantId2(ctx: *Ctx) i64 {
        \\    return ctx.jwtTenant() catch 10;
        \\}
        \\pub fn resolveTenant(ctx: *Ctx) i64 {
        \\    return 1;
        \\}
        \\pub fn other(ctx: *Ctx) void {
        \\    const page = 1;
        \\    _ = page;
        \\    const tenant_id = ctx.jwtTenant() catch 12;
        \\}
    ;
    try std.testing.expect(isTenantDefaultOneFallback(src, 2));
    try std.testing.expect(isTenantDefaultOneFallback(src, 3));
    try std.testing.expect(isTenantDefaultOneFallback(src, 4));
    try std.testing.expect(!isTenantDefaultOneFallback(src, 7));
    try std.testing.expect(isTenantDefaultOneFallback(src, 10));
    try std.testing.expect(!isTenantDefaultOneFallback(src, 13));
    try std.testing.expect(!isTenantDefaultOneFallback("    const tenant_id = v catch 10;", 1));
    try std.testing.expect(!isTenantDefaultOneFallback("const page = 1;", 1));
}
