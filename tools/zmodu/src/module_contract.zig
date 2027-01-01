//! Pure-std extractors and renderers for `zmodu context --module <name>`
//! (#59). Only a module's declared public surface is passed in by the caller;
//! private files, function bodies, SQL strings and comments never appear in
//! the output. Kept dependency-free so `zig test` runs it in isolation.

const std = @import("std");

pub const default_public_files = [_][]const u8{ "service.zig", "api.zig", "model.zig", "events.zig" };

pub const RouteInfo = struct {
    method: []u8,
    path: []u8,
    handler: []u8,
    auth: ?[]u8,
    permission: ?[]u8,
};

pub const FnInfo = struct {
    file: []u8,
    line: usize,
    container: ?[]u8,
    signature: []u8,
};

pub const ModuleContract = struct {
    name: []const u8,
    stack: []const u8,
    public_files: []const []const u8,
    dependencies: []const []const u8,
    functions: []const FnInfo,
    types: []const []const u8,
    routes: []const RouteInfo,
};

fn freeRouteItem(allocator: std.mem.Allocator, r: RouteInfo) void {
    allocator.free(r.method);
    allocator.free(r.path);
    allocator.free(r.handler);
    if (r.auth) |a| allocator.free(a);
    if (r.permission) |p| allocator.free(p);
}

pub fn freeRoutes(allocator: std.mem.Allocator, routes: []RouteInfo) void {
    for (routes) |r| freeRouteItem(allocator, r);
    allocator.free(routes);
}

pub fn freeFunctions(allocator: std.mem.Allocator, fns: []FnInfo) void {
    for (fns) |f| {
        allocator.free(f.file);
        allocator.free(f.signature);
        if (f.container) |c| allocator.free(c);
    }
    allocator.free(fns);
}

