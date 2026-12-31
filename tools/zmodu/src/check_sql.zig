//! `zmodu check-sql` (#52) — offline SQL placeholder checker (plus optional psql PREPARE).
//!
//! Self-contained (std-only) module. Scans `<dir>/src/**/*.zig` for SQL literal
//! arguments passed to `.queryRow*` / `.queryRows*` / `.exec*` / `.execute*` calls,
//! counts placeholders outside SQL quotes/comments, and compares them against
//! bound tuple literals (`&.{...}` / `.{...}`).
//!
//! Rules:
//!   error     `sql-placeholder-count`    `?` or `$N` count / sequence vs bound args mismatch
//!   error     `sql-prepare-failed`       optional `psql` PREPARE check failed (needs --db + --prepare)
//!   advisory  `sql-placeholder-count`    bound args unknown (non-literal tuple) or dynamic SQL
//!   advisory  `sql-placeholder-mixed`    SQL mixes `?` and `$N` placeholders
//!
//! Line-level suppressions:
//!   `// audit: ignore` / `// audit: ignore check-sql` / `// check-sql: ignore` / `-- audit: ignore`

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Dir = Io.Dir;

pub const usage =
    \\Usage: zmodu check-sql [dir] [--json] [--db <url>] [--prepare]
    \\
    \\Checks SQL placeholder counts in Zig string literals under <dir>/src (default ".").
    \\  --json         emit compact JSON report on stdout
    \\  --db <url>     database URL (only used together with --prepare)
    \\  --prepare      also PREPARE static SQL via external `psql` subprocess
    \\  -h, --help     show this help and exit 0
    \\
    \\Exit codes: 0 = no errors, 1 = errors found, 2 = bad arguments / unreadable directory.
    \\
;

pub const Finding = struct {
    rule: []u8,
    file: []u8,
    line: usize,
    message: []u8,
    sql_preview: []u8,

    pub fn create(
        allocator: std.mem.Allocator,
        rule: []const u8,
        file: []const u8,
        line: usize,
        message: []const u8,
        sql_preview: []const u8,
    ) !Finding {
        const r = try allocator.dupe(u8, rule);
        errdefer allocator.free(r);
        const f = try allocator.dupe(u8, file);
        errdefer allocator.free(f);
        const m = try allocator.dupe(u8, message);
        errdefer allocator.free(m);
        const p = try allocator.dupe(u8, sql_preview);
        return .{ .rule = r, .file = f, .line = line, .message = m, .sql_preview = p };
    }

    pub fn deinit(self: *Finding, allocator: std.mem.Allocator) void {
        allocator.free(self.rule);
        allocator.free(self.file);
        allocator.free(self.message);
        allocator.free(self.sql_preview);
        self.* = undefined;
    }
};

pub const Report = struct {
    checked: usize = 0,
    errors: std.ArrayList(Finding),
    advisory: std.ArrayList(Finding),

    pub fn init() Report {
        return .{ .checked = 0, .errors = .empty, .advisory = .empty };
    }

    pub fn deinit(self: *Report, allocator: std.mem.Allocator) void {
        for (self.errors.items) |*f| f.deinit(allocator);
        self.errors.deinit(allocator);
        for (self.advisory.items) |*f| f.deinit(allocator);
        self.advisory.deinit(allocator);
        self.* = undefined;
    }
};

pub const Options = struct {
    db_url: ?[]const u8 = null,
    prepare: bool = false,
};

// ==== Zig source lexer ====

const TokenKind = enum { ident, punct, string_lit, char_lit };

const Token = struct {
    kind: TokenKind,
    text: []const u8,
    line: usize,
    end_line: usize,
    multiline: bool = false,
};

fn isIdentStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}

fn isIdentChar(c: u8) bool {
    return isIdentStart(c) or (c >= '0' and c <= '9');
}

fn lexSource(allocator: std.mem.Allocator, src: []const u8) !std.ArrayList(Token) {
    var list = std.ArrayList(Token).empty;
    errdefer list.deinit(allocator);
    var i: usize = 0;
    var line: usize = 1;

    while (i < src.len) {
        const c = src[i];
        if (c == '\n') {
            line += 1;
            i += 1;
            continue;
        }
        if (c == ' ' or c == '\t' or c == '\r') {
            i += 1;
            continue;
        }
        // Line comment
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            while (i < src.len and src[i] != '\n') i += 1;
            continue;
        }
        // Block comment (Zig block comments may nest)
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            var depth: usize = 1;
            i += 2;
            while (i < src.len and depth > 0) {
                if (src[i] == '\n') line += 1;
                if (i + 1 < src.len and src[i] == '/' and src[i + 1] == '*') {
                    depth += 1;
                    i += 2;
                } else if (i + 1 < src.len and src[i] == '*' and src[i + 1] == '/') {
                    depth -= 1;
                    i += 2;
                } else {
                    i += 1;
                }
            }
            continue;
        }
        // Multiline string literal: consecutive lines starting with `\\` (after spaces/tabs)
        if (c == '\\' and i + 1 < src.len and src[i + 1] == '\\') {
            const start_line = line;
            const start = i;
            i += 2;
            while (i < src.len and src[i] != '\n') i += 1;
            while (i < src.len and src[i] == '\n') {
                var j = i + 1;
                while (j < src.len and (src[j] == ' ' or src[j] == '\t')) j += 1;
                if (j + 1 < src.len and src[j] == '\\' and src[j + 1] == '\\') {
                    line += 1;
                    i = j + 2;
                    while (i < src.len and src[i] != '\n') i += 1;
                } else {
                    break;
                }
            }
            try list.append(allocator, .{
                .kind = .string_lit,
                .text = src[start..i],
                .line = start_line,
                .end_line = line,
                .multiline = true,
            });
            continue;
        }
        // Normal string literal
        if (c == '"') {
            const start = i;
            const start_line = line;
            i += 1;
            while (i < src.len) {
                if (src[i] == '\n') break; // unterminated string recovery
                if (src[i] == '\\' and i + 1 < src.len) {
                    i += 2;
                    continue;
                }
                if (src[i] == '"') {
                    i += 1;
                    break;
                }
                i += 1;
            }
            const end = @min(i, src.len);
            try appendTok(&list, allocator, src[start..end], start_line, line, false);
            continue;
        }
        // Char literal
        if (c == '\'') {
            const start = i;
            i += 1;
            while (i < src.len and src[i] != '\n') {
                if (src[i] == '\\' and i + 1 < src.len) {
                    i += 2;
                    continue;
                }
                if (src[i] == '\'') {
                    i += 1;
                    break;
                }
                i += 1;
            }
            try appendTok(&list, allocator, src[start..i], line, line, false);
            continue;
        }
        if (isIdentStart(c)) {
            const start = i;
            i += 1;
            while (i < src.len and isIdentChar(src[i])) i += 1;
            try list.append(allocator, .{ .kind = .ident, .text = src[start..i], .line = line, .end_line = line });
            continue;
        }
        // Single-character punctuation token
        try list.append(allocator, .{ .kind = .punct, .text = src[i .. i + 1], .line = line, .end_line = line });
        i += 1;
    }
    return list;
}

