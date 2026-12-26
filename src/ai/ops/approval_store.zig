//! Persistent human approval queue: the same interface as the in-memory
//! `ApprovalQueue` but backed by a SQL table, so escalated runs survive
//! restarts and can be audited. Drop into the `ApprovalApi` module or drive
//! it directly; the escalation hook `queuedEscalationPersistent` mirrors the
//! memory version.

const std = @import("std");
const Time = @import("../../core/Time.zig");
const SqlxBackend = @import("../../data.zig").SqlxBackend;
const sqlx = @import("../../data.zig").sqlx;
const SkillContext = @import("../skill.zig").SkillContext;
const approval_api = @import("approval_api.zig");

pub const PendingApproval = approval_api.PendingApproval;

pub const PersistentApprovalQueue = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    backend: *SqlxBackend,
    /// Table name — an *identifier*, interpolated into every statement below.
    /// Values are bound with `?`, identifiers cannot be, so each entry point
    /// runs it through `sqlx.validateIdentifier` first.
    table: []const u8 = "approval_queue",

    pub fn init(allocator: std.mem.Allocator, backend: *SqlxBackend) Self {
        return .{ .allocator = allocator, .backend = backend };
    }

    /// Create the queue table (idempotent). Call once at startup.
    pub fn migrate(self: *Self) !void {
        try sqlx.validateIdentifier(self.table);
        const sql = try createTableSql(self.allocator, self.backend.dialect(), self.table);
        defer self.allocator.free(sql);
        _ = try self.backend.exec(sql, &.{});
    }

    pub fn push(self: *Self, item: PendingApproval) !void {
        try sqlx.validateIdentifier(self.table);
        // Wall clock: a pending row outlives the process, and "waiting since
        // 3h after boot" is not an answer an operator can act on.
        const now = Time.wallClockSeconds(self.backend.client.io);
        if (item.tenant_id) |tid| {
            const sql = try self.allocator.print(
                "INSERT INTO {s} (run_id, subject, amount, note, step_name, tenant_id, status, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, 0, ?, ?)",
                .{self.table},
            );
            defer self.allocator.free(sql);
            _ = try self.backend.exec(sql, &.{
                .{ .string = item.run_id },
                .{ .string = item.subject },
                .{ .int = item.amount },
                .{ .string = item.note },
                .{ .string = item.step_name },
                .{ .int = tid },
                .{ .int = now },
                .{ .int = now },
            });
        } else {
            const sql = try self.allocator.print(
                "INSERT INTO {s} (run_id, subject, amount, note, step_name, status, created_at, updated_at) VALUES (?, ?, ?, ?, ?, 0, ?, ?)",
                .{self.table},
            );
            defer self.allocator.free(sql);
            _ = try self.backend.exec(sql, &.{
                .{ .string = item.run_id },
                .{ .string = item.subject },
                .{ .int = item.amount },
                .{ .string = item.note },
                .{ .string = item.step_name },
                .{ .int = now },
                .{ .int = now },
            });
        }
    }

    /// Copy all pending rows into `out` (caller-allocated slices; caller owns
    /// the strings and must free them). Rows are ordered oldest first.
    pub fn listPending(self: *Self, allocator: std.mem.Allocator, out: *std.ArrayList(PendingApproval), tenant_id: ?i64) !void {
        try sqlx.validateIdentifier(self.table);
        const sql = if (tenant_id) |tid| try self.allocator.print(
            "SELECT run_id, subject, amount, note, step_name, tenant_id FROM {s} WHERE status = 0 AND tenant_id = {d} ORDER BY id ASC",
            .{ self.table, tid },
        ) else try self.allocator.print(
            "SELECT run_id, subject, amount, note, step_name, tenant_id FROM {s} WHERE status = 0 ORDER BY id ASC",
            .{self.table},
        );
        defer self.allocator.free(sql);
        var cursor = try self.backend.client.queryCursorEx(sql, &.{}, .{});
        defer cursor.deinit();
        while (try cursor.next()) |row| {
            try approval_api.appendPending(allocator, out, rowToItem(row));
        }
    }

    /// One row as a `PendingApproval`. The slices borrow the row (and its
    /// arena): `appendPending` copies them before `cursor.next()` moves on.
    fn rowToItem(row: *sqlx.Row) PendingApproval {
        return .{
            .run_id = row.get("run_id").?.string,
            .subject = row.get("subject").?.string,
            .amount = row.get("amount").?.int,
            .note = row.get("note").?.string,
            .step_name = row.get("step_name").?.string,
            .tenant_id = if (row.get("tenant_id")) |t| switch (t) {
                .int => |v| v,
                else => null,
            } else null,
        };
    }

    /// Mark the first pending row with `run_id` resolved. Returns true when
    /// exactly that row was updated (never every duplicate pending row).
    pub fn resolve(self: *Self, run_id: []const u8, tenant_id: ?i64) !bool {
        try sqlx.validateIdentifier(self.table);
        const now = Time.wallClockSeconds(self.backend.client.io);
        const select_sql = if (tenant_id) |tid| try self.allocator.print(
            "SELECT id FROM {s} WHERE run_id = ? AND tenant_id = {d} AND status = 0 ORDER BY id ASC LIMIT 1",
            .{ self.table, tid },
        ) else try self.allocator.print(
            "SELECT id FROM {s} WHERE run_id = ? AND status = 0 ORDER BY id ASC LIMIT 1",
            .{self.table},
        );
        defer self.allocator.free(select_sql);
        const row_id: i64 = blk: {
            var cursor = try self.backend.client.queryCursorEx(select_sql, &.{.{ .string = run_id }}, .{});
            defer cursor.deinit();
            const row = (try cursor.next()) orelse return false;
            break :blk row.get("id").?.int;
        };
        const update_sql = try self.allocator.print(
            "UPDATE {s} SET status = 1, updated_at = ? WHERE id = ? AND status = 0",
            .{self.table},
        );
        defer self.allocator.free(update_sql);
        const result = try self.backend.exec(update_sql, &.{ .{ .int = now }, .{ .int = row_id } });
        return result.rows_affected == 1;
    }

    pub fn count(self: *Self, tenant_id: ?i64) !usize {
        try sqlx.validateIdentifier(self.table);
        const sql = if (tenant_id) |tid| try self.allocator.print(
            "SELECT COUNT(*) AS n FROM {s} WHERE status = 0 AND tenant_id = {d}",
            .{ self.table, tid },
        ) else try self.allocator.print("SELECT COUNT(*) AS n FROM {s} WHERE status = 0", .{self.table});
        defer self.allocator.free(sql);
        var cursor = try self.backend.client.queryCursorEx(sql, &.{}, .{});
        defer cursor.deinit();
        const row = (try cursor.next()) orelse return 0;
        const val = row.get("n") orelse return 0;
        return switch (val) {
            .int => |i| if (i > 0) @intCast(i) else 0,
            .string => |s| std.fmt.parseInt(usize, s, 10) catch 0,
            else => 0,
        };
    }
};

