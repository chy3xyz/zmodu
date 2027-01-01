//! Pure-std helpers for layered audit rules (issue #58: shard file names,
//! write-call detection and wide `.{ ... }` response advisory b35).
//!
//! This module intentionally imports only `std` so its string rules can be
//! unit-tested standalone without pulling in `modulith` or `audit.zig`.

const std = @import("std");

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isIdent(s: []const u8) bool {
    if (s.len == 0) return false;
    if (!std.ascii.isAlphabetic(s[0]) and s[0] != '_') return false;
    for (s[1..]) |c| if (!isIdentChar(c)) return false;
    return true;
}

fn isTestBaseName(stem: []const u8) bool {
    if (std.mem.eql(u8, stem, "test") or std.mem.eql(u8, stem, "tests")) return true;
    if (std.mem.startsWith(u8, stem, "test_")) return true;
    if (std.mem.endsWith(u8, stem, "_test")) return true;
    return false;
}

fn isLayerFile(file_name: []const u8, prefix: []const u8) bool {
    if (!std.mem.startsWith(u8, file_name, prefix)) return false;
    if (!std.mem.endsWith(u8, file_name, ".zig")) return false;
    const stem = file_name[0 .. file_name.len - ".zig".len];
    if (stem.len < prefix.len) return false;
    if (isTestBaseName(stem)) return false;
    return true;
}

/// `service.zig`, `service_orders.zig` (any `service*.zig`) excluding test files.
pub fn isServiceLayerFile(file_name: []const u8) bool {
    return isLayerFile(file_name, "service");
}

/// `persistence.zig`, `persistence_orders.zig` excluding test files.
pub fn isPersistenceLayerFile(file_name: []const u8) bool {
    return isLayerFile(file_name, "persistence");
}

/// `api.zig`, `api_orders.zig` excluding test files.
pub fn isApiLayerFile(file_name: []const u8) bool {
    return isLayerFile(file_name, "api");
}

/// True when the prefix occurrence at `pos` is not glued to a longer
/// identifier / member chain (so `group.delete` does not match `p.delete`).
fn hasPrefixBoundary(line: []const u8, pos: usize) bool {
    if (pos == 0) return true;
    const prev = line[pos - 1];
    return !isIdentChar(prev) and prev != '.';
}

/// Method name starting with `verb` followed by an argument list opener
/// `(` or generic `<`; allows domain verbs like `createOrder` or
/// `updateOrderStatus` while rejecting bare field accesses like `createTime`.
fn startsVerbCall(after: []const u8, verb: []const u8) bool {
    if (!std.mem.startsWith(u8, after, verb)) return false;
    var j: usize = verb.len;
    while (j < after.len and isIdentChar(after[j])) : (j += 1) {}
    while (j < after.len and (after[j] == ' ' or after[j] == '\t')) : (j += 1) {}
    return j < after.len and (after[j] == '(' or after[j] == '<');
}

fn matchVerbPrefix(line: []const u8, prefixes: []const []const u8, verbs: []const []const u8) bool {
    for (prefixes) |prefix| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, line, from, prefix)) |pos| {
            from = pos + prefix.len;
            if (!hasPrefixBoundary(line, pos)) continue;
            const after = line[from..];
            for (verbs) |verb| {
                if (startsVerbCall(after, verb)) return true;
            }
        }
    }
    return false;
}

const domain_write_prefixes = [_][]const u8{
    "self.crud.",
    "self.persistence.",
    "self.p.",
    "p.",
    "crud.",
    "crud_helpers.",
    "self.repo.",
    "repo.",
};

const domain_write_verbs = [_][]const u8{
    "create",
    "insert",
    "update",
    "delete",
    "upsert",
    "save",
};

// `exec`/`execTx` are counted as writes on pool/persistence handles, never on
// a bare `tx.exec(` (already running on a transaction handle).
const exec_write_prefixes = [_][]const u8{
    "self.persistence.",
    "self.repo.",
    "self.db.",
    "self.client.",
};

/// A write-shaped call on a line (comment/string-stripped source recommended):
/// - domain write helpers on crud/persistence/repo/`p.` receivers, with method
///   prefix matching (`createOrder`, `updateOrderStatus`, `insertBatch`, ...);
/// - `exec` / `execTx` on `self.persistence.` / `self.repo.` / `self.db.` /
///   `self.client.` (never `tx.exec(`);
/// - zent builder write terminators `.Save(` / `.SaveOne(`.
pub fn isWriteCall(line: []const u8) bool {
    if (matchVerbPrefix(line, &domain_write_prefixes, &domain_write_verbs)) return true;
    if (matchVerbPrefix(line, &exec_write_prefixes, &.{"exec"})) return true;
    if (std.mem.indexOf(u8, line, ".Save(") != null) return true;
    if (std.mem.indexOf(u8, line, ".SaveOne(") != null) return true;
    return false;
}

