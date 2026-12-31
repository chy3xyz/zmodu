//! `zmodu context [dir]` — a compact, machine-readable project map for AI
//! coding agents: data stack (sqlx vs zent), modules, public surfaces,
//! decision-card rules, templates and verification commands.
//!
//! One call replaces scanning a whole tree to rediscover the project shape.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const modulith = @import("modulith");
const build_options = @import("build_options");
const ai_templates = @import("ai_templates.zig");

pub const usage =
    \\Usage: zmodu context [dir] [--json] [--init-templates] [--force]
    \\
    \\Print a JSON project map (stack, modules, rules, templates, gates) for
    \\AI coding agents and IDE integrations. `templates` lists only template
    \\files that exist under `<dir>/.zmodu/templates/`. `--init-templates`
    \\materializes stack-correct templates (sqlx vs zent) for non-scaffold
    \\projects; existing files are kept unless `--force` is passed.
    \\
;

pub fn run(io: Io, allocator: std.mem.Allocator, args: []const []const u8) u8 {
    var dir: []const u8 = ".";
    var dir_set = false;
    var init_templates = false;
    var force = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            std.debug.print("{s}", .{usage});
            return 0;
        }
        if (std.mem.eql(u8, arg, "--json")) continue;
        if (std.mem.eql(u8, arg, "--init-templates")) {
            init_templates = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--force")) {
            force = true;
            continue;
        }
        if (arg.len > 0 and arg[0] == '-') {
            std.debug.print("context: unknown flag '{s}'\n{s}", .{ arg, usage });
            return 2;
        }
        if (dir_set) {
            std.debug.print("context: unexpected argument '{s}'\n{s}", .{ arg, usage });
            return 2;
        }
        dir = arg;
        dir_set = true;
    }

    if (Dir.cwd().access(io, dir, .{})) |_| {} else |err| {
        std.debug.print("context: cannot access '{s}': {s}\n", .{ dir, @errorName(err) });
        return 2;
    }
    if (init_templates) {
        const is_zent = detectZent(io, allocator, dir);
        _ = ai_templates.write(io, allocator, dir, is_zent, force) catch |err| {
            std.debug.print("context: cannot write templates under '{s}': {s}\n", .{ dir, @errorName(err) });
            return 2;
        };
    }

    const json = buildContextJson(allocator, io, dir) catch |err| {
        std.debug.print("context: cannot map '{s}': {s}\n", .{ dir, @errorName(err) });
        return 2;
    };
    defer allocator.free(json);
    var out_buf: [4096]u8 = undefined;
    var out_file = Io.File.stdout();
    var out_writer = out_file.writer(io, &out_buf);
    out_writer.interface.writeAll(json) catch return 2;
    out_writer.interface.flush() catch return 2;
    return 0;
}

fn appendEscaped(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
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
                    const escaped = try allocator.print("\\u{x:0>2}", .{c});
                    defer allocator.free(escaped);
                    try buf.appendSlice(allocator, escaped);
                } else {
                    try buf.append(allocator, c);
                }
            },
        }
    }
    try buf.append(allocator, '"');
}

fn appendStrArray(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, items: []const []const u8) !void {
    try buf.append(allocator, '[');
    for (items, 0..) |item, i| {
        if (i > 0) try buf.append(allocator, ',');
        try appendEscaped(buf, allocator, item);
    }
    try buf.append(allocator, ']');
}

/// Detect an actual `.zent` / `.zmodu_zent` dependency entry, ignoring
/// `//` comments and quoted strings (so compact `.{ .dependencies = .{ .zent = ... } }`
/// works while commented-out or string-literal mentions do not).
fn hasZentDependency(zon: []const u8) bool {
    var i: usize = 0;
    var in_string = false;
    while (i < zon.len) {
        if (in_string) {
            if (zon[i] == '\\') {
                i += 2;
                continue;
            }
            if (zon[i] == '"') in_string = false;
            i += 1;
            continue;
        }
        if (zon[i] == '"') {
            in_string = true;
            i += 1;
            continue;
        }
        if (zon[i] == '/' and i + 1 < zon.len and zon[i + 1] == '/') {
            while (i < zon.len and zon[i] != '\n') i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, zon[i..], ".zent =") or std.mem.startsWith(u8, zon[i..], ".zmodu_zent =")) return true;
        i += 1;
    }
    return false;
}

fn readOptional(allocator: std.mem.Allocator, io: Io, path: []const u8) ?[]u8 {
    return Dir.cwd().readFileAlloc(io, path, allocator, Io.Limit.limited(2 * 1024 * 1024)) catch null;
}

