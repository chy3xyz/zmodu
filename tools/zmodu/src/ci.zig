//! `zmodu ci` — one-shot quality gate for zmodu projects.
//!
//! Runs, in order: `zig build` (compile), `zig fmt --check`, `verify`
//! (structure/imports), `audit` (best-practice rules), `deadcode`, `doctor`
//! (architecture health: cycles + source-level entanglement), and `harden`
//! (performance and security best practices). `--ai` appends `ai audit`
//! (opt-in FDE boundary scan).
//! Exit: 0 all pass, 1 any step fails, 2 usage error.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const verify_mod = @import("verify.zig");
const audit_mod = @import("audit.zig");
const deadcode_mod = @import("deadcode.zig");
const doctor_mod = @import("doctor.zig");
const harden_mod = @import("harden.zig");
const ai_audit_mod = @import("ai_audit.zig");
const life_mod = @import("life.zig");

pub const usage =
    \\Usage: zmodu ci [dir] [--life] [--ai]
    \\
    \\One-shot quality gate: zig build + zig fmt --check + verify + audit + deadcode + doctor + harden.
    \\
    \\Options:
    \\  --life       record failing gates as life issues (.life/issues/, dedup'd by fingerprint)
    \\  --ai         also run `zmodu ai audit` (FDE boundary scan; blocking findings fail CI)
    \\  -h, --help   show this help
    \\
;

pub fn run(io: Io, allocator: std.mem.Allocator, args: []const []const u8) u8 {
    var dir: []const u8 = ".";
    var life_enabled = false;
    var ai_enabled = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            writeOut(io, usage) catch return 1;
            return 0;
        }
        if (std.mem.eql(u8, arg, "--life")) {
            life_enabled = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--ai")) {
            ai_enabled = true;
            continue;
        }
        if (arg.len > 0 and arg[0] == '-') return 2;
        dir = arg;
    }

    var failed = false;
    var results = std.ArrayList(life_mod.StepResult).empty;
    defer results.deinit(allocator);
    var owned = std.ArrayList([]const u8).empty;
    defer {
        for (owned.items) |p| allocator.free(p);
        owned.deinit(allocator);
    }

    var out_buf: [4096]u8 = undefined;
    var out_file = Io.File.stdout();
    var out_writer = out_file.writer(io, &out_buf);
    const stdout = &out_writer.interface;

    stdout.print("== zmodu ci (dir: {s}) ==\n", .{dir}) catch return 1;

    // 1. Compile (zig build).
    const build_res = std.process.run(allocator, io, .{
        .argv = &.{ "zig", "build" },
        .cwd = .{ .path = dir },
        .stdout_limit = .limited(8 * 1024 * 1024),
        .stderr_limit = .limited(8 * 1024 * 1024),
    }) catch |err| {
        recordStep(allocator, &results, &owned, "compile", false, @errorName(err));
        stdout.print("[compile] ERROR: cannot run `zig build`: {s}\n", .{@errorName(err)}) catch return 1;
        flushLife(io, allocator, dir, life_enabled, results.items, stdout) catch return 1;
        stdout.flush() catch return 1;
        return 1;
    };
    defer {
        allocator.free(build_res.stdout);
        allocator.free(build_res.stderr);
    }
    const build_ok = build_res.term.success();
    recordStep(allocator, &results, &owned, "compile", build_ok, if (build_ok) "zig build" else firstLine(build_res.stderr));
    if (build_ok) {
        stdout.print("[compile] PASS (zig build)\n", .{}) catch return 1;
    } else {
        failed = true;
        stdout.print("[compile] FAIL (zig build)\n", .{}) catch return 1;
        // A dead stdout means the report never reaches the caller — fail the
        // run instead of pretending the step reported.
        stdout.writeAll(build_res.stderr) catch return 1;
        stdout.writeAll(build_res.stdout) catch return 1;
    }

    // 2. zig fmt --check on existing top-level dirs (src/tools/examples).
    var fmt_args = std.ArrayList([]const u8).empty;
    defer fmt_args.deinit(allocator);
    fmt_args.appendSlice(allocator, &.{ "zig", "fmt", "--check" }) catch return 1;
    for ([_][]const u8{ "src", "tools", "examples" }) |sub| {
        const p = std.fs.path.join(allocator, &.{ dir, sub }) catch continue;
        defer allocator.free(p);
        if (dirExists(io, p)) {
            fmt_args.append(allocator, sub) catch return 1;
        }
    }
    if (fmt_args.items.len > 3) {
        const fmt_res = std.process.run(allocator, io, .{
            .argv = fmt_args.items,
            .cwd = .{ .path = dir },
            .stdout_limit = .limited(8 * 1024 * 1024),
            .stderr_limit = .limited(8 * 1024 * 1024),
        }) catch |err| {
            recordStep(allocator, &results, &owned, "fmt", false, @errorName(err));
            stdout.print("[fmt] ERROR: cannot run `zig fmt --check`: {s}\n", .{@errorName(err)}) catch return 1;
            flushLife(io, allocator, dir, life_enabled, results.items, stdout) catch return 1;
            stdout.flush() catch return 1;
            return 1;
        };
        defer {
            allocator.free(fmt_res.stdout);
            allocator.free(fmt_res.stderr);
        }
        const fmt_ok = fmt_res.term.success();
        recordStep(allocator, &results, &owned, "fmt", fmt_ok, if (fmt_ok) "zig fmt --check" else firstLine(fmt_res.stderr));
        if (fmt_ok) {
            stdout.print("[fmt] PASS (zig fmt --check)\n", .{}) catch return 1;
        } else {
            failed = true;
            stdout.print("[fmt] FAIL (zig fmt --check)\n", .{}) catch return 1;
            stdout.writeAll(fmt_res.stderr) catch return 1;
            stdout.writeAll(fmt_res.stdout) catch return 1;
        }
    } else {
        stdout.print("[fmt] SKIP (no src/tools/examples dirs)\n", .{}) catch return 1;
    }

    // 3. verify (structure/imports, in-process).
    const report = verify_mod.verifyProject(allocator, io, dir) catch |err| {
        recordStep(allocator, &results, &owned, "verify", false, @errorName(err));
        stdout.print("[verify] ERROR: {s}\n", .{@errorName(err)}) catch return 1;
        flushLife(io, allocator, dir, life_enabled, results.items, stdout) catch return 1;
        stdout.flush() catch return 1;
        return 1;
    };
    defer {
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
    recordStep(allocator, &results, &owned, "verify", report.pass, report.summary);
    if (report.pass) {
        stdout.print("[verify] PASS ({s})\n", .{report.summary}) catch return 1;
    } else {
        failed = true;
        stdout.print("[verify] FAIL ({s})\n", .{report.summary}) catch return 1;
        for (report.errors) |e| stdout.print("  {s}\n", .{e}) catch return 1;
    }

    // 4. audit (best-practice rules, in-process).
    const audit_json = audit_mod.auditJsonFor(io, allocator, dir) catch |err| {
        recordStep(allocator, &results, &owned, "audit", false, @errorName(err));
        stdout.print("[audit] ERROR: {s}\n", .{@errorName(err)}) catch return 1;
        flushLife(io, allocator, dir, life_enabled, results.items, stdout) catch return 1;
        stdout.flush() catch return 1;
        return 1;
    };
    defer allocator.free(audit_json);
    const audit_pass = jsonPassField(allocator, audit_json) catch false;
    recordStep(allocator, &results, &owned, "audit", audit_pass, if (audit_pass) "audit" else firstLine(audit_json));
    if (audit_pass) {
        stdout.print("[audit] PASS\n", .{}) catch return 1;
    } else {
        failed = true;
        stdout.print("[audit] FAIL\n", .{}) catch return 1;
        stdout.writeAll(audit_json) catch return 1;
    }

    // 5. deadcode (in-process; prints its own report).
    var dc_paths = std.ArrayList([]const u8).empty;
    defer dc_paths.deinit(allocator);
    var dc_owned = std.ArrayList([]const u8).empty;
    defer {
        for (dc_owned.items) |p| allocator.free(p);
        dc_owned.deinit(allocator);
    }
    dc_paths.append(allocator, "-j") catch return 1;
    for ([_][]const u8{ "src", "tools" }) |sub| {
        const abs = std.fs.path.resolve(allocator, &.{ dir, sub }) catch continue;
        if (dirExists(io, abs)) {
            dc_owned.append(allocator, abs) catch {
                allocator.free(abs);
                return 1;
            };
            dc_paths.append(allocator, abs) catch return 1;
        } else {
            allocator.free(abs);
        }
    }
    if (dc_paths.items.len > 1) {
        stdout.flush() catch return 1;
        const dc_code = deadcode_mod.run(io, allocator, dc_paths.items);
        if (dc_code == 0) {
            recordStep(allocator, &results, &owned, "deadcode", true, "deadcode");
            stdout.print("[deadcode] PASS\n", .{}) catch return 1;
        } else if (dc_code == 1) {
            failed = true;
            recordStep(allocator, &results, &owned, "deadcode", false, "dead declarations found");
            stdout.print("[deadcode] FAIL (dead declarations found)\n", .{}) catch return 1;
        } else {
            stdout.print("[deadcode] SKIP ({d})\n", .{dc_code}) catch return 1;
        }
    } else {
        stdout.print("[deadcode] SKIP (no src/tools dirs)\n", .{}) catch return 1;
    }

    // 6. doctor — architecture health (cycles + source-level entanglement). CI
    // already runs exactly this per example app, so folding it in means an app
    // author gets the same gate from one command. In-process: doctor prints its own
    // report, and exits 1 on blocking findings (2 on scan/IO error — fail-closed).
    {
        stdout.flush() catch return 1;
        const doc_code = doctor_mod.run(io, allocator, &.{dir});
        if (doc_code == 0) {
            recordStep(allocator, &results, &owned, "doctor", true, "doctor");
            stdout.print("[doctor] PASS (no cycles, no boundary violations)\n", .{}) catch return 1;
        } else if (doc_code == 1) {
            failed = true;
            recordStep(allocator, &results, &owned, "doctor", false, "architecture health");
            stdout.print("[doctor] FAIL (architecture health)\n", .{}) catch return 1;
        } else {
            failed = true;
            recordStep(allocator, &results, &owned, "doctor", false, "doctor execution error");
            stdout.print("[doctor] ERROR (exit {d})\n", .{doc_code}) catch return 1;
        }
    }

    // 7. harden — static performance and security scan. Advisory findings print
    // and do not fail the gate; blocking findings exit 1 (2 on scan/IO error — fail-closed).
    {
        stdout.flush() catch return 1;
        const harden_code = harden_mod.run(io, allocator, &.{dir});
        if (harden_code == 0) {
            recordStep(allocator, &results, &owned, "harden", true, "harden");
            stdout.print("[harden] PASS (no blocking performance or security findings)\n", .{}) catch return 1;
        } else if (harden_code == 1) {
            failed = true;
            recordStep(allocator, &results, &owned, "harden", false, "performance or security");
            stdout.print("[harden] FAIL (performance or security)\n", .{}) catch return 1;
        } else {
            failed = true;
            recordStep(allocator, &results, &owned, "harden", false, "harden execution error");
            stdout.print("[harden] ERROR (exit {d})\n", .{harden_code}) catch return 1;
        }
    }

    // 8. ai audit (opt-in --ai): FDE boundary scan. Advisory AI findings do not
    // fail; blocking findings exit 1 (2 on scan/IO error — fail-closed).
    if (ai_enabled) {
        stdout.flush() catch return 1;
        const ai_code = ai_audit_mod.run(io, allocator, &.{dir});
        if (ai_code == 0) {
            recordStep(allocator, &results, &owned, "ai", true, "ai audit");
            stdout.print("[ai] PASS (no blocking AI boundary findings)\n", .{}) catch return 1;
        } else if (ai_code == 1) {
            failed = true;
            recordStep(allocator, &results, &owned, "ai", false, "AI boundary");
            stdout.print("[ai] FAIL (AI boundary findings)\n", .{}) catch return 1;
        } else {
            failed = true;
            recordStep(allocator, &results, &owned, "ai", false, "ai audit execution error");
            stdout.print("[ai] ERROR (exit {d})\n", .{ai_code}) catch return 1;
        }
    }

    // --life: failing gates become life issues (dedup'd by fingerprint). This
    // is a side-channel record — it must never change ci's own exit code.
    flushLife(io, allocator, dir, life_enabled, results.items, stdout) catch return 1;

    if (failed) {
        stdout.print("summary: FAIL\n", .{}) catch return 1;
    } else {
        stdout.print("summary: PASS\n", .{}) catch return 1;
    }
    stdout.flush() catch return 1;
    return if (failed) 1 else 0;
}

