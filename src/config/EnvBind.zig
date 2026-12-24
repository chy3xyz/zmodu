//! Generic env / flat-map bind helpers for 1.0 AppSettings stack.
//! Exported as `zmodu.env_bind` — complements `AppSettings` (concrete sections)
//! when apps need `${VAR}` expansion, `.env` files, profile overlays, or
//! reflecting a small struct from a string map.
//!
//! See `docs/guide/APP_CONFIG.md` §7.

const std = @import("std");

pub const EnvMap = std.process.Environ.Map;

/// Expand `${NAME}` / `$NAME` using `lookup`. Unknown vars → empty string.
/// Caller owns returned slice.
pub fn expandVars(
    allocator: std.mem.Allocator,
    input: []const u8,
    lookup: anytype,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '$') {
            if (i + 1 < input.len and input[i + 1] == '{') {
                const start = i + 2;
                const end = std.mem.indexOfScalarPos(u8, input, start, '}') orelse {
                    try out.append(allocator, input[i]);
                    i += 1;
                    continue;
                };
                const name = input[start..end];
                if (lookup.get(name)) |v| try out.appendSlice(allocator, v);
                i = end + 1;
                continue;
            }
            if (i + 1 < input.len and isIdentStart(input[i + 1])) {
                var j = i + 1;
                while (j < input.len and isIdentCont(input[j])) : (j += 1) {}
                const name = input[i + 1 .. j];
                if (lookup.get(name)) |v| try out.appendSlice(allocator, v);
                i = j;
                continue;
            }
        }
        try out.append(allocator, input[i]);
        i += 1;
    }
    return try out.toOwnedSlice(allocator);
}

fn isIdentStart(c: u8) bool {
    return (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or c == '_';
}

fn isIdentCont(c: u8) bool {
    return isIdentStart(c) or (c >= '0' and c <= '9');
}

/// Parse dotenv content into owned map (keys/values duplicated).
/// Lines: `KEY=VALUE`, optional `export `, `#` comments, blank skipped.
/// Values may be single/double quoted; unquoted trim whitespace.
pub fn parseDotEnv(allocator: std.mem.Allocator, content: []const u8) !std.StringHashMap([]const u8) {
    var map = std.StringHashMap([]const u8).init(allocator);
    errdefer freeStringMap(allocator, &map);
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "export ")) {
            line = std.mem.trim(u8, line["export ".len..], " \t");
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        if (key.len == 0) continue;
        var val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (val.len >= 2 and ((val[0] == '"' and val[val.len - 1] == '"') or (val[0] == '\'' and val[val.len - 1] == '\''))) {
            val = val[1 .. val.len - 1];
        }
        const k = try allocator.dupe(u8, key);
        errdefer allocator.free(k);
        const v = try allocator.dupe(u8, val);
        errdefer allocator.free(v);
        const gop = try map.getOrPut(k);
        if (gop.found_existing) {
            allocator.free(k);
            allocator.free(gop.value_ptr.*);
            gop.value_ptr.* = v;
        } else {
            gop.value_ptr.* = v;
        }
    }
    return map;
}

pub fn freeStringMap(allocator: std.mem.Allocator, map: *std.StringHashMap([]const u8)) void {
    var it = map.iterator();
    while (it.next()) |e| {
        allocator.free(e.key_ptr.*);
        allocator.free(e.value_ptr.*);
    }
    map.deinit();
}

/// Load a `.env` file (missing → empty map).
pub fn loadDotEnvFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !std.StringHashMap([]const u8) {
    const content = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch |err| {
        if (err == error.FileNotFound) return std.StringHashMap([]const u8).init(allocator);
        return err;
    };
    defer allocator.free(content);
    return parseDotEnv(allocator, content);
}

/// Merge `overlay` into `env` map (does not free previous env values — caller
/// owns `overlay` entries separately). Only inserts keys not already present
/// when `prefer_existing` is true (typical: process env wins over `.env`).
pub fn mergeIntoEnvMap(
    env: *EnvMap,
    overlay: *const std.StringHashMap([]const u8),
    prefer_existing: bool,
) !void {
    var it = overlay.iterator();
    while (it.next()) |e| {
        if (prefer_existing and env.get(e.key_ptr.*) != null) continue;
        try env.put(e.key_ptr.*, e.value_ptr.*);
    }
}

/// `APP_PROFILE` / `ZMODU_PROFILE` (non-empty) — used to pick `config.<profile>.toml`.
pub fn loadProfileName(env: *const EnvMap) []const u8 {
    if (env.get("APP_PROFILE")) |p| {
        if (p.len > 0) return p;
    }
    if (env.get("ZMODU_PROFILE")) |p| {
        if (p.len > 0) return p;
    }
    return "";
}

/// Bind a flat string map into a struct of `[]const u8` / integers / bools.
/// Field name uppercased becomes the key (`http_port` → `HTTP_PORT`).
/// String fields borrow from the map (no dupe).
pub fn bindFromMap(comptime T: type, map: anytype) T {
    var out: T = undefined;
    const s = @typeInfo(T).@"struct";
    inline for (s.field_names, s.field_types, s.field_attrs) |fname, FT, attrs| {
        const key = comptime fieldEnvKey(fname);
        const raw: ?[]const u8 = map.get(key);
        const default_val: ?FT = attrs.defaultValue(FT);
        @field(out, fname) = convertField(FT, raw, default_val);
    }
    return out;
}

