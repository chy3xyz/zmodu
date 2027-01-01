# zmodu — AI Agent Guide

> **面向 AI 的权威入口。** 写代码前先读本节「文档地图」与「近期栈 DO/DON'T」。  
> 编码 skill：`.agents/skills/zmodu/SKILL.md`（唯一主目录 `.agents/skills/`，不再生成 `.claude`/`.cursor` 镜像）。冲突时以本文为准。
> 人类长文：`docs/guide/BEST_PRACTICES.md` · 路由/鉴权细则：`docs/reference/ROUTE_TABLE.md` §7。  
> 哲学长文（可后读）：`docs/guide/AI_METHODOLOGY.md`（以本文为准若冲突）。

## 文档地图（按任务选读）

| 任务 | 先读 |
|------|------|
| 编码 skill（自动加载的最佳实践） | `.agents/skills/zmodu/SKILL.md` · 细则 `.agents/skills/zmodu/reference.md` |
| 新模块 / HTTP API | 本文 Critical Rules + `docs/reference/ROUTE_TABLE.md` §1–4、§7 |
| JWT / 多门户 / RBAC | `docs/reference/ROUTE_TABLE.md` §7.1 + `docs/guide/BEST_PRACTICES.md`「JWT / 多端身份」 |
| model / Tx / service | `docs/guide/MODULE_LAYERS.md` |
| Day-1 并发 / 反模式 | `docs/guide/MODULITH.md` · 并发模型选型与确定性边界：`docs/reference/CONCURRENCY.md` |
| 编译期预算（quota / 构建成本） | `docs/reference/COMPTIME.md` |
| 模块间事件 / DI 注入 | `docs/guide/EVENTS_DI.md`（`initWith(ctx)` + `app.eventBus` + freeze） |
| 多租户列名 | `docs/reference/ARCHITECTURE.md` § Multi-Tenancy |
| zent ORM（电商/社交主推组合） | `docs/reference/ZENT.md`（勿与 sqlx 混事务；§4.8 场景能力矩阵）。生成器用 `zmodu zent gen-schema` / `check-sql` 转发 zent CLI（发布包不含，需 `ZENT_HOME`） |
| zmodu + zent 胶水 | `adapters/zent`（`@import("zmodu_zent")`：`CrudApi` / `withPrivacyFromCtx` / `installZentErrorMap` / `respondScan` / `sqlite.open` / `sqlxClientFromEnv` 零重复驱动桥接 AI·分布式·Outbox·安全组件）+ `docs/reference/ZENT.md` § Adapter · §4.7 |
| SQLx 驱动链接 | `docs/guide/SQLX_DRIVERS.md`（`-Ddb=` / `.db=`） |
| 应用配置键 / bind-to-struct / 热更 | `docs/guide/APP_CONFIG.md` + `zmodu.AppSettings` / `app_settings` / `env_bind`；集群 `bootstrapConfigFromApp`；热更：`overlayFlat` / `ExternalizedConfig` + `jsonFlatFileLoader` |
| 生产接线 / 背压 / 编排 | `docs/reference/ROUTE_TABLE.md` §7.4 + `docs/guide/BEST_PRACTICES.md`「韧性」 |
| 文件上传 / 内容校验 / 限额顺序 | `docs/guide/BEST_PRACTICES.md`「上传与 multipart」 |
| Worker / 邮箱 / 定时器 / RingBuffer / **池化（§12）** | `docs/reference/RUNTIME.md`（定位、契约、背压语义、兼容 10 条；§12.10 = WorkerPool Phase 1 落地边界） |
| 架构检查 / 依赖图 / `zmodu doctor` | `docs/reference/ARCHITECTURE.md`「Architecture engine」+ `src/core/ModuleGraph.zig` |
| 性能与安全最佳实践扫描 | `zmodu harden`（阻断项 exit 1；建议项不失败；无 HTTP 服务时生产接线为 `n/a`）。`zmodu ci` 在 doctor 之后跑它 |
| 集群成员读侧（请求路径选节点/健康度） | `docs/reference/DISTRIBUTED.md`「集群读侧」+ `zmodu.ClusterView`（`acquire`/`release`，别读写入侧的哈希表） |
| 集群传输 / Raft / 密钥轮换 / 混合版本对跑 | `docs/reference/DISTRIBUTED.md`（「传输加密边界」：HMAC=认证不加密，生产走边车 mTLS）· `scripts/ci-mixed-version.sh`（`MIXED_EXPECT=refuse\|interop`） |
| 集群高并发（**1.0 能力完整性**；原称 1.1 轨道） | `docs/reference/DISTRIBUTED.md`（高并发项齐；#12 blocked→sidecar + `CLUSTER_ALLOW_PLAINTEXT`；与 APP_CONFIG 同优先级） |
| v1.0 差距与证据状态（勿重复报告已关项） | `CHANGELOG.md`（A/B/C 组逐条带证据 + 各批跟进注） |
| 长流程 / 崩溃续跑（Saga、补偿、检查点） | `docs/guide/WORKFLOW.md` + `SagaOrchestrator.resumeInstance`（有副作用的一步必须幂等） |
| 改 `src/ai/**` 前（它只能依赖领域缝） | `docs/reference/AI_BOUNDARY.md` + `src/test/AiBoundary.zig`（驱动层 import 数只减不增） |
| Agent 能做什么（默认不能执行） | `docs/reference/AGENT_RUNTIME.md` + `ai.Guard`（`.enforce`/`.shadow`）/ `ai.AgentSpec` / `ai.ProposalPipeline` / `ai.AgentWorker`（闸门已接进 `Agent.run`；Agent 可跑成运行时 worker） |
| FDE 现场交付（SQL→只读实体/Shadow/审批/Eval/轨迹回放/策略包/脱敏/外部连接器） | `docs/ai/FDE_PLAYBOOK.md` + `ai.EvalSuite` / `ai.TraceLog` / `ai.replay` / `ai.policy` / `ai.redact` / `ai.ExternalConnector`（默认 fail-closed + SSRF 防护）+ `zmodu scaffold --sql … --with-agent` + `zmodu ai audit` |
| 观测 / 告警 / Grafana | `docs/reference/OBSERVABILITY.md` + `docs/grafana/zigmodu-overview.json` + `examples/production-deploy/prometheus-alerts.yml`（scrape `job=zmodu`；门禁 `scripts/check-observability-assets.sh`；夜间 `zig build soak` 见 CI `soak` job） |
| 部署拓扑（TLS 边车/探针/守护；集群 mTLS 边车） | `examples/production-deploy/`（nginx · Envoy · k8s · systemd · **cluster-sidecar**）；CL/TE 走私证据：`smuggling-e2e`（明文 + TLS/`http2 on`）· `smuggling-envoy` |
| Extract / SSE / Testkit / Outbox | `docs/archive/status/FRAMEWORK_BACKLOG.md` |
| 故障注入 / 契约门禁模板 | `src/test/FaultInjection.zig` · `src/test/ContractGate.zig` |
| 升级注意事项（breaking / 影响面 / 改法） | `docs/reference/UPGRADING.md` |
| 外部反馈核实与处置 | `docs/archive/status/ISSUES_FROM_ZAPI.md` · `docs/archive/status/ISSUES_FROM_ZIGSHOP.md` |
| CLI 生成 | `docs/guide/ZMODU_CLI_INTEGRATION.md` · `zig build zmodu -- scaffold …`（0.17.0 `addPassthruArgs` 透传，**必须从仓库根跑**）或装好后跑 `zig-out/bin/zmodu scaffold …`（脚本推荐；见下方"两个 zmodu 入口"） |
| 只跑一个/一组测试、filter 为什么不能瞎用 | 本文 §Testing「只跑匹配的测试」+ `scripts/test-fast.sh --help` |
| 「某个文件的测试根本没被收集」（绿着跑了个空） | `src/test/TestCollection.zig`（闸门本体，按 `builtin.test_functions` 对账）+ `scripts/check-test-collection.sh`（排除项是否真是别的 build step 的编译根 + 强制重跑；`zig build test` 缓存重放不会执行它） |
| LLM 对话模块（产品功能） | `docs/ai/AI.md`（**不是** agent 指南） |
| AI 业务接入（KeyManager/Agent/Workflow/Skill/接入） | `docs/ai/AI_DEV_GUIDE.md` + `docs/ai/AI_SKILLS.md` + `docs/ai/LLM_POLICIES.md` |

## Quick Reference

```zig
const zmodu = @import("zmodu");

// Domain imports (canonical)
const http = zmodu.http;       // Server, Context, Router, Middleware, extract*, sse
const data = zmodu.data;       // SQLx, ORM, Cache, Redis
const sec  = zmodu.security;   // AppSecurity, CatalogPermDb, Secrets
const obs  = zmodu.observability; // Metrics, Tracing, OtlpExporter

// Module definition (required contract)
pub const info = zmodu.api.Module{ .name = "my-module", .description = "...", .dependencies = &.{} };
pub fn init() !void { ... }
pub fn deinit() void { ... }

// App builder — bind it first: a builder method takes `*Self`, and a temporary
// is `*const` (`error: expected type '*T', found '*const T'`).
var b = zmodu.builder(allocator, io);
defer b.deinit();
var app = try b.withName("app").build(.{ModuleA, ModuleB});
defer app.deinit();
try app.start();
defer app.stop();

// Codegen: zig build zmodu → zig-out/bin/zmodu scaffold --sql schema.sql --name my_app [--with-auth]
```

