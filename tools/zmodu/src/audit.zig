//! `zmodu audit` — best-practice checker for business code.
//!
//! Two rule groups:
//!   - architecture: module boundaries / naming / dependency hygiene,
//!     mirroring `zmodu.core.ArchitectureTester` (static source scan);
//!   - business: anti-pattern lint over `src/modules/**` (handler SQL,
//!     non-parameterized SQL, legacy/banned APIs, cross-module file imports).
//!
//! Baseline: `<dir>/.zmodu/audit-baseline.json` (same semantics as the
//! deadcode baseline: new findings fail, removals are allowed, `--update`
//! shrinks). Exit: 0 pass / 1 new findings / 2 usage error.
//!
//! STRUCTURE:
//!   §1  CLI entry, args & rule config —— usage, run, parseArgs, loadRuleConfig
//!   §2  Architecture rules —— collectArchitecture, module graph, cycle detection
//!   §3  Business lint —— lintFile & the b1–b26 rules, helpers, rule config
//!   §4  Baseline —— read / write `.zmodu/audit-baseline.json`
//!   §5  Output —— text & JSON rendering, exit codes
//!   §6  Tests —— architecture fixtures, per-rule fixtures
//!
//! Every section carries a matching `// ==== §N ... ====` anchor — `grep "==== §3"`
//! jumps there. `§N` in prose without that prefix is a *document* section (e.g.
//! `docs/reference/ZENT.md §14`), never one of these.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const modulith = @import("modulith");
const tenant_audit = @import("tenant_audit.zig");
const layer_audit = @import("layer_audit.zig");
const rule_docs = @import("rule_docs.zig");
const route_policy = @import("route_policy.zig");

// ==== §1  CLI entry, args & rule config ====

pub const usage =
    \\Usage: zmodu audit [options] [dir]
    \\
    \\Checks business code against zmodu best practices:
    \\  architecture  module self/circular deps, missing description, naming,
    \\                dependency limit, unknown/base-module dependencies
    \\  business      handler/model SQL, non-parameterized SQL, @ptrCast
    \\                user_data, sendSuccess/sendFail, banned/removed APIs,
    \\                cross-module file imports, manual Bearer, swallowed
    \\                errors, unused catch capture, service CRUD passthrough
    \\                (use data.CrudService), bare raw-entity responses
    \\                (use DTO whitelists), missing module tests, hand-written
    \\                column-index scan (use typed row.scan), multi-write
    \\                service methods without a transaction, non-CSPRNG entropy
    \\                (use std.Io.randomSecure — seeding a PRNG from a clock or
    \\                pointer is the same defect), allocation built inline as a
    \\                fallible append/put argument (bind it to a guarded local;
    \\                append/put last), sendErrorResponse with a literal 0
    \\                business code (0 is the {code,msg,data} success value —
    \\                use sendError / a null code; only a real business code
    \\                such as 4220 belongs in that slot)
    \\
    \\Options:
    \\  -j, --json              machine-readable JSON output
    \\      --new-only           Only print/serialize newly added blocking findings (+ baseline counts)
    \\      --files <a,b,...>    Only lint/baseline-compare these paths (repeatable; never wipes other files' baseline)
    \\  -g, --group <group>     architecture | business | all (default all)
    \\      --max-deps <n>      architecture dependency limit (default 5)
    \\      --base-modules <csv> base modules (must not depend on business)
    \\  -u, --update            update the baseline file
    \\  -h, --help              show this help
    \\
    \\Rule config: <dir>/.zmodu/rules.json — {"max_deps":8,"disabled":["b3"],"rules":{"b3":{"allow_format_literals":true},"b22":{"severity":"warn"}}}
    \\
;

const Group = enum { architecture, business, all };

const Cli = struct {
    json: bool = false,
    group: Group = .all,
    max_deps: usize = 5,
    max_deps_set: bool = false,
    base_modules: []const []const u8 = &.{},
    update: bool = false,
    new_only: bool = false,
    files: []const []u8 = &.{},
    help: bool = false,
    dir: []const u8 = ".",
};

pub const Severity = enum { blocking, warning };

pub const Violation = struct {
    rule: []const u8, // static literal
    file: []const u8, // owned relative path
    line: usize,
    message: []const u8, // owned
    severity: Severity = .blocking,

    pub fn deinit(self: *Violation, allocator: std.mem.Allocator) void {
        allocator.free(self.file);
        allocator.free(self.message);
    }
};

pub const ModuleRec = struct {
    name: []const u8, // owned
    description: []const u8, // owned
    deps: []const []const u8, // owned slice; each entry owned
    file: []const u8, // owned relative path
    info_line: usize,
    is_internal: bool = false,

    pub fn deinit(self: *ModuleRec, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.description);
        for (self.deps) |d| allocator.free(d);
        allocator.free(self.deps);
        allocator.free(self.file);
        self.* = undefined;
    }
};

/// Project-level rule overrides from `<dir>/.zmodu/rules.json`:
/// `{"max_deps":8,"disabled":["b3","b9"]}`.
pub const RuleConfig = struct {
    max_deps: usize = 5,
    disabled: std.StringHashMap(void) = undefined,
    /// Rules configured with `severity: "warn"` in `.zmodu/rules.json`.
    /// Lazily allocated so `RuleConfig{}` literals in tests stay valid.
    warn_rules: ?std.StringHashMap(void) = null,
    /// b3: exempt known PG format/metadata function literal args (default on).
    b3_allow_format_literals: bool = true,
    /// When non-empty, business lint only visits matching file paths (#51).
    only_files: []const []const u8 = &.{},
    /// Model type symbol table: `pub const NAME = struct { … }` → whether the
    /// struct body mentions a `[]const u8` field. Populated by the audit
    /// runner from `src/modules/*/model.zig`; used by b17 to skip named types
    /// that own no strings (scalar rows cannot leak). `null` = conservative
    /// (report everything).
    model_symbols: ?*const std.StringHashMap(bool) = null,
    /// Tables carrying a tenant column, collected once per project for b32 (#53).
    tenant_tables: []const tenant_audit.TenantTable = &.{},
    /// Set per module when its model declares `tenant_id` without `sql_tenant_column`.
    model_missing_sql_tenant: bool = false,

    pub fn deinit(self: *RuleConfig, allocator: std.mem.Allocator) void {
        var it = self.disabled.iterator();
        while (it.next()) |entry| allocator.free(entry.key_ptr.*);
        self.disabled.deinit();
        if (self.warn_rules) |*m| {
            var wit = m.iterator();
            while (wit.next()) |entry| allocator.free(entry.key_ptr.*);
            m.deinit();
        }
        self.* = undefined;
    }
};

pub fn run(io: Io, allocator: std.mem.Allocator, args: []const []const u8) u8 {
    var cli = parseArgs(allocator, args) catch |err| {
        std.log.err("audit: {s}", .{@errorName(err)});
        std.log.err("{s}", .{usage});
        return 2;
    };
    defer {
        allocator.free(cli.dir);
        for (cli.base_modules) |b| allocator.free(b);
        allocator.free(cli.base_modules);
        for (cli.files) |f| allocator.free(f);
        allocator.free(cli.files);
    }
    if (cli.help) {
        std.log.info("{s}", .{usage});
        return 0;
    }

    var dir_handle = Io.Dir.cwd().openDir(io, cli.dir, .{}) catch |err| {
        std.debug.print("audit: cannot open '{s}': {s}\n", .{ cli.dir, @errorName(err) });
        return 2;
    };
    dir_handle.close(io);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    var rule_config = loadRuleConfig(io, allocator, cli.dir) catch blk: {
        var rc = RuleConfig{};
        rc.disabled = std.StringHashMap(void).init(allocator);
        break :blk rc;
    };
    defer rule_config.deinit(allocator);
    rule_config.only_files = cli.files;
    if (!cli.max_deps_set) {
        // config file wins over the built-in default; CLI --max-deps wins over both.
        if (rule_config.max_deps != 5 or cli.max_deps == 5) {
            cli.max_deps = rule_config.max_deps;
        }
    }

    // --files narrows the run to business lint of the requested paths (#51).
    if ((cli.group == .all or cli.group == .architecture) and cli.files.len == 0) {
        collectArchitecture(io, allocator, cli.dir, cli.max_deps, cli.base_modules, &rule_config, &violations) catch |err| {
            std.log.err("audit: architecture scan failed: {s}", .{@errorName(err)});
            return 2;
        };
    }
    if (cli.group == .all or cli.group == .business) {
        collectBusiness(io, allocator, cli.dir, &rule_config, &violations) catch |err| {
            std.log.err("audit: business scan failed: {s}", .{@errorName(err)});
            return 2;
        };
    }
    applyRuleSeverity(&rule_config, violations.items);

    var blocking_all = std.ArrayList(Violation).empty;
    defer blocking_all.deinit(allocator);
    for (violations.items) |v| {
        if (v.severity == .blocking) blocking_all.append(allocator, v) catch return 2;
    }

    const baseline_path = std.fs.path.join(allocator, &.{ cli.dir, ".zmodu", "audit-baseline.json" }) catch return 2;
    defer allocator.free(baseline_path);

    var ev = blk: {
        if (cli.update) {
            writeBaselineScoped(io, allocator, baseline_path, cli.dir, blocking_all.items, cli.files) catch |err| {
                std.log.err("audit: cannot write baseline: {s}", .{@errorName(err)});
                return 2;
            };
            const flags = allocator.alloc(bool, blocking_all.items.len) catch return 2;
            @memset(flags, false);
            break :blk Evaluation{ .result = .{ .added = 0, .suppressed = 0, .removed = 0 }, .is_new = flags, .allocator = allocator };
        }
        break :blk evaluateBaseline(io, allocator, baseline_path, cli.dir, blocking_all.items, cli.files) catch |err| {
            std.log.err("audit: baseline compare failed: {s}", .{@errorName(err)});
            return 2;
        };
    };
    defer ev.deinit();
    const baseline = ev.result;

    var display = std.ArrayList(Violation).empty;
    defer display.deinit(allocator);
    var bi: usize = 0;
    for (violations.items) |v| {
        if (v.severity == .warning) {
            if (!cli.new_only and fileInFilter(v.file, cli.files)) display.append(allocator, v) catch return 2;
            continue;
        }
        const is_new_item = if (bi < ev.is_new.len) ev.is_new[bi] else true;
        bi += 1;
        if (!fileInFilter(v.file, cli.files)) continue;
        if (cli.new_only and !is_new_item and !cli.update) continue;
        display.append(allocator, v) catch return 2;
    }

    var arch_count: usize = 0;
    var biz_count: usize = 0;
    for (display.items) |v| {
        if (v.severity == .warning) continue;
        if (v.rule[0] == 'a') arch_count += 1 else biz_count += 1;
    }

    const pass = baseline.added == 0;
    if (cli.json) {
        printJson(io, allocator, cli.dir, arch_count, biz_count, display.items, baseline) catch return 2;
    } else {
        printHuman(io, cli.dir, arch_count, biz_count, display.items, baseline, pass) catch return 2;
    }
    return if (pass) 0 else 1;
}

fn parseArgs(allocator: std.mem.Allocator, args: []const []const u8) !Cli {
    var cli = Cli{};
    var saw_dir = false;
    var base = std.ArrayList([]const u8).empty;
    var fbase = std.ArrayList([]u8).empty;
    errdefer {
        for (fbase.items) |f| allocator.free(f);
        fbase.deinit(allocator);
    }
    // The list owns its copies, so this guard releases them too — the
    // per-append guard below only covers the copy the failing append refused.
    errdefer {
        for (base.items) |b| allocator.free(b);
        base.deinit(allocator);
    }
    var dir_owned = try allocator.dupe(u8, ".");
    errdefer allocator.free(dir_owned);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-j") or std.mem.eql(u8, arg, "--json")) {
            cli.json = true;
        } else if (std.mem.eql(u8, arg, "-u") or std.mem.eql(u8, arg, "--update")) {
            cli.update = true;
        } else if (std.mem.eql(u8, arg, "--new-only")) {
            cli.new_only = true;
        } else if (std.mem.eql(u8, arg, "--files")) {
            if (i + 1 >= args.len or args[i + 1].len == 0 or args[i + 1][0] == '-') return error.CliUsage;
            i += 1;
            var it = std.mem.splitScalar(u8, args[i], ',');
            while (it.next()) |part| {
                const t = std.mem.trim(u8, part, " \t");
                if (t.len == 0) continue;
                const copy = try allocator.dupe(u8, t);
                fbase.append(allocator, copy) catch |err| {
                    allocator.free(copy);
                    return err;
                };
            }
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            cli.help = true;
        } else if (std.mem.eql(u8, arg, "-g") or std.mem.eql(u8, arg, "--group")) {
            if (i + 1 >= args.len) return error.CliUsage;
            i += 1;
            if (std.mem.eql(u8, args[i], "architecture")) {
                cli.group = .architecture;
            } else if (std.mem.eql(u8, args[i], "business")) {
                cli.group = .business;
            } else if (std.mem.eql(u8, args[i], "all")) {
                cli.group = .all;
            } else return error.CliUsage;
        } else if (std.mem.eql(u8, arg, "--max-deps")) {
            if (i + 1 >= args.len) return error.CliUsage;
            i += 1;
            cli.max_deps = std.fmt.parseInt(usize, args[i], 10) catch return error.CliUsage;
            cli.max_deps_set = true;
        } else if (std.mem.eql(u8, arg, "--base-modules")) {
            if (i + 1 >= args.len) return error.CliUsage;
            i += 1;
            if (args[i].len == 0 or args[i][0] == '-') return error.CliUsage;
            var it = std.mem.splitScalar(u8, args[i], ',');
            while (it.next()) |part| {
                const t = std.mem.trim(u8, part, " \t");
                if (t.len == 0) continue;
                const copy = try allocator.dupe(u8, t);
                errdefer allocator.free(copy);
                try base.append(allocator, copy);
            }
        } else if (arg.len > 0 and arg[0] == '-') {
            return error.CliUsage;
        } else {
            if (!std.mem.eql(u8, dir_owned, ".") or saw_dir) return error.CliUsage;
            saw_dir = true;
            // dupe first: if this fails `dir_owned` still owns the old buffer, so
            // the `errdefer` above frees exactly one live pointer (free-then-try
            // would double-free on OOM and leave `dir_owned` dangling).
            const next = try allocator.dupe(u8, arg);
            allocator.free(dir_owned);
            dir_owned = next;
        }
    }
    const base_owned = try base.toOwnedSlice(allocator);
    errdefer {
        for (base_owned) |b| allocator.free(b);
        allocator.free(base_owned);
    }
    const files_owned = try fbase.toOwnedSlice(allocator);
    errdefer {
        for (files_owned) |f| allocator.free(f);
        allocator.free(files_owned);
    }
    cli.dir = dir_owned;
    cli.base_modules = base_owned;
    cli.files = files_owned;
    return cli;
}

/// Load `<dir>/.zmodu/rules.json` (optional). `disabled` is always initialized.
fn loadRuleConfig(io: Io, allocator: std.mem.Allocator, project_dir: []const u8) !RuleConfig {
    var rc = RuleConfig{};
    rc.disabled = std.StringHashMap(void).init(allocator);
    errdefer rc.deinit(allocator);

    // `path.join`'s only error is an allocation failure — propagating it keeps
    // an out-of-memory from masquerading as "no overrides", which would
    // silently drop the project's rule configuration.
    const path = try std.fs.path.join(allocator, &.{ project_dir, ".zmodu", "rules.json" });
    defer allocator.free(path);
    const content = Dir.cwd().readFileAlloc(io, path, allocator, Io.Limit.limited(64 * 1024)) catch |err| {
        if (err == error.FileNotFound) return rc;
        return err;
    };
    defer allocator.free(content);

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, content, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return rc, // malformed rules.json → run with the built-in defaults
    };
    defer parsed.deinit();
    if (parsed.value != .object) return rc;
    if (parsed.value.object.get("max_deps")) |md| {
        if (md == .integer) {
            if (std.math.cast(usize, md.integer)) |n| rc.max_deps = n;
        }
    }
    if (parsed.value.object.get("disabled")) |dis| {
        if (dis == .array) {
            for (dis.array.items) |item| {
                if (item == .string) try putOwnedSetKey(allocator, &rc.disabled, item.string);
            }
        }
    }
    if (parsed.value.object.get("b3_allow_format_literals")) |bv| {
        if (bv == .bool) rc.b3_allow_format_literals = bv.bool;
    }
    if (parsed.value.object.get("rules")) |rules_val| {
        if (rules_val == .object) {
            var rit = rules_val.object.iterator();
            while (rit.next()) |entry| {
                const rname = entry.key_ptr.*;
                if (entry.value_ptr.* != .object) continue;
                const ro = entry.value_ptr.object;
                if (ro.get("enabled")) |ev| {
                    if (ev == .bool and !ev.bool) try putOwnedSetKey(allocator, &rc.disabled, rname);
                }
                if (ro.get("severity")) |sv| {
                    if (sv == .string and (std.mem.eql(u8, sv.string, "warn") or std.mem.eql(u8, sv.string, "warning"))) {
                        if (rc.warn_rules == null) rc.warn_rules = std.StringHashMap(void).init(allocator);
                        try putOwnedSetKey(allocator, &rc.warn_rules.?, rname);
                    }
                }
                if (std.mem.eql(u8, rname, "b3")) {
                    if (ro.get("allow_format_literals")) |av| {
                        if (av == .bool) rc.b3_allow_format_literals = av.bool;
                    }
                }
            }
        }
    }
    return rc;
}

fn putOwnedSetKey(allocator: std.mem.Allocator, map: *std.StringHashMap(void), key: []const u8) !void {
    if (map.contains(key)) return;
    const owned = try allocator.dupe(u8, key);
    errdefer allocator.free(owned);
    try map.put(owned, {});
}

fn applyRuleSeverity(config: *const RuleConfig, items: []Violation) void {
    const wm = config.warn_rules orelse return;
    for (items) |*v| {
        if (v.severity == .blocking and wm.contains(v.rule)) v.severity = .warning;
    }
}

// ==== §2  Architecture rules ====

fn collectArchitecture(
    io: Io,
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    max_deps: usize,
    base_modules: []const []const u8,
    config: *const RuleConfig,
    violations: *std.ArrayList(Violation),
) !void {
    var modules = std.ArrayList(ModuleRec).empty;
    defer {
        for (modules.items) |*m| m.deinit(allocator);
        modules.deinit(allocator);
    }
    try collectModules(io, allocator, project_dir, &modules);

    // a1 self dependency, a3 missing description, a4 naming, a5 dep limit.
    for (modules.items) |*m| {
        if (m.info_line == 0 and !config.disabled.contains("a0")) {
            try pushViolation(violations, allocator, "a0", m.file, 1, "module.zig does not declare a Module info (pub const info)", .{});
        }
        if (std.mem.trim(u8, m.description, " \t").len == 0 and !config.disabled.contains("a3")) {
            try pushViolation(violations, allocator, "a3", m.file, m.info_line, "module has no description in Module info", .{});
        }
        if (!isValidModuleName(m.name) and !config.disabled.contains("a4")) {
            try pushViolation(violations, allocator, "a4", m.file, m.info_line, "module name '{s}' violates naming convention (lowercase letters/digits/-/_)", .{m.name});
        }
        for (m.deps) |d| {
            if (std.mem.eql(u8, d, m.name) and !config.disabled.contains("a1")) {
                try pushViolation(violations, allocator, "a1", m.file, m.info_line, "module depends on itself", .{});
            }
        }
        if (m.deps.len > max_deps and !config.disabled.contains("a5")) {
            try pushViolation(violations, allocator, "a5", m.file, m.info_line, "module has {d} dependencies, exceeding limit {d}", .{ m.deps.len, max_deps });
        }
    }

    // a6 unknown dependency (typo detection).
    if (!config.disabled.contains("a6")) {
        for (modules.items) |*m| {
            for (m.deps) |d| {
                var known = false;
                for (modules.items) |*other| {
                    if (std.mem.eql(u8, other.name, d)) {
                        known = true;
                        break;
                    }
                }
                if (!known) {
                    try pushViolation(violations, allocator, "a6", m.file, m.info_line, "dependency '{s}' does not match any module in src/modules", .{d});
                }
            }
        }
    }

    // a2 circular dependencies (three-color DFS over the module graph).
    if (!config.disabled.contains("a2")) {
        try detectCycles(allocator, modules.items, violations);
    }

    // a7 base modules must not depend on business modules.
    if (base_modules.len > 0) {
        for (modules.items) |*m| {
            const is_base = blk: {
                for (base_modules) |b| {
                    if (std.mem.eql(u8, b, m.name)) break :blk true;
                }
                break :blk false;
            };
            if (!is_base) continue;
            for (m.deps) |d| {
                var dep_is_base = false;
                for (base_modules) |b| {
                    if (std.mem.eql(u8, b, d)) {
                        dep_is_base = true;
                        break;
                    }
                }
                if (!dep_is_base and !config.disabled.contains("a7")) {
                    try pushViolation(violations, allocator, "a7", m.file, m.info_line, "base module depends on business module '{s}'", .{d});
                }
            }
        }
    }
}

/// Walk `module.zig` under `src/modules` and `src/apps`, including nested
/// module directories, and statically extract `Module` info.
/// Caller owns the appended records (free each via `ModuleRec.deinit`).
pub fn collectModules(io: Io, allocator: std.mem.Allocator, project_dir: []const u8, out: *std.ArrayList(ModuleRec)) !void {
    try collectModuleTree(io, allocator, project_dir, "src/modules", out);
    try collectModuleTree(io, allocator, project_dir, "src/apps", out);
}

fn collectModuleTree(
    io: Io,
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    rel_root: []const u8,
    out: *std.ArrayList(ModuleRec),
) !void {
    const abs_root = try std.fs.path.join(allocator, &.{ project_dir, rel_root });
    defer allocator.free(abs_root);

    var dir = Dir.cwd().openDir(io, abs_root, .{ .iterate = true }) catch |err| {
        if (err == error.FileNotFound) return;
        return err;
    };
    defer dir.close(io);

    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.eql(u8, std.fs.path.basename(entry.path), "module.zig")) continue;

        const rel_display = try std.fs.path.join(allocator, &.{ rel_root, entry.path });
        defer allocator.free(rel_display);
        const abs_file = try std.fs.path.join(allocator, &.{ project_dir, rel_display });
        defer allocator.free(abs_file);
        const content = Dir.cwd().readFileAlloc(io, abs_file, allocator, Io.Limit.limited(1024 * 1024)) catch |err| {
            if (err == error.OutOfMemory) return err;
            continue;
        };
        defer allocator.free(content);

        const dir_rel = std.fs.path.dirname(rel_display) orelse rel_root;
        const dir_name = std.fs.path.basename(dir_rel);
        var rec_maybe = extractModuleInfo(allocator, dir_name, content, rel_display);
        if (rec_maybe) |*rec| {
            out.append(allocator, rec.*) catch |err| {
                rec.deinit(allocator);
                return err;
            };
        } else |err| {
            if (err == error.OutOfMemory) return err;
            const owned_name = try allocator.dupe(u8, dir_name);
            errdefer allocator.free(owned_name);
            const owned_file = try allocator.dupe(u8, rel_display);
            errdefer allocator.free(owned_file);
            try out.append(allocator, .{
                .name = owned_name,
                .description = "",
                .deps = &.{},
                .file = owned_file,
                .info_line = 0,
            });
        }
    }
}

fn extractModuleInfo(
    allocator: std.mem.Allocator,
    dir_name: []const u8,
    content: []const u8,
    file: []const u8,
) !ModuleRec {
    var name: ?[]const u8 = null;
    var description: []const u8 = "";
    var info_line: usize = 0;
    var is_internal = false;
    var deps = std.ArrayList([]const u8).empty;
    errdefer {
        for (deps.items) |d| allocator.free(d);
        deps.deinit(allocator);
    }

    var lines = std.mem.splitScalar(u8, stripUtf8Bom(content), '\n');
    var idx: usize = 1;
    while (lines.next()) |raw_line| : (idx += 1) {
        const line = stripTrailingComment(raw_line);
        if (name == null) {
            if (std.mem.indexOf(u8, line, ".name = \"")) |pos| {
                if (readQuoted(line, pos + ".name = \"".len)) |n| {
                    name = n;
                    info_line = idx;
                }
            }
        }
        if (std.mem.indexOf(u8, line, ".description = \"")) |pos| {
            description = readQuoted(line, pos + ".description = \"".len) orelse "";
        }
        if (std.mem.indexOf(u8, line, ".is_internal") != null and std.mem.indexOf(u8, line, "true") != null) {
            is_internal = true;
        }
        if (std.mem.indexOf(u8, line, ".dependencies = &.{")) |dep_pos| {
            // Collect quoted names on this line and following lines until '}'.
            var cur = line[dep_pos + ".dependencies = &.{".len ..];
            var done = false;
            while (!done) {
                const close_pos = std.mem.indexOfScalar(u8, cur, '}');
                var rest = if (close_pos) |cp| cur[0..cp] else cur;
                while (std.mem.indexOf(u8, rest, "\"")) |qpos| {
                    const value = readQuoted(rest, qpos + 1) orelse break;
                    const copy = try allocator.dupe(u8, value);
                    errdefer allocator.free(copy);
                    try deps.append(allocator, copy);
                    // Skip opening quote + value + closing quote.
                    rest = rest[qpos + value.len + 2 ..];
                }
                if (close_pos != null) {
                    done = true;
                } else {
                    if (lines.next()) |next_line| {
                        idx += 1;
                        cur = stripTrailingComment(next_line);
                    } else done = true;
                }
            }
        }
    }

    const owned_name = try allocator.dupe(u8, name orelse dir_name);
    errdefer allocator.free(owned_name);
    const owned_desc = try allocator.dupe(u8, description);
    errdefer allocator.free(owned_desc);
    const owned_file = try allocator.dupe(u8, file);
    errdefer allocator.free(owned_file);
    const owned_deps = try deps.toOwnedSlice(allocator);
    return ModuleRec{
        .name = owned_name,
        .description = owned_desc,
        .deps = owned_deps,
        .file = owned_file,
        .info_line = info_line,
        .is_internal = is_internal,
    };
}

/// Read a `"..."` literal starting at `start` (after the opening quote).
/// Returns the slice without the closing quote, or null if unterminated.
fn readQuoted(line: []const u8, start: usize) ?[]const u8 {
    if (start >= line.len) return null;
    var i = start;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\' and i + 1 < line.len) {
            i += 1;
            continue;
        }
        if (line[i] == '"') return line[start..i];
    }
    return null;
}

fn isValidModuleName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isLower(name[0])) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    }
    return true;
}

fn detectCycles(allocator: std.mem.Allocator, modules: []ModuleRec, violations: *std.ArrayList(Violation)) !void {
    // state: 0 = unvisited, 1 = in progress, 2 = done
    const n = modules.len;
    const state = try allocator.alloc(u8, n);
    defer allocator.free(state);
    @memset(state, 0);

    var stack = std.ArrayList(usize).empty;
    defer stack.deinit(allocator);

    var ctx = CycleCtx{
        .allocator = allocator,
        .modules = modules,
        .state = state,
        .stack = &stack,
        .violations = violations,
    };
    for (0..n) |i| try cycleVisit(&ctx, i);
}

const CycleCtx = struct {
    allocator: std.mem.Allocator,
    modules: []ModuleRec,
    state: []u8,
    stack: *std.ArrayList(usize),
    violations: *std.ArrayList(Violation),
};

fn cycleVisit(ctx: *CycleCtx, i: usize) !void {
    if (ctx.state[i] == 2) return;
    if (ctx.state[i] == 1) {
        // Back edge: report modules on the stack from this index.
        var start_found = false;
        for (ctx.stack.items) |idx| {
            if (idx == i) start_found = true;
            if (start_found) {
                try pushViolation(ctx.violations, ctx.allocator, "a2", ctx.modules[idx].file, ctx.modules[idx].info_line, "module participates in a dependency cycle", .{});
            }
        }
        return;
    }
    ctx.state[i] = 1;
    try ctx.stack.append(ctx.allocator, i);
    for (ctx.modules[i].deps) |d| {
        for (ctx.modules, 0..) |*other, j| {
            if (std.mem.eql(u8, other.name, d)) {
                try cycleVisit(ctx, j);
                break;
            }
        }
    }
    _ = ctx.stack.pop();
    ctx.state[i] = 2;
}

// ==== §3  Business lint ====

/// `collectModelStructs` over every `.zig` file in a module subtree.
///
/// Modules are not always flat: `zmodu scaffold --with-agent` emits
/// `src/modules/ai/agent/`, so a one-level walk leaves the nested files out of
/// the struct symbol table and b17 cannot classify their types.
fn nestedModuleDir(io: Io, allocator: std.mem.Allocator, parent: []const u8, name: []const u8) bool {
    const marker = std.fs.path.join(allocator, &.{ parent, name, "module.zig" }) catch return false;
    defer allocator.free(marker);
    const file = Dir.cwd().openFile(io, marker, .{}) catch return false;
    file.close(io);
    return true;
}

const max_walk_depth: usize = 64;

fn collectModelStructsTree(
    io: Io,
    allocator: std.mem.Allocator,
    modules_path: []const u8,
    rel_sub: []const u8,
    dir: Dir,
    depth: usize,
    out: *std.StringHashMap(bool),
) !void {
    if (depth >= max_walk_depth) return;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) {
            const parent = if (rel_sub.len == 0) modules_path else try std.fs.path.join(allocator, &.{ modules_path, rel_sub });
            defer if (rel_sub.len != 0) allocator.free(parent);
            if (nestedModuleDir(io, allocator, parent, entry.name)) continue;
            var sub = dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
            defer sub.close(io);
            const next_sub = if (rel_sub.len == 0)
                try allocator.dupe(u8, entry.name)
            else
                try std.fs.path.join(allocator, &.{ rel_sub, entry.name });
            defer allocator.free(next_sub);
            try collectModelStructsTree(io, allocator, modules_path, next_sub, sub, depth + 1, out);
            continue;
        }
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        const rel = if (rel_sub.len == 0)
            try std.fs.path.join(allocator, &.{ modules_path, entry.name })
        else
            try std.fs.path.join(allocator, &.{ modules_path, rel_sub, entry.name });
        defer allocator.free(rel);
        const content = Dir.cwd().readFileAlloc(io, rel, allocator, Io.Limit.limited(4 * 1024 * 1024)) catch |err| {
            if (err == error.OutOfMemory) return err;
            continue;
        };
        defer allocator.free(content);
        try collectModelStructs(allocator, content, out);
    }
}

