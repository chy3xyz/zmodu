# Modulith Architecture & Concurrency Guide

Applies to: zmodu v0.35+ · Zig 0.17

This guide explains how to structure a zmodu application as a **modulith** (a single deployable binary with strict internal module boundaries) and scale it for high-concurrency workloads.

> This document covers the **application plane** (modules, fibers, connection pools, caching, and messaging). For stateful workers, bounded mailboxes, lock-free queues, and deterministic replay, see the [Runtime Reference](../reference/RUNTIME.md).

## 1. Core Principles

1. **Define module boundaries on day one**: Declare explicit dependencies in `Module.info.dependencies`. The compiler rejects circular or missing dependencies during `ApplicationBuilder.build`.
2. **Call services in-process for strong consistency**: Use `persistence.Tx` helpers across modules when operations must share a single database transaction.
3. **Publish events for cross-domain side effects**: Use `app.eventBus(T)` for in-process notifications and the transactional outbox (`zmodu.outbox.*`) for reliable asynchronous delivery.
4. **Scale horizontally before splitting services**: Run stateless application instances behind a load balancer with shared database pools, Redis, and Kafka/RobustMQ. Extract a module into a separate process only when independent scaling or deployment is required.

```text
+---------------------------------------------------------+
|                 Application (Single Process)            |
|  +--------+   +---------+   +--------+   +---------+    |
|  |  user  |   | product |   | order  |   | payment |    |
|  +---+----+   +----+----+   +---+----+   +----+----+    |
|      +-------------+--- EventBus -------------+         |
|  DB Pool · Redis · RobustMQ · JWT / RateLimit / Breaker |
+---------------------------------------------------------+
```

## 2. Module Boundaries and Layout

### 2.1 Standard Five-File Module Structure

Each domain module under `src/modules/<domain>/` uses a flat five-file layout (with an optional `root.zig` barrel):

```text
src/modules/<domain>/
├── model.zig         # Data structs, table names, and pure domain helpers
├── persistence.zig   # Parameterized SQL queries (`?` placeholders) and `pub const Tx`
├── service.zig       # Business validation, transactions, and event publishing
├── api.zig           # Declarative `pub const routes` and HTTP handlers
├── module.zig        # `pub const info`, `init` / `initWith`, and `deinit`
└── root.zig          # Barrel exports
```

| Layer | Responsibility | Disallowed |
|-------|----------------|------------|
| `api` | Parse inputs, read auth attributes, serialize JSON responses | Business branching, transaction orchestration, raw SQL |
| `service` | Validate inputs, open transactions, call `Tx` helpers, publish events | Direct access to `http.Context` |
| `persistence` | Parameterized SQL queries, `pub const Tx` unit-of-work helpers | Business branching, reading wall/monotonic clocks |
| `module` | Module metadata, dependency list, lifecycle hooks | Business logic |
| `model` | Row structs, `sql_table_name`, enum conversions | SQL queries, I/O |

### 2.2 Module Contract

```zig
pub const info = zmodu.api.Module{
    .name = "order",
    .description = "Order management",
    .dependencies = &.{ "user", "product" }, // Module names, not file paths
};

pub fn init() !void {}
pub fn deinit() void {}
```

### 2.3 Cross-Module Communication Rules

| Scenario | Mechanism | Reference |
|----------|-----------|-----------|
| Atomic multi-table write | Orchestrating `service` + sibling `persistence.Tx` | [MODULE_LAYERS.md](./MODULE_LAYERS.md) |
| Cross-domain side effect | `app.eventBus(T)` or transactional outbox | [EVENTS_DI.md](./EVENTS_DI.md) |
| Cross-instance messaging | Kafka / RobustMQ (`zmodu.KafkaProducer`) | [DISTRIBUTED.md](../reference/DISTRIBUTED.md) |

