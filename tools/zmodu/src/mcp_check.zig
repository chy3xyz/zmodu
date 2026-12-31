//! Aggregated incremental check for MCP (`zmodu_check`).
//! Runs incremental audit (`audit.auditSummaryJson`), doctor, and optional
//! `zig build` / harden / `.zmodu/rules.json` custom checks, returning compact JSON.

const std = @import("std");
const Io = std.Io;

const audit_mod = @import("audit.zig");
const doctor_mod = @import("doctor.zig");
const harden_mod = @import("harden.zig");

pub const Options = struct {
    include_build: bool = false,
    include_harden: bool = false,
};

const max_items: usize = 20;
const max_build_bytes: usize = 1800;
const max_custom_bytes: usize = 2048;

/// Append a JSON-escaped string (with surrounding quotes) to `buf`.
fn appendJsonStr(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, s: []const u8) !void {
    const hex = "0123456789abcdef";
    try buf.append(alloc, '"');
    for (s) |c| {
        switch (c) {
            '"' => try buf.appendSlice(alloc, "\\\""),
            '\\' => try buf.appendSlice(alloc, "\\\\"),
            '\n' => try buf.appendSlice(alloc, "\\n"),
            '\r' => try buf.appendSlice(alloc, "\\r"),
            '\t' => try buf.appendSlice(alloc, "\\t"),
            else => {
                if (c < 0x20) {
                    const esc = [6]u8{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0x0f] };
                    try buf.appendSlice(alloc, &esc);
                } else {
                    try buf.append(alloc, c);
                }
            },
        }
    }
    try buf.append(alloc, '"');
}

fn headBytes(s: []const u8, max_bytes: usize) []const u8 {
    return if (s.len > max_bytes) s[0..max_bytes] else s;
}

fn tailBytes(s: []const u8, max_bytes: usize) []const u8 {
    return if (s.len > max_bytes) s[s.len - max_bytes ..] else s;
}

/// Last `max_lines` lines of `text`, with trailing blank lines/newlines trimmed.
fn tailLines(text: []const u8, max_lines: usize) []const u8 {
    const trimmed = std.mem.trimEnd(u8, text, "\r\n \t");
    if (trimmed.len == 0 or max_lines == 0) return "";
    var count: usize = 0;
    var i: usize = trimmed.len;
    while (i > 0) : (i -= 1) {
        if (trimmed[i - 1] == '\n') {
            count += 1;
            if (count == max_lines) return trimmed[i..];
        }
    }
    return trimmed[0..];
}

fn timeoutVal(secs: i64) Io.Timeout {
    return .{ .duration = .{ .raw = Io.Duration.fromSeconds(secs), .clock = .awake } };
}

fn vBool(v: ?std.json.Value, fallback: bool) bool {
    if (v) |val| {
        if (val == .bool) return val.bool;
    }
    return fallback;
}

fn vInt(v: ?std.json.Value, fallback: i64) i64 {
    if (v) |val| {
        if (val == .integer) return val.integer;
    }
    return fallback;
}

fn runGateError(alloc: std.mem.Allocator, buf: *std.ArrayList(u8), name: []const u8, err: anyerror) !void {
    try buf.appendSlice(alloc, "{\"name\":");
    try appendJsonStr(buf, alloc, name);
    try buf.appendSlice(alloc, ",\"pass\":false,\"output\":");
    const msg = try alloc.print("check failed: {s}", .{@errorName(err)});
    defer alloc.free(msg);
    try appendJsonStr(buf, alloc, msg);
    try buf.append(alloc, '}');
}

