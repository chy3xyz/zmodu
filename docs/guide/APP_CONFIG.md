# 应用配置约定（env / 文件）

> **根 pub：`zmodu.AppSettings` / `zmodu.app_settings`**（`src/config/AppSettings.zig`）。  
> 本页固定**一组标准键**与 **sqlx / zent / 集群** 接线。  
> 框架另有 `ConfigManager` / `TomlLoader` / `ExternalizedConfig` / `SecretsManager`。  
> 通用反射 bind / profile / `${VAR}` 仍可在 1.0 内继续做（见 §7）。

应用侧可选薄封装：scaffold 写入 `src/env_settings.zig`（re-export + 嵌套私有键）；示例
[`examples/_shared/env_settings.zig`](../../examples/_shared/env_settings.zig) 同形。

## 1. 标准环境变量

### 1.1 数据库（sqlx ↔ zent 共用连接面）

| 键 | 含义 | 默认（应用侧） | 备注 |
|----|------|----------------|------|
| `DB_DRIVER` | `sqlite` / `mysql` / `postgres`（`postgresql` 同义） | 示例多为 `sqlite`；scaffold 默认 `mysql` | 决定打开哪条栈 |
| `DB_HOST` | 主机 | `127.0.0.1` | 字面 IP，避免 `localhost` 解析踩坑 |
| `DB_PORT` | 端口 | mysql `3306`；postgres `5432` | 未设时按驱动默认 |
| `DB_USER` / `DB_PASS` / `DB_NAME` | 账号与库名 | `root` / `""` / 应用名 | sqlite 时 `DB_NAME` 可当路径回退 |
| `DB_SQLITE` | SQLite 文件路径 | `:memory:` | **优先于**各示例历史键（见下） |
| `DB_MAX_OPEN` / `DB_MAX_IDLE` | sqlx 池连接数 | `10` / `5` | `:memory:` 经 `toSqlxFields` 强制 `1/1` |
| `DB_MAX_WAIT_MS` | sqlx 取连接等待 | `5000` | |
| `DB_MAX_LIFETIME_SECS` / `DB_MAX_IDLE_SECS` | sqlx 连接寿命 / 空闲 | `3600` / `300` | |
| `DB_QUERY_TIMEOUT_MS` | sqlx 查询超时 | `30000` | |
| `DB_POSTGRES_CONNINFO` / `DATABASE_URL` | libpq 连接串 | `""` | 非空时覆盖 host/port/user/pass/name（仅 postgres） |

**历史别名（仍可读，新代码写 `DB_SQLITE`）**：`SHOPDEMO_SQLITE`、`TENANT_MGMT_SQLITE`、`ZENT_SQLITE`、`ZFSAAS_SQLITE`、`TENANT_SHOP_SQLITE`。

### 1.2 zent 连接池（`ConnPool.Options`，与 sqlx 池字段名不同）

| 键 | 对应 zent 字段 | 默认 | 备注 |
|----|----------------|------|------|
| `ZENT_POOL_PRESET` | — | `default` | `production` / `prod` → 对齐 `Options.productionRecommended()`（min4/max16/wait2000）再被下面键覆盖 |
| `ZENT_POOL_MIN` | `min_connections` | preset 或 `1` | 至少 1，且 ≤ max |
| `ZENT_POOL_MAX` | `max_connections` | preset 或 `DB_MAX_OPEN` 或 `8` | 未设时回退 `DB_MAX_OPEN` |
| `ZENT_POOL_MAX_WAIT_MS` | `max_wait_ms` | preset：`2000`；否则 `0`（fail-fast） | zent 默认 0 与 sqlx 5000 **不同** |
| `ZENT_POOL_MAX_IDLE_SECS` | `max_idle_secs` | `300` | |
| `ZENT_POOL_MAX_LIFETIME_SECS` | `max_lifetime_secs` | `3600` | |
| `ZENT_POOL_QUERY_TIMEOUT_MS` | `query_timeout_ms` | 空 = `null`（驱动默认） | |
| `ZENT_POOL_HEALTH_CHECK_ON_BORROW` | `health_check_on_borrow` | `true` | 规范名（与 zent BEST_PRACTICES 一致）；短别名 `ZENT_POOL_HEALTH_CHECK` 仍可读 |
| `ZENT_POOL_HEALTH_CHECK_INTERVAL_MS` | `health_check_interval_ms` | preset：`5000`；否则 `0` | zent ≥1.1：距离上次健康检查不足该间隔时跳过 borrow ping；`0` = 每次 borrow 都 ping |
| `ZENT_POOL_PRESERVE_PREPARED_ON_RESET` | `preserve_prepared_on_reset` | `false` | zent ≥1.2，**仅 PostgreSQL**：复用 release reset 后的命名 prepared statement；仅当 borrower 不改 `search_path`/role 且不用 TEMP 对象/DDL 时开启，否则保持 `false` 避免陈旧 relation OID |
| `DB_REPLICA_URL` / `PG_REPLICA_DSN` | ReadWritePool 副本 | `""` | `loadReplicaDsn`；URI 与 libpq conninfo 二选一拼写 |

