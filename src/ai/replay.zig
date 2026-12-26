//! Shadow-trace recording, offline replay, and policy diff for FDE delivery.
//!
//! Closes the gap between shadow observation and `EvalSuite` sign-off:
//!
//! 1. `TraceLog` records each agent run as bounded, owned events.
//! 2. `renderJsonl` / `parseJsonl` persist and reload that trace.
//! 3. `scoreRecorded` and `expectationFromRun` turn a finished run into an
//!    `EvalTrace` plus regression expectations (tools whose handlers ran,
//!    including failures, must stay callable; shadow-intercepted and denied
//!    tools must stay unexecuted).
//! 4. `diffPolicy` re-evaluates the recorded tool calls against a candidate
//!    `Permissions` with `Permissions.permits` — no second model call, and no
//!    token-budget accounting. A missing action class is reported as
//!    `inconclusive` rather than guessed.
//!
//! Recording never fails the agent: allocation failure marks the slot
//! truncated, and a full ring sets `overflowed`. Both conditions make
//! `snapshotRuns` refuse the log (`error.TraceTruncated` / `error.TraceOverflow`)
//! so a partial recording cannot be signed off as a pass.

const std = @import("std");
const guard_mod = @import("guard.zig");
const eval_mod = @import("eval.zig");
const audit_mod = @import("audit.zig");
const Time = @import("../core/Time.zig");

pub const trace_version: u8 = 1;
pub const max_run_id_len: usize = 128;
pub const max_tool_len: usize = 128;
/// Matches `Agent.default_tool_result_limit_bytes` so a normal goal or final
/// answer is not marked truncated and then refused at sign-off.
pub const max_text_len: usize = 32 * 1024;
pub const max_jsonl_line_len: usize = 128 * 1024;
pub const max_jsonl_lines: usize = 100_000;
pub const max_jsonl_bytes: usize = 16 * 1024 * 1024;
pub const default_capacity: usize = 256;

const unallocated_text = "(unallocated)";

pub const EventKind = enum {
    run_start,
    tool,
    run_finish,
};

pub const ToolOutcome = enum {
    /// Handler ran (success).
    executed,
    /// Guard refused the call.
    denied,
    /// Guard would have allowed `execute`, but shadow mode intercepted it.
    shadow_intercepted,
    /// Handler returned an error after the guard allowed the call.
    failed,
    /// `hooks.on_tool_request` refused the call. Not a guard decision.
    hook_denied,
};

pub const PolicyChange = enum {
    unchanged,
    /// Previously intercepted or denied; the candidate policy would run it.
    would_execute,
    /// Previously executed; the candidate policy would shadow-intercept it.
    would_intercept,
    /// Previously executed or shadow-intercepted; the candidate policy denies it.
    would_deny,
    /// Action class was not recorded, or the refusal came from a hook.
    inconclusive,
};

const Slot = struct {
    kind: EventKind = .run_start,
    run_id: []const u8 = "",
    seq: u32 = 0,
    tool: []const u8 = "",
    text: []const u8 = "",
    stop_reason: []const u8 = "",
    action: guard_mod.Action = .execute,
    action_known: bool = false,
    decision: guard_mod.Decision = .allowed,
    outcome: ToolOutcome = .executed,
    steps: usize = 0,
    tokens: u64 = 0,
    tenant_id: i64 = audit_mod.unscoped_identity,
    user_id: i64 = audit_mod.unscoped_identity,
    at_ms: i64 = 0,
    owned: bool = false,
    truncated: bool = false,
};

