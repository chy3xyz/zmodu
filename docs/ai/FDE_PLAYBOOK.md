# FDE Playbook: Field Delivery with `zmodu`

A practical 5-step workflow for Forward Deployed Engineers (FDEs) deploying a controlled AI backend into a customer environment using `zmodu` — from raw customer SQL on Day 1 to a hardened single-binary handoff.

## Why This Workflow

Customer deployments usually fail in one of three places: slow initial schema onboarding, unverified agent side effects in production, or fragile multi-service runtime handoffs. `zmodu` addresses all three in one native Zig binary:

- **Schema-first bootstrap** (`zmodu scaffold --sql ... --with-agent`) with compile-time module boundaries (`zmodu doctor`).
- **Fail-closed authority by default** (`ai.Guard` + `ai.ProposalPipeline`) with a **Shadow / Dry-Run** mode that intercepts mutating `.execute` tools before any write is enabled. Read and `.propose` tools still run.
- **Deterministic offline sign-off** (`ai.eval.EvalSuite`, plus the separate 7-step `zmodu ci` app gate) and **single-binary handoff** (`-Ddb=<dialect>`, `Preflight`, Prometheus/Grafana, `zmodu harden`, `zmodu life`).

---

## Step 1: Day-1 Bootstrap from Customer SQL

Start from the customer's existing SQL schema and generate both the layered HTTP backend and fail-closed read-only agent bindings:

```bash
zig build zmodu
./zig-out/bin/zmodu scaffold \
  --sql customer_schema.sql \
  --name acme_ops \
  --out /path/to/acme_ops \
  --with-auth \
  --with-agent
```

What this gives you on Day 1:

1. **Layered modules per table**: `model.zig`, `persistence.zig`, `service.zig`, and `api.zig` wired into a comptime route table with JWT/RBAC (`--with-auth`). Use `--tenant-column app_id` if the customer schema uses a non-default tenant key. If a table has an integer `user_id` that is not the tenant column, non-admin callers only list/get/update/delete their own rows; `system:admin` stays tenant-wide. Create/update JSON omits the tenant column; the handler pins tenant from the JWT `aud` attr.
2. **Fail-closed `EntitySpec` bindings** (`--with-agent`): generates read-only `ai.business.EntitySpec` descriptors for each table with tenant scoping, an empty `writable` list, and a `readable` projection that omits secret-shaped columns (`password*`, camelCase `apiKey` / `SecretKey`, `passwd` / `pwd` / `ssn`, `secret` / `*_secret`, tokens). Lookup/list stay tenant-scoped and refuse a missing, zero, or negative tenant; no write/execute permissions are granted by default. Apply `src/modules/ai/agent/schema.sql` before the first run so `ai_agent_run` / `ai_agent_step` exist (`--sql` emits SQLite DDL; `--from-db` follows the DSN). `--with-auth` grants `agent:run` to the generated `admin` role. `POST /admin-api/ai/agent/run` takes JSON `{"goal":"..."}`; query `goal` remains accepted. The generated `AiAgentService.run` binds `SkillContext.backend_ptr` to the service database so `entity.lookup` / `entity.list` can run once those skills are allowlisted. A failed insert into `ai_agent_run` now returns the insert error instead of the agent answer.
3. **Core vs. customer module separation**: keep reusable platform modules separate from customer-specific modules by declaring `Module.dependencies` and `Module.domains`, then enforce the boundary continuously:

```bash
cd /path/to/acme_ops/acme_ops
zmodu doctor
```

`zmodu doctor` rejects cross-module imports of private `persistence.zig` / `root.zig` files, undeclared subdomain coupling, and module directories that are symlinks (`module-symlink`) before custom customer code leaks into reusable core modules. `--with-auth` CRUD on a table with an integer `user_id` that is not the tenant column is owner-scoped: callers without `system:admin` only see their own rows.

