//! One-click HTTP + resilience profiles.
//!
//! HTTP:
//!   var state = http.HttpProfileState.init(allocator);
//!   defer state.deinit(allocator);
//!   try http.applyHttpDefaults(&server, .{}, &state);
//!
//! Resilience (per-dependency holders — wire into ModuleRuntime / handlers):
//!   var res = try http.ResilienceProfileState.init(allocator, &.{
//!       .{ .name = "db", .max_qps = 200 },
//!       .{ .name = "payment", .max_qps = 50, .failure_threshold = 3 },
//!   });
//!   defer res.deinit();
//!   const cb = res.breaker("payment").?;

const std = @import("std");
const Time = @import("../core/Time.zig");
const RouteRegistrar = @import("../api/RouteRegistrar.zig").RouteRegistrar;
const server_mod = @import("../api/Server.zig");
const mw = @import("../api/Middleware.zig");
const AccessLog = @import("AccessLog.zig");
const HttpMetrics = @import("HttpMetrics.zig");
const http_types = @import("types.zig");
const CircuitBreaker = @import("../resilience/CircuitBreaker.zig").CircuitBreaker;
const RateLimiter = @import("../resilience/RateLimiter.zig").RateLimiter;
const PrometheusMetrics = @import("../metrics/PrometheusMetrics.zig").PrometheusMetrics;
const HealthEndpointMod = @import("../core/HealthEndpoint.zig");
const HealthEndpoint = HealthEndpointMod.HealthEndpoint;
const tracingMiddleware = @import("../api/middleware/Tracing.zig").tracing;
const tracingMiddlewareWith = @import("../api/middleware/Tracing.zig").tracingWith;
const Dashboard = @import("Dashboard.zig");
const dashboardRoutesWith = Dashboard.registerRoutesWith;
const BufferPool = @import("../im/BufferPool.zig").BufferPool;

pub const Server = server_mod.Server;

pub const ProfileConfig = struct {
    /// CORS + request-id + recover (panic → 500).
    security_basics: bool = true,
    /// Ring-buffer access log (per-request mutex + 4 string dupes + eviction; the
    /// entries are only readable via `state.access_logger.getEntries()`, nothing in
    /// zmodu reads them). **Off by default** — measured on a 17-layer production
    /// stack at ~8–12x throughput difference when left on for a hot route. Turn on
    /// when you actually read the ring (`getEntries()` / `toJson()`).
    access_log: bool = false,
    /// Capacity of the access-log ring when `access_log = true` (0 = disabled).
    access_log_max_entries: usize = 1024,
    metrics: bool = true,
    /// Idempotency requires an IdempotencyStore — log reminder when true.
    idempotency: bool = false,
    /// Optional CORS allow_origin (default `*`). Kept alive via `HttpProfileState`.
    cors_origin: []const u8 = "*",
};

/// Holds middleware state allocated by `applyHttpDefaults`.
pub const HttpProfileState = struct {
    access_logger: ?AccessLog.AccessLogger = null,
    metrics_collector: ?HttpMetrics.HttpMetricsCollector = null,
    /// Backing storage for CORS `allow_origins` (must outlive Server).
    cors_origins: [1][]const u8 = .{""},

    pub fn init(allocator: std.mem.Allocator) HttpProfileState {
        _ = allocator;
        return .{};
    }

    pub fn deinit(self: *HttpProfileState, allocator: std.mem.Allocator) void {
        if (self.access_logger) |*l| l.deinit();
        _ = allocator;
        self.* = undefined;
    }
};

/// Attach default security + observability middleware. Requires caller-owned `state`.
pub fn applyHttpDefaults(server: *Server, cfg: ProfileConfig, state: *HttpProfileState) !void {
    if (cfg.security_basics) {
        state.cors_origins[0] = cfg.cors_origin;
        try server.addMiddleware(try mw.cors(.{ .allow_origins = &state.cors_origins }));
        try server.addMiddleware(mw.requestId());
        try server.addMiddleware(mw.recover());
    }

    if (cfg.access_log and cfg.access_log_max_entries > 0) {
        state.access_logger = AccessLog.AccessLogger.init(server.allocator, cfg.access_log_max_entries);
        const logger = &state.access_logger.?;
        try server.addMiddleware(.{ .func = AccessLog.accessLogMiddleware(logger), .user_data = logger });
    }

    if (cfg.metrics) {
        state.metrics_collector = HttpMetrics.HttpMetricsCollector.init();
        const collector = &state.metrics_collector.?;
        try server.addMiddleware(metricsMiddleware(collector));
    }

    if (cfg.idempotency) {
        std.log.info("ProfileConfig.idempotency=true: attach http.idempotencyMiddleware(store) manually", .{});
    }
}