pub fn freeStrings(allocator: std.mem.Allocator, items: [][]u8) void {
    for (items) |item| allocator.free(item);
    allocator.free(items);
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isKeywordAt(s: []const u8, at: usize, kw: []const u8) bool {
    if (!std.mem.startsWith(u8, s[at..], kw)) return false;
    if (at > 0 and isIdentChar(s[at - 1])) return false;
    const end = at + kw.len;
    return end >= s.len or !isIdentChar(s[end]);
}

fn isLineStartWhitespace(s: []const u8, pos: usize) bool {
    var i = pos;
    while (i > 0) {
        const c = s[i - 1];
        if (c == '\n') return true;
        if (c != ' ' and c != '\t' and c != '\r') return false;
        i -= 1;
    }
    return true;
}

/// Return a copy of `content` with the exact same byte length and `\n`
/// positions, but with `//` comments, `\\` multiline strings, `"` string
/// literals and `'c'` char literals replaced by spaces. Brace matching and
/// keyword searches on the result cannot be fooled by string/comment text,
/// while original string/identifier slices can still be read from `content`
/// at the very same offsets.
fn maskNonCode(allocator: std.mem.Allocator, content: []const u8) ![]u8 {
    const clean = try allocator.dupe(u8, content);
    const Mode = enum { code, string, char, line_comment, multi_string };
    var mode: Mode = .code;
    var i: usize = 0;
    while (i < content.len) : (i += 1) {
        const c = content[i];
        switch (mode) {
            .code => {
                if (c == '"') {
                    clean[i] = ' ';
                    mode = .string;
                } else if (c == '\'') {
                    clean[i] = ' ';
                    mode = .char;
                } else if (c == '/' and i + 1 < content.len and content[i + 1] == '/') {
                    clean[i] = ' ';
                    clean[i + 1] = ' ';
                    i += 1;
                    mode = .line_comment;
                } else if (c == '\\' and i + 1 < content.len and content[i + 1] == '\\' and isLineStartWhitespace(content, i)) {
                    clean[i] = ' ';
                    clean[i + 1] = ' ';
                    i += 1;
                    mode = .multi_string;
                }
            },
            .string => {
                if (c == '\\' and i + 1 < content.len) {
                    clean[i] = ' ';
                    if (content[i + 1] != '\n') clean[i + 1] = ' ';
                    i += 1;
                } else if (c == '"') {
                    clean[i] = ' ';
                    mode = .code;
                } else if (c != '\n') {
                    clean[i] = ' ';
                }
            },
            .char => {
                if (c == '\\' and i + 1 < content.len) {
                    clean[i] = ' ';
                    if (content[i + 1] != '\n') clean[i + 1] = ' ';
                    i += 1;
                } else if (c == '\'') {
                    clean[i] = ' ';
                    mode = .code;
                } else if (c != '\n') {
                    clean[i] = ' ';
                }
            },
            .line_comment => {
                if (c == '\n') {
                    mode = .code;
                } else {
                    clean[i] = ' ';
                }
            },
            .multi_string => {
                if (c == '\n') {
                    mode = .code;
                } else {
                    clean[i] = ' ';
                }
            },
        }
    }
    return clean;
}

fn matchBrace(code: []const u8, open: usize) ?usize {
    if (open >= code.len or code[open] != '{') return null;
    var depth: usize = 0;
    var i: usize = open;
    while (i < code.len) : (i += 1) {
        if (code[i] == '{') {
            depth += 1;
        } else if (code[i] == '}') {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

fn skipWs(code: []const u8, start: usize) usize {
    var i = start;
    while (i < code.len and std.ascii.isWhitespace(code[i])) i += 1;
    return i;
}

fn lineAt(code: []const u8, pos: usize) usize {
    var line: usize = 1;
    for (code[0..@min(pos, code.len)]) |c| {
        if (c == '\n') line += 1;
    }
    return line;
}

/// Collapse runs of whitespace into a single space and drop spaces right
/// inside parentheses so multi-line signatures read as a tidy one-liner.
fn collapseSignature(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var pending_space = false;
    for (raw) |c| {
        if (std.ascii.isWhitespace(c)) {
            pending_space = out.items.len > 0;
            continue;
        }
        if (pending_space and c != ')' and c != ',' and out.items[out.items.len - 1] != '(') {
            try out.append(allocator, ' ');
        }
        pending_space = false;
        try out.append(allocator, c);
    }
    return out.toOwnedSlice(allocator);
}

const Container = struct {
    name: []const u8,
    open: usize,
    close: usize,
};

fn collectStructContainers(allocator: std.mem.Allocator, clean: []const u8) ![]Container {
    var list = std.ArrayList(Container).empty;
    errdefer list.deinit(allocator);
    var i: usize = 0;
    while (i < clean.len) : (i += 1) {
        if (!isKeywordAt(clean, i, "const")) continue;
        var p = skipWs(clean, i + "const".len);
        const name_start = p;
        while (p < clean.len and isIdentChar(clean[p])) p += 1;
        if (p == name_start) continue;
        const name = clean[name_start..p];
        p = skipWs(clean, p);
        if (p >= clean.len or clean[p] != '=') continue;
        p = skipWs(clean, p + 1);
        if (!isKeywordAt(clean, p, "struct")) continue;
        const brace = std.mem.indexOfScalarPos(u8, clean, p + "struct".len, '{') orelse continue;
        const close = matchBrace(clean, brace) orelse continue;
        try list.append(allocator, .{ .name = name, .open = brace, .close = close });
    }
    return list.toOwnedSlice(allocator);
}

fn containerFor(containers: []const Container, pos: usize) ?[]const u8 {
    var best: ?Container = null;
    for (containers) |c| {
        if (c.open < pos and pos < c.close) {
            if (best == null or c.open > best.?.open) best = c;
        }
    }
    return if (best) |b| b.name else null;
}

fn freeFnItem(allocator: std.mem.Allocator, f: FnInfo) void {
    allocator.free(f.file);
    allocator.free(f.signature);
    if (f.container) |c| allocator.free(c);
}

fn makeFnInfo(
    allocator: std.mem.Allocator,
    file_rel: []const u8,
    line: usize,
    container_name: ?[]const u8,
    raw_sig: []const u8,
) !FnInfo {
    const file_copy = try allocator.dupe(u8, file_rel);
    errdefer allocator.free(file_copy);
    const container_copy: ?[]u8 = if (container_name) |cn| try allocator.dupe(u8, cn) else null;
    errdefer if (container_copy) |cc| allocator.free(cc);
    const sig = try collapseSignature(allocator, raw_sig);
    return .{
        .file = file_copy,
        .line = line,
        .container = container_copy,
        .signature = sig,
    };
}

/// Extract `pub fn` declarations from one public file's source. Signatures are
/// collapsed to one line and cut before the body `{` (or `;`), so no function
/// body ever leaks into the contract summary.
pub fn extractPublicFunctions(allocator: std.mem.Allocator, file_rel: []const u8, content: []const u8) ![]FnInfo {
    const clean = try maskNonCode(allocator, content);
    defer allocator.free(clean);
    const containers = try collectStructContainers(allocator, clean);
    defer allocator.free(containers);

    var out = std.ArrayList(FnInfo).empty;
    errdefer {
        for (out.items) |f| freeFnItem(allocator, f);
        out.deinit(allocator);
    }

    var i: usize = 0;
    while (i < clean.len) {
        if (!isKeywordAt(clean, i, "pub")) {
            i += 1;
            continue;
        }
        const fn_kw = skipWs(clean, i + 3);
        if (!isKeywordAt(clean, fn_kw, "fn")) {
            i += 3;
            continue;
        }
        // Scan the signature until a body `{` or declaration `;` at paren
        // and bracket depth zero (return types with `[]u8` / `?*T` / errors
        // `!T` are preserved verbatim).
        var paren: usize = 0;
        var bracket: usize = 0;
        var p = fn_kw + 2;
        var end: ?usize = null;
        while (p < clean.len and p - i < 16384) : (p += 1) {
            const c = clean[p];
            if (c == '(') {
                paren += 1;
            } else if (c == ')') {
                paren -|= 1;
            } else if (c == '[') {
                bracket += 1;
            } else if (c == ']') {
                bracket -|= 1;
            } else if (c == '{' and paren == 0 and bracket == 0) {
                end = p;
                break;
            } else if (c == ';' and paren == 0 and bracket == 0) {
                end = p;
                break;
            }
        }
        const sig_end = end orelse {
            i = fn_kw + 2;
            continue;
        };
        const info = try makeFnInfo(allocator, file_rel, lineAt(clean, i), containerFor(containers, i), clean[i..sig_end]);
        out.append(allocator, info) catch |err| {
            freeFnItem(allocator, info);
            return err;
        };
        // Continue scanning after the signature start so any nested tokens
        // inside default-less parameters are harmless; skip to body start.
        i = sig_end;
    }
    return out.toOwnedSlice(allocator);
}

/// Extract type names from `pub const X = struct|enum|union` declarations.
/// Value bindings such as `pub const info` or lowercase constants are skipped.
pub fn extractPublicTypes(allocator: std.mem.Allocator, content: []const u8) ![][]u8 {
    const clean = try maskNonCode(allocator, content);
    defer allocator.free(clean);

    var out = std.ArrayList([]u8).empty;
    errdefer {
        for (out.items) |item| allocator.free(item);
        out.deinit(allocator);
    }

    var i: usize = 0;
    while (i < clean.len) {
        if (!isKeywordAt(clean, i, "pub")) {
            i += 1;
            continue;
        }
        const const_kw = skipWs(clean, i + 3);
        if (!isKeywordAt(clean, const_kw, "const")) {
            i += 3;
            continue;
        }
        const name_start = skipWs(clean, const_kw + 5);
        var p = name_start;
        while (p < clean.len and isIdentChar(clean[p])) p += 1;
        if (p == name_start or !std.ascii.isUpper(clean[name_start])) {
            i = p + 1;
            continue;
        }
        const eq = skipWs(clean, p);
        if (eq >= clean.len or clean[eq] != '=') {
            i = p + 1;
            continue;
        }
        const rhs = skipWs(clean, eq + 1);
        if (!isKeywordAt(clean, rhs, "struct") and !isKeywordAt(clean, rhs, "enum") and !isKeywordAt(clean, rhs, "union")) {
            i = p + 1;
            continue;
        }
        const name = clean[name_start..p];
        var dup = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing, name)) {
                dup = true;
                break;
            }
        }
        if (!dup) {
            const copy = try allocator.dupe(u8, name);
            out.append(allocator, copy) catch |err| {
                allocator.free(copy);
                return err;
            };
        }
        i = p + 1;
    }
    return out.toOwnedSlice(allocator);
}

/// Find a struct-literal field `.field` in `clean[start..end]` (not inside
/// nested `{}` unless `nested` is true), returning the absolute index of `.`.
fn findField(clean: []const u8, start: usize, end: usize, field: []const u8) ?usize {
    var i = start;
    while (i < end) : (i += 1) {
        if (clean[i] != '.' or !std.mem.startsWith(u8, clean[i..end], field)) continue;
        const after = i + field.len;
        if (after < end and isIdentChar(clean[after])) continue;
        // Must be preceded (after whitespace) by `{` or `,` at this depth.
        var b = i;
        while (b > start and std.ascii.isWhitespace(clean[b - 1])) b -= 1;
        if (b == start or (clean[b - 1] != '{' and clean[b - 1] != ',')) continue;
        return i;
    }
    return null;
}

fn fieldValueStart(clean: []const u8, field_at: usize, field_len: usize, limit: usize) ?usize {
    const p = skipWs(clean, field_at + field_len);
    if (p >= limit or clean[p] != '=') return null;
    // Return position right after `=`; callers skip ws in `clean` for enum or
    // identifier values and skip ws in `content` for string literals (whose
    // characters were blanked to spaces in `clean`).
    return p + 1;
}

/// Read a `"..."` literal from original `content` starting at `q_pos`
/// (skipping whitespace there). Comments were already masked out in `clean`,
/// so a gap between `=` and `"` only contains whitespace.
fn readStringLiteral(allocator: std.mem.Allocator, content: []const u8, q_pos: usize) !?[]u8 {
    var start = q_pos;
    while (start < content.len) {
        if (std.ascii.isWhitespace(content[start])) {
            start += 1;
            continue;
        }
        if (content[start] == '/' and start + 1 < content.len and content[start + 1] == '/') {
            while (start < content.len and content[start] != '\n') start += 1;
            continue;
        }
        break;
    }
    if (start >= content.len or content[start] != '"') return null;
    var i = start + 1;
    while (i < content.len) : (i += 1) {
        if (content[i] == '\\') {
            i += 1;
            continue;
        }
        if (content[i] == '"') {
            return try allocator.dupe(u8, content[start + 1 .. i]);
        }
    }
    return null;
}

fn readEnumLiteral(allocator: std.mem.Allocator, clean: []const u8, dot_pos: usize, limit: usize) !?[]u8 {
    if (dot_pos >= limit or clean[dot_pos] != '.') return null;
    var p = dot_pos + 1;
    while (p < limit and isIdentChar(clean[p])) p += 1;
    if (p == dot_pos + 1) return null;
    return try allocator.dupe(u8, clean[dot_pos + 1 .. p]);
}

fn parseRouteItem(
    allocator: std.mem.Allocator,
    content: []const u8,
    clean: []const u8,
    start: usize,
    close: usize,
) !?RouteInfo {
    const limit = close + 1; // include closing brace in slices
    const method_at = findField(clean, start, limit, ".method") orelse return null;
    const method_val = skipWs(clean, fieldValueStart(clean, method_at, 7, limit) orelse return null);
    const method_enum = try readEnumLiteral(allocator, clean, method_val, limit) orelse return null;
    errdefer allocator.free(method_enum);

    var path: []u8 = try allocator.dupe(u8, "");
    errdefer allocator.free(path);
    if (findField(clean, start, limit, ".path")) |path_at| {
        if (fieldValueStart(clean, path_at, 5, limit)) |pv| {
            if (try readStringLiteral(allocator, content, pv)) |p_str| {
                allocator.free(path);
                path = p_str;
            }
        }
    }

    var handler: []u8 = try allocator.dupe(u8, "");
    errdefer allocator.free(handler);
    if (findField(clean, start, limit, ".handler")) |handler_at| {
        if (fieldValueStart(clean, handler_at, 8, limit)) |hv_raw| {
            const hv = skipWs(clean, hv_raw);
            var hp = hv;
            while (hp < limit and (isIdentChar(clean[hp]) or clean[hp] == '.')) hp += 1;
            const hname = std.mem.trimEnd(u8, clean[hv..hp], ".");
            if (hname.len > 0) {
                const hcopy = try allocator.dupe(u8, hname);
                allocator.free(handler);
                handler = hcopy;
            }
        }
    }

    var auth: ?[]u8 = null;
    if (findField(clean, start, limit, ".auth")) |auth_at| {
        if (fieldValueStart(clean, auth_at, 5, limit)) |av_raw| {
            auth = try readEnumLiteral(allocator, clean, skipWs(clean, av_raw), limit);
        }
    }
    errdefer if (auth) |a| allocator.free(a);
    if (auth == null) auth = try allocator.dupe(u8, "inherit");

    var permission: ?[]u8 = null;
    errdefer if (permission) |p| allocator.free(p);
    if (findField(clean, start, limit, ".permission")) |perm_at| {
        if (fieldValueStart(clean, perm_at, 11, limit)) |pv| {
            permission = try readStringLiteral(allocator, content, pv);
        }
    }

    return .{
        .method = method_enum,
        .path = path,
        .handler = handler,
        .auth = auth,
        .permission = permission,
    };
}

/// Parse `pub const routes` array literals into `RouteInfo` rows. Multi-line
/// `.{ ... }` elements and `.meta = .{ ... }` blocks are matched by brace depth.
pub fn extractRoutes(allocator: std.mem.Allocator, content: []const u8) ![]RouteInfo {
    const clean = try maskNonCode(allocator, content);
    defer allocator.free(clean);

    var out = std.ArrayList(RouteInfo).empty;
    errdefer {
        for (out.items) |r| freeRouteItem(allocator, r);
        out.deinit(allocator);
    }

    // Find `pub const routes` (whitespace/newlines may separate the words).
    var i: usize = 0;
    var arr_open: ?usize = null;
    while (i < clean.len) {
        if (!isKeywordAt(clean, i, "pub")) {
            i += 1;
            continue;
        }
        const c_kw = skipWs(clean, i + 3);
        if (!isKeywordAt(clean, c_kw, "const")) {
            i += 3;
            continue;
        }
        const name_start = skipWs(clean, c_kw + 5);
        if (!isKeywordAt(clean, name_start, "routes")) {
            i = name_start;
            continue;
        }
        const eq = skipWs(clean, name_start + 6);
        if (eq >= clean.len or clean[eq] != '=') {
            i = eq;
            continue;
        }
        arr_open = std.mem.indexOfScalarPos(u8, clean, eq + 1, '{');
        break;
    }
    const open = arr_open orelse return out.toOwnedSlice(allocator);
    const close = matchBrace(clean, open) orelse return out.toOwnedSlice(allocator);

    var pos = open + 1;
    while (pos < close) {
        if (clean[pos] != '{') {
            pos += 1;
            continue;
        }
        const elem_close = matchBrace(clean, pos) orelse break;
        if (elem_close > close) break;
        if (try parseRouteItem(allocator, content, clean, pos, elem_close)) |info| {
            out.append(allocator, info) catch |err| {
                freeRouteItem(allocator, info);
                return err;
            };
        }
        pos = elem_close + 1;
    }
    return out.toOwnedSlice(allocator);
}

/// Extract string entries of `.dependencies = .{ ... }` (or `&.{ ... }`) from
/// `module.zig` source (pure helper; main flow reuses modulith's parsed deps).
pub fn extractDependencies(allocator: std.mem.Allocator, content: []const u8) ![][]u8 {
    const clean = try maskNonCode(allocator, content);
    defer allocator.free(clean);
    var out = std.ArrayList([]u8).empty;
    errdefer {
        for (out.items) |item| allocator.free(item);
        out.deinit(allocator);
    }
    const key_pos = std.mem.indexOf(u8, clean, ".dependencies") orelse return out.toOwnedSlice(allocator);
    const open = std.mem.indexOfScalarPos(u8, clean, key_pos, '{') orelse return out.toOwnedSlice(allocator);
    const close = matchBrace(clean, open) orelse return out.toOwnedSlice(allocator);
    var i = open + 1;
    while (i < close) {
        if (content[i] != '"') {
            i += 1;
            continue;
        }
        var end_q = i + 1;
        while (end_q < close and content[end_q] != '"') {
            if (content[end_q] == '\\') end_q += 1;
            end_q += 1;
        }
        if (end_q >= close) break;
        const copy = try allocator.dupe(u8, content[i + 1 .. end_q]);
        out.append(allocator, copy) catch |err| {
            allocator.free(copy);
            return err;
        };
        i = end_q + 1;
    }
    return out.toOwnedSlice(allocator);
}

fn appendJsonString(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), s: []const u8) !void {
    try buf.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try buf.appendSlice(allocator, "\\\""),
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '\n' => try buf.appendSlice(allocator, "\\n"),
            '\r' => try buf.appendSlice(allocator, "\\r"),
            '\t' => try buf.appendSlice(allocator, "\\t"),
            else => {
                if (c < 0x20) {
                    const esc = try allocator.print("\\u00{x:0>2}", .{c});
                    defer allocator.free(esc);
                    try buf.appendSlice(allocator, esc);
                } else {
                    try buf.append(allocator, c);
                }
            },
        }
    }
    try buf.append(allocator, '"');
}

