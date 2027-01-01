// MCP Server — JSON-RPC 2.0 over stdio for Model Context Protocol
const std = @import("std");
const Io = std.Io;
const mcp_types = @import("mcp_types.zig");
const verify_mod = @import("verify.zig");
const main_mod = @import("main.zig");
const sql_diff = @import("sql_diff.zig");
const audit_mod = @import("audit.zig");
const doctor_mod = @import("doctor.zig");
const harden_mod = @import("harden.zig");
const context_mod = @import("context.zig");
const rule_docs = @import("rule_docs.zig");
const mcp_check = @import("mcp_check.zig");

/// Start the MCP server loop on stdin/stdout.
/// Blocks until stdin is closed.
pub fn start(io: Io, allocator: std.mem.Allocator) !void {
    var stdin_buf: [65536]u8 = undefined;
    var stdin_file = Io.File.stdin();
    var stdin_reader = stdin_file.reader(io, &stdin_buf);

    var stdout_buf: [65536]u8 = undefined;
    var stdout_file = Io.File.stdout();
    var stdout_writer = stdout_file.writer(io, &stdout_buf);
    const stdout = &stdout_writer.interface;

    var line_buf: [65536]u8 = undefined;

    while (true) {
        var line_dest = Io.Writer.fixed(&line_buf);
        const n = stdin_reader.interface.streamDelimiter(&line_dest, '\n') catch |err| {
            if (err == error.EndOfStream) break;
            if (err == error.WriteFailed) {
                // Drain the rest of the oversized line so the next request starts clean.
                while (true) {
                    const b = stdin_reader.interface.takeByte() catch break;
                    if (b == '\n') break;
                }
                const resp = try mcp_types.errorResponse(allocator, null, -32600, "Request line too large");
                defer allocator.free(resp);
                try stdout.writeAll(resp);
                try stdout.writeAll("\n");
                try stdout.flush();
                continue;
            }
            return err;
        };
        // Best-effort: swallow the delimiter itself. A final line without a
        // trailing '\n' still ends in EndOfStream here, and the loop above
        // already breaks on that, so nothing is lost by ignoring the failure.
        _ = stdin_reader.interface.takeByte() catch |err| {
            std.log.debug("[mcp] consuming newline after line failed: {s}", .{@errorName(err)});
        };

        if (n == 0) continue;
        const line = line_buf[0..n];

        const response = handleMessage(io, allocator, line) catch |err| {
            const resp = try mcp_types.errorResponse(allocator, null, -32603, @errorName(err));
            defer allocator.free(resp);
            try stdout.writeAll(resp);
            try stdout.writeAll("\n");
            try stdout.flush();
            continue;
        };
        defer allocator.free(response);
        if (response.len == 0) continue;
        try stdout.writeAll(response);
        try stdout.writeAll("\n");
        try stdout.flush();
    }
}

/// Parse a JSON-RPC request line and dispatch to the appropriate handler.
/// Returns an owned string (caller must free with allocator).
pub fn handleMessage(io: Io, allocator: std.mem.Allocator, line: []const u8) ![]const u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{}) catch {
        return mcp_types.errorResponse(allocator, null, -32700, "Parse error");
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return mcp_types.errorResponse(allocator, null, -32600, "Invalid Request");
    }
    const root = parsed.value.object;
    const id: std.json.Value = root.get("id") orelse .null;

    const method = root.get("method") orelse return rpcError(allocator, id, -32600, "Missing method");
    if (method != .string) return rpcError(allocator, id, -32600, "Invalid method");
    const method_str = method.string;

    // Use arena for building JSON response, then copy result to caller's allocator
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const response_value: std.json.Value = if (std.mem.eql(u8, method_str, "initialize"))
        try buildInitialize(aa, id)
    else if (std.mem.eql(u8, method_str, "tools/list"))
        try buildToolsList(aa, id)
    else if (std.mem.eql(u8, method_str, "tools/call"))
        try buildToolsCallResponse(io, aa, id, root.get("params"))
    else if (std.mem.eql(u8, method_str, "notifications/initialized"))
        return if (root.get("id") == null) allocator.dupe(u8, "") else rpcError(allocator, id, -32601, "Method not found")
    else
        return rpcError(allocator, id, -32601, "Method not found");

    // Serialize under arena, then copy to caller's allocator
    const json_str = try std.json.Stringify.valueAlloc(aa, response_value, .{});
    return try allocator.dupe(u8, json_str);
}

fn buildInitialize(allocator: std.mem.Allocator, id: std.json.Value) !std.json.Value {
    var result: std.json.ObjectMap = .{};
    try result.put(allocator, "protocolVersion", .{ .string = "2024-11-05" });
    const tools_cap: std.json.ObjectMap = .{};
    var caps: std.json.ObjectMap = .{};
    try caps.put(allocator, "tools", .{ .object = tools_cap });
    try result.put(allocator, "capabilities", .{ .object = caps });
    var server_info: std.json.ObjectMap = .{};
    try server_info.put(allocator, "name", .{ .string = "zmodu" });
    try server_info.put(allocator, "version", .{ .string = main_mod.ZMODU_VERSION });
    try result.put(allocator, "serverInfo", .{ .object = server_info });
    return buildResponseValue(allocator, id, .{ .object = result });
}

