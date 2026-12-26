//! Multi-level approval chains ("审批链"): a request travels through a
//! configured list of approval steps; each step is decided by a policy
//! callback (or the default escalate-to-human rule) and the chain stops on the
//! first rejection or human escalation. Every decision is written to the
//! transactional outbox (`ai.approval`) for audit and downstream automation.
//! A thin skill bridge (`registerApprovalSkills`) lets an Agent submit
//! approvals that use the app-registered chain — the LLM only supplies the
//! subject/amount/request description, never policy logic.

const std = @import("std");
const ports = @import("ports.zig");
const SqlxBackend = @import("../data.zig").SqlxBackend;
const SkillContext = @import("skill.zig").SkillContext;
const SkillRegistry = @import("skill.zig").SkillRegistry;
const OutboxPublisher = @import("../messaging/OutboxPublisher.zig").OutboxPublisher;
const sqlx = @import("../data.zig").sqlx;
const skill = @import("skill.zig");
const freeValue = @import("skill.zig").freeValue;
const reporter_mod = @import("reporter.zig");

/// What happened at one approval step.
pub const ApprovalDecision = ports.ApprovalDecision;

/// One step in the chain. `name` is caller-owned (e.g. "line manager",
/// "finance").
pub const ApprovalStep = ports.ApprovalStep;

/// A resolved step: the decision plus an optional human note. The note is
/// owned by the approval chain and freed by `ApprovalResult.deinit`.
pub const ApprovalEntry = struct {
    step: []const u8,
    decision: ApprovalDecision,
    note: []const u8 = "",
};

pub const ApprovalStatus = ports.ApprovalStatus;

/// Policy hook: the app decides each step (wire to an LLM, RBAC matrix, or
/// rule engine). On approval the chain advances; on escalation the chain stops
/// and waits for a human (the outbox event is the queue for the human queue);
/// on rejection the chain stops as failed.
/// `out_note` may be set to a caller-allocated string; the flow takes
/// ownership and frees it via the chain deinit.
pub const DecidePolicyFn = *const fn (
    allocator: std.mem.Allocator,
    ctx: *SkillContext,
    subject: []const u8,
    amount: i64,
    step_index: usize,
    step_name: []const u8,
    context_block: []const u8,
    out_note: *[]const u8,
) anyerror!ApprovalDecision;

pub const ApprovalResult = struct {
    run_id: []const u8,
    subject: []const u8,
    amount: i64,
    status: ApprovalStatus,
    entries: []ApprovalEntry,

    /// Final outcome; pending_human means the chain stopped at an escalation.
    pub fn deinit(self: *ApprovalResult, allocator: std.mem.Allocator) void {
        allocator.free(self.run_id);
        allocator.free(self.subject);
        for (self.entries) |e| {
            allocator.free(e.step);
            if (e.note.len > 0) allocator.free(e.note);
        }
        allocator.free(self.entries);
        self.* = undefined;
    }
};

/// Signature for the human-escalation hook on `ApprovalFlow`.
pub const EscalatedFn = *const fn (
    userdata: *anyopaque,
    allocator: std.mem.Allocator,
    ctx: *SkillContext,
    subject: []const u8,
    amount: i64,
    step_name: []const u8,
    note: []const u8,
) anyerror!void;

