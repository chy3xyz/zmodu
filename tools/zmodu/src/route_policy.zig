//! Pure-std detector for audit rule b34 (#60): `RouteSpec` items that set
//! `.auth = .jwt` without declaring any `.permission` field.
//!
//! Returns the 1-based line of `.auth = .jwt` so `// audit: ignore b34` on that
//! exact line is honored by `audit.zig`'s `lineHasIgnore` exemption pass.

const std = @import("std");

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn skipWs(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
    return i;
}

fn skipTrivia(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len) {
        if (std.ascii.isWhitespace(s[i])) {
            i += 1;
            continue;
        }
        if (s[i] == '/' and i + 1 < s.len and s[i + 1] == '/') {
            while (i < s.len and s[i] != '\n') i += 1;
            continue;
        }
        break;
    }
    return i;
}

/// Iterate byte offsets of code characters, skipping whitespace, `//` line
/// comments, `"` strings, `'c'` chars and `\\` multiline string lines.
const Scanner = struct {
    s: []const u8,
    pos: usize = 0,

    fn skipQuoted(self: *Scanner, quote: u8) void {
        self.pos += 1;
        while (self.pos < self.s.len) {
            const c = self.s[self.pos];
            if (c == '\\' and self.pos + 1 < self.s.len) {
                self.pos += 2;
                continue;
            }
            self.pos += 1;
            if (c == quote) return;
            if (c == '\n' and quote == '\'') return;
        }
    }

    fn skipChar(self: *Scanner) void {
        self.pos += 1;
        while (self.pos < self.s.len) : (self.pos += 1) {
            const c = self.s[self.pos];
            if (c == '\\' and self.pos + 1 < self.s.len) {
                self.pos += 1;
                continue;
            }
            if (c == '\'') {
                self.pos += 1;
                return;
            }
        }
    }

    fn next(self: *Scanner) ?usize {
        while (self.pos < self.s.len) {
            const i = self.pos;
            const c = self.s[i];
            if (std.ascii.isWhitespace(c)) {
                self.pos += 1;
                continue;
            }
            if (c == '/' and i + 1 < self.s.len and self.s[i + 1] == '/') {
                while (self.pos < self.s.len and self.s[self.pos] != '\n') self.pos += 1;
                continue;
            }
            if (c == '"') {
                self.skipQuoted('"');
                continue;
            }
            if (c == '\'') {
                self.skipChar();
                continue;
            }
            if (c == '\\') {
                // Multiline string literal line (`\\...`): skip to end of line.
                while (self.pos < self.s.len and self.s[self.pos] != '\n') self.pos += 1;
                continue;
            }
            self.pos = i + 1;
            return i;
        }
        return null;
    }
};

/// A field token like `.auth` must follow `{` or `,` (ignoring whitespace), not
/// be a member access such as `self.auth`.
fn isStructFieldPos(s: []const u8, dot_idx: usize) bool {
    var b = dot_idx;
    while (b > 0 and (s[b - 1] == ' ' or s[b - 1] == '\t' or s[b - 1] == '\r' or s[b - 1] == '\n')) b -= 1;
    if (b == 0) return true;
    return s[b - 1] == '{' or s[b - 1] == ',';
}

const EnumMatch = struct {
    value: []const u8,
    end: usize,
};

fn matchAuthEnumAt(s: []const u8, dot_idx: usize) ?EnumMatch {
    const field = ".auth";
    if (!std.mem.startsWith(u8, s[dot_idx..], field)) return null;
    const after = dot_idx + field.len;
    if (after < s.len and isIdentChar(s[after])) return null;
    var p = skipTrivia(s, after);
    if (p >= s.len or s[p] != '=') return null;
    p = skipTrivia(s, p + 1);
    if (p >= s.len or s[p] != '.') return null;
    p = skipWs(s, p + 1);
    const start = p;
    while (p < s.len and isIdentChar(s[p])) p += 1;
    if (p == start) return null;
    return .{ .value = s[start..p], .end = p };
}

fn findAuthEnum(s: []const u8, target: []const u8) ?usize {
    var sc = Scanner{ .s = s };
    while (sc.next()) |i| {
        if (s[i] != '.' or !isStructFieldPos(s, i)) continue;
        if (matchAuthEnumAt(s, i)) |m| {
            sc.pos = m.end;
            if (std.mem.eql(u8, m.value, target)) return i;
        }
    }
    return null;
}