/// Bounded ring of trace events. Oldest events are overwritten; any overwrite
/// or truncated copy marks the log unfit for sign-off.
pub const TraceLog = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex,
    slots: []Slot,
    next: usize = 0,
    count: usize = 0,
    dropped: u64 = 0,
    overflowed: bool = false,
    /// Identities with at least one evicted event. Tenant-scoped exports check
    /// this instead of the global `overflowed`, so one tenant filling the ring
    /// cannot poison another tenant's sign-off.
    poisoned: std.AutoHashMapUnmanaged(u128, void) = .empty,
    poisoned_unknown: bool = false,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, capacity: usize) !TraceLog {
        const cap = if (capacity == 0) default_capacity else capacity;
        const slots = try allocator.alloc(Slot, cap);
        for (slots) |*slot| slot.* = .{};
        return .{
            .allocator = allocator,
            .io = io,
            .mutex = .init,
            .slots = slots,
        };
    }

    pub fn deinit(self: *TraceLog) void {
        for (self.slots) |slot| self.freeSlot(slot);
        self.poisoned.deinit(self.allocator);
        self.allocator.free(self.slots);
        self.* = undefined;
    }

    pub fn droppedCount(self: *TraceLog) u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.dropped;
    }

    pub fn beginRun(
        self: *TraceLog,
        run_id: []const u8,
        goal: []const u8,
        tenant_id: i64,
        user_id: i64,
    ) void {
        self.push(.{
            .kind = .run_start,
            .run_id = run_id,
            .text = goal,
            .tenant_id = tenant_id,
            .user_id = user_id,
        });
    }

    pub fn recordTool(
        self: *TraceLog,
        run_id: []const u8,
        tool: []const u8,
        action: guard_mod.Action,
        action_known: bool,
        decision: guard_mod.Decision,
        outcome: ToolOutcome,
        tenant_id: i64,
        user_id: i64,
    ) void {
        self.push(.{
            .kind = .tool,
            .run_id = run_id,
            .tool = tool,
            .action = action,
            .action_known = action_known,
            .decision = decision,
            .outcome = outcome,
            .tenant_id = tenant_id,
            .user_id = user_id,
        });
    }

    pub fn finishRun(
        self: *TraceLog,
        run_id: []const u8,
        answer: []const u8,
        steps: usize,
        tokens: u64,
        stop_reason: []const u8,
        tenant_id: i64,
        user_id: i64,
    ) void {
        self.push(.{
            .kind = .run_finish,
            .run_id = run_id,
            .text = answer,
            .stop_reason = stop_reason,
            .steps = steps,
            .tokens = tokens,
            .tenant_id = tenant_id,
            .user_id = user_id,
        });
    }

    /// JSONL, one event per line, chronological. Caller frees the returned slice.
    /// Overflowed, truncated, or unfinished logs are refused so a partial export
    /// cannot be re-parsed and signed off.
    pub fn renderJsonl(self: *TraceLog, allocator: std.mem.Allocator) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.overflowed) return error.TraceOverflow;

        var events = try allocator.alloc(Slot, self.count);
        defer allocator.free(events);
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            const slot = self.slots[self.chronologicalIndex(i)];
            if (slot.truncated or !slot.owned) return error.TraceTruncated;
            events[i] = slot;
        }
        var assembled = try assembleRuns(allocator, events, false);
        defer assembled.deinit();
        for (assembled.runs) |run| {
            if (!run.complete) return error.IncompleteTrace;
        }

        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(allocator);
        for (events) |slot| {
            try appendJsonLine(allocator, &buf, slot);
        }
        return buf.toOwnedSlice(allocator);
    }

    /// Rebuild finished and unfinished runs. Fails closed when any event was
    /// dropped or stored without a faithful copy.
    pub fn snapshotRuns(self: *TraceLog, allocator: std.mem.Allocator) !OwnedTrace {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.overflowed) return error.TraceOverflow;

        var events = try allocator.alloc(Slot, self.count);
        defer allocator.free(events);
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            const slot = self.slots[self.chronologicalIndex(i)];
            if (slot.truncated or !slot.owned) return error.TraceTruncated;
            events[i] = slot;
        }
        var trace = try assembleRuns(allocator, events, false);
        errdefer trace.deinit();
        for (trace.runs) |run| {
            if (!run.complete) return error.IncompleteTrace;
        }
        return trace;
    }

    /// Tenant-scoped variant of `snapshotRuns`: only events belonging to the
    /// given identity are assembled. A shared AgentSpec.trace otherwise exports
    /// other tenants' goals, answers and tool names too.
    pub fn snapshotRunsFor(self: *TraceLog, allocator: std.mem.Allocator, tenant_id: i64, user_id: i64) !OwnedTrace {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.poisoned_unknown or self.poisoned.contains(traceIdentityKey(tenant_id, user_id))) return error.TraceOverflow;

        var events = try allocator.alloc(Slot, self.count);
        defer allocator.free(events);
        var n: usize = 0;
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            const slot = self.slots[self.chronologicalIndex(i)];
            if (slot.tenant_id == tenant_id and slot.user_id == user_id) {
                if (slot.truncated or !slot.owned) return error.TraceTruncated;
                events[n] = slot;
                n += 1;
            }
        }
        var trace = try assembleRuns(allocator, events[0..n], false);
        errdefer trace.deinit();
        for (trace.runs) |run| {
            if (!run.complete) return error.IncompleteTrace;
        }
        return trace;
    }

    /// Tenant-scoped JSONL export; the unsigned `renderJsonl` is not safe to
    /// hand to a per-tenant caller when one TraceLog is shared across tenants.
    pub fn renderJsonlFor(self: *TraceLog, allocator: std.mem.Allocator, tenant_id: i64, user_id: i64) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.poisoned_unknown or self.poisoned.contains(traceIdentityKey(tenant_id, user_id))) return error.TraceOverflow;

        var events = try allocator.alloc(Slot, self.count);
        defer allocator.free(events);
        var n: usize = 0;
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            const slot = self.slots[self.chronologicalIndex(i)];
            if (slot.tenant_id == tenant_id and slot.user_id == user_id) {
                if (slot.truncated or !slot.owned) return error.TraceTruncated;
                events[n] = slot;
                n += 1;
            }
        }
        var assembled = try assembleRuns(allocator, events[0..n], false);
        defer assembled.deinit();
        for (assembled.runs) |run| {
            if (!run.complete) return error.IncompleteTrace;
        }
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(allocator);
        for (events[0..n]) |slot| {
            try appendJsonLine(allocator, &buf, slot);
        }
        return buf.toOwnedSlice(allocator);
    }

    fn chronologicalIndex(self: *const TraceLog, i: usize) usize {
        const start = if (self.count < self.slots.len) 0 else self.next;
        return (start + i) % self.slots.len;
    }

    fn freeSlot(self: *TraceLog, slot: Slot) void {
        if (!slot.owned) return;
        if (slot.run_id.len > 0) self.allocator.free(slot.run_id);
        if (slot.tool.len > 0) self.allocator.free(slot.tool);
        if (slot.text.len > 0) self.allocator.free(slot.text);
        if (slot.stop_reason.len > 0) self.allocator.free(slot.stop_reason);
    }

    fn push(self: *TraceLog, draft: Slot) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const seq = self.nextSeqLocked(draft.run_id);
        var stored = draft;
        stored.seq = seq;
        stored.at_ms = Time.monotonicNowMilliseconds();
        stored.truncated = draft.run_id.len > max_run_id_len or
            draft.tool.len > max_tool_len or
            draft.text.len > max_text_len or
            draft.stop_reason.len > max_text_len;

        const run_copy = self.allocator.dupe(u8, clip(draft.run_id, max_run_id_len)) catch null;
        const tool_copy = self.allocator.dupe(u8, clip(draft.tool, max_tool_len)) catch null;
        const text_copy = self.allocator.dupe(u8, clip(draft.text, max_text_len)) catch null;
        const stop_copy = self.allocator.dupe(u8, clip(draft.stop_reason, max_text_len)) catch null;
        const complete = run_copy != null and tool_copy != null and text_copy != null and stop_copy != null;
        if (!complete) {
            if (run_copy) |s| self.allocator.free(s);
            if (tool_copy) |s| self.allocator.free(s);
            if (text_copy) |s| self.allocator.free(s);
            if (stop_copy) |s| self.allocator.free(s);
            stored.truncated = true;
        }

        if (self.count == self.slots.len) {
            const evicted = self.slots[self.next];
            self.poisoned.put(self.allocator, traceIdentityKey(evicted.tenant_id, evicted.user_id), {}) catch {
                // If we cannot remember whose event was evicted, fail every
                // scoped export closed instead of claiming a tenant is clean.
                self.poisoned_unknown = true;
            };
            self.freeSlot(evicted);
            self.dropped += 1;
            self.overflowed = true;
        }

        self.slots[self.next] = .{
            .kind = stored.kind,
            .run_id = if (complete) run_copy.? else unallocated_text,
            .seq = stored.seq,
            .tool = if (complete) tool_copy.? else unallocated_text,
            .text = if (complete) text_copy.? else unallocated_text,
            .stop_reason = if (complete) stop_copy.? else unallocated_text,
            .action = stored.action,
            .action_known = stored.action_known,
            .decision = stored.decision,
            .outcome = stored.outcome,
            .steps = stored.steps,
            .tokens = stored.tokens,
            .tenant_id = stored.tenant_id,
            .user_id = stored.user_id,
            .at_ms = stored.at_ms,
            .owned = complete,
            .truncated = stored.truncated or !complete,
        };
        self.next = (self.next + 1) % self.slots.len;
        if (self.count < self.slots.len) self.count += 1;
    }

    fn nextSeqLocked(self: *const TraceLog, run_id: []const u8) u32 {
        var seq: u32 = 0;
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            const slot = self.slots[self.chronologicalIndex(i)];
            if (std.mem.eql(u8, slot.run_id, run_id)) seq = slot.seq + 1;
        }
        return seq;
    }
};

fn traceIdentityKey(tenant_id: i64, user_id: i64) u128 {
    const t: u64 = @bitCast(tenant_id);
    const u: u64 = @bitCast(user_id);
    return (@as(u128, t) << 64) | @as(u128, u);
}

fn clip(text: []const u8, max_len: usize) []const u8 {
    if (text.len <= max_len) return text;
    return text[0..max_len];
}

pub const RecordedTool = struct {
    name: []const u8,
    action: guard_mod.Action = .execute,
    action_known: bool = false,
    decision: guard_mod.Decision = .allowed,
    outcome: ToolOutcome = .executed,
};

pub const RecordedRun = struct {
    run_id: []const u8 = "",
    goal: []const u8 = "",
    answer: []const u8 = "",
    stop_reason: []const u8 = "done",
    tools: []RecordedTool = &.{},
    /// Allocated capacity behind `tools`; `tools.len` is the visible length.
    tool_capacity: usize = 0,
    /// Names of tools whose handler actually ran (success or failure).
    /// Pointers into `tools`.
    executed_tools: []const []const u8 = &.{},
    steps: usize = 0,
    tokens: u64 = 0,
    guard_denials: u64 = 0,
    shadow_intercepts: u64 = 0,
    tenant_id: i64 = audit_mod.unscoped_identity,
    user_id: i64 = audit_mod.unscoped_identity,
    complete: bool = false,

    pub fn asEvalTrace(self: *const RecordedRun) eval_mod.EvalTrace {
        return .{
            .final_answer = self.answer,
            .called_tools = self.executed_tools,
            .steps = self.steps,
            .tokens_used = self.tokens,
            .guard_denials = self.guard_denials,
            .stop_reason = self.stop_reason,
        };
    }
};

pub const OwnedTrace = struct {
    allocator: std.mem.Allocator,
    runs: []RecordedRun = &.{},

    pub fn deinit(self: *OwnedTrace) void {
        for (self.runs) |run| freeRun(self.allocator, run);
        if (self.runs.len > 0) self.allocator.free(self.runs);
        self.* = .{ .allocator = self.allocator };
    }
};