pub const ApprovalFlow = struct {
    allocator: std.mem.Allocator,
    backend: *SqlxBackend,
    policy: DecidePolicyFn,
    /// Optional hook fired when a step escalates to a human (e.g. push the
    /// run into a human approval queue). Strings are call-scoped; the hook
    /// must copy anything it keeps.
    on_escalated: ?EscalatedFn = null,
    escalated_userdata: *anyopaque = undefined,
    outbox: ?*OutboxPublisher = null,
    outbox_topic: []const u8 = "ai.approval",
    /// Optional reporter queries rendered as context for the policy callback.
    context_queries: []const reporter_mod.ReportQuery = &.{},

    pub fn init(allocator: std.mem.Allocator, backend: *SqlxBackend, policy: DecidePolicyFn) ApprovalFlow {
        return .{ .allocator = allocator, .backend = backend, .policy = policy };
    }

    /// Run an approval request through the chain. Caller owns the returned
    /// result (`deinit`). Writes one outbox event per step + one final event.
    pub fn submit(
        self: *ApprovalFlow,
        allocator: std.mem.Allocator,
        ctx: *SkillContext,
        subject: []const u8,
        amount: i64,
        steps: []const ApprovalStep,
    ) !ApprovalResult {
        // An empty chain used to skip the policy loop and return the initial
        // `.approved` status: a missing config became an authorization.
        if (steps.len == 0) return error.ApprovalStepsRequired;
        const run_id = try allocator.print("ap-{x}", .{@intFromPtr(subject.ptr)});
        errdefer allocator.free(run_id);

        var context_block: []const u8 = "";
        if (self.context_queries.len > 0) {
            var rep = reporter_mod.BusinessReporter.init(allocator, self.backend, "Approval context", self.context_queries);
            const block = try rep.generate(allocator);
            context_block = block;
        }
        defer if (context_block.len > 0) allocator.free(@constCast(context_block));

        var entries = std.ArrayList(ApprovalEntry).empty;
        errdefer {
            for (entries.items) |e| {
                allocator.free(e.step);
                if (e.note.len > 0) allocator.free(e.note);
            }
            entries.deinit(allocator);
        }

        var status: ApprovalStatus = .approved;
        for (steps, 0..) |step, idx| {
            var note: []const u8 = "";
            const decision = try self.policy(allocator, ctx, subject, amount, idx, step.name, context_block, &note);
            try appendEntry(allocator, &entries, step.name, decision, note);
            try self.writeOutbox(allocator, ctx, run_id, subject, amount, step.name, decision, note);
            if (decision == .rejected) {
                status = .rejected;
                break;
            }
            if (decision == .escalated) {
                if (self.on_escalated) |cb| try cb(self.escalated_userdata, allocator, ctx, subject, amount, step.name, note);
                status = .pending_human;
                break;
            }
        }

        // Final event summarizes the chain outcome.
        try self.writeFinal(allocator, ctx, run_id, subject, amount, status, entries.items.len);

        // Each piece of the result is guarded on its own until the `return`
        // hands it over: built inside the struct literal, the subject copy was
        // stranded whenever `toOwnedSlice` failed after it.
        const subject_copy = try allocator.dupe(u8, subject);
        errdefer allocator.free(subject_copy);
        const owned_entries = try entries.toOwnedSlice(allocator);
        return .{
            .run_id = run_id,
            .subject = subject_copy,
            .amount = amount,
            .status = status,
            .entries = owned_entries,
        };
    }

    /// Narrow view for `workflow` / `proposal` (see `ports.ApprovalPort`).
    pub fn toPort(self: *ApprovalFlow) ports.ApprovalPort {
        return .{ .ptr = self, .submitFn = struct {
            fn f(
                ptr: *anyopaque,
                allocator: std.mem.Allocator,
                ctx: *SkillContext,
                subject: []const u8,
                amount: i64,
                steps: []const ports.ApprovalStep,
            ) anyerror!ports.ApprovalStatus {
                const flow: *ApprovalFlow = @ptrCast(@alignCast(ptr));
                var res = try flow.submit(allocator, ctx, subject, amount, steps);
                defer res.deinit(allocator);
                return res.status;
            }
        }.f };
    }

    fn writeOutbox(
        self: *ApprovalFlow,
        allocator: std.mem.Allocator,
        ctx: *SkillContext,
        run_id: []const u8,
        subject: []const u8,
        amount: i64,
        step: []const u8,
        decision: ApprovalDecision,
        note: []const u8,
    ) !void {
        const ob = self.outbox orelse return;
        // Encoder-escaped: `subject` / `note` are caller- or LLM-authored, so a
        // quote in either used to make the audit event unparseable.
        const payload = try skill.encodeJsonObject(allocator, &.{
            .{ .key = "run_id", .value = .{ .string = run_id } },
            .{ .key = "subject", .value = .{ .string = subject } },
            .{ .key = "amount", .value = .{ .integer = amount } },
            .{ .key = "step", .value = .{ .string = step } },
            .{ .key = "decision", .value = .{ .string = @tagName(decision) } },
            .{ .key = "note", .value = .{ .string = note } },
        });
        defer allocator.free(payload);
        try self.execOutbox(ctx, ob, payload);
    }

    fn writeFinal(
        self: *ApprovalFlow,
        allocator: std.mem.Allocator,
        ctx: *SkillContext,
        run_id: []const u8,
        subject: []const u8,
        amount: i64,
        status: ApprovalStatus,
        steps_done: usize,
    ) !void {
        const ob = self.outbox orelse return;
        const payload = try skill.encodeJsonObject(allocator, &.{
            .{ .key = "run_id", .value = .{ .string = run_id } },
            .{ .key = "subject", .value = .{ .string = subject } },
            .{ .key = "amount", .value = .{ .integer = amount } },
            .{ .key = "status", .value = .{ .string = @tagName(status) } },
            .{ .key = "steps_done", .value = .{ .integer = @intCast(steps_done) } },
        });
        defer allocator.free(payload);
        try self.execOutbox(ctx, ob, payload);
    }

    fn execOutbox(self: *ApprovalFlow, ctx: *SkillContext, ob: *OutboxPublisher, payload: []const u8) !void {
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
};

/// Copy the step name and hand the entry to `entries`.
///
/// The `append` happens inside this call. A step name allocated at the call
/// site and appended as part of a struct literal was stranded when the append
/// failed, and a call-site `errdefer` would instead stay armed past the
/// hand-over — `entries` (and the flow's own guard for it) already owns every
/// entry it holds. A `note` the policy allocated transfers with the entry; if
/// the append fails it is released here rather than leaked.
fn appendEntry(
    allocator: std.mem.Allocator,
    entries: *std.ArrayList(ApprovalEntry),
    step_name: []const u8,
    decision: ApprovalDecision,
    note: []const u8,
) !void {
    // Armed before the first fallible call: `note` is already owned by the
    // caller, so it has to be released even when the name copy is the
    // allocation that fails.
    errdefer if (note.len > 0) allocator.free(note);
    const name = try allocator.dupe(u8, step_name);
    errdefer allocator.free(name);
    try entries.append(allocator, .{ .step = name, .decision = decision, .note = note });
}

/// Default policy: escalate every step to a human (safe default). Apps replace
/// this with rule/LLM-driven policies.
pub fn defaultPolicy(
    _: std.mem.Allocator,
    _: *SkillContext,
    _: []const u8,
    _: i64,
    _: usize,
    _: []const u8,
    _: []const u8,
    _: *[]const u8,
) anyerror!ApprovalDecision {
    return .escalated;
}

/// Capability bundle for the approval skill bridge. The caller owns this value
/// (keep it alive for the registry's lifetime) and sets
/// `SkillContext.userdata = &approval_ctx` before dispatch.
pub const ApprovalCtx = struct {
    flow: *ApprovalFlow,
    steps: []const ApprovalStep,
};

/// Register `approval.submit` — an Agent submits a subject/amount/request and
/// the app-registered chain runs with the flow's policy. Returns the run id +
/// final status so the LLM can report it.
pub fn registerApprovalSkills(registry: *SkillRegistry) !void {
    try registry.register(.{
        .name = "approval.submit",
        .action = .propose,
        .description = "Submit a business request through the configured multi-level approval chain; returns the approval run id and status (approved / pending_human / rejected)",
        .parameters = &.{
            .{ .name = "subject", .type = .string, .description = "What is being approved, e.g. order number or refund id", .required = true },
            .{ .name = "amount", .type = .number, .description = "Monetary amount involved (cents or minor units)", .required = true },
            .{ .name = "request", .type = .string, .description = "Human-readable request description", .required = true },
        },
        .handler = struct {
            fn h(sctx: *SkillContext, args: std.json.Value) anyerror!std.json.Value {
                try sctx.checkDeadline();
                const ac: *ApprovalCtx = @ptrCast(@alignCast(sctx.userdata orelse return error.ApprovalNotConfigured));
                if (args != .object) return error.InvalidArguments;
                const obj = args.object;
                const subj_v = obj.get("subject") orelse return error.InvalidArguments;
                const amt_v = obj.get("amount") orelse return error.InvalidArguments;
                _ = obj.get("request") orelse return error.InvalidArguments;
                if (subj_v != .string or amt_v != .integer) return error.InvalidArguments;

                var result = try ac.flow.submit(sctx.allocator, sctx, subj_v.string, amt_v.integer, ac.steps);
                defer result.deinit(sctx.allocator);
                var out = std.json.ObjectMap{};
                // The result tree is handed to the caller by the `return`
                // below; without this guard a field that fails to go in
                // strands the ones already placed. The string fields are
                // copied by `putJsonField` (which frees its own copies when
                // the put fails) — a dupe built as the `putOwned` argument had
                // no owner on that path.
                errdefer freeValue(sctx.allocator, .{ .object = out });
                try skill.putJsonField(sctx.allocator, &out, "run_id", .{ .string = result.run_id });
                try skill.putJsonField(sctx.allocator, &out, "status", .{ .string = @tagName(result.status) });
                return .{ .object = out };
            }
        }.h,
    });
}

test "ApprovalFlow advances, escalates and rejects with outbox audit" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec(
        @import("test_fixtures.zig").outbox_table_sql,
        &.{},
    );

    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var outbox = OutboxPublisher.init(allocator, .{ .max_retries = 3 });

    const T = struct {
        fn policy(
            a: std.mem.Allocator,
            _: *SkillContext,
            _: []const u8,
            amount: i64,
            step_index: usize,
            _: []const u8,
            _: []const u8,
            out_note: *[]const u8,
        ) anyerror!ApprovalDecision {
            if (step_index == 0) return .approved;
            if (amount > 10000) {
                out_note.* = try a.dupe(u8, "needs CFO sign-off");
                return .escalated;
            }
            return .rejected;
        }
    };

    var flow = ApprovalFlow.init(allocator, &backend, T.policy);
    flow.outbox = &outbox;
    const steps = [_]ApprovalStep{
        .{ .name = "line manager" },
        .{ .name = "finance" },
        .{ .name = "CFO" },
    };
    var ctx = SkillContext{ .allocator = allocator };

    // Escalation stops the chain at step 2.
    var res = try flow.submit(allocator, &ctx, "order-1", 50000, &steps);
    defer res.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), res.entries.len);
    try std.testing.expectEqual(ApprovalDecision.approved, res.entries[0].decision);
    try std.testing.expectEqual(ApprovalDecision.escalated, res.entries[1].decision);
    try std.testing.expectEqualStrings("needs CFO sign-off", res.entries[1].note);
    try std.testing.expectEqual(ApprovalStatus.pending_human, res.status);

    // Rejection path.
    var res2 = try flow.submit(allocator, &ctx, "order-2", 100, &steps);
    defer res2.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), res2.entries.len);
    try std.testing.expectEqual(ApprovalDecision.rejected, res2.entries[1].decision);
    try std.testing.expectEqual(ApprovalStatus.rejected, res2.status);

    // Outbox audit trail: 2 step events + 1 final event per run.
    var cursor = try client.queryCursorEx(
        "SELECT payload FROM event_outbox WHERE topic = 'ai.approval'",
        &.{},
        .{},
    );
    defer cursor.deinit();
    var n: usize = 0;
    while (try cursor.next()) |row| {
        _ = row.get("payload").?.string;
        n += 1;
    }
    try std.testing.expectEqual(@as(usize, 6), n);
}