fn appendJsonStrings(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), items: []const []const u8) !void {
    try buf.append(allocator, '[');
    for (items, 0..) |item, idx| {
        if (idx > 0) try buf.append(allocator, ',');
        try appendJsonString(allocator, buf, item);
    }
    try buf.append(allocator, ']');
}

/// Render the module contract as compact JSON with stable field names.
pub fn renderJson(allocator: std.mem.Allocator, c: ModuleContract) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);

    try buf.appendSlice(allocator, "{\"name\":");
    try appendJsonString(allocator, &buf, c.name);
    try buf.appendSlice(allocator, ",\"stack\":");
    try appendJsonString(allocator, &buf, c.stack);
    try buf.appendSlice(allocator, ",\"public_files\":");
    try appendJsonStrings(allocator, &buf, c.public_files);
    try buf.appendSlice(allocator, ",\"dependencies\":");
    try appendJsonStrings(allocator, &buf, c.dependencies);
    try buf.appendSlice(allocator, ",\"public_functions\":[");
    for (c.functions, 0..) |f, idx| {
        if (idx > 0) try buf.append(allocator, ',');
        try buf.appendSlice(allocator, "{\"file\":");
        try appendJsonString(allocator, &buf, f.file);
        const line_s = try allocator.print(",\"line\":{d},\"signature\":", .{f.line});
        defer allocator.free(line_s);
        try buf.appendSlice(allocator, line_s);
        try appendJsonString(allocator, &buf, f.signature);
        if (f.container) |cn| {
            try buf.appendSlice(allocator, ",\"container\":");
            try appendJsonString(allocator, &buf, cn);
        }
        try buf.append(allocator, '}');
    }
    try buf.appendSlice(allocator, "],\"public_types\":");
    try appendJsonStrings(allocator, &buf, c.types);
    try buf.appendSlice(allocator, ",\"routes\":[");
    for (c.routes, 0..) |r, idx| {
        if (idx > 0) try buf.append(allocator, ',');
        try buf.appendSlice(allocator, "{\"method\":");
        try appendJsonString(allocator, &buf, r.method);
        try buf.appendSlice(allocator, ",\"path\":");
        try appendJsonString(allocator, &buf, r.path);
        try buf.appendSlice(allocator, ",\"handler\":");
        try appendJsonString(allocator, &buf, r.handler);
        try buf.appendSlice(allocator, ",\"auth\":");
        try appendJsonString(allocator, &buf, r.auth orelse "inherit");
        try buf.appendSlice(allocator, ",\"permission\":");
        if (r.permission) |p| {
            try appendJsonString(allocator, &buf, p);
        } else {
            try buf.appendSlice(allocator, "null");
        }
        try buf.append(allocator, '}');
    }
    try buf.appendSlice(allocator, "]}\n");
    return buf.toOwnedSlice(allocator);
}

