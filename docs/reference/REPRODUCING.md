# 复现发布证据

> 仓库里所有"已闭环"判定都需要能被别人复跑。这里把每条证据写成：
> 本地一条命令、夜间 CI 的对应 artifact、以及"通过"长什么样。
>
> 前提：Zig **0.17.1**（CI 锁定版本，`.github/workflows/ci.yml` → `ZIG_VERSION`），
> 仓库根下执行，沙箱缓存一律 `export ZIG_GLOBAL_CACHE_DIR=.zig-global-cache`。

## 一览

| 证据 | 本地复现 | 夜间 CI artifact（`nightly-soak-<sha>`，留存 30 天） | 通过信号 |
|------|---------|------------------------------------------------------|---------|
| HTTP + 多租户 soak | `zig build soak -Dsoak-clients=64 -Dsoak-iterations=200` | `soak.log` | 租户隔离零串扰、RSS/线程不增长，exit 0 |
| 集群 soak（选举/复制/总线不变量） | `zig build soak-cluster`（预算可用 `SOAK_CLUSTER_RSS_BUDGET_MIB` 覆盖） | `soak-cluster.log` | seq 无洞无重、三份日志逐字节一致、fd/RSS/线程不增长 |
| Runtime stress（监督树/池/定时器） | `bash scripts/runtime-stress-record.sh [duration_ms] [history_path]` | `runtime-stress.log` + `runtime-stress-history.jsonl` | 守恒断言全过、零分配违例，history 追加一行 schema-v1 JSON |
| 混合版本集群对跑（B-11） | `bash scripts/ci-mixed-version.sh`（`MIXED_OLD_REF=v0.32.0`，`MIXED_EXPECT=refuse\|interop`） | `mixed-version.log` | refuse：旧节点帧/握手被**可 grep 地**拒绝且新节点正常选举复制；interop：单 mesh 单 leader、零拒绝；SIGTERM 全部 exit 0 |
| CL/TE 走私端到端（B-15） | `cd examples/production-deploy/smuggling-e2e && ./run.sh`（无 docker 自动跳过；`--require` 强制） | —（push 门禁自行执行） | nginx 转发日志与后端分发日志**逐条相等** |
| 集群 mTLS 边车拓扑（A-2） | `cd examples/production-deploy/cluster-sidecar && ./run.sh`（同上 skip/`--require` 约定） | —（按需本地跑） | 唯一选主 + mesh 全连 + 明文绕过被拒 + 无证书握手被拒 + 干净退出 |
| Fuzz（有界） | `zig build test --fuzz=2000 -Ddb=all -Dtest-llvm=true --test-timeout 300s` | —（同夜间 job 日志） | exit 0；x86_64 上 **必须**带 `-Dtest-llvm=true`（默认后端不产 sancov 覆盖段，见 `ci.yml` Fuzz 步注释） |
| Bench 基线 + 分配预算（B-13） | `bash scripts/check-bench.sh`（`THRESHOLD=2.0`，基线 `bench-baseline.ci.json`） | benchmark job 日志 | 32 条基线全在门内、32 条 `max_alloc_per_op` 预算零违例 |
| x86_64 bench 跨宿主门禁（A2，阈值放宽到 3.0×） | `BENCH_THRESHOLD=3.0 bash scripts/check-bench.sh`（默认基线 `bench-baseline.json` 即 aarch64 记录；跨宿主读法 `--ratios <log>…`） | **独立 artifact** `bench-x86_64-<sha>` 里的 `bench-x86_64.log`（同 30 天留存） | 所有指标 ≤3.0× aarch64 基线 + `max_alloc_per_op` 预算零违例（分配计数与宿主无关，不放宽）；红之前 step 输出完整指标表与 FAIL 段（含 samples 与 host check）。3.0× 比同宿主门禁的 2.0× 宽，因为基线来自另一机器类（绝对值实测差 ~1.3×、ring 比值差 ~9× 且方向对 x86_64 有利），阈值只拦数量级回归 |
| 确定性回放双跑（五 Worker 级联，Deterministic Runtime Phase D） | `cd examples/quant-replay && zig build run` | CI job 日志（`ci.yml` "Run the quant-replay example"，六条 `[assert]` 全 PASS 即绿） | 六条断言全 PASS 且 ledger digest 恒为 `0xbcdc937106650c23`；**该 digest 是场景的稳定常量**（喂入为固定种子随机游走、管线内唯一随机源是 seed-42 的 `rt.rng()`），换机器不应变化——变了就是确定性破坏，按确定性破坏上报 |

## 确定性回放双跑（固定输入 → 预期输出）

`examples/quant-replay` 是「输入与时间可控 → 执行有界 → 顺序可追踪 → 故障可重放 →
结果可验证」这条链的最小完整样本：record 跑一个录制日，replay 从 ZDL1 日志重放同一条
管线，五 Worker 级联（book→alpha→risk→exec→ledger），两边 ledger 逐条比对。

```bash
cd examples/quant-replay && zig build run   # exit 0 = 全部断言通过
```

**预期输出**（确定性常量，任何机器上都必须逐字符一致；不同即确定性破坏）：

```
info: [record] day done: trades=240 log_records=249 holes=0 (entries=170)
info: [assert] log holds the whole boundary: 249 records for 240 trades (the rest are wheel marks), clean: PASS
info: [assert] ledger byte-identical: record=170 entries digest=0xbcdc937106650c23, replay x2 agree: PASS
info: [assert] book state identical: bid=10008 ask=10008 vwap=10012 prints=240: PASS
info: [assert] counters identical: signals=161 approved=109 rejected=52 fills=109 position=39 pnl=1010 marks=9 (wheel-reproduced): PASS
info: [assert] the day was non-vacuous: every downstream path fired (signals/fills/rejects/marks all > 0): PASS
info: [assert] seed fork is legal: seed 43 digest=0x79db8e9f4f023dc5 != seed 42's 0xbcdc937106650c23, and two seed-43 runs agree: PASS
```