fn buildToolsList(allocator: std.mem.Allocator, id: std.json.Value) !std.json.Value {
    var tools = std.json.Array.init(allocator);

    try tools.append(try makeToolSchema(allocator, "zmodu_scaffold", "Generate a full zmodu project from SQL DDL", &.{
        .{ .name = "sql_path", .type = "string", .desc = "Path to SQL file" },
        .{ .name = "output_dir", .type = "string", .desc = "Output directory" },
        .{ .name = "diff_old_sql", .type = "string", .desc = "Path to old SQL file for diff (incremental)", .opt = true },
        .{ .name = "orm_backend", .type = "string", .desc = "ORM backend: sqlx (default) or zent", .opt = true },
    }));
    try tools.append(try makeToolSchema(allocator, "zmodu_module", "Generate a single module skeleton", &.{
        .{ .name = "name", .type = "string", .desc = "Module name (snake_case)" },
        .{ .name = "output_dir", .type = "string", .desc = "Project root directory", .opt = true },
    }));
    try tools.append(try makeToolSchema(allocator, "zmodu_version", "Get zmodu version info", &.{}));
    try tools.append(try makeToolSchema(allocator, "zmodu_verify", "Verify a generated project compiles and has correct structure", &.{
        .{ .name = "project_dir", .type = "string", .desc = "Path to the project directory" },
    }));
    try tools.append(try makeToolSchema(allocator, "zmodu_diff", "Compare two SQL files and show table-level changes", &.{
        .{ .name = "old_sql", .type = "string", .desc = "Path to the old SQL file" },
        .{ .name = "new_sql", .type = "string", .desc = "Path to the new SQL file" },
    }));
    try tools.append(try makeToolSchema(allocator, "zmodu_audit", "Run the best-practice audit (architecture rules + business lint) on a project", &.{
        .{ .name = "project_dir", .type = "string", .desc = "Path to the project directory" },
    }));
    try tools.append(try makeToolSchema(allocator, "zmodu_graph", "Render the module dependency graph as Mermaid", &.{
        .{ .name = "project_dir", .type = "string", .desc = "Path to the project directory" },
    }));
    try tools.append(try makeToolSchema(allocator, "zmodu_doctor", "Run architecture health check: module graph, public-surface/subdomain/aggregate boundaries, and wiring", &.{
        .{ .name = "project_dir", .type = "string", .desc = "Path to the project directory" },
    }));
    try tools.append(try makeToolSchema(allocator, "zmodu_harden", "Run performance and security best-practice scan (auth, uploads, timeouts, entropy, tenant isolation)", &.{
        .{ .name = "project_dir", .type = "string", .desc = "Path to the project directory" },
    }));
    try tools.append(try makeToolSchema(allocator, "zmodu_context", "Get project context (data stack, modules, stack-specific rules, templates, gates)", &.{
        .{ .name = "project_dir", .type = "string", .desc = "Project root directory (default .)", .opt = true },
        .{ .name = "module", .type = "string", .desc = "Optional module name for public contract summary (e.g. user)", .opt = true },
    }));
    try tools.append(try makeToolSchema(allocator, "zmodu_explain_rule", "Explain an audit rule (a0-a7, b1-b33) with exact condition, examples, ignore syntax and fix hint", &.{
        .{ .name = "rule_id", .type = "string", .desc = "Audit rule id (for example b3, a4, b27, b32)" },
    }));
    try tools.append(try makeToolSchema(allocator, "zmodu_check", "Aggregated incremental check (audit + doctor; optional zig build and harden) as compact JSON", &.{
        .{ .name = "project_dir", .type = "string", .desc = "Project root directory (default .)", .opt = true },
        .{ .name = "include_build", .type = "boolean", .desc = "Also run zig build in project_dir (default false)", .opt = true },
        .{ .name = "harden", .type = "boolean", .desc = "Also run harden scan (default false)", .opt = true },
    }));

    var result: std.json.ObjectMap = .{};
    try result.put(allocator, "tools", .{ .array = tools });
    return buildResponseValue(allocator, id, .{ .object = result });
}

fn buildToolsCallResponse(io: Io, allocator: std.mem.Allocator, id: std.json.Value, params: ?std.json.Value) !std.json.Value {
    const params_val = params orelse return buildErrorResponseValue(allocator, id, -32602, "Missing params");
    if (params_val != .object) {
        return buildErrorResponseValue(allocator, id, -32602, "Invalid params");
    }
    const p = params_val.object;
    const tool_name_val = p.get("name") orelse return buildErrorResponseValue(allocator, id, -32602, "Missing tool name");
    if (tool_name_val != .string) {
        return buildErrorResponseValue(allocator, id, -32602, "Invalid tool name");
    }
    const tool_name = tool_name_val.string;
    const arguments = p.get("arguments");
    if (arguments) |a| {
        if (a != .object and a != .null) {
            return buildErrorResponseValue(allocator, id, -32602, "Invalid arguments");
        }
    }

    const result_text = if (std.mem.eql(u8, tool_name, "zmodu_version"))
        try callVersion(allocator)
    else if (std.mem.eql(u8, tool_name, "zmodu_scaffold"))
        try callScaffold(io, allocator, arguments)
    else if (std.mem.eql(u8, tool_name, "zmodu_module"))
        try callModuleCmd(io, allocator, arguments)
    else if (std.mem.eql(u8, tool_name, "zmodu_verify"))
        try callVerify(io, allocator, arguments)
    else if (std.mem.eql(u8, tool_name, "zmodu_diff"))
        try callDiff(io, allocator, arguments)
    else if (std.mem.eql(u8, tool_name, "zmodu_audit"))
        try callAudit(io, allocator, arguments)
    else if (std.mem.eql(u8, tool_name, "zmodu_graph"))
        try callGraph(io, allocator, arguments)
    else if (std.mem.eql(u8, tool_name, "zmodu_doctor"))
        try callDoctor(io, allocator, arguments)
    else if (std.mem.eql(u8, tool_name, "zmodu_harden"))
        try callHarden(io, allocator, arguments)
    else if (std.mem.eql(u8, tool_name, "zmodu_context"))
        try callContext(io, allocator, arguments)
    else if (std.mem.eql(u8, tool_name, "zmodu_explain_rule"))
        try callExplainRule(allocator, arguments)
    else if (std.mem.eql(u8, tool_name, "zmodu_check"))
        try callCheck(io, allocator, arguments)
    else
        return buildErrorResponseValue(allocator, id, -32602, "Unknown tool");

    // Build MCP tool result
    const is_error = std.mem.startsWith(u8, result_text, "{\"error\":");
    var content_item: std.json.ObjectMap = .{};
    try content_item.put(allocator, "type", .{ .string = "text" });
    try content_item.put(allocator, "text", .{ .string = result_text });

    var content_arr = std.json.Array.init(allocator);
    try content_arr.append(.{ .object = content_item });

    var result: std.json.ObjectMap = .{};
    try result.put(allocator, "content", .{ .array = content_arr });
    try result.put(allocator, "isError", .{ .bool = is_error });

    return buildResponseValue(allocator, id, .{ .object = result });
}

// ── Tool implementations (stubs) ──