/// `lintFile` over every `.zig` file in a module subtree, at any depth, and
/// accumulate the two module-level flags b14 needs (a `test` block anywhere in
/// the subtree counts; a nested `CrudApi`/`CrudService` counts too).
///
/// Depth matters. The previous walk opened exactly one directory level, so
/// `src/modules/ai/agent/*.zig` — a module the generator itself creates — was
/// never linted, and its violations never surfaced in `zmodu audit` / `ci`.
fn lintModuleTree(
    io: Io,
    allocator: std.mem.Allocator,
    modules_path: []const u8,
    module_rel: []const u8,
    rel_sub: []const u8,
    dir: Dir,
    depth: usize,
    config: *const RuleConfig,
    violations: *std.ArrayList(Violation),
    saw_test: *bool,
    saw_autocrud: *bool,
) !void {
    if (depth >= max_walk_depth) return;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) {
            const parent = if (rel_sub.len == 0) modules_path else try std.fs.path.join(allocator, &.{ modules_path, rel_sub });
            defer if (rel_sub.len != 0) allocator.free(parent);
            if (nestedModuleDir(io, allocator, parent, entry.name)) continue;
            var sub = dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
            defer sub.close(io);
            const next_sub = if (rel_sub.len == 0)
                try allocator.dupe(u8, entry.name)
            else
                try std.fs.path.join(allocator, &.{ rel_sub, entry.name });
            defer allocator.free(next_sub);
            try lintModuleTree(io, allocator, modules_path, module_rel, next_sub, sub, depth + 1, config, violations, saw_test, saw_autocrud);
            continue;
        }
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;

        const rel = if (rel_sub.len == 0)
            try std.fs.path.join(allocator, &.{ modules_path, entry.name })
        else
            try std.fs.path.join(allocator, &.{ modules_path, rel_sub, entry.name });
        defer allocator.free(rel);
        const content = Dir.cwd().readFileAlloc(io, rel, allocator, Io.Limit.limited(4 * 1024 * 1024)) catch |err| {
            if (err == error.OutOfMemory) return err;
            continue;
        };
        defer allocator.free(content);

        const rel_display = if (rel_sub.len == 0)
            try std.fs.path.join(allocator, &.{ module_rel, entry.name })
        else
            try std.fs.path.join(allocator, &.{ module_rel, rel_sub, entry.name });
        defer allocator.free(rel_display);

        scanModuleFlags(content, saw_test, saw_autocrud);
        if (fileInFilter(rel_display, config.only_files)) {
            try lintFile(allocator, entry.name, content, rel_display, config, violations);
        }
    }
}

fn buildSqlWindow(allocator: std.mem.Allocator, content: []const u8, line_1based: usize, buf: *std.ArrayList(u8)) ![]const u8 {
    buf.clearRetainingCapacity();
    var raw_lines = std.ArrayList([]const u8).empty;
    defer raw_lines.deinit(allocator);
    var split_it = std.mem.splitScalar(u8, content, '\n');
    while (split_it.next()) |l| try raw_lines.append(allocator, l);
    const lines = raw_lines.items;
    const start: usize = line_1based -| 1;
    if (start >= lines.len) return "";
    const first_t = std.mem.trim(u8, stripTrailingComment(lines[start]), " \t\r");
    if (!std.mem.startsWith(u8, first_t, "\\\\")) {
        // Plain Zig string / single-line SQL: never pull in the NEXT statement's
        // WHERE clause, or another line's tenant_id would mask this one (#53).
        try buf.appendSlice(allocator, first_t);
        return buf.items;
    }
    // Contiguous Zig multiline string lines belong to one SQL template: join
    // them, stripping SQL `--` comments per line before flattening.
    var k: usize = start;
    while (k < lines.len and k < start + 32) : (k += 1) {
        var t = std.mem.trim(u8, lines[k], " \t\r");
        if (!std.mem.startsWith(u8, t, "\\\\")) break;
        t = std.mem.trim(u8, t[2..], " \t\r");
        if (std.mem.indexOf(u8, t, "--")) |at| t = std.mem.trimEnd(u8, t[0..at], " \t\r");
        if (t.len == 0) continue;
        if (buf.items.len > 0) try buf.append(allocator, ' ');
        try buf.appendSlice(allocator, t);
    }
    return buf.items;
}

fn moduleHasTenantModelWithoutColumn(io: Io, allocator: std.mem.Allocator, abs_dir: []const u8) bool {
    var dir = Dir.cwd().openDir(io, abs_dir, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.startsWith(u8, entry.name, "model") or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        const full = std.fs.path.join(allocator, &.{ abs_dir, entry.name }) catch continue;
        defer allocator.free(full);
        const content = Dir.cwd().readFileAlloc(io, full, allocator, .limited(1024 * 1024)) catch continue;
        defer allocator.free(content);
        if (tenant_audit.modelDeclaresTenantWithoutColumn(content)) return true;
    }
    return false;
}

fn scanModuleFlags(content: []const u8, saw_test: *bool, saw_autocrud: *bool) void {
    var lines = std.mem.splitScalar(u8, stripUtf8Bom(content), '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, stripTrailingComment(raw), " \t\r");
        if (line.len == 0 or std.mem.startsWith(u8, line, "\\\\")) continue;
        if (std.mem.startsWith(u8, line, "test \"") or std.mem.startsWith(u8, line, "test {")) {
            saw_test.* = true;
        }
        if (std.mem.indexOf(u8, line, "CrudApi(") != null or std.mem.indexOf(u8, line, "CrudService(") != null) {
            saw_autocrud.* = true;
        }
    }
}

fn collectBusiness(
    io: Io,
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    config: *const RuleConfig,
    violations: *std.ArrayList(Violation),
) !void {
    var modules = std.ArrayList(ModuleRec).empty;
    defer {
        for (modules.items) |*rec| rec.deinit(allocator);
        modules.deinit(allocator);
    }
    try collectModules(io, allocator, project_dir, &modules);

    // Build the struct symbol table first: top-level `const X = struct { … }`
    // in every module source file (model.zig, persistence.zig, service.zig,
    // …) → whether the body has a `[]const u8` string field. b17 uses it to
    // skip named types that own no strings (scalar rows).
    var model_symbols = std.StringHashMap(bool).init(allocator);
    defer {
        var kit = model_symbols.iterator();
        while (kit.next()) |e| allocator.free(e.key_ptr.*);
        model_symbols.deinit();
    }
    for (modules.items) |rec| {
        const module_rel = std.fs.path.dirname(rec.file) orelse continue;
        const abs_dir = try std.fs.path.join(allocator, &.{ project_dir, module_rel });
        defer allocator.free(abs_dir);
        var scan_dir = Dir.cwd().openDir(io, abs_dir, .{ .iterate = true }) catch continue;
        defer scan_dir.close(io);
        try collectModelStructsTree(io, allocator, abs_dir, "", scan_dir, 0, &model_symbols);
    }
    // Tenant-bearing tables for b32 SQL predicate checks (#53).
    const src_abs = try std.fs.path.join(allocator, &.{ project_dir, "src" });
    defer allocator.free(src_abs);
    const tenant_tables = if (config.disabled.contains("b32"))
        try allocator.alloc(tenant_audit.TenantTable, 0)
    else
        try tenant_audit.collectTenantTables(allocator, io, src_abs);
    defer tenant_audit.deinitTenantTables(allocator, tenant_tables);

    var effective_cfg = config.*;
    effective_cfg.model_symbols = &model_symbols;
    effective_cfg.tenant_tables = tenant_tables;

    for (modules.items) |rec| {
        const module_rel = std.fs.path.dirname(rec.file) orelse continue;
        const abs_dir = try std.fs.path.join(allocator, &.{ project_dir, module_rel });
        defer allocator.free(abs_dir);
        var mod_dir = Dir.cwd().openDir(io, abs_dir, .{ .iterate = true }) catch continue;
        defer mod_dir.close(io);

        effective_cfg.model_missing_sql_tenant = if (config.disabled.contains("b32"))
            false
        else
            moduleHasTenantModelWithoutColumn(io, allocator, abs_dir);

        // b14 — autoCrud modules must ship tests (generated `tests.zig` or
        // hand-written `test "…"` blocks). Scoped to modules using
        // http.CrudApi / data.CrudService so hand-written legacy modules
        // (tenant-mgmt/tenant-shop style) aren't gated before migration.
        var module_has_test = false;
        var module_uses_autocrud = false;
        try lintModuleTree(io, allocator, abs_dir, module_rel, "", mod_dir, 0, &effective_cfg, violations, &module_has_test, &module_uses_autocrud);
        if (module_uses_autocrud and !module_has_test and config.only_files.len == 0 and !config.disabled.contains("b14")) {
            try pushViolation(violations, allocator, "b14", module_rel, 1, "autoCrud module has no tests — add a smoke test (generated projects ship tests.zig; run via zig build test)", .{});
        }
    }
}

fn lintFile(
    allocator: std.mem.Allocator,
    file_name: []const u8,
    content: []const u8,
    rel_path: []const u8,
    config: *const RuleConfig,
    violations: *std.ArrayList(Violation),
) !void {
    // Row count before ANY rule in this call emits (b8 included) — line-level
    // exemption filtering below only touches violations this invocation produced.
    const prior_count = violations.items.len;
    if (!config.disabled.contains("b8")) {
        try lintCrossModuleImports(allocator, rel_path, content, violations);
    }

    const scan_content = stripUtf8Bom(content);
    var lines = std.mem.splitScalar(u8, scan_content, '\n');
    var idx: usize = 1;
    // Reusable scratch buffer for string-literal-stripped code checks (never
    // borrowed across iterations).
    var code_buf = std.ArrayList(u8).empty;
    defer code_buf.deinit(allocator);
    var b32_win = std.ArrayList(u8).empty;
    defer b32_win.deinit(allocator);
    var jwt_no_perm: ?[]usize = null;
    defer if (jwt_no_perm) |s| allocator.free(s);
    if (layer_audit.isApiLayerFile(file_name) and !config.disabled.contains("b34") and std.mem.indexOf(u8, scan_content, ".auth") != null) {
        jwt_no_perm = try route_policy.findJwtMissingPermissionLines(allocator, scan_content);
    }
    // Track an unused `catch |X|` capture to report `_ = X;` a few lines later.
    var pending_catch: ?[]const u8 = null;
    var pending_line: usize = 0;
    // Track a CRUD-named service fn to catch a pure passthrough body (b12).
    var pending_fn: ?[]const u8 = null;
    var pending_fn_line: usize = 0;
    // b16 — multi-write methods must run inside a transaction.
    var fn_write_count: usize = 0;
    var fn_tx_seen = false;
    var fn_open = false;
    var fn_open_line: usize = 0;
    var fn_open_name: ?[]const u8 = null;
    // b17 — owned-string queryRow* results must be freed (freeScanned) or the
    // caller leaks; scope-local code should prefer queryRowBorrowed instead.
    // Granularity is per allocation point: every owned queryRow* call in the fn
    // becomes one `QrItem` and is judged on its own by flushOwnedRow, so a
    // single `freeScanned` can no longer clear the whole fn.
    var qr_items: std.ArrayList(QrItem) = .empty;
    defer qr_items.deinit(allocator);
    var qr_free_lines: std.ArrayList([]const u8) = .empty;
    defer qr_free_lines.deinit(allocator);
    // b10 — a `catch` whose empty body opens on a later line. Both shapes
    // (`foo() catch {\n};` and `foo() catch\n{};`) are invisible to a
    // single-line test, so the tail is carried across lines.
    var pending_catch_kw_line: usize = 0; // saw bare `catch` / `catch |e|`, body pending
    var pending_catch_brace_line: usize = 0; // saw `catch {`, closing brace pending
    // b18 — pseudo-transaction guard: beginTx() followed by a pool-connection
    // exec in the same fn (auto-commit, rollback no-op).
    var b18_begin_seen = false;
    // b23 — allocator ownership: names bound from a call that took an allocator.
    // Keys borrow from `content`, which outlives this call.
    var alloc_produced = std.StringHashMap(void).init(allocator);
    defer alloc_produced.deinit();
    // `const x = queryRow(...)` whose value is delegated via the next-line
    // `return x;` — ownership transfers, no leak at this call site.
    var pending_qr_var: ?[]const u8 = null;
    // Index into `qr_items` of the allocation `pending_qr_var` came from.
    var pending_qr_item: usize = 0;
    // Inside a `return .{ … };` assembly that may borrow the pending var whole.
    var in_return_assembly = false;
    // A queryRow* call whose first argument starts on the NEXT line (e.g.
    // `queryRow(\n struct {cnt: i64}, …)`); resolved there (cross-line inline
    // struct → scalar check; otherwise count normally).
    var pending_qr_open_line: usize = 0;
    // Binding from the open line (`const tenant = …queryRow(\n`) — carried so
    // the next-line type resolution can still name the QrItem (and so
    // `return tenant;` after a `catch` can mark ownership transfer).
    var pending_qr_open_bound: ?[]const u8 = null;
    // Multi-line `struct { … }` body started on a line without `}`: accumulate
    // until the closing brace, then apply the same `[]const u8` heuristic.
    var pending_qr_struct_line: usize = 0;
    var pending_qr_struct_has_string = false;
    var pending_qr_struct_bound: ?[]const u8 = null;
    while (lines.next()) |raw_line| : (idx += 1) {
        const raw_trimmed = std.mem.trim(u8, raw_line, " \t\r");
        if (raw_trimmed.len == 0 or std.mem.startsWith(u8, raw_trimmed, "//")) continue;

        // Multiline string literal lines (`\\...`) are prose/templates, not
        // Zig code — only b3 (SQL string literal check) inspects them.
        if (std.mem.startsWith(u8, raw_trimmed, "\\\\")) {
            if ((std.mem.eql(u8, file_name, "persistence.zig") or std.mem.eql(u8, file_name, "service.zig")) and !config.disabled.contains("b3")) {
                if (looksLikeSql(raw_trimmed) and hasNonEmptyStringLiteral(raw_trimmed) and !onlySafeSqlLiterals(raw_trimmed, config.b3_allow_format_literals)) {
                    try pushViolation(violations, allocator, "b3", rel_path, idx, "SQL statement contains string literals — bind values with ? (sqlx: data.scopedQuery / queryRowPartialOptional; zent: QueryOptions + QueryBuilder.apply / setFields / zent.sql_statement.render); // audit: ignore b3 <reason> only for non-injectable constants", .{});
                }
            }
            continue;
        }

        // `line` / `trimmed` strip trailing `//` comments while preserving
        // string literals AND borrowing directly from `content`. `code_line`
        // also empties string/char literal contents into `code_buf` (ephemeral,
        // never stored across iterations) for code-only rules.
        const line = stripTrailingComment(raw_line);
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        const code_line = try stripStringLiterals(allocator, trimmed, &code_buf);

        // b18 — pseudo-transaction: beginTx() then a pool-connection exec.
        // Writing via client/backend after beginTx auto-commits on the pool
        // connection; tx.rollback() becomes a no-op. Everything inside the
        // transaction must go through the tx handle (tx.exec / execTx).
        if ((layer_audit.isServiceLayerFile(file_name) or layer_audit.isPersistenceLayerFile(file_name)) and !config.disabled.contains("b18")) {
            if (pubFnName(trimmed)) |_| {
                b18_begin_seen = false;
            } else {
                if (std.mem.indexOf(u8, code_line, "beginTx") != null) b18_begin_seen = true;
                if (b18_begin_seen and isPoolExec(code_line)) {
                    try pushViolation(violations, allocator, "b18", rel_path, idx, "beginTx() 后仍用池连接 exec — 事务内读写必须走 tx 句柄 (tx.exec / backend.execTx)，否则自动提交且 rollback 无效（伪事务）", .{});
                    b18_begin_seen = false;
                }
            }
        }

        // b19 — bare panic in the request path: api/service/persistence run on
        // the shared worker pool, so a panic aborts the whole process and
        // kills every in-flight request, not just the buggy one. Return an
        // error instead (handler → respondErr / error propagation).
        // Idiomatic switch-prong exhaustiveness (`=> unreachable,`) is fine;
        // we flag the statement form — a catch whose body is `unreachable`, or
        // a bare `unreachable;` — plus explicit `@panic(...)`.
        if ((std.mem.eql(u8, file_name, "api.zig") or std.mem.eql(u8, file_name, "service.zig") or std.mem.eql(u8, file_name, "persistence.zig")) and !config.disabled.contains("b19")) {
            if (std.mem.indexOf(u8, code_line, "@panic(") != null or std.mem.endsWith(u8, code_line, "unreachable;")) {
                try pushViolation(violations, allocator, "b19", rel_path, idx, "请求路径裸 panic — panic 会终止整个进程（拖垮全部在途请求）；改为返回错误（handler 用 respondErr / 错误传播），确实不可能的分支用 // audit: ignore b19 注明", .{});
            }
        }

        // b20 — app-level shared mutable HashMap at file scope: concurrent
        // put/resize from the worker pool tears map metadata and crashes
        // readers (panic: incorrect alignment). Fill at startup, then
        // freeze() (zmodu.FrozenMap/FrozenStringMap) or guard with a mutex.
        if ((std.mem.eql(u8, file_name, "api.zig") or std.mem.eql(u8, file_name, "service.zig") or std.mem.eql(u8, file_name, "persistence.zig")) and !config.disabled.contains("b20")) {
            const file_scope_var = std.mem.startsWith(u8, line, "var ") or std.mem.startsWith(u8, line, "pub var ");
            if (file_scope_var and std.mem.indexOf(u8, code_line, "HashMap") != null and std.mem.indexOf(u8, code_line, "FrozenMap") == null) {
                try pushViolation(violations, allocator, "b20", rel_path, idx, "文件作用域共享可变 HashMap — worker 池并发 put/resize 会撕裂元数据导致读者崩溃；改用 zmodu.FrozenMap/FrozenStringMap（启动期填充后 freeze）或加互斥锁", .{});
            }
        }

        // b21 — bare @alignCast in the request path: the classic source of
        // `panic: incorrect alignment` is a pointer into a map/arena that was
        // reallocated or torn by a concurrent writer. Each @alignCast must
        // carry a provenance justification (// audit: ignore b21 + comment).
        // The sanctioned casts are exempt: `ctx.user_data` (ComptimeRouter
        // *State) and `@alignCast(self)` (API singleton → user_data at
        // route-registration time; the singleton outlives the server).
        if ((std.mem.eql(u8, file_name, "api.zig") or std.mem.eql(u8, file_name, "service.zig") or std.mem.eql(u8, file_name, "persistence.zig")) and !config.disabled.contains("b21")) {
            if (std.mem.indexOf(u8, code_line, "@alignCast(") != null and
                std.mem.indexOf(u8, code_line, "user_data") == null and
                std.mem.indexOf(u8, code_line, "@alignCast(self)") == null)
            {
                try pushViolation(violations, allocator, "b21", rel_path, idx, "请求路径裸 @alignCast — 指针来源必须是稳定内存；跨线程共享 map 的值指针在 resize 时会撕裂（panic: incorrect alignment）。确认来源后用 // audit: ignore b21 并注释出处", .{});
            }
        }

        // b22 — client-chosen tenant/identity. Three shapes, one bug class:
        // the URL is attacker-controlled, so a tenant or user id pulled out
        // of it lets anyone read (or write) another tenant's/user's rows by
        // editing the query string.
        //   - `.tenant_source = .query` (zent-modulith CrudApi)
        //   - `ctx.queryInt(i64, "tenantId"/"tenant_id"/"userId"/"user_id", …)`
        //   - `ctx.queryStr("tenantId"/…)`
        // The tenant comes from the JWT `aud` claim via the catalog
        // middleware (`.attr`, read back with `ctx.tenantId()`); the user id
        // from `ctx.userIdInt` / `requireUserIdInt`.
        if (!config.disabled.contains("b22")) {
            const query_identity = std.mem.indexOf(u8, trimmed, "queryInt(i64, \"tenantId\"") != null or
                std.mem.indexOf(u8, trimmed, "queryStr(\"tenantId\"") != null or
                std.mem.indexOf(u8, trimmed, "queryInt(i64, \"tenant_id\"") != null or
                std.mem.indexOf(u8, trimmed, "queryStr(\"tenant_id\"") != null or
                std.mem.indexOf(u8, trimmed, "queryInt(i64, \"userId\"") != null or
                std.mem.indexOf(u8, trimmed, "queryStr(\"userId\"") != null or
                std.mem.indexOf(u8, trimmed, "queryInt(i64, \"user_id\"") != null or
                std.mem.indexOf(u8, trimmed, "queryStr(\"user_id\"") != null or
                std.mem.indexOf(u8, trimmed, "queryInt(i64, \"org_id\"") != null or
                std.mem.indexOf(u8, trimmed, "queryStr(\"org_id\"") != null or
                std.mem.indexOf(u8, trimmed, "queryInt(i64, \"orgId\"") != null or
                std.mem.indexOf(u8, trimmed, "queryStr(\"orgId\"") != null or
                std.mem.indexOf(u8, trimmed, "queryInt(i64, \"app_id\"") != null or
                std.mem.indexOf(u8, trimmed, "queryStr(\"app_id\"") != null or
                std.mem.indexOf(u8, trimmed, "queryInt(i64, \"workspace_id\"") != null or
                std.mem.indexOf(u8, trimmed, "queryStr(\"workspace_id\"") != null or
                std.mem.indexOf(u8, trimmed, "queryInt(i64, \"company_id\"") != null or
                std.mem.indexOf(u8, trimmed, "queryStr(\"company_id\"") != null or
                std.mem.indexOf(u8, trimmed, "queryInt(i64, \"shop_id\"") != null or
                std.mem.indexOf(u8, trimmed, "queryStr(\"shop_id\"") != null;
            if (std.mem.indexOf(u8, trimmed, "tenant_source = .query") != null or query_identity) {
                if (tenant_audit.hasSuperAdminGuard(scan_content, idx)) {
                    try pushAdvisory(violations, allocator, "b22", rel_path, idx, "query identity inside superadmin-guarded function (non-blocking advisory) — verify guard covers this branch or add // audit: ignore b22 <reason>", .{});
                } else if (tenant_audit.isNonIdentityTargetParam(trimmed)) {
                    try pushAdvisory(violations, allocator, "b22", rel_path, idx, "query target parameter (e.g. userId filter) rather than tenant identity assignment (non-blocking advisory) — ensure downstream filters by tenant (#53)", .{});
                } else {
                    try pushViolation(violations, allocator, "b22", rel_path, idx, "租户/用户身份取自 query 参数（客户端可任意篡改，改一个 URL 即可跨租户/冒用用户）— 租户改走 JWT aud → attr（.attr / ctx.tenantId()），用户改走 ctx.userIdInt / requireUserIdInt；仅公开 demo 可用 // audit: ignore b22 豁免", .{});
                }
            }
        }

        // b23 — allocator ownership: `deinitRow(s)` / `deinitRows(...)` release
        // through the *client's* allocator, so they may only be handed a row the
        // driver scanned and the client owns (`Query().All()`, builder `Save()`).
        // A row produced by a call that took an allocator already belongs to
        // that allocator — `CrudService.getOwned(allocator, …)` (zent 0.73 renamed
        // `get`; the framework's own `data.CrudService` still spells it `get`)
        // returns an `ownedCopy(allocator, …)`, `query.zig` states that `AllIn(arena)`
        // rows must "not be passed to deinitRows/deinitEntity, which would free
        // them into the wrong allocator", and `queryRowOwned` /
        // `scanRowsToOwned` are the same shape. Freeing one here is a
        // cross-allocator free: `free of invalid memory`, which kills the
        // process (the allocator-mismatch incident in docs/reference/ZENT.md §14).
        //
        // Deliberately narrow: it keys on "the producer call mentions an
        // allocator/arena", which is the discriminator the docs give. A rule
        // that guessed at which helpers copy is a rule that fires on correct
        // code.
        if (!config.disabled.contains("b23")) {
            if (allocatorProducedBinding(code_line) != null) {
                if (allocatorProducedBinding(trimmed)) |name| {
                    try alloc_produced.put(name, {});
                }
            } else if (deinitRowTarget(code_line)) |target| {
                if (alloc_produced.contains(target)) {
                    try pushViolation(violations, allocator, "b23", rel_path, idx, "把「由带 allocator 形参的函数产出」的行交给了 deinitRow/deinitRows —— 那是用 client 的分配器释放别人的内存（`free of invalid memory`，会打死进程）。只对驱动扫描出来的行用 deinitRow(s)（`Query().All()` / builder `Save()`）；`getOwned`（旧名 `get`）/ `AllIn(arena)` / `queryRowOwned` / `scanRowsToOwned` 的返回值由那个 allocator 自己回收（arena 会自己清）。确属误报则在同一行加 `// audit: ignore b23` 并注明出处", .{});
                }
            }
        }

        // b24 — entropy source: `std.Io.random(` is not a CSPRNG — its docs say
        // that on failure it falls back to pid + wall-clock + ASLR, so a caller
        // deriving a lock owner id, a session token or an API-key salt from it
        // can end up with two replicas sharing a credential (AGENTS.md
        // "CSPRNG"). `std.crypto.random` is not declared by this toolchain at
        // all. Seeding a non-cryptographic PRNG is the same defect by a longer
        // road: its state is recoverable from a few outputs and the seed is
        // whatever the caller assembled — the shape that shipped a predictable
        // anti-replay nonce in `src/web4/challenge.zig` (see weakPrngSeed).
        // `std.Io.randomSecure(io, buf)` is the only sanctioned spelling; it
        // returns `error.EntropyUnavailable` rather than degrading. Keys on
        // the whole identifier, not `random(`, so `randomSecure` — which the
        // line-level comment skip below has already distinguished — never
        // matches: the Secure form is stripped before the test.
        if (!config.disabled.contains("b24")) {
            if (weakEntropyCall(code_line)) {
                try pushViolation(violations, allocator, "b24", rel_path, idx, "非 CSPRNG 熵源 — std.Io.random 失败时回落 pid+墙钟+ASLR（两个副本可能算出同一个凭证），std.crypto.random 本工具链根本不存在；用时钟/指针/计数器播种 std.Random.DefaultPrng（= Xoshiro256）等非加密 PRNG 也一样可预测 —— challenge/nonce/会话令牌/盐值由此推出即可被重放。改用 std.Io.randomSecure(io, buf)：失败即 error.EntropyUnavailable，绝不降级（AGENTS.md「CSPRNG」）；测试用固定种子做可复现、或确属不可能出问题的演示代码，在同一行加 // audit: ignore b24 并注明缘由", .{});
            }
        }

        // b25 — a value allocated inline as the argument of a fallible
        // `append`/`put`: `try list.append(allocator, try allocator.dupe(u8,
        // s))`. When the outer call fails, the value the inner call just made
        // has no owner and leaks（「分配后失败即丢」）. Bind it to a local with
        // its own errdefer (or route through a consuming helper —
        // putJsonField / appendOwnedString / appendEntry) and append/put last.
        // The consuming helpers never match: they are not spelled `.append(`
        // / `.put(` (see inlineAllocIntoFallibleCall for the exact 口径).
        //
        // Deliberately the narrower of the two gates that look for this shape.
        // b25 runs over **consumer app code** (`src/modules/**`), and its
        // needle requires the *first* argument to be an allocator spelling, so
        // a first-argument-inline `put(try dupe(k), try dupe(v))` is excluded
        // outright. The stricter gate is the repo-side scan
        // (`scripts/lib/zig-scan.awk`): `inline_alloc` matches b25's narrow
        // shape, and `inline_alloc_owned` additionally catches an inline
        // allocation handed to a `*Owned(` helper — `putOwned` is a
        // framework-internal name app code has no equivalent of, which is why
        // b25 leaves that half out. That gate is also the enforced one
        // (`check-production.sh`, `INLINE_ALLOC_ENFORCED`), while b25 reports
        // through `.zmodu/audit-baseline.json`.
        if (!config.disabled.contains("b25")) {
            if (inlineAllocIntoFallibleCall(code_line)) {
                try pushViolation(violations, allocator, "b25", rel_path, idx, "把分配直接写在 fallible append/put 的实参里 —— 外层调用一旦失败，内层刚分配的值无人持有即泄漏。先把分配绑到带 errdefer 的局部值（或走会接管失败的 helper：putJsonField / appendOwnedString / appendEntry），append/put 放最后；确属误报在同一行加 // audit: ignore b25 并注明缘由", .{});
            }
        }

        // b26 — `sendErrorResponse(<status>, 0, …)`: in the legacy
        // `{code,msg,data}` envelope the second argument is the business
        // `code`, and 0 is the *success* value there (`sendSuccess` writes
        // `"code":0`) — so an error response carrying `code:0` is a
        // self-contradicting contract, the exact anti-pattern
        // BEST_PRACTICES.md calls an old-implementation bug (and the one
        // that shipped in ApiKeyAuth's own deny path). Since the Server.zig
        // ergonomics change the envelope code falls back to the HTTP status
        // when the caller passes `null`, so `sendError(status, msg)` /
        // `sendErrorResponse(status, null, msg)` is the correct shape; a
        // genuine independent business code (Validation's 4220) is the only
        // legitimate non-null second argument. Line-shaped: only a literal
        // `0` as the second argument of a single-line call matches — null,
        // non-zero literals and variables are the negative space and must
        // never fire.
        if (!config.disabled.contains("b26")) {
            if (zeroCodeErrorResponse(code_line)) {
                try pushViolation(violations, allocator, "b26", rel_path, idx, "code=0 — {{code,msg,data}} 信封里 0 是成功语义（sendSuccess 就写 \"code\":0），错误响应带 code:0 是自相矛盾的契约（BEST_PRACTICES.md 点名的旧实现 bug，ApiKeyAuth 的 deny 自己就中过）。信封 code 为 ?i32、传 null 即回退 HTTP status：改用 sendError(status, msg) 或 sendErrorResponse(status, null, msg)；确需独立业务码（如 Validation 的 4220）才算正当非空实参。确属误报在同一行加 // audit: ignore b26 并注明缘由", .{});
            }
        }

        // b16 — track the current service method: count write calls, look for
        // a transaction, and flag 2+ writes without one when the method ends.
        if (layer_audit.isServiceLayerFile(file_name) and !config.disabled.contains("b16")) {
            if (pubFnName(trimmed)) |fn_name| {
                try flushMultiWrite(fn_open, fn_open_name, fn_open_line, fn_write_count, fn_tx_seen, rel_path, allocator, violations);
                fn_open = true;
                fn_open_name = fn_name;
                fn_open_line = idx;
                fn_write_count = 0;
                fn_tx_seen = layer_audit.hasTxParam(code_line);
            } else if (fn_open) {
                if (containsAny(code_line, &.{ "transact", "beginTx", ".begin(", "withTx" }) or
                    std.mem.indexOf(u8, code_line, "tx.") != null or
                    layer_audit.hasTxParam(code_line))
                {
                    fn_tx_seen = true;
                }
                if (isWriteCall(code_line)) fn_write_count += 1;
                if (std.mem.eql(u8, code_line, "}")) {
                    try flushMultiWrite(fn_open, fn_open_name, fn_open_line, fn_write_count, fn_tx_seen, rel_path, allocator, violations);
                    fn_open = false;
                    fn_open_name = null;
                }
            }
        }

        // b17 — owned-string queryRow* results never freed: `queryRow` /
        // `queryRowPartial` return string fields dupe'd into the client's
        // allocator, so each call site must `freeScanned` them (or delegate
        // ownership via `return`). Scope-local code should prefer the RAII
        // `queryRowBorrowed` (arena owned by the wrapper, nothing to free).
        //
        // Granularity: per allocation point, not per fn. Each owned queryRow*
        // call is appended as its own QrItem and resolved independently at
        // flush time (a named binding only counts as freed when a
        // `freeScanned(...)` in the same fn names that variable), so one
        // `freeScanned` no longer washes every other call in the fn.
        if ((std.mem.eql(u8, file_name, "service.zig") or std.mem.eql(u8, file_name, "persistence.zig")) and !config.disabled.contains("b17")) {
            if (pubFnName(trimmed)) |_| {
                try flushOwnedRow(qr_items.items, qr_free_lines.items, rel_path, allocator, violations);
                qr_items.clearRetainingCapacity();
                qr_free_lines.clearRetainingCapacity();
                pending_qr_var = null;
                pending_qr_item = 0;
                pending_qr_open_line = 0;
                pending_qr_open_bound = null;
                pending_qr_struct_line = 0;
                pending_qr_struct_bound = null;
            } else {
                // Delegate pattern: `const x = queryRow(...); return x;` —
                // the following line(s) decide whether ownership transfers
                // (direct `return x;`, a `return .{ … x … };` assembly, or an
                // intermediate `const y = .{ … x … }; return y;` chain).
                if (pending_qr_var) |v| {
                    if (in_return_assembly) {
                        if (isWholeVarAssign(line, v)) markQrReturned(qr_items.items, pending_qr_item);
                        if (std.mem.endsWith(u8, trimmed, "};")) {
                            in_return_assembly = false;
                            pending_qr_var = null;
                        }
                    } else if (isReturnVar(trimmed, v)) {
                        markQrReturned(qr_items.items, pending_qr_item);
                        pending_qr_var = null;
                    } else if (std.mem.indexOf(u8, line, "return .{") != null) {
                        in_return_assembly = true;
                        if (isWholeVarAssign(line, v)) markQrReturned(qr_items.items, pending_qr_item);
                        if (std.mem.endsWith(u8, trimmed, "};")) {
                            in_return_assembly = false;
                            pending_qr_var = null;
                        }
                    } else if (constAssignedVar(line)) |alias| {
                        // Intermediate assembly/alias: ownership follows the
                        // alias until it is returned (or used elsewhere). Still
                        // the same allocation, so the QrItem is unchanged.
                        pending_qr_var = if (isWholeVarAssign(line, v)) alias else null;
                    } else if (!isOwnedQueryContinuation(trimmed)) {
                        pending_qr_var = null;
                    }
                }
                // `return name;` after a `catch`/`switch` that cleared the
                // pending pointer — still ownership transfer for that binding.
                if (std.mem.startsWith(u8, trimmed, "return ")) {
                    for (qr_items.items, 0..) |*item, i| {
                        if (item.name) |n| {
                            if (isReturnVar(trimmed, n)) {
                                item.returned = true;
                                pending_qr_item = i;
                                pending_qr_var = null;
                            }
                        }
                    }
                }
                if (std.mem.indexOf(u8, code_line, "freeScanned") != null) {
                    try qr_free_lines.append(allocator, trimmed);
                }
                // Multi-line inline struct body: keep scanning until `}`.
                if (pending_qr_struct_line > 0) {
                    if (std.mem.indexOf(u8, trimmed, "[]const u8") != null) pending_qr_struct_has_string = true;
                    if (std.mem.indexOfScalar(u8, trimmed, '}') != null) {
                        if (pending_qr_struct_has_string) {
                            const bound = pending_qr_struct_bound;
                            try qr_items.append(allocator, .{ .line = pending_qr_struct_line, .name = bound, .returned = false });
                            if (bound) |name| {
                                pending_qr_item = qr_items.items.len - 1;
                                pending_qr_var = name;
                            }
                        }
                        pending_qr_struct_line = 0;
                        pending_qr_struct_bound = null;
                        pending_qr_struct_has_string = false;
                    }
                }
                // Cross-line queryRow* call: first argument starts next line.
                if (pending_qr_open_line > 0) {
                    const open_line = pending_qr_open_line;
                    const bound = pending_qr_open_bound;
                    pending_qr_open_line = 0;
                    pending_qr_open_bound = null;
                    if (std.mem.startsWith(u8, trimmed, "struct {")) {
                        if (std.mem.indexOfScalar(u8, trimmed, '}') == null) {
                            // `struct {\n … \n},` — defer scalar check.
                            pending_qr_struct_line = open_line;
                            pending_qr_struct_bound = bound;
                            pending_qr_struct_has_string = std.mem.indexOf(u8, trimmed, "[]const u8") != null;
                        } else if (!isScalarInlineStruct(line)) {
                            try qr_items.append(allocator, .{ .line = open_line, .name = bound, .returned = false });
                            if (bound) |name| {
                                pending_qr_item = qr_items.items.len - 1;
                                pending_qr_var = name;
                            }
                        }
                    } else if (!namedArgTypeHasNoString(trimmed, config.model_symbols)) {
                        try qr_items.append(allocator, .{ .line = open_line, .name = bound, .returned = false });
                        if (bound) |name| {
                            pending_qr_item = qr_items.items.len - 1;
                            pending_qr_var = name;
                        }
                    }
                }
                if (isOwnedQueryRowCall(code_line)) {
                    if (queryRowFirstArgOpen(code_line)) {
                        // First argument on the next line — resolve there.
                        // `return try …queryRow(` transfers ownership outright,
                        // regardless of where the type lands; don't cancel the
                        // delegation by deferring to the next line.
                        if (isReturnOfOwnedQueryRow(code_line)) {
                            pending_qr_open_line = 0;
                            pending_qr_open_bound = null;
                        } else {
                            pending_qr_open_line = idx;
                            pending_qr_open_bound = constAssignedVar(trimmed);
                        }
                    } else if (isScalarInlineStruct(code_line) or namedTypeHasNoString(code_line, config.model_symbols)) {
                        // Inline `struct { … }` without `[]const u8` fields
                        // (e.g. `struct { count: i64 }`, `[]i64` slices), or a
                        // named type the symbol table knows to be string-free:
                        // row owns no strings — nothing to free.
                    } else {
                        const bound = constAssignedVar(trimmed);
                        try qr_items.append(allocator, .{ .line = idx, .name = bound, .returned = isReturnOfOwnedQueryRow(code_line) });
                        pending_qr_item = qr_items.items.len - 1;
                        if (isReturnOfOwnedQueryRow(code_line)) {
                            // `return …queryRow(...)` — ownership transfers.
                        } else if (bound) |name| {
                            pending_qr_var = name;
                        }
                    }
                }
                if (std.mem.eql(u8, code_line, "}")) {
                    try flushOwnedRow(qr_items.items, qr_free_lines.items, rel_path, allocator, violations);
                    qr_items.clearRetainingCapacity();
                    qr_free_lines.clearRetainingCapacity();
                    in_return_assembly = false;
                    pending_qr_open_line = 0;
                    pending_qr_open_bound = null;
                    pending_qr_struct_line = 0;
                    pending_qr_struct_bound = null;
                    pending_qr_struct_has_string = false;
                    pending_qr_var = null;
                    pending_qr_item = 0;
                }
            }
        }

        // b11 — unused catch capture (`catch |err| { _ = err;` → `catch {`).
        if (!config.disabled.contains("b11")) {
            if (pending_catch) |name| {
                if (idx - pending_line <= 15 and discardsCatchCapture(code_line, name)) {
                    try pushViolation(violations, allocator, "b11", rel_path, pending_line, "unused catch capture — write `catch {{` (Zig 0.17 discards the error set)", .{});
                    pending_catch = null;
                }
                if (idx - pending_line > 15) pending_catch = null;
            }
            if (std.mem.indexOf(u8, code_line, "catch |_|")) |_| {
                try pushViolation(violations, allocator, "b11", rel_path, idx, "unused catch capture — write `catch {{` (Zig 0.17 discards the error set)", .{});
            } else if (std.mem.indexOf(u8, code_line, "catch |")) |_| {
                if (std.mem.indexOf(u8, trimmed, "catch |")) |cpos| {
                    const rest = trimmed[cpos + "catch |".len ..];
                    if (std.mem.indexOfScalar(u8, rest, '|')) |name_end| {
                        const name = rest[0..name_end];
                        if (name.len > 0 and name[0] != '_') {
                            pending_catch = name;
                            pending_line = idx;
                        }
                    }
                }
            }
        }

        // b1 / b2 — SQL in handler/model files.
        if (std.mem.eql(u8, file_name, "api.zig")) {
            if (containsAny(code_line, &.{ ".exec(", "queryCursor", "queryRows", "queryRow(" }) and !config.disabled.contains("b1")) {
                try pushViolation(violations, allocator, "b1", rel_path, idx, "api.zig handler contains SQL execution (SQL belongs in persistence/service)", .{});
            }
        } else if (std.mem.eql(u8, file_name, "model.zig")) {
            if (containsAny(code_line, &.{ ".exec(", "queryCursor", "queryRows", "queryRow(" }) and !config.disabled.contains("b2")) {
                try pushViolation(violations, allocator, "b2", rel_path, idx, "model.zig contains SQL (models must not touch the database)", .{});
            }
        }

        // b3 — non-parameterized SQL in persistence/service. A literal that is
        // only compared against a column (`AND status = 'active'`) carries no
        // caller input and is exempt; interpolated (`{s}`), concatenated
        // (`++`) or non-`=`-position literals are still reported.
        if (std.mem.eql(u8, file_name, "persistence.zig") or std.mem.eql(u8, file_name, "service.zig")) {
            if (looksLikeSql(trimmed) and hasNonEmptyStringLiteral(trimmed) and
                !onlySafeSqlLiterals(trimmed, config.b3_allow_format_literals) and !config.disabled.contains("b3"))
            {
                try pushViolation(violations, allocator, "b3", rel_path, idx, "SQL statement contains string literals — bind values with ? (sqlx: data.scopedQuery / queryRowPartialOptional; zent: QueryOptions + QueryBuilder.apply / setFields / zent.sql_statement.render); // audit: ignore b3 <reason> only for non-injectable constants", .{});
            }
        }

        // b27 / b28 — transaction begin without a nearby errdefer rollback.
        // Checked on ALL non-test module files (service_*.zig / persistence_*.zig
        // shards included), with separate rules and fix hints for sqlx vs zent
        // so line exemptions never cross stacks (#48).
        const is_test_file = std.mem.eql(u8, file_name, "test.zig") or std.mem.eql(u8, file_name, "tests.zig") or
            std.mem.startsWith(u8, file_name, "test_") or std.mem.endsWith(u8, file_name, "_test.zig");
        if (!is_test_file) {
            const zent_tx = isZentBeginTxLine(code_line);
            if (!zent_tx and std.mem.indexOf(u8, code_line, ".beginTx(") != null and
                std.mem.indexOf(u8, code_line, "withTx") == null and
                !config.disabled.contains("b27") and
                !(try hasRollbackNearby(allocator, scan_content, idx, 120)))
            {
                try pushViolation(violations, allocator, "b27", rel_path, idx, "sqlx beginTx without a nearby errdefer rollback — prefer backend.withTx(ctx.sqlContext(), R, fn) or add `errdefer tx.rollback() catch |err| std.log.debug(...)`", .{});
            }
            if (zent_tx and std.mem.indexOf(u8, code_line, "withTx") == null and
                !config.disabled.contains("b28") and
                !(try hasRollbackNearby(allocator, scan_content, idx, 120)))
            {
                try pushViolation(violations, allocator, "b28", rel_path, idx, "zent beginTx without a nearby errdefer rollback — add `defer tx.deinit()` and `errdefer tx.rollback() catch |err| std.log.warn(...)` (never sqlx backend.withTx)", .{});
            }
            // b29 — swallowing dupe OOM into a literal/empty slice mixes heap
            // and static pointers and hides allocation failure.
            if (std.mem.indexOf(u8, code_line, "dupe(u8,") != null and
                (std.mem.indexOf(u8, code_line, "catch \"\"") != null or std.mem.indexOf(u8, code_line, "catch .{}") != null) and
                !config.disabled.contains("b29"))
            {
                try pushViolation(violations, allocator, "b29", rel_path, idx, "dupe(u8, ...) catch empty literal hides OOM and mixes heap with literal pointers — propagate with `try` instead of silently substituting a literal", .{});
            }
            // Advisory rules (warning, non-blocking): heuristic AI SQL smells
            // that must never fail `zmodu ci` on legacy code (#49.2).
            if (std.mem.indexOf(u8, code_line, ".paged(") != null and
                !config.disabled.contains("b30") and
                !hasOrderByNearby(scan_content, idx))
            {
                try pushAdvisory(violations, allocator, "b30", rel_path, idx, "paged() without ORDER BY — pass a unique order_by tiebreaker (e.g. create_time DESC, id DESC) so pages cannot skip/duplicate rows", .{});
            }
            if (std.mem.indexOf(u8, code_line, "_ = try") != null and
                (std.mem.indexOf(u8, code_line, ".Save(") != null or std.mem.indexOf(u8, code_line, ".update(") != null) and
                !config.disabled.contains("b31") and
                hasGuardPredicateNearby(scan_content, idx))
            {
                try pushAdvisory(violations, allocator, "b31", rel_path, idx, "guarded write discards affected-row count — a 0-row guard miss is invisible; use SaveOne() (!void, 0 rows -> NotFound) or assert rows_affected", .{});
            }
            // b32 — SQL by-id / UPDATE / DELETE on a tenant-bearing table without tenant column (#53).
            if (!config.disabled.contains("b32") and config.tenant_tables.len > 0) {
                const is_sql_file = (std.mem.startsWith(u8, file_name, "persistence") or std.mem.startsWith(u8, file_name, "service")) and std.mem.endsWith(u8, file_name, ".zig");
                if (is_sql_file) {
                    const win = try buildSqlWindow(allocator, scan_content, idx, &b32_win);
                    for (config.tenant_tables) |t| {
                        if (!containsIgnoreCase(win, t.name)) continue;
                        if (tenant_audit.isTenantTableUnscopedSql(win, t.name, t.tenant_col)) {
                            try pushViolation(violations, allocator, "b32", rel_path, idx, "unscoped SQL on tenant table '{s}' — add '{s}' predicate in WHERE (or // tenant: global <reason> / // audit: ignore b32 <reason>)", .{ t.name, t.tenant_col });
                            break;
                        }
                    }
                }
            }
            // b32 advisory — repo by-id write on a module model missing sql_tenant_column.
            if (!config.disabled.contains("b32") and config.model_missing_sql_tenant and tenant_audit.hasRepoByIdWrite(code_line)) {
                try pushAdvisory(violations, allocator, "b32", rel_path, idx, "repo by-id write on a model declaring tenant_id without sql_tenant_column — add `pub const sql_tenant_column` to enable compile-time *ForTenant enforcement (advisory)", .{});
            }
            // b33 — hardcoded default tenant 1 fallback on tenant resolution failure (#53).
            if (!config.disabled.contains("b33") and tenant_audit.isTenantDefaultOneFallback(scan_content, idx)) {
                try pushAdvisory(violations, allocator, "b33", rel_path, idx, "tenant resolution falls back to literal tenant 1 (cross-tenant default pollution) — propagate error or use auth/JWT tenant attr (warning, non-blocking)", .{});
            }
        }

        // b4 — @ptrCast on user_data. `auth_info` is a separate field now, so a
        // `user_data` cast is route-state access, not the old AuthInfo
        // side-channel — but spelling the cast by hand still means a raw
        // `orelse unreachable` at every call site. Point at `ctx.state(T)`.
        if (std.mem.indexOf(u8, code_line, "@ptrCast") != null and std.mem.indexOf(u8, code_line, "user_data") != null and !config.disabled.contains("b4")) {
            try pushViolation(violations, allocator, "b4", rel_path, idx, "@ptrCast on ctx.user_data — use ctx.state(T) for the route state; read identity via attrs (userId/tenantId/permissions)", .{});
        }

        // b5 — legacy response helpers.
        if (containsAny(code_line, &.{ "sendSuccess", "sendFail" }) and !config.disabled.contains("b5")) {
            try pushViolation(violations, allocator, "b5", rel_path, idx, "legacy sendSuccess/sendFail response helper — use ctx.json / http.respondErr", .{});
        }

        // b6 — banned imports.
        if (containsAny(trimmed, &.{ "zmodu.http_server", "zmodu.orm.Orm", "zmodu.PasswordEncoder" }) and !config.disabled.contains("b6")) {
            try pushViolation(violations, allocator, "b6", rel_path, idx, "banned import path — use canonical domain modules (http.zig/data.zig/security.zig)", .{});
        }

        // b7 — removed Zig 0.17 APIs.
        if (containsAny(code_line, &.{
            "std.Thread.Mutex",
            "std.Thread.sleep",
            "std.Thread.WaitGroup",
            "std.time.milliTimestamp",
            "std.time.microTimestamp",
            "std.fs.cwd",
            "std.hash.crc.Crc32Iscsi",
        }) and !config.disabled.contains("b7")) {
            try pushViolation(violations, allocator, "b7", rel_path, idx, "removed Zig 0.17 API — see AGENTS.md replacement table", .{});
        }

        // b9 — handler-level manual auth (Bearer parsing in api.zig).
        if (std.mem.eql(u8, file_name, "api.zig") and
            (containsAny(trimmed, &.{ "Authorization", "parseBearer", "bearer_" }) or
                (std.mem.indexOf(u8, trimmed, "bearer") != null and std.mem.indexOf(u8, trimmed, "token") != null)) and
            !config.disabled.contains("b9"))
        {
            try pushViolation(violations, allocator, "b9", rel_path, idx, "handler parses Authorization/Bearer manually — use jwtAuthFromCatalogWithPermissions middleware + attrs", .{});
        }

        // b10 — swallowed errors. Empty catches on `errdefer` cleanup,
        // transaction `rollback`, and `sendError` (best-effort response
        // write, e.g. SSE disconnect) are best-effort by nature — the
        // original error is what matters, the cleanup failure is secondary —
        // so they are idiomatic rather than swallowed errors and exempted.
        // A body that opens on the *next* line is resolved here as well.
        if (isEmptyCatch(code_line) and
            !containsAny(code_line, &.{ "errdefer", "rollback", "sendError" }) and
            !config.disabled.contains("b10"))
        {
            try pushViolation(violations, allocator, "b10", rel_path, idx, "empty catch block swallows errors — log and propagate (ZmoduError)", .{});
        }
        if (!config.disabled.contains("b10")) {
            const exempt = containsAny(code_line, &.{ "errdefer", "rollback", "sendError" });
            if (pending_catch_kw_line > 0) {
                switch (catchBodyKind(code_line)) {
                    .empty => try pushViolation(violations, allocator, "b10", rel_path, pending_catch_kw_line, "empty catch block swallows errors — log and propagate (ZmoduError)", .{}),
                    .open => pending_catch_brace_line = pending_catch_kw_line,
                    .other => {},
                }
                pending_catch_kw_line = 0;
            } else if (pending_catch_brace_line > 0) {
                if (std.mem.eql(u8, code_line, "}") or std.mem.eql(u8, code_line, "};") or std.mem.eql(u8, code_line, "},")) {
                    try pushViolation(violations, allocator, "b10", rel_path, pending_catch_brace_line, "empty catch block swallows errors — log and propagate (ZmoduError)", .{});
                }
                pending_catch_brace_line = 0;
            }
            if (!exempt) {
                switch (catchTailKind(code_line)) {
                    .keyword => pending_catch_kw_line = idx,
                    .open_brace => pending_catch_brace_line = idx,
                    .none => {},
                }
            }
        }

        // b12 — pure CRUD passthrough in service.zig: a list/get/create/
        // update/delete method whose whole body forwards to
        // `self.persistence.<sameName>(...)`. Prefer
        // `data.CrudService(Entity, Persistence)` (writes auto-publish
        // CrudEvent) or keep the service only when it adds real logic.
        if (layer_audit.isServiceLayerFile(file_name) and !config.disabled.contains("b12")) {
            if (pubFnName(trimmed)) |fn_name| {
                pending_fn = null;
                const crudish = isCrudName(fn_name);
                if (crudish) {
                    if (isSameLinePassthrough(code_line, fn_name)) {
                        try pushViolation(violations, allocator, "b12", rel_path, idx, "pure passthrough service method '{s}' — consider data.CrudService(Entity, Persistence) (writes auto-publish CrudEvent)", .{fn_name});
                    } else {
                        pending_fn = fn_name;
                        pending_fn_line = idx;
                    }
                }
            } else if (pending_fn) |fn_name| {
                if (idx - pending_fn_line <= 1 and isPurePassthrough(code_line, fn_name)) {
                    try pushViolation(violations, allocator, "b12", rel_path, pending_fn_line, "pure passthrough service method '{s}' — consider data.CrudService(Entity, Persistence) (writes auto-publish CrudEvent)", .{fn_name});
                }
                pending_fn = null;
            }
        }

        // b13 — bare entity response in api.zig: handler serializes a raw
        // model value straight through jsonStruct instead of a DTO
        // whitelist. Route responses through Extract.toDto/respondDto to
        // hide internal columns (secret/org_id/…).
        if (std.mem.eql(u8, file_name, "api.zig") and !config.disabled.contains("b13")) {
            if (bareJsonStructArg(code_line)) |payload| {
                try pushViolation(violations, allocator, "b13", rel_path, idx, "handler serializes raw value '{s}' — respond through a DTO (Extract.toDto/respondDto hides internal columns, or Extract.dupeDto for owned deep copy)", .{payload});
            }
        }

        // b35 — wide response literal fields (advisory): `.{ .list = rows }`
        // can still smuggle raw entities/row lists inside an envelope, which
        // b13 deliberately skips. Non-blocking warning, never in baseline.
        if (layer_audit.isApiLayerFile(file_name) and !config.disabled.contains("b35")) {
            if (layer_audit.jsonStructLiteralRawField(code_line)) |field_val| {
                try pushAdvisory(violations, allocator, "b35", rel_path, idx, "response literal field value '{s}' may expose a raw entity — map fields to an explicit DTO or use Extract.dupeDto (warning, non-blocking); // audit: ignore b35 <reason>", .{field_val});
            }
        }
        // b34 — explicit JWT route missing .permission (advisory, non-blocking, #60).
        if (jwt_no_perm) |ln_list| {
            for (ln_list) |ln| {
                if (ln == idx) {
                    try pushAdvisory(violations, allocator, "b34", rel_path, idx, "route has .auth = .jwt without explicit .permission — RBAC permissionGate may fall back to default policy; declare .permission or // audit: ignore b34 <reason> (warning, non-blocking)", .{});
                    break;
                }
            }
        }

        // b15 — hand-written column-index scan: `row.values[N]` / `fn scan(`.
        // Prefer typed `row.scan(allocator, Model)` (column-name mapping).
        if (std.mem.eql(u8, file_name, "persistence.zig") and !config.disabled.contains("b15")) {
            if (std.mem.indexOf(u8, code_line, "row.values[") != null or
                (std.mem.indexOf(u8, code_line, "fn scan(") != null and std.mem.indexOf(u8, code_line, "row.scan") == null))
            {
                try pushViolation(violations, allocator, "b15", rel_path, idx, "hand-written column-index scan — use typed row.scan(allocator, Model) (column-name mapping, immune to column reorder)", .{});
            }
        }
    }
    try flushMultiWrite(fn_open, fn_open_name, fn_open_line, fn_write_count, fn_tx_seen, rel_path, allocator, violations);
    try flushOwnedRow(qr_items.items, qr_free_lines.items, rel_path, allocator, violations);

    // Line-level exemptions: a source line ending with `// audit: ignore`
    // (all rules) or `// audit: ignore b13,b17` (specific rules) drops the
    // violations reported for that exact line — or `-- audit: ignore ...`
    // inside a `\\` multiline string line, where Zig `//` comments cannot go.
    // Only violations added by THIS call are considered (violations is shared
    // across lintFile calls; a later content must not re-judge earlier rows).
    var vi: usize = prior_count;
    while (vi < violations.items.len) {
        const v = &violations.items[vi];
        if (lineHasIgnore(content, v.line, v.rule)) {
            v.deinit(allocator);
            _ = violations.orderedRemove(vi);
        } else {
            vi += 1;
        }
    }
}

