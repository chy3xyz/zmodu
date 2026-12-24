//! LLM-backed default policies ("开箱即用"): wire `DiagnosisFlow` /
//! `ApprovalFlow` / `RiskReview` to an `AiProvider` with these built-in
//! callbacks instead of writing your own. Each policy prompts the model for
//! a small JSON object and parses it; failures fall back to a safe default
//! (escalate / escalate) so a flaky model never silently approves.

const std = @import("std");
const provider_mod = @import("provider.zig");
const retriever_mod = @import("retriever.zig");
const SkillContext = @import("skill.zig").SkillContext;
const freeValue = @import("skill.zig").freeValue;
const putJsonField = @import("skill.zig").putJsonField;
const ports = @import("ports.zig");

const json_shape = @import("json_shape.zig");

pub const AiProvider = provider_mod.AiProvider;

/// JSON round-trip used by the policies (real provider or test fake).
pub const LlmJsonFn = *const fn (
    userdata: *anyopaque,
    allocator: std.mem.Allocator,
    system: []const u8,
    user: []const u8,
) anyerror!std.json.Value;

/// Shared capability bundle for the LLM-backed policies. `userdata` of the
/// `SkillContext` passed to the flow must point to this value.
pub const LlmPolicyCtx = struct {
    provider: ?*AiProvider = null,
    json_fn: LlmJsonFn = llmJson,
    /// Optional RAG retriever: its top-k chunks are injected into the policy
    /// prompts as business context (policies, history, playbooks...).
    retriever: ?retriever_mod.Retriever = null,
    /// Query used for retrieval (e.g. "approval policy for high-value orders").
    retrieval_query: []const u8 = "",
    top_k: usize = 3,
    /// Optional extra system-prompt guidance (e.g. company policy).
    system_hint: []const u8 = "",
};

/// Default implementation: chat with the provider and parse its JSON reply.
pub fn llmJson(
    userdata: *anyopaque,
    allocator: std.mem.Allocator,
    system: []const u8,
    user: []const u8,
) anyerror!std.json.Value {
    const pc: *LlmPolicyCtx = @ptrCast(@alignCast(userdata));
    const provider = pc.provider orelse return error.LlmNotConfigured;

    const messages = [_]provider_mod.AiProvider.ChatMsg{
        .{ .role = "system", .content = system },
        .{ .role = "user", .content = user },
    };
    var resp = try provider.chat(&messages);
    defer provider.freeResponse(&resp);

    const trimmed = std.mem.trim(u8, resp.content, " \r\n\t");
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{});
    defer parsed.deinit();
    // The parsed tree lives in an arena; deep-copy it into independent
    // allocations so callers can release it with `freeValue`.
    return deepCopyJson(allocator, parsed.value);
}

const DeepCopyError = std.mem.Allocator.Error || error{ MalformedLlmResponse, JsonTooDeep };
const max_json_depth: usize = 64;

fn deepCopyJson(allocator: std.mem.Allocator, v: std.json.Value) DeepCopyError!std.json.Value {
    return deepCopyJsonDepth(allocator, v, 0);
}

fn deepCopyJsonDepth(allocator: std.mem.Allocator, v: std.json.Value, depth: usize) DeepCopyError!std.json.Value {
    if (depth > max_json_depth) return error.JsonTooDeep;
    return switch (v) {
        .string => |s| .{ .string = try allocator.dupe(u8, s) },
        // `number_string` borrows from `std.json.parseFromSlice`'s arena, which
        // is freed before `llmJson` returns; convert to a finite float or reject
        // instead of returning a dangling slice.
        .number_string => |s| blk: {
            const f = std.fmt.parseFloat(f64, s) catch return error.MalformedLlmResponse;
            if (!std.math.isFinite(f)) return error.MalformedLlmResponse;
            break :blk .{ .float = f };
        },
        .array => |*arr| blk: {
            var out = std.json.Array.init(allocator);
            errdefer freeValue(allocator, .{ .array = out });
            for (arr.items) |item| {
                const copy = try deepCopyJsonDepth(allocator, item, depth + 1);
                errdefer freeValue(allocator, copy);
                try out.append(copy);
            }
            break :blk .{ .array = out };
        },
        .object => |*obj| blk: {
            var out = std.json.ObjectMap{};
            errdefer freeValue(allocator, .{ .object = out });
            var it = obj.iterator();
            while (it.next()) |e| {
                const key = try allocator.dupe(u8, e.key_ptr.*);
                errdefer allocator.free(key);
                const val = try deepCopyJsonDepth(allocator, e.value_ptr.*, depth + 1);
                errdefer freeValue(allocator, val);
                try out.put(allocator, key, val);
            }
            break :blk .{ .object = out };
        },
        .float => |f| if (std.math.isFinite(f)) .{ .float = f } else return error.MalformedLlmResponse,
        .null, .bool, .integer => v,
    };
}