> Reference: [`docs/guide/ZMODU_CLI_INTEGRATION.md`](../guide/ZMODU_CLI_INTEGRATION.md) · [`docs/guide/MODULITH.md`](../guide/MODULITH.md) · [`docs/guide/MODULE_LAYERS.md`](../guide/MODULE_LAYERS.md)

---

## Step 2: Shadow / Dry-Run Observation

Before permitting any state change in the customer environment, run the agent against real or replayed requests in **shadow mode**:

```zig
const ai = zmodu.ai;

var guard = ai.Guard.init(.{
    .allow = &.{ "entity.lookup", "entity.list", "order.refund" },
    .deny = &.{},
    .allow_execute = true, // policy under evaluation
    .mode = .shadow,       // intercept mutating .execute; read/propose still run
});
```

How shadow mode behaves across `Guard` and `ProposalPipeline`:

- **Full reasoning path**: the LLM runs normally, read-only tools execute to gather evidence, and `AgentAuditLog` / `run_audit` records the complete decision trace. If `ProposalPipeline.risk` is wired, `RiskReview` scores each proposal; a missing risk stage is skipped.
- **Execute intercept**: when a mutating `.execute` step reaches `Guard` / `ProposalPipeline`, it stops before calling the executor and returns `.shadow_would_execute`. `.propose` tools such as `notification.send` still run if they are on the allow list.
- **Startup policy sanity check**: run `registry.auditPolicy(allocator, guard.permissions)` (or `spec.auditPolicy(allocator)`) at boot to catch inert policies or class blind spots (`hasClassBlindSpot()`) before traffic arrives.

Use shadow logs to tune prompts, tighten `EntitySpec.readable` / `.writable`, and verify risk thresholds with the customer's operations team while blocking unintended `.execute` writes. Keep mutating `.propose` skills off the allow list if the customer environment must stay read-only.

Attach `AgentSpec.trace` (an `ai.TraceLog`) to record each run as JSONL. Goal and answer text up to 32 KiB is stored in full (the same bound as tool results); longer fields mark the trace truncated. `ai.replay.parseJsonl` rebuilds the run, `expectationFromRun` turns tools whose handlers ran (including failures) into `must_call` and shadow-intercepted or denied tools into `must_not_call`, and `diffPolicy` re-evaluates the same calls against a candidate policy (for example `.shadow` → `.enforce`) without a second model call. A trace that overflowed, was truncated, or never finished is refused — `renderJsonl` and `snapshotRuns` both fail closed, so it cannot be signed off. For acceptance use `renderJsonlSigned` + `parseJsonlSigned` (HMAC-SHA256 with an operator-held key); for a shared `TraceLog` use the tenant-scoped `renderJsonlSignedFor(tenant_id, user_id, key)`. Bare `renderJsonl` / `parseJsonl` are for local debugging only and provide no authenticity.

Load a field policy pack with `ai.policy.loadWithin(allocator, json, ceiling)` so the pack can only narrow the compiled `Permissions` ceiling: missing `mode` is `shadow`, missing `allow` is empty, and unknown fields are rejected. Before a trace or tool result leaves the customer boundary, run `ai.redact.redact` so emails, phones, bearer tokens, API keys (including AWS `AKIA` / `ASIA` key ids), and mainland ID cards are replaced with stable tokens.

> Reference: [`docs/reference/AGENT_RUNTIME.md`](../reference/AGENT_RUNTIME.md)

---

## Step 3: Human-in-the-Loop Rollout

Once shadow traces match customer expectations, switch `Permissions.mode = .enforce` and graduate high-impact actions through staged human approval and safe integration boundaries:

1. **Staged pipeline (`ProposalPipeline`)**:
   ```text
   Propose (guard) -> RiskReview -> ApprovalFlow (human) -> Execute (guard + executor)
   ```
   Low-risk proposals can auto-approve; escalated proposals return `.needs_human` and enter the approval queue.

