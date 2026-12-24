const std = @import("std");

/// Insert an owned copy of `key` and `val`, freeing any previous entry for `key`
/// so duplicate config keys never leak memory and OOM leaves no stranded buffers.
fn putOwned(allocator: std.mem.Allocator, map: *std.StringHashMap([]const u8), key: []const u8, val: []const u8) !void {
    const key_copy = try allocator.dupe(u8, key);
    errdefer allocator.free(key_copy);
    const val_copy = try allocator.dupe(u8, val);
    errdefer allocator.free(val_copy);
    if (map.fetchRemove(key)) |old| {
        allocator.free(old.key);
        allocator.free(old.value);
    }
    try map.put(key_copy, val_copy);
}

/// Lightweight YAML parser for basic configuration files
/// Supports: key-value pairs, nested objects (2 levels), arrays of strings, comments
pub const YamlParser = struct {
    const Self = @This();

    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{ .allocator = allocator };
    }

    /// Parse YAML file into a flat key-value map
    /// Nested keys are flattened with dots (e.g., server.port -> "server.port")
    pub fn parseFile(self: *Self, path: []const u8) !std.StringHashMap([]const u8) {
        // Zig 0.17: reading a whole file goes through Io-aware `Dir.readFileAlloc`.
        const io = std.Io.Threaded.global_single_threaded.io();
        const content = try std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, std.Io.Limit.limited(1024 * 1024));
        defer self.allocator.free(content);

        return try self.parse(content);
    }

    pub fn parse(self: *Self, content: []const u8) !std.StringHashMap([]const u8) {
        var result = std.StringHashMap([]const u8).init(self.allocator);
        errdefer {
            var iter = result.iterator();
            while (iter.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
                self.allocator.free(entry.value_ptr.*);
            }
            result.deinit();
        }

        var lines = std.mem.splitSequence(u8, content, "\n");
        var current_section: ?[]const u8 = null;
        var array_key: ?[]const u8 = null;
        var array_buffer: std.array_list.Managed(u8) = std.array_list.Managed(u8).init(self.allocator);
        defer {
            if (current_section) |s| self.allocator.free(s);
            if (array_key) |k| self.allocator.free(k);
            array_buffer.deinit();
        }

        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");

            // Skip empty lines and comments
            if (line.len == 0 or line[0] == '#') continue;

            // Section header
            if (line[0] == '[' and line[line.len - 1] == ']') {
                // Flush any pending array before switching sections.
                if (array_key) |k| {
                    if (array_buffer.items.len > 0) {
                        try putOwned(self.allocator, &result, k, array_buffer.items);
                        array_buffer.clearRetainingCapacity();
                    }
                    self.allocator.free(k);
                    array_key = null;
                }
                const next_section = try self.allocator.dupe(u8, line[1 .. line.len - 1]);
                if (current_section) |s| self.allocator.free(s);
                current_section = next_section;
                continue;
            }

            // Array items (lines starting with -)
            if (std.mem.startsWith(u8, line, "- ")) {
                const item = std.mem.trim(u8, line[2..], " \t\"'");
                if (array_buffer.items.len > 0) {
                    try array_buffer.append(',');
                }
                try array_buffer.appendSlice(item);
                continue;
            }

            // If we were building an array and now hit a key-value, save the array first
            if (array_key) |k| {
                if (array_buffer.items.len > 0) {
                    try putOwned(self.allocator, &result, k, array_buffer.items);
                    array_buffer.clearRetainingCapacity();
                }
                self.allocator.free(k);
                array_key = null;
            }

            // Key-value pair
            if (std.mem.indexOf(u8, line, ":")) |colon_idx| {
                const key = std.mem.trim(u8, line[0..colon_idx], " \t");
                const raw_value = std.mem.trim(u8, line[colon_idx + 1 ..], " \t");
                const value = stripQuotes(raw_value);

                const full_key = if (current_section) |section|
                    try self.allocator.print("{s}.{s}", .{ section, key })
                else
                    try self.allocator.dupe(u8, key);
                defer self.allocator.free(full_key);

                // Check if value is empty (might be array start)
                if (value.len == 0) {
                    const next_array_key = try self.allocator.dupe(u8, full_key);
                    if (array_key) |k| self.allocator.free(k);
                    array_key = next_array_key;
                    continue;
                }

                try putOwned(self.allocator, &result, full_key, value);
            }
        }

        // Flush remaining array
        if (array_key) |k| {
            if (array_buffer.items.len > 0) {
                try putOwned(self.allocator, &result, k, array_buffer.items);
            }
        }

        return result;
    }

    fn stripQuotes(value: []const u8) []const u8 {
        if (value.len >= 2 and ((value[0] == '"' and value[value.len - 1] == '"') or
            (value[0] == '\'' and value[value.len - 1] == '\'')))
        {
            return value[1 .. value.len - 1];
        }
        return value;
    }

    pub fn deinitMap(self: *Self, map: *std.StringHashMap([]const u8)) void {
        var iter = map.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        map.deinit();
    }
};