// `checkAllAllocationFailures` walks the name copy, the hand-over of the
// policy's note and the growth of `entries`.
//
// Red before `appendEntry`: the name was duplicated inside the `append`
// argument, so a failed append stranded it (and the note with it).
test "an appended approval entry hands back its copy at every allocation point (OOM scan)" {
    const allocator = std.testing.allocator;

    const Scan = struct {
        fn run(a: std.mem.Allocator) !void {
            var entries = std.ArrayList(ApprovalEntry).empty;
            defer {
                for (entries.items) |e| {
                    a.free(e.step);
                    if (e.note.len > 0) a.free(e.note);
                }
                entries.deinit(a);
            }
            const note = try a.dupe(u8, "needs CFO sign-off");
            try appendEntry(a, &entries, "finance", .escalated, note);
            try std.testing.expectEqual(@as(usize, 1), entries.items.len);
            try std.testing.expectEqualStrings("needs CFO sign-off", entries.items[0].note);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{});
}

// Same walk over the whole chain: the failing allocator covers the run id, the
// policy's note, both `appendEntry` copies, the subject copy and the final
// `toOwnedSlice` (the outbox is unset, so `writeOutbox`/`writeFinal` return
// before touching the backend).
//
// Red before the tail fix: the subject dupe was built inside the returned
// struct literal, so a failed `toOwnedSlice` stranded it.
test "ApprovalFlow.submit hands back its result at every allocation point (OOM scan)" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };

    const T = struct {
        fn policy(
            a: std.mem.Allocator,
            _: *SkillContext,
            _: []const u8,
            _: i64,
            step_index: usize,
            _: []const u8,
            _: []const u8,
            out_note: *[]const u8,
        ) anyerror!ApprovalDecision {
            if (step_index == 0) return .approved;
            out_note.* = try a.dupe(u8, "needs CFO sign-off");
            return .escalated;
        }
    };

    var flow = ApprovalFlow.init(allocator, &backend, T.policy);
    const steps = [_]ApprovalStep{ .{ .name = "line manager" }, .{ .name = "finance" } };

    const Scan = struct {
        fn run(a: std.mem.Allocator, f: *ApprovalFlow, s: []const ApprovalStep) !void {
            var ctx = SkillContext{ .allocator = a };
            var res = try f.submit(a, &ctx, "order-1", 50000, s);
            defer res.deinit(a);
            try std.testing.expectEqual(ApprovalStatus.pending_human, res.status);
            try std.testing.expectEqual(@as(usize, 2), res.entries.len);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{ &flow, &steps });
}

