# 集群高并发轨道（**纳入 1.0 能力完整性**；文件名保留历史 `1.1`）

> **口径修订（2026-12-10）**：与 APP_CONFIG 相同——**zmodu 能力齐备优先于版本标签**。  
> 本轨道默认目标版本是 **1.0**，不是「推到 1.1/1.2 再做」。issue 标题里的 `[1.1]`/`[1.2]`  
> 只作历史分类；排期以本文件 + `AGENTS.md`「自用优先到 1.0」为准。  
>
> 状态：规划 v5；**A..G 已随 v0.43.13 发布**（#7/#11/#13 已关）  
> **#15 ✅**：`drain_batch` + 合并写 + **本仓 `bench-bus-fanout` ReleaseFast**（2026-12-10 macOS arm64：batch=1 ≈256k delivered/s，batch=64 ≈247k，20k×300B，drop=0）≫ 9.5k 门槛 → **不做 per-peer drain**  
> **#17 ✅**：sidecar E2E `./run.sh --require` ALL CHECKS PASSED（Hub 绕开：`pull-base-images.sh` / `zig-offline` / `--pull=false`）  
> **#16 Phase 1 ✅ / Phase 2 ✅（v0.43.16）**：内存 ack + caps；持久化 inflight（`durable_inflight_path`）+ `SourceSeqGate` + 可靠吞吐公式  
> **#21/#22/#23 ✅（v0.43.16）**：caps/`ack_v1` 降级计数；peer 指标 top-N+omitted；outbox 容量公式+harness `--queue`  
> **#24 ✅（Unreleased）**：Darwin 天花板文档化 + shed 可见 + `OsLimits` / `threadedIoBudgetCheck` / 旗舰示例接线；多 k 仍 Linux  
> **#16 收尾 ✅（Unreleased）**：bare-path ack + durable 指标族；OBSERVABILITY §4.1 / Grafana 面板已挂  
> **1.0 能力面**：高并发轨道除 **#12 blocked**（std TLS；生产 sidecar + `CLUSTER_ALLOW_PLAINTEXT=false`）外已齐  
> 前提：#7 Phase A 已在 v0.43.13；#12 选型 = **零依赖不变**（`StreamFactory` + 生产 sidecar）。  
> 下游：zim 跨副本推送（10k+ msg/s）+ K8s/Compose 滚动。

---

## 0. 总序与依赖

```mermaid
flowchart LR
  A7done["#7 Phase A done"] --> B11["#11 B queue"]
  B11 --> C11["#11 C metrics"]
  C11 --> D11["#11 D policies"]
  A7done --> S13a["#13a re-resolve"]
  S13a --> S13b["#13b SRV"]
  S13b --> S13c["#13c member to bus"]
  Side["sidecar production"] --> T12["#12 StreamFactory"]
  T12 --> T12std["fill when std server TLS"]
```

| 优先级 | 项 | 为何 |
|--------|----|------|
| P0 | **#11 B → C → D** | 卡住 publish 扩展与可观测 |
| P1 | **#13a → 13b → 13c** | 滚动换 IP；SRV 次于重解析 + 成员联动 |
| P2 | **#12 抽象** | 短期无真加密；先留缝 |

**本轨道仍不做（或另缝）**：OpenSSL / 第三方 TLS 依赖（除非显式决策改零依赖铁律）；默认行为破坏性变更。

**#16 at-least-once Phase 1 ✅**：`delivery = .at_least_once` → 内存 inflight + `__bus_ack` + 同 seq 重试；需认证路径；窗口满 fail-open。  
**#16 Phase 2 ✅（v0.43.16）**：`durable_inflight_path` / `CLUSTER_OUTBOUND_DURABLE_PATH` + `SourceSeqGate` + 可靠吞吐公式。**Bare-path ack ✅ + durable 指标族 ✅（Unreleased）**：无 secret 也可 caps/ack；`bus_reliable_durable_{enabled,recovered_total,compact_total}`。

**兼容铁律**：所有新旋钮 **opt-in**，默认保持 v0.43 同步扇出 / 明文 TCP / 无 SRV。