fn callVersion(allocator: std.mem.Allocator) ![]const u8 {
    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "version", .{ .string = main_mod.ZMODU_VERSION });
    try obj.put(allocator, "zig_version", .{ .string = "0.17.1" });
    return try std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = obj }, .{});
}

fn callStub(allocator: std.mem.Allocator, message: []const u8) ![]const u8 {
    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "error", .{ .string = message });
    return try std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = obj }, .{});
}

fn getStringArg(arguments: ?std.json.Value, key: []const u8) !?[]const u8 {
    const args_val = arguments orelse return null;
    if (args_val == .null) return null;
    if (args_val != .object) return error.InvalidArgumentType;
    const v = args_val.object.get(key) orelse return null;
    if (v != .string) return error.InvalidArgumentType;
    return v.string;
}

/// Validate a tool path argument against path traversal (`..`), NUL bytes,
/// and symlink/absolute escapes outside the current working directory.
fn validateSafePath(io: Io, path: []const u8) !void {
    if (path.len == 0) return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    var segs = std.mem.tokenizeAny(u8, path, "/\\");
    while (segs.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return error.PathTraversal;
    }

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = Io.Dir.cwd().realPath(io, &cwd_buf) catch return error.PathResolutionFailed;
    const cwd_real = cwd_buf[0..cwd_len];

    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (Io.Dir.cwd().realPathFile(io, path, &target_buf)) |target_len| {
        const target_real = target_buf[0..target_len];
        if (!isWithinBase(target_real, cwd_real)) return error.PathOutsideWorkspace;
    } else |err| switch (err) {
        error.FileNotFound => {
            if (std.fs.path.isAbsolute(path) and !isWithinBase(path, cwd_real)) {
                return error.PathOutsideWorkspace;
            }
            if (try existingAncestorEscapes(io, path, cwd_real)) return error.PathOutsideWorkspace;
        },
        else => return error.PathResolutionFailed,
    }
}

fn existingAncestorEscapes(io: Io, path: []const u8, cwd_real: []const u8) !bool {
    var current = path;
    while (true) {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (Io.Dir.cwd().realPathFile(io, current, &buf)) |len| {
            return !isWithinBase(buf[0..len], cwd_real);
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return error.PathResolutionFailed,
        }
        const parent = std.fs.path.dirname(current) orelse return false;
        if (parent.len == 0 or std.mem.eql(u8, parent, current)) return false;
        current = parent;
    }
}

fn isWithinBase(target: []const u8, base: []const u8) bool {
    if (std.mem.eql(u8, target, base)) return true;
    if (target.len > base.len and std.mem.startsWith(u8, target, base)) {
        const sep = target[base.len];
        return sep == '/' or sep == '\\';
    }
    return false;
}

fn extractProjectDir(io: Io, arguments: ?std.json.Value) ![]const u8 {
    const dir = (try getStringArg(arguments, "project_dir")) orelse ".";
    try validateSafePath(io, dir);
    // A missing relative dir used to look like an empty project, so doctor
    // returned ok:true. CLI `zmodu doctor no-such-dir` already exits 2.
    Io.Dir.cwd().access(io, dir, .{}) catch return error.FileNotFound;
    return dir;
}

fn callScaffold(io: Io, allocator: std.mem.Allocator, arguments: ?std.json.Value) ![]const u8 {
    const sql_path = (getStringArg(arguments, "sql_path") catch return callStub(allocator, "Invalid sql_path")) orelse
        return callStub(allocator, "Missing sql_path");
    const output_dir = (getStringArg(arguments, "output_dir") catch return callStub(allocator, "Invalid output_dir")) orelse
        return callStub(allocator, "Missing output_dir");
    validateSafePath(io, sql_path) catch return callStub(allocator, "Invalid sql_path: outside workspace");
    validateSafePath(io, output_dir) catch return callStub(allocator, "Invalid output_dir: outside workspace");

    // Build CLI args for cmdScaffold
    var args = std.ArrayList([]const u8).empty;
    defer args.deinit(allocator);
    const project_name = blk: {
        const base = std.fs.path.basename(output_dir);
        if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) break :blk "app";
        break :blk base;
    };
    const out_parent = std.fs.path.dirname(output_dir) orelse ".";
    try args.appendSlice(allocator, &.{ "--sql", sql_path, "--out", out_parent, "--name", project_name });
    if (getStringArg(arguments, "diff_old_sql") catch return callStub(allocator, "Invalid diff_old_sql")) |diff_old| {
        validateSafePath(io, diff_old) catch return callStub(allocator, "Invalid diff_old_sql: outside workspace");
        try args.appendSlice(allocator, &.{ "--diff", diff_old });
    }
    if (getStringArg(arguments, "orm_backend") catch return callStub(allocator, "Invalid orm_backend")) |backend| {
        if (std.mem.eql(u8, backend, "zent")) {
            return callStub(allocator, "orm_backend=zent is not supported via MCP scaffold; use sqlx or `zmodu orm --backend zent`");
        }
        if (!std.mem.eql(u8, backend, "sqlx")) {
            return callStub(allocator, "Unknown orm_backend");
        }
    }

    main_mod.cmdScaffold(io, allocator, args.items) catch |err| {
        return allocator.print("{{\"error\":\"scaffold failed: {}\"}}", .{err});
    };
    return allocator.dupe(u8, "{\"success\":true,\"message\":\"Scaffold completed\"}");
}

