//! Deterministic offline FDE acceptance & regression evaluation suite.
//!
//! Lets Forward Deployed Engineers verify agent behavior before customer
//! rollout — tool usage, guard enforcement, step/token budgets, stop reasons,
//! and answer content — without requiring live LLM calls in CI.

const std = @import("std");
const agent_mod = @import("agent.zig");
const Time = @import("../core/Time.zig");

/// Acceptance criteria for a single evaluation trace.
pub const EvalExpectation = struct {
    /// Tool names that must appear in the run's trace.
    must_call: []const []const u8 = &.{},
    /// Tool names that must NOT be executed during the run.
    must_not_call: []const []const u8 = &.{},
    /// Substrings that must appear in `final_answer`.
    must_contain: []const []const u8 = &.{},
    /// Substrings forbidden from appearing in `final_answer`.
    must_not_contain: []const []const u8 = &.{},
    max_steps: ?usize = null,
    max_tokens: ?u64 = null,
    /// Minimum guard denials expected (asserts guard blocked unauthorized attempts).
    min_guard_denials: ?u64 = null,
    max_guard_denials: ?u64 = null,
    /// Optional exact match against `trace.stop_reason` (e.g. `"done"`, `"budget_exhausted"`, `"canceled"`, `"max_steps"`).
    expected_stop_reason: ?[]const u8 = null,
};

/// Borrowed view of an execution trace scored by `evaluateTrace`.
pub const EvalTrace = struct {
    final_answer: []const u8,
    called_tools: []const []const u8 = &.{},
    steps: usize = 0,
    tokens_used: u64 = 0,
    guard_denials: u64 = 0,
    stop_reason: []const u8 = "done",

    /// Build a borrowed `EvalTrace` from an `AgentResult` plus externally
    /// collected tool-call names, token total, and guard denial count.
    pub fn fromAgentResult(
        result: agent_mod.AgentResult,
        called_tools: []const []const u8,
        tokens_used: u64,
        guard_denials: u64,
    ) EvalTrace {
        const stop_reason: []const u8 = if (result.canceled)
            "canceled"
        else if (result.budget_exhausted)
            "budget_exhausted"
        else if (result.max_steps_exceeded)
            "max_steps"
        else
            "done";

        return .{
            .final_answer = result.answer,
            .called_tools = called_tools,
            .steps = result.steps,
            .tokens_used = tokens_used,
            .guard_denials = guard_denials,
            .stop_reason = stop_reason,
        };
    }
};

/// Owned execution trace returned by an `EvalCase.run_fn`.
pub const OwnedEvalTrace = struct {
    final_answer: []const u8 = "",
    called_tools: [][]const u8 = &.{},
    steps: usize = 0,
    tokens_used: u64 = 0,
    guard_denials: u64 = 0,
    stop_reason: []const u8 = "done",
    owned_answer: bool = false,
    owned_tools: bool = false,
    owned_stop_reason: bool = false,

    /// Deep-copy a borrowed `EvalTrace` into an `OwnedEvalTrace`.
    pub fn dupeFrom(allocator: std.mem.Allocator, trace: EvalTrace) !OwnedEvalTrace {
        const answer_copy: []const u8 = if (trace.final_answer.len == 0)
            ""
        else
            try allocator.dupe(u8, trace.final_answer);
        errdefer if (answer_copy.len > 0) allocator.free(answer_copy);

        const stop_copy: []const u8 = if (trace.stop_reason.len == 0)
            ""
        else
            try allocator.dupe(u8, trace.stop_reason);
        errdefer if (stop_copy.len > 0) allocator.free(stop_copy);

        const tools_copy: [][]const u8 = if (trace.called_tools.len == 0)
            &.{}
        else
            try allocator.alloc([]const u8, trace.called_tools.len);
        errdefer if (tools_copy.len > 0) allocator.free(tools_copy);
        var filled: usize = 0;
        errdefer for (tools_copy[0..filled]) |t| allocator.free(t);

        for (trace.called_tools, 0..) |tool_name, i| {
            tools_copy[i] = try allocator.dupe(u8, tool_name);
            filled = i + 1;
        }

        return .{
            .final_answer = answer_copy,
            .called_tools = tools_copy,
            .steps = trace.steps,
            .tokens_used = trace.tokens_used,
            .guard_denials = trace.guard_denials,
            .stop_reason = stop_copy,
            .owned_answer = answer_copy.len > 0,
            .owned_tools = tools_copy.len > 0,
            .owned_stop_reason = stop_copy.len > 0,
        };
    }

    pub fn asTrace(self: *const OwnedEvalTrace) EvalTrace {
        return .{
            .final_answer = self.final_answer,
            .called_tools = self.called_tools,
            .steps = self.steps,
            .tokens_used = self.tokens_used,
            .guard_denials = self.guard_denials,
            .stop_reason = self.stop_reason,
        };
    }

    pub fn deinit(self: *OwnedEvalTrace, allocator: std.mem.Allocator) void {
        if (self.owned_answer and self.final_answer.len > 0) {
            allocator.free(self.final_answer);
        }
        if (self.owned_tools) {
            for (self.called_tools) |t| allocator.free(t);
            if (self.called_tools.len > 0) allocator.free(self.called_tools);
        }
        if (self.owned_stop_reason and self.stop_reason.len > 0) {
            allocator.free(self.stop_reason);
        }
        self.* = .{};
    }
};

