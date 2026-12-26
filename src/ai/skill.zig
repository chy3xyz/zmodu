const std = @import("std");
const Time = @import("../core/Time.zig");
const guard_mod = @import("guard.zig");

/// Parameter definition for a Tool — maps to JSON Schema for LLM function calling.
pub const Param = struct {
    name: []const u8,
    type: Type,
    description: []const u8,
    required: bool = false,

    pub const Type = enum { string, number, boolean, array, object };
};

/// A callable tool exposed to AI Agents.
pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    parameters: []const Param,
    /// Soft per-tool budget (ms). Handlers should poll `SkillContext.expired()`.
    /// Post-return overrun also yields `error.ToolTimeout` (does not preempt).
    timeout_ms: ?u64 = null,
    /// Required permission code (e.g. `approval:decide`). When set, dispatch
    /// refuses with `error.PermissionDenied` unless `SkillContext.permissions`
    /// contains it.
    required_permission: ?[]const u8 = null,
    /// What kind of effect this tool has — the class `guard.Guard` checks
    /// before dispatch. **Default `execute`** (the most restricted): a tool that
    /// forgot to declare itself can never be granted by a read-only policy.
    action: guard_mod.Action = .execute,
    /// Whether the handler may run **concurrently with other parallel_safe
    /// tools** of the same step (`Agent.parallel_tool_calls`). Default false:
    /// a handler that captures process state, writes through a single
    /// connection, or touches `ctx.userdata` mutably is not safe, and the
    /// agent batches all-or-nothing — one unsafe tool keeps the step
    /// sequential.
    parallel_safe: bool = false,
    /// Handler: receives context + JSON value of arguments, returns JSON result.
    handler: *const fn (ctx: *SkillContext, args: std.json.Value) anyerror!std.json.Value,
};

/// Structured failure a handler can hand back instead of a bare error name.
/// `code` is stable and machine-readable (the model can branch on it),
/// `message` is for the model/operator, `retryable` says whether the same call
/// has a chance on a retry (rate limit / timeout) or must change arguments.
pub const ToolFailure = struct {
    code: []const u8,
    message: []const u8 = "",
    retryable: bool = false,
};

/// Context in which a skill executes. Carries tenant + user identity.
pub const SkillContext = struct {
    allocator: std.mem.Allocator,
    tenant_id: ?i64 = null,
    user_id: ?i64 = null,
    backend_ptr: ?*anyopaque = null, // *data.SqlxBackend for DB skills
    run_id: ?[]const u8 = null,
    /// Optional capability pointer for builtin skills (e.g. *Cron.Scheduler
    /// for the schedule bridge). Set by the caller before dispatch.
    userdata: ?*anyopaque = null,
    /// Permission codes granted to this context (checked against
    /// `Tool.required_permission`).
    permissions: []const []const u8 = &.{},
    /// Absolute deadline from `Time.monotonicNowMilliseconds()`; set by dispatch.
    deadline_ms: ?i64 = null,
    /// Set by `fail()` for this dispatch only; dispatch clears it before each
    /// handler so a stale failure cannot leak into the next call.
    failure: ?ToolFailure = null,

    pub fn expired(self: *const SkillContext) bool {
        const d = self.deadline_ms orelse return false;
        return Time.monotonicNowMilliseconds() > d;
    }

    pub fn checkDeadline(self: *const SkillContext) !void {
        if (self.expired()) return error.ToolTimeout;
    }

    /// Return a structured failure:
    ///
    /// ```zig
    /// if (rate_limited) return ctx.fail("rate_limited", "try again later", true);
    /// ```
    ///
    /// `code`/`message` must outlive the dispatch (a literal or memory in
    /// `ctx.allocator`, which is the per-call arena).
    pub fn fail(
        self: *SkillContext,
        code: []const u8,
        message: []const u8,
        retryable: bool,
    ) error{ToolFailed} {
        self.failure = .{ .code = code, .message = message, .retryable = retryable };
        return error.ToolFailed;
    }

    /// Fail closed for anything that acts on tenant-scoped data: a context
    /// built without a tenant (the `null` default) is refused here instead of
    /// turning into "tenant 0" somewhere downstream.
    pub fn requireTenant(self: *const SkillContext) !void {
        // `0` is the missing-tenant sentinel; negatives (including
        // `ai.audit.unscoped_identity = -1`) are not a real tenant either.
        if ((self.tenant_id orelse 0) <= 0) return error.TenantRequired;
    }

    /// Both halves of the identity — what memory injection, audit rows and
    /// per-user accounting need. `0` is not an identity (see
    /// `MemoryStore.recallBlockAlloc`, which refuses it rather than crossing
    /// tenants).
    pub fn requireIdentity(self: *const SkillContext) !void {
        try self.requireTenant();
        if ((self.user_id orelse 0) <= 0) return error.UserRequired;
    }
};

pub const DispatchOpts = struct {
    allowlist: ?[]const []const u8 = null,
    /// Override tool.timeout_ms for this call (cooperative + post-check).
    timeout_ms: ?u64 = null,
};

/// Free a dispatch result produced by a skill handler. Convention: handlers
/// own every string in the result (dupe literals and row values with the
/// SkillContext allocator); object keys are freed by ObjectMap.put semantics.
pub fn freeValue(allocator: std.mem.Allocator, v: std.json.Value) void {
    var value = v;
    switch (value) {
        .string => |s| allocator.free(s),
        .array => |*arr| {
            for (arr.items) |item| freeValue(allocator, item);
            arr.deinit();
        },
        .object => |*obj| {
            var it = obj.iterator();
            while (it.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                freeValue(allocator, entry.value_ptr.*);
            }
            obj.deinit(allocator);
        },
        else => {},
    }
}

/// One field of a flat JSON object, as accepted by `encodeJsonObject`. `key`
/// and a `.string` value may borrow — both are copied into the tree.
pub const JsonField = struct {
    key: []const u8,
    value: std.json.Value,
};

/// Render a flat JSON object with every string escaped **by the encoder**.
///
/// A hand-rolled `allocPrint(… "{{\"body\":\"{s}\"}}", .{text})` writes `text`
/// verbatim, so a single `"` or `\` in an LLM- or app-authored value produces a
/// malformed payload (or injects sibling fields) for every consumer. Going
/// through `std.json.Value` cannot: the value tree is escaped on the way out,
/// and the intermediate tree is released before returning.
///
/// Returns a slice owned by `allocator`.
pub fn encodeJsonObject(allocator: std.mem.Allocator, fields: []const JsonField) ![]u8 {
    var obj = std.json.ObjectMap{};
    errdefer freeValue(allocator, .{ .object = obj });
    for (fields) |f| {
        try putJsonField(allocator, &obj, f.key, f.value);
    }
    // Past this point the tree is freed here, and the one statement left
    // (`return out`) cannot fail — so the `errdefer` above cannot double-free.
    const tree: std.json.Value = .{ .object = obj };
    const out = try std.json.Stringify.valueAlloc(allocator, tree, .{});
    freeValue(allocator, tree);
    return out;
}

