//! Pure `std` output-limiting helpers for `zmodu ci`.
//!
//! Extracts bounded `error:` + `note:` blocks from compiler output, test
//! failure lines, compact JSON gate summaries and audit/doctor/harden finding
//! summaries so CI output stays small enough for AI agent context windows.

const std = @import("std");

pub const FilterResult = struct {
    text: []u8,
    shown_blocks: usize,
    total_blocks: usize,

    pub fn deinit(self: FilterResult, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
    }
};

/// Iterate lines over `full_log` without allocating. Trailing `\r` is stripped.
fn nextLine(full_log: []const u8, pos: *usize) ?[]const u8 {
    if (pos.* >= full_log.len) return null;
    const start = pos.*;
    if (std.mem.indexOfScalarPos(u8, full_log, start, '\n')) |nl| {
        pos.* = nl + 1;
        var line = full_log[start..nl];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        return line;
    }
    pos.* = full_log.len;
    var line = full_log[start..];
    if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
    return line;
}

fn isErrorLine(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "error:") != null;
}

fn isNoteLine(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "note:") != null;
}

fn appendOutLine(out: *std.ArrayList(u8), allocator: std.mem.Allocator, line: []const u8, count: *usize) !void {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (count.* > 0) try out.append(allocator, '\n');
    try out.appendSlice(allocator, trimmed);
    count.* += 1;
}

fn finishText(out: *std.ArrayList(u8), allocator: std.mem.Allocator) ![]u8 {
    const text = try out.toOwnedSlice(allocator);
    return text;
}

/// Extract up to `max_blocks` blocks of (`error:` line + up to 2 following
/// `note:` lines) and at most `max_lines` total lines. `total_blocks` always
/// counts every `error:` line in `full_log`, even blocks omitted from `text`.
pub fn extractErrorFilter(
    allocator: std.mem.Allocator,
    full_log: []const u8,
    max_blocks: usize,
    max_lines: usize,
) !FilterResult {
    var total_blocks: usize = 0;
    var count_pos: usize = 0;
    while (nextLine(full_log, &count_pos)) |line| {
        if (isErrorLine(line)) total_blocks += 1;
    }

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var line_count: usize = 0;
    var shown_blocks: usize = 0;

    var pos: usize = 0;
    outer: while (nextLine(full_log, &pos)) |line| {
        if (!isErrorLine(line)) continue;
        if (shown_blocks >= max_blocks or line_count >= max_lines) break :outer;
        try appendOutLine(&out, allocator, line, &line_count);
        shown_blocks += 1;

        var notes: usize = 0;
        while (notes < 2 and line_count < max_lines) {
            const before = pos;
            const candidate = nextLine(full_log, &pos) orelse break;
            if (isErrorLine(candidate)) {
                pos = before;
                break;
            }
            if (isNoteLine(candidate)) {
                try appendOutLine(&out, allocator, candidate, &line_count);
                notes += 1;
                continue;
            }
            const trimmed = std.mem.trim(u8, candidate, " \t\r");
            if (trimmed.len == 0) continue;
            pos = before;
            break;
        }
    }

    const text = try finishText(&out, allocator);
    return .{
        .text = text,
        .shown_blocks = shown_blocks,
        .total_blocks = total_blocks,
    };
}

pub fn extractErrorSummary(
    allocator: std.mem.Allocator,
    full_log: []const u8,
    max_blocks: usize,
    max_lines: usize,
) ![]u8 {
    const res = try extractErrorFilter(allocator, full_log, max_blocks, max_lines);
    return res.text;
}

/// First `max_lines` non-empty (trimmed) lines, newline-separated.
pub fn headLines(allocator: std.mem.Allocator, text: []const u8, max_lines: usize) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var pos: usize = 0;
    var count: usize = 0;
    while (nextLine(text, &pos)) |line| {
        if (count >= max_lines) break;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (count > 0) try out.append(allocator, '\n');
        try out.appendSlice(allocator, trimmed);
        count += 1;
    }
    return finishText(&out, allocator);
}

fn isTestFailureLine(line: []const u8) bool {
    const needles = [_][]const u8{ "FAIL", "failed", "error:", "leaked", "expected", "panic" };
    for (needles) |n| {
        if (std.mem.indexOf(u8, line, n) != null) return true;
    }
    return false;
}

