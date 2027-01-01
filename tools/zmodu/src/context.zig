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
const module_contract = @import("module_contract.zig");

pub const usage =
    \\Usage: zmodu context [dir] [--json] [--module <name>] [--format json|compact] [--init-templates] [--force]
    \\
    \\Print a JSON project map (stack, modules, rules, templates, gates) for
    \\AI coding agents and IDE integrations. `templates` lists only template
    \\files that exist under `<dir>/.zmodu/templates/`. `--init-templates`
    \\materializes stack-correct templates (sqlx vs zent) for non-scaffold
    \\projects; existing files are kept unless `--force` is passed.
    \\With `--module <name>`, print only that module's public contract summary
    \\(name, stack, public_files, dependencies, public_functions, public_types,
    \\routes) instead of the project map. `--format compact` prints terse text.
    \\
;

pub fn run(io: Io, allocator: std.mem.Allocator, args: []const []const u8) u8 {
    var dir: []const u8 = ".";
    var dir_set = false;
    var init_templates = false;
    var force = false;
    var module_name: ?[]const u8 = null;
    var compact_format = false;
    var arg_idx: usize = 0;
    while (arg_idx < args.len) : (arg_idx += 1) {
        const arg = args[arg_idx];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            std.debug.print("{s}", .{usage});
            return 0;
        }
        if (std.mem.eql(u8, arg, "--json")) continue;
        if (std.mem.eql(u8, arg, "--module")) {
            if (arg_idx + 1 >= args.len) {
                std.debug.print("context: --module requires a module name\n{s}", .{usage});
                return 2;
            }
            arg_idx += 1;
            if (args[arg_idx].len == 0) {
                std.debug.print("context: --module requires a non-empty module name\n", .{});
                return 2;
            }
            module_name = args[arg_idx];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--module=")) {
            const v = arg["--module=".len..];
            if (v.len == 0) {
                std.debug.print("context: --module= requires a non-empty value\n", .{});
                return 2;
            }
            module_name = v;
            continue;
        }
        if (std.mem.eql(u8, arg, "--format") or std.mem.startsWith(u8, arg, "--format=")) {
            const val: []const u8 = if (std.mem.eql(u8, arg, "--format")) blk: {
                if (arg_idx + 1 >= args.len) {
                    std.debug.print("context: --format requires json or compact\n", .{});
                    return 2;
                }
                arg_idx += 1;
                break :blk args[arg_idx];
            } else arg["--format=".len..];
            if (std.mem.eql(u8, val, "json")) {
                compact_format = false;
            } else if (std.mem.eql(u8, val, "compact")) {
                compact_format = true;
            } else {
                std.debug.print("context: unsupported format '{s}' (expected json or compact)\n", .{val});
                return 2;
            }
            continue;
        }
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

    if (module_name) |mod_name| {
        const text = if (compact_format)
            buildModuleContextCompact(allocator, io, dir, mod_name)
        else
            buildModuleContextJson(allocator, io, dir, mod_name);
        const out = text catch |err| {
            std.debug.print("context: cannot summarize module '{s}': {s}\n", .{ mod_name, @errorName(err) });
            return 2;
        };
        defer allocator.free(out);
        var mod_buf: [4096]u8 = undefined;
        var mod_out = Io.File.stdout();
        var mod_writer = mod_out.writer(io, &mod_buf);
        mod_writer.interface.writeAll(out) catch return 2;
        mod_writer.interface.flush() catch return 2;
        return 0;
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
    "zent >=1.3.0 AI SQL contract: never mix zent transactions with data.sqlx transactions; .db = \"none\" on zmodu",
    "Schema lookup small-first: zig build export-schema -- --search <kw> then -- --table <name> (toJsonDocFiltered / toCompactTablesJson); trust column_name and zig_type; copy golden patterns from zent upstream SQL_COOKBOOK.md",
    "Declarative queries: zent.codegen.QueryOptions + QueryBuilder.apply(opts); writes: setFields (null -> SQL NULL); single-row writes expecting one row use SaveOne() / ExecOne() (!void)",
    "Request scope & pagination: pool.leaseCtx(&ctx) + withStats(&stats) + paged() with explicit order_by and unique tiebreaker (paged never adds ORDER BY); tenant via withPrivacyFromCtx / zent.scope",
    "Raw SQL: one ? template — prefer zent.scope.renderScoped(scope, alloc, template, head_args, has_where) (auto PG $n rebase, avoids $1 collision) or renderArgs for plain Zig/?T tuples; manual render+withClause must pass .arg_index = head_args.len + 1",
    "Scope lint: raw driver.query*/exec* need zent.scope or zent-scope pass-through comment reason; check-ai-sql.sh flags limit-without-order by default (exempt with pagination deterministic reason comment)",
    "Ownership four-way: deinitRows/deinitRow, AllOwned.deinit, PagedResult.deinit, *In(arena) only arena.deinit — never mix allocators",
    "Entity to plain DTO: zent.dto.dupeRow / dupeRowOpts + freeRowStrings (deep-copies strings and optionals, preserves null) before freeing entities; never use borrowed Extract.toDto on freed rows",
    "Sensitive fields: .Sensitive() only masks query logs — ctx.json/jsonStruct/std.json still emit raw values; use client.<entity>.toMaskedJson(allocator, &e) or a zent.dto DTO omitting sensitive fields",
    "Decimal & retry: field.Decimal is decimal-text (not f64) -> compute with zent.decimal.parseCents/formatCents; retry deadlocks/serialization failures via zent.sql_driver.retryTx (reentrant body, external side effects after commit) and map HTTP status via classify",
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

const ModuleContractFormat = enum { json, compact };

/// Build one module's public contract JSON (#59).
/// Shared exact signature with MCP `zmodu_context` and external callers.
pub fn buildModuleContextJson(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, module_name: []const u8) ![]u8 {
    return buildModuleContext(allocator, io, dir, module_name, .json);
}

/// Terse line-oriented counterpart for `zmodu context --module <name> --format compact`.
pub fn buildModuleContextCompact(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, module_name: []const u8) ![]u8 {
    return buildModuleContext(allocator, io, dir, module_name, .compact);
}

fn isValidModuleName(module_name: []const u8) bool {
    if (module_name.len == 0) return false;
    if (module_name[0] == '/' or module_name[0] == '\\') return false;
    if (std.mem.indexOfScalar(u8, module_name, 0) != null) return false;
    var it = std.mem.tokenizeAny(u8, module_name, "/\\");
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

fn isExistingDir(io: Io, abs_path: []const u8) bool {
    const st = Dir.cwd().statFile(io, abs_path, .{}) catch return false;
    return st.kind == .directory;
}

/// Internal basenames never enter the public surface (`ModulithVerify.staysInsideModule`).
fn isModuleInternalFile(rel_path: []const u8) bool {
    const base = std.fs.path.basename(rel_path);
    return std.mem.eql(u8, base, "persistence.zig") or
        std.mem.eql(u8, base, "root.zig") or
        std.mem.eql(u8, base, "module.zig");
}

fn hasBadPublicPath(rel_path: []const u8) bool {
    if (rel_path.len == 0 or rel_path[0] == '/' or rel_path[0] == '\\') return true;
    var it = std.mem.tokenizeAny(u8, rel_path, "/\\");
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return true;
    }
    return false;
}

fn stringListContains(items: []const []const u8, needle: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn addPublicCandidate(aa: std.mem.Allocator, io: Io, mod_abs: []const u8, out: *std.ArrayList([]const u8), name: []const u8) !void {
    if (name.len == 0 or isModuleInternalFile(name) or hasBadPublicPath(name)) return;
    if (stringListContains(out.items, name)) return;
    const full = try std.fs.path.join(aa, &.{ mod_abs, name });
    const st = Dir.cwd().statFile(io, full, .{}) catch return;
    if (st.kind != .file) return;
    const copy = try aa.dupe(u8, name);
    out.append(aa, copy) catch |err| {
        aa.free(copy);
        return err;
    };
}

/// Effective public files, matching `ModulithVerify.isPublicFile` policy:
/// defaults plus `Module.public` (or only `Module.public` when
/// `.public_mode = .replace`), minus internal files and non-existent paths.
fn computeModulePublicFiles(
    aa: std.mem.Allocator,
    io: Io,
    mod_abs: []const u8,
    listed: []const []const u8,
    public_replace: bool,
) ![]const []const u8 {
    var out = std.ArrayList([]const u8).empty;
    if (!public_replace or listed.len == 0) {
        for (module_contract.default_public_files) |name| {
            try addPublicCandidate(aa, io, mod_abs, &out, name);
        }
    }
    for (listed) |name| {
        try addPublicCandidate(aa, io, mod_abs, &out, name);
    }
    return out.toOwnedSlice(aa);
}

fn detectModuleStack(allocator: std.mem.Allocator, io: Io, mod_abs: []const u8) ![]const u8 {
    var zent_files: usize = 0;
    var sqlx_files: usize = 0;
    var dir = Dir.cwd().openDir(io, mod_abs, .{ .iterate = true }) catch return "sqlx";
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const full = try std.fs.path.join(allocator, &.{ mod_abs, entry.path });
        defer allocator.free(full);
        const content = readOptional(allocator, io, full) orelse continue;
        defer allocator.free(content);
        if (std.mem.indexOf(u8, content, "@import(\"zent\")") != null or std.mem.indexOf(u8, content, "@import(\"zmodu_zent\")") != null) {
            zent_files += 1;
        }
        if (std.mem.indexOf(u8, content, "SqlxBackend") != null or
            std.mem.indexOf(u8, content, "scopedQuery") != null or
            std.mem.indexOf(u8, content, "sql_tenant_column") != null or
            std.mem.indexOf(u8, content, "sqlx.Client") != null or
            std.mem.indexOf(u8, content, "data.Client") != null or
            std.mem.indexOf(u8, content, "data.Repository(") != null)
        {
            sqlx_files += 1;
        }
    }
    if (zent_files > 0 and sqlx_files > 0) return "mixed";
    if (zent_files > 0) return "zent";
    return "sqlx";
}

fn buildModuleContext(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    module_name: []const u8,
    format: ModuleContractFormat,
) ![]u8 {
    if (!isValidModuleName(module_name)) return error.InvalidModuleName;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var report = modulith.verify(io, allocator, .{ .root = dir }) catch |err| switch (err) {
        error.FileNotFound => modulith.Report{ .modules = &.{}, .findings = &.{} },
        else => return err,
    };
    defer report.deinit(allocator);

    const rel_modules = try std.fmt.allocPrint(aa, "src/modules/{s}", .{module_name});
    const rel_apps = try std.fmt.allocPrint(aa, "src/apps/{s}", .{module_name});

    var found: ?modulith.Module = null;
    for (report.modules) |m| {
        if (std.mem.eql(u8, m.name, module_name) or
            std.mem.eql(u8, m.dir, rel_modules) or
            std.mem.eql(u8, m.dir, rel_apps))
        {
            found = m;
            break;
        }
    }

    var mod_rel: []const u8 = undefined;
    var listed_public: []const []const u8 = &.{};
    var public_replace = false;
    var deps_list = std.ArrayList([]const u8).empty;

    if (found) |f| {
        mod_rel = f.dir;
        listed_public = f.public;
        public_replace = f.public_replace;
        for (f.deps) |d| try deps_list.append(aa, d);
    } else {
        // Module directory exists but had no parseable module.zig: probe directly.
        const abs_m = try std.fs.path.join(aa, &.{ dir, rel_modules });
        const abs_a = try std.fs.path.join(aa, &.{ dir, rel_apps });
        if (isExistingDir(io, abs_m)) {
            mod_rel = rel_modules;
        } else if (isExistingDir(io, abs_a)) {
            mod_rel = rel_apps;
        } else {
            return error.ModuleNotFound;
        }
        const mod_zig = try std.fs.path.join(aa, &.{ dir, mod_rel, "module.zig" });
        if (readOptional(aa, io, mod_zig)) |msrc| {
            const extracted = try module_contract.extractDependencies(aa, msrc);
            for (extracted) |d| try deps_list.append(aa, d);
        }
    }

    const mod_abs = try std.fs.path.join(aa, &.{ dir, mod_rel });
    const stack = try detectModuleStack(allocator, io, mod_abs);
    const pub_files = try computeModulePublicFiles(aa, io, mod_abs, listed_public, public_replace);

    var functions = std.ArrayList(module_contract.FnInfo).empty;
    var types_list = std.ArrayList([]const u8).empty;
    var routes_list = std.ArrayList(module_contract.RouteInfo).empty;

    for (pub_files) |pf| {
        const full = try std.fs.path.join(aa, &.{ mod_abs, pf });
        const content = readOptional(aa, io, full) orelse continue;
        const fns = try module_contract.extractPublicFunctions(aa, pf, content);
        for (fns) |f| try functions.append(aa, f);

        const ts = try module_contract.extractPublicTypes(aa, content);
        for (ts) |t| {
            if (!stringListContains(types_list.items, t)) try types_list.append(aa, t);
        }

        const rs = try module_contract.extractRoutes(aa, content);
        for (rs) |r| try routes_list.append(aa, r);
    }

    const c = module_contract.ModuleContract{
        .name = module_name,
        .stack = stack,
        .public_files = pub_files,
        .dependencies = deps_list.items,
        .functions = functions.items,
        .types = types_list.items,
        .routes = routes_list.items,
    };
    return switch (format) {
        .json => module_contract.renderJson(allocator, c),
        .compact => module_contract.renderCompact(allocator, c),
    };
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

fn jsonHasString(items: anytype, expected: anytype) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item.string, expected)) return true;
    }
    return false;
}