/// Append one owned field. The key is always copied; a `.string` value is
/// copied too (so the caller keeps its own bytes), everything else transfers
/// as-is and must already be owned. Pair with `freeValue` to release the tree
/// once it is built.
///
/// The transfer is unconditional, failure included: an array or object passed
/// here is released with `freeValue` if this returns an error (the string-only
/// `free` this used to do dropped it whole), so the caller must treat it as
/// consumed either way and must not free it a second time.
pub fn putJsonField(
    allocator: std.mem.Allocator,
    obj: *std.json.ObjectMap,
    key: []const u8,
    value: std.json.Value,
) error{OutOfMemory}!void {
    // For everything but `.string` this switch cannot fail, so `v` is created
    // before the first fallible call below and the guard covers every exit.
    const v: std.json.Value = switch (value) {
        .string => |s| .{ .string = try allocator.dupe(u8, s) },
        else => value,
    };
    errdefer freeValue(allocator, v);
    const k = try allocator.dupe(u8, key);
    errdefer allocator.free(k);
    const gop = try obj.getOrPut(allocator, k);
    if (gop.found_existing) {
        allocator.free(k);
        freeValue(allocator, gop.value_ptr.*);
    }
    gop.value_ptr.* = v;
}

/// What a `guard.Permissions` policy does to the tools that are actually
/// registered — judged by each tool's **declared class**, which is exactly what
/// `Guard`/`Permissions` cannot see.
///
/// `Permissions.isInert()` only asks "is `allow` empty?", so a policy that names
/// exclusively `execute` tools looks configured while `allow_execute = false`
/// makes every one of those calls `denied_execute_class`. This struct is the
/// registry-side answer to that blind spot: `class_denied` (and the names behind
/// it) is the count that must be zero for a policy to be worth deploying.
pub const PolicyHealth = struct {
    /// Registered tools examined. Zero means the audit had nothing to judge.
    total: usize = 0,
    /// Listed by the policy **and** admitted by its class gate.
    allowed: usize = 0,
    /// Listed by the policy, but refused by its own class gate
    /// (`denied_execute_class`) — the blind spot described above.
    class_denied: usize = 0,
    /// Not on the allow list.
    not_listed: usize = 0,
    /// On the deny list (`deny` beats `allow`).
    explicitly_denied: usize = 0,
    /// The names behind `class_denied`. **Borrowed from the registry** (name keys
    /// live as long as the registry does); only the outer slice is allocated.
    class_denied_tools: []const []const u8 = &.{},

    /// The policy cannot admit a single registered tool — whether because `allow`
    /// is empty (`Permissions.isInert()`) **or** because everything it lists is
    /// blocked by its class gate. Fail startup on this, not on the narrower
    /// `Guard.isInert()` alone.
    pub fn isInert(self: PolicyHealth) bool {
        if (self.total == 0) return false; // nothing registered: nothing to report
        return self.allowed == 0;
    }

    /// The policy names tools but the class gate refuses at least one of them.
    /// Log `class_denied_tools` at startup: the settings are not wrong, they are
    /// just not enough (`allow_execute`, or swap an `execute` tool for a
    /// `propose` one).
    pub fn hasClassBlindSpot(self: PolicyHealth) bool {
        return self.class_denied > 0;
    }

    pub fn deinit(self: *PolicyHealth, allocator: std.mem.Allocator) void {
        allocator.free(self.class_denied_tools);
        self.class_denied_tools = &.{};
    }
};