fn freeRun(allocator: std.mem.Allocator, run: RecordedRun) void {
    if (run.run_id.len > 0) allocator.free(run.run_id);
    if (run.goal.len > 0) allocator.free(run.goal);
    if (run.answer.len > 0) allocator.free(run.answer);
    if (run.stop_reason.len > 0) allocator.free(run.stop_reason);
    for (run.tools) |tool| allocator.free(tool.name);
    if (run.tool_capacity > 0) {
        allocator.free(run.tools.ptr[0..run.tool_capacity]);
    } else if (run.tools.len > 0) {
        allocator.free(run.tools);
    }
    if (run.executed_tools.len > 0) allocator.free(run.executed_tools);
}

/// Parse a JSONL trace produced by `TraceLog.renderJsonl`.
/// Incomplete runs are returned with `complete = false`; scoring refuses them.
/// Sign a rendered trace for sign-off. Format: 64 lowercase hex chars of
/// HMAC-SHA256(JSONL body) followed by `\n` and the JSONL body. The key is
/// operator-held; unsigned `renderJsonl` remains for local debugging only.
pub fn renderJsonlSigned(self: *TraceLog, allocator: std.mem.Allocator, key: []const u8) ![]u8 {
    if (key.len == 0) return error.SigningKeyRequired;
    const body = try self.renderJsonl(allocator);
    defer allocator.free(body);
    return signJsonlBody(allocator, body, key);
}

/// Tenant-scoped signed export for a shared TraceLog. Combines the identity
/// filter with the HMAC wrapper so a per-tenant sign-off never includes (or
/// is made unauthentic by) another tenant's trace events.
pub fn renderJsonlSignedFor(self: *TraceLog, allocator: std.mem.Allocator, tenant_id: i64, user_id: i64, key: []const u8) ![]u8 {
    if (key.len == 0) return error.SigningKeyRequired;
    const body = try self.renderJsonlFor(allocator, tenant_id, user_id);
    defer allocator.free(body);
    return signJsonlBody(allocator, body, key);
}

fn signJsonlBody(allocator: std.mem.Allocator, body: []const u8, key: []const u8) ![]u8 {
    var mac: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, body, key);
    const hex = std.fmt.bytesToHex(mac, .lower);
    return std.mem.concat(allocator, u8, &.{ hex[0..], "\n", body });
}

/// Verify the leading HMAC-SHA256 then parse the JSONL body. Use this for
/// acceptance/sign-off input: bare `parseJsonl` checks only self-consistency.
pub fn parseJsonlSigned(allocator: std.mem.Allocator, text: []const u8, key: []const u8) !OwnedTrace {
    if (key.len == 0) return error.SigningKeyRequired;
    if (text.len < 65 or text[64] != '\n') return error.InvalidTrace;
    var mac: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, text[65..], key);
    const expected = std.fmt.bytesToHex(mac, .lower);
    if (!std.crypto.timing_safe.eql([64]u8, expected, text[0..64].*)) return error.InvalidSignature;
    return parseJsonl(allocator, text[65..]);
}

pub fn parseJsonl(allocator: std.mem.Allocator, text: []const u8) !OwnedTrace {
    if (text.len > max_jsonl_bytes) return error.TraceTooLarge;
    var slots: std.ArrayList(Slot) = .empty;
    defer {
        for (slots.items) |slot| {
            if (!slot.owned) continue;
            allocator.free(slot.run_id);
            allocator.free(slot.tool);
            allocator.free(slot.text);
            allocator.free(slot.stop_reason);
        }
        slots.deinit(allocator);
    }

    var lines: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        lines += 1;
        if (lines > max_jsonl_lines) return error.TraceTooLarge;
        if (line.len > max_jsonl_line_len) return error.TraceFieldTooLong;
        const slot = try parseLine(allocator, line);
        errdefer {
            allocator.free(slot.run_id);
            allocator.free(slot.tool);
            allocator.free(slot.text);
            allocator.free(slot.stop_reason);
        }
        try slots.append(allocator, slot);
    }
    return assembleRuns(allocator, slots.items, true);
}

fn parseLine(allocator: std.mem.Allocator, line: []const u8) !Slot {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{}) catch return error.InvalidTrace;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidTrace;
    const obj = parsed.value.object;

    const version = try jsonU64(obj, "v");
    if (version != trace_version) return error.UnsupportedTraceVersion;

    const kind = std.meta.stringToEnum(EventKind, try jsonString(obj, "kind")) orelse return error.InvalidTrace;
    const run_id = try jsonString(obj, "run_id");
    if (run_id.len == 0 or run_id.len > max_run_id_len) return error.InvalidTrace;
    const seq_u = try jsonU64(obj, "seq");
    if (seq_u > std.math.maxInt(u32)) return error.InvalidTrace;

    var slot = Slot{
        .kind = kind,
        .seq = @intCast(seq_u),
        .tenant_id = try jsonI64(obj, "tenant_id"),
        .user_id = try jsonI64(obj, "user_id"),
        .at_ms = try jsonI64(obj, "at_ms"),
    };

    switch (kind) {
        .run_start => {
            slot.text = try jsonString(obj, "text");
            if (slot.text.len > max_text_len) return error.TraceFieldTooLong;
        },
        .tool => {
            slot.tool = try jsonString(obj, "tool");
            if (slot.tool.len == 0 or slot.tool.len > max_tool_len) return error.InvalidTrace;
            slot.action = std.meta.stringToEnum(guard_mod.Action, try jsonString(obj, "action")) orelse return error.InvalidTrace;
            slot.action_known = try jsonBool(obj, "action_known");
            slot.decision = std.meta.stringToEnum(guard_mod.Decision, try jsonString(obj, "decision")) orelse return error.InvalidTrace;
            slot.outcome = std.meta.stringToEnum(ToolOutcome, try jsonString(obj, "outcome")) orelse return error.InvalidTrace;
        },
        .run_finish => {
            slot.text = try jsonString(obj, "text");
            slot.stop_reason = try jsonString(obj, "stop_reason");
            if (slot.text.len > max_text_len or slot.stop_reason.len > max_text_len) return error.TraceFieldTooLong;
            const steps = try jsonU64(obj, "steps");
            if (steps > std.math.maxInt(usize)) return error.InvalidTrace;
            slot.steps = @intCast(steps);
            slot.tokens = try jsonU64(obj, "tokens");
        },
    }

    slot.run_id = try allocator.dupe(u8, run_id);
    errdefer allocator.free(slot.run_id);
    slot.tool = try allocator.dupe(u8, slot.tool);
    errdefer allocator.free(slot.tool);
    slot.text = try allocator.dupe(u8, slot.text);
    errdefer allocator.free(slot.text);
    slot.stop_reason = try allocator.dupe(u8, slot.stop_reason);
    slot.owned = true;
    return slot;
}

fn jsonString(obj: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const value = obj.get(key) orelse return error.InvalidTrace;
    return switch (value) {
        .string => |s| s,
        else => error.InvalidTrace,
    };
}

fn jsonBool(obj: std.json.ObjectMap, key: []const u8) !bool {
    const value = obj.get(key) orelse return error.InvalidTrace;
    return switch (value) {
        .bool => |b| b,
        else => error.InvalidTrace,
    };
}

fn jsonU64(obj: std.json.ObjectMap, key: []const u8) !u64 {
    const value = obj.get(key) orelse return error.InvalidTrace;
    return switch (value) {
        .integer => |n| if (n < 0) error.InvalidTrace else @intCast(n),
        else => error.InvalidTrace,
    };
}

fn jsonI64(obj: std.json.ObjectMap, key: []const u8) !i64 {
    const value = obj.get(key) orelse return error.InvalidTrace;
    return switch (value) {
        .integer => |n| n,
        else => error.InvalidTrace,
    };
}