// The skill bridge drives the same chain through `registry.dispatch`; the
// failing allocator covers the handler's result map on top of the submit path
// (args are built field by field with `putJsonField`, which copies and
// self-guards).
//
// Red before the handler fix: both string fields were dupes built as
// `putOwned` arguments — a failed put stranded the value copy, and the second
// field's failure stranded the first field's key with it.
test "approval.submit hands back its response at every allocation point (OOM scan)" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };

    const T = struct {
        fn policy(
            _: std.mem.Allocator,
            _: *SkillContext,
            _: []const u8,
            _: i64,
            step_index: usize,
            _: []const u8,
            _: []const u8,
            _: *[]const u8,
        ) anyerror!ApprovalDecision {
            if (step_index == 0) return .approved;
            return .rejected;
        }
    };

    var flow = ApprovalFlow.init(allocator, &backend, T.policy);
    const steps = [_]ApprovalStep{ .{ .name = "line manager" }, .{ .name = "finance" } };
    var ac = ApprovalCtx{ .flow = &flow, .steps = &steps };
    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    try registerApprovalSkills(&registry);

    const Scan = struct {
        fn run(a: std.mem.Allocator, reg: *SkillRegistry, actx: *ApprovalCtx) !void {
            var sctx = SkillContext{ .allocator = a, .userdata = actx };
            var args = std.json.ObjectMap{};
            defer freeValue(a, .{ .object = args });
            try skill.putJsonField(a, &args, "subject", .{ .string = "order-1" });
            try skill.putJsonField(a, &args, "amount", .{ .integer = 50000 });
            try skill.putJsonField(a, &args, "request", .{ .string = "restock" });
            const res = try reg.dispatch("approval.submit", &sctx, .{ .object = args });
            defer freeValue(a, res);
            try std.testing.expectEqualStrings("rejected", res.object.get("status").?.string);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{ &registry, &ac });
}