/// Lightweight TOML parser for basic configuration files
/// Supports: key-value pairs, [sections], arrays of strings, comments
pub const TomlParser = struct {
    const Self = @This();

    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{ .allocator = allocator };
    }

    pub fn parseFile(self: *Self, path: []const u8) !std.StringHashMap([]const u8) {
        // Zig 0.17: reading a whole file goes through Io-aware `Dir.readFileAlloc`.
        const io = std.Io.Threaded.global_single_threaded.io();
        const content = try std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, std.Io.Limit.limited(1024 * 1024));
        defer self.allocator.free(content);

        return try self.parse(content);
    }

    pub fn parse(self: *Self, content: []const u8) !std.StringHashMap([]const u8) {
        var result = std.StringHashMap([]const u8).init(self.allocator);
        errdefer {
            var iter = result.iterator();
            while (iter.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
                self.allocator.free(entry.value_ptr.*);
            }
            result.deinit();
        }

        var lines = std.mem.splitSequence(u8, content, "\n");
        var current_section: ?[]const u8 = null;
        var array_key: ?[]const u8 = null;
        var array_buffer: std.array_list.Managed(u8) = std.array_list.Managed(u8).init(self.allocator);
        defer {
            if (current_section) |s| self.allocator.free(s);
            if (array_key) |k| self.allocator.free(k);
            array_buffer.deinit();
        }

        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");

            if (line.len == 0 or line[0] == '#') continue;

            // Section header
            if (line[0] == '[' and line[line.len - 1] == ']') {
                if (array_key) |k| {
                    if (array_buffer.items.len > 0) {
                        try putOwned(self.allocator, &result, k, array_buffer.items);
                        array_buffer.clearRetainingCapacity();
                    }
                    self.allocator.free(k);
                    array_key = null;
                }
                const next_section = try self.allocator.dupe(u8, line[1 .. line.len - 1]);
                if (current_section) |s| self.allocator.free(s);
                current_section = next_section;
                continue;
            }

            // Array items in TOML multi-line arrays
            if (array_key) |k| {
                const trimmed = std.mem.trim(u8, line, " \t,");
                if (trimmed.len == 0) continue;
                if (trimmed[0] == ']') {
                    if (array_buffer.items.len > 0) {
                        try putOwned(self.allocator, &result, k, array_buffer.items);
                        array_buffer.clearRetainingCapacity();
                    }
                    self.allocator.free(k);
                    array_key = null;
                    continue;
                }
                const item = stripQuotes(std.mem.trim(u8, trimmed, " \t,\"'"));
                if (array_buffer.items.len > 0) {
                    try array_buffer.append(',');
                }
                try array_buffer.appendSlice(item);
                continue;
            }

            // Key-value pair
            if (std.mem.indexOf(u8, line, "=")) |eq_idx| {
                const key = std.mem.trim(u8, line[0..eq_idx], " \t");
                const raw_value = std.mem.trim(u8, line[eq_idx + 1 ..], " \t");

                const full_key = if (current_section) |section|
                    try self.allocator.print("{s}.{s}", .{ section, key })
                else
                    try self.allocator.dupe(u8, key);
                defer self.allocator.free(full_key);

                // Array start
                if (raw_value.len > 0 and raw_value[0] == '[') {
                    if (raw_value[raw_value.len - 1] == ']') {
                        // Single-line array
                        const inner = std.mem.trim(u8, raw_value[1 .. raw_value.len - 1], " \t");
                        try putOwned(self.allocator, &result, full_key, inner);
                    } else {
                        // Multi-line array start
                        const next_array_key = try self.allocator.dupe(u8, full_key);
                        if (array_key) |k| self.allocator.free(k);
                        array_key = next_array_key;
                        const first_item = stripQuotes(std.mem.trim(u8, raw_value[1..], " \t,\"'"));
                        if (first_item.len > 0) {
                            try array_buffer.appendSlice(first_item);
                        }
                    }
                    continue;
                }

                const value = stripQuotes(raw_value);
                try putOwned(self.allocator, &result, full_key, value);
            }
        }

        return result;
    }

    fn stripQuotes(value: []const u8) []const u8 {
        if (value.len >= 2 and ((value[0] == '"' and value[value.len - 1] == '"') or
            (value[0] == '\'' and value[value.len - 1] == '\'')))
        {
            return value[1 .. value.len - 1];
        }
        return value;
    }

    pub fn deinitMap(self: *Self, map: *std.StringHashMap([]const u8)) void {
        var iter = map.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        map.deinit();
    }
};