/// Retrieve top-k chunks and render them as a "Business context:" block.
/// Returns "" when no retriever is configured or retrieval yields nothing.
pub fn buildContext(pc: *LlmPolicyCtx, allocator: std.mem.Allocator) ![]const u8 {
    const retriever = pc.retriever orelse return "";
    const chunks = try retriever.retrieve(allocator, pc.retrieval_query, pc.top_k);
    defer retriever.free(allocator, chunks);
    if (chunks.len == 0) return "";

    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "Business context:\n");
    for (chunks) |c| {
        try buf.appendSlice(allocator, "- ");
        if (c.source.len > 0) {
            try buf.appendSlice(allocator, "[");
            try buf.appendSlice(allocator, c.source);
            try buf.appendSlice(allocator, "] ");
        }
        try buf.appendSlice(allocator, c.text);
        try buf.appendSlice(allocator, "\n");
    }
    return buf.toOwnedSlice(allocator);
}

/// Diagnosis policy: asks the model for `{"summary","causes":[],"actions":[]}`
/// and fills the flow's out-arrays (strings owned by the flow).
pub fn llmDiagnose(
    allocator: std.mem.Allocator,
    ctx: *SkillContext,
    case: ports.AnomalyCase,
    evidence: []const ports.EvidenceBlock,
    out_causes: *std.ArrayList([]const u8),
    out_actions: *std.ArrayList([]const u8),
    out_summary: *[]const u8,
) anyerror!void {
    const pc: *LlmPolicyCtx = @ptrCast(@alignCast(ctx.userdata orelse return error.LlmNotConfigured));

    var evidence_buf = std.ArrayList(u8).empty;
    defer evidence_buf.deinit(allocator);
    for (evidence) |e| {
        try evidence_buf.appendSlice(allocator, e.name);
        try evidence_buf.appendSlice(allocator, ":\n");
        try evidence_buf.appendSlice(allocator, e.markdown);
        try evidence_buf.appendSlice(allocator, "\n");
    }

    const rag_block = try buildContext(pc, allocator);
    defer if (rag_block.len > 0) allocator.free(rag_block);
    const user = try allocator.print(
        "Anomaly: source={s} subject={s} severity={s} description={s}\n\n{s}Evidence:\n{s}\nRespond with JSON only: {{\"summary\":\"...\",\"causes\":[\"...\"],\"actions\":[\"...\"]}}",
        .{ case.source, case.subject, @tagName(case.severity), case.description, rag_block, evidence_buf.items },
    );
    defer allocator.free(user);

    const json = try pc.json_fn(pc, allocator, "You are a senior SRE diagnosing business anomalies. Output only JSON.", user);
    defer freeValue(allocator, json);
    // A reply of `"unknown"`, `42` or `{"summary":7}` is not a diagnosis, it is
    // a malformed one — and reading `json.object` / `.string` without the tag
    // check is a checked panic, i.e. the process dies where this used to be
    // `error.MalformedLlmResponse`. The three field reads happen before the
    // first write, so a reply that is wrong at the field level writes nothing
    // out at all; a non-string *element* inside `causes` is found later, after
    // the summary was copied, and is the caller's to free on the error path.
    const obj = json_shape.object(json) catch return error.MalformedLlmResponse;
    const summary = (json_shape.getString(obj, "summary") catch return error.MalformedLlmResponse) orelse
        return error.MalformedLlmResponse;
    const causes = (json_shape.getArray(obj, "causes") catch return error.MalformedLlmResponse) orelse
        return error.MalformedLlmResponse;
    const actions = (json_shape.getArray(obj, "actions") catch return error.MalformedLlmResponse) orelse
        return error.MalformedLlmResponse;
    // Validate element types before allocating any out-parameter so a malformed
    // entry never leaves a half-populated diagnosis behind.
    for (causes.items) |c| {
        _ = json_shape.string(c) catch return error.MalformedLlmResponse;
    }
    for (actions.items) |a| {
        _ = json_shape.string(a) catch return error.MalformedLlmResponse;
    }

    out_summary.* = try allocator.dupe(u8, summary);
    // Every element is copied and handed over in one guarded step: the copy is
    // freed only when its own `append` fails, and the guard ends with the loop
    // body — right after the append — so it is gone exactly when the out-list
    // takes ownership. Elements already appended are the caller's to release
    // on the error path (see the field-checks comment above); a guard armed
    // for the whole function would free what the out-lists already own.
    for (causes.items) |c| {
        const copy = try allocator.dupe(u8, json_shape.string(c) catch return error.MalformedLlmResponse);
        errdefer allocator.free(copy);
        try out_causes.append(allocator, copy);
    }
    for (actions.items) |a| {
        const copy = try allocator.dupe(u8, json_shape.string(a) catch return error.MalformedLlmResponse);
        errdefer allocator.free(copy);
        try out_actions.append(allocator, copy);
    }
}

