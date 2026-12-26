//! Refund flow with Saga-style compensation: validate → approve → execute the
//! refund as a transactional outbox command → notify; when notification (or
//! any downstream failure) fails, an automatic reverse command is emitted.
//! `compensate` is also available for app-initiated reversals.

const std = @import("std");
const SqlxBackend = @import("../../data.zig").SqlxBackend;
const SkillContext = @import("../skill.zig").SkillContext;
const OutboxPublisher = @import("../../messaging/OutboxPublisher.zig").OutboxPublisher;

pub const RefundStatus = enum { rejected, pending_approval, executed, compensated };

pub const ValidateFn = *const fn (
    allocator: std.mem.Allocator,
    ctx: *SkillContext,
    order_id: i64,
) anyerror!bool;

pub const ApproveFn = *const fn (
    allocator: std.mem.Allocator,
    ctx: *SkillContext,
    order_id: i64,
    amount: i64,
) anyerror!bool;

pub const RefundResult = struct {
    status: RefundStatus,
    order_id: i64,
    amount: i64,
};

pub const RefundFlow = struct {
    allocator: std.mem.Allocator,
    backend: *SqlxBackend,
    outbox: *OutboxPublisher,
    validate: ?ValidateFn = null,
    approve: ?ApproveFn = null,
    command_topic: []const u8 = "refund.execute",
    notify_topic: []const u8 = "refund.notify",
    compensation_topic: []const u8 = "refund.reverse",

    pub fn init(allocator: std.mem.Allocator, backend: *SqlxBackend, outbox: *OutboxPublisher) RefundFlow {
        return .{ .allocator = allocator, .backend = backend, .outbox = outbox };
    }

    /// validate → approve → execute(outbox command) → notify; notify failure
    /// auto-emits the compensation command (Saga-style).
    pub fn run(self: *RefundFlow, allocator: std.mem.Allocator, ctx: *SkillContext, order_id: i64, amount: i64) !RefundResult {
        if (amount < 0) return error.InvalidAmount;
        // Keep this on the call stack. A shared field lets another run
        // overwrite the tenant while a validate/approve callback yields.
        const scoped_tenant: ?i64 = if (ctx.tenant_id) |tid| blk: {
            if (tid <= 0) return error.TenantRequired;
            break :blk tid;
        } else null;
        if (self.validate) |v| {
            const ok = try v(allocator, ctx, order_id);
            if (!ok) return .{ .status = .rejected, .order_id = order_id, .amount = amount };
        }
        if (self.approve) |a| {
            const ok = try a(allocator, ctx, order_id, amount);
            if (!ok) return .{ .status = .pending_approval, .order_id = order_id, .amount = amount };
        }

        _ = try self.writeCommand(allocator, scoped_tenant, self.command_topic, order_id, amount);
        self.writeCommand(allocator, scoped_tenant, self.notify_topic, order_id, amount) catch |notify_err| {
            std.log.warn("[ai.refund] notify write failed ({s}); emitting compensation", .{@errorName(notify_err)});
            self.writeCommand(allocator, scoped_tenant, self.compensation_topic, order_id, amount) catch |comp_err| {
                std.log.warn("[ai.refund] compensation write failed: {s}", .{@errorName(comp_err)});
                return comp_err;
            };
            return .{ .status = .compensated, .order_id = order_id, .amount = amount };
        };
        return .{ .status = .executed, .order_id = order_id, .amount = amount };
    }

    /// App-initiated reversal (e.g. downstream settlement failed).
    /// Pass the original run's tenant; `null` writes an unscoped reverse row.
    pub fn compensate(self: *RefundFlow, allocator: std.mem.Allocator, tenant_id: ?i64, order_id: i64, amount: i64) !void {
        if (amount < 0) return error.InvalidAmount;
        if (tenant_id) |tid| {
            if (tid <= 0) return error.TenantRequired;
        }
        _ = try self.writeCommand(allocator, tenant_id, self.compensation_topic, order_id, amount);
    }

    fn writeCommand(self: *RefundFlow, allocator: std.mem.Allocator, tenant_id: ?i64, topic: []const u8, order_id: i64, amount: i64) !void {
        const payload = try allocator.print("{{\"order_id\":{d},\"amount\":{d}}}", .{ order_id, amount });
        defer allocator.free(payload);
        const max_retries = std.math.lossyCast(i64, self.outbox.config.max_retries);
        if (tenant_id) |tid| {
            const insert = try self.outbox.buildInsertForTenant(topic, payload, tid);
            _ = try self.backend.exec(insert.sql, &.{
                .{ .string = insert.params.topic },
                .{ .string = insert.params.payload },
                .{ .int = tid },
                .{ .int = max_retries },
                .{ .int = insert.params.created_at },
                .{ .int = insert.params.updated_at },
            });
            return;
        }
        const insert = try self.outbox.buildInsert(topic, payload);
        _ = try self.backend.exec(insert.sql, &.{
            .{ .string = insert.params.topic },
            .{ .string = insert.params.payload },
            .{ .int = max_retries },
            .{ .int = insert.params.created_at },
            .{ .int = insert.params.updated_at },
        });
    }
};