/// Zent transaction begin shapes (`zent_layer.beginTx`, `client.beginTxCtx`,
/// lease `beginTxCtx`) — separated from sqlx `.beginTx()` so b27/b28 hints and
/// exemptions never cross stacks. `code_line` already strips comments.
fn isZentBeginTxLine(code_line: []const u8) bool {
    return std.mem.indexOf(u8, code_line, "zent_layer") != null or
        std.mem.indexOf(u8, code_line, ".beginTxCtx(") != null;
}

fn lineWindowHasToken(
    content: []const u8,
    line_no: usize,
    before: usize,
    after: usize,
    comptime tokens: []const []const u8,
) bool {
    var it = std.mem.splitScalar(u8, stripUtf8Bom(content), '\n');
    var idx: usize = 1;
    const start = if (line_no > before) line_no - before else 1;
    while (it.next()) |l| : (idx += 1) {
        if (idx < start) continue;
        if (idx > line_no + after) break;
        const t = std.mem.trim(u8, l, " \t\r");
        if (t.len == 0 or std.mem.startsWith(u8, t, "//")) continue;
        inline for (tokens) |tok| {
            if (std.mem.indexOf(u8, l, tok) != null) return true;
        }
    }
    return false;
}

fn hasOrderByNearby(content: []const u8, line_no: usize) bool {
    return lineWindowHasToken(content, line_no, 30, 12, &.{ "OrderBy", "order_by", "orderBy" });
}

fn hasGuardPredicateNearby(content: []const u8, line_no: usize) bool {
    if (lineWindowHasToken(content, line_no, 12, 3, &.{ "GTE(", "LTE(" })) return true;
    // Non-PK EQ predicates (statusEQ, typeEQ) — exclude plain `idEQ(` lookup.
    var it = std.mem.splitScalar(u8, stripUtf8Bom(content), '\n');
    var idx: usize = 1;
    const start = if (line_no > 12) line_no - 12 else 1;
    while (it.next()) |l| : (idx += 1) {
        if (idx < start) continue;
        if (idx > line_no + 3) break;
        const t = std.mem.trim(u8, l, " \t\r");
        if (t.len == 0 or std.mem.startsWith(u8, t, "//")) continue;
        if (std.mem.indexOf(u8, l, "EQ(") != null and std.mem.indexOf(u8, l, "idEQ(") == null) return true;
    }
    return false;
}

/// Scan from the `beginTx` line (`line_no`, 1-based) forward for an `errdefer`
/// in the SAME block scope that contains `rollback` (single-line statement or
/// multi-line `{ ... }` block). Stops when leaving the enclosing block or upon
/// reaching a `commit` at the same/shallower depth — inner nested-block errdefers
/// do not protect an outer transaction (#54).
fn hasRollbackNearby(allocator: std.mem.Allocator, content: []const u8, line_no: usize, window: usize) !bool {
    var raw_lines = std.ArrayList([]const u8).empty;
    defer raw_lines.deinit(allocator);
    var split_it = std.mem.splitScalar(u8, stripUtf8Bom(content), '\n');
    while (split_it.next()) |l| try raw_lines.append(allocator, l);
    const lines = raw_lines.items;

    var buf1 = std.ArrayList(u8).empty;
    defer buf1.deinit(allocator);
    var buf2 = std.ArrayList(u8).empty;
    defer buf2.deinit(allocator);

    const max_idx = @min(lines.len, line_no + window);
    var depth: isize = 0;
    var base_depth: isize = 0;
    var k: usize = 0;
    while (k < max_idx) : (k += 1) {
        const code = try codeLineOnly(allocator, lines[k], &buf1);
        if (k + 1 < line_no) {
            depth += braceDelta(code);
            continue;
        }
        if (k + 1 == line_no) {
            base_depth = depth + braceDelta(code);
            continue;
        }
        const line_start_depth = depth;
        depth += braceDelta(code);
        if (line_start_depth < base_depth) break; // left enclosing fn/block
        if (line_start_depth <= base_depth and
            (std.mem.indexOf(u8, code, ".commit(") != null or std.mem.indexOf(u8, code, "commitTx(") != null))
        {
            break;
        }

        // Scan `errdefer` occurrences that open at the transaction's scope depth.
        var pos: usize = 0;
        var local_depth = line_start_depth;
        while (pos < code.len) {
            const c = code[pos];
            if (c == '{') {
                local_depth += 1;
                pos += 1;
                continue;
            }
            if (c == '}') {
                local_depth -= 1;
                pos += 1;
                continue;
            }
            if (local_depth == base_depth and std.mem.startsWith(u8, code[pos..], "errdefer") and
                (pos == 0 or !isWordChar(code[pos - 1])) and
                (pos + 8 >= code.len or !isWordChar(code[pos + 8])))
            {
                if (try errdeferStatementHasRollback(allocator, lines, k, max_idx, pos, &buf2)) return true;
            }
            pos += 1;
        }
    }
    return false;
}

fn codeLineOnly(allocator: std.mem.Allocator, raw: []const u8, buf: *std.ArrayList(u8)) ![]const u8 {
    const trimmed = std.mem.trim(u8, stripTrailingComment(raw), " \t\r");
    if (trimmed.len == 0 or std.mem.startsWith(u8, trimmed, "\\\\")) {
        buf.clearRetainingCapacity();
        return "";
    }
    return stripStringLiterals(allocator, trimmed, buf);
}

fn braceDelta(code: []const u8) isize {
    var d: isize = 0;
    for (code) |c| {
        if (c == '{') d += 1 else if (c == '}') d -= 1;
    }
    return d;
}

/// Read-only across `lines` starting at line index `k` (0-based) where `errdefer`
/// begins at byte `pos` of the code-only form of line `k`.
fn errdeferStatementHasRollback(
    allocator: std.mem.Allocator,
    lines: []const []const u8,
    k: usize,
    max_idx: usize,
    pos: usize,
    buf2: *std.ArrayList(u8),
) !bool {
    const first = try codeLineOnly(allocator, lines[k], buf2);
    if (pos > first.len) return false;
    const rest = first[pos..];
    const brace_pos = std.mem.indexOfScalar(u8, rest, '{');
    const semi_pos = std.mem.indexOfScalar(u8, rest, ';');

    // Single-line statement: `errdefer ...;` with no `{` before `;`.
    if (semi_pos != null and (brace_pos == null or semi_pos.? < brace_pos.?)) {
        return std.mem.indexOf(u8, rest[0 .. semi_pos.? + 1], "rollback") != null;
    }
    if (brace_pos == null) {
        if (std.mem.indexOf(u8, rest, "rollback") != null) return true;
        // Block `{` on a following line: find it first.
        var j = k + 1;
        while (j < max_idx and j < lines.len) : (j += 1) {
            const code_j = try codeLineOnly(allocator, lines[j], buf2);
            if (std.mem.indexOf(u8, code_j, "rollback") != null and std.mem.indexOfScalar(u8, code_j, '{') == null) return true;
            if (std.mem.indexOfScalar(u8, code_j, '{') != null) break;
            if (std.mem.indexOfScalar(u8, code_j, ';') != null) return false;
        }
        if (j >= max_idx or j >= lines.len) return false;
        return blockHasRollback(allocator, lines, j, max_idx, buf2);
    }
    return blockHasRollback(allocator, lines, k, max_idx, buf2);
}

fn blockHasRollback(allocator: std.mem.Allocator, lines: []const []const u8, start_j: usize, max_idx: usize, buf2: *std.ArrayList(u8)) !bool {
    var block_depth: isize = 0;
    var j = start_j;
    while (j < max_idx and j < lines.len) : (j += 1) {
        const code_j = try codeLineOnly(allocator, lines[j], buf2);
        if (std.mem.indexOf(u8, code_j, "rollback") != null) return true;
        block_depth += braceDelta(code_j);
        if (j == start_j and block_depth <= 0) return false;
        if (j > start_j and block_depth <= 0) return false;
    }
    return false;
}

/// Strip an optional UTF-8 BOM at the start of a source buffer.
fn stripUtf8Bom(s: []const u8) []const u8 {
    if (std.mem.startsWith(u8, s, "\xEF\xBB\xBF")) return s[3..];
    return s;
}

/// Return the byte offset of the first `//` comment outside string and char
/// literals on a single source line, or null if none exists. Multiline string
/// lines (`\\...`) have no line comments.
fn findLineComment(line: []const u8) ?usize {
    const lead = std.mem.trimStart(u8, line, " \t");
    if (std.mem.startsWith(u8, lead, "\\\\")) return null;
    var in_string = false;
    var in_char = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (in_string) {
            if (c == '\\' and i + 1 < line.len) {
                i += 1;
                continue;
            }
            if (c == '"') in_string = false;
            continue;
        }
        if (in_char) {
            if (c == '\\' and i + 1 < line.len) {
                i += 1;
                continue;
            }
            if (c == '\'') in_char = false;
            continue;
        }
        if (c == '"') {
            in_string = true;
            continue;
        }
        if (c == '\'') {
            in_char = true;
            continue;
        }
        if (c == '/' and i + 1 < line.len and line[i + 1] == '/') return i;
    }
    return null;
}

