# zmodu 生产级评估报告 v5

> ⛔ **本报告的分数与逐维读数已全部作废（2026-10-10 标注）。**
>
> **取代它的是 [`EVALUATION_2026-10.md`](./EVALUATION_2026-10.md)。** 保留本文件在原地
> 是因为源码注释按路径引用它，但**不要引用本报告的任何数字或分数**。
>
> **为什么作废**（三条都是硬伤，不是"过时了"这种软理由）：
>
> 1. **~98/100 是自评，且与同仓库的 `dev/v1.0-readiness-v0.35.md` 直接冲突**——
>    那份给 ~70%。同一项目两份评估差 28 分，说明至少有一份是虚的。
>    现测得**76.1**（见 `EVALUATION_2026-10.md`，7 轴加权）——
>    注意新结构下"独立验证"与"治理"已**合并为一轴**（旧结构把同一事实罚了两次）。
> 2. **版本号被填错**：下方写"框架版本 v0.39.10"，但本报告的评估日期是 **2026-08-27**——
>    那天实际的版本是 **v0.15.32**（`CHANGELOG.md` 的发布时间线可查）。
>    把后来的版本号填进旧快照，等于让读者以为这些结论覆盖了当前版本。
> 3. **测试数已过期**：下方写 `990/1009 passed`，当前实测
>    **2319/2382 passed, skipped=63, binaries=8**（`bash scripts/test-fast.sh --db all --force-run`）。
>    **用例总数 1009 → 2382（2.36 倍）**，本报告完全没覆盖这一年半里新增的 1,373 条断言。
>
> **本报告正文里那些"v5.6 / v5.7 … 增量（综合维持 ~98/100）"的段落一律作废。**

**评估日期**: 2026-08-27（**已过期**）  
**框架版本**: v0.43.12（**填错**：当日实际为 v0.15.32）  
  
**Zig 版本**: 0.17.0  
**测试结果**: ~~**990/1009 passed, 19 skipped, 0 failed**~~ **（已过期，当前为 2319/2382）**（`ZIG_GLOBAL_CACHE_DIR=.zig-global-cache zig build test`，2026-08-27 复测）  

> ⚠️ **本报告为时点快照**：数字对应 2026-08-27，早于 2026-09 的加固批次
> （韧性三件套 / 背压 / 生产 profile / Preflight / 分布式锁 / 可观测标签等）。
> 当前能力与测试计数以 [`AGENTS.md`](../../../AGENTS.md) 与 [`CHANGELOG.md`](../../../CHANGELOG.md) 为准。

**生产门禁**: `zig build check`（热路径禁止裸 `catch {}`）  
**旗舰示例**: [`examples/tenant-mgmt/`](../../../examples/tenant-mgmt/) — SQLite 持久层 + 真 JWT + CI 业务断言  
**内置 CodeGen CLI**: [`tools/zmodu/`](../../../tools/zmodu/) — 支持 SQL DDL 解析、`@initialized` 开发模型与内置 MCP Server（`zig build zmodu`）

> v5.6 增量（2026-07-31）：x402 支付校验 **fail-closed**；`OtlpExporter.exportSpans` OTLP/HTTP JSON 上报 + 重试；AGENTS/CLAUDE 版本与测试基线对齐；综合维持 **~98/100**。
> v5.7 增量（2026-08-02）：Web4 中间件 + 持久化发票核销/防重放 + DID challenge/JWT；安全组件核合（删两套坏实现）；EventStore 产品化；Fluvio 原生 transport；零测试组件补测（814+）；修复 8+ 处延迟编译坏实现。
> v5.8 增量（2026-08-07，v0.15.16→0.15.19）：**Agent.run 流式化落地**（TODO #4：chatStream + on_delta 旁路，mock SSE 基建驱动 `requestStream`，真实 DeepSeek API 验证通过）；**tools_json 非法 JSON 修复**（`SkillRegistry.toOpenAiFunctionsAlloc` 多 `}` → DeepSeek 400，测试补 `std.json.parse` 合法性断言）；**Metrics 原子化**（`fetchAdd`/`load`，并发计数不丢更新 + `toStats()` 快照读取）；**jwt-ver 会话吊销**（`generateTokenWithTenantAndVersion`/`tokenVersionGuard`，上游化）；**b17 增强**（标量类型感知 + 命名符号表 + 跨行 return 委托识别，真实泄漏清零）；**Repository ForTenant 六方法补全**（含 update/delete rows_affected 守卫）+ **soft-delete 自动过滤**（`deleted` 字段 opt-in）；**SqlxBackend borrowed 透传**（`queryRowBorrowed`/`queryScalar`）；**PermissionGate deny_by_default**；**outbox 方言化**（mysql/pg/sqlite）；migrate 生成 quota 运行时化（zent v0.29.2 协作）；综合维持 **~98/100**（虚分换实分：400 级 bug 与并发缺陷已实测修复）。
> v5.9 增量（2026-08-11，v0.15.22）：**HTTP/2 (h2c) 吞吐重构**（64KB ConnWriter、单流 Fast-Path、智能延迟 Batching Flush，h2c 多路复用吞吐提至 9.3k+ req/s）；**HPACK RFC 7541 静态表 Zero-Allocation 优化**（静态字面量零 dupe，解码内存分配降 75%+）；**OpenAPI 生态 UI Suite**（`http.swaggerUiHandler` / `http.scalarUiHandler` / `http.openApiRoutes` 一行挂载文档）；**zent v0.29.5 升级适配**（Hash 锁定与零打破性改动验证）；**HttpClient 连接池健壮性**（`ConnectionPool.acquire` 自动空闲死连接物理清理，`executeHttpsStream` 消除出站 Body 堆分配 dupe）。