/// `CREATE TABLE` for the approval queue, in the connection's dialect.
/// `INTEGER PRIMARY KEY AUTOINCREMENT` is SQLite's spelling and is rejected by
/// PostgreSQL and MySQL — with it, `migrate()` failed on those servers and the
/// first `push()` reported `relation "approval_queue" does not exist`.
fn createTableSql(allocator: std.mem.Allocator, driver: sqlx.Driver, table: []const u8) ![]u8 {
    return switch (driver) {
        .sqlite => allocator.print(
            "CREATE TABLE IF NOT EXISTS {s} (id INTEGER PRIMARY KEY AUTOINCREMENT, run_id TEXT NOT NULL, subject TEXT NOT NULL, amount INTEGER NOT NULL, note TEXT NOT NULL DEFAULT '', step_name TEXT NOT NULL, tenant_id INTEGER, status INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL)",
            .{table},
        ),
        .postgres => allocator.print(
            "CREATE TABLE IF NOT EXISTS {s} (id BIGSERIAL PRIMARY KEY, run_id TEXT NOT NULL, subject TEXT NOT NULL, amount BIGINT NOT NULL, note TEXT NOT NULL DEFAULT '', step_name TEXT NOT NULL, tenant_id BIGINT, status INTEGER NOT NULL DEFAULT 0, created_at BIGINT NOT NULL, updated_at BIGINT NOT NULL)",
            .{table},
        ),
        .mysql => allocator.print(
            "CREATE TABLE IF NOT EXISTS {s} (id BIGINT AUTO_INCREMENT PRIMARY KEY, run_id VARCHAR(255) NOT NULL, subject VARCHAR(255) NOT NULL, amount BIGINT NOT NULL, note VARCHAR(1024) NOT NULL DEFAULT '', step_name VARCHAR(255) NOT NULL, tenant_id BIGINT NULL, status INT NOT NULL DEFAULT 0, created_at BIGINT NOT NULL, updated_at BIGINT NOT NULL)",
            .{table},
        ),
    };
}

