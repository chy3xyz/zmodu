//! `zmodu` — zmodu's code generator, project scaffold and doctor CLI.
//!
//! STRUCTURE:
//!   §1  Options & CLI helpers —— Command / GenOptions / WrittenFiles / OrmCli, path & identifier safety predicates, cliLog
//!   §2  Entry, dispatch & usage —— main, runCommand, case helpers, parseCommand, printUsage / printVersion
//!   §3  Commands —— upgrade · mcp · ai · deadcode · audit · graph · doctor · ci · runtime · saas · market · verify · diff · new · module · event · api
//!   §4  Project generators & safe file writes —— build.zig / .zon, AGENTS.md, main.zig, module/event/api skeletons, safeWrite
//!   §5  ORM code generation —— SQL parser, DB introspection (sqlite/postgres/mysql), module & zent generators, generate / orm
//!   §6  Migration (Flyway-style), health, config & test generators
//!   §7  Scaffold —— one-shot SQL → full project (+ ai-chat / agent / web4 / im / life / claude-skills)
//!   §8  Add —— append modules to an existing project, wireModulesIntoMainZig, scaffold main & tests
//!   §9  Tests
//!
//! Every section carries a matching `// ==== §N ... ====` anchor — `grep "==== §5"` jumps there.

// zmodu - Code generation tool for zmodu
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

/// Framework version from build.zig.zon, injected via build_options so the CLI
/// can never drift from the package version.
pub const ZMODU_VERSION: []const u8 = blk: {
    const v = build_options.version;
    break :blk std.fmt.comptimePrint("{d}.{d}.{d}", .{ v.major, v.minor, v.patch });
};
const Io = std.Io;
const orm_tpl = @import("orm_tpl.zig");
const mcp_server = @import("mcp_server.zig");

const verify_mod = @import("verify.zig");
const sql_diff = @import("sql_diff.zig");
const incremental = @import("incremental.zig");
const ai_cli = @import("ai_cli.zig");
const ai_audit = @import("ai_audit.zig");
const zent_cli = @import("zent_cli.zig");
const deadcode = @import("deadcode.zig");
const audit_mod = @import("audit.zig");
const graph_mod = @import("module_graph");
const doctor_mod = @import("doctor.zig");
const harden_mod = @import("harden.zig");
const runtime_mod = @import("runtime.zig");
const context_mod = @import("context.zig");
const check_sql_mod = @import("check_sql.zig");
const rule_docs_mod = @import("rule_docs.zig");
const mcp_check_mod = @import("mcp_check.zig");
const ai_templates = @import("ai_templates.zig");
const skill_cards = @import("skill_cards.zig");
const ci_mod = @import("ci.zig");
const saas_mod = @import("saas.zig");
const market_mod = @import("market.zig");
const life_mod = @import("life.zig");
const test_collection = @import("test_collection");

// ==== §1  Options & CLI helpers ====

const Command = enum {
    new,
    module,
    event,
    api,
    orm,
    generate,
    scaffold,
    add,
    migration,
    health,
    config,
    @"test",
    plugin,
    life,
    upgrade,
    mcp,
    verify,
    diff,
    ai,
    zent,
    audit,
    graph,
    doctor,
    harden,
    ci,
    saas,
    market,
    deadcode,
    runtime,
    context,
    check_sql,
    explain_rule,
    check,
    help,
    version,
};

const JsonStyle = enum { snake, camel };

const GenOptions = struct {
    dry_run: bool = false,
    force: bool = false,
    data_only: bool = false,
    split: bool = false,
    enable_events: bool = false,
    json_style: JsonStyle = .snake,
    with_transactions: bool = false,
    with_redis: bool = false,
    with_websocket: bool = false,
    /// SQL/model tenant column (`tenant_id` default, e.g. `app_id`).
    tenant_column: []const u8 = "tenant_id",
    /// DDL dialect for generated agent audit tables (`sqlite` / `postgres` / `mysql`).
    sql_dialect: []const u8 = "sqlite",
    /// `--with-auth`: generated CRUD routes carry RBAC permissions.
    with_auth: bool = false,
    /// Project root the manifest keys are relative to. Left `null` (the default)
    /// an existing file always goes to `<path>.gen.new`.
    manifest_root: ?[]const u8 = null,
    /// `.zmodu/generated_hashes.json` under `manifest_root`, loaded once per
    /// command by the entry point and carried here by pointer.
    manifest_files: ?*const std.StringHashMap([64]u8) = null,
    /// What this command generated, for the next manifest write.
    written: ?*WrittenFiles = null,
};

/// The files one command wrote to their real target (never the `.gen.new`
/// copies). This — not a tree walk — decides what the next manifest claims as
/// generated, so a pre-existing file of the user's is never adopted as ours.
const WrittenFiles = struct {
    paths: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *WrittenFiles, allocator: std.mem.Allocator) void {
        for (self.paths.items) |p| allocator.free(p);
        self.paths.deinit(allocator);
    }

    fn record(self: *WrittenFiles, allocator: std.mem.Allocator, path: []const u8) !void {
        const owned = try allocator.dupe(u8, path);
        self.paths.append(allocator, owned) catch |err| {
            allocator.free(owned);
            return err;
        };
    }
};

const OrmCli = struct {
    sql_path: ?[]const u8,
    out_dir: []const u8,
    forced_module: ?[]const u8,
    backend: []const u8,
    opts: GenOptions,
};

const ParseOrmCliResult = union(enum) {
    ok: OrmCli,
    err_unknown_flag: []const u8,
    err_missing_value: []const u8,
};

fn isOrmOptionLooking(token: []const u8) bool {
    return token.len > 0 and token[0] == '-';
}

fn parseOrmCli(args: []const []const u8) ParseOrmCliResult {
    var sql_path: ?[]const u8 = null;
    var out_dir: []const u8 = "src/modules";
    var forced_module: ?[]const u8 = null;
    var backend: []const u8 = "sqlx";
    var opts: GenOptions = .{};

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--sql")) {
            if (i + 1 >= args.len) return .{ .err_missing_value = "--sql" };
            const val = args[i + 1];
            if (isOrmOptionLooking(val)) return .{ .err_missing_value = "--sql" };
            sql_path = val;
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--out")) {
            if (i + 1 >= args.len) return .{ .err_missing_value = "--out" };
            const val = args[i + 1];
            if (isOrmOptionLooking(val)) return .{ .err_missing_value = "--out" };
            out_dir = val;
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--module")) {
            if (i + 1 >= args.len) return .{ .err_missing_value = "--module" };
            const val = args[i + 1];
            if (isOrmOptionLooking(val)) return .{ .err_missing_value = "--module" };
            forced_module = val;
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--backend")) {
            if (i + 1 >= args.len) return .{ .err_missing_value = "--backend" };
            const val = args[i + 1];
            if (isOrmOptionLooking(val)) return .{ .err_missing_value = "--backend" };
            backend = val;
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--dry-run")) {
            opts.dry_run = true;
        } else if (std.mem.eql(u8, args[i], "--force")) {
            opts.force = true;
        } else if (std.mem.eql(u8, args[i], "--data-only")) {
            opts.data_only = true;
        } else if (std.mem.eql(u8, args[i], "--split")) {
            opts.split = true;
        } else if (std.mem.eql(u8, args[i], "--json-style")) {
            if (i + 1 >= args.len) return .{ .err_missing_value = "--json-style" };
            const val = args[i + 1];
            if (isOrmOptionLooking(val)) return .{ .err_missing_value = "--json-style" };
            if (std.mem.eql(u8, val, "camel")) {
                opts.json_style = .camel;
            } else if (!std.mem.eql(u8, val, "snake")) {
                return .{ .err_unknown_flag = val };
            }
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--enable-events")) {
            opts.enable_events = true;
        } else if (std.mem.eql(u8, args[i], "--with-transactions")) {
            opts.with_transactions = true;
        } else if (std.mem.eql(u8, args[i], "--tenant-column")) {
            if (i + 1 >= args.len) return .{ .err_missing_value = "--tenant-column" };
            const val = args[i + 1];
            if (isOrmOptionLooking(val)) return .{ .err_missing_value = "--tenant-column" };
            if (!isSafeTenantColumnIdent(val)) return .{ .err_unknown_flag = val };
            opts.tenant_column = val;
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--with-auth")) {
            opts.with_auth = true;
        } else {
            return .{ .err_unknown_flag = args[i] };
        }
    }
    return .{ .ok = .{
        .sql_path = sql_path,
        .out_dir = out_dir,
        .forced_module = forced_module,
        .backend = backend,
        .opts = opts,
    } };
}

fn isSafeTenantColumnIdent(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    const c0 = name[0];
    if (!((c0 >= 'A' and c0 <= 'Z') or (c0 >= 'a' and c0 <= 'z') or c0 == '_')) return false;
    for (name[1..]) |c| {
        if (!((c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_')) return false;
    }
    if (saas_mod.isZigReserved(name)) return false;
    return true;
}

fn trimTrailingNewlines(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 0 and (s[end - 1] == '\n' or s[end - 1] == '\r')) end -= 1;
    return s[0..end];
}

/// Append a module-level footer (`};`) with exactly one newline of separation.
/// The per-table emitters all end in `\n\n`, which would leave a blank line
/// before the closing brace — `zig fmt` strips it, so emitting it makes the
/// generated project fail `zig fmt --check`.
fn appendFooter(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, footer: []const u8) !void {
    buf.items.len = trimTrailingNewlines(buf.items).len;
    try buf.appendSlice(allocator, "\n");
    try buf.appendSlice(allocator, footer);
}

/// Strip UTF-8 BOM (common from editors) and leading/trailing ASCII whitespace for SQL parsing.
fn stripUtf8BomAndTrimSql(s: []const u8) []const u8 {
    const bom = "\xEF\xBB\xBF";
    const after_bom = if (std.mem.startsWith(u8, s, bom)) s[bom.len..] else s;
    return std.mem.trim(u8, after_bom, " \t\r\n");
}

fn pathContainsDotDot(path: []const u8) bool {
    var it = std.mem.splitAny(u8, path, "/\\");
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        if (std.mem.eql(u8, seg, "..")) return true;
    }
    return false;
}

/// `--module` must be one path segment (no `/`, `\`, `.`, or `..`).
fn isSafeModuleDirName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.mem.eql(u8, name, ".")) return false;
    if (std.mem.indexOfAny(u8, name, "/\\") != null) return false;
    if (pathContainsDotDot(name)) return false;
    return true;
}

/// Template-inserted module names must also be a valid Zig identifier: a path
/// segment like `x" };\n...` is a single segment but pastes code into the
/// generated module.zig.
fn isSafeZigModuleName(name: []const u8) bool {
    return isSafeModuleDirName(name) and isSafeTenantColumnIdent(name);
}

/// Relative module path (`order` or subsystem `shop/order`): non-empty, no `\`,
/// no empty segments, no `.` or `..`.
fn isSafeModulePath(path: []const u8) bool {
    if (path.len == 0) return false;
    if (std.mem.indexOfScalar(u8, path, '\\') != null) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (!isSafeModuleDirName(seg)) return false;
    }
    return true;
}

/// SQL table/column identifier safe for generated SQL and Zig identifiers.
fn isSafeSqlIdent(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    const c0 = name[0];
    if (!((c0 >= 'A' and c0 <= 'Z') or (c0 >= 'a' and c0 <= 'z') or c0 == '_')) return false;
    for (name[1..]) |c| {
        if (!((c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_')) return false;
    }
    return true;
}

/// Config key safe to interpolate inside a double-quoted Zig string literal.
fn isSafeConfigKey(key: []const u8) bool {
    if (key.len == 0 or key.len > 128) return false;
    for (key) |c| {
        if (c == '"' or c == '\\' or c < 0x20 or c == 0x7f) return false;
    }
    return true;
}

/// Released tarball for `zmodu new` / `zmodu scaffold` projects. The tag is
/// derived from `ZMODU_VERSION` (itself from `build.zig.zon`) so it can never
/// drift from the framework release.
const zmodu_zon_url = "https://github.com/chy3xyz/zmodu/archive/refs/tags/v" ++ ZMODU_VERSION ++ ".tar.gz";

/// Content-addressed package hash — Zig 0.17 requires an explicit `.hash` for
/// URL dependencies, and the hash embeds the release version, so it is
/// release-specific and must be refreshed together with `build.zig.zon`.
/// Get it from `zig build --fetch` in a project using `zmodu_zon_url`: the
/// "expected .hash = ..." hint is printed verbatim. (`zig fetch <the same url>`
/// prints the same string directly and is what was used for the last refresh —
/// `--fetch` alone did not surface the hint unless the dependency was built.)
const zmodu_zon_hash = "zmodu-0.48.0-gBUSK_aR4ADitjfwd8dtWwcjMZvdMSl7kiIRTUtAS6ss";

comptime {
    // The pinned hash can only be computed **after** the tag for its version
    // exists (Zig hashes the tarball, the tarball comes from the tag). So right
    // after a version bump this constant still points at the previous release —
    // that is expected, not an error: a hard version check here blocks the
    // release itself (it blocked the release cut that introduced it). What is never acceptable is a
    // placeholder; the version lag is reported by `scripts/check-version.sh` as a
    // WARN, with the exact refresh command.
    // Shape: `zmodu-<version>-<payload>`. Split after the **second** dash —
    // the payload itself may contain dashes (Zig's hash alphabet uses them, e.g.
    // `…U40vs6AhTwAVWt-e_i_FWi2M0zEa4AuEC3fVPonQt1-Q`), so `lastIndexOfScalar`
    // would cut it down to its tail and misreport a real hash as a placeholder.
    const first = std.mem.indexOfScalar(u8, zmodu_zon_hash, '-') orelse
        @compileError("zmodu_zon_hash must look like `zmodu-<version>-<payload>`");
    const second = std.mem.indexOfScalarPos(u8, zmodu_zon_hash, first + 1, '-') orelse
        @compileError("zmodu_zon_hash must look like `zmodu-<version>-<payload>`");
    const payload = zmodu_zon_hash[second + 1 ..];
    var distinct = false;
    for (payload) |c| {
        if (c != payload[0]) distinct = true;
    }
    if (payload.len < 16 or !distinct) {
        @compileError("zmodu_zon_hash is a placeholder — run `zig build --fetch` in a project using " ++
            "`zmodu_zon_url` and paste the `expected .hash = ...` value it prints");
    }
}

/// Set by `cliLog` whenever an error-level line is emitted, so `main` can tell
/// whether the failing command already explained itself instead of printing the
/// bare error name (see the catch-all in `main`).
var error_reported: bool = false;

/// Set from `main` so `psql` children inherit the process environment plus
/// `PGPASSWORD`. Tests leave this null and clone `std.testing.environ`.
var cli_environ_map: ?*const std.process.Environ.Map = null;

fn cliLog(
    comptime message_level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (message_level == .err) error_reported = true;
    std.log.defaultLog(message_level, scope, format, args);
}

pub const std_options: std.Options = .{ .logFn = cliLog };

// ==== §2  Entry, dispatch & usage ====

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    var args = std.ArrayList([]const u8).empty;
    defer args.deinit(allocator);
    {
        // Windows args need an allocator (UTF-16 -> UTF-8); init() is a
        // compile error there.
        var iter = try init.minimal.args.iterateAllocator(allocator);
        defer iter.deinit();
        while (iter.next()) |arg| {
            try args.append(allocator, arg);
        }
    }

    if (args.items.len < 2) {
        printUsage();
        return;
    }

    const command = parseCommand(args.items[1]) orelse {
        std.log.err("Unknown command: {s}", .{args.items[1]});
        printUsage();
        std.process.exit(1);
    };

    const home = if (init.environ_map.get("HOME")) |v| v else "";
    cli_environ_map = init.environ_map;
    runCommand(init.io, allocator, command, args.items[2..], home) catch |err| switch (err) {
        error.CliUsage => std.process.exit(2),
        error.RefuseOverwrite => std.process.exit(3),
        error.VerifyFailed => std.process.exit(1),
        else => |e| {
            // User-level failure (missing file, unwritable output dir, …).
            // Returning it from `main` would print an error return trace whose
            // frames are std internals; report one line instead.
            if (!error_reported) std.log.err("{s}", .{@errorName(e)});
            std.process.exit(1);
        },
    };
}

fn runCommand(io: std.Io, allocator: std.mem.Allocator, command: Command, cmd_args: []const []const u8, home: []const u8) !void {
    switch (command) {
        .new => try cmdNew(io, allocator, cmd_args),
        .module => try cmdModule(io, allocator, cmd_args),
        .event => try cmdEvent(io, allocator, cmd_args),
        .api => try cmdApi(io, allocator, cmd_args),
        .orm => try cmdOrm(io, allocator, cmd_args),
        .generate => try cmdGenerate(io, allocator, cmd_args),
        .scaffold => try cmdScaffold(io, allocator, cmd_args),
        .add => try cmdAdd(io, allocator, cmd_args),
        .migration => try cmdMigration(io, allocator, cmd_args),
        .health => try cmdHealth(io, allocator, cmd_args),
        .config => try cmdConfig(io, allocator, cmd_args),
        .@"test" => try cmdTest(io, allocator, cmd_args),
        .plugin => try cmdPlugin(io, allocator, cmd_args),
        .life => try cmdLife(io, allocator, cmd_args),
        .upgrade => try cmdUpgrade(io, allocator, cmd_args, home),
        .mcp => try cmdMcp(io, allocator, cmd_args),
        .verify => try cmdVerify(io, allocator, cmd_args),
        .diff => try cmdDiff(io, allocator, cmd_args),
        .ai => try cmdAi(io, allocator, cmd_args),
        .zent => cmdZent(io, allocator, cmd_args),
        .audit => cmdAudit(io, allocator, cmd_args),
        .graph => try cmdGraph(io, allocator, cmd_args),
        .doctor => cmdDoctor(io, allocator, cmd_args),
        .harden => cmdHarden(io, allocator, cmd_args),
        .ci => cmdCi(io, allocator, cmd_args),
        .saas => try cmdSaas(io, allocator, cmd_args),
        .market => cmdMarket(io, allocator, cmd_args),
        .deadcode => cmdDeadcode(io, allocator, cmd_args),
        .runtime => cmdRuntime(io, allocator, cmd_args),
        .context => cmdContext(io, allocator, cmd_args),
        .check_sql => cmdCheckSql(io, allocator, cmd_args),
        .explain_rule => try cmdExplainRule(io, allocator, cmd_args),
        .check => try cmdCheck(io, allocator, cmd_args),
        .help => {
            if (cmd_args.len != 0) {
                std.log.err("`zmodu help` does not accept arguments (got {d}).", .{cmd_args.len});
                return error.CliUsage;
            }
            printUsage();
        },
        .version => {
            if (cmd_args.len != 0) {
                std.log.err("`zmodu version` does not accept arguments (got {d}).", .{cmd_args.len});
                return error.CliUsage;
            }
            printVersion();
        },
    }
}

fn toPascalCase(allocator: std.mem.Allocator, input: []const u8) ![]const u8 {
    var result = try allocator.alloc(u8, input.len);
    errdefer allocator.free(result);
    var i: usize = 0;
    var j: usize = 0;
    var capitalize = true;
    while (i < input.len) : (i += 1) {
        const c = input[i];
        if (c == '-' or c == '_' or c == '/') {
            capitalize = true;
        } else if (capitalize) {
            result[j] = std.ascii.toUpper(c);
            j += 1;
            capitalize = false;
        } else {
            result[j] = c;
            j += 1;
        }
    }
    return try allocator.realloc(result, j);
}

fn toCamelCase(allocator: std.mem.Allocator, input: []const u8) ![]const u8 {
    var result = try allocator.alloc(u8, input.len);
    errdefer allocator.free(result);
    var i: usize = 0;
    var j: usize = 0;
    var capitalize = false;
    while (i < input.len) : (i += 1) {
        const c = input[i];
        if (c == '-' or c == '_' or c == '/') {
            capitalize = true;
        } else if (capitalize) {
            result[j] = std.ascii.toUpper(c);
            j += 1;
            capitalize = false;
        } else {
            result[j] = c;
            j += 1;
        }
    }
    return try allocator.realloc(result, j);
}

fn toSnakeCase(allocator: std.mem.Allocator, input: []const u8) ![]const u8 {
    var result = try allocator.alloc(u8, input.len);
    errdefer allocator.free(result);
    var j: usize = 0;
    for (input) |c| {
        if (c == '-') {
            result[j] = '_';
            j += 1;
        } else {
            result[j] = c;
            j += 1;
        }
    }
    return try allocator.realloc(result, j);
}

/// `build.zig.zon` `.name` must be a valid Zig identifier (enum literal suffix).
fn packageNameForZon(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var list: std.ArrayList(u8) = std.ArrayList(u8).empty;
    defer list.deinit(allocator);
    for (raw) |c| {
        if (c == '-' or c == ' ') {
            try list.append(allocator, '_');
        } else if (std.ascii.isAlphanumeric(c) or c == '_') {
            try list.append(allocator, std.ascii.toLower(c));
        }
    }
    if (list.items.len == 0) return try allocator.dupe(u8, "app");
    if (std.ascii.isDigit(list.items[0])) try list.insert(allocator, 0, '_');
    return try list.toOwnedSlice(allocator);
}

fn parseCommand(cmd: []const u8) ?Command {
    if (std.mem.eql(u8, cmd, "new")) return .new;
    if (std.mem.eql(u8, cmd, "module")) return .module;
    if (std.mem.eql(u8, cmd, "event")) return .event;
    if (std.mem.eql(u8, cmd, "api")) return .api;
    if (std.mem.eql(u8, cmd, "orm")) return .orm;
    if (std.mem.eql(u8, cmd, "generate")) return .generate;
    if (std.mem.eql(u8, cmd, "scaffold")) return .scaffold;
    if (std.mem.eql(u8, cmd, "add")) return .add;
    if (std.mem.eql(u8, cmd, "migration")) return .migration;
    if (std.mem.eql(u8, cmd, "migrate")) return .migration;
    if (std.mem.eql(u8, cmd, "health")) return .health;
    if (std.mem.eql(u8, cmd, "config")) return .config;
    if (std.mem.eql(u8, cmd, "test")) return .@"test";
    if (std.mem.eql(u8, cmd, "plugin")) return .plugin;
    if (std.mem.eql(u8, cmd, "life")) return .life;
    if (std.mem.eql(u8, cmd, "upgrade")) return .upgrade;
    if (std.mem.eql(u8, cmd, "mcp")) return .mcp;
    if (std.mem.eql(u8, cmd, "verify")) return .verify;
    if (std.mem.eql(u8, cmd, "diff")) return .diff;
    if (std.mem.eql(u8, cmd, "audit")) return .audit;
    if (std.mem.eql(u8, cmd, "graph")) return .graph;
    if (std.mem.eql(u8, cmd, "doctor")) return .doctor;
    if (std.mem.eql(u8, cmd, "harden")) return .harden;
    if (std.mem.eql(u8, cmd, "ci")) return .ci;
    if (std.mem.eql(u8, cmd, "saas")) return .saas;
    if (std.mem.eql(u8, cmd, "market")) return .market;
    if (std.mem.eql(u8, cmd, "ai")) return .ai;
    if (std.mem.eql(u8, cmd, "zent")) return .zent;
    if (std.mem.eql(u8, cmd, "deadcode")) return .deadcode;
    if (std.mem.eql(u8, cmd, "runtime")) return .runtime;
    if (std.mem.eql(u8, cmd, "context")) return .context;
    if (std.mem.eql(u8, cmd, "check-sql")) return .check_sql;
    if (std.mem.eql(u8, cmd, "explain-rule")) return .explain_rule;
    if (std.mem.eql(u8, cmd, "check")) return .check;
    if (std.mem.eql(u8, cmd, "help")) return .help;
    if (std.mem.eql(u8, cmd, "version")) return .version;
    if (std.mem.eql(u8, cmd, "--help")) return .help;
    if (std.mem.eql(u8, cmd, "--version")) return .version;
    if (std.mem.eql(u8, cmd, "-h")) return .help;
    if (std.mem.eql(u8, cmd, "-v")) return .version;
    return null;
}

fn printUsage() void {
    const usage =
        \\zmodu - Code generation tool for zmodu
        \\
        \\Usage:
        \\  zmodu <command> [options]
        \\
        \\Commands:
        \\  new <name>      Create new zmodu project
        \\  module <name>   Generate module boilerplate
        \\  event <name>    Generate event handler
        \\  api <name>      Generate API endpoint
        \\  orm             Generate ORM modules from SQL (auto-groups by prefix)
        \\  scaffold        One-shot: SQL -> full project with wiring
        \\  migration <n>   Generate Flyway-style migration file (V{timestamp}__{name}.sql)
        \\  health          Generate health check endpoint boilerplate
        \\  config          Generate ExternalizedConfig validator boilerplate
        \\  test <module>   Generate integration test scaffolding
        \\  plugin         List/manage stub plugins (migration gap filler)
        \\  life           Issue & release tracking + evolutionary memory (.life/)
        \\  upgrade        Upgrade zmodu to latest (git pull + zig build)
        \\  mcp            Start MCP server (for AI agent integration)
        \\  verify [dir]   Verify project compiles and has correct structure (--json; -h for the module layout rule)
        \\  diff <old> <new>  Compare two SQL files, show table-level changes
        \\  ai                AI skill registry: export-skills | openapi | audit
        \\  zent              Forward to zent CLI: gen-schema | check-sql
        \\  audit [dir]       Best-practice audit: architecture rules + business lint
        \\  check-sql [dir]   Offline SQL placeholder / $N checker (--json, optional --db + --prepare)
        \\  explain-rule <id>  Explain an audit rule (exact condition, examples, fix_hint, ignore syntax)
        \\  check [dir]         Aggregate audit (new-only) + doctor gates into one compact JSON (--build, --harden)
        \\  graph [dir]       Render module dependency graph (Mermaid; --dot, --out <file>)
        \\  doctor [dir]      Architecture health: graph + imports + wiring (exit 1 on errors)
        \\  harden [dir]      Performance and security best-practice scan (exit 1 on blocking findings)
        \\  ci [dir]          One-shot gate: build + fmt + test + verify + audit + deadcode + doctor + harden (--skip-tests skips tests)
        \\  saas <model.json>  SaaS backend module from a business model (org-scoped)
        \\  market             Curated module catalog: list | search <q> | info <id>
        \\  deadcode          Scan for unused declarations (dead code)
        \\  runtime [dir]     Static runtime wiring: workers + capacities, primitives,
        \\                    timer sites, recorder/trace, clock (--json)
        \\  context [dir]     Machine-readable project map: data stack, modules,
        \\                    rules, templates and gates (for AI agents / MCP)
        \\  generate <t>   Alias: generate module|event|api|orm [...]
        \\  help            Show help
        \\  version         Show version
        \\
        \\Examples:
        \\  zmodu new myapp
        \\  zmodu module user
        \\  zmodu module user --dry-run
        \\  zmodu event order-created
        \\  zmodu api users
        \\  zmodu orm --sql schema.sql --out src/modules
        \\  zmodu orm --sql schema.sql --out src/modules --module <name> --force
        \\  zmodu scaffold --sql schema.sql --name myapp
        \\  zmodu scaffold --sql schema.sql --name myapp --out ./myproject
        \\  zmodu scaffold --from-db postgresql://user@host/db --name myapp
        \\  zmodu scaffold --from-db /path/to/db.sqlite --name myapp
        \\  zmodu scaffold --sql schema.sql --from-db sqlite:///db --name myapp
        \\  zmodu scaffold --sql schema.sql --name myapp --tenant-column app_id
        \\  zmodu orm --sql schema.sql --out src/modules --tenant-column app_id
        \\  zmodu migration add-users-table
        \\  zmodu migration add-index --dir src/migrations
        \\  zmodu health --out src/modules/app
        \\  zmodu config --keys DB_HOST,DB_PORT,DB_NAME
        \\  zmodu test user
        \\
        \\Flags (where supported):
        \\  --dry-run   Preview writes / mkdir; no files created
        \\  --data-only  Only generate model.zig + persistence.zig (not service/api/module/root)
        \\  --force     Overwrite existing generated files (default: refuse)
        \\
        \\Exit codes: 0 success, 1 unknown command or I/O, 2 invalid arguments, 3 refuse overwrite (use --force)
        \\
    ;
    std.log.info("{s}", .{usage});
}

fn printVersion() void {
    std.log.info("zmodu v{s}", .{ZMODU_VERSION});
}

// ==== §3  Commands ====

fn cmdUpgrade(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8, home: []const u8) !void {
    if (args.len > 0 and (std.mem.eql(u8, args[0], "-h") or std.mem.eql(u8, args[0], "--help"))) {
        std.log.info("usage: zmodu upgrade", .{});
        return;
    }
    if (args.len > 0) {
        if (!builtin.is_test) std.log.err("Unexpected argument for `zmodu upgrade`: {s}", .{args[0]});
        return error.CliUsage;
    }

    // Resolve zmodu source directory
    var src_dir: ?[]const u8 = null;
    defer if (src_dir) |d| allocator.free(d);

    // 1. Check if current directory is zmodu source
    const zon_check = std.Io.Dir.cwd().readFileAlloc(io, "build.zig.zon", allocator, std.Io.Limit.limited(4096));
    if (zon_check) |z| {
        defer allocator.free(z);
        if (std.mem.indexOf(u8, z, ".zmodu") != null) {
            const git_check = std.Io.Dir.cwd().readFileAlloc(io, ".git/HEAD", allocator, std.Io.Limit.limited(1));
            if (git_check) |gc| {
                allocator.free(gc);
                src_dir = try allocator.dupe(u8, ".");
            } else |_| {}
        }
    } else |_| {}

    // 2. Try HOME-relative common paths
    if (src_dir == null) {
        const candidates = [_][]const u8{
            "w4_proj/zig_ws/zmodu",
            "zmodu",
            "src/zmodu",
        };
        for (candidates) |c| {
            const p = try allocator.print("{s}/{s}", .{ home, c });
            const git_head = allocator.print("{s}/.git/HEAD", .{p}) catch |err| {
                allocator.free(p);
                return err;
            };
            defer allocator.free(git_head);
            const found = std.Io.Dir.cwd().readFileAlloc(io, git_head, allocator, std.Io.Limit.limited(64));
            if (found) |content| {
                allocator.free(content);
                src_dir = p;
                break;
            } else |_| {
                allocator.free(p);
            }
        }
    }

    if (src_dir == null) {
        std.log.err("Cannot find zmodu source. cd to zmodu dir or clone it first.", .{});
        std.log.info("  git clone https://github.com/chy3xyz/zmodu.git && cd zmodu && zig build", .{});
        return error.UpgradeFailed;
    }

    std.log.info("Upgrading zmodu from {s}...", .{src_dir.?});

    // git pull
    const pull_result = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "-C", src_dir.?, "pull", "origin", "main" },
    });
    defer allocator.free(pull_result.stdout);
    defer allocator.free(pull_result.stderr);
    if (pull_result.term != .exited or pull_result.term.exited != 0) {
        std.log.err("git pull failed: {s}", .{pull_result.stderr});
        return error.UpgradeFailed;
    }
    std.log.info("{s}", .{std.mem.trim(u8, pull_result.stdout, " \n\r")});

    // zig build
    const build_result = try std.process.run(allocator, io, .{
        .argv = &.{ "zig", "build" },
        .cwd = .{ .path = src_dir.? },
    });
    defer allocator.free(build_result.stdout);
    defer allocator.free(build_result.stderr);
    if (build_result.term != .exited or build_result.term.exited != 0) {
        std.log.err("zig build failed: {s}", .{build_result.stderr});
        return error.UpgradeFailed;
    }

    const bin = try allocator.print("{s}/zig-out/bin/zmodu", .{src_dir.?});
    defer allocator.free(bin);
    std.log.info("zmodu upgraded. Install: cp {s} ~/.local/bin/zmodu", .{bin});
}

fn cmdMcp(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len > 0 and (std.mem.eql(u8, args[0], "-h") or std.mem.eql(u8, args[0], "--help"))) {
        std.log.info("usage: zmodu mcp", .{});
        return;
    }
    if (args.len > 0) {
        if (!builtin.is_test) std.log.err("Unexpected argument for `zmodu mcp`: {s}", .{args[0]});
        return error.CliUsage;
    }
    try mcp_server.start(io, allocator);
}

fn cmdAi(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    const ai_usage = "usage: zmodu ai export-skills [--out <file>] | zmodu ai openapi --in <skills.json> [--out <file>] | zmodu ai audit [--json] [dir]";
    if (args.len == 0 or std.mem.eql(u8, args[0], "-h") or std.mem.eql(u8, args[0], "--help")) {
        std.log.err("{s}", .{ai_usage});
        if (args.len == 0) return error.CliUsage;
        return;
    }
    if (std.mem.eql(u8, args[0], "audit")) {
        const code = ai_audit.run(io, allocator, args[1..]);
        if (code != 0) std.process.exit(code);
        return;
    }
    if (std.mem.eql(u8, args[0], "export-skills")) {
        var out_path: ?[]const u8 = null;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--out")) {
                if (i + 1 >= args.len or (args[i + 1].len > 0 and args[i + 1][0] == '-')) {
                    if (!builtin.is_test) {
                        std.log.err("Missing value after --out. Usage: zmodu ai export-skills [--out <file>]", .{});
                    }
                    return error.CliUsage;
                }
                out_path = args[i + 1];
                i += 1;
            } else {
                std.log.err("Unknown option for `zmodu ai export-skills`: {s}. Usage: zmodu ai export-skills [--out <file>]", .{args[i]});
                return error.CliUsage;
            }
        }
        if (out_path) |p| {
            if (pathContainsDotDot(p)) {
                if (!builtin.is_test) std.log.err("Output path must not contain '..': {s}", .{p});
                return error.CliUsage;
            }
            if (fileExists(io, p)) {
                if (!builtin.is_test) std.log.err("File already exists: {s}", .{p});
                return error.RefuseOverwrite;
            }
        }
        try ai_cli.exportSkills(io, allocator, out_path);
    } else if (std.mem.eql(u8, args[0], "openapi")) {
        var in_path: ?[]const u8 = null;
        var out_path: ?[]const u8 = null;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--in")) {
                if (i + 1 >= args.len or (args[i + 1].len > 0 and args[i + 1][0] == '-')) {
                    if (!builtin.is_test) {
                        std.log.err("Missing value after --in. Usage: zmodu ai openapi --in <skills.json> [--out <file>]", .{});
                    }
                    return error.CliUsage;
                }
                in_path = args[i + 1];
                i += 1;
            } else if (std.mem.eql(u8, args[i], "--out")) {
                if (i + 1 >= args.len or (args[i + 1].len > 0 and args[i + 1][0] == '-')) {
                    if (!builtin.is_test) {
                        std.log.err("Missing value after --out. Usage: zmodu ai openapi --in <skills.json> [--out <file>]", .{});
                    }
                    return error.CliUsage;
                }
                out_path = args[i + 1];
                i += 1;
            } else {
                std.log.err("Unknown option for `zmodu ai openapi`: {s}. Usage: zmodu ai openapi --in <skills.json> [--out <file>]", .{args[i]});
                return error.CliUsage;
            }
        }
        const input = in_path orelse {
            std.log.err("zmodu ai openapi requires --in <skills.json>", .{});
            return error.CliUsage;
        };
        if (out_path) |p| {
            if (pathContainsDotDot(p)) {
                if (!builtin.is_test) std.log.err("Output path must not contain '..': {s}", .{p});
                return error.CliUsage;
            }
            if (fileExists(io, p)) {
                if (!builtin.is_test) std.log.err("File already exists: {s}", .{p});
                return error.RefuseOverwrite;
            }
        }
        try ai_cli.openapi(io, allocator, input, out_path);
    } else {
        std.log.err("unknown zmodu ai subcommand: {s}", .{args[0]});
        std.log.err("{s}", .{ai_usage});
        return error.CliUsage;
    }
}

fn cmdZent(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) void {
    const code = zent_cli.run(io, allocator, args);
    if (code != 0) std.process.exit(code);
}

fn cmdDeadcode(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) void {
    const code = deadcode.run(io, allocator, args);
    if (code != 0) std.process.exit(code);
}

fn cmdAudit(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) void {
    const code = audit_mod.run(io, allocator, args);
    if (code != 0) std.process.exit(code);
}

/// `zmodu graph [dir] [--out <file>] [--dot]` — the module dependency graph as
/// Mermaid (default, renders in Markdown) or Graphviz DOT (`--dot`, `dot -Tsvg`).
/// Both formats go through the same `--out`.
fn cmdGraph(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    var dir: []const u8 = ".";
    var saw_dir = false;
    var out_path: ?[]const u8 = null;
    var dot = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--out")) {
            if (i + 1 >= args.len or (args[i + 1].len > 0 and args[i + 1][0] == '-')) {
                if (!builtin.is_test) {
                    std.log.err("Missing value after --out. Usage: zmodu graph [dir] [--out <file>] [--dot]", .{});
                }
                return error.CliUsage;
            }
            i += 1;
            out_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--dot")) {
            dot = true;
        } else if (args[i].len > 0 and args[i][0] == '-') {
            std.log.err("Unknown option for `zmodu graph`: {s}. Usage: zmodu graph [dir] [--out <file>] [--dot]", .{args[i]});
            return error.CliUsage;
        } else {
            if (!std.mem.eql(u8, dir, ".") or saw_dir) {
                if (!builtin.is_test) std.log.err("Unexpected argument for `zmodu graph`: {s}", .{args[i]});
                return error.CliUsage;
            }
            saw_dir = true;
            dir = args[i];
        }
    }

    var dir_handle = std.Io.Dir.cwd().openDir(io, dir, .{}) catch |err| {
        if (!builtin.is_test) std.log.err("Cannot open project dir '{s}': {s}", .{ dir, @errorName(err) });
        return err;
    };
    dir_handle.close(io);

    const rendered = if (dot)
        try renderDotGraph(io, allocator, dir)
    else
        try audit_mod.renderMermaid(io, allocator, dir);
    defer allocator.free(rendered);
    if (out_path) |p| {
        if (pathContainsDotDot(p)) {
            if (!builtin.is_test) std.log.err("Output path must not contain '..': {s}", .{p});
            return error.CliUsage;
        }
        if (fileExists(io, p)) {
            if (!builtin.is_test) std.log.err("File already exists: {s}", .{p});
            return error.RefuseOverwrite;
        }
        const file = try std.Io.Dir.cwd().createFile(io, p, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, rendered);
        std.log.info("module graph written to {s}", .{p});
    } else {
        var out_buf: [4096]u8 = undefined;
        var out_file = std.Io.File.stdout();
        var out_writer = out_file.writer(io, &out_buf);
        const stdout = &out_writer.interface;
        try stdout.writeAll(rendered);
        try stdout.flush();
    }
}

/// DOT for a scanned project: collect the module declarations, then hand the
/// nodes to `core/ModuleGraph.renderDot` — the same renderer `zmodu doctor`
/// uses, so CLI and framework cannot drift.
fn renderDotGraph(io: std.Io, allocator: std.mem.Allocator, project_dir: []const u8) ![]const u8 {
    var modules = std.ArrayList(audit_mod.ModuleRec).empty;
    defer {
        for (modules.items) |*m| m.deinit(allocator);
        modules.deinit(allocator);
    }
    try audit_mod.collectModules(io, allocator, project_dir, &modules);
    return dotFromModules(allocator, modules.items);
}

/// Pure half of `renderDotGraph`: node/edge set from the module records, no
/// filesystem. Edges are filtered to known modules so DOT and Mermaid (`audit`'s
/// `renderMermaid`) describe the same graph; a dependency on a module that does
/// not exist is `doctor`'s finding, not a phantom node here.
fn dotFromModules(allocator: std.mem.Allocator, modules: []const audit_mod.ModuleRec) ![]const u8 {
    const nodes = try allocator.alloc(graph_mod.Node, modules.len);
    defer allocator.free(nodes);
    var filled: usize = 0;
    defer for (nodes[0..filled]) |n| allocator.free(n.dependencies);

    var edges = std.ArrayList([]const u8).empty;
    defer edges.deinit(allocator);
    for (modules, 0..) |m, i| {
        edges.clearRetainingCapacity();
        for (m.deps) |d| {
            for (modules) |other| {
                if (std.mem.eql(u8, other.name, d)) {
                    try edges.append(allocator, d);
                    break;
                }
            }
        }
        nodes[i] = .{
            .name = m.name,
            .description = m.description,
            .dependencies = try allocator.dupe([]const u8, edges.items),
            .is_internal = m.is_internal,
        };
        filled += 1;
    }

    var writer = std.Io.Writer.Allocating.init(allocator);
    errdefer writer.deinit();
    graph_mod.renderDot(.{ .nodes = nodes }, &writer.writer) catch |err| switch (err) {
        // `Writer.Allocating` only fails by allocation; std surfaces that as
        // `WriteFailed`, so map it back to the real cause for callers. Exhaustive
        // on purpose: a new renderDot error forces a review here.
        error.WriteFailed => return error.OutOfMemory,
    };
    // Keeps ownership in `writer` on failure, so the errdefer above frees it.
    return writer.toOwnedSlice();
}

fn cmdDoctor(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) void {
    const code = doctor_mod.run(io, allocator, args);
    if (code != 0) std.process.exit(code);
}

fn cmdHarden(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) void {
    const code = harden_mod.run(io, allocator, args);
    if (code != 0) std.process.exit(code);
}

fn cmdCi(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) void {
    const code = ci_mod.run(io, allocator, args);
    if (code != 0) std.process.exit(code);
}

/// `zmodu runtime [dir] [--json]` — the runtime wiring a project declares, read
/// statically (worker spawns + mailbox capacities and modes, pool declarations,
/// mailbox/queue primitives, timer call sites, recorder/trace references, clock
/// selection). It reads source only: live queue depth / dropped_full /
/// timer_lag_ms and the pool's own counters live in `Runtime.MetricsBridge` —
/// scrape `/metrics` (docs/reference/RUNTIME.md §8).
fn cmdRuntime(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) void {
    const code = runtime_mod.run(io, allocator, args);
    if (code != 0) std.process.exit(code);
}

/// `zmodu context [dir]` — JSON project map for AI agents.
fn cmdContext(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) void {
    const code = context_mod.run(io, allocator, args);
    if (code != 0) std.process.exit(code);
}

fn cmdCheck(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    var dir: []const u8 = ".";
    var include_build = false;
    var include_harden = false;
    var saw_dir = false;
    for (args) |a| {
        if (std.mem.eql(u8, a, "--build")) {
            include_build = true;
        } else if (std.mem.eql(u8, a, "--harden")) {
            include_harden = true;
        } else if (std.mem.eql(u8, a, "--json")) {
            continue;
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            try writeStdoutLine(io, "usage: zmodu check [dir] [--json] [--build] [--harden]");
            return;
        } else if (a.len > 0 and a[0] == '-') {
            std.log.err("unknown flag for zmodu check: {s}", .{a});
            return error.CliUsage;
        } else {
            if (saw_dir) return error.CliUsage;
            dir = a;
            saw_dir = true;
        }
    }
    const json = try mcp_check_mod.runCheck(io, allocator, dir, .{ .include_build = include_build, .include_harden = include_harden });
    defer allocator.free(json);
    try writeStdoutLine(io, json);
    if (!std.mem.startsWith(u8, json, "{\"pass\":true")) std.process.exit(1);
}

fn cmdCheckSql(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) void {
    const code = check_sql_mod.run(io, allocator, args);
    if (code != 0) std.process.exit(code);
}

fn cmdExplainRule(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len == 0 or std.mem.eql(u8, args[0], "-h") or std.mem.eql(u8, args[0], "--help")) {
        std.debug.print("usage: zmodu explain-rule <rule_id|--list>\n", .{});
        if (args.len == 0) return error.CliUsage;
        return;
    }
    if (std.mem.eql(u8, args[0], "--list")) {
        const list_json = try rule_docs_mod.allIdsJson(allocator);
        defer allocator.free(list_json);
        try writeStdoutLine(io, list_json);
        return;
    }
    if (args.len != 1) return error.CliUsage;
    const doc_json = try rule_docs_mod.explainJson(allocator, args[0]);
    if (doc_json) |j| {
        defer allocator.free(j);
        try writeStdoutLine(io, j);
        return;
    }
    std.log.err("unknown rule id '{s}'; pass --list to see supported ids", .{args[0]});
    return error.CliUsage;
}

fn writeStdoutLine(io: std.Io, text: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var f = std.Io.File.stdout();
    var w = f.writer(io, &buf);
    try w.interface.writeAll(text);
    try w.interface.writeAll("\n");
    try w.interface.flush();
}

/// `zmodu saas <model.json> [--out <dir>] [--tenant-column <col>] [--dialect <sqlite|postgres|mysql>] [--dry-run] [--force]`
/// — emit an org-scoped schema from a business model and feed it to the
/// canonical `zmodu orm` pipeline (model/persistence/service/api + routes).
fn cmdSaas(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len > 0 and (std.mem.eql(u8, args[0], "-h") or std.mem.eql(u8, args[0], "--help"))) {
        std.log.info("Usage: zmodu saas <model.json> [--out <dir>] [--tenant-column <col>] [--dialect <sqlite|postgres|mysql>] [--dry-run] [--force]", .{});
        return;
    }
    if (args.len == 0 or args[0].len == 0) {
        std.log.err("Usage: zmodu saas <model.json> [--out <dir>] [--tenant-column <col>] [--dialect <sqlite|postgres|mysql>] [--dry-run] [--force]", .{});
        return error.CliUsage;
    }
    const model_path = args[0];
    var out_dir: []const u8 = "src/modules";
    var tenant_col: []const u8 = "org_id";
    // The generated schema is applied by the app, so the default stays SQLite
    // (what this command always emitted) and the flag opts into a server.
    var dialect: saas_mod.Dialect = .sqlite;
    var dry_run = false;
    var force = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--out")) {
            if (i + 1 >= args.len or (args[i + 1].len > 0 and args[i + 1][0] == '-')) {
                if (!builtin.is_test) {
                    std.log.err("Missing value after --out. Usage: zmodu saas <model.json> [--out <dir>] [--tenant-column <col>] [--dialect <sqlite|postgres|mysql>] [--dry-run] [--force]", .{});
                }
                return error.CliUsage;
            }
            i += 1;
            out_dir = args[i];
        } else if (std.mem.eql(u8, args[i], "--tenant-column")) {
            if (i + 1 >= args.len or (args[i + 1].len > 0 and args[i + 1][0] == '-')) {
                if (!builtin.is_test) {
                    std.log.err("Missing value after --tenant-column. Usage: zmodu saas <model.json> [--out <dir>] [--tenant-column <col>]", .{});
                }
                return error.CliUsage;
            }
            i += 1;
            tenant_col = args[i];
        } else if (std.mem.eql(u8, args[i], "--dialect")) {
            if (i + 1 >= args.len or (args[i + 1].len > 0 and args[i + 1][0] == '-')) {
                if (!builtin.is_test) {
                    std.log.err("Missing value after --dialect. Usage: zmodu saas <model.json> --dialect <sqlite|postgres|mysql>", .{});
                }
                return error.CliUsage;
            }
            i += 1;
            dialect = std.meta.stringToEnum(saas_mod.Dialect, args[i]) orelse {
                std.log.err("Unknown dialect '{s}'. Expected sqlite, postgres or mysql.", .{args[i]});
                return error.CliUsage;
            };
        } else if (std.mem.eql(u8, args[i], "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, args[i], "--force")) {
            force = true;
        } else {
            std.log.err("Unknown option for `zmodu saas`: {s}. Usage: zmodu saas <model.json> [--out <dir>] [--tenant-column <col>] [--dialect <sqlite|postgres|mysql>] [--dry-run] [--force]", .{args[i]});
            return error.CliUsage;
        }
    }
    if (pathContainsDotDot(out_dir)) {
        if (!builtin.is_test) std.log.err("Output directory must not contain '..': {s}", .{out_dir});
        return error.CliUsage;
    }
    if (!isSafeTenantColumnIdent(tenant_col)) {
        if (!builtin.is_test) std.log.err("Invalid --tenant-column identifier: {s}", .{tenant_col});
        return error.CliUsage;
    }
    const model_json = Io.Dir.cwd().readFileAlloc(io, model_path, allocator, Io.Limit.limited(4 * 1024 * 1024)) catch |err| {
        if (!builtin.is_test) std.log.err("Cannot read model '{s}': {s}", .{ model_path, @errorName(err) });
        return error.CliUsage;
    };
    defer allocator.free(model_json);

    const schema_sql = saas_mod.emitSchemaSqlForColumn(allocator, model_json, dialect, tenant_col) catch |err| {
        if (!builtin.is_test) std.log.err("Invalid business model '{s}': {s}", .{ model_path, @errorName(err) });
        return error.CliUsage;
    };
    defer allocator.free(schema_sql);

    const schema_path = try std.fs.path.join(allocator, &.{ out_dir, "saas-schema.sql" });
    defer allocator.free(schema_path);
    if (!dry_run) {
        // Best-effort: the createFile below fails with the same underlying error
        // and the path in hand, so only a debug line is warranted here.
        Io.Dir.cwd().createDirPath(io, out_dir) catch |err| {
            std.log.debug("zmodu saas: createDirPath({s}) failed ({s})", .{ out_dir, @errorName(err) });
        };
        if (!force and fileExists(io, schema_path)) {
            if (!builtin.is_test) {
                std.log.err("File already exists: {s} (use --force to overwrite)", .{schema_path});
            }
            return error.RefuseOverwrite;
        }
        const file = try Io.Dir.cwd().createFile(io, schema_path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, schema_sql);
        std.log.info("saas: schema written to {s}", .{schema_path});
    }

    if (dry_run) {
        // `--dry-run` writes nothing, so it must not claim otherwise; print the
        // schema it would have written instead.
        std.log.info("saas: dry-run — would write {s}; module generation skipped", .{schema_path});
        return;
    }
    saas_mod.generateModule(io, allocator, model_json, out_dir, tenant_col, dialect, force) catch |err| {
        if (err == error.InvalidModel) {
            if (!builtin.is_test) std.log.err("Invalid business model '{s}': {s}", .{ model_path, @errorName(err) });
            return error.CliUsage;
        }
        return err;
    };
    std.log.info("saas: mount + auth wiring per docs/reference/ROUTE_TABLE.md §7 (jwtAuthFromCatalogWithPermissions + permissionGate)", .{});
}

fn cmdMarket(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) void {
    const code = market_mod.run(io, allocator, args);
    if (code != 0) std.process.exit(code);
}

test "cli submodule coverage gates (saas + market + audit + doctor + verify)" {
    _ = @import("saas.zig");
    _ = @import("market.zig");
    _ = @import("audit.zig");
    _ = @import("doctor.zig");
    _ = @import("harden.zig");
    _ = @import("runtime.zig");
    _ = @import("context.zig");
    _ = @import("check_sql.zig");
    _ = @import("tenant_audit.zig");
    _ = @import("rule_docs.zig");
    _ = @import("mcp_check.zig");
    _ = @import("ai_templates.zig");
    _ = @import("skill_cards.zig");
    _ = @import("layer_audit.zig");
    _ = @import("ci_log_filter.zig");
    _ = @import("ci.zig");
    _ = @import("module_contract.zig");
    _ = @import("route_policy.zig");
    // Without this, verify.zig's tests are not part of the test graph at all
    // (nothing else in it is referenced from a test) and silently never run.
    _ = @import("verify.zig");
    _ = @import("life.zig");
    // Same reason: nothing in `incremental.zig` is referenced from a test, so
    // its tests (including the manifest OOM scan) were never collected.
    _ = @import("incremental.zig");
    // Same reason: nothing in the MCP files is referenced from a test, so their
    // 10 tests (server + protocol types) were never collected.
    _ = @import("mcp_server.zig");
    _ = @import("mcp_types.zig");
    _ = @import("ai_audit.zig");
    _ = @import("zent_cli.zig");
}

/// Source files under `tools/zmodu/src/` whose tests are compiled by the *other*
/// test artifacts `tools/zmodu/build.zig` declares — they are legitimately absent
/// from this binary. Every entry is checked against build.zig by
/// `scripts/check-test-collection.sh`, so the list cannot be used to silence a
/// file whose tests nothing runs.
const tests_in_other_artifacts = [_][]const u8{
    // Formerly deadcode files were listed here; they are now also collected
    // in this binary through the ci.zig tests, so no exclusion is claimed.
};

// The gate that keeps the list above honest: the coverage-gates test is a manual
// list, and this is what makes forgetting an entry a build failure instead of a
// green suite that ran nothing. See src/test/TestCollection.zig for the
// mechanism and its limits.
test "test-collection gate: every source file with tests is collected" {
    // `ai_cli.zig` is imported and used by production code, which the gate
    // documents as *not* enough to collect a file's tests — its test body is
    // pulled in here instead.
    _ = @import("ai_cli.zig");
    _ = @import("ai_audit.zig");
    _ = @import("zent_cli.zig");
    _ = @import("skill_cards.zig");
    try test_collection.assertAllCollected(std.testing.io, std.testing.allocator, .{
        .label = "tools/zmodu/src",
        .root_candidates = &.{ "tools/zmodu/src", "src" },
        .marker = "main.zig",
        .other_artifacts = &tests_in_other_artifacts,
    });
}

fn cmdVerify(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    var project_dir: []const u8 = ".";
    var json_mode = false;
    var opts = verify_mod.Options{};
    var composition_roots: std.ArrayList([]const u8) = .empty;
    defer composition_roots.deinit(allocator);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-j") or std.mem.eql(u8, arg, "--json")) {
            json_mode = true;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            var help_buf: [4096]u8 = undefined;
            var help_file = std.Io.File.stdout();
            var help_writer = help_file.writer(io, &help_buf);
            const help_out = &help_writer.interface;
            try help_out.writeAll(verify_mod.usage);
            try help_out.flush();
            return;
        } else if (std.mem.eql(u8, arg, "--composition-root")) {
            if (i + 1 >= args.len or args[i + 1].len == 0 or args[i + 1][0] == '-') {
                std.log.err("missing value for `zmodu verify --composition-root <glob>`", .{});
                return error.CliUsage;
            }
            i += 1;
            try composition_roots.append(allocator, args[i]);
        } else if (std.mem.startsWith(u8, arg, "--composition-root=")) {
            const value = arg["--composition-root=".len..];
            if (value.len == 0) return error.CliUsage;
            try composition_roots.append(allocator, value);
        } else if (std.mem.eql(u8, arg, "--baseline")) {
            if (i + 1 >= args.len or args[i + 1].len == 0 or args[i + 1][0] == '-') {
                std.log.err("missing value for `zmodu verify --baseline <file>`", .{});
                return error.CliUsage;
            }
            i += 1;
            opts.baseline = args[i];
        } else if (std.mem.startsWith(u8, arg, "--baseline=")) {
            const value = arg["--baseline=".len..];
            if (value.len == 0) return error.CliUsage;
            opts.baseline = value;
        } else if (std.mem.eql(u8, arg, "-u") or std.mem.eql(u8, arg, "--update-baseline")) {
            opts.update_baseline = true;
        } else if (std.mem.startsWith(u8, arg, "--update-baseline=")) {
            const value = arg["--update-baseline=".len..];
            if (value.len == 0) return error.CliUsage;
            opts.baseline = value;
            opts.update_baseline = true;
        } else if (std.mem.eql(u8, arg, "--fail-on-stale")) {
            opts.fail_on_stale = true;
        } else if (arg.len > 0 and arg[0] == '-') {
            std.log.err("unknown flag for `zmodu verify`: {s}", .{arg});
            return error.CliUsage;
        } else {
            project_dir = arg;
        }
    }

    opts.composition_roots = composition_roots.items;
    const report = try verify_mod.verifyProjectWithOptions(allocator, io, project_dir, opts);
    defer {
        // Free details for passing checks (failing check details are shared with errors)
        for (report.checks) |c| {
            if (c.status == .pass or c.status == .skip) {
                if (c.details) |d| allocator.free(d);
            }
        }
        allocator.free(report.checks);
        for (report.errors) |e| allocator.free(e);
        allocator.free(report.errors);
        for (report.warnings) |w| allocator.free(w);
        allocator.free(report.warnings);
        allocator.free(report.summary);
    }

    var out_buf: [4096]u8 = undefined;
    var out_file = std.Io.File.stdout();
    var out_writer = out_file.writer(io, &out_buf);
    const stdout = &out_writer.interface;

    // --json: summary object only (unchanged machine-readable contract).
    if (json_mode) {
        if (report.pass) {
            try stdout.print("{{\"pass\":true,\"summary\":\"{s}\"}}\n", .{report.summary});
        } else {
            try stdout.print("{{\"pass\":false,\"summary\":\"{s}\"}}\n", .{report.summary});
        }
        try stdout.flush();
        if (!report.pass) return error.VerifyFailed;
        return;
    }

    // Human mode: per-check line, then the concrete warnings/errors. Passing
    // checks print their details too (that is where the module-integrity loose
    // rule announces itself).
    try stdout.print("== zmodu verify (dir: {s}) ==\n", .{project_dir});
    for (report.checks) |c| {
        try stdout.print("[{s}] {s}", .{ c.name, @tagName(c.status) });
        if (c.status == .pass) {
            if (c.details) |d| try stdout.print(" — {s}", .{d});
        }
        try stdout.writeAll("\n");
    }
    if (report.warnings.len > 0) {
        try stdout.writeAll("warnings:\n");
        for (report.warnings) |w| try writeIndentedLines(stdout, w);
    }
    if (report.errors.len > 0) {
        try stdout.writeAll("errors:\n");
        for (report.errors) |e| try writeIndentedLines(stdout, e);
    }
    try stdout.print("summary: {s}\n", .{if (report.pass) "PASS" else "FAIL"});
    try stdout.flush();
    // Callers (CI, shell scripts) need the exit code to mean pass/fail; the
    // JSON body still carries `pass` for machine readers. `main` maps this to
    // exit 1 without printing a second error line.
    if (!report.pass) return error.VerifyFailed;
}

fn writeIndentedLines(stdout: anytype, text: []const u8) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try stdout.print("  {s}\n", .{line});
    }
}

fn cmdDiff(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len < 2) {
        std.log.err("Usage: zmodu diff <old.sql> <new.sql> [--migration <name>] [--dir <migrations-dir>]", .{});
        return error.CliUsage;
    }
    const old_path = args[0];
    const new_path = args[1];
    var migration_name: ?[]const u8 = null;
    var migrations_dir: []const u8 = "src/migrations";
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--migration")) {
            if (i + 1 >= args.len or (args[i + 1].len > 0 and args[i + 1][0] == '-')) {
                if (!builtin.is_test) {
                    std.log.err("Missing value after --migration. Usage: zmodu diff <old.sql> <new.sql> [--migration <name>] [--dir <migrations-dir>]", .{});
                }
                return error.CliUsage;
            }
            i += 1;
            migration_name = args[i];
        } else if (std.mem.eql(u8, args[i], "--dir")) {
            if (i + 1 >= args.len or (args[i + 1].len > 0 and args[i + 1][0] == '-')) {
                if (!builtin.is_test) {
                    std.log.err("Missing value after --dir. Usage: zmodu diff <old.sql> <new.sql> [--migration <name>] [--dir <migrations-dir>]", .{});
                }
                return error.CliUsage;
            }
            i += 1;
            migrations_dir = args[i];
        } else {
            std.log.err("Unknown argument for `zmodu diff`: {s}. Usage: zmodu diff <old.sql> <new.sql> [--migration <name>] [--dir <migrations-dir>]", .{args[i]});
            return error.CliUsage;
        }
    }

    const old_sql = Io.Dir.cwd().readFileAlloc(io, old_path, allocator, Io.Limit.limited(10 * 1024 * 1024)) catch |err| {
        std.log.err("Cannot read {s}: {}", .{ old_path, err });
        return error.CliUsage;
    };
    defer allocator.free(old_sql);
    const new_sql = Io.Dir.cwd().readFileAlloc(io, new_path, allocator, Io.Limit.limited(10 * 1024 * 1024)) catch |err| {
        std.log.err("Cannot read {s}: {}", .{ new_path, err });
        return error.CliUsage;
    };
    defer allocator.free(new_sql);

    const old_tables = parseSqlSchema(allocator, old_sql) catch |err| {
        std.log.err("Failed to parse old SQL: {}", .{err});
        return error.CliUsage;
    };
    defer freeTableDefs(allocator, old_tables);
    const new_tables = parseSqlSchema(allocator, new_sql) catch |err| {
        std.log.err("Failed to parse new SQL: {}", .{err});
        return error.CliUsage;
    };
    defer freeTableDefs(allocator, new_tables);

    const diffs = sql_diff.diffTables(allocator, old_tables, new_tables) catch |err| {
        std.log.err("Diff failed: {}", .{err});
        return error.CliUsage;
    };
    defer {
        for (diffs) |d| if (d.column_changes.len > 0) allocator.free(d.column_changes);
        allocator.free(diffs);
    }

    // Output
    var out_buf: [65536]u8 = undefined;
    var out_file = Io.File.stdout();
    var out_writer = out_file.writer(io, &out_buf);
    const stdout = &out_writer.interface;

    if (diffs.len == 0) {
        try stdout.writeAll("{\"changed_tables\":0,\"diffs\":[]}\n");
    } else {
        try stdout.print("{{\"changed_tables\":{d},\"diffs\":[", .{diffs.len});
        for (diffs, 0..) |d, idx| {
            if (idx > 0) try stdout.writeByte(',');
            const change_str = switch (d.change_type) {
                .added => "added",
                .removed => "removed",
                .modified => "modified",
            };
            try stdout.print("{{\"table\":\"{s}\",\"change\":\"{s}\"}}", .{ d.table_name, change_str });
        }
        try stdout.writeAll("]}\n");
    }
    try stdout.flush();

    if (migration_name) |name| {
        if (!isSafeModuleDirName(name)) {
            std.log.err("Invalid migration name (must be a single safe path segment): {s}", .{name});
            return error.CliUsage;
        }
        if (pathContainsDotDot(migrations_dir)) {
            std.log.err("Migration directory must not contain '..': {s}", .{migrations_dir});
            return error.CliUsage;
        }
        const sql = try renderMigrationSql(allocator, old_tables, new_tables, diffs);
        defer allocator.free(sql);
        if (sql.len == 0) {
            std.log.info("diff: no SQL statements to migrate", .{});
            return;
        }
        try std.Io.Dir.cwd().createDirPath(io, migrations_dir);
        const stamp = migrationStamp(wallClockSeconds());
        const filename = try allocator.print("V{d:0>4}{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}__{s}.sql", .{
            stamp[0], stamp[1], stamp[2], stamp[3], stamp[4], stamp[5], name,
        });
        defer allocator.free(filename);
        const filepath = try std.fs.path.join(allocator, &.{ migrations_dir, filename });
        defer allocator.free(filepath);
        const file = try std.Io.Dir.cwd().createFile(io, filepath, .{ .exclusive = true });
        defer file.close(io);
        try file.writeStreamingAll(io, sql);
        std.log.info("migration written: {s}", .{filepath});
    }
}

fn cmdNew(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len < 1) {
        std.log.err("Usage: zmodu new <project-name> [--force]", .{});
        return error.CliUsage;
    }
    var project_name: []const u8 = "";
    var force = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--force")) {
            force = true;
        } else if (project_name.len == 0) {
            project_name = arg;
        } else {
            std.log.err("Unexpected argument: {s}", .{arg});
            return error.CliUsage;
        }
    }
    if (project_name.len == 0) {
        std.log.err("Usage: zmodu new <project-name> [--force]", .{});
        return error.CliUsage;
    }
    if (std.mem.startsWith(u8, project_name, "-")) {
        std.log.err("Project name must not look like an option: {s}", .{project_name});
        return error.CliUsage;
    }
    if (!isSafeModuleDirName(project_name)) {
        std.log.err("Invalid project name (must not contain '/', '\\', '.', or '..'): {s}", .{project_name});
        return error.CliUsage;
    }

    // Refuse to overwrite existing projects
    const existing_zon = try allocator.print("{s}/build.zig.zon", .{project_name});
    defer allocator.free(existing_zon);
    if (std.Io.Dir.cwd().openFile(io, existing_zon, .{})) |f| {
        f.close(io);
        if (!force) {
            std.log.err("Project '{s}' already exists. Use --force to overwrite.", .{project_name});
            return error.RefuseOverwrite;
        }
    } else |_| {}

    std.log.info("Creating new project: {s}", .{project_name});

    try std.Io.Dir.cwd().createDirPath(io, project_name);

    // Create subdirectories
    const dirs = [_][]const u8{
        "src",
        "src/modules",
        "src/plugins",
        "tests",
    };

    for (dirs) |dir| {
        const full_path = try allocator.print("{s}/{s}", .{ project_name, dir });
        defer allocator.free(full_path);
        try std.Io.Dir.cwd().createDirPath(io, full_path);
    }

    // Generate build.zig
    const build_zig = try generateBuildZig(allocator, project_name, "sqlite");
    defer allocator.free(build_zig);

    const build_path = try allocator.print("{s}/build.zig", .{project_name});
    defer allocator.free(build_path);

    try writeFile(io, build_path, build_zig);

    // Generate build.zig.zon
    const build_zon = try generateBuildZonImpl(allocator, project_name, null);
    defer allocator.free(build_zon);

    const zon_path = try allocator.print("{s}/build.zig.zon", .{project_name});
    defer allocator.free(zon_path);

    try writeFile(io, zon_path, build_zon);

    try finalizeBuildZigZonFingerprint(io, allocator, project_name, zon_path);

    // Generate main.zig
    const main_zig = try generateMainZig(allocator, project_name);
    defer allocator.free(main_zig);

    const main_path = try allocator.print("{s}/src/main.zig", .{project_name});
    defer allocator.free(main_path);

    try writeFile(io, main_path, main_zig);

    const tests_zig =
        \\const std = @import("std");
        \\
        \\test "placeholder" {
        \\    try std.testing.expect(true);
        \\}
        \\
    ;
    const tests_path = try allocator.print("{s}/src/tests.zig", .{project_name});
    defer allocator.free(tests_path);
    try writeFile(io, tests_path, tests_zig);

    // Generate AGENTS.md — AI development guide
    const agents_md = try generateAgentsMd(allocator, io, project_name, project_name);
    defer allocator.free(agents_md);
    const agents_path = try allocator.print("{s}/AGENTS.md", .{project_name});
    defer allocator.free(agents_path);
    try writeFile(io, agents_path, agents_md);

    // Generate .claude/prompts/ directory with AI prompt templates
    const ai_prompts_dir = try allocator.print("{s}/.claude/prompts", .{project_name});
    defer allocator.free(ai_prompts_dir);
    try std.Io.Dir.cwd().createDirPath(io, ai_prompts_dir);

    const prompts = [_]struct { file: []const u8, content: []const u8 }{
        .{ .file = "add_module.md", .content =
        \\# Add a new module
        \\
        \\## Task
        \\Create src/modules/<name>/ with 5 files following the AGENTS.md module contract.
        \\
        \\## Files to create
        \\1. module.zig — info + init/deinit + registerHealthChecks + barrel re-exports
        \\2. model.zig — pub const X = struct { pub const sql_table_name, fields };
        \\3. persistence.zig — XRepo() accessors returning data.Repository(T)
        \\4. service.zig — XService with CRUD delegation + EventBus(T)
        \\5. api.zig — XApi with `pub const routes` (ComptimeRouter) + typed handlers
        \\
        \\## Wiring (in src/main.zig)
        \\- Import: const <name> = @import("modules/<name>/module.zig");
        \\- Persistence: var <name>_p = <name>.persistence.XPersistence.init(backend);
        \\- Service: var <name>_svc = <name>.service.XService.init(&<name>_p);
        \\- API: var <name>_api = <name>.api.XApi.init(&<name>_svc);
        \\- Routes: try admin.mount(<name>.api.XApi, &<name>_api);  // inside mountAll
        \\- Lifecycle: .build(.{ ..., <name>, ... })
        \\- Then: zmodu doctor && zmodu harden
        \\
        },
        .{ .file = "add_endpoint.md", .content =
        \\# Add a REST endpoint
        \\
        \\## In api.zig `pub const routes`
        \\```zig
        \\.{ .method = .GET, .path = "", .handler = listHandler, .meta = .{ .auth = .jwt, .permission = "thing:read" } },
        \\.{ .method = .GET, .path = "{id}", .handler = getHandler, .meta = .{ .auth = .jwt, .permission = "thing:read" } },
        \\.{ .method = .POST, .path = "", .handler = createHandler, .meta = .{ .auth = .jwt, .permission = "thing:write" } },
        \\```
        \\
        \\## Handler pattern
        \\```zig
        \\fn listHandler(ctx: *http.Context, self: *State) !void {
        \\    const page = std.fmt.parseInt(usize, ctx.query.get("page") orelse "0", 10) catch 0;
        \\    const size = std.fmt.parseInt(usize, ctx.query.get("size") orelse "10", 10) catch 10;
        \\    const result = try self.service.listThings(page, size);
        \\    try ctx.jsonStruct(200, result);
        \\}
        \\```
        \\Paths have no leading `/`. Do not read tenant_id or user_id from query, form, body, or path.
        \\
        },
        .{ .file = "add_business_logic.md", .content =
        \\# Add business logic
        \\
        \\## In service.zig
        \\Add methods to XService struct after the generated CRUD methods.
        \\Inject dependencies via the persistence field.
        \\Publish events via self.publish(event).
        \\
        \\## Event types
        \\Extend XEvent union with new variants:
        \\```zig
        \\pub const XEvent = union(enum) {
        \\    thing_created: struct { id: i64 },
        \\    thing_updated: struct { id: i64 },
        \\    custom_event: struct { data: []const u8 },
        \\};
        \\```
        \\
        },
        .{ .file = "context.md", .content = std.fmt.comptimePrint(
            \\# Project AI Context
            \\
            \\## Stack
            \\- Framework: zmodu v{s} (Zig 0.17)
            \\- Database: MySQL/PostgreSQL/SQLite via sqlx
            \\- HTTP: zmodu.http.Server (async fiber-based)
            \\
            \\## Conventions
            \\- Domain imports: const http = zmodu.http; const data = zmodu.data;
            \\- Module lifecycle: init() at startup → deinit() at shutdown (reverse order)
            \\- Dependencies: declared in module.zig info.dependencies
            \\- Health: registerHealthChecks() per module + HealthEndpoint in main.zig
            \\- API: `pub const routes` + `Router.mountAll`; handlers take `self: *State`
            \\- ORM: data.Repository(T) returned by persistence Repo accessors
            \\- Events: typed EventBus(T) in service, publish() method
            \\
        , .{ZMODU_VERSION}) },
    };

    for (prompts) |p| {
        const p_path = try allocator.print("{s}/{s}", .{ ai_prompts_dir, p.file });
        defer allocator.free(p_path);
        try writeFile(io, p_path, p.content);
    }

    // Generate .life/ — project digital life system
    try generateLifeDir(io, allocator, project_name, project_name, 0, 0, .{ .dry_run = false, .force = true });

    // Generate agent skills for Claude, Cursor, and other agentskills hosts
    try generateAgentSkills(io, allocator, project_name, .{ .dry_run = false, .force = true });

    std.log.info("Project {s} created successfully!", .{project_name});
    std.log.info("  cd {s} && zig build run", .{project_name});
}

pub fn cmdModule(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len < 1) {
        std.log.err("Usage: zmodu module <name> [--dry-run] [--force]", .{});
        return error.CliUsage;
    }

    const module_name = args[0];
    if (std.mem.startsWith(u8, module_name, "-")) {
        std.log.err("Expected module name, got option-like token: {s}", .{module_name});
        std.log.err("Usage: zmodu module <name> [--dry-run] [--force]", .{});
        return error.CliUsage;
    }
    if (!isSafeZigModuleName(module_name)) {
        std.log.err("Module name must be a safe ASCII Zig identifier: {s}", .{module_name});
        return error.CliUsage;
    }

    var opts: GenOptions = .{};
    var full = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--dry-run")) {
            opts.dry_run = true;
        } else if (std.mem.eql(u8, args[i], "--force")) {
            opts.force = true;
        } else if (std.mem.eql(u8, args[i], "--full")) {
            full = true;
        } else {
            std.log.err("Unknown option for module: {s}", .{args[i]});
            std.log.err("Usage: zmodu module <name> [--full] [--dry-run] [--force]", .{});
            return error.CliUsage;
        }
    }
    std.log.info("Generating module: {s}", .{module_name});

    // Generate module file
    const module_code = try generateModule(allocator, module_name);
    defer allocator.free(module_code);

    const module_dir = try allocator.print("src/modules/{s}", .{module_name});
    defer allocator.free(module_dir);
    try ensureDirGen(io, module_dir, opts);

    const module_path = try allocator.print("{s}/module.zig", .{module_dir});
    defer allocator.free(module_path);

    try safeWrite(io, allocator, module_path, module_code, opts);

    if (full) try writeModuleSkeleton(io, allocator, module_name, module_dir, opts);

    std.log.info("Module {s} created: {s}", .{ module_name, module_path });
}

fn cmdEvent(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len < 1) {
        std.log.err("Usage: zmodu event <name> [--force]", .{});
        return error.CliUsage;
    }
    var event_name: []const u8 = "";
    var force = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--force")) {
            force = true;
        } else if (event_name.len == 0) {
            event_name = arg;
        } else {
            std.log.err("Unexpected argument: {s}", .{arg});
            return error.CliUsage;
        }
    }
    if (event_name.len == 0) {
        std.log.err("Usage: zmodu event <name> [--force]", .{});
        return error.CliUsage;
    }
    if (std.mem.startsWith(u8, event_name, "-")) {
        std.log.err("Expected event name, got option-like token: {s}", .{event_name});
        return error.CliUsage;
    }
    if (!isSafeModuleDirName(event_name)) {
        std.log.err("Invalid event name (must be a single safe path segment): {s}", .{event_name});
        return error.CliUsage;
    }

    std.log.info("Generating event: {s}", .{event_name});

    // Generate event file
    const event_code = try generateEvent(allocator, event_name);
    defer allocator.free(event_code);

    try std.Io.Dir.cwd().createDirPath(io, "src/events");
    const event_path = try allocator.print("src/events/{s}.zig", .{event_name});
    defer allocator.free(event_path);

    if (!force and fileExists(io, event_path)) {
        if (!builtin.is_test) std.log.err("File already exists: {s} (use --force to overwrite)", .{event_path});
        return error.RefuseOverwrite;
    }
    try writeFile(io, event_path, event_code);

    std.log.info("Event {s} created at {s}", .{ event_name, event_path });
}

fn cmdApi(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len < 1) {
        std.log.err("Usage: zmodu api <name> [--module <module-name>]", .{});
        return error.CliUsage;
    }

    const api_name = args[0];
    if (std.mem.startsWith(u8, api_name, "-")) {
        std.log.err("Expected API name, got option-like token: {s}", .{api_name});
        return error.CliUsage;
    }
    if (!isSafeModuleDirName(api_name)) {
        std.log.err("Invalid API name (must be a single safe path segment): {s}", .{api_name});
        return error.CliUsage;
    }

    var target_module: ?[]const u8 = null;
    var force = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--force")) {
            force = true;
        } else if (std.mem.eql(u8, args[i], "--module")) {
            if (i + 1 >= args.len) {
                std.log.err("Missing value after --module", .{});
                return error.CliUsage;
            }
            i += 1;
            if (!isSafeModuleDirName(args[i])) {
                std.log.err("Invalid --module name (must be a single safe path segment): {s}", .{args[i]});
                return error.CliUsage;
            }
            target_module = args[i];
        } else {
            std.log.err("Unknown argument: {s}", .{args[i]});
            std.log.err("Usage: zmodu api <name> [--module <module-name>] [--force]", .{});
            return error.CliUsage;
        }
    }

    std.log.info("Generating API: {s}", .{api_name});

    // Generate API file
    const api_code = try generateApi(allocator, api_name);
    defer allocator.free(api_code);

    const api_path = if (target_module) |mod_name|
        try allocator.print("src/modules/{s}/api_{s}.zig", .{ mod_name, api_name })
    else
        try allocator.print("src/api/{s}.zig", .{api_name});
    defer allocator.free(api_path);

    // Ensure directory exists
    if (target_module) |mod_name| {
        const dir_path = try allocator.print("src/modules/{s}", .{mod_name});
        defer allocator.free(dir_path);
        try std.Io.Dir.cwd().createDirPath(io, dir_path);
    } else {
        try std.Io.Dir.cwd().createDirPath(io, "src/api");
    }

    if (!force and fileExists(io, api_path)) {
        if (!builtin.is_test) std.log.err("File already exists: {s} (use --force to overwrite)", .{api_path});
        return error.RefuseOverwrite;
    }
    try writeFile(io, api_path, api_code);

    if (target_module) |mod_name| {
        std.log.info("API {s} created at {s} (in module {s})", .{ api_name, api_path, mod_name });
    } else {
        std.log.info("API {s} created at {s}", .{ api_name, api_path });
    }
}

// ==== §4  Project generators & safe file writes ====

// Template generators
fn generateBuildZig(allocator: std.mem.Allocator, project_name: []const u8, db_link: []const u8) ![]const u8 {
    var buf: std.ArrayList(u8) = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);

    try buf.appendSlice(allocator, "const std = @import(\"std\");\n\n");
    try buf.appendSlice(allocator, "pub fn build(b: *std.Build) void {\n");
    try buf.appendSlice(allocator, "    const target = b.standardTargetOptions(.{});\n");
    try buf.appendSlice(allocator, "    const optimize = b.standardOptimizeOption(.{});\n");
    try buf.appendSlice(allocator, "    const test_force_run = b.option(bool, \"test-force-run\", \"Re-execute test binaries even when Zig cached a passing run\") orelse false;\n");
    try buf.appendSlice(allocator, "\n");
    try buf.print(allocator, "    // Default derived from the scaffold DSN; override with `-Ddb=<drivers>`.\n", .{});
    try buf.print(allocator, "    const db_link = b.option([]const u8, \"db\", \"SQLx drivers to link: sqlite|postgres|mysql|all (comma-list ok)\") orelse \"{s}\";\n", .{db_link});
    try buf.appendSlice(allocator, "    const zmodu_dep = b.dependency(\"zmodu\", .{\n");
    try buf.appendSlice(allocator, "        .target = target,\n");
    try buf.appendSlice(allocator, "        .optimize = optimize,\n");
    try buf.appendSlice(allocator, "        .db = db_link,\n");
    try buf.appendSlice(allocator, "    });\n");
    try buf.appendSlice(allocator, "\n");
    try buf.appendSlice(allocator, "    const zmodu_mod = zmodu_dep.module(\"zmodu\");\n");
    try buf.appendSlice(allocator, "    // Thin re-export of zmodu.AppSettings — nest private keys here (APP_CONFIG.md).\n");
    try buf.appendSlice(allocator, "    const env_settings_mod = b.createModule(.{\n");
    try buf.appendSlice(allocator, "        .root_source_file = b.path(\"src/env_settings.zig\"),\n");
    try buf.appendSlice(allocator, "        .target = target,\n");
    try buf.appendSlice(allocator, "        .optimize = optimize,\n");
    try buf.appendSlice(allocator, "    });\n");
    try buf.appendSlice(allocator, "    env_settings_mod.addImport(\"zmodu\", zmodu_mod);\n");
    try buf.appendSlice(allocator, "\n");
    try buf.appendSlice(allocator, "    const exe_mod = b.createModule(.{\n");
    try buf.appendSlice(allocator, "        .root_source_file = b.path(\"src/main.zig\"),\n");
    try buf.appendSlice(allocator, "        .target = target,\n");
    try buf.appendSlice(allocator, "        .optimize = optimize,\n");
    try buf.appendSlice(allocator, "    });\n");
    try buf.appendSlice(allocator, "    exe_mod.addImport(\"zmodu\", zmodu_mod);\n");
    try buf.appendSlice(allocator, "    exe_mod.addImport(\"env_settings\", env_settings_mod);\n");
    try buf.appendSlice(allocator, "\n");
    try buf.appendSlice(allocator, "    const exe = b.addExecutable(.{\n");
    try buf.print(allocator, "        .name = \"{s}\",\n", .{project_name});
    try buf.appendSlice(allocator, "        .root_module = exe_mod,\n");
    try buf.appendSlice(allocator, "    });\n");
    try buf.appendSlice(allocator, "\n");
    try buf.appendSlice(allocator, "    b.installArtifact(exe);\n");
    try buf.appendSlice(allocator, "\n");
    try buf.appendSlice(allocator, "    const run_cmd = b.addRunArtifact(exe);\n");
    try buf.appendSlice(allocator, "    run_cmd.step.dependOn(b.getInstallStep());\n");
    try buf.appendSlice(allocator, "\n");
    try buf.appendSlice(allocator, "    const run_step = b.step(\"run\", \"Run the app\");\n");
    try buf.appendSlice(allocator, "    run_step.dependOn(&run_cmd.step);\n");
    try buf.appendSlice(allocator, "\n");
    try buf.appendSlice(allocator, "    const unit_tests_mod = b.createModule(.{\n");
    try buf.appendSlice(allocator, "        .root_source_file = b.path(\"src/tests.zig\"),\n");
    try buf.appendSlice(allocator, "        .target = target,\n");
    try buf.appendSlice(allocator, "        .optimize = optimize,\n");
    try buf.appendSlice(allocator, "    });\n");
    try buf.appendSlice(allocator, "    unit_tests_mod.addImport(\"zmodu\", zmodu_dep.module(\"zmodu\"));\n");
    try buf.appendSlice(allocator, "\n");
    try buf.appendSlice(allocator, "    const unit_tests = b.addTest(.{\n");
    try buf.appendSlice(allocator, "        .root_module = unit_tests_mod,\n");
    try buf.appendSlice(allocator, "    });\n");
    try buf.appendSlice(allocator, "\n");
    try buf.appendSlice(allocator, "    const run_unit_tests = b.addRunArtifact(unit_tests);\n");
    try buf.appendSlice(allocator, "    if (test_force_run) run_unit_tests.has_side_effects = true;\n");
    try buf.appendSlice(allocator, "    const test_step = b.step(\"test\", \"Run unit tests\");\n");
    try buf.appendSlice(allocator, "    test_step.dependOn(&run_unit_tests.step);\n");
    try buf.appendSlice(allocator, "}\n");

    return buf.toOwnedSlice(allocator);
}

/// Map scaffold `--from-db` DSN (or absence) to zmodu `-Ddb=` / `.db =` value.
fn scaffoldDbLinkOption(db_dsn: ?[]const u8) []const u8 {
    const dsn = db_dsn orelse return "sqlite";
    if (std.mem.startsWith(u8, dsn, "postgresql://") or std.mem.startsWith(u8, dsn, "postgres://")) {
        // Generated module tests open in-memory SQLite via Testkit.
        return "sqlite,postgres";
    }
    if (std.mem.startsWith(u8, dsn, "mysql://")) {
        return "sqlite,mysql";
    }
    return "sqlite";
}

fn scaffoldSqlDialectName(db_dsn: ?[]const u8) []const u8 {
    const dsn = db_dsn orelse return "sqlite";
    if (std.mem.startsWith(u8, dsn, "postgresql://") or std.mem.startsWith(u8, dsn, "postgres://")) {
        return "postgres";
    }
    if (std.mem.startsWith(u8, dsn, "mysql://")) {
        return "mysql";
    }
    return "sqlite";
}

/// The `build.zig.zon` fingerprint to emit when the caller has none.
///
/// Zig splits a package fingerprint into a `checksum` half and an `id` half
/// (`Package.Fingerprint` in the toolchain's `lib/compiler`): `checksum` must be
/// `std.hash.Crc32.hash(name)` and `id` may be any `u32` other than `0` and
/// `0xffffffff`. `zig init` draws `id` from an RNG, which is why generating the
/// same project twice used to produce two different `build.zig.zon` files.
///
/// A generator's output has to be reproducible, so both halves are derived from
/// the package name here: the checksum half because Zig demands it, the id half
/// from the name itself. Same name → same fingerprint, byte for byte.
fn derivedFingerprintForPackage(pkg: []const u8) u64 {
    const checksum: u32 = std.hash.Crc32.hash(pkg);
    var id: u32 = @truncate(std.hash.Wyhash.hash(0, pkg));
    if (id == 0 or id == 0xffffffff) id = 1;
    return (@as(u64, checksum) << 32) | @as(u64, id);
}

/// `fingerprint == null` means "derive a stable one from the package name";
/// pass a value only to replace one the toolchain rejected (see
/// `finalizeBuildZigZonFingerprint`).
fn generateBuildZonImpl(allocator: std.mem.Allocator, project_name: []const u8, fingerprint: ?u64) ![]const u8 {
    const pkg = try packageNameForZon(allocator, project_name);
    defer allocator.free(pkg);
    // The fingerprint is over the *sanitized* `.name` this file actually
    // carries, not the raw `--name`: Zig validates it against the parsed name.
    const fp = fingerprint orelse derivedFingerprintForPackage(pkg);
    return try allocator.print(
        \\.{{
        \\    .name = .{s},
        \\    .version = "0.1.0",
        \\    .fingerprint = 0x{x},
        \\    .minimum_zig_version = "0.17.1",
        \\    .dependencies = .{{
        \\        .zmodu = .{{
        \\            .url = "{s}",
        \\            .hash = "{s}",
        \\        }},
        \\    }},
        \\    .paths = .{{
        \\        "build.zig",
        \\        "build.zig.zon",
        \\        "src",
        \\    }},
        \\}}
        \\
    , .{ pkg, fp, zmodu_zon_url, zmodu_zon_hash });
}

fn parseZigSuggestedFingerprint(diag: []const u8) ?u64 {
    const needle = "suggested value: ";
    var i: usize = 0;
    while (i < diag.len) {
        const idx = std.mem.indexOfPos(u8, diag, i, needle) orelse return null;
        var rest = diag[idx + needle.len ..];
        if (std.mem.indexOfScalar(u8, rest, '\n')) |nl| rest = rest[0..nl];
        const trimmed = std.mem.trim(u8, rest, " \t\r");
        if (std.fmt.parseInt(u64, trimmed, 0)) |v| return v else |_| {}
        i = idx + 1;
    }
    return null;
}

/// Format the freshly generated sources with the toolchain's own `zig fmt`.
///
/// Several emitters (the compact one-liner templates behind `--with-agent`,
/// `--with-aichat`, `--with-web4`, …) write valid Zig that is not fmt-exact,
/// and `zig fmt`'s spacing rules (`.{".x"}` vs `.{ ".x" }`, when a one-line
/// struct literal is expanded) are easy to get wrong in a template. Formatting
/// the tree once makes `zig fmt --check src` hold for every variant instead of
/// every template having to be fmt-exact by hand.
///
/// Runs before `saveGeneratedHashes`, so the recorded hashes describe the
/// formatted files. Best-effort: a missing `zig` only warns.
fn formatGeneratedTree(io: std.Io, allocator: std.mem.Allocator, project_dir: []const u8) void {
    const run = std.process.run(allocator, io, .{
        .argv = &.{ "zig", "fmt", "src" },
        .cwd = .{ .path = project_dir },
    }) catch |err| {
        std.log.warn("Skipping `zig fmt` on generated sources: {s}", .{@errorName(err)});
        return;
    };
    defer allocator.free(run.stdout);
    defer allocator.free(run.stderr);
    if (run.term != .exited or run.term.exited != 0) {
        std.log.warn("`zig fmt src` reported a problem in {s}: {s}", .{ project_dir, std.mem.trim(u8, run.stderr, " \n\r") });
    }
}

/// Repair path for a `build.zig.zon` that carries no `.fingerprint`.
///
/// Zig refuses to build such a manifest, prints the value it wants, and this
/// asks for that value and rewrites the file. `generateBuildZonImpl` now always
/// emits a derived fingerprint, so the generated manifests arrive complete and
/// this normally returns before spawning anything — which also keeps scaffold
/// offline (a plain `zig build` in the new project would now fetch and compile
/// the dependencies instead of failing fast on the missing field).
fn finalizeBuildZigZonFingerprint(io: std.Io, allocator: std.mem.Allocator, project_name: []const u8, zon_path: []const u8) !void {
    const current = std.Io.Dir.cwd().readFileAlloc(io, zon_path, allocator, std.Io.Limit.limited(1024 * 1024)) catch return;
    defer allocator.free(current);
    if (std.mem.indexOf(u8, current, ".fingerprint = 0x") != null) return;

    const run = try std.process.run(allocator, io, .{
        .argv = &.{ "zig", "build" },
        .cwd = .{ .path = std.fs.path.dirname(zon_path) orelse return error.BadPath },
    });
    defer allocator.free(run.stdout);
    defer allocator.free(run.stderr);

    const diag = try std.mem.concat(allocator, u8, &.{ run.stderr, run.stdout });
    defer allocator.free(diag);

    const fp = parseZigSuggestedFingerprint(diag) orelse {
        std.log.warn("Could not detect build.zig.zon fingerprint from zig output; add .fingerprint after running zig build in the new project.", .{});
        return;
    };

    const zon = try generateBuildZonImpl(allocator, project_name, fp);
    defer allocator.free(zon);
    try writeFile(io, zon_path, zon);
}

fn generateAgentsMd(allocator: std.mem.Allocator, io: std.Io, project_dir: []const u8, project_name: []const u8) ![]const u8 {
    const usage_info = try context_mod.scanUsage(allocator, io, project_dir);
    const stack_kind: skill_cards.StackKind = switch (usage_info.stack) {
        .sqlx => .sqlx,
        .zent => .zent,
        .mixed => .mixed,
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try buf.print(allocator, "# AGENTS.md — AI Development Guide\n\n## Project: {s}\n## Framework: zmodu v{s} (Zig 0.17.1)\n\n", .{ project_name, ZMODU_VERSION });
    try buf.appendSlice(allocator,
        \\## Quick Commands
        \\```
        \\zig build            # compile
        \\zig build run        # run (reads HTTP_PORT, DB_* env vars)
        \\zig build test       # run all tests
        \\zig fmt src/         # format code
        \\```
        \\
        \\## Project Structure
        \\```
        \\src/
        \\  main.zig           # entry point, DB setup, module wiring, HTTP server
        \\  tests.zig          # top-level test suite
        \\  modules/
        \\    <name>/
        \\      module.zig     # lifecycle + barrel re-exports + health checks
        \\      model.zig      # data structs (sql_table_name + fields)
        \\      persistence.zig # ORM repository accessors
        \\      service.zig    # business logic + event types + CRUD
        \\      api.zig        # REST handlers + route registration
        \\```
        \\
        \\## Module Contract (every module MUST have)
        \\```zig
        \\pub const info = api.Module{ .name = "x", .dependencies = &.{}, .is_internal = false };
        \\pub fn init() !void { ... }
        \\pub fn deinit() void { ... }
        \\pub fn registerHealthChecks(endpoint: *zmodu.HealthEndpoint) !void { ... }
        \\```
        \\
        \\## Import Conventions
        \\```zig
        \\// module.zig — api + http domain
        \\const api = zmodu.api;
        \\const http = zmodu.http;
        \\
        \\// persistence.zig — data domain only
        \\const data = @import("zmodu").data;
        \\
        \\// service.zig — data + EventBus
        \\const data = zmodu.data;
        \\
        \\// api.zig — http domain only
        \\const http = @import("zmodu").http;
        \\```
        \\
        \\## Adding a Module
        \\1. Create `src/modules/<name>/` with 5 files (see structure above)
        \\2. Import in `src/main.zig`: `const <name> = @import("modules/<name>/module.zig");`
        \\3. Add persistence: `var <name>_p = <name>.persistence.XPersistence.init(backend);`
        \\4. Add service: `var <name>_svc = <name>.service.XService.init(&<name>_p);`
        \\5. Add API: `var <name>_api = <name>.api.XApi.init(&<name>_svc);`
        \\6. Mount routes: `try admin.mount(<name>.api.XApi, &<name>_api);` inside `mountAll`
        \\7. Add to Application: `.build(.{ ..., <name>, ... })`
        \\8. Cross-module imports only the public files `service.zig` / `api.zig` / `model.zig` / `events.zig`, and list the dependency in `info.dependencies`
        \\
        \\## Adding an API Endpoint
        \\```zig
        \\pub const routes = [_]http.RouteSpec(State){
        \\    .{ .method = .GET, .path = "", .handler = listThings, .meta = .{ .auth = .jwt, .permission = "things:read" } },
        \\    .{ .method = .POST, .path = "", .handler = createThing, .meta = .{ .auth = .jwt, .permission = "thing:write" } },
        \\};
        \\
        \\fn listThings(ctx: *http.Context, self: *State) !void {
        \\    const result = try self.service.listThings(0, 20);
        \\    try ctx.jsonStruct(200, result);
        \\}
        \\```
        \\Paths have no leading `/`. Handlers take `self: *State`. Read identity from attrs, not query/body/path. Respond with `ctx.json` / `http.respondErr`.
        \\
        \\## Best-practice gates
        \\```
        \\zmodu doctor    # module graph + public-surface imports
        \\zmodu harden    # auth, tenant, upload, entropy, production wiring
        \\zmodu ci        # build + fmt + test + verify + audit + deadcode + doctor + harden
        \\```
        \\Auth: `jwtAuthFromCatalogWithPermissions` + `permissionGateWith(.rbac)`. Tenant comes from JWT `aud` attr. Entropy: `std.Io.randomSecure`. Call `productionProfile` before routes.
        \\Skills: `.agents/skills/` (single canonical directory). If a skill and this file disagree, follow this file.
        \\
        \\## Environment Variables
        \\Standard keys: see zmodu `docs/guide/APP_CONFIG.md` (sqlx and zent share the same names).
        \\```
        \\DB_DRIVER=mysql          # sqlite | mysql | postgres
        \\DB_HOST=127.0.0.1
        \\DB_PORT=3306             # postgres default 5432 when DB_DRIVER=postgres
        \\DB_USER=root
        \\DB_PASS=
        \\DB_NAME=heysen
        \\DB_SQLITE=:memory:       # sqlite path (wins over using DB_NAME as path)
        \\DB_MAX_OPEN=10
        \\DB_MAX_IDLE=5
        \\REDIS_HOST=127.0.0.1
        \\REDIS_PORT=6379
        \\REDIS_PASSWORD=
        \\REDIS_DB=0
        \\CACHE_PREFIX=
        \\HTTP_PORT=8080
        \\JWT_SECRET=              # required with --with-auth / Preflight
        \\```
        \\
        \\## ⛔ CRITICAL: Development Workflow (MUST follow in order)
        \\
        \\**zmodu first principle: zmodu generates everything possible. AI fills only gaps.**
        \\
        \\### 1. Always run zmodu first
        \\```bash
        \\# From SQL file (default)
        \\zmodu scaffold --sql schema.sql --name <project> [flags]
        \\
        \\# From live database
        \\zmodu scaffold --from-db postgresql://user@host/db --name <project>
        \\zmodu scaffold --from-db /path/to/db.sqlite --name <project>
        \\
        \\# Import SQL to DB + generate from live schema
        \\zmodu scaffold --sql schema.sql --from-db sqlite:///db.sqlite --name <project>
        \\```
        \\
        \\### 2. Build verify BEFORE any edits
        \\```bash
        \\zig build     # MUST be 0 errors before AI touches anything
        \\```
        \\
        \\### 3. AI writes ONLY in:
        \\```
        \\src/modules/<name>/service.zig      # add custom methods here
        \\src/modules/<name>/api.zig          # add custom endpoints here
        \\src/business/*.zig                  # cross-module orchestration
        \\src/shared/*.zig                    # shared kernel types
        \\src/compat/*.zig                    # legacy compatibility layer
        \\tests/                              # tests
        \\```
        \\
        \\### 4. Build verify AFTER every edit
        \\```bash
        \\zig build     # every edit must compile
        \\```
        \\
        \\## 🟢 Files you CAN edit
        \\
        \\All files use `@initialized` model — AI may modify freely.
        \\Re-scaffold with `--force` to overwrite; omit `--force` to get `.gen.new` diff.
        \\```
        \\src/modules/<name>/model.zig        # @initialized — extend freely
        \\src/modules/<name>/persistence.zig  # @initialized — add custom queries
        \\src/modules/<name>/service.zig      # @initialized — add business logic
        \\src/modules/<name>/api.zig          # @initialized — add custom routes
        \\src/modules/<name>/module.zig       # @initialized — add dependencies
        \\src/main.zig                        # @initialized — wire providers, memory, guards
        \\build.zig                            # @initialized — add C libs, test targets
        \\build.zig.zon                        # @initialized — add dependencies
        \\```
        \\
        \\## File Markers
        \\
        \\All files use `//! @initialized by zmodu — AI may modify freely`. AI can edit directly.
        \\Re-scaffold with `--force` to overwrite; omit `--force` to get `.gen.new` diff for review.
        \\
        \\## Module Structure (5 files per module)
        \\
        \\Flat modules (no subsystem):
        \\```
        \\src/modules/<name>/
        \\├── module.zig       # lifecycle + barrel re-exports + health checks
        \\├── model.zig        # data structs (sql_table_name + fields)
        \\├── persistence.zig  # ORM Repository(T) + custom queries
        \\├── service.zig      # CRUD + validation + EventBus + tenant filtering
        \\└── api.zig          # pub const routes + typed handlers
        \\```
        \\
        \\Imports for subsystem modules use underscore var names:
        \\```zig
        \\const shop_orders = @import("modules/shop/orders/module.zig");
        \\const crm_customers = @import("modules/crm/customers/module.zig");
        \\```
        \\
        \\## Shared Kernel
        \\```
        \\src/shared/
        \\├── types.zig        # cross-module types
        \\├── errors.zig       # unified error codes
        \\└── response.zig     # uniform API response wrapper
        \\```
        \\(Event types live in each module's service.zig as `<Module>Event` —
        \\ main.zig wires one `ThreadSafeEventBus` per module.)
        \\
        \\## Verify after every change:
        \\```
        \\bash scripts/dev.sh   # fmt + build + forced tests + doctor + harden + audit --json
        \\```
        \\AI entry points: `zmodu context --json` (project map: stack, modules, rules,
        \\templates, gates) and `.zmodu/templates/*.zig` (copy & fill, never invent APIs).
        \\
        \\## Digital Life (.life/)
        \\
        \\Evolutionary memory in `.life/`:
        \\- `.life/DNA.md` — project genome (birth record, never deleted)
        \\- `.life/tree/` — version evolution tree
        \\- `.life/memory/decisions.jsonl` — all design decisions
        \\
        \\Read `.life/` first to understand project history.
        \\
        \\## Key Framework Types
        \\| Type | Path | Use |
        \\|------|------|-----|
        \\| Context | zmodu.http.Context | Request/response |
        \\| Server | zmodu.http.Server | HTTP server |
        \\| Router.scope | http.Router.scope(...).get/post/ws | Runtime route registration (outside catalog) |
        \\| SqlxBackend | zmodu.data.SqlxBackend | DB backend |
        \\| Repository(T) | zmodu.data.Repository(T) | Typed ORM repo |
        \\| scopedQuery(T, exec, tid) | zmodu.data.scopedQuery | Tenant-safe chainable SQL |
        \\| withTx | zmodu.data.SqlxBackend.withTx | Auto commit/rollback + ctx deadline |
        \\| HealthEndpoint | zmodu.HealthEndpoint | Health checks |
        \\| EventBus(T) | zmodu.EventBus(T) | Typed event bus |
        \\| Application | zmodu.Application | App lifecycle |
        \\| ConnectionRegistry | zmodu.im.ConnectionRegistry | userId→connection map |
        \\| WsFramer | zmodu.im.WsFramer | RFC 6455 frame r/w |
        \\| BufferPool | zmodu.im.BufferPool | Shared 4KB buffer pool |
        \\| Tool | zmodu.ai.Tool | Agent-callable function |
        \\| SkillRegistry | zmodu.ai.SkillRegistry | Tool registry + dispatch |
        \\
        \\
    );
    try buf.appendSlice(allocator, skill_cards.agentsSqlCard(stack_kind));
    try buf.appendSlice(allocator,
        \\## IM Module (--with-websocket)
        \\
        \\Real-time messaging with WebSocket push:
        \\- REST: POST /im/send, GET /im/messages, GET /im/conversations
        \\- WebSocket: /im/ws?userId=N (RFC 6455)
        \\- Gateway: onConnect→session, onMessage→dispatch, onClose→cleanup
        \\- Relay: write DB → push to online user via ConnectionRegistry
        \\- See src/modules/im/PERF.md for kernel tuning + deployment guide
        \\
        \\## AI Programming Best Practices
        \\
        \\### AI Chat (--with-aichat)
        \\
        \\Multi-turn LLM conversations with cache-optimized message ordering:
        \\- POST /admin-api/ai/chat/send?conversationId=N (body=user message)
        \\- POST /admin-api/ai/chat/stream?conversationId=N (SSE, Accept: text/event-stream)
        \\- GET /admin-api/ai/chat/conversations, GET /admin-api/ai/chat/messages?conversationId=N
        \\- Provider: init AiProvider with HttpClient pool + deepseek-v4-flash
        \\- Memory: MemoryStore.remember/recall for cross-session context
        \\- Cache: messages ordered system→memories→history→query for prefix caching
        \\```zig
        \\var http = zmodu.http.HttpClient.init(allocator, io, 10, 30000);
        \\var provider = ai_chat.provider.AiProvider.init(allocator, &http, endpoint, key, model);
        \\ai_chat_svc.setProvider(provider);
        \\ai_chat_svc.setSystemPrompt("You are a helpful assistant.");
        \\```
        \\
        \\### AI Agent (--with-agent)
        \\
        \\ReAct loop via first-class `zmodu.ai.Agent` + SkillRegistry:
        \\- POST /admin-api/ai/agent/run JSON `{"goal":"..."}` (query `goal` still accepted) — execute agent with tool access
        \\- GET /admin-api/ai/agent/runs — list agent run history
        \\- Skills: register via SkillRegistry; prefer allowlist + tool_timeout_ms
        \\- Optional: AgentAuditLog, AgentMetrics.toPrometheusFormat, Retriever for RAG context
        \\```zig
        \\var registry = zmodu.ai.SkillRegistry.init(allocator, io);
        \\try registry.register(.{ .name = "lookup", .description = "...", .parameters = &.{}, .handler = myHandler });
        \\var guard = zmodu.ai.Guard.init(.{});
        \\var agent = zmodu.ai.Agent{ .provider = &provider, .registry = &registry, .allowlist = &.{"lookup"}, .guard = &guard };
        \\```
        \\
        \\### SSE Streaming
        \\```zig
        \\var sse = try zmodu.http.SseWriter.init(ctx);
        \\try sse.sendEvent("message", "hello");  // named event
        \\try sse.sendData("{json}");              // data-only
        \\try sse.heartbeat();                    // keep-alive
        \\try sse.done();                         // [DONE] signal
        \\```
        \\
        \\## Security Best Practices
        \\
        \\### CSRF Protection
        \\```zig
        \\var csrf = zmodu.security.CsrfProtection.init(io);
        \\server.addMiddleware(csrf.middleware());  // validates X-CSRF-Token on POST/PUT/DELETE
        \\```
        \\
        \\### Security Headers
        \\```zig
        \\server.addMiddleware(zmodu.security.securityHeadersMiddleware(&zmodu.security.defaultSecurityHeaders));
        \\```
        \\
        \\### Auth Rate Limiting
        \\```zig
        \\var auth_limiter = try zmodu.security.authRateLimitMiddleware(allocator, 5, 60);
        \\server.addMiddleware(auth_limiter);  // 5 attempts per 60s window
        \\```
        \\
        \\### Path Traversal Prevention
        \\```zig
        \\const safe_path = try zmodu.security.sanitizePath(user_input);
        \\// Rejects: .., null bytes, /, \\ — returns error.InvalidPath
        \\```
        \\
        \\### Multi-Tenant Isolation
        \\- Tables with the tenant column (default `tenant_id`, or `--tenant-column app_id`) auto-generate `listByTenant()` / `getByTenant()`
        \\- Always filter by that column. Take tenant id from the JWT `aud` attr (`ctx.tenantId()` / `ctx.getAttr("tenant_id")`), never from query, form, body, or path
        \\- At runtime: `zmodu.setTenantColumn("app_id")` so TenantInterceptor matches
        \\```zig
        \\const tenant_id = ctx.tenantId() orelse return http.respondErr(ctx, error.Unauthorized);
        \\const results = try svc.listUsers(page, size, tenant_id);
        \\const user = try svc.getUsersByTenant(id, tenant_id);
        \\```
        \\
        \\### Error Codes
        \\Use `http.respondErr` (optional RFC 7807 via `setErrorMap` / `useRfc7807Errors`):
        \\```zig
        \\return http.respondErr(ctx, error.NotFound);
        \\```
        \\
        \\## Performance Patterns
        \\
        \\### Request Arena (automatic)
        \\Context uses per-connection ArenaAllocator — 0 heap allocs per request.
        \\Arena resets between keep-alive requests via `ctx.resetArena()`.
        \\
        \\### Infallible Hot Paths
        \\`ensureTotalCapacity` at init + `*AssumeCapacity` at runtime:
        \\- SkillRegistry.register() — 0 allocs
        \\- EventBus.subscribe() — 0 allocs
        \\- ConnectionRegistry.register() — 0 allocs (object pool)
        \\- MemoryStore.remember() — 0 allocs
        \\
        \\### Connection Tuning
        \\```zig
        \\var server = zmodu.http.Server.initWithConfig(io, allocator, .{
        \\    .port = 8080,
        \\    .connection_stack_size = 128 * 1024,  // default 128KB (was 8MB)
        \\    .max_requests_per_conn = 100,
        \\});
        \\```
        \\
        \\## Troubleshooting
        \\
        \\### 404 when route is registered
        \\1. Delete build cache: `rm -rf .zig-cache zig-out`
        \\2. Rebuild: `zig build`
        \\3. Check debug log: `[Router] no match: GET /path` in server logs
        \\4. Verify method match (GET vs POST)
        \\5. Verify wildcard doesn't shadow exact route (exact wins after v0.13.1)
        \\
        \\### zig build cache issues
        \\If modified source produces old output, delete `.zig-cache` directory.
        \\Zig caches compiled artifacts by source hash — corrupted cache persists.
        \\## Web4 Module (--with-web4)
        \\
        \\Decentralized identity + monetization:
        \\- POST /web4/identity/create — generate did:key Ed25519 identity
        \\- POST /web4/invoice/create — create x402 payment invoice
        \\- GET /web4/identity/{did} — resolve DID document
        \\
    );
    return buf.toOwnedSlice(allocator);
}

fn generateMainZig(allocator: std.mem.Allocator, project_name: []const u8) ![]const u8 {
    const tpl =
        \\const std = @import("std");
        \\const zmodu = @import("zmodu");
        \\
        \\pub fn main(_: std.process.Init) !void {
        \\    std.log.info("Application '{{PROJECT_NAME}}' started!", .{});
        \\
        \\    // TODO: Add your modules via `zmodu module <name>`
        \\    // Then wire them in (bind the builder first — a temporary is `*const`):
        \\    //   var b = zmodu.builder(allocator, init.io);
        \\    //   defer b.deinit();
        \\    //   var app = try b.build(.{ ... });
        \\}
        \\
    ;
    return replaceAllStr(allocator, tpl, "{{PROJECT_NAME}}", project_name);
}

fn generateModule(allocator: std.mem.Allocator, module_name: []const u8) ![]const u8 {
    // Same shape as ORM-generated modules (AGENTS.md: init/deinit, api.Module fields).
    return generateModuleZig(allocator, module_name, "&.{}");
}

/// `zmodu module <name> --full`: the rest of the module skeleton. `module.zig`
/// alone is a declaration — a module that earns the name owns its layer files
/// (model / persistence / service / api / root, see `docs/guide/MODULE_LAYERS.md`).
fn writeModuleSkeleton(
    io: std.Io,
    allocator: std.mem.Allocator,
    module_name: []const u8,
    module_dir: []const u8,
    opts: GenOptions,
) !void {
    const pascal = try toPascalCase(allocator, module_name);
    defer allocator.free(pascal);

    const files = [_]struct { name: []const u8, body: []const u8 }{
        .{ .name = "model.zig", .body = module_model_tpl },
        .{ .name = "persistence.zig", .body = module_persistence_tpl },
        .{ .name = "service.zig", .body = module_service_tpl },
        .{ .name = "api.zig", .body = module_api_tpl },
        .{ .name = "root.zig", .body = module_root_tpl },
        .{ .name = "module_test.zig", .body = module_test_tpl },
    };
    for (files) |f| {
        const path = try allocator.print("{s}/{s}", .{ module_dir, f.name });
        defer allocator.free(path);
        const body = try orm_tpl.expandTemplate(
            allocator,
            f.body,
            &.{ "{{NAME}}", "{{PASCAL_NAME}}" },
            &.{ module_name, pascal },
        );
        defer allocator.free(body);
        try safeWrite(io, allocator, path, body, opts);
    }
    std.log.info("Module skeleton written: {d} files under {s}", .{ files.len, module_dir });
}

const module_model_tpl =
    \\//! Row shape for the `{{NAME}}` module: fields mirror columns 1:1.
    \\//! No SQL here — persistence owns the statements (docs/guide/MODULE_LAYERS.md).
    \\
    \\pub const {{PASCAL_NAME}} = struct {
    \\    id: i64 = 0,
    \\    created_at: i64 = 0,
    \\    updated_at: i64 = 0,
    \\};
    \\
;

const module_persistence_tpl =
    \\//! Parameterized SQL for `{{NAME}}`. Every statement takes `?` arguments —
    \\//! never interpolate values into SQL (docs/guide/BEST_PRACTICES.md).
    \\
    \\pub const find_by_id =
    \\    "SELECT id, created_at, updated_at FROM {{NAME}} WHERE id = ?";
    \\pub const insert_row =
    \\    "INSERT INTO {{NAME}} (created_at, updated_at) VALUES (?, ?)";
    \\
;

const module_service_tpl =
    \\//! `{{PASCAL_NAME}}` service: commands in, results out; the transaction
    \\//! boundary lives here (docs/guide/MODULE_LAYERS.md). SQL stays in persistence.zig.
    \\
    \\const std = @import("std");
    \\const model = @import("model.zig");
    \\
    \\pub const Service = struct {
    \\    allocator: std.mem.Allocator,
    \\
    \\    pub fn init(allocator: std.mem.Allocator) Service {
    \\        return .{ .allocator = allocator };
    \\    }
    \\
    \\    pub fn deinit(self: *Service) void {
    \\        _ = self;
    \\    }
    \\
    \\    /// Replace with a real command once the table exists.
    \\    pub fn save(self: *Service, row: model.{{PASCAL_NAME}}) !model.{{PASCAL_NAME}} {
    \\        _ = self;
    \\        return row;
    \\    }
    \\};
    \\
;

const module_api_tpl =
    \\//! `{{PASCAL_NAME}}` HTTP surface (ComptimeRouter). `.jwt` is the secure
    \\//! default — switching a route to `.public` should be a deliberate line.
    \\
    \\const http = @import("zmodu").http;
    \\
    \\pub fn Api(comptime Service: type) type {
    \\    return struct {
    \\        const Self = @This();
    \\        service: *Service,
    \\
    \\        pub const module_name = "{{NAME}}";
    \\        pub const nest = .{"{{NAME}}"};
    \\        pub const State = Self;
    \\
    \\        pub const routes = [_]http.RouteSpec(State){
    \\            .{ .method = .GET, .path = "ping", .handler = ping, .meta = .{ .auth = .jwt, .permission = "{{NAME}}:read" } },
    \\        };
    \\
    \\        fn ping(ctx: *http.Context, self: *State) !void {
    \\            _ = self;
    \\            try ctx.jsonStruct(200, .{ .ok = true });
    \\        }
    \\    };
    \\}
    \\
;

const module_root_tpl =
    \\//! Barrel for `{{NAME}}` — import this from outside the module, never the
    \\//! layer files directly (docs/guide/MODULITH.md).
    \\
    \\pub const model = @import("model.zig");
    \\pub const persistence = @import("persistence.zig");
    \\pub const service = @import("service.zig");
    \\pub const api = @import("api.zig");
    \\
;

const module_test_tpl =
    \\//! Smoke test for `{{NAME}}`. Wire it into the module's arch/test root so it
    \\//! runs with `zig build test`.
    \\
    \\const std = @import("std");
    \\const service_mod = @import("service.zig");
    \\
    \\test "{{NAME}}: the service returns the row it was given" {
    \\    var service = service_mod.Service.init(std.testing.allocator);
    \\    defer service.deinit();
    \\    const out = try service.save(.{ .id = 1 });
    \\    try std.testing.expectEqual(@as(i64, 1), out.id);
    \\}
    \\
;

fn generateEvent(allocator: std.mem.Allocator, event_name: []const u8) ![]const u8 {
    const pascal_name = try toPascalCase(allocator, event_name);
    defer allocator.free(pascal_name);
    return orm_tpl.expandTemplate(allocator, orm_tpl.event_tpl, &.{ "{{EVENT_NAME}}", "{{PASCAL_NAME}}" }, &.{ event_name, pascal_name });
}

fn generateApi(allocator: std.mem.Allocator, api_name: []const u8) ![]const u8 {
    const pascal_name = try toPascalCase(allocator, api_name);
    defer allocator.free(pascal_name);
    return orm_tpl.expandTemplate(allocator, orm_tpl.api_standalone_tpl, &.{ "{{API_NAME}}", "{{PASCAL_NAME}}" }, &.{ api_name, pascal_name });
}

fn writeFile(io: std.Io, path: []const u8, content: []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, content);
}

fn ensureDirGen(io: std.Io, path: []const u8, opts: GenOptions) !void {
    if (opts.dry_run) {
        std.log.info("[dry-run] mkdir -p {s}", .{path});
        return;
    }
    try std.Io.Dir.cwd().createDirPath(io, path);
}

fn fileExists(io: std.Io, path: []const u8) bool {
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    f.close(io);
    return true;
}

fn appendOptionalModuleSchemas(
    io: std.Io,
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    sopts: ScaffoldOpts,
    gen_opts: GenOptions,
) !void {
    const schema_out = try allocator.print("{s}/schema.sql", .{project_dir});
    defer allocator.free(schema_out);
    const current: ?[]u8 = if (fileExists(io, schema_out))
        try std.Io.Dir.cwd().readFileAlloc(io, schema_out, allocator, std.Io.Limit.limited(100 * 1024 * 1024))
    else
        null;
    defer if (current) |c| allocator.free(c);

    var extra = std.ArrayList(u8).empty;
    defer extra.deinit(allocator);
    const module_schemas = [_]struct { enabled: bool, rel: []const u8, marker: []const u8 }{
        .{ .enabled = sopts.with_aichat, .rel = "src/modules/ai/chat/schema.sql", .marker = "CREATE TABLE IF NOT EXISTS ai_conversation" },
        .{ .enabled = sopts.with_websocket, .rel = "src/modules/im/schema.sql", .marker = "CREATE TABLE IF NOT EXISTS im_message" },
        .{ .enabled = sopts.with_agent, .rel = "src/modules/ai/agent/schema.sql", .marker = "CREATE TABLE IF NOT EXISTS ai_agent_run" },
        .{ .enabled = sopts.with_web4, .rel = "src/modules/web4/schema.sql", .marker = "CREATE TABLE IF NOT EXISTS web4_identity" },
    };
    for (module_schemas) |item| {
        if (!item.enabled) continue;
        // Re-running scaffold must not duplicate the optional module's DDL.
        if (current) |c| if (std.mem.indexOf(u8, c, item.marker) != null) continue;
        const path = try allocator.print("{s}/{s}", .{ project_dir, item.rel });
        defer allocator.free(path);
        const body = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, std.Io.Limit.limited(4 * 1024 * 1024)) catch continue;
        defer allocator.free(body);
        if (extra.items.len == 0) try extra.appendSlice(allocator, "\n");
        try extra.appendSlice(allocator, "\n");
        try extra.appendSlice(allocator, body);
        if (body.len == 0 or body[body.len - 1] != '\n') try extra.append(allocator, '\n');
    }
    if (extra.items.len == 0) return;
    var merged = std.ArrayList(u8).empty;
    defer merged.deinit(allocator);
    if (current) |c| try merged.appendSlice(allocator, c);
    try merged.appendSlice(allocator, extra.items);
    try safeWrite(io, allocator, schema_out, merged.items, gen_opts);
}

/// Check if a file has uncommitted changes in git.
fn hasUncommittedChanges(io: std.Io, allocator: std.mem.Allocator, path: []const u8) bool {
    const result = std.process.run(allocator, io, .{
        .argv = &.{ "git", "diff", "--quiet", "--", path },
    }) catch return true; // git not available → treat as modified
    defer {
        allocator.free(result.stderr);
        allocator.free(result.stdout);
    }
    if (result.term != .exited) return true;
    return result.term.exited != 0;
}

/// Write file safely: rewrite in place only when the manifest proves the file
/// is still the one we generated; anything else the user may have touched is
/// preserved next to a `<path>.gen.new` copy, unless `--force`.
fn safeWrite(io: std.Io, allocator: std.mem.Allocator, path: []const u8, content: []const u8, opts: GenOptions) !void {
    if (opts.dry_run) {
        std.log.info("[dry-run] write {s} ({d} bytes)", .{ path, content.len });
        return;
    }

    const exists = fileExists(io, path);
    // `--force`, a file we already wrote earlier in this same command, or a
    // file the manifest still vouches for is ours to rewrite in place. This
    // lets step 8.5 append optional module DDL to the schema.sql step 8 just
    // wrote without parking a confusing `.gen.new` copy next to it.
    const in_place = opts.force or (exists and
        (wasWrittenThisRun(opts.written, path) or isGeneratedUnchanged(io, allocator, path, opts)));

    var new_path_buf: ?[]const u8 = null;
    const target = if (exists and !in_place) blk: {
        new_path_buf = try allocator.print("{s}.gen.new", .{path});
        std.log.info("File exists: generated update at {s}", .{new_path_buf.?});
        break :blk new_path_buf.?;
    } else path;
    defer if (new_path_buf) |p| allocator.free(p);

    const file = std.Io.Dir.cwd().createFile(io, target, .{ .truncate = true }) catch |err| {
        std.log.err("Cannot write {s}: {any}", .{ target, err });
        return err;
    };
    defer file.close(io);
    try file.writeStreamingAll(io, content);

    // Only the real target becomes ours; a `.gen.new` copy means the file on
    // disk is still the user's, so the next manifest must not claim it.
    if (opts.written) |written| {
        if (new_path_buf == null) try written.record(allocator, path);
    }
}

/// True when this command already wrote `path` to its real target, so a later
/// step in the same scaffold may refine it (e.g. appending optional schemas).
fn wasWrittenThisRun(written: ?*const WrittenFiles, path: []const u8) bool {
    const w = written orelse return false;
    for (w.paths.items) |p| {
        if (std.mem.eql(u8, p, path)) return true;
    }
    return false;
}

/// True when `path` still holds exactly the bytes we recorded in the manifest —
/// our file, nobody touched it, so regenerating over it is idempotent.
fn isGeneratedUnchanged(io: std.Io, allocator: std.mem.Allocator, path: []const u8, opts: GenOptions) bool {
    const root = opts.manifest_root orelse return false;
    const manifest = opts.manifest_files orelse return false;
    const key = manifestKey(path, root) orelse return false;
    return incremental.isUnchanged(allocator, io, root, key, manifest);
}

/// Manifest keys are paths relative to the project root. Every caller builds
/// `path` from the same root it hands us, so stripping `root/` yields the key;
/// a path that does not sit under the root is reported as "not ours" rather
/// than guessed at.
fn manifestKey(path: []const u8, root: []const u8) ?[]const u8 {
    const p = stripLeadingDots(path);
    const r = std.mem.trimEnd(u8, stripLeadingDots(root), "/");
    // `.` (and `./`, and an empty prefix) means the caller is already inside the
    // project root and `path` is the key.
    if (r.len == 0 or std.mem.eql(u8, r, ".")) {
        return if (p.len > 0 and p[0] != '/' and !std.mem.startsWith(u8, p, "..")) p else null;
    }
    if (std.mem.startsWith(u8, p, r) and p.len > r.len and p[r.len] == '/') return p[r.len + 1 ..];
    return null;
}

/// Drop leading `./` so `./foo/bar` and `foo/bar` name the same file.
fn stripLeadingDots(s: []const u8) []const u8 {
    var out = s;
    while (out.len >= 2 and out[0] == '.' and out[1] == '/') out = out[2..];
    return out;
}

/// Legacy wrapper — delegates to safeWrite. Remove after migration complete.
fn writeFileGen(io: std.Io, path: []const u8, content: []const u8, opts: GenOptions) !void {
    _ = io;
    _ = path;
    _ = content;
    _ = opts;
}

// ==== §5  ORM code generation ====

pub const ColumnType = enum {
    int,
    string,
    bool,
    float,
    datetime,
    unknown,
};

pub const ColumnDef = struct {
    name: []const u8,
    col_type: ColumnType,
    nullable: bool,
    is_primary_key: bool,
    is_unique: bool,
    has_default: bool,
    default_sql: ?[]const u8 = null,
    comment: ?[]const u8,
};

pub const ForeignKey = struct {
    column_name: []const u8,
    ref_table: []const u8,
    ref_column: []const u8,
};

pub const TableDef = struct {
    name: []const u8,
    columns: []ColumnDef,
    foreign_keys: []ForeignKey,
};

fn zigScalarColumnType(col_type: ColumnType) []const u8 {
    return switch (col_type) {
        .int => "i64",
        .string => "[]const u8",
        .bool => "bool",
        .float => "f64",
        .datetime => "[]const u8",
        .unknown => "[]const u8",
    };
}

fn pkColumnZigType(table: TableDef) []const u8 {
    for (table.columns) |col| {
        if (col.is_primary_key) return zigScalarColumnType(col.col_type);
    }
    return "i64";
}

fn tablesNeedPkParse(tables: []const TableDef) bool {
    for (tables) |table| {
        const t = pkColumnType(table);
        if (t == .bool or t == .float) return true;
    }
    return false;
}

fn pkColumnType(table: TableDef) ColumnType {
    for (table.columns) |col| {
        if (col.is_primary_key) return col.col_type;
    }
    return .int;
}

fn emitPkLookup(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, table: TableDef) !void {
    switch (pkColumnType(table)) {
        .string, .datetime, .unknown => try buf.appendSlice(allocator, "        const id = ctx.queryStr(\"id\", \"\");\n"),
        .int => try buf.appendSlice(allocator, "        const id = ctx.queryInt(i64, \"id\", 0);\n"),
        .bool => try buf.appendSlice(allocator,
            \\        const id_text = ctx.queryStr("id", "");
            \\        const id: bool = if (std.mem.eql(u8, id_text, "true") or std.mem.eql(u8, id_text, "1")) true else if (std.mem.eql(u8, id_text, "false") or std.mem.eql(u8, id_text, "0")) false else {
            \\            try R.wrapErr(ctx, .validation_failed, "invalid id");
            \\            return;
            \\        };
            \\
        ),
        .float => try buf.appendSlice(allocator,
            \\        const id = std.fmt.parseFloat(f64, ctx.queryStr("id", "")) catch {
            \\            try R.wrapErr(ctx, .validation_failed, "invalid id");
            \\            return;
            \\        };
            \\
        ),
    }
}

fn skipSqlQuoted(text: []const u8, i: *usize) bool {
    if (i.* >= text.len) return false;
    const quote = text[i.*];
    if (quote != '\'' and quote != '"' and quote != '`') return false;
    i.* += 1;
    while (i.* < text.len) : (i.* += 1) {
        if (text[i.*] == '\\' and i.* + 1 < text.len) {
            i.* += 1;
            continue;
        }
        if (text[i.*] == quote) {
            if (quote == '\'' and i.* + 1 < text.len and text[i.* + 1] == '\'') {
                i.* += 1;
                continue;
            }
            i.* += 1;
            return true;
        }
    }
    return true;
}

/// Postgres `$$…$$` / `$tag$…$tag$`. `$1` placeholders are not quotes.
fn skipSqlDollarQuote(text: []const u8, i: *usize) bool {
    if (i.* >= text.len or text[i.*] != '$') return false;
    var tag_end = i.* + 1;
    while (tag_end < text.len and (std.ascii.isAlphanumeric(text[tag_end]) or text[tag_end] == '_')) tag_end += 1;
    if (tag_end >= text.len or text[tag_end] != '$') return false;
    const tag = text[i.* .. tag_end + 1];
    var j = tag_end + 1;
    while (j + tag.len <= text.len) : (j += 1) {
        if (std.mem.eql(u8, text[j .. j + tag.len], tag)) {
            i.* = j + tag.len;
            return true;
        }
    }
    i.* = text.len;
    return true;
}

/// `REFERENCES [schema.]table` — keep the table, not the schema qualifier.
fn readSqlRefTable(text: []const u8, i: *usize) []const u8 {
    var last: []const u8 = "";
    while (true) {
        skipWhitespaceAndComments(text, i);
        if (i.* >= text.len) return last;
        const start = i.*;
        if (text[i.*] == '`' or text[i.*] == '"' or text[i.*] == '[') {
            const close: u8 = if (text[i.*] == '[') ']' else text[i.*];
            i.* += 1;
            const inner = i.*;
            while (i.* < text.len and text[i.*] != close) i.* += 1;
            last = text[inner..i.*];
            if (i.* < text.len) i.* += 1;
        } else {
            while (i.* < text.len and (std.ascii.isAlphanumeric(text[i.*]) or text[i.*] == '_')) i.* += 1;
            last = text[start..i.*];
        }
        skipWhitespaceAndComments(text, i);
        if (i.* < text.len and text[i.*] == '.') {
            i.* += 1;
            continue;
        }
        return last;
    }
}

fn skipWhitespaceAndComments(text: []const u8, i: *usize) void {
    while (i.* < text.len) {
        if (std.ascii.isWhitespace(text[i.*])) {
            i.* += 1;
            continue;
        }
        if (text[i.*] == '-' and i.* + 1 < text.len and text[i.* + 1] == '-') {
            i.* += 2;
            while (i.* < text.len and text[i.*] != '\n') i.* += 1;
            continue;
        }
        if (text[i.*] == '/' and i.* + 1 < text.len and text[i.* + 1] == '*') {
            i.* += 2;
            while (i.* + 1 < text.len and !(text[i.*] == '*' and text[i.* + 1] == '/')) i.* += 1;
            if (i.* + 1 < text.len) {
                i.* += 2;
            } else {
                i.* = text.len;
            }
            continue;
        }
        break;
    }
}

fn parseKeyword(text: []const u8, i: *usize, keyword: []const u8) bool {
    skipWhitespaceAndComments(text, i);
    const end = i.* + keyword.len;
    if (end > text.len) return false;
    const slice = text[i.*..end];
    if (!std.mem.eql(u8, &[_]u8{std.ascii.toUpper(slice[0])}, &[_]u8{std.ascii.toUpper(keyword[0])}) and slice.len != keyword.len) {
        // quick check
    }
    for (slice, keyword) |c, k| {
        if (std.ascii.toUpper(c) != std.ascii.toUpper(k)) return false;
    }
    // ensure boundary
    if (end < text.len and (std.ascii.isAlphabetic(text[end]) or text[end] == '_')) return false;
    i.* = end;
    return true;
}

fn skipIdentToken(text: []const u8, i: *usize) bool {
    skipWhitespaceAndComments(text, i);
    if (i.* >= text.len) return false;
    const c = text[i.*];
    if (c == '"' or c == '`' or c == '[') {
        const close: u8 = if (c == '[') ']' else c;
        i.* += 1;
        while (i.* < text.len and text[i.*] != close) i.* += 1;
        if (i.* < text.len) i.* += 1;
        return true;
    }
    if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    i.* += 1;
    while (i.* < text.len and (std.ascii.isAlphanumeric(text[i.*]) or text[i.*] == '_')) i.* += 1;
    return true;
}

fn nextIsOpenParen(text: []const u8, i: usize) bool {
    var j = i;
    skipWhitespaceAndComments(text, &j);
    return j < text.len and text[j] == '(';
}

/// Table-level clauses (`KEY idx (col)`, `UNIQUE (col)`, `CONSTRAINT …`)
/// vs columns whose names merely start with those keywords (`key TEXT`,
/// `index INTEGER`, `unique_id INTEGER`).
fn looksLikeTableConstraint(text: []const u8) bool {
    var i: usize = 0;
    if (parseKeyword(text, &i, "CONSTRAINT")) {
        if (!skipIdentToken(text, &i)) return false;
        return parseKeyword(text, &i, "CHECK") or
            parseKeyword(text, &i, "UNIQUE") or
            parseKeyword(text, &i, "PRIMARY") or
            parseKeyword(text, &i, "FOREIGN") or
            nextIsOpenParen(text, i);
    }
    if (parseKeyword(text, &i, "CHECK")) return nextIsOpenParen(text, i);
    if (parseKeyword(text, &i, "PRIMARY")) return parseKeyword(text, &i, "KEY");
    if (parseKeyword(text, &i, "FOREIGN")) return parseKeyword(text, &i, "KEY");
    if (parseKeyword(text, &i, "FULLTEXT") or parseKeyword(text, &i, "SPATIAL")) {
        return parseKeyword(text, &i, "KEY") or parseKeyword(text, &i, "INDEX") or nextIsOpenParen(text, i);
    }
    if (parseKeyword(text, &i, "UNIQUE")) {
        if (nextIsOpenParen(text, i)) return true;
        if (!(parseKeyword(text, &i, "KEY") or parseKeyword(text, &i, "INDEX"))) return false;
        if (nextIsOpenParen(text, i)) return true;
        if (!skipIdentToken(text, &i)) return false;
        if (parseKeyword(text, &i, "USING")) _ = skipIdentToken(text, &i);
        return nextIsOpenParen(text, i);
    }
    if (parseKeyword(text, &i, "INDEX") or parseKeyword(text, &i, "KEY")) {
        if (nextIsOpenParen(text, i)) return true;
        if (!skipIdentToken(text, &i)) return false;
        if (parseKeyword(text, &i, "USING")) _ = skipIdentToken(text, &i);
        return nextIsOpenParen(text, i);
    }
    return false;
}

fn maskKeywordParens(buf: []u8, keyword: []const u8) void {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, buf, i, keyword)) |idx| {
        const before_ok = idx == 0 or !(std.ascii.isAlphanumeric(buf[idx - 1]) or buf[idx - 1] == '_');
        const after = idx + keyword.len;
        const after_ok = after >= buf.len or !(std.ascii.isAlphanumeric(buf[after]) or buf[after] == '_');
        if (!before_ok or !after_ok) {
            i = idx + 1;
            continue;
        }
        var p = after;
        while (p < buf.len and (buf[p] == ' ' or buf[p] == '\t' or buf[p] == '\n' or buf[p] == '\r')) p += 1;
        if (p >= buf.len or buf[p] != '(') {
            i = after;
            continue;
        }
        var depth: usize = 0;
        var j = p;
        while (j < buf.len) : (j += 1) {
            if (buf[j] == '(') depth += 1;
            if (buf[j] == ')') {
                depth -= 1;
                if (depth == 0) {
                    j += 1;
                    break;
                }
            }
        }
        var k = idx;
        while (k < j) : (k += 1) buf[k] = ' ';
        i = j;
    }
}

fn maskSqlNoise(buf: []u8) void {
    var i: usize = 0;
    while (i < buf.len) {
        if (buf[i] == '\'' or buf[i] == '"' or buf[i] == '`') {
            const quote = buf[i];
            i += 1;
            while (i < buf.len) : (i += 1) {
                if (buf[i] == '\\' and i + 1 < buf.len) {
                    buf[i] = ' ';
                    buf[i + 1] = ' ';
                    i += 1;
                    continue;
                }
                if (buf[i] == quote) {
                    if (quote == '\'' and i + 1 < buf.len and buf[i + 1] == '\'') {
                        buf[i] = ' ';
                        buf[i + 1] = ' ';
                        i += 1;
                        continue;
                    }
                    break;
                }
                buf[i] = ' ';
            }
            if (i < buf.len) i += 1;
            continue;
        }
        if (buf[i] == '$') {
            var tag_end = i + 1;
            while (tag_end < buf.len and (std.ascii.isAlphanumeric(buf[tag_end]) or buf[tag_end] == '_')) tag_end += 1;
            if (tag_end < buf.len and buf[tag_end] == '$') {
                const tag = buf[i .. tag_end + 1];
                var j = tag_end + 1;
                while (j + tag.len <= buf.len) : (j += 1) {
                    if (std.mem.eql(u8, buf[j .. j + tag.len], tag)) {
                        var k = i;
                        while (k < j + tag.len) : (k += 1) buf[k] = ' ';
                        i = j + tag.len;
                        break;
                    }
                } else {
                    while (i < buf.len) : (i += 1) buf[i] = ' ';
                }
                continue;
            }
        }
        if (buf[i] == '-' and i + 1 < buf.len and buf[i + 1] == '-') {
            while (i < buf.len and buf[i] != '\n') : (i += 1) buf[i] = ' ';
            continue;
        }
        if (buf[i] == '/' and i + 1 < buf.len and buf[i + 1] == '*') {
            buf[i] = ' ';
            buf[i + 1] = ' ';
            i += 2;
            while (i + 1 < buf.len and !(buf[i] == '*' and buf[i + 1] == '/')) : (i += 1) buf[i] = ' ';
            if (i + 1 < buf.len) {
                buf[i] = ' ';
                buf[i + 1] = ' ';
                i += 2;
            } else {
                while (i < buf.len) : (i += 1) buf[i] = ' ';
            }
            continue;
        }
        i += 1;
    }
}

fn parseQualifiedTableName(allocator: std.mem.Allocator, text: []const u8, i: *usize) ![]const u8 {
    var name = try parseIdentifier(allocator, text, i);
    errdefer allocator.free(name);
    while (true) {
        skipWhitespaceAndComments(text, i);
        if (i.* >= text.len or text[i.*] != '.') break;
        i.* += 1;
        const next = try parseIdentifier(allocator, text, i);
        allocator.free(name);
        name = next;
    }
    return name;
}

fn parseIdentifier(allocator: std.mem.Allocator, text: []const u8, i: *usize) ![]const u8 {
    skipWhitespaceAndComments(text, i);
    if (i.* < text.len and text[i.*] == '`') {
        i.* += 1;
        const name_start = i.*;
        while (i.* < text.len and text[i.*] != '`') i.* += 1;
        const name = text[name_start..i.*];
        if (i.* < text.len and text[i.*] == '`') i.* += 1;
        return try allocator.dupe(u8, name);
    }
    if (i.* < text.len and text[i.*] == '"') {
        i.* += 1;
        const name_start = i.*;
        while (i.* < text.len and text[i.*] != '"') i.* += 1;
        const name = text[name_start..i.*];
        if (i.* < text.len and text[i.*] == '"') i.* += 1;
        return try allocator.dupe(u8, name);
    }
    const name_start = i.*;
    while (i.* < text.len and (std.ascii.isAlphanumeric(text[i.*]) or text[i.*] == '_')) i.* += 1;
    return try allocator.dupe(u8, text[name_start..i.*]);
}
fn parseColumnTypeName(text: []const u8, i: *usize) ColumnType {
    skipWhitespaceAndComments(text, i);
    const start = i.*;
    while (i.* < text.len and !std.ascii.isWhitespace(text[i.*]) and text[i.*] != '(' and text[i.*] != ')' and text[i.*] != ',') i.* += 1;
    const type_name = text[start..i.*];
    var upper_buf: [64]u8 = undefined;
    if (type_name.len > upper_buf.len) return .unknown;
    const upper = std.ascii.upperString(&upper_buf, type_name);

    if (std.mem.eql(u8, upper, "INT") or
        std.mem.eql(u8, upper, "INTEGER") or
        std.mem.eql(u8, upper, "BIGINT") or
        std.mem.eql(u8, upper, "SMALLINT") or
        std.mem.eql(u8, upper, "MEDIUMINT") or
        std.mem.eql(u8, upper, "SERIAL") or
        std.mem.eql(u8, upper, "BIGSERIAL") or
        std.mem.eql(u8, upper, "SMALLSERIAL") or
        std.mem.eql(u8, upper, "INT64") or
        std.mem.eql(u8, upper, "INT2") or
        std.mem.eql(u8, upper, "INT4") or
        std.mem.eql(u8, upper, "INT8")) return .int;
    if (std.mem.eql(u8, upper, "TINYINT")) {
        skipWhitespaceAndComments(text, i);
        if (i.* < text.len and text[i.*] == '(') {
            i.* += 1;
            skipWhitespaceAndComments(text, i);
            const width_start = i.*;
            while (i.* < text.len and std.ascii.isDigit(text[i.*])) i.* += 1;
            const width = text[width_start..i.*];
            skipWhitespaceAndComments(text, i);
            if (i.* < text.len and text[i.*] == ')') i.* += 1;
            if (std.mem.eql(u8, width, "1")) return .bool;
        }
        return .int;
    }
    if (std.mem.eql(u8, upper, "VARCHAR") or
        std.mem.eql(u8, upper, "TEXT") or
        std.mem.eql(u8, upper, "CHAR") or
        std.mem.eql(u8, upper, "CHARACTER") or
        std.mem.eql(u8, upper, "NVARCHAR") or
        std.mem.eql(u8, upper, "JSON") or
        std.mem.eql(u8, upper, "JSONB") or
        std.mem.eql(u8, upper, "UUID") or
        std.mem.eql(u8, upper, "LONGTEXT") or
        std.mem.eql(u8, upper, "MEDIUMTEXT") or
        std.mem.eql(u8, upper, "TINYTEXT") or
        std.mem.eql(u8, upper, "ENUM") or
        std.mem.eql(u8, upper, "BYTEA"))
    {
        // Postgres `information_schema.data_type` is `character varying`.
        // Only that second word is part of the type: `CHARACTER NOT NULL`
        // must leave `NOT` for the nullability scan.
        if (std.mem.eql(u8, upper, "CHARACTER")) {
            const saved = i.*;
            skipWhitespaceAndComments(text, i);
            const next_start = i.*;
            while (i.* < text.len and std.ascii.isAlphabetic(text[i.*])) i.* += 1;
            const next = text[next_start..i.*];
            var next_upper_buf: [16]u8 = undefined;
            const is_varying = next.len > 0 and next.len <= next_upper_buf.len and
                std.mem.eql(u8, std.ascii.upperString(&next_upper_buf, next), "VARYING");
            if (!is_varying) i.* = saved;
        }
        return .string;
    }
    if (std.mem.eql(u8, upper, "BOOLEAN") or
        std.mem.eql(u8, upper, "BOOL")) return .bool;
    if (std.mem.eql(u8, upper, "FLOAT") or
        std.mem.eql(u8, upper, "DOUBLE") or
        std.mem.eql(u8, upper, "REAL") or
        std.mem.eql(u8, upper, "NUMERIC") or
        std.mem.eql(u8, upper, "DECIMAL") or
        std.mem.eql(u8, upper, "DEC") or
        std.mem.eql(u8, upper, "FLOAT4") or
        std.mem.eql(u8, upper, "FLOAT8")) return .float;
    if (std.mem.eql(u8, upper, "DATETIME") or
        std.mem.eql(u8, upper, "TIMESTAMP") or
        std.mem.eql(u8, upper, "TIMESTAMPTZ") or
        std.mem.eql(u8, upper, "DATE") or
        std.mem.eql(u8, upper, "TIME") or
        std.mem.eql(u8, upper, "TIMETZ")) return .datetime;
    return .unknown;
}

fn parseColumnDef(allocator: std.mem.Allocator, text: []const u8) !ColumnDef {
    var i: usize = 0;
    skipWhitespaceAndComments(text, &i);

    // skip table-level constraints; keep columns such as `key` / `index`
    if (looksLikeTableConstraint(text[i..])) {
        return ColumnDef{ .name = try allocator.dupe(u8, ""), .col_type = .unknown, .nullable = true, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null };
    }

    const name = try parseIdentifier(allocator, text, &i);
    // The row's first owned string: every step below can still fail.
    errdefer allocator.free(name);
    skipWhitespaceAndComments(text, &i);
    const col_type = parseColumnTypeName(text, &i);

    var nullable = true;
    var is_primary_key = false;
    var is_unique = false;
    var has_default = false;

    // scan remainder for NOT NULL / PRIMARY KEY / UNIQUE / DEFAULT
    const rest = text[i..];
    const rest_upper_buf = try allocator.alloc(u8, rest.len);
    defer allocator.free(rest_upper_buf);
    _ = std.ascii.upperString(rest_upper_buf, rest);
    maskSqlNoise(rest_upper_buf);
    // Keep length so COMMENT offsets still land on the original `text`.
    // `NOT\nNULL` is the same constraint as `NOT NULL`.
    for (rest_upper_buf) |*ch| {
        if (ch.* == '\n' or ch.* == '\r' or ch.* == '\t') ch.* = ' ';
    }
    const rest_upper = rest_upper_buf;
    // CHECK (...) is an expression, not a column constraint list. Scanning it
    // made `CHECK (qty IS NOT NULL)` look required and `CHECK (... DEFAULT_LIMIT)`
    // look optional.
    maskKeywordParens(rest_upper_buf, "CHECK");

    if (std.mem.indexOf(u8, rest_upper, "NOT NULL") != null) nullable = false;
    if (std.mem.indexOf(u8, rest_upper, "PRIMARY KEY") != null) is_primary_key = true;
    if (is_primary_key) nullable = false;
    if (std.mem.indexOf(u8, rest_upper, "UNIQUE") != null) is_unique = true;
    if (std.mem.indexOf(u8, rest_upper, "DEFAULT") != null) has_default = true;
    // Computed columns (`GENERATED ALWAYS AS (expr)` or SQLite `AS (expr)`)
    // cannot be inserted. Identity columns (`GENERATED … AS IDENTITY`) stay
    // writable PKs.
    const generated_as = blk: {
        var gi: usize = 0;
        while (std.mem.indexOfPos(u8, rest_upper, gi, "AS")) |as_idx| {
            gi = as_idx + 2;
            const before_ok = as_idx == 0 or !(std.ascii.isAlphanumeric(rest_upper[as_idx - 1]) or rest_upper[as_idx - 1] == '_');
            const after = as_idx + 2;
            const after_ok = after >= rest_upper.len or !(std.ascii.isAlphanumeric(rest_upper[after]) or rest_upper[after] == '_');
            if (!before_ok or !after_ok) continue;
            var p = after;
            while (p < rest_upper.len and (rest_upper[p] == ' ' or rest_upper[p] == '\t' or rest_upper[p] == '\n' or rest_upper[p] == '\r')) p += 1;
            if (p < rest_upper.len and rest_upper[p] == '(') break :blk true;
        }
        break :blk false;
    };
    if (generated_as) {
        const empty = try allocator.dupe(u8, "");
        allocator.free(name);
        return ColumnDef{ .name = empty, .col_type = .unknown, .nullable = true, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null };
    }
    const default_sql = try extractDefaultSql(allocator, rest, rest_upper);
    errdefer if (default_sql) |d| allocator.free(d);
    // Parse COMMENT '...'
    var comment: ?[]const u8 = null;
    const comment_upper = "COMMENT";
    if (std.mem.indexOf(u8, rest_upper, comment_upper)) |cidx| {
        var ci = i + cidx + comment_upper.len;
        skipWhitespaceAndComments(text, &ci);
        if (ci < text.len and text[ci] == '\'') {
            ci += 1;
            const cstart = ci;
            while (ci < text.len and text[ci] != '\'') ci += 1;
            comment = try allocator.dupe(u8, text[cstart..ci]);
        }
    }
    errdefer if (comment) |cm| allocator.free(cm);

    return ColumnDef{ .name = name, .col_type = col_type, .nullable = nullable, .is_primary_key = is_primary_key, .is_unique = is_unique, .has_default = has_default, .default_sql = default_sql, .comment = comment };
}

fn isSqlWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn defaultClauseEnded(rest_upper: []const u8, i: usize) bool {
    const keys = [_][]const u8{ "NOT NULL", "PRIMARY KEY", "UNIQUE", "CHECK", "COMMENT", "REFERENCES", "COLLATE", "GENERATED", "CONSTRAINT" };
    for (keys) |key| {
        if (i + key.len > rest_upper.len) continue;
        if (!std.mem.eql(u8, rest_upper[i .. i + key.len], key)) continue;
        const before_ok = i == 0 or !isSqlWordChar(rest_upper[i - 1]);
        const after = i + key.len;
        const after_ok = after >= rest_upper.len or !isSqlWordChar(rest_upper[after]);
        if (before_ok and after_ok) return true;
    }
    return false;
}

fn extractDefaultSql(allocator: std.mem.Allocator, rest: []const u8, rest_upper: []const u8) !?[]const u8 {
    var search: usize = 0;
    var found: ?usize = null;
    while (std.mem.indexOfPos(u8, rest_upper, search, "DEFAULT")) |idx| {
        const before_ok = idx == 0 or !isSqlWordChar(rest_upper[idx - 1]);
        const after = idx + "DEFAULT".len;
        const after_ok = after >= rest_upper.len or !isSqlWordChar(rest_upper[after]);
        if (before_ok and after_ok) {
            found = idx;
            break;
        }
        search = idx + 1;
    }
    const idx = found orelse return null;
    var i = idx + "DEFAULT".len;
    while (i < rest.len and (rest[i] == ' ' or rest[i] == '\t' or rest[i] == '\n' or rest[i] == '\r')) i += 1;
    if (i >= rest.len) return null;
    const start = i;
    if (rest[i] == '\'' or rest[i] == '"') {
        const quote = rest[i];
        i += 1;
        while (i < rest.len) {
            if (rest[i] == quote) {
                if (i + 1 < rest.len and rest[i + 1] == quote) {
                    i += 2;
                    continue;
                }
                i += 1;
                break;
            }
            i += 1;
        }
    } else if (rest[i] == '(') {
        var depth: usize = 0;
        while (i < rest.len) {
            if (rest[i] == '(') depth += 1;
            if (rest[i] == ')') {
                depth -= 1;
                i += 1;
                if (depth == 0) break;
                continue;
            }
            i += 1;
        }
    } else {
        while (i < rest.len) {
            if (rest[i] == ' ' or rest[i] == '\t' or rest[i] == '\n' or rest[i] == '\r') {
                var look = i;
                while (look < rest.len and (rest[look] == ' ' or rest[look] == '\t' or rest[look] == '\n' or rest[look] == '\r')) look += 1;
                if (look >= rest.len or defaultClauseEnded(rest_upper, look)) break;
            }
            if (defaultClauseEnded(rest_upper, i) and (i == start or !isSqlWordChar(rest[i - 1]))) break;
            i += 1;
        }
    }
    const lit = std.mem.trim(u8, rest[start..i], " \t\r\n");
    if (lit.len == 0) return null;
    return try allocator.dupe(u8, lit);
}

fn parseColumns(allocator: std.mem.Allocator, text: []const u8, i: *usize) ![]ColumnDef {
    var cols: std.ArrayList(ColumnDef) = std.ArrayList(ColumnDef).empty;
    // Rows already appended own their strings, so unwinding frees each row's
    // contents plus the list's backing array (same shape as
    // `introspectDatabasePostgres`).
    errdefer {
        for (cols.items) |c| freeColumnDef(allocator, c);
        cols.deinit(allocator);
    }
    var depth: usize = 0;
    var in_single_quote: bool = false;
    var in_double_quote: bool = false;
    var in_backtick: bool = false;
    var start = i.*;
    while (i.* < text.len) {
        const c = text[i.*];
        if (!in_single_quote and !in_double_quote and !in_backtick) {
            if (skipSqlDollarQuote(text, i)) continue;
            if (c == '-' and i.* + 1 < text.len and text[i.* + 1] == '-') {
                i.* += 2;
                while (i.* < text.len and text[i.*] != '\n') i.* += 1;
                continue;
            }
            if (c == '/' and i.* + 1 < text.len and text[i.* + 1] == '*') {
                i.* += 2;
                while (i.* + 1 < text.len and !(text[i.*] == '*' and text[i.* + 1] == '/')) i.* += 1;
                if (i.* + 1 < text.len) i.* += 2 else i.* = text.len;
                continue;
            }
        }
        if ((in_single_quote or in_double_quote) and c == '\\' and i.* + 1 < text.len) {
            i.* += 2;
            continue;
        }
        if (c == '\'' and !in_double_quote and !in_backtick) in_single_quote = !in_single_quote;
        if (c == '"' and !in_single_quote and !in_backtick) in_double_quote = !in_double_quote;
        if (c == '`' and !in_single_quote and !in_double_quote) in_backtick = !in_backtick;
        if (!in_single_quote and !in_double_quote and !in_backtick) {
            if (c == '(') depth += 1;
            if (c == ')') {
                if (depth == 0) {
                    if (i.* > start) {
                        const col = try parseColumnDef(allocator, text[start..i.*]);
                        if (col.name.len == 0) {
                            freeColumnDef(allocator, col);
                        } else {
                            errdefer freeColumnDef(allocator, col);
                            if (!isSafeSqlIdent(col.name)) return error.InvalidSqlIdentifier;
                            try cols.append(allocator, col);
                        }
                    }
                    i.* += 1;
                    skipWhitespaceAndComments(text, i);
                    if (i.* < text.len and text[i.*] == ';') i.* += 1;
                    return cols.toOwnedSlice(allocator);
                } else {
                    depth -= 1;
                }
            }
            if (c == ',' and depth == 0) {
                const col = try parseColumnDef(allocator, text[start..i.*]);
                if (col.name.len == 0) {
                    freeColumnDef(allocator, col);
                } else {
                    errdefer freeColumnDef(allocator, col);
                    if (!isSafeSqlIdent(col.name)) return error.InvalidSqlIdentifier;
                    try cols.append(allocator, col);
                }
                i.* += 1;
                start = i.*;
                continue;
            }
        }
        i.* += 1;
    }
    // EOF without the closing `)` used to keep the columns seen so far and
    // drop the rest of the file, including later CREATE TABLE statements.
    return error.UnclosedCreateTable;
}

/// Mark columns as primary key from table-level PRIMARY KEY(col) constraints.
fn markPrimaryKeyColumns(allocator: std.mem.Allocator, sql: []const u8, body_start: usize, body_end: usize, columns: []ColumnDef) void {
    const body = sql[body_start..@min(body_end, sql.len)];
    var body_upper = std.ArrayList(u8).empty;
    body_upper.appendSlice(allocator, body) catch return;
    defer body_upper.deinit(allocator);
    _ = std.ascii.upperString(body_upper.items, body);
    maskSqlNoise(body_upper.items);

    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, body_upper.items, pos, "PRIMARY KEY")) |pk_idx| {
        pos = pk_idx + "PRIMARY KEY".len;
        // Skip whitespace, optional `USING <method>`, then expect '('.
        var j = pk_idx + "PRIMARY KEY".len;
        skipWhitespaceAndComments(body, &j);
        if (j + 5 <= body_upper.items.len and std.mem.eql(u8, body_upper.items[j .. j + 5], "USING")) {
            const using_end = j + 5;
            if (using_end == body_upper.items.len or !(std.ascii.isAlphanumeric(body_upper.items[using_end]) or body_upper.items[using_end] == '_')) {
                j = using_end;
                skipWhitespaceAndComments(body, &j);
                if (j < body.len and (body[j] == '"' or body[j] == '\'' or body[j] == '`')) {
                    const quote = body[j];
                    j += 1;
                    while (j < body.len and body[j] != quote) j += 1;
                    if (j < body.len) j += 1;
                } else {
                    while (j < body.len and (std.ascii.isAlphanumeric(body[j]) or body[j] == '_')) j += 1;
                }
                skipWhitespaceAndComments(body, &j);
            }
        }
        if (j >= body.len or body[j] != '(') continue;
        j += 1;
        while (j < body.len) {
            while (j < body.len and (body[j] == ' ' or body[j] == '\t' or body[j] == '\n' or body[j] == '\r')) j += 1;
            if (j >= body.len or body[j] == ')') break;
            const col_start = j;
            while (j < body.len and body[j] != ')' and body[j] != ',' and body[j] != ' ' and body[j] != '\t' and body[j] != '\n' and body[j] != '\r') j += 1;
            const col_name = std.mem.trim(u8, body[col_start..j], " \t\n\r`\"[]");
            for (columns) |*col| {
                if (std.mem.eql(u8, col.name, col_name)) {
                    col.is_primary_key = true;
                    col.nullable = false;
                }
            }
            // Optional index-column clauses: ASC/DESC, NULLS FIRST/LAST, COLLATE name.
            while (j < body.len) {
                while (j < body.len and (body[j] == ' ' or body[j] == '\t' or body[j] == '\n' or body[j] == '\r')) j += 1;
                if (j >= body.len or body[j] == ',' or body[j] == ')') break;
                const tok_start = j;
                while (j < body.len and body[j] != ')' and body[j] != ',' and body[j] != ' ' and body[j] != '\t' and body[j] != '\n' and body[j] != '\r') j += 1;
                const tok = body[tok_start..j];
                if (std.ascii.eqlIgnoreCase(tok, "ASC") or std.ascii.eqlIgnoreCase(tok, "DESC") or
                    std.ascii.eqlIgnoreCase(tok, "NULLS") or std.ascii.eqlIgnoreCase(tok, "FIRST") or
                    std.ascii.eqlIgnoreCase(tok, "LAST"))
                    continue;
                if (std.ascii.eqlIgnoreCase(tok, "COLLATE")) {
                    while (j < body.len and (body[j] == ' ' or body[j] == '\t' or body[j] == '\n' or body[j] == '\r')) j += 1;
                    while (j < body.len and body[j] != ')' and body[j] != ',' and body[j] != ' ' and body[j] != '\t' and body[j] != '\n' and body[j] != '\r') j += 1;
                    continue;
                }
                break;
            }
            while (j < body.len and (body[j] == ' ' or body[j] == '\t' or body[j] == '\n' or body[j] == '\r')) j += 1;
            if (j < body.len and body[j] == ',') {
                j += 1;
                continue;
            }
            break;
        }
    }
}

fn isSqlIdentByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Table-level `UNIQUE (col)` / `UNIQUE KEY name (col)` marks that column.
/// Composite unique keys stay unmarked: `is_unique` is a per-column flag.
fn markSingleColumnUnique(allocator: std.mem.Allocator, sql: []const u8, body_start: usize, body_end: usize, columns: []ColumnDef) void {
    const body = sql[body_start..@min(body_end, sql.len)];
    var body_upper = std.ArrayList(u8).empty;
    body_upper.appendSlice(allocator, body) catch return;
    defer body_upper.deinit(allocator);
    _ = std.ascii.upperString(body_upper.items, body);
    maskSqlNoise(body_upper.items);

    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, body_upper.items, pos, "UNIQUE")) |uq_idx| {
        pos = uq_idx + "UNIQUE".len;
        if (uq_idx > 0 and isSqlIdentByte(body_upper.items[uq_idx - 1])) continue;
        if (pos < body_upper.items.len and isSqlIdentByte(body_upper.items[pos])) continue;

        var j = pos;
        while (j < body.len and (body[j] == ' ' or body[j] == '\t' or body[j] == '\n' or body[j] == '\r')) j += 1;
        if (j + 3 <= body_upper.items.len and std.mem.eql(u8, body_upper.items[j .. j + 3], "KEY") and
            (j + 3 == body_upper.items.len or !isSqlIdentByte(body_upper.items[j + 3])))
        {
            j += 3;
        } else if (j + 5 <= body_upper.items.len and std.mem.eql(u8, body_upper.items[j .. j + 5], "INDEX") and
            (j + 5 == body_upper.items.len or !isSqlIdentByte(body_upper.items[j + 5])))
        {
            j += 5;
        }
        while (j < body.len and (body[j] == ' ' or body[j] == '\t' or body[j] == '\n' or body[j] == '\r')) j += 1;
        if (j < body.len and body[j] != '(') {
            while (j < body.len and isSqlIdentByte(body[j])) j += 1;
            while (j < body.len and (body[j] == ' ' or body[j] == '\t' or body[j] == '\n' or body[j] == '\r')) j += 1;
            if (j + 5 <= body_upper.items.len and std.mem.eql(u8, body_upper.items[j .. j + 5], "USING") and
                (j + 5 == body_upper.items.len or !isSqlIdentByte(body_upper.items[j + 5])))
            {
                j += 5;
                while (j < body.len and (body[j] == ' ' or body[j] == '\t' or body[j] == '\n' or body[j] == '\r')) j += 1;
                while (j < body.len and isSqlIdentByte(body[j])) j += 1;
                while (j < body.len and (body[j] == ' ' or body[j] == '\t' or body[j] == '\n' or body[j] == '\r')) j += 1;
            }
        }
        if (j >= body.len or body[j] != '(') continue;
        j += 1;
        while (j < body.len and (body[j] == ' ' or body[j] == '\t' or body[j] == '\n' or body[j] == '\r')) j += 1;
        if (j >= body.len or body[j] == ')') continue;
        const col_start = j;
        while (j < body.len and body[j] != ')' and body[j] != ',' and body[j] != ' ' and body[j] != '\t' and body[j] != '\n' and body[j] != '\r') j += 1;
        const col_name = std.mem.trim(u8, body[col_start..j], " \t\n\r`\"[]");
        while (j < body.len and (body[j] == ' ' or body[j] == '\t' or body[j] == '\n' or body[j] == '\r')) j += 1;
        // ASC/DESC after the column still counts as a single-column unique key.
        while (j < body.len and body[j] != ')' and body[j] != ',') {
            while (j < body.len and (body[j] == ' ' or body[j] == '\t' or body[j] == '\n' or body[j] == '\r')) j += 1;
            if (j >= body.len or body[j] == ')' or body[j] == ',') break;
            while (j < body.len and body[j] != ')' and body[j] != ',' and body[j] != ' ' and body[j] != '\t' and body[j] != '\n' and body[j] != '\r') j += 1;
        }
        if (j < body.len and body[j] == ',') continue;
        if (j >= body.len or body[j] != ')') continue;
        for (columns) |*col| {
            if (std.mem.eql(u8, col.name, col_name)) col.is_unique = true;
        }
    }
}

/// Generated CRUD is keyed by one column. Missing or composite keys would
/// emit `sql_primary_key = "id"` / the first composite member and then fail
/// to compile or silently address the wrong row.
fn requireSinglePrimaryKey(tables: []const TableDef) !void {
    for (tables) |table| {
        var n: usize = 0;
        for (table.columns) |col| {
            if (col.is_primary_key) n += 1;
        }
        if (n != 1) return error.UnsupportedPrimaryKey;
    }
}

/// Generated tenant methods take `tenant_id: i64`. A TEXT/DATETIME tenant
/// column would emit `scoped.tenant_id = tenant_id` and fail to compile.
fn requireIntegerTenantColumn(tables: []const TableDef, tenant_column: []const u8) !void {
    if (tenant_column.len == 0) return;
    for (tables) |table| {
        for (table.columns) |col| {
            if (!std.mem.eql(u8, col.name, tenant_column)) continue;
            if (col.col_type != .int) return error.UnsupportedTenantColumn;
        }
    }
}

/// Default tenant column is `tenant_id`. A table that only has `app_id` (or
/// the reverse) would otherwise generate unscoped CRUD and leak every tenant.
fn looksLikeTenantColumn(name: []const u8) bool {
    return std.mem.eql(u8, name, "tenant_id") or
        std.mem.eql(u8, name, "app_id") or
        std.mem.eql(u8, name, "org_id") or
        std.mem.eql(u8, name, "workspace_id") or
        std.mem.eql(u8, name, "company_id") or
        std.mem.eql(u8, name, "shop_id");
}

fn requireConfiguredTenantColumn(tables: []const TableDef, tenant_column: []const u8) !void {
    if (tenant_column.len == 0) return;
    for (tables) |table| {
        if (tableHasColumn(table, tenant_column)) continue;
        for (table.columns) |col| {
            if (looksLikeTenantColumn(col.name) and !std.mem.eql(u8, col.name, tenant_column)) {
                return error.AmbiguousTenantColumn;
            }
        }
    }
}

/// Next `|` field. Quoted defaults may contain `|`, so a naive split shifts
/// the pk column and makes a normal column look like a second primary key.
fn nextSqlitePragmaField(line: []const u8, start: *usize) ?[]const u8 {
    if (start.* >= line.len) return null;
    const begin = start.*;
    var i = begin;
    if (line[i] == '\'' or line[i] == '"') {
        const quote = line[i];
        i += 1;
        while (i < line.len) {
            if (line[i] == quote) {
                if (i + 1 < line.len and line[i + 1] == quote) {
                    i += 2;
                    continue;
                }
                i += 1;
                break;
            }
            i += 1;
        }
    } else {
        while (i < line.len and line[i] != '|') i += 1;
    }
    const field = line[begin..i];
    if (i < line.len and line[i] == '|') i += 1;
    start.* = i;
    return field;
}

fn sqliteQuoteIdent(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    return allocator.print("\"{s}\"", .{name});
}

fn isReservedSqlIdent(name: []const u8) bool {
    const reserved = [_][]const u8{
        "order",  "group",   "user",    "table",   "index",      "select",     "from",   "where",
        "check",  "default", "primary", "foreign", "references", "constraint", "unique", "limit",
        "offset", "join",    "left",    "right",   "inner",      "outer",      "into",   "values",
        "set",    "by",      "having",  "union",   "all",        "distinct",   "null",   "on",
        "as",     "and",     "or",      "not",     "in",         "is",
    };
    for (reserved) |word| {
        if (std.ascii.eqlIgnoreCase(name, word)) return true;
    }
    return false;
}

fn appendSqlIdentCli(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, name: []const u8) !void {
    if (!isReservedSqlIdent(name)) {
        try buf.appendSlice(allocator, name);
        return;
    }
    try buf.append(allocator, '"');
    try buf.appendSlice(allocator, name);
    try buf.append(allocator, '"');
}

fn moduleBindName(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const var_name = try replaceChar(allocator, name, '/', '_');
    defer allocator.free(var_name);
    return @constCast(try testVarName(allocator, var_name));
}

pub fn parseSqlSchema(allocator: std.mem.Allocator, sql: []const u8) ![]TableDef {
    var tables: std.ArrayList(TableDef) = std.ArrayList(TableDef).empty;
    // Rows already appended own their strings, so unwinding frees each row's
    // contents plus the list's backing array (same shape as
    // `introspectDatabasePostgres`).
    errdefer {
        for (tables.items) |t| freeTableDefContents(allocator, t);
        tables.deinit(allocator);
    }
    const PendingUnique = struct { table: []const u8, column: []const u8 };
    var pending_unique: std.ArrayList(PendingUnique) = .empty;
    defer {
        for (pending_unique.items) |item| {
            allocator.free(item.table);
            allocator.free(item.column);
        }
        pending_unique.deinit(allocator);
    }
    var i: usize = 0;
    while (i < sql.len) {
        skipWhitespaceAndComments(sql, &i);
        if (i >= sql.len) break;
        if (skipSqlQuoted(sql, &i) or skipSqlDollarQuote(sql, &i)) continue;
        if (parseKeyword(sql, &i, "ALTER")) return error.AlterTableUnsupported;
        if (parseKeyword(sql, &i, "CREATE")) {
            while (true) {
                const saved = i;
                if (parseKeyword(sql, &i, "GLOBAL") or
                    parseKeyword(sql, &i, "LOCAL") or
                    parseKeyword(sql, &i, "TEMP") or
                    parseKeyword(sql, &i, "TEMPORARY") or
                    parseKeyword(sql, &i, "UNLOGGED"))
                {
                    continue;
                }
                if (parseKeyword(sql, &i, "OR")) {
                    if (parseKeyword(sql, &i, "REPLACE")) continue;
                    i = saved;
                }
                break;
            }
            if (parseKeyword(sql, &i, "UNIQUE")) {
                _ = parseKeyword(sql, &i, "INDEX") or parseKeyword(sql, &i, "KEY");
                _ = parseKeyword(sql, &i, "CONCURRENTLY");
                if (parseKeyword(sql, &i, "IF")) {
                    _ = parseKeyword(sql, &i, "NOT");
                    _ = parseKeyword(sql, &i, "EXISTS");
                }
                const idx_name = parseIdentifier(allocator, sql, &i) catch {
                    continue;
                };
                allocator.free(idx_name);
                if (!parseKeyword(sql, &i, "ON")) continue;
                const idx_table = parseQualifiedTableName(allocator, sql, &i) catch continue;
                defer allocator.free(idx_table);
                skipWhitespaceAndComments(sql, &i);
                if (i >= sql.len or sql[i] != '(') continue;
                i += 1;
                skipWhitespaceAndComments(sql, &i);
                const col_name = parseIdentifier(allocator, sql, &i) catch continue;
                defer allocator.free(col_name);
                skipWhitespaceAndComments(sql, &i);
                _ = parseKeyword(sql, &i, "ASC") or parseKeyword(sql, &i, "DESC");
                skipWhitespaceAndComments(sql, &i);
                const single = i < sql.len and sql[i] == ')';
                while (i < sql.len and sql[i] != ')') i += 1;
                if (i < sql.len and sql[i] == ')') i += 1;
                if (!single) continue;
                try pending_unique.append(allocator, .{
                    .table = try allocator.dupe(u8, idx_table),
                    .column = try allocator.dupe(u8, col_name),
                });
                continue;
            }
            if (parseKeyword(sql, &i, "TABLE")) {
                // `CREATE TABLE IF NOT EXISTS name (` is a table definition.
                // The old parser treated `IF` as the table name, saw no `(`,
                // and dropped the table.
                if (parseKeyword(sql, &i, "IF")) {
                    if (!parseKeyword(sql, &i, "NOT") or !parseKeyword(sql, &i, "EXISTS")) {
                        return error.IncompleteCreateTable;
                    }
                }
                const table_name = try parseQualifiedTableName(allocator, sql, &i);
                errdefer allocator.free(table_name);
                skipWhitespaceAndComments(sql, &i);
                if (parseKeyword(sql, &i, "LIKE")) return error.CreateTableLikeUnsupported;
                if (parseKeyword(sql, &i, "PARTITION")) return error.PartitionOfUnsupported;
                if (i < sql.len and sql[i] == '(') {
                    if (!isSafeSqlIdent(table_name)) return error.InvalidSqlIdentifier;
                    i += 1;
                    const body_start = i;
                    skipWhitespaceAndComments(sql, &i);
                    if (parseKeyword(sql, &i, "LIKE")) return error.CreateTableLikeUnsupported;
                    i = body_start;
                    const columns = try parseColumns(allocator, sql, &i);
                    errdefer freeColumnDefs(allocator, columns);
                    const body_end = i;
                    const fks = try extractForeignKeys(allocator, sql, body_start, body_end);
                    errdefer freeForeignKeyDefs(allocator, fks);
                    // Mark table-level PRIMARY KEY columns
                    markPrimaryKeyColumns(allocator, sql, body_start, body_end, columns);
                    markSingleColumnUnique(allocator, sql, body_start, body_end, columns);
                    try tables.append(allocator, .{ .name = table_name, .columns = columns, .foreign_keys = fks });
                } else if (parseKeyword(sql, &i, "AS")) {
                    // `CREATE TABLE dst AS SELECT …` has no column list. Dropping
                    // it silently left mixed schemas half-generated.
                    // `table_name` is released by the errdefer above.
                    return error.CreateTableAsSelectUnsupported;
                } else {
                    // `CREATE TABLE name` without a column list is not a definition.
                    // `table_name` is released by the errdefer above.
                    return error.CreateTableMissingColumns;
                }
            }
        } else {
            i += 1;
        }
    }
    for (pending_unique.items) |item| {
        for (tables.items) |*table| {
            if (!std.mem.eql(u8, table.name, item.table)) continue;
            for (table.columns) |*col| {
                if (std.mem.eql(u8, col.name, item.column) and !col.is_primary_key) col.is_unique = true;
            }
        }
    }
    for (tables.items, 0..) |table, idx| {
        for (tables.items[0..idx]) |prev| {
            if (std.mem.eql(u8, prev.name, table.name)) return error.DuplicateTableName;
        }
    }
    return tables.toOwnedSlice(allocator);
}

/// Free the strings owned by one parsed column row.
fn freeColumnDef(allocator: std.mem.Allocator, c: ColumnDef) void {
    allocator.free(c.name);
    if (c.default_sql) |d| allocator.free(d);
    if (c.comment) |cm| allocator.free(cm);
}

/// Free a slice of column rows and the strings inside it.
fn freeColumnDefs(allocator: std.mem.Allocator, columns: []ColumnDef) void {
    for (columns) |c| freeColumnDef(allocator, c);
    allocator.free(columns);
}

/// Free a slice of foreign-key rows and the strings inside it.
fn freeForeignKeyDefs(allocator: std.mem.Allocator, fks: []ForeignKey) void {
    for (fks) |fk| {
        allocator.free(fk.column_name);
        allocator.free(fk.ref_table);
        allocator.free(fk.ref_column);
    }
    allocator.free(fks);
}

/// Free the strings a single table row owns (not the row itself).
fn freeTableDefContents(allocator: std.mem.Allocator, t: TableDef) void {
    allocator.free(t.name);
    freeColumnDefs(allocator, t.columns);
    freeForeignKeyDefs(allocator, t.foreign_keys);
}

/// Free all memory owned by a slice of TableDefs (including internal strings).
pub fn freeTableDefs(allocator: std.mem.Allocator, tables: []const TableDef) void {
    for (tables) |t| freeTableDefContents(allocator, t);
    allocator.free(tables);
}

/// Find the longest common prefix (up to and including '_') shared by all table names.
/// Returns 0 if no common prefix exists (tables are heterogeneous).
fn commonTablePrefix(tables: []const TableDef) usize {
    if (tables.len < 2) return 0;
    const first = tables[0].name;
    var prefix_len: usize = 0;
    for (first, 0..) |c, i| {
        for (tables[1..]) |t| {
            if (i >= t.name.len or t.name[i] != c) {
                // Backtrack to last '_' boundary for a clean prefix
                while (prefix_len > 0 and first[prefix_len - 1] != '_') prefix_len -= 1;
                return prefix_len;
            }
        }
        prefix_len = i + 1;
    }
    // All tables start with the same full prefix — backtrack to last '_'
    while (prefix_len > 0 and first[prefix_len - 1] != '_') prefix_len -= 1;
    return prefix_len;
}

/// Infer the module name for a table, optionally stripping a common prefix.
fn inferModuleName(allocator: std.mem.Allocator, table_name: []const u8, strip_prefix_len: usize) ![]const u8 {
    _ = strip_prefix_len; // Keep full name; subsystem grouping handled by detectSubsystems
    return try allocator.dupe(u8, table_name);
}

/// The host `parseDsn` falls back to when the DSN carries none. Named so the two
/// meanings of "localhost" stay distinguishable: this literal is **borrowed**,
/// while a host the DSN spells out is **owned** — and a free-guard that compares
/// the *text* cannot tell them apart, which is exactly what leaked the CI DSN
/// `postgres://postgres@localhost:5432/postgres` (two 9-byte buffers, one per
/// `parseDsn` call, reported by the pg job as `leaked 2 allocations`).
const default_host = "localhost";

/// Parsed database connection info from --from-db DSN.
const DbConnection = struct {
    driver: []const u8, // "sqlite", "postgresql", "mysql"
    host: []const u8,
    port: u16,
    user: []const u8,
    pass: []const u8,
    database: []const u8,
    sqlite_path: []const u8,

    /// Release everything `parseDsn` allocated. One implementation, because three
    /// callers hand-rolling this list is how the CI leak stayed invisible: each
    /// copy skipped a host whose text reads `localhost`, but `parseDsn` dups the
    /// host whenever the DSN spells it out. The rule here is the ownership rule,
    /// not the text: `driver` is a literal, `host` is the `default_host` literal
    /// only when the DSN had no host, and every other non-empty field is ours.
    ///
    /// `sqlite_path` and `database` alias for sqlite DSNs (`database =
    /// sqlite_path` below), so that buffer is released through `sqlite_path`
    /// alone; for postgres/mysql `sqlite_path` is empty and `database` is freed.
    fn deinit(self: *const DbConnection, allocator: std.mem.Allocator) void {
        if (self.host.ptr != default_host.ptr) allocator.free(self.host);
        if (self.user.len > 0) allocator.free(self.user);
        if (self.pass.len > 0) allocator.free(self.pass);
        if (self.sqlite_path.len > 0) {
            allocator.free(self.sqlite_path);
        } else if (self.database.len > 0) {
            allocator.free(self.database);
        }
    }
};

fn dsnWithoutQuery(text: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, text, '?')) |q| return text[0..q];
    return text;
}

fn parseDsnPort(text: []const u8) !u16 {
    if (text.len == 0) return error.InvalidDsn;
    return std.fmt.parseInt(u16, text, 10) catch return error.InvalidDsn;
}

fn dupeDsnDecoded(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out = try allocator.alloc(u8, raw.len);
    errdefer allocator.free(out);
    var o: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '%' and i + 2 < raw.len) {
            const hi = std.fmt.charToDigit(raw[i + 1], 16) catch {
                out[o] = raw[i];
                o += 1;
                i += 1;
                continue;
            };
            const lo = std.fmt.charToDigit(raw[i + 2], 16) catch {
                out[o] = raw[i];
                o += 1;
                i += 1;
                continue;
            };
            out[o] = @intCast(hi * 16 + lo);
            o += 1;
            i += 3;
            continue;
        }
        out[o] = raw[i];
        o += 1;
        i += 1;
    }
    if (o == out.len) return out;
    const shrunk = try allocator.realloc(out, o);
    return shrunk;
}

fn dsnAuthSplit(rest: []const u8) struct { userpass: ?[]const u8, hostdb: []const u8 } {
    // Last `@` separates userinfo from host, so a raw `@` in the password stays
    // in the password (`user:p@ss@host`) instead of becoming part of the host.
    if (std.mem.lastIndexOfScalar(u8, rest, '@')) |at_pos| {
        return .{ .userpass = rest[0..at_pos], .hostdb = rest[at_pos + 1 ..] };
    }
    return .{ .userpass = null, .hostdb = rest };
}

fn applyBracketedDsnHost(
    allocator: std.mem.Allocator,
    conn: *DbConnection,
    hostdb: []const u8,
    default_port: u16,
) !void {
    if (hostdb.len < 3 or hostdb[0] != '[') return error.InvalidDsn;
    const close = std.mem.indexOfScalar(u8, hostdb, ']') orelse return error.InvalidDsn;
    if (close <= 1) return error.InvalidDsn;
    conn.host = try allocator.dupe(u8, hostdb[1..close]);
    conn.port = default_port;
    var rest = hostdb[close + 1 ..];
    if (std.mem.indexOfScalar(u8, rest, '?')) |q| rest = rest[0..q];
    if (rest.len > 0 and rest[0] == ':') {
        const portdb = rest[1..];
        if (std.mem.indexOfScalar(u8, portdb, '/')) |slash| {
            conn.port = try parseDsnPort(portdb[0..slash]);
            if (slash + 1 < portdb.len) conn.database = try allocator.dupe(u8, portdb[slash + 1 ..]);
        } else if (portdb.len > 0) {
            conn.port = try parseDsnPort(portdb);
        }
        return;
    }
    if (rest.len > 0 and rest[0] == '/') {
        if (rest.len > 1) conn.database = try allocator.dupe(u8, rest[1..]);
    }
}

/// Parse a DSN string: sqlite:///path, postgresql://user:pass@host:port/db, mysql://user:pass@host:port/db
fn parseDsn(allocator: std.mem.Allocator, dsn: []const u8) !DbConnection {
    var conn: DbConnection = .{
        .driver = "sqlite",
        .host = default_host,
        .port = 5432,
        .user = "",
        .pass = "",
        .database = "",
        .sqlite_path = "",
    };
    errdefer conn.deinit(allocator);

    if (std.mem.startsWith(u8, dsn, "postgresql://") or std.mem.startsWith(u8, dsn, "postgres://")) {
        conn.driver = "postgresql";
        conn.port = 5432;
        const rest = dsn[std.mem.indexOf(u8, dsn, "://").? + 3 ..];
        // user:pass@host:port/dbname
        const pg_auth = dsnAuthSplit(rest);
        if (pg_auth.userpass) |userpass| {
            if (std.mem.indexOf(u8, userpass, ":")) |colon| {
                conn.user = try dupeDsnDecoded(allocator, userpass[0..colon]);
                conn.pass = try dupeDsnDecoded(allocator, userpass[colon + 1 ..]);
            } else {
                conn.user = try dupeDsnDecoded(allocator, userpass);
                conn.pass = "";
            }
            const hostdb = pg_auth.hostdb;
            if (hostdb.len > 0 and hostdb[0] == '[') {
                try applyBracketedDsnHost(allocator, &conn, hostdb, 5432);
            } else if (std.mem.indexOf(u8, hostdb, ":")) |port_colon| {
                conn.host = try allocator.dupe(u8, hostdb[0..port_colon]);
                const portdb = dsnWithoutQuery(hostdb[port_colon + 1 ..]);
                if (std.mem.indexOf(u8, portdb, "/")) |slash| {
                    conn.port = try parseDsnPort(portdb[0..slash]);
                    conn.database = try allocator.dupe(u8, portdb[slash + 1 ..]);
                } else {
                    conn.port = try parseDsnPort(portdb);
                }
            } else if (std.mem.indexOf(u8, hostdb, "/")) |slash| {
                conn.host = try allocator.dupe(u8, hostdb[0..slash]);
                conn.database = try allocator.dupe(u8, dsnWithoutQuery(hostdb[slash + 1 ..]));
            } else if (hostdb.len > 0) {
                conn.host = try allocator.dupe(u8, dsnWithoutQuery(hostdb));
            }
        } else if (rest.len > 0 and rest[0] == '[') {
            try applyBracketedDsnHost(allocator, &conn, rest, 5432);
        } else if (std.mem.indexOf(u8, rest, "/")) |slash| {
            const left = rest[0..slash];
            // `postgres://host:port/db` has no user. A colon here is the port,
            // not `user:pass`. `postgres://app/orders` (no colon) stays the
            // documented user-only form.
            if (std.mem.indexOf(u8, left, ":")) |port_colon| {
                conn.host = try allocator.dupe(u8, left[0..port_colon]);
                conn.port = try parseDsnPort(left[port_colon + 1 ..]);
                conn.database = try allocator.dupe(u8, dsnWithoutQuery(rest[slash + 1 ..]));
            } else {
                conn.user = try allocator.dupe(u8, left);
                conn.database = try allocator.dupe(u8, dsnWithoutQuery(rest[slash + 1 ..]));
            }
        } else if (std.mem.indexOf(u8, rest, ":")) |port_colon| {
            conn.host = try allocator.dupe(u8, rest[0..port_colon]);
            conn.port = try parseDsnPort(dsnWithoutQuery(rest[port_colon + 1 ..]));
        } else if (rest.len > 0) {
            conn.host = try allocator.dupe(u8, dsnWithoutQuery(rest));
        }
    } else if (std.mem.startsWith(u8, dsn, "mysql://")) {
        conn.driver = "mysql";
        conn.port = 3306;
        const rest = dsn["mysql://".len..];
        const my_auth = dsnAuthSplit(rest);
        if (my_auth.userpass) |userpass| {
            if (std.mem.indexOf(u8, userpass, ":")) |colon| {
                conn.user = try dupeDsnDecoded(allocator, userpass[0..colon]);
                conn.pass = try dupeDsnDecoded(allocator, userpass[colon + 1 ..]);
            } else {
                conn.user = try dupeDsnDecoded(allocator, userpass);
                conn.pass = "";
            }
            const hostdb = my_auth.hostdb;
            if (hostdb.len > 0 and hostdb[0] == '[') {
                try applyBracketedDsnHost(allocator, &conn, hostdb, 3306);
            } else if (std.mem.indexOf(u8, hostdb, ":")) |port_colon| {
                conn.host = try allocator.dupe(u8, hostdb[0..port_colon]);
                const portdb = dsnWithoutQuery(hostdb[port_colon + 1 ..]);
                if (std.mem.indexOf(u8, portdb, "/")) |slash| {
                    conn.port = try parseDsnPort(portdb[0..slash]);
                    conn.database = try allocator.dupe(u8, portdb[slash + 1 ..]);
                } else {
                    conn.port = try parseDsnPort(portdb);
                }
            } else if (std.mem.indexOf(u8, hostdb, "/")) |slash| {
                conn.host = try allocator.dupe(u8, hostdb[0..slash]);
                conn.database = try allocator.dupe(u8, dsnWithoutQuery(hostdb[slash + 1 ..]));
            } else if (hostdb.len > 0) {
                conn.host = try allocator.dupe(u8, dsnWithoutQuery(hostdb));
            }
        } else if (rest.len > 0 and rest[0] == '[') {
            try applyBracketedDsnHost(allocator, &conn, rest, 3306);
        } else if (std.mem.indexOf(u8, rest, "/")) |slash| {
            const left = rest[0..slash];
            if (std.mem.indexOf(u8, left, ":")) |port_colon| {
                conn.host = try allocator.dupe(u8, left[0..port_colon]);
                conn.port = try parseDsnPort(left[port_colon + 1 ..]);
                conn.database = try allocator.dupe(u8, dsnWithoutQuery(rest[slash + 1 ..]));
            } else {
                conn.user = try allocator.dupe(u8, left);
                conn.database = try allocator.dupe(u8, dsnWithoutQuery(rest[slash + 1 ..]));
            }
        } else if (std.mem.indexOf(u8, rest, ":")) |port_colon| {
            conn.host = try allocator.dupe(u8, rest[0..port_colon]);
            conn.port = try parseDsnPort(dsnWithoutQuery(rest[port_colon + 1 ..]));
        } else if (rest.len > 0) {
            conn.host = try allocator.dupe(u8, dsnWithoutQuery(rest));
        }
    } else if (std.mem.startsWith(u8, dsn, "sqlite://")) {
        conn.driver = "sqlite";
        // `sqlite:///abs/path` must keep the leading slash. Stripping
        // `sqlite:///` left `tmp/foo.db`, which opened a relative file and
        // introspected zero tables.
        const rest = dsn["sqlite://".len..];
        // SQLAlchemy-style `sqlite:///rel.db` is a relative file: the remainder
        // is `/rel.db` with no further slash. `sqlite:///tmp/x.db` keeps the
        // leading slash. `sqlite:////abs` (four slashes) is also absolute.
        const path = if (rest.len >= 2 and rest[0] == '/' and rest[1] == '/')
            rest[1..]
        else if (rest.len >= 2 and rest[0] == '/' and std.mem.indexOfScalar(u8, rest[1..], '/') == null)
            rest[1..]
        else
            rest;
        conn.sqlite_path = try allocator.dupe(u8, dsnWithoutQuery(path));
        conn.database = conn.sqlite_path;
    } else if (std.mem.endsWith(u8, dsnWithoutQuery(dsn), ".db") or std.mem.endsWith(u8, dsnWithoutQuery(dsn), ".sqlite") or std.mem.endsWith(u8, dsnWithoutQuery(dsn), ".sqlite3")) {
        conn.driver = "sqlite";
        conn.sqlite_path = try allocator.dupe(u8, dsnWithoutQuery(dsn));
        conn.database = conn.sqlite_path;
    } else {
        return error.InvalidDsn;
    }

    return conn;
}

/// Write SQL content to a temp file and return the path.
fn writeTempSql(io: std.Io, allocator: std.mem.Allocator, sql: []const u8) ![]const u8 {
    const tmp_path = try allocator.dupe(u8, "/tmp/zmodu_import.sql");
    errdefer allocator.free(tmp_path);
    const file = try std.Io.Dir.cwd().createFile(io, tmp_path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, sql);
    return tmp_path;
}

/// Import SQL file content into database via CLI tools.
fn importSqlToDatabase(io: std.Io, allocator: std.mem.Allocator, dsn: []const u8, sql: []const u8) !void {
    return importSqlToDatabaseWith(io, allocator, dsn, sql, "mysql", "psql");
}

/// `mysql_program` / `psql_program` are the client executables. They are
/// parameters so a test can aim a branch at a stub on disk: `argv[0]` is
/// resolved against the PATH the io instance captured (once), which a test
/// cannot override — so on POSIX the only injection point is an explicit path
/// here.
fn importSqlToDatabaseWith(io: std.Io, allocator: std.mem.Allocator, dsn: []const u8, sql: []const u8, mysql_program: []const u8, psql_program: []const u8) !void {
    const db = try parseDsn(allocator, dsn);
    defer db.deinit(allocator);

    if (std.mem.eql(u8, db.driver, "sqlite")) {
        // Feed SQL over stdin directly to sqlite3 without invoking `sh -c`,
        // preventing shell command injection via `db.sqlite_path`.
        try runCliWithStdin(allocator, io, &.{ "sqlite3", db.sqlite_path }, sql);
        std.log.info("SQL imported to SQLite: {s}", .{db.sqlite_path});
    } else if (std.mem.eql(u8, db.driver, "postgresql")) {
        const tmp_file = try writeTempSql(io, allocator, sql);
        defer {
            // Best-effort temp cleanup: the import has already run, and failing to
            // unlink a temp file is not a reason to fail the command.
            std.Io.Dir.cwd().deleteFile(io, tmp_file) catch |err| {
                std.log.debug("zmodu import-sql: removing temp file {s} failed ({s})", .{ tmp_file, @errorName(err) });
            };
            allocator.free(tmp_file);
        }
        const port_str = try allocator.print("{d}", .{db.port});
        defer allocator.free(port_str);
        const result = try runPsql(allocator, io, &.{ psql_program, "-h", db.host, "-p", port_str, "-U", db.user, "-d", db.database, "-f", tmp_file }, db.pass);
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        if (result.term != .exited or result.term.exited != 0) {
            std.log.err("psql import failed: {s}", .{result.stderr});
            return error.DatabaseError;
        }
        std.log.info("SQL imported to PostgreSQL: {s}/{s}", .{ db.host, db.database });
    } else if (std.mem.eql(u8, db.driver, "mysql")) {
        // Two defects used to sit in this one argv, both of them the ones
        // `buildMysqlArgv` was fixed for: the database went in as a bare
        // **positional** before `-e` (MySQL stops parsing options at the first
        // non-option argument, so `-e` and its argument became two more
        // positionals and the client answered with its help text, exit 1), and
        // the file was sent as `-e source <file>` — `source` is a client builtin
        // and does not exist under `-e`. `--database=` keeps every element an
        // option, and the script goes in on **stdin** instead.
        const port_str = try allocator.print("{d}", .{db.port});
        defer allocator.free(port_str);
        const db_arg = try allocator.print("--database={s}", .{db.database});
        defer allocator.free(db_arg);
        try runCliWithStdinMysql(allocator, io, &.{ mysql_program, "-h", db.host, "-P", port_str, "-u", db.user, db_arg }, sql, db.pass);
        std.log.info("SQL imported to MySQL: {s}/{s}", .{ db.host, db.database });
    }
}

/// Run an external CLI with `input` delivered on its stdin, failing on a
/// non-zero exit and reporting the CLI's own output like `runDbCli`.
///
/// `runDbCli` uses `std.process.run`, which hardwires the child's stdin to
/// /dev/null — unusable when the script has to go *in* through stdin (see the
/// MySQL import above). The child is spawned directly with a pipe on stdin and
/// its stdout/stderr are drained concurrently so a chatty client cannot deadlock
/// us against a full pipe.
/// Run `psql` with the DSN password in `PGPASSWORD`. Putting the password on
/// argv would show up in `ps`; omitting it made password auth fail while
/// local trust auth silently succeeded.
fn cloneCliEnv(allocator: std.mem.Allocator) !std.process.Environ.Map {
    if (cli_environ_map) |src| return src.clone(allocator);
    if (builtin.is_test) return std.testing.environ.createMap(allocator);
    return std.process.Environ.Map.init(allocator);
}

fn runPsql(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, pass: []const u8) !std.process.RunResult {
    if (pass.len == 0) {
        return std.process.run(allocator, io, .{ .argv = argv });
    }
    var env_map = try cloneCliEnv(allocator);
    defer env_map.deinit();
    try env_map.put("PGPASSWORD", pass);
    return std.process.run(allocator, io, .{ .argv = argv, .environ_map = &env_map });
}

fn runCliWithStdin(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, input: []const u8) !void {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    const stdin_file = child.stdin.?;
    child.stdin = null;
    stdin_file.writeStreamingAll(io, input) catch |err| {
        stdin_file.close(io);
        return err;
    };
    stdin_file.close(io);

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(allocator, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();
    try multi_reader.fillRemaining(.none);

    const term = try child.wait(io);
    const stdout = try multi_reader.toOwnedSlice(0);
    defer allocator.free(stdout);
    const stderr = try multi_reader.toOwnedSlice(1);
    defer allocator.free(stderr);
    if (term != .exited or term.exited != 0) {
        std.log.err("{s} failed: {s}{s}", .{ argv[0], stdout, stderr });
        return error.DatabaseError;
    }
}

fn runMysqlProcess(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, pass: []const u8) !std.process.RunResult {
    if (pass.len == 0) {
        return std.process.run(allocator, io, .{ .argv = argv });
    }
    var env_map = try cloneCliEnv(allocator);
    defer env_map.deinit();
    try env_map.put("MYSQL_PWD", pass);
    return std.process.run(allocator, io, .{ .argv = argv, .environ_map = &env_map });
}

fn runCliWithStdinMysql(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, input: []const u8, pass: []const u8) !void {
    var env_map: ?std.process.Environ.Map = null;
    defer if (env_map) |*m| m.deinit();
    if (pass.len > 0) {
        env_map = try cloneCliEnv(allocator);
        try env_map.?.put("MYSQL_PWD", pass);
    }
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .environ_map = if (env_map) |*m| m else null,
    });
    defer child.kill(io);

    const stdin_file = child.stdin.?;
    child.stdin = null;
    stdin_file.writeStreamingAll(io, input) catch |err| {
        stdin_file.close(io);
        return err;
    };
    stdin_file.close(io);

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(allocator, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();
    try multi_reader.fillRemaining(.none);

    const term = try child.wait(io);
    const stdout = try multi_reader.toOwnedSlice(0);
    defer allocator.free(stdout);
    const stderr = try multi_reader.toOwnedSlice(1);
    defer allocator.free(stderr);
    if (term != .exited or term.exited != 0) {
        std.log.err("{s} failed: {s}{s}", .{ argv[0], stdout, stderr });
        return error.DatabaseError;
    }
}

/// Introspect database schema via CLI tools → TableDef[] for code generation.
fn introspectDatabase(io: std.Io, allocator: std.mem.Allocator, dsn: []const u8) ![]TableDef {
    const db = try parseDsn(allocator, dsn);
    defer db.deinit(allocator);

    if (std.mem.eql(u8, db.driver, "sqlite")) {
        return introspectDatabaseSqlite(io, allocator, db.sqlite_path);
    }
    if (std.mem.eql(u8, db.driver, "postgresql")) {
        return introspectDatabasePostgres(io, allocator, db.host, db.port, db.user, db.pass, db.database);
    }
    if (std.mem.eql(u8, db.driver, "mysql")) {
        return introspectDatabaseMysql(io, allocator, db.host, db.port, db.user, db.pass, db.database);
    }

    return error.UnsupportedDriver;
}

/// SQLite-specific introspection: PRAGMA table_info + foreign_key_list
fn requireCliOk(result: std.process.RunResult) !void {
    if (result.term != .exited or result.term.exited != 0) {
        std.log.warn("database CLI failed: {s}", .{result.stderr});
        return error.DatabaseError;
    }
}

fn introspectDatabaseSqlite(io: std.Io, allocator: std.mem.Allocator, db_path: []const u8) ![]TableDef {
    var tables = std.ArrayList(TableDef).empty;
    // Rows already appended own their strings, so unwinding frees each row's
    // contents plus the list's backing array (same shape as the mysql path).
    errdefer {
        for (tables.items) |t| freeTableDefContents(allocator, t);
        tables.deinit(allocator);
    }

    // sqlite3 creates a missing file. Refuse that so a typo does not look like
    // an empty schema.
    std.Io.Dir.cwd().access(io, db_path, .{}) catch |err| {
        if (err == error.FileNotFound) return error.DatabaseFileMissing;
        return err;
    };

    // One table name per line. `.tables` is whitespace-separated, so a name
    // with a space (`my table`) used to become two tables and fail the PK gate.
    const list_result = try std.process.run(allocator, io, .{
        .argv = &.{ "sqlite3", db_path, "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name;" },
    });
    defer allocator.free(list_result.stdout);
    defer allocator.free(list_result.stderr);
    try requireCliOk(list_result);
    var table_names = std.ArrayList([]const u8).empty;
    // A plain `defer`, not an `errdefer`: the copies are only ever read (the rows
    // keep their own `dupe`), so the success path has to release them too. The
    // old `defer table_names.deinit` freed the backing array and leaked every
    // name — one per table, on every call.
    defer {
        for (table_names.items) |name| allocator.free(name);
        table_names.deinit(allocator);
    }
    var table_lines = std.mem.splitScalar(u8, list_result.stdout, '\n');
    while (table_lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\n\r");
        if (t.len > 0 and !std.mem.eql(u8, t, "sqlite_sequence")) {
            const copy = try allocator.dupe(u8, t);
            errdefer allocator.free(copy);
            try table_names.append(allocator, copy);
        }
    }

    for (table_names.items) |tname| {
        if (!isSafeSqlIdent(tname)) {
            std.log.warn("SQLite introspection: skipping table with unsafe identifier '{s}'", .{tname});
            continue;
        }
        // PRAGMA table_info for columns
        const quoted_table = try sqliteQuoteIdent(allocator, tname);
        defer allocator.free(quoted_table);
        var pragma_sql: [280]u8 = undefined;
        const psql = try std.fmt.bufPrint(&pragma_sql, "PRAGMA table_xinfo({s});", .{quoted_table});
        const col_result = try std.process.run(allocator, io, .{
            .argv = &.{ "sqlite3", db_path, psql },
        });
        defer allocator.free(col_result.stdout);
        defer allocator.free(col_result.stderr);
        try requireCliOk(col_result);

        var columns = std.ArrayList(ColumnDef).empty;
        // Freed on the way out if the row never reaches `tables`; once
        // `toOwnedSlice` runs the list is empty and this is a no-op.
        errdefer {
            for (columns.items) |c| freeColumnDef(allocator, c);
            columns.deinit(allocator);
        }
        var lines = std.mem.splitScalar(u8, col_result.stdout, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            var field_at: usize = 0;
            _ = nextSqlitePragmaField(trimmed, &field_at); // cid
            const name_f = nextSqlitePragmaField(trimmed, &field_at) orelse continue;
            const type_str = nextSqlitePragmaField(trimmed, &field_at) orelse continue;
            const notnull_str = nextSqlitePragmaField(trimmed, &field_at) orelse continue;
            const dflt = nextSqlitePragmaField(trimmed, &field_at); // default
            const pk_str = nextSqlitePragmaField(trimmed, &field_at) orelse continue;
            const hidden_str = nextSqlitePragmaField(trimmed, &field_at);
            if (hidden_str) |hidden| {
                const hidden_n = std.mem.trim(u8, hidden, " \t\r");
                if (std.mem.eql(u8, hidden_n, "2") or std.mem.eql(u8, hidden_n, "3")) continue;
            }

            const col_name = try allocator.dupe(u8, std.mem.trim(u8, name_f, " \t\r"));
            errdefer allocator.free(col_name);
            var i: usize = 0;
            const col_type = parseColumnTypeName(type_str, &i);
            const nullable = !std.mem.eql(u8, std.mem.trim(u8, notnull_str, " \t\r"), "1");
            // `PRAGMA table_info` / `table_xinfo` pk is 1-based: composite
            // keys are 1, 2, … so treating only `1` as PK hid the rest.
            const pk_n = std.fmt.parseInt(u32, std.mem.trim(u8, pk_str, " \t\r"), 10) catch 0;
            const is_pk = pk_n > 0;
            const has_default = dflt != null and dflt.?.len > 0;
            const default_sql = if (has_default) try allocator.dupe(u8, std.mem.trim(u8, dflt.?, " \t\r")) else null;
            errdefer if (default_sql) |d| allocator.free(d);
            try columns.append(allocator, .{
                .name = col_name,
                .col_type = col_type,
                .nullable = nullable,
                .has_default = has_default,
                .default_sql = default_sql,
                .is_primary_key = is_pk,
                .is_unique = false,
                .comment = null,
            });
        }

        // Unique indexes that cover a single non-PK column. Composite unique
        // indexes stay unmarked: `is_unique` is a per-column flag.
        var idx_sql: [280]u8 = undefined;
        const idx_str = try std.fmt.bufPrint(&idx_sql, "PRAGMA index_list({s});", .{quoted_table});
        const idx_result = try std.process.run(allocator, io, .{
            .argv = &.{ "sqlite3", db_path, idx_str },
        });
        defer allocator.free(idx_result.stdout);
        defer allocator.free(idx_result.stderr);
        try requireCliOk(idx_result);
        var idx_lines = std.mem.splitScalar(u8, idx_result.stdout, '\n');
        while (idx_lines.next()) |iline| {
            const trimmed_idx = std.mem.trim(u8, iline, " \t\r");
            if (trimmed_idx.len == 0) continue;
            var idx_fields = std.mem.splitScalar(u8, trimmed_idx, '|');
            _ = idx_fields.next(); // seq
            const idx_name = idx_fields.next() orelse continue;
            const unique_flag = idx_fields.next() orelse continue;
            const origin = idx_fields.next() orelse "";
            if (!std.mem.eql(u8, std.mem.trim(u8, unique_flag, " \t\r"), "1")) continue;
            if (std.mem.eql(u8, std.mem.trim(u8, origin, " \t\r"), "pk")) continue;
            const quoted_idx = try sqliteQuoteIdent(allocator, std.mem.trim(u8, idx_name, " \t\r"));
            defer allocator.free(quoted_idx);
            var info_sql_buf: [320]u8 = undefined;
            const info_sql = try std.fmt.bufPrint(&info_sql_buf, "PRAGMA index_info({s});", .{quoted_idx});
            const info_result = try std.process.run(allocator, io, .{
                .argv = &.{ "sqlite3", db_path, info_sql },
            });
            defer allocator.free(info_result.stdout);
            defer allocator.free(info_result.stderr);
            try requireCliOk(info_result);
            var col_count: usize = 0;
            var only_col: []const u8 = "";
            var info_lines = std.mem.splitScalar(u8, info_result.stdout, '\n');
            while (info_lines.next()) |info_line| {
                const info_trim = std.mem.trim(u8, info_line, " \t\r");
                if (info_trim.len == 0) continue;
                var info_fields = std.mem.splitScalar(u8, info_trim, '|');
                _ = info_fields.next(); // seqno
                _ = info_fields.next(); // cid
                const info_name = info_fields.next() orelse continue;
                col_count += 1;
                only_col = std.mem.trim(u8, info_name, " \t\r");
            }
            if (col_count != 1) continue;
            for (columns.items) |*col| {
                if (std.mem.eql(u8, col.name, only_col) and !col.is_primary_key) col.is_unique = true;
            }
        }

        // PRAGMA foreign_key_list
        var fk_sql: [280]u8 = undefined;
        const fks_str = try std.fmt.bufPrint(&fk_sql, "PRAGMA foreign_key_list({s});", .{quoted_table});
        const fk_result = try std.process.run(allocator, io, .{
            .argv = &.{ "sqlite3", db_path, fks_str },
        });
        defer allocator.free(fk_result.stdout);
        defer allocator.free(fk_result.stderr);
        try requireCliOk(fk_result);
        var foreign_keys = std.ArrayList(ForeignKey).empty;
        errdefer {
            for (foreign_keys.items) |fk| {
                allocator.free(fk.column_name);
                allocator.free(fk.ref_table);
                allocator.free(fk.ref_column);
            }
            foreign_keys.deinit(allocator);
        }
        var fk_lines = std.mem.splitScalar(u8, fk_result.stdout, '\n');
        while (fk_lines.next()) |fline| {
            const trimmed = std.mem.trim(u8, fline, " \t\r");
            if (trimmed.len == 0) continue;
            var fields = std.mem.splitScalar(u8, trimmed, '|');
            _ = fields.next(); // id
            _ = fields.next(); // seq
            const ref_table = fields.next() orelse continue;
            const col = fields.next() orelse continue;
            const ref_col = fields.next() orelse continue;
            try appendForeignKeyRow(
                allocator,
                &foreign_keys,
                std.mem.trim(u8, col, " \t\r"),
                std.mem.trim(u8, ref_table, " \t\r"),
                std.mem.trim(u8, ref_col, " \t\r"),
            );
        }

        // Hand the row over to `tables`. The two slices leave the loop-local
        // lists empty, so those guards free nothing from here on; they are
        // guarded in turn until the append takes them.
        const cols_slice = try columns.toOwnedSlice(allocator);
        errdefer freeColumnDefs(allocator, cols_slice);
        const fks_slice = try foreign_keys.toOwnedSlice(allocator);
        errdefer freeForeignKeyDefs(allocator, fks_slice);
        const row_name = try allocator.dupe(u8, tname);
        errdefer allocator.free(row_name);
        try tables.append(allocator, .{
            .name = row_name,
            .columns = cols_slice,
            .foreign_keys = fks_slice,
        });
    }

    return tables.toOwnedSlice(allocator);
}

/// PostgreSQL introspection via psql + information_schema.
fn introspectDatabasePostgres(io: std.Io, allocator: std.mem.Allocator, host: []const u8, port: u16, user: []const u8, pass: []const u8, database: []const u8) ![]TableDef {
    var tables = std.ArrayList(TableDef).empty;
    // Rows already appended own their strings, so unwinding frees each row's
    // contents plus the list's backing array (same shape as the mysql path).
    errdefer {
        for (tables.items) |t| freeTableDefContents(allocator, t);
        tables.deinit(allocator);
    }

    const port_str = try allocator.print("{d}", .{port});
    defer allocator.free(port_str);

    // Query columns from information_schema
    const col_query =
        \\SELECT c.table_name, c.column_name, c.data_type, c.is_nullable, c.column_default, c.ordinal_position
        \\FROM information_schema.columns c
        \\JOIN information_schema.tables t
        \\  ON t.table_schema = c.table_schema AND t.table_name = c.table_name
        \\WHERE c.table_schema = 'public'
        \\  AND t.table_type = 'BASE TABLE'
        \\  AND c.is_generated = 'NEVER'
        \\ORDER BY c.table_name, c.ordinal_position;
    ;

    const col_result = try runPsql(allocator, io, &.{ "psql", "-h", host, "-p", port_str, "-U", user, "-d", database, "-t", "-A", "-F|", "-c", col_query }, pass);
    defer allocator.free(col_result.stdout);
    defer allocator.free(col_result.stderr);

    if (col_result.term != .exited or col_result.term.exited != 0) {
        std.log.err("psql columns query failed: {s}", .{col_result.stderr});
        return error.DatabaseError;
    }

    // Query foreign keys
    const fk_query =
        \\SELECT kcu.table_name, kcu.column_name, ccu.table_name AS ref_table, ccu.column_name AS ref_column
        \\FROM information_schema.referential_constraints rc
        \\JOIN information_schema.key_column_usage kcu
        \\  ON kcu.constraint_name = rc.constraint_name
        \\ AND kcu.constraint_schema = rc.constraint_schema
        \\JOIN information_schema.key_column_usage ccu
        \\  ON ccu.constraint_name = rc.unique_constraint_name
        \\ AND ccu.constraint_schema = rc.unique_constraint_schema
        \\ AND ccu.ordinal_position = kcu.position_in_unique_constraint
        \\WHERE rc.constraint_schema = 'public'
        \\ORDER BY kcu.table_name, kcu.ordinal_position;
    ;

    const fk_result = try runPsql(allocator, io, &.{ "psql", "-h", host, "-p", port_str, "-U", user, "-d", database, "-t", "-A", "-F|", "-c", fk_query }, pass);
    defer allocator.free(fk_result.stdout);
    defer allocator.free(fk_result.stderr);
    if (fk_result.term != .exited or fk_result.term.exited != 0) {
        std.log.err("psql foreign-key query failed: {s}", .{fk_result.stderr});
        return error.DatabaseError;
    }

    // Parse columns output: table|col|type|YES/NO|default|ordinal
    var col_map = std.StringHashMap(std.ArrayList(ColumnDef)).init(allocator);
    defer {
        var it = col_map.iterator();
        while (it.next()) |e| {
            for (e.value_ptr.items) |c| freeColumnDef(allocator, c);
            e.value_ptr.deinit(allocator);
            allocator.free(e.key_ptr.*);
        }
        col_map.deinit();
    }
    var col_lines = std.mem.splitScalar(u8, col_result.stdout, '\n');
    while (col_lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        var fields = std.mem.splitScalar(u8, trimmed, '|');
        const table_name = fields.next() orelse continue;
        const col_name = fields.next() orelse continue;
        const data_type = fields.next() orelse continue;
        const is_nullable_str = fields.next() orelse continue;
        const default_val = fields.next(); // may be empty

        var i: usize = 0;
        const col_type = parseColumnTypeName(data_type, &i);
        const nullable = std.mem.eql(u8, std.mem.trim(u8, is_nullable_str, " \t"), "YES");
        const has_default = default_val != null and default_val.?.len > 0 and !std.mem.eql(u8, default_val.?, "NULL");

        const gop = blk: {
            // Same guard scoping as the other `getOrPut` keys in this file: the
            // guard ends at the hand-over.
            const table_key = try allocator.dupe(u8, table_name);
            errdefer allocator.free(table_key);
            const g = try col_map.getOrPut(table_key);
            if (g.found_existing) {
                // getOrPut keeps the key already in the map.
                allocator.free(table_key);
            } else {
                g.value_ptr.* = .empty;
            }
            break :blk g;
        };
        const owned_name = try allocator.dupe(u8, col_name);
        errdefer allocator.free(owned_name);
        const default_sql = if (has_default) try allocator.dupe(u8, std.mem.trim(u8, default_val.?, " \t")) else null;
        errdefer if (default_sql) |d| allocator.free(d);
        try gop.value_ptr.append(allocator, .{
            .name = owned_name,
            .col_type = col_type,
            .nullable = nullable,
            .has_default = has_default,
            .default_sql = default_sql,
            .is_primary_key = false, // resolved below
            .is_unique = false,
            .comment = null,
        });
    }

    const pk_query =
        \\SELECT tc.table_name, kcu.column_name
        \\FROM information_schema.table_constraints tc
        \\JOIN information_schema.key_column_usage kcu
        \\  ON tc.constraint_name = kcu.constraint_name
        \\ AND tc.table_schema = kcu.table_schema
        \\ AND tc.table_name = kcu.table_name
        \\WHERE tc.constraint_type = 'PRIMARY KEY' AND tc.table_schema = 'public';
    ;
    const pk_result = try runPsql(allocator, io, &.{ "psql", "-h", host, "-p", port_str, "-U", user, "-d", database, "-t", "-A", "-F|", "-c", pk_query }, pass);
    defer allocator.free(pk_result.stdout);
    defer allocator.free(pk_result.stderr);
    if (pk_result.term != .exited or pk_result.term.exited != 0) {
        std.log.err("psql primary-key query failed: {s}", .{pk_result.stderr});
        return error.DatabaseError;
    }
    var pk_lines = std.mem.splitScalar(u8, pk_result.stdout, '\n');
    while (pk_lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        var fields = std.mem.splitScalar(u8, trimmed, '|');
        const table_name = fields.next() orelse continue;
        const col_name = fields.next() orelse continue;
        if (col_map.getPtr(table_name)) |cols| {
            for (cols.items) |*col| {
                if (std.mem.eql(u8, col.name, col_name)) col.is_primary_key = true;
            }
        }
    }

    const unique_query =
        \\SELECT tc.table_name, kcu.column_name
        \\FROM information_schema.table_constraints tc
        \\JOIN information_schema.key_column_usage kcu
        \\  ON tc.constraint_name = kcu.constraint_name
        \\ AND tc.table_schema = kcu.table_schema
        \\ AND tc.table_name = kcu.table_name
        \\WHERE tc.constraint_type = 'UNIQUE' AND tc.table_schema = 'public'
        \\  AND (
        \\    SELECT COUNT(*) FROM information_schema.key_column_usage k2
        \\    WHERE k2.constraint_name = tc.constraint_name
        \\      AND k2.table_schema = tc.table_schema
        \\      AND k2.table_name = tc.table_name
        \\  ) = 1;
    ;
    const unique_result = try runPsql(allocator, io, &.{ "psql", "-h", host, "-p", port_str, "-U", user, "-d", database, "-t", "-A", "-F|", "-c", unique_query }, pass);
    defer allocator.free(unique_result.stdout);
    defer allocator.free(unique_result.stderr);
    if (unique_result.term != .exited or unique_result.term.exited != 0) {
        std.log.err("psql unique query failed: {s}", .{unique_result.stderr});
        return error.DatabaseError;
    }
    var unique_lines = std.mem.splitScalar(u8, unique_result.stdout, '\n');
    while (unique_lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        var fields = std.mem.splitScalar(u8, trimmed, '|');
        const table_name = fields.next() orelse continue;
        const col_name = fields.next() orelse continue;
        if (col_map.getPtr(table_name)) |cols| {
            for (cols.items) |*col| {
                if (std.mem.eql(u8, col.name, col_name) and !col.is_primary_key) col.is_unique = true;
            }
        }
    }

    // Build TableDef list (FKs parsed per-table below)
    var tnames = std.ArrayList([]const u8).empty;
    defer tnames.deinit(allocator);
    var titer = col_map.keyIterator();
    while (titer.next()) |k| try tnames.append(allocator, k.*);
    std.mem.sort([]const u8, tnames.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);

    for (tnames.items) |tname| {
        const cols = col_map.get(tname).?;
        // Extract FKs for this table from fk_result
        var foreign_keys = std.ArrayList(ForeignKey).empty;
        errdefer {
            for (foreign_keys.items) |fk| {
                allocator.free(fk.column_name);
                allocator.free(fk.ref_table);
                allocator.free(fk.ref_column);
            }
            foreign_keys.deinit(allocator);
        }
        var fk2 = std.mem.splitScalar(u8, fk_result.stdout, '\n');
        while (fk2.next()) |line| {
            const t = std.mem.trim(u8, line, " \t\r");
            if (t.len == 0) continue;
            var fs = std.mem.splitScalar(u8, t, '|');
            const ftable = fs.next() orelse continue;
            const fcol = fs.next() orelse continue;
            const rtable = fs.next() orelse continue;
            const rcol = fs.next() orelse continue;
            if (std.mem.eql(u8, ftable, tname)) {
                try appendForeignKeyRow(allocator, &foreign_keys, fcol, rtable, rcol);
            }
        }

        // Hand the row over to `tables`. The two slices leave the loop-local
        // list empty, so that guard frees nothing from here on; both are
        // guarded in turn until the append takes them.
        const cols_slice = try colsToOwned(allocator, cols);
        errdefer freeColumnDefs(allocator, cols_slice);
        const fks_slice = try foreign_keys.toOwnedSlice(allocator);
        errdefer freeForeignKeyDefs(allocator, fks_slice);
        const row_name = try allocator.dupe(u8, tname);
        errdefer allocator.free(row_name);
        try tables.append(allocator, .{
            .name = row_name,
            .columns = cols_slice,
            .foreign_keys = fks_slice,
        });
    }

    return tables.toOwnedSlice(allocator);
}

fn colsToOwned(allocator: std.mem.Allocator, cols: std.ArrayList(ColumnDef)) ![]ColumnDef {
    const result = try allocator.alloc(ColumnDef, cols.items.len);
    errdefer allocator.free(result);
    var done: usize = 0;
    // Rows already built own their strings; the counter is what releases them
    // when a later row (or the return) fails — an `errdefer` in the loop body
    // is gone as soon as its own iteration ends.
    errdefer for (result[0..done]) |c| freeColumnDef(allocator, c);
    for (cols.items, 0..) |c, i| {
        result[i] = try ownedColumnDef(allocator, c);
        done = i + 1;
    }
    return result;
}

/// Copy one column row's owned strings. Function-scoped guards, so a failed
/// second copy cannot strand the first.
fn ownedColumnDef(allocator: std.mem.Allocator, c: ColumnDef) !ColumnDef {
    const name = try allocator.dupe(u8, c.name);
    errdefer allocator.free(name);
    const default_sql = if (c.default_sql) |d| try allocator.dupe(u8, d) else null;
    errdefer if (default_sql) |d| allocator.free(d);
    const comment = if (c.comment) |com| try allocator.dupe(u8, com) else null;
    errdefer if (comment) |cm| allocator.free(cm);
    return .{
        .name = name,
        .col_type = c.col_type,
        .nullable = c.nullable,
        .has_default = c.has_default,
        .default_sql = default_sql,
        .is_primary_key = c.is_primary_key,
        .is_unique = c.is_unique,
        .comment = comment,
    };
}

/// `mysql` invocation arguments, owning every element — so `deinit` is a
/// complete teardown, rather than only releasing the backing array.
const MysqlArgv = struct {
    args: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *MysqlArgv, allocator: std.mem.Allocator) void {
        for (self.args.items) |arg| allocator.free(arg);
        self.args.deinit(allocator);
    }

    /// Copy `arg` into the list.
    fn push(self: *MysqlArgv, allocator: std.mem.Allocator, arg: []const u8) !void {
        const copy = try allocator.dupe(u8, arg);
        errdefer allocator.free(copy);
        try self.args.append(allocator, copy);
    }

    /// Take over an allocation the caller already holds.
    fn pushOwned(self: *MysqlArgv, allocator: std.mem.Allocator, arg: []u8) !void {
        errdefer allocator.free(arg);
        try self.args.append(allocator, arg);
    }

    fn clone(self: *const MysqlArgv, allocator: std.mem.Allocator) !MysqlArgv {
        var out = MysqlArgv{};
        errdefer out.deinit(allocator);
        for (self.args.items) |arg| try out.push(allocator, arg);
        return out;
    }
};

/// Arguments for the `mysql` CLI up to and including `-e`; the query itself is
/// appended by the caller — **and nothing else**: a second `-e` is itself
/// consumed as the first one's statement, the query text slides into the
/// positional slot, and the client parses it as the database name ("ERROR 1049
/// (42000): Unknown database 'DROP TABLE IF EXISTS zm_introspect_probe'" — the
/// mysql live job in CI). `program` is `argv[0]`, a parameter so a test can
/// aim the call at a stub on disk (see `importSqlToDatabaseWith` for why PATH
/// injection is not available). Every element is owned by the returned list.
fn buildMysqlArgv(allocator: std.mem.Allocator, program: []const u8, host: []const u8, port: u16, user: []const u8, pass: []const u8, database: []const u8) !MysqlArgv {
    var argv = MysqlArgv{};
    errdefer argv.deinit(allocator);
    try argv.push(allocator, program);
    try argv.push(allocator, "-h");
    try argv.push(allocator, host);
    try argv.push(allocator, "-P");
    const port_str = try allocator.print("{d}", .{port});
    try argv.pushOwned(allocator, port_str);
    try argv.push(allocator, "-u");
    try argv.push(allocator, user);
    try argv.push(allocator, "-N");
    try argv.push(allocator, "-B");
    // Password travels in MYSQL_PWD, not argv — `ps` can read process arguments.
    _ = pass;
    // The database goes in as an option, never as the one positional argument:
    // MySQL's client does not permute argv past the first non-option argument, so
    // with a bare `<db>` here the `-e <query>` every caller appends behind it
    // counts as two more positionals and the client answers with its **help text
    // and exit 1** (no error line — measured: `/usr/bin/mysql 8.0.46` in CI, and
    // reproduced here with an extra positional on the 9.3 client, which prints the
    // same banner+usage block). `--database=<name>` leaves every element an
    // option, which is what makes the callers' trailing `-e` order-independent.
    const db_arg = try allocator.print("--database={s}", .{database});
    try argv.pushOwned(allocator, db_arg);
    try argv.push(allocator, "-e");
    return argv;
}

/// MySQL introspection via mysql CLI + information_schema.
fn mysqlExtraIsComputedColumn(extra_upper: []const u8) bool {
    // MySQL 8 marks expression defaults as DEFAULT_GENERATED. Those columns
    // are ordinary writable fields. Only STORED/VIRTUAL generated columns
    // cannot be inserted.
    if (std.mem.indexOf(u8, extra_upper, "STORED GENERATED") != null) return true;
    if (std.mem.indexOf(u8, extra_upper, "VIRTUAL GENERATED") != null) return true;
    return false;
}

fn introspectDatabaseMysql(io: std.Io, allocator: std.mem.Allocator, host: []const u8, port: u16, user: []const u8, pass: []const u8, database: []const u8) ![]TableDef {
    var argv = try buildMysqlArgv(allocator, "mysql", host, port, user, pass, database);
    defer argv.deinit(allocator);

    // Get table list
    const table_list_query = "SELECT table_name FROM information_schema.tables WHERE table_schema = DATABASE() AND table_type = 'BASE TABLE' ORDER BY table_name";
    var argv_list = try argv.clone(allocator);
    defer argv_list.deinit(allocator);
    try argv_list.push(allocator, table_list_query);

    const list_result = try runMysqlProcess(allocator, io, argv_list.args.items, pass);
    defer allocator.free(list_result.stdout);
    defer allocator.free(list_result.stderr);
    try requireCliOk(list_result);

    var tables = std.ArrayList(TableDef).empty;
    // Rows already appended own their strings (the per-table lists were
    // converted before the hand-over), so unwinding frees each row's contents
    // plus the list's backing array.
    errdefer {
        for (tables.items) |t| freeTableDefContents(allocator, t);
        tables.deinit(allocator);
    }

    var table_names = std.ArrayList([]const u8).empty;
    // A plain `defer`, not an `errdefer`: the copies are only ever read (rows
    // keep their own `dupe`), so the success path has to release them too. The
    // old `defer table_names.deinit` freed the backing array and leaked every
    // name — one per table, on every call.
    defer {
        for (table_names.items) |name| allocator.free(name);
        table_names.deinit(allocator);
    }
    var tlines = std.mem.splitScalar(u8, list_result.stdout, '\n');
    while (tlines.next()) |t| {
        const trimmed = std.mem.trim(u8, t, " \t\r");
        if (trimmed.len > 0) {
            const copy = try allocator.dupe(u8, trimmed);
            errdefer allocator.free(copy);
            try table_names.append(allocator, copy);
        }
    }

    for (table_names.items) |tname| {
        if (!isSafeSqlIdent(tname)) {
            std.log.warn("MySQL introspection: skipping table with unsafe identifier '{s}'", .{tname});
            continue;
        }
        // SHOW COLUMNS
        var argv_col = try argv.clone(allocator);
        defer argv_col.deinit(allocator);
        const col_query = try allocator.print("SHOW COLUMNS FROM `{s}`", .{tname});
        try argv_col.pushOwned(allocator, col_query);
        const col_result = try runMysqlProcess(allocator, io, argv_col.args.items, pass);
        defer allocator.free(col_result.stdout);
        defer allocator.free(col_result.stderr);
        try requireCliOk(col_result);

        var columns = std.ArrayList(ColumnDef).empty;
        // Freed on the way out if the row never reaches `tables`; once
        // `toOwnedSlice` runs the list is empty and this is a no-op.
        errdefer {
            for (columns.items) |c| freeColumnDef(allocator, c);
            columns.deinit(allocator);
        }
        var clines = std.mem.splitScalar(u8, col_result.stdout, '\n');
        while (clines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            var fields = std.mem.splitScalar(u8, trimmed, '\t');
            const col_name = fields.next() orelse continue;
            const type_raw = fields.next() orelse continue;
            const null_str = fields.next() orelse continue;
            const key_str = fields.next() orelse continue;
            const default_val = fields.next(); // may be null
            const extra_val = fields.next();
            if (extra_val) |extra| {
                var extra_upper_buf: [128]u8 = undefined;
                const extra_upper = if (extra.len <= extra_upper_buf.len)
                    std.ascii.upperString(&extra_upper_buf, extra)
                else
                    extra;
                if (mysqlExtraIsComputedColumn(extra_upper)) continue;
            }

            var i: usize = 0;
            const col_type = parseColumnTypeName(type_raw, &i);
            const nullable = std.mem.eql(u8, std.mem.trim(u8, null_str, " \t"), "YES");
            const key_trim = std.mem.trim(u8, key_str, " \t");
            const is_pk = std.mem.eql(u8, key_trim, "PRI");
            const is_unique = std.mem.eql(u8, key_trim, "UNI");
            const has_default = default_val != null and default_val.?.len > 0 and !std.mem.eql(u8, std.mem.trim(u8, default_val.?, " \t"), "NULL");

            const owned_name = try allocator.dupe(u8, col_name);
            errdefer allocator.free(owned_name);
            const default_sql = if (has_default) try allocator.dupe(u8, std.mem.trim(u8, default_val.?, " \t")) else null;
            errdefer if (default_sql) |d| allocator.free(d);
            try columns.append(allocator, .{
                .name = owned_name,
                .col_type = col_type,
                .nullable = nullable,
                .has_default = has_default,
                .default_sql = default_sql,
                .is_primary_key = is_pk,
                .is_unique = is_unique,
                .comment = null,
            });
        }

        // FK query
        var argv_fk = try argv.clone(allocator);
        defer argv_fk.deinit(allocator);
        const fk_query = try allocator.print(
            \\SELECT kcu.column_name, kcu.referenced_table_name, kcu.referenced_column_name
            \\FROM information_schema.key_column_usage kcu
            \\WHERE kcu.table_schema = DATABASE() AND kcu.table_name = '{s}' AND kcu.referenced_table_name IS NOT NULL
        , .{tname});
        try argv_fk.pushOwned(allocator, fk_query);
        const fk_result = try runMysqlProcess(allocator, io, argv_fk.args.items, pass);
        defer allocator.free(fk_result.stdout);
        defer allocator.free(fk_result.stderr);
        try requireCliOk(fk_result);

        var foreign_keys = std.ArrayList(ForeignKey).empty;
        errdefer {
            for (foreign_keys.items) |fk| {
                allocator.free(fk.column_name);
                allocator.free(fk.ref_table);
                allocator.free(fk.ref_column);
            }
            foreign_keys.deinit(allocator);
        }
        var flines = std.mem.splitScalar(u8, fk_result.stdout, '\n');
        while (flines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            var fs = std.mem.splitScalar(u8, trimmed, '\t');
            const fcol = fs.next() orelse continue;
            const rtable = fs.next() orelse continue;
            const rcol = fs.next() orelse continue;
            const fk_col = try allocator.dupe(u8, fcol);
            errdefer allocator.free(fk_col);
            const fk_ref_table = try allocator.dupe(u8, rtable);
            errdefer allocator.free(fk_ref_table);
            const fk_ref_column = try allocator.dupe(u8, rcol);
            errdefer allocator.free(fk_ref_column);
            try foreign_keys.append(allocator, .{
                .column_name = fk_col,
                .ref_table = fk_ref_table,
                .ref_column = fk_ref_column,
            });
        }

        // Hand the row over to `tables`. The two slices leave the loop-local
        // lists empty, so those guards free nothing from here on; they are
        // guarded in turn until the append takes them.
        const cols_slice = try columns.toOwnedSlice(allocator);
        errdefer freeColumnDefs(allocator, cols_slice);
        const fks_slice = try foreign_keys.toOwnedSlice(allocator);
        errdefer freeForeignKeyDefs(allocator, fks_slice);
        const row_name = try allocator.dupe(u8, tname);
        errdefer allocator.free(row_name);
        try tables.append(allocator, .{
            .name = row_name,
            .columns = cols_slice,
            .foreign_keys = fks_slice,
        });
    }

    return tables.toOwnedSlice(allocator);
}

/// Extract FOREIGN KEY references from raw SQL body text.
/// Well-known column-modifier tokens that the inline-REFERENCES backtrack
/// can mistake for the column name. Matched case-insensitively on the whole
/// token.
fn isColumnModifier(token: []const u8) bool {
    const modifiers = [_][]const u8{ "NOT", "NULL", "DEFAULT", "UNIQUE", "PRIMARY", "KEY", "AUTOINCREMENT", "UNSIGNED", "CHECK" };
    var buf: [32]u8 = undefined;
    if (token.len == 0 or token.len > buf.len) return false;
    const upper = std.ascii.upperString(buf[0..token.len], token);
    for (modifiers) |m| {
        if (std.mem.eql(u8, upper, m)) return true;
    }
    return false;
}

/// The trailing whitespace-separated word of `s`, or null when `s` is a
/// single word.
fn lastWord(s: []const u8) ?[]const u8 {
    const start = lastWordStart(s) orelse return null;
    return std.mem.trim(u8, s[start..], " \t");
}

/// Index just past the last space/tab in `s` (i.e. start of the final word),
/// or null when `s` has no inner whitespace.
fn lastWordStart(s: []const u8) ?usize {
    var idx: ?usize = null;
    for (s, 0..) |c, i| {
        if (c == ' ' or c == '\t') idx = i + 1;
    }
    return idx;
}

/// Append one foreign-key row, copying the three strings out of the slices the
/// caller parsed them from. The copies are made *here* and the row is handed to
/// `fks` only once they exist: built inline in the `append` argument list
/// (`try fks.append(a, .{ .ref_table = try a.dupe(…) })`) the first copy is
/// stranded whenever a later one — or the append itself — fails. Nothing
/// fallible follows the append inside this helper, so the guards cannot outlive
/// the hand-over.
fn appendForeignKeyRow(
    allocator: std.mem.Allocator,
    fks: *std.ArrayList(ForeignKey),
    column_name: []const u8,
    ref_table: []const u8,
    ref_column: []const u8,
) !void {
    const col = try allocator.dupe(u8, column_name);
    errdefer allocator.free(col);
    const tbl = try allocator.dupe(u8, ref_table);
    errdefer allocator.free(tbl);
    const rcol = try allocator.dupe(u8, ref_column);
    errdefer allocator.free(rcol);
    try fks.append(allocator, .{ .column_name = col, .ref_table = tbl, .ref_column = rcol });
}

fn extractForeignKeys(allocator: std.mem.Allocator, sql: []const u8, body_start: usize, body_end: usize) ![]ForeignKey {
    var fks: std.ArrayList(ForeignKey) = std.ArrayList(ForeignKey).empty;
    // Every row in `fks` owns three strings and the list is the only owner until
    // `toOwnedSlice` hands it to the caller — which simply propagates this
    // function's error. So a failure in a later iteration must release the rows
    // already built; without this they are stranded, and this allocator is the
    // CLI's general-purpose allocator, not an arena.
    errdefer {
        for (fks.items) |fk| {
            allocator.free(fk.column_name);
            allocator.free(fk.ref_table);
            allocator.free(fk.ref_column);
        }
        fks.deinit(allocator);
    }
    const raw_body = sql[body_start..@min(body_end, sql.len)];
    const body = try allocator.dupe(u8, raw_body);
    defer allocator.free(body);
    maskSqlNoise(body);

    var i: usize = 0;
    while (i + 7 < body.len) {
        const rest = body[i..];
        const rest_upper_buf = try allocator.alloc(u8, rest.len);
        defer allocator.free(rest_upper_buf);
        _ = std.ascii.upperString(rest_upper_buf, rest);
        const ru = rest_upper_buf;

        const fk_pos = std.mem.indexOf(u8, ru, "FOREIGN KEY") orelse break;
        i += fk_pos + "FOREIGN KEY".len;

        // Find the column name in parentheses after FOREIGN KEY
        var j: usize = fk_pos + "FOREIGN KEY".len;
        while (j < rest.len and (rest[j] == ' ' or rest[j] == '\t' or rest[j] == '\n' or rest[j] == '\r')) j += 1;
        if (j < rest.len and rest[j] == '(') {
            j += 1;
            const col_start = j;
            while (j < rest.len and rest[j] != ')') j += 1;
            const trimmed_end = std.mem.trimEnd(u8, rest[col_start..j], " \t\n\r`");
            const trimmed_start = std.mem.trimStart(u8, trimmed_end, " \t\n\r`");
            j += 1;

            // Find REFERENCES
            while (j + 10 < rest.len) : (j += 1) {
                const sub_rest = rest[j..];
                const sub_buf = try allocator.alloc(u8, sub_rest.len);
                defer allocator.free(sub_buf);
                _ = std.ascii.upperString(sub_buf, sub_rest);
                if (std.mem.startsWith(u8, sub_buf, "REFERENCES")) {
                    j += "REFERENCES".len;
                    const ref_table = readSqlRefTable(rest, &j);
                    if (ref_table.len == 0) break;

                    // Skip ref column in parens if present. Bounds only — the
                    // copy is made by `appendForeignKeyRow`.
                    var ref_column: []const u8 = "id";
                    skipWhitespaceAndComments(rest, &j);
                    if (j < rest.len and rest[j] == '(') {
                        j += 1;
                        const rc_start = j;
                        while (j < rest.len and rest[j] != ')') j += 1;
                        ref_column = std.mem.trim(u8, rest[rc_start..j], " \t\n\r`");
                        j += 1;
                    }

                    try appendForeignKeyRow(allocator, &fks, trimmed_start, ref_table, ref_column);
                    break;
                }
            }
        }
        i += 1; // advance past this FK to find more
    }

    // Second pass: inline REFERENCES (column TYPE ... REFERENCES table(col))
    // Only catch those NOT already covered by explicit FOREIGN KEY clauses.
    {
        const body_upper = try allocator.alloc(u8, body.len);
        defer allocator.free(body_upper);
        _ = std.ascii.upperString(body_upper, body);

        var ref_seen = std.StringHashMap(void).init(allocator);
        defer ref_seen.deinit();
        // Only OOM can fail this; losing an entry would emit a duplicate FK, so
        // propagate instead of silently producing a wrong schema model.
        for (fks.items) |fk| {
            try ref_seen.put(fk.column_name, {});
        }

        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, body_upper, pos, "REFERENCES")) |ref_idx| {
            pos = ref_idx + "REFERENCES".len;
            // Skip whitespace after REFERENCES
            var r = ref_idx + "REFERENCES".len;
            const ref_table = readSqlRefTable(body, &r);
            if (ref_table.len == 0) continue;
            // Find the preceding column name (scan backwards from REFERENCES)
            var col_end: usize = ref_idx;
            while (col_end > 0 and (body[col_end - 1] == ' ' or body[col_end - 1] == '\t' or body[col_end - 1] == '\n')) col_end -= 1;
            if (col_end == 0) continue;
            // A ')' right before REFERENCES means this is a table-level
            // `FOREIGN KEY (cols) REFERENCES …` clause already handled by the
            // first pass — do not re-parse it as an inline reference.
            if (body[col_end - 1] == ')') continue;
            // Skip type definition: backtrack to the enclosing comma, open
            // paren or line start — the run may hold several modifier words
            // (`user_id INTEGER NOT NULL REFERENCES x`), so don't stop after
            // the first space.
            var col_start = col_end;
            while (col_start > 0) {
                const c = body[col_start - 1];
                if (c == ',' or c == '(' or c == '\n') break;
                col_start -= 1;
            }
            // Skip leading whitespace/punctuation
            while (col_start < col_end and (body[col_start] == ' ' or body[col_start] == '\t' or body[col_start] == '\n' or body[col_start] == ',' or body[col_start] == '(')) col_start += 1;
            // The backtrack above cannot know how many type/modifier words
            // precede REFERENCES (`user_id INTEGER NOT NULL REFERENCES x`).
            // Take the whole run, then peel modifier words off the tail; the
            // next-to-last survivor is the column name (the innermost word
            // before modifiers is the SQL type).
            var col_name = std.mem.trim(u8, body[col_start..col_end], " \t\n\r`,");
            if (col_name.len == 0) continue;
            // `<name> <TYPE> [NOT NULL] REFERENCES` — peel modifiers, then the
            // type word. `user_id INTEGER REFERENCES` has no modifier, so the
            // old path left `user_id INTEGER` as the column name.
            if (lastWord(col_name)) |lw| {
                if (isColumnModifier(lw)) {
                    while (lastWord(col_name)) |tail_lw| {
                        if (!isColumnModifier(tail_lw)) break;
                        const cut = lastWordStart(col_name) orelse break;
                        col_name = std.mem.trimEnd(u8, col_name[0..cut], " \t");
                    }
                }
            }
            if (lastWordStart(col_name)) |tcut| {
                col_name = std.mem.trim(u8, col_name[0..tcut], " \t");
            }
            if (col_name.len == 0) continue;
            // Skip if already covered by FOREIGN KEY
            if (ref_seen.contains(col_name)) continue;
            try ref_seen.put(col_name, {});

            // Read ref column if present. Bounds only — `appendForeignKeyRow`
            // makes the copy.
            var ref_column: []const u8 = "id";
            skipWhitespaceAndComments(body, &r);
            if (r < body.len and body[r] == '(') {
                r += 1;
                const rc_start = r;
                while (r < body.len and body[r] != ')') r += 1;
                ref_column = std.mem.trim(u8, body[rc_start..r], " \t\n\r`");
            }

            try appendForeignKeyRow(allocator, &fks, col_name, ref_table, ref_column);
        }
    }
    return fks.toOwnedSlice(allocator);
}

/// Infer module-level dependencies from FOREIGN KEY relationships.
/// Maps referenced table names → module names using the same prefix-stripping logic.
fn inferModuleDependencies(allocator: std.mem.Allocator, tables: []const TableDef, module_name: []const u8, strip_prefix_len: usize) ![]const u8 {
    var deps: std.ArrayList([]const u8) = std.ArrayList([]const u8).empty;
    defer {
        for (deps.items) |d| allocator.free(d);
        deps.deinit(allocator);
    }
    var seen: std.StringHashMap(void) = std.StringHashMap(void).init(allocator);
    defer seen.deinit();

    for (tables) |table| {
        for (table.foreign_keys) |fk| {
            const ref_module = try inferModuleName(allocator, fk.ref_table, strip_prefix_len);
            // Skip self-ref: same module, or singular/plural pair after merge
            const is_self = std.mem.eql(u8, ref_module, module_name) or
                (module_name.len > 0 and ref_module.len == module_name.len + 1 and std.mem.startsWith(u8, ref_module, module_name) and ref_module[ref_module.len - 1] == 's') or
                (ref_module.len > 0 and module_name.len == ref_module.len + 1 and std.mem.startsWith(u8, module_name, ref_module) and module_name[module_name.len - 1] == 's');
            if (!is_self and !seen.contains(ref_module)) {
                errdefer allocator.free(ref_module);
                try seen.put(ref_module, {});
                errdefer _ = seen.remove(ref_module);
                try deps.append(allocator, ref_module);
            } else {
                allocator.free(ref_module);
            }
        }
    }

    if (deps.items.len == 0) return try allocator.dupe(u8, "&.{}");

    // Build the dependencies literal: &.{ "dep1", "dep2" }
    var buf: std.ArrayList(u8) = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, "&.{ ");
    for (deps.items, 0..) |dep, idx| {
        if (idx > 0) try buf.appendSlice(allocator, ", ");
        try buf.print(allocator, "\"{s}\"", .{dep});
    }
    try buf.appendSlice(allocator, " }");
    return buf.toOwnedSlice(allocator);
}

/// Release a module→tables map returned by `groupTablesByModule`. The map owns
/// its keys; the `TableDef`s themselves stay owned by the caller.
fn freeModuleMap(allocator: std.mem.Allocator, map: *std.StringHashMap(std.ArrayList(TableDef))) void {
    var iter = map.iterator();
    while (iter.next()) |entry| {
        entry.value_ptr.deinit(allocator);
        allocator.free(entry.key_ptr.*);
    }
    map.deinit();
}

/// Release a subsystem map returned by `detectSubsystems` (keys, the copied
/// module names held by each value, and the value lists).
fn freeSubsystemMap(allocator: std.mem.Allocator, map: *std.StringHashMap(std.ArrayList([]const u8))) void {
    var iter = map.iterator();
    while (iter.next()) |entry| {
        for (entry.value_ptr.items) |name| allocator.free(name);
        entry.value_ptr.deinit(allocator);
        allocator.free(entry.key_ptr.*);
    }
    map.deinit();
}

/// Build a module→tables map, auto-detecting the common table prefix for smart grouping.
fn groupTablesByModule(allocator: std.mem.Allocator, tables: []const TableDef) !std.StringHashMap(std.ArrayList(TableDef)) {
    const prefix_len = commonTablePrefix(tables);

    var module_map = std.StringHashMap(std.ArrayList(TableDef)).init(allocator);
    errdefer {
        var iter = module_map.iterator();
        while (iter.next()) |entry| {
            entry.value_ptr.deinit(allocator);
            allocator.free(entry.key_ptr.*);
        }
        module_map.deinit();
    }

    for (tables) |table| {
        // Same shape as `detectSubsystems`' prefix key: the guard has to end at
        // the hand-over, not with the loop body.
        const gop = blk: {
            const mod_name = try inferModuleName(allocator, table.name, prefix_len);
            errdefer allocator.free(mod_name);
            const g = try module_map.getOrPut(mod_name);
            if (!g.found_existing) {
                g.key_ptr.* = mod_name;
                g.value_ptr.* = .empty;
            } else {
                allocator.free(mod_name);
            }
            break :blk g;
        };
        try gop.value_ptr.append(allocator, table);
    }

    // Post-process: merge singular/plural splits (e.g. orders → order)
    var merge_keys = std.ArrayList([]const u8).empty;
    defer {
        for (merge_keys.items) |k| allocator.free(k);
        merge_keys.deinit(allocator);
    }
    var kit = module_map.keyIterator();
    while (kit.next()) |k| {
        const key = k.*;
        if (key.len > 1 and key[key.len - 1] == 's') {
            const singular = key[0 .. key.len - 1];
            if (module_map.get(singular)) |_| {
                const copy = try allocator.dupe(u8, key);
                errdefer allocator.free(copy);
                try merge_keys.append(allocator, copy);
            }
        }
    }
    for (merge_keys.items) |key| {
        const singular = key[0 .. key.len - 1];
        if (module_map.getPtr(key)) |src| {
            var target = module_map.getPtr(singular).?;
            for (src.items) |t| try target.append(allocator, t);
        }
        if (module_map.fetchRemove(key)) |removed| {
            allocator.free(removed.key);
            var src_val = removed.value;
            src_val.deinit(allocator);
        }
    }

    return module_map;
}

fn moduleNameForTable(module_map: *const std.StringHashMap(std.ArrayList(TableDef)), table_name: []const u8) ?[]const u8 {
    var iter = module_map.iterator();
    while (iter.next()) |entry| {
        for (entry.value_ptr.items) |table| {
            if (std.mem.eql(u8, table.name, table_name)) return entry.key_ptr.*;
        }
    }
    return null;
}

fn mergeModuleInto(allocator: std.mem.Allocator, module_map: *std.StringHashMap(std.ArrayList(TableDef)), src_name: []const u8, dst_name: []const u8) !void {
    if (std.mem.eql(u8, src_name, dst_name)) return;
    const src = module_map.getPtr(src_name) orelse return;
    const dst = module_map.getPtr(dst_name) orelse return;
    for (src.items) |table| try dst.append(allocator, table);
    if (module_map.fetchRemove(src_name)) |removed| {
        allocator.free(removed.key);
        var value = removed.value;
        value.deinit(allocator);
    }
}

/// zent schemas name the referenced table as a Zig identifier in the same
/// file. Auto-group splits `users` and `orders`, so pull FK-connected tables
/// back into the module that owns the foreign key.
fn mergeFkConnectedModules(allocator: std.mem.Allocator, module_map: *std.StringHashMap(std.ArrayList(TableDef))) !void {
    var changed = true;
    while (changed) {
        changed = false;
        var keys = std.ArrayList([]const u8).empty;
        defer keys.deinit(allocator);
        var kit = module_map.keyIterator();
        while (kit.next()) |key| try keys.append(allocator, key.*);

        merge_scan: for (keys.items) |key| {
            const tables = module_map.get(key) orelse continue;
            for (tables.items) |table| {
                for (table.foreign_keys) |fk| {
                    const ref_mod = moduleNameForTable(module_map, fk.ref_table) orelse continue;
                    if (std.mem.eql(u8, ref_mod, key)) continue;
                    const dst = try allocator.dupe(u8, key);
                    defer allocator.free(dst);
                    const src = try allocator.dupe(u8, ref_mod);
                    defer allocator.free(src);
                    try mergeModuleInto(allocator, module_map, src, dst);
                    changed = true;
                    break :merge_scan;
                }
            }
        }
    }
}

/// Detect subsystems from module name prefixes.
/// Modules like "shop_order", "shop_product" → subsystem "shop" with modules "order", "product".
/// Modules without shared first-segment prefix remain as-is.
/// Returns a map: subsystem_name → list of module_names, or null if no subsystems detected.
/// Side effect: updates module_map keys from flat names to "<subsystem>/<module>" format.
fn detectSubsystems(allocator: std.mem.Allocator, module_map: *std.StringHashMap(std.ArrayList(TableDef))) !?std.StringHashMap(std.ArrayList([]const u8)) {
    // Collect current module names
    var names = std.ArrayList([]const u8).empty;
    defer names.deinit(allocator);
    var kit = module_map.keyIterator();
    while (kit.next()) |k| try names.append(allocator, k.*);

    // Subsystems: any shared prefix counts (even single-table modules get nested)
    var subsystem_map = std.StringHashMap(std.ArrayList([]const u8)).init(allocator);
    // Entries that are already in own their key and every copied name in the
    // value list; `prefix_groups` holds *copies*, so an error below must tear
    // this map down on its own.
    errdefer freeSubsystemMap(allocator, &subsystem_map);
    {
        // Group by first segment (before first '_'). One `defer` releases every
        // entry on both exits — the loop below deliberately does *not* free the
        // entries it has finished with, because freeing them while iterating
        // would leave this teardown iterating already-freed entries whenever a
        // later iteration fails (a use-after-free the OOM scan catches).
        var prefix_groups = std.StringHashMap(std.ArrayList([]const u8)).init(allocator);
        defer {
            var pit = prefix_groups.iterator();
            while (pit.next()) |e| {
                for (e.value_ptr.items) |n| allocator.free(n);
                e.value_ptr.deinit(allocator);
                allocator.free(e.key_ptr.*);
            }
            prefix_groups.deinit();
        }
        for (names.items) |name| {
            const first_seg = if (std.mem.indexOf(u8, name, "_")) |idx|
                name[0..idx]
            else
                name;
            // Only consider as subsystem prefix if the module has an underscore (multi-word)
            if (first_seg.len < name.len and first_seg.len > 1) {
                const gop = blk: {
                    // `getOrPut` is fallible, so the key is duped inside a block
                    // that ends at the hand-over: the guard covers exactly the
                    // refused `getOrPut` and is gone once the map owns the key (an
                    // `errdefer` in the loop body would stay armed and double-free
                    // it on a later failure).
                    const prefix_key = try allocator.dupe(u8, first_seg);
                    errdefer allocator.free(prefix_key);
                    const g = try prefix_groups.getOrPut(prefix_key);
                    if (g.found_existing) {
                        // getOrPut keeps the key already in the map.
                        allocator.free(prefix_key);
                    } else {
                        g.value_ptr.* = .empty;
                    }
                    break :blk g;
                };
                const copy = try allocator.dupe(u8, name);
                errdefer allocator.free(copy);
                try gop.value_ptr.append(allocator, copy);
            }
        }
        var pit = prefix_groups.iterator();
        while (pit.next()) |entry| {
            if (entry.value_ptr.items.len >= 1) {
                // This prefix IS a subsystem. Strip prefix from module names.
                var modules = std.ArrayList([]const u8).empty;
                // Not in `subsystem_map` yet, so it needs its own guard until the
                // hand-over below takes it.
                errdefer {
                    for (modules.items) |m| allocator.free(m);
                    modules.deinit(allocator);
                }
                for (entry.value_ptr.items) |full_name| {
                    const prefix = entry.key_ptr.*;
                    var remainder: []const u8 = full_name;
                    if (std.mem.startsWith(u8, full_name, prefix) and full_name.len > prefix.len and full_name[prefix.len] == '_') {
                        remainder = full_name[prefix.len + 1 ..]; // strip "prefix_"
                    }
                    // Re-key the module map entry: "<module>" → "<prefix>/<module>".
                    // fetchRemove hands back the old key so it can be freed here.
                    // This runs before the copy below so the copy's guard is the last
                    // statement of the loop body: still armed at the hand-over it
                    // would free a string `modules` already owns.
                    if (module_map.fetchRemove(full_name)) |removed| {
                        allocator.free(removed.key);
                        // The entry is out of `module_map`, so nothing else owns its
                        // value any more: hold it here, or a failing re-key loses the
                        // table list the caller lent us.
                        var moved = removed.value;
                        errdefer moved.deinit(allocator);
                        const new_key = try allocator.print("{s}/{s}", .{ prefix, remainder });
                        errdefer allocator.free(new_key);
                        try module_map.put(new_key, moved);
                    }
                    const copy = try allocator.dupe(u8, remainder);
                    errdefer allocator.free(copy);
                    try modules.append(allocator, copy);
                }
                const sub_key = try allocator.dupe(u8, entry.key_ptr.*);
                errdefer allocator.free(sub_key);
                try subsystem_map.put(sub_key, modules);
            }
            // No per-entry teardown here: the block's `defer` above releases
            // every entry exactly once, including the ones already consumed.
        }
    }

    // Post-process: merge modules within same subsystem that share deeper prefix
    // e.g., shop/orders + shop/order_items → shop/order
    {
        var merge_candidates = std.StringHashMap(std.ArrayList([]const u8)).init(allocator);
        defer {
            var mit = merge_candidates.iterator();
            while (mit.next()) |e| {
                for (e.value_ptr.items) |n| allocator.free(n);
                e.value_ptr.deinit(allocator);
                allocator.free(e.key_ptr.*);
            }
            merge_candidates.deinit();
        }
        var kit2 = module_map.keyIterator();
        while (kit2.next()) |k| {
            const key = k.*;
            if (std.mem.indexOf(u8, key, "/")) |slash| {
                const mod = key[slash + 1 ..];
                // Find parent prefix by stripping last segment (after last '_')
                if (std.mem.lastIndexOf(u8, mod, "_")) |us| {
                    const parent = mod[0..us];
                    const sub = key[0..slash];
                    const gop = blk: {
                        // Same guard scoping as the prefix key above.
                        const merge_key = try allocator.print("{s}/{s}", .{ sub, parent });
                        errdefer allocator.free(merge_key);
                        const g = try merge_candidates.getOrPut(merge_key);
                        if (g.found_existing) {
                            // getOrPut keeps the key already in the map.
                            allocator.free(merge_key);
                        } else {
                            g.value_ptr.* = .empty;
                        }
                        break :blk g;
                    };
                    const copy = try allocator.dupe(u8, key);
                    errdefer allocator.free(copy);
                    try gop.value_ptr.append(allocator, copy);
                }
            }
        }
        var mit = merge_candidates.iterator();
        while (mit.next()) |entry| {
            if (entry.value_ptr.items.len >= 2) {
                // Merge all modules into the parent
                if (module_map.get(entry.key_ptr.*)) |_| {} else {
                    // Move first module's tables to the parent key
                    var merged = std.ArrayList(TableDef).empty;
                    // Only borrows the TableDefs (they stay owned by the caller's
                    // table slice), so unwinding just releases this list's buffer.
                    errdefer merged.deinit(allocator);
                    for (entry.value_ptr.items) |child_key| {
                        if (module_map.fetchRemove(child_key)) |removed| {
                            allocator.free(removed.key);
                            var child_data = removed.value;
                            defer child_data.deinit(allocator);
                            for (child_data.items) |t| try merged.append(allocator, t);
                        }
                    }
                    const parent_key = try allocator.dupe(u8, entry.key_ptr.*);
                    errdefer allocator.free(parent_key);
                    try module_map.put(parent_key, merged);
                }
            }
        }
    }

    if (subsystem_map.count() == 0) {
        subsystem_map.deinit();
        return null;
    }
    return subsystem_map;
}

/// True when the table carries `name` as one of its SQL columns.
fn tableHasSecretHttp(table: TableDef) bool {
    const pk = pkColumnName(table);
    for (table.columns) |col| {
        if (col.name.len == 0) continue;
        if (isSensitiveAgentColumn(col.name) and !std.mem.eql(u8, col.name, pk)) return true;
    }
    return false;
}

fn tableHasColumn(table: TableDef, name: []const u8) bool {
    for (table.columns) |col| {
        if (std.mem.eql(u8, col.name, name)) return true;
    }
    return false;
}

/// Integer `user_id` that is not itself the tenant column. With `--with-auth`,
/// generated CRUD treats this as the row owner: a caller without
/// `system:admin` only sees and mutates their own rows.
fn tableHasOwnerUserId(table: TableDef, tenant_column: []const u8) bool {
    if (std.mem.eql(u8, tenant_column, "user_id")) return false;
    for (table.columns) |col| {
        if (std.mem.eql(u8, col.name, "user_id") and col.col_type == .int) return true;
    }
    return false;
}

/// Attrs injected into generated Testkit dispatches. Owner-scoped CRUD
/// rejects requests without `user_id`; `system:admin` keeps tenant isolation
/// tests able to see every row in the tenant while still satisfying
/// `requireCaller`.
fn generatedIdentityAttrs(has_tenant: bool, has_owner: bool) []const u8 {
    if (has_owner and has_tenant) return "&.{.{ \"tenant_id\", \"1\" }, .{ \"user_id\", \"1\" }, .{ \"permissions\", \"system:admin\" }}";
    if (has_owner) return "&.{.{ \"user_id\", \"1\" }, .{ \"permissions\", \"system:admin\" }}";
    if (has_tenant) return "&.{.{ \"tenant_id\", \"1\" }}";
    return "";
}

fn generatedPostDispatch(allocator: std.mem.Allocator, has_tenant: bool, has_owner: bool) ![]u8 {
    if (!has_tenant and !has_owner) return allocator.dupe(u8, "(&server, .POST, create_path, body)");
    return allocator.print("Opts(&server, .POST, create_path, .{{ .body = body, .attrs = {s} }})", .{generatedIdentityAttrs(has_tenant, has_owner)});
}

fn userIdFieldOptional(table: TableDef) bool {
    for (table.columns) |col| {
        if (!std.mem.eql(u8, col.name, "user_id")) continue;
        return col.nullable or col.has_default or col.is_primary_key;
    }
    return false;
}

/// Generate `model.zig`. Tables that carry the configured tenant column also
/// get `pub const sql_tenant_column`, which makes the repository's unscoped
/// methods compile errors for that model (see `Repository(T)` in
/// src/persistence/Orm.zig) — new projects are tenant-isolated by default.
fn generateModuleModel(allocator: std.mem.Allocator, module_name: []const u8, tables: []const TableDef, strip_prefix_len: usize, json_style: JsonStyle, tenant_column: []const u8) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    const pascal_mod = try toPascalCase(allocator, module_name);
    defer allocator.free(pascal_mod);
    const header = try orm_tpl.expandOrm(allocator, orm_tpl.sqlx_model_header, module_name, pascal_mod);
    defer allocator.free(header);
    try buf.appendSlice(allocator, header);

    for (tables) |table| {
        const effective_name = if (strip_prefix_len > 0 and strip_prefix_len < table.name.len)
            table.name[strip_prefix_len..]
        else
            table.name;
        const model_name = try toPascalCase(allocator, effective_name);
        defer allocator.free(model_name);

        try buf.print(allocator, "pub const {s} = struct {{\n", .{model_name});
        try buf.print(allocator, "    pub const sql_table_name: []const u8 = \"{s}\";\n", .{table.name});
        try buf.print(allocator, "    pub const sql_primary_key: []const u8 = \"{s}\";\n", .{pkColumnName(table)});
        if (tenant_column.len > 0 and tableHasColumn(table, tenant_column)) {
            try buf.print(allocator, "    /// Opt-in tenant isolation: the unscoped Repository methods are\n", .{});
            try buf.print(allocator, "    /// compile errors on this model; use the *ForTenant / *Unscoped names.\n", .{});
            try buf.print(allocator, "    pub const sql_tenant_column: ?[]const u8 = \"{s}\";\n", .{tenant_column});
        }
        for (table.columns) |col| {
            if (col.col_type == .unknown and col.name.len == 0) continue;
            const base = zigScalarColumnType(col.col_type);
            const field = try zigFieldName(allocator, col.name);
            defer allocator.free(field);
            if (col.nullable or col.has_default or col.is_primary_key) {
                try buf.print(allocator, "    {s}: ?{s} = null,\n", .{ field, base });
            } else if (tenant_column.len > 0 and std.mem.eql(u8, col.name, tenant_column) and col.col_type == .int) {
                // bindJson requires every field without a default. The handler
                // overwrites this from the JWT tenant, so the client may omit it.
                try buf.print(allocator, "    {s}: {s} = 0,\n", .{ field, base });
            } else if (isScaffoldTimestampColumn(col.name) and col.col_type == .int) {
                // Same bindJson rule: create/update JSON may omit timestamps;
                // the service stamps a wall clock when the value is still 0.
                try buf.print(allocator, "    {s}: {s} = 0,\n", .{ field, base });
            } else {
                try buf.print(allocator, "    {s}: {s},\n", .{ field, base });
            }
        }
        if (json_style == .camel) {
            try buf.appendSlice(allocator, "\n    pub const json_names = [_]struct { db: []const u8, json: []const u8 }{\n");
            for (table.columns) |col| {
                if (col.col_type == .unknown and col.name.len == 0) continue;
                const camel_name = try toCamelCase(allocator, col.name);
                defer allocator.free(camel_name);
                try buf.print(allocator, "        .{{ .db = \"{s}\", .json = \"{s}\" }},\n", .{ col.name, camel_name });
            }
            try buf.appendSlice(allocator, "    };\n");
        }
        try buf.appendSlice(allocator, "};\n\n");
    }

    buf.items.len = trimTrailingNewlines(buf.items).len;
    try buf.appendSlice(allocator, "\n");
    return buf.toOwnedSlice(allocator);
}
/// The service header ships an empty event union (`--with-events`); fill it with
/// a Created/Updated/Deleted triple per model so the `publish(...)` calls the
/// same generator emits actually name variants that exist.
fn fillServiceEventUnion(allocator: std.mem.Allocator, header: []const u8, tables: []const TableDef, strip_prefix_len: usize) !?[]const u8 {
    const placeholder = "    // populated by zmodu orm from table discovery\n";
    if (std.mem.indexOf(u8, header, placeholder) == null) return null;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    for (tables) |table| {
        const effective_name = if (strip_prefix_len > 0 and strip_prefix_len < table.name.len)
            table.name[strip_prefix_len..]
        else
            table.name;
        const model_name = try toPascalCase(allocator, effective_name);
        defer allocator.free(model_name);
        const pk_field = try zigFieldName(allocator, pkColumnName(table));
        defer allocator.free(pk_field);
        const pk_type = pkColumnZigType(table);
        try buf.print(allocator, "    {s}Created: struct {{ {s}: {s} }},\n", .{ model_name, pk_field, pk_type });
        try buf.print(allocator, "    {s}Updated: struct {{ {s}: {s} }},\n", .{ model_name, pk_field, pk_type });
        try buf.print(allocator, "    {s}Deleted: struct {{ {s}: {s} }},\n", .{ model_name, pk_field, pk_type });
    }
    if (buf.items.len == 0) return null;
    return try replaceAllStr(allocator, header, placeholder, buf.items);
}

fn generateModulePersistence(allocator: std.mem.Allocator, module_name: []const u8, tables: []const TableDef, strip_prefix_len: usize) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    const pascal_module = try toPascalCase(allocator, module_name);
    defer allocator.free(pascal_module);
    const header = try orm_tpl.expandOrm(allocator, orm_tpl.sqlx_persistence_header, module_name, pascal_module);
    defer allocator.free(header);
    try buf.appendSlice(allocator, header);

    for (tables) |table| {
        const effective_name = if (strip_prefix_len > 0 and strip_prefix_len < table.name.len)
            table.name[strip_prefix_len..]
        else
            table.name;
        const model_name = try toPascalCase(allocator, effective_name);
        defer allocator.free(model_name);
        const method_name = try toCamelCase(allocator, effective_name);
        defer allocator.free(method_name);

        try buf.print(allocator, "    pub fn {s}Repo(self: *{s}Persistence) data.Repository(model.{s}) {{\n", .{ method_name, pascal_module, model_name });
        try buf.appendSlice(allocator, "        return .{ .orm = &self.orm };\n");
        try buf.appendSlice(allocator, "    }\n\n");
    }

    try appendFooter(&buf, allocator, orm_tpl.sqlx_persistence_footer);
    return buf.toOwnedSlice(allocator);
}

/// The only `std.*` call any generated service method makes is the email shape
/// check below, so the service templates keep `const std` behind `<<STD_IMPORT>>`
/// and it is dropped unless some column actually triggers that rule.
fn columnNeedsStd(col: ColumnDef) bool {
    return col.col_type == .string and
        (std.mem.containsAtLeast(u8, col.name, 1, "email") or std.mem.containsAtLeast(u8, col.name, 1, "mail"));
}

fn tablesNeedStdImport(tables: []const TableDef) bool {
    for (tables) |table| {
        for (table.columns) |col| {
            if (col.col_type == .unknown and col.name.len == 0) continue;
            if (columnNeedsStd(col)) return true;
        }
    }
    return false;
}

fn generateModuleService(allocator: std.mem.Allocator, module_name: []const u8, tables: []const TableDef, strip_prefix_len: usize, enable_events: bool, with_transactions: bool, tenant_column: []const u8) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    const pascal_module = try toPascalCase(allocator, module_name);
    defer allocator.free(pascal_module);
    const header_tpl = if (enable_events) orm_tpl.sqlx_service_header else orm_tpl.sqlx_service_header_noev;
    const header_raw = try orm_tpl.expandOrm(allocator, header_tpl, module_name, pascal_module);
    defer allocator.free(header_raw);
    const header_std = try replaceAllStr(
        allocator,
        header_raw,
        "<<STD_IMPORT>>",
        if (tablesNeedStdImport(tables)) "const std = @import(\"std\");\n" else "",
    );
    defer allocator.free(header_std);
    const header_events = if (enable_events) try fillServiceEventUnion(allocator, header_std, tables, strip_prefix_len) else null;
    defer if (header_events) |filled| allocator.free(filled);
    try buf.appendSlice(allocator, header_events orelse header_std);

    for (tables) |table| {
        const effective_name = if (strip_prefix_len > 0 and strip_prefix_len < table.name.len)
            table.name[strip_prefix_len..]
        else
            table.name;
        const model_name = try toPascalCase(allocator, effective_name);
        defer allocator.free(model_name);
        const method_name = try toCamelCase(allocator, effective_name);
        defer allocator.free(method_name);
        const list_sfx = listHandlerSuffix(model_name, tables.len);
        const list_method = try allocator.print("list{s}{s}", .{ model_name, list_sfx });
        defer allocator.free(list_method);

        // Tables carrying the tenant column produce models that declare
        // `sql_tenant_column`, so their repository has no unscoped names at all:
        // the generic CRUD methods below must call the explicitly named
        // `*Unscoped` variants, and the `*ByTenant` ones the `*ForTenant` ones.
        const has_tenant = tenant_column.len > 0 and tableHasColumn(table, tenant_column);
        const unscoped = if (has_tenant) "Unscoped" else "";

        try buf.print(allocator, "    pub fn {s}(self: *{s}Service, page: usize, size: usize) !data.orm.PageResult(model.{s}) {{\n", .{ list_method, pascal_module, model_name });
        try buf.print(allocator, "        var repo = self.persistence.{s}Repo();\n", .{method_name});
        try buf.print(allocator, "        return try repo.findPage{s}(page, size);\n", .{unscoped});
        try buf.appendSlice(allocator, "    }\n\n");

        const pk_type = pkColumnZigType(table);
        const pk_field = try zigFieldName(allocator, pkColumnName(table));
        defer allocator.free(pk_field);
        try buf.print(allocator, "    pub fn get{s}(self: *{s}Service, id: {s}) !?model.{s} {{\n", .{ model_name, pascal_module, pk_type, model_name });
        try buf.print(allocator, "        var repo = self.persistence.{s}Repo();\n", .{method_name});
        try buf.print(allocator, "        return try repo.findById{s}(id);\n", .{unscoped});
        try buf.appendSlice(allocator, "    }\n\n");

        // Tenant-aware variants if table has the configured tenant column
        if (has_tenant) {
            // Distinct name: Zig structs cannot overload by arity, and AGENTS.md
            // documents this as `listXByTenant()` alongside `getXByTenant()`.
            // `findPageFilteredForTenant` keeps the pk-DESC ordering the
            // unscoped `findPageFiltered` form had.
            try buf.print(allocator, "    pub fn {s}ByTenant(self: *{s}Service, page: usize, size: usize, tenant_id: i64) !data.orm.PageResult(model.{s}) {{\n", .{ list_method, pascal_module, model_name });
            try buf.print(allocator, "        var repo = self.persistence.{s}Repo();\n", .{method_name});
            try buf.print(allocator, "        return try repo.findPageFilteredForTenant(\"{s}\", self.persistence.backend.allocator, tenant_id, \"\", &.{{}}, page, size);\n", .{tenant_column});
            try buf.appendSlice(allocator, "    }\n\n");
            // The tenant predicate lives in the SQL (`AND {col} = ?`), so the
            // generated method no longer needs the post-fetch field compare —
            // that compare could only run *after* the row had already been read.
            try buf.print(allocator, "    pub fn get{s}ByTenant(self: *{s}Service, id: {s}, tenant_id: i64) !?model.{s} {{\n", .{ model_name, pascal_module, pk_type, model_name });
            try buf.print(allocator, "        var repo = self.persistence.{s}Repo();\n", .{method_name});
            try buf.print(allocator, "        return try repo.findByIdForTenant(\"{s}\", tenant_id, id);\n", .{tenant_column});
            try buf.appendSlice(allocator, "    }\n\n");
            if (tableHasOwnerUserId(table, tenant_column)) {
                try buf.print(allocator, "    pub fn {s}ByTenantAndUser(self: *{s}Service, page: usize, size: usize, tenant_id: i64, user_id: i64) !data.orm.PageResult(model.{s}) {{\n", .{ list_method, pascal_module, model_name });
                try buf.print(allocator, "        var repo = self.persistence.{s}Repo();\n", .{method_name});
                try buf.print(allocator, "        return try repo.findPageFilteredForTenant(\"{s}\", self.persistence.backend.allocator, tenant_id, \"user_id = ?\", &.{{.{{ .int = user_id }}}}, page, size);\n", .{tenant_column});
                try buf.appendSlice(allocator, "    }\n\n");
            }
        } else if (tableHasOwnerUserId(table, tenant_column)) {
            try buf.print(allocator, "    pub fn {s}ByUser(self: *{s}Service, page: usize, size: usize, user_id: i64) !data.orm.PageResult(model.{s}) {{\n", .{ list_method, pascal_module, model_name });
            try buf.print(allocator, "        var repo = self.persistence.{s}Repo();\n", .{method_name});
            try buf.appendSlice(allocator, "        return try repo.findPageFiltered(self.persistence.backend.allocator, \"WHERE user_id = ?\", &.{.{ .int = user_id }}, page, size);\n");
            try buf.appendSlice(allocator, "    }\n\n");
        }

        // An INSERT carries its own tenant column: no SQL predicate can check
        // it, so the generated create path states the (unchecked) choice in the
        // method name rather than hiding it.
        try buf.print(allocator, "    pub fn create{s}(self: *{s}Service, entity: model.{s}) !model.{s} {{\n", .{ model_name, pascal_module, model_name, model_name });
        try buf.print(allocator, "        var repo = self.persistence.{s}Repo();\n", .{method_name});
        try emitCreateTimestampStamp(&buf, allocator, table, "entity");
        try buf.print(allocator, "        const created = try repo.insert{s}({s});\n", .{ unscoped, if (tableHasStampableTimestamp(table)) "stamped" else "entity" });
        if (enable_events) {
            try buf.print(allocator, "        self.publish(.{{ .{s}Created = .{{ .{s} = created.{s}.? }} }});\n", .{ model_name, pk_field, pk_field });
        }
        try buf.appendSlice(allocator, "        return created;\n");
        try buf.appendSlice(allocator, "    }\n\n");

        if (has_tenant) {
            // An INSERT carries its own tenant column, so no SQL predicate can
            // check it: the *only* correct scoping is to overwrite the field
            // from the caller's identity before writing. Anything the request
            // body claimed for that column is dropped, which is the whole point
            // — without this, any client could plant a row inside a tenant it
            // does not own.
            try buf.print(allocator, "    /// Tenant-scoped insert: `{s}` is overwritten from the argument\n", .{tenant_column});
            try buf.appendSlice(allocator, "    /// before the row is written, so a tenant id supplied in the request\n");
            try buf.appendSlice(allocator, "    /// body cannot place the row inside another tenant.\n");
            try buf.print(allocator, "    pub fn create{s}ByTenant(self: *{s}Service, tenant_id: i64, entity: model.{s}) !model.{s} {{\n", .{ model_name, pascal_module, model_name, model_name });
            try buf.print(allocator, "        var repo = self.persistence.{s}Repo();\n", .{method_name});
            try buf.appendSlice(allocator, "        var scoped = entity;\n");
            const tenant_field = try zigFieldName(allocator, tenant_column);
            defer allocator.free(tenant_field);
            try buf.print(allocator, "        scoped.{s} = tenant_id;\n", .{tenant_field});
            try emitCreateTimestampStamp(&buf, allocator, table, "scoped");
            try buf.print(allocator, "        const created = try repo.insertUnscoped({s});\n", .{if (tableHasStampableTimestamp(table)) "stamped" else "scoped"});
            if (enable_events) {
                try buf.print(allocator, "        self.publish(.{{ .{s}Created = .{{ .{s} = created.{s}.? }} }});\n", .{ model_name, pk_field, pk_field });
            }
            try buf.appendSlice(allocator, "        return created;\n");
            try buf.appendSlice(allocator, "    }\n\n");
        }

        try buf.print(allocator, "    pub fn update{s}(self: *{s}Service, entity: model.{s}) !void {{\n", .{ model_name, pascal_module, model_name });
        try buf.print(allocator, "        var repo = self.persistence.{s}Repo();\n", .{method_name});
        try emitUpdateTimestampStamp(&buf, allocator, table, "entity", "", pk_field, unscoped);
        try buf.print(allocator, "        try repo.update{s}({s});\n", .{ unscoped, if (tableHasStampableTimestamp(table)) "stamped" else "entity" });
        if (enable_events) {
            try buf.print(allocator, "        self.publish(.{{ .{s}Updated = .{{ .{s} = entity.{s}.? }} }});\n", .{ model_name, pk_field, pk_field });
        }
        try buf.appendSlice(allocator, "    }\n\n");

        if (has_tenant) {
            // `updateForTenant` appends `AND {col} = ?` to the UPDATE, so the
            // row of another tenant matches nothing and the write is a no-op
            // rather than a cross-tenant rewrite. The rows-affected count is
            // that no-op's only signal, and it is the one signal on the tenant
            // path that carries security meaning: `0` is "this row is not
            // yours". Discarding it (the old `_ = try …`) left the handler no
            // way to tell a rewrite from a miss, so it always answered 200.
            try buf.appendSlice(allocator, "    /// Tenant-scoped update: the row is only rewritten when its tenant\n");
            try buf.appendSlice(allocator, "    /// column matches `tenant_id` — another tenant's row is a no-op.\n");
            try buf.appendSlice(allocator, "    ///\n");
            try buf.appendSlice(allocator, "    /// Returns the rows affected. `0` means nothing was rewritten: the\n");
            try buf.appendSlice(allocator, "    /// row either belongs to another tenant or this id does not exist.\n");
            try buf.print(allocator, "    pub fn update{s}ByTenant(self: *{s}Service, tenant_id: i64, entity: model.{s}) !u64 {{\n", .{ model_name, pascal_module, model_name });
            try buf.print(allocator, "        var repo = self.persistence.{s}Repo();\n", .{method_name});
            // Same as insert: a body-supplied tenant id must not rewrite the row
            // into another tenant. Pin the caller's tenant before the UPDATE.
            try buf.appendSlice(allocator, "        var scoped = entity;\n");
            const tenant_field_upd = try zigFieldName(allocator, tenant_column);
            defer allocator.free(tenant_field_upd);
            try buf.print(allocator, "        scoped.{s} = tenant_id;\n", .{tenant_field_upd});
            try emitUpdateTimestampStamp(&buf, allocator, table, "scoped", tenant_column, pk_field, unscoped);
            try buf.print(allocator, "        const rows = try repo.updateForTenant(\"{s}\", tenant_id, {s});\n", .{ tenant_column, if (tableHasStampableTimestamp(table)) "stamped" else "scoped" });
            if (enable_events) {
                // A no-op is not an update: announcing one would tell every
                // subscriber about a row that still holds its old values.
                try buf.appendSlice(allocator, "        if (rows == 0) return 0;\n");
                try buf.print(allocator, "        self.publish(.{{ .{s}Updated = .{{ .{s} = entity.{s}.? }} }});\n", .{ model_name, pk_field, pk_field });
            }
            try buf.appendSlice(allocator, "        return rows;\n");
            try buf.appendSlice(allocator, "    }\n\n");
        }

        try buf.print(allocator, "    pub fn delete{s}(self: *{s}Service, id: {s}) !void {{\n", .{ model_name, pascal_module, pk_type });
        try buf.print(allocator, "        var repo = self.persistence.{s}Repo();\n", .{method_name});
        try buf.print(allocator, "        try repo.delete{s}(id);\n", .{unscoped});
        if (enable_events) {
            try buf.print(allocator, "        self.publish(.{{ .{s}Deleted = .{{ .{s} = id }} }});\n", .{ model_name, pk_field });
        }
        try buf.appendSlice(allocator, "    }\n\n");

        if (has_tenant) {
            // Same contract as the update: `deleteForTenant` reports rows
            // affected, and `0` is "that id is not a row of yours".
            try buf.appendSlice(allocator, "    /// Tenant-scoped delete: the row is only dropped when its tenant\n");
            try buf.appendSlice(allocator, "    /// column matches `tenant_id` — guessing another tenant's id is a no-op.\n");
            try buf.appendSlice(allocator, "    ///\n");
            try buf.appendSlice(allocator, "    /// Returns the rows affected. `0` means nothing was dropped.\n");
            try buf.print(allocator, "    pub fn delete{s}ByTenant(self: *{s}Service, tenant_id: i64, id: {s}) !u64 {{\n", .{ model_name, pascal_module, pk_type });
            try buf.print(allocator, "        var repo = self.persistence.{s}Repo();\n", .{method_name});
            try buf.print(allocator, "        const rows = try repo.deleteForTenant(\"{s}\", tenant_id, id);\n", .{tenant_column});
            if (enable_events) {
                try buf.appendSlice(allocator, "        if (rows == 0) return 0;\n");
                try buf.print(allocator, "        self.publish(.{{ .{s}Deleted = .{{ .{s} = id }} }});\n", .{ model_name, pk_field });
            }
            try buf.appendSlice(allocator, "        return rows;\n");
            try buf.appendSlice(allocator, "    }\n\n");
        }

        if (with_transactions) {
            try buf.print(allocator, "    pub fn transact{s}(self: *{s}Service, comptime R: type, fn_tx: *const fn (*data.orm.Tx(data.SqlxBackend)) anyerror!R) !R {{\n", .{ model_name, pascal_module });
            try buf.print(allocator, "        var repo = self.persistence.{s}Repo();\n", .{method_name});
            try buf.appendSlice(allocator, "        return try repo.transact(R, fn_tx);\n");
            try buf.appendSlice(allocator, "    }\n\n");
        }

        // Generate validate method from SQL constraints.
        // The model renders a column as `?T = null` when it is nullable, has a
        // SQL DEFAULT, or is the primary key (see `generateModuleModel`), so
        // every rule below has to unwrap optional fields before comparing.
        try buf.print(allocator, "    pub fn validate{s}(_: *{s}Service, entity: model.{s}) !void {{\n", .{ model_name, pascal_module, model_name });
        var has_rules = false;
        for (table.columns) |col| {
            if (col.col_type == .unknown and col.name.len == 0) continue;
            if (isSensitiveAgentColumn(col.name) and !col.is_primary_key) continue;
            const optional_field = col.nullable or col.has_default or col.is_primary_key;
            const field = try zigFieldName(allocator, col.name);
            defer allocator.free(field);
            const capture = if (isZigReserved(col.name)) "value" else col.name;
            // Required non-nullable string fields with no default
            if (!optional_field and col.col_type == .string) {
                try buf.print(allocator, "        if (entity.{s}.len == 0) return error.ValidationFailed;\n", .{field});
                has_rules = true;
            }
            // Email format check
            if (columnNeedsStd(col)) {
                if (optional_field) {
                    try buf.print(allocator, "        if (entity.{s}) |{s}| {{\n", .{ field, capture });
                    try buf.print(allocator, "            if ({s}.len > 0 and std.mem.indexOfScalar(u8, {s}, '@') == null) return error.ValidationFailed;\n", .{ capture, capture });
                    try buf.appendSlice(allocator, "        }\n");
                } else {
                    try buf.print(allocator, "        if (entity.{s}.len > 0 and std.mem.indexOfScalar(u8, entity.{s}, '@') == null) return error.ValidationFailed;\n", .{ field, field });
                }
                has_rules = true;
            }
            // Numeric range check (positive values for amount/price/stock fields)
            if (col.col_type == .int or col.col_type == .float) {
                if (std.mem.containsAtLeast(u8, col.name, 1, "price") or
                    std.mem.containsAtLeast(u8, col.name, 1, "amount") or
                    std.mem.containsAtLeast(u8, col.name, 1, "stock") or
                    std.mem.containsAtLeast(u8, col.name, 1, "quantity") or
                    std.mem.containsAtLeast(u8, col.name, 1, "count"))
                {
                    if (optional_field) {
                        try buf.print(allocator, "        if (entity.{s}) |{s}| {{\n", .{ field, capture });
                        try buf.print(allocator, "            if ({s} < 0) return error.ValidationFailed;\n", .{capture});
                        try buf.appendSlice(allocator, "        }\n");
                    } else {
                        try buf.print(allocator, "        if (entity.{s} < 0) return error.ValidationFailed;\n", .{field});
                    }
                    has_rules = true;
                }
            }
            // Status/role/type enum check — warn via comment
            if (std.mem.containsAtLeast(u8, col.name, 1, "status") or
                std.mem.containsAtLeast(u8, col.name, 1, "role") or
                std.mem.containsAtLeast(u8, col.name, 1, "type"))
            {
                try buf.print(allocator, "        // TODO: validate entity.{s} against allowed enum values\n", .{field});
                has_rules = true;
            }
        }
        if (!has_rules) try buf.appendSlice(allocator, "        _ = entity;\n");
        try buf.appendSlice(allocator, "    }\n\n");
    }

    try appendFooter(&buf, allocator, orm_tpl.sqlx_service_footer);
    return buf.toOwnedSlice(allocator);
}

fn formatNestTuple(allocator: std.mem.Allocator, module_name: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    // `zig fmt` spacing: one segment renders as `.{"./x"}`, several as `.{ "a", "b" }`.
    var count: usize = 0;
    var segs: [16][]const u8 = undefined;
    var it = std.mem.splitScalar(u8, module_name, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        if (count == segs.len) break;
        segs[count] = seg;
        count += 1;
    }
    if (count == 0) return buf.toOwnedSlice(allocator);
    try buf.appendSlice(allocator, ".{");
    if (count > 1) try buf.appendSlice(allocator, " ");
    for (segs[0..count], 0..) |seg, i| {
        if (i > 0) try buf.appendSlice(allocator, ", ");
        try buf.print(allocator, "\"{s}\"", .{seg});
    }
    if (count > 1) try buf.appendSlice(allocator, " ");
    try buf.appendSlice(allocator, "}");
    return buf.toOwnedSlice(allocator);
}

fn gateNameFromModule(allocator: std.mem.Allocator, module_name: []const u8) ![]const u8 {
    return try replaceChar(allocator, module_name, '/', '_');
}

/// `tenant_column` decides whether the emitted handlers read the caller's
/// tenant from the request and answer with the `*ByTenant` service methods
/// (tenant tables) or keep the plain unscoped calls (everything else). A
/// module whose tables do not carry the column emits exactly the bytes it did
/// before the tenant guard existed.
fn generateModuleApi(allocator: std.mem.Allocator, module_name: []const u8, tables: []const TableDef, strip_prefix_len: usize, tenant_column: []const u8, with_auth: bool, json_style: JsonStyle) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    var any_tenant = false;
    var any_owner = false;
    for (tables) |table| {
        if (tenant_column.len > 0 and tableHasColumn(table, tenant_column)) any_tenant = true;
        if (with_auth and tableHasOwnerUserId(table, tenant_column)) any_owner = true;
    }

    const pascal_module = try toPascalCase(allocator, module_name);
    defer allocator.free(pascal_module);
    const header_raw = try orm_tpl.expandOrm(allocator, orm_tpl.sqlx_api_header, module_name, pascal_module);
    defer allocator.free(header_raw);
    // `<<STD_IMPORT>>` sits as a line prefix, so the empty replacement leaves
    // the surrounding bytes untouched — `requireTenant` is the only user of
    // `std`, and only a tenant module gets one.
    const header = try replaceAllStr(
        allocator,
        header_raw,
        "<<STD_IMPORT>>",
        if (any_tenant or any_owner or tablesNeedPkParse(tables)) "const std = @import(\"std\");\n" else "",
    );
    defer allocator.free(header);
    // Compute shared/ import path: flat → ../../shared, nested → ../../../shared, etc.
    var sp_depth: usize = 2;
    for (module_name) |c| {
        if (c == '/') sp_depth += 1;
    }
    var sp_buf = std.ArrayList(u8).empty;
    defer sp_buf.deinit(allocator);
    var sp_i: usize = 0;
    while (sp_i < sp_depth) : (sp_i += 1) {
        try sp_buf.appendSlice(allocator, "../");
    }
    try sp_buf.appendSlice(allocator, "shared/");
    const header_with_shared = try replaceAllStr(allocator, header, "<<SHARED_IMPORT>>", sp_buf.items);
    defer allocator.free(header_with_shared);

    const nest_tuple = try formatNestTuple(allocator, module_name);
    defer allocator.free(nest_tuple);
    const gate_name = try gateNameFromModule(allocator, module_name);
    defer allocator.free(gate_name);
    const header_nest = try replaceAllStr(allocator, header_with_shared, "<<NEST>>", nest_tuple);
    defer allocator.free(header_nest);
    const header_final = try replaceAllStr(allocator, header_nest, "<<GATE_NAME>>", gate_name);
    defer allocator.free(header_final);
    try buf.appendSlice(allocator, header_final);

    // Route table entries
    for (tables) |table| {
        const effective_name = if (strip_prefix_len > 0 and strip_prefix_len < table.name.len)
            table.name[strip_prefix_len..]
        else
            table.name;
        const model_name = try toPascalCase(allocator, effective_name);
        defer allocator.free(model_name);
        const pl_sfx = listHandlerSuffix(model_name, tables.len);
        const path_prefix = if (tables.len == 1) "" else blk: {
            break :blk try allocator.print("{s}/", .{effective_name});
        };
        defer if (tables.len > 1) allocator.free(path_prefix);

        const read_meta = if (with_auth) ", .meta = .{ .auth = .jwt, .permission = \"system:read\" }" else ", .meta = .{ .auth = .public }";
        const write_meta = if (with_auth) ", .meta = .{ .auth = .jwt, .permission = \"system:write\" }" else ", .meta = .{ .auth = .public }";
        try buf.print(allocator, "        .{{ .method = .GET, .path = \"{s}list\", .handler = list{s}{s}{s} }},\n", .{ path_prefix, model_name, pl_sfx, read_meta });
        try buf.print(allocator, "        .{{ .method = .GET, .path = \"{s}get\", .handler = get{s}{s} }},\n", .{ path_prefix, model_name, read_meta });
        try buf.print(allocator, "        .{{ .method = .POST, .path = \"{s}create\", .handler = create{s}{s} }},\n", .{ path_prefix, model_name, write_meta });
        try buf.print(allocator, "        .{{ .method = .PUT, .path = \"{s}update\", .handler = update{s}{s} }},\n", .{ path_prefix, model_name, write_meta });
        try buf.print(allocator, "        .{{ .method = .DELETE, .path = \"{s}delete\", .handler = delete{s}{s} }},\n", .{ path_prefix, model_name, write_meta });
    }
    try buf.appendSlice(allocator, "    };\n\n");

    for (tables) |table| {
        if (!tableHasSecretHttp(table)) continue;
        const effective_name = if (strip_prefix_len > 0 and strip_prefix_len < table.name.len)
            table.name[strip_prefix_len..]
        else
            table.name;
        const model_name = try toPascalCase(allocator, effective_name);
        defer allocator.free(model_name);
        const pk = pkColumnName(table);
        try buf.print(allocator, "    const {s}Public = struct {{\n", .{model_name});
        for (table.columns) |col| {
            if (col.col_type == .unknown and col.name.len == 0) continue;
            if (isSensitiveAgentColumn(col.name) and !std.mem.eql(u8, col.name, pk)) continue;
            const base = zigScalarColumnType(col.col_type);
            const field = try zigFieldName(allocator, col.name);
            defer allocator.free(field);
            if (col.nullable or col.has_default or col.is_primary_key) {
                try buf.print(allocator, "        {s}: ?{s} = null,\n", .{ field, base });
            } else if (tenant_column.len > 0 and std.mem.eql(u8, col.name, tenant_column) and col.col_type == .int) {
                try buf.print(allocator, "        {s}: {s} = 0,\n", .{ field, base });
            } else if (isScaffoldTimestampColumn(col.name) and col.col_type == .int) {
                try buf.print(allocator, "        {s}: {s} = 0,\n", .{ field, base });
            } else {
                try buf.print(allocator, "        {s}: {s},\n", .{ field, base });
            }
        }
        try buf.appendSlice(allocator, "    };\n");
        try buf.print(allocator, "    fn public{s}(entity: model.{s}) {s}Public {{\n", .{ model_name, model_name, model_name });
        try buf.print(allocator, "        return .{{\n", .{});
        for (table.columns) |col| {
            if (col.col_type == .unknown and col.name.len == 0) continue;
            if (isSensitiveAgentColumn(col.name) and !std.mem.eql(u8, col.name, pk)) continue;
            const field = try zigFieldName(allocator, col.name);
            defer allocator.free(field);
            try buf.print(allocator, "            .{s} = entity.{s},\n", .{ field, field });
        }
        try buf.appendSlice(allocator, "        };\n    }\n\n");
    }

    for (tables) |table| {
        if (!(tenant_column.len > 0 and tableHasColumn(table, tenant_column))) continue;
        const effective_name = if (strip_prefix_len > 0 and strip_prefix_len < table.name.len)
            table.name[strip_prefix_len..]
        else
            table.name;
        const model_name = try toPascalCase(allocator, effective_name);
        defer allocator.free(model_name);
        const pk = pkColumnName(table);
        try buf.print(allocator, "    const {s}Write = struct {{\n", .{model_name});
        for (table.columns) |col| {
            if (col.col_type == .unknown and col.name.len == 0) continue;
            if (std.mem.eql(u8, col.name, tenant_column)) continue;
            if (isSensitiveAgentColumn(col.name) and !std.mem.eql(u8, col.name, pk)) continue;
            const base = zigScalarColumnType(col.col_type);
            const field = try zigFieldName(allocator, col.name);
            defer allocator.free(field);
            if (col.nullable or col.has_default or col.is_primary_key) {
                try buf.print(allocator, "        {s}: ?{s} = null,\n", .{ field, base });
            } else if (isScaffoldTimestampColumn(col.name) and col.col_type == .int) {
                try buf.print(allocator, "        {s}: {s} = 0,\n", .{ field, base });
            } else {
                try buf.print(allocator, "        {s}: {s},\n", .{ field, base });
            }
        }
        try buf.appendSlice(allocator, "    };\n\n");
    }

    for (tables) |table| {
        const effective_name = if (strip_prefix_len > 0 and strip_prefix_len < table.name.len)
            table.name[strip_prefix_len..]
        else
            table.name;
        const model_name = try toPascalCase(allocator, effective_name);
        defer allocator.free(model_name);
        const pl_sfx2 = listHandlerSuffix(model_name, tables.len);
        const has_tenant2 = tenant_column.len > 0 and tableHasColumn(table, tenant_column);
        const has_owner2 = with_auth and tableHasOwnerUserId(table, tenant_column);
        const user_id_optional = userIdFieldOptional(table);
        const bind_fn = if (json_style == .camel) "bindJsonLoose" else "bindJson";
        const hide_secrets = tableHasSecretHttp(table);

        // list — GET .../list
        try buf.print(allocator, "    fn list{s}{s}(ctx: *http.Context, self: *State) !void {{\n", .{ model_name, pl_sfx2 });
        if (has_tenant2) try buf.appendSlice(allocator, "        const tenant_id = (try requireTenant(ctx)) orelse return;\n");
        if (has_owner2) {
            try buf.appendSlice(allocator, "        const caller_id = (try requireCaller(ctx)) orelse return;\n");
            try buf.appendSlice(allocator, "        const admin = http.permissionMatchesWith(ctx, \"system:admin\", .{ .mode = .rbac });\n");
        }
        try buf.appendSlice(allocator, "        const page = ctx.queryInt(usize, \"pageNo\", 1);\n");
        try buf.appendSlice(allocator, "        var size = ctx.queryInt(usize, \"pageSize\", 10);\n");
        try buf.appendSlice(allocator, "        if (size == 0) size = 10;\n");
        try buf.appendSlice(allocator, "        size = @min(size, 100);\n");
        // `list` returns an owned `PageResult` whose arena rides on the
        // *client* allocator, not the per-request arena — free it after the
        // response is written, or every request leaks the whole page for the
        // process lifetime. The backend allocator is the arena's own backing
        // allocator, so this is the one correct argument; `ctx.allocator` would
        // be silently ignored and the page would leak.
        //
        // (`PageResult.deinitArena()` is the allocator-free form, but it is
        // newer than the version scaffolded projects pin, so emit `deinit`.)
        if (has_owner2 and has_tenant2) {
            try buf.print(allocator, "        var result = if (admin) try self.service.list{s}{s}ByTenant(page, size, tenant_id) else try self.service.list{s}{s}ByTenantAndUser(page, size, tenant_id, caller_id);\n", .{ model_name, pl_sfx2, model_name, pl_sfx2 });
        } else if (has_owner2) {
            try buf.print(allocator, "        var result = if (admin) try self.service.list{s}{s}(page, size) else try self.service.list{s}{s}ByUser(page, size, caller_id);\n", .{ model_name, pl_sfx2, model_name, pl_sfx2 });
        } else if (has_tenant2) {
            try buf.print(allocator, "        var result = try self.service.list{s}{s}ByTenant(page, size, tenant_id);\n", .{ model_name, pl_sfx2 });
        } else {
            try buf.print(allocator, "        var result = try self.service.list{s}{s}(page, size);\n", .{ model_name, pl_sfx2 });
        }
        try buf.appendSlice(allocator, "        defer result.deinit(self.service.persistence.backend.allocator);\n");
        if (hide_secrets) {
            try buf.print(allocator, "        const public_items = try ctx.allocator.alloc({s}Public, result.items.len);\n", .{model_name});
            try buf.appendSlice(allocator, "        defer ctx.allocator.free(public_items);\n");
            try buf.print(allocator, "        for (result.items, 0..) |row, idx| public_items[idx] = public{s}(row);\n", .{model_name});
            try buf.appendSlice(allocator, "        try R.wrapList(ctx, .{ .items = public_items, .total = result.total });\n");
        } else {
            try buf.appendSlice(allocator, "        try R.wrapList(ctx, result);\n");
        }
        try buf.appendSlice(allocator, "    }\n\n");

        // get — GET .../get?id=
        try buf.print(allocator, "    fn get{s}(ctx: *http.Context, self: *State) !void {{\n", .{model_name});
        if (has_tenant2) try buf.appendSlice(allocator, "        const tenant_id = (try requireTenant(ctx)) orelse return;\n");
        if (has_owner2) {
            try buf.appendSlice(allocator, "        const caller_id = (try requireCaller(ctx)) orelse return;\n");
            try buf.appendSlice(allocator, "        const admin = http.permissionMatchesWith(ctx, \"system:admin\", .{ .mode = .rbac });\n");
        }
        try emitPkLookup(&buf, allocator, table);
        if (has_tenant2) {
            try buf.print(allocator, "        if (try self.service.get{s}ByTenant(id, tenant_id)) |entity| {{\n", .{model_name});
        } else {
            try buf.print(allocator, "        if (try self.service.get{s}(id)) |entity| {{\n", .{model_name});
        }
        // `findById` scans from the client allocator; freeing with
        // `ctx.allocator` would be a no-op under the request arena.
        try buf.print(allocator, "            defer sqlx.freeScanned(self.service.persistence.backend.allocator, model.{s}, entity);\n", .{model_name});
        if (has_owner2) {
            if (user_id_optional) {
                try buf.appendSlice(allocator, "            if (!admin and (entity.user_id == null or entity.user_id.? != caller_id)) {\n");
            } else {
                try buf.appendSlice(allocator, "            if (!admin and entity.user_id != caller_id) {\n");
            }
            try buf.appendSlice(allocator, "                try R.wrapErr(ctx, .not_found, \"not found\");\n");
            try buf.appendSlice(allocator, "                return;\n");
            try buf.appendSlice(allocator, "            }\n");
        }
        if (hide_secrets) {
            try buf.print(allocator, "            try R.wrapOk(ctx, public{s}(entity));\n", .{model_name});
        } else {
            try buf.appendSlice(allocator, "            try R.wrapOk(ctx, entity);\n");
        }
        try buf.appendSlice(allocator, "        } else {\n");
        try buf.appendSlice(allocator, "            try R.wrapErr(ctx, .not_found, \"not found\");\n");
        try buf.appendSlice(allocator, "        }\n");
        try buf.appendSlice(allocator, "    }\n\n");

        // create
        try buf.print(allocator, "    fn create{s}(ctx: *http.Context, self: *State) !void {{\n", .{model_name});
        if (has_tenant2) try buf.appendSlice(allocator, "        const tenant_id = (try requireTenant(ctx)) orelse return;\n");
        if (has_owner2) {
            try buf.appendSlice(allocator, "        const caller_id = (try requireCaller(ctx)) orelse return;\n");
            try buf.appendSlice(allocator, "        const admin = http.permissionMatchesWith(ctx, \"system:admin\", .{ .mode = .rbac });\n");
        }
        if (has_tenant2 or hide_secrets) {
            const bind_ty = if (has_tenant2) "Write" else "Public";
            try buf.print(allocator, "        const incoming = ctx.{s}({s}{s}) catch |err| {{\n", .{ bind_fn, model_name, bind_ty });
            try buf.appendSlice(allocator, "            if (err == error.OutOfMemory) return err;\n            try R.wrapErr(ctx, .validation_failed, \"invalid body\");\n            return;\n        };\n");
            try buf.print(allocator, "        defer sqlx.freeScanned(ctx.allocator, {s}{s}, incoming);\n", .{ model_name, bind_ty });
            try buf.print(allocator, "        {s} entity = model.{s}{{\n", .{ if (has_owner2) "var" else "const", model_name });
            for (table.columns) |col| {
                if (col.col_type == .unknown and col.name.len == 0) continue;
                const field = try zigFieldName(allocator, col.name);
                defer allocator.free(field);
                const omit_from_bind = (has_tenant2 and std.mem.eql(u8, col.name, tenant_column)) or
                    (isSensitiveAgentColumn(col.name) and !col.is_primary_key);
                if (omit_from_bind) {
                    if (col.nullable or col.has_default or col.is_primary_key) {
                        try buf.print(allocator, "            .{s} = null,\n", .{field});
                    } else if (col.col_type == .string or col.col_type == .datetime or col.col_type == .unknown) {
                        try buf.print(allocator, "            .{s} = \"\",\n", .{field});
                    } else if (col.col_type == .bool) {
                        try buf.print(allocator, "            .{s} = false,\n", .{field});
                    } else {
                        try buf.print(allocator, "            .{s} = 0,\n", .{field});
                    }
                } else {
                    try buf.print(allocator, "            .{s} = incoming.{s},\n", .{ field, field });
                }
            }
            try buf.appendSlice(allocator, "        };\n");
        } else {
            try buf.print(allocator, "        {s} entity = ctx.{s}(model.{s}) catch |err| {{\n", .{ if (has_owner2) "var" else "const", bind_fn, model_name });
            try buf.appendSlice(allocator, "            if (err == error.OutOfMemory) return err;\n            try R.wrapErr(ctx, .validation_failed, \"invalid body\");\n            return;\n        };\n");
            // `bindJson` deep-copies every string field out of `ctx.allocator`, so
            // that is the allocator to free with (unlike `get`/`list`, whose rows
            // come from the client). `insert` hands back a copy of `entity` that
            // aliases those same slices, so `entity` is freed once here — freeing
            // `created` too would be a double free.
            try buf.print(allocator, "        defer sqlx.freeScanned(ctx.allocator, model.{s}, entity);\n", .{model_name});
        }
        if (has_owner2) {
            try buf.appendSlice(allocator, "        if (!admin) entity.user_id = caller_id;\n");
        }
        try buf.print(allocator, "        self.service.validate{s}(entity) catch {{\n", .{model_name});
        try buf.appendSlice(allocator, "            try R.wrapErr(ctx, .validation_failed, \"validation failed\");\n            return;\n        };\n");
        // The body's tenant column is deliberately replaced by the caller's
        // tenant inside `create…ByTenant`; the handler must not try to police it.
        if (has_tenant2) {
            try buf.print(allocator, "        const created = try self.service.create{s}ByTenant(tenant_id, entity);\n", .{model_name});
        } else {
            try buf.print(allocator, "        const created = try self.service.create{s}(entity);\n", .{model_name});
        }
        if (hide_secrets) {
            try buf.print(allocator, "        try R.wrapOk(ctx, public{s}(created));\n", .{model_name});
        } else {
            try buf.appendSlice(allocator, "        try R.wrapOk(ctx, created);\n");
        }
        try buf.appendSlice(allocator, "    }\n\n");

        // update
        try buf.print(allocator, "    fn update{s}(ctx: *http.Context, self: *State) !void {{\n", .{model_name});
        if (has_tenant2) try buf.appendSlice(allocator, "        const tenant_id = (try requireTenant(ctx)) orelse return;\n");
        if (has_owner2) {
            try buf.appendSlice(allocator, "        const caller_id = (try requireCaller(ctx)) orelse return;\n");
            try buf.appendSlice(allocator, "        const admin = http.permissionMatchesWith(ctx, \"system:admin\", .{ .mode = .rbac });\n");
        }
        if (has_tenant2 or hide_secrets) {
            const bind_ty = if (has_tenant2) "Write" else "Public";
            const pk_field = try zigFieldName(allocator, pkColumnName(table));
            defer allocator.free(pk_field);
            try buf.print(allocator, "        const incoming = ctx.{s}({s}{s}) catch |err| {{\n", .{ bind_fn, model_name, bind_ty });
            try buf.appendSlice(allocator, "            if (err == error.OutOfMemory) return err;\n            try R.wrapErr(ctx, .validation_failed, \"invalid body\");\n            return;\n        };\n");
            try buf.print(allocator, "        defer sqlx.freeScanned(ctx.allocator, {s}{s}, incoming);\n", .{ model_name, bind_ty });
            try buf.print(allocator, "        const id = incoming.{s} orelse {{\n            try R.wrapErr(ctx, .validation_failed, \"invalid body\");\n            return;\n        }};\n", .{pk_field});
            if (has_tenant2) {
                try buf.print(allocator, "        const row = (try self.service.get{s}ByTenant(id, tenant_id)) orelse {{\n            try R.wrapErr(ctx, .not_found, \"not found\");\n            return;\n        }};\n", .{model_name});
            } else {
                try buf.print(allocator, "        const row = (try self.service.get{s}(id)) orelse {{\n            try R.wrapErr(ctx, .not_found, \"not found\");\n            return;\n        }};\n", .{model_name});
            }
            try buf.print(allocator, "        defer sqlx.freeScanned(self.service.persistence.backend.allocator, model.{s}, row);\n", .{model_name});
            if (has_owner2) {
                if (user_id_optional) {
                    try buf.appendSlice(allocator, "        if (!admin and (row.user_id == null or row.user_id.? != caller_id)) {\n            try R.wrapErr(ctx, .not_found, \"not found\");\n            return;\n        }\n");
                } else {
                    try buf.appendSlice(allocator, "        if (!admin and row.user_id != caller_id) {\n            try R.wrapErr(ctx, .not_found, \"not found\");\n            return;\n        }\n");
                }
            }
            try buf.appendSlice(allocator, "        var entity = row;\n");
            for (table.columns) |col| {
                if (col.col_type == .unknown and col.name.len == 0) continue;
                if (has_tenant2 and std.mem.eql(u8, col.name, tenant_column)) continue;
                if (isSensitiveAgentColumn(col.name) and !col.is_primary_key) continue;
                const field = try zigFieldName(allocator, col.name);
                defer allocator.free(field);
                try buf.print(allocator, "        entity.{s} = incoming.{s};\n", .{ field, field });
            }
        } else {
            try buf.print(allocator, "        {s} entity = ctx.{s}(model.{s}) catch |err| {{\n", .{ if (has_owner2) "var" else "const", bind_fn, model_name });
            try buf.appendSlice(allocator, "            if (err == error.OutOfMemory) return err;\n            try R.wrapErr(ctx, .validation_failed, \"invalid body\");\n            return;\n        };\n");
            try buf.print(allocator, "        defer sqlx.freeScanned(ctx.allocator, model.{s}, entity);\n", .{model_name});
            if (has_owner2) {
                const pk_field = try zigFieldName(allocator, pkColumnName(table));
                defer allocator.free(pk_field);
                try buf.print(allocator, "        const id = entity.{s} orelse {{\n            try R.wrapErr(ctx, .validation_failed, \"invalid body\");\n            return;\n        }};\n", .{pk_field});
                if (has_tenant2) {
                    try buf.print(allocator, "        const row = (try self.service.get{s}ByTenant(id, tenant_id)) orelse {{\n            try R.wrapErr(ctx, .not_found, \"not found\");\n            return;\n        }};\n", .{model_name});
                } else {
                    try buf.print(allocator, "        const row = (try self.service.get{s}(id)) orelse {{\n            try R.wrapErr(ctx, .not_found, \"not found\");\n            return;\n        }};\n", .{model_name});
                }
                try buf.print(allocator, "        defer sqlx.freeScanned(self.service.persistence.backend.allocator, model.{s}, row);\n", .{model_name});
                if (user_id_optional) {
                    try buf.appendSlice(allocator, "        if (!admin and (row.user_id == null or row.user_id.? != caller_id)) {\n            try R.wrapErr(ctx, .not_found, \"not found\");\n            return;\n        }\n");
                } else {
                    try buf.appendSlice(allocator, "        if (!admin and row.user_id != caller_id) {\n            try R.wrapErr(ctx, .not_found, \"not found\");\n            return;\n        }\n");
                }
            }
        }
        if (has_owner2) {
            try buf.appendSlice(allocator, "        if (!admin) entity.user_id = caller_id;\n");
        }
        try buf.print(allocator, "        self.service.validate{s}(entity) catch {{\n", .{model_name});
        try buf.appendSlice(allocator, "            try R.wrapErr(ctx, .validation_failed, \"validation failed\");\n            return;\n        };\n");
        if (has_tenant2) {
            // `update…ByTenant` reports the rows it rewrote, and `0` is the
            // whole point of the tenant predicate: the row exists but is not
            // this caller's. Reporting success there would hand the client a
            // 200 for a write that never happened, so 0 becomes not-found —
            // the same answer `get` gives for another tenant's row.
            try buf.print(allocator, "        const rows = try self.service.update{s}ByTenant(tenant_id, entity);\n", .{model_name});
            try buf.appendSlice(allocator, "        if (rows == 0) {\n            try R.wrapErr(ctx, .not_found, \"not found\");\n            return;\n        }\n");
        } else {
            try buf.print(allocator, "        try self.service.update{s}(entity);\n", .{model_name});
        }
        try buf.appendSlice(allocator, "        try R.wrapSuccess(ctx);\n");
        try buf.appendSlice(allocator, "    }\n\n");

        // delete
        try buf.print(allocator, "    fn delete{s}(ctx: *http.Context, self: *State) !void {{\n", .{model_name});
        if (has_tenant2) try buf.appendSlice(allocator, "        const tenant_id = (try requireTenant(ctx)) orelse return;\n");
        if (has_owner2) {
            try buf.appendSlice(allocator, "        const caller_id = (try requireCaller(ctx)) orelse return;\n");
            try buf.appendSlice(allocator, "        const admin = http.permissionMatchesWith(ctx, \"system:admin\", .{ .mode = .rbac });\n");
        }
        try emitPkLookup(&buf, allocator, table);
        if (has_owner2) {
            if (has_tenant2) {
                try buf.print(allocator, "        const row = (try self.service.get{s}ByTenant(id, tenant_id)) orelse {{\n            try R.wrapErr(ctx, .not_found, \"not found\");\n            return;\n        }};\n", .{model_name});
            } else {
                try buf.print(allocator, "        const row = (try self.service.get{s}(id)) orelse {{\n            try R.wrapErr(ctx, .not_found, \"not found\");\n            return;\n        }};\n", .{model_name});
            }
            try buf.print(allocator, "        defer sqlx.freeScanned(self.service.persistence.backend.allocator, model.{s}, row);\n", .{model_name});
            if (user_id_optional) {
                try buf.appendSlice(allocator, "        if (!admin and (row.user_id == null or row.user_id.? != caller_id)) {\n            try R.wrapErr(ctx, .not_found, \"not found\");\n            return;\n        }\n");
            } else {
                try buf.appendSlice(allocator, "        if (!admin and row.user_id != caller_id) {\n            try R.wrapErr(ctx, .not_found, \"not found\");\n            return;\n        }\n");
            }
        }
        if (has_tenant2) {
            // Same as update: 0 rows deleted means the id did not name a row of
            // this caller's tenant (or no row at all) — that is a 404, never a
            // success.
            try buf.print(allocator, "        const rows = try self.service.delete{s}ByTenant(tenant_id, id);\n", .{model_name});
            try buf.appendSlice(allocator, "        if (rows == 0) {\n            try R.wrapErr(ctx, .not_found, \"not found\");\n            return;\n        }\n");
        } else {
            try buf.print(allocator, "        try self.service.delete{s}(id);\n", .{model_name});
        }
        try buf.appendSlice(allocator, "        try R.wrapSuccess(ctx);\n");
        try buf.appendSlice(allocator, "    }\n\n");
    }

    if (any_tenant) {
        try buf.appendSlice(allocator,
            \\    /// The caller's tenant: the `tenant_id` attr the JWT catalog
            \\    /// middleware writes from the token's `aud` claim (`ctx.tenantId()`),
            \\    /// never a query parameter or a body field — a client controls both.
            \\    ///
            \\    /// A missing or non-numeric tenant is a rejection, not a fallback:
            \\    /// none of the handlers above has an unscoped call to fall back to.
            \\    fn requireTenant(ctx: *http.Context) !?i64 {
            \\        const raw = ctx.tenantId() orelse {
            \\            try R.wrapErr(ctx, .unauthorized, "tenant required");
            \\            return null;
            \\        };
            \\        const tid = std.fmt.parseInt(i64, raw, 10) catch {
            \\            try R.wrapErr(ctx, .unauthorized, "tenant required");
            \\            return null;
            \\        };
            \\        if (tid <= 0) {
            \\            try R.wrapErr(ctx, .unauthorized, "tenant required");
            \\            return null;
            \\        }
            \\        return tid;
            \\    }
            \\
            \\
        );
    }

    if (any_owner) {
        try buf.appendSlice(allocator,
            \\    /// The caller's user id from the JWT `sub` attr. Non-admin CRUD on a
            \\    /// table with `user_id` is limited to this identity.
            \\    fn requireCaller(ctx: *http.Context) !?i64 {
            \\        const uid = ctx.userIdInt(i64) orelse {
            \\            try R.wrapErr(ctx, .unauthorized, "user required");
            \\            return null;
            \\        };
            \\        return uid;
            \\    }
            \\
            \\
        );
    }

    try appendFooter(&buf, allocator, orm_tpl.sqlx_api_footer);
    return buf.toOwnedSlice(allocator);
}
fn generateModuleZig(allocator: std.mem.Allocator, module_name: []const u8, dependencies: []const u8) ![]const u8 {
    const pascal = try toPascalCase(allocator, module_name);
    defer allocator.free(pascal);
    const template = orm_tpl.sqlx_module_zig;
    // Replace <<MODULE_NAME>> and <<PASCAL_MODULE>> first
    const s1 = try orm_tpl.expandOrm(allocator, template, module_name, pascal);
    defer allocator.free(s1);
    // Then replace <<DEPS>> with actual dependencies
    return replaceAllStr(allocator, s1, "<<DEPS>>", dependencies);
}

fn replaceAllStr(allocator: std.mem.Allocator, haystack: []const u8, needle: []const u8, replacement: []const u8) ![]const u8 {
    if (needle.len == 0) return allocator.dupe(u8, haystack);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < haystack.len) {
        if (i + needle.len <= haystack.len and std.mem.eql(u8, haystack[i..][0..needle.len], needle)) {
            try out.appendSlice(allocator, replacement);
            i += needle.len;
        } else {
            try out.append(allocator, haystack[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Replace all occurrences of a single character with another.
fn replaceChar(allocator: std.mem.Allocator, s: []const u8, from: u8, to: u8) ![]const u8 {
    const result = try allocator.alloc(u8, s.len);
    @memcpy(result, s);
    for (result) |*c| {
        if (c.* == from) c.* = to;
    }
    return result;
}

/// Generate AI context index file (_ai.zig) for a module.
/// Provides machine-readable metadata: dependencies, tables, API surface, extension points.
fn writeModuleFiles(io: std.Io, allocator: std.mem.Allocator, out_dir: []const u8, module_name: []const u8, tables: []const TableDef, opts: GenOptions, strip_prefix_len: usize) !void {
    if (!isSafeModulePath(module_name)) return error.InvalidModulePath;
    const module_dir = try allocator.print("{s}/{s}", .{ out_dir, module_name });
    defer allocator.free(module_dir);
    try ensureDirGen(io, module_dir, opts);

    const model_code = try generateModuleModel(allocator, module_name, tables, strip_prefix_len, opts.json_style, opts.tenant_column);
    defer allocator.free(model_code);
    const model_path = try allocator.print("{s}/model.zig", .{module_dir});
    defer allocator.free(model_path);
    try safeWrite(io, allocator, model_path, model_code, opts);

    const persistence_code = try generateModulePersistence(allocator, module_name, tables, strip_prefix_len);
    defer allocator.free(persistence_code);
    const persistence_path = try allocator.print("{s}/persistence.zig", .{module_dir});
    defer allocator.free(persistence_path);
    try safeWrite(io, allocator, persistence_path, persistence_code, opts);

    if (!opts.data_only) {
        const service_code = try generateModuleService(allocator, module_name, tables, strip_prefix_len, opts.enable_events, opts.with_transactions, opts.tenant_column);
        defer allocator.free(service_code);
        const service_path = try allocator.print("{s}/service.zig", .{module_dir});
        defer allocator.free(service_path);
        try safeWrite(io, allocator, service_path, service_code, opts);

        const api_code = try generateModuleApi(allocator, module_name, tables, strip_prefix_len, opts.tenant_column, opts.with_auth, opts.json_style);
        defer allocator.free(api_code);
        const api_path = try allocator.print("{s}/api.zig", .{module_dir});
        defer allocator.free(api_path);
        try safeWrite(io, allocator, api_path, api_code, opts);

        // Runnable module test next to api.zig. It reaches the generated surface
        // through two different names — the module's (`…Persistence`, `…Api`)
        // and its model's (`model.Product`, `createProduct`) — so it fits a
        // module with exactly one table, and the emitter passes the model name
        // separately (see `orm_tpl.expandOrmTest`).
        if (tables.len == 1) {
            const pascal_module = try toPascalCase(allocator, module_name);
            defer allocator.free(pascal_module);
            const single = tables[0];
            const effective_table = if (strip_prefix_len > 0 and strip_prefix_len < single.name.len)
                single.name[strip_prefix_len..]
            else
                single.name;
            const model_name = try toPascalCase(allocator, effective_table);
            defer allocator.free(model_name);
            // A tenant table gets one more test: the only executable proof that
            // the handlers do not reach the unscoped repository names (which the
            // model's `sql_tenant_column` turns into compile errors, so the
            // template cannot silently regress into them).
            const tenant_column = if (opts.tenant_column.len > 0 and tableHasColumn(single, opts.tenant_column)) opts.tenant_column else "";
            const tpl = if (tenant_column.len > 0)
                try std.mem.concat(allocator, u8, &.{ orm_tpl.sqlx_test, orm_tpl.sqlx_test_tenant })
            else
                try allocator.dupe(u8, orm_tpl.sqlx_test);
            defer allocator.free(tpl);
            const named = try orm_tpl.expandOrmTest(allocator, tpl, module_name, pascal_module, model_name);
            defer allocator.free(named);
            // `<<POST_DISPATCH>>` is the tail of the one dispatch call in the
            // base test: the unscoped form expands to the original bytes, and a
            // tenant-scoped module names its identity attrs there instead,
            // because every tenant handler rejects a request without one.
            const has_owner_test = opts.with_auth and tableHasOwnerUserId(single, if (tenant_column.len > 0) tenant_column else "");
            const post_dispatch = try generatedPostDispatch(allocator, tenant_column.len > 0, has_owner_test);
            defer allocator.free(post_dispatch);
            const identity_attrs = generatedIdentityAttrs(tenant_column.len > 0, has_owner_test);
            const keys = [_][]const u8{ "<<POST_DISPATCH>>", "<<TENANT_COLUMN>>", "<<IDENTITY_ATTRS>>" };
            const vals = [_][]const u8{
                post_dispatch,
                tenant_column,
                identity_attrs,
            };
            const test_code = try orm_tpl.expandTemplate(allocator, named, &keys, &vals);
            defer allocator.free(test_code);
            const test_path = try allocator.print("{s}/test.zig", .{module_dir});
            defer allocator.free(test_path);
            try safeWrite(io, allocator, test_path, test_code, opts);
        }

        const dependencies_str = try inferModuleDependencies(allocator, tables, module_name, strip_prefix_len);
        defer allocator.free(dependencies_str);

        const module_code = try generateModuleZig(allocator, module_name, dependencies_str);
        defer allocator.free(module_code);
        const module_path = try allocator.print("{s}/module.zig", .{module_dir});
        defer allocator.free(module_path);
        try safeWrite(io, allocator, module_path, module_code, opts);
    }

    std.log.info("Generated module '{s}' at {s}/ with {d} table(s)", .{ module_name, module_dir, tables.len });
}

/// JSON body for `test_api.sh` POST /create. Must satisfy generated `validate`
/// (non-empty strings, email `@`) and required columns; a hardcoded `name`
/// field 422s on tables that do not have one.
fn testApiCreateBody(allocator: std.mem.Allocator, table: TableDef, tenant_column: []const u8, fallback_name: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.append(allocator, '{');
    var first = true;
    for (table.columns) |col| {
        const is_tenant = tenant_column.len > 0 and std.mem.eql(u8, col.name, tenant_column);
        if (col.is_primary_key and !is_tenant) continue;
        if (!first) try buf.append(allocator, ',');
        first = false;
        try buf.append(allocator, '"');
        try buf.appendSlice(allocator, col.name);
        try buf.appendSlice(allocator, "\":");
        switch (col.col_type) {
            .int => try buf.appendSlice(allocator, "1"),
            .float => try buf.appendSlice(allocator, "1"),
            .bool => try buf.appendSlice(allocator, "true"),
            .string, .datetime, .unknown => {
                try buf.append(allocator, '"');
                if (std.mem.indexOf(u8, col.name, "email") != null or std.mem.indexOf(u8, col.name, "mail") != null) {
                    try buf.appendSlice(allocator, "zmodu@example.com");
                } else if (std.mem.eql(u8, col.name, "name")) {
                    try buf.appendSlice(allocator, "test_");
                    try buf.appendSlice(allocator, fallback_name);
                } else {
                    try buf.appendSlice(allocator, "zmodu");
                }
                try buf.append(allocator, '"');
            },
        }
    }
    if (first) {
        // PK-only tables have nothing to POST; inventing tenant_id 422s or writes a
        // column the table does not have.
    }
    try buf.append(allocator, '}');
    return buf.toOwnedSlice(allocator);
}

fn moduleHasTable(tables: []const TableDef, name: []const u8) bool {
    for (tables) |table| {
        if (std.mem.eql(u8, table.name, name)) return true;
    }
    return false;
}

fn generateZentSchema(allocator: std.mem.Allocator, module_name: []const u8, tables: []const TableDef) ![]const u8 {
    var buf: std.ArrayList(u8) = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);

    const pascal_mod = try toPascalCase(allocator, module_name);
    defer allocator.free(pascal_mod);
    const header = try orm_tpl.expandOrm(allocator, orm_tpl.zent_schema_header, module_name, pascal_mod);
    defer allocator.free(header);
    try buf.appendSlice(allocator, header);
    try buf.appendSlice(allocator, orm_tpl.zent_schema_imports);
    var any_fk = false;
    fk_scan: for (tables) |table| {
        for (table.foreign_keys) |fk| {
            // Auto-group splits users/orders into separate modules. An edge to
            // a schema that is not in this file does not compile.
            if (moduleHasTable(tables, fk.ref_table)) {
                any_fk = true;
                break :fk_scan;
            }
        }
    }
    // Unused-import warnings fire when a schema has no edges, so emit the
    // alias only when this module actually declares FK edges.
    if (any_fk) try buf.appendSlice(allocator, "const edge = zent.core.edge;\n");

    // Generate schema for each table
    for (tables) |table| {
        const schema_name = try toPascalCase(allocator, table.name);
        defer allocator.free(schema_name);

        // Check if table has created_at or updated_at for TimeMixin
        var has_time_fields = false;
        for (table.columns) |col| {
            if (std.mem.eql(u8, col.name, "created_at") or
                std.mem.eql(u8, col.name, "updated_at"))
            {
                has_time_fields = true;
                break;
            }
        }

        try buf.print(allocator, "pub const {s} = Schema(\"{s}\", .{{", .{ schema_name, schema_name });
        try buf.appendSlice(allocator, "\n    .fields = &.{\n");

        for (table.columns) |col| {
            if (col.col_type == .unknown and col.name.len == 0) continue;
            // TimeMixin already contributes created_at/updated_at. Emitting
            // them again makes the generated schema fail to compile.
            if (has_time_fields and (std.mem.eql(u8, col.name, "created_at") or std.mem.eql(u8, col.name, "updated_at"))) continue;
            const col_name = col.name;
            const is_pk = col.is_primary_key;

            // Build field definition with chain methods
            var field_buf: std.ArrayList(u8) = std.ArrayList(u8).empty;
            defer field_buf.deinit(allocator);

            // Field constructor
            const constructor = switch (col.col_type) {
                .int => "Int",
                .string => "String",
                .bool => "Bool",
                .float => "Float",
                .datetime => "Time",
                .unknown => "String",
            };
            try field_buf.print(allocator, "        field.{s}(\"{s}\")", .{ constructor, col_name });

            // Chain modifiers
            if (is_pk) {
                try field_buf.appendSlice(allocator, ".Unique()");
            } else if (col.is_unique) {
                try field_buf.appendSlice(allocator, ".Unique()");
            }

            // zent fields are NOT NULL (required) by default — only nullable
            // columns opt out via .Optional(). (No `.Required()` in zent ≥0.13.)
            if (col.nullable and !is_pk) {
                try field_buf.appendSlice(allocator, ".Optional()");
            }

            if (col.has_default) {
                // Parser only keeps has_default (no literal); emit a
                // type-correct zero default so generated DDL stays valid on
                // PG/MySQL (a string "" default on Int is invalid there).
                const dflt = switch (col.col_type) {
                    .int => ".Default(0)",
                    .float => ".Default(0.0)",
                    .bool => ".Default(false)",
                    else => ".Default(\"\")",
                };
                try field_buf.appendSlice(allocator, dflt);
            }

            try field_buf.appendSlice(allocator, ",\n");
            try buf.appendSlice(allocator, field_buf.items);
        }

        try buf.appendSlice(allocator, "    },\n");

        if (has_time_fields) {
            try buf.appendSlice(allocator, "    .mixins = &.{zent.core.mixin.TimeMixin},\n");
        }

        // Foreign keys → zent edges (M2O on this table): each REFERENCES
        // becomes an explicit `.Field(fk_column)` edge so the graph, eager
        // loading and predicates light up without hand-editing the schema.
        // Edge names use the FK column with the `_id` suffix stripped.
        var local_fks: usize = 0;
        for (table.foreign_keys) |fk| {
            if (moduleHasTable(tables, fk.ref_table)) local_fks += 1;
        }
        if (local_fks > 0) {
            try buf.appendSlice(allocator, "    .edges = &.{\n");
            for (table.foreign_keys) |fk| {
                if (!moduleHasTable(tables, fk.ref_table)) continue;
                const ref_pascal = try toPascalCase(allocator, fk.ref_table);
                defer allocator.free(ref_pascal);
                var edge_name: []const u8 = fk.column_name;
                if (std.mem.endsWith(u8, fk.column_name, "_id")) edge_name = fk.column_name[0 .. fk.column_name.len - 3];
                try buf.print(allocator, "        edge.From(\"{s}\", {s}).Field(\"{s}\"),\n", .{ edge_name, ref_pascal, fk.column_name });
            }
            try buf.appendSlice(allocator, "    },\n");
        }

        try buf.appendSlice(allocator, "});\n\n");
    }

    return buf.toOwnedSlice(allocator);
}

fn generateZentClient(allocator: std.mem.Allocator, module_name: []const u8, tables: []const TableDef) ![]const u8 {
    var buf: std.ArrayList(u8) = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);

    const pascal_mod = try toPascalCase(allocator, module_name);
    defer allocator.free(pascal_mod);
    const head = try orm_tpl.expandOrm(allocator, orm_tpl.zent_client_header, module_name, pascal_mod);
    defer allocator.free(head);
    try buf.appendSlice(allocator, trimTrailingNewlines(head));

    for (tables, 0..tables.len) |table, idx| {
        const schema_name = try toPascalCase(allocator, table.name);
        defer allocator.free(schema_name);
        if (idx == tables.len - 1) {
            try buf.print(allocator, "schemas.{s}", .{schema_name});
        } else {
            try buf.print(allocator, "schemas.{s}, ", .{schema_name});
        }
    }

    try buf.appendSlice(allocator, orm_tpl.zent_client_footer);

    return buf.toOwnedSlice(allocator);
}

fn writeModuleFilesZent(io: std.Io, allocator: std.mem.Allocator, out_dir: []const u8, module_name: []const u8, tables: []const TableDef, opts: GenOptions) !void {
    if (!isSafeModulePath(module_name)) return error.InvalidModulePath;
    const module_dir = try allocator.print("{s}/{s}", .{ out_dir, module_name });
    defer allocator.free(module_dir);
    try ensureDirGen(io, module_dir, opts);

    // Generate schema.zig
    const schema_code = try generateZentSchema(allocator, module_name, tables);
    defer allocator.free(schema_code);
    const schema_path = try allocator.print("{s}/schema.zig", .{module_dir});
    defer allocator.free(schema_path);
    try safeWrite(io, allocator, schema_path, schema_code, opts);

    // Generate client.zig
    const client_code = try generateZentClient(allocator, module_name, tables);
    defer allocator.free(client_code);
    const client_path = try allocator.print("{s}/client.zig", .{module_dir});
    defer allocator.free(client_path);
    try safeWrite(io, allocator, client_path, client_code, opts);

    const pascal_mod = try toPascalCase(allocator, module_name);
    defer allocator.free(pascal_mod);
    const module_code = try orm_tpl.expandOrm(allocator, orm_tpl.zent_module_zig, module_name, pascal_mod);
    defer allocator.free(module_code);
    const module_path = try allocator.print("{s}/module.zig", .{module_dir});
    defer allocator.free(module_path);
    try safeWrite(io, allocator, module_path, module_code, opts);

    std.log.info("Generated zent module '{s}' at {s}/ with {d} table(s)", .{ module_name, module_dir, tables.len });
}

fn cmdGenerate(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len < 1) {
        std.log.err("Usage: zmodu generate <module|event|api|orm|migration|health|config> [options]", .{});
        return error.CliUsage;
    }

    const sub = args[0];
    if (std.mem.eql(u8, sub, "module")) {
        if (args.len >= 3 and std.mem.eql(u8, args[1], "--sql")) {
            try cmdOrm(io, allocator, args[1..]);
        } else if (args.len >= 2) {
            try cmdModule(io, allocator, args[1..]);
        } else {
            std.log.err("Usage: zmodu generate module <name> [--dry-run] [--force] | zmodu generate module --sql <file> [--out …] [--backend …] [--dry-run] [--force]", .{});
            return error.CliUsage;
        }
    } else if (std.mem.eql(u8, sub, "event")) {
        try cmdEvent(io, allocator, args[1..]);
    } else if (std.mem.eql(u8, sub, "api")) {
        try cmdApi(io, allocator, args[1..]);
    } else if (std.mem.eql(u8, sub, "orm")) {
        try cmdOrm(io, allocator, args[1..]);
    } else if (std.mem.eql(u8, sub, "migration")) {
        try cmdMigration(io, allocator, args[1..]);
    } else if (std.mem.eql(u8, sub, "health")) {
        try cmdHealth(io, allocator, args[1..]);
    } else if (std.mem.eql(u8, sub, "config")) {
        try cmdConfig(io, allocator, args[1..]);
    } else {
        std.log.err("Unknown generate target: {s}", .{sub});
        return error.CliUsage;
    }
}

fn cmdOrm(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    const cli = switch (parseOrmCli(args)) {
        .ok => |c| c,
        .err_unknown_flag => |flag| {
            std.log.err("Unknown orm option: {s}", .{flag});
            return error.CliUsage;
        },
        .err_missing_value => |flag| {
            std.log.err("Missing value after {s}.", .{flag});
            return error.CliUsage;
        },
    };

    if (cli.sql_path == null) {
        std.log.err("Usage: zmodu orm --sql <file> [--out <dir>] [--module <name>] [--backend sqlx|zent] [--dry-run] [--force]", .{});
        return error.CliUsage;
    }

    if (!std.mem.eql(u8, cli.backend, "sqlx") and !std.mem.eql(u8, cli.backend, "zent")) {
        std.log.err("Unknown backend: {s}. Supported: sqlx, zent", .{cli.backend});
        return error.CliUsage;
    }

    const sql_path = cli.sql_path.?;
    const out_dir = cli.out_dir;
    const forced_module = cli.forced_module;
    const backend = cli.backend;

    // `orm` writes paths relative to the current directory, which is the
    // project root — the same root `scaffold` records its keys against.
    var manifest = incremental.loadManifest(allocator, io, ".");
    defer incremental.freeManifest(allocator, &manifest);
    var written = WrittenFiles{};
    defer written.deinit(allocator);
    var opts = cli.opts;
    opts.manifest_root = ".";
    opts.manifest_files = &manifest;
    opts.written = &written;

    if (pathContainsDotDot(out_dir)) {
        std.log.err("--out must not contain '..': {s}", .{out_dir});
        return error.CliUsage;
    }
    if (forced_module) |m| {
        if (!isSafeModuleDirName(m)) {
            std.log.err("--module must be a single directory name (no '/', '\\', or '..'): {s}", .{m});
            return error.CliUsage;
        }
    }

    const sql_content = std.Io.Dir.cwd().readFileAlloc(io, sql_path, allocator, std.Io.Limit.limited(100 * 1024 * 1024)) catch |err| {
        std.log.err("Cannot read SQL file '{s}': {s}", .{ sql_path, @errorName(err) });
        return err;
    };
    defer allocator.free(sql_content);

    const sql_for_parse = stripUtf8BomAndTrimSql(sql_content);
    if (sql_for_parse.len == 0) {
        if (opts.dry_run) {
            std.log.warn("SQL file '{s}' is empty after stripping BOM/whitespace (--dry-run: nothing to preview).", .{sql_path});
            return;
        }
        std.log.err("SQL file '{s}' is empty (or only whitespace/BOM).", .{sql_path});
        return error.CliUsage;
    }

    var tables = parseSqlSchema(allocator, sql_for_parse) catch |err| {
        std.log.err("Failed to parse SQL in '{s}': {s}", .{ sql_path, @errorName(err) });
        return err;
    };
    defer freeTableDefs(allocator, tables);
    tables = try dropSystemScaffoldTables(allocator, tables);
    requireSinglePrimaryKey(tables) catch |err| {
        std.log.err("generated CRUD needs exactly one primary key column per table", .{});
        return err;
    };
    requireIntegerTenantColumn(tables, opts.tenant_column) catch |err| {
        std.log.err("generated tenant CRUD needs an integer tenant column", .{});
        return err;
    };
    requireConfiguredTenantColumn(tables, opts.tenant_column) catch |err| {
        if (!builtin.is_test) {
            std.log.err("table uses a different tenant column than --tenant-column; pass the matching --tenant-column", .{});
        }
        return err;
    };

    if (tables.len == 0) {
        if (opts.dry_run) {
            std.log.warn("No CREATE TABLE found in '{s}' (--dry-run: no writes; would fail without --dry-run).", .{sql_path});
            return;
        }
        std.log.err("No CREATE TABLE found in '{s}'. Add at least one table or check the file path.", .{sql_path});
        return error.CliUsage;
    }

    std.log.info("Parsed {d} table(s) from {s}", .{ tables.len, sql_path });

    if (forced_module) |mod_name| {
        // --module <name>: force all tables into a single module
        if (std.mem.eql(u8, backend, "zent")) {
            try writeModuleFilesZent(io, allocator, out_dir, mod_name, tables, opts);
        } else {
            try writeModuleFiles(io, allocator, out_dir, mod_name, tables, opts, 0);
        }
        std.log.info("All {d} table(s) placed in module '{s}'", .{ tables.len, mod_name });
        if (!opts.dry_run) saveGeneratedHashes(io, allocator, ".", &manifest, &written) catch |err| {
            std.log.warn("Could not save generated hashes: {}", .{err});
        };
        return;
    }

    // Auto-group: smart prefix detection + multi-module generation
    var module_map = try groupTablesByModule(allocator, tables);
    defer freeModuleMap(allocator, &module_map);
    if (std.mem.eql(u8, backend, "zent")) try mergeFkConnectedModules(allocator, &module_map);

    try ensureDirGen(io, out_dir, opts);

    const orm_prefix_len = commonTablePrefix(tables);

    var iter = module_map.iterator();
    var module_count: usize = 0;
    while (iter.next()) |entry| {
        if (std.mem.eql(u8, backend, "zent")) {
            try writeModuleFilesZent(io, allocator, out_dir, entry.key_ptr.*, entry.value_ptr.items, opts);
        } else {
            try writeModuleFiles(io, allocator, out_dir, entry.key_ptr.*, entry.value_ptr.items, opts, orm_prefix_len);
        }
        module_count += 1;
    }
    std.log.info("Auto-grouped {d} table(s) into {d} module(s)", .{ tables.len, module_count });
    if (!opts.dry_run) saveGeneratedHashes(io, allocator, ".", &manifest, &written) catch |err| {
        std.log.warn("Could not save generated hashes: {}", .{err});
    };
}

// ==== §6  Migration (Flyway-style), health, config & test ====

fn cmdLife(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len == 0) {
        std.log.info("usage: zmodu life <issue|release|sync|tree|fingerprint|evolve>", .{});
        return;
    }
    if (std.mem.eql(u8, args[0], "issue") or
        std.mem.eql(u8, args[0], "release") or
        std.mem.eql(u8, args[0], "sync"))
    {
        const code = life_mod.run(io, allocator, args);
        if (code != 0) std.process.exit(code);
        return;
    }
    if (std.mem.eql(u8, args[0], "tree")) {
        std.log.info("evolution tree (.life/tree/):", .{});
        var dir = std.Io.Dir.cwd().openDir(io, ".life/tree", .{ .iterate = true }) catch {
            std.log.info("  (no evolution tree yet)", .{});
            return;
        };
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind == .file) std.log.info("  {s}", .{entry.name});
        }
        return;
    }
    if (std.mem.eql(u8, args[0], "fingerprint")) {
        // Simple fingerprint: hash of .life/ tree entries + DNA modification time
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        // Hash the tree listing as a proxy for project state
        var dir = std.Io.Dir.cwd().openDir(io, ".life/tree", .{ .iterate = true }) catch {
            std.log.info("fingerprint: genesis-v0.1.0", .{});
            return;
        };
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            hasher.update(entry.name);
        }
        var digest: [32]u8 = undefined;
        hasher.final(&digest);
        std.log.info("fingerprint: {x}{x}{x}{x}{x}{x}{x}{x}", .{ digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7] });
        return;
    }
    if (std.mem.eql(u8, args[0], "evolve")) {
        const version = if (args.len > 1) args[1] else "v0.2.0";
        if (version.len > 0 and version[0] == '-') {
            if (!builtin.is_test) {
                std.log.err("Missing value after evolve. Usage: zmodu life evolve [version] [message]", .{});
            }
            return error.CliUsage;
        }
        if (args.len > 2 and args[2].len > 0 and args[2][0] == '-') {
            if (!builtin.is_test) {
                std.log.err("Missing value after evolve message. Usage: zmodu life evolve [version] [message]", .{});
            }
            return error.CliUsage;
        }
        if (!isSafeModuleDirName(version)) {
            std.log.err("Invalid version name (must be a single safe path segment): {s}", .{version});
            return error.CliUsage;
        }
        const msg = if (args.len > 2) args[2] else "evolution step";
        // Pre-existing defect: scaffold creates .life/tree, but a bare repo
        // running evolve first crashed on the missing directory — create it.
        try std.Io.Dir.cwd().createDirPath(io, ".life/tree");
        const tree_path = try allocator.print(".life/tree/{s}.md", .{version});
        defer allocator.free(tree_path);
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        try buf.print(allocator, "# {s} — {s}\n{s}\n", .{ version, msg, msg });
        try writeFile(io, tree_path, buf.items);
        // Update fingerprint file
        const fp_path = ".life/fingerprint.sha256";
        const fp_val = try allocator.print("{s}-{s}\n", .{ version, msg });
        defer allocator.free(fp_val);
        try writeFile(io, fp_path, fp_val);
        std.log.info("evolved: {s} → .life/tree/{s}.md", .{ msg, version });
        return;
    }
    std.log.info("usage: zmodu life <issue|release|sync|tree|fingerprint|evolve [version] [message]>", .{});
}

fn cmdPlugin(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    _ = io;
    _ = allocator;
    if (args.len == 0 or std.mem.eql(u8, args[0], "list")) {
        std.log.info("installed plugins:", .{});
        std.log.info("  wechat-pay (P0) — WeChat Pay SDK stub", .{});
        std.log.info("  aliyun-oss (P1) — Alibaba Cloud OSS stub", .{});
        std.log.info("  apns (P1) — Apple Push Notification stub", .{});
        std.log.info("", .{});
        std.log.info("usage: zmodu plugin stub --name <name> --methods a,b,c --priority P0|P1|P2", .{});
        return;
    }
    std.log.err("unknown plugin command: {s}", .{args[0]});
    return error.CliUsage;
}

fn cmdMigration(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len > 0 and (std.mem.eql(u8, args[0], "-h") or std.mem.eql(u8, args[0], "--help"))) {
        std.log.info("usage: zmodu migration <description> [--dir <dir>]", .{});
        return;
    }
    if (args.len == 0) {
        std.log.err("usage: zmodu migration <description> [--dir <dir>]", .{});
        return error.CliUsage;
    }

    var description: []const u8 = "";
    var dir: []const u8 = "src/migrations";

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--dir")) {
            if (i + 1 >= args.len or (args[i + 1].len > 0 and args[i + 1][0] == '-')) {
                if (!builtin.is_test) {
                    std.log.err("Missing value after --dir. Usage: zmodu migration <description> [--dir <dir>]", .{});
                }
                return error.CliUsage;
            }
            dir = args[i + 1];
            i += 1;
        } else if (args[i].len > 0 and args[i][0] == '-') {
            if (!builtin.is_test) std.log.err("Unknown option for `zmodu migration`: {s}", .{args[i]});
            return error.CliUsage;
        } else if (description.len == 0) {
            description = args[i];
        }
    }

    if (description.len == 0) {
        std.log.err("Migration description is required.", .{});
        return error.CliUsage;
    }

    if (pathContainsDotDot(dir)) {
        std.log.err("Migration directory must not contain '..': {s}", .{dir});
        return error.CliUsage;
    }
    std.Io.Dir.cwd().createDirPath(io, dir) catch |err| {
        std.log.err("Cannot create migration directory '{s}': {s}", .{ dir, @errorName(err) });
        return err;
    };

    const stamp = migrationStamp(wallClockSeconds());

    // Sanitize description for filename
    var safe_name = std.ArrayList(u8).empty;
    defer safe_name.deinit(allocator);
    for (description) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_') {
            try safe_name.append(allocator, c);
        } else {
            try safe_name.append(allocator, '_');
        }
    }

    const filename = try allocator.print("V{d:0>4}{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}__{s}.sql", .{
        stamp[0], stamp[1], stamp[2], stamp[3], stamp[4], stamp[5], safe_name.items,
    });
    defer allocator.free(filename);

    const filepath = try std.fs.path.join(allocator, &.{ dir, filename });
    defer allocator.free(filepath);

    const content = try allocator.print(
        \\-- version: {d:0>4}{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}
        \\-- description: {s}
        \\-- rollback: (define rollback SQL)
        \\
        \\-- TODO: write migration SQL here
        \\
    , .{ stamp[0], stamp[1], stamp[2], stamp[3], stamp[4], stamp[5], description });
    defer allocator.free(content);

    // Exclusive create prevents TOCTOU race and never overwrites migration files
    const file = std.Io.Dir.cwd().createFile(io, filepath, .{ .exclusive = true }) catch |err| {
        if (err == error.PathAlreadyExists) {
            std.log.err("Migration file already exists: {s}", .{filepath});
            return error.RefuseOverwrite;
        }
        return err;
    };
    defer file.close(io);
    try file.writeStreamingAll(io, content);

    std.log.info("Created migration: {s}", .{filepath});
}

/// YYYYMMDDHHMMSS parts from epoch seconds (shared by migration + diff).
fn migrationStamp(epoch_seconds: u64) [6]u64 {
    const seconds_per_day: u64 = 86400;
    const days_since_epoch = epoch_seconds / seconds_per_day;

    var remaining_days = days_since_epoch;
    var year: u64 = 1970;
    while (true) {
        const days_in_year = if ((year % 4 == 0 and year % 100 != 0) or year % 400 == 0) @as(u64, 366) else @as(u64, 365);
        if (remaining_days < days_in_year) break;
        remaining_days -= days_in_year;
        year += 1;
    }

    const month_days_normal = [_]u64{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    const month_days_leap = [_]u64{ 31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    const leap = (year % 4 == 0 and year % 100 != 0) or year % 400 == 0;
    const month_days = if (leap) &month_days_leap else &month_days_normal;

    var remaining = remaining_days;
    var month: u64 = 1;
    for (month_days) |md| {
        if (remaining < md) break;
        remaining -= md;
        month += 1;
    }
    const day = remaining + 1;

    const secs_in_day = epoch_seconds % seconds_per_day;
    const hour = (secs_in_day / 3600) % 24;
    const minute = (secs_in_day / 60) % 60;
    const second = secs_in_day % 60;
    return .{ year, month, day, hour, minute, second };
}

/// Current wall-clock epoch seconds (REALTIME; Windows via FILETIME).
fn wallClockSeconds() u64 {
    if (builtin.target.os.tag == .windows) {
        // RtlGetSystemTimePrecise returns a LARGE_INTEGER in 100ns units
        // since 1601-01-01 (FILETIME epoch), same as GetSystemTimeAsFileTime
        // (which was removed from std.os.windows in this Zig version).
        const li = std.os.windows.ntdll.RtlGetSystemTimePrecise();
        const t: u64 = @bitCast(li);
        return @intCast(t / 10000000 -| 11644473600);
    }
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &ts) == 0) {
        return @intCast(@max(ts.sec, 0));
    }
    return 0;
}

fn sqlColumnType(col_type: ColumnType) []const u8 {
    return switch (col_type) {
        .int => "INTEGER",
        .string => "TEXT",
        .bool => "INTEGER",
        .float => "REAL",
        .datetime => "TEXT",
        .unknown => "TEXT",
    };
}

fn sqlColumnDefault(col_type: ColumnType) []const u8 {
    return switch (col_type) {
        .int, .bool => "0",
        .float => "0",
        .string, .datetime, .unknown => "''",
    };
}

fn findTable(tables: []const TableDef, name: []const u8) ?*const TableDef {
    for (tables) |*t| {
        if (std.mem.eql(u8, t.name, name)) return t;
    }
    return null;
}

fn findColumn(table: *const TableDef, name: []const u8) ?*const ColumnDef {
    for (table.columns) |*c| {
        if (std.mem.eql(u8, c.name, name)) return c;
    }
    return null;
}

/// Render Flyway-style SQL for a table diff (added/removed/modified). Owned.
fn renderMigrationSql(
    allocator: std.mem.Allocator,
    old_tables: []const TableDef,
    new_tables: []const TableDef,
    diffs: []const sql_diff.TableDiff,
) ![]const u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);

    for (diffs) |d| {
        switch (d.change_type) {
            .added => {
                const new_t = findTable(new_tables, d.table_name) orelse continue;
                try buf.appendSlice(allocator, "CREATE TABLE ");
                try appendSqlIdentCli(&buf, allocator, d.table_name);
                try buf.appendSlice(allocator, " (\n");
                for (new_t.columns, 0..) |col, ci| {
                    if (ci > 0) try buf.appendSlice(allocator, ",\n");
                    try buf.appendSlice(allocator, "  ");
                    try appendSqlIdentCli(&buf, allocator, col.name);
                    try buf.appendSlice(allocator, " ");
                    try buf.appendSlice(allocator, sqlColumnType(col.col_type));
                    if (col.is_primary_key) try buf.appendSlice(allocator, " PRIMARY KEY");
                    if (!col.nullable and !col.is_primary_key) try buf.appendSlice(allocator, " NOT NULL");
                    if (col.is_unique) try buf.appendSlice(allocator, " UNIQUE");
                }
                try buf.appendSlice(allocator, "\n);\n");
            },
            .removed => {
                try buf.appendSlice(allocator, "DROP TABLE ");
                try appendSqlIdentCli(&buf, allocator, d.table_name);
                try buf.appendSlice(allocator, ";\n");
            },
            .modified => {
                for (d.column_changes) |cc| {
                    switch (cc.change_type) {
                        .added => {
                            const new_t = findTable(new_tables, d.table_name) orelse continue;
                            const col = findColumn(new_t, cc.column_name) orelse continue;
                            try buf.appendSlice(allocator, "ALTER TABLE ");
                            try appendSqlIdentCli(&buf, allocator, d.table_name);
                            try buf.appendSlice(allocator, " ADD COLUMN ");
                            try appendSqlIdentCli(&buf, allocator, cc.column_name);
                            try buf.appendSlice(allocator, " ");
                            try buf.appendSlice(allocator, sqlColumnType(col.col_type));
                            if (!col.nullable) {
                                // SQLite rejects ADD COLUMN ... NOT NULL without a DEFAULT
                                // on a non-empty table. Emit a type-shaped default so the
                                // migration can apply; operators can drop it afterwards.
                                try buf.appendSlice(allocator, " NOT NULL");
                                if (!col.has_default) {
                                    try buf.appendSlice(allocator, " DEFAULT ");
                                    try buf.appendSlice(allocator, sqlColumnDefault(col.col_type));
                                }
                            }
                            try buf.appendSlice(allocator, ";\n");
                        },
                        .removed => {
                            try buf.appendSlice(allocator, "ALTER TABLE ");
                            try appendSqlIdentCli(&buf, allocator, d.table_name);
                            try buf.appendSlice(allocator, " DROP COLUMN ");
                            try appendSqlIdentCli(&buf, allocator, cc.column_name);
                            try buf.appendSlice(allocator, ";\n");
                        },
                        .type_changed => {
                            // Scaffold defaults to SQLite, which cannot change a column type in place.
                            try buf.appendSlice(allocator, "-- review type_changed on ");
                            try appendSqlIdentCli(&buf, allocator, d.table_name);
                            try buf.appendSlice(allocator, ".");
                            try appendSqlIdentCli(&buf, allocator, cc.column_name);
                            try buf.appendSlice(allocator, ": sqlite cannot change a column type in place\n");
                        },
                        .nullable_changed => {
                            try buf.appendSlice(allocator, "-- review nullable_changed on ");
                            try appendSqlIdentCli(&buf, allocator, d.table_name);
                            try buf.appendSlice(allocator, ".");
                            try appendSqlIdentCli(&buf, allocator, cc.column_name);
                            try buf.appendSlice(allocator, ": sqlite cannot change column nullability in place\n");
                        },
                        .default_changed => {
                            try buf.appendSlice(allocator, "-- review default_changed on ");
                            try appendSqlIdentCli(&buf, allocator, d.table_name);
                            try buf.appendSlice(allocator, ".");
                            try appendSqlIdentCli(&buf, allocator, cc.column_name);
                            try buf.appendSlice(allocator, ": sqlite cannot change a column default in place\n");
                        },
                        .primary_key_changed, .unique_changed => {
                            try buf.appendSlice(allocator, "-- review ");
                            try buf.appendSlice(allocator, @tagName(cc.change_type));
                            try buf.appendSlice(allocator, " on ");
                            try appendSqlIdentCli(&buf, allocator, d.table_name);
                            try buf.appendSlice(allocator, ".");
                            try appendSqlIdentCli(&buf, allocator, cc.column_name);
                            try buf.appendSlice(allocator, "\n");
                        },
                    }
                }
                const old_t = findTable(old_tables, d.table_name);
                const new_t = findTable(new_tables, d.table_name);
                if (old_t != null and new_t != null and !sql_diff.sameForeignKeys(old_t.?.foreign_keys, new_t.?.foreign_keys)) {
                    try buf.appendSlice(allocator, "-- review foreign_keys on ");
                    try appendSqlIdentCli(&buf, allocator, d.table_name);
                    try buf.appendSlice(allocator, ": sqlite cannot add or drop a foreign key in place\n");
                }
            },
        }
    }
    return buf.toOwnedSlice(allocator);
}

// ── health: generate health check endpoint boilerplate ──────────────

fn cmdHealth(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len > 0 and std.mem.eql(u8, args[0], "--help")) {
        std.log.info("usage: zmodu health [--out <dir>] [--module <name>]", .{});
        return;
    }

    var out_dir: []const u8 = "src/modules";
    var module_name: ?[]const u8 = null;
    var force = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--force")) {
            force = true;
        } else if (std.mem.eql(u8, args[i], "--out")) {
            if (i + 1 >= args.len or (args[i + 1].len > 0 and args[i + 1][0] == '-')) {
                if (!builtin.is_test) {
                    std.log.err("Missing value after --out. Usage: zmodu health [--out <dir>] [--module <name>]", .{});
                }
                return error.CliUsage;
            }
            out_dir = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--module")) {
            if (i + 1 >= args.len or (args[i + 1].len > 0 and args[i + 1][0] == '-')) {
                if (!builtin.is_test) {
                    std.log.err("Missing value after --module. Usage: zmodu health [--out <dir>] [--module <name>]", .{});
                }
                return error.CliUsage;
            }
            module_name = args[i + 1];
            i += 1;
        } else {
            if (!builtin.is_test) {
                std.log.err("Unknown health option: {s}. Usage: zmodu health [--out <dir>] [--module <name>]", .{args[i]});
            }
            return error.CliUsage;
        }
    }

    if (pathContainsDotDot(out_dir)) {
        std.log.err("Output directory must not contain '..': {s}", .{out_dir});
        return error.CliUsage;
    }
    if (module_name) |mn| {
        if (!isSafeModuleDirName(mn)) {
            std.log.err("Invalid --module name (must be a single safe path segment): {s}", .{mn});
            return error.CliUsage;
        }
    }
    const target_dir = if (module_name) |mn|
        try std.fs.path.join(allocator, &.{ out_dir, mn })
    else
        try allocator.dupe(u8, out_dir);
    defer allocator.free(target_dir);

    std.Io.Dir.cwd().createDirPath(io, target_dir) catch |err| {
        std.log.err("Cannot create directory '{s}': {s}", .{ target_dir, @errorName(err) });
        return err;
    };

    const filepath = try std.fs.path.join(allocator, &.{ target_dir, "health.zig" });
    defer allocator.free(filepath);

    const content =
        \\const std = @import("std");
        \\const zmodu = @import("zmodu");
        \\
        \\const HealthEndpoint = zmodu.HealthEndpoint;
        \\
        \\pub fn initHealth() HealthEndpoint {
        \\    return HealthEndpoint.init(std.heap.page_allocator);
        \\}
        \\
        \\pub fn registerHealthChecks(endpoint: *HealthEndpoint) !void {
        \\    try endpoint.registerCheck("liveness", "Process liveness", HealthEndpoint.alwaysUp);
        \\    try endpoint.registerCheck("readiness", "Service readiness", HealthEndpoint.alwaysUp);
        \\}
        \\
        \\// Wire into HTTP server:
        \\//   const hc = initHealth();
        \\//   defer hc.deinit();
        \\//   try registerHealthChecks(&hc);
        \\//   try group.get("/health/live", zmodu.HealthEndpoint.handleLiveness, null);
        \\//   try group.get("/health/ready", zmodu.HealthEndpoint.handleReadiness(&hc), null);
        \\
        \\// Add custom checks with context:
        \\//   try endpoint.registerCheckWithContext("database", "DB connectivity",
        \\//       HealthEndpoint.databaseCheck, @ptrCast(&db_pool));
        \\
    ;

    const file = std.Io.Dir.cwd().createFile(io, filepath, .{ .exclusive = !force }) catch |err| {
        if (err == error.PathAlreadyExists) {
            std.log.err("File already exists: {s} (use --force to overwrite)", .{filepath});
            return error.RefuseOverwrite;
        }
        return err;
    };
    defer file.close(io);
    try file.writeStreamingAll(io, content);

    std.log.info("Created health check: {s}", .{filepath});
}

// ── config: generate ExternalizedConfig boilerplate ──────────────────

fn cmdConfig(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len > 0 and std.mem.eql(u8, args[0], "--help")) {
        std.log.info("usage: zmodu config [--out <dir>] [--keys k1,k2,...]", .{});
        return;
    }

    var out_dir: []const u8 = "src";
    var keys_str: ?[]const u8 = null;
    var force = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--force")) {
            force = true;
        } else if (std.mem.eql(u8, args[i], "--out")) {
            if (i + 1 >= args.len or (args[i + 1].len > 0 and args[i + 1][0] == '-')) {
                if (!builtin.is_test) {
                    std.log.err("Missing value after --out. Usage: zmodu config [--out <dir>] [--keys k1,k2,...]", .{});
                }
                return error.CliUsage;
            }
            out_dir = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--keys")) {
            if (i + 1 >= args.len or (args[i + 1].len > 0 and args[i + 1][0] == '-')) {
                if (!builtin.is_test) {
                    std.log.err("Missing value after --keys. Usage: zmodu config [--out <dir>] [--keys k1,k2,...]", .{});
                }
                return error.CliUsage;
            }
            keys_str = args[i + 1];
            i += 1;
        } else {
            if (!builtin.is_test) {
                std.log.err("Unknown config option: {s}. Usage: zmodu config [--out <dir>] [--keys k1,k2,...]", .{args[i]});
            }
            return error.CliUsage;
        }
    }

    if (pathContainsDotDot(out_dir)) {
        std.log.err("Output directory must not contain '..': {s}", .{out_dir});
        return error.CliUsage;
    }
    std.Io.Dir.cwd().createDirPath(io, out_dir) catch |err| {
        std.log.err("Cannot create directory '{s}': {s}", .{ out_dir, @errorName(err) });
        return err;
    };

    const filepath = try std.fs.path.join(allocator, &.{ out_dir, "config.zig" });
    defer allocator.free(filepath);

    // Build key list
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);

    try buf.appendSlice(allocator,
        \\const std = @import("std");
        \\const zmodu = @import("zmodu");
        \\
        \\pub const RequiredKeys = [_][]const u8{
        \\
    );

    if (keys_str) |ks| {
        var key_iter = std.mem.splitScalar(u8, ks, ',');
        while (key_iter.next()) |key| {
            const trimmed = std.mem.trim(u8, key, " ");
            if (trimmed.len > 0) {
                if (!isSafeConfigKey(trimmed)) {
                    std.log.err("Invalid config key (must not contain quotes, backslashes, or control chars): {s}", .{trimmed});
                    return error.CliUsage;
                }
                try buf.print(allocator, "    \"{s}\",\n", .{trimmed});
            }
        }
    } else {
        try buf.appendSlice(allocator, "    \"DB_HOST\",\n");
        try buf.appendSlice(allocator, "    \"DB_PORT\",\n");
        try buf.appendSlice(allocator, "    \"DB_NAME\",\n");
    }

    try buf.appendSlice(allocator,
        \\};
        \\
        \\pub fn validateConfig(config: *zmodu.ExternalizedConfig, allocator: std.mem.Allocator) !void {
        \\    const missing = try config.validateRequired(&RequiredKeys, allocator);
        \\    defer allocator.free(missing);
        \\    if (missing.len > 0) {
        \\        for (missing) |key| {
        \\            std.log.err("Missing required config key: {s}", .{key});
        \\        }
        \\        return error.ConfigurationError;
        \\    }
        \\}
        \\
    );

    const file = std.Io.Dir.cwd().createFile(io, filepath, .{ .exclusive = !force }) catch |err| {
        if (err == error.PathAlreadyExists) {
            std.log.err("File already exists: {s} (use --force to overwrite)", .{filepath});
            return error.RefuseOverwrite;
        }
        return err;
    };
    defer file.close(io);
    try file.writeStreamingAll(io, buf.items);

    std.log.info("Created config validator: {s}", .{filepath});
}

// ── test: generate integration test scaffolding ──────────────────

/// Parsed `zmodu test` arguments. Split out from `cmdTest` so the validation is
/// testable without touching the filesystem.
const TestArgs = union(enum) {
    ok: struct {
        module_name: []const u8,
        out_dir: []const u8,
    },
    /// Ready-to-print rejection reason. Returned rather than logged so the
    /// parser stays pure: Zig's test runner fails a test that logs at `.err`,
    /// and a parser that cannot be tested is how the bug below survived.
    usage: []const u8,
};

/// `zmodu test <module-name> [--out <dir>]`, with the module name required to
/// not look like a flag.
///
/// Before this, `args[0]` was taken as the module name verbatim and unknown
/// flags were skipped in silence — so `zmodu test --out` created
/// `src/modules/--out/test.zig` and exited 0, turning a typo into a directory.
fn parseTestArgs(args: []const []const u8, buf: []u8) TestArgs {
    const usage_default = "Usage: zmodu test <module-name> [--out <dir>]";
    if (args.len == 0) return .{ .usage = usage_default };
    if (args[0].len == 0 or args[0][0] == '-') {
        const msg = std.fmt.bufPrint(
            buf,
            "Missing module name: got the flag '{s}' where a module name belongs. {s}",
            .{ args[0], usage_default },
        ) catch usage_default;
        return .{ .usage = msg };
    }

    var out_dir: []const u8 = "src/modules";
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--out")) {
            if (i + 1 >= args.len or (args[i + 1].len > 0 and args[i + 1][0] == '-')) {
                return .{ .usage = "Missing value after --out. " ++ usage_default };
            }
            out_dir = args[i + 1];
            i += 1;
        } else {
            const msg = std.fmt.bufPrint(
                buf,
                "Unknown flag '{s}'. {s}",
                .{ args[i], usage_default },
            ) catch usage_default;
            return .{ .usage = msg };
        }
    }
    return .{ .ok = .{ .module_name = args[0], .out_dir = out_dir } };
}

test "parseTestArgs: rejects anything that would turn a typo into a directory" {
    var buf: [256]u8 = undefined;

    // Happy paths.
    {
        const a = parseTestArgs(&.{"orders"}, &buf).ok;
        try std.testing.expectEqualStrings("orders", a.module_name);
        try std.testing.expectEqualStrings("src/modules", a.out_dir);
    }
    {
        const a = parseTestArgs(&.{ "orders", "--out", "/tmp/x" }, &buf).ok;
        try std.testing.expectEqualStrings("orders", a.module_name);
        try std.testing.expectEqualStrings("/tmp/x", a.out_dir);
    }

    // The cases that used to write `src/modules/--out/test.zig` and exit 0.
    try std.testing.expect(std.mem.indexOf(u8, parseTestArgs(&[_][]const u8{}, &buf).usage, "Usage:") != null);
    // The message has to name the offending token, or the user cannot tell what
    // was misread as a module name.
    try std.testing.expect(std.mem.indexOf(u8, parseTestArgs(&.{"--out"}, &buf).usage, "'--out'") != null);
    try std.testing.expect(std.mem.indexOf(u8, parseTestArgs(&.{"--bogus"}, &buf).usage, "'--bogus'") != null);
    try std.testing.expect(std.mem.indexOf(u8, parseTestArgs(&.{ "orders", "--oops" }, &buf).usage, "'--oops'") != null);
    try std.testing.expect(std.mem.indexOf(u8, parseTestArgs(&.{ "orders", "--out" }, &buf).usage, "Missing value after --out") != null);
}

fn cmdTest(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    var msg_buf: [256]u8 = undefined;
    const parsed = switch (parseTestArgs(args, &msg_buf)) {
        .ok => |a| a,
        .usage => |msg| {
            std.log.err("{s}", .{msg});
            return error.CliUsage;
        },
    };
    const module_name = parsed.module_name;
    const out_dir = parsed.out_dir;
    if (!isSafeModuleDirName(module_name)) {
        std.log.err("Invalid module name (must be a single safe path segment): {s}", .{module_name});
        return error.CliUsage;
    }
    if (pathContainsDotDot(out_dir)) {
        std.log.err("Output directory must not contain '..': {s}", .{out_dir});
        return error.CliUsage;
    }

    const mod_dir = try allocator.print("{s}/{s}", .{ out_dir, module_name });
    defer allocator.free(mod_dir);
    // A failed mkdir is the writer's problem, not a warning to swallow: without
    // the directory the write below fails anyway, just with a worse message.
    std.Io.Dir.cwd().createDirPath(io, mod_dir) catch |err| {
        std.log.err("Cannot create {s}: {s}", .{ mod_dir, @errorName(err) });
        return err;
    };
    const fp = try allocator.print("{s}/test.zig", .{mod_dir});
    defer allocator.free(fp);

    const pascal_mod = try toPascalCase(allocator, module_name);
    defer allocator.free(pascal_mod);

    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try buf.print(allocator,
        \\const std = @import("std");
        \\const zmodu = @import("zmodu");
        \\const module = @import("module.zig");
        \\const service = @import("service.zig");
        \\const model = @import("model.zig");
        \\
        \\test "{s}: service health check" {{
        \\    try zmodu.HealthEndpoint.alwaysUp(null);
        \\}}
        \\
        \\test "{s}: module lifecycle init/deinit" {{
        \\    try module.init();
        \\    module.deinit();
        \\}}
        \\
        \\test "{s}: CRUD integration" {{
        \\    // Add database-dependent tests here
        \\    const allocator = std.testing.allocator;
        \\    _ = allocator;
        \\}}
        \\
    , .{ module_name, module_name, module_name });

    const file = std.Io.Dir.cwd().createFile(io, fp, .{ .exclusive = true }) catch |err| {
        if (err == error.PathAlreadyExists) {
            std.log.err("File already exists: {s}", .{fp});
            return error.RefuseOverwrite;
        }
        return err;
    };
    defer file.close(io);
    try file.writeStreamingAll(io, buf.items);
    std.log.info("Created test scaffold: {s}", .{fp});
}

// ==== §7  Scaffold: one-shot SQL → full project ====

const ScaffoldOpts = struct {
    sql_path: ?[]const u8,
    project_name: []const u8,
    out_dir: []const u8,
    db_dsn: ?[]const u8 = null,
    force: bool,
    dry_run: bool,
    diff_old_sql: ?[]const u8 = null,
    with_events: bool = false,
    with_resilience: bool = false,
    with_cluster: bool = false,
    with_marketing: bool = false,
    with_metrics: bool = false,
    with_auth: bool = false,
    json_style: JsonStyle = .snake,
    with_transactions: bool = false,
    with_redis: bool = false,
    with_websocket: bool = false,
    with_aichat: bool = false,
    with_agent: bool = false,
    with_web4: bool = false,
    /// SQL/model tenant column (`tenant_id` default, e.g. `app_id`).
    tenant_column: []const u8 = "tenant_id",
};

fn scaffoldFlagValue(args: []const []const u8, i: usize, flag: []const u8) ![]const u8 {
    if (i + 1 >= args.len or (args[i + 1].len > 0 and args[i + 1][0] == '-')) {
        if (!builtin.is_test) {
            std.log.err("Missing value after {s}. Usage: zmodu scaffold --sql <file> --name <project> [--out <dir>]", .{flag});
        }
        return error.CliUsage;
    }
    return args[i + 1];
}

fn parseScaffoldArgs(allocator: std.mem.Allocator, args: []const []const u8) !ScaffoldOpts {
    _ = allocator;
    var sql_path: ?[]const u8 = null;
    var project_name: ?[]const u8 = null;
    var out_dir: []const u8 = ".";
    var force: bool = false;
    var dry_run: bool = false;
    var diff_old_sql: ?[]const u8 = null;

    var with_events: bool = false;
    var with_resilience: bool = false;
    var with_cluster: bool = false;
    var with_marketing: bool = false;
    var with_metrics: bool = false;
    var with_auth: bool = false;
    var json_style: JsonStyle = .snake;
    var with_transactions: bool = false;
    var with_redis: bool = false;
    var with_websocket: bool = false;
    var with_aichat: bool = false;
    var with_agent: bool = false;
    var with_web4: bool = false;
    var tenant_column: []const u8 = "tenant_id";

    var db_dsn: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--sql")) {
            sql_path = try scaffoldFlagValue(args, i, "--sql");
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--from-db")) {
            db_dsn = try scaffoldFlagValue(args, i, "--from-db");
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--name")) {
            project_name = try scaffoldFlagValue(args, i, "--name");
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--out")) {
            out_dir = try scaffoldFlagValue(args, i, "--out");
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--force")) {
            force = true;
        } else if (std.mem.eql(u8, args[i], "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, args[i], "--diff")) {
            diff_old_sql = try scaffoldFlagValue(args, i, "--diff");
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--with-events")) {
            with_events = true;
        } else if (std.mem.eql(u8, args[i], "--with-resilience")) {
            with_resilience = true;
        } else if (std.mem.eql(u8, args[i], "--with-cluster")) {
            with_cluster = true;
        } else if (std.mem.eql(u8, args[i], "--with-marketing")) {
            with_marketing = true;
        } else if (std.mem.eql(u8, args[i], "--with-metrics")) {
            with_metrics = true;
        } else if (std.mem.eql(u8, args[i], "--with-auth")) {
            with_auth = true;
        } else if (std.mem.eql(u8, args[i], "--with-transactions")) {
            with_transactions = true;
        } else if (std.mem.eql(u8, args[i], "--with-redis")) {
            with_redis = true;
        } else if (std.mem.eql(u8, args[i], "--with-websocket")) {
            with_websocket = true;
        } else if (std.mem.eql(u8, args[i], "--with-aichat")) {
            with_aichat = true;
        } else if (std.mem.eql(u8, args[i], "--with-agent")) {
            with_agent = true;
        } else if (std.mem.eql(u8, args[i], "--with-web4")) {
            with_web4 = true;
        } else if (std.mem.eql(u8, args[i], "--tenant-column")) {
            if (i + 1 >= args.len) {
                std.log.err("Missing value after --tenant-column. Usage: zmodu scaffold … --tenant-column <col>", .{});
                return error.CliUsage;
            }
            const val = args[i + 1];
            if (!isSafeTenantColumnIdent(val)) {
                std.log.err("--tenant-column must be a SQL identifier, got '{s}'", .{val});
                return error.CliUsage;
            }
            tenant_column = val;
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--json-style")) {
            if (i + 1 >= args.len or (args[i + 1].len > 0 and args[i + 1][0] == '-')) {
                std.log.err("Missing value after --json-style. Usage: zmodu scaffold … --json-style snake|camel", .{});
                return error.CliUsage;
            }
            const val = args[i + 1];
            if (std.mem.eql(u8, val, "camel")) {
                json_style = .camel;
            } else if (std.mem.eql(u8, val, "snake")) {
                json_style = .snake;
            } else {
                std.log.err("Unknown --json-style '{s}'. Use snake or camel.", .{val});
                return error.CliUsage;
            }
            i += 1;
        } else {
            std.log.err("Unknown scaffold option: {s}", .{args[i]});
            return error.CliUsage;
        }
    }

    if (sql_path == null and db_dsn == null) {
        std.log.err("scaffold requires --sql <file> or --from-db <dsn>", .{});
        return error.CliUsage;
    }
    if (project_name == null) {
        std.log.err("scaffold requires --name <project-name>", .{});
        return error.CliUsage;
    }
    if (!isSafeModuleDirName(project_name.?)) {
        std.log.err("Invalid --name (must be a single safe path segment): {s}", .{project_name.?});
        return error.CliUsage;
    }
    if (pathContainsDotDot(out_dir)) {
        std.log.err("Output directory must not contain '..': {s}", .{out_dir});
        return error.CliUsage;
    }
    return ScaffoldOpts{
        .sql_path = sql_path,
        .project_name = project_name.?,
        .out_dir = out_dir,
        .db_dsn = db_dsn,
        .force = force,
        .dry_run = dry_run,
        .diff_old_sql = diff_old_sql,
        .with_events = with_events,
        .with_resilience = with_resilience,
        .with_cluster = with_cluster,
        .with_marketing = with_marketing,
        .with_metrics = with_metrics,
        .with_auth = with_auth,
        .json_style = json_style,
        .with_transactions = with_transactions,
        .with_redis = with_redis,
        .with_websocket = with_websocket,
        .with_aichat = with_aichat,
        .with_agent = with_agent,
        .with_web4 = with_web4,
        .tenant_column = tenant_column,
    };
}

pub fn cmdScaffold(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    const sopts = try parseScaffoldArgs(allocator, args);

    // 1. Get table definitions — either from SQL file or live database
    var tables: []TableDef = undefined;
    if (sopts.db_dsn) |dsn| {
        // Import SQL to DB first if both --sql and --from-db provided
        if (sopts.sql_path) |sql_path| {
            const sql_content = std.Io.Dir.cwd().readFileAlloc(io, sql_path, allocator, std.Io.Limit.limited(100 * 1024 * 1024)) catch |err| {
                std.log.err("Cannot read SQL file '{s}': {s}", .{ sql_path, @errorName(err) });
                return err;
            };
            defer allocator.free(sql_content);
            try importSqlToDatabase(io, allocator, dsn, sql_content);
        }
        tables = try introspectDatabase(io, allocator, dsn);
        std.log.info("Scaffolding '{s}' from {d} tables in database", .{ sopts.project_name, tables.len });
    } else if (sopts.sql_path) |sql_path| {
        const sql_content = std.Io.Dir.cwd().readFileAlloc(io, sql_path, allocator, std.Io.Limit.limited(100 * 1024 * 1024)) catch |err| {
            std.log.err("Cannot read SQL file '{s}': {s}", .{ sql_path, @errorName(err) });
            return err;
        };
        defer allocator.free(sql_content);

        const sql_for_parse = stripUtf8BomAndTrimSql(sql_content);
        if (sql_for_parse.len == 0) {
            std.log.err("--sql '{s}' is empty (no CREATE TABLE found) — nothing to scaffold.", .{sql_path});
            return error.CliUsage;
        }

        tables = parseSqlSchema(allocator, sql_for_parse) catch |err| {
            std.log.err("Failed to parse SQL: {s}", .{@errorName(err)});
            return err;
        };
        std.log.info("Scaffolding '{s}' from {d} tables in {s}", .{ sopts.project_name, tables.len, sql_path });
    } else {
        std.log.err("No schema source: pass --sql <file> or --from-db <dsn>.", .{});
        return error.CliUsage;
    }
    defer freeTableDefs(allocator, tables);
    tables = try dropSystemScaffoldTables(allocator, tables);
    requireSinglePrimaryKey(tables) catch |err| {
        std.log.err("generated CRUD needs exactly one primary key column per table", .{});
        return err;
    };
    requireIntegerTenantColumn(tables, sopts.tenant_column) catch |err| {
        std.log.err("generated tenant CRUD needs an integer tenant column", .{});
        return err;
    };
    requireConfiguredTenantColumn(tables, sopts.tenant_column) catch |err| {
        if (!builtin.is_test) {
            std.log.err("table uses a different tenant column than --tenant-column; pass the matching --tenant-column", .{});
        }
        return err;
    };

    // --diff mode: compare with old SQL and report changes
    if (sopts.diff_old_sql) |old_sql_path| {
        const old_sql_content = std.Io.Dir.cwd().readFileAlloc(io, old_sql_path, allocator, std.Io.Limit.limited(100 * 1024 * 1024)) catch |err| {
            std.log.err("Cannot read old SQL file '{s}': {s}", .{ old_sql_path, @errorName(err) });
            return err;
        };
        defer allocator.free(old_sql_content);
        const old_sql_for_parse = stripUtf8BomAndTrimSql(old_sql_content);

        var old_tables = parseSqlSchema(allocator, old_sql_for_parse) catch |err| {
            std.log.err("Failed to parse old SQL: {s}", .{@errorName(err)});
            return err;
        };
        old_tables = try dropSystemScaffoldTables(allocator, old_tables);
        defer freeTableDefs(allocator, old_tables);

        if (sql_diff.diffTables(allocator, old_tables, tables)) |table_diffs| {
            defer {
                for (table_diffs) |d| if (d.column_changes.len > 0) allocator.free(d.column_changes);
                allocator.free(table_diffs);
            }

            std.log.info("--diff: {d} tables changed", .{table_diffs.len});
            for (table_diffs) |d| {
                const change_str = switch (d.change_type) {
                    .added => "added",
                    .removed => "removed",
                    .modified => "modified",
                };
                if (d.change_type == .modified and d.column_changes.len > 0) {
                    std.log.info("  {s} {s} ({d} column changes)", .{ change_str, d.table_name, d.column_changes.len });
                } else {
                    std.log.info("  {s} {s}", .{ change_str, d.table_name });
                }
            }
            std.log.info("Note: hash tracking will protect AI-modified files from overwrites", .{});
        } else |_| {
            std.log.warn("Diff failed, proceeding with full scaffold", .{});
        }
    }

    if (tables.len == 0) {
        std.log.err("No usable table found (no CREATE TABLE with columns) — nothing to scaffold. Check --sql <file> / --from-db <dsn>.", .{});
        return error.CliUsage;
    }

    // 2. Auto-group tables into modules
    var module_map = try groupTablesByModule(allocator, tables);
    defer freeModuleMap(allocator, &module_map);

    // 2.5 Detect subsystems from module name prefixes
    // Tables like shop_order, shop_product → subsystem "shop" with modules "order", "product"
    // Tables like crm_customer → subsystem "crm" with module "customer"
    // Tables like users (no shared prefix) → no subsystem
    var subsystem_map: ?std.StringHashMap(std.ArrayList([]const u8)) = try detectSubsystems(allocator, &module_map);
    defer {
        if (subsystem_map) |*sm| freeSubsystemMap(allocator, sm);
    }

    // Collect sorted module names for deterministic codegen
    var module_names: std.ArrayList([]const u8) = .empty;
    defer module_names.deinit(allocator);
    {
        var iter = module_map.iterator();
        while (iter.next()) |entry| {
            try module_names.append(allocator, entry.key_ptr.*);
        }
        std.mem.sort([]const u8, module_names.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
    }

    // 3. Create project directory structure
    const project_dir = try allocator.print("{s}/{s}", .{ sopts.out_dir, sopts.project_name });
    defer allocator.free(project_dir);

    if (sopts.dry_run) {
        std.log.info("[dry-run] mkdir -p {s}", .{project_dir});
    } else {
        try std.Io.Dir.cwd().createDirPath(io, project_dir);
    }

    // 4. Generate modules under src/modules/
    const modules_dir = try allocator.print("{s}/src/modules", .{project_dir});
    defer allocator.free(modules_dir);
    // The manifest is loaded once here; `safeWrite` consults it per file to tell
    // a file we generated (and nobody touched) from one the user edited.
    var manifest = incremental.loadManifest(allocator, io, project_dir);
    defer incremental.freeManifest(allocator, &manifest);
    var written = WrittenFiles{};
    defer written.deinit(allocator);
    const gen_opts: GenOptions = .{ .dry_run = sopts.dry_run, .force = sopts.force, .json_style = sopts.json_style, .enable_events = sopts.with_events, .with_transactions = sopts.with_transactions, .tenant_column = sopts.tenant_column, .sql_dialect = scaffoldSqlDialect(sopts.db_dsn), .with_auth = sopts.with_auth, .manifest_root = project_dir, .manifest_files = &manifest, .written = &written };

    const scaffold_prefix_len = commonTablePrefix(tables);

    for (module_names.items) |mod_name| {
        const tables_for_mod = module_map.get(mod_name).?;
        try writeModuleFiles(io, allocator, modules_dir, mod_name, tables_for_mod.items, gen_opts, scaffold_prefix_len);

        // ext/ removed — AI modifies generated files directly.
        if (false) {
            const ext_dir = try allocator.print("{s}/{s}/ext", .{ modules_dir, mod_name });
            defer allocator.free(ext_dir);
            try ensureDirGen(io, ext_dir, gen_opts);

            const var_name = try replaceChar(allocator, mod_name, '/', '_');
            defer allocator.free(var_name);
            const pascal_mod = try toPascalCase(allocator, mod_name);
            defer allocator.free(pascal_mod);
            const ext_svc = try allocator.print(
                \\// {s} service extension — add custom business logic here.
                \\// @initialized — AI may modify freely.
                \\const std = @import("std");
                \\const zmodu = @import("zmodu");
                \\const ext_svc = @import("../service.zig");
                \\
                \\pub const {s}ServiceExt = struct {{
                \\    svc: *ext_svc.{s}Service,
                \\    backend: zmodu.data.SqlxBackend,
                \\
                \\    pub fn init(svc: *ext_svc.{s}Service, backend: zmodu.data.SqlxBackend) {s}ServiceExt {{
                \\        return .{{ .svc = svc, .backend = backend }};
                \\    }}
                \\
                \\    // Add your custom business methods here
                \\}};
                \\
            , .{ mod_name, pascal_mod, pascal_mod, pascal_mod, pascal_mod });
            defer allocator.free(ext_svc);
            const ext_svc_path = try allocator.print("{s}/service.zig", .{ext_dir});
            defer allocator.free(ext_svc_path);
            if (!fileExists(io, ext_svc_path)) try safeWrite(io, allocator, ext_svc_path, ext_svc, gen_opts);

            // Generate ext/api.zig template per module
            // Compute shared response.zig path for ext/ (one level deeper than API)
            var ext_depth: usize = 3;
            for (mod_name) |c| {
                if (c == '/') ext_depth += 1;
            }
            var ext_path_buf = std.ArrayList(u8).empty;
            defer ext_path_buf.deinit(allocator);
            var ext_di: usize = 0;
            while (ext_di < ext_depth) : (ext_di += 1) {
                try ext_path_buf.appendSlice(allocator, "../");
            }
            try ext_path_buf.appendSlice(allocator, "shared/response.zig");
            const shared_ext_import = ext_path_buf.items;

            const ext_api = try allocator.print(
                \\// {s} custom API endpoints — add business routes here.
                \\// @initialized — AI may modify freely.
                \\const std = @import("std");
                \\const zmodu = @import("zmodu");
                \\const http = zmodu.http;
                \\const R = @import("{s}");
                \\const ext_svc = @import("service.zig");
                \\
                \\pub const {s}ApiExt = struct {{
                \\    ext: *ext_svc.{s}ServiceExt,
                \\
                \\    pub fn init(ext: *ext_svc.{s}ServiceExt) {s}ApiExt {{
                \\        return .{{ .ext = ext }};
                \\    }}
                \\
                \\    pub fn registerRoutes(self: *{s}ApiExt, group: anytype) !void {{
                \\        const p = "/{s}";
                \\        try group.get(p ++ "/page", hPage, @ptrCast(@alignCast(self)));
                \\        try group.delete(p ++ "/delete-list", hDeleteList, @ptrCast(@alignCast(self)));
                \\        try group.get(p ++ "/list-all-simple", hSimple, @ptrCast(@alignCast(self)));
                \\        try group.get(p ++ "/export-excel", hExport, @ptrCast(@alignCast(self)));
                \\    }}
                \\
                \\    fn resolve2(ctx: *http.Context) *{s}ApiExt {{
                \\        return ctx.state({s}ApiExt) catch @panic("route registered without state");
                \\    }}
                \\
                \\    fn hPage(ctx: *http.Context) !void {{
                \\        const s = resolve2(ctx);
                \\        const pn = ctx.queryInt(usize, \"pageNo\", 1);
                \\        const ps = ctx.queryInt(usize, \"pageSize\", 10);
                \\        const r = s.ext.svc.list{s}(if (pn > 0) pn - 1 else 0, ps) catch {{ try R.wrapErr(ctx, .server_error, \"Query failed\"); return; }};
                \\        try R.wrapList(ctx, r);
                \\    }}
                \\    fn hDeleteList(ctx: *http.Context) !void {{
                \\        const s = resolve2(ctx);
                \\        const ids = ctx.queryStr(\"ids\", \"\");
                \\        if (ids.len == 0) {{ try R.wrapErr(ctx, .validation_failed, \"Missing ids\"); return; }}
                \\        var it = std.mem.splitScalar(u8, ids, ',');
                \\        while (it.next()) |id_str| {{
                \\            const id = std.fmt.parseInt(i64, id_str, 10) catch continue;
                \\            s.ext.svc.delete{s}(id) catch {{}};
                \\        }}
                \\        try R.wrapSuccess(ctx);
                \\    }}
                \\    fn hSimple(ctx: *http.Context) !void {{
                \\        const s = resolve2(ctx);
                \\        const r = s.ext.svc.list{s}(0, 1000) catch {{ try R.wrapErr(ctx, .server_error, \"Query failed\"); return; }};
                \\        try R.wrapList(ctx, r);
                \\    }}
                \\    fn hExport(ctx: *http.Context) !void {{
                \\        const s = resolve2(ctx);
                \\        const r = s.ext.svc.list{s}(0, 10000) catch {{ try R.wrapErr(ctx, .server_error, \"Query failed\"); return; }};
                \\        var buf = std.ArrayList(u8).empty;
                \\        try buf.append(ctx.allocator, \"id,name\\n\");
                \\        for (r.items) |item| {{ _ = item; try buf.appendSlice(ctx.allocator, \"\\n\"); }}
                \\        ctx.setHeader(\"Content-Type\", \"text/csv; charset=utf-8\") catch {{}};
                \\        ctx.setHeader(\"Content-Disposition\", \"attachment; filename=export.csv\") catch {{}};
                \\        try ctx.text(200, buf.items);
                \\    }}
                \\}};
                \\
            , .{ mod_name, shared_ext_import, pascal_mod, pascal_mod, pascal_mod, pascal_mod, pascal_mod, mod_name, pascal_mod, pascal_mod, pascal_mod, pascal_mod, pascal_mod });
            defer allocator.free(ext_api);
            const ext_api_path = try allocator.print("{s}/api.zig", .{ext_dir});
            defer allocator.free(ext_api_path);
            if (!fileExists(io, ext_api_path)) try safeWrite(io, allocator, ext_api_path, ext_api, gen_opts);
        } // if (false) — ext/ removed
    }

    // 4.5 Generate marketing module group (--with-marketing)
    if (sopts.with_marketing) {
        const marketing_dir = try allocator.print("{s}/marketing", .{modules_dir});
        defer allocator.free(marketing_dir);
        try ensureDirGen(io, marketing_dir, gen_opts);

        const marketing_subs = [_][]const u8{ "coupon", "promotion", "points", "affiliate", "recommendation" };
        for (marketing_subs) |sub| {
            const sub_dir = try allocator.print("{s}/{s}", .{ marketing_dir, sub });
            defer allocator.free(sub_dir);
            try ensureDirGen(io, sub_dir, gen_opts);

            const sub_mod = try allocator.print(
                \\const std = @import("std");
                \\const zmodu = @import("zmodu");
                \\
                \\pub const info = zmodu.api.Module{{
                \\    .name = "marketing.{s}",
                \\    .description = "Marketing {s} sub-module",
                \\    .dependencies = &.{{"marketing"}},
                \\    .is_internal = false,
                \\}};
                \\
                \\pub fn init() !void {{ std.log.info("marketing.{s} initialized", .{{}}); }}
                \\pub fn deinit() void {{ std.log.info("marketing.{s} cleaned up", .{{}}); }}
                \\
            , .{ sub, sub, sub, sub });
            defer allocator.free(sub_mod);
            const sub_path = try allocator.print("{s}/module.zig", .{sub_dir});
            defer allocator.free(sub_path);
            try safeWrite(io, allocator, sub_path, sub_mod, gen_opts);
        }

        // Generate hot_reload/targets/ for marketing rules
        const hot_dir = try allocator.print("{s}/hot_reload/targets", .{project_dir});
        defer allocator.free(hot_dir);
        try ensureDirGen(io, hot_dir, gen_opts);

        const hot_rules = [_][]const u8{ "coupon_rules.zig", "promotion_rules.zig", "ab_test_config.zig" };
        for (hot_rules) |rule_file| {
            const rule_content = try allocator.print(
                \\// Hot-reloadable {s} — edit without restarting the server.
                \\// Watched by: zmodu.HotReloader
                \\pub const Rules = struct {{
                \\    pub fn evaluate() bool {{ return true; }}
                \\}};
                \\
            , .{rule_file});
            defer allocator.free(rule_content);
            const rule_path = try allocator.print("{s}/{s}", .{ hot_dir, rule_file });
            defer allocator.free(rule_path);
            try safeWrite(io, allocator, rule_path, rule_content, gen_opts);
        }

        // Generate hot_reload/watcher.zig
        const watcher_content =
            \\const std = @import("std");
            \\const zmodu = @import("zmodu");
            \\
            \\pub fn initWatcher(allocator: std.mem.Allocator, io: std.Io) !zmodu.HotReloader {
            \\    var reloader = zmodu.HotReloader.init(allocator, io);
            \\    try reloader.watchPath("hot_reload/targets/");
            \\    reloader.onChange(struct {
            \\        fn cb(path: []const u8) void {
            \\            std.log.info("[HotReload] Marketing rules changed: {s}", .{path});
            \\        }
            \\    }.cb);
            \\    return reloader;
            \\}
            \\
        ;
        const watcher_path = try allocator.print("{s}/hot_reload/watcher.zig", .{project_dir});
        defer allocator.free(watcher_path);
        try safeWrite(io, allocator, watcher_path, watcher_content, gen_opts);

        // Generate plugins/ directory
        const plugins_dir = try allocator.print("{s}/plugins", .{project_dir});
        defer allocator.free(plugins_dir);
        try ensureDirGen(io, plugins_dir, gen_opts);

        const premium_dir = try allocator.print("{s}/premium", .{plugins_dir});
        defer allocator.free(premium_dir);
        try ensureDirGen(io, premium_dir, gen_opts);

        const community_dir = try allocator.print("{s}/community", .{plugins_dir});
        defer allocator.free(community_dir);
        try ensureDirGen(io, community_dir, gen_opts);

        // Plugin manifest
        const manifest_content =
            \\const std = @import("std");
            \\const zmodu = @import("zmodu");
            \\
            \\pub const PluginEntry = struct {
            \\    name: []const u8,
            \\    version: []const u8,
            \\    license_key: ?[]const u8 = null,
            \\    init_fn: *const fn () anyerror!void,
            \\};
            \\
            \\pub var registry: std.StringHashMap(PluginEntry) = undefined;
            \\
            \\pub fn init(allocator: std.mem.Allocator) void {
            \\    registry = std.StringHashMap(PluginEntry).init(allocator);
            \\}
            \\
            \\pub fn register(name: []const u8, entry: PluginEntry) !void {
            \\    try registry.put(name, entry);
            \\    std.log.info("[Plugin] Registered: {s} v{s}", .{ name, entry.version });
            \\}
            \\
        ;
        const manifest_path = try allocator.print("{s}/manifest.zig", .{plugins_dir});
        defer allocator.free(manifest_path);
        try safeWrite(io, allocator, manifest_path, manifest_content, gen_opts);

        std.log.info("Marketing module group generated with {d} sub-modules, hot_reload/, and plugins/", .{marketing_subs.len});
    }

    // 5. Generate build.zig
    const build_zig = try generateBuildZig(allocator, sopts.project_name, scaffoldDbLinkOption(sopts.db_dsn));
    defer allocator.free(build_zig);
    const build_path = try allocator.print("{s}/build.zig", .{project_dir});
    defer allocator.free(build_path);
    try safeWrite(io, allocator, build_path, build_zig, gen_opts);

    // 6. Generate build.zig.zon
    const build_zon = try generateBuildZonImpl(allocator, sopts.project_name, null);
    defer allocator.free(build_zon);
    const zon_path = try allocator.print("{s}/build.zig.zon", .{project_dir});
    defer allocator.free(zon_path);
    try safeWrite(io, allocator, zon_path, build_zon, gen_opts);

    // 7. Generate src/env_settings.zig (APP_CONFIG.md convention helper) + main.zig
    const env_settings_path = try allocator.print("{s}/src/env_settings.zig", .{project_dir});
    defer allocator.free(env_settings_path);
    try safeWrite(io, allocator, env_settings_path, orm_tpl.env_settings_zig, gen_opts);

    const main_zig = try generateScaffoldMainZig(allocator, sopts.project_name, module_names.items, sopts);
    defer allocator.free(main_zig);
    const main_path = try allocator.print("{s}/src/main.zig", .{project_dir});
    defer allocator.free(main_path);
    try safeWrite(io, allocator, main_path, main_zig, gen_opts);

    // 8. Generate src/tests.zig
    const tests_zig = try generateScaffoldTestsZig(allocator, module_names.items, &module_map, scaffold_prefix_len);
    defer allocator.free(tests_zig);
    const tests_path = try allocator.print("{s}/src/tests.zig", .{project_dir});
    defer allocator.free(tests_path);
    try safeWrite(io, allocator, tests_path, tests_zig, gen_opts);

    // Customer DDL stays with the project so the first run can create tables.
    if (sopts.sql_path) |sql_path| {
        const schema_copy = std.Io.Dir.cwd().readFileAlloc(io, sql_path, allocator, std.Io.Limit.limited(100 * 1024 * 1024)) catch |err| {
            std.log.err("Cannot read SQL file '{s}': {s}", .{ sql_path, @errorName(err) });
            return err;
        };
        defer allocator.free(schema_copy);
        const schema_out = try allocator.print("{s}/schema.sql", .{project_dir});
        defer allocator.free(schema_out);
        try safeWrite(io, allocator, schema_out, schema_copy, gen_opts);
    }

    // 8.5 Generate test_api.sh — curl-based API smoke test
    var sh_buf: std.ArrayList(u8) = .empty;
    defer sh_buf.deinit(allocator);
    try sh_buf.appendSlice(allocator, "#!/bin/bash\nset -e\nPORT=${HTTP_PORT:-8080}\nBASE=\"http://localhost:$PORT/admin-api\"\nAUTH=()\nif [ -n \"${TOKEN:-}\" ]; then AUTH=(-H \"authorization: Bearer $TOKEN\"); fi\n\necho \"=== Health ===\"\ncurl -sf $BASE/health/live | grep -q UP && echo \"PASS\" || echo \"FAIL\"\n\n");
    for (module_names.items) |mod_name| {
        const var_name = try replaceChar(allocator, mod_name, '/', '_');
        defer allocator.free(var_name);
        const nest = try replaceChar(allocator, mod_name, '/', '/');
        defer allocator.free(nest);
        const grouped = module_map.get(mod_name);
        if (grouped) |mod_tables| {
            if (mod_tables.items.len > 1) {
                try sh_buf.print(allocator, "echo \"=== {s} ===\"\n", .{mod_name});
                for (mod_tables.items) |table| {
                    const route_table = if (scaffold_prefix_len > 0 and scaffold_prefix_len < table.name.len)
                        table.name[scaffold_prefix_len..]
                    else
                        table.name;
                    const body = try testApiCreateBody(allocator, table, sopts.tenant_column, table.name);
                    defer allocator.free(body);
                    try sh_buf.print(allocator, "echo \"  POST /{s}/{s}/create\"\nR=$(curl -sf -X POST $BASE/{s}/{s}/create \"${{AUTH[@]}}\" -H 'Content-Type: application/json' -d '{s}' 2>&1)\necho \"  $R\"\ncurl -sf $BASE/{s}/{s}/list \"${{AUTH[@]}}\" | head -c 80 && echo \"\"\n", .{ nest, route_table, nest, route_table, body, nest, route_table });
                }
                try sh_buf.print(allocator, "echo \"  PASS: {s}\"\n\n", .{mod_name});
                continue;
            }
        }
        const single_table = if (grouped) |mod_tables| (if (mod_tables.items.len == 1) mod_tables.items[0] else null) else null;
        const body = if (single_table) |table|
            try testApiCreateBody(allocator, table, sopts.tenant_column, var_name)
        else
            try allocator.print("{{\"name\":\"test_{s}\",\"tenant_id\":1}}", .{var_name});
        defer allocator.free(body);
        try sh_buf.print(allocator, "echo \"=== {s} ===\"\necho \"  POST /{s}/create\"\nR=$(curl -sf -X POST $BASE/{s}/create \"${{AUTH[@]}}\" -H 'Content-Type: application/json' -d '{s}' 2>&1)\necho \"  $R\"\ncurl -sf $BASE/{s}/list \"${{AUTH[@]}}\" | head -c 80 && echo \"\"\necho \"  PASS: {s}\"\n\n", .{ mod_name, nest, nest, body, nest, mod_name });
    }
    try sh_buf.appendSlice(allocator, "echo \"=== ALL PASS ===\"\n");
    const sh_path = try allocator.print("{s}/test_api.sh", .{project_dir});
    defer allocator.free(sh_path);
    try safeWrite(io, allocator, sh_path, sh_buf.items, gen_opts);

    // 9. Generate src/business/module.zig (skeleton)
    const biz_dir = try allocator.print("{s}/src/business", .{project_dir});
    defer allocator.free(biz_dir);
    try ensureDirGen(io, biz_dir, gen_opts);

    // Generate business/root.zig — placeholder, add your cross-module logic here
    var biz_root_buf: std.ArrayList(u8) = .empty;
    defer biz_root_buf.deinit(allocator);
    try biz_root_buf.appendSlice(allocator, "// Cross-module business logic — add your domain logic here.\n");
    try biz_root_buf.appendSlice(allocator, "// Example: pub const order_flow = @import(\"order_flow.zig\");\n");
    const biz_root = try biz_root_buf.toOwnedSlice(allocator);
    defer allocator.free(biz_root);
    const biz_root_path = try allocator.print("{s}/root.zig", .{biz_dir});
    defer allocator.free(biz_root_path);
    try safeWrite(io, allocator, biz_root_path, biz_root, gen_opts);

    // 10. Generate src/shared/ (shared kernel)
    const shared_dir = try allocator.print("{s}/src/shared", .{project_dir});
    defer allocator.free(shared_dir);
    try ensureDirGen(io, shared_dir, gen_opts);

    // shared/types.zig — cross-module shared types
    const shared_types = try allocator.print(
        \\//! Shared types — used across modules.
        \\
        \\pub const SortDir = enum {{ asc, desc }};
        \\
        \\pub const SortParam = struct {{
        \\    field: []const u8,
        \\    dir: SortDir = .asc,
        \\}};
        \\
        \\pub const DateRange = struct {{
        \\    start: ?i64 = null,
        \\    end: ?i64 = null,
        \\}};
        \\
    , .{});
    defer allocator.free(shared_types);
    const shared_types_path = try allocator.print("{s}/types.zig", .{shared_dir});
    defer allocator.free(shared_types_path);
    try safeWrite(io, allocator, shared_types_path, shared_types, gen_opts);

    // shared/errors.zig — unified error types
    const shared_errors = try allocator.print(
        \\//! Unified error types — used across modules.
        \\pub const AppError = error{{
        \\    NotFound,
        \\    AlreadyExists,
        \\    ValidationFailed,
        \\    Unauthorized,
        \\    Forbidden,
        \\    Conflict,
        \\}};
        \\
        \\/// Business error codes for API responses.
        \\pub const BizCode = enum(i32) {{
        \\    success = 0,
        \\    not_found = 404,
        \\    validation_failed = 422,
        \\    unauthorized = 401,
        \\    forbidden = 403,
        \\    conflict = 409,
        \\    server_error = 500,
        \\}};
        \\
    , .{});
    defer allocator.free(shared_errors);
    const shared_errors_path = try allocator.print("{s}/errors.zig", .{shared_dir});
    defer allocator.free(shared_errors_path);
    try safeWrite(io, allocator, shared_errors_path, shared_errors, gen_opts);

    // shared/response.zig — RuoYi-style API response helpers
    var shared_buf: std.ArrayList(u8) = .empty;
    defer shared_buf.deinit(allocator);
    try shared_buf.appendSlice(allocator, "//! RuoYi-style API response helpers\nconst std = @import(\"std\");\nconst http = @import(\"zmodu\").http;\nconst BizCode = @import(\"errors.zig\").BizCode;\n\n");
    try shared_buf.appendSlice(allocator, "pub fn wrapOk(ctx: *http.Context, value: anytype) !void {\n    const inner = try std.json.Stringify.valueAlloc(ctx.allocator, value, .{});\n    defer ctx.allocator.free(inner);\n    const json = try ctx.allocator.print( \"{{\\\"code\\\":0,\\\"msg\\\":\\\"\\\",\\\"data\\\":{s}}}\", .{inner});\n    defer ctx.allocator.free(json);\n    try ctx.json(200, json);\n}\n\n");
    try shared_buf.appendSlice(allocator, "pub fn wrapList(ctx: *http.Context, result: anytype) !void {\n    const inner = try std.json.Stringify.valueAlloc(ctx.allocator, result.items, .{});\n    defer ctx.allocator.free(inner);\n    const json = try ctx.allocator.print( \"{{\\\"code\\\":0,\\\"msg\\\":\\\"\\\",\\\"data\\\":{{\\\"list\\\":{s},\\\"total\\\":{d}}}}}\", .{ inner, result.total });\n    defer ctx.allocator.free(json);\n    try ctx.json(200, json);\n}\n\n");
    // A plain string literal, not a format string: `{{`/`}}` would reach the
    // response body verbatim and produce JSON no parser accepts (the three
    // helpers above escape them because they *are* format strings).
    try shared_buf.appendSlice(allocator, "pub fn wrapSuccess(ctx: *http.Context) !void {\n    try ctx.json(200, \"{\\\"code\\\":0,\\\"msg\\\":\\\"\\\",\\\"data\\\":null}\");\n}\n\n");
    try shared_buf.appendSlice(allocator, "pub fn wrapErr(ctx: *http.Context, code: BizCode, errmsg: []const u8) !void {\n    const msg_json = try std.json.Stringify.valueAlloc(ctx.allocator, errmsg, .{});\n    defer ctx.allocator.free(msg_json);\n    const json = try ctx.allocator.print(\"{{\\\"code\\\":{d},\\\"msg\\\":{s},\\\"data\\\":null}}\", .{ @backingInt(code), msg_json });\n    defer ctx.allocator.free(json);\n    try ctx.json(200, json);\n}\n");
    const shared_response = try shared_buf.toOwnedSlice(allocator);
    defer allocator.free(shared_response);
    const shared_response_path = try allocator.print("{s}/response.zig", .{shared_dir});
    defer allocator.free(shared_response_path);
    try safeWrite(io, allocator, shared_response_path, shared_response, gen_opts);

    // No shared/events.zig: each module ships its own `<Module>Event` union in
    // service.zig (the publish() call sites use), and main.zig wires one
    // typed ThreadSafeEventBus per module. A second, unused catalog file
    // drifted from both and confused more than it helped.

    // 11. Generate .env.example (keys aligned with docs/guide/APP_CONFIG.md)
    const env_driver = scaffoldSqlDialect(sopts.db_dsn);
    const env_sqlite = if (std.mem.eql(u8, env_driver, "sqlite")) "app.db" else ":memory:";
    const env_port = if (std.mem.eql(u8, env_driver, "postgres")) "5432" else "3306";
    const env_example = try allocator.print(
        \\# Standard application env — docs/guide/APP_CONFIG.md
        \\# Process does not auto-load this file; export or inject via orchestration.
        \\
        \\# Database (sqlx; same connection keys for zent)
        \\DB_DRIVER={s}
        \\DB_HOST=127.0.0.1
        \\DB_PORT={s}
        \\DB_USER=root
        \\DB_PASS=
        \\DB_NAME=heysen
        \\DB_SQLITE={s}
    , .{ env_driver, env_port, env_sqlite });
    defer allocator.free(env_example);
    const env_example_rest =
        \\DB_MAX_OPEN=10
        \\DB_MAX_IDLE=5
        \\DB_MAX_WAIT_MS=5000
        \\DB_MAX_LIFETIME_SECS=3600
        \\DB_MAX_IDLE_SECS=300
        \\DB_QUERY_TIMEOUT_MS=30000
        \\
        \\# zent ConnPool (when using zent; ZENT_POOL_PRESET=production ≈ productionRecommended)
        \\# ZENT_POOL_PRESET=default
        \\# ZENT_POOL_MIN=1
        \\# ZENT_POOL_MAX=8
        \\# ZENT_POOL_MAX_WAIT_MS=0
        \\# ZENT_POOL_HEALTH_CHECK_ON_BORROW=true
        \\# ZENT_POOL_HEALTH_CHECK_INTERVAL_MS=5000   # zent >=1.1; 0 = ping every borrow
        \\# ZENT_POOL_PRESERVE_PREPARED_ON_RESET=false # zent >=1.2; PG only, stable search_path/role/no TEMP/DDL
        \\
        \\# Redis / cache
        \\REDIS_HOST=127.0.0.1
        \\REDIS_PORT=6379
        \\REDIS_PASSWORD=
        \\REDIS_DB=0
        \\REDIS_POOL_SIZE=100
        \\# REDIS_URL=
        \\CACHE_PREFIX=
        \\
        \\# AI (generated main reads these with --with-aichat / --with-agent)
        \\AI_BASE_URL=
        \\AI_API_KEY=
        \\AI_MODEL=deepseek-v4-flash
        \\
        \\# HTTP / auth (Server.fromEnv-compatible)
        \\HTTP_PORT=8080
        \\HTTP_MAX_BODY=8388608
        \\HTTP_MAX_CONNECTIONS=4096
        \\HTTP_HEADER_TIMEOUT_MS=10000
        \\HTTP_IDLE_TIMEOUT_MS=0
        \\HTTP_BODY_TIMEOUT_MS=30000
        \\HTTP_RESPONSE_WRITE_TIMEOUT_MS=30000
        \\HTTP_REQUEST_TIMEOUT_MS=30000
        \\WS_WRITE_TIMEOUT_MS=0
        \\HTTP_SOCKET_BUFFER_BYTES=2048
        \\JWT_SECRET=                      # required with --with-auth; generate 32+ random bytes (e.g. openssl rand -hex 32)
        \\
        \\# Cluster (ClusterBootstrap — leave CLUSTER_NODE_ID empty to disable)
        \\# CLUSTER_NODE_ID=n1
        \\# CLUSTER_PORT=9000
        \\# CLUSTER_PEERS=n2@10.0.0.2:9001,n3@10.0.0.3:9002
        \\# CLUSTER_RAFT_SIZE=3
        \\# CLUSTER_SECRET=                    # 64 hex chars; prefer SecretsManager
        \\# CLUSTER_OWN_KEY=
        \\# CLUSTER_ALLOW_SHARED_SECRET=false
        \\# CLUSTER_ALLOW_UNAUTH=false
        \\# CLUSTER_SNAPSHOT_THRESHOLD=1024
        \\# CLUSTER_OUTBOUND_QUEUE=1024
        \\# CLUSTER_OUTBOUND_DRAIN_BATCH=64
        \\# CLUSTER_OUTBOUND_OVERFLOW=drop_oldest
        \\# CLUSTER_REDISCOVER_MS=5000
        \\# CLUSTER_SRV_DOMAIN=
        \\# CLUSTER_AUTO_MESH_BUS=true
        \\# CLUSTER_BUS_CONNECT_TIMEOUT_MS=5000
        \\
        \\# Agent Distribution
        \\AGENT_LEVEL=2
        \\AGENT_SETTLE_DAYS=7
        \\AGENT_SELF_BUY=false
        \\AGENT_FIRST_RATE=10
        \\AGENT_SECOND_RATE=5
        \\
        \\# Order
        \\ORDER_CLOSE_DAYS=3
        \\ORDER_RECEIVE_DAYS=7
        \\ORDER_REFUND_DAYS=7
        \\
    ;
    const env_full = try std.mem.concat(allocator, u8, &.{ env_example, "\n", env_example_rest });
    defer allocator.free(env_full);
    const env_path = try allocator.print("{s}/.env.example", .{project_dir});
    defer allocator.free(env_path);
    try safeWrite(io, allocator, env_path, env_full, gen_opts);

    // 11. Generate AGENTS.md — AI development guide
    const agents_md = try generateAgentsMd(allocator, io, project_dir, sopts.project_name);
    defer allocator.free(agents_md);
    const agents_path = try allocator.print("{s}/AGENTS.md", .{project_dir});
    defer allocator.free(agents_path);
    try safeWrite(io, allocator, agents_path, agents_md, gen_opts);

    // 12. Generate .claude/prompts/ directory with AI task templates
    const ai_dir = try allocator.print("{s}/.claude/prompts", .{project_dir});
    defer allocator.free(ai_dir);
    try ensureDirGen(io, ai_dir, gen_opts);

    const add_mod_prompt =
        \\# Add a new module
        \\
        \\## Files to create (src/modules/<name>/)
        \\1. module.zig — lifecycle + barrel re-exports + health checks
        \\2. model.zig — pub const X = struct { pub const sql_table_name, fields };
        \\3. persistence.zig — XRepo() accessors returning data.Repository(T)
        \\4. service.zig — XService with CRUD + EventBus(T)
        \\5. api.zig — XApi with `pub const routes` and handlers `fn (ctx, self: *State)`
        \\
        \\## Wiring (src/main.zig)
        \\- Import: const <name> = @import("modules/<name>/module.zig");
        \\- Persistence: var <name>_p = <name>.persistence.XPersistence.init(backend);
        \\- Service: var <name>_svc = <name>.service.XService.init(&<name>_p);
        \\- API: var <name>_api = <name>.api.XApi.init(&<name>_svc);
        \\- Routes: try admin.mount(<name>.api.XApi, &<name>_api);
        \\- Lifecycle: .build(.{ ..., <name>, ... })
        \\- Check: zmodu doctor && zmodu harden
        \\
    ;
    const amp_path = try allocator.print("{s}/add_module.md", .{ai_dir});
    defer allocator.free(amp_path);
    try safeWrite(io, allocator, amp_path, add_mod_prompt, gen_opts);

    const ctx_prompt = std.fmt.comptimePrint(
        \\# Project AI Context
        \\
        \\## Stack
        \\- Framework: zmodu v{s} (Zig 0.17)
        \\- Database: MySQL/PostgreSQL/SQLite via sqlx
        \\- HTTP: zmodu.http.Server (async fiber-based)
        \\
        \\## Conventions
        \\- Domain imports: const http = zmodu.http; const data = zmodu.data;
        \\- Module lifecycle: init() → deinit() (reverse dependency order)
        \\- API: `pub const routes` + `Router.mountAll`; handlers take `self: *State`. Identity from JWT attrs.
        \\- ORM: data.Repository(T) returned by persistence Repo accessors
        \\- Health: registerHealthChecks() + HealthEndpoint in main.zig
        \\
    , .{ZMODU_VERSION});
    const ctx_path = try allocator.print("{s}/context.md", .{ai_dir});
    defer allocator.free(ctx_path);
    try safeWrite(io, allocator, ctx_path, ctx_prompt, gen_opts);

    // 12b. Generate .life/ — project digital life system
    try generateLifeDir(io, allocator, project_dir, sopts.project_name, tables.len, module_names.items.len, gen_opts);

    // 12c. Generate src/plugins/ — stub plugin directory + manifest
    const plugins_dir = try allocator.print("{s}/src/plugins", .{project_dir});
    defer allocator.free(plugins_dir);
    try ensureDirGen(io, plugins_dir, gen_opts);
    const pmf_path = try allocator.print("{s}/manifest.json", .{plugins_dir});
    defer allocator.free(pmf_path);
    try safeWrite(io, allocator, pmf_path, "{\n  \"stubs\": []\n}\n", gen_opts);

    if (sopts.with_redis) {
        const rd_dir = try allocator.print("{s}/redis", .{plugins_dir});
        defer allocator.free(rd_dir);
        try ensureDirGen(io, rd_dir, gen_opts);
        const rd_path = try allocator.print("{s}/stub.zig", .{rd_dir});
        defer allocator.free(rd_path);
        try safeWrite(io, allocator, rd_path,
            \\// Redis plugin — STUB | Priority: P2
            \\// Implement: redis_client.zig with SET/GET/DEL/EXPIRE/PUBLISH/SUBSCRIBE
            \\pub const RedisPlugin = struct {
            \\    pub fn connect(host: []const u8, port: u16) !RedisPlugin { _ = host; _ = port; return error.NotImplemented; }
            \\    pub fn set(key: []const u8, value: []const u8, ttl_sec: u64) !void { _ = key; _ = value; _ = ttl_sec; return error.NotImplemented; }
            \\    pub fn get(key: []const u8) !?[]const u8 { _ = key; return error.NotImplemented; }
            \\    pub fn del(key: []const u8) !void { _ = key; return error.NotImplemented; }
            \\};
        , gen_opts);
    }
    if (sopts.with_websocket) {
        try generateImModule(io, allocator, project_dir, gen_opts);
    }
    if (sopts.with_aichat) {
        try generateAiChatModule(io, allocator, project_dir, gen_opts);
    }
    if (sopts.with_agent) {
        try generateAgentModule(io, allocator, project_dir, tables, gen_opts);
    }
    if (sopts.with_web4) {
        try generateWeb4Module(io, allocator, project_dir, gen_opts);
    }

    try appendOptionalModuleSchemas(io, allocator, project_dir, sopts, gen_opts);

    // 13. Generate agent skills (.agents/skills) + AI templates / dev loop
    try generateAgentSkills(io, allocator, project_dir, gen_opts);
    try generateAiScaffolding(io, allocator, project_dir, gen_opts);

    if (!sopts.dry_run) {
        formatGeneratedTree(io, allocator, project_dir);
        try finalizeBuildZigZonFingerprint(io, allocator, sopts.project_name, zon_path);

        // Save SHA256 hashes of all generated files for incremental support
        saveGeneratedHashes(io, allocator, project_dir, &manifest, &written) catch |err| {
            std.log.warn("Could not save generated hashes: {}", .{err});
        };
    }

    std.log.info("Scaffold complete: {d} tables → {d} modules in '{s}'", .{ tables.len, module_names.items.len, project_dir });
    std.log.info("  cd {s} && zig build run", .{project_dir});
}

/// Record in `.zmodu/generated_hashes.json` the files this command generated.
/// Hashes are read back from disk (not taken from the content handed to
/// `safeWrite`) because `formatGeneratedTree` rewrites files after the write.
/// Entries from the previous manifest carry over so a later run still
/// recognises the files this one did not touch; entries are sorted by path to
/// keep the file byte-stable across runs.
fn saveGeneratedHashes(
    io: std.Io,
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    previous: *const std.StringHashMap([64]u8),
    written: *const WrittenFiles,
) !void {
    if (written.paths.items.len == 0) return;

    var entries = std.ArrayList(incremental.HashEntry).empty;
    defer entries.deinit(allocator);

    // Path slices are borrowed from `previous` and `written` — both outlive this
    // call — so only the hash values are copied here.
    var seen = std.StringHashMap(usize).init(allocator);
    defer seen.deinit();

    var iter = previous.iterator();
    while (iter.next()) |kv| {
        seen.put(kv.key_ptr.*, entries.items.len) catch continue;
        try entries.append(allocator, .{ .path = kv.key_ptr.*, .hash = kv.value_ptr.* });
    }

    for (written.paths.items) |path| {
        const key = manifestKey(path, project_dir) orelse continue;
        var full_buf: [std.fs.max_path_bytes]u8 = undefined;
        const full = std.fmt.bufPrint(&full_buf, "{s}/{s}", .{ project_dir, key }) catch continue;
        const content = Io.Dir.cwd().readFileAlloc(io, full, allocator, Io.Limit.limited(10 * 1024 * 1024)) catch continue;
        defer allocator.free(content);
        const hash = incremental.sha256Hex(content);

        if (seen.get(key)) |idx| {
            entries.items[idx].hash = hash;
        } else {
            seen.put(key, entries.items.len) catch continue;
            try entries.append(allocator, .{ .path = key, .hash = hash });
        }
    }

    std.mem.sort(incremental.HashEntry, entries.items, {}, struct {
        fn lt(_: void, a: incremental.HashEntry, b: incremental.HashEntry) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lt);

    incremental.saveManifest(allocator, io, project_dir, entries.items, ZMODU_VERSION) catch |err| {
        std.log.warn("Failed to save hash manifest: {}", .{err});
    };
}

fn generateAiChatModule(io: std.Io, allocator: std.mem.Allocator, project_dir: []const u8, gen_opts: GenOptions) !void {
    const dir = try allocator.print("{s}/src/modules/ai/chat", .{project_dir});
    defer allocator.free(dir);
    try ensureDirGen(io, dir, gen_opts);

    // ── module.zig ──
    const mod_path = try allocator.print("{s}/module.zig", .{dir});
    defer allocator.free(mod_path);
    try safeWrite(io, allocator, mod_path,
        \\//! AI Chat module — LLM-powered conversations
        \\const std = @import("std");
        \\const zmodu = @import("zmodu");
        \\pub const info = zmodu.api.Module{
        \\    .name = "ai/chat", .description = "AI chat module",
        \\    .dependencies = &.{}, .is_internal = false,
        \\};
        \\pub fn init() !void { std.log.info("[ai/chat] ready", .{}); }
        \\pub fn deinit() void {}
        \\pub fn registerHealthChecks(e: *zmodu.HealthEndpoint) !void {
        \\    try e.registerCheck("ai/chat", "AI chat", zmodu.HealthEndpoint.alwaysUp);
        \\}
        \\pub const model = @import("model.zig");
        \\pub const persistence = @import("persistence.zig");
        \\pub const service = @import("service.zig");
        \\pub const api = @import("api.zig");
        \\pub const sse = @import("sse.zig");
        \\pub const provider = @import("provider.zig");
    , gen_opts);

    // ── model.zig ──
    const model_path = try allocator.print("{s}/model.zig", .{dir});
    defer allocator.free(model_path);
    try safeWrite(io, allocator, model_path,
        \\pub const AiConversation = struct {
        \\    pub const sql_table_name: []const u8 = "ai_conversation";
        \\    pub const sql_tenant_column: ?[]const u8 = "tenant_id";
        \\    id: ?i64 = null, tenant_id: i64 = 0, user_id: i64, title: []const u8, model: []const u8 = "deepseek-v4-flash",
        \\    system_prompt: ?[]const u8 = null, total_tokens: i64 = 0,
        \\    created_at: i64, updated_at: i64,
        \\};
        \\pub const AiMessage = struct {
        \\    pub const sql_table_name: []const u8 = "ai_message";
        \\    id: ?i64 = null, conversation_id: i64, role: []const u8, content: []const u8,
        \\    tokens: i64 = 0, created_at: i64,
        \\};
    , gen_opts);

    const chat_schema_path = try allocator.print("{s}/schema.sql", .{dir});
    defer allocator.free(chat_schema_path);
    const chat_schema = try generateAiChatSchemaSql(allocator, gen_opts.sql_dialect);
    defer allocator.free(chat_schema);
    try safeWrite(io, allocator, chat_schema_path, chat_schema, gen_opts);

    // ── persistence.zig ──
    const pers_path = try allocator.print("{s}/persistence.zig", .{dir});
    defer allocator.free(pers_path);
    try safeWrite(io, allocator, pers_path,
        \\const std = @import("std");
        \\const data = @import("zmodu").data;
        \\const model = @import("model.zig");
        \\pub const AiChatPersistence = struct {
        \\    backend: data.SqlxBackend, orm: data.orm.Orm(data.SqlxBackend),
        \\    pub fn init(b: data.SqlxBackend) AiChatPersistence { return .{ .backend = b, .orm = .{ .backend = b } }; }
        \\    pub fn convRepo(self: *AiChatPersistence) data.Repository(model.AiConversation) { return .{ .orm = &self.orm }; }
        \\    pub fn msgRepo(self: *AiChatPersistence) data.Repository(model.AiMessage) { return .{ .orm = &self.orm }; }
        \\    /// Messages belong to their conversation: bulk-delete them first so
        \\    /// a deleted conversation leaves no orphaned history behind.
        \\    pub fn deleteMessagesByConversation(self: *AiChatPersistence, conv_id: i64) !u64 {
        \\        var args = [_]data.sqlx.Value{.{ .int = conv_id }};
        \\        const res = try self.backend.exec("DELETE FROM ai_message WHERE conversation_id = ?", &args);
        \\        return res.rows_affected;
        \\    }
        \\};
    , gen_opts);

    // ── provider.zig ──
    const prov_path = try allocator.print("{s}/provider.zig", .{dir});
    defer allocator.free(prov_path);
    try safeWrite(io, allocator, prov_path,
        \\//! @initialized by zmodu — AI may modify freely
        \\const zmodu = @import("zmodu");
        \\pub const AiProvider = zmodu.ai.AiProvider;
        \\pub const ChatMsg = zmodu.ai.AiProvider.ChatMsg;
        \\pub const ChatResponse = zmodu.ai.AiProvider.ChatResponse;
    , gen_opts);

    // ── sse.zig ──
    const sse_path = try allocator.print("{s}/sse.zig", .{dir});
    defer allocator.free(sse_path);
    try safeWrite(io, allocator, sse_path,
        \\//! @initialized by zmodu — AI may modify freely
        \\const zmodu = @import("zmodu");
        \\pub const SseWriter = zmodu.http.SseWriter;
    , gen_opts);

    // ── service.zig ──
    const svc_path = try allocator.print("{s}/service.zig", .{dir});
    defer allocator.free(svc_path);
    try safeWrite(io, allocator, svc_path,
        \\const std = @import("std");
        \\const zmodu = @import("zmodu");
        \\const data = zmodu.data;
        \\const model = @import("model.zig");
        \\const persistence = @import("persistence.zig");
        \\const provider_mod = @import("provider.zig");
        \\const sse_mod = @import("sse.zig");
        \\pub const AiChatService = struct {
        \\    allocator: std.mem.Allocator,
        \\    persistence: *persistence.AiChatPersistence,
        \\    provider: ?*provider_mod.AiProvider = null,
        \\    memory: ?*zmodu.ai.MemoryStore = null,
        \\    quota: ?*zmodu.ai.TokenQuota = null,
        \\    system_prompt: ?[]const u8 = null,
        \\    max_context: usize = 20,
        \\    context_limit: usize = 128000,
        \\    pub fn init(a: std.mem.Allocator, p: *persistence.AiChatPersistence) AiChatService {
        \\        return .{ .allocator = a, .persistence = p };
        \\    }
        \\    pub fn setProvider(self: *AiChatService, p: *provider_mod.AiProvider) void { self.provider = p; }
        \\    pub fn setMemory(self: *AiChatService, m: *zmodu.ai.MemoryStore) void { self.memory = m; }
        \\    pub fn setQuota(self: *AiChatService, q: *zmodu.ai.TokenQuota) void { self.quota = q; }
        \\    pub fn setSystemPrompt(self: *AiChatService, sp: []const u8) void { self.system_prompt = sp; }
        \\    /// Send message with multi-turn context. Uses chatStream when `sse` is set.
        \\    pub fn send(self: *AiChatService, conv_id: i64, user_id: i64, tenant_id: i64, content: []const u8, sse: ?*sse_mod.SseWriter) !model.AiMessage {
        \\        var msg_repo = self.persistence.msgRepo();
        \\        const now = zmodu.Time.wallClockSeconds(self.persistence.backend.client.io);
        \\        const prov = self.provider orelse return error.NoProvider;
        \\        var history = try self.getContext(conv_id);
        \\        defer {
        \\            for (history.items) |h| { self.allocator.free(h.role); self.allocator.free(h.content); }
        \\            history.deinit(self.allocator);
        \\        }
        \\        _ = try msg_repo.insert(.{ .id = null, .conversation_id = conv_id, .role = "user", .content = content, .created_at = now });
        \\        var memories = std.ArrayList([]const u8).empty;
        \\        defer {
        \\            for (memories.items) |m| self.allocator.free(m);
        \\            memories.deinit(self.allocator);
        \\        }
        \\        if (self.memory) |mem| {
        \\            if (try mem.recallBlockAlloc(self.allocator, tenant_id, user_id, "user:pref", 8)) |block| {
        \\                errdefer self.allocator.free(block);
        \\                try memories.append(self.allocator, block);
        \\            }
        \\        }
        \\        const msgs = try provider_mod.AiProvider.buildMessages(
        \\            self.allocator,
        \\            self.system_prompt,
        \\            memories.items,
        \\            history.items,
        \\            content,
        \\        );
        \\        defer self.allocator.free(msgs);
        \\        var call_msgs = msgs;
        \\        var slim_owned: ?[]provider_mod.ChatMsg = null;
        \\        defer if (slim_owned) |s| self.allocator.free(s);
        \\        if (!prov.fitsBudget(msgs, self.context_limit)) {
        \\            const summary = try self.summarizeHistory(conv_id);
        \\            defer self.allocator.free(summary);
        \\            const summary_prefix = try self.allocator.print( "Previous conversation: {s}", .{summary});
        \\            defer self.allocator.free(summary_prefix);
        \\            const slim_history = &[_]provider_mod.ChatMsg{
        \\                .{ .role = "system", .content = summary_prefix },
        \\            };
        \\            slim_owned = try provider_mod.AiProvider.buildMessages(
        \\                self.allocator, self.system_prompt, memories.items, slim_history, content,
        \\            );
        \\            call_msgs = slim_owned.?;
        \\        }
        \\        var resp = if (sse) |s|
        \\            try prov.chatStream(call_msgs, .{}, s, struct {
        \\                fn onDelta(ctx: *anyopaque, d: provider_mod.AiProvider.StreamDelta) anyerror!void {
        \\                    const writer: *sse_mod.SseWriter = @ptrCast(@alignCast(ctx));
        \\                    if (d.content_delta) |c| try writer.send("delta", c);
        \\                    if (d.done) try writer.send("done", "");
        \\                }
        \\            }.onDelta)
        \\        else
        \\            try prov.chat(call_msgs);
        \\        defer prov.freeResponse(&resp);
        \\        if (self.quota) |q| {
        \\            try q.record(tenant_id, resp.prompt_tokens, resp.completion_tokens);
        \\        }
        \\        const saved = try msg_repo.insert(.{ .id = null, .conversation_id = conv_id, .role = "assistant", .content = resp.content, .tokens = @intCast(resp.completion_tokens), .created_at = now });
        \\        if (self.memory) |mem| {
        \\            if (tenant_id > 0 and user_id > 0) try mem.remember("user:pref:last", content, tenant_id, user_id);
        \\        }
        \\        if (sse) |s| try s.send("message", resp.content);
        \\        return saved;
        \\    }
        \\    /// Load recent conversation history as ChatMsg array (multi-turn context).
        \\    /// Override for filtered DB query in production.
        \\    pub fn getContext(self: *AiChatService, conv_id: i64) !std.ArrayList(provider_mod.ChatMsg) {
        \\        var list = std.ArrayList(provider_mod.ChatMsg).empty;
        \\        errdefer {
        \\            for (list.items) |h| { self.allocator.free(h.role); self.allocator.free(h.content); }
        \\            list.deinit(self.allocator);
        \\        }
        \\        var repo = self.persistence.msgRepo();
        \\        var page = try repo.findPageFiltered(self.persistence.backend.allocator, "WHERE conversation_id = ?", &.{.{ .int = conv_id }}, 0, self.max_context);
        \\        defer page.deinit(self.persistence.backend.allocator);
        \\        for (page.items) |msg| {
        \\            const role = try self.allocator.dupe(u8, msg.role);
        \\            errdefer self.allocator.free(role);
        \\            const content = try self.allocator.dupe(u8, msg.content);
        \\            errdefer self.allocator.free(content);
        \\            try list.append(self.allocator, .{
        \\                .role = role,
        \\                .content = content,
        \\            });
        \\        }
        \\        // findPageFiltered is newest-first; the model needs chronological turns.
        \\        std.mem.reverse(provider_mod.ChatMsg, list.items);
        \\        return list;
        \\    }
        \\    /// Summarize conversation history when over token budget.
        \\    pub fn summarizeHistory(self: *AiChatService, conv_id: i64) ![]const u8 {
        \\        var repo = self.persistence.msgRepo();
        \\        var page = try repo.findPageFiltered(self.persistence.backend.allocator, "WHERE conversation_id = ?", &.{.{ .int = conv_id }}, 0, 50);
        \\        defer page.deinit(self.persistence.backend.allocator);
        \\        var buf = std.ArrayList(u8).empty;
        \\        errdefer buf.deinit(self.allocator);
        \\        try buf.appendSlice(self.allocator, "Summary of conversation: ");
        \\        var i = page.items.len;
        \\        while (i > 0) {
        \\            i -= 1;
        \\            const item = page.items[i];
        \\            try buf.appendSlice(self.allocator, "[");
        \\            try buf.appendSlice(self.allocator, item.role);
        \\            try buf.appendSlice(self.allocator, "]: ");
        \\            // Truncate long messages in summary
        \\            const max_len = @min(item.content.len, 200);
        \\            try buf.appendSlice(self.allocator, item.content[0..max_len]);
        \\            if (item.content.len > 200) try buf.appendSlice(self.allocator, "...");
        \\            try buf.appendSlice(self.allocator, " | ");
        \\        }
        \\        return buf.toOwnedSlice(self.allocator);
        \\    }
        \\    pub fn getHistory(self: *AiChatService, conv_id: i64, page: usize, size: usize) !data.orm.PageResult(model.AiMessage) {
        \\        var repo = self.persistence.msgRepo();
        \\        return try repo.findPageFiltered(self.persistence.backend.allocator, "WHERE conversation_id = ?", &.{.{ .int = conv_id }}, page, size);
        \\    }
        \\    pub fn getConversations(self: *AiChatService, tenant_id: i64, user_id: i64, page: usize, size: usize) !data.orm.PageResult(model.AiConversation) {
        \\        var repo = self.persistence.convRepo();
        \\        return try repo.findPageFilteredForTenant("tenant_id", self.persistence.backend.allocator, tenant_id, "user_id = ?", &.{.{ .int = user_id }}, page, size);
        \\    }
        \\    pub fn ownsConversation(self: *AiChatService, tenant_id: i64, conv_id: i64, user_id: i64) !bool {
        \\        var repo = self.persistence.convRepo();
        \\        var page = try repo.findPageFilteredForTenant("tenant_id", self.persistence.backend.allocator, tenant_id, "id = ? AND user_id = ?", &.{ .{ .int = conv_id }, .{ .int = user_id } }, 1, 1);
        \\        defer page.deinit(self.persistence.backend.allocator);
        \\        return page.items.len > 0;
        \\    }
        \\    pub fn createConversation(self: *AiChatService, tenant_id: i64, user_id: i64, title: []const u8) !model.AiConversation {
        \\        var repo = self.persistence.convRepo();
        \\        const now = zmodu.Time.wallClockSeconds(self.persistence.backend.client.io);
        \\        return try repo.insertUnscoped(.{ .id = null, .tenant_id = tenant_id, .user_id = user_id, .title = title, .created_at = now, .updated_at = now });
        \\    }
        \\    /// Delete a conversation and its messages. Returns false when the id
        \\    /// matched nothing in this tenant, so the caller answers 404 instead of
        \\    /// a hollow success. The conversation row is tenant-scoped: an unscoped
        \\    /// delete would be a compile error on `sql_tenant_column`.
        \\    pub fn deleteConversation(self: *AiChatService, tenant_id: i64, id: i64) !bool {
        \\        var repo = self.persistence.convRepo();
        \\        const deleted = try repo.deleteForTenant("tenant_id", tenant_id, id);
        \\        if (deleted == 0) return false;
        \\        _ = try self.persistence.deleteMessagesByConversation(id);
        \\        return true;
        \\    }
        \\    pub fn validateMessage(_: *AiChatService, content: []const u8) !void { if (content.len == 0) return error.ValidationFailed; }
        \\};
    , gen_opts);

    // ── api.zig ──
    const api_path = try allocator.print("{s}/api.zig", .{dir});
    defer allocator.free(api_path);
    try safeWrite(io, allocator, api_path,
        \\const std = @import("std");
        \\const http = @import("zmodu").http;
        \\const service = @import("service.zig");
        \\const model = @import("model.zig");
        \\const R = @import("../../../shared/response.zig");
        \\const sse_mod = @import("sse.zig");
        \\pub const AiChatApi = struct {
        \\    service: *service.AiChatService,
        \\
        \\    pub const module_name = "ai-chat";
        \\    pub const nest = .{ "ai", "chat" };
        \\    pub const State = @This();
        \\
        \\    pub fn init(s: *service.AiChatService) AiChatApi { return .{ .service = s }; }
        \\
        \\    pub const routes = [_]http.RouteSpec(State){
        \\        .{ .method = .POST, .path = "send", .handler = sendMessage },
        \\        .{ .method = .POST, .path = "stream", .handler = streamMessage },
        \\        .{ .method = .GET, .path = "conversations", .handler = listConversations },
        \\        .{ .method = .GET, .path = "messages", .handler = listMessages },
        \\        .{ .method = .POST, .path = "conversations", .handler = createConversation },
        \\        .{ .method = .DELETE, .path = "conversations", .handler = deleteConversation },
        \\    };
        \\
        \\    fn requireTenant(ctx: *http.Context) !?i64 {
        \\        const raw = ctx.tenantId() orelse {
        \\            try R.wrapErr(ctx, .unauthorized, "tenant required");
        \\            return null;
        \\        };
        \\        const tid = std.fmt.parseInt(i64, raw, 10) catch {
        \\            try R.wrapErr(ctx, .unauthorized, "tenant required");
        \\            return null;
        \\        };
        \\        if (tid <= 0) {
        \\            try R.wrapErr(ctx, .unauthorized, "tenant required");
        \\            return null;
        \\        }
        \\        return tid;
        \\    }
        \\    fn sendMessage(ctx: *http.Context, self: *State) !void {
        \\        const tenant_id = (try requireTenant(ctx)) orelse return;
        \\        const user_id = ctx.userIdInt(i64) orelse {
        \\            try R.wrapErr(ctx, .unauthorized, "user required");
        \\            return;
        \\        };
        \\        const content = ctx.body orelse { try R.wrapErr(ctx, .validation_failed, "empty body"); return; };
        \\        const conv_id = ctx.queryInt(i64, "conversationId", 0);
        \\        if (conv_id == 0) { try R.wrapErr(ctx, .validation_failed, "missing conversationId"); return; }
        \\        if (!(try self.service.ownsConversation(tenant_id, conv_id, user_id))) {
        \\            try R.wrapErr(ctx, .not_found, "not found");
        \\            return;
        \\        }
        \\        const result = self.service.send(conv_id, user_id, tenant_id, content, null) catch { try R.wrapErr(ctx, .server_error, "AI error"); return; };
        \\        try R.wrapOk(ctx, result);
        \\    }
        \\    /// SSE streaming: `SseWriter.init` flushes the response head, so from
        \\    /// there on errors can only ride the stream (`sse.sendError`), no
        \\    /// longer the JSON envelope. Validation therefore happens before it.
        \\    fn streamMessage(ctx: *http.Context, self: *State) !void {
        \\        const tenant_id = (try requireTenant(ctx)) orelse return;
        \\        const user_id = ctx.userIdInt(i64) orelse {
        \\            try R.wrapErr(ctx, .unauthorized, "user required");
        \\            return;
        \\        };
        \\        const content = ctx.body orelse { try R.wrapErr(ctx, .validation_failed, "empty body"); return; };
        \\        const conv_id = ctx.queryInt(i64, "conversationId", 0);
        \\        if (conv_id == 0) { try R.wrapErr(ctx, .validation_failed, "missing conversationId"); return; }
        \\        if (!(try self.service.ownsConversation(tenant_id, conv_id, user_id))) {
        \\            try R.wrapErr(ctx, .not_found, "not found");
        \\            return;
        \\        }
        \\        var sse = try sse_mod.SseWriter.init(ctx);
        \\        _ = self.service.send(conv_id, user_id, tenant_id, content, &sse) catch {
        \\            try sse.sendError("AI error");
        \\            try sse.done();
        \\            return;
        \\        };
        \\        try sse.done();
        \\    }
        \\    fn listConversations(ctx: *http.Context, self: *State) !void {
        \\        const tenant_id = (try requireTenant(ctx)) orelse return;
        \\        const page = ctx.queryInt(usize, "pageNo", 1);
        \\        var size = ctx.queryInt(usize, "pageSize", 10);
        \\        if (size == 0) size = 10;
        \\        size = @min(size, 100);
        \\        const user_id = ctx.userIdInt(i64) orelse {
        \\            try R.wrapErr(ctx, .unauthorized, "user required");
        \\            return;
        \\        };
        \\        var r = try self.service.getConversations(tenant_id, user_id, page, size);
        \\        defer r.deinit(self.service.persistence.backend.allocator);
        \\        try R.wrapList(ctx, r);
        \\    }
        \\    fn listMessages(ctx: *http.Context, self: *State) !void {
        \\        const tenant_id = (try requireTenant(ctx)) orelse return;
        \\        const cid = ctx.queryInt(i64, "conversationId", 0);
        \\        const user_id = ctx.userIdInt(i64) orelse {
        \\            try R.wrapErr(ctx, .unauthorized, "user required");
        \\            return;
        \\        };
        \\        if (!(try self.service.ownsConversation(tenant_id, cid, user_id))) {
        \\            try R.wrapErr(ctx, .not_found, "not found");
        \\            return;
        \\        }
        \\        const page = ctx.queryInt(usize, "pageNo", 1);
        \\        var size = ctx.queryInt(usize, "pageSize", 20);
        \\        if (size == 0) size = 20;
        \\        size = @min(size, 100);
        \\        var r = try self.service.getHistory(cid, page, size);
        \\        defer r.deinit(self.service.persistence.backend.allocator);
        \\        try R.wrapList(ctx, r);
        \\    }
        \\    fn createConversation(ctx: *http.Context, self: *State) !void {
        \\        const tenant_id = (try requireTenant(ctx)) orelse return;
        \\        const user_id = ctx.userIdInt(i64) orelse {
        \\            try R.wrapErr(ctx, .unauthorized, "user required");
        \\            return;
        \\        };
        \\        const title = ctx.queryStr("title", "New Chat");
        \\        const conv = try self.service.createConversation(tenant_id, user_id, title);
        \\        try R.wrapOk(ctx, conv);
        \\    }
        \\    fn deleteConversation(ctx: *http.Context, self: *State) !void {
        \\        const tenant_id = (try requireTenant(ctx)) orelse return;
        \\        const id = ctx.queryInt(i64, "id", 0);
        \\        if (id == 0) { try R.wrapErr(ctx, .validation_failed, "missing id"); return; }
        \\        const user_id = ctx.userIdInt(i64) orelse {
        \\            try R.wrapErr(ctx, .unauthorized, "user required");
        \\            return;
        \\        };
        \\        if (!(try self.service.ownsConversation(tenant_id, id, user_id))) {
        \\            try R.wrapErr(ctx, .not_found, "not found");
        \\            return;
        \\        }
        \\        const deleted = self.service.deleteConversation(tenant_id, id) catch {
        \\            try R.wrapErr(ctx, .server_error, "delete failed");
        \\            return;
        \\        };
        \\        if (!deleted) { try R.wrapErr(ctx, .not_found, "not found"); return; }
        \\        try R.wrapSuccess(ctx);
        \\    }
        \\};
    , gen_opts);

    // ── ext/service.zig ──
    const esvc_path = try allocator.print("{s}/ext/service.zig", .{dir});
    defer allocator.free(esvc_path);
    if (false) {
        if (!fileExists(io, esvc_path)) try safeWrite(io, allocator, esvc_path,
            \\const std = @import("std");
            \\const zmodu = @import("zmodu");
            \\const ext_svc = @import("../service.zig");
            \\pub const AiChatServiceExt = struct {
            \\    svc: *ext_svc.AiChatService; backend: zmodu.data.SqlxBackend;
            \\    pub fn init(svc: *ext_svc.AiChatService, backend: zmodu.data.SqlxBackend) AiChatServiceExt { return .{ .svc = svc, .backend = backend }; }
            \\};
        , gen_opts);
    } // if(false) — ext/ removed

    // ── ext/api.zig ──
    const eapi_path = try allocator.print("{s}/ext/api.zig", .{dir});
    defer allocator.free(eapi_path);
    if (false) {
        if (!fileExists(io, eapi_path)) try safeWrite(io, allocator, eapi_path,
            \\const std = @import("std");
            \\const zmodu = @import("zmodu");
            \\const http = zmodu.http;
            \\const R = @import("../../../../shared/response.zig");
            \\const ext_svc = @import("service.zig");
            \\pub const AiChatApiExt = struct {
            \\    ext: *ext_svc.AiChatServiceExt;
            \\    pub fn init(ext: *ext_svc.AiChatServiceExt) AiChatApiExt { return .{ .ext = ext }; }
            \\    pub fn registerRoutes(self: *AiChatApiExt, group: anytype) !void { _ = self; _ = group; }
            \\};
        , gen_opts);
    } // if(false) — ext/ removed

    // ── tests.zig ──
    const test_path = try allocator.print("{s}/tests.zig", .{dir});
    defer allocator.free(test_path);
    if (!fileExists(io, test_path)) try safeWrite(io, allocator, test_path,
        \\const std = @import("std"); const testing = std.testing; const zmodu = @import("zmodu"); const model = @import("model.zig"); const provider = @import("provider.zig");
        \\test "model AiConversation defaults" { const c = model.AiConversation{ .id = null, .user_id = 1, .title = "test", .created_at = 0, .updated_at = 0 }; try testing.expectEqualStrings("deepseek-v4-flash", c.model); }
        \\test "model AiMessage defaults" { const m = model.AiMessage{ .id = null, .conversation_id = 1, .role = "user", .content = "hi", .created_at = 0 }; try testing.expectEqual(@as(i64, 0), m.tokens); }
        \\test "provider buildMessages cache order" { const a = testing.allocator; const history = &[_]provider.ChatMsg{.{ .role = "user", .content = "old" }, .{ .role = "assistant", .content = "reply" }}; const memories = &[_][]const u8{"fact: likes coffee"}; const msgs = try provider.AiProvider.buildMessages(a, "You are helpful.", memories, history, "hello"); defer a.free(msgs); try testing.expectEqual(@as(usize, 5), msgs.len); try testing.expectEqualStrings("system", msgs[0].role); try testing.expectEqualStrings("You are helpful.", msgs[0].content); try testing.expectEqualStrings("system", msgs[1].role); try testing.expectEqualStrings("user", msgs[4].role); }
        \\test "provider buildRequestBody" { const a = testing.allocator; var http = zmodu.http.HttpClient.init(a, testing.io, 1, 5000); defer http.deinit(); var p = provider.AiProvider.init(a, &http, "https://api.test/v1", "Bearer sk-xxx", "deepseek-v4-flash"); const msgs = &[_]provider.ChatMsg{.{ .role = "system", .content = "You are helpful." }, .{ .role = "user", .content = "Hi" }}; const body = try p.buildRequestBody(msgs, .{}); defer a.free(body); try testing.expect(std.mem.indexOf(u8, body, "deepseek-v4-flash") != null); try testing.expect(std.mem.indexOf(u8, body, "\"role\":\"system\"") != null); }
        \\test "provider estimateTokens" { const a = testing.allocator; var http = zmodu.http.HttpClient.init(a, testing.io, 1, 5000); defer http.deinit(); var p = provider.AiProvider.init(a, &http, "https://api.test/v1", "Bearer sk-xxx", "deepseek-v4-flash"); const msgs = &[_]provider.ChatMsg{.{ .role = "system", .content = "You are helpful." }, .{ .role = "user", .content = "Hi" }}; const tokens = p.countTokens(msgs); try testing.expect(tokens > 5); try testing.expect(tokens < 50); }
    , gen_opts);

    // ── README.md ──
    const rm_path = try allocator.print("{s}/README.md", .{dir});
    defer allocator.free(rm_path);
    if (!fileExists(io, rm_path)) try safeWrite(io, allocator, rm_path,
        \\# AI Chat Module
        \\Full docs: [zmodu/docs/ai/AI.md](https://github.com/chy3xyz/zmodu/blob/main/docs/ai/AI.md)
        \\## Quick Start
        \\```zig
        \\var http_client = zmodu.http.HttpClient.init(allocator, io, 10, 30000);
        \\defer http_client.deinit();
        \\var ai_provider = ai_chat.provider.AiProvider.init(
        \\    allocator, &http_client,
        \\    "https://api.deepseek.com/v1/chat/completions",
        \\    "Bearer sk-your-key", "deepseek-v4-flash",
        \\);
        \\defer ai_provider.deinit();
        \\ai_chat_svc.setProvider(&ai_provider);
        \\ai_chat_svc.setSystemPrompt("You are a helpful assistant.");
        \\```
        \\## API
        \\| Method | Path | Description |
        \\|--------|------|-------------|
        \\| POST | /admin-api/ai/chat/send?conversationId=N | Send message (multi-turn context) |
        \\| GET | /admin-api/ai/chat/conversations | List conversations |
        \\| GET | /admin-api/ai/chat/messages?conversationId=N | Message history |
        \\| POST | /admin-api/ai/chat/conversations | Create conversation |
        \\| DELETE | /admin-api/ai/chat/conversations?id=N | Delete conversation |
        \\Routes via ComptimeRouter `pub const routes` (docs/reference/ROUTE_TABLE.md).
        \\## Features
        \\- Multi-turn context loading
        \\- Cache-optimized message ordering (DeepSeek V4)
        \\- Token budget with auto-summarization
        \\- Cross-session memory via MemoryStore
        \\- SSE streaming via SseWriter
        \\- Rate limiting via token bucket
        \\- Connection pooling for high concurrency
    , gen_opts);
}

/// Drop framework-owned tables so `--from-db` does not scaffold CRUD for
/// `ai_agent_run` / `ai_agent_step` (those collide with `--with-agent`).
/// Consumes `tables` and returns a new slice.
fn dropSystemScaffoldTables(allocator: std.mem.Allocator, tables: []TableDef) ![]TableDef {
    var kept_count: usize = 0;
    for (tables) |t| {
        if (!isSystemBusinessTable(t.name)) kept_count += 1;
    }
    if (kept_count == tables.len) return tables;
    const kept = try allocator.alloc(TableDef, kept_count);
    var i: usize = 0;
    for (tables) |t| {
        if (isSystemBusinessTable(t.name)) {
            freeTableDefContents(allocator, t);
        } else {
            kept[i] = t;
            i += 1;
        }
    }
    allocator.free(tables);
    return kept;
}

fn isSystemBusinessTable(name: []const u8) bool {
    if (name.len == 0) return true;
    if (std.mem.startsWith(u8, name, "sqlite_")) return true;
    if (std.mem.startsWith(u8, name, "zmodu_")) return true;
    if (std.mem.eql(u8, name, "schema_migrations")) return true;
    if (std.mem.eql(u8, name, "ai_agent_run")) return true;
    if (std.mem.eql(u8, name, "ai_agent_step")) return true;
    return false;
}

fn listHandlerSuffix(model_name: []const u8, table_count: usize) []const u8 {
    // Singular `order` and plural `orders` collapse into one module. Adding
    // `s` to `Order` would emit `listOrders` twice and fail to compile.
    if (table_count > 1) return "";
    if (std.mem.endsWith(u8, model_name, "s") or std.mem.endsWith(u8, model_name, "S")) return "";
    return "s";
}

fn pkColumnName(table: TableDef) []const u8 {
    for (table.columns) |col| {
        if (col.is_primary_key and col.name.len > 0) return col.name;
    }
    return "id";
}

fn isSensitiveAgentColumn(name: []const u8) bool {
    var buf: [128]u8 = undefined;
    if (name.len == 0 or name.len > buf.len) return true;
    for (name, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    const n = buf[0..name.len];
    if (std.mem.indexOf(u8, n, "password") != null) return true;
    if (std.mem.eql(u8, n, "passwd") or std.mem.endsWith(u8, n, "_passwd")) return true;
    if (std.mem.eql(u8, n, "pwd") or std.mem.endsWith(u8, n, "_pwd")) return true;
    if (std.mem.eql(u8, n, "ssn") or std.mem.endsWith(u8, n, "_ssn")) return true;
    if (std.mem.eql(u8, n, "secret") or std.mem.startsWith(u8, n, "secret_") or std.mem.endsWith(u8, n, "_secret")) return true;
    if (std.mem.indexOf(u8, n, "_secret_") != null) return true;
    if (std.mem.eql(u8, n, "token") or std.mem.eql(u8, n, "salt") or std.mem.eql(u8, n, "otp")) return true;
    if (std.mem.eql(u8, n, "api_key") or std.mem.eql(u8, n, "private_key")) return true;
    if (std.mem.eql(u8, n, "access_token") or std.mem.eql(u8, n, "refresh_token")) return true;
    if (std.mem.endsWith(u8, n, "_token") or std.mem.endsWith(u8, n, "_salt")) return true;
    var compact_buf: [128]u8 = undefined;
    var compact_len: usize = 0;
    for (n) |c| {
        if (c == '_') continue;
        compact_buf[compact_len] = c;
        compact_len += 1;
    }
    const compact = compact_buf[0..compact_len];
    if (std.mem.indexOf(u8, compact, "secret") != null) return true;
    if (std.mem.indexOf(u8, compact, "password") != null or std.mem.indexOf(u8, compact, "passwd") != null) return true;
    if (std.mem.eql(u8, compact, "pwd") or std.mem.endsWith(u8, compact, "pwd")) return true;
    if (std.mem.indexOf(u8, compact, "pwdhash") != null or std.mem.indexOf(u8, compact, "tokenhash") != null) return true;
    if (std.mem.eql(u8, compact, "ssn") or std.mem.endsWith(u8, compact, "ssn")) return true;
    if (std.mem.indexOf(u8, compact, "apikey") != null or std.mem.indexOf(u8, compact, "privatekey") != null) return true;
    if (std.mem.indexOf(u8, compact, "accesstoken") != null or std.mem.indexOf(u8, compact, "refreshtoken") != null) return true;
    if (std.mem.eql(u8, n, "pin") or std.mem.startsWith(u8, n, "pin_") or std.mem.endsWith(u8, n, "_pin")) return true;
    if (std.mem.eql(u8, compact, "pincode") or std.mem.startsWith(u8, compact, "pincode")) return true;
    if (std.mem.eql(u8, n, "cvv") or std.mem.startsWith(u8, n, "cvv") or std.mem.endsWith(u8, n, "_cvv")) return true;
    if (std.mem.eql(u8, n, "cvc") or std.mem.startsWith(u8, n, "cvc") or std.mem.endsWith(u8, n, "_cvc")) return true;
    if (std.mem.eql(u8, n, "jwt") or std.mem.endsWith(u8, n, "_jwt")) return true;
    if (std.mem.indexOf(u8, n, "passphrase") != null) return true;
    return false;
}

fn scaffoldSqlDialect(dsn: ?[]const u8) []const u8 {
    return scaffoldSqlDialectName(dsn);
}

fn optionalModuleIdPk(dialect: []const u8) []const u8 {
    if (std.mem.eql(u8, dialect, "postgres")) return "BIGSERIAL PRIMARY KEY";
    if (std.mem.eql(u8, dialect, "mysql")) return "BIGINT NOT NULL AUTO_INCREMENT PRIMARY KEY";
    return "INTEGER PRIMARY KEY";
}

fn optionalModuleIntTy(dialect: []const u8) []const u8 {
    return if (std.mem.eql(u8, dialect, "sqlite")) "INTEGER" else "BIGINT";
}

fn generateAiChatSchemaSql(allocator: std.mem.Allocator, dialect: []const u8) ![]const u8 {
    const id_pk = optionalModuleIdPk(dialect);
    const int_ty = optionalModuleIntTy(dialect);
    return allocator.print(
        \\CREATE TABLE IF NOT EXISTS ai_conversation (
        \\    id {s},
        \\    tenant_id {s} NOT NULL,
        \\    user_id {s} NOT NULL,
        \\    title TEXT NOT NULL,
        \\    model TEXT NOT NULL DEFAULT 'deepseek-v4-flash',
        \\    system_prompt TEXT,
        \\    total_tokens {s} NOT NULL DEFAULT 0,
        \\    created_at {s} NOT NULL,
        \\    updated_at {s} NOT NULL
        \\);
        \\CREATE TABLE IF NOT EXISTS ai_message (
        \\    id {s},
        \\    conversation_id {s} NOT NULL,
        \\    role TEXT NOT NULL,
        \\    content TEXT NOT NULL,
        \\    tokens {s} NOT NULL DEFAULT 0,
        \\    created_at {s} NOT NULL
        \\);
    , .{ id_pk, int_ty, int_ty, int_ty, int_ty, int_ty, id_pk, int_ty, int_ty, int_ty });
}

fn generateImSchemaSql(allocator: std.mem.Allocator, dialect: []const u8) ![]const u8 {
    const id_pk = optionalModuleIdPk(dialect);
    const int_ty = optionalModuleIntTy(dialect);
    return allocator.print(
        \\CREATE TABLE IF NOT EXISTS im_message (
        \\    id {s},
        \\    conversation_id {s} NOT NULL,
        \\    from_user_id {s} NOT NULL,
        \\    to_user_id {s} NOT NULL,
        \\    content TEXT NOT NULL,
        \\    msg_type {s} DEFAULT 1,
        \\    status {s} DEFAULT 0,
        \\    created_at {s} NOT NULL,
        \\    updated_at {s} NOT NULL
        \\);
        \\CREATE TABLE IF NOT EXISTS im_conversation (
        \\    id {s},
        \\    tenant_id {s} NOT NULL,
        \\    peer_id {s} NOT NULL DEFAULT 0,
        \\    conversation_type {s} DEFAULT 1,
        \\    title TEXT NOT NULL,
        \\    last_message TEXT,
        \\    last_message_at {s},
        \\    created_at {s} NOT NULL,
        \\    updated_at {s} NOT NULL
        \\);
        \\CREATE TABLE IF NOT EXISTS im_participant (
        \\    id {s},
        \\    conversation_id {s} NOT NULL,
        \\    user_id {s} NOT NULL,
        \\    role {s} DEFAULT 0,
        \\    joined_at {s} NOT NULL
        \\);
    , .{
        id_pk,  int_ty, int_ty, int_ty, int_ty, int_ty, int_ty, int_ty,
        id_pk,  int_ty, int_ty, int_ty, int_ty, int_ty, int_ty, id_pk,
        int_ty, int_ty, int_ty, int_ty,
    });
}

fn generateWeb4SchemaSql(allocator: std.mem.Allocator, dialect: []const u8) ![]const u8 {
    const id_pk = optionalModuleIdPk(dialect);
    const int_ty = optionalModuleIntTy(dialect);
    return allocator.print(
        \\CREATE TABLE IF NOT EXISTS web4_identity (
        \\    id {s},
        \\    tenant_id {s} NOT NULL,
        \\    user_id {s} NOT NULL,
        \\    did TEXT NOT NULL,
        \\    did_doc TEXT NOT NULL,
        \\    public_key TEXT NOT NULL,
        \\    created_at {s} NOT NULL
        \\);
        \\CREATE TABLE IF NOT EXISTS web4_invoice (
        \\    id {s},
        \\    tenant_id {s} NOT NULL,
        \\    user_id {s} NOT NULL,
        \\    invoice_id TEXT NOT NULL,
        \\    payee_did TEXT NOT NULL,
        \\    amount {s} NOT NULL,
        \\    currency TEXT NOT NULL,
        \\    status TEXT NOT NULL DEFAULT 'pending',
        \\    tx_hash TEXT,
        \\    created_at {s} NOT NULL,
        \\    paid_at {s}
        \\);
    , .{ id_pk, int_ty, int_ty, int_ty, id_pk, int_ty, int_ty, int_ty, int_ty, int_ty });
}

fn generateAgentSchemaSql(allocator: std.mem.Allocator, dialect: []const u8) ![]const u8 {
    const id_pk = if (std.mem.eql(u8, dialect, "postgres"))
        "BIGSERIAL PRIMARY KEY"
    else if (std.mem.eql(u8, dialect, "mysql"))
        "BIGINT NOT NULL AUTO_INCREMENT PRIMARY KEY"
    else
        "INTEGER PRIMARY KEY";
    const int_ty = if (std.mem.eql(u8, dialect, "sqlite")) "INTEGER" else "BIGINT";
    const tenant_idx = if (std.mem.eql(u8, dialect, "mysql"))
        \\SET @zm_idx := (SELECT COUNT(*) FROM information_schema.statistics WHERE table_schema = DATABASE() AND table_name = 'ai_agent_run' AND index_name = 'ai_agent_run_tenant_idx');
        \\SET @zm_sql := IF(@zm_idx = 0, 'CREATE INDEX ai_agent_run_tenant_idx ON ai_agent_run (tenant_id)', 'SELECT 1');
        \\PREPARE zm_stmt FROM @zm_sql;
        \\EXECUTE zm_stmt;
        \\DEALLOCATE PREPARE zm_stmt;
    else
        "CREATE INDEX IF NOT EXISTS ai_agent_run_tenant_idx ON ai_agent_run (tenant_id);";
    return allocator.print(
        \\-- Day-1 agent audit tables ({s}). Apply before the first `/admin-api/ai/agent/run`.
        \\-- `--sql` scaffolds default to SQLite; `--from-db` follows the DSN dialect.
        \\CREATE TABLE IF NOT EXISTS ai_agent_run (
        \\    id {s},
        \\    tenant_id {s} NOT NULL,
        \\    user_id {s} NOT NULL,
        \\    goal TEXT NOT NULL,
        \\    status VARCHAR(32) NOT NULL DEFAULT 'pending',
        \\    model VARCHAR(64) NOT NULL DEFAULT 'deepseek-v4-flash',
        \\    steps {s} NOT NULL DEFAULT 0,
        \\    max_steps {s} NOT NULL DEFAULT 10,
        \\    result TEXT,
        \\    error_msg TEXT,
        \\    created_at {s} NOT NULL,
        \\    updated_at {s} NOT NULL
        \\);
        \\{s}
        \\CREATE TABLE IF NOT EXISTS ai_agent_step (
        \\    id {s},
        \\    run_id {s} NOT NULL,
        \\    step_num {s} NOT NULL,
        \\    action VARCHAR(64) NOT NULL,
        \\    input TEXT,
        \\    output TEXT,
        \\    created_at {s} NOT NULL
        \\);
        \\
    , .{ dialect, id_pk, int_ty, int_ty, int_ty, int_ty, int_ty, int_ty, tenant_idx, id_pk, int_ty, int_ty, int_ty });
}

fn generateAgentEntitiesZig(allocator: std.mem.Allocator, tables: []const TableDef, tenant_column: []const u8) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    try buf.appendSlice(allocator,
        \\//! Auto-generated Day-1 fail-closed business EntitySpec registry for AI Agent.
        \\//! - All tables are read-only by default (`.writable = &.{}`).
        \\//! - `.readable` lists non-secret columns; lookup/list project only those columns.
        \\//! - Tables carrying the configured tenant column are tenant-scoped automatically.
        \\//! - Tables with `.tenant_column = null` fail closed for tenant-scoped callers
        \\//!   unless `.shared_across_tenants = true` is explicitly opted in.
        \\const zmodu = @import("zmodu");
        \\
    );

    var business_count: usize = 0;
    for (tables) |table| {
        if (!isSystemBusinessTable(table.name)) business_count += 1;
    }

    if (business_count == 0) {
        try buf.appendSlice(allocator, "pub const specs = [_]zmodu.ai.ops.business.EntitySpec{};\n");
        return try buf.toOwnedSlice(allocator);
    }

    try buf.appendSlice(allocator, "pub const specs = [_]zmodu.ai.ops.business.EntitySpec{\n");
    for (tables) |table| {
        if (isSystemBusinessTable(table.name)) continue;
        const pk_col = pkColumnName(table);
        const has_tenant = tenant_column.len > 0 and tableHasColumn(table, tenant_column);

        try buf.appendSlice(allocator, "    .{\n");
        try buf.print(allocator, "        .name = \"{s}\",\n", .{table.name});
        try buf.print(allocator, "        .table = \"{s}\",\n", .{table.name});
        try buf.print(allocator, "        .pk = \"{s}\",\n", .{pk_col});
        if (has_tenant) {
            try buf.print(allocator, "        .tenant_column = \"{s}\",\n", .{tenant_column});
        } else {
            try buf.appendSlice(allocator, "        // Fails closed for tenant-scoped callers unless `.shared_across_tenants = true`.\n");
            try buf.appendSlice(allocator, "        .tenant_column = null,\n");
        }
        try buf.appendSlice(allocator, "        // Read-only by default; whitelist specific writable columns only when needed.\n");
        try buf.appendSlice(allocator, "        .writable = &.{},\n");
        try buf.appendSlice(allocator, "        .readable = &.{");
        var emitted: usize = 0;
        for (table.columns) |col| {
            if (col.name.len == 0) continue;
            if (isSensitiveAgentColumn(col.name) and !std.mem.eql(u8, col.name, pk_col)) continue;
            if (emitted > 0) try buf.appendSlice(allocator, ", ");
            try buf.print(allocator, "\"{s}\"", .{col.name});
            emitted += 1;
        }
        if (emitted == 0) try buf.print(allocator, "\"{s}\"", .{pk_col});
        try buf.appendSlice(allocator, "},\n");
        try buf.appendSlice(allocator, "    },\n");
    }
    try buf.appendSlice(allocator, "};\n");

    return try buf.toOwnedSlice(allocator);
}

fn generateAgentModule(io: std.Io, allocator: std.mem.Allocator, project_dir: []const u8, tables: []const TableDef, gen_opts: GenOptions) !void {
    const dir = try allocator.print("{s}/src/modules/ai/agent", .{project_dir});
    defer allocator.free(dir);
    try ensureDirGen(io, dir, gen_opts);

    // ── module.zig ──
    const mod_path = try allocator.print("{s}/module.zig", .{dir});
    defer allocator.free(mod_path);
    try safeWrite(io, allocator, mod_path,
        \\const std = @import("std"); const zmodu = @import("zmodu");
        \\pub const info = zmodu.api.Module{ .name = "ai/agent", .description = "AI Agent module", .dependencies = &.{}, .is_internal = false };
        \\pub fn init() !void { std.log.info("[ai/agent] ready", .{}); }
        \\pub fn deinit() void {}
        \\pub fn registerHealthChecks(e: *zmodu.HealthEndpoint) !void { try e.registerCheck("ai/agent", "AI agent", zmodu.HealthEndpoint.alwaysUp); }
        \\pub const model = @import("model.zig"); pub const persistence = @import("persistence.zig");
        \\pub const service = @import("service.zig"); pub const api = @import("api.zig"); pub const agent = @import("agent.zig");
        \\pub const entities = @import("entities.zig");
    , gen_opts);

    // ── root.zig ──
    const root_path = try allocator.print("{s}/root.zig", .{dir});
    defer allocator.free(root_path);
    try safeWrite(io, allocator, root_path,
        \\//! Barrel for `ai/agent` — re-exports the module layers and entity specs.
        \\pub const module = @import("module.zig");
        \\pub const model = @import("model.zig");
        \\pub const persistence = @import("persistence.zig");
        \\pub const service = @import("service.zig");
        \\pub const api = @import("api.zig");
        \\pub const agent = @import("agent.zig");
        \\pub const entities = @import("entities.zig");
    , gen_opts);

    // ── entities.zig ──
    const entities_path = try allocator.print("{s}/entities.zig", .{dir});
    defer allocator.free(entities_path);
    const entities_code = try generateAgentEntitiesZig(allocator, tables, gen_opts.tenant_column);
    defer allocator.free(entities_code);
    try safeWrite(io, allocator, entities_path, entities_code, gen_opts);

    const schema_path = try allocator.print("{s}/schema.sql", .{dir});
    defer allocator.free(schema_path);
    const schema_sql = try generateAgentSchemaSql(allocator, gen_opts.sql_dialect);
    defer allocator.free(schema_sql);
    try safeWrite(io, allocator, schema_path, schema_sql, gen_opts);

    // ── model.zig ──
    const model_path = try allocator.print("{s}/model.zig", .{dir});
    defer allocator.free(model_path);
    try safeWrite(io, allocator, model_path,
        \\pub const AgentRun = struct { pub const sql_table_name: []const u8 = "ai_agent_run";
        \\    pub const sql_tenant_column: ?[]const u8 = "tenant_id";
        \\    id: ?i64 = null, tenant_id: i64, user_id: i64, goal: []const u8, status: []const u8 = "pending",
        \\    model: []const u8 = "deepseek-v4-flash", steps: i64 = 0, max_steps: i64 = 10,
        \\    result: ?[]const u8 = null, error_msg: ?[]const u8 = null, created_at: i64, updated_at: i64,
        \\};
        \\pub const AgentStep = struct { pub const sql_table_name: []const u8 = "ai_agent_step";
        \\    id: ?i64 = null, run_id: i64, step_num: i64, action: []const u8, input: ?[]const u8 = null,
        \\    output: ?[]const u8 = null, created_at: i64,
        \\};
    , gen_opts);

    // ── persistence.zig ──
    const pers_path = try allocator.print("{s}/persistence.zig", .{dir});
    defer allocator.free(pers_path);
    try safeWrite(io, allocator, pers_path,
        \\const std = @import("std"); const data = @import("zmodu").data; const model = @import("model.zig");
        \\pub const AiAgentPersistence = struct { backend: data.SqlxBackend, orm: data.orm.Orm(data.SqlxBackend),
        \\    pub fn init(b: data.SqlxBackend) AiAgentPersistence { return .{ .backend = b, .orm = .{ .backend = b } }; }
        \\    pub fn runRepo(self: *AiAgentPersistence) data.Repository(model.AgentRun) { return .{ .orm = &self.orm }; }
        \\    pub fn stepRepo(self: *AiAgentPersistence) data.Repository(model.AgentStep) { return .{ .orm = &self.orm }; }
        \\};
    , gen_opts);

    // ── agent.zig ──
    const ag_path = try allocator.print("{s}/agent.zig", .{dir});
    defer allocator.free(ag_path);
    try safeWrite(io, allocator, ag_path,
        \\//! Thin re-export of first-class zmodu.ai.Agent (ReAct + tool_calls).
        \\const zmodu = @import("zmodu");
        \\pub const Agent = zmodu.ai.Agent;
        \\pub const AgentResult = zmodu.ai.AgentResult;
        \\pub const AgentHooks = zmodu.ai.AgentHooks;
        \\pub const ToolApproval = zmodu.ai.ToolApproval;
    , gen_opts);

    // ── service.zig ──
    const svc_path = try allocator.print("{s}/service.zig", .{dir});
    defer allocator.free(svc_path);
    try safeWrite(io, allocator, svc_path,
        \\const std = @import("std");
        \\const zmodu = @import("zmodu");
        \\const model = @import("model.zig");
        \\const persistence = @import("persistence.zig");
        \\
        \\pub const AiAgentService = struct {
        \\    persistence: *persistence.AiAgentPersistence,
        \\    registry: *zmodu.ai.SkillRegistry,
        \\    provider: ?*zmodu.ai.AiProvider = null,
        \\    allowlist: ?[]const []const u8 = null,
        \\    tool_timeout_ms: ?u64 = 10_000,
        \\    audit: ?*zmodu.ai.AgentAuditLog = null,
        \\    retriever: ?zmodu.ai.Retriever = null,
        \\    quota: ?*zmodu.ai.TokenQuota = null,
        \\    /// Authority. `Guard.init(.{})` is **fail-closed**: with an empty allow
        \\    /// list the agent runs no tool at all and every call comes back
        \\    /// `ToolDenied` (counted in `guard.stats()`). Replace the policy at
        \\    /// startup — `svc.guard = zmodu.ai.Guard.init(.{ .allow = &.{"order.draft"} })`
        \\    /// — and turn on `.allow_execute = true` only for tools that take effect.
        \\    /// The guard is addressable on purpose: it keeps counters and a budget.
        \\    guard: zmodu.ai.Guard = zmodu.ai.Guard.init(.{}),
        \\
        \\    pub fn init(p: *persistence.AiAgentPersistence, r: *zmodu.ai.SkillRegistry) AiAgentService {
        \\        return .{ .persistence = p, .registry = r };
        \\    }
        \\    pub fn setProvider(self: *AiAgentService, p: *zmodu.ai.AiProvider) void {
        \\        self.provider = p;
        \\    }
        \\    pub fn setQuota(self: *AiAgentService, q: *zmodu.ai.TokenQuota) void {
        \\        self.quota = q;
        \\    }
        \\    /// Replace the authority policy. Keep the default (empty) policy until
        \\    /// you know which skills the agent should be allowed to call.
        \\    pub fn setGuard(self: *AiAgentService, g: zmodu.ai.Guard) void {
        \\        self.guard = g;
        \\    }
        \\    pub fn run(self: *AiAgentService, allocator: std.mem.Allocator, goal: []const u8, ctx: *zmodu.ai.SkillContext) !zmodu.ai.AgentResult {
        \\        const provider = self.provider orelse return error.NoProvider;
        \\        if ((ctx.tenant_id orelse 0) <= 0) return error.TenantRequired;
        \\        // Business skills read through SkillContext.backend_ptr. Bind the
        \\        // service DB when the HTTP handler left it unset.
        \\        if (ctx.backend_ptr == null) ctx.backend_ptr = @ptrCast(&self.persistence.backend);
        \\        var run_repo = self.persistence.runRepo();
        \\        var agent = zmodu.ai.Agent{
        \\            .provider = provider,
        \\            .registry = self.registry,
        \\            .name = "ai/agent",
        \\            .guard = &self.guard,
        \\            .allowlist = self.allowlist,
        \\            .tool_timeout_ms = self.tool_timeout_ms,
        \\            .audit = self.audit,
        \\            .retriever = self.retriever,
        \\            .quota = self.quota,
        \\        };
        \\        const now = zmodu.Time.wallClockSeconds(self.persistence.backend.client.io);
        \\        var result = agent.run(allocator, goal, ctx, 10) catch |err| {
        \\            _ = run_repo.insertUnscoped(.{
        \\                .id = null,
        \\                .tenant_id = ctx.tenant_id orelse 0,
        \\                .user_id = ctx.user_id orelse 0,
        \\                .goal = goal,
        \\                .status = "error",
        \\                .error_msg = @errorName(err),
        \\                .created_at = now,
        \\                .updated_at = now,
        \\            }) catch |audit_err| {
        \\                std.log.warn("[ai.agent] could not record failed run: {s}", .{@errorName(audit_err)});
        \\                return audit_err;
        \\            };
        \\            return err;
        \\        };
        \\        const status: []const u8 = if (result.canceled)
        \\            "canceled"
        \\        else if (result.budget_exhausted)
        \\            "budget_exhausted"
        \\        else if (result.max_steps_exceeded)
        \\            "max_steps"
        \\        else
        \\            "done";
        \\        _ = run_repo.insertUnscoped(.{
        \\            .id = null,
        \\            .tenant_id = ctx.tenant_id orelse 0,
        \\            .user_id = ctx.user_id orelse 0,
        \\            .goal = goal,
        \\            .status = status,
        \\            .steps = @intCast(result.steps),
        \\            .result = result.answer,
        \\            .created_at = now,
        \\            .updated_at = now,
        \\        }) catch |audit_err| {
        \\            std.log.warn("[ai.agent] could not record run: {s}", .{@errorName(audit_err)});
        \\            result.deinit(allocator);
        \\            return audit_err;
        \\        };
        \\        return result;
        \\    }
        \\    pub fn getRuns(self: *AiAgentService, tenant_id: i64, user_id: i64, page: usize, size: usize) !zmodu.data.orm.PageResult(model.AgentRun) {
        \\        var repo = self.persistence.runRepo();
        \\        return try repo.findPageFilteredForTenant("tenant_id", self.persistence.backend.allocator, tenant_id, "user_id = ?", &.{.{ .int = user_id }}, page, size);
        \\    }
        \\    pub fn getRun(self: *AiAgentService, tenant_id: i64, user_id: i64, id: i64) !?model.AgentRun {
        \\        var repo = self.persistence.runRepo();
        \\        if (try repo.findByIdForTenant("tenant_id", tenant_id, id)) |row| {
        \\            if (row.user_id != user_id) {
        \\                zmodu.data.sqlx.freeScanned(self.persistence.backend.allocator, model.AgentRun, row);
        \\                return null;
        \\            }
        \\            return row;
        \\        }
        \\        return null;
        \\    }
        \\};
    , gen_opts);

    // ── api.zig ──
    const api_path = try allocator.print("{s}/api.zig", .{dir});
    defer allocator.free(api_path);
    try safeWrite(io, allocator, api_path,
        \\const std = @import("std");
        \\const zmodu = @import("zmodu");
        \\const http = zmodu.http;
        \\const model = @import("model.zig");
        \\const service = @import("service.zig");
        \\const R = @import("../../../shared/response.zig");
        \\pub const AiAgentApi = struct {
        \\    service: *service.AiAgentService,
        \\
        \\    pub const module_name = "ai-agent";
        \\    pub const nest = .{ "ai", "agent" };
        \\    pub const State = @This();
        \\
        \\    pub fn init(s: *service.AiAgentService) AiAgentApi { return .{ .service = s }; }
        \\
        \\    /// Tenant from the JWT/tenant middleware attr — never from a query
        \\    /// parameter, and fail-closed (never fall back to 0 = "any").
        \\    fn requireTenant(ctx: *http.Context) !?i64 {
        \\        const raw = ctx.tenantId() orelse {
        \\            try R.wrapErr(ctx, .unauthorized, "tenant required");
        \\            return null;
        \\        };
        \\        const tid = std.fmt.parseInt(i64, raw, 10) catch {
        \\            try R.wrapErr(ctx, .unauthorized, "tenant required");
        \\            return null;
        \\        };
        \\        if (tid <= 0) {
        \\            try R.wrapErr(ctx, .unauthorized, "tenant required");
        \\            return null;
        \\        }
        \\        return tid;
        \\    }
        \\
        \\    pub const routes = [_]http.RouteSpec(State){
        \\        .{ .method = .POST, .path = "run", .handler = runAgent, .meta = .{ .auth = .jwt, .permission = "agent:run" } },
        \\        .{ .method = .GET, .path = "runs", .handler = listRuns, .meta = .{ .auth = .jwt, .permission = "agent:run" } },
        \\        .{ .method = .GET, .path = "runs/get", .handler = getRun, .meta = .{ .auth = .jwt, .permission = "agent:run" } },
        \\    };
        \\
        \\    fn runAgent(ctx: *http.Context, self: *State) !void {
        \\        const tid = (try requireTenant(ctx)) orelse return;
        \\        var goal: []const u8 = "";
        \\        if (ctx.body != null and ctx.body.?.len > 0) {
        \\            const Body = struct { goal: []const u8 = "" };
        \\            const body = http.extractJson(ctx, Body) catch |err| {
        \\                if (err == error.InvalidJson) return;
        \\                return err;
        \\            };
        \\            goal = body.goal;
        \\        }
        \\        if (goal.len == 0) goal = ctx.queryStr("goal", "");
        \\        if (goal.len == 0) { try R.wrapErr(ctx, .validation_failed, "missing goal"); return; }
        \\        // Identity rides on the run: memory recall and the audit trail are
        \\        // tenant+user scoped, and 0 means "any" to both. A non-numeric JWT
        \\        // `sub` must not become user 0.
        \\        const uid = ctx.userIdInt(i64) orelse {
        \\            try R.wrapErr(ctx, .unauthorized, "user required");
        \\            return;
        \\        };
        \\        if (uid <= 0) {
        \\            try R.wrapErr(ctx, .unauthorized, "user required");
        \\            return;
        \\        }
        \\        var perm_list = std.ArrayList([]const u8).empty;
        \\        defer perm_list.deinit(ctx.allocator);
        \\        if (ctx.permissionsCsv()) |csv| {
        \\            var pit = std.mem.splitScalar(u8, csv, ',');
        \\            while (pit.next()) |raw| {
        \\                const perm = std.mem.trim(u8, raw, " \t");
        \\                if (perm.len == 0) continue;
        \\                try perm_list.append(ctx.allocator, perm);
        \\            }
        \\        }
        \\        var skill_ctx = zmodu.ai.SkillContext{
        \\            .allocator = ctx.allocator,
        \\            .tenant_id = tid,
        \\            .user_id = uid,
        \\            .permissions = perm_list.items,
        \\        };
        \\        var result = self.service.run(ctx.allocator, goal, &skill_ctx) catch { try R.wrapErr(ctx, .server_error, "agent error"); return; };
        \\        defer result.deinit(ctx.allocator);
        \\        try R.wrapOk(ctx, .{ .answer = result.answer, .steps = result.steps });
        \\    }
        \\    fn listRuns(ctx: *http.Context, self: *State) !void {
        \\        const tid = (try requireTenant(ctx)) orelse return;
        \\        const uid = ctx.userIdInt(i64) orelse {
        \\            try R.wrapErr(ctx, .unauthorized, "user required");
        \\            return;
        \\        };
        \\        if (uid <= 0) {
        \\            try R.wrapErr(ctx, .unauthorized, "user required");
        \\            return;
        \\        }
        \\        const page = ctx.queryInt(usize, "pageNo", 1);
        \\        var size = ctx.queryInt(usize, "pageSize", 10);
        \\        if (size == 0) size = 10;
        \\        if (size > 100) size = 100;
        \\        var r = try self.service.getRuns(tid, uid, page, size);
        \\        defer r.deinit(self.service.persistence.backend.allocator);
        \\        try R.wrapList(ctx, r);
        \\    }
        \\    fn getRun(ctx: *http.Context, self: *State) !void {
        \\        const tid = (try requireTenant(ctx)) orelse return;
        \\        const uid = ctx.userIdInt(i64) orelse {
        \\            try R.wrapErr(ctx, .unauthorized, "user required");
        \\            return;
        \\        };
        \\        if (uid <= 0) {
        \\            try R.wrapErr(ctx, .unauthorized, "user required");
        \\            return;
        \\        }
        \\        const id = ctx.queryInt(i64, "id", 0);
        \\        if (try self.service.getRun(tid, uid, id)) |run| {
        \\            defer zmodu.data.sqlx.freeScanned(self.service.persistence.backend.allocator, model.AgentRun, run);
        \\            try R.wrapOk(ctx, run);
        \\        } else {
        \\            try R.wrapErr(ctx, .not_found, "not found");
        \\        }
        \\    }
        \\};
    , gen_opts);

    // ── ext/service.zig ──
    const esvc_path = try allocator.print("{s}/ext/service.zig", .{dir});
    defer allocator.free(esvc_path);
    if (false) {
        if (!fileExists(io, esvc_path)) try safeWrite(io, allocator, esvc_path,
            \\const std = @import("std"); const zmodu = @import("zmodu"); const ext_svc = @import("../service.zig");
            \\pub const AiAgentServiceExt = struct { svc: *ext_svc.AiAgentService; backend: zmodu.data.SqlxBackend;
            \\    pub fn init(svc: *ext_svc.AiAgentService, backend: zmodu.data.SqlxBackend) AiAgentServiceExt { return .{ .svc = svc, .backend = backend }; }
            \\};
        , gen_opts);
    } // if(false) — ext/ removed

    // ── ext/api.zig ──
    const eapi_path = try allocator.print("{s}/ext/api.zig", .{dir});
    defer allocator.free(eapi_path);
    if (false) {
        if (!fileExists(io, eapi_path)) try safeWrite(io, allocator, eapi_path,
            \\const std = @import("std"); const zmodu = @import("zmodu"); const http = zmodu.http; const R = @import("../../../../shared/response.zig"); const ext_svc = @import("service.zig");
            \\pub const AiAgentApiExt = struct { ext: *ext_svc.AiAgentServiceExt;
            \\    pub fn init(ext: *ext_svc.AiAgentServiceExt) AiAgentApiExt { return .{ .ext = ext }; }
            \\    pub fn registerRoutes(self: *AiAgentApiExt, group: anytype) !void { _ = self; _ = group; }
            \\};
        , gen_opts);
    } // if(false) — ext/ removed

    // ── tests.zig ──
    const test_path = try allocator.print("{s}/tests.zig", .{dir});
    defer allocator.free(test_path);
    if (!fileExists(io, test_path)) try safeWrite(io, allocator, test_path,
        \\const std = @import("std");
        \\const testing = std.testing;
        \\const zmodu = @import("zmodu");
        \\const agent = @import("agent.zig");
        \\
        \\test "agent module re-exports zmodu.ai.Agent" {
        \\    try testing.expect(@TypeOf(agent.Agent) == @TypeOf(zmodu.ai.Agent));
        \\}
        \\
        \\test "SkillRegistry tools json for agent scaffold" {
        \\    const a = testing.allocator;
        \\    var reg = zmodu.ai.SkillRegistry.init(a, testing.io);
        \\    defer reg.deinit();
        \\    try reg.register(.{
        \\        .name = "lookup",
        \\        .description = "Look up data",
        \\        .parameters = &.{},
        \\        .handler = struct {
        \\            fn h(_: *zmodu.ai.SkillContext, _: std.json.Value) anyerror!std.json.Value {
        \\                return .{ .string = "42" };
        \\            }
        \\        }.h,
        \\    });
        \\    const json = try reg.toOpenAiFunctionsAlloc(a);
        \\    defer a.free(json);
        \\    try testing.expect(std.mem.indexOf(u8, json, "lookup") != null);
        \\}
    , gen_opts);

    // ── README.md ──
    const rm_path = try allocator.print("{s}/README.md", .{dir});
    defer allocator.free(rm_path);
    if (!fileExists(io, rm_path)) try safeWrite(io, allocator, rm_path,
        \\# AI Agent Module
        \\## ReAct execution loop: Think → Act → Observe → repeat
        \\## API: POST /admin-api/ai/agent/run JSON `{"goal":"..."}` (query `goal` still accepted), GET /admin-api/ai/agent/runs
        \\## Apply the root `schema.sql` (includes ai_agent_run / ai_agent_step when generated with --with-agent) or this module's `schema.sql` before the first run.
        \\## Skills: register via zmodu.ai.SkillRegistry, agent dispatches automatically
        \\## Multi-tenant: agent runs scoped to tenant_id
    , gen_opts);
}

fn generateWeb4Module(io: std.Io, allocator: std.mem.Allocator, project_dir: []const u8, gen_opts: GenOptions) !void {
    const dir = try allocator.print("{s}/src/modules/web4", .{project_dir});
    defer allocator.free(dir);
    try ensureDirGen(io, dir, gen_opts);

    const web4_schema_path = try allocator.print("{s}/schema.sql", .{dir});
    defer allocator.free(web4_schema_path);
    const web4_schema = try generateWeb4SchemaSql(allocator, gen_opts.sql_dialect);
    defer allocator.free(web4_schema);
    try safeWrite(io, allocator, web4_schema_path, web4_schema, gen_opts);

    // ── module.zig ──
    const m = try allocator.print("{s}/module.zig", .{dir});
    defer allocator.free(m);
    try safeWrite(io, allocator, m,
        \\const std = @import("std"); const zmodu = @import("zmodu");
        \\pub const info = zmodu.api.Module{ .name = "web4", .description = "Web4: DID identity + x402 monetization", .dependencies = &.{}, .is_internal = false };
        \\pub fn init() !void { std.log.info("[web4] ready", .{}); }
        \\pub fn deinit() void {}
        \\pub fn registerHealthChecks(e: *zmodu.HealthEndpoint) !void { try e.registerCheck("web4", "Web4 module", zmodu.HealthEndpoint.alwaysUp); }
        \\pub const model = @import("model.zig"); pub const persistence = @import("persistence.zig");
        \\pub const service = @import("service.zig"); pub const api = @import("api.zig");
    , gen_opts);

    // ── model.zig ──
    const mp = try allocator.print("{s}/model.zig", .{dir});
    defer allocator.free(mp);
    try safeWrite(io, allocator, mp,
        \\pub const Web4Identity = struct { pub const sql_table_name: []const u8 = "web4_identity";
        \\    pub const sql_tenant_column: ?[]const u8 = "tenant_id";
        \\    id: ?i64 = null, tenant_id: i64, user_id: i64, did: []const u8, did_doc: []const u8,
        \\    public_key: []const u8, created_at: i64,
        \\};
        \\pub const Web4Invoice = struct { pub const sql_table_name: []const u8 = "web4_invoice";
        \\    pub const sql_tenant_column: ?[]const u8 = "tenant_id";
        \\    id: ?i64 = null, tenant_id: i64, user_id: i64, invoice_id: []const u8, payee_did: []const u8,
        \\    amount: i64, currency: []const u8, status: []const u8 = "pending",
        \\    tx_hash: ?[]const u8 = null, created_at: i64, paid_at: ?i64 = null,
        \\};
    , gen_opts);

    // ── persistence.zig ──
    const pp = try allocator.print("{s}/persistence.zig", .{dir});
    defer allocator.free(pp);
    try safeWrite(io, allocator, pp,
        \\const std = @import("std"); const data = @import("zmodu").data; const model = @import("model.zig");
        \\pub const Web4Persistence = struct { backend: data.SqlxBackend, orm: data.orm.Orm(data.SqlxBackend),
        \\    pub fn init(b: data.SqlxBackend) Web4Persistence { return .{ .backend = b, .orm = .{ .backend = b } }; }
        \\    pub fn identityRepo(self: *Web4Persistence) data.Repository(model.Web4Identity) { return .{ .orm = &self.orm }; }
        \\    pub fn invoiceRepo(self: *Web4Persistence) data.Repository(model.Web4Invoice) { return .{ .orm = &self.orm }; }
        \\};
    , gen_opts);

    // ── service.zig ──
    const sp = try allocator.print("{s}/service.zig", .{dir});
    defer allocator.free(sp);
    try safeWrite(io, allocator, sp,
        \\const std = @import("std"); const zmodu = @import("zmodu"); const model = @import("model.zig"); const persistence = @import("persistence.zig");
        \\pub const Web4Service = struct { persistence: *persistence.Web4Persistence, allocator: std.mem.Allocator, io: std.Io,
        \\    pub fn init(p: *persistence.Web4Persistence, a: std.mem.Allocator, i: std.Io) Web4Service { return .{ .persistence = p, .allocator = a, .io = i }; }
        \\    pub fn createIdentity(self: *Web4Service, tenant_id: i64, user_id: i64) !model.Web4Identity {
        \\        var did_key = try zmodu.web4.DidKey.generate(self.allocator, self.io);
        \\        errdefer self.allocator.free(did_key.did);
        \\        const doc = try did_key.document(self.allocator);
        \\        errdefer self.allocator.free(doc);
        \\        var repo = self.persistence.identityRepo();
        \\        // tenant_id rides in from the verified JWT attr, so the
        \\        // explicit Unscoped insert is the sanctioned shape (same
        \\        // contract as the SQL scaffold's createXByTenant).
        \\        const now = zmodu.Time.wallClockSeconds(self.persistence.backend.client.io);
        \\        return try repo.insertUnscoped(.{ .id = null, .tenant_id = tenant_id, .user_id = user_id, .did = did_key.did, .did_doc = doc, .public_key = "ed25519", .created_at = now });
        \\    }
        \\    pub fn freeIdentity(self: *Web4Service, ident: model.Web4Identity) void {
        \\        self.allocator.free(ident.did);
        \\        self.allocator.free(ident.did_doc);
        \\    }
        \\    pub fn createInvoice(self: *Web4Service, tenant_id: i64, user_id: i64, amount: i64, currency: []const u8, payee_did: []const u8) !model.Web4Invoice {
        \\        var repo = self.persistence.invoiceRepo();
        \\        var rand_bytes: [16]u8 = undefined;
        \\        try std.Io.randomSecure(self.io, &rand_bytes);
        \\        const inv_id = try self.allocator.print("inv-{s}", .{std.fmt.bytesToHex(rand_bytes, .lower)});
        \\        errdefer self.allocator.free(inv_id);
        \\        const now = zmodu.Time.wallClockSeconds(self.persistence.backend.client.io);
        \\        return try repo.insertUnscoped(.{ .id = null, .tenant_id = tenant_id, .user_id = user_id, .invoice_id = inv_id, .payee_did = payee_did, .amount = amount, .currency = currency, .created_at = now });
        \\    }
        \\    pub fn freeInvoice(self: *Web4Service, inv: model.Web4Invoice) void {
        \\        self.allocator.free(inv.invoice_id);
        \\    }
        \\    pub fn getIdentity(self: *Web4Service, tenant_id: i64, user_id: i64) !?model.Web4Identity {
        \\        return try self.persistence.backend.queryRow(model.Web4Identity, "SELECT id, tenant_id, user_id, did, did_doc, public_key, created_at FROM web4_identity WHERE tenant_id = ? AND user_id = ? ORDER BY id DESC LIMIT 1", &.{ .{ .int = tenant_id }, .{ .int = user_id } });
        \\    }
        \\    pub fn getInvoices(self: *Web4Service, tenant_id: i64, user_id: i64, page: usize, size: usize) !zmodu.data.orm.PageResult(model.Web4Invoice) {
        \\        var repo = self.persistence.invoiceRepo();
        \\        return try repo.findPageFilteredForTenant("tenant_id", self.persistence.backend.allocator, tenant_id, "user_id = ?", &.{.{ .int = user_id }}, page, size);
        \\    }
        \\};
    , gen_opts);

    // ── api.zig ──
    const ap = try allocator.print("{s}/api.zig", .{dir});
    defer allocator.free(ap);
    try safeWrite(io, allocator, ap,
        \\const std = @import("std");
        \\const zmodu = @import("zmodu");
        \\const http = zmodu.http;
        \\const service = @import("service.zig");
        \\const model = @import("model.zig");
        \\const R = @import("../../shared/response.zig");
        \\pub const Web4Api = struct {
        \\    service: *service.Web4Service,
        \\
        \\    pub const module_name = "web4";
        \\    pub const nest = .{"web4"};
        \\    pub const State = @This();
        \\
        \\    pub fn init(s: *service.Web4Service) Web4Api { return .{ .service = s }; }
        \\
        \\    pub const routes = [_]http.RouteSpec(State){
        \\        .{ .method = .POST, .path = "identity", .handler = createIdentity },
        \\        .{ .method = .GET, .path = "identity", .handler = getIdentity },
        \\        .{ .method = .POST, .path = "invoice", .handler = createInvoice },
        \\        .{ .method = .GET, .path = "invoices", .handler = listInvoices },
        \\    };
        \\
        \\    fn createIdentity(ctx: *http.Context, self: *State) !void {
        \\        const tid = (try requireTenant(ctx)) orelse return;
        \\        const uid = ctx.userIdInt(i64) orelse {
        \\            try R.wrapErr(ctx, .unauthorized, "user required");
        \\            return;
        \\        };
        \\        const ident = self.service.createIdentity(tid, uid) catch { try R.wrapErr(ctx, .server_error, "DID creation failed"); return; };
        \\        defer self.service.freeIdentity(ident);
        \\        try R.wrapOk(ctx, ident);
        \\    }
        \\    fn getIdentity(ctx: *http.Context, self: *State) !void {
        \\        const tid = (try requireTenant(ctx)) orelse return;
        \\        const uid = ctx.userIdInt(i64) orelse {
        \\            try R.wrapErr(ctx, .unauthorized, "user required");
        \\            return;
        \\        };
        \\        if (try self.service.getIdentity(tid, uid)) |i| {
        \\            defer zmodu.data.sqlx.freeScanned(self.service.persistence.backend.allocator, model.Web4Identity, i);
        \\            try R.wrapOk(ctx, i);
        \\        } else {
        \\            try R.wrapErr(ctx, .not_found, "not found");
        \\        }
        \\    }
        \\    fn createInvoice(ctx: *http.Context, self: *State) !void {
        \\        const tid = (try requireTenant(ctx)) orelse return;
        \\        const uid = ctx.userIdInt(i64) orelse {
        \\            try R.wrapErr(ctx, .unauthorized, "user required");
        \\            return;
        \\        };
        \\        const amt = ctx.queryInt(i64, "amount", 0);
        \\        const cur = ctx.queryStr("currency", "usdc");
        \\        const inv = self.service.createInvoice(tid, uid, amt, cur, "did:key:z...") catch { try R.wrapErr(ctx, .server_error, "invoice failed"); return; };
        \\        defer self.service.freeInvoice(inv);
        \\        try R.wrapOk(ctx, inv);
        \\    }
        \\    fn listInvoices(ctx: *http.Context, self: *State) !void {
        \\        const tid = (try requireTenant(ctx)) orelse return;
        \\        const uid = ctx.userIdInt(i64) orelse {
        \\            try R.wrapErr(ctx, .unauthorized, "user required");
        \\            return;
        \\        };
        \\        const page = ctx.queryInt(usize, "pageNo", 1);
        \\        var size = ctx.queryInt(usize, "pageSize", 10);
        \\        if (size == 0) size = 10;
        \\        size = @min(size, 100);
        \\        var r = try self.service.getInvoices(tid, uid, page, size);
        \\        defer r.deinit(self.service.persistence.backend.allocator);
        \\        try R.wrapList(ctx, r);
        \\    }
        \\
        \\    /// The caller's tenant: the `tenant_id` attr the JWT catalog
        \\    /// middleware writes from the token's `aud` claim (`ctx.tenantId()`),
        \\    /// never a query parameter — a client controls the URL and could
        \\    /// otherwise read any tenant's identities and invoices.
        \\    fn requireTenant(ctx: *http.Context) !?i64 {
        \\        const raw = ctx.tenantId() orelse {
        \\            try R.wrapErr(ctx, .unauthorized, "tenant required");
        \\            return null;
        \\        };
        \\        const tid = std.fmt.parseInt(i64, raw, 10) catch {
        \\            try R.wrapErr(ctx, .unauthorized, "tenant required");
        \\            return null;
        \\        };
        \\        if (tid <= 0) {
        \\            try R.wrapErr(ctx, .unauthorized, "tenant required");
        \\            return null;
        \\        }
        \\        return tid;
        \\    }
        \\};
    , gen_opts);

    // ── ext/service.zig ──
    const es = try allocator.print("{s}/ext/service.zig", .{dir});
    defer allocator.free(es);
    if (false) {
        if (!fileExists(io, es)) try safeWrite(io, allocator, es,
            \\const std = @import("std"); const zmodu = @import("zmodu"); const ext_svc = @import("../service.zig");
            \\pub const Web4ServiceExt = struct { svc: *ext_svc.Web4Service; backend: zmodu.data.SqlxBackend;
            \\    pub fn init(svc: *ext_svc.Web4Service, backend: zmodu.data.SqlxBackend) Web4ServiceExt { return .{ .svc = svc, .backend = backend }; }
            \\};
        , gen_opts);
    } // if(false) — ext/ removed

    // ── ext/api.zig ──
    const ea = try allocator.print("{s}/ext/api.zig", .{dir});
    defer allocator.free(ea);
    if (false) {
        if (!fileExists(io, ea)) try safeWrite(io, allocator, ea,
            \\const std = @import("std"); const zmodu = @import("zmodu"); const http = zmodu.http; const R = @import("../../../shared/response.zig"); const ext_svc = @import("service.zig");
            \\pub const Web4ApiExt = struct { ext: *ext_svc.Web4ServiceExt;
            \\    pub fn init(ext: *ext_svc.Web4ServiceExt) Web4ApiExt { return .{ .ext = ext }; }
            \\    pub fn registerRoutes(self: *Web4ApiExt, group: anytype) !void { _ = self; _ = group; }
            \\};
        , gen_opts);
    } // if(false) — ext/ removed

    // ── tests.zig ──
    const wt = try allocator.print("{s}/tests.zig", .{dir});
    defer allocator.free(wt);
    if (!fileExists(io, wt)) try safeWrite(io, allocator, wt,
        \\const std = @import("std"); const testing = std.testing; const zmodu = @import("zmodu"); const model = @import("model.zig");
        \\test "Web4Identity defaults" { const i = model.Web4Identity{ .id = null, .tenant_id = 1, .user_id = 1, .did = "did:key:z6Mk...", .did_doc = "{}", .public_key = "ed25519", .created_at = 0 }; try testing.expectEqual(@as(i64, 1), i.tenant_id); }
        \\test "Web4Invoice defaults" { const inv = model.Web4Invoice{ .id = null, .tenant_id = 1, .user_id = 1, .invoice_id = "inv-1", .payee_did = "did:key:z...", .amount = 1000000, .currency = "usdc", .created_at = 0 }; try testing.expectEqualStrings("pending", inv.status); }
        \\test "DID generate and resolve" { var did = try zmodu.web4.DidKey.generate(testing.allocator, testing.io); defer testing.allocator.free(did.did); const doc = try did.document(testing.allocator); defer testing.allocator.free(doc); try testing.expect(std.mem.indexOf(u8, doc, "did:key:z") != null); }
        \\test "DID sign verify roundtrip" { var did = try zmodu.web4.DidKey.generate(testing.allocator, testing.io); defer testing.allocator.free(did.did); const sig = try did.sign(testing.allocator, "test"); defer testing.allocator.free(sig); try testing.expect(try did.verify("test", sig)); }
        \\test "x402 invoice fields" { const inv = zmodu.web4.x402.Invoice{ .id = "inv-1", .payee_did = "did:key:z...", .amount = 500000, .currency = .usdc, .deadline = 0, .description = "test" }; try testing.expectEqual(@as(u64, 500000), inv.amount); }
        \\test "x402 payment fail-closed" { const proof = zmodu.web4.x402.PaymentProof{ .tx_hash = "0xabc", .invoice_id = "inv-1" }; try testing.expect(!zmodu.web4.x402.verifyPayment(proof)); try testing.expect(zmodu.web4.x402.verifyWith(zmodu.web4.x402.verifyPaymentAllowAll, proof)); }
    , gen_opts);

    // ── README.md ──
    const wr = try allocator.print("{s}/README.md", .{dir});
    defer allocator.free(wr);
    if (!fileExists(io, wr)) try safeWrite(io, allocator, wr,
        \\# Web4 Module — DID + x402
        \\## Identity (DID)
        \\- POST /web4/identity — create did:key identity for the JWT-authenticated user (tenant + user come from the token)
        \\- GET /web4/identity — get own identity
        \\- DID resolver: `zmodu.web4.resolve("did:key:z...")`
        \\## Monetization (x402)
        \\- POST /web4/invoice?amount=N&currency=usdc — create invoice for the caller's tenant
        \\- GET /web4/invoices — list the caller's tenant invoices
        \\- Middleware: pass x402-tx-hash + x402-invoice-id headers; inject PaymentVerifier (default fail-closed)
        \\## VC (Verifiable Credentials)
        \\- issueCredential(issuer, claims) — sign with Ed25519
        \\- verifyCredential(issuer, vc) — verify proof
        \\## Architecture
        \\```
        \\Client ──► x402 checkPayment() ──► API handler
        \\              │ reject 402
        \\              ▼
        \\         Invoice → Payment → Proof → Access
        \\```
    , gen_opts);
}

fn generateImModule(io: std.Io, allocator: std.mem.Allocator, project_dir: []const u8, gen_opts: GenOptions) !void {
    const im_dir = try allocator.print("{s}/src/modules/im", .{project_dir});
    defer allocator.free(im_dir);
    try ensureDirGen(io, im_dir, gen_opts);

    const im_schema_path = try allocator.print("{s}/schema.sql", .{im_dir});
    defer allocator.free(im_schema_path);
    const im_schema = try generateImSchemaSql(allocator, gen_opts.sql_dialect);
    defer allocator.free(im_schema);
    try safeWrite(io, allocator, im_schema_path, im_schema, gen_opts);

    // ── module.zig ──
    const mod_path = try allocator.print("{s}/module.zig", .{im_dir});
    defer allocator.free(mod_path);
    try safeWrite(io, allocator, mod_path,
        \\//! @initialized by zmodu — AI may modify
        \\//! IM module — real-time messaging
        \\const std = @import("std");
        \\const zmodu = @import("zmodu");
        \\
        \\pub const info = zmodu.api.Module{
        \\    .name = "im",
        \\    .description = "Real-time messaging module",
        \\    .dependencies = &.{},
        \\    .is_internal = false,
        \\};
        \\
        \\pub fn init() !void { std.log.info("[im] initializing", .{}); }
        \\pub fn deinit() void { std.log.info("[im] shutting down", .{}); }
        \\pub fn registerHealthChecks(endpoint: *zmodu.HealthEndpoint) !void {
        \\    try endpoint.registerCheck("im", "IM module health", zmodu.HealthEndpoint.alwaysUp);
        \\}
        \\
        \\pub const model = @import("model.zig");
        \\pub const persistence = @import("persistence.zig");
        \\pub const service = @import("service.zig");
        \\pub const api = @import("api.zig");
        \\pub const gateway = @import("gateway.zig");
        \\pub const relay = @import("relay.zig");
        \\
    , gen_opts);

    // ── README.md ──
    const readme_path = try allocator.print("{s}/README.md", .{im_dir});
    defer allocator.free(readme_path);
    if (!fileExists(io, readme_path)) {
        try safeWrite(io, allocator, readme_path,
            \\# IM Module — Real-time Messaging
            \\
            \\## Architecture
            \\
            \\```
            \\Client (WS)                    Client (REST)
            \\    │                               │
            \\    ▼                               ▼
            \\┌─────────┐                   ┌─────────┐
            \\│Gateway  │  /im/ws            │  Api    │  /im/send
            \\│onConnect│◄──────────────────►│routes   │  /im/messages
            \\│onMessage│                   └────┬────┘
            \\│onClose  │                        │
            \\└────┬────┘                   ┌────▼────┐
            \\     │                        │ Service │
            \\┌────▼────────┐               │ CRUD    │
            \\│Connection   │               │ validate│
            \\│Registry     │               └────┬────┘
            \\│userId→conn  │                    │
            \\└────┬────────┘               ┌────▼───────┐
            \\     │                        │Persistence │
            \\┌────▼────┐                   │Repository  │
            \\│ Relay   │──push──┐          └────┬───────┘
            \\└─────────┘       │               │
            \\                  ▼          ┌────▼────┐
            \\           ┌──────────┐      │  SQLx   │
            \\           │WsSession │      │ Backend │
            \\           │.send()   │      └─────────┘
            \\           └──────────┘
            \\```
            \\
            \\## Data Flow
            \\
            \\### Send a message
            \\1. REST `POST /im/send {conversation_id, to_user_id, content}`
            \\2. `ImService.send()` → validates → inserts via Repository → calls `relay.deliver()`
            \\3. `ImRelay.deliver()` → JSON serializes → `ConnectionRegistry.sendToTenantUser(tenant_id, to_user_id, json)`
            \\4. `ConnectionRegistry` → looks up `WsSession` → calls `WsSession.send()` → writes WS text frame
            \\5. Client receives real-time push. If offline, message persists in DB for later pull.
            \\
            \\### Connect to WebSocket
            \\1. `GET /admin-api/im/ws` with `Upgrade: websocket` and an `Authorization: Bearer <jwt>` header — the gateway refuses the upgrade unless the token verifies (docs/reference/RUNTIME.md §12.14)
            \\2. Server handshake (RFC 6455) → `onConnect()` returns `WsSession` pointer
            \\3. `WsSession` registered in `ConnectionRegistry` under the verified user id
            \\4. Read loop: text **and binary** frames → `onMessage(..., kind)`; ping → pong; close → `onClose()` cleanup
            \\
            \\## REST API
            \\
            \\| Method | Path | Description |
            \\|--------|------|-------------|
            \\| `POST` | `/admin-api/im/send` | Send a message (pushes to online user) |
            \\| `GET` | `/admin-api/im/messages?conversationId=N&pageNo=1&pageSize=20` | List messages in conversation |
            \\| `GET` | `/admin-api/im/conversations?pageNo=1&pageSize=10` | List conversations of the authenticated user |
            \\
            \\### Request: POST /im/send
            \\```json
            \\{
            \\  "conversation_id": 1,
            \\  "from_user_id": 10,
            \\  "to_user_id": 20,
            \\  "content": "hello"
            \\}
            \\```
            \\### Response
            \\```json
            \\{"code":0,"msg":"","data":{"id":42,"conversation_id":1,"from_user_id":10,"to_user_id":20,"content":"hello","msg_type":1,"status":0,"created_at":1700000000,"updated_at":1700000000}}
            \\```
            \\
            \\## WebSocket
            \\
            \\**Endpoint:** `ws://host:port/admin-api/im/ws`
            \\
            \\**Authentication:** send the JWT as `Authorization: Bearer <token>`. `--with-auth` scaffolds already wire `im_gw.setVerifier(&app_sec, &wsBearerVerify)` in main.zig; without auth, call `setVerifier` with your own token check before any client can connect — the default (no verifier) refuses every upgrade.
            \\
            \\**Frames:**
            \\| Opcode | Direction | Purpose |
            \\|--------|-----------|---------|
            \\| 0x1 (text) | client↔server | JSON chat / typing (default scaffold) |
            \\| 0x2 (binary) | client↔server | Opaque bytes (protobuf / OpenIM-style); use `sendBinary` / `kind == .binary` |
            \\| 0x8 (close) | both | Normal disconnect |
            \\| 0x9 (ping) | either | Keepalive |
            \\| 0xA (pong) | either | Keepalive response |
            \\
            \\**Ping/Pong:** Server responds to ping frames automatically. No application-level heartbeat needed.
            \\
            \\**Cleanup:** stale connections are reaped by `ImGateway.cleanup()`. The scaffold calls it once at startup; schedule it yourself (cron/timer, ~every 30 s) for continuous reaping — there is no background sweeper.
            \\
            \\## Module Structure
            \\
            \\```
            \\src/modules/im/
            \\├── README.md         # This file
            \\├── module.zig        # Lifecycle + barrel re-exports
            \\├── model.zig         # Message, Conversation, Participant structs
            \\├── persistence.zig   # Repository(T) accessors
            \\├── service.zig       # CRUD + send() + validate
            \\├── api.zig           # REST handlers
            \\├── gateway.zig       # WS upgrade + ConnectionRegistry
            \\├── relay.zig         # Online message delivery
            \\└── tests.zig         # Integration tests
            \\```
            \\Custom logic goes straight into the generated files (marked `//! @initialized by zmodu — AI may modify`); regenerate with `zmodu scaffold --force` and review the `.gen.new` diffs.
            \\
            \\## Configuration
            \\
            \\No additional configuration needed. Uses the same database as the rest of the application.
            \\
            \\Create the tables before first use:
            \\```sql
            \\CREATE TABLE IF NOT EXISTS im_message (
            \\    id BIGSERIAL PRIMARY KEY,
            \\    conversation_id BIGINT NOT NULL,
            \\    from_user_id BIGINT NOT NULL,
            \\    to_user_id BIGINT NOT NULL,
            \\    content TEXT NOT NULL,
            \\    msg_type SMALLINT DEFAULT 1,
            \\    status SMALLINT DEFAULT 0,
            \\    created_at BIGINT NOT NULL,
            \\    updated_at BIGINT NOT NULL
            \\);
            \\
            \\CREATE TABLE IF NOT EXISTS im_conversation (
            \\    id BIGSERIAL PRIMARY KEY,
            \\    tenant_id BIGINT NOT NULL,
            \\    peer_id BIGINT NOT NULL DEFAULT 0,
            \\    conversation_type SMALLINT DEFAULT 1,
            \\    title TEXT NOT NULL,
            \\    last_message TEXT,
            \\    last_message_at BIGINT,
            \\    created_at BIGINT NOT NULL,
            \\    updated_at BIGINT NOT NULL
            \\);
            \\
            \\CREATE TABLE IF NOT EXISTS im_participant (
            \\    id BIGSERIAL PRIMARY KEY,
            \\    conversation_id BIGINT NOT NULL,
            \\    user_id BIGINT NOT NULL,
            \\    role SMALLINT DEFAULT 0,
            \\    joined_at BIGINT NOT NULL
            \\);
            \\```
            \\
            \\## Extension Points
            \\
            \\### service.zig — Custom business logic
            \\```zig
            \\pub fn searchMessages(self: *ImServiceExt, keyword: []const u8) ![]model.Message {
            \\    // Use self.backend for raw SQL queries
            \\    return self.backend.query(model.Message,
            \\        "SELECT * FROM im_message WHERE content LIKE '%' || ? || '%'", .{keyword});
            \\}
            \\```
            \\
            \\### api.zig — Custom endpoints (ComptimeRouter)
            \\```zig
            \\// Add rows to `pub const routes` (docs/reference/ROUTE_TABLE.md):
            \\.{ .method = .GET, .path = "search", .handler = searchMessages },
            \\```
            \\
            \\### onMessage — Custom WS frame handling
            \\Override the onMessage() function in gateway.zig:
            \\```zig
            \\// Parse JSON frames, dispatch to service methods
            \\fn onMessage(session_ptr: ?*anyopaque, msg: []const u8, kind: zmodu.http.WsFrameKind) void { ... }
            \\```
            \\
            \\## Key Types
            \\
            \\| Type | Location | Purpose |
            \\|------|----------|---------|
            \\| `ConnectionRegistry` | `zmodu.im.ConnectionRegistry` | userId→connection map |
            \\| `WsSession` | `gateway.zig` | Per-connection state + framer |
            \\| `WsFramer` | `zmodu.im.WsFramer` | RFC 6455 frame read/write |
            \\| `ImRelay` | `relay.zig` | Write DB + push to online |
            \\| `ImGateway` | `gateway.zig` | WS lifecycle + cleanup |
            \\
            \\## Performance
            \\
            \\- Single-node: all routing in-process, no external dependencies
            \\- Multi-node: add Redis bridge to `ImRelay` for cross-node delivery
            \\- Connection limit: bounded by OS file descriptors (~10k default, tunable)
            \\- Message throughput: limited by DB insert rate (~5k/s per connection on modern HW)
            \\
            \\## Testing
            \\
            \\```bash
            \\# Run IM-specific tests
            \\zig test src/modules/im/tests.zig --dep zmodu -Mzmodu=<path>/root.zig
            \\```
            \\
        , gen_opts);
    }

    // ── PERF.md ──
    const perf_path = try allocator.print("{s}/PERF.md", .{im_dir});
    defer allocator.free(perf_path);
    if (!fileExists(io, perf_path)) {
        try safeWrite(io, allocator, perf_path,
            \\# IM Performance Tuning Guide
            \\
            \\## Single-Machine Connection Limits
            \\
            \\| Configuration | Max Connections | Notes |
            \\|--------------|----------------|-------|
            \\| Default (dev) | ~10,000 | No tuning |
            \\| Production (tuned) | ~50,000 | Kernel params + TCP buffer reduction |
            \\| Optimized (io_uring) | ~100,000 | Linux 5.1+, io_uring event loop |
            \\| Scale-out (SO_REUSEPORT) | ~200,000+ | 4 processes × 50K |
            \\
            \\## Kernel Tuning (Linux)
            \\
            \\Apply these BEFORE starting the server:
            \\
            \\```bash
            \\# /etc/sysctl.conf or sysctl -w
            \\
            \\# File descriptors — 1M connections need ~1.1M fds
            \\fs.file-max = 2000000
            \\fs.nr_open = 2000000
            \\
            \\# TCP buffer sizes — matches Server.Config.socket_buffer_bytes = 2048
            \\# (framework default; set 0 for OS defaults on large responses).
            \\# min / default / max
            \\net.ipv4.tcp_rmem = "2048 4096 8192"
            \\net.ipv4.tcp_wmem = "2048 4096 8192"
            \\net.core.rmem_default = 4096
            \\net.core.wmem_default = 4096
            \\
            \\# TIME_WAIT reuse (for outbound connections)
            \\net.ipv4.tcp_tw_reuse = 1
            \\net.ipv4.tcp_fin_timeout = 15
            \\
            \\# Connection backlog
            \\net.core.somaxconn = 65535
            \\net.ipv4.tcp_max_syn_backlog = 65535
            \\
            \\# Conntrack (if using iptables/nftables)
            \\net.netfilter.nf_conntrack_max = 2000000
            \\
            \\# Port range for ephemeral ports
            \\net.ipv4.ip_local_port_range = 1024 65535
            \\
            \\# Disable slow start after idle
            \\net.ipv4.tcp_slow_start_after_idle = 0
            \\```
            \\
            \\Apply: `sysctl -p`
            \\
            \\## User Limits
            \\
            \\```bash
            \\# /etc/security/limits.conf
            \\*    soft    nofile    2000000
            \\*    hard    nofile    2000000
            \\```
            \\
            \\## Multi-Process Deployment (SO_REUSEPORT)
            \\
            \\The server uses `SO_REUSEPORT` by default on POSIX. Start N instances
            \\of the same binary — the kernel distributes connections across them:
            \\
            \\```bash
            \\#!/bin/bash
            \\export DB_HOST=127.0.0.1 DB_USER=root DB_PASS= DB_NAME=im_db
            \\
            \\for i in $(seq 1 4); do
            \\    HTTP_PORT=8080 ./myapp &
            \\done
            \\wait
            \\```
            \\
            \\Each process has its own event loop, BufferPool, and ConnectionRegistry.
            \\No shared state needed. To share online status across processes,
            \\add a Redis bridge to `ImRelay` (see relay.zig).
            \\
            \\## io_uring Mode (Linux 5.1+)
            \\
            \\Add to your main.zig before server.start():
            \\
            \\```zig
            \\var uring = try zmodu.im.WsUring.init(allocator, io, .{
            \\    .max_connections = 16384,
            \\});
            \\try uring.start();
            \\server.setWsUring(&uring);
            \\defer uring.stop();
            \\```
            \\
            \\WebSocket connections automatically use io_uring after handshake.
            \\HTTP requests continue using the fiber path. No code changes needed.
            \\
            \\## Memory Budget (per connection)
            \\
            \\| Component | Size | Notes |
            \\|-----------|------|-------|
            \\| WsSession struct | 120B | Gateway connection state |
            \\| ConnectionEntry | 48B | Registry shard entry |
            \\| Kernel TCP recv | 2KB | default `socket_buffer_bytes = 2048` |
            \\| Kernel TCP send | 2KB | default `socket_buffer_bytes = 2048` |
            \\| BufferPool (shared) | ~300MB | 75K × 4KB, pooled |
            \\| **Total per connection** | **~4.3KB** | |
            \\
            \\1M connections: ~4.3GB kernel + ~200MB user ≈ 4.5GB.
            \\Set `socket_buffer_bytes = 0` for OS-sized buffers on large responses.
            \\
            \\## Performance Benchmarks
            \\
            \\Run a quick benchmark with `wrk` or `websocat`:
            \\
            \\```bash
            \\# REST endpoint
            \\wrk -t4 -c100 -d30s http://localhost:8080/admin-api/im/conversations?userId=1
            \\
            \\# WebSocket (install websocat)
            \\for i in $(seq 1 10000); do
            \\    websocat "ws://localhost:8080/admin-api/im/ws?userId=$i" &
            \\done
            \\```
            \\
            \\## Troubleshooting
            \\
            \\**"Too many open files"**: Increase `ulimit -n` and `fs.file-max`.
            \\
            \\**"Cannot assign requested address"**: Increase `ip_local_port_range`.
            \\
            \\**Connection drops under load**: Check `net.core.somaxconn` and backlog.
            \\
            \\**High CPU with few connections**: Check for busy-polling loops.
            \\
        , gen_opts);
    }

    // ── model.zig ──
    const model_path = try allocator.print("{s}/model.zig", .{im_dir});
    defer allocator.free(model_path);
    try safeWrite(io, allocator, model_path,
        \\//! @initialized by zmodu — AI may modify
        \\//! IM data models
        \\pub const Message = struct {
        \\    pub const sql_table_name: []const u8 = "im_message";
        \\    id: ?i64 = null,
        \\    conversation_id: i64,
        \\    from_user_id: u64 = 0,
        \\    to_user_id: u64,
        \\    content: []const u8,
        \\    msg_type: i64 = 1,
        \\    status: i64 = 0,
        \\    created_at: i64 = 0,
        \\    updated_at: i64 = 0,
        \\};
        \\
        \\pub const Conversation = struct {
        \\    pub const sql_table_name: []const u8 = "im_conversation";
        \\    pub const sql_tenant_column: ?[]const u8 = "tenant_id";
        \\    id: ?i64 = null,
        \\    tenant_id: i64 = 0,
        \\    peer_id: i64 = 0,
        \\    conversation_type: i64 = 1,
        \\    title: []const u8,
        \\    last_message: ?[]const u8 = null,
        \\    last_message_at: ?i64 = null,
        \\    created_at: i64,
        \\    updated_at: i64,
        \\};
        \\
        \\pub const Participant = struct {
        \\    pub const sql_table_name: []const u8 = "im_participant";
        \\    id: ?i64 = null,
        \\    conversation_id: i64,
        \\    user_id: i64,
        \\    role: i64 = 0,
        \\    joined_at: i64,
        \\};
        \\
    , gen_opts);

    // ── persistence.zig ──
    const pers_path = try allocator.print("{s}/persistence.zig", .{im_dir});
    defer allocator.free(pers_path);
    try safeWrite(io, allocator, pers_path,
        \\//! @initialized by zmodu — AI may modify
        \\const std = @import("std");
        \\const data = @import("zmodu").data;
        \\const model = @import("model.zig");
        \\
        \\pub const ImPersistence = struct {
        \\    backend: data.SqlxBackend,
        \\    orm: data.orm.Orm(data.SqlxBackend),
        \\
        \\    pub fn init(backend: data.SqlxBackend) ImPersistence {
        \\        return .{ .backend = backend, .orm = .{ .backend = backend } };
        \\    }
        \\    pub fn messageRepo(self: *ImPersistence) data.Repository(model.Message) {
        \\        return .{ .orm = &self.orm };
        \\    }
        \\    pub fn conversationRepo(self: *ImPersistence) data.Repository(model.Conversation) {
        \\        return .{ .orm = &self.orm };
        \\    }
        \\    pub fn participantRepo(self: *ImPersistence) data.Repository(model.Participant) {
        \\        return .{ .orm = &self.orm };
        \\    }
        \\    pub fn touchConversation(self: *ImPersistence, conv_id: i64, last_message: []const u8, at: i64) !void {
        \\        var args = [_]data.sqlx.Value{ .{ .string = last_message }, .{ .int = at }, .{ .int = at }, .{ .int = conv_id } };
        \\        _ = try self.backend.exec("UPDATE im_conversation SET last_message = ?, last_message_at = ?, updated_at = ? WHERE id = ?", &args);
        \\    }
        \\};
        \\
    , gen_opts);

    // ── service.zig ──
    const svc_path = try allocator.print("{s}/service.zig", .{im_dir});
    defer allocator.free(svc_path);
    try safeWrite(io, allocator, svc_path,
        \\//! @initialized by zmodu — AI may modify
        \\const std = @import("std");
        \\const zmodu = @import("zmodu");
        \\const data = zmodu.data;
        \\const model = @import("model.zig");
        \\const persistence = @import("persistence.zig");
        \\
        \\pub const ImEvent = union(enum) { message_sent: MessageSent };
        \\pub const MessageSent = struct { msg: model.Message };
        \\
        \\pub const ImService = struct {
        \\    persistence: *persistence.ImPersistence,
        \\    relay: ?*anyopaque = null,
        \\    send_fn: ?*const fn (*anyopaque, i64, *const model.Message) anyerror!void = null,
        \\
        \\    pub fn init(p: *persistence.ImPersistence) ImService {
        \\        return .{ .persistence = p };
        \\    }
        \\
        \\    pub fn setRelay(self: *ImService, relay_ptr: *anyopaque, send_fn: *const fn (*anyopaque, i64, *const model.Message) anyerror!void) void {
        \\        self.relay = relay_ptr;
        \\        self.send_fn = send_fn;
        \\    }
        \\
        \\    pub fn send(self: *ImService, msg: model.Message) !model.Message {
        \\        var stamped = msg;
        \\        if (stamped.created_at == 0 or stamped.updated_at == 0) {
        \\            const now = zmodu.Time.wallClockSeconds(self.persistence.backend.client.io);
        \\            if (stamped.created_at == 0) stamped.created_at = now;
        \\            if (stamped.updated_at == 0) stamped.updated_at = now;
        \\        }
        \\        var repo = self.persistence.messageRepo();
        \\        const saved = try repo.insert(stamped);
        \\        try self.persistence.touchConversation(saved.conversation_id, saved.content, saved.created_at);
        \\        if (self.send_fn) |f| {
        \\            if (self.relay) |r| {
        \\                const TenantRow = struct { tenant_id: i64 };
        \\                const tenant_row = try self.persistence.backend.queryRow(TenantRow, "SELECT tenant_id FROM im_conversation WHERE id = ?", &.{.{ .int = saved.conversation_id }});
        \\                const tenant_id = if (tenant_row) |row| row.tenant_id else 0;
        \\                f(r, tenant_id, &saved) catch |send_err| {
        \\                    std.log.warn("[im] relay send failed: {s}", .{@errorName(send_err)});
        \\                };
        \\            }
        \\        }
        \\        return saved;
        \\    }
        \\
        \\    pub fn isParticipant(self: *ImService, conv_id: i64, user_id: i64, tenant_id: i64) !bool {
        \\        if (tenant_id <= 0) return false;
        \\        const CountRow = struct { count: i64 };
        \\        const row = try self.persistence.backend.queryRow(CountRow, "SELECT COUNT(*) AS count FROM im_participant p INNER JOIN im_conversation c ON c.id = p.conversation_id WHERE p.conversation_id = ? AND p.user_id = ? AND c.tenant_id = ?", &.{ .{ .int = conv_id }, .{ .int = user_id }, .{ .int = tenant_id } });
        \\        return if (row) |r| r.count > 0 else false;
        \\    }
        \\
        \\    /// Create a conversation and enroll the caller. `peer_id` only selects
        \\    /// 1:1 vs group type — the peer must join explicitly so a caller cannot
        \\    /// force another user into the thread.
        \\    pub fn createConversation(self: *ImService, tenant_id: i64, user_id: i64, title: []const u8, peer_id: i64) !model.Conversation {
        \\        const now = zmodu.Time.wallClockSeconds(self.persistence.backend.client.io);
        \\        var conv_repo = self.persistence.conversationRepo();
        \\        const conv = try conv_repo.insertUnscoped(.{
        \\            .id = null,
        \\            .tenant_id = tenant_id,
        \\            .peer_id = if (peer_id > 0) peer_id else 0,
        \\            .conversation_type = if (peer_id > 0) 1 else 2,
        \\            .title = title,
        \\            .created_at = now,
        \\            .updated_at = now,
        \\        });
        \\        const conv_id = conv.id orelse return error.InsertFailed;
        \\        var part_repo = self.persistence.participantRepo();
        \\        _ = try part_repo.insert(.{ .id = null, .conversation_id = conv_id, .user_id = user_id, .role = 1, .joined_at = now });
        \\        return conv;
        \\    }
        \\
        \\    /// Enroll the invited peer. Knowing a conversation id is not enough:
        \\    /// only `peer_id` may join, so a caller cannot walk ids into someone
        \\    /// else's thread.
        \\    pub fn joinConversation(self: *ImService, tenant_id: i64, conv_id: i64, user_id: i64) !bool {
        \\        if (tenant_id <= 0 or conv_id <= 0 or user_id <= 0) return false;
        \\        const PeerRow = struct { peer_id: i64 };
        \\        const conv = try self.persistence.backend.queryRow(PeerRow, "SELECT peer_id FROM im_conversation WHERE id = ? AND tenant_id = ?", &.{ .{ .int = conv_id }, .{ .int = tenant_id } });
        \\        if (conv == null) return false;
        \\        if (try self.isParticipant(conv_id, user_id, tenant_id)) return true;
        \\        // 1:1 threads stay invite-only. Group threads (`peer_id == 0`)
        \\        // remain joinable by any authenticated tenant member who knows
        \\        // the conversation id.
        \\        if (conv.?.peer_id > 0 and conv.?.peer_id != user_id) return false;
        \\        const now = zmodu.Time.wallClockSeconds(self.persistence.backend.client.io);
        \\        var part_repo = self.persistence.participantRepo();
        \\        _ = try part_repo.insert(.{ .id = null, .conversation_id = conv_id, .user_id = user_id, .role = 0, .joined_at = now });
        \\        return true;
        \\    }
        \\
        \\    pub fn getMessages(self: *ImService, conv_id: i64, page: usize, size: usize) !data.orm.PageResult(model.Message) {
        \\        var repo = self.persistence.messageRepo();
        \\        return try repo.findPageFiltered(self.persistence.backend.allocator, "WHERE conversation_id = ?", &.{.{ .int = conv_id }}, page, size);
        \\    }
        \\
        \\    pub fn getConversations(self: *ImService, tenant_id: i64, user_id: i64, page: usize, size: usize) !data.orm.PageResult(model.Conversation) {
        \\        const CountRow = struct { count: i64 };
        \\        const count_row = try self.persistence.backend.queryRow(CountRow, "SELECT COUNT(*) AS count FROM im_conversation c INNER JOIN im_participant p ON p.conversation_id = c.id WHERE p.user_id = ? AND c.tenant_id = ?", &.{ .{ .int = user_id }, .{ .int = tenant_id } });
        \\        const total: usize = if (count_row) |row| (if (row.count > 0) @intCast(row.count) else 0) else 0;
        \\        const limit: i64 = std.math.cast(i64, size) orelse return error.InvalidInput;
        \\        const raw_offset = if (page > 0) std.math.mul(usize, page - 1, size) catch return error.InvalidInput else 0;
        \\        const offset: i64 = std.math.cast(i64, raw_offset) orelse return error.InvalidInput;
        \\        var result = try self.persistence.backend.queryRows(model.Conversation, "SELECT c.id, c.tenant_id, c.peer_id, c.conversation_type, c.title, c.last_message, c.last_message_at, c.created_at, c.updated_at FROM im_conversation c INNER JOIN im_participant p ON p.conversation_id = c.id WHERE p.user_id = ? AND c.tenant_id = ? ORDER BY c.id DESC LIMIT ? OFFSET ?", &.{ .{ .int = user_id }, .{ .int = tenant_id }, .{ .int = limit }, .{ .int = offset } });
        \\        const owned = result.take();
        \\        const total_page = if (size > 0) @divCeil(total, size) else 0;
        \\        return .{ .items = owned.items, .arena = owned.arena, .page = page, .size = size, .total = total, .total_page = total_page };
        \\    }
        \\
        \\    pub fn validateMessage(_: *ImService, msg: model.Message) !void {
        \\        if (msg.content.len == 0) return error.ValidationFailed;
        \\    }
        \\};
        \\
    , gen_opts);

    // ── api.zig ──
    const api_path = try allocator.print("{s}/api.zig", .{im_dir});
    defer allocator.free(api_path);
    try safeWrite(io, allocator, api_path,
        \\//! @initialized by zmodu — AI may modify
        \\const std = @import("std");
        \\const zmodu = @import("zmodu");
        \\const http = zmodu.http;
        \\const sqlx = zmodu.data.sqlx;
        \\const service = @import("service.zig");
        \\const model = @import("model.zig");
        \\const gateway = @import("gateway.zig");
        \\const R = @import("../../shared/response.zig");
        \\
        \\pub const ImApi = struct {
        \\    service: *service.ImService,
        \\    /// Set before mount so `ws_routes` can resolve the gateway.
        \\    gateway: *gateway.ImGateway,
        \\
        \\    pub const module_name = "im";
        \\    pub const nest = .{"im"};
        \\    pub const State = @This();
        \\
        \\    pub fn init(svc: *service.ImService, gw: *gateway.ImGateway) ImApi {
        \\        return .{ .service = svc, .gateway = gw };
        \\    }
        \\
        \\    pub const routes = [_]http.RouteSpec(State){
        \\        .{ .method = .GET, .path = "conversations", .handler = listConversations },
        \\        .{ .method = .POST, .path = "conversations", .handler = createConversation },
        \\        .{ .method = .POST, .path = "conversations/join", .handler = joinConversation },
        \\        .{ .method = .GET, .path = "messages", .handler = listMessages },
        \\        .{ .method = .POST, .path = "send", .handler = sendMessage },
        \\    };
        \\
        \\    pub const ws_routes = [_]http.WsSpec(State){
        \\        .{
        \\            .path = "ws",
        \\            .on_connect = wsConnect,
        \\            .on_message = gateway.ImGateway.onMessage,
        \\            .on_close = gateway.ImGateway.onClose,
        \\            // A WS route has no enforcement point — the upgrade is answered before
        \\            // `router.match` and before any middleware — so the framework refuses
        \\            // any `auth` but `.public` here at compile time (docs/reference/RUNTIME.md §12.14).
        \\            // The identity is verified in `ImGateway.accept`.
        \\            .meta = .{ .auth = .public },
        \\        },
        \\    };
        \\
        \\    // The only WS callback that sees `ctx`. `accept` stores the gateway on
        \\    // the session so on_message / on_close can reach it without a global
        \\    // (docs/reference/ROUTE_TABLE.md §2.3.1).
        \\    fn wsConnect(ctx: *http.Context, framer: *anyopaque) ?*anyopaque {
        \\        const self: *ImApi = ctx.state(ImApi) catch return null;
        \\        return self.gateway.accept(ctx, framer);
        \\    }
        \\
        \\    fn requireTenant(ctx: *http.Context) !?i64 {
        \\        const raw = ctx.tenantId() orelse {
        \\            try R.wrapErr(ctx, .unauthorized, "tenant required");
        \\            return null;
        \\        };
        \\        const tid = std.fmt.parseInt(i64, raw, 10) catch {
        \\            try R.wrapErr(ctx, .unauthorized, "tenant required");
        \\            return null;
        \\        };
        \\        if (tid <= 0) {
        \\            try R.wrapErr(ctx, .unauthorized, "tenant required");
        \\            return null;
        \\        }
        \\        return tid;
        \\    }
        \\    fn createConversation(ctx: *http.Context, self: *State) !void {
        \\        const tenant_id = (try requireTenant(ctx)) orelse return;
        \\        const user_id = ctx.userIdInt(i64) orelse {
        \\            try R.wrapErr(ctx, .unauthorized, "user required");
        \\            return;
        \\        };
        \\        const title = ctx.queryStr("title", "New Chat");
        \\        const peer_id = ctx.queryInt(i64, "peerId", 0);
        \\        const conv = try self.service.createConversation(tenant_id, user_id, title, peer_id);
        \\        try R.wrapOk(ctx, conv);
        \\    }
        \\    fn joinConversation(ctx: *http.Context, self: *State) !void {
        \\        const tenant_id = (try requireTenant(ctx)) orelse return;
        \\        const user_id = ctx.userIdInt(i64) orelse {
        \\            try R.wrapErr(ctx, .unauthorized, "user required");
        \\            return;
        \\        };
        \\        const conv_id = ctx.queryInt(i64, "conversationId", 0);
        \\        if (conv_id <= 0) {
        \\            try R.wrapErr(ctx, .validation_failed, "missing conversationId");
        \\            return;
        \\        }
        \\        const joined = self.service.joinConversation(tenant_id, conv_id, user_id) catch {
        \\            try R.wrapErr(ctx, .server_error, "join failed");
        \\            return;
        \\        };
        \\        if (!joined) {
        \\            try R.wrapErr(ctx, .not_found, "not found");
        \\            return;
        \\        }
        \\        try R.wrapSuccess(ctx);
        \\    }
        \\    fn listConversations(ctx: *http.Context, self: *State) !void {
        \\        const tenant_id = (try requireTenant(ctx)) orelse return;
        \\        const page = ctx.queryInt(usize, "pageNo", 1);
        \\        var size = ctx.queryInt(usize, "pageSize", 10);
        \\        if (size == 0) size = 10;
        \\        size = @min(size, 100);
        \\        // From the identity the JWT middleware resolved, never from the query
        \\        // string: `?userId=` is attacker-controlled, so reading it would let any
        \\        // signed-in user list anyone's conversations (docs/reference/RUNTIME.md §12.14).
        \\        const user_id = ctx.userIdInt(i64) orelse {
        \\            try R.wrapErr(ctx, .unauthorized, "user required");
        \\            return;
        \\        };
        \\        var result = try self.service.getConversations(tenant_id, user_id, page, size);
        \\        defer result.deinit(self.service.persistence.backend.allocator);
        \\        try R.wrapList(ctx, result);
        \\    }
        \\
        \\    fn listMessages(ctx: *http.Context, self: *State) !void {
        \\        const tenant_id = (try requireTenant(ctx)) orelse return;
        \\        const conv_id = ctx.queryInt(i64, "conversationId", 0);
        \\        const user_id = ctx.userIdInt(i64) orelse {
        \\            try R.wrapErr(ctx, .unauthorized, "user required");
        \\            return;
        \\        };
        \\        if (!(try self.service.isParticipant(conv_id, user_id, tenant_id))) {
        \\            try R.wrapErr(ctx, .not_found, "not found");
        \\            return;
        \\        }
        \\        const page = ctx.queryInt(usize, "pageNo", 1);
        \\        var size = ctx.queryInt(usize, "pageSize", 20);
        \\        if (size == 0) size = 20;
        \\        size = @min(size, 100);
        \\        var result = try self.service.getMessages(conv_id, page, size);
        \\        defer result.deinit(self.service.persistence.backend.allocator);
        \\        try R.wrapList(ctx, result);
        \\    }
        \\
        \\    fn sendMessage(ctx: *http.Context, self: *State) !void {
        \\        const tenant_id = (try requireTenant(ctx)) orelse return;
        \\        const user_id = ctx.userIdInt(u64) orelse {
        \\            try R.wrapErr(ctx, .unauthorized, "user required");
        \\            return;
        \\        };
        \\        var msg = ctx.bindJson(model.Message) catch {
        \\            try R.wrapErr(ctx, .validation_failed, "invalid body");
        \\            return;
        \\        };
        \\        defer sqlx.freeScanned(ctx.allocator, model.Message, msg);
        \\        // Bind sender from the verified JWT subject so clients cannot spoof `from_user_id`.
        \\        msg.from_user_id = user_id;
        \\        self.service.validateMessage(msg) catch {
        \\            try R.wrapErr(ctx, .validation_failed, "validation failed");
        \\            return;
        \\        };
        \\        const sender_id = std.math.cast(i64, user_id) orelse {
        \\            try R.wrapErr(ctx, .validation_failed, "invalid user");
        \\            return;
        \\        };
        \\        if (!(try self.service.isParticipant(msg.conversation_id, sender_id, tenant_id))) {
        \\            try R.wrapErr(ctx, .not_found, "not found");
        \\            return;
        \\        }
        \\        const recipient_id = std.math.cast(i64, msg.to_user_id) orelse {
        \\            try R.wrapErr(ctx, .validation_failed, "invalid recipient");
        \\            return;
        \\        };
        \\        if (!(try self.service.isParticipant(msg.conversation_id, recipient_id, tenant_id))) {
        \\            try R.wrapErr(ctx, .not_found, "not found");
        \\            return;
        \\        }
        \\        const saved = try self.service.send(msg);
        \\        try R.wrapOk(ctx, saved);
        \\    }
        \\};
        \\
    , gen_opts);

    // ── relay.zig ──
    const relay_path = try allocator.print("{s}/relay.zig", .{im_dir});
    defer allocator.free(relay_path);
    try safeWrite(io, allocator, relay_path,
        \\//! @initialized by zmodu — AI may modify
        \\//! Single-node message relay: writes to DB, then pushes to online users via ConnectionRegistry.
        \\const std = @import("std");
        \\const zmodu = @import("zmodu");
        \\const model = @import("model.zig");
        \\
        \\pub const ImRelay = struct {
        \\    registry: *zmodu.im.ConnectionRegistry,
        \\    allocator: std.mem.Allocator,
        \\
        \\    pub fn init(registry: *zmodu.im.ConnectionRegistry, allocator: std.mem.Allocator) ImRelay {
        \\        return .{ .registry = registry, .allocator = allocator };
        \\    }
        \\
        \\    /// Called by ImService.send() after DB insert. Delivers to the online
        \\    /// user in the conversation's tenant, so the same user id in another
        \\    /// tenant cannot receive or replace this socket.
        \\    pub fn deliver(self: *ImRelay, tenant_id: i64, msg: *const model.Message) !void {
        \\        const json = try std.json.Stringify.valueAlloc(self.allocator, msg, .{});
        \\        defer self.allocator.free(json);
        \\        _ = self.registry.sendToTenantUser(tenant_id, msg.to_user_id, json);
        \\    }
        \\};
        \\
    , gen_opts);

    // ── gateway.zig ──
    const gw_path = try allocator.print("{s}/gateway.zig", .{im_dir});
    defer allocator.free(gw_path);
    try safeWrite(io, allocator, gw_path,
        \\//! @initialized by zmodu — AI may modify
        \\//! WebSocket gateway: WS upgrade + ConnectionRegistry integration.
        \\const std = @import("std");
        \\const zmodu = @import("zmodu");
        \\const http = zmodu.http;
        \\const ConnectionRegistry = zmodu.im.ConnectionRegistry;
        \\const WsFramer = zmodu.im.WsFramer;
        \\
        \\/// Per-connection session stored in ConnectionRegistry.
        \\pub const WsSession = struct {
        \\    user_id: u64,
        \\    tenant_id: i64 = 0,
        \\    conn_id: u32,
        \\    framer: WsFramer,
        \\    /// on_message / on_close receive only this session pointer (the HTTP
        \\    /// Context is gone by then, and on the io_uring path it is released
        \\    /// right after on_connect). Anything those callbacks need — the
        \\    /// gateway included — has to be stored here in `accept`.
        \\    gateway: *ImGateway,
        \\    mutex: std.Io.Mutex,
        \\    last_ping_tick: u64,
        \\
        \\    pub fn send(self: *WsSession, msg: []const u8) !void {
        \\        try self.sendFrame(.text, msg);
        \\    }
        \\
        \\    pub fn sendBinary(self: *WsSession, msg: []const u8) !void {
        \\        try self.sendFrame(.binary, msg);
        \\    }
        \\
        \\    pub fn sendFrame(self: *WsSession, kind: zmodu.http.WsFrameKind, msg: []const u8) !void {
        \\        self.mutex.lock(self.framer.io) catch return error.NotConnected;
        \\        defer self.mutex.unlock(self.framer.io);
        \\        try self.framer.writeData(kind, msg);
        \\    }
        \\};
        \\
        \\/// Called by onMessage when a data frame arrives. user_id is the sender; msg is payload bytes.
        \\/// Text frames carry JSON (default scaffold); binary frames carry opaque bytes (e.g. protobuf).
        \\pub const Identity = struct { user_id: u64, tenant_id: i64 };
        \\pub const MsgHandler = *const fn (ctx: *anyopaque, user_id: u64, tenant_id: i64, msg: []const u8) void;
        \\
        \\pub const ImGateway = struct {
        \\    allocator: std.mem.Allocator,
        \\    io: std.Io,
        \\    registry: ConnectionRegistry,
        \\    msg_handler: ?MsgHandler = null,
        \\    msg_ctx: ?*anyopaque = null,
        \\    verifier: ?*const fn (ctx: *anyopaque, token: []const u8) ?Identity = null,
        \\    verifier_ctx: ?*anyopaque = null,
        \\
        \\    pub fn init(allocator: std.mem.Allocator, io: std.Io) ImGateway {
        \\        return .{ .allocator = allocator, .io = io, .registry = ConnectionRegistry.init(allocator, io) };
        \\    }
        \\    pub fn deinit(self: *ImGateway) void { self.registry.deinit(); }
        \\    pub fn setMsgHandler(self: *ImGateway, handler: MsgHandler, ctx: *anyopaque) void { self.msg_handler = handler; self.msg_ctx = ctx; }
        \\    /// Prefer ComptimeRouter `ImApi.ws_routes`; kept for manual runtime-scope wiring.
        \\    pub fn register(self: *ImGateway, group: anytype, allocator: std.mem.Allocator) !void {
        \\        _ = allocator;
        \\        try group.ws("im/ws", onConnect, onMessage, onClose, @ptrCast(@alignCast(self)));
        \\    }
        \\    pub fn cleanup(self: *ImGateway) usize { return self.registry.tickAndCleanup(3); }
        \\
        \\    /// Resolves the connecting user from the bearer token, or null to
        \\    /// refuse. `verifier_ctx` is whatever `setVerifier` handed in
        \\    /// (the scaffold passes `*zmodu.security.AppSecurity`).
        \\    ///
        \\    /// **Null unless wired**, and that default is the point: this gateway
        \\    /// cannot guess an identity safely, so the unwired state refuses every
        \\    /// upgrade instead of trusting what the client sent
        \\    /// (docs/reference/RUNTIME.md §12.14). `--with-auth` scaffolds wire
        \\    /// `im_gw.setVerifier(&app_sec, &wsBearerVerify)` in main.zig.
        \\    pub fn setVerifier(self: *ImGateway, ctx: *anyopaque, v: *const fn (ctx: *anyopaque, token: []const u8) ?Identity) void {
        \\        self.verifier_ctx = ctx;
        \\        self.verifier = v;
        \\    }
        \\    fn verifyBearer(self: *ImGateway, ctx: *http.Context) ?Identity {
        \\        const v = self.verifier orelse return null;
        \\        const vctx = self.verifier_ctx orelse return null;
        \\        const header = ctx.header("authorization") orelse return null;
        \\        if (header.len <= 7 or !std.ascii.eqlIgnoreCase(header[0..7], "Bearer ")) return null;
        \\        return v(vctx, header[7..]);
        \\    }
        \\
        \\    /// Shared by legacy `register` and ComptimeRouter `ws_routes`.
        \\    pub fn accept(self: *ImGateway, ctx: *http.Context, raw_framer: *anyopaque) ?*anyopaque {
        \\        const framer: *WsFramer = @ptrCast(@alignCast(raw_framer));
        \\
        \\        // A **verified** identity or nothing. This used to read `?userId=` from
        \\        // the query string, which is attacker-controlled: any client could
        \\        // connect as any user (docs/reference/RUNTIME.md §12.14).
        \\        const ident = self.verifyBearer(ctx) orelse {
        \\            std.log.warn("[im] refusing a WS upgrade with no verified identity", .{});
        \\            return null;
        \\        };
        \\        if (ident.tenant_id <= 0) {
        \\            std.log.warn("[im] refusing a WS upgrade with no verified tenant", .{});
        \\            return null;
        \\        }
        \\        if (ident.user_id == 0) {
        \\            std.log.warn("[im] refusing a WS upgrade with no verified user", .{});
        \\            return null;
        \\        }
        \\        const user_id = ident.user_id;
        \\
        \\        const session = self.allocator.create(WsSession) catch return null;
        \\        session.* = .{
        \\            .user_id = user_id,
        \\            .tenant_id = ident.tenant_id,
        \\            .conn_id = 0,
        \\            .framer = framer.*,
        \\            .gateway = self,
        \\            .mutex = std.Io.Mutex.init,
        \\            .last_ping_tick = 0,
        \\        };
        \\        const conn_id = self.registry.registerForTenant(ident.tenant_id, user_id, @ptrCast(session), sendViaWsFramer);
        \\        if (conn_id == 0) {
        \\            self.allocator.destroy(session);
        \\            return null;
        \\        }
        \\        session.conn_id = conn_id;
        \\        std.log.info("[im] user {d} connected (conn={d})", .{ user_id, conn_id });
        \\        return @ptrCast(session);
        \\    }
        \\
        \\    fn onConnect(ctx: *http.Context, raw_framer: *anyopaque) ?*anyopaque {
        \\        const gw: *ImGateway = ctx.state(ImGateway) catch return null;
        \\        return gw.accept(ctx, raw_framer);
        \\    }
        \\
        \\    fn sendViaWsFramer(ctx: *anyopaque, msg: []const u8) anyerror!void {
        \\        const session: *WsSession = @ptrCast(@alignCast(ctx));
        \\        try session.send(msg);
        \\    }
        \\
        \\    pub fn onMessage(session_ptr: ?*anyopaque, msg: []const u8, kind: zmodu.http.WsFrameKind) void {
        \\        _ = kind; // .text = JSON IM; .binary = opaque (protobuf / OpenIM)
        \\        const session: *WsSession = @ptrCast(@alignCast(session_ptr orelse return));
        \\        if (session.gateway.msg_handler) |h| h(session.gateway.msg_ctx.?, session.user_id, session.tenant_id, msg);
        \\    }
        \\
        \\    pub fn onClose(session_ptr: ?*anyopaque) void {
        \\        const session: *WsSession = @ptrCast(@alignCast(session_ptr orelse return));
        \\        std.log.info("[im] user {d} disconnected (conn={d})", .{ session.user_id, session.conn_id });
        \\        session.gateway.registry.unregisterByConn(session.conn_id);
        \\        session.gateway.allocator.destroy(session);
        \\    }
        \\};
        \\
    , gen_opts);

    // ── ext/service.zig ──
    const ext_svc_path = try allocator.print("{s}/ext/service.zig", .{im_dir});
    defer allocator.free(ext_svc_path);
    if (false) {
        if (!fileExists(io, ext_svc_path)) {
            try safeWrite(io, allocator, ext_svc_path,
                \\// IM service extension — add custom business logic here.
                \\// @initialized — AI may modify freely.
                \\const std = @import("std");
                \\const zmodu = @import("zmodu");
                \\const ext_svc = @import("../service.zig");
                \\
                \\pub const ImServiceExt = struct {
                \\    svc: *ext_svc.ImService,
                \\    backend: zmodu.data.SqlxBackend,
                \\
                \\    pub fn init(svc: *ext_svc.ImService, backend: zmodu.data.SqlxBackend) ImServiceExt {
                \\        return .{ .svc = svc, .backend = backend };
                \\    }
                \\};
                \\
            , gen_opts);
        } // if(false) — ext/ removed
    }

    // ── ext/api.zig ──
    const ext_api_path = try allocator.print("{s}/ext/api.zig", .{im_dir});
    defer allocator.free(ext_api_path);
    if (false) {
        if (!fileExists(io, ext_api_path)) {
            try safeWrite(io, allocator, ext_api_path,
                \\// IM API extension — add custom endpoints here.
                \\// @initialized — AI may modify freely.
                \\const std = @import("std");
                \\const zmodu = @import("zmodu");
                \\const http = zmodu.http;
                \\const R = @import("../../../shared/response.zig");
                \\const ext_svc = @import("service.zig");
                \\
                \\pub const ImApiExt = struct {
                \\    ext: *ext_svc.ImServiceExt,
                \\
                \\    pub fn init(ext: *ext_svc.ImServiceExt) ImApiExt {
                \\        return .{ .ext = ext };
                \\    }
                \\
                \\    pub fn registerRoutes(self: *ImApi, group: anytype) !void {
                \\        _ = self;
                \\        _ = group;
                \\        // Add custom IM routes here
                \\    }
                \\};
                \\
            , gen_opts);
        } // if(false) — ext/ removed
    }

    // ── tests.zig ──
    const tests_path = try allocator.print("{s}/tests.zig", .{im_dir});
    defer allocator.free(tests_path);
    if (!fileExists(io, tests_path)) {
        try safeWrite(io, allocator, tests_path,
            \\//! Integration tests for IM module.
            \\const std = @import("std");
            \\const testing = std.testing;
            \\const zmodu = @import("zmodu");
            \\const model = @import("model.zig");
            \\const persistence = @import("persistence.zig");
            \\const service = @import("service.zig");
            \\const gateway = @import("gateway.zig");
            \\const relay = @import("relay.zig");
            \\const WsFramer = zmodu.im.WsFramer;
            \\
            \\test "model Message default values" {
            \\    const msg = model.Message{
            \\        .id = null,
            \\        .conversation_id = 1,
            \\        .from_user_id = 10,
            \\        .to_user_id = 20,
            \\        .content = "hello",
            \\        .created_at = 0,
            \\        .updated_at = 0,
            \\    };
            \\    try testing.expectEqual(@as(i64, 1), msg.msg_type);
            \\    try testing.expectEqual(@as(i64, 0), msg.status);
            \\    try testing.expectEqualStrings("hello", msg.content);
            \\}
            \\
            \\test "model Conversation default values" {
            \\    const conv = model.Conversation{
            \\        .id = null,
            \\        .title = "test",
            \\        .created_at = 0,
            \\        .updated_at = 0,
            \\    };
            \\    try testing.expectEqual(@as(i64, 1), conv.conversation_type);
            \\}
            \\
            \\test "model Participant default values" {
            \\    const p = model.Participant{
            \\        .id = null,
            \\        .conversation_id = 1,
            \\        .user_id = 10,
            \\        .joined_at = 0,
            \\    };
            \\    try testing.expectEqual(@as(i64, 0), p.role);
            \\}
            \\
            \\test "service validateMessage rejects empty content" {
            \\    var svc = service.ImService{ .persistence = undefined };
            \\    const msg = model.Message{
            \\        .id = null,
            \\        .conversation_id = 1,
            \\        .from_user_id = 10,
            \\        .to_user_id = 20,
            \\        .content = "",
            \\        .created_at = 0,
            \\        .updated_at = 0,
            \\    };
            \\    try testing.expectError(error.ValidationFailed, svc.validateMessage(msg));
            \\}
            \\
            \\test "service validateMessage accepts valid content" {
            \\    var svc = service.ImService{ .persistence = undefined };
            \\    const msg = model.Message{
            \\        .id = null,
            \\        .conversation_id = 1,
            \\        .from_user_id = 10,
            \\        .to_user_id = 20,
            \\        .content = "hello world",
            \\        .created_at = 0,
            \\        .updated_at = 0,
            \\    };
            \\    try svc.validateMessage(msg);
            \\}
            \\
            \\test "gateway init and deinit" {
            \\    var gw = gateway.ImGateway.init(testing.allocator, testing.io);
            \\    defer gw.deinit();
            \\    try testing.expectEqual(@as(usize, 0), gw.registry.onlineCount());
            \\}
            \\
            \\test "gateway cleanup returns 0 on empty" {
            \\    var gw = gateway.ImGateway.init(testing.allocator, testing.io);
            \\    defer gw.deinit();
            \\    try testing.expectEqual(@as(usize, 0), gw.cleanup());
            \\}
            \\
            \\test "ConnectionRegistry register unregister" {
            \\    var reg = zmodu.im.ConnectionRegistry.init(testing.allocator, testing.io);
            \\    defer reg.deinit();
            \\
            \\    var dummy: u8 = 0;
            \\    const cid = reg.register(42, @ptrCast(&dummy), testSendFn);
            \\    try testing.expect(cid > 0);
            \\    try testing.expect(reg.isOnline(42));
            \\    try testing.expectEqual(@as(usize, 1), reg.onlineCount());
            \\
            \\    reg.unregisterByConn(cid);
            \\    try testing.expect(!reg.isOnline(42));
            \\    try testing.expectEqual(@as(usize, 0), reg.onlineCount());
            \\}
            \\
            \\test "ConnectionRegistry sendToUser offline" {
            \\    var reg = zmodu.im.ConnectionRegistry.init(testing.allocator, testing.io);
            \\    defer reg.deinit();
            \\    try testing.expect(!reg.sendToUser(999, "nobody home"));
            \\}
            \\
            \\test "ConnectionRegistry heartbeat and cleanup" {
            \\    var reg = zmodu.im.ConnectionRegistry.init(testing.allocator, testing.io);
            \\    defer reg.deinit();
            \\
            \\    var dummy: u8 = 0;
            \\    const cid = reg.register(1, @ptrCast(&dummy), testSendFn);
            \\    try testing.expect(cid > 0);
            \\
            \\    _ = reg.tickAndCleanup(5);
            \\    try testing.expect(reg.isOnline(1));
            \\
            \\    reg.heartbeat(cid);
            \\    _ = reg.tickAndCleanup(5);
            \\    try testing.expect(reg.isOnline(1));
            \\}
            \\
            \\test "relay delivers to online user" {
            \\    var reg = zmodu.im.ConnectionRegistry.init(testing.allocator, testing.io);
            \\    defer reg.deinit();
            \\
            \\    var captured: [512]u8 = undefined;
            \\    var captured_len: usize = 0;
            \\    var ctx = RelayTestCtx{ .buf = &captured, .len = &captured_len };
            \\    _ = reg.register(1, @ptrCast(&ctx), relayTestSendFn);
            \\
            \\    var r = relay.ImRelay.init(&reg, testing.allocator);
            \\    const msg = model.Message{
            \\        .id = null, .conversation_id = 1,
            \\        .from_user_id = 10, .to_user_id = 1,
            \\        .content = "ping", .created_at = 0, .updated_at = 0,
            \\    };
            \\    try r.deliver(0, &msg);
            \\    try testing.expect(captured_len > 0);
            \\}
            \\
            \\
            \\test "WsFramer frame encode/decode round-trip" {
            \\    // Encode a text frame manually
            \\    var wbuf: [256]u8 = undefined;
            \\    var payload = "hello world";
            \\
            \\    // Encode via write frame logic (inline for test)
            \\    var header: [6]u8 = undefined;
            \\    header[0] = 0x80 | 0x1;
            \\    header[1] = @intCast(payload.len);
            \\    @memcpy(wbuf[0..2], header[0..2]);
            \\    @memcpy(wbuf[2..][0..payload.len], payload);
            \\    const frame_len = 2 + payload.len;
            \\
            \\    // Decode: parse header
            \\    try testing.expectEqual(@as(u8, 0x1), wbuf[0] & 0x0F);
            \\    try testing.expectEqual(@as(usize, payload.len), wbuf[1] & 0x7F);
            \\    try testing.expectEqualStrings(payload, wbuf[2..frame_len]);
            \\}
            \\
            \\test "WsSession send via mocked framer" {
            \\    var session = gateway.WsSession{
            \\        .user_id = 1,
            \\        .conn_id = 100,
            \\        .framer = WsFramer.init(undefined, undefined),
            \\        .gateway = undefined,
            \\        .mutex = std.Io.Mutex.init,
            \\        .last_ping_tick = 0,
            \\    };
            \\    try testing.expectEqual(@as(u64, 1), session.user_id);
            \\    try testing.expectEqual(@as(u32, 100), session.conn_id);
            \\}
            \\
            \\test "BufferPool stress: acquire/release many buffers" {
            \\    var pool = zmodu.im.BufferPool.init(testing.allocator, testing.io, 50);
            \\    defer pool.deinit();
            \\
            \\    var buffers: [50][]u8 = undefined;
            \\    for (&buffers) |*b| b.* = try pool.acquire();
            \\    try testing.expectError(error.PoolExhausted, pool.acquire());
            \\
            \\    for (&buffers) |*b| pool.release(b.*);
            \\    try testing.expectEqual(@as(usize, 50), pool.available());
            \\}
            \\
            \\test "ConnectionRegistry parallel: unique user IDs per shard" {
            \\    var reg = zmodu.im.ConnectionRegistry.init(testing.allocator, testing.io);
            \\    defer reg.deinit();
            \\
            \\    var dummy: u8 = 0;
            \\    // Register users across different shards
            \\    for (0..256) |i| {
            \\        const uid: u64 = @intCast(i);
            \\        const cid = reg.register(uid, @ptrCast(&dummy), testSendFn);
            \\        try testing.expect(cid > 0);
            \\        try testing.expect(reg.isOnline(uid));
            \\    }
            \\    try testing.expectEqual(@as(usize, 256), reg.onlineCount());
            \\
            \\    // Check online users
            \\    var users: [256]u64 = undefined;
            \\    const count = reg.onlineUsers(&users);
            \\    try testing.expectEqual(@as(usize, 256), count);
            \\
            \\    // Cleanup all
            \\    for (0..256) |i| {
            \\        const uid: u64 = @intCast(i);
            \\        reg.unregister(uid);
            \\    }
            \\    try testing.expectEqual(@as(usize, 0), reg.onlineCount());
            \\}
            \\
            \\test "relay deliver content verification" {
            \\    var reg = zmodu.im.ConnectionRegistry.init(testing.allocator, testing.io);
            \\    defer reg.deinit();
            \\
            \\    var captured: [512]u8 = undefined;
            \\    var captured_len: usize = 0;
            \\    var ctx = RelayTestCtx{ .buf = &captured, .len = &captured_len };
            \\    _ = reg.register(1, @ptrCast(&ctx), relayTestSendFn);
            \\
            \\    var r = relay.ImRelay.init(&reg, testing.allocator);
            \\    const msg = model.Message{
            \\        .id = null, .conversation_id = 42,
            \\        .from_user_id = 10, .to_user_id = 1,
            \\        .content = "ping-42", .created_at = 100, .updated_at = 200,
            \\    };
            \\    try r.deliver(0, &msg);
            \\    try testing.expect(captured_len > 0);
            \\    // Verify JSON contains key fields
            \\    const json = captured[0..captured_len];
            \\    try testing.expect(std.mem.indexOf(u8, json, "ping-42") != null);
            \\    try testing.expect(std.mem.indexOf(u8, json, "conversation_id") != null);
            \\}
            \\
            \\const RelayTestCtx = struct { buf: *[512]u8, len: *usize };
            \\
            \\fn relayTestSendFn(ctx: *anyopaque, msg: []const u8) anyerror!void {
            \\    const tc: *RelayTestCtx = @ptrCast(@alignCast(ctx));
            \\    @memcpy(tc.buf.*[0..@min(msg.len, tc.buf.len)], msg);
            \\    tc.len.* = msg.len;
            \\}
            \\
            \\fn testSendFn(ctx: *anyopaque, msg: []const u8) anyerror!void {
            \\    _ = ctx;
            \\    _ = msg;
            \\}
            \\
        , gen_opts);
    }
}

fn generateLifeDir(io: std.Io, allocator: std.mem.Allocator, out_dir: []const u8, project_name: []const u8, table_count: usize, module_count: usize, gen_opts: GenOptions) !void {
    const life_dir = try allocator.print("{s}/.life", .{out_dir});
    defer allocator.free(life_dir);
    try ensureDirGen(io, life_dir, gen_opts);
    const td = try allocator.print("{s}/tree", .{life_dir});
    defer allocator.free(td);
    try ensureDirGen(io, td, gen_opts);
    const md = try allocator.print("{s}/memory", .{life_dir});
    defer allocator.free(md);
    try ensureDirGen(io, md, gen_opts);

    // DNA.md — minimal birth record
    const dp = try allocator.print("{s}/DNA.md", .{life_dir});
    defer allocator.free(dp);
    var dna: std.ArrayList(u8) = .empty;
    defer dna.deinit(allocator);
    try dna.print(allocator, "# {s}\ngenesis: zmodu scaffold\ntables: {d}\nmodules: {d}\nframework: zmodu v{s}\nzig: 0.17.1\n", .{ project_name, table_count, module_count, ZMODU_VERSION });
    try safeWrite(io, allocator, dp, dna.items, gen_opts);

    // manifest.json — compact
    const mp = try allocator.print("{s}/manifest.json", .{life_dir});
    defer allocator.free(mp);
    const mf_json = try allocator.print("{{\"name\":\"{s}\",\"modules\":{d},\"tables\":{d},\"v\":\"0.1.0\"}}\n", .{ project_name, module_count, table_count });
    defer allocator.free(mf_json);
    try safeWrite(io, allocator, mp, mf_json, gen_opts);

    // tree/v0.1.0.md — genesis node
    const tpath = try allocator.print("{s}/v0.1.0.md", .{td});
    defer allocator.free(tpath);
    var tree_buf: std.ArrayList(u8) = .empty;
    defer tree_buf.deinit(allocator);
    try tree_buf.print(allocator, "# v0.1.0 genesis\nzmodu scaffold\n{d} tables → {d} modules\n", .{ table_count, module_count });
    try safeWrite(io, allocator, tpath, tree_buf.items, gen_opts);

    // memory/decisions.jsonl — seed
    const dpath = try allocator.print("{s}/decisions.jsonl", .{md});
    defer allocator.free(dpath);
    try safeWrite(io, allocator, dpath, "{\"t\":\"genesis\",\"d\":\"zmodu scaffold\",\"v\":\"0.1.0\"}\n", gen_opts);

    // fingerprint
    const fp = try allocator.print("{s}/fingerprint.sha256", .{life_dir});
    defer allocator.free(fp);
    try safeWrite(io, allocator, fp, "genesis-v0.1.0\n", gen_opts);
}

/// AI coding aids: copy-pasteable, compile-oriented templates plus a one-command
/// verification loop. `zmodu context --json` advertises these exact paths.
fn generateAiScaffolding(io: std.Io, allocator: std.mem.Allocator, project_dir: []const u8, gen_opts: GenOptions) !void {
    const tpl_dir = try allocator.print("{s}/.zmodu/templates", .{project_dir});
    defer allocator.free(tpl_dir);
    try ensureDirGen(io, tpl_dir, gen_opts);

    // `zmodu scaffold` emits the built-in sqlx stack; stack selection for zent
    // projects happens via `zmodu context --init-templates` (#47).
    for (ai_templates.names) |name| {
        const path = try std.fs.path.join(allocator, &.{ tpl_dir, name });
        defer allocator.free(path);
        try safeWrite(io, allocator, path, ai_templates.bodyFor(name, false), gen_opts);
    }

    const script_dir = try allocator.print("{s}/scripts", .{project_dir});
    defer allocator.free(script_dir);
    try ensureDirGen(io, script_dir, gen_opts);
    const dev_path = try allocator.print("{s}/dev.sh", .{script_dir});
    defer allocator.free(dev_path);
    try safeWrite(io, allocator, dev_path,
        \\#!/usr/bin/env bash
        \\# One-command AI verification loop (forces real test execution, never cached replay).
        \\# Run with `bash scripts/dev.sh` (generated scripts are written 0644).
        \\set -euo pipefail
        \\cd "$(dirname "$0")/.."
        \\zig fmt --check src build.zig
        \\zig build
        \\zig build test -Dtest-force-run=true
        \\zmodu doctor
        \\zmodu harden
        \\zmodu audit --json
        \\
    , gen_opts);
}

fn generateAgentSkills(io: std.Io, allocator: std.mem.Allocator, out_dir: []const u8, gen_opts: GenOptions) !void {
    const usage_info = try context_mod.scanUsage(allocator, io, out_dir);
    const stack_kind: skill_cards.StackKind = switch (usage_info.stack) {
        .sqlx => .sqlx,
        .zent => .zent,
        .mixed => .mixed,
    };
    const skills_dir = try allocator.print("{s}/.agents/skills", .{out_dir});
    defer allocator.free(skills_dir);
    try ensureDirGen(io, skills_dir, gen_opts);

    const skill_dirs = [_][]const u8{ "zmodu", "zmodu-build", "zmodu-life", "zmodu-project", "zmodu-module", "zmodu-api", "zmodu-orm", "zmodu-analyze", "zmodu-translate", "zmodu-harness", "zmodu-plugin" };
    for (skill_dirs) |sd| {
        const d = try allocator.print("{s}/{s}", .{ skills_dir, sd });
        defer allocator.free(d);
        try ensureDirGen(io, d, gen_opts);
    }

    // zmodu (master coding skill — current best practices)
    const sz = try allocator.print("{s}/zmodu/SKILL.md", .{skills_dir});
    defer allocator.free(sz);
    var master: std.ArrayList(u8) = .empty;
    defer master.deinit(allocator);
    try master.appendSlice(allocator,
        \\---
        \\name: zmodu
        \\description: Encodes current zmodu coding rules for ComptimeRouter routes, Path A JWT, module layers, tenant isolation, Zig 0.17, and doctor/harden gates. Use when writing, reviewing, scaffolding, or fixing a zmodu application, including modules, HTTP APIs, auth, and SQL.
        \\---
        \\
        \\# zmodu coding
        \\
        \\Read `AGENTS.md` first. If a skill and `AGENTS.md` disagree, follow `AGENTS.md`.
        \\`docs/ai/AI_SKILLS.md` (when present) is a product runtime catalog, not this guide.
        \\
        \\## Required
        \\- Routes: `pub const routes` + `Router(State).mountAll`. Paths have no leading `/`.
        \\- Auth Path A: `jwtAuthFromCatalogWithPermissions` + `permissionGateWith(.rbac)`. Handlers read attrs only.
        \\- `user_data` is ComptimeRouter `*State`. Use `ctx.state(T)`.
        \\- Respond with `ctx.json` / `http.respondErr` / extractors.
        \\- Five files: model / persistence / service / api / module. SQL stays in persistence.zig.
        \\- Cross-module imports: `service.zig` / `api.zig` / `model.zig` / `events.zig`, listed in `dependencies`.
        \\- Tenant id comes from JWT `aud` attr. Never take tenant_id or user_id from query, form, body, or path.
        \\- Entropy: `std.Io.randomSecure(io, buf)`.
        \\- Call `productionProfile` before routes. Uploads go through `UploadGuard`.
        \\- Deliver with `zig build test`, `zmodu doctor`, and `zmodu harden`.
        \\
        \\
    );
    try master.appendSlice(allocator, skill_cards.sqlSection(stack_kind));
    try master.appendSlice(allocator,
        \\## Forbidden
        \\- `registerRoutes`, `resolve(ctx)`, `group.get("/path")`, `@ptrCast(ctx.user_data)`
        \\- Re-checking Bearer in handlers; `sendSuccess` / `sendFail`; string-built SQL
        \\- `scanModules` / `startAll`
        \\- Importing another module's `persistence.zig` or `root.zig`
        \\- `std.Io.random` or a seeded non-CSPRNG for tokens, salts, or challenges
        \\- `verifyPaymentAllowAll` outside development
        \\
        \\## Handler shape
        \\```zig
        \\pub const routes = [_]http.RouteSpec(State){
        \\    .{ .method = .GET, .path = "{id}", .handler = getOne, .meta = .{ .auth = .jwt, .permission = "things:read" } },
        \\};
        \\
        \\fn getOne(ctx: *http.Context, self: *State) !void {
        \\    const id = try ctx.paramInt(i64, "id");
        \\    _ = self;
        \\    _ = id;
        \\    try ctx.jsonStruct(200, .{ .ok = true });
        \\}
        \\```
        \\
    );
    try safeWrite(io, allocator, sz, master.items, gen_opts);

    // zmodu-build (master skill — always start here)
    const sb = try allocator.print("{s}/zmodu-build/SKILL.md", .{skills_dir});
    defer allocator.free(sb);
    try safeWrite(io, allocator, sb,
        \\---
        \\name: zmodu-build
        \\description: Build complete zmodu backend — greenfield/SQL/migration. zmodu generates all possible code, AI fills only gaps. Always start here.
        \\---
        \\
        \\# zmodu Build — First Principle
        \\
        \\**zmodu generates everything possible. AI only writes what zmodu cannot.**
        \\
        \\## Mode Selection
        \\```
        \\Have SQL schema? → Mode 2 (Brownfield)
        \\Have reference project (Java/PHP/Go/Rust)? → Mode 3 (Migration)
        \\Neither? → Mode 1 (Greenfield)
        \\```
        \\
        \\## Mode 1: Greenfield (from requirements)
        \\```bash
        \\# 1. Design schema → schema.sql (AI assists)
        \\# 2. zmodu generates full project
        \\zmodu scaffold --sql schema.sql --name <project> --with-events --with-resilience --with-metrics
        \\# 3. Verify: zig build (must be 0 errors)
        \\# 4. AI fills: add custom methods to service.zig, routes to api.zig.
        \\```
        \\
        \\## Mode 2: Brownfield (from SQL)
        \\```bash
        \\# 1. Verify SQL: grep "CREATE TABLE\|FOREIGN KEY" schema.sql
        \\# 2. zmodu generates full project
        \\zmodu scaffold --sql schema.sql --name <project> --with-events --with-auth
        \\# 3. Verify: zig build
        \\# 4. AI adds: JOIN queries, business rules, auth logic
        \\```
        \\
        \\## Mode 3: Migration (from Java/PHP/Go/Rust)
        \\```bash
        \\# 1. Analyze source → extract SQL + routes
        \\# 2. zmodu generates from extracted SQL
        \\zmodu scaffold --sql schema.sql --name <project>
        \\# 3. AI translates: service logic diff, custom endpoints
        \\# 4. Verify: zig build test && zmodu doctor && zmodu harden
        \\```
        \\
        \\## AI Edit Rules
        \\### All files marked @initialized are editable:
        \\`model.zig` `persistence.zig` `service.zig` `api.zig` `module.zig` `main.zig` `build.zig`
        \\### No ext/ needed — AI modifies generated files directly.
        \\### After regeneration, AI merges schema changes manually.
        \\
        \\## Verify after every change
        \\```bash
        \\zig build && zig build test
        \\zmodu doctor
        \\zmodu harden
        \\```
        \\Follow the `zmodu` skill and `AGENTS.md` for routes, auth, and tenant rules.
        \\
    , gen_opts);

    // zmodu-life
    const sl = try allocator.print("{s}/zmodu-life/SKILL.md", .{skills_dir});
    defer allocator.free(sl);
    try safeWrite(io, allocator, sl,
        \\---
        \\name: zmodu-life
        \\description: Project digital life system. Use zmodu life CLI for all .life/ operations. Read .life/ on first contact. Record decisions via JSONL. Evolve milestones via tree/.
        \\---
        \\
        \\# Digital Life — Use CLI, not manual file ops
        \\
        \\## First Contact (BEFORE any code change)
        \\```bash
        \\cat .life/DNA.md && zmodu life tree && cat .life/memory/decisions.jsonl
        \\```
        \\
        \\## Record Decision (after every code change)
        \\```bash
        \\echo '{{"t":"FEAT|FIX|ARCH|PERF|SEC","d":"<what>","r":"<why>","f":["<file>"]}}' >> .life/memory/decisions.jsonl
        \\```
        \\
        \\## Record Milestone
        \\```bash
        \\zmodu life evolve v0.2.0 "order state machine complete"
        \\zmodu life tree        # verify
        \\zmodu life fingerprint  # verify fingerprint changed
        \\```
        \\
        \\## NEVER do this
        \\`vim .life/tree/v0.2.0.md`  → use `zmodu life evolve`
        \\`echo "x" > .life/fingerprint.sha256` → use `zmodu life fingerprint`
        \\`rm .life/*` → never delete evolutionary memory
        \\
    , gen_opts);

    // zmodu-project
    const sp = try allocator.print("{s}/zmodu-project/SKILL.md", .{skills_dir});
    defer allocator.free(sp);
    try safeWrite(io, allocator, sp,
        \\---
        \\name: zmodu-project
        \\description: Navigate and understand a zmodu project. Use when exploring the codebase, understanding module conventions, or learning the project layout.
        \\---
        \\
        \\# zmodu Project Navigation
        \\
        \\## Module Structure (5 files per module)
        \\```
        \\src/modules/<name>/
        \\├── module.zig      # lifecycle + barrel re-exports + health checks
        \\├── model.zig       # data structs (sql_table_name + fields)
        \\├── persistence.zig # ORM repositories → data.Repository(T)
        \\├── service.zig     # business logic + EventBus(T) + CRUD
        \\└── api.zig         # pub const routes + typed handlers
        \\```
        \\
        \\## Module Contract
        \\```zig
        \\pub const info = api.Module{ .name = "x", .dependencies = &.{}, .is_internal = false };
        \\pub fn init() !void { ... }
        \\pub fn deinit() void { ... }
        \\pub fn registerHealthChecks(endpoint: *zmodu.HealthEndpoint) !void { ... }
        \\```
        \\
        \\## Import Conventions
        \\- module.zig → `const api = zmodu.api;`
        \\- persistence.zig → `const data = @import("zmodu").data;`
        \\- service.zig → `const data = zmodu.data;`
        \\- api.zig → `const http = @import("zmodu").http;`
        \\
        \\## Building
        \\```bash
        \\zig build              # compile
        \\zig build run          # run (reads HTTP_PORT, DB_* env vars)
        \\zig build test         # run all tests
        \\```
        \\
    , gen_opts);

    // zmodu-module
    const sm = try allocator.print("{s}/zmodu-module/SKILL.md", .{skills_dir});
    defer allocator.free(sm);
    try safeWrite(io, allocator, sm,
        \\---
        \\name: zmodu-module
        \\description: Create a new zmodu module. Use when adding a domain module, CRUD resource, or business logic unit.
        \\---
        \\
        \\# Create a zmodu Module
        \\
        \\## Quick Start
        \\```bash
        \\zmodu module <name>          # CLI scaffold
        \\zmodu orm --sql s.sql --out src/modules  # from SQL
        \\```
        \\
        \\## Manual Creation Checklist
        \\1. `mkdir -p src/modules/<name>`
        \\2. Create 5 files: module.zig, model.zig, persistence.zig, service.zig, api.zig
        \\3. Wire into `src/main.zig`:
        \\   - Import: `const <name> = @import("modules/<name>/module.zig");`
        \\   - Init: `var x_p = <name>.persistence.XPersistence.init(backend);`
        \\   - Routes: `try admin.mount(<name>.api.XApi, &<name>_api);`
        \\   - Lifecycle: `.build(.{ ..., <name>, ... })`
        \\
        \\## Model Rules
        \\- `sql_table_name` const maps to database table
        \\- NOT NULL → non-optional, nullable → `?Type`
        \\- Primary key: `id: i64` (auto-detected by ORM)
        \\- VARCHAR/TEXT → `[]const u8`, INT → `i64`, FLOAT → `f64`
        \\- No hand-written jsonStringify needed
        \\
        \\## Service Pattern
        \\```zig
        \\pub fn listThings(self: *S, page: usize, size: usize) !data.orm.PageResult(model.Thing) {
        \\    var repo = self.persistence.thingRepo();
        \\    return try repo.findPage(page, size);
        \\}
        \\```
        \\
        \\## Zig Keywords → _mod suffix
        \\return → return_mod, error → error_mod, test → test_mod, app → app_mod
        \\
        \\## Subdomains (large modules)
        \\- Stay flat (5 files) until one module owns multiple table groups or change cadences.
        \\- Declare `Module.domains` with `public`, `allowed` (acyclic), `owns` (one owner per table), and optional `interfaces`.
        \\- Grouping folders that only compose subdomains (e.g. `trade/`) go in `Module.aggregate`; they may import only subdomain public surfaces, and subdomains must not import them.
        \\- Prefer `eventBus`/outbox for side effects; use a composition-layer service + re-exported `Tx` when one DB transaction spans subdomains.
        \\- Promote a capability to a top-level module when multiple top-level modules depend on it.
        \\- Verify boundaries with `zmodu doctor` or `zmodu.modulith.verify`.
        \\
    , gen_opts);

    // zmodu-api
    const sa = try allocator.print("{s}/zmodu-api/SKILL.md", .{skills_dir});
    defer allocator.free(sa);
    try safeWrite(io, allocator, sa,
        \\---
        \\name: zmodu-api
        \\description: Add REST API endpoints to a zmodu module. Use when adding routes, custom handlers, or middleware.
        \\---
        \\
        \\# Add REST API Endpoints
        \\
        \\Read `AGENTS.md` and the `zmodu` skill first.
        \\
        \\## Route table
        \\```zig
        \\pub const module_name = "things";
        \\pub const nest = .{"things"};
        \\pub const State = @This();
        \\
        \\pub const routes = [_]http.RouteSpec(State){
        \\    .{ .method = .GET, .path = "", .handler = listThings, .meta = .{ .auth = .jwt, .permission = "things:read" } },
        \\    .{ .method = .GET, .path = "{id}", .handler = getThing, .meta = .{ .auth = .jwt, .permission = "things:read" } },
        \\    .{ .method = .POST, .path = "", .handler = createThing, .meta = .{ .auth = .jwt, .permission = "things:write" } },
        \\};
        \\```
        \\Mount in main with `Router.mountAll`. Paths have no leading `/`.
        \\
        \\## Handler Pattern
        \\```zig
        \\fn getThing(ctx: *http.Context, self: *State) !void {
        \\    const id = try ctx.paramInt(i64, "id");
        \\    const row = try self.service.getThing(id);
        \\    try ctx.jsonStruct(200, row);
        \\}
        \\```
        \\Read identity from attrs (`ctx.userId()`, `ctx.tenantId()`). Use `http.extractJson` / `http.respondErr`.
        \\
        \\## Standard REST Routes
        \\| Method | Path | Handler |
        \\|--------|------|---------|
        \\| GET | `` | list (paginated) |
        \\| GET | `{id}` | get by id |
        \\| POST | `` | create |
        \\| PUT | `{id}` | update |
        \\| DELETE | `{id}` | delete |
        \\
    , gen_opts);

    // zmodu-orm
    const so = try allocator.print("{s}/zmodu-orm/SKILL.md", .{skills_dir});
    defer allocator.free(so);
    try safeWrite(io, allocator, so,
        \\---
        \\name: zmodu-orm
        \\description: Generate ORM modules from SQL schema. Use when creating persistence layers or scaffolding from CREATE TABLE statements.
        \\---
        \\
        \\# Generate ORM from SQL
        \\
        \\## Commands
        \\```bash
        \\zmodu orm --sql schema.sql --out src/modules           # auto-group
        \\zmodu orm --sql s.sql --module name --force            # single module
        \\zmodu scaffold --sql s.sql --name app --with-metrics   # full project
        \\```
        \\
        \\## SQL Type → Zig Type
        \\| SQL | Zig |
        \\|-----|-----|
        \\| INT/BIGINT/SERIAL | `i64` |
        \\| VARCHAR/TEXT/JSON | `[]const u8` |
        \\| BOOLEAN | `bool` |
        \\| FLOAT/DOUBLE/DECIMAL | `f64` |
        \\| DATETIME/TIMESTAMP | `[]const u8` |
        \\
        \\## Auto-Grouping
        \\Tables with common prefix (e.g. `order_`) → single module.
        \\Prefix is stripped from model names and route paths.
        \\
        \\## FOREIGN KEY → Dependency
        \\`FOREIGN KEY (user_id) REFERENCES user(id)` → module depends on "user"
        \\
        \\## Regeneration Safety
        \\Custom logic in service.zig and api.zig. AI may modify freely.
        \\Use `--force` to overwrite, `--dry-run` to preview.
        \\
    , gen_opts);

    // zmodu-analyze
    const san = try allocator.print("{s}/zmodu-analyze/SKILL.md", .{skills_dir});
    defer allocator.free(san);
    try safeWrite(io, allocator, san,
        \\---
        \\name: zmodu-analyze
        \\description: Analyze Java/PHP project to extract schema, routes, module boundaries. Use when migrating legacy backend to zmodu.
        \\---
        \\
        \\# Analyze Legacy Backend
        \\
        \\## Phase 1 of Migration Harness
        \\
        \\## Detect Framework
        \\```bash
        \\find . -name "pom.xml" | head -1  # Spring Boot
        \\find . -name "composer.json" | head -1  # Laravel
        \\```
        \\
        \\## Extract Schema
        \\Spring Boot: `grep -rn "@Entity\|@Table" src/main/java -l`
        \\Laravel: `ls database/migrations/`
        \\
        \\## Extract API Routes
        \\Spring Boot: `grep -rn "@GetMapping\|@PostMapping" src/main/java -A2`
        \\Laravel: `php artisan route:list --json`
        \\
        \\## Output: analysis.json
        \\Run `zmodu analyze --source java|php --input ./legacy/ --output analysis.json`
        \\to produce structured project image for Phase 2 scaffold.
        \\
    , gen_opts);

    // zmodu-translate
    const stn = try allocator.print("{s}/zmodu-translate/SKILL.md", .{skills_dir});
    defer allocator.free(stn);
    try safeWrite(io, allocator, stn,
        \\---
        \\name: zmodu-translate
        \\description: Translate Java/PHP code to zmodu Zig. Use when converting services, controllers, or domain logic.
        \\---
        \\
        \\# Translate Legacy Code
        \\
        \\## Phase 3 of Migration Harness
        \\
        \\## Type Mapping
        \\| Java/PHP | Zig |
        \\|-----------|-----|
        \\| String | `[]const u8` |
        \\| int/Integer/long | `i64` |
        \\| double/Double | `f64` |
        \\| boolean | `bool` |
        \\| Optional\<T\> | `?T` |
        \\| List\<T\> | `[]T` |
        \\| CompletableFuture\<T\> | `EventBus` publish/subscribe |
        \\
        \\## Confidence Tags
        \\- `[AUTO]` Simple CRUD, no review needed
        \\- `[REVIEW]` Business rules preserved, needs human confirmation
        \\- `[MANUAL]` Complex logic, rewrite with SagaOrchestrator
        \\
        \\## Pattern: @Transactional → repo.transact()
        \\```zig
        \\try repo.transact(R, struct {{
        \\    fn doTx(tx: *data.orm.Tx(data.SqlxBackend)) !R {{
        \\        // transactional logic here
        \\    }}
        \\}}.doTx);
        \\```
        \\
        \\## Exception → Error Union
        \\`throw BusinessException("msg")` → `return error.BusinessError`
        \\`@Autowired` fields → explicit `init()` wiring
        \\`@Value` config → `ExternalizedConfig` or env vars
        \\
    , gen_opts);

    // zmodu-harness
    const sha = try allocator.print("{s}/zmodu-harness/SKILL.md", .{skills_dir});
    defer allocator.free(sha);
    try safeWrite(io, allocator, sha,
        \\---
        \\name: zmodu-harness
        \\description: Run migration verification — diff test old vs new, verify schema, benchmark. Use when validating zmodu migration.
        \\---
        \\
        \\# Migration Verification Harness
        \\
        \\## Phase 4 of Migration Harness
        \\
        \\## Diff Proxy Architecture
        \\```
        \\Client → Reverse Proxy → Old Backend (:8080)
        \\                   └→ New Backend (:8081) [mirror]
        \\                        │
        \\                   Diff Comparator → Pass/Fail Report
        \\```
        \\
        \\## Quick Start
        \\```bash
        \\zig build test
        \\zmodu doctor
        \\zmodu harden
        \\zmodu verify
        \\```
        \\`zmodu verify` checks the current project. Compare old and new HTTP backends with your own diff proxy if you still run both during a cutover.
        \\
        \\## Verification Steps
        \\1. Start both backends
        \\2. Dump + diff schemas (`mysqldump --no-data`)
        \\3. Replay production requests, compare responses
        \\4. Normalize: timestamps, float precision, field order
        \\5. Benchmark: `wrk -t4 -c100 -d30s` both endpoints
        \\6. Canary: 1%%→5%%→10%%→25%%→50%%→100%% cutover
        \\
        \\## Abort Criteria
        \\- Schema diff shows missing NOT NULL
        \\- Payment endpoint returns different amounts
        \\- Auth accepts invalid tokens
        \\- Memory leak (RSS grows unbounded)
        \\
    , gen_opts);

    // zmodu-plugin
    const spl = try allocator.print("{s}/zmodu-plugin/SKILL.md", .{skills_dir});
    defer allocator.free(spl);
    try safeWrite(io, allocator, spl,
        \\---
        \\name: zmodu-plugin
        \\description: Generate stub plugins for missing Zig dependencies. Creates compilable placeholder modules with error.NotImplemented markers.
        \\---
        \\
        \\# Plugin Stub System
        \\
        \\## Principle
        \\When migrating, dependencies without Zig equivalent get a stub.
        \\Stub compiles, returns error.NotImplemented. AI fills later.
        \\
        \\## Stub Convention
        \\```zig
        \\// src/plugins/<name>/stub.zig
        \\// Priority: P0|P1|P2 (P0=core, P1=important, P2=nice)
        \\// Status: STUB
        \\pub const Plugin = struct {{
        \\    pub fn method(...) !ReturnType {{
        \\        _ = ...;
        \\        return error.NotImplemented;
        \\    }}
        \\}};
        \\```
        \\
        \\## Priority
        \\P0 (blocks business): 支付, 短信, 推送, 认证
        \\P1 (blocks features): 文件存储, 搜索, 报表
        \\P2 (nice to have): 日志聚合, 配置中心
        \\
        \\## Commands
        \\```bash
        \\zmodu plugin list                    # list stubs by priority
        \\zmodu plugin stub --name x --methods a,b --priority P0
        \\zmodu plugin done --name x          # mark implemented
        \\```
        \\
    , gen_opts);

    // 14. Generate .opencode/ — OpenCode AI compatibility
    const opencode_dir = try allocator.print("{s}/.opencode", .{out_dir});
    defer allocator.free(opencode_dir);
    try ensureDirGen(io, opencode_dir, gen_opts);

    const opencode_readme = try allocator.print(
        \\# OpenCode AI Support
        \\
        \\This project uses the agent skills format (agentskills.io spec).
        \\Skills are written once to .agents/skills/ (single canonical directory; no .claude or .cursor mirror).
        \\Prompts live in .claude/prompts/. Follow AGENTS.md when a skill disagrees.
        \\
        \\To use with OpenCode, configure your OpenCode workspace to read from:
        \\  skills: .agents/skills/
        \\  prompts: .claude/prompts/
        \\
    , .{});
    defer allocator.free(opencode_readme);
    const opencode_rm_path = try allocator.print("{s}/README.md", .{opencode_dir});
    defer allocator.free(opencode_rm_path);
    try safeWrite(io, allocator, opencode_rm_path, opencode_readme, gen_opts);
}

// ==== §8  Add: append new modules to an existing project ====

fn cmdAdd(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    var sql_path: ?[]const u8 = null;
    var force: bool = false;
    var dry_run: bool = false;
    var json_style: JsonStyle = .snake;
    var tenant_column: []const u8 = "tenant_id";
    var with_auth: bool = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--sql")) {
            if (i + 1 >= args.len or (args[i + 1].len > 0 and args[i + 1][0] == '-')) {
                if (!builtin.is_test) {
                    std.log.err("Missing value after --sql. Usage: zmodu add --sql <file> [--tenant-column <col>]", .{});
                }
                return error.CliUsage;
            }
            sql_path = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--force")) {
            force = true;
        } else if (std.mem.eql(u8, args[i], "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, args[i], "--with-auth")) {
            with_auth = true;
        } else if (std.mem.eql(u8, args[i], "--tenant-column")) {
            if (i + 1 >= args.len) {
                std.log.err("Missing value after --tenant-column. Usage: zmodu add --sql <file> [--tenant-column <col>]", .{});
                return error.CliUsage;
            }
            const val = args[i + 1];
            if (!isSafeTenantColumnIdent(val)) {
                std.log.err("--tenant-column must be a SQL identifier, got '{s}'", .{val});
                return error.CliUsage;
            }
            tenant_column = val;
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--json-style")) {
            if (i + 1 >= args.len or (args[i + 1].len > 0 and args[i + 1][0] == '-')) {
                std.log.err("Missing value after --json-style. Usage: zmodu add --sql <file> [--json-style snake|camel]", .{});
                return error.CliUsage;
            }
            const val = args[i + 1];
            if (std.mem.eql(u8, val, "camel")) {
                json_style = .camel;
            } else if (std.mem.eql(u8, val, "snake")) {
                json_style = .snake;
            } else {
                std.log.err("Unknown --json-style '{s}'. Use snake or camel.", .{val});
                return error.CliUsage;
            }
            i += 1;
        } else {
            std.log.err("Unknown option: {s}. Usage: zmodu add --sql <file> [--tenant-column <col>] [--json-style snake|camel] [--force] [--dry-run]", .{args[i]});
            return error.CliUsage;
        }
    }
    if (sql_path == null) {
        std.log.err("zmodu add requires --sql <file>", .{});
        return error.CliUsage;
    }
    // `add` also writes project-relative paths, so the project root is the cwd.
    var manifest = incremental.loadManifest(allocator, io, ".");
    defer incremental.freeManifest(allocator, &manifest);
    var written = WrittenFiles{};
    defer written.deinit(allocator);
    var enable_events = false;
    if (std.Io.Dir.cwd().readFileAlloc(io, "src/main.zig", allocator, std.Io.Limit.limited(10 * 1024 * 1024))) |main_src| {
        defer allocator.free(main_src);
        if (!with_auth) with_auth = std.mem.indexOf(u8, main_src, "jwtAuthFromCatalogWithPermissions") != null;
        enable_events = std.mem.indexOf(u8, main_src, "withEvents(") != null;
    } else |err| {
        std.log.debug("add: could not read src/main.zig for auth/events detection: {s}", .{@errorName(err)});
    }
    const gen_opts: GenOptions = .{ .dry_run = dry_run, .force = force, .json_style = json_style, .tenant_column = tenant_column, .with_auth = with_auth, .enable_events = enable_events, .manifest_root = ".", .manifest_files = &manifest, .written = &written };

    // 1. Read and parse SQL
    const sql_content = std.Io.Dir.cwd().readFileAlloc(io, sql_path.?, allocator, std.Io.Limit.limited(100 * 1024 * 1024)) catch |err| {
        std.log.err("Cannot read SQL file '{s}': {s}", .{ sql_path.?, @errorName(err) });
        return err;
    };
    defer allocator.free(sql_content);

    const sql_for_parse = stripUtf8BomAndTrimSql(sql_content);
    if (sql_for_parse.len == 0) {
        std.log.err("--sql '{s}' is empty (no CREATE TABLE found) — nothing to add.", .{sql_path.?});
        return error.CliUsage;
    }

    var tables = parseSqlSchema(allocator, sql_for_parse) catch |err| {
        std.log.err("Failed to parse SQL: {s}", .{@errorName(err)});
        return err;
    };
    defer freeTableDefs(allocator, tables);
    tables = try dropSystemScaffoldTables(allocator, tables);
    requireSinglePrimaryKey(tables) catch |err| {
        std.log.err("generated CRUD needs exactly one primary key column per table", .{});
        return err;
    };
    requireIntegerTenantColumn(tables, tenant_column) catch |err| {
        std.log.err("generated tenant CRUD needs an integer tenant column", .{});
        return err;
    };
    requireConfiguredTenantColumn(tables, tenant_column) catch |err| {
        if (!builtin.is_test) {
            std.log.err("table uses a different tenant column than --tenant-column; pass the matching --tenant-column", .{});
        }
        return err;
    };
    if (tables.len == 0) {
        std.log.err("No usable table found in '{s}' (no CREATE TABLE with columns) — nothing to add.", .{sql_path.?});
        return error.CliUsage;
    }
    std.log.info("Adding {d} table(s) from {s}", .{ tables.len, sql_path.? });

    // 2. Group tables into modules + detect subsystems
    var module_map = try groupTablesByModule(allocator, tables);
    defer freeModuleMap(allocator, &module_map);
    var subsystem_map = try detectSubsystems(allocator, &module_map);
    if (subsystem_map) |*sm| freeSubsystemMap(allocator, sm);

    // Collect module names
    var module_names = std.ArrayList([]const u8).empty;
    defer module_names.deinit(allocator);
    {
        var iter = module_map.iterator();
        while (iter.next()) |entry| try module_names.append(allocator, entry.key_ptr.*);
        std.mem.sort([]const u8, module_names.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
    }

    // 3. Generate module files under src/modules/
    const modules_dir = "src/modules";
    const scaffold_prefix_len = commonTablePrefix(tables);
    for (module_names.items) |mod_name| {
        const tables_for_mod = module_map.get(mod_name).?;
        try writeModuleFiles(io, allocator, modules_dir, mod_name, tables_for_mod.items, gen_opts, scaffold_prefix_len);

        std.log.info("Added module '{s}' at src/modules/{s}/", .{ mod_name, mod_name });
    }

    // 4. Wire into main.zig
    if (!dry_run) {
        try wireModulesIntoMainZig(io, allocator, module_names.items, &written);
        try appendAddedModulesToTestsZig(io, allocator, module_names.items, &module_map, commonTablePrefix(tables), &written);
        saveGeneratedHashes(io, allocator, ".", &manifest, &written) catch |err| {
            std.log.warn("Could not save generated hashes: {}", .{err});
        };
    }

    std.log.info("add complete: {d} table(s) → {d} module(s)", .{ tables.len, module_names.items.len });
}

/// Append module imports + wiring to an existing main.zig using anchor comments.
///
/// The wiring has to land in the real `src/main.zig` (that is the file the
/// project builds), so this edit cannot go through `safeWrite`'s "our file or
/// `<path>.gen.new`" fork. `written` is what keeps it accounted for instead:
/// the path is registered after the write, and `saveGeneratedHashes` re-reads
/// the file from disk, so the manifest records the *post-wiring* hash. Without
/// that, the next `scaffold` would see a file the manifest cannot vouch for and
/// park its copy at `src/main.zig.gen.new`.
fn wireModulesIntoMainZig(io: std.Io, allocator: std.mem.Allocator, new_modules: []const []const u8, written: ?*WrittenFiles) !void {
    const main_path = "src/main.zig";
    const main_content = std.Io.Dir.cwd().readFileAlloc(io, main_path, allocator, std.Io.Limit.limited(10 * 1024 * 1024)) catch {
        std.log.err("Cannot read {s} — wiring skipped. Update manually.", .{main_path});
        return;
    };
    defer allocator.free(main_content);

    // Filter: only wire modules that don't already exist in main.zig
    var to_wire = std.ArrayList([]const u8).empty;
    defer to_wire.deinit(allocator);
    for (new_modules) |mod_name| {
        const var_name = try replaceChar(allocator, mod_name, '/', '_');
        defer allocator.free(var_name);
        // Check if already wired
        const import_line = try allocator.print("modules/{s}/module.zig", .{mod_name});
        defer allocator.free(import_line);
        if (std.mem.indexOf(u8, main_content, import_line) == null) {
            try to_wire.append(allocator, mod_name);
        } else {
            std.log.info("  Module '{s}' already wired — skipping.", .{mod_name});
        }
    }
    if (to_wire.items.len == 0) {
        std.log.info("All modules already wired. Nothing to do.", .{});
        return;
    }

    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    var lines = std.mem.splitScalar(u8, main_content, '\n');

    var inserted_import = false;
    var inserted_persistence = false;
    var inserted_service = false;
    var inserted_api = false;
    var inserted_routes = false;
    var inserted_lifecycle = false;

    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");

        // Insert imports before pub fn main
        if (!inserted_import and std.mem.startsWith(u8, trimmed, "pub fn main")) {
            inserted_import = true;
            for (to_wire.items) |mod_name| {
                const bind = try moduleBindName(allocator, mod_name);
                defer allocator.free(bind);
                try out.print(allocator, "const {s} = @import(\"modules/{s}/module.zig\");\n", .{ bind, mod_name });
            }
            try out.append(allocator, '\n');
        }

        // Insert persistence after anchor
        if (!inserted_persistence and std.mem.eql(u8, trimmed, "// -- Persistence --")) {
            try out.appendSlice(allocator, line);
            try out.append(allocator, '\n');
            inserted_persistence = true;
            for (to_wire.items) |mod_name| {
                const var_name = try replaceChar(allocator, mod_name, '/', '_');
                defer allocator.free(var_name);
                const bind = try moduleBindName(allocator, mod_name);
                defer allocator.free(bind);
                const pascal = try toPascalCase(allocator, var_name);
                defer allocator.free(pascal);
                try out.print(allocator, "    var {s}_p = {s}.persistence.{s}Persistence.init(backend);\n", .{ var_name, bind, pascal });
            }
            continue;
        }

        // Insert service after anchor
        if (!inserted_service and std.mem.eql(u8, trimmed, "// -- Service --")) {
            try out.appendSlice(allocator, line);
            try out.append(allocator, '\n');
            inserted_service = true;
            const inherit_events = std.mem.indexOf(u8, main_content, "withEvents(") != null;
            for (to_wire.items) |mod_name| {
                const var_name = try replaceChar(allocator, mod_name, '/', '_');
                defer allocator.free(var_name);
                const bind = try moduleBindName(allocator, mod_name);
                defer allocator.free(bind);
                const pascal = try toPascalCase(allocator, var_name);
                defer allocator.free(pascal);
                try out.print(allocator, "    var {s}_svc = {s}.service.{s}Service.init(&{s}_p);\n", .{ var_name, bind, pascal, var_name });
                if (inherit_events) {
                    try out.print(allocator, "    var {s}_events = zmodu.ThreadSafeEventBus({s}.service.{s}Event).init(allocator, init.io);\n", .{ var_name, bind, pascal });
                    try out.print(allocator, "    defer {s}_events.deinit();\n", .{var_name});
                    try out.print(allocator, "    {s}_svc.withEvents(&{s}_events);\n", .{ var_name, var_name });
                }
            }
            continue;
        }

        // Insert API after anchor
        if (!inserted_api and std.mem.eql(u8, trimmed, "// -- API --")) {
            try out.appendSlice(allocator, line);
            try out.append(allocator, '\n');
            inserted_api = true;
            for (to_wire.items) |mod_name| {
                const var_name = try replaceChar(allocator, mod_name, '/', '_');
                defer allocator.free(var_name);
                const bind = try moduleBindName(allocator, mod_name);
                defer allocator.free(bind);
                const pascal = try toPascalCase(allocator, var_name);
                defer allocator.free(pascal);
                try out.print(allocator, "    var {s}_api = {s}.api.{s}Api.init(&{s}_svc);\n", .{ var_name, bind, pascal, var_name });
            }
            continue;
        }

        // Insert ComptimeRouter mounts before finish() so the catalog and
        // permissionGate see the new module. Inserting at Lifecycle used to
        // land after `catalog_slot.set(try router.finish())`.
        const use_mount = std.mem.indexOf(u8, main_content, "mountAll") != null or
            std.mem.indexOf(u8, main_content, "// -- Routes (ComptimeRouter) --") != null;
        if (!inserted_routes and use_mount and std.mem.indexOf(u8, trimmed, "catalog_slot.set(try router.finish())") != null) {
            inserted_routes = true;
            for (to_wire.items) |mod_name| {
                const var_name = try replaceChar(allocator, mod_name, '/', '_');
                defer allocator.free(var_name);
                const pascal = try toPascalCase(allocator, var_name);
                defer allocator.free(pascal);
                const bind = try moduleBindName(allocator, mod_name);
                defer allocator.free(bind);
                try out.print(allocator, "    try admin.mount({s}.api.{s}Api, &{s}_api);\n", .{ bind, pascal, var_name });
            }
        }
        if (!inserted_routes and !use_mount and std.mem.eql(u8, trimmed, "// -- Lifecycle --")) {
            inserted_routes = true;
            for (to_wire.items) |mod_name| {
                const var_name = try replaceChar(allocator, mod_name, '/', '_');
                defer allocator.free(var_name);
                try out.print(allocator, "    try {s}_api.registerRoutes(&root);\n", .{var_name});
            }
            try out.append(allocator, '\n');
        }

        // Insert lifecycle module names into Application.init tuple.
        // Two shapes exist: the one-line tuple older scaffolds emitted
        // (`..., .{ order, }, .{});`) and the multi-line tuple current ones use
        // (`var app = ...init(..., .{\n order,\n}, .{});`).
        if (!inserted_lifecycle and std.mem.indexOf(u8, main_content, "Application.init") != null) {
            if (std.mem.indexOf(u8, line, "}, .{});")) |idx| {
                inserted_lifecycle = true;
                if (std.mem.indexOf(u8, line, ".{ ") != null) {
                    try out.appendSlice(allocator, line[0..idx]);
                    for (to_wire.items) |mod_name| {
                        const bind = try moduleBindName(allocator, mod_name);
                        defer allocator.free(bind);
                        try out.print(allocator, " {s},", .{bind});
                    }
                    try out.appendSlice(allocator, line[idx..]);
                } else {
                    // Multi-line tuple: each module is its own line before the
                    // closing `}, .{});`.
                    for (to_wire.items) |mod_name| {
                        const bind = try moduleBindName(allocator, mod_name);
                        defer allocator.free(bind);
                        try out.print(allocator, "        {s},\n", .{bind});
                    }
                    try out.appendSlice(allocator, line);
                }
                try out.append(allocator, '\n');
                continue;
            }
        }

        try out.appendSlice(allocator, line);
        try out.append(allocator, '\n');
    }

    // Write back
    const file = try std.Io.Dir.cwd().createFile(io, main_path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, out.items);

    // Registered only now, on purpose: the manifest re-reads the file, so the
    // hash it stores has to be the one this write just produced.
    if (written) |w| try w.record(allocator, main_path);

    std.log.info("Wired {d} module(s) into {s}", .{ to_wire.items.len, main_path });
}

fn appendAddedModulesToTestsZig(
    io: std.Io,
    allocator: std.mem.Allocator,
    new_modules: []const []const u8,
    module_map: *std.StringHashMap(std.ArrayList(TableDef)),
    strip_prefix_len: usize,
    written: ?*WrittenFiles,
) !void {
    const tests_path = "src/tests.zig";
    const existing = std.Io.Dir.cwd().readFileAlloc(io, tests_path, allocator, std.Io.Limit.limited(10 * 1024 * 1024)) catch return;
    defer allocator.free(existing);

    var extra = std.ArrayList(u8).empty;
    defer extra.deinit(allocator);
    var added: usize = 0;
    for (new_modules) |mod_name| {
        const import_line = try allocator.print("modules/{s}/module.zig", .{mod_name});
        defer allocator.free(import_line);
        if (std.mem.indexOf(u8, existing, import_line) != null) continue;
        const var_name = try replaceChar(allocator, mod_name, '/', '_');
        defer allocator.free(var_name);
        const bind = try testVarName(allocator, var_name);
        defer allocator.free(bind);
        const tables = module_map.get(mod_name) orelse continue;
        if (tables.items.len == 0) continue;
        const pascal = try toPascalCase(allocator, var_name);
        defer allocator.free(pascal);
        try extra.print(allocator, "const {s} = @import(\"modules/{s}/module.zig\");\n", .{ bind, mod_name });
        try extra.print(allocator, "test \"{s}: module contract\" {{\n", .{mod_name});
        try extra.print(allocator, "    try testing.expectEqualStrings(\"{s}\", {s}.info.name);\n", .{ mod_name, bind });
        try extra.print(allocator, "    try {s}.init();\n    {s}.deinit();\n}}\n\n", .{ bind, bind });
        if (tables.items.len == 1) {
            try extra.print(allocator, "test {{ _ = @import(\"modules/{s}/test.zig\"); }}\n\n", .{mod_name});
        }
        try extra.print(allocator, "test \"{s}: route table\" {{\n", .{mod_name});
        try extra.print(allocator, "    try testing.expect({s}.api.{s}Api.routes.len == {d});\n}}\n\n", .{ bind, pascal, tables.items.len * 5 });
        added += 1;
        _ = strip_prefix_len;
    }
    if (added == 0) return;

    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, existing);
    if (existing.len == 0 or existing[existing.len - 1] != '\n') try out.append(allocator, '\n');
    try out.appendSlice(allocator, extra.items);
    const file = try std.Io.Dir.cwd().createFile(io, tests_path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, out.items);
    if (written) |w| try w.record(allocator, tests_path);
}

fn zigFieldName(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    if (isZigReserved(name)) return allocator.print("@\"{s}\"", .{name});
    return allocator.dupe(u8, name);
}

fn isScaffoldTimestampColumn(name: []const u8) bool {
    return std.mem.eql(u8, name, "created_at") or std.mem.eql(u8, name, "updated_at") or
        std.mem.eql(u8, name, "create_time") or std.mem.eql(u8, name, "update_time");
}

fn isStampableColumn(col: ColumnDef) bool {
    return isScaffoldTimestampColumn(col.name) and col.col_type == .int and
        !col.nullable and !col.has_default and !col.is_primary_key;
}

fn isCreatedStampColumn(name: []const u8) bool {
    return std.mem.eql(u8, name, "created_at") or std.mem.eql(u8, name, "create_time");
}

fn tableHasStampableTimestamp(table: TableDef) bool {
    for (table.columns) |col| {
        if (isStampableColumn(col)) return true;
    }
    return false;
}

fn tableHasUpdatedStamp(table: TableDef) bool {
    for (table.columns) |col| {
        if (isStampableColumn(col) and !isCreatedStampColumn(col.name)) return true;
    }
    return false;
}

fn emitCreateTimestampStamp(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, table: TableDef, src: []const u8) !void {
    if (!tableHasStampableTimestamp(table)) return;
    try buf.print(allocator, "        var stamped = {s};\n", .{src});
    try buf.appendSlice(allocator, "        const now = zmodu.Time.wallClockSeconds(self.persistence.backend.client.io);\n");
    for (table.columns) |col| {
        if (!(isScaffoldTimestampColumn(col.name) and col.col_type == .int and !col.nullable and !col.has_default and !col.is_primary_key)) continue;
        const field = try zigFieldName(allocator, col.name);
        defer allocator.free(field);
        try buf.print(allocator, "        if (stamped.{s} == 0) stamped.{s} = now;\n", .{ field, field });
    }
}

fn emitUpdateTimestampStamp(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, table: TableDef, src: []const u8, tenant_column: []const u8, pk_field: []const u8, unscoped: []const u8) !void {
    if (!tableHasStampableTimestamp(table)) return;
    try buf.print(allocator, "        var stamped = {s};\n", .{src});
    // `now` is only consumed when an updated_at/update_time column exists; a
    // created_at-only table would otherwise emit an unused local constant.
    if (tableHasUpdatedStamp(table)) {
        try buf.appendSlice(allocator, "        const now = zmodu.Time.wallClockSeconds(self.persistence.backend.client.io);\n");
    }
    var has_created = false;
    var created_field_owned: ?[]u8 = null;
    defer if (created_field_owned) |f| allocator.free(f);
    for (table.columns) |col| {
        if (!isStampableColumn(col) or !isCreatedStampColumn(col.name)) continue;
        has_created = true;
        created_field_owned = try zigFieldName(allocator, col.name);
    }
    if (has_created) {
        const created_field = created_field_owned.?;
        try buf.print(allocator, "        if (stamped.{s} == 0) {{\n", .{created_field});
        try buf.print(allocator, "            if (stamped.{s}) |pk| {{\n", .{pk_field});
        if (tenant_column.len > 0 and tableHasColumn(table, tenant_column)) {
            try buf.print(allocator, "                if (try repo.findByIdForTenant(\"{s}\", stamped.{s}, pk)) |row| {{\n", .{ tenant_column, tenant_column });
        } else {
            try buf.print(allocator, "                if (try repo.findById{s}(pk)) |row| {{\n", .{unscoped});
        }
        try buf.appendSlice(allocator, "                    defer data.sqlx.freeScanned(self.persistence.backend.allocator, @TypeOf(row), row);\n");
        try buf.print(allocator, "                    stamped.{s} = row.{s};\n", .{ created_field, created_field });
        try buf.appendSlice(allocator, "                }\n");
        try buf.appendSlice(allocator, "            }\n");
        try buf.appendSlice(allocator, "        }\n");
    }
    for (table.columns) |col| {
        if (!isStampableColumn(col) or isCreatedStampColumn(col.name)) continue;
        const field = try zigFieldName(allocator, col.name);
        defer allocator.free(field);
        try buf.print(allocator, "        if (stamped.{s} == 0) stamped.{s} = now;\n", .{ field, field });
    }
}

fn isZigReserved(name: []const u8) bool {
    const keywords = [_][]const u8{ "app", "system", "error", "return", "try", "test", "async", "await", "const", "var", "enum", "union", "struct", "catch", "orelse", "inline", "extern", "export", "fn", "if", "else", "for", "while", "switch", "defer", "break", "continue", "and", "or", "pub", "suspend", "resume", "threadlocal", "volatile", "packed", "unreachable", "linksection", "callconv", "anytype", "anyframe", "comptime", "errdefer", "noalias", "nosuspend", "asm", "addrspace", "usingnamespace", "opaque", "align", "allowzero" };
    for (keywords) |kw| {
        if (std.mem.eql(u8, name, kw)) return true;
    }
    return false;
}

fn generateScaffoldMainZig(allocator: std.mem.Allocator, project_name: []const u8, module_names: []const []const u8, sopts: ScaffoldOpts) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    try buf.appendSlice(allocator,
        \\//! @initialized by zmodu — AI may modify
        \\//! ✅ Add business logic in service.zig
        \\//! ✅ Add custom routes in api.zig `pub const routes`
        \\//! Config keys: docs/guide/APP_CONFIG.md (DB / zent pool / cluster / JWT)
        \\
        \\const std = @import("std");
        \\const zmodu = @import("zmodu");
        \\// Print the current request METHOD/path on panic instead of a bare trace.
        \\pub const panic = zmodu.panicHook;
        \\// Optional app-local surface: `@import("env_settings")` re-exports zmodu.AppSettings
        \\// and is the place to nest private keys (see docs/guide/APP_CONFIG.md).
        \\
        \\
    );

    // Module imports (with collision detection for reserved names)
    // Subsystem names like "shop/order" → var name "shop_order", path "modules/shop/order/module.zig"
    for (module_names) |name| {
        const var_name = try replaceChar(allocator, name, '/', '_');
        defer allocator.free(var_name);
        if (isZigReserved(var_name)) {
            try buf.print(allocator, "const {s}_mod = @import(\"modules/{s}/module.zig\");\n", .{ var_name, name });
        } else {
            try buf.print(allocator, "const {s} = @import(\"modules/{s}/module.zig\");\n", .{ var_name, name });
        }
    }

    if (sopts.with_websocket) try buf.appendSlice(allocator, "const im = @import(\"modules/im/module.zig\");\n");
    if (sopts.with_aichat) try buf.appendSlice(allocator, "const ai_chat = @import(\"modules/ai/chat/module.zig\");\n");
    if (sopts.with_agent) try buf.appendSlice(allocator, "const ai_agent = @import(\"modules/ai/agent/module.zig\");\n");
    if (sopts.with_web4) try buf.appendSlice(allocator, "const web4 = @import(\"modules/web4/module.zig\");\n");

    try buf.appendSlice(allocator, "\n");

    if (sopts.with_auth and sopts.with_websocket) {
        // The gateway's verifier is a bare fn pointer (no closures in Zig), so
        // the AppSecurity pointer travels as the ctx argument.
        try buf.appendSlice(allocator,
            \\/// WS bearer verifier: the same AppSecurity the HTTP JWT middleware
            \\/// uses, so a token that opens an API route also opens a socket.
            \\fn wsBearerVerify(sec_ptr: *anyopaque, token: []const u8) ?im.gateway.Identity {
            \\    const sec: *zmodu.security.AppSecurity = @ptrCast(@alignCast(sec_ptr));
            \\    const claims = sec.module.verifyToken(token) catch return null;
            \\    defer sec.module.freePayload(claims);
            \\    const user_id = std.fmt.parseInt(u64, claims.sub, 10) catch return null;
            \\    const tenant_id = std.fmt.parseInt(i64, claims.aud, 10) catch return null;
            \\    if (user_id == 0) return null;
            \\    if (tenant_id <= 0) return null;
            \\    return .{ .user_id = user_id, .tenant_id = tenant_id };
            \\}
            \\
            \\
        );
    }

    if (!sopts.with_auth) {
        try buf.appendSlice(allocator,
            \\fn localDay1Tenant(ctx: *zmodu.http.Context, next: zmodu.http.HandlerFn, _: ?*anyopaque) !void {
            \\    if (ctx.getAttr("tenant_id") == null) try ctx.setAttr("tenant_id", "1");
            \\    try next(ctx);
            \\}
            \\
            \\
        );
    }

    try buf.appendSlice(allocator,
        \\pub fn main(init: std.process.Init) !void {
        \\    // Concurrent connection fibers: prefer smp_allocator over GPA (lock convoy under wrk).
        \\    const allocator = std.heap.smp_allocator;
        \\    const env = init.environ_map;
        \\
        \\    // -- Config (docs/guide/APP_CONFIG.md): zmodu.AppSettings bind-to-struct --
        \\    const settings = zmodu.AppSettings.load(env, .{});
        \\    const sqlx_f = settings.toSqlx();
        \\    // settings.zent_pool / .cluster / .redis / .replica_dsn when wiring those stacks
        \\    const db_driver: zmodu.data.sqlx.Driver = switch (sqlx_f.kind) {
        \\        .sqlite => .sqlite,
        \\        .mysql => .mysql,
        \\        .postgres => .postgres,
        \\    };
        \\    const db_cfg = zmodu.data.sqlx.Config{
        \\        .driver = db_driver,
        \\        .host = sqlx_f.host,
        \\        .port = sqlx_f.port,
        \\        .database = sqlx_f.database,
        \\        .username = sqlx_f.username,
        \\        .password = sqlx_f.password,
        \\        .max_open_conns = sqlx_f.max_open_conns,
        \\        .max_idle_conns = sqlx_f.max_idle_conns,
        \\        .max_wait_ms = sqlx_f.max_wait_ms,
        \\        .max_lifetime_secs = sqlx_f.max_lifetime_secs,
        \\        .max_idle_time_secs = sqlx_f.max_idle_time_secs,
        \\        .query_timeout_ms = sqlx_f.query_timeout_ms,
        \\        .sqlite_path = sqlx_f.sqlite_path,
        \\    };
        \\    var db_client = try zmodu.data.sqlx.Client.open(allocator, init.io, db_cfg);
        \\    defer db_client.deinit();
        \\    switch (db_driver) {
        \\        .sqlite => std.log.info("DB connected: sqlite {s}", .{db_cfg.sqlite_path}),
        \\        else => std.log.info("DB connected: {s}@{s}:{d}/{s}", .{ db_cfg.username, db_cfg.host, db_cfg.port, db_cfg.database }),
        \\    }
        \\
    );
    try buf.print(allocator, "    zmodu.setTenantColumn(\"{s}\");\n", .{sopts.tenant_column});
    try buf.appendSlice(allocator,
        \\
        \\    const backend = zmodu.data.SqlxBackend{ .allocator = allocator, .client = &db_client };
        \\
        \\
    );

    // Persistence/Service/API init
    try buf.appendSlice(allocator, "    // -- Persistence --\n");
    for (module_names) |name| {
        const var_name = try replaceChar(allocator, name, '/', '_');
        defer allocator.free(var_name);
        const pascal = try toPascalCase(allocator, var_name);
        defer allocator.free(pascal);
        if (isZigReserved(var_name)) {
            try buf.print(allocator, "    var {s}_p = {s}_mod.persistence.{s}Persistence.init(backend);\n", .{ var_name, var_name, pascal });
        } else {
            try buf.print(allocator, "    var {s}_p = {s}.persistence.{s}Persistence.init(backend);\n", .{ var_name, var_name, pascal });
        }
    }
    try buf.appendSlice(allocator, "\n    // -- Service --\n");
    for (module_names) |name| {
        const var_name = try replaceChar(allocator, name, '/', '_');
        defer allocator.free(var_name);
        const pascal = try toPascalCase(allocator, var_name);
        defer allocator.free(pascal);
        if (isZigReserved(var_name)) {
            try buf.print(allocator, "    var {s}_svc = {s}_mod.service.{s}Service.init(&{s}_p);\n", .{ var_name, var_name, pascal, var_name });
        } else {
            try buf.print(allocator, "    var {s}_svc = {s}.service.{s}Service.init(&{s}_p);\n", .{ var_name, var_name, pascal, var_name });
        }
        if (sopts.with_events) {
            // Each module publishes its own union type, so each gets its own
            // bus; without this wiring `service.publish(...)` drops events on
            // the floor (the bus pointer stays null).
            if (isZigReserved(var_name)) {
                try buf.print(allocator, "    var {s}_events = zmodu.ThreadSafeEventBus({s}_mod.service.{s}Event).init(allocator, init.io);\n", .{ var_name, var_name, pascal });
            } else {
                try buf.print(allocator, "    var {s}_events = zmodu.ThreadSafeEventBus({s}.service.{s}Event).init(allocator, init.io);\n", .{ var_name, var_name, pascal });
            }
            try buf.print(allocator, "    defer {s}_events.deinit();\n", .{var_name});
            try buf.print(allocator, "    {s}_svc.withEvents(&{s}_events);\n", .{ var_name, var_name });
        }
    }
    try buf.appendSlice(allocator, "\n    // -- API --\n");
    for (module_names) |name| {
        const var_name = try replaceChar(allocator, name, '/', '_');
        defer allocator.free(var_name);
        const pascal = try toPascalCase(allocator, var_name);
        defer allocator.free(pascal);
        if (isZigReserved(var_name)) {
            try buf.print(allocator, "    var {s}_api = {s}_mod.api.{s}Api.init(&{s}_svc);\n", .{ var_name, var_name, pascal, var_name });
        } else {
            try buf.print(allocator, "    var {s}_api = {s}.api.{s}Api.init(&{s}_svc);\n", .{ var_name, var_name, pascal, var_name });
        }
    }

    // Plugin modules (ComptimeRouter) — init before mountAll/finish
    if (sopts.with_websocket) {
        try buf.appendSlice(allocator,
            \\
            \\    // ── IM (HTTP + WS via ComptimeRouter ws_routes) ──
            \\    var im_p = im.persistence.ImPersistence.init(backend);
            \\    var im_svc = im.service.ImService.init(&im_p);
            \\    var im_gw = im.gateway.ImGateway.init(allocator, init.io);
            \\    defer im_gw.deinit();
            \\    var im_relay = im.relay.ImRelay.init(&im_gw.registry, allocator);
            \\    im_svc.setRelay(@ptrCast(&im_relay), @ptrCast(&im.relay.ImRelay.deliver));
            \\    im_gw.setMsgHandler(&imWsOnMessage, @ptrCast(&im_svc));
            \\    var im_api = im.api.ImApi.init(&im_svc, &im_gw);
            \\
        );
    }
    if (sopts.with_aichat or sopts.with_agent) {
        try buf.appendSlice(allocator,
            \\    // Shared AI token quota (per-tenant skeleton)
            \\    var ai_token_quota = zmodu.ai.TokenQuota.init(allocator, init.io, 1_000_000);
            \\    defer ai_token_quota.deinit();
            \\
        );
    }
    if (sopts.with_aichat) {
        try buf.appendSlice(allocator,
            \\    // ── AI Chat (zmodu.ai.AiProvider + optional SSE) ──
            \\    var ai_chat_http = zmodu.http.HttpClient.init(allocator, init.io, 8, 60_000);
            \\    defer ai_chat_http.deinit();
            \\    const ai_chat_endpoint = env.get("AI_BASE_URL") orelse "https://api.deepseek.com/v1/chat/completions";
            \\    const ai_chat_key = env.get("AI_API_KEY") orelse "";
            \\    const ai_chat_model = env.get("AI_MODEL") orelse "deepseek-v4-flash";
            \\    var ai_chat_provider = zmodu.ai.AiProvider.init(allocator, &ai_chat_http, ai_chat_endpoint, ai_chat_key, ai_chat_model);
            \\    defer ai_chat_provider.deinit();
            \\    var ai_chat_p = ai_chat.persistence.AiChatPersistence.init(backend);
            \\    var ai_chat_svc = ai_chat.service.AiChatService.init(allocator, &ai_chat_p);
            \\    ai_chat_svc.setProvider(&ai_chat_provider);
            \\    ai_chat_svc.setQuota(&ai_token_quota);
            \\    var ai_chat_memory = zmodu.ai.MemoryStore.init(allocator, init.io);
            \\    defer ai_chat_memory.deinit();
            \\    ai_chat_svc.setMemory(&ai_chat_memory);
            \\    var ai_chat_api = ai_chat.api.AiChatApi.init(&ai_chat_svc);
            \\
        );
    }
    if (sopts.with_agent) {
        try buf.appendSlice(allocator,
            \\    // ── AI Agent (zmodu.ai.Agent + SkillRegistry) ──
            \\    var skill_registry = zmodu.ai.SkillRegistry.init(allocator, init.io);
            \\    defer skill_registry.deinit();
            \\    try zmodu.ai.ops.business.registerBusinessSkills(&skill_registry, &ai_agent.entities.specs);
            \\    var agent_http = zmodu.http.HttpClient.init(allocator, init.io, 8, 60_000);
            \\    defer agent_http.deinit();
            \\    const agent_endpoint = env.get("AI_BASE_URL") orelse "https://api.deepseek.com/v1/chat/completions";
            \\    const agent_key = env.get("AI_API_KEY") orelse "";
            \\    const agent_model = env.get("AI_MODEL") orelse "deepseek-v4-flash";
            \\    var agent_provider = zmodu.ai.AiProvider.init(allocator, &agent_http, agent_endpoint, agent_key, agent_model);
            \\    defer agent_provider.deinit();
            \\    var ai_agent_p = ai_agent.persistence.AiAgentPersistence.init(backend);
            \\    var ai_agent_svc = ai_agent.service.AiAgentService.init(&ai_agent_p, &skill_registry);
            \\    ai_agent_svc.setProvider(&agent_provider);
            \\    ai_agent_svc.setQuota(&ai_token_quota);
            \\    // Authority: fail-closed. The empty allow list means this agent may call
            \\    // no tool at all — register the skills you want it to use and name them
            \\    // here (`.allow_execute = true` only for tools that change state).
            \\    // FDEs can start with `.mode = .shadow` during observation. Shadow
            \\    // intercepts mutating `.execute` tools; `.read` and `.propose` still run.
            \\    ai_agent_svc.setGuard(zmodu.ai.Guard.init(.{ .allow = &.{} }));
            \\    var ai_agent_api = ai_agent.api.AiAgentApi.init(&ai_agent_svc);
            \\
        );
    }
    if (sopts.with_web4) {
        try buf.appendSlice(allocator,
            \\    // ── Web4: DID + x402 ──
            \\    var web4_p = web4.persistence.Web4Persistence.init(backend);
            \\    var web4_svc = web4.service.Web4Service.init(&web4_p, allocator, init.io);
            \\    var web4_api = web4.api.Web4Api.init(&web4_svc);
            \\
        );
    }

    // HTTP server + health
    try buf.appendSlice(allocator,
        \\
        \\    // -- HTTP Server --
        \\    var server = zmodu.http.Server.init(init.io, allocator, settings.http.port);
        \\    defer server.deinit();
        \\    settings.applyHttp(&server, .{});
        \\    // Darwin Threaded-Io ceiling (#24): warn when accept budget can hit kern.num_taskthreads.
        \\    var budget_ctx = zmodu.Preflight.ThreadedIoBudgetCheck{ .max_connections = server.max_connections };
        \\    var budget_report = zmodu.Preflight.run(allocator, &.{
        \\        zmodu.Preflight.threadedIoBudgetCheck(&budget_ctx),
        \\    });
        \\    defer budget_report.deinit();
        \\    budget_report.log();
        \\    // Hot-reload HTTP limits (not port/DSN/cluster). See APP_CONFIG.md §4.
        \\    // Sample: cp examples/_shared/config.runtime.example.json ./config.runtime.json
        \\    var ext = zmodu.ExternalizedConfig.init(allocator, init.io);
        \\    defer ext.deinit();
        \\    defer ext.stopWatching();
        \\    const runtime_path = env.get("CONFIG_RUNTIME") orelse "config.runtime.json";
        \\    if (std.Io.Dir.cwd().access(init.io, runtime_path, .{})) |_| {
        \\        try ext.watchFile(runtime_path, zmodu.jsonFlatFileLoader);
        \\        try ext.addListener(&server, zmodu.http.Server.externalizedConfigListener);
        \\        try ext.watch(.{ .interval_ms = 1000 });
        \\    } else |err| switch (err) {
        \\        // Optional file: stay quiet on Day-1, fail loudly on real I/O errors.
        \\        error.FileNotFound => {},
        \\        else => return err,
        \\    }
        \\    server.withGracefulDrain(zmodu.getInFlightCounter());
        \\    // CORS (set CORS_ORIGIN in production; never wildcard '*' with auth)
        \\    const cors_origins = [_][]const u8{env.get("CORS_ORIGIN") orelse "http://localhost:3000"};
        \\    try server.addMiddleware(try zmodu.http.http_middleware.cors(.{ .allow_origins = &cors_origins }));
        \\
        \\    // -- Health Checks --
        \\    var health_endpoint = zmodu.HealthEndpoint.init(allocator);
        \\    defer health_endpoint.deinit();
        \\    try health_endpoint.registerCheck("liveness", "Process liveness", zmodu.HealthEndpoint.alwaysUp);
        \\
    );

    // Auth middleware (after server) — catalog-aware JWT when --with-auth
    try buf.appendSlice(allocator,
        \\    var catalog_slot: zmodu.http.CatalogSlot = .{};
        \\    defer catalog_slot.deinit();
        \\
    );
    if (sopts.with_auth) {
        try buf.appendSlice(allocator,
            \\    // -- Auth (ComptimeRouter catalog + fine-grained RBAC) --
            \\    // Prefer catalog JWT+RBAC; legacy rbacJwtMiddleware also keeps user_data (auth_info only).
            \\    // Replace role_perms with security.CatalogPermDb.loaderFromClient(&db) in production.
            \\    const jwt_secret = settings.jwt.secret;
            \\    if (jwt_secret.len == 0 or std.mem.eql(u8, jwt_secret, "changeme-in-production")) {
            \\        std.log.err("JWT_SECRET must be set to a strong non-placeholder secret", .{});
            \\        return error.MissingJwtSecret;
            \\    }
            \\    var app_sec = zmodu.security.AppSecurity.init(allocator, init.io, .{ .jwt_secret = jwt_secret, .token_expiry_seconds = 3600 });
            \\    defer app_sec.module.deinit();
            \\    const role_perms = zmodu.security.Rbac.RolePermissionTable{ .rows = &.{
        );
        if (sopts.with_agent) {
            try buf.appendSlice(allocator,
                \\        .{ .role = "admin", .permissions = &.{ "system:admin", "system:write", "system:read", "agent:run" } },
            );
        } else {
            try buf.appendSlice(allocator,
                \\        .{ .role = "admin", .permissions = &.{ "system:admin", "system:write", "system:read" } },
            );
        }
        try buf.appendSlice(allocator,
            \\        .{ .role = "user", .permissions = &.{ "system:read" } },
            \\    } };
            \\    try server.addMiddleware(try zmodu.http.jwtAuthFromCatalogWithPermissions(
            \\        &app_sec.module,
            \\        &catalog_slot,
            \\        try zmodu.http.catalogLoaderFromTable(&role_perms),
            \\        .{ .skip_prefixes = &.{ "health", "dashboard", "openapi.json", "admin-api/health/live", "admin-api/health/ready" } },
            \\    ));
            \\    try server.addMiddleware(try zmodu.http.moduleGate(&catalog_slot, .{ .unknown = .allow }));
            \\    try server.addMiddleware(try zmodu.http.permissionGateWith(&catalog_slot, .{ .mode = .rbac }));
            \\
            \\    // Rate limiter
            \\    var auth_limiter = try zmodu.RateLimiter.init(allocator, "api", 1000, 100);
            \\    defer auth_limiter.deinit();
            \\    try server.addMiddleware(zmodu.http.tracing_middleware.rateLimit(&auth_limiter));
            \\
            \\
        );
        if (sopts.with_websocket) {
            // The WS upgrade answers before router.match (and before any
            // middleware), so the gateway checks the bearer token itself —
            // with the same AppSecurity the HTTP JWT middleware uses.
            try buf.appendSlice(allocator,
                \\
                \\    // WS identity: same verifier as the HTTP JWT middleware.
                \\    im_gw.setVerifier(&app_sec, &wsBearerVerify);
                \\
            );
        }
    } else {
        try buf.appendSlice(allocator,
            \\    // Day-1 without --with-auth: CRUD still calls requireTenant, so pin a
            \\    // local tenant instead of leaving every write at 401. Not for production.
            \\    try server.addMiddleware(.{ .func = localDay1Tenant });
            \\    try server.addMiddleware(try zmodu.http.moduleGate(&catalog_slot, .{ .unknown = .allow }));
            \\
        );
    }

    if (sopts.with_resilience) {
        try buf.appendSlice(allocator, "    try health_endpoint.registerCheckWithContext(\"database\", \"DB connectivity\", zmodu.HealthEndpoint.databaseCheck, @ptrCast(&db_client));\n");
    }

    try buf.appendSlice(allocator,
        \\    // Health (runtime routes — intentionally outside the module catalog)
        \\    try server.addRoute(.{ .method = .GET, .path = "admin-api/health/live", .handler = healthLive });
        \\    try server.addRoute(.{ .method = .GET, .path = "admin-api/health/ready", .handler = healthReady });
        \\
        \\    // -- Routes (ComptimeRouter) --
        \\    const AppState = struct {};
        \\    var app_state: AppState = .{};
        \\
    );

    // assertNoDupes (SQL modules + optional plugins)
    try buf.appendSlice(allocator, "    comptime zmodu.http.assertNoDupes(.{");
    var need_comma = false;
    for (module_names) |name| {
        const var_name = try replaceChar(allocator, name, '/', '_');
        defer allocator.free(var_name);
        const pascal = try toPascalCase(allocator, var_name);
        defer allocator.free(pascal);
        if (need_comma) try buf.appendSlice(allocator, ",");
        if (isZigReserved(var_name)) {
            try buf.print(allocator, " {s}_mod.api.{s}Api", .{ var_name, pascal });
        } else {
            try buf.print(allocator, " {s}.api.{s}Api", .{ var_name, pascal });
        }
        need_comma = true;
    }
    if (sopts.with_websocket) {
        if (need_comma) try buf.appendSlice(allocator, ",");
        try buf.appendSlice(allocator, " im.api.ImApi");
        need_comma = true;
    }
    if (sopts.with_aichat) {
        if (need_comma) try buf.appendSlice(allocator, ",");
        try buf.appendSlice(allocator, " ai_chat.api.AiChatApi");
        need_comma = true;
    }
    if (sopts.with_agent) {
        if (need_comma) try buf.appendSlice(allocator, ",");
        try buf.appendSlice(allocator, " ai_agent.api.AiAgentApi");
        need_comma = true;
    }
    if (sopts.with_web4) {
        if (need_comma) try buf.appendSlice(allocator, ",");
        try buf.appendSlice(allocator, " web4.api.Web4Api");
    }
    try buf.appendSlice(allocator, " });\n\n");

    try buf.appendSlice(allocator,
        \\    var router = zmodu.http.Router(AppState).init(init.io, allocator, &server, &app_state);
        \\    defer router.deinit();
        \\    var admin = router.scope("/admin-api");
        \\    try admin.mountAll(.{
        \\
    );
    for (module_names) |name| {
        const var_name = try replaceChar(allocator, name, '/', '_');
        defer allocator.free(var_name);
        const pascal = try toPascalCase(allocator, var_name);
        defer allocator.free(pascal);
        if (isZigReserved(var_name)) {
            try buf.print(allocator, "        .{{ .Mod = {s}_mod.api.{s}Api, .state = &{s}_api }},\n", .{ var_name, pascal, var_name });
        } else {
            try buf.print(allocator, "        .{{ .Mod = {s}.api.{s}Api, .state = &{s}_api }},\n", .{ var_name, pascal, var_name });
        }
    }
    if (sopts.with_websocket) {
        try buf.appendSlice(allocator, "        .{ .Mod = im.api.ImApi, .state = &im_api },\n");
    }
    if (sopts.with_aichat) {
        try buf.appendSlice(allocator, "        .{ .Mod = ai_chat.api.AiChatApi, .state = &ai_chat_api },\n");
    }
    if (sopts.with_agent) {
        try buf.appendSlice(allocator, "        .{ .Mod = ai_agent.api.AiAgentApi, .state = &ai_agent_api },\n");
    }
    if (sopts.with_web4) {
        try buf.appendSlice(allocator, "        .{ .Mod = web4.api.Web4Api, .state = &web4_api },\n");
    }
    try buf.appendSlice(allocator,
        \\    });
        \\    catalog_slot.set(try router.finish());
        \\    try server.addRoute(.{
        \\        .method = .GET,
        \\        .path = "openapi.json",
        \\        .handler = try zmodu.http.openApiFromCatalog(&catalog_slot, .{
        \\            .title = "
    );
    try buf.appendSlice(allocator, project_name);
    try buf.appendSlice(allocator,
        \\",
        \\            .version = "0.1.0",
        \\            .description = "ComptimeRouter catalog (live)",
        \\        }),
        \\    });
        \\    _ = catalog_slot.get();
        \\
    );
    // ── Capability flags ──
    // (--with-events buses are created next to each service above; there is
    // no global bus to wire here.)

    if (sopts.with_resilience) {
        try buf.appendSlice(allocator, "\n    // -- Resilience --\n    var breaker = try zmodu.CircuitBreaker.init(allocator, \"db\", .{ .failure_threshold = 5, .success_threshold = 2, .timeout_seconds = 30, .half_open_max_calls = 3 });\n    defer breaker.deinit();\n    var limiter = try zmodu.RateLimiter.init(allocator, \"api\", 1000, 100);\n    defer limiter.deinit();\n");
    }

    if (sopts.with_cluster) {
        try buf.appendSlice(allocator,
            \\
            \\    // -- Cluster --
            \\    const node_id_buf = try allocator.print("node-{d}", .{@as(u64, @intCast(@max(zmodu.Time.wallClockSeconds(init.io), 0)))});
            \\    defer allocator.free(node_id_buf);
            \\    const node_id = env.get("CLUSTER_NODE_ID") orelse node_id_buf;
            \\    var dist_bus = try zmodu.DistributedEventBus.init(allocator, init.io, node_id);
            \\    defer dist_bus.deinit();
            \\    try dist_bus.start(9091);
            \\
        );
    }
    if (sopts.with_metrics) {
        try buf.appendSlice(allocator, "\n    // -- Prometheus /metrics --\n    var metrics = zmodu.observability.PrometheusMetrics.init(allocator);\n    defer metrics.deinit();\n    try metrics.registerMetricsRoute(&server);\n");
    }
    if (sopts.with_websocket) {
        try buf.appendSlice(allocator,
            \\    // ── IM keepalive (WS already mounted via ImApi.ws_routes) ──
            \\    _ = im_gw.cleanup();
            \\
        );
    }

    // Application lifecycle
    try buf.appendSlice(allocator, "\n    // -- Lifecycle --\n    var app = try zmodu.Application.init(init.io, allocator, \"");
    try buf.appendSlice(allocator, project_name);
    try buf.appendSlice(allocator, "\", .{\n");

    for (module_names) |name| {
        const var_name = try replaceChar(allocator, name, '/', '_');
        defer allocator.free(var_name);
        if (isZigReserved(var_name)) {
            try buf.print(allocator, "        {s}_mod,\n", .{var_name});
        } else {
            try buf.print(allocator, "        {s},\n", .{var_name});
        }
    }
    if (sopts.with_websocket) try buf.appendSlice(allocator, "        im,\n");
    if (sopts.with_aichat) try buf.appendSlice(allocator, "        ai_chat,\n");
    if (sopts.with_agent) try buf.appendSlice(allocator, "        ai_agent,\n");
    if (sopts.with_web4) try buf.appendSlice(allocator, "        web4,\n");
    try buf.appendSlice(allocator, "    }, .{});\n    defer app.deinit();\n\n    try app.start();\n    try server.start();\n}\n\nfn healthLive(ctx: *zmodu.http.Context) !void {\n    try ctx.json(200, \"{\\\"status\\\":\\\"UP\\\"}\");\n}\n\nfn healthReady(ctx: *zmodu.http.Context) !void {\n    try ctx.json(200, \"{\\\"status\\\":\\\"UP\\\"}\");\n}\n");
    if (sopts.with_websocket) {
        try buf.appendSlice(allocator,
            \\
            \\fn imWsOnMessage(ctx: *anyopaque, user_id: u64, tenant_id: i64, payload: []const u8) void {
            \\    const svc: *im.service.ImService = @ptrCast(@alignCast(ctx));
            \\    const parsed = std.json.parseFromSlice(im.model.Message, svc.persistence.backend.allocator, payload, .{ .ignore_unknown_fields = true }) catch return;
            \\    defer parsed.deinit();
            \\    var msg = parsed.value;
            \\    msg.id = null;
            \\    msg.from_user_id = user_id;
            \\    const sender_id = std.math.cast(i64, user_id) orelse return;
            \\    if (!(svc.isParticipant(msg.conversation_id, sender_id, tenant_id) catch return)) return;
            \\    const recipient_id = std.math.cast(i64, msg.to_user_id) orelse return;
            \\    if (!(svc.isParticipant(msg.conversation_id, recipient_id, tenant_id) catch return)) return;
            \\    svc.validateMessage(msg) catch return;
            \\    _ = svc.send(msg) catch return;
            \\}
            \\
        );
    }

    return buf.toOwnedSlice(allocator);
}

fn generateScaffoldTestsZig(
    allocator: std.mem.Allocator,
    module_names: []const []const u8,
    module_map: *std.StringHashMap(std.ArrayList(TableDef)),
    strip_prefix_len: usize,
) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    try buf.appendSlice(allocator,
        \\//! Smoke tests for the generated modules — no database required.
        \\//!
        \\//! They check the module contract (lifecycle, route table) and the model
        \\//! shape, which is what a scaffold can honestly assert before you write
        \\//! migrations. Add DB-backed tests once your tables exist:
        \\//! `zmodu.data.sqlx.Client.open(alloc, testing.io, cfg)` gives you a
        \\//! `*Client` (keep it in a variable — `SqlxBackend` stores the pointer).
        \\const std = @import("std");
        \\const testing = std.testing;
        \\
    );

    // Import all modules
    for (module_names) |mod_name| {
        const var_name = try replaceChar(allocator, mod_name, '/', '_');
        defer allocator.free(var_name);
        const bind = try testVarName(allocator, var_name);
        defer allocator.free(bind);
        try buf.print(allocator, "const {s} = @import(\"modules/{s}/module.zig\");\n", .{ bind, mod_name });
    }
    try buf.appendSlice(allocator, "\n");

    for (module_names) |mod_name| {
        const var_name = try replaceChar(allocator, mod_name, '/', '_');
        defer allocator.free(var_name);
        const bind = try testVarName(allocator, var_name);
        defer allocator.free(bind);
        const tables = module_map.get(mod_name) orelse continue;
        if (tables.items.len == 0) continue;
        const pascal = try toPascalCase(allocator, var_name);
        defer allocator.free(pascal);

        // Module contract: identity + lifecycle (what every module must expose).
        try buf.print(allocator, "test \"{s}: module contract\" {{\n", .{mod_name});
        try buf.print(allocator, "    try testing.expectEqualStrings(\"{s}\", {s}.info.name);\n", .{ mod_name, bind });
        try buf.print(allocator, "    try {s}.init();\n", .{bind});
        try buf.print(allocator, "    {s}.deinit();\n", .{bind});
        try buf.appendSlice(allocator, "}\n\n");

        // The scaffold also drops a runnable `test.zig` into single-table
        // modules (repository round-trip + a `http.Testkit.dispatch` against
        // the generated POST route). Referencing it here pulls it into
        // `zig build test`; multi-table modules get no such file.
        if (tables.items.len == 1) {
            try buf.print(allocator, "test {{ _ = @import(\"modules/{s}/test.zig\"); }}\n\n", .{mod_name});
        }

        for (tables.items) |table| {
            const effective_name = if (strip_prefix_len > 0 and strip_prefix_len < table.name.len)
                table.name[strip_prefix_len..]
            else
                table.name;
            const model_name = try toPascalCase(allocator, effective_name);
            defer allocator.free(model_name);

            // Model shape: required (NOT NULL, no DEFAULT, not the PK) columns are
            // non-optional, everything else defaults to null — so building the
            // literal is the compile-time check against the SQL schema.
            try buf.print(allocator, "test \"{s}: {s} model shape\" {{\n", .{ mod_name, model_name });
            try buf.print(allocator, "    const entity = {s}.model.{s}{{\n", .{ bind, model_name });
            for (table.columns) |col| {
                if (col.col_type == .unknown and col.name.len == 0) continue;
                if (col.nullable or col.has_default or col.is_primary_key) continue;
                const field = try zigFieldName(allocator, col.name);
                defer allocator.free(field);
                try buf.print(allocator, "        .{s} = {s},\n", .{ field, zeroLiteral(col.col_type) });
            }
            try buf.appendSlice(allocator, "    };\n");
            try buf.print(allocator, "    try testing.expectEqualStrings(\"{s}\", {s}.model.{s}.sql_table_name);\n", .{ table.name, bind, model_name });
            for (table.columns) |col| {
                if (col.col_type == .unknown and col.name.len == 0) continue;
                const field = try zigFieldName(allocator, col.name);
                defer allocator.free(field);
                if (col.nullable or col.has_default or col.is_primary_key) {
                    try buf.print(allocator, "    try testing.expect(entity.{s} == null);\n", .{field});
                } else if (col.col_type == .string or col.col_type == .datetime or col.col_type == .unknown) {
                    try buf.print(allocator, "    try testing.expectEqualStrings(\"\", entity.{s});\n", .{field});
                } else if (col.col_type == .bool) {
                    try buf.print(allocator, "    try testing.expect(!entity.{s});\n", .{field});
                } else if (col.col_type == .float) {
                    try buf.print(allocator, "    try testing.expectEqual(@as(f64, 0), entity.{s});\n", .{field});
                } else {
                    try buf.print(allocator, "    try testing.expectEqual(@as(i64, 0), entity.{s});\n", .{field});
                }
            }
            try buf.appendSlice(allocator, "}\n\n");
        }

        // Route table: compiles every handler in api.zig against the service.
        // 5 routes per table — list / get / create / update / delete.
        const route_count = tables.items.len * 5;
        try buf.print(allocator, "test \"{s}: route table\" {{\n", .{mod_name});
        try buf.print(allocator, "    try testing.expect({s}.api.{s}Api.routes.len == {d});\n", .{ bind, pascal, route_count });
        try buf.appendSlice(allocator, "}\n\n");

        // Zig only analyses what is referenced, so a handler-free method (the
        // tenant variants, for one) can be broken and still build. Referencing
        // every declaration forces each generated method through the compiler.
        try buf.print(allocator, "test \"{s}: generated service surface compiles\" {{\n", .{mod_name});
        try buf.print(allocator, "    inline for (comptime std.meta.declarations({s}.service.{s}Service)) |decl| {{\n", .{ bind, pascal });
        try buf.print(allocator, "        if (@TypeOf(@field({s}.service.{s}Service, decl)) == type) continue;\n", .{ bind, pascal });
        try buf.print(allocator, "        _ = &@field({s}.service.{s}Service, decl);\n", .{ bind, pascal });
        try buf.appendSlice(allocator, "    }\n");
        try buf.appendSlice(allocator, "}\n\n");
    }

    buf.items.len = trimTrailingNewlines(buf.items).len;
    try buf.appendSlice(allocator, "\n");
    return buf.toOwnedSlice(allocator);
}

/// Import binding for a module inside the generated tests: a Zig keyword can
/// not be a `const` name, so it gets the same `_mod` suffix main.zig uses.
fn testVarName(allocator: std.mem.Allocator, module_var: []const u8) ![]const u8 {
    if (isZigReserved(module_var)) return allocator.print("{s}_mod", .{module_var});
    return allocator.dupe(u8, module_var);
}

fn zeroLiteral(col_type: ColumnType) []const u8 {
    return switch (col_type) {
        .int => "0",
        .float => "0",
        .bool => "false",
        .string, .datetime, .unknown => "\"\"",
    };
}

// ==== §9  Tests ====

test "parseColumnDef: PRIMARY KEY implies non-optional" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const col = try parseColumnDef(alloc, "id BIGINT PRIMARY KEY");
    try std.testing.expectEqualStrings("id", col.name);
    try std.testing.expectEqual(ColumnType.int, col.col_type);
    try std.testing.expect(!col.nullable);
    try std.testing.expect(col.is_primary_key);
}

test "parseColumnDef: nullable when no NOT NULL" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const col = try parseColumnDef(alloc, "bio VARCHAR(255)");
    try std.testing.expectEqualStrings("bio", col.name);
    try std.testing.expect(col.nullable);
    try std.testing.expect(!col.is_primary_key);
}

test "trimTrailingNewlines" {
    try std.testing.expectEqualStrings("foo", trimTrailingNewlines("foo\n\r\n"));
    try std.testing.expectEqualStrings("bar ", trimTrailingNewlines("bar \n"));
}

test "generateModule: aligns with zmodu.api.Module + lifecycle" {
    const a = std.testing.allocator;
    const code = try generateModule(a, "billing");
    defer a.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, ".is_internal = false") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "pub fn init() !void") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "pub fn deinit() void") != null);
}

test "formatNestTuple splits module path" {
    const a = std.testing.allocator;
    const flat = try formatNestTuple(a, "order");
    defer a.free(flat);
    try std.testing.expectEqualStrings(".{\"order\"}", flat);
    const nested = try formatNestTuple(a, "shop/order");
    defer a.free(nested);
    try std.testing.expectEqualStrings(".{ \"shop\", \"order\" }", nested);
}

test "colsToOwned copies every row at every allocation point (OOM scan)" {
    const allocator = std.testing.allocator;
    const Scan = struct {
        fn run(a: std.mem.Allocator) !void {
            var cols: std.ArrayList(ColumnDef) = .empty;
            defer cols.deinit(a);
            try cols.append(a, .{
                .name = "id",
                .col_type = .int,
                .nullable = false,
                .is_primary_key = true,
                .is_unique = true,
                .has_default = false,
                .comment = null,
            });
            try cols.append(a, .{
                .name = "name",
                .col_type = .string,
                .nullable = true,
                .is_primary_key = false,
                .is_unique = false,
                .has_default = true,
                .comment = "display name",
            });
            const owned = try colsToOwned(a, cols);
            defer freeColumnDefs(a, owned);
            try std.testing.expectEqual(@as(usize, 2), owned.len);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{});
}

test "renderMigrationSql emits CREATE/ALTER/DROP statements" {
    const allocator = std.testing.allocator;
    const old_tables = [_]TableDef{
        .{ .name = "users", .columns = &.{}, .foreign_keys = &.{} },
    };
    var users_cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "email", .col_type = .string, .nullable = true, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    var audit_cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "action", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const new_tables = [_]TableDef{
        .{
            .name = "users",
            .columns = &users_cols,
            .foreign_keys = &.{},
        },
        .{
            .name = "audit_log",
            .columns = &audit_cols,
            .foreign_keys = &.{},
        },
    };
    var email_change = [_]sql_diff.ColumnChange{.{ .column_name = "email", .change_type = .added }};
    const diffs = [_]sql_diff.TableDiff{
        .{ .table_name = "audit_log", .change_type = .added },
        .{
            .table_name = "users",
            .change_type = .modified,
            .column_changes = &email_change,
        },
        .{ .table_name = "legacy", .change_type = .removed },
    };

    const sql = try renderMigrationSql(allocator, &old_tables, &new_tables, &diffs);
    defer allocator.free(sql);
    try std.testing.expect(std.mem.indexOf(u8, sql, "CREATE TABLE audit_log") != null);
    try std.testing.expect(std.mem.indexOf(u8, sql, "ADD COLUMN email") != null);
    try std.testing.expect(std.mem.indexOf(u8, sql, "DROP TABLE legacy") != null);
    try std.testing.expect(std.mem.indexOf(u8, sql, "PRIMARY KEY") != null);
}

test "generateModuleApi emits RouteSpec table and typed handlers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{.{
        .name = try a.dupe(u8, "id"),
        .col_type = .int,
        .nullable = false,
        .is_primary_key = true,
        .is_unique = false,
        .has_default = false,
        .comment = null,
    }};
    const table = TableDef{ .name = try a.dupe(u8, "orders"), .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateModuleApi(a, "order", &.{table}, 0, "tenant_id", false, .snake);
    try std.testing.expect(std.mem.indexOf(u8, code, "pub const routes = [_]http.RouteSpec(State)") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "pub const nest = .{\"order\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, ".path = \"list\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "fn listOrders(ctx: *http.Context, self: *State)") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "registerRoutes") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "resolve(ctx)") == null);
}

test "generateModuleApi keeps singular and plural table list handlers distinct" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{.{
        .name = try a.dupe(u8, "id"),
        .col_type = .int,
        .nullable = false,
        .is_primary_key = true,
        .is_unique = false,
        .has_default = false,
        .comment = null,
    }};
    const tables = [_]TableDef{
        .{ .name = try a.dupe(u8, "order"), .columns = cols[0..], .foreign_keys = &.{} },
        .{ .name = try a.dupe(u8, "orders"), .columns = cols[0..], .foreign_keys = &.{} },
    };
    const code = try generateModuleApi(a, "order", tables[0..], 0, "tenant_id", false, .snake);
    try std.testing.expect(std.mem.indexOf(u8, code, "fn listOrder(ctx: *http.Context, self: *State)") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "fn listOrders(ctx: *http.Context, self: *State)") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, code, "fn listOrders(ctx: *http.Context, self: *State)"));
}

test "generateModuleApi frees the owned rows it is handed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{.{
        .name = "id",
        .col_type = .int,
        .nullable = false,
        .is_primary_key = true,
        .is_unique = false,
        .has_default = false,
        .comment = null,
    }};
    const table = TableDef{ .name = "orders", .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateModuleApi(a, "order", &.{table}, 0, "tenant_id", false, .snake);

    // `list` hands back a PageResult whose arena rides on the *client*
    // allocator, so the per-request ctx arena never reclaims it.
    try std.testing.expect(std.mem.indexOf(u8, code, "var result = try self.service.listOrders(page, size);") != null);
    // `list` frees with the backend allocator — the PageResult arena's own
    // backing allocator. Naming the request arena here is the footgun this
    // guards against (it would be silently ignored and leak the page).
    try std.testing.expect(std.mem.indexOf(u8, code, "var result = try self.service.listOrders(page, size);") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "defer result.deinit(self.service.persistence.backend.allocator);") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "result.deinit(ctx.allocator)") == null);

    // get scans from the client allocator, so it frees through the backend;
    // create / update bind from ctx.allocator, so they free through ctx.
    // A single row has no arena — there is no allocator-free way to free it.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, code, "defer sqlx.freeScanned(self.service.persistence.backend.allocator, model.Orders, entity);"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, code, "defer sqlx.freeScanned(ctx.allocator, model.Orders, entity);"));
    // `create` must not also free `created`: `repo.insert` returns a copy of
    // the input whose slices alias it, so a second free is a double free.
    try std.testing.expect(std.mem.indexOf(u8, code, "freeScanned(self.service.persistence.backend.allocator, model.Orders, created)") == null);
}

// The tenant column is the only thing that decides whether a generated module
// is tenant-scoped: it has to reach the model (the `sql_tenant_column`
// declaration), the service (the `*ByTenant` writes) and the api (the tenant
// lookup plus the `*Unscoped`-free handler bodies).
test "generateModuleService adds the tenant write variants" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "tenant_id", .col_type = .int, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "title", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const scoped = TableDef{ .name = "shop_product", .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateModuleService(a, "shop/product", &.{scoped}, 5, false, false, "tenant_id");

    try std.testing.expect(std.mem.indexOf(u8, code, "pub fn createProductByTenant(self: *ShopProductService, tenant_id: i64, entity: model.Product) !model.Product {") != null);
    // The tenant column is rewritten *before* the INSERT: a body-supplied
    // tenant id must not decide where the row lands.
    try std.testing.expect(std.mem.indexOf(u8, code, "        var scoped = entity;\n        scoped.tenant_id = tenant_id;\n        const created = try repo.insertUnscoped(scoped);") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "pub fn updateProductByTenant(self: *ShopProductService, tenant_id: i64, entity: model.Product) !u64 {") != null);
    // The rows-affected count is passed on, not dropped: `0` is the only signal
    // that the UPDATE matched nothing because the row is another tenant's.
    try std.testing.expect(std.mem.indexOf(u8, code, "const rows = try repo.updateForTenant(\"tenant_id\", tenant_id, scoped);") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "return rows;") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "_ = try repo.updateForTenant") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "pub fn deleteProductByTenant(self: *ShopProductService, tenant_id: i64, id: i64) !u64 {") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "const rows = try repo.deleteForTenant(\"tenant_id\", tenant_id, id);") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "_ = try repo.deleteForTenant") == null);
}

test "generateModuleService leaves a table without the tenant column alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "title", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const plain = TableDef{ .name = "note", .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateModuleService(a, "note", &.{plain}, 0, false, false, "tenant_id");

    try std.testing.expect(std.mem.indexOf(u8, code, "ByTenant") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "ForTenant") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "pub fn createNote(self: *NoteService, entity: model.Note) !model.Note {") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "const created = try repo.insert(entity);") != null);
}

test "generateModuleApi reads the tenant from the request for tenant tables" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "tenant_id", .col_type = .int, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const scoped = TableDef{ .name = "shop_product", .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateModuleApi(a, "shop/product", &.{scoped}, 5, "tenant_id", false, .snake);

    try std.testing.expect(std.mem.indexOf(u8, code, "const std = @import(\"std\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "fn requireTenant(ctx: *http.Context) !?i64 {") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "        const raw = ctx.tenantId() orelse {") != null);
    // Every handler takes the tenant from the request and every one of them
    // rejects a request without it — there is no unscoped branch to fall into.
    try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, code, "const tenant_id = (try requireTenant(ctx)) orelse return;"));
    try std.testing.expect(std.mem.indexOf(u8, code, "self.service.listProductsByTenant(page, size, tenant_id)") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "self.service.getProductByTenant(id, tenant_id)") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "self.service.createProductByTenant(tenant_id, entity)") != null);
    // The write handlers must consult the row count: a cross-tenant UPDATE that
    // rewrote nothing has to answer 404, not a success envelope.
    try std.testing.expect(std.mem.indexOf(u8, code, "const rows = try self.service.updateProductByTenant(tenant_id, entity);") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "const rows = try self.service.deleteProductByTenant(tenant_id, id);") != null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, code, "if (rows == 0) {\n            try R.wrapErr(ctx, .not_found, \"not found\");\n            return;\n        }"));
    try std.testing.expect(std.mem.indexOf(u8, code, "Unscoped") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "if (tid <= 0)") != null);
}

test "generateModuleService events publish the declared primary key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{ .name = "ticket_id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "tenant_id", .col_type = .int, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "title", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const table = TableDef{ .name = "tickets", .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateModuleService(a, "tickets", &.{table}, 0, true, false, "tenant_id");
    try std.testing.expect(std.mem.indexOf(u8, code, "created.id.?") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "created.ticket_id.?") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "struct { ticket_id: i64 }") != null);
}

test "generateModuleApi boolean primary keys do not read queryInt i64" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{ .name = "active", .col_type = .bool, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "note", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const table = TableDef{ .name = "flags", .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateModuleApi(a, "flags", &.{table}, 0, "tenant_id", false, .snake);
    try std.testing.expect(std.mem.indexOf(u8, code, "ctx.queryInt(i64, \"id\", 0)") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "queryStr(\"id\"") != null);
}

test "generateModuleApi rethrows bindJson OutOfMemory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "name", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const table = TableDef{ .name = "notes", .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateModuleApi(a, "notes", &.{table}, 0, "", false, .snake);
    try std.testing.expect(std.mem.indexOf(u8, code, "ctx.bindJson(model.Notes) catch {") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "error.OutOfMemory") != null);
}

test "generateModuleApi string primary keys read query id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{ .name = "code", .col_type = .string, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "name", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const table = TableDef{ .name = "currencies", .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateModuleApi(a, "currency", &.{table}, 0, "tenant_id", false, .snake);
    try std.testing.expect(std.mem.indexOf(u8, code, "ctx.queryStr(\"id\", \"\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "ctx.paramStr(\"id\")") == null);
}

test "generateModuleModel emits sql_primary_key for non-id keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{ .name = "code", .col_type = .string, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "tenant_id", .col_type = .int, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "label", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const table = TableDef{ .name = "currencies", .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateModuleModel(a, "currency", &.{table}, 0, .snake, "tenant_id");
    try std.testing.expect(std.mem.indexOf(u8, code, "pub const sql_primary_key: []const u8 = \"code\";") != null);
}

test "generateModuleModel quotes Zig keyword column names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "error", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const table = TableDef{ .name = "jobs", .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateModuleModel(a, "job", &.{table}, 0, .snake, "tenant_id");
    try std.testing.expect(std.mem.indexOf(u8, code, "@\"error\": []const u8") != null);
}

test "parseColumnTypeName treats CHARACTER VARYING as string" {
    var i: usize = 0;
    try std.testing.expect(parseColumnTypeName("CHARACTER VARYING", &i) == .string);
}

test "generateModuleApi with auth stamps RBAC permissions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
    };
    const table = TableDef{ .name = "orders", .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateModuleApi(a, "order", &.{table}, 0, "tenant_id", true, .snake);
    try std.testing.expect(std.mem.indexOf(u8, code, ".meta = .{ .auth = .jwt, .permission = \"system:read\" }") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, ".meta = .{ .auth = .jwt, .permission = \"system:write\" }") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, ".meta = .{ .permission") == null);
}

test "generateModuleApi keeps a table without the tenant column unscoped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "title", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const plain = TableDef{ .name = "note", .columns = cols[0..], .foreign_keys = &.{} };

    // Opt-out (`tenant_column = ""`) and a table that simply lacks the column
    // must both render the unscoped handlers, with no tenant machinery at all —
    // a scaffolded project without tenant tables must not need a JWT.
    for ([_][]const u8{ "", "tenant_id" }) |tenant_column| {
        const code = try generateModuleApi(a, "note", &.{plain}, 0, tenant_column, false, .snake);
        try std.testing.expect(std.mem.indexOf(u8, code, "requireTenant") == null);
        try std.testing.expect(std.mem.indexOf(u8, code, "ByTenant") == null);
        try std.testing.expect(std.mem.indexOf(u8, code, "const std = @import(\"std\");") == null);
        try std.testing.expect(std.mem.indexOf(u8, code, "var result = try self.service.listNotes(page, size);") != null);
        try std.testing.expect(std.mem.indexOf(u8, code, "if (try self.service.getNote(id)) |entity| {") != null);
        try std.testing.expect(std.mem.indexOf(u8, code, "const created = try self.service.createNote(entity);") != null);
        try std.testing.expect(std.mem.indexOf(u8, code, "try self.service.updateNote(entity);") != null);
        try std.testing.expect(std.mem.indexOf(u8, code, "try self.service.deleteNote(id);") != null);
    }
}

test "generateScaffoldTestsZig wires the per-module test.zig" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{.{
        .name = "id",
        .col_type = .int,
        .nullable = false,
        .is_primary_key = true,
        .is_unique = false,
        .has_default = false,
        .comment = null,
    }};
    const notes_table = TableDef{ .name = "notes", .columns = cols[0..], .foreign_keys = &.{} };
    const names = [_][]const u8{"notes"};

    var single = std.StringHashMap(std.ArrayList(TableDef)).init(a);
    defer single.deinit();
    var notes: std.ArrayList(TableDef) = .empty;
    try notes.append(a, notes_table);
    try single.put("notes", notes);

    const code = try generateScaffoldTestsZig(a, names[0..], &single, 0);
    try std.testing.expect(std.mem.indexOf(u8, code, "test { _ = @import(\"modules/notes/test.zig\"); }") != null);

    // A multi-table module gets no test.zig from writeModuleFiles, so the
    // project test root must not reference one.
    var pair = std.StringHashMap(std.ArrayList(TableDef)).init(a);
    defer pair.deinit();
    var both: std.ArrayList(TableDef) = .empty;
    try both.append(a, notes_table);
    try both.append(a, .{ .name = "labels", .columns = cols[0..], .foreign_keys = &.{} });
    try pair.put("notes", both);

    const wide = try generateScaffoldTestsZig(a, names[0..], &pair, 0);
    try std.testing.expect(std.mem.indexOf(u8, wide, "modules/notes/test.zig") == null);
}

test "generated ORM files only import std where a method uses it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var plain_cols = [_]ColumnDef{.{
        .name = "title",
        .col_type = .string,
        .nullable = false,
        .is_primary_key = false,
        .is_unique = false,
        .has_default = false,
        .comment = null,
    }};
    const plain = TableDef{ .name = "tag", .columns = plain_cols[0..], .foreign_keys = &.{} };
    var mail_cols = [_]ColumnDef{.{
        .name = "email",
        .col_type = .string,
        .nullable = false,
        .is_primary_key = false,
        .is_unique = false,
        .has_default = false,
        .comment = null,
    }};
    const with_email = TableDef{ .name = "account", .columns = mail_cols[0..], .foreign_keys = &.{} };

    const std_import = "const std = @import(\"std\");";

    const persistence = try generateModulePersistence(a, "app", &.{plain}, 0);
    try std.testing.expect(std.mem.indexOf(u8, persistence, std_import) == null);
    const api = try generateModuleApi(a, "app", &.{plain}, 0, "tenant_id", false, .snake);
    try std.testing.expect(std.mem.indexOf(u8, api, std_import) == null);

    // The email shape check is the only `std.*` call a generated service body
    // makes, so both service templates keep the import for such a column and
    // drop it — an unused `const std` fails `zmodu ci` deadcode — otherwise.
    for ([_]bool{ false, true }) |enable_events| {
        const plain_service = try generateModuleService(a, "app", &.{plain}, 0, enable_events, false, "tenant_id");
        try std.testing.expect(std.mem.indexOf(u8, plain_service, std_import) == null);
        try std.testing.expect(std.mem.indexOf(u8, plain_service, "std.mem.indexOfScalar") == null);

        const email_service = try generateModuleService(a, "app", &.{with_email}, 0, enable_events, false, "tenant_id");
        try std.testing.expect(std.mem.indexOf(u8, email_service, std_import) != null);
        try std.testing.expect(std.mem.indexOf(u8, email_service, "std.mem.indexOfScalar") != null);
    }
}

test "generateScaffoldMainZig mounts plugins via ComptimeRouter" {
    const a = std.testing.allocator;
    const names = [_][]const u8{"order"};
    const code = try generateScaffoldMainZig(a, "demo", &names, .{
        .sql_path = null,
        .project_name = "demo",
        .out_dir = ".",
        .force = false,
        .dry_run = false,
        .with_websocket = true,
        .with_aichat = true,
        .with_agent = true,
        .with_web4 = true,
        .with_auth = true,
    });
    defer a.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, ".{ .Mod = im.api.ImApi, .state = &im_api }") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, ".{ .Mod = ai_chat.api.AiChatApi, .state = &ai_chat_api }") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, ".{ .Mod = ai_agent.api.AiAgentApi, .state = &ai_agent_api }") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, ".{ .Mod = web4.api.Web4Api, .state = &web4_api }") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "im.api.ImApi") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "ImApi.init(&im_svc, &im_gw)") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "openApiFromCatalog(&catalog_slot") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "im_gw.register") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "im_api.registerRoutes") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "ai_chat_api.registerRoutes") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "jwtAuthFromCatalogWithPermissions") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "permissionGateWith(&catalog_slot, .{ .mode = .rbac })") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "RolePermissionTable") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "permissionGate(&catalog_slot)") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "skip_prefixes") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "admin-api/health") != null);
}

test "generateScaffoldMainZig without auth pins a local tenant for Day-1 CRUD" {
    const a = std.testing.allocator;
    const names = [_][]const u8{"order"};
    const code = try generateScaffoldMainZig(a, "demo", &names, .{
        .sql_path = null,
        .project_name = "demo",
        .out_dir = ".",
        .force = false,
        .dry_run = false,
        .with_auth = false,
    });
    defer a.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "jwtAuthFromCatalogWithPermissions") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "setAttr(\"tenant_id\"") != null);
}

test "generateAiChatModule emits the documented SSE stream route" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);

    try generateAiChatModule(io, allocator, path_buf[0..dir_len], .{});

    const api_file = try tmp.dir.openFile(io, "src/modules/ai/chat/api.zig", .{});
    defer api_file.close(io);
    const size: usize = @intCast(try api_file.length(io));
    const api = try allocator.alloc(u8, size);
    defer allocator.free(api);
    _ = try api_file.readPositionalAll(io, api, 0);

    // The template blurb (tools) and docs/ai/AI.md both promise
    // POST /ai/chat/stream, and AiChatService.send's third parameter is the
    // ?*SseWriter the stream writes to — the generated API must expose it.
    try std.testing.expect(std.mem.indexOf(u8, api, ".{ .method = .POST, .path = \"stream\", .handler = streamMessage }") != null);
    try std.testing.expect(std.mem.indexOf(u8, api, "var sse = try sse_mod.SseWriter.init(ctx);") != null);
    try std.testing.expect(std.mem.indexOf(u8, api, "self.service.send(conv_id, user_id, tenant_id, content, &sse)") != null);
}

test "generateAiChatModule implements deleteConversation end to end" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);

    try generateAiChatModule(io, allocator, path_buf[0..dir_len], .{});

    const read = struct {
        fn file(dir: std.Io.Dir, alloc: std.mem.Allocator, ioo: std.Io, rel: []const u8) ![]u8 {
            const f = try dir.openFile(ioo, rel, .{});
            defer f.close(ioo);
            const size: usize = @intCast(try f.length(ioo));
            const content = try alloc.alloc(u8, size);
            _ = try f.readPositionalAll(ioo, content, 0);
            return content;
        }
    }.file;
    const api = try read(tmp.dir, allocator, io, "src/modules/ai/chat/api.zig");
    defer allocator.free(api);
    const svc = try read(tmp.dir, allocator, io, "src/modules/ai/chat/service.zig");
    defer allocator.free(svc);
    const per = try read(tmp.dir, allocator, io, "src/modules/ai/chat/persistence.zig");
    defer allocator.free(per);

    // The README-documented `DELETE …/conversations?id=N` must actually delete:
    // messages first (no orphaned history), then the conversation, and a
    // missing id answers 404 instead of the old `_ = self; wrapSuccess` stub.
    try std.testing.expect(std.mem.indexOf(u8, api, "_ = self;\n        try R.wrapSuccess(ctx);") == null);
    try std.testing.expect(std.mem.indexOf(u8, api, "self.service.deleteConversation(tenant_id, id)") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "pub fn deleteConversation(self: *AiChatService, tenant_id: i64, id: i64) !bool") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "deleteForTenant") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "deleteMessagesByConversation(id)") != null);
    try std.testing.expect(std.mem.indexOf(u8, per, "DELETE FROM ai_message WHERE conversation_id = ?") != null);
}

test "generated leftover: optional modules do not create ext directories" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];

    try generateAiChatModule(io, allocator, root, .{ .force = true });
    try generateAgentModule(io, allocator, root, &.{}, .{ .force = true });
    try generateWeb4Module(io, allocator, root, .{ .force = true });
    try generateImModule(io, allocator, root, .{ .force = true });

    const chat_ext = try allocator.print("{s}/src/modules/ai/chat/ext", .{root});
    defer allocator.free(chat_ext);
    const agent_ext = try allocator.print("{s}/src/modules/ai/agent/ext", .{root});
    defer allocator.free(agent_ext);
    const web4_ext = try allocator.print("{s}/src/modules/web4/ext", .{root});
    defer allocator.free(web4_ext);
    const im_ext = try allocator.print("{s}/src/modules/im/ext", .{root});
    defer allocator.free(im_ext);
    try std.testing.expect(!fileExists(io, chat_ext));
    try std.testing.expect(!fileExists(io, agent_ext));
    try std.testing.expect(!fileExists(io, web4_ext));
    try std.testing.expect(!fileExists(io, im_ext));
}

test "generated leftover: aichat history is scoped to the requested conversation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateAiChatModule(io, allocator, path_buf[0..dir_len], .{ .force = true });
    const svc = try tmp.dir.readFileAlloc(io, "src/modules/ai/chat/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc);
    try std.testing.expect(std.mem.indexOf(u8, svc, "_ = conv_id; return try repo.findPage(page, size);") == null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "WHERE conversation_id = ?") != null);
}

test "generated leftover: IM lists only the caller conversations and that conversation's messages" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateImModule(io, allocator, path_buf[0..dir_len], .{ .force = true });
    const svc = try tmp.dir.readFileAlloc(io, "src/modules/im/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc);
    const api = try tmp.dir.readFileAlloc(io, "src/modules/im/api.zig", allocator, .limited(1 << 20));
    defer allocator.free(api);
    try std.testing.expect(std.mem.indexOf(u8, svc, "_ = conv_id;") == null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "_ = user_id;") == null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "WHERE conversation_id = ?") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "user_id = ?") != null);
    try std.testing.expect(std.mem.indexOf(u8, api, "self.service.isParticipant(conv_id, user_id, tenant_id)") != null);
    const list_at = std.mem.indexOf(u8, api, "fn listMessages") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, api[list_at..], "userIdInt") != null);
}

test "generated leftover: agent run history requires a user identity" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateAgentModule(io, allocator, path_buf[0..dir_len], &.{}, .{ .force = true });
    const api = try tmp.dir.readFileAlloc(io, "src/modules/ai/agent/api.zig", allocator, .limited(1 << 20));
    defer allocator.free(api);
    const list_at = std.mem.indexOf(u8, api, "fn listRuns") orelse return error.TestUnexpectedResult;
    const get_at = std.mem.indexOf(u8, api, "fn getRun") orelse return error.TestUnexpectedResult;
    const list_fn = api[list_at..get_at];
    try std.testing.expect(std.mem.indexOf(u8, list_fn, "user required") != null);
    try std.testing.expect(std.mem.indexOf(u8, api[get_at..], "user required") != null);
}

test "generated leftover: tenant create body can omit the tenant column" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "tenant_id", .col_type = .int, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "title", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const table = TableDef{ .name = "notes", .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateModuleModel(a, "notes", &.{table}, 0, .snake, "tenant_id");
    try std.testing.expect(std.mem.indexOf(u8, code, "tenant_id: i64 = 0") != null);
}

test "generated leftover: scaffold copies customer schema.sql into the project" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    const sql_path = try allocator.print("{s}/notes.sql", .{root});
    defer allocator.free(sql_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "notes.sql",
        .data = "CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT NOT NULL);\n",
    });
    try cmdScaffold(io, allocator, &.{ "--sql", sql_path, "--name", "schemaapp", "--out", root, "--force" });
    const copied = try allocator.print("{s}/schemaapp/schema.sql", .{root});
    defer allocator.free(copied);
    const body = try std.Io.Dir.cwd().readFileAlloc(io, copied, allocator, .limited(1 << 20));
    defer allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "CREATE TABLE notes") != null);
}

test "generateWeb4Module takes tenant and user from the JWT, not the query" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);

    try generateWeb4Module(io, allocator, path_buf[0..dir_len], .{});

    const read = struct {
        fn file(dir: std.Io.Dir, alloc: std.mem.Allocator, ioo: std.Io, rel: []const u8) ![]u8 {
            const f = try dir.openFile(ioo, rel, .{});
            defer f.close(ioo);
            const size: usize = @intCast(try f.length(ioo));
            const content = try alloc.alloc(u8, size);
            _ = try f.readPositionalAll(ioo, content, 0);
            return content;
        }
    }.file;
    const api = try read(tmp.dir, allocator, io, "src/modules/web4/api.zig");
    defer allocator.free(api);
    const svc = try read(tmp.dir, allocator, io, "src/modules/web4/service.zig");
    defer allocator.free(svc);
    const mod = try read(tmp.dir, allocator, io, "src/modules/web4/model.zig");
    defer allocator.free(mod);
    const tests = try read(tmp.dir, allocator, io, "src/modules/web4/tests.zig");
    defer allocator.free(tests);

    // b22: the tenant/user never come out of the URL…
    try std.testing.expect(std.mem.indexOf(u8, api, "queryInt(i64, \"tenantId\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, api, "queryInt(i64, \"userId\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, api, "requireTenant(ctx)") != null);
    try std.testing.expect(std.mem.indexOf(u8, api, "ctx.userIdInt(i64)") != null);
    // …the repository calls honour the tenant…
    try std.testing.expect(std.mem.indexOf(u8, svc, "findByIdForTenant(\"tenant_id\", tenant_id, user_id)") == null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "WHERE tenant_id = ? AND user_id = ?") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "findPageFilteredForTenant(\"tenant_id\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "user_id = ?") != null);
    try std.testing.expect(std.mem.indexOf(u8, mod, "pub const sql_tenant_column: ?[]const u8 = \"tenant_id\";") != null);
    // …and the generated code compiles (DidKey.generate returns an error union).
    try std.testing.expect(std.mem.indexOf(u8, svc, "var did_key = try zmodu.web4.DidKey.generate(self.allocator, self.io);") != null);
    try std.testing.expect(std.mem.indexOf(u8, tests, "var did = try zmodu.web4.DidKey.generate(testing.allocator, testing.io);") != null);
}

test "generateScaffoldMainZig wires per-module event buses and the WS verifier" {
    const a = std.testing.allocator;
    const names = [_][]const u8{"users"};
    const code = try generateScaffoldMainZig(a, "demo", &names, .{
        .sql_path = null,
        .project_name = "demo",
        .out_dir = ".",
        .force = false,
        .dry_run = false,
        .with_events = true,
        .with_websocket = true,
        .with_auth = true,
    });
    defer a.free(code);

    // --with-events: each service gets its own typed bus, so publish() has a
    // real sink; the old anonymous `struct { id: i64 }` bus matched no module
    // union and was dead code.
    try std.testing.expect(std.mem.indexOf(u8, code, "var users_events = zmodu.ThreadSafeEventBus(users.service.UsersEvent).init(allocator, init.io);") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "users_svc.withEvents(&users_events);") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "ThreadSafeEventBus(struct { id: i64 })") == null);
    // --with-auth + --with-websocket: the gateway's bearer check uses the same
    // AppSecurity as the HTTP JWT middleware.
    try std.testing.expect(std.mem.indexOf(u8, code, "fn wsBearerVerify(sec_ptr: *anyopaque, token: []const u8) ?im.gateway.Identity") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "im_gw.setVerifier(&app_sec, &wsBearerVerify);") != null);
}

test "generateImModule gateway takes a ctx-carrying verifier" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);

    try generateImModule(io, allocator, path_buf[0..dir_len], .{});

    const f = try tmp.dir.openFile(io, "src/modules/im/gateway.zig", .{});
    defer f.close(io);
    const size: usize = @intCast(try f.length(io));
    const gateway = try allocator.alloc(u8, size);
    defer allocator.free(gateway);
    _ = try f.readPositionalAll(io, gateway, 0);

    // The verifier carries its context explicitly (Zig has no closures), and
    // the doc example must show single braces — `{{` survived into generated
    // sources until `zig fmt` rewrote it into a pointless nested block.
    try std.testing.expect(std.mem.indexOf(u8, gateway, "pub fn setVerifier(self: *ImGateway, ctx: *anyopaque, v: *const fn (ctx: *anyopaque, token: []const u8) ?Identity) void") != null);
    try std.testing.expect(std.mem.indexOf(u8, gateway, "return v(vctx, header[7..]);") != null);
    try std.testing.expect(std.mem.indexOf(u8, gateway, "{{") == null);
}

// A generator has to emit the same bytes for the same input. The fingerprint is
// the half of `build.zig.zon` that used to be drawn from an RNG (Zig's
// `Package.Fingerprint.generate`), which made two scaffolds of one schema
// differ. It is now derived from the package name — and it still has to satisfy
// Zig's own validation rule, or the generated project will not build at all.
test "generateBuildZonImpl: fingerprint is derived from the name, not random" {
    const a = std.testing.allocator;

    const first = try generateBuildZonImpl(a, "shop_demo", null);
    defer a.free(first);
    const second = try generateBuildZonImpl(a, "shop-demo", null);
    defer a.free(second);
    try std.testing.expectEqualStrings(first, second);
    try std.testing.expect(std.mem.indexOf(u8, first, ".fingerprint = 0x") != null);

    // `shop-demo` and `shop_demo` sanitize to the same `.name`, so they share a
    // fingerprint; another name must not collide with it.
    const other = try generateBuildZonImpl(a, "shop_orders", null);
    defer a.free(other);
    try std.testing.expect(!std.mem.eql(u8, first, other));

    // Byte 0 of the value is the id half of `Package.Fingerprint` (low bits of
    // the packed struct), the checksum half lives in the high 32 bits. Only the
    // latter is checked by the compiler: `validate` compares it against
    // `std.hash.Crc32.hash(name)` and rejects 0 / 0xffffffff as the id.
    for ([_][]const u8{ "shop_demo", "shop_orders" }) |name| {
        const zon = try generateBuildZonImpl(a, name, null);
        defer a.free(zon);
        const fp = try zonFingerprintForTest(zon);
        const pkg = try packageNameForZon(a, name);
        defer a.free(pkg);
        try std.testing.expectEqual(std.hash.Crc32.hash(pkg), @as(u32, @truncate(fp >> 32)));
        const id: u32 = @truncate(fp);
        try std.testing.expect(id != 0 and id != 0xffffffff);
    }

    // An explicit value still wins — that is the repair path for a manifest
    // whose derived fingerprint a toolchain rejected.
    const pinned = try generateBuildZonImpl(a, "shop_demo", 0x11223344aabbccdd);
    defer a.free(pinned);
    try std.testing.expect(std.mem.indexOf(u8, pinned, ".fingerprint = 0x11223344aabbccdd") != null);
}

/// Parse the `.fingerprint = 0x…` line back out of a generated `build.zig.zon`.
fn zonFingerprintForTest(zon: []const u8) !u64 {
    const marker = ".fingerprint = 0x";
    const start = std.mem.indexOf(u8, zon, marker) orelse return error.MissingFingerprint;
    const digits = zon[start + marker.len ..];
    const end = std.mem.indexOfScalar(u8, digits, ',') orelse return error.MissingFingerprint;
    return try std.fmt.parseInt(u64, digits[0..end], 16);
}

test "generateZentClient: buildGraph types on one line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{.{
        .name = try a.dupe(u8, "id"),
        .col_type = .int,
        .nullable = false,
        .is_primary_key = true,
        .is_unique = false,
        .has_default = false,
        .comment = null,
    }};
    const table = TableDef{ .name = try a.dupe(u8, "line_item"), .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateZentClient(a, "order", &.{table});
    try std.testing.expect(std.mem.indexOf(u8, code, "buildGraph(&.{ schemas.LineItem });") != null);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, code, "buildGraph(&.{\n"));
}

test "generateZentClient: two tables comma-separated" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{.{
        .name = try a.dupe(u8, "id"),
        .col_type = .int,
        .nullable = false,
        .is_primary_key = true,
        .is_unique = false,
        .has_default = false,
        .comment = null,
    }};
    const tables = [_]TableDef{
        .{ .name = try a.dupe(u8, "alpha"), .columns = cols[0..], .foreign_keys = &.{} },
        .{ .name = try a.dupe(u8, "beta"), .columns = cols[0..], .foreign_keys = &.{} },
    };
    const code = try generateZentClient(a, "mix", &tables);
    try std.testing.expect(std.mem.indexOf(u8, code, "buildGraph(&.{ schemas.Alpha, schemas.Beta });") != null);
}

test "generateZentSchema: TimeMixin when created_at present" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{
            .name = try a.dupe(u8, "id"),
            .col_type = .int,
            .nullable = false,
            .is_primary_key = true,
            .is_unique = false,
            .has_default = false,
            .comment = null,
        },
        .{
            .name = try a.dupe(u8, "created_at"),
            .col_type = .datetime,
            .nullable = true,
            .is_primary_key = false,
            .is_unique = false,
            .has_default = false,
            .comment = null,
        },
    };
    const table = TableDef{ .name = try a.dupe(u8, "log"), .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateZentSchema(a, "audit", &.{table});
    try std.testing.expect(std.mem.indexOf(u8, code, "TimeMixin") != null);
}

test "parseOrmCli: tenant-column app_id" {
    const a = [_][]const u8{ "--sql", "s.sql", "--tenant-column", "app_id" };
    const r = parseOrmCli(&a);
    try std.testing.expect(r == .ok);
    try std.testing.expectEqualStrings("app_id", r.ok.opts.tenant_column);
}

test "parseOrmCli: dry-run and force" {
    const a = [_][]const u8{ "--sql", "s.sql", "--out", "mods", "--dry-run", "--force" };
    const r = parseOrmCli(&a);
    try std.testing.expect(r == .ok);
    try std.testing.expectEqualStrings("s.sql", r.ok.sql_path.?);
    try std.testing.expectEqualStrings("mods", r.ok.out_dir);
    try std.testing.expect(r.ok.opts.dry_run);
    try std.testing.expect(r.ok.opts.force);
}

test "parseOrmCli: unknown flag" {
    const a = [_][]const u8{ "--sql", "s.sql", "--bogus" };
    const r = parseOrmCli(&a);
    try std.testing.expect(r == .err_unknown_flag);
    try std.testing.expectEqualStrings("--bogus", r.err_unknown_flag);
}

test "parseOrmCli: backend and module" {
    const a = [_][]const u8{ "--sql", "x.sql", "--backend", "zent", "--module", "foo" };
    const r = parseOrmCli(&a);
    try std.testing.expect(r == .ok);
    try std.testing.expectEqualStrings("zent", r.ok.backend);
    try std.testing.expectEqualStrings("foo", r.ok.forced_module.?);
}

test "parseOrmCli: missing value after --sql" {
    const a = [_][]const u8{"--sql"};
    const r = parseOrmCli(&a);
    try std.testing.expect(r == .err_missing_value);
    try std.testing.expectEqualStrings("--sql", r.err_missing_value);
}

test "parseOrmCli: --sql followed by another flag" {
    const a = [_][]const u8{ "--sql", "--dry-run" };
    const r = parseOrmCli(&a);
    try std.testing.expect(r == .err_missing_value);
    try std.testing.expectEqualStrings("--sql", r.err_missing_value);
}

test "parseOrmCli: missing value after --out" {
    const a = [_][]const u8{ "--sql", "a.sql", "--out" };
    const r = parseOrmCli(&a);
    try std.testing.expect(r == .err_missing_value);
    try std.testing.expectEqualStrings("--out", r.err_missing_value);
}

// The schema tests below hand `parseSqlSchema` an arena, which hides a stranded
// row; this one runs it on the testing allocator itself, failing at every
// allocation point.
test "parseSqlSchema frees every row it built at every allocation point (OOM scan)" {
    const allocator = std.testing.allocator;
    const sql =
        \\CREATE TABLE users (
        \\    id INTEGER PRIMARY KEY,
        \\    name TEXT NOT NULL,
        \\    shop_id INTEGER REFERENCES shops(id)
        \\);
        \\CREATE TABLE shops (
        \\    shop_id INTEGER PRIMARY KEY,
        \\    label TEXT
        \\);
    ;
    const Scan = struct {
        fn run(a: std.mem.Allocator, schema: []const u8) !void {
            const tables = try parseSqlSchema(a, schema);
            defer freeTableDefs(a, tables);
            try std.testing.expectEqual(@as(usize, 2), tables.len);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{sql});
}

test "parseSqlSchema: no CREATE TABLE yields empty list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a, "-- just comments\nSELECT 1;");
    defer {
        for (tables) |t| {
            a.free(t.name);
            for (t.columns) |c| {
                a.free(c.name);
                if (c.comment) |com| a.free(com);
            }
            a.free(t.columns);
        }
        a.free(tables);
    }
    try std.testing.expectEqual(@as(usize, 0), tables.len);
}

test "parseSqlSchema marks every composite primary key column" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a,
        \\CREATE TABLE memberships (
        \\    tenant_id INTEGER NOT NULL,
        \\    user_id INTEGER NOT NULL,
        \\    role TEXT NOT NULL,
        \\    PRIMARY KEY (tenant_id, user_id)
        \\);
    );
    defer freeTableDefs(a, tables);
    try std.testing.expectEqual(@as(usize, 1), tables.len);
    try std.testing.expect(tables[0].columns[0].is_primary_key);
    try std.testing.expect(tables[0].columns[1].is_primary_key);
    try std.testing.expect(!tables[0].columns[2].is_primary_key);
}

test "requireSinglePrimaryKey rejects missing and composite keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const missing = try parseSqlSchema(a, "CREATE TABLE logs (tenant_id INTEGER NOT NULL, message TEXT NOT NULL);");
    defer freeTableDefs(a, missing);
    try std.testing.expectError(error.UnsupportedPrimaryKey, requireSinglePrimaryKey(missing));

    const composite = try parseSqlSchema(a, "CREATE TABLE memberships (tenant_id INTEGER NOT NULL, user_id INTEGER NOT NULL, PRIMARY KEY (tenant_id, user_id));");
    defer freeTableDefs(a, composite);
    try std.testing.expectError(error.UnsupportedPrimaryKey, requireSinglePrimaryKey(composite));

    const ok = try parseSqlSchema(a, "CREATE TABLE products (code TEXT PRIMARY KEY, title TEXT NOT NULL);");
    defer freeTableDefs(a, ok);
    try requireSinglePrimaryKey(ok);
}

test "parseSqlSchema composite primary key ignores ASC and DESC" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a, "CREATE TABLE memberships (tenant_id INTEGER NOT NULL, user_id INTEGER NOT NULL, PRIMARY KEY (tenant_id ASC, user_id DESC));");
    defer freeTableDefs(a, tables);
    try std.testing.expectEqual(@as(usize, 1), tables.len);
    try std.testing.expect(tables[0].columns[0].is_primary_key);
    try std.testing.expect(tables[0].columns[1].is_primary_key);
    try std.testing.expectError(error.UnsupportedPrimaryKey, requireSinglePrimaryKey(tables));
}

test "parseScaffoldArgs rejects option-looking values" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.CliUsage, parseScaffoldArgs(a, &.{ "--sql", "s.sql", "--name", "--force" }));
    try std.testing.expectError(error.CliUsage, parseScaffoldArgs(a, &.{ "--sql", "s.sql", "--name", "okapp", "--out", "--force" }));
    try std.testing.expectError(error.CliUsage, parseScaffoldArgs(a, &.{ "--sql", "--name", "okapp" }));
}

test "generateModuleApi camel json binds loose field names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "tenant_id", .col_type = .int, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "email", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const table = TableDef{ .name = "contacts", .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateModuleApi(a, "contacts", &.{table}, 0, "tenant_id", false, .camel);
    try std.testing.expect(std.mem.indexOf(u8, code, "ctx.bindJsonLoose(ContactsWrite)") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "ctx.bindJson(model.Contacts)") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "ctx.bindJsonLoose(model.Contacts)") == null);
}

test "parseSqlSchema: CREATE TABLE IF NOT EXISTS is a table" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a, "CREATE TABLE IF NOT EXISTS products (id INTEGER PRIMARY KEY, name TEXT);");
    try std.testing.expectEqual(@as(usize, 1), tables.len);
    try std.testing.expectEqualStrings("products", tables[0].name);
    try std.testing.expectEqual(@as(usize, 2), tables[0].columns.len);
}

test "scaffoldSqlDialect follows the DSN scheme, not a path substring" {
    try std.testing.expectEqualStrings("sqlite", scaffoldSqlDialect("/tmp/my_postgres_copy.sqlite"));
    try std.testing.expectEqualStrings("postgres", scaffoldSqlDialect("postgres://u:p@localhost/db"));
    try std.testing.expectEqualStrings("mysql", scaffoldSqlDialect("mysql://u:p@localhost/db"));
}

test "dropSystemScaffoldTables removes agent audit tables" {
    const allocator = std.testing.allocator;
    var tables = try allocator.alloc(TableDef, 2);
    tables[0] = .{
        .name = try allocator.dupe(u8, "ai_agent_run"),
        .columns = try allocator.alloc(ColumnDef, 0),
        .foreign_keys = try allocator.alloc(ForeignKey, 0),
    };
    tables[1] = .{
        .name = try allocator.dupe(u8, "orders"),
        .columns = try allocator.alloc(ColumnDef, 0),
        .foreign_keys = try allocator.alloc(ForeignKey, 0),
    };
    const kept = try dropSystemScaffoldTables(allocator, tables);
    defer freeTableDefs(allocator, kept);
    try std.testing.expectEqual(@as(usize, 1), kept.len);
    try std.testing.expectEqualStrings("orders", kept[0].name);
}

// The schema tests above hand `parseSqlSchema` an arena, which hides a stranded
// row (the arena bounds what is already unreachable). These two run
// `extractForeignKeys` on the testing allocator itself: the first at every
// allocation point, the second on the path that used to strand a `dupe` without
// any allocation failing at all.
test "extractForeignKeys frees every row it built at every allocation point (OOM scan)" {
    const body =
        "id INTEGER PRIMARY KEY, " ++
        "user_id INTEGER NOT NULL REFERENCES users(id), " ++
        "shop_id INTEGER, " ++
        "FOREIGN KEY (shop_id) REFERENCES shops(shop_id), " ++
        "region_id INTEGER REFERENCES regions";
    const Scan = struct {
        fn run(a: std.mem.Allocator, sql: []const u8) !void {
            const fks = try extractForeignKeys(a, sql, 0, sql.len);
            defer freeForeignKeyDefs(a, fks);
            try std.testing.expectEqual(@as(usize, 3), fks.len);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Scan.run, .{body});
}

test "extractForeignKeys strands no column name when a FOREIGN KEY has no REFERENCES" {
    const allocator = std.testing.allocator;
    const sql = "CREATE TABLE t (a INTEGER, FOREIGN KEY (a) NOTHING)";
    const fks = try extractForeignKeys(allocator, sql, 0, sql.len);
    defer allocator.free(fks);
    try std.testing.expectEqual(@as(usize, 0), fks.len);
}

/// Environment probe for the live-database tests below.
///
/// `std.testing.environ` is the block the test runner was handed, so a test reads
/// the same variables `zmodu --from-db` would. The `REDIS_URL`-gated tests in
/// `src/redis/redis.zig` read through `std.c.getenv` because that module links
/// libc; this package does not, so the libc-free `getPosix` walk is used
/// instead. Windows keeps a different block representation, and none of the
/// paths gated here run there.
fn testEnvVar(name: []const u8) ?[]const u8 {
    if (builtin.target.os.tag == .windows) return null;
    const value = std.process.Environ.getPosix(std.testing.environ, name) orelse return null;
    return if (value.len == 0) null else value;
}

/// Run an external CLI and fail on a non-zero exit. The report carries the CLI's
/// own output: "psql exited 1" is useless without its stderr.
fn runDbCli(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    const result = try std.process.run(allocator, io, .{ .argv = argv });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        std.debug.print("zmodu tests: {s} failed: {s}{s}\n", .{ argv[0], result.stdout, result.stderr });
        return error.DatabaseError;
    }
}

fn isSqliteCliAvailable(allocator: std.mem.Allocator, io: std.Io) bool {
    const result = std.process.run(allocator, io, .{ .argv = &.{ "sqlite3", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term == .exited and result.term.exited == 0;
}

/// One SQL statement against a MySQL connection through the `mysql` CLI. The
/// argv contract is `buildMysqlArgv`'s: it hands back the option list *up to
/// and including* `-e`, so the caller appends the query **and nothing else** —
/// a second `-e` is consumed as the first one's statement, the query text
/// slides into the positional slot, and the client parses it as the database
/// name ("ERROR 1049 (42000): Unknown database 'DROP TABLE IF EXISTS
/// zm_introspect_probe'", the mysql live job in CI). `mysql_program` is the
/// injection point the stub test below uses, same as `importSqlToDatabaseWith`.
fn runMysqlQueryWith(allocator: std.mem.Allocator, io: std.Io, conn: DbConnection, sql: []const u8, mysql_program: []const u8) !void {
    var argv = try buildMysqlArgv(allocator, mysql_program, conn.host, conn.port, conn.user, conn.pass, conn.database);
    defer argv.deinit(allocator);
    try argv.push(allocator, sql);
    const result = try runMysqlProcess(allocator, io, argv.args.items, conn.pass);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        std.debug.print("zmodu tests: {s} failed: {s}{s}\n", .{ argv.args.items[0], result.stdout, result.stderr });
        return error.DatabaseError;
    }
}

/// The live round-trip both env-gated database tests run: create a
/// self-referencing probe table through the CLI, introspect through
/// `introspectDatabase` (the real `--from-db` entry point), assert the probe came
/// back with its columns and its foreign key, then drop it again. `dsn` is the
/// value of the env var the caller gated on.
fn liveIntrospectionRoundTrip(allocator: std.mem.Allocator, io: std.Io, dsn: []const u8) !void {
    const probe = "zm_introspect_probe";
    const db = try parseDsn(allocator, dsn);
    // `DbConnection.deinit` is the only place that knows the rule (its doc says
    // why): this call used to carry a hand-rolled copy that skipped a
    // `localhost` host, which is the leak the pg job reported — and the copy here
    // never freed `sqlite_path` at all.
    defer db.deinit(allocator);
    const is_mysql = std.mem.eql(u8, db.driver, "mysql");

    const drop_sql = try allocator.print("DROP TABLE IF EXISTS {s}", .{probe});
    defer allocator.free(drop_sql);
    // MySQL wants the FK declared separately; PostgreSQL takes the inline form.
    const ddl = if (is_mysql)
        try allocator.print("CREATE TABLE {s} (id INT PRIMARY KEY, parent_id INT, FOREIGN KEY (parent_id) REFERENCES {s}(id))", .{ probe, probe })
    else
        try allocator.print("CREATE TABLE {s} (id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES {s}(id))", .{ probe, probe });
    defer allocator.free(ddl);

    const run_postgres = struct {
        fn run(a: std.mem.Allocator, io_: std.Io, conn: DbConnection, sql: []const u8) !void {
            const port_str = try a.print("{d}", .{conn.port});
            defer a.free(port_str);
            const result = try runPsql(a, io_, &.{ "psql", "-h", conn.host, "-p", port_str, "-U", conn.user, "-d", conn.database, "-c", sql }, conn.pass);
            defer a.free(result.stdout);
            defer a.free(result.stderr);
            if (result.term != .exited or result.term.exited != 0) return error.DatabaseError;
        }
    }.run;

    // Register the cleanup **before** the CREATE: a leftover probe would make the
    // next run's `CREATE TABLE` fail (and leave junk in the database), and the
    // initial drop above already made this idempotent, so it can run on every
    // exit path — a failed CREATE included. It also runs when the assertions
    // below fail.
    defer {
        if (is_mysql) {
            runMysqlQueryWith(allocator, io, db, drop_sql, "mysql") catch |err|
                std.debug.print("zmodu tests: probe cleanup failed: {s}\n", .{@errorName(err)});
        } else {
            run_postgres(allocator, io, db, drop_sql) catch |err|
                std.debug.print("zmodu tests: probe cleanup failed: {s}\n", .{@errorName(err)});
        }
    }
    if (is_mysql) {
        try runMysqlQueryWith(allocator, io, db, drop_sql, "mysql");
        try runMysqlQueryWith(allocator, io, db, ddl, "mysql");
    } else {
        try run_postgres(allocator, io, db, drop_sql);
        try run_postgres(allocator, io, db, ddl);
    }
    const tables = try introspectDatabase(io, allocator, dsn);
    defer freeTableDefs(allocator, tables);
    const probe_row = findTable(tables, probe) orelse return error.ProbeTableMissing;
    try std.testing.expectEqual(@as(usize, 2), probe_row.columns.len);
    try std.testing.expectEqual(@as(usize, 1), probe_row.foreign_keys.len);
    try std.testing.expectEqualStrings(probe, probe_row.foreign_keys[0].ref_table);
}

// The leak the pg job reported (`leaked 2 allocations`, both `len: 9 (0x9)`)
// came from the two `parseDsn` calls on that test's path: the CI DSN spells its
// host out as `localhost`, so the host is a *copy* — while every caller's
// hand-rolled free-list skipped a host whose text reads `localhost`, treating it
// as the (borrowed) default. That ownership distinction is the one
// `DbConnection.deinit` now encodes, so it is what this test pins down, on the
// DSNs the two CI jobs actually use.
test "parseDsn/deinit: a spelled-out host is ours even when it reads localhost" {
    const allocator = std.testing.allocator;
    // CI: ZMODU_TEST_PG_URL — the 9-byte buffer that leaked twice per test run.
    var db = try parseDsn(allocator, "postgres://postgres@localhost:5432/postgres");
    defer db.deinit(allocator);
    try std.testing.expectEqualStrings("localhost", db.host);
    try std.testing.expectEqualStrings("postgres", db.user);
    try std.testing.expectEqualStrings("postgres", db.database);
    try std.testing.expectEqual(@as(u16, 5432), db.port);

    // The implicit-host form: here `host` really is the borrowed default, so
    // freeing it would be an invalid free rather than a leak.
    var no_host = try parseDsn(allocator, "postgres://app/orders");
    defer no_host.deinit(allocator);
    try std.testing.expectEqualStrings("localhost", no_host.host);
    try std.testing.expectEqualStrings("app", no_host.user);

    // CI: ZMODU_TEST_MYSQL_URL.
    var my = try parseDsn(allocator, "mysql://root:secret@127.0.0.1:3306/zigzero_test");
    defer my.deinit(allocator);
    try std.testing.expectEqualStrings("secret", my.pass);
    try std.testing.expectEqualStrings("127.0.0.1", my.host);
    try std.testing.expectEqual(@as(u16, 3306), my.port);

    // sqlite: `database` aliases `sqlite_path`, so that buffer has to be
    // released exactly once — twice would be a double free.
    var sq = try parseDsn(allocator, "sqlite:///tmp/zmodu_contract.db");
    defer sq.deinit(allocator);
    try std.testing.expectEqualStrings("sqlite", sq.driver);
    try std.testing.expectEqualStrings("/tmp/zmodu_contract.db", sq.sqlite_path);
    try std.testing.expect(sq.database.ptr == sq.sqlite_path.ptr);

    var sq_rel = try parseDsn(allocator, "sqlite:///db");
    defer sq_rel.deinit(allocator);
    try std.testing.expectEqualStrings("db", sq_rel.sqlite_path);

    var sq_two = try parseDsn(allocator, "sqlite://rel.db");
    defer sq_two.deinit(allocator);
    try std.testing.expectEqualStrings("rel.db", sq_two.sqlite_path);

    var host_port = try parseDsn(allocator, "postgres://localhost:5432/app");
    defer host_port.deinit(allocator);
    try std.testing.expectEqualStrings("localhost", host_port.host);
    try std.testing.expectEqual(@as(u16, 5432), host_port.port);

    var ipv6 = try parseDsn(allocator, "postgresql://u:p@[::1]:5432/appdb");
    defer ipv6.deinit(allocator);
    try std.testing.expectEqualStrings("::1", ipv6.host);
    try std.testing.expectEqual(@as(u16, 5432), ipv6.port);
    try std.testing.expectEqualStrings("appdb", ipv6.database);

    var ipv6_mysql = try parseDsn(allocator, "mysql://root:secret@[::1]:3306/shop");
    defer ipv6_mysql.deinit(allocator);
    try std.testing.expectEqualStrings("::1", ipv6_mysql.host);
    try std.testing.expectEqual(@as(u16, 3306), ipv6_mysql.port);
    try std.testing.expectEqualStrings("shop", ipv6_mysql.database);
    try std.testing.expectEqualStrings("app", host_port.database);
    try std.testing.expectEqualStrings("", host_port.user);
}

// `sqlite3` is an external CLI, so this skips where it is missing instead of
// failing. Where it exists (this laptop, the standard CI images) it exercises the
// real introspection path end to end on the testing allocator: the per-table name
// copies used to be released only by `deinit` of the *list*, which leaked one
// name per table on every call.
test "introspectDatabaseSqlite: real database round-trip (sqlite3 CLI)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!isSqliteCliAvailable(allocator, io)) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buf);
    const db_path = try allocator.print("{s}/schema.db", .{path_buf[0..path_len]});
    defer allocator.free(db_path);

    try runDbCli(allocator, io, &.{ "sqlite3", db_path, "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT);" ++
        "CREATE TABLE orders (id INTEGER PRIMARY KEY, user_id INTEGER REFERENCES users(id));" });

    const tables = try introspectDatabaseSqlite(io, allocator, db_path);
    defer freeTableDefs(allocator, tables);
    try std.testing.expectEqual(@as(usize, 2), tables.len);
    const orders = findTable(tables, "orders") orelse return error.ProbeTableMissing;
    try std.testing.expectEqual(@as(usize, 2), orders.columns.len);
    try std.testing.expectEqual(@as(usize, 1), orders.foreign_keys.len);
    try std.testing.expectEqualStrings("users", orders.foreign_keys[0].ref_table);
    try std.testing.expectEqualStrings("user_id", orders.foreign_keys[0].column_name);
}

// Item-1 regression, no server needed: a stub executable stands in for `mysql`,
// records the argv it was handed (one element per line) and copies its stdin to
// a second file. This pins both halves of the fix the old shape got wrong —
// `--database=<db>` (never a bare positional, which made MySQL stop parsing
// options and answer the appended `-e` with its help text) and the SQL arriving
// on **stdin** (there is no `-e source <file>`, `source` being a client builtin).
//
// The stub is passed by absolute path: the child's `argv[0]` is resolved against
// the PATH the io instance captured once, so PATH injection is not available to
// a test — see `importSqlToDatabaseWith`.
test "importSqlToDatabase: mysql gets --database= on argv and the SQL on stdin" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const dir_path = path_buf[0..dir_len];

    const argv_out = try allocator.print("{s}/argv.txt", .{dir_path});
    defer allocator.free(argv_out);
    const stdin_out = try allocator.print("{s}/stdin.sql", .{dir_path});
    defer allocator.free(stdin_out);
    const stub = try allocator.print("{s}/mysql", .{dir_path});
    defer allocator.free(stub);

    // The output paths come from the temp dir, so no shell quoting is required.
    const script = try allocator.print(
        \\#!/bin/sh
        \\printf '%s\n' "$@" > '{s}'
        \\printf '%s\n' "${{MYSQL_PWD-}}" > '{s}.pwd'
        \\cat > '{s}'
        \\
    , .{ argv_out, argv_out, stdin_out });
    defer allocator.free(script);
    try tmp.dir.writeFile(io, .{ .sub_path = "mysql", .data = script, .flags = .{ .permissions = .executable_file } });

    const sql = "CREATE TABLE widgets (id INT PRIMARY KEY);\nINSERT INTO widgets VALUES (1);\n";
    try importSqlToDatabaseWith(io, allocator, "mysql://root:secret@127.0.0.1:3306/shopdb", sql, stub, "psql");

    // (a) `$@` is the arguments after argv[0] (which the stub executed as), so
    // this is the whole option list: the database must arrive as `--database=…`
    // and no element may be the bare database name.
    const recorded_argv = try std.Io.Dir.cwd().readFileAlloc(io, argv_out, allocator, std.Io.Limit.limited(1 << 20));
    defer allocator.free(recorded_argv);
    try std.testing.expectEqualStrings("-h\n127.0.0.1\n-P\n3306\n-u\nroot\n--database=shopdb\n", recorded_argv);
    try std.testing.expect(std.mem.indexOf(u8, recorded_argv, "secret") == null);
    const pwd_path = try allocator.print("{s}.pwd", .{argv_out});
    defer allocator.free(pwd_path);
    const recorded_pwd = try std.Io.Dir.cwd().readFileAlloc(io, pwd_path, allocator, std.Io.Limit.limited(64));
    defer allocator.free(recorded_pwd);
    try std.testing.expectEqualStrings("secret\n", recorded_pwd);

    // (b) The child read exactly the SQL off its stdin.
    const recorded_stdin = try std.Io.Dir.cwd().readFileAlloc(io, stdin_out, allocator, std.Io.Limit.limited(1 << 20));
    defer allocator.free(recorded_stdin);
    try std.testing.expectEqualStrings(sql, recorded_stdin);
}

// Same stub shape as the mysql test above, aimed at the postgres branch. Its
// value is not the argv pin alone: driving the branch under
// `std.testing.allocator` is what turns a missing `free` on the formatted
// `-p` port string into a red — the defect this test's subject line fixes.
test "importSqlToDatabase: psql gets the script via -f and leaks nothing" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const dir_path = path_buf[0..dir_len];

    const argv_out = try allocator.print("{s}/argv.txt", .{dir_path});
    defer allocator.free(argv_out);
    const pass_out = try allocator.print("{s}/pass.txt", .{dir_path});
    defer allocator.free(pass_out);
    const stub = try allocator.print("{s}/psql", .{dir_path});
    defer allocator.free(stub);

    // The output path comes from the temp dir, so no shell quoting is required.
    const script = try allocator.print(
        \\#!/bin/sh
        \\printf '%s\n' "$@" > '{s}'
        \\printf '%s\n' "${{PGPASSWORD-}}" > '{s}'
        \\
    , .{ argv_out, pass_out });
    defer allocator.free(script);
    try tmp.dir.writeFile(io, .{ .sub_path = "psql", .data = script, .flags = .{ .permissions = .executable_file } });

    const sql = "CREATE TABLE widgets (id INT PRIMARY KEY);\n";
    try importSqlToDatabaseWith(io, allocator, "postgres://app:s3cret@127.0.0.1:5433/shopdb", sql, "mysql", stub);

    // `-f`'s argument is the temp file, whose name the test cannot predict —
    // assert the stable prefix and that the final element starts with `-f`'s
    // payload shape instead of the whole list verbatim.
    const recorded_argv = try std.Io.Dir.cwd().readFileAlloc(io, argv_out, allocator, std.Io.Limit.limited(1 << 20));
    defer allocator.free(recorded_argv);
    var lines = std.mem.splitScalar(u8, recorded_argv, '\n');
    try std.testing.expectEqualStrings("-h", lines.next().?);
    try std.testing.expectEqualStrings("127.0.0.1", lines.next().?);
    try std.testing.expectEqualStrings("-p", lines.next().?);
    try std.testing.expectEqualStrings("5433", lines.next().?);
    try std.testing.expectEqualStrings("-U", lines.next().?);
    try std.testing.expectEqualStrings("app", lines.next().?);
    try std.testing.expectEqualStrings("-d", lines.next().?);
    try std.testing.expectEqualStrings("shopdb", lines.next().?);
    try std.testing.expectEqualStrings("-f", lines.next().?);
    const script_path = lines.next().?;
    try std.testing.expect(std.mem.endsWith(u8, script_path, ".sql"));
    // The stub's printf leaves one trailing newline, hence a final empty item.
    if (lines.next()) |trailing| try std.testing.expectEqualStrings("", trailing);
    try std.testing.expect(lines.next() == null);

    const recorded_pass = try std.Io.Dir.cwd().readFileAlloc(io, pass_out, allocator, std.Io.Limit.limited(64));
    defer allocator.free(recorded_pass);
    try std.testing.expectEqualStrings("s3cret\n", recorded_pass);
}

// The mysql live job's CI red, pinned without a server: the live round-trip's
// query helper once appended its own `-e` behind `buildMysqlArgv`'s trailing
// one, so the client consumed `-e` as the statement and parsed the query text
// as the **database** — "ERROR 1049 (42000): Unknown database 'DROP TABLE IF
// EXISTS zm_introspect_probe'". The stub records argv; the pin is the whole
// list, ending in exactly one `-e` whose argument is the query.
test "runMysqlQueryWith: exactly one -e, and the query is its argument" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const dir_path = path_buf[0..dir_len];

    const argv_out = try allocator.print("{s}/argv.txt", .{dir_path});
    defer allocator.free(argv_out);
    const stub = try allocator.print("{s}/mysql", .{dir_path});
    defer allocator.free(stub);

    const script = try allocator.print(
        \\#!/bin/sh
        \\printf '%s\n' "$@" > '{s}'
        \\
    , .{argv_out});
    defer allocator.free(script);
    try tmp.dir.writeFile(io, .{ .sub_path = "mysql", .data = script, .flags = .{ .permissions = .executable_file } });

    var db = try parseDsn(allocator, "mysql://root:secret@127.0.0.1:3306/zigzero_test");
    defer db.deinit(allocator);
    try runMysqlQueryWith(allocator, io, db, "SELECT 1", stub);

    const recorded_argv = try std.Io.Dir.cwd().readFileAlloc(io, argv_out, allocator, std.Io.Limit.limited(1 << 20));
    defer allocator.free(recorded_argv);
    try std.testing.expectEqualStrings("-h\n127.0.0.1\n-P\n3306\n-u\nroot\n-N\n-B\n--database=zigzero_test\n-e\nSELECT 1\n", recorded_argv);
    try std.testing.expect(std.mem.indexOf(u8, recorded_argv, "secret") == null);
}

// Env-gated, the `REDIS_URL` convention: the variable carries a DSN and the test
// skips when it is absent, so a laptop run verifies nothing and a run with a
// server is the real end-to-end exercise of `psql` + information_schema parsing.
//
//   ZMODU_TEST_PG_URL=postgres://postgres@127.0.0.1:5432/zmodu_test
//
// The introspection passes no password to `psql`, so the server must accept the
// connection without one — the official image's
// `POSTGRES_HOST_AUTH_METHOD=trust`, which is also what a CI service container
// would use.
test "introspectDatabasePostgres: live schema round-trip (ZMODU_TEST_PG_URL)" {
    const dsn = testEnvVar("ZMODU_TEST_PG_URL") orelse return error.SkipZigTest;
    try liveIntrospectionRoundTrip(std.testing.allocator, std.testing.io, dsn);
}

// Same shape, with a DSN that may carry a password (`mysql` gets `-p<pass>`):
//
//   ZMODU_TEST_MYSQL_URL=mysql://root:secret@127.0.0.1:3306/zmodu_test
test "introspectDatabaseMysql: live schema round-trip (ZMODU_TEST_MYSQL_URL)" {
    const dsn = testEnvVar("ZMODU_TEST_MYSQL_URL") orelse return error.SkipZigTest;
    try liveIntrospectionRoundTrip(std.testing.allocator, std.testing.io, dsn);
}

test "stripUtf8BomAndTrimSql" {
    const bom = "\xEF\xBB\xBF";
    const s = bom ++ "  \nCREATE TABLE t (id INT);\n  ";
    const t = stripUtf8BomAndTrimSql(s);
    try std.testing.expect(std.mem.startsWith(u8, t, "CREATE TABLE"));
}

test "pathContainsDotDot" {
    try std.testing.expect(pathContainsDotDot("src/../mods"));
    try std.testing.expect(pathContainsDotDot("..\\x"));
    try std.testing.expect(!pathContainsDotDot("src/modules"));
    try std.testing.expect(!pathContainsDotDot("foo..bar"));
}

test "isSafeModuleDirName" {
    try std.testing.expect(isSafeModuleDirName("user"));
    try std.testing.expect(!isSafeModuleDirName("a/b"));
    try std.testing.expect(!isSafeModuleDirName(".."));
    try std.testing.expect(!isSafeModuleDirName(""));
}

test "manifestKey: keys are relative to the project root" {
    // scaffold: paths are built from project_dir, so the prefix comes off.
    try std.testing.expectEqualStrings("src/main.zig", manifestKey("proj/src/main.zig", "proj").?);
    try std.testing.expectEqualStrings("src/main.zig", manifestKey("./proj/src/main.zig", "./proj").?);
    try std.testing.expectEqualStrings("src/main.zig", manifestKey("/abs/proj/src/main.zig", "/abs/proj").?);
    // orm/add run at the project root, where the path already is the key.
    try std.testing.expectEqualStrings("src/modules/product/model.zig", manifestKey("src/modules/product/model.zig", ".").?);
    try std.testing.expectEqualStrings("src/modules/product/model.zig", manifestKey("./src/modules/product/model.zig", "./").?);
    // Nothing outside the root may be claimed as ours.
    try std.testing.expect(manifestKey("/elsewhere/x.zig", ".") == null);
    try std.testing.expect(manifestKey("other/x.zig", "proj") == null);
    try std.testing.expect(manifestKey("proj", "proj") == null);
}

test "stripLeadingDots drops a leading ./ chain" {
    try std.testing.expectEqualStrings("a/b", stripLeadingDots("./a/b"));
    try std.testing.expectEqualStrings("a/b", stripLeadingDots("././a/b"));
    try std.testing.expectEqualStrings("a/b", stripLeadingDots("a/b"));
}

test "toPascalCase snake_case to PascalCase" {
    const allocator = std.testing.allocator;
    const result = try toPascalCase(allocator, "user_profile");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("UserProfile", result);
}

test "toCamelCase hyphenated to camelCase" {
    const allocator = std.testing.allocator;
    const result = try toCamelCase(allocator, "order-item");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("orderItem", result);
}

test "toSnakeCase hyphen to underscore" {
    const allocator = std.testing.allocator;
    const result = try toSnakeCase(allocator, "user-profile");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("user_profile", result);
}

test "commonTablePrefix finds shared prefix" {
    const tables = &[_]TableDef{
        .{ .name = "order_header", .columns = &.{}, .foreign_keys = &.{} },
        .{ .name = "order_line", .columns = &.{}, .foreign_keys = &.{} },
        .{ .name = "order_payment", .columns = &.{}, .foreign_keys = &.{} },
    };
    const prefix = commonTablePrefix(tables);
    try std.testing.expectEqual(@as(usize, "order_".len), prefix);
}

test "inferModuleName from table list" {
    const allocator = std.testing.allocator;
    const name = try inferModuleName(allocator, "ad_category", 0);
    defer allocator.free(name);
    try std.testing.expectEqualStrings("ad_category", name);
}

test "graph --dot renders a Graphviz digraph (CLI scanner + framework renderer)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/order");
    try tmp.dir.createDirPath(io, "src/modules/user");
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/modules/order/module.zig",
        .data =
        \\pub const info = zmodu.api.Module{
        \\    .name = "order",
        \\    .description = "Order management",
        \\    .dependencies = &.{"user"},
        \\};
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/modules/user/module.zig",
        .data =
        \\pub const info = zmodu.api.Module{
        \\    .name = "user",
        \\    .description = "User management",
        \\    .dependencies = &.{},
        \\};
        ,
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buf);
    const dot = try renderDotGraph(io, allocator, path_buf[0..path_len]);
    defer allocator.free(dot);

    try std.testing.expect(std.mem.indexOf(u8, dot, "digraph") != null);
    try std.testing.expect(std.mem.indexOf(u8, dot, "->") != null);
    try std.testing.expect(std.mem.indexOf(u8, dot, "\"order\" -> \"user\";") != null);

    // A dependency on a module that does not exist is `doctor`'s finding, not a
    // phantom node in the graph — DOT and Mermaid describe the same edges.
    const modules = &[_]audit_mod.ModuleRec{
        .{ .name = "order", .description = "", .deps = &.{ "user", "biling" }, .file = "src/modules/order/module.zig", .info_line = 1 },
        .{ .name = "user", .description = "", .deps = &.{}, .file = "src/modules/user/module.zig", .info_line = 1 },
    };
    const filtered = try dotFromModules(allocator, modules);
    defer allocator.free(filtered);
    try std.testing.expect(std.mem.indexOf(u8, filtered, "biling") == null);
    try std.testing.expect(std.mem.indexOf(u8, filtered, "\"order\" -> \"user\";") != null);
}

test "buildMysqlArgv owns every element and keeps the password off argv" {
    const allocator = std.testing.allocator;
    var argv = try buildMysqlArgv(allocator, "mysql", "127.0.0.1", 3306, "root", "s3cret", "shop");
    defer argv.deinit(allocator);
    // The clone is exercised too: one per query, each owning its own copies.
    var clone = try argv.clone(allocator);
    clone.deinit(allocator);

    const want = [_][]const u8{ "mysql", "-h", "127.0.0.1", "-P", "3306", "-u", "root", "-N", "-B", "--database=shop", "-e" };
    try std.testing.expectEqual(want.len, argv.args.items.len);
    for (want, argv.args.items) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
    // Nothing here may be a bare *positional*: the callers append `-e <query>`
    // behind it, and the client stops option parsing at the first non-option
    // argument — a bare `<db>` makes that query two more positionals, and the
    // client answers with its help text and exit 1 instead of running SQL. (The
    // database is in the list above as `--database=shop`, which is the point.)
    for (argv.args.items) |arg| try std.testing.expect(!std.mem.eql(u8, arg, "shop"));
}

test "buildMysqlArgv: no empty password argument" {
    const allocator = std.testing.allocator;
    var argv = try buildMysqlArgv(allocator, "mysql", "db", 5432, "app", "", "shop");
    defer argv.deinit(allocator);
    for (argv.args.items) |arg| try std.testing.expect(!std.mem.startsWith(u8, arg, "-p"));
}

test "buildMysqlArgv: OOM at any point leaves nothing behind" {
    // `deinit` releases every owned argv element, so the harness can catch any
    // element that the builder fails to hand over.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(allocator: std.mem.Allocator) !void {
            var argv = try buildMysqlArgv(allocator, "mysql", "127.0.0.1", 3306, "root", "s3cret", "shop");
            argv.deinit(allocator);
        }
    }.check, .{});
}

test "groupTablesByModule: OOM at any point leaves nothing behind" {
    // The map owns its keys (and re-keys them for the singular/plural merge), so
    // a key stranded by a refused `getOrPut` only shows up as bytes in versus
    // bytes out.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(allocator: std.mem.Allocator) !void {
            var tables = [_]TableDef{
                .{ .name = "shop_orders", .columns = &.{}, .foreign_keys = &.{} },
                .{ .name = "shop_products", .columns = &.{}, .foreign_keys = &.{} },
                .{ .name = "user_roles", .columns = &.{}, .foreign_keys = &.{} },
            };
            var map = try groupTablesByModule(allocator, &tables);
            freeModuleMap(allocator, &map);
        }
    }.check, .{});
}

test "detectSubsystems: OOM at any point leaves nothing behind" {
    // The incoming map is re-keyed in place, and the returned subsystem map owns
    // its keys plus the copied names in every value list — all separate
    // allocations, so only the byte balance shows a dropped hand-over. The names
    // exercise the plain-subsystem path, the re-key, and the deeper-prefix merge
    // that moves two children under a parent that does not exist yet.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(allocator: std.mem.Allocator) !void {
            var module_map = std.StringHashMap(std.ArrayList(TableDef)).init(allocator);
            defer freeModuleMap(allocator, &module_map);
            for ([_][]const u8{ "shop_order_items", "shop_order_lines", "user", "user_role" }) |name| {
                const key = try allocator.dupe(u8, name);
                errdefer allocator.free(key);
                try module_map.put(key, .empty);
            }

            if (try detectSubsystems(allocator, &module_map)) |subsystems_const| {
                var subsystems = subsystems_const;
                freeSubsystemMap(allocator, &subsystems);
            }
        }
    }.check, .{});
}

test "generateAgentsMd teaches current routes and delivery gates" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];

    const md = try generateAgentsMd(allocator, io, root, "demo");
    defer allocator.free(md);
    try std.testing.expect(std.mem.indexOf(u8, md, "pub const routes") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "mountAll") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "zmodu doctor") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "zmodu harden") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "jwtAuthFromCatalogWithPermissions") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "Built-in sqlx") != null and std.mem.indexOf(u8, md, "(this scaffold)") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, ".meta = .{ .auth = .jwt, .permission =") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "\n\n## IM Module (--with-websocket)") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "registerRoutes") == null);
    try std.testing.expect(std.mem.indexOf(u8, md, "resolve(ctx)") == null);
    try std.testing.expect(std.mem.indexOf(u8, md, "@ptrCast") == null);

    try tmp.dir.createDirPath(io, "src/modules/order");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/order/persistence.zig", .data = "const zent = @import(\"zent\");\n" });
    const zent_md = try generateAgentsMd(allocator, io, root, "demo");
    defer allocator.free(zent_md);
    try std.testing.expect(std.mem.indexOf(u8, zent_md, "Zent (detected in src/)") != null);
}

test "generateAgentSkills writes current coding skills to .agents/skills only" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];

    try generateAgentSkills(io, allocator, root, .{ .force = true });

    const skill_paths = [_][]const u8{
        ".agents/skills/zmodu/SKILL.md",
        ".agents/skills/zmodu-api/SKILL.md",
        ".agents/skills/zmodu-module/SKILL.md",
    };
    for (skill_paths) |rel| {
        const file = try tmp.dir.openFile(io, rel, .{});
        defer file.close(io);
        const size: usize = @intCast(try file.length(io));
        const body = try allocator.alloc(u8, size);
        defer allocator.free(body);
        _ = try file.readPositionalAll(io, body, 0);
        try std.testing.expect(std.mem.indexOf(u8, body, "registerRoutes(&") == null);
        try std.testing.expect(std.mem.indexOf(u8, body, "const s = resolve(ctx)") == null);
        try std.testing.expect(std.mem.indexOf(u8, body, "try group.get") == null);
        if (std.mem.indexOf(u8, rel, "/zmodu/SKILL.md") != null) {
            try std.testing.expect(std.mem.indexOf(u8, body, "pub const routes") != null);
            try std.testing.expect(std.mem.indexOf(u8, body, "zmodu harden") != null);
            try std.testing.expect(std.mem.indexOf(u8, body, "## SQL decision card (built-in sqlx stack)") != null);
            try std.testing.expect(std.mem.indexOf(u8, body, "sql_tenant_column") != null);
            try std.testing.expect(std.mem.indexOf(u8, body, "data.scopedQuery") != null);
            try std.testing.expect(std.mem.indexOf(u8, body, "QueryBuilder.apply") == null);
            try std.testing.expect(std.mem.indexOf(u8, body, "\n\n## Forbidden") != null);
            try std.testing.expect(std.mem.indexOf(u8, body, ".meta = .{ .auth = .jwt, .permission =") != null);
        }
        if (std.mem.indexOf(u8, rel, "zmodu-api") != null) {
            try std.testing.expect(std.mem.indexOf(u8, body, "pub const routes") != null);
        }
        if (std.mem.indexOf(u8, rel, "zmodu-module") != null) {
            try std.testing.expect(std.mem.indexOf(u8, body, "admin.mount") != null);
        }
    }

    // Single canonical skill root: no legacy .claude or .cursor mirror trees.
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(io, ".claude", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(io, ".cursor", .{}));

    // A pure zent source tree gets the zent SQL decision card (no sqlx scopedQuery).
    var ztmp = std.testing.tmpDir(.{});
    defer ztmp.cleanup();
    try ztmp.dir.createDirPath(io, "src/modules/order");
    try ztmp.dir.writeFile(io, .{ .sub_path = "src/modules/order/persistence.zig", .data = "const zent = @import(\"zent\");\n" });
    var zbuf: [std.fs.max_path_bytes]u8 = undefined;
    const zlen = try ztmp.dir.realPath(io, &zbuf);
    try generateAgentSkills(io, allocator, zbuf[0..zlen], .{ .force = true });
    const zskill = try ztmp.dir.readFileAlloc(io, ".agents/skills/zmodu/SKILL.md", allocator, .limited(4 << 20));
    defer allocator.free(zskill);
    try std.testing.expect(std.mem.indexOf(u8, zskill, "## SQL decision card (zent stack)") != null);
    try std.testing.expect(std.mem.indexOf(u8, zskill, "QueryOptions") != null);
    try std.testing.expect(std.mem.indexOf(u8, zskill, "setFields") != null);
    try std.testing.expect(std.mem.indexOf(u8, zskill, "data.scopedQuery") == null);
}

test "skipWhitespaceAndComments: unterminated block comment does not panic" {
    const allocator = std.testing.allocator;
    const tables = try parseSqlSchema(allocator, "/* unterminated comment");
    defer freeTableDefs(allocator, tables);
    try std.testing.expectEqual(@as(usize, 0), tables.len);

    var i: usize = 0;
    skipWhitespaceAndComments("/*", &i);
    try std.testing.expectEqual(@as(usize, 2), i);
}

test "parseSqlSchema: rejects unsafe table and column identifiers" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(
        error.InvalidSqlIdentifier,
        parseSqlSchema(allocator, "CREATE TABLE `../../evil` (id INT PRIMARY KEY);"),
    );
    try std.testing.expectError(
        error.InvalidSqlIdentifier,
        parseSqlSchema(allocator, "CREATE TABLE safe_tbl (`bad\"; //` INT PRIMARY KEY);"),
    );
}

test "groupTablesByModule: singular/plural merge frees removed key and survives OOM" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(allocator: std.mem.Allocator) !void {
            const sql =
                \\CREATE TABLE `order` (id INT PRIMARY KEY);
                \\CREATE TABLE orders (id INT PRIMARY KEY);
            ;
            const tables = try parseSqlSchema(allocator, sql);
            defer freeTableDefs(allocator, tables);
            var map = try groupTablesByModule(allocator, tables);
            defer freeModuleMap(allocator, &map);
            try std.testing.expectEqual(@as(usize, 1), map.count());
            try std.testing.expectEqual(@as(usize, 2), map.get("order").?.items.len);
        }
    }.check, .{});
}

test "parseDsn: OOM cleans up partial allocations" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(allocator: std.mem.Allocator) !void {
            const pg = try parseDsn(allocator, "postgresql://alice:s3cret@db.internal:5432/shop");
            defer pg.deinit(allocator);
            const my = try parseDsn(allocator, "mysql://bob:pw@127.0.0.1:3306/app");
            defer my.deinit(allocator);
        }
    }.check, .{});
}

test "inferModuleDependencies: OOM cleans up without leaking" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(allocator: std.mem.Allocator) !void {
            const sql =
                \\CREATE TABLE orders (
                \\    id INT PRIMARY KEY,
                \\    user_id INT REFERENCES users(id),
                \\    product_id INT REFERENCES products(id)
                \\);
            ;
            const tables = try parseSqlSchema(allocator, sql);
            defer freeTableDefs(allocator, tables);
            const deps = try inferModuleDependencies(allocator, tables, "orders", 0);
            defer allocator.free(deps);
            try std.testing.expect(std.mem.indexOf(u8, deps, "\"users\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, deps, "\"products\"") != null);
        }
    }.check, .{});
}

test "dotFromModules: OOM does not double-free dependencies" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(allocator: std.mem.Allocator) !void {
            const a_deps = [_][]const u8{"b"};
            const b_deps = [_][]const u8{};
            const mods = [_]audit_mod.ModuleRec{
                .{ .name = "a", .description = "A", .deps = &a_deps, .file = "a.zig", .info_line = 1, .is_internal = false },
                .{ .name = "b", .description = "B", .deps = &b_deps, .file = "b.zig", .info_line = 1, .is_internal = false },
            };
            const dot = try dotFromModules(allocator, &mods);
            defer allocator.free(dot);
            try std.testing.expect(std.mem.indexOf(u8, dot, "\"a\" -> \"b\"") != null);
        }
    }.check, .{});
}

test "generateScaffoldMainZig: top-level imports, valid cluster clock, no placeholder keys, freePayload" {
    const allocator = std.testing.allocator;
    const sopts = ScaffoldOpts{
        .sql_path = null,
        .project_name = "demo",
        .out_dir = "demo",
        .force = false,
        .dry_run = true,
        .with_auth = true,
        .with_websocket = true,
        .with_aichat = true,
        .with_agent = true,
        .with_web4 = true,
        .with_cluster = true,
    };
    const code = try generateScaffoldMainZig(allocator, "demo", &.{"order"}, sopts);
    defer allocator.free(code);

    // Plugin imports must be at top-level (before `pub fn main`), not inline inside `main`.
    const main_pos = std.mem.indexOf(u8, code, "pub fn main(").?;
    try std.testing.expect(std.mem.indexOf(u8, code, "const im = @import(\"modules/im/module.zig\");").? < main_pos);
    try std.testing.expect(std.mem.indexOf(u8, code, "const ai_chat = @import(\"modules/ai/chat/module.zig\");").? < main_pos);
    try std.testing.expect(std.mem.indexOf(u8, code, "const ai_agent = @import(\"modules/ai/agent/module.zig\");").? < main_pos);
    try std.testing.expect(std.mem.indexOf(u8, code, "const web4 = @import(\"modules/web4/module.zig\");").? < main_pos);

    // No broken Zig API, no placeholder AI key, no wildcard CORS, JWT payload freed.
    try std.testing.expect(std.mem.indexOf(u8, code, "std.time.epoch.unix") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "zmodu.Time.wallClockSeconds(init.io)") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "sk-change-me") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "cors(.{})") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "defer sec.module.freePayload(claims);") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "return error.MissingJwtSecret;") != null);
}

test "generateAgentModule: enforces tenant_id isolation and fail-closed requireTenant" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];

    try generateAgentModule(io, allocator, root, &.{}, .{ .force = true });

    const mod_code = try tmp.dir.readFileAlloc(io, "src/modules/ai/agent/model.zig", allocator, .limited(1 << 20));
    defer allocator.free(mod_code);
    try std.testing.expect(std.mem.indexOf(u8, mod_code, "pub const sql_tenant_column: ?[]const u8 = \"tenant_id\";") != null);

    const svc_code = try tmp.dir.readFileAlloc(io, "src/modules/ai/agent/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc_code);
    try std.testing.expect(std.mem.indexOf(u8, svc_code, "findByIdForTenant(\"tenant_id\", tenant_id, id)") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc_code, "findPageFilteredForTenant(\"tenant_id\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc_code, "user_id = ?") != null);

    const api_code = try tmp.dir.readFileAlloc(io, "src/modules/ai/agent/api.zig", allocator, .limited(1 << 20));
    defer allocator.free(api_code);
    try std.testing.expect(std.mem.indexOf(u8, api_code, "fn requireTenant(ctx: *http.Context) !?i64") != null);
    try std.testing.expect(std.mem.indexOf(u8, api_code, "defer r.deinit(") != null);
    try std.testing.expect(std.mem.indexOf(u8, api_code, "freeScanned(") != null);
    try std.testing.expect(std.mem.indexOf(u8, api_code, "extractJson(ctx, Body) catch return") == null);
    try std.testing.expect(std.mem.indexOf(u8, svc_code, "result.deinit(allocator)") != null);

    const empty_entities = try tmp.dir.readFileAlloc(io, "src/modules/ai/agent/entities.zig", allocator, .limited(1 << 20));
    defer allocator.free(empty_entities);
    try std.testing.expect(std.mem.indexOf(u8, empty_entities, "pub const specs = [_]zmodu.ai.ops.business.EntitySpec{};") != null);
}

test "with_agent: entities.zig, root.zig, and main.zig wire fail-closed EntitySpec" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];

    var order_cols = [_]ColumnDef{
        .{ .name = "order_id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "tenant_id", .col_type = .int, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "total", .col_type = .float, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "password_hash", .col_type = .string, .nullable = true, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "passwd", .col_type = .string, .nullable = true, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "apiKey", .col_type = .string, .nullable = true, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "SecretKey", .col_type = .string, .nullable = true, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    var currency_cols = [_]ColumnDef{
        .{ .name = "code", .col_type = .string, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "label", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    var sys_cols = [_]ColumnDef{
        .{ .name = "name", .col_type = .string, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
    };
    const tables = [_]TableDef{
        .{ .name = "orders", .columns = &order_cols, .foreign_keys = &.{} },
        .{ .name = "currencies", .columns = &currency_cols, .foreign_keys = &.{} },
        .{ .name = "sqlite_sequence", .columns = &sys_cols, .foreign_keys = &.{} },
    };

    try generateAgentModule(io, allocator, root, &tables, .{ .force = true });

    const entities_code = try tmp.dir.readFileAlloc(io, "src/modules/ai/agent/entities.zig", allocator, .limited(1 << 20));
    defer allocator.free(entities_code);
    try std.testing.expect(std.mem.indexOf(u8, entities_code, "const zmodu = @import(\"zmodu\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, entities_code, "pub const specs = [_]zmodu.ai.ops.business.EntitySpec{") != null);
    // Tenant-scoped table gets tenant_column = "tenant_id", detected PK, and empty writable list.
    const orders_pos = std.mem.indexOf(u8, entities_code, ".table = \"orders\",").?;
    const currencies_pos = std.mem.indexOf(u8, entities_code, ".table = \"currencies\",").?;
    const orders_block = entities_code[orders_pos..currencies_pos];
    try std.testing.expect(std.mem.indexOf(u8, orders_block, ".pk = \"order_id\",") != null);
    try std.testing.expect(std.mem.indexOf(u8, orders_block, ".tenant_column = \"tenant_id\",") != null);
    try std.testing.expect(std.mem.indexOf(u8, orders_block, ".writable = &.{},") != null);
    try std.testing.expect(std.mem.indexOf(u8, orders_block, ".readable = &.{") != null);
    try std.testing.expect(std.mem.indexOf(u8, orders_block, "\"password_hash\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, orders_block, "\"passwd\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, orders_block, "\"apiKey\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, orders_block, "\"SecretKey\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, orders_block, "\"total\"") != null);
    // Table without tenant_id gets tenant_column = null (fail-closed) and empty writable list.
    const currencies_block = entities_code[currencies_pos..];
    try std.testing.expect(std.mem.indexOf(u8, currencies_block, ".pk = \"code\",") != null);
    try std.testing.expect(std.mem.indexOf(u8, currencies_block, ".tenant_column = null,") != null);
    try std.testing.expect(std.mem.indexOf(u8, currencies_block, ".writable = &.{},") != null);
    // System table is excluded.
    try std.testing.expect(std.mem.indexOf(u8, entities_code, "sqlite_sequence") == null);

    // root.zig and module.zig re-export entities.
    const root_code = try tmp.dir.readFileAlloc(io, "src/modules/ai/agent/root.zig", allocator, .limited(1 << 20));
    defer allocator.free(root_code);
    try std.testing.expect(std.mem.indexOf(u8, root_code, "pub const entities = @import(\"entities.zig\");") != null);

    const module_code = try tmp.dir.readFileAlloc(io, "src/modules/ai/agent/module.zig", allocator, .limited(1 << 20));
    defer allocator.free(module_code);
    try std.testing.expect(std.mem.indexOf(u8, module_code, "pub const entities = @import(\"entities.zig\");") != null);

    // main.zig wires registerBusinessSkills with &ai_agent.entities.specs and keeps fail-closed guard.
    const sopts = ScaffoldOpts{
        .sql_path = null,
        .project_name = "demo",
        .out_dir = "demo",
        .force = false,
        .dry_run = true,
        .with_agent = true,
    };
    const main_code = try generateScaffoldMainZig(allocator, "demo", &.{"orders"}, sopts);
    defer allocator.free(main_code);
    try std.testing.expect(std.mem.indexOf(u8, main_code, "try zmodu.ai.ops.business.registerBusinessSkills(&skill_registry, &ai_agent.entities.specs);") != null);
    try std.testing.expect(std.mem.indexOf(u8, main_code, "ai_agent_svc.setGuard(zmodu.ai.Guard.init(.{ .allow = &.{} }));") != null);
    const service_code = try tmp.dir.readFileAlloc(io, "src/modules/ai/agent/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(service_code);
    try std.testing.expect(std.mem.indexOf(u8, service_code, "ctx.backend_ptr = @ptrCast(&self.persistence.backend)") != null);
    try std.testing.expect(std.mem.indexOf(u8, service_code, "wallClockSeconds") != null);
    try std.testing.expect(std.mem.indexOf(u8, service_code, "created_at = 0") == null);
    try std.testing.expect(std.mem.indexOf(u8, service_code, "max_steps_exceeded") != null);
    try std.testing.expect(std.mem.indexOf(u8, main_code, ".mode = .shadow") != null);

    const api_code = try tmp.dir.readFileAlloc(io, "src/modules/ai/agent/api.zig", allocator, .limited(1 << 20));
    defer allocator.free(api_code);
    try std.testing.expect(std.mem.indexOf(u8, api_code, ".permission = \"agent:run\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, api_code, "admin|agent") == null);
    try std.testing.expect(std.mem.indexOf(u8, api_code, "http.extractJson") != null);
    try std.testing.expect(std.mem.indexOf(u8, api_code, "tid <= 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, api_code, "user required") != null);
    try std.testing.expect(std.mem.indexOf(u8, api_code, ".user_id = uid") != null);
    try std.testing.expect(std.mem.indexOf(u8, api_code, "permissionsCsv") != null);
    try std.testing.expect(std.mem.indexOf(u8, service_code, "(ctx.tenant_id orelse 0) <= 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, api_code, "size > 100") != null);
    try std.testing.expect(std.mem.indexOf(u8, service_code, "return audit_err") != null);
    try std.testing.expect(std.mem.indexOf(u8, service_code, "error.TenantRequired") != null);
    const json_pos = std.mem.indexOf(u8, api_code, "http.extractJson").?;
    const query_pos = std.mem.indexOf(u8, api_code, "ctx.queryStr(\"goal\"").?;
    try std.testing.expect(json_pos < query_pos);

    const schema_sql = try tmp.dir.readFileAlloc(io, "src/modules/ai/agent/schema.sql", allocator, .limited(1 << 20));
    defer allocator.free(schema_sql);
    try std.testing.expect(std.mem.indexOf(u8, schema_sql, "CREATE TABLE IF NOT EXISTS ai_agent_run") != null);
    try std.testing.expect(std.mem.indexOf(u8, schema_sql, "CREATE TABLE IF NOT EXISTS ai_agent_step") != null);
    try std.testing.expect(std.mem.indexOf(u8, schema_sql, "/admin-api/ai/agent/run") != null);
    const mysql_schema = try generateAgentSchemaSql(allocator, "mysql");
    defer allocator.free(mysql_schema);
    try std.testing.expect(std.mem.indexOf(u8, mysql_schema, "information_schema.statistics") != null);
    try std.testing.expect(std.mem.indexOf(u8, mysql_schema, "CREATE INDEX IF NOT EXISTS") == null);
    try std.testing.expect(std.mem.indexOf(u8, schema_sql, "INTEGER PRIMARY KEY") != null);

    const pg_sql = try generateAgentSchemaSql(allocator, "postgres");
    defer allocator.free(pg_sql);
    try std.testing.expect(std.mem.indexOf(u8, pg_sql, "BIGSERIAL PRIMARY KEY") != null);
    const mysql_sql = try generateAgentSchemaSql(allocator, "mysql");
    defer allocator.free(mysql_sql);
    try std.testing.expect(std.mem.indexOf(u8, mysql_sql, "AUTO_INCREMENT") != null);

    const auth_opts = ScaffoldOpts{
        .sql_path = null,
        .project_name = "demo",
        .out_dir = "demo",
        .force = false,
        .dry_run = true,
        .with_auth = true,
        .with_agent = true,
    };
    const auth_main = try generateScaffoldMainZig(allocator, "demo", &.{"orders"}, auth_opts);
    defer allocator.free(auth_main);
    try std.testing.expect(std.mem.indexOf(u8, auth_main, "\"agent:run\"") != null);
}

test "generateWeb4Module: CSPRNG invoice id and no use-after-free" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];

    try generateWeb4Module(io, allocator, root, .{ .force = true });

    const svc_code = try tmp.dir.readFileAlloc(io, "src/modules/web4/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc_code);
    try std.testing.expect(std.mem.indexOf(u8, svc_code, "std.Io.randomSecure(self.io, &rand_bytes)") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc_code, "@intFromPtr(self)") == null);
    // Anchor with leading indentation: a bare "defer self.allocator.free(doc);"
    // also matches the correct "errdefer ..." line as a substring.
    try std.testing.expect(std.mem.indexOf(u8, svc_code, "        defer self.allocator.free(doc);") == null);
    try std.testing.expect(std.mem.indexOf(u8, svc_code, "        defer self.allocator.free(inv_id);") == null);

    const api_code = try tmp.dir.readFileAlloc(io, "src/modules/web4/api.zig", allocator, .limited(1 << 20));
    defer allocator.free(api_code);
    try std.testing.expect(std.mem.indexOf(u8, api_code, "defer self.service.freeIdentity(ident);") != null);
    try std.testing.expect(std.mem.indexOf(u8, api_code, "defer self.service.freeInvoice(inv);") != null);
    try std.testing.expect(std.mem.indexOf(u8, api_code, "defer r.deinit(") != null);
}

test "generateAiChatModule: dupes recalled memories and frees PageResult" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];

    try generateAiChatModule(io, allocator, root, .{ .force = true });

    const svc_code = try tmp.dir.readFileAlloc(io, "src/modules/ai/chat/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc_code);
    try std.testing.expect(std.mem.indexOf(u8, svc_code, "recallBlockAlloc") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc_code, "recall(self.allocator, \"user:pref\", 0, 0)") == null);
    try std.testing.expect(std.mem.indexOf(u8, svc_code, "defer page.deinit(self.persistence.backend.allocator);") != null);

    const api_code = try tmp.dir.readFileAlloc(io, "src/modules/ai/chat/api.zig", allocator, .limited(1 << 20));
    defer allocator.free(api_code);
    try std.testing.expect(std.mem.indexOf(u8, api_code, "defer r.deinit(self.service.persistence.backend.allocator);") != null);
}

test "generateImModule: binds from_user_id from JWT and frees PageResult" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];

    try generateImModule(io, allocator, root, .{ .force = true });

    const api_code = try tmp.dir.readFileAlloc(io, "src/modules/im/api.zig", allocator, .limited(1 << 20));
    defer allocator.free(api_code);
    try std.testing.expect(std.mem.indexOf(u8, api_code, "msg.from_user_id = user_id;") != null);
    try std.testing.expect(std.mem.indexOf(u8, api_code, "defer result.deinit(self.service.persistence.backend.allocator);") != null);

    const gw_code = try tmp.dir.readFileAlloc(io, "src/modules/im/gateway.zig", allocator, .limited(1 << 20));
    defer allocator.free(gw_code);
    try std.testing.expect(std.mem.indexOf(u8, gw_code, "group.ws(\"im/ws\"") != null);
}

test "safety predicates: reject traversal, dot, unsafe SQL idents and config keys" {
    try std.testing.expect(!isSafeModuleDirName("."));
    try std.testing.expect(!isSafeModuleDirName(".."));
    try std.testing.expect(isSafeModulePath("shop/order"));
    try std.testing.expect(!isSafeModulePath("../evil"));
    try std.testing.expect(!isSafeModulePath("/abs"));
    try std.testing.expect(!isSafeModulePath("a//b"));
    try std.testing.expect(isSafeSqlIdent("orders_2026"));
    try std.testing.expect(!isSafeSqlIdent("1bad"));
    try std.testing.expect(!isSafeSqlIdent("a; DROP TABLE x"));
    try std.testing.expect(isSafeConfigKey("DB_HOST"));
    try std.testing.expect(!isSafeConfigKey("KEY\"; @panic(\"x\")"));
    try std.testing.expect(std.mem.indexOf(u8, module_api_tpl, "ctx.jsonStruct(200, .{ .ok = true })") != null);
}

test "test_api create body uses table columns instead of a hardcoded name" {
    const a = std.testing.allocator;
    var cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = true, .comment = null },
        .{ .name = "email", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "tenant_id", .col_type = .int, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const table = TableDef{ .name = "contacts", .columns = cols[0..], .foreign_keys = &.{} };
    const body = try testApiCreateBody(a, table, "tenant_id", "contacts");
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"email\":\"zmodu@example.com\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"name\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tenant_id\":1") != null);
}

test "scaffold grouped test_api.sh uses stripped table route paths" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    const sql_path = try allocator.print("{s}/shop.sql", .{root});
    defer allocator.free(sql_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "shop.sql",
        .data =
        \\CREATE TABLE shop_order (id INTEGER PRIMARY KEY, name TEXT NOT NULL);
        \\CREATE TABLE shop_orders (id INTEGER PRIMARY KEY, name TEXT NOT NULL);
        \\
        ,
    });
    try cmdScaffold(io, allocator, &.{ "--sql", sql_path, "--name", "shopapp", "--out", root, "--force" });
    const sh_path = try allocator.print("{s}/shopapp/test_api.sh", .{root});
    defer allocator.free(sh_path);
    const sh = try std.Io.Dir.cwd().readFileAlloc(io, sh_path, allocator, .limited(1 << 20));
    defer allocator.free(sh);
    try std.testing.expect(std.mem.indexOf(u8, sh, "$BASE/shop/order/order/create") != null);
    try std.testing.expect(std.mem.indexOf(u8, sh, "$BASE/shop/order/orders/create") != null);
    try std.testing.expect(std.mem.indexOf(u8, sh, "shop_order/create") == null);
}

test "parseSqlSchema skips table-level CHECK constraints" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a,
        \\CREATE TABLE products (
        \\  id INTEGER PRIMARY KEY,
        \\  tenant_id INTEGER NOT NULL,
        \\  price INTEGER NOT NULL,
        \\  CHECK (price > 0)
        \\);
    );
    defer freeTableDefs(a, tables);
    try std.testing.expectEqual(@as(usize, 1), tables.len);
    try std.testing.expectEqual(@as(usize, 3), tables[0].columns.len);
    for (tables[0].columns) |col| {
        try std.testing.expect(!std.ascii.eqlIgnoreCase(col.name, "CHECK"));
    }
}

test "parseSqlSchema accepts schema-qualified table names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a, "CREATE TABLE public.notes (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, title TEXT NOT NULL);");
    defer freeTableDefs(a, tables);
    try std.testing.expectEqual(@as(usize, 1), tables.len);
    try std.testing.expectEqualStrings("notes", tables[0].name);
}

test "parseColumnTypeName maps MEDIUMINT to integer" {
    var i: usize = 0;
    try std.testing.expectEqual(ColumnType.int, parseColumnTypeName("MEDIUMINT", &i));
}

test "parseSqlSchema skips generated columns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a,
        \\CREATE TABLE products (
        \\  id INTEGER PRIMARY KEY,
        \\  tenant_id INTEGER NOT NULL,
        \\  price INTEGER NOT NULL,
        \\  qty INTEGER NOT NULL,
        \\  total INTEGER GENERATED ALWAYS AS (price * qty) STORED
        \\);
    );
    defer freeTableDefs(a, tables);
    try std.testing.expectEqual(@as(usize, 4), tables[0].columns.len);
    for (tables[0].columns) |col| {
        try std.testing.expect(!std.mem.eql(u8, col.name, "total"));
    }
}

test "requireIntegerTenantColumn rejects a TEXT tenant column" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a, "CREATE TABLE notes (id INTEGER PRIMARY KEY, tenant_id TEXT NOT NULL, title TEXT NOT NULL);");
    defer freeTableDefs(a, tables);
    try std.testing.expectError(error.UnsupportedTenantColumn, requireIntegerTenantColumn(tables, "tenant_id"));
}

test "generateModuleService quotes a Zig keyword tenant column" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "error", .col_type = .int, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "title", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const table = TableDef{ .name = "notes", .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateModuleService(a, "notes", &.{table}, 0, false, false, "error");
    try std.testing.expect(std.mem.indexOf(u8, code, "scoped.@\"error\" = tenant_id;") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "scoped.error = tenant_id;") == null);
}

test "sqliteQuoteIdent quotes reserved table names" {
    const quoted = try sqliteQuoteIdent(std.testing.allocator, "order");
    defer std.testing.allocator.free(quoted);
    try std.testing.expectEqualStrings("\"order\"", quoted);
}

test "renderMigrationSql quotes reserved identifiers" {
    const allocator = std.testing.allocator;
    var old_cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "total", .col_type = .int, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    var new_cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "total", .col_type = .int, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "group", .col_type = .string, .nullable = true, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const old_tables = [_]TableDef{.{ .name = "order", .columns = old_cols[0..], .foreign_keys = &.{} }};
    const new_tables = [_]TableDef{.{ .name = "order", .columns = new_cols[0..], .foreign_keys = &.{} }};
    var note_change = [_]sql_diff.ColumnChange{.{
        .column_name = "group",
        .change_type = .added,
        .old_type = null,
        .new_type = "TEXT",
    }};
    const diffs = [_]sql_diff.TableDiff{.{
        .table_name = "order",
        .change_type = .modified,
        .column_changes = &note_change,
    }};
    const sql = try renderMigrationSql(allocator, &old_tables, &new_tables, &diffs);
    defer allocator.free(sql);
    try std.testing.expect(std.mem.indexOf(u8, sql, "ALTER TABLE \"order\" ADD COLUMN \"group\"") != null);
}

test "moduleBindName suffixes Zig reserved module names" {
    const bind = try moduleBindName(std.testing.allocator, "error");
    defer std.testing.allocator.free(bind);
    try std.testing.expectEqualStrings("error_mod", bind);
}

test "parseSqlSchema keeps columns whose names start with constraint keywords" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a,
        \\CREATE TABLE unique_id_t (
        \\  id INTEGER PRIMARY KEY,
        \\  unique_id INTEGER NOT NULL,
        \\  key TEXT NOT NULL,
        \\  keyboard TEXT NOT NULL,
        \\  foreign_key INTEGER NOT NULL,
        \\  index INTEGER NOT NULL,
        \\  title TEXT NOT NULL
        \\);
    );
    defer freeTableDefs(a, tables);
    try std.testing.expectEqual(@as(usize, 1), tables.len);
    try std.testing.expectEqual(@as(usize, 7), tables[0].columns.len);
    try std.testing.expectEqualStrings("unique_id", tables[0].columns[1].name);
    try std.testing.expectEqualStrings("key", tables[0].columns[2].name);
    try std.testing.expectEqualStrings("keyboard", tables[0].columns[3].name);
}

test "parseSqlSchema skips SPATIAL INDEX table clauses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a,
        \\CREATE TABLE spatial_t (
        \\  id INTEGER PRIMARY KEY,
        \\  loc TEXT NOT NULL,
        \\  SPATIAL INDEX idx_loc (loc)
        \\);
    );
    defer freeTableDefs(a, tables);
    try std.testing.expectEqual(@as(usize, 2), tables[0].columns.len);
    for (tables[0].columns) |col| {
        try std.testing.expect(!std.ascii.eqlIgnoreCase(col.name, "SPATIAL"));
    }
}

test "parseSqlSchema accepts GLOBAL TEMPORARY and OR REPLACE tables" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const global_tables = try parseSqlSchema(a, "CREATE GLOBAL TEMPORARY TABLE gtemp (id INTEGER PRIMARY KEY, title TEXT NOT NULL);");
    defer freeTableDefs(a, global_tables);
    try std.testing.expectEqual(@as(usize, 1), global_tables.len);
    try std.testing.expectEqualStrings("gtemp", global_tables[0].name);

    const replace_tables = try parseSqlSchema(a, "CREATE OR REPLACE TABLE replaced (id INTEGER PRIMARY KEY, title TEXT NOT NULL);");
    defer freeTableDefs(a, replace_tables);
    try std.testing.expectEqual(@as(usize, 1), replace_tables.len);
    try std.testing.expectEqualStrings("replaced", replace_tables[0].name);
}

test "zigFieldName quotes opaque and align columns" {
    const opaque_name = try zigFieldName(std.testing.allocator, "opaque");
    defer std.testing.allocator.free(opaque_name);
    try std.testing.expectEqualStrings("@\"opaque\"", opaque_name);
    const align_name = try zigFieldName(std.testing.allocator, "align");
    defer std.testing.allocator.free(align_name);
    try std.testing.expectEqualStrings("@\"align\"", align_name);
}

test "requireIntegerTenantColumn rejects a DATETIME tenant column" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a, "CREATE TABLE notes (id INTEGER PRIMARY KEY, tenant_id DATETIME NOT NULL, title TEXT NOT NULL);");
    defer freeTableDefs(a, tables);
    try std.testing.expectError(error.UnsupportedTenantColumn, requireIntegerTenantColumn(tables, "tenant_id"));
}

test "parseColumnTypeName maps DEC to float" {
    var i: usize = 0;
    try std.testing.expectEqual(ColumnType.float, parseColumnTypeName("DEC", &i));
}

test "parseSqlSchema accepts CREATE TEMP TABLE and quoted schema names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const temp_tables = try parseSqlSchema(a, "CREATE TEMP TABLE temp_notes (id INTEGER PRIMARY KEY, title TEXT NOT NULL);");
    defer freeTableDefs(a, temp_tables);
    try std.testing.expectEqual(@as(usize, 1), temp_tables.len);
    try std.testing.expectEqualStrings("temp_notes", temp_tables[0].name);

    const quoted = try parseSqlSchema(a, "CREATE TABLE \"public\".\"quoted_widgets\" (id INTEGER PRIMARY KEY, title TEXT NOT NULL);");
    defer freeTableDefs(a, quoted);
    try std.testing.expectEqual(@as(usize, 1), quoted.len);
    try std.testing.expectEqualStrings("quoted_widgets", quoted[0].name);
}

test "parseSqlSchema ignores comments that contain commas" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a,
        \\CREATE TABLE notes (
        \\  id INTEGER PRIMARY KEY, -- see ticket, extra
        \\  title TEXT NOT NULL
        \\);
    );
    defer freeTableDefs(a, tables);
    try std.testing.expectEqual(@as(usize, 2), tables[0].columns.len);
    try std.testing.expectEqualStrings("title", tables[0].columns[1].name);
}

test "parseSqlSchema ignores PRIMARY KEY text inside DEFAULT strings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a, "CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT DEFAULT 'PRIMARY KEY');");
    defer freeTableDefs(a, tables);
    try std.testing.expectEqualStrings("id", tables[0].columns[0].name);
    try std.testing.expect(tables[0].columns[0].is_primary_key);
    try std.testing.expect(!tables[0].columns[1].is_primary_key);
}

test "parseSqlSchema skips INDEX USING BTREE clauses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a,
        \\CREATE TABLE notes (
        \\  id INTEGER PRIMARY KEY,
        \\  title TEXT NOT NULL,
        \\  INDEX idx_title USING BTREE (title)
        \\);
    );
    defer freeTableDefs(a, tables);
    try std.testing.expectEqual(@as(usize, 2), tables[0].columns.len);
}

test "parseSqlSchema skips SQLite generated columns declared with AS" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a, "CREATE TABLE notes (id INTEGER PRIMARY KEY, price INTEGER NOT NULL, qty INTEGER NOT NULL, total INTEGER AS (price * qty) STORED);");
    defer freeTableDefs(a, tables);
    try std.testing.expectEqual(@as(usize, 3), tables[0].columns.len);
    for (tables[0].columns) |col| {
        try std.testing.expect(!std.mem.eql(u8, col.name, "total"));
    }
}

test "parseSqlSchema ignores NOT NULL text inside COMMENT strings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a, "CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT COMMENT 'NOT NULL');");
    defer freeTableDefs(a, tables);
    try std.testing.expect(tables[0].columns[1].nullable);
}

test "parseSqlSchema rejects CREATE TABLE AS SELECT instead of dropping it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.CreateTableAsSelectUnsupported, parseSqlSchema(a,
        \\CREATE TABLE src (id INTEGER PRIMARY KEY, title TEXT NOT NULL);
        \\CREATE TABLE dst AS SELECT * FROM src;
    ));
}

test "parseSqlSchema keeps CHARACTER NOT NULL required" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a, "CREATE TABLE notes (id INTEGER PRIMARY KEY, code CHARACTER NOT NULL);");
    defer freeTableDefs(a, tables);
    try std.testing.expect(!tables[0].columns[1].nullable);
}

test "parseSqlSchema ignores CREATE TABLE text inside string literals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a,
        \\CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL);
        \\INSERT INTO notes(id, body) VALUES (1, 'CREATE TABLE ghost (gid INTEGER PRIMARY KEY, x TEXT NOT NULL);');
    );
    defer freeTableDefs(a, tables);
    try std.testing.expectEqual(@as(usize, 1), tables.len);
    try std.testing.expectEqualStrings("notes", tables[0].name);
}

test "introspectDatabaseSqlite marks composite primary key columns" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!isSqliteCliAvailable(allocator, io)) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buf);
    const db_path = try allocator.print("{s}/composite.db", .{path_buf[0..path_len]});
    defer allocator.free(db_path);

    try runDbCli(allocator, io, &.{ "sqlite3", db_path, "CREATE TABLE memberships (tenant_id INTEGER NOT NULL, user_id INTEGER NOT NULL, role TEXT, PRIMARY KEY (tenant_id, user_id));" });

    const tables = try introspectDatabaseSqlite(io, allocator, db_path);
    defer freeTableDefs(allocator, tables);
    try std.testing.expectEqual(@as(usize, 1), tables.len);
    var pk_count: usize = 0;
    for (tables[0].columns) |col| {
        if (col.is_primary_key) pk_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), pk_count);
    try std.testing.expectError(error.UnsupportedPrimaryKey, requireSinglePrimaryKey(tables));
}

test "parseSqlSchema keeps NOT NULL split across a newline required" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a, "CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT NOT\nNULL);");
    defer freeTableDefs(a, tables);
    try std.testing.expect(!tables[0].columns[1].nullable);
}

test "parseSqlSchema ignores CREATE TABLE text inside dollar quotes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a,
        \\CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL);
        \\INSERT INTO notes(id, body) VALUES (1, $$CREATE TABLE ghost (gid INTEGER PRIMARY KEY, x TEXT NOT NULL);$$);
    );
    defer freeTableDefs(a, tables);
    try std.testing.expectEqual(@as(usize, 1), tables.len);
    try std.testing.expectEqualStrings("notes", tables[0].name);
}

test "extractForeignKeys reads REFERENCES table (col) with a space before the paren" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a,
        \\CREATE TABLE users (uid INTEGER PRIMARY KEY, name TEXT NOT NULL);
        \\CREATE TABLE posts (id INTEGER PRIMARY KEY, user_id INTEGER REFERENCES users (uid), title TEXT NOT NULL);
    );
    defer freeTableDefs(a, tables);
    const posts = findTable(tables, "posts") orelse return error.ProbeTableMissing;
    try std.testing.expectEqual(@as(usize, 1), posts.foreign_keys.len);
    try std.testing.expectEqualStrings("users", posts.foreign_keys[0].ref_table);
    try std.testing.expectEqualStrings("uid", posts.foreign_keys[0].ref_column);
    try std.testing.expectEqualStrings("user_id", posts.foreign_keys[0].column_name);
}

test "extractForeignKeys keeps the column name when REFERENCES has no NOT NULL" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a,
        \\CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT NOT NULL);
        \\CREATE TABLE posts (id INTEGER PRIMARY KEY, user_id INTEGER REFERENCES users(id), title TEXT NOT NULL);
    );
    defer freeTableDefs(a, tables);
    const posts = findTable(tables, "posts") orelse return error.ProbeTableMissing;
    try std.testing.expectEqual(@as(usize, 1), posts.foreign_keys.len);
    try std.testing.expectEqualStrings("user_id", posts.foreign_keys[0].column_name);
    try std.testing.expectEqualStrings("users", posts.foreign_keys[0].ref_table);
}

test "extractForeignKeys uses the table name from schema-qualified REFERENCES" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a,
        \\CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT NOT NULL);
        \\CREATE TABLE posts (id INTEGER PRIMARY KEY, user_id INTEGER REFERENCES public.users(id), title TEXT NOT NULL);
    );
    defer freeTableDefs(a, tables);
    const posts = findTable(tables, "posts") orelse return error.ProbeTableMissing;
    try std.testing.expectEqual(@as(usize, 1), posts.foreign_keys.len);
    try std.testing.expectEqualStrings("users", posts.foreign_keys[0].ref_table);
}

test "parseSqlSchema keeps a column whose DEFAULT uses a MySQL escaped quote" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a, "CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT NOT NULL DEFAULT 'it\\'s');");
    defer freeTableDefs(a, tables);
    try std.testing.expectEqual(@as(usize, 2), tables[0].columns.len);
    try std.testing.expectEqualStrings("title", tables[0].columns[1].name);
    try std.testing.expect(!tables[0].columns[1].nullable);
}

test "generateModuleApi omits secret columns from list get and create responses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "tenant_id", .col_type = .int, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "email", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "password_hash", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const table = TableDef{ .name = "users", .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateModuleApi(a, "users", &.{table}, 0, "tenant_id", true, .snake);
    try std.testing.expect(std.mem.indexOf(u8, code, "UsersPublic") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "try R.wrapList(ctx, result);") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "try R.wrapOk(ctx, entity);") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "try R.wrapOk(ctx, created);") == null);
}

test "generateModuleService update pins the tenant column from the caller" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "tenant_id", .col_type = .int, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "name", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const scoped = TableDef{ .name = "customers", .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateModuleService(a, "customers", &.{scoped}, 0, false, false, "tenant_id");
    try std.testing.expect(std.mem.indexOf(u8, code, "        var scoped = entity;\n        scoped.tenant_id = tenant_id;\n        const rows = try repo.updateForTenant(\"tenant_id\", tenant_id, scoped);") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "repo.updateForTenant(\"tenant_id\", tenant_id, entity)") == null);
}

test "generateScaffoldMainZig skips only health probes, not a health module" {
    const a = std.testing.allocator;
    const names = [_][]const u8{"health"};
    const code = try generateScaffoldMainZig(a, "demo", &names, .{
        .sql_path = null,
        .project_name = "demo",
        .out_dir = ".",
        .force = false,
        .dry_run = false,
        .with_auth = true,
    });
    defer a.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "\"admin-api/health/live\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "\"admin-api/health/ready\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "\"admin-api/health\"") == null);
}

test "scaffold refuses app_id tables when tenant column is tenant_id" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    const sql_path = try allocator.print("{s}/shop.sql", .{root});
    defer allocator.free(sql_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "shop.sql",
        .data =
        \\CREATE TABLE shop_orders (id INTEGER PRIMARY KEY, app_id INTEGER NOT NULL, name TEXT NOT NULL);
        \\
        ,
    });
    try std.testing.expectError(error.AmbiguousTenantColumn, cmdScaffold(io, allocator, &.{ "--sql", sql_path, "--name", "shopapp", "--out", root, "--force" }));
}

test "generateModuleApi omits pwd_hash and token_hash from public responses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "name", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "pwd_hash", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "token_hash", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "api_key", .col_type = .string, .nullable = true, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const table = TableDef{ .name = "users", .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateModuleApi(a, "users", &.{table}, 0, "tenant_id", true, .snake);
    try std.testing.expect(std.mem.indexOf(u8, code, "UsersPublic") != null);
    const public_start = std.mem.indexOf(u8, code, "const UsersPublic = struct {") orelse return error.MissingPublicStruct;
    const public_end = std.mem.indexOfPos(u8, code, public_start, "};") orelse return error.MissingPublicStruct;
    const public_block = code[public_start..public_end];
    try std.testing.expect(std.mem.indexOf(u8, public_block, "pwd_hash") == null);
    try std.testing.expect(std.mem.indexOf(u8, public_block, "token_hash") == null);
    try std.testing.expect(std.mem.indexOf(u8, public_block, "api_key") == null);
}

test "parseSqlSchema keeps a dollar-quoted default that contains a comma" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a, "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT DEFAULT $tag$a,b$tag$, extra TEXT);");
    defer freeTableDefs(a, tables);
    try std.testing.expectEqual(@as(usize, 3), tables[0].columns.len);
    try std.testing.expectEqualStrings("body", tables[0].columns[1].name);
    try std.testing.expectEqualStrings("extra", tables[0].columns[2].name);
}

test "parseSqlSchema ignores PRIMARY KEY inside a dollar-quoted default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a, "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT DEFAULT $tag$PRIMARY KEY (body)$tag$);");
    defer freeTableDefs(a, tables);
    try std.testing.expect(tables[0].columns[0].is_primary_key);
    try std.testing.expect(!tables[0].columns[1].is_primary_key);
    try requireSinglePrimaryKey(tables);
}

test "parseTestArgs rejects an option-looking --out value" {
    var buf: [256]u8 = undefined;
    switch (parseTestArgs(&.{ "orders", "--out", "--dry-run" }, &buf)) {
        .usage => |msg| try std.testing.expect(std.mem.indexOf(u8, msg, "--out") != null),
        .ok => return error.ExpectedUsage,
    }
}

test "parseSqlSchema does not treat CHECK (IS NOT NULL) as column NOT NULL" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a, "CREATE TABLE notes (id INTEGER PRIMARY KEY, qty INTEGER CHECK (qty IS NOT NULL));");
    defer freeTableDefs(a, tables);
    try std.testing.expect(tables[0].columns[1].nullable);
}

test "parseSqlSchema does not treat CHECK DEFAULT_LIMIT as a DEFAULT clause" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a, "CREATE TABLE notes (id INTEGER PRIMARY KEY, amount INTEGER NOT NULL CHECK (amount <= DEFAULT_LIMIT), DEFAULT_LIMIT INTEGER NOT NULL);");
    defer freeTableDefs(a, tables);
    try std.testing.expect(!tables[0].columns[1].has_default);
    try std.testing.expect(!tables[0].columns[1].nullable);
}

test "parseSqlSchema does not treat CHECK UNIQUE_KEY as a UNIQUE constraint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a, "CREATE TABLE notes (id INTEGER PRIMARY KEY, code TEXT NOT NULL CHECK (code <> UNIQUE_KEY), UNIQUE_KEY TEXT NOT NULL);");
    defer freeTableDefs(a, tables);
    try std.testing.expect(!tables[0].columns[1].is_unique);
}

test "parseSqlSchema rejects CREATE TABLE LIKE instead of dropping it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.CreateTableLikeUnsupported, parseSqlSchema(a, "CREATE TABLE src (id INTEGER PRIMARY KEY, name TEXT NOT NULL); CREATE TABLE dst LIKE src;"));
    try std.testing.expectError(error.CreateTableLikeUnsupported, parseSqlSchema(a, "CREATE TABLE dst (LIKE src INCLUDING DEFAULTS INCLUDING CONSTRAINTS INCLUDING INDEXES);"));
}

test "parseSqlSchema rejects schema-qualified tables that collapse to the same name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.DuplicateTableName, parseSqlSchema(a, "CREATE TABLE a.users (id INTEGER PRIMARY KEY, name TEXT NOT NULL); CREATE TABLE b.users (id INTEGER PRIMARY KEY, email TEXT NOT NULL);"));
}

test "extractForeignKeys ignores FOREIGN KEY text inside comments and strings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a,
        \\CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT NOT NULL);
        \\CREATE TABLE orders (id INTEGER PRIMARY KEY, user_id INTEGER NOT NULL -- FOREIGN KEY (user_id) REFERENCES users(id)
        \\);
        \\CREATE TABLE notes (id INTEGER PRIMARY KEY, note TEXT NOT NULL DEFAULT 'FOREIGN KEY (note) REFERENCES users(id)');
    );
    defer freeTableDefs(a, tables);
    const orders = findTable(tables, "orders") orelse return error.ProbeTableMissing;
    const notes = findTable(tables, "notes") orelse return error.ProbeTableMissing;
    try std.testing.expectEqual(@as(usize, 0), orders.foreign_keys.len);
    try std.testing.expectEqual(@as(usize, 0), notes.foreign_keys.len);
}

test "parseSqlSchema rejects ALTER TABLE instead of silently dropping added columns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.AlterTableUnsupported, parseSqlSchema(a, "CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT NOT NULL); ALTER TABLE notes ADD COLUMN body TEXT NOT NULL;"));
}

test "orm refuses a tenant column that the table does not have" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    const sql_path = try allocator.print("{s}/notes.sql", .{root});
    defer allocator.free(sql_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "notes.sql",
        .data = "CREATE TABLE notes (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, title TEXT NOT NULL);\n",
    });
    try std.testing.expectError(error.AmbiguousTenantColumn, cmdOrm(io, allocator, &.{ "--sql", sql_path, "--out", root, "--module", "notes", "--tenant-column", "app_id", "--dry-run" }));
}

test "config rejects unknown flags and option-looking --out values" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    try std.testing.expectError(error.CliUsage, cmdConfig(io, allocator, &.{ "--out", root, "--bogus" }));
    try std.testing.expectError(error.CliUsage, cmdConfig(io, allocator, &.{ "--out", "--keys", "DB_HOST" }));
}

test "scaffold --from-db does not create a missing SQLite file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    const db_path = try allocator.print("{s}/missing.db", .{root});
    defer allocator.free(db_path);
    try std.testing.expectError(error.DatabaseFileMissing, cmdScaffold(io, allocator, &.{ "--from-db", db_path, "--name", "miss", "--out", root, "--dry-run" }));
    tmp.dir.access(io, "missing.db", .{}) catch |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
        return;
    };
    return error.MissingDatabaseWasCreated;
}

test "generateModuleApi omits pin cvv jwt and passphrase from public responses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "name", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "pin", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "cvv", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "jwt", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "passphrase", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const table = TableDef{ .name = "users", .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateModuleApi(a, "users", &.{table}, 0, "tenant_id", true, .snake);
    try std.testing.expect(std.mem.indexOf(u8, code, "UsersPublic") != null);
    const public_start = std.mem.indexOf(u8, code, "const UsersPublic = struct {") orelse return error.MissingPublicStruct;
    const public_end = std.mem.indexOfPos(u8, code, public_start, "};") orelse return error.MissingPublicStruct;
    const public_block = code[public_start..public_end];
    try std.testing.expect(std.mem.indexOf(u8, public_block, "pin") == null);
    try std.testing.expect(std.mem.indexOf(u8, public_block, "cvv") == null);
    try std.testing.expect(std.mem.indexOf(u8, public_block, "jwt") == null);
    try std.testing.expect(std.mem.indexOf(u8, public_block, "passphrase") == null);
}

test "parseSqlSchema marks PRIMARY KEY USING BTREE columns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a, "CREATE TABLE notes (id INTEGER NOT NULL, title TEXT NOT NULL, PRIMARY KEY USING BTREE (id));");
    defer freeTableDefs(a, tables);
    try std.testing.expect(tables[0].columns[0].is_primary_key);
    try requireSinglePrimaryKey(tables);
}

test "parseSqlSchema rejects PARTITION OF instead of dropping the child table" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.PartitionOfUnsupported, parseSqlSchema(a, "CREATE TABLE measurement (id INTEGER PRIMARY KEY, ts TEXT NOT NULL); CREATE TABLE measurement_y2026 PARTITION OF measurement FOR VALUES FROM ('2026-01-01') TO ('2027-01-01');"));
}

test "health rejects an option-looking --out value" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try std.testing.expectError(error.CliUsage, cmdHealth(io, allocator, &.{ "--out", "--dry-run" }));
}

test "parseSqlSchema marks a single-column table UNIQUE constraint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a, "CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT NOT NULL, UNIQUE (email));");
    defer freeTableDefs(a, tables);
    try std.testing.expect(!tables[0].columns[0].is_unique);
    try std.testing.expect(tables[0].columns[1].is_unique);
}

test "optional scaffold modules clamp list pageSize" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    const sql_path = try allocator.print("{s}/notes.sql", .{root});
    defer allocator.free(sql_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "notes.sql",
        .data = "CREATE TABLE notes (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, title TEXT NOT NULL);\n",
    });
    try cmdScaffold(io, allocator, &.{ "--sql", sql_path, "--name", "optapp", "--out", root, "--with-aichat", "--with-web4", "--with-websocket", "--force" });

    const chat_path = try allocator.print("{s}/optapp/src/modules/ai/chat/api.zig", .{root});
    defer allocator.free(chat_path);
    const chat = try std.Io.Dir.cwd().readFileAlloc(io, chat_path, allocator, .limited(1 << 20));
    defer allocator.free(chat);
    try std.testing.expect(std.mem.indexOf(u8, chat, "size = @min(size, 100)") != null);
    try std.testing.expect(std.mem.indexOf(u8, chat, "if (size == 0) size = 10") != null);

    const web4_path = try allocator.print("{s}/optapp/src/modules/web4/api.zig", .{root});
    defer allocator.free(web4_path);
    const web4 = try std.Io.Dir.cwd().readFileAlloc(io, web4_path, allocator, .limited(1 << 20));
    defer allocator.free(web4);
    try std.testing.expect(std.mem.indexOf(u8, web4, "size = @min(size, 100)") != null);
    try std.testing.expect(std.mem.indexOf(u8, web4, "if (size == 0) size = 10") != null);

    const im_path = try allocator.print("{s}/optapp/src/modules/im/api.zig", .{root});
    defer allocator.free(im_path);
    const im = try std.Io.Dir.cwd().readFileAlloc(io, im_path, allocator, .limited(2 << 20));
    defer allocator.free(im);
    try std.testing.expect(std.mem.indexOf(u8, im, "size = @min(size, 100)") != null);
    try std.testing.expect(std.mem.indexOf(u8, im, "if (size == 0) size = 10") != null);
}

test "generateModuleApi clamps pageSize" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "title", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const table = TableDef{ .name = "notes", .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateModuleApi(a, "notes", &.{table}, 0, "tenant_id", true, .snake);
    try std.testing.expect(std.mem.indexOf(u8, code, "ctx.queryInt(usize, \"pageSize\", 10)") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "@min(") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "100") != null);
}

test "generateModuleApi omits pin_code cvv2 and cvc from public responses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "email", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "pin_code", .col_type = .string, .nullable = true, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "cvv2", .col_type = .string, .nullable = true, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "cvc", .col_type = .string, .nullable = true, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const table = TableDef{ .name = "users", .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateModuleApi(a, "users", &.{table}, 0, "tenant_id", true, .snake);
    try std.testing.expect(std.mem.indexOf(u8, code, "UsersPublic") != null);
    const public_start = std.mem.indexOf(u8, code, "const UsersPublic = struct {") orelse return error.MissingPublicStruct;
    const public_end = std.mem.indexOfPos(u8, code, public_start, "};") orelse return error.MissingPublicStruct;
    const public_block = code[public_start..public_end];
    try std.testing.expect(std.mem.indexOf(u8, public_block, "pin_code") == null);
    try std.testing.expect(std.mem.indexOf(u8, public_block, "cvv2") == null);
    try std.testing.expect(std.mem.indexOf(u8, public_block, "cvc") == null);
}

test "parseSqlSchema rejects an unclosed CREATE TABLE instead of dropping columns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.UnclosedCreateTable, parseSqlSchema(a, "CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT NOT NULL\nCREATE TABLE other (id INTEGER PRIMARY KEY, body TEXT NOT NULL);"));
}

test "parseSqlSchema accepts a closed CREATE TABLE" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a, "CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT NOT NULL);");
    try std.testing.expectEqual(@as(usize, 1), tables.len);
    try std.testing.expectEqualStrings("notes", tables[0].name);
    try std.testing.expectEqual(@as(usize, 2), tables[0].columns.len);
    try std.testing.expectEqualStrings("title", tables[0].columns[1].name);
}

test "introspectDatabaseSqlite keeps a double-quoted default that contains a pipe and a digit" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!isSqliteCliAvailable(allocator, io)) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buf);
    const db_path = try allocator.print("{s}/dquote.db", .{path_buf[0..path_len]});
    defer allocator.free(db_path);
    try runDbCli(allocator, io, &.{ "sqlite3", db_path, "CREATE TABLE items (id INTEGER PRIMARY KEY, code TEXT DEFAULT \"foo|1|bar\");" });

    const tables = try introspectDatabaseSqlite(io, allocator, db_path);
    defer freeTableDefs(allocator, tables);
    try std.testing.expectEqual(@as(usize, 1), tables.len);
    try std.testing.expectEqual(@as(usize, 2), tables[0].columns.len);
    try std.testing.expect(tables[0].columns[0].is_primary_key);
    try std.testing.expect(!tables[0].columns[1].is_primary_key);
    try requireSinglePrimaryKey(tables);
}

test "introspectDatabaseSqlite marks a UNIQUE column" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!isSqliteCliAvailable(allocator, io)) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buf);
    const db_path = try allocator.print("{s}/unique.db", .{path_buf[0..path_len]});
    defer allocator.free(db_path);
    try runDbCli(allocator, io, &.{ "sqlite3", db_path, "CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT NOT NULL UNIQUE, name TEXT NOT NULL);" });

    const tables = try introspectDatabaseSqlite(io, allocator, db_path);
    defer freeTableDefs(allocator, tables);
    try std.testing.expectEqual(@as(usize, 1), tables.len);
    try std.testing.expectEqual(@as(usize, 3), tables[0].columns.len);
    try std.testing.expect(!tables[0].columns[0].is_unique);
    try std.testing.expect(tables[0].columns[1].is_unique);
    try std.testing.expect(!tables[0].columns[2].is_unique);
}

test "introspectDatabaseSqlite keeps a default that contains a pipe and a digit" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!isSqliteCliAvailable(allocator, io)) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buf);
    const db_path = try allocator.print("{s}/pipe.db", .{path_buf[0..path_len]});
    defer allocator.free(db_path);
    try runDbCli(allocator, io, &.{ "sqlite3", db_path, "CREATE TABLE items (id INTEGER PRIMARY KEY, code TEXT DEFAULT 'foo|1|bar');" });

    const tables = try introspectDatabaseSqlite(io, allocator, db_path);
    defer freeTableDefs(allocator, tables);
    try std.testing.expectEqual(@as(usize, 1), tables.len);
    try std.testing.expectEqual(@as(usize, 2), tables[0].columns.len);
    try std.testing.expect(tables[0].columns[0].is_primary_key);
    try std.testing.expect(!tables[0].columns[1].is_primary_key);
    try requireSinglePrimaryKey(tables);
}

test "parseSqlSchema marks a single-column CREATE UNIQUE INDEX" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a,
        \\CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT NOT NULL);
        \\CREATE UNIQUE INDEX users_email_uq ON users (email);
    );
    defer freeTableDefs(a, tables);
    try std.testing.expectEqual(@as(usize, 1), tables.len);
    try std.testing.expect(!tables[0].columns[0].is_unique);
    try std.testing.expect(tables[0].columns[1].is_unique);
}

test "parseSqlSchema maps TINYINT(1) to bool" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a, "CREATE TABLE flags (id INTEGER PRIMARY KEY, active TINYINT(1) NOT NULL, hits TINYINT NOT NULL);");
    defer freeTableDefs(a, tables);
    try std.testing.expectEqual(ColumnType.bool, tables[0].columns[1].col_type);
    try std.testing.expectEqual(ColumnType.int, tables[0].columns[2].col_type);
}

test "generateModuleApi does not bind secret columns from create or update JSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "email", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "password_hash", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const table = TableDef{ .name = "users", .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateModuleApi(a, "users", &.{table}, 0, "tenant_id", true, .snake);
    try std.testing.expect(std.mem.indexOf(u8, code, "ctx.bindJson(model.Users)") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "ctx.bindJson(UsersPublic)") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "fn createUsers") != null);
}

test "introspectDatabaseSqlite fails closed when sqlite3 exits non-zero" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!isSqliteCliAvailable(allocator, io)) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buf);
    const db_path = try allocator.print("{s}/not-a-db.sqlite", .{path_buf[0..path_len]});
    defer allocator.free(db_path);
    const file = try tmp.dir.createFile(io, "not-a-db.sqlite", .{});
    defer file.close(io);
    try file.writeStreamingAll(io, "this is not sqlite");
    try std.testing.expectError(error.DatabaseError, introspectDatabaseSqlite(io, allocator, db_path));
}

test "parseSqlSchema marks PRIMARY KEY USING across CRLF and comments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const crlf = try parseSqlSchema(a, "CREATE TABLE notes (\r\nid INTEGER NOT NULL,\r\ntitle TEXT NOT NULL,\r\nPRIMARY KEY\r\nUSING BTREE (id)\r\n);");
    defer freeTableDefs(a, crlf);
    try std.testing.expect(crlf[0].columns[0].is_primary_key);
    try requireSinglePrimaryKey(crlf);

    const commented = try parseSqlSchema(a, "CREATE TABLE notes (id INTEGER NOT NULL, title TEXT NOT NULL, PRIMARY KEY /*c*/ USING BTREE (id));");
    defer freeTableDefs(a, commented);
    try std.testing.expect(commented[0].columns[0].is_primary_key);
    try requireSinglePrimaryKey(commented);

    const quoted = try parseSqlSchema(a, "CREATE TABLE notes (id INTEGER NOT NULL, title TEXT NOT NULL, PRIMARY KEY USING \"btree\" (id));");
    defer freeTableDefs(a, quoted);
    try std.testing.expect(quoted[0].columns[0].is_primary_key);
    try requireSinglePrimaryKey(quoted);
}

test "test_api create body for a PK-only table does not invent tenant_id" {
    const a = std.testing.allocator;
    var cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = true, .comment = null },
    };
    const table = TableDef{ .name = "tags", .columns = cols[0..], .foreign_keys = &.{} };
    const body = try testApiCreateBody(a, table, "tenant_id", "tags");
    defer a.free(body);
    try std.testing.expectEqualStrings("{}", body);
}

test "scaffold --with-agent documents and reads AI_BASE_URL" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    const sql_path = try allocator.print("{s}/notes.sql", .{root});
    defer allocator.free(sql_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "notes.sql",
        .data = "CREATE TABLE notes (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, title TEXT NOT NULL);\n",
    });
    try cmdScaffold(io, allocator, &.{ "--sql", sql_path, "--name", "agentapp", "--out", root, "--with-agent", "--force" });

    const env_path = try allocator.print("{s}/agentapp/.env.example", .{root});
    defer allocator.free(env_path);
    const env_text = try std.Io.Dir.cwd().readFileAlloc(io, env_path, allocator, .limited(1 << 20));
    defer allocator.free(env_text);
    try std.testing.expect(std.mem.indexOf(u8, env_text, "AI_BASE_URL=") != null);

    const main_path = try allocator.print("{s}/agentapp/src/main.zig", .{root});
    defer allocator.free(main_path);
    const main_text = try std.Io.Dir.cwd().readFileAlloc(io, main_path, allocator, .limited(4 << 20));
    defer allocator.free(main_text);
    try std.testing.expect(std.mem.indexOf(u8, main_text, "AI_BASE_URL") != null);
    try std.testing.expect(std.mem.indexOf(u8, main_text, "AI_ENDPOINT") == null);
}

test "renderMigrationSql uses SQL types and safe NOT NULL adds" {
    const allocator = std.testing.allocator;
    var users_old = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "email", .col_type = .string, .nullable = true, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    var users_new = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "email", .col_type = .int, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const old_tables = [_]TableDef{.{ .name = "users", .columns = &users_old, .foreign_keys = &.{} }};
    const new_tables = [_]TableDef{.{ .name = "users", .columns = &users_new, .foreign_keys = &.{} }};
    var changes = [_]sql_diff.ColumnChange{
        .{ .column_name = "email", .change_type = .type_changed, .old_type = "string", .new_type = "int" },
        .{ .column_name = "email", .change_type = .nullable_changed, .old_type = "nullable", .new_type = "not_null" },
    };
    const diffs = [_]sql_diff.TableDiff{.{
        .table_name = "users",
        .change_type = .modified,
        .column_changes = &changes,
    }};
    const sql = try renderMigrationSql(allocator, &old_tables, &new_tables, &diffs);
    defer allocator.free(sql);
    try std.testing.expect(std.mem.indexOf(u8, sql, "ALTER COLUMN") == null);
    try std.testing.expect(std.mem.indexOf(u8, sql, "review type_changed") != null);
    try std.testing.expect(std.mem.indexOf(u8, sql, "review nullable_changed") != null);

    var added_cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "note", .col_type = .string, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const added_new = [_]TableDef{.{ .name = "users", .columns = &added_cols, .foreign_keys = &.{} }};
    var added = [_]sql_diff.ColumnChange{.{ .column_name = "note", .change_type = .added }};
    const added_diffs = [_]sql_diff.TableDiff{.{
        .table_name = "users",
        .change_type = .modified,
        .column_changes = &added,
    }};
    const added_sql = try renderMigrationSql(allocator, &old_tables, &added_new, &added_diffs);
    defer allocator.free(added_sql);
    try std.testing.expect(std.mem.indexOf(u8, added_sql, "ADD COLUMN") != null);
    const bare_not_null = std.mem.indexOf(u8, added_sql, "NOT NULL") != null and std.mem.indexOf(u8, added_sql, "DEFAULT") == null;
    try std.testing.expect(!bare_not_null);
}

test "parseColumnTypeName maps tinyint(1) from SHOW COLUMNS to bool" {
    var i: usize = 0;
    try std.testing.expectEqual(ColumnType.bool, parseColumnTypeName("tinyint(1)", &i));
}

test "parseDsn rejects a non-numeric port instead of falling back" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidDsn, parseDsn(allocator, "postgresql://u@127.0.0.1:notaport/db"));
    try std.testing.expectError(error.InvalidDsn, parseDsn(allocator, "mysql://root@127.0.0.1:notaport/db"));
    try std.testing.expectError(error.InvalidDsn, parseDsn(allocator, "postgresql://u@[::1]:notaport/db"));
}

test "parseDsn strips query strings from database and sqlite path" {
    const allocator = std.testing.allocator;
    var pg = try parseDsn(allocator, "postgresql://u@127.0.0.1:5432/db?sslmode=disable");
    defer pg.deinit(allocator);
    try std.testing.expectEqualStrings("db", pg.database);

    var my = try parseDsn(allocator, "mysql://root@127.0.0.1:3306/shop?charset=utf8");
    defer my.deinit(allocator);
    try std.testing.expectEqualStrings("shop", my.database);

    var sq = try parseDsn(allocator, "sqlite:////tmp/zmodu_dsn_query.db?mode=ro");
    defer sq.deinit(allocator);
    try std.testing.expectEqualStrings("/tmp/zmodu_dsn_query.db", sq.sqlite_path);
}

test "parseDsn keeps host and port when the DSN has no database path" {
    const allocator = std.testing.allocator;
    var pg = try parseDsn(allocator, "postgresql://u@127.0.0.1:5433");
    defer pg.deinit(allocator);
    try std.testing.expectEqualStrings("127.0.0.1", pg.host);
    try std.testing.expectEqual(@as(u16, 5433), pg.port);

    var my = try parseDsn(allocator, "mysql://root@127.0.0.1:3307");
    defer my.deinit(allocator);
    try std.testing.expectEqualStrings("127.0.0.1", my.host);
    try std.testing.expectEqual(@as(u16, 3307), my.port);
}

test "parseSqlSchema marks UNIQUE INDEX declared before CREATE TABLE" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try parseSqlSchema(a,
        \\CREATE UNIQUE INDEX notes_title_uq ON notes (title);
        \\CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT NOT NULL);
    );
    defer freeTableDefs(a, tables);
    try std.testing.expectEqual(@as(usize, 1), tables.len);
    try std.testing.expect(tables[0].columns[1].is_unique);
}

test "parseSqlSchema rejects incomplete CREATE TABLE IF" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (parseSqlSchema(a, "CREATE TABLE IF users (id INTEGER PRIMARY KEY); CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT);")) |tables| {
        defer freeTableDefs(a, tables);
        return error.TestUnexpectedResult;
    } else |_| {}
}

test "parseSqlSchema rejects CREATE TABLE without a column list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (parseSqlSchema(a, "CREATE TABLE ghost; CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT);")) |tables| {
        defer freeTableDefs(a, tables);
        return error.TestUnexpectedResult;
    } else |_| {}
}

test "graph saas diff migration and ai export-skills reject option-looking flag values" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try std.testing.expectError(error.CliUsage, cmdGraph(io, allocator, &.{ "--out", "--dot" }));
    try std.testing.expectError(error.CliUsage, cmdSaas(io, allocator, &.{ "model.json", "--out", "--dry-run" }));
    try std.testing.expectError(error.CliUsage, cmdDiff(io, allocator, &.{ "a.sql", "b.sql", "--dir", "--dry-run" }));
    try std.testing.expectError(error.CliUsage, cmdMigration(io, allocator, &.{ "add-col", "--dir", "--force" }));
    try std.testing.expectError(error.CliUsage, cmdAi(io, allocator, &.{ "export-skills", "--out", "--json" }));
}

test "renderMigrationSql sqlite dialect does not emit ALTER COLUMN TYPE" {
    const allocator = std.testing.allocator;
    var users_old = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "n", .col_type = .int, .nullable = true, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    var users_new = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "n", .col_type = .string, .nullable = true, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const old_tables = [_]TableDef{.{ .name = "notes", .columns = &users_old, .foreign_keys = &.{} }};
    const new_tables = [_]TableDef{.{ .name = "notes", .columns = &users_new, .foreign_keys = &.{} }};
    var changes = [_]sql_diff.ColumnChange{
        .{ .column_name = "n", .change_type = .type_changed, .old_type = "int", .new_type = "string" },
    };
    const diffs = [_]sql_diff.TableDiff{.{
        .table_name = "notes",
        .change_type = .modified,
        .column_changes = &changes,
    }};
    const sql = try renderMigrationSql(allocator, &old_tables, &new_tables, &diffs);
    defer allocator.free(sql);
    try std.testing.expect(std.mem.indexOf(u8, sql, "ALTER COLUMN") == null);
    try std.testing.expect(std.mem.indexOf(u8, sql, "TYPE") == null);
}

test "generated leftover: aichat conversations are scoped to the caller" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateAiChatModule(io, allocator, path_buf[0..dir_len], .{ .force = true });
    const model = try tmp.dir.readFileAlloc(io, "src/modules/ai/chat/model.zig", allocator, .limited(1 << 20));
    defer allocator.free(model);
    const svc = try tmp.dir.readFileAlloc(io, "src/modules/ai/chat/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc);
    const api = try tmp.dir.readFileAlloc(io, "src/modules/ai/chat/api.zig", allocator, .limited(1 << 20));
    defer allocator.free(api);
    try std.testing.expect(std.mem.indexOf(u8, model, "user_id") != null);
    try std.testing.expect(std.mem.indexOf(u8, model, "tenant_id") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "user_id = ?") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "findPageFilteredForTenant") != null);
    const list_at = std.mem.indexOf(u8, api, "fn listConversations") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, api[list_at..], "userIdInt") != null);
    const msg_at = std.mem.indexOf(u8, api, "fn listMessages") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, api[msg_at..], "ownsConversation") != null or std.mem.indexOf(u8, api[msg_at..], "userIdInt") != null);
    const send_at = std.mem.indexOf(u8, api, "fn sendMessage") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, api[send_at..], "userIdInt") != null);
}

test "generated leftover: IM send requires conversation membership" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateImModule(io, allocator, path_buf[0..dir_len], .{ .force = true });
    const api = try tmp.dir.readFileAlloc(io, "src/modules/im/api.zig", allocator, .limited(1 << 20));
    defer allocator.free(api);
    const send_at = std.mem.indexOf(u8, api, "fn sendMessage") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, api[send_at..], "isParticipant") != null);
}

test "introspectDatabaseMysql keeps DEFAULT_GENERATED timestamp columns" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const probe = std.process.run(allocator, io, .{ .argv = &.{ "mysql", "--version" } }) catch return error.SkipZigTest;
    defer allocator.free(probe.stdout);
    defer allocator.free(probe.stderr);
    if (probe.term != .exited or probe.term.exited != 0) return error.SkipZigTest;

    runDbCli(allocator, io, &.{ "mysql", "-uroot", "-e", "CREATE DATABASE IF NOT EXISTS zmodu_hunt_my" }) catch return error.SkipZigTest;
    try runDbCli(allocator, io, &.{ "mysql", "-uroot", "zmodu_hunt_my", "-e", "DROP TABLE IF EXISTS t_defgen_tdd; CREATE TABLE t_defgen_tdd (id INT PRIMARY KEY, created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP, gen_col INT GENERATED ALWAYS AS (id + 1) STORED);" });
    const tables = introspectDatabaseMysql(io, allocator, "127.0.0.1", 3306, "root", "", "zmodu_hunt_my") catch return error.SkipZigTest;
    defer freeTableDefs(allocator, tables);
    var found_created = false;
    var found_gen = false;
    var found_table = false;
    for (tables) |table| {
        if (!std.mem.eql(u8, table.name, "t_defgen_tdd")) continue;
        found_table = true;
        for (table.columns) |col| {
            if (std.mem.eql(u8, col.name, "created_at")) found_created = true;
            if (std.mem.eql(u8, col.name, "gen_col")) found_gen = true;
        }
    }
    try std.testing.expect(found_table);
    try std.testing.expect(found_created);
    try std.testing.expect(!found_gen);
}

test "parseSqlSchema missing column list frees the table name once" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.CreateTableMissingColumns, parseSqlSchema(allocator, "CREATE TABLE ghost;"));
}

test "parseSqlSchema keeps default literals so diff can see DEFAULT 1 vs 2" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old_tables = try parseSqlSchema(a, "CREATE TABLE notes (id INTEGER PRIMARY KEY, n INTEGER DEFAULT 1);");
    defer freeTableDefs(a, old_tables);
    const new_tables = try parseSqlSchema(a, "CREATE TABLE notes (id INTEGER PRIMARY KEY, n INTEGER DEFAULT 2);");
    defer freeTableDefs(a, new_tables);
    const diffs = try sql_diff.diffTables(a, old_tables, new_tables);
    defer {
        for (diffs) |d| if (d.column_changes.len > 0) a.free(d.column_changes);
        a.free(diffs);
    }
    try std.testing.expectEqual(@as(usize, 1), diffs.len);
}

test "renderMigrationSql sqlite type change is comment-only SQL" {
    const allocator = std.testing.allocator;
    var users_old = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "n", .col_type = .int, .nullable = true, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    var users_new = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "n", .col_type = .string, .nullable = true, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    const old_tables = [_]TableDef{.{ .name = "notes", .columns = &users_old, .foreign_keys = &.{} }};
    const new_tables = [_]TableDef{.{ .name = "notes", .columns = &users_new, .foreign_keys = &.{} }};
    var changes = [_]sql_diff.ColumnChange{
        .{ .column_name = "n", .change_type = .type_changed, .old_type = "int", .new_type = "string" },
    };
    const diffs = [_]sql_diff.TableDiff{.{
        .table_name = "notes",
        .change_type = .modified,
        .column_changes = &changes,
    }};
    const sql = try renderMigrationSql(allocator, &old_tables, &new_tables, &diffs);
    defer allocator.free(sql);
    try std.testing.expect(std.mem.indexOf(u8, sql, "ALTER TABLE") == null);
    try std.testing.expect(std.mem.indexOf(u8, sql, "review type_changed") != null);
}

test "renderMigrationSql writes review SQL for foreign-key-only changes" {
    const allocator = std.testing.allocator;
    var cols = [_]ColumnDef{
        .{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null },
        .{ .name = "user_id", .col_type = .int, .nullable = true, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null },
    };
    var new_fks = [_]ForeignKey{.{ .column_name = "user_id", .ref_table = "users", .ref_column = "id" }};
    const old_tables = [_]TableDef{.{ .name = "posts", .columns = &cols, .foreign_keys = &.{} }};
    const new_tables = [_]TableDef{.{ .name = "posts", .columns = &cols, .foreign_keys = new_fks[0..] }};
    const diffs = [_]sql_diff.TableDiff{.{
        .table_name = "posts",
        .change_type = .modified,
        .column_changes = &.{},
    }};
    const sql = try renderMigrationSql(allocator, &old_tables, &new_tables, &diffs);
    defer allocator.free(sql);
    try std.testing.expect(sql.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, sql, "foreign") != null or std.mem.indexOf(u8, sql, "FOREIGN") != null);
}

test "scaffold with aichat and websocket copies optional tables into project schema" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    try tmp.dir.writeFile(io, .{
        .sub_path = "notes.sql",
        .data = "CREATE TABLE notes (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, title TEXT NOT NULL);\n",
    });
    const sql_path = try allocator.print("{s}/notes.sql", .{root});
    defer allocator.free(sql_path);
    try cmdScaffold(io, allocator, &.{ "--sql", sql_path, "--name", "optchema", "--out", root, "--with-aichat", "--with-websocket", "--force" });
    const schema = try tmp.dir.readFileAlloc(io, "optchema/schema.sql", allocator, .limited(1 << 20));
    defer allocator.free(schema);
    try std.testing.expect(std.mem.indexOf(u8, schema, "ai_conversation") != null);
    try std.testing.expect(std.mem.indexOf(u8, schema, "im_conversation") != null);
}

test "leftover batch3: orm rejects option-looking flag values" {
    const out_json = [_][]const u8{ "--sql", "s.sql", "--out", "--json" };
    const r_out = parseOrmCli(&out_json);
    try std.testing.expect(r_out == .err_missing_value);
    try std.testing.expectEqualStrings("--out", r_out.err_missing_value);

    const out_dash = [_][]const u8{ "--sql", "s.sql", "--out", "-x" };
    const r_dash = parseOrmCli(&out_dash);
    try std.testing.expect(r_dash == .err_missing_value);

    const module_dash = [_][]const u8{ "--sql", "s.sql", "--module", "-notes" };
    const r_mod = parseOrmCli(&module_dash);
    try std.testing.expect(r_mod == .err_missing_value);

    const style_dash = [_][]const u8{ "--sql", "s.sql", "--json-style", "-camel" };
    const r_style = parseOrmCli(&style_dash);
    try std.testing.expect(r_style == .err_missing_value);
}

test "leftover batch3: aichat context is queried by conversation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateAiChatModule(io, allocator, path_buf[0..dir_len], .{ .force = true });
    const svc = try tmp.dir.readFileAlloc(io, "src/modules/ai/chat/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc);
    try std.testing.expect(std.mem.indexOf(u8, svc, "findPage(0, self.max_context)") == null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "findPage(0, 50)") == null);
    const ctx_at = std.mem.indexOf(u8, svc, "pub fn getContext") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, svc[ctx_at..], "WHERE conversation_id = ?") != null);
    const sum_at = std.mem.indexOf(u8, svc, "pub fn summarizeHistory") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, svc[sum_at..], "WHERE conversation_id = ?") != null);
}

test "leftover batch3: from-db copies optional tables into project schema" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!isSqliteCliAvailable(allocator, io)) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    const db_path = try allocator.print("{s}/from.db", .{root});
    defer allocator.free(db_path);
    try runDbCli(allocator, io, &.{ "sqlite3", db_path, "CREATE TABLE notes (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, title TEXT NOT NULL);" });
    try cmdScaffold(io, allocator, &.{ "--from-db", db_path, "--name", "fromopt", "--out", root, "--with-aichat", "--with-websocket", "--with-agent", "--force" });
    const schema = try tmp.dir.readFileAlloc(io, "fromopt/schema.sql", allocator, .limited(1 << 20));
    defer allocator.free(schema);
    try std.testing.expect(std.mem.indexOf(u8, schema, "ai_conversation") != null);
    try std.testing.expect(std.mem.indexOf(u8, schema, "im_conversation") != null);
    try std.testing.expect(std.mem.indexOf(u8, schema, "ai_agent_run") != null);
}

test "leftover batch3: life evolve rejects option-looking version" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try std.testing.expectError(error.CliUsage, cmdLife(io, allocator, &.{ "evolve", "--json", "stolen" }));
    tmp.dir.access(io, ".life/tree/--json.md", .{}) catch |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
        return;
    };
    return error.OptionLookingVersionWasWritten;
}

test "leftover batch5: aichat memory recall is scoped to the caller" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateAiChatModule(io, allocator, path_buf[0..dir_len], .{ .force = true });
    const svc = try tmp.dir.readFileAlloc(io, "src/modules/ai/chat/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc);
    const api = try tmp.dir.readFileAlloc(io, "src/modules/ai/chat/api.zig", allocator, .limited(1 << 20));
    defer allocator.free(api);
    try std.testing.expect(std.mem.indexOf(u8, svc, "recall(self.allocator, \"user:pref\", 0, 0)") == null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "recallBlockAlloc") != null);
    try std.testing.expect(std.mem.indexOf(u8, api, "tenantId()") != null);
}

test "leftover batch6: aichat quota records the caller tenant" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateAiChatModule(io, allocator, path_buf[0..dir_len], .{ .force = true });
    const svc = try tmp.dir.readFileAlloc(io, "src/modules/ai/chat/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc);
    try std.testing.expect(std.mem.indexOf(u8, svc, "q.record(0,") == null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "q.record(tenant_id,") != null);
}

test "leftover batch6: optional module schemas follow sql dialect" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    try generateAiChatModule(io, allocator, root, .{ .force = true, .sql_dialect = "postgres" });
    try generateImModule(io, allocator, root, .{ .force = true, .sql_dialect = "postgres" });
    try generateWeb4Module(io, allocator, root, .{ .force = true, .sql_dialect = "postgres" });
    const chat = try tmp.dir.readFileAlloc(io, "src/modules/ai/chat/schema.sql", allocator, .limited(1 << 20));
    defer allocator.free(chat);
    const im = try tmp.dir.readFileAlloc(io, "src/modules/im/schema.sql", allocator, .limited(1 << 20));
    defer allocator.free(im);
    const web4 = try tmp.dir.readFileAlloc(io, "src/modules/web4/schema.sql", allocator, .limited(1 << 20));
    defer allocator.free(web4);
    try std.testing.expect(std.mem.indexOf(u8, chat, "BIGSERIAL PRIMARY KEY") != null);
    try std.testing.expect(std.mem.indexOf(u8, chat, "INTEGER PRIMARY KEY") == null);
    try std.testing.expect(std.mem.indexOf(u8, im, "BIGSERIAL PRIMARY KEY") != null);
    try std.testing.expect(std.mem.indexOf(u8, web4, "web4_identity") != null);
    try std.testing.expect(std.mem.indexOf(u8, web4, "web4_invoice") != null);
    try std.testing.expect(std.mem.indexOf(u8, web4, "BIGSERIAL PRIMARY KEY") != null);
}

test "leftover batch6: scaffold with-web4 writes web4 tables into project schema" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const sql_path = try allocator.print("{s}/notes.sql", .{path_buf[0..dir_len]});
    defer allocator.free(sql_path);
    {
        const f = try tmp.dir.createFile(io, "notes.sql", .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT NOT NULL);\n");
    }
    const out_dir = try allocator.print("{s}/out", .{path_buf[0..dir_len]});
    defer allocator.free(out_dir);
    try cmdScaffold(io, allocator, &.{ "--sql", sql_path, "--name", "demo", "--out", out_dir, "--with-web4", "--force" });
    const schema = try tmp.dir.readFileAlloc(io, "out/demo/schema.sql", allocator, .limited(1 << 20));
    defer allocator.free(schema);
    try std.testing.expect(std.mem.indexOf(u8, schema, "web4_identity") != null);
    try std.testing.expect(std.mem.indexOf(u8, schema, "web4_invoice") != null);
}

test "leftover batch7: IM can create a conversation the caller belongs to" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateImModule(io, allocator, path_buf[0..dir_len], .{ .force = true });
    const api = try tmp.dir.readFileAlloc(io, "src/modules/im/api.zig", allocator, .limited(1 << 20));
    defer allocator.free(api);
    const svc = try tmp.dir.readFileAlloc(io, "src/modules/im/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc);
    try std.testing.expect(std.mem.indexOf(u8, api, ".{ .method = .POST, .path = \"conversations\", .handler = createConversation }") != null);
    const create_at = std.mem.indexOf(u8, api, "fn createConversation") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, api[create_at..], "userIdInt") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "pub fn createConversation") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "participantRepo") != null);
}

test "leftover batch8: IM websocket inbound frames reach the service" {
    const a = std.testing.allocator;
    const names = [_][]const u8{"order"};
    const code = try generateScaffoldMainZig(a, "demo", &names, .{
        .sql_path = null,
        .project_name = "demo",
        .out_dir = ".",
        .force = false,
        .dry_run = false,
        .with_websocket = true,
        .with_auth = true,
    });
    defer a.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "im_gw.setMsgHandler") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "isParticipant") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "from_user_id") != null);
}

test "leftover batch6: market catalog does not swallow the next flag" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try std.testing.expectEqual(@as(u8, 2), market_mod.run(io, allocator, &.{ "search", "--catalog", "--json" }));
    try std.testing.expectEqual(@as(u8, 2), market_mod.run(io, allocator, &.{ "search", "--index", "--json" }));
    try std.testing.expectEqual(@as(u8, 2), market_mod.run(io, allocator, &.{ "search", "--dir", "--json" }));
}

test "leftover batch9: IM send JSON does not require timestamps" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateImModule(io, allocator, path_buf[0..dir_len], .{ .force = true });
    const model = try tmp.dir.readFileAlloc(io, "src/modules/im/model.zig", allocator, .limited(1 << 20));
    defer allocator.free(model);
    const svc = try tmp.dir.readFileAlloc(io, "src/modules/im/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc);
    try std.testing.expect(std.mem.indexOf(u8, model, "created_at: i64 = 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, model, "updated_at: i64 = 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, model, "from_user_id: u64 = 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "wallClockSeconds") != null);
}

test "leftover batch9: generated aichat wires MemoryStore" {
    const a = std.testing.allocator;
    const names = [_][]const u8{"order"};
    const code = try generateScaffoldMainZig(a, "demo", &names, .{
        .sql_path = null,
        .project_name = "demo",
        .out_dir = ".",
        .force = false,
        .dry_run = false,
        .with_aichat = true,
        .with_auth = true,
    });
    defer a.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "MemoryStore.init") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "ai_chat_svc.setMemory") != null);
}

test "leftover batch10: aichat send remembers the caller preference key" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateAiChatModule(io, allocator, path_buf[0..dir_len], .{ .force = true });
    const svc = try tmp.dir.readFileAlloc(io, "src/modules/ai/chat/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc);
    try std.testing.expect(std.mem.indexOf(u8, svc, "remember(") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "\"user:pref") != null);
}

test "leftover batch11: optional modules stamp wall-clock timestamps" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    try generateAiChatModule(io, allocator, root, .{ .force = true });
    try generateWeb4Module(io, allocator, root, .{ .force = true });
    try generateImModule(io, allocator, root, .{ .force = true });
    const chat = try tmp.dir.readFileAlloc(io, "src/modules/ai/chat/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(chat);
    const web4 = try tmp.dir.readFileAlloc(io, "src/modules/web4/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(web4);
    const im = try tmp.dir.readFileAlloc(io, "src/modules/im/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(im);
    try std.testing.expect(std.mem.indexOf(u8, chat, "wallClockSeconds") != null);
    try std.testing.expect(std.mem.indexOf(u8, chat, "created_at = 0") == null);
    try std.testing.expect(std.mem.indexOf(u8, web4, "wallClockSeconds") != null);
    try std.testing.expect(std.mem.indexOf(u8, web4, "created_at = 0") == null);
    try std.testing.expect(std.mem.indexOf(u8, im, "wallClockSeconds") != null);
    const create_at = std.mem.indexOf(u8, im, "pub fn createConversation") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, im[create_at..], "created_at = 0") == null);
    try std.testing.expect(std.mem.indexOf(u8, im[create_at..], "joined_at = 0") == null);
}

test "leftover batch12: aichat context is chronological and does not duplicate the current turn" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateAiChatModule(io, allocator, path_buf[0..dir_len], .{ .force = true });
    const svc = try tmp.dir.readFileAlloc(io, "src/modules/ai/chat/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc);
    const ctx_at = std.mem.indexOf(u8, svc, "pub fn getContext") orelse return error.TestUnexpectedResult;
    const sum_at = std.mem.indexOf(u8, svc, "pub fn summarizeHistory") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, svc[ctx_at..sum_at], "std.mem.reverse") != null);
    const send_at = std.mem.indexOf(u8, svc, "pub fn send") orelse return error.TestUnexpectedResult;
    const send_body = svc[send_at..ctx_at];
    const insert_at = std.mem.indexOf(u8, send_body, "msg_repo.insert") orelse return error.TestUnexpectedResult;
    const hist_at = std.mem.indexOf(u8, send_body, "getContext") orelse return error.TestUnexpectedResult;
    try std.testing.expect(hist_at < insert_at);
}

test "leftover batch13: IM send updates conversation last_message" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateImModule(io, allocator, path_buf[0..dir_len], .{ .force = true });
    const svc = try tmp.dir.readFileAlloc(io, "src/modules/im/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc);
    const send_at = std.mem.indexOf(u8, svc, "pub fn send") orelse return error.TestUnexpectedResult;
    const part_at = std.mem.indexOf(u8, svc, "pub fn isParticipant") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, svc[send_at..part_at], "touchConversation") != null);
}

test "leftover batch13: CRUD create JSON can omit required timestamps" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.sql", .data = "CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT NOT NULL, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);\n" });
    const sql_path = try std.fmt.allocPrint(allocator, "{s}/notes.sql", .{root});
    defer allocator.free(sql_path);
    try cmdScaffold(io, allocator, &.{ "--sql", sql_path, "--name", "tsapp", "--out", root, "--force" });
    const model = try tmp.dir.readFileAlloc(io, "tsapp/src/modules/notes/model.zig", allocator, .limited(1 << 20));
    defer allocator.free(model);
    try std.testing.expect(std.mem.indexOf(u8, model, "created_at:") != null);
    const created_line_ok = std.mem.indexOf(u8, model, "created_at: i64 = 0") != null or std.mem.indexOf(u8, model, "created_at: ?i64 = null") != null;
    try std.testing.expect(created_line_ok);
}

test "leftover batch14: generated agent API compiles without pointless uid discard" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.sql", .data = "CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT NOT NULL);\n" });
    const sql_path = try std.fmt.allocPrint(allocator, "{s}/notes.sql", .{root});
    defer allocator.free(sql_path);
    try cmdScaffold(io, allocator, &.{ "--sql", sql_path, "--name", "agentuid", "--out", root, "--with-agent", "--force" });
    const api = try tmp.dir.readFileAlloc(io, "agentuid/src/modules/ai/agent/api.zig", allocator, .limited(1 << 20));
    defer allocator.free(api);
    try std.testing.expect(std.mem.indexOf(u8, api, "_ = uid;") == null);
    try std.testing.expect(std.mem.indexOf(u8, api, "uid <= 0") != null);
}

test "leftover batch15: generated agent run history is scoped to caller user" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    try generateAgentModule(io, allocator, root, &.{}, .{ .force = true });
    const api = try tmp.dir.readFileAlloc(io, "src/modules/ai/agent/api.zig", allocator, .limited(1 << 20));
    defer allocator.free(api);
    const svc = try tmp.dir.readFileAlloc(io, "src/modules/ai/agent/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc);
    try std.testing.expect(std.mem.indexOf(u8, api, "getRuns(tid, uid, page, size)") != null);
    try std.testing.expect(std.mem.indexOf(u8, api, "getRun(tid, uid, id)") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "user_id = ?") != null);
}

test "leftover batch17: generated web4 GET identity looks up by user_id" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateWeb4Module(io, allocator, path_buf[0..dir_len], .{ .force = true });
    const svc = try tmp.dir.readFileAlloc(io, "src/modules/web4/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc);
    try std.testing.expect(std.mem.indexOf(u8, svc, "findByIdForTenant(\"tenant_id\", tenant_id, user_id)") == null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "user_id = ?") != null);
}

test "leftover batch18: generated aichat and IM conversations are tenant scoped" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    try generateAiChatModule(io, allocator, root, .{ .force = true });
    try generateImModule(io, allocator, root, .{ .force = true });
    const chat_model = try tmp.dir.readFileAlloc(io, "src/modules/ai/chat/model.zig", allocator, .limited(1 << 20));
    defer allocator.free(chat_model);
    const chat_schema = try tmp.dir.readFileAlloc(io, "src/modules/ai/chat/schema.sql", allocator, .limited(1 << 20));
    defer allocator.free(chat_schema);
    const chat_api = try tmp.dir.readFileAlloc(io, "src/modules/ai/chat/api.zig", allocator, .limited(1 << 20));
    defer allocator.free(chat_api);
    const chat_svc = try tmp.dir.readFileAlloc(io, "src/modules/ai/chat/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(chat_svc);
    const im_model = try tmp.dir.readFileAlloc(io, "src/modules/im/model.zig", allocator, .limited(1 << 20));
    defer allocator.free(im_model);
    const im_schema = try tmp.dir.readFileAlloc(io, "src/modules/im/schema.sql", allocator, .limited(1 << 20));
    defer allocator.free(im_schema);
    const im_api = try tmp.dir.readFileAlloc(io, "src/modules/im/api.zig", allocator, .limited(1 << 20));
    defer allocator.free(im_api);
    const im_svc = try tmp.dir.readFileAlloc(io, "src/modules/im/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(im_svc);
    try std.testing.expect(std.mem.indexOf(u8, chat_model, "tenant_id") != null);
    try std.testing.expect(std.mem.indexOf(u8, chat_schema, "tenant_id") != null);
    try std.testing.expect(std.mem.indexOf(u8, chat_api, "requireTenant") != null);
    try std.testing.expect(std.mem.indexOf(u8, chat_svc, "tenant_id") != null);
    try std.testing.expect(std.mem.indexOf(u8, im_model, "tenant_id") != null);
    try std.testing.expect(std.mem.indexOf(u8, im_schema, "tenant_id") != null);
    try std.testing.expect(std.mem.indexOf(u8, im_api, "requireTenant") != null);
    try std.testing.expect(std.mem.indexOf(u8, im_svc, "tenant_id") != null);
}

test "leftover batch19: generated IM send requires recipient membership" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateImModule(io, allocator, path_buf[0..dir_len], .{ .force = true });
    const api = try tmp.dir.readFileAlloc(io, "src/modules/im/api.zig", allocator, .limited(1 << 20));
    defer allocator.free(api);
    const send_at = std.mem.indexOf(u8, api, "fn sendMessage") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, api[send_at..], "to_user_id") != null);
    try std.testing.expect(std.mem.indexOf(u8, api[send_at..], "isParticipant") != null);
    const first = std.mem.indexOf(u8, api[send_at..], "isParticipant") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, api[send_at + first + 1 ..], "isParticipant") != null);
}

test "leftover batch16: generated agent getRun capture does not shadow run" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateAgentModule(io, allocator, path_buf[0..dir_len], &.{}, .{ .force = true });
    const svc = try tmp.dir.readFileAlloc(io, "src/modules/ai/agent/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc);
    const get_at = std.mem.indexOf(u8, svc, "pub fn getRun") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, svc[get_at..], "|run|") == null);
}

test "leftover batch20: parseDsn keeps a password that contains @" {
    const allocator = std.testing.allocator;
    var pg = try parseDsn(allocator, "postgres://user:p@ss@127.0.0.1:5432/app");
    defer pg.deinit(allocator);
    try std.testing.expectEqualStrings("127.0.0.1", pg.host);
    try std.testing.expectEqualStrings("p@ss", pg.pass);
    try std.testing.expectEqualStrings("app", pg.database);

    var encoded = try parseDsn(allocator, "postgres://user:p%40ss@127.0.0.1:5432/app");
    defer encoded.deinit(allocator);
    try std.testing.expectEqualStrings("127.0.0.1", encoded.host);
    try std.testing.expectEqualStrings("p@ss", encoded.pass);

    var my = try parseDsn(allocator, "mysql://root:p@ss@127.0.0.1:3306/app");
    defer my.deinit(allocator);
    try std.testing.expectEqualStrings("127.0.0.1", my.host);
    try std.testing.expectEqualStrings("p@ss", my.pass);
}

test "leftover batch20: help flags do not upgrade, scaffold saas, or write migrations" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);

    try cmdUpgrade(io, allocator, &.{"--help"}, "");
    try cmdSaas(io, allocator, &.{"--help"});
    try cmdMigration(io, allocator, &.{"--help"});
    tmp.dir.access(io, "src/migrations", .{}) catch |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
        return;
    };
    return error.HelpWroteMigration;
}

test "leftover batch20: missing project dir is not a passing doctor audit harden graph" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const missing = "/tmp/zmodu-batch20-missing-dir-does-not-exist";
    try std.testing.expect(doctor_mod.run(io, allocator, &.{missing}) != 0);
    try std.testing.expect(audit_mod.run(io, allocator, &.{missing}) != 0);
    try std.testing.expect(harden_mod.run(io, allocator, &.{missing}) != 0);
    try std.testing.expectError(error.FileNotFound, cmdGraph(io, allocator, &.{missing}));
}

test "leftover batch20: extra positional dirs are usage errors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try std.testing.expectError(error.CliUsage, cmdGraph(io, allocator, &.{ ".", "extra" }));
    try std.testing.expect(harden_mod.run(io, allocator, &.{ ".", "extra" }) != 0);
}

test "leftover batch20: event and api refuse to overwrite without --force" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.createDirPath(io, "src/events");
    try tmp.dir.createDirPath(io, "src/api");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/events/order.zig", .data = "ORIGINAL EVENT\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/api/users.zig", .data = "ORIGINAL API\n" });

    try std.testing.expectError(error.RefuseOverwrite, cmdEvent(io, allocator, &.{"order"}));
    try std.testing.expectError(error.RefuseOverwrite, cmdApi(io, allocator, &.{"users"}));
    const event = try tmp.dir.readFileAlloc(io, "src/events/order.zig", allocator, .limited(4096));
    defer allocator.free(event);
    const api = try tmp.dir.readFileAlloc(io, "src/api/users.zig", allocator, .limited(4096));
    defer allocator.free(api);
    try std.testing.expectEqualStrings("ORIGINAL EVENT\n", event);
    try std.testing.expectEqualStrings("ORIGINAL API\n", api);
}

test "leftover batch20: new health config --force overwrites existing files" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);

    try tmp.dir.createDirPath(io, "existproj");
    try tmp.dir.writeFile(io, .{ .sub_path = "existproj/build.zig.zon", .data = "ORIGINAL\n" });
    try cmdNew(io, allocator, &.{ "existproj", "--force" });
    const zon = try tmp.dir.readFileAlloc(io, "existproj/build.zig.zon", allocator, .limited(1 << 16));
    defer allocator.free(zon);
    try std.testing.expect(std.mem.indexOf(u8, zon, "ORIGINAL") == null);

    try tmp.dir.createDirPath(io, "src/modules");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/health.zig", .data = "ORIGINAL HEALTH\n" });
    try cmdHealth(io, allocator, &.{"--force"});
    const health = try tmp.dir.readFileAlloc(io, "src/modules/health.zig", allocator, .limited(1 << 16));
    defer allocator.free(health);
    try std.testing.expect(std.mem.indexOf(u8, health, "ORIGINAL HEALTH") == null);

    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/config.zig", .data = "ORIGINAL CONFIG\n" });
    try cmdConfig(io, allocator, &.{ "--force", "--keys", "DB_HOST" });
    const cfg = try tmp.dir.readFileAlloc(io, "src/config.zig", allocator, .limited(1 << 16));
    defer allocator.free(cfg);
    try std.testing.expect(std.mem.indexOf(u8, cfg, "ORIGINAL CONFIG") == null);
}

test "leftover batch20: mcp --help does not start the JSON-RPC server" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try cmdMcp(io, allocator, &.{"--help"});
}

test "leftover batch21: aichat deleteConversation is tenant-scoped" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateAiChatModule(io, allocator, path_buf[0..dir_len], .{});
    const svc = try tmp.dir.readFileAlloc(io, "src/modules/ai/chat/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc);
    const api = try tmp.dir.readFileAlloc(io, "src/modules/ai/chat/api.zig", allocator, .limited(1 << 20));
    defer allocator.free(api);
    try std.testing.expect(std.mem.indexOf(u8, svc, "deleteByIdReturning(id)") == null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "deleteForTenant") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "tenant_id") != null);
    try std.testing.expect(std.mem.indexOf(u8, api, "self.service.deleteConversation(tenant_id, id)") != null);
}

test "leftover batch21: IM WS registry is tenant-scoped and refuses user 0" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateImModule(io, allocator, path_buf[0..dir_len], .{});
    const gw = try tmp.dir.readFileAlloc(io, "src/modules/im/gateway.zig", allocator, .limited(1 << 20));
    defer allocator.free(gw);
    const relay = try tmp.dir.readFileAlloc(io, "src/modules/im/relay.zig", allocator, .limited(1 << 20));
    defer allocator.free(relay);
    try std.testing.expect(std.mem.indexOf(u8, gw, "registerForTenant") != null);
    try std.testing.expect(std.mem.indexOf(u8, gw, "ident.user_id == 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, relay, "sendToTenantUser") != null);
    const main_code = try generateScaffoldMainZig(allocator, "demo", &.{"notes"}, .{
        .sql_path = null,
        .project_name = "demo",
        .out_dir = ".",
        .force = false,
        .dry_run = false,
        .with_websocket = true,
        .with_auth = true,
    });
    defer allocator.free(main_code);
    try std.testing.expect(std.mem.indexOf(u8, main_code, "if (user_id == 0) return null;") != null);
}

test "leftover batch21: web4 invoices are scoped to the caller" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateWeb4Module(io, allocator, path_buf[0..dir_len], .{});
    const svc = try tmp.dir.readFileAlloc(io, "src/modules/web4/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc);
    const api = try tmp.dir.readFileAlloc(io, "src/modules/web4/api.zig", allocator, .limited(1 << 20));
    defer allocator.free(api);
    const schema = try generateWeb4SchemaSql(allocator, "sqlite");
    defer allocator.free(schema);
    const inv_at = std.mem.indexOf(u8, schema, "web4_invoice") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, schema[inv_at..], "user_id") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "user_id = ?") != null);
    try std.testing.expect(std.mem.indexOf(u8, api, "getInvoices(tid, uid") != null);
}

test "leftover batch21: IM createConversation does not force-enroll a peer" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateImModule(io, allocator, path_buf[0..dir_len], .{});
    const svc = try tmp.dir.readFileAlloc(io, "src/modules/im/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc);
    const api = try tmp.dir.readFileAlloc(io, "src/modules/im/api.zig", allocator, .limited(1 << 20));
    defer allocator.free(api);
    try std.testing.expect(std.mem.indexOf(u8, svc, "user_id = peer_id") == null);
    try std.testing.expect(std.mem.indexOf(u8, svc, ".user_id = peer_id") == null);
    try std.testing.expect(std.mem.indexOf(u8, api, "joinConversation") != null);
}

test "leftover batch22: generated IM send closes relay if without a trailing semicolon" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateImModule(io, allocator, path_buf[0..dir_len], .{});
    const svc = try tmp.dir.readFileAlloc(io, "src/modules/im/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc);
    try std.testing.expect(std.mem.indexOf(u8, svc, "            };\n        }") == null);
}

test "leftover batch22: IM joinConversation requires the invited peer" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateImModule(io, allocator, path_buf[0..dir_len], .{});
    const svc = try tmp.dir.readFileAlloc(io, "src/modules/im/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc);
    const schema = try generateImSchemaSql(allocator, "sqlite");
    defer allocator.free(schema);
    try std.testing.expect(std.mem.indexOf(u8, schema, "peer_id") != null);
    const join_at = std.mem.indexOf(u8, svc, "pub fn joinConversation") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, svc[join_at..], "peer_id") != null);
}

test "leftover batch23: aichat and IM wrap missing user id instead of throwing Unauthorized" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateAiChatModule(io, allocator, path_buf[0..dir_len], .{});
    try generateImModule(io, allocator, path_buf[0..dir_len], .{});
    const chat = try tmp.dir.readFileAlloc(io, "src/modules/ai/chat/api.zig", allocator, .limited(1 << 20));
    defer allocator.free(chat);
    const im = try tmp.dir.readFileAlloc(io, "src/modules/im/api.zig", allocator, .limited(1 << 20));
    defer allocator.free(im);
    try std.testing.expect(std.mem.indexOf(u8, chat, "try ctx.requireUserIdInt") == null);
    try std.testing.expect(std.mem.indexOf(u8, im, "try ctx.requireUserIdInt") == null);
    try std.testing.expect(std.mem.indexOf(u8, chat, "ctx.userIdInt(i64)") != null);
    try std.testing.expect(std.mem.indexOf(u8, im, "ctx.userIdInt(") != null);
    try std.testing.expect(std.mem.indexOf(u8, chat, "user required") != null);
    try std.testing.expect(std.mem.indexOf(u8, im, "user required") != null);
}

test "leftover batch23: IM group conversations remain joinable" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    try generateImModule(io, allocator, path_buf[0..dir_len], .{});
    const svc = try tmp.dir.readFileAlloc(io, "src/modules/im/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc);
    const join_at = std.mem.indexOf(u8, svc, "pub fn joinConversation") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, svc[join_at..], "peer_id <= 0 or conv.?.peer_id != user_id") == null);
    try std.testing.expect(std.mem.indexOf(u8, svc[join_at..], "peer_id > 0 and conv.?.peer_id != user_id") != null);
}

test "leftover batch23: saas refuses to overwrite without --force" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "model.json",
        .data = "{\"entities\":[{\"name\":\"orders\",\"fields\":[{\"name\":\"customer\",\"type\":\"string\",\"required\":true}]}]}",
    });
    try cmdSaas(io, allocator, &.{ "model.json", "--out", "mods" });
    try tmp.dir.writeFile(io, .{ .sub_path = "mods/orders/model.zig", .data = "ORIGINAL SAAS\n" });
    try std.testing.expectError(error.RefuseOverwrite, cmdSaas(io, allocator, &.{ "model.json", "--out", "mods" }));
    const kept = try tmp.dir.readFileAlloc(io, "mods/orders/model.zig", allocator, .limited(4096));
    defer allocator.free(kept);
    try std.testing.expectEqualStrings("ORIGINAL SAAS\n", kept);
}

test "leftover batch23: orm refuses a tenant-column that the table does not have" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "schema.sql",
        .data = "CREATE TABLE notes (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, title TEXT NOT NULL);\n",
    });
    try std.testing.expectError(error.AmbiguousTenantColumn, cmdOrm(io, allocator, &.{ "--sql", "schema.sql", "--out", "mods", "--tenant-column", "org_id", "--force" }));
}

test "leftover batch23: orm refuses org_id tables generated with the default tenant column" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "schema.sql",
        .data = "CREATE TABLE tickets (id INTEGER PRIMARY KEY, org_id INTEGER NOT NULL, title TEXT NOT NULL);\n",
    });
    try std.testing.expectError(error.AmbiguousTenantColumn, cmdOrm(io, allocator, &.{ "--sql", "schema.sql", "--out", "mods", "--force" }));
}

test "leftover batch23: zent TimeMixin does not also emit created_at fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cols = [_]ColumnDef{
        .{
            .name = try a.dupe(u8, "id"),
            .col_type = .int,
            .nullable = false,
            .is_primary_key = true,
            .is_unique = false,
            .has_default = false,
            .comment = null,
        },
        .{
            .name = try a.dupe(u8, "created_at"),
            .col_type = .int,
            .nullable = true,
            .is_primary_key = false,
            .is_unique = false,
            .has_default = false,
            .comment = null,
        },
        .{
            .name = try a.dupe(u8, "updated_at"),
            .col_type = .int,
            .nullable = true,
            .is_primary_key = false,
            .is_unique = false,
            .has_default = false,
            .comment = null,
        },
    };
    const table = TableDef{ .name = try a.dupe(u8, "orders"), .columns = cols[0..], .foreign_keys = &.{} };
    const code = try generateZentSchema(a, "orders", &.{table});
    try std.testing.expect(std.mem.indexOf(u8, code, "TimeMixin") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "field.Int(\"created_at\")") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "field.Int(\"updated_at\")") == null);
}

test "leftover batch24: saas refuses entity names that escape the output directory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "evil.json",
        .data = "{\"entities\":[{\"name\":\"../escape\",\"fields\":[{\"name\":\"customer\",\"type\":\"string\",\"required\":true}]}]}",
    });
    try std.testing.expectError(error.CliUsage, cmdSaas(io, allocator, &.{ "evil.json", "--out", "out", "--force" }));
    tmp.dir.access(io, "escape/model.zig", .{}) catch |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
        return;
    };
    return error.SaasEscapedOutputDir;
}

test "leftover batch24: saas refuses field names that are not identifiers" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "inject.json",
        .data = "{\"entities\":[{\"name\":\"orders\",\"fields\":[{\"name\":\"title: []const u8,\\n    injected: i64 = 0, //\",\"type\":\"string\",\"required\":true}]}]}",
    });
    try std.testing.expectError(error.CliUsage, cmdSaas(io, allocator, &.{ "inject.json", "--out", "out", "--force" }));
}

test "leftover batch24: saas honors --tenant-column" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "model.json",
        .data = "{\"entities\":[{\"name\":\"orders\",\"fields\":[{\"name\":\"customer\",\"type\":\"string\",\"required\":true}]}]}",
    });
    try cmdSaas(io, allocator, &.{ "model.json", "--out", "mods", "--tenant-column", "app_id", "--force" });
    const schema = try tmp.dir.readFileAlloc(io, "mods/saas-schema.sql", allocator, .limited(1 << 16));
    defer allocator.free(schema);
    const model = try tmp.dir.readFileAlloc(io, "mods/orders/model.zig", allocator, .limited(1 << 16));
    defer allocator.free(model);
    try std.testing.expect(std.mem.indexOf(u8, schema, "app_id INTEGER NOT NULL") != null);
    try std.testing.expect(std.mem.indexOf(u8, schema, "org_id") == null);
    try std.testing.expect(std.mem.indexOf(u8, model, "app_id:") != null);
    try std.testing.expect(std.mem.indexOf(u8, model, "org_id") == null);
}

test "leftover batch24: zent schema imports edge when a foreign key is present" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "schema.sql",
        .data = "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT NOT NULL);\nCREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, user_id INTEGER NOT NULL REFERENCES users(id), title TEXT NOT NULL);\n",
    });
    try cmdOrm(io, allocator, &.{ "--sql", "schema.sql", "--out", "mods", "--backend", "zent", "--force" });
    const schema = try tmp.dir.readFileAlloc(io, "mods/orders/schema.zig", allocator, .limited(1 << 16));
    defer allocator.free(schema);
    try std.testing.expect(std.mem.indexOf(u8, schema, "edge.From(") != null);
    try std.testing.expect(std.mem.indexOf(u8, schema, "const edge = zent.core.edge;") != null or std.mem.indexOf(u8, schema, "const edge =") != null);
}

test "leftover batch24: orm refuses workspace_id tables generated with the default tenant column" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "schema.sql",
        .data = "CREATE TABLE jobs (id INTEGER PRIMARY KEY, workspace_id INTEGER NOT NULL, title TEXT NOT NULL);\n",
    });
    try std.testing.expectError(error.AmbiguousTenantColumn, cmdOrm(io, allocator, &.{ "--sql", "schema.sql", "--out", "mods", "--force" }));
}

test "leftover batch25: graph refuses to overwrite an existing --out file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.createDirPath(io, "proj/src/modules/notes");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/src/modules/notes/module.zig", .data = "pub const info = .{ .name = \"notes\" };\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "graph.md", .data = "MARKER\n" });
    try std.testing.expectError(error.RefuseOverwrite, cmdGraph(io, allocator, &.{ "proj", "--out", "graph.md" }));
    const body = try tmp.dir.readFileAlloc(io, "graph.md", allocator, .limited(64));
    defer allocator.free(body);
    try std.testing.expectEqualStrings("MARKER\n", body);
}

test "leftover batch25: graph refuses --out paths that contain .." {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.createDirPath(io, "proj/src/modules/notes");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/src/modules/notes/module.zig", .data = "pub const info = .{ .name = \"notes\" };\n" });
    try std.testing.expectError(error.CliUsage, cmdGraph(io, allocator, &.{ "proj", "--out", "../outside-graph.md" }));
}

test "leftover batch25: ai export-skills refuses to overwrite an existing --out file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "skills.json", .data = "SKILLMARK\n" });
    try std.testing.expectError(error.RefuseOverwrite, cmdAi(io, allocator, &.{ "export-skills", "--out", "skills.json" }));
    const body = try tmp.dir.readFileAlloc(io, "skills.json", allocator, .limited(64));
    defer allocator.free(body);
    try std.testing.expectEqualStrings("SKILLMARK\n", body);
}

test "leftover batch26: saas refuses a number default that is not an integer literal" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "numdef.json",
        .data = "{\"entities\":[{\"name\":\"orders\",\"fields\":[{\"name\":\"qty\",\"type\":\"number\",\"required\":true,\"default\":\"0, injected: i64 = 1\"}]}]}",
    });
    try std.testing.expectError(error.CliUsage, cmdSaas(io, allocator, &.{ "numdef.json", "--out", "out", "--force" }));
}

test "leftover batch26: saas date fields bind as integers" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "datedef.json",
        .data = "{\"entities\":[{\"name\":\"orders\",\"fields\":[{\"name\":\"due\",\"type\":\"date\",\"required\":true}]}]}",
    });
    try cmdSaas(io, allocator, &.{ "datedef.json", "--out", "mods", "--force" });
    const persistence = try tmp.dir.readFileAlloc(io, "mods/orders/persistence.zig", allocator, .limited(1 << 16));
    defer allocator.free(persistence);
    try std.testing.expect(std.mem.indexOf(u8, persistence, ".{ .int = e.due }") != null);
    try std.testing.expect(std.mem.indexOf(u8, persistence, ".{ .string = e.due }") == null);
}

test "leftover batch26: orm refuses company_id tables generated with the default tenant column" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "schema.sql",
        .data = "CREATE TABLE jobs (id INTEGER PRIMARY KEY, company_id INTEGER NOT NULL, title TEXT NOT NULL);\n",
    });
    try std.testing.expectError(error.AmbiguousTenantColumn, cmdOrm(io, allocator, &.{ "--sql", "schema.sql", "--out", "mods", "--force" }));
}

test "leftover batch26: zent auto-group does not emit a foreign schema from another module" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "schema.sql",
        .data = "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT NOT NULL);\nCREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, user_id INTEGER NOT NULL REFERENCES users(id), title TEXT NOT NULL);\n",
    });
    try cmdOrm(io, allocator, &.{ "--sql", "schema.sql", "--out", "mods", "--backend", "zent", "--force" });
    const schema = try tmp.dir.readFileAlloc(io, "mods/orders/schema.zig", allocator, .limited(1 << 16));
    defer allocator.free(schema);
    if (std.mem.indexOf(u8, schema, "Users") != null) {
        try std.testing.expect(std.mem.indexOf(u8, schema, "pub const Users") != null);
    }
}

test "leftover batch28: with-auth CRUD scopes user_id rows to the caller" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    const sql_path = try allocator.print("{s}/notes.sql", .{root});
    defer allocator.free(sql_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "notes.sql",
        .data = "CREATE TABLE notes (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, user_id INTEGER NOT NULL, title TEXT NOT NULL);\n",
    });
    try cmdScaffold(io, allocator, &.{ "--sql", sql_path, "--name", "noteapp", "--out", root, "--with-auth", "--force" });
    const api_path = try allocator.print("{s}/noteapp/src/modules/notes/api.zig", .{root});
    defer allocator.free(api_path);
    const api = try std.Io.Dir.cwd().readFileAlloc(io, api_path, allocator, .limited(1 << 20));
    defer allocator.free(api);
    try std.testing.expect(std.mem.indexOf(u8, api, "userIdInt") != null);
    try std.testing.expect(std.mem.indexOf(u8, api, "system:admin") != null);
    const svc_path = try allocator.print("{s}/noteapp/src/modules/notes/service.zig", .{root});
    defer allocator.free(svc_path);
    const svc = try std.Io.Dir.cwd().readFileAlloc(io, svc_path, allocator, .limited(1 << 20));
    defer allocator.free(svc);
    try std.testing.expect(std.mem.indexOf(u8, svc, "user_id = ?") != null);
}

test "leftover batch29: saas date smoke tests use integer due values" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "datedef.json",
        .data = "{\"entities\":[{\"name\":\"orders\",\"fields\":[{\"name\":\"due\",\"type\":\"date\",\"required\":true}]}]}",
    });
    try cmdSaas(io, allocator, &.{ "datedef.json", "--out", "mods", "--force" });
    const tests_src = try tmp.dir.readFileAlloc(io, "mods/orders/tests.zig", allocator, .limited(1 << 16));
    defer allocator.free(tests_src);
    try std.testing.expect(std.mem.indexOf(u8, tests_src, "due INTEGER") != null);
    try std.testing.expect(std.mem.indexOf(u8, tests_src, "due TEXT") == null);
    try std.testing.expect(std.mem.indexOf(u8, tests_src, ".due = \"alice\"") == null);
}

test "leftover batch29: saas refuses builtin and Zig keyword field names" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "dup.json",
        .data = "{\"entities\":[{\"name\":\"orders\",\"fields\":[{\"name\":\"id\",\"type\":\"number\"}]}]}",
    });
    try std.testing.expectError(error.CliUsage, cmdSaas(io, allocator, &.{ "dup.json", "--out", "mods", "--force" }));
    try tmp.dir.writeFile(io, .{
        .sub_path = "kw.json",
        .data = "{\"entities\":[{\"name\":\"orders\",\"fields\":[{\"name\":\"error\",\"type\":\"string\"}]}]}",
    });
    try std.testing.expectError(error.CliUsage, cmdSaas(io, allocator, &.{ "kw.json", "--out", "mods2", "--force" }));
}

test "leftover batch29: saas refuses leading-zero and overflow integer defaults" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "zero.json",
        .data = "{\"entities\":[{\"name\":\"orders\",\"fields\":[{\"name\":\"qty\",\"type\":\"number\",\"default\":\"01\"}]}]}",
    });
    try std.testing.expectError(error.CliUsage, cmdSaas(io, allocator, &.{ "zero.json", "--out", "mods", "--force" }));
    try tmp.dir.writeFile(io, .{
        .sub_path = "big.json",
        .data = "{\"entities\":[{\"name\":\"orders\",\"fields\":[{\"name\":\"qty\",\"type\":\"number\",\"default\":\"999999999999999999999\"}]}]}",
    });
    try std.testing.expectError(error.CliUsage, cmdSaas(io, allocator, &.{ "big.json", "--out", "mods2", "--force" }));
}

test "leftover batch29: saas persistence stamps wall-clock timestamps" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "clock.json",
        .data = "{\"entities\":[{\"name\":\"orders\",\"fields\":[{\"name\":\"title\",\"type\":\"string\"}]}]}",
    });
    try cmdSaas(io, allocator, &.{ "clock.json", "--out", "mods", "--force" });
    const persistence = try tmp.dir.readFileAlloc(io, "mods/orders/persistence.zig", allocator, .limited(1 << 16));
    defer allocator.free(persistence);
    try std.testing.expect(std.mem.indexOf(u8, persistence, "wallClockSeconds") != null);
    try std.testing.expect(std.mem.indexOf(u8, persistence, "monotonicNowSeconds") == null);
}

test "leftover batch31: saas refuses Zig keyword tenant columns" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "kwcol.json",
        .data = "{\"entities\":[{\"name\":\"orders\",\"fields\":[{\"name\":\"title\",\"type\":\"string\"}]}]}",
    });
    try std.testing.expectError(error.CliUsage, cmdSaas(io, allocator, &.{ "kwcol.json", "--out", "mods", "--tenant-column", "error", "--force" }));
    try std.testing.expectError(error.CliUsage, cmdSaas(io, allocator, &.{ "kwcol.json", "--out", "mods2", "--tenant-column", "try", "--force" }));
}

test "leftover batch31: saas refuses duplicate field and entity names" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "dupf.json",
        .data = "{\"entities\":[{\"name\":\"orders\",\"fields\":[{\"name\":\"customer\",\"type\":\"string\"},{\"name\":\"customer\",\"type\":\"number\"}]}]}",
    });
    try std.testing.expectError(error.CliUsage, cmdSaas(io, allocator, &.{ "dupf.json", "--out", "mods", "--force" }));
    try tmp.dir.writeFile(io, .{
        .sub_path = "dupe.json",
        .data = "{\"entities\":[{\"name\":\"orders\",\"fields\":[{\"name\":\"title\",\"type\":\"string\"}]},{\"name\":\"orders\",\"fields\":[{\"name\":\"note\",\"type\":\"string\"}]}]}",
    });
    try std.testing.expectError(error.CliUsage, cmdSaas(io, allocator, &.{ "dupe.json", "--out", "mods2", "--force" }));
}

test "leftover batch31: with-auth CRUD scopes user_id rows even without a tenant column" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    const sql_path = try allocator.print("{s}/invoices.sql", .{root});
    defer allocator.free(sql_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "invoices.sql",
        .data = "CREATE TABLE invoices (id INTEGER PRIMARY KEY, user_id INTEGER NOT NULL, amount INTEGER NOT NULL);\n",
    });
    try cmdScaffold(io, allocator, &.{ "--sql", sql_path, "--name", "invapp", "--out", root, "--with-auth", "--force" });
    const api_path = try allocator.print("{s}/invapp/src/modules/invoices/api.zig", .{root});
    defer allocator.free(api_path);
    const api = try std.Io.Dir.cwd().readFileAlloc(io, api_path, allocator, .limited(1 << 20));
    defer allocator.free(api);
    try std.testing.expect(std.mem.indexOf(u8, api, "requireCaller") != null);
    try std.testing.expect(std.mem.indexOf(u8, api, "system:admin") != null);
    const svc_path = try allocator.print("{s}/invapp/src/modules/invoices/service.zig", .{root});
    defer allocator.free(svc_path);
    const svc = try std.Io.Dir.cwd().readFileAlloc(io, svc_path, allocator, .limited(1 << 20));
    defer allocator.free(svc);
    try std.testing.expect(std.mem.indexOf(u8, svc, "user_id = ?") != null);
}

test "leftover batch32: saas user_id fields are owner-scoped" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "owner.json",
        .data = "{\"entities\":[{\"name\":\"notes\",\"fields\":[{\"name\":\"user_id\",\"type\":\"number\"},{\"name\":\"title\",\"type\":\"string\"}]}]}",
    });
    try cmdSaas(io, allocator, &.{ "owner.json", "--out", "mods", "--force" });
    const api = try tmp.dir.readFileAlloc(io, "mods/notes/api.zig", allocator, .limited(1 << 16));
    defer allocator.free(api);
    try std.testing.expect(std.mem.indexOf(u8, api, "owner_user") != null);
    const persist = try tmp.dir.readFileAlloc(io, "mods/notes/persistence.zig", allocator, .limited(1 << 16));
    defer allocator.free(persist);
    try std.testing.expect(std.mem.indexOf(u8, persist, "listByUser") != null);
    try std.testing.expect(std.mem.indexOf(u8, persist, "user_id = ?") != null);
    const svc = try tmp.dir.readFileAlloc(io, "mods/notes/service.zig", allocator, .limited(1 << 16));
    defer allocator.free(svc);
    try std.testing.expect(std.mem.indexOf(u8, svc, "zmodu.data.SortSpec") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "?data.SortSpec") == null);
}

test "leftover batch33: saas validate discards unused entity when no required strings" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "plain.json",
        .data = "{\"entities\":[{\"name\":\"orders\",\"fields\":[{\"name\":\"title\",\"type\":\"string\"}]}]}",
    });
    try cmdSaas(io, allocator, &.{ "plain.json", "--out", "mods", "--force" });
    const svc = try tmp.dir.readFileAlloc(io, "mods/orders/service.zig", allocator, .limited(1 << 16));
    defer allocator.free(svc);
    try std.testing.expect(std.mem.indexOf(u8, svc, "_ = e;") != null);
}

test "leftover batch37: scaffold CRUD binds with const when entity is not mutated" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    const sql_path = try allocator.print("{s}/products.sql", .{root});
    defer allocator.free(sql_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "products.sql",
        .data = "CREATE TABLE products (id INTEGER PRIMARY KEY, name TEXT NOT NULL);\n",
    });
    try cmdScaffold(io, allocator, &.{ "--sql", sql_path, "--name", "basicapp", "--out", root, "--force" });
    const api_path = try allocator.print("{s}/basicapp/src/modules/products/api.zig", .{root});
    defer allocator.free(api_path);
    const api = try std.Io.Dir.cwd().readFileAlloc(io, api_path, allocator, .limited(1 << 20));
    defer allocator.free(api);
    try std.testing.expect(std.mem.indexOf(u8, api, "const entity = ctx.bindJson") != null);
    try std.testing.expect(std.mem.indexOf(u8, api, "var entity = ctx.bindJson") == null);
}

test "leftover batch37: with-auth owner CRUD tests inject caller user_id" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    const sql_path = try allocator.print("{s}/notes.sql", .{root});
    defer allocator.free(sql_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "notes.sql",
        .data = "CREATE TABLE notes (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, user_id INTEGER NOT NULL, title TEXT NOT NULL);\n",
    });
    try cmdScaffold(io, allocator, &.{ "--sql", sql_path, "--name", "noteapp", "--out", root, "--with-auth", "--force" });
    const test_path = try allocator.print("{s}/noteapp/src/modules/notes/test.zig", .{root});
    defer allocator.free(test_path);
    const test_src = try std.Io.Dir.cwd().readFileAlloc(io, test_path, allocator, .limited(1 << 20));
    defer allocator.free(test_src);
    try std.testing.expect(std.mem.indexOf(u8, test_src, "\"user_id\"") != null);
}

test "leftover batch37: saas quotes reserved SQL identifiers and uses 64-bit tenant columns" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "reserved.json",
        .data = "{\"entities\":[{\"name\":\"order\",\"fields\":[{\"name\":\"on\",\"type\":\"string\"},{\"name\":\"title\",\"type\":\"string\"}]}]}",
    });
    try cmdSaas(io, allocator, &.{ "reserved.json", "--out", "mods", "--force" });
    const schema = try tmp.dir.readFileAlloc(io, "mods/saas-schema.sql", allocator, .limited(1 << 16));
    defer allocator.free(schema);
    try std.testing.expect(std.mem.indexOf(u8, schema, "CREATE TABLE \"order\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, schema, "\"on\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, schema, "title TEXT NOT NULL") != null);
    const persist = try tmp.dir.readFileAlloc(io, "mods/order/persistence.zig", allocator, .limited(1 << 16));
    defer allocator.free(persist);
    try std.testing.expect(std.mem.indexOf(u8, persist, "FROM \\\"order\\\"") != null);
    try cmdSaas(io, allocator, &.{ "reserved.json", "--out", "pg", "--force", "--dialect", "postgres" });
    const pg = try tmp.dir.readFileAlloc(io, "pg/saas-schema.sql", allocator, .limited(1 << 16));
    defer allocator.free(pg);
    try std.testing.expect(std.mem.indexOf(u8, pg, "org_id BIGINT NOT NULL") != null);
    try std.testing.expect(std.mem.indexOf(u8, pg, "created_at BIGINT NOT NULL") != null);
}

test "leftover batch37: with-auth owner admin check uses rbac permission codes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    const sql_path = try allocator.print("{s}/notes.sql", .{root});
    defer allocator.free(sql_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "notes.sql",
        .data = "CREATE TABLE notes (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, user_id INTEGER NOT NULL, title TEXT NOT NULL);\n",
    });
    try cmdScaffold(io, allocator, &.{ "--sql", sql_path, "--name", "noteapp", "--out", root, "--with-auth", "--force" });
    const api_path = try allocator.print("{s}/noteapp/src/modules/notes/api.zig", .{root});
    defer allocator.free(api_path);
    const api = try std.Io.Dir.cwd().readFileAlloc(io, api_path, allocator, .limited(1 << 20));
    defer allocator.free(api);
    try std.testing.expect(std.mem.indexOf(u8, api, "permissionMatchesWith") != null);
    try std.testing.expect(std.mem.indexOf(u8, api, "ctx.permissionMatches(\"system:admin\")") == null);
}

test "leftover batch38: no-auth scaffold marks CRUD routes public" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    const sql_path = try allocator.print("{s}/products.sql", .{root});
    defer allocator.free(sql_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "products.sql",
        .data = "CREATE TABLE products (id INTEGER PRIMARY KEY, name TEXT NOT NULL);\n",
    });
    try cmdScaffold(io, allocator, &.{ "--sql", sql_path, "--name", "basicapp", "--out", root, "--force" });
    const api_path = try allocator.print("{s}/basicapp/src/modules/products/api.zig", .{root});
    defer allocator.free(api_path);
    const api = try std.Io.Dir.cwd().readFileAlloc(io, api_path, allocator, .limited(1 << 20));
    defer allocator.free(api);
    try std.testing.expect(std.mem.indexOf(u8, api, ".auth = .public") != null);
}

test "leftover batch38: tenant CRUD binds a write DTO without the tenant column" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    const sql_path = try allocator.print("{s}/notes.sql", .{root});
    defer allocator.free(sql_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "notes.sql",
        .data = "CREATE TABLE notes (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, user_id INTEGER NOT NULL, title TEXT NOT NULL);\n",
    });
    try cmdScaffold(io, allocator, &.{ "--sql", sql_path, "--name", "noteapp", "--out", root, "--with-auth", "--force" });
    const api_path = try allocator.print("{s}/noteapp/src/modules/notes/api.zig", .{root});
    defer allocator.free(api_path);
    const api = try std.Io.Dir.cwd().readFileAlloc(io, api_path, allocator, .limited(1 << 20));
    defer allocator.free(api);
    try std.testing.expect(std.mem.indexOf(u8, api, "NotesWrite") != null);
    try std.testing.expect(std.mem.indexOf(u8, api, "bindJson(model.Notes)") == null);
    const write_at = std.mem.indexOf(u8, api, "const NotesWrite = struct {") orelse return error.MissingWriteStruct;
    const write_end = std.mem.indexOfPos(u8, api, write_at, "};") orelse return error.MissingWriteStruct;
    try std.testing.expect(std.mem.indexOf(u8, api[write_at..write_end], "tenant_id") == null);
}

test "cmdModule rejects quoted or newline module names (template injection)" {
    try std.testing.expect(isSafeZigModuleName("user"));
    try std.testing.expect(!isSafeZigModuleName("a-b"));
    try std.testing.expect(!isSafeZigModuleName("error"));
    const bad = "x\" };\nconst pwned = 1;\nconst z = \"";
    try std.testing.expect(!isSafeZigModuleName(bad));
    try std.testing.expect(!isSafeZigModuleName("line\nbreak"));
}

test "emitUpdateTimestampStamp emits now only when an updated_at column exists" {
    const allocator = std.testing.allocator;
    const pk = ColumnDef{ .name = "id", .col_type = .int, .nullable = false, .is_primary_key = true, .is_unique = false, .has_default = false, .comment = null };
    const created = ColumnDef{ .name = "created_at", .col_type = .int, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null };
    const updated = ColumnDef{ .name = "updated_at", .col_type = .int, .nullable = false, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null };

    var created_only_cols = [_]ColumnDef{ pk, created };
    const created_only = TableDef{ .name = "orders", .columns = &created_only_cols, .foreign_keys = &.{} };
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try emitUpdateTimestampStamp(&buf, allocator, created_only, "entity", "tenant_id", "id", "Unscoped");
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "const now") == null);
    try std.testing.expect(std.mem.indexOf(u8, buf.items, "stamped.created_at = row.created_at") != null);

    var both_cols = [_]ColumnDef{ pk, created, updated };
    const both = TableDef{ .name = "orders", .columns = &both_cols, .foreign_keys = &.{} };
    var buf2 = std.ArrayList(u8).empty;
    defer buf2.deinit(allocator);
    try emitUpdateTimestampStamp(&buf2, allocator, both, "entity", "tenant_id", "id", "Unscoped");
    try std.testing.expect(std.mem.indexOf(u8, buf2.items, "const now = zmodu.Time.wallClockSeconds") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf2.items, "stamped.updated_at = now") != null);
}

test "generateBuildZig exposes -Ddb and emits fmt-clean source" {
    const allocator = std.testing.allocator;
    const code = try generateBuildZig(allocator, "fde_app", "sqlite");
    defer allocator.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "b.option([]const u8, \"db\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, ".db = db_link,") != null);
    var lines = std.mem.splitScalar(u8, code, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(!std.mem.endsWith(u8, line, " "));
        try std.testing.expect(!std.mem.endsWith(u8, line, "\t"));
    }
}

test "scaffold --with-agent merges agent DDL into root schema.sql without --force" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];
    const sql_path = try allocator.print("{s}/customer.sql", .{root});
    defer allocator.free(sql_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "customer.sql",
        .data = "CREATE TABLE orders (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, total INTEGER NOT NULL, created_at INTEGER NOT NULL);\n",
    });
    try cmdScaffold(io, allocator, &.{ "--sql", sql_path, "--name", "fdeapp", "--out", root, "--with-agent" });
    const schema_path = try allocator.print("{s}/fdeapp/schema.sql", .{root});
    defer allocator.free(schema_path);
    const schema = try std.Io.Dir.cwd().readFileAlloc(io, schema_path, allocator, .limited(1 << 20));
    defer allocator.free(schema);
    try std.testing.expect(std.mem.indexOf(u8, schema, "CREATE TABLE orders") != null);
    try std.testing.expect(std.mem.indexOf(u8, schema, "CREATE TABLE IF NOT EXISTS ai_agent_run") != null);
    try std.testing.expect(std.mem.indexOf(u8, schema, "CREATE TABLE IF NOT EXISTS ai_agent_step") != null);
    const sidecar = try allocator.print("{s}.gen.new", .{schema_path});
    defer allocator.free(sidecar);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, sidecar, .{}));
}
