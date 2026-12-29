//! `zmodu doctor` — architecture health for a project, without compiling it.
//!
//! The framework checks the module graph at **compile time** when the set is a
//! comptime tuple (`ApplicationBuilder.build(.{...})` → `core/ModuleGraph`). That
//! check cannot see two things a reviewer cares about:
//!
//!   * a project whose modules are assembled dynamically (a plugin registry), and
//!   * **source-level entanglement** — `domain/service.zig` reaching into
//!     `infra/persistence.zig` directly, which no module declaration records.
//!
//! So `doctor` re-runs the *same* graph analysis on source it scanned, and adds the
//! import-level check via `ModulithVerify`: a cross-module import must land on the
//! other module's public surface (`service.zig`, `api.zig`, `model.zig`,
//! `events.zig`) and the target must be listed in `dependencies`. `root.zig` is the
//! barrel `main` uses; another module importing it is a private-file finding,
//! because the barrel may re-export `persistence.zig`. A public file that
//! re-exports a private file as a whole module is the same failure. These
//! findings fail the command (exit 1). `--allow from->to` acknowledges a
//! missing dependency declaration. It does not allow a private file.
//!
//! A third, **advisory** pass reads the DI/event wiring a Zig compiler would resolve
//! and this tool cannot: `ctx.service(T, "name")` sites cross-checked against
//! `withService(T, "name", …)` registrations (unresolved services), per-service
//! consumer counts, and `eventBus(T)` acquisition sites (event topology). Every rule
//! there is a text heuristic over source, so it only ever warns — and when the text
//! does not carry the answer (a non-literal service name, a bus passed through a
//! struct field), it says `n/a (静态分析不可得)` instead of inventing a number.
//!
//! ```bash
//! zmodu doctor                  # human report, exit 1 on blocking findings
//! zmodu doctor --json           # machine-readable (CI, dashboards)
//! zmodu doctor --max-deps 6     # tightening the advisory threshold
//! zmodu doctor --max-consumers 4  # service consumer threshold (advisory)
//! zmodu doctor --allow a->b     # acknowledge a missing dependency (repeatable)
//! zmodu doctor --allow-domain shop/order->shop/catalog
//! ```

const std = @import("std");
const Io = std.Io;
const Dir = std.Io.Dir;
const audit = @import("audit.zig");
const graph_mod = @import("module_graph");
const modulith = @import("modulith");

pub const Error = error{CliUsage};

const Options = struct {
    dir: []const u8 = ".",
    json: bool = false,
    /// Advisory threshold for "one module, how many dependencies" — the
    /// default stays in lockstep with `ModuleGraph.Limits.max_dependencies`
    /// (the single source the rest of the framework converged on in batch
    /// 179); override with --max-deps.
    max_deps: usize = (graph_mod.Limits{}).max_dependencies,
    /// Advisory threshold for "one service, how many modules ask for it".
    max_consumers: usize = 8,
    /// Entanglements the project has decided to live with, as `"from->to"`.
    allowed: std.ArrayList([]const u8) = .empty,
    /// Subdomain edges acknowledged as `"shop/order->shop/catalog"`.
    allowed_domains: std.ArrayList([]const u8) = .empty,
    /// Extra composition-root globs (repeatable).
    composition_roots: std.ArrayList([]const u8) = .empty,
    /// Baseline file for ratcheting legacy modulith findings (`--baseline`).
    baseline: ?[]const u8 = null,
    /// Rewrite the baseline file with the current findings (`--update-baseline`).
    update_baseline: bool = false,
    /// Exit 1 when baseline entries no longer match any finding (`--fail-on-stale`).
    fail_on_stale: bool = false,
    /// Skip the source scans (graph analysis only).
    skip_imports: bool = false,
};

/// A file in module A importing a file in module B.
const Entanglement = struct {
    from_module: []const u8,
    to_module: []const u8,
    file: []const u8,
    line: usize,
};

/// Run the doctor scan and return the JSON report as an owned slice (used by `zmodu mcp`).
pub fn doctorJsonFor(io: Io, allocator: std.mem.Allocator, project_dir: []const u8) ![]u8 {
    var boundary = try modulith.verify(io, allocator, .{ .root = project_dir });
    defer boundary.deinit(allocator);

    const nodes = try allocator.alloc(graph_mod.Node, boundary.modules.len);
    defer allocator.free(nodes);
    for (boundary.modules, 0..) |rec, i| {
        nodes[i] = .{
            .name = rec.name,
            .description = "",
            .dependencies = rec.deps,
            .is_internal = rec.is_internal,
            .allowed_dependencies = rec.allowed_dependencies,
        };
    }

    var owned = try graph_mod.analyzeRuntime(allocator, nodes, .{});
    defer owned.deinit();

    var wiring = Wiring{};
    defer wiring.deinit(allocator);
    scanWiring(io, allocator, project_dir, &wiring) catch |err| {
        std.log.debug("doctor: wiring scan skipped for '{s}': {s}", .{ project_dir, @errorName(err) });
    };

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try renderJson(owned.report, boundary.findings, wiring, &.{}, false, &out.writer);
    return out.toOwnedSlice();
}

