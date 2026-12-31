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
        const u = scanUsage(allocator, io, dir) catch |err| {
            std.debug.print("context: cannot scan src under '{s}': {s}\n", .{ dir, @errorName(err) });
            return 2;
        };
        _ = ai_templates.write(io, allocator, dir, u.stack == .zent, force) catch |err| {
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

fn appendRuleElements(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, items: []const []const u8, first: *bool) !void {
    for (items) |item| {
        if (!first.*) try buf.append(allocator, ',');
        first.* = false;
        try appendEscaped(buf, allocator, item);
    }
}

const zent_rules = [_][]const u8{
    "zent >=1.2.1 AI SQL contract: never mix zent transactions with data.sqlx transactions; .db = \"none\" on zmodu",
    "Preflight: zig build export-schema for logical/physical column names; copy golden patterns from zent 上游 SQL_COOKBOOK.md",
    "Declarative queries: zent.codegen.QueryOptions + QueryBuilder.apply(opts); writes: Create/Update/Bulk*.setFields (null writes SQL NULL)",
    "Request scope: pool.leaseCtx(&ctx) + withStats(&stats) + paged(); tenant: withPrivacyFromCtx / zent.scope; pool via optionsFromZentPool",
    "Raw SQL: one ? template via zent.sql_statement.render (ParamCountMismatch/MixedPlaceholders); raw driver.query*/exec* need zent.scope.forClient + withClause/writeClause or // zent-scope: pass-through <reason>",
    "Verify: check_sql --preview --param N, $ZENT_HOME/scripts/check-ai-sql.sh, ai-sql-review.sh, zent.sql_testing.withSqliteMemory",
    "Ownership four-way: deinitRows/deinitRow, AllOwned.deinit, PagedResult.deinit, *In(arena) only arena.deinit",
    "paged() does not add ORDER BY: always pass order_by with a unique tiebreaker column (e.g. create_time DESC, id DESC)",
    "Entity rows own their strings: use Extract.dupeDto (owned, defer owned.deinit) before deinitEntity — never Extract.toDto borrowed strings on freed rows; writes expecting 1 row use SaveOne()",
};

const sqlx_rules = [_][]const u8{
    "sqlx stack: model declares sql_tenant_column; unscoped Repository methods are compile errors",
    "Static CRUD: data.Repository(T) / CrudService / scaffold templates; tenant from JWT aud attr",
    "Dynamic conditions: data.scopedQuery(T, exec, tenant_id) (comptime columns, mandatory tenant, bound args)",
    "Multi-step writes: backend.withTx(ctx.sqlContext(), R, fn(*sqlx.Transaction) !R)",
    "update/delete need a business predicate or .unsafeTenantWide(); raw SQL: ? + queryRowPartialOptional",
    "Stored timestamps: zmodu.Time.wallClockSeconds(io); durations use monotonic clock",
};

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

/// Extract a quoted value after `marker` (e.g. `.hash = "`), owned by caller.
fn extractQuoted(allocator: std.mem.Allocator, text: []const u8, marker: []const u8) ?[]u8 {
    const at = std.mem.indexOf(u8, text, marker) orelse return null;
    const start = at + marker.len;
    const end_rel = std.mem.indexOfScalar(u8, text[start..], '"') orelse return null;
    return allocator.dupe(u8, text[start .. start + end_rel]) catch null;
}

/// Borrow the `.{ ... }` value slice following a `.dep =` entry so `.hash`
/// extraction never accidentally reads another dependency's hash.
fn depBlock(zon: []const u8, marker: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, zon, marker) orelse return null;
    const after = zon[at + marker.len ..];
    const brace = std.mem.indexOfScalar(u8, after, '{') orelse return null;
    var depth: usize = 0;
    for (after[brace..], 0..) |c, i| {
        if (c == '{') depth += 1 else if (c == '}') {
            depth -|= 1;
            if (depth == 0) return after[brace .. brace + i + 1];
        }
    }
    return after[brace..];
}