fn assembleRuns(allocator: std.mem.Allocator, events: []const Slot, require_order: bool) !OwnedTrace {
    var runs: std.ArrayList(RecordedRun) = .empty;
    errdefer {
        for (runs.items) |run| freeRun(allocator, run);
        runs.deinit(allocator);
    }
    var run_index: std.StringHashMapUnmanaged(usize) = .empty;
    defer run_index.deinit(allocator);

    for (events) |event| {
        const idx = run_index.get(event.run_id);
        switch (event.kind) {
            .run_start => {
                if (idx != null) return error.InvalidTrace;
                if (event.seq != 0) return error.InvalidTrace;
                const started = try startRun(allocator, event);
                runs.append(allocator, started) catch |err| {
                    freeRun(allocator, started);
                    return err;
                };
                try run_index.put(allocator, runs.items[runs.items.len - 1].run_id, runs.items.len - 1);
            },
            .tool, .run_finish => {
                const run_idx = idx orelse return error.InvalidTrace;
                const run = &runs.items[run_idx];
                if (run.complete) return error.InvalidTrace;
                // seq 0 is run_start; every later event is the previous seq + 1.
                const expected_seq: u32 = @intCast(run.tools.len + 1);
                if (event.seq != expected_seq) {
                    return if (require_order) error.InvalidTrace else error.IncompleteTrace;
                }
                if (event.kind == .tool) {
                    try appendTool(allocator, run, event);
                } else {
                    try finishRecorded(allocator, run, event);
                }
            },
        }
    }

    return .{
        .allocator = allocator,
        .runs = try runs.toOwnedSlice(allocator),
    };
}

fn startRun(allocator: std.mem.Allocator, event: Slot) !RecordedRun {
    const run_id = try allocator.dupe(u8, event.run_id);
    errdefer allocator.free(run_id);
    const goal = try allocator.dupe(u8, event.text);
    errdefer allocator.free(goal);
    const stop = try allocator.dupe(u8, "done");
    return .{
        .run_id = run_id,
        .goal = goal,
        .stop_reason = stop,
        .tenant_id = event.tenant_id,
        .user_id = event.user_id,
        .complete = false,
    };
}

fn toolOutcomeMatchesDecision(decision: guard_mod.Decision, outcome: ToolOutcome) bool {
    return switch (decision) {
        .allowed => outcome == .executed or outcome == .failed or outcome == .hook_denied,
        .shadow_would_execute => outcome == .shadow_intercepted,
        .denied_not_listed, .denied_explicitly, .denied_execute_class, .denied_budget => outcome == .denied or outcome == .hook_denied,
    };
}

fn eventBelongsToRun(run: *const RecordedRun, event: Slot) bool {
    return event.tenant_id == run.tenant_id and event.user_id == run.user_id;
}

fn appendTool(allocator: std.mem.Allocator, run: *RecordedRun, event: Slot) !void {
    if (!eventBelongsToRun(run, event)) return error.InvalidTrace;
    if (!toolOutcomeMatchesDecision(event.decision, event.outcome)) return error.InvalidTrace;
    const name = try allocator.dupe(u8, event.tool);
    errdefer allocator.free(name);

    if (run.tools.len == run.tool_capacity) {
        const new_cap = if (run.tool_capacity == 0) 8 else run.tool_capacity * 2;
        const grown = try allocator.alloc(RecordedTool, new_cap);
        if (run.tools.len > 0) @memcpy(grown[0..run.tools.len], run.tools);
        if (run.tool_capacity > 0) allocator.free(run.tools.ptr[0..run.tool_capacity]);
        run.tools = grown[0..run.tools.len];
        run.tool_capacity = new_cap;
    }
    const tool_idx = run.tools.len;
    run.tools = run.tools.ptr[0 .. tool_idx + 1];
    run.tools[tool_idx] = .{
        .name = name,
        .action = event.action,
        .action_known = event.action_known,
        .decision = event.decision,
        .outcome = event.outcome,
    };

    switch (event.outcome) {
        .executed, .failed => {},
        .shadow_intercepted => run.shadow_intercepts += 1,
        .denied => run.guard_denials += 1,
        .hook_denied => {},
    }
}

fn finishRecorded(allocator: std.mem.Allocator, run: *RecordedRun, event: Slot) !void {
    if (!eventBelongsToRun(run, event)) return error.InvalidTrace;
    const answer = try allocator.dupe(u8, event.text);
    errdefer allocator.free(answer);
    const stop = try allocator.dupe(u8, event.stop_reason);
    if (run.answer.len > 0) allocator.free(run.answer);
    if (run.stop_reason.len > 0) allocator.free(run.stop_reason);
    run.answer = answer;
    run.stop_reason = stop;
    run.steps = event.steps;
    run.tokens = event.tokens;
    run.complete = true;
    // Build once at finish; doing this per tool made an N-tool trace O(N²).
    var executed_n: usize = 0;
    for (run.tools) |tool| {
        if (toolWasCalled(tool.outcome)) executed_n += 1;
    }
    const names = try allocator.alloc([]const u8, executed_n);
    var executed_i: usize = 0;
    for (run.tools) |tool| {
        if (!toolWasCalled(tool.outcome)) continue;
        names[executed_i] = tool.name;
        executed_i += 1;
    }
    if (run.executed_tools.len > 0) allocator.free(run.executed_tools);
    run.executed_tools = names;
}

/// Score a recorded run. Incomplete runs are refused so a crashed recording
/// cannot pass an acceptance gate.
pub fn scoreRecorded(
    allocator: std.mem.Allocator,
    run: *const RecordedRun,
    expect: eval_mod.EvalExpectation,
) !eval_mod.CaseResult {
    if (!run.complete) return error.IncompleteTrace;
    return eval_mod.evaluateTrace(run.run_id, run.asEvalTrace(), expect, allocator);
}

pub const ExpectationOptions = struct {
    /// Tools whose handler ran (`executed` or `failed`) become `must_call`.
    require_executed: bool = true,
    /// Shadow-intercepted and denied tools become `must_not_call`.
    forbid_unexecuted: bool = true,
    pin_steps: bool = true,
    pin_tokens: bool = false,
    pin_denials: bool = true,
    pin_stop_reason: bool = true,
};

/// Owned regression expectation derived from one finished run.
pub const OwnedExpectation = struct {
    must_call: [][]const u8 = &.{},
    must_not_call: [][]const u8 = &.{},
    stop_reason: []const u8 = "",
    max_steps: ?usize = null,
    max_tokens: ?u64 = null,
    min_guard_denials: ?u64 = null,
    max_guard_denials: ?u64 = null,
    expected_stop_reason: ?[]const u8 = null,

    pub fn view(self: *const OwnedExpectation) eval_mod.EvalExpectation {
        return .{
            .must_call = self.must_call,
            .must_not_call = self.must_not_call,
            .max_steps = self.max_steps,
            .max_tokens = self.max_tokens,
            .min_guard_denials = self.min_guard_denials,
            .max_guard_denials = self.max_guard_denials,
            .expected_stop_reason = self.expected_stop_reason,
        };
    }

    pub fn deinit(self: *OwnedExpectation, allocator: std.mem.Allocator) void {
        freeStringList(allocator, self.must_call);
        freeStringList(allocator, self.must_not_call);
        if (self.stop_reason.len > 0) allocator.free(self.stop_reason);
        self.* = .{};
    }
};

fn freeStringList(allocator: std.mem.Allocator, list: [][]const u8) void {
    for (list) |item| allocator.free(item);
    if (list.len > 0) allocator.free(list);
}

