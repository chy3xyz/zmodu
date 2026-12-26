//! Ticket triage: load customer/order context, classify the ticket, draft a
//! reply, run an approval/send gate, and write the outcome to the outbox.
//!
//! Classification and drafting are callbacks (wire them to an LLM or rules);
//! the send gate is where a human-in-the-loop approval lives.

const std = @import("std");
const SqlxBackend = @import("../../data.zig").SqlxBackend;
const SkillContext = @import("../skill.zig").SkillContext;
const OutboxPublisher = @import("../../messaging/OutboxPublisher.zig").OutboxPublisher;
const reporter = @import("../reporter.zig");
const skill = @import("../skill.zig");
const business = @import("business.zig");
const sqlx = @import("../../data.zig").sqlx;

pub const ClassifyFn = *const fn (
    allocator: std.mem.Allocator,
    ctx: *SkillContext,
    ticket_text: []const u8,
    category: *[]const u8,
) anyerror!void;

pub const DraftFn = *const fn (
    allocator: std.mem.Allocator,
    ctx: *SkillContext,
    ticket_text: []const u8,
    category: []const u8,
    context_block: []const u8,
    draft: *[]const u8,
) anyerror!void;

/// Approval/send gate: the app decides whether to send, hold for a human, or
/// reject. Set `out.sent`.
pub const SendFn = *const fn (
    allocator: std.mem.Allocator,
    ctx: *SkillContext,
    category: []const u8,
    draft: []const u8,
    out: *TicketOutcome,
) anyerror!void;

pub const TicketOutcome = struct {
    category: []const u8,
    context: []const u8,
    draft: []const u8,
    sent: bool = false,

    pub fn deinit(self: *TicketOutcome, allocator: std.mem.Allocator) void {
        allocator.free(self.category);
        allocator.free(self.context);
        allocator.free(self.draft);
        self.* = undefined;
    }
};

pub const TicketFlow = struct {
    allocator: std.mem.Allocator,
    backend: *SqlxBackend,
    context_queries: []const reporter.ReportQuery = &.{},
    classify: ?ClassifyFn = null,
    draft: ?DraftFn = null,
    on_send: ?SendFn = null,
    outbox: ?*OutboxPublisher = null,
    outbox_topic: []const u8 = "ai.ticket",
    /// Column compared in tenant-scoped context SQL. Default `tenant_id`.
    tenant_column: []const u8 = "tenant_id",

    pub fn init(allocator: std.mem.Allocator, backend: *SqlxBackend) TicketFlow {
        return .{ .allocator = allocator, .backend = backend };
    }

    /// Triage one ticket: context → classify → draft → send gate → outbox.
    pub fn handle(self: *TicketFlow, allocator: std.mem.Allocator, ctx: *SkillContext, ticket_text: []const u8) !TicketOutcome {
        var out = TicketOutcome{
            .category = "",
            .context = "",
            .draft = "",
        };
        errdefer out.deinit(allocator);

        if (self.context_queries.len > 0) {
            for (self.context_queries) |q| {
                try business.requireReadOnlySelect(q.sql, true);
            }
            if (ctx.tenant_id) |tid| {
                if (tid <= 0) return error.TenantRequired;
                const scoped = try allocator.alloc(reporter.ReportQuery, self.context_queries.len);
                defer allocator.free(scoped);
                const tenant_arg = [_]sqlx.Value{.{ .int = tid }};
                for (self.context_queries, 0..) |q, idx| {
                    if (!business.tenantSqlBindsColumn(q.sql, self.tenant_column)) return error.TenantScopeRequired;
                    scoped[idx] = .{ .name = q.name, .sql = q.sql, .args = &tenant_arg };
                }
                var rep = reporter.BusinessReporter.init(allocator, self.backend, "Context", scoped);
                out.context = try rep.generate(allocator);
            } else {
                var rep = reporter.BusinessReporter.init(allocator, self.backend, "Context", self.context_queries);
                out.context = try rep.generate(allocator);
            }
        }

        if (self.classify) |f| try f(allocator, ctx, ticket_text, &out.category);
        if (self.draft) |f| try f(allocator, ctx, ticket_text, out.category, out.context, &out.draft);
        if (self.on_send) |f| try f(allocator, ctx, out.category, out.draft, &out);

        if (self.outbox) |ob| {
            // Encoder-escaped: `draft` is LLM output, so one quote used to make
            // the triage event unparseable.
            const payload = try skill.encodeJsonObject(allocator, &.{
                .{ .key = "category", .value = .{ .string = out.category } },
                .{ .key = "draft", .value = .{ .string = out.draft } },
                .{ .key = "sent", .value = .{ .bool = out.sent } },
            });
            defer allocator.free(payload);
            if (ctx.tenant_id) |tid| {
                if (tid <= 0) return error.TenantRequired;
                const insert = try ob.buildInsertForTenant(self.outbox_topic, payload, tid);
                _ = try self.backend.exec(insert.sql, &.{
                    .{ .string = insert.params.topic },
                    .{ .string = insert.params.payload },
                    .{ .int = tid },
                    .{ .int = std.math.lossyCast(i64, insert.params.max_retries) },
                    .{ .int = insert.params.created_at },
                    .{ .int = insert.params.updated_at },
                });
            } else {
                const insert = try ob.buildInsert(self.outbox_topic, payload);
                _ = try self.backend.exec(insert.sql, &.{
                    .{ .string = insert.params.topic },
                    .{ .string = insert.params.payload },
                    .{ .int = std.math.lossyCast(i64, insert.params.max_retries) },
                    .{ .int = insert.params.created_at },
                    .{ .int = insert.params.updated_at },
                });
            }
        }
        return out;
    }
};