test "context --module summarizes public contract below quarter service size" {
    _ = @import("module_contract.zig");
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/user");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/user/module.zig", .data = "pub const info = .{ .name = \"user\", .dependencies = &.{ \"auth\", \"tenant\" } };\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/user/model.zig", .data = "pub const sql_tenant_column = \"tenant_id\";\npub const UserDto = struct { id: i64 };\npub const info = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/user/extra_api.zig", .data = "pub fn privateApiFileFn() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/user/persistence.zig", .data = "pub fn persistenceHiddenFn() void {}\n" });
    const api_src =
        \\pub const routes = [_]http.RouteSpec(S){
        \\    .{ .method = .GET, .path = "users/{id}", .handler = getUser, .meta = .{ .auth = .jwt, .permission = "user:read" } },
        \\    .{ .method = .POST, .path = "users", .handler = createUser, .meta = .{ .auth = .jwt } },
        \\};
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/user/api.zig", .data = api_src });
    var svc = std.ArrayList(u8).empty;
    defer svc.deinit(allocator);
    try svc.appendSlice(allocator,
        \\pub fn getUser(id: u64) !u64 { return id; }
        \\pub fn createUser(
        \\    name: []const u8,
        \\    age: u32,
        \\) !u32 {
        \\    _ = name;
        \\    return age;
        \\}
        \\pub const UserService = struct {
        \\    pub fn findActive(self: *UserService) u32 { _ = self; return 1; }
        \\};
        \\
    );
    var n: usize = 0;
    while (n < 600) : (n += 1) {
        const line = try std.fmt.allocPrint(allocator, "// filler {d}: SELECT secret_salary FROM payroll\nfn secretPrivateHelper{d}() void {{}}\n", .{ n, n });
        defer allocator.free(line);
        try svc.appendSlice(allocator, line);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/user/service.zig", .data = svc.items });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const dir = path_buf[0..dir_len];
    const json = try buildModuleContextJson(allocator, io, dir, "user");
    defer allocator.free(json);
    try std.testing.expect(json.len < svc.items.len / 4);
    try std.testing.expect(std.mem.indexOf(u8, json, "secretPrivateHelper") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "secret_salary") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "persistenceHiddenFn") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "privateApiFileFn") == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("user", root.get("name").?.string);
    try std.testing.expectEqualStrings("sqlx", root.get("stack").?.string);
    const pfiles = root.get("public_files").?.array.items;
    try std.testing.expect(jsonHasString(pfiles, "service.zig"));
    try std.testing.expect(jsonHasString(pfiles, "api.zig"));
    try std.testing.expect(jsonHasString(pfiles, "model.zig"));
    try std.testing.expect(!jsonHasString(pfiles, "persistence.zig"));
    try std.testing.expect(!jsonHasString(pfiles, "extra_api.zig"));
    const deps = root.get("dependencies").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), deps.len);
    try std.testing.expect(jsonHasString(deps, "auth"));
    try std.testing.expect(jsonHasString(deps, "tenant"));
    const fns = root.get("public_functions").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), fns.len);
    var saw_container = false;
    for (fns) |f| {
        const obj = f.object;
        const sig = obj.get("signature").?.string;
        try std.testing.expect(std.mem.indexOf(u8, sig, "{") == null);
        if (obj.get("container")) |cv| {
            if (std.mem.eql(u8, cv.string, "UserService")) saw_container = true;
        }
    }
    try std.testing.expect(saw_container);
    const types = root.get("public_types").?.array.items;
    try std.testing.expect(jsonHasString(types, "UserDto"));
    try std.testing.expect(!jsonHasString(types, "info"));
    const routes = root.get("routes").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), routes.len);
    try std.testing.expectEqualStrings("GET", routes[0].object.get("method").?.string);
    try std.testing.expectEqualStrings("users/{id}", routes[0].object.get("path").?.string);
    try std.testing.expectEqualStrings("jwt", routes[0].object.get("auth").?.string);
    try std.testing.expectEqualStrings("user:read", routes[0].object.get("permission").?.string);
    try std.testing.expect(routes[1].object.get("permission").? == .null);
    const compact = try buildModuleContextCompact(allocator, io, dir, "user");
    defer allocator.free(compact);
    try std.testing.expect(compact.len < svc.items.len / 4);
    try std.testing.expect(std.mem.indexOf(u8, compact, "module: user") != null);
    try std.testing.expect(std.mem.indexOf(u8, compact, "secretPrivateHelper") == null);
    try std.testing.expectError(error.ModuleNotFound, buildModuleContextJson(allocator, io, dir, "no_such_module"));
    try std.testing.expectError(error.InvalidModuleName, buildModuleContextJson(allocator, io, dir, "../escape"));
    try std.testing.expectEqual(@as(u8, 2), run(io, allocator, &.{"--module"}));
    try std.testing.expectEqual(@as(u8, 2), run(io, allocator, &.{ "--module=no_such_module_xyz", dir }));
}