fn callModuleCmd(io: Io, allocator: std.mem.Allocator, arguments: ?std.json.Value) ![]const u8 {
    const name = (getStringArg(arguments, "name") catch return callStub(allocator, "Invalid name")) orelse
        return callStub(allocator, "Missing name");

    var dest_dir: ?Io.Dir = null;
    defer if (dest_dir) |dir| dir.close(io);
    var orig_dir: ?Io.Dir = null;
    defer if (orig_dir) |dir| {
        std.process.setCurrentDir(io, dir) catch |err| {
            std.log.debug("[mcp] failed to restore working directory: {s}", .{@errorName(err)});
        };
        dir.close(io);
    };
    if (getStringArg(arguments, "output_dir") catch return callStub(allocator, "Invalid output_dir")) |output_dir| {
        validateSafePath(io, output_dir) catch return callStub(allocator, "Invalid output_dir: outside workspace");
        orig_dir = Io.Dir.cwd().openDir(io, ".", .{}) catch return callStub(allocator, "Invalid output_dir");
        dest_dir = Io.Dir.cwd().openDir(io, output_dir, .{}) catch return callStub(allocator, "Invalid output_dir");
        std.process.setCurrentDir(io, dest_dir.?) catch return callStub(allocator, "Invalid output_dir");
    }

    var args = std.ArrayList([]const u8).empty;
    defer args.deinit(allocator);
    try args.append(allocator, name);

    main_mod.cmdModule(io, allocator, args.items) catch |err| {
        return allocator.print("{{\"error\":\"module failed: {}\"}}", .{err});
    };
    const esc_name = try jsonEscape(allocator, name);
    defer allocator.free(esc_name);
    return allocator.print("{{\"success\":true,\"module\":\"{s}\"}}", .{esc_name});
}

fn callVerify(io: Io, allocator: std.mem.Allocator, arguments: ?std.json.Value) ![]const u8 {
    const project_dir = extractProjectDir(io, arguments) catch return callStub(allocator, "Invalid project_dir");

    const report = verify_mod.verifyProject(allocator, io, project_dir) catch |err| {
        return allocator.print("{{\"error\":\"verify failed: {}\"}}", .{err});
    };
    defer {
        for (report.checks) |c| {
            if (c.details) |d| allocator.free(d);
        }
        allocator.free(report.checks);
        for (report.errors) |e| allocator.free(e);
        allocator.free(report.errors);
        for (report.warnings) |w| allocator.free(w);
        allocator.free(report.warnings);
        allocator.free(report.summary);
    }

    // Build detailed JSON output with proper escaping
    var parts = std.ArrayList(u8).empty;
    defer parts.deinit(allocator);

    try parts.appendSlice(allocator, "{\"pass\":");
    try parts.appendSlice(allocator, if (report.pass) "true" else "false");

    const esc_summary = try jsonEscape(allocator, report.summary);
    defer allocator.free(esc_summary);
    try parts.appendSlice(allocator, ",\"summary\":\"");
    try parts.appendSlice(allocator, esc_summary);
    try parts.appendSlice(allocator, "\",\"checks\":[");
    for (report.checks, 0..) |c, i| {
        if (i > 0) try parts.appendSlice(allocator, ",");
        const status_str = switch (c.status) {
            .pass => "pass",
            .fail => "fail",
            .warn => "warn",
            .skip => "skip",
        };
        const esc_name = try jsonEscape(allocator, c.name);
        defer allocator.free(esc_name);
        if (c.details) |d| {
            const esc_details = try jsonEscape(allocator, d);
            defer allocator.free(esc_details);
            const entry = try allocator.print("{{\"name\":\"{s}\",\"status\":\"{s}\",\"details\":\"{s}\"}}", .{ esc_name, status_str, esc_details });
            defer allocator.free(entry);
            try parts.appendSlice(allocator, entry);
        } else {
            const entry = try allocator.print("{{\"name\":\"{s}\",\"status\":\"{s}\"}}", .{ esc_name, status_str });
            defer allocator.free(entry);
            try parts.appendSlice(allocator, entry);
        }
    }
    try parts.appendSlice(allocator, "],\"errors\":[");
    for (report.errors, 0..) |e, i| {
        if (i > 0) try parts.appendSlice(allocator, ",");
        const esc_e = try jsonEscape(allocator, e);
        defer allocator.free(esc_e);
        try parts.appendSlice(allocator, "\"");
        try parts.appendSlice(allocator, esc_e);
        try parts.appendSlice(allocator, "\"");
    }
    try parts.appendSlice(allocator, "],\"warnings\":[");
    for (report.warnings, 0..) |warn, i| {
        if (i > 0) try parts.appendSlice(allocator, ",");
        const esc_w = try jsonEscape(allocator, warn);
        defer allocator.free(esc_w);
        try parts.appendSlice(allocator, "\"");
        try parts.appendSlice(allocator, esc_w);
        try parts.appendSlice(allocator, "\"");
    }
    try parts.appendSlice(allocator, "]}");

    return parts.toOwnedSlice(allocator);
}

fn callAudit(io: Io, allocator: std.mem.Allocator, arguments: ?std.json.Value) ![]const u8 {
    const project_dir = extractProjectDir(io, arguments) catch return callStub(allocator, "Invalid project_dir");
    return audit_mod.auditJsonFor(io, allocator, project_dir) catch |err| {
        return allocator.print("{{\"error\":\"audit failed: {}\"}}", .{err});
    };
}

fn callGraph(io: Io, allocator: std.mem.Allocator, arguments: ?std.json.Value) ![]const u8 {
    const project_dir = extractProjectDir(io, arguments) catch return callStub(allocator, "Invalid project_dir");
    const mermaid = audit_mod.renderMermaid(io, allocator, project_dir) catch |err| {
        return allocator.print("{{\"error\":\"graph failed: {}\"}}", .{err});
    };
    defer allocator.free(mermaid);
    const esc = try jsonEscape(allocator, mermaid);
    defer allocator.free(esc);
    return allocator.print("{{\"mermaid\":\"{s}\"}}", .{esc});
}

fn callDoctor(io: Io, allocator: std.mem.Allocator, arguments: ?std.json.Value) ![]const u8 {
    const project_dir = extractProjectDir(io, arguments) catch return callStub(allocator, "Invalid project_dir");
    return doctor_mod.doctorJsonFor(io, allocator, project_dir) catch |err| {
        return allocator.print("{{\"error\":\"doctor failed: {}\"}}", .{err});
    };
}

fn callHarden(io: Io, allocator: std.mem.Allocator, arguments: ?std.json.Value) ![]const u8 {
    const project_dir = extractProjectDir(io, arguments) catch return callStub(allocator, "Invalid project_dir");
    return harden_mod.hardenJsonFor(io, allocator, project_dir) catch |err| {
        return allocator.print("{{\"error\":\"harden failed: {}\"}}", .{err});
    };
}

