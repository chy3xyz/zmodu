const std = @import("std");
const ApplicationModules = @import("./Module.zig").ApplicationModules;
const ModuleInfo = @import("./Module.zig").ModuleInfo;

fn appendJsonEscaped(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try buf.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try buf.appendSlice(allocator, "\\\""),
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '\n' => try buf.appendSlice(allocator, "\\n"),
            '\r' => try buf.appendSlice(allocator, "\\r"),
            '\t' => try buf.appendSlice(allocator, "\\t"),
            0x08 => try buf.appendSlice(allocator, "\\b"),
            0x0c => try buf.appendSlice(allocator, "\\f"),
            else => {
                if (c < 0x20) {
                    try buf.print(allocator, "\\u{x:0>4}", .{c});
                } else {
                    try buf.append(allocator, c);
                }
            },
        }
    }
    try buf.append(allocator, '"');
}

fn appendSanitizedSingleLine(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    for (s) |c| {
        if (c == '\r' or c == '\n' or c < 0x20) {
            try buf.append(allocator, ' ');
        } else {
            try buf.append(allocator, c);
        }
    }
}

fn appendPlantUmlToken(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    for (s) |c| {
        if (c == '\r' or c == '\n' or c == '[' or c == ']' or c == '{' or c == '}' or c < 0x20) {
            try buf.append(allocator, '_');
        } else {
            try buf.append(allocator, c);
        }
    }
}

fn appendMermaidId(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    if (s.len == 0) {
        try buf.append(allocator, '_');
        return;
    }
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '_') {
            try buf.append(allocator, c);
        } else {
            try buf.append(allocator, '_');
        }
    }
}

fn appendMermaidLabel(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try buf.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try buf.appendSlice(allocator, "&quot;"),
            '`' => try buf.appendSlice(allocator, "&#96;"),
            '\r', '\n' => try buf.append(allocator, ' '),
            else => {
                if (c < 0x20) {
                    try buf.append(allocator, ' ');
                } else {
                    try buf.append(allocator, c);
                }
            },
        }
    }
    try buf.append(allocator, '"');
}

pub fn generateDocs(modules: *ApplicationModules, path: []const u8, allocator: std.mem.Allocator, io: std.Io) !void {
    if (path.len == 0) return error.InvalidPath;

    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len > 0) {
            try std.Io.Dir.cwd().createDirPath(io, dir);
        }
    }

    var file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);

    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);

    try buf.appendSlice(allocator, "@startuml\n");
    try buf.appendSlice(allocator, "!theme plain\n\n");

    var iter = modules.modules.iterator();
    while (iter.next()) |entry| {
        const m = entry.value_ptr.*;
        try buf.appendSlice(allocator, "component [");
        try appendPlantUmlToken(&buf, allocator, m.name);
        try buf.appendSlice(allocator, "] {\n  ");
        try appendSanitizedSingleLine(&buf, allocator, m.desc);
        try buf.appendSlice(allocator, "\n}\n\n");

        for (m.deps) |d| {
            try appendPlantUmlToken(&buf, allocator, m.name);
            try buf.appendSlice(allocator, " --> ");
            try appendPlantUmlToken(&buf, allocator, d);
            try buf.append(allocator, '\n');
        }
    }

    try buf.appendSlice(allocator, "\n@enduml\n");
    try file.writeStreamingAll(io, buf.items);
}

pub fn generateJsonDocs(modules: *ApplicationModules, allocator: std.mem.Allocator) ![]const u8 {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);

    try buf.appendSlice(allocator, "{\n");
    try buf.appendSlice(allocator, "  \"modules\": [\n");

    var iter = modules.modules.iterator();
    var count: usize = 0;
    while (iter.next()) |entry| {
        const m = entry.value_ptr.*;
        if (count > 0) {
            try buf.appendSlice(allocator, ",\n");
        }
        try buf.appendSlice(allocator, "    {\n      \"name\": ");
        try appendJsonEscaped(&buf, allocator, m.name);
        try buf.appendSlice(allocator, ",\n      \"description\": ");
        try appendJsonEscaped(&buf, allocator, m.desc);
        try buf.appendSlice(allocator, ",\n      \"dependencies\": [");
        for (m.deps, 0..) |d, i| {
            if (i > 0) try buf.appendSlice(allocator, ", ");
            try appendJsonEscaped(&buf, allocator, d);
        }
        try buf.appendSlice(allocator, "]\n    }");
        count += 1;
    }

    try buf.appendSlice(allocator, "\n  ]\n");
    try buf.appendSlice(allocator, "}\n");

    return buf.toOwnedSlice(allocator);
}