fn readOptional(allocator: std.mem.Allocator, io: Io, path: []const u8) ?[]u8 {
    return Dir.cwd().readFileAlloc(io, path, allocator, Io.Limit.limited(2 * 1024 * 1024)) catch null;
}

pub const StackKind = enum { sqlx, zent, mixed };

pub const Usage = struct {
    zent_files: usize = 0,
    sqlx_files: usize = 0,
    has_zent_dep: bool = false,
    db_none: bool = false,
    stack: StackKind = .sqlx,
};

/// Classify data stack by what `src/**/*.zig` actually imports/uses, NOT by
/// lock-file dependencies (#50): a sqlx app that merely pins zent stays sqlx.
pub fn scanUsage(allocator: std.mem.Allocator, io: Io, dir: []const u8) !Usage {
    var u = Usage{};
    const zon_path = try std.fs.path.join(allocator, &.{ dir, "build.zig.zon" });
    defer allocator.free(zon_path);
    if (readOptional(allocator, io, zon_path)) |zon| {
        defer allocator.free(zon);
        u.has_zent_dep = hasZentDependency(zon);
    }

    const build_zig_path = try std.fs.path.join(allocator, &.{ dir, "build.zig" });
    defer allocator.free(build_zig_path);
    if (readOptional(allocator, io, build_zig_path)) |bs| {
        defer allocator.free(bs);
        u.db_none = std.mem.indexOf(u8, bs, ".db = \"none\"") != null or std.mem.indexOf(u8, bs, "-Ddb=none") != null;
    }

    const src_dir_path = try std.fs.path.join(allocator, &.{ dir, "src" });
    defer allocator.free(src_dir_path);
    var src_dir = Dir.cwd().openDir(io, src_dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            u.stack = if (u.has_zent_dep or u.db_none) .zent else .sqlx;
            return u;
        },
        else => return err,
    };
    defer src_dir.close(io);
    var walker = try src_dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const full = try std.fs.path.join(allocator, &.{ src_dir_path, entry.path });
        defer allocator.free(full);
        const content = readOptional(allocator, io, full) orelse continue;
        defer allocator.free(content);
        if (std.mem.indexOf(u8, content, "@import(\"zent\")") != null or std.mem.indexOf(u8, content, "@import(\"zmodu_zent\")") != null) {
            u.zent_files += 1;
        }
        if (std.mem.indexOf(u8, content, "SqlxBackend") != null or
            std.mem.indexOf(u8, content, "scopedQuery") != null or
            std.mem.indexOf(u8, content, "sql_tenant_column") != null or
            std.mem.indexOf(u8, content, "sqlx.Client") != null or
            std.mem.indexOf(u8, content, "data.Client") != null or
            std.mem.indexOf(u8, content, "data.Repository(") != null)
        {
            u.sqlx_files += 1;
        }
    }
    u.stack = if (u.zent_files > 0 and u.sqlx_files > 0)
        .mixed
    else if (u.zent_files > 0)
        .zent
    else if (u.sqlx_files > 0)
        .sqlx
    else if (u.has_zent_dep or u.db_none)
        .zent // greenfield zent app (or .db = "none") before first import is written
    else
        .sqlx;
    // `.db = "none"` disables sqlx driver linking: unless source explicitly uses
    // sqlx types, never steer the AI toward sqlx rules (#50).
    if (u.db_none and u.sqlx_files == 0) u.stack = .zent;
    return u;
}

