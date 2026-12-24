//! OpenAI-compatible chat provider with tool_calls + DeepSeek cache metrics.
//!
//! Cache strategy: static content (system + tools) FIRST → cached; dynamic LAST.
//! Tool calling: pass `ChatOpts.tools_json` (from `SkillRegistry.toOpenAiFunctionsAlloc`).

const std = @import("std");
const tokenizer = @import("tokenizer.zig");
const http_client = @import("../http/HttpClient.zig");
const key_pool = @import("key_pool.zig");
const RateLimiter = @import("../resilience/RateLimiter.zig").RateLimiter;

pub const AiProvider = struct {
    allocator: std.mem.Allocator,
    http: *http_client.HttpClient,
    endpoint: []const u8,
    api_key: []const u8,
    model: []const u8,

    /// Optional key pool for automatic key rotation on 401/403/429/402.
    /// When set (via `bindKeyPool`), a key-retryable failure swaps `api_key`
    /// to the next healthy key and retries once. The pool must outlive this
    /// provider (leased keys are borrowed).
    key_pool: ?*key_pool.KeyPool = null,
    key_index: ?usize = null,
    pool_io: ?std.Io = null,

    rate_limiter: ?RateLimiterState = null,
    max_output_tokens: usize = 4096,
    temperature: f64 = 0.7,
    /// Request-parameter dialect for this model.
    ///
    /// `null` (the default) resolves from the model name via `compatForModel` —
    /// one row per family in `profiles`. Set it to patch specific dimensions
    /// for a deployment the table cannot see (a gateway that renames models,
    /// an Azure deployment name): fields left `.auto` keep what the profile
    /// resolved.
    compat: ?ModelCompat = null,

    /// Deprecated single-dimension overrides, kept for one release. A value
    /// other than `.auto` wins over `compat` and the profile.
    token_limit_param: TokenLimitParam = .auto,
    temperature_param: TemperatureParam = .auto,
    reasoning_effort: ReasoningEffort = .auto,

    metrics: Metrics = .{},
    /// One informational line per provider, so an operator can see which
    /// dialect the framework chose for this model instead of guessing from a 400.
    compat_logged: std.atomic.Value(bool) = .init(false),

    pub const TokenLimitParam = enum { auto, max_tokens, max_completion_tokens };
    pub const ReasoningEffort = enum { auto, off, none, low, medium, high };
    pub const TemperatureParam = enum { auto, send, omit };

    /// Per-family request dialect. `.auto` means "classic OpenAI-compatible
    /// behaviour" in every dimension, so one family row describes its whole
    /// divergence from the pre-reasoning API.
    pub const ModelCompat = struct {
        token_limit: TokenLimitParam = .auto,
        temperature: TemperatureParam = .auto,
        /// Value to send on requests that carry `tools` — the only place these
        /// families insist on it. `.auto` = the family does not need it.
        reasoning_effort: ReasoningEffort = .auto,
    };

    pub const RateLimiterState = struct {
        limiter: RateLimiter,
        io: std.Io,
        mutex: std.Io.Mutex,
    };

    pub const Metrics = struct {
        total_requests: std.atomic.Value(usize) = .init(0),
        total_prompt_tokens: std.atomic.Value(usize) = .init(0),
        total_completion_tokens: std.atomic.Value(usize) = .init(0),
        cache_hit_tokens: std.atomic.Value(usize) = .init(0),
        cache_miss_tokens: std.atomic.Value(usize) = .init(0),
        rate_limited_count: std.atomic.Value(usize) = .init(0),
        error_count: std.atomic.Value(usize) = .init(0),
        tool_call_responses: std.atomic.Value(usize) = .init(0),

        /// Plain-field snapshot for external readers — avoids touching atomic
        /// `.load()` per field (and the `{d}` compile error when a Value is
        /// passed to a formatter directly).
        pub fn toStats(self: Metrics) Stats {
            return .{
                .total_requests = self.total_requests.load(.monotonic),
                .total_prompt_tokens = self.total_prompt_tokens.load(.monotonic),
                .total_completion_tokens = self.total_completion_tokens.load(.monotonic),
                .cache_hit_tokens = self.cache_hit_tokens.load(.monotonic),
                .cache_miss_tokens = self.cache_miss_tokens.load(.monotonic),
                .rate_limited_count = self.rate_limited_count.load(.monotonic),
                .error_count = self.error_count.load(.monotonic),
                .tool_call_responses = self.tool_call_responses.load(.monotonic),
            };
        }

        /// Non-atomic mirror of `Metrics` for external readers / logging.
        pub const Stats = struct {
            total_requests: usize = 0,
            total_prompt_tokens: usize = 0,
            total_completion_tokens: usize = 0,
            cache_hit_tokens: usize = 0,
            cache_miss_tokens: usize = 0,
            rate_limited_count: usize = 0,
            error_count: usize = 0,
            tool_call_responses: usize = 0,
        };

        pub fn toPrometheusFormat(self: Metrics, allocator: std.mem.Allocator, name: []const u8) ![]u8 {
            var buf: std.ArrayList(u8) = .empty;
            errdefer buf.deinit(allocator);
            try buf.print(allocator, "# HELP zigmodu_ai_provider_requests_total Chat completion requests.\n", .{});
            try buf.print(allocator, "# TYPE zigmodu_ai_provider_requests_total counter\n", .{});
            try buf.print(allocator, "zigmodu_ai_provider_requests_total{{provider=\"{s}\"}} {d}\n", .{ name, self.total_requests.load(.monotonic) });
            try buf.print(allocator, "# HELP zigmodu_ai_provider_prompt_tokens_total Prompt tokens.\n", .{});
            try buf.print(allocator, "# TYPE zigmodu_ai_provider_prompt_tokens_total counter\n", .{});
            try buf.print(allocator, "zigmodu_ai_provider_prompt_tokens_total{{provider=\"{s}\"}} {d}\n", .{ name, self.total_prompt_tokens.load(.monotonic) });
            try buf.print(allocator, "# HELP zigmodu_ai_provider_completion_tokens_total Completion tokens.\n", .{});
            try buf.print(allocator, "# TYPE zigmodu_ai_provider_completion_tokens_total counter\n", .{});
            try buf.print(allocator, "zigmodu_ai_provider_completion_tokens_total{{provider=\"{s}\"}} {d}\n", .{ name, self.total_completion_tokens.load(.monotonic) });
            try buf.print(allocator, "# HELP zigmodu_ai_provider_errors_total Provider errors.\n", .{});
            try buf.print(allocator, "# TYPE zigmodu_ai_provider_errors_total counter\n", .{});
            try buf.print(allocator, "zigmodu_ai_provider_errors_total{{provider=\"{s}\"}} {d}\n", .{ name, self.error_count.load(.monotonic) });
            try buf.print(allocator, "# HELP zigmodu_ai_provider_rate_limited_total Rate limit rejections.\n", .{});
            try buf.print(allocator, "# TYPE zigmodu_ai_provider_rate_limited_total counter\n", .{});
            try buf.print(allocator, "zigmodu_ai_provider_rate_limited_total{{provider=\"{s}\"}} {d}\n", .{ name, self.rate_limited_count.load(.monotonic) });
            try buf.print(allocator, "# HELP zigmodu_ai_provider_tool_call_responses_total Responses containing tool_calls.\n", .{});
            try buf.print(allocator, "# TYPE zigmodu_ai_provider_tool_call_responses_total counter\n", .{});
            try buf.print(allocator, "zigmodu_ai_provider_tool_call_responses_total{{provider=\"{s}\"}} {d}\n", .{ name, self.tool_call_responses.load(.monotonic) });
            return try buf.toOwnedSlice(allocator);
        }
    };

    /// One OpenAI-style tool call (owned strings when returned from `parseResponse`).
    pub const ToolCall = struct {
        id: []const u8,
        name: []const u8,
        arguments: []const u8,
    };

    pub const ChatMsg = struct {
        role: []const u8, // system | user | assistant | tool
        content: []const u8 = "",
        name: ?[]const u8 = null,
        /// Present on `tool` role messages.
        tool_call_id: ?[]const u8 = null,
        /// Present on `assistant` messages that request tools (borrowed; not freed by freeResponse).
        tool_calls: []const ToolCall = &.{},
    };

    pub const ChatOpts = struct {
        /// OpenAI `tools` JSON array (e.g. from SkillRegistry.toOpenAiFunctionsAlloc).
        tools_json: ?[]const u8 = null,
        /// Request `stream:true` for `chatStream` (SSE over `HttpClient.requestStream`).
        stream: bool = false,
    };

    pub const ChatResponse = struct {
        content: []const u8 = "",
        /// Reasoning/thinking-chain text from reasoning models (DeepSeek-R1,
        /// Qwen, …); empty for non-reasoning models. Owned like `content`.
        reasoning_content: []const u8 = "",
        role: []const u8 = "assistant",
        tool_calls: []ToolCall = &.{},
        prompt_tokens: usize = 0,
        completion_tokens: usize = 0,
        cache_hit_tokens: usize = 0,
        cache_miss_tokens: usize = 0,
        model: []const u8 = "",
    };

    pub const StreamDelta = struct {
        content_delta: ?[]const u8 = null,
        /// Incremental `reasoning_content` fragment (reasoning models only).
        reasoning_delta: ?[]const u8 = null,
        /// Set when a streamed tool_calls fragment includes a function name.
        tool_name: ?[]const u8 = null,
        /// Incremental `function.arguments` fragment (may be partial JSON).
        tool_arguments_delta: ?[]const u8 = null,
        done: bool = false,
    };
    pub const OnDelta = *const fn (*anyopaque, StreamDelta) anyerror!void;

    pub fn init(
        allocator: std.mem.Allocator,
        http: *http_client.HttpClient,
        endpoint: []const u8,
        api_key: []const u8,
        model: []const u8,
    ) AiProvider {
        return .{
            .allocator = allocator,
            .http = http,
            .endpoint = endpoint,
            .api_key = api_key,
            .model = model,
        };
    }

    pub fn enableRateLimit(self: *AiProvider, io: std.Io, tokens_per_sec: u32) !void {
        const limiter = try RateLimiter.init(
            self.allocator,
            "ai_provider",
            tokens_per_sec,
            tokens_per_sec,
        );
        self.rate_limiter = .{ .limiter = limiter, .io = io, .mutex = std.Io.Mutex.init };
    }

    /// Bind a key pool and the key currently leased from it. `chat`/`chatWith`
    /// will report failures to the pool and, for key-retryable statuses,
    /// rotate to a fresh key and retry once.
    pub fn bindKeyPool(self: *AiProvider, io: std.Io, pool: *key_pool.KeyPool, key_index: usize) void {
        self.key_pool = pool;
        self.key_index = key_index;
        self.pool_io = io;
    }

    /// The key index currently serving this provider (may differ from the
    /// original lease after an auto-rotation inside `chatWith`).
    pub fn currentKeyIndex(self: *const AiProvider) ?usize {
        return self.key_index;
    }

    /// Report success for the key that actually served the request. Prefer
    /// this over `mgr.onSuccess(lease)` when the provider may have rotated
    /// keys internally — the lease would reset the failed key.
    pub fn reportSuccess(self: *AiProvider) void {
        if (self.key_pool) |pool| {
            if (self.pool_io) |pio| {
                if (self.key_index) |idx| pool.onSuccess(pio, idx);
            }
        }
    }

    /// Report a failure for the key that actually served the request.
    pub fn reportError(self: *AiProvider, kind: key_pool.KeyErrorKind) void {
        if (self.key_pool) |pool| {
            if (self.pool_io) |pio| {
                if (self.key_index) |idx| pool.onError(pio, idx, kind);
            }
        }
    }

    pub fn deinit(self: *AiProvider) void {
        if (self.rate_limiter) |*rl| {
            rl.limiter.deinit();
        }
        self.* = undefined;
    }

    /// Free owned fields of a ChatResponse from `chat` / `chatWith` / `chatStream`.
    pub fn freeResponse(self: *AiProvider, resp: *ChatResponse) void {
        if (resp.content.len > 0) self.allocator.free(resp.content);
        if (resp.reasoning_content.len > 0) self.allocator.free(resp.reasoning_content);
        if (resp.model.len > 0) self.allocator.free(resp.model);
        for (resp.tool_calls) |tc| {
            self.allocator.free(tc.id);
            self.allocator.free(tc.name);
            self.allocator.free(tc.arguments);
        }
        if (resp.tool_calls.len > 0) self.allocator.free(resp.tool_calls);
        resp.* = .{};
    }

    pub fn chat(self: *AiProvider, messages: []const ChatMsg) !ChatResponse {
        return self.chatWith(messages, .{});
    }

    pub fn chatWith(self: *AiProvider, messages: []const ChatMsg, opts: ChatOpts) !ChatResponse {
        if (self.rate_limiter) |*rl| {
            try rl.mutex.lock(rl.io);
            defer rl.mutex.unlock(rl.io);
            if (!rl.limiter.tryAcquire()) {
                _ = self.metrics.rate_limited_count.fetchAdd(1, .monotonic);
                return error.RateLimited;
            }
        }
        return self.chatWithInner(messages, opts);
    }

    /// No rate-limit acquire — internal path shared by `chatWith` (called
    /// after the acquire above) and `chatStream`'s buffered fallback, so a
    /// failed stream doesn't consume a second quota.
    fn chatWithInner(self: *AiProvider, messages: []const ChatMsg, opts: ChatOpts) !ChatResponse {
        // Key-rotation retry loop: on a key-retryable failure (401/403/402/429)
        // swap `api_key` to the pool's next healthy key and retry once.
        var attempt: usize = 0;
        while (true) : (attempt += 1) {
            const body = try self.buildRequestBody(messages, opts);
            defer self.allocator.free(body);

            var req = http_client.HttpClient.HttpRequest.init(self.allocator, "POST", self.endpoint);
            defer req.deinit();
            try req.setHeader("Content-Type", "application/json");
            try req.setHeader("Authorization", self.api_key);
            try req.setBody(body);

            var http_resp = self.http.request(req) catch |err| {
                _ = self.metrics.error_count.fetchAdd(1, .monotonic);
                if (self.key_pool != null) self.reportError(.network);
                return mapProviderTransportError(err);
            };
            defer http_resp.deinit();

            _ = self.metrics.total_requests.fetchAdd(1, .monotonic);

            if (!http_resp.isSuccess()) {
                _ = self.metrics.error_count.fetchAdd(1, .monotonic);
                const kind = key_pool.KeyErrorKind.fromHttpStatus(http_resp.status_code);
                if (self.key_pool) |pool| {
                    const pio = self.pool_io orelse return mapHttpStatus(http_resp.status_code);
                    if (self.key_index) |idx| pool.onError(pio, idx, kind);
                    if (attempt == 0 and kind.isKeyRetryable()) {
                        if (try pool.acquire(pio)) |lease| {
                            self.api_key = lease.key;
                            self.key_index = lease.key_index;
                            continue; // retry once with the rotated key
                        }
                    }
                }
                return mapHttpStatus(http_resp.status_code);
            }

            const parsed = try self.parseResponse(http_resp.body);
            if (parsed.tool_calls.len > 0) _ = self.metrics.tool_call_responses.fetchAdd(1, .monotonic);
            return parsed;
        }
    }

    /// Stream chat completions (`stream:true`) via HttpClient.requestStream + SSE `data:` lines.
    /// Falls back to buffered `chatWith` if the transport fails before any delta.
    pub fn chatStream(
        self: *AiProvider,
        messages: []const ChatMsg,
        opts: ChatOpts,
        cb_ctx: *anyopaque,
        on_delta: OnDelta,
    ) !ChatResponse {
        if (self.rate_limiter) |*rl| {
            try rl.mutex.lock(rl.io);
            defer rl.mutex.unlock(rl.io);
            if (!rl.limiter.tryAcquire()) {
                _ = self.metrics.rate_limited_count.fetchAdd(1, .monotonic);
                return error.RateLimited;
            }
        }

        var o = opts;
        o.stream = true;
        const body = try self.buildRequestBody(messages, o);
        defer self.allocator.free(body);

        var req = http_client.HttpClient.HttpRequest.init(self.allocator, "POST", self.endpoint);
        defer req.deinit();
        try req.setHeader("Content-Type", "application/json");
        try req.setHeader("Accept", "text/event-stream");
        try req.setHeader("Authorization", self.api_key);
        try req.setBody(body);

        var acc = StreamAccum.init(self.allocator, cb_ctx, on_delta);
        defer acc.deinit();

        var http_resp = self.http.requestStream(req, &acc, StreamAccum.onChunk) catch {
            // Transport failed before useful stream — buffered fallback (ignore transport err kind).
            if (self.key_pool) |pool| {
                if (self.pool_io) |pio| {
                    if (self.key_index) |idx| pool.onError(pio, idx, .network);
                }
            }
            o.stream = false;
            var resp = try self.chatWithInner(messages, o);
            errdefer self.freeResponse(&resp);
            if (resp.reasoning_content.len > 0) {
                try on_delta(cb_ctx, .{ .reasoning_delta = resp.reasoning_content });
            }
            if (resp.content.len > 0) {
                try on_delta(cb_ctx, .{ .content_delta = resp.content });
            }
            for (resp.tool_calls) |tc| {
                try on_delta(cb_ctx, .{ .tool_name = tc.name, .tool_arguments_delta = tc.arguments });
            }
            try on_delta(cb_ctx, .{ .done = true });
            return resp;
        };
        defer http_resp.deinit();

        _ = self.metrics.total_requests.fetchAdd(1, .monotonic);
        if (!http_resp.isSuccess()) {
            _ = self.metrics.error_count.fetchAdd(1, .monotonic);
            if (self.key_pool) |pool| {
                if (self.pool_io) |pio| {
                    if (self.key_index) |idx| {
                        pool.onError(pio, idx, key_pool.KeyErrorKind.fromHttpStatus(http_resp.status_code));
                    }
                }
            }
            return mapHttpStatus(http_resp.status_code);
        }

        try acc.flush();
        if (!acc.saw_done) {
            try on_delta(cb_ctx, .{ .done = true });
        }

        const content = try self.allocator.dupe(u8, acc.content.items);
        errdefer self.allocator.free(content);
        const reasoning = try self.allocator.dupe(u8, acc.reasoning.items);
        errdefer self.allocator.free(reasoning);
        const model = try self.allocator.dupe(u8, acc.model.items);
        errdefer self.allocator.free(model);
        const tool_calls = try acc.takeToolCalls(self.allocator);
        if (tool_calls.len > 0) _ = self.metrics.tool_call_responses.fetchAdd(1, .monotonic);
        return .{
            .content = content,
            .reasoning_content = reasoning,
            .model = model,
            .role = "assistant",
            .tool_calls = tool_calls,
            .prompt_tokens = acc.prompt_tokens,
            .completion_tokens = acc.completion_tokens,
        };
    }

    /// Extract `choices[0].delta.content` from one OpenAI SSE JSON payload (no `data:` prefix).
    pub fn extractStreamDeltaContent(allocator: std.mem.Allocator, json: []const u8) !?[]const u8 {
        return extractStreamDeltaStringField(allocator, json, "content");
    }

    /// Extract `choices[0].delta.reasoning_content` from one SSE payload
    /// (reasoning models only; null when absent).
    pub fn extractStreamDeltaReasoning(allocator: std.mem.Allocator, json: []const u8) !?[]const u8 {
        return extractStreamDeltaStringField(allocator, json, "reasoning_content");
    }

    /// Shared `choices[0].delta.<field>` string extractor (caller frees).
    fn extractStreamDeltaStringField(allocator: std.mem.Allocator, json: []const u8, field: []const u8) !?[]const u8 {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch return null;
        defer parsed.deinit();
        if (parsed.value != .object) return null;
        const choices = parsed.value.object.get("choices") orelse return null;
        if (choices != .array or choices.array.items.len == 0) return null;
        const c0 = choices.array.items[0];
        if (c0 != .object) return null;
        const delta = c0.object.get("delta") orelse return null;
        if (delta != .object) return null;
        const content = delta.object.get(field) orelse return null;
        return switch (content) {
            .string => |s| try allocator.dupe(u8, s),
            else => null,
        };
    }

    /// One streamed tool_calls fragment (`choices[0].delta.tool_calls[i]`).
    pub const StreamToolCallDelta = struct {
        index: usize = 0,
        id: ?[]const u8 = null,
        name: ?[]const u8 = null,
        arguments: ?[]const u8 = null,

        pub fn deinit(self: StreamToolCallDelta, allocator: std.mem.Allocator) void {
            if (self.id) |s| allocator.free(s);
            if (self.name) |s| allocator.free(s);
            if (self.arguments) |s| allocator.free(s);
        }
    };

    /// Extract streamed `delta.tool_calls` fragments (caller frees each via `deinit`).
    pub fn extractStreamToolCallDeltas(allocator: std.mem.Allocator, json: []const u8) ![]StreamToolCallDelta {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch return &.{};
        defer parsed.deinit();
        if (parsed.value != .object) return &.{};
        const choices = parsed.value.object.get("choices") orelse return &.{};
        if (choices != .array or choices.array.items.len == 0) return &.{};
        const c0 = choices.array.items[0];
        if (c0 != .object) return &.{};
        const delta = c0.object.get("delta") orelse return &.{};
        if (delta != .object) return &.{};
        const tcs = delta.object.get("tool_calls") orelse return &.{};
        if (tcs != .array or tcs.array.items.len == 0) return &.{};

        var list = try allocator.alloc(StreamToolCallDelta, tcs.array.items.len);
        var n: usize = 0;
        errdefer {
            for (list[0..n]) |d| d.deinit(allocator);
            allocator.free(list);
        }
        for (tcs.array.items) |item| {
            if (item != .object) continue;
            var d: StreamToolCallDelta = .{};
            errdefer d.deinit(allocator);
            if (item.object.get("index")) |idx| {
                d.index = switch (idx) {
                    .integer => |i| if (i < 0) 0 else @intCast(i),
                    else => 0,
                };
            }
            if (item.object.get("id")) |idv| {
                if (idv == .string) d.id = try allocator.dupe(u8, idv.string);
            }
            if (item.object.get("function")) |fnv| {
                if (fnv == .object) {
                    if (fnv.object.get("name")) |nv| {
                        if (nv == .string) d.name = try allocator.dupe(u8, nv.string);
                    }
                    if (fnv.object.get("arguments")) |av| {
                        if (av == .string) d.arguments = try allocator.dupe(u8, av.string);
                    }
                }
            }
            list[n] = d;
            n += 1;
        }
        if (n == 0) {
            allocator.free(list);
            return &.{};
        }
        if (n < list.len) list = try allocator.realloc(list, n);
        return list;
    }

    /// Everything the request builder needs, resolved once: the family profile,
    /// patched by `compat`, then by the deprecated single-dimension overrides.
    /// Keeping the precedence in one function is the point — three separate
    /// lookups drifted apart once already.
    pub const ResolvedCompat = struct {
        compat: ModelCompat,
        /// `reasoning_effort` was pinned by the caller (compat patch or the
        /// deprecated alias), so it is sent on every request. A value that came
        /// from the family profile is sent only where that family requires it.
        effort_pinned: bool = false,
    };

    pub fn resolveCompat(self: AiProvider) ResolvedCompat {
        var resolved = ResolvedCompat{ .compat = compatForModel(self.model) };
        if (self.compat) |patch| {
            if (patch.token_limit != .auto) resolved.compat.token_limit = patch.token_limit;
            if (patch.temperature != .auto) resolved.compat.temperature = patch.temperature;
            if (patch.reasoning_effort != .auto) {
                resolved.compat.reasoning_effort = patch.reasoning_effort;
                resolved.effort_pinned = true;
            }
        }
        if (self.token_limit_param != .auto) resolved.compat.token_limit = self.token_limit_param;
        if (self.temperature_param != .auto) resolved.compat.temperature = self.temperature_param;
        if (self.reasoning_effort != .auto) {
            resolved.compat.reasoning_effort = self.reasoning_effort;
            resolved.effort_pinned = true;
        }
        return resolved;
    }

    /// Name of the output-token cap field for this provider's backend.
    pub fn tokenLimitField(self: AiProvider) []const u8 {
        return switch (self.resolveCompat().compat.token_limit) {
            .max_tokens => "max_tokens",
            .max_completion_tokens => "max_completion_tokens",
            // `.auto` with no family row: a classic OpenAI-compatible server.
            .auto => "max_tokens",
        };
    }

    /// Whether the request body carries `temperature`.
    pub fn sendsTemperature(self: AiProvider) bool {
        return switch (self.resolveCompat().compat.temperature) {
            .omit => false,
            .send, .auto => true,
        };
    }

    /// `reasoning_effort` to emit, or null to omit the field.
    pub fn reasoningEffortValue(self: AiProvider, has_tools: bool) ?[]const u8 {
        const resolved = self.resolveCompat();
        // A profile value is a requirement of the tool-calling path only; a
        // pinned value is the caller's instruction and applies everywhere.
        if (!resolved.effort_pinned and !has_tools) return null;
        return effortName(resolved.compat.reasoning_effort);
    }

    /// One informational line per provider describing the resolved dialect, so
    /// a 400 is not the first place an operator learns what was sent.
    ///
    /// It reports the *capability*, not the first request's shape: a
    /// profile-driven `reasoning_effort` is tagged `(tools only)` because it is
    /// sent only on requests that carry tools, and logging the first request
    /// would make that look like "never".
    fn logResolvedCompat(self: *AiProvider) void {
        if (self.compat_logged.swap(true, .monotonic)) return;
        const resolved = self.resolveCompat();
        const effort = effortName(resolved.compat.reasoning_effort) orelse "omitted";
        const qualifier: []const u8 = if (effortName(resolved.compat.reasoning_effort) != null and !resolved.effort_pinned) " (tools only)" else "";
        std.log.info("[ai] model={s} compat: token={s} temperature={s} reasoning_effort={s}{s}", .{
            self.model,
            self.tokenLimitField(),
            if (self.sendsTemperature()) "send" else "omit",
            effort,
            qualifier,
        });
    }

    pub fn buildRequestBody(self: *AiProvider, messages: []const ChatMsg, opts: ChatOpts) ![]const u8 {
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(self.allocator);
        const a = self.allocator;

        try buf.appendSlice(a, "{\"model\":\"");
        try escapeJson(a, &buf, self.model);
        try buf.appendSlice(a, "\",\"messages\":[");
        for (messages, 0..) |m, i| {
            if (i > 0) try buf.appendSlice(a, ",");
            try buf.appendSlice(a, "{\"role\":\"");
            try buf.appendSlice(a, m.role);
            try buf.appendSlice(a, "\"");
            if (m.tool_call_id) |tid| {
                try buf.appendSlice(a, ",\"tool_call_id\":\"");
                try escapeJson(a, &buf, tid);
                try buf.appendSlice(a, "\"");
            }
            if (m.name) |n| {
                try buf.appendSlice(a, ",\"name\":\"");
                try escapeJson(a, &buf, n);
                try buf.appendSlice(a, "\"");
            }
            try buf.appendSlice(a, ",\"content\":\"");
            try escapeJson(a, &buf, m.content);
            try buf.appendSlice(a, "\"");
            if (m.tool_calls.len > 0) {
                try buf.appendSlice(a, ",\"tool_calls\":[");
                for (m.tool_calls, 0..) |tc, ti| {
                    if (ti > 0) try buf.appendSlice(a, ",");
                    try buf.appendSlice(a, "{\"id\":\"");
                    try escapeJson(a, &buf, tc.id);
                    try buf.appendSlice(a, "\",\"type\":\"function\",\"function\":{\"name\":\"");
                    try escapeJson(a, &buf, tc.name);
                    try buf.appendSlice(a, "\",\"arguments\":\"");
                    try escapeJson(a, &buf, tc.arguments);
                    try buf.appendSlice(a, "\"}}");
                }
                try buf.appendSlice(a, "]");
            }
            try buf.appendSlice(a, "}");
        }
        try buf.appendSlice(a, "]");
        // An empty `tools_json` is the caller saying "no tools", not a JSON
        // fragment — emitting it would produce `"tools":,` and an invalid body.
        const tools: []const u8 = opts.tools_json orelse "";
        const has_tools = tools.len > 0;
        if (has_tools) {
            try buf.appendSlice(a, ",\"tools\":");
            try buf.appendSlice(a, tools);
        }
        try buf.appendSlice(a, ",\"");
        try buf.appendSlice(a, self.tokenLimitField());
        try buf.appendSlice(a, "\":");
        try buf.print(a, "{d}", .{self.max_output_tokens});
        if (self.sendsTemperature()) {
            try buf.appendSlice(a, ",\"temperature\":");
            try buf.print(a, "{d}", .{self.temperature});
        }
        // `tools` is decided by the caller, so the effort rule needs to see it:
        // gpt-6 only insists on `reasoning_effort` when tools are present.
        self.logResolvedCompat();
        if (self.reasoningEffortValue(has_tools)) |effort| {
            try buf.appendSlice(a, ",\"reasoning_effort\":\"");
            try buf.appendSlice(a, effort);
            try buf.appendSlice(a, "\"");
        }
        if (opts.stream) {
            try buf.appendSlice(a, ",\"stream\":true}");
        } else {
            try buf.appendSlice(a, ",\"stream\":false}");
        }
        return try buf.toOwnedSlice(a);
    }

    pub fn parseResponse(self: *AiProvider, body: []const u8) !ChatResponse {
        var resp = ChatResponse{};
        errdefer self.freeResponse(&resp);

        // Prefer structured JSON parse for tool_calls.
        if (std.json.parseFromSlice(std.json.Value, self.allocator, body, .{})) |parsed| {
            defer parsed.deinit();
            if (parsed.value == .object) {
                try self.fillFromJson(&resp, parsed.value.object);
                _ = self.metrics.total_prompt_tokens.fetchAdd(resp.prompt_tokens, .monotonic);
                _ = self.metrics.total_completion_tokens.fetchAdd(resp.completion_tokens, .monotonic);
                _ = self.metrics.cache_hit_tokens.fetchAdd(resp.cache_hit_tokens, .monotonic);
                _ = self.metrics.cache_miss_tokens.fetchAdd(resp.cache_miss_tokens, .monotonic);
                return resp;
            }
        } else |err| {
            std.log.warn("[AiProvider] response JSON parse failed, falling back to content scrape: {}", .{err});
        }

        // Fallback: content string scrape
        if (std.mem.indexOf(u8, body, "\"content\":\"")) |start| {
            const cs = start + "\"content\":\"".len;
            var i: usize = cs;
            while (i < body.len) : (i += 1) {
                if (body[i] == '"' and (i == 0 or body[i - 1] != '\\')) {
                    resp.content = try self.allocator.dupe(u8, body[cs..i]);
                    break;
                }
            }
        }
        if (resp.content.len == 0) resp.content = try self.allocator.dupe(u8, "");

        resp.prompt_tokens = extractIntField(body, "\"prompt_tokens\":") orelse 0;
        resp.completion_tokens = extractIntField(body, "\"completion_tokens\":") orelse 0;
        resp.cache_hit_tokens = extractIntField(body, "\"prompt_cache_hit_tokens\":") orelse 0;
        resp.cache_miss_tokens = extractIntField(body, "\"prompt_cache_miss_tokens\":") orelse 0;

        _ = self.metrics.total_prompt_tokens.fetchAdd(resp.prompt_tokens, .monotonic);
        _ = self.metrics.total_completion_tokens.fetchAdd(resp.completion_tokens, .monotonic);
        _ = self.metrics.cache_hit_tokens.fetchAdd(resp.cache_hit_tokens, .monotonic);
        _ = self.metrics.cache_miss_tokens.fetchAdd(resp.cache_miss_tokens, .monotonic);
        return resp;
    }

    fn fillFromJson(self: *AiProvider, resp: *ChatResponse, root: std.json.ObjectMap) !void {
        if (root.get("usage")) |usage_v| {
            if (usage_v == .object) {
                const u = usage_v.object;
                resp.prompt_tokens = jsonInt(u.get("prompt_tokens"));
                resp.completion_tokens = jsonInt(u.get("completion_tokens"));
                resp.cache_hit_tokens = jsonInt(u.get("prompt_cache_hit_tokens"));
                resp.cache_miss_tokens = jsonInt(u.get("prompt_cache_miss_tokens"));
            }
        }
        if (root.get("model")) |m| {
            // dupe: the parsed JSON arena is freed before the response is used.
            if (m == .string) resp.model = try self.allocator.dupe(u8, m.string);
        }
        const choices = root.get("choices") orelse {
            resp.content = try self.allocator.dupe(u8, "");
            return;
        };
        if (choices != .array or choices.array.items.len == 0) {
            resp.content = try self.allocator.dupe(u8, "");
            return;
        }
        const choice0 = choices.array.items[0];
        if (choice0 != .object) {
            resp.content = try self.allocator.dupe(u8, "");
            return;
        }
        const msg = choice0.object.get("message") orelse {
            resp.content = try self.allocator.dupe(u8, "");
            return;
        };
        if (msg != .object) {
            resp.content = try self.allocator.dupe(u8, "");
            return;
        }
        if (msg.object.get("content")) |c| {
            switch (c) {
                .string => |s| resp.content = try self.allocator.dupe(u8, s),
                .null => resp.content = try self.allocator.dupe(u8, ""),
                else => resp.content = try self.allocator.dupe(u8, ""),
            }
        } else {
            resp.content = try self.allocator.dupe(u8, "");
        }
        // Reasoning models (DeepSeek-R1, Qwen, …) put the thinking chain in
        // `message.reasoning_content`. Mirror the content handling exactly.
        const reasoning = try readMsgStringField(msg.object, "reasoning_content", self.allocator);
        resp.reasoning_content = reasoning;
        if (msg.object.get("tool_calls")) |tcs| {
            if (tcs == .array and tcs.array.items.len > 0) {
                var list = try self.allocator.alloc(ToolCall, tcs.array.items.len);
                var n: usize = 0;
                errdefer {
                    for (list[0..n]) |tc| {
                        self.allocator.free(tc.id);
                        self.allocator.free(tc.name);
                        self.allocator.free(tc.arguments);
                    }
                    self.allocator.free(list);
                }
                for (tcs.array.items) |item| {
                    if (item != .object) continue;
                    const id = if (item.object.get("id")) |v| switch (v) {
                        .string => |s| s,
                        else => "",
                    } else "";
                    const fn_obj = item.object.get("function") orelse continue;
                    if (fn_obj != .object) continue;
                    const name = if (fn_obj.object.get("name")) |v| switch (v) {
                        .string => |s| s,
                        else => continue,
                    } else continue;
                    const args = if (fn_obj.object.get("arguments")) |v| switch (v) {
                        .string => |s| s,
                        else => "{}",
                    } else "{}";
                    const id_copy = try self.allocator.dupe(u8, id);
                    errdefer self.allocator.free(id_copy);
                    const name_copy = try self.allocator.dupe(u8, name);
                    errdefer self.allocator.free(name_copy);
                    const args_copy = try self.allocator.dupe(u8, args);
                    list[n] = .{
                        .id = id_copy,
                        .name = name_copy,
                        .arguments = args_copy,
                    };
                    n += 1;
                }
                if (n == 0) {
                    self.allocator.free(list);
                } else if (n < list.len) {
                    resp.tool_calls = try self.allocator.realloc(list, n);
                } else {
                    resp.tool_calls = list;
                }
            }
        }
    }

    /// Read a string field from an assistant message object, duplicating it
    /// into `allocator`; missing / null / non-string → owned `""` (no error).
    fn readMsgStringField(msg: std.json.ObjectMap, key: []const u8, allocator: std.mem.Allocator) ![]const u8 {
        const v = msg.get(key) orelse return try allocator.dupe(u8, "");
        return switch (v) {
            .string => |s| try allocator.dupe(u8, s),
            else => try allocator.dupe(u8, ""),
        };
    }

    pub fn buildMessages(
        allocator: std.mem.Allocator,
        system_prompt: ?[]const u8,
        memories: []const []const u8,
        history: []const ChatMsg,
        user_msg: []const u8,
    ) ![]ChatMsg {
        var count: usize = 0;
        if (system_prompt != null) count += 1;
        count += memories.len;
        count += history.len;
        count += 1;

        var msgs = try allocator.alloc(ChatMsg, count);
        var idx: usize = 0;
        if (system_prompt) |sp| {
            msgs[idx] = .{ .role = "system", .content = sp };
            idx += 1;
        }
        for (memories) |mem| {
            msgs[idx] = .{ .role = "system", .content = mem };
            idx += 1;
        }
        for (history) |h| {
            msgs[idx] = h;
            idx += 1;
        }
        msgs[idx] = .{ .role = "user", .content = user_msg };
        return msgs;
    }

    pub fn countTokens(_: *AiProvider, messages: []const ChatMsg) usize {
        return tokenizer.estimateMessages(messages);
    }

    pub fn fitsBudget(self: *AiProvider, messages: []const ChatMsg, context_limit: usize) bool {
        const est = tokenizer.estimateMessages(messages);
        const budget = (context_limit / 5) * 4 + ((context_limit % 5) * 4) / 5;
        return est +| self.max_output_tokens < budget;
    }

    pub fn cacheHitRatio(self: *AiProvider) f64 {
        const total = self.metrics.cache_hit_tokens.load(.monotonic) + self.metrics.cache_miss_tokens.load(.monotonic);
        if (total == 0) return 0;
        return @as(f64, @floatFromInt(self.metrics.cache_hit_tokens.load(.monotonic))) / @as(f64, @floatFromInt(total));
    }
};