fn appendTok(list: *std.ArrayList(Token), allocator: std.mem.Allocator, text: []const u8, l1: usize, l2: usize, multiline: bool) !void {
    const is_char = text.len >= 2 and text[0] == '\'';
    try list.append(allocator, .{
        .kind = if (multiline or text[0] == '"') .string_lit else if (is_char) .char_lit else .punct,
        .text = text,
        .line = l1,
        .end_line = l2,
        .multiline = multiline,
    });
}

fn isPunct(t: Token, ch: u8) bool {
    return t.kind == .punct and t.text.len == 1 and t.text[0] == ch;
}

fn decodeStringToken(allocator: std.mem.Allocator, tok: Token) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);

    if (tok.multiline) {
        var pos: usize = 0;
        var first = true;
        while (pos < tok.text.len) {
            // skip leading spaces/tabs on continuation lines
            while (pos < tok.text.len and (tok.text[pos] == ' ' or tok.text[pos] == '\t')) pos += 1;
            // skip leading `\\`
            if (pos + 1 < tok.text.len and tok.text[pos] == '\\' and tok.text[pos + 1] == '\\') pos += 2;
            const line_begin = pos;
            while (pos < tok.text.len and tok.text[pos] != '\n') pos += 1;
            var seg = tok.text[line_begin..pos];
            if (seg.len > 0 and seg[seg.len - 1] == '\r') seg = seg[0 .. seg.len - 1];
            if (!first) try buf.append(allocator, '\n');
            try buf.appendSlice(allocator, seg);
            first = false;
            if (pos < tok.text.len and tok.text[pos] == '\n') pos += 1;
        }
        return try buf.toOwnedSlice(allocator);
    }

    // Normal quoted string: tok.text includes surrounding `"` if terminated
    const raw = tok.text;
    const start: usize = if (raw.len > 0 and raw[0] == '"') 1 else 0;
    const end: usize = if (raw.len >= 2 and raw[raw.len - 1] == '"') raw.len - 1 else raw.len;
    var i = start;
    while (i < end) {
        const c = raw[i];
        if (c == '\\' and i + 1 < end) {
            const n = raw[i + 1];
            switch (n) {
                'n' => {
                    try buf.append(allocator, '\n');
                    i += 2;
                },
                'r' => {
                    try buf.append(allocator, '\r');
                    i += 2;
                },
                't' => {
                    try buf.append(allocator, '\t');
                    i += 2;
                },
                '"' => {
                    try buf.append(allocator, '"');
                    i += 2;
                },
                '\'' => {
                    try buf.append(allocator, '\'');
                    i += 2;
                },
                '\\' => {
                    try buf.append(allocator, '\\');
                    i += 2;
                },
                'x' => {
                    if (i + 3 < end) {
                        const v = std.fmt.parseInt(u8, raw[i + 2 .. i + 4], 16) catch null;
                        if (v) |b| {
                            try buf.append(allocator, b);
                            i += 4;
                            continue;
                        }
                    }
                    try buf.append(allocator, '\\');
                    i += 1;
                },
                else => {
                    // Preserve unknown escapes literally (conservative for SQL)
                    try buf.append(allocator, '\\');
                    try buf.append(allocator, n);
                    i += 2;
                },
            }
        } else {
            try buf.append(allocator, c);
            i += 1;
        }
    }
    return try buf.toOwnedSlice(allocator);
}

// ==== Call / tuple argument parsing ====

const ArgSpan = struct { start: usize, end: usize };
const ParsedCall = struct { args: [16]ArgSpan, count: usize };

fn parseCallArgs(tokens: []const Token, open_paren: usize) ?ParsedCall {
    var result: ParsedCall = undefined;
    result.count = 0;
    var depth: usize = 0;
    var arg_start = open_paren + 1;
    var j = arg_start;

    while (j < tokens.len) : (j += 1) {
        const t = tokens[j];
        if (t.kind != .punct) continue;
        const ch = t.text[0];
        if (ch == '(' or ch == '[' or ch == '{') {
            depth += 1;
        } else if (ch == ')' or ch == ']' or ch == '}') {
            if (ch == ')' and depth == 0) {
                if (j > arg_start) {
                    if (result.count >= result.args.len) return null;
                    result.args[result.count] = .{ .start = arg_start, .end = j };
                    result.count += 1;
                }
                return result;
            }
            if (depth > 0) depth -= 1;
        } else if (ch == ',' and depth == 0) {
            if (j > arg_start) {
                if (result.count >= result.args.len) return null;
                result.args[result.count] = .{ .start = arg_start, .end = j };
                result.count += 1;
            }
            arg_start = j + 1;
        }
    }
    return null; // unterminated call
}

fn singleStringArg(tokens: []const Token, span: ArgSpan) ?usize {
    if (span.end - span.start == 1 and tokens[span.start].kind == .string_lit) return span.start;
    return null;
}