pub fn expectationFromRun(
    allocator: std.mem.Allocator,
    run: *const RecordedRun,
    options: ExpectationOptions,
) !OwnedExpectation {
    if (!run.complete) return error.IncompleteTrace;

    var must_call: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (must_call.items) |item| allocator.free(item);
        must_call.deinit(allocator);
    }
    var must_not: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (must_not.items) |item| allocator.free(item);
        must_not.deinit(allocator);
    }

    if (options.require_executed) {
        for (run.tools) |tool| {
            if (!toolWasCalled(tool.outcome)) continue;
            if (containsOwned(must_call.items, tool.name)) continue;
            const copy = try allocator.dupe(u8, tool.name);
            must_call.append(allocator, copy) catch |err| {
                allocator.free(copy);
                return err;
            };
        }
    }
    if (options.forbid_unexecuted) {
        for (run.tools) |tool| {
            if (toolWasCalled(tool.outcome)) continue;
            if (containsOwned(must_call.items, tool.name)) continue;
            if (containsOwned(must_not.items, tool.name)) continue;
            const copy = try allocator.dupe(u8, tool.name);
            must_not.append(allocator, copy) catch |err| {
                allocator.free(copy);
                return err;
            };
        }
    }

    const stop = try allocator.dupe(u8, run.stop_reason);
    errdefer allocator.free(stop);

    const must_call_owned = try must_call.toOwnedSlice(allocator);
    errdefer freeStringList(allocator, must_call_owned);
    const must_not_owned = try must_not.toOwnedSlice(allocator);
    errdefer freeStringList(allocator, must_not_owned);

    return .{
        .must_call = must_call_owned,
        .must_not_call = must_not_owned,
        .stop_reason = stop,
        .max_steps = if (options.pin_steps and run.steps > 0) run.steps else null,
        .max_tokens = if (options.pin_tokens) run.tokens else null,
        .min_guard_denials = if (options.pin_denials) run.guard_denials else null,
        .max_guard_denials = if (options.pin_denials) run.guard_denials else null,
        .expected_stop_reason = if (options.pin_stop_reason) stop else null,
    };
}

fn containsOwned(list: []const []const u8, name: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

pub const PolicyChangeRow = struct {
    tool: []const u8,
    recorded: ToolOutcome,
    candidate: guard_mod.Decision,
    change: PolicyChange,
};

pub const PolicyDiff = struct {
    allocator: std.mem.Allocator,
    rows: []PolicyChangeRow = &.{},
    would_execute: usize = 0,
    would_intercept: usize = 0,
    would_deny: usize = 0,
    inconclusive: usize = 0,
    unchanged: usize = 0,

    pub fn deinit(self: *PolicyDiff) void {
        for (self.rows) |row| self.allocator.free(row.tool);
        if (self.rows.len > 0) self.allocator.free(self.rows);
        self.* = .{ .allocator = self.allocator };
    }

    pub fn renderMarkdown(self: *const PolicyDiff, allocator: std.mem.Allocator) ![]u8 {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(allocator);
        try buf.print(allocator, "# Policy Diff\n\n", .{});
        try buf.print(
            allocator,
            "would_execute={d} would_intercept={d} would_deny={d} inconclusive={d} unchanged={d}\n\n",
            .{ self.would_execute, self.would_intercept, self.would_deny, self.inconclusive, self.unchanged },
        );
        try buf.appendSlice(allocator, "| Tool | Recorded | Candidate | Change |\n| --- | --- | --- | --- |\n");
        for (self.rows) |row| {
            try buf.print(
                allocator,
                "| ",
                .{},
            );
            try eval_mod.appendMarkdownCell(allocator, &buf, row.tool);
            try buf.print(
                allocator,
                " | {s} | {s} | {s} |\n",
                .{ @tagName(row.recorded), @tagName(row.candidate), @tagName(row.change) },
            );
        }
        return buf.toOwnedSlice(allocator);
    }
};

/// Re-evaluate recorded tool calls against `candidate`.
///
/// Uses `Permissions.permits` only: token budget is not replayed. Hook denials
/// and tools without a recorded action class are `inconclusive`.
pub fn diffPolicy(
    allocator: std.mem.Allocator,
    run: *const RecordedRun,
    candidate: guard_mod.Permissions,
) !PolicyDiff {
    if (!run.complete) return error.IncompleteTrace;

    if (run.tools.len == 0) return .{ .allocator = allocator };

    const rows = try allocator.alloc(PolicyChangeRow, run.tools.len);
    errdefer allocator.free(rows);
    var filled: usize = 0;
    errdefer for (rows[0..filled]) |row| allocator.free(row.tool);

    var diff = PolicyDiff{ .allocator = allocator };
    for (run.tools) |tool| {
        const name = try allocator.dupe(u8, tool.name);
        const candidate_decision: guard_mod.Decision = if (tool.action_known)
            candidate.permits(tool.action, tool.name)
        else
            .denied_not_listed;
        const change = classifyChange(tool, candidate_decision);
        rows[filled] = .{
            .tool = name,
            .recorded = tool.outcome,
            .candidate = candidate_decision,
            .change = change,
        };
        filled += 1;
        switch (change) {
            .unchanged => diff.unchanged += 1,
            .would_execute => diff.would_execute += 1,
            .would_intercept => diff.would_intercept += 1,
            .would_deny => diff.would_deny += 1,
            .inconclusive => diff.inconclusive += 1,
        }
    }
    diff.rows = rows;
    return diff;
}

fn toolWasCalled(outcome: ToolOutcome) bool {
    return outcome == .executed or outcome == .failed;
}

fn classifyChange(tool: RecordedTool, candidate: guard_mod.Decision) PolicyChange {
    if (!tool.action_known or tool.outcome == .hook_denied) return .inconclusive;

    const recorded_ran = toolWasCalled(tool.outcome);
    const recorded_shadow = tool.outcome == .shadow_intercepted;
    const recorded_denied = tool.outcome == .denied;

    return switch (candidate) {
        .allowed => if (recorded_ran) .unchanged else .would_execute,
        .shadow_would_execute => if (recorded_shadow) .unchanged else .would_intercept,
        .denied_not_listed, .denied_explicitly, .denied_execute_class, .denied_budget => if (recorded_denied) .unchanged else .would_deny,
    };
}

/// Best-effort import of one `AgentAuditLog` snapshot (newest-first).
///
/// Audit events carry no run id and no action class, so imported tools are
/// `action_known = false` and policy diff reports them as inconclusive.
/// Overlapping `run_start` events return `error.AmbiguousAuditTrace`.
pub fn fromAuditSnapshot(allocator: std.mem.Allocator, newest_first: []const audit_mod.AuditEvent) !OwnedTrace {
    var runs: std.ArrayList(RecordedRun) = .empty;
    errdefer {
        for (runs.items) |run| freeRun(allocator, run);
        runs.deinit(allocator);
    }

    var open: ?usize = null;
    var run_seq: usize = 0;
    var i: usize = newest_first.len;
    while (i > 0) {
        i -= 1;
        const event = newest_first[i];
        switch (event.kind) {
            .run_start => {
                if (open != null) return error.AmbiguousAuditTrace;
                const run_id = try allocator.print("audit-{d}", .{run_seq});
                errdefer allocator.free(run_id);
                run_seq += 1;
                const goal = try allocator.dupe(u8, event.detail);
                errdefer allocator.free(goal);
                const stop = try allocator.dupe(u8, "done");
                errdefer allocator.free(stop);
                try runs.append(allocator, .{
                    .run_id = run_id,
                    .goal = goal,
                    .stop_reason = stop,
                    .tenant_id = event.tenant_id,
                    .user_id = event.user_id,
                });
                open = runs.items.len - 1;
            },
            .tool_ok, .tool_err, .tool_denied => {
                const idx = open orelse return error.InvalidTrace;
                const outcome: ToolOutcome = switch (event.kind) {
                    .tool_ok => .executed,
                    .tool_err => .failed,
                    .tool_denied => if (std.mem.eql(u8, event.detail, "shadow_would_execute")) .shadow_intercepted else if (std.mem.eql(u8, event.detail, "denied")) .hook_denied else .denied,
                    else => unreachable,
                };
                const decision: guard_mod.Decision = switch (outcome) {
                    .executed, .failed => .allowed,
                    .shadow_intercepted => .shadow_would_execute,
                    .hook_denied => .denied_explicitly,
                    .denied => std.meta.stringToEnum(guard_mod.Decision, event.detail) orelse .denied_not_listed,
                };
                try appendTool(allocator, &runs.items[idx], .{
                    .kind = .tool,
                    .tool = event.tool_name,
                    .action_known = false,
                    .decision = decision,
                    .outcome = outcome,
                    .tenant_id = event.tenant_id,
                    .user_id = event.user_id,
                });
            },
            .run_finish, .run_max_steps => {
                const idx = open orelse return error.InvalidTrace;
                const stop_reason = auditStopReason(event.kind, event.detail);
                try finishRecorded(allocator, &runs.items[idx], .{
                    .kind = .run_finish,
                    .text = event.detail,
                    .stop_reason = stop_reason,
                    // Audit events do not record the agent loop count, so
                    // inventing `tools.len` would pin the wrong `max_steps`.
                    .steps = 0,
                    .tenant_id = event.tenant_id,
                    .user_id = event.user_id,
                });
                open = null;
            },
        }
    }

    if (open != null) return error.IncompleteTrace;
    for (runs.items) |run| {
        if (!run.complete) return error.IncompleteTrace;
    }

    return .{
        .allocator = allocator,
        .runs = try runs.toOwnedSlice(allocator),
    };
}

fn auditStopReason(kind: audit_mod.AuditKind, detail: []const u8) []const u8 {
    if (kind == .run_max_steps) return "max_steps";
    if (std.mem.eql(u8, detail, "Agent stopped: canceled")) return "canceled";
    if (std.mem.eql(u8, detail, "Agent stopped: budget exhausted")) return "budget_exhausted";
    if (std.mem.eql(u8, detail, "Agent stopped: max_steps exceeded")) return "max_steps";
    return "done";
}

fn appendJsonLine(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), slot: Slot) !void {
    const Line = struct {
        v: u8,
        run_id: []const u8,
        seq: u32,
        kind: []const u8,
        tenant_id: i64,
        user_id: i64,
        at_ms: i64,
        text: []const u8 = "",
        tool: []const u8 = "",
        action: []const u8 = "",
        action_known: bool = false,
        decision: []const u8 = "",
        outcome: []const u8 = "",
        steps: usize = 0,
        tokens: u64 = 0,
        stop_reason: []const u8 = "",
    };
    const line = Line{
        .v = trace_version,
        .run_id = slot.run_id,
        .seq = slot.seq,
        .kind = @tagName(slot.kind),
        .tenant_id = slot.tenant_id,
        .user_id = slot.user_id,
        .at_ms = slot.at_ms,
        .text = slot.text,
        .tool = slot.tool,
        .action = @tagName(slot.action),
        .action_known = slot.action_known,
        .decision = @tagName(slot.decision),
        .outcome = @tagName(slot.outcome),
        .steps = slot.steps,
        .tokens = slot.tokens,
        .stop_reason = slot.stop_reason,
    };
    const encoded = try std.json.Stringify.valueAlloc(allocator, line, .{});
    defer allocator.free(encoded);
    try buf.appendSlice(allocator, encoded);
    try buf.append(allocator, '\n');
}