/// Hook for `ApprovalFlow.on_escalated` backed by the persistent queue
/// (userdata must be `*PersistentApprovalQueue`).
pub fn queuedEscalationPersistent(
    userdata: *anyopaque,
    _: std.mem.Allocator,
    ctx: *SkillContext,
    subject: []const u8,
    amount: i64,
    step_name: []const u8,
    note: []const u8,
) anyerror!void {
    const queue: *PersistentApprovalQueue = @ptrCast(@alignCast(userdata));
    const run_id = try approval_api.newApprovalId(queue.allocator, queue.backend.client.io);
    defer queue.allocator.free(run_id);
    try queue.push(.{
        .run_id = run_id,
        .subject = subject,
        .amount = amount,
        .note = note,
        .step_name = step_name,
        .tenant_id = ctx.tenant_id,
    });
}

// The rows live in an in-memory SQLite table created and filled with the test
// allocator before the scan; the failing allocator covers only the copies
// `listPending` makes (and the growth of `out`), so the induced failures never
// reach the driver.
test "PersistentApprovalQueue emits each dialect's CREATE TABLE" {
    const allocator = std.testing.allocator;

    const pg = try createTableSql(allocator, .postgres, "approval_queue");
    defer allocator.free(pg);
    try std.testing.expect(std.mem.indexOf(u8, pg, "BIGSERIAL PRIMARY KEY") != null);
    try std.testing.expect(std.mem.indexOf(u8, pg, "AUTOINCREMENT") == null);
    try std.testing.expect(std.mem.indexOf(u8, pg, "AUTO_INCREMENT") == null);

    const my = try createTableSql(allocator, .mysql, "approval_queue");
    defer allocator.free(my);
    try std.testing.expect(std.mem.indexOf(u8, my, "AUTO_INCREMENT PRIMARY KEY") != null);
    try std.testing.expect(std.mem.indexOf(u8, my, "AUTOINCREMENT") == null);

    const lite = try createTableSql(allocator, .sqlite, "approval_queue");
    defer allocator.free(lite);
    try std.testing.expect(std.mem.indexOf(u8, lite, "INTEGER PRIMARY KEY AUTOINCREMENT") != null);

    const columns = [_][]const u8{ "run_id", "subject", "amount", "note", "step_name", "tenant_id", "status", "created_at", "updated_at" };
    for ([_][]const u8{ pg, my, lite }) |sql| {
        for (columns) |column| {
            try std.testing.expect(std.mem.indexOf(u8, sql, column) != null);
        }
    }
}

test "PersistentApprovalQueue.listPending hands back its rows at every allocation point (OOM scan)" {
    const allocator = std.testing.allocator;
    var client = @import("../../data.zig").sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };

    var queue = PersistentApprovalQueue.init(allocator, &backend);
    try queue.migrate();
    try queue.push(.{ .run_id = "ap-1", .subject = "order \"9\"", .amount = 50000, .note = "needs \\ CFO", .step_name = "finance" });
    try queue.push(.{ .run_id = "ap-2", .subject = "order-10", .amount = 200, .note = "", .step_name = "ops manager", .tenant_id = 7 });

    const Scan = struct {
        fn run(a: std.mem.Allocator, q: *PersistentApprovalQueue) !void {
            var out = std.ArrayList(PendingApproval).empty;
            defer {
                for (out.items) |item| {
                    a.free(item.run_id);
                    a.free(item.subject);
                    a.free(item.note);
                    a.free(item.step_name);
                }
                out.deinit(a);
            }
            try q.listPending(a, &out, null);
            try std.testing.expectEqual(@as(usize, 2), out.items.len);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{&queue});
}