/// True when a function signature (or continuation line) declares a parameter
/// named `tx` (`tx:` or `tx :`), meaning the caller already provides a tx.
/// Word boundary before `tx` prevents matching `ctx:` or `app_tx:`.
pub fn hasTxParam(line: []const u8) bool {
    const needles = [_][]const u8{ "tx:", "tx :" };
    for (needles) |needle_slice| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, line, from, needle_slice)) |pos| {
            from = pos + needle_slice.len;
            if (hasPrefixBoundary(line, pos)) return true;
        }
    }
    return false;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn skipQuoted(line: []const u8, start: usize) usize {
    const quote = line[start];
    var i = start + 1;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\' and i + 1 < line.len) {
            i += 1;
            continue;
        }
        if (line[i] == quote) return i + 1;
    }
    return line.len;
}

/// Offset of the comma separating `jsonStruct(status, payload)`, or null.
fn jsonArgComma(line: []const u8, after_open_paren: usize) ?usize {
    var depth: usize = 1;
    var i: usize = after_open_paren;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (c == '"' or line[i] == '\'') {
            i = skipQuoted(line, i) - 1;
            continue;
        }
        if (c == '(' or c == '[' or c == '{') depth += 1;
        if (c == ')' or c == ']' or c == '}') {
            if (depth <= 1) return null;
            depth -= 1;
        }
        if (c == ',' and depth == 1) return i;
    }
    return null;
}

/// Evaluate a trimmed field value expression; return it when it looks like a
/// raw entity/row-list variable rather than a literal, DTO or conversion.
fn rawEntityFieldValue(value: []const u8, whole_line: []const u8) ?[]const u8 {
    const toks = [_][]const u8{ "toDto(", "dupeDto(", "toDtoList(", "dupeDtoList(" };
    for (toks) |tok| {
        if (std.mem.indexOf(u8, whole_line, tok) != null) return null;
    }
    if (!isIdent(value)) return null;
    if (std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "false") or
        std.mem.eql(u8, value, "null") or std.mem.eql(u8, value, "undefined")) return null;
    if (containsIgnoreCase(value, "dto")) return null;

    const raw_markers = [_][]const u8{
        "row",   "item",   "user", "entity", "entities", "product",
        "order", "record", "data", "list",   "result",   "model",
    };
    for (raw_markers) |m| {
        if (containsIgnoreCase(value, m)) return value;
    }
    return null;
}

/// Inspect `ctx.jsonStruct(status, .{ .k = v, ... })` on a single line and
/// return the first top-level field value that looks like a raw entity/list
/// variable (used by advisory b35). Pure literal envelopes like
/// `.{ .ok = true, .count = 0 }` or DTO values return null.
pub fn jsonStructLiteralRawField(line: []const u8) ?[]const u8 {
    const call = "ctx.jsonStruct(";
    const p = std.mem.indexOf(u8, line, call) orelse return null;
    const after_paren = p + call.len;
    const comma = jsonArgComma(line, after_paren) orelse return null;

    const after_comma = line[comma + 1 ..];
    const rest = std.mem.trimStart(u8, after_comma, " \t\r");
    if (rest.len < 2 or rest[0] != '.') return null;
    const after_dot = std.mem.trimStart(u8, rest[1..], " \t");
    if (after_dot.len == 0 or after_dot[0] != '{') return null;
    const dot_pos = comma + 1 + (after_comma.len - rest.len);
    const brace_pos = dot_pos + 1 + (rest[1..].len - after_dot.len);
    const body_start = brace_pos + 1;

    var depth: usize = 1;
    var close_idx: usize = line.len;
    var i: usize = body_start;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (c == '"' or c == '\'') {
            i = skipQuoted(line, i) - 1;
            continue;
        }
        if (c == '{') depth += 1;
        if (c == '}') {
            depth -= 1;
            if (depth == 0) {
                close_idx = i;
                break;
            }
        }
    }
    if (close_idx >= line.len or close_idx <= body_start) return null;
    const body = line[body_start..close_idx];

    var seg_start: usize = 0;
    var j: usize = 0;
    var d: usize = 0;
    while (j <= body.len) : (j += 1) {
        if (j < body.len) {
            const c = body[j];
            if (c == '"' or c == '\'') {
                j = skipQuoted(body, j) - 1;
                continue;
            }
            if (c == '(' or c == '[' or c == '{') d += 1;
            if (c == ')' or c == ']' or c == '}') {
                if (d > 0) d -= 1;
            }
            if (c != ',' or d != 0) continue;
        }
        const seg = std.mem.trim(u8, body[seg_start..j], " \t\r\n");
        seg_start = j + 1;
        if (seg.len < 2 or seg[0] != '.') continue;
        const eq = std.mem.indexOfScalar(u8, seg, '=') orelse continue;
        if (eq + 1 < seg.len and seg[eq + 1] == '=') continue;
        const field_name = std.mem.trim(u8, seg[1..eq], " \t");
        if (!isIdent(field_name)) continue;
        const val = std.mem.trim(u8, seg[eq + 1 ..], " \t");
        if (rawEntityFieldValue(val, line)) |hit| return hit;
    }
    return null;
}