`:memory:` SQLite **不要**开多连接池（每连接独立库）。文件/网络库用 `loadZentPool` + `ConnPool.init`。

zent ≥**0.99.1**：`Options.productionRecommended().with(.{ .max_connections = p.max_connections, … })` 做纯值覆盖（池尺寸/`connect` **不可热更**，须重启）。权威：[`docs/reference/ZENT.md`](../reference/ZENT.md) §6 · 上游 BEST_PRACTICES §5f。

### 1.3 Redis / 缓存 / HTTP / JWT

| 键 | 默认 | 备注 |
|----|------|------|
| `REDIS_URL` | `""` | 解析 `redis://[user:]password@host:port/db`；`rediss://` 置 `use_tls`（客户端**尚无 TLS**，`connect` → `RedisTlsNotSupported`，防静默明文） |
| `REDIS_HOST` / `REDIS_PORT` / `REDIS_USERNAME` / `REDIS_PASSWORD` / `REDIS_DB` | `127.0.0.1` / `6379` / `""` / `""` / `0` | 未设时回退 URL；`REDIS_USERNAME` = Redis 6+ ACL |
| `REDIS_TLS` | `false` | 或 URL `rediss://`；真 → 启动即拒（等客户端 TLS） |
| `REDIS_POOL_SIZE` | `100` | |
| `REDIS_READ_TIMEOUT_MS` / `REDIS_WRITE_TIMEOUT_MS` | `3000` | |
| `REDIS_CONNECT_TIMEOUT_MS` | `0`（内核默认） | |
| `CACHE_PREFIX` | `""` | `Cache.key(buf, logical)` 拼前缀 |
| `HTTP_PORT` | 示例自定 | 与 `Server.fromEnv` 一致 |
| `HTTP_MAX_BODY` | 8MiB | |
| `HTTP_MAX_CONNECTIONS` | `0`（无限；旗舰示例可再默认 4096） | |
| `HTTP_HEADER_TIMEOUT_MS` / `HTTP_IDLE_TIMEOUT_MS` / `HTTP_BODY_TIMEOUT_MS` | `10000` / `0` / `30000` | idle `0` = 继承 header |
| `HTTP_RESPONSE_WRITE_TIMEOUT_MS` / `HTTP_REQUEST_TIMEOUT_MS` | `30000` | |
| `WS_WRITE_TIMEOUT_MS` | `0` | |
| `HTTP_SOCKET_BUFFER_BYTES` | `2048` | `0` = 不改 OS buf |
| `JWT_SECRET` | 仅本地演示可占位 | 生产：`Preflight.secretCheck` + SecretsManager |

### 1.3b AI / OTLP（连接面，非 Agent/Workflow 对象）

| 键 | 默认 | 备注 | 热更 |
|----|------|------|------|
| `AI_BASE_URL` | `""` | 空 = 未配置；别名 `LLM_ENDPOINT` | **必须重启** |
| `AI_API_KEY` | `""` | 别名 `LLM_API_KEY` | **必须重启**（或走 KeyManager 轮换 API） |
| `AI_MODEL` | `gpt-4o-mini` | 别名 `LLM_MODEL` | **必须重启** |
| `OTLP_ENDPOINT` | `""` | `http(s)://…` → `OtlpExporter.init` / `initWith`；空 = 不开导出 | **必须重启**（无 `setEndpoint`；重建 exporter） |
| `OTLP_SERVICE_NAME` | `zmodu` | resource `service.name` | **必须重启** |
| `OTLP_HEADERS` | `""` | `key=value,key2=value2`（别名 `OTEL_EXPORTER_OTLP_HEADERS`）；`parseOtlpHeadersCsv` → `OtlpExporter.initWith` | **必须重启** |
| `OTLP_SAMPLE_RATIO` | `1.0` | `[0,1]` 根 span 采样率（别名 `OTEL_TRACES_SAMPLER_ARG`）→ `DistributedTracer.sample_probability` | **必须重启** |
| `OTLP_DEPLOYMENT_ENV` | `""` | resource `deployment.environment`（别名 `DEPLOYMENT_ENVIRONMENT` / `OTEL_DEPLOYMENT_ENVIRONMENT`） | **必须重启** |
| `OTLP_SERVICE_VERSION` | `""` | resource `service.version`（别名 `OTEL_SERVICE_VERSION`） | **必须重启** |

