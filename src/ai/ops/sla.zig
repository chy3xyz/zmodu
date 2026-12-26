//! SLA / 时效管理: track deadlines on business items (tickets, approvals,
//! refunds) and fire escalating reminders — a warning before the deadline and
//! a breach event after it passes. `check()` is meant to run on a cron cadence
//! (`zmodu.ai.trigger.registerCron`); violations go to a callback (e.g. push
//! into `ai.notify`) and the outbox (`ai.sla`) for audit/automation.

const std = @import("std");
const SqlxBackend = @import("../../data.zig").SqlxBackend;
const SkillContext = @import("../skill.zig").SkillContext;
const OutboxPublisher = @import("../../messaging/OutboxPublisher.zig").OutboxPublisher;
const skill = @import("../skill.zig");
const Time = @import("../../core/Time.zig");

pub const SlaLevel = enum { warn, breach };

pub const SlaItem = struct {
    /// Stable business identifier (ticket id / approval run id / ...).
    id: []const u8,
    /// Item category, e.g. "ticket", "approval", "refund".
    kind: []const u8,
    subject: []const u8,
    /// Monotonic deadline in seconds (`Time.monotonicNowSeconds()` + budget).
    deadline_s: i64,
    priority: u8 = 3,
    /// Owning tenant. A tenant-scoped check only fires items with this exact
    /// tenant; items without one are not visible to that context.
    tenant_id: ?i64 = null,
};

/// Fired for each violated item (warn or breach).
pub const SlaFn = *const fn (
    userdata: *anyopaque,
    allocator: std.mem.Allocator,
    ctx: *SkillContext,
    item: SlaItem,
    level: SlaLevel,
    remaining_s: i64,
) anyerror!void;