/// Registry that aggregates Tool definitions from all modules.
/// Thread-safe via std.Io.Mutex (same fiber model as ConnectionRegistry).
pub const SkillRegistry = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    io: std.Io,
    tools: std.StringHashMap(Tool),
    mutex: std.Io.Mutex,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Self {
        return initCapacity(allocator, io, 32);
    }

    /// Init with capacity hint (max registered tools).
    ///
    /// The hint only pre-allocates HashMap storage: `register` still allocates
    /// when it grows past it (or dupes names/parameter names) and reports the
    /// failure as an error. It is a hint, **not** a limit — registering more
    /// tools than this is fine.
    pub fn initCapacity(allocator: std.mem.Allocator, io: std.Io, capacity: usize) Self {
        var tools = std.StringHashMap(Tool).init(allocator);
        tools.ensureTotalCapacity(std.math.cast(u32, capacity) orelse std.math.maxInt(u32)) catch |err| {
            std.log.warn("[ai.skill] pre-allocating {d} tools failed ({s}); register() will allocate as it goes", .{ capacity, @errorName(err) });
        };
        return .{
            .allocator = allocator,
            .io = io,
            .tools = tools,
            .mutex = std.Io.Mutex.init,
        };
    }

    pub fn deinit(self: *Self) void {
        var it = self.tools.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            for (entry.value_ptr.parameters) |p| self.allocator.free(p.name);
            self.allocator.free(entry.value_ptr.parameters);
        }
        self.tools.deinit();
        self.* = undefined;
    }

    /// Register a tool. **A duplicate name replaces the previous definition** (the
    /// registry aggregates tools from modules, and re-registering is how a module
    /// or a test updates its own tool); the replaced definition's parameter
    /// storage is freed, as is this call's own name copy, since the map keeps the
    /// name key it already owns.
    ///
    /// `error.OutOfMemory` means the tool is **not** registered, including when
    /// the map had to grow past the `initCapacity` hint.
    pub fn register(self: *Self, tool: Tool) !void {
        // Propagated, not waited out: `register` returns `!void` — a silent
        // success would tell the caller a tool is registered that never reached
        // the model (`toOpenAiFunctionsAlloc`/`auditPolicy` would not list it, and
        // `agent.zig` reads the registry before the guard judges a call).
        // Red: `ai.skill.test.canceled lock wait does not lose a register, get,
        // count or names`.
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        const key = try self.allocator.dupe(u8, tool.name);
        errdefer self.allocator.free(key);
        // Deep copy parameters
        const params = try self.allocator.alloc(Param, tool.parameters.len);
        errdefer self.allocator.free(params);
        var copied: usize = 0;
        errdefer for (params[0..copied]) |p| self.allocator.free(p.name);
        for (tool.parameters, 0..) |p, i| {
            params[i] = .{
                .name = try self.allocator.dupe(u8, p.name),
                .type = p.type,
                .description = p.description,
                .required = p.required,
            };
            copied = i + 1;
        }

        // `getOrPut`, not `putAssumeCapacity`: the latter asserts the reserved
        // capacity holds (it panicked with `integer overflow` on the 7th tool of
        // an 8-slot map — `ai.skill.test.register grows past the initCapacity
        // hint instead of dropping an entry`), while `register` promises an
        // error. `getOrPut` also answers the duplicate case.
        const entry = try self.tools.getOrPut(key);
        if (entry.found_existing) {
            // The map keeps the key it already holds, so this call's copy is
            // ours to free, together with the definition it replaces.
            self.allocator.free(key);
            for (entry.value_ptr.parameters) |p| self.allocator.free(p.name);
            self.allocator.free(entry.value_ptr.parameters);
        }
        entry.value_ptr.* = .{
            .name = entry.key_ptr.*,
            .description = tool.description,
            .parameters = params,
            .timeout_ms = tool.timeout_ms,
            .required_permission = tool.required_permission,
            .action = tool.action,
            .parallel_safe = tool.parallel_safe,
            .handler = tool.handler,
        };
    }

    /// Get a tool definition by name.
    pub fn get(self: *Self, name: []const u8) ?Tool {
        // Uncancelable: `null` here reads as "no such tool" (the guard in
        // `agent.zig` treats a missing tool as "let dispatch decide on an unknown
        // name"), so a canceled wait must not answer it. The signature is fixed
        // by that caller; one map lookup.
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.tools.get(name);
    }

    pub fn count(self: *Self) usize {
        // Uncancelable: a fabricated `0` reads as "no tools registered". One map
        // count.
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.tools.count();
    }

    /// List all tool names.
    pub fn names(self: *Self, buf: [][]const u8) usize {
        // Uncancelable: `0` reads as "the registry is empty" — and a short list
        // would silently drop registered tools from whatever is built from `buf`.
        // One walk.
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var n: usize = 0;
        var it = self.tools.iterator();
        while (it.next()) |entry| {
            if (n >= buf.len) break;
            buf[n] = entry.key_ptr.*;
            n += 1;
        }
        return n;
    }

    /// Audit a policy against the **declared classes** of the registered tools.
    ///
    /// `Guard` decides by name; this is the layer that can also see each tool's
    /// `action`, so it answers the question a name-only check cannot: *which
    /// registered tools does the class gate refuse even though the policy lists
    /// them?* Call it once at startup next to `Guard.isInert()` and fail loudly
    /// when `PolicyHealth.isInert()` or `hasClassBlindSpot()` is true.
    ///
    /// Free the result with `PolicyHealth.deinit` (`class_denied_tools` borrows
    /// the registry's own name keys, so nothing else is owned).
    pub fn auditPolicy(
        self: *Self,
        allocator: std.mem.Allocator,
        permissions: guard_mod.Permissions,
    ) !PolicyHealth {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        var health = PolicyHealth{};
        var denied = std.ArrayList([]const u8).empty;
        errdefer denied.deinit(allocator);

        var it = self.tools.iterator();
        while (it.next()) |entry| {
            const tool = entry.value_ptr.*;
            health.total += 1;
            switch (permissions.permits(tool.action, tool.name)) {
                .allowed, .shadow_would_execute => health.allowed += 1,
                .denied_execute_class => {
                    health.class_denied += 1;
                    try denied.append(allocator, tool.name);
                },
                .denied_not_listed => health.not_listed += 1,
                .denied_explicitly => health.explicitly_denied += 1,
                .denied_budget => unreachable, // produced by `Guard.check`, not `permits`
            }
        }
        health.class_denied_tools = try denied.toOwnedSlice(allocator);
        return health;
    }

    /// Generate OpenAI-compatible tools JSON (owned slice).
    ///
    /// Built as a `std.json.Value` tree and rendered by the encoder, not
    /// interpolated with `buf.print`: a tool name or description is
    /// app-declared and may contain `"` or `\`, and interpolating one produced
    /// byte-for-byte invalid tools JSON — which every provider rejects
    /// wholesale, taking the whole request (and so every tool) with it.
    pub fn toOpenAiFunctionsAlloc(self: *Self, allocator: std.mem.Allocator) ![]u8 {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        var tools = std.json.Array.init(allocator);
        errdefer freeValue(allocator, .{ .array = tools });

        var it = self.tools.iterator();
        while (it.next()) |entry| {
            const t = entry.value_ptr;
            const tool = try openAiTool(allocator, t);
            // `append` consumes `tool` only on success.
            errdefer freeValue(allocator, tool);
            try tools.append(tool);
        }
        // Past this point the tree is freed here, and the one statement left
        // (`return out`) cannot fail — so the `errdefer`s above cannot
        // double-free.
        const tree: std.json.Value = .{ .array = tools };
        const out = try std.json.Stringify.valueAlloc(allocator, tree, .{});
        freeValue(allocator, tree);
        return out;
    }

    /// Generate OpenAI-compatible function calling JSON via writer.interface.writeAll.
    pub fn toOpenAiFunctions(self: *Self, writer: anytype) !void {
        const json = try self.toOpenAiFunctionsAlloc(self.allocator);
        defer self.allocator.free(json);
        try writer.interface.writeAll(json);
    }

    /// One tool as an owned JSON value —
    /// `{"type":"function","function":{…}}`.
    ///
    /// Every level is built by a helper of its own, and each helper's `errdefer`
    /// is scoped to that helper: an error then frees exactly what that level had
    /// built, and never a value already handed to its parent (a transfer whose
    /// source guard was still live is how a JSON tree gets freed twice).
    fn openAiTool(allocator: std.mem.Allocator, t: *const Tool) !std.json.Value {
        var out = std.json.ObjectMap{};
        errdefer freeValue(allocator, .{ .object = out });
        try putJsonField(allocator, &out, "type", .{ .string = "function" });
        try putJsonField(allocator, &out, "function", try openAiFunction(allocator, t));
        return .{ .object = out };
    }

    /// `{"name":…,"description":…,"parameters":{…}}`.
    fn openAiFunction(allocator: std.mem.Allocator, t: *const Tool) !std.json.Value {
        var out = std.json.ObjectMap{};
        errdefer freeValue(allocator, .{ .object = out });
        try putJsonField(allocator, &out, "name", .{ .string = t.name });
        try putJsonField(allocator, &out, "description", .{ .string = t.description });
        try putJsonField(allocator, &out, "parameters", try openAiParameters(allocator, t.parameters));
        return .{ .object = out };
    }

    /// `{"type":"object","properties":{…},"required":[…]}`, key order included:
    /// `required` is emitted even when empty, as it always was.
    fn openAiParameters(allocator: std.mem.Allocator, params: []const Param) !std.json.Value {
        var out = std.json.ObjectMap{};
        errdefer freeValue(allocator, .{ .object = out });
        try putJsonField(allocator, &out, "type", .{ .string = "object" });
        try putJsonField(allocator, &out, "properties", try openAiProperties(allocator, params));
        try putJsonField(allocator, &out, "required", try openAiRequired(allocator, params));
        return .{ .object = out };
    }

    /// `{"<param>":{"type":…,"description":…}}`, in declaration order.
    fn openAiProperties(allocator: std.mem.Allocator, params: []const Param) !std.json.Value {
        var out = std.json.ObjectMap{};
        errdefer freeValue(allocator, .{ .object = out });
        for (params) |p| {
            try putJsonField(allocator, &out, p.name, try openAiProperty(allocator, p));
        }
        return .{ .object = out };
    }

    /// `{"type":"<tag>","description":…}` — `type` is the parameter's declared
    /// class, which `validateArgs` enforces on the way back in.
    fn openAiProperty(allocator: std.mem.Allocator, p: Param) !std.json.Value {
        var out = std.json.ObjectMap{};
        errdefer freeValue(allocator, .{ .object = out });
        try putJsonField(allocator, &out, "type", .{ .string = @tagName(p.type) });
        try putJsonField(allocator, &out, "description", .{ .string = p.description });
        return .{ .object = out };
    }

    /// The names of the required parameters, as an owned array. Each name is a
    /// fresh copy: the array is released with `freeValue`, which frees every
    /// string it holds.
    fn openAiRequired(allocator: std.mem.Allocator, params: []const Param) !std.json.Value {
        var required = std.json.Array.init(allocator);
        errdefer freeValue(allocator, .{ .array = required });
        for (params) |p| {
            if (!p.required) continue;
            const name = try allocator.dupe(u8, p.name);
            errdefer allocator.free(name);
            try required.append(.{ .string = name });
        }
        return .{ .array = required };
    }

    /// Validate required parameters against a JSON object — and the **declared
    /// type** of every parameter that is present.
    ///
    /// The type is not decoration: a handler reads its own parameters straight
    /// out of `std.json.Value`, so `{"limit":"many"}` used to arrive at
    /// `v.integer` and abort the process (a checked panic in Debug and
    /// ReleaseSafe). `Param.Type` is the only place the caller has said what it
    /// will send, so this is where the shape is checked — once, before the
    /// handler runs — instead of in every handler.
    ///
    /// A tool that declares no parameters still has to be called with an
    /// object, or with nothing at all (`.null`): its handler reads its
    /// parameters out of an object, and `{"arguments":[]}` — a shape a model
    /// does produce — used to arrive at `args.object` and abort the process.
    /// With the shape enforced here, a handler may read `args.object` directly.
    pub fn validateArgs(tool: Tool, args: std.json.Value) !void {
        if (args == .null) {
            for (tool.parameters) |p| {
                if (p.required) return error.MissingToolArg;
            }
            return;
        }
        if (args != .object) return error.InvalidToolArgs;
        for (tool.parameters) |p| {
            const got = args.object.get(p.name) orelse {
                if (p.required) return error.MissingToolArg;
                continue;
            };
            if (!paramTypeMatches(p.type, got)) return error.InvalidToolArgType;
        }
    }

    /// JSON has one number type, so `.number` admits every shape `std.json`
    /// produces for one: `.integer` for `5`, `.float` for `5.5` or `1e3`, and
    /// `.number_string` for a literal that fits neither (`1e999`).
    ///
    /// `.string` also admits the other scalars. `Param.Type` is one enum and
    /// JSON Schema gives no "string or number", while a primary key
    /// (`entity.lookup.id`) may legitimately be written either way and the
    /// handlers that take one accept both. What this gate must refuse is the
    /// value a handler will *convert* — a string where a number was declared
    /// (`{"limit":"many"}` reaching `@intCast`), an array or object where a
    /// scalar was declared — because that is where the abort was.
    fn paramTypeMatches(t: Param.Type, v: std.json.Value) bool {
        return switch (t) {
            .string => v == .string or v == .integer or v == .float,
            .number => v == .integer or v == .float or v == .number_string,
            .boolean => v == .bool,
            .array => v == .array,
            .object => v == .object,
        };
    }

    /// Dispatch with optional name allowlist (security boundary).
    pub fn dispatchAllowed(
        self: *Self,
        name: []const u8,
        ctx: *SkillContext,
        args: std.json.Value,
        allowlist: ?[]const []const u8,
    ) !std.json.Value {
        return self.dispatchWith(name, ctx, args, .{ .allowlist = allowlist });
    }

    /// Dispatch a tool call by name (validates required params).
    pub fn dispatch(self: *Self, name: []const u8, ctx: *SkillContext, args: std.json.Value) !std.json.Value {
        return self.dispatchWith(name, ctx, args, .{});
    }

    /// Dispatch with allowlist + cooperative timeout skeleton.
    pub fn dispatchWith(
        self: *Self,
        name: []const u8,
        ctx: *SkillContext,
        args: std.json.Value,
        opts: DispatchOpts,
    ) !std.json.Value {
        if (opts.allowlist) |al| {
            var ok = false;
            for (al) |n| {
                if (std.mem.eql(u8, n, name)) {
                    ok = true;
                    break;
                }
            }
            if (!ok) return error.ToolNotAllowed;
        }

        try self.mutex.lock(self.io);
        // Every early return in the lookup section below has to release it: this
        // is the only way into the registry, so a mutex left locked here is a
        // permanent deadlock — `try validateArgs` (user input) used to return
        // straight out of the lock. `locked` keeps the section exception-safe
        // while still releasing *before* the handler runs: holding it across a
        // caller-supplied handler would serialize every tool call behind it.
        var locked = true;
        defer if (locked) self.mutex.unlock(self.io);

        const tool = self.tools.get(name) orelse return error.ToolNotFound;
        if (tool.required_permission) |perm| {
            var granted = false;
            for (ctx.permissions) |p| {
                if (std.mem.eql(u8, p, perm)) {
                    granted = true;
                    break;
                }
            }
            if (!granted) return error.PermissionDenied;
        }
        try validateArgs(tool, args);
        const handler = tool.handler;
        const budget = opts.timeout_ms orelse tool.timeout_ms;
        self.mutex.unlock(self.io);
        locked = false;

        // A failure belongs to one call: clear it before the handler so the
        // caller cannot read the previous dispatch's code.
        ctx.failure = null;
        const prev_deadline = ctx.deadline_ms;
        defer ctx.deadline_ms = prev_deadline;
        const started = Time.monotonicNowMilliseconds();
        if (budget) |ms| {
            const clamped: i64 = @intCast(@min(ms, @as(u64, std.math.maxInt(i64))));
            ctx.deadline_ms = started +| clamped;
        } else {
            ctx.deadline_ms = null;
        }

        const result = try handler(ctx, args);
        if (budget) |ms| {
            const elapsed: u64 = @intCast(@max(Time.monotonicNowMilliseconds() - started, 0));
            if (elapsed > ms) return error.ToolTimeout;
        }
        try ctx.checkDeadline();
        return result;
    }
};

