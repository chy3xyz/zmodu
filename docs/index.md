---
layout: home
title: zmodu documentation

hero:
  name: zmodu
  text: Modular monoliths and fail-closed AI for Zig 0.17.1
  tagline: Compile-time architecture, bounded workers, and an AI delivery loop that earns each permission before it executes — in one native binary.
  actions:
    - theme: brand
      text: Quick start
      link: ./guide/QUICK-START
    - theme: alt
      text: FDE Playbook
      link: ./ai/FDE_PLAYBOOK

features:
  - title: Compile-time routing
    details: One route table per module. Auth, permissions and OpenAPI metadata sit next to the handler, and duplicate paths fail before the server starts.
    link: ./reference/ROUTE_TABLE
    linkText: Route table
  - title: Module boundaries
    details: Dependencies, public files, and declared subdomains are checked before traffic. doctor and harden fail the app gate.
    link: /docs/guide/MODULITH
    linkText: Modules
  - title: Bounded runtime
    details: A worker owns its state, a mailbox owns the handoff, and a full queue returns error.Full instead of growing.
    link: ./reference/RUNTIME
    linkText: Runtime
  - title: Deterministic replay
    details: A controlled clock, random source and event sequence make the same input produce the same order and output.
    link: ./reference/RUNTIME
    linkText: Replay
  - title: Built-in observability
    details: Structured logs, Prometheus metrics and OTLP tracing are part of the framework, not an add-on.
    link: ./reference/OBSERVABILITY
    linkText: Observability
  - title: Data and storage
    details: Selective SQLx drivers, repositories and migrations, Redis, and the optional zent ORM stay inside the same module graph.
    link: ./guide/SQLX_DRIVERS
    linkText: SQLx drivers
  - title: Fail-closed AI delivery
    details: Default-deny Guard, Shadow/dry-run, staged approvals, tenant-scoped EntitySpec tools, SSRF-guarded connectors, redaction, TraceLog replay and offline EvalSuite sign-off.
    link: ./ai/README
    linkText: AI & FDE
---

# Start

- [FAQ](./FAQ.md) — Zig version, TLS, sessions, and what is stable before 1.0.
- [Quick start](./guide/QUICK-START.md) — install and run the first route.
- [FDE Playbook](./ai/FDE_PLAYBOOK.md) — customer SQL → Shadow → offline evaluation → audited handoff.
- [Positioning](./POSITIONING.md) — canonical category, short descriptions and proof points.
- [Modules](./guide/MODULITH.md) — write a module, public files, and subdomains.
- [CLI](./guide/ZMODU_CLI_INTEGRATION.md) — scaffold, `doctor`, `harden`, and `ci`.
- [Runtime](./reference/RUNTIME.md) — workers, mailboxes, scheduler and replay.
- [API](./reference/API.md) — the public surface.
- [Upgrading](./reference/UPGRADING.md) — breaking changes and migrations.
