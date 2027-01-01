# Upgrading

Version-by-version notes for zmodu changes that stop compilation or change behaviour.

## Find the versions that affect you

Every entry carries a **Breaking?** marker.

| Marker | Meaning | Action |
|---|---|---|
| **Compile error** | A type or signature changed | Apply the entry's one-line fix |
| **Behaviour change** | Compiles, behaves differently | Confirm your usage is outside the described range |
| **Non-breaking** | Bug fix or added capability | Usually nothing |

Upgrading from an old 0.x release: read Deprecated aliases and the removal plan first. Deprecated aliases are removed no earlier than 1.0, so no 0.x upgrade requires a rename.

The full change history is in [CHANGELOG.md](../../CHANGELOG.md); this file records only changes that need action.

```bash
zig build test                          # framework self-test; keep the default -Ddb=all
bash scripts/check-production.sh        # layering gate (bare catches, envelope leaks)
zmodu ci                                # app: build + fmt + verify + audit + deadcode + doctor + harden
```

## Deprecated aliases and the removal plan

Deprecated aliases are removed no earlier than 1.0. The release that removes them is announced here and in that version's entry; nothing is deleted silently.

| Deprecated | Current name | Removal |
|---|---|---|
| `ctx.paramPath` | `ctx.nestedParam` | No earlier than 1.0 |
| `zmodu.startAll` | `Application.start()` | No earlier than 1.0 |
| `zmodu.stopAll` | `Application.stop()` | No earlier than 1.0 |
| `zmodu.http.http_server` | `http.Server` | No earlier than 1.0 |
| `ctx.sendSuccess` | `ctx.json` (200, data) — the `{code,msg,data}` envelope is no longer added | No earlier than 1.0 |
| `ctx.sendFail` | `ctx.json` (status, body) | No earlier than 1.0 |
| `ctx.sendPageResult` | `ctx.json` (200, body) — build the paging shape yourself | No earlier than 1.0 |
| `ctx.sendJsonItems` | `ctx.json` (200, body) | No earlier than 1.0 |
| `RateLimiter.acquire` | `RateLimiter.tryAcquire` (same meaning; it never waited) | No earlier than 1.0 |

### Near-identical names that are not deprecated

`param` → `paramPath` → `nestedParam` reads like three renames; it is one rename plus one synonym.
- `ctx.param` — current name, not deprecated; reads route placeholders (`/orders/{id}`). `ctx.pathParam` is a synonym added in v0.15.38. Both are supported API.
- `ctx.paramPath` — the only deprecated name in this chain. Renamed to `ctx.nestedParam` in v0.15.46 because it reads dotted paths from form/query (`filter.tags`), never route parameters. Removed no earlier than 1.0.
- Synonymous additions without a removal plan: `ctx.jsonValue` (= `jsonStruct`, v0.15.38) and `http.csrf()` (= `csrfWith(.{})`, v0.33.3).

A name is deprecated when it is in the table above **and** carries a `DEPRECATED` marker in code; `src/test/ApiFreeze.zig` checks both. A name with neither has no removal plan.

### Names removed during 0.x

Some names left before 1.0 because keeping them was worse: they never worked, were never exported, or would have silently changed meaning. Each is recorded in its version entry: `ScheduledTask.TaskScheduler` (0.15.1, a placeholder), `Runtime.cancelTimer(id) bool` (v0.28.0, `bool` could no longer report a pending timer), `sqlx.hasUnboundedPgReads` (v0.39.6, unbounded reads no longer exist), and `TransactionalEvent` / `src/persistence/Database.zig` (never exported from `root.zig`).

### File-level deprecation banners

Two files carry a whole-file `DEPRECATED` banner. They are neither table rows (no consumer-writable old name remains) nor removals (the file still exists).
- `src/extensions.zig` — the `zmodu.extensions` namespace is gone from the top level; the file is a type-alias shim reachable only as `@import("zmodu/src/extensions.zig")`, an internal path.
- `src/validation/Validator.zig` — the banner says "removed in v1.0". The file is aliases only (`pub const <name> = <home>.<name>;`), with no `pub fn`. Canonical homes: `src/validation/FieldRules.zig` for the rule shape, `src/validation/FieldValidation.zig` for the engine (`validateStruct`, `validateStructCollect`, violations, `MessageHook`, scalar checks). `http.FieldRules`, `http.validateRequest` and `http.extractJsonValidated` import the homes directly.

The gate pins the banner to the first 1500 bytes, checks the replacement paths resolve, checks `http.FieldRules` is the same type as `validation/FieldRules.zig`, and checks every `validateStruct*` declaration lives in `validation/FieldValidation.zig` while the deprecated file keeps one alias per spelling and no function bodies. Both files are still imported by the compile gate in `src/tests.zig`.

### Removed

`Simplified` is not in the table: "no earlier than 1.0" is a promise about aliases that still exist, so a deleted name recorded that way would read as available.
- `zmodu.App` / `zmodu.ModuleImpl` — removed from `src/root.zig` in commit `557190a` (2026-05-12, "…+ Simplified removal"). Replacement: `Application` (`zmodu.builder(...).build(.{...})`). The Before section of [`API-MIGRATION.md`](../archive/status/API-MIGRATION.md) no longer compiles; it only documents what old code did. The implementation remains in `src/api/Simplified.zig`, reachable only as `@import("zmodu/src/api/Simplified.zig")`. `src/test/ApiFreeze.zig` pins both names as absent from the root.
- `zmodu.extensions` — the whole namespace, including `zmodu.extensions.HttpServer` and `zmodu.extensions.ModuleTestContext`. No commit or tag records the removal; the written evidence is `CHANGELOG.md` `[0.15.0]` (2026-08-01), which already lists `zmodu.ModuleTestContext` as a `root.zig` export. `@hasDecl(zmodu, "extensions")` is false. Replacements: `HttpServer` → `zmodu.http.Server`, `HttpContext` → `zmodu.http.Context`, `SqlxClient` → `zmodu.data.sqlx.Client`, `Orm` → `zmodu.data.orm.Orm`, `RedisClient` → `zmodu.data.redis.Redis`. `src/extensions.zig` still holds these aliases; its banner says "This file will be removed in v1.0".

### Adding a deprecation

All three, in one change: mark the declaration `DEPRECATED` and name the replacement; add a table row with the removal column filled; point that version's entry back here. `src/test/ApiFreeze.zig` fails on a row without a gate, a gate without a row, an empty removal column, or a target that no longer resolves.

### `RouteGroup` and `Server.group` are removed

Runtime registration uses `Scoped`; declarative routes use `routes`:

```zig
pub const routes = [_]http.RouteSpec(State){
    .{ .method = .GET, .path = "{id}", .handler = get, .meta = .{ .auth = .jwt } },
};
// Mount: router.scope("/api").mountAll(.{ .{ .Mod = OrderApi, .state = &st } })
// Runtime registration (plugins, admin panels, SSE): scope.get / scope.post / scope.ws
```

Migration is mechanical; method names are unchanged: `server.group("/api")` → `router.scope("/api")`, and `get/post/put/delete/patch/head/options`, `use` and `ws` keep their names.

The difference is metadata. `RouteMeta` keeps auth, permission, roles and OpenAPI in the same comptime table as the handler, duplicate paths fail before `finish()`, and `Testkit.auditAuthCoverage` can audit them. `Scoped` routes are **not** in the catalog: permission gates, OpenAPI and auth-coverage audits cannot see them; use `routes` / `ws_routes` / `sse_routes` when you need those. Framework-internal registration goes through `src/api/RouteRegistrar.zig`, which is not exported from `http.zig`.

## Zig 0.17 toolchain migration checklist

Errors your own application code hits after moving to Zig 0.17. Search for the compiler message and apply the fix.

| Compile error (keyword) | Fix | Note |
|---|---|---|
| `no member named 'allocPrint'` / `'allocPrintSentinel'` | `std.fmt.allocPrint(a, fmt, args)` → `a.print(fmt, args)` (returns `!void`); `allocPrintSentinel` → `a.printSentinel(fmt, args, sentinel)` | Or `std.Io.Writer.fixed` plus `print` |
| `no member named 'builtin' in 'std'` | `std.builtin.…` → `std.lang.…` (`Type`, `SourceLocation`, `CallingConvention`) | Type is unchanged |
| `no member named 'os'/'cpu'/'abi'/'object_format'` | `@import("builtin").os` → `builtin.target.os`, `cpu` → `target.cpu`, `abi` → `target.abi`, `object_format` → `target.ofmt` | Old names removed in 0.18.0 |
| `no member named 'DebugAllocator'` | `std.heap.SafeAllocator` | Same semantics, stricter leak detection |
| `hasDecl` (function form) | `@hasDecl` | Function form removed in 0.17 |
| `trimRight` / `trimLeft` | `trimEnd` / `trimStart` | Rename only |
| `@intFromEnum` / `@enumFromInt` | `@backingInt` / `@fromBackingInt` | `zig fmt` migrates most; `@fromBackingInt` needs the exact backing type |

Removed outright in 0.17 — compile errors, not deprecation warnings:

| Removed | Replacement |
|---|---|
| `std.Thread.sleep` / `std.Thread.Mutex` / `std.Thread.WaitGroup` | Busy loop or `std.Io.sleep` / `std.Io.Mutex` (`lock(io)`, `unlock(io)`) / `std.Io.Group` |
| `std.time.timestamp` / `milliTimestamp` / `microTimestamp` / `nanoTimestamp` | `Time.monotonicNowSeconds` / `Time.monotonicNowMilliseconds` for durations; `Time.wallClockSeconds(io)` / `Time.wallClockMilliseconds(io)` for stored timestamps (the wall clock can move backwards) |
| `std.os.getpid` | `@intFromPtr(&seed)` for a pid-shaped value; entropy comes from `std.Io.randomSecure` |
| `std.fs.cwd()` / `std.fs.File` | `std.Io.Dir.cwd(io)` / `std.Io.File`; `file.writeAll(data)` → `file.writeStreamingAll(io, data)` |
| `ArrayList(T).init(alloc)` | `ArrayList(T).empty` plus an allocator on every method |
| `file.reader()` / `buf.writer(allocator)` | `allocPrint` + `appendSlice`, or `std.Io.Writer` |

The full removed list for framework contributors, including POSIX signals and `crc.Crc32Iscsi`, is in [AGENTS.md](../../AGENTS.md) under "Zig 0.17.0 — what's REMOVED".

## v0.47.0 之后（未发布批次）

1. **zent 锁定 v1.2.1 → v1.3.0（依赖升级，代码 API 非破坏）**：`adapters/zent` 与两个 zent 示例统一 pin 到 zent `v1.3.0`（`38d5107`），`zmodu zent` CLI 提示同步。消费方重新 pin 后需删 `.zig-cache` 与 `zig-pkg/`。虽然 API 不破坏，v1.3.0 修掉了旧 `render` + `withClause` 在 PG 上 `$1` 撞号的风险并明确 `.Sensitive()` 不会脱敏 `std.json`/`jsonStruct`，因此 `context --json` 规则卡、`SKILL.md`/`AGENTS.md` SQL 决策卡与 `rule_docs` 的 AI 指引更新为：裸 SQL 组合 scope 优先 `renderScoped`（或 `renderArgs`），实体转纯 DTO 用 `zent.dto.dupeRow`，含 `Sensitive` 字段实体用 `toMaskedJson`，查 schema 用 `export-schema -- --search/--table` 小查。
1. **编码 skill 只写单一主目录 `.agents/skills/`（行为变化）**：`zmodu new` 与 `zmodu scaffold` 不再生成 `.claude/skills/` 或 `.cursor/skills/` 镜像目录；框架仓库本身也只保留 `.agents/skills/zmodu/`。旧项目里已生成的 `.claude`/`.cursor` 目录不会被自动删除，不依赖它们的 agent 直接读 `.agents/skills/` 即可；如继续使用只扫旧目录的客户端，手工复制一次 `.agents/skills` 即可。
3. **`zmodu ci` 默认执行 `zig build test`（行为变化）**：一键门禁从 7 步变为 8 步（`build` → `fmt` → `test` → `verify` → `audit` → `deadcode` → `doctor` → `harden`）。单测失败会让 `zmodu ci` 失败（以前只编译不跑测试）；没有 `test` step 的项目自动记为 skipped 不判失败；确需跳过的显式传 `--skip-tests`（输出与 JSON 中标明 `tests: skipped`）。编译/测试失败日志完整写 `.zmodu/ci-build.log` / `ci-test.log`，stdout 只打印限流摘要；新增 `--json` 精简输出。
4. **`zmodu audit` 分层覆盖与新规则（行为收紧 + 新增非阻断提示）**：`b16`/`b18`/`b12` 现覆盖 `service_*.zig` / `persistence_*.zig` 分片文件；`b16` 识别领域前缀写方法（`createOrder`/`updateOrderStatus`）与 zent `.Save()`/`.SaveOne()`，函数参数带 `tx:` 视为已在事务内豁免。新增阻断规则 **b32**（带租户列的表按 ID 读写缺租户谓词，进 baseline，支持 `// tenant: global` 豁免）；新增非阻断 warning advisory **b33**（硬编码租户 1 兜底）、**b34**（`.auth = .jwt` 路由未声明 `.permission`）、**b35**（`ctx.jsonStruct` 的 `.{ ... }` 字段里疑似裸实体变量）——advisory 不进 baseline、不影响 `ci`/`audit` 退出码。b22 在超管守卫函数内或纯目标参数场景降为 warning。b3 格式函数参数默认豁免（可用 `rules.b3.allow_format_literals: false` 关闭）。
5. **生成 skill 主卡与模板按项目栈匹配**：`zmodu new`/`scaffold` 生成的 `.agents/skills/zmodu/SKILL.md` 与 `AGENTS.md` SQL 主卡改为按 `src/` 实际使用的数据栈生成（zent 项目主卡不再写死 sqlx）。路由 golden、Handler shape 与 API 骨架统一写成 `.meta = .{ .auth = .jwt, .permission = "..." }`。框架仓库的编码 skill 只保留在单一目录 `.agents/skills/`（不再同步 `.claude`/`.cursor` 副本）。