fn metricsMiddleware(collector: *HttpMetrics.HttpMetricsCollector) server_mod.Middleware {
    const S = struct {
        fn handler(ctx: *server_mod.Context, next: server_mod.HandlerFn, user_data: ?*anyopaque) anyerror!void {
            const c: *HttpMetrics.HttpMetricsCollector = @ptrCast(@alignCast(user_data orelse return error.InternalError));
            const start_ms = Time.monotonicNowMilliseconds();
            c.beginRequest();
            next(ctx) catch |err| {
                const elapsed_ms: f64 = @floatFromInt(@max(Time.monotonicNowMilliseconds() -| start_ms, 0));
                c.observe(500, elapsed_ms / 1000.0);
                return err;
            };
            const elapsed_ms: f64 = @floatFromInt(@max(Time.monotonicNowMilliseconds() -| start_ms, 0));
            c.observe(if (ctx.responded) ctx.status_code else 200, elapsed_ms / 1000.0);
        }
    };
    return .{ .func = S.handler, .user_data = @ptrCast(collector) };
}

// ── Resilience profile (per-dependency) ──

pub const ResilienceDep = struct {
    name: []const u8,
    max_qps: u32 = 100,
    failure_threshold: u32 = 5,
    success_threshold: u32 = 2,
    timeout_seconds: u64 = 30,
    half_open_max_calls: u32 = 3,
};