/// Approval policy: asks the model for `{"decision":"approve|escalate|reject",
/// "note":"..."}`. Malformed or unknown decisions fall back to `escalated`.
pub fn llmApprove(
    allocator: std.mem.Allocator,
    ctx: *SkillContext,
    subject: []const u8,
    amount: i64,
    step_index: usize,
    step_name: []const u8,
    _context_block: []const u8,
    out_note: *[]const u8,
) anyerror!ports.ApprovalDecision {
    const pc: *LlmPolicyCtx = @ptrCast(@alignCast(ctx.userdata orelse return error.LlmNotConfigured));
    _ = _context_block;
    const rag_block = try buildContext(pc, allocator);
    defer if (rag_block.len > 0) allocator.free(rag_block);
    const user = try allocator.print(
        "Approval request: subject={s} amount={d} step={d}:{s}\n{s}Respond with JSON only: {{\"decision\":\"approve|escalate|reject\",\"note\":\"...\"}}",
        .{ subject, amount, step_index, step_name, rag_block },
    );
    defer allocator.free(user);

    const json = pc.json_fn(pc, allocator, "You are an approval officer. Output only JSON.", user) catch {
        out_note.* = try allocator.dupe(u8, "LLM unavailable; escalated for human review");
        return .escalated;
    };
    defer freeValue(allocator, json);
    // Every shape question lands on the same answer: escalate. A reply of `42`,
    // `{"decision":1}` or `{"decision":"approve","note":[]}` is a policy that
    // did not run, and a policy that did not run does not approve — while
    // reading `.object` / `.string` unguarded aborted the process *before* this
    // fallback could be reached.
    const obj = json_shape.object(json) catch return .escalated;
    const decision = (json_shape.getString(obj, "decision") catch return .escalated) orelse return .escalated;
    const note = json_shape.getString(obj, "note") catch return .escalated;
    if (note) |n| out_note.* = try allocator.dupe(u8, n);

    if (std.mem.eql(u8, decision, "approve")) return .approved;
    if (std.mem.eql(u8, decision, "reject")) return .rejected;
    return .escalated;
}

