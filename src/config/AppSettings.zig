//! Application env bind-to-struct — see `docs/guide/APP_CONFIG.md`.
//! Exported as `zmodu.AppSettings` / `zmodu.app_settings` (1.0 自用优先：根 pub).
//! Neutral structs (no sqlx/zent import) — convert at the call site.
//! Extend with `struct { base: AppSettings, … }` or `env.get("MY_*")` for private keys.

const std = @import("std");

pub const EnvMap = std.process.Environ.Map;

pub fn get(env: *const EnvMap, key: []const u8, default_value: []const u8) []const u8 {
    return env.get(key) orelse default_value;
}

/// First non-empty value among `keys`, else `default_value`.
pub fn first(env: *const EnvMap, keys: []const []const u8, default_value: []const u8) []const u8 {
    for (keys) |k| {
        if (env.get(k)) |v| {
            if (v.len > 0) return v;
        }
    }
    return default_value;
}

pub fn parseU16(env: *const EnvMap, key: []const u8, default_value: u16) u16 {
    const raw = env.get(key) orelse return default_value;
    return std.fmt.parseInt(u16, raw, 10) catch default_value;
}

pub fn parseU32(env: *const EnvMap, key: []const u8, default_value: u32) u32 {
    const raw = env.get(key) orelse return default_value;
    return std.fmt.parseInt(u32, raw, 10) catch default_value;
}

pub fn parseU64(env: *const EnvMap, key: []const u8, default_value: u64) u64 {
    const raw = env.get(key) orelse return default_value;
    return std.fmt.parseInt(u64, raw, 10) catch default_value;
}

pub fn parseUsize(env: *const EnvMap, key: []const u8, default_value: usize) usize {
    const raw = env.get(key) orelse return default_value;
    return std.fmt.parseInt(usize, raw, 10) catch default_value;
}

pub fn parseBool(env: *const EnvMap, key: []const u8, default_value: bool) bool {
    const raw = env.get(key) orelse return default_value;
    if (std.mem.eql(u8, raw, "1") or std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "yes") or std.mem.eql(u8, raw, "on"))
        return true;
    if (std.mem.eql(u8, raw, "0") or std.mem.eql(u8, raw, "false") or std.mem.eql(u8, raw, "no") or std.mem.eql(u8, raw, "off"))
        return false;
    return default_value;
}

/// Parse `f64` from env; out of range or garbage → `default_value`.
pub fn parseF64(env: *const EnvMap, key: []const u8, default_value: f64) f64 {
    const raw = env.get(key) orelse return default_value;
    const v = std.fmt.parseFloat(f64, raw) catch return default_value;
    if (std.math.isNan(v) or std.math.isInf(v)) return default_value;
    return v;
}

/// Clamp to `[0, 1]` for sampling ratios.
pub fn clampUnitInterval(v: f64) f64 {
    if (v <= 0.0) return 0.0;
    if (v >= 1.0) return 1.0;
    return v;
}

/// Decode 64 hex chars into 32 bytes (cluster secrets / A-1 keys). Empty → null.
pub fn parseHex32Optional(hex: []const u8) error{InvalidHex}!?[32]u8 {
    if (hex.len == 0) return null;
    if (hex.len != 64) return error.InvalidHex;
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch return error.InvalidHex;
    return out;
}

pub const DriverKind = enum { sqlite, mysql, postgres };

pub fn parseDriverKind(s: []const u8) DriverKind {
    if (std.mem.eql(u8, s, "postgres") or std.mem.eql(u8, s, "postgresql")) return .postgres;
    if (std.mem.eql(u8, s, "sqlite")) return .sqlite;
    return .mysql;
}

pub fn isMemorySqlite(path: []const u8) bool {
    return std.mem.eql(u8, path, ":memory:");
}

pub const PoolSize = struct {
    open: u32,
    idle: u32,
};

/// SQLite `:memory:` must stay single-conn; file/network use `db.max_*`.
pub fn effectivePool(db: Database) PoolSize {
    if (parseDriverKind(db.driver) == .sqlite and isMemorySqlite(db.sqlite_path)) {
        return .{ .open = 1, .idle = 1 };
    }
    return .{ .open = db.max_open, .idle = db.max_idle };
}

pub const Database = struct {
    /// Raw driver string: `sqlite` | `mysql` | `postgres` | `postgresql`.
    driver: []const u8,
    host: []const u8,
    port: u16,
    user: []const u8,
    password: []const u8,
    name: []const u8,
    sqlite_path: []const u8,
    /// Non-empty overrides host/port/user/password/database for postgres (libpq).
    postgres_conninfo: []const u8,
    max_open: u32,
    max_idle: u32,
    max_wait_ms: u32,
    max_lifetime_secs: u32,
    max_idle_time_secs: u32,
    query_timeout_ms: u32,

    pub fn kind(self: Database) DriverKind {
        return parseDriverKind(self.driver);
    }
};

/// Field bag mirroring `zmodu.data.sqlx.Config` names (no zmodu import).
pub const SqlxFields = struct {
    kind: DriverKind,
    host: []const u8,
    port: u16,
    database: []const u8,
    username: []const u8,
    password: []const u8,
    sqlite_path: []const u8,
    postgres_conninfo: []const u8,
    max_open_conns: u32,
    max_idle_conns: u32,
    max_wait_ms: u32,
    max_lifetime_secs: u32,
    max_idle_time_secs: u32,
    query_timeout_ms: u32,
};

pub fn toSqlxFields(db: Database) SqlxFields {
    const pool = effectivePool(db);
    return .{
        .kind = db.kind(),
        .host = db.host,
        .port = db.port,
        .database = db.name,
        .username = db.user,
        .password = db.password,
        .sqlite_path = db.sqlite_path,
        .postgres_conninfo = db.postgres_conninfo,
        .max_open_conns = pool.open,
        .max_idle_conns = pool.idle,
        .max_wait_ms = db.max_wait_ms,
        .max_lifetime_secs = db.max_lifetime_secs,
        .max_idle_time_secs = db.max_idle_time_secs,
        .query_timeout_ms = db.query_timeout_ms,
    };
}

/// Load DB settings. `legacy_sqlite_keys` are checked after `DB_SQLITE`.
pub fn loadDatabase(env: *const EnvMap, legacy_sqlite_keys: []const []const u8) Database {
    const driver = get(env, "DB_DRIVER", "sqlite");
    const default_port: u16 = if (parseDriverKind(driver) == .postgres) 5432 else 3306;
    const name = get(env, "DB_NAME", "app");

    var sqlite_keys_buf: [8][]const u8 = undefined;
    var n: usize = 0;
    sqlite_keys_buf[n] = "DB_SQLITE";
    n += 1;
    for (legacy_sqlite_keys) |k| {
        if (n >= sqlite_keys_buf.len) break;
        sqlite_keys_buf[n] = k;
        n += 1;
    }
    const sqlite_default = if (parseDriverKind(driver) == .sqlite) name else ":memory:";
    const sqlite_path = first(env, sqlite_keys_buf[0..n], sqlite_default);

    return .{
        .driver = driver,
        .host = get(env, "DB_HOST", "127.0.0.1"),
        .port = parseU16(env, "DB_PORT", default_port),
        .user = get(env, "DB_USER", "root"),
        .password = get(env, "DB_PASS", ""),
        .name = name,
        .sqlite_path = sqlite_path,
        .postgres_conninfo = first(env, &.{ "DB_POSTGRES_CONNINFO", "DATABASE_URL" }, ""),
        .max_open = parseU32(env, "DB_MAX_OPEN", 10),
        .max_idle = parseU32(env, "DB_MAX_IDLE", 5),
        .max_wait_ms = parseU32(env, "DB_MAX_WAIT_MS", 5000),
        .max_lifetime_secs = parseU32(env, "DB_MAX_LIFETIME_SECS", 3600),
        .max_idle_time_secs = parseU32(env, "DB_MAX_IDLE_SECS", 300),
        .query_timeout_ms = parseU32(env, "DB_QUERY_TIMEOUT_MS", 30000),
    };
}