fn appendPlainJoin(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, items: []const []const u8) !void {
    if (items.len == 0) {
        try buf.appendSlice(allocator, "-");
        return;
    }
    for (items, 0..) |item, idx| {
        if (idx > 0) try buf.appendSlice(allocator, ", ");
        try buf.appendSlice(allocator, item);
    }
}

/// Render the module contract as terse line-oriented plain text (no bodies,
/// private names or SQL strings). Much smaller than even the JSON summary.
pub fn renderCompact(allocator: std.mem.Allocator, c: ModuleContract) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);

    try buf.appendSlice(allocator, "module: ");
    try buf.appendSlice(allocator, c.name);
    try buf.appendSlice(allocator, " | stack: ");
    try buf.appendSlice(allocator, c.stack);
    try buf.appendSlice(allocator, " | deps: ");
    try appendPlainJoin(&buf, allocator, c.dependencies);
    try buf.append(allocator, '\n');

    try buf.appendSlice(allocator, "public_files: ");
    try appendPlainJoin(&buf, allocator, c.public_files);
    try buf.append(allocator, '\n');

    for (c.functions) |f| {
        const prefix = try allocator.print("{s}:{d}  ", .{ f.file, f.line });
        defer allocator.free(prefix);
        try buf.appendSlice(allocator, prefix);
        if (f.container) |cn| {
            try buf.appendSlice(allocator, cn);
            try buf.append(allocator, '.');
        }
        try buf.appendSlice(allocator, f.signature);
        try buf.append(allocator, '\n');
    }

    try buf.appendSlice(allocator, "public_types: ");
    try appendPlainJoin(&buf, allocator, c.types);
    try buf.append(allocator, '\n');

    for (c.routes) |r| {
        const route_head = try allocator.print("{s} {s} -> {s} (auth=", .{
            r.method,
            r.path,
            r.handler,
        });
        defer allocator.free(route_head);
        try buf.appendSlice(allocator, route_head);
        try buf.appendSlice(allocator, r.auth orelse "inherit");
        if (r.permission) |p| {
            try buf.appendSlice(allocator, ", permission=");
            try buf.appendSlice(allocator, p);
        }
        try buf.appendSlice(allocator, ")\n");
    }
    return buf.toOwnedSlice(allocator);
}