2. **`zmodu audit` baseline 与规则参数（向后兼容）**：baseline 写入 `"hash"` 做内容指纹二级匹配（旧无 `hash` 文件仍按行号精确匹配），新增 `--new-only` / `--files`；`.zmodu/rules.json` 的 `rules` 支持 `enabled`、`severity: "warn"` 与 `b3.allow_format_literals`（默认 `true`，b3 新增豁免 PG 格式函数固定格式串，b27/b28 多行 `errdefer` 块视为合规——存量项目重跑 audit 时这些误报会从新增列表消失，属误报收敛）。新增 `zmodu check-sql`（离线占位符检查）、`zmodu explain-rule` / MCP `zmodu_explain_rule`（规则解释）、`zmodu check` / MCP `zmodu_check`（增量聚合门禁）与 MCP `zmodu_context`。

## v0.44.0

安全审计修复（破坏性：部分，见下）。

- **行为收紧：`db.query` 在租户上下文下一律拒绝**（`error.TenantScopeUnavailable`）。旧的 `WHERE <tenant_col> = ?` 外层包裹会被模型写的 SELECT 别名绕过（`SELECT 1 AS tenant_id FROM other_table`），因此不再包裹、直接拒绝。`BusinessSkillsConfig.db_query_tenant_column` 保留以免破坏编译，但已被忽略。改法：租户数据走 `entity.lookup` / `entity.list`（在注册的 `tenant_column` 上过滤）。非租户上下文的 `db.query` 行为不变。
- **行为收紧：幂等键按调用方作用域隔离**（`http.idempotencyMiddleware`）。存储键为 `tenant | user | method | path | Idempotency-Key`，另一用户或另一路由拿到同一个 key 不再复用响应。只缓存 2xx 响应（4xx/5xx 可重试）。同一 key 的并发重复请求返回 409，不再二次执行业务。手动路径 `wrapContextWithIdempotency` / `recordIdempotencyResponse` 不做作用域处理，调用方需自行加前缀。
- **JWT 配置收紧**：`jwt_secret` 为空时签发与验签都返回 `error.EmptySigningSecret`（空密钥的 HMAC 任何人可算）。`kid` 为空、或在没有 keyring 的模块里出现 `kid`，返回 `error.UnknownKeyId`（此前回落到默认密钥）。`verifyToken` 错误集新增 `EmptySigningSecret`，`ErrorSetSnapshot` 上限 22 → 23。
- **认证限速改为按客户端精确窗口**（`security.authRateLimitMiddleware`）。旧实现是 token bucket 且全局共享：5 次/60 秒实际放行约 65 次，且一个客户端能锁住所有人。新实现按 TCP 对端地址分桶，窗口内精确放行 `max_attempts` 次；`Retry-After` 为窗口长度。新增 `authRateLimitKeyedMiddleware(allocator, max, window, keyFn)` 可自定义客户端键。**HTTP/2 与 Reactor 路径的 `Context` 没有对端地址，这些请求仍共享一个桶**，需要按客户端限速时请传 `keyFn`（例如来自受信代理的客户端 IP）。
- **web4 路径门禁**（`x402Middleware` / `didAuthMiddleware` 的 `path_prefix`）：比较前折叠重复的 `/`。此前 `//api/paid` 会绕过 402/401 门禁，而路由仍会分发到受保护的处理器。
- **上传内容嗅探**（`UploadGuard.sniff`）：主动内容标记（`<svg` / `<script` 等）在整个 payload 中搜索，不再只看前 1 KiB；忽略 NUL 字节，UTF-16 LE/BE（带或不带 BOM）的 SVG/HTML 同样被拒绝。
- **行为收紧：`EntitySpec` 缺 `tenant_column` 对租户调用 fail-closed**（`src/ai/ops/business.zig`、`src/ai/ops/actions.zig`）。此前租户作用域调用 `entity.lookup` / `entity.list` / `entity.create` / `entity.update` 时，若实体忘记填 `tenant_column` 会静默跳过租户过滤。现默认返回 `error.TenantScopeUnavailable`；若该表确为全局字典/共享表，请显式配置 `.shared_across_tenants = true`。
- **行为收紧：MCP `tools/call` 同样受 `ToolFilter` 约束**（`src/ai/mcp.zig`）。此前只有 `tools/list` 按 `allowlist` / `permissions` 过滤，被隐藏的工具仍可直接调用。现在被隐藏的工具返回 `ToolNotFound`（与不存在的工具一致）。若你的会话依赖"只过滤列表、不过滤调用"的旧行为，请把需要的工具加入 `allowlist`，或在 `permissions` 中授予其 `required_permission`。新增 `handleToolCallFiltered(registry, ctx, params, filter)`；旧的 `handleToolCall` 保持不过滤。
- **WebSocket 握手默认执行同源 `Origin` 校验**（`Server.Config.ws_allowed_origins` / `ws_require_origin`）。握手请求携带 `Origin` 头且未配置 `ws_allowed_origins` 时，现要求 `Origin` 为合法 `http(s)` 来源且与请求 `Host` 同源，否则在发送 101 与调用 `on_connect` 前返回 `403 Forbidden`。前后端分域部署的浏览器 WebSocket 客户端请配置 `.ws_allowed_origins = &.{"https://your-ui.example.com"}`（或显式 `"*"`）；不带 `Origin` 的非浏览器客户端默认不受影响（需强制时设 `.ws_require_origin = true`）。
- **FDE 轨迹导出 fail-closed**（`ai.replay.TraceLog.renderJsonl`）：溢出、截断或未 `finishRun` 的轨迹不再导出 JSONL，返回 `error.TraceOverflow` / `error.TraceTruncated` / `error.IncompleteTrace`。此前可以导出后再 `parseJsonl`，签收路径看不到溢出标记。handler 失败的工具现在计入 `called_tools` / `must_call`。
- **FDE 静态扫描收紧**（`zmodu ai audit`）：`.guard = null`、其它结构体上的 `.guard`、无法读取的 `*.zig`、类型别名构造和带类型的 `.{ ... }` Agent 初始化现在是阻断项。`std.mem.zeroes(Agent)` / `std.mem.zeroInit(Agent, ...)` 与返回 `Agent` / `!Agent` 的工厂里无 `.guard` 的 `return .{ ... }` 同样阻断。
- **FDE 空评测套件**（`ai.eval.EvalReport.allPassed`）：0 个用例不再视为全部通过。
- **FDE 审计快照**（`ai.replay.fromAuditSnapshot`）：缺少 `run_finish` 的快照返回 `error.IncompleteTrace`。
- **FDE 评测停机原因**（`AgentResult.max_steps_exceeded` / `EvalTrace.fromAgentResult`）：达到 `max_steps` 时结果带该标志；答案碰巧等于 `"Agent stopped: max_steps exceeded"` 不再被标成 `max_steps`。
- **FDE 轨迹字段上限**（`ai.replay.max_text_len`）：goal/answer 上限 4 KiB → 32 KiB。此前超过 4 KiB 的正常答案会被标截断，签收失败。
- **`EntitySpec.readable`**：非空时 `entity.lookup` / `entity.list` 只返回这些列，且 `entity.list` 过滤列必须在名单、主键或租户列中。空切片保持旧的 `SELECT *`。Day-1 `--with-agent` 会生成非密钥列名单。
- **行为收紧：租户表 lookup/list 缺租户 fail-closed**（`src/ai/ops/business.zig`）。`EntitySpec.tenant_column` 已设置时，`SkillContext.tenant_id` 为 `null`、`0` 或负数返回 `error.TenantRequired`，不再扫全表。跨租户管理读取请显式按租户调用，或不要声明 `tenant_column` 且仅在无租户上下文下使用。
- **行为收紧：写路径拒绝租户 `0` 与负数**（`src/ai/ops/actions.zig`）。`entity.create` / `entity.update` 在声明了 `tenant_column` 时，租户 `<= 0` 与缺失一样返回 `error.TenantRequired`。`SkillContext.requireTenant`、`kpi.query`、生成的 `requireTenant` 同样拒绝。
- **行为收紧：`report.generate` 租户与只读**（`src/ai/ops/actions.zig`）。带租户的调用必须给 `ReportSpec.tenant_sql`（单 `?` 绑调用方租户），否则 `error.TenantScopeRequired`。报告 SQL 必须是 `SELECT`/`WITH` 且不含 `;`，否则 `error.ReadOnlyQueryRequired`。无租户上下文的既有报告仍跑 `sql`。
- **行为收紧：`tenant_sql` 必须绑定租户列**（`src/ai/ops/kpi.zig`、`src/ai/ops/actions.zig`）。`kpi.query` / `report.generate` 在租户上下文中要求 `tenant_sql` 含 `{tenant_column} = ?`（默认 `tenant_id`；其它列名设 `KpiMetric.tenant_column` / `ReportSpec.tenant_column`）。仅有 `?` 但谓词不是租户列时返回 `error.TenantScopeRequired`。与该谓词同一括号深度或更浅层的 `OR`（如 `WHERE 1=1 OR tenant_id = ?`、`WHERE id > 0 OR id IN (SELECT … WHERE tenant_id = ?)`）、`NOT tenant_id = ?`，以及 `UNION` / `INTERSECT` / `EXCEPT` 同样拒绝。`EXISTS (SELECT … WHERE tenant_id = ?)` 与 `IN (SELECT … WHERE tenant_id = ?)` 也拒绝，因为绑定不过滤外层行。`FROM vault, orders WHERE orders.tenant_id = ?` 与 `JOIN ... WHERE orders.tenant_id = ?` 同样拒绝。多表 `tenant_sql` 一律拒绝，即使驱动表写了 `vault.tenant_id = ?`。`tenant_id = ? AND (a OR b)` 与 `WHERE (tenant_id = ?)` 仍可用，但 FROM 只能有一张表。
- **行为收紧：轨迹 decision/outcome 与身份一致**（`src/ai/replay.zig`）。`parseJsonl` 拒绝把 denied 记成 executed，以及 tool/finish 的 tenant_id/user_id 与 `run_start` 不一致。
- **行为收紧：`Agent.run` 拒绝非正 `user_id`**（`src/ai/agent.zig`）。上下文给出 `user_id` 且 `<= 0` 时返回 `error.UserRequired`。未设置 `user_id` 的旧调用保持原样。
- **`zmodu scaffold` 解析收紧**：表级 `CHECK` / `SPATIAL` 不再生成假列；`unique_id` 这类前缀列名会保留。非整数租户列返回 `UnsupportedTenantColumn`。`--tenant-column` 若为 Zig 关键字，生成代码使用 `@\"…\"` 字段访问。`opaque` / `align` 列同样加引号。列清单注释、`DEFAULT`/`COMMENT` 字符串、`INDEX … USING BTREE`、SQLite `AS (expr)` generated 列按真实列解析。`CREATE TABLE … AS SELECT` 返回 `CreateTableAsSelectUnsupported`。SQLite `--from-db` 按行读取表名。`CHARACTER NOT NULL` 保持非空；字符串 / dollar quote 内的 `CREATE TABLE` 不生成模块；`NOT` 换行 `NULL` 仍非空；MySQL `\'` 默认值保留该列。SQLite `--from-db` 复合主键会因多列 PK 拒绝生成。`REFERENCES schema.table (col)` 解析表名和带空格的引用列。`--json-style` 只接受 `snake` 或 `camel`。带密钥列的生成 CRUD 在 list/get/create 响应中省略这些列。`PRIMARY KEY (col ASC, …)` 按复合主键拒绝生成。`--name` / `--out` 等旗标的值若以 `-` 开头则直接失败。分组模块 `test_api.sh` 改为打去掉公共前缀后的路径（如 `/shop/order/order/create`）。`--with-agent` 把请求上的 `permissions` 传给技能调度。
- **行为收紧：`command.execute` 绑定调用方租户**（`src/ai/ops/actions.zig`）。`SkillContext.tenant_id` 有值时写入 `event_outbox.tenant_id`，信封带同一租户，并把 payload 对象里的 `data.tenant_id` 覆写成该租户；租户 `<= 0` 返回 `error.TenantRequired`。无租户上下文的调用仍写未作用域 outbox 行。
- **行为收紧：`RefundFlow` 写出调用方租户**（`src/ai/ops/refund.zig`）。`run` 在正数租户下写入 `event_outbox.tenant_id`。`compensate` 签名改为 `compensate(allocator, tenant_id, order_id, amount)`，使用调用方传入的租户。租户 `<= 0` 返回 `error.TenantRequired`。
- **`AgentWorker` 权限码**：`ai.agent_worker.post` 仍然不带 `SkillContext.permissions`。webhook / cron 若要跑 `command.execute` 等权限门控技能，改用 `postWithPermissions`。
- **行为收紧：`notification.send` 空白名单拒绝投递**（`src/ai/ops/notify.zig`）。`NotificationCtx.allowed` 为空时返回 `error.ChannelNotAllowed`。请把模型可发的通道名写进 `allowed`。
- **行为收紧：`TicketFlow` 租户上下文**（`src/ai/ops/ticket.zig`）。`SkillContext.tenant_id` 为正数时，每条 `context_queries` 必须含 `tenant_id = ?`，并由 TicketFlow 绑定该租户；否则返回 `error.TenantScopeRequired`。outbox 行写入同一租户。无租户上下文的调用仍跑原来的 SQL。
- **`zmodu scaffold` 再收紧**：默认租户列与表上的 `app_id`/`tenant_id` 不一致时拒绝生成。`CREATE TABLE ... LIKE`、`ALTER TABLE`、剥 schema 后的重名表直接失败。缺失的 SQLite `--from-db` 路径返回 `DatabaseFileMissing`。`PRIMARY KEY USING BTREE (col)` 会按主键解析。`CREATE TABLE ... PARTITION OF` 返回 `PartitionOfUnsupported`。`zmodu health` 的 `--out` / `--module` 不再吞掉下一个旗标。SQLite 列默认值里的 `|` 不再把后续列误判成主键。表级单列 `UNIQUE (col)` 会标 unique。`pin_code` / `cvv2` / `cvc` 从公开响应和 agent `readable` 去掉。SQLite `--from-db` 会把单列 UNIQUE 标到该列。未闭合 `CREATE TABLE` 直接失败；闭合语句仍解析列。双引号默认值里的 `|` 不再误判主键。带方括号的 IPv6 DSN 主机不再被拆成 `[`。生成 CRUD `pageSize` 上限 100。`PRIMARY KEY USING` 可跨 CRLF / 注释 / 带引号方法。PK-only 表的 `test_api.sh` 不再 POST 假 `tenant_id`。生成 Agent/Chat 入口改读 `AI_BASE_URL`。`zmodu add` 不再生成 `ext/`。Postgres / MySQL `--from-db` 跳过 VIEW 与 generated 列，并标记单列 UNIQUE。`--with-aichat` / `--with-web4` / `--with-websocket` 列表接口同样 clamp `pageSize`。`--sql` 把客户 DDL 写到项目根 `schema.sql`。租户 create/update JSON 可以省略租户列。Agent 运行历史要求用户身份，并按调用方 `user_id` 过滤，同一租户的其他用户读不到别人的运行记录。`--with-agent` 的运行历史处理器不再生成会触发 `pointless discard` 的 `_ = uid`。AI Chat 消息按会话过滤。IM 会话按参与者过滤，读消息要求成员身份。AI Chat 会话按 `user_id` 隔离，发送和删除也要求会话属于调用方。IM 发送要求成员身份。MySQL `--from-db` 不再把 `DEFAULT_GENERATED` 当成生成列丢掉。DSN 非法端口、查询串和缺库名的 `host:port` 按字面解析。`CREATE UNIQUE INDEX` 可写在 `CREATE TABLE` 之前。残缺 `CREATE TABLE IF` 与无列清单表直接失败。若干子命令的 `--out` / `--dir` 不再吞掉下一个旗标。SQLite 迁移对无法原地执行的列变更只写注释。`zmodu diff` 会报告 `DEFAULT` 字面量变化。无列清单的 `CREATE TABLE` 失败时进程不再因二次释放崩溃。带 `--sql` 的 `--with-aichat` / `--with-websocket` / `--with-agent` 会把模块表追加进项目根 `schema.sql`。`--from-db` 即使用户没有 `--sql`，也会写出含可选模块表的 `schema.sql`。AI Chat 多轮上下文按会话查询。`zmodu orm --out` 等旗标不再把 `--json` 当成目录。`zmodu life evolve --json` 直接失败。MCP 模块生成尊重 `output_dir`；MCP scaffold 的 `orm_backend=zent` 不再被静默忽略。`zmodu doctor --allow` / `--allow-domain` 与 `zmodu audit --base-modules` 的值若以 `-` 开头则直接失败。AI Chat 发送路径改为 `recallBlockAlloc`，租户或用户 `<= 0` 时不注入记忆。AI Chat 配额按调用方租户记账。`--from-db` 的可选模块表跟随方言。`--with-web4` 写出身份与发票表。`zmodu market --catalog` / `--index` / `--dir` 的值若以 `-` 开头则直接失败。IM 模块增加创建会话接口；发送仍要求调用方是成员。WS 入站文本帧会按连接身份写入并推送，不再静默丢弃。IM 发送 JSON 可以省略时间戳和 `from_user_id`。`--with-aichat` 会接入 `MemoryStore` 并记住上一句。可选模块写入墙钟时间戳。AI Chat 上下文按时间正序，不再重复当前用户句。IM 发送更新会话预览。CRUD JSON 可以省略 `created_at` / `updated_at`。`--with-agent` 的运行历史处理器不再生成会触发 `pointless discard` 的 `_ = uid`。
- **行为收紧：租户 scoped SQL 拒绝 JOIN**（`src/ai/ops/business.zig`）。`kpi.query` / `report.generate` / `TicketFlow` 的 `tenant_sql` 必须是单表，并且含 `{tenant_column} = ?`。带 `JOIN` 或逗号连接的语句返回 `error.TenantScopeRequired`。嵌套 `SELECT`、以 `WITH` 开头的 CTE、`STRAIGHT_JOIN` 同样拒绝。租户谓词必须写在 `WHERE` 子句，`HAVING tenant_id = ?` 不再算作已绑定。
- **行为收紧：租户 Agent 必须提供 scoped retriever**（`src/ai/agent.zig`）。正数租户下 retriever 若无 `retrieveScopedFn`，`Agent.run` 返回 `error.UnscopedRetriever`。`KeywordRetriever.asRetriever()` 没有该回调，租户 Agent 不能再用它做跨文档检索。
- **FDE 轨迹 / 脱敏**：`hook_denied` 不再计入 `guard_denials`（hook 拒绝不是 guard 决策）。`ai.redact` 额外替换 `ASIA` 开头的 AWS 临时访问密钥。
- **检索 / 记忆身份**：`Scope.scoped` 与 `recallBlockAlloc` 拒绝租户或用户 `<= 0`（含审计哨兵 `-1`）。
- **行为收紧：HTTPS 未知方法不再改写成 GET**（`src/http/HttpClient.zig`）。`FOO` 等未识别方法返回 `error.UnsupportedMethod`。
- **行为收紧：连接器方法与鉴权成对**（`src/ai/connector.zig`）。未知方法返回 `error.InvalidMethod`；只配 `auth_header` 或只配 `auth_value` 返回 `error.InvalidHeader`。相对路径中的 `..` 段返回 `error.InvalidPath`。
- **`--with-agent` 脚手架**：生成路由权限改为 `agent:run`（旧值 `admin|agent` 在 `.mode = .rbac` 下对不上 `system:*`，管理员也会 403）。`--with-auth` 的 admin 角色会带上 `agent:run`。请执行生成的 `src/modules/ai/agent/schema.sql`，否则运行记录表不存在。`POST /admin-api/ai/agent/run` 优先读 JSON body 的 `goal`，query `goal` 仍可用。生成处理器拒绝租户 `0`，以及非数字或非正的 JWT `sub`。`ai_agent_run` 写入失败会返回插入错误。`--sql` 生成的 `schema.sql` 默认 SQLite；`--from-db postgresql://` / `mysql://` 分别生成 `BIGSERIAL` / `AUTO_INCREMENT`。Day-1 `readable` 会去掉 camelCase 密钥列（如 `apiKey`、`SecretKey`）以及 `passwd` / `pwd` / `ssn`。
- **FDE 静态扫描**：`allow_private_ips` 只要不是可证明的 `false`（含 `enabled` 这类标识符）即为阻断项。仅出现 `ProposalPipeline` 名字、或其它结构体上的 `.trace`，不再压掉 enforce 无审批 / shadow 缺 trace 的 warning。`allow_private_ips == true` 比较不再误报；`@import("zmodu").ai.Agent` 别名无 guard 仍阻断。
- **`zmodu scaffold`**：`CREATE TABLE IF NOT EXISTS` 会生成对应模块。`--from-db` 不再把 `ai_agent_run` / `ai_agent_step` 生成成业务 CRUD。`sqlite:///绝对路径` 保留开头的 `/`。`--with-auth` 生成的业务路由带 `system:read` / `system:write`；已有项目需重新 scaffold 或手工补 `.permission`。字符串主键改为 `?id=` query。`test_api.sh` 的 BASE 改为 `/admin-api`。Postgres `--from-db` 使用 DSN 密码（`PGPASSWORD`）；MySQL `--sql --from-db` 导入会带上 `-p`。无主键或复合主键表现在直接失败（`UnsupportedPrimaryKey`），请改成单列主键后再生成。`--json-style camel` 的写入接口接受 camelCase 字段名。ORM `insert` 会把自增主键写回 `sql_primary_key` 声明的字段，不再只写 `id`。
- **连接器 IPv6 私网分类**：`::ffff:0:x`、`64:ff9b:1::/48`、Teredo 嵌入私网、ISATAP 私网、`fec0::/10`、IPv6 组播在 `allow_private_ips = false` 时拒绝。IPv4 组播 `224.0.0.0/4`、保留段 `240.0.0.0/4`、广播和 `192.0.2.0/24` 同样拒绝。
- **只读 SELECT 再收紧**：`db.query` 拒绝 `writefile` / `dblink` / `sqlite_dbpage` / `pg_ls_logdir` / `table_to_xml` / `lo_read` / `pg_ls_tmpdir` / `pg_read_server_files` 等带副作用或可读库页的函数。
- **行为变化：SQLite BLOB 按字节扫描**（`src/sqlx/sqlx.zig`）。此前 BLOB 列读成 SQL NULL；现在解码为字节串。依赖“BLOB 看起来像缺失”的扫描会读到内容。
- **`--with-auth` 生成 CRUD 按 `user_id` 隔离**：表有整数 `user_id` 且它不是租户列时，非 `system:admin` 只能读写自己的行。请重新 scaffold，或手工补 `requireCaller` / `list…ByTenantAndUser`。没有 `user_id` 的表保持租户内共享。
- **`zmodu saas` 拒绝无法编译的模型**：重复字段/实体名、Zig 关键字租户列、内置列名直接失败。`date` 字段改为 `INTEGER`。已生成项目若依赖旧的 `TEXT` 日期列，需要重建表。实体含整数 `user_id` 时，非 `system:admin` 调用方只能访问自己的行；请重新生成模块。生成服务的 `listByUser` 排序类型改为 `?zmodu.data.SortSpec`。
- **`zmodu doctor` 拒绝模块目录符号链接**：把模块做成 symlink 不再能跳过架构检查。请改成真实目录。
- **诊断类 outbox 写入调用方租户**：有正数租户上下文时，diagnose / sla / risk / recon / approval / trigger 的 outbox 行带 `tenant_id`。下游若曾按 `tenant_id IS NULL` 消费，需要改过滤条件。
- **`http.CrudApi`**：`get` 现在释放返回实体里的堆字符串。缺租户或租户 `<= 0` 返回 401。`owner_user` 只认权限码 `system:admin`，JWT `roles` 里的同名门户不再当成管理员。自定义 `get` 必须返回由传入 allocator 拥有的字符串。
- **zent 适配器**：`CrudApi` `.attr` 与 `privacyFromCtx` 拒绝租户 / 用户 `<= 0`。
- **`zmodu scaffold` Day-1 harden**：没有 `--with-auth` 的生成路由现在是 `.auth = .public`。有租户列的 create/update 改为绑定 `{Model}Write`，请从 JSON 去掉租户列；未知字段仍会被忽略。没有 `--with-auth` 且表含 `user_id` 时，请求体里的 `user_id` 仍是 `tenant-from-body` 阻断项，生产请用 `--with-auth`，由处理器盖上调用方。
- **`zmodu saas`**：保留表名/列名会加引号。Postgres / MySQL 租户列和时间戳改为 `BIGINT`。可选字段按模型非可选写成 `NOT NULL`。
- **`zmodu harden`**：`org_id` 等租户别名与嵌套写入 DTO 会触发身份扫描。`--with-auth` 且处理器把 `user_id` 盖成调用方时，只含 `user_id` 的写入 DTO 不再失败。

