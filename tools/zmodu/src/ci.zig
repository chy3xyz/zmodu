//! `zmodu ci` — one-shot quality gate for zmodu projects.
//!
//! Runs, in order: `zig build` (compile), `zig fmt --check`, `zig build test`
//! (test; only when compile passed, unless `--skip-tests` or the project has
//! no `test` step), `verify` (structure/imports), `audit` (best-practice
//! rules), `deadcode`, `doctor` (architecture health: cycles + source-level
//! entanglement), and `harden` (performance and security best practices).
//! `--ai` appends `ai audit` (opt-in FDE boundary scan).
//!
//! Full compile/test logs go to `<dir>/.zmodu/ci-build.log` and
//! `<dir>/.zmodu/ci-test.log`; stdout gets bounded summaries (or one compact
//! JSON report with `--json`).
//! Exit: 0 all pass, 1 any step fails, 2 usage error.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const verify_mod = @import("verify.zig");
const audit_mod = @import("audit.zig");
const doctor_mod = @import("doctor.zig");
const harden_mod = @import("harden.zig");
const ai_audit_mod = @import("ai_audit.zig");
const life_mod = @import("life.zig");
const log_filter = @import("ci_log_filter.zig");
const dc_analyze = @import("deadcode/analyze.zig");
const dc_scanner = @import("deadcode/scanner.zig");
const dc_report = @import("deadcode/report.zig");

pub const usage =
    \\Usage: zmodu ci [dir] [--life] [--ai] [--skip-tests] [--json]
    \\
    \\One-shot quality gate: zig build + zig fmt --check + zig build test + verify + audit + deadcode + doctor + harden.
    \\
    \\Options:
    \\  --skip-tests  skip `zig build test` (reported as skipped, never as passing tests)
    \\  --json        output one compact JSON report on stdout (pass, tests, steps)
    \\  --life        record failing gates as life issues (.life/issues/, dedup'd by fingerprint)
    \\  --ai          also run `zmodu ai audit` (FDE boundary scan; blocking findings fail CI)
    \\  -h, --help    show this help
    \\
;

const JsonStep = struct {
    name: []const u8,
    pass: bool,
    status: []const u8,
    summary: []const u8,
};

const RootJson = struct {
    pass: bool,
    tests: []const u8,
    steps: []const JsonStep,
};

fn timeoutVal(secs: i64) Io.Timeout {
    return .{ .duration = .{ .raw = Io.Duration.fromSeconds(secs), .clock = .awake } };
}

pub fn run(io: Io, allocator: std.mem.Allocator, args: []const []const u8) u8 {
    var dir: []const u8 = ".";
    var life_enabled = false;
    var ai_enabled = false;
    var skip_tests = false;
    var json_mode = false;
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
        if (std.mem.eql(u8, arg, "--skip-tests")) {
            skip_tests = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--json")) {
            json_mode = true;
            continue;
        }
        if (arg.len > 0 and arg[0] == '-') return 2;
        dir = arg;
    }

    var results = std.ArrayList(life_mod.StepResult).empty;
    defer results.deinit(allocator);
    var owned = std.ArrayList([]const u8).empty;
    defer {
        for (owned.items) |p| allocator.free(p);
        owned.deinit(allocator);
    }
    var json_steps = std.ArrayList(JsonStep).empty;
    defer json_steps.deinit(allocator);
    var tests_state: []const u8 = "skipped";

    var out_buf: [4096]u8 = undefined;
    var out_file = Io.File.stdout();
    var out_writer = out_file.writer(io, &out_buf);
    const stdout = &out_writer.interface;

    if (!json_mode) stdout.print("== zmodu ci (dir: {s}) ==\n", .{dir}) catch return 1;

    var ctx = CiCtx{
        .io = io,
        .allocator = allocator,
        .dir = dir,
        .json_mode = json_mode,
        .results = &results,
        .owned = &owned,
        .json_steps = &json_steps,
        .stdout = stdout,
    };
    runSteps(&ctx, ai_enabled, skip_tests, &tests_state);
    const failed = ctx.failed;
    flushLife(io, allocator, dir, life_enabled, results.items);

    if (json_mode) {
        const root = RootJson{ .pass = !failed, .tests = tests_state, .steps = json_steps.items };
        const bytes = std.json.Stringify.valueAlloc(allocator, root, .{}) catch return 1;
        defer allocator.free(bytes);
        const line = allocator.print("{s}\n", .{bytes}) catch return 1;
        defer allocator.free(line);
        writeOut(io, line) catch return 1;
    } else {
        if (failed) {
            stdout.print("summary: FAIL\n", .{}) catch return 1;
        } else {
            stdout.print("summary: PASS\n", .{}) catch return 1;
        }
        stdout.flush() catch return 1;
    }
    return if (failed) 1 else 0;
}