// ── Tests ──

test "extractPublicFunctions handles multi-line signatures, skips private fns and finds container" {
    const allocator = std.testing.allocator;
    const src =
        \\// pub fn fakeInComment() void {}
        \\const note = "pub fn fakeInString() void {}";
        \\fn privateHelper(x: u32) u32 { return x; }
        \\pub fn createUser(
        \\    allocator: std.mem.Allocator,
        \\    name: []const u8 // trailing comment
        \\) !UserDto {
        \\    _ = allocator;
        \\    return .{};
        \\}
        \\pub const UserService = struct {
        \\    pub fn findById(
        \\        self: *UserService,
        \\        id: i64
        \\    ) !?UserDto {
        \\        _ = self;
        \\        return null;
        \\    }
        \\    fn internalOnly() void {}
        \\};
        \\pub fn ping() void;
    ;
    const fns = try extractPublicFunctions(allocator, "service.zig", src);
    defer freeFunctions(allocator, fns);

    try std.testing.expectEqual(@as(usize, 3), fns.len);
    try std.testing.expectEqual(@as(usize, 4), fns[0].line);
    try std.testing.expect(fns[0].container == null);
    try std.testing.expect(std.mem.indexOf(u8, fns[0].signature, "pub fn createUser(allocator: std.mem.Allocator, name: []const u8) !UserDto") != null);
    try std.testing.expect(std.mem.indexOf(u8, fns[0].signature, "{") == null);

    try std.testing.expectEqualStrings("UserService", fns[1].container.?);
    try std.testing.expect(std.mem.indexOf(u8, fns[1].signature, "pub fn findById(self: *UserService, id: i64) !?UserDto") != null);
    try std.testing.expect(fns[2].container == null);
    try std.testing.expectEqualStrings("pub fn ping() void", fns[2].signature);
    try std.testing.expectEqualStrings("service.zig", fns[0].file);
}

