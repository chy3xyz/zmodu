//! `zmodu ai audit` — FDE static scan of Zig sources for agent / connector
//! foot-guns. Source text only; this CLI cannot import the zmodu framework.
//!
//! Blocking findings exit 1. Warnings print and do not fail. Default dir is `.`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Dir = Io.Dir;

const max_file_bytes: usize = 4 * 1024 * 1024;

pub const usage =
    \\Usage: zmodu ai audit [--json] [dir]
    \\
    \\Static FDE scan of *.zig files for unbounded agents and unsafe connectors.
    \\Blocking findings exit 1. Warnings are printed and do not fail.
    \\
    \\  --json       machine-readable report
    \\  -h, --help   show this help
    \\
;

pub const Finding = struct {
    severity: []const u8,
    rule: []const u8,
    path: []const u8,
    line: usize,
    message: []const u8,
};

pub const Report = struct {
    findings: []Finding,

    pub fn deinit(self: *Report, allocator: std.mem.Allocator) void {
        for (self.findings) |f| {
            allocator.free(f.path);
            allocator.free(f.message);
        }
        if (self.findings.len > 0) allocator.free(self.findings);
        self.* = undefined;
    }

    pub fn blockingCount(self: Report) usize {
        var n: usize = 0;
        for (self.findings) |f| {
            if (std.mem.eql(u8, f.severity, "blocking")) n += 1;
        }
        return n;
    }

    pub fn warningCount(self: Report) usize {
        var n: usize = 0;
        for (self.findings) |f| {
            if (std.mem.eql(u8, f.severity, "warning")) n += 1;
        }
        return n;
    }

    pub fn hasRule(self: Report, rule: []const u8) bool {
        for (self.findings) |f| {
            if (std.mem.eql(u8, f.rule, rule)) return true;
        }
        return false;
    }
};

/// args are everything after `zmodu ai audit`.
/// Default dir is ".". Flags: --json, [dir]
/// Returns exit code: 0 clean or warnings only, 1 blocking findings, 2 usage error.
/// Does not call std.process.exit.
pub fn run(io: Io, allocator: std.mem.Allocator, args: []const []const u8) u8 {
    var dir: []const u8 = ".";
    var json = false;
    var dir_set = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            writeOut(io, usage) catch return 2;
            return 0;
        }
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
            continue;
        }
        if (arg.len > 0 and arg[0] == '-') {
            std.debug.print("ai audit: unknown flag '{s}'\n{s}", .{ arg, usage });
            return 2;
        }
        if (dir_set) {
            std.debug.print("ai audit: unexpected argument '{s}'\n{s}", .{ arg, usage });
            return 2;
        }
        dir = arg;
        dir_set = true;
    }

    var report = scanDir(io, allocator, dir) catch |err| {
        std.debug.print("ai audit: cannot scan '{s}': {s}\n", .{ dir, @errorName(err) });
        return 2;
    };
    defer report.deinit(allocator);

    if (json) {
        renderJson(io, report) catch return 2;
    } else {
        renderText(io, report) catch return 2;
    }
    return if (report.blockingCount() > 0) 1 else 0;
}

/// Walk `root` and collect findings. Caller owns the report.
pub fn scanDir(io: Io, allocator: std.mem.Allocator, root: []const u8) !Report {
    var findings: std.ArrayList(Finding) = .empty;
    errdefer freeFindings(allocator, &findings);

    var visited = std.StringHashMap(void).init(allocator);
    defer {
        var it = visited.keyIterator();
        while (it.next()) |key| allocator.free(key.*);
        visited.deinit();
    }

    var dir = Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| return err;
    defer dir.close(io);
    try rememberVisited(io, allocator, dir, &visited);
    try scanOpenedDir(io, allocator, dir, &findings, &visited);

    return .{ .findings = try findings.toOwnedSlice(allocator) };
}

fn rememberVisited(
    io: Io,
    allocator: std.mem.Allocator,
    dir: Dir,
    visited: *std.StringHashMap(void),
) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = dir.realPath(io, &buf) catch return;
    const key = try allocator.dupe(u8, buf[0..n]);
    const gop = visited.getOrPut(key) catch |err| {
        allocator.free(key);
        return err;
    };
    if (gop.found_existing) allocator.free(key);
}

fn alreadyVisited(io: Io, dir: Dir, visited: *std.StringHashMap(void)) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = dir.realPath(io, &buf) catch return false;
    return visited.contains(buf[0..n]);
}

fn scanOpenedDir(
    io: Io,
    allocator: std.mem.Allocator,
    dir: Dir,
    findings: *std.ArrayList(Finding),
    visited: *std.StringHashMap(void),
) !void {
    var walker = try Dir.walkSelectively(dir, allocator);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => {
                if (!isSkippedDir(entry.basename)) try walker.enter(io, entry);
            },
            .file => try scanZigEntry(io, allocator, entry, findings),
            .sym_link => {
                if (std.mem.endsWith(u8, entry.basename, ".zig")) {
                    try scanZigEntry(io, allocator, entry, findings);
                    continue;
                }
                if (isSkippedDir(entry.basename)) continue;
                var linked = entry.dir.openDir(io, entry.basename, .{ .iterate = true }) catch continue;
                defer linked.close(io);
                if (alreadyVisited(io, linked, visited)) continue;
                try rememberVisited(io, allocator, linked, visited);
                try scanOpenedDir(io, allocator, linked, findings, visited);
            },
            else => {},
        }
    }
}

fn scanZigEntry(
    io: Io,
    allocator: std.mem.Allocator,
    entry: Dir.Walker.Entry,
    findings: *std.ArrayList(Finding),
) !void {
    if (!std.mem.endsWith(u8, entry.basename, ".zig")) return;
    const content = entry.dir.readFileAlloc(
        io,
        entry.basename,
        allocator,
        .limited(max_file_bytes),
    ) catch |err| {
        if (err == error.OutOfMemory) return err;
        std.debug.print("ai audit: cannot read {s}: {s}\n", .{
            entry.path,
            @errorName(err),
        });
        try addFinding(
            allocator,
            findings,
            "blocking",
            "ai-unreadable-source",
            entry.path,
            1,
            "zig source could not be scanned",
        );
        return;
    };
    defer allocator.free(content);
    try scanSource(allocator, entry.path, content, findings);
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

fn precededByCloseParen(text: []const u8, pos: usize) bool {
    var k = pos;
    while (k > 0 and isSpace(text[k - 1])) k -= 1;
    return k > 0 and text[k - 1] == ')';
}

fn precededByReturnType(text: []const u8, pos: usize) bool {
    if (precededByCloseParen(text, pos)) return true;
    var k = pos;
    while (k > 0 and isSpace(text[k - 1])) k -= 1;
    return k > 0 and (text[k - 1] == '!' or text[k - 1] == '?');
}

fn findTypeCtor(text: []const u8, name: []const u8) ?usize {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, name)) |pos| {
        const before_ok = pos == 0 or !isIdentChar(text[pos - 1]);
        var j = pos + name.len;
        while (j < text.len and isSpace(text[j])) j += 1;
        if (before_ok and !precededByReturnType(text, pos) and j < text.len and text[j] == '{') return pos;
        from = pos + 1;
    }
    return null;
}