/// Risk decision policy: asks the model whether to approve / escalate / reject
/// given the risk score and level. Malformed responses fall back to `escalate`.
pub fn llmRiskDecide(
    allocator: std.mem.Allocator,
    ctx: *SkillContext,
    subject: []const u8,
    score: i32,
    level: ports.RiskLevel,
) anyerror!ports.RiskDecision {
    const pc: *LlmPolicyCtx = @ptrCast(@alignCast(ctx.userdata orelse return error.LlmNotConfigured));
    const context_block = try buildContext(pc, allocator);
    defer if (context_block.len > 0) allocator.free(context_block);
    const user = try allocator.print(
        "Risk review: subject={s} score={d} level={s}\n{s}Respond with JSON only: {{\"decision\":\"approve|escalate|reject\"}}",
        .{ subject, score, @tagName(level), context_block },
    );
    defer allocator.free(user);

    const json = pc.json_fn(pc, allocator, "You are a risk officer. Output only JSON.", user) catch return .escalate;
    defer freeValue(allocator, json);
    const decision = (json_shape.getString(json_shape.object(json) catch return .escalate, "decision") catch
        return .escalate) orelse return .escalate;
    if (std.mem.eql(u8, decision, "approve")) return .approve;
    if (std.mem.eql(u8, decision, "reject")) return .reject;
    return .escalate;
}

/// LLM-backed quality gate for `Workflow.reflection` (matches `VerifyFn`):
/// asks the model whether `output` satisfies `goal` and returns
/// `{"pass":true|false}`. Model failures and malformed responses return
/// `false` (conservative — the step is re-run / escalated).
pub fn llmVerify(
    ctx: *SkillContext,
    goal: []const u8,
    output: []const u8,
    allocator: std.mem.Allocator,
) anyerror!bool {
    const pc: *LlmPolicyCtx = @ptrCast(@alignCast(ctx.userdata orelse return error.LlmNotConfigured));
    const user = try allocator.print(
        "Goal: {s}\n\nOutput:\n{s}\n\nRespond with JSON only: {{\"pass\":true,\"reason\":\"...\"}}",
        .{ goal, output },
    );
    defer allocator.free(user);

    const json = pc.json_fn(pc, allocator, "You verify whether an AI output meets a goal. Output only JSON.", user) catch return false;
    defer freeValue(allocator, json);
    // The quality gate defaults to "did not pass": a reply that is not an
    // object, or whose `pass` is not a boolean (`{"pass":"true"}`), is a gate
    // that did not run. Reading `.bool` unguarded aborted the process instead.
    const obj = json_shape.object(json) catch return false;
    const pass = (json_shape.getBool(obj, "pass") catch return false) orelse return false;
    return pass;
}

fn fakeJson(_: *anyopaque, allocator: std.mem.Allocator, _: []const u8, _: []const u8) anyerror!std.json.Value {
    var obj = std.json.ObjectMap{};
    // A value built as the `putOwned` argument had nothing to guard it when the
    // map refused the field: `putJsonField` copies the `.string` itself (and
    // frees that copy when the put fails), and the guard below covers the
    // fields already placed.
    errdefer freeValue(allocator, .{ .object = obj });
    try putJsonField(allocator, &obj, "decision", .{ .string = "approve" });
    try putJsonField(allocator, &obj, "note", .{ .string = "ok by policy" });
    return .{ .object = obj };
}

// Built the way a handler must build it — every level guarded until its
// hand-over — because the OOM scan on `llmDiagnose` drives this fake with a
// failing allocator: a value dupe as a `put` argument or an unguarded
// intermediate array leaks there exactly as it would in production.
fn diagnoseJson(_: *anyopaque, allocator: std.mem.Allocator, _: []const u8, _: []const u8) anyerror!std.json.Value {
    var obj = std.json.ObjectMap{};
    errdefer freeValue(allocator, .{ .object = obj });
    try putJsonField(allocator, &obj, "summary", .{ .string = "gateway rejected" });
    // `putJsonField` consumes an array/object even when the put fails, so each
    // array's own guard must end before the put — the labeled block's `break`
    // disarms it at exactly the hand-over.
    const causes = blk: {
        var arr = std.json.Array.init(allocator);
        errdefer freeValue(allocator, .{ .array = arr });
        const s = try allocator.dupe(u8, "bad credentials");
        errdefer allocator.free(s);
        try arr.append(.{ .string = s });
        break :blk arr;
    };
    try putJsonField(allocator, &obj, "causes", .{ .array = causes });
    const actions = blk: {
        var arr = std.json.Array.init(allocator);
        errdefer freeValue(allocator, .{ .array = arr });
        const s = try allocator.dupe(u8, "rotate credentials");
        errdefer allocator.free(s);
        try arr.append(.{ .string = s });
        break :blk arr;
    };
    try putJsonField(allocator, &obj, "actions", .{ .array = actions });
    return .{ .object = obj };
}

