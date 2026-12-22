# zmodu v0.43.19

zmodu is a Zig 0.17 framework for modular monoliths: HTTP APIs, modules, and an optional bounded worker runtime in one library. Routes and module dependencies are checked before the process serves traffic. A worker owns its state, and a full mailbox returns `error.Full` instead of growing.

[![Zig](https://img.shields.io/badge/Zig-0.17.1-orange?style=flat-square)](https://ziglang.org/)
[![License](https://img.shields.io/badge/License-MIT-blue?style=flat-square)](LICENSE)
[![Version](https://img.shields.io/github/v/release/chy3xyz/zmodu?style=flat-square)](https://github.com/chy3xyz/zmodu/releases)
[![CI](https://github.com/chy3xyz/zmodu/actions/workflows/ci.yml/badge.svg?branch=master)](https://github.com/chy3xyz/zmodu/actions/workflows/ci.yml)

[English](README.md) | [Chinese](README.zh.md)

- Docs: https://chy3xyz.github.io/zmodu/
- FAQ: [docs/FAQ.md](docs/FAQ.md)
- For coding agents: [llms.txt](llms.txt) and [AGENTS.md](AGENTS.md)

## When to use zmodu

Use it when the service should stay one Zig binary for a while: several modules, JWT and tenant checks, SQLite or PostgreSQL, metrics, and later a cluster. The module graph is checked at build and startup, so a missing or cyclic dependency fails before deploy.

Skip it when you want a single-file HTTP toy, or when the team is not on Zig 0.17.1. The public application API only grows before 1.0; `zmodu.runtime` may still break during 0.x. There is no independent third-party security audit yet.

## Try it

Requires Zig **0.17.1**, the version pinned in `.github/workflows/ci.yml`.

```bash
git clone https://github.com/chy3xyz/zmodu.git
cd zmodu/examples/shopdemo
zig build run
```

In another terminal:

```bash
curl -s http://127.0.0.1:8080/health/live
```

The flagship multi-tenant app is [`examples/tenant-mgmt`](examples/tenant-mgmt/). The full list is in [`examples/README.md`](examples/README.md).

## Start a project

From a clone of this repository:

```bash
zig build zmodu
./zig-out/bin/zmodu scaffold \
  --sql examples/shopdemo/schema.sql \
  --name my_app \
  --out /tmp/my_app \
  --with-auth
cd /tmp/my_app && zig build run
```

`scaffold` writes `model`, `persistence`, `service`, and `api` per table, plus `AGENTS.md` and coding skills under `.agents/skills/`, `.cursor/skills/`, and `.claude/skills/`. Before shipping, run `zmodu doctor` for module boundaries and `zmodu harden` for production wiring. Details: [CLI](docs/guide/ZMODU_CLI_INTEGRATION.md) and [Quick Start](docs/guide/QUICK-START.md).

To depend on zmodu from your own `build.zig.zon`, pin a git tag. Tags are the package pin; a GitHub Release is published less often, so the release badge can lag the latest tag.

```zig
.dependencies = .{
    .zmodu = .{
        .url = "https://github.com/chy3xyz/zmodu/archive/refs/tags/v0.43.19.tar.gz",
        .hash = "REPLACE_WITH_HASH_FROM_zig_fetch",
    },
},
```

Run `zig fetch --save https://github.com/chy3xyz/zmodu/archive/refs/tags/v0.43.19.tar.gz` and keep the hash it prints. In `build.zig`, link only the SQL drivers you use (`sqlite`, `postgres`, `mysql`, `none`, or `all`):

```zig
const zmodu_dep = b.dependency("zmodu", .{
    .target = target,
    .optimize = optimize,
    .db = "sqlite",
});
exe_mod.addImport("zmodu", zmodu_dep.module("zmodu"));
```

## Two planes

| Plane | What you get | Start here |
|-------|--------------|------------|
| Application (default) | Module graph, lifecycle, DI, HTTP/1.1, HTTP/2, WebSocket, gRPC, SQLx, ORM, migrations, Redis, EventBus, outbox, JWT, RBAC, multi-tenancy, Prometheus, OTLP | [Quick Start](docs/guide/QUICK-START.md) |
| Runtime (opt-in) | Workers, bounded mailboxes, `HotBus`, timers, supervision, delivery-log replay | [Runtime](docs/reference/RUNTIME.md) |

A process that never calls `app.runtime()` starts no runtime threads. Use a worker for an order book, a realtime gateway, or an agent loop. CRUD stays on the request path.

## FAQ

**What Zig version?** 0.17.1. Older Zig releases do not build this tree.

**Is the cluster traffic encrypted?** No. Raft and `DistributedEventBus` frames are HMAC-SHA256 authenticated, not encrypted. Put cluster ports on a private network, or terminate mTLS in a sidecar ([example](examples/production-deploy/cluster-sidecar/)).

**Do WebSocket callbacks receive the HTTP context?** Only `on_connect` does. Store what `on_message` and `on_close` need on the session. See [ROUTE_TABLE.md](docs/reference/ROUTE_TABLE.md) §2.3.1.

**sqlx or zent?** `data.sqlx` ships with zmodu. [zent](docs/reference/ZENT.md) is a separate ORM. Do not share a driver or a transaction between them.

**Where do coding agents start?** [llms.txt](llms.txt), then [AGENTS.md](AGENTS.md). The auto-loaded coding skill is [`.agents/skills/zmodu/SKILL.md`](.agents/skills/zmodu/SKILL.md). If the skill and `AGENTS.md` disagree, follow `AGENTS.md`.

More answers: [docs/FAQ.md](docs/FAQ.md).

## Documentation

| Goal | Read |
|------|------|
| First app | [Quick Start](docs/guide/QUICK-START.md) · [CLI](docs/guide/ZMODU_CLI_INTEGRATION.md) |
| Modules and layers | [Modulith](docs/guide/MODULITH.md) · [Module layers](docs/guide/MODULE_LAYERS.md) |
| Routes and auth | [Route table](docs/reference/ROUTE_TABLE.md) · [Best practices](docs/guide/BEST_PRACTICES.md) |
| App gates | `zmodu doctor` · `zmodu harden` · `zmodu ci` — [CLI](docs/guide/ZMODU_CLI_INTEGRATION.md) |
| Data | [SQLx drivers](docs/guide/SQLX_DRIVERS.md) · [zent](docs/reference/ZENT.md) |
| Runtime and cluster | [Runtime](docs/reference/RUNTIME.md) · [Distributed](docs/reference/DISTRIBUTED.md) |
| Operate | [Observability](docs/reference/OBSERVABILITY.md) · [Upgrading](docs/reference/UPGRADING.md) |
| AI | [AI overview](docs/ai/README.md) · [Agent runtime](docs/reference/AGENT_RUNTIME.md) |

## Boundaries

- **Pre-1.0.** Application contracts (`Application`, modules, DI, EventBus, HTTP) only grow. `runtime.*` may break in 0.x; each break is in [UPGRADING.md](docs/reference/UPGRADING.md). See [API_FREEZE.md](docs/reference/API_FREEZE.md) and [SECURITY.md](SECURITY.md).
- **TLS.** The HTTP server does not terminate TLS itself. Put Nginx or Envoy in front ([production-deploy](examples/production-deploy/)).
- **Experimental.** `SagaOrchestrator`, `DistributedEventBus`, `ClusterMembership`, `TwoPhaseCommit`, `PluginManager`, `WebMonitor`, and `HotReloader` are marked experimental.

## Examples

| Example | Why open it |
|---------|-------------|
| [`tenant-mgmt`](examples/tenant-mgmt/) | Multi-tenant SaaS, catalog RBAC, `productionProfile` |
| [`shopdemo`](examples/shopdemo/) | Smallest app that serves HTTP |
| [`tenant-shop`](examples/tenant-shop/) | `model` / `persistence` / `service` / `api` and outbox |
| [`modulith-domains`](examples/modulith-domains/) | `Module.domains` and subdomain public files |
| [`runtime-workers`](examples/runtime-workers/) | Workers, mailboxes, pool, supervision |
| [`production-deploy`](examples/production-deploy/) | Nginx, Envoy, Kubernetes, systemd |

## Contributors

Framework checks, including the full test suite, are listed in [AGENTS.md](AGENTS.md). Start with `ZIG_GLOBAL_CACHE_DIR=.zig-global-cache zig build test`.

## License

[MIT](LICENSE). Contribution notes: [CONTRIBUTING.md](CONTRIBUTING.md).