- **租户 SQL 谓词二次收紧**：`tenantSqlBindsColumn` 现在只接受经 `AND`/括号连接到 WHERE 根的 `tenant_column = ?`；`(tenant_id = ? AND 1=1) IS NOT TRUE`、`CASE WHEN tenant_id = ? ...` 等外层反转被拒绝，反斜杠字面量和 MySQL `TABLE` 子查询也直接拒绝。此前这类 `tenant_sql` 会在 `kpi.query` / `report.generate` / `TicketFlow` 中放行。
- **ReconCheck / BusinessAlert 租户上下文**：带 `ctx.tenant_id` 时每条 SQL 必须通过 `tenantSqlBindsColumn`（`tenant_column` 默认 `tenant_id`），并自动绑定调用方 tenant；否则返回 `error.TenantScopeRequired`。此前只给 outbox 标 tenant，查询本身可跨租户。`BusinessAlert` 现在也会校验 SQL 只读。
- **SlaItem 租户字段**：带 `ctx.tenant_id` 的 `SlaTracker.check` 只触发 `tenant_id` 匹配的 item；无 tenant 的 item 对该上下文不可见。请为 per-tenant 调度补齐 `SlaItem.tenant_id`。
- **`zmodu saas` 敏感列**：模型含 `password_hash` / `api_key` 等凭据形字段时，`parseModel` 返回 `error.SensitiveColumnUnsupported`，不再生成会把它们直接序列化给 list/get 的 CRUD。
- **明文 HTTP 响应 framing 收紧**：`HttpClient` 拒绝非法/冲突 `Content-Length`、同时带 `Transfer-Encoding` 和 `Content-Length`、无 framing、CL 后多余字节，以及 chunked 终止块后的残留字节。依赖 close-delimited（无长度响应）的上游需要补 `Content-Length` 或改成明确 chunked。
- **doctor / MCP / harden**：doctor 递归检查 `src/modules`、`src/apps` 下任意层的 symlink（不只顶层）；`zmodu module` 的 name 必须是安全 ASCII Zig 标识符（不能含引号/换行）；`harden` 的 caller 回填豁免只在包含 `bindJson` 的同一个函数内生效。
- **Trace 签收**：共享 `TraceLog` 的 scoped 导出只被自己 identity 的截断/淘汰阻挡（不再全局 poisoned）；签收请使用新增的 `renderJsonlSignedFor` / `renderJsonlSigned` + `parseJsonlSigned`，无签名 API 仅供本地调试。

