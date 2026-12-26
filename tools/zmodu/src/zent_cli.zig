//! `zmodu zent` — compatibility bridge to zent v1.0.0 CLI tools.
//!
//! The published zent package omits `examples/`, so `gen_schema` and
//! `check_sql` live only in a zent git checkout (`zig build`). This command
//! forwards arguments unchanged to those binaries; it does not link zent.
//!
//! Binary resolution (first hit wins):
//!   gen_schema: ZENT_GEN_SCHEMA → $ZENT_HOME/zig-out/bin/gen_schema → PATH
//!   check_sql:  ZENT_CHECK_SQL  → $ZENT_HOME/zig-out/bin/check_sql  → PATH

const std = @import("std");
const builtin = @import("builtin");

const help_text =
    \\Usage: zmodu zent <command> [args...]
    \\
    \\Compatibility bridge to zent v1.0.0 CLI tools. Arguments after the
    \\subcommand are forwarded unchanged to the real zent binary.
    \\
    \\Commands:
    \\  gen-schema, gen_schema   Forward to gen_schema (SQL DDL or live DB → Zig zent Schema)
    \\  check-sql, check_sql     Forward to check_sql (prepare-and-discard SQL check)
    \\
    \\Binary lookup (first hit wins):
    \\  gen_schema:
    \\    1. ZENT_GEN_SCHEMA  path to the gen_schema binary
    \\    2. ZENT_HOME        <ZENT_HOME>/zig-out/bin/gen_schema
    \\    3. gen_schema on PATH
    \\  check_sql:
    \\    1. ZENT_CHECK_SQL   path to the check_sql binary
    \\    2. ZENT_HOME        <ZENT_HOME>/zig-out/bin/check_sql
    \\    3. check_sql on PATH
    \\
    \\zent's published package does not include these CLIs (examples/ is not
    \\in the package). Build them from a zent v1.0.0 checkout:
    \\  zig build
    \\  export ZENT_HOME=/path/to/zent
    \\or set ZENT_GEN_SCHEMA / ZENT_CHECK_SQL to the binary.
    \\
;

const missing_hint =
    \\zmodu zent: cannot find {s}.
    \\zent's published package does not include the CLI (examples/ is not in the package).
    \\Build it from a zent v1.0.0 checkout:
    \\  zig build
    \\  export ZENT_HOME=/path/to/zent
    \\or set ZENT_GEN_SCHEMA / ZENT_CHECK_SQL to the binary.
;

/// Map a `zmodu zent` subcommand name to the zent binary basename.
/// Accepts both hyphen and underscore spellings.
pub fn mapSubcommand(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "gen-schema") or std.mem.eql(u8, name, "gen_schema")) return "gen_schema";
    if (std.mem.eql(u8, name, "check-sql") or std.mem.eql(u8, name, "check_sql")) return "check_sql";
    return null;
}

/// args are everything after `zmodu zent`.
/// Returns the process exit code. Does not call std.process.exit.
pub fn run(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) u8 {
    if (args.len == 0 or isHelpFlag(args[0])) {
        writeOut(io, help_text) catch return 1;
        return 0;
    }

    const binary = mapSubcommand(args[0]) orelse {
        logError("zmodu zent: unknown subcommand '{s}'", .{args[0]});
        return 2;
    };

    return forward(io, allocator, binary, args[1..]);
}

fn isHelpFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help");
}

fn forward(io: std.Io, allocator: std.mem.Allocator, binary: []const u8, forwarded: []const []const u8) u8 {
    const resolved = resolveBinary(io, allocator, binary) catch |err| switch (err) {
        error.OutOfMemory => {
            logError("zmodu zent: out of memory resolving {s}", .{binary});
            return 1;
        },
        error.MissingBinary => {
            printMissing(binary);
            return 1;
        },
    };
    defer if (resolved.owned) |p| allocator.free(p);

    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(allocator);
    argv.append(allocator, resolved.path) catch {
        logError("zmodu zent: out of memory building argv for {s}", .{binary});
        return 1;
    };
    argv.appendSlice(allocator, forwarded) catch {
        logError("zmodu zent: out of memory building argv for {s}", .{binary});
        return 1;
    };

    // Inherit stdio so gen_schema / check_sql keep their own help, progress,
    // and file-generation messages instead of being fully buffered here.
    var child = std.process.spawn(io, .{ .argv = argv.items }) catch |err| {
        if (err == error.FileNotFound) {
            printMissing(binary);
        } else {
            logError("zmodu zent: failed to spawn {s}: {s}", .{ binary, @errorName(err) });
        }
        return 1;
    };
    const term = child.wait(io) catch {
        child.kill(io);
        logError("zmodu zent: failed waiting for {s}", .{binary});
        return 1;
    };
    return switch (term) {
        .exited => |code| code,
        .signal => |sig| 128 + @as(u8, @truncate(@backingInt(sig))),
        else => 1,
    };
}

fn writeOut(io: std.Io, text: []const u8) !void {
    var buf: [1024]u8 = undefined;
    // Test binaries keep stdout free for the build-system test protocol. The
    // CLI's output is diagnostics for a human, so stderr is equivalent in tests.
    var file = if (builtin.is_test) std.Io.File.stderr() else std.Io.File.stdout();
    var writer = file.writer(io, &buf);
    try writer.interface.writeAll(text);
    try writer.interface.flush();
}

const Resolved = struct {
    path: []const u8,
    owned: ?[]const u8 = null,
};