const StreamAccum = struct {
    allocator: std.mem.Allocator,
    cb_ctx: *anyopaque,
    on_delta: AiProvider.OnDelta,
    carry: std.ArrayList(u8),
    content: std.ArrayList(u8),
    reasoning: std.ArrayList(u8),
    model: std.ArrayList(u8),
    pending_tools: std.ArrayList(PendingTool),
    saw_done: bool = false,
    prompt_tokens: usize = 0,
    completion_tokens: usize = 0,

    const PendingTool = struct {
        index: usize,
        id: std.ArrayList(u8) = .empty,
        name: std.ArrayList(u8) = .empty,
        arguments: std.ArrayList(u8) = .empty,

        fn deinit(self: *PendingTool, allocator: std.mem.Allocator) void {
            self.id.deinit(allocator);
            self.name.deinit(allocator);
            self.arguments.deinit(allocator);
        }
    };

    fn init(allocator: std.mem.Allocator, cb_ctx: *anyopaque, on_delta: AiProvider.OnDelta) StreamAccum {
        return .{
            .allocator = allocator,
            .cb_ctx = cb_ctx,
            .on_delta = on_delta,
            .carry = .empty,
            .content = .empty,
            .reasoning = .empty,
            .model = .empty,
            .pending_tools = .empty,
        };
    }

    fn deinit(self: *StreamAccum) void {
        self.carry.deinit(self.allocator);
        self.content.deinit(self.allocator);
        self.reasoning.deinit(self.allocator);
        self.model.deinit(self.allocator);
        for (self.pending_tools.items) |*t| t.deinit(self.allocator);
        self.pending_tools.deinit(self.allocator);
    }

    fn onChunk(ctx: *anyopaque, chunk: []const u8) anyerror!void {
        const self: *StreamAccum = @ptrCast(@alignCast(ctx));
        try self.carry.appendSlice(self.allocator, chunk);
        try self.drainLines(false);
    }

    fn flush(self: *StreamAccum) !void {
        try self.drainLines(true);
    }

    fn drainLines(self: *StreamAccum, final: bool) !void {
        while (true) {
            const nl = std.mem.indexOfScalar(u8, self.carry.items, '\n') orelse {
                if (final and self.carry.items.len > 0) {
                    try self.handleLine(std.mem.trim(u8, self.carry.items, "\r"));
                    self.carry.clearRetainingCapacity();
                }
                return;
            };
            var line = self.carry.items[0..nl];
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
            try self.handleLine(line);
            const rest = self.carry.items.len - (nl + 1);
            std.mem.copyForwards(u8, self.carry.items[0..rest], self.carry.items[nl + 1 ..]);
            try self.carry.resize(self.allocator, rest);
        }
    }

    fn handleLine(self: *StreamAccum, line: []const u8) !void {
        if (line.len == 0) return;
        if (!std.mem.startsWith(u8, line, "data:")) return;
        const payload = std.mem.trim(u8, line["data:".len..], " \t");
        if (std.mem.eql(u8, payload, "[DONE]")) {
            self.saw_done = true;
            try self.on_delta(self.cb_ctx, .{ .done = true });
            return;
        }
        if (extractIntField(payload, "\"prompt_tokens\":")) |n| self.prompt_tokens = n;
        if (extractIntField(payload, "\"completion_tokens\":")) |n| self.completion_tokens = n;
        if (extractStringField(payload, "\"model\":")) |m| {
            self.model.clearRetainingCapacity();
            try self.model.appendSlice(self.allocator, m);
        }

        const delta = try AiProvider.extractStreamDeltaContent(self.allocator, payload);
        if (delta) |d| {
            defer self.allocator.free(d);
            if (d.len > 0) {
                try self.content.appendSlice(self.allocator, d);
                try self.on_delta(self.cb_ctx, .{ .content_delta = d });
            }
        }

        const rdelta = try AiProvider.extractStreamDeltaReasoning(self.allocator, payload);
        if (rdelta) |d| {
            defer self.allocator.free(d);
            if (d.len > 0) {
                try self.reasoning.appendSlice(self.allocator, d);
                try self.on_delta(self.cb_ctx, .{ .reasoning_delta = d });
            }
        }

        const tcds = try AiProvider.extractStreamToolCallDeltas(self.allocator, payload);
        defer {
            for (tcds) |d| d.deinit(self.allocator);
            if (tcds.len > 0) self.allocator.free(tcds);
        }
        for (tcds) |d| {
            try self.mergeToolDelta(d);
            try self.on_delta(self.cb_ctx, .{
                .tool_name = d.name,
                .tool_arguments_delta = d.arguments,
            });
        }
    }

    fn mergeToolDelta(self: *StreamAccum, d: AiProvider.StreamToolCallDelta) !void {
        const slot = try self.ensurePending(d.index);
        if (d.id) |id| {
            slot.id.clearRetainingCapacity();
            try slot.id.appendSlice(self.allocator, id);
        }
        if (d.name) |name| {
            try slot.name.appendSlice(self.allocator, name);
        }
        if (d.arguments) |args| {
            try slot.arguments.appendSlice(self.allocator, args);
        }
    }

    fn ensurePending(self: *StreamAccum, index: usize) !*PendingTool {
        for (self.pending_tools.items) |*t| {
            if (t.index == index) return t;
        }
        try self.pending_tools.append(self.allocator, .{ .index = index });
        return &self.pending_tools.items[self.pending_tools.items.len - 1];
    }

    fn takeToolCalls(self: *StreamAccum, allocator: std.mem.Allocator) ![]AiProvider.ToolCall {
        if (self.pending_tools.items.len == 0) return &.{};
        const out = try allocator.alloc(AiProvider.ToolCall, self.pending_tools.items.len);
        errdefer allocator.free(out);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |tc| {
                allocator.free(tc.id);
                allocator.free(tc.name);
                allocator.free(tc.arguments);
            }
        }
        for (self.pending_tools.items) |*t| {
            const id_copy = try allocator.dupe(u8, t.id.items);
            errdefer allocator.free(id_copy);
            const name_copy = try allocator.dupe(u8, t.name.items);
            errdefer allocator.free(name_copy);
            const args_copy = try allocator.dupe(u8, t.arguments.items);
            out[n] = .{
                .id = id_copy,
                .name = name_copy,
                .arguments = args_copy,
            };
            n += 1;
        }
        for (self.pending_tools.items) |*t| t.deinit(self.allocator);
        self.pending_tools.clearRetainingCapacity();
        return out;
    }
};

