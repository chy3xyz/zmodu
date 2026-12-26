/// HTTP → AI adapters (`ai.http.skillContext(ctx)`): build a verified
/// `SkillContext` at the request boundary. Separate from `skill.zig` so the
/// core registry does not depend on the HTTP domain.
pub const http = @import("http.zig");

/// A callable skill (tool) an LLM can invoke by name.
pub const Tool = @import("skill.zig").Tool;
/// One tool parameter: type + description, rendered to JSON Schema.
pub const Param = @import("skill.zig").Param;
/// What a skill handler receives: allocator, caller identity, dispatcher state.
pub const SkillContext = @import("skill.zig").SkillContext;
/// Registry of skills an agent may call — dispatch by name, list as tools.
pub const SkillRegistry = @import("skill.zig").SkillRegistry;
/// Registry-side policy audit: what a policy does to the tools' declared classes.
pub const PolicyHealth = @import("skill.zig").PolicyHealth;
/// Per-dispatch options: timeout, tenant/actor scope, approval hook.
pub const DispatchOpts = @import("skill.zig").DispatchOpts;
/// Frees a `Value` returned by a skill dispatch.
pub const freeValue = @import("skill.zig").freeValue;

/// OpenAI-compatible chat provider with tool_calls and cache metrics.
pub const AiProvider = @import("provider.zig").AiProvider;
/// Key-pool module: concurrency-safe API-key rotation per provider endpoint.
pub const key_pool = @import("key_pool.zig");
/// Guard module: the default-deny gate in front of every agent action.
pub const guard = @import("guard.zig");
/// Decides whether an agent action may run — no policy means no action.
pub const Guard = guard.Guard;
/// Allow/deny lists (+ an execute switch) a `Guard` evaluates per action.
pub const Permissions = guard.Permissions;
/// Guardable actions: read, propose, or execute an effect.
pub const GuardAction = guard.Action;
/// Guard enforcement mode: `.enforce` (default) or `.shadow` (dry-run execute).
pub const GuardMode = guard.Mode;
/// Guard check decision (including `.shadow_would_execute`).
pub const GuardDecision = guard.Decision;
/// Proposal module: propose → risk → execute, in that order and no other.
pub const proposal = @import("proposal.zig");
/// A proposed action + payload awaiting risk review and execution.
pub const Proposal = proposal.Proposal;
/// Runs proposals through propose → optional risk/approval → execute.
pub const ProposalPipeline = proposal.Pipeline;
/// How a proposal ended: executed / refused / rejected / needs_human.
pub const ProposalVerdict = proposal.Verdict;
/// Full proposal outcome: verdict, risk result, approval status.
pub const ProposalOutcome = proposal.Outcome;
/// Agent-as-worker module: run agents on the runtime mailbox model.
pub const agent_worker = @import("agent_worker.zig");
/// Worker that runs an `Agent` from runtime messages (goal in, done out).
pub const AgentWorker = agent_worker.AgentWorker;
/// Message that starts an agent run on an `AgentWorker`.
pub const AgentGoal = agent_worker.Goal;
/// Message carrying a finished agent run's result.
pub const AgentDone = agent_worker.Done;

/// Concurrency-safe pool of API keys for one provider endpoint.
pub const KeyPool = key_pool.KeyPool;
/// A checked-out key: return it to the pool when the call ends.
pub const KeyLease = key_pool.KeyLease;
/// Why a key was refused (rate limit / auth / quota) → cooldown length.
pub const KeyErrorKind = key_pool.KeyErrorKind;
/// Cooldown module: where key failures are recorded (memory or Redis).
pub const cooldown_store = @import("cooldown_store.zig");
/// Interface for key cooldown state; pick the memory or Redis impl below.
pub const CooldownStore = cooldown_store.CooldownStore;
/// In-process key cooldowns — fine for a single replica.
pub const MemoryCooldownStore = cooldown_store.MemoryCooldownStore;
/// Redis-backed cooldowns so every replica agrees on key health.
pub const RedisCooldownStore = cooldown_store.RedisCooldownStore;
/// Provider registry module: register LLM providers, route, fall back.
pub const provider_registry = @import("provider_registry.zig");
/// Registers LLM providers and routes calls with provider-level fallback.
pub const ProviderRegistry = provider_registry.ProviderRegistry;
/// A checked-out provider (plus key) for the duration of one request.
pub const ProviderLease = provider_registry.ProviderLease;
/// The AI key app module: wires `ProviderRegistry` + `KeyPool` together.
pub const AiKeyManager = @import("module.zig").AiKeyManager;
/// Module definition (`info` / lifecycle) for the AI key module.
pub const ai_key_module = @import("module.zig");
/// ReAct agent loop: `AiProvider` tool_calls ↔ `SkillRegistry.dispatch`.
pub const Agent = @import("agent.zig").Agent;
/// Agent config: provider, skills, guard, prompt, step/token limits.
pub const AgentSpec = @import("agent.zig").Spec;
/// Prompt used when a spec does not set its own system prompt.
pub const default_system_prompt = @import("agent.zig").default_system_prompt;
/// One run's result: messages, tool calls, token usage, stop reason.
pub const AgentResult = @import("agent.zig").AgentResult;
/// Run callbacks: per-step, per-tool-call, and on-error hooks.
pub const AgentHooks = @import("agent.zig").AgentHooks;
/// `AgentHooks.on_delta` → SSE adapter: streamed deltas as `data:` JSON events
/// on an `SseWriter`/`SseRecorder` (see `examples/ai-ops` for the handler).
pub const stream_sse = @import("stream_sse.zig");
/// Per-agent counters: runs, steps, tool calls, errors, denials, budget.
pub const AgentMetrics = @import("agent.zig").AgentMetrics;
/// Hook that decides whether a specific tool call may execute.
pub const ToolApproval = @import("agent.zig").ToolApproval;

