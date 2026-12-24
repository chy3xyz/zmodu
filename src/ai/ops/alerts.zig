//! Business alerting: run SQL rules periodically; any rule returning rows is a
//! violation that raises an alert (callback + optional transactional-outbox
//! writeback). Pair with `zmodu.ai.trigger` for scheduled checks.

const std = @import("std");
const SqlxBackend = @import("../../data.zig").SqlxBackend;
const SkillContext = @import("../skill.zig").SkillContext;
const OutboxPublisher = @import("../../messaging/OutboxPublisher.zig").OutboxPublisher;
const sqlx = @import("../../data.zig").sqlx;

/// A rule whose SQL returns violation rows (e.g. failed orders, low stock).
pub const AlertRule = struct {
    name: []const u8,
    sql: []const u8,
    args: []const sqlx.Value = &.{},
    message_template: []const u8,
};

/// Optional callback fired for each violation (e.g. push to a channel).
pub const AlertFn = *const fn (
    allocator: std.mem.Allocator,
    ctx: *SkillContext,
    rule_name: []const u8,
    message: []const u8,
) anyerror!void;

pub const BusinessAlert = struct {
    allocator: std.mem.Allocator,
    backend: *SqlxBackend,
    rules: []const AlertRule,
    on_alert: ?AlertFn = null,
    outbox: ?*OutboxPublisher = null,
    outbox_topic: []const u8 = "ai.alert",

    pub fn init(
        allocator: std.mem.Allocator,
        backend: *SqlxBackend,
        rules: []const AlertRule,
    ) BusinessAlert {
        return .{ .allocator = allocator, .backend = backend, .rules = rules };
    }

    /// Run all rules; returns the number of alerts raised.
    pub fn check(self: *BusinessAlert, allocator: std.mem.Allocator, ctx: *SkillContext) !usize {
        var alerts: usize = 0;
        for (self.rules) |rule| {
            // Release the cursor (and its pooled connection / MySQL result set)
            // before firing callbacks or inserting into the outbox table, so a
            // 1-connection pool never deadlocks and MySQL never reports
            // `Commands out of sync`.
            const matched = blk: {
                var cursor = try self.backend.client.queryCursorEx(rule.sql, rule.args, .{});
                defer cursor.deinit();
                break :blk (try cursor.next()) != null;
            };
            if (!matched) continue;

            alerts += 1;
            const message = try allocator.print(
                "ALERT [{s}]: {s}",
                .{ rule.name, rule.message_template },
            );
            defer allocator.free(message);

            if (self.on_alert) |cb| try cb(allocator, ctx, rule.name, message);
            if (self.outbox) |ob| {
                const insert = try ob.buildInsert(self.outbox_topic, message);
                _ = try self.backend.exec(insert.sql, &.{
                    .{ .string = insert.params.topic },
                    .{ .string = insert.params.payload },
                    .{ .int = @intCast(insert.params.max_retries) },
                    .{ .int = insert.params.created_at },
                    .{ .int = insert.params.updated_at },
                });
            }
        }
        return alerts;
    }
};

test "BusinessAlert raises alerts for violation rows" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec(
        @import("../test_fixtures.zig").outbox_table_sql,
        &.{},
    );
    _ = try client.exec("CREATE TABLE orders (id INTEGER PRIMARY KEY, status TEXT)", &.{});
    _ = try client.exec("INSERT INTO orders (status) VALUES ('paid'), ('failed')", &.{});

    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var outbox = OutboxPublisher.init(allocator, .{ .max_retries = 3 });

    const rules = [_]AlertRule{
        .{ .name = "failed orders", .sql = "SELECT id FROM orders WHERE status = 'failed'", .message_template = "orders in failed state" },
    };
    var alerts = BusinessAlert.init(allocator, &backend, &rules);
    alerts.outbox = &outbox;
    var ctx = SkillContext{ .allocator = allocator };
    const n = try alerts.check(allocator, &ctx);
    try std.testing.expectEqual(@as(usize, 1), n);

    var cursor = try client.queryCursorEx("SELECT topic, payload FROM event_outbox", &.{}, .{});
    defer cursor.deinit();
    const row = (try cursor.next()) orelse return error.NoOutboxRow;
    try std.testing.expectEqualStrings("ai.alert", row.get("topic").?.string);
    try std.testing.expect(std.mem.indexOf(u8, row.get("payload").?.string, "failed orders") != null);
}

test "BusinessAlert releases cursor before outbox exec on single-connection client" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{
        .driver = .sqlite,
        .sqlite_path = ":memory:",
        .max_open_conns = 1,
    });
    defer client.deinit();
    try client.connect();
    _ = try client.exec(
        @import("../test_fixtures.zig").outbox_table_sql,
        &.{},
    );
    _ = try client.exec("CREATE TABLE jobs (id INTEGER PRIMARY KEY, stuck INTEGER)", &.{});
    _ = try client.exec("INSERT INTO jobs (stuck) VALUES (1)", &.{});

    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var outbox = OutboxPublisher.init(allocator, .{ .max_retries = 3 });
    const rules = [_]AlertRule{
        .{ .name = "stuck jobs", .sql = "SELECT id FROM jobs WHERE stuck = 1", .message_template = "stuck job found" },
    };
    var alerts = BusinessAlert.init(allocator, &backend, &rules);
    alerts.outbox = &outbox;
    var ctx = SkillContext{ .allocator = allocator };
    const n = try alerts.check(allocator, &ctx);
    try std.testing.expectEqual(@as(usize, 1), n);
}