fn detectZent(io: Io, allocator: std.mem.Allocator, dir: []const u8) bool {
    const zon_path = std.fs.path.join(allocator, &.{ dir, "build.zig.zon" }) catch return false;
    defer allocator.free(zon_path);
    const zon = readOptional(allocator, io, zon_path) orelse return false;
    defer allocator.free(zon);
    return hasZentDependency(zon);
}

/// Build the JSON project map as an owned string.
pub fn buildContextJson(allocator: std.mem.Allocator, io: Io, dir: []const u8) ![]u8 {
    const build_path = try std.fs.path.join(allocator, &.{ dir, "build.zig" });
    defer allocator.free(build_path);
    const build_src = readOptional(allocator, io, build_path);
    defer if (build_src) |s| allocator.free(s);

    const has_zent = detectZent(io, allocator, dir);
    const db_none = if (build_src) |s|
        (std.mem.indexOf(u8, s, ".db = \"none\"") != null or std.mem.indexOf(u8, s, "-Ddb=none") != null)
    else
        false;
    const stack = if (has_zent) "zent" else "sqlx";

    var report = modulith.verify(io, allocator, .{ .root = dir }) catch |err| switch (err) {
        error.FileNotFound => modulith.Report{ .modules = &.{}, .findings = &.{} },
        else => return err,
    };
    defer report.deinit(allocator);

    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);

    const ver_str = try allocator.print("{d}.{d}.{d}", .{
        build_options.version.major,
        build_options.version.minor,
        build_options.version.patch,
    });
    defer allocator.free(ver_str);
    try buf.appendSlice(allocator, "{\"version\":");
    try appendEscaped(&buf, allocator, ver_str);
    try buf.appendSlice(allocator, ",\"dir\":");
    try appendEscaped(&buf, allocator, dir);
    const stack_json = try allocator.print(",\"stack\":\"{s}\",\"zent_db_none\":{s}", .{ stack, if (db_none) "true" else "false" });
    defer allocator.free(stack_json);
    try buf.appendSlice(allocator, stack_json);

    try buf.appendSlice(allocator, ",\"modules\":[");
    for (report.modules, 0..) |m, i| {
        if (i > 0) try buf.append(allocator, ',');
        try appendEscaped(&buf, allocator, m.name);
    }
    try buf.appendSlice(allocator, "],\"rules\":");
    if (has_zent) {
        try appendStrArray(&buf, allocator, &.{
            "zent >=1.2.1 AI SQL contract: never mix zent transactions with data.sqlx transactions; .db = \"none\" on zmodu",
            "Preflight: zig build export-schema for logical/physical column names; copy golden patterns from zent SQL_COOKBOOK.md（zent 上游）",
            "Declarative queries: zent.codegen.QueryOptions + QueryBuilder.apply(opts); writes: Create/Update/Bulk*.setFields (null writes SQL NULL)",
            "Request scope: pool.leaseCtx(&ctx) + withStats(&stats) + paged(); tenant: withPrivacyFromCtx / zent.scope; pool via optionsFromZentPool",
            "Raw SQL: one ? template via zent.sql_statement.render (ParamCountMismatch/MixedPlaceholders); raw driver.query*/exec* need zent.scope.forClient + withClause/writeClause or // zent-scope: pass-through <reason>",
            "Verify: check_sql --preview --param N, $ZENT_HOME/scripts/check-ai-sql.sh, ai-sql-review.sh, zent.sql_testing.withSqliteMemory",
            "Ownership four-way: deinitRows/deinitRow, AllOwned.deinit, PagedResult.deinit, *In(arena) only arena.deinit",
            "paged() does not add ORDER BY: always pass order_by with a unique tiebreaker column (e.g. create_time DESC, id DESC)",
            "Entity rows own their strings: use Extract.dupeDto (owned, defer owned.deinit) before deinitEntity — never Extract.toDto borrowed strings on freed rows; writes expecting 1 row use SaveOne()",
        });
    } else {
        try appendStrArray(&buf, allocator, &.{
            "sqlx stack: model declares sql_tenant_column; unscoped Repository methods are compile errors",
            "Static CRUD: data.Repository(T) / CrudService / scaffold templates; tenant from JWT aud attr",
            "Dynamic conditions: data.scopedQuery(T, exec, tenant_id) (comptime columns, mandatory tenant, bound args)",
            "Multi-step writes: backend.withTx(ctx.sqlContext(), R, fn(*sqlx.Transaction) !R)",
            "update/delete need a business predicate or .unsafeTenantWide(); raw SQL: ? + queryRowPartialOptional",
            "Stored timestamps: zmodu.Time.wallClockSeconds(io); durations use monotonic clock",
        });
    }

    // Only advertise templates that actually exist on disk — never send an AI
    // agent to read a missing file (#47). Use `--init-templates` to materialize.
    try buf.appendSlice(allocator, ",\"templates\":[");
    var listed: usize = 0;
    for (ai_templates.names) |name| {
        const rel = try std.fs.path.join(allocator, &.{ ".zmodu", "templates", name });
        defer allocator.free(rel);
        const full = try std.fs.path.join(allocator, &.{ dir, rel });
        defer allocator.free(full);
        if (Dir.cwd().access(io, full, .{})) |_| {} else |_| continue;
        if (listed > 0) try buf.append(allocator, ',');
        listed += 1;
        // Normalize to forward slashes in the JSON path.
        const norm = try allocator.dupe(u8, rel);
        defer allocator.free(norm);
        for (norm) |*ch| if (ch.* == '\\') {
            ch.* = '/';
        };
        try appendEscaped(&buf, allocator, norm);
    }
    try buf.append(allocator, ']');
    try buf.appendSlice(allocator, ",\"gates\":");
    try appendStrArray(&buf, allocator, &.{
        "zig fmt --check src build.zig",
        "zig build",
        "zig build test -Dtest-force-run=true",
        "zmodu doctor",
        "zmodu harden",
        "zmodu audit --json",
        "bash scripts/dev.sh",
    });
    const tail = try allocator.print(",\"boundary_findings\":{d}}}\n", .{report.findings.len});
    defer allocator.free(tail);
    try buf.appendSlice(allocator, tail);
    return buf.toOwnedSlice(allocator);
}