pub const ResilienceProfileState = struct {
    allocator: std.mem.Allocator,
    breakers: std.ArrayList(CircuitBreaker) = .empty,
    limiters: std.ArrayList(RateLimiter) = .empty,

    pub fn init(allocator: std.mem.Allocator, deps: []const ResilienceDep) !ResilienceProfileState {
        var self: ResilienceProfileState = .{ .allocator = allocator };
        errdefer self.deinit();
        try self.breakers.ensureTotalCapacity(allocator, deps.len);
        try self.limiters.ensureTotalCapacity(allocator, deps.len);
        for (deps) |d| {
            const cb = try CircuitBreaker.init(allocator, d.name, .{
                .failure_threshold = d.failure_threshold,
                .success_threshold = d.success_threshold,
                .timeout_seconds = d.timeout_seconds,
                .half_open_max_calls = d.half_open_max_calls,
            });
            self.breakers.appendAssumeCapacity(cb);

            const rl = try RateLimiter.init(allocator, d.name, d.max_qps, d.max_qps);
            self.limiters.appendAssumeCapacity(rl);
        }
        return self;
    }

    pub fn deinit(self: *ResilienceProfileState) void {
        for (self.breakers.items) |*b| b.deinit();
        self.breakers.deinit(self.allocator);
        for (self.limiters.items) |*l| l.deinit();
        self.limiters.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn breaker(self: *ResilienceProfileState, name: []const u8) ?*CircuitBreaker {
        for (self.breakers.items) |*b| {
            if (std.mem.eql(u8, b.name, name)) return b;
        }
        return null;
    }

    pub fn limiter(self: *ResilienceProfileState, name: []const u8) ?*RateLimiter {
        for (self.limiters.items) |*l| {
            if (std.mem.eql(u8, l.name, name)) return l;
        }
        return null;
    }
};

/// Alias: create named CB + RL holders for Application bootstrap.
pub const applyResilienceDefaults = ResilienceProfileState.init;

// ── Production profile (one-call hardening) ──

/// Golden-signal families shared by the production-profile request middleware,
/// keyed by route template. Owned by `ProductionProfileState`.
pub const HttpSignals = struct {
    total: *PrometheusMetrics.CounterFamily,
    c2xx: *PrometheusMetrics.CounterFamily,
    c3xx: *PrometheusMetrics.CounterFamily,
    c4xx: *PrometheusMetrics.CounterFamily,
    c5xx: *PrometheusMetrics.CounterFamily,
    latency: *PrometheusMetrics.HistogramFamily,
};

/// Latency buckets for `http_request_duration_milliseconds` (ms): p50-ish
/// through "this request is broken". Cardinality stays fixed so the series is
/// cheap to scrape.
pub const default_latency_buckets = [_]f64{ 1, 5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000 };

/// Everything a production server should have, in one call: connection
/// backpressure, request deadlines, security middleware, access log, tracing,
/// Prometheus `/metrics`, and liveness/readiness probes.
///
/// Must be called **before** any `server.addRoute` / `router.mount*`:
/// `Server.addRoute` snapshots the global middleware chain at registration
/// time, so middleware attached afterwards does not apply to those routes.
pub const ProductionConfig = struct {
    // Connection backpressure (see `Server.Config`).
    /// 0 = unlimited.
    max_connections: usize = 0,
    over_limit_response: Server.OverLimitResponse = .close,
    /// Request-line + header deadline (slowloris). 0 disables.
    header_timeout_ms: u32 = 10_000,
    /// Keep-alive quiet wait after a completed request (`Server.Config.idle_timeout_ms`).
    /// `0` = inherit `header_timeout_ms` (same default as a bare Server).
    /// Set higher than the header budget when long-lived clients should not be
    /// closed by the slowloris timer while idle between requests.
    idle_timeout_ms: u32 = 0,
    /// Body-phase deadline (`Server.Config.body_timeout_ms`). `null` = leave
    /// the Server default (30 s). `0` disables the bound.
    body_timeout_ms: ?u32 = null,
    /// Buffered-response send bound (`Server.Config.response_write_timeout_ms`).
    /// `null` = leave Server default (30 s). `0` = unbounded.
    response_write_timeout_ms: ?u32 = null,
    /// `SO_RCVBUF`/`SO_SNDBUF` hint (`Server.Config.socket_buffer_bytes`).
    /// `null` = leave Server default (2048). `0` = OS defaults.
    socket_buffer_bytes: ?u32 = null,
    /// Request body ceiling (`Server.Config.max_body_size`). `null` = leave as-is.
    max_body_size: ?usize = null,
    /// WS frame send bound (`Server.Config.ws_write_timeout_ms`). `null` = leave
    /// (inherit response write budget). Explicit `0` = unbounded WS writes.
    ws_write_timeout_ms: ?u32 = null,
    /// Cap for the shared 4 KiB WS read-buffer pool (`Server.setWsBufferPool`).
    /// `null` = do not own a pool (WS fibers fall back to per-connection alloc).
    /// Set when the app serves WebSocket traffic so frames reuse pooled slices
    /// instead of allocating ~4 KiB per live connection.
    ws_buffer_pool_max: ?usize = null,
    /// Overrides `Server.request_timeout_ms` when set (handler-stage budget).
    request_timeout_ms: ?u32 = null,
    /// Overrides `Server.io_mode` when set (`.threaded` or `.reactor`).
    io_mode: ?Server.IoMode = null,
    /// Overrides `Server.reactor_shards` when set (`0` = auto).
    reactor_shards: ?usize = null,
    /// Overrides `Server.reactor_worker_threads` when set (`0` = inline on shard).
    reactor_worker_threads: ?usize = null,
    /// Overrides `Server.reactor_worker_queue_cap` when set (`0` = unbounded).
    reactor_worker_queue_cap: ?usize = null,

    /// Base middleware switches (CORS / request-id / recover / access log / metrics-in-memory).
    http: ProfileConfig = .{},

    /// `GET /metrics` in Prometheus text format, plus golden-signal counters.
    prometheus: bool = true,
    metrics_path: []const u8 = "/metrics",
    /// Label used for the per-route split of the golden signals.
    route_label: []const u8 = "route",
    /// Hard cap on distinct label values; the rest collapse into `__other__`.
    max_route_series: usize = 64,

    /// Liveness + readiness probes (JSON).
    health: bool = true,
    /// Liveness probe bypasses the global middleware chain
    /// (`Route.bypass_middleware`): the handler is a self-contained JSON
    /// response and the chain (request-id, metrics, CORS, security headers,
    /// tracing, app auth/rate-limit) dominates probe cost. Readiness keeps
    /// the full chain because it runs real dependency checks. Set `false` to
    /// keep liveness observable through middleware like every other route.
    liveness_bypass_middleware: bool = true,
    liveness_path: []const u8 = "health/live",
    readiness_path: []const u8 = "health/ready",

    /// Human dashboard routes (`/`, `/dashboard`, `/api/dashboard/*`).
    dashboard: bool = false,

    /// `x-trace-id` injection + latency logging.
    tracing: bool = true,
    /// Per-request `std.log.info("[trace=…] …")` emission when `tracing = true`.
    /// `null` (default) follows `http.access_log`: with `access_log` now off by
    /// default this also silences per-request trace logs (avoiding stderr lock
    /// contention under high-concurrency keep-alive) while keeping `x-trace-id` /
    /// `traceparent` propagation and `ctx.setTraceId` active. Set `tracing_log =
    /// true` explicitly to keep per-request trace lines without the ring.
    tracing_log: ?bool = null,

    /// Opt-in per-middleware timing (`Server.middleware_profile`). When true,
    /// each request records nested elapsed ns per chain slot on the `Context`
    /// and accumulates totals exposed by the dashboard's `/api/dashboard/stats`
    /// under `middleware_timing`. Leave false on latency-sensitive routes: it
    /// adds two clock reads per middleware.
    profile_middleware: bool = false,
};

/// Owns everything `productionProfile` allocates. The caller keeps it on the
/// stack; it must outlive the Server (CORS backing storage, probe handlers,
/// optional WS `BufferPool`).
pub const ProductionProfileState = struct {
    http_state: HttpProfileState = .{},
    prometheus: ?PrometheusMetrics = null,
    signals: ?*HttpSignals = null,
    health: ?HealthEndpoint = null,
    /// Backing storage for the readiness handler's endpoint pointer.
    health_ptr: ?*HealthEndpoint = null,
    /// Data feed for the dashboard routes: the live server (route / middleware
    /// counts) and, when `http.metrics` is on, the shared HttpMetricsCollector.
    dashboard_source: Dashboard.DataSource = .{},
    /// Owned WS read-buffer pool when `ProductionConfig.ws_buffer_pool_max` is set.
    /// Wired via `Server.setWsBufferPool`; must outlive the Server (caller
    /// `defer state.deinit` after `server.deinit`).
    ws_buffer_pool: ?BufferPool = null,
    /// Scrapes `Server.active_connections` / `connections_rejected_total` into
    /// Prometheus when `prometheus = true` (#14). Must outlive scrapes.
    conn_metrics: ?ConnMetricsBridge = null,
    /// Aggregate middleware timings when `profile_middleware = true`.
    middleware_profile: http_types.MiddlewareProfile = .{},

    pub fn init(allocator: std.mem.Allocator) ProductionProfileState {
        _ = allocator;
        return .{};
    }

    pub fn deinit(self: *ProductionProfileState, allocator: std.mem.Allocator) void {
        if (self.signals) |sg| allocator.destroy(sg);
        if (self.prometheus) |*p| p.deinit();
        if (self.health) |*h| h.deinit();
        if (self.ws_buffer_pool) |*pool| pool.deinit();
        self.conn_metrics = null;
        self.http_state.deinit(allocator);
        self.* = undefined;
    }
};

/// Samples accept-path connection & Reactor gauges on each `/metrics` scrape (#14).
pub const ConnMetricsBridge = struct {
    server: *Server,
    active: *PrometheusMetrics.Gauge,
    rejected: *PrometheusMetrics.Gauge,
    reactor_active: *PrometheusMetrics.Gauge,
    reactor_handoffs: *PrometheusMetrics.Gauge,
    reactor_worker_queue_depth: *PrometheusMetrics.Gauge,
    reactor_worker_rejected: *PrometheusMetrics.Gauge,

    pub fn sample(userdata: ?*anyopaque) void {
        const self: *ConnMetricsBridge = @ptrCast(@alignCast(userdata orelse return));
        self.active.set(@floatFromInt(self.server.active_connections.load(.monotonic)));
        self.rejected.set(@floatFromInt(self.server.connections_rejected_total.load(.monotonic)));
        self.reactor_active.set(@floatFromInt(self.server.reactor_connections_active.load(.monotonic)));
        self.reactor_handoffs.set(@floatFromInt(self.server.reactor_handoffs_total.load(.monotonic)));
        self.reactor_worker_queue_depth.set(@floatFromInt(self.server.reactor_worker_queue_depth.load(.monotonic)));
        self.reactor_worker_rejected.set(@floatFromInt(self.server.reactor_worker_rejected_total.load(.monotonic)));
    }
};

pub fn productionProfile(server: *Server, cfg: ProductionConfig, state: *ProductionProfileState) !void {
    // 1. Connection-level backpressure + deadlines.
    server.max_connections = cfg.max_connections;
    server.over_limit_response = cfg.over_limit_response;
    server.header_timeout_ms = cfg.header_timeout_ms;
    server.idle_timeout_ms = cfg.idle_timeout_ms;
    if (cfg.body_timeout_ms) |t| server.body_timeout_ms = t;
    if (cfg.response_write_timeout_ms) |t| server.response_write_timeout_ms = t;
    if (cfg.socket_buffer_bytes) |n| server.socket_buffer_bytes = n;
    if (cfg.max_body_size) |n| server.max_body_size = n;
    if (cfg.ws_write_timeout_ms) |t| server.ws_write_timeout_ms = t;
    if (cfg.request_timeout_ms) |t| server.request_timeout_ms = t;
    if (cfg.io_mode) |m| server.io_mode = m;
    if (cfg.reactor_shards) |n| server.reactor_shards = n;
    if (cfg.reactor_worker_threads) |n| server.reactor_worker_threads = n;
    if (cfg.reactor_worker_queue_cap) |n| server.reactor_worker_queue_cap = n;
    if (cfg.ws_buffer_pool_max) |max| {
        state.ws_buffer_pool = BufferPool.init(server.allocator, server.io, max);
        server.setWsBufferPool(&state.ws_buffer_pool.?);
    }
    if (cfg.max_connections == 0) {
        std.log.warn("[profile] productionProfile: max_connections=0 (unlimited) — set it to cap accept floods", .{});
    }

    // Wildcard CORS is the default of the low-level middleware; in a
    // production profile it is almost always a mistake (any origin may read
    // authenticated responses), so say so loudly instead of silently shipping it.
    if (cfg.http.security_basics and std.mem.eql(u8, cfg.http.cors_origin, "*")) {
        std.log.warn("[profile] CORS allow_origins=\"*\": set ProductionConfig.http.cors_origin to your real origin", .{});
    }

    // 2. Security + observability middleware (CORS, request-id, recover, access log, counters).
    try applyHttpDefaults(server, cfg.http, &state.http_state);
    if (cfg.profile_middleware) server.middleware_profile = &state.middleware_profile;
    try server.addMiddleware(try mw.securityHeaders(null));
    if (cfg.tracing) {
        const log_requests = cfg.tracing_log orelse cfg.http.access_log;
        try server.addMiddleware(if (log_requests) tracingMiddleware() else tracingMiddlewareWith(.{ .log_requests = false }));
    }

    // 3. Prometheus exposition — golden signals, labeled by route template.
    //
    // The label is the *matched pattern* (`/orders/{id}`), never the raw path:
    // ids in labels would blow the series budget up. Cardinality is capped and
    // spills into `route="__other__"` — see CounterFamily.
    if (cfg.prometheus) {
        state.prometheus = PrometheusMetrics.init(server.allocator);
        const m = &state.prometheus.?;
        const route_label = cfg.route_label;
        const total = try m.createCounterFamily("http_requests_total", "Total HTTP requests", route_label, cfg.max_route_series, server.io);
        const c2xx = try m.createCounterFamily("http_responses_2xx_total", "HTTP responses with a 2xx status", route_label, cfg.max_route_series, server.io);
        const c3xx = try m.createCounterFamily("http_responses_3xx_total", "HTTP responses with a 3xx status", route_label, cfg.max_route_series, server.io);
        const c4xx = try m.createCounterFamily("http_responses_4xx_total", "HTTP responses with a 4xx status", route_label, cfg.max_route_series, server.io);
        const c5xx = try m.createCounterFamily("http_responses_5xx_total", "HTTP responses with a 5xx status (5xx rate = error budget burn)", route_label, cfg.max_route_series, server.io);
        const latency = try m.createHistogramFamily(
            "http_request_duration_milliseconds",
            "HTTP request duration in milliseconds",
            route_label,
            cfg.max_route_series,
            &default_latency_buckets,
            server.io,
        );
        const signals = try server.allocator.create(HttpSignals);
        signals.* = .{
            .total = total,
            .c2xx = c2xx,
            .c3xx = c3xx,
            .c4xx = c4xx,
            .c5xx = c5xx,
            .latency = latency,
        };
        state.signals = signals;
        try server.addMiddleware(.{
            .func = struct {
                fn handler(ctx: *server_mod.Context, next: server_mod.HandlerFn, user_data: ?*anyopaque) anyerror!void {
                    const s: *HttpSignals = @ptrCast(@alignCast(user_data orelse return error.NoMetrics));
                    // Unmatched route (`404`) and skipped dispatch collapse into
                    // one series. ComptimeRouter stores patterns without a
                    // leading slash (`api/v1/tenants`) while server routes keep
                    // it (`/metrics`) — normalize, or the same endpoint shows up
                    // as two series.
                    var route_buf: [192]u8 = undefined;
                    const raw_route = ctx.route_template orelse "__unmatched__";
                    const route: []const u8 = if (raw_route.len > 0 and raw_route[0] != '/' and !std.mem.startsWith(u8, raw_route, "__"))
                        std.fmt.bufPrint(&route_buf, "/{s}", .{raw_route}) catch raw_route
                    else
                        raw_route;
                    const start = Time.monotonicNowMilliseconds();
                    s.total.get(route).inc();
                    next(ctx) catch |err| {
                        const elapsed: f64 = @floatFromInt(@max(Time.monotonicNowMilliseconds() -| start, 0));
                        s.latency.get(route).observe(elapsed);
                        s.c5xx.get(route).inc();
                        return err;
                    };
                    const status = if (ctx.responded) ctx.status_code else 200;
                    const elapsed: f64 = @floatFromInt(@max(Time.monotonicNowMilliseconds() -| start, 0));
                    s.latency.get(route).observe(elapsed);
                    switch (status / 100) {
                        2 => s.c2xx.get(route).inc(),
                        3 => s.c3xx.get(route).inc(),
                        4 => s.c4xx.get(route).inc(),
                        5 => s.c5xx.get(route).inc(),
                        else => {},
                    }
                }
            }.handler,
            .user_data = @ptrCast(signals),
        });
        // Accept-path capacity (#14): live connections + shed count. Gauges
        // (not counters) so a scrape can overwrite absolute atomics — same
        // shape as Runtime.MetricsBridge. Replaces any prior scrape hook on
        // this PrometheusMetrics instance; compose elsewhere if you need both.
        const active_g = try m.createGauge("http_active_connections", "Accepted connections currently being served");
        const rejected_g = try m.createGauge(
            "http_connections_rejected_total",
            "Connections shed by max_connections or concurrent dispatch backpressure (monotonic)",
        );
        const reactor_active_g = try m.createGauge(
            "http_reactor_connections_active",
            "Connections currently owned by Reactor shards",
        );
        const reactor_handoffs_g = try m.createGauge(
            "http_reactor_handoffs_total",
            "Connections handed off from Reactor to fiber path for H2/WS/SSE (monotonic)",
        );
        const reactor_qdepth_g = try m.createGauge(
            "http_reactor_worker_queue_depth",
            "Requests currently queued in the Reactor worker pool",
        );
        const reactor_qrej_g = try m.createGauge(
            "http_reactor_worker_rejected_total",
            "Requests shed with 503 when Reactor worker queue cap is full (monotonic)",
        );
        state.conn_metrics = .{
            .server = server,
            .active = active_g,
            .rejected = rejected_g,
            .reactor_active = reactor_active_g,
            .reactor_handoffs = reactor_handoffs_g,
            .reactor_worker_queue_depth = reactor_qdepth_g,
            .reactor_worker_rejected = reactor_qrej_g,
        };
        m.setScrapeHook(ConnMetricsBridge.sample, &state.conn_metrics.?);

        try m.registerMetricsRoutePath(server, cfg.metrics_path);
    }

    // 4. K8s-style probes.
    if (cfg.health) {
        state.health = HealthEndpoint.init(server.allocator);
        state.health_ptr = &state.health.?;
        try state.health.?.registerCheck("process", "process liveness", HealthEndpointMod.LivenessProbe.check);
        try server.addRoute(.{
            .method = .GET,
            .path = cfg.liveness_path,
            .handler = HealthEndpointMod.handleLiveness,
            .bypass_middleware = cfg.liveness_bypass_middleware,
        });
        try server.addRoute(.{
            .method = .GET,
            .path = cfg.readiness_path,
            .handler = HealthEndpointMod.handleReadiness(state.health_ptr.?),
        });
    }

    // 5. Optional dashboard.
    if (cfg.dashboard) {
        var dash_group = RouteRegistrar.init(server, "");
        state.dashboard_source.server = server;
        if (state.http_state.metrics_collector) |*c| {
            state.dashboard_source.http_metrics = c;
        }
        try dashboardRoutesWith(&dash_group, &state.dashboard_source);
    }
}

test "applyHttpDefaults wires security + obs middleware" {
    const allocator = std.testing.allocator;
    var server = Server.init(std.testing.io, allocator, 0);
    defer server.deinit();

    var state = HttpProfileState.init(allocator);
    defer state.deinit(allocator);

    try applyHttpDefaults(&server, .{ .security_basics = true, .access_log = true, .metrics = true }, &state);
    try std.testing.expect(server.global_middleware.items.len >= 5);
}

test "productionProfile dashboard serves real counts" {
    const allocator = std.testing.allocator;
    var server = Server.init(std.testing.io, allocator, 0);
    defer server.deinit();

    var profile = ProductionProfileState.init(allocator);
    defer profile.deinit(allocator);

    try productionProfile(&server, .{
        .prometheus = false,
        .health = true,
        .dashboard = true,
        .tracing = false,
        .http = .{ .access_log = false, .metrics = true },
    }, &profile);

    const Testkit = @import("Testkit.zig");
    var resp = try Testkit.dispatch(&server, .GET, "/api/dashboard/stats", null);
    defer resp.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);

    const StatsDoc = struct {
        routes: usize,
        middleware: usize,
        http: ?struct { requests: u64, in_flight: u64 },
    };
    const parsed = try std.json.parseFromSlice(StatsDoc, allocator, resp.body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    // Dashboard's own 5 routes + the profile's health/metrics routes, counted
    // live from the trie — never a hardcoded number.
    try std.testing.expect(parsed.value.routes >= 5);
    try std.testing.expect(parsed.value.middleware >= 4);
    // The shared HttpMetricsCollector is wired in, so the http block exists.
    // This very request sits in-flight inside the collector while the handler
    // snapshots it — cumulative counts only see completed requests.
    const http = parsed.value.http orelse return error.NoHttpBlock;
    try std.testing.expectEqual(@as(u64, 1), http.in_flight);
}

test "ResilienceProfileState creates named breakers" {
    const allocator = std.testing.allocator;
    var res = try ResilienceProfileState.init(allocator, &.{
        .{ .name = "db", .max_qps = 10 },
        .{ .name = "payment", .max_qps = 5, .failure_threshold = 2 },
    });
    defer res.deinit();

    try std.testing.expect(res.breaker("db") != null);
    try std.testing.expect(res.breaker("payment") != null);
    try std.testing.expect(res.limiter("db") != null);
    try std.testing.expect(res.breaker("missing") == null);
}

test "productionProfile applies backpressure, metrics and probes" {
    const allocator = std.testing.allocator;
    const Testkit = @import("Testkit.zig");

    var server = Server.init(std.testing.io, allocator, 0);
    defer server.deinit();

    var state = ProductionProfileState.init(allocator);
    defer state.deinit(allocator);

    try productionProfile(&server, .{
        .max_connections = 512,
        .over_limit_response = .unavailable,
        .header_timeout_ms = 4000,
        .idle_timeout_ms = 120_000,
        .body_timeout_ms = 45_000,
        .response_write_timeout_ms = 20_000,
        .socket_buffer_bytes = 4096,
        .max_body_size = 2 * 1024 * 1024,
        .ws_write_timeout_ms = 10_000,
        .ws_buffer_pool_max = 64,
        .request_timeout_ms = 15_000,
        .io_mode = .reactor,
        .reactor_shards = 4,
        .reactor_worker_threads = 8,
        .reactor_worker_queue_cap = 256,
        .dashboard = true,
    }, &state);

    // Connection backpressure lands on the live Server fields (read by the
    // accept loop), not just on a Config that was already consumed.
    try std.testing.expectEqual(@as(usize, 512), server.max_connections);
    try std.testing.expectEqual(Server.OverLimitResponse.unavailable, server.over_limit_response);
    try std.testing.expectEqual(@as(u32, 4000), server.header_timeout_ms);
    try std.testing.expectEqual(@as(u32, 120_000), server.idle_timeout_ms);
    try std.testing.expectEqual(@as(u32, 45_000), server.body_timeout_ms);
    try std.testing.expectEqual(@as(u32, 20_000), server.response_write_timeout_ms);
    try std.testing.expectEqual(@as(u32, 4096), server.socket_buffer_bytes);
    try std.testing.expectEqual(@as(usize, 2 * 1024 * 1024), server.max_body_size);
    try std.testing.expectEqual(@as(u32, 10_000), server.ws_write_timeout_ms);
    try std.testing.expectEqual(@as(u32, 15_000), server.request_timeout_ms);
    try std.testing.expectEqual(Server.IoMode.reactor, server.io_mode);
    try std.testing.expectEqual(@as(usize, 4), server.reactor_shards);
    try std.testing.expectEqual(@as(usize, 8), server.reactor_worker_threads);
    try std.testing.expectEqual(@as(usize, 256), server.reactor_worker_queue_cap);
    try std.testing.expect(server.ws_buffer_pool != null);
    try std.testing.expect(state.ws_buffer_pool != null);
    try std.testing.expectEqual(@as(usize, 64), state.ws_buffer_pool.?.max);

    // Middleware: security basics + security headers + tracing + request counter.
    try std.testing.expect(server.global_middleware.items.len >= 7);

    // Exercise a route so the families have a series to render (status and
    // latency are recorded after the handler returns). Readiness runs through
    // the chain; liveness bypasses it and is therefore not a metrics series.
    {
        var hit = try Testkit.dispatch(&server, .GET, "/health/ready", null);
        defer hit.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), hit.status_code);
    }

    // Prometheus exposition is live, and the golden signals are split by the
    // matched route *template* — not the raw path.
    {
        var resp = try Testkit.dispatch(&server, .GET, "/metrics", null);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
        try std.testing.expect(state.conn_metrics != null);
        inline for (.{
            "http_requests_total",
            "http_responses_2xx_total",
            "http_responses_4xx_total",
            "http_responses_5xx_total",
            "http_request_duration_milliseconds_bucket",
            "http_active_connections",
            "http_connections_rejected_total",
            "http_reactor_connections_active",
            "http_reactor_handoffs_total",
            "http_reactor_worker_queue_depth",
            "http_reactor_worker_rejected_total",
        }) |metric| {
            try std.testing.expect(std.mem.indexOf(u8, resp.body, metric) != null);
        }
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "http_requests_total{route=\"/health/ready\"}") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "http_request_duration_milliseconds_count{route=\"/health/ready\"}") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "route=\"/health/live\"") == null);
    }

    {
        var resp = try Testkit.dispatch(&server, .GET, "/health/live", null);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "UP") != null);
    }

    {
        var resp = try Testkit.dispatch(&server, .GET, "/health/ready", null);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "UP") != null);
    }

    {
        var resp = try Testkit.dispatch(&server, .GET, "/api/dashboard/stats", null);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    }
}