/// zent `ConnPool(D).Options` shape (no zent import). Prefer `ZENT_POOL_*`;
/// `ZENT_POOL_MAX` falls back to `DB_MAX_OPEN`. Preset `production` matches
/// zent ≥0.98 `Options.productionRecommended()` then overlays explicit env.
/// At the call site (zent ≥0.99.1): `productionRecommended().with(.{ .max_connections = p.max_connections, … })`.
pub const ZentPool = struct {
    min_connections: usize,
    max_connections: usize,
    max_wait_ms: u32,
    max_idle_secs: u32,
    max_lifetime_secs: u32,
    /// `null` = leave zent default (`Options.query_timeout_ms = null`).
    query_timeout_ms: ?u32,
    health_check_on_borrow: bool,
    /// Minimum age (ms) between borrow health-check pings per connection
    /// (zent ≥1.1 `Options.health_check_interval_ms`). `0` pings every borrow;
    /// `ZENT_POOL_PRESET=production` matches zent's 5000 ms recommendation.
    health_check_interval_ms: u64,
    /// Zent ≥1.2 `ConnPool.Options.preserve_prepared_on_reset` (PostgreSQL only).
    /// Default false (evict cached statements on release reset); opt in only when
    /// borrowers never change search_path/role or use TEMP objects / DDL.
    preserve_prepared_on_reset: bool,
    /// True when `ZENT_POOL_PRESET=production` (or alias `prod`).
    production_preset: bool,
};

pub fn loadZentPool(env: *const EnvMap) ZentPool {
    const preset = get(env, "ZENT_POOL_PRESET", "default");
    const production = std.mem.eql(u8, preset, "production") or std.mem.eql(u8, preset, "prod");

    const def_min: usize = if (production) 4 else 1;
    const def_max: usize = if (production) 16 else 8;
    const def_wait: u32 = if (production) 2_000 else 0;
    const def_idle: u32 = 300;
    const def_life: u32 = 3_600;
    const def_health_interval: u64 = if (production) 5_000 else 0;

    const max_from_db = parseUsize(env, "DB_MAX_OPEN", def_max);
    const max_connections = if (env.get("ZENT_POOL_MAX")) |_|
        parseUsize(env, "ZENT_POOL_MAX", def_max)
    else
        max_from_db;

    var min_connections = parseUsize(env, "ZENT_POOL_MIN", def_min);
    if (min_connections == 0) min_connections = 1;
    if (min_connections > max_connections) min_connections = max_connections;

    const q_raw = env.get("ZENT_POOL_QUERY_TIMEOUT_MS") orelse "";
    const query_timeout_ms: ?u32 = if (q_raw.len == 0)
        null
    else
        std.fmt.parseInt(u32, q_raw, 10) catch null;

    // Canonical: ZENT_POOL_HEALTH_CHECK_ON_BORROW (zent BEST_PRACTICES); short alias kept.
    const health = if (env.get("ZENT_POOL_HEALTH_CHECK_ON_BORROW") != null)
        parseBool(env, "ZENT_POOL_HEALTH_CHECK_ON_BORROW", true)
    else
        parseBool(env, "ZENT_POOL_HEALTH_CHECK", true);

    return .{
        .min_connections = min_connections,
        .max_connections = max_connections,
        .max_wait_ms = parseU32(env, "ZENT_POOL_MAX_WAIT_MS", def_wait),
        .max_idle_secs = parseU32(env, "ZENT_POOL_MAX_IDLE_SECS", def_idle),
        .max_lifetime_secs = parseU32(env, "ZENT_POOL_MAX_LIFETIME_SECS", def_life),
        .query_timeout_ms = query_timeout_ms,
        .health_check_on_borrow = health,
        .health_check_interval_ms = parseU64(env, "ZENT_POOL_HEALTH_CHECK_INTERVAL_MS", def_health_interval),
        .preserve_prepared_on_reset = parseBool(env, "ZENT_POOL_PRESERVE_PREPARED_ON_RESET", false),
        .production_preset = production,
    };
}

/// Read-replica DSN for `ReadWritePool` (zent ≥0.99). Prefer URI `DB_REPLICA_URL`;
/// integ / libpq style `PG_REPLICA_DSN` is an accepted alias. Empty = no replica.
pub fn loadReplicaDsn(env: *const EnvMap) []const u8 {
    return first(env, &.{ "DB_REPLICA_URL", "PG_REPLICA_DSN" }, "");
}

pub const Redis = struct {
    host: []const u8,
    port: u16,
    /// Redis 6+ ACL user; empty = omit `AUTH` username (requirepass-only).
    username: []const u8,
    password: []const u8,
    db: u32,
    url: []const u8,
    pool_size: u32,
    read_timeout_ms: u32,
    write_timeout_ms: u32,
    connect_timeout_ms: u32,
    /// From `rediss://` or `REDIS_TLS=1`. Client fail-closes with `RedisTlsNotSupported`.
    use_tls: bool,

    /// Field bag mirroring `zmodu.data.redis.RedisConfig` (no redis import).
    /// Empty `username`/`password` → pass `null` at the call site.
    pub fn toRedisFields(self: Redis) RedisFields {
        return .{
            .host = self.host,
            .port = self.port,
            .username = self.username,
            .password = self.password,
            .db = self.db,
            .pool_size = self.pool_size,
            .read_timeout_ms = self.read_timeout_ms,
            .write_timeout_ms = self.write_timeout_ms,
            .connect_timeout_ms = self.connect_timeout_ms,
            .use_tls = self.use_tls,
        };
    }
};

/// Neutral Redis client fields — wire into `RedisConfig` at the call site.
pub const RedisFields = struct {
    host: []const u8,
    port: u16,
    username: []const u8,
    password: []const u8,
    db: u32,
    pool_size: u32,
    read_timeout_ms: u32,
    write_timeout_ms: u32,
    connect_timeout_ms: u32,
    use_tls: bool,
};

/// Parse `redis://[user:]password@host:port/db` (also `rediss://` → `use_tls`).
/// Returns slices into `url` (or empty). IPv6 bracket hosts are not supported — use split keys.
pub const ParsedRedisUrl = struct {
    host: []const u8 = "",
    port: u16 = 6379,
    username: []const u8 = "",
    password: []const u8 = "",
    db: u32 = 0,
    use_tls: bool = false,
};

pub fn parseRedisUrl(url: []const u8) ParsedRedisUrl {
    var out: ParsedRedisUrl = .{};
    if (url.len == 0) return out;
    if (std.mem.startsWith(u8, url, "rediss://")) out.use_tls = true;
    var rest = url;
    if (std.mem.indexOf(u8, rest, "://")) |i| rest = rest[i + 3 ..];
    if (std.mem.indexOfScalar(u8, rest, '@')) |at| {
        const userinfo = rest[0..at];
        rest = rest[at + 1 ..];
        if (std.mem.lastIndexOfScalar(u8, userinfo, ':')) |colon| {
            const user = userinfo[0..colon];
            const pass = userinfo[colon + 1 ..];
            if (user.len > 0) out.username = user;
            if (pass.len > 0) out.password = pass;
        } else if (userinfo.len > 0) {
            // `redis://password@host` — whole userinfo is the password.
            out.password = userinfo;
        }
    }
    var hostport = rest;
    if (std.mem.indexOfScalar(u8, hostport, '/')) |slash| {
        const path = hostport[slash + 1 ..];
        hostport = hostport[0..slash];
        if (path.len > 0) {
            var db_end = path.len;
            if (std.mem.indexOfScalar(u8, path, '?')) |q| db_end = q;
            out.db = std.fmt.parseInt(u32, path[0..db_end], 10) catch 0;
        }
    }
    if (std.mem.lastIndexOfScalar(u8, hostport, ':')) |colon| {
        out.host = hostport[0..colon];
        out.port = std.fmt.parseInt(u16, hostport[colon + 1 ..], 10) catch 6379;
    } else if (hostport.len > 0) {
        out.host = hostport;
    }
    return out;
}