test "context map detects zent vs sqlx stack and lists modules" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/alpha");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/alpha/module.zig", .data = "pub const info = .{ .name = \"alpha\", .dependencies = &.{} };\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{ .name = .app, .dependencies = .{} }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "pub fn build(b: *std.Build) void { _ = b; }\n" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const dir = path_buf[0..dir_len];

    const sqlx_json = try buildContextJson(allocator, io, dir);
    defer allocator.free(sqlx_json);
    try std.testing.expect(std.mem.indexOf(u8, sqlx_json, "\"stack\":\"sqlx\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sqlx_json, "\"alpha\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sqlx_json, "data.scopedQuery") != null);

    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{ .name = .app, .dependencies = .{ .zent = .{ .path = \"../zent\" } } }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "pub fn build(b: *std.Build) void { _ = b; const db = b.option([]const u8, \"db\", \"\") orelse \"none\"; _ = db; }\n" });
    const zent_json = try buildContextJson(allocator, io, dir);
    defer allocator.free(zent_json);
    try std.testing.expect(std.mem.indexOf(u8, zent_json, "\"stack\":\"zent\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, zent_json, "QueryBuilder.apply") != null);
    try std.testing.expect(std.mem.indexOf(u8, zent_json, "data.scopedQuery") == null);
    try std.testing.expect(std.mem.indexOf(u8, zent_json, "tiebreaker") != null);
    try std.testing.expect(std.mem.indexOf(u8, zent_json, "Extract.toDto") != null);
    // No templates written yet -> context must not advertise missing paths.
    try std.testing.expect(std.mem.indexOf(u8, zent_json, ".zmodu/templates") == null);

    // Materialize zent templates -> transaction.zig is zent (not sqlx) and listed.
    _ = try ai_templates.write(io, allocator, dir, true, false);
    const with_tpl = try buildContextJson(allocator, io, dir);
    defer allocator.free(with_tpl);
    try std.testing.expect(std.mem.indexOf(u8, with_tpl, ".zmodu/templates/transaction.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, with_tpl, ".zmodu/templates/persistence.zig") != null);
    const tx_path = try std.fs.path.join(allocator, &.{ dir, ".zmodu/templates/transaction.zig" });
    defer allocator.free(tx_path);
    const tx_tpl = try std.Io.Dir.cwd().readFileAlloc(io, tx_path, allocator, .limited(1 << 20));
    defer allocator.free(tx_tpl);
    try std.testing.expect(std.mem.indexOf(u8, tx_tpl, "SaveOne") != null);
    try std.testing.expect(std.mem.indexOf(u8, tx_tpl, "data.scopedQuery") == null);

    // Commented-out dependency must not flip the detected stack.
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{ .name = .app, .dependencies = .{ // .zent = .{ .path = \"../zent\" }\n } }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "pub fn build(b: *std.Build) void { _ = b; }\n" });
    const commented_json = try buildContextJson(allocator, io, dir);
    defer allocator.free(commented_json);
    try std.testing.expect(std.mem.indexOf(u8, commented_json, "\"stack\":\"sqlx\"") != null);
}

test "context rejects a missing directory" {
    try std.testing.expectEqual(@as(u8, 2), run(std.testing.io, std.testing.allocator, &.{"/nonexistent/zmodu-context-dir"}));
}