test "productionProfile liveness bypasses middleware while readiness keeps it" {
    const allocator = std.testing.allocator;
    const Testkit = @import("Testkit.zig");

    var server = Server.init(std.testing.io, allocator, 0);
    defer server.deinit();
    var state = ProductionProfileState.init(allocator);
    defer state.deinit(allocator);

    const Probe = struct {
        var calls: usize = 0;
        fn mw(ctx: *server_mod.Context, next: server_mod.HandlerFn, _: ?*anyopaque) anyerror!void {
            calls += 1;
            try next(ctx);
        }
    };
    Probe.calls = 0;
    try server.addMiddleware(.{ .func = Probe.mw });
    try productionProfile(&server, .{ .prometheus = false, .dashboard = false }, &state);

    {
        var resp = try Testkit.dispatch(&server, .GET, "/health/live", null);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    }
    try std.testing.expectEqual(@as(usize, 0), Probe.calls);

    {
        var resp = try Testkit.dispatch(&server, .GET, "/health/ready", null);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    }
    try std.testing.expectEqual(@as(usize, 1), Probe.calls);
}

test "productionProfile honours custom endpoint paths" {
    const allocator = std.testing.allocator;
    const Testkit = @import("Testkit.zig");

    var server = Server.init(std.testing.io, allocator, 0);
    defer server.deinit();

    var state = ProductionProfileState.init(allocator);
    defer state.deinit(allocator);

    try productionProfile(&server, .{
        .metrics_path = "internal/metrics",
        .liveness_path = "livez",
        .readiness_path = "readyz",
        .dashboard = false,
    }, &state);

    inline for (.{ "/internal/metrics", "/livez", "/readyz" }) |p| {
        var resp = try Testkit.dispatch(&server, .GET, p, null);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    }
}