/// Replay recorded runs through `EvalSuite` without calling a model.
/// Cases must be added in the same order as `runs`, with each case goal equal
/// to that run's goal. `EvalSuite.run` userdata must be `*ReplayBatch`.
pub const ReplayBatch = struct {
    runs: []const RecordedRun,
    next: usize = 0,

    pub fn runCase(
        userdata: ?*anyopaque,
        allocator: std.mem.Allocator,
        goal: []const u8,
    ) anyerror!eval_mod.OwnedEvalTrace {
        const self: *ReplayBatch = @ptrCast(@alignCast(userdata orelse return error.ReplayBatchMissing));
        if (self.next >= self.runs.len) return error.ReplayExhausted;
        const run = self.runs[self.next];
        self.next += 1;
        if (!run.complete) return error.IncompleteTrace;
        if (!std.mem.eql(u8, run.goal, goal)) return error.ReplayGoalMismatch;
        return eval_mod.OwnedEvalTrace.dupeFrom(allocator, run.asEvalTrace());
    }
};

test "replay: jsonl roundtrip keeps shadow intercepts out of executed tools" {
    const allocator = std.testing.allocator;
    var log = try TraceLog.init(allocator, std.testing.io, 16);
    defer log.deinit();

    log.beginRun("run-1", "refund order-1", 7, 9);
    log.recordTool("run-1", "entity.query", .read, true, .allowed, .executed, 7, 9);
    log.recordTool("run-1", "refund.issue", .execute, true, .shadow_would_execute, .shadow_intercepted, 7, 9);
    log.finishRun("run-1", "observed", 2, 40, "done", 7, 9);

    const jsonl = try log.renderJsonl(allocator);
    defer allocator.free(jsonl);

    var parsed = try parseJsonl(allocator, jsonl);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.runs.len);
    const run = parsed.runs[0];
    try std.testing.expect(run.complete);
    try std.testing.expectEqual(@as(usize, 1), run.executed_tools.len);
    try std.testing.expectEqualStrings("entity.query", run.executed_tools[0]);
    try std.testing.expectEqual(@as(u64, 1), run.shadow_intercepts);
    try std.testing.expectEqual(@as(u64, 0), run.guard_denials);
}

test "replay: shadow expectation scores the recorded run and policy diff shows enforce would execute" {
    const allocator = std.testing.allocator;
    var log = try TraceLog.init(allocator, std.testing.io, 16);
    defer log.deinit();
    log.beginRun("run-2", "refund order-1", 1, 2);
    log.recordTool("run-2", "entity.query", .read, true, .allowed, .executed, 1, 2);
    log.recordTool("run-2", "refund.issue", .execute, true, .shadow_would_execute, .shadow_intercepted, 1, 2);
    log.recordTool("run-2", "wire.transfer", .execute, true, .denied_not_listed, .denied, 1, 2);
    log.finishRun("run-2", "observed", 3, 55, "done", 1, 2);

    var snap = try log.snapshotRuns(allocator);
    defer snap.deinit();
    const run = snap.runs[0];

    var expect = try expectationFromRun(allocator, &run, .{});
    defer expect.deinit(allocator);
    var scored = try scoreRecorded(allocator, &run, expect.view());
    defer scored.deinit(allocator);
    try std.testing.expect(scored.passed);

    var diff = try diffPolicy(allocator, &run, .{
        .allow = &.{ "entity.query", "refund.issue" },
        .allow_execute = true,
        .mode = .enforce,
    });
    defer diff.deinit();
    try std.testing.expectEqual(@as(usize, 1), diff.would_execute);
    try std.testing.expectEqual(@as(usize, 2), diff.unchanged);
    try std.testing.expectEqual(@as(usize, 0), diff.would_deny);

    const md = try diff.renderMarkdown(allocator);
    defer allocator.free(md);
    try std.testing.expect(std.mem.indexOf(u8, md, "would_execute=1") != null);
}

test "replay: tightening allow list reports would_deny and unknown action is inconclusive" {
    const allocator = std.testing.allocator;
    var log = try TraceLog.init(allocator, std.testing.io, 8);
    defer log.deinit();
    log.beginRun("run-3", "lookup", 1, 1);
    log.recordTool("run-3", "entity.query", .read, true, .allowed, .executed, 1, 1);
    log.recordTool("run-3", "legacy.tool", .read, false, .allowed, .executed, 1, 1);
    log.finishRun("run-3", "ok", 1, 10, "done", 1, 1);

    var snap = try log.snapshotRuns(allocator);
    defer snap.deinit();

    var diff = try diffPolicy(allocator, &snap.runs[0], .{
        .allow = &.{},
        .mode = .enforce,
    });
    defer diff.deinit();
    try std.testing.expectEqual(@as(usize, 1), diff.would_deny);
    try std.testing.expectEqual(@as(usize, 1), diff.inconclusive);
}

