//! Production-grade HTTP middlewares — tracing, rate limiting.
//! Plugs into `zmodu.http.Server.addMiddleware(...)`.
//!
//! Usage:
//!   server.addMiddleware(zmodu.http.tracingMiddleware());
//!   server.addMiddleware(zmodu.http_middleware.rateLimit(&limiter));

const std = @import("std");
const api = @import("../../api/Server.zig");
const Time = @import("../../core/Time.zig");
const CircutBreaker = @import("../../resilience/CircuitBreaker.zig").CircuitBreaker;
const RateLimiter = @import("../../resilience/RateLimiter.zig").RateLimiter;
const DistributedTracer = @import("../../tracing/DistributedTracer.zig").DistributedTracer;

// ═══════════════════════════════════════════════════════════════
// Tracing middleware
// ═══════════════════════════════════════════════════════════════

var trace_id_counter = std.atomic.Value(u64).init(0);

fn isPrintableAsciiToken(s: []const u8) bool {
    if (s.len == 0 or s.len > 128) return false;
    for (s) |ch| {
        if (ch < 0x21 or ch > 0x7e) return false;
    }
    return true;
}

fn setResponseTraceparent(ctx: *api.Context, trace_id_hex: []const u8, span_id_hex: []const u8, sampled: bool) !void {
    const flags: []const u8 = if (sampled) "01" else "00";
    var stack_buf: [64]u8 = undefined;
    if (std.fmt.bufPrint(&stack_buf, "00-{s}-{s}-{s}", .{ trace_id_hex, span_id_hex, flags })) |tp| {
        try ctx.setHeader("traceparent", tp);
        return;
    } else |_| {}
    const tp = try ctx.allocator.print("00-{s}-{s}-{s}", .{ trace_id_hex, span_id_hex, flags });
    defer ctx.allocator.free(tp);
    try ctx.setHeader("traceparent", tp);
}

fn setResponseTraceparentFreshSpan(ctx: *api.Context, trace_id_hex: []const u8, sampled: bool) !void {
    const sid = DistributedTracer.SpanId.generate();
    var sid_buf: [16]u8 = undefined;
    const sid_hex = try std.fmt.bufPrint(&sid_buf, "{x:016}", .{sid.id});
    try setResponseTraceparent(ctx, trace_id_hex, sid_hex, sampled);
}

pub const TracingOptions = struct {
    /// Emit one `std.log.info` line per request. Under high-concurrency
    /// keep-alive load (`c >= 50`) this contends on the process-wide stderr
    /// mutex; set `false` when access logging is disabled or offloaded.
    log_requests: bool = true,
};

/// Tracing middleware — injects `x-trace-id` (+ W3C `traceparent` when applicable)
/// and optionally logs request timing. Correlation only — no `DistributedTracer` span.
/// For real server spans + OTLP, use `tracingWithTracer`.
/// Usage: `server.addMiddleware(tracing())`.
pub fn tracing() api.Middleware {
    return tracingWith(.{});
}

/// Configurable variant of `tracing()` (`log_requests = false` keeps full
/// `traceparent` / `x-trace-id` / `ctx.setTraceId` correlation with zero
/// per-request stderr lock contention).
pub fn tracingWith(comptime opts: TracingOptions) api.Middleware {
    return .{
        .func = struct {
            fn mw(ctx: *api.Context, next: api.HandlerFn, _: ?*anyopaque) anyerror!void {
                var tid_stack: [32]u8 = undefined;
                var owned_id: ?[]u8 = null;
                defer if (owned_id) |id| ctx.allocator.free(id);

                var trace_id: []const u8 = "";
                var emit_traceparent = true;
                var sampled = true;

                if (ctx.header("traceparent")) |tp| {
                    if (DistributedTracer.parseTraceparent(tp)) |prop| {
                        trace_id = std.fmt.bufPrint(&tid_stack, "{x:0>16}{x:0>16}", .{ prop.trace_id.high, prop.trace_id.low }) catch "";
                        sampled = prop.sampled;
                    }
                }
                if (trace_id.len == 0) {
                    if (ctx.header("x-trace-id")) |raw| {
                        if (isPrintableAsciiToken(raw)) {
                            emit_traceparent = DistributedTracer.TraceId.parseHex(raw) != null;
                            if (raw.len <= tid_stack.len) {
                                @memcpy(tid_stack[0..raw.len], raw);
                                trace_id = tid_stack[0..raw.len];
                            } else {
                                owned_id = try ctx.allocator.dupe(u8, raw);
                                trace_id = owned_id.?;
                            }
                        }
                    }
                }
                if (trace_id.len == 0) {
                    const tid = DistributedTracer.TraceId.generate();
                    trace_id = std.fmt.bufPrint(&tid_stack, "{x:0>16}{x:0>16}", .{ tid.high, tid.low }) catch "";
                }

                // Hand it to the request, not just to the response header: this
                // is what lets a handler do `ctx.logScope("m")` and get every
                // line tagged, and what makes the timing line below correlate
                // with the handler's own lines.
                try ctx.setTraceId(trace_id);
                try ctx.setHeader("x-trace-id", trace_id);
                if (emit_traceparent) {
                    try setResponseTraceparentFreshSpan(ctx, trace_id, sampled);
                }

                if (opts.log_requests) {
                    const start_ns = Time.monotonicNow();
                    try next(ctx);
                    const elapsed_us = @divTrunc(Time.monotonicNow() - start_ns, std.time.ns_per_us);
                    std.log.info("[trace={s}] {s} {s} → {d} ({d}μs)", .{
                        trace_id,
                        ctx.method.toString(),
                        ctx.raw_path,
                        ctx.status_code,
                        elapsed_us,
                    });
                } else {
                    try next(ctx);
                }
            }
        }.mw,
    };
}