Cross-module imports may land only on the other module's public surface. The default surface is `service.zig`, `api.zig`, `model.zig`, and `events.zig`; `Module.public` adds files to that default surface (`public_mode = .extend`), and `.public_mode = .replace` makes a non-empty `Module.public` the whole surface. `root.zig` is the barrel `main` and tests use to construct a module; another module must not import it, because the barrel may re-export `persistence.zig`. A public file must not re-export a private file as a whole module, including through a local alias (`const persistence = @import("persistence.zig"); pub const store = persistence;`). Re-exporting one declaration is allowed (`pub const Tx = persistence.Tx`). A module-level public file may re-export a file already listed in a subdomain's `public` (or named interface) without also repeating it in `Module.public`. `persistence.zig`, `root.zig`, and `module.zig` stay inside the module, even when `Module.public` or a subdomain `public` list names them. `public-decl-missing` / `public-decl-duplicate` report a public list entry that does not exist or is repeated. Inside one module, only `service.zig`, `service_*.zig`, `persistence.zig`, `module.zig`, `root.zig`, `test.zig`, `tests.zig`, `test_*.zig`, `tests_*.zig`, and `*_test.zig` may import `persistence.zig`; every other file goes through the service layer. `@import` and `@embedFile` may put spaces, a newline, or a comment between the name, `(`, and the path. Both are subject to the same public-surface, dependency, and layer checks for `.zig` targets, and the source scan skips comments and string literals (`//`, nested `/* */`, `"..."`, and multiline `\\` strings), so mentioning `@import` in documentation does not produce a finding. A cross-module transaction re-exports `Tx` from `service.zig`, and the orchestrating service imports that file. A private-import `module-private-file` finding lists the target module's actual public surface.

The importing module must list the target in `dependencies`. `zmodu doctor` and `zmodu.modulith.verify` fail on a private file or an undeclared import. `--allow from->to` acknowledges a missing `dependencies` entry. It does not allow a private file. `main`, other `src/*.zig` files, `src/tests/**`, and wiring directories `src/bootstrap/**`, `src/wiring/**`, and `src/composition/**` are composition roots and may construct persistence directly. Replace the default patterns with `Options.composition_roots` globs, or set them from the CLI with `zmodu doctor --composition-root <glob>` or `zmodu verify --composition-root <glob>` (repeatable). A shared directory such as `src/foundation` or `src/business` may import a module only through that module's public surface.

`allowed_dependencies`, when non-empty, is checked by the comptime module graph, startup validation, and `zmodu doctor`.

`is_internal = true` means no other module may list that module in `dependencies`.

### 2.4 Subdomains inside one module

A large module can declare subdomains. The declaration lives on `Module`, next to `dependencies`. A module that leaves `domains` empty is checked exactly as before.

```zig
pub const info = zmodu.api.Module{
    .name = "shop",
    .description = "Shop",
    .domains = &.{
        .{ .name = "catalog", .path = "catalog", .public = &.{ "service.zig", "model.zig", "api.zig" } },
        .{ .name = "trade.order", .path = "trade/order", .public = &.{"service.zig"}, .allowed = &.{"catalog"} },
    },
    .aggregate = &.{"trade"},
};
```

`Application` startup rejects a repeated name or path, an `allowed` entry that names no subdomain in the same module, a subdomain that allows itself, and a non-mutual cycle in the `allowed` graph. Mutual dependencies are allowed: when every edge on a cycle is reciprocal (for example `engine` allows `dataset` and `dataset` allows `engine`), the cycle is treated as one intentional strongly connected component. A non-mutual cycle is still rejected, and both startup and `zmodu doctor` report the cycle path with a merge suggestion (`a -> b -> c -> a; ... merge these subdomains into one`). `allowed_dependencies`, when non-empty, must contain every name in `dependencies`. An `aggregate` path must be relative, unique, and different from every subdomain `path`.

`zmodu doctor` then reads those literals from `module.zig` and walks the module directory. A file in one subdomain may import another subdomain only when `allowed` names it and the imported file is on that subdomain's `public` list or a named interface. The module root, and each directory listed in `aggregate`, are composition layers. A `.zig` file directly inside one of those directories may import any subdomain, and only that subdomain's public files or named interfaces. `module.zig` and `root.zig` at the module root may still reach subdomain internals. A subdomain file must not import a composition file. A `.zig` file under the module that belongs to no declared path and no aggregate directory is `undeclared-domain-dir`. These findings fail `doctor` (exit 1). Acknowledge one edge with `--allow-domain shop/trade.order->shop/catalog`.

Doctor, `zmodu verify`, `zmodu audit`, `zmodu graph`, and `zmodu.modulith.verify(.{ .root = "." })` discover `module.zig` under `src/modules` and `src/apps`, including nested module directories. A subdomain may list schema names in `owns`. The same name on two subdomains is `schema-owner-conflict`. When any subdomain declares `owns`, table declarations under that path must be in the owner's list. The scan reads actual declarations (`pub const sql_table_name: ... = "table"` and zent `Schema("Name", ...)` calls) outside comments and string literals; aliases (`pub const table_name = sql_table_name`), member access (`T.sql_table_name`), and dynamically concatenated SQL are ignored, so they no longer trigger `schema-unowned`.