`settings.ai` / `settings.otlp`；`configured()` 看 URL/endpoint 非空。`settings.otlp.headers_csv` 原样保留；接线时用 `app_settings.parseOtlpHeadersCsv` 填入 `initWith`。采样：`tracer.sample_probability = settings.otlp.sample_ratio`（子 span / `startContinued` 继承父/`traceparent` flags）。HTTP 真 span：`http.tracingWithTracer(&opts)`（`tracing()` 只做关联 id）。

**尚未进 AppSettings**（勿发明环境变量当真能力）：完整 `OTEL_TRACES_SAMPLER` 名表（仅支持 ratio ARG）。Vault / `AgentSpec` / Guard **不**进 `AppSettings`。

### 1.4 zmodu 集群（`ClusterBootstrap.BootstrapConfig` + bus outbox）

敏感项用 **64 位 hex**（32 字节），经 `parseHex32Optional` 再塞进 Bootstrap；生产走 SecretsManager / `cluster.env`，勿提交仓库。

| 键 | 对应字段 / 行为 | 默认 | 备注 |
|----|-----------------|------|------|
| `CLUSTER_NODE_ID` | `node_id` | `""`（空 = 未启用集群） | `loadCluster().enabled()` |
| `CLUSTER_PORT` | `port`（Raft/成员端口） | `9000` | **不要**与 HTTP 端口混用；也勿再单独 `EventBus.start(port)` |
| `CLUSTER_PEERS` | `peers` CSV | `""` | `id@host:port,...`；多节点必须带 `@id` |
| `CLUSTER_RAFT_SIZE` | `raft_cluster_size` | `3` | |
| `CLUSTER_SECRET` | `cluster_secret` hex | `""` | 共享 MAC；生产宜关 `CLUSTER_ALLOW_SHARED_SECRET` 并改用 A-1 |
| `CLUSTER_OWN_KEY` | `own_key` hex | `""` | A-1 本节点签名密钥；**勿**与 `BUS_KEY` 混用（见下） |
| `CLUSTER_PEER_KEYS_FILE` | A-1 peer 表路径 | `""` | 每行 `id=<64 hex>`；`loadPeerKeysFile` / `parsePeerKeysContent` |
| `CLUSTER_ALLOW_SHARED_SECRET` | `allow_shared_cluster_secret` | `true` | 生产建议 `false` |
| `CLUSTER_ALLOW_UNAUTH` | `allow_unauthenticated_cluster` | `false` | 仅开发 |
| `CLUSTER_ALLOW_PLAINTEXT` | `allow_plaintext_cluster` | `true` | #12：`false` 时多节点非 loopback → `PlaintextClusterForbidden`（须 sidecar mTLS） |
| `CLUSTER_SNAPSHOT_THRESHOLD` | `snapshot_threshold_entries` | `0`（关） | 生产建议 `1024`（`withRecommendedLogCompaction`） |
| `CLUSTER_OUTBOUND_QUEUE` | `outbound.queue_capacity` | `0`（同步 fan-out） | zim 建议 `1024` |
| `CLUSTER_OUTBOUND_DRAIN_BATCH` | `outbound.drain_batch` | `1` | 高扇出建议 `64`（≤1024） |
| `CLUSTER_OUTBOUND_OVERFLOW` | `outbound.overflow` | `drop_oldest` | `drop_oldest` \| `drop_newest` \| `disconnect` |
| `CLUSTER_OUTBOUND_DELIVERY` | `outbound.delivery` | `at_most_once` | `at_least_once` = #16 内存 ack/重试（两侧都开；认证 mesh） |
| `CLUSTER_OUTBOUND_ACK_TIMEOUT_MS` | `outbound.ack_timeout_ms` | `1000` | 仅 `at_least_once` |
| `CLUSTER_OUTBOUND_MAX_INFLIGHT` | `outbound.max_inflight` | `64` | 满窗该帧仍 at-most-once |
| `CLUSTER_OUTBOUND_MAX_RETRIES` | `outbound.max_retries` | `8` | 含首次发送 |
| `CLUSTER_OUTBOUND_DURABLE_PATH` | `outbound.durable_inflight_path` | （空） | #16 Phase 2：非空则持久化 inflight 日志（仅 `at_least_once`） |
| `CLUSTER_REDISCOVER_MS` | `rediscover_every_ms` | `0` | 生产建议 `5000` |
| `CLUSTER_SRV_DOMAIN` | `srv_domain` | `""` | DNS SRV 发现 |
| `CLUSTER_AUTO_MESH_BUS` | `auto_mesh_bus` | `false` | 与 rediscover 同开 |
| `CLUSTER_BUS_CONNECT_TIMEOUT_MS` | bus dial 超时 | `5000` | |