/// Options for `tracingWithTracer`. Must outlive the server (stored as `user_data`).
pub const TracingWithTracerOpts = struct {
    tracer: *DistributedTracer,
    /// When set, owns the ended span (export / queue, then `deinit` + destroy).
    /// When null, the middleware frees the span after `endSpan`.
    on_finished: ?*const fn (?*anyopaque, *DistributedTracer.Span) void = null,
    on_finished_ctx: ?*anyopaque = null,
};

fn httpServerStatus(code: u16) DistributedTracer.Span.SpanStatus {
    return if (code >= 500) .ERROR else .OK;
}

/// HTTP server spans on `opts.tracer` (kind=server; `http.method` / `http.route` /
/// `http.status_code`). Continues inbound W3C `traceparent` via `startContinued`;
/// otherwise `startTrace`. Response `traceparent` uses the real span id + sampled
/// flags. Pair with `OtlpExporter` via `on_finished` (do not export on the request
/// thread synchronously unless the collector is local and cheap).
pub fn tracingWithTracer(opts: *TracingWithTracerOpts) api.Middleware {
    return .{
        .func = struct {
            fn mw(ctx: *api.Context, next: api.HandlerFn, user_data: ?*anyopaque) anyerror!void {
                const o: *TracingWithTracerOpts = @ptrCast(@alignCast(user_data.?));
                const tracer = o.tracer;
                const method = ctx.method.toString();
                const provisional = try ctx.allocator.print("{s} {s}", .{ method, ctx.raw_path });
                defer ctx.allocator.free(provisional);

                const span: *DistributedTracer.Span = blk: {
                    if (ctx.header("traceparent")) |tp| {
                        if (DistributedTracer.parseTraceparent(tp)) |prop| {
                            break :blk try tracer.startContinued(prop, provisional);
                        }
                    }
                    break :blk try tracer.startTrace(provisional);
                };
                var finished = false;
                errdefer if (!finished) {
                    tracer.endSpan(span);
                    span.deinit(tracer.allocator);
                    tracer.allocator.destroy(span);
                };

                span.setKind(.server);
                try span.setAttribute(tracer.allocator, "http.method", method);

                const tid = try span.trace_id.toString(ctx.allocator);
                defer ctx.allocator.free(tid);
                const sid = try span.span_id.toString(ctx.allocator);
                defer ctx.allocator.free(sid);

                try ctx.setTraceId(tid);
                try ctx.setHeader("x-trace-id", tid);
                try setResponseTraceparent(ctx, tid, sid, span.sampled);

                const start_ns = Time.monotonicNow();
                try next(ctx);

                const route = ctx.route_template orelse ctx.raw_path;
                try span.setAttribute(tracer.allocator, "http.route", route);
                var status_buf: [5]u8 = undefined;
                const status_s = try std.fmt.bufPrint(&status_buf, "{d}", .{ctx.status_code});
                try span.setAttribute(tracer.allocator, "http.status_code", status_s);
                span.setStatus(httpServerStatus(ctx.status_code));

                tracer.endSpan(span);
                finished = true;
                if (o.on_finished) |cb| {
                    cb(o.on_finished_ctx, span);
                } else {
                    span.deinit(tracer.allocator);
                    tracer.allocator.destroy(span);
                }

                const elapsed_us = @divTrunc(Time.monotonicNow() - start_ns, std.time.ns_per_us);
                std.log.info("[trace={s}] {s} {s} → {d} ({d}μs)", .{
                    tid,
                    method,
                    ctx.raw_path,
                    ctx.status_code,
                    elapsed_us,
                });
            }
        }.mw,
        .user_data = @ptrCast(opts),
    };
}