/// Up to `max_lines` failure-looking lines from `zig build test` output
/// (FAIL / error: / leaked / expected / panic / failed); falls back to the
/// first `max_lines` non-empty lines when none match.
pub fn extractTestFailureSummary(allocator: std.mem.Allocator, log: []const u8, max_lines: usize) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var pos: usize = 0;
    var count: usize = 0;
    while (nextLine(log, &pos)) |line| {
        if (count >= max_lines) break;
        if (!isTestFailureLine(line)) continue;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        try appendOutLine(&out, allocator, trimmed, &count);
    }
    if (count > 0) return finishText(&out, allocator);
    out.deinit(allocator);
    return headLines(allocator, log, max_lines);
}

fn utf8Prefix(bytes: []const u8, max_bytes: usize) []const u8 {
    if (bytes.len <= max_bytes) return bytes;
    var end = max_bytes;
    // Walk back over continuation bytes so the cut lands before a lead byte.
    while (end > 0 and (bytes[end] & 0xC0) == 0x80) {
        end -= 1;
    }
    return bytes[0..end];
}

/// Compact free-form text into <= `max_lines` non-empty lines joined by ` | `
/// and truncated to at most `max_bytes` (UTF-8-safe).
pub fn compactSummary(
    allocator: std.mem.Allocator,
    text: []const u8,
    max_lines: usize,
    max_bytes: usize,
) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var pos: usize = 0;
    var count: usize = 0;
    while (nextLine(text, &pos)) |line| {
        if (count >= max_lines) break;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (count > 0) try out.appendSlice(allocator, " | ");
        try out.appendSlice(allocator, trimmed);
        count += 1;
    }
    const joined = try finishText(&out, allocator);
    defer allocator.free(joined);
    return allocator.dupe(u8, utf8Prefix(joined, max_bytes));
}

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    if (v != .string) return null;
    return v.string;
}

fn getInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    if (v != .integer) return null;
    return v.integer;
}

fn getBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    if (v != .bool) return null;
    return v.bool;
}

fn appendSanitized(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8, max_len: usize) !void {
    const slice = utf8Prefix(s, max_len);
    for (slice) |c| {
        switch (c) {
            '\n', '\r', '\t' => try out.append(allocator, ' '),
            else => try out.append(allocator, c),
        }
    }
}

/// Append one `rule file:line message [severity]` line (line fields sanitized).
fn appendFindingLine(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    item: std.json.Value,
    fallback_label: ?[]const u8,
) !void {
    if (item != .object) {
        if (fallback_label) |lbl| {
            try out.print(allocator, "{s}\n", .{lbl});
        } else {
            try out.appendSlice(allocator, "finding\n");
        }
        return;
    }
    const obj = item.object;
    const rule = getStr(obj, "rule") orelse getStr(obj, "kind") orelse "finding";
    const file = getStr(obj, "file") orelse getStr(obj, "module") orelse getStr(obj, "subject") orelse "?";
    const msg = getStr(obj, "message") orelse getStr(obj, "detail") orelse "";
    const sev = getStr(obj, "severity");

    if (getInt(obj, "line")) |line_no| {
        const prefix = try std.fmt.allocPrint(allocator, "{s} {s}:{d} ", .{ rule, file, line_no });
        defer allocator.free(prefix);
        try out.appendSlice(allocator, prefix);
    } else {
        const prefix = try std.fmt.allocPrint(allocator, "{s} {s} ", .{ rule, file });
        defer allocator.free(prefix);
        try out.appendSlice(allocator, prefix);
    }
    try appendSanitized(out, allocator, msg, 240);
    if (sev) |s| {
        if (s.len > 0 and !std.mem.eql(u8, s, "blocking")) {
            try out.appendSlice(allocator, " [");
            try appendSanitized(out, allocator, s, 24);
            try out.appendSlice(allocator, "]");
        }
    }
    try out.append(allocator, '\n');
}