test "SkillRegistry register and dispatch" {
    const allocator = std.testing.allocator;
    var reg = SkillRegistry.init(allocator, std.testing.io);
    defer reg.deinit();

    try reg.register(.{
        .name = "ping",
        .description = "Returns pong",
        .parameters = &.{},
        .handler = pingHandler,
    });

    try std.testing.expectEqual(@as(usize, 1), reg.count());

    var ctx = SkillContext{ .allocator = allocator };
    const result = try reg.dispatch("ping", &ctx, .null);
    try std.testing.expectEqualStrings("pong", result.string);
}

test "SkillRegistry unknown tool" {
    const allocator = std.testing.allocator;
    var reg = SkillRegistry.init(allocator, std.testing.io);
    defer reg.deinit();

    var ctx = SkillContext{ .allocator = allocator };
    try std.testing.expectError(error.ToolNotFound, reg.dispatch("nonexistent", &ctx, .null));
}

test "SkillRegistry required_permission gates dispatch" {
    const allocator = std.testing.allocator;
    var reg = SkillRegistry.init(allocator, std.testing.io);
    defer reg.deinit();
    try reg.register(.{
        .name = "approve",
        .description = "approve",
        .parameters = &.{},
        .required_permission = "approval:decide",
        .handler = struct {
            fn h(_: *SkillContext, _: std.json.Value) anyerror!std.json.Value {
                return .{ .bool = true };
            }
        }.h,
    });

    var no_perm = SkillContext{ .allocator = allocator };
    try std.testing.expectError(error.PermissionDenied, reg.dispatch("approve", &no_perm, .null));

    const perms = [_][]const u8{"approval:decide"};
    var with_perm = SkillContext{ .allocator = allocator, .permissions = &perms };
    const res = try reg.dispatch("approve", &with_perm, .null);
    try std.testing.expectEqual(@as(bool, true), res.bool);
}