/// Inject a provided trace-id (from incoming request headers).
/// Used when propagating a trace from an upstream service.
pub fn tracingWithTrace(header_name: []const u8) api.Middleware {
    return .{
        .func = struct {
            fn mw(ctx: *api.Context, next: api.HandlerFn, user_data: ?*anyopaque) anyerror!void {
                const hdr: []const u8 = @ptrCast(@alignCast(user_data.?));
                // Propagate incoming trace-id if present. `header()` is
                // case-insensitive: request header keys are lowercased at
                // parse time, so `get("X-Trace-Id")` would never match.
                if (ctx.header(hdr)) |incoming_trace| {
                    try ctx.setHeader("x-trace-id", incoming_trace);
                } else {
                    const now_ns: u64 = @intCast(Time.monotonicNow());
                    const counter = trace_id_counter.fetchAdd(1, .monotonic);
                    const trace_id = try ctx.allocator.print("{x:016}-{x:016}", .{ now_ns, counter });
                    defer ctx.allocator.free(trace_id);
                    try ctx.setHeader("x-trace-id", trace_id);
                }
                try next(ctx);
            }
        }.mw,
        .user_data = @ptrCast(@constCast(header_name.ptr)),
    };
}

// ═══════════════════════════════════════════════════════════════
// Rate limiting middleware
// ═══════════════════════════════════════════════════════════════

/// Rate limiting middleware — rejects requests when the limiter is exhausted.
/// Uses the token-bucket RateLimiter from resilience module.
/// Usage: `server.addMiddleware(rateLimit(&limiter))`
pub fn rateLimit(limiter: *RateLimiter) api.Middleware {
    return .{
        .func = struct {
            fn mw(ctx: *api.Context, next: api.HandlerFn, user_data: ?*anyopaque) anyerror!void {
                const lim: *RateLimiter = @ptrCast(@alignCast(user_data.?));
                if (!lim.tryAcquire()) {
                    std.log.warn("[RateLimit] Rejected {s} {s}: limit exceeded", .{
                        ctx.method.toString(), ctx.raw_path,
                    });
                    try ctx.sendErrorResponse(429, 429, "Too Many Requests");
                    return;
                }
                try next(ctx);
            }
        }.mw,
        .user_data = @ptrCast(limiter),
    };
}

/// Per-client rate limiting — uses a specific key from the request (IP, API key, etc).
/// Usage: `try server.addMiddleware(try rateLimitPerClient(&registry, extractKey))`
///
/// The key comes from the request, so every distinct caller mints a limiter —
/// the registry this middleware writes into is keyed by attacker-controlled
/// input. `RateLimiterRegistry` answers that with a bounded table: `init`
/// defaults `max_keys` to `default_max_keys` (65_536) and evicts the
/// least-recently-used limiter past the cap, which is what keeps rotating keys
/// from being a memory-growth vector. An unbounded registry is still possible
/// but only as an explicit opt-in (`RateLimiterRegistry.initWithCapacity(…, 0)`
/// or assigning `max_keys` after `init`); this middleware deliberately does not
/// second-guess the caller's registry configuration.
pub fn rateLimitPerClient(
    registry: *RateLimiterRegistry,
    key_extractor: *const fn (*api.Context) []const u8,
) error{OutOfMemory}!api.Middleware {
    const S = struct {
        stored_registry: *RateLimiterRegistry,
        stored_extractor: *const fn (*api.Context) []const u8,
    };
    const stored = try std.heap.page_allocator.create(S);
    stored.* = .{ .stored_registry = registry, .stored_extractor = key_extractor };

    return .{
        .func = struct {
            fn mw(ctx: *api.Context, next: api.HandlerFn, user_data: ?*anyopaque) anyerror!void {
                const s: *const S = @ptrCast(@alignCast(user_data.?));
                const client_key = s.stored_extractor(ctx);
                const lim = try s.stored_registry.getOrCreateForClient(client_key, 100, 10);
                if (!lim.tryAcquire()) {
                    try ctx.sendErrorResponse(429, 429, "Too Many Requests");
                    return;
                }
                try next(ctx);
            }
        }.mw,
        .user_data = stored,
    };
}