const CiCtx = struct {
    io: Io,
    allocator: std.mem.Allocator,
    dir: []const u8,
    json_mode: bool,
    failed: bool = false,
    results: *std.ArrayList(life_mod.StepResult),
    owned: *std.ArrayList([]const u8),
    json_steps: *std.ArrayList(JsonStep),
    stdout: *std.Io.Writer,
};

fn addStep(c: *CiCtx, life_name: []const u8, json_name: []const u8, life_ok: bool, json_pass: bool, status: []const u8, life_detail: []const u8, summary_text: []const u8) void {
    const js = log_filter.compactSummary(c.allocator, summary_text, 3, 500) catch
        c.allocator.dupe(u8, firstLine(summary_text)) catch return;
    c.owned.append(c.allocator, js) catch {
        c.allocator.free(js);
        return;
    };
    recordStep(c.allocator, c.results, c.owned, life_name, life_ok, life_detail);
    c.json_steps.append(c.allocator, .{ .name = json_name, .pass = json_pass, .status = status, .summary = js }) catch return;
}

fn writeCiLog(io: Io, allocator: std.mem.Allocator, dir: []const u8, name: []const u8, first: []const u8, second: []const u8) bool {
    const parent = std.fs.path.join(allocator, &.{ dir, ".zmodu" }) catch return false;
    defer allocator.free(parent);
    Dir.cwd().createDirPath(io, parent) catch return false;
    const path = std.fs.path.join(allocator, &.{ parent, name }) catch return false;
    defer allocator.free(path);
    const file = Dir.cwd().createFile(io, path, .{}) catch return false;
    defer file.close(io);
    file.writeStreamingAll(io, first) catch return false;
    if (first.len > 0 and second.len > 0 and first[first.len - 1] != '\n') {
        file.writeStreamingAll(io, "\n") catch return false;
    }
    file.writeStreamingAll(io, second) catch return false;
    return true;
}

fn recordStep(allocator: std.mem.Allocator, results: *std.ArrayList(life_mod.StepResult), owned: *std.ArrayList([]const u8), name: []const u8, ok: bool, detail: []const u8) void {
    const d = allocator.dupe(u8, detail) catch return;
    owned.append(allocator, d) catch {
        allocator.free(d);
        return;
    };
    results.append(allocator, .{ .name = name, .ok = ok, .detail = d }) catch return;
}

fn runSteps(ctx: *CiCtx, ai_enabled: bool, skip_tests: bool, tests_state: *([]const u8)) void {
    const build_ok = stepCompile(ctx);
    stepFmt(ctx);
    stepTest(ctx, skip_tests, build_ok, tests_state);
    stepVerify(ctx);
    stepAudit(ctx);
    stepDeadcode(ctx);
    stepDoctor(ctx);
    stepHarden(ctx);
    if (ai_enabled) stepAi(ctx);
}

fn flushLife(io: Io, allocator: std.mem.Allocator, dir: []const u8, life_enabled: bool, results: []const life_mod.StepResult) void {
    if (!life_enabled) return;
    var any_failed = false;
    for (results) |r| {
        if (!r.ok) {
            any_failed = true;
            break;
        }
    }
    if (any_failed) {
        life_mod.recordCi(io, allocator, dir, results) catch |err| {
            std.log.err("life: failed to record ci issues: {s}", .{@errorName(err)});
        };
    }
}