细则与闸门：[`docs/reference/DISTRIBUTED.md`](../reference/DISTRIBUTED.md)。边车 demo 密钥文件：`examples/production-deploy/cluster-sidecar/certs/cluster.env`。

#### A-1 密钥与 sidecar `cluster.env` 别名

**不要**把整张 peer 密钥表塞进单一 env 变量。推荐：

| 材料 | 应用侧（APP_CONFIG） | sidecar demo（`cluster.env`） | 含义 |
|------|---------------------|-------------------------------|------|
| 共享 MAC（弱，仅认证不绑身份） | `CLUSTER_SECRET` | `CLUSTER_SECRET` | 任意持钥可冒充任意节点；生产宜关 `CLUSTER_ALLOW_SHARED_SECRET` |
| 总线/帧演示密钥 | — | `BUS_KEY` | **demo 别名**，不是 `AppSettings` 标准键；生产用 A-1 `OWN_KEY`+peer 表 |
| 本节点密钥 | `CLUSTER_OWN_KEY` | `KEY_N1` / `KEY_N2` / …（按节点） | 该节点 `own_key`；`cluster-node` 用 `--own-key-hex` 接对应 `KEY_N*` |
| 其余节点密钥表 | `CLUSTER_PEER_KEYS_FILE`（文件） | 各节点自己的 `KEY_N*` 分发给对端 | 文件格式：`n2=<64hex>` 每行；或应用启动时从 Secrets/编排注入后写临时文件 |

示例文件形态：

```text
# peers.keys — CLUSTER_PEER_KEYS_FILE=/path/peers.keys
n2=289cd3c4daaee8aa5e8fdf01a9551eab0b94d28db6f9220ce50c37a6c97c0162
n3=6a0a88d7417f8723f68e5dddd0366b3a2db814a53c04e8cf551f1f4984724654
```

接线：`loadPeerKeysFile` → 填 `PeerKey{ .id, .key }` → `bootstrapConfigFromApp(view, peers, peer_keys)`。链路演示：[`examples/production-deploy/cluster-sidecar`](../../examples/production-deploy/cluster-sidecar/)。

进程可用 `zmodu.env_bind.loadDotEnvFile` + `mergeIntoEnvMap(..., prefer_existing=true)` 把 `.env` 合并进 `environ_map`（已有进程 env 优先）；生产仍建议编排 / Secret 注入。`APP_PROFILE` / `ZMODU_PROFILE` → `loadProfileName`（选 `config.<profile>.toml` 等）。

### 1.5 Preflight 建议必填键

| 场景 | `envCheck` 键 | 备注 |
|------|---------------|------|
| 有 JWT | `JWT_SECRET` | `secretCheck` 拒：`dev-secret`、`secret`、`changeme`、`test`、`dev-secret-change-me`（过短也会拒） |
| sqlx 生产 | + `dbCheck(&client)` | `queryRows` |
| zent 生产 | + `dbCheck(&pool)` 或 `zmodu_zent.dbCheckFn` | `ping` 或自定义 `SELECT 1` |
| 有迁移 | `migrationCheck` 在 apply 之后 | |

演示可用 `.warn` 放过占位 secret；生产保持默认 `.fatal`。

### 1.6 SecretsManager ↔ environ_map（启动优先级）

两条入口**互不自动合并**；应用决定谁赢：

| 优先级（推荐生产） | 来源 | 典型用途 |
|-------------------|------|----------|
| 1（最高） | `SecretsManager`（Vault / 文件 / `loadFromEnv("APP_")`） | `JWT_SECRET`、`DB_PASS`、`CLUSTER_SECRET` / `CLUSTER_OWN_KEY` |
| 2 | 进程 `init.environ_map`（含编排注入的 env） | 非敏感：`HTTP_*`、`DB_HOST`、池尺寸、功能开关 |
| 3（最低） | `.env` 经 `env_bind.loadDotEnvFile` + `mergeIntoEnvMap(..., prefer_existing=true)` | 本地开发；**已有进程 env 不被覆盖** |

```zig
var secrets = zmodu.security.SecretsManager.init(allocator);
defer secrets.deinit();
try secrets.loadFromEnv("APP_"); // APP_JWT_SECRET → key JWT_SECRET 视前缀约定
// 或 Vault：try secrets.configureVaultEx(...); try secrets.loadFromVault("secret/data/app");
const jwt = secrets.get("JWT_SECRET") orelse init.environ_map.get("JWT_SECRET") orelse return error.MissingJwt;
const cluster_hex = secrets.get("CLUSTER_SECRET") orelse "";
```