test "ApprovalFlow default policy escalates every step to a human" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec(
        @import("test_fixtures.zig").outbox_table_sql,
        &.{},
    );
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var flow = ApprovalFlow.init(allocator, &backend, defaultPolicy);
    const steps = [_]ApprovalStep{.{ .name = "manager" }};
    var ctx = SkillContext{ .allocator = allocator };
    var res = try flow.submit(allocator, &ctx, "order-9", 1, &steps);
    defer res.deinit(allocator);
    try std.testing.expectEqual(ApprovalStatus.pending_human, res.status);
}

test "ApprovalFlow outbox payload escapes quotes in the subject and note" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec(
        @import("test_fixtures.zig").outbox_table_sql,
        &.{},
    );
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var outbox = OutboxPublisher.init(allocator, .{ .max_retries = 3 });

    const T = struct {
        fn policy(
            a: std.mem.Allocator,
            _: *SkillContext,
            _: []const u8,
            _: i64,
            _: usize,
            _: []const u8,
            _: []const u8,
            out_note: *[]const u8,
        ) anyerror!ApprovalDecision {
            out_note.* = try a.dupe(u8, "ok \"from\" \\ finance");
            return .approved;
        }
    };

    var flow = ApprovalFlow.init(allocator, &backend, T.policy);
    flow.outbox = &outbox;
    const steps = [_]ApprovalStep{.{ .name = "finance \"eu\"" }};
    var ctx = SkillContext{ .allocator = allocator };
    const subject = "order \"9\" \\ x";
    var res = try flow.submit(allocator, &ctx, subject, 100, &steps);
    defer res.deinit(allocator);

    var cursor = try client.queryCursorEx("SELECT payload FROM event_outbox WHERE topic = 'ai.approval'", &.{}, .{});
    defer cursor.deinit();
    var rows: usize = 0;
    while (try cursor.next()) |row| {
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, row.get("payload").?.string, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        try std.testing.expectEqualStrings(subject, obj.get("subject").?.string);
        try std.testing.expectEqual(@as(i64, 100), obj.get("amount").?.integer);
        rows += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), rows);
}