/// Returns number of elements in `&.{...}` or `.{...}` literal, or null when the
/// argument is not a literal tuple (variable, slice, function result, etc.).
fn tupleElementCount(tokens: []const Token) ?usize {
    if (tokens.len == 0) return null;
    var i: usize = 0;
    if (isPunct(tokens[i], '&')) i += 1;
    if (i + 2 >= tokens.len) return null;
    if (!isPunct(tokens[i], '.') or !isPunct(tokens[i + 1], '{')) return null;

    // Verify matching outer brace lands on the very last token of this argument
    const close_idx = tokens.len - 1;
    if (!isPunct(tokens[close_idx], '}')) return null;
    var bdepth: usize = 0;
    var k: usize = i + 1;
    while (k <= close_idx) : (k += 1) {
        if (tokens[k].kind != .punct) continue;
        if (isPunct(tokens[k], '{')) {
            bdepth += 1;
        } else if (isPunct(tokens[k], '}')) {
            if (bdepth == 0) return null;
            bdepth -= 1;
            if (bdepth == 0 and k != close_idx) return null;
        }
    }
    if (bdepth != 0) return null;

    var count: usize = 0;
    var has_token = false;
    var depth: usize = 0;
    var p = i + 2;
    while (p < close_idx) : (p += 1) {
        const t = tokens[p];
        if (t.kind == .punct) {
            if (isPunct(t, ',') and depth == 0) {
                if (has_token) count += 1;
                has_token = false;
                continue;
            } else if (isPunct(t, '(') or isPunct(t, '[') or isPunct(t, '{')) {
                depth += 1;
            } else if (isPunct(t, ')') or isPunct(t, ']') or isPunct(t, '}')) {
                if (depth > 0) depth -= 1;
            }
        }
        has_token = true;
    }
    if (has_token) count += 1;
    return count;
}

// ==== SQL placeholder analysis ====

const SqlStats = struct {
    qmarks: usize = 0,
    dollar_occurrences: usize = 0,
    max_dollar: usize = 0,
    numbers: std.ArrayList(usize) = .empty,
    has_fmt: bool = false,

    fn deinit(self: *SqlStats, allocator: std.mem.Allocator) void {
        self.numbers.deinit(allocator);
    }

    fn hasNumber(self: *const SqlStats, n: usize) bool {
        for (self.numbers.items) |x| if (x == n) return true;
        return false;
    }
};

fn isDollarTagStart(c: u8) bool {
    return isIdentStart(c);
}

fn analyzeSql(allocator: std.mem.Allocator, sql: []const u8) !SqlStats {
    var stats: SqlStats = .{};
    errdefer stats.deinit(allocator);

    var i: usize = 0;
    while (i < sql.len) {
        const c = sql[i];
        // SQL string literal '...' with '' escaping
        if (c == '\'') {
            i += 1;
            while (i < sql.len) {
                if (sql[i] == '\'') {
                    if (i + 1 < sql.len and sql[i + 1] == '\'') {
                        i += 2;
                        continue;
                    }
                    i += 1;
                    break;
                }
                if (sql[i] == '\\' and i + 1 < sql.len) {
                    i += 2;
                    continue;
                }
                i += 1;
            }
            continue;
        }
        // Quoted identifier "..." ("" escape)
        if (c == '"') {
            i += 1;
            while (i < sql.len) {
                if (sql[i] == '"') {
                    if (i + 1 < sql.len and sql[i + 1] == '"') {
                        i += 2;
                        continue;
                    }
                    i += 1;
                    break;
                }
                i += 1;
            }
            continue;
        }
        // Line comment `-- ...`
        if (c == '-' and i + 1 < sql.len and sql[i + 1] == '-') {
            while (i < sql.len and sql[i] != '\n') i += 1;
            continue;
        }
        // Block comment `/* ... */` (nested supported)
        if (c == '/' and i + 1 < sql.len and sql[i + 1] == '*') {
            var depth: usize = 1;
            i += 2;
            while (i < sql.len and depth > 0) {
                if (i + 1 < sql.len and sql[i] == '/' and sql[i + 1] == '*') {
                    depth += 1;
                    i += 2;
                } else if (i + 1 < sql.len and sql[i] == '*' and sql[i + 1] == '/') {
                    depth -= 1;
                    i += 2;
                } else {
                    i += 1;
                }
            }
            continue;
        }
        if (c == '$') {
            if (i + 1 < sql.len and sql[i + 1] >= '0' and sql[i + 1] <= '9') {
                var n: usize = 0;
                i += 1;
                while (i < sql.len and sql[i] >= '0' and sql[i] <= '9') {
                    if (n < 100_000_000) n = n * 10 + (sql[i] - '0');
                    i += 1;
                }
                stats.dollar_occurrences += 1;
                if (n > stats.max_dollar) stats.max_dollar = n;
                if (!stats.hasNumber(n)) try stats.numbers.append(allocator, n);
                continue;
            }
            // Dollar-quoted string `$tag$...$tag$` or `$$...$$` (tag cannot start with digit)
            if (i + 1 < sql.len and (sql[i + 1] == '$' or isDollarTagStart(sql[i + 1]))) {
                var j = i + 1;
                if (sql[j] == '$') {
                    // empty tag -> "$$"
                } else {
                    j += 1;
                    while (j < sql.len and isIdentChar(sql[j])) j += 1;
                }
                if (j < sql.len and sql[j] == '$') {
                    const tag = sql[i .. j + 1];
                    if (std.mem.indexOf(u8, sql[j + 1 ..], tag)) |rel| {
                        i = j + 1 + rel + tag.len;
                        continue;
                    }
                }
            }
            i += 1;
            continue;
        }
        if (c == '?') {
            stats.qmarks += 1;
            i += 1;
            continue;
        }
        if (c == '{') {
            if (std.mem.startsWith(u8, sql[i..], "{s}") or
                std.mem.startsWith(u8, sql[i..], "{d}") or
                std.mem.startsWith(u8, sql[i..], "{any}"))
            {
                stats.has_fmt = true;
            }
        }
        i += 1;
    }
    return stats;
}

// ==== Line-level ignore helpers ====

