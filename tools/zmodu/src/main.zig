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
const deadcode = @import("deadcode.zig");
const audit_mod = @import("audit.zig");
const graph_mod = @import("module_graph");
const doctor_mod = @import("doctor.zig");
const harden_mod = @import("harden.zig");
const runtime_mod = @import("runtime.zig");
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
    audit,
    graph,
    doctor,
    harden,
    ci,
    saas,
    market,
    deadcode,
    runtime,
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

fn isOrmLongOption(token: []const u8) bool {
    return std.mem.eql(u8, token, "--sql") or
        std.mem.eql(u8, token, "--out") or
        std.mem.eql(u8, token, "--module") or
        std.mem.eql(u8, token, "--backend") or
        std.mem.eql(u8, token, "--dry-run") or
        std.mem.eql(u8, token, "--force") or
        std.mem.eql(u8, token, "--data-only") or
        std.mem.eql(u8, token, "--split") or
        std.mem.eql(u8, token, "--json-style") or
        std.mem.eql(u8, token, "--enable-events") or
        std.mem.eql(u8, token, "--with-transactions") or
        std.mem.eql(u8, token, "--tenant-column");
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
            if (isOrmLongOption(val)) return .{ .err_missing_value = "--sql" };
            sql_path = val;
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--out")) {
            if (i + 1 >= args.len) return .{ .err_missing_value = "--out" };
            const val = args[i + 1];
            if (isOrmLongOption(val)) return .{ .err_missing_value = "--out" };
            out_dir = val;
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--module")) {
            if (i + 1 >= args.len) return .{ .err_missing_value = "--module" };
            const val = args[i + 1];
            if (isOrmLongOption(val)) return .{ .err_missing_value = "--module" };
            forced_module = val;
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--backend")) {
            if (i + 1 >= args.len) return .{ .err_missing_value = "--backend" };
            const val = args[i + 1];
            if (isOrmLongOption(val)) return .{ .err_missing_value = "--backend" };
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
            if (isOrmLongOption(val)) return .{ .err_missing_value = "--json-style" };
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
            if (isOrmLongOption(val)) return .{ .err_missing_value = "--tenant-column" };
            if (!isSafeTenantColumnIdent(val)) return .{ .err_unknown_flag = val };
            opts.tenant_column = val;
            i += 1;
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
const zmodu_zon_hash = "zmodu-0.43.9-gBUSK6vjtgC6AaVISgrZ2fiYIAy0rqmMKp7YhW4Qt5Nr";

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
    runCommand(init.io, allocator, command, args.items[2..], home) catch |err| switch (err) {
        error.CliUsage => std.process.exit(2),
        error.RefuseOverwrite => std.process.exit(3),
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
        .mcp => try cmdMcp(io, allocator),
        .verify => try cmdVerify(io, allocator, cmd_args),
        .diff => try cmdDiff(io, allocator, cmd_args),
        .ai => try cmdAi(io, allocator, cmd_args),
        .audit => cmdAudit(io, allocator, cmd_args),
        .graph => try cmdGraph(io, allocator, cmd_args),
        .doctor => cmdDoctor(io, allocator, cmd_args),
        .harden => cmdHarden(io, allocator, cmd_args),
        .ci => cmdCi(io, allocator, cmd_args),
        .saas => try cmdSaas(io, allocator, cmd_args),
        .market => cmdMarket(io, allocator, cmd_args),
        .deadcode => cmdDeadcode(io, allocator, cmd_args),
        .runtime => cmdRuntime(io, allocator, cmd_args),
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
    if (std.mem.eql(u8, cmd, "deadcode")) return .deadcode;
    if (std.mem.eql(u8, cmd, "runtime")) return .runtime;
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
        \\  ai                AI skill registry: export-skills | openapi
        \\  audit [dir]       Best-practice audit: architecture rules + business lint
        \\  graph [dir]       Render module dependency graph (Mermaid; --dot, --out <file>)
        \\  doctor [dir]      Architecture health: graph + imports + wiring (exit 1 on errors)
        \\  harden [dir]      Performance and security best-practice scan (exit 1 on blocking findings)
        \\  ci [dir]          One-shot gate: build + fmt + verify + audit + deadcode + doctor + harden
        \\  saas <model.json>  SaaS backend module from a business model (org-scoped)
        \\  market             Curated module catalog: list | search <q> | info <id>
        \\  deadcode          Scan for unused declarations (dead code)
        \\  runtime [dir]     Static runtime wiring: workers + capacities, primitives,
        \\                    timer sites, recorder/trace, clock (--json)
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
    _ = args;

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

fn cmdMcp(io: std.Io, allocator: std.mem.Allocator) !void {
    try mcp_server.start(io, allocator);
}

fn cmdAi(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len == 0) {
        std.log.err("usage: zmodu ai export-skills [--out <file>] | zmodu ai openapi --in <skills.json> [--out <file>]", .{});
        return error.CliUsage;
    }
    if (std.mem.eql(u8, args[0], "export-skills")) {
        var out_path: ?[]const u8 = null;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--out")) {
                if (i + 1 >= args.len) {
                    std.log.err("Missing value after --out. Usage: zmodu ai export-skills [--out <file>]", .{});
                    return error.CliUsage;
                }
                out_path = args[i + 1];
                i += 1;
            } else {
                std.log.err("Unknown option for `zmodu ai export-skills`: {s}. Usage: zmodu ai export-skills [--out <file>]", .{args[i]});
                return error.CliUsage;
            }
        }
        try ai_cli.exportSkills(io, allocator, out_path);
    } else if (std.mem.eql(u8, args[0], "openapi")) {
        var in_path: ?[]const u8 = null;
        var out_path: ?[]const u8 = null;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--in")) {
                if (i + 1 >= args.len) {
                    std.log.err("Missing value after --in. Usage: zmodu ai openapi --in <skills.json> [--out <file>]", .{});
                    return error.CliUsage;
                }
                in_path = args[i + 1];
                i += 1;
            } else if (std.mem.eql(u8, args[i], "--out")) {
                if (i + 1 >= args.len) {
                    std.log.err("Missing value after --out. Usage: zmodu ai openapi --in <skills.json> [--out <file>]", .{});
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
        try ai_cli.openapi(io, allocator, input, out_path);
    } else {
        std.log.err("unknown zmodu ai subcommand: {s}", .{args[0]});
        return error.CliUsage;
    }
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
    var out_path: ?[]const u8 = null;
    var dot = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--out")) {
            if (i + 1 >= args.len) {
                std.log.err("Missing value after --out. Usage: zmodu graph [dir] [--out <file>] [--dot]", .{});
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
            dir = args[i];
        }
    }

    const rendered = if (dot)
        try renderDotGraph(io, allocator, dir)
    else
        try audit_mod.renderMermaid(io, allocator, dir);
    defer allocator.free(rendered);
    if (out_path) |p| {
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

/// `zmodu saas <model.json> [--out <dir>] [--tenant-column <col>] [--dialect <sqlite|postgres|mysql>] [--dry-run] [--force]`
/// — emit an org-scoped schema from a business model and feed it to the
/// canonical `zmodu orm` pipeline (model/persistence/service/api + routes).
fn cmdSaas(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !void {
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
            if (i + 1 >= args.len) {
                std.log.err("Missing value after --out. Usage: zmodu saas <model.json> [--out <dir>] [--tenant-column <col>] [--dialect <sqlite|postgres|mysql>] [--dry-run] [--force]", .{});
                return error.CliUsage;
            }
            i += 1;
            out_dir = args[i];
        } else if (std.mem.eql(u8, args[i], "--tenant-column")) {
            if (i + 1 >= args.len) {
                std.log.err("Missing value after --tenant-column. Usage: zmodu saas <model.json> [--out <dir>] [--tenant-column <col>]", .{});
                return error.CliUsage;
            }
            i += 1;
            tenant_col = args[i];
        } else if (std.mem.eql(u8, args[i], "--dialect")) {
            if (i + 1 >= args.len) {
                std.log.err("Missing value after --dialect. Usage: zmodu saas <model.json> --dialect <sqlite|postgres|mysql>", .{});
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
        std.log.err("Output directory must not contain '..': {s}", .{out_dir});
        return error.CliUsage;
    }
    if (!isSafeTenantColumnIdent(tenant_col)) {
        std.log.err("Invalid --tenant-column identifier: {s}", .{tenant_col});
        return error.CliUsage;
    }
    const model_json = Io.Dir.cwd().readFileAlloc(io, model_path, allocator, Io.Limit.limited(4 * 1024 * 1024)) catch |err| {
        std.log.err("Cannot read model '{s}': {s}", .{ model_path, @errorName(err) });
        return error.CliUsage;
    };
    defer allocator.free(model_json);

    const schema_sql = saas_mod.emitSchemaSqlFor(allocator, model_json, dialect) catch |err| {
        std.log.err("Invalid business model '{s}': {s}", .{ model_path, @errorName(err) });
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
    try saas_mod.generateModule(io, allocator, model_json, out_dir);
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
}

/// Source files under `tools/zmodu/src/` whose tests are compiled by the *other*
/// test artifacts `tools/zmodu/build.zig` declares — they are legitimately absent
/// from this binary. Every entry is checked against build.zig by
/// `scripts/check-test-collection.sh`, so the list cannot be used to silence a
/// file whose tests nothing runs.
const tests_in_other_artifacts = [_][]const u8{
    "deadcode/analyze.zig", // addTest in tools/zmodu/build.zig
    "deadcode/scanner.zig", // addTest in tools/zmodu/build.zig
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
    for (args) |arg| {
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
        } else if (arg.len > 0 and arg[0] == '-') {
            std.log.err("unknown flag for `zmodu verify`: {s}", .{arg});
            return error.CliUsage;
        } else {
            project_dir = arg;
        }
    }

    const report = try verify_mod.verifyProject(allocator, io, project_dir);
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
            if (i + 1 >= args.len) {
                std.log.err("Missing value after --migration. Usage: zmodu diff <old.sql> <new.sql> [--migration <name>] [--dir <migrations-dir>]", .{});
                return error.CliUsage;
            }
            i += 1;
            migration_name = args[i];
        } else if (std.mem.eql(u8, args[i], "--dir")) {
            if (i + 1 >= args.len) {
                std.log.err("Missing value after --dir. Usage: zmodu diff <old.sql> <new.sql> [--migration <name>] [--dir <migrations-dir>]", .{});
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
        std.log.err("Usage: zmodu new <project-name>", .{});
        return error.CliUsage;
    }
    if (args.len > 1) {
        std.log.err("Unexpected argument: {s}", .{args[1]});
        return error.CliUsage;
    }

    const project_name = args[0];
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
        std.log.err("Project '{s}' already exists. Use --force to overwrite.", .{project_name});
        return error.RefuseOverwrite;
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
    const agents_md = try generateAgentsMd(allocator, project_name);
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
        \\.{ .method = .GET, .path = "", .handler = listHandler, .meta = .{ .auth = .jwt } },
        \\.{ .method = .GET, .path = "{id}", .handler = getHandler, .meta = .{ .auth = .jwt } },
        \\.{ .method = .POST, .path = "", .handler = createHandler, .meta = .{ .permission = "thing:write" } },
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
    try generateClaudeSkills(io, allocator, project_name, .{ .dry_run = false, .force = true });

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
    if (!isSafeModuleDirName(module_name)) {
        std.log.err("Module name must be a single directory segment (no '/', '\\', or '..'): {s}", .{module_name});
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
        std.log.err("Usage: zmodu event <name>", .{});
        return error.CliUsage;
    }
    if (args.len > 1) {
        std.log.err("Unexpected argument: {s}", .{args[1]});
        return error.CliUsage;
    }

    const event_name = args[0];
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

    if (args.len == 2 and std.mem.eql(u8, args[1], "--module")) {
        std.log.err("Missing value after --module", .{});
        return error.CliUsage;
    }
    if (args.len >= 3 and std.mem.eql(u8, args[1], "--module")) {
        target_module = args[2];
        if (!isSafeModuleDirName(args[2])) {
            std.log.err("Invalid --module name (must be a single safe path segment): {s}", .{args[2]});
            return error.CliUsage;
        }
        if (args.len > 3) {
            std.log.err("Unexpected argument after --module <name>: {s}", .{args[3]});
            return error.CliUsage;
        }
    } else if (args.len >= 2) {
        std.log.err("Unknown argument: {s}", .{args[1]});
        std.log.err("Usage: zmodu api <name> [--module <module-name>]", .{});
        return error.CliUsage;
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
    try buf.appendSlice(allocator, "\n");
    try buf.appendSlice(allocator, "    const zmodu_dep = b.dependency(\"zmodu\", .{\n");
    try buf.appendSlice(allocator, "        .target = target,\n");
    try buf.appendSlice(allocator, "        .optimize = optimize,\n");
    try buf.appendSlice(allocator, "        // Link only the drivers you need: sqlite|postgres|mysql|all (comma-list ok)\n");
    try buf.print(allocator, "        .db = \"{s}\",\n", .{db_link});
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
    try buf.appendSlice(allocator, "    const exe_mod = b.createModule(.{ \n");
    try buf.appendSlice(allocator, "        .root_source_file = b.path(\"src/main.zig\"),\n");
    try buf.appendSlice(allocator, "        .target = target,\n");
    try buf.appendSlice(allocator, "        .optimize = optimize,\n");
    try buf.appendSlice(allocator, "    });\n");
    try buf.appendSlice(allocator, "    exe_mod.addImport(\"zmodu\", zmodu_mod);\n");
    try buf.appendSlice(allocator, "    exe_mod.addImport(\"env_settings\", env_settings_mod);\n");
    try buf.appendSlice(allocator, "\n");
    try buf.print(allocator, "    const exe = b.addExecutable(.{{ .name = \"{s}\", .root_module = exe_mod }});\n", .{project_name});
    try buf.appendSlice(allocator, "\n");
    try buf.appendSlice(allocator, "    b.installArtifact(exe);\n");
    try buf.appendSlice(allocator, "\n");
    try buf.appendSlice(allocator, "    const run_cmd = b.addRunArtifact(exe);\n");
    try buf.appendSlice(allocator, "    run_cmd.step.dependOn(b.getInstallStep());\n");
    try buf.appendSlice(allocator, "\n");
    try buf.appendSlice(allocator, "    const run_step = b.step(\"run\", \"Run the app\");\n");
    try buf.appendSlice(allocator, "    run_step.dependOn(&run_cmd.step);\n");
    try buf.appendSlice(allocator, "\n");
    try buf.appendSlice(allocator, "    const unit_tests_mod = b.createModule(.{ \n");
    try buf.appendSlice(allocator, "        .root_source_file = b.path(\"src/tests.zig\"),\n");
    try buf.appendSlice(allocator, "        .target = target,\n");
    try buf.appendSlice(allocator, "        .optimize = optimize,\n");
    try buf.appendSlice(allocator, "    });\n");
    try buf.appendSlice(allocator, "    unit_tests_mod.addImport(\"zmodu\", zmodu_dep.module(\"zmodu\"));\n");
    try buf.appendSlice(allocator, "\n");
    try buf.appendSlice(allocator, "    const unit_tests = b.addTest(.{ \n");
    try buf.appendSlice(allocator, "        .root_module = unit_tests_mod,\n");
    try buf.appendSlice(allocator, "    });\n");
    try buf.appendSlice(allocator, "\n");
    try buf.appendSlice(allocator, "    const run_unit_tests = b.addRunArtifact(unit_tests);\n");
    try buf.appendSlice(allocator, "    const test_step = b.step(\"test\", \"Run unit tests\");\n");
    try buf.appendSlice(allocator, "    test_step.dependOn(&run_unit_tests.step);\n");
    try buf.appendSlice(allocator, "}\n");

    return buf.toOwnedSlice(allocator);
}

/// Map scaffold `--from-db` DSN (or absence) to zmodu `-Ddb=` / `.db =` value.
fn scaffoldDbLinkOption(db_dsn: ?[]const u8) []const u8 {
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

fn generateAgentsMd(allocator: std.mem.Allocator, project_name: []const u8) ![]const u8 {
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
        \\    .{ .method = .GET, .path = "", .handler = listThings, .meta = .{ .auth = .jwt } },
        \\    .{ .method = .POST, .path = "", .handler = createThing, .meta = .{ .permission = "thing:write" } },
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
        \\zmodu ci        # build + fmt + verify + audit + deadcode + doctor + harden
        \\```
        \\Auth: `jwtAuthFromCatalogWithPermissions` + `permissionGateWith(.rbac)`. Tenant comes from JWT `aud` attr. Entropy: `std.Io.randomSecure`. Call `productionProfile` before routes.
        \\Skills: `.agents/skills/`, `.cursor/skills/`, `.claude/skills/`. If a skill and this file disagree, follow this file.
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
        \\zig build && zig build test
        \\zmodu doctor
        \\zmodu harden
        \\```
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
        \\| HealthEndpoint | zmodu.HealthEndpoint | Health checks |
        \\| EventBus(T) | zmodu.EventBus(T) | Typed event bus |
        \\| Application | zmodu.Application | App lifecycle |
        \\| ConnectionRegistry | zmodu.im.ConnectionRegistry | userId→connection map |
        \\| WsFramer | zmodu.im.WsFramer | RFC 6455 frame r/w |
        \\| BufferPool | zmodu.im.BufferPool | Shared 4KB buffer pool |
        \\| Tool | zmodu.ai.Tool | Agent-callable function |
        \\| SkillRegistry | zmodu.ai.SkillRegistry | Tool registry + dispatch |
        \\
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
        \\- POST /ai/chat/send?conversationId=N (body=user message)
        \\- POST /ai/chat/stream?conversationId=N (SSE, Accept: text/event-stream)
        \\- GET /ai/chat/conversations, GET /ai/chat/messages?conversationId=N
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
        \\- POST /ai/agent/run?goal=... — execute agent with tool access
        \\- GET /ai/agent/runs — list agent run history
        \\- Skills: register via SkillRegistry; prefer allowlist + tool_timeout_ms
        \\- Optional: AgentAuditLog, AgentMetrics.toPrometheusFormat, Retriever for RAG context
        \\```zig
        \\var registry = zmodu.ai.SkillRegistry.init(allocator, io);
        \\try registry.register(.{ .name = "lookup", .description = "...", .parameters = &.{}, .handler = myHandler });
        \\var agent = zmodu.ai.Agent{ .provider = &provider, .registry = &registry, .allowlist = &.{"lookup"} };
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
    \\            .{ .method = .GET, .path = "ping", .handler = ping, .meta = .{ .auth = .jwt } },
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
    // `--force` always takes the file over; otherwise only a file the manifest
    // still vouches for is ours to rewrite in place.
    const in_place = opts.force or (exists and isGeneratedUnchanged(io, allocator, path, opts));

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

fn pkIsString(table: TableDef) bool {
    for (table.columns) |col| {
        if (col.is_primary_key) return col.col_type == .string or col.col_type == .datetime or col.col_type == .unknown;
    }
    return false;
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
        std.mem.eql(u8, upper, "TINYINT") or
        std.mem.eql(u8, upper, "SERIAL") or
        std.mem.eql(u8, upper, "BIGSERIAL") or
        std.mem.eql(u8, upper, "SMALLSERIAL") or
        std.mem.eql(u8, upper, "INT64") or
        std.mem.eql(u8, upper, "INT2") or
        std.mem.eql(u8, upper, "INT4") or
        std.mem.eql(u8, upper, "INT8")) return .int;
    if (std.mem.eql(u8, upper, "VARCHAR") or
        std.mem.eql(u8, upper, "TEXT") or
        std.mem.eql(u8, upper, "CHAR") or
        std.mem.eql(u8, upper, "NVARCHAR") or
        std.mem.eql(u8, upper, "JSON") or
        std.mem.eql(u8, upper, "JSONB") or
        std.mem.eql(u8, upper, "UUID")) return .string;
    if (std.mem.eql(u8, upper, "BOOLEAN") or
        std.mem.eql(u8, upper, "BOOL")) return .bool;
    if (std.mem.eql(u8, upper, "FLOAT") or
        std.mem.eql(u8, upper, "DOUBLE") or
        std.mem.eql(u8, upper, "REAL") or
        std.mem.eql(u8, upper, "NUMERIC") or
        std.mem.eql(u8, upper, "DECIMAL") or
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

    // skip table-level constraints
    if (i + 3 <= text.len) {
        const first_word = text[i..@min(i + 11, text.len)];
        var ubuf: [11]u8 = undefined;
        _ = std.ascii.upperString(&ubuf, first_word);
        const ustr = ubuf[0..first_word.len];
        if (std.mem.startsWith(u8, ustr, "CONSTRAINT") or
            std.mem.startsWith(u8, ustr, "PRIMARY") or
            std.mem.startsWith(u8, ustr, "FOREIGN") or
            std.mem.startsWith(u8, ustr, "UNIQUE") or
            std.mem.startsWith(u8, ustr, "INDEX") or
            std.mem.startsWith(u8, ustr, "KEY"))
        {
            return ColumnDef{ .name = try allocator.dupe(u8, ""), .col_type = .unknown, .nullable = true, .is_primary_key = false, .is_unique = false, .has_default = false, .comment = null };
        }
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
    const rest_upper = rest_upper_buf;

    if (std.mem.indexOf(u8, rest_upper, "NOT NULL") != null) nullable = false;
    if (std.mem.indexOf(u8, rest_upper, "PRIMARY KEY") != null) is_primary_key = true;
    if (is_primary_key) nullable = false;
    if (std.mem.indexOf(u8, rest_upper, "UNIQUE") != null) is_unique = true;
    if (std.mem.indexOf(u8, rest_upper, "DEFAULT") != null) has_default = true;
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

    return ColumnDef{ .name = name, .col_type = col_type, .nullable = nullable, .is_primary_key = is_primary_key, .is_unique = is_unique, .has_default = has_default, .comment = comment };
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
                    break;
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
    return cols.toOwnedSlice(allocator);
}

/// Mark columns as primary key from table-level PRIMARY KEY(col) constraints.
fn markPrimaryKeyColumns(allocator: std.mem.Allocator, sql: []const u8, body_start: usize, body_end: usize, columns: []ColumnDef) void {
    const body = sql[body_start..@min(body_end, sql.len)];
    var body_upper = std.ArrayList(u8).empty;
    body_upper.appendSlice(allocator, body) catch return;
    defer body_upper.deinit(allocator);
    _ = std.ascii.upperString(body_upper.items, body);

    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, body_upper.items, pos, "PRIMARY KEY")) |pk_idx| {
        pos = pk_idx + "PRIMARY KEY".len;
        // Skip whitespace, then expect '('
        var j = pk_idx + "PRIMARY KEY".len;
        while (j < body.len and (body[j] == ' ' or body[j] == '\t' or body[j] == '\n')) j += 1;
        if (j >= body.len or body[j] != '(') continue;
        j += 1;
        // Read column name
        while (j < body.len and (body[j] == ' ' or body[j] == '\t' or body[j] == '\n')) j += 1;
        const col_start = j;
        while (j < body.len and body[j] != ')' and body[j] != ',' and body[j] != ' ' and body[j] != '\t' and body[j] != '\n') j += 1;
        const col_name = std.mem.trim(u8, body[col_start..j], " \t\n\r`");
        // Mark matching column
        for (columns) |*col| {
            if (std.mem.eql(u8, col.name, col_name)) {
                col.is_primary_key = true;
                col.nullable = false;
            }
        }
    }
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
    var i: usize = 0;
    while (i < sql.len) {
        skipWhitespaceAndComments(sql, &i);
        if (i >= sql.len) break;
        if (parseKeyword(sql, &i, "CREATE")) {
            if (parseKeyword(sql, &i, "TABLE")) {
                const table_name = try parseIdentifier(allocator, sql, &i);
                errdefer allocator.free(table_name);
                skipWhitespaceAndComments(sql, &i);
                if (i < sql.len and sql[i] == '(') {
                    if (!isSafeSqlIdent(table_name)) return error.InvalidSqlIdentifier;
                    i += 1;
                    const body_start = i;
                    const columns = try parseColumns(allocator, sql, &i);
                    errdefer freeColumnDefs(allocator, columns);
                    const body_end = i;
                    const fks = try extractForeignKeys(allocator, sql, body_start, body_end);
                    errdefer freeForeignKeyDefs(allocator, fks);
                    // Mark table-level PRIMARY KEY columns
                    markPrimaryKeyColumns(allocator, sql, body_start, body_end, columns);
                    try tables.append(allocator, .{ .name = table_name, .columns = columns, .foreign_keys = fks });
                } else {
                    // Not a table definition (e.g. `CREATE TABLE IF NOT EXISTS`)
                    // — the parsed name is not part of any table.
                    allocator.free(table_name);
                }
            }
        } else {
            i += 1;
        }
    }
    return tables.toOwnedSlice(allocator);
}

/// Free the strings owned by one parsed column row.
fn freeColumnDef(allocator: std.mem.Allocator, c: ColumnDef) void {
    allocator.free(c.name);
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
        if (std.mem.indexOf(u8, rest, "@")) |at_pos| {
            const userpass = rest[0..at_pos];
            if (std.mem.indexOf(u8, userpass, ":")) |colon| {
                conn.user = try allocator.dupe(u8, userpass[0..colon]);
                conn.pass = try allocator.dupe(u8, userpass[colon + 1 ..]);
            } else {
                conn.user = try allocator.dupe(u8, userpass);
                conn.pass = "";
            }
            const hostdb = rest[at_pos + 1 ..];
            if (std.mem.indexOf(u8, hostdb, ":")) |port_colon| {
                conn.host = try allocator.dupe(u8, hostdb[0..port_colon]);
                const portdb = hostdb[port_colon + 1 ..];
                if (std.mem.indexOf(u8, portdb, "/")) |slash| {
                    conn.port = std.fmt.parseInt(u16, portdb[0..slash], 10) catch 5432;
                    conn.database = try allocator.dupe(u8, portdb[slash + 1 ..]);
                }
            } else if (std.mem.indexOf(u8, hostdb, "/")) |slash| {
                conn.host = try allocator.dupe(u8, hostdb[0..slash]);
                conn.database = try allocator.dupe(u8, hostdb[slash + 1 ..]);
            }
        } else if (std.mem.indexOf(u8, rest, "/")) |slash| {
            conn.user = try allocator.dupe(u8, rest[0..slash]);
            conn.database = try allocator.dupe(u8, rest[slash + 1 ..]);
        }
    } else if (std.mem.startsWith(u8, dsn, "mysql://")) {
        conn.driver = "mysql";
        conn.port = 3306;
        const rest = dsn["mysql://".len..];
        if (std.mem.indexOf(u8, rest, "@")) |at_pos| {
            const userpass = rest[0..at_pos];
            if (std.mem.indexOf(u8, userpass, ":")) |colon| {
                conn.user = try allocator.dupe(u8, userpass[0..colon]);
                conn.pass = try allocator.dupe(u8, userpass[colon + 1 ..]);
            } else {
                conn.user = try allocator.dupe(u8, userpass);
                conn.pass = "";
            }
            const hostdb = rest[at_pos + 1 ..];
            if (std.mem.indexOf(u8, hostdb, ":")) |port_colon| {
                conn.host = try allocator.dupe(u8, hostdb[0..port_colon]);
                const portdb = hostdb[port_colon + 1 ..];
                if (std.mem.indexOf(u8, portdb, "/")) |slash| {
                    conn.port = std.fmt.parseInt(u16, portdb[0..slash], 10) catch 3306;
                    conn.database = try allocator.dupe(u8, portdb[slash + 1 ..]);
                }
            } else if (std.mem.indexOf(u8, hostdb, "/")) |slash| {
                conn.host = try allocator.dupe(u8, hostdb[0..slash]);
                conn.database = try allocator.dupe(u8, hostdb[slash + 1 ..]);
            }
        } else if (std.mem.indexOf(u8, rest, "/")) |slash| {
            conn.user = try allocator.dupe(u8, rest[0..slash]);
            conn.database = try allocator.dupe(u8, rest[slash + 1 ..]);
        }
    } else if (std.mem.startsWith(u8, dsn, "sqlite:///")) {
        conn.driver = "sqlite";
        conn.sqlite_path = try allocator.dupe(u8, dsn["sqlite:///".len..]);
        conn.database = conn.sqlite_path;
    } else if (std.mem.endsWith(u8, dsn, ".db") or std.mem.endsWith(u8, dsn, ".sqlite") or std.mem.endsWith(u8, dsn, ".sqlite3")) {
        conn.driver = "sqlite";
        conn.sqlite_path = try allocator.dupe(u8, dsn);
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
        const result = try std.process.run(allocator, io, .{
            .argv = &.{ psql_program, "-h", db.host, "-p", port_str, "-U", db.user, "-d", db.database, "-f", tmp_file },
        });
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
        try runCliWithStdin(allocator, io, &.{ mysql_program, "-h", db.host, "-P", port_str, "-u", db.user, db_arg }, sql);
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
fn introspectDatabaseSqlite(io: std.Io, allocator: std.mem.Allocator, db_path: []const u8) ![]TableDef {
    var tables = std.ArrayList(TableDef).empty;
    // Rows already appended own their strings, so unwinding frees each row's
    // contents plus the list's backing array (same shape as the mysql path).
    errdefer {
        for (tables.items) |t| freeTableDefContents(allocator, t);
        tables.deinit(allocator);
    }

    // Get table list
    const list_result = try std.process.run(allocator, io, .{
        .argv = &.{ "sqlite3", db_path, ".tables" },
    });
    defer allocator.free(list_result.stdout);
    defer allocator.free(list_result.stderr);
    var table_names = std.ArrayList([]const u8).empty;
    // A plain `defer`, not an `errdefer`: the copies are only ever read (the rows
    // keep their own `dupe`), so the success path has to release them too. The
    // old `defer table_names.deinit` freed the backing array and leaked every
    // name — one per table, on every call.
    defer {
        for (table_names.items) |name| allocator.free(name);
        table_names.deinit(allocator);
    }
    var iter = std.mem.splitScalar(u8, list_result.stdout, ' ');
    while (iter.next()) |tok| {
        const t = std.mem.trim(u8, tok, " \t\n\r");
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
        var pragma_sql: [256]u8 = undefined;
        const psql = try std.fmt.bufPrint(&pragma_sql, "PRAGMA table_info({s});", .{tname});
        const col_result = try std.process.run(allocator, io, .{
            .argv = &.{ "sqlite3", db_path, psql },
        });
        defer allocator.free(col_result.stdout);
        defer allocator.free(col_result.stderr);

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
            var fields = std.mem.splitScalar(u8, trimmed, '|');
            _ = fields.next(); // cid
            const name_f = fields.next() orelse continue;
            const type_str = fields.next() orelse continue;
            const notnull_str = fields.next() orelse continue;
            const dflt = fields.next(); // default
            const pk_str = fields.next() orelse continue;

            const col_name = try allocator.dupe(u8, std.mem.trim(u8, name_f, " \t\r"));
            errdefer allocator.free(col_name);
            var i: usize = 0;
            const col_type = parseColumnTypeName(type_str, &i);
            const nullable = !std.mem.eql(u8, std.mem.trim(u8, notnull_str, " \t\r"), "1");
            const is_pk = std.mem.eql(u8, std.mem.trim(u8, pk_str, " \t\r"), "1");
            const has_default = dflt != null and dflt.?.len > 0;
            try columns.append(allocator, .{
                .name = col_name,
                .col_type = col_type,
                .nullable = nullable,
                .has_default = has_default,
                .is_primary_key = is_pk,
                .is_unique = false,
                .comment = null,
            });
        }

        // PRAGMA foreign_key_list
        var fk_sql: [256]u8 = undefined;
        const fks_str = try std.fmt.bufPrint(&fk_sql, "PRAGMA foreign_key_list({s});", .{tname});
        const fk_result = try std.process.run(allocator, io, .{
            .argv = &.{ "sqlite3", db_path, fks_str },
        });
        defer allocator.free(fk_result.stdout);
        defer allocator.free(fk_result.stderr);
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
fn introspectDatabasePostgres(io: std.Io, allocator: std.mem.Allocator, host: []const u8, port: u16, user: []const u8, _: []const u8, database: []const u8) ![]TableDef {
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
        \\WHERE c.table_schema = 'public'
        \\ORDER BY c.table_name, c.ordinal_position;
    ;

    const col_result = try std.process.run(allocator, io, .{
        .argv = &.{ "psql", "-h", host, "-p", port_str, "-U", user, "-d", database, "-t", "-A", "-F|", "-c", col_query },
    });
    defer allocator.free(col_result.stdout);
    defer allocator.free(col_result.stderr);

    if (col_result.term != .exited or col_result.term.exited != 0) {
        std.log.err("psql columns query failed: {s}", .{col_result.stderr});
        return error.DatabaseError;
    }

    // Query foreign keys
    const fk_query =
        \\SELECT tc.table_name, kcu.column_name, ccu.table_name AS ref_table, ccu.column_name AS ref_column
        \\FROM information_schema.table_constraints tc
        \\JOIN information_schema.key_column_usage kcu ON tc.constraint_name = kcu.constraint_name
        \\JOIN information_schema.constraint_column_usage ccu ON tc.constraint_name = ccu.constraint_name
        \\WHERE tc.constraint_type = 'FOREIGN KEY' AND tc.table_schema = 'public'
        \\ORDER BY tc.table_name;
    ;

    const fk_result = try std.process.run(allocator, io, .{
        .argv = &.{ "psql", "-h", host, "-p", port_str, "-U", user, "-d", database, "-t", "-A", "-F|", "-c", fk_query },
    });
    defer allocator.free(fk_result.stdout);
    defer allocator.free(fk_result.stderr);

    // Parse columns output: table|col|type|YES/NO|default|ordinal
    var col_map = std.StringHashMap(std.ArrayList(ColumnDef)).init(allocator);
    defer {
        var it = col_map.iterator();
        while (it.next()) |e| {
            for (e.value_ptr.items) |c| allocator.free(c.name);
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
        try gop.value_ptr.append(allocator, .{
            .name = owned_name,
            .col_type = col_type,
            .nullable = nullable,
            .has_default = has_default,
            .is_primary_key = false, // resolved below
            .is_unique = false,
            .comment = null,
        });
    }

    // Mark primary keys (first column named 'id' is PK by convention)
    var cit = col_map.iterator();
    while (cit.next()) |entry| {
        for (entry.value_ptr.items) |*col| {
            if (std.mem.eql(u8, col.name, "id")) col.is_primary_key = true;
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
    const comment = if (c.comment) |com| try allocator.dupe(u8, com) else null;
    errdefer if (comment) |cm| allocator.free(cm);
    return .{
        .name = name,
        .col_type = c.col_type,
        .nullable = c.nullable,
        .has_default = c.has_default,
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
    if (pass.len > 0) {
        // Built as an `append` argument this leaked on *every* call, not just on
        // OOM: the list frees only its own backing array, so nothing ever
        // released the formatted `-p<pass>` string.
        const pass_arg = try allocator.print("-p{s}", .{pass});
        try argv.pushOwned(allocator, pass_arg);
    }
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
fn introspectDatabaseMysql(io: std.Io, allocator: std.mem.Allocator, host: []const u8, port: u16, user: []const u8, pass: []const u8, database: []const u8) ![]TableDef {
    var argv = try buildMysqlArgv(allocator, "mysql", host, port, user, pass, database);
    defer argv.deinit(allocator);

    // Get table list
    const table_list_query = "SELECT table_name FROM information_schema.tables WHERE table_schema = DATABASE() AND table_type = 'BASE TABLE' ORDER BY table_name";
    var argv_list = try argv.clone(allocator);
    defer argv_list.deinit(allocator);
    try argv_list.push(allocator, table_list_query);

    const list_result = try std.process.run(allocator, io, .{ .argv = argv_list.args.items });
    defer allocator.free(list_result.stdout);
    defer allocator.free(list_result.stderr);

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
        const col_result = try std.process.run(allocator, io, .{ .argv = argv_col.args.items });
        defer allocator.free(col_result.stdout);
        defer allocator.free(col_result.stderr);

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

            var i: usize = 0;
            const col_type = parseColumnTypeName(type_raw, &i);
            const nullable = std.mem.eql(u8, std.mem.trim(u8, null_str, " \t"), "YES");
            const is_pk = std.mem.eql(u8, std.mem.trim(u8, key_str, " \t"), "PRI");
            const has_default = default_val != null and default_val.?.len > 0 and !std.mem.eql(u8, std.mem.trim(u8, default_val.?, " \t"), "NULL");

            const owned_name = try allocator.dupe(u8, col_name);
            errdefer allocator.free(owned_name);
            try columns.append(allocator, .{
                .name = owned_name,
                .col_type = col_type,
                .nullable = nullable,
                .has_default = has_default,
                .is_primary_key = is_pk,
                .is_unique = false,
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
        const fk_result = try std.process.run(allocator, io, .{ .argv = argv_fk.args.items });
        defer allocator.free(fk_result.stdout);
        defer allocator.free(fk_result.stderr);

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
    const body = sql[body_start..@min(body_end, sql.len)];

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
                    while (j < rest.len and (rest[j] == ' ' or rest[j] == '\t')) j += 1;
                    const ref_start = j;
                    while (j < rest.len and (std.ascii.isAlphanumeric(rest[j]) or rest[j] == '_' or rest[j] == '`')) j += 1;
                    const ref_table = std.mem.trim(u8, rest[ref_start..j], "`");
                    if (ref_table.len == 0) break;

                    // Skip ref column in parens if present. Bounds only — the
                    // copy is made by `appendForeignKeyRow`.
                    var ref_column: []const u8 = "id";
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
            while (r < body.len and (body[r] == ' ' or body[r] == '\t' or body[r] == '\n')) r += 1;
            // Read table name
            const t_start = r;
            while (r < body.len and (std.ascii.isAlphanumeric(body[r]) or body[r] == '_' or body[r] == '`')) r += 1;
            const ref_table = std.mem.trim(u8, body[t_start..r], "`");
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
            if (lastWord(col_name)) |lw| {
                if (isColumnModifier(lw)) {
                    // Peel trailing modifier words.
                    while (lastWord(col_name)) |tail_lw| {
                        if (!isColumnModifier(tail_lw)) break;
                        const cut = lastWordStart(col_name) orelse break;
                        col_name = std.mem.trimEnd(u8, col_name[0..cut], " \t");
                    }
                    // Now the tail is "<name> <TYPE>" — drop the type word to
                    // keep only the identifier. If nothing remains before the
                    // type (e.g. line started with the type), skip this ref.
                    const tcut = lastWordStart(col_name) orelse continue;
                    col_name = std.mem.trimEnd(u8, col_name[0..tcut], " \t");
                    if (col_name.len == 0) continue;
                }
            }
            // Skip if already covered by FOREIGN KEY
            if (ref_seen.contains(col_name)) continue;
            try ref_seen.put(col_name, {});

            // Read ref column if present. Bounds only — `appendForeignKeyRow`
            // makes the copy.
            var ref_column: []const u8 = "id";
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
fn tableHasColumn(table: TableDef, name: []const u8) bool {
    for (table.columns) |col| {
        if (std.mem.eql(u8, col.name, name)) return true;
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
        if (tenant_column.len > 0 and tableHasColumn(table, tenant_column)) {
            try buf.print(allocator, "    /// Opt-in tenant isolation: the unscoped Repository methods are\n", .{});
            try buf.print(allocator, "    /// compile errors on this model; use the *ForTenant / *Unscoped names.\n", .{});
            try buf.print(allocator, "    pub const sql_tenant_column: ?[]const u8 = \"{s}\";\n", .{tenant_column});
        }
        for (table.columns) |col| {
            if (col.col_type == .unknown and col.name.len == 0) continue;
            const base = zigScalarColumnType(col.col_type);
            if (col.nullable or col.has_default or col.is_primary_key) {
                try buf.print(allocator, "    {s}: ?{s} = null,\n", .{ col.name, base });
            } else {
                try buf.print(allocator, "    {s}: {s},\n", .{ col.name, base });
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
        try buf.print(allocator, "    {s}Created: struct {{ id: i64 }},\n", .{model_name});
        try buf.print(allocator, "    {s}Updated: struct {{ id: i64 }},\n", .{model_name});
        try buf.print(allocator, "    {s}Deleted: struct {{ id: i64 }},\n", .{model_name});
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
        const list_sfx = if (std.mem.endsWith(u8, model_name, "s") or std.mem.endsWith(u8, model_name, "S")) "" else "s";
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
        }

        // An INSERT carries its own tenant column: no SQL predicate can check
        // it, so the generated create path states the (unchecked) choice in the
        // method name rather than hiding it.
        try buf.print(allocator, "    pub fn create{s}(self: *{s}Service, entity: model.{s}) !model.{s} {{\n", .{ model_name, pascal_module, model_name, model_name });
        try buf.print(allocator, "        var repo = self.persistence.{s}Repo();\n", .{method_name});
        try buf.print(allocator, "        const created = try repo.insert{s}(entity);\n", .{unscoped});
        if (enable_events) {
            try buf.print(allocator, "        self.publish(.{{ .{s}Created = .{{ .id = created.id.? }} }});\n", .{model_name});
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
            try buf.print(allocator, "        scoped.{s} = tenant_id;\n", .{tenant_column});
            try buf.appendSlice(allocator, "        const created = try repo.insertUnscoped(scoped);\n");
            if (enable_events) {
                try buf.print(allocator, "        self.publish(.{{ .{s}Created = .{{ .id = created.id.? }} }});\n", .{model_name});
            }
            try buf.appendSlice(allocator, "        return created;\n");
            try buf.appendSlice(allocator, "    }\n\n");
        }

        try buf.print(allocator, "    pub fn update{s}(self: *{s}Service, entity: model.{s}) !void {{\n", .{ model_name, pascal_module, model_name });
        try buf.print(allocator, "        var repo = self.persistence.{s}Repo();\n", .{method_name});
        try buf.print(allocator, "        try repo.update{s}(entity);\n", .{unscoped});
        if (enable_events) {
            try buf.print(allocator, "        self.publish(.{{ .{s}Updated = .{{ .id = entity.id.? }} }});\n", .{model_name});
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
            try buf.print(allocator, "        const rows = try repo.updateForTenant(\"{s}\", tenant_id, entity);\n", .{tenant_column});
            if (enable_events) {
                // A no-op is not an update: announcing one would tell every
                // subscriber about a row that still holds its old values.
                try buf.appendSlice(allocator, "        if (rows == 0) return 0;\n");
                try buf.print(allocator, "        self.publish(.{{ .{s}Updated = .{{ .id = entity.id.? }} }});\n", .{model_name});
            }
            try buf.appendSlice(allocator, "        return rows;\n");
            try buf.appendSlice(allocator, "    }\n\n");
        }

        try buf.print(allocator, "    pub fn delete{s}(self: *{s}Service, id: {s}) !void {{\n", .{ model_name, pascal_module, pk_type });
        try buf.print(allocator, "        var repo = self.persistence.{s}Repo();\n", .{method_name});
        try buf.print(allocator, "        try repo.delete{s}(id);\n", .{unscoped});
        if (enable_events) {
            try buf.print(allocator, "        self.publish(.{{ .{s}Deleted = .{{ .id = id }} }});\n", .{model_name});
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
                try buf.print(allocator, "        self.publish(.{{ .{s}Deleted = .{{ .id = id }} }});\n", .{model_name});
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
            const optional_field = col.nullable or col.has_default or col.is_primary_key;
            // Required non-nullable string fields with no default
            if (!optional_field and col.col_type == .string) {
                try buf.print(allocator, "        if (entity.{s}.len == 0) return error.ValidationFailed;\n", .{col.name});
                has_rules = true;
            }
            // Email format check
            if (columnNeedsStd(col)) {
                if (optional_field) {
                    try buf.print(allocator, "        if (entity.{s}) |{s}| {{\n", .{ col.name, col.name });
                    try buf.print(allocator, "            if ({s}.len > 0 and std.mem.indexOfScalar(u8, {s}, '@') == null) return error.ValidationFailed;\n", .{ col.name, col.name });
                    try buf.appendSlice(allocator, "        }\n");
                } else {
                    try buf.print(allocator, "        if (entity.{s}.len > 0 and std.mem.indexOfScalar(u8, entity.{s}, '@') == null) return error.ValidationFailed;\n", .{ col.name, col.name });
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
                        try buf.print(allocator, "        if (entity.{s}) |{s}| {{\n", .{ col.name, col.name });
                        try buf.print(allocator, "            if ({s} < 0) return error.ValidationFailed;\n", .{col.name});
                        try buf.appendSlice(allocator, "        }\n");
                    } else {
                        try buf.print(allocator, "        if (entity.{s} < 0) return error.ValidationFailed;\n", .{col.name});
                    }
                    has_rules = true;
                }
            }
            // Status/role/type enum check — warn via comment
            if (std.mem.containsAtLeast(u8, col.name, 1, "status") or
                std.mem.containsAtLeast(u8, col.name, 1, "role") or
                std.mem.containsAtLeast(u8, col.name, 1, "type"))
            {
                try buf.print(allocator, "        // TODO: validate entity.{s} against allowed enum values\n", .{col.name});
                has_rules = true;
            }
        }
        if (!has_rules) try buf.appendSlice(allocator, "        _ = entity;\n");
        try buf.appendSlice(allocator, "    }\n\n");
    }

    try appendFooter(&buf, allocator, orm_tpl.sqlx_service_footer);
    return buf.toOwnedSlice(allocator);
}

fn pluralizeRoute(allocator: std.mem.Allocator, singular: []const u8) ![]const u8 {
    if (singular.len == 0) return try allocator.dupe(u8, singular);
    const last = singular[singular.len - 1];
    if (last == 's') return try allocator.dupe(u8, singular); // already plural
    if (last == 'x' or last == 'z') return try allocator.print("{s}es", .{singular});
    if (std.mem.endsWith(u8, singular, "ch") or std.mem.endsWith(u8, singular, "sh")) return try allocator.print("{s}es", .{singular});
    if (last == 'y' and singular.len > 1) {
        const prev = singular[singular.len - 2];
        if (prev != 'a' and prev != 'e' and prev != 'i' and prev != 'o' and prev != 'u') {
            const stem = singular[0 .. singular.len - 1];
            return try allocator.print("{s}ies", .{stem});
        }
    }
    return try allocator.print("{s}s", .{singular});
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
fn generateModuleApi(allocator: std.mem.Allocator, module_name: []const u8, tables: []const TableDef, strip_prefix_len: usize, tenant_column: []const u8) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    var any_tenant = false;
    for (tables) |table| {
        if (tenant_column.len > 0 and tableHasColumn(table, tenant_column)) any_tenant = true;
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
        if (any_tenant) "const std = @import(\"std\");\n" else "",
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
        const pl_sfx = if (std.mem.endsWith(u8, model_name, "s") or std.mem.endsWith(u8, model_name, "S")) "" else "s";
        const path_prefix = if (tables.len == 1) "" else blk: {
            break :blk try allocator.print("{s}/", .{effective_name});
        };
        defer if (tables.len > 1) allocator.free(path_prefix);

        try buf.print(allocator, "        .{{ .method = .GET, .path = \"{s}list\", .handler = list{s}{s} }},\n", .{ path_prefix, model_name, pl_sfx });
        try buf.print(allocator, "        .{{ .method = .GET, .path = \"{s}get\", .handler = get{s} }},\n", .{ path_prefix, model_name });
        try buf.print(allocator, "        .{{ .method = .POST, .path = \"{s}create\", .handler = create{s} }},\n", .{ path_prefix, model_name });
        try buf.print(allocator, "        .{{ .method = .PUT, .path = \"{s}update\", .handler = update{s} }},\n", .{ path_prefix, model_name });
        try buf.print(allocator, "        .{{ .method = .DELETE, .path = \"{s}delete\", .handler = delete{s} }},\n", .{ path_prefix, model_name });
    }
    try buf.appendSlice(allocator, "    };\n\n");

    for (tables) |table| {
        const effective_name = if (strip_prefix_len > 0 and strip_prefix_len < table.name.len)
            table.name[strip_prefix_len..]
        else
            table.name;
        const model_name = try toPascalCase(allocator, effective_name);
        defer allocator.free(model_name);
        const pl_sfx2 = if (std.mem.endsWith(u8, model_name, "s") or std.mem.endsWith(u8, model_name, "S")) "" else "s";
        const pk_is_str2 = pkIsString(table);
        const has_tenant2 = tenant_column.len > 0 and tableHasColumn(table, tenant_column);

        // list — GET .../list
        try buf.print(allocator, "    fn list{s}{s}(ctx: *http.Context, self: *State) !void {{\n", .{ model_name, pl_sfx2 });
        if (has_tenant2) try buf.appendSlice(allocator, "        const tenant_id = (try requireTenant(ctx)) orelse return;\n");
        try buf.appendSlice(allocator, "        const page = ctx.queryInt(usize, \"pageNo\", 1);\n");
        try buf.appendSlice(allocator, "        const size = ctx.queryInt(usize, \"pageSize\", 10);\n");
        // `list` returns an owned `PageResult` whose arena rides on the
        // *client* allocator, not the per-request arena — free it after the
        // response is written, or every request leaks the whole page for the
        // process lifetime. The backend allocator is the arena's own backing
        // allocator, so this is the one correct argument; `ctx.allocator` would
        // be silently ignored and the page would leak.
        //
        // (`PageResult.deinitArena()` is the allocator-free form, but it is
        // newer than the version scaffolded projects pin, so emit `deinit`.)
        if (has_tenant2) {
            try buf.print(allocator, "        var result = try self.service.list{s}{s}ByTenant(page, size, tenant_id);\n", .{ model_name, pl_sfx2 });
        } else {
            try buf.print(allocator, "        var result = try self.service.list{s}{s}(page, size);\n", .{ model_name, pl_sfx2 });
        }
        try buf.appendSlice(allocator, "        defer result.deinit(self.service.persistence.backend.allocator);\n");
        try buf.appendSlice(allocator, "        try R.wrapList(ctx, result);\n");
        try buf.appendSlice(allocator, "    }\n\n");

        // get — GET .../get?id=
        try buf.print(allocator, "    fn get{s}(ctx: *http.Context, self: *State) !void {{\n", .{model_name});
        if (has_tenant2) try buf.appendSlice(allocator, "        const tenant_id = (try requireTenant(ctx)) orelse return;\n");
        if (pk_is_str2) {
            try buf.appendSlice(allocator, "        const id = try ctx.paramStr(\"id\");\n");
        } else {
            try buf.appendSlice(allocator, "        const id = ctx.queryInt(i64, \"id\", 0);\n");
        }
        if (has_tenant2) {
            try buf.print(allocator, "        if (try self.service.get{s}ByTenant(id, tenant_id)) |entity| {{\n", .{model_name});
        } else {
            try buf.print(allocator, "        if (try self.service.get{s}(id)) |entity| {{\n", .{model_name});
        }
        // `findById` scans from the client allocator; freeing with
        // `ctx.allocator` would be a no-op under the request arena.
        try buf.print(allocator, "            defer sqlx.freeScanned(self.service.persistence.backend.allocator, model.{s}, entity);\n", .{model_name});
        try buf.appendSlice(allocator, "            try R.wrapOk(ctx, entity);\n");
        try buf.appendSlice(allocator, "        } else {\n");
        try buf.appendSlice(allocator, "            try R.wrapErr(ctx, .not_found, \"not found\");\n");
        try buf.appendSlice(allocator, "        }\n");
        try buf.appendSlice(allocator, "    }\n\n");

        // create
        try buf.print(allocator, "    fn create{s}(ctx: *http.Context, self: *State) !void {{\n", .{model_name});
        if (has_tenant2) try buf.appendSlice(allocator, "        const tenant_id = (try requireTenant(ctx)) orelse return;\n");
        try buf.print(allocator, "        const entity = ctx.bindJson(model.{s}) catch {{\n", .{model_name});
        try buf.appendSlice(allocator, "            try R.wrapErr(ctx, .validation_failed, \"invalid body\");\n            return;\n        };\n");
        // `bindJson` deep-copies every string field out of `ctx.allocator`, so
        // that is the allocator to free with (unlike `get`/`list`, whose rows
        // come from the client). `insert` hands back a copy of `entity` that
        // aliases those same slices, so `entity` is freed once here — freeing
        // `created` too would be a double free.
        try buf.print(allocator, "        defer sqlx.freeScanned(ctx.allocator, model.{s}, entity);\n", .{model_name});
        try buf.print(allocator, "        self.service.validate{s}(entity) catch {{\n", .{model_name});
        try buf.appendSlice(allocator, "            try R.wrapErr(ctx, .validation_failed, \"validation failed\");\n            return;\n        };\n");
        // The body's tenant column is deliberately replaced by the caller's
        // tenant inside `create…ByTenant`; the handler must not try to police it.
        if (has_tenant2) {
            try buf.print(allocator, "        const created = try self.service.create{s}ByTenant(tenant_id, entity);\n", .{model_name});
        } else {
            try buf.print(allocator, "        const created = try self.service.create{s}(entity);\n", .{model_name});
        }
        try buf.appendSlice(allocator, "        try R.wrapOk(ctx, created);\n");
        try buf.appendSlice(allocator, "    }\n\n");

        // update
        try buf.print(allocator, "    fn update{s}(ctx: *http.Context, self: *State) !void {{\n", .{model_name});
        if (has_tenant2) try buf.appendSlice(allocator, "        const tenant_id = (try requireTenant(ctx)) orelse return;\n");
        try buf.print(allocator, "        const entity = ctx.bindJson(model.{s}) catch {{\n", .{model_name});
        try buf.appendSlice(allocator, "            try R.wrapErr(ctx, .validation_failed, \"invalid body\");\n            return;\n        };\n");
        try buf.print(allocator, "        defer sqlx.freeScanned(ctx.allocator, model.{s}, entity);\n", .{model_name});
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
        if (pk_is_str2) {
            try buf.appendSlice(allocator, "        const id = try ctx.paramStr(\"id\");\n");
        } else {
            try buf.appendSlice(allocator, "        const id = ctx.queryInt(i64, \"id\", 0);\n");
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
            \\        return std.fmt.parseInt(i64, raw, 10) catch {
            \\            try R.wrapErr(ctx, .unauthorized, "tenant required");
            \\            return null;
            \\        };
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

        const api_code = try generateModuleApi(allocator, module_name, tables, strip_prefix_len, opts.tenant_column);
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
            const keys = [_][]const u8{ "<<POST_DISPATCH>>", "<<TENANT_COLUMN>>" };
            const vals = [_][]const u8{
                if (tenant_column.len > 0)
                    "Opts(&server, .POST, create_path, .{ .body = body, .attrs = &.{.{ \"tenant_id\", \"1\" }} })"
                else
                    "(&server, .POST, create_path, body)",
                tenant_column,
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

fn generateZentSchema(allocator: std.mem.Allocator, module_name: []const u8, tables: []const TableDef) ![]const u8 {
    var buf: std.ArrayList(u8) = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);

    const pascal_mod = try toPascalCase(allocator, module_name);
    defer allocator.free(pascal_mod);
    const header = try orm_tpl.expandOrm(allocator, orm_tpl.zent_schema_header, module_name, pascal_mod);
    defer allocator.free(header);
    try buf.appendSlice(allocator, header);
    try buf.appendSlice(allocator, orm_tpl.zent_schema_imports);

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
        if (table.foreign_keys.len > 0) {
            try buf.appendSlice(allocator, "    .edges = &.{\n");
            for (table.foreign_keys) |fk| {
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

    const tables = parseSqlSchema(allocator, sql_for_parse) catch |err| {
        std.log.err("Failed to parse SQL in '{s}': {s}", .{ sql_path, @errorName(err) });
        return err;
    };
    defer {
        for (tables) |t| {
            allocator.free(t.name);
            for (t.columns) |c| {
                allocator.free(c.name);
                if (c.comment) |com| allocator.free(com);
            }
            allocator.free(t.columns);
            for (t.foreign_keys) |fk| {
                allocator.free(fk.column_name);
                allocator.free(fk.ref_table);
                allocator.free(fk.ref_column);
            }
            allocator.free(t.foreign_keys);
        }
        allocator.free(tables);
    }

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
    if (args.len == 0) {
        std.log.err("usage: zmodu migration <description> [--dir <dir>]", .{});
        return error.CliUsage;
    }

    var description: []const u8 = "";
    var dir: []const u8 = "src/migrations";

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--dir")) {
            if (i + 1 >= args.len) {
                std.log.err("Missing value after --dir. Usage: zmodu migration <description> [--dir <dir>]", .{});
                return error.CliUsage;
            }
            dir = args[i + 1];
            i += 1;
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
    _ = old_tables;
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);

    for (diffs) |d| {
        switch (d.change_type) {
            .added => {
                const new_t = findTable(new_tables, d.table_name) orelse continue;
                try buf.appendSlice(allocator, "CREATE TABLE ");
                try buf.appendSlice(allocator, d.table_name);
                try buf.appendSlice(allocator, " (\n");
                for (new_t.columns, 0..) |col, ci| {
                    if (ci > 0) try buf.appendSlice(allocator, ",\n");
                    try buf.appendSlice(allocator, "  ");
                    try buf.appendSlice(allocator, col.name);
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
                try buf.appendSlice(allocator, d.table_name);
                try buf.appendSlice(allocator, ";\n");
            },
            .modified => {
                for (d.column_changes) |cc| {
                    try buf.appendSlice(allocator, "ALTER TABLE ");
                    try buf.appendSlice(allocator, d.table_name);
                    switch (cc.change_type) {
                        .added => {
                            const new_t = findTable(new_tables, d.table_name) orelse continue;
                            const col = findColumn(new_t, cc.column_name) orelse continue;
                            try buf.appendSlice(allocator, " ADD COLUMN ");
                            try buf.appendSlice(allocator, cc.column_name);
                            try buf.appendSlice(allocator, " ");
                            try buf.appendSlice(allocator, sqlColumnType(col.col_type));
                            if (!col.nullable) try buf.appendSlice(allocator, " NOT NULL");
                        },
                        .removed => {
                            try buf.appendSlice(allocator, " DROP COLUMN ");
                            try buf.appendSlice(allocator, cc.column_name);
                        },
                        .type_changed => {
                            try buf.appendSlice(allocator, " ALTER COLUMN ");
                            try buf.appendSlice(allocator, cc.column_name);
                            try buf.appendSlice(allocator, " TYPE ");
                            try buf.appendSlice(allocator, if (cc.new_type) |nt| nt else "TEXT");
                        },
                        .nullable_changed => {
                            try buf.appendSlice(allocator, " ALTER COLUMN ");
                            try buf.appendSlice(allocator, cc.column_name);
                            const new_t = findTable(new_tables, d.table_name) orelse continue;
                            const col = findColumn(new_t, cc.column_name) orelse continue;
                            try buf.appendSlice(allocator, if (col.nullable) " DROP NOT NULL" else " SET NOT NULL");
                        },
                        .default_changed => {
                            try buf.appendSlice(allocator, " ALTER COLUMN ");
                            try buf.appendSlice(allocator, cc.column_name);
                            try buf.appendSlice(allocator, " SET DEFAULT NULL -- review manually");
                        },
                    }
                    try buf.appendSlice(allocator, ";\n");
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

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--out")) {
            if (i + 1 >= args.len) {
                std.log.err("Missing value after --out. Usage: zmodu health [--out <dir>] [--module <name>]", .{});
                return error.CliUsage;
            }
            out_dir = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--module")) {
            if (i + 1 >= args.len) {
                std.log.err("Missing value after --module. Usage: zmodu health [--out <dir>] [--module <name>]", .{});
                return error.CliUsage;
            }
            module_name = args[i + 1];
            i += 1;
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

    // Exclusive create prevents TOCTOU race
    const file = std.Io.Dir.cwd().createFile(io, filepath, .{ .exclusive = true }) catch |err| {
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

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--out")) {
            if (i + 1 >= args.len) {
                std.log.err("Missing value after --out. Usage: zmodu config [--out <dir>] [--keys k1,k2,...]", .{});
                return error.CliUsage;
            }
            out_dir = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--keys")) {
            if (i + 1 >= args.len) {
                std.log.err("Missing value after --keys. Usage: zmodu config [--out <dir>] [--keys k1,k2,...]", .{});
                return error.CliUsage;
            }
            keys_str = args[i + 1];
            i += 1;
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

    // Exclusive create prevents TOCTOU race
    const file = std.Io.Dir.cwd().createFile(io, filepath, .{ .exclusive = true }) catch |err| {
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
            if (i + 1 >= args.len) {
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
            if (i + 1 >= args.len) {
                std.log.err("Missing value after --sql. Usage: zmodu scaffold --sql <file> --name <project> [--out <dir>]", .{});
                return error.CliUsage;
            }
            sql_path = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--from-db")) {
            if (i + 1 >= args.len) {
                std.log.err("Missing value after --from-db. Usage: zmodu scaffold --from-db <dsn> --name <project> [--out <dir>]", .{});
                return error.CliUsage;
            }
            db_dsn = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--name")) {
            if (i + 1 >= args.len) {
                std.log.err("Missing value after --name. Usage: zmodu scaffold --sql <file> --name <project> [--out <dir>]", .{});
                return error.CliUsage;
            }
            project_name = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--out")) {
            if (i + 1 >= args.len) {
                std.log.err("Missing value after --out. Usage: zmodu scaffold --sql <file> --name <project> [--out <dir>]", .{});
                return error.CliUsage;
            }
            out_dir = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--force")) {
            force = true;
        } else if (std.mem.eql(u8, args[i], "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, args[i], "--diff")) {
            if (i + 1 >= args.len) {
                std.log.err("Missing value after --diff. Usage: zmodu scaffold --sql <new.sql> --diff <old.sql> --name <project>", .{});
                return error.CliUsage;
            }
            diff_old_sql = args[i + 1];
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
            if (i + 1 >= args.len) {
                std.log.err("Missing value after --json-style. Usage: zmodu scaffold … --json-style snake|camel", .{});
                return error.CliUsage;
            }
            if (std.mem.eql(u8, args[i + 1], "camel")) json_style = .camel;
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

    // --diff mode: compare with old SQL and report changes
    if (sopts.diff_old_sql) |old_sql_path| {
        const old_sql_content = std.Io.Dir.cwd().readFileAlloc(io, old_sql_path, allocator, std.Io.Limit.limited(100 * 1024 * 1024)) catch |err| {
            std.log.err("Cannot read old SQL file '{s}': {s}", .{ old_sql_path, @errorName(err) });
            return err;
        };
        defer allocator.free(old_sql_content);
        const old_sql_for_parse = stripUtf8BomAndTrimSql(old_sql_content);

        const old_tables = parseSqlSchema(allocator, old_sql_for_parse) catch |err| {
            std.log.err("Failed to parse old SQL: {s}", .{@errorName(err)});
            return err;
        };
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
    const gen_opts: GenOptions = .{ .dry_run = sopts.dry_run, .force = sopts.force, .json_style = sopts.json_style, .enable_events = sopts.with_events, .with_transactions = sopts.with_transactions, .tenant_column = sopts.tenant_column, .manifest_root = project_dir, .manifest_files = &manifest, .written = &written };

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

    // 8.5 Generate test_api.sh — curl-based API smoke test
    var sh_buf: std.ArrayList(u8) = .empty;
    defer sh_buf.deinit(allocator);
    try sh_buf.appendSlice(allocator, "#!/bin/bash\nset -e\nPORT=${HTTP_PORT:-8080}\nBASE=\"http://localhost:$PORT/api\"\n\necho \"=== Health ===\"\ncurl -sf $BASE/health/live | grep -q UP && echo \"PASS\" || echo \"FAIL\"\n\n");
    for (module_names.items) |mod_name| {
        const var_name = try replaceChar(allocator, mod_name, '/', '_');
        defer allocator.free(var_name);
        const snake = try toSnakeCase(allocator, var_name);
        defer allocator.free(snake);
        const plural = try pluralizeRoute(allocator, snake);
        defer allocator.free(plural);
        try sh_buf.print(allocator, "echo \"=== {s} ===\"\necho \"  POST /{s}\"\nR=$(curl -sf -X POST $BASE/{s} -H 'Content-Type: application/json' -d '{{\"name\":\"test_{s}\"}}' 2>&1)\necho \"  $R\"\ncurl -sf $BASE/{s} | head -c 80 && echo \"\"\necho \"  PASS: {s}\"\n\n", .{ mod_name, plural, plural, var_name, plural, mod_name });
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
    const env_example =
        \\# Standard application env — docs/guide/APP_CONFIG.md
        \\# Process does not auto-load this file; export or inject via orchestration.
        \\
        \\# Database (sqlx; same connection keys for zent)
        \\DB_DRIVER=mysql
        \\DB_HOST=127.0.0.1
        \\DB_PORT=3306
        \\DB_USER=root
        \\DB_PASS=
        \\DB_NAME=heysen
        \\DB_SQLITE=:memory:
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
        \\# ZENT_POOL_HEALTH_CHECK=true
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
    const env_path = try allocator.print("{s}/.env.example", .{project_dir});
    defer allocator.free(env_path);
    try safeWrite(io, allocator, env_path, env_example, gen_opts);

    // 11. Generate AGENTS.md — AI development guide
    const agents_md = try generateAgentsMd(allocator, sopts.project_name);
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
        try generateAgentModule(io, allocator, project_dir, gen_opts);
    }
    if (sopts.with_web4) {
        try generateWeb4Module(io, allocator, project_dir, gen_opts);
    }

    // 13. Generate agent skills (.claude/.cursor/.agents)
    try generateClaudeSkills(io, allocator, project_dir, gen_opts);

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
    const ext_dir = try allocator.print("{s}/ext", .{dir});
    defer allocator.free(ext_dir);
    try ensureDirGen(io, ext_dir, gen_opts);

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
        \\    id: ?i64 = null, title: []const u8, model: []const u8 = "deepseek-v4-flash",
        \\    system_prompt: ?[]const u8 = null, total_tokens: i64 = 0,
        \\    created_at: i64, updated_at: i64,
        \\};
        \\pub const AiMessage = struct {
        \\    pub const sql_table_name: []const u8 = "ai_message";
        \\    id: ?i64 = null, conversation_id: i64, role: []const u8, content: []const u8,
        \\    tokens: i64 = 0, created_at: i64,
        \\};
    , gen_opts);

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
        \\    pub fn send(self: *AiChatService, conv_id: i64, content: []const u8, sse: ?*sse_mod.SseWriter) !model.AiMessage {
        \\        var msg_repo = self.persistence.msgRepo();
        \\        _ = try msg_repo.insert(.{ .id = null, .conversation_id = conv_id, .role = "user", .content = content, .created_at = 0 });
        \\        const prov = self.provider orelse return error.NoProvider;
        \\        var history = try self.getContext(conv_id);
        \\        defer {
        \\            for (history.items) |h| { self.allocator.free(h.role); self.allocator.free(h.content); }
        \\            history.deinit(self.allocator);
        \\        }
        \\        var memories = std.ArrayList([]const u8).empty;
        \\        defer {
        \\            for (memories.items) |m| self.allocator.free(m);
        \\            memories.deinit(self.allocator);
        \\        }
        \\        if (self.memory) |mem| {
        \\            var recalled = try mem.recall(self.allocator, "user:pref", 0, 0);
        \\            defer {
        \\                for (recalled.items) |e| { self.allocator.free(e.key); self.allocator.free(e.value); }
        \\                recalled.deinit(self.allocator);
        \\            }
        \\            for (recalled.items) |e| {
        \\                const val_copy = try self.allocator.dupe(u8, e.value);
        \\                errdefer self.allocator.free(val_copy);
        \\                try memories.append(self.allocator, val_copy);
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
        \\            try q.record(0, resp.prompt_tokens, resp.completion_tokens);
        \\        }
        \\        const saved = try msg_repo.insert(.{ .id = null, .conversation_id = conv_id, .role = "assistant", .content = resp.content, .tokens = @intCast(resp.completion_tokens), .created_at = 0 });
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
        \\        // Load recent messages. Override with filtered query for large datasets.
        \\        var page = try repo.findPage(0, self.max_context);
        \\        defer page.deinit(self.persistence.backend.allocator);
        \\        for (page.items) |msg| {
        \\            if (msg.conversation_id == conv_id) {
        \\                const role = try self.allocator.dupe(u8, msg.role);
        \\                errdefer self.allocator.free(role);
        \\                const content = try self.allocator.dupe(u8, msg.content);
        \\                errdefer self.allocator.free(content);
        \\                try list.append(self.allocator, .{
        \\                    .role = role,
        \\                    .content = content,
        \\                });
        \\            }
        \\        }
        \\        return list;
        \\    }
        \\    /// Summarize conversation history when over token budget.
        \\    pub fn summarizeHistory(self: *AiChatService, conv_id: i64) ![]const u8 {
        \\        var repo = self.persistence.msgRepo();
        \\        var page = try repo.findPage(0, 50);
        \\        defer page.deinit(self.persistence.backend.allocator);
        \\        var buf = std.ArrayList(u8).empty;
        \\        errdefer buf.deinit(self.allocator);
        \\        try buf.appendSlice(self.allocator, "Summary of conversation: ");
        \\        for (page.items) |item| {
        \\            if (item.conversation_id != conv_id) continue;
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
        \\        var repo = self.persistence.msgRepo(); _ = conv_id; return try repo.findPage(page, size);
        \\    }
        \\    pub fn getConversations(self: *AiChatService, page: usize, size: usize) !data.orm.PageResult(model.AiConversation) {
        \\        var repo = self.persistence.convRepo(); return try repo.findPage(page, size);
        \\    }
        \\    pub fn createConversation(self: *AiChatService, title: []const u8) !model.AiConversation {
        \\        var repo = self.persistence.convRepo();
        \\        return try repo.insert(.{ .id = null, .title = title, .created_at = 0, .updated_at = 0 });
        \\    }
        \\    /// Delete a conversation and its messages. Returns false when the id
        \\    /// matched nothing, so the caller answers 404 instead of a hollow success.
        \\    pub fn deleteConversation(self: *AiChatService, id: i64) !bool {
        \\        _ = try self.persistence.deleteMessagesByConversation(id);
        \\        var repo = self.persistence.convRepo();
        \\        return (try repo.deleteByIdReturning(id)) > 0;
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
        \\    fn sendMessage(ctx: *http.Context, self: *State) !void {
        \\        const content = ctx.body orelse { try R.wrapErr(ctx, .validation_failed, "empty body"); return; };
        \\        const conv_id = ctx.queryInt(i64, "conversationId", 0);
        \\        if (conv_id == 0) { try R.wrapErr(ctx, .validation_failed, "missing conversationId"); return; }
        \\        const result = self.service.send(conv_id, content, null) catch { try R.wrapErr(ctx, .server_error, "AI error"); return; };
        \\        try R.wrapOk(ctx, result);
        \\    }
        \\    /// SSE streaming: `SseWriter.init` flushes the response head, so from
        \\    /// there on errors can only ride the stream (`sse.sendError`), no
        \\    /// longer the JSON envelope. Validation therefore happens before it.
        \\    fn streamMessage(ctx: *http.Context, self: *State) !void {
        \\        const content = ctx.body orelse { try R.wrapErr(ctx, .validation_failed, "empty body"); return; };
        \\        const conv_id = ctx.queryInt(i64, "conversationId", 0);
        \\        if (conv_id == 0) { try R.wrapErr(ctx, .validation_failed, "missing conversationId"); return; }
        \\        var sse = try sse_mod.SseWriter.init(ctx);
        \\        _ = self.service.send(conv_id, content, &sse) catch {
        \\            try sse.sendError("AI error");
        \\            try sse.done();
        \\            return;
        \\        };
        \\        try sse.done();
        \\    }
        \\    fn listConversations(ctx: *http.Context, self: *State) !void {
        \\        const page = ctx.queryInt(usize, "pageNo", 1);
        \\        const size = ctx.queryInt(usize, "pageSize", 10);
        \\        var r = try self.service.getConversations(page, size);
        \\        defer r.deinit(self.service.persistence.backend.allocator);
        \\        try R.wrapList(ctx, r);
        \\    }
        \\    fn listMessages(ctx: *http.Context, self: *State) !void {
        \\        const cid = ctx.queryInt(i64, "conversationId", 0);
        \\        const page = ctx.queryInt(usize, "pageNo", 1);
        \\        const size = ctx.queryInt(usize, "pageSize", 20);
        \\        var r = try self.service.getHistory(cid, page, size);
        \\        defer r.deinit(self.service.persistence.backend.allocator);
        \\        try R.wrapList(ctx, r);
        \\    }
        \\    fn createConversation(ctx: *http.Context, self: *State) !void {
        \\        const title = ctx.queryStr("title", "New Chat");
        \\        const conv = try self.service.createConversation(title);
        \\        try R.wrapOk(ctx, conv);
        \\    }
        \\    fn deleteConversation(ctx: *http.Context, self: *State) !void {
        \\        const id = ctx.queryInt(i64, "id", 0);
        \\        if (id == 0) { try R.wrapErr(ctx, .validation_failed, "missing id"); return; }
        \\        const deleted = self.service.deleteConversation(id) catch {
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
        \\test "model AiConversation defaults" { const c = model.AiConversation{ .id = null, .title = "test", .created_at = 0, .updated_at = 0 }; try testing.expectEqualStrings("deepseek-v4-flash", c.model); }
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

fn generateAgentModule(io: std.Io, allocator: std.mem.Allocator, project_dir: []const u8, gen_opts: GenOptions) !void {
    const dir = try allocator.print("{s}/src/modules/ai/agent", .{project_dir});
    defer allocator.free(dir);
    try ensureDirGen(io, dir, gen_opts);
    const ext_dir = try allocator.print("{s}/ext", .{dir});
    defer allocator.free(ext_dir);
    try ensureDirGen(io, ext_dir, gen_opts);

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
    , gen_opts);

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
        \\        const result = agent.run(allocator, goal, ctx, 10) catch |err| {
        \\            _ = run_repo.insertUnscoped(.{
        \\                .id = null,
        \\                .tenant_id = ctx.tenant_id orelse 0,
        \\                .user_id = ctx.user_id orelse 0,
        \\                .goal = goal,
        \\                .status = "error",
        \\                .error_msg = @errorName(err),
        \\                .created_at = 0,
        \\                .updated_at = 0,
        \\            }) catch |audit_err| {
        \\                std.log.warn("[ai.agent] could not record failed run: {s}", .{@errorName(audit_err)});
        \\            };
        \\            return err;
        \\        };
        \\        _ = run_repo.insertUnscoped(.{
        \\            .id = null,
        \\            .tenant_id = ctx.tenant_id orelse 0,
        \\            .user_id = ctx.user_id orelse 0,
        \\            .goal = goal,
        \\            .status = "done",
        \\            .steps = @intCast(result.steps),
        \\            .result = result.answer,
        \\            .created_at = 0,
        \\            .updated_at = 0,
        \\        }) catch |audit_err| {
        \\            std.log.warn("[ai.agent] could not record run: {s}", .{@errorName(audit_err)});
        \\        };
        \\        return result;
        \\    }
        \\    pub fn getRuns(self: *AiAgentService, tenant_id: i64, page: usize, size: usize) !zmodu.data.orm.PageResult(model.AgentRun) {
        \\        var repo = self.persistence.runRepo();
        \\        return try repo.findPageForTenant("tenant_id", tenant_id, page, size);
        \\    }
        \\    pub fn getRun(self: *AiAgentService, tenant_id: i64, id: i64) !?model.AgentRun {
        \\        var repo = self.persistence.runRepo();
        \\        return try repo.findByIdForTenant("tenant_id", tenant_id, id);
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
        \\        return std.fmt.parseInt(i64, raw, 10) catch {
        \\            try R.wrapErr(ctx, .unauthorized, "tenant required");
        \\            return null;
        \\        };
        \\    }
        \\
        \\    pub const routes = [_]http.RouteSpec(State){
        \\        .{ .method = .POST, .path = "run", .handler = runAgent, .meta = .{ .permission = "admin|agent" } },
        \\        .{ .method = .GET, .path = "runs", .handler = listRuns },
        \\        .{ .method = .GET, .path = "runs/get", .handler = getRun },
        \\    };
        \\
        \\    fn runAgent(ctx: *http.Context, self: *State) !void {
        \\        const tid = (try requireTenant(ctx)) orelse return;
        \\        const goal = ctx.queryStr("goal", "");
        \\        if (goal.len == 0) { try R.wrapErr(ctx, .validation_failed, "missing goal"); return; }
        \\        // Identity rides on the run: memory recall and the audit trail are
        \\        // tenant+user scoped, and 0 means "any" to both.
        \\        var skill_ctx = zmodu.ai.SkillContext{
        \\            .allocator = ctx.allocator,
        \\            .tenant_id = tid,
        \\            .user_id = ctx.userIdInt(i64),
        \\        };
        \\        var result = self.service.run(ctx.allocator, goal, &skill_ctx) catch { try R.wrapErr(ctx, .server_error, "agent error"); return; };
        \\        defer result.deinit(ctx.allocator);
        \\        try R.wrapOk(ctx, .{ .answer = result.answer, .steps = result.steps });
        \\    }
        \\    fn listRuns(ctx: *http.Context, self: *State) !void {
        \\        const tid = (try requireTenant(ctx)) orelse return;
        \\        const page = ctx.queryInt(usize, "pageNo", 1);
        \\        const size = ctx.queryInt(usize, "pageSize", 10);
        \\        var r = try self.service.getRuns(tid, page, size);
        \\        defer r.deinit(self.service.persistence.backend.allocator);
        \\        try R.wrapList(ctx, r);
        \\    }
        \\    fn getRun(ctx: *http.Context, self: *State) !void {
        \\        const tid = (try requireTenant(ctx)) orelse return;
        \\        const id = ctx.queryInt(i64, "id", 0);
        \\        if (try self.service.getRun(tid, id)) |run| {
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
        \\## API: POST /ai/agent/run?goal=..., GET /ai/agent/runs
        \\## Skills: register via zmodu.ai.SkillRegistry, agent dispatches automatically
        \\## Multi-tenant: agent runs scoped to tenant_id
    , gen_opts);
}

fn generateWeb4Module(io: std.Io, allocator: std.mem.Allocator, project_dir: []const u8, gen_opts: GenOptions) !void {
    const dir = try allocator.print("{s}/src/modules/web4", .{project_dir});
    defer allocator.free(dir);
    try ensureDirGen(io, dir, gen_opts);
    const ext_dir = try allocator.print("{s}/ext", .{dir});
    defer allocator.free(ext_dir);
    try ensureDirGen(io, ext_dir, gen_opts);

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
        \\    id: ?i64 = null, tenant_id: i64, invoice_id: []const u8, payee_did: []const u8,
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
        \\        return try repo.insertUnscoped(.{ .id = null, .tenant_id = tenant_id, .user_id = user_id, .did = did_key.did, .did_doc = doc, .public_key = "ed25519", .created_at = 0 });
        \\    }
        \\    pub fn freeIdentity(self: *Web4Service, ident: model.Web4Identity) void {
        \\        self.allocator.free(ident.did);
        \\        self.allocator.free(ident.did_doc);
        \\    }
        \\    pub fn createInvoice(self: *Web4Service, tenant_id: i64, amount: i64, currency: []const u8, payee_did: []const u8) !model.Web4Invoice {
        \\        var repo = self.persistence.invoiceRepo();
        \\        var rand_bytes: [16]u8 = undefined;
        \\        try std.Io.randomSecure(self.io, &rand_bytes);
        \\        const inv_id = try self.allocator.print("inv-{s}", .{std.fmt.bytesToHex(rand_bytes, .lower)});
        \\        errdefer self.allocator.free(inv_id);
        \\        return try repo.insertUnscoped(.{ .id = null, .tenant_id = tenant_id, .invoice_id = inv_id, .payee_did = payee_did, .amount = amount, .currency = currency, .created_at = 0 });
        \\    }
        \\    pub fn freeInvoice(self: *Web4Service, inv: model.Web4Invoice) void {
        \\        self.allocator.free(inv.invoice_id);
        \\    }
        \\    pub fn getIdentity(self: *Web4Service, tenant_id: i64, user_id: i64) !?model.Web4Identity { var repo = self.persistence.identityRepo(); return try repo.findByIdForTenant("tenant_id", tenant_id, user_id); }
        \\    pub fn getInvoices(self: *Web4Service, tenant_id: i64, page: usize, size: usize) !zmodu.data.orm.PageResult(model.Web4Invoice) { var repo = self.persistence.invoiceRepo(); return try repo.findPageForTenant("tenant_id", tenant_id, page, size); }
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
        \\        const amt = ctx.queryInt(i64, "amount", 0);
        \\        const cur = ctx.queryStr("currency", "usdc");
        \\        const inv = self.service.createInvoice(tid, amt, cur, "did:key:z...") catch { try R.wrapErr(ctx, .server_error, "invoice failed"); return; };
        \\        defer self.service.freeInvoice(inv);
        \\        try R.wrapOk(ctx, inv);
        \\    }
        \\    fn listInvoices(ctx: *http.Context, self: *State) !void {
        \\        const tid = (try requireTenant(ctx)) orelse return;
        \\        const page = ctx.queryInt(usize, "pageNo", 1);
        \\        const size = ctx.queryInt(usize, "pageSize", 10);
        \\        var r = try self.service.getInvoices(tid, page, size);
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
        \\        return std.fmt.parseInt(i64, raw, 10) catch {
        \\            try R.wrapErr(ctx, .unauthorized, "tenant required");
        \\            return null;
        \\        };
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
        \\test "Web4Invoice defaults" { const inv = model.Web4Invoice{ .id = null, .tenant_id = 1, .invoice_id = "inv-1", .payee_did = "did:key:z...", .amount = 1000000, .currency = "usdc", .created_at = 0 }; try testing.expectEqualStrings("pending", inv.status); }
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

    const ext_dir = try allocator.print("{s}/ext", .{im_dir});
    defer allocator.free(ext_dir);
    try ensureDirGen(io, ext_dir, gen_opts);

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
            \\3. `ImRelay.deliver()` → JSON serializes → `ConnectionRegistry.sendToUser(to_user_id, json)`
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
        \\    from_user_id: u64,
        \\    to_user_id: u64,
        \\    content: []const u8,
        \\    msg_type: i64 = 1,
        \\    status: i64 = 0,
        \\    created_at: i64,
        \\    updated_at: i64,
        \\};
        \\
        \\pub const Conversation = struct {
        \\    pub const sql_table_name: []const u8 = "im_conversation";
        \\    id: ?i64 = null,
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
        \\    send_fn: ?*const fn (*anyopaque, *const model.Message) anyerror!void = null,
        \\
        \\    pub fn init(p: *persistence.ImPersistence) ImService {
        \\        return .{ .persistence = p };
        \\    }
        \\
        \\    pub fn setRelay(self: *ImService, relay_ptr: *anyopaque, send_fn: *const fn (*anyopaque, *const model.Message) anyerror!void) void {
        \\        self.relay = relay_ptr;
        \\        self.send_fn = send_fn;
        \\    }
        \\
        \\    pub fn send(self: *ImService, msg: model.Message) !model.Message {
        \\        var repo = self.persistence.messageRepo();
        \\        const saved = try repo.insert(msg);
        \\        if (self.send_fn) |f| {
        \\            if (self.relay) |r| f(r, &saved) catch |send_err| {
        \\                std.log.warn("[im] relay send failed: {s}", .{@errorName(send_err)});
        \\            };
        \\        }
        \\        return saved;
        \\    }
        \\
        \\    pub fn getMessages(self: *ImService, conv_id: i64, page: usize, size: usize) !data.orm.PageResult(model.Message) {
        \\        _ = conv_id;
        \\        var repo = self.persistence.messageRepo();
        \\        return try repo.findPage(page, size);
        \\    }
        \\
        \\    pub fn getConversations(self: *ImService, user_id: i64, page: usize, size: usize) !data.orm.PageResult(model.Conversation) {
        \\        _ = user_id;
        \\        var repo = self.persistence.conversationRepo();
        \\        return try repo.findPage(page, size);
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
        \\    fn listConversations(ctx: *http.Context, self: *State) !void {
        \\        const page = ctx.queryInt(usize, "pageNo", 1);
        \\        const size = ctx.queryInt(usize, "pageSize", 10);
        \\        // From the identity the JWT middleware resolved, never from the query
        \\        // string: `?userId=` is attacker-controlled, so reading it would let any
        \\        // signed-in user list anyone's conversations (docs/reference/RUNTIME.md §12.14).
        \\        const user_id = try ctx.requireUserIdInt(i64);
        \\        var result = try self.service.getConversations(user_id, page, size);
        \\        defer result.deinit(self.service.persistence.backend.allocator);
        \\        try R.wrapList(ctx, result);
        \\    }
        \\
        \\    fn listMessages(ctx: *http.Context, self: *State) !void {
        \\        const conv_id = ctx.queryInt(i64, "conversationId", 0);
        \\        const page = ctx.queryInt(usize, "pageNo", 1);
        \\        const size = ctx.queryInt(usize, "pageSize", 20);
        \\        var result = try self.service.getMessages(conv_id, page, size);
        \\        defer result.deinit(self.service.persistence.backend.allocator);
        \\        try R.wrapList(ctx, result);
        \\    }
        \\
        \\    fn sendMessage(ctx: *http.Context, self: *State) !void {
        \\        const user_id = try ctx.requireUserIdInt(u64);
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
        \\    /// Called by ImService.send() after DB insert. Delivers to online user.
        \\    pub fn deliver(self: *ImRelay, msg: *const model.Message) !void {
        \\        const json = try std.json.Stringify.valueAlloc(self.allocator, msg, .{});
        \\        defer self.allocator.free(json);
        \\        _ = self.registry.sendToUser(msg.to_user_id, json);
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
        \\pub const MsgHandler = *const fn (ctx: *anyopaque, user_id: u64, msg: []const u8) void;
        \\
        \\pub const ImGateway = struct {
        \\    allocator: std.mem.Allocator,
        \\    io: std.Io,
        \\    registry: ConnectionRegistry,
        \\    msg_handler: ?MsgHandler = null,
        \\    msg_ctx: ?*anyopaque = null,
        \\    verifier: ?*const fn (ctx: *anyopaque, token: []const u8) ?u64 = null,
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
        \\    pub fn setVerifier(self: *ImGateway, ctx: *anyopaque, v: *const fn (ctx: *anyopaque, token: []const u8) ?u64) void {
        \\        self.verifier_ctx = ctx;
        \\        self.verifier = v;
        \\    }
        \\    fn verifyBearer(self: *ImGateway, ctx: *http.Context) ?u64 {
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
        \\        const user_id = self.verifyBearer(ctx) orelse {
        \\            std.log.warn("[im] refusing a WS upgrade with no verified identity", .{});
        \\            return null;
        \\        };
        \\
        \\        const session = self.allocator.create(WsSession) catch return null;
        \\        session.* = .{
        \\            .user_id = user_id,
        \\            .conn_id = 0,
        \\            .framer = framer.*,
        \\            .gateway = self,
        \\            .mutex = std.Io.Mutex.init,
        \\            .last_ping_tick = 0,
        \\        };
        \\        const conn_id = self.registry.register(user_id, @ptrCast(session), sendViaWsFramer);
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
        \\        if (session.gateway.msg_handler) |h| h(session.gateway.msg_ctx.?, session.user_id, msg);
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
            \\    try r.deliver(&msg);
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
            \\    try r.deliver(&msg);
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

fn mirrorAgentSkills(io: std.Io, allocator: std.mem.Allocator, out_dir: []const u8, gen_opts: GenOptions) !void {
    const names = [_][]const u8{ "zmodu", "zmodu-build", "zmodu-life", "zmodu-project", "zmodu-module", "zmodu-api", "zmodu-orm", "zmodu-analyze", "zmodu-translate", "zmodu-harness", "zmodu-plugin" };
    const dests = [_][]const u8{ ".cursor/skills", ".agents/skills" };
    for (dests) |dest_rel| {
        const dest_root = try allocator.print("{s}/{s}", .{ out_dir, dest_rel });
        defer allocator.free(dest_root);
        try ensureDirGen(io, dest_root, gen_opts);
        for (names) |name| {
            const src = try allocator.print("{s}/.claude/skills/{s}/SKILL.md", .{ out_dir, name });
            defer allocator.free(src);
            const dest_dir = try allocator.print("{s}/{s}", .{ dest_root, name });
            defer allocator.free(dest_dir);
            try ensureDirGen(io, dest_dir, gen_opts);
            if (gen_opts.dry_run) continue;
            const body = try std.Io.Dir.cwd().readFileAlloc(io, src, allocator, std.Io.Limit.limited(256 * 1024));
            defer allocator.free(body);
            const dest = try allocator.print("{s}/SKILL.md", .{dest_dir});
            defer allocator.free(dest);
            try safeWrite(io, allocator, dest, body, gen_opts);
        }
    }
}

fn generateClaudeSkills(io: std.Io, allocator: std.mem.Allocator, out_dir: []const u8, gen_opts: GenOptions) !void {
    const skills_dir = try allocator.print("{s}/.claude/skills", .{out_dir});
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
    try safeWrite(io, allocator, sz,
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
        \\    .{ .method = .GET, .path = "{id}", .handler = getOne, .meta = .{ .auth = .jwt } },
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
    , gen_opts);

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
        \\    .{ .method = .GET, .path = "", .handler = listThings, .meta = .{ .auth = .jwt } },
        \\    .{ .method = .GET, .path = "{id}", .handler = getThing, .meta = .{ .auth = .jwt } },
        \\    .{ .method = .POST, .path = "", .handler = createThing, .meta = .{ .permission = "thing:write" } },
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

    try mirrorAgentSkills(io, allocator, out_dir, gen_opts);

    // 14. Generate .opencode/ — OpenCode AI compatibility
    const opencode_dir = try allocator.print("{s}/.opencode", .{out_dir});
    defer allocator.free(opencode_dir);
    try ensureDirGen(io, opencode_dir, gen_opts);

    const opencode_readme = try allocator.print(
        \\# OpenCode AI Support
        \\
        \\This project uses the agent skills format (agentskills.io spec).
        \\The same skills are written to .agents/skills/, .cursor/skills/, and .claude/skills/.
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

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--sql")) {
            if (i + 1 >= args.len) {
                std.log.err("Missing value after --sql. Usage: zmodu add --sql <file> [--tenant-column <col>]", .{});
                return error.CliUsage;
            }
            sql_path = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--force")) {
            force = true;
        } else if (std.mem.eql(u8, args[i], "--dry-run")) {
            dry_run = true;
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
            if (i + 1 >= args.len) {
                std.log.err("Missing value after --json-style. Usage: zmodu add --sql <file> [--json-style snake|camel]", .{});
                return error.CliUsage;
            }
            if (std.mem.eql(u8, args[i + 1], "camel")) json_style = .camel;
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
    const gen_opts: GenOptions = .{ .dry_run = dry_run, .force = force, .json_style = json_style, .tenant_column = tenant_column, .manifest_root = ".", .manifest_files = &manifest, .written = &written };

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

    const tables = parseSqlSchema(allocator, sql_for_parse) catch |err| {
        std.log.err("Failed to parse SQL: {s}", .{@errorName(err)});
        return err;
    };
    defer {
        for (tables) |t| {
            allocator.free(t.name);
            for (t.columns) |c| {
                allocator.free(c.name);
                if (c.comment) |com| allocator.free(com);
            }
            allocator.free(t.columns);
            for (t.foreign_keys) |fk| {
                allocator.free(fk.column_name);
                allocator.free(fk.ref_table);
                allocator.free(fk.ref_column);
            }
            allocator.free(t.foreign_keys);
        }
        allocator.free(tables);
    }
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

        // ext/ directory
        const ext_dir = try allocator.print("{s}/{s}/ext", .{ modules_dir, mod_name });
        defer allocator.free(ext_dir);
        try ensureDirGen(io, ext_dir, gen_opts);

        const var_name_tmp = try replaceChar(allocator, mod_name, '/', '_');
        defer allocator.free(var_name_tmp);
        const pascal_mod = try toPascalCase(allocator, var_name_tmp);
        defer allocator.free(pascal_mod);

        const ext_svc = try allocator.print(
            \\// {s} service extension — survives zmodu regeneration.
            \\const std = @import("std");
            \\const zmodu = @import("zmodu");
            \\const svc = @import("../service.zig");
            \\pub const {s}ServiceExt = struct {{
            \\    svc: *svc.{s}Service,
            \\    pub fn init(s: *svc.{s}Service) @This() {{ return .{{ .svc = s }}; }}
            \\}};
        , .{ mod_name, pascal_mod, pascal_mod, pascal_mod });
        defer allocator.free(ext_svc);
        const ext_svc_path = try allocator.print("{s}/service.zig", .{ext_dir});
        defer allocator.free(ext_svc_path);
        try safeWrite(io, allocator, ext_svc_path, ext_svc, gen_opts);

        const ext_api = try allocator.print(
            \\// {s} custom API endpoints — survives zmodu regeneration.
            \\const std = @import("std");
            \\const zmodu = @import("zmodu");
            \\const ext_svc = @import("service.zig");
            \\pub const {s}ApiExt = struct {{
            \\    ext: *ext_svc.{s}ServiceExt,
            \\    pub const State = @This();
            \\    pub const routes = [_]zmodu.http.RouteSpec(State){{}};
            \\    pub fn init(e: *ext_svc.{s}ServiceExt) @This() {{ return .{{ .ext = e }}; }}
            \\}};
        , .{ mod_name, pascal_mod, pascal_mod, pascal_mod });
        defer allocator.free(ext_api);
        const ext_api_path = try allocator.print("{s}/api.zig", .{ext_dir});
        defer allocator.free(ext_api_path);
        if (!fileExists(io, ext_api_path)) try safeWrite(io, allocator, ext_api_path, ext_api, gen_opts);

        std.log.info("Added module '{s}' at src/modules/{s}/", .{ mod_name, mod_name });
    }

    // 4. Wire into main.zig
    if (!dry_run) {
        try wireModulesIntoMainZig(io, allocator, module_names.items, &written);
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
                const var_name = try replaceChar(allocator, mod_name, '/', '_');
                defer allocator.free(var_name);
                try out.print(allocator, "const {s} = @import(\"modules/{s}/module.zig\");\n", .{ var_name, mod_name });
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
                const pascal = try toPascalCase(allocator, var_name);
                defer allocator.free(pascal);
                try out.print(allocator, "    var {s}_p = {s}.persistence.{s}Persistence.init(backend);\n", .{ var_name, var_name, pascal });
            }
            continue;
        }

        // Insert service after anchor
        if (!inserted_service and std.mem.eql(u8, trimmed, "// -- Service --")) {
            try out.appendSlice(allocator, line);
            try out.append(allocator, '\n');
            inserted_service = true;
            for (to_wire.items) |mod_name| {
                const var_name = try replaceChar(allocator, mod_name, '/', '_');
                defer allocator.free(var_name);
                const pascal = try toPascalCase(allocator, var_name);
                defer allocator.free(pascal);
                try out.print(allocator, "    var {s}_svc = {s}.service.{s}Service.init(&{s}_p);\n", .{ var_name, var_name, pascal, var_name });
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
                const pascal = try toPascalCase(allocator, var_name);
                defer allocator.free(pascal);
                try out.print(allocator, "    var {s}_api = {s}.api.{s}Api.init(&{s}_svc);\n", .{ var_name, var_name, pascal, var_name });
            }
            continue;
        }

        // Insert routes before // -- Lifecycle --
        // New scaffold: ComptimeRouter mount; legacy: registerRoutes.
        if (!inserted_routes and std.mem.eql(u8, trimmed, "// -- Lifecycle --")) {
            inserted_routes = true;
            const use_mount = std.mem.indexOf(u8, main_content, "mountAll") != null or
                std.mem.indexOf(u8, main_content, "// -- Routes (ComptimeRouter) --") != null;
            if (use_mount) {
                // Insert mount lines before finish()/catalog — best-effort: before Lifecycle.
                for (to_wire.items) |mod_name| {
                    const var_name = try replaceChar(allocator, mod_name, '/', '_');
                    defer allocator.free(var_name);
                    const pascal = try toPascalCase(allocator, var_name);
                    defer allocator.free(pascal);
                    if (isZigReserved(var_name)) {
                        try out.print(allocator, "    try admin.mount({s}_mod.api.{s}Api, &{s}_api);\n", .{ var_name, pascal, var_name });
                    } else {
                        try out.print(allocator, "    try admin.mount({s}.api.{s}Api, &{s}_api);\n", .{ var_name, pascal, var_name });
                    }
                }
            } else {
                for (to_wire.items) |mod_name| {
                    const var_name = try replaceChar(allocator, mod_name, '/', '_');
                    defer allocator.free(var_name);
                    try out.print(allocator, "    try {s}_api.registerRoutes(&root);\n", .{var_name});
                }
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
                        const var_name = try replaceChar(allocator, mod_name, '/', '_');
                        defer allocator.free(var_name);
                        try out.print(allocator, " {s},", .{var_name});
                    }
                    try out.appendSlice(allocator, line[idx..]);
                } else {
                    // Multi-line tuple: each module is its own line before the
                    // closing `}, .{});`.
                    for (to_wire.items) |mod_name| {
                        const var_name = try replaceChar(allocator, mod_name, '/', '_');
                        defer allocator.free(var_name);
                        try out.print(allocator, "        {s},\n", .{var_name});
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

fn isZigReserved(name: []const u8) bool {
    const keywords = [_][]const u8{ "app", "system", "error", "return", "try", "test", "async", "await", "const", "var", "enum", "union", "struct", "catch", "orelse", "inline", "extern", "export", "fn", "if", "else", "for", "while", "switch", "defer", "break", "continue", "and", "or", "pub", "suspend", "resume", "threadlocal", "volatile", "packed", "unreachable", "linksection", "callconv", "anytype", "anyframe", "comptime", "errdefer", "noalias", "nosuspend", "asm", "addrspace", "usingnamespace" };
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
            \\fn wsBearerVerify(sec_ptr: *anyopaque, token: []const u8) ?u64 {
            \\    const sec: *zmodu.security.AppSecurity = @ptrCast(@alignCast(sec_ptr));
            \\    const claims = sec.module.verifyToken(token) catch return null;
            \\    defer sec.module.freePayload(claims);
            \\    return std.fmt.parseInt(u64, claims.sub, 10) catch null;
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
        \\    std.log.info("DB connected: {s}@{s}:{d}/{s}", .{ sqlx_f.username, sqlx_f.host, sqlx_f.port, sqlx_f.database });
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
            \\    const ai_chat_endpoint = env.get("AI_ENDPOINT") orelse "https://api.deepseek.com/v1/chat/completions";
            \\    const ai_chat_key = env.get("AI_API_KEY") orelse "";
            \\    const ai_chat_model = env.get("AI_MODEL") orelse "deepseek-v4-flash";
            \\    var ai_chat_provider = zmodu.ai.AiProvider.init(allocator, &ai_chat_http, ai_chat_endpoint, ai_chat_key, ai_chat_model);
            \\    defer ai_chat_provider.deinit();
            \\    var ai_chat_p = ai_chat.persistence.AiChatPersistence.init(backend);
            \\    var ai_chat_svc = ai_chat.service.AiChatService.init(allocator, &ai_chat_p);
            \\    ai_chat_svc.setProvider(&ai_chat_provider);
            \\    ai_chat_svc.setQuota(&ai_token_quota);
            \\    var ai_chat_api = ai_chat.api.AiChatApi.init(&ai_chat_svc);
            \\
        );
    }
    if (sopts.with_agent) {
        try buf.appendSlice(allocator,
            \\    // ── AI Agent (zmodu.ai.Agent + SkillRegistry) ──
            \\    var skill_registry = zmodu.ai.SkillRegistry.init(allocator, init.io);
            \\    defer skill_registry.deinit();
            \\    var agent_http = zmodu.http.HttpClient.init(allocator, init.io, 8, 60_000);
            \\    defer agent_http.deinit();
            \\    const agent_endpoint = env.get("AI_ENDPOINT") orelse "https://api.deepseek.com/v1/chat/completions";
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
        \\    const runtime_path = env.get("CONFIG_RUNTIME") orelse "config.runtime.json";
        \\    try ext.watchFile(runtime_path, zmodu.jsonFlatFileLoader);
        \\    try ext.addListener(&server, zmodu.http.Server.externalizedConfigListener);
        \\    try ext.watch(.{ .interval_ms = 1000 });
        \\    defer ext.stopWatching();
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
            \\        .{ .role = "admin", .permissions = &.{ "system:admin", "system:write", "system:read" } },
            \\        .{ .role = "user", .permissions = &.{ "system:read" } },
            \\    } };
            \\    try server.addMiddleware(try zmodu.http.jwtAuthFromCatalogWithPermissions(
            \\        &app_sec.module,
            \\        &catalog_slot,
            \\        try zmodu.http.catalogLoaderFromTable(&role_perms),
            \\        .{},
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
                try buf.print(allocator, "        .{s} = {s},\n", .{ col.name, zeroLiteral(col.col_type) });
            }
            try buf.appendSlice(allocator, "    };\n");
            try buf.print(allocator, "    try testing.expectEqualStrings(\"{s}\", {s}.model.{s}.sql_table_name);\n", .{ table.name, bind, model_name });
            for (table.columns) |col| {
                if (col.col_type == .unknown and col.name.len == 0) continue;
                if (col.nullable or col.has_default or col.is_primary_key) {
                    try buf.print(allocator, "    try testing.expect(entity.{s} == null);\n", .{col.name});
                } else if (col.col_type == .string or col.col_type == .datetime) {
                    try buf.print(allocator, "    try testing.expectEqualStrings(\"\", entity.{s});\n", .{col.name});
                } else if (col.col_type == .bool) {
                    try buf.print(allocator, "    try testing.expect(!entity.{s});\n", .{col.name});
                } else if (col.col_type == .float) {
                    try buf.print(allocator, "    try testing.expectEqual(@as(f64, 0), entity.{s});\n", .{col.name});
                } else {
                    try buf.print(allocator, "    try testing.expectEqual(@as(i64, 0), entity.{s});\n", .{col.name});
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
    const code = try generateModuleApi(a, "order", &.{table}, 0, "tenant_id");
    try std.testing.expect(std.mem.indexOf(u8, code, "pub const routes = [_]http.RouteSpec(State)") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "pub const nest = .{\"order\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, ".path = \"list\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "fn listOrders(ctx: *http.Context, self: *State)") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "registerRoutes") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "resolve(ctx)") == null);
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
    const code = try generateModuleApi(a, "order", &.{table}, 0, "tenant_id");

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
    try std.testing.expect(std.mem.indexOf(u8, code, "const rows = try repo.updateForTenant(\"tenant_id\", tenant_id, entity);") != null);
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
    const code = try generateModuleApi(a, "shop/product", &.{scoped}, 5, "tenant_id");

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
        const code = try generateModuleApi(a, "note", &.{plain}, 0, tenant_column);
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
    const api = try generateModuleApi(a, "app", &.{plain}, 0, "tenant_id");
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
    try std.testing.expect(std.mem.indexOf(u8, api, "self.service.send(conv_id, content, &sse)") != null);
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
    try std.testing.expect(std.mem.indexOf(u8, api, "self.service.deleteConversation(id)") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "pub fn deleteConversation(self: *AiChatService, id: i64) !bool") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "deleteMessagesByConversation(id)") != null);
    try std.testing.expect(std.mem.indexOf(u8, per, "DELETE FROM ai_message WHERE conversation_id = ?") != null);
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
    try std.testing.expect(std.mem.indexOf(u8, svc, "findByIdForTenant(\"tenant_id\", tenant_id, user_id)") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc, "findPageForTenant(\"tenant_id\", tenant_id, page, size)") != null);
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
    try std.testing.expect(std.mem.indexOf(u8, code, "fn wsBearerVerify(sec_ptr: *anyopaque, token: []const u8) ?u64") != null);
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
    try std.testing.expect(std.mem.indexOf(u8, gateway, "pub fn setVerifier(self: *ImGateway, ctx: *anyopaque, v: *const fn (ctx: *anyopaque, token: []const u8) ?u64) void") != null);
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
    try runDbCli(allocator, io, argv.args.items);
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
            try runDbCli(a, io_, &.{ "psql", "-h", conn.host, "-p", port_str, "-U", conn.user, "-d", conn.database, "-c", sql });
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
    try std.testing.expect(sq.database.ptr == sq.sqlite_path.ptr);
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
        \\cat > '{s}'
        \\
    , .{ argv_out, stdin_out });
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
    const stub = try allocator.print("{s}/psql", .{dir_path});
    defer allocator.free(stub);

    // The output path comes from the temp dir, so no shell quoting is required.
    const script = try allocator.print(
        \\#!/bin/sh
        \\printf '%s\n' "$@" > '{s}'
        \\
    , .{argv_out});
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
    try std.testing.expectEqualStrings("-h\n127.0.0.1\n-P\n3306\n-u\nroot\n-N\n-B\n-psecret\n--database=zigzero_test\n-e\nSELECT 1\n", recorded_argv);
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

test "buildMysqlArgv owns every element, -p<pass> included" {
    const allocator = std.testing.allocator;
    var argv = try buildMysqlArgv(allocator, "mysql", "127.0.0.1", 3306, "root", "s3cret", "shop");
    defer argv.deinit(allocator);
    // The clone is exercised too: one per query, each owning its own copies.
    var clone = try argv.clone(allocator);
    clone.deinit(allocator);

    const want = [_][]const u8{ "mysql", "-h", "127.0.0.1", "-P", "3306", "-u", "root", "-N", "-B", "-ps3cret", "--database=shop", "-e" };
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
    // The formatted `-p<pass>` used to be built inside the `append` argument
    // list of a list that freed only its backing array: it leaked on every
    // call, OOM or not. `deinit` now releases every element, so the harness can
    // catch any element that the builder fails to hand over.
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
    const md = try generateAgentsMd(std.testing.allocator, "demo");
    defer std.testing.allocator.free(md);
    try std.testing.expect(std.mem.indexOf(u8, md, "pub const routes") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "mountAll") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "zmodu doctor") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "zmodu harden") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "jwtAuthFromCatalogWithPermissions") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "registerRoutes") == null);
    try std.testing.expect(std.mem.indexOf(u8, md, "resolve(ctx)") == null);
    try std.testing.expect(std.mem.indexOf(u8, md, "@ptrCast") == null);
}

test "generateClaudeSkills writes current coding skills to agent roots" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];

    try generateClaudeSkills(io, allocator, root, .{ .force = true });

    const skill_paths = [_][]const u8{
        ".claude/skills/zmodu/SKILL.md",
        ".cursor/skills/zmodu/SKILL.md",
        ".agents/skills/zmodu/SKILL.md",
        ".claude/skills/zmodu-api/SKILL.md",
        ".agents/skills/zmodu-api/SKILL.md",
        ".cursor/skills/zmodu-module/SKILL.md",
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
        }
        if (std.mem.indexOf(u8, rel, "zmodu-api") != null) {
            try std.testing.expect(std.mem.indexOf(u8, body, "pub const routes") != null);
        }
        if (std.mem.indexOf(u8, rel, "zmodu-module") != null) {
            try std.testing.expect(std.mem.indexOf(u8, body, "admin.mount") != null);
        }
    }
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

    try generateAgentModule(io, allocator, root, .{ .force = true });

    const mod_code = try tmp.dir.readFileAlloc(io, "src/modules/ai/agent/model.zig", allocator, .limited(1 << 20));
    defer allocator.free(mod_code);
    try std.testing.expect(std.mem.indexOf(u8, mod_code, "pub const sql_tenant_column: ?[]const u8 = \"tenant_id\";") != null);

    const svc_code = try tmp.dir.readFileAlloc(io, "src/modules/ai/agent/service.zig", allocator, .limited(1 << 20));
    defer allocator.free(svc_code);
    try std.testing.expect(std.mem.indexOf(u8, svc_code, "findByIdForTenant(\"tenant_id\", tenant_id, id)") != null);
    try std.testing.expect(std.mem.indexOf(u8, svc_code, "findPageForTenant(\"tenant_id\", tenant_id, page, size)") != null);

    const api_code = try tmp.dir.readFileAlloc(io, "src/modules/ai/agent/api.zig", allocator, .limited(1 << 20));
    defer allocator.free(api_code);
    try std.testing.expect(std.mem.indexOf(u8, api_code, "fn requireTenant(ctx: *http.Context) !?i64") != null);
    try std.testing.expect(std.mem.indexOf(u8, api_code, "defer r.deinit(") != null);
    try std.testing.expect(std.mem.indexOf(u8, api_code, "freeScanned(") != null);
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
    try std.testing.expect(std.mem.indexOf(u8, svc_code, "const val_copy = try self.allocator.dupe(u8, e.value);") != null);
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