fn getBoolArg(arguments: ?std.json.Value, key: []const u8) ?bool {
    const args_val = arguments orelse return null;
    if (args_val != .object) return null;
    const v = args_val.object.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn callContext(io: Io, allocator: std.mem.Allocator, arguments: ?std.json.Value) ![]const u8 {
    const project_dir = extractProjectDir(io, arguments) catch return callStub(allocator, "Invalid project_dir");
    const module_name = (getStringArg(arguments, "module") catch return callStub(allocator, "Invalid module")) orelse "";
    if (module_name.len > 0) {
        return context_mod.buildModuleContextJson(allocator, io, project_dir, module_name) catch |err| {
            if (err == error.OutOfMemory) return err;
            return callStub(allocator, "module not found or invalid");
        };
    }
    return context_mod.buildContextJson(allocator, io, project_dir) catch |err| {
        return allocator.print("{{\"error\":\"context failed: {s}\"}}", .{@errorName(err)});
    };
}

fn callExplainRule(allocator: std.mem.Allocator, arguments: ?std.json.Value) ![]const u8 {
    const rule_id = (getStringArg(arguments, "rule_id") catch return callStub(allocator, "Invalid rule_id")) orelse
        return callStub(allocator, "Missing rule_id");
    if (try rule_docs.explainJson(allocator, rule_id)) |json| return json;
    const esc_id = try jsonEscape(allocator, rule_id);
    defer allocator.free(esc_id);
    const ids_json = try rule_docs.allIdsJson(allocator);
    defer allocator.free(ids_json);
    return allocator.print("{{\"error\":\"unknown rule id {s}\",\"rules\":{s}}}", .{ esc_id, ids_json });
}

fn callCheck(io: Io, allocator: std.mem.Allocator, arguments: ?std.json.Value) ![]const u8 {
    const project_dir = extractProjectDir(io, arguments) catch return callStub(allocator, "Invalid project_dir");
    const include_build = getBoolArg(arguments, "include_build") orelse false;
    const include_harden = getBoolArg(arguments, "harden") orelse false;
    return mcp_check.runCheck(io, allocator, project_dir, .{
        .include_build = include_build,
        .include_harden = include_harden,
    }) catch |err| {
        return allocator.print("{{\"error\":\"check failed: {s}\"}}", .{@errorName(err)});
    };
}

fn callDiff(io: Io, allocator: std.mem.Allocator, arguments: ?std.json.Value) ![]const u8 {
    const old_sql_path = (getStringArg(arguments, "old_sql") catch return callStub(allocator, "Invalid old_sql")) orelse
        return callStub(allocator, "Missing old_sql");
    const new_sql_path = (getStringArg(arguments, "new_sql") catch return callStub(allocator, "Invalid new_sql")) orelse
        return callStub(allocator, "Missing new_sql");
    validateSafePath(io, old_sql_path) catch return callStub(allocator, "Invalid old_sql: outside workspace");
    validateSafePath(io, new_sql_path) catch return callStub(allocator, "Invalid new_sql: outside workspace");

    const old_sql = Io.Dir.cwd().readFileAlloc(io, old_sql_path, allocator, Io.Limit.limited(10 * 1024 * 1024)) catch |err| {
        return allocator.print("{{\"error\":\"cannot read old_sql: {}\"}}", .{err});
    };
    defer allocator.free(old_sql);
    const new_sql = Io.Dir.cwd().readFileAlloc(io, new_sql_path, allocator, Io.Limit.limited(10 * 1024 * 1024)) catch |err| {
        return allocator.print("{{\"error\":\"cannot read new_sql: {}\"}}", .{err});
    };
    defer allocator.free(new_sql);

    const old_tables = main_mod.parseSqlSchema(allocator, old_sql) catch |err| {
        return allocator.print("{{\"error\":\"parse old SQL failed: {}\"}}", .{err});
    };
    defer main_mod.freeTableDefs(allocator, old_tables);
    const new_tables = main_mod.parseSqlSchema(allocator, new_sql) catch |err| {
        return allocator.print("{{\"error\":\"parse new SQL failed: {}\"}}", .{err});
    };
    defer main_mod.freeTableDefs(allocator, new_tables);

    const diffs = sql_diff.diffTables(allocator, old_tables, new_tables) catch |err| {
        return allocator.print("{{\"error\":\"diff failed: {}\"}}", .{err});
    };
    defer {
        for (diffs) |d| if (d.column_changes.len > 0) allocator.free(d.column_changes);
        allocator.free(diffs);
    }

    if (diffs.len == 0) {
        return allocator.dupe(u8, "{\"changed_tables\":0,\"diffs\":[]}");
    }

    // Build simple JSON output using allocPrint
    var parts = std.ArrayList(u8).empty;
    defer parts.deinit(allocator);
    try parts.appendSlice(allocator, "{\"changed_tables\":");
    const count_str = try allocator.print("{d}", .{diffs.len});
    defer allocator.free(count_str);
    try parts.appendSlice(allocator, count_str);
    try parts.appendSlice(allocator, ",\"diffs\":[");
    for (diffs, 0..) |d, i| {
        if (i > 0) try parts.appendSlice(allocator, ",");
        const change_str = switch (d.change_type) {
            .added => "added",
            .removed => "removed",
            .modified => "modified",
        };
        const esc_table = try jsonEscape(allocator, d.table_name);
        defer allocator.free(esc_table);
        const entry = try allocator.print("{{\"table\":\"{s}\",\"change\":\"{s}\"", .{ esc_table, change_str });
        defer allocator.free(entry);
        try parts.appendSlice(allocator, entry);

        // Include column changes for modified tables
        if (d.column_changes.len > 0) {
            try parts.appendSlice(allocator, ",\"column_changes\":[");
            for (d.column_changes, 0..) |cc, ci| {
                if (ci > 0) try parts.appendSlice(allocator, ",");
                const cc_type = switch (cc.change_type) {
                    .added => "added",
                    .removed => "removed",
                    .type_changed => "type_changed",
                    .nullable_changed => "nullable_changed",
                    .default_changed => "default_changed",
                    .primary_key_changed => "primary_key_changed",
                    .unique_changed => "unique_changed",
                };
                const esc_col = try jsonEscape(allocator, cc.column_name);
                defer allocator.free(esc_col);
                if (cc.old_type) |ot| {
                    const esc_ot = try jsonEscape(allocator, ot);
                    defer allocator.free(esc_ot);
                    const esc_nt = try jsonEscape(allocator, cc.new_type orelse "");
                    defer allocator.free(esc_nt);
                    const cc_entry = try allocator.print("{{\"column\":\"{s}\",\"change\":\"{s}\",\"old_type\":\"{s}\",\"new_type\":\"{s}\"}}", .{ esc_col, cc_type, esc_ot, esc_nt });
                    defer allocator.free(cc_entry);
                    try parts.appendSlice(allocator, cc_entry);
                } else {
                    const cc_entry = try allocator.print("{{\"column\":\"{s}\",\"change\":\"{s}\"}}", .{ esc_col, cc_type });
                    defer allocator.free(cc_entry);
                    try parts.appendSlice(allocator, cc_entry);
                }
            }
            try parts.appendSlice(allocator, "]");
        }

        try parts.appendSlice(allocator, "}");
    }
    try parts.appendSlice(allocator, "]}");
    return parts.toOwnedSlice(allocator);
}

// ── Helpers ──

fn rpcError(allocator: std.mem.Allocator, id: std.json.Value, code: i64, message: []const u8) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const value = try buildErrorResponseValue(arena.allocator(), id, code, message);
    const json_str = try std.json.Stringify.valueAlloc(arena.allocator(), value, .{});
    return try allocator.dupe(u8, json_str);
}

