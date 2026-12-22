# zmodu v0.43.21

zmodu 是面向 Zig 0.17 的模块化单体框架：一个库里包含 HTTP API、模块生命周期，以及可选的有界 Worker 运行时。路由和模块依赖在开始接流量之前就会被检查。Worker 独占自己的状态；邮箱满了返回 `error.Full`，队列不会自行膨胀。

[![Zig](https://img.shields.io/badge/Zig-0.17.1-orange?style=flat-square)](https://ziglang.org/)
[![License](https://img.shields.io/badge/License-MIT-blue?style=flat-square)](LICENSE)
[![Version](https://img.shields.io/github/v/release/chy3xyz/zmodu?style=flat-square)](https://github.com/chy3xyz/zmodu/releases)
[![CI](https://github.com/chy3xyz/zmodu/actions/workflows/ci.yml/badge.svg?branch=master)](https://github.com/chy3xyz/zmodu/actions/workflows/ci.yml)

[English](README.md) | 中文

- 文档：https://chy3xyz.github.io/zmodu/
- 问答：[docs/FAQ.md](docs/FAQ.md)（英文，与文档站一致）
- 给编码助手：[llms.txt](llms.txt)、[AGENTS.md](AGENTS.md)

## 什么时候用

适合希望先保持一个 Zig 进程的服务：多个模块、JWT 与租户校验、SQLite 或 PostgreSQL、指标，之后再上集群。模块图在构建和启动时检查，缺依赖或成环会在部署前失败。

不适合单文件 HTTP 玩具，也不适合还没升到 Zig 0.17.1 的项目。1.0 之前，应用侧公开 API 只增不减；`zmodu.runtime` 在 0.x 期间仍可能破坏性变更。目前没有独立的第三方安全审计。

## 先跑起来

需要 Zig **0.17.1**，与 `.github/workflows/ci.yml` 中的版本一致。

```bash
git clone https://github.com/chy3xyz/zmodu.git
cd zmodu/examples/shopdemo
zig build run
```

另开一个终端：

```bash
curl -s http://127.0.0.1:8080/health/live
```

多租户参考应用是 [`examples/tenant-mgmt`](examples/tenant-mgmt/)。完整列表见 [`examples/README.md`](examples/README.md)。

## 新建项目

在本仓库根目录：

```bash
zig build zmodu
./zig-out/bin/zmodu scaffold \
  --sql examples/shopdemo/schema.sql \
  --name my_app \
  --out /tmp/my_app \
  --with-auth
cd /tmp/my_app && zig build run
```

`scaffold` 按表生成 `model`、`persistence`、`service`、`api`，并写入 `AGENTS.md`，以及 `.agents/skills/`、`.cursor/skills/`、`.claude/skills/` 下的编码 skill。上线前跑 `zmodu doctor` 查模块边界，跑 `zmodu harden` 查生产接线。详见 [CLI](docs/guide/ZMODU_CLI_INTEGRATION.md) 和 [Quick Start](docs/guide/QUICK-START.md)。

自己的项目用 git tag 做依赖钉扎。tag 是包的钉扎物；GitHub Release 发得更少，所以版本徽章可能落后于最新 tag。

```zig
.dependencies = .{
    .zmodu = .{
        .url = "https://github.com/chy3xyz/zmodu/archive/refs/tags/v0.43.21.tar.gz",
        .hash = "REPLACE_WITH_HASH_FROM_zig_fetch",
    },
},
```

用 `zig fetch --save` 取得 hash。`build.zig` 里只链接用到的 SQL 驱动（`sqlite`、`postgres`、`mysql`、`none` 或 `all`）：

```zig
const zmodu_dep = b.dependency("zmodu", .{
    .target = target,
    .optimize = optimize,
    .db = "sqlite",
});
exe_mod.addImport("zmodu", zmodu_dep.module("zmodu"));
```

## 两个平面

| 平面 | 内容 | 从这里读 |
|------|------|----------|
| 应用平面（默认） | 模块图、生命周期、DI、HTTP/1.1、HTTP/2、WebSocket、gRPC、SQLx、ORM、迁移、Redis、EventBus、Outbox、JWT、RBAC、多租户、Prometheus、OTLP | [Quick Start](docs/guide/QUICK-START.md) |
| 运行时（按需） | Worker、有界邮箱、`HotBus`、定时器、监督树、投递日志回放 | [Runtime](docs/reference/RUNTIME.md) |

从不调用 `app.runtime()` 的进程不会启动运行时线程。订单簿、实时网关、Agent 循环再用 Worker。普通 CRUD 留在请求路径上。

## 常见问题

**Zig 版本？** 0.17.1。更早的 Zig 编不过这棵树。

**集群流量加密了吗？** 没有。Raft 和 `DistributedEventBus` 的帧用 HMAC-SHA256 做认证，不做加密。集群端口放在内网，或用 sidecar 做 mTLS（[示例](examples/production-deploy/cluster-sidecar/)）。

**WebSocket 回调能拿到 HTTP Context 吗？** 只有 `on_connect` 能。`on_message` 和 `on_close` 需要的状态放在 session 上。见 [ROUTE_TABLE.md](docs/reference/ROUTE_TABLE.md) §2.3.1。

**sqlx 还是 zent？** `data.sqlx` 随框架提供。[zent](docs/reference/ZENT.md) 是另一套 ORM。两者不要共用驱动，也不要共用事务。

**编码助手从哪读？** 先 [llms.txt](llms.txt)，再 [AGENTS.md](AGENTS.md)。自动加载的编码 skill 是 [`.agents/skills/zmodu/SKILL.md`](.agents/skills/zmodu/SKILL.md)。skill 与 `AGENTS.md` 冲突时以 `AGENTS.md` 为准。

更多见 [docs/FAQ.md](docs/FAQ.md)。

## 文档

| 目的 | 阅读 |
|------|------|
| 第一个应用 | [Quick Start](docs/guide/QUICK-START.md) · [CLI](docs/guide/ZMODU_CLI_INTEGRATION.md) |
| 模块与分层 | [Modulith](docs/guide/MODULITH.md) · [模块分层](docs/guide/MODULE_LAYERS.md) |
| 路由与鉴权 | [路由表](docs/reference/ROUTE_TABLE.md) · [最佳实践](docs/guide/BEST_PRACTICES.md) |
| 应用门禁 | `zmodu doctor` · `zmodu harden` · `zmodu ci` — [CLI](docs/guide/ZMODU_CLI_INTEGRATION.md) |
| 数据 | [SQLx 驱动](docs/guide/SQLX_DRIVERS.md) · [zent](docs/reference/ZENT.md) |
| 运行时与集群 | [Runtime](docs/reference/RUNTIME.md) · [分布式](docs/reference/DISTRIBUTED.md) |
| 上线 | [可观测性](docs/reference/OBSERVABILITY.md) · [升级](docs/reference/UPGRADING.md) |
| AI | [AI 概览](docs/ai/README.md) · [Agent 运行时](docs/reference/AGENT_RUNTIME.md) |

## 边界

- **1.0 之前。** 应用契约（`Application`、模块、DI、EventBus、HTTP）只增不减。`runtime.*` 在 0.x 可能破坏性变更，每次都记在 [UPGRADING.md](docs/reference/UPGRADING.md)。见 [API_FREEZE.md](docs/reference/API_FREEZE.md) 和 [SECURITY.md](SECURITY.md)。
- **TLS。** HTTP 服务自己不终结 TLS。前面放 Nginx 或 Envoy（[production-deploy](examples/production-deploy/)）。
- **实验性。** `SagaOrchestrator`、`DistributedEventBus`、`ClusterMembership`、`TwoPhaseCommit`、`PluginManager`、`WebMonitor`、`HotReloader` 标记为实验性。

## 示例

| 示例 | 看什么 |
|------|--------|
| [`tenant-mgmt`](examples/tenant-mgmt/) | 多租户 SaaS、目录 RBAC、`productionProfile` |
| [`shopdemo`](examples/shopdemo/) | 能对外提供 HTTP 的最小应用 |
| [`tenant-shop`](examples/tenant-shop/) | model / persistence / service / api 与 outbox |
| [`modulith-domains`](examples/modulith-domains/) | `Module.domains` 与子域公开文件 |
| [`runtime-workers`](examples/runtime-workers/) | Worker、邮箱、线程池、监督 |
| [`production-deploy`](examples/production-deploy/) | Nginx、Envoy、Kubernetes、systemd |

## 贡献者

框架门禁（含全量测试）见 [AGENTS.md](AGENTS.md)。先跑 `ZIG_GLOBAL_CACHE_DIR=.zig-global-cache zig build test`。

## 许可证

[MIT](LICENSE)。贡献说明见 [CONTRIBUTING.md](CONTRIBUTING.md)。