/// Split keys win when set; otherwise `REDIS_URL` fills host/port/username/password/db.
pub fn loadRedis(env: *const EnvMap) Redis {
    const url = get(env, "REDIS_URL", "");
    const parsed = parseRedisUrl(url);
    const host_env = env.get("REDIS_HOST");
    const port_env = env.get("REDIS_PORT");
    const user_env = env.get("REDIS_USERNAME");
    const pass_env = env.get("REDIS_PASSWORD");
    const db_env = env.get("REDIS_DB");
    return .{
        .host = if (host_env) |h| (if (h.len > 0) h else parsed.host) else (if (parsed.host.len > 0) parsed.host else "127.0.0.1"),
        .port = if (port_env) |p|
            (if (p.len > 0) std.fmt.parseInt(u16, p, 10) catch 6379 else parsed.port)
        else
            parsed.port,
        .username = if (user_env) |u| (if (u.len > 0) u else parsed.username) else parsed.username,
        .password = if (pass_env) |pw| (if (pw.len > 0) pw else parsed.password) else parsed.password,
        .db = if (db_env) |d|
            (if (d.len > 0) std.fmt.parseInt(u32, d, 10) catch parsed.db else parsed.db)
        else
            parsed.db,
        .url = url,
        .pool_size = parseU32(env, "REDIS_POOL_SIZE", 100),
        .read_timeout_ms = parseU32(env, "REDIS_READ_TIMEOUT_MS", 3000),
        .write_timeout_ms = parseU32(env, "REDIS_WRITE_TIMEOUT_MS", 3000),
        .connect_timeout_ms = parseU32(env, "REDIS_CONNECT_TIMEOUT_MS", 0),
        .use_tls = parseBool(env, "REDIS_TLS", false) or parsed.use_tls,
    };
}

pub const Cache = struct {
    prefix: []const u8,

    pub fn key(self: Cache, buf: []u8, logical: []const u8) error{NoSpaceLeft}![]u8 {
        if (self.prefix.len + logical.len > buf.len) return error.NoSpaceLeft;
        @memcpy(buf[0..self.prefix.len], self.prefix);
        @memcpy(buf[self.prefix.len..][0..logical.len], logical);
        return buf[0 .. self.prefix.len + logical.len];
    }
};

pub fn loadCache(env: *const EnvMap) Cache {
    return .{ .prefix = get(env, "CACHE_PREFIX", "") };
}

pub const HttpIoMode = enum { threaded, reactor };

/// Aligns with `Server.fromEnv` + `Server.Config.request_timeout_ms`.
pub const Http = struct {
    port: u16,
    max_body_size: usize,
    max_connections: usize,
    header_timeout_ms: u32,
    idle_timeout_ms: u32,
    body_timeout_ms: u32,
    response_write_timeout_ms: u32,
    request_timeout_ms: u32,
    ws_write_timeout_ms: u32,
    socket_buffer_bytes: u32,
    io_mode: HttpIoMode = .threaded,
    reactor_shards: usize = 0,
    reactor_worker_threads: usize = 0,
    reactor_worker_queue_cap: usize = 0,
};

/// `HTTP_PORT`, then any `legacy_port_keys`, then `default_port`. Other keys match `Server.fromEnv`.
pub fn loadHttp(env: *const EnvMap, default_port: u16, legacy_port_keys: []const []const u8) Http {
    var port = default_port;
    if (env.get("HTTP_PORT")) |p| {
        if (p.len > 0) port = std.fmt.parseInt(u16, p, 10) catch default_port;
    } else {
        for (legacy_port_keys) |k| {
            if (env.get(k)) |p| {
                if (p.len > 0) {
                    port = std.fmt.parseInt(u16, p, 10) catch default_port;
                    break;
                }
            }
        }
    }
    const io_mode: HttpIoMode = if (env.get("HTTP_IO_MODE")) |m|
        if (std.ascii.eqlIgnoreCase(m, "reactor")) .reactor else .threaded
    else
        .threaded;
    return .{
        .port = port,
        .max_body_size = parseUsize(env, "HTTP_MAX_BODY", 8 * 1024 * 1024),
        .max_connections = parseUsize(env, "HTTP_MAX_CONNECTIONS", 0),
        .header_timeout_ms = parseU32(env, "HTTP_HEADER_TIMEOUT_MS", 10_000),
        .idle_timeout_ms = parseU32(env, "HTTP_IDLE_TIMEOUT_MS", 0),
        .body_timeout_ms = parseU32(env, "HTTP_BODY_TIMEOUT_MS", 30_000),
        .response_write_timeout_ms = parseU32(env, "HTTP_RESPONSE_WRITE_TIMEOUT_MS", 30_000),
        .request_timeout_ms = parseU32(env, "HTTP_REQUEST_TIMEOUT_MS", 30_000),
        .ws_write_timeout_ms = parseU32(env, "WS_WRITE_TIMEOUT_MS", 0),
        .socket_buffer_bytes = parseU32(env, "HTTP_SOCKET_BUFFER_BYTES", 2048),
        .io_mode = io_mode,
        .reactor_shards = parseUsize(env, "HTTP_REACTOR_SHARDS", 0),
        .reactor_worker_threads = parseUsize(env, "HTTP_REACTOR_WORKERS", 0),
        .reactor_worker_queue_cap = parseUsize(env, "HTTP_REACTOR_WORKER_QUEUE_CAP", 0),
    };
}

/// Options for `applyHttpToServer` (duck-typed `*Server` / any struct with the same fields).
pub const ApplyHttpOpts = struct {
    /// When env leaves `max_connections == 0` (unlimited), substitute this (0 = keep unlimited).
    default_max_connections: usize = 0,
};

/// Copy `Http` onto a server (startup). For live updates use `Server.applyRuntimeConfigKey`.
pub fn applyHttpToServer(server: anytype, http: Http, opts: ApplyHttpOpts) void {
    server.max_body_size = http.max_body_size;
    server.request_timeout_ms = http.request_timeout_ms;
    server.max_connections = if (http.max_connections == 0 and opts.default_max_connections != 0)
        opts.default_max_connections
    else
        http.max_connections;
    server.header_timeout_ms = http.header_timeout_ms;
    server.idle_timeout_ms = http.idle_timeout_ms;
    server.body_timeout_ms = http.body_timeout_ms;
    server.response_write_timeout_ms = http.response_write_timeout_ms;
    server.ws_write_timeout_ms = http.ws_write_timeout_ms;
    server.socket_buffer_bytes = http.socket_buffer_bytes;
    const ServerT = @TypeOf(server.*);
    if (@hasField(ServerT, "io_mode")) {
        server.io_mode = switch (http.io_mode) {
            .threaded => .threaded,
            .reactor => .reactor,
        };
    }
    if (@hasField(ServerT, "reactor_shards")) server.reactor_shards = http.reactor_shards;
    if (@hasField(ServerT, "reactor_worker_threads")) server.reactor_worker_threads = http.reactor_worker_threads;
    if (@hasField(ServerT, "reactor_worker_queue_cap")) server.reactor_worker_queue_cap = http.reactor_worker_queue_cap;
}

pub const Jwt = struct {
    secret: []const u8,
};

pub fn loadJwt(env: *const EnvMap, default_secret: []const u8) Jwt {
    return .{ .secret = get(env, "JWT_SECRET", default_secret) };
}

/// OpenAI-compatible chat endpoint surface (`AiProvider.init`).
/// Canonical: `AI_BASE_URL` / `AI_API_KEY` / `AI_MODEL`.
/// Aliases: `LLM_ENDPOINT` / `LLM_API_KEY` / `LLM_MODEL` (llm-policies examples).
pub const Ai = struct {
    base_url: []const u8,
    api_key: []const u8,
    model: []const u8,

    pub fn configured(self: Ai) bool {
        return self.base_url.len > 0;
    }
};

pub fn loadAi(env: *const EnvMap) Ai {
    return .{
        .base_url = first(env, &.{ "AI_BASE_URL", "LLM_ENDPOINT" }, ""),
        .api_key = first(env, &.{ "AI_API_KEY", "LLM_API_KEY" }, ""),
        .model = first(env, &.{ "AI_MODEL", "LLM_MODEL" }, "gpt-4o-mini"),
    };
}

