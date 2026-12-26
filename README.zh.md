<div align="center">

<img src="docs/assets/banner.svg" alt="zmodu — Zig 模块化单体框架" width="100%" />

# zmodu v0.43.23

**用 Zig 构建模块化单体与 Fail-Closed AI 后端 —— 单一原生二进制、零 GC、编译期校验。**

[![Zig](https://img.shields.io/badge/Zig-0.17.1-f7a41d?style=flat-square&logo=zig&logoColor=white)](https://ziglang.org/)
[![License](https://img.shields.io/badge/License-MIT-2563eb?style=flat-square)](LICENSE)
[![Release](https://img.shields.io/github/v/release/chy3xyz/zmodu?style=flat-square&color=0ea5e9)](https://github.com/chy3xyz/zmodu/releases)
[![CI](https://github.com/chy3xyz/zmodu/actions/workflows/ci.yml/badge.svg?branch=master)](https://github.com/chy3xyz/zmodu/actions/workflows/ci.yml)
[![Stars](https://img.shields.io/github/stars/chy3xyz/zmodu?style=flat-square&color=eab308)](https://github.com/chy3xyz/zmodu/stargazers)

[English](README.md) · 中文 · [文档站](https://chy3xyz.github.io/zmodu/) · [示例](examples/README.md) · [FAQ](docs/FAQ.md) · [llms.txt](llms.txt)

</div>

---

**zmodu** 是开箱即用的 **Zig 0.17.1** 后端框架，面向模块化单体与生产级 AI 后端：HTTP/1.1 & HTTP/2、WebSocket、gRPC、SQLx & ORM、分片缓存、Redis、JWT/RBAC、多租户与可观测性，旁边是按需启用的有界 Worker 运行时，以及一套 **Fail-Closed AI + FDE 交付套件**。一个原生二进制，从客户 SQL schema 一直走到经过 Shadow、评测与审计的 Agent 上线。

- **接流量前完成校验** —— 模块依赖图与编译期路由表在构建与启动阶段检查；缺依赖、循环依赖、路由冲突在部署前直接失败。
- **显式背压，零隐藏线程** —— `app.runtime()` 完全按需启用。Worker 独占自身状态，邮箱满时返回 `error.Full`，绝不静默膨胀内存。
- **AI 有明确的权限模型** —— `zmodu.ai` 从默认拒绝的 `Guard` 开始，支持 `.shadow` / `.enforce`；变更型工具必经 `Proposal -> Risk -> Approval -> Execute`、按租户隔离的 `EntitySpec` skill、主机白名单 + SSRF 防护的 `ExternalConnector` 与审计日志。
- **上线前先拿证据** —— 确定性离线 `EvalSuite`、有界 `TraceLog` JSONL 回放、离线策略 Diff（`.shadow -> .enforce`）、`redact` 脱敏和 `zmodu ai audit`，把“Agent 看起来没问题”变成可审阅的签收；`zmodu scaffold --sql ... --with-agent` 自动生成 fail-closed、只读的实体绑定。
- **为开发者与 AI 编码助手而生** —— `zmodu scaffold` 从 SQL 一键生成分层模块（`model` / `persistence` / `service` / `api`）及 `AGENTS.md` / Coding Skills，并由 `zmodu doctor` 与 `zmodu harden` 守住架构与生产边界。

---

## 一眼看懂代码风格

用编译期路由表声明接口、鉴权与 RBAC —— 零反射、零运行时黑魔法：

```zig
const zmodu = @import("zmodu");
const http = zmodu.http;

pub const OrderApi = struct {
    service: *OrderService,

    pub const module_name = "order";
    pub const nest = .{"orders"};
    pub const State = @This();

    pub const routes = [_]http.RouteSpec(State){
        .{ .method = .GET,    .path = "{id}", .handler = getOrder, .meta = .{ .auth = .jwt } },
        .{ .method = .DELETE, .path = "{id}", .handler = cancel,   .meta = .{ .permission = "order:cancel" } },
        .{ .method = .POST,   .path = "login", .handler = login,   .meta = .{ .auth = .public } },
    };

    fn getOrder(ctx: *http.Context, self: *State) !void {
        const id = try ctx.paramInt(i64, "id");
        const tenant = ctx.getAttr("tenant_id");
        const order = try self.service.find(tenant, id);
        try ctx.jsonStruct(200, order);
    }
};
```

将模块装配进 `Application` —— 成环或缺失依赖在 `start()` 之前就会被拦截：

```zig
var b = zmodu.builder(allocator, io);
defer b.deinit();

var app = try b.withName("shop").build(.{ UserModule, OrderModule, BillingModule });
defer app.deinit();

try app.start();
defer app.stop();
```

---

## 核心能力一览

| 能力域 | 开箱即得 |
|---|---|
| **编译期路由与鉴权** | 声明式 `RouteSpec` 表、路径/查询/JSON 提取器、RFC 7807 错误、OpenAPI + Swagger/Scalar UI、JWT + 多门户 RBAC + 多租户隔离 |
| **高性能网络协议** | HTTP/1.1（`kqueue`/`epoll` reactor 模式）、HTTP/2、WebSocket（text + binary）、gRPC（unary + streaming）、SSE、慢连接/请求体/空闲超时预算 |
| **数据与缓存** | 按需链接 SQLx 驱动（`-Ddb=sqlite\|postgres\|mysql\|none\|all`）、ORM、迁移、Outbox、32 分片 `ShardedCache`（Singleflight + 负缓存 + TTL 抖动）、4 KiB 缓冲 RESP Redis 客户端与 Pipeline |
| **按需 Worker 运行时** | Actor 风格 Worker + 有界邮箱（`error.Full`）、`HotBus` 无锁扇出、定时器、监督树（`one_for_one` / `one_for_all` / `rest_for_one`）、线程池调度 |
| **Fail-Closed AI 与 FDE 套件** | 默认拒绝 `Guard`（强制执行 + Shadow/Dry-Run）、`Proposal -> Risk -> Approval -> Execute`、`AgentWorker`、离线 `EvalSuite`、`TraceLog` JSONL 回放 + 策略 Diff、脱敏、SSRF 防护 `ExternalConnector`、SQL 到 `EntitySpec` 脚手架、MCP stdio 桥接、`zmodu ai audit` |
| **架构与上线门禁** | `zmodu scaffold`（SQL -> 完整模块 + Agent 规格）、`zmodu doctor`（模块与子域边界）、`zmodu harden`（生产接线与安全扫描）、`zmodu ci` |
| **可观测性与集群** | Prometheus `/metrics` + scrape hook、HTTP/HTTPS OTLP 链路追踪、Raft 与 `ClusterView` 读侧路由、分布式表锁 |

---

## FDE 交付闭环：从客户 SQL 到可签收的 Agent

大多数方案把 Web 框架、任务队列和 Agent SDK 拼在一起，控制面却留给应用自己补。zmodu 把这条闭环做进框架：

1. **Bootstrap** —— `zmodu scaffold --sql schema.sql --with-agent` 生成分层模块，以及只读、按租户隔离的 `EntitySpec` 绑定；密钥形状的列不会进入模型可读视图。
2. **Shadow** —— 用 `.shadow` 模式运行。读与提议类工具照常工作，所有获准的 `.execute` 被拦为 `shadow_would_execute`，并写入有界轨迹。
3. **Prove** —— 离线回放 JSONL 轨迹，对比候选策略（例如 `.shadow` → `.enforce`），用 `EvalSuite` 断言工具调用、guard 拒绝、预算与答案。
4. **Enforce** —— 高风险动作走持久化审批与事务性 Outbox 写入，租户作用域一路带到 outbox 行。
5. **Ship** —— `zmodu ai audit`、`zmodu doctor`、`zmodu harden`、`zmodu ci` 守住交付；同一个单二进制运行在客户环境。

完整流程见 [FDE 交付手册](docs/ai/FDE_PLAYBOOK.md)。一句话：**没有证据，Agent 就拿不到权限。**

---

## 架构：双平面，单二进制

```mermaid
flowchart TB
    subgraph Binary["单一原生 Zig 二进制（零 GC）"]
        direction TB
        subgraph App["应用平面（默认）"]
            HTTP["HTTP/1.1 · HTTP/2 · WS · gRPC · SSE"]
            MW["Auth Path A (JWT + RBAC + 多租户) · 限流 · 幂等"]
            MOD["编译期校验模块图 (DI + EventBus + Outbox)"]
            DATA["SQLx (-Ddb=...) · ShardedCache · 缓冲 Redis · zent 适配层"]
            HTTP --> MW --> MOD --> DATA
        end

        subgraph RT["运行时平面（调用 app.runtime() 按需启用）"]
            MB["有界邮箱 (error.Full)"]
            WK["状态独占 Worker & 池化调度器"]
            SUP["监督树 · HotBus · 定时器"]
            MB --> WK --> SUP
        end

        MOD -. "按需：订单簿 / 实时网关 / Agent 循环" .-> MB
    end
```

从不调用 `app.runtime()` 的服务启动**零个**运行时线程。普通 CRUD 留在请求路径上；需要单线程状态独占、确定性背压或后台 Agent 循环时再启用 Worker。

---

## 60 秒快速上手

需要 **Zig 0.17.1**（与 `.github/workflows/ci.yml` 锁定版本一致）。

### 1. 运行示例

```bash
git clone https://github.com/chy3xyz/zmodu.git
cd zmodu/examples/shopdemo
zig build run
```

另开终端验证：

```bash
curl -s http://127.0.0.1:8080/health/live
```

### 2. 从 SQL 一键生成完整应用

在仓库根目录：

```bash
zig build zmodu
./zig-out/bin/zmodu scaffold \
  --sql examples/shopdemo/schema.sql \
  --name my_app \
  --out /tmp/my_app \
  --with-auth
cd /tmp/my_app && zig build run
```

`scaffold` 按表生成 `model`、`persistence`、`service`、`api`（加上 `--with-agent` 同步生成只读、默认拒绝的 `EntitySpec` Agent 绑定），并写入 `AGENTS.md` 及 `.agents/skills/`、`.cursor/skills/`、`.claude/skills/` 下的编码 skill。上线前跑 `zmodu doctor` 和 `zmodu harden`；现场交付流程见 [FDE 交付手册](docs/ai/FDE_PLAYBOOK.md)。

### 3. 在自己的项目中引入

用 git tag 钉扎依赖（tag 是包钉扎物；GitHub Release 发布频率更低）：

```bash
zig fetch --save https://github.com/chy3xyz/zmodu/archive/refs/tags/v0.43.23.tar.gz
```

```zig
// build.zig — 只链接用到的 SQL 驱动：sqlite | postgres | mysql | none | all
const zmodu_dep = b.dependency("zmodu", .{
    .target = target,
    .optimize = optimize,
    .db = "sqlite",
});
exe_mod.addImport("zmodu", zmodu_dep.module("zmodu"));
```

---

## 适用场景与坦诚边界

- **适合：** 希望长期保持单一高性能 Zig 二进制的服务 —— 多模块后端、带 JWT/RBAC/多租户的 SaaS、SQLite/PostgreSQL/MySQL API、实时网关，或需要审批、租户隔离与审计轨迹的客户现场 AI 后端交付团队。
- **不适合：** 托管式无代码 Agent 平台、模型供应商、50 行的单文件 HTTP 玩具，或暂时无法升级到 **Zig 0.17.1** 的团队。
- **坦诚边界：**
  - **1.0 之前：** 应用契约（`Application`、模块、DI、EventBus、HTTP）只增不减；`zmodu.runtime` 在 0.x 期间仍可能有破坏性变更（均记录在 [UPGRADING.md](docs/reference/UPGRADING.md)）。见 [API_FREEZE.md](docs/reference/API_FREEZE.md) 与 [SECURITY.md](SECURITY.md)。目前尚无独立第三方安全审计。
  - **TLS：** HTTP 服务不自终结 TLS，生产请在前面放 Nginx 或 Envoy（[production-deploy](examples/production-deploy/)）。
  - **集群流量：** Raft 与 `DistributedEventBus` 帧使用 HMAC-SHA256 认证而不加密，请部署在内网或 mTLS sidecar（[cluster-sidecar](examples/production-deploy/cluster-sidecar/)）。
  - **AI 是策略，不是魔法：** `Guard` 执行的是应用定义的权限，不代表 LLM 会诚实，也不沙箱任意代码。承诺自治之前先读 [AI 边界](docs/reference/AI_BOUNDARY.md)。
  - **实验性：** `SagaOrchestrator`、`DistributedEventBus`、`ClusterMembership`、`TwoPhaseCommit`、`PluginManager`、`WebMonitor`、`HotReloader`。

---

## 示例项目

| 示例 | 亮点 |
|---|---|
| [`tenant-mgmt`](examples/tenant-mgmt/) | 旗舰多租户 SaaS、目录 RBAC、`productionProfile` |
| [`shopdemo`](examples/shopdemo/) | 最小可运行 HTTP 服务 —— 最佳起步点 |
| [`tenant-shop`](examples/tenant-shop/) | 完整 `model` / `persistence` / `service` / `api` 分层 + Outbox |
| [`modulith-domains`](examples/modulith-domains/) | `Module.domains` 与子域公开边界 |
| [`runtime-workers`](examples/runtime-workers/) | Worker、有界邮箱、线程池、监督树 |
| [`zent-modulith`](examples/zent-modulith/) | 搭配平行栈 [zent ORM](docs/reference/ZENT.md) 与 `zmodu_zent` 适配层 |
| [`production-deploy`](examples/production-deploy/) | Nginx、Envoy、Kubernetes、systemd 与 mTLS 集群边车 |

完整列表见 [`examples/README.md`](examples/README.md)。

---

## 文档与 AI 入口

| 主题 | 阅读 |
|---|---|
| 第一个应用与 CLI | [Quick Start](docs/guide/QUICK-START.md) · [CLI](docs/guide/ZMODU_CLI_INTEGRATION.md) |
| 定位与对外表达 | [定位文档](docs/POSITIONING.md) |
| 模块与分层 | [Modulith](docs/guide/MODULITH.md) · [模块分层](docs/guide/MODULE_LAYERS.md) |
| 路由、鉴权与最佳实践 | [路由表](docs/reference/ROUTE_TABLE.md) · [最佳实践](docs/guide/BEST_PRACTICES.md) |
| 数据与 ORM | [SQLx 驱动](docs/guide/SQLX_DRIVERS.md) · [zent](docs/reference/ZENT.md) |
| 运行时与分布式 | [Runtime](docs/reference/RUNTIME.md) · [分布式](docs/reference/DISTRIBUTED.md) |
| AI 与 FDE 交付 | [FDE 交付手册](docs/ai/FDE_PLAYBOOK.md) · [AI 概览](docs/ai/README.md) · [Agent 运行时](docs/reference/AGENT_RUNTIME.md) · [AI 边界](docs/reference/AI_BOUNDARY.md) |
| 上线与运维 | [可观测性](docs/reference/OBSERVABILITY.md) · [升级](docs/reference/UPGRADING.md) |
| 编码助手 | [llms.txt](llms.txt) · [AGENTS.md](AGENTS.md) · [`.agents/skills/zmodu/SKILL.md`](.agents/skills/zmodu/SKILL.md) |

---

## 常见问题

**需要什么 Zig 版本？** Zig **0.17.1**，更早版本编不过本仓库。

**WebSocket 回调能拿到 HTTP Context 吗？** 只有 `on_connect` 能。`on_message` 和 `on_close` 需要的状态请存到 session 上，见 [ROUTE_TABLE.md](docs/reference/ROUTE_TABLE.md) §2.3.1。

**sqlx 还是 zent？** `data.sqlx` 随框架自带。[zent](docs/reference/ZENT.md) 是独立的平行栈 ORM，搭配使用时走 `adapters/zent`（`zmodu_zent`），不要跨两者共用事务。

更多见 [docs/FAQ.md](docs/FAQ.md)。

---

## 贡献与许可证

框架门禁（含全量测试）见 [AGENTS.md](AGENTS.md)：

```bash
ZIG_GLOBAL_CACHE_DIR=.zig-global-cache zig build test
```

欢迎贡献，详见 [CONTRIBUTING.md](CONTRIBUTING.md)。采用 [MIT](LICENSE) 许可证。

<div align="center">

如果 zmodu 帮你用 Zig 更快构建后端服务，欢迎点一颗 **Star** 支持！

</div>