## v0.43.23

1. **`sqlx.Row.arena` / `Row.rowAllocator()` 移除（编译错误）**：`Row` 不再持有指向 `Rows.arena` 的易悬空自引用指针；需要查询结果同生命周期分配器时请从 `var rows` 调用 `rows.allocator()`。
2. **`ApplicationBuilder.buildUnchecked(modules)`（非破坏）**：Zig 会在编译期分析 `@compileError` 分支，运行期 `bool`（`.withCompileTimeGraphCheck(false)`）无法跳过编译期图校验；动态组装模块集时改调 `b.buildUnchecked(.{...})`（仍保留启动期 `validateModules`）。
3. **无池单连接事务持锁与 `.optional` 权限加载（行为变化）**：`max_open_conns <= 1` 无池模式下 `beginTx` 会在整个事务期间持有 `Client.single_conn_mu` 直至 `commit`/`rollback`（同一线程勿在活跃 `tx` 内再对同一 `Client` 发起非事务查询，会自死锁）；`.optional` 路由携带合法 token 时现会同步调用已配置的权限加载器，与 `.jwt` 行为一致。

## v0.43.21

1. **子域聚合目录（非破坏）**：`Module` 新增可选字段 `aggregate`。默认空。声明了 `domains` 的模块里，模块根目录和 `aggregate` 列出的目录是组合层：这些目录下的 `.zig` 文件只能 import 子域的公开文件或命名接口。子域文件不要 import 组合层。`module.zig` 与 `root.zig` 仍可组合子域内部文件。聚合路径不能与子域 `path` 相同。

## v0.43.20

1. **编码 skill（非破坏）**：框架仓库提供 `.agents/skills/zmodu/`。`zmodu new` 与 `zmodu scaffold` 会把现行编码 skill 写到 `.agents/skills/`、`.cursor/skills/`、`.claude/skills/`，并更新生成的 `AGENTS.md`。已有项目不会自动改写这些文件；需要时重新 scaffold 或手工替换旧的 `registerRoutes` 提示。
2. **性能与安全扫描（非破坏）**：新增 `zmodu harden`。它静态检查应用 `src/` 的生产接线与模块安全写法。阻断项让命令和 `zmodu ci` 以退出码 1 失败；建议项只出现在报告里。没有启动 HTTP 服务的项目，生产接线规则记为 `n/a`。`zmodu ci` 从 6 步变为 7 步。注释不能冒充鉴权安装、`productionProfile` 或 `UploadGuard`。跨行和空格写法的 query 租户、弱熵、超时清零、`Server.init` 仍会失败。超时写成 `@as(u32, 0)` 也会失败。先 `const Rng = std.Random.Xoshiro256` 再 `Rng.init` 同样算弱熵。检测按当前语句看，下一句的租户键或弱熵调用不会记到上一句。`extractMultipartGuarded` 算已校验。`verifyPaymentAllowAll` 是阻断项。路由省略 `.auth` 时默认按 jwt 检查，除非项目设置了 `default_auth = .public`。`extractQuery` 到含 `tenant_id` 或 `user_id` 的结构体，以及 `formValue` / `queryValues` / `queryArray`，按 query 身份读取失败。运行时 `scope.get` 或 `mount` 之后再调用 `productionProfile` 也会失败。`bindJson` / `extractJson` 读到含 `tenant_id` 或 `user_id` 的结构体，记为阻断项 `tenant-from-body`。`Multipart.parse` 没有内容校验、以及把 `request_timeout_ms` 设为 0，同样失败。身份键写成常量再传入 query 读取、`query.get("tenant_id")`、`bindQuery` / `bindForm`，以及用 `parseFromSlice` 解析带身份字段的 `ctx.body`，也会失败。`nestedParam("user.tenant_id")` 和 `paramPath("filter[user_id]")` 同样失败。把 `ctx.body` 解析成 JSON 对象后再读取 `tenant_id`，记为 `tenant-from-body`。从路径读取 `tenant_id` 或 `user_id` 且同一文件没有用已验证身份核对时，记为 `tenant-from-path`。`extractQuery(ctx, []SearchQ)`、`bindJson(*BodyQ)`、类型别名和匿名身份结构体同样失败。点号身份键常量、`form.?.get("tenant_id")`、`params.get("tenant_id")`，以及用 `ctx.body` 的局部变量解析身份结构体，也会失败。身份字段写成 `tenant_id : i64`、`query.contains("tenant_id")`、`extractQueryToken(ctx, "tenant_id")`、query/form/params 局部别名再取身份键，以及默认的 `tenantResolver(.{})`，同样失败。`tenantResolver(.{ .query_keys = &.{} })` 不按 query 租户失败。
3. **子域边界（非破坏）**：`Module` 新增可选字段 `domains`、`allowed_dependencies`、`public`、`publishes`、`listens`。`Subdomain` 增加 `owns` 与 `interfaces`。默认空，旧模块的声明不用改。声明了 `domains` 的模块，启动时校验名称、路径、`allowed` 目标和环；同一 schema 名不能有两个 owner。
4. **跨模块公开面（行为收紧）**：`zmodu doctor` 把打到其他模块非公开文件、或未写入 `dependencies` 的 import 当作失败（退出码 1）。默认公开面是 `service.zig`、`api.zig`、`model.zig`、`events.zig`。`root.zig` 只给 `main` 和测试用；其他模块不要 import 对方的 barrel。跨模块事务从对方 `service.zig` 引用 `Tx`，不要 import `persistence.zig`。`--allow from->to` 只承认缺失的 `dependencies`，私有文件仍然失败。公开文件经局部别名再导出私有文件也会失败。模块根上的公开文件只能 import 子域的公开文件。同模块里只有 `service.zig`、`persistence.zig`、`module.zig`、`root.zig`、`test.zig`、`tests.zig` 可以 import `persistence.zig`。`Module.public` 和子域 `public` 不能列出 `persistence.zig`、`root.zig`、`module.zig`。`@import` 的名字、`(` 和路径之间可以有空格、换行或注释，检查仍然生效。跨行的公开面再导出也会失败。`is_internal = true` 的模块不能被其他模块依赖。库内入口是 `zmodu.modulith.verify`，测试可用 `ModulithTest.verifyProject`。doctor、verify、audit、graph 发现 `src/modules` 与 `src/apps` 下的嵌套 `module.zig`。声明了 `.domains` 的模块按子域路径检查，不要求模块根上的六文件布局。公开文件不能把私有文件整模块再导出；`pub const Tx = @import("persistence.zig").Tx` 这种只再导出一个声明的写法仍然允许。`src/foundation` 这类共享目录只能 import 模块公开面。`--json` 用 `boundaries` 数组报告这些结果。非空 `allowed_dependencies` 在编译期图检查里也会失败。

## v0.43.19

1. **#28 drain 自死锁修复**（非破坏）：批量发送失败改在 `write_lock` 之外记录。
   行为变化：单次发送失败日志由 `err` 降为 `warn`（隔离仍有 `warn`、DLQ 与指标）；
   若有按 `err` 级别抓 `[DistributedEventBus] Failed to send` 的告警，改抓 `warn` 或用
   `zigmodu_cluster_bus_dropped_send_failed_total`。

## v0.43.18

0. **#27 `DistributedEventBus.stop()` 有界收尾**（行为收紧，非破坏）：出站写改为分块 +
   自带时钟（`sockread.writeFullDeadline`）；`stop()` 发布共享截止 `stop_write_grace_ms`
   （默认 2000 ms）。连接 socket 上的 `SO_SNDTIMEO` 现固定为 ≤100 ms 的“片”，真正的 idle 界
   仍是 `outbound_send_timeout_ms`（0=关）。自写 writer 若直接调 `writeFullDeadline`，须先
   `sockread.setSendTimeout(stream, sockread.write_slice_ms)`。
1. **#25 Redis AUTH/SELECT**：`password` / `username` / `db` 在 `connect` 与池新建连接上生效；
   `fromUrl` 解析凭据与 `/db`。失败：`RedisAuthFailed` / `RedisSelectFailed`。
2. **#26 OTLP**：`DistributedTracer.init` 现需 `io`；导出含 attributes/status/events，
   时间戳为 Unix 纪元纳秒（非单调时钟）。
3. **AppSettings Redis ACL + OTLP headers**（非破坏）：`REDIS_USERNAME` / URL user →
   `settings.redis.username`；`toRedis()`；`OTLP_HEADERS` → `headers_csv` +
   `parseOtlpHeadersCsv` → `OtlpExporter.initWith`；`Span.setStatus`。
4. **SpanKind**（非破坏）：`Span.setKind`；OTLP JSON 导出真实 kind；AutoInstrumentation
   标 server/producer/consumer。
5. **trace 传播**（窄破坏）：`extractContext` → `?PropagatedContext`（真解析，不再造新
   id）；`injectContext` 写出拥有权给 map 的切片 + `traceparent`，用完
   `freePropagatedHeaders`；跨服务续跑用 `startContinued`。
6. **HTTP `tracing()`**（行为收紧）：无入站时 `x-trace-id` 现为 32-hex（非
   `{time}-{counter}`）；认 `traceparent` 并回写本跳 TP。不透明旧 id 仍可用。
7. **OTLP 采样**（非破坏）：`settings.otlp.sample_ratio` →
   `tracer.sample_probability`；未采样 span 仍可本地计时，OTLP 导出跳过。
8. **OTLP status/message + env**（非破坏）：`setStatusMessage`；
   `OTLP_DEPLOYMENT_ENV` → resource；空采样批次不 POST。
9. **`rediss://`**（行为收紧）：不再当明文连；`RedisTlsNotSupported` 直至客户端 TLS。
10. **HTTP spans / `service.version`**（非破坏）：真 OTLP server span 用
    `http.tracingWithTracer`（`tracing()` 仍只做关联 id）；响应 TP 继承入站
    sampled；`OTLP_SERVICE_VERSION` → resource。勿与 `tracing()` 叠两份。

## v0.43.17

对应 CHANGELOG `[0.43.17]`。

