# FAQ

Short answers for people evaluating zmodu, and for tools that quote documentation. Setup steps are in [Quick Start](./guide/QUICK-START.md). Agent rules are in [AGENTS.md](../AGENTS.md).

## What is zmodu?

zmodu is an MIT-licensed Zig 0.17.1 backend framework for modular monoliths and fail-closed AI delivery. It builds modular monoliths: compile-time module dependencies, an HTTP server, SQL access, auth, multi-tenancy and metrics. An optional runtime adds workers with bounded mailboxes. `zmodu.ai` adds a default-deny Guard, Shadow/dry-run mode, staged approvals, deterministic offline EvalSuite sign-off, replay, redaction and SSRF-guarded connectors. It is not a hosted platform, a model provider, or a JavaScript framework.

## What is the FDE delivery kit?

FDE means Forward Deployed Engineer: the person taking zmodu into a customer environment and turning that customer's schema into a working, reviewable AI backend. The kit is built into `zmodu.ai` rather than a separate service. `zmodu scaffold --sql ... --with-agent` generates layered modules plus read-only, tenant-scoped `EntitySpec` bindings. Shadow mode records what would have executed; TraceLog replay, EvalSuite, policy diff and redaction turn those runs into sign-off evidence; persistent approvals and Outbox writes enforce escalated actions. Start with the [FDE Playbook](./ai/FDE_PLAYBOOK.md); the [positioning page](./POSITIONING.md) gives the short version.

## Is zmodu an AI agent product or a coding tool?

Both exist, but they are different things. `zmodu.ai` is the product runtime: provider clients, agents, skills, Guard, approvals, evals and tracing for your application. [`AGENTS.md`](../AGENTS.md), [`llms.txt`](../llms.txt) and `.agents/skills/zmodu/SKILL.md` are instructions for coding assistants that edit a zmodu codebase.

## Which Zig version?

Zig **0.17.1**, the same `ZIG_VERSION` as CI. The README badge that says 0.17 means this pinned release, not "any 0.17 nightly".

## How do I try it without creating a project?

```bash
git clone https://github.com/chy3xyz/zmodu.git
cd zmodu/examples/shopdemo
zig build run
curl -s http://127.0.0.1:8080/health/live
```

[`examples/tenant-mgmt`](../examples/tenant-mgmt/) is the multi-tenant reference. Other examples are listed in [`examples/README.md`](../examples/README.md).

## How do I start my own app?

Clone this repository, build the CLI from the repository root, and scaffold:

```bash
zig build zmodu
./zig-out/bin/zmodu scaffold --sql examples/shopdemo/schema.sql --name my_app --out /tmp/my_app --with-auth
```

`zig build zmodu` must run from the repository root. Building inside `tools/zmodu` installs a different binary.

## How should an app depend on zmodu?

Pin a git tag in `build.zig.zon`. Tags are what Zig packages consume. GitHub Releases are published less often, so `github.com/chy3xyz/zmodu/releases` can show an older version than the newest tag. After `zig fetch`, keep the hash Zig prints. Do not copy a hash from an older README.

Link only the SQL drivers the app uses: `-Ddb=sqlite`, `postgres`, `mysql`, `none`, or the default `all`. See [SQLx drivers](./guide/SQLX_DRIVERS.md).

## Does calling the runtime start threads in every app?

No. `app.runtime()` creates the runtime on first call. An app that never calls it starts zero runtime threads and zero timers. Use workers when one owner should hold the state: fan-out, order books, agent loops. Ordinary CRUD stays on the HTTP handler.

## Is cluster traffic encrypted?

No. Raft and `DistributedEventBus` authenticate each frame with HMAC-SHA256. HMAC is not encryption. Keep cluster ports on a private network, or terminate mTLS in a sidecar. The supported layout is [`examples/production-deploy/cluster-sidecar/`](../examples/production-deploy/cluster-sidecar/). In-process server TLS is blocked on Zig's standard library, which has client TLS and no server TLS.

## Does the HTTP server terminate TLS?

No. Put Nginx or Envoy in front. Manifests and configs are in [`examples/production-deploy/`](../examples/production-deploy/).

## Can a WebSocket `on_close` read the request context?

No. Only `on_connect` receives `*Context`. `on_message` and `on_close` receive the session pointer returned by `on_connect`. Copy the service pointer onto the session during connect. A module-level global is the wrong substitute. See [route table](./reference/ROUTE_TABLE.md) §2.3.1.

## sqlx or zent?

`data.sqlx` and `data.Repository` are part of zmodu. [zent](./reference/ZENT.md) is a separate ORM with its own drivers. Do not mix their connections or transactions in one unit of work.

## What is stable before 1.0?

`Application`, modules, DI, EventBus, and HTTP contracts only grow. `zmodu.runtime` may break during 0.x. Breaking changes are listed in [UPGRADING.md](./reference/UPGRADING.md). The frozen categories are in [API_FREEZE.md](./reference/API_FREEZE.md).

## Is zmodu audited for production security?

There is no independent third-party audit. Report issues as described in [SECURITY.md](../SECURITY.md). Read [operational boundaries](../README.md) before exposing a cluster port.

## Where should a coding agent start?

Read [`llms.txt`](../llms.txt) for the map, then [`AGENTS.md`](../AGENTS.md) before writing code. The coding skill at [`.agents/skills/zmodu/SKILL.md`](../.agents/skills/zmodu/SKILL.md) is loaded for day-to-day edits. If the skill and `AGENTS.md` disagree, follow `AGENTS.md`. Product skills in [`docs/ai/AI_SKILLS.md`](./ai/AI_SKILLS.md) are runtime tools (`db.query`, `entity.create`), not the coding guide. Do not treat files under `docs/archive/` as the current contract.

## How do I check module boundaries and production wiring?

```bash
zmodu doctor    # module graph, public-surface imports, declared domains
zmodu harden    # auth install, tenant source, uploads, entropy, productionProfile order
zmodu ci        # build, fmt, verify, audit, deadcode, doctor, harden
```

`doctor` and `harden` exit 1 on blocking findings. `harden` advisory findings print and do not fail. A project with no HTTP server reports production-wiring rules as `n/a`. `zmodu audit` still owns SQL, Bearer, and the older `b` rules.

## What does scaffold write for coding agents?

`zmodu new` and `zmodu scaffold` write `AGENTS.md` and coding skills to `.agents/skills/` only (single canonical directory; `.claude` and `.cursor` skill mirrors are no longer generated). Existing apps keep whatever files they already have until you regenerate or replace them.