const max_agent_aliases: usize = 32;

const AgentAlias = struct {
    name: []const u8,
    spec: bool,
};

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn skipSpace(text: []const u8, start: usize) usize {
    var j = start;
    while (j < text.len and isSpace(text[j])) j += 1;
    return j;
}

fn parseIdent(text: []const u8, start: usize) ?usize {
    if (start >= text.len or !isIdentStart(text[start])) return null;
    var j = start + 1;
    while (j < text.len and isIdentChar(text[j]) and text[j] != '-') j += 1;
    return j;
}

fn skipQuoted(text: []const u8, start: usize) ?usize {
    if (start >= text.len) return null;
    const q = text[start];
    if (q != '"' and q != '\'') return null;
    var j = start + 1;
    while (j < text.len) {
        if (text[j] == '\\' and j + 1 < text.len) {
            j += 2;
            continue;
        }
        if (text[j] == q) return j + 1;
        j += 1;
    }
    return null;
}

fn parseTypePath(text: []const u8, start: usize) ?usize {
    var j = start;
    if (j < text.len and text[j] == '?') j = skipSpace(text, j + 1);
    if (std.mem.startsWith(u8, text[j..], "@import")) {
        j = skipSpace(text, j + "@import".len);
        if (j >= text.len or text[j] != '(') return null;
        j = skipSpace(text, j + 1);
        // `stripZigNoise` blanks the import string, so the scanner sees
        // `@import(       )` rather than `@import("zmodu")`.
        if (j < text.len and (text[j] == '"' or text[j] == '\'')) {
            j = skipQuoted(text, j) orelse return null;
        } else {
            while (j < text.len and text[j] != ')') j += 1;
        }
        j = skipSpace(text, j);
        if (j >= text.len or text[j] != ')') return null;
        j += 1;
    } else {
        j = parseIdent(text, j) orelse return null;
    }
    while (j < text.len and text[j] == '.') {
        const next = parseIdent(text, j + 1) orelse break;
        j = next;
    }
    return j;
}

fn typePathIsAgent(path: []const u8, aliases: []const AgentAlias, spec_only: bool) bool {
    for (aliases) |alias| {
        if (std.mem.eql(u8, path, alias.name)) return if (spec_only) alias.spec else true;
    }
    if (std.mem.eql(u8, path, "AgentSpec") or std.mem.endsWith(u8, path, ".AgentSpec")) return true;
    if (std.mem.eql(u8, path, "Agent.Spec") or std.mem.endsWith(u8, path, ".Agent.Spec")) return true;
    if (std.mem.eql(u8, path, "agent.Spec") or std.mem.endsWith(u8, path, ".agent.Spec")) return true;
    if (spec_only) return false;
    return std.mem.eql(u8, path, "Agent") or std.mem.endsWith(u8, path, ".Agent");
}

fn collectAgentAliases(text: []const u8, out: *[max_agent_aliases]AgentAlias) []AgentAlias {
    var n: usize = 0;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, "const")) |pos| {
        const before_ok = pos == 0 or !isIdentChar(text[pos - 1]);
        const after = pos + 5;
        const end_ok = after >= text.len or !isIdentChar(text[after]);
        from = pos + 1;
        if (!before_ok or !end_ok) continue;

        var j = skipSpace(text, after);
        const name_end = parseIdent(text, j) orelse continue;
        const name = text[j..name_end];
        j = skipSpace(text, name_end);
        if (j >= text.len or text[j] != '=') continue;
        j = skipSpace(text, j + 1);
        const type_end = parseTypePath(text, j) orelse continue;
        const path = text[j..type_end];
        j = skipSpace(text, type_end);
        if (j < text.len and text[j] == '{') continue;
        if (!typePathIsAgent(path, out[0..n], false)) continue;
        if (n >= out.len) break;
        out[n] = .{
            .name = name,
            .spec = typePathIsAgent(path, out[0..n], true),
        };
        n += 1;
    }
    return out[0..n];
}

fn findTypedAgentInit(text: []const u8, aliases: []const AgentAlias, spec_only: bool) ?usize {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, ":")) |pos| {
        from = pos + 1;
        var j = skipSpace(text, pos + 1);
        if (j < text.len and text[j] == '?') j = skipSpace(text, j + 1);
        const type_end = parseTypePath(text, j) orelse continue;
        const path = text[j..type_end];
        if (!typePathIsAgent(path, aliases, spec_only)) continue;
        j = skipSpace(text, type_end);
        if (j >= text.len or text[j] != '=') continue;
        j = skipSpace(text, j + 1);
        const rhs = skipAsCast(text[j..]);
        if (rhs.len >= 2 and rhs[0] == '.' and rhs[1] == '{') return pos;
        if (rhs.len >= 9 and std.mem.eql(u8, rhs[0..9], "undefined")) {
            const tail_off = @intFromPtr(rhs.ptr) - @intFromPtr(text.ptr) + 9;
            if (tail_off >= text.len or !isIdentChar(text[tail_off])) return pos;
        }
    }
    return null;
}

fn firstUnguardedNamedCtor(code: []const u8, name: []const u8) ?usize {
    var from: usize = 0;
    while (findNextTypeCtor(code, name, from)) |pos| {
        const open = ctorOpenBrace(code, pos, name.len) orelse {
            from = pos + 1;
            continue;
        };
        if (ctorBodyUnguarded(code, open)) return pos;
        from = open + 1;
    }
    return null;
}

fn firstUnguardedAsCast(code: []const u8, aliases: []const AgentAlias) ?usize {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, code, from, "@as")) |pos| {
        from = pos + 1;
        const before_ok = pos == 0 or !isIdentChar(code[pos - 1]);
        if (!before_ok) continue;
        var j = skipSpace(code, pos + 3);
        if (j >= code.len or code[j] != '(') continue;
        j = skipSpace(code, j + 1);
        if (j < code.len and code[j] == '?') j = skipSpace(code, j + 1);
        const type_end = parseTypePath(code, j) orelse continue;
        if (!typePathIsAgent(code[j..type_end], aliases, false)) continue;
        j = skipSpace(code, type_end);
        if (j >= code.len or code[j] != ',') continue;
        j = skipSpace(code, j + 1);
        if (j + 1 >= code.len or code[j] != '.' or code[j + 1] != '{') continue;
        if (ctorBodyUnguarded(code, j + 1)) return pos;
    }
    return null;
}