pub const SlaTracker = struct {
    allocator: std.mem.Allocator,
    backend: *SqlxBackend,
    items: []const SlaItem = &.{},
    /// Seconds before the deadline that triggers the warning level.
    warn_before_s: i64 = 3600,
    userdata: *anyopaque = undefined,
    on_sla: ?SlaFn = null,
    outbox: ?*OutboxPublisher = null,
    outbox_topic: []const u8 = "ai.sla",

    pub fn init(allocator: std.mem.Allocator, backend: *SqlxBackend) SlaTracker {
        return .{ .allocator = allocator, .backend = backend };
    }

    /// Evaluate every item against the clock. Returns the number of fired
    /// events (warn + breach). Items are never modified; the app updates its
    /// own store and re-supplies the list next tick.
    pub fn check(self: *SlaTracker, allocator: std.mem.Allocator, ctx: *SkillContext) !usize {
        if (ctx.tenant_id) |tid| {
            if (tid <= 0) return error.TenantRequired;
        }
        const now = Time.monotonicNowSeconds();
        var fired: usize = 0;
        for (self.items) |item| {
            if (ctx.tenant_id) |tid| {
                if (item.tenant_id == null or item.tenant_id.? != tid) continue;
            }
            const remaining_s = item.deadline_s -| now;
            const level: SlaLevel = if (remaining_s < 0) .breach else if (remaining_s <= self.warn_before_s) .warn else continue;
            fired += 1;

            if (self.on_sla) |cb| try cb(self.userdata, allocator, ctx, item, level, remaining_s);
            if (self.outbox) |ob| {
                // Encoder-escaped: id/kind/subject are app-supplied, and a quote
                // in any of them used to make the SLA event unparseable.
                const payload = try skill.encodeJsonObject(allocator, &.{
                    .{ .key = "id", .value = .{ .string = item.id } },
                    .{ .key = "kind", .value = .{ .string = item.kind } },
                    .{ .key = "subject", .value = .{ .string = item.subject } },
                    .{ .key = "level", .value = .{ .string = @tagName(level) } },
                    .{ .key = "remaining_s", .value = .{ .integer = remaining_s } },
                    .{ .key = "priority", .value = .{ .integer = item.priority } },
                });
                defer allocator.free(payload);
                if (ctx.tenant_id) |tid| {
                    if (tid <= 0) return error.TenantRequired;
                    const insert = try ob.buildInsertForTenant(self.outbox_topic, payload, tid);
                    _ = try self.backend.exec(insert.sql, &.{
                        .{ .string = insert.params.topic },
                        .{ .string = insert.params.payload },
                        .{ .int = tid },
                        .{ .int = @intCast(insert.params.max_retries) },
                        .{ .int = insert.params.created_at },
                        .{ .int = insert.params.updated_at },
                    });
                } else {
                    const insert = try ob.buildInsert(self.outbox_topic, payload);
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
        return fired;
    }
};

test "SlaTracker fires warn before deadline and breach after" {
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

    const State = struct {
        var levels: [2]SlaLevel = undefined;
        var n: usize = 0;
    };
    const Handler = struct {
        fn call(_: *anyopaque, _: std.mem.Allocator, _: *SkillContext, item: SlaItem, level: SlaLevel, _: i64) anyerror!void {
            State.levels[State.n] = level;
            State.n += 1;
            _ = item;
        }
    };
    var dummy: u8 = 0;

    const now = Time.monotonicNowSeconds();
    const items = [_]SlaItem{
        .{ .id = "t-1", .kind = "ticket", .subject = "urgent refund", .deadline_s = now + 1800 }, // within 1h warn window
        .{ .id = "a-1", .kind = "approval", .subject = "large order", .deadline_s = now - 120 }, // breached
        .{ .id = "t-2", .kind = "ticket", .subject = "normal", .deadline_s = now + 86400 }, // healthy
    };

    var tracker = SlaTracker.init(allocator, &backend);
    tracker.items = &items;
    tracker.warn_before_s = 3600;
    tracker.userdata = &dummy;
    tracker.on_sla = Handler.call;
    tracker.outbox = &outbox;

    var ctx = SkillContext{ .allocator = allocator };
    const fired = try tracker.check(allocator, &ctx);
    try std.testing.expectEqual(@as(usize, 2), fired);
    try std.testing.expectEqual(SlaLevel.warn, State.levels[0]);
    try std.testing.expectEqual(SlaLevel.breach, State.levels[1]);

    var cursor = try client.queryCursorEx("SELECT topic, payload FROM event_outbox", &.{}, .{});
    defer cursor.deinit();
    const row = (try cursor.next()).?;
    try std.testing.expectEqualStrings("ai.sla", row.get("topic").?.string);
    try std.testing.expect(std.mem.indexOf(u8, row.get("payload").?.string, "warn") != null);
}

test "SlaTracker outbox payload escapes quotes in the item text" {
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

    const now = Time.monotonicNowSeconds();
    const items = [_]SlaItem{
        .{
            .id = "t\"1\"",
            .kind = "ticket",
            .subject = "refund for order \"A\\B\"",
            .deadline_s = now + 600,
            .priority = 1,
        },
    };
    var tracker = SlaTracker.init(allocator, &backend);
    tracker.items = &items;
    tracker.warn_before_s = 3600;
    tracker.outbox = &outbox;

    var ctx = SkillContext{ .allocator = allocator };
    try std.testing.expectEqual(@as(usize, 1), try tracker.check(allocator, &ctx));

    var cursor = try client.queryCursorEx("SELECT payload FROM event_outbox", &.{}, .{});
    defer cursor.deinit();
    const row = (try cursor.next()).?;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, row.get("payload").?.string, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings(items[0].id, obj.get("id").?.string);
    try std.testing.expectEqualStrings(items[0].subject, obj.get("subject").?.string);
    try std.testing.expectEqualStrings("warn", obj.get("level").?.string);
    try std.testing.expectEqual(@as(i64, 1), obj.get("priority").?.integer);
}

test "SlaTracker handles extreme minInt deadline without signed overflow" {
    const allocator = std.testing.allocator;
    var client = @import("../../data.zig").sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };

    const items = [_]SlaItem{
        .{ .id = "old", .kind = "ticket", .subject = "ancient", .deadline_s = std.math.minInt(i64) },
    };
    var tracker = SlaTracker.init(allocator, &backend);
    tracker.items = &items;
    var ctx = SkillContext{ .allocator = allocator };
    try std.testing.expectEqual(@as(usize, 1), try tracker.check(allocator, &ctx));
}

test "leftover batch30: sla outbox records the caller tenant" {
    const allocator = std.testing.allocator;
    var client = @import("../../data.zig").sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec(@import("../test_fixtures.zig").outbox_table_sql, &.{});
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var outbox = OutboxPublisher.init(allocator, .{ .max_retries = 3 });
    const now = Time.monotonicNowSeconds();
    const items = [_]SlaItem{
        .{ .id = "t-1", .kind = "ticket", .subject = "urgent", .deadline_s = now - 1, .tenant_id = 7 },
        .{ .id = "t-2", .kind = "ticket", .subject = "other tenant", .deadline_s = now - 1, .tenant_id = 8 },
        .{ .id = "t-3", .kind = "ticket", .subject = "unowned", .deadline_s = now - 1 },
    };
    var tracker = SlaTracker.init(allocator, &backend);
    tracker.items = &items;
    tracker.outbox = &outbox;
    var ctx = SkillContext{ .allocator = allocator, .tenant_id = 7, .user_id = 9 };
    try std.testing.expectEqual(@as(usize, 1), try tracker.check(allocator, &ctx));
    var cursor = try client.queryCursorEx("SELECT tenant_id FROM event_outbox", &.{}, .{});
    defer cursor.deinit();
    const row = (try cursor.next()) orelse return error.NoOutboxRow;
    const tenant = row.get("tenant_id") orelse return error.MissingTenant;
    try std.testing.expectEqual(@as(i64, 7), tenant.int);
}