/// OTLP/HTTP JSON exporter surface (`OtlpExporter.init` / `initWith`).
pub const Otlp = struct {
    endpoint: []const u8,
    service_name: []const u8,
    /// Raw `key=value,key2=value2` (OTEL `OTEL_EXPORTER_OTLP_HEADERS` shape).
    /// Empty = no extra headers. Parse with `parseOtlpHeadersCsv` into a buffer.
    headers_csv: []const u8,
    /// Root-span sample probability `[0, 1]` → `DistributedTracer.sample_probability`.
    /// From `OTLP_SAMPLE_RATIO` or `OTEL_TRACES_SAMPLER_ARG` (default `1.0`).
    sample_ratio: f64,
    /// Resource `deployment.environment` (empty = omit). Keys:
    /// `OTLP_DEPLOYMENT_ENV` / `DEPLOYMENT_ENVIRONMENT` / `OTEL_DEPLOYMENT_ENVIRONMENT`.
    deployment_environment: []const u8,
    /// Resource `service.version` (empty = omit). Keys:
    /// `OTLP_SERVICE_VERSION` / `OTEL_SERVICE_VERSION`.
    service_version: []const u8,

    pub fn configured(self: Otlp) bool {
        return self.endpoint.len > 0;
    }
};

pub fn loadOtlp(env: *const EnvMap) Otlp {
    const raw_ratio = blk: {
        if (env.get("OTLP_SAMPLE_RATIO")) |v| {
            if (v.len > 0) break :blk parseF64(env, "OTLP_SAMPLE_RATIO", 1.0);
        }
        if (env.get("OTEL_TRACES_SAMPLER_ARG")) |v| {
            if (v.len > 0) break :blk parseF64(env, "OTEL_TRACES_SAMPLER_ARG", 1.0);
        }
        break :blk 1.0;
    };
    return .{
        .endpoint = get(env, "OTLP_ENDPOINT", ""),
        .service_name = get(env, "OTLP_SERVICE_NAME", "zmodu"),
        .headers_csv = first(env, &.{ "OTLP_HEADERS", "OTEL_EXPORTER_OTLP_HEADERS" }, ""),
        .sample_ratio = clampUnitInterval(raw_ratio),
        .deployment_environment = first(env, &.{
            "OTLP_DEPLOYMENT_ENV",
            "DEPLOYMENT_ENVIRONMENT",
            "OTEL_DEPLOYMENT_ENVIRONMENT",
        }, ""),
        .service_version = first(env, &.{ "OTLP_SERVICE_VERSION", "OTEL_SERVICE_VERSION" }, ""),
    };
}

/// One OTLP request header after `parseOtlpHeadersCsv` (slices alias the csv).
pub const OtlpHeader = struct {
    name: []const u8,
    value: []const u8,
};

/// Parse `key=value,key2=value2` into `out` (max `out.len` pairs). Skips empty
/// segments and pairs without `=`. Returns the filled prefix. Values keep
/// literal text (no percent-decode) — put the decoded Bearer token in env.
pub fn parseOtlpHeadersCsv(csv: []const u8, out: []OtlpHeader) []OtlpHeader {
    if (csv.len == 0 or out.len == 0) return out[0..0];
    var n: usize = 0;
    var rest = csv;
    while (rest.len > 0 and n < out.len) {
        const comma = std.mem.indexOfScalar(u8, rest, ',');
        const segment = if (comma) |c| rest[0..c] else rest;
        rest = if (comma) |c| rest[c + 1 ..] else "";
        const trimmed = std.mem.trim(u8, segment, " \t");
        if (trimmed.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        const name = std.mem.trim(u8, trimmed[0..eq], " \t");
        const value = std.mem.trim(u8, trimmed[eq + 1 ..], " \t");
        if (name.len == 0) continue;
        out[n] = .{ .name = name, .value = value };
        n += 1;
    }
    return out[0..n];
}

pub const OutboundOverflow = enum { drop_oldest, drop_newest, disconnect };

pub fn parseOutboundOverflow(s: []const u8) OutboundOverflow {
    if (std.mem.eql(u8, s, "drop_newest")) return .drop_newest;
    if (std.mem.eql(u8, s, "disconnect")) return .disconnect;
    return .drop_oldest;
}

/// Mirrors `zmodu.DeliveryMode` for env bind (#16). Default at-most-once.
pub const OutboundDelivery = enum { at_most_once, at_least_once };

pub fn parseOutboundDelivery(s: []const u8) OutboundDelivery {
    if (std.mem.eql(u8, s, "at_least_once") or std.mem.eql(u8, s, "at-least-once")) {
        return .at_least_once;
    }
    return .at_most_once;
}

/// Neutral view of `ClusterBootstrap.BootstrapConfig` + bus outbox knobs.
/// Secrets stay hex strings — call `toBootstrapView` / `parseHex32Optional` before `start()`.
/// `peers_csv` is comma-separated `id@host:port` (same grammar as Bootstrap).
/// A-1 peer table: path in `peer_keys_file` (`CLUSTER_PEER_KEYS_FILE`), not a single env blob.
pub const Cluster = struct {
    node_id: []const u8,
    port: u16,
    peers_csv: []const u8,
    raft_cluster_size: usize,
    secret_hex: []const u8,
    own_key_hex: []const u8,
    /// Path to peer-keys file (`id=<64 hex>` per line). Empty = none.
    peer_keys_file: []const u8,
    allow_shared_cluster_secret: bool,
    allow_unauthenticated_cluster: bool,
    /// When false, multi-node non-loopback start → `PlaintextClusterForbidden`
    /// (#12). Default true (VPC plaintext OK). Pair with sidecar mTLS in prod.
    allow_plaintext_cluster: bool,
    snapshot_threshold_entries: usize,
    outbound_queue_capacity: u32,
    outbound_drain_batch: u32,
    outbound_overflow: OutboundOverflow,
    outbound_delivery: OutboundDelivery,
    outbound_ack_timeout_ms: u32,
    outbound_max_inflight: u32,
    outbound_max_retries: u32,
    /// Empty = memory-only (#16 Phase 1). Non-empty = durable inflight journal path.
    outbound_durable_inflight_path: []const u8,
    rediscover_every_ms: u32,
    srv_domain: []const u8,
    auto_mesh_bus: bool,
    bus_connect_timeout_ms: u32,

    pub fn enabled(self: Cluster) bool {
        return self.node_id.len > 0;
    }

    /// Decode hex secrets into a view for `ClusterBootstrap.bootstrapConfigFromApp`.
    pub fn toBootstrapView(self: Cluster) error{InvalidHex}!ClusterBootstrapView {
        return .{
            .node_id = self.node_id,
            .port = self.port,
            .raft_cluster_size = self.raft_cluster_size,
            .cluster_secret = try parseHex32Optional(self.secret_hex),
            .own_key = try parseHex32Optional(self.own_key_hex),
            .allow_shared_cluster_secret = self.allow_shared_cluster_secret,
            .allow_unauthenticated_cluster = self.allow_unauthenticated_cluster,
            .allow_plaintext_cluster = self.allow_plaintext_cluster,
            .snapshot_threshold_entries = self.snapshot_threshold_entries,
            .outbound_queue_capacity = self.outbound_queue_capacity,
            .outbound_drain_batch = self.outbound_drain_batch,
            .outbound_overflow = self.outbound_overflow,
            .outbound_delivery = self.outbound_delivery,
            .outbound_ack_timeout_ms = self.outbound_ack_timeout_ms,
            .outbound_max_inflight = self.outbound_max_inflight,
            .outbound_max_retries = self.outbound_max_retries,
            .outbound_durable_inflight_path = self.outbound_durable_inflight_path,
            .rediscover_every_ms = self.rediscover_every_ms,
            .srv_domain = self.srv_domain,
            .auto_mesh_bus = self.auto_mesh_bus,
            .bus_connect_timeout_ms = self.bus_connect_timeout_ms,
        };
    }
};

/// Decoded cluster settings ready for `ClusterBootstrap.bootstrapConfigFromApp`
/// (still needs `peers` slice + optional `peer_keys`).
pub const ClusterBootstrapView = struct {
    node_id: []const u8,
    port: u16,
    raft_cluster_size: usize,
    cluster_secret: ?[32]u8,
    own_key: ?[32]u8,
    allow_shared_cluster_secret: bool,
    allow_unauthenticated_cluster: bool,
    allow_plaintext_cluster: bool,
    snapshot_threshold_entries: usize,
    outbound_queue_capacity: u32,
    outbound_drain_batch: u32,
    outbound_overflow: OutboundOverflow,
    outbound_delivery: OutboundDelivery,
    outbound_ack_timeout_ms: u32,
    outbound_max_inflight: u32,
    outbound_max_retries: u32,
    outbound_durable_inflight_path: []const u8,
    rediscover_every_ms: u32,
    srv_domain: []const u8,
    auto_mesh_bus: bool,
    bus_connect_timeout_ms: u32,
};

/// One A-1 peer key row (id owned by allocator when loaded from file).
pub const OwnedPeerKey = struct {
    id: []u8,
    key: [32]u8,
};

pub fn freeOwnedPeerKeys(allocator: std.mem.Allocator, keys: []OwnedPeerKey) void {
    for (keys) |k| allocator.free(k.id);
    allocator.free(keys);
}

/// Parse peer-keys file: lines `id=<64 hex>` or `id <64 hex>`; `#` comments; blank skipped.
pub fn parsePeerKeysContent(allocator: std.mem.Allocator, content: []const u8) ![]OwnedPeerKey {
    var list: std.ArrayList(OwnedPeerKey) = .empty;
    errdefer {
        for (list.items) |k| allocator.free(k.id);
        list.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line| {
        var line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.indexOfScalar(u8, line, '#')) |hash| {
            line = std.mem.trimEnd(u8, line[0..hash], " \t");
        }
        var id_part: []const u8 = undefined;
        var hex_part: []const u8 = undefined;
        if (std.mem.indexOfScalar(u8, line, '=')) |eq| {
            id_part = std.mem.trim(u8, line[0..eq], " \t");
            hex_part = std.mem.trim(u8, line[eq + 1 ..], " \t");
        } else if (std.mem.indexOfScalar(u8, line, ' ')) |sp| {
            id_part = std.mem.trim(u8, line[0..sp], " \t");
            hex_part = std.mem.trim(u8, line[sp + 1 ..], " \t");
        } else {
            return error.InvalidPeerKeysLine;
        }
        if (id_part.len == 0) return error.InvalidPeerKeysLine;
        const key = (try parseHex32Optional(hex_part)) orelse return error.InvalidPeerKeysLine;
        const id_owned = try allocator.dupe(u8, id_part);
        errdefer allocator.free(id_owned);
        try list.append(allocator, .{ .id = id_owned, .key = key });
    }
    return try list.toOwnedSlice(allocator);
}

/// Read `path` and parse with `parsePeerKeysContent`. Empty path → empty slice.
pub fn loadPeerKeysFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]OwnedPeerKey {
    if (path.len == 0) return try allocator.alloc(OwnedPeerKey, 0);
    const content = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024));
    defer allocator.free(content);
    return parsePeerKeysContent(allocator, content);
}

