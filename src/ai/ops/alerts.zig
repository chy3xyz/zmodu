//! Business alerting: run SQL rules periodically; any rule returning rows is a
//! violation that raises an alert (callback + optional transactional-outbox
//! writeback). Pair with `zmodu.ai.trigger` for scheduled checks.

const std = @import("std");
const SqlxBackend = @import("../../data.zig").SqlxBackend;
const SkillContext = @import("../skill.zig").SkillContext;
const OutboxPublisher = @import("../../messaging/OutboxPublisher.zig").OutboxPublisher;
const sqlx = @import("../../data.zig").sqlx;
const business = @import("business.zig");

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
    /// Column compared to the caller tenant. A tenant-scoped check requires
    /// every rule SQL to bind this column to its single `?` placeholder.
    tenant_column: []const u8 = "tenant_id",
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
        if (ctx.tenant_id) |tid| {
            if (tid <= 0) return error.TenantRequired;
        }
        var tenant_arg = [_]sqlx.Value{.{ .int = 0 }};
        var alerts: usize = 0;
        for (self.rules) |rule| {
            try business.requireReadOnlySelect(rule.sql, true);
            const args: []const sqlx.Value = if (ctx.tenant_id) |tid| blk: {
                if (!business.tenantSqlBindsColumn(rule.sql, self.tenant_column)) return error.TenantScopeRequired;
                tenant_arg[0] = .{ .int = tid };
                break :blk tenant_arg[0..];
            } else rule.args;
            // Release the cursor (and its pooled connection / MySQL result set)
            // before firing callbacks or inserting into the outbox table, so a
            // 1-connection pool never deadlocks and MySQL never reports
            // `Commands out of sync`.
            const matched = blk: {
                var cursor = try self.backend.client.queryCursorEx(rule.sql, args, .{});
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
                if (ctx.tenant_id) |tid| {
                    if (tid <= 0) return error.TenantRequired;
                    const insert = try ob.buildInsertForTenant(self.outbox_topic, message, tid);
                    _ = try self.backend.exec(insert.sql, &.{
                        .{ .string = insert.params.topic },
                        .{ .string = insert.params.payload },
                        .{ .int = tid },
                        .{ .int = @intCast(insert.params.max_retries) },
                        .{ .int = insert.params.created_at },
                        .{ .int = insert.params.updated_at },
                    });
                } else {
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

test "leftover batch27: alert outbox records the caller tenant" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec(@import("../test_fixtures.zig").outbox_table_sql, &.{});
    _ = try client.exec("CREATE TABLE orders (id INTEGER PRIMARY KEY, status TEXT, tenant_id INTEGER)", &.{});
    _ = try client.exec("INSERT INTO orders (status, tenant_id) VALUES ('failed', 7), ('failed', 8)", &.{});
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var outbox = OutboxPublisher.init(allocator, .{ .max_retries = 3 });
    const rules = [_]AlertRule{
        .{ .name = "failed orders", .sql = "SELECT id FROM orders WHERE status = 'failed' AND tenant_id = ?", .message_template = "orders in failed state" },
    };
    var alerts = BusinessAlert.init(allocator, &backend, &rules);
    alerts.outbox = &outbox;
    var ctx = SkillContext{ .allocator = allocator, .tenant_id = 7, .user_id = 9 };
    try std.testing.expectEqual(@as(usize, 1), try alerts.check(allocator, &ctx));
    const unscoped_rules = [_]AlertRule{
        .{ .name = "unscoped", .sql = "SELECT id FROM orders WHERE status = 'failed'", .message_template = "must not run" },
    };
    var unscoped = BusinessAlert.init(allocator, &backend, &unscoped_rules);
    try std.testing.expectError(error.TenantScopeRequired, unscoped.check(allocator, &ctx));
    var cursor = try client.queryCursorEx("SELECT tenant_id FROM event_outbox", &.{}, .{});
    defer cursor.deinit();
    const row = (try cursor.next()) orelse return error.NoOutboxRow;
    const tenant = row.get("tenant_id") orelse return error.MissingTenant;
    try std.testing.expect(tenant == .int);
    try std.testing.expectEqual(@as(i64, 7), tenant.int);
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