fn resolveBinary(io: std.Io, allocator: std.mem.Allocator, binary: []const u8) error{ OutOfMemory, MissingBinary }!Resolved {
    const explicit_key: []const u8 = if (std.mem.eql(u8, binary, "gen_schema")) "ZENT_GEN_SCHEMA" else "ZENT_CHECK_SQL";
    if (envNonEmpty(explicit_key)) |explicit| {
        if (fileExists(io, explicit)) {
            const copy = try spawnableExistingPath(allocator, explicit);
            return .{ .path = copy, .owned = copy };
        }
        if (builtin.target.os.tag == .windows and !std.mem.endsWith(u8, explicit, ".exe")) {
            const with_exe = try std.fmt.allocPrint(allocator, "{s}.exe", .{explicit});
            if (fileExists(io, with_exe)) {
                const spawn_path = spawnableExistingPath(allocator, with_exe) catch |err| {
                    allocator.free(with_exe);
                    return err;
                };
                allocator.free(with_exe);
                return .{ .path = spawn_path, .owned = spawn_path };
            }
            allocator.free(with_exe);
        }
        return error.MissingBinary;
    }

    if (envNonEmpty("ZENT_HOME")) |home| {
        const exe_name = if (builtin.target.os.tag == .windows)
            try std.fmt.allocPrint(allocator, "{s}.exe", .{binary})
        else
            try allocator.dupe(u8, binary);
        defer allocator.free(exe_name);
        const candidate = try std.fs.path.join(allocator, &.{ home, "zig-out", "bin", exe_name });
        if (fileExists(io, candidate)) {
            return .{ .path = candidate, .owned = candidate };
        }
        allocator.free(candidate);
        if (builtin.target.os.tag == .windows) {
            const fallback = try std.fs.path.join(allocator, &.{ home, "zig-out", "bin", binary });
            if (fileExists(io, fallback)) {
                return .{ .path = fallback, .owned = fallback };
            }
            allocator.free(fallback);
        }
    }

    // Bare name: spawn searches PATH. Existence is not checked here.
    return .{ .path = binary };
}

/// `std.process.spawn` treats a bare name as a PATH lookup, not a cwd file.
/// Prefix `./` (or `.\\` on Windows) so an explicit relative binary that
/// `fileExists` already found is actually executed.
fn spawnableExistingPath(allocator: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]u8 {
    if (path.len == 0) return allocator.dupe(u8, path);
    if (std.fs.path.isAbsolute(path)) return allocator.dupe(u8, path);
    if (std.mem.indexOfAny(u8, path, "/\\") != null) return allocator.dupe(u8, path);
    const prefix: []const u8 = if (builtin.target.os.tag == .windows) ".\\" else "./";
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, path });
}

fn fileExists(io: std.Io, path: []const u8) bool {
    const f = std.Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false }) catch return false;
    f.close(io);
    return true;
}

fn printMissing(binary: []const u8) void {
    logError(missing_hint, .{binary});
}

/// Production CLI logs through `std.log.err`. The Zig test runner treats any
/// `std.log.err` as a failed suite, so tests print the same line to stderr.
fn logError(comptime fmt: []const u8, args: anytype) void {
    if (builtin.is_test) {
        std.debug.print(fmt ++ "\n", args);
        return;
    }
    std.log.err(fmt, args);
}

/// Read a non-empty environment variable.
///
/// Zig 0.17 removed `std.process.getEnvVarOwned`. This module is not given
/// `std.process.Init`, so:
///   * tests walk `std.testing.environ` with `Environ.getPosix` (same as
///     `tools/zmodu/src/main.zig`);
///   * the production CLI links libc and uses `std.c.getenv`;
///   * otherwise a miss falls through to the next lookup step.
fn envNonEmpty(name: []const u8) ?[]const u8 {
    if (builtin.is_test and builtin.target.os.tag != .windows) {
        if (std.process.Environ.getPosix(std.testing.environ, name)) |value| {
            return if (value.len == 0) null else value;
        }
    }
    if (comptime builtin.link_libc) {
        return libcEnvNonEmpty(name);
    }
    return null;
}

fn libcEnvNonEmpty(name: []const u8) ?[]const u8 {
    if (name.len >= 128) return null;
    var buf: [128]u8 = undefined;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    const ptr = std.c.getenv(buf[0..name.len :0].ptr) orelse return null;
    const value = std.mem.span(ptr);
    return if (value.len == 0) null else value;
}

test "zent cli: help with no args returns 0" {
    const code = run(std.testing.io, std.testing.allocator, &.{});
    try std.testing.expectEqual(@as(u8, 0), code);
}

test "zent cli: unknown subcommand returns 2" {
    const code = run(std.testing.io, std.testing.allocator, &.{"not-a-zent-command"});
    try std.testing.expectEqual(@as(u8, 2), code);
}

test "zent cli: directory is not treated as an existing binary" {
    try std.testing.expect(!fileExists(std.testing.io, "."));
}

test "zent cli: bare relative binary names are spawnable from cwd" {
    const allocator = std.testing.allocator;
    const spawn_arg = try spawnableExistingPath(allocator, "gen_schema");
    defer allocator.free(spawn_arg);
    try std.testing.expectEqualStrings("./gen_schema", spawn_arg);
    const nested = try spawnableExistingPath(allocator, "zig-out/bin/gen_schema");
    defer allocator.free(nested);
    try std.testing.expectEqualStrings("zig-out/bin/gen_schema", nested);
}

test "zent cli: mapSubcommand maps hyphen and underscore names" {
    try std.testing.expectEqualStrings("gen_schema", mapSubcommand("gen-schema").?);
    try std.testing.expectEqualStrings("gen_schema", mapSubcommand("gen_schema").?);
    try std.testing.expectEqualStrings("check_sql", mapSubcommand("check-sql").?);
    try std.testing.expectEqualStrings("check_sql", mapSubcommand("check_sql").?);
    try std.testing.expect(mapSubcommand("orm") == null);
    try std.testing.expect(mapSubcommand("") == null);
}