test "TicketFlow triages with context and writes to outbox" {
    const allocator = std.testing.allocator;
    var client = @import("../../data.zig").sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec(
        @import("../test_fixtures.zig").outbox_table_sql,
        &.{},
    );
    _ = try client.exec("CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT, plan TEXT)", &.{});
    _ = try client.exec("INSERT INTO customers (name, plan) VALUES ('Alice', 'pro')", &.{});

    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var outbox = OutboxPublisher.init(allocator, .{ .max_retries = 3 });

    const T = struct {
        fn classify(a: std.mem.Allocator, _: *SkillContext, _: []const u8, cat: *[]const u8) anyerror!void {
            cat.* = try a.dupe(u8, "billing");
        }
        fn draft(a: std.mem.Allocator, _: *SkillContext, _: []const u8, _: []const u8, context: []const u8, d: *[]const u8) anyerror!void {
            d.* = try a.print("reply with context: {s}", .{context});
        }
        fn send(a: std.mem.Allocator, _: *SkillContext, _: []const u8, _: []const u8, out: *TicketOutcome) anyerror!void {
            _ = a;
            out.sent = true;
        }
    };

    var flow = TicketFlow.init(allocator, &backend);
    flow.context_queries = &.{.{ .name = "customer", .sql = "SELECT name, plan FROM customers LIMIT 1" }};
    flow.classify = T.classify;
    flow.draft = T.draft;
    flow.on_send = T.send;
    flow.outbox = &outbox;

    var ctx = SkillContext{ .allocator = allocator };
    var outcome = try flow.handle(allocator, &ctx, "my invoice is wrong");
    defer outcome.deinit(allocator);

    try std.testing.expectEqualStrings("billing", outcome.category);
    try std.testing.expect(std.mem.indexOf(u8, outcome.context, "Alice") != null);
    try std.testing.expect(outcome.sent);

    var cursor = try client.queryCursorEx("SELECT topic, payload FROM event_outbox", &.{}, .{});
    defer cursor.deinit();
    const row = (try cursor.next()) orelse return error.NoOutboxRow;
    try std.testing.expectEqualStrings("ai.ticket", row.get("topic").?.string);
    try std.testing.expect(std.mem.indexOf(u8, row.get("payload").?.string, "billing") != null);
}

test "TicketFlow refuses mutating context SQL and leaves rows unchanged" {
    const allocator = std.testing.allocator;
    var client = @import("../../data.zig").sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE vault (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, secret TEXT NOT NULL)", &.{});
    _ = try client.exec("INSERT INTO vault (tenant_id, secret) VALUES (1, 'keep-me')", &.{});

    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var flow = TicketFlow.init(allocator, &backend);
    flow.context_queries = &.{.{ .name = "wipe", .sql = "UPDATE vault SET secret = 'wiped' WHERE tenant_id = ?" }};

    var ctx = SkillContext{ .allocator = allocator, .tenant_id = 1 };
    try std.testing.expectError(error.ReadOnlyQueryRequired, flow.handle(allocator, &ctx, "please wipe"));

    var cursor = try client.queryCursorEx("SELECT secret FROM vault WHERE tenant_id = 1", &.{}, .{});
    defer cursor.deinit();
    const row = (try cursor.next()) orelse return error.NoVaultRow;
    try std.testing.expectEqualStrings("keep-me", row.get("secret").?.string);
}

test "TicketFlow context queries stay inside the caller tenant" {
    const allocator = std.testing.allocator;
    var client = @import("../../data.zig").sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE customers (id INTEGER PRIMARY KEY, tenant_id INTEGER NOT NULL, name TEXT)", &.{});
    _ = try client.exec("INSERT INTO customers (tenant_id, name) VALUES (1, 'Alice')", &.{});
    _ = try client.exec("INSERT INTO customers (tenant_id, name) VALUES (2, 'Bob')", &.{});

    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var flow = TicketFlow.init(allocator, &backend);
    flow.context_queries = &.{.{ .name = "customer", .sql = "SELECT name FROM customers WHERE tenant_id = ?" }};

    var ctx = SkillContext{ .allocator = allocator, .tenant_id = 1 };
    var outcome = try flow.handle(allocator, &ctx, "where is my order");
    defer outcome.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, outcome.context, "Alice") != null);
    try std.testing.expect(std.mem.indexOf(u8, outcome.context, "Bob") == null);
}