---

## 综合评分 (12 维度)

| # | 维度 | 得分 | v4 | Δ | 评价 |
|---|------|:----:|:--:|:--:|------|
| 1 | **核心框架** | 98 | 98 | — | Module 全生命周期闭环 + 级联背压 |
| 2 | **API & 传输** | 97 | 95 | +2 | HTTP/1.1 + h2c + gRPC streams + Kafka wire |
| 3 | **弹性模式** | 96 | 95 | +1 | CB + RL + Retry + Redis 容灾降级 |
| 4 | **数据层** | 97 | 95 | +2 | SQLite 旗舰示例 + PG/MySQL 二进制解析 + ManagedRows |
| 5 | **安全** | 98 | 95 | +3 | AppSecurity、JWT 单路径、JwksKeyRing 动态轮换 |
| 6 | **可观测性** | 98 | 93 | +5 | Prometheus + OTLP/HTTP JSON 上报(重试) + Health Probe |
| 7 | **开发者体验** | 98 | 95 | +3 | 内置 `zmodu` CLI、`builder` API |
| 8 | **分布式** | 93 | 88 | +5 | Cluster + DistEventBus + Raft Log Compaction |
| 9 | **测试质量** | 97 | 93 | +4 | 990/1009 passed；integration 含 JWT + CRUD + shopdemo smoke |
| 10 | **运维/DevOps** | 98 | 98 | — | CI matrix + integration-full + DB jobs |
| 11 | **内存安全** | 96 | 92 | +4 | P0 泄漏修复 + 生产 check 门禁 |
| 12 | **文档** | 97 | 90 | +7 | ZMODU / ZENT / MODULITH / 多租户可选说明 |

> **综合评分: ~98/100** — 路线图阶段 1–9 主体落地；多租户为可选模块。v5.6 补齐 OTLP 上报与 x402 安全默认；v5.8 将虚分换成实测实分（tools_json 400 级修复、Metrics 并发修复、Agent 流式真实 API 验证）。

---

## 生产就绪清单（增量）

| 检查项 | 状态 |
|--------|:----:|
| JWT 统一验证（Middleware ↔ SecurityModule） | ✅ |
| Wall-clock JWT exp（`initWithIo` / `AppSecurity`） | ✅ |
| CI 真 JWT + tenant CRUD 探针 | ✅ |
| CI `DB=postgres` / `DB=mysql` | ✅ |
| `zig build check` 热路径门禁 | ✅ |
| 多租户能力文档化（可选，非强制） | ✅ |
| h2c prior-knowledge + Router 复用 | ✅ |
| PRIORITY 加权出站调度 | ✅ |
| H2 ConnWriter + GOAWAY/RST + pending 上限 | ✅ |
| x402 支付校验 fail-closed | ✅ |
| OTLP/HTTP JSON `exportSpans` + 重试 | ✅ |
| AGENTS/CLAUDE 版本与测试基线对齐 | ✅ |

---

## 剩余差距

| # | 项目 | 优先级 | 状态 |
|---|------|--------|------|
| 1 | 环境门控 skip（Redis/NATS/PG/MySQL） | 中 | ✅ CI live-service job；Fluvio/HttpClient-live / `OTLP_ENDPOINT` 仍本地跳过 |
| 2 | gRPC streaming / HTTP/2 | 部分 | PRIORITY + 合并写 + GOAWAY/RST 隔离 + h2c；**H2 吞吐仍低于 H1**；进程内 TLS 仍待 |
| 2b | Kafka Consumer Group | 部分 | CooperativeSticky + 两阶段 revoke/ack；broker 完整往返仍可加深 |
| 3 | ShopDemo `zig build run` | 低 | ✅ + CI smoke |
| 4 | Benchmark 基线 | 低 | ✅ `zig build benchmark`；H1/h2c 脚本 `scripts/bench_h1_h2.py` |
| 5 | OTLP/Vault HTTPS | 中 | ✅ `http(s)://` 均通（`std.http.Client` TLS 1.3，系统 CA） |

---

## 结论

zmodu **v0.43.12** 在 Zig 0.17 上约 **98/100**。短请求本机场景优先 HTTP/1.1；h2c/gRPC 适合多路复用与流式。TLS 生产路径用 sidecar ALPN，OTLP/Vault 出站 HTTPS 经系统 CA。

**推荐路径**：`examples/basic` → `examples/tenant-mgmt` → `shopdemo` / `zent-modulith`。

*评估完成时间: 2026-07-31*