pub fn run(io: Io, allocator: std.mem.Allocator, args: []const []const u8) u8 {
    var opts = Options{};
    defer {
        for (opts.allowed.items) |a| allocator.free(a);
        opts.allowed.deinit(allocator);
        for (opts.allowed_domains.items) |a| allocator.free(a);
        opts.allowed_domains.deinit(allocator);
        for (opts.composition_roots.items) |a| allocator.free(a);
        opts.composition_roots.deinit(allocator);
    }
    parseArgs(allocator, args, &opts) catch {
        std.debug.print(
            \\usage: zmodu doctor [dir] [--json] [--max-deps N] [--max-consumers N]
            \\                    [--allow from->to] [--allow-domain mod/a->mod/b]
            \\                    [--composition-root glob] [--skip-imports]
            \\                    [--baseline file] [--update-baseline] [--fail-on-stale]
            \\
        , .{});
        return 2;
    };

    var dir_handle = Dir.cwd().openDir(io, opts.dir, .{}) catch |err| {
        std.debug.print("doctor: cannot scan modules under '{s}': {s}\n", .{ opts.dir, @errorName(err) });
        return 2;
    };
    dir_handle.close(io);

    var boundary = modulith.verify(io, allocator, .{
        .root = opts.dir,
        .allow = opts.allowed.items,
        .allow_domain = opts.allowed_domains.items,
        .composition_roots = opts.composition_roots.items,
        .baseline = opts.baseline,
    }) catch |err| {
        std.debug.print("doctor: cannot scan modules under '{s}': {s}\n", .{ opts.dir, @errorName(err) });
        return 2;
    };
    defer boundary.deinit(allocator);

    if (opts.update_baseline) {
        const baseline_path = opts.baseline orelse ".zmodu/modulith-baseline.txt";
        const written = modulith.saveBaseline(io, allocator, opts.dir, baseline_path, boundary.findings) catch |err| {
            std.debug.print("doctor: cannot write baseline '{s}': {s}\n", .{ baseline_path, @errorName(err) });
            return 2;
        };
        // Keep stdout valid JSON in --json mode; the baseline notice is text.
        if (!opts.json) {
            var out_buf: [4096]u8 = undefined;
            var out_file = std.Io.File.stdout();
            var out_writer = out_file.writer(io, &out_buf);
            out_writer.interface.print("baseline updated: {d} entries -> {s}\n", .{ written, baseline_path }) catch return 2;
            out_writer.interface.flush() catch return 2;
        }
        // Re-scan with the freshly written baseline so this same run still
        // produces the full doctor report (graph, wiring, other findings)
        // while treating the saved boundary findings as acknowledged.
        const refreshed = modulith.verify(io, allocator, .{
            .root = opts.dir,
            .allow = opts.allowed.items,
            .allow_domain = opts.allowed_domains.items,
            .composition_roots = opts.composition_roots.items,
            .baseline = baseline_path,
        }) catch |err| {
            std.debug.print("doctor: cannot reload baseline '{s}': {s}\n", .{ baseline_path, @errorName(err) });
            return 2;
        };
        boundary.deinit(allocator);
        boundary = refreshed;
        opts.baseline = baseline_path;
    }

    // Build the node list the shared analyser takes.
    const nodes = allocator.alloc(graph_mod.Node, boundary.modules.len) catch return 2;
    defer allocator.free(nodes);
    for (boundary.modules, 0..) |rec, i| {
        nodes[i] = .{
            .name = rec.name,
            .description = "",
            .dependencies = rec.deps,
            .is_internal = rec.is_internal,
            .allowed_dependencies = rec.allowed_dependencies,
        };
    }

    var owned = graph_mod.analyzeRuntime(allocator, nodes, .{ .max_dependencies = opts.max_deps }) catch return 2;
    defer owned.deinit();

    const all_boundary: []const modulith.Finding = if (opts.skip_imports) &.{} else boundary.findings;
    var new_findings_owned: ?[]modulith.Finding = null;
    defer if (new_findings_owned) |owned_findings| modulith.freeFindings(allocator, owned_findings);
    var boundary_findings: []const modulith.Finding = all_boundary;
    var stale_keys: []const []const u8 = &.{};
    var stale_owned = false;
    defer if (stale_owned) modulith.freeKeys(allocator, stale_keys);
    if (opts.baseline != null and !opts.skip_imports) {
        new_findings_owned = boundary.newFindings(allocator) catch return 2;
        boundary_findings = new_findings_owned.?;
        const loaded_stale = boundary.staleFindings(allocator) catch return 2;
        stale_keys = loaded_stale;
        stale_owned = true;
    }

    // Advisory pass: DI/event wiring. Text heuristics only — never a blocking
    // finding, and honest about what it cannot see (see `renderWiring`).
    var wiring = Wiring{};
    defer wiring.deinit(allocator);
    if (!opts.skip_imports) {
        scanWiring(io, allocator, opts.dir, &wiring) catch |err| {
            std.debug.print("doctor: wiring scan failed: {s}\n", .{@errorName(err)});
        };
    }

    if (opts.json) {
        var out_buf: [8192]u8 = undefined;
        var out_file = std.Io.File.stdout();
        var out_writer = out_file.writer(io, &out_buf);
        const w = &out_writer.interface;
        renderJson(owned.report, boundary_findings, wiring, stale_keys, opts.fail_on_stale, w) catch return 2;
        w.flush() catch return 2;
    } else {
        var out_buf: [8192]u8 = undefined;
        var out_file = std.Io.File.stdout();
        var out_writer = out_file.writer(io, &out_buf);
        const w = &out_writer.interface;
        graph_mod.renderText(owned.report, w) catch return 2;
        if (boundary_findings.len > 0) {
            if (opts.baseline != null) {
                w.print("\nboundary findings ({d} new, {d} baselined):\n", .{ boundary_findings.len, all_boundary.len - boundary_findings.len }) catch return 2;
            } else {
                w.print("\nboundary findings ({d}):\n", .{boundary_findings.len}) catch return 2;
            }
            for (boundary_findings) |f| {
                const sev = if (f.blocking) "error" else "warn";
                w.print("  [{s}] {s} {s} ({s})\n", .{ sev, f.kind, f.message, f.file }) catch return 2;
            }
            w.writeAll("  (import a public file, declare the dependency, or `--allow from->to` for a missing dependency; `--allow-domain mod/a->mod/b` for a missing subdomain edge. Neither flag allows a private file.)\n") catch return 2;
        }
        if (stale_keys.len > 0) {
            w.print("\nstale baseline entries ({d}; remove them or re-run --update-baseline):\n", .{stale_keys.len}) catch return 2;
            for (stale_keys) |key| {
                w.print("  {s}\n", .{key}) catch return 2;
            }
        }
        renderWiring(wiring, opts.max_consumers, w) catch return 2;
        w.flush() catch return 2;
    }

    // A private cross-module import, an undeclared dependency, a public
    // re-export of a private file, and a subdomain violation all fail the gate;
    // baseline entries acknowledged in the baseline file do not.
    for (boundary_findings) |f| {
        if (f.blocking) return 1;
    }
    if (opts.fail_on_stale and stale_keys.len > 0) return 1;
    return if (owned.report.ok()) 0 else 1;
}

fn parseArgs(allocator: std.mem.Allocator, args: []const []const u8, opts: *Options) !void {
    var saw_dir = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--json")) {
            opts.json = true;
        } else if (std.mem.eql(u8, a, "--skip-imports")) {
            opts.skip_imports = true;
        } else if (std.mem.eql(u8, a, "--baseline")) {
            if (i + 1 >= args.len) return Error.CliUsage;
            i += 1;
            if (args[i].len == 0 or args[i][0] == '-') return Error.CliUsage;
            opts.baseline = args[i];
        } else if (std.mem.startsWith(u8, a, "--baseline=")) {
            const value = a["--baseline=".len..];
            if (value.len == 0) return Error.CliUsage;
            opts.baseline = value;
        } else if (std.mem.eql(u8, a, "--update-baseline") or std.mem.eql(u8, a, "-u")) {
            opts.update_baseline = true;
        } else if (std.mem.startsWith(u8, a, "--update-baseline=")) {
            const value = a["--update-baseline=".len..];
            if (value.len == 0) return Error.CliUsage;
            opts.baseline = value;
            opts.update_baseline = true;
        } else if (std.mem.eql(u8, a, "--fail-on-stale")) {
            opts.fail_on_stale = true;
        } else if (std.mem.eql(u8, a, "--max-deps")) {
            if (i + 1 >= args.len) return Error.CliUsage;
            i += 1;
            opts.max_deps = std.fmt.parseInt(usize, args[i], 10) catch return Error.CliUsage;
        } else if (std.mem.eql(u8, a, "--max-consumers")) {
            if (i + 1 >= args.len) return Error.CliUsage;
            i += 1;
            opts.max_consumers = std.fmt.parseInt(usize, args[i], 10) catch return Error.CliUsage;
        } else if (std.mem.eql(u8, a, "--allow")) {
            if (i + 1 >= args.len) return Error.CliUsage;
            i += 1;
            if (args[i].len == 0 or args[i][0] == '-') return Error.CliUsage;
            const copy = try allocator.dupe(u8, args[i]);
            errdefer allocator.free(copy);
            try opts.allowed.append(allocator, copy);
        } else if (std.mem.eql(u8, a, "--allow-domain")) {
            if (i + 1 >= args.len) return Error.CliUsage;
            i += 1;
            if (args[i].len == 0 or args[i][0] == '-') return Error.CliUsage;
            const copy = try allocator.dupe(u8, args[i]);
            errdefer allocator.free(copy);
            try opts.allowed_domains.append(allocator, copy);
        } else if (std.mem.eql(u8, a, "--composition-root")) {
            if (i + 1 >= args.len) return Error.CliUsage;
            i += 1;
            if (args[i].len == 0 or args[i][0] == '-') return Error.CliUsage;
            const copy = try allocator.dupe(u8, args[i]);
            errdefer allocator.free(copy);
            try opts.composition_roots.append(allocator, copy);
        } else if (a.len > 0 and a[0] == '-') {
            return Error.CliUsage;
        } else {
            if (!std.mem.eql(u8, opts.dir, ".") or saw_dir) return Error.CliUsage;
            saw_dir = true;
            opts.dir = a;
        }
    }
}