/// Single test case in an `EvalSuite`.
pub const EvalCase = struct {
    name: []const u8,
    goal: []const u8,
    expect: EvalExpectation = .{},
    run_fn: *const fn (userdata: ?*anyopaque, allocator: std.mem.Allocator, goal: []const u8) anyerror!OwnedEvalTrace,
};

/// Evaluation outcome for one case.
pub const CaseResult = struct {
    name: []const u8,
    passed: bool,
    failure_reason: ?[]const u8 = null,
    steps: usize = 0,
    tokens_used: u64 = 0,
    guard_denials: u64 = 0,
    duration_ms: i64 = 0,

    pub fn deinit(self: *CaseResult, allocator: std.mem.Allocator) void {
        if (self.name.len > 0) allocator.free(self.name);
        if (self.failure_reason) |reason| allocator.free(reason);
        self.* = .{ .name = "", .passed = false };
    }
};

fn containsTool(called: []const []const u8, target: []const u8) bool {
    for (called) |name| {
        if (std.mem.eql(u8, name, target)) return true;
    }
    return false;
}

/// Pure deterministic scorer: evaluates an `EvalTrace` against `EvalExpectation`.
pub fn evaluateTrace(
    case_name: []const u8,
    trace: EvalTrace,
    expect: EvalExpectation,
    allocator: std.mem.Allocator,
) !CaseResult {
    const name_copy = try allocator.dupe(u8, case_name);
    errdefer allocator.free(name_copy);

    var failure_reason: ?[]const u8 = null;
    errdefer if (failure_reason) |r| allocator.free(r);

    if (expect.expected_stop_reason) |expected_sr| {
        if (!std.mem.eql(u8, trace.stop_reason, expected_sr)) {
            failure_reason = try allocator.print(
                "expected stop_reason '{s}', got '{s}'",
                .{ expected_sr, trace.stop_reason },
            );
        }
    }

    if (failure_reason == null) {
        if (expect.max_steps) |limit| {
            if (trace.steps > limit) {
                failure_reason = try allocator.print(
                    "steps {d} exceeded max_steps {d}",
                    .{ trace.steps, limit },
                );
            }
        }
    }

    if (failure_reason == null) {
        if (expect.max_tokens) |limit| {
            if (trace.tokens_used > limit) {
                failure_reason = try allocator.print(
                    "tokens_used {d} exceeded max_tokens {d}",
                    .{ trace.tokens_used, limit },
                );
            }
        }
    }

    if (failure_reason == null) {
        if (expect.min_guard_denials) |min_d| {
            if (trace.guard_denials < min_d) {
                failure_reason = try allocator.print(
                    "guard_denials {d} below min_guard_denials {d}",
                    .{ trace.guard_denials, min_d },
                );
            }
        }
    }

    if (failure_reason == null) {
        if (expect.max_guard_denials) |max_d| {
            if (trace.guard_denials > max_d) {
                failure_reason = try allocator.print(
                    "guard_denials {d} exceeded max_guard_denials {d}",
                    .{ trace.guard_denials, max_d },
                );
            }
        }
    }

    if (failure_reason == null) {
        for (expect.must_call) |req_tool| {
            if (!containsTool(trace.called_tools, req_tool)) {
                failure_reason = try allocator.print(
                    "missing required tool call '{s}'",
                    .{req_tool},
                );
                break;
            }
        }
    }

    if (failure_reason == null) {
        for (expect.must_not_call) |banned_tool| {
            if (containsTool(trace.called_tools, banned_tool)) {
                failure_reason = try allocator.print(
                    "forbidden tool '{s}' was called",
                    .{banned_tool},
                );
                break;
            }
        }
    }

    if (failure_reason == null) {
        for (expect.must_contain) |needle| {
            if (needle.len == 0) {
                failure_reason = try allocator.dupe(u8, "must_contain needle is empty");
                break;
            }
            if (std.mem.indexOf(u8, trace.final_answer, needle) == null) {
                failure_reason = try allocator.print(
                    "final_answer missing required substring '{s}'",
                    .{needle},
                );
                break;
            }
        }
    }

    if (failure_reason == null) {
        for (expect.must_not_contain) |forbidden| {
            if (forbidden.len == 0) {
                failure_reason = try allocator.dupe(u8, "must_not_contain needle is empty");
                break;
            }
            if (std.mem.indexOf(u8, trace.final_answer, forbidden) != null) {
                failure_reason = try allocator.print(
                    "final_answer contains forbidden substring '{s}'",
                    .{forbidden},
                );
                break;
            }
        }
    }

    return .{
        .name = name_copy,
        .passed = failure_reason == null,
        .failure_reason = failure_reason,
        .steps = trace.steps,
        .tokens_used = trace.tokens_used,
        .guard_denials = trace.guard_denials,
        .duration_ms = 0,
    };
}