2. **Persistent human approval (`ApprovalApi` + `ApprovalStore`)**:
   - Mount `ai.approval_api` routes behind operator RBAC permissions.
   - Back the queue with SQL-persisted `ai.approval_store` so pending escalations survive process restarts and deploys.

3. **Transactional internal writes (`ai.actions` + Outbox)**:
   - Route state-mutating skills through `ai.actions` writing into `zmodu.outbox` inside the same database transaction as the domain update, with `idempotencyMiddleware` (`idempotency-key`) preventing duplicate side effects.

4. **SSRF-guarded external integrations (`ai.connector.ExternalConnector`)**:
   - Never let agent-driven skills make raw unbounded HTTP requests to customer-supplied URLs.
   - Route ERP, CRM, ticketing, and webhook calls through `ai.connector.ExternalConnector` with an explicit **host allowlist** and **private-IP SSRF guard** (blocking loopback, RFC 1918 private ranges, link-local, and cloud metadata endpoints).

5. **Off-request execution (`ai.AgentWorker`)**:
   - For webhooks and scheduled jobs (`ai.trigger`), run `Agent.run` inside `ai.AgentWorker` on `ctx.runtime()` with a bounded mailbox so slow LLM calls never stall HTTP request threads.

> Reference: [`docs/reference/AGENT_RUNTIME.md`](../reference/AGENT_RUNTIME.md) · [`docs/ai/AI_DEV_GUIDE.md`](./AI_DEV_GUIDE.md) · [`docs/ai/AI_ORCHESTRATION.md`](./AI_ORCHESTRATION.md)

---

## Step 4: Deterministic Acceptance Gating

Before promoting a release to customer production, replace manual ad-hoc spot checks with a deterministic offline acceptance gate:

1. **Offline regression & authority suite (`ai.eval.EvalSuite`)**:
   - Define test cases with scripted/deterministic provider responses (no flaky live LLM calls in CI).
   - Assert required / forbidden tools (`must_call` / `must_not_call`, unordered), guard denials (e.g. `.execute` denied when `allow_execute = false`), answer substrings, and shadow vs. enforce verdicts. Tenant isolation is enforced by `EntitySpec.tenant_column` plus `SkillContext.tenant_id`; prove it by running the same case under two tenants and asserting the other tenant's rows never appear in `must_contain` / `must_not_contain`.
   - Export structured **Markdown** and **JSON** sign-off reports to attach to customer UAT / change-control tickets. An empty suite is not a pass: `allPassed` stays false until at least one case runs.
   - Promote reviewed shadow traces with `ai.replay`: score the recording itself (`scoreRecorded`), replay it through `EvalSuite` via `ReplayBatch`, and attach the `PolicyDiff` Markdown before enabling `.enforce`.

2. **FDE static scan (`zmodu ai audit`)**:
   ```bash
   zmodu ai audit
   ```
   Blocking findings (exit 1): an `Agent` / `AgentSpec` constructed without a non-null `.guard` (including type aliases, typed `.{ ... }` initialization, `std.mem.zeroes(Agent)` / `std.mem.zeroInit(Agent, ...)`, and factory `return .{ ... }` / `return undefined`), any `allow_private_ips` assignment that is not a proven `false` (including `true` and identifier RHS such as `enabled`), or a `*.zig` source the scanner could not read. Warnings (explicit empty connector host allowlist — calls fail closed; shadow spec without `.trace` on that spec; `allow_execute` without shadow or an actual `ProposalPipeline.init` / approval call) print and do not fail. The scanner ignores comments and strings, treats `.guard_denials` as unrelated to `.guard`, and does not accept `.guard = null` or a `.guard` field on some other struct as authority for the Agent constructor. A bare `ProposalPipeline` name or an unrelated `.trace` field does not count as wiring.