/// Legacy entanglement walk kept for the allocation test. Production `doctor`
/// uses `ModulithVerify`, which treats `root.zig` as a composition-root barrel
/// rather than a cross-module public file.
fn scanEntanglements(
    io: Io,
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    modules: []const audit.ModuleRec,
    out: *std.ArrayList(Entanglement),
    allowed: []const []const u8,
) !void {
    for (modules) |mod| {
        const mod_dir = try std.fs.path.join(allocator, &.{ project_dir, "src", "modules", mod.name });
        defer allocator.free(mod_dir);

        var dir = Dir.cwd().openDir(io, mod_dir, .{ .iterate = true }) catch |err| {
            if (err == error.FileNotFound) continue;
            return err;
        };
        defer dir.close(io);

        var walker = try dir.walk(allocator);
        defer walker.deinit();

        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;

            const full = try std.fs.path.join(allocator, &.{ mod_dir, entry.path });
            defer allocator.free(full);
            // Skip an unreadable file, but never a failed *allocation*: swallowing
            // an injected `OutOfMemory` here would let the scan pass while missing
            // files, and would make the OOM scan below meaningless.
            const content = Dir.cwd().readFileAlloc(io, full, allocator, Io.Limit.limited(1 << 20)) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            defer allocator.free(content);

            var pos: usize = 0;
            while (modulith.nextImportLiteral(content, &pos)) |hit| {
                if (isCommented(content, hit.at)) continue;
                const target = hit.path;

                // Only relative file imports cross modules; package imports
                // ("zmodu", "std") are not a boundary question.
                if (target.len == 0 or target[0] == '/' or target[0] == '\\') continue;

                const target_module = moduleOfImport(target) orelse continue;
                if (std.mem.eql(u8, target_module, mod.name)) continue; // same module: fine
                if (!isKnownModule(modules, target_module)) continue; // relative import out of the module tree

                // `--allow from->to` acknowledges one direction.
                const pair = try allocator.print("{s}->{s}", .{ mod.name, target_module });
                defer allocator.free(pair);
                var skip = false;
                for (allowed) |a| {
                    if (std.mem.eql(u8, a, pair)) skip = true;
                }
                if (skip) continue;

                const from_module = try allocator.dupe(u8, mod.name);
                errdefer allocator.free(from_module);
                const to_module = try allocator.dupe(u8, target_module);
                errdefer allocator.free(to_module);
                const file = try std.fs.path.join(allocator, &.{ "src", "modules", mod.name, entry.path });
                errdefer allocator.free(file);
                try out.append(allocator, .{
                    .from_module = from_module,
                    .to_module = to_module,
                    .file = file,
                    .line = lineOf(content, hit.at),
                });
            }
        }
    }
}

/// Candidate module name behind a relative import: normalize `.` and `..`
/// segments across both `/` and `\` separators, and once the path steps above
/// the importing directory (`depth < 0`), return the first real segment
/// (`../../billing/x.zig` → `billing`). The caller then checks it against the
/// project's module list, so a relative import into a non-module directory
/// (`../../shared/util.zig`) simply does not match and is ignored.
///
/// A package import (`std`, `zmodu`) or a path that never climbs out of the
/// current directory (`sub/../local.zig`, `foo/..bar/x.zig`) returns null.
fn moduleOfImport(target: []const u8) ?[]const u8 {
    var depth: isize = 0;
    var climbed = false;
    var it = std.mem.splitAny(u8, target, "/\\");
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            depth -= 1;
            if (depth < 0) climbed = true;
            continue;
        }
        if (climbed) return seg;
        depth += 1;
    }
    return null;
}

fn isKnownModule(modules: []const audit.ModuleRec, name: []const u8) bool {
    for (modules) |m| {
        if (std.mem.eql(u8, m.name, name)) return true;
    }
    return false;
}

// ─────────────────────────────────────────────────
// Advisory pass: DI / event wiring
//
// The module graph says which modules may talk. It does not say whether the
// container can answer `ctx.service(T, "db")`, or whether anything subscribes to
// the events a module publishes. Both live in *source* text that only a Zig
// compiler resolves, so this pass is deliberately a text heuristic:
//
//   * it reads literals, never evaluates expressions;
//   * it attributes publish/subscribe to the file that acquired the bus, not to
//     the handler (a bus stored in a struct field is invisible);
//   * whatever it cannot see is reported as `n/a (静态分析不可得)`.
//
// Nothing here can change the exit code — every finding is a `[warn]`.
// ─────────────────────────────────────────────────

/// A `ctx.service(T, "name")` site: a module asking the container for a service.
const ServiceRef = struct {
    name: []const u8,
    module: []const u8,
    file: []const u8,
    line: usize,
};

/// A `withService(T, "name", instance)` site: where a service gets registered.
const ServiceDecl = struct {
    name: []const u8,
    file: []const u8,
    line: usize,
};

/// A `…eventBus(T)` site (bus acquisition). `publishes` / `subscribes` describe
/// the **file** the site lives in, which is as close as static text gets.
const EventRef = struct {
    event: []const u8,
    module: []const u8,
    file: []const u8,
    line: usize,
    publishes: bool,
    subscribes: bool,
};

/// Everything the wiring pass could read out of the project's source.
const Wiring = struct {
    services: std.ArrayList(ServiceRef) = .empty,
    declarations: std.ArrayList(ServiceDecl) = .empty,
    events: std.ArrayList(EventRef) = .empty,
    /// `ctx.service(…)` calls whose name argument is not a literal.
    dynamic_services: usize = 0,
    /// `.publish(` / `.subscribe(` sites in files that never show which bus they
    /// came from (the bus was handed in, stored in a field, …).
    blind_bus_calls: usize = 0,
    files_scanned: usize = 0,

    fn deinit(self: *Wiring, allocator: std.mem.Allocator) void {
        for (self.services.items) |r| {
            allocator.free(r.name);
            allocator.free(r.module);
            allocator.free(r.file);
        }
        self.services.deinit(allocator);
        for (self.declarations.items) |d| {
            allocator.free(d.name);
            allocator.free(d.file);
        }
        self.declarations.deinit(allocator);
        for (self.events.items) |e| {
            allocator.free(e.event);
            allocator.free(e.module);
            allocator.free(e.file);
        }
        self.events.deinit(allocator);
        self.* = undefined;
    }

    fn isRegistered(self: Wiring, name: []const u8) bool {
        for (self.declarations.items) |d| {
            if (std.mem.eql(u8, d.name, name)) return true;
        }
        return false;
    }
};

