//! Skill registry export: renders a `SkillRegistry` as a compact skills
//! catalog JSON (machine-readable, for CLIs / docs) or as an OpenAPI 3.0
//! document (every skill becomes a `POST /skills/{name}` operation, with the
//! request body schema derived from the tool parameters). Serve the OpenAPI
//! doc from an app endpoint or feed the catalog to `zmodu ai openapi`.

const std = @import("std");
const skill = @import("skill.zig");
const SkillRegistry = skill.SkillRegistry;
const putJsonField = skill.putJsonField;

pub const OpenApiOpts = struct {
    title: []const u8 = "AI Skills",
    version: []const u8 = "1.0.0",
    /// Path prefix applied to every operation (default: `/skills`).
    base_path: []const u8 = "/skills",
    /// When set (e.g. "BearerAuth"), the document declares an HTTP bearer
    /// security scheme and every operation requires it.
    security_scheme: ?[]const u8 = null,
};

/// Compact catalog: `{"skills":[{name, description, parameters:[{name,type,description,required}]}]}`.
pub fn toSkillsJson(registry: *SkillRegistry, allocator: std.mem.Allocator) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var skills = std.json.Array.init(a);
    var names = std.ArrayList([]const u8).empty;
    defer names.deinit(a);
    try collectNames(registry, a, &names);
    for (names.items) |name| {
        const tool = registry.get(name) orelse continue;
        var s = std.json.ObjectMap{};
        try putString(&s, a, "name", tool.name);
        try putString(&s, a, "description", tool.description);
        var params = std.json.Array.init(a);
        for (tool.parameters) |p| {
            var po = std.json.ObjectMap{};
            try putString(&po, a, "name", p.name);
            try putString(&po, a, "type", @tagName(p.type));
            try putString(&po, a, "description", p.description);
            try po.put(a, "required", .{ .bool = p.required });
            try params.append(.{ .object = po });
        }
        try s.put(a, "parameters", .{ .array = params });
        try skills.append(.{ .object = s });
    }
    var doc = std.json.ObjectMap{};
    try doc.put(a, "skills", .{ .array = skills });
    const out_value: std.json.Value = .{ .object = doc };
    return try std.json.Stringify.valueAlloc(allocator, out_value, .{});
}