fn firstUnguardedTypedInit(code: []const u8, aliases: []const AgentAlias) ?usize {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, code, from, ":")) |pos| {
        from = pos + 1;
        var j = skipSpace(code, pos + 1);
        if (j < code.len and code[j] == '?') j = skipSpace(code, j + 1);
        const type_end = parseTypePath(code, j) orelse continue;
        if (!typePathIsAgent(code[j..type_end], aliases, false)) continue;
        j = skipSpace(code, type_end);
        if (j >= code.len or code[j] != '=') continue;
        j = skipSpace(code, j + 1);
        const rhs = skipAsCast(code[j..]);
        const rhs_off = @intFromPtr(rhs.ptr) - @intFromPtr(code.ptr);
        if (rhs.len >= 9 and std.mem.eql(u8, rhs[0..9], "undefined")) {
            const tail = rhs_off + 9;
            if (tail >= code.len or !isIdentChar(code[tail])) return pos;
        }
        if (rhs.len < 2 or rhs[0] != '.' or rhs[1] != '{') continue;
        if (ctorBodyUnguarded(code, rhs_off + 1)) return pos;
    }
    return null;
}

fn matchingParen(text: []const u8, open_idx: usize) ?usize {
    if (open_idx >= text.len or text[open_idx] != '(') return null;
    var depth: usize = 0;
    var i = open_idx;
    while (i < text.len) : (i += 1) {
        if (text[i] == '(') depth += 1;
        if (text[i] == ')') {
            if (depth == 0) return null;
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

fn firstUnguardedZeroMem(code: []const u8, aliases: []const AgentAlias, needle: []const u8) ?usize {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, code, from, needle)) |pos| {
        from = pos + 1;
        const before_ok = pos == 0 or !isIdentChar(code[pos - 1]);
        if (!before_ok) continue;
        var j = skipSpace(code, pos + needle.len);
        if (j >= code.len or code[j] != '(') continue;
        j = skipSpace(code, j + 1);
        const type_end = parseTypePath(code, j) orelse continue;
        if (typePathIsAgent(code[j..type_end], aliases, false)) return pos;
    }
    return null;
}

fn firstUnguardedZeroes(code: []const u8, aliases: []const AgentAlias) ?usize {
    if (firstUnguardedZeroMem(code, aliases, "zeroes")) |p| return p;
    return firstUnguardedZeroMem(code, aliases, "zeroInit");
}

fn firstUnguardedAgentFactory(code: []const u8, aliases: []const AgentAlias) ?usize {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, code, from, "fn")) |pos| {
        from = pos + 1;
        const before_ok = pos == 0 or !isIdentChar(code[pos - 1]);
        const after = pos + 2;
        const end_ok = after >= code.len or !isIdentChar(code[after]);
        if (!before_ok or !end_ok) continue;
        var j = skipSpace(code, after);
        j = parseIdent(code, j) orelse continue;
        j = skipSpace(code, j);
        if (j >= code.len or code[j] != '(') continue;
        const close_paren = matchingParen(code, j) orelse continue;
        j = skipSpace(code, close_paren + 1);
        if (j < code.len and (code[j] == '!' or code[j] == '?')) j = skipSpace(code, j + 1);
        const type_end = parseTypePath(code, j) orelse continue;
        if (!typePathIsAgent(code[j..type_end], aliases, false)) continue;
        j = skipSpace(code, type_end);
        if (j >= code.len or code[j] != '{') continue;
        const close = matchingBrace(code, j) orelse continue;
        var i = j + 1;
        while (i < close) {
            if (i + 6 <= close and std.mem.eql(u8, code[i .. i + 6], "return")) {
                const ret_before = i == 0 or !isIdentChar(code[i - 1]);
                const ret_after = i + 6 >= code.len or !isIdentChar(code[i + 6]);
                if (ret_before and ret_after) {
                    var r = skipSpace(code, i + 6);
                    const rhs = skipAsCast(code[r..close]);
                    r = @intFromPtr(rhs.ptr) - @intFromPtr(code.ptr);
                    if (rhs.len >= 9 and std.mem.eql(u8, rhs[0..9], "undefined")) {
                        const tail = r + 9;
                        if (tail >= code.len or !isIdentChar(code[tail])) return pos;
                    }
                    if (rhs.len >= 2 and rhs[0] == '.' and rhs[1] == '{') {
                        if (ctorBodyUnguarded(code, r + 1)) return pos;
                    }
                    i = r + 1;
                    continue;
                }
            }
            i += 1;
        }
    }
    return null;
}

fn findAgentCtor(text: []const u8) ?usize {
    var aliases_buf: [max_agent_aliases]AgentAlias = undefined;
    const aliases = collectAgentAliases(text, &aliases_buf);
    const names = [_][]const u8{ "AgentSpec", "Agent.Spec", "agent.Spec", "Agent" };
    for (names) |name| {
        if (firstUnguardedNamedCtor(text, name)) |p| return p;
    }
    for (aliases) |alias| {
        if (firstUnguardedNamedCtor(text, alias.name)) |p| return p;
    }
    if (firstUnguardedTypedInit(text, aliases)) |p| return p;
    if (firstUnguardedAsCast(text, aliases)) |p| return p;
    if (firstUnguardedZeroes(text, aliases)) |p| return p;
    if (firstUnguardedAgentFactory(text, aliases)) |p| return p;
    if (findTypeCtor(text, "AgentSpec")) |p| return p;
    if (findTypeCtor(text, "Agent.Spec")) |p| return p;
    if (findTypeCtor(text, "agent.Spec")) |p| return p;
    if (findTypeCtor(text, "Agent")) |p| return p;
    for (aliases) |alias| {
        if (findTypeCtor(text, alias.name)) |p| return p;
    }
    return findTypedAgentInit(text, aliases, false);
}

fn containsAgentCtor(text: []const u8) bool {
    return findAgentCtor(text) != null;
}

fn containsAgentSpecCtor(text: []const u8) bool {
    var aliases_buf: [max_agent_aliases]AgentAlias = undefined;
    const aliases = collectAgentAliases(text, &aliases_buf);
    if (findTypeCtor(text, "AgentSpec") != null) return true;
    if (findTypeCtor(text, "Agent.Spec") != null) return true;
    if (findTypeCtor(text, "agent.Spec") != null) return true;
    for (aliases) |alias| {
        if (alias.spec and findTypeCtor(text, alias.name) != null) return true;
    }
    return findTypedAgentInit(text, aliases, true) != null;
}

fn identCallOrInit(text: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, name)) |pos| {
        const before_ok = pos == 0 or !isIdentChar(text[pos - 1]);
        const after = pos + name.len;
        const end_ok = after >= text.len or !isIdentChar(text[after]);
        if (before_ok and end_ok) {
            const j = skipSpaces(text, after);
            if (j < text.len and text[j] == '(') return true;
            if (j + 5 <= text.len and std.mem.eql(u8, text[j .. j + 5], ".init")) {
                const tail = j + 5;
                if (tail >= text.len or !isIdentChar(text[tail])) return true;
            }
        }
        from = pos + 1;
    }
    return false;
}

fn namedSpecHasTrace(code: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (findNextTypeCtor(code, name, from)) |pos| {
        const open = ctorOpenBrace(code, pos, name.len) orelse {
            from = pos + 1;
            continue;
        };
        const close = matchingBrace(code, open) orelse return false;
        if (topLevelFieldAssign(code[open .. close + 1], ".trace")) return true;
        from = open + 1;
    }
    return false;
}