/// Walk `<dir>/src/**/*.zig` (plus `<dir>/*.zig`, where `main.zig` sometimes
/// lives) and read the wiring out of it. Directories that only hold build output
/// are skipped; a file larger than 1 MiB is not wiring, so it is skipped too.
fn scanWiring(io: Io, allocator: std.mem.Allocator, project_dir: []const u8, out: *Wiring) !void {
    const src_path = try std.fs.path.join(allocator, &.{ project_dir, "src" });
    defer allocator.free(src_path);

    if (Dir.cwd().openDir(io, src_path, .{ .iterate = true })) |dir| {
        defer dir.close(io);
        var walker = try Dir.walkSelectively(dir, allocator);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            switch (entry.kind) {
                .directory => {
                    if (!isSkippedDir(entry.basename)) try walker.enter(io, entry);
                },
                .file => {
                    if (!std.mem.endsWith(u8, entry.basename, ".zig")) continue;
                    const rel = try std.fs.path.join(allocator, &.{ "src", entry.path });
                    defer allocator.free(rel);
                    const content = entry.dir.readFileAlloc(io, entry.basename, allocator, Io.Limit.limited(1 << 20)) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => continue,
                    };
                    defer allocator.free(content);
                    try scanWiringSource(io, allocator, project_dir, rel, content, out);
                },
                else => {},
            }
        }
    } else |err| {
        if (err != error.FileNotFound) return err;
    }

    // Root-level Zig files: `app.zig` / `main.zig` are sometimes kept there.
    if (Dir.cwd().openDir(io, project_dir, .{ .iterate = true })) |dir| {
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
            if (std.mem.startsWith(u8, entry.name, "build")) continue;
            const full = try std.fs.path.join(allocator, &.{ project_dir, entry.name });
            defer allocator.free(full);
            const content = Dir.cwd().readFileAlloc(io, full, allocator, Io.Limit.limited(1 << 20)) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            defer allocator.free(content);
            try scanWiringSource(io, allocator, project_dir, entry.name, content, out);
        }
    } else |err| {
        if (err != error.FileNotFound) return err;
    }
}

fn isSkippedDir(name: []const u8) bool {
    const skipped = [_][]const u8{ ".git", ".zig-cache", "zig-cache", "zig-out", "node_modules" };
    for (skipped) |s| {
        if (std.mem.eql(u8, name, s)) return true;
    }
    return false;
}

/// Read one file's wiring. `rel_file` is project-relative (`src/modules/x/api.zig`).
fn scanWiringSource(io: Io, allocator: std.mem.Allocator, project_dir: []const u8, rel_file: []const u8, content: []const u8, out: *Wiring) !void {
    out.files_scanned += 1;
    const module = try moduleNameForWiring(io, allocator, project_dir, rel_file);
    defer allocator.free(module);

    const publishes = indexOfUncommented(content, ".publish(", 0) != null;
    const subscribes = indexOfUncommented(content, ".subscribe(", 0) != null;
    if (indexOfUncommented(content, "eventBus(", 0) == null) {
        out.blind_bus_calls += busCallSites(content);
    }

    var i: usize = 0;
    while (indexOfUncommented(content, "withService(", i)) |at| {
        i = at + "withService(".len;
        const file = try allocator.dupe(u8, rel_file);
        errdefer allocator.free(file);
        if (stringArgAt(content, at)) |name| {
            const name_copy = try allocator.dupe(u8, name);
            errdefer allocator.free(name_copy);
            try out.declarations.append(allocator, .{
                .name = name_copy,
                .file = file,
                .line = lineOf(content, at),
            });
        } else {
            allocator.free(file);
            out.dynamic_services += 1;
        }
    }

    i = 0;
    while (indexOfUncommented(content, "ctx.service(", i)) |at| {
        i = at + "ctx.service(".len;
        const file = try allocator.dupe(u8, rel_file);
        errdefer allocator.free(file);
        if (stringArgAt(content, at)) |name| {
            const name_copy = try allocator.dupe(u8, name);
            errdefer allocator.free(name_copy);
            const module_copy = try allocator.dupe(u8, module);
            errdefer allocator.free(module_copy);
            try out.services.append(allocator, .{
                .name = name_copy,
                .module = module_copy,
                .file = file,
                .line = lineOf(content, at),
            });
        } else {
            allocator.free(file);
            out.dynamic_services += 1;
        }
    }

    i = 0;
    while (indexOfUncommented(content, "eventBus(", i)) |at| {
        i = at + "eventBus(".len;
        const event = typeArgAt(content, at) orelse {
            out.blind_bus_calls += 1;
            continue;
        };
        const event_copy = try allocator.dupe(u8, event);
        errdefer allocator.free(event_copy);
        const module_copy = try allocator.dupe(u8, module);
        errdefer allocator.free(module_copy);
        const file_copy = try allocator.dupe(u8, rel_file);
        errdefer allocator.free(file_copy);
        try out.events.append(allocator, .{
            .event = event_copy,
            .module = module_copy,
            .file = file_copy,
            .line = lineOf(content, at),
            .publishes = publishes,
            .subscribes = subscribes,
        });
    }
}

/// Nearest ancestor `module.zig` under `src/modules` or `src/apps`, named by
/// its path relative to that root (`ai/agent`). Files outside those trees are
/// app-level wiring. When the tree is not on disk, fall back to the first
/// segment after `modules`.
fn moduleNameForWiring(io: Io, allocator: std.mem.Allocator, project_dir: []const u8, rel_file: []const u8) ![]const u8 {
    var normalized_buf: [std.fs.max_path_bytes]u8 = undefined;
    const norm_rel: []const u8 = if (rel_file.len < normalized_buf.len) blk: {
        @memcpy(normalized_buf[0..rel_file.len], rel_file);
        for (normalized_buf[0..rel_file.len]) |*c| {
            if (c.* == '\\') c.* = '/';
        }
        break :blk normalized_buf[0..rel_file.len];
    } else rel_file;

    var dir = std.fs.path.dirname(norm_rel);
    while (dir) |current| {
        const under_modules = std.mem.eql(u8, current, "src/modules") or std.mem.startsWith(u8, current, "src/modules/");
        const under_apps = std.mem.eql(u8, current, "src/apps") or std.mem.startsWith(u8, current, "src/apps/");
        if (under_modules or under_apps) {
            const marker = try std.fs.path.join(allocator, &.{ project_dir, current, "module.zig" });
            defer allocator.free(marker);
            if (Dir.cwd().access(io, marker, .{})) |_| {
                const root = if (under_modules) "src/modules/" else "src/apps/";
                if (current.len > root.len) return allocator.dupe(u8, current[root.len..]);
            } else |_| {}
        } else if (!std.mem.eql(u8, current, "src") and !std.mem.startsWith(u8, current, "src/")) {
            break;
        }
        dir = std.fs.path.dirname(current);
    }
    return moduleDirOfPath(allocator, norm_rel);
}