pub fn loadCluster(env: *const EnvMap) Cluster {
    return .{
        .node_id = get(env, "CLUSTER_NODE_ID", ""),
        .port = parseU16(env, "CLUSTER_PORT", 9000),
        .peers_csv = get(env, "CLUSTER_PEERS", ""),
        .raft_cluster_size = parseUsize(env, "CLUSTER_RAFT_SIZE", 3),
        .secret_hex = first(env, &.{ "CLUSTER_SECRET", "CLUSTER_SECRET_HEX" }, ""),
        .own_key_hex = first(env, &.{ "CLUSTER_OWN_KEY", "CLUSTER_OWN_KEY_HEX" }, ""),
        .peer_keys_file = get(env, "CLUSTER_PEER_KEYS_FILE", ""),
        .allow_shared_cluster_secret = parseBool(env, "CLUSTER_ALLOW_SHARED_SECRET", true),
        .allow_unauthenticated_cluster = parseBool(env, "CLUSTER_ALLOW_UNAUTH", false),
        .allow_plaintext_cluster = parseBool(env, "CLUSTER_ALLOW_PLAINTEXT", true),
        .snapshot_threshold_entries = parseUsize(env, "CLUSTER_SNAPSHOT_THRESHOLD", 0),
        .outbound_queue_capacity = parseU32(env, "CLUSTER_OUTBOUND_QUEUE", 0),
        .outbound_drain_batch = parseU32(env, "CLUSTER_OUTBOUND_DRAIN_BATCH", 1),
        .outbound_overflow = parseOutboundOverflow(get(env, "CLUSTER_OUTBOUND_OVERFLOW", "drop_oldest")),
        .outbound_delivery = parseOutboundDelivery(get(env, "CLUSTER_OUTBOUND_DELIVERY", "at_most_once")),
        .outbound_ack_timeout_ms = parseU32(env, "CLUSTER_OUTBOUND_ACK_TIMEOUT_MS", 1000),
        .outbound_max_inflight = parseU32(env, "CLUSTER_OUTBOUND_MAX_INFLIGHT", 64),
        .outbound_max_retries = parseU32(env, "CLUSTER_OUTBOUND_MAX_RETRIES", 8),
        .outbound_durable_inflight_path = get(env, "CLUSTER_OUTBOUND_DURABLE_PATH", ""),
        .rediscover_every_ms = parseU32(env, "CLUSTER_REDISCOVER_MS", 0),
        .srv_domain = get(env, "CLUSTER_SRV_DOMAIN", ""),
        .auto_mesh_bus = parseBool(env, "CLUSTER_AUTO_MESH_BUS", false),
        .bus_connect_timeout_ms = parseU32(env, "CLUSTER_BUS_CONNECT_TIMEOUT_MS", 5000),
    };
}

/// Split `CLUSTER_PEERS` CSV into `out` (trimmed non-empty tokens). Returns count.
pub fn splitPeersCsv(peers_csv: []const u8, out: [][]const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, peers_csv, ',');
    while (it.next()) |raw| {
        const p = std.mem.trim(u8, raw, " \t");
        if (p.len == 0) continue;
        if (n >= out.len) break;
        out[n] = p;
        n += 1;
    }
    return n;
}

// ── AppSettings: single bind-to-struct entry (convention layer) ─────────────

/// Options for `AppSettings.load`.
pub const LoadOpts = struct {
    default_http_port: u16 = 8080,
    legacy_port_keys: []const []const u8 = &.{},
    legacy_sqlite_keys: []const []const u8 = &.{},
    default_jwt_secret: []const u8 = "changeme-in-production",
};