test "context --module honors custom Module.public replace and src/apps lookup" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/billing");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/billing/module.zig", .data = "pub const info = .{ .name = \"billing\", .public = &.{\"facade.zig\"}, .public_mode = .replace };\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/billing/facade.zig", .data = "pub fn payInvoice() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/billing/service.zig", .data = "pub fn secretBillingServiceApi() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/billing/persistence.zig", .data = "pub fn billingPersistenceHidden() void {}\n" });
    try tmp.dir.createDirPath(io, "src/apps/ops");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/ops/module.zig", .data = "pub const info = .{ .name = \"ops\", .dependencies = &.{\"auth\"} };\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/ops/service.zig", .data = "pub fn pingOps() void {}\n" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const dir = path_buf[0..dir_len];
    const bjson = try buildModuleContextJson(allocator, io, dir, "billing");
    defer allocator.free(bjson);
    const bparsed = try std.json.parseFromSlice(std.json.Value, allocator, bjson, .{});
    defer bparsed.deinit();
    const broot = bparsed.value.object;
    const bfiles = broot.get("public_files").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), bfiles.len);
    try std.testing.expect(jsonHasString(bfiles, "facade.zig"));
    try std.testing.expect(std.mem.indexOf(u8, bjson, "payInvoice") != null);
    try std.testing.expect(std.mem.indexOf(u8, bjson, "secretBillingServiceApi") == null);
    try std.testing.expect(std.mem.indexOf(u8, bjson, "billingPersistenceHidden") == null);
    const ojson = try buildModuleContextJson(allocator, io, dir, "ops");
    defer allocator.free(ojson);
    try std.testing.expect(std.mem.indexOf(u8, ojson, "pingOps") != null);
}