3. **Full repository & architecture gate (`zmodu ci`)**:
   ```bash
   zmodu ci
   zmodu ci --ai
   ```
   Runs all 7 checks in sequence: `build` -> `fmt` -> `verify` -> `audit` -> `deadcode` -> `doctor` -> `harden`. By default this gate does not run `EvalSuite` or `zmodu ai audit`; those stay separate sign-off steps. Pass `--ai` to append `ai audit` (blocking AI boundary findings fail the gate).

---

## Step 5: Single-Binary Handoff

Package and hand off a minimal, self-contained binary tailored to the customer's database and operations stack:

1. **Build a single-dialect release binary**:
   ```bash
   # Link only the customer's SQL driver: sqlite | postgres | mysql
   # `--sql` scaffold defaults the generated app to sqlite.
   # `--from-db postgresql://…` links sqlite+postgres; use `-Ddb=sqlite,postgres`.
   zig build -Doptimize=ReleaseFast
   ```
   For cross-compilation recipes and sysroot flags (`XCOMPILE_ROOT`), see [`docs/guide/SQLX_DRIVERS.md`](../guide/SQLX_DRIVERS.md).

2. **Startup preflight & production HTTP profile**:
   - Call `zmodu.Preflight.run(...)` at startup to fail fast on missing env vars, placeholder JWT secrets, unreachable databases, pending migrations, or clock skew.
   - Wire `http.productionProfile(&server, ..., &state)` before mounting routes for connection/body/idle timeouts, security headers, `/health/*`, and `/metrics`.

3. **Observability handoff**:
   - Expose `/metrics` combining HTTP golden signals, `Runtime.MetricsBridge` (mailbox drops, timer lag, worker pool saturation), and `ai.observability` (agent runs, tool denials, token budget, workflow failures).
   - Ship the built-in Grafana dashboard ([`docs/grafana/zigmodu-overview.json`](../grafana/zigmodu-overview.json)) and Prometheus alert rules ([`examples/production-deploy/prometheus-alerts.yml`](../../examples/production-deploy/prometheus-alerts.yml)).
   - Place Nginx or Envoy in front for TLS termination ([`examples/production-deploy/`](../../examples/production-deploy/)).

4. **Final hardening & post-handoff tracking**:
   - Run `zmodu harden` and resolve all blocking findings before cutover.
   - Track customer-site issues and release checkpoints directly in-repo with `zmodu life` (`zmodu ci --life` auto-files deduplicated issues on gate failures; see [`docs/reference/LIFE.md`](../reference/LIFE.md)).

---

## Delivery Checklist

| Step | Primary zmodu Primitives | Exit Criterion |
|---|---|---|
| **1. Day-1 Bootstrap** | `zmodu scaffold --sql --with-auth --with-agent`, `zmodu doctor` | Customer schema compiles into layered modules + read-only `EntitySpec`s; `doctor` passes |
| **2. Shadow Observation** | `Guard` (`Permissions.mode = .shadow`), `TraceLog` / `ai.replay`, `ai.policy` / `ai.redact`, `ProposalPipeline`, `auditPolicy` | Shadow traces reviewed with customer; zero unintended mutations (`.shadow_would_execute`); JSONL recording complete; secrets redacted before leaving the site |
| **3. HITL Rollout** | `ApprovalApi`, `ApprovalStore`, `actions` + Outbox, `ExternalConnector`, `AgentWorker` | Escalated actions require persisted human sign-off; all outbound calls host-allowlisted |
| **4. Acceptance Gate** | `ai.eval.EvalSuite` (Markdown/JSON report), `ai.replay` score + `PolicyDiff`, `zmodu ai audit`, `zmodu ci` | 100% deterministic offline cases pass; shadow→enforce diff reviewed; FDE static scan has no blocking findings; 7-step `zmodu ci` green |
| **5. Binary Handoff** | `-Ddb=<dialect>`, `Preflight`, `productionProfile`, Prometheus/Grafana, `zmodu harden`, `zmodu life` | Single native binary running behind TLS proxy with metrics, alerts, and clean `harden` |