fn putOwned(obj: *std.json.ObjectMap, allocator: std.mem.Allocator, key: []const u8, value: std.json.Value) !void {
    // The key copy needs its own guard: built as the `put` argument it was
    // stranded whenever the map refused the field. The disarmed-by-`return`
    // guard leaves the value's contract alone — a `.string` here is still
    // owned by the caller.
    const k = try allocator.dupe(u8, key);
    errdefer allocator.free(k);
    try obj.put(allocator, k, value);
}

test "buildContext injects retrieved policy chunks into the approval prompt" {
    const allocator = std.testing.allocator;

    var retriever = retriever_mod.KeywordRetriever.init(allocator);
    defer retriever.deinit();
    try retriever.add("policy-1", "approval policy: large orders above 100000 always need CFO approval.", "approval-policy");
    const retriever_iface = retriever.asRetriever();

    const Capture = struct {
        var seen_prompt: []const u8 = "";
        fn f(_: *anyopaque, a: std.mem.Allocator, _: []const u8, user: []const u8) anyerror!std.json.Value {
            seen_prompt = try a.dupe(u8, user);
            var obj = std.json.ObjectMap{};
            errdefer freeValue(a, .{ .object = obj });
            try putJsonField(a, &obj, "decision", .{ .string = "escalate" });
            return .{ .object = obj };
        }
    };

    var policy_ctx = LlmPolicyCtx{
        .json_fn = Capture.f,
        .retriever = retriever_iface,
        .retrieval_query = "approval policy",
    };
    var ctx = SkillContext{ .allocator = allocator, .userdata = &policy_ctx };
    var note: []const u8 = "";
    const decision = try llmApprove(allocator, &ctx, "order-1", 150000, 0, "finance", "", &note);
    defer allocator.free(note);
    defer allocator.free(Capture.seen_prompt);
    try std.testing.expectEqual(ports.ApprovalDecision.escalated, decision);
    try std.testing.expect(std.mem.indexOf(u8, Capture.seen_prompt, "approval policy: large orders above 100000 always need CFO approval.") != null);
    try std.testing.expect(std.mem.indexOf(u8, Capture.seen_prompt, "approval-policy") != null);
}

test "llmApprove approves with a canned model response" {
    const allocator = std.testing.allocator;
    var policy_ctx = LlmPolicyCtx{ .json_fn = fakeJson };
    var ctx = SkillContext{ .allocator = allocator, .userdata = &policy_ctx };
    var note: []const u8 = "";
    const decision = try llmApprove(allocator, &ctx, "order-1", 9000, 0, "finance", "context", &note);
    try std.testing.expectEqual(ports.ApprovalDecision.approved, decision);
    try std.testing.expectEqualStrings("ok by policy", note);
    allocator.free(note);
}

test "llmApprove falls back to escalate when the model fails" {
    const allocator = std.testing.allocator;
    const FailJson = struct {
        fn f(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8) anyerror!std.json.Value {
            return error.ProviderUnreachable;
        }
    };
    var policy_ctx = LlmPolicyCtx{ .json_fn = FailJson.f };
    var ctx = SkillContext{ .allocator = allocator, .userdata = &policy_ctx };
    var note: []const u8 = "";
    const decision = try llmApprove(allocator, &ctx, "order-1", 9000, 0, "finance", "", &note);
    try std.testing.expectEqual(ports.ApprovalDecision.escalated, decision);
    try std.testing.expect(std.mem.indexOf(u8, note, "escalated") != null);
    allocator.free(note);
}

test "llmVerify gates on the model's judgement" {
    const allocator = std.testing.allocator;
    const Gate = struct {
        var pass: bool = false;
        fn f(_: *anyopaque, a: std.mem.Allocator, _: []const u8, _: []const u8) anyerror!std.json.Value {
            var obj = std.json.ObjectMap{};
            try putOwned(&obj, a, "pass", .{ .bool = @This().pass });
            return .{ .object = obj };
        }
    };
    var policy_ctx = LlmPolicyCtx{ .json_fn = Gate.f };
    var ctx = SkillContext{ .allocator = allocator, .userdata = &policy_ctx };

    Gate.pass = true;
    try std.testing.expect(try llmVerify(&ctx, "goal", "output", allocator));
    Gate.pass = false;
    try std.testing.expect(!try llmVerify(&ctx, "goal", "output", allocator));
}