// ═══════════════════════════════════════════════════════════════
// Circuit breaker middleware
// ═══════════════════════════════════════════════════════════════

/// Circuit breaker middleware — opens the breaker on repeated failures.
/// Usage: `server.addMiddleware(circuitBreak(&breaker))`
pub fn circuitBreak(breaker: *CircutBreaker) api.Middleware {
    return .{
        .func = struct {
            fn mw(ctx: *api.Context, next: api.HandlerFn, user_data: ?*anyopaque) anyerror!void {
                const cb: *CircutBreaker = @ptrCast(@alignCast(user_data.?));
                // Check breaker state before calling downstream
                _ = cb.getStats(); // triggers state update
                if (cb.getState() == .OPEN) {
                    try ctx.sendErrorResponse(503, 503, "Service Unavailable (circuit open)");
                    return;
                }
                // Execute downstream and track result
                next(ctx) catch |err| {
                    _ = cb.call(struct {
                        fn fail() anyerror!void {
                            return error.BreakerFail;
                        }
                    }.fail);
                    return err;
                };
                _ = cb.call(struct {
                    fn ok() anyerror!void {}
                }.ok);
            }
        }.mw,
        .user_data = @ptrCast(breaker),
    };
}

// Re-export RateLimiterRegistry from resilience
const RateLimiterRegistry = @import("../../resilience/RateLimiter.zig").RateLimiterRegistry;

// ═══════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════

test "tracing middleware injects x-trace-id" {
    const allocator = std.testing.allocator;
    var ctx = try api.Context.init(allocator, .GET, "/test");
    defer ctx.deinit();

    const mw = tracing();
    const next = struct {
        fn n(c: *api.Context) anyerror!void {
            _ = c;
        }
    }.n;

    try mw.func(&ctx, next, mw.user_data);
    try std.testing.expect(ctx.response_headers.get("x-trace-id") != null);
}

test "rateLimit middleware allows request" {
    const allocator = std.testing.allocator;
    var ctx = try api.Context.init(allocator, .GET, "/test");
    defer ctx.deinit();

    var limiter = try RateLimiter.init(allocator, "test", 10, 5);
    defer limiter.deinit();

    const mw = rateLimit(&limiter);
    const next = struct {
        fn n(c: *api.Context) anyerror!void {
            _ = c;
        }
    }.n;

    try mw.func(&ctx, next, mw.user_data);
    try std.testing.expect(!ctx.responded); // Request was allowed through
}

test "rateLimit middleware blocks exhausted requests" {
    const allocator = std.testing.allocator;
    var ctx = try api.Context.init(allocator, .GET, "/test");
    defer ctx.deinit();

    var limiter = try RateLimiter.init(allocator, "test", 1, 1);
    defer limiter.deinit();

    const mw = rateLimit(&limiter);
    const next = struct {
        fn n(c: *api.Context) anyerror!void {
            _ = c;
        }
    }.n;

    // First request — allowed
    try mw.func(&ctx, next, mw.user_data);
    try std.testing.expect(!ctx.responded);

    // Second request — blocked (429)
    var ctx2 = try api.Context.init(allocator, .GET, "/test");
    defer ctx2.deinit();
    try mw.func(&ctx2, next, mw.user_data);
    try std.testing.expect(ctx2.responded);
    try std.testing.expectEqual(@as(u16, 429), ctx2.status_code);
}

test "circuitBreak middleware passes on success" {
    const allocator = std.testing.allocator;
    var ctx = try api.Context.init(allocator, .GET, "/test");
    defer ctx.deinit();

    var cb = try CircutBreaker.init(allocator, "test", .{
        .failure_threshold = 3,
        .success_threshold = 2,
        .timeout_seconds = 1,
        .half_open_max_calls = 5,
    });
    defer cb.deinit();

    const mw = circuitBreak(&cb);
    const next = struct {
        fn n(c: *api.Context) anyerror!void {
            _ = c;
        }
    }.n;

    try mw.func(&ctx, next, mw.user_data);
    try std.testing.expect(!ctx.responded);
}

