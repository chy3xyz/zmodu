//! Golden templates for AI coding agents — stack-aware bodies shared by
//! `zmodu scaffold` (`cmdScaffold`) and `zmodu context --init-templates`.
//! Never emit a sqlx transaction template for a zent project (#47).

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;

pub const names = [_][]const u8{
    "module.zig",
    "route.zig",
    "transaction.zig",
    "persistence.zig",
    "test.zig",
};

pub fn bodyFor(name: []const u8, is_zent: bool) []const u8 {
    if (std.mem.eql(u8, name, "module.zig")) return
    \\const zmodu = @import("zmodu");
    \\
    \\pub const info = zmodu.api.Module{
    \\    .name = "<module>",
    \\    .description = "<what this module owns>",
    \\    .dependencies = &.{},
    \\};
    \\
    \\pub fn init() !void {}
    \\pub fn deinit() void {}
    \\
    ;
    if (std.mem.eql(u8, name, "route.zig")) return
    \\const std = @import("std");
    \\const http = @import("zmodu").http;
    \\
    \\pub const State = struct { /* service pointer from main.zig */ };
    \\pub const module_name = "<module>";
    \\pub const nest = .{"<path>"};
    \\
    \\pub const routes = [_]http.RouteSpec(State){
    \\    .{ .method = .GET, .path = "{id}", .handler = getOne, .meta = .{ .auth = .jwt, .permission = "<module>:read" } },
    \\};
    \\
    \\fn getOne(ctx: *http.Context, _: *State) !void {
    \\    const id = try ctx.paramInt(i64, "id");
    \\    const raw = ctx.tenantId() orelse return http.respondErr(ctx, error.Unauthorized);
    \\    const tenant_id = std.fmt.parseInt(i64, raw, 10) catch return http.respondErr(ctx, error.Unauthorized);
    \\    _ = .{ id, tenant_id };
    \\    try ctx.jsonStruct(200, .{ .ok = true });
    \\}
    \\
    ;
    if (std.mem.eql(u8, name, "transaction.zig")) {
        if (is_zent) return
        \\// zent stack (never sqlx): one tx.deinit(), errdefer rollback, setFields + SaveOne.
        \\// Replace `client` with your generated zent client accessor.
        \\const std = @import("std");
        \\pub fn updateUserStatus(client: anytype, user_id: i64, now: i64, status: i32) !void {
        \\    var tx = try client.beginTx();
        \\    defer tx.deinit();
        \\    errdefer tx.rollback() catch |err| std.log.warn("tx rollback failed: {s}", .{@errorName(err)});
        \\    var u = tx.user.Update();
        \\    defer u.deinit();
        \\    try u.setFields(.{ .status = status, .update_time = now });
        \\    _ = try u.Where(.{tx.user.predicates.idEQ(.{ .int = user_id })});
        \\    try u.SaveOne(); // !void, 0 rows -> error.NotFound
        \\    try tx.commit();
        \\}
        \\
        ;
        return
        \\// Built-in sqlx stack: tenant-scoped multi-step write inside one tx.
        \\const data = @import("zmodu").data;
        \\const model = @import("model.zig");
        \\
        \\pub fn updateStatus(backend: data.SqlxBackend, budget: data.sqlx.SqlContext, tenant_id: i64, id: i64, status: i64) !u64 {
        \\    return try backend.withTx(budget, u64, struct {
        \\        fn run(tx: *data.sqlx.Transaction) !u64 {
        \\            var q = data.scopedQuery(model.Entity, tx, tenant_id);
        \\            defer q.deinit();
        \\            return try q.set("status", status).whereEq("id", id).update();
        \\        }
        \\    }.run);
        \\}
        \\
        ;
    }
    if (std.mem.eql(u8, name, "persistence.zig")) {
        if (is_zent) return
        \\// zent persistence golden (1.3.0): QueryOptions + apply + tiebreaker order_by + paged + setFields.
        \\// Replace `client.user` and columns with your entity accessor (precheck via `zig build export-schema -- --search user` then `--table <name>`).
        \\const zent = @import("zent");
        \\const sql = @import("zent").sql;
        \\
        \\pub fn listUsers(client: anytype, min_score: i32, page: usize) !void {
        \\    var q = client.user.Query();
        \\    defer q.deinit();
        \\    try q.apply(zent.codegen.QueryOptions{
        \\        .where = &.{sql.GT("score", .{ .int = min_score })},
        \\        // paged() never adds ORDER BY: always include a unique tiebreaker like id.
        \\        .order_by = &.{sql.OrderAsc("create_time"), sql.OrderAsc("id")},
        \\    });
        \\    var page_res = try q.paged(page, 20);
        \\    defer page_res.deinit();
        \\    _ = page_res;
        \\}
        \\
        \\pub fn createUser(client: anytype, name: []const u8 age: i32) !void {
        \\    var c = try client.user.Create();
        \\    defer c.deinit();
        \\    try c.setFields(.{ .name = name, .age = age });
        \\    var row = try c.Save();
        \\    defer client.user.deinitRow(&row);
        \\}
        \\
        ;
        return
        \\// Built-in sqlx golden CRUD: data.Repository(T) with explicit tenant scope.
        \\const data = @import("zmodu").data;
        \\const model = @import("model.zig");
        \\
        \\pub fn repo(backend: *data.SqlxBackend, orm: *data.orm.Orm(data.SqlxBackend)) data.Repository(model.Entity) {
        \\    _ = backend;
        \\    return .{ .orm = orm };
        \\}
        \\
        ;
    }
    return
    \\const Testkit = @import("zmodu").http.Testkit;
    \\
    \\// Use Testkit.dispatch with signBearerToken + openMemorySqlite; assert
    \\// tenant B cannot read tenant A's rows (401/403/404 as appropriate).
    \\test "<module>: tenant isolation" {
    \\    _ = Testkit;
    \\}
    \\
    ;
}