JWT / `DB_PASS` / `CLUSTER_*` hex **不要**提交进 git 的 `.env`。

## 2. 与现有框架组件的关系

| 组件 | 用来做什么 | 本约定下 |
|------|------------|----------|
| `init.environ_map` | 读键（Zig 0.17） | **主路径** |
| `zmodu.AppSettings` | 标准键 → 中性 struct | **根 pub**；含 DB/HTTP/JWT/Redis/Cache/Cluster/**Ai**/**Otlp** |
| `zmodu.env_bind` | `${VAR}` / `.env` / profile / `bindFromMap` | 反射与文件辅助 |
| `env_settings`（应用） | 可选 re-export / 嵌套私有键 | scaffold 生成；示例 `_shared` 同形 |
| `sqlx.Config` / `Client.open` | sqlx | `toSqlx` / `toSqlxFields` → 填 Config |
| zent `StoreEnv` / `sqlite.open` | SQLite 单连 | `Database.sqlite_path` |
| zent `ConnPool` | 池化 | `zmodu_zent.optionsFromZentPool` / `settings.zent_pool` |
| `ClusterBootstrap` | 成员 + Raft + bus | `toBootstrapView` + `bootstrapConfigFromApp` + `splitPeersCsv` |
| `Server.fromEnv` | HTTP 限额/超时 | 与 DB/集群正交 |
| `Preflight` | 启动闸 | `dbCheck`：`queryRows` **或** `ping`；另有 `dbCheckFn` |
| `SecretsManager` | 敏感值 | JWT / `DB_PASS` / `CLUSTER_*` hex |

## 3. 接线样例

默认入口是 **`zmodu.AppSettings.load`**。
分节 `zmodu.app_settings.loadDatabase` / `loadHttp` / … 仍可用。业务私有键继续 `env.get("MY_*")`，或：

```zig
const Settings = struct {
    base: zmodu.AppSettings,
    shop_theme: []const u8,
    pub fn load(env: *const zmodu.app_settings.EnvMap) Settings {
        return .{
            .base = .load(env, .{}),
            .shop_theme = zmodu.app_settings.get(env, "SHOP_THEME", "default"),
        };
    }
};
```

热更：`settings.overlayFlat(&ext)` 只覆盖 HTTP 限额/超时与 `cache.prefix`（忽略 `http.port`、DB、zent 池、集群、JWT），再 `settings.applyHttpRuntime(&server)`。也可直接用 `Server.externalizedConfigListener`。

一次应用 JSON（不 watch）：`AppSettings.applyJsonFileToHttp(&server, alloc, io, "config.runtime.json")`（内部 `loadJsonFileFlat` + `applyRuntimeConfigKey`）。嵌套 struct 反射：`env_bind.bindFromFlat`（点号键）/ `bindFromMap`（`HTTP_PORT` 形）。

### 3.1 sqlx

```zig
const settings = zmodu.AppSettings.load(init.environ_map, .{});
const f = settings.toSqlx();
const driver: zmodu.data.sqlx.Driver = switch (f.kind) {
    .sqlite => .sqlite,
    .mysql => .mysql,
    .postgres => .postgres,
};
var client = try zmodu.data.sqlx.Client.open(allocator, init.io, .{
    .driver = driver,
    .host = f.host,
    .port = f.port,
    .database = f.database,
    .username = f.username,
    .password = f.password,
    .sqlite_path = f.sqlite_path,
    .max_open_conns = f.max_open_conns,
    .max_idle_conns = f.max_idle_conns,
    .max_wait_ms = f.max_wait_ms,
    .max_lifetime_secs = f.max_lifetime_secs,
    .max_idle_time_secs = f.max_idle_time_secs,
    .query_timeout_ms = f.query_timeout_ms,
});
var server = zmodu.http.Server.init(init.io, allocator, settings.http.port);
settings.applyHttp(&server, .{});
```

### 3.2 zent SQLite + 可选 ConnPool