test "SkillRegistry allowlist and required args" {
    const allocator = std.testing.allocator;
    var reg = SkillRegistry.init(allocator, std.testing.io);
    defer reg.deinit();

    try reg.register(.{
        .name = "echo",
        .description = "echo",
        .parameters = &.{.{ .name = "text", .type = .string, .description = "t", .required = true }},
        .handler = echoHandler,
    });

    var ctx = SkillContext{ .allocator = allocator };
    try std.testing.expectError(error.ToolNotAllowed, reg.dispatchAllowed("echo", &ctx, .null, &.{"other"}));

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"text\":\"hi\"}", .{});
    defer parsed.deinit();
    const ok = try reg.dispatchAllowed("echo", &ctx, parsed.value, &.{"echo"});
    try std.testing.expectEqualStrings("hi", ok.string);
}

test "a rejected dispatch does not leave the registry locked" {
    const allocator = std.testing.allocator;
    var reg = SkillRegistry.init(allocator, std.testing.io);
    defer reg.deinit();

    try reg.register(.{
        .name = "echo",
        .description = "echo",
        .parameters = &.{.{ .name = "text", .type = .string, .description = "t", .required = true }},
        .handler = echoHandler,
    });

    var ctx = SkillContext{ .allocator = allocator };
    // The lookup path takes the registry's mutex and used to `try validateArgs`
    // straight out of it: one call whose arguments fail validation then deadlocked
    // every later dispatch, because this is the only way into the registry.
    try std.testing.expectError(error.MissingToolArg, reg.dispatch("echo", &ctx, .null));

    try std.testing.expect(reg.mutex.tryLock());
    reg.mutex.unlock(reg.io);

    // ...and the registry still works, which is what a caller notices.
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"text\":\"hi\"}", .{});
    defer parsed.deinit();
    const ok = try reg.dispatch("echo", &ctx, parsed.value);
    try std.testing.expectEqualStrings("hi", ok.string);
}

test "validateArgs checks a declared parameter's type, not just its presence" {
    const allocator = std.testing.allocator;
    var reg = SkillRegistry.init(allocator, std.testing.io);
    defer reg.deinit();

    try reg.register(.{
        .name = "report",
        .description = "report",
        .parameters = &.{
            .{ .name = "limit", .type = .number, .description = "max rows" },
            .{ .name = "format", .type = .string, .description = "json|csv" },
            .{ .name = "fields", .type = .array, .description = "columns" },
        },
        .handler = struct {
            fn h(_: *SkillContext, _: std.json.Value) anyerror!std.json.Value {
                return .{ .bool = true };
            }
        }.h,
    });

    var ctx = SkillContext{ .allocator = allocator };
    // Every one of these is a shape a model produces; each used to reach the
    // handler's own `v.integer` / `v.string` and abort the process there.
    inline for (.{
        "{\"limit\":\"many\"}",
        "{\"limit\":true}",
        "{\"limit\":[1]}",
        "{\"limit\":{}}",
        "{\"format\":[]}",
        "{\"format\":null}",
        "{\"fields\":{}}",
    }) |bad| {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, bad, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidToolArgType, reg.dispatch("report", &ctx, parsed.value));
    }

    // ...and everything the declaration admits still goes through: the three
    // shapes a JSON number can take, a scalar written where a string was
    // declared (see `paramTypeMatches`), and a missing optional key.
    inline for (.{
        "{\"limit\":5}",
        "{\"limit\":5.5}",
        "{\"limit\":1e999}",
        "{\"format\":7}",
        "{\"limit\":5,\"format\":\"json\",\"fields\":[]}",
    }) |good| {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, good, .{});
        defer parsed.deinit();
        try std.testing.expect((try reg.dispatch("report", &ctx, parsed.value)).bool);
    }
}