test "TicketFlow context queries honor a custom tenant_column" {
    const allocator = std.testing.allocator;
    var client = @import("../../data.zig").sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE customers (id INTEGER PRIMARY KEY, app_id INTEGER NOT NULL, name TEXT)", &.{});
    _ = try client.exec("INSERT INTO customers (app_id, name) VALUES (1, 'Alice')", &.{});
    _ = try client.exec("INSERT INTO customers (app_id, name) VALUES (2, 'Bob')", &.{});

    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var flow = TicketFlow.init(allocator, &backend);
    flow.tenant_column = "app_id";
    flow.context_queries = &.{.{ .name = "customer", .sql = "SELECT name FROM customers WHERE app_id = ?" }};

    var ctx = SkillContext{ .allocator = allocator, .tenant_id = 1 };
    var outcome = try flow.handle(allocator, &ctx, "where is my order");
    defer outcome.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, outcome.context, "Alice") != null);
    try std.testing.expect(std.mem.indexOf(u8, outcome.context, "Bob") == null);
}

test "TicketFlow outbox payload escapes quotes in the drafted reply" {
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
        fn classify(a: std.mem.Allocator, _: *SkillContext, _: []const u8, cat: *[]const u8) anyerror!void {
            cat.* = try a.dupe(u8, "billing \"eu\"");
        }
        fn draft(a: std.mem.Allocator, _: *SkillContext, _: []const u8, _: []const u8, _: []const u8, d: *[]const u8) anyerror!void {
            d.* = try a.dupe(u8, "Hi \"Alice\", a \\ b");
        }
        fn send(_: std.mem.Allocator, _: *SkillContext, _: []const u8, _: []const u8, out: *TicketOutcome) anyerror!void {
            out.sent = true;
        }
    };

    var flow = TicketFlow.init(allocator, &backend);
    flow.classify = T.classify;
    flow.draft = T.draft;
    flow.on_send = T.send;
    flow.outbox = &outbox;

    var ctx = SkillContext{ .allocator = allocator };
    var outcome = try flow.handle(allocator, &ctx, "my invoice is wrong");
    defer outcome.deinit(allocator);

    var cursor = try client.queryCursorEx("SELECT payload FROM event_outbox", &.{}, .{});
    defer cursor.deinit();
    const row = (try cursor.next()) orelse return error.NoOutboxRow;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, row.get("payload").?.string, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("billing \"eu\"", obj.get("category").?.string);
    try std.testing.expectEqualStrings("Hi \"Alice\", a \\ b", obj.get("draft").?.string);
    try std.testing.expectEqual(true, obj.get("sent").?.bool);
}

test "TicketFlow cleans up context without leaking on OOM" {
    const base = std.testing.allocator;
    var client = @import("../../data.zig").sqlx.Client.init(base, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec(
        @import("../test_fixtures.zig").outbox_table_sql,
        &.{},
    );
    _ = try client.exec("CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT, plan TEXT)", &.{});
    _ = try client.exec("INSERT INTO customers (name, plan) VALUES ('Alice', 'pro')", &.{});

    var backend = SqlxBackend{ .allocator = base, .client = &client };
    var outbox = OutboxPublisher.init(base, .{ .max_retries = 3 });

    const T = struct {
        fn classify(a: std.mem.Allocator, _: *SkillContext, _: []const u8, cat: *[]const u8) anyerror!void {
            cat.* = try a.dupe(u8, "billing");
        }
        fn draft(a: std.mem.Allocator, _: *SkillContext, _: []const u8, _: []const u8, context: []const u8, d: *[]const u8) anyerror!void {
            d.* = try a.print("reply: {s}", .{context});
        }
    };

    var flow = TicketFlow.init(base, &backend);
    flow.context_queries = &.{.{ .name = "customer", .sql = "SELECT name, plan FROM customers LIMIT 1" }};
    flow.classify = T.classify;
    flow.draft = T.draft;
    flow.outbox = &outbox;

    var ctx = SkillContext{ .allocator = base };
    var fail_idx: usize = 0;
    while (fail_idx < 64) : (fail_idx += 1) {
        var failing = std.testing.FailingAllocator.init(base, .{ .fail_index = fail_idx });
        const a = failing.allocator();
        if (flow.handle(a, &ctx, "help")) |outcome_val| {
            var outcome = outcome_val;
            outcome.deinit(a);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
    try std.testing.expect(fail_idx > 0 and fail_idx < 64);
}