/// `src/modules/<module>/…` → `<module>`; anything else is app-level wiring.
fn moduleDirOfPath(allocator: std.mem.Allocator, rel_file: []const u8) ![]const u8 {
    var normalized_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (rel_file.len >= normalized_buf.len) return allocator.dupe(u8, "(app)");
    @memcpy(normalized_buf[0..rel_file.len], rel_file);
    for (normalized_buf[0..rel_file.len]) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    const path = normalized_buf[0..rel_file.len];
    if (std.mem.startsWith(u8, path, "src/apps/")) {
        const rest = path["src/apps/".len..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        if (slash > 0) return allocator.dupe(u8, rest[0..slash]);
    }
    var it = std.mem.splitScalar(u8, path, '/');
    var prev: ?[]const u8 = null;
    while (it.next()) |seg| {
        if (prev) |p| {
            if (std.mem.eql(u8, p, "modules")) return allocator.dupe(u8, seg);
        }
        prev = seg;
    }
    return allocator.dupe(u8, "(app)");
}

/// `.publish(` / `.subscribe(` sites whose receiver *looks like a bus* —
/// `bus.publish(…)`, `self.event_bus.subscribe(…)`. The receiver's name is the
/// cheap stand-in for its type, and it is what keeps a domain method that merely
/// happens to be called `subscribe` (`self.svc.subscribe(tenant, plan)`) out of
/// the event numbers.
fn busCallSites(content: []const u8) usize {
    var n: usize = 0;
    for ([_][]const u8{ ".publish(", ".subscribe(" }) |needle| {
        var i: usize = 0;
        while (indexOfUncommented(content, needle, i)) |at| {
            i = at + needle.len;
            if (receiverLooksLikeBus(content, at)) n += 1;
        }
    }
    return n;
}

fn receiverLooksLikeBus(content: []const u8, dot_index: usize) bool {
    var start = dot_index;
    while (start > 0) {
        const c = content[start - 1];
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '.') {
            start -= 1;
        } else break;
    }
    const receiver = content[start..dot_index];
    const last = if (std.mem.lastIndexOfScalar(u8, receiver, '.')) |dot| receiver[dot + 1 ..] else receiver;
    return std.mem.indexOf(u8, last, "bus") != null;
}

/// First non-comment occurrence of `needle` at or after `from`.
fn indexOfUncommented(content: []const u8, needle: []const u8, from: usize) ?usize {
    var i = from;
    while (std.mem.indexOfPos(u8, content, i, needle)) |at| {
        if (!isCommented(content, at)) return at;
        i = at + needle.len;
    }
    return null;
}

fn isCommented(content: []const u8, index: usize) bool {
    var start = index;
    while (start > 0 and content[start - 1] != '\n') start -= 1;
    const prefix = content[start..index];
    const trimmed = std.mem.trimStart(u8, prefix, " \t\r");
    if (std.mem.startsWith(u8, trimmed, "//") or std.mem.startsWith(u8, trimmed, "\\\\")) return true;

    var in_quote: u8 = 0;
    var i: usize = 0;
    while (i < prefix.len) : (i += 1) {
        const c = prefix[i];
        if (in_quote != 0) {
            if (c == '\\') {
                if (i + 1 < prefix.len) i += 1;
                continue;
            }
            if (c == in_quote) in_quote = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            in_quote = c;
            continue;
        }
        if (c == '/' and i + 1 < prefix.len and prefix[i + 1] == '/') return true;
    }
    return in_quote != 0;
}

fn lineOf(content: []const u8, index: usize) usize {
    var line: usize = 1;
    for (content[0..@min(index, content.len)]) |c| {
        if (c == '\n') line += 1;
    }
    return line;
}

/// First `"…"` literal at the top level (`depth == 1`) inside the call whose
/// `(` follows `call_index`, or null when the argument is not a literal (a
/// variable, a const, an expression) — those are reported as unresolvable
/// rather than guessed at. Multi-line calls, comments, and nested calls (e.g.
/// `ctx.service(@import("db.zig").Db, "db")`) are handled so the *outer*
/// literal wins.
fn stringArgAt(content: []const u8, call_index: usize) ?[]const u8 {
    const open = std.mem.indexOfScalarPos(u8, content, call_index, '(') orelse return null;
    var depth: usize = 0;
    var i = open;
    while (i < content.len) : (i += 1) {
        const c = content[i];
        if (c == '/' and i + 1 < content.len and content[i + 1] == '/') {
            i = std.mem.indexOfScalarPos(u8, content, i + 2, '\n') orelse return null;
            continue;
        }
        if (c == '\'') {
            i += 1;
            while (i < content.len) : (i += 1) {
                if (content[i] == '\\') {
                    if (i + 1 < content.len) i += 1;
                    continue;
                }
                if (content[i] == '\'') break;
            }
            continue;
        }
        switch (c) {
            '(' => depth += 1,
            ')' => {
                if (depth == 0) return null;
                depth -= 1;
                if (depth == 0) return null;
            },
            '"' => {
                const lit_start = i + 1;
                i += 1;
                while (i < content.len) : (i += 1) {
                    if (content[i] == '\\') {
                        if (i + 1 < content.len) i += 1;
                        continue;
                    }
                    if (content[i] == '"') {
                        if (depth == 1) return content[lit_start..i];
                        break;
                    }
                }
                if (i >= content.len) return null;
            },
            else => {},
        }
    }
    return null;
}

/// The event type behind `eventBus(T)` — `T` as written, reduced to its last
/// path segment (`order_mod.service.OrderEvent` → `OrderEvent`). Null when the
/// argument is not a plain type path, which is exactly when the bus type is not
/// statically known.
fn typeArgAt(content: []const u8, call_index: usize) ?[]const u8 {
    const open = std.mem.indexOfScalarPos(u8, content, call_index, '(') orelse return null;
    var depth: usize = 0;
    var i = open;
    var close: ?usize = null;
    while (i < content.len) : (i += 1) {
        const c = content[i];
        if (c == '/' and i + 1 < content.len and content[i + 1] == '/') {
            i = std.mem.indexOfScalarPos(u8, content, i + 2, '\n') orelse return null;
            continue;
        }
        if (c == '"' or c == '\'') {
            const q = c;
            i += 1;
            while (i < content.len) : (i += 1) {
                if (content[i] == '\\') {
                    if (i + 1 < content.len) i += 1;
                    continue;
                }
                if (content[i] == q) break;
            }
            continue;
        }
        switch (c) {
            '(' => depth += 1,
            ')' => {
                if (depth == 0) return null;
                depth -= 1;
                if (depth == 0) {
                    close = i;
                    break;
                }
            },
            else => {},
        }
    }
    const raw = std.mem.trim(u8, content[open + 1 .. close orelse return null], " \t\r\n");
    if (raw.len == 0 or std.mem.indexOfAny(u8, raw, "(\"") != null) return null;
    const last = if (std.mem.lastIndexOfScalar(u8, raw, '.')) |dot| raw[dot + 1 ..] else raw;
    if (last.len == 0) return null;
    for (last) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return null;
    }
    return last;
}

/// How many *distinct modules* ask for this service — the size of the fan-in.
/// Written as a scan rather than a set so the number is exactly the number of
/// modules found (a capped map would quietly under-report, which is the one
/// thing an advisory number must never do).
fn consumersOf(wiring: Wiring, name: []const u8) usize {
    var n: usize = 0;
    for (wiring.services.items, 0..) |ref, i| {
        if (!std.mem.eql(u8, ref.name, name)) continue;
        var seen = false;
        for (wiring.services.items[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.name, ref.name) and std.mem.eql(u8, earlier.module, ref.module)) seen = true;
        }
        if (!seen) n += 1;
    }
    return n;
}