---

## 1. #11 B–D — per-peer 有界队列 + 指标

### 1.1 钉死的语义

| 项 | 决定 |
|----|------|
| 投递 | **at-most-once**；满队列按策略丢并计数 |
| `publish` | 调用线程 **只入队**（`queue_capacity>0` 时）；不碰 socket |
| 每 peer 顺序 | 单 drain 出队 + 现有 `write_lock` → `seq` 与 wire FIFO |
| 慢 peer | 只影响本 peer depth/drop/quarantine；其它 peer publish p99 不跟 `outbound_send_timeout_ms` |
| 心跳 | **绕过 outbox**：`sendHeartbeat` 仍直接 `sendFramed`（持 `write_lock`）。否则满队列会饿死心跳 → 对端 idle 拆连 |
| 默认配置 | `queue_capacity = 0` → **今日路径**（锁外同步 `sendToNode`） |

### 1.2 架构（锁定）

**Drain 模型 = 单共享 `outboundDrainLoop` fiber**（与 accept/heartbeat/dlq 同 `fiber_group`），round-robin 非空 outbox。不给每 peer 一条 fiber（避免 peer 数顶穿 `concurrent_limit`）。

```mermaid
sequenceDiagram
  participant Pub as publish_threads
  participant Fan as fanOut
  participant Q as Node.outbox
  participant Drain as outboundDrainLoop
  participant Sock as sendFramed

  Pub->>Fan: topic payload
  Fan->>Fan: snapshot retain unlock
  Fan->>Q: enqueue or overflow
  Note over Fan: publish returns
  Drain->>Q: pop round-robin
  Drain->>Sock: write_lock sendFramed
  Sock-->>Drain: ok or recordSendFailure
```

**队列实现（锁定）**：运行时定长环，在 `registerNode` / 启队列模式时按 `OutboundConfig.queue_capacity` 堆分配（`capacity` 为 2 的幂，向上取整；最小 2）。**不**用 comptime `Mailbox`——peer 动态、配置运行期才知。结构放 bus 文件内私有类型即可；若超 150 行再拆 `src/core/eventbus/OutboundQueue.zig`。

```zig
/// Public opt-in (ClusterBootstrap / bus setter).
pub const OutboundConfig = struct {
    /// 0 = sync path (default). >0 enables outbox + drain fiber.
    queue_capacity: u32 = 0,
    overflow: OverflowPolicy = .drop_oldest,
};

pub const OverflowPolicy = enum {
    /// Evict head, then push (IM push default).
    drop_oldest,
    /// Reject new frame; depth unchanged.
    drop_newest,
    /// drop_newest + closeNodeSocket (isolate slow peer immediately).
    disconnect,
};

const OutboundFrame = struct {
    topic: []u8,
    payload: []u8,
    timestamp: i64,
    enqueued_ms: i64,
};
```

**API 面**

```zig
// DistributedEventBus
pub fn setOutboundConfig(self: *Self, cfg: OutboundConfig) void; // before start(); after start → error or ignore documented
pub fn outboundConfig(self: *const Self) OutboundConfig;

// ClusterBootstrap.Config
outbound: OutboundConfig = .{}, // forwarded to bus in start()
```

`setOutboundConfig` **仅允许在 `start()` 前**；`start` 后调用返回 `error.AlreadyStarted`（或文档规定忽略并 warn——实现选 **AlreadyStarted**，可测）。

### 1.3 锁序（必须遵守）

已有：`nodes_lock` →（不持锁 dial）→ per-node `write_lock`；`peer_keys_lock` 独立。

队列模式追加：

1. `nodes_lock`：快照 / retain / 取 `*Node`；**禁止**持锁时 `enqueue` 里分配失败后做 IO。
2. `Node.outbox_mu`（若环非无锁）：仅保护 ring 元数据；**禁止**持 `outbox_mu` 时取 `write_lock` 或 `nodes_lock`。
3. `write_lock`：仅 `sendFramed` / 心跳直接写。