fn mapHttpStatus(status: u16) anyerror {
    return switch (status) {
        401, 403 => error.AuthError,
        429 => error.RateLimited,
        500, 502, 503, 504 => error.UpstreamError,
        else => error.ProviderError,
    };
}

fn mapProviderTransportError(err: anyerror) anyerror {
    return switch (err) {
        error.TlsHandshakeFailed => error.TlsHandshakeFailed,
        error.DnsFailed => error.DnsFailed,
        error.ConnectionRefused => error.ConnectionRefused,
        error.NetworkUnreachable => error.NetworkUnreachable,
        error.Timeout => error.Timeout,
        error.RateLimited => error.RateLimited,
        else => error.ConnectionError,
    };
}

fn jsonInt(v: ?std.json.Value) usize {
    const x = v orelse return 0;
    return switch (x) {
        .integer => |i| if (i < 0) 0 else std.math.lossyCast(usize, i),
        // A token count is a float in some APIs, and `@intFromFloat` of a huge
        // or non-finite one (`1e999` parses to inf) is undefined behaviour —
        // `f < 0` alone does not catch either.
        .float => |f| if (std.math.isFinite(f) and f >= 0) std.math.lossyCast(usize, f) else 0,
        else => 0,
    };
}

fn extractIntField(body: []const u8, field: []const u8) ?usize {
    const start = std.mem.indexOf(u8, body, field) orelse return null;
    const vs = start + field.len;
    var i: usize = vs;
    while (i < body.len and (body[i] == ' ' or body[i] == '\t')) : (i += 1) {}
    if (i >= body.len) return null;
    var n: usize = 0;
    while (i < body.len and body[i] >= '0' and body[i] <= '9') : (i += 1) {
        // Saturate rather than wrap: a long digit run is a malformed counter,
        // and `n * 10 + d` is a checked panic in Debug/ReleaseSafe.
        n = std.math.mul(usize, n, 10) catch return std.math.maxInt(usize);
        n = std.math.add(usize, n, body[i] - '0') catch return std.math.maxInt(usize);
    }
    return n;
}