fn renderWiring(wiring: Wiring, max_consumers: usize, w: anytype) !void {
    try w.print("\nwiring (advisory — {d} file(s) scanned, never blocks):\n", .{wiring.files_scanned});

    if (wiring.services.items.len == 0 and wiring.declarations.items.len == 0) {
        try w.writeAll("  services: n/a (静态分析不可得)\n");
    } else {
        try w.print("  services: {d} referenced, {d} registered\n", .{ wiring.services.items.len, wiring.declarations.items.len });
        for (wiring.services.items) |ref| {
            if (wiring.isRegistered(ref.name)) continue;
            try w.print("  [warn] unresolved service '{s}'  ({s}:{d})\n", .{ ref.name, ref.file, ref.line });
        }
        if (wiring.declarations.items.len == 0) {
            try w.writeAll("  (registrations may happen outside the scanned tree — n/a (静态分析不可得))\n");
        }
        for (wiring.services.items, 0..) |ref, i| {
            var seen = false;
            for (wiring.services.items[0..i]) |earlier| {
                if (std.mem.eql(u8, earlier.name, ref.name)) seen = true;
            }
            if (seen) continue;

            const consumers = consumersOf(wiring, ref.name);
            try w.print("    consumers: {s} = {d}\n", .{ ref.name, consumers });
            if (consumers > max_consumers) {
                try w.print("  [warn] service '{s}' has {d} consumers (threshold {d})\n", .{ ref.name, consumers, max_consumers });
            }
        }
    }
    if (wiring.dynamic_services > 0) {
        try w.print("  {d} service call(s) with a non-literal name — n/a (静态分析不可得)\n", .{wiring.dynamic_services});
    }

    if (wiring.events.items.len == 0) {
        try w.writeAll("  events: n/a (静态分析不可得)\n");
    } else {
        try w.print("  events: {d} bus site(s)\n", .{wiring.events.items.len});
        for (wiring.events.items, 0..) |ref, i| {
            var seen = false;
            for (wiring.events.items[0..i]) |earlier| {
                if (std.mem.eql(u8, earlier.event, ref.event)) seen = true;
            }
            if (seen) continue;

            var sites: usize = 0;
            var subs: usize = 0;
            var pubs: usize = 0;
            for (wiring.events.items) |other| {
                if (!std.mem.eql(u8, other.event, ref.event)) continue;
                sites += 1;
                if (other.subscribes) subs += 1;
                if (other.publishes) pubs += 1;
            }
            try w.print("    {s}: {d} acquisition(s), {d} subscribe site(s), {d} publish site(s)\n", .{ ref.event, sites, subs, pubs });
            if (subs == 0) {
                try w.print("  [warn] event '{s}' has no subscribe site in the file(s) that acquire its bus\n", .{ref.event});
            }
        }
    }
    if (wiring.blind_bus_calls > 0) {
        try w.print("  {d} `.publish(`/`.subscribe(` site(s) on a bus whose event type is not visible here — n/a (静态分析不可得)\n", .{wiring.blind_bus_calls});
    }
}

fn writeJsonStr(w: anytype, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => if (c < 0x20) {
                try w.print("\\u{x:0>4}", .{c});
            } else {
                try w.writeByte(c);
            },
        }
    }
    try w.writeByte('"');
}

fn renderJson(
    report: graph_mod.Report,
    boundary_findings: []const modulith.Finding,
    wiring: Wiring,
    stale_keys: []const []const u8,
    fail_on_stale: bool,
    w: anytype,
) !void {
    var boundary_ok = true;
    for (boundary_findings) |f| {
        if (f.blocking) {
            boundary_ok = false;
            break;
        }
    }
    if (fail_on_stale and stale_keys.len > 0) boundary_ok = false;
    const overall_ok = report.ok() and boundary_ok;

    try w.writeAll("{\"modules\":[");
    for (report.nodes, 0..) |node, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"name\":");
        try writeJsonStr(w, node.name);
        try w.writeAll(",\"dependencies\":[");
        for (node.dependencies, 0..) |d, k| {
            if (k > 0) try w.writeAll(",");
            try writeJsonStr(w, d);
        }
        try w.writeAll("]}");
    }
    try w.print("],\"max_depth\":{d},\"ok\":{},\"findings\":[", .{ report.max_depth, overall_ok });
    for (report.findings, 0..) |f, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"kind\":");
        try writeJsonStr(w, @tagName(f.kind));
        try w.writeAll(",\"subject\":");
        try writeJsonStr(w, f.subject);
        try w.writeAll(",\"detail\":");
        try writeJsonStr(w, f.detail);
        if (f.cycle) |path| {
            try w.writeAll(",\"cycle\":[");
            for (path, 0..) |name, k| {
                if (k > 0) try w.writeAll(",");
                try writeJsonStr(w, name);
            }
            try w.writeAll("]");
        }
        try w.writeAll("}");
    }
    try w.writeAll("],\"boundaries\":[");
    for (boundary_findings, 0..) |f, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"kind\":");
        try writeJsonStr(w, f.kind);
        try w.writeAll(",\"module\":");
        try writeJsonStr(w, f.module);
        try w.writeAll(",\"from_domain\":");
        try writeJsonStr(w, f.from_domain);
        try w.writeAll(",\"to_domain\":");
        try writeJsonStr(w, f.to_domain);
        try w.writeAll(",\"file\":");
        try writeJsonStr(w, f.file);
        try w.writeAll(",\"target\":");
        try writeJsonStr(w, f.target);
        try w.writeAll(",\"message\":");
        try writeJsonStr(w, f.message);
        try w.print(",\"blocking\":{}}}", .{f.blocking});
    }
    try w.writeAll("],\"wiring\":{\"services\":{\"referenced\":[");
    for (wiring.services.items, 0..) |ref, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"name\":");
        try writeJsonStr(w, ref.name);
        try w.writeAll(",\"module\":");
        try writeJsonStr(w, ref.module);
        try w.writeAll(",\"file\":");
        try writeJsonStr(w, ref.file);
        try w.print(",\"line\":{d},\"resolved\":{}}}", .{ ref.line, wiring.isRegistered(ref.name) });
    }
    try w.writeAll("],\"registered\":[");
    for (wiring.declarations.items, 0..) |d, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"name\":");
        try writeJsonStr(w, d.name);
        try w.writeAll(",\"file\":");
        try writeJsonStr(w, d.file);
        try w.print(",\"line\":{d}}}", .{d.line});
    }
    try w.writeAll("],\"consumers\":[");
    var emitted: usize = 0;
    for (wiring.services.items, 0..) |ref, i| {
        var seen = false;
        for (wiring.services.items[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.name, ref.name)) seen = true;
        }
        if (seen) continue;
        if (emitted > 0) try w.writeAll(",");
        emitted += 1;
        try w.writeAll("{\"name\":");
        try writeJsonStr(w, ref.name);
        try w.print(",\"consumers\":{d}}}", .{consumersOf(wiring, ref.name)});
    }
    try w.print("],\"dynamic\":{d}}},\"events\":[", .{wiring.dynamic_services});
    for (wiring.events.items, 0..) |ref, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"event\":");
        try writeJsonStr(w, ref.event);
        try w.writeAll(",\"module\":");
        try writeJsonStr(w, ref.module);
        try w.writeAll(",\"file\":");
        try writeJsonStr(w, ref.file);
        try w.print(",\"line\":{d},\"publishes\":{},\"subscribes\":{}}}", .{
            ref.line, ref.publishes, ref.subscribes,
        });
    }
    try w.print("],\"blind_bus_calls\":{d}", .{wiring.blind_bus_calls});
    try w.writeAll("}}\n");
}

// ─────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────