fn flushLife(
    io: Io,
    allocator: std.mem.Allocator,
    dir: []const u8,
    life_enabled: bool,
    results: []const life_mod.StepResult,
    stdout: anytype,
) !void {
    if (!life_enabled) return;
    var any_failed = false;
    for (results) |r| {
        if (!r.ok) {
            any_failed = true;
            break;
        }
    }
    if (any_failed) {
        life_mod.recordCi(io, allocator, dir, results) catch {
            try stdout.print("[life] ERROR: failed to record life issues\n", .{});
        };
    }
}

fn writeOut(io: Io, s: []const u8) !void {
    var out_buf: [4096]u8 = undefined;
    var out_file = Io.File.stdout();
    var out_writer = out_file.writer(io, &out_buf);
    const stdout = &out_writer.interface;
    try stdout.writeAll(s);
    try stdout.flush();
}

fn dirExists(io: Io, path: []const u8) bool {
    var d = Dir.cwd().openDir(io, path, .{}) catch return false;
    d.close(io);
    return true;
}

fn firstLine(s: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, s, '\n') orelse s.len;
    const line = std.mem.trim(u8, s[0..end], " \t\r");
    return if (line.len > 200) line[0..200] else line;
}

fn recordStep(allocator: std.mem.Allocator, results: *std.ArrayList(life_mod.StepResult), owned: *std.ArrayList([]const u8), name: []const u8, ok: bool, detail: []const u8) void {
    const d = allocator.dupe(u8, detail) catch return;
    owned.append(allocator, d) catch {
        allocator.free(d);
        return;
    };
    results.append(allocator, .{ .name = name, .ok = ok, .detail = d }) catch return;
}

fn jsonPassField(allocator: std.mem.Allocator, json: []const u8) !bool {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidAuditJson;
    const pass = parsed.value.object.get("pass") orelse return error.InvalidAuditJson;
    if (pass != .bool) return error.InvalidAuditJson;
    return pass.bool;
}