fn sourceLine(src: []const u8, target_line: usize) []const u8 {
    if (target_line == 0) return "";
    var line: usize = 1;
    var pos: usize = 0;
    while (line < target_line and pos < src.len) {
        if (src[pos] == '\n') {
            line += 1;
            pos += 1;
        } else {
            pos += 1;
        }
    }
    const start = pos;
    while (pos < src.len and src[pos] != '\n') pos += 1;
    return src[start..pos];
}

fn isIgnoredRange(src: []const u8, first_line: usize, last_line: usize) bool {
    var ln = first_line;
    while (ln <= last_line) : (ln += 1) {
        const text = sourceLine(src, ln);
        if (std.mem.indexOf(u8, text, "// audit: ignore") != null) return true;
        if (std.mem.indexOf(u8, text, "// check-sql: ignore") != null) return true;
        if (std.mem.indexOf(u8, text, "-- audit: ignore") != null) return true;
    }
    return false;
}

fn makePreview(allocator: std.mem.Allocator, sql: []const u8, max_len: usize) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var in_space = false;
    for (sql) |c| {
        if (c == ' ' or c == '\n' or c == '\r' or c == '\t') {
            if (!in_space and out.items.len > 0 and out.items.len < max_len) try out.append(allocator, ' ');
            in_space = true;
            continue;
        }
        if (out.items.len >= max_len) break;
        try out.append(allocator, c);
        in_space = false;
    }
    return try out.toOwnedSlice(allocator);
}

fn appendFmt(list: *std.ArrayList(u8), allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    const s = try allocator.print(fmt, args);
    defer allocator.free(s);
    try list.appendSlice(allocator, s);
}

// ==== Offline scan core ====

const sql_call_prefixes = [_][]const u8{ "queryRow", "queryRows", "exec", "execute" };

fn isSqlCallName(name: []const u8) bool {
    for (sql_call_prefixes) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return true;
    }
    return false;
}

fn hasPreparableKeyword(sql: []const u8) bool {
    var i: usize = 0;
    while (i < sql.len and (sql[i] == ' ' or sql[i] == '\n' or sql[i] == '\t' or sql[i] == '\r' or sql[i] == ';')) i += 1;
    const start = i;
    while (i < sql.len and isIdentChar(sql[i])) i += 1;
    if (i == start) return false;
    const kw = sql[start..i];
    const keywords = [_][]const u8{ "SELECT", "WITH", "INSERT", "UPDATE", "DELETE", "VALUES", "MERGE" };
    for (keywords) |k| {
        if (std.ascii.eqlIgnoreCase(kw, k)) return true;
    }
    return false;
}

fn trimTrailingSqlSemis(sql: []const u8) []const u8 {
    var end = sql.len;
    while (end > 0 and (sql[end - 1] == ' ' or sql[end - 1] == '\t' or sql[end - 1] == '\n' or sql[end - 1] == '\r' or sql[end - 1] == ';')) end -= 1;
    return sql[0..end];
}

fn emitFinding(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(Finding),
    content: []const u8,
    file_path: []const u8,
    tok: Token,
    rule: []const u8,
    message: []const u8,
    sql: []const u8,
) !void {
    if (isIgnoredRange(content, tok.line, tok.end_line)) return;
    const preview = try makePreview(allocator, sql, 140);
    defer allocator.free(preview);
    var f = try Finding.create(allocator, rule, file_path, tok.line, message, preview);
    errdefer f.deinit(allocator);
    try list.append(allocator, f);
}

const PrepareCandidate = struct {
    sql: []u8,
    file: []u8,
    line: usize,

    fn deinit(self: *PrepareCandidate, allocator: std.mem.Allocator) void {
        allocator.free(self.sql);
        allocator.free(self.file);
        self.* = undefined;
    }
};

fn checkSqlLiteral(
    allocator: std.mem.Allocator,
    content: []const u8,
    file_path: []const u8,
    tok: Token,
    sql: []const u8,
    param_count: ?usize,
    report: *Report,
    prepare_list: ?*std.ArrayList(PrepareCandidate),
) !void {
    var stats = try analyzeSql(allocator, sql);
    defer stats.deinit(allocator);

    // Collect static SQL for optional online PREPARE check
    if (prepare_list) |pl| {
        if (stats.qmarks == 0 and stats.dollar_occurrences == 0 and !stats.has_fmt and hasPreparableKeyword(sql)) {
            const trimmed = trimTrailingSqlSemis(sql);
            if (trimmed.len > 0) {
                const s_copy = try allocator.dupe(u8, trimmed);
                errdefer allocator.free(s_copy);
                const f_copy = try allocator.dupe(u8, file_path);
                errdefer allocator.free(f_copy);
                try pl.append(allocator, .{ .sql = s_copy, .file = f_copy, .line = tok.line });
            }
        }
    }

    if (isIgnoredRange(content, tok.line, tok.end_line)) return;

    // Mixed placeholder styles -> advisory
    if (stats.qmarks > 0 and stats.dollar_occurrences > 0) {
        const msg = try allocator.print(
            "SQL mixes placeholder styles: {d} '?' and {d} '$N' placeholder(s); use one style consistently",
            .{ stats.qmarks, stats.dollar_occurrences },
        );
        defer allocator.free(msg);
        try emitFinding(allocator, &report.advisory, content, file_path, tok, "sql-placeholder-mixed", msg, sql);
        return;
    }

    if (stats.qmarks > 0) {
        if (param_count) |pc| {
            if (pc != stats.qmarks) {
                const msg = try allocator.print(
                    "placeholder count mismatch: {d} '?' placeholder(s) but {d} bound argument(s)",
                    .{ stats.qmarks, pc },
                );
                defer allocator.free(msg);
                const target = if (stats.has_fmt) &report.advisory else &report.errors;
                try emitFinding(allocator, target, content, file_path, tok, "sql-placeholder-count", msg, sql);
            }
        } else {
            const msg = try allocator.print(
                "cannot verify {d} '?' placeholder(s): bound arguments are not a literal tuple",
                .{stats.qmarks},
            );
            defer allocator.free(msg);
            try emitFinding(allocator, &report.advisory, content, file_path, tok, "sql-placeholder-count", msg, sql);
        }
        return;
    }

    // `$N` style (or no placeholders at all)
    if (param_count) |pc| {
        const max_n = stats.max_dollar;
        var missing_list = std.ArrayList(u8).empty;
        defer missing_list.deinit(allocator);
        var missing_total: usize = 0;
        if (max_n <= 1_000_000) {
            var n: usize = 1;
            while (n <= max_n) : (n += 1) {
                if (!stats.hasNumber(n)) {
                    if (missing_total < 12) {
                        if (missing_total > 0) try missing_list.appendSlice(allocator, ",");
                        try appendFmt(&missing_list, allocator, "${d}", .{n});
                    }
                    missing_total += 1;
                }
            }
        }

        const mismatch = max_n > pc or max_n < pc or missing_total > 0;
        if (mismatch) {
            var buf = std.ArrayList(u8).empty;
            defer buf.deinit(allocator);
            try appendFmt(&buf, allocator, "placeholder mismatch: max=${d}, arg_count={d}, dollar_placeholders={d}", .{ max_n, pc, stats.dollar_occurrences });
            if (missing_total > 0) {
                try appendFmt(&buf, allocator, "; missing {s}", .{missing_list.items});
                if (missing_total > 12) try appendFmt(&buf, allocator, " (+{d} more)", .{missing_total - 12});
            }
            if (pc < max_n) {
                try appendFmt(&buf, allocator, "; {d} placeholder(s) above bound arg count lack bound values", .{max_n - pc});
            }
            if (pc > max_n) {
                try appendFmt(&buf, allocator, "; {d} extra bound argument(s) beyond highest placeholder", .{pc - max_n});
            }
            const target = if (stats.has_fmt and (stats.qmarks + stats.dollar_occurrences) > 0) &report.advisory else &report.errors;
            try emitFinding(allocator, target, content, file_path, tok, "sql-placeholder-count", buf.items, sql);
        }
    } else if (stats.dollar_occurrences > 0) {
        const msg = try allocator.print(
            "cannot verify ${d} (max ${d}) placeholders: bound arguments are not a literal tuple",
            .{ stats.max_dollar, stats.max_dollar },
        );
        defer allocator.free(msg);
        try emitFinding(allocator, &report.advisory, content, file_path, tok, "sql-placeholder-count", msg, sql);
    }
}