test "llmVerify fails conservatively when the model errors" {
    const allocator = std.testing.allocator;
    const FailJson = struct {
        fn f(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8) anyerror!std.json.Value {
            return error.ProviderUnreachable;
        }
    };
    var policy_ctx = LlmPolicyCtx{ .json_fn = FailJson.f };
    var ctx = SkillContext{ .allocator = allocator, .userdata = &policy_ctx };
    try std.testing.expect(!try llmVerify(&ctx, "goal", "output", allocator));
}

test "llmDiagnose parses summary, causes and actions" {
    const allocator = std.testing.allocator;
    var policy_ctx = LlmPolicyCtx{ .json_fn = diagnoseJson };
    var ctx = SkillContext{ .allocator = allocator, .userdata = &policy_ctx };
    var causes = std.ArrayList([]const u8).empty;
    defer {
        for (causes.items) |c| allocator.free(c);
        causes.deinit(allocator);
    }
    var actions = std.ArrayList([]const u8).empty;
    defer {
        for (actions.items) |a| allocator.free(a);
        actions.deinit(allocator);
    }
    var summary: []const u8 = "";
    defer if (summary.len > 0) allocator.free(summary);
    const evidence = [_]ports.EvidenceBlock{};
    try llmDiagnose(allocator, &ctx, .{ .source = "alert", .subject = "orders", .severity = .critical, .description = "spike" }, &evidence, &causes, &actions, &summary);
    try std.testing.expectEqualStrings("gateway rejected", summary);
    try std.testing.expectEqual(@as(usize, 1), causes.items.len);
    try std.testing.expectEqualStrings("bad credentials", causes.items[0]);
    try std.testing.expectEqualStrings("rotate credentials", actions.items[0]);
}

// The canned reply drives every copy the policy makes: the summary dupe, the
// per-element copies into `out_causes`/`out_actions` and the growth of both
// out-lists. Elements appended before a failure are the caller's to release on
// the error path (the policy contract), so the scan frees them here.
//
// Red before the fix: an element copy built as the `append` argument was
// stranded when the append failed.
test "llmDiagnose hands back its out-parameters at every allocation point (OOM scan)" {
    const allocator = std.testing.allocator;

    const Scan = struct {
        fn run(a: std.mem.Allocator) !void {
            var policy_ctx = LlmPolicyCtx{ .json_fn = diagnoseJson };
            var ctx = SkillContext{ .allocator = a, .userdata = &policy_ctx };
            var causes = std.ArrayList([]const u8).empty;
            defer {
                for (causes.items) |c| a.free(c);
                causes.deinit(a);
            }
            var actions = std.ArrayList([]const u8).empty;
            defer {
                for (actions.items) |x| a.free(x);
                actions.deinit(a);
            }
            var summary: []const u8 = "";
            defer if (summary.len > 0) a.free(summary);
            const evidence = [_]ports.EvidenceBlock{};
            try llmDiagnose(
                a,
                &ctx,
                .{ .source = "alert", .subject = "orders", .severity = .critical, .description = "spike" },
                &evidence,
                &causes,
                &actions,
                &summary,
            );
            try std.testing.expectEqualStrings("gateway rejected", summary);
            try std.testing.expectEqual(@as(usize, 1), causes.items.len);
            try std.testing.expectEqualStrings("rotate credentials", actions.items[0]);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{});
}

/// A canned reply with the shapes `llmJson` can hand a policy — including the
/// ones that are valid JSON and the wrong shape for the policy asking.
fn replyFn(comptime json_text: []const u8) LlmJsonFn {
    return struct {
        fn f(_: *anyopaque, allocator: std.mem.Allocator, _: []const u8, _: []const u8) anyerror!std.json.Value {
            var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_text, .{});
            defer parsed.deinit();
            return deepCopyJson(allocator, parsed.value);
        }
    }.f;
}