fn hasFieldArg(s: []const u8, field: []const u8) bool {
    var sc = Scanner{ .s = s };
    while (sc.next()) |i| {
        if (s[i] != '.' or !std.mem.startsWith(u8, s[i..], field)) continue;
        const after = i + field.len;
        if (after < s.len and isIdentChar(s[after])) continue;
        if (!isStructFieldPos(s, i)) continue;
        const eq = skipTrivia(s, after);
        if (eq < s.len and s[eq] == '=') return true;
    }
    return false;
}

/// True when a route / `.meta` block explicitly sets `.auth = .jwt` and does
/// not declare `.permission` (including `.permission = ""`, treated as a
/// deliberate login-only declaration) nor override auth to `.public`.
pub fn isJwtWithoutPermission(meta_or_route_block: []const u8) bool {
    if (hasFieldArg(meta_or_route_block, ".permission")) return false;
    if (findAuthEnum(meta_or_route_block, "public") != null) return false;
    return findAuthEnum(meta_or_route_block, "jwt") != null;
}

/// Cheap predicate for callers that inspect lines directly.
pub fn isRouteSpecLine(line: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, line, " \t\r");
    if (std.mem.startsWith(u8, trimmed, "//")) return false;
    if (std.mem.indexOf(u8, line, "RouteSpec") != null) return true;
    return std.mem.indexOf(u8, line, ".method") != null and std.mem.indexOf(u8, line, ".path") != null;
}

const Frame = struct {
    start: usize,
    has_method: bool = false,
};

/// Scan `content` for `RouteSpec` struct-literal items (`{ ... }` containing a
/// `.method` field at that struct's own level) that set `.auth = .jwt` without
/// `.permission`. Returns an owned, ascending, de-duplicated slice of 1-based
/// line numbers of each offending `.auth` field. Free with the same allocator.
pub fn findJwtMissingPermissionLines(allocator: std.mem.Allocator, content: []const u8) ![]usize {
    if (std.mem.indexOf(u8, content, ".auth") == null or std.mem.indexOf(u8, content, ".method") == null) {
        return allocator.alloc(usize, 0);
    }

    var frames = std.ArrayList(Frame).empty;
    defer frames.deinit(allocator);
    var out = std.ArrayList(usize).empty;
    errdefer out.deinit(allocator);

    var sc = Scanner{ .s = content };
    while (sc.next()) |i| {
        const c = content[i];
        if (c == '{') {
            try frames.append(allocator, .{ .start = i });
            continue;
        }
        if (c == '}') {
            const frame = frames.pop() orelse continue;
            if (frame.has_method) {
                const block = content[frame.start .. i + 1];
                if (isJwtWithoutPermission(block)) {
                    if (findAuthEnum(block, "jwt")) |auth_rel| {
                        const abs_pos = frame.start + auth_rel;
                        var line_no: usize = 1;
                        for (content[0..abs_pos]) |ch| {
                            if (ch == '\n') line_no += 1;
                        }
                        if (out.items.len == 0 or out.items[out.items.len - 1] != line_no) {
                            try out.append(allocator, line_no);
                        }
                    }
                }
            }
            continue;
        }
        if (c == '.' and isStructFieldPos(content, i) and std.mem.startsWith(u8, content[i..], ".method")) {
            const after = i + ".method".len;
            if (after < content.len and isIdentChar(content[after])) continue;
            const eq = skipTrivia(content, after);
            if (eq < content.len and content[eq] == '=' and frames.items.len > 0) {
                frames.items[frames.items.len - 1].has_method = true;
                sc.pos = after;
            }
        }
    }

    return out.toOwnedSlice(allocator);
}

// ── Tests ──

fn lineText(content: []const u8, target_line: usize) []const u8 {
    var it = std.mem.splitScalar(u8, content, '\n');
    var n: usize = 1;
    while (it.next()) |l| : (n += 1) {
        if (n == target_line) return l;
    }
    return "";
}