// ========================================
// Tests
// ========================================

test "YamlParser basic key-value" {
    const allocator = std.testing.allocator;
    var parser = YamlParser.init(allocator);

    const yaml =
        \\name: "zmodu"
        \\version: "0.2.0"
        \\port: 8080
    ;

    var map = try parser.parse(yaml);
    defer parser.deinitMap(&map);

    try std.testing.expectEqualStrings("zmodu", map.get("name").?);
    try std.testing.expectEqualStrings("0.2.0", map.get("version").?);
    try std.testing.expectEqualStrings("8080", map.get("port").?);
}

test "YamlParser sections" {
    const allocator = std.testing.allocator;
    var parser = YamlParser.init(allocator);

    const yaml =
        \\[server]
        \\host: "0.0.0.0"
        \\port: 3000
        \\
        \\[database]
        \\url: "postgres://localhost"
    ;

    var map = try parser.parse(yaml);
    defer parser.deinitMap(&map);

    try std.testing.expectEqualStrings("0.0.0.0", map.get("server.host").?);
    try std.testing.expectEqualStrings("3000", map.get("server.port").?);
    try std.testing.expectEqualStrings("postgres://localhost", map.get("database.url").?);
}

test "YamlParser arrays" {
    const allocator = std.testing.allocator;
    var parser = YamlParser.init(allocator);

    const yaml =
        \\features:
        \\  - hot_reload
        \\  - websockets
        \\  - clustering
    ;

    var map = try parser.parse(yaml);
    defer parser.deinitMap(&map);

    try std.testing.expectEqualStrings("hot_reload,websockets,clustering", map.get("features").?);
}

test "TomlParser basic key-value" {
    const allocator = std.testing.allocator;
    var parser = TomlParser.init(allocator);

    const toml =
        \\name = "zmodu"
        \\version = "0.2.0"
        \\port = 8080
    ;

    var map = try parser.parse(toml);
    defer parser.deinitMap(&map);

    try std.testing.expectEqualStrings("zmodu", map.get("name").?);
    try std.testing.expectEqualStrings("0.2.0", map.get("version").?);
    try std.testing.expectEqualStrings("8080", map.get("port").?);
}

test "TomlParser sections and arrays" {
    const allocator = std.testing.allocator;
    var parser = TomlParser.init(allocator);

    const toml =
        \\[server]
        \\host = "0.0.0.0"
        \\port = 3000
        \\
        \\features = ["hot_reload", "websockets"]
    ;

    var map = try parser.parse(toml);
    defer parser.deinitMap(&map);

    try std.testing.expectEqualStrings("0.0.0.0", map.get("server.host").?);
    try std.testing.expectEqualStrings("3000", map.get("server.port").?);
    try std.testing.expectEqualStrings("\"hot_reload\", \"websockets\"", map.get("server.features").?);
}

test "YamlParser.parseFile reads a YAML file end to end" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const path = "zmodu_yaml_parsefile_test.yaml";

    {
        const file = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, "server.port: 8080\nserver.host: 127.0.0.1\n");
    }
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    var parser = YamlParser.init(allocator);
    var map = try parser.parseFile(path);
    defer {
        var it = map.iterator();
        while (it.next()) |e| {
            allocator.free(e.key_ptr.*);
            allocator.free(e.value_ptr.*);
        }
        map.deinit();
    }
    try std.testing.expectEqualStrings("8080", map.get("server.port").?);
    try std.testing.expectEqualStrings("127.0.0.1", map.get("server.host").?);
}

test "YamlParser and TomlParser duplicate keys and section transitions leak nothing" {
    const allocator = std.testing.allocator;

    var yp = YamlParser.init(allocator);
    var ym = try yp.parse(
        \\a: 1
        \\a: 2
        \\items:
        \\  - x
        \\  - y
        \\[next]
        \\k: v
    );
    defer yp.deinitMap(&ym);
    try std.testing.expectEqualStrings("2", ym.get("a").?);
    try std.testing.expectEqualStrings("x,y", ym.get("items").?);
    try std.testing.expectEqualStrings("v", ym.get("next.k").?);

    var tp = TomlParser.init(allocator);
    var tm = try tp.parse(
        \\a = "1"
        \\a = "2"
        \\[s]
        \\a = "3"
        \\a = "4"
    );
    defer tp.deinitMap(&tm);
    try std.testing.expectEqualStrings("2", tm.get("a").?);
    try std.testing.expectEqualStrings("4", tm.get("s.a").?);
}