/// OpenAPI 3.0.3 document: one `POST {base_path}/{name}` operation per skill.
pub fn toOpenApi(registry: *SkillRegistry, allocator: std.mem.Allocator, opts: OpenApiOpts) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var doc = std.json.ObjectMap{};
    try putString(&doc, a, "openapi", "3.0.3");
    var info = std.json.ObjectMap{};
    try putString(&info, a, "title", opts.title);
    try putString(&info, a, "version", opts.version);
    try doc.put(a, "info", .{ .object = info });

    if (opts.security_scheme) |scheme_name| {
        var http_scheme = std.json.ObjectMap{};
        try putString(&http_scheme, a, "type", "http");
        try putString(&http_scheme, a, "scheme", "bearer");
        var schemes = std.json.ObjectMap{};
        const scheme_key = try a.dupe(u8, scheme_name);
        try schemes.put(a, scheme_key, .{ .object = http_scheme });
        var components = std.json.ObjectMap{};
        try components.put(a, "securitySchemes", .{ .object = schemes });
        try doc.put(a, "components", .{ .object = components });
    }
    var paths = std.json.ObjectMap{};
    const base_path = std.mem.trimEnd(u8, opts.base_path, "/");

    var names = std.ArrayList([]const u8).empty;
    defer names.deinit(a);
    try collectNames(registry, a, &names);
    for (names.items) |name| {
        const tool = registry.get(name) orelse continue;
        var op = std.json.ObjectMap{};
        try putString(&op, a, "summary", tool.description);
        try putString(&op, a, "operationId", tool.name);

        var props = std.json.ObjectMap{};
        var required = std.json.Array.init(a);
        for (tool.parameters) |p| {
            var ps = std.json.ObjectMap{};
            try putString(&ps, a, "type", jsonType(p.type));
            try putString(&ps, a, "description", p.description);
            const param_key = try a.dupe(u8, p.name);
            try props.put(a, param_key, .{ .object = ps });
            if (p.required) {
                const req_name = try a.dupe(u8, p.name);
                try required.append(.{ .string = req_name });
            }
        }
        var schema = std.json.ObjectMap{};
        try putString(&schema, a, "type", "object");
        try schema.put(a, "properties", .{ .object = props });
        try schema.put(a, "required", .{ .array = required });

        var media = std.json.ObjectMap{};
        try media.put(a, "schema", .{ .object = schema });
        var content = std.json.ObjectMap{};
        try content.put(a, "application/json", .{ .object = media });
        var request_body = std.json.ObjectMap{};
        try request_body.put(a, "required", .{ .bool = true });
        try request_body.put(a, "content", .{ .object = content });
        try op.put(a, "requestBody", .{ .object = request_body });

        var ok_schema = std.json.ObjectMap{};
        try putString(&ok_schema, a, "type", "object");
        var ok_media = std.json.ObjectMap{};
        try ok_media.put(a, "schema", .{ .object = ok_schema });
        var ok_content = std.json.ObjectMap{};
        try ok_content.put(a, "application/json", .{ .object = ok_media });
        var ok = std.json.ObjectMap{};
        try putString(&ok, a, "description", "OK");
        try ok.put(a, "content", .{ .object = ok_content });
        var responses = std.json.ObjectMap{};
        try responses.put(a, "200", .{ .object = ok });
        try op.put(a, "responses", .{ .object = responses });

        if (opts.security_scheme) |scheme_name| {
            var req = std.json.ObjectMap{};
            const scheme_key = try a.dupe(u8, scheme_name);
            try req.put(a, scheme_key, .{ .array = std.json.Array.init(a) });
            var security = std.json.Array.init(a);
            try security.append(.{ .object = req });
            try op.put(a, "security", .{ .array = security });
        }

        var post = std.json.ObjectMap{};
        try post.put(a, "post", .{ .object = op });
        const path_key = try a.print("{s}/{s}", .{ base_path, tool.name });
        try paths.put(a, path_key, .{ .object = post });
    }
    try doc.put(a, "paths", .{ .object = paths });
    const out_value: std.json.Value = .{ .object = doc };
    return try std.json.Stringify.valueAlloc(allocator, out_value, .{});
}

/// `ObjectMap` copies neither the key nor the value: `putJsonField` copies both
/// and releases them again if the map refuses the field. The document is built
/// on one arena either way, so this is the shape that cannot strand a copy —
/// the arena only bounds what is already unreachable.
fn putString(obj: *std.json.ObjectMap, allocator: std.mem.Allocator, key: []const u8, value: []const u8) !void {
    try putJsonField(allocator, obj, key, .{ .string = value });
}