**两个 zmodu 入口（踩过两次的坑）**：`zig build zmodu` **从仓库根**跑才装到 `zig-out/bin/zmodu` ——
CI、`scripts/ci-*.sh`、本文件都用那个。`cd tools/zmodu && zig build` 会装到
`tools/zmodu/zig-out/bin/zmodu`（那是它作为独立包时的入口，`release.sh` 会 bump 它的 `build.zig.zon`）。
**两个二进制同名但不同位置**，调错就会用陈旧生成器跑出旧产物 —— 改完生成器请用**根**入口重建，并用
`ls -la zig-out/bin/zmodu` 确认时间戳是刚生成的。

**别在框架仓库根冒烟测试写文件的子命令（踩过一次）**：`module` / `api` / `event` / `health` / `config`
默认按 **CWD 相对**路径写 `src/modules/<name>/…` 与 `src/config.zig`，**没有任何"这里是不是一个应用"的检测**
（框架仓库自己有 `build.zig.zon`，所以它也拦不住）。本会话就有一次冒烟测试把
`src/config.zig` / `src/modules/health.zig` 直接写进了框架树，而且事后被误报成"并行工作的产物"。
所以：跑这些命令要用 `--dry-run` 或**临时目录**，跑完 `git status --porcelain` 自查有没有多出未跟踪文件。

## 工程 DO / DON'T（AI 必守）