test "PersistentApprovalQueue push, list and resolve across queries" {
    const allocator = std.testing.allocator;
    var client = @import("../../data.zig").sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };

    var queue = PersistentApprovalQueue.init(allocator, &backend);
    try queue.migrate();
    try queue.push(.{
        .run_id = "ap-1",
        .subject = "order-9",
        .amount = 50000,
        .note = "needs CFO",
        .step_name = "finance",
    });
    try queue.push(.{
        .run_id = "ap-2",
        .subject = "order-10",
        .amount = 200,
        .note = "",
        .step_name = "ops manager",
    });

    try std.testing.expectEqual(@as(usize, 2), try queue.count(null));
    var items = std.ArrayList(PendingApproval).empty;
    defer {
        for (items.items) |it| {
            allocator.free(it.run_id);
            allocator.free(it.subject);
            allocator.free(it.note);
            allocator.free(it.step_name);
        }
        items.deinit(allocator);
    }
    try queue.listPending(allocator, &items, null);
    try std.testing.expectEqual(@as(usize, 2), items.items.len);
    try std.testing.expectEqualStrings("ap-1", items.items[0].run_id);
    try std.testing.expectEqualStrings("finance", items.items[0].step_name);

    try std.testing.expect(try queue.resolve("ap-1", null));
    try std.testing.expectEqual(@as(usize, 1), try queue.count(null));
    try std.testing.expect(!try queue.resolve("ap-1", null));
}

test "PersistentApprovalQueue rejects a table name that is not a plain identifier" {
    const allocator = std.testing.allocator;
    var client = @import("../../data.zig").sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };

    var queue = PersistentApprovalQueue.init(allocator, &backend);
    // The approval queue is what a human signs off against, so the statement
    // text must not be caller-influenceable: `table` is interpolated, never
    // bound, and is therefore validated on every entry point.
    queue.table = "approval_queue; DROP TABLE users";
    try std.testing.expectError(error.InvalidSqlIdentifier, queue.migrate());
    try std.testing.expectError(error.InvalidSqlIdentifier, queue.push(.{
        .run_id = "ap-x",
        .subject = "s",
        .amount = 1,
        .note = "",
        .step_name = "n",
    }));
    var items = std.ArrayList(PendingApproval).empty;
    defer items.deinit(allocator);
    try std.testing.expectError(error.InvalidSqlIdentifier, queue.listPending(allocator, &items, null));
    try std.testing.expectError(error.InvalidSqlIdentifier, queue.count(null));
    try std.testing.expectError(error.InvalidSqlIdentifier, queue.resolve("ap-x", null));
}

test "PersistentApprovalQueue.resolve updates only one duplicate run_id row" {
    const allocator = std.testing.allocator;
    var client = @import("../../data.zig").sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var queue = PersistentApprovalQueue.init(allocator, &backend);
    try queue.migrate();
    try queue.push(.{ .run_id = "dup", .subject = "order-1", .amount = 1, .note = "first", .step_name = "finance", .tenant_id = 7 });
    try queue.push(.{ .run_id = "dup", .subject = "order-1", .amount = 2, .note = "second", .step_name = "finance", .tenant_id = 7 });
    try std.testing.expectEqual(@as(usize, 2), try queue.count(7));
    try std.testing.expect(try queue.resolve("dup", 7));
    try std.testing.expectEqual(@as(usize, 1), try queue.count(7));
    var cursor = try client.queryCursorEx("SELECT note FROM approval_queue WHERE status = 0", &.{}, .{});
    defer cursor.deinit();
    try std.testing.expectEqualStrings("second", (try cursor.next()).?.get("note").?.string);
    try std.testing.expect(try queue.resolve("dup", 7));
    try std.testing.expectEqual(@as(usize, 0), try queue.count(7));
}

test "queuedEscalationPersistent mints a fresh id per escalation" {
    const allocator = std.testing.allocator;
    var client = @import("../../data.zig").sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var queue = PersistentApprovalQueue.init(allocator, &backend);
    try queue.migrate();
    var ctx = SkillContext{ .allocator = allocator, .tenant_id = 7 };
    try queuedEscalationPersistent(&queue, allocator, &ctx, "order-1", 100, "finance", "first");
    try queuedEscalationPersistent(&queue, allocator, &ctx, "order-1", 200, "finance", "second");
    try std.testing.expectEqual(@as(usize, 2), try queue.count(7));
    var items = std.ArrayList(PendingApproval).empty;
    defer {
        for (items.items) |item| {
            allocator.free(item.run_id);
            allocator.free(item.subject);
            allocator.free(item.note);
            allocator.free(item.step_name);
        }
        items.deinit(allocator);
    }
    try queue.listPending(allocator, &items, 7);
    try std.testing.expectEqual(@as(usize, 2), items.items.len);
    try std.testing.expectEqualStrings("order-1", items.items[0].subject);
    try std.testing.expect(!std.mem.eql(u8, items.items[0].run_id, items.items[1].run_id));
    try std.testing.expect(try queue.resolve(items.items[0].run_id, 7));
    try std.testing.expectEqual(@as(usize, 1), try queue.count(7));
}