fn collectNames(registry: *SkillRegistry, allocator: std.mem.Allocator, out: *std.ArrayList([]const u8)) !void {
    const count = registry.count();
    var scratch = try allocator.alloc([]const u8, count);
    defer allocator.free(scratch);
    const n = registry.names(scratch);
    const slice = scratch[0..n];
    std.mem.sort([]const u8, slice, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    for (slice) |nm| try out.append(allocator, nm);
}

fn jsonType(t: skill.Param.Type) []const u8 {
    return switch (t) {
        .string => "string",
        .number => "number",
        .boolean => "boolean",
        .array => "array",
        .object => "object",
    };
}

test "toSkillsJson and toOpenApi render a registry" {
    const allocator = std.testing.allocator;
    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    try registry.register(.{
        .name = "kpi.query",
        .description = "Query a business metric",
        .parameters = &.{
            .{ .name = "metric", .type = .string, .description = "Metric name", .required = true },
            .{ .name = "window", .type = .number, .description = "Lookback days", .required = false },
        },
        .handler = struct {
            fn h(_: *skill.SkillContext, _: std.json.Value) anyerror!std.json.Value {
                return .null;
            }
        }.h,
    });

    const catalog = try toSkillsJson(&registry, allocator);
    defer allocator.free(catalog);
    try std.testing.expect(std.mem.indexOf(u8, catalog, "\"name\":\"kpi.query\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, catalog, "\"required\":true") != null);

    const doc = try toOpenApi(&registry, allocator, .{});
    defer allocator.free(doc);
    // Both outputs must parse as valid JSON.
    var cat_parsed = try std.json.parseFromSlice(std.json.Value, allocator, catalog, .{});
    defer cat_parsed.deinit();
    var doc_parsed = try std.json.parseFromSlice(std.json.Value, allocator, doc, .{});
    defer doc_parsed.deinit();
    try std.testing.expectEqualStrings("3.0.3", doc_parsed.value.object.get("openapi").?.string);
    try std.testing.expect(doc_parsed.value.object.get("paths").?.object.get("/skills/kpi.query") != null);

    const secured = try toOpenApi(&registry, allocator, .{ .security_scheme = "BearerAuth" });
    defer allocator.free(secured);
    var secured_parsed = try std.json.parseFromSlice(std.json.Value, allocator, secured, .{});
    defer secured_parsed.deinit();
    const components = secured_parsed.value.object.get("components").?.object;
    try std.testing.expect(components.get("securitySchemes").?.object.get("BearerAuth") != null);
    const op = secured_parsed.value.object.get("paths").?.object.get("/skills/kpi.query").?.object.get("post").?.object;
    try std.testing.expect(op.get("security") != null);
}

// Every allocation in both renderers above is made on the per-call arena
// (`a`), not on the caller's allocator — the inline `a.dupe(…)` keys are
// therefore not the "no owner when the outer call fails" class the
// inline-allocation rule chases: a failed `put` can only strand memory the
// arena still owns and `defer arena.deinit()` releases. This scan is the proof,
// at every allocation point, including the `security_scheme` branch.
test "both renderers are arena-bounded at every allocation point (OOM scan)" {
    const allocator = std.testing.allocator;
    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    try registry.register(.{
        .name = "kpi.query",
        .description = "Query a business metric",
        .parameters = &.{
            .{ .name = "metric", .type = .string, .description = "Metric name", .required = true },
            .{ .name = "window", .type = .number, .description = "Lookback days", .required = false },
        },
        .handler = struct {
            fn h(_: *skill.SkillContext, _: std.json.Value) anyerror!std.json.Value {
                return .null;
            }
        }.h,
    });

    const Scan = struct {
        fn run(a: std.mem.Allocator, reg: *SkillRegistry) !void {
            const catalog = try toSkillsJson(reg, a);
            defer a.free(catalog);
            try std.testing.expect(std.mem.indexOf(u8, catalog, "\"name\":\"kpi.query\"") != null);
            const doc = try toOpenApi(reg, a, .{ .security_scheme = "BearerAuth" });
            defer a.free(doc);
            try std.testing.expect(std.mem.indexOf(u8, doc, "\"/skills/kpi.query\"") != null);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{&registry});
}

test "toOpenApi normalizes trailing slash in base_path" {
    const allocator = std.testing.allocator;
    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    try registry.register(.{
        .name = "kpi.query",
        .description = "Query a business metric",
        .parameters = &.{},
        .handler = struct {
            fn h(_: *skill.SkillContext, _: std.json.Value) anyerror!std.json.Value {
                return .null;
            }
        }.h,
    });

    const trailing = try toOpenApi(&registry, allocator, .{ .base_path = "/skills/" });
    defer allocator.free(trailing);
    var parsed1 = try std.json.parseFromSlice(std.json.Value, allocator, trailing, .{});
    defer parsed1.deinit();
    try std.testing.expect(parsed1.value.object.get("paths").?.object.get("/skills/kpi.query") != null);

    const root = try toOpenApi(&registry, allocator, .{ .base_path = "/" });
    defer allocator.free(root);
    var parsed2 = try std.json.parseFromSlice(std.json.Value, allocator, root, .{});
    defer parsed2.deinit();
    try std.testing.expect(parsed2.value.object.get("paths").?.object.get("/kpi.query") != null);
}