pub fn formatAuditFailureSummary(
    allocator: std.mem.Allocator,
    audit_json: []const u8,
    max_items: usize,
) ![]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, audit_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidAuditJson;
    const v = parsed.value.object.get("violations") orelse return error.InvalidAuditJson;
    if (v != .array) return error.InvalidAuditJson;
    const items = v.array.items;

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var shown: usize = 0;
    for (items) |item| {
        if (shown >= max_items) break;
        if (item != .object) continue;
        try appendFindingLine(allocator, &out, item, null);
        shown += 1;
    }
    if (items.len > shown) {
        try out.print(
            allocator,
            "... {d} more (run zmodu audit --new-only --json for full report)\n",
            .{items.len - shown},
        );
    }
    return finishText(&out, allocator);
}

pub fn formatHardenFailureSummary(
    allocator: std.mem.Allocator,
    harden_json: []const u8,
    max_items: usize,
) ![]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, harden_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidHardenJson;
    const f = parsed.value.object.get("findings") orelse return error.InvalidHardenJson;
    if (f != .array) return error.InvalidHardenJson;
    const items = f.array.items;

    var blocking_total: usize = 0;
    for (items) |item| {
        if (item == .object and (getBool(item.object, "blocking") orelse true)) blocking_total += 1;
    }
    const filter_blocking = blocking_total > 0;

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var shown: usize = 0;
    var matched: usize = 0;
    for (items) |item| {
        if (item != .object) continue;
        if (filter_blocking and !(getBool(item.object, "blocking") orelse false)) continue;
        matched += 1;
        if (shown >= max_items) continue;
        try appendFindingLine(allocator, &out, item, null);
        shown += 1;
    }
    if (matched > shown) {
        try out.print(allocator, "... {d} more (run zmodu harden --json for full report)\n", .{matched - shown});
    }
    return finishText(&out, allocator);
}

pub fn formatDoctorFailureSummary(
    allocator: std.mem.Allocator,
    doctor_json: []const u8,
    max_items: usize,
) ![]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, doctor_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidDoctorJson;

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var shown: usize = 0;
    var total_candidates: usize = 0;

    for ([_][]const u8{ "findings", "boundaries" }) |key| {
        const arr_v = parsed.value.object.get(key) orelse continue;
        if (arr_v != .array) continue;
        for (arr_v.array.items) |item| {
            if (item != .object) continue;
            if (std.mem.eql(u8, key, "boundaries") and !(getBool(item.object, "blocking") orelse true)) continue;
            total_candidates += 1;
            if (shown >= max_items) continue;
            try appendFindingLine(allocator, &out, item, null);
            shown += 1;
        }
    }
    if (total_candidates > shown) {
        try out.print(allocator, "... {d} more (run zmodu doctor for full report)\n", .{total_candidates - shown});
    }
    return finishText(&out, allocator);
}

pub fn jsonBoolField(allocator: std.mem.Allocator, json: []const u8, field: []const u8) !bool {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidJsonShape;
    const v = parsed.value.object.get(field) orelse return error.InvalidJsonShape;
    if (v != .bool) return error.InvalidJsonShape;
    return v.bool;
}

test "extract error blocks caps at 5 blocks and 40 lines over >200 note lines" {
    const allocator = std.testing.allocator;
    var log = std.ArrayList(u8).empty;
    defer log.deinit(allocator);
    for (0..8) |b| {
        try log.print(allocator, "src/f{d}.zig:10:5: error: E{d} bad thing\n", .{ b, b });
        for (0..40) |n| {
            try log.print(allocator, "src/f{d}.zig:11:{d}: note: detail {d}\n", .{ b, n, n });
        }
        try log.appendSlice(allocator, "        const x = 1;\n");
    }

    const res = try extractErrorFilter(allocator, log.items, 5, 40);
    defer res.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 8), res.total_blocks);
    try std.testing.expectEqual(@as(usize, 5), res.shown_blocks);

    var line_count: usize = 0;
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, res.text, "\n"), '\n');
    while (it.next()) |_| line_count += 1;
    try std.testing.expect(line_count <= 40);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "error: E0 bad thing") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "error: E4 bad thing") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "error: E5") == null);
    // Each block has at most 2 note lines, so all 40 note lines per block must be omitted past the 2nd.
    try std.testing.expect(std.mem.indexOf(u8, res.text, "note: detail 2\n") == null);
}