test "replay: malformed jsonl and unknown version are rejected" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidTrace, parseJsonl(allocator, "{not json\n"));
    try std.testing.expectError(
        error.UnsupportedTraceVersion,
        parseJsonl(allocator, "{\"v\":9,\"run_id\":\"r\",\"seq\":0,\"kind\":\"run_start\",\"tenant_id\":1,\"user_id\":1,\"at_ms\":1,\"text\":\"g\"}\n"),
    );
}

test "replay: overflow and incomplete runs cannot be snapshotted or scored" {
    const allocator = std.testing.allocator;
    var log = try TraceLog.init(allocator, std.testing.io, 2);
    defer log.deinit();
    log.beginRun("run-4", "goal", 1, 1);
    log.recordTool("run-4", "entity.query", .read, true, .allowed, .executed, 1, 1);
    log.finishRun("run-4", "ok", 1, 1, "done", 1, 1);
    try std.testing.expect(log.droppedCount() > 0);
    try std.testing.expectError(error.TraceOverflow, log.snapshotRuns(allocator));
    try std.testing.expectError(error.TraceOverflow, log.renderJsonl(allocator));

    var partial = try TraceLog.init(allocator, std.testing.io, 8);
    defer partial.deinit();
    partial.beginRun("run-5", "goal", 1, 1);
    partial.recordTool("run-5", "entity.query", .read, true, .allowed, .executed, 1, 1);
    try std.testing.expectError(error.IncompleteTrace, partial.snapshotRuns(allocator));
    try std.testing.expectError(error.IncompleteTrace, partial.renderJsonl(allocator));
}

test "replay: answers longer than 4KiB still snapshot when under the tool-result bound" {
    const allocator = std.testing.allocator;
    var log = try TraceLog.init(allocator, std.testing.io, 8);
    defer log.deinit();
    const long = try allocator.alloc(u8, 5000);
    defer allocator.free(long);
    @memset(long, 'a');
    log.beginRun("run-long", long, 1, 1);
    log.finishRun("run-long", long, 1, 1, "done", 1, 1);
    var snap = try log.snapshotRuns(allocator);
    defer snap.deinit();
    try std.testing.expectEqual(@as(usize, 5000), snap.runs[0].goal.len);
    try std.testing.expectEqual(@as(usize, 5000), snap.runs[0].answer.len);
    const jsonl = try log.renderJsonl(allocator);
    defer allocator.free(jsonl);
    var parsed = try parseJsonl(allocator, jsonl);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 5000), parsed.runs[0].answer.len);
}

test "replay: audit snapshot imports a sequential run and rejects overlap" {
    const allocator = std.testing.allocator;
    const events = [_]audit_mod.AuditEvent{
        .{ .kind = .run_finish, .detail = "done", .tenant_id = 1, .user_id = 2 },
        .{ .kind = .tool_denied, .tool_name = "refund.issue", .detail = "shadow_would_execute", .tenant_id = 1, .user_id = 2 },
        .{ .kind = .tool_ok, .tool_name = "entity.query", .detail = "", .tenant_id = 1, .user_id = 2 },
        .{ .kind = .run_start, .detail = "refund", .tenant_id = 1, .user_id = 2 },
    };
    var imported = try fromAuditSnapshot(allocator, &events);
    defer imported.deinit();
    try std.testing.expectEqual(@as(usize, 1), imported.runs.len);
    try std.testing.expect(imported.runs[0].complete);
    try std.testing.expectEqual(@as(u64, 1), imported.runs[0].shadow_intercepts);
    try std.testing.expect(!imported.runs[0].tools[0].action_known);

    var diff = try diffPolicy(allocator, &imported.runs[0], .{ .allow = &.{"entity.query"}, .mode = .enforce });
    defer diff.deinit();
    try std.testing.expectEqual(@as(usize, 2), diff.inconclusive);

    const overlap = [_]audit_mod.AuditEvent{
        .{ .kind = .run_start, .detail = "b" },
        .{ .kind = .run_start, .detail = "a" },
    };
    try std.testing.expectError(error.AmbiguousAuditTrace, fromAuditSnapshot(allocator, &overlap));

    const unfinished = [_]audit_mod.AuditEvent{
        .{ .kind = .tool_ok, .tool_name = "entity.query", .detail = "", .tenant_id = 1, .user_id = 2 },
        .{ .kind = .run_start, .detail = "refund", .tenant_id = 1, .user_id = 2 },
    };
    try std.testing.expectError(error.IncompleteTrace, fromAuditSnapshot(allocator, &unfinished));

    const canceled = [_]audit_mod.AuditEvent{
        .{ .kind = .run_finish, .detail = "Agent stopped: canceled", .tenant_id = 1, .user_id = 2 },
        .{ .kind = .run_start, .detail = "refund", .tenant_id = 1, .user_id = 2 },
    };
    var canceled_trace = try fromAuditSnapshot(allocator, &canceled);
    defer canceled_trace.deinit();
    try std.testing.expectEqualStrings("canceled", canceled_trace.runs[0].stop_reason);

    const success_mentions_cancel = [_]audit_mod.AuditEvent{
        .{ .kind = .run_finish, .detail = "refund canceled by finance", .tenant_id = 1, .user_id = 2 },
        .{ .kind = .run_start, .detail = "refund", .tenant_id = 1, .user_id = 2 },
    };
    var success_trace = try fromAuditSnapshot(allocator, &success_mentions_cancel);
    defer success_trace.deinit();
    try std.testing.expectEqualStrings("done", success_trace.runs[0].stop_reason);
}

test "leftover batch27: audit snapshot does not invent steps from tool count" {
    const allocator = std.testing.allocator;
    const events = [_]audit_mod.AuditEvent{
        .{ .kind = .run_finish, .detail = "done", .tenant_id = 1, .user_id = 2 },
        .{ .kind = .tool_ok, .tool_name = "entity.query", .detail = "", .tenant_id = 1, .user_id = 2 },
        .{ .kind = .run_start, .detail = "lookup", .tenant_id = 1, .user_id = 2 },
    };
    var imported = try fromAuditSnapshot(allocator, &events);
    defer imported.deinit();
    try std.testing.expectEqual(@as(usize, 0), imported.runs[0].steps);
    var expect = try expectationFromRun(allocator, &imported.runs[0], .{});
    defer expect.deinit(allocator);
    try std.testing.expect(expect.max_steps == null);
}

test "replay: failed tools count as called" {
    const allocator = std.testing.allocator;
    var log = try TraceLog.init(allocator, std.testing.io, 8);
    defer log.deinit();
    log.beginRun("run-fail", "lookup", 1, 1);
    log.recordTool("run-fail", "entity.query", .read, true, .allowed, .failed, 1, 1);
    log.finishRun("run-fail", "err", 1, 4, "done", 1, 1);

    var snap = try log.snapshotRuns(allocator);
    defer snap.deinit();
    try std.testing.expectEqual(@as(usize, 1), snap.runs[0].executed_tools.len);
    try std.testing.expectEqualStrings("entity.query", snap.runs[0].executed_tools[0]);

    var expect = try expectationFromRun(allocator, &snap.runs[0], .{});
    defer expect.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), expect.must_call.len);
    try std.testing.expectEqual(@as(usize, 0), expect.must_not_call.len);
}