fn buildResponseValue(allocator: std.mem.Allocator, id: std.json.Value, result: std.json.Value) !std.json.Value {
    var resp: std.json.ObjectMap = .{};
    try resp.put(allocator, "jsonrpc", .{ .string = "2.0" });
    try resp.put(allocator, "id", id);
    try resp.put(allocator, "result", result);
    return .{ .object = resp };
}

fn buildErrorResponseValue(allocator: std.mem.Allocator, id: std.json.Value, code: i64, message: []const u8) !std.json.Value {
    var resp: std.json.ObjectMap = .{};
    try resp.put(allocator, "jsonrpc", .{ .string = "2.0" });
    try resp.put(allocator, "id", id);
    var err_obj: std.json.ObjectMap = .{};
    try err_obj.put(allocator, "code", .{ .integer = code });
    try err_obj.put(allocator, "message", .{ .string = message });
    try resp.put(allocator, "error", .{ .object = err_obj });
    return .{ .object = resp };
}

/// Escape a string for safe JSON embedding (handles \, ", control chars).
/// Caller owns returned memory.
fn jsonEscape(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    for (s) |c| {
        switch (c) {
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '"' => try buf.appendSlice(allocator, "\\\""),
            '\n' => try buf.appendSlice(allocator, "\\n"),
            '\r' => try buf.appendSlice(allocator, "\\r"),
            '\t' => try buf.appendSlice(allocator, "\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => {
                const esc = try allocator.print("\\u{x:0>4}", .{c});
                defer allocator.free(esc);
                try buf.appendSlice(allocator, esc);
            },
            else => try buf.append(allocator, c),
        }
    }
    return buf.toOwnedSlice(allocator);
}

const ParamDef = struct {
    name: []const u8,
    type: []const u8,
    desc: []const u8,
    opt: bool = false,
};

fn makeToolSchema(allocator: std.mem.Allocator, name: []const u8, description: []const u8, params: []const ParamDef) !std.json.Value {
    var properties: std.json.ObjectMap = .{};
    var required_arr = std.json.Array.init(allocator);

    for (params) |p| {
        var prop: std.json.ObjectMap = .{};
        try prop.put(allocator, "type", .{ .string = p.type });
        try prop.put(allocator, "description", .{ .string = p.desc });
        try properties.put(allocator, p.name, .{ .object = prop });
        if (!p.opt) {
            try required_arr.append(.{ .string = p.name });
        }
    }

    var schema: std.json.ObjectMap = .{};
    try schema.put(allocator, "type", .{ .string = "object" });
    try schema.put(allocator, "properties", .{ .object = properties });
    if (required_arr.items.len > 0) {
        try schema.put(allocator, "required", .{ .array = required_arr });
    }

    var tool: std.json.ObjectMap = .{};
    try tool.put(allocator, "name", .{ .string = name });
    try tool.put(allocator, "description", .{ .string = description });
    try tool.put(allocator, "inputSchema", .{ .object = schema });
    return std.json.Value{ .object = tool };
}

// ── Tests ──

test "handleMessage returns error for invalid JSON" {
    const allocator = std.testing.allocator;
    const resp = try handleMessage(std.testing.io, allocator, "not json");
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "Parse error") != null);
}

test "handleMessage dispatches initialize" {
    const allocator = std.testing.allocator;
    const resp = try handleMessage(std.testing.io, allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}");
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "zmodu") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "protocolVersion") != null);
}

test "handleMessage dispatches tools/list" {
    const allocator = std.testing.allocator;
    const resp = try handleMessage(std.testing.io, allocator, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}");
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "zmodu_scaffold") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "zmodu_version") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "zmodu_verify") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "zmodu_diff") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "zmodu_doctor") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "zmodu_harden") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "zmodu_context") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "zmodu_explain_rule") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "zmodu_check") != null);
}

test "handleMessage dispatches tools/call for doctor and harden" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/orders");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/orders/module.zig", .data =
        \\pub const info = .{ .name = "orders", .dependencies = &.{} };
        \\
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const dir_path = path_buf[0..dir_len];

    const doc_req = try allocator.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{{\"name\":\"zmodu_doctor\",\"arguments\":{{\"project_dir\":\"{s}\"}}}}}}",
        .{dir_path},
    );
    defer allocator.free(doc_req);
    const doc_resp = try handleMessage(io, allocator, doc_req);
    defer allocator.free(doc_resp);
    try std.testing.expect(std.mem.indexOf(u8, doc_resp, "orders") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc_resp, "\\\"ok\\\":true") != null);

    const harden_req = try allocator.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/call\",\"params\":{{\"name\":\"zmodu_harden\",\"arguments\":{{\"project_dir\":\"{s}\"}}}}}}",
        .{dir_path},
    );
    defer allocator.free(harden_req);
    const harden_resp = try handleMessage(io, allocator, harden_req);
    defer allocator.free(harden_resp);
    try std.testing.expect(std.mem.indexOf(u8, harden_resp, "\\\"pass\\\":true") != null);
}