test "isJwtWithoutPermission direct block checks" {
    try std.testing.expect(isJwtWithoutPermission(".meta = .{ .auth = .jwt }"));
    try std.testing.expect(isJwtWithoutPermission(".auth=.jwt"));
    try std.testing.expect(isJwtWithoutPermission(".auth =.jwt"));
    try std.testing.expect(!isJwtWithoutPermission(".auth = .jwt, .permission = \"user:read\""));
    try std.testing.expect(!isJwtWithoutPermission(".auth=.jwt, .permission=\"\""));
    try std.testing.expect(!isJwtWithoutPermission(".auth = .public"));
    try std.testing.expect(!isJwtWithoutPermission(".permission = \"x\""));
    try std.testing.expect(isJwtWithoutPermission(".auth = .jwt // .comment .permission = \"ignored\"\n"));
    try std.testing.expect(!isJwtWithoutPermission("const s = \"{ .auth = .jwt }\";"));
    try std.testing.expect(!isJwtWithoutPermission("self.auth = .jwt;"));
}

test "findJwtMissingPermissionLines single-line and multi-line routes with exact auth line numbers" {
    const allocator = std.testing.allocator;
    const src =
        \\pub const routes = [_]http.RouteSpec(State){
        \\    .{ .method = .POST, .path = "login", .handler = login, .meta = .{ .auth = .public } },
        \\    .{ .method = .GET, .path = "me", .handler = me, .meta = .{ .auth = .jwt } }, // flagged
        \\    .{ .method = .GET, .path = "profile", .handler = profile, .meta = .{ .auth = .jwt, .permission = "" } },
        \\    .{
        \\        .method = .PUT,
        \\        .path = "settings",
        \\        .handler = updateSettings,
        \\        .meta = .{
        \\            .auth = .jwt, // audit: ignore b34
        \\        },
        \\    },
        \\    .{
        \\        .method = .DELETE,
        \\        .path = "users/{id}",
        \\        .handler = remove,
        \\        .meta = .{
        \\            .auth = .jwt,
        \\            .permission = "user:delete",
        \\        },
        \\    },
        \\    .{
        \\        .method = .POST,
        \\        .path = "no-perm-multiline",
        \\        .handler = noPerm,
        \\        .meta = .{
        \\            .auth = .jwt,
        \\        },
        \\    },
        \\    .{ .method = .GET, .path = "inherit", .handler = inh },
        \\};
    ;
    const lines = try findJwtMissingPermissionLines(allocator, src);
    defer allocator.free(lines);
    try std.testing.expectEqual(@as(usize, 3), lines.len);
    try std.testing.expectEqual(@as(usize, 3), lines[0]);
    try std.testing.expectEqual(@as(usize, 10), lines[1]);
    try std.testing.expectEqual(@as(usize, 27), lines[2]);
    // Exemption marker on the returned `.auth` line matches lineHasIgnore's contract.
    try std.testing.expect(std.mem.indexOf(u8, lineText(src, lines[1]), "// audit: ignore b34") != null);
}

test "findJwtMissingPermissionLines ignores non-route files and strings and handles empty input" {
    const allocator = std.testing.allocator;

    const empty = try findJwtMissingPermissionLines(allocator, "");
    defer allocator.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);

    const non_route = try findJwtMissingPermissionLines(allocator, "fn run() void { doWork(); }\n");
    defer allocator.free(non_route);
    try std.testing.expectEqual(@as(usize, 0), non_route.len);

    // Braces and fields inside a string literal must not create a fake route block.
    const in_string =
        \\const sample = ".{ .method = .GET, .meta = .{ .auth = .jwt } }";
    ;
    const s_lines = try findJwtMissingPermissionLines(allocator, in_string);
    defer allocator.free(s_lines);
    try std.testing.expectEqual(@as(usize, 0), s_lines.len);
}

test "isRouteSpecLine and allocation-failure safety" {
    try std.testing.expect(isRouteSpecLine(".{ .method = .GET, .path = \"a\" }"));
    try std.testing.expect(isRouteSpecLine("pub const routes = [_]http.RouteSpec(State){"));
    try std.testing.expect(!isRouteSpecLine("// .{ .method = .GET, .path = \"a\" }"));
    try std.testing.expect(!isRouteSpecLine("fn getOne() void {}"));

    const S = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const src =
                \\pub const routes = [_]http.RouteSpec(State){
                \\    .{ .method = .GET, .path = "a", .handler = a, .meta = .{ .auth = .jwt } },
                \\    .{ .method = .POST, .path = "b", .handler = b, .meta = .{ .auth = .jwt, .permission = "b:c" } },
                \\};
            ;
            const lines = try findJwtMissingPermissionLines(allocator, src);
            defer allocator.free(lines);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, S.run, .{});
}
