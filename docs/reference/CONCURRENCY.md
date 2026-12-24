# Concurrency & Determinism Contract

zmodu provides two concurrency models designed for different state-ownership patterns:
1. **Single-owner `Worker` + `Mailbox`**: A dedicated or pooled worker owns its state exclusively and processes messages sequentially.
2. **Fiber fan-out (`std.Io.Group`)**: Multiple concurrent I/O tasks run within a single request without shared mutable state.

## 1. Model Selection Table

| Problem Shape | Use | Do Not Use | Key Constraint |
|---------------|-----|------------|----------------|
| Mutable state updated by sequential messages (order book, session state, counters) | `Worker` + `Mailbox(T, capacity)` | Shared struct guarded by `std.Io.Mutex` | Single owner; full mailbox returns `error.Full` for explicit backpressure |
| Fan out multiple independent I/O calls within one request and join results | `std.Io.Group` (fibers) | Spawning a `Worker` per request | Each task uses its own allocator/context; cancellation is cooperative |
| Blocking system calls, large file I/O, or synchronous C libraries | `.execution_class = .blocking` worker | Running blocking calls on the CPU worker pool or HTTP fiber | Isolates blocking waits on the dedicated blocking pool (`withBlockingThreads`) |
| Delayed or periodic work | `TimerWheel` / `PrecisionTimer` / `cron.Scheduler` | `sleep` loops inside worker handlers | `TimerWheel` delivers messages into the worker's mailbox |
| Lock-free 1-to-N hot-path broadcast | `runtime.HotBus(E, N)` | Shared mutable subscriber array with locks | Call `freeze()` at startup before the first `publish` |
| Cross-process event broadcast | `DistributedEventBus` / Raft | Ad-hoc raw TCP sockets | Configure `own_key`/`peer_keys` or `cluster_secret` |
| Parallel AI tool execution in a single turn | `Tool.parallel_safe = true` + `AgentSpec.io` | Unsynchronized shared DB connection in parallel tools | All tools in the turn must declare `parallel_safe`; results allocate from `ctx.allocator` |
| High-concurrency HTTP/1.1 keep-alive (`c >= 50`–10k) | `Server.Config.io_mode = .reactor` (`kqueue`/`epoll` shards) + optional `reactor_worker_threads` | Enlarging `std.Io.Threaded.async_limit` (ignored by `Group.concurrent`, still 1 OS thread/conn) | Set `reactor_worker_threads = 0` for non-blocking/in-memory handlers; set `> 0` + `reactor_worker_queue_cap` for synchronous DB/RPC handlers |

## 2. Determinism Boundaries

The runtime replay subsystem (`runtime/recorder.zig` + `replay_driver.zig`) guarantees deterministic ordering **inside the execution plane**:

| Dimension | Deterministic? | Mechanism |
|-----------|----------------|-----------|
| Message delivery order | Yes | `Sequencer` assigns monotonic sequence numbers; `DeliveryLog` records per-track order |
| Timer arm / cancel order | Yes | Single-writer `TimerWheel` and FIFO command queue |
| Ready-ring scheduling order | Yes | Deterministic ring and batching rules in `Scheduler` |
| Clock readings | Yes (with manual clock) | Injectable `runtime/clock.zig` (`Clock.manual` in tests/replay) |
| External HTTP / DB / filesystem I/O | No | Network and disk I/O outside `DeliveryLog` are not captured automatically |
| Shared-memory mutation bypassing `Mailbox` | No | Governed by OS thread scheduling |

To include external I/O in deterministic replay (as shown in `examples/quant-replay`), record normalized domain events at the application boundary and feed the recorded `ZDL1` segment log back through `ReplayFromLog`.

## 3. Cooperative Cancellation

- `AgentHandle.requestCancel` and `Budget` check cancellation between steps; in-flight HTTP or LLM calls rely on their socket timeout.
- `Tool.timeout_ms` checks elapsed time on return; long-running custom tools should poll `try ctx.checkDeadline()` inside loops.
- `std.Io` cancellation takes effect only at suspension points.

## 4. HTTP Connection Scheduling (`.threaded` vs `.reactor`)

By default (`Server.Config.io_mode = .threaded`), each accepted socket runs on a `std.Io.Group.concurrent` fiber, which under `std.Io.Threaded` parks one OS thread per blocked keep-alive connection (`async_limit` does not apply). Above ~50–100 concurrent keep-alive connections on a multi-core host, OS thread oversubscription causes tail-latency spikes.

Setting `io_mode = .reactor` (or `HTTP_IO_MODE=reactor`) enables `src/http/Reactor.zig` (`kqueue` on macOS/BSD, `epoll` on Linux):

- **Sharded event loops (`reactor_shards`, default `min(max(cpu_count, 1), 8)`)**: non-blocking HTTP/1.1 parsing, keep-alive, pipelining, timeout sweeps (`idle_timeout_ms`, `header_timeout_ms`, `body_timeout_ms`, `response_write_timeout_ms`), and partial-write backpressure (`EVFILT.WRITE` / `EPOLLOUT`).
- **Inline mode (`reactor_worker_threads = 0`)**: handlers run directly on the owning shard thread (zero thread hops, lowest p99 for in-memory / non-blocking endpoints).
- **Worker pool mode (`reactor_worker_threads > 0`)**: offloads synchronous DB (`sqlx` / `zent`) or outbound RPC handlers onto a fixed-size pool so slow I/O never stalls other keep-alive sockets on the shard. Set `reactor_worker_queue_cap > 0` to shed overload with `503 Service Unavailable`.
- **Protocol escape hatch**: HTTP/2 prior-knowledge, `h2c` upgrade, WebSocket upgrade, and SSE (`Accept: text/event-stream`) are detached and handed off seamlessly to `connFiber` with prefetched bytes intact.
- **Metrics (`productionProfile`)**: `http_reactor_connections_active`, `http_reactor_handoffs_total`, `http_reactor_worker_queue_depth`, `http_reactor_worker_rejected_total`.