test "a model reply of the wrong shape escalates instead of aborting the process" {
    const allocator = std.testing.allocator;
    inline for (.{
        "\"I cannot help with that\"", // not an object at all
        "42",
        "[]",
        "{\"decision\":1}", // right key, wrong type
        "{\"decision\":\"approve\",\"note\":[]}",
    }) |text| {
        var policy_ctx = LlmPolicyCtx{ .json_fn = replyFn(text) };
        var ctx = SkillContext{ .allocator = allocator, .userdata = &policy_ctx };
        var note: []const u8 = "";
        const decision = try llmApprove(allocator, &ctx, "order-1", 9000, 0, "finance", "", &note);
        // `.approved` is unreachable for every one of these: a reply the policy
        // cannot read is a policy that did not run, and reading it unguarded
        // aborted the process before this fallback could be reached.
        try std.testing.expectEqual(ports.ApprovalDecision.escalated, decision);
        if (note.len > 0) allocator.free(note);
    }
}

test "the risk and reflection gates fail closed on a wrong-shaped reply" {
    const allocator = std.testing.allocator;
    inline for (.{
        "\"looks fine to me\"",
        "42",
        "{\"pass\":\"true\"}", // a string is not a verdict
        "{\"decision\":true}",
    }) |text| {
        var policy_ctx = LlmPolicyCtx{ .json_fn = replyFn(text) };
        var ctx = SkillContext{ .allocator = allocator, .userdata = &policy_ctx };
        try std.testing.expect(!try llmVerify(&ctx, "goal", "output", allocator));
        try std.testing.expectEqual(ports.RiskDecision.escalate, try llmRiskDecide(allocator, &ctx, "order-1", 60, .medium));
    }
}

test "llmDiagnose reports a wrong-shaped reply as an error rather than aborting" {
    const allocator = std.testing.allocator;
    inline for (.{
        "\"no anomalies\"",
        "42",
        "{\"summary\":7}",
        "{\"summary\":\"s\",\"causes\":\"not-an-array\",\"actions\":[]}",
        "{\"summary\":\"s\",\"causes\":[1],\"actions\":[]}",
    }) |text| {
        var policy_ctx = LlmPolicyCtx{ .json_fn = replyFn(text) };
        var ctx = SkillContext{ .allocator = allocator, .userdata = &policy_ctx };
        var causes = std.ArrayList([]const u8).empty;
        var actions = std.ArrayList([]const u8).empty;
        var summary: []const u8 = "";
        const evidence = [_]ports.EvidenceBlock{};
        try std.testing.expectError(error.MalformedLlmResponse, llmDiagnose(
            allocator,
            &ctx,
            .{ .source = "alert", .subject = "orders", .severity = .critical, .description = "spike" },
            &evidence,
            &causes,
            &actions,
            &summary,
        ));
        // Nothing that was read into the out-parameters leaks: a non-string
        // element inside `causes` is the one case found after the summary was
        // copied, so each is freed here rather than asserted empty.
        for (causes.items) |c| allocator.free(c);
        for (actions.items) |a| allocator.free(a);
        if (summary.len > 0) allocator.free(summary);
        causes.deinit(allocator);
        actions.deinit(allocator);
    }
}