/// Cross-session memory (facts/preferences), scoped by tenant + user.
pub const MemoryStore = @import("memory.zig").MemoryStore;
/// One memory fact: logical key, value, tenant, user, timestamps.
pub const MemoryEntry = @import("memory.zig").MemoryEntry;

/// Ring-buffer audit trail of agent runs and tool calls.
pub const AgentAuditLog = @import("audit.zig").AgentAuditLog;
/// One audit record: kind, tool, detail, tenant/user, timestamp.
pub const AuditEvent = @import("audit.zig").AuditEvent;
/// Audit kinds: run start/finish, tool ok/err/denied, max steps.
pub const AuditKind = @import("audit.zig").AuditKind;

/// A named task the schedule skills may schedule (name + callback).
pub const ScheduledTask = @import("ops/schedule.zig").ScheduledTask;
/// Registers the cron-backed `schedule.*` skills on a registry.
pub const registerScheduleSkills = @import("ops/schedule.zig").registerScheduleSkills;
/// AI ⇄ cron bridge: schedule agent/workflow runs through the cron scheduler.
pub const schedule = @import("ops/schedule.zig");

/// Built-in business skills to register on an agent (order/user/…).
pub const business = @import("ops/business.zig");
/// Write-operation skills — app-registered, whitelisted mutations.
pub const actions = @import("ops/actions.zig");
/// Admin/ops skills — off by default; add them to an agent explicitly.
pub const admin = @import("ops/admin.zig");
/// Exposes registered skills as MCP tools for Claude/Codex-style clients.
pub const mcp = @import("mcp.zig");
/// Token budget shared across an agent run or the steps of a workflow.
pub const Budget = @import("budget.zig").Budget;
/// Linear multi-step agent workflow (orchestration).
pub const workflow = @import("workflow.zig");
/// Counters for workflow runs, steps, failures and durations.
pub const WorkflowMetrics = @import("workflow.zig").WorkflowMetrics;
/// Merges workflow/agent/quota metrics into one Prometheus text response.
pub const observability = @import("observability.zig");
/// Persists one row per workflow/agent/approval run (status, duration…).
pub const run_audit = @import("run_audit.zig");
/// Renders a skill registry as skills-catalog JSON or OpenAPI 3.0.
pub const skill_export = @import("skill_export.zig");
/// Unifies cron/event/webhook sources into one "run this agent" entry point.
pub const trigger = @import("ops/trigger.zig");
/// Planner splits a goal into subtasks, runs them concurrently, aggregates.
pub const hierarchy = @import("hierarchy.zig");
/// Conversation context: estimate tokens, compact long histories.
pub const context = @import("context.zig");
/// Cooperative control handle for a running agent (cancel / inspect).
pub const AgentHandle = @import("handle.zig").AgentHandle;
/// Runs configured SQL and renders a Markdown business report.
pub const reporter = @import("reporter.zig");
/// Periodic SQL alert rules — any rule returning rows raises an alert.
pub const alerts = @import("ops/alerts.zig");
/// Ticket triage: classify, draft a reply, gate it, write the outcome.
pub const ticket = @import("ops/ticket.zig");
/// Refund flow with Saga-style compensation (execute → notify → compensate).
pub const refund = @import("ops/refund.zig");
/// Risk review: SQL rules score a subject → approve / reject / escalate.
pub const risk = @import("risk.zig");
/// Reconciliation checks: diff a source SQL snapshot against a target one.
pub const recon = @import("ops/recon.zig");
/// Multi-level approval chains decided by per-step policies.
pub const approval = @import("approval.zig");
/// Human approval queue plus its HTTP API for escalated runs.
pub const approval_api = @import("ops/approval_api.zig");
/// SQL-backed approval queue, so escalations survive restarts.
pub const approval_store = @import("ops/approval_store.zig");
/// LLM-backed default policies for the diagnosis/approval/risk flows.
pub const llm = @import("llm.zig");
/// Notification hub: webhooks, custom sinks, delivery fan-out.
pub const notify = @import("ops/notify.zig");
/// Named KPI metrics (SQL → value) exposed to the `kpi.query` skill.
pub const kpi = @import("ops/kpi.zig");
/// SLA deadlines on business items with escalating reminders.
pub const sla = @import("ops/sla.zig");
/// Anomaly diagnosis: gather SQL evidence for a detected anomaly.
pub const diagnose = @import("diagnose.zig");
/// Outbox → workflow bridge: routes outbox events into `trigger` runs.
pub const bridge = @import("ops/bridge.zig");