test "productionProfile wires middleware_profile when profile_middleware is enabled" {
    const allocator = std.testing.allocator;
    const Testkit = @import("Testkit.zig");

    var server = Server.init(std.testing.io, allocator, 0);
    defer server.deinit();
    var state = ProductionProfileState.init(allocator);
    defer state.deinit(allocator);

    try productionProfile(&server, .{
        .prometheus = false,
        .dashboard = false,
        .profile_middleware = true,
        .http = .{ .access_log = false },
    }, &state);
    try std.testing.expect(server.middleware_profile == &state.middleware_profile);

    {
        var resp = try Testkit.dispatch(&server, .GET, "/health/ready", null);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    }
    const outer = state.middleware_profile.snapshot(0) orelse return error.MissingProfile;
    try std.testing.expectEqual(@as(u64, 1), outer.count);
    try std.testing.expect(outer.total_ns > 0);
}

test "ResilienceProfileState.init does not leak on OOM" {
    const deps = [_]ResilienceDep{
        .{ .name = "db", .max_qps = 10 },
        .{ .name = "payment", .max_qps = 5, .failure_threshold = 2 },
    };
    const Run = struct {
        fn run(alloc: std.mem.Allocator) !void {
            var res = try ResilienceProfileState.init(alloc, &deps);
            defer res.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Run.run, .{});
}