/// Extract a JSON string field value, e.g. `"model":"deepseek-chat"`.
/// Returns the value (not owned) or null when absent.
fn extractStringField(body: []const u8, field: []const u8) ?[]const u8 {
    const start = std.mem.indexOf(u8, body, field) orelse return null;
    var i = start + field.len;
    while (i < body.len and (body[i] == ' ' or body[i] == '\t')) : (i += 1) {}
    if (i >= body.len or body[i] != '"') return null;
    const vs = i + 1;
    const end = std.mem.indexOfScalarPos(u8, body, vs, '"') orelse return null;
    return body[vs..end];
}

fn escapeJson(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '"' => try buf.appendSlice(allocator, "\\\""),
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '\n' => try buf.appendSlice(allocator, "\\n"),
            '\r' => try buf.appendSlice(allocator, "\\r"),
            '\t' => try buf.appendSlice(allocator, "\\t"),
            else => try buf.append(allocator, c),
        }
    }
}

/// Value to put in the request for `effort`, or null to omit the field.
///
/// `.off` omits the field; `.none` sends the JSON literal `"none"`. They are not
/// interchangeable: on `/v1/chat/completions` a tool-carrying request that
/// *omits* the field is rejected, and only the literal `"none"` is accepted.
fn effortName(effort: AiProvider.ReasoningEffort) ?[]const u8 {
    return switch (effort) {
        .auto, .off => null,
        .none => "none",
        .low => "low",
        .medium => "medium",
        .high => "high",
    };
}