fn typedSpecHasTrace(code: []const u8, aliases: []const AgentAlias) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, code, from, ":")) |pos| {
        from = pos + 1;
        var j = skipSpace(code, pos + 1);
        const type_end = parseTypePath(code, j) orelse continue;
        if (!typePathIsAgent(code[j..type_end], aliases, true)) continue;
        j = skipSpace(code, type_end);
        if (j >= code.len or code[j] != '=') continue;
        j = skipSpace(code, j + 1);
        if (j + 1 >= code.len or code[j] != '.' or code[j + 1] != '{') continue;
        const open = j + 1;
        const close = matchingBrace(code, open) orelse continue;
        if (topLevelFieldAssign(code[open .. close + 1], ".trace")) return true;
    }
    return false;
}

fn agentSpecHasTrace(code: []const u8) bool {
    var aliases_buf: [max_agent_aliases]AgentAlias = undefined;
    const aliases = collectAgentAliases(code, &aliases_buf);
    if (namedSpecHasTrace(code, "AgentSpec")) return true;
    if (namedSpecHasTrace(code, "Agent.Spec")) return true;
    if (namedSpecHasTrace(code, "agent.Spec")) return true;
    for (aliases) |alias| {
        if (alias.spec and namedSpecHasTrace(code, alias.name)) return true;
    }
    return typedSpecHasTrace(code, aliases);
}

fn skipAsCast(rhs: []const u8) []const u8 {
    var s = rhs;
    while (s.len >= 3 and std.mem.eql(u8, s[0..3], "@as")) {
        var j: usize = 3;
        while (j < s.len and isSpace(s[j])) j += 1;
        if (j >= s.len or s[j] != '(') return s;
        var depth: usize = 0;
        var comma: ?usize = null;
        while (j < s.len) : (j += 1) {
            if (s[j] == '(') depth += 1;
            if (s[j] == ')') {
                if (depth == 0) return s;
                depth -= 1;
                if (depth == 0) {
                    const inner_start = (comma orelse return s) + 1;
                    s = std.mem.trimStart(u8, s[inner_start..j], " \t\r\n");
                    break;
                }
            }
            if (s[j] == ',' and depth == 1 and comma == null) comma = j;
        } else return s;
    }
    return s;
}

fn rhsIsNullOrUndefined(rhs: []const u8) bool {
    const value = skipAsCast(rhs);
    if (value.len >= 4 and std.mem.eql(u8, value[0..4], "null")) {
        return value.len == 4 or !isIdentChar(value[4]);
    }
    if (value.len >= 9 and std.mem.eql(u8, value[0..9], "undefined")) {
        return value.len == 9 or !isIdentChar(value[9]);
    }
    return false;
}

fn matchingBrace(text: []const u8, open_idx: usize) ?usize {
    if (open_idx >= text.len or text[open_idx] != '{') return null;
    var depth: usize = 0;
    var i = open_idx;
    while (i < text.len) : (i += 1) {
        if (text[i] == '{') depth += 1;
        if (text[i] == '}') {
            if (depth == 0) return null;
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

fn ctorOpenBrace(text: []const u8, ctor_pos: usize, name_len: usize) ?usize {
    var j = ctor_pos + name_len;
    while (j < text.len and isSpace(text[j])) j += 1;
    if (j < text.len and text[j] == '{') return j;
    return null;
}

fn findNextTypeCtor(text: []const u8, name: []const u8, from_start: usize) ?usize {
    var from = from_start;
    while (std.mem.indexOfPos(u8, text, from, name)) |pos| {
        const before_ok = pos == 0 or !isIdentChar(text[pos - 1]);
        var j = pos + name.len;
        while (j < text.len and isSpace(text[j])) j += 1;
        if (before_ok and !precededByReturnType(text, pos) and j < text.len and text[j] == '{') return pos;
        from = pos + 1;
    }
    return null;
}

fn topLevelFieldAssign(body: []const u8, field: []const u8) bool {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        if (body[i] == '{') {
            depth += 1;
            continue;
        }
        if (body[i] == '}') {
            if (depth > 0) depth -= 1;
            continue;
        }
        if (depth != 1) continue;
        if (!std.mem.startsWith(u8, body[i..], field)) continue;
        const before_ok = i == 0 or !isIdentChar(body[i - 1]);
        const after = i + field.len;
        const end_ok = after >= body.len or !isIdentChar(body[after]);
        if (!before_ok or !end_ok) continue;
        var j = after;
        while (j < body.len and isSpace(body[j])) j += 1;
        if (j < body.len and body[j] == '=') return true;
    }
    return false;
}

fn topLevelFieldAssignIsNull(body: []const u8, field: []const u8) bool {
    var saw = false;
    var saw_non_null = false;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        if (body[i] == '{') {
            depth += 1;
            continue;
        }
        if (body[i] == '}') {
            if (depth > 0) depth -= 1;
            continue;
        }
        if (depth != 1) continue;
        if (!std.mem.startsWith(u8, body[i..], field)) continue;
        const before_ok = i == 0 or !isIdentChar(body[i - 1]);
        const after = i + field.len;
        const end_ok = after >= body.len or !isIdentChar(body[after]);
        if (!before_ok or !end_ok) continue;
        var j = after;
        while (j < body.len and isSpace(body[j])) j += 1;
        if (j >= body.len or body[j] != '=') continue;
        saw = true;
        j += 1;
        while (j < body.len and isSpace(body[j])) j += 1;
        if (!rhsIsNullOrUndefined(body[j..])) saw_non_null = true;
    }
    return saw and !saw_non_null;
}

fn ctorBodyUnguarded(code: []const u8, open: usize) bool {
    const close = matchingBrace(code, open) orelse return true;
    const body = code[open .. close + 1];
    return !topLevelFieldAssign(body, ".guard") or topLevelFieldAssignIsNull(body, ".guard");
}

fn namedCtorUnguarded(code: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (findNextTypeCtor(code, name, from)) |pos| {
        const open = ctorOpenBrace(code, pos, name.len) orelse {
            from = pos + 1;
            continue;
        };
        if (ctorBodyUnguarded(code, open)) return true;
        from = open + 1;
    }
    return false;
}

fn typedInitUnguarded(code: []const u8, aliases: []const AgentAlias) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, code, from, ":")) |pos| {
        from = pos + 1;
        var j = skipSpace(code, pos + 1);
        if (j < code.len and code[j] == '?') j = skipSpace(code, j + 1);
        const type_end = parseTypePath(code, j) orelse continue;
        if (!typePathIsAgent(code[j..type_end], aliases, false)) continue;
        j = skipSpace(code, type_end);
        if (j >= code.len or code[j] != '=') continue;
        j = skipSpace(code, j + 1);
        const rhs = skipAsCast(code[j..]);
        const rhs_off = @intFromPtr(rhs.ptr) - @intFromPtr(code.ptr);
        if (rhs.len >= 9 and std.mem.eql(u8, rhs[0..9], "undefined")) {
            const tail = rhs_off + 9;
            if (tail >= code.len or !isIdentChar(code[tail])) return true;
        }
        if (rhs.len < 2 or rhs[0] != '.' or rhs[1] != '{') continue;
        if (ctorBodyUnguarded(code, rhs_off + 1)) return true;
    }
    return false;
}

