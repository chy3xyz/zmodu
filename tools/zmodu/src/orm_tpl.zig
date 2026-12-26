//! Embedded text templates under `src/templates/{orm, module}/`.
const std = @import("std");

pub const sqlx_model_header = @embedFile("templates/orm/sqlx/model_header.zig.tpl");
pub const sqlx_persistence_header = @embedFile("templates/orm/sqlx/persistence_header.zig.tpl");
pub const sqlx_persistence_footer = @embedFile("templates/orm/sqlx/persistence_footer.zig.tpl");
pub const sqlx_service_header = @embedFile("templates/orm/sqlx/service_header.zig.tpl");
pub const sqlx_service_header_noev = @embedFile("templates/orm/sqlx/service_header_noev.zig.tpl");
pub const sqlx_service_footer = @embedFile("templates/orm/sqlx/service_footer.zig.tpl");
pub const sqlx_api_header = @embedFile("templates/orm/sqlx/api_header.zig.tpl");
pub const sqlx_api_footer = @embedFile("templates/orm/sqlx/api_footer.zig.tpl");
pub const sqlx_module_zig = @embedFile("templates/orm/sqlx/module.zig.tpl");
pub const sqlx_root_zig = @embedFile("templates/orm/sqlx/root.zig.tpl");
/// `test.zig` emitted next to `api.zig` for single-table modules. Assumes the
/// module's one table is named after the module (`model.<<PASCAL_MODULE>>`).
pub const sqlx_test = @embedFile("templates/orm/sqlx/test.zig.tpl");
/// Appended to `test.zig` when that single table carries the tenant column: the
/// cross-tenant isolation test, which drives the generated routes instead of
/// the service so it also covers the handlers' tenant lookup. Needs
/// `expandOrmTest`'s three names plus `<<TENANT_COLUMN>>`.
pub const sqlx_test_tenant = @embedFile("templates/orm/sqlx/test_tenant.zig.tpl");

/// `zmodu module <name>` — minimal `root.zig` next to `module.zig`.
pub const module_minimal_root_zig = @embedFile("templates/module/root.zig.tpl");

/// `zmodu api <name>` — standalone API template.
pub const api_standalone_tpl = @embedFile("templates/api_standalone.zig.tpl");

/// Scaffold `src/env_settings.zig` — thin re-export of `zmodu.AppSettings` (APP_CONFIG.md).
pub const env_settings_zig = @embedFile("templates/env_settings.zig.tpl");

/// `zmodu event <name>` — event handler template.
pub const event_tpl = @embedFile("templates/event.zig.tpl");

/// Zent backend (`zmodu orm --backend zent`)
pub const zent_schema_header = @embedFile("templates/orm/zent/schema_header.zig.tpl");
pub const zent_schema_imports = @embedFile("templates/orm/zent/schema_imports.zig.tpl");
pub const zent_client_header = @embedFile("templates/orm/zent/client_header.zig.tpl");
pub const zent_client_footer = @embedFile("templates/orm/zent/client_footer.zig.tpl");
pub const zent_root_zig = @embedFile("templates/orm/zent/root.zig.tpl");
pub const zent_module_zig = @embedFile("templates/orm/zent/module.zig.tpl");