A declaration example lives in [`examples/modulith-domains`](../../examples/modulith-domains/). Tests can call `ModulithTest.verifyProject(allocator, ".")`.

`allowed` may name a subdomain or a named interface (`"catalog.api"`). An interface lists the files that edge may import. Interface names must be non-empty and unique across the module (and must not equal a subdomain name); `interfaces[].files` must be non-empty and must not repeat entries. `public`, `domains[].public`, and `interfaces[].files` are existence declarations: `verify` / `doctor` report `public-decl-missing` (or `public-decl-duplicate`) when an entry does not exist or is repeated, and `interface-decl-invalid` / `interface-duplicate` for invalid interface declarations. Startup validation rejects the same empty/duplicate names and interface file lists; file existence is checked by `verify` / `doctor`. `--allow-domain` acknowledges a missing `allowed` entry and still rejects a private file.

When `publishes` or `listens` is non-empty, each `eventBus(T)` type is checked against the `.publish(` or `.subscribe(` calls that follow that `eventBus(` and precede the next one; a publish of one event does not mark every other bus in the same file. Merely acquiring `eventBus(T)` counts as neither a publish nor a subscribe. The same declarations also cover string-event buses: a literal `publish("event_name", ...)` must be listed in `publishes`, and `subscribe("event_name", ...)` in `listens` (`event-undeclared`, blocking). A declared name with no matching typed or string publish/subscribe call reports the advisory `event-declared-unused`. Custom helpers that wrap an event bus cannot be seen through this text scan; call `publish` / `subscribe` with the literal event name (or list the name explicitly) if you want the gate to cover them.

### 2.5 Designing Subdomain Boundaries

Split by business capability and table ownership, not by technical layer. Keep a module as the flat five-file layout until it grows multiple table groups or change cadences.

| Situation | Practice |
|-----------|----------|
| One table group that always changes together | Keep a flat module; leave `domains` empty |
| Multiple business areas inside one module, each owning tables | Declare `domains` with `owns`; each table has one owner |
| A grouping folder such as `trade/` that only wires child subdomains | List it in `aggregate`; declare `trade.order`, `trade.cart`, etc. as subdomains |
| Subdomain A needs a synchronous read from B | List `B` (or a named interface such as `B.api`) in `A.allowed` |
| Side effects after a write (notifications, cache invalidation) | Publish on `eventBus` or transactional outbox; declare `publishes`/`listens` |
| Multi-subdomain write that must share one DB transaction | Orchestrate from a composition-layer service via public surfaces and re-exported `Tx` |
| Capability reused by several top-level modules | Promote it to a top-level module and list it in `dependencies` |

Keep `public` small (`service.zig`, `api.zig`, `model.zig`); leave `persistence.zig` private. Unlike Spring Modulith nested modules, zmodu subdomains may not import parent composition files (`domain-imports-aggregate`), and composition files may import only subdomain public surfaces — keeping parent `persistence.zig` from leaking through a subdomain.

### 2.6 Baseline Ratchet for Legacy Repositories

A large repository can adopt the boundary gate incrementally. Pass `--baseline <file>` to `zmodu doctor` or `zmodu verify` to acknowledge existing findings while still failing on new ones:

```bash
zmodu doctor --update-baseline          # write current findings to .zmodu/modulith-baseline.txt (or --baseline file)
zmodu doctor --baseline .zmodu/modulith-baseline.txt
zmodu verify --baseline .zmodu/modulith-baseline.txt --fail-on-stale
```

The baseline is a text file with one canonical key per line and `#` comments; keys are sorted and de-duplicated. The format is `kind|module|from_domain|to_domain|file|target` and deliberately excludes line numbers, so unrelated edits do not churn the file. A missing baseline file is treated as an empty baseline.

- `Report.ok()` fails only on blocking findings whose key is not in the baseline (`Options.baseline_gates = false` disables the gate while still loading metadata).
- `Report.newFindings(allocator)` returns the unacknowledged findings; `Report.staleFindings(allocator)` returns baseline keys that no longer match any finding. `Report.renderJson` / `Report.kindCounts` expose counts without requiring a CLI.
- `--fail-on-stale` makes stale entries fail the gate. Without it, the CLI prints them as shrink candidates; remove them or re-run `--update-baseline`.
- `verify --update-baseline` writes the boundary baseline and reports the `modulith_boundary` check as passing.

## 3. High-Concurrency Practices