最后一条是**故意分叉**验证：换 seed 必须产生不同 digest（且同 seed 两次跑必须一致）——
"改了输入而结果不变"才是确定性被假的信号。录制的日志留在 `./quant-replay-day/`，可用
`zig build replay-inspect -- examples/quant-replay/quant-replay-day --track md --limit 3`
离线检查（无需起 runtime）。

## 下载夜间 artifact

夜间 job 每次跑完上传一份 `nightly-soak-<commit-sha>`（30 天留存，`ci.yml` "Upload nightly
soak/stress logs" 步，`if: always()`——**红的那晚日志一定在**）；同一个 schedule 还有一个并行的
`bench-x86_64` job 上传 `bench-x86_64-<sha>`（同 30 天、同 `always()`；该 job 现在是**真实门禁**：
对 aarch64 基线 3.0× 阈值，见上表——红 = 有指标超阈或基础设施失败，两种情况下 FAIL 段都在
artifact 日志里）。
另外，`nightly-watchdog.yml` 每天 06:47 UTC 复核最近一次 scheduled run：夜间没跑或跑红时它自己变红
（job summary + annotation），不再有"被 cancel 与绿夜看起来一样"的盲区：

```bash
# 找到最近一次夜间运行
gh run list --workflow ci.yml --event schedule --limit 5

# 直接按名字下载某次提交的 artifact
gh run download -n nightly-soak-<sha>
# x86_64 bench 跨宿主证据（同一夜间 run 的独立 artifact）
gh run download -n bench-x86_64-<sha>
# 或先定位 run 再下载它的全部 artifact
gh run download <run-id>
```

解开后就是上表第三列的那组文件。`runtime-stress-history.jsonl` 是 **commit → stress 结果**
的时间序列，读回趋势：

```bash
python3 scripts/runtime_stress_trend.py runtime-stress-history.jsonl
# 多晚的序列直接拼接再喂：cat a.jsonl b.jsonl | python3 scripts/runtime_stress_trend.py /dev/stdin
```

同一次 artifact 里还有 `soak-history.jsonl` 与 `soak-cluster-history.jsonl`
（`SOAK_HISTORY` / `SOAK_CLUSTER_HISTORY`），schema 同为 v1、用 `kind` 区分：

```bash
python3 scripts/soak_trend.py soak-history.jsonl soak-cluster-history.jsonl
# 本地录一次：bash scripts/soak-record.sh .   （两个文件已 gitignore）
```

## 端到端请求曲线（原语 ≠ 请求）

微基准（`bench-results.json`）量的是原语；"一次请求多快"要另跑一条：

```bash
bash scripts/bench-e2e.sh --requests 400 --json-out e2e.jsonl
# 需要 python3 -m pip install h2；脚本自己起/停 examples/http-stress-test
```

同一条命令里比较 h1 keep-alive 与 h2c（同一 host、同一 handler），输出 schema-v1，
带 commit 与宿主，可按 `kind: "http-e2e"` 累积成序列。脚本默认 **ReleaseFast**：
Debug 下 h2 帧路径会被逐帧 `std.log.debug` 拖慢一个数量级（曾把 275 req/s 误读成框架缺陷）。
ReleaseFast + `h2load` 的现状：h1 67.3k、h2c 125–130k（16 连接 × 16 流），同并发下单请求
中位数 h2 208 µs vs h1 225 µs —— 读数口径见 `docs/reference/READING_NUMBERS.md`。

## 交给外部复现者：一个包装齐

```bash
bash scripts/repro-pack.sh --out /tmp /tmp/e2e.jsonl /tmp/soak.log
# → /tmp/repro-<sha>-<utc>.tar.gz：commit/宿主/zig 指纹、build.zig.zon、
#   bench 基线、dirty diff、附带的证据文件，以及 REPRODUCE.md（命令清单）
```

包不构成独立审计，但它让"在同一个 commit 上跑同样的命令"不需要先读 CI YAML。
独立验证仍要一个**非本仓库自动化**的复现记录。

## 复现时的口径说明（别踩坑）

- **所有等待都是有界轮询**：hang 住 = 失败，不会永远卡住 CI——复现出 hang 本身就是有效证据。
- `ci-mixed-version.sh` 会在浅克隆里自己 fetch 旧 tag；`MIXED_EXPECT=interop` 只对
  "wire 字节没变过"的版本对成立（如 v0.38.0 × master），对 v0.32.0 用 `refuse`。
- 宿主演播读数（调度延迟、allocator 页驻留）**只打印不断言**；macOS 与 Linux runner 的
  RSS 形状不同，`soak-cluster` 的 RSS 预算就是为此显式提到 192 MiB 的（见该步注释）。
- 没有 docker 的机器上 `smuggling-e2e/run.sh` 打印 skip 并 exit 0——**那不算复现过**，
  要证据就加 `--require`。
- fuzz 的 `--fuzz=2000` 上界是刻意的：不带界的 `--fuzz` 会打开 webui 永不退出。

## 这份文档没有关上独立验证

脚本公开 + artifact 可下载只解决"**能不能**被独立验证"，不等于"**已经被**独立验证"。
独立验证要等到第一个**非本仓库自动化**的复现记录（issue / PR / 第三方报告均可）。