fn scanSource(
    allocator: std.mem.Allocator,
    content: []const u8,
    file_path: []const u8,
    report: *Report,
    prepare_list: ?*std.ArrayList(PrepareCandidate),
) !void {
    var tokens = try lexSource(allocator, content);
    defer tokens.deinit(allocator);
    const toks = tokens.items;

    var i: usize = 0;
    while (i + 2 < toks.len) : (i += 1) {
        if (!isPunct(toks[i], '.')) continue;
        if (toks[i + 1].kind != .ident or !isSqlCallName(toks[i + 1].text)) continue;
        if (!isPunct(toks[i + 2], '(')) continue;

        const call = parseCallArgs(toks, i + 2) orelse continue;
        var sql_arg_idx: ?usize = null;
        if (call.count >= 1) {
            if (singleStringArg(toks, call.args[0]) != null) sql_arg_idx = 0;
        }
        if (sql_arg_idx == null and call.count >= 2) {
            if (singleStringArg(toks, call.args[1]) != null) sql_arg_idx = 1;
        }
        const sa = sql_arg_idx orelse continue; // dynamic SQL expression -> not counted
        const sql_tok = toks[call.args[sa].start];
        const sql = try decodeStringToken(allocator, sql_tok);
        defer allocator.free(sql);

        report.checked += 1;

        const params_index = sa + 1;
        const param_count: ?usize = if (params_index < call.count)
            tupleElementCount(toks[call.args[params_index].start..call.args[params_index].end])
        else
            0; // no params argument supplied -> 0 bound arguments

        try checkSqlLiteral(allocator, content, file_path, sql_tok, sql, param_count, report, prepare_list);
    }
}

fn runOnlinePrepare(
    io: std.Io,
    allocator: std.mem.Allocator,
    db_url: []const u8,
    candidates: []const PrepareCandidate,
    report: *Report,
) !void {
    for (candidates, 0..) |cand, idx| {
        const stmt = try allocator.print(
            "BEGIN; PREPARE __zmodu_chk_{d} AS {s}; ROLLBACK;",
            .{ idx, cand.sql },
        );
        defer allocator.free(stmt);

        const res = std.process.run(allocator, io, .{
            .argv = &.{ "psql", db_url, "-X", "-w", "-v", "ON_ERROR_STOP=1", "-c", stmt },
        }) catch |err| {
            if (err == error.OutOfMemory) return err;
            const msg = try allocator.print("could not run `psql` subprocess: {s}", .{@errorName(err)});
            defer allocator.free(msg);
            var f = try Finding.create(allocator, "sql-prepare-failed", cand.file, cand.line, msg, cand.sql);
            errdefer f.deinit(allocator);
            try report.errors.append(allocator, f);
            // If psql is not installed, do not repeat identical spawn errors per statement
            if (err == error.FileNotFound) return;
            continue;
        };
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);

        const ok = switch (res.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (!ok) {
            const stderr_trimmed = std.mem.trim(u8, res.stderr, " \t\r\n");
            const src_err = if (stderr_trimmed.len > 0) stderr_trimmed else std.mem.trim(u8, res.stdout, " \t\r\n");
            const cap = @min(src_err.len, 200);
            const msg = try allocator.print("psql PREPARE failed: {s}", .{src_err[0..cap]});
            defer allocator.free(msg);
            var f = try Finding.create(allocator, "sql-prepare-failed", cand.file, cand.line, msg, cand.sql);
            errdefer f.deinit(allocator);
            try report.errors.append(allocator, f);
        }
    }
}