test "tracing() hands the trace id to the request and reuses a sane inbound one" {
    const allocator = std.testing.allocator;

    const Next = struct {
        var seen: ?[]const u8 = null;
        fn n(c: *api.Context) anyerror!void {
            seen = c.traceId();
        }
    };
    const next = Next.n;

    // No inbound id: one is minted, the handler can read it, and the response
    // echoes it.
    {
        Next.seen = null;
        var ctx = try api.Context.init(allocator, .GET, "/orders");
        defer ctx.deinit();
        const mw = tracing();
        try mw.func(&ctx, next, mw.user_data);
        try std.testing.expect(ctx.traceId() != null);
        try std.testing.expectEqualStrings(ctx.traceId().?, Next.seen.?);
        try std.testing.expectEqualStrings(ctx.traceId().?, ctx.response_headers.get("x-trace-id").?);
    }

    // A sane inbound id is propagated instead of replaced — that is what makes
    // the id useful across two services.
    {
        Next.seen = null;
        var ctx = try api.Context.init(allocator, .GET, "/orders");
        defer ctx.deinit();
        try ctx.headers.put(try allocator.dupe(u8, "x-trace-id"), try allocator.dupe(u8, "abc-123"));
        const mw = tracing();
        try mw.func(&ctx, next, mw.user_data);
        try std.testing.expectEqualStrings("abc-123", ctx.traceId().?);
    }

    // An oversized id is ignored rather than copied into an attribute — the
    // header is attacker-controlled.
    {
        Next.seen = null;
        var ctx = try api.Context.init(allocator, .GET, "/orders");
        defer ctx.deinit();
        var junk_buf: [200]u8 = undefined;
        @memset(&junk_buf, 'x');
        const junk: []const u8 = &junk_buf;
        try ctx.headers.put(try allocator.dupe(u8, "x-trace-id"), try allocator.dupe(u8, junk));
        const mw = tracing();
        try mw.func(&ctx, next, mw.user_data);
        try std.testing.expect(ctx.traceId() != null);
        try std.testing.expect(!std.mem.eql(u8, junk, ctx.traceId().?));
    }

    // W3C traceparent wins over x-trace-id; response carries a fresh span id.
    {
        Next.seen = null;
        var ctx = try api.Context.init(allocator, .GET, "/orders");
        defer ctx.deinit();
        const tp = "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01";
        try ctx.headers.put(try allocator.dupe(u8, "traceparent"), try allocator.dupe(u8, tp));
        try ctx.headers.put(try allocator.dupe(u8, "x-trace-id"), try allocator.dupe(u8, "should-not-win"));
        const mw = tracing();
        try mw.func(&ctx, next, mw.user_data);
        try std.testing.expectEqualStrings("0af7651916cd43dd8448eb211c80319c", ctx.traceId().?);
        const out_tp = ctx.response_headers.get("traceparent") orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.startsWith(u8, out_tp, "00-0af7651916cd43dd8448eb211c80319c-"));
        try std.testing.expect(out_tp.len == 55);
        // New hop span ≠ inbound parent span.
        try std.testing.expect(!std.mem.eql(u8, out_tp[36..52], "b7ad6b7169203331"));
    }
}

test "tracing() mints W3C-shaped ids when none inbound" {
    const allocator = std.testing.allocator;
    var ctx = try api.Context.init(allocator, .GET, "/health");
    defer ctx.deinit();
    const mw = tracing();
    try mw.func(&ctx, struct {
        fn n(_: *api.Context) anyerror!void {}
    }.n, mw.user_data);
    const id = ctx.traceId().?;
    try std.testing.expect(id.len == 32);
    try std.testing.expect(DistributedTracer.TraceId.parseHex(id) != null);
    try std.testing.expect(ctx.response_headers.get("traceparent") != null);
}

test "tracing() preserves inbound sampled=0 flags on response traceparent" {
    const allocator = std.testing.allocator;
    var ctx = try api.Context.init(allocator, .GET, "/orders");
    defer ctx.deinit();
    const tp = "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-00";
    try ctx.headers.put(try allocator.dupe(u8, "traceparent"), try allocator.dupe(u8, tp));
    const mw = tracing();
    try mw.func(&ctx, struct {
        fn n(_: *api.Context) anyerror!void {}
    }.n, mw.user_data);
    const out = ctx.response_headers.get("traceparent").?;
    try std.testing.expect(std.mem.endsWith(u8, out, "-00"));
}

