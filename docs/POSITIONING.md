# zmodu positioning and external message

This page is the canonical description of what zmodu is, who it is for, and why it is different. Use it when writing the README, a release note, a proposal, or a customer introduction, and keep those surfaces aligned with the wording below.

## Category

**zmodu is a Zig 0.17.1 backend framework for modular monoliths with a built-in fail-closed AI delivery kit.**

The category is *backend framework*, not *agent-as-a-service*. The differentiated part is the combination: compile-time architecture, an ownership-oriented runtime, and an authority model for AI actions, all in one native binary.

## Canonical lines

- **One-liner (EN):** Modular monoliths and fail-closed AI, in one native Zig binary.
- **One-liner (ZH):** 用 Zig 构建模块化单体与 Fail-Closed AI 后端 —— 单一原生二进制，编译期校验，从客户 SQL 到可审计的 Agent 上线。
- **Short description (EN):** zmodu puts a compile-time-verified modular backend and an AI delivery loop in the same Zig binary: routes, auth, SQL, a bounded opt-in runtime, and a default-deny agent authority layer with shadow runs, offline evaluations, replayable traces and SSRF-guarded connectors.
- **Short description (ZH):** zmodu 把编译期校验的模块化后端与 AI 交付闭环放进同一个 Zig 二进制：路由、鉴权、SQL、有界按需启用的运行时，以及默认拒绝的 Agent 权限层 —— 支持 Shadow 观察、离线评测、可回放轨迹与 SSRF 防护连接器。

## Who it is for

- **Platform and backend teams** building a long-lived SaaS or internal service in Zig that cannot afford a service-per-concern sprawl.
- **Forward-deployed engineers and solution teams** who must take a customer's SQL schema to a tenant-scoped, auditable AI release without bolting on a separate control plane.
- **Teams shipping AI features under review**: approvals, audit trails, tenant isolation, offline acceptance gates, and a clear stop path matter more than a demo chat loop.
- **Teams that value operability**: a single binary with explicit backpressure beats an implicit thread pool or an opaque hosted runtime.

## The integrated advantage

These are not independent checkboxes; each one removes a seam the next one would otherwise have to trust.

1. **Architecture the compiler checks.** Modules declare their dependencies and public surface; routes carry auth, permissions and OpenAPI metadata in one comptime table. Cycles, missing modules and conflicting routes fail before traffic. `zmodu doctor` and `zmodu harden` keep the rule enforceable after the first commit.
2. **Execution with an explicit budget.** The worker runtime is opt-in: an app that never calls `app.runtime()` starts zero runtime threads. Mailboxes are bounded and return `error.Full`; state has one owning thread; supervision, timers and worker pools are part of the contract. This is the same discipline applied to AI work instead of a second, unmanaged execution world.
3. **Fail-closed authority for AI.** `zmodu.ai` starts from a default-deny `Guard`. Tools declare whether they are `read`, `propose` or `execute`; high-impact actions may pass through `Proposal -> Risk -> Approval -> Execute`. Shadow mode intercepts permitted execute actions without side effects. Tenant-scoped `EntitySpec` tools, SSRF-guarded connectors, redaction, policy packs and audit logs live in the same package.
4. **Field delivery as a product loop.** `zmodu scaffold --sql ... --with-agent` creates the modules and read-only `EntitySpec` bindings. `TraceLog` records what the shadow run would have done; replay, policy diff and offline `EvalSuite` produce a reviewable sign-off. `zmodu ai audit` scans the source for unbounded agents. Enforcement is the last step, not the first.
5. **Built for humans and coding agents.** The same SQL schema generates layered modules plus `AGENTS.md` and coding skills. `llms.txt`, `AGENTS.md` and the in-repo skill make AI coding assistants follow the same architecture rules as the team.

## The FDE delivery loop

**Customer SQL -> layered modules + read-only EntitySpec -> Shadow trace -> offline proof -> approval/enforce -> single-binary handoff.**

See the [FDE Playbook](./ai/FDE_PLAYBOOK.md) for the full five-step workflow and the exit criteria for each step.

## Proof points to link, not inflate

| Claim | Where the contract lives |
|---|---|
| Compile-time routes, auth and module boundaries | [Route table](./reference/ROUTE_TABLE.md) · [Modulith](./guide/MODULITH.md) |
| Bounded, opt-in runtime | [Runtime](./reference/RUNTIME.md) |
| Default-deny Guard, Shadow mode, staged execution | [Agent runtime](./reference/AGENT_RUNTIME.md) · [AI boundary](./reference/AI_BOUNDARY.md) |
| Offline evaluation, replay, policy diff and redaction | [AI overview](./ai/README.md) |
| Customer SQL -> agent bindings -> handoff | [FDE Playbook](./ai/FDE_PLAYBOOK.md) · [CLI integration](./guide/ZMODU_CLI_INTEGRATION.md) |
| Breaking changes and stability | [Upgrading](./reference/UPGRADING.md) · [API freeze](./reference/API_FREEZE.md) |

## Boundaries and honest language

- **Pre-1.0:** application contracts only grow, but `zmodu.runtime` may still change in 0.x. There is no independent third-party security audit yet.
- **Policy, not magic:** `Guard` enforces application-defined authority. It does not make an LLM truthful, and it is not a sandbox for arbitrary code.
- **TLS and cluster traffic:** HTTP does not terminate TLS in-process; use Nginx or Envoy. Raft and `DistributedEventBus` frames are HMAC-authenticated, not encrypted; use a private network or the mTLS sidecar.
- **Zero threads means opt-in:** say "an app that never calls `app.runtime()` starts no runtime threads", not "zmodu never uses threads".
- **No invented comparisons:** name another project only with a sourced, dated and reproducible comparison. Do not imply certifications, guarantees or third-party audits that do not exist.

## Message hierarchy

Lead with the integrated outcome, then give the proof:

1. **Modular monoliths + fail-closed AI delivery in one Zig binary.**
2. **Compile-time architecture + bounded runtime + an authority model for agent actions.**
3. **SQL -> Shadow -> replay/eval -> approval/enforce -> audited handoff.**

Avoid leading with a feature laundry list, "yet another AI SDK", or "autonomous agents". The promise is control and evidence, not autonomy.

## Chinese external paragraph

zmodu 是面向 Zig 0.17.1 的后端框架，把模块化单体所需的编译期路由与模块边界、鉴权、多租户、SQL、可观测性和有界 Worker 运行时，与一套 fail-closed 的 AI 交付套件放进同一个原生二进制。`zmodu.ai` 默认拒绝工具调用，支持 Shadow 观察、分级审批、离线评测、轨迹回放、策略对比、脱敏与 SSRF 防护连接器；`zmodu scaffold --with-agent` 还能把客户 SQL schema 直接变成只读、按租户隔离的 Agent 实体绑定。目标是让 FDE 团队从客户 SQL 一路走到可审计的 Agent 上线，而不是把控制面留给应用自己拼。