| DO | DON'T |
|----|--------|
| `pub const routes` + `Router(State).scope.mountAll` | 新模块只写 `RouteGroup.get/post` 当默认 |
| 运行时注册（插件/SSE/后台）：`router.scope(p).get/ws`（**不进 catalog**，勿用于需鉴权审计的路由） | `server.group(...)`（**已移除**，编译期就会失败） |
| Path A：`jwtAuthFromCatalogWithPermissions` + `permissionGateWith(.rbac)` | 应用自签 PHP 形 JWT 再在 handler 里验一遍 |
| `generateTokenWithTenant(sub, roles, aud)`；roles=门户粗身份 | 在核心 JwtPayload 加 `type` enum；JWT 塞全量菜单树 |
| 自定义 `CatalogPermissionLoader(allocator, CatalogPermLoadInput)` 接业务表 | 三套门户 RBAC 硬塞进 `CatalogPermDb` |
| Handler 读 attrs：`user_id` / `tenant_id` / `permissions` | `@ptrCast(ctx.user_data)` 当 AuthInfo；handler 重复 Bearer 验签 |
| `user_data` = ComptimeRouter `*State` only | 把 AuthInfo / JWT 对象写入 `user_data` |
| 取路由 State：`ctx.state(T)`（WS `on_connect` / legacy `RouteGroup` 回调同用） | 手写 `@ptrCast(@alignCast(ctx.user_data orelse unreachable))`（`unreachable` 在 ReleaseFast 是 UB） |
| Legacy `rbacJwtMiddleware` / `jwtAuth` → 只读 `auth_info` | 新应用默认走 legacy 中间件 |
| `ctx.json` / `http.respondErr` / extractors | `sendSuccess`/`sendFail`；拼用户输入进 SQL |
| OTLP / Vault：`http(s)://`（TLS 走 `std.http.Client` 系统信任库）；x402 **fail-closed** | 默认放行支付 |
| `http.HttpClient`：`https://` 经 `std.http.Client`（OTLP/Vault/AI 出站共用；`requestStream` HTTPS 真增量） | 自签证书未入系统信任库即报 TLS 失败 |
| WS：`on_message(session, msg, kind)` — **text+binary**（`WsFrameKind`）；`writeBinary`/`writeData` | 假定只收 0x1；丢弃 0x2（会破坏 OpenIM protobuf） |
| WS 状态放 session：`on_connect` 里 `ctx.state(T)`，把服务指针存进 session；`on_message`/`on_close` 从 session 取（`ROUTE_TABLE.md` §2.3.1） | 模块级 `var g_service` 给 `on_close` 用——多实例共享、漏赋值就丢连接 |
| WS 路由：`ws_routes` 每项**显式** `.meta.auth = .public`（`ComptimeRouter.zig:734-758` 强制；非 public 或省掉 `.meta` 都是**编译错**，`permission`/`roles` 也被拒） | 省掉 `.meta`（`.auth` 默认 `.inherit` → 编译不过）；给 WS 路由挂 `permission`/`roles` |
| CSPRNG：`std.Io.randomSecure(io, buf)`（失败即 `error.EntropyUnavailable`，无回落；细则与审计豁免见 §Security「CSPRNG」） | `std.crypto.random`（本工具链无此声明）；`std.Io.random`（失败回落 pid+墙钟）；播种非加密 PRNG 取 challenge/令牌/盐 |
| sqlx：`Client.open` 后注意 pool/client 指针；CB 传 `io` | 在 ConnPool 上缓存失效的 `*Client` |
| 阻塞 TCP dial：`zmodu.netdial.connectBlocking(io, addr)`（std `posixConnect` 的 EINTR 重试撞 EISCONN 会 `errnoBug` panic —— 信号落进 dial 窗口 = 进程死；第 112 批）；**有超时**走 `netdial.connectTimeout` / `RaftTransport.connectTimeout`（POSIX + Windows/`connectTimeoutWindows` 同形有界；勿信 std `ConnectOptions.timeout`） | 新代码直接 `addr.connect(io, .{ .mode = .stream })`；或以为 Windows dial 仍无界 / 用 std 的 timeout 字段（工具链会 `@panic`） |
| sqlx 驱动链接：`-Ddb=sqlite\|postgres\|mysql\|all`（默认 `all`）；数据层不在 `data.sqlx`（zent 等）→ `.db = "none"` | 小系统用 `.db = "sqlite"`，勿默认三库全链；勿把自定义 options 模块 addImport 到 zmodu 模块上（`.db=` 才是唯一旋钮） |
| Runtime 监督树：`rt.spawnGroup(.one_for_one\|.one_for_all\|.rest_for_one\|.stop_group)` + `Supervision.group`；重建是原地 `deinit`+`init`（`docs/reference/RUNTIME.md` §14） | 让 handler 自己 `catch` 装作没事（错误预算就废了）；把声明 `run` 的 worker 放进会重建的组（spawn 报 `NotRestartable`） |
| Agent：`AgentSpec{.guard=…}` + 技能声明 `.action`（默认 `execute`）；`ai.ProposalPipeline` 走提议→风险→执行 | 裸 `Agent{}` 不设 `guard`（= **无界**）；用 `MemoryStore.formatContext` 给 agent 喂记忆（`0` = 任意 = 跨租户） |
| Agent 跑成 worker：webhook / cron 路径用 `ai.AgentWorker`（`rt.spawn(ai.AgentWorker, …)` 拿 `*runtime.Handle(AgentWorker, cap)`，再 `ai.agent_worker.post(handle, goal)`）；被拒/失败经 `on_result` 回报，不占监督预算 | 在请求线程里同步 `Agent.run`（`ai.trigger.Trigger.fire` 是同步的，会占住 handler）；把失败当 supervisor 错误反复重试 |
| 共享注册表：`zmodu.FrozenMap/FrozenStringMap`，启动期填充后 `freeze()` | 文件作用域裸 HashMap 在 worker 池上并发写（撕裂元数据 → 进程崩溃） |
| Runtime：模块里 `ctx.runtime()`（app 拥有：首次创建即启动 ticker；`stop()` 先 join worker 再停模块） | 模块里自己 `Runtime.init`（线程没人 join）；在模块里 `rt.shutdown()`（提前打断别的模块的 worker） |
| 文档/注释里的 builder 片段：先 `var b = zmodu.builder(allocator, io); defer b.deinit();` 再链式 | 写 `builder(…).withName(…)`（临时值是 `*const`，编译不过）；注意 `src/test/DocSnippets.zig` 只抽查围栏代码块/文档注释里的 5 种形状（builder 临时值直链、`try app.runtime().…`、`Application.init(allocator…)`、`ctx.json(<数字>, .{…})`、`ctx.paramInt("…")`），并非全量编译文档 |
| 跨模块查公开契约用 `zmodu context --module <name>`（或 MCP `zmodu_context` 带 `module`）：只返回公开面文件、`pub fn` 签名、`pub` 类型、`routes` 与 `dependencies`，无需读对方整个 `service.zig` | 为找一个公开方法 Read 对方整个实现文件再 import 私有 `persistence.zig` |
| 写路由 `.auth = .jwt` 时：必须同写 `.permission`（login-only 接口写 `.permission = ""`）——生成模板/SKILL 已对齐；`audit` b34 非阻断提醒缺失项 | 只写 `.auth = .jwt` 不写 `.permission`（在 RBAC 门下走默认/登录策略） |
| audit 基线与增量：`zmodu audit` baseline 按行号+内容 hash 二级匹配（上方加行不误报新增），日常用 `--new-only` / `--files a,b`；`rules.json` `rules` 支持 `severity:"warn"` 与 `b3.allow_format_literals`，`-u` 前先 review | 看到 FAIL 就无脑 `zmodu audit -u`（会把真违规洗进基线） |
| 错误体统一：启动期 `http.useRfc7807Errors()`（链内 + 路由前一次到位） | 写链尾中间件改 404 体（需把 `moduleGate` 降成 `.unknown = .allow`）；靠 `curl` 才发现形状不一致 |
| 单 gate 换形状：`.reject = http.problemReject`（`ModuleGateConfig` 也支持 `reject`） | 为改 404 体而放弃 `.unknown = .deny` |
| handler 问门户：`ctx.permissionMatches("portal:user\|portal:shop")`（与路由声明同表达式） | handler 重写门户检查只认一侧（OR meta 会被窄化成 403） |
| 上传：`http.extractMultipart(ctx, mp)` + `http.UploadGuard.checkForm(&form, …)` | 只查扩展名 / 只信 `Content-Type` / 放行 SVG（脚本容器 → stored-XSS） |
| 上传限额：`Multipart.Config.forBodyLimit(n)` 与 `Server.Config.max_body_size` 用同一个数 | 只设 `Multipart.Config.max_total_bytes`（服务端 8MB 先 413，它永不触发） |
| 高并发/热路径：`rt.spawn(W, init, cap)` + 邮箱（状态单线程独占，无锁）· 完整见 `docs/reference/RUNTIME.md` | 多个线程共享可变状态再加锁；把 L0 热事件塞进 `app.eventBus`（那是 L1 业务事件通道） |
| 队列满时必须显式处理：`catch error.Full` → 丢弃/合并/退避，并读 `stats().dropped_full` | 让队列"自己长大"（邮箱容量是 comptime 有界的，`error.Full` 是唯一出口） |
| 定时器只投消息：`handle.after(ms, msg)`（在 worker 线程上处理） | 在 ticker 线程上跑业务回调（会破坏 worker 的单线程状态所有权） |
| 运行时是 opt-in：不调用 `app.runtime()` 就零线程、零定时器（v0.16 起） | 为普通 CRUD API 引入 worker（多一层，没有收益） |
| 会持续失败的 worker 用 `spawnActor` + `max_errors`/`window_ms` 预算（停 + 计数），需要现场判断就声明 `onError` | 让"每条消息都出错"的 actor 永远只记录不停止（线程活着、邮箱在收，但是个 CPU 黑洞） |
| 一个事件多个消费者且发布方不能等：`runtime.HotBus(E,N)` + 启动期 `subscribe(...)` + `freeze()` | 把 L0 扇出接到 `app.eventBus`（L1 会分配、可慢），或在热路径上自己遍历订阅者加锁 |
| 长尾 worker 用池化：`Runtime.initWithOptions(.{ .scheduler = .{ .max_pooled_workers = N } })` + `spawn(W, .{}, .{ .capacity = c, .mode = .pooled })`；应用里用 `builder.withMaxPooledWorkers(N)`（`Application.Config.max_pooled_workers` 同理）；跑起来的参照是 `examples/runtime-workers` 的 audit 那一环（`[pool] … dispatched>0`） | 不声明就用 `.pooled`（`error.PoolNotConfigured`）或超过声明上界（`error.PoolCapacityExceeded`）—— 上界是硬上限，环容量按它算 |
| `.pooled` 只给消息驱动 worker（`Message` + `handle`）；`run` 型必须 `.dedicated` | 把 `.pooled` 给 `run` 型（编译期报错，`scripts/check-pool-guard.sh` 兜底）；把 `poolStats().ready_push_failures` 当背压读数 |
| 就绪环的 token 是"一个 worker 的调度权"，不是消息：环满 = 调度器失联（断言 + 计数，不是丢） | 把环满当普通满队列丢掉（丢一个 token = 那个 worker 永久不再被调度，邮箱却继续收） |
| 模块依赖靠 `build(.{...})` 的编译期图检查拦住（环/缺失/自依赖/重名/`allowed_dependencies`，报错带环路径）。跨模块只 import 对方公开面（默认 `service.zig` / `api.zig` / `model.zig` / `events.zig`），并写入 `dependencies`；跨模块事务走对方 `service.zig` 再导出的 `Tx`（`pub const Tx = persistence.Tx` 或 `.Tx` 字段）。`root.zig` 只给 `main` 和测试 | 跨模块直接 `@import` 对方的 `persistence.zig` 或 `root.zig`；公开文件整模块再导出私有文件，包括先 import 再 `pub const` 别名（`zmodu doctor` 与 `zmodu.modulith.verify` 会失败）。`--allow` 不能用来放行私有文件 |
| 一个模块里再拆业务域时声明 `Module.domains`（`path` / `public` / `allowed` / `owns` / `interfaces`），跨子域只 import 对方公开文件或命名接口；模块根和 `Module.aggregate` 目录里的组合文件也只能碰子域公开面，`module.zig` / `root.zig` 可以组合内部文件 | 子域目录没有声明就互相 `@import` 对方的 `persistence.zig`，或让聚合文件直接 import 子域私有文件（`doctor` 对声明了 domains 的模块会失败） |
| 交付前跑 `zmodu doctor` 与 `zmodu harden`（阻断项 exit 1，可直接进 CI）。harden 查组合根接线与上传、query/路径租户、弱熵；同模块里只有 service / persistence / module / root / test 文件可以 import `persistence.zig`。`Module.public` 不能列出 `persistence.zig`、`root.zig`、`module.zig`。`@import` 的名字、`(` 和路径之间可以有空格、换行或注释，检查仍然生效 | 声明无法执行的架构规则（如"domain 不许 import db"却只在文档里写 —— 编译期看不到 import，交 `doctor`）；让 `api.zig` 或 `events.zig` 直接 `@import("persistence.zig")` |
| 集群读侧：`view.acquire()` → 用 → `release()`；选节点 `view.pick(key)`（rendezvous） | 在 handler 里直接读 `ClusterMembership` 的可变表（那是维护循环的状态），或为读它加锁 |
| 多节点 Raft：`own_key`/`peer_keys` + `.allow_shared_cluster_secret = false`；`snapshot_threshold_entries` 用 `recommended_snapshot_threshold_entries`（或 `withRecommendedLogCompaction`） | 生产只配一把 `cluster_secret`（持钥可冒充任意节点）；阈值保持默认 0 让日志无界增长 |
| `MessageQueue`：只用 `in_memory` / `nats`（**publish 向**；`Consumer` 只记 topic 名，无投递循环；NATS 臂无 consume）——拉取走 `InMemoryBackend.consume` / `NatsClient.subscribe*`；Kafka 走 `KafkaConnector`，Redis 走 `data.redis` | 指望已删除的 `.redis`/`.kafka` stub 臂；把 `createConsumer` 当活订阅 |
| Fluvio：装 CLI 或注入 `Transport`（`FluvioNative`）；无后端 → `error.FluvioUnavailable` | 假定无 CLI 时 produce 仍“成功”（旧 stub 已删） |
| 发布是单写者整份替换；`error.ReadersBusy` 当作"下个 tick 再发" | 把 `ReadersBusy` 当致命错误重试到死（读者卡住时该跳过这次发布） |
| 取参数：路由占位 `pathParam`；form/query 用 `requestParam`（form 优先）或 `nestedParam`（点号路径） | 以为 `ctx.param` 会回退到 query/form（它只读路由占位符） |
| 应用 root 接 `pub const panic = zmodu.panicHook`（panic 时输出当前请求 METHOD/path） | 请求路径 `catch unreachable` / `@panic`（audit b19–b21 拦截） |
| 生产配置 `max_connections` + `header_timeout_ms` + `body_timeout_ms`（连接洪泛/slowloris/Slow-POST）；keep-alive 静默可另设 `idle_timeout_ms`（`0`=继承头预算）；高 QPS 根用 `smp_allocator`；发布前 `zig build soak` | 只设 `request_timeout_ms` 就当防住了慢连接（它只管 handler 阶段，`body_timeout_ms` 默认 30 s、`0` 关） |
| 高并发 HTTP/1.1 keep-alive（`c >= 50`）：`Server.Config.io_mode = .reactor`（`kqueue`/`epoll` 分片，环境变量 `HTTP_IO_MODE=reactor`）；含同步 DB/RPC 时配 `reactor_worker_threads` + `reactor_worker_queue_cap`（过载回 503），指标看 `http_reactor_*`；H2/WS/SSE 自动无损移交 fiber | 试图靠调大 `std.Io.Threaded.async_limit` 解决 keep-alive 尾延迟（`Group.concurrent` 不走 `async_limit`，仍是一连接一 OS 线程） |
| 租户来源：JWT `aud` → attr（`.tenant_source = .attr`） | 从 query 取租户（`.query` 可被客户端篡改，audit b22 拦截） |
| SQL 决策卡（两栈正交，勿混事务）：内置 sqlx → `Repository(T)` / `data.scopedQuery(T, exec, tenant_id)` / `SqlxBackend.withTx` / `queryRowOptional`；zent ≥1.3.0 → `export-schema -- --search/--table` + `QueryOptions` + `QueryBuilder.apply` / `setFields` / `paged()`（唯一 tiebreaker）/ `withPrivacyFromCtx` / `zmodu_zent.optionsFromZentPool`，实体转纯 DTO 用 `zent.dto.dupeRow`，`.Sensitive()` 对外用 `toMaskedJson`，裸 SQL 优先 `zent.scope.renderScoped`（防 `$1` 撞号）或 `renderArgs` + `check_sql --preview` / `check-ai-sql.sh`（`.db = "none"` on zmodu，详见 `AI_SQL_CONTRACT.md（zent 上游）`）。详见 `.agents/skills/zmodu/SKILL.md` | 把 `data.scopedQuery` 写进 zent 项目，或把 zent 事务与 `data.sqlx` 事务混用；无谓词 `ScopedQuery.delete()` 删光一个租户（默认被 `TenantWideWriteRequiresPredicate` 拦截） |
| 生产一行接入：`http.productionProfile(&server, .{...}, &state)`（背压+`idle_timeout_ms`+安全+`/metrics`+`/health/*` 黄金信号） | 在 `router.mountAll`/`addRoute` 之后再挂全局中间件（`addRoute` 注册时快照中间件链） |
| WS 出站：`Server.Config.ws_write_timeout_ms` + `WsFramer.isWritable()` 丢帧 | 对不读的慢客户端无限阻塞写（会卡住写线程与 `ConnectionRegistry` shard 锁） |
| 沙箱 CI：`zig build test -Dnet-tests=false` 跳过 socket 测试 | 在无 loopback 权限环境里跑默认套件（网络用例会失败/抖动） |
| 只跑匹配的测试：`bash scripts/test-fast.sh --filter <测试名子串> [--db all]`（运行期过滤；命中 0 个 → exit 2 并说明未验证任何东西） | `zig build test -- --test-filter X`（0.17 的 build runner 把 `--` 之后的参数全丢掉：跑全套 ~47s 仍 exit 0）；或 `zig test src/root.zig --test-filter X`（缺 `build_options`/驱动链接，且产物二进制运行期拒收该 flag） |
| 需要"确实重新执行过"的证据：`bash scripts/test-fast.sh --force-run`（或 `-Dtest-force-run=true`） | 以为第二次 `zig build test` 会重跑 —— Zig 连 test **运行**结果一起缓存，直接显示 `run test cached`，测试没执行、也没有任何计数 |
| 多副本后台任务：`cron.setLock(...)` / `runner.setLock(...)`（`zmodu.DistributedLock`，表锁按 DB 自动分方言） | 多副本直接跑 cron / 迁移（每个副本都会执行 = 重复副作用、并发 DDL） |
| 长流程收尾：`SagaStep.timeout_seconds` **必须设**（`0` = 关掉预算）；进程重启后接 `zmodu.TransactionJournal.initWithBackend(...)` + `recover()`，把悬挂（in-doubt）事务交人工处置 | 让某步卡死把 saga 永久挂在 `running`（`timeout_seconds = 0` 就是关掉预算）；重启后对 in-doubt 事务装作没发生 —— `recover()` 只**报告**，不会自动重试/回滚 |
| 指标标签用 `ctx.route_template`（模式）；用 `createCounterFamily` 限基数 | 把原始 path / id / 用户输入塞进 label（基数爆炸） |
| 公开但可能带身份的接口用 `auth = .optional`（有 token 就注入身份、永不 401） | 用 `.public` 后又在 handler 里手写 token 解析（或再加一条 `.jwt` 路由） |
| 启动跑 `zmodu.Preflight.run(...)`（env/secret/DB/迁移/时钟；Darwin 可加 `threadedIoBudgetCheck`） | 用占位 JWT secret 或默认配置上线（预检会拦，别绕过） |
| 生产接线的参考实现看 `examples/tenant-mgmt`（`productionProfile`）与 `examples/zmsaas`（Preflight + 池/积压指标） | 让示例停在上古手工接线（文档承诺、旗舰不用） |
| 换 JWT 密钥走 `JwksKeyRing` + `setKeyring`（带 kid，新旧双验） | 直接改 secret 重启（全员强制重登；或留下无法验证的旧 token） |
| outbox 用 `consumer.setMetrics` + `startPolling`；池/积压用 `metrics.setScrapeHook`；**运行时用 `Runtime.MetricsBridge` + `setScrapeHook`**（`messages_dropped` / `timer_lag_ms` 只在这里看得见，HTTP 侧完全无感；池化后还有 9 条 `zigmodu_runtime_pool_*`（阻塞池另有 9 条 `blocking_pool_*`），其中 `pool_claimed` / `pool_ready_push_failures` 是 `RuntimeStats` 里根本没有的读数；**公平性另有 6 条 `pool_wait_max_ms_*` / `pool_starvation_events_*`**（§12.17 的实测，`starvation_events` 必须恒0），runtime 指标共 **37 条**） | 只盯 HTTP 指标（outbox 停投、池打满、邮箱打满、ticker 饿死在 HTTP 层完全看不见） |
| 新增 `pub` 导出的组件时，**同时**写一条真正实例化它的测试（调用链要打通，不只是 `@import`） | 只导出、没调用者 —— Zig 惰性分析函数体，签名过期/编译不过要等用户真正调用才炸（`LogRotator` 就这么烂了很久） |
| 租户模型上声明 `pub const sql_tenant_column: ?[]const u8 = "tenant_id"`（`zmodu scaffold` 已默认生成）——隔离变成编译期强制 | 靠"记得调 `*ForTenant`"：无作用域变体在租户模型上照样跨租户返回 |
| 跨租户是合法需求时写 `*Unscoped`（`findByIdUnscoped` …），让危险操作在代码里一眼可见 | 为了绕过守卫而删掉 `sql_tenant_column` 声明 |
| 需要请求预算落到存储时 `orm.withContext(ctx.sqlContext())`（一次覆盖该请求所有查询）；裸 sqlx 用 `*Ctx` 变体 | 以为 `request_timeout_ms` 会中止慢查询 —— 它只在 handler 返回后补一个 408 |
| handler 日志用 `ctx.logScope("module")`（已带 trace_id） | 用 `LogScope.scope("module")` 而不带 id —— 漏了不报错，只是静默丢关联 |