pub fn scanProject(io: std.Io, allocator: std.mem.Allocator, dir: []const u8, opts: Options) !Report {
    var report = Report.init();
    errdefer report.deinit(allocator);

    const src_path = try std.fs.path.join(allocator, &.{ dir, "src" });
    defer allocator.free(src_path);

    var src_dir = Dir.cwd().openDir(io, src_path, .{ .iterate = true }) catch |err| {
        if (err == error.FileNotFound) return report;
        return err;
    };
    defer src_dir.close(io);

    var prepare_list: std.ArrayList(PrepareCandidate) = .empty;
    defer {
        for (prepare_list.items) |*c| c.deinit(allocator);
        prepare_list.deinit(allocator);
    }
    const want_prepare = opts.prepare and opts.db_url != null;

    var walker = try src_dir.walk(allocator);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".zig")) continue;

        const content = src_dir.readFileAlloc(io, entry.path, allocator, Io.Limit.limited(16 * 1024 * 1024)) catch |err| {
            if (err == error.OutOfMemory) return err;
            continue;
        };
        defer allocator.free(content);

        const rel_file = try std.fs.path.join(allocator, &.{ "src", entry.path });
        defer allocator.free(rel_file);

        try scanSource(allocator, content, rel_file, &report, if (want_prepare) &prepare_list else null);
    }

    if (want_prepare) {
        try runOnlinePrepare(io, allocator, opts.db_url.?, prepare_list.items, &report);
    }
    return report;
}

// ==== JSON output ====

fn appendJsonString(list: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try list.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try list.appendSlice(allocator, "\\\""),
            '\\' => try list.appendSlice(allocator, "\\\\"),
            '\n' => try list.appendSlice(allocator, "\\n"),
            '\r' => try list.appendSlice(allocator, "\\r"),
            '\t' => try list.appendSlice(allocator, "\\t"),
            0x08 => try list.appendSlice(allocator, "\\b"),
            0x0C => try list.appendSlice(allocator, "\\f"),
            else => {
                if (c < 0x20) {
                    try appendFmt(list, allocator, "\\u00{x:0>2}", .{c});
                } else {
                    try list.append(allocator, c);
                }
            },
        }
    }
    try list.append(allocator, '"');
}

fn writeFindingsArray(list: *std.ArrayList(u8), allocator: std.mem.Allocator, items: []const Finding) !void {
    try list.append(allocator, '[');
    for (items, 0..) |f, idx| {
        if (idx != 0) try list.append(allocator, ',');
        try list.appendSlice(allocator, "{\"rule\":");
        try appendJsonString(list, allocator, f.rule);
        try list.appendSlice(allocator, ",\"file\":");
        try appendJsonString(list, allocator, f.file);
        try appendFmt(list, allocator, ",\"line\":{d}", .{f.line});
        try list.appendSlice(allocator, ",\"message\":");
        try appendJsonString(list, allocator, f.message);
        try list.appendSlice(allocator, ",\"sql_preview\":");
        try appendJsonString(list, allocator, f.sql_preview);
        try list.append(allocator, '}');
    }
    try list.append(allocator, ']');
}

pub fn buildJson(allocator: std.mem.Allocator, report: *const Report) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    try appendFmt(&out, allocator, "{{\"checked\":{d},\"errors\":", .{report.checked});
    try writeFindingsArray(&out, allocator, report.errors.items);
    try out.appendSlice(allocator, ",\"advisory\":");
    try writeFindingsArray(&out, allocator, report.advisory.items);
    try out.append(allocator, '}');
    return try out.toOwnedSlice(allocator);
}

// ==== CLI entry ====

fn writeOutput(io: std.Io, text: []const u8) void {
    const file = if (builtin.is_test) Io.File.stderr() else Io.File.stdout();
    file.writeStreamingAll(io, text) catch return;
}

pub fn run(io: std.Io, allocator: std.mem.Allocator, raw_args: []const []const u8) u8 {
    var args = raw_args;
    if (args.len > 0 and std.mem.eql(u8, args[0], "check-sql")) args = args[1..];

    var dir: []const u8 = ".";
    var dir_set = false;
    var json = false;
    var db_url: ?[]const u8 = null;
    var prepare = false;
    var help = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            help = true;
        } else if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--prepare")) {
            prepare = true;
        } else if (std.mem.eql(u8, a, "--db")) {
            if (i + 1 >= args.len) {
                std.debug.print("check-sql: --db requires a value\n{s}", .{usage});
                return 2;
            }
            i += 1;
            db_url = args[i];
        } else if (std.mem.startsWith(u8, a, "--db=")) {
            db_url = a["--db=".len..];
        } else if (std.mem.startsWith(u8, a, "-") and a.len > 1) {
            std.debug.print("check-sql: unknown option '{s}'\n{s}", .{ a, usage });
            return 2;
        } else {
            if (dir_set) {
                std.debug.print("check-sql: unexpected extra argument '{s}'\n{s}", .{ a, usage });
                return 2;
            }
            dir = a;
            dir_set = true;
        }
    }

    if (help) {
        writeOutput(io, usage);
        return 0;
    }

    var dir_handle = Dir.cwd().openDir(io, dir, .{}) catch |err| {
        std.debug.print("check-sql: cannot open directory '{s}': {s}\n", .{ dir, @errorName(err) });
        return 2;
    };
    dir_handle.close(io);

    var report = scanProject(io, allocator, dir, .{ .db_url = db_url, .prepare = prepare }) catch |err| {
        std.debug.print("check-sql: scan failed: {s}\n", .{@errorName(err)});
        return 2;
    };
    defer report.deinit(allocator);

    if (json) {
        const payload = buildJson(allocator, &report) catch return 2;
        defer allocator.free(payload);
        writeOutput(io, payload);
        writeOutput(io, "\n");
    } else {
        var out = std.ArrayList(u8).empty;
        defer out.deinit(allocator);
        for (report.errors.items) |f| {
            appendFmt(&out, allocator, "error[{s}] {s}:{d}: {s}\n  SQL: {s}\n", .{ f.rule, f.file, f.line, f.message, f.sql_preview }) catch {
                writeOutput(io, "out of memory formatting output\n");
                return 2;
            };
        }
        for (report.advisory.items) |f| {
            appendFmt(&out, allocator, "advisory[{s}] {s}:{d}: {s}\n  SQL: {s}\n", .{ f.rule, f.file, f.line, f.message, f.sql_preview }) catch |err| {
                std.debug.print("check-sql: out of memory formatting output ({s})\n", .{@errorName(err)});
                return 2;
            };
        }
        appendFmt(&out, allocator, "check-sql: checked {d} SQL literal call(s), {d} error(s), {d} advisory\n", .{ report.checked, report.errors.items.len, report.advisory.items.len }) catch |err| {
            std.debug.print("check-sql: out of memory formatting output ({s})\n", .{@errorName(err)});
            return 2;
        };
        writeOutput(io, out.items);
    }

    return if (report.errors.items.len > 0) 1 else 0;
}