test "leftover batch30: approval outbox records the caller tenant" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec(@import("test_fixtures.zig").outbox_table_sql, &.{});
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var outbox = OutboxPublisher.init(allocator, .{ .max_retries = 3 });
    const T = struct {
        fn policy(_: std.mem.Allocator, _: *SkillContext, _: []const u8, _: i64, _: usize, _: []const u8, _: []const u8, _: *[]const u8) anyerror!ApprovalDecision {
            return .approved;
        }
    };
    var flow = ApprovalFlow.init(allocator, &backend, T.policy);
    flow.outbox = &outbox;
    const steps = [_]ApprovalStep{.{ .name = "finance" }};
    var ctx = SkillContext{ .allocator = allocator, .tenant_id = 7, .user_id = 9 };
    var res = try flow.submit(allocator, &ctx, "order-1", 100, &steps);
    defer res.deinit(allocator);
    var cursor = try client.queryCursorEx("SELECT tenant_id FROM event_outbox", &.{}, .{});
    defer cursor.deinit();
    const row = (try cursor.next()) orelse return error.NoOutboxRow;
    const tenant = row.get("tenant_id") orelse return error.MissingTenant;
    try std.testing.expectEqual(@as(i64, 7), tenant.int);
}

test "ApprovalFlow refuses an empty approval chain" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec(@import("test_fixtures.zig").outbox_table_sql, &.{});
    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    var outbox = OutboxPublisher.init(allocator, .{ .max_retries = 3 });
    const T = struct {
        fn policy(_: std.mem.Allocator, _: *SkillContext, _: []const u8, _: i64, _: usize, _: []const u8, _: []const u8, _: *[]const u8) anyerror!ApprovalDecision {
            return .approved;
        }
    };
    var flow = ApprovalFlow.init(allocator, &backend, T.policy);
    flow.outbox = &outbox;
    const no_steps = [_]ApprovalStep{};
    var ctx = SkillContext{ .allocator = allocator };
    try std.testing.expectError(error.ApprovalStepsRequired, flow.submit(allocator, &ctx, "order-1", 100, &no_steps));
    var cursor = try client.queryCursorEx("SELECT COUNT(*) AS n FROM event_outbox", &.{}, .{});
    defer cursor.deinit();
    const row = (try cursor.next()) orelse return error.NoOutboxRow;
    try std.testing.expectEqual(@as(i64, 0), row.get("n").?.int);
}