### Selective SQL linking（消费者）

```zig
// build.zig — 只链实际用到的驱动（减小 dylib 依赖；ReleaseSmall 省几十 KB 量级）
const zigmodu_dep = b.dependency("zmodu", .{
    .target = target,
    .optimize = optimize,
    .db = "sqlite", // 或 "postgres" | "mysql" | "sqlite,postgres" | "all"
});
```

框架自测必须用默认 `-Ddb=all`（`zig build test`）。窄化 `-Ddb=` 只适合应用/示例构建。

**跨平台编译**：探测是**面向目标**的——主机路径（Homebrew、`/usr/include`、pkg-config）只在 `target` 就是构建机时才用（按 `b.graph.host` 的解析三元组比较），所以外来目标不会再把主机的 `-I`/`-L` 交给链接（那正是"Mac 上出 Linux 产物时 `ld` 拿到 Mach-O 的 `libmysqlclient.a`、换来 191 行未定义符号"的原因）。带驱动要给**目标平台**的库：`XCOMPILE_ROOT`（或 `ZENT_XROOT`）指向 sysroot / 发行版 rootfs，单驱动可用 `SQLITE_LIB` / `PQ_*` / `MYSQL_*` 压过；都没有时构建脚本**只警告一次**（`-Ddb=none` 既不探测也不警告）。glibc 目标还须写 glibc 版本（`-Dtarget=aarch64-linux-gnu.2.34`，否则 `@GLIBC_2.34` 一屏未定义符号）。跨目标**跑不了测试**，且内存大头是优化等级不是"跨"：ReleaseSafe/Fast ~0.86 GB vs Debug ~0.27 GB，只编产物用 `-Doptimize=ReleaseSmall`（~0.42 GB）或 Debug，配 `-j2 --maxrss 1G --skip-oom-steps`。实测数字与配方 → **[`docs/guide/SQLX_DRIVERS.md`](docs/guide/SQLX_DRIVERS.md) §12**。

权威细则（取值表、stub、`DriverNotEnabled`、scaffold、symlink/Windows、体积预期）→ **[`docs/guide/SQLX_DRIVERS.md`](docs/guide/SQLX_DRIVERS.md)**。

权威细则与接线样例 → `docs/guide/BEST_PRACTICES.md`「JWT / 多端身份」· `docs/reference/ROUTE_TABLE.md` §7。

## Critical Rules (MUST follow)

### Zig 0.17.0 — what's REMOVED
| Removed | Replacement |
|---------|-------------|
| `std.Thread.sleep()` | busy-loop or `std.Io.sleep()` |
| `std.Thread.Mutex` | `std.Io.Mutex` — needs `io` param: `.lock(io)` / `.unlock(io)` |
| `std.Thread.WaitGroup` | no replacement; use `std.Io.Group` |
| `std.time.timestamp()` / `std.time.milliTimestamp()` | 时长/截止/超时：`Time.monotonicNowSeconds()` / `Time.monotonicNowMilliseconds()`；入库时间戳（墙钟，可回拨、差值非时长）：`Time.wallClockSeconds(io)` / `Time.wallClockMilliseconds(io)` |
| `std.time.microTimestamp()` | same |
| `std.os.getpid()` | `@intFromPtr(&seed)`（pid **形状**的值；**不是**熵源 —— 熵一律走 `std.Io.randomSecure`，见下） |
| `std.fs.cwd()` | `std.Io.Dir.cwd(io)` |
| `std.fs.File` | `std.Io.File` — needs `io` param everywhere |
| `std.posix.empty_sigset` | `std.posix.sigemptyset()` |
| `sigaction()` returns error | returns `void` in Zig 0.16 |
| `ArrayList(T).init(alloc)` | `ArrayList(T).empty` + pass allocator to each method |
| `file.writeAll(data)` | `file.writeStreamingAll(io, data)` |
| `buf.writer(allocator)` | `allocPrint + appendSlice` pattern |
| `std.hash.crc.Crc32Iscsi` | `std.hash.crc.@"CRC-32/ISCSI"` (0.17-dev≈1422+); use `@hasDecl` shim if supporting both |