/// Return `line` with any trailing `//` comment outside string/char literals
/// removed. Returned slice always borrows directly from `line`.
fn stripTrailingComment(line: []const u8) []const u8 {
    const pos = findLineComment(line) orelse return line;
    return line[0..pos];
}

/// Empty the contents of `"..."` and `'...'` literals on `line` into `buf`
/// (leaving `""` / `''`), so code-only rules never false-positive on text
/// inside string or char literals.
fn stripStringLiterals(allocator: std.mem.Allocator, line: []const u8, buf: *std.ArrayList(u8)) ![]const u8 {
    buf.clearRetainingCapacity();
    var in_string = false;
    var in_char = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (in_string) {
            if (c == '\\' and i + 1 < line.len) {
                i += 1;
                continue;
            }
            if (c == '"') {
                in_string = false;
                try buf.append(allocator, '"');
            }
            continue;
        }
        if (in_char) {
            if (c == '\\' and i + 1 < line.len) {
                i += 1;
                continue;
            }
            if (c == '\'') {
                in_char = false;
                try buf.append(allocator, '\'');
            }
            continue;
        }
        if (c == '"') {
            in_string = true;
            try buf.append(allocator, '"');
            continue;
        }
        if (c == '\'') {
            in_char = true;
            try buf.append(allocator, '\'');
            continue;
        }
        try buf.append(allocator, c);
    }
    return buf.items;
}

/// True when the source `line_no` (1-based, in `content`) carries an
/// `// audit: ignore` comment covering `rule` — bare marker ignores all rules.
/// Zig multiline string lines (`\\...`) cannot hold a Zig `//` comment, so they
/// accept the SQL comment `-- audit: ignore` instead (only that exact marker;
/// ordinary `--` SQL comments never suppress a finding).
fn lineHasIgnore(content: []const u8, line_no: usize, rule: []const u8) bool {
    var it = std.mem.splitScalar(u8, stripUtf8Bom(content), '\n');
    var idx: usize = 1;
    while (it.next()) |l| : (idx += 1) {
        if (idx != line_no) continue;
        const multiline_str = std.mem.startsWith(u8, std.mem.trimStart(u8, l, " \t"), "\\\\");
        const marker = if (multiline_str) "-- audit: ignore" else "// audit: ignore";
        const comment = if (findLineComment(l)) |start| l[start..] else blk: {
            if (!multiline_str) return false;
            break :blk l;
        };
        const cpos = std.mem.indexOf(u8, comment, marker) orelse return false;
        const rest = std.mem.trim(u8, comment[cpos + marker.len ..], " \t\r");
        if (rest.len == 0) return true;
        var rit = std.mem.tokenizeAny(u8, rest, ", \t\r");
        while (rit.next()) |r| {
            if (std.mem.eql(u8, r, rule)) return true;
        }
        return false;
    }
    return false;
}

fn flushMultiWrite(
    fn_open: bool,
    fn_name: ?[]const u8,
    fn_line: usize,
    write_count: usize,
    tx_seen: bool,
    rel_path: []const u8,
    allocator: std.mem.Allocator,
    violations: *std.ArrayList(Violation),
) !void {
    if (fn_open and write_count >= 2 and !tx_seen) {
        try pushViolation(violations, allocator, "b16", rel_path, fn_line, "service method '{s}' performs {d} writes without a transaction — wrap in self.transact(...) / beginTx", .{ fn_name.?, write_count });
    }
}

/// b17 — one owned-string `queryRow*` allocation inside a service/persistence
/// fn. `name` is the variable it was bound to (`const p = …queryRow(…)`) when
/// there is one; `returned` records that ownership was delegated via `return`.
const QrItem = struct {
    line: usize,
    name: ?[]const u8,
    returned: bool,
};

/// Mark the QrItem at `index` as ownership-delegated. Idempotent: an alias
/// chain can re-report the same allocation.
fn markQrReturned(items: []QrItem, index: usize) void {
    if (index < items.len) items[index].returned = true;
}

/// b17 — flush one function's owned-string allocations.
///
/// Granularity is per allocation point, deliberately NOT per fn: an entry is
/// reported only when that specific `queryRow`/`queryRowPartial` result was
/// neither returned nor named as the argument of a `freeScanned(...)` call in
/// the same fn. One `freeScanned` therefore no longer suppresses every other
/// leak in the fn (the previous per-fn counter did exactly that).
///
/// Matching is by variable name with identifier boundaries, so
/// `freeScanned(allocator, model.Product, p)` releases the allocation bound to
/// `p` and nothing else.
fn flushOwnedRow(
    items: []const QrItem,
    free_lines: []const []const u8,
    rel_path: []const u8,
    allocator: std.mem.Allocator,
    violations: *std.ArrayList(Violation),
) !void {
    // Pass 1 — named allocations, matched against the `freeScanned` lines.
    var claimed_free: usize = 0;
    for (items) |item| {
        if (item.returned) continue;
        const name = item.name orelse continue;
        var freed = false;
        for (free_lines) |fl| {
            if (containsIdentifier(fl, name)) {
                freed = true;
                break;
            }
        }
        if (freed) {
            claimed_free += 1;
        } else {
            try pushViolation(violations, allocator, "b17", rel_path, item.line, "queryRow/queryRowPartial bound to '{s}' returns owned strings never freed here — call freeScanned(allocator, T, {s}) or use queryRowBorrowed (RAII arena, nothing to free)", .{ name, name });
        }
    }
    // Pass 2 — results with no variable to match (passed straight into another
    // call, discarded, or only a field of them escapes). Each one consumes a
    // `freeScanned` call that no named allocation claimed.
    var spare = free_lines.len -| claimed_free;
    for (items) |item| {
        if (item.returned or item.name != null) continue;
        if (spare > 0) {
            spare -= 1;
            continue;
        }
        try pushViolation(violations, allocator, "b17", rel_path, item.line, "queryRow/queryRowPartial returns owned strings never freed here — call freeScanned(allocator, T, row) or use queryRowBorrowed (RAII arena, nothing to free)", .{});
    }
}

/// True when `name` occurs in `haystack` as a whole identifier, so `p` is not
/// matched inside `Product` or `self`.
fn containsIdentifier(haystack: []const u8, name: []const u8) bool {
    if (name.len == 0) return false;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, from, name)) |pos| {
        const before_ok = pos == 0 or !isWordChar(haystack[pos - 1]);
        const after = pos + name.len;
        const after_ok = after >= haystack.len or !isWordChar(haystack[after]);
        if (before_ok and after_ok) return true;
        from = pos + 1;
    }
    return false;
}

/// Owned-string single-row query calls (the caller owns the returned string
/// fields). Excludes `queryRows*` (QueryResult arena contract) and
/// `queryRowBorrowed` (RAII, nothing to free).
fn isOwnedQueryRowCall(line: []const u8) bool {
    const needles = [_][]const u8{ ".queryRowOwned(", ".queryRowPartialOwned(", ".queryRowPartial(", ".queryRow(" };
    for (needles) |n| {
        if (std.mem.indexOf(u8, line, n) != null) return true;
    }
    return false;
}

/// True when the whole trimmed line delegates the owned result via `return`,
/// e.g. `return self.db.queryRow(...)` — ownership transfers to the caller.
fn isReturnOfOwnedQueryRow(trimmed: []const u8) bool {
    if (!std.mem.startsWith(u8, trimmed, "return ")) return false;
    return isOwnedQueryRowCall(trimmed);
}

/// True for `return x;` (whole value delegated, no trailing expression).
fn isReturnVar(trimmed: []const u8, name: []const u8) bool {
    if (!std.mem.startsWith(u8, trimmed, "return ")) return false;
    const rest = std.mem.trim(u8, trimmed["return ".len..], " \t");
    if (!std.mem.startsWith(u8, rest, name)) return false;
    const after = rest[name.len..];
    return after.len == 0 or (after.len == 1 and after[0] == ';');
}

/// Extract the variable name from `const x = …` (or `var x = …`). Returns
/// null when the line is not a simple const/var assignment.
fn constAssignedVar(line: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    const prefix_len: usize = if (std.mem.startsWith(u8, trimmed, "const "))
        "const ".len
    else if (std.mem.startsWith(u8, trimmed, "var "))
        "var ".len
    else
        return null;
    const rest = std.mem.trim(u8, trimmed[prefix_len..], " \t");
    const eq = std.mem.indexOf(u8, rest, " =") orelse return null;
    const name = std.mem.trim(u8, rest[0..eq], " \t");
    if (!isIdent(name)) return null;
    return name;
}

/// True when the inline anonymous struct passed to a query call has NO
/// `[]const u8` string fields — the only fields `freeScanned` ever frees.
/// `[]i64`, `[]u8`, scalars, etc. own nothing, so such rows cannot leak.
/// Heuristic: `[]const u8` (incl. `?[]const u8` / `[]const []const u8`) is the
/// exact string-slice spelling; anything else is not a freed string field.
/// Same-line bodies only; multi-line `struct {\n … \n}` is handled by the
/// `pending_qr_struct_*` state in the scanner.
fn isScalarInlineStruct(line: []const u8) bool {
    const start = std.mem.indexOf(u8, line, "struct {") orelse return false;
    const brace = start + "struct {".len - 1; // position of '{'
    const close = std.mem.indexOfScalarPos(u8, line, brace + 1, '}') orelse return false;
    const body = line[brace + 1 .. close];
    return std.mem.indexOf(u8, body, "[]const u8") == null;
}

/// Lines that continue a `const x = …queryRow(\n … ) catch …` expression so
/// the pending binding must not be cleared mid-statement.
fn isOwnedQueryContinuation(trimmed: []const u8) bool {
    if (trimmed.len == 0) return true;
    if (std.mem.startsWith(u8, trimmed, "catch")) return true;
    if (std.mem.startsWith(u8, trimmed, "switch")) return true;
    if (std.mem.startsWith(u8, trimmed, "else")) return true;
    if (std.mem.startsWith(u8, trimmed, "error.")) return true;
    if (trimmed[0] == ')' or trimmed[0] == '{' or trimmed[0] == '}' or trimmed[0] == '|') return true;
    if (trimmed[0] == '"' or trimmed[0] == '.' or trimmed[0] == '&') return true;
    return false;
}

/// Type name on a cross-line first-arg line: `model.Tenant,` / `Tenant,` /
/// `allocator,` (skipped — caller should look further; this helper only
/// extracts an identifier-shaped type).
fn typeNameFromArgLine(line: []const u8) ?[]const u8 {
    var trimmed = std.mem.trim(u8, line, " \t\r");
    if (std.mem.endsWith(u8, trimmed, ",")) trimmed = std.mem.trimEnd(u8, trimmed[0 .. trimmed.len - 1], " \t");
    if (std.mem.eql(u8, trimmed, "allocator") or std.mem.endsWith(u8, trimmed, ".allocator")) return null;
    if (std.mem.startsWith(u8, trimmed, "struct")) return null;
    const dot = std.mem.lastIndexOfScalar(u8, trimmed, '.') orelse {
        if (!isIdent(trimmed)) return null;
        return trimmed;
    };
    const name = trimmed[dot + 1 ..];
    if (!isIdent(name)) return null;
    return name;
}

/// Like `namedTypeHasNoString`, but for a bare type-arg line (no `.queryRow(`).
fn namedArgTypeHasNoString(line: []const u8, symbols: ?*const std.StringHashMap(bool)) bool {
    const symbols_ptr = symbols orelse return false;
    const type_name = typeNameFromArgLine(line) orelse return false;
    if (symbols_ptr.get(type_name)) |has_string| {
        return !has_string;
    }
    return false;
}

/// True when `name` is assigned whole inside a return assembly, e.g.
/// `.product = p,` / `= p }` — but not `.id = p.id` (field borrow) or
/// `= p[i]` (slice element).
fn isWholeVarAssign(line: []const u8, name: []const u8) bool {
    var search_from: usize = 0;
    while (std.mem.indexOfPos(u8, line, search_from, name)) |pos| {
        // preceding non-space char must be '='
        var i = pos;
        while (i > 0 and (line[i - 1] == ' ' or line[i - 1] == '\t')) i -= 1;
        if (i > 0 and line[i - 1] == '=') {
            const after = if (pos + name.len < line.len) line[pos + name.len] else ' ';
            switch (after) {
                ',', '}', ';', ' ', '\t' => return true,
                else => {},
            }
        }
        search_from = pos + name.len;
    }
    return false;
}

/// Extract the row-type argument of a queryRow* call: `model.Product` →
/// `Product`. Skips a leading allocator (`tx.queryRow(allocator, T, …)`).
/// Returns null for inline `struct { … }` args (handled by
/// `isScalarInlineStruct`) and non-identifier args.
fn queryRowTypeName(line: []const u8) ?[]const u8 {
    const needles = [_][]const u8{ ".queryRowOwned(", ".queryRowPartialOwned(", ".queryRowPartial(", ".queryRow(" };
    var arg_start: ?usize = null;
    for (needles) |n| {
        if (std.mem.indexOf(u8, line, n)) |pos| {
            arg_start = pos + n.len;
            break;
        }
    }
    const s = arg_start orelse return null;
    var after = line[s..];
    if (std.mem.startsWith(u8, after, "struct")) return null;
    // `Transaction.queryRow(allocator, T, …)` — first arg is not the type.
    if (std.mem.startsWith(u8, after, "allocator,") or std.mem.startsWith(u8, after, "allocator ,")) {
        const skip = std.mem.indexOfScalar(u8, after, ',') orelse return null;
        after = std.mem.trimStart(u8, after[skip + 1 ..], " \t");
        if (std.mem.startsWith(u8, after, "struct")) return null;
    } else if (std.mem.indexOf(u8, after, ".allocator,") != null or std.mem.indexOf(u8, after, ".allocator ,") != null) {
        // Only treat as allocator-first when the first comma-separated token
        // ends with `.allocator`.
        const comma0 = std.mem.indexOfScalar(u8, after, ',') orelse return null;
        const first = std.mem.trim(u8, after[0..comma0], " \t");
        if (std.mem.endsWith(u8, first, ".allocator")) {
            after = std.mem.trimStart(u8, after[comma0 + 1 ..], " \t");
            if (std.mem.startsWith(u8, after, "struct")) return null;
        }
    }
    const comma = std.mem.indexOfScalar(u8, after, ',') orelse return null;
    const arg = std.mem.trim(u8, after[0..comma], " \t");
    const dot = std.mem.lastIndexOfScalar(u8, arg, '.') orelse {
        if (!isIdent(arg)) return null;
        return arg;
    };
    const name = arg[dot + 1 ..];
    if (!isIdent(name)) return null;
    return name;
}

/// True when the queryRow* call's FIRST argument does not start/end on this
/// line (nothing after `queryRow(` before end-of-line, e.g. a trailing `(`),
/// so the type lands on the next line.
fn queryRowFirstArgOpen(line: []const u8) bool {
    const needles = [_][]const u8{ ".queryRowOwned(", ".queryRowPartialOwned(", ".queryRowPartial(", ".queryRow(" };
    for (needles) |n| {
        if (std.mem.indexOf(u8, line, n)) |pos| {
            const after = line[pos + n.len ..];
            return std.mem.indexOfScalar(u8, after, ',') == null;
        }
    }
    return false;
}

/// When the model symbol table knows the named type and it has no `[]const u8`
/// field, the row owns no strings and cannot leak. Unknown types are reported
/// (conservative).
fn namedTypeHasNoString(line: []const u8, symbols: ?*const std.StringHashMap(bool)) bool {
    const symbols_ptr = symbols orelse return false;
    const type_name = queryRowTypeName(line) orelse return false;
    if (symbols_ptr.get(type_name)) |has_string| {
        return !has_string;
    }
    return false;
}

/// Scan a module source file for `const NAME = struct { … }` declarations
/// (top-level, optionally `pub`) and record whether the struct body mentions
/// a `[]const u8` string field (the only field kind `freeScanned` frees).
/// Heuristic: body lines between the declaration line and the closing `};`.
/// Indented (`fn`-local) structs are ignored. Keys are duplicated into `out`
/// (caller frees on deinit); re-declarations overwrite without leaking.
fn collectModelStructs(allocator: std.mem.Allocator, content: []const u8, out: *std.StringHashMap(bool)) !void {
    var lines = std.mem.splitScalar(u8, stripUtf8Bom(content), '\n');
    var pending_name: ?[]const u8 = null;
    var has_string = false;
    while (lines.next()) |raw_line| {
        const line = stripTrailingComment(raw_line);
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0 or std.mem.startsWith(u8, trimmed, "\\\\")) continue;
        if (pending_name) |name| {
            if (std.mem.indexOf(u8, trimmed, "[]const u8") != null) has_string = true;
            if (std.mem.startsWith(u8, trimmed, "};")) {
                try putModelSymbol(allocator, out, name, has_string);
                pending_name = null;
            }
        } else if (std.mem.indexOf(u8, line, "const ") != null and
            std.mem.indexOf(u8, line, "= struct") != null)
        {
            const p = std.mem.indexOf(u8, line, "const ") orelse continue;
            const rest = std.mem.trim(u8, line[p + "const ".len ..], " \t");
            const eq = std.mem.indexOf(u8, rest, " = ") orelse continue;
            const name = rest[0..eq];
            if (!isIdent(name)) continue;
            pending_name = name;
            has_string = std.mem.indexOf(u8, line, "[]const u8") != null;
            // Single-line struct (`const X = struct { … };`) — finalize now;
            // the multi-line `};` terminator never appears on this line.
            if (std.mem.indexOf(u8, line, "};") != null) {
                try putModelSymbol(allocator, out, name, has_string);
                pending_name = null;
            }
        }
    }
}

fn putModelSymbol(allocator: std.mem.Allocator, out: *std.StringHashMap(bool), name: []const u8, has_string: bool) !void {
    if (out.getPtr(name)) |val| {
        val.* = has_string;
        return;
    }
    const new_key = try allocator.dupe(u8, name);
    errdefer allocator.free(new_key);
    try out.put(new_key, has_string);
}

/// True when the line executes SQL on the pool connection (not the tx
/// handle): client.exec / backend.exec / self.db.exec / self.client.exec,
/// excluding `tx.exec` / `execTx` variants.
fn isPoolExec(line: []const u8) bool {
    if (std.mem.indexOf(u8, line, ".exec(") == null) return false;
    if (std.mem.indexOf(u8, line, "tx.exec") != null) return false;
    return containsAny(line, &.{ "client.exec", "backend.exec", "self.db.exec", ".client.exec" });
}

/// A write-shaped call inside a service method (delegates to layer_audit).
/// Reads (list/get/query) and bare `tx.exec(` don't count — they don't need a
/// new transaction here.
fn isWriteCall(line: []const u8) bool {
    return layer_audit.isWriteCall(line);
}

fn isCrudName(name: []const u8) bool {
    return std.mem.eql(u8, name, "list") or
        std.mem.eql(u8, name, "get") or
        std.mem.eql(u8, name, "create") or
        std.mem.eql(u8, name, "update") or
        std.mem.eql(u8, name, "delete");
}

/// b25 — does this line hand a fresh allocation straight to a fallible
/// `append`/`put`? `try list.append(allocator, try allocator.dupe(u8, s))`:
/// the `append` failing strands the value the `dupe` just made (「分配后失败即丢」).
///
/// The `(` right after the verb is what keeps the consuming helpers out of
/// it — `appendEntry(` / `appendOwnedString(` / `putJsonField(` / `putOwned(`
/// are not spelled `append(` / `put(`. Line-shaped, and blind on the side of
/// silence: only the `allocator` / `alloc` / `self.allocator` spellings, only
/// single-line calls, and a `put(try dupe(k), try dupe(v))` (first argument
/// inline) is not seen. audit has no test-block state, so a `test "…"` body
/// in a module file that demonstrates the shape on purpose needs
/// `// audit: ignore b25` on that line.
fn inlineAllocIntoFallibleCall(line: []const u8) bool {
    const verbs = [_][]const u8{ ".append(", ".put(" };
    for (verbs) |verb| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, line, from, verb)) |at| {
            from = at + verb.len;
            const args = std.mem.trim(u8, line[from..], " \t");
            // First argument must be an allocator spelling …
            const comma = std.mem.indexOfScalar(u8, args, ',') orelse break;
            const first = std.mem.trim(u8, args[0..comma], " \t");
            if (!isAllocatorSpelling(first)) continue;
            // … and the second must begin `try <allocator>.<allocating call>(`.
            if (isAllocatingTryArg(std.mem.trim(u8, args[comma + 1 ..], " \t"))) return true;
        }
    }
    return false;
}

/// b25 — the three allocator spellings this rule knows.
fn isAllocatorSpelling(s: []const u8) bool {
    return std.mem.eql(u8, s, "allocator") or
        std.mem.eql(u8, s, "alloc") or
        std.mem.eql(u8, s, "self.allocator");
}

/// b25 — true for `try <allocator>.<allocating call>(…`: the inner call can
/// fail after it allocated, which is exactly the window in which the outer
/// `append`/`put` has not taken ownership yet.
fn isAllocatingTryArg(arg: []const u8) bool {
    if (!std.mem.startsWith(u8, arg, "try ")) return false;
    const rest = std.mem.trim(u8, arg["try ".len..], " \t");
    const names = [_][]const u8{ "self.allocator", "allocator", "alloc" };
    for (names) |name| {
        if (!std.mem.startsWith(u8, rest, name)) continue;
        const after = rest[name.len..];
        if (after.len == 0 or after[0] != '.') continue;
        const call = after[1..];
        // `print`/`printSentinel` are the 0.17 spelling of the allocPrint pair
        // (`Allocator.print`); the legacy names stay listed so un-migrated
        // downstream code is still caught.
        const allocating = [_][]const u8{ "allocPrintSentinel(", "allocPrint(", "printSentinel(", "print(", "alloc(", "dupeZ(", "dupe(" };
        for (allocating) |n| {
            if (std.mem.startsWith(u8, call, n)) return true;
        }
        return false;
    }
    return false;
}

/// b24 — does this line name a banned entropy source?
///
/// Every occurrence of `std.Io.random` that is NOT `std.Io.randomSecure` trips
/// the rule — scanning all positions preserves weak calls that appear before
/// `std.Io.randomSecure` on the same line, with no line-length limit.
fn weakEntropyCall(line: []const u8) bool {
    return hasWeakIoRandom(line) or
        std.mem.indexOf(u8, line, "std.crypto.random") != null or
        weakPrngSeed(line);
}

fn hasWeakIoRandom(line: []const u8) bool {
    const needle = "std.Io.random";
    const secure = "std.Io.randomSecure";
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, line, from, needle)) |at| {
        if (std.mem.startsWith(u8, line[at..], secure)) {
            from = at + secure.len;
            continue;
        }
        return true;
    }
    return false;
}

/// b24 — seeding a non-cryptographic PRNG.
///
/// `std.Random.DefaultPrng` is an alias for `Xoshiro256`, and
/// `Xoroshiro128` / `Pcg` / `Isaac64` / `Sfc64` / `RomuTrio` / `SplitMix64` are
/// the same class: a few outputs recover the state, and — the part that made
/// `src/web4/challenge.zig` replayable — the seed is whatever the *caller*
/// assembled, a clock plus a pointer in that case. `DefaultCsprng` (ChaCha) is
/// cryptographic but only as good as its 32-byte seed, and one line cannot tell
/// a pointer from entropy, so seeding it is reported too.
///
/// Types are matched unqualified (`DefaultPrng`, not `std.Random.DefaultPrng`)
/// so a line that names the type next to the seed call is caught even through
/// an alias written on that same line:
/// `const Rng = std.Random.Xoshiro256; var p = Rng.init(seed);`. The `.init(`
/// requirement keeps *holding* such a type (`rng: std.Random.DefaultPrng,`)
/// out of the rule — only seeding is a finding. Known gap, on the side of
/// silence: a seed spelled `Rng.init(seed)` with the alias declared on an
/// earlier line, and a `std.Random` that arrives from another function.
fn weakPrngSeed(line: []const u8) bool {
    if (std.mem.indexOf(u8, line, ".init(") == null) return false;
    const weak = [_][]const u8{
        "DefaultPrng", "DefaultCsprng", "Xoshiro256", "Xoroshiro128", "Pcg",
        "Isaac64",     "Sfc64",         "RomuTrio",   "SplitMix64",
    };
    return containsAny(line, &weak);
}

/// b26 — is the second argument of a `sendErrorResponse(` call on this line
/// the literal `0`? The parameter is `?i32`: `null` means "fall back to the
/// HTTP status" (exactly what `sendError` writes into the envelope), so a
/// literal 0 here is always the success-value-in-an-error-envelope bug, never
/// a considered choice.
///
/// The argument list is split at top-level commas (parentheses nesting is
/// tracked) and the segment after the first comma is compared to `0` —
/// `null`, non-zero literals and variables are the negative space and must
/// never match. Single-line calls only, in line with the other line-shaped
/// rules; the exemption marker is `// audit: ignore b26` on the same line.
fn zeroCodeErrorResponse(line: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, line, from, "sendErrorResponse(")) |at| {
        const args_start = at + "sendErrorResponse(".len;
        var depth: usize = 1;
        var arg_start = args_start;
        var arg_index: usize = 0;
        var i = args_start;
        var matched = false;
        while (i < line.len) : (i += 1) {
            const c = line[i];
            if (c == '(') {
                depth += 1;
            } else if (c == ')') {
                depth -= 1;
                if (depth == 0) {
                    // The closing paren ends the last argument.
                    if (arg_index == 1) {
                        const second = std.mem.trim(u8, line[arg_start..i], " \t");
                        if (std.mem.eql(u8, second, "0")) matched = true;
                    }
                    break;
                }
            } else if (c == ',' and depth == 1) {
                if (arg_index == 1) {
                    // This comma ends the second argument.
                    const second = std.mem.trim(u8, line[arg_start..i], " \t");
                    if (std.mem.eql(u8, second, "0")) matched = true;
                    break; // second argument judged; no need to scan further
                }
                arg_index += 1;
                arg_start = i + 1;
            }
        }
        if (matched) return true;
        from = if (i > at) i else args_start;
    }
    return false;
}

/// b23 — the LHS of a binding whose initializer is a call that mentions an
/// allocator or an arena: `const e = try self.crud.getOwned(allocator, …);`. Null for
/// anything else, including comparisons and non-`const`/`var` assignments.
///
/// Multi-line initializers and an allocator passed under a shorter name are
/// not seen. That is the intended direction of the error: this rule must never
/// fire on code that is correct.
fn allocatorProducedBinding(line: []const u8) ?[]const u8 {
    const eq = std.mem.indexOfScalar(u8, line, '=') orelse return null;
    if (eq + 1 < line.len and line[eq + 1] == '=') return null;
    if (eq > 0 and (line[eq - 1] == '!' or line[eq - 1] == '<' or line[eq - 1] == '>')) return null;

    const rhs = line[eq + 1 ..];
    if (std.mem.indexOfScalar(u8, rhs, '(') == null) return null;
    if (std.mem.indexOf(u8, rhs, "allocator") == null and
        std.mem.indexOf(u8, rhs, "arena") == null) return null;

    const lhs = std.mem.trim(u8, line[0..eq], " \t");
    const name = if (std.mem.startsWith(u8, lhs, "const "))
        std.mem.trim(u8, lhs["const ".len..], " \t")
    else if (std.mem.startsWith(u8, lhs, "var "))
        std.mem.trim(u8, lhs["var ".len..], " \t")
    else
        return null;

    if (name.len == 0) return null;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return null;
    }
    if (std.ascii.isDigit(name[0])) return null;
    return name;
}

/// b23 — the identifier handed to `deinitRow(` / `deinitRows(`, if the argument
/// is one (`&rows`, `self.rows`, `&e`).
fn deinitRowTarget(line: []const u8) ?[]const u8 {
    const needles = [_][]const u8{ "deinitRows(", "deinitRow(" };
    for (needles) |needle| {
        const at = std.mem.indexOf(u8, line, needle) orelse continue;
        const open = at + needle.len;
        const close = std.mem.indexOfScalarPos(u8, line, open, ')') orelse continue;
        var arg = std.mem.trim(u8, line[open..close], " \t&*");
        if (std.mem.lastIndexOfScalar(u8, arg, '.')) |dot| arg = arg[dot + 1 ..];
        if (arg.len == 0) continue;
        for (arg) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_') return null;
        }
        if (std.ascii.isDigit(arg[0])) return null;
        return arg;
    }
    return null;
}

/// Extract the declared function name from `pub fn NAME(`.
fn pubFnName(line: []const u8) ?[]const u8 {
    const p = std.mem.indexOf(u8, line, "pub fn ") orelse return null;
    const rest = std.mem.trim(u8, line[p + "pub fn ".len ..], " \t");
    const paren = std.mem.indexOfScalar(u8, rest, '(') orelse return null;
    const name = rest[0..paren];
    if (!isIdent(name)) return null;
    return name;
}

fn isIdent(s: []const u8) bool {
    if (s.len == 0) return false;
    if (!std.ascii.isAlphabetic(s[0]) and s[0] != '_') return false;
    for (s[1..]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

/// True when `line` is a single statement forwarding to
/// `self.persistence.<fn_name>(` (with `return` or `try` in the prefix).
fn isPurePassthrough(line: []const u8, fn_name: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len == 0 or std.mem.startsWith(u8, trimmed, "//")) return false;
    const needle = "self.persistence.";
    const pos = std.mem.indexOf(u8, trimmed, needle) orelse return false;
    if (!std.mem.endsWith(u8, trimmed, ";")) return false;
    const after = trimmed[pos + needle.len ..];
    if (!std.mem.startsWith(u8, after, fn_name)) return false;
    if (after.len <= fn_name.len or after[fn_name.len] != '(') return false;
    const before = trimmed[0..pos];
    return std.mem.indexOf(u8, before, "return") != null or std.mem.indexOf(u8, before, "try") != null;
}

/// Same-line variant: `pub fn list(...) !T { return self.persistence.list(...); }`.
fn isSameLinePassthrough(line: []const u8, fn_name: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (std.mem.indexOfScalar(u8, trimmed, '{') == null) return false;
    if (!std.mem.endsWith(u8, trimmed, "}")) return false;
    const body = std.mem.trimEnd(u8, trimmed[0 .. trimmed.len - 1], " \t");
    return isPurePassthrough(body, fn_name);
}

/// When a `ctx.jsonStruct(` call's payload is a bare identifier (not a struct
/// literal / field access / call), return that identifier for rule b13.
fn bareJsonStructArg(line: []const u8) ?[]const u8 {
    const p = std.mem.indexOf(u8, line, "ctx.jsonStruct(") orelse return null;
    const rest = line[p + "ctx.jsonStruct(".len ..];
    const comma = std.mem.indexOfScalar(u8, rest, ',') orelse return null;
    var payload = std.mem.trim(u8, rest[comma + 1 ..], " \t");
    // Strip the statement terminator / closing paren: `ctx.jsonStruct(200, e);`
    while (payload.len > 0 and (payload[payload.len - 1] == ')' or payload[payload.len - 1] == ';')) {
        payload = payload[0 .. payload.len - 1];
    }
    if (payload.len == 0) return null;
    if (payload[0] == '{' or payload[0] == '.' or payload[0] == '&' or
        payload[0] == '"' or payload[0] == '[' or payload[0] == '@') return null;
    for (payload) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return null;
    }
    return payload;
}