test "RefundFlow executes, notifies, and compensates on demand" {
    const allocator = std.testing.allocator;
    var client = @import("../../data.zig").sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec(
        @import("../test_fixtures.zig").outbox_table_sql,
        &.{},
    );
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var outbox = OutboxPublisher.init(allocator, .{ .max_retries = 3 });

    const T = struct {
        fn validate(_: std.mem.Allocator, _: *SkillContext, _: i64) anyerror!bool {
            return true;
        }
        fn approve(_: std.mem.Allocator, _: *SkillContext, _: i64, _: i64) anyerror!bool {
            return true;
        }
    };

    var flow = RefundFlow.init(allocator, &backend, &outbox);
    flow.validate = T.validate;
    flow.approve = T.approve;
    var ctx = SkillContext{ .allocator = allocator };

    const res = try flow.run(allocator, &ctx, 42, 9900);
    try std.testing.expectEqual(RefundStatus.executed, res.status);
    try flow.compensate(allocator, null, 42, 9900);

    var cursor = try client.queryCursorEx("SELECT topic, payload FROM event_outbox ORDER BY id", &.{}, .{});
    defer cursor.deinit();
    try std.testing.expectEqualStrings("refund.execute", (try cursor.next()).?.get("topic").?.string);
    try std.testing.expectEqualStrings("refund.notify", (try cursor.next()).?.get("topic").?.string);
    try std.testing.expectEqualStrings("refund.reverse", (try cursor.next()).?.get("topic").?.string);
}

test "RefundFlow writes the caller tenant onto outbox rows" {
    const allocator = std.testing.allocator;
    var client = @import("../../data.zig").sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec(@import("../test_fixtures.zig").outbox_table_sql, &.{});
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var outbox = OutboxPublisher.init(allocator, .{ .max_retries = 3 });
    var flow = RefundFlow.init(allocator, &backend, &outbox);
    var ctx = SkillContext{ .allocator = allocator, .tenant_id = 7 };
    const res = try flow.run(allocator, &ctx, 42, 9900);
    try std.testing.expectEqual(RefundStatus.executed, res.status);

    var cursor = try client.queryCursorEx("SELECT tenant_id FROM event_outbox ORDER BY id", &.{}, .{});
    defer cursor.deinit();
    const row = (try cursor.next()) orelse return error.MissingOutboxRow;
    try std.testing.expectEqual(@as(i64, 7), row.get("tenant_id").?.int);
}

test "RefundFlow compensate keeps the original run tenant" {
    const allocator = std.testing.allocator;
    var client = @import("../../data.zig").sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec(@import("../test_fixtures.zig").outbox_table_sql, &.{});
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var outbox = OutboxPublisher.init(allocator, .{ .max_retries = 3 });
    var flow = RefundFlow.init(allocator, &backend, &outbox);

    var ctx7 = SkillContext{ .allocator = allocator, .tenant_id = 7 };
    _ = try flow.run(allocator, &ctx7, 42, 9900);
    var ctx8 = SkillContext{ .allocator = allocator, .tenant_id = 8 };
    _ = try flow.run(allocator, &ctx8, 43, 100);
    try flow.compensate(allocator, 7, 42, 9900);

    var cursor = try client.queryCursorEx("SELECT tenant_id, payload FROM event_outbox WHERE topic = 'refund.reverse' ORDER BY id", &.{}, .{});
    defer cursor.deinit();
    const row = (try cursor.next()) orelse return error.MissingOutboxRow;
    try std.testing.expectEqual(@as(i64, 7), row.get("tenant_id").?.int);
}

test "RefundFlow rejects invalid orders and holds for approval" {
    const allocator = std.testing.allocator;
    var client = @import("../../data.zig").sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec(
        @import("../test_fixtures.zig").outbox_table_sql,
        &.{},
    );
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var outbox = OutboxPublisher.init(allocator, .{ .max_retries = 3 });
    var ctx = SkillContext{ .allocator = allocator };

    const T = struct {
        fn validateNever(_: std.mem.Allocator, _: *SkillContext, _: i64) anyerror!bool {
            return false;
        }
        fn approveNever(_: std.mem.Allocator, _: *SkillContext, _: i64, _: i64) anyerror!bool {
            return false;
        }
    };

    var flow = RefundFlow.init(allocator, &backend, &outbox);
    flow.validate = T.validateNever;
    const rejected = try flow.run(allocator, &ctx, 1, 100);
    try std.testing.expectEqual(RefundStatus.rejected, rejected.status);

    flow.validate = null;
    flow.approve = T.approveNever;
    const held = try flow.run(allocator, &ctx, 1, 100);
    try std.testing.expectEqual(RefundStatus.pending_approval, held.status);
}