test "extractPublicTypes filters value consts and lowercase names" {
    const allocator = std.testing.allocator;
    const src =
        \\pub const UserDto = struct { id: i64 };
        \\pub const Role = enum { admin, user };
        \\pub const IdOrUser = union(enum) { id: i64, user: UserDto };
        \\pub const info = .{ .name = "user" };
        \\pub const routes = [_]u8{1};
        \\const Hidden = struct { x: u8 };
        \\pub const lowercaseVal = struct { x: u8 };
    ;
    const types = try extractPublicTypes(allocator, src);
    defer freeStrings(allocator, types);
    try std.testing.expectEqual(@as(usize, 3), types.len);
    try std.testing.expectEqualStrings("UserDto", types[0]);
    try std.testing.expectEqualStrings("Role", types[1]);
    try std.testing.expectEqualStrings("IdOrUser", types[2]);
}

test "extractRoutes parses multi-line RouteSpec with meta auth permission and inherit default" {
    const allocator = std.testing.allocator;
    const src =
        \\pub const routes = [_]http.RouteSpec(State){
        \\    .{
        \\        .method = .GET,
        \\        .path = "users/{id}",
        \\        .handler = getUser,
        \\        .meta = .{
        \\            .auth = .jwt,
        \\            .permission = "user:read|user:admin",
        \\        },
        \\    },
        \\    .{ .method = .POST, .path = "users", .handler = createUser, .meta = .{ .auth = .public } },
        \\    .{ .method = .DELETE, .path = "users/{id}", .handler = deleteUser },
        \\};
        \\const other = .{ .method = .PUT };
    ;
    const routes = try extractRoutes(allocator, src);
    defer freeRoutes(allocator, routes);

    try std.testing.expectEqual(@as(usize, 3), routes.len);
    try std.testing.expectEqualStrings("GET", routes[0].method);
    try std.testing.expectEqualStrings("users/{id}", routes[0].path);
    try std.testing.expectEqualStrings("getUser", routes[0].handler);
    try std.testing.expectEqualStrings("jwt", routes[0].auth.?);
    try std.testing.expectEqualStrings("user:read|user:admin", routes[0].permission.?);

    try std.testing.expectEqualStrings("POST", routes[1].method);
    try std.testing.expectEqualStrings("public", routes[1].auth.?);
    try std.testing.expect(routes[1].permission == null);

    try std.testing.expectEqualStrings("DELETE", routes[2].method);
    try std.testing.expectEqualStrings("inherit", routes[2].auth.?);
}