```zig
const settings = zmodu.AppSettings.load(init.environ_map, .{
    .legacy_sqlite_keys = &.{"ZENT_SQLITE"},
});
const p = settings.zent_pool;
_ = settings.replica_dsn; // ReadWritePool 时用
// 单连演示：
var store = try zmodu_zent.StoreEnv(Driver, Infos).open(allocator, settings.database.sqlite_path);
// 生产池（zent ≥0.99.1；connect 工厂打开同一 path / DSN）：
// var opts = if (p.production_preset)
//     ConnPool(Driver).Options.productionRecommended()
// else
//     ConnPool(Driver).Options{};
// opts = opts.with(.{
//     .min_connections = p.min_connections,
//     .max_connections = p.max_connections,
//     .max_wait_ms = p.max_wait_ms,
//     .max_idle_secs = p.max_idle_secs,
//     .max_lifetime_secs = p.max_lifetime_secs,
//     .health_check_on_borrow = p.health_check_on_borrow,
//     .health_check_interval_ms = p.health_check_interval_ms,
//     .query_timeout_ms = p.query_timeout_ms,
//     .io = io,
//     .connect = openDb,
// });
// var cp = try ConnPool(Driver).init(allocator, opts);
```

### 3.3 集群

```zig
const settings = zmodu.AppSettings.load(init.environ_map, .{});
const c = settings.cluster;
if (c.enabled()) {
    var peer_buf: [16][]const u8 = undefined;
    const peers = peer_buf[0..zmodu.app_settings.splitPeersCsv(c.peers_csv, &peer_buf)];
    // Optional A-1: loadPeerKeysFile(allocator, io, c.peer_keys_file) → PeerKey slice
    const view = try c.toBootstrapView();
    var boot_cfg = zmodu.bootstrapConfigFromApp(view, peers, &.{});
    // boot_cfg.transport = … 多节点必填真传输
    var boot = try zmodu.ClusterBootstrap.init(allocator, io, boot_cfg);
    _ = boot;
}
```

### 3.3b Redis

```zig
const settings = zmodu.AppSettings.load(init.environ_map, .{});
const f = settings.toRedis(); // 或 settings.redis.toRedisFields()
var redis = try zmodu.data.redis.Redis.new(allocator, init.io, .{
    .host = f.host,
    .port = f.port,
    .username = if (f.username.len > 0) f.username else null,
    .password = if (f.password.len > 0) f.password else null,
    .db = f.db,
    .pool_size = f.pool_size,
    .read_timeout_ms = f.read_timeout_ms,
    .write_timeout_ms = f.write_timeout_ms,
    .connect_timeout_ms = f.connect_timeout_ms,
    .use_tls = f.use_tls, // rediss:// / REDIS_TLS → connect 报 RedisTlsNotSupported
});
defer redis.deinit();
```

### 3.4 AI / OTLP

```zig
const settings = zmodu.AppSettings.load(init.environ_map, .{});
if (settings.ai.configured()) {
    // AiProvider.init(allocator, &http, settings.ai.base_url, settings.ai.api_key, settings.ai.model)
}
if (settings.otlp.configured()) {
    var csv_buf: [8]zmodu.app_settings.OtlpHeader = undefined;
    const parsed = zmodu.app_settings.parseOtlpHeadersCsv(settings.otlp.headers_csv, &csv_buf);
    var hdrs: [8]zmodu.observability.OtlpHeader = undefined;
    for (parsed, 0..) |h, i| hdrs[i] = .{ .name = h.name, .value = h.value };
    var exporter = try zmodu.observability.OtlpExporter.initWith(allocator, .{
        .service_name = settings.otlp.service_name,
        .endpoint_url = settings.otlp.endpoint,
        .headers = hdrs[0..parsed.len],
        .deployment_environment = settings.otlp.deployment_environment,
        .service_version = settings.otlp.service_version,
    });
    defer exporter.deinit();
    var tracer = try zmodu.observability.DistributedTracer.init(
        allocator, "app", settings.otlp.service_name, init.io,
    );
    defer tracer.deinit();
    tracer.sample_probability = settings.otlp.sample_ratio;
    // HTTP: var opts = http.TracingWithTracerOpts{ .tracer = &tracer, .on_finished = … };
    // try server.addMiddleware(http.tracingWithTracer(&opts)); // 勿与 tracing() 叠两份
    _ = exporter;
}
```

## 4. 无重启生效（热更新）边界

Zig 静态链接：**不能**热换 `.so` 里的业务代码（`HotReloader.reloadModule` 只记请求，应用自己决定重建/重启）。配置则分三档：