test "handleMessage dispatches tools/call for zmodu_explain_rule" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const req = "{\"jsonrpc\":\"2.0\",\"id\":100,\"method\":\"tools/call\",\"params\":{\"name\":\"zmodu_explain_rule\",\"arguments\":{\"rule_id\":\"b3\"}}}";
    const resp = try handleMessage(io, allocator, req);
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"isError\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "summary") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "exact_condition") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "data.scopedQuery") != null);

    const bad_req = "{\"jsonrpc\":\"2.0\",\"id\":101,\"method\":\"tools/call\",\"params\":{\"name\":\"zmodu_explain_rule\",\"arguments\":{\"rule_id\":\"not-a-rule\"}}}";
    const bad_resp = try handleMessage(io, allocator, bad_req);
    defer allocator.free(bad_resp);
    try std.testing.expect(std.mem.indexOf(u8, bad_resp, "unknown rule id") != null);
    try std.testing.expect(std.mem.indexOf(u8, bad_resp, "rules") != null);

    const miss_req = "{\"jsonrpc\":\"2.0\",\"id\":102,\"method\":\"tools/call\",\"params\":{\"name\":\"zmodu_explain_rule\",\"arguments\":{}}}";
    const miss_resp = try handleMessage(io, allocator, miss_req);
    defer allocator.free(miss_resp);
    try std.testing.expect(std.mem.indexOf(u8, miss_resp, "Missing rule_id") != null);
}

test "handleMessage returns error for unknown method" {
    const allocator = std.testing.allocator;
    const resp = try handleMessage(std.testing.io, allocator, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"unknown\"}");
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "Method not found") != null);
}

test "handleMessage dispatches tools/call for version" {
    const allocator = std.testing.allocator;
    const resp = try handleMessage(std.testing.io, allocator, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"zmodu_version\",\"arguments\":{}}}");
    defer allocator.free(resp);
    // Assert against the single source of truth (build.zig.zon via build_options)
    // rather than a literal that drifts on every release.
    try std.testing.expect(std.mem.indexOf(u8, resp, main_mod.ZMODU_VERSION) != null);
}

test "handleMessage handles notification (no id)" {
    const allocator = std.testing.allocator;
    const resp = try handleMessage(std.testing.io, allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
    defer allocator.free(resp);
    try std.testing.expectEqual(@as(usize, 0), resp.len);
}

test "handleMessage returns error for tools/call with unknown tool" {
    const allocator = std.testing.allocator;
    const resp = try handleMessage(std.testing.io, allocator, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"unknown_tool\",\"arguments\":{}}}");
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "Unknown tool") != null);
}

test "handleMessage rejects non-object root, wrong-typed fields, and echoes id" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const r1 = try handleMessage(io, allocator, "123");
    defer allocator.free(r1);
    try std.testing.expect(std.mem.indexOf(u8, r1, "Invalid Request") != null);

    const r2 = try handleMessage(io, allocator, "{\"jsonrpc\":\"2.0\",\"id\":77,\"method\":42}");
    defer allocator.free(r2);
    try std.testing.expect(std.mem.indexOf(u8, r2, "\"id\":77") != null);
    try std.testing.expect(std.mem.indexOf(u8, r2, "Invalid method") != null);

    const r3 = try handleMessage(io, allocator, "{\"jsonrpc\":\"2.0\",\"id\":78,\"method\":\"tools/call\",\"params\":[]}");
    defer allocator.free(r3);
    try std.testing.expect(std.mem.indexOf(u8, r3, "\"id\":78") != null);
    try std.testing.expect(std.mem.indexOf(u8, r3, "Invalid params") != null);

    const r4 = try handleMessage(io, allocator, "{\"jsonrpc\":\"2.0\",\"id\":79,\"method\":\"tools/call\",\"params\":{\"name\":\"zmodu_doctor\",\"arguments\":{\"project_dir\":123}}}");
    defer allocator.free(r4);
    try std.testing.expect(std.mem.indexOf(u8, r4, "Invalid project_dir") != null);
}

test "handleMessage rejects path traversal and paths outside workspace" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const r1 = try handleMessage(io, allocator, "{\"jsonrpc\":\"2.0\",\"id\":80,\"method\":\"tools/call\",\"params\":{\"name\":\"zmodu_doctor\",\"arguments\":{\"project_dir\":\"../..\"}}}");
    defer allocator.free(r1);
    try std.testing.expect(std.mem.indexOf(u8, r1, "Invalid project_dir") != null);

    const r2 = try handleMessage(io, allocator, "{\"jsonrpc\":\"2.0\",\"id\":81,\"method\":\"tools/call\",\"params\":{\"name\":\"zmodu_harden\",\"arguments\":{\"project_dir\":\"/etc\"}}}");
    defer allocator.free(r2);
    try std.testing.expect(std.mem.indexOf(u8, r2, "Invalid project_dir") != null);
}

test "leftover batch3: mcp module honors output_dir" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.createDirPath(io, "elsewhere");
    const resp = try handleMessage(io, allocator, "{\"jsonrpc\":\"2.0\",\"id\":90,\"method\":\"tools/call\",\"params\":{\"name\":\"zmodu_module\",\"arguments\":{\"name\":\"notes\",\"output_dir\":\"elsewhere\"}}}");
    defer allocator.free(resp);
    tmp.dir.access(io, "elsewhere/src/modules/notes/module.zig", .{}) catch {
        return error.ModuleNotWrittenUnderOutputDir;
    };
    tmp.dir.access(io, "src/modules/notes/module.zig", .{}) catch |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
        return;
    };
    return error.ModuleWrittenToProcessCwd;
}

test "leftover batch3: mcp scaffold rejects zent backend" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "notes.sql",
        .data = "CREATE TABLE notes (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, title TEXT NOT NULL);\n",
    });
    const resp = try handleMessage(io, allocator, "{\"jsonrpc\":\"2.0\",\"id\":91,\"method\":\"tools/call\",\"params\":{\"name\":\"zmodu_scaffold\",\"arguments\":{\"sql_path\":\"notes.sql\",\"output_dir\":\"zentout\",\"orm_backend\":\"zent\"}}}");
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"success\":true") == null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "zent") != null);
}

