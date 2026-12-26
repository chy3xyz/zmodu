# AI Package Boundary (`src/ai/`)

Applies to: zmodu v0.20.1+ · Gate: `src/test/AiBoundary.zig`

## Strategic Status

`zmodu.ai` (~25k lines across 58 files) is a **core differentiating subsystem kept built-in** to zmodu — providing fail-closed agent execution, staged proposal/approval pipelines, offline evaluation, and FDE (Forward Deployed Engineer) delivery primitives inside the same single-binary Zig backend.

Keeping it built-in does **not** relax dependency hygiene. `src/ai/` deliberately preserves strict one-way extractable boundaries so that:
- Non-AI services pay zero coupling or runtime cost (Zig only compiles what you reference).
- Core framework layers can evolve without circular dependencies on AI code.
- `src/ai/` remains cleanly separable into a standalone package if ever needed.

## Three-Layer View

| Layer | Scope | Key Primitives |
|---|---|---|
| **L1 — AI Runtime Core** | Provider-agnostic execution, authority, safety, and evaluation | `AiProvider`, `KeyPool`, `Guard` (enforce/shadow), `ProposalPipeline`, `Agent`, `AgentWorker`, `Workflow`, `MemoryStore`, `RAG`, `MCP`, `eval.EvalSuite`, `replay.TraceLog`, `policy.PolicyPack`, `redact`, `connector.ExternalConnector` |
| **L2 — FDE Delivery Kit** | Customer-schema onboarding, human-in-the-loop mutations, and delivery gates | `ops/business` (`EntitySpec`), `ops/actions` (outbox writes), `ops/approval_api` & `ops/approval_store`, `ops/trigger`, `zmodu scaffold --sql --with-agent`, `zmodu ai audit`, `zmodu doctor` / `harden` / `ci` |
| **L3 — Domain Packs** (`src/ai/ops/`) | Replaceable reference operational skills | `kpi`, `alerts`, `recon`, `refund`, `ticket`, `sla`, `notify` |

> L1 does not depend on L2 or L3. Treat L3 (`src/ai/ops/`) as replaceable reference implementations for your own domain rather than core infrastructure.

## Enforced Import Rules (`src/test/AiBoundary.zig`)

`src/test/AiBoundary.zig` enforces two directional import rules on every `zig build test` run:

1. **Core never imports `src/ai/`**: No file under `src/{core,api,data,sqlx,http,security,messaging,runtime}` may `@import` any file in `src/ai/`. The single top-level re-export in `src/root.zig` is the only entry point.
2. **`src/ai/` only imports domain seams**: Files inside `src/ai/` may only import approved domain barrels and seams:
   - `data.zig` (never `sqlx/sqlx.zig` or `persistence/backends/**` directly; both baselines are frozen at `0`)
   - `http.zig` and `http/Sse.zig`
   - `runtime.zig` (used by `src/ai/agent_worker.zig` to run an `Agent` as a runtime worker)
   - `core/`, `messaging/`, `scheduler/`, `resilience/`, `tracing/`, `redis/`, `api/`, `security/`, `test/`

```zig
// Disallowed in src/ai/:
// const sqlx = @import("../sqlx/sqlx.zig");

// Required: import through the domain barrel
const data = @import("../data.zig");
```

Any new import outside the allowlist in `src/test/AiBoundary.zig` fails the test suite with `error.AiBoundaryViolation`.