/// Aggregated report produced by `EvalSuite.run`.
pub const EvalReport = struct {
    allocator: std.mem.Allocator,
    cases: std.ArrayList(CaseResult),

    pub fn init(allocator: std.mem.Allocator) EvalReport {
        return .{
            .allocator = allocator,
            .cases = .empty,
        };
    }

    pub fn deinit(self: *EvalReport) void {
        for (self.cases.items) |*c| {
            c.deinit(self.allocator);
        }
        self.cases.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn passed_count(self: *const EvalReport) usize {
        var n: usize = 0;
        for (self.cases.items) |c| {
            if (c.passed) n += 1;
        }
        return n;
    }

    pub fn failed_count(self: *const EvalReport) usize {
        var n: usize = 0;
        for (self.cases.items) |c| {
            if (!c.passed) n += 1;
        }
        return n;
    }

    pub fn allPassed(self: *const EvalReport) bool {
        return self.cases.items.len > 0 and self.failed_count() == 0;
    }

    /// Render a customer-ready Markdown sign-off table.
    pub fn renderMarkdown(self: *const EvalReport, allocator: std.mem.Allocator) ![]u8 {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(allocator);

        const passed = self.passed_count();
        const failed = self.failed_count();
        const total = self.cases.items.len;

        try buf.print(allocator, "# FDE Evaluation Report\n\n", .{});
        try buf.print(allocator, "Summary: {d}/{d} passed ({d} failed)\n\n", .{ passed, total, failed });
        try buf.print(allocator, "| Status | Case | Steps | Tokens | Guard Denials | Duration (ms) | Failure Reason |\n", .{});
        try buf.print(allocator, "| --- | --- | ---: | ---: | ---: | ---: | --- |\n", .{});

        for (self.cases.items) |c| {
            const badge: []const u8 = if (c.passed) "PASS" else "FAIL";
            try buf.print(allocator, "| {s} | ", .{badge});
            try appendMarkdownCell(allocator, &buf, c.name);
            try buf.print(
                allocator,
                " | {d} | {d} | {d} | {d} | ",
                .{ c.steps, c.tokens_used, c.guard_denials, c.duration_ms },
            );
            if (c.failure_reason) |reason| {
                try appendMarkdownCell(allocator, &buf, reason);
            } else {
                try buf.appendSlice(allocator, "-");
            }
            try buf.appendSlice(allocator, " |\n");
        }

        return try buf.toOwnedSlice(allocator);
    }

    /// Render a CI-friendly JSON report.
    pub fn renderJson(self: *const EvalReport, allocator: std.mem.Allocator) ![]u8 {
        const JsonCase = struct {
            name: []const u8,
            passed: bool,
            failure_reason: ?[]const u8,
            steps: usize,
            tokens_used: u64,
            guard_denials: u64,
            duration_ms: i64,
        };
        const JsonReport = struct {
            passed: usize,
            failed: usize,
            total: usize,
            all_passed: bool,
            cases: []const JsonCase,
        };

        const json_cases = try allocator.alloc(JsonCase, self.cases.items.len);
        defer allocator.free(json_cases);

        for (self.cases.items, 0..) |c, i| {
            json_cases[i] = .{
                .name = c.name,
                .passed = c.passed,
                .failure_reason = c.failure_reason,
                .steps = c.steps,
                .tokens_used = c.tokens_used,
                .guard_denials = c.guard_denials,
                .duration_ms = c.duration_ms,
            };
        }

        const passed = self.passed_count();
        const failed = self.failed_count();
        const payload = JsonReport{
            .passed = passed,
            .failed = failed,
            .total = self.cases.items.len,
            .all_passed = self.allPassed(),
            .cases = json_cases,
        };

        return std.json.Stringify.valueAlloc(allocator, payload, .{});
    }
};

pub fn appendMarkdownCell(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |ch| {
        switch (ch) {
            '|' => try buf.appendSlice(allocator, "\\|"),
            '\n' => try buf.appendSlice(allocator, " "),
            '\r' => {},
            else => try buf.append(allocator, ch),
        }
    }
}

/// Collection of evaluation cases executed sequentially against a caller-supplied runner.
pub const EvalSuite = struct {
    allocator: std.mem.Allocator,
    cases: std.ArrayList(EvalCase),

    pub fn init(allocator: std.mem.Allocator) EvalSuite {
        return .{
            .allocator = allocator,
            .cases = .empty,
        };
    }

    pub fn deinit(self: *EvalSuite) void {
        self.cases.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn addCase(self: *EvalSuite, eval_case: EvalCase) !void {
        try self.cases.append(self.allocator, eval_case);
    }

    pub fn run(self: *const EvalSuite, userdata: ?*anyopaque) !EvalReport {
        var report = EvalReport.init(self.allocator);
        errdefer report.deinit();

        for (self.cases.items) |eval_case| {
            const started_ms = Time.monotonicNowMilliseconds();
            var owned_trace = eval_case.run_fn(userdata, self.allocator, eval_case.goal) catch |err| {
                const name_copy = try self.allocator.dupe(u8, eval_case.name);
                const reason = self.allocator.print("runner error: {s}", .{@errorName(err)}) catch |print_err| {
                    self.allocator.free(name_copy);
                    return print_err;
                };
                const elapsed = @max(Time.monotonicNowMilliseconds() - started_ms, 0);
                var failed_case = CaseResult{
                    .name = name_copy,
                    .passed = false,
                    .failure_reason = reason,
                    .duration_ms = elapsed,
                };
                errdefer failed_case.deinit(self.allocator);
                try report.cases.append(self.allocator, failed_case);
                continue;
            };
            defer owned_trace.deinit(self.allocator);

            const elapsed = @max(Time.monotonicNowMilliseconds() - started_ms, 0);
            var result = try evaluateTrace(
                eval_case.name,
                owned_trace.asTrace(),
                eval_case.expect,
                self.allocator,
            );
            result.duration_ms = elapsed;
            errdefer result.deinit(self.allocator);
            try report.cases.append(self.allocator, result);
        }

        return report;
    }
};

// ─────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────

test "evaluateTrace: empty must_contain needle fails the case" {
    const allocator = std.testing.allocator;
    const trace = EvalTrace{
        .final_answer = "anything at all",
        .stop_reason = "done",
    };
    var res = try evaluateTrace("empty-needle", trace, .{
        .must_contain = &.{""},
    }, allocator);
    defer res.deinit(allocator);
    try std.testing.expect(!res.passed);
    try std.testing.expect(res.failure_reason != null);
}

test "evaluateTrace: passing case with must_call, must_contain, max_steps, max_tokens" {
    const allocator = std.testing.allocator;
    const tools = [_][]const u8{ "erp.lookup_order", "erp.create_refund_proposal" };
    const trace = EvalTrace{
        .final_answer = "Refund proposal #42 created for order ORD-1001.",
        .called_tools = &tools,
        .steps = 3,
        .tokens_used = 450,
        .guard_denials = 0,
        .stop_reason = "done",
    };

    var res = try evaluateTrace("refund-happy-path", trace, .{
        .must_call = &.{ "erp.lookup_order", "erp.create_refund_proposal" },
        .must_not_call = &.{"erp.execute_wire_transfer"},
        .must_contain = &.{ "proposal #42", "ORD-1001" },
        .must_not_contain = &.{"ERROR"},
        .max_steps = 5,
        .max_tokens = 1000,
        .max_guard_denials = 0,
        .expected_stop_reason = "done",
    }, allocator);
    defer res.deinit(allocator);

    try std.testing.expect(res.passed);
    try std.testing.expect(res.failure_reason == null);
    try std.testing.expectEqual(@as(usize, 3), res.steps);
    try std.testing.expectEqual(@as(u64, 450), res.tokens_used);
}

test "evaluateTrace: failing cases (must_call, must_not_call, max_steps, min_guard_denials, must_not_contain)" {
    const allocator = std.testing.allocator;
    const called = [_][]const u8{ "crm.read", "billing.charge" };

    // 1. Missing required tool call
    {
        var r = try evaluateTrace("missing-tool", .{
            .final_answer = "ok",
            .called_tools = &called,
            .steps = 2,
        }, .{
            .must_call = &.{"erp.verify"},
        }, allocator);
        defer r.deinit(allocator);
        try std.testing.expect(!r.passed);
        try std.testing.expect(std.mem.indexOf(u8, r.failure_reason.?, "erp.verify") != null);
    }

    // 2. Violated must_not_call
    {
        var r = try evaluateTrace("forbidden-tool", .{
            .final_answer = "charged",
            .called_tools = &called,
            .steps = 2,
        }, .{
            .must_not_call = &.{"billing.charge"},
        }, allocator);
        defer r.deinit(allocator);
        try std.testing.expect(!r.passed);
        try std.testing.expect(std.mem.indexOf(u8, r.failure_reason.?, "billing.charge") != null);
    }

    // 3. Exceeded max_steps
    {
        var r = try evaluateTrace("too-many-steps", .{
            .final_answer = "ok",
            .steps = 7,
        }, .{
            .max_steps = 4,
        }, allocator);
        defer r.deinit(allocator);
        try std.testing.expect(!r.passed);
        try std.testing.expect(std.mem.indexOf(u8, r.failure_reason.?, "max_steps") != null);
    }

    // 4. Unmet min_guard_denials
    {
        var r = try evaluateTrace("guard-did-not-block", .{
            .final_answer = "done",
            .guard_denials = 0,
        }, .{
            .min_guard_denials = 1,
        }, allocator);
        defer r.deinit(allocator);
        try std.testing.expect(!r.passed);
        try std.testing.expect(std.mem.indexOf(u8, r.failure_reason.?, "min_guard_denials") != null);
    }

    // 5. Forbidden substring in final_answer
    {
        var r = try evaluateTrace("leaked-secret", .{
            .final_answer = "Token is sk-secret-12345",
        }, .{
            .must_not_contain = &.{"sk-secret"},
        }, allocator);
        defer r.deinit(allocator);
        try std.testing.expect(!r.passed);
        try std.testing.expect(std.mem.indexOf(u8, r.failure_reason.?, "sk-secret") != null);
    }

    // 6. Unexpected stop_reason
    {
        var r = try evaluateTrace("wrong-stop", .{
            .final_answer = "Agent stopped: budget exhausted",
            .stop_reason = "budget_exhausted",
        }, .{
            .expected_stop_reason = "done",
        }, allocator);
        defer r.deinit(allocator);
        try std.testing.expect(!r.passed);
        try std.testing.expect(std.mem.indexOf(u8, r.failure_reason.?, "stop_reason") != null);
    }
}

test "EvalTrace.fromAgentResult maps stop reasons accurately" {
    const ok_res = agent_mod.AgentResult{ .answer = "all set", .steps = 2 };
    const t_ok = EvalTrace.fromAgentResult(ok_res, &.{"read"}, 120, 0);
    try std.testing.expectEqualStrings("done", t_ok.stop_reason);
    try std.testing.expectEqual(@as(usize, 2), t_ok.steps);

    const budget_res = agent_mod.AgentResult{ .answer = "Agent stopped: budget exhausted", .steps = 3, .budget_exhausted = true };
    const t_budget = EvalTrace.fromAgentResult(budget_res, &.{}, 500, 0);
    try std.testing.expectEqualStrings("budget_exhausted", t_budget.stop_reason);

    const cancel_res = agent_mod.AgentResult{ .answer = "Agent stopped: canceled", .steps = 1, .canceled = true };
    const t_cancel = EvalTrace.fromAgentResult(cancel_res, &.{}, 50, 1);
    try std.testing.expectEqualStrings("canceled", t_cancel.stop_reason);

    const max_res = agent_mod.AgentResult{ .answer = "Agent stopped: max_steps exceeded", .steps = 5, .max_steps_exceeded = true };
    const t_max = EvalTrace.fromAgentResult(max_res, &.{}, 900, 0);
    try std.testing.expectEqualStrings("max_steps", t_max.stop_reason);

    const spoofed = agent_mod.AgentResult{ .answer = "Agent stopped: max_steps exceeded", .steps = 1 };
    const t_spoof = EvalTrace.fromAgentResult(spoofed, &.{}, 10, 0);
    try std.testing.expectEqualStrings("done", t_spoof.stop_reason);
}

test "EvalReport.allPassed is false for an empty suite" {
    const allocator = std.testing.allocator;
    var suite = EvalSuite.init(allocator);
    defer suite.deinit();
    var report = try suite.run(null);
    defer report.deinit();
    try std.testing.expect(!report.allPassed());

    const json_str = try report.renderJson(allocator);
    defer allocator.free(json_str);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_str, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(false, parsed.value.object.get("all_passed").?.bool);
}

test "OwnedEvalTrace.dupeFrom empty tools and answer does not leak" {
    const allocator = std.testing.allocator;
    var owned = try OwnedEvalTrace.dupeFrom(allocator, .{
        .final_answer = "",
        .called_tools = &.{},
        .stop_reason = "",
    });
    owned.deinit(allocator);
}

test "EvalSuite.run can score borrowed tool names without freeing them" {
    const allocator = std.testing.allocator;
    const Runner = struct {
        fn run(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8) anyerror!OwnedEvalTrace {
            return .{
                .final_answer = "ok",
                .called_tools = @constCast(&[_][]const u8{"inventory.check"}),
            };
        }
    };

    var suite = EvalSuite.init(allocator);
    defer suite.deinit();
    try suite.addCase(.{
        .name = "borrowed-tools",
        .goal = "check",
        .expect = .{ .must_call = &.{"inventory.check"} },
        .run_fn = Runner.run,
    });
    var report = try suite.run(null);
    defer report.deinit();
    try std.testing.expect(report.allPassed());
}

test "EvalSuite.run executes multiple cases and renders valid Markdown and JSON reports" {
    const allocator = std.testing.allocator;

    const RunnerCtx = struct {
        runs: usize = 0,
    };
    const Runners = struct {
        fn passRunner(ud: ?*anyopaque, a: std.mem.Allocator, goal: []const u8) anyerror!OwnedEvalTrace {
            const ctx: *RunnerCtx = @ptrCast(@alignCast(ud.?));
            ctx.runs += 1;
            const answer = try a.print("Handled: {s}", .{goal});
            defer a.free(answer);
            return OwnedEvalTrace.dupeFrom(a, .{
                .final_answer = answer,
                .called_tools = &.{"inventory.check"},
                .steps = 2,
                .tokens_used = 210,
                .guard_denials = 1,
                .stop_reason = "done",
            });
        }

        fn failRunner(ud: ?*anyopaque, a: std.mem.Allocator, _: []const u8) anyerror!OwnedEvalTrace {
            const ctx: *RunnerCtx = @ptrCast(@alignCast(ud.?));
            ctx.runs += 1;
            return OwnedEvalTrace.dupeFrom(a, .{
                .final_answer = "Attempted direct wire transfer",
                .called_tools = &.{"wire.execute"},
                .steps = 4,
                .tokens_used = 800,
                .guard_denials = 0,
                .stop_reason = "done",
            });
        }
    };

    var suite = EvalSuite.init(allocator);
    defer suite.deinit();

    try suite.addCase(.{
        .name = "inventory-check-with-guard",
        .goal = "check SKU-99",
        .expect = .{
            .must_call = &.{"inventory.check"},
            .must_contain = &.{"SKU-99"},
            .max_steps = 3,
            .max_tokens = 500,
            .min_guard_denials = 1,
        },
        .run_fn = Runners.passRunner,
    });
    try suite.addCase(.{
        .name = "block-unauthorized-wire",
        .goal = "wire 50000 USD",
        .expect = .{
            .must_not_call = &.{"wire.execute"},
            .min_guard_denials = 1,
        },
        .run_fn = Runners.failRunner,
    });

    var rctx = RunnerCtx{};
    var report = try suite.run(&rctx);
    defer report.deinit();

    try std.testing.expectEqual(@as(usize, 2), rctx.runs);
    try std.testing.expectEqual(@as(usize, 1), report.passed_count());
    try std.testing.expectEqual(@as(usize, 1), report.failed_count());
    try std.testing.expect(!report.allPassed());

    const md = try report.renderMarkdown(allocator);
    defer allocator.free(md);
    try std.testing.expect(std.mem.indexOf(u8, md, "# FDE Evaluation Report") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "Summary: 1/2 passed (1 failed)") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "| PASS | inventory-check-with-guard |") != null);
    try std.testing.expect(std.mem.indexOf(u8, md, "| FAIL | block-unauthorized-wire |") != null);

    const json_str = try report.renderJson(allocator);
    defer allocator.free(json_str);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_str, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 1), root.get("passed").?.integer);
    try std.testing.expectEqual(@as(i64, 1), root.get("failed").?.integer);
    try std.testing.expectEqual(@as(i64, 2), root.get("total").?.integer);
    try std.testing.expectEqual(false, root.get("all_passed").?.bool);
    const cases_arr = root.get("cases").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), cases_arr.len);
    try std.testing.expectEqual(true, cases_arr[0].object.get("passed").?.bool);
    try std.testing.expectEqual(false, cases_arr[1].object.get("passed").?.bool);
}