test "a tool that declares no parameters still answers a non-object call" {
    const allocator = std.testing.allocator;
    var reg = SkillRegistry.init(allocator, std.testing.io);
    defer reg.deinit();
    try reg.register(.{
        .name = "tick",
        .description = "tick",
        .parameters = &.{},
        .handler = struct {
            fn h(_: *SkillContext, args: std.json.Value) anyerror!std.json.Value {
                _ = args;
                return .{ .bool = true };
            }
        }.h,
    });

    var ctx = SkillContext{ .allocator = allocator };
    // `{"arguments":[]}` is a shape a model produces for a tool it was not told
    // the parameters of; a zero-parameter tool used to accept any shape, and a
    // handler reading `args.object` then aborted on it.
    const arr = try std.json.parseFromSlice(std.json.Value, allocator, "[]", .{});
    defer arr.deinit();
    try std.testing.expectError(error.InvalidToolArgs, reg.dispatch("tick", &ctx, arr.value));
    try std.testing.expect((try reg.dispatch("tick", &ctx, .null)).bool);
}

test "SkillRegistry cooperative deadline" {
    const allocator = std.testing.allocator;
    var reg = SkillRegistry.init(allocator, std.testing.io);
    defer reg.deinit();

    try reg.register(.{
        .name = "slow",
        .description = "checks deadline",
        .parameters = &.{},
        .timeout_ms = 1,
        .handler = struct {
            fn h(ctx: *SkillContext, _: std.json.Value) anyerror!std.json.Value {
                ctx.deadline_ms = Time.monotonicNowMilliseconds() - 1;
                try ctx.checkDeadline();
                return .{ .string = "late" };
            }
        }.h,
    });

    var ctx = SkillContext{ .allocator = allocator };
    try std.testing.expectError(error.ToolTimeout, reg.dispatch("slow", &ctx, .null));
}

test "re-registering a name replaces the tool without leaking its parameters" {
    const allocator = std.testing.allocator;
    var reg = SkillRegistry.init(allocator, std.testing.io);
    defer reg.deinit();

    const first_params = [_]Param{.{ .name = "text", .type = .string, .description = "t", .required = true }};
    const second_params = [_]Param{
        .{ .name = "a", .type = .string, .description = "a" },
        .{ .name = "b", .type = .number, .description = "b" },
    };

    try reg.register(.{ .name = "dup", .description = "first", .parameters = &first_params, .handler = firstHandler });
    try reg.register(.{ .name = "dup", .description = "second", .parameters = &second_params, .handler = secondHandler });

    try std.testing.expectEqual(@as(usize, 1), reg.count());
    const tool = reg.get("dup").?;
    try std.testing.expectEqualStrings("second", tool.description);
    try std.testing.expectEqualStrings("dup", tool.name);
    try std.testing.expectEqual(@as(usize, 2), tool.parameters.len);
    try std.testing.expectEqualStrings("a", tool.parameters[0].name);
    try std.testing.expectEqualStrings("b", tool.parameters[1].name);
    try std.testing.expectEqual(Param.Type.number, tool.parameters[1].type);
    try std.testing.expect(!tool.parameters[0].required);

    var ctx = SkillContext{ .allocator = allocator };
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{}", .{});
    defer parsed.deinit();
    const result = try reg.dispatch("dup", &ctx, parsed.value);
    try std.testing.expectEqualStrings("second", result.string);
}

test "register grows past the initCapacity hint instead of dropping an entry" {
    const allocator = std.testing.allocator;
    // The hint is a hint, not a limit: the builtin catalog registers 22 tools and
    // an application module can add more to the same registry.
    var reg = SkillRegistry.initCapacity(allocator, std.testing.io, 4);
    defer reg.deinit();

    const names = [_][]const u8{ "t0", "t1", "t2", "t3", "t4", "t5", "t6", "t7", "t8" };
    for (names) |n| {
        try reg.register(.{
            .name = n,
            .description = n,
            .parameters = &.{.{ .name = "p", .type = .string, .description = "p" }},
            .handler = pingHandler,
        });
    }
    try std.testing.expectEqual(names.len, reg.count());
    for (names) |n| try std.testing.expect(reg.get(n) != null);
}

// ─────────────────────────────────────────────────
// Policy audit — declared classes vs. a policy (guard.zig)
// ─────────────────────────────────────────────────

/// Every builtin skill catalog, and the class each skill declares. Kept as a
/// table on purpose: a builtin that forgets `.action` falls back to `execute`
/// (fail-closed) and shows up here as a mismatch, instead of silently becoming
/// unreachable under `allow_execute = false`.
fn pingHandler(ctx: *SkillContext, _: std.json.Value) anyerror!std.json.Value {
    _ = ctx;
    return .{ .string = "pong" };
}

fn firstHandler(_: *SkillContext, _: std.json.Value) anyerror!std.json.Value {
    return .{ .string = "first" };
}

fn secondHandler(_: *SkillContext, _: std.json.Value) anyerror!std.json.Value {
    return .{ .string = "second" };
}

fn echoHandler(ctx: *SkillContext, args: std.json.Value) anyerror!std.json.Value {
    _ = ctx;
    return args.object.get("text").?;
}

/// Park `read` on `mutex` with a cancel request already placed on its thread, then
/// let it through: the lock wait becomes the cancelation point. `std.Io.Mutex.lock`'s
/// uncontended fast path does not check for cancellation, so it is the contended
/// wait that can come back canceled.
fn readUnderCanceledLockWait(
    comptime T: type,
    target: *T,
    mutex: *std.Io.Mutex,
    io: std.Io,
    comptime read: fn (*T) void,
) !void {
    const Gate = struct {
        var entered = std.atomic.Value(bool).init(false);
        var open = std.atomic.Value(bool).init(false);

        fn run(t: *T) void {
            entered.store(true, .release);
            while (!open.load(.acquire)) std.atomic.spinLoopHint();
            read(t);
        }

        fn cancel(thread_io: std.Io, fut: *std.Io.Future(void)) void {
            fut.cancel(thread_io);
        }
    };
    Gate.entered.store(false, .monotonic);
    Gate.open.store(false, .monotonic);

    try mutex.lock(io);

    var read_fut = try io.concurrent(Gate.run, .{target});
    while (!Gate.entered.load(.acquire)) std.atomic.spinLoopHint();

    var cancel_fut = try io.concurrent(Gate.cancel, .{ io, &read_fut });
    try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake);

    Gate.open.store(true, .release);
    while (mutex.state.load(.monotonic) != .contended) std.atomic.spinLoopHint();
    mutex.unlock(io);

    cancel_fut.await(io);
    read_fut.await(io);
}