test "extractDependencies reads string tuple" {
    const allocator = std.testing.allocator;
    const src = "pub const info = .{ .name = \"order\", .dependencies = &.{ \"user\", \"product\" } };\n";
    const deps = try extractDependencies(allocator, src);
    defer freeStrings(allocator, deps);
    try std.testing.expectEqual(@as(usize, 2), deps.len);
    try std.testing.expectEqualStrings("user", deps[0]);
    try std.testing.expectEqualStrings("product", deps[1]);
}

test "renderJson parses and renderCompact omit private implementation and bodies" {
    const allocator = std.testing.allocator;
    const src =
        \\pub fn getUser(id: i64) !UserDto {
        \\    const sql = "SELECT secret_column FROM user WHERE id = ?"; // SECRET_SQL_MARKER
        \\    _ = sql;
        \\    return .{};
        \\}
        \\fn secretPrivateImpl() void {}
        \\pub const UserDto = struct { id: i64 };
        \\pub const routes = [_]http.RouteSpec(State){
        \\    .{ .method = .GET, .path = "users/{id}", .handler = getUser, .meta = .{ .auth = .jwt, .permission = "user:read" } },
        \\};
    ;
    const fns = try extractPublicFunctions(allocator, "service.zig", src);
    defer freeFunctions(allocator, fns);
    const types = try extractPublicTypes(allocator, src);
    defer freeStrings(allocator, types);
    const routes = try extractRoutes(allocator, src);
    defer freeRoutes(allocator, routes);

    const pub_files = [_][]const u8{ "service.zig", "api.zig" };
    const deps = [_][]const u8{"auth"};
    const types_slice = [_][]const u8{types[0]};
    const c = ModuleContract{
        .name = "user",
        .stack = "sqlx",
        .public_files = &pub_files,
        .dependencies = &deps,
        .functions = fns,
        .types = &types_slice,
        .routes = routes,
    };

    const json = try renderJson(allocator, c);
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "SECRET_SQL_MARKER") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "SELECT secret_column") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "secretPrivateImpl") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "getUser") != null);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(std.json.Value.object, std.meta.activeTag(parsed.value));
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("user", root.get("name").?.string);
    try std.testing.expectEqual(@as(usize, 1), root.get("public_functions").?.array.items.len);
    const routes_arr = root.get("routes").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), routes_arr.len);
    try std.testing.expectEqualStrings("user:read", routes_arr[0].object.get("permission").?.string);

    const compact = try renderCompact(allocator, c);
    defer allocator.free(compact);
    try std.testing.expect(std.mem.indexOf(u8, compact, "module: user") != null);
    try std.testing.expect(std.mem.indexOf(u8, compact, "GET users/{id} -> getUser (auth=jwt, permission=user:read)") != null);
    try std.testing.expect(std.mem.indexOf(u8, compact, "SELECT secret_column") == null);
    try std.testing.expect(compact.len < src.len);
}