test "extract error blocks counts total K beyond max_blocks and honors max_lines" {
    const allocator = std.testing.allocator;
    var log = std.ArrayList(u8).empty;
    defer log.deinit(allocator);
    for (0..12) |i| {
        try log.print(allocator, "error: number {d}\nsrc/x.zig context line\n", .{i});
    }
    const res = try extractErrorFilter(allocator, log.items, 3, 40);
    defer res.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 12), res.total_blocks);
    try std.testing.expectEqual(@as(usize, 3), res.shown_blocks);
    try std.testing.expectEqualStrings("error: number 0\nerror: number 1\nerror: number 2", res.text);

    const tight = try extractErrorFilter(allocator, log.items, 10, 4);
    defer tight.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 12), tight.total_blocks);
    try std.testing.expect(tight.shown_blocks <= 4);
    const summary = try extractErrorSummary(allocator, log.items, 2, 40);
    defer allocator.free(summary);
    try std.testing.expectEqualStrings("error: number 0\nerror: number 1", summary);
}

test "extract error blocks stops at non-note non-blank and resumes next error" {
    const allocator = std.testing.allocator;
    const log =
        "src/a.zig:1:1: error: first\n" ++
        "src/a.zig:2:1: note: keep note 1\n" ++
        "\n" ++
        "src/a.zig:3:1: note: keep note 2 after blank\n" ++
        "    callSite();\n" ++
        "src/a.zig:4:1: note: must not be attached to first block\n" ++
        "src/b.zig:5:1: error: second\r\n" ++
        "src/b.zig:6:1: note: keep note 3\r\n" ++
        "src/b.zig:7:1: error: third\n";
    const res = try extractErrorFilter(allocator, log, 5, 40);
    defer res.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), res.total_blocks);
    try std.testing.expectEqual(@as(usize, 3), res.shown_blocks);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "must not be attached") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "keep note 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "keep note 2 after blank") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "keep note 3") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "callSite") == null);

    const zero = try extractErrorFilter(allocator, log, 0, 40);
    defer zero.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), zero.total_blocks);
    try std.testing.expectEqual(@as(usize, 0), zero.shown_blocks);
    try std.testing.expectEqualStrings("", zero.text);
}

test "fallback lines caps to 30 lines when log has no error blocks" {
    const allocator = std.testing.allocator;
    var log = std.ArrayList(u8).empty;
    defer log.deinit(allocator);
    for (0..50) |i| try log.print(allocator, "ld: symbol {d} not found\n", .{i});
    const fb = try headLines(allocator, log.items, 30);
    defer allocator.free(fb);
    try std.testing.expect(std.mem.startsWith(u8, fb, "ld: symbol 0 not found\n"));
    try std.testing.expect(std.mem.indexOf(u8, fb, "ld: symbol 29 not found") != null);
    try std.testing.expect(std.mem.indexOf(u8, fb, "ld: symbol 30 not found") == null);

    const empty_res = try extractErrorFilter(allocator, "ld: symbol missing\n", 5, 40);
    defer empty_res.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), empty_res.total_blocks);
    try std.testing.expectEqualStrings("", empty_res.text);
}

test "test failure summary filters failure lines and falls back" {
    const allocator = std.testing.allocator;
    const log =
        "1/4 test.pass ... OK\n" ++
        "2/4 test.bad ... expected 5, found 3\n" ++
        "error: TestExpectedEqual\n" ++
        "3/4 other ... OK\n" ++
        "leaked 12 bytes\n";
    const s = try extractTestFailureSummary(allocator, log, 40);
    defer allocator.free(s);
    try std.testing.expect(std.mem.indexOf(u8, s, "test.pass") == null);
    try std.testing.expect(std.mem.indexOf(u8, s, "expected 5, found 3") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "error: TestExpectedEqual") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "leaked 12 bytes") != null);

    const noisy = try extractTestFailureSummary(allocator, "all quiet here\n", 40);
    defer allocator.free(noisy);
    try std.testing.expectEqualStrings("all quiet here", noisy);
}