// ==== Tests ====

fn testSource(allocator: std.mem.Allocator, src: []const u8) !Report {
    var report = Report.init();
    errdefer report.deinit(allocator);
    try scanSource(allocator, src, "test.zig", &report, null);
    return report;
}

test "check-sql rejects $3 with two bound args (#52)" {
    const allocator = std.testing.allocator;
    var report = try testSource(allocator, "const row = db.queryRow(\"SELECT id FROM t WHERE id = $3\", &.{a, b});");
    defer report.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), report.checked);
    try std.testing.expectEqual(@as(usize, 1), report.errors.items.len);
    try std.testing.expectEqual(@as(usize, 0), report.advisory.items.len);
    const f = report.errors.items[0];
    try std.testing.expectEqualStrings("sql-placeholder-count", f.rule);
    try std.testing.expect(std.mem.indexOf(u8, f.message, "max=$3") != null);
    try std.testing.expect(std.mem.indexOf(u8, f.message, "arg_count=2") != null);
    try std.testing.expectEqual(@as(usize, 1), f.line);
}

test "check-sql question mark placeholders equal and mismatch" {
    const allocator = std.testing.allocator;
    var ok = try testSource(allocator, "const a = db.queryRow(\"SELECT * FROM t WHERE a = ? AND b = ?\", &.{x, y});");
    defer ok.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), ok.checked);
    try std.testing.expectEqual(@as(usize, 0), ok.errors.items.len);

    var bad = try testSource(allocator, "const a = db.queryRow(\"SELECT * FROM t WHERE a = ? AND b = ?\", &.{x});");
    defer bad.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), bad.errors.items.len);
    try std.testing.expect(std.mem.indexOf(u8, bad.errors.items[0].message, "2 '?' placeholder(s) but 1 bound") != null);

    var nested = try testSource(allocator, "const a = db.queryRow(\"SELECT ?\", &.{ .{ .a = 1, .b = \",\" } });");
    defer nested.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), nested.errors.items.len);

    var no_ph = try testSource(allocator, "const a = db.exec(\"SELECT 1\", &.{1, 2});");
    defer no_ph.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), no_ph.errors.items.len);
}

test "check-sql dollar numbering gaps and extra bound args" {
    const allocator = std.testing.allocator;
    var gap = try testSource(allocator, "const a = db.queryRow(\"WHERE tenant_id = $3 AND id = $1\", &.{id, tid});");
    defer gap.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), gap.errors.items.len);
    try std.testing.expect(std.mem.indexOf(u8, gap.errors.items[0].message, "$2") != null);

    var extra = try testSource(allocator, "const a = db.exec(\"UPDATE t SET a = $1\", &.{1, 2});");
    defer extra.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), extra.errors.items.len);
    try std.testing.expect(std.mem.indexOf(u8, extra.errors.items[0].message, "extra bound argument") != null);
}

test "check-sql ignores SQL strings identifiers and comments when counting" {
    const allocator = std.testing.allocator;
    const one_q = "const a = db.queryRow(\"SELECT '$1 ?', \\\"$2 ?\\\" FROM t -- $99 ?\\n /* $8 ? */ WHERE x = ?\", &.{1, 2});";
    var r1 = try testSource(allocator, one_q);
    defer r1.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), r1.checked);
    try std.testing.expectEqual(@as(usize, 1), r1.errors.items.len);

    const clean_sql = "const a = db.queryRow(\"SELECT 'it''s $1 ?', \\\"$2\\\" FROM t -- $5 ?\\n /* $8 ? */ WHERE id = $1\", &.{id});";
    var r2 = try testSource(allocator, clean_sql);
    defer r2.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), r2.checked);
    try std.testing.expectEqual(@as(usize, 0), r2.errors.items.len);
    try std.testing.expectEqual(@as(usize, 0), r2.advisory.items.len);
}

test "check-sql multiline strings join lines and skip SQL comments" {
    const allocator = std.testing.allocator;
    const parts = [_][]const u8{
        "const r = try db.queryRows(\n",
        "    \\\\SELECT * FROM users -- $99 in comment\n",
        "    \\\\WHERE id = $1 AND tag = '$8 ?'\n",
        "    , &.{ .{ .id = user_id, .ok = true } });\n",
        "const r2 = db.exec(\n",
        "    \\\\UPDATE t SET a = $1\n",
        "    \\\\SET b = $2\n",
        "    , &.{only_one});\n",
    };
    const src = try std.mem.concat(allocator, u8, &parts);
    defer allocator.free(src);

    var report = try testSource(allocator, src);
    defer report.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), report.checked);
    // r has $1 with 1 arg -> ok; r2 has $2 on a continued line with 1 arg -> error
    try std.testing.expectEqual(@as(usize, 1), report.errors.items.len);
    try std.testing.expectEqual(@as(usize, 0), report.advisory.items.len);
}

test "check-sql unknown args variable downgrades to advisory and dynamic SQL" {
    const allocator = std.testing.allocator;
    const src = "const a = db.queryRow(\"SELECT * FROM t WHERE id = ? AND x = ?\", args); const b = db.exec(sql, &.{1}); const c = db.exec(\"SELECT * FROM t WHERE id = $1 AND {s} = $2\", &.{1, 2, 3});";
    var report = try testSource(allocator, src);
    defer report.deinit(allocator);
    // a: counted (advisory, non-literal args); b: SQL variable skipped; c: counted
    try std.testing.expectEqual(@as(usize, 2), report.checked);
    try std.testing.expectEqual(@as(usize, 0), report.errors.items.len);
    try std.testing.expectEqual(@as(usize, 2), report.advisory.items.len);
}