pub fn generateMarkdownDocs(modules: *ApplicationModules, allocator: std.mem.Allocator) ![]const u8 {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);

    try buf.appendSlice(allocator, "# Module Documentation\n\n");
    try buf.appendSlice(allocator, "## Module Dependency Graph\n\n");
    try buf.appendSlice(allocator, "```mermaid\n");
    try buf.appendSlice(allocator, "graph TD\n");

    var iter = modules.modules.iterator();
    while (iter.next()) |entry| {
        const m = entry.value_ptr.*;
        if (m.deps.len == 0) {
            try buf.appendSlice(allocator, "    ");
            try appendMermaidId(&buf, allocator, m.name);
            try buf.append(allocator, '[');
            try appendMermaidLabel(&buf, allocator, m.name);
            try buf.appendSlice(allocator, "]\n");
        } else {
            for (m.deps) |d| {
                try buf.appendSlice(allocator, "    ");
                try appendMermaidId(&buf, allocator, m.name);
                try buf.append(allocator, '[');
                try appendMermaidLabel(&buf, allocator, m.name);
                try buf.appendSlice(allocator, "] --> ");
                try appendMermaidId(&buf, allocator, d);
                try buf.append(allocator, '\n');
            }
        }
    }

    try buf.appendSlice(allocator, "```\n\n");
    try buf.appendSlice(allocator, "## Module Details\n\n");

    iter = modules.modules.iterator();
    while (iter.next()) |entry| {
        const m = entry.value_ptr.*;
        try buf.appendSlice(allocator, "### ");
        try appendSanitizedSingleLine(&buf, allocator, m.name);
        try buf.appendSlice(allocator, "\n\n");
        try buf.print(allocator, "{s}\n\n", .{m.desc});
        try buf.appendSlice(allocator, "**Dependencies:** ");
        if (m.deps.len == 0) {
            try buf.appendSlice(allocator, "None\n\n");
        } else {
            for (m.deps) |d| {
                try appendSanitizedSingleLine(&buf, allocator, d);
                try buf.append(allocator, ' ');
            }
            try buf.appendSlice(allocator, "\n\n");
        }
    }

    return buf.toOwnedSlice(allocator);
}

test "generateJsonDocs" {
    const allocator = std.testing.allocator;
    var modules = ApplicationModules.init(allocator);
    defer modules.deinit();

    try modules.register(ModuleInfo.init("order", "Order module", &.{"inventory"}));
    try modules.register(ModuleInfo.init("inventory", "Inventory module", &.{}));

    const json = try generateJsonDocs(&modules, allocator);
    defer allocator.free(json);

    try std.testing.expect(std.mem.containsAtLeast(u8, json, 1, "\"name\": \"order\""));
    try std.testing.expect(std.mem.containsAtLeast(u8, json, 1, "\"name\": \"inventory\""));
    try std.testing.expect(std.mem.containsAtLeast(u8, json, 1, "\"dependencies\": [\"inventory\"]"));
}

test "generateMarkdownDocs" {
    const allocator = std.testing.allocator;
    var modules = ApplicationModules.init(allocator);
    defer modules.deinit();

    try modules.register(ModuleInfo.init("user", "User module", &.{}));

    const md = try generateMarkdownDocs(&modules, allocator);
    defer allocator.free(md);

    try std.testing.expect(std.mem.containsAtLeast(u8, md, 1, "# Module Documentation"));
    try std.testing.expect(std.mem.containsAtLeast(u8, md, 1, "### user"));
}

test "generateJsonDocs escapes quotes backslashes and control characters" {
    const allocator = std.testing.allocator;
    var modules = ApplicationModules.init(allocator);
    defer modules.deinit();

    try modules.register(ModuleInfo.init(
        "auth\"mod",
        "Line1\nLine2\t\"quoted\"\\path\x01",
        &.{"dep\"1\\x"},
    ));

    const json = try generateJsonDocs(&modules, allocator);
    defer allocator.free(json);

    // Must parse as valid JSON without injection or syntax corruption.
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();

    const mods = parsed.value.object.get("modules").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), mods.len);
    try std.testing.expectEqualStrings("auth\"mod", mods[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("Line1\nLine2\t\"quoted\"\\path\x01", mods[0].object.get("description").?.string);
    try std.testing.expectEqualStrings("dep\"1\\x", mods[0].object.get("dependencies").?.array.items[0].string);
}

test "generateMarkdownDocs emits valid Mermaid edges and neutralizes fence breakout" {
    const allocator = std.testing.allocator;
    var modules = ApplicationModules.init(allocator);
    defer modules.deinit();

    try modules.register(ModuleInfo.init("leaf", "No deps", &.{}));
    try modules.register(ModuleInfo.init("evil\n```\n# injected", "Desc", &.{"leaf"}));

    const md = try generateMarkdownDocs(&modules, allocator);
    defer allocator.free(md);

    // Leaf module must not have a dangling arrow.
    try std.testing.expect(std.mem.indexOf(u8, md, "leaf[\"leaf\"] -->") == null);
    try std.testing.expect(std.mem.indexOf(u8, md, "leaf[\"leaf\"]\n") != null);
    // Mermaid block must stay closed exactly once (opening + closing = 2 occurrences of ```).
    const details_idx = std.mem.indexOf(u8, md, "## Module Details").?;
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, md[0..details_idx], "```"));
    // Heading must not allow newline-injected Markdown headings.
    try std.testing.expect(std.mem.indexOf(u8, md, "\n# injected") == null);
    try std.testing.expect(std.mem.indexOf(u8, md, "--> leaf\n") != null);
}