### Zig 0.17.0 — deprecated (still compiles; migrate on sight, removed after 0.18)
| Deprecated | Replacement |
|------------|-------------|
| `std.fmt.allocPrint(a, fmt, args)` | `a.print(fmt, args)` — receiver move, same error set |
| `std.fmt.allocPrintSentinel(a, fmt, args, s)` | `a.printSentinel(fmt, args, s)` |
| `std.debug.runtime_safety` | `std.lang.Optimize.runtimeSafety(builtin.mode)` — ask about **your** module's mode |
| `std.builtin.…` | `std.lang.…`（`Type` / `SourceLocation` / `CallingConvention` …；std.zig:68 "To be removed after 0.17.0"） |
| `@import("builtin").{cpu,os,abi,object_format}` | `builtin.target.{cpu,os,abi,ofmt}`（release notes §@import("builtin") Deprecations，**0.18.0 移除**） |
| `std.heap.DebugAllocator` | `std.heap.SafeAllocator`（批 141 已迁移两处 harness 根） |
| `std.meta.hasDecl` / `std.mem.trimRight`/`trimLeft` | `@hasDecl` / `std.mem.trimEnd`/`trimStart` |

> 全仓扫描结论（批 146）：框架 `src/` 已无 `allocPrint`；残留只在 `tools/zmodu`（239）与
> `examples/`（67）——已一次性迁移 304 处 + 2 处 `runtime_safety`，`zmodu audit` b25 的
> "分配调用"模式表同步加了 `print(`/`printSentinel(`，否则新拼写会从该规则下漏过。
>
> 批 148：`builtin.os.tag` 相关 48 处（`src/` 18 文件）迁到 `builtin.target.*`；
> `std.builtin.*` 本仓仅 1 处（`examples/zent-modulith/src/zent_crud.zig`）已迁。
> 注意 `builtin.object_format` 的替代名是 **`target.ofmt`**，不是 `target.object_format`。

### Zig 0.17.0 — patterns to USE
```zig
// ArrayList: .empty + explicit allocator
var list = std.ArrayList(T).empty;
defer list.deinit(allocator);
try list.append(allocator, item);

// Mutex: needs io
var mu: std.Io.Mutex = .init;
mu.lock(io) catch return;
defer mu.unlock(io);

// File I/O: always pass io
const file = try std.Io.Dir.cwd(io).createFile(io, path, .{});
defer file.close(io);
try file.writeStreamingAll(io, data);

// Env vars: use init.environ_map in main (Zig 0.17 Init)
if (init.environ_map.get("HTTP_PORT")) |p| { ... }

// Time: always use Time.zig
const now = Time.monotonicNowSeconds();
const now_ms = Time.monotonicNowMilliseconds();
```

## Architecture Rules

### HTTP routing (ComptimeRouter — preferred)
- Modules declare `pub const routes` + `module_name` + `nest`; wire with `http.Router.scope.mountAll`
- **Path params**: 每条路由最多 8 个 `{…}` 段（`RouteParams.MAX`）；超了是**注册期** `error.TooManyRouteParams`（`Router.addRoute`/`Server.addRoute`，过去是静默 404）
- Auth stack (Path A): `jwtAuthFromCatalogWithPermissions` + `permissionGateWith(.{ .mode = .rbac })` + optional `moduleGate`
- Auth (v0.15.31+, §7.2): 非 JWT 后端用 `authFromCatalog(slot, backend)` + `AuthBackend`（内置 `jwtBackend`）；拒绝信封 `AuthRejectFn` / `envelopeReject(.thinkphp)`；handler 读 `ctx.userId()/requireUserId()/tenantId()`；信封方言 `ctx.setEnvelope` + `ok/fail/unauth/paginated`；租户 `tenantResolver`；路由级 `RouteMeta.roles`；token 提取 `extractTokenAny`；CI 审计 `Testkit.auditAuthCoverage`
- Permissions: `catalogLoaderFromTable` / `CatalogPermDb.loaderFromClient`，或多主体自定义 loader（`CatalogPermLoadInput{ sub, aud, roles }`）
- Multi-portal: JWT `roles` = 门户；业务 RBAC → `permissions` CSV + `portal:*` — §7.1（**无**框架 `type` claim）
- Attrs: middleware 写 `user_id`/`tenant_id`/`permissions`；handler **只读 attrs**
- Legacy JWT 中间件只写 **`auth_info`**；禁止 `@ptrCast(user_data)` 当 AuthInfo
- **Route state**: `ctx.state(T)` 取 ComptimeRouter `*State`（WS `on_connect`/`on_close`、legacy `RouteGroup` 回调同用）；缺 state 返 `error.NoRouteState`，别写 `@ptrCast(@alignCast(ctx.user_data orelse unreachable))`
- **Extractors**: `extractPath` / `extractQuery` / `extractJson` / `extractJsonValidated`
- **Errors**: `respondErr` + optional `setErrorMap`（RFC 7807）
- **Scope MW**: `Scoped.use` before mount（legacy `RouteGroup.use` 同理）
- **Runtime routes**: `router.scope(prefix).get/post/ws` — trie + scope middleware, **not** in
  catalog（`permissionGate`/OpenAPI/`auditAuthCoverage` 看不到）；`server.group` 已移除
- **Testkit**: `dispatch`（`DispatchOptions.query` 传 percent-encoded 原样串，与 path 自带 `?…` 可共存）/ `signBearerToken` / `openMemorySqlite` / `SseRecorder`
- **SSE**: `http.sse(ctx)`（设 `streaming`）+ `SseSpec`/`sse_routes` + `lastEventId`
- **Profiles**: `applyHttpDefaults` + `applyResilienceDefaults`
- **OpenAPI**: `openApiParamsFromStruct` + `RouteMeta.openapi_params`；`openApiRoutes` / `swaggerUiHandler` / `scalarUiHandler` HTML 零配置一键挂载 UI
- **Outbox**: `zmodu.outbox.*`；幂等 `idempotencyMiddleware`（header `idempotency-key`）
- Guide: `docs/reference/ROUTE_TABLE.md` · recipes: `docs/archive/status/FRAMEWORK_BACKLOG.md`

### Imports
- NEVER use `zmodu.http_server` — use `zmodu.http.Context`
- NEVER use `zmodu.orm.Orm(...)` — use `zmodu.data.Repository(T)`
- NEVER use `zmodu.PasswordEncoder` — use `zmodu.security.PasswordEncoder`
- Domain files are CANONICAL: `http.zig`, `data.zig`, `security.zig`, `observability.zig`
- 数据层默认 = 框架自带 `data.sqlx` / `data.Repository`（`SqlxBackend` 是自带 backend）；**zent 是平行栈**（`docs/reference/ZENT.md`），按 git tag 在应用/示例里单独引入，**不是框架依赖**，两者不共享驱动与事务

### Module lifecycle
```zig
pub const info = zmodu.api.Module{
    .name = "order",
    .description = "Order management module",
    .dependencies = &.{"user", "product"},  // module names, NOT import paths
};

pub fn init() !void {}   // deps before dependents
pub fn deinit() void {}  // reverse order
```

模块状态用 `initWith(ctx)` + `ctx.state(T)`（按 Application 实例键控，deinit 时逆序拆除），
**不要**用文件级 `pub var`——它跨 app 实例存活，多相位验收/多 app 测试会读到上一轮的值。

### Error handling
- Use `ZmoduError` from `zmodu.ZmoduError` (NOT raw `error{...}`)
- Log errors — never **swallow** a failure you depend on. `catch {}` on an I/O or DB call whose result the rest of the code needs is a violation (audit `b10`); on *best-effort cleanup* — `errdefer` teardown, a `rollback` you can no longer act on, `sendError` writing to an already-failing response — the original error is what matters and the cleanup failure is secondary, so a bare `catch {}` is idiomatic there. **但两条链的口径不同，别只看这一条**：`zmodu audit` 的 b10 豁免是**整行子串匹配** `errdefer` / `rollback` / `sendError`（行尾注释、`self.rollback_cmd`、`self.sendError_queue.peek()` 这类同名列同样会被豁免——实测如此），`// audit: ignore b10` 也必须与该行同处一行；而 `zig build check` 的 hot-path catch 扫描（`scripts/check-production.sh`）**不豁免这三类、也没有 ignore 标记**，在它 `ENFORCED_PREFIXES` 下的生产代码里写这三种形状照样判红。要两边都过就按扫描器的口径写：`catch |err|` + 非空 body（清理场景可以只降级成 debug 日志）。
- 「分配后失败即丢」（inline alloc）同样有两条链，且**仓库侧那条更严**：`scripts/lib/zig-scan.awk` 的 `inline_alloc` + `inline_alloc_owned`（经 `check-production.sh` 的 `INLINE_ALLOC_ENFORCED` **强制**，exit 非 0）比 `zmodu audit` 的 **b25** 多认半条 —— `*Owned(` 交接 helper 上的内联分配；b25 只扫消费方应用代码（`src/modules/**`），且不含那半条（`putOwned` 是框架内部名）。两条共同盲区：**首参本身内联**的写法（`put(try dupe(k), try dupe(v))`）都看不见。细则见 `docs/guide/BEST_PRACTICES.md`「实践 ↔ 门禁一致性」§F。
- Use `zmodu.Result(T)` for fallible operations