test "module contract extractors survive all allocation failures without leaks" {
    const S = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const src =
                \\pub const UserDto = struct { id: i64 };
                \\pub fn doWork(
                \\    a: u32,
                \\    b: u32,
                \\) !void {}
                \\pub const routes = [_]http.RouteSpec(State){
                \\    .{ .method = .GET, .path = "a/{id}", .handler = getA, .auth = .jwt },
                \\    .{ .path = "b", .method = .POST, .handler = postB, .meta = .{} },
                \\};
            ;
            const fns = try extractPublicFunctions(allocator, "service.zig", src);
            defer freeFunctions(allocator, fns);
            const types = try extractPublicTypes(allocator, src);
            defer freeStrings(allocator, types);
            const routes = try extractRoutes(allocator, src);
            defer freeRoutes(allocator, routes);
            const deps = try extractDependencies(allocator, ".dependencies = &.{ \"x\" }");
            defer freeStrings(allocator, deps);
            const files = [_][]const u8{"service.zig"};
            const tnames = [_][]const u8{types[0]};
            const c = ModuleContract{
                .name = "m",
                .stack = "sqlx",
                .public_files = &files,
                .dependencies = &.{},
                .functions = fns,
                .types = &tnames,
                .routes = routes,
            };
            const j = try renderJson(allocator, c);
            defer allocator.free(j);
            const k = try renderCompact(allocator, c);
            defer allocator.free(k);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, S.run, .{});
}