fn replaceAll(allocator: std.mem.Allocator, haystack: []const u8, needle: []const u8, replacement: []const u8) ![]const u8 {
    if (needle.len == 0) return allocator.dupe(u8, haystack);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < haystack.len) {
        if (haystack.len - i >= needle.len and std.mem.eql(u8, haystack[i..][0..needle.len], needle)) {
            try out.appendSlice(allocator, replacement);
            i += needle.len;
        } else {
            try out.append(allocator, haystack[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Replace `<<MODULE_NAME>>` then `<<PASCAL_MODULE>>` (all ORM / module templates).
pub fn expandOrm(allocator: std.mem.Allocator, template: []const u8, module_name: []const u8, pascal_module: []const u8) ![]const u8 {
    const s1 = try replaceAll(allocator, template, "<<MODULE_NAME>>", module_name);
    defer allocator.free(s1);
    return replaceAll(allocator, s1, "<<PASCAL_MODULE>>", pascal_module);
}

/// `expandOrm` plus a third name, for the one template that reaches past the
/// module into its model.
///
/// The module's own types are named after the module (`…Persistence`,
/// `…Service`, `…Api`), but its **model** is named after the table, and so are
/// the service methods that take one (`createProduct`). For a module whose
/// table name differs from the module name — `shop_product` in module
/// `ShopProduct` — those are two different identifiers, and a template that
/// assumes one name silently emits code that does not compile.
pub fn expandOrmTest(
    allocator: std.mem.Allocator,
    template: []const u8,
    module_name: []const u8,
    pascal_module: []const u8,
    model_name: []const u8,
) ![]const u8 {
    const s1 = try expandOrm(allocator, template, module_name, pascal_module);
    defer allocator.free(s1);
    return replaceAll(allocator, s1, "<<MODEL_NAME>>", model_name);
}

/// Replace `{{KEY}}` placeholders with values. Keys and values are paired in order.
pub fn expandTemplate(allocator: std.mem.Allocator, template: []const u8, keys: []const []const u8, values: []const []const u8) ![]const u8 {
    if (keys.len != values.len) return error.MismatchedTemplateArgs;
    var cur: []const u8 = try allocator.dupe(u8, template);
    errdefer allocator.free(cur);
    for (keys, values) |key, value| {
        const next = try replaceAll(allocator, cur, key, value);
        allocator.free(cur);
        cur = next;
    }
    return cur;
}

// ── Tests ──

test "replaceAll basic substitution" {
    const allocator = std.testing.allocator;
    const result = try replaceAll(allocator, "hello WORLD world", "world", "zig");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("hello WORLD zig", result);
}

test "replaceAll no match returns original" {
    const allocator = std.testing.allocator;
    const result = try replaceAll(allocator, "hello", "xyz", "abc");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("hello", result);
}

test "replaceAll multiple occurrences" {
    const allocator = std.testing.allocator;
    const result = try replaceAll(allocator, "aabbcc", "b", "X");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("aaXXcc", result);
}

test "replaceAll empty replacement" {
    const allocator = std.testing.allocator;
    const result = try replaceAll(allocator, "remove-this-word", "-this-word", "");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("remove", result);
}

test "expandOrm substitutes both placeholders" {
    const allocator = std.testing.allocator;
    const tpl = "const T = struct { pub const table = \"<<MODULE_NAME>>\"; pub const Name = <<PASCAL_MODULE>>; };";
    const result = try expandOrm(allocator, tpl, "user_profile", "UserProfile");
    defer allocator.free(result);
    try std.testing.expectEqualStrings(
        "const T = struct { pub const table = \"user_profile\"; pub const Name = UserProfile; };",
        result,
    );
}

test "expandOrm with no placeholders" {
    const allocator = std.testing.allocator;
    const result = try expandOrm(allocator, "no placeholders here", "mod", "Mod");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("no placeholders here", result);
}

test "expandTemplate with multiple keys" {
    const allocator = std.testing.allocator;
    const tpl = "fn {{NAME}}(ctx: *{{TYPE}}) !void { return {{NAME}}Impl(ctx); }";
    const keys = [_][]const u8{ "{{NAME}}", "{{TYPE}}" };
    const vals = [_][]const u8{ "handleRequest", "Context" };
    const result = try expandTemplate(allocator, tpl, &keys, &vals);
    defer allocator.free(result);
    try std.testing.expectEqualStrings(
        "fn handleRequest(ctx: *Context) !void { return handleRequestImpl(ctx); }",
        result,
    );
}

test "expandTemplate with no keys" {
    const allocator = std.testing.allocator;
    const result = try expandTemplate(allocator, "unchanged", &.{}, &.{});
    defer allocator.free(result);
    try std.testing.expectEqualStrings("unchanged", result);
}

test "embedded templates are non-empty" {
    // Verify all @embedFile templates loaded correctly
    try std.testing.expect(sqlx_model_header.len > 0);
    try std.testing.expect(sqlx_persistence_header.len > 0);
    try std.testing.expect(sqlx_service_header.len > 0);
    try std.testing.expect(sqlx_api_header.len > 0);
    try std.testing.expect(sqlx_module_zig.len > 0);
    try std.testing.expect(sqlx_root_zig.len > 0);
    try std.testing.expect(sqlx_test.len > 0);
    try std.testing.expect(sqlx_test_tenant.len > 0);
    try std.testing.expect(module_minimal_root_zig.len > 0);
    try std.testing.expect(api_standalone_tpl.len > 0);
    try std.testing.expect(event_tpl.len > 0);
    try std.testing.expect(zent_schema_header.len > 0);
    try std.testing.expect(zent_client_header.len > 0);
    try std.testing.expect(zent_module_zig.len > 0);
}

test "sqlx_model_header contains MODULE_NAME placeholder" {
    try std.testing.expect(std.mem.indexOf(u8, sqlx_model_header, "<<MODULE_NAME>>") != null);
}

test "generated sampleRow fills a non-integer primary key" {
    try std.testing.expect(std.mem.indexOf(u8, sqlx_test, "pkName()") != null);
    try std.testing.expect(std.mem.indexOf(u8, sqlx_test, "if (comptime std.mem.eql(u8, name, pkName()) and !isIntPk(FieldType))") != null);
}

test "tenant isolation rows use distinct non-integer primary keys" {
    try std.testing.expect(std.mem.indexOf(u8, sqlx_test_tenant, "assignDistinctPk") != null);
}

test "tenant isolation update sentinel stays valid for email columns" {
    // Generated `validate` rejects a non-empty email without '@'. The stolen
    // payload must still reach the tenant-scoped UPDATE so the test can assert
    // 404 rather than 422.
    try std.testing.expect(std.mem.indexOf(u8, sqlx_test_tenant, "stolen@example.com") != null);
    try std.testing.expect(std.mem.indexOf(u8, sqlx_test_tenant, "@field(stolen, name) = \"stolen\"") == null);
}

test "replaceAll empty needle returns copy without hanging" {
    const allocator = std.testing.allocator;
    const result = try replaceAll(allocator, "hello", "", "X");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("hello", result);
}

test "expandTemplate handles OOM without leaks and rejects mismatched lengths" {
    const allocator = std.testing.allocator;
    const keys = [_][]const u8{ "{{A}}", "{{B}}" };
    const vals = [_][]const u8{ "alpha", "beta" };
    const short_vals = [_][]const u8{"only_one"};

    try std.testing.expectError(error.MismatchedTemplateArgs, expandTemplate(allocator, "{{A}} {{B}}", &keys, &short_vals));

    const Runner = struct {
        fn run(a: std.mem.Allocator, ks: []const []const u8, vs: []const []const u8) !void {
            const out = try expandTemplate(a, "{{A}}-{{B}}-{{A}}", ks, vs);
            defer a.free(out);
            try std.testing.expectEqualStrings("alpha-beta-alpha", out);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Runner.run, .{ keys[0..], vals[0..] });
}