fn agentCtorUnguarded(code: []const u8) bool {
    var aliases_buf: [max_agent_aliases]AgentAlias = undefined;
    const aliases = collectAgentAliases(code, &aliases_buf);
    const names = [_][]const u8{ "AgentSpec", "Agent.Spec", "agent.Spec", "Agent" };
    for (names) |name| {
        if (namedCtorUnguarded(code, name)) return true;
    }
    for (aliases) |alias| {
        if (namedCtorUnguarded(code, alias.name)) return true;
    }
    if (typedInitUnguarded(code, aliases)) return true;
    if (firstUnguardedAsCast(code, aliases) != null) return true;
    if (firstUnguardedZeroes(code, aliases) != null) return true;
    return firstUnguardedAgentFactory(code, aliases) != null;
}

fn hasAssignTrue(text: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, name)) |pos| {
        const before_ok = pos == 0 or !isIdentChar(text[pos - 1]);
        const after = pos + name.len;
        const end_ok = after >= text.len or !isIdentChar(text[after]);
        if (before_ok and end_ok) {
            var j = after;
            while (j < text.len and isSpace(text[j])) j += 1;
            if (j < text.len and text[j] == '=') {
                j += 1;
                if (rhsIsTrue(text[j..])) return true;
            }
        }
        from = pos + 1;
    }
    return false;
}

fn rhsIsTrue(rhs: []const u8) bool {
    var s = std.mem.trimStart(u8, rhs, " \t\r\n");
    while (s.len > 0 and s[0] == '(') {
        s = std.mem.trimStart(u8, s[1..], " \t\r\n");
    }
    if (s.len >= 8 and std.mem.eql(u8, s[0..8], "comptime")) {
        const tail = s[8..];
        if (tail.len == 0 or isSpace(tail[0])) s = std.mem.trimStart(u8, tail, " \t\r\n");
    }
    while (s.len > 0 and s[0] == '(') {
        s = std.mem.trimStart(u8, s[1..], " \t\r\n");
    }
    if (s.len >= 1 and s[0] == '!') {
        s = std.mem.trimStart(u8, s[1..], " \t\r\n");
        while (s.len > 0 and s[0] == '(') {
            s = std.mem.trimStart(u8, s[1..], " \t\r\n");
        }
        if (s.len >= 5 and std.mem.eql(u8, s[0..5], "false")) {
            const tail = s[5..];
            return tail.len == 0 or !isIdentChar(tail[0]);
        }
        return false;
    }
    if (s.len >= 4 and std.mem.eql(u8, s[0..4], "true")) {
        const tail = s[4..];
        return tail.len == 0 or !isIdentChar(tail[0]);
    }
    return false;
}

fn rhsIsFalse(rhs: []const u8) bool {
    var s = std.mem.trimStart(u8, rhs, " \t\r\n");
    while (s.len > 0 and s[0] == '(') {
        s = std.mem.trimStart(u8, s[1..], " \t\r\n");
    }
    if (s.len >= 8 and std.mem.eql(u8, s[0..8], "comptime")) {
        const tail = s[8..];
        if (tail.len == 0 or isSpace(tail[0])) s = std.mem.trimStart(u8, tail, " \t\r\n");
    }
    while (s.len > 0 and s[0] == '(') {
        s = std.mem.trimStart(u8, s[1..], " \t\r\n");
    }
    if (s.len >= 1 and s[0] == '!') {
        s = std.mem.trimStart(u8, s[1..], " \t\r\n");
        while (s.len > 0 and s[0] == '(') {
            s = std.mem.trimStart(u8, s[1..], " \t\r\n");
        }
        if (s.len >= 4 and std.mem.eql(u8, s[0..4], "true")) {
            const tail = s[4..];
            return tail.len == 0 or !isIdentChar(tail[0]);
        }
        return false;
    }
    if (s.len >= 5 and std.mem.eql(u8, s[0..5], "false")) {
        var tail = std.mem.trimStart(u8, s[5..], " \t\r\n");
        while (tail.len > 0 and tail[0] == ')') {
            tail = std.mem.trimStart(u8, tail[1..], " \t\r\n");
        }
        return tail.len == 0 or tail[0] == ',' or tail[0] == '}' or tail[0] == ';';
    }
    return false;
}

fn skipTypeUntilAssign(text: []const u8, start: usize) usize {
    var j = start;
    if (j < text.len and text[j] == ':') {
        j += 1;
        while (j < text.len and text[j] != '=' and text[j] != ';' and text[j] != '{' and text[j] != '\n') j += 1;
    }
    return j;
}

fn hasAssignUnlessFalse(text: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, name)) |pos| {
        const before_ok = pos == 0 or !isIdentChar(text[pos - 1]);
        const after = pos + name.len;
        const end_ok = after >= text.len or !isIdentChar(text[after]);
        if (before_ok and end_ok) {
            var j = after;
            while (j < text.len and isSpace(text[j])) j += 1;
            j = skipTypeUntilAssign(text, j);
            while (j < text.len and isSpace(text[j])) j += 1;
            if (j < text.len and text[j] == '=' and (j + 1 >= text.len or text[j + 1] != '=')) {
                j += 1;
                if (!rhsIsFalse(text[j..])) return true;
            }
        }
        from = pos + 1;
    }
    return false;
}

fn findAssignUnlessFalseLine(text: []const u8, name: []const u8) usize {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, name)) |pos| {
        const before_ok = pos == 0 or !isIdentChar(text[pos - 1]);
        const after = pos + name.len;
        const end_ok = after >= text.len or !isIdentChar(text[after]);
        if (before_ok and end_ok) {
            var j = after;
            while (j < text.len and isSpace(text[j])) j += 1;
            j = skipTypeUntilAssign(text, j);
            while (j < text.len and isSpace(text[j])) j += 1;
            if (j < text.len and text[j] == '=' and (j + 1 >= text.len or text[j + 1] != '=')) {
                j += 1;
                if (!rhsIsFalse(text[j..])) return lineOf(text, pos);
            }
        }
        from = pos + 1;
    }
    return 1;
}

fn skipSpaces(text: []const u8, start: usize) usize {
    var j = start;
    while (j < text.len and isSpace(text[j])) j += 1;
    return j;
}

fn isEmptyAnonList(text: []const u8) bool {
    var j: usize = 0;
    if (std.mem.startsWith(u8, text, "&.{")) {
        j = 3;
    } else if (std.mem.startsWith(u8, text, "&[_][]const u8")) {
        j = "&[_][]const u8".len;
        j = skipSpaces(text, j);
        if (j >= text.len or text[j] != '{') return false;
        j += 1;
    } else {
        return false;
    }
    j = skipSpaces(text, j);
    return j < text.len and text[j] == '}';
}