fn appendAuditGate(io: Io, alloc: std.mem.Allocator, project_dir: []const u8, buf: *std.ArrayList(u8)) !bool {
    const raw = try audit_mod.auditSummaryJson(io, alloc, project_dir, max_items);
    defer alloc.free(raw);
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch {
        try buf.appendSlice(alloc, "{\"name\":\"audit\",\"pass\":false,\"items\":[]}");
        return false;
    };
    defer parsed.deinit();
    var pass = true;
    var new_count: i64 = 0;
    try buf.appendSlice(alloc, "{\"name\":\"audit\",\"pass\":");
    if (parsed.value == .object) {
        const o = parsed.value.object;
        new_count = vInt(o.get("new_count"), 0);
        pass = vBool(o.get("pass"), new_count == 0);
        const pass_slice: []const u8 = if (pass) "true,\"new_count\":" else "false,\"new_count\":";
        try buf.appendSlice(alloc, pass_slice);
        const nc = try alloc.print("{d}", .{new_count});
        defer alloc.free(nc);
        try buf.appendSlice(alloc, nc);
        try buf.appendSlice(alloc, ",\"items\":[");
        if (o.get("items")) |items| {
            if (items == .array) {
                for (items.array.items[0..@min(items.array.items.len, max_items)], 0..) |item, i| {
                    if (i > 0) try buf.append(alloc, ',');
                    const js = try std.json.Stringify.valueAlloc(alloc, item, .{});
                    defer alloc.free(js);
                    try buf.appendSlice(alloc, js);
                }
            }
        }
        try buf.appendSlice(alloc, "]}");
    } else {
        try buf.appendSlice(alloc, "false,\"new_count\":0,\"items\":[]}");
        pass = false;
    }
    return pass;
}