`enqueue` 可在 `nodes_lock` 外对已 retain 的 `*Node` 调用。`disconnectNode`：`takeNode` → `outbox.close()+drainFree` → `releaseNode`。

### 1.4 `fanOut` 伪代码

```zig
fn fanOut(...) !void {
    // Phase A snapshot + retain + unlock (unchanged)
    defer for (targets) |n| self.releaseNode(n);

    if (self.outbound.queue_capacity == 0) {
        // legacy sync
        for (targets) |n| _ = self.sendToNode(n, topic, payload, ts);
        return;
    }
    for (targets) |n| {
        self.enqueueOutbound(n, topic, payload, ts) catch |err| switch (err) {
            error.Dropped => {}, // counted
            error.OutOfMemory => self.metrics?.incMessagesFailed(),
        };
    }
    self.wakeOutboundDrain();
}
```

`enqueueOutbound`：`dupe` topic/payload → tryPush；满则按 `overflow` 丢头或拒新，bump drop 计数；`disconnect` 策略额外 `closeNodeSocket`。

### 1.5 Phase 交付

| Phase | 代码 | 验收 |
|-------|------|------|
| **B** | `OutboundConfig`、outbox 环、`enqueue`/`drain`、`fanOut` 双路径、`wake`、stop 关队列 | 见 §1.7；`capacity=0` 全绿 |
| **C** | `ClusterMetrics` 新计数 + `toPrometheus` | scrape 含 drop reason；depth/oldest |
| **D** | 三策略专测 + `DISTRIBUTED.md`「投递与丢失窗口」 | RSS 有界说明；zim 对账指引 |

### 1.6 指标（Phase C）

全局原子（peer 维先做 **sum + max**，避免 Prometheus 高基数 peer id label）：

| 名 | 类型 | 含义 |
|----|------|------|
| `zigmodu_cluster_bus_enqueue_total` | counter | 入队成功 |
| `zigmodu_cluster_bus_dropped_total` | counter | 总分片；reason 用 **三条独立计数** `dropped_queue_full` / `dropped_send_failed` / `dropped_quarantined`（避免 label 解析复杂度） |
| `zigmodu_cluster_bus_queue_depth` | gauge | 所有 peer depth 之和 |
| `zigmodu_cluster_bus_queue_depth_max` | gauge | 单 peer 最大 depth |
| `zigmodu_cluster_bus_oldest_queued_ms` | gauge | 全局最老队头等待 |

保留现有 `messages_sent` / `failed`：`sent` 在 **真正 sendFramed 成功** 时加；`failed` = 发送失败；与 `dropped_*` 不双计同一事件（满队列只记 dropped，不记 failed）。

### 1.7 测试清单（名称可微调）

| 测试 | 断言 |
|------|------|
| `outbound queue drop_oldest caps depth` | 推 2×capacity，depth==capacity，dropped>0 |
| `outbound queue drop_newest rejects without evict` | 满后再推失败，队头 topic 不变 |
| `outbound disconnect policy closes socket` | overflow=disconnect → socket null |
| `node refcount survives queued frames across disconnect` | 入队后 disconnect，drain/free 后不 UAF（已有 refs 测扩展） |
| `slow peer outbox does not stall other peer publish` | 3 bus；B 停读；A→C publish 延迟 << sndtimeo（`queue_capacity>0`） |
| `queue_capacity zero keeps sync fanOut` | 行为与改前一致（可复用既有集成测） |
| `setOutboundConfig after start fails` | `error.AlreadyStarted` |

基准（非门禁）：`scripts/bench-bus-fanout.sh` 草稿——1/8 writers × 300 B，结果贴 #11。

### 1.8 文件级改动（#11）

| 文件 | 改动 |
|------|------|
| `src/core/DistributedEventBus.zig` | Node.outbox、enqueue/drain、fanOut 分支、start/stop |
| `src/core/cluster/ClusterMetrics.zig` | 新计数 + Prometheus（C） |
| `src/core/cluster/ClusterBootstrap.zig` | `Config.outbound` 转发 |
| `docs/reference/DISTRIBUTED.md` | §2 投递 / 丢失窗口 |
| `docs/reference/UPGRADING.md` | opt-in 说明 |
| `CHANGELOG.md` | `[Unreleased]` / 1.1 节 |

