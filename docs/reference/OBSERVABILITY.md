# Observability & Alerting Guide

This guide covers wiring Prometheus metrics, Kubernetes health probes, runtime worker gauges, structured logs, and OpenTelemetry tracing in production.

## 1. One-Line Production Setup (`http.productionProfile`)

Call `zmodu.http.productionProfile` **before** registering any routes (`router.mountAll` or `server.addRoute`), because `addRoute` snapshots the active global middleware chain at registration time:

```zig
var server = zmodu.http.Server.init(io, allocator, 8080);
defer server.deinit();

var profile = zmodu.http.ProductionProfileState.init(allocator);
defer profile.deinit(allocator);

try zmodu.http.productionProfile(&server, .{
    .max_connections = 4096,
    .header_timeout_ms = 10_000,
}, &profile);
```

Endpoints registered by `productionProfile`:

| Path | Description |
|------|-------------|
| `GET /metrics` | Prometheus exposition format (`text/plain; version=0.0.4`) |
| `GET /health/live` | Liveness probe (`200 UP`) |
| `GET /health/ready` | Readiness probe |
| `GET /`, `/dashboard`, `/api/dashboard/*` | Optional human-readable dashboard (when `.dashboard = true`) |

Override default paths via `metrics_path`, `liveness_path`, and `readiness_path`.

`GET /health/live` is registered with `Route.bypass_middleware = true` (`ProductionConfig.liveness_bypass_middleware`, default `true`): it answers directly and skips request-id, Prometheus golden signals, CORS, security headers, tracing and app-added auth/rate-limit middleware. That keeps K8s probe traffic from paying for the middleware chain (and from consuming auth/rate-limit quota), but means liveness hits are **not** counted in `http_requests_total`. `/health/ready` stays on the full chain because it performs real checks. Set `liveness_bypass_middleware = false` if you need liveness visible in middleware metrics.

### Per-Middleware Timing (opt-in)

`productionProfile` can record how long each middleware slot in the composed chain takes. Enable it with `.profile_middleware = true` (or wire `server.middleware_profile = &state.middleware_profile` yourself). With `.dashboard = true`, `GET /api/dashboard/stats` then includes a `middleware_timing` array (`[]` when unwired):

```json
"middleware_timing": [
  {"slot": 0, "count": 42, "total_ns": 812345, "avg_ns": 19341},
  {"slot": 1, "count": 42, "total_ns": 123456, "avg_ns": 2939}
]
```

- `slot` is the index in the route's composed chain: global middleware first, then route middleware. Routes with different chains share slot numbers.
- Measurements are **nested**: slot `i` includes downstream middleware and the handler, so `total_ns` at slot 0 is the whole chain while the innermost slot is closest to handler cost.
- `count` is the number of completed middleware executions; `total_ns` / `avg_ns` are cumulative nanoseconds.
- Routes registered with `Route.bypass_middleware` record nothing. Slots beyond `http.MiddlewareProfile.max_slots` (24) are ignored.
- The default is `false`: enabling it adds a monotonic clock read before and after each middleware plus one small per-request arena buffer for the 24 slot values. With profiling off the request context carries only a null field.

`Server.middleware_profile` works without `productionProfile` too; each `Context` also carries the per-request nested timings in `ctx.middlewareElapsed(slot)` (`0` when profiling is off or the slot did not run). The built-in dashboard renders the same rows as a table when `.dashboard = true` and the profile is wired.

## 2. HTTP Golden Signals

`productionProfile` exports the following series by default:

| Metric | Type | Description |
|--------|------|-------------|
| `http_requests_total` | Counter | Total HTTP requests |
| `http_responses_2xx_total` | Counter | 2xx responses |
| `http_responses_3xx_total` | Counter | 3xx responses |
| `http_responses_4xx_total` | Counter | 4xx client error responses |
| `http_responses_5xx_total` | Counter | 5xx server error responses |
| `http_request_duration_milliseconds` | Histogram | Request latency (buckets: 1, 5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000 ms) |
| `http_active_connections` | Gauge | Accepted connections currently served (#14) |
| `http_connections_rejected_total` | Gauge | Shed by `max_connections` or concurrent backpressure (monotonic; #14). On Darwin Threaded Io this also ticks when `kern.num_taskthreads` is hit (#24) — see `zmodu.OsLimits` / `Preflight.threadedIoBudgetCheck` |

### Bounded Route Labels

Golden signals carry a `route` label populated from `ctx.route_template` (the matched pattern such as `/orders/{id}`, never the raw URL path). Unmatched routes map to `route="__unmatched__"`. Label cardinality is capped by `ProductionConfig.max_route_series` (default `64`); additional patterns map to `route="__other__"`.

Never place high-cardinality identifiers (`tenant_id`, `user_id`, `order_id`) into Prometheus labels. Use `createCounterFamily` / `createHistogramFamily` for small bounded dimensions, and register all custom metrics at startup before the first `GET /metrics` scrape freezes the registry.

## 3. Runtime Execution Plane Metrics (37 Gauges via `MetricsBridge`)

HTTP metrics do not observe worker mailboxes, worker pools, or timer lag. When using `app.runtime()`, wire `Runtime.MetricsBridge`:

```zig
var bridge = try Runtime.MetricsBridge(PrometheusMetrics).init(&rt, &metrics);
metrics.setScrapeHook(bridge.publish);
```

### 3.1 CPU Worker Pool & Blocking Pool (9 Gauges Each)

| Metric | Description |
|--------|-------------|
| `zigmodu_runtime_pool_{declared,threads,claimed,dispatches}` | Pool configuration, active claims, and dispatch count |
| `zigmodu_runtime_pool_ready_len_{high,normal,low}` | Ready queue depth per priority class |
| `zigmodu_runtime_pool_ready_push_failures` | Contract invariant gauge (**must remain 0**) |
| `zigmodu_runtime_pool_wait_max_ms_{high,normal,low}` | High-water mark claim wait time |
| `zigmodu_runtime_pool_starvation_events_{high,normal,low}` | Claims waiting longer than `starvation_threshold_ms` (**must remain 0**) |
| `zigmodu_runtime_blocking_pool_*` | Corresponding 9 gauges for the blocking pool |

### 3.2 Mailboxes, Timers & Supervision (13 Gauges)

| Metric | Description |
|--------|-------------|
| `zigmodu_runtime_{workers,running}` | Total spawned workers vs currently running workers |
| `zigmodu_runtime_messages_{received,sent}` | Mailbox message throughput |
| `zigmodu_runtime_messages_dropped` | Messages rejected due to full mailboxes (`error.Full`) |
| `zigmodu_runtime_messages_discarded_on_stop` | Pending messages discarded during shutdown |
| `zigmodu_runtime_handler_errors` | Unhandled errors returned by worker handlers |
| `zigmodu_runtime_group_restarts` | Supervision group restarts |
| `zigmodu_runtime_supervised_stops` | Workers stopped after exhausting their error budget |
| `zigmodu_runtime_timer_fires` | Fired timers |
| `zigmodu_runtime_timer_lag_ms` | Maximum timer firing lag in milliseconds |
| `zigmodu_runtime_timer_deliveries_dropped` | Timer deliveries dropped due to full target mailbox |
| `zigmodu_runtime_timers_discarded` | Armed timers discarded during shutdown |

## 4. Outbox & Database Pool Metrics

```zig
// 1. Transactional Outbox consumer metrics and background polling
var consumer = zmodu.outbox.OutboxConsumer.init(allocator, &backend, .{}, ctx, handler);
try consumer.setMetrics(profile.prometheus.?);
try consumer.startPolling(io, 1000);
defer consumer.stopPolling();

// 2. Database connection pool gauges sampled on scrape
const pool_active = try metrics.createGauge("db_pool_active", "Active pooled DB connections");
const pool_waiters = try metrics.createGauge("db_pool_waiters", "Requests waiting for a DB connection");
metrics.setScrapeHook(struct {
    fn sample(ud: ?*anyopaque) void {
        const db: *data.Client = @ptrCast(@alignCast(ud.?));
        if (db.poolMetrics()) |pm| {
            pool_active.set(@floatFromInt(pm.current_active));
            pool_waiters.set(@floatFromInt(pm.current_waiters));
        }
    }
}.sample, &db);
```

## 4.1 Cluster bus metrics (`ClusterMetrics` / Bootstrap)

Wire with `bus.setMetrics(&cluster_metrics)` (or `ClusterBootstrap`). Series are label-free totals unless noted. Full contract: [`DISTRIBUTED.md`](./DISTRIBUTED.md) §2.

| Metric | Type | When it moves |
|--------|------|----------------|
| `zigmodu_cluster_bus_{enqueue,drained}_total` | Counter | Outbox path (`queue_capacity > 0`) |
| `zigmodu_cluster_bus_dropped_{queue_full,send_failed,quarantined}_total` | Counter | Loss windows |
| `zigmodu_cluster_bus_queue_depth{,_max}` / `bus_oldest_queued_ms` | Gauge | Drain lag |
| `zigmodu_cluster_bus_reliable_{acked,retry,expired}_total` / `bus_reliable_inflight` | Counter/Gauge | `#16` at-least-once |
| `zigmodu_cluster_bus_reliable_degraded_{peer_unsupported,inflight_full}_total` | Counter | `#21` fail-open |
| `zigmodu_cluster_bus_reliable_durable_enabled` | Gauge | `1` when `durable_inflight_path` set |
| `zigmodu_cluster_bus_reliable_durable_recovered_total` | Counter | Frames restored on `setOutboundConfig` |
| `zigmodu_cluster_bus_reliable_durable_compact_total` | Counter | Journal compact completions |
| `zigmodu_cluster_bus_peer_*` + `bus_peer_metrics_omitted` | Gauge | Top-N peer pressure (#22) |

## 5. PromQL Queries & Alert Thresholds

```text
# Request rate (QPS, 5m window)
sum(rate(http_requests_total[5m]))

# 5xx error ratio
sum(rate(http_responses_5xx_total[5m])) / clamp_min(sum(rate(http_requests_total[5m])), 0.001)

# P95 / P99 latency
histogram_quantile(0.95, sum(rate(http_request_duration_milliseconds_bucket[5m])) by (le))
histogram_quantile(0.99, sum(rate(http_request_duration_milliseconds_bucket[5m])) by (le))
```

| Alert | Condition | Action |
|-------|-----------|--------|
| Instance Down | `up{job="zmodu"} == 0` for 1m | Check supervisor logs and `zmodu.panicHook` stderr output |
| High 5xx Rate | 5xx ratio > 1% for 5m (or > 5% for 1m) | Inspect error logs and trace IDs; roll back if caused by deploy |
| High Latency | P95 > 500 ms for 10m | Check `db_pool_waiters` and downstream dependencies |
| Outbox Backlog | `outbox_pending` growing for 5m or `outbox_failed_total` > 0 | Check downstream broker connectivity and dead-letter rows |
| Pool Saturation | `db_pool_waiters > 0` for 1m | Increase pool capacity or optimize slow queries |
| Runtime pool starvation | any `zigmodu_runtime_pool_starvation_events_* > 0` | Fairness contract broken — inspect pooled-worker load / priority mix; must stay 0 |
| Runtime pool claim wait | `zigmodu_runtime_pool_wait_max_ms_*` rising under load | Cap concurrent `.pooled` workers or raise pool size; see `docs/grafana/zigmodu-overview.json` panels |
| HTTP connection shed | `rate(http_connections_rejected_total[5m]) > 0` | Cap / Darwin thread ceiling / flood — check `max_connections`, `OsLimits`, Linux soak path |
| Bus outbox drops | `rate(zigmodu_cluster_bus_dropped_queue_full_total[5m]) > 0` for >30s | Raise `queue_capacity` or isolate slow peer (`DISTRIBUTED.md` §2.2) |
| Reliable degrade | `rate(zigmodu_cluster_bus_reliable_degraded_*_total[5m]) > 0` | Finish rolling receivers before enabling at-least-once (#21) |
| Durable recover spike | `increase(zigmodu_cluster_bus_reliable_durable_recovered_total[10m]) > 0` after restart | Expected once per journaled crash; sustained growth ⇒ peers not acking |

Import `docs/grafana/zigmodu-overview.json` for golden signals, runtime pool fairness (`pool_wait_max_ms_*` / `pool_starvation_events_*`), HTTP connection shed (`http_active_connections` / `http_connections_rejected_*`, #14/#24), and cluster bus panels (durable inflight #16, degrade #21, outbox drops #11/#23). Scrape job must be `zmodu`（与 `examples/production-deploy/prometheus.yml` / Target-up 一致）。参考告警规则：`examples/production-deploy/prometheus-alerts.yml`（compose profile `observability`）；k8s 可用同文件表达式的 `PrometheusRule`（`k8s.yaml` 末尾，需 prometheus-operator）。CI 门禁：`bash scripts/check-observability-assets.sh`（dashboard job 标签 / 必备面板 / alerts / compose 挂载 / k8s rule）。

## 6. Logs, Tracing & Panic Attribution

- **Request trace correlation**: `tracingMiddleware` / `tracing()`（`productionProfile` 默认挂这个）只做关联：优先 W3C `traceparent`，再 `x-trace-id`（拒 >128 / 非打印）；否则铸造 32-hex TraceId。`ctx.setTraceId` + 回写 `x-trace-id`；W3C 形时回写本跳 `traceparent`（新 span id，**继承入站 sampled flags**）。Handler：`ctx.logScope("orders")`。
- **HTTP server spans**：`http.tracingWithTracer(&opts)`（`TracingWithTracerOpts` 须活过 server）在 `DistributedTracer` 上建 kind=server span（`http.method` / `http.route` / `http.status_code`；5xx→ERROR）；入站 TP → `startContinued`。`on_finished` 接手导出/释放；勿与 `tracing()` 叠挂。
- **OTLP Export**: Use `zmodu.observability.OtlpExporter` (`exportSpans`) to push spans over `http://` or `https://`. Collector auth: `initWith(.{ .headers = &.{ .{ .name = "Authorization", .value = "Bearer …" } } })` or env `OTLP_HEADERS` / `OTEL_EXPORTER_OTLP_HEADERS` via `AppSettings` + `parseOtlpHeadersCsv`（见 `APP_CONFIG.md` §1.3b / §3.4）。Span kind：`span.setKind(.server\|.client\|.producer\|.consumer\|.internal)`（默认 internal）；`AutoInstrumentation` 已按 API/事件语义标注。
- **跨服务传播**：出站 `injectContext(span, &headers)`（W3C `traceparent` + `x-trace-id`/`x-span-id`）；入站 `extractContext` → `startContinued`。header map 拥有注入的切片，收尾 `freePropagatedHeaders`。
- **采样**：`tracer.sample_probability = settings.otlp.sample_ratio`（`OTLP_SAMPLE_RATIO` / `OTEL_TRACES_SAMPLER_ARG`，默认 1.0）。根 span 按概率；子 span / 续跑继承父或远程 flags；`OtlpExporter` 跳过 `sampled=false`（全未采样则不发 HTTP）。
- **Status / resource**：`span.setStatusMessage(alloc, .ERROR, "…")` → OTLP `status.message`；`OTLP_DEPLOYMENT_ENV` → `deployment.environment`；`OTLP_SERVICE_VERSION` → `service.version`。
- **Panic attribution**: Export `pub const panic = zmodu.panicHook;` in your root `main.zig` to print the active `METHOD /path` to stderr when a panic occurs.
