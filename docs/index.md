---
layout: home
title: zmodu documentation

hero:
  name: zmodu
  text: Modular monoliths for Zig 0.17.1
  tagline: One binary for HTTP modules, auth, and SQL. Workers stay optional, and a full mailbox returns an error instead of growing.
  actions:
    - theme: brand
      text: Quick start
      link: ./guide/QUICK-START
    - theme: alt
      text: Runtime
      link: ./reference/RUNTIME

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
  - title: Data and AI
    details: SQLx, Redis, Kafka and the zent ORM stay at the application layer. Agents, RAG and approvals compose as modules.
    link: ./ai/AI
    linkText: AI
---

# Start

- [FAQ](./FAQ.md) — Zig version, TLS, sessions, and what is stable before 1.0.
- [Quick start](./guide/QUICK-START.md) — install and run the first route.
- [Modules](./guide/MODULITH.md) — write a module, public files, and subdomains.
- [CLI](./guide/ZMODU_CLI_INTEGRATION.md) — scaffold, `doctor`, `harden`, and `ci`.
- [Runtime](./reference/RUNTIME.md) — workers, mailboxes, scheduler and replay.
- [API](./reference/API.md) — the public surface.
- [Upgrading](./reference/UPGRADING.md) — breaking changes and migrations.