test "scanWiringSource hands every record to its Wiring at every allocation point (OOM scan)" {
    const allocator = std.testing.allocator;
    const src =
        \\pub fn initWith(ctx: *zmodu.ModuleContext) !void {
        \\    const db = ctx.service(Db, "db") orelse return error.MissingService;
        \\    try ctx.withService(Cache, "cache", &cache);
        \\    const bus = try ctx.eventBus(Tick);
        \\    _ = .{ db, bus };
        \\}
    ;
    const Scan = struct {
        fn run(a: std.mem.Allocator, rel: []const u8, content: []const u8) !void {
            var wiring = Wiring{};
            defer wiring.deinit(a);
            try scanWiringSource(std.testing.io, a, ".", rel, content, &wiring);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{ "src/modules/order/module.zig", src });
}

// The append site in `scanEntanglements` allocates four things in a row
// (`from_module`, `to_module`, `file`, then the append) with an `errdefer` guard
// on each — the same shape as the wiring scan above, but reached only through a
// filesystem walk. A one-file temp tree that really entangles two modules drives
// it: without a real record there is no `append`, and the scan would prove
// nothing. The bare `catch continue` around the file read is the other half —
// with it, an *injected* read failure is swallowed, no record is produced, and
// the run fails the `NoEntanglementFound` guard below, which
// `checkAllAllocationFailures` propagates verbatim (any non-OutOfMemory error is
// returned as-is; `SwallowedOutOfMemoryError` is only for runs that *succeed*
// despite a denied allocation). The read now re-raises `OutOfMemory` and skips
// only real I/O errors, so the red names the actual failure.
test "scanEntanglements hands every record to out at every allocation point (OOM scan)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const project_dir = path_buf[0..dir_len];

    try tmp.dir.createDirPath(io, "src/modules/alpha");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/alpha/module.zig", .data =
        \\const svc = @import("../../beta/service.zig");
        \\pub const x = svc;
        \\
    });

    const modules = [_]audit.ModuleRec{
        .{ .name = "alpha", .description = "", .deps = &.{}, .file = "src/modules/alpha/module.zig", .info_line = 1 },
        .{ .name = "beta", .description = "", .deps = &.{}, .file = "src/modules/beta/module.zig", .info_line = 1 },
    };

    const Scan = struct {
        fn run(a: std.mem.Allocator, project: []const u8, mods: []const audit.ModuleRec) !void {
            var out = std.ArrayList(Entanglement).empty;
            defer {
                for (out.items) |e| {
                    a.free(e.from_module);
                    a.free(e.to_module);
                    a.free(e.file);
                }
                out.deinit(a);
            }
            try scanEntanglements(std.testing.io, a, project, mods, &out, &.{});
            if (out.items.len == 0) return error.NoEntanglementFound;
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{ project_dir, modules[0..] });
}

test "moduleOfImport finds the module name behind any number of .." {
    try std.testing.expectEqualStrings("billing", moduleOfImport("../billing/x.zig").?);
    try std.testing.expectEqualStrings("billing", moduleOfImport("../../billing/x.zig").?);
    try std.testing.expectEqualStrings("billing", moduleOfImport("../../../billing/service.zig").?);
    try std.testing.expectEqualStrings("billing", moduleOfImport("./../billing/x.zig").?);
    try std.testing.expect(moduleOfImport("std") == null);
    try std.testing.expect(moduleOfImport("zmodu") == null);
}

test "doctor JSON reports the graph and the findings" {
    const report = graph_mod.Report{
        .nodes = &.{.{ .name = "a", .description = "", .dependencies = &.{}, .is_internal = false }},
        .findings = &.{.{ .kind = .orphan, .subject = "a" }},
        .max_depth = 0,
    };
    var buf: [4096]u8 = undefined;
    var stream = std.Io.Writer.fixed(&buf);
    try renderJson(report, &.{}, .{}, &.{}, false, &stream);
    const json = stream.buffered();
    try std.testing.expect(std.mem.indexOf(u8, json, "\"modules\":[{\"name\":\"a\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"kind\":\"orphan\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"ok\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"wiring\":{\"services\":{\"referenced\":[]") != null);
}

test "stringArgAt reads literals and refuses expressions" {
    const src =
        \\const a = ctx.service(Db, "db") orelse return error.MissingService;
        \\const b = try ctx.service(
        \\    Cache,
        \\    "cache",
        \\) orelse return null;
        \\const c = ctx.service(Db, service_name) orelse return null;
    ;
    const first = indexOfUncommented(src, "ctx.service(", 0).?;
    try std.testing.expectEqualStrings("db", stringArgAt(src, first).?);
    const second = indexOfUncommented(src, "ctx.service(", first + 1).?;
    try std.testing.expectEqualStrings("cache", stringArgAt(src, second).?);
    const third = indexOfUncommented(src, "ctx.service(", second + 1).?;
    try std.testing.expect(stringArgAt(src, third) == null);
}

test "typeArgAt reduces an eventBus argument to its type name" {
    try std.testing.expectEqualStrings("OrderEvent", typeArgAt("const b = try app.eventBus(order_mod.service.OrderEvent);", 0).?);
    try std.testing.expectEqualStrings("Tick", typeArgAt("const bus = try ctx.eventBus(Tick);", 0).?);
    try std.testing.expect(typeArgAt("const bus = try ctx.eventBus(pickEvent(flag));", 0) == null);
}

test "doctor reports unresolved services, consumer counts and event topology" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src/modules/cart");
    try tmp.dir.createDirPath(io, "src/modules/order");
    // The cart module asks for a service nobody registers, and for one that is
    // registered — the first is unresolved, the second is a consumer.
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/modules/cart/module.zig",
        .data =
        \\const std = @import("std");
        \\pub fn initWith(ctx: *zmodu.ModuleContext) !void {
        \\    const db = ctx.service(Db, "db") orelse return error.MissingService;
        \\    const cache = ctx.service(Cache, "cache") orelse return error.MissingService;
        \\    _ = .{ db, cache };
        \\}
        ,
    });
    // The order module acquires an event bus and never subscribes to it.
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/modules/order/module.zig",
        .data =
        \\pub fn initWith(ctx: *zmodu.ModuleContext) !void {
        \\    const bus = try ctx.eventBus(order_mod.service.OrderEvent);
        \\    _ = bus;
        \\}
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/main.zig",
        .data =
        \\pub fn main() !void {
        \\    var b = zmodu.builder(gpa, io);
        \\    _ = try b.withService(Db, "db", &db);
        \\}
        ,
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buf);
    const dir = path_buf[0..path_len];

    var wiring = Wiring{};
    defer wiring.deinit(allocator);
    try scanWiring(io, allocator, dir, &wiring);

    try std.testing.expectEqual(@as(usize, 2), wiring.services.items.len);
    try std.testing.expectEqual(@as(usize, 1), wiring.declarations.items.len);
    try std.testing.expectEqualStrings("db", wiring.declarations.items[0].name);
    try std.testing.expect(wiring.isRegistered("db"));
    try std.testing.expect(!wiring.isRegistered("cache"));
    try std.testing.expectEqual(@as(usize, 1), consumersOf(wiring, "db"));
    try std.testing.expectEqual(@as(usize, 1), wiring.events.items.len);
    try std.testing.expectEqualStrings("OrderEvent", wiring.events.items[0].event);
    try std.testing.expectEqualStrings("order", wiring.events.items[0].module);
    try std.testing.expect(!wiring.events.items[0].subscribes);

    var buf: [8192]u8 = undefined;
    var stream = std.Io.Writer.fixed(&buf);
    try renderWiring(wiring, 0, &stream);
    const text = stream.buffered();
    try std.testing.expect(std.mem.indexOf(u8, text, "[warn] unresolved service 'cache'") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "consumers: db = 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "OrderEvent: 1 acquisition(s), 0 subscribe site(s), 0 publish site(s)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "[warn] event 'OrderEvent' has no subscribe site") != null);
}