The HTTP server uses an asynchronous M:N fiber model (kqueue on macOS/BSD, epoll/io_uring on Linux).

### 3.1 Day-One Configuration

1. **Database connection pooling**: Configure `max_open` and `max_idle` on `data.Client` / `ConnPool`. Never open a new database connection per request.
2. **Per-request arena allocation**: Allocate request-scoped data from `ctx.allocator`. Do not store request pointers in long-lived globals.
3. **Non-blocking handlers**: Avoid synchronous blocking calls (`posix.poll`, `posix.read`, or long sleeps) inside HTTP handlers; offload heavy work to the outbox or a `.blocking` runtime worker.
4. **Idempotent writes**: Protect payment, order creation, and inventory mutations with business idempotency keys or `idempotencyMiddleware`.
5. **Connection backpressure**: Configure `http.productionProfile` with `max_connections`, `header_timeout_ms`, and `body_timeout_ms`.

### 3.2 Scaling Stages

| Stage | Architecture | Key Additions |
|-------|--------------|---------------|
| 0–1k DAU | Single-node modulith + SQLite/PostgreSQL | Strict module boundaries, `EventBus` |
| 1k–10k DAU | Vertical scaling | `ConnPool`, Redis cache, rate limiting, circuit breakers |
| 10k–100k+ DAU | Stateless horizontal replicas + LB | Shared Redis rate limiter, transactional outbox + Kafka/RobustMQ, read replicas |
| Service extraction | Split specific module into standalone binary | Only when resource profile or release cadence diverges |

## 4. Application Bootstrap Pattern

Keep `src/main.zig` focused on wiring infrastructure, registering services, and mounting routes:

```zig
const std = @import("std");
const zmodu = @import("zmodu");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var b = zmodu.builder(allocator, io);
    defer b.deinit();
    var app = try b.withName("shop")
        .build(.{ UserModule, ProductModule, OrderModule, PaymentModule });
    defer app.deinit();

    try app.start();
    defer app.stop();
}
```

Both `ApplicationBuilder.build(...)` and `Application.init(...)` run the comptime `ModuleGraph.validateOrFail` gate on their module tuple: a missing, misspelled, duplicate, internal, disallowed, or cyclic dependency is a compile error before `main` runs. `ApplicationBuilder.buildUnchecked(...)` skips the comptime gate when the module set is assembled dynamically; startup validation (`validateModules`) still runs. To invoke the same gate from a test or from an `Application.init` project without constructing an application, use `zmodu.modulith.validateModuleGraph(&.{ ModuleA, ModuleB })` (or `zmodu.ModuleGraph.analyze` / `validateOrFail`).

## 5. Per-Application Module State

Do not store mutable module state in file-scope `pub var` variables, as they persist across multiple `Application` instances in tests or multi-phase runs. Use `initWith` and `ctx.state(T)` to allocate state scoped to the `Application` instance:

```zig
const BookState = struct {
    open_orders: usize = 0,
    pub fn deinit(self: *@This()) void {
        _ = self;
    }
};

pub fn initWith(ctx: *zmodu.core.ModuleContext) !void {
    const st = try ctx.state(BookState);
    st.open_orders = 0;
}
```

- State is keyed by `(module_name, T)`.
- `app.stop()` leaves the state readable for module `deinit` hooks; `app.deinit()` calls `T.deinit` (if declared) in reverse creation order and frees the memory.

## 6. Zig 0.17 Concurrency & Safety Rules

| Area | Rule |
|------|------|
| Mutexes | Use `std.Io.Mutex` with `.lock(io)` / `.unlock(io)` |
| Dynamic arrays | Use `std.ArrayList(T).empty` and pass `allocator` to each method |
| Time | Use `Time.monotonicNowMilliseconds()` for durations/deadlines and `Time.wallClockSeconds(io)` for stored timestamps |
| HTTP headers | Header keys in `Context.headers` are lowercase (e.g., `"authorization"`) |
| SQL | Always use `?` parameter placeholders; never interpolate user input |
| HTTP responses | Use `ctx.json` / `ctx.jsonStruct` / `http.respondErr`; do not use deprecated `sendSuccess` / `sendFail` |

## Related Documentation

- [Domain Layers](./MODULE_LAYERS.md)
- [Events & Dependency Injection](./EVENTS_DI.md)
- [Declarative Routing & Auth](../reference/ROUTE_TABLE.md)
- [Multi-Tenant Store Blueprint](./MODULITH_TENANT_SHOP.md)
