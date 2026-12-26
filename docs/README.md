# zmodu Documentation

zmodu is an MIT-licensed Zig 0.17.1 backend framework for modular monoliths with a fail-closed AI delivery kit. It checks module dependencies and HTTP routes before serving traffic, offers an optional worker runtime whose mailboxes are bounded, and ships `zmodu.ai` for governed agent actions with Shadow runs, offline evals, replayable traces and SSRF-guarded connectors.

- Website: https://chy3xyz.github.io/zmodu/
- Repository: https://github.com/chy3xyz/zmodu
- FAQ: [FAQ.md](./FAQ.md)
- Agent map: [llms.txt](../llms.txt)
- Releases: https://github.com/chy3xyz/zmodu/releases — tags are the package pin and can be newer than the latest GitHub Release

## Start here

| Page | What it covers |
|------|----------------|
| [FAQ](./FAQ.md) | Zig version, TLS, sessions, sqlx versus zent, what is stable |
| [Quick start](./guide/QUICK-START.md) | Install, create an app, run the first route |
| [Modules](./guide/MODULITH.md) | Module contract, lifecycle, dependency rules |
| [Routing](./reference/ROUTE_TABLE.md) | Compile-time routes, metadata, auth wiring |
| [Runtime](./reference/RUNTIME.md) | Workers, mailboxes, scheduler, timers, replay |
| [Data](./guide/SQLX_DRIVERS.md) | SQLx drivers, repositories, migrations |
| [Observability](./reference/OBSERVABILITY.md) | Logs, metrics, tracing, health checks |
| [Deployment](./guide/BEST_PRACTICES.md) | Production defaults and operating notes |
| [CLI](./guide/ZMODU_CLI_INTEGRATION.md) | `zmodu` generator, `doctor`, `harden`, and `ci` |
| [AI & FDE](./ai/README.md) | Guard, Shadow, EvalSuite, replay, policy, connector and the FDE delivery loop |
| [Positioning](./POSITIONING.md) | Category, canonical short descriptions and proof points |
| [Upgrading](./reference/UPGRADING.md) | Breaking changes and migration steps |

## Guides

Task-oriented pages live in [`guide/`](./guide/):

- [Quick start](./guide/QUICK-START.md)
- [Modulith](./guide/MODULITH.md)
- [Module layers](./guide/MODULE_LAYERS.md)
- [Events and DI](./guide/EVENTS_DI.md)
- [Logging](./guide/LOGGING.md)
- [Workflow](./guide/WORKFLOW.md)
- [SQLx drivers](./guide/SQLX_DRIVERS.md)
- [Best practices](./guide/BEST_PRACTICES.md)
- [Cluster quick start](./guide/CLUSTER-QUICKSTART.md)
- [CLI integration](./guide/ZMODU_CLI_INTEGRATION.md)
- [Tenant shop example](./guide/MODULITH_TENANT_SHOP.md)
- [AI methodology](./guide/AI_METHODOLOGY.md)

## Reference

Contracts and internals live in `reference/`:

- [Architecture](./reference/ARCHITECTURE.md)
- [API](./reference/API.md)
- [Route table](./reference/ROUTE_TABLE.md)
- [Runtime](./reference/RUNTIME.md)
- [Concurrency](./reference/CONCURRENCY.md)
- [Compile-time budget](./reference/COMPTIME.md)
- [Observability](./reference/OBSERVABILITY.md)
- [Distributed](./reference/DISTRIBUTED.md)
- [Agent runtime](./reference/AGENT_RUNTIME.md)
- [Web4](./reference/WEB4.md)
- [AI boundary](./reference/AI_BOUNDARY.md)
- [API freeze](./reference/API_FREEZE.md)
- [Zent ORM](./reference/ZENT.md)
- [Upgrading](./reference/UPGRADING.md)
- [Life spec](./reference/LIFE.md)
- [Reading numbers](./reference/READING_NUMBERS.md)
- [Reproducing evidence](./reference/REPRODUCING.md)

## AI

Coding agents start at [`llms.txt`](../llms.txt), [`AGENTS.md`](../AGENTS.md), and [`.agents/skills/zmodu/SKILL.md`](../.agents/skills/zmodu/SKILL.md). The pages below are product AI modules, not the coding-agent guide.

- [AI & FDE overview](./ai/README.md) — L1 runtime core, L2 delivery kit, L3 domain packs; eval, replay, policy, redaction and connector
- [FDE delivery playbook](./ai/FDE_PLAYBOOK.md)
- [AI chat and agent runtime](./ai/AI.md)
- [AI development guide](./ai/AI_DEV_GUIDE.md)
- [Orchestration](./ai/AI_ORCHESTRATION.md)
- [Product skills](./ai/AI_SKILLS.md)
- [LLM policies](./ai/LLM_POLICIES.md)
- [MCP](./ai/MCP.md)

## Other

- `archive/` — historical snapshots; not published.