test "RefundFlow propagates error when compensation write fails" {
    const allocator = std.testing.allocator;
    var client = @import("../../data.zig").sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec(
        @import("../test_fixtures.zig").outbox_table_sql,
        &.{},
    );
    _ = try client.exec(
        "CREATE TRIGGER block_notify_and_reverse BEFORE INSERT ON event_outbox WHEN NEW.topic IN ('refund.notify', 'refund.reverse') BEGIN SELECT RAISE(ABORT, 'simulated failure'); END",
        &.{},
    );
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var outbox = OutboxPublisher.init(allocator, .{ .max_retries = 3 });
    var flow = RefundFlow.init(allocator, &backend, &outbox);
    var ctx = SkillContext{ .allocator = allocator };

    var failed = false;
    _ = flow.run(allocator, &ctx, 42, 500) catch {
        failed = true;
    };
    try std.testing.expect(failed);
}

test "RefundFlow compensates when notify fails and reverse succeeds" {
    const allocator = std.testing.allocator;
    var client = @import("../../data.zig").sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec(
        @import("../test_fixtures.zig").outbox_table_sql,
        &.{},
    );
    _ = try client.exec(
        "CREATE TRIGGER block_notify BEFORE INSERT ON event_outbox WHEN NEW.topic = 'refund.notify' BEGIN SELECT RAISE(ABORT, 'notify failed'); END",
        &.{},
    );
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var outbox = OutboxPublisher.init(allocator, .{ .max_retries = 3 });
    var flow = RefundFlow.init(allocator, &backend, &outbox);
    var ctx = SkillContext{ .allocator = allocator };

    const res = try flow.run(allocator, &ctx, 42, 500);
    try std.testing.expectEqual(RefundStatus.compensated, res.status);

    var cursor = try client.queryCursorEx("SELECT topic FROM event_outbox ORDER BY id", &.{}, .{});
    defer cursor.deinit();
    try std.testing.expectEqualStrings("refund.execute", (try cursor.next()).?.get("topic").?.string);
    try std.testing.expectEqualStrings("refund.reverse", (try cursor.next()).?.get("topic").?.string);
    try std.testing.expect((try cursor.next()) == null);
}

test "RefundFlow rejects negative refund amounts" {
    const allocator = std.testing.allocator;
    var client = @import("../../data.zig").sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec(
        @import("../test_fixtures.zig").outbox_table_sql,
        &.{},
    );
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var outbox = OutboxPublisher.init(allocator, .{ .max_retries = 3 });
    var flow = RefundFlow.init(allocator, &backend, &outbox);
    var ctx = SkillContext{ .allocator = allocator };

    try std.testing.expectError(error.InvalidAmount, flow.run(allocator, &ctx, 42, -100));
    try std.testing.expectError(error.InvalidAmount, flow.compensate(allocator, null, 42, -100));

    var cursor = try client.queryCursorEx("SELECT topic FROM event_outbox", &.{}, .{});
    defer cursor.deinit();
    try std.testing.expect((try cursor.next()) == null);
}

test "RefundFlow snapshots tenant before yielding to a callback" {
    const allocator = std.testing.allocator;
    var client = @import("../../data.zig").sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec(@import("../test_fixtures.zig").outbox_table_sql, &.{});
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var outbox = OutboxPublisher.init(allocator, .{ .max_retries = 3 });
    var flow = RefundFlow.init(allocator, &backend, &outbox);

    const Nested = struct {
        var target: ?*RefundFlow = null;
        var depth: usize = 0;

        fn validate(a: std.mem.Allocator, _: *SkillContext, order_id: i64) anyerror!bool {
            if (depth != 0) return true;
            depth += 1;
            defer depth = 0;
            var inner_ctx = SkillContext{ .allocator = a, .tenant_id = 2 };
            const inner = try target.?.run(a, &inner_ctx, order_id + 1, 200);
            try std.testing.expectEqual(RefundStatus.executed, inner.status);
            return true;
        }
    };
    Nested.target = &flow;
    flow.validate = Nested.validate;
    var outer_ctx = SkillContext{ .allocator = allocator, .tenant_id = 1 };
    const outer = try flow.run(allocator, &outer_ctx, 42, 100);
    try std.testing.expectEqual(RefundStatus.executed, outer.status);

    var cursor = try client.queryCursorEx("SELECT tenant_id FROM event_outbox ORDER BY id", &.{}, .{});
    defer cursor.deinit();
    var tenant1_rows: usize = 0;
    var tenant2_rows: usize = 0;
    while (try cursor.next()) |row| {
        const tid = row.get("tenant_id").?.int;
        if (tid == 1) tenant1_rows += 1 else if (tid == 2) tenant2_rows += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), tenant1_rows);
    try std.testing.expectEqual(@as(usize, 2), tenant2_rows);
}