// The lock-wait sites this test pins, split by whether the caller can be told:
//   - `register` returns `!void`, so the canceled wait is *propagated*
//     (`error.Canceled`, the only error `std.Io.Mutex.lock` has — the old
//     `error.RegistryLockFailed` named lock-machinery failure for a cancelation) —
//     a silent success would mean a tool the caller believes is registered never
//     reaches the model, and `agent.zig` reads the registry to decide whether a
//     tool even exists before the guard judges it;
//   - `get`, `count` and `names` return `?Tool`/`usize`, where `null`/`0` read as
//     "no such tool"/"empty registry" — the registry cannot fabricate those, and
//     `get`'s signature is fixed by its caller (`agent.zig:481`), so they wait
//     (`lockUncancelable`); each critical section is a map lookup or a walk.
//
// Red evidence: with the old shapes the first assertion below fails —
// `expected error.Canceled, found null`, because the canceled `register` returned
// success without registering anything. The `get`/`count`/`names` assertions after
// it are the same lock shape; a `try` ends the test at the first failure, so those
// three are only exercised green.
test "canceled lock wait does not lose a register, get, count or names" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var reg = SkillRegistry.init(allocator, io);
    defer reg.deinit();

    const RegisterRead = struct {
        var seen: ?anyerror = null;
        fn read(r: *SkillRegistry) void {
            seen = null;
            r.register(.{
                .name = "ping",
                .description = "Returns pong",
                .parameters = &.{},
                .handler = pingHandler,
            }) catch |err| {
                seen = err;
            };
        }
    };
    RegisterRead.seen = null;
    try readUnderCanceledLockWait(SkillRegistry, &reg, &reg.mutex, io, RegisterRead.read);
    try std.testing.expectEqual(@as(?anyerror, error.Canceled), RegisterRead.seen);
    try std.testing.expectEqual(@as(usize, 0), reg.count());

    try reg.register(.{
        .name = "ping",
        .description = "Returns pong",
        .parameters = &.{},
        .handler = pingHandler,
    });

    const GetRead = struct {
        var found: bool = false;
        fn read(r: *SkillRegistry) void {
            found = r.get("ping") != null;
        }
    };
    GetRead.found = false;
    try readUnderCanceledLockWait(SkillRegistry, &reg, &reg.mutex, io, GetRead.read);
    try std.testing.expect(GetRead.found);

    const CountRead = struct {
        var seen: usize = 0;
        fn read(r: *SkillRegistry) void {
            seen = r.count();
        }
    };
    CountRead.seen = 0;
    try readUnderCanceledLockWait(SkillRegistry, &reg, &reg.mutex, io, CountRead.read);
    try std.testing.expectEqual(@as(usize, 1), CountRead.seen);

    const NamesRead = struct {
        var seen: usize = 0;
        fn read(r: *SkillRegistry) void {
            var buf: [4][]const u8 = undefined;
            seen = r.names(&buf);
        }
    };
    NamesRead.seen = 0;
    try readUnderCanceledLockWait(SkillRegistry, &reg, &reg.mutex, io, NamesRead.read);
    try std.testing.expectEqual(@as(usize, 1), NamesRead.seen);
}

// The registry's three other waits-with-a-channel: `auditPolicy`,
// `toOpenAiFunctionsAlloc` and `dispatchWith` return errors, so the cancelation is
// propagated as `error.Canceled` (the only error `std.Io.Mutex.lock` has) instead
// of `error.RegistryLockFailed`, which named lock-machinery failure for it. A
// canceled wait never enters the critical section: no policy is audited, no JSON
// is printed and no handler runs.
//
// Red evidence: with `catch return error.RegistryLockFailed` the first assertion
// below reads `expected error.Canceled, found error.RegistryLockFailed`. The other
// two assertions are the same lock shape; a `try` ends the test at the first
// failure, so they are only exercised green.
test "auditPolicy, toOpenAiFunctionsAlloc and dispatchWith report a canceled lock wait as error.Canceled" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var reg = SkillRegistry.init(allocator, io);
    defer reg.deinit();
    try reg.register(.{ .name = "ping", .description = "Returns pong", .parameters = &.{}, .handler = pingHandler });

    const AuditRead = struct {
        var seen: ?anyerror = null;
        fn read(r: *SkillRegistry) void {
            seen = null;
            var health = r.auditPolicy(std.testing.allocator, .{}) catch |err| {
                seen = err;
                return;
            };
            health.deinit(std.testing.allocator);
        }
    };
    AuditRead.seen = null;
    try readUnderCanceledLockWait(SkillRegistry, &reg, &reg.mutex, io, AuditRead.read);
    try std.testing.expectEqual(@as(?anyerror, error.Canceled), AuditRead.seen);

    const FunctionsRead = struct {
        var seen: ?anyerror = null;
        fn read(r: *SkillRegistry) void {
            seen = null;
            const json = r.toOpenAiFunctionsAlloc(std.testing.allocator) catch |err| {
                seen = err;
                return;
            };
            std.testing.allocator.free(json);
        }
    };
    FunctionsRead.seen = null;
    try readUnderCanceledLockWait(SkillRegistry, &reg, &reg.mutex, io, FunctionsRead.read);
    try std.testing.expectEqual(@as(?anyerror, error.Canceled), FunctionsRead.seen);

    const DispatchRead = struct {
        var seen: ?anyerror = null;
        var ctx: SkillContext = .{ .allocator = std.testing.allocator };
        fn read(r: *SkillRegistry) void {
            seen = null;
            _ = r.dispatchWith("ping", &ctx, .null, .{}) catch |err| {
                seen = err;
            };
        }
    };
    DispatchRead.seen = null;
    try readUnderCanceledLockWait(SkillRegistry, &reg, &reg.mutex, io, DispatchRead.read);
    try std.testing.expectEqual(@as(?anyerror, error.Canceled), DispatchRead.seen);
}

test "encodeJsonObject escapes string values instead of interpolating them" {
    const allocator = std.testing.allocator;
    const payload = try encodeJsonObject(allocator, &.{
        .{ .key = "title", .value = .{ .string = "a \"b\" \\ c" } },
        .{ .key = "n", .value = .{ .integer = 7 } },
        .{ .key = "ok", .value = .{ .bool = true } },
    });
    defer allocator.free(payload);

    // Field order is the declaration order, and the quote/backslash are escaped
    // by the encoder rather than written verbatim.
    try std.testing.expectEqualStrings("{\"title\":\"a \\\"b\\\" \\\\ c\",\"n\":7,\"ok\":true}", payload);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("a \"b\" \\ c", parsed.value.object.get("title").?.string);
}