### Security
- Passwords: `sec.PasswordEncoder` (PBKDF2-HMAC-SHA256, 100K iterations)
- JWT (new apps): `AppSecurity` + `generateTokenWithTenant` + catalog JWT + `permissionGateWith(.rbac)`
- JWT (legacy only): `rbacJwtMiddleware*` / `sec.auth.jwtAuth*` → `auth_info` only
- Secrets: `SecretsManager`（env > file > vault KV v2）；`http(s)://` 均可，HTTPS 用系统 CA
- CSRF: `http_middleware.csrf()` double-submit cookie。**默认不采信 `X-Forwarded-Host`/`Proto`**（要求前置代理把外部
  host 写进 `Host`）；确有反代时 `csrfWith(.{ .trust_forwarded_host = true })`，前提是代理**每个请求都覆写**这两个头。
  `csrfWith(.{ .sign_key = k })` 让 token 变成 `nonce.HMAC-SHA256`（`csrfMintSignedToken` 签发，常数时间比较）。
  **`csrf()` = `csrfWith(.{})`，两条路径都要求中间件在 `user_data` 上拿到 `CsrfConfig`**（手工 `mw.func(ctx, next, null)` 会 panic）。
- 响应压缩: `http.compressionMiddleware`（`CompressionConfig`，deflate/zlib 容器；默认 `min_size = 1024`、类型白名单、
  候选类型无条件加 `Vary: Accept-Encoding` 并与已有值合并、只有变小才替换且此时**移除 `Content-Length`**）。不做 brotli/zstd
  与流式增量压缩；`ctx.streaming` 跳过。装在 security headers 之后、且**别对已经压过的响应重复装**
- CSPRNG: `std.Io.randomSecure(io, buf)` —— 每次系统调用，失败即 `error.EntropyUnavailable`，**没有回落**
  （`src/security/ApiKeyAuth.zig:129` · `PasswordEncoder.zig:24` · `SecurityModule.zig:290` · `src/kit/random.zig:17,42`）。
  熵入口要 `io`：忘了传是**编译错误**，这是有意的。
  **不要**用 `std.crypto.random`（本工具链上不存在，实测编译不过）、也**不要**用 `std.Io.random`
  （它的文档明写失败时回落到 pid + 墙钟 + ASLR —— 那正是 §"CSPRNG" 这条修掉的缺陷类别）、也不要**播种**
  非 CSPRNG 的 PRNG 来取 challenge/nonce/令牌/盐值（`std.Random.DefaultPrng` = `Xoshiro256`，种子由调用方
  自己拼：时钟 ^ 指针即可复现，`src/web4/challenge.zig` 就这么签发过可预测的防重放 challenge）。
  `check-production` 的熵扫描 + `audit` b24 已把「播种非加密 PRNG」纳入；豁免是**逐处**的人工评审，
  不落仓库目录白名单：`check-production` 看 `scripts/lib/zig-scan.awk` 的 `ENTROPY_OK` 表，`audit` 用
  `// audit: ignore b24 <缘由>`（测试固定种子做可复现属于正当用法）。
- x402: fail-closed；dev 才注入 `verifyPaymentAllowAll`。**`X402Store` 是台账不是校验器**：它只持久化发票并记录"每张恰好核销一次"，校验**始终**走 `X402Config.verifier`（配了 store 也一样）；把两者混同会让任意客户端自报 tx hash 就过关。发票另**绑定付款人**（签发时记 `payer_did`，来源是 attr 不是 header；核销不符 → `payer_mismatch`/403 且不消耗发票）——所以 `x402Middleware` 必须挂在身份中间件**之后**。

### Multi-tenancy (optional)
- Default column `tenant_id`；ZigShop 风格用 `app_id`：
  ```zig
  zmodu.setTenantColumn("app_id");
  ```
- 模型字段名必须与列名一致；codegen：`zmodu … --tenant-column app_id`
- JWT `aud` → catalog 中间件写 attr `tenant_id`（SQL 列名可仍是 `app_id`）
- Details: `docs/reference/ARCHITECTURE.md` § Multi-Tenancy

### Observability / protocols (recent)
- OTLP: `OtlpExporter.exportSpans` → `http(s)://` + retries（HTTPS 经 std.http.Client）
- gRPC：unary + stream 四态；HTTP/2 priority / h2c / `Http2Tls` sidecar ALPN
- **HTTP/2 现在跟随 H1 的限额与超时**（`Server.http2ServeOptions` 是唯一构造点）：`max_body_size` / `header_limits`（解压后头列 16 KiB、100 条，并通告 `SETTINGS_MAX_HEADER_LIST_SIZE`）/ `header_timeout_ms`（空闲读超时，超时 GOAWAY `ENHANCE_YOUR_CALM`）。**两处对 h2 是新行为**：过去 h2 既无头列预算也无空闲超时（浏览器挂着的 h2 连接现在会在 10 s 空闲后断开）；`header_timeout_ms = 0` 可关，但会同时关掉 H1 的 slowloris 闸门
- Kafka CG：assignor（含 cooperative_sticky）+ `acknowledgeRevocation`；live 需 `KAFKA_BOOTSTRAP`

## Generated Code Patterns

### HTTP — ComptimeRouter（默认生成这个）

```zig
const http = @import("zmodu").http;

pub fn OrderApi(comptime Service: type) type {
    return struct {
        const Self = @This();
        service: *Service;
        pub const module_name = "order";
        pub const nest = .{"orders"};
        pub const State = Self;

        pub const routes = [_]http.RouteSpec(State){
            .{ .method = .GET, .path = "{id}", .handler = getOrder, .meta = .{ .auth = .jwt } },
            .{ .method = .DELETE, .path = "{id}", .handler = cancel, .meta = .{ .permission = "order:cancel" } },
            .{ .method = .POST, .path = "login", .handler = login, .meta = .{ .auth = .public } },
        };

        fn getOrder(ctx: *http.Context, self: *State) !void {
            const id = try ctx.paramInt(i64, "id");
            // tenant: ctx.getAttr("tenant_id") — 勿再验 Bearer
            _ = self;
            _ = id;
            try ctx.jsonStruct(200, .{ .ok = true });
        }
        fn cancel(ctx: *http.Context, _: *State) !void { try ctx.jsonStruct(200, .{ .ok = true }); }
        fn login(ctx: *http.Context, _: *State) !void { try ctx.jsonStruct(200, .{ .token = "..." }); }
    };
}

// main: CatalogSlot → jwtAuthFromCatalogWithPermissions → permissionGateWith(.rbac)
//       → router.scope.mountAll(.{ order_api, ... }) → catalog_slot.set(try router.finish())
```

### HTTP — runtime routes（不进 catalog）

```zig
var scope = router.scope("/api");
try scope.get("users/{id}", getUser, null); // 路径无前导 /
fn getUser(ctx: *http.Context) !void {
    const id = try ctx.paramInt(i64, "id");
    try ctx.jsonStruct(200, .{ .id = id }); // NOT sendSuccess/sendFail
}
// `server.group(...)` / `http.RouteGroup` 已移除；需要鉴权/OpenAPI/审计的路由
// 必须走 `routes` 表。
```

### Database
```zig
var db = try data.Client.open(allocator, io, .{ .driver = .sqlite, .path = "app.db" });
defer db.deinit();
const repo = data.Repository(model.User){ .backend = backend };
const users = try repo.list(page, size);
```

### Events
```zig
// 应用级共享总线（ThreadSafeEventBus，Application 持有）：
// 模块在 initWith(ctx) 里取总线/注册服务；容器在 start() 完成后冻结。
pub fn initWith(ctx: *zmodu.ModuleContext) !void {
    const bus = try ctx.eventBus(MyEvent);
    try bus.subscribe(myHandler);
    const db = ctx.service(sqlx.Client, "db"); // Builder.withService 预注册
}
// 外部（handler/测试）: const bus = try app.eventBus(MyEvent); bus.publish(.{ .id = 42 });
// 单线程局部用途才用裸 EventBus/TypedEventBus（非线程安全）。
```

## File Organization

```
src/modules/{name}/
├── model.zig          # 行形状、枚举；不写 SQL
├── persistence.zig    # 参数化 SQL；可选 pub const Tx
├── service.zig        # Cmd/Result；beginTx；写 outbox
├── api.zig            # routes / handlers；禁止 SQL
├── events.zig         # EventBus 类型（可选）
├── module.zig         # info + init/deinit
└── root.zig           # barrel
```