1. **#24 macOS WS/HTTP 并发天花板**：原生 Threaded Io 下 ≈4095 是 Darwin
   `kern.num_taskthreads`，不是框架 knobs。看 `http_connections_rejected_total`；
   `over_limit_response=.unavailable` 时 concurrent shed 也会 raw 503。多 k 生产仍走
   Linux / `ws-capacity-orbstack.sh`。选型：`zmodu.OsLimits.recommendedMaxConnections()`；
   启动：`Preflight.threadedIoBudgetCheck`（warn）+ `Server.start` 一次 Darwin 告警。
   旗舰 / scaffold 已在 `applyHttp` 后接预算预检。
2. **#16 bare-path ack + durable 指标**：无 secret 的 at-least-once mesh 也会 caps/ack
   （开发/VPC；生产仍认证）。新增 `bus_reliable_durable_{enabled,recovered_total,compact_total}`；
   告警表见 `OBSERVABILITY.md` §4.1 / §5 与 `DISTRIBUTED.md` §2.2。重导
   `docs/grafana/zigmodu-overview.json` 可看 HTTP shed + bus durable/degrade/drops 面板。

## v0.43.16

对应 CHANGELOG `[0.43.16]`。

1. **#22 per-peer gauges（行为变化）**：Prometheus 导出压力最高的 32 个 peer（depth→oldest→drops），不是注册顺序前 32；看 `bus_peer_metrics_omitted` 与 `snapshotPeerOutboxes`。
2. **#21 at-least-once**：两侧升级并广告 `__bus_caps`/`ack_v1` 后才进 inflight；滚动时先升接收端。新增 `bus_reliable_degraded_*`。
3. **#23**：按 `DISTRIBUTED.md` §2.2 选型 `queue_capacity`；`bench-bus-fanout --queue` / `QUEUE_MATRIX=1`。
4. **#16 Phase 2**：跨重启 inflight 用 `CLUSTER_OUTBOUND_DURABLE_PATH`（仅 `at_least_once`）；业务去重用 `SourceSeqGate`。默认仍内存窗口。
5. **#12 明文闸门**：生产 + sidecar 时设 `CLUSTER_ALLOW_PLAINTEXT=false`（或
   `BootstrapConfig.allow_plaintext_cluster = false`）；默认仍 `true` 不打碎 VPC。
6. **#14 WS 容量**：`http_connections_rejected_total` + OrbStack 10k；`ws_buffer_pool_max` ≥ 并发。

## v0.43.15

**有窄破坏** — 热更 API 收紧；zent pin 无破坏。**新增根 pub** `zmodu.AppSettings`。

0. **#15 drain**：`drain_batch>1` 合并为一写；活套接字失败即停该 peer 本轮 batch
   （行为收紧：慢 peer 不再堆 `batch × SO_SNDTIMEO`）。`#17` Dockerfile 可用
   `zig-offline/` 离线包。

1. **`zmodu.AppSettings`（根 pub）**：`load` / `toSqlx` / `applyHttp` / `overlayFlat` /
   `toBootstrapView`；段含 **Ai** / **Otlp** / Cluster / Redis…。见 APP_CONFIG。
2. **集群接线**：`bootstrapConfigFromApp(view, peers, peer_keys)`；A-1 表用
   `CLUSTER_PEER_KEYS_FILE`（勿把整表塞进单一 env）。
3. **`zmodu.env_bind`**：`.env` / `${VAR}` / `APP_PROFILE` / `bindFromMap`。
4. **Preflight**：`dbCheck` 现亦接受 `ping`；自定义探针用 `dbCheckFn`。
5. **zent 池**：`optionsFromZentPool`；文件库一键
   `openPooledSqliteFromSettings(infos, alloc, settings)`（`:memory:` 仍用 `StoreEnv`）。
6. **zent v0.99.0 → v0.99.1**：示例 / `adapters/zent` 已 pin；`Options.with`；
   `ZENT_POOL_HEALTH_CHECK_ON_BORROW`；`DB_REPLICA_URL` / `PG_REPLICA_DSN`。
7. **`ExternalizedConfig` 窄破坏**：
   - `addListener(fn(key,value))` → `addListener(ctx, cb)`
   - `watchFile` → `PathLoaderFn`；用 `jsonFlatFileLoader`；删除 `jsonFileLoader`
8. **HTTP 有条件热更**：`applyRuntimeConfigKey` / `externalizedConfigListener`；
   端口/DSN/集群仍须重启。APP_CONFIG §4。
9. **JSON 展平反射**：`env_bind.bindFromFlat`；一次推 HTTP：
   `AppSettings.applyJsonFileToHttp` / `applyJsonBodyToHttp`；释放：`freeFlatStringMap`。
10. **scaffold**：生成 main 默认挂 `ExternalizedConfig` watch（`CONFIG_RUNTIME` /
    `config.runtime.json`）。
11. **Admin 推送**：§4.4；演示 `CONFIG_ADMIN_TOKEN` + `POST /admin/runtime-config`。
12. **#16 at-least-once Phase 1（opt-in，非破坏）**：`OutboundConfig.delivery = .at_least_once`
    或 `CLUSTER_OUTBOUND_DELIVERY=at_least_once`（+ ack/inflight/retries 键，见
    APP_CONFIG）。默认仍 at-most-once。根导出 `zmodu.DeliveryMode`。指标
    `zigmodu_cluster_bus_reliable_*`。契约：内存窗口、需认证 mesh、两侧都开。
    Phase 2（持久化 inflight + 接收幂等约定）见 `DISTRIBUTED.md`——仍未默认开启。
13. **#15 吞吐证据**：`zig build bench-bus-fanout -Doptimize=ReleaseFast`；本仓
    macOS arm64 已 ≫9.5k delivered/s → 无需 per-peer drain；zim WAN 数字另贴。

## v0.43.14

对应 CHANGELOG `[0.43.14]`。zmodu 自身无破坏性 API 删除；zent pin 有一处窄破坏（见下）。

1. **zent v0.98.0 → v0.99.0**：示例 / `adapters/zent` 已 pin。若应用调用了
   `ReadWritePool.read()` / `readIndex()`，改为 `try` 并处理
   `error.ReplicaUnavailable`。可选启用副本/分片熔断与
   `Bridge.writePrometheusLabeled`。删 `.zig-cache` 后重建。