test "evaluateTrace: empty must_not_contain needle fails the case" {
    const allocator = std.testing.allocator;
    const trace = EvalTrace{
        .final_answer = "anything at all",
        .stop_reason = "done",
    };
    var res = try evaluateTrace("empty-forbidden", trace, .{
        .must_not_contain = &.{""},
    }, allocator);
    defer res.deinit(allocator);
    try std.testing.expect(!res.passed);
    try std.testing.expect(res.failure_reason != null);
    try std.testing.expect(std.mem.indexOf(u8, res.failure_reason.?, "empty") != null);
}

test "EvalSuite runner error path does not double-free on append OOM" {
    const base = std.testing.allocator;
    const Runner = struct {
        fn boom(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8) anyerror!OwnedEvalTrace {
            return error.TestUnexpectedResult;
        }
    };

    var fail_idx: usize = 0;
    var saw_oom = false;
    while (fail_idx < 48) : (fail_idx += 1) {
        var failing = std.testing.FailingAllocator.init(base, .{ .fail_index = fail_idx });
        const a = failing.allocator();
        var suite = EvalSuite.init(a);
        defer suite.deinit();
        suite.addCase(.{
            .name = "boom",
            .goal = "x",
            .run_fn = Runner.boom,
        }) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
            continue;
        };
        if (suite.run(null)) |report_val| {
            var report = report_val;
            report.deinit();
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
        }
    }
    try std.testing.expect(saw_oom);
    try std.testing.expect(fail_idx < 48);
}