test "tracingWithTracer creates server span and continues traceparent" {
    const allocator = std.testing.allocator;
    var tracer = try DistributedTracer.init(allocator, "http", "svc", std.testing.io);
    defer tracer.deinit();

    var held: ?*DistributedTracer.Span = null;
    const Hold = struct {
        fn finish(ud: ?*anyopaque, span: *DistributedTracer.Span) void {
            const p: *?*DistributedTracer.Span = @ptrCast(@alignCast(ud.?));
            p.* = span;
        }
    };
    var opts = TracingWithTracerOpts{
        .tracer = &tracer,
        .on_finished = Hold.finish,
        .on_finished_ctx = @ptrCast(&held),
    };
    defer if (held) |s| {
        s.deinit(allocator);
        allocator.destroy(s);
    };

    var ctx = try api.Context.init(allocator, .GET, "/api/orders/1");
    defer ctx.deinit();
    const tp_in = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01";
    try ctx.headers.put(try allocator.dupe(u8, "traceparent"), try allocator.dupe(u8, tp_in));
    ctx.route_template = "/api/orders/{id}";
    ctx.status_code = 200;

    const mw = tracingWithTracer(&opts);
    try mw.func(&ctx, struct {
        fn n(c: *api.Context) anyerror!void {
            c.status_code = 200;
        }
    }.n, mw.user_data);

    const span = held orelse return error.TestUnexpectedResult;
    try std.testing.expect(span.kind == .server);
    try std.testing.expect(span.status == .OK);
    try std.testing.expectEqualStrings("GET", span.attributes.get("http.method").?);
    try std.testing.expectEqualStrings("/api/orders/{id}", span.attributes.get("http.route").?);
    try std.testing.expectEqualStrings("200", span.attributes.get("http.status_code").?);
    try std.testing.expectEqualStrings("4bf92f3577b34da6a3ce929d0e0e4736", ctx.traceId().?);
    const out_tp = ctx.response_headers.get("traceparent").?;
    try std.testing.expect(std.mem.startsWith(u8, out_tp, "00-4bf92f3577b34da6a3ce929d0e0e4736-"));
    try std.testing.expect(std.mem.endsWith(u8, out_tp, "-01"));
    const span_hex = try span.span_id.toString(allocator);
    defer allocator.free(span_hex);
    try std.testing.expectEqualStrings(span_hex, out_tp[36..52]);
}

test "tracingWithTracer marks 5xx as ERROR" {
    const allocator = std.testing.allocator;
    var tracer = try DistributedTracer.init(allocator, "http", "svc", std.testing.io);
    defer tracer.deinit();
    var held: ?*DistributedTracer.Span = null;
    const Hold = struct {
        fn finish(ud: ?*anyopaque, span: *DistributedTracer.Span) void {
            const p: *?*DistributedTracer.Span = @ptrCast(@alignCast(ud.?));
            p.* = span;
        }
    };
    var opts = TracingWithTracerOpts{
        .tracer = &tracer,
        .on_finished = Hold.finish,
        .on_finished_ctx = @ptrCast(&held),
    };
    defer if (held) |s| {
        s.deinit(allocator);
        allocator.destroy(s);
    };
    var ctx = try api.Context.init(allocator, .POST, "/fail");
    defer ctx.deinit();
    const mw = tracingWithTracer(&opts);
    try mw.func(&ctx, struct {
        fn n(c: *api.Context) anyerror!void {
            c.status_code = 503;
        }
    }.n, mw.user_data);
    try std.testing.expect(held.?.status == .ERROR);
    try std.testing.expectEqualStrings("503", held.?.attributes.get("http.status_code").?);
}

test "tracingWith log_requests=false still propagates traceparent, x-trace-id, and ctx.traceId" {
    const allocator = std.testing.allocator;
    var ctx = try api.Context.init(allocator, .GET, "/ping");
    defer ctx.deinit();

    const mw = tracingWith(.{ .log_requests = false });
    try mw.func(&ctx, struct {
        fn n(c: *api.Context) anyerror!void {
            c.status_code = 200;
        }
    }.n, mw.user_data);

    const tid = ctx.traceId().?;
    try std.testing.expectEqual(@as(usize, 32), tid.len);
    try std.testing.expectEqualStrings(tid, ctx.response_headers.get("x-trace-id").?);
    const out_tp = ctx.response_headers.get("traceparent").?;
    try std.testing.expect(std.mem.startsWith(u8, out_tp, "00-"));
    try std.testing.expectEqualStrings(tid, out_tp[3..35]);
    try std.testing.expect(std.mem.endsWith(u8, out_tp, "-01"));
}