---

## 2. #12 — StreamFactory 抽象（零依赖）

### 2.1 定界

生产机密性 = **sidecar**；HMAC 帧认证不变；无 OpenSSL；无「假 TLS」。

### 2.2 API（锁定文件名）

新文件 [`src/core/cluster/StreamFactory.zig`](../../src/core/cluster/StreamFactory.zig)：

```zig
pub const Stream = std.Io.net.Stream;

pub const StreamFactory = struct {
    ctx: *anyopaque = undefined,
    wrapInbound: *const fn (ctx: *anyopaque, plain: Stream) anyerror!Stream = wrapIdentity,
    wrapOutbound: *const fn (ctx: *anyopaque, plain: Stream, peer_host: []const u8) anyerror!Stream = wrapIdentityOutbound,

    fn wrapIdentity(_: *anyopaque, plain: Stream) anyerror!Stream {
        return plain;
    }
    fn wrapIdentityOutbound(_: *anyopaque, plain: Stream, _: []const u8) anyerror!Stream {
        return plain;
    }
};

pub const plain: StreamFactory = .{};

/// Future: returns error.TlsUnavailable until std has server TLS.
pub fn tlsUnavailableFactory() StreamFactory { ... }
```

接线（plain 零开销：函数指针为 identity）：

1. Bus：`accept` 得 socket 后 `wrapInbound`；`connectToNode` dial 后 `wrapOutbound(host)`。
2. `NetworkTransport.connect` / Raft accept 同形。
3. `ClusterBootstrap.Config.stream_factory: StreamFactory = .plain`。

**所有权**：wrap 返回的 Stream 取代 plain；若实现替换 fd，须 close plain。identity 不 double-close。

**预检**：`BootstrapConfig.allow_plaintext_cluster: bool = true`。多节点且 peer 非 loopback 且 `allow_plaintext_cluster==false` → `start` 返回 `error.PlaintextClusterForbidden`（loud-ack，对偶 `allow_unauthenticated_cluster`）。默认 true = 不打碎 VPC 明文。

### 2.3 验收 / 不做

- recording factory 单测：inbound/outbound wrap 次数。
- soak-cluster + sidecar 零回归。
- **不做**：Client TLS 充 server；自研记录层。

---

## 3. #13 — 发现 / SRV / 成员联动

### 3.1 已有

`connect*Resolved`；gossip 字面量 + 一次 warn。

### 3.2 Phase 细节

**13a — 周期重解析**

- `AddressBook` / 静态 peer：每个 peer 记 `host` 字符串（不只解析后的 `IpAddress`）。
- `ClusterBootstrap.tick` 或独立 `rediscover_every_ms`（默认 0=关；建议文档值 5000）：对未连接或最近失败的 peer `resolveHost`；地址变则 dial 新地址。
- Gossip **继续只认 IP 字面量**（不在 tick 上做 DNS）。

**13b — SRV**

- 新文件 `src/core/cluster/DnsSrv.zig`：UDP DNS 查询，解析 SRV 答案（priority, weight, port, target）。
- `PeerDiscovery.resolve`：若 `srv_domain` 非 null，查可配名（默认 `_zigmodu._tcp.<srv_domain>`），对每个 target `resolveHost`，合并进 peer 列表（id 默认 = target 主机名短名或整 target，文档钉一种）。
- 无记录 / 超时：空增量 + `resolve_failures++`，不把查询失败当成静态 peer 失败。
- 单测：固定报文字节 fixture，不碰真 DNS。

**13c — 成员 → 总线**

在 `ClusterBootstrap.tick` 末尾：

```text
view.acquire()
for member in snapshot:
  if member.id != self and not bus.hasNode(id): connectToNode(id, addr)
for connected in bus.nodes:
  if id not in snapshot: disconnectNode(id)
  else if addr changed: disconnect + connect
view.release()
```

开关：`Config.auto_mesh_bus: bool = false`（默认关，避免双连/测试惊吓）；zim 生产打开。