/// Materialize stack-appropriate templates into `<project_dir>/.zmodu/templates/`.
/// Existing files are kept unless `force` is true. Returns number of files written.
pub fn write(io: Io, allocator: std.mem.Allocator, project_dir: []const u8, is_zent: bool, force: bool) !usize {
    const tpl_dir = try std.fs.path.join(allocator, &.{ project_dir, ".zmodu", "templates" });
    defer allocator.free(tpl_dir);
    try Dir.cwd().createDirPath(io, tpl_dir);
    var written: usize = 0;
    for (names) |name| {
        const path = try std.fs.path.join(allocator, &.{ tpl_dir, name });
        defer allocator.free(path);
        var exists = false;
        if (Dir.cwd().access(io, path, .{})) |_| exists = true else |_| {}
        if (exists and !force) continue;
        const file = try Dir.cwd().createFile(io, path, .{ .truncate = true });
        defer file.close(io);
        try file.writeStreamingAll(io, bodyFor(name, is_zent));
        written += 1;
    }
    return written;
}

test "ai_templates switch transaction body by stack and write files" {
    try std.testing.expect(std.mem.indexOf(u8, bodyFor("transaction.zig", true), "data.scopedQuery") == null);
    try std.testing.expect(std.mem.indexOf(u8, bodyFor("transaction.zig", true), "SaveOne") != null);
    try std.testing.expect(std.mem.indexOf(u8, bodyFor("transaction.zig", false), "scopedQuery") != null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &buf);
    const n = try write(io, std.testing.allocator, buf[0..len], true, false);
    try std.testing.expectEqual(@as(usize, names.len), n);
}

test "ai_templates route golden declares both auth and permission" {
    for ([_]bool{ false, true }) |is_zent| {
        const route = bodyFor("route.zig", is_zent);
        try std.testing.expect(std.mem.indexOf(u8, route, ".meta = .{ .auth = .jwt, .permission = \"<module>:read\" }") != null);
        try std.testing.expect(std.mem.indexOf(u8, route, ".auth = .jwt") != null);
        try std.testing.expect(std.mem.indexOf(u8, route, ".permission =") != null);
    }
}