/// The banned pattern b10 looks for, spelled from two pieces so the linter's own
/// source does not match a tree-wide search for that pattern — a raw hit reads
/// as a violation, and `scripts/check-production.sh` scans this file. The b10
/// fixtures below build their sample source from it for the same reason.
const empty_catch_needle = "catch " ++ "{}";

fn isEmptyBraceBody(s: []const u8) bool {
    var body = std.mem.trim(u8, s, " \t");
    while (body.len > 0 and (body[body.len - 1] == ';' or body[body.len - 1] == ',')) {
        body = std.mem.trim(u8, body[0 .. body.len - 1], " \t");
    }
    if (body.len < 2 or body[0] != '{' or body[body.len - 1] != '}') return false;
    return std.mem.trim(u8, body[1 .. body.len - 1], " \t").len == 0;
}

fn isEmptyCatch(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, trimmed, from, "catch")) |c| {
        from = c + "catch".len;
        const before_ok = c == 0 or !isWordChar(trimmed[c - 1]);
        const after_idx = c + "catch".len;
        const after_ok = after_idx >= trimmed.len or !isWordChar(trimmed[after_idx]);
        if (!before_ok or !after_ok) continue;
        var after = std.mem.trim(u8, trimmed[after_idx..], " \t");
        if (after.len >= 2 and after[0] == '|') {
            const close = std.mem.indexOfScalarPos(u8, after, 1, '|') orelse continue;
            after = std.mem.trim(u8, after[close + 1 ..], " \t");
        }
        if (isEmptyBraceBody(after)) return true;
        // Also catch an empty block followed by another statement on the same line.
        if (after.len >= 2 and after[0] == '{') {
            if (std.mem.indexOfScalarPos(u8, after, 1, '}')) |close_brace| {
                if (std.mem.trim(u8, after[1..close_brace], " \t").len == 0) return true;
            }
        }
    }
    return false;
}

/// What trails the LAST `catch` on a line.
const CatchTail = enum { none, keyword, open_brace };

/// Classify the text after the last `catch` on `trimmed`:
///   * `keyword`    — `catch` / `catch |e|` with the body on a later line;
///   * `open_brace` — `catch {` with nothing after the brace;
///   * `none`       — a complete body (handled by `isEmptyCatch`) or no catch.
/// This is what makes the multi-line shapes
/// `foo() catch {\n};` and `foo() catch\n{};` visible.
fn catchTailKind(trimmed: []const u8) CatchTail {
    var pos: ?usize = null;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, trimmed, from, "catch")) |c| {
        from = c + "catch".len;
        const before_ok = c == 0 or !isWordChar(trimmed[c - 1]);
        const after_idx = c + "catch".len;
        const after_ok = after_idx >= trimmed.len or !isWordChar(trimmed[after_idx]);
        if (before_ok and after_ok) pos = c;
    }
    const p = pos orelse return .none;
    var body = std.mem.trim(u8, trimmed[p + "catch".len ..], " \t");
    if (body.len == 0) return .keyword;
    if (body[0] == '|') {
        const close = std.mem.indexOfScalarPos(u8, body, 1, '|') orelse return .none;
        body = std.mem.trim(u8, body[close + 1 ..], " \t");
        if (body.len == 0) return .keyword;
    }
    if (body.len == 1 and body[0] == '{') return .open_brace;
    return .none;
}

/// Meaning of a line that should carry the body of a pending `catch`.
const CatchBody = enum { other, empty, open };

fn catchBodyKind(trimmed: []const u8) CatchBody {
    if (std.mem.eql(u8, trimmed, "{")) return .open;
    // A trailing `;` (statement position) or `,` (switch arm / initializer list)
    // is punctuation, not body — without this, a call followed by an empty
    // catch body read as "other" and slipped past the empty-catch check entirely.
    if (isEmptyBraceBody(trimmed)) return .empty;
    return .other;
}

fn lintCrossModuleImports(
    allocator: std.mem.Allocator,
    rel_path: []const u8,
    content: []const u8,
    violations: *std.ArrayList(Violation),
) !void {
    var pos: usize = 0;
    while (modulith.nextImportLiteral(content, &pos)) |hit| {
        if (!crossModulePrivateTarget(rel_path, hit.path)) continue;
        const line = 1 + std.mem.count(u8, content[0..hit.at], "\n");
        try pushViolation(violations, allocator, "b8", rel_path, line, "cross-module import must use the public surface (service.zig, api.zig, model.zig, events.zig)", .{});
    }
}

/// Cross-module import of a file outside the default public surface.
/// Matches both `../../modules/order/persistence.zig` and `../order/persistence.zig`.
/// Shared files such as `../../business/enums.zig` stay outside module roots.
fn crossModulePrivateTarget(rel_path: []const u8, target: []const u8) bool {
    if (!std.mem.endsWith(u8, target, ".zig")) return false;
    const base = std.fs.path.basename(target);
    if (std.mem.eql(u8, base, "service.zig") or std.mem.eql(u8, base, "api.zig") or
        std.mem.eql(u8, base, "model.zig") or std.mem.eql(u8, base, "events.zig")) return false;

    var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
    const resolved = resolveAuditImport(rel_path, target, &resolved_buf) orelse return false;
    const from_root = auditModuleRoot(rel_path) orelse return false;
    const dest_root = auditModuleRoot(resolved) orelse return false;
    return !std.mem.eql(u8, from_root, dest_root);
}

fn auditModuleRoot(path: []const u8) ?[]const u8 {
    const prefixes = [_][]const u8{ "src/modules/", "src/apps/" };
    for (prefixes) |prefix| {
        if (!std.mem.startsWith(u8, path, prefix)) continue;
        const rest = path[prefix.len..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
        if (slash == 0) return null;
        return path[0 .. prefix.len + slash];
    }
    return null;
}

fn resolveAuditImport(from_file: []const u8, target: []const u8, buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    if (target.len == 0 or target[0] == '/') return null;
    const from_dir = std.fs.path.dirname(from_file) orelse return null;
    var parts: [64][]const u8 = undefined;
    var n: usize = 0;
    var dir_it = std.mem.splitScalar(u8, from_dir, '/');
    while (dir_it.next()) |part| {
        if (part.len == 0) continue;
        if (n >= parts.len) return null;
        parts[n] = part;
        n += 1;
    }
    var tar_it = std.mem.splitScalar(u8, target, '/');
    while (tar_it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (n == 0) return null;
            n -= 1;
            continue;
        }
        if (n >= parts.len) return null;
        parts[n] = part;
        n += 1;
    }
    var len: usize = 0;
    for (parts[0..n], 0..) |part, i| {
        if (i > 0) {
            if (len >= buf.len) return null;
            buf[len] = '/';
            len += 1;
        }
        if (len + part.len > buf.len) return null;
        @memcpy(buf[len .. len + part.len], part);
        len += part.len;
    }
    return buf[0..len];
}

fn containsAny(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |n| {
        if (std.mem.indexOf(u8, haystack, n) != null) return true;
    }
    return false;
}

/// SQL statement openers. `WITH` (CTE), `PRAGMA` and `TRUNCATE` were missing, so
/// those statements were never checked for injected literals.
const sql_keywords = [_][]const u8{ "SELECT", "INSERT", "UPDATE", "DELETE", "CREATE", "ALTER", "WITH", "PRAGMA", "TRUNCATE" };

/// Case-insensitive keyword match with identifier boundaries, so
/// `withContext(...)` / `createTable(...)` are not read as SQL.
fn containsSqlKeyword(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (!containsIgnoreCase(haystack[i .. i + needle.len], needle)) continue;
        const before_ok = i == 0 or !isWordChar(haystack[i - 1]);
        const after = i + needle.len;
        const after_ok = after >= haystack.len or !isWordChar(haystack[after]);
        if (before_ok and after_ok) return true;
    }
    return false;
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// True only when `code_line` contains the exact discard statement `_ = <name>;`.
/// The old substring heuristic also matched `_ = logFailure(..., err);` and even
/// unrelated names containing `err` (e.g. `error_count`), producing false b11
/// findings on catch blocks that did use the error.
fn discardsCatchCapture(code_line: []const u8, name: []const u8) bool {
    if (name.len == 0) return false;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, code_line, from, "_")) |pos| {
        from = pos + 1;
        if (pos > 0 and isWordChar(code_line[pos - 1])) continue;
        var j = pos + 1;
        while (j < code_line.len and (code_line[j] == ' ' or code_line[j] == '\t')) j += 1;
        if (j >= code_line.len or code_line[j] != '=') continue;
        // Reject `==`, `=>`, and any other operator starting with `=`.
        if (j + 1 < code_line.len and code_line[j + 1] == '=') continue;
        j += 1;
        while (j < code_line.len and (code_line[j] == ' ' or code_line[j] == '\t')) j += 1;
        const start = j;
        while (j < code_line.len and isWordChar(code_line[j])) j += 1;
        if (!std.mem.eql(u8, code_line[start..j], name)) continue;
        while (j < code_line.len and (code_line[j] == ' ' or code_line[j] == '\t')) j += 1;
        if (j == code_line.len or code_line[j] == ';') return true;
    }
    return false;
}

fn looksLikeSql(line: []const u8) bool {
    for (sql_keywords) |kw| {
        if (containsSqlKeyword(line, kw)) return true;
    }
    return false;
}

/// True when the line contains a **non-empty** string literal (`'…'` with
/// content). Empty `''` — used for aliases/defaults like `'' as spec_sku_id`
/// — is not an injection vector, so it doesn't trigger b3.
fn hasNonEmptyStringLiteral(line: []const u8) bool {
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] != '\'') continue;
        // `''` = empty literal (or an escaped quote inside one); either way
        // the first quote has no content after it.
        if (i + 1 < line.len and line[i + 1] == '\'') {
            i += 1;
            continue;
        }
        return true;
    }
    return false;
}

/// b3 false-positive guard: true when every non-empty string literal on the
/// line is the right-hand side of a comparison (`status = 'active'`,
/// `kind != 'x'`) and nothing is interpolated (`{s}` / `{d}`) or concatenated
/// (`++`). Such a literal is fixed statement text — no caller input can reach
/// it — so `SELECT … WHERE status = 'active'` is not an injection.
fn onlyConstantStringComparisons(line: []const u8) bool {
    if (containsAny(line, &.{ "{s}", "{d}", "{any}", "{f}", "++" })) return false;
    var seen = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] != '\'') continue;
        // `''` — empty literal (alias/default), not a value.
        if (i + 1 < line.len and line[i + 1] == '\'') {
            i += 1;
            continue;
        }
        const close = std.mem.indexOfScalarPos(u8, line, i + 1, '\'') orelse return false;
        // Must sit right after a comparison operator (`=`/`==`/`!=`/`<=`/`>=`).
        var j = i;
        while (j > 0 and (line[j - 1] == ' ' or line[j - 1] == '\t')) j -= 1;
        if (j == 0 or line[j - 1] != '=') return false;
        if (j >= 2 and line[j - 2] == '+') return false; // `+= '…'`
        // Must be a complete literal, not a fragment of a concatenation.
        if (close + 1 < line.len and (line[close + 1] == '+' or line[close + 1] == '\'')) return false;
        seen = true;
        i = close;
    }
    return seen;
}

/// b3 literal guard: RHS comparisons (`status = 'active'`) are always exempt;
/// when `allow_format_literals` is true, fixed literal arguments in known PG
/// format/metadata functions (`to_char(expr, 'fmt')`, `to_date`, `to_timestamp`,
/// `string_agg`, `date_trunc`, `to_regclass`, `extract(part from ...)`) are also
/// exempt. Interpolation (`{s}`) or Zig concatenation (`++`) always fails (#54).
fn onlySafeSqlLiterals(line: []const u8, allow_format_literals: bool) bool {
    if (onlyConstantStringComparisons(line)) return true;
    if (containsAny(line, &.{ "{s}", "{d}", "{any}", "{f}", "++" })) return false;
    var seen = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] != '\'') continue;
        if (i + 1 < line.len and line[i + 1] == '\'') {
            i += 1;
            continue;
        }
        var close = i + 1;
        while (close < line.len and line[close] != '\'') : (close += 1) {}
        // Skip escaped `''` pairs inside a SQL literal.
        while (close + 1 < line.len and line[close] == '\'' and line[close + 1] == '\'') {
            close += 2;
            while (close < line.len and line[close] != '\'') : (close += 1) {}
        }
        if (close >= line.len) return false;

        // (a) comparison RHS?
        var j = i;
        while (j > 0 and (line[j - 1] == ' ' or line[j - 1] == '\t')) j -= 1;
        var is_cmp = false;
        if (j > 0 and line[j - 1] == '=') {
            if (j < 2 or line[j - 2] != '+') is_cmp = true;
        }
        if (is_cmp and close + 1 < line.len and (line[close + 1] == '+' or line[close + 1] == '\'')) is_cmp = false;

        // (b) known format function argument?
        const is_fmt = allow_format_literals and isSafeFormatFunctionArg(line, i, close + 1);
        if (!is_cmp and !is_fmt) return false;
        seen = true;
        i = close;
    }
    return seen;
}

fn isSafeFormatFunctionArg(line: []const u8, lit_start: usize, lit_end: usize) bool {
    const Frame = struct { name_start: usize, name_end: usize, arg_idx: usize, arg_start: usize };
    var stack: [64]Frame = undefined;
    var sp: usize = 0;
    var i: usize = 0;
    while (i < lit_start) : (i += 1) {
        if (line[i] == '\'') {
            // Skip SQL literal already scanned (escaped `''` inside).
            i += 1;
            while (i < lit_start and line[i] != '\'') : (i += 1) {}
            continue;
        }
        if (line[i] == '(') {
            if (sp >= stack.len) return false;
            var e = i;
            while (e > 0 and (line[e - 1] == ' ' or line[e - 1] == '\t')) e -= 1;
            var s_idx = e;
            while (s_idx > 0 and (std.ascii.isAlphabetic(line[s_idx - 1]) or std.ascii.isDigit(line[s_idx - 1]) or line[s_idx - 1] == '_')) s_idx -= 1;
            stack[sp] = .{ .name_start = s_idx, .name_end = e, .arg_idx = 0, .arg_start = i + 1 };
            sp += 1;
        } else if (line[i] == ',') {
            if (sp > 0) {
                stack[sp - 1].arg_idx += 1;
                stack[sp - 1].arg_start = i + 1;
            }
        } else if (line[i] == ')') {
            if (sp > 0) sp -= 1;
        }
    }
    if (sp == 0) return false;
    const top = stack[sp - 1];
    const fname = line[top.name_start..top.name_end];

    // Literal must be the whole argument (only whitespace before it in arg).
    if (std.mem.trim(u8, line[top.arg_start..lit_start], " \t").len != 0) return false;

    var after = lit_end;
    while (after < line.len and (line[after] == ' ' or line[after] == '\t')) after += 1;

    if (std.ascii.eqlIgnoreCase(fname, "extract")) {
        return top.arg_idx == 0 and after + 4 <= line.len and
            std.ascii.eqlIgnoreCase(line[after .. after + 4], "from") and
            (after + 4 == line.len or line[after + 4] == ' ' or line[after + 4] == '(');
    }

    // For comma-separated args the literal must be immediately followed by `,` or `)`.
    if (after >= line.len or (line[after] != ',' and line[after] != ')')) return false;

    if (std.ascii.eqlIgnoreCase(fname, "to_char")) return top.arg_idx == 1;
    if (std.ascii.eqlIgnoreCase(fname, "to_timestamp")) return top.arg_idx == 1;
    if (std.ascii.eqlIgnoreCase(fname, "to_date")) return top.arg_idx == 1;
    if (std.ascii.eqlIgnoreCase(fname, "string_agg")) return top.arg_idx == 1;
    if (std.ascii.eqlIgnoreCase(fname, "date_trunc")) return top.arg_idx == 0;
    if (std.ascii.eqlIgnoreCase(fname, "to_regclass")) return top.arg_idx == 0;
    return false;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn pushViolation(
    violations: *std.ArrayList(Violation),
    allocator: std.mem.Allocator,
    rule: []const u8,
    file: []const u8,
    line: usize,
    comptime fmt: []const u8,
    args: anytype,
) !void {
    const owned_file = try allocator.dupe(u8, file);
    errdefer allocator.free(owned_file);
    const owned_msg = try allocator.print(fmt, args);
    errdefer allocator.free(owned_msg);
    try violations.append(allocator, .{
        .rule = rule,
        .file = owned_file,
        .line = line,
        .message = owned_msg,
    });
}

/// Advisory findings print and serialize with `severity: "warning"` but never
/// enter the baseline or block `zmodu ci`. `// audit: ignore` still suppresses
/// them at the source line. Use for heuristic AI lint rules (b30, b31).
fn pushAdvisory(
    violations: *std.ArrayList(Violation),
    allocator: std.mem.Allocator,
    rule: []const u8,
    file: []const u8,
    line: usize,
    comptime fmt: []const u8,
    args: anytype,
) !void {
    const owned_file = try allocator.dupe(u8, file);
    errdefer allocator.free(owned_file);
    const owned_msg = try allocator.print(fmt, args);
    errdefer allocator.free(owned_msg);
    try violations.append(allocator, .{
        .rule = rule,
        .file = owned_file,
        .line = line,
        .message = owned_msg,
        .severity = .warning,
    });
}

/// Shallow borrowed view of blocking findings only — used for baseline
/// read/write/compare so advisory warnings never affect `pass`.
fn blockingSlice(allocator: std.mem.Allocator, items: []const Violation) ![]Violation {
    var out = std.ArrayList(Violation).empty;
    errdefer out.deinit(allocator);
    for (items) |v| {
        if (v.severity == .blocking) try out.append(allocator, v);
    }
    return out.toOwnedSlice(allocator);
}

// ==== §4  Baseline ====

const BaselineResult = struct {
    added: usize,
    suppressed: usize,
    removed: usize,
};

const BaseEntry = struct {
    rule: []const u8,
    file: []const u8,
    line: usize,
    digest: ?[32]u8,
};

const Evaluation = struct {
    result: BaselineResult,
    is_new: []bool,
    allocator: std.mem.Allocator,

    fn deinit(self: *Evaluation) void {
        self.allocator.free(self.is_new);
        self.is_new = &.{};
    }
};

fn projectDirFromBaseline(baseline_path: []const u8) []const u8 {
    const d = std.fs.path.dirname(baseline_path) orelse ".";
    if (std.mem.eql(u8, std.fs.path.basename(d), ".zmodu")) return std.fs.path.dirname(d) orelse ".";
    return d;
}

fn fileInFilter(file: []const u8, filters: []const []const u8) bool {
    if (filters.len == 0) return true;
    for (filters) |raw_f| {
        var f = std.mem.trim(u8, raw_f, " \t");
        while (std.mem.startsWith(u8, f, "./")) f = f[2..];
        f = std.mem.trimEnd(u8, f, "/");
        if (f.len == 0) continue;
        if (std.mem.eql(u8, file, f)) return true;
        if (file.len > f.len and std.mem.endsWith(u8, file, f) and file[file.len - f.len - 1] == '/') return true;
        // Directory prefix: `--files src/modules/shop` lints that subtree.
        if (file.len > f.len and std.mem.startsWith(u8, file, f) and file[f.len] == '/') return true;
    }
    return false;
}

fn hexDigestBytes(hex: []const u8) ?[32]u8 {
    if (hex.len != 64) return null;
    var out: [32]u8 = undefined;
    for (0..32) |i| {
        out[i] = std.fmt.parseInt(u8, hex[i * 2 .. i * 2 + 2], 16) catch return null;
    }
    return out;
}

/// Content fingerprint independent of line numbers: normalized source line +
/// nearest enclosing `fn ...(` prefix + rule. Two duplicate lines inside the
/// same function still match 1-to-1 (greedy), never duplicating suppression.
fn violationDigest(io: Io, allocator: std.mem.Allocator, project_dir: []const u8, v: Violation) !?[32]u8 {
    const path = try std.fs.path.join(allocator, &.{ project_dir, v.file });
    defer allocator.free(path);
    const content = Dir.cwd().readFileAlloc(io, path, allocator, Io.Limit.limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer allocator.free(content);

    var it = std.mem.splitScalar(u8, content, '\n');
    var cur: usize = 0;
    var target: []const u8 = "";
    var fn_sig: []const u8 = "<top-level>";
    while (it.next()) |line| {
        cur += 1;
        const t = std.mem.trim(u8, line, " \t\r");
        if (std.mem.indexOf(u8, t, "fn ") != null and t.len > 3) {
            const end = std.mem.indexOfScalar(u8, t, '(') orelse t.len;
            fn_sig = t[0..end];
        }
        if (cur == v.line) target = t;
    }
    if (target.len == 0) return null;
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(v.rule);
    h.update(&[_]u8{0});
    h.update(target);
    h.update(&[_]u8{0});
    h.update(fn_sig);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

fn evaluateBaseline(
    io: Io,
    allocator: std.mem.Allocator,
    baseline_path: []const u8,
    project_dir: []const u8,
    violations: []const Violation,
    filters: []const []const u8,
) !Evaluation {
    const is_new = try allocator.alloc(bool, violations.len);
    errdefer allocator.free(is_new);
    @memset(is_new, true);

    var entries = std.ArrayList(BaseEntry).empty;
    defer entries.deinit(allocator);
    const content = Dir.cwd().readFileAlloc(io, baseline_path, allocator, Io.Limit.limited(16 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (content) |c| allocator.free(c);
    var parsed: ?std.json.Parsed(std.json.Value) = null;
    defer if (parsed) |p| p.deinit();
    if (content) |c| {
        parsed = try std.json.parseFromSlice(std.json.Value, allocator, c, .{});
    }

    if (parsed) |p| {
        if (p.value == .object) {
            if (p.value.object.get("items")) |items| {
                if (items == .array) {
                    for (items.array.items) |item| {
                        if (item != .object) continue;
                        const r = item.object.get("rule") orelse continue;
                        const f = item.object.get("file") orelse continue;
                        const ln = item.object.get("line") orelse continue;
                        if (r != .string or f != .string or ln != .integer) continue;
                        const ln_u = std.math.cast(usize, ln.integer) orelse continue;
                        var digest: ?[32]u8 = null;
                        if (item.object.get("hash")) |hv| {
                            if (hv == .string) digest = hexDigestBytes(hv.string);
                        }
                        try entries.append(allocator, .{ .rule = r.string, .file = f.string, .line = ln_u, .digest = digest });
                    }
                }
            }
        }
    }

    const used = try allocator.alloc(bool, entries.items.len);
    defer allocator.free(used);
    @memset(used, false);

    // Pass 1: exact (rule, file, line) match (backwards-compatible with old
    // baseline files that have no "hash" field).
    for (violations, 0..) |v, vi| {
        if (!fileInFilter(v.file, filters)) {
            is_new[vi] = false;
            continue;
        }
        for (entries.items, 0..) |entry, bi| {
            if (used[bi]) continue;
            if (entry.line == v.line and std.mem.eql(u8, entry.rule, v.rule) and std.mem.eql(u8, entry.file, v.file)) {
                used[bi] = true;
                is_new[vi] = false;
                break;
            }
        }
    }

    // Pass 2: content fingerprint match for remaining unmatched items.
    for (violations, 0..) |v, vi| {
        if (!is_new[vi]) continue;
        const d = (try violationDigest(io, allocator, project_dir, v)) orelse continue;
        var best: ?usize = null;
        var best_dist: usize = std.math.maxInt(usize);
        for (entries.items, 0..) |entry, bi| {
            if (used[bi]) continue;
            const ed = entry.digest orelse continue;
            if (!std.mem.eql(u8, &ed, &d)) continue;
            if (!std.mem.eql(u8, entry.file, v.file) or !std.mem.eql(u8, entry.rule, v.rule)) continue;
            const dist = if (entry.line > v.line) entry.line - v.line else v.line - entry.line;
            if (dist < best_dist) {
                best_dist = dist;
                best = bi;
            }
        }
        if (best) |bi| {
            used[bi] = true;
            is_new[vi] = false;
        }
    }

    var added: usize = 0;
    var suppressed: usize = 0;
    for (violations, 0..) |_, vi| {
        if (!fileInFilter(violations[vi].file, filters)) continue;
        if (is_new[vi]) added += 1 else suppressed += 1;
    }
    var removed: usize = 0;
    for (entries.items, 0..) |entry, bi| {
        if (used[bi]) continue;
        if (!fileInFilter(entry.file, filters)) continue;
        removed += 1;
    }
    return .{ .result = .{ .added = added, .suppressed = suppressed, .removed = removed }, .is_new = is_new, .allocator = allocator };
}

fn compareBaseline(
    io: Io,
    allocator: std.mem.Allocator,
    baseline_path: []const u8,
    violations: []const Violation,
) !BaselineResult {
    var ev = try evaluateBaseline(io, allocator, baseline_path, projectDirFromBaseline(baseline_path), violations, &.{});
    defer ev.deinit();
    return ev.result;
}

fn appendBaselineItemJson(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, io: Io, project_dir: []const u8, v: Violation) !void {
    try buf.appendSlice(allocator, "{\"rule\":");
    try appendJsonEscaped(buf, allocator, v.rule);
    try buf.appendSlice(allocator, ",\"file\":");
    try appendJsonEscaped(buf, allocator, v.file);
    try appendPrint(buf, allocator, ",\"line\":{d}", .{v.line});
    if (try violationDigest(io, allocator, project_dir, v)) |d| {
        const hex = std.fmt.bytesToHex(d, .lower);
        try buf.appendSlice(allocator, ",\"hash\":\"");
        try buf.appendSlice(allocator, &hex);
        try buf.append(allocator, '"');
    }
    try buf.append(allocator, '}');
}

fn writeBaselineScoped(
    io: Io,
    allocator: std.mem.Allocator,
    baseline_path: []const u8,
    project_dir: []const u8,
    violations: []const Violation,
    filters: []const []const u8,
) !void {
    const parent = std.fs.path.dirname(baseline_path) orelse ".";
    Dir.cwd().createDirPath(io, parent) catch |err| {
        std.log.debug("[audit] baseline parent dir '{s}' not created ({s})", .{ parent, @errorName(err) });
    };

    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"items\":[");

    var first = true;
    // Partial --files update: keep baseline entries for files NOT being linted
    // so scanning one module never wipes another module's baseline (#51).
    if (filters.len > 0) {
        if (Dir.cwd().readFileAlloc(io, baseline_path, allocator, Io.Limit.limited(16 * 1024 * 1024))) |old_content| {
            defer allocator.free(old_content);
            if (std.json.parseFromSlice(std.json.Value, allocator, old_content, .{})) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) {
                    if (parsed.value.object.get("items")) |items| {
                        if (items == .array) {
                            for (items.array.items) |item| {
                                if (item != .object) continue;
                                const f = item.object.get("file") orelse continue;
                                if (f != .string or fileInFilter(f.string, filters)) continue;
                                if (!first) try buf.append(allocator, ',');
                                first = false;
                                const s = try std.json.Stringify.valueAlloc(allocator, item, .{});
                                defer allocator.free(s);
                                try buf.appendSlice(allocator, s);
                            }
                        }
                    }
                }
            } else |_| {}
        } else |_| {}
    }

    var written: usize = 0;
    for (violations) |v| {
        if (!fileInFilter(v.file, filters)) continue;
        if (!first) try buf.append(allocator, ',');
        first = false;
        try appendBaselineItemJson(&buf, allocator, io, project_dir, v);
        written += 1;
    }
    try buf.appendSlice(allocator, "]}\n");

    const file = try Dir.cwd().createFile(io, baseline_path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, buf.items);
    std.log.info("audit: baseline updated: {d} violations -> {s}", .{ written, baseline_path });
}

fn writeBaseline(
    io: Io,
    allocator: std.mem.Allocator,
    baseline_path: []const u8,
    violations: []const Violation,
) !void {
    try writeBaselineScoped(io, allocator, baseline_path, projectDirFromBaseline(baseline_path), violations, &.{});
}

// ==== §5  Output (text / JSON / exit codes) ====

fn writeSanitizedText(w: anytype, s: []const u8) !void {
    const hex_digits = "0123456789abcdef";
    for (s) |c| {
        if (c < 0x20 or c == 0x7f) {
            const esc = [4]u8{ '\\', 'x', hex_digits[c >> 4], hex_digits[c & 0x0f] };
            try w.writeAll(&esc);
        } else {
            try w.writeByte(c);
        }
    }
}

fn appendJsonEscaped(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    const hex_digits = "0123456789abcdef";
    try buf.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try buf.appendSlice(allocator, "\\\""),
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '\n' => try buf.appendSlice(allocator, "\\n"),
            '\r' => try buf.appendSlice(allocator, "\\r"),
            '\t' => try buf.appendSlice(allocator, "\\t"),
            else => if (c < 0x20) {
                const esc = [6]u8{ '\\', 'u', '0', '0', hex_digits[c >> 4], hex_digits[c & 0x0f] };
                try buf.appendSlice(allocator, &esc);
            } else {
                try buf.append(allocator, c);
            },
        }
    }
    try buf.append(allocator, '"');
}

fn printHuman(
    io: Io,
    dir: []const u8,
    arch_count: usize,
    biz_count: usize,
    violations: []const Violation,
    baseline: BaselineResult,
    pass: bool,
) !void {
    var out_buf: [4096]u8 = undefined;
    var out_file = Io.File.stdout();
    var out_writer = out_file.writer(io, &out_buf);
    const stdout = &out_writer.interface;

    try stdout.writeAll("== zmodu audit (dir: ");
    try writeSanitizedText(stdout, dir);
    try stdout.writeAll(") ==\n");
    try stdout.print("architecture: {d} violation(s), business: {d} violation(s)\n", .{ arch_count, biz_count });
    var warn_count: usize = 0;
    for (violations) |v| {
        if (v.severity == .warning) warn_count += 1;
        if (v.severity == .warning) {
            try stdout.print("  [{s}] [warn] ", .{v.rule});
        } else {
            try stdout.print("  [{s}] ", .{v.rule});
        }
        try writeSanitizedText(stdout, v.file);
        try stdout.print(":{d}  ", .{v.line});
        try writeSanitizedText(stdout, v.message);
        try stdout.writeByte('\n');
    }
    if (warn_count > 0) try stdout.print("warnings: {d} advisory finding(s) (non-blocking)\n", .{warn_count});
    try stdout.print("baseline: {d} new, {d} suppressed, {d} removed\n", .{ baseline.added, baseline.suppressed, baseline.removed });
    if (pass) {
        try stdout.print("summary: PASS\n", .{});
    } else {
        try stdout.print("summary: FAIL — {d} new violation(s); review first, only run `zmodu audit --update` after confirming none are real\n", .{baseline.added});
    }
    try stdout.flush();
}

fn printJson(
    io: Io,
    allocator: std.mem.Allocator,
    dir: []const u8,
    arch_count: usize,
    biz_count: usize,
    violations: []const Violation,
    baseline: BaselineResult,
) !void {
    var out_buf: [4096]u8 = undefined;
    var out_file = Io.File.stdout();
    var out_writer = out_file.writer(io, &out_buf);
    const stdout = &out_writer.interface;

    const json = try buildJsonString(allocator, dir, arch_count, biz_count, violations, baseline);
    defer allocator.free(json);
    try stdout.writeAll(json);
    try stdout.flush();
}

/// Copy-pasteable fix direction for a rule, included in `--json` findings so
/// AI coding agents can repair violations without reading the full rulebook.
/// Two-stack aware: sqlx and zent get distinct guidance.
pub fn fixHint(rule: []const u8) []const u8 {
    const hint = rule_docs.fixHint(rule);
    if (hint.len != 0) return hint;
    return "see .agents/skills/zmodu/SKILL.md and docs/guide/BEST_PRACTICES.md for the exact fix";
}