/// Build the JSON project map as an owned string.
pub fn buildContextJson(allocator: std.mem.Allocator, io: Io, dir: []const u8) ![]u8 {
    const zon_path = try std.fs.path.join(allocator, &.{ dir, "build.zig.zon" });
    defer allocator.free(zon_path);
    const zon = readOptional(allocator, io, zon_path);
    defer if (zon) |z| allocator.free(z);
    const build_path = try std.fs.path.join(allocator, &.{ dir, "build.zig" });
    defer allocator.free(build_path);
    const build_src = readOptional(allocator, io, build_path);
    defer if (build_src) |s| allocator.free(s);

    const u = try scanUsage(allocator, io, dir);
    const db_none = u.db_none;
    const stack = switch (u.stack) {
        .sqlx => "sqlx",
        .zent => "zent",
        .mixed => "mixed",
    };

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
    const stack_json = try allocator.print(",\"cli_version\":\"{s}\",\"stack\":\"{s}\",\"zent_db_none\":{s},\"zent_import_files\":{d},\"sqlx_usage_files\":{d}", .{
        ver_str, stack, if (db_none) "true" else "false", u.zent_files, u.sqlx_files,
    });
    defer allocator.free(stack_json);
    try buf.appendSlice(allocator, stack_json);
    // Pin/hash from build.zig.zon so AI can spot global CLI vs project pin drift.
    try buf.appendSlice(allocator, ",\"zmodu_package_hash\":");
    var wrote_pkg_hash = false;
    if (zon) |z| {
        if (depBlock(z, ".zmodu =")) |blk| {
            if (extractQuoted(allocator, blk, ".hash = \"")) |h| {
                defer allocator.free(h);
                try appendEscaped(&buf, allocator, h);
                wrote_pkg_hash = true;
            }
        }
    }
    if (!wrote_pkg_hash) try buf.appendSlice(allocator, "null");

    try buf.appendSlice(allocator, ",\"modules\":[");
    for (report.modules, 0..) |m, i| {
        if (i > 0) try buf.append(allocator, ',');
        try appendEscaped(&buf, allocator, m.name);
    }
    try buf.appendSlice(allocator, "],\"rules\":[");
    var first_rule = true;
    if (u.stack == .sqlx) {
        try appendRuleElements(&buf, allocator, &sqlx_rules, &first_rule);
    } else if (u.stack == .zent) {
        try appendRuleElements(&buf, allocator, &zent_rules, &first_rule);
    } else {
        try appendRuleElements(&buf, allocator, &.{
            "mixed data stacks: choose per module backend (sqlx vs zent) and NEVER share transactions across stacks",
        }, &first_rule);
        try appendRuleElements(&buf, allocator, &zent_rules, &first_rule);
        try appendRuleElements(&buf, allocator, &sqlx_rules, &first_rule);
    }
    try buf.append(allocator, ']');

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
    // Gates: .zmodu/gates.json (string array) overrides when present; otherwise
    // advertise only commands that actually work in this project (#50).
    try buf.appendSlice(allocator, ",\"gates\":");
    var wrote_custom = false;
    for ([_][]const u8{ ".zmodu/gates.json", ".zmodu/config.json" }) |rel_cfg| {
        if (wrote_custom) break;
        const cfg_path = try std.fs.path.join(allocator, &.{ dir, rel_cfg });
        defer allocator.free(cfg_path);
        const custom_gates = readOptional(allocator, io, cfg_path);
        defer if (custom_gates) |g| allocator.free(g);
        if (custom_gates) |raw| {
            if (std.json.parseFromSlice(std.json.Value, allocator, raw, .{})) |parsed| {
                defer parsed.deinit();
                const arr: ?std.json.Array = switch (parsed.value) {
                    .array => |a| a,
                    .object => |o| if (o.get("gates")) |gv| (if (gv == .array) gv.array else null) else null,
                    else => null,
                };
                if (arr) |a| {
                    try buf.append(allocator, '[');
                    var gi: usize = 0;
                    for (a.items) |item| {
                        if (item != .string) continue;
                        if (gi > 0) try buf.append(allocator, ',');
                        gi += 1;
                        try appendEscaped(&buf, allocator, item.string);
                    }
                    try buf.append(allocator, ']');
                    wrote_custom = true;
                }
            } else |_| {}
        }
    }
    if (!wrote_custom) {
        const dev_path = try std.fs.path.join(allocator, &.{ dir, "scripts", "dev.sh" });
        defer allocator.free(dev_path);
        var has_dev_sh = false;
        if (Dir.cwd().access(io, dev_path, .{})) |_| has_dev_sh = true else |_| {}
        const force_test = if (build_src) |s| std.mem.indexOf(u8, s, "\"test-force-run\"") != null else false;

        try buf.append(allocator, '[');
        try appendEscaped(&buf, allocator, "zig fmt --check src build.zig");
        try buf.appendSlice(allocator, ",");
        try appendEscaped(&buf, allocator, "zig build");
        try buf.appendSlice(allocator, ",");
        try appendEscaped(&buf, allocator, if (force_test) "zig build test -Dtest-force-run=true" else "zig build test");
        try buf.appendSlice(allocator, ",");
        try appendEscaped(&buf, allocator, "zmodu doctor");
        try buf.appendSlice(allocator, ",");
        try appendEscaped(&buf, allocator, "zmodu harden");
        try buf.appendSlice(allocator, ",");
        try appendEscaped(&buf, allocator, "zmodu audit --json");
        if (has_dev_sh) {
            try buf.appendSlice(allocator, ",");
            try appendEscaped(&buf, allocator, "bash scripts/dev.sh");
        }
        try buf.append(allocator, ']');
    }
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

test "context classifies stack by source imports not lockfile and filters gates (#50)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "build.zig.zon",
        .data = ".{ .name = .demo, .dependencies = .{ .zmodu = .{ .hash = \"zmodu-0.47.0-test\" }, .zent = .{ .hash = \"zent-1.2.1-test\" } } }\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "build.zig",
        .data = "pub fn build(b: *std.Build) void { _ = b; }\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/model.zig",
        .data = "const data = @import(\"zmodu\").data;\npub const B = data.SqlxBackend;\n",
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const dir = path_buf[0..dir_len];

    const j1 = try buildContextJson(allocator, io, dir);
    defer allocator.free(j1);
    try std.testing.expect(std.mem.indexOf(u8, j1, "\"stack\":\"sqlx\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, j1, "sql_tenant_column") != null);
    try std.testing.expect(std.mem.indexOf(u8, j1, "QueryOptions") == null);
    try std.testing.expect(std.mem.indexOf(u8, j1, "scripts/dev.sh") == null);
    try std.testing.expect(std.mem.indexOf(u8, j1, "\"test-force-run\"") != null or std.mem.indexOf(u8, j1, "zig build test\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, j1, "zmodu-0.47.0-test") != null);

    // Both imports present -> mixed stack emits both rule sets + mixed warning.
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/legacy.zig",
        .data = "const z = @import(\"zent\");\n",
    });
    const j2 = try buildContextJson(allocator, io, dir);
    defer allocator.free(j2);
    try std.testing.expect(std.mem.indexOf(u8, j2, "\"stack\":\"mixed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, j2, "NEVER share transactions") != null);
    try std.testing.expect(std.mem.indexOf(u8, j2, "QueryOptions") != null);
    try std.testing.expect(std.mem.indexOf(u8, j2, "sql_tenant_column") != null);

    // Custom gates via .zmodu/config.json override defaults.
    try tmp.dir.createDirPath(io, ".zmodu");
    try tmp.dir.writeFile(io, .{ .sub_path = ".zmodu/config.json", .data = "{\"gates\":[\"make verify\"]}" });
    const j3 = try buildContextJson(allocator, io, dir);
    defer allocator.free(j3);
    try std.testing.expect(std.mem.indexOf(u8, j3, "\"gates\":[\"make verify\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, j3, "zmodu doctor") == null);
    // zmodu_package_hash must come from .zmodu block, not the first .hash in zon.
    try std.testing.expect(std.mem.indexOf(u8, j3, "zmodu-0.47.0-test") != null);
}

test "context rejects a missing directory" {
    try std.testing.expectEqual(@as(u8, 2), run(std.testing.io, std.testing.allocator, &.{"/nonexistent/zmodu-context-dir"}));
}