无 `ext/`、`handler.zig`、`service_ext.zig` 分裂层（除非既有仓库已有）。

## Testing

```zig
test "my test" {
    const allocator = std.testing.allocator;
    // std.testing.io · tmpDir · http.Testkit.dispatch / signBearerToken
}
```

```bash
# Framework tests: keep default -Ddb=all (do not narrow drivers)
ZIG_GLOBAL_CACHE_DIR=.zig-global-cache zig build test
# Apps/examples: zig build -Ddb=sqlite
bash scripts/ci-integration.sh   # tenant-mgmt + stress + shopdemo（-Ddb=sqlite）
```

### 只跑匹配的测试（以及哪些形式不可信）

```bash
bash scripts/test-fast.sh --db all --filter "RaftElection: a tick"   # 只跑名字含该子串的用例
bash scripts/test-fast.sh --force-run                               # 整跑，且强制真的执行
bash scripts/test-fast.sh --help
```

这三个入口（以及 `release.sh` 的全量测试门、`check-test-collection.sh` 的强制运行）
都经过 `scripts/zig-build-test-guarded.sh`：部分 macOS 宿主上 0.17.0 正式版的
build runner 会在 `--listen=-` 协议上死锁（maker 与测试二进制互等，0% CPU，`-j1`
不能阻止）。看门狗超时后自动杀掉 runner 进程组、独立直跑本次编译出的测试二进制，
日志找 `zm-test-guard:` 横幅；退出码 75 = 兜底通过。二进制独立跑挂起按真实产品
缺陷计失败，不是环境问题。

filter 是**测试全限定名的子串**（形如 `core.cluster.RaftElection.test.<测试名>`，见 `zm-test-runner:` 摘要行）。
实现的机制是**运行期**过滤：`-Dtest-filter=` 给 `test` step 的每个 test artifact 装上
`scripts/test-runner.zig`（`mode = .simple`），整套先编译、只有命中的才执行。

**哪些形式不可信（都在 0.17.0-dev.2151 实测过）**：

| 形式 | 实际行为 |
|------|----------|
| `zig build test -- --test-filter X` | build runner 把 `--` 之后的参数**整体丢弃**：filter 无效，全套照跑（~47s），**exit 0** |
| `zig test src/root.zig --test-filter X` | 缺 `build_options` 模块与 SQL 驱动链接；就算用 `-Mroot=` 拼出来，产物二进制在**运行期拒绝** `--test-filter`（该 flag 是编译期的） |
| Zig 自带 `--test-filter`（`Compile.filters`） | **编译期**过滤：被排除的 test 连函数体都不分析，它 body 里的 `@import` 不会发生 → 被导入文件的测试**根本不在编译里**。本仓库整套挂在一个聚合测试下（`src/tests.zig` → `test "compile all source files"`），所以实测 `-Dtest-filter=RaftElection` 编出的二进制只有 1 个测试（`root.test_0`，无名 `test { … }` 块，任何 filter 都匹配不到）且 **exit 0**；只有 `-Dtest-filter=.`（匹配一切）能跑满全集（当前计数以 `check-test-collection` 门禁为准，勿抄数字） |
| 命中 0 个 | 自带机制打印 `All 0 tests passed.` 且 **exit 0**。`scripts/test-fast.sh` 汇总 8 个 test 二进制的 `zm-test-runner:` 行，总数 0 时 **exit 2** 并明确说"没有验证任何东西" |
| 第二次 `zig build test`（缓存热） | Zig 连 test **运行**结果一起缓存：输出 `run test cached`，测试**没有执行**、也没有计数。要能引用的证据就加 `--force-run` |

> 一个二进制里若 filter 命中 0 个，runner **不会**单独失败（8 个 test artifact 里通常只有一个含目标用例，
> 逐个失败会否掉所有正常的聚焦运行）；判定权在脚本的汇总。旧脚本 `bash scripts/test-fast.sh <name>` 的裸参数形式仍可用。

## Version
- Framework: **v0.47.0** (`build.zig.zon`)
- Zig: **0.17.1（正式版 patch）**（CI 同款锁定版本，见 `.github/workflows/ci.yml` → `ZIG_VERSION`；避免 fmt 行为漂移。stable tarball 走 `ziglang.org/download/0.17.1/…`，不会被镜像回收——旧 dev 构建会，dev.1567 已 404。0.17.1 相对 0.17.0 仅修缺陷，含 macOS arm64 `SafeAllocator` 死锁）
- Tests: **以 `zig build test` 输出为准**（`ZIG_GLOBAL_CACHE_DIR=.zig-global-cache zig build test`）。
  本文件不再抄写具体数字：`-Ddb` 收窄、平台（Linux/macOS）、门控用例都会改变计数，
  抄下来的数字必然漂移。要在文档里写数字，先跑一次并与输出核对。
  门控用例：真实 PostgreSQL 锁（`ZMODU_TEST_PG=1`，CI `test-postgres` job 启用）、
  `REDIS_URL` 门控的 Redis 用例。
- 其它测试入口：`zig build soak`（N 并发 × M 租户，默认 16×50；CI 夜间 64×200）·
  `zig build test -Dnet-tests=false`（沙箱里跳过全部 socket 用例）·
  `bash scripts/test-fast.sh [--filter …]`（聚焦单测/强制重跑；见 §Testing）
- 质量现状：以 `CHANGELOG.md` 为准（`docs/archive/status/EVALUATION_REPORT.md` 是 2026-09 加固批次之前的旧快照，勿引其分数）
- Roadmap: `docs/archive/status/PRODUCTION_ROADMAP.md`（阶段 1–8 ✅；**阶段 9「高阶演进」是滚动项，非一次性完成**——其子项 1–4 已落地，子项 5「协议传输层高阶演进（gRPC Streaming / HTTP/2 深化）」仍在演进中，标题里的「（演进中）」是实时的，不是客套话）

### Release 流程（强制）
- 发布一律走 `bash scripts/release.sh <x.y.z> [--push]`：自动 bump 全部版本引用
  （`build.zig.zon` / `src/ai/mcp.zig` / README* / CLAUDE.md / AGENTS.md /
  AI_METHODOLOGY.md）、promote CHANGELOG `[Unreleased]`、跑门禁
  （先跑 fmt、英文 README、version、doc-paths、production、check-api、deadcode
  等快门禁，再跑全量测试、test-collection、comptime-budget）、commit + annotated tag，
  收尾断言 tag 与包内 version 一致。每道门禁打印耗时。失败后版本 bump 留在工作区，
  修好后重跑同一条命令即可续跑；若这棵树已经通过全量测试，续跑会跳过重复的测试套件。
  同时把 `docs/reference/UPGRADING.md` 的 `## v<旧版> 之后（未发布批次）`
  节自动改名为 `## v<新版>`（残留该标题直接判失败），并打印本版的行为变化摘要
  （`破坏性:` / `行为变化` / `行为收紧` 行）供发布者过目。
- 推 tag 前本地先过 `bash scripts/check-release-tag.sh`；CI 的 `release-verify`
  job 会在任何 `v*` tag push 时复核（tag == `build.zig.zon` version，且
  CHANGELOG 有条目）。两者任一失败 = 发布无效。
- **Tag 与 GitHub Release 分节奏**（Zig 生态靠 git tag 做包 pin）：tag 是
  高频可 pin 物——门禁全绿后随时 `bash scripts/release.sh <x.y.z> --tag-only --push`，
  下游即可 pin 该版本（release-verify 对每个 pushed tag 照跑）；GitHub Release
  是低频公告物（触发 ci.yml docker 构建）——**每周至多一次**（建议周一），对
  已存在的 tag 补发：`bash scripts/release.sh --publish-release <x.y.z>`（只建
  Release、不动树；tag 须已存在且已推 origin）。不带 `--tag-only` 的完整
  release.sh 调用 = tag + Release 一起发，等同于 `--tag-only` 后再 publish。
- 业务项目发布前置门禁：`zmodu ci`（默认 build + fmt + **test（`zig build test`）** + verify + audit + deadcode + **doctor** + **harden**，共 **8 步**；无 test step 的项目自动记为 skipped；显式跳过用 `--skip-tests` 且报告标 `tests: skipped`；`--json` 输出精简门禁摘要；编译/测试失败完整日志落盘 `.zmodu/ci-build.log` / `ci-test.log`，stdout 只打印限流后的前几条 `error:` / `FAIL` 摘要）。

### 发布节奏（第 158 批起；**自用优先修订**）

> **为什么还要节奏**：历史上 0.x 发太密会把破坏性摊平成「随时会坏」。自用为主时
> **不必**为「对外信任」冻死功能面，但仍建议**每周至多一版**，方便自己 pin 与回滚。

**定位（现行）**：框架**主要自用**；**1.0 之前把该进 1.0 的能力做完**（含新 `pub`、扩 API、
扩模块）。**对外开源 / 外部消费者叙事放到 1.0 之后**再考虑。旧「功能面冻结 → 一律推 1.1」
仅适用于「已对外、要以 semver 锁信任」阶段——**当前不适用**。

- **每周至多一版**（建议周一）。日常改动攒批次；紧急修复（安全 / 数据损坏 / 阻塞性
  缺陷）可例外，CHANGELOG 写明为何紧急。