fn vStr(
    obj: std.json.ObjectMap,
    key: []const u8,
) []const u8 {
    const v = obj.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

fn appendFindingItem(alloc: std.mem.Allocator, buf: *std.ArrayList(u8), v: std.json.Value) !void {
    try buf.appendSlice(alloc, "{\"kind\":");
    try appendJsonStr(buf, alloc, vStr(v.object, "kind"));
    try buf.appendSlice(alloc, ",\"message\":");
    var msg = vStr(v.object, "detail");
    if (msg.len == 0) msg = vStr(v.object, "message");
    if (msg.len == 0) msg = vStr(v.object, "subject");
    try appendJsonStr(buf, alloc, headBytes(msg, 180));
    try buf.append(alloc, '}');
}

fn appendDoctorGate(io: Io, alloc: std.mem.Allocator, project_dir: []const u8, buf: *std.ArrayList(u8)) !bool {
    const raw = doctor_mod.doctorJsonFor(io, alloc, project_dir) catch |err| {
        try runGateError(alloc, buf, "doctor", err);
        return false;
    };
    defer alloc.free(raw);
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch {
        try buf.appendSlice(alloc, "{\"name\":\"doctor\",\"pass\":false,\"items\":[]}");
        return false;
    };
    defer parsed.deinit();
    var pass = false;
    try buf.appendSlice(alloc, "{\"name\":\"doctor\",\"pass\":");
    if (parsed.value == .object) {
        const o = parsed.value.object;
        pass = vBool(o.get("ok"), false);
        const pass_slice: []const u8 = if (pass) "true,\"items\":[" else "false,\"items\":[";
        try buf.appendSlice(alloc, pass_slice);
        var emitted: usize = 0;
        if (o.get("findings")) |f| {
            if (f == .array) {
                for (f.array.items) |item| {
                    if (emitted >= max_items) break;
                    if (emitted > 0) try buf.append(alloc, ',');
                    try appendFindingItem(alloc, buf, item);
                    emitted += 1;
                }
            }
        }
        if (o.get("boundaries")) |b| {
            if (b == .array) {
                for (b.array.items) |item| {
                    if (emitted >= max_items) break;
                    if (item != .object) continue;
                    if (!vBool(item.object.get("blocking"), false)) continue;
                    if (emitted > 0) try buf.append(alloc, ',');
                    try appendFindingItem(alloc, buf, item);
                    emitted += 1;
                }
            }
        }
        try buf.appendSlice(alloc, "]}");
    } else {
        try buf.appendSlice(alloc, "false,\"items\":[]}");
    }
    return pass;
}

fn appendBuildGate(io: Io, alloc: std.mem.Allocator, project_dir: []const u8, buf: *std.ArrayList(u8)) !bool {
    const res = std.process.run(alloc, io, .{
        .argv = &.{ "zig", "build" },
        .cwd = .{ .path = project_dir },
        .stdout_limit = Io.Limit.limited(256 * 1024),
        .stderr_limit = Io.Limit.limited(256 * 1024),
        .timeout = timeoutVal(180),
    }) catch |err| {
        try runGateError(alloc, buf, "build", err);
        return false;
    };
    defer alloc.free(res.stdout);
    defer alloc.free(res.stderr);
    const pass = res.term.success();
    const combined = try std.mem.concat(alloc, u8, &.{ res.stderr, res.stdout });
    defer alloc.free(combined);
    const summary = tailBytes(tailLines(combined, 20), max_build_bytes);
    try buf.appendSlice(alloc, "{\"name\":\"build\",\"pass\":");
    try buf.appendSlice(alloc, if (pass) "true" else "false");
    try buf.appendSlice(alloc, ",\"output\":");
    try appendJsonStr(buf, alloc, summary);
    try buf.append(alloc, '}');
    return pass;
}

fn appendHardenGate(io: Io, alloc: std.mem.Allocator, project_dir: []const u8, buf: *std.ArrayList(u8)) !bool {
    const raw = harden_mod.hardenJsonFor(io, alloc, project_dir) catch |err| {
        try runGateError(alloc, buf, "harden", err);
        return false;
    };
    defer alloc.free(raw);
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch {
        try buf.appendSlice(alloc, "{\"name\":\"harden\",\"pass\":false,\"items\":[]}");
        return false;
    };
    defer parsed.deinit();
    var pass = false;
    try buf.appendSlice(alloc, "{\"name\":\"harden\",\"pass\":");
    if (parsed.value == .object) {
        const o = parsed.value.object;
        pass = vBool(o.get("pass"), false);
        const pass_slice: []const u8 = if (pass) "true,\"blocking\":" else "false,\"blocking\":";
        try buf.appendSlice(alloc, pass_slice);
        const bstr = try alloc.print("{d}", .{vInt(o.get("blocking"), 0)});
        defer alloc.free(bstr);
        try buf.appendSlice(alloc, bstr);
        try buf.appendSlice(alloc, ",\"items\":[");
        var emitted: usize = 0;
        if (o.get("findings")) |f| {
            if (f == .array) {
                for (f.array.items) |item| {
                    if (emitted >= max_items) break;
                    if (item != .object) continue;
                    if (!vBool(item.object.get("blocking"), false)) continue;
                    if (emitted > 0) try buf.append(alloc, ',');
                    try buf.appendSlice(alloc, "{\"rule\":");
                    try appendJsonStr(buf, alloc, vStr(item.object, "rule"));
                    try buf.appendSlice(alloc, ",\"file\":");
                    try appendJsonStr(buf, alloc, vStr(item.object, "file"));
                    try buf.append(alloc, '}');
                    emitted += 1;
                }
            }
        }
        try buf.appendSlice(alloc, "]}");
    } else {
        try buf.appendSlice(alloc, "false,\"items\":[]}");
        pass = false;
    }
    return pass;
}

fn appendCustomCheckResult(
    alloc: std.mem.Allocator,
    gates: *std.ArrayList(u8),
    cmd: []const u8,
    pass: bool,
    output: []const u8,
) !void {
    try gates.appendSlice(alloc, "{\"name\":");
    const label = try alloc.print("custom:{s}", .{cmd});
    defer alloc.free(label);
    try appendJsonStr(gates, alloc, label);
    try gates.appendSlice(alloc, ",\"pass\":");
    try gates.appendSlice(alloc, if (pass) "true" else "false");
    try gates.appendSlice(alloc, ",\"output\":");
    try appendJsonStr(gates, alloc, output);
    try gates.append(alloc, '}');
}

fn runCustomChecks(io: Io, alloc: std.mem.Allocator, project_dir: []const u8, gates: *std.ArrayList(u8), overall: *bool) !void {
    const rules_path = try std.fs.path.join(alloc, &.{ project_dir, ".zmodu", "rules.json" });
    defer alloc.free(rules_path);
    const raw = Io.Dir.cwd().readFileAlloc(io, rules_path, alloc, Io.Limit.limited(1024 * 1024)) catch return;
    defer alloc.free(raw);
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const checks = parsed.value.object.get("checks") orelse return;
    if (checks != .array) return;
    for (checks.array.items) |item| {
        if (item != .string) continue;
        const cmd = std.mem.trim(u8, item.string, " \t\r\n");
        if (cmd.len == 0) continue;

        const res = std.process.run(alloc, io, .{
            .argv = &.{ "/bin/sh", "-c", cmd },
            .cwd = .{ .path = project_dir },
            .stdout_limit = Io.Limit.limited(256 * 1024),
            .stderr_limit = Io.Limit.limited(256 * 1024),
            .timeout = timeoutVal(60),
        }) catch |err| {
            try gates.append(alloc, ',');
            const msg = try alloc.print("command failed to run: {s}", .{@errorName(err)});
            defer alloc.free(msg);
            try appendCustomCheckResult(alloc, gates, cmd, false, msg);
            overall.* = false;
            continue;
        };
        defer alloc.free(res.stdout);
        defer alloc.free(res.stderr);
        const combined = try std.mem.concat(alloc, u8, &.{ res.stdout, res.stderr });
        defer alloc.free(combined);
        const pass = res.term.success();
        if (!pass) overall.* = false;
        try gates.append(alloc, ',');
        try appendCustomCheckResult(alloc, gates, cmd, pass, headBytes(combined, max_custom_bytes));
    }
}

/// Run the aggregated check and return an owned compact JSON string
/// (`{"pass":bool,"gates":[...]}`). Caller frees with `allocator`.
pub fn runCheck(io: std.Io, allocator: std.mem.Allocator, project_dir: []const u8, opts: Options) ![]u8 {
    var gates = std.ArrayList(u8).empty;
    defer gates.deinit(allocator);
    var overall = true;

    const audit_ok = try appendAuditGate(io, allocator, project_dir, &gates);
    if (!audit_ok) overall = false;

    try gates.append(allocator, ',');
    const doc_ok = try appendDoctorGate(io, allocator, project_dir, &gates);
    if (!doc_ok) overall = false;

    if (opts.include_build) {
        try gates.append(allocator, ',');
        const build_ok = try appendBuildGate(io, allocator, project_dir, &gates);
        if (!build_ok) overall = false;
    }
    if (opts.include_harden) {
        try gates.append(allocator, ',');
        const harden_ok = try appendHardenGate(io, allocator, project_dir, &gates);
        if (!harden_ok) overall = false;
    }
    try runCustomChecks(io, allocator, project_dir, &gates, &overall);

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"pass\":");
    try out.appendSlice(allocator, if (overall) "true" else "false");
    try out.appendSlice(allocator, ",\"gates\":[");
    try out.appendSlice(allocator, gates.items);
    try out.appendSlice(allocator, "]}");
    return out.toOwnedSlice(allocator);
}

test "mcp_check: pure output trimming helpers" {
    try std.testing.expectEqualStrings("", headBytes("", 4));
    try std.testing.expectEqualStrings("abc", headBytes("abcdef", 3));
    try std.testing.expectEqualStrings("def", tailBytes("abcdef", 3));
    try std.testing.expectEqualStrings("2\n3", tailLines("1\n2\n3\n", 2));
    try std.testing.expectEqualStrings("1\n2", tailLines("1\n2", 5));
    try std.testing.expectEqualStrings("", tailLines("", 5));
}
