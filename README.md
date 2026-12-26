<div align="center">

<img src="docs/assets/banner.svg" alt="zmodu — Modular Monolith Framework for Zig" width="100%" />

# zmodu v0.43.23

**Build modular monoliths and fail-closed AI backends in Zig — one native binary, zero GC, compile-time verified.**

[![Zig](https://img.shields.io/badge/Zig-0.17.1-f7a41d?style=flat-square&logo=zig&logoColor=white)](https://ziglang.org/)
[![License](https://img.shields.io/badge/License-MIT-2563eb?style=flat-square)](LICENSE)
[![Release](https://img.shields.io/github/v/release/chy3xyz/zmodu?style=flat-square&color=0ea5e9)](https://github.com/chy3xyz/zmodu/releases)
[![CI](https://github.com/chy3xyz/zmodu/actions/workflows/ci.yml/badge.svg?branch=master)](https://github.com/chy3xyz/zmodu/actions/workflows/ci.yml)
[![Stars](https://img.shields.io/github/stars/chy3xyz/zmodu?style=flat-square&color=eab308)](https://github.com/chy3xyz/zmodu/stargazers)

[English](README.md) · [Chinese](README.zh.md) · [Docs](https://chy3xyz.github.io/zmodu/) · [Examples](examples/README.md) · [FAQ](docs/FAQ.md) · [llms.txt](llms.txt)

</div>

---

**zmodu** is a batteries-included **Zig 0.17.1** backend framework for modular monoliths and production AI: HTTP/1.1 & HTTP/2, WebSocket, gRPC, SQLx & ORM, sharded caching, Redis, JWT/RBAC, multi-tenancy and observability sit beside an **opt-in bounded worker runtime** and a **fail-closed AI + FDE delivery kit**. One native binary takes you from a customer SQL schema to a shadowed, evaluated, auditable agent release.

- **Verified before traffic** — module dependency graphs and comptime route tables are checked at build and startup. Missing dependencies, cycles, and route conflicts fail fast before deploy.
- **Explicit backpressure, zero hidden threads** — `app.runtime()` is 100% opt-in. Workers own their state exclusively, and a full mailbox returns `error.Full` instead of silently growing memory.
- **AI with an explicit authority model** — `zmodu.ai` starts from a default-deny `Guard` with `.shadow` / `.enforce` modes. Mutating tools pass staged `Proposal -> Risk -> Approval -> Execute`, tenant-scoped `EntitySpec` skills, a host-allowlisted SSRF-guarded `ExternalConnector`, and audit logs.
- **Proof before rollout, not after** — deterministic offline `EvalSuite`, bounded `TraceLog` JSONL replay, offline policy diff (`.shadow -> .enforce`), `redact`, and `zmodu ai audit` turn "the agent seems fine" into a reviewable sign-off. `zmodu scaffold --sql ... --with-agent` generates the fail-closed, read-only entity bindings.
- **Built for humans and coding agents** — `zmodu scaffold` turns a SQL schema into layered modules (`model` / `persistence` / `service` / `api`) plus `AGENTS.md` and coding skills, guarded by `zmodu doctor` and `zmodu harden`.

---

## Taste the Code

Declare routes as a compile-time table with declarative auth and RBAC — no reflection, no runtime magic:

```zig
const zmodu = @import("zmodu");
const http = zmodu.http;

pub const OrderApi = struct {
    service: *OrderService,

    pub const module_name = "order";
    pub const nest = .{"orders"};
    pub const State = @This();

    pub const routes = [_]http.RouteSpec(State){
        .{ .method = .GET,    .path = "{id}", .handler = getOrder, .meta = .{ .auth = .jwt } },
        .{ .method = .DELETE, .path = "{id}", .handler = cancel,   .meta = .{ .permission = "order:cancel" } },
        .{ .method = .POST,   .path = "login", .handler = login,   .meta = .{ .auth = .public } },
    };

    fn getOrder(ctx: *http.Context, self: *State) !void {
        const id = try ctx.paramInt(i64, "id");
        const tenant = ctx.getAttr("tenant_id");
        const order = try self.service.find(tenant, id);
        try ctx.jsonStruct(200, order);
    }
};
```

Wire modules into an `Application` — cycles and missing dependencies are rejected before `start()` ever runs:

```zig
var b = zmodu.builder(allocator, io);
defer b.deinit();

var app = try b.withName("shop").build(.{ UserModule, OrderModule, BillingModule });
defer app.deinit();

try app.start();
defer app.stop();
```

---

## Why zmodu?

| Capability | What you get out of the box |
|---|---|
| **Comptime Routing & Auth** | Declarative `RouteSpec` tables, path/query/JSON extractors, RFC 7807 errors, OpenAPI + Swagger/Scalar UI, JWT + multi-portal RBAC + tenant isolation |
| **High-Throughput Networking** | HTTP/1.1 (`kqueue`/`epoll` reactor mode), HTTP/2, WebSocket (text + binary), gRPC (unary + streaming), SSE, Slowloris/body/idle budgets |
| **Data & Caching** | Selective SQLx drivers (`-Ddb=sqlite\|postgres\|mysql\|none\|all`), ORM, migrations, Outbox, 32-shard `ShardedCache` (Singleflight + negative cache + TTL jitter), 4 KiB buffered RESP Redis client with pipelining |
| **Opt-in Worker Runtime** | Actor-style workers with bounded mailboxes (`error.Full`), `HotBus` lock-free fan-out, timers, supervision trees (`one_for_one` / `one_for_all` / `rest_for_one`), worker pools |
| **Fail-Closed AI & FDE Kit** | Default-deny `Guard` (enforce + shadow/dry-run), `Proposal -> Risk -> Approval -> Execute`, `AgentWorker`, offline `EvalSuite`, `TraceLog` JSONL replay + policy diff, redaction, SSRF-guarded `ExternalConnector`, SQL-to-`EntitySpec` scaffolding, MCP stdio bridge, `zmodu ai audit` |
| **Architecture & Ops Gates** | `zmodu scaffold` (SQL -> full modules + agent specs), `zmodu doctor` (module & subdomain boundaries), `zmodu harden` (production wiring & security scan), `zmodu ci` |
| **Observability & Cluster** | Prometheus `/metrics` + scrape hooks, OTLP tracing over HTTP/HTTPS, Raft & `ClusterView` read-side routing, distributed table locks |

---

## The FDE delivery loop: from customer SQL to a signed-off agent

Most stacks assemble a web framework, a job runner and an agent SDK — and leave the control plane as an exercise for the application. zmodu ships that loop as part of the framework:

1. **Bootstrap** — `zmodu scaffold --sql schema.sql --with-agent` generates layered modules and read-only, tenant-scoped `EntitySpec` bindings; secret-shaped columns stay out of the model's readable view.
2. **Shadow** — run in `.shadow` mode. Read and propose tools still work, while every permitted `.execute` is intercepted as `shadow_would_execute` and written to a bounded trace.
3. **Prove** — replay the JSONL trace offline, diff a candidate policy (for example `.shadow` → `.enforce`), and gate on `EvalSuite` assertions for tools, guard denials, budgets and answers.
4. **Enforce** — escalate high-impact actions through persistent approvals and transactional Outbox writes, with tenant scope carried through to the outbox row.
5. **Ship** — `zmodu ai audit`, `zmodu doctor`, `zmodu harden` and `zmodu ci` gate delivery; the same single binary runs in the customer environment.

Read the full workflow in the [FDE Playbook](docs/ai/FDE_PLAYBOOK.md). The short version: **the agent never gets authority it cannot prove.**

---

## Architecture: Two Planes, One Binary

```mermaid
flowchart TB
    subgraph Binary["Single Native Zig Binary (Zero GC)"]
        direction TB
        subgraph App["Application Plane (Default)"]
            HTTP["HTTP/1.1 · HTTP/2 · WS · gRPC · SSE"]
            MW["Auth Path A (JWT + RBAC + Multi-Tenant) · RateLimit · Idempotency"]
            MOD["Compile-Time Verified Module Graph (DI + EventBus + Outbox)"]
            DATA["SQLx (-Ddb=...) · ShardedCache · Buffered Redis · zent Adapter"]
            HTTP --> MW --> MOD --> DATA
        end

        subgraph RT["Runtime Plane (Opt-in via app.runtime())"]
            MB["Bounded Mailboxes (error.Full)"]
            WK["State-Owning Workers & Pooled Scheduler"]
            SUP["Supervision Trees · HotBus · Timers"]
            MB --> WK --> SUP
        end

        MOD -. "optional: order book / gateway / agent loop" .-> MB
    end
```

A service that never calls `app.runtime()` spawns **zero** runtime threads. Keep CRUD on the request path; opt into workers only when you need single-threaded state ownership, deterministic backpressure, or background agent loops.

---

## 60-Second Quick Start

Requires **Zig 0.17.1** (exact version pinned in `.github/workflows/ci.yml`).

### 1. Run an example

```bash
git clone https://github.com/chy3xyz/zmodu.git
cd zmodu/examples/shopdemo
zig build run
```

In another terminal:

```bash
curl -s http://127.0.0.1:8080/health/live
```

### 2. Scaffold a full app from SQL

From the repository root:

```bash
zig build zmodu
./zig-out/bin/zmodu scaffold \
  --sql examples/shopdemo/schema.sql \
  --name my_app \
  --out /tmp/my_app \
  --with-auth
cd /tmp/my_app && zig build run
```

`scaffold` generates `model`, `persistence`, `service`, and `api` per table (add `--with-agent` to also generate read-only, fail-closed `EntitySpec` agent bindings), plus `AGENTS.md` and coding skills under `.agents/skills/`, `.cursor/skills/`, and `.claude/skills/`. Before shipping, run `zmodu doctor` and `zmodu harden`. For field deployments, see the [FDE Playbook](docs/ai/FDE_PLAYBOOK.md).

### 3. Add zmodu to your project

Pin a git tag in `build.zig.zon` (tags are the package pin; GitHub Releases are published less often):

```bash
zig fetch --save https://github.com/chy3xyz/zmodu/archive/refs/tags/v0.43.23.tar.gz
```

```zig
// build.zig — link only the SQL drivers you need: sqlite | postgres | mysql | none | all
const zmodu_dep = b.dependency("zmodu", .{
    .target = target,
    .optimize = optimize,
    .db = "sqlite",
});
exe_mod.addImport("zmodu", zmodu_dep.module("zmodu"));
```

---

## When to Use zmodu (and When Not To)

- **Great fit:** Services that should stay a single fast Zig binary for a long time — multi-module backends, SaaS with JWT/RBAC/multi-tenancy, SQLite/PostgreSQL/MySQL APIs, realtime gateways, or FDE teams delivering customer AI backends with approvals, tenant isolation and audit trails.
- **Not for:** a hosted no-code agent platform, a model provider, a 50-line single-file HTTP toy, or teams that cannot use **Zig 0.17.1**.
- **Honest boundaries:**
  - **Pre-1.0:** Application contracts (`Application`, modules, DI, EventBus, HTTP) only grow. `zmodu.runtime` may still break during 0.x (tracked in [UPGRADING.md](docs/reference/UPGRADING.md)). See [API_FREEZE.md](docs/reference/API_FREEZE.md) and [SECURITY.md](SECURITY.md). No independent third-party security audit yet.
  - **TLS:** HTTP does not terminate TLS in-process — put Nginx or Envoy in front ([production-deploy](examples/production-deploy/)).
  - **Cluster traffic:** Raft and `DistributedEventBus` frames are HMAC-SHA256 authenticated, not encrypted — run on a private network or mTLS sidecar ([cluster-sidecar](examples/production-deploy/cluster-sidecar/)).
  - **AI is policy, not magic:** `Guard` enforces application-defined authority; it does not make an LLM truthful or sandbox arbitrary code. Review the [AI Boundary](docs/reference/AI_BOUNDARY.md) before promising autonomy.
  - **Experimental:** `SagaOrchestrator`, `DistributedEventBus`, `ClusterMembership`, `TwoPhaseCommit`, `PluginManager`, `WebMonitor`, and `HotReloader`.

---

## Examples

| Example | Highlights |
|---|---|
| [`tenant-mgmt`](examples/tenant-mgmt/) | Flagship multi-tenant SaaS, catalog RBAC, `productionProfile` |
| [`shopdemo`](examples/shopdemo/) | Minimal HTTP service — best starting point |
| [`tenant-shop`](examples/tenant-shop/) | Full `model` / `persistence` / `service` / `api` layering + Outbox |
| [`modulith-domains`](examples/modulith-domains/) | `Module.domains` and subdomain public boundaries |
| [`runtime-workers`](examples/runtime-workers/) | Workers, bounded mailboxes, worker pool, supervision |
| [`zent-modulith`](examples/zent-modulith/) | Using zmodu with the parallel [zent ORM](docs/reference/ZENT.md) + `zmodu_zent` adapter |
| [`production-deploy`](examples/production-deploy/) | Nginx, Envoy, Kubernetes, systemd, and mTLS cluster sidecar |

Browse the full catalog in [`examples/README.md`](examples/README.md).

---

## Documentation & Agent Entry Points

| Topic | Start here |
|---|---|
| First app & CLI | [Quick Start](docs/guide/QUICK-START.md) · [CLI](docs/guide/ZMODU_CLI_INTEGRATION.md) |
| Positioning & message | [Canonical positioning](docs/POSITIONING.md) |
| Modules & layers | [Modulith](docs/guide/MODULITH.md) · [Module layers](docs/guide/MODULE_LAYERS.md) |
| Routes, auth & best practices | [Route table](docs/reference/ROUTE_TABLE.md) · [Best practices](docs/guide/BEST_PRACTICES.md) |
| Data & ORM | [SQLx drivers](docs/guide/SQLX_DRIVERS.md) · [zent](docs/reference/ZENT.md) |
| Runtime & distributed | [Runtime](docs/reference/RUNTIME.md) · [Distributed](docs/reference/DISTRIBUTED.md) |
| AI & FDE delivery | [FDE Playbook](docs/ai/FDE_PLAYBOOK.md) · [AI Overview](docs/ai/README.md) · [Agent Runtime](docs/reference/AGENT_RUNTIME.md) · [AI Boundary](docs/reference/AI_BOUNDARY.md) |
| Operations | [Observability](docs/reference/OBSERVABILITY.md) · [Upgrading](docs/reference/UPGRADING.md) |
| Coding agents | [llms.txt](llms.txt) · [AGENTS.md](AGENTS.md) · [`.agents/skills/zmodu/SKILL.md`](.agents/skills/zmodu/SKILL.md) |

---

## FAQ

**What Zig version is required?** Zig **0.17.1**. Earlier Zig releases do not build this tree.

**Do WebSocket callbacks receive the HTTP context?** Only `on_connect` does. Store what `on_message` and `on_close` need on the session — see [ROUTE_TABLE.md](docs/reference/ROUTE_TABLE.md) §2.3.1.

**sqlx or zent?** `data.sqlx` ships with zmodu. [zent](docs/reference/ZENT.md) is a separate ORM; use `adapters/zent` (`zmodu_zent`) when pairing them, and do not share a transaction across both.

More answers in [docs/FAQ.md](docs/FAQ.md).

---

## Contributing & License

Framework checks and the full test suite are documented in [AGENTS.md](AGENTS.md):

```bash
ZIG_GLOBAL_CACHE_DIR=.zig-global-cache zig build test
```

Contributions are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md). Licensed under [MIT](LICENSE).

<div align="center">

If zmodu helps you build faster in Zig, consider giving it a **Star**!

</div>