/// Nested application settings: env → one value object → apply / sqlx / hot overlay.
pub const AppSettings = struct {
    database: Database,
    http: Http,
    jwt: Jwt,
    zent_pool: ZentPool,
    /// `DB_REPLICA_URL` / `PG_REPLICA_DSN`; empty = no replica.
    replica_dsn: []const u8,
    redis: Redis,
    cache: Cache,
    cluster: Cluster,
    ai: Ai,
    otlp: Otlp,

    pub fn load(env: *const EnvMap, opts: LoadOpts) AppSettings {
        return .{
            .database = loadDatabase(env, opts.legacy_sqlite_keys),
            .http = loadHttp(env, opts.default_http_port, opts.legacy_port_keys),
            .jwt = loadJwt(env, opts.default_jwt_secret),
            .zent_pool = loadZentPool(env),
            .replica_dsn = loadReplicaDsn(env),
            .redis = loadRedis(env),
            .cache = loadCache(env),
            .cluster = loadCluster(env),
            .ai = loadAi(env),
            .otlp = loadOtlp(env),
        };
    }

    pub fn toBootstrapView(self: AppSettings) error{InvalidHex}!ClusterBootstrapView {
        return self.cluster.toBootstrapView();
    }

    /// Same as package-level `toSqlxFields(settings.database)`.
    pub fn toSqlx(self: AppSettings) SqlxFields {
        return toSqlxFields(self.database);
    }

    /// Same as `settings.redis.toRedisFields()` — wire into `RedisConfig`.
    pub fn toRedis(self: AppSettings) RedisFields {
        return self.redis.toRedisFields();
    }

    pub fn applyHttp(self: AppSettings, server: anytype, opts: ApplyHttpOpts) void {
        applyHttpToServer(server, self.http, opts);
    }

    /// Keys for `Preflight.EnvCheck` (writes into `buf`, returns used slice).
    pub fn preflightEnvKeys(_: AppSettings, buf: [][]const u8) []const []const u8 {
        if (buf.len == 0) return buf[0..0];
        buf[0] = "JWT_SECRET";
        return buf[0..1];
    }

    /// Overlay **conditionally hot-reloadable** fields from a flat key source
    /// (`ExternalizedConfig`, test map, …). `source` must provide
    /// `get(key: []const u8) ?[]const u8`.
    ///
    /// Updates: `http.*` limits/timeouts (not `http.port`), `cache.prefix` /
    /// `CACHE_PREFIX`. Does **not** touch database, zent_pool, replica_dsn,
    /// redis connection, cluster, or jwt (restart / dedicated APIs).
    pub fn overlayFlat(self: *AppSettings, source: anytype) void {
        overlayUsize(&self.http.max_connections, source, &.{ "http.max_connections", "HTTP_MAX_CONNECTIONS" });
        overlayUsize(&self.http.max_body_size, source, &.{ "http.max_body_size", "HTTP_MAX_BODY" });
        overlayU32(&self.http.header_timeout_ms, source, &.{ "http.header_timeout_ms", "HTTP_HEADER_TIMEOUT_MS" });
        overlayU32(&self.http.idle_timeout_ms, source, &.{ "http.idle_timeout_ms", "HTTP_IDLE_TIMEOUT_MS" });
        overlayU32(&self.http.body_timeout_ms, source, &.{ "http.body_timeout_ms", "HTTP_BODY_TIMEOUT_MS" });
        overlayU32(&self.http.response_write_timeout_ms, source, &.{ "http.response_write_timeout_ms", "HTTP_RESPONSE_WRITE_TIMEOUT_MS" });
        overlayU32(&self.http.request_timeout_ms, source, &.{ "http.request_timeout_ms", "HTTP_REQUEST_TIMEOUT_MS" });
        overlayU32(&self.http.ws_write_timeout_ms, source, &.{ "http.ws_write_timeout_ms", "WS_WRITE_TIMEOUT_MS" });
        overlayU32(&self.http.socket_buffer_bytes, source, &.{ "http.socket_buffer_bytes", "HTTP_SOCKET_BUFFER_BYTES" });
        // http.port / HTTP_PORT intentionally ignored
        if (flatFirst(source, &.{ "cache.prefix", "CACHE_PREFIX" })) |v| {
            self.cache.prefix = v;
        }
    }

    /// Apply hot-reloadable HTTP fields onto a live server (same keys as `overlayFlat`).
    pub fn applyHttpRuntime(self: AppSettings, server: anytype) void {
        server.max_body_size = self.http.max_body_size;
        server.max_connections = self.http.max_connections;
        server.header_timeout_ms = self.http.header_timeout_ms;
        server.idle_timeout_ms = self.http.idle_timeout_ms;
        server.body_timeout_ms = self.http.body_timeout_ms;
        server.response_write_timeout_ms = self.http.response_write_timeout_ms;
        server.request_timeout_ms = self.http.request_timeout_ms;
        server.ws_write_timeout_ms = self.http.ws_write_timeout_ms;
        server.socket_buffer_bytes = self.http.socket_buffer_bytes;
    }

    /// One-shot: flatten a JSON file and push recognized HTTP limit keys onto
    /// `server` via `applyRuntimeConfigKey` (no long-lived borrow). Missing
    /// file → 0. Returns how many keys the server accepted.
    /// Prefer `ExternalizedConfig.watchFile` for ongoing hot-reload.
    pub fn applyJsonFileToHttp(
        server: anytype,
        allocator: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
    ) !usize {
        const ext = @import("ExternalizedConfig.zig");
        var props = try ext.loadJsonFileFlat(allocator, io, path);
        defer ext.freeFlatStringMap(allocator, &props);
        return applyFlatMapToHttp(server, &props);
    }

    /// Admin / push entry: flatten a JSON **body** (nested objects OK) and apply
    /// HTTP limit keys. Same acceptance rules as `applyRuntimeConfigKey`
    /// (`http.port` ignored). Empty body → 0. Invalid JSON → error.
    pub fn applyJsonBodyToHttp(
        server: anytype,
        allocator: std.mem.Allocator,
        body: []const u8,
    ) !usize {
        const ext = @import("ExternalizedConfig.zig");
        if (std.mem.trim(u8, body, " \t\r\n").len == 0) return 0;
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
        defer parsed.deinit();
        var props = std.StringHashMap([]const u8).init(allocator);
        defer ext.freeFlatStringMap(allocator, &props);
        try ext.flattenJsonValue(allocator, "", parsed.value, &props);
        return applyFlatMapToHttp(server, &props);
    }

    /// Push every entry of a flat string map through `server.applyRuntimeConfigKey`.
    /// `map` must provide `iterator()` yielding `{ .key_ptr, .value_ptr }` (HashMap).
    pub fn applyFlatMapToHttp(server: anytype, map: anytype) usize {
        var n: usize = 0;
        var it = map.iterator();
        while (it.next()) |e| {
            if (server.applyRuntimeConfigKey(e.key_ptr.*, e.value_ptr.*)) n += 1;
        }
        return n;
    }
};

fn flatFirst(source: anytype, keys: []const []const u8) ?[]const u8 {
    for (keys) |k| {
        if (source.get(k)) |v| {
            if (v.len > 0) return v;
        }
    }
    return null;
}

fn overlayUsize(dest: *usize, source: anytype, keys: []const []const u8) void {
    if (flatFirst(source, keys)) |raw| {
        dest.* = std.fmt.parseInt(usize, raw, 10) catch dest.*;
    }
}

fn overlayU32(dest: *u32, source: anytype, keys: []const []const u8) void {
    if (flatFirst(source, keys)) |raw| {
        dest.* = std.fmt.parseInt(u32, raw, 10) catch dest.*;
    }
}

test "loadDatabase prefers DB_SQLITE over legacy" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("DB_SQLITE", "canon.db");
    try env.put("SHOPDEMO_SQLITE", "legacy.db");
    const db = loadDatabase(&env, &.{"SHOPDEMO_SQLITE"});
    try std.testing.expectEqualStrings("canon.db", db.sqlite_path);
}

test "memory sqlite forces single-conn pool" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("DB_DRIVER", "sqlite");
    try env.put("DB_SQLITE", ":memory:");
    try env.put("DB_MAX_OPEN", "10");
    const f = toSqlxFields(loadDatabase(&env, &.{}));
    try std.testing.expect(f.max_open_conns == 1);
    try std.testing.expect(f.max_idle_conns == 1);
}

test "zent pool production preset" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("ZENT_POOL_PRESET", "production");
    const p = loadZentPool(&env);
    try std.testing.expect(p.production_preset);
    try std.testing.expect(p.min_connections == 4);
    try std.testing.expect(p.max_connections == 16);
    try std.testing.expect(p.max_wait_ms == 2000);
    try std.testing.expectEqual(@as(u64, 5_000), p.health_check_interval_ms);
}

test "zent pool health check interval defaults and env override" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectEqual(@as(u64, 0), loadZentPool(&env).health_check_interval_ms);
    try env.put("ZENT_POOL_HEALTH_CHECK_INTERVAL_MS", "2500");
    try std.testing.expectEqual(@as(u64, 2_500), loadZentPool(&env).health_check_interval_ms);
    try env.put("ZENT_POOL_PRESET", "production");
    try std.testing.expectEqual(@as(u64, 2_500), loadZentPool(&env).health_check_interval_ms);
}