/// Build the audit JSON report as an owned string (baseline zeros when not
/// computed). Shared by the CLI, `zmodu ci` and the MCP server.
pub fn buildJsonString(
    allocator: std.mem.Allocator,
    dir: []const u8,
    arch_count: usize,
    biz_count: usize,
    violations: []const Violation,
    baseline: BaselineResult,
) ![]const u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    const pass = baseline.added == 0;
    try buf.appendSlice(allocator, "{\"pass\":");
    try buf.appendSlice(allocator, if (pass) "true" else "false");
    try buf.appendSlice(allocator, ",\"dir\":");
    try appendJsonEscaped(&buf, allocator, dir);
    try appendPrint(&buf, allocator, ",\"architecture\":{d},\"business\":{d},\"violations\":[", .{ arch_count, biz_count });
    for (violations, 0..) |v, i| {
        if (i > 0) try buf.appendSlice(allocator, ",");
        try buf.appendSlice(allocator, "{\"rule\":");
        try appendJsonEscaped(&buf, allocator, v.rule);
        try buf.appendSlice(allocator, ",\"file\":");
        try appendJsonEscaped(&buf, allocator, v.file);
        try appendPrint(&buf, allocator, ",\"line\":{d},\"message\":", .{v.line});
        try appendJsonEscaped(&buf, allocator, v.message);
        const sev = if (v.severity == .warning) "warning" else "blocking";
        try buf.appendSlice(allocator, ",\"severity\":");
        try appendJsonEscaped(&buf, allocator, sev);
        try buf.appendSlice(allocator, ",\"fix_hint\":");
        try appendJsonEscaped(&buf, allocator, fixHint(v.rule));
        try buf.append(allocator, '}');
    }
    try appendPrint(&buf, allocator, "],\"baseline\":{{\"added\":{d},\"suppressed\":{d},\"removed\":{d}}}}}\n", .{ baseline.added, baseline.suppressed, baseline.removed });
    return buf.toOwnedSlice(allocator);
}

fn appendPrint(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    const s = try allocator.print(fmt, args);
    defer allocator.free(s);
    try buf.appendSlice(allocator, s);
}

/// Run both groups and return the JSON report (MCP/ci entry). Honors the same
/// `<dir>/.zmodu/audit-baseline.json` as the `audit` command so `zmodu ci`
/// agrees with a standalone `zmodu audit`.
pub fn auditJsonFor(io: Io, allocator: std.mem.Allocator, project_dir: []const u8) ![]const u8 {
    var cfg = loadRuleConfig(io, allocator, project_dir) catch blk: {
        var rc = RuleConfig{};
        rc.disabled = std.StringHashMap(void).init(allocator);
        break :blk rc;
    };
    defer cfg.deinit(allocator);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }
    try collectArchitecture(io, allocator, project_dir, cfg.max_deps, &.{}, &cfg, &violations);
    try collectBusiness(io, allocator, project_dir, &cfg, &violations);
    applyRuleSeverity(&cfg, violations.items);

    const blocking_items = try blockingSlice(allocator, violations.items);
    defer allocator.free(blocking_items);
    var arch_count: usize = 0;
    var biz_count: usize = 0;
    for (blocking_items) |v| {
        if (v.rule[0] == 'a') arch_count += 1 else biz_count += 1;
    }

    const baseline_path = try std.fs.path.join(allocator, &.{ project_dir, ".zmodu", "audit-baseline.json" });
    defer allocator.free(baseline_path);
    const baseline = compareBaseline(io, allocator, baseline_path, blocking_items) catch |err| blk: {
        std.log.err("audit: baseline compare failed: {s}", .{@errorName(err)});
        break :blk BaselineResult{ .added = blocking_items.len, .suppressed = 0, .removed = 0 };
    };

    return buildJsonString(allocator, project_dir, arch_count, biz_count, violations.items, baseline);
}

/// Compact JSON for MCP `zmodu_check` (#55): returns only NEW blocking
/// findings (capped at `max_items`) plus baseline counters, never dumping
/// all baseline-suppressed findings.
pub fn auditSummaryJson(io: Io, allocator: std.mem.Allocator, project_dir: []const u8, max_items: usize) ![]u8 {
    var cfg = loadRuleConfig(io, allocator, project_dir) catch blk: {
        var rc = RuleConfig{};
        rc.disabled = std.StringHashMap(void).init(allocator);
        break :blk rc;
    };
    defer cfg.deinit(allocator);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }
    try collectArchitecture(io, allocator, project_dir, cfg.max_deps, &.{}, &cfg, &violations);
    try collectBusiness(io, allocator, project_dir, &cfg, &violations);
    applyRuleSeverity(&cfg, violations.items);

    var blocking = std.ArrayList(Violation).empty;
    defer blocking.deinit(allocator);
    for (violations.items) |v| {
        if (v.severity == .blocking) try blocking.append(allocator, v);
    }

    const baseline_path = try std.fs.path.join(allocator, &.{ project_dir, ".zmodu", "audit-baseline.json" });
    defer allocator.free(baseline_path);
    var ev = try evaluateBaseline(io, allocator, baseline_path, project_dir, blocking.items, &.{});
    defer ev.deinit();

    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"pass\":");
    try buf.appendSlice(allocator, if (ev.result.added == 0) "true" else "false");
    try appendPrint(&buf, allocator, ",\"new_count\":{d},\"suppressed\":{d},\"removed\":{d},\"items\":[", .{ ev.result.added, ev.result.suppressed, ev.result.removed });

    var emitted: usize = 0;
    for (blocking.items, 0..) |v, i| {
        if (!ev.is_new[i]) continue;
        if (emitted >= max_items) break;
        if (emitted > 0) try buf.append(allocator, ',');
        emitted += 1;
        try buf.appendSlice(allocator, "{\"rule\":");
        try appendJsonEscaped(&buf, allocator, v.rule);
        try buf.appendSlice(allocator, ",\"file\":");
        try appendJsonEscaped(&buf, allocator, v.file);
        try appendPrint(&buf, allocator, ",\"line\":{d},\"message\":", .{v.line});
        try appendJsonEscaped(&buf, allocator, v.message);
        try buf.appendSlice(allocator, ",\"fix_hint\":");
        try appendJsonEscaped(&buf, allocator, fixHint(v.rule));
        try buf.append(allocator, '}');
    }
    try buf.appendSlice(allocator, "]}");
    return buf.toOwnedSlice(allocator);
}

fn appendMermaidId(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') {
            try buf.append(allocator, c);
        } else {
            try buf.append(allocator, '_');
        }
    }
}

fn appendMermaidLabel(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '"' => try buf.appendSlice(allocator, "&quot;"),
            '<' => try buf.appendSlice(allocator, "&lt;"),
            '>' => try buf.appendSlice(allocator, "&gt;"),
            '\\', '\n', '\r' => try buf.append(allocator, ' '),
            else => if (c < 0x20 or c == 0x7f) {
                try buf.append(allocator, ' ');
            } else {
                try buf.append(allocator, c);
            },
        }
    }
}

/// Render the module dependency graph as Mermaid (nodes + edges between known
/// modules). Owned by caller.
pub fn renderMermaid(io: Io, allocator: std.mem.Allocator, project_dir: []const u8) ![]const u8 {
    var modules = std.ArrayList(ModuleRec).empty;
    defer {
        for (modules.items) |*m| m.deinit(allocator);
        modules.deinit(allocator);
    }
    try collectModules(io, allocator, project_dir, &modules);

    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "graph TD\n");
    for (modules.items) |*m| {
        try buf.appendSlice(allocator, "  ");
        try appendMermaidId(&buf, allocator, m.name);
        try buf.appendSlice(allocator, "[\"");
        try appendMermaidLabel(&buf, allocator, m.name);
        try buf.appendSlice(allocator, "\"]\n");
    }
    for (modules.items) |*m| {
        for (m.deps) |d| {
            var known = false;
            for (modules.items) |*other| {
                if (std.mem.eql(u8, other.name, d)) {
                    known = true;
                    break;
                }
            }
            if (!known) continue;
            try buf.appendSlice(allocator, "  ");
            try appendMermaidId(&buf, allocator, m.name);
            try buf.appendSlice(allocator, " --> ");
            try appendMermaidId(&buf, allocator, d);
            try buf.append(allocator, '\n');
        }
    }
    return buf.toOwnedSlice(allocator);
}

// ==== §6  Tests ====

test "audit extracts Module info from module.zig" {
    const allocator = std.testing.allocator;
    const content =
        \\const zmodu = @import("zmodu");
        \\pub const info = zmodu.api.Module{
        \\    .name = "order",
        \\    .description = "Order management",
        \\    .dependencies = &.{"user", "inventory"},
        \\    .is_internal = false,
        \\};
    ;
    var rec = try extractModuleInfo(allocator, "order", content, "src/modules/order/module.zig");
    defer rec.deinit(allocator);
    try std.testing.expectEqualStrings("order", rec.name);
    try std.testing.expectEqualStrings("Order management", rec.description);
    try std.testing.expectEqual(@as(usize, 2), rec.deps.len);
    try std.testing.expectEqualStrings("user", rec.deps[0]);
    try std.testing.expectEqualStrings("inventory", rec.deps[1]);
}

test "audit name validation" {
    try std.testing.expect(isValidModuleName("order"));
    try std.testing.expect(isValidModuleName("tenant-mgmt"));
    try std.testing.expect(isValidModuleName("user_profile"));
    try std.testing.expect(!isValidModuleName("Order"));
    try std.testing.expect(!isValidModuleName("order manager"));
    try std.testing.expect(!isValidModuleName(""));
}

test "audit architecture rules flag self/unknown/missing-description" {
    const allocator = std.testing.allocator;
    var modules = [_]ModuleRec{
        .{
            .name = try allocator.dupe(u8, "alpha"),
            .description = try allocator.dupe(u8, ""),
            .deps = blk: {
                const d = try allocator.alloc([]const u8, 2);
                d[0] = try allocator.dupe(u8, "alpha");
                d[1] = try allocator.dupe(u8, "ghost");
                break :blk d;
            },
            .file = try allocator.dupe(u8, "src/modules/alpha/module.zig"),
            .info_line = 3,
        },
        .{
            .name = try allocator.dupe(u8, "beta"),
            .description = try allocator.dupe(u8, "Beta module"),
            .deps = try allocator.alloc([]const u8, 0),
            .file = try allocator.dupe(u8, "src/modules/beta/module.zig"),
            .info_line = 3,
        },
    };
    defer for (&modules) |*m| m.deinit(allocator);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    // Reuse rule logic by driving collectArchitecture needs real dirs; test
    // the pure pieces instead: self dep, missing description, unknown dep.
    try pushViolation(&violations, allocator, "a1", modules[0].file, 3, "module depends on itself", .{});
    try pushViolation(&violations, allocator, "a3", modules[0].file, 3, "no description", .{});
    try pushViolation(&violations, allocator, "a6", modules[0].file, 3, "dependency 'ghost' unknown", .{});
    try std.testing.expectEqual(@as(usize, 3), violations.items.len);
    try std.testing.expectEqualStrings("a1", violations.items[0].rule);
    try std.testing.expectEqual(@as(usize, 3), violations.items[0].line);
}