/// Request dialect per model family — the single place model knowledge lives.
///
/// A family that behaves like the classic OpenAI API is simply omitted. Adding
/// a family is one row; nothing else in this file names a model.
const compat_profiles = [_]struct { prefix: []const u8, compat: AiProvider.ModelCompat }{
    // Reasoning-era families: renamed output cap, and they reject a temperature
    // other than the server default.
    .{
        .prefix = "gpt-6",
        .compat = .{
            .token_limit = .max_completion_tokens,
            .temperature = .omit,
            // With function tools on `/v1/chat/completions`, gpt-6 accepts only
            // the literal "none": omitting the field is a 400 too, and so is
            // "medium" / "low" / "high" (those belong to the Responses API).
            .reasoning_effort = .none,
        },
    },
    .{ .prefix = "gpt-5", .compat = .{ .token_limit = .max_completion_tokens, .temperature = .omit } },
    .{ .prefix = "o1", .compat = .{ .token_limit = .max_completion_tokens, .temperature = .omit } },
    .{ .prefix = "o3", .compat = .{ .token_limit = .max_completion_tokens, .temperature = .omit } },
    .{ .prefix = "o4", .compat = .{ .token_limit = .max_completion_tokens, .temperature = .omit } },
};

/// Resolve a model name to its family profile.
///
/// Gateways prefix names (`openrouter/openai/gpt-5-mini`), so the last path
/// segment is matched too. An unknown name — an Azure deployment, a renamed
/// proxy, next quarter's model — gets the classic profile, which is what every
/// non-OpenAI backend implements; pin `AiProvider.compat` when that is wrong.
fn compatForModel(model: []const u8) AiProvider.ModelCompat {
    const tail = if (std.mem.lastIndexOfScalar(u8, model, '/')) |i| model[i + 1 ..] else model;
    for (compat_profiles) |row| {
        if (std.ascii.startsWithIgnoreCase(model, row.prefix)) return row.compat;
        if (std.ascii.startsWithIgnoreCase(tail, row.prefix)) return row.compat;
    }
    return .{};
}