test "zent pool preserve_prepared_on_reset defaults false and honours env" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expect(!loadZentPool(&env).preserve_prepared_on_reset);
    try env.put("ZENT_POOL_PRESET", "production");
    try std.testing.expect(!loadZentPool(&env).preserve_prepared_on_reset);
    try env.put("ZENT_POOL_PRESERVE_PREPARED_ON_RESET", "true");
    try std.testing.expect(loadZentPool(&env).preserve_prepared_on_reset);
}

test "zent pool max falls back to DB_MAX_OPEN" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("DB_MAX_OPEN", "12");
    const p = loadZentPool(&env);
    try std.testing.expect(p.max_connections == 12);
}

test "zent pool health check canonical key wins over short alias" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("ZENT_POOL_HEALTH_CHECK", "true");
    try env.put("ZENT_POOL_HEALTH_CHECK_ON_BORROW", "false");
    try std.testing.expect(!loadZentPool(&env).health_check_on_borrow);
}

test "loadReplicaDsn prefers DB_REPLICA_URL" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("DB_REPLICA_URL", "postgres://r/db");
    try env.put("PG_REPLICA_DSN", "host=legacy");
    try std.testing.expectEqualStrings("postgres://r/db", loadReplicaDsn(&env));
}

test "cluster load and hex" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("CLUSTER_NODE_ID", "n1");
    try env.put("CLUSTER_PORT", "9100");
    try env.put("CLUSTER_PEERS", "n2@10.0.0.2:9001, n3@10.0.0.3:9002");
    try env.put("CLUSTER_OUTBOUND_QUEUE", "1024");
    try env.put("CLUSTER_OUTBOUND_DRAIN_BATCH", "64");
    try env.put("CLUSTER_OUTBOUND_DELIVERY", "at_least_once");
    try env.put("CLUSTER_OUTBOUND_ACK_TIMEOUT_MS", "500");
    try env.put("CLUSTER_OUTBOUND_DURABLE_PATH", "data/bus_inflight.jrnl");
    try env.put("CLUSTER_ALLOW_PLAINTEXT", "false");
    try env.put("CLUSTER_AUTO_MESH_BUS", "true");
    const c = loadCluster(&env);
    try std.testing.expect(c.enabled());
    try std.testing.expect(c.port == 9100);
    try std.testing.expect(c.outbound_queue_capacity == 1024);
    try std.testing.expect(c.outbound_drain_batch == 64);
    try std.testing.expect(c.outbound_delivery == .at_least_once);
    try std.testing.expect(c.outbound_ack_timeout_ms == 500);
    try std.testing.expectEqualStrings("data/bus_inflight.jrnl", c.outbound_durable_inflight_path);
    try std.testing.expect(!c.allow_plaintext_cluster);
    try std.testing.expect(c.auto_mesh_bus);
    const view = try c.toBootstrapView();
    try std.testing.expect(!view.allow_plaintext_cluster);
    var peers: [4][]const u8 = undefined;
    const n = splitPeersCsv(c.peers_csv, &peers);
    try std.testing.expect(n == 2);
    try std.testing.expectEqualStrings("n2@10.0.0.2:9001", peers[0]);

    const hex = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";
    const key = try parseHex32Optional(hex);
    try std.testing.expect(key != null);
    try std.testing.expect(key.?[0] == 0x00 and key.?[1] == 0x11);
}

test "loadHttp prefers HTTP_PORT over legacy" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HTTP_PORT", "9000");
    try env.put("ZFSAAS_PORT", "18080");
    try std.testing.expect(loadHttp(&env, 8080, &.{"ZFSAAS_PORT"}).port == 9000);
}

test "AppSettings.load aggregates sections" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("DB_SQLITE", "app.db");
    try env.put("HTTP_PORT", "9090");
    try env.put("JWT_SECRET", "s3cret");
    try env.put("ZENT_POOL_PRESET", "production");
    try env.put("CACHE_PREFIX", "t:");
    try env.put("CLUSTER_NODE_ID", "n1");
    try env.put("DB_REPLICA_URL", "postgres://replica/db");
    try env.put("AI_BASE_URL", "http://llm/v1");
    try env.put("OTLP_ENDPOINT", "http://otel:4318/v1/traces");

    const s = AppSettings.load(&env, .{
        .default_http_port = 8080,
        .default_jwt_secret = "fallback",
    });
    try std.testing.expectEqualStrings("app.db", s.database.sqlite_path);
    try std.testing.expect(s.http.port == 9090);
    try std.testing.expectEqualStrings("s3cret", s.jwt.secret);
    try std.testing.expect(s.zent_pool.production_preset);
    try std.testing.expectEqualStrings("t:", s.cache.prefix);
    try std.testing.expect(s.cluster.enabled());
    try std.testing.expectEqualStrings("postgres://replica/db", s.replica_dsn);
    try std.testing.expect(s.ai.configured());
    try std.testing.expect(s.otlp.configured());
    try std.testing.expect(s.toSqlx().max_open_conns >= 1);

    var keys: [2][]const u8 = undefined;
    const pf = s.preflightEnvKeys(&keys);
    try std.testing.expect(pf.len == 1);
    try std.testing.expectEqualStrings("JWT_SECRET", pf[0]);
}

test "parseRedisUrl extracts password host port db" {
    const p = parseRedisUrl("redis://:s3cret@10.0.0.5:6380/2");
    try std.testing.expectEqualStrings("10.0.0.5", p.host);
    try std.testing.expect(p.port == 6380);
    try std.testing.expectEqualStrings("", p.username);
    try std.testing.expectEqualStrings("s3cret", p.password);
    try std.testing.expect(p.db == 2);
}

test "parseRedisUrl extracts ACL username" {
    const p = parseRedisUrl("redis://acluser:s3cret@10.0.0.5:6380/2");
    try std.testing.expectEqualStrings("acluser", p.username);
    try std.testing.expectEqualStrings("s3cret", p.password);
    try std.testing.expect(!p.use_tls);
}

test "parseRedisUrl rediss sets use_tls" {
    const p = parseRedisUrl("rediss://:pw@redis.internal:6380/0");
    try std.testing.expect(p.use_tls);
    try std.testing.expectEqualStrings("redis.internal", p.host);
}

test "loadRedis URL fills when split keys absent" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("REDIS_URL", "redis://acl:pw@redis.internal:6379/3");
    const r = loadRedis(&env);
    try std.testing.expectEqualStrings("redis.internal", r.host);
    try std.testing.expectEqualStrings("acl", r.username);
    try std.testing.expectEqualStrings("pw", r.password);
    try std.testing.expect(r.db == 3);
    const f = r.toRedisFields();
    try std.testing.expectEqualStrings("acl", f.username);
}

test "loadRedis REDIS_USERNAME overrides URL user" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("REDIS_URL", "redis://urluser:pw@127.0.0.1:6379/0");
    try env.put("REDIS_USERNAME", "envuser");
    const r = loadRedis(&env);
    try std.testing.expectEqualStrings("envuser", r.username);
}

test "parseOtlpHeadersCsv splits key=value pairs" {
    var buf: [4]OtlpHeader = undefined;
    const h = parseOtlpHeadersCsv("Authorization=Bearer tok, X-Scope=org1", &buf);
    try std.testing.expect(h.len == 2);
    try std.testing.expectEqualStrings("Authorization", h[0].name);
    try std.testing.expectEqualStrings("Bearer tok", h[0].value);
    try std.testing.expectEqualStrings("X-Scope", h[1].name);
    try std.testing.expectEqualStrings("org1", h[1].value);
}

test "loadOtlp reads OTLP_HEADERS" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("OTLP_ENDPOINT", "http://127.0.0.1:4318/v1/traces");
    try env.put("OTLP_HEADERS", "Authorization=Bearer x");
    const o = loadOtlp(&env);
    try std.testing.expect(o.configured());
    try std.testing.expectEqualStrings("Authorization=Bearer x", o.headers_csv);
    try std.testing.expect(o.sample_ratio == 1.0);
}