test "llmApprove works end-to-end against a mock OpenAI endpoint" {
    const allocator = std.testing.allocator;
    if (!@import("../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    const server_addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try server_addr.listen(std.testing.io, .{ .reuse_address = true });
    defer server.deinit(std.testing.io);
    const port = server.socket.address.getPort();

    const ServerCtx = struct {
        server: *std.Io.net.Server,
        fn run(ctx: *@This()) void {
            const accepted = ctx.server.accept(std.testing.io) catch return;
            defer accepted.close(std.testing.io);
            var total: usize = 0;
            var seen: [8192]u8 = undefined;
            while (total < seen.len) {
                var fds = [_]std.posix.pollfd{.{ .fd = accepted.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
                _ = std.posix.poll(&fds, 3000) catch break;
                if (fds[0].revents == 0) break;
                const n = std.posix.read(accepted.socket.handle, seen[total..]) catch break;
                if (n == 0) break;
                total += n;
                if (std.mem.indexOf(u8, seen[0..total], "\r\n\r\n") != null) break;
            }
            const body = "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"{\\\"decision\\\":\\\"approve\\\",\\\"note\\\":\\\"ok by mock\\\"}\"}}],\"usage\":{\"prompt_tokens\":8,\"completion_tokens\":6}}";
            var buf: [512]u8 = undefined;
            const resp = std.fmt.bufPrint(&buf, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body }) catch return;
            _ = std.posix.system.write(accepted.socket.handle, resp.ptr, resp.len);
        }
    };
    var server_ctx = ServerCtx{ .server = &server };
    const th = try std.Thread.spawn(.{}, ServerCtx.run, .{&server_ctx});
    defer th.join();

    var url_buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1/chat/completions", .{port});
    var http = @import("../http/HttpClient.zig").HttpClient.init(allocator, std.testing.io, 1, 5000);
    defer http.deinit();
    var provider = AiProvider.init(allocator, &http, url, "Bearer sk-mock", "mock-model");

    // Real chain: provider.chat (HTTP) → llmJson parse → policy decision.
    var policy_ctx = LlmPolicyCtx{ .provider = &provider };
    var ctx = SkillContext{ .allocator = allocator, .userdata = &policy_ctx };
    var note: []const u8 = "";
    const decision = try llmApprove(allocator, &ctx, "order-1", 100, 0, "ops", "", &note);
    defer if (note.len > 0) allocator.free(note);
    try std.testing.expectEqual(ports.ApprovalDecision.approved, decision);
    try std.testing.expectEqualStrings("ok by mock", note);
}

// The map refuses the field only when it cannot grow; the key copy built as
// the `put` argument used to be stranded on exactly that failure.
test "putOwned hands back its key copy at every allocation point (OOM scan)" {
    const allocator = std.testing.allocator;

    const Scan = struct {
        fn run(a: std.mem.Allocator) !void {
            var map = std.json.ObjectMap{};
            defer freeValue(a, .{ .object = map });
            try putOwned(&map, a, "k", .{ .integer = 7 });
            try std.testing.expectEqual(@as(i64, 7), map.get("k").?.integer);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{});
}

test "deepCopyJson frees partial arrays on OOM, handles number_string safely, and bounds depth" {
    const allocator = std.testing.allocator;

    // OOM scan on nested array of strings/objects: previously leaked already-copied
    // elements and stranded the inline copy when `Array.append` failed.
    const Scan = struct {
        fn run(a: std.mem.Allocator) !void {
            var parsed = try std.json.parseFromSlice(
                std.json.Value,
                a,
                "{\"items\":[\"alpha\",\"beta\",{\"k\":\"gamma\"}]}",
                .{},
            );
            defer parsed.deinit();
            const copy = try deepCopyJson(a, parsed.value);
            defer freeValue(a, copy);
            try std.testing.expectEqual(@as(usize, 3), copy.object.get("items").?.array.items.len);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{});

    // `.number_string` borrows its backing slice; `deepCopyJson` must convert
    // it to a finite `.float` so freeing the original slice never leaves a UAF.
    {
        const backing = try allocator.dupe(u8, "999999999999999999999999999999");
        const copy = try deepCopyJson(allocator, .{ .number_string = backing });
        allocator.free(backing);
        defer freeValue(allocator, copy);
        try std.testing.expect(copy == .float);
        try std.testing.expect(std.math.isFinite(copy.float));
    }

    // Overflowing `.number_string` and non-finite `.float` fail closed.
    try std.testing.expectError(error.MalformedLlmResponse, deepCopyJson(allocator, .{ .number_string = "1e500" }));
    try std.testing.expectError(error.MalformedLlmResponse, deepCopyJson(allocator, .{ .float = std.math.inf(f64) }));

    // Excessive nesting returns JsonTooDeep instead of overflowing the stack.
    {
        var deep_buf: [256]u8 = undefined;
        const depth = max_json_depth + 2;
        @memset(deep_buf[0..depth], '[');
        @memset(deep_buf[depth .. depth * 2], ']');
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, deep_buf[0 .. depth * 2], .{});
        defer parsed.deinit();
        try std.testing.expectError(error.JsonTooDeep, deepCopyJson(allocator, parsed.value));
    }
}