const DeadcodeResult = struct {
    code: u8,
    report: []const u8,
    dead_count: usize,
    unused_count: usize,
};

fn deadcodeInProcess(alloc: std.mem.Allocator, io: Io, paths: []const []const u8) !DeadcodeResult {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const cwd = cwd_buf[0..cwd_len];

    const files = try dc_scanner.scan(alloc, io, cwd, paths, .{ .gitignore = true });
    if (files.len == 0) return .{ .code = 2, .report = "no .zig files found", .dead_count = 0, .unused_count = 0 };

    const max_source_bytes: usize = 16 * 1024 * 1024;
    var sources: std.ArrayList(dc_analyze.File) = .empty;
    var root_paths: std.ArrayList([]const u8) = .empty;
    for (files) |f| {
        const content = Dir.cwd().readFileAlloc(io, f.path, alloc, .limited(max_source_bytes)) catch continue;
        const source: [:0]u8 = try alloc.allocSentinel(u8, content.len, 0);
        @memcpy(source[0..content.len], content);
        source[content.len] = 0;
        try sources.append(alloc, .{ .path = f.path, .display_path = f.display, .source = source });
    }
    for (paths) |p| {
        const abs = std.fs.path.resolve(alloc, &.{ cwd, p }) catch continue;
        try root_paths.append(alloc, abs);
    }

    var result = try dc_analyze.analyze(alloc, sources.items, .{
        .include_pub = false,
        .no_tests = false,
        .no_members = false,
        .binary = false,
        .no_files = false,
        .root_file_paths = root_paths.items,
    });
    defer result.deinit();

    const human = try dc_report.formatHuman(alloc, &result, sources.items, .{ .json = false, .verbose = false });
    const code: u8 = if (result.findings.len > 0 or result.unused_files.len > 0) 1 else 0;
    return .{
        .code = code,
        .report = human,
        .dead_count = result.summary.dead,
        .unused_count = result.unused_files.len,
    };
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
fn stepCompile(c: *CiCtx) bool {
    const build_res = std.process.run(c.allocator, c.io, .{
        .argv = &.{ "zig", "build" },
        .cwd = .{ .path = c.dir },
        .stdout_limit = .limited(8 * 1024 * 1024),
        .stderr_limit = .limited(8 * 1024 * 1024),
        .timeout = timeoutVal(600),
    }) catch |err| {
        c.failed = true;
        addStep(c, "compile", "build", false, false, "failed", @errorName(err), @errorName(err));
        if (!c.json_mode) c.stdout.print("[compile] ERROR: cannot run `zig build`: {s}\n", .{@errorName(err)}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        return false;
    };
    defer {
        c.allocator.free(build_res.stdout);
        c.allocator.free(build_res.stderr);
    }
    const build_ok = build_res.term.success();
    if (build_ok) {
        addStep(c, "compile", "build", true, true, "passed", "zig build", "zig build");
        if (!c.json_mode) c.stdout.print("[compile] PASS (zig build)\n", .{}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        return true;
    }

    c.failed = true;
    const log_written = writeCiLog(c.io, c.allocator, c.dir, "ci-build.log", build_res.stderr, build_res.stdout);
    var err_res = log_filter.extractErrorFilter(c.allocator, build_res.stderr, 5, 40) catch {
        addStep(c, "compile", "build", false, false, "failed", firstLine(build_res.stderr), firstLine(build_res.stderr));
        if (!c.json_mode) c.stdout.print("[compile] FAIL (zig build)\n{s}\n", .{firstLine(build_res.stderr)}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        return false;
    };
    defer err_res.deinit(c.allocator);
    if (err_res.total_blocks == 0 and build_res.stdout.len > 0) {
        const out_res = log_filter.extractErrorFilter(c.allocator, build_res.stdout, 5, 40) catch null;
        if (out_res) |or_val| {
            if (or_val.total_blocks > 0) {
                err_res.deinit(c.allocator);
                err_res = or_val;
            } else {
                or_val.deinit(c.allocator);
            }
        }
    }
    const log_hint: []const u8 = if (log_written) "full log in .zmodu/ci-build.log" else "ci-build.log unavailable";
    if (err_res.text.len > 0) {
        const header_owned = c.allocator.print("zig build failed (showing first {d} of {d} error blocks; {s})", .{ err_res.shown_blocks, err_res.total_blocks, log_hint }) catch null;
        defer if (header_owned) |h| c.allocator.free(h);
        const header: []const u8 = header_owned orelse "zig build failed";
        if (!c.json_mode) c.stdout.print("[compile] FAIL (zig build)\n{s}\n{s}\n", .{ header, err_res.text }) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        addStep(c, "compile", "build", false, false, "failed", firstLine(err_res.text), err_res.text);
        return false;
    }

    const fb_err = log_filter.headLines(c.allocator, build_res.stderr, 30) catch return false;
    defer c.allocator.free(fb_err);
    const fb_out = if (fb_err.len == 0 and build_res.stdout.len > 0)
        log_filter.headLines(c.allocator, build_res.stdout, 30) catch null
    else
        null;
    defer if (fb_out) |b| c.allocator.free(b);
    const body = if (fb_out) |b| b else fb_err;
    if (!c.json_mode) {
        c.stdout.print("[compile] FAIL (zig build)\n{s}\n", .{log_hint}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        if (body.len > 0) c.stdout.print("{s}\n", .{body}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
    }
    addStep(c, "compile", "build", false, false, "failed", if (body.len > 0) firstLine(body) else "zig build failed", body);
    return false;
}
fn stepFmt(c: *CiCtx) void {
    var fmt_args = std.ArrayList([]const u8).empty;
    defer fmt_args.deinit(c.allocator);
    fmt_args.appendSlice(c.allocator, &.{ "zig", "fmt", "--check" }) catch return;
    for ([_][]const u8{ "src", "tools", "examples" }) |sub| {
        const p = std.fs.path.join(c.allocator, &.{ c.dir, sub }) catch continue;
        defer c.allocator.free(p);
        if (dirExists(c.io, p)) fmt_args.append(c.allocator, sub) catch return;
    }
    if (fmt_args.items.len <= 3) {
        addStep(c, "fmt", "fmt", true, true, "skipped", "fmt skipped (no src/tools/examples dirs)", "fmt skipped (no src/tools/examples dirs)");
        if (!c.json_mode) c.stdout.print("[fmt] SKIP (no src/tools/examples dirs)\n", .{}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        return;
    }
    const fmt_res = std.process.run(c.allocator, c.io, .{
        .argv = fmt_args.items,
        .cwd = .{ .path = c.dir },
        .stdout_limit = .limited(8 * 1024 * 1024),
        .stderr_limit = .limited(8 * 1024 * 1024),
    }) catch |err| {
        c.failed = true;
        addStep(c, "fmt", "fmt", false, false, "failed", @errorName(err), @errorName(err));
        if (!c.json_mode) c.stdout.print("[fmt] ERROR: cannot run `zig fmt --check`: {s}\n", .{@errorName(err)}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        return;
    };
    defer {
        c.allocator.free(fmt_res.stdout);
        c.allocator.free(fmt_res.stderr);
    }
    if (fmt_res.term.success()) {
        addStep(c, "fmt", "fmt", true, true, "passed", "zig fmt --check", "zig fmt --check");
        if (!c.json_mode) c.stdout.print("[fmt] PASS (zig fmt --check)\n", .{}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        return;
    }
    c.failed = true;
    const fb = log_filter.headLines(c.allocator, fmt_res.stderr, 10) catch return;
    defer c.allocator.free(fb);
    const fb2: ?[]u8 = if (fb.len == 0) (log_filter.headLines(c.allocator, fmt_res.stdout, 10) catch return) else null;
    defer if (fb2) |b| c.allocator.free(b);
    const shown: []const u8 = if (fb2) |b| b else fb;
    if (!c.json_mode) c.stdout.print("[fmt] FAIL (zig fmt --check)\n{s}\n", .{shown}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
    addStep(c, "fmt", "fmt", false, false, "failed", if (shown.len > 0) firstLine(shown) else "zig fmt --check failed", shown);
}
fn stepTest(c: *CiCtx, skip_tests: bool, build_ok: bool, tests_out: *([]const u8)) void {
    if (skip_tests) {
        tests_out.* = "skipped";
        addStep(c, "test", "test", true, true, "skipped", "skipped (--skip-tests)", "skipped (--skip-tests)");
        if (!c.json_mode) c.stdout.print("[test] SKIPPED (--skip-tests)\n", .{}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        return;
    }
    if (!build_ok) {
        tests_out.* = "skipped";
        addStep(c, "test", "test", true, true, "skipped", "skipped (compile failed)", "skipped (compile failed)");
        if (!c.json_mode) c.stdout.print("[test] SKIPPED (compile failed)\n", .{}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        return;
    }

    // Test runs only when `zig build` succeeded.
    const bpath = std.fs.path.join(c.allocator, &.{ c.dir, "build.zig" }) catch return;
    defer c.allocator.free(bpath);
    if (Dir.cwd().readFileAlloc(c.io, bpath, c.allocator, .limited(4096 * 1024))) |content| {
        defer c.allocator.free(content);
        if (std.mem.indexOf(u8, content, "\"test\"") == null) {
            markNoTestStep(c, tests_out);
            return;
        }
    } else |_| {}

    const res = std.process.run(c.allocator, c.io, .{
        .argv = &.{ "zig", "build", "test" },
        .cwd = .{ .path = c.dir },
        .stdout_limit = .limited(16 * 1024 * 1024),
        .stderr_limit = .limited(16 * 1024 * 1024),
        .timeout = timeoutVal(300),
    }) catch |err| {
        c.failed = true;
        tests_out.* = "ran";
        const base_msg: []const u8 = if (err == error.Timeout) "zig build test timed out after 300s" else "cannot run zig build test";
        const msg_owned = c.allocator.print("{s} ({s})", .{ base_msg, @errorName(err) }) catch null;
        defer if (msg_owned) |m| c.allocator.free(m);
        const msg: []const u8 = msg_owned orelse base_msg;
        addStep(c, "test", "test", false, false, "failed", msg, msg);
        if (!c.json_mode) c.stdout.print("[test] FAIL: {s} ({s})\nfull test log: .zmodu/ci-test.log\n", .{ msg, @errorName(err) }) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        _ = writeCiLog(c.io, c.allocator, c.dir, "ci-test.log", @errorName(err), "");
        return;
    };
    defer {
        c.allocator.free(res.stdout);
        c.allocator.free(res.stderr);
    }

    const ok = res.term.success();
    _ = writeCiLog(c.io, c.allocator, c.dir, "ci-test.log", res.stdout, res.stderr);
    if (ok) {
        tests_out.* = "ran";
        addStep(c, "test", "test", true, true, "passed", "zig build test passed", "zig build test");
        if (!c.json_mode) c.stdout.print("[test] PASS (zig build test)\n", .{}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        return;
    }

    if (std.mem.indexOf(u8, res.stderr, "no step named 'test'") != null or
        std.mem.indexOf(u8, res.stderr, "no step named \"test\"") != null or
        std.mem.indexOf(u8, res.stdout, "no step named 'test'") != null)
    {
        markNoTestStep(c, tests_out);
        return;
    }

    c.failed = true;
    tests_out.* = "ran";
    const combined = std.mem.concat(c.allocator, u8, &.{ res.stderr, res.stdout }) catch {
        addStep(c, "test", "test", false, false, "failed", "zig build test failed", "zig build test failed");
        return;
    };
    defer c.allocator.free(combined);
    const summary = log_filter.extractTestFailureSummary(c.allocator, combined, 40) catch return;
    defer c.allocator.free(summary);
    if (!c.json_mode) {
        c.stdout.print("[test] FAIL (zig build test)\n{s}\n", .{summary}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        c.stdout.print("full test log: .zmodu/ci-test.log\n", .{}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
    }
    addStep(c, "test", "test", false, false, "failed", if (summary.len > 0) firstLine(summary) else "zig build test failed", summary);
}

fn markNoTestStep(c: *CiCtx, tests_out: *([]const u8)) void {
    tests_out.* = "no-test-step";
    addStep(c, "test", "test", true, true, "skipped", "no test step in build.zig; skipped", "no test step in build.zig; skipped");
    if (!c.json_mode) c.stdout.print("[test] SKIPPED (no test step in build.zig; skipped)\n", .{}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
}
fn stepVerify(c: *CiCtx) void {
    const report = verify_mod.verifyProject(c.allocator, c.io, c.dir) catch |err| {
        c.failed = true;
        addStep(c, "verify", "verify", false, false, "failed", @errorName(err), @errorName(err));
        if (!c.json_mode) c.stdout.print("[verify] ERROR: {s}\n", .{@errorName(err)}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        return;
    };
    defer {
        for (report.checks) |chk| {
            if (chk.status == .pass or chk.status == .skip) {
                if (chk.details) |d| c.allocator.free(d);
            }
        }
        c.allocator.free(report.checks);
        for (report.errors) |e| c.allocator.free(e);
        c.allocator.free(report.errors);
        for (report.warnings) |w| c.allocator.free(w);
        c.allocator.free(report.warnings);
        c.allocator.free(report.summary);
    }

    addStep(c, "verify", "verify", report.pass, report.pass, if (report.pass) "passed" else "failed", report.summary, report.summary);
    if (report.pass) {
        if (!c.json_mode) c.stdout.print("[verify] PASS ({s})\n", .{report.summary}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        return;
    }
    c.failed = true;
    if (!c.json_mode) {
        c.stdout.print("[verify] FAIL ({s})\n", .{report.summary}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        for (report.errors, 0..) |e, i| {
            if (i >= 10) {
                c.stdout.print("  ... {d} more\n", .{report.errors.len - 10}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
                break;
            }
            c.stdout.print("  {s}\n", .{e}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        }
    }
}

fn stepAudit(c: *CiCtx) void {
    const audit_json = audit_mod.auditJsonFor(c.io, c.allocator, c.dir) catch |err| {
        c.failed = true;
        addStep(c, "audit", "audit", false, false, "failed", @errorName(err), @errorName(err));
        if (!c.json_mode) c.stdout.print("[audit] ERROR: {s}\n", .{@errorName(err)}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        return;
    };
    defer c.allocator.free(audit_json);
    const audit_pass = log_filter.jsonBoolField(c.allocator, audit_json, "pass") catch false;
    if (audit_pass) {
        addStep(c, "audit", "audit", true, true, "passed", "audit", "audit");
        if (!c.json_mode) c.stdout.print("[audit] PASS\n", .{}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        return;
    }
    c.failed = true;
    const summary = log_filter.formatAuditFailureSummary(c.allocator, audit_json, 20) catch return;
    defer c.allocator.free(summary);
    if (!c.json_mode) {
        c.stdout.print("[audit] FAIL\n", .{}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        if (summary.len > 0) {
            c.stdout.print("{s}", .{summary}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
            if (summary[summary.len - 1] != '\n') c.stdout.print("\n", .{}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        }
    }
    addStep(c, "audit", "audit", false, false, "failed", if (summary.len > 0) firstLine(summary) else "audit failed", summary);
}
fn stepDeadcode(c: *CiCtx) void {
    var dc_paths = std.ArrayList([]const u8).empty;
    defer dc_paths.deinit(c.allocator);
    var dc_owned = std.ArrayList([]const u8).empty;
    defer {
        for (dc_owned.items) |p| c.allocator.free(p);
        dc_owned.deinit(c.allocator);
    }
    for ([_][]const u8{ "src", "tools" }) |sub| {
        const abs = std.fs.path.resolve(c.allocator, &.{ c.dir, sub }) catch continue;
        if (dirExists(c.io, abs)) {
            dc_owned.append(c.allocator, abs) catch {
                c.allocator.free(abs);
                continue;
            };
            dc_paths.append(c.allocator, abs) catch return;
        } else {
            c.allocator.free(abs);
        }
    }
    if (dc_paths.items.len == 0) {
        addStep(c, "deadcode", "deadcode", true, true, "skipped", "no src/tools dirs", "no src/tools dirs");
        if (!c.json_mode) c.stdout.print("[deadcode] SKIP (no src/tools dirs)\n", .{}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        return;
    }

    var arena = std.heap.ArenaAllocator.init(c.allocator);
    defer arena.deinit();
    const outcome = deadcodeInProcess(arena.allocator(), c.io, dc_paths.items) catch |err| {
        c.failed = true;
        addStep(c, "deadcode", "deadcode", false, false, "failed", @errorName(err), @errorName(err));
        if (!c.json_mode) c.stdout.print("[deadcode] ERROR: {s}\n", .{@errorName(err)}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        return;
    };

    const msg_owned = c.allocator.print("{d} dead declarations, {d} unused modules", .{ outcome.dead_count, outcome.unused_count }) catch null;
    defer if (msg_owned) |m| c.allocator.free(m);
    const msg: []const u8 = msg_owned orelse "deadcode";
    if (outcome.code == 0) {
        addStep(c, "deadcode", "deadcode", true, true, "passed", msg, msg);
        if (!c.json_mode) c.stdout.print("[deadcode] PASS\n", .{}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
    } else if (outcome.code == 1) {
        c.failed = true;
        const lines_owned = log_filter.headLines(c.allocator, outcome.report, 15) catch null;
        defer if (lines_owned) |l| c.allocator.free(l);
        const lines: []const u8 = lines_owned orelse msg;
        if (!c.json_mode) c.stdout.print("[deadcode] FAIL ({s})\n{s}\n", .{ msg, lines }) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        addStep(c, "deadcode", "deadcode", false, false, "failed", msg, lines);
    } else {
        addStep(c, "deadcode", "deadcode", true, true, "skipped", msg, msg);
        if (!c.json_mode) c.stdout.print("[deadcode] SKIP ({d})\n", .{outcome.code}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
    }
}
fn stepDoctor(c: *CiCtx) void {
    const doc_json = doctor_mod.doctorJsonFor(c.io, c.allocator, c.dir) catch |err| {
        c.failed = true;
        addStep(c, "doctor", "doctor", false, false, "failed", @errorName(err), @errorName(err));
        if (!c.json_mode) c.stdout.print("[doctor] ERROR ({s})\n", .{@errorName(err)}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        return;
    };
    defer c.allocator.free(doc_json);
    const doc_ok = log_filter.jsonBoolField(c.allocator, doc_json, "ok") catch false;
    if (doc_ok) {
        addStep(c, "doctor", "doctor", true, true, "passed", "doctor", "doctor");
        if (!c.json_mode) c.stdout.print("[doctor] PASS (no cycles, no boundary violations)\n", .{}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        return;
    }
    c.failed = true;
    const summary = log_filter.formatDoctorFailureSummary(c.allocator, doc_json, 20) catch return;
    defer c.allocator.free(summary);
    if (!c.json_mode) {
        c.stdout.print("[doctor] FAIL (architecture health)\n", .{}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        if (summary.len > 0) c.stdout.print("{s}\n", .{summary}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
    }
    addStep(c, "doctor", "doctor", false, false, "failed", if (summary.len > 0) firstLine(summary) else "architecture health", summary);
}

fn stepHarden(c: *CiCtx) void {
    const harden_json = harden_mod.hardenJsonFor(c.io, c.allocator, c.dir) catch |err| {
        c.failed = true;
        addStep(c, "harden", "harden", false, false, "failed", @errorName(err), @errorName(err));
        if (!c.json_mode) c.stdout.print("[harden] ERROR ({s})\n", .{@errorName(err)}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        return;
    };
    defer c.allocator.free(harden_json);
    const harden_ok = log_filter.jsonBoolField(c.allocator, harden_json, "pass") catch false;
    if (harden_ok) {
        addStep(c, "harden", "harden", true, true, "passed", "harden", "harden");
        if (!c.json_mode) c.stdout.print("[harden] PASS (no blocking performance or security findings)\n", .{}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        return;
    }
    c.failed = true;
    const summary = log_filter.formatHardenFailureSummary(c.allocator, harden_json, 20) catch return;
    defer c.allocator.free(summary);
    if (!c.json_mode) {
        c.stdout.print("[harden] FAIL (performance or security)\n", .{}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
        if (summary.len > 0) c.stdout.print("{s}\n", .{summary}) catch |werr| std.log.debug("ci: write/close failed ({s})", .{@errorName(werr)});
    }
    addStep(c, "harden", "harden", false, false, "failed", if (summary.len > 0) firstLine(summary) else "harden failed", summary);
}

fn stepAi(c: *CiCtx) void {
    if (!c.json_mode) {
        const code = ai_audit_mod.run(c.io, c.allocator, &.{c.dir});
        const ok = code == 0;
        if (!ok) c.failed = true;
        addStep(c, "ai", "ai", ok, ok, if (ok) "passed" else "failed", "ai audit", "ai audit");
        return;
    }
    var report = ai_audit_mod.scanDir(c.io, c.allocator, c.dir) catch |err| {
        c.failed = true;
        addStep(c, "ai", "ai", false, false, "failed", @errorName(err), @errorName(err));
        return;
    };
    defer report.deinit(c.allocator);
    const blocking = report.blockingCount();
    const ok = blocking == 0;
    if (!ok) c.failed = true;
    const msg_owned = c.allocator.print("{d} blocking AI boundary finding(s)", .{blocking}) catch null;
    defer if (msg_owned) |m| c.allocator.free(m);
    const msg: []const u8 = msg_owned orelse "ai audit failed";
    addStep(c, "ai", "ai", ok, ok, if (ok) "passed" else "failed", msg, msg);
}

test {
    _ = @import("ci_log_filter.zig");
}

test "ci helpers: deadcodeInProcess and addStep lifecycle on tmp project" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "pub fn liveEntry() void {}\nfn unusedFn() void {}\n" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buf);
    const abs_path = path_buf[0..path_len];
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const out = try deadcodeInProcess(arena.allocator(), io, &.{abs_path});
    try std.testing.expect(out.report.len > 0);

    var results = std.ArrayList(life_mod.StepResult).empty;
    defer results.deinit(alloc);
    var owned = std.ArrayList([]const u8).empty;
    defer {
        for (owned.items) |item| alloc.free(item);
        owned.deinit(alloc);
    }
    var js_steps = std.ArrayList(JsonStep).empty;
    defer js_steps.deinit(alloc);
    var out_buf: [256]u8 = undefined;
    var out_file = Io.File.stdout();
    var out_writer = out_file.writer(io, &out_buf);
    var ctx = CiCtx{ .io = io, .allocator = alloc, .dir = abs_path, .json_mode = true, .results = &results, .owned = &owned, .json_steps = &js_steps, .stdout = &out_writer.interface };
    addStep(&ctx, "build", "build", false, false, "failed", "first detail", "line 1\nline 2\nline 3\nline 4");
    try std.testing.expectEqual(@as(usize, 1), results.items.len);
    try std.testing.expectEqual(@as(usize, 1), js_steps.items.len);
    try std.testing.expect(js_steps.items[0].summary.len <= 500);
}
