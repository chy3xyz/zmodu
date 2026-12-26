# AI Subsystem Overview (`zmodu.ai`)

`zmodu.ai` is zmodu's built-in subsystem for fail-closed AI backends and Forward Deployed Engineer (FDE) delivery. Every capability enforces explicit execution boundaries: default-deny tool allowlists, action classes, token budgets, tenant isolation, SSRF-guarded outbound calls, and audit logs.

> **Deploying to a customer environment?** Start with the **[FDE Playbook](./FDE_PLAYBOOK.md)** — a 5-step field delivery guide from customer SQL schema to single-binary handoff.

## 1. Document Map

| Task | Document | Contents |
|------|----------|----------|
| **Deliver a customer AI backend (FDE)** | [`FDE_PLAYBOOK.md`](./FDE_PLAYBOOK.md) | 5-step field workflow: SQL scaffold -> shadow/dry-run -> human-in-the-loop rollout -> offline `EvalSuite` sign-off -> single-binary handoff |
| Configure agent authority gates | [`AGENT_RUNTIME.md`](../reference/AGENT_RUNTIME.md) | Fail-closed `ai.Guard` (enforce & shadow), `AgentSpec`, `ProposalPipeline`, and `AgentWorker` |
| Integrate AI into a business service | [`AI_DEV_GUIDE.md`](./AI_DEV_GUIDE.md) | `AiKeyManager` -> `AiProvider` -> `SkillRegistry` -> `Agent` / `Workflow` -> HTTP / Cron / Outbox / MCP |
| Browse built-in skills | [`AI_SKILLS.md`](./AI_SKILLS.md) | Read (`db.query`, `kpi.query`), propose (`approval.request`, `notification.send`), execute (`entity.*`, `command.execute`), and admin skills |
| Orchestrate multi-step workflows | [`AI_ORCHESTRATION.md`](./AI_ORCHESTRATION.md) | Linear and DAG `Workflow`, human approval gates, `Budget`, WAL crash recovery, and outbox bridges |
| Wire LLM-backed business policies | [`LLM_POLICIES.md`](./LLM_POLICIES.md) | `llmApprove`, `llmRiskDecide`, `llmDiagnose`, `llmVerify`, and `AiKeyManager` key rotation |
| Scaffold an AI chat module | [`AI.md`](./AI.md) | `zmodu scaffold --with-aichat`, `AiProvider`, SSE streaming, multi-turn history, and `MemoryStore` |
| Expose skills over MCP | [`MCP.md`](./MCP.md) | `ai.mcp.serveStdio` bridging `SkillRegistry` to Claude / Codex / external MCP clients |
| Understand package boundaries | [`AI_BOUNDARY.md`](../reference/AI_BOUNDARY.md) | One-way import rules enforced by `src/test/AiBoundary.zig` and the 3-layer split |

## 2. Three-Layer Architecture

`zmodu.ai` is organized into three layers with strict downward dependencies:

### L1 — AI Runtime Core
Provider-agnostic execution, authority, safety, and offline verification:
- **Inference & Supply**: `AiProvider`, `KeyPool`, `ProviderRegistry`, `AiKeyManager`, `TokenQuota`, `Budget`
- **Authority & Staged Execution**: `Guard` (enforce and shadow/dry-run modes), `ProposalPipeline` (`Propose -> Risk -> Approval -> Execute`)
- **Execution & Memory**: `Agent`, `AgentSpec`, `AgentWorker` (bounded-mailbox runtime worker), `Workflow`, `MemoryStore` (tenant-scoped), `rag` / `Retriever`
- **Interoperability & External Safety**: `mcp` (stdio MCP bridge), `eval.EvalSuite` (deterministic offline regression & authority assertions), `replay` (`TraceLog` JSONL, recorded-run scoring, shadow→enforce policy diff), `policy` (declarative packs that may only narrow a ceiling), `redact` (PII / secret tokens), `connector.ExternalConnector` (host-allowlisted, private-IP SSRF-guarded outbound HTTP)

### L2 — FDE Delivery Kit
Primitives that turn a customer database and operational rules into an auditable AI service:
- **Customer Data Skills**: `business` (`EntitySpec` read-only, allowlisted, tenant-scoped queries)
- **Safe Mutations & Approvals**: `actions` (transactional Outbox writes), `approval_api` + SQL-backed `approval_store`, `trigger` (cron / event / webhook unification)
- **CLI & Release Gates**: `zmodu scaffold --sql <schema.sql> --with-auth --with-agent`, `zmodu ai audit`, `zmodu doctor`, `zmodu harden`, `zmodu ci`

### L3 — Domain Packs (`src/ai/ops/`)
Replaceable reference operational skills bound to concrete business flows — use as-is or swap for your customer's domain:
- `kpi`, `alerts`, `recon`, `refund`, `ticket`, `sla`, `notify`

```text
Field Delivery   ---> FDE_PLAYBOOK.md (Day-1 SQL -> Shadow -> HITL -> EvalSuite -> Binary)

L1 Runtime Core  ---> AGENT_RUNTIME.md · AI_DEV_GUIDE.md · AI_ORCHESTRATION.md · MCP.md
                        ├──> Guard (enforce/shadow) · ProposalPipeline · Agent / AgentWorker
                        ├──> EvalSuite (offline acceptance) · replay (trace → eval + policy diff) · policy / redact · ExternalConnector (SSRF guard)
                        └──> MemoryStore · RAG · Workflow · KeyPool · MCP

L2 FDE Kit       ---> business (EntitySpec) · actions (Outbox) · approval_api/store · trigger
                        └──> zmodu scaffold --sql --with-agent · ai audit · doctor / harden / ci

L3 Domain Packs  ---> src/ai/ops/: kpi · alerts · recon · refund · ticket · sla · notify
                        └──> AI_SKILLS.md · LLM_POLICIES.md

Chat Product     ---> AI.md (`--with-aichat` scaffold)
```

> If you are using an AI coding assistant to write zmodu application code, start with [`AGENTS.md`](../../AGENTS.md).