fn hasEmptyAllowlist(text: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, "allowed_hosts")) |pos| {
        const before_ok = pos == 0 or !isIdentChar(text[pos - 1]);
        const after = pos + "allowed_hosts".len;
        const end_ok = after >= text.len or !isIdentChar(text[after]);
        if (before_ok and end_ok) {
            var j = skipSpaces(text, after);
            if (j < text.len and text[j] == '=') {
                j = skipSpaces(text, j + 1);
                if (isEmptyAnonList(text[j..])) return true;
            }
        }
        from = pos + 1;
    }
    return false;
}

fn lineOf(text: []const u8, pos: usize) usize {
    var line: usize = 1;
    const end = @min(pos, text.len);
    for (text[0..end]) |c| {
        if (c == '\n') line += 1;
    }
    return line;
}

fn findAssignTrueLine(text: []const u8, name: []const u8) usize {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, name)) |pos| {
        const before_ok = pos == 0 or !isIdentChar(text[pos - 1]);
        const after = pos + name.len;
        const end_ok = after >= text.len or !isIdentChar(text[after]);
        if (before_ok and end_ok) {
            var j = after;
            while (j < text.len and isSpace(text[j])) j += 1;
            if (j < text.len and text[j] == '=') {
                j += 1;
                if (rhsIsTrue(text[j..])) return lineOf(text, pos);
            }
        }
        from = pos + 1;
    }
    return 1;
}

fn findEmptyAllowlistLine(text: []const u8) usize {
    if (std.mem.indexOf(u8, text, "allowed_hosts")) |pos| return lineOf(text, pos);
    return 1;
}

fn hasModeShadow(text: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, ".mode")) |pos| {
        const after = pos + ".mode".len;
        const end_ok = after >= text.len or !isIdentChar(text[after]);
        if (end_ok) {
            var j = skipSpaces(text, after);
            if (j < text.len and text[j] == '=') {
                j = skipSpaces(text, j + 1);
                if (std.mem.startsWith(u8, text[j..], ".shadow")) {
                    const tail = j + ".shadow".len;
                    if (tail >= text.len or !isIdentChar(text[tail])) return true;
                }
            }
        }
        from = pos + 1;
    }
    return false;
}

/// Blank comments and string/char literals so later scans see code only.
/// Newlines are preserved so reported line numbers stay aligned.
fn stripZigNoise(allocator: std.mem.Allocator, src: []const u8) ![]u8 {
    const out = try allocator.dupe(u8, src);
    var i: usize = 0;
    while (i < out.len) {
        if (out[i] == '\\' and i + 1 < out.len and out[i + 1] == '\\') {
            out[i] = ' ';
            out[i + 1] = ' ';
            i += 2;
            while (i < out.len and out[i] != '\n') : (i += 1) out[i] = ' ';
            continue;
        }
        if (out[i] == '/' and i + 1 < out.len and out[i + 1] == '/') {
            while (i < out.len and out[i] != '\n') : (i += 1) out[i] = ' ';
            continue;
        }
        if (out[i] == '"') {
            out[i] = ' ';
            i += 1;
            while (i < out.len) {
                if (out[i] == '\\' and i + 1 < out.len) {
                    out[i] = ' ';
                    if (out[i + 1] != '\n') out[i + 1] = ' ';
                    i += 2;
                    continue;
                }
                const end = out[i] == '"';
                if (out[i] != '\n') out[i] = ' ';
                i += 1;
                if (end) break;
            }
            continue;
        }
        if (out[i] == '\'') {
            out[i] = ' ';
            i += 1;
            while (i < out.len) {
                if (out[i] == '\\' and i + 1 < out.len) {
                    out[i] = ' ';
                    if (out[i + 1] != '\n') out[i + 1] = ' ';
                    i += 2;
                    continue;
                }
                const end = out[i] == '\'';
                if (out[i] != '\n') out[i] = ' ';
                i += 1;
                if (end) break;
            }
            continue;
        }
        i += 1;
    }
    return out;
}

fn stripCommentsKeepStrings(allocator: std.mem.Allocator, src: []const u8) ![]u8 {
    const out = try allocator.dupe(u8, src);
    var i: usize = 0;
    while (i < out.len) {
        if (out[i] == '\\' and i + 1 < out.len and out[i + 1] == '\\') {
            i += 2;
            while (i < out.len and out[i] != '\n') : (i += 1) {}
            continue;
        }
        if (out[i] == '/' and i + 1 < out.len and out[i + 1] == '/') {
            while (i < out.len and out[i] != '\n') : (i += 1) out[i] = ' ';
            continue;
        }
        if (out[i] == '"') {
            i += 1;
            while (i < out.len) {
                if (out[i] == '\\' and i + 1 < out.len) {
                    i += 2;
                    continue;
                }
                const end = out[i] == '"';
                i += 1;
                if (end) break;
            }
            continue;
        }
        if (out[i] == '\'') {
            i += 1;
            while (i < out.len) {
                if (out[i] == '\\' and i + 1 < out.len) {
                    i += 2;
                    continue;
                }
                const end = out[i] == '\'';
                i += 1;
                if (end) break;
            }
            continue;
        }
        i += 1;
    }
    return out;
}

fn isSkippedDir(name: []const u8) bool {
    const skipped = [_][]const u8{
        ".git",
        ".zig-cache",
        ".zig-global-cache",
        "zig-cache",
        "zig-out",
        "zig-pkg",
        "node_modules",
    };
    for (skipped) |s| {
        if (std.mem.eql(u8, name, s)) return true;
    }
    return false;
}

fn scanSource(
    allocator: std.mem.Allocator,
    path: []const u8,
    content: []const u8,
    findings: *std.ArrayList(Finding),
) !void {
    const code = try stripZigNoise(allocator, content);
    defer allocator.free(code);

    const comments_only = try stripCommentsKeepStrings(allocator, content);
    defer allocator.free(comments_only);

    const has_agent = containsAgentCtor(code);
    const has_allow_execute = hasAssignTrue(code, "allow_execute");
    const has_mode_shadow = hasModeShadow(code);
    const has_approval = identCallOrInit(code, "ProposalPipeline") or
        identCallOrInit(code, "ApprovalQueue") or
        std.mem.indexOf(u8, code, "approval.submit") != null or
        std.mem.indexOf(u8, code, "approval.request") != null;
    const has_agent_spec = containsAgentSpecCtor(code);
    const has_trace = agentSpecHasTrace(code);

    if (has_agent and agentCtorUnguarded(code)) {
        const pos = findAgentCtor(code) orelse 0;
        try addFinding(
            allocator,
            findings,
            "blocking",
            "ai-unbounded-agent",
            path,
            lineOf(code, pos),
            "agent constructed without a guard",
        );
    }

    if (hasEmptyAllowlist(comments_only)) {
        try addFinding(
            allocator,
            findings,
            "warning",
            "ai-empty-connector-allowlist",
            path,
            findEmptyAllowlistLine(comments_only),
            "explicit empty connector host allowlist (calls fail closed)",
        );
    }

    if (hasAssignUnlessFalse(code, "allow_private_ips")) {
        try addFinding(
            allocator,
            findings,
            "blocking",
            "ai-connector-allow-private",
            path,
            findAssignUnlessFalseLine(code, "allow_private_ips"),
            "connector allows private IPs",
        );
    }

    if (has_allow_execute and !has_mode_shadow and !has_approval) {
        try addFinding(
            allocator,
            findings,
            "warning",
            "ai-enforce-without-approval",
            path,
            findAssignTrueLine(code, "allow_execute"),
            "allow_execute without shadow mode or an approval pipeline",
        );
    }

    if (has_agent_spec and has_mode_shadow and !has_trace) {
        const pos = findAgentCtor(code) orelse 0;
        try addFinding(
            allocator,
            findings,
            "warning",
            "ai-missing-trace",
            path,
            lineOf(code, pos),
            "shadow AgentSpec has no trace",
        );
    }
}