test "doctor says n/a instead of inventing wiring it cannot see" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/user");
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/modules/user/service.zig",
        .data =
        \\const name = "db";
        \\pub fn init(ctx: *zmodu.ModuleContext) !void {
        \\    const db = ctx.service(Db, name) orelse return null;
        \\    try self.event_bus.publish(.{ .id = 1 });
        \\    self.svc.subscribe(tenant, plan); // a domain call, not a bus
        \\}
        ,
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buf);

    var wiring = Wiring{};
    defer wiring.deinit(allocator);
    try scanWiring(io, allocator, path_buf[0..path_len], &wiring);

    // A non-literal name is not guessed at, and a bus whose type never appears
    // is counted as a blind call rather than attributed to some event.
    try std.testing.expectEqual(@as(usize, 0), wiring.services.items.len);
    try std.testing.expectEqual(@as(usize, 1), wiring.dynamic_services);
    try std.testing.expectEqual(@as(usize, 1), wiring.blind_bus_calls);
    try std.testing.expectEqual(@as(usize, 0), wiring.events.items.len);

    var buf: [4096]u8 = undefined;
    var stream = std.Io.Writer.fixed(&buf);
    try renderWiring(wiring, 8, &stream);
    const text = stream.buffered();
    try std.testing.expect(std.mem.indexOf(u8, text, "services: n/a (静态分析不可得)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "events: n/a (静态分析不可得)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "non-literal name — n/a (静态分析不可得)") != null);
}

test "doctorJsonFor sets ok=false on blocking boundary findings and emits valid JSON" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src/modules/orders");
    try tmp.dir.createDirPath(io, "src/modules/users");
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/modules/users/module.zig",
        .data = "pub const info = .{ .name = \"users\", .dependencies = &.{} };\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/modules/users/persistence.zig",
        .data = "pub const Repo = struct {};\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/modules/orders/module.zig",
        .data = "pub const info = .{ .name = \"orders\", .dependencies = &.{\"users\"} };\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/modules/orders/service.zig",
        .data = "const up = @import(\"../users/persistence.zig\");\npub fn f() void { _ = up; }\n",
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buf);

    const json = try doctorJsonFor(io, allocator, path_buf[0..path_len]);
    defer allocator.free(json);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(false, parsed.value.object.get("ok").?.bool);
    const boundaries = parsed.value.object.get("boundaries").?.array;
    try std.testing.expect(boundaries.items.len >= 1);
    try std.testing.expectEqualStrings("module-private-file", boundaries.items[0].object.get("kind").?.string);
}

test "scanEntanglements catches spaced, multiline, commented, and multi-per-line imports" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const project_dir = path_buf[0..dir_len];

    try tmp.dir.createDirPath(io, "src/modules/alpha");
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/modules/alpha/service.zig",
        .data =
        \\const std = @import("std"); const b1 = @import( "../beta/service.zig" );
        \\const b2 = @import // comment
        \\    (
        \\    "../gamma/api.zig"
        \\);
        \\// const ignored = @import("../beta/ignored.zig");
        \\const str = "@import(\"../beta/in_string.zig\")";
        \\
        ,
    });

    const modules = [_]audit.ModuleRec{
        .{ .name = "alpha", .description = "", .deps = &.{}, .file = "src/modules/alpha/module.zig", .info_line = 1 },
        .{ .name = "beta", .description = "", .deps = &.{}, .file = "src/modules/beta/module.zig", .info_line = 1 },
        .{ .name = "gamma", .description = "", .deps = &.{}, .file = "src/modules/gamma/module.zig", .info_line = 1 },
    };

    var out = std.ArrayList(Entanglement).empty;
    defer {
        for (out.items) |e| {
            allocator.free(e.from_module);
            allocator.free(e.to_module);
            allocator.free(e.file);
        }
        out.deinit(allocator);
    }
    try scanEntanglements(io, allocator, project_dir, &modules, &out, &.{});
    try std.testing.expectEqual(@as(usize, 2), out.items.len);
    try std.testing.expectEqualStrings("beta", out.items[0].to_module);
    try std.testing.expectEqualStrings("gamma", out.items[1].to_module);
}

test "moduleOfImport handles mixed separators and ignores non-escaping paths" {
    try std.testing.expectEqualStrings("billing", moduleOfImport("..\\billing\\service.zig").?);
    try std.testing.expectEqualStrings("billing", moduleOfImport("sub/../../billing/x.zig").?);
    try std.testing.expect(moduleOfImport("sub/../local.zig") == null);
    try std.testing.expect(moduleOfImport("foo/..bar/x.zig") == null);
}

test "stringArgAt skips nested call literals and isCommented ignores inline comments and strings" {
    const src =
        \\const a = ctx.service(@import("db.zig").Db, "db");
        \\const b = ctx.service(
        \\    // e.g. "commented"
        \\    Cache,
        \\    "cache",
        \\);
        \\const c = 1; // ctx.service(Db, "ignored")
        \\const d = "ctx.service(Db, \"also_ignored\")";
    ;
    const first = indexOfUncommented(src, "ctx.service(", 0).?;
    try std.testing.expectEqualStrings("db", stringArgAt(src, first).?);
    const second = indexOfUncommented(src, "ctx.service(", first + 1).?;
    try std.testing.expectEqualStrings("cache", stringArgAt(src, second).?);
    try std.testing.expect(indexOfUncommented(src, "ctx.service(", second + 1) == null);
}

test "doctor --update-baseline writes the baseline and still runs graph checks" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src/modules/alpha");
    try tmp.dir.createDirPath(io, "src/modules/beta");
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/modules/alpha/module.zig",
        .data = "pub const info = .{ .name = \"alpha\", .dependencies = &.{\"beta\"} };\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/modules/beta/module.zig",
        .data = "pub const info = .{ .name = \"beta\", .dependencies = &.{\"alpha\"} };\n",
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const project_dir = path_buf[0..dir_len];

    const status = run(io, allocator, &.{ project_dir, "--update-baseline", "--baseline", "modulith-baseline.txt" });
    try std.testing.expectEqual(@as(u8, 1), status);

    const baseline_file = try std.fs.path.join(allocator, &.{ project_dir, "modulith-baseline.txt" });
    defer allocator.free(baseline_file);
    try Dir.cwd().access(io, baseline_file, .{});
}

test "leftover batch4: doctor rejects option-looking allow values" {
    const allocator = std.testing.allocator;
    var opts = Options{};
    defer {
        for (opts.allowed.items) |a| allocator.free(a);
        opts.allowed.deinit(allocator);
        for (opts.allowed_domains.items) |a| allocator.free(a);
        opts.allowed_domains.deinit(allocator);
    }
    try std.testing.expectError(Error.CliUsage, parseArgs(allocator, &.{ "--allow", "--json" }, &opts));
    try std.testing.expectError(Error.CliUsage, parseArgs(allocator, &.{ "--allow-domain", "--skip-imports" }, &opts));
}