test "check-sql line-level ignore comments suppress findings" {
    const allocator = std.testing.allocator;
    const ignore_src = "const a = db.queryRow(\"SELECT $9\", &.{1}); // audit: ignore\n" ++
        "const b = db.queryRow(\"SELECT $8\", &.{1}); // check-sql: ignore\n" ++
        "const e = db.exec(\"DELETE FROM t WHERE id = $5\", &.{});";
    var report = try testSource(allocator, ignore_src);
    defer report.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), report.checked);
    try std.testing.expectEqual(@as(usize, 1), report.errors.items.len);
    try std.testing.expectEqual(@as(usize, 3), report.errors.items[0].line);

    const ml = "const m = db.queryRow(\n" ++
        "    \\\\SELECT * FROM t WHERE id = $7 -- audit: ignore\n" ++
        "    , &.{1});";
    var ml_report = try testSource(allocator, ml);
    defer ml_report.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), ml_report.checked);
    try std.testing.expectEqual(@as(usize, 0), ml_report.errors.items.len);
}

test "check-sql buildJson escapes strings and parses back" {
    const allocator = std.testing.allocator;
    var report = Report.init();
    defer report.deinit(allocator);
    report.checked = 7;

    const f1 = try Finding.create(allocator, "sql-placeholder-count", "src/a\"b.zig", 12, "bad \"x\" \\ path\nline2\tend", "SELECT 1 \"a\"");
    try report.errors.append(allocator, f1);
    const f2 = try Finding.create(allocator, "sql-placeholder-count", "src/b.zig", 3, "unknown args \x01", "?");
    try report.advisory.append(allocator, f2);

    const js = try buildJson(allocator, &report);
    defer allocator.free(js);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, js, .{});
    defer parsed.deinit();

    const root_obj = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 7), root_obj.get("checked").?.integer);
    try std.testing.expectEqual(@as(usize, 1), root_obj.get("errors").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), root_obj.get("advisory").?.array.items.len);
    const e0 = root_obj.get("errors").?.array.items[0].object;
    try std.testing.expectEqualStrings("src/a\"b.zig", e0.get("file").?.string);
    try std.testing.expectEqual(@as(i64, 12), e0.get("line").?.integer);
    try std.testing.expectEqualStrings("bad \"x\" \\ path\nline2\tend", e0.get("message").?.string);
    try std.testing.expectEqualStrings("SELECT 1 \"a\"", e0.get("sql_preview").?.string);
}

test "check-sql method prefixes and SQL argument positions" {
    const allocator = std.testing.allocator;
    const src = "const a = db.queryRow(UserRow, \"SELECT * FROM users WHERE id = $1\", &.{uid});\n" ++
        "const b = db.queryRowPartialOptional(\"SELECT $2\", &.{});\n" ++
        "const c = db.queryRowsPartial(\"SELECT 1\", &.{});\n" ++
        "const d = db.execTx(\"DELETE FROM t WHERE id = $1\", &.{});\n" ++
        "const e = db.execute(\"UPDATE t SET a = 1\", &.{});\n" ++
        "const f = db.query(\"SELECT $99\", &.{});\n" ++
        "// const g = db.exec(\"SELECT $99\", &.{});\n" ++
        "pub fn queryRow(a: usize) usize { return a; }\n";
    var report = try testSource(allocator, src);
    defer report.deinit(allocator);
    // checked: a (ok, 1 arg for $1), b ($2 missing $1, 0 args -> err), c (0 err), d ($1 with 0 args -> err), e (ok)
    try std.testing.expectEqual(@as(usize, 5), report.checked);
    try std.testing.expectEqual(@as(usize, 2), report.errors.items.len);
    try std.testing.expectEqual(@as(usize, 2), report.errors.items[0].line);
    try std.testing.expectEqual(@as(usize, 4), report.errors.items[1].line);
}

test "check-sql scanProject and run CLI exit codes on a fixture project" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src/modules/shop");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/orders.zig", .data = "const q = db.queryRow(\"SELECT * FROM orders WHERE id = $1\", &.{id});\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/bad.zig", .data = "const q = db.exec(\"UPDATE t SET a = $3\", &.{1});\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/notes.txt", .data = "db.exec(\"SELECT $1\")" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const dir_path = path_buf[0..n];

    var report = try scanProject(io, allocator, dir_path, .{});
    defer report.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), report.checked);
    try std.testing.expectEqual(@as(usize, 1), report.errors.items.len);
    try std.testing.expectEqualStrings("src/bad.zig", report.errors.items[0].file);

    // `run` returns 1 when SQL errors exist (text and JSON modes)
    try std.testing.expectEqual(@as(u8, 1), run(io, allocator, &.{dir_path}));
    try std.testing.expectEqual(@as(u8, 1), run(io, allocator, &.{ "check-sql", dir_path, "--json" }));
    try std.testing.expectEqual(@as(u8, 0), run(io, allocator, &.{"-h"}));
    try std.testing.expectEqual(@as(u8, 2), run(io, allocator, &.{"/nonexistent-check-sql-dir-52"}));
    try std.testing.expectEqual(@as(u8, 2), run(io, allocator, &.{ dir_path, "--bogus-flag" }));

    // Remove bad file and verify clean exit 0
    try tmp.dir.deleteFile(io, "src/bad.zig");
    try std.testing.expectEqual(@as(u8, 0), run(io, allocator, &.{ dir_path, "--json" }));
}

fn oomCheckSql(allocator: std.mem.Allocator) !void {
    var report = Report.init();
    defer report.deinit(allocator);
    const src = "const a = db.queryRow(\"SELECT $1, $3 FROM t WHERE b = $2 AND c = $9\", &.{x}); // none\n" ++
        "const b = db.queryRow(\"SELECT '?' , ?\", &.{1});";
    try scanSource(allocator, src, "src/oom.zig", &report, null);
    const js = try buildJson(allocator, &report);
    defer allocator.free(js);
}

test "check-sql OOM safety via checkAllAllocationFailures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, oomCheckSql, .{});
}