指标：`peer_connected`、`reconnects`、`resolve_failures`（可进 ClusterMetrics）。

### 3.3 验收

- Fixture SRV 解析测。
- 文档复现：Compose 换 IP ≤ 2×reconnect（`auto_mesh_bus=true` + `rediscover_every_ms>0`）。
- `PeerDiscovery` 去掉「SRV deferred」注释。

---

## 4. 工程批次

| 批次 | 范围 | 预估 | 可并行 |
|------|------|------|--------|
| **1.1-A** | #11 B 队列+drain | **已做** | 与 G |
| **1.1-B** | #11 C 指标 + 慢 peer publish 测 | **已做** | |
| **1.1-C** | #11 D 策略+投递文档 | **已做** | |
| **1.1-D** | #13a 周期重解析 | **已做** | |
| **1.1-E** | #13b DnsSrv | **已做** | |
| **1.1-F** | #13c auto_mesh_bus | **已做** | |
| **1.1-G** | #12 StreamFactory + plaintext gate | **已做** | 与 A |

发版：攒进 **1.1.0-alpha**，遵守「每周至多一版」；0.43.x 只收 Phase A 类行为收紧/缺陷。

---

## 5. zim 对接契约（验收对外口径）

启用队列后 zim 应假设：

1. 跨副本推送 **可丢**；客户端用既有拉取 / `GetMaxSeq` 补齐。
2. 看 `dropped_queue_full` / `queue_depth_max` / `oldest_queued_ms` 定容量，而不是假设 publish==delivered。
3. 跨主机加密 = 部署 sidecar，不是 `authEnabled`。
4. 滚动发布：peer 用 DNS 名 + `connect*Resolved` / 13a；总线全自动连开 `auto_mesh_bus`。

推荐起步配置：

```zig
.outbound = .{ .queue_capacity = 1024, .overflow = .drop_oldest },
.auto_mesh_bus = true,
.rediscover_every_ms = 5_000,
.allow_plaintext_cluster = false, // 仅当边车/VPC 策略已声明时
```

---

## 6. 风险

| 风险 | 缓解 |
|------|------|
| 入队 dupe 分配 | B 先正确；D 后可加 slab（不挡 B） |
| drain 与 stop 死锁 | 关 outbox 唤醒 drain；drain 不持 `nodes_lock` 写 socket |
| 心跳被数据队列堵住 | 心跳绕过 outbox（§1.1） |
| SRV 沙箱 | fixture 测；集成 SkipZigTest |
| StreamFactory 被当成已加密 | CHANGELOG + `allow_plaintext_cluster` 文案；A-2 定界不动 |

---

## 7. Issue 映射

| Issue | 规划 | 关闭条件 |
|-------|------|----------|
| #7 | A 已做；其余并入 #11 B | 1.1-A 后关 |
| #11 | B–D | 1.1-A..C；at-least-once 拆新 issue |
| #12 | StreamFactory + sidecar | 1.1-G 后标 `blocked on std server TLS` |
| #13 | 13a–c | 1.1-D..F + 换 IP 复现 |

---

## 8. 1.1-A 开工清单（下一执行会话）

1. `OutboundConfig` + `setOutboundConfig` / Bootstrap 字段（默认 0）。
2. `Node`：可选 `outbox` 指针；`registerNode` 按配置分配环。
3. `enqueueOutbound` + `overflow` 三分支（B 可先只实现 `drop_oldest`，D 补齐另外两个——**改为 B 一次做齐三策略**，测好写好，避免二次拧 API）。
4. `outboundDrainLoop` + `wakeOutboundDrain`；接入 `start`/`stop`/`abortStart`。
5. `fanOut` 双路径；心跳保持直写。
6. 专测 §1.7 前四条 + capacity=0 烟雾。
7. CHANGELOG / DISTRIBUTED 草稿段 + #11 进度评论。

**B 范围收紧说明**：三策略在 1.1-A 一并实现（API 一次成型）；1.1-B 纯指标；1.1-C 文档与 zim 对账段落 + bench 脚本。