fn addFinding(
    allocator: std.mem.Allocator,
    findings: *std.ArrayList(Finding),
    severity: []const u8,
    rule: []const u8,
    path: []const u8,
    line: usize,
    message: []const u8,
) !void {
    const path_owned = try allocator.dupe(u8, path);
    errdefer allocator.free(path_owned);
    const message_owned = try allocator.dupe(u8, message);
    errdefer allocator.free(message_owned);
    try findings.append(allocator, .{
        .severity = severity,
        .rule = rule,
        .path = path_owned,
        .line = line,
        .message = message_owned,
    });
}

fn freeFindings(allocator: std.mem.Allocator, findings: *std.ArrayList(Finding)) void {
    for (findings.items) |f| {
        allocator.free(f.path);
        allocator.free(f.message);
    }
    findings.deinit(allocator);
}

fn renderText(io: Io, report: Report) !void {
    var buf: [4096]u8 = undefined;
    var file = diagnosticsFile();
    var writer = file.writer(io, &buf);
    const w = &writer.interface;
    for (report.findings) |f| {
        try w.print("{s} {s} {s}:{d} {s}\n", .{
            f.severity,
            f.rule,
            f.path,
            f.line,
            f.message,
        });
    }
    try w.print("ai audit: {d} blocking, {d} warning\n", .{
        report.blockingCount(),
        report.warningCount(),
    });
    try w.flush();
}

fn renderJson(io: Io, report: Report) !void {
    var buf: [8192]u8 = undefined;
    var file = diagnosticsFile();
    var writer = file.writer(io, &buf);
    const w = &writer.interface;
    try w.print("{{\"blocking\":{d},\"warning\":{d},\"findings\":[", .{
        report.blockingCount(),
        report.warningCount(),
    });
    for (report.findings, 0..) |f, i| {
        if (i != 0) try w.writeAll(",");
        try w.writeAll("{\"severity\":");
        try writeJsonStr(w, f.severity);
        try w.writeAll(",\"rule\":");
        try writeJsonStr(w, f.rule);
        try w.writeAll(",\"path\":");
        try writeJsonStr(w, f.path);
        try w.print(",\"line\":{d},\"message\":", .{f.line});
        try writeJsonStr(w, f.message);
        try w.writeAll("}");
    }
    try w.writeAll("]}\n");
    try w.flush();
}

fn writeJsonStr(w: anytype, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => if (c < 0x20) {
                try w.print("\\u{x:0>4}", .{c});
            } else {
                try w.writeByte(c);
            },
        }
    }
    try w.writeByte('"');
}

fn writeOut(io: Io, text: []const u8) !void {
    var buf: [2048]u8 = undefined;
    var file = diagnosticsFile();
    var writer = file.writer(io, &buf);
    try writer.interface.writeAll(text);
    try writer.interface.flush();
}

/// The CLI's report is human diagnostics. Test binaries must keep stdout free
/// for the build-system test protocol (`--listen=-`), so send it to stderr when
/// built as a test; the installed CLI still writes to stdout.
fn diagnosticsFile() Io.File {
    return if (builtin.is_test) Io.File.stderr() else Io.File.stdout();
}

fn tmpPath(io: Io, tmp: *std.testing.TmpDir, buf: []u8) ![]const u8 {
    const n = try tmp.dir.realPath(io, buf);
    return buf[0..n];
}

fn writeZig(io: Io, dir: Dir, name: []const u8, data: []const u8) !void {
    try dir.writeFile(io, .{ .sub_path = name, .data = data });
}

test "ai audit: Agent{} without guard is blocking" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "app.zig", "const a = Agent{};\n");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.blockingCount() >= 1);
    try std.testing.expect(report.hasRule("ai-unbounded-agent"));

    const code = run(io, allocator, &.{path});
    try std.testing.expectEqual(@as(u8, 1), code);
}

test "ai audit: AgentSpec without guard is blocking" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "app.zig", "const spec = ai.AgentSpec{ .name = \"ops\" };\n");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-unbounded-agent"));
}

test "ai audit: Agent { with space is blocking" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "app.zig", "var agent = ai.Agent { .name = \"x\" };\n");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-unbounded-agent"));
}

test "ai audit: comment or guard_denials does not hide unbounded agent" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "app.zig",
        \\// .guard later
        \\var agent = Agent{ .name = "x" };
        \\const n = stats.guard_denials;
        \\
    );

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-unbounded-agent"));
}

test "ai audit: Agent{ with .guard is not unbounded" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "app.zig",
        \\const a = Agent{ .guard = &guard };
        \\
    );

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("ai-unbounded-agent"));
    try std.testing.expectEqual(@as(usize, 0), report.blockingCount());
}

test "ai audit: empty allowed_hosts is a warning" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "conn.zig",
        \\const cfg = .{ .allowed_hosts = &.{} };
        \\
    );

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-empty-connector-allowlist"));
    try std.testing.expectEqual(@as(usize, 0), report.blockingCount());
    try std.testing.expect(report.warningCount() >= 1);

    const code = run(io, allocator, &.{path});
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "ai audit: allow_private_ips = true is blocking" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "conn.zig",
        \\const cfg = .{ .allow_private_ips = true };
        \\
    );

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-connector-allow-private"));
    try std.testing.expect(report.blockingCount() >= 1);

    const code = run(io, allocator, &.{path});
    try std.testing.expectEqual(@as(u8, 1), code);
}

test "ai audit: allow_private_ips identifier assignment is blocking" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "conn.zig",
        \\const enabled = true;
        \\const cfg = .{ .allow_private_ips = enabled };
        \\
    );

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-connector-allow-private"));
    try std.testing.expect(report.blockingCount() >= 1);
}

test "ai audit: comment allow_private_ips is not blocking" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "conn.zig",
        \\// allow_private_ips = true is opted in by the caller
        \\const cfg = .{ .allow_private_ips = false };
        \\
    );

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("ai-connector-allow-private"));
    try std.testing.expectEqual(@as(usize, 0), report.blockingCount());
}