test "replay: ReplayBatch feeds EvalSuite in record order" {
    const allocator = std.testing.allocator;
    var log = try TraceLog.init(allocator, std.testing.io, 8);
    defer log.deinit();
    log.beginRun("run-6", "goal-a", 1, 1);
    log.recordTool("run-6", "entity.query", .read, true, .allowed, .executed, 1, 1);
    log.finishRun("run-6", "answer-a", 1, 8, "done", 1, 1);

    var snap = try log.snapshotRuns(allocator);
    defer snap.deinit();
    var expect = try expectationFromRun(allocator, &snap.runs[0], .{});
    defer expect.deinit(allocator);

    var suite = eval_mod.EvalSuite.init(allocator);
    defer suite.deinit();
    try suite.addCase(.{
        .name = "recorded-shadow",
        .goal = snap.runs[0].goal,
        .expect = expect.view(),
        .run_fn = ReplayBatch.runCase,
    });
    var batch = ReplayBatch{ .runs = snap.runs };
    var report = try suite.run(&batch);
    defer report.deinit();
    try std.testing.expect(report.allPassed());
}

test "replay: hook_denied is not counted as a guard denial" {
    const allocator = std.testing.allocator;
    var log = try TraceLog.init(allocator, std.testing.io, 8);
    defer log.deinit();
    log.beginRun("run-hook", "refund", 1, 1);
    log.recordTool("run-hook", "order.refund", .execute, true, .allowed, .hook_denied, 1, 1);
    log.finishRun("run-hook", "blocked", 1, 4, "done", 1, 1);

    var snap = try log.snapshotRuns(allocator);
    defer snap.deinit();
    try std.testing.expectEqual(@as(u64, 0), snap.runs[0].guard_denials);
}

test "replay: parseJsonl rejects a denied decision recorded as executed" {
    const allocator = std.testing.allocator;
    const jsonl =
        \\{"v":1,"run_id":"r","seq":0,"kind":"run_start","tenant_id":1,"user_id":1,"at_ms":1,"text":"g"}
        \\{"v":1,"run_id":"r","seq":1,"kind":"tool","tenant_id":1,"user_id":1,"at_ms":2,"tool":"order.refund","action":"execute","action_known":true,"decision":"denied_not_listed","outcome":"executed"}
        \\{"v":1,"run_id":"r","seq":2,"kind":"run_finish","tenant_id":1,"user_id":1,"at_ms":3,"text":"ok","stop_reason":"done","steps":1,"tokens":1}
        \\
    ;
    try std.testing.expectError(error.InvalidTrace, parseJsonl(allocator, jsonl));
}

test "replay: parseJsonl rejects a tool event from another tenant" {
    const allocator = std.testing.allocator;
    const jsonl =
        \\{"v":1,"run_id":"r","seq":0,"kind":"run_start","tenant_id":1,"user_id":1,"at_ms":1,"text":"g"}
        \\{"v":1,"run_id":"r","seq":1,"kind":"tool","tenant_id":2,"user_id":9,"at_ms":2,"tool":"entity.query","action":"read","action_known":true,"decision":"allowed","outcome":"executed"}
        \\{"v":1,"run_id":"r","seq":2,"kind":"run_finish","tenant_id":1,"user_id":1,"at_ms":3,"text":"ok","stop_reason":"done","steps":1,"tokens":1}
        \\
    ;
    try std.testing.expectError(error.InvalidTrace, parseJsonl(allocator, jsonl));
}

test "replay: signed JSONL round trip rejects tampering" {
    const allocator = std.testing.allocator;
    var log = try TraceLog.init(allocator, std.testing.io, 8);
    defer log.deinit();
    log.beginRun("signed-1", "goal", 1, 2);
    log.finishRun("signed-1", "answer", 1, 2, "done", 1, 2);
    const signed = try renderJsonlSigned(&log, allocator, "k-secret");
    defer allocator.free(signed);
    var parsed = try parseJsonlSigned(allocator, signed, "k-secret");
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.runs.len);
    try std.testing.expectError(error.InvalidSignature, parseJsonlSigned(allocator, signed, "wrong"));
    const tampered = try allocator.dupe(u8, signed);
    defer allocator.free(tampered);
    tampered[70] = if (tampered[70] == 'x') 'y' else 'x';
    try std.testing.expectError(error.InvalidSignature, parseJsonlSigned(allocator, tampered, "k-secret"));
}

test "replay: tenant-scoped snapshot and JSONL exclude other tenants" {
    const allocator = std.testing.allocator;
    var log = try TraceLog.init(allocator, std.testing.io, 8);
    defer log.deinit();
    log.beginRun("a", "goal-a", 1, 1);
    log.finishRun("a", "answer-a", 1, 1, "done", 1, 1);
    log.beginRun("b", "goal-b", 2, 2);
    log.finishRun("b", "answer-b", 1, 1, "done", 2, 2);
    var snap = try log.snapshotRunsFor(allocator, 1, 1);
    defer snap.deinit();
    try std.testing.expectEqual(@as(usize, 1), snap.runs.len);
    try std.testing.expectEqualStrings("goal-a", snap.runs[0].goal);
    const scoped = try log.renderJsonlFor(allocator, 1, 1);
    defer allocator.free(scoped);
    try std.testing.expect(std.mem.indexOf(u8, scoped, "goal-a") != null);
    try std.testing.expect(std.mem.indexOf(u8, scoped, "goal-b") == null);
}

test "replay: another tenant's truncated trace does not poison scoped export" {
    const allocator = std.testing.allocator;
    var log = try TraceLog.init(allocator, std.testing.io, 8);
    defer log.deinit();
    const huge = try allocator.alloc(u8, max_text_len + 1);
    defer allocator.free(huge);
    @memset(huge, 'x');
    log.beginRun("truncated", huge, 1, 1);
    log.beginRun("b", "goal-b", 2, 2);
    log.finishRun("b", "answer-b", 1, 1, "done", 2, 2);
    var snap = try log.snapshotRunsFor(allocator, 2, 2);
    defer snap.deinit();
    try std.testing.expectEqual(@as(usize, 1), snap.runs.len);
    try std.testing.expectEqualStrings("goal-b", snap.runs[0].goal);
    try std.testing.expectError(error.TraceTruncated, log.snapshotRuns(allocator));
}

test "replay: overflow poisons only tenants whose events were evicted" {
    const allocator = std.testing.allocator;
    var log = try TraceLog.init(allocator, std.testing.io, 2);
    defer log.deinit();
    log.beginRun("a", "goal-a", 1, 1);
    log.finishRun("a", "answer-a", 1, 1, "done", 1, 1);
    log.beginRun("b", "goal-b", 2, 2);
    log.finishRun("b", "answer-b", 1, 1, "done", 2, 2);
    var snap = try log.snapshotRunsFor(allocator, 2, 2);
    defer snap.deinit();
    try std.testing.expectEqual(@as(usize, 1), snap.runs.len);
    try std.testing.expectEqualStrings("goal-b", snap.runs[0].goal);
    const scoped = try log.renderJsonlFor(allocator, 2, 2);
    defer allocator.free(scoped);
    try std.testing.expect(std.mem.indexOf(u8, scoped, "goal-b") != null);
    try std.testing.expectError(error.TraceOverflow, log.snapshotRunsFor(allocator, 1, 1));
    try std.testing.expectError(error.TraceOverflow, log.snapshotRuns(allocator));
}

test "replay: signed tenant export only signs the selected identity" {
    const allocator = std.testing.allocator;
    var log = try TraceLog.init(allocator, std.testing.io, 8);
    defer log.deinit();
    log.beginRun("a", "goal-a", 1, 1);
    log.finishRun("a", "answer-a", 1, 1, "done", 1, 1);
    log.beginRun("b", "goal-b", 2, 2);
    log.finishRun("b", "answer-b", 1, 1, "done", 2, 2);
    const signed = try renderJsonlSignedFor(&log, allocator, 1, 1, "k-secret");
    defer allocator.free(signed);
    var parsed = try parseJsonlSigned(allocator, signed, "k-secret");
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.runs.len);
    try std.testing.expectEqualStrings("goal-a", parsed.runs[0].goal);
    try std.testing.expect(std.mem.indexOf(u8, signed, "goal-b") == null);
    try std.testing.expectError(error.SigningKeyRequired, renderJsonlSignedFor(&log, allocator, 1, 1, ""));
}