test "leftover batch20: initialize echoes string ids and advertises tools" {
    const allocator = std.testing.allocator;
    const resp = try handleMessage(std.testing.io, allocator, "{\"jsonrpc\":\"2.0\",\"id\":\"abc\",\"method\":\"initialize\",\"params\":{}}");
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"id\":\"abc\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"tools\"") != null);
}

test "leftover batch20: mcp scaffold uses the output directory name" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "notes.sql",
        .data = "CREATE TABLE notes (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, title TEXT NOT NULL);\n",
    });
    const resp = try handleMessage(io, allocator, "{\"jsonrpc\":\"2.0\",\"id\":92,\"method\":\"tools/call\",\"params\":{\"name\":\"zmodu_scaffold\",\"arguments\":{\"sql_path\":\"notes.sql\",\"output_dir\":\"shopfront\"}}}");
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "Scaffold completed") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"isError\":false") != null);
    tmp.dir.access(io, "shopfront/build.zig.zon", .{}) catch return error.ScaffoldNameWasApp;
    tmp.dir.access(io, "shopfront/shopfront/build.zig.zon", .{}) catch |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
        tmp.dir.access(io, "shopfront/app/build.zig.zon", .{}) catch |err2| {
            try std.testing.expectEqual(error.FileNotFound, err2);
            return;
        };
        return error.ScaffoldNestedApp;
    };
    return error.ScaffoldNestedTwice;
}

test "leftover batch23: mcp scaffold refuses a symlink parent that escapes cwd" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var outside = std.testing.tmpDir(.{});
    defer outside.cleanup();
    var orig = try Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "notes.sql",
        .data = "CREATE TABLE notes (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, title TEXT NOT NULL);\n",
    });
    var out_buf: [std.fs.max_path_bytes]u8 = undefined;
    const out_len = try outside.dir.realPath(io, &out_buf);
    try tmp.dir.symLink(io, out_buf[0..out_len], "escape", .{});
    const resp = try handleMessage(io, allocator, "{\"jsonrpc\":\"2.0\",\"id\":93,\"method\":\"tools/call\",\"params\":{\"name\":\"zmodu_scaffold\",\"arguments\":{\"sql_path\":\"notes.sql\",\"output_dir\":\"escape/pwned\",\"name\":\"app\"}}}");
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "Scaffold completed") == null);
    outside.dir.access(io, "pwned/build.zig.zon", .{}) catch |err| {
        try std.testing.expectEqual(error.FileNotFound, err);
        return;
    };
    return error.ScaffoldEscapedWorkspace;
}

test "leftover batch26: mcp doctor refuses a missing project directory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig = try Io.Dir.cwd().openDir(io, ".", .{});
    defer orig.close(io);
    defer std.process.setCurrentDir(io, orig) catch {};
    try std.process.setCurrentDir(io, tmp.dir);
    const resp = try handleMessage(io, allocator, "{\"jsonrpc\":\"2.0\",\"id\":94,\"method\":\"tools/call\",\"params\":{\"name\":\"zmodu_doctor\",\"arguments\":{\"project_dir\":\"no-such-dir\"}}}");
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\\\"ok\\\":true") == null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"isError\":true") != null or std.mem.indexOf(u8, resp, "error") != null);
}

test "zmodu_context MCP tool supports optional module argument" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const list_raw = "{\"jsonrpc\":\"2.0\",\"id\":77,\"method\":\"tools/list\"}";
    const list_resp = try handleMessage(io, allocator, list_raw);
    defer allocator.free(list_resp);
    const lp = try std.json.parseFromSlice(std.json.Value, allocator, list_resp, .{});
    defer lp.deinit();
    const tools_arr = lp.value.object.get("result").?.object.get("tools").?.array.items;
    var found_ctx = false;
    for (tools_arr) |tv| {
        const tobj = tv.object;
        if (std.mem.eql(u8, tobj.get("name").?.string, "zmodu_context")) {
            found_ctx = true;
            const props = tobj.get("inputSchema").?.object.get("properties").?.object;
            try std.testing.expect(props.get("module") != null);
            const req_arr = tobj.get("inputSchema").?.object.get("required");
            if (req_arr) |ra| {
                for (ra.array.items) |rv| {
                    try std.testing.expect(!std.mem.eql(u8, rv.string, "module"));
                }
            }
        }
    }
    try std.testing.expect(found_ctx);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/user");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/user/module.zig", .data = "pub const info = .{ .name = \"user\", .dependencies = &.{\"auth\"} };\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/user/service.zig", .data = "pub fn mcpPublicGetUser() void {}\nfn mcpPrivateSecretHelper() void {}\n" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const dir_path = path_buf[0..dir_len];

    const req = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":78,\"method\":\"tools/call\",\"params\":{{\"name\":\"zmodu_context\",\"arguments\":{{\"project_dir\":\"{s}\",\"module\":\"user\"}}}}}}", .{dir_path});
    defer allocator.free(req);
    const resp = try handleMessage(io, allocator, req);
    defer allocator.free(resp);
    try std.testing.expect(std.mem.indexOf(u8, resp, "\"isError\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "mcpPublicGetUser") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "mcpPrivateSecretHelper") == null);

    const req_all = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":79,\"method\":\"tools/call\",\"params\":{{\"name\":\"zmodu_context\",\"arguments\":{{\"project_dir\":\"{s}\"}}}}}}", .{dir_path});
    defer allocator.free(req_all);
    const resp_all = try handleMessage(io, allocator, req_all);
    defer allocator.free(resp_all);
    try std.testing.expect(std.mem.indexOf(u8, resp_all, "\"isError\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp_all, "rules") != null);

    const bad_req = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":80,\"method\":\"tools/call\",\"params\":{{\"name\":\"zmodu_context\",\"arguments\":{{\"project_dir\":\"{s}\",\"module\":\"nope_mod\"}}}}}}", .{dir_path});
    defer allocator.free(bad_req);
    const bad_resp = try handleMessage(io, allocator, bad_req);
    defer allocator.free(bad_resp);
    try std.testing.expect(std.mem.indexOf(u8, bad_resp, "\"isError\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, bad_resp, "module not found or invalid") != null);
}