/// Bind dotted JSON-flat keys into nested structs (`http.max_connections` →
/// `.{ .http = .{ .max_connections = … } }`). Leaf types: `[]const u8` / int / bool.
/// Nested structs recurse; string leaves borrow from the map.
pub fn bindFromFlat(comptime T: type, map: anytype) T {
    return bindFromFlatPrefixed(T, map, "");
}

fn bindFromFlatPrefixed(comptime T: type, map: anytype, comptime prefix: []const u8) T {
    var out: T = undefined;
    const s = @typeInfo(T).@"struct";
    inline for (s.field_names, s.field_types, s.field_attrs) |fname, FT, attrs| {
        const key = comptime if (prefix.len == 0) fname else prefix ++ "." ++ fname;
        const ti = @typeInfo(FT);
        if (ti == .@"struct") {
            @field(out, fname) = bindFromFlatPrefixed(FT, map, key);
        } else {
            const raw: ?[]const u8 = map.get(key);
            const default_val: ?FT = attrs.defaultValue(FT);
            @field(out, fname) = convertField(FT, raw, default_val);
        }
    }
    return out;
}

fn fieldEnvKey(comptime name: []const u8) []const u8 {
    comptime {
        var buf: [name.len]u8 = undefined;
        for (name, 0..) |c, i| {
            buf[i] = if (c >= 'a' and c <= 'z') c - ('a' - 'A') else c;
        }
        const frozen = buf;
        return &frozen;
    }
}

fn convertField(comptime FT: type, raw: ?[]const u8, default_val: ?FT) FT {
    if (FT == []const u8) {
        if (raw) |r| return r;
        return default_val orelse "";
    }
    if (FT == bool) {
        if (raw) |r| {
            if (std.mem.eql(u8, r, "1") or
                std.ascii.eqlIgnoreCase(r, "true") or
                std.ascii.eqlIgnoreCase(r, "yes") or
                std.ascii.eqlIgnoreCase(r, "on"))
                return true;
            if (std.mem.eql(u8, r, "0") or
                std.ascii.eqlIgnoreCase(r, "false") or
                std.ascii.eqlIgnoreCase(r, "no") or
                std.ascii.eqlIgnoreCase(r, "off"))
                return false;
        }
        return default_val orelse false;
    }
    if (@typeInfo(FT) == .int) {
        if (raw) |r| {
            if (r.len > 0) return std.fmt.parseInt(FT, r, 10) catch (default_val orelse 0);
        }
        return default_val orelse 0;
    }
    @compileError("env_bind.bindFromMap: unsupported field type " ++ @typeName(FT));
}

test "expandVars braced and bare" {
    const allocator = std.testing.allocator;
    var map = std.StringHashMap([]const u8).init(allocator);
    defer map.deinit();
    try map.put("HOST", "db.local");
    try map.put("PORT", "5432");
    const a = try expandVars(allocator, "postgres://${HOST}:${PORT}/app", map);
    defer allocator.free(a);
    try std.testing.expectEqualStrings("postgres://db.local:5432/app", a);
    const b = try expandVars(allocator, "x-$PORT-y", map);
    defer allocator.free(b);
    try std.testing.expectEqualStrings("x-5432-y", b);
}

test "parseDotEnv basic" {
    const allocator = std.testing.allocator;
    var m = try parseDotEnv(allocator,
        \\# comment
        \\export FOO=bar
        \\BAZ="qux quux"
        \\EMPTY=
    );
    defer freeStringMap(allocator, &m);
    try std.testing.expectEqualStrings("bar", m.get("FOO").?);
    try std.testing.expectEqualStrings("qux quux", m.get("BAZ").?);
    try std.testing.expectEqualStrings("", m.get("EMPTY").?);
}

test "bindFromMap ints and strings" {
    const S = struct {
        http_port: u16 = 8080,
        jwt_secret: []const u8 = "x",
        enabled: bool = false,
    };
    var map = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer map.deinit();
    try map.put("HTTP_PORT", "9090");
    try map.put("JWT_SECRET", "s");
    try map.put("ENABLED", "true");
    const s = bindFromMap(S, map);
    try std.testing.expect(s.http_port == 9090);
    try std.testing.expectEqualStrings("s", s.jwt_secret);
    try std.testing.expect(s.enabled);
}

test "bindFromFlat nested dotted keys" {
    const S = struct {
        http: struct {
            max_connections: usize = 100,
            port: u16 = 8080,
        } = .{},
        cache: struct {
            prefix: []const u8 = "",
        } = .{},
    };
    var map = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer map.deinit();
    try map.put("http.max_connections", "512");
    try map.put("http.port", "9090");
    try map.put("cache.prefix", "app:");
    const s = bindFromFlat(S, map);
    try std.testing.expect(s.http.max_connections == 512);
    try std.testing.expect(s.http.port == 9090);
    try std.testing.expectEqualStrings("app:", s.cache.prefix);
}

test "loadProfileName" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectEqualStrings("", loadProfileName(&env));
    try env.put("APP_PROFILE", "prod");
    try std.testing.expectEqualStrings("prod", loadProfileName(&env));
}

test "bindFromMap parses case-insensitive boolean strings" {
    const S = struct {
        a: bool = false,
        b: bool = true,
        c: bool = false,
        d: bool = true,
    };
    var map = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer map.deinit();
    try map.put("A", "TRUE");
    try map.put("B", "False");
    try map.put("C", "YES");
    try map.put("D", "OFF");
    const s = bindFromMap(S, map);
    try std.testing.expect(s.a);
    try std.testing.expect(!s.b);
    try std.testing.expect(s.c);
    try std.testing.expect(!s.d);
}