| 档 | 手段 | 典型键 / 行为 | 限制 |
|----|------|---------------|------|
| **可热更** | `ExternalizedConfig.watchFile` + `watch` + `addListener(ctx, cb)` | 功能开关、限流阈值、业务阈值、`CACHE_PREFIX`、只读展示类 | 回调里改**应用自己的**原子/快照；勿重开监听端口 |
| **有条件热更** | `Server.applyRuntimeConfigKey` / `applyRuntimeLimits` | `http.max_connections`、`http.*_timeout_ms`、`http.max_body_size`（点号键或 `HTTP_*` 同义） | 已建连可能仍用旧超时；中间件链不会因字段变更重建；**忽略** `http.port` |
| **必须重启** | — | `HTTP_PORT`、DB 驱动/DSN、zent 池尺寸/`connect` 工厂、`CLUSTER_*`（启动后 `setOutboundConfig` → `AlreadyStarted`）、未接 `JwksKeyRing` 的 JWT 密钥、Raft `transport` | 改 env/文件后滚动重启；密钥轮换走专用 API |

### 4.1 推荐接线（JSON 文件热更 → HTTP 限额）

```zig
var ext = zmodu.ExternalizedConfig.init(allocator, io);
defer ext.deinit();
try ext.watchFile("config.runtime.json", zmodu.jsonFlatFileLoader); // 展平为 http.max_connections 等
try ext.addListener(&server, zmodu.http.Server.externalizedConfigListener);
try ext.watch(.{ .interval_ms = 1000 });
defer ext.stopWatching();
```

- `jsonFlatFileLoader` / `loadJsonFileFlat`：对象嵌套 → 点号键；数组 → `.0` / `.1`；缺文件 → 空 map；非法 JSON → 错误。
- `addListener(ctx, cb)`：**破坏性**相对旧 `addListener(fn(key,value))`——多了 `ctx`，便于把 `*Server` 传进回调。
- `watchFile` 的 loader 签名是 `PathLoaderFn(allocator, io, path)`（不再靠闭包捕获路径）。
- 旧名 `jsonFileLoader` **已删除**。

运维：改 `config.runtime.json` → mtime → listener → `applyRuntimeConfigKey`；**换端口/库/集群密钥仍滚动重启**。

TOML：自写 `PathLoaderFn`，或 `ConfigManager`+`TomlLoader` 后在 listener 里 `ext.set`。

### 4.2 HTTP 有条件热更键

| 扁平键 | 效果 |
|--------|------|
| `http.max_connections` | 后续 accept 背压 |
| `http.max_body_size` | 后续请求体上限 |
| `http.header_timeout_ms` / `idle_timeout_ms` / `body_timeout_ms` | 后续连接阶段 |
| `http.response_write_timeout_ms` / `request_timeout_ms` / `ws_write_timeout_ms` / `socket_buffer_bytes` | 同左 |
| `http.port` | **不应用**（必须重启） |

启动期仍用 `settings.applyHttp(&server, .{ .default_max_connections = 4096 })`
（或 `zmodu.app_settings.applyHttpToServer`）。

### 4.3 键 → 热更档速查（运维清单）

| 键 / 段 | 档 | 备注 |
|---------|----|------|
| `feature.*`、业务阈值、功能开关（应用 listener 自管） | **可热更** | `ExternalizedConfig` 回调写原子/快照 |
| `CACHE_PREFIX` | **可热更** | `overlayFlat` → `settings.cache.prefix`；须应用侧读最新值 |
| `http.max_connections` / `max_body_size` / `*_timeout_ms` / `socket_buffer_bytes` | **有条件热更** | `applyRuntimeConfigKey` / `externalizedConfigListener`；已建连可能仍用旧超时 |
| `HTTP_PORT` / `http.port` | **必须重启** | listener 忽略 |
| `DB_*` / DSN / `DB_SQLITE` / 驱动 | **必须重启** | |
| `ZENT_POOL_*` / ConnPool `connect` | **必须重启** | 上游已定 |
| `REDIS_*` | **必须重启** | 池/连接在启动期打开 |
| `JWT_SECRET`（未接 `JwksKeyRing`） | **必须重启** | 轮换走 `setKeyring` + kid |
| `CLUSTER_*` / `CLUSTER_PEER_KEYS_FILE` / `OWN_KEY` | **必须重启** | 启动后 `setOutboundConfig` → `AlreadyStarted` |
| `AI_*` / `OTLP_*` | **必须重启** | 无 `setEndpoint`；重建 client/exporter |
| sidecar `BUS_KEY` / `KEY_N*` | **必须重启** | 非 AppSettings 标准键；见 §1.4 |

样例 JSON：[`examples/_shared/config.runtime.example.json`](../../examples/_shared/config.runtime.example.json)。  
最小可运行接线：[`examples/shopdemo`](../../examples/shopdemo/)（`CONFIG_RUNTIME=…` 或 cwd 下 `config.runtime.json`）；旗舰 [`tenant-mgmt`](../../examples/tenant-mgmt/) 同形 watch。

### 4.4 Admin / 推送改配置（HTTP 入口）