test "AiProvider buildMessages cache order" {
    const a = std.testing.allocator;
    const history = &[_]AiProvider.ChatMsg{
        .{ .role = "user", .content = "old question" },
        .{ .role = "assistant", .content = "old answer" },
    };
    const memories = &[_][]const u8{"User prefers short answers"};

    const msgs = try AiProvider.buildMessages(a, "You are helpful.", memories, history, "new question");
    defer a.free(msgs);

    try std.testing.expectEqual(@as(usize, 5), msgs.len);
    try std.testing.expectEqualStrings("system", msgs[0].role);
    try std.testing.expectEqualStrings("new question", msgs[4].content);
}

test "AiProvider buildRequestBody includes tools" {
    const a = std.testing.allocator;
    var http = http_client.HttpClient.init(a, std.testing.io, 1, 5000);
    defer http.deinit();
    var p = AiProvider.init(a, &http, "https://api.test/v1", "Bearer sk-xxx", "deepseek-v4-flash");

    const msgs = &[_]AiProvider.ChatMsg{
        .{ .role = "user", .content = "Hi" },
    };
    const tools =
        \\[{"type":"function","function":{"name":"ping","description":"pong","parameters":{"type":"object","properties":{},"required":[]}}}]
    ;
    const body = try p.buildRequestBody(msgs, .{ .tools_json = tools });
    defer a.free(body);

    try std.testing.expect(std.mem.indexOf(u8, body, "\"tools\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"name\":\"ping\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"stream\":false") != null);
}

test "AiProvider buildRequestBody sends max_completion_tokens to reasoning-era OpenAI models" {
    const a = std.testing.allocator;
    var http = http_client.HttpClient.init(a, std.testing.io, 1, 5000);
    defer http.deinit();

    const msgs = &[_]AiProvider.ChatMsg{.{ .role = "user", .content = "Hi" }};
    const models = [_][]const u8{ "gpt-6-luna", "gpt-5-mini", "gpt-5", "openai/o3-pro", "O1-PREVIEW" };
    for (models) |model| {
        var p = AiProvider.init(a, &http, "https://api.test/v1", "Bearer sk-xxx", model);
        p.max_output_tokens = 1234;
        const body = try p.buildRequestBody(msgs, .{});
        defer a.free(body);

        try std.testing.expect(std.mem.indexOf(u8, body, "\"max_completion_tokens\":1234") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "\"max_tokens\":") == null);
        // Same family, same restriction: a non-default temperature is rejected,
        // so the field must be absent (the server default applies).
        try std.testing.expect(std.mem.indexOf(u8, body, "\"temperature\":") == null);
        try std.testing.expect(std.mem.indexOf(u8, body, "\"stream\":false") != null);
    }
}

test "AiProvider buildRequestBody keeps max_tokens for other backends" {
    const a = std.testing.allocator;
    var http = http_client.HttpClient.init(a, std.testing.io, 1, 5000);
    defer http.deinit();

    const msgs = &[_]AiProvider.ChatMsg{.{ .role = "user", .content = "Hi" }};
    // gpt-4o predates the rename and still takes `max_tokens`.
    const models = [_][]const u8{ "deepseek-v4-flash", "qwen-max", "gpt-4o", "llama-3.1-70b" };
    for (models) |model| {
        var p = AiProvider.init(a, &http, "https://api.test/v1", "Bearer sk-xxx", model);
        p.max_output_tokens = 1234;
        const body = try p.buildRequestBody(msgs, .{});
        defer a.free(body);

        try std.testing.expect(std.mem.indexOf(u8, body, "\"max_tokens\":1234") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "max_completion_tokens") == null);
        // Classic chat models still take the configured temperature.
        try std.testing.expect(std.mem.indexOf(u8, body, "\"temperature\":0.7") != null);
    }
}

test "AiProvider temperature_param overrides model detection" {
    const a = std.testing.allocator;
    var http = http_client.HttpClient.init(a, std.testing.io, 1, 5000);
    defer http.deinit();
    const msgs = &[_]AiProvider.ChatMsg{.{ .role = "user", .content = "Hi" }};

    var reasoning = AiProvider.init(a, &http, "https://api.test/v1", "Bearer sk-xxx", "gpt-6-luna");
    try std.testing.expectEqual(AiProvider.TemperatureParam.auto, reasoning.temperature_param);
    try std.testing.expect(!reasoning.sendsTemperature());
    reasoning.temperature_param = .send;
    try std.testing.expect(reasoning.sendsTemperature());
    const sent = try reasoning.buildRequestBody(msgs, .{});
    defer a.free(sent);
    try std.testing.expect(std.mem.indexOf(u8, sent, "\"temperature\":0.7") != null);

    var classic = AiProvider.init(a, &http, "https://api.test/v1", "Bearer sk-xxx", "deepseek-v4-flash");
    try std.testing.expect(classic.sendsTemperature());
    classic.temperature_param = .omit;
    try std.testing.expect(!classic.sendsTemperature());
    const omitted = try classic.buildRequestBody(msgs, .{});
    defer a.free(omitted);
    try std.testing.expect(std.mem.indexOf(u8, omitted, "\"temperature\":") == null);
    // The body stays valid JSON without the field.
    try std.testing.expect(std.mem.indexOf(u8, omitted, "\"max_tokens\":4096,\"stream\":false}") != null);
}

test "AiProvider token_limit_param overrides model detection" {
    const a = std.testing.allocator;
    var http = http_client.HttpClient.init(a, std.testing.io, 1, 5000);
    defer http.deinit();
    const msgs = &[_]AiProvider.ChatMsg{.{ .role = "user", .content = "Hi" }};

    var reasoning = AiProvider.init(a, &http, "https://api.test/v1", "Bearer sk-xxx", "gpt-5-mini");
    try std.testing.expectEqual(AiProvider.TokenLimitParam.auto, reasoning.token_limit_param);
    reasoning.token_limit_param = .max_tokens;
    const legacy_body = try reasoning.buildRequestBody(msgs, .{});
    defer a.free(legacy_body);
    try std.testing.expect(std.mem.indexOf(u8, legacy_body, "\"max_tokens\":4096") != null);
    try std.testing.expect(std.mem.indexOf(u8, legacy_body, "max_completion_tokens") == null);

    var legacy = AiProvider.init(a, &http, "https://api.test/v1", "Bearer sk-xxx", "deepseek-v4-flash");
    legacy.token_limit_param = .max_completion_tokens;
    const new_body = try legacy.buildRequestBody(msgs, .{});
    defer a.free(new_body);
    try std.testing.expect(std.mem.indexOf(u8, new_body, "\"max_completion_tokens\":4096") != null);
    try std.testing.expect(std.mem.indexOf(u8, new_body, "\"max_tokens\":") == null);
}

test "AiProvider sends reasoning_effort for gpt-6 tool calls" {
    const a = std.testing.allocator;
    var http = http_client.HttpClient.init(a, std.testing.io, 1, 5000);
    defer http.deinit();
    const msgs = &[_]AiProvider.ChatMsg{.{ .role = "user", .content = "Hi" }};
    const tools =
        \\[{"type":"function","function":{"name":"ping","parameters":{"type":"object","properties":{}}}}]
    ;

    // gpt-6 rejects a tool-calling request that omits the field; on
    // /v1/chat/completions only the literal "none" is accepted ("medium" is a
    // 400 as well).
    var gpt6 = AiProvider.init(a, &http, "https://api.test/v1", "Bearer sk-xxx", "gpt-6-luna");
    const with_tools = try gpt6.buildRequestBody(msgs, .{ .tools_json = tools });
    defer a.free(with_tools);
    try std.testing.expect(std.mem.indexOf(u8, with_tools, "\"reasoning_effort\":\"none\"") != null);
    // Same model family, so the temperature rule still applies: no field at all.
    try std.testing.expect(std.mem.indexOf(u8, with_tools, "\"temperature\":") == null);
    try std.testing.expect(std.mem.indexOf(u8, with_tools, "\"stream\":false") != null);

    // A request without tools does not need it.
    const plain = try gpt6.buildRequestBody(msgs, .{});
    defer a.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "reasoning_effort") == null);

    // The rest of the family accepts tool calls without it.
    var gpt5 = AiProvider.init(a, &http, "https://api.test/v1", "Bearer sk-xxx", "gpt-5-mini");
    const gpt5_tools = try gpt5.buildRequestBody(msgs, .{ .tools_json = tools });
    defer a.free(gpt5_tools);
    try std.testing.expect(std.mem.indexOf(u8, gpt5_tools, "reasoning_effort") == null);

    // Non-reasoning backends reject the parameter outright.
    var deepseek = AiProvider.init(a, &http, "https://api.test/v1", "Bearer sk-xxx", "deepseek-v4-flash");
    const ds_tools = try deepseek.buildRequestBody(msgs, .{ .tools_json = tools });
    defer a.free(ds_tools);
    try std.testing.expect(std.mem.indexOf(u8, ds_tools, "reasoning_effort") == null);

    // Explicit values win in both directions.
    deepseek.reasoning_effort = .high;
    const pinned = try deepseek.buildRequestBody(msgs, .{});
    defer a.free(pinned);
    try std.testing.expect(std.mem.indexOf(u8, pinned, "\"reasoning_effort\":\"high\"") != null);

    gpt6.reasoning_effort = .off;
    const off = try gpt6.buildRequestBody(msgs, .{ .tools_json = tools });
    defer a.free(off);
    try std.testing.expect(std.mem.indexOf(u8, off, "reasoning_effort") == null);
}

test "gpt-6 + tools puts the literal \"none\" on the wire, and omits the field otherwise" {
    const a = std.testing.allocator;
    var http = http_client.HttpClient.init(a, std.testing.io, 1, 5000);
    defer http.deinit();
    var p = AiProvider.init(a, &http, "https://api.test/v1", "Bearer sk-xxx", "gpt-6");
    const msgs = &[_]AiProvider.ChatMsg{.{ .role = "user", .content = "Hi" }};
    const tools =
        \\[{"type":"function","function":{"name":"ping","parameters":{"type":"object","properties":{}}}}]
    ;

    const with_tools = try p.buildRequestBody(msgs, .{ .tools_json = tools });
    defer a.free(with_tools);
    // /v1/chat/completions with function tools accepts only this literal:
    // omitting the field is a 400, and so are "medium" / "low" / "high".
    try std.testing.expect(std.mem.indexOf(u8, with_tools, "\"reasoning_effort\":\"none\"") != null);

    const without_tools = try p.buildRequestBody(msgs, .{});
    defer a.free(without_tools);
    try std.testing.expect(std.mem.indexOf(u8, without_tools, "reasoning_effort") == null);
}