/// OpenAI-compatible embeddings client (batched), plus the `EmbedFn` adapter
/// `ai.rag.IndexRetriever` needs.
pub const embedding = @import("embedding.zig");

/// Retrieval interface for RAG context (bring your own embedding store).
pub const Retriever = @import("retriever.zig").Retriever;
/// One retrieved chunk: text, relevance score, and source metadata.
pub const RetrievedChunk = @import("retriever.zig").RetrievedChunk;
/// Keyword-matching retriever — works without embeddings.
pub const KeywordRetriever = @import("retriever.zig").KeywordRetriever;

/// Per-tenant token quota for multi-tenant AI chat and agents.
pub const TokenQuota = @import("quota.zig").TokenQuota;

/// Fast token estimate (~4 chars/token Latin, ~1.5 CJK); no allocation.
pub const estimateTokens = @import("tokenizer.zig").estimateTokens;
/// Token estimate for a whole chat history (message list).
pub const estimateMessages = @import("tokenizer.zig").estimateMessages;

/// Business-operations extensions.
///
/// These modules know concrete table shapes and bind `data.sqlx` directly
/// (`alerts` / `kpi` / `recon` / `refund` / `ticket` / `sla` / `risk` /
/// `diagnose` / `reporter` / `notify` / `approval*` / `business` / `actions` /
/// `admin` / `bridge` / `trigger` / `schedule`). The core (`Agent`, `skill`,
/// `provider`, `workflow`, `guard`, `budget`, `memory`, `retriever`, `quota`,
/// `context`, the supply layer) does **not** depend on any of them.
///
/// The aliases are for reading and for new code: existing `ai.alerts` paths
/// keep working. Treat everything under `ops` as replaceable by your own
/// domain — do not build infrastructure on it.
pub const ops = struct {
    pub const business = @import("ops/business.zig");
    pub const actions = @import("ops/actions.zig");
    pub const admin = @import("ops/admin.zig");
    pub const alerts = @import("ops/alerts.zig");
    pub const kpi = @import("ops/kpi.zig");
    pub const recon = @import("ops/recon.zig");
    pub const refund = @import("ops/refund.zig");
    pub const ticket = @import("ops/ticket.zig");
    pub const sla = @import("ops/sla.zig");
    pub const risk = @import("risk.zig");
    pub const diagnose = @import("diagnose.zig");
    pub const reporter = @import("reporter.zig");
    pub const notify = @import("ops/notify.zig");
    pub const approval = @import("approval.zig");
    pub const approval_api = @import("ops/approval_api.zig");
    pub const approval_store = @import("ops/approval_store.zig");
    pub const bridge = @import("ops/bridge.zig");
    pub const trigger = @import("ops/trigger.zig");
    pub const schedule = @import("ops/schedule.zig");
    /// Convenience registration of every built-in business skill (moved out of
    /// `skill.zig` with the ops package).
    pub const builtin = @import("ops/builtin.zig");
};

/// RAG building blocks: UTF-8-safe chunking, an in-memory vector index that
/// enforces tenant scope, and a `Retriever` over it. Embeddings come from the
/// application (see `rag.EmbedFn`); the index never invents vectors.
pub const rag = @import("rag.zig");

/// Deterministic offline evaluation & FDE acceptance suite (`EvalSuite`,
/// `EvalCase`, `EvalExpectation`, `EvalReport` → Markdown / JSON sign-off).
pub const eval = @import("eval.zig");
pub const EvalSuite = eval.EvalSuite;
pub const EvalCase = eval.EvalCase;
pub const EvalExpectation = eval.EvalExpectation;
pub const EvalTrace = eval.EvalTrace;
pub const OwnedEvalTrace = eval.OwnedEvalTrace;
pub const EvalReport = eval.EvalReport;

/// SSRF-guarded, fail-closed external HTTP tool connector for FDE field
/// integrations (host allowlist + private/metadata IP block + CircuitBreaker +
/// Idempotency-Key forwarding).
pub const connector = @import("connector.zig");
pub const ExternalConnector = connector.ExternalConnector;
pub const ConnectorConfig = connector.ConnectorConfig;
pub const ConnectorResponse = connector.ConnectorResponse;

/// Shadow-trace recording, JSONL replay, EvalSuite conversion, and policy diff.
pub const replay = @import("replay.zig");
pub const TraceLog = replay.TraceLog;
pub const RecordedRun = replay.RecordedRun;
pub const OwnedTrace = replay.OwnedTrace;
pub const PolicyDiff = replay.PolicyDiff;

/// Deterministic PII / secret redaction for field traces and tool output.
pub const redact = @import("redact.zig");

/// Declarative FDE policy packs. A loaded pack may only narrow a compiled ceiling.
pub const policy = @import("policy.zig");
pub const PolicyPack = policy.PolicyPack;