test "loadOtlp sample_ratio from OTLP_SAMPLE_RATIO" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("OTLP_SAMPLE_RATIO", "0.25");
    const o = loadOtlp(&env);
    try std.testing.expect(o.sample_ratio == 0.25);
}

test "loadOtlp clamps sample_ratio" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("OTEL_TRACES_SAMPLER_ARG", "2.5");
    const o = loadOtlp(&env);
    try std.testing.expect(o.sample_ratio == 1.0);
}

test "loadOtlp reads deployment environment" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("OTLP_DEPLOYMENT_ENV", "prod");
    const o = loadOtlp(&env);
    try std.testing.expectEqualStrings("prod", o.deployment_environment);
}

test "loadOtlp reads service version" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("OTLP_SERVICE_VERSION", "1.2.3");
    const o = loadOtlp(&env);
    try std.testing.expectEqualStrings("1.2.3", o.service_version);
}

test "loadAi prefers AI_* over LLM_*" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("AI_BASE_URL", "http://127.0.0.1:11434/v1/chat/completions");
    try env.put("LLM_ENDPOINT", "https://ignored.example/v1");
    try env.put("AI_API_KEY", "k");
    try env.put("AI_MODEL", "qwen3");
    const a = loadAi(&env);
    try std.testing.expect(a.configured());
    try std.testing.expectEqualStrings("http://127.0.0.1:11434/v1/chat/completions", a.base_url);
    try std.testing.expectEqualStrings("qwen3", a.model);
}

test "loadOtlp" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("OTLP_ENDPOINT", "https://collector/v1/traces");
    try env.put("OTLP_SERVICE_NAME", "shop");
    const o = loadOtlp(&env);
    try std.testing.expect(o.configured());
    try std.testing.expectEqualStrings("shop", o.service_name);
}

test "Cluster.toBootstrapView decodes secret" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("CLUSTER_NODE_ID", "n1");
    try env.put("CLUSTER_SECRET", "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff");
    const v = try loadCluster(&env).toBootstrapView();
    try std.testing.expect(v.cluster_secret != null);
    try std.testing.expect(v.cluster_secret.?[0] == 0x00);
}

test "parsePeerKeysContent" {
    const allocator = std.testing.allocator;
    const keys = try parsePeerKeysContent(allocator,
        \\# peers
        \\n2=00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff
        \\n3 112233445566778899aabbccddeeff00112233445566778899aabbccddeeff00
    );
    defer freeOwnedPeerKeys(allocator, keys);
    try std.testing.expect(keys.len == 2);
    try std.testing.expectEqualStrings("n2", keys[0].id);
    try std.testing.expectEqualStrings("n3", keys[1].id);
}

test "AppSettings.overlayFlat updates http limits and ignores port" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HTTP_PORT", "8080");
    try env.put("HTTP_MAX_CONNECTIONS", "10");
    var s = AppSettings.load(&env, .{});
    try std.testing.expect(s.http.port == 8080);
    try std.testing.expect(s.http.max_connections == 10);

    var flat = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer flat.deinit();
    try flat.put("http.max_connections", "256");
    try flat.put("http.header_timeout_ms", "1500");
    try flat.put("http.port", "9999");
    try flat.put("CACHE_PREFIX", "hot:");
    try flat.put("DB_SQLITE", "should-not-apply.db");

    s.overlayFlat(&flat);
    try std.testing.expect(s.http.max_connections == 256);
    try std.testing.expect(s.http.header_timeout_ms == 1500);
    try std.testing.expect(s.http.port == 8080); // ignored
    try std.testing.expectEqualStrings("hot:", s.cache.prefix);
    try std.testing.expectEqualStrings("app", s.database.sqlite_path); // DB_* untouched by overlay
}

test "AppSettings.applyFlatMapToHttp counts accepted keys" {
    var fake = struct {
        max_connections: usize = 0,
        header_timeout_ms: u32 = 0,
        port: u16 = 8080,
        fn applyRuntimeConfigKey(self: *@This(), key: []const u8, value: []const u8) bool {
            if (std.mem.eql(u8, key, "http.max_connections")) {
                self.max_connections = std.fmt.parseInt(usize, value, 10) catch return false;
                return true;
            }
            if (std.mem.eql(u8, key, "http.header_timeout_ms")) {
                self.header_timeout_ms = std.fmt.parseInt(u32, value, 10) catch return false;
                return true;
            }
            if (std.mem.eql(u8, key, "http.port")) return false;
            return false;
        }
    }{};
    var flat = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer flat.deinit();
    try flat.put("http.max_connections", "128");
    try flat.put("http.header_timeout_ms", "2000");
    try flat.put("http.port", "9999");
    try flat.put("feature.x", "1");
    const n = AppSettings.applyFlatMapToHttp(&fake, &flat);
    try std.testing.expect(n == 2);
    try std.testing.expect(fake.max_connections == 128);
    try std.testing.expect(fake.header_timeout_ms == 2000);
    try std.testing.expect(fake.port == 8080);
}

test "AppSettings.applyJsonBodyToHttp nested object" {
    var fake = struct {
        max_connections: usize = 0,
        body_timeout_ms: u32 = 0,
        port: u16 = 8080,
        fn applyRuntimeConfigKey(self: *@This(), key: []const u8, value: []const u8) bool {
            if (std.mem.eql(u8, key, "http.max_connections")) {
                self.max_connections = std.fmt.parseInt(usize, value, 10) catch return false;
                return true;
            }
            if (std.mem.eql(u8, key, "http.body_timeout_ms")) {
                self.body_timeout_ms = std.fmt.parseInt(u32, value, 10) catch return false;
                return true;
            }
            if (std.mem.eql(u8, key, "http.port")) return false;
            return false;
        }
    }{};
    const body =
        \\{"http":{"max_connections":64,"body_timeout_ms":5000,"port":9999},"feature":{"x":true}}
    ;
    const n = try AppSettings.applyJsonBodyToHttp(&fake, std.testing.allocator, body);
    try std.testing.expect(n == 2);
    try std.testing.expect(fake.max_connections == 64);
    try std.testing.expect(fake.body_timeout_ms == 5000);
    try std.testing.expect(fake.port == 8080);
}

test "loadHttp and applyHttpToServer parse and copy Reactor settings" {
    var env = EnvMap.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HTTP_IO_MODE", "reactor");
    try env.put("HTTP_REACTOR_SHARDS", "4");
    try env.put("HTTP_REACTOR_WORKERS", "8");
    try env.put("HTTP_REACTOR_WORKER_QUEUE_CAP", "256");

    const h = loadHttp(&env, 8080, &.{});
    try std.testing.expectEqual(HttpIoMode.reactor, h.io_mode);
    try std.testing.expectEqual(@as(usize, 4), h.reactor_shards);
    try std.testing.expectEqual(@as(usize, 8), h.reactor_worker_threads);
    try std.testing.expectEqual(@as(usize, 256), h.reactor_worker_queue_cap);

    const FakeIoMode = enum { threaded, reactor };
    var fake_server = struct {
        max_body_size: usize = 0,
        request_timeout_ms: u32 = 0,
        max_connections: usize = 0,
        header_timeout_ms: u32 = 0,
        idle_timeout_ms: u32 = 0,
        body_timeout_ms: u32 = 0,
        response_write_timeout_ms: u32 = 0,
        ws_write_timeout_ms: u32 = 0,
        socket_buffer_bytes: u32 = 0,
        io_mode: FakeIoMode = .threaded,
        reactor_shards: usize = 0,
        reactor_worker_threads: usize = 0,
        reactor_worker_queue_cap: usize = 0,
    }{};
    applyHttpToServer(&fake_server, h, .{});
    try std.testing.expectEqual(FakeIoMode.reactor, fake_server.io_mode);
    try std.testing.expectEqual(@as(usize, 4), fake_server.reactor_shards);
    try std.testing.expectEqual(@as(usize, 8), fake_server.reactor_worker_threads);
    try std.testing.expectEqual(@as(usize, 256), fake_server.reactor_worker_queue_cap);
}