test "compatForModel resolves families and defaults unknown names to classic" {
    const gpt6 = compatForModel("gpt-6-luna");
    try std.testing.expectEqual(AiProvider.TokenLimitParam.max_completion_tokens, gpt6.token_limit);
    try std.testing.expectEqual(AiProvider.TemperatureParam.omit, gpt6.temperature);
    try std.testing.expectEqual(AiProvider.ReasoningEffort.none, gpt6.reasoning_effort);

    // Gateway-qualified names match on the last segment; gpt-5 has no effort rule.
    const gpt5 = compatForModel("openrouter/openai/gpt-5-mini");
    try std.testing.expectEqual(AiProvider.TokenLimitParam.max_completion_tokens, gpt5.token_limit);
    try std.testing.expectEqual(AiProvider.ReasoningEffort.auto, gpt5.reasoning_effort);

    // Unknown names — an Azure deployment, a renamed proxy, an older model —
    // get the classic profile rather than a guess.
    for ([_][]const u8{ "my-gpt6-deploy", "deepseek-v4-flash", "gpt-4o" }) |name| {
        const c = compatForModel(name);
        try std.testing.expectEqual(AiProvider.TokenLimitParam.auto, c.token_limit);
        try std.testing.expectEqual(AiProvider.TemperatureParam.auto, c.temperature);
        try std.testing.expectEqual(AiProvider.ReasoningEffort.auto, c.reasoning_effort);
    }
}

test "AiProvider compat pins a renamed deployment and patches one dimension" {
    const a = std.testing.allocator;
    var http = http_client.HttpClient.init(a, std.testing.io, 1, 5000);
    defer http.deinit();
    const msgs = &[_]AiProvider.ChatMsg{.{ .role = "user", .content = "Hi" }};
    const tools =
        \\[{"type":"function","function":{"name":"ping","parameters":{"type":"object","properties":{}}}}]
    ;

    // A gateway that renamed a gpt-6 deployment: the name matches no family, so
    // the operator pins the whole dialect.
    var renamed = AiProvider.init(a, &http, "https://api.test/v1", "Bearer sk-xxx", "my-deploy");
    try std.testing.expectEqualStrings("max_tokens", renamed.tokenLimitField());
    renamed.compat = .{ .token_limit = .max_completion_tokens, .temperature = .omit, .reasoning_effort = .none };
    try std.testing.expectEqualStrings("max_completion_tokens", renamed.tokenLimitField());
    try std.testing.expect(!renamed.sendsTemperature());
    const body = try renamed.buildRequestBody(msgs, .{ .tools_json = tools });
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"reasoning_effort\":\"none\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"temperature\":") == null);

    // A patch naming one dimension leaves the profile's other choices alone.
    var patched = AiProvider.init(a, &http, "https://api.test/v1", "Bearer sk-xxx", "gpt-6-luna");
    patched.compat = .{ .temperature = .send }; // this gateway accepts a custom temperature
    const patched_body = try patched.buildRequestBody(msgs, .{});
    defer a.free(patched_body);
    try std.testing.expect(std.mem.indexOf(u8, patched_body, "\"max_completion_tokens\":4096") != null);
    try std.testing.expect(std.mem.indexOf(u8, patched_body, "\"temperature\":0.7") != null);
}

test "AiProvider treats an empty tools_json as no tools" {
    const a = std.testing.allocator;
    var http = http_client.HttpClient.init(a, std.testing.io, 1, 5000);
    defer http.deinit();
    var p = AiProvider.init(a, &http, "https://api.test/v1", "Bearer sk-xxx", "gpt-6-luna");
    const msgs = &[_]AiProvider.ChatMsg{.{ .role = "user", .content = "Hi" }};

    const body = try p.buildRequestBody(msgs, .{ .tools_json = "" });
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tools\"") == null);
    // An empty fragment used to be appended verbatim, producing `"tools":,` —
    // a body no server (and no JSON parser) accepts.
    var parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
}

test "AiProvider parseResponse tool_calls" {
    const a = std.testing.allocator;
    var http = http_client.HttpClient.init(a, std.testing.io, 1, 5000);
    defer http.deinit();
    var p = AiProvider.init(a, &http, "https://api.test/v1", "sk-xxx", "deepseek-v4-flash");

    const body =
        \\{"choices":[{"message":{"role":"assistant","content":null,"tool_calls":[{"id":"call_1","type":"function","function":{"name":"lookup","arguments":"{\"q\":\"x\"}"}}]}}],"usage":{"prompt_tokens":10,"completion_tokens":2}}
    ;
    var resp = try p.parseResponse(body);
    defer p.freeResponse(&resp);

    try std.testing.expectEqual(@as(usize, 1), resp.tool_calls.len);
    try std.testing.expectEqualStrings("call_1", resp.tool_calls[0].id);
    try std.testing.expectEqualStrings("lookup", resp.tool_calls[0].name);
    try std.testing.expect(std.mem.indexOf(u8, resp.tool_calls[0].arguments, "q") != null);
}

test "AiProvider parseResponse content" {
    const a = std.testing.allocator;
    var http = http_client.HttpClient.init(a, std.testing.io, 1, 5000);
    defer http.deinit();
    var p = AiProvider.init(a, &http, "https://api.test/v1", "sk-xxx", "deepseek-v4-flash");

    const body =
        \\{"choices":[{"message":{"role":"assistant","content":"Hello!"}}],"usage":{"prompt_tokens":10,"completion_tokens":2,"prompt_cache_hit_tokens":8,"prompt_cache_miss_tokens":2},"model":"deepseek-v4-flash"}
    ;
    var resp = try p.parseResponse(body);
    defer p.freeResponse(&resp);

    try std.testing.expectEqualStrings("Hello!", resp.content);
    try std.testing.expectEqual(@as(usize, 10), resp.prompt_tokens);
    // Non-reasoning model: reasoning_content is empty, not garbage.
    try std.testing.expectEqual(@as(usize, 0), resp.reasoning_content.len);
}

test "AiProvider parseResponse reasoning_content" {
    const a = std.testing.allocator;
    var http = http_client.HttpClient.init(a, std.testing.io, 1, 5000);
    defer http.deinit();
    var p = AiProvider.init(a, &http, "https://api.test/v1", "sk-xxx", "deepseek-r1");

    const body =
        \\{"choices":[{"message":{"role":"assistant","content":"Final answer","reasoning_content":"Let me think step by step"}}],"usage":{"prompt_tokens":12,"completion_tokens":4}}
    ;
    var resp = try p.parseResponse(body);
    defer p.freeResponse(&resp);

    try std.testing.expectEqualStrings("Final answer", resp.content);
    try std.testing.expectEqualStrings("Let me think step by step", resp.reasoning_content);
}

test "AiProvider extractStreamDeltaReasoning" {
    const a = std.testing.allocator;
    const json =
        \\{"choices":[{"delta":{"reasoning_content":"chain of thought"},"index":0}]}
    ;
    const d = try AiProvider.extractStreamDeltaReasoning(a, json);
    try std.testing.expect(d != null);
    defer a.free(d.?);
    try std.testing.expectEqualStrings("chain of thought", d.?);

    // Absent field → null (non-reasoning stream deltas).
    const plain =
        \\{"choices":[{"delta":{"content":"Hi"}}]}
    ;
    try std.testing.expect((try AiProvider.extractStreamDeltaReasoning(a, plain)) == null);
}

test "AiProvider StreamAccum accumulates reasoning_content" {
    const a = std.testing.allocator;
    const Ctx = struct {
        parts: std.ArrayList([]const u8),
        allocator: std.mem.Allocator,

        fn onDelta(ctx: *anyopaque, d: AiProvider.StreamDelta) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (d.reasoning_delta) |c| {
                // Copy first, append last: built as the `append` argument the
                // copy was stranded when the append failed. The guard ends with
                // this block — right after the hand-over — because `parts`
                // owns every item it holds (the test's defer frees them).
                const copy = try self.allocator.dupe(u8, c);
                errdefer self.allocator.free(copy);
                try self.parts.append(self.allocator, copy);
            }
        }
    };
    var ctx = Ctx{ .parts = .empty, .allocator = a };
    defer {
        for (ctx.parts.items) |p| a.free(p);
        ctx.parts.deinit(a);
    }

    var acc = StreamAccum.init(a, &ctx, Ctx.onDelta);
    defer acc.deinit();

    const chunk1 = "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"Let me\"}}]}\n";
    const chunk2 = "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\" think\"}}]}\ndata: [DONE]\n";
    try StreamAccum.onChunk(&acc, chunk1);
    try StreamAccum.onChunk(&acc, chunk2);
    try acc.flush();

    try std.testing.expectEqual(@as(usize, 2), ctx.parts.items.len);
    try std.testing.expectEqualStrings("Let me", ctx.parts.items[0]);
    try std.testing.expectEqualStrings(" think", ctx.parts.items[1]);
    try std.testing.expectEqualStrings("Let me think", acc.reasoning.items);
    // Non-reasoning chunks leave reasoning empty.
    try std.testing.expectEqualStrings("", acc.content.items);
}

test "AiProvider countTokens and fitsBudget" {
    const a = std.testing.allocator;
    var http = http_client.HttpClient.init(a, std.testing.io, 1, 5000);
    defer http.deinit();
    var p = AiProvider.init(a, &http, "https://api.test/v1", "sk-xxx", "deepseek-v4-flash");

    const msgs = &[_]AiProvider.ChatMsg{
        .{ .role = "system", .content = "You are helpful." },
        .{ .role = "user", .content = "Hello, how are you?" },
    };
    try std.testing.expect(p.countTokens(msgs) > 5);
    try std.testing.expect(p.fitsBudget(msgs, 128000));
}