test "layer file helpers accept shards and reject test files" {
    try std.testing.expect(isServiceLayerFile("service.zig"));
    try std.testing.expect(isServiceLayerFile("service_orders.zig"));
    try std.testing.expect(!isServiceLayerFile("service_test.zig"));
    try std.testing.expect(!isServiceLayerFile("tests.zig"));
    try std.testing.expect(!isServiceLayerFile("test_service.zig"));
    try std.testing.expect(!isServiceLayerFile("api_orders.zig"));
    try std.testing.expect(isPersistenceLayerFile("persistence_orders.zig"));
    try std.testing.expect(!isPersistenceLayerFile("persistence_test.zig"));
    try std.testing.expect(isApiLayerFile("api.zig"));
    try std.testing.expect(isApiLayerFile("api_orders.zig"));
    try std.testing.expect(!isApiLayerFile("api_test.zig"));
}

test "isWriteCall covers domain prefixes, zent Save, and excludes tx.exec and fields" {
    try std.testing.expect(isWriteCall("try self.persistence.createOrder(a, b);"));
    try std.testing.expect(isWriteCall("try p.updateOrderStatus(id, 1);"));
    try std.testing.expect(isWriteCall("try crud_helpers.insertBatch(rows);"));
    try std.testing.expect(isWriteCall("try self.crud.deleteById(id);"));
    try std.testing.expect(isWriteCall("try self.db.exec(\"DELETE FROM t\", &.{});"));
    try std.testing.expect(isWriteCall("cb.Save() catch {};"));
    try std.testing.expect(isWriteCall("try ub.SaveOne();"));
    try std.testing.expect(!isWriteCall("tx.exec(\"UPDATE t\", &.{})"));
    try std.testing.expect(!isWriteCall("const t = row.createTime;"));
    try std.testing.expect(!isWriteCall("group.delete("));
    try std.testing.expect(!isWriteCall("const f = self.persistence.create"));
}

test "hasTxParam matches tx param but not ctx or prefix names" {
    try std.testing.expect(hasTxParam("pub fn updateOrder(tx: anytype, id: i64) !void {"));
    try std.testing.expect(hasTxParam("pub fn updateOrder(tx : *Tx, id: i64) !void {"));
    try std.testing.expect(!hasTxParam("pub fn h(ctx: *http.Context, app_tx: u32) !void {"));
}

test "jsonStructLiteralRawField flags raw entity fields only" {
    try std.testing.expectEqualStrings("rows", jsonStructLiteralRawField("try ctx.jsonStruct(200, .{ .list = rows, .total = n });").?);
    try std.testing.expectEqualStrings("user", jsonStructLiteralRawField("try ctx.jsonStruct(200, .{ .ok = true, .user = user });").?);
    try std.testing.expect(jsonStructLiteralRawField("try ctx.jsonStruct(200, .{ .ok = true, .count = 0 });") == null);
    try std.testing.expect(jsonStructLiteralRawField("try ctx.jsonStruct(200, .{ .list = dtos, .total = n });") == null);
    try std.testing.expect(jsonStructLiteralRawField("try ctx.jsonStruct(200, .{ .list = toDtoList(rows), .total = n });") == null);
    try std.testing.expect(jsonStructLiteralRawField("try ctx.jsonStruct(200, .{ .meta = .{ .a = 1, .b = 2 }, .user = user });") != null);
}