2. **`OutboundConfig.drain_batch` (#15)**：默认 `1`（与 v0.43.13 相同）。要冲
   10k msg/s 时建议 `64`（或更高，≤`max_drain_batch` 1024），与
   `queue_capacity` 一并经 `setOutboundConfig` / `BootstrapConfig.outbound`。
3. **Per-peer 出站可观测**：`bus.snapshotPeerOutboxes(allocator)`（用完
   `freePeerOutboxSnapshots`）；Prometheus 另有 ≤32 peer 的
   `zigmodu_cluster_bus_peer_*{peer=…}` 与合计 `bus_drained_total`。
4. **Sidecar 总线 E2E (#17)**：`cluster-node` 打 `CN BUS_PUBLISH` /
   `CN BUS_RECV … latency_ms=`（topic `cn.e2e`）；`run.sh` 在 MESH 后断言并打印
   latency 样例。另：`probe-gates.sh`（明文闸门单测）、`rotate-node-certs.sh`
   （叶子轮换）。无应用 API 变更。
5. **WS 容量 (#14)**：`bash scripts/ws-capacity-orbstack.sh`（OrbStack 10k 证据已入
   `ROUTE_TABLE` §5.1）；`ws_buffer_pool_max` ≥ 并发连接；看
   `http_active_connections` / `http_connections_rejected_total`。

## v0.43.13

对应 CHANGELOG `[0.43.13]`。行为收紧/可观测，无破坏性 API 删除。

1. **zent** example / adapter pins **v0.97.6 → v0.98.0** — additive: pool
   `productionRecommended` + `sql_pool_metrics.Bridge`, `StringShardRouter`/
   `PoolSet`, `ReadWritePool`; PG marks dead connections on NULL/`ping` failure.
   No fluent API break. Delete `.zig-cache` after repin.
2. **`DistributedEventBus.fanOut` / `sendHeartbeat`**：不再在 `nodes_lock` 内做
   阻塞写；peer 条目带 `Node.refs`，断开后延迟销毁。慢 peer 仍会卡住**该 peer**
   上的 `publish`（同步写 + `outbound_send_timeout_ms`），但不再拖住注册表与其它
   peer。
3. **Opt-in outbox (#11 B/C)**：`setOutboundConfig(.{ .queue_capacity = N, .overflow = … })`
   或 `BootstrapConfig.outbound`（默认 `queue_capacity = 0` = 旧同步路径）。`N>0`
   时 `publish` 只入队；满队列按 `drop_oldest` / `drop_newest` / `disconnect`。
   心跳绕过队列。`start()` 之后再改配置 → `error.AlreadyStarted`。出站指标在
   `ClusterMetrics.toPrometheus`（`zigmodu_cluster_bus_*`）；需已 `setMetrics`。
4. **集群拨号**：`NetworkTransport` / `RaftTransport` 使用
   `netdial.connect*Resolved`（connect 失败且重解析地址变化时再试一次）。Gossip
   非字面量仍回落 loopback，并打一次 warn。
5. **机密性**：跨主机仍走 `examples/production-deploy/cluster-sidecar/`（见
   `DISTRIBUTED.md` §5）；不要把「cluster auth enabled」读成「已加密」。
6. **WS/HTTP 容量**：见 `ROUTE_TABLE.md` §5.1 与 `bash scripts/ws-capacity-notes.sh`。
7. **投递语义**：跨节点总线仍是 at-most-once；见 `DISTRIBUTED.md` §2.1。
8. **周期 DNS 重解析 (#13a)**：`BootstrapConfig.rediscover_every_ms`（默认 0）。
   建议生产 `5000`；指标 `zigmodu_cluster_resolve_*`。
9. **DNS SRV (#13b)**：`BootstrapConfig.srv_domain`（默认 null）。启用后
   `start()` 合并 `_zigmodu._tcp.<domain>`；id = target 首标签。空/超时只涨
   `resolve_failures`。裸 `PeerDiscovery.resolve()` 仍跳过 SRV，需
   `resolveWithIo(io)`。
10. **auto_mesh_bus (#13c)**：`BootstrapConfig.auto_mesh_bus`（默认 false）。打开后
   `tick()` 按 membership view 对账 event bus；看 `zigmodu_cluster_mesh_*`。
11. **StreamFactory (#12)**：`BootstrapConfig.stream_factory`（默认 identity）+
    `allow_plaintext_cluster`（默认 true）。生产禁明文时设
    `allow_plaintext_cluster=false`（非 loopback peer →
    `PlaintextClusterForbidden`）；机密性仍靠 sidecar，不是 StreamFactory 本身。
12. **集群高并发（纳入 1.0 能力面）**：见
    `docs/reference/DISTRIBUTED.md`（A–G/#15/#17 ✅；#16 P1 ✅；
    #14 Linux 数字缺口；内置 TLS 仍等 std → sidecar #17）。历史文件名/标签仍可能写「1.1」。

## v0.43.12

1. **`DistributedEventBus.setClusterSecret`**（**Behaviour change**）：secret-only
   配置会派生 `HMAC-SHA256(secret, node_id)` 作为 own/peer key，总线可真正建连
   （此前 `authEnabled` 为真但无 key → 永远 `PeerKeyMissing`）。显式
   `setOwnKey`/`setPeerKey` 仍优先，且关闭派生回退（与 Raft A-1 同形）。
   `ClusterBootstrap` 在配了 `cluster_secret` 时也会转发 `own_key`/`peer_keys`。
2. **`DistributedEventBus.start`**：`reuse_address = true`（与 Raft 端口一致）；
   固定端口 `stop` 后立即 `start` 不再被 TIME_WAIT 挡成 `AddressInUse`。
3. **`RequestUtil.getRealIp`**：生产路径改读 request headers（attrs 仍优先）；
   此前只看 attrs → 恒 `"unknown"`。
4. **集群拨号**：`netdial.resolveHost` 支持 DNS / `localhost`；gossip 使用
   可解析的 IP 字面量广告地址（`0.0.0.0` 仍回落回环）。

## v0.43.11

1. **zent** example / adapter pins **v0.97.5 → v0.97.6** — fix only: wide `Scan`
   DTO comptime branch quota in `sql/scan.zig` (`budget.flat`); no API / behaviour
   change for existing callers. Delete `.zig-cache` after repin. (v0.97.5 itself
   still carries Modify/Scan/Aggregate + SQLite `strict_numeric_text` default-on;
   see `ZENT.md` §14.)
2. **`zmodu_zent`**: call `installZentErrorMap()` / `installZentErrorMapExtra(&.{…})`
   next to `installStdLog`; prefer `withPrivacyFromCtx` + `respondScan` /
   `deinitScanRows` for report handlers; open SQLite via `zmodu_zent.sqlite.open`.
   `CrudApi` get/list now mask via `toMaskedJson`. Do not call bare `setErrorMap`
   after install (it replaces the whole table).
3. **`MessageQueue`**: `QueueBackend.redis` / `.kafka` and `RedisBackend` /
   `KafkaBackend` **removed** (they only returned `BackendUnimplemented`). Use
   `in_memory` / `nats`, or wire `data.redis` / `KafkaConnector` directly.
   Contract (unchanged behaviour, now documented): facade is **publish-oriented**;
   `Consumer.subscribe` only records topic names (no poll/recv); `NatsBackend`
   has no `consume` — use `NatsClient.subscribe*`.
4. **`FluvioConnector`**: without the `fluvio` CLI and without an injected
   `Transport`, `produce` / `consume` / `listTopics` / `createTopic` now return
   `error.FluvioUnavailable` (previously logged and pretended success). Inject
   `FluvioNative` or install the CLI. `produce` no longer builds a `sh -c`
   string — it pipes `key\tvalue\n` on stdin to `fluvio produce <topic>` and
   rejects NUL in topic/key/value (`error.FluvioInvalidArgument`).
5. **Cluster production gates** (additive, defaults preserve behaviour): set
   `.allow_shared_cluster_secret = false` + A-1 `own_key`/`peer_keys` instead of
   a lone `cluster_secret`; set `snapshot_threshold_entries` via
   `BootstrapConfig.withRecommendedLogCompaction()` (1024) so Raft logs compact
   under load. See `DISTRIBUTED.md` §3 / §7.4 / §8.

## v0.43.10

1. **Toolchain pin**: CI / `minimum_zig_version` / docs → **Zig 0.17.1** (bugfix over 0.17.0; macOS arm64 `SafeAllocator` deadlock fixed upstream). No zmodu API break observed; rebuild with `zigup 0.17.1`.
2. **`zmodu scaffold` / MCP**: generated `build.zig.zon` / DNA and MCP `zig_version` now say `0.17.1`; scaffold `zmodu_zon_hash` refreshed for **v0.43.9**.
3. **Request headers**: mutate with `ctx.putRequestHeader` / `ensureHeadersOwned` when the H1 path may have `headers_borrowed` — bare `headers.put` of owned slices mixes lifetimes. Prefer `debugAssertHeadersMutable` at remaining direct-put sites.
4. **Response borrow (opt-in)**: `textBorrowed` / `jsonBorrowed` / `htmlBorrowed` / `setBodyBorrowed` skip the ArrayList copy; `data` must outlive `writeResponse` (literals / arena OK; stack locals that die at handler return are not). Existing `text`/`json`/`html` still copy.
5. **`productionProfile`**: optional `body_timeout_ms` / `response_write_timeout_ms` / `socket_buffer_bytes` / `max_body_size` / `ws_write_timeout_ms` (`null` keeps Server defaults); optional **`ws_buffer_pool_max`** owns a 4 KiB WS `BufferPool` on `ProductionProfileState` and wires `setWsBufferPool` (`null` = no pool, per-connection alloc as before). Keep `defer state.deinit` after `server.deinit`.
6. **`header_limits`**: raising `max_total_bytes` past ~17 KiB now grows the connection read buffer (heap) so the limit is enforceable.
7. **Bench**: `scripts/bench-http-ab.sh` defaults to `BASE_REF=v0.43.8` (isolate post-writev deltas); set `BASE_REF=v0.43.7` for the older baseline. `WITH_POST=1` / `WITH_PIPELINE=1` (default on) exercise `/echo` and pipelined `/ping`.
8. **Grafana**: overview dashboard adds runtime pool fairness panels (`pool_wait_max_ms_*`, `pool_starvation_events_*`).
9. **HTTP stress example**: wires `productionProfile` before routes (same snapshot rule as apps).
10. **PG streaming cursors**: temporarily nonblocking for the cursor lifetime (`PQsetnonblocking`); `deinit` restores blocking. Sync `PQexec*` unchanged. Timeouts still honor `query_timeout_ms` via poll + existing `SO_RCVTIMEO`.
11. **`zmodu audit` b17**: fewer false positives on cross-line `queryRow` / multi-line scalar structs / `tx.queryRow(allocator, T, …)` — re-run audit if you suppressed with `ignore b17`.
12. **zent**: example pins **v0.97.2 → v0.97.4** (no consumer API break). Prefer `OnlyIn(arena)` beside `AllIn`/`FirstIn`; if you rely on `Only`+`joinEdge`, re-check eager payloads (upstream fixed a dropped edge on SQLite/MySQL). Delete `.zig-cache` after repin.
13. **`zmodu_zent` adapter** (new, opt-in): [`adapters/zent`](../../adapters/zent/) — `CrudApi` / `privacyFromCtx` / masked JSON / `installStdLog` / `setMoneyFields`. Core stays free of zent. `zent-modulith` dropped local `zent_crud.zig`; import `@import("zmodu_zent")` instead. See `ZENT.md` § Adapter.

## v0.43.9

1. **HTTP/1.1 header names and fully-buffered bodies** borrow from the connection buffer.
   Do not retain request header keys/values or `ctx.body` past the handler return
   (`dropBorrowedConnSlices` runs before the next keep-alive read). Mutate request
   headers with `ctx.putRequestHeader` / `ensureHeadersOwned` — raw `headers.put`
   of owned slices while `headers_borrowed` mixes lifetimes.
2. **H2 idle** follows `Config.idle_timeout_ms` via `effectiveIdleTimeoutMs()` (same as H1).
3. **`productionProfile`**: `ProductionConfig.idle_timeout_ms` (default `0` = inherit
   header budget) is applied to `Server.idle_timeout_ms`.

## v0.43.8

1. **`Config.idle_timeout_ms`**（default `0` = inherit `header_timeout_ms`; `HTTP_IDLE_TIMEOUT_MS`). Keep-alive quiet wait is no longer forced to the slowloris header budget.
2. **Flagship / scaffold roots**: prefer `std.heap.smp_allocator` (tenant-mgmt, shopdemo, zmsaas, basic, `zmodu scaffold` main). Behaviour-preserving; GPA lock convoy under `wrk` otherwise.
3. **HTTP/1.1 parse path**: connection buffer + zero-copy header names/values (names lowercased in place). Do not retain request header keys or values past the handler return.

## v0.43.7

1. **`Server.tuneSocket` 需要 `buffer_bytes`**（compile error if you called it). Prefer not calling it — `connFiber` already does. Pass `server.socket_buffer_bytes` (default `2048`) or `0` for OS defaults.
2. **`Config.socket_buffer_bytes` is now explicit** (non-breaking default stays `2048`). Set `0` / `HTTP_SOCKET_BUFFER_BYTES=0` to leave OS `SO_RCVBUF`/`SO_SNDBUF`. Measured: default `2048` + writev + `smp_allocator` wins small keep-alive `wrk` on loopback.
3. **High-QPS process roots**: prefer `std.heap.smp_allocator` over `init.gpa` when many connection fibers allocate concurrently (same lesson as [lighting](https://github.com/jiacai2050/lighting)).
4. **HTTP responses**: field section + body prefer a single `sendmsg` via `sockread.writevAllBounded` (behaviour-preserving; fewer syscalls on the common path).

## v0.41 — rename ZigModu → zmodu (compile error)

Package, module and repository names are all `zmodu`. The compiler reports every site.
- Dependency key and module: `.zmodu = .{ … }` in `build.zig.zon`; `b.dependency("zmodu", …).module("zmodu")`; `@import("zmodu")`.
- The `zigmodu` module and the `ZIGMODU_*` environment variables are gone. Rename dependency key, module name, imports and env prefix in one pass; no alias is kept.
- The package fingerprint is `0xde7987a02b121580` (Zig requires a new value after a rename). Dependency hash prefixes changed from `zigmodu-` to `zmodu-`; run `zig fetch` again and update `.hash`.
- These wire contracts keep the old spelling on purpose: Prometheus metrics `zigmodu_*`, migration table `_zigmodu_migrations`, Raft snapshot prefix `zigmodu-raft-snapshot:`, model field `zigmodu_ignore_tenant`. They live in dashboards, existing databases, on-disk formats and application code; the rename happens at 1.0 with dual write and migration.
- Repository `https://github.com/chy3xyz/zmodu` (GitHub redirects the old URL). Docs use `--url-prefix zmodu`. `install.sh` installs to `~/.zmodu`; `~/.zigmodu` is not reused.

## v0.39.11

1. **`StaticFiles.staticMiddleware` returns `!api.Middleware`** (compile error). Construction can fail; add `try` at the call site.
2. **Failed migrations are no longer marked applied** (behaviour tightening). Only a provably redundant `ALTER TABLE ADD COLUMN` is exempt, verified with a `SELECT <column> FROM <table> LIMIT 0` probe. Everything else returns `error.MigrationFailed` and leaves the migration unapplied.
3. **TCP dial timeouts** (behaviour tightening). `KafkaProducerConfig.connect_timeout_ms = 5000` now takes effect — it was declared but never forwarded, so the kernel default applied; set `0` for the old behaviour. The Kafka consumer gains the same field and default. `DistributedEventBus` gains `connect_timeout_ms = 5000`. `redis` and `NATS` gain `connect_timeout_ms = 0` (kernel default, unchanged behaviour). `FluvioNative.connectWithTimeout` is new; `connect` is unchanged.
4. **`HttpClient.timeout_ms` is a request deadline** (behaviour change). A slow-drip response can no longer take N × `timeout_ms`; the budget is exhausted and `error.Timeout` is returned. `0` still means unlimited. New `max_response_bytes` (default `0` = unlimited): an oversized `Content-Length` is rejected before allocation, and decoded chunked bodies are truncated with `error.ResponseTooLarge`.
5. **`RateLimiterRegistry` is bounded by default** (behaviour tightening). `init` now uses `default_max_keys = 65_536` (LRU) instead of `0` (unbounded); `initWithCapacity(…, 0)` is still unbounded. Keys come from request input, so an unbounded registry is remotely triggerable memory growth.
6. **Raft snapshot accumulation is bounded** (behaviour tightening; only visible above 256 MiB). `ElectionConfig.max_snapshot_bytes` defaults to 256 MiB (`0` disables). An oversized stream is rejected and its buffer cleared; the leader resends from offset 0 on the next round. The buffer is released when a snapshot completes, is rejected, or is replaced.

## v0.39.10

**Per-node keys now authenticate the event bus** (behaviour change). Applies only to clusters that configure `own_key`/`peer_keys` without `cluster_secret`: the bus previously ran bare frames, and now `ClusterBootstrap` forwards the same key material to it, making the bus handshake mandatory. The Raft wire format is unchanged.

Rolling upgrade of such a cluster: new nodes demand a handshake while nodes at v0.39.9 and older still send bare frames, so the bus mesh disconnects between the two sides (Raft replication is unaffected). Configure `cluster_secret` on every node and roll once, then roll this version; remove `cluster_secret` in a separate roll if you do not want it. Clusters that already set it see no change.

## v0.39.6

1. **Middleware factories and slot-pool functions return errors** (compile error). Add `try` at every wiring point.

```zig
// Old
try server.addMiddleware(http.permissionGateWith(&slot, .{ .mode = .rbac }));
const loader = zmodu.security.CatalogPermDb.loaderFromClient(db);
// New: note the nested try
try server.addMiddleware(try http.permissionGateWith(&slot, .{ .mode = .rbac }));
const loader = try zmodu.security.CatalogPermDb.loaderFromClient(db);
```

The 13 factories returning `error{OutOfMemory}!api.Middleware`: `http.jwtAuthFromCatalog`, `http.jwtAuthFromCatalogWithPermissions`, `http.authFromCatalog`, `http.tenantResolver`, `http.moduleGate`, `http.permissionGate`, `http.permissionGateWith`, `http.compressionMiddleware`, and under `http.http_middleware`: `cors`, `jwtAuth`, `csrf`, `csrfWith`, `securityHeaders`, `rateLimitPerClient`. The slot pools returning `error{SlotPoolExhausted}`: `http.catalogLoaderFromTable` (64 slots), `zmodu.security.CatalogPermDb.loaderFromClient`, `zmodu.security.ApiKeyAuth` (also `apiKeyAuth`) and `ApiKeyAuthWithLoader`, `http.openApiFromCatalog` and `http.openApiRoutes` (16 slots). Let the error reach `main`; catching it leaves later routes without an authorization loader.

2. **`Fx.Parallel` / `Fx.Map` run concurrently** (compile error). The first parameter is `io: std.Io`, so `zmodu.fx.Parallel(io, T, items, 4, func)`; `Parallel` dropped its unused allocator. Work is chunked by `max_workers` with `std.Io.Group`, so `func` must be thread-safe.
3. **JWT segments use strict base64url** (behaviour tightening). Segments with `=` padding are rejected, per RFC 7515. Make the issuer emit unpadded segments; standard implementations already do.
4. **Scheduler `push` waits instead of aborting** (non-breaking). When the spin/yield budget is exhausted, `push` sleeps 1 ms and retries until a slot appears or the scheduler stops. `ready_push_failures` now means "a push waited the whole budget" and must still stay 0; a non-zero value points at the host, not the framework.
5. **sqlx `query_timeout_ms = 0` falls back to the default** (behaviour change, one API removal). For postgres and mysql, `0` now means 30000 ms rather than unbounded; reads are always bounded. `sqlx.hasUnboundedPgReads` is removed. New `sqlx.DEFAULT_QUERY_TIMEOUT_MS` (30000) and `sqlx.effectiveQueryTimeoutMs`. MySQL's `MYSQL_OPT_READ_TIMEOUT` now uses this value, rounded up to whole seconds.
6. **TimerWheel fires equal deadlines FIFO** (behaviour change). Timers armed on the same deadline fire in arm order instead of reverse arm order. If you depended on the old order, reverse your arm order; better, do not depend on relative order within one deadline.

## v0.35.0

- **`ws_write_timeout_ms = 0` means "inherit", not "unlimited"** (behaviour change). Pushes now use `response_write_timeout_ms` (default 30 s). To restore the old behaviour, set `response_write_timeout_ms = 0`, which disables both budgets.
- **Every server write path has a budget** set by `response_write_timeout_ms`: H1 buffered responses, chunked/streaming, SSE, HTTP/2 frames and `Server` WS frames. `WebSocketServer` and `WebMonitor` have their own `setWriteTimeout` (default 30 s). The budget applies per `send`, so a slow but moving peer is not cut off; a peer that stops reading gets a truncated response and a closed connection. A failed write is sticky: later writes and flushes return the same error instead of a successful empty flush.
- **HTTP/2 responses larger than `max_pending_bytes` (default 4 MiB) are sent.** `max_pending_bytes` bounds the queue, not the body; workarounds that moved large H2 responses to H1 can be removed. New H2 streams start at the peer's `SETTINGS_INITIAL_WINDOW_SIZE` (RFC 9113 §6.5.2) instead of 65535.

## v0.33.6 → v0.34.0 (released as v0.34.0)

No breaking change in this release.
- New `zmodu.TomlLoader`: `var loader = zmodu.TomlLoader.init(allocator); try loader.loadFile("app.toml", &config);`. `[server]` + `port` becomes `server.port`, and types are preserved.
- `ScopedContainer.registerBorrowed` / `remove` / `serviceCount` complete the `Container` surface. Lookups (`get`, `contains`) fall through to the parent; mutations and `serviceCount` apply to the current scope only. `remove` never reaches the parent, because unregistering a shared service would leave other readers with a destroyed instance.
- `zmodu.runtime.affinity`: `supported` (comptime) and `pinCurrentThread(cpu_index)`. Linux uses `sched_setaffinity(0, …)` and pins the calling thread; macOS and Windows return `error.Unsupported`; a kernel refusal returns `error.PinFailed`. It never reports success it did not achieve. `spawn` has no `.affinity` field.
- `src/core/TransactionalEvent.zig` is removed. It was a 249-line stub whose functions were `_ = event;` and never a public export; only path imports break. Use `zmodu.outbox.*` or `zmodu.SagaOrchestrator`.
- `PrecisionTimer`'s 10 µs median bound depends on the host. On a shared runner or container, run its measurement test first and raise `spin_window_ns` (or set `0` to opt out). The 5 ms `Runtime` timer wheel is unaffected. `batch` stays at 16: measurement rejected only `1`, and 8/16/32/64 share one noise band. The pooled-worker latency tail comes from `idle_wait_ms = 1` polling, not `batch`.
- Delivery-log persistence: `src/runtime/delivery_log.zig` exists but is not exported from `runtime.zig`/`root.zig` and has no consumer, so `Runtime Replay` still cannot cross a process or a restart. `ReplayFromLog` is load-then-replay, needs a codec, rejects holes with `error.LogHasHoles` unless `allowHoles()` is called, and holds an allocator. Bind with `setCodec(id, C, E)` and `bindDecoded(id, handle)`; use `DeliveryLog.setCodecRef(track, C, E)` for tracks declared through `Runtime.spawn(.record)`.
- `Handle.after` records `.timer` and `send*` records `.message`. `Track.record(event)` is unchanged and equals `recordKind(..., .message)`; use `Track.recordKind(event, kind)` to choose. Replay from disk always delivers `.message`; the recorded kind stays on `LogStep.kind`. `Replayer.bind` no longer rejects a track that declared a codec, and `BindError` no longer has `error.CodecRequired`.

## v0.33.4 and v0.33.5

Compile errors:
- **Password verification returns `PasswordError!bool`** (`error{MalformedStoredHash} || std.mem.Allocator.Error`) from `PasswordEncoder.matches` and `SecurityModule.verifyPassword`. An undecodable stored hash or an allocation failure is no longer reported as "wrong password".

```zig
const ok = encoder.matches(input, stored) catch |err| switch (err) {
    error.OutOfMemory => return err,                                    // → 5xx
    error.MalformedStoredHash => { log.err("unusable stored hash", .{}); return err; },
};
if (!ok) return unauthorized();
```

The stored hash length must now equal the derived key length exactly; the old prefix comparison accepted a valid 32-byte digest followed by one byte of garbage.

- **`Middleware.attachIdentityBestEffort` returns `!void`** and fails closed: `try attachIdentityBestEffort(ctx, claims, alloc);`. Normal `http.addMiddleware(http.jwtAuthFromCatalog(...))` wiring needs no change.
- **`EventBus(T).subscribe` returns `!void`**: `try bus.subscribe(MyEvent, handler);`. Module listeners use `ApplicationModuleListener.subscribe()`, which already returned `!void`.
- **`RedisCluster.init(allocator, io)`** — the old implementation used `std.testing.io`, a compile error outside tests.

Behaviour changes:
- Redis infrastructure failures raise instead of returning `false`, `0` or `-1`; real server answers keep their meaning. A form with more fields than `Server.Config.max_params` returns 400 instead of 200 with an empty form, and allocation failures while parsing return 500.
- `CachedConn` treats a corrupt cache entry as a miss, re-queries and repairs it. `BufferPool.acquire` returns `error.Canceled`; `release` / `available` / `stats` wait instead of returning fabricated readings, as do `HttpClient.ConnectionPool.release` / `discard`.
- Auth middleware: token failures 401, our-side failures 500, unknown `kid` 401 plus a warning. `authFromCatalog` fails the request on our-side errors, including on `.public` / `.optional` routes. API key comparison is constant-time.
- `SkillRegistry.register` replaces duplicates and returns errors instead of panicking; `ProviderRegistry.register` retires the replaced provider until `deinit` (`retiredCount()`).
- `MemoryStore.loadJson` / `loadFromFile` reject an unusable scope (`error.InvalidMemoryScope`); `recall` reads `0` as "any scope", so the old default leaked rows across tenants.
- `PrometheusMetrics` freezes after the first scrape or `freeze()`: late `create*` returns `error.Frozen`, and duplicate names across the exposition return `error.DuplicateName`. Append label values with `getCounter` / `getGauge`.
- `WebSocketClient.sendText` / `sendJson` return `{error.NotConnected, error.WriteFailed}`; a failed pong write closes the connection.
- Cluster callbacks are edge-triggered: one `leave` per `join`, `on_leader_change_cb` only on a real change, recovery fires `on_node_join_cb`.
- `IntegrationTest.InstrumentationContext.init(self, allocator) !void` constructs in place; `instrumentation` is `?*InstrumentationContext`.
- Lock waits that swallowed cancellation now wait or return `error.Canceled` (`EventBus`, `EventStore`, `cache.Lru`, `Runtime.shutdown`, `Mailbox`, the redis pool, `ai` key pool / memory / skill / audit / quota). The `src/ai/*` lock errors `LockFailed`, `RegistryLockFailed`, `QuotaLockFailed`, `RateLimitLockFailed` are now `error.Canceled`.
- `AgentAuditLog` has a public `owned: []bool` field; use `AgentAuditLog.init`. MySQL returns a mapped error when fields exist without metadata. `OutboxConsumer` dead-letters unparsable rows (`status = 3`).

## v0.33.3

- **`Cursor.next` returns `errors.ResultT(?*Row)`** (compile error). Mid-stream driver errors were folded into `null`, so a truncated result looked complete. `while (cursor.next()) |row|` → `while (try cursor.next()) |row|`; `cursor.next() == null` → `(try cursor.next()) == null`.
- **`csrf()` requires `CsrfConfig` on `user_data`** (runtime panic). `csrf()` is `csrfWith(.{})`, and a manual `mw.func(ctx, next, null)` panics; pass `mw.user_data`. `X-Forwarded-Host` / `Proto` are not trusted by default; behind a proxy use `csrfWith(.{ .trust_forwarded_host = true })` and overwrite both headers on every request. `sign_key` makes the cookie token `nonce.HMAC-SHA256` (`csrfMintSignedToken`).
- `sqlx.Builder` reports allocation failures from `toSql()` instead of silently dropping a `where` / `join` / `groupBy` / `having` / `orderBy` / `selectColumns` clause. Signatures are unchanged.
- `OtlpExporter` and `SecretsManager` hold a long-lived `HttpClient`; `max_connections` is per instance. Do not `deinit` while requests are in flight.
- H2 reaches parity with H1: form bodies (with `max_params`), `path_rewriter`, query splitting from `:path` (400 when it cannot split), and a per-request `ctx.allocator` arena. `ctx.stream` is still `null` on H2, and streaming handlers get 501.
- H2 sends handler response headers. Connection-specific fields (`connection`, `keep-alive`, `proxy-connection`, `transfer-encoding`, `upgrade`) are dropped with a warning, a mismatched `content-length` is dropped, and fields over the peer's header budget are dropped with a warning.
- h2c upgrade dispatches the upgrading request as stream 1 after applying `HTTP2-Settings`, and methods other than `GET` are allowed. `HEAD` responses carry no body (H1's `startChunked` path and `writeErrorResponse` still write one). H1 writes a single `Content-Length`, and only when it matches the body.
- Two `Server` instances in one process are isolated: OpenAPI state is keyed by `*CatalogSlot`, the permission table by `RolePermissionTable` pointer. Both loaders are wiring-time APIs with fixed pools (64 and 16 slots) and return `error.SlotPoolExhausted` when exhausted; do not call them in a loop or on the request path.
- PG: allocation failure returns `error.OutOfMemory`, not `error.DatabaseError`.

## v0.33.1

- Validation middleware options `structured_errors` and `message_hook` (`withStructuredErrors()`, `withMessageHook()`). With structured errors, a 422 carries `errors: [{field, rule, message}]` in `data` and the first message in `msg`. `Validator.validateStructCollect` returns all violations; `Validator.MessageHook` localises default rule messages. Defaults are unchanged: flat string messages, business code 4220.
- New `zig build soak-cluster`, an `alloc/op` CI gate for the benchmark suite, and the first fuzz targets (`zig build --fuzz test`).

## v0.32.0

- **WebSocket routes must declare `.meta.auth = .public`** (compile error). WS upgrades are answered before `router.match` and before global middleware, so `auth` / `permission` / `roles` on `ws_routes` have no execution point. Verify identity in `on_connect`.

```zig
pub const ws_routes = [_]http.WsSpec(State){
    .{ .path = "ws", .on_connect = …, .on_message = …, .meta = .{ .auth = .public } },
};
```

A missing `.meta`, a non-`.public` auth, or `permission` / `roles` all fail to compile. Scaffolded IM gateways default `ImGateway.verifier` to `null` and reject connections until a verifier is set.

- **CSPRNG uses `std.Io.randomSecure(io, buf)`** (compile error). The old seed was milliseconds, a constant, a stack address and milliseconds × 1000 — public, low-entropy and shared inside the process. Entropy entry points now take `io`; failure is `error.EntropyUnavailable` with no fallback.

```text
Old                                          New
ApiKeyGenerator.generate(allocator)          ApiKeyGenerator.generate(allocator, io)
PasswordEncoder.init(allocator)              PasswordEncoder.init(allocator, io)
PasswordEncoder.initWithIterations(a, n)     PasswordEncoder.initWithIterations(a, io, n)
kit.random.uuid(allocator)                   kit.random.uuid(allocator, io)
```

`std.crypto.random` does not exist on this toolchain. Do not substitute `std.Io.random`, which falls back to pid + wall clock + ASLR on failure.

- **`db.query` rejects a tenant context without a declared column** (runtime rejection). With a tenant context the statement is wrapped: `SELECT * FROM ( <model SQL> ) AS _zt_tenant_scope WHERE _zt_tenant_scope.<col> = ?`. The tenant value is bound as `?` and never enters the SQL text. No declared column → `error.TenantScopeUnavailable`. Multi-tenant applications must use `ai.business.registerBusinessSkillsWith(&registry, &.{}, .{ .db_query_tenant_column = "tenant_id" })`, and the SELECT must include the tenant column.
- **Request boundary hardening** (behaviour change plus signature change). A valid header with no space (`Host:x`, `Content-Length:5`) is now parsed instead of dropped. `Transfer-Encoding` returns 400; this server has no chunked request decoder. Conflicting, duplicate or non-decimal `Content-Length`, or `CL` plus `TE`, returns 400. An unknown method, including legitimate extensions such as `PROPFIND`, returns 501. A request line without three parts or a version other than `HTTP/1.x` returns 400. `http.Method.fromString` returns `?Method`, with `null` for unknown.
- **Three defaults became fail-closed.** `.dept_custom` with empty or unparsable `dept_ids` sets `deny_clause = "1 = 0"`; only `.all` produces `null` (no filter). `permissionGateWith` keeps its configuration per call instead of in a function-level global, and an empty catalog denies. `tenantClause` parenthesises the caller's predicate, so `owner_id = ? OR is_public = 1` no longer lets the tenant predicate bind to one branch.
- `RaftElection.handleAppendEntries` adds `error.InvalidLogIndex` (compile error only for exhaustive `switch`). It fixes an unsigned underflow on `entry.index == 0`.
- **Multi-node `.peers` entries need `@id`** (startup rejection). `.peers = &.{"node-b@127.0.0.1:9001"}`; a missing id on a cluster with `raft_cluster_size > 1` returns `error.PeerIdRequired`. Single-node clusters need no change. `PeerDiscovery.Peer` gained an `id` field.

## v0.28.0

`Runtime.cancelTimer(id) bool` is removed and split in two.

```zig
// Old: "it is still pending" — no longer expressible after the ticker rewrite
if (rt.cancelTimer(id)) { ... }

// Hot path: the request is handed to the runtime, effective after about one tick (5 ms)
try rt.requestCancelTimer(id);

// Control plane: waits for the owner to execute, returns the final result
if (try rt.cancelTimerSync(id)) { ... }  // true = pending at call time
```

`after` now means "at least `delay_ms` from the call", with an upper bound of `delay_ms` + enqueue delay + `tick_interval_ms`. A full command queue returns `error.Full` instead of dropping the timer.

## v0.27.0

- `zmodu audit` and `zmodu ci` audit nested modules (`src/modules/a/b/…`, including `--with-agent` output). Re-run `zmodu audit .` after upgrading and fix new findings; use `// audit: ignore <rule>` for a false positive (on Zig `\\` multiline string lines such as SQL, use `-- audit: ignore <rule>` — a real SQL comment, since `//` cannot appear there).
- Route state comes from `ctx.state(T)`, which returns `error.NoRouteState` instead of letting `orelse unreachable` become UB in ReleaseFast.

```zig
// Old — b4 reports this
const self: *MyApi = @ptrCast(@alignCast(ctx.user_data orelse unreachable));
// New
const self: *MyApi = ctx.state(MyApi) catch return null;
```

- Generated scaffolds log swallowed audit and relay failures with `std.log.warn`, and tenant `update` / `delete` return 404 when no rows matched (events only when `rows > 0`). Regenerate.
- Scaffolded `shared/response.zig` wrote an invalid success envelope; regenerate. Scaffold output is now reproducible: `.fingerprint` is derived from the package name.
- `sqlx.Transaction` gains the `Client` method set: `queryRowsPartial(Ctx)`, `queryScalar(Ctx)`, `queryRowBorrowed(Ctx)`, `queryRowPartialBorrowed(Ctx)`, `findOne(Partial)(Ctx)`, `findAll(Partial)(Ctx)`, `batchExec(Ctx)`, `ping(Ctx)`, plus `*Ctx` forms of `queryRow`, `queryRowPartial` and `queryRows`.
- `src/persistence/Database.zig` is removed. Use `data.sqlx` or `data.Repository` (`Orm(Backend)`).

## v0.25.0

- `ClusterBootstrap.tick()` also drives `raft.tick()`: one call runs `membership.runOnce()` → `view.sync()` → `raft.tick()`. With `.transport` set, `start()` listens on `config.port` (`error.RaftInboundListenFailed` if it cannot bind). Do not give the same port to `DistributedEventBus.start(port)`. Run `tick()` on a timer with `worker.after(1000, .tick)` and call `cluster.tick()` from the worker's handler.
- Raft counts peer votes only and does not count its own twice; a single-node cluster elects itself on the first election.
- `SagaStep.timeout_seconds` is enforced: an over-budget step is persisted, compensated in reverse order including itself, ends in `.timed_out`, and returns `error.SagaStepTimeout`. `0` disables the budget. `run` callers must handle the new error.
- New `zmodu.TransactionJournal` for in-doubt transactions: append-only, INSERT-only, dialect-neutral, in-memory when no backend is configured, and fail-closed once a backend is set. `recover()` reports "prepared with no outcome" and does not retry or roll back.

## v0.24.0

- `examples/testing/`, `examples/deprecated/`, `examples/cluster-demo/` and `examples/example_tests.zig` are removed; their content moved into `examples/basic/src/tests.zig` and `examples/distributed/README.md`. `zig build test -Dexample=testing` → `zig build test -Dexample=basic`.
- `build.zig.zon` sets `minimum_zig_version` to `0.17.1`; older toolchains are rejected by Zig.

## v0.23.0

- **Multi-node `ClusterBootstrap` is fail-closed.** With `raft_cluster_size > 1` (the default is 3), `start()` returns `error.RaftTransportUnavailable` unless one of three options is set: a real transport, an explicit acknowledgement that elections happen elsewhere, or single-node mode.

```zig
var cluster = try zmodu.ClusterBootstrap.init(allocator, io, .{
    .node_id = "node-1",
    .port = 9000,
    .transport = my_raft_transport,          // real transport
    // .allow_stub_raft_transport = true,    // or: elections happen elsewhere
    // .raft_cluster_size = 1,               // or: single node
});
```

- `RaftTransport` (`src/core/cluster/RaftTransport.zig`) implements the wire format (4-byte length prefix, 1-byte tag), the peer-to-address book, outbound votes and log replication, and inbound dispatch with replies on the same connection. A custom transport only needs to send; `ClusterBootstrap.start()` listens and dispatches. `NetworkTransport.connect` is dead code.

## v0.22.0

- `ctx.runtime()` is the only way a module creates workers or timers. `Application.stop()` joins workers before stopping modules; a bare `Lifecycle.startAllWith` harness returns `error.RuntimeUnavailable` instead of creating a runtime. The first call starts the ticker, and modules must not call `Runtime.init` or `rt.shutdown()`.

```zig
pub fn initWith(ctx: *zmodu.ModuleContext) !void {
    const rt = try ctx.runtime();   // the application runtime
    _ = rt;                         // rt.spawn(...) / handle.after(...)
}
```

- `skill.Tool.action` defaults to `.execute`. Read-only tools must declare `.action = .read` or `.propose`, or `allow_execute = false` policies reject them.
- `Agent.memory` injects memory for the run's tenant and user. A missing or zero identity injects nothing, because `recall` treats `0` as "any scope". Do not feed agents through `MemoryStore.formatContext`.
- `src/test/DocSnippets.zig` checks fenced `zig` blocks in docs and doc comments. The most common failure is chaining builder methods onto the `zmodu.builder(…)` temporary, which is `*const`: bind it first with `var b = zmodu.builder(allocator, io); defer b.deinit();` and call `b.withName(…).build(…)`.

## v0.15.46

- **Upload content policy** (optional). `http.Multipart` only enforced size, so applications reimplemented content checks, usually with one of three holes: extension only, `Content-Type` only, or SVG allowed.

```zig
const mp = zmodu.http.Multipart.Config.forBodyLimit(64 << 20);
var form = try zmodu.http.extractMultipart(ctx, mp);      // 415 / 413 / 400 → ProblemDetails
defer form.deinit();
try zmodu.http.UploadGuard.checkForm(&form, .{
    .extensions = &.{ "jpg", "jpeg", "png" },
    .formats = &.{ .jpeg, .png },
    .max_bytes = 5 << 20,
});
```

Check order decides the error: size → active content (SVG/HTML rejected by default) → extension allowlist → format allowlist → extension/content agreement. `http.extractMultipart` maps failures to ProblemDetails: 415 (not multipart), 413 (too large), 400 (missing boundary, malformed, too many parts).

- `Multipart.Config.forBodyLimit(n)` aligns `max_total_bytes` with `max_body_size`. The server rejects `content_len > max_body_size` (default 8 MB) before `Multipart.parse` runs, so the default `max_total_bytes` of 32 MB never triggers on its own.
- `ctx.paramPath` is deprecated in favour of `ctx.nestedParam` (removal no earlier than 1.0). The names differ by source:

| Call | Reads |
|---|---|
| `ctx.param` / `ctx.pathParam` | Route placeholders only (`/orders/{id}`) |
| `ctx.queryParam` / `ctx.formValue` | Query only / form only |
| `ctx.requestParam` | Form first, then query |
| `ctx.nestedParam` (was `ctx.paramPath`) | Dotted paths in form/query (`filter.tags`) |

- `ctx.route_template` always has a leading slash. Dashboards and alerts filtering on the old shape (`orders/{id}`) must add the slash.
- `CircuitBreakerRegistry.breakers` is `std.StringHashMap(*CircuitBreaker)`; pointers stay valid across rehashes and access is locked. `count()` is new and `generateReport()` returns real JSON.
- `RateLimiterRegistry` gains `max_keys` (via `initWithCapacity`), LRU eviction, `remove(name)`, `retain(max_idle_seconds)` and `generateReport()`. `max_keys = 0` keeps the old behaviour, but registries keyed by IP should set a bound.
- `ShardRouter.ShardedQuery` is removed (it only returned `error.NotImplemented`). `PluginManager.loadPlugin` logs a warning and reports `dynamicLoadingSupported() == false` instead of doing nothing silently. `http.AccessLog` / `http.HttpMetrics` share `SpinLock`.

## v0.15.45

- **RFC 7807 error bodies** (opt-in). Framework errors used to come in three shapes, only one of which could be hooked. Call once at startup: `zmodu.http.useRfc7807Errors();` — chain plus pre-router, `application/problem+json`. Partial wiring: `setDefaultReject(http.problemReject)`, `setTransportErrorRenderer(http.problemTransportBody)`, `setDefaultReject(null)` to reset. Per gate: `.reject = problemReject` or `.reject = envelopeReject(.thinkphp)`; `ModuleGateConfig` gained `reject` and `.unknown = .deny` still works. Per response: `ctx.sendErrorEnvelope(status, code, msg)`. With this enabled, chain-tail middleware that rewrites the 404 body can be deleted. `ProblemDetails.toJson` escapes strings, and `statusTitle` covers 402/411/413/414/415/416/418/428/431/451/501/505/507.
- **Handler-side permission matching.** When a route meta uses OR (`portal:user|portal:shop`) and the handler needs to know which side it is on, reuse the same expression instead of narrowing one branch: `ctx.permissionMatches("portal:user|portal:shop")`. For exactly a gate's semantics (`.rbac` prefers AuthInfo when present) use `zmodu.http.permissionMatchesWith(ctx, "portal:shop", .{ .mode = .rbac })`. `ctx.permissionsCsv()` is new alongside `ctx.rolesCsv()`.
- Redis client: framed RESP reads, a lock on the shared no-pool stream, working `read_timeout_ms` / `write_timeout_ms`, and a connection that fails to parse is closed and removed from the pool.
- `RateLimiterRegistry.limiters` is `std.StringHashMap(*RateLimiter)`; read through `get` / `getOrCreate` rather than the field. `RateLimiter.acquire` is deprecated in favour of `tryAcquire` (it never waited); removal is no earlier than 1.0. `ProblemDetails.statusTitle(418)` is `"I'm a Teapot"` rather than `"Unknown Error"`.

## v0.15.36 – v0.15.41

- `Auth` gains `.optional` in v0.15.41: verify the token when present, ignore failures, never return 401. Use it for public endpoints that personalise when a user is known instead of hand-writing a best-effort check in a `.public` handler.
- Use `ctx.route_template` for metric labels, not `ctx.path`. `path` contains ids and blows up Prometheus cardinality.
- Connection-level backpressure and slow-connection protection are on by default; `max_connections`, `over_limit_response` and `header_timeout_ms` are described in [BEST_PRACTICES.md](../guide/BEST_PRACTICES.md) under "resilience".

## Release template

The cycle section is headed `## v<previous release> (unreleased batch)` and points at CHANGELOG's `[Unreleased]` entry. At release the heading becomes `## v<new version>` and in-body `[Unreleased]` references are repointed.

Each entry records `Breaking?` (and what stops compiling or changes behaviour), scope (which call sites and version range), and the one-line fix. A rename or deprecation entry must also complete the three steps in Adding a deprecation. The release before a removal announces it here and in that version's entry.