框架不内置「配置中心」服务；给一条**应用可挂**的推送助手：

```zig
// Body = nested or flat JSON（与 config.runtime.json 同形）
const n = try zmodu.AppSettings.applyJsonBodyToHttp(&server, ctx.allocator, ctx.body orelse "");
try ctx.jsonStruct(200, .{ .applied = n });
```

| 做法 | 何时用 |
|------|--------|
| `ExternalizedConfig.watchFile` | 运维改文件 / 配置面挂载卷 |
| `applyJsonBodyToHttp` | 控制面 / admin API 推送（须鉴权） |
| `applyJsonFileToHttp` | 启动期一次加载，不 watch |

**鉴权**：生产挂 catalog 路由 `auth = .jwt` + `permission`（或 mTLS 边车）。  
演示：`shopdemo` 在设了 `CONFIG_ADMIN_TOKEN` 时开放 `POST /admin/runtime-config`（头 `x-config-token`）——**勿**把该 token 空着公开到公网。

## 5. 可选：TOML / JSON 文件

键语义与上表一致。骨架：[`examples/_shared/config.example.toml`](../../examples/_shared/config.example.toml)。

```zig
var cm = zmodu.ConfigManager.init(allocator);
defer cm.deinit();
try zmodu.TomlLoader.loadFile("config.toml", &cm);
// cm.getString("cluster.node_id") / database.* / zent_pool.* …
```

敏感项仍建议环境变量或 SecretsManager 覆盖文件。

## 6. Scaffold / 示例

- `zmodu scaffold`：生成 `.env.example` + 薄 `src/env_settings.zig`（re-export）+ `main` 用 **`zmodu.AppSettings.load`**（`settings.toSqlx()` / `settings.applyHttp` / `settings.jwt`）。
- sqlx 示例：`shopdemo`、`tenant-mgmt`、`tenant-shop`、`zmsaas` 均 `zmodu.AppSettings.load`。
- **热更 demo**：`shopdemo` 接 `ExternalizedConfig` + `jsonFlatFileLoader`（见 §4）；样例文件在 `_shared`。
- **Redis / Cache**：`tenant-mgmt` / `zmsaas` 的 `.env.example` 已预留 `REDIS_*` / `CACHE_PREFIX`；旗舰路径当前**未**打开 Redis——约定键可用，接线见 §3 与 README 说明。
- zent 示例：`zent-modulith` 同入口；`:memory:` → `StoreEnv`；**文件库** → `PooledEnv` + `ZENT_POOL_*`（`settings.zent_pool`）。
- metaverse-creative：`DB_DRIVER` / `DB_SQLITE` / `DB_*` 优先，保留 `ZENT_DRIVER` / `PG*` / `SQLITE_PATH` 别名。

扩展：标准段在 `AppSettings`；私有键用 `env.get` 或嵌套 `struct { base: AppSettings, … }`（可写在 scaffold 的 `env_settings.zig`）。

## 7. 已落地（1.0 扩面）与仍可做

**已落地**：`Ai` / `Otlp` 段；`Cluster.toBootstrapView` + `zmodu.bootstrapConfigFromApp`；
`CLUSTER_PEER_KEYS_FILE` + `loadPeerKeysFile`；Redis URL 解析 username/password/db + `toRedis`；
`OTLP_HEADERS` / `parseOtlpHeadersCsv` → `OtlpExporter.initWith`；
`zmodu.env_bind`（`${VAR}` / `.env` / `APP_PROFILE` / `bindFromMap`）；
`Preflight.dbCheck` 认 `ping` + `dbCheckFn`；`zmodu_zent.optionsFromZentPool`。

**仍可做（1.0 内）**：完整配置中心（多租户策略下发、审计日志、UI）——非框架核心；§4.4 已给推送助手。

**已落地（反射 / 一键应用 / admin 推送）**：`env_bind.bindFromFlat`；
`applyJsonFileToHttp` / `applyJsonBodyToHttp` / `applyFlatMapToHttp`；`freeFlatStringMap`；
§4.4 + shopdemo `CONFIG_ADMIN_TOKEN` 演示。

**已落地（adapter）**：`zmodu_zent.openPooledSqlite` / `openPooledSqliteFromSettings`
（文件库 + `ZENT_POOL_*` → `PooledEnv`；`:memory:` → `MemorySqliteNeedsStoreEnv`，改用
`StoreEnv`）。完整 `ConnPool.init` + idle/lifetime/wait 仍用 `optionsFromZentPool` 自建池。

仍属运行时边界、与版本号无关：zent `ConnPool` 尺寸/`connect` **须重启**（上游已定）。