test "AiProvider extractStreamDeltaContent" {
    const a = std.testing.allocator;
    const json =
        \\{"choices":[{"delta":{"content":"Hi"},"index":0}]}
    ;
    const d = try AiProvider.extractStreamDeltaContent(a, json);
    try std.testing.expect(d != null);
    defer a.free(d.?);
    try std.testing.expectEqualStrings("Hi", d.?);
}

test "AiProvider extractStreamToolCallDeltas accumulates" {
    const a = std.testing.allocator;
    const j1 =
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"lookup","arguments":""}}]}}]}
    ;
    const j2 =
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"q\":1}"}}]}}]}
    ;
    const d1 = try AiProvider.extractStreamToolCallDeltas(a, j1);
    defer {
        for (d1) |x| x.deinit(a);
        if (d1.len > 0) a.free(d1);
    }
    try std.testing.expectEqual(@as(usize, 1), d1.len);
    try std.testing.expectEqualStrings("lookup", d1[0].name.?);

    var acc = StreamAccum.init(a, undefined, struct {
        fn nop(_: *anyopaque, _: AiProvider.StreamDelta) anyerror!void {}
    }.nop);
    defer acc.deinit();
    try acc.mergeToolDelta(d1[0]);
    const d2 = try AiProvider.extractStreamToolCallDeltas(a, j2);
    defer {
        for (d2) |x| x.deinit(a);
        if (d2.len > 0) a.free(d2);
    }
    try acc.mergeToolDelta(d2[0]);
    const tcs = try acc.takeToolCalls(a);
    defer {
        for (tcs) |tc| {
            a.free(tc.id);
            a.free(tc.name);
            a.free(tc.arguments);
        }
        if (tcs.len > 0) a.free(tcs);
    }
    try std.testing.expectEqual(@as(usize, 1), tcs.len);
    try std.testing.expectEqualStrings("c1", tcs[0].id);
    try std.testing.expectEqualStrings("lookup", tcs[0].name);
    try std.testing.expectEqualStrings("{\"q\":1}", tcs[0].arguments);
}

test "AiProvider StreamAccum parses SSE lines" {
    const a = std.testing.allocator;
    const Ctx = struct {
        parts: std.ArrayList([]const u8),
        done: bool = false,
        allocator: std.mem.Allocator,

        fn onDelta(ctx: *anyopaque, d: AiProvider.StreamDelta) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (d.done) {
                self.done = true;
                return;
            }
            if (d.content_delta) |c| {
                // Copy first, append last: built as the `append` argument the
                // copy was stranded when the append failed. The guard ends with
                // this block — right after the hand-over — because `parts`
                // owns every item it holds (the test's defer frees them).
                const copy = try self.allocator.dupe(u8, c);
                errdefer self.allocator.free(copy);
                try self.parts.append(self.allocator, copy);
            }
        }
    };
    var ctx = Ctx{ .parts = .empty, .allocator = a };
    defer {
        for (ctx.parts.items) |p| a.free(p);
        ctx.parts.deinit(a);
    }

    var acc = StreamAccum.init(a, &ctx, Ctx.onDelta);
    defer acc.deinit();

    const chunk1 = "data: {\"choices\":[{\"delta\":{\"content\":\"Hel\"}}]}\n";
    const chunk2 = "data: {\"choices\":[{\"delta\":{\"content\":\"lo\"}}]}\ndata: [DONE]\n";
    try StreamAccum.onChunk(&acc, chunk1);
    try StreamAccum.onChunk(&acc, chunk2);
    try acc.flush();

    try std.testing.expect(ctx.done);
    try std.testing.expectEqual(@as(usize, 2), ctx.parts.items.len);
    try std.testing.expectEqualStrings("Hel", ctx.parts.items[0]);
    try std.testing.expectEqualStrings("lo", ctx.parts.items[1]);
    try std.testing.expectEqualStrings("Hello", acc.content.items);
}

// The two accumulation callbacks above hand a copy of each delta to `parts`.
// The scan drives that shape directly rather than through `onChunk`: the SSE
// parse helpers turn an induced OOM into a plain `null` (a delta that never
// arrived), and `checkAllAllocationFailures` reports a run that completes
// despite an induced failure as SwallowedOutOfMemoryError — not as the leak
// this scan is looking for. The callbacks are the functions this fix changed.
test "StreamAccum delta callback hands back its copy at every allocation point (OOM scan)" {
    const allocator = std.testing.allocator;

    const Scan = struct {
        const Ctx = struct {
            parts: std.ArrayList([]const u8),
            allocator: std.mem.Allocator,

            fn onDelta(ctx: *anyopaque, d: AiProvider.StreamDelta) anyerror!void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                const text = d.content_delta orelse (d.reasoning_delta orelse return);
                const copy = try self.allocator.dupe(u8, text);
                errdefer self.allocator.free(copy);
                try self.parts.append(self.allocator, copy);
            }
        };

        fn run(a: std.mem.Allocator) !void {
            var ctx = Ctx{ .parts = .empty, .allocator = a };
            defer {
                for (ctx.parts.items) |p| a.free(p);
                ctx.parts.deinit(a);
            }
            try Ctx.onDelta(&ctx, .{ .content_delta = "Hel" });
            try Ctx.onDelta(&ctx, .{ .reasoning_delta = "think" });
            try Ctx.onDelta(&ctx, .{ .done = true });
            try std.testing.expectEqual(@as(usize, 2), ctx.parts.items.len);
            try std.testing.expectEqualStrings("think", ctx.parts.items[1]);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{});
}

test "AiProvider cacheHitRatio" {
    const a = std.testing.allocator;
    var http = http_client.HttpClient.init(a, std.testing.io, 1, 5000);
    defer http.deinit();
    var p = AiProvider.init(a, &http, "https://api.test/v1", "sk-xxx", "deepseek-v4-flash");
    p.metrics.cache_hit_tokens.store(80, .monotonic);
    p.metrics.cache_miss_tokens.store(20, .monotonic);
    const ratio = p.cacheHitRatio();
    try std.testing.expect(ratio >= 0.79 and ratio <= 0.81);
}

test "AiProvider metrics toPrometheusFormat" {
    const a = std.testing.allocator;
    var m = AiProvider.Metrics{ .total_requests = .init(3), .total_prompt_tokens = .init(10), .error_count = .init(1) };
    const out = try m.toPrometheusFormat(a, "main");
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "zigmodu_ai_provider_requests_total") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "provider=\"main\"") != null);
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

// Both rate-limit waits report the cancelation as `error.Canceled` instead of
// `error.RateLimitLockFailed`. The lock guards one `tryAcquire` (a token is
// consumed or not, and a canceled wait consumes nothing), and both functions
// return errors, so the honest answer is the cancelation — a caller cannot tell
// "unwind, you were canceled" from "this provider's limiter lock is broken".
//
// Red evidence: with `catch return error.RateLimitLockFailed` the first assertion
// below reads `expected error.Canceled, found error.RateLimitLockFailed`. The
// `chatStream` assertion after it is the same lock shape; a `try` ends the test at
// the first failure, so it is only exercised green.
test "chatWith and chatStream report a canceled rate-limit lock wait as error.Canceled" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var http = http_client.HttpClient.init(a, io, 1, 5000);
    defer http.deinit();
    var p = AiProvider.init(a, &http, "https://api.test/v1", "Bearer sk-xxx", "deepseek-v4-flash");
    try p.enableRateLimit(io, 100);
    defer p.deinit(); // frees the limiter's name copy
    const rl = if (p.rate_limiter) |*state| state else unreachable;

    const ChatRead = struct {
        var seen: ?anyerror = null;
        fn read(pp: *AiProvider) void {
            seen = null;
            _ = pp.chatWith(&[_]AiProvider.ChatMsg{.{ .role = "user", .content = "hi" }}, .{}) catch |err| {
                seen = err;
            };
        }
    };
    ChatRead.seen = null;
    try readUnderCanceledLockWait(AiProvider, &p, &rl.mutex, io, ChatRead.read);
    try std.testing.expectEqual(@as(?anyerror, error.Canceled), ChatRead.seen);

    const StreamRead = struct {
        var seen: ?anyerror = null;
        var cb_ctx: u8 = 0;
        fn nopDelta(_: *anyopaque, _: AiProvider.StreamDelta) anyerror!void {}
        fn read(pp: *AiProvider) void {
            seen = null;
            _ = pp.chatStream(&[_]AiProvider.ChatMsg{.{ .role = "user", .content = "hi" }}, .{}, &cb_ctx, nopDelta) catch |err| {
                seen = err;
            };
        }
    };
    StreamRead.seen = null;
    try readUnderCanceledLockWait(AiProvider, &p, &rl.mutex, io, StreamRead.read);
    try std.testing.expectEqual(@as(?anyerror, error.Canceled), StreamRead.seen);
}

test "AiProvider.fitsBudget guards against usize overflow" {
    var dummy_http: http_client.HttpClient = undefined;
    var p = AiProvider.init(std.testing.allocator, &dummy_http, "http://localhost", "k", "m");
    p.max_output_tokens = std.math.maxInt(usize);
    const msgs = [_]AiProvider.ChatMsg{.{ .role = "user", .content = "hello" }};
    try std.testing.expect(!p.fitsBudget(&msgs, std.math.maxInt(usize)));
}

test "AiProvider.parseResponse frees partial allocations on OOM" {
    const allocator = std.testing.allocator;
    const body =
        \\{"model":"gpt-4","choices":[{"message":{"content":"hi","reasoning_content":"think","tool_calls":[{"id":"c1","function":{"name":"fn","arguments":"{}"}}]}}]}
    ;
    const Scan = struct {
        fn run(a: std.mem.Allocator, raw: []const u8) !void {
            var dummy_http: http_client.HttpClient = undefined;
            var p = AiProvider.init(a, &dummy_http, "http://localhost", "k", "m");
            var resp = try p.parseResponse(raw);
            p.freeResponse(&resp);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{body});
}