test "audit failure summary caps at 20 items with ellipsis hint and escaped strings" {
    const allocator = std.testing.allocator;
    var json = std.ArrayList(u8).empty;
    defer json.deinit(allocator);
    try json.appendSlice(allocator, "{\"pass\":false,\"violations\":[");
    for (0..35) |i| {
        if (i > 0) try json.append(allocator, ',');
        try json.print(
            allocator,
            "{{\"rule\":\"b3\",\"file\":\"src/m{d}.zig\",\"line\":{d},\"severity\":\"blocking\",\"message\":\"quoted \\\"q\\\" backslash \\\\ and newline\\nsecond\"}}",
            .{ i, 10 + i },
        );
    }
    try json.appendSlice(allocator, "]}");

    const out = try formatAuditFailureSummary(allocator, json.items, 20);
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "b3 src/m0.zig:10 ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "b3 src/m19.zig:29 ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "src/m20.zig") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "... 15 more") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "run zmodu audit --new-only --json for full report") != null);
    // Embedded newline in message must be sanitized to a space (21 output lines total).
    var nl_count: usize = 0;
    for (out) |c| if (c == '\n') {
        nl_count += 1;
    };
    try std.testing.expectEqual(@as(usize, 21), nl_count);
    try std.testing.expect(std.mem.indexOf(u8, out, "quoted \"q\" backslash \\ and newline second") != null);

    const small = try formatAuditFailureSummary(allocator, "{\"pass\":false,\"violations\":[{\"rule\":\"a1\",\"file\":\"a.zig\",\"line\":1,\"severity\":\"blocking\",\"message\":\"m\"}]}", 20);
    defer allocator.free(small);
    try std.testing.expectEqualStrings("a1 a.zig:1 m\n", small);
}

test "harden and doctor failure summaries are bounded" {
    const allocator = std.testing.allocator;
    const harden_json =
        \\{"pass":false,"blocking":3,"findings":[
        \\{"rule":"h1","blocking":true,"file":"src/a.zig","line":5,"message":"entropy issue"},
        \\{"rule":"advisory","blocking":false,"file":"src/b.zig","line":6,"message":"advisory msg"},
        \\{"rule":"h2","blocking":true,"file":"src/c.zig","line":7,"message":"secret issue"},
        \\{"rule":"h3","blocking":true,"file":"src/d.zig","line":8,"message":"tls issue"}
        \\]}
    ;
    const hs = try formatHardenFailureSummary(allocator, harden_json, 2);
    defer allocator.free(hs);
    try std.testing.expect(std.mem.indexOf(u8, hs, "h1 src/a.zig:5 entropy issue") != null);
    try std.testing.expect(std.mem.indexOf(u8, hs, "h2 src/c.zig:7 secret issue") != null);
    try std.testing.expect(std.mem.indexOf(u8, hs, "advisory") == null);
    try std.testing.expect(std.mem.indexOf(u8, hs, "... 1 more") != null);

    const doctor_json =
        \\{"ok":false,"findings":[{"kind":"cycle","subject":"a->b->a","detail":"dependency cycle"}],
        \\"boundaries":[{"kind":"private_import","module":"order","file":"src/api.zig","message":"imports private persistence","blocking":true}]}
    ;
    const ds = try formatDoctorFailureSummary(allocator, doctor_json, 5);
    defer allocator.free(ds);
    try std.testing.expect(std.mem.indexOf(u8, ds, "cycle a->b->a dependency cycle") != null);
    try std.testing.expect(std.mem.indexOf(u8, ds, "imports private persistence") != null);
}

test "compactSummary truncates to max_bytes on UTF-8 boundary and jsonBoolField" {
    const allocator = std.testing.allocator;
    const long_text = "第一行内容\n第二行内容\n第三行内容\n第四行内容";
    const c = try compactSummary(allocator, long_text, 2, 20);
    defer allocator.free(c);
    try std.testing.expect(c.len <= 20);
    try std.testing.expect(std.unicode.utf8ValidateSlice(c));
    const one_line = try compactSummary(allocator, long_text, 1, 100);
    defer allocator.free(one_line);
    try std.testing.expectEqualStrings("第一行内容", one_line);

    try std.testing.expect(try jsonBoolField(allocator, "{\"ok\":true}", "ok"));
    try std.testing.expect(!(try jsonBoolField(allocator, "{\"pass\":false}", "pass")));
}