test "ai audit: warnings alone return exit 0" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "guard.zig",
        \\const perms = .{
        \\    .allow_execute = true,
        \\    .mode = .enforce,
        \\};
        \\
    );

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), report.blockingCount());
    try std.testing.expect(report.warningCount() >= 1);
    try std.testing.expect(report.hasRule("ai-enforce-without-approval"));

    const code = run(io, allocator, &.{path});
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "ai audit: Agent with .guard = null is unbounded" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "app.zig", "var agent = Agent{ .guard = null };\n");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-unbounded-agent"));
}

test "ai audit: unrelated .guard assign does not hide unbounded Agent" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "app.zig",
        \\const other = .{ .guard = true };
        \\var agent = Agent{};
        \\
    );

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-unbounded-agent"));
}

test "ai audit: type alias Agent constructor without guard is unbounded" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "app.zig",
        \\const Spec = ai.Agent.Spec;
        \\var agent = Spec{};
        \\
    );

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-unbounded-agent"));
}

test "ai audit: typed anonymous Agent init without guard is unbounded" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "app.zig",
        \\var agent: ai.Agent = .{ .provider = undefined, .registry = undefined };
        \\
    );

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-unbounded-agent"));
}

test "ai audit: nested .guard does not hide unbounded Agent" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "app.zig",
        \\var agent = Agent{
        \\    .hooks = .{ .guard = &guard },
        \\};
        \\
    );

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-unbounded-agent"));
}

test "ai audit: function returning Agent is not a constructor" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "app.zig",
        \\fn makeAgent() Agent {
        \\    return undefined;
        \\}
        \\
    );

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-unbounded-agent"));
}

test "ai audit: typed anonymous Agent init with guard is not unbounded" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "app.zig",
        \\var agent: ai.Agent = .{ .provider = undefined, .registry = undefined, .guard = &guard };
        \\
    );

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("ai-unbounded-agent"));
}

test "ai audit: Agent with .guard = undefined is unbounded" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "app.zig", "var agent = Agent{ .guard = undefined };\n");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-unbounded-agent"));
}

test "ai audit: bare ProposalPipeline name does not hide enforce warning" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "guard.zig",
        \\const ProposalPipeline = "not a pipeline";
        \\const perms = .{
        \\    .allow_execute = true,
        \\    .mode = .enforce,
        \\};
        \\
    );

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-enforce-without-approval"));
}

test "ai audit: unrelated .trace does not hide missing spec trace" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "spec.zig",
        \\const other = .{ .trace = true };
        \\const spec = ai.AgentSpec{
        \\    .guard = Guard.init(.{}),
        \\    .mode = .shadow,
        \\};
        \\
    );

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-missing-trace"));
}

test "ai audit: require_approval = false does not hide enforce warning" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "guard.zig",
        \\const perms = .{
        \\    .allow_execute = true,
        \\    .require_approval = false,
        \\};
        \\
    );

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-enforce-without-approval"));
}

test "ai audit: empty allowlist with spaces is a warning" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "conn.zig", "const cfg = .{ .allowed_hosts = &.{ } };\n");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-empty-connector-allowlist"));
}

test "ai audit: unknown flag returns usage error" {
    const code = run(std.testing.io, std.testing.allocator, &.{"--bogus"});
    try std.testing.expectEqual(@as(u8, 2), code);
}

test "ai audit: @as null guard is unbounded" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "app.zig", "var spec = AgentSpec{ .name = \"ops\", .guard = @as(?*anyopaque, null) };\n");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-unbounded-agent"));
}

test "ai audit: parenthesized allow_private_ips true is blocking" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "conn.zig", "const cfg = .{ .allow_private_ips = (true) };\n");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-connector-allow-private"));
}

test "ai audit: single-host allowlist is not reported empty" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "conn.zig", "const cfg = .{ .allowed_hosts = &.{\"erp.example.com\"} };\n");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("ai-empty-connector-allowlist"));
}

test "ai audit: directory symlink is scanned" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "real", .default_dir);
    try writeZig(io, tmp.dir, "real/app.zig", "var agent = Agent{};\n");
    try tmp.dir.symLink(io, "real", "src", .{});
    try writeZig(io, tmp.dir, "ok.zig", "const x = 1;\n");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-unbounded-agent"));
}

test "ai audit: allow_private_ips expression after false is blocking" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "conn.zig", "const cfg = .{ .allow_private_ips = false or true };\n");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-connector-allow-private"));
}

test "ai audit: allow_private_ips field default true is blocking" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "conn.zig", "const Cfg = struct { allow_private_ips: bool = true };\n");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-connector-allow-private"));
}

test "ai audit: function returning !Agent is not an unbounded constructor" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "app.zig", "fn make() !Agent { return .{}; }\n");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-unbounded-agent"));
}

test "ai audit: factory returning Agent with guard is not unbounded" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "app.zig",
        \\const Agent = struct { provider: u8 = 0, guard: ?*anyopaque = null };
        \\fn make(g: *anyopaque) Agent {
        \\    return .{ .provider = 1, .guard = g };
        \\}
        \\
    );

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("ai-unbounded-agent"));
}

test "ai audit: allow_private_ips comparison is not an assignment" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "conn.zig",
        \\fn check(cfg: anytype) bool {
        \\    return cfg.allow_private_ips == true;
        \\}
        \\
    );

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("ai-connector-allow-private"));
}

test "ai audit: @import alias Agent constructor without guard is unbounded" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "app.zig",
        \\const OpsAgent = @import("zmodu").ai.Agent;
        \\var agent = OpsAgent{ .name = "x" };
        \\
    );

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-unbounded-agent"));
}

test "ai audit: clean scan with zero findings deinits" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "ok.zig", "const x = 1;\n");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), report.findings.len);
}

test "ai audit: optional Agent init without guard is blocking" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "app.zig", "var agent: ?Agent = .{};\n");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-unbounded-agent"));
}

test "ai audit: @as Agent init without guard is blocking" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "app.zig", "var agent = @as(Agent, .{});\n");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-unbounded-agent"));
}

test "ai audit: std.mem.zeroInit Agent without guard is unbounded" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "app.zig",
        \\const std = @import("std");
        \\const zmodu = @import("zmodu");
        \\var agent = std.mem.zeroInit(zmodu.ai.Agent, .{});
        \\
    );

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-unbounded-agent"));
}

test "ai audit: std.mem.zeroes Agent without guard is unbounded" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "app.zig",
        \\const std = @import("std");
        \\const zmodu = @import("zmodu");
        \\var agent = std.mem.zeroes(zmodu.ai.Agent);
        \\
    );

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-unbounded-agent"));
}

test "ai audit: factory returning Agent without guard is unbounded" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeZig(io, tmp.dir, "app.zig",
        \\const Agent = struct { provider: u8 = 0, registry: u8 = 0, guard: ?*anyopaque = null };
        \\fn make() Agent {
        \\    return .{ .provider = 1, .registry = 1 };
        \\}
        \\var agent = make();
        \\
    );

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpPath(io, &tmp, &path_buf);

    var report = try scanDir(io, allocator, path);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("ai-unbounded-agent"));
}