- **1.0 以内允许扩面**：新 `pub`、扩 API、扩模块、把约定层上抬为根 pub（如
  `AppSettings`）——**优先做进 1.0**，不要为了「留给 1.1」而拖自用能力。
- **能力完整性优先于版本标签**：原「1.1 高并发」轨道（总线 outbox / sidecar 证据 /
  WS 容量 / 可选 at-least-once）与 APP_CONFIG **同等**，默认目标仍是 **1.0**；
  可按里程碑拆批，但**不要**因为 issue 标题写了 `[1.1]`/`[1.2]` 就停工或降级。
  物理阻塞（如 #12 等 std server TLS）可留缝 + sidecar 官方路径，其余能做的进 1.0。
- **破坏性仍要克制**：能兼容就兼容；确需破坏时 CHANGELOG 写清影响面与改法，
  自用下游（本仓示例 / 私有应用）同步改。对外承诺式「破坏性清零」等 1.0 后再收紧。
- **1.1 的含义（现行）**：1.0 **之后**、面向外部或下一轮大主题的增强；**不是**
  「1.0 前所有新 API / 高并发项的停车场」。

**发 1.0 的实用停止线（自用）**：自用主路径门禁绿 + 示例/scaffold 跟得上 + 集群/
配置等**你认定自用要的能力面已齐**（含高并发轨道里未阻塞项）。不必等独立外部
审计（B-14）——那是对外阶段的事。

## Learned User Preferences

- Respond in 中文 for user-facing communication.
- Do not create git commits unless the user explicitly asks.
- Prefer the production-readiness plan without physically splitting `sqlx.zig` or `Server.zig`; use section comments plus `docs/archive/status/PRODUCTION_ROADMAP.md` maintenance boundaries instead.
- When generating framework code from SQL scripts (zmodu), follow zmodu best practices for complete module output and place reusable templates in a dedicated templates folder.
- When refining architecture or best practices, land them in docs (`docs/reference/ZENT.md`, `MODULITH.md`, `MODULE_LAYERS.md`, `BEST_PRACTICES.md`, `ROUTE_TABLE.md`, `SQLX_DRIVERS.md`, **`AGENTS.md`**) rather than chat-only advice.
- When restructuring examples, preserve existing domain/business logic unless explicitly asked to change it.
- **自用优先到 1.0**：新 pub / 扩 API / 扩模块优先做进 **1.0**；对外开源放到 1.0 之后。勿再把「一律推 1.1」当默认冻结策略。

## Learned Workspace Facts

- Package **v0.47.0** · Zig **0.17.1** · GitHub `chy3xyz/zmodu` · branch `master`.
- Sandbox cache：`ZIG_GLOBAL_CACHE_DIR=.zig-global-cache zig build test`.
- Auth Path A + `CatalogPermLoadInput` 已落地；legacy JWT 只写 `auth_info`。
- x402 fail-closed；OTLP/Vault 已支持 HTTPS（系统 CA）。
- zent **v1.3.0**（示例按此验证；**1.3.0** 增 `renderScoped`（自动把 scope 的 PG `$n` 重编号到 `head_args` 后，修掉手工 `render`+`withClause` 的 `$1` 撞号跨租户错绑风险）、`renderArgs`（裸 Zig/`?T` 参数）、`zent.dto.dupeRow`/`freeRowStrings`（实体→纯 DTO 深拷贝）、`toMaskedJson`（红线：`.Sensitive()` 不挡 `std.json`/`jsonStruct`）、`zent.decimal`（`Decimal` 是精确十进制文本切片非 `f64`）、`export-schema -- --search/--table` 小查 schema、`retryTx`/`isRetryable`/`classify` 契约及 `check-ai-sql.sh` 默认 `limit-without-order`；**1.2.1** 提供 AI SQL 契约、`QueryOptions`、`zent.sql_statement.render` 可移植 `?`→`$N`、离线 `check_sql --preview` / `check-ai-sql.sh`、`export-schema` JSON 与 `withSqliteMemory`；**1.2.0** 增 `QueryBuilder.apply` / `setFields`、`ConnPool.Options.preserve_prepared_on_reset`（PG-only，默认 false）与 `resetSession` `DEALLOCATE ALL` 单回合；**1.1.1** 修池缓存计数器单调性与 `Lease.asDriver().ping()` 刷新健康检查时间戳；**1.1.0** 增 `QueryStats`/`paged()`/`health_check_interval_ms`/池观测指标；**1.0.0** GA，含 Round-4 57 项驱动/图/查询/服务层修复，对 v0.99.7 无破坏性变更；**0.99.7** 多租户 `scope`/`data_scope`/`Restore`/`OrderByEdgeCount`/`EntQL` fail-closed、`Update`/`BulkUpdate` 强制软删、`ConnPool` 默认开语句缓存与归还 `reset_session_on_release`（PG 驱逐预编译语句）、`pool.lease()`、`ReadWritePool.lsn_wait_ms`、`driver.classify` 拆出 `.constraint`/`.statement`、且 `ConnPool.driverInTransaction` 不再借连接（池上嵌套 savepoint `beginTx` 须传 `tx.client` 而非池 `client`）；**0.99.1** `Options.with` + APP_CONFIG 池/副本键互操作文档；0.97 起包图重构为 DAG——`zent.base`/`zent.services`/`zent.migrate` 为新叫法、导出路径不变、消费方零动作，comptime 预算收敛到 `base/budget.zig`；0.96 起迁移逐语句 savepoint + `MigrationStatementRejected`，占位符翻译/图规模配额/跨图边不猜外键随此版发布；**0.97.4** 补 `OnlyIn(arena)`、池释放路径不再持锁跨 `ROLLBACK`/`ping`/`close`、`Only`+`joinEdge` 不再丢 eager、`PreparedCache` 冷 miss 真正入库；**0.97.5** 加 `Query.Modify`/`Scan`/`GroupBy`+`Aggregate`、`Update.Modify`，SQLite `strict_numeric_text` 默认开；**0.97.6** 宽 `Scan` DTO 的 `sql/scan` comptime 配额；**0.98.0** `ConnPool.Options.productionRecommended` + `sql_pool_metrics.Bridge`、`StringShardRouter`/`PoolSet`、`ReadWritePool`，PG 丢失连接在 ping/exec 上标 dead；**0.99.0** `ReadWritePool`/`PoolSet` 副本·分片熔断，`read()`/`readIndex()` 可失败 `ReplicaUnavailable`，`Bridge.writePrometheusLabeled`）与 `data.sqlx` 正交，勿混驱动/共享事务；版本行为差（`getOwned`/`insertMany` 双参/裁剪构建/`zent.scope`/junction 撞名/`ShardSet` 借用契约/`VarChar(n)`/`joinEdge` 受控 JOIN v1（FK 在本表的 From 边单语句内联，示例见 zent-modulith `feed3`；互指边须 base+wrapper 破环）/pgvector/`zent.walltime` 公共墙钟（存库时间戳用它，时长用 `sql_logger.nowUs()`）/`ownedCopy` 公开导出/`migrateSchemaInTx` 调用方持有事务/PG 扩展预检 `MissingPostgresExtension` 等）全在 `docs/reference/ZENT.md`「版本口径」与 §14。两条实测陷阱：① `deinitRow(s)` 只用于**驱动扫描出来**的行——`getOwned` 这类带 allocator 返回的要用 `deinitRowWith(allocator, &e)`，配错 = 跨分配器 free 打死进程（`zmodu audit` b23 拦）；② 改依赖 pin 后先 `rm -rf .zig-cache` 及消费方目录下的 `zig-pkg/`——增量缓存会沿用旧 fetch 模块（实测"编译通过"却跑旧版本）。
- SQLx 选择性链接：`-Ddb=` / `.db=`，默认 `all`；框架测试勿收窄；见 `docs/guide/SQLX_DRIVERS.md`。
- `zmodu life` issue/release：`.life/` markdown 存储（`LI-%04d.md` frontmatter）；core 状态机在 `src/life/`（14 迁移、必填字段强制、终态无出边），CLI 经 `life_core` 模块 import 共享；`zmodu ci --life` 把失败门禁按 fingerprint 去重自动开单；spec：`docs/reference/LIFE.md`（P1 已落地）。
- WS：`WsMessageFn` 含 `WsFrameKind`；fiber/io_uring 分发 text+binary（OpenIM protobuf OK）。
- CI：`bash scripts/ci-integration.sh`（tenant-mgmt + stress + shopdemo，`-Ddb=sqlite`）。
- Runtime 监督树（v0.31，`docs/reference/RUNTIME.md` §14）：`rt.spawnGroup(policy)` + `Supervision.group`；重建是**原地** `deinit`+`init`（同线程同循环，handle 不换、邮箱不关）。声明 `run` 的 worker 进会重建的组 = spawn 报 `NotRestartable`。**多了一个"接收者可以回来"的理由**：`Mailbox.wake` / `recvWakeable` —— 成员必须在**读 `restart_requested` 之前**取 epoch，落在这两步之间的 `wake()` 否则会丢（`stop()` 靠关邮箱唤醒，重启不能关邮箱）。
- 旗舰示例：`examples/tenant-mgmt`（CatalogPermDb）；多主体门户参考应用侧 Alignment 文档（如 ZigShop）。