test "toOpenAiFunctionsAlloc escapes app-authored names and descriptions" {
    const allocator = std.testing.allocator;
    var reg = SkillRegistry.init(allocator, std.testing.io);
    defer reg.deinit();
    try reg.register(.{
        .name = "we\"ird\\tool",
        .description = "a \"quoted\" \\ slash",
        .parameters = &.{
            .{ .name = "q", .type = .string, .description = "back\\slash \"here\"", .required = true },
            .{ .name = "limit", .type = .number, .description = "how many" },
        },
        .handler = struct {
            fn h(_: *SkillContext, _: std.json.Value) anyerror!std.json.Value {
                return .{ .string = "ok" };
            }
        }.h,
    });

    const json = try reg.toOpenAiFunctionsAlloc(allocator);
    defer allocator.free(json);

    // The name and the parameter description carry `"` and `\`, so an
    // interpolating builder emits invalid tools JSON here — which each provider
    // rejects as a whole, taking the request with it.
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch |err| {
        std.debug.print("INVALID tools_json: {s}\n{s}\n", .{ @errorName(err), json });
        return err;
    };
    defer parsed.deinit();

    // Root is the tools array, and the entry keeps the OpenAI function shape.
    try std.testing.expect(parsed.value == .array);
    const tools = parsed.value.array.items;
    try std.testing.expectEqual(@as(usize, 1), tools.len);
    const tool = tools[0].object;
    try std.testing.expectEqualStrings("function", tool.get("type").?.string);

    const func = tool.get("function").?.object;
    try std.testing.expectEqualStrings("we\"ird\\tool", func.get("name").?.string);
    try std.testing.expectEqualStrings("a \"quoted\" \\ slash", func.get("description").?.string);

    const parameters = func.get("parameters").?.object;
    try std.testing.expectEqualStrings("object", parameters.get("type").?.string);
    const properties = parameters.get("properties").?.object;
    try std.testing.expectEqualStrings("string", properties.get("q").?.object.get("type").?.string);
    try std.testing.expectEqualStrings("number", properties.get("limit").?.object.get("type").?.string);
    // Byte-for-byte equality after a parse/print round trip, not merely "parses".
    try std.testing.expectEqualStrings("back\\slash \"here\"", properties.get("q").?.object.get("description").?.string);

    const required = parameters.get("required").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), required.len);
    try std.testing.expectEqualStrings("q", required[0].string);
}

test "toOpenAiFunctionsAlloc keeps the bytes it always emitted" {
    const allocator = std.testing.allocator;
    var reg = SkillRegistry.init(allocator, std.testing.io);
    defer reg.deinit();
    try reg.register(.{
        .name = "plain",
        .description = "d",
        .parameters = &.{
            .{ .name = "n", .type = .number, .description = "count", .required = true },
            .{ .name = "opt", .type = .boolean, .description = "flag" },
        },
        .handler = struct {
            fn h(_: *SkillContext, _: std.json.Value) anyerror!std.json.Value {
                return .{ .string = "ok" };
            }
        }.h,
    });

    const json = try reg.toOpenAiFunctionsAlloc(allocator);
    defer allocator.free(json);

    // Byte-for-byte, key order and all: for tool metadata that needs no
    // escaping, the encoder emits exactly what the interpolating builder did —
    // so this fix is invisible until a value actually carries `"` or `\`.
    try std.testing.expectEqualStrings(
        "[{\"type\":\"function\",\"function\":{\"name\":\"plain\",\"description\":\"d\",\"parameters\":{\"type\":\"object\",\"properties\":{\"n\":{\"type\":\"number\",\"description\":\"count\"},\"opt\":{\"type\":\"boolean\",\"description\":\"flag\"}},\"required\":[\"n\"]}}}]",
        json,
    );
}

test "SkillContext.requireTenant and requireIdentity refuse the zero default" {
    var sctx = SkillContext{ .allocator = std.testing.allocator };
    try std.testing.expectError(error.TenantRequired, sctx.requireTenant());
    sctx.tenant_id = 7;
    try sctx.requireTenant();
    try std.testing.expectError(error.UserRequired, sctx.requireIdentity());
    sctx.user_id = 42;
    try sctx.requireIdentity();
    // `0` is not "the default tenant" — it is the absence of one.
    sctx.tenant_id = 0;
    try std.testing.expectError(error.TenantRequired, sctx.requireIdentity());
    sctx.tenant_id = -1;
    try std.testing.expectError(error.TenantRequired, sctx.requireTenant());
    sctx.tenant_id = 7;
    sctx.user_id = -1;
    try std.testing.expectError(error.UserRequired, sctx.requireIdentity());
    sctx.user_id = 0;
    try std.testing.expectError(error.UserRequired, sctx.requireIdentity());
}

test "SkillContext.fail records a structured failure for one dispatch" {
    const allocator = std.testing.allocator;
    var registry = SkillRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    const H = struct {
        fn failing(ctx: *SkillContext, _: std.json.Value) anyerror!std.json.Value {
            return ctx.fail("rate_limited", "try later", true);
        }
        fn ok(_: *SkillContext, _: std.json.Value) anyerror!std.json.Value {
            return .{ .bool = true };
        }
    };
    try registry.register(.{ .name = "failing", .description = "", .parameters = &.{}, .handler = H.failing });
    try registry.register(.{ .name = "ok", .description = "", .parameters = &.{}, .handler = H.ok });

    var ctx = SkillContext{ .allocator = allocator };
    try std.testing.expectError(error.ToolFailed, registry.dispatch("failing", &ctx, .{ .object = .{} }));
    try std.testing.expect(ctx.failure != null);
    try std.testing.expectEqualStrings("rate_limited", ctx.failure.?.code);
    try std.testing.expectEqual(true, ctx.failure.?.retryable);

    // The next dispatch clears it: a stale failure must not leak.
    const value = try registry.dispatch("ok", &ctx, .{ .object = .{} });
    freeValue(allocator, value);
    try std.testing.expect(ctx.failure == null);
}

test "putJsonField duplicate key does not leak and maxInt(u64) timeout does not panic" {
    const allocator = std.testing.allocator;
    var obj = std.json.ObjectMap{};
    defer freeValue(allocator, .{ .object = obj });
    try putJsonField(allocator, &obj, "k", .{ .string = "first" });
    try putJsonField(allocator, &obj, "k", .{ .string = "second" });
    try std.testing.expectEqualStrings("second", obj.get("k").?.string);

    var reg = SkillRegistry.init(allocator, std.testing.io);
    defer reg.deinit();
    try reg.register(.{ .name = "ping", .description = "d", .parameters = &.{}, .handler = pingHandler });
    var ctx = SkillContext{ .allocator = allocator };
    const res = try reg.dispatchWith("ping", &ctx, .null, .{ .timeout_ms = std.math.maxInt(u64) });
    try std.testing.expectEqualStrings("pong", res.string);
}