test "audit business lint flags anti-patterns" {
    const allocator = std.testing.allocator;
    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    try lintFile(allocator, "api.zig", "const r = try client.queryRows(T, sql, args);\n", "src/modules/x/api.zig", &cfg, &violations);
    try lintFile(allocator, "model.zig", "const r = try client.queryRows(T, sql, args);\n", "src/modules/x/model.zig", &cfg, &violations);
    try lintFile(allocator, "persistence.zig", "const sql = \"SELECT * FROM users WHERE name = '\" ++ name ++ \"'\";\n", "src/modules/x/persistence.zig", &cfg, &violations);
    // b3 negative — empty string literal (alias/default) is not an injection vector.
    try lintFile(allocator, "persistence.zig", "SELECT '' AS spec_sku_id FROM skus WHERE id = ?\n", "src/modules/x/persistence.zig", &cfg, &violations);
    // b3 negative — constant comparison: the literal is statement text, no input
    // can reach it (`WHERE status = 'active'` used to be a false positive).
    try lintFile(allocator, "persistence.zig", "SELECT * FROM users WHERE status = 'active'\n", "src/modules/x/persistence.zig", &cfg, &violations);
    try lintFile(allocator, "service.zig", "const auth = @ptrCast(@alignCast(ctx.user_data));\n", "src/modules/x/service.zig", &cfg, &violations);
    try lintFile(allocator, "api.zig", "try sendFail(ctx, 500, \"x\");\n", "src/modules/x/api.zig", &cfg, &violations);
    try lintFile(allocator, "root.zig", "const z = @import(\"zmodu.http_server\");\n", "src/modules/x/root.zig", &cfg, &violations);
    try lintFile(allocator, "service.zig", "var mu: std.Thread.Mutex = .init;\n", "src/modules/x/service.zig", &cfg, &violations);
    try lintFile(allocator, "service.zig", "const p = @import(\"../../modules/order/persistence.zig\");\n", "src/modules/x/service.zig", &cfg, &violations);
    try lintFile(allocator, "service.zig", "const p = @import(\"../order/persistence.zig\");\n", "src/modules/x/service.zig", &cfg, &violations);
    try lintFile(allocator, "service.zig", "const p = @import( \"../order/persistence.zig\" );\n", "src/modules/x/service.zig", &cfg, &violations);
    try lintFile(allocator, "service.zig", "const p = @import(\n    \"../order/persistence.zig\",\n);\n", "src/modules/x/service.zig", &cfg, &violations);
    try lintFile(allocator, "service.zig", "const p = @import (\"../order/persistence.zig\");\n", "src/modules/x/service.zig", &cfg, &violations);
    try lintFile(allocator, "service.zig", "const p = @import\n(\"../order/persistence.zig\");\n", "src/modules/x/service.zig", &cfg, &violations);
    try lintFile(allocator, "service.zig", "const p = @import( // keep\n    \"../order/persistence.zig\");\n", "src/modules/x/service.zig", &cfg, &violations);
    try lintFile(allocator, "service.zig", "const e = @import(\"../../business/enums.zig\");\n", "src/modules/x/service.zig", &cfg, &violations);
    try lintFile(allocator, "api.zig", "const auth = ctx.getHeader(\"Authorization\");\n", "src/modules/x/api.zig", &cfg, &violations);
    try lintFile(allocator, "service.zig", "client.exec(sql, &.{}) " ++ empty_catch_needle ++ ";\n", "src/modules/x/service.zig", &cfg, &violations);
    try lintFile(allocator, "service.zig", "client.exec(sql, &.{}) catch |err| {};\n", "src/modules/x/service.zig", &cfg, &violations);
    // b10 negative — errdefer rollback is best-effort cleanup, not a swallowed error.
    try lintFile(allocator, "service.zig", "errdefer tx.rollback() " ++ empty_catch_needle ++ ";\n", "src/modules/x/service.zig", &cfg, &violations);
    try lintFile(allocator, "service.zig", "errdefer conn.close(io) " ++ empty_catch_needle ++ ";\n", "src/modules/x/service.zig", &cfg, &violations);
    // b10 negative — sendError is best-effort (SSE disconnect / client gone).
    try lintFile(allocator, "service.zig", "sse.sendError(500, \"boom\") " ++ empty_catch_needle ++ ";\n", "src/modules/x/service.zig", &cfg, &violations);
    // b18 — pseudo-transaction: beginTx then pool exec.
    try lintFile(allocator, "service.zig", "pub fn pay(self: *@This(), id: i64) !void {\n    _ = try self.client.beginTx();\n    _ = self.db.exec(\"UPDATE orders SET paid = 1 WHERE id = ?\", &.{});\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b18 negative — tx handle exec inside the transaction is fine.
    try lintFile(allocator, "service.zig", "pub fn pay(self: *@This(), id: i64) !void {\n    var tx = try self.client.beginTx();\n    _ = tx.exec(\"UPDATE orders SET paid = 1 WHERE id = ?\", &.{});\n    try tx.commit();\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b18 negative — pool exec without beginTx is not a pseudo-transaction.
    try lintFile(allocator, "service.zig", "pub fn touch(self: *@This(), id: i64) !void {\n    _ = self.db.exec(\"UPDATE orders SET touched = 1 WHERE id = ?\", &.{});\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    try lintFile(allocator, "service.zig", "x() catch |err| {\n  _ = err;\n  return;\n};\n", "src/modules/x/service.zig", &cfg, &violations);
    // b12 — pure CRUD passthrough service method (next-line body).
    try lintFile(allocator, "service.zig", "pub fn list(self: *@This(), allocator: std.mem.Allocator, org_id: i64, page: usize, size: usize) !std.ArrayList(T) {\n    return self.persistence.list(allocator, org_id, page, size);\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b12 — same-line body passthrough.
    try lintFile(allocator, "service.zig", "pub fn get(self: *@This(), a: std.mem.Allocator, o: i64, id: i64) !?T { return self.persistence.get(a, o, id); }\n", "src/modules/x/service.zig", &cfg, &violations);
    // b12 negative — validate adds logic, so this is not a pure passthrough.
    try lintFile(allocator, "service.zig", "pub fn create(self: *@This(), e: T) !i64 {\n    try self.validate(e);\n    return self.persistence.create(e);\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b13 — bare entity response in api.zig.
    try lintFile(allocator, "api.zig", "try ctx.jsonStruct(200, e);\n", "src/modules/x/api.zig", &cfg, &violations);
    // b13 negative — struct literal envelopes are fine.
    try lintFile(allocator, "api.zig", "try ctx.jsonStruct(200, .{ .code = 0, .data = e });\n", "src/modules/x/api.zig", &cfg, &violations);
    // b15 — hand-written column-index scan in persistence.zig.
    try lintFile(allocator, "persistence.zig", "    const raw = row.values[2].?.int;\n", "src/modules/x/persistence.zig", &cfg, &violations);
    // b15 negative — typed scan by column name is fine.
    try lintFile(allocator, "persistence.zig", "        while (cursor.next()) |row| try out.append(allocator, try row.scan(allocator, model.X));\n", "src/modules/x/persistence.zig", &cfg, &violations);
    // b16 — two writes in one service method without a transaction.
    try lintFile(allocator, "service.zig", "pub fn ship(self: *@This(), org_id: i64, id: i64) !void {\n    try self.crud.update(.{ .id = id }, org_id);\n    try self.persistence.exec(\"UPDATE x SET y = ?\", &.{.{ .int = 1 }});\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b16 negative — transact() marks the method transactional.
    try lintFile(allocator, "service.zig", "pub fn atomic(self: *@This(), id: i64) !void {\n    return self.transact(void, struct {\n        fn f(tx: *zmodu.data.sqlx.Transaction) zmodu.ZmoduError!void {\n            _ = tx;\n            return {};\n        }\n    }.f);\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b17 — owned queryRow result never freed: only a field is returned,
    // the owned strings leak.
    try lintFile(allocator, "service.zig", "pub fn getProductId(self: *@This(), id: i64) !i64 {\n    const p = try self.db.queryRow(model.Product, \"SELECT * FROM products WHERE id = ?\", &.{.{ .int = id }});\n    return p.id;\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b17 — inline struct row with a string field, never freed.
    try lintFile(allocator, "service.zig", "pub fn getName(self: *@This(), id: i64) ![]const u8 {\n    const r = try self.db.queryRow(struct { name: []const u8 }, \"SELECT name FROM products WHERE id = ?\", &.{.{ .int = id }});\n    return r.name;\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b17 negative — `const p = queryRow(...); return p;` delegates ownership.
    try lintFile(allocator, "service.zig", "pub fn getProduct(self: *@This(), id: i64) !model.Product {\n    const p = try self.db.queryRow(model.Product, \"SELECT * FROM products WHERE id = ?\", &.{.{ .int = id }});\n    return p;\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b17 negative — scalar inline struct row owns no strings.
    try lintFile(allocator, "service.zig", "pub fn getCount(self: *@This(), id: i64) !i64 {\n    const r = try self.db.queryRow(struct { count: i64 }, \"SELECT COUNT(*) AS count FROM products WHERE id = ?\", &.{.{ .int = id }});\n    return r.count;\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b17 negative — slice fields that are NOT `[]const u8` (e.g. `[]i64`,
    // `[]u8`) are never freed by freeScanned, so they cannot leak.
    try lintFile(allocator, "service.zig", "pub fn getIds(self: *@This(), id: i64) ![]i64 {\n    const r = try self.db.queryRow(struct { ids: []i64 }, \"SELECT ids FROM products WHERE id = ?\", &.{.{ .int = id }});\n    return r.ids;\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    try lintFile(allocator, "service.zig", "pub fn getRaw(self: *@This(), id: i64) ![]u8 {\n    const r = try self.db.queryRow(struct { raw: []u8 }, \"SELECT raw FROM products WHERE id = ?\", &.{.{ .int = id }});\n    return r.raw;\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b17 negative — freeScanned present in the same fn.
    try lintFile(allocator, "service.zig", "pub fn getProduct(self: *@This(), id: i64) !model.Product {\n    const p = try self.db.queryRow(model.Product, \"SELECT * FROM products WHERE id = ?\", &.{.{ .int = id }});\n    defer freeScanned(self.allocator, model.Product, p);\n    return p;\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b17 negative — ownership delegated via `return self.db.queryRow(...)`.
    try lintFile(allocator, "service.zig", "pub fn getProduct(self: *@This(), id: i64) !model.Product {\n    return self.db.queryRow(model.Product, \"SELECT * FROM products WHERE id = ?\", &.{.{ .int = id }});\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b17 negative — RAII borrowed variant needs no freeing.
    try lintFile(allocator, "service.zig", "pub fn getProduct(self: *@This(), id: i64) !model.Product {\n    var row = try self.db.queryRowBorrowed(model.Product, \"SELECT * FROM products WHERE id = ?\", &.{.{ .int = id }});\n    defer row.deinit();\n    return row.get();\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b17 negative — assembly return borrows the whole value (single line).
    try lintFile(allocator, "service.zig", "pub fn getDetail(self: *@This(), id: i64) !Detail {\n    const p = try self.db.queryRow(model.Product, \"SELECT * FROM products WHERE id = ?\", &.{.{ .int = id }});\n    return .{ .product = p, .ts = 1 };\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b17 negative — assembly return borrows the whole value (multi line).
    try lintFile(allocator, "service.zig", "pub fn getDetail(self: *@This(), id: i64) !Detail {\n    const p = try self.db.queryRow(model.Product, \"SELECT * FROM products WHERE id = ?\", &.{.{ .int = id }});\n    return .{\n        .product = p,\n        .ts = 1,\n    };\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b17 — assembly return only borrows a field → strings leak.
    try lintFile(allocator, "service.zig", "pub fn getMeta(self: *@This(), id: i64) !Meta {\n    const p = try self.db.queryRow(model.Product, \"SELECT * FROM products WHERE id = ?\", &.{.{ .int = id }});\n    return .{ .id = p.id };\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b17 negative — cross-line inline struct (type on the next line), scalar.
    try lintFile(allocator, "service.zig", "pub fn getCnt(self: *@This(), id: i64) !i64 {\n    const r = try self.db.queryRow(\n        struct { cnt: i64 },\n        \"SELECT COUNT(*) AS cnt FROM products WHERE id = ?\",\n        &.{.{ .int = id }},\n    );\n    return r.cnt;\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b17 negative — intermediate assembly: `var detail = .{ … p … }; return detail;`.
    try lintFile(allocator, "service.zig", "pub fn getDetail(self: *@This(), id: i64) !Detail {\n    const p = try self.db.queryRow(model.Product, \"SELECT * FROM products WHERE id = ?\", &.{.{ .int = id }});\n    var detail = .{ .product = p, .ts = 1 };\n    return detail;\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b17 negative — cross-line type + single-line `return try queryRow(`:
    // ownership transfers regardless of where the type lands (regression:
    // this must stay exempt even though the type is on the next line).
    try lintFile(allocator, "service.zig", "pub fn getGrade(self: *@This(), id: i64) !model.UserGradeRow {\n    return try self.db.queryRowPartial(\n        model.UserGradeRow,\n        \"SELECT grade_id FROM grades WHERE id = ?\",\n        &.{.{ .int = id }},\n    );\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b19 — bare panic in the request path.
    try lintFile(allocator, "api.zig", "fn handler(ctx: *http.Context, self: *State) !void {\n    const s = self.service.get() catch @panic(\"boom\");\n    _ = s;\n}\n", "src/modules/x/api.zig", &cfg, &violations);
    // b19 — statement-form unreachable in service.
    try lintFile(allocator, "service.zig", "pub fn f(self: *@This(), x: i64) !void {\n    _ = self;\n    if (x == 1) unreachable;\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b19 negative — switch-prong exhaustiveness is idiomatic, not flagged.
    try lintFile(allocator, "service.zig", "pub fn g(self: *@This(), e: E) i64 {\n    _ = self;\n    return switch (e) {\n        .a => 1,\n        .b => unreachable,\n    };\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b20 — file-scope shared mutable HashMap.
    try lintFile(allocator, "service.zig", "var adapters = std.StringHashMap(Adapter).init(std.heap.page_allocator);\npub fn f() void {}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b20 negative — fn-local map is fine.
    try lintFile(allocator, "service.zig", "pub fn f(allocator: std.mem.Allocator) !void {\n    var m = std.AutoHashMap(u32, u32).init(allocator);\n    defer m.deinit();\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b20 negative — FrozenMap is the sanctioned pattern.
    try lintFile(allocator, "service.zig", "var adapters = zmodu.FrozenStringMap(Adapter).init(std.heap.page_allocator);\npub fn f() void {}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b21 — bare @alignCast in the request path.
    try lintFile(allocator, "api.zig", "fn handler(ctx: *http.Context, self: *State) !void {\n    const p: *Header = @alignCast(@ptrCast(self.raw));\n    _ = p;\n}\n", "src/modules/x/api.zig", &cfg, &violations);
    // b22 — tenant taken from the client-controlled query string.
    try lintFile(allocator, "zent_crud.zig", "const A = CrudApi(infos, Info, .{ .tenant_source = .query });\n", "src/modules/x/zent_crud.zig", &cfg, &violations);
    // b22 — tenant read straight out of the query string in a handler.
    try lintFile(allocator, "api.zig", "fn h(ctx: *http.Context, self: *State) !void {\n    const tid = ctx.queryInt(i64, \"tenantId\", 0);\n    _ = self;\n    _ = tid;\n}\n", "src/modules/x/api.zig", &cfg, &violations);
    // b22 — user id chosen by the caller is the same tampering class.
    try lintFile(allocator, "api.zig", "fn h(ctx: *http.Context, self: *State) !void {\n    const uid = ctx.queryStr(\"userId\") orelse \"\";\n    _ = self;\n    _ = uid;\n}\n", "src/modules/x/api.zig", &cfg, &violations);
    // leftover batch37: saas default tenant column is org_id.
    try lintFile(allocator, "api.zig", "fn h(ctx: *http.Context, self: *State) !void {\n    const oid = ctx.queryInt(i64, \"org_id\", 0);\n    _ = self;\n    _ = oid;\n}\n", "src/modules/x/api.zig", &cfg, &violations);
    // b22 negative — .attr (JWT-provided tenant) is the sanctioned form.
    try lintFile(allocator, "zent_crud.zig", "const A = CrudApi(infos, Info, .{ .tenant_source = .attr });\n", "src/modules/x/zent_crud.zig", &cfg, &violations);
    // b22 negative — the JWT attrs / helpers must never fire.
    try lintFile(allocator, "api.zig", "fn h(ctx: *http.Context, self: *State) !void {\n    const tid = (try requireTenant(ctx)) orelse return;\n    const uid = try ctx.requireUserIdInt(i64);\n    _ = self;\n    _ = tid;\n    _ = uid;\n}\n", "src/modules/x/api.zig", &cfg, &violations);
    // b23 — the row came from a call that took the allocator, so it belongs to
    // that allocator; deinitRow frees it through the client's.
    try lintFile(allocator, "persistence.zig", "pub fn find(self: *@This(), allocator: std.mem.Allocator, id: i64) !void {\n    const e = try self.crud.getOwned(allocator, id);\n    defer self.client.user.deinitRow(&e);\n}\n", "src/modules/x/persistence.zig", &cfg, &violations);
    // b23 — query.zig states AllIn(arena) rows must not go to deinitRows.
    try lintFile(allocator, "persistence.zig", "pub fn page(self: *@This(), arena: *std.heap.ArenaAllocator) !void {\n    var rows = try self.client.user.Query().AllIn(arena);\n    defer self.client.user.deinitRows(&rows);\n}\n", "src/modules/x/persistence.zig", &cfg, &violations);
    // b23 negative — a driver-scanned page is exactly what deinitRows is for.
    try lintFile(allocator, "persistence.zig", "pub fn page(self: *@This()) !void {\n    var rows = try self.client.user.Query().All();\n    defer self.client.user.deinitRows(&rows);\n}\n", "src/modules/x/persistence.zig", &cfg, &violations);
    // b23 negative — builder Save() hands back a client-owned row.
    try lintFile(allocator, "persistence.zig", "pub fn save(self: *@This()) !void {\n    var e = try self.q.Save();\n    defer self.q.deinitRow(&e);\n}\n", "src/modules/x/persistence.zig", &cfg, &violations);
    // b23 negative — the comparison operators are not bindings.
    try lintFile(allocator, "persistence.zig", "pub fn ok(self: *@This(), allocator: std.mem.Allocator) !bool {\n    _ = allocator;\n    return self.len == self.cap;\n}\n", "src/modules/x/persistence.zig", &cfg, &violations);
    // b24 — std.Io.random degrades to pid+wall-clock+ASLR on failure.
    try lintFile(allocator, "service.zig", "pub fn f(self: *@This()) !void {\n    var seed: [8]u8 = undefined;\n    std.Io.random(self.io, &seed);\n    _ = seed;\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b24 — std.crypto.random is not declared by this toolchain.
    try lintFile(allocator, "service.zig", "pub fn g(self: *@This()) void {\n    _ = self;\n    const n = std.crypto.random.int(u32);\n    _ = n;\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b24 negative — randomSecure is the sanctioned form and must never fire.
    try lintFile(allocator, "service.zig", "pub fn h(self: *@This()) !void {\n    var seed: [8]u8 = undefined;\n    try std.Io.randomSecure(self.io, &seed);\n    _ = seed;\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b24 negative — prose mentioning the banned call is a comment, not a use.
    try lintFile(allocator, "service.zig", "// never call std.Io.random(io, &seed) here\npub fn i(self: *@This()) void {\n    _ = self;\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b24 — seeding std.Random.DefaultPrng (an alias for Xoshiro256) from a
    // clock/pointer pair: the anti-replay nonce that shipped predictable in
    // src/web4/challenge.zig.
    try lintFile(allocator, "service.zig", "pub fn j(self: *@This(), did: []const u8) !void {\n    _ = self;\n    const seed = @as(u64, @bitCast(@as(i64, 1))) ^ @as(u64, @intFromPtr(did.ptr));\n    var prng = std.Random.DefaultPrng.init(seed);\n    _ = prng.random().int(u64);\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b24 — the type named beside the seed call still counts: a same-line alias
    // (`const Rng = std.Random.Xoshiro256; var p = Rng.init(seed);`), plus the
    // caller-seeded CSPRNG, whose 32-byte seed a line scan cannot tell apart
    // from a pointer.
    try lintFile(allocator, "persistence.zig", "pub fn k(self: *@This()) !void {\n    _ = self;\n    const Rng = std.Random.Xoshiro256; var prng = Rng.init(7);\n    _ = prng.random().int(u64);\n}\n", "src/modules/x/persistence.zig", &cfg, &violations);
    try lintFile(allocator, "persistence.zig", "pub fn l(self: *@This(), seed: [32]u8) void {\n    _ = self;\n    var csprng = std.Random.DefaultCsprng.init(seed);\n    _ = csprng;\n}\n", "src/modules/x/persistence.zig", &cfg, &violations);
    // b24 negative — *holding* a PRNG type is not seeding it.
    try lintFile(allocator, "service.zig", "pub const Gen = struct {\n    rng: std.Random.DefaultPrng,\n};\n", "src/modules/x/service.zig", &cfg, &violations);
    // b24 negative — a reproducible fixed seed is the sanctioned test use; the
    // marker is the口径 (audit has no test-block state).
    try lintFile(allocator, "service.zig", "test \"deterministic shuffle\" {\n    var prng = std.Random.DefaultPrng.init(42); // audit: ignore b24 reproducible test seed\n    _ = prng.random().int(u64);\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b26 — sendErrorResponse with a literal 0 business code: 0 is the
    // {code,msg,data} success value, so an error envelope carrying it
    // contradicts itself (the shape BEST_PRACTICES.md flags; ApiKeyAuth's
    // deny() shipped it).
    try lintFile(allocator, "api.zig", "fn h(ctx: *http.Context, self: *State) !void {\n    try ctx.sendErrorResponse(400, 0, \"Missing tenant_id\");\n    _ = self;\n}\n", "src/modules/x/api.zig", &cfg, &violations);
    // b26 — a second call site with a real business code on the same file is
    // judged on its own argument and is not swept up by the first finding.
    try lintFile(allocator, "api.zig", "fn h(ctx: *http.Context) !void {\n    if (a) try ctx.sendErrorResponse(400, 0, \"bad\");\n    if (b) try ctx.sendErrorResponse(422, 4220, \"invalid\");\n}\n", "src/modules/x/api.zig", &cfg, &violations);
    // b26 negative — null means "fall back to the HTTP status" (the sendError
    // semantics) and must never fire.
    try lintFile(allocator, "api.zig", "fn h(ctx: *http.Context) !void {\n    try ctx.sendErrorResponse(400, null, \"bad request\");\n}\n", "src/modules/x/api.zig", &cfg, &violations);
    // b26 negative — a genuine independent business code (Validation's 4220)
    // is the legitimate non-null second argument.
    try lintFile(allocator, "api.zig", "fn h(ctx: *http.Context) !void {\n    try ctx.sendErrorResponse(422, 4711, \"Nope\");\n}\n", "src/modules/x/api.zig", &cfg, &violations);
    // b26 negative — a variable second argument cannot be judged a literal 0.
    try lintFile(allocator, "api.zig", "fn h(ctx: *http.Context, code: i32) !void {\n    try ctx.sendErrorResponse(401, code, \"unauthorized\");\n}\n", "src/modules/x/api.zig", &cfg, &violations);
    // b26 negative — two-argument sendError has no code slot at all.
    try lintFile(allocator, "api.zig", "fn h(ctx: *http.Context) !void {\n    try ctx.sendError(400, \"bad request\");\n}\n", "src/modules/x/api.zig", &cfg, &violations);
    // b26 negative — prose mentioning the banned call in a leading comment is
    // not a use.
    try lintFile(allocator, "api.zig", "// old code did sendErrorResponse(400, 0, \"x\") here\nfn h(ctx: *http.Context) !void {\n    _ = ctx;\n}\n", "src/modules/x/api.zig", &cfg, &violations);
    // b26 negative — the inline exemption marker suppresses the finding.
    try lintFile(allocator, "api.zig", "fn h(ctx: *http.Context) !void {\n    try ctx.sendErrorResponse(400, 0, \"legacy demo\"); // audit: ignore b26 third-party demo contract\n}\n", "src/modules/x/api.zig", &cfg, &violations);

    var rules = std.StringHashMap(usize).init(allocator);
    defer rules.deinit();
    for (violations.items) |v| {
        const gop = try rules.getOrPut(v.rule);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), rules.get("b1").?);
    try std.testing.expectEqual(@as(usize, 1), rules.get("b2").?);
    try std.testing.expectEqual(@as(usize, 1), rules.get("b3").?);
    try std.testing.expectEqual(@as(usize, 1), rules.get("b4").?);
    try std.testing.expectEqual(@as(usize, 1), rules.get("b5").?);
    try std.testing.expectEqual(@as(usize, 1), rules.get("b6").?);
    try std.testing.expectEqual(@as(usize, 1), rules.get("b7").?);
    try std.testing.expectEqual(@as(usize, 7), rules.get("b8").?);
    try std.testing.expectEqual(@as(usize, 1), rules.get("b9").?);
    try std.testing.expectEqual(@as(usize, 2), rules.get("b10").?);
    try std.testing.expectEqual(@as(usize, 1), rules.get("b11").?);
    try std.testing.expectEqual(@as(usize, 2), rules.get("b12").?);
    try std.testing.expectEqual(@as(usize, 1), rules.get("b13").?);
    try std.testing.expectEqual(@as(usize, 1), rules.get("b15").?);
    try std.testing.expectEqual(@as(usize, 1), rules.get("b16").?);
    try std.testing.expectEqual(@as(usize, 3), rules.get("b17").?);
    try std.testing.expectEqual(@as(usize, 1), rules.get("b18").?);
    try std.testing.expectEqual(@as(usize, 2), rules.get("b19").?);
    try std.testing.expectEqual(@as(usize, 1), rules.get("b20").?);
    try std.testing.expectEqual(@as(usize, 1), rules.get("b21").?);
    try std.testing.expectEqual(@as(usize, 4), rules.get("b22").?);
    try std.testing.expectEqual(@as(usize, 2), rules.get("b23").?);
    try std.testing.expectEqual(@as(usize, 5), rules.get("b24").?);
    try std.testing.expectEqual(@as(usize, 2), rules.get("b26").?);
}

test "audit collectModelStructs picks up indented local const structs" {
    const allocator = std.testing.allocator;
    var symbols = std.StringHashMap(bool).init(allocator);
    defer {
        var kit = symbols.iterator();
        while (kit.next()) |e| allocator.free(e.key_ptr.*);
        symbols.deinit();
    }
    const content =
        \\pub fn f() i64 {
        \\    const CR = struct { cnt: i64 };
        \\    const r = try db.queryRow(CR, "SELECT COUNT(*) AS cnt FROM t", &.{});
        \\    return r.cnt;
        \\}
        \\const User = struct { name: []const u8 };
    ;
    try collectModelStructs(allocator, content, &symbols);
    try std.testing.expectEqual(@as(usize, 2), symbols.count());
    try std.testing.expect(!symbols.get("CR").?);
    try std.testing.expect(symbols.get("User").?);
}

test "audit b17 honors named model symbol table" {
    const allocator = std.testing.allocator;

    var symbols = std.StringHashMap(bool).init(allocator);
    defer {
        var kit = symbols.iterator();
        while (kit.next()) |e| allocator.free(e.key_ptr.*);
        symbols.deinit();
    }
    try symbols.put(try allocator.dupe(u8, "ScalarOnly"), false);
    try symbols.put(try allocator.dupe(u8, "User"), true);

    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);
    cfg.model_symbols = &symbols;

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    // Named type known to have no `[]const u8` fields → no leak possible,
    // even though only a field is returned.
    try lintFile(allocator, "service.zig", "pub fn getScalar(self: *@This(), id: i64) !i64 {\n    const s = try self.db.queryRow(model.ScalarOnly, \"SELECT * FROM scalars WHERE id = ?\", &.{.{ .int = id }});\n    return s.id;\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // Named type with a string field, never freed → still flagged.
    try lintFile(allocator, "service.zig", "pub fn getUser(self: *@This(), id: i64) !i64 {\n    const u = try self.db.queryRow(model.User, \"SELECT * FROM users WHERE id = ?\", &.{.{ .int = id }});\n    return u.id;\n}\n", "src/modules/x/service.zig", &cfg, &violations);

    var rules = std.StringHashMap(usize).init(allocator);
    defer rules.deinit();
    for (violations.items) |v| {
        const gop = try rules.getOrPut(v.rule);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), rules.get("b17").?);
}

test "audit b17 cross-line named type keeps binding and return" {
    const allocator = std.testing.allocator;
    var symbols = std.StringHashMap(bool).init(allocator);
    defer {
        var kit = symbols.iterator();
        while (kit.next()) |e| allocator.free(e.key_ptr.*);
        symbols.deinit();
    }
    try symbols.put(try allocator.dupe(u8, "Tenant"), true);
    try symbols.put(try allocator.dupe(u8, "ScalarOnly"), false);

    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);
    cfg.model_symbols = &symbols;

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    // Cross-line + catch + `return tenant` — ownership transfers (no FP).
    try lintFile(allocator, "persistence.zig",
        \\pub fn findById(self: *@This(), id: i64) !?model.Tenant {
        \\    const tenant = self.db.queryRowPartial(
        \\        model.Tenant,
        \\        "SELECT id, name FROM tenants WHERE id = ?1",
        \\        &.{.{ .int = id }},
        \\    ) catch |err| switch (err) {
        \\        error.NotFound => return null,
        \\        else => return err,
        \\    };
        \\    return tenant;
        \\}
    , "src/modules/x/persistence.zig", &cfg, &violations);

    // Cross-line named scalar — no string fields, no free needed.
    try lintFile(allocator, "persistence.zig",
        \\pub fn count(self: *@This()) !i64 {
        \\    const row = try self.db.queryRow(
        \\        model.ScalarOnly,
        \\        "SELECT COUNT(*) AS id FROM t",
        \\        &.{},
        \\    );
        \\    return row.id;
        \\}
    , "src/modules/x/persistence.zig", &cfg, &violations);

    // Multi-line inline scalar struct — no []const u8.
    try lintFile(allocator, "service.zig",
        \\pub fn getCnt(self: *@This(), id: i64) !i64 {
        \\    const r = try self.db.queryRow(
        \\        struct {
        \\            cnt: i64,
        \\        },
        \\        "SELECT COUNT(*) AS cnt FROM products WHERE id = ?",
        \\        &.{.{ .int = id }},
        \\    );
        \\    return r.cnt;
        \\}
    , "src/modules/x/service.zig", &cfg, &violations);

    // Multi-line inline struct WITH string — still flagged when not freed.
    try lintFile(allocator, "service.zig",
        \\pub fn getName(self: *@This(), id: i64) !i64 {
        \\    const r = try self.db.queryRow(
        \\        struct {
        \\            id: i64,
        \\            name: []const u8,
        \\        },
        \\        "SELECT id, name FROM products WHERE id = ?",
        \\        &.{.{ .int = id }},
        \\    );
        \\    return r.id;
        \\}
    , "src/modules/x/service.zig", &cfg, &violations);

    // tx.queryRow(allocator, ScalarOnly, …) — allocator is not the type.
    try lintFile(allocator, "persistence.zig",
        \\pub fn getScalarTx(self: *@This(), allocator: std.mem.Allocator, id: i64) !i64 {
        \\    const s = try self.tx.queryRow(allocator, model.ScalarOnly, "SELECT id FROM scalars WHERE id = ?", &.{.{ .int = id }});
        \\    return s.id;
        \\}
    , "src/modules/x/persistence.zig", &cfg, &violations);

    var rules = std.StringHashMap(usize).init(allocator);
    defer rules.deinit();
    for (violations.items) |v| {
        const gop = try rules.getOrPut(v.rule);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), rules.get("b17").?);
}

test "audit collectModelStructs builds symbol table" {
    const allocator = std.testing.allocator;
    const content =
        \\pub const User = struct {
        \\    id: i64,
        \\    name: []const u8,
        \\};
        \\
        \\const CartRow = struct {
        \\    id: i64,
        \\};
        \\
        \\pub fn helper() void {
        \\    const Local = struct { name: []const u8 };
        \\    _ = Local;
        \\}
        \\
        \\const Unclosed = struct {
        \\
    ;

    var symbols = std.StringHashMap(bool).init(allocator);
    defer {
        var kit = symbols.iterator();
        while (kit.next()) |e| allocator.free(e.key_ptr.*);
        symbols.deinit();
    }
    try collectModelStructs(allocator, content, &symbols);

    try std.testing.expect(symbols.get("User").?); // has []const u8
    try std.testing.expect(!symbols.get("CartRow").?); // scalar
    // fn-local (indented) structs ARE collected now — b17 uses the table to
    // skip named scalar row types declared inside service functions.
    try std.testing.expect(symbols.get("Local").?);
    // Unclosed struct must not crash or leak the pending name.
    try std.testing.expect(symbols.get("Unclosed") == null);
}

test "audit rules config disables rules" {
    const allocator = std.testing.allocator;
    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);
    try cfg.disabled.put(try allocator.dupe(u8, "b4"), {});
    try cfg.disabled.put(try allocator.dupe(u8, "b9"), {});

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }
    try lintFile(allocator, "api.zig", "const auth = @ptrCast(@alignCast(ctx.user_data));\n", "src/modules/x/api.zig", &cfg, &violations);
    try lintFile(allocator, "api.zig", "const auth = ctx.getHeader(\"Authorization\");\n", "src/modules/x/api.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);
}

test "audit line-level ignore comment suppresses that line's violations" {
    const allocator = std.testing.allocator;
    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    // Line with `// audit: ignore b10` — the swallowed-error catch is exempt.
    try lintFile(allocator, "service.zig", "client.exec(sql, &.{}) " ++ empty_catch_needle ++ "; // audit: ignore b10\n", "src/modules/x/service.zig", &cfg, &violations);
    // Same pattern without the marker still reports.
    try lintFile(allocator, "service.zig", "client.exec(sql, &.{}) " ++ empty_catch_needle ++ ";\n", "src/modules/x/service.zig", &cfg, &violations);
    // Bare `// audit: ignore` ignores every rule on that line.
    try lintFile(allocator, "service.zig", "client.exec(sql, &.{}) " ++ empty_catch_needle ++ "; // audit: ignore\n", "src/modules/x/service.zig", &cfg, &violations);

    var rules = std.StringHashMap(usize).init(allocator);
    defer rules.deinit();
    for (violations.items) |v| {
        const gop = try rules.getOrPut(v.rule);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), rules.get("b10").?);
}

test "audit b27 flags sqlx beginTx without errdefer rollback" {
    const allocator = std.testing.allocator;
    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    try lintFile(allocator, "service.zig", "var tx = try db.beginTx();\ntry tx.exec(\"UPDATE t SET a = ?\", &.{.{ .int = 1 }});\ntry tx.commit();\n", "src/modules/x/service.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 1), violations.items.len);
    try std.testing.expectEqualStrings("b27", violations.items[0].rule);
    try std.testing.expect(std.mem.indexOf(u8, violations.items[0].message, "withTx") != null);
    for (violations.items) |*v| v.deinit(allocator);
    violations.clearRetainingCapacity();

    try lintFile(allocator, "service.zig", "var tx = try db.beginTx();\nerrdefer tx.rollback() catch |err| std.log.debug(\"rollback: {}\", .{err});\ntry tx.commit();\n", "src/modules/x/service.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);

    try lintFile(allocator, "service.zig", "try backend.withTx(.{}, u64, struct { fn run(tx: *Tx) !u64 { return 1; } }.run);\n", "src/modules/x/service.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);
}

test "audit b27/b28 cover shard files and keep zent/sqlx hints and exemptions separate" {
    const allocator = std.testing.allocator;
    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    // Shard service_orders.zig with zent_layer.beginTx() -> b28 (never b27).
    try lintFile(allocator, "service_orders.zig", "pub fn f() !void {\n    var tx = try zent_layer.beginTx();\n    defer tx.deinit();\n    try tx.commit();\n}\n", "src/modules/shop/service_orders.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 1), violations.items.len);
    try std.testing.expectEqualStrings("b28", violations.items[0].rule);
    try std.testing.expect(std.mem.indexOf(u8, fixHint("b28"), "backend.withTx(ctx") == null);
    try std.testing.expect(std.mem.indexOf(u8, fixHint("b28"), "deinit") != null);
    for (violations.items) |*v| v.deinit(allocator);
    violations.clearRetainingCapacity();

    // Same-line // audit: ignore b28 suppresses b28 only, not b27 on another line.
    try lintFile(allocator, "service_orders.zig", "var a = try zent_layer.beginTx(); // audit: ignore b28 legacy manual cleanup\nvar b = try db.beginTx();\n", "src/modules/shop/service_orders.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 1), violations.items.len);
    try std.testing.expectEqualStrings("b27", violations.items[0].rule);
    for (violations.items) |*v| v.deinit(allocator);
    violations.clearRetainingCapacity();

    // Comment line and test file are not flagged.
    try lintFile(allocator, "service_orders.zig", "/// Caller must call beginTx() first\n// zent_layer.beginTx();\n", "src/modules/shop/service_orders.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);
    try lintFile(allocator, "service_test.zig", "var tx = try db.beginTx();\n", "src/modules/shop/service_test.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);
}

test "audit b29 flags dupe catch literal but not try or ignored line" {
    const allocator = std.testing.allocator;
    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    try lintFile(allocator, "mapper.zig", "const s = alloc.dupe(u8, src) catch \"\";\n", "src/modules/x/mapper.zig", &cfg, &violations);
    try lintFile(allocator, "mapper.zig", "const s2 = alloc.dupe(u8, src) catch .{};\n", "src/modules/x/mapper.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 2), violations.items.len);
    try std.testing.expectEqualStrings("b29", violations.items[0].rule);
    for (violations.items) |*v| v.deinit(allocator);
    violations.clearRetainingCapacity();

    try lintFile(allocator, "mapper.zig", "const ok = try alloc.dupe(u8, src);\nconst ok2 = alloc.dupe(u8, src) catch \"\"; // audit: ignore b29 fixed label\n", "src/modules/x/mapper.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);
}

test "audit b30/b31 advisory warnings never block baseline pass" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    try lintFile(allocator, "persistence_orders.zig", "var q = client.user.Query();\nvar page = try q.paged(1, 20);\n", "src/modules/shop/persistence_orders.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 1), violations.items.len);
    try std.testing.expectEqualStrings("b30", violations.items[0].rule);
    try std.testing.expectEqual(Severity.warning, violations.items[0].severity);

    // Blocking-only baseline compare ignores warnings: pass stays true even
    // when no baseline file exists.
    const blocking_items = try blockingSlice(allocator, violations.items);
    defer allocator.free(blocking_items);
    try std.testing.expectEqual(@as(usize, 0), blocking_items.len);
    const base = try compareBaseline(io, allocator, "/nonexistent/audit-baseline.json", blocking_items);
    try std.testing.expectEqual(@as(usize, 0), base.added);
    const json = try buildJsonString(allocator, ".", 0, 0, violations.items, base);
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"pass\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"severity\":\"warning\"") != null);
    for (violations.items) |*v| v.deinit(allocator);
    violations.clearRetainingCapacity();

    // ORDER BY present -> no b30; explicit ignore also suppresses.
    try lintFile(allocator, "persistence_orders.zig", "try q.apply(zent.codegen.QueryOptions{ .order_by = &.{sql.OrderAsc(\"id\")} });\nvar page = try q.paged(1, 20);\n", "src/modules/shop/persistence_orders.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);
    try lintFile(allocator, "persistence_orders.zig", "var page = try q.paged(1, 20); // audit: ignore b30 legacy order from caller\n", "src/modules/shop/persistence_orders.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);

    // Guarded write discard -> b31 warning; PK-only update not flagged.
    try lintFile(allocator, "service_cas.zig", "_ = try u.Where(.{p.statusEQ(.{ .int = 1 })}).Save();\n", "src/modules/shop/service_cas.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 1), violations.items.len);
    try std.testing.expectEqualStrings("b31", violations.items[0].rule);
    try std.testing.expectEqual(Severity.warning, violations.items[0].severity);
    for (violations.items) |*v| v.deinit(allocator);
    violations.clearRetainingCapacity();

    try lintFile(allocator, "service_pk.zig", "_ = try u.Where(.{p.idEQ(.{ .int = 1 })}).Save();\n", "src/modules/shop/service_pk.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);
}

test "audit line-level ignore covers b8 and multiline SQL b3" {
    const allocator = std.testing.allocator;
    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    // #45: b8 is emitted before the old prior_count snapshot, so same-line
    // `// audit: ignore b8` must now suppress it.
    try lintFile(allocator, "service.zig", "const b = @import(\"../b/private.zig\"); // audit: ignore b8\n", "src/modules/a/service.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);
    try lintFile(allocator, "service.zig", "const b = @import(\"../b/private.zig\");\n", "src/modules/a/service.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 1), violations.items.len);
    try std.testing.expectEqualStrings("b8", violations.items[0].rule);
    for (violations.items) |*v| v.deinit(allocator);
    violations.clearRetainingCapacity();

    // #46: a Zig `\\` multiline SQL line cannot hold a `//` comment, so
    // `-- audit: ignore b3` (a real SQL comment) exempts that exact line.
    // Use a non-format, non-comparison literal so b3 still fires without ignore.
    try lintFile(allocator, "persistence.zig", "const sql =\n    \\\\ SELECT 'legacy' FROM t -- audit: ignore b3\n;\n", "src/modules/x/persistence.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);
    // An ordinary SQL comment must never suppress the finding.
    try lintFile(allocator, "persistence.zig", "const sql =\n    \\\\ SELECT 'legacy' FROM t -- note\n;\n", "src/modules/x/persistence.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 1), violations.items.len);
    try std.testing.expectEqualStrings("b3", violations.items[0].rule);
}

test "audit b10 flags empty catch bodies that open on a later line" {
    const allocator = std.testing.allocator;
    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    // `catch {` … `};` — the brace opens on the catch line.
    try lintFile(allocator, "service.zig", "client.exec(sql, &.{}) catch {\n};\n", "src/modules/x/service.zig", &cfg, &violations);
    // `catch` … `{};` — no brace at all on the catch line.
    try lintFile(allocator, "service.zig", "client.exec(sql, &.{}) catch\n    {};\n", "src/modules/x/service.zig", &cfg, &violations);
    // `catch |err|` … `{};` — capture on the catch line, body below.
    try lintFile(allocator, "service.zig", "client.exec(sql, &.{}) catch |err|\n    {};\n", "src/modules/x/service.zig", &cfg, &violations);
    // Negative — a body with content on the next line is not empty.
    try lintFile(allocator, "service.zig", "client.exec(sql, &.{}) catch |err| {\n    std.log.warn(\"{s}\", .{@errorName(err)});\n};\n", "src/modules/x/service.zig", &cfg, &violations);
    // Negative — `errdefer` best-effort cleanup stays exempt across lines.
    try lintFile(allocator, "service.zig", "errdefer conn.close(io) catch {\n};\n", "src/modules/x/service.zig", &cfg, &violations);
    // Trailing `,` instead of `;` — a switch arm / initializer list. The body is
    // still empty, so this must be flagged too (it used to read as "other").
    try lintFile(allocator, "service.zig", "client.exec(sql, &.{}) " ++ empty_catch_needle ++ ",\n", "src/modules/x/service.zig", &cfg, &violations);
    try lintFile(allocator, "service.zig", "client.exec(sql, &.{}) catch\n    {},\n", "src/modules/x/service.zig", &cfg, &violations);

    var b10: usize = 0;
    for (violations.items) |v| {
        if (std.mem.eql(u8, v.rule, "b10")) b10 += 1;
    }
    try std.testing.expectEqual(@as(usize, 5), b10);
}

test "audit b3 covers CTE/pragma/truncate without flagging constant comparisons" {
    const allocator = std.testing.allocator;
    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    // WITH (CTE) was never checked before.
    try lintFile(allocator, "persistence.zig", "const q = a.print( \"WITH t AS (SELECT 1) SELECT * FROM t WHERE n = '{s}'\", .{n});\n", "src/modules/x/persistence.zig", &cfg, &violations);
    // PRAGMA and TRUNCATE likewise.
    try lintFile(allocator, "persistence.zig", "const q = a.print( \"PRAGMA table_info('{s}')\", .{t});\n", "src/modules/x/persistence.zig", &cfg, &violations);
    try lintFile(allocator, "persistence.zig", "const q = a.print( \"TRUNCATE TABLE t WHERE k = '{s}'\", .{k});\n", "src/modules/x/persistence.zig", &cfg, &violations);
    // Positive — a concatenated literal is injectable.
    try lintFile(allocator, "persistence.zig", "const q = \"SELECT * FROM t WHERE a = '\" ++ a ++ \"'\";\n", "src/modules/x/persistence.zig", &cfg, &violations);
    // Negative — `withContext` is not a CTE (word-boundary match).
    try lintFile(allocator, "persistence.zig", "const v = withContext(\"x\");\n", "src/modules/x/persistence.zig", &cfg, &violations);
    // Negative — constant comparisons only.
    try lintFile(allocator, "persistence.zig", "SELECT * FROM t WHERE a = 'b' AND c = 'd'\n", "src/modules/x/persistence.zig", &cfg, &violations);

    var b3: usize = 0;
    for (violations.items) |v| {
        if (std.mem.eql(u8, v.rule, "b3")) b3 += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), b3);
}

test "audit b17 resolves each allocation point on its own" {
    const allocator = std.testing.allocator;
    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    // Two owned rows in one fn, only `p` freed: the old per-fn rule saw a
    // `freeScanned` in the fn and cleared both.
    try lintFile(allocator, "service.zig", "pub fn two(self: *@This(), id: i64) !void {\n" ++
        "    const p = try self.db.queryRow(model.Product, \"SELECT * FROM products WHERE id = ?\", &.{.{ .int = id }});\n" ++
        "    defer freeScanned(self.allocator, model.Product, p);\n" ++
        "    const q = try self.db.queryRow(model.Product, \"SELECT * FROM products WHERE id = ?\", &.{.{ .int = id }});\n" ++
        "    _ = q;\n" ++
        "}\n", "src/modules/x/service.zig", &cfg, &violations);
    // Negative control — both allocations are freed.
    try lintFile(allocator, "service.zig", "pub fn both(self: *@This(), id: i64) !void {\n" ++
        "    const p = try self.db.queryRow(model.Product, \"SELECT * FROM products WHERE id = ?\", &.{.{ .int = id }});\n" ++
        "    defer freeScanned(self.allocator, model.Product, p);\n" ++
        "    const q = try self.db.queryRow(model.Product, \"SELECT * FROM products WHERE id = ?\", &.{.{ .int = id }});\n" ++
        "    defer freeScanned(self.allocator, model.Product, q);\n" ++
        "}\n", "src/modules/x/service.zig", &cfg, &violations);

    var b17: usize = 0;
    for (violations.items) |v| {
        if (std.mem.eql(u8, v.rule, "b17")) b17 += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), b17);
}

test "audit b25 flags inline allocations handed to a fallible append/put" {
    const allocator = std.testing.allocator;
    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    // b25 — the dupe is built inside the fallible call's argument list.
    try lintFile(allocator, "service.zig", "pub fn f(self: *@This(), allocator: std.mem.Allocator, s: []const u8) !void {\n    try self.items.append(allocator, try allocator.dupe(u8, s));\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b25 — same shape for a map put (self.allocator spelling, current
    // `Allocator.print` — the 0.17 spelling of the pair this rule watches).
    try lintFile(allocator, "service.zig", "pub fn g(self: *@This(), k: []const u8, v: V) !void {\n    try self.map.put(self.allocator, try self.allocator.print(\"{s}\", .{k}), v);\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b25 negative — the deprecated `std.fmt.allocPrint(allocator, …)` spelling
    // in argument position is deliberately *not* this needle: the rule keys on
    // `try <allocator>.<call>(`, and there the allocator is the receiver, not
    // an argument. Kept as a case so nobody "fixes" the rule into matching the
    // receiver-less shape by accident.
    try lintFile(allocator, "service.zig", "pub fn g2(self: *@This(), k: []const u8, v: V) !void {\n    try self.map.put(self.allocator, try std.fmt.allocPrint(self.allocator, \"{s}\", .{k}), v);\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b25 negative — the fixed form: a local with its own guard, append last.
    try lintFile(allocator, "service.zig", "pub fn h(self: *@This(), allocator: std.mem.Allocator, s: []const u8) !void {\n    const copy = try allocator.dupe(u8, s);\n    errdefer allocator.free(copy);\n    try self.items.append(allocator, copy);\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b25 negative — the consuming helpers are not spelled `.append(` / `.put(`,
    // and neither is a plain value append.
    try lintFile(allocator, "service.zig", "pub fn i(self: *@This(), allocator: std.mem.Allocator, s: []const u8) !void {\n    try appendEntry(allocator, &self.entries, s, .approved, \"\");\n    try skill.putJsonField(allocator, &self.out, \"k\", .{ .string = s });\n    try self.items.append(allocator, s);\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    // b25 negative — a `put` whose FIRST argument is the inline allocation is a
    // different shape (the map's own key contract); not this rule's needle.
    try lintFile(allocator, "service.zig", "pub fn j(self: *@This(), k: []const u8, v: []const u8) !void {\n    try self.map.put(try self.allocator.dupe(u8, k), try self.allocator.dupe(u8, v));\n}\n", "src/modules/x/service.zig", &cfg, &violations);

    var b25: usize = 0;
    for (violations.items) |v| {
        if (std.mem.eql(u8, v.rule, "b25")) b25 += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), b25);
}

test "audit parseArgs: OOM replacing the positional dir frees exactly one pointer" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(allocator: std.mem.Allocator) !void {
            const cli = try parseArgs(allocator, &.{"lib"});
            defer {
                allocator.free(cli.dir);
                allocator.free(cli.base_modules);
            }
            try std.testing.expectEqualStrings("lib", cli.dir);
        }
    }.check, .{});
}

test "audit parseArgs: extra positional dir is a usage error" {
    try std.testing.expectError(error.CliUsage, parseArgs(std.testing.allocator, &.{ "src", "lib" }));
}

test "audit loadRuleConfig: disabled keys survive an injected OOM" {
    // `disabled` holds its keys as separate allocations, so `RuleConfig.deinit`
    // is the only thing that releases them — a key built inside the `put`
    // argument list is stranded whenever the map refuses the entry. The rules
    // file below has three disabled rules, so the failing `put` is not the
    // first ones: everything read before the failure has to come back out.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(allocator: std.mem.Allocator) !void {
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
            defer allocator.free(dir);
            try tmp.dir.createDirPath(io, ".zmodu");
            try tmp.dir.writeFile(io, .{
                .sub_path = ".zmodu/rules.json",
                .data = "{\"max_deps\":8,\"disabled\":[\"b3\",\"b9\",\"a0\"]}",
            });

            var cfg = try loadRuleConfig(io, allocator, dir);
            defer cfg.deinit(allocator);
            try std.testing.expectEqual(@as(usize, 8), cfg.max_deps);
            try std.testing.expect(cfg.disabled.contains("a0"));
            try std.testing.expect(cfg.disabled.contains("b9"));
        }
    }.check, .{});
}

test "audit compareBaseline: baseline keys survive an injected OOM" {
    // Two baseline entries and one current violation: the failing allocation can
    // land on the second `put` of either map, after a key has already been
    // handed over. Both maps free their keys through a `defer`, which cannot
    // see a copy that a refused `put` never took ownership of.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(allocator: std.mem.Allocator) !void {
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
            defer allocator.free(dir);
            try tmp.dir.createDirPath(io, ".zmodu");
            try tmp.dir.writeFile(io, .{
                .sub_path = ".zmodu/audit-baseline.json",
                .data = "{\"items\":[{\"rule\":\"b3\",\"file\":\"src/modules/x/service.zig\",\"line\":12}," ++
                    "{\"rule\":\"b9\",\"file\":\"src/modules/y/api.zig\",\"line\":3}]}",
            });

            const path = try std.fs.path.join(allocator, &.{ dir, ".zmodu", "audit-baseline.json" });
            defer allocator.free(path);

            var violations = std.ArrayList(Violation).empty;
            defer {
                for (violations.items) |*v| v.deinit(allocator);
                violations.deinit(allocator);
            }
            {
                // Block scope on purpose: these guards must be disarmed once the
                // list owns the strings, or the `defer` above double-frees them.
                const file = try allocator.dupe(u8, "src/modules/x/service.zig");
                errdefer allocator.free(file);
                const message = try allocator.dupe(u8, "suppressed by baseline");
                errdefer allocator.free(message);
                try violations.append(allocator, .{
                    .rule = "b3",
                    .file = file,
                    .line = 12,
                    .message = message,
                });
            }

            const res = try compareBaseline(io, allocator, path, violations.items);
            try std.testing.expectEqual(@as(usize, 0), res.added);
            try std.testing.expectEqual(@as(usize, 1), res.suppressed);
            try std.testing.expectEqual(@as(usize, 1), res.removed);
        }
    }.check, .{});
}

test "audit b24 catches weak entropy before randomSecure and ignores comments/strings" {
    const allocator = std.testing.allocator;
    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    // Weak call BEFORE randomSecure on the same line must still fire.
    try lintFile(allocator, "service.zig", "std.Io.random(io, &a); try std.Io.randomSecure(io, &b);\n", "src/modules/x/service.zig", &cfg, &violations);
    // Trailing comment mentioning weak entropy must NOT fire.
    try lintFile(allocator, "service.zig", "try std.Io.randomSecure(io, &b); // replaced std.Io.random(io, &b)\n", "src/modules/x/service.zig", &cfg, &violations);
    // String literal mentioning weak entropy must NOT fire.
    try lintFile(allocator, "service.zig", "const msg = \"never call std.Io.random(io, &b)\";\n", "src/modules/x/service.zig", &cfg, &violations);
    // Escaped backslash before closing quote must not hide code after the string.
    try lintFile(allocator, "service.zig", "const sep = \"\\\\\"; std.Io.random(io, &a);\n", "src/modules/x/service.zig", &cfg, &violations);

    var b24: usize = 0;
    for (violations.items) |v| {
        if (std.mem.eql(u8, v.rule, "b24")) b24 += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), b24);
}

test "audit b10 handles whitespace braces, trailing comments, and CRLF ignore markers" {
    const allocator = std.testing.allocator;
    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    // Whitespace inside empty braces + trailing comment containing "rollback" must still fire.
    try lintFile(allocator, "service.zig", "client.exec(sql, &.{}) catch { }; // rollback later\r\n", "src/modules/x/service.zig", &cfg, &violations);
    // CRLF ignore marker must suppress cleanly.
    try lintFile(allocator, "service.zig", "client.exec(sql, &.{}) catch { }; // audit: ignore b10\r\n", "src/modules/x/service.zig", &cfg, &violations);
    // Ignore marker inside a string literal must NOT suppress a real violation.
    try lintFile(allocator, "service.zig", "const s = \"// audit: ignore b10\"; client.exec(sql, &.{}) catch |e| { };\n", "src/modules/x/service.zig", &cfg, &violations);

    var b10: usize = 0;
    for (violations.items) |v| {
        if (std.mem.eql(u8, v.rule, "b10")) b10 += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), b10);
}

test "audit buildJsonString and writeBaseline escape quotes, backslashes, and control chars" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }
    // b26 message itself embeds double quotes (`"code":0`); file includes backslash + control char.
    try pushViolation(&violations, allocator, "b26", "src\\mod\\\"a\"\x07.zig", 4, "err \"code\":0\nnext", .{});

    const json = try buildJsonString(allocator, "dir\"\\x", 0, 1, violations.items, .{ .added = 1, .suppressed = 0, .removed = 0 });
    defer allocator.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("dir\"\\x", parsed.value.object.get("dir").?.string);
    const first = parsed.value.object.get("violations").?.array.items[0].object;
    try std.testing.expectEqualStrings("src\\mod\\\"a\"\x07.zig", first.get("file").?.string);
    try std.testing.expectEqualStrings("err \"code\":0\nnext", first.get("message").?.string);
    try std.testing.expect(first.get("fix_hint") != null);
    try std.testing.expect(std.mem.indexOf(u8, fixHint("b3"), "data.scopedQuery") != null);
    try std.testing.expect(std.mem.indexOf(u8, fixHint("b3"), "QueryBuilder.apply") != null);
    try std.testing.expect(std.mem.indexOf(u8, fixHint("b27"), "withTx") != null);

    const dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir);
    const base_path = try std.fs.path.join(allocator, &.{ dir, ".zmodu", "audit-baseline.json" });
    defer allocator.free(base_path);
    try writeBaseline(io, allocator, base_path, violations.items);
    const res = try compareBaseline(io, allocator, base_path, violations.items);
    try std.testing.expectEqual(@as(usize, 0), res.added);
    try std.testing.expectEqual(@as(usize, 1), res.suppressed);
}

test "audit baseline content hash survives line shifts and partial --files preserves others (#51)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/shop");
    const code = "pub fn demo() void {\n    foo() catch {};\n}\nfn foo() !void {}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/service_a.zig", .data = code });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/service_b.zig", .data = code });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const dir = path_buf[0..dir_len];
    const baseline_path = try std.fs.path.join(allocator, &.{ dir, ".zmodu", "audit-baseline.json" });
    defer allocator.free(baseline_path);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }
    for ([_][]const u8{ "src/modules/shop/service_a.zig", "src/modules/shop/service_b.zig" }) |file| {
        const owned_file = try allocator.dupe(u8, file);
        const owned_msg = try allocator.dupe(u8, "empty catch");
        try violations.append(allocator, .{ .rule = "b10", .file = owned_file, .line = 2, .message = owned_msg });
    }
    try writeBaselineScoped(io, allocator, baseline_path, dir, violations.items, &.{});

    // Prepend a comment line to BOTH files -> line numbers shift by 1.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/service_a.zig", .data = "// top comment\n" ++ code });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/service_b.zig", .data = "// top comment\n" ++ code });
    for (violations.items) |*v| v.line = 3;
    const after = try compareBaseline(io, allocator, baseline_path, violations.items);
    try std.testing.expectEqual(@as(usize, 0), after.added);
    try std.testing.expectEqual(@as(usize, 2), after.suppressed);
    try std.testing.expectEqual(@as(usize, 0), after.removed);

    // Partial update of only file A must keep file B's baseline entry.
    try writeBaselineScoped(io, allocator, baseline_path, dir, violations.items[0..1], &.{"src/modules/shop/service_a.zig"});
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, baseline_path, allocator, .limited(1 << 20));
    defer allocator.free(raw);
    try std.testing.expect(std.mem.indexOf(u8, raw, "service_b.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "\"hash\"") != null);

    // Filtered evaluateBaseline only reports added for target files.
    var only_ev = try evaluateBaseline(io, allocator, baseline_path, dir, violations.items, &.{"src/modules/shop/service_a.zig"});
    defer only_ev.deinit();
    try std.testing.expectEqual(@as(usize, 0), only_ev.result.added);
}

test "audit b3 format literals, b27 multiline errdefer and rules.json severity (#54)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }
    const clear = struct {
        fn go(v: *std.ArrayList(Violation), a: std.mem.Allocator) void {
            for (v.items) |*x| x.deinit(a);
            v.clearRetainingCapacity();
        }
    }.go;

    // Known PG format/metadata args are exempt by default.
    try lintFile(allocator, "persistence.zig", "SELECT to_char(NOW(), 'YYYY-MM-DD') AS d\n" ++
        "SELECT TO_CHAR(generate_series, 'YYYY-MM') FROM g\n" ++
        "SELECT to_date(col, 'YYYYMMDD'), to_timestamp(col2, 'YYYY-MM-DD HH24:MI:SS')\n" ++
        "SELECT string_agg(name, ',') FROM t\n" ++
        "SELECT date_trunc('day', ts), extract('month' from ts) FROM t\n" ++
        "SELECT to_regclass('public.users')\n", "src/modules/x/persistence.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);

    // Still flagged: format literal in data arg position, interpolation/concat, non-format literal on same line.
    try lintFile(allocator, "persistence.zig", "SELECT to_timestamp('2024-01-01', 'YYYY-MM-DD')\n" ++
        "const h = a.print(\"SELECT to_char(NOW(), '{s}')\", .{fmt});\n" ++
        "const i = \"SELECT date_trunc('day', ts) FROM t WHERE k = '\" ++ k ++ \"'\";\n" ++
        "SELECT to_char(NOW(), 'HH24:MI'), 'extra'\n", "src/modules/x/persistence.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 4), violations.items.len);
    clear(&violations, allocator);

    // Config opt-out turns format-literal exemption back off.
    cfg.b3_allow_format_literals = false;
    try lintFile(allocator, "persistence.zig", "SELECT to_char(NOW(), 'YYYY-MM-DD')\n", "src/modules/x/persistence.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 1), violations.items.len);
    clear(&violations, allocator);
    cfg.b3_allow_format_literals = true;

    // b27: multiline errdefer block is recognized.
    try lintFile(allocator, "service.zig", "pub fn ok(backend: data.SqlxBackend) !void {\n" ++
        "    var t = try backend.beginTx();\n" ++
        "    errdefer {\n        t.rollback() catch {};\n    }\n" ++
        "    _ = try t.exec(\"UPDATE t SET x = 1\", &.{});\n" ++
        "    try t.commit();\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);

    // b27: errdefer beyond 12 lines (before commit, same block) is recognized.
    var long_src = std.ArrayList(u8).empty;
    defer long_src.deinit(allocator);
    try long_src.appendSlice(allocator, "pub fn ok2(backend: data.SqlxBackend) !void {\n    var t = try backend.beginTx();\n");
    for (0..16) |_| try long_src.appendSlice(allocator, "    try prepareStep();\n");
    try long_src.appendSlice(allocator, "    errdefer t.rollback() catch |err| std.log.warn(\"{}\", .{err});\n    try t.commit();\n}\n");
    try lintFile(allocator, "service.zig", long_src.items, "src/modules/x/service.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);

    // b27: inner nested-scope errdefer must NOT protect outer tx; commit before errdefer stops scan.
    try lintFile(allocator, "service.zig", "pub fn bad1(backend: data.SqlxBackend) !void {\n" ++
        "    var t = try backend.beginTx();\n" ++
        "    if (t.id > 0) {\n        errdefer t.rollback() catch {};\n    }\n" ++
        "    try t.commit();\n}\n" ++
        "pub fn bad2(backend: data.SqlxBackend) !void {\n" ++
        "    var t = try backend.beginTx();\n" ++
        "    try t.commit();\n" ++
        "    errdefer t.rollback() catch {};\n}\n", "src/modules/x/service.zig", &cfg, &violations);
    var b27_count: usize = 0;
    for (violations.items) |v| if (std.mem.eql(u8, v.rule, "b27")) {
        b27_count += 1;
    };
    try std.testing.expectEqual(@as(usize, 2), b27_count);
    clear(&violations, allocator);

    // rules.json: nested rules config for allow_format_literals, enabled, severity warn.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".zmodu");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".zmodu/rules.json",
        .data = "{\"rules\":{\"b3\":{\"allow_format_literals\":false},\"b22\":{\"severity\":\"warn\"},\"b27\":{\"enabled\":false}}}",
    });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir);
    var rc2 = try loadRuleConfig(io, allocator, dir);
    defer rc2.deinit(allocator);
    try std.testing.expect(!rc2.b3_allow_format_literals);
    try std.testing.expect(rc2.disabled.contains("b27"));
    try std.testing.expect(!rc2.disabled.contains("b22"));

    try pushViolation(&violations, allocator, "b22", "src/modules/x/api.zig", 3, "tenant from query", .{});
    try pushViolation(&violations, allocator, "b10", "src/modules/x/service.zig", 4, "empty catch", .{});
    applyRuleSeverity(&rc2, violations.items);
    const blk = try blockingSlice(allocator, violations.items);
    defer allocator.free(blk);
    try std.testing.expectEqual(@as(usize, 1), blk.len);
    try std.testing.expectEqualStrings("b10", blk[0].rule);
}

test "audit --new-only / --files parsing and filter behavior (#51)" {
    const allocator = std.testing.allocator;
    const cli = try parseArgs(allocator, &.{ "--new-only", "--files", "a.zig, ./src/modules/b/service.zig", "--files", "src/modules/c" });
    defer {
        allocator.free(cli.dir);
        for (cli.base_modules) |b| allocator.free(b);
        allocator.free(cli.base_modules);
        for (cli.files) |f| allocator.free(f);
        allocator.free(cli.files);
    }
    try std.testing.expect(cli.new_only);
    try std.testing.expectEqual(@as(usize, 3), cli.files.len);
    try std.testing.expect(!fileInFilter("src/modules/a/other.zig", cli.files));
    try std.testing.expect(fileInFilter("src/modules/b/service.zig", cli.files));
    try std.testing.expect(fileInFilter("src/modules/c/api.zig", cli.files));
    try std.testing.expect(!fileInFilter("src/modules/d/service.zig", cli.files));

    // Missing --files argument returns CliUsage without leaking partial lists.
    try std.testing.expectError(error.CliUsage, parseArgs(allocator, &.{ "--files", "a.zig", "--files" }));
}

test "auditSummaryJson returns only new blocking findings after baseline (#55)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/shop");
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/modules/shop/module.zig",
        .data = "pub const info = .{ .name = \"shop\", .description = \"shop\", .dependencies = &.{} };\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/modules/shop/service.zig",
        .data = "pub fn f() void { foo() catch {}; }\nfn foo() !void {}\n",
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const dir = path_buf[0..dir_len];

    // Before baseline: the empty catch (b10) is new; summary is capped but accurate.
    const j1 = try auditSummaryJson(io, allocator, dir, 20);
    defer allocator.free(j1);
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, j1, .{});
        defer parsed.deinit();
        try std.testing.expect(!parsed.value.object.get("pass").?.bool);
        try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("new_count").?.integer);
        try std.testing.expectEqual(@as(usize, 1), parsed.value.object.get("items").?.array.items.len);
    }

    // Write baseline via run(-u): subsequent summary has new_count 0 and empty items.
    try std.testing.expectEqual(@as(u8, 0), run(io, allocator, &.{ "-u", dir }));
    const j2 = try auditSummaryJson(io, allocator, dir, 20);
    defer allocator.free(j2);
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, j2, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("pass").?.bool);
        try std.testing.expectEqual(@as(i64, 0), parsed.value.object.get("new_count").?.integer);
        try std.testing.expectEqual(@as(usize, 0), parsed.value.object.get("items").?.array.items.len);
    }
}

test "audit b22 superadmin guard / target param advisory and b32/b33 tenant checks (#53)" {
    const allocator = std.testing.allocator;
    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    // Superadmin-guarded tenantId query -> advisory warning, not blocking.
    try lintFile(allocator, "api.zig", "pub fn allTenants(ctx: *http.Context) !void {\n" ++
        "    const tid = ctx.queryInt(i64, \"tenantId\", 0);\n" ++
        "    try requireSuperAdmin(ctx);\n" ++
        "    _ = tid;\n}\n", "src/modules/x/api.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 1), violations.items.len);
    try std.testing.expectEqualStrings("b22", violations.items[0].rule);
    try std.testing.expectEqual(Severity.warning, violations.items[0].severity);
    for (violations.items) |*v| v.deinit(allocator);
    violations.clearRetainingCapacity();

    // Target ?userId= lookup -> advisory, not blocking.
    try lintFile(allocator, "api.zig", "const target = ctx.queryInt(i64, \"userId\", 0);\n", "src/modules/x/api.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 1), violations.items.len);
    try std.testing.expectEqual(Severity.warning, violations.items[0].severity);
    for (violations.items) |*v| v.deinit(allocator);
    violations.clearRetainingCapacity();

    // b32 unscoped UPDATE by id on tenant table -> blocking b32; with tenant_id or global marker -> none.
    var tt = [_]tenant_audit.TenantTable{.{ .name = @constCast("member_user"), .tenant_col = @constCast("tenant_id") }};
    cfg.tenant_tables = tt[0..];
    try lintFile(allocator, "persistence.zig", "UPDATE member_user SET name = ? WHERE id = ?\n" ++
        "UPDATE member_user SET name = ? WHERE id = ? AND tenant_id = ?\n" ++
        "DELETE FROM member_user WHERE id = ? -- tenant: global system purge\n" ++
        "SELECT * FROM member_user WHERE id = ?\n", "src/modules/member/persistence.zig", &cfg, &violations);
    var b32_block: usize = 0;
    var b32_warn: usize = 0;
    for (violations.items) |v| {
        if (std.mem.eql(u8, v.rule, "b32") and v.severity == .blocking) b32_block += 1;
        if (std.mem.eql(u8, v.rule, "b32") and v.severity == .warning) b32_warn += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), b32_block);
    try std.testing.expectEqual(@as(usize, 0), b32_warn);
    for (violations.items) |*v| v.deinit(allocator);
    violations.clearRetainingCapacity();

    // Multi-line SQL with tenant_id on next line must not false-positive b32.
    try lintFile(allocator, "persistence.zig", "    \\\\ UPDATE member_user SET deleted = 1\n" ++
        "    \\\\ WHERE id = ? AND tenant_id = ?\n", "src/modules/member/persistence.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);

    // Repo by-id advisory + b33 default-tenant-1 advisory.
    cfg.model_missing_sql_tenant = true;
    try lintFile(allocator, "persistence.zig", "const row = try self.repo.findById(id);\n" ++
        "fn getTenantId(ctx: *Ctx) i64 { return resolve(ctx) catch 1; }\n", "src/modules/member/persistence.zig", &cfg, &violations);
    var saw_b32w = false;
    var saw_b33w = false;
    for (violations.items) |v| {
        if (std.mem.eql(u8, v.rule, "b32") and v.severity == .warning) saw_b32w = true;
        if (std.mem.eql(u8, v.rule, "b33") and v.severity == .warning) saw_b33w = true;
    }
    try std.testing.expect(saw_b32w);
    try std.testing.expect(saw_b33w);
}

test "audit loadRuleConfig and compareBaseline handle negative ints and duplicate keys" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir);
    try tmp.dir.createDirPath(io, ".zmodu");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".zmodu/rules.json",
        .data = "{\"max_deps\":-5,\"disabled\":[\"b3\",\"b3\"]}",
    });
    var cfg = try loadRuleConfig(io, allocator, dir);
    defer cfg.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 5), cfg.max_deps);
    try std.testing.expect(cfg.disabled.contains("b3"));

    try tmp.dir.writeFile(io, .{
        .sub_path = ".zmodu/audit-baseline.json",
        .data = "{\"items\":[{\"rule\":\"b3\",\"file\":\"a.zig\",\"line\":-1},{\"rule\":\"b3\",\"file\":\"a.zig\",\"line\":2},{\"rule\":\"b3\",\"file\":\"a.zig\",\"line\":2}]}",
    });
    const base_path = try std.fs.path.join(allocator, &.{ dir, ".zmodu", "audit-baseline.json" });
    defer allocator.free(base_path);
    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }
    try pushViolation(&violations, allocator, "b3", "a.zig", 2, "dup1", .{});
    try pushViolation(&violations, allocator, "b3", "a.zig", 2, "dup2", .{});
    const res = try compareBaseline(io, allocator, base_path, violations.items);
    try std.testing.expectEqual(@as(usize, 0), res.added);
    try std.testing.expectEqual(@as(usize, 2), res.suppressed);
}

test "audit scanner handles BOM, unterminated literals, isWriteCall EOL, and b11 fallthrough" {
    const allocator = std.testing.allocator;
    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);

    // isWriteCall with prefix+write_name right at end-of-line must not panic OOB.
    try std.testing.expect(!isWriteCall("const f = self.persistence.create"));

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }
    // UTF-8 BOM on line 1 must not hide file-scope HashMap (b20).
    try lintFile(allocator, "service.zig", "\xEF\xBB\xBFvar m = std.StringHashMap(u8).init(a);\n", "src/modules/x/service.zig", &cfg, &violations);
    // Unterminated string and unterminated `catch |` must not crash or skip later rules (b5).
    try lintFile(allocator, "api.zig", "const s = \"unterminated\nfoo() catch |x; sendFail(ctx, 500, \"e\");\n", "src/modules/x/api.zig", &cfg, &violations);

    var saw_b20 = false;
    var saw_b5 = false;
    for (violations.items) |v| {
        if (std.mem.eql(u8, v.rule, "b20")) saw_b20 = true;
        if (std.mem.eql(u8, v.rule, "b5")) saw_b5 = true;
    }
    try std.testing.expect(saw_b20);
    try std.testing.expect(saw_b5);
}

test "b11 flags exact `_ = err;` but not uses of err in discarded calls" {
    const allocator = std.testing.allocator;
    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);
    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    try std.testing.expect(discardsCatchCapture("    _ = err;", "err"));
    try std.testing.expect(!discardsCatchCapture("    _ = logFailure(\"x\", err);", "err"));
    try std.testing.expect(!discardsCatchCapture("    _ = error_count;", "err"));
    try std.testing.expect(!discardsCatchCapture("    _ =other_err;", "err"));

    try lintFile(
        allocator,
        "service.zig",
        "fn h() void {\n" ++
            "    foo() catch |err| {\n" ++
            "        _ = logFailure(\"x\", err);\n" ++
            "        _ = error_count;\n" ++
            "    };\n" ++
            "    bar() catch |err| {\n" ++
            "        _ = err;\n" ++
            "    };\n" ++
            "}\n",
        "src/modules/x/service.zig",
        &cfg,
        &violations,
    );

    var b11_count: usize = 0;
    for (violations.items) |v| {
        if (std.mem.eql(u8, v.rule, "b11")) b11_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), b11_count);
}

test "leftover batch4: audit rejects option-looking base-modules value" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.CliUsage, parseArgs(allocator, &.{ "--base-modules", "--json" }));
    try std.testing.expectError(error.CliUsage, parseArgs(allocator, &.{ "--base-modules", "--update" }));
}

fn resetRuleViolations(allocator: std.mem.Allocator, violations: *std.ArrayList(Violation)) void {
    for (violations.items) |*v| v.deinit(allocator);
    violations.clearRetainingCapacity();
}

fn countRuleViolations(items: []const Violation, rule: []const u8) usize {
    var n: usize = 0;
    for (items) |v| {
        if (std.mem.eql(u8, v.rule, rule)) n += 1;
    }
    return n;
}

test "audit b16 detects shard service writes, domain prefixes and zent Save, exempts tx param and withTx" {
    const allocator = std.testing.allocator;
    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    // Shard service_orders.zig: p.updateOrderStatus + self.persistence.createOrder without tx.
    try lintFile(allocator, "service_orders.zig",
        \\pub fn place(self: *@This(), p: *Repo, order_id: i64) !void {
        \\    _ = self;
        \\    try p.updateOrderStatus(order_id, 1);
        \\    try self.persistence.createOrder(order_id);
        \\}
        \\
    , "src/modules/order/service_orders.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 1), countRuleViolations(violations.items, "b16"));
    resetRuleViolations(allocator, &violations);

    // Same two writes inside a function receiving a caller-provided `tx` param -> no b16.
    const body_writes = "    try p.updateOrderStatus(order_id, 1);\n    try self.persistence.createOrder(order_id);\n}\n";
    const sigs = [_][]const u8{
        "pub fn place(tx: anytype, p: *Repo, order_id: i64) !void {\n",
        "pub fn place(tx : *Tx, p: *Repo, order_id: i64) !void {\n",
    };
    for (sigs) |sig| {
        const src = try std.mem.concat(allocator, u8, &.{ sig, body_writes });
        defer allocator.free(src);
        try lintFile(allocator, "service_orders.zig", src, "src/modules/order/service_orders.zig", &cfg, &violations);
        try std.testing.expectEqual(@as(usize, 0), countRuleViolations(violations.items, "b16"));
        resetRuleViolations(allocator, &violations);
    }

    // `ctx:` parameter must NOT be mistaken for `tx:` — still flags multi-write.
    try lintFile(allocator, "service_orders.zig",
        \\pub fn place(ctx: *Ctx, p: *Repo, order_id: i64) !void {
        \\    _ = ctx;
        \\    try p.updateOrderStatus(order_id, 1);
        \\    try self.persistence.createOrder(order_id);
        \\}
        \\
    , "src/modules/order/service_orders.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 1), countRuleViolations(violations.items, "b16"));
    resetRuleViolations(allocator, &violations);

    // zent builder Save() + SaveOne() without a transaction -> b16.
    try lintFile(allocator, "service_billing.zig",
        \\pub fn settle(self: *@This()) !void {
        \\    _ = self;
        \\    _ = try cb.Save();
        \\    _ = try ub.SaveOne();
        \\}
        \\
    , "src/modules/order/service_billing.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 1), countRuleViolations(violations.items, "b16"));
    resetRuleViolations(allocator, &violations);

    // zent Save() wrapped in backend.withTx -> transactional, no b16.
    try lintFile(allocator, "service_billing.zig",
        \\pub fn settle(self: *@This()) !void {
        \\    _ = self;
        \\    try backend.withTx(.{}, void, run);
        \\    _ = try cb.Save();
        \\    _ = try ub.SaveOne();
        \\}
        \\
    , "src/modules/order/service_billing.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 0), countRuleViolations(violations.items, "b16"));
    resetRuleViolations(allocator, &violations);

    // Test shard files are not service production files.
    try lintFile(allocator, "service_test.zig",
        \\pub fn f(p: *Repo) !void {
        \\    try p.updateOrderStatus(1, 1);
        \\    try p.updateOrderStatus(2, 1);
        \\}
        \\
    , "src/modules/order/service_test.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 0), countRuleViolations(violations.items, "b16"));
}

test "audit b18 and b12 cover service and persistence shard files" {
    const allocator = std.testing.allocator;
    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    const pseudo_tx =
        \\pub fn pay(self: *@This()) !void {
        \\    _ = self;
        \\    var t = try self.client.beginTx();
        \\    errdefer t.rollback() catch {};
        \\    _ = self.db.exec("UPDATE orders SET paid = 1", &.{});
        \\    try t.commit();
        \\}
        \\
    ;
    for ([_][]const u8{ "service_orders.zig", "persistence_orders.zig" }) |fname| {
        const rel = try std.fs.path.join(allocator, &.{ "src/modules/order", fname });
        defer allocator.free(rel);
        try lintFile(allocator, fname, pseudo_tx, rel, &cfg, &violations);
        try std.testing.expectEqual(@as(usize, 1), countRuleViolations(violations.items, "b18"));
        try std.testing.expectEqual(@as(usize, 0), countRuleViolations(violations.items, "b27"));
        resetRuleViolations(allocator, &violations);
    }

    // Pure CRUD passthrough in service_orders.zig -> b12.
    try lintFile(allocator, "service_orders.zig",
        \\pub fn list(self: *@This(), a: std.mem.Allocator) !T {
        \\    return self.persistence.list(a);
        \\}
        \\
    , "src/modules/order/service_orders.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 1), countRuleViolations(violations.items, "b12"));
}

test "audit b34 warns on jwt route missing permission but never blocks (#60)" {
    const allocator = std.testing.allocator;
    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    const src =
        "pub const routes = [_]http.RouteSpec(State){" ++ "\n" ++
        "    .{ .method = .GET, .path = \"stats\", .handler = stats, .meta = .{ .auth = .jwt } }," ++ "\n" ++
        "    .{ .method = .GET, .path = \"ok\", .handler = ok, .meta = .{ .auth = .jwt, .permission = \"stats:read\" } }," ++ "\n" ++
        "    .{ .method = .GET, .path = \"me\", .handler = me, .meta = .{ .auth = .jwt, .permission = \"\" } }," ++ "\n" ++
        "    .{ .method = .GET, .path = \"logout\", .handler = out, .meta = .{ .auth = .jwt } }, // audit: ignore b34 login-only logout" ++ "\n" ++
        "};" ++ "\n";
    try lintFile(allocator, "api.zig", src, "src/modules/stats/api.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 1), countRuleViolations(violations.items, "b34"));
    for (violations.items) |v| {
        if (std.mem.eql(u8, v.rule, "b34")) try std.testing.expectEqual(Severity.warning, v.severity);
    }
    const blk = try blockingSlice(allocator, violations.items);
    defer allocator.free(blk);
    try std.testing.expectEqual(@as(usize, 0), blk.len);
}

test "audit b35 advisory literal fields and b13 legacy bare identifier" {
    const allocator = std.testing.allocator;
    var cfg = RuleConfig{};
    cfg.disabled = std.StringHashMap(void).init(allocator);
    defer cfg.deinit(allocator);

    var violations = std.ArrayList(Violation).empty;
    defer {
        for (violations.items) |*v| v.deinit(allocator);
        violations.deinit(allocator);
    }

    // Raw entity rows inside `.{ ... }` -> b35 warning advisory, non-blocking, not b13.
    try lintFile(allocator, "api.zig", "fn h(ctx: *C) !void { try ctx.jsonStruct(200, .{ .list = rows, .total = n }); }\n", "src/modules/x/api.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 1), countRuleViolations(violations.items, "b35"));
    try std.testing.expectEqual(@as(usize, 0), countRuleViolations(violations.items, "b13"));
    try std.testing.expectEqual(Severity.warning, violations.items[0].severity);
    const blk1 = try blockingSlice(allocator, violations.items);
    defer allocator.free(blk1);
    try std.testing.expectEqual(@as(usize, 0), blk1.len);
    resetRuleViolations(allocator, &violations);

    // Inline exemption `// audit: ignore b35` on the jsonStruct line drops b35.
    try lintFile(allocator, "api.zig", "try ctx.jsonStruct(200, .{ .list = rows }); // audit: ignore b35 known-safe internal rows\n", "src/modules/x/api.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 0), countRuleViolations(violations.items, "b35"));

    // Pure literal envelope, DTO field values and conversion calls never fire b35.
    try lintFile(allocator, "api.zig", "try ctx.jsonStruct(200, .{ .ok = true, .count = 0 });\ntry ctx.jsonStruct(200, .{ .list = dtos, .total = n });\ntry ctx.jsonStruct(200, .{ .list = toDtoList(rows) });\n", "src/modules/x/api.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);

    // Shard api_orders.zig is covered by b35; api_test.zig is excluded.
    try lintFile(allocator, "api_orders.zig", "try ctx.jsonStruct(200, .{ .user = user });\n", "src/modules/x/api_orders.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 1), countRuleViolations(violations.items, "b35"));
    resetRuleViolations(allocator, &violations);
    try lintFile(allocator, "api_test.zig", "try ctx.jsonStruct(200, .{ .user = user });\n", "src/modules/x/api_test.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 0), countRuleViolations(violations.items, "b35"));

    // Legacy b13 bare identifier still blocking and message mentions dupeDto.
    try lintFile(allocator, "api.zig", "try ctx.jsonStruct(200, e);\n", "src/modules/x/api.zig", &cfg, &violations);
    try std.testing.expectEqual(@as(usize, 1), countRuleViolations(violations.items, "b13"));
    try std.testing.expectEqual(@as(usize, 0), countRuleViolations(violations.items, "b35"));
    for (violations.items) |v| {
        if (std.mem.eql(u8, v.rule, "b13")) {
            try std.testing.expectEqual(Severity.blocking, v.severity);
            try std.testing.expect(std.mem.indexOf(u8, v.message, "or Extract.dupeDto for owned deep copy") != null);
        }
    }
}
