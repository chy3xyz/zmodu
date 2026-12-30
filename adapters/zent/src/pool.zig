//! Apply `zmodu.app_settings.ZentPool` onto zent `ConnPool.Options` (≥0.99.1 `.with`)
//! and open file-backed SQLite via `PooledEnv`.

const std = @import("std");
const zmodu = @import("zmodu");
const zent = @import("zent");

pub const PooledEnv = zent.helpers.PooledEnv;
pub const SQLiteDriver = zent.sql_sqlite.SQLiteDriver;

/// Build pool options from AppSettings / `loadZentPool` fields.
/// `base` is typically `ConnPool(Driver).Options{}` or `.productionRecommended()`.
/// When `pool.production_preset` is true and `base` has `productionRecommended`,
/// start from that preset then overlay env sizes.
pub fn optionsFromZentPool(comptime Options: type, pool: zmodu.app_settings.ZentPool) Options {
    const max_conns = @max(pool.max_connections, 1);
    const min_conns = @min(@max(pool.min_connections, 1), max_conns);
    var opts: Options = if (pool.production_preset and @hasDecl(Options, "productionRecommended"))
        Options.productionRecommended()
    else
        .{};
    if (@hasDecl(Options, "with")) {
        opts = opts.with(.{
            .min_connections = min_conns,
            .max_connections = max_conns,
            .max_wait_ms = pool.max_wait_ms,
            .max_idle_secs = pool.max_idle_secs,
            .max_lifetime_secs = pool.max_lifetime_secs,
            .health_check_on_borrow = pool.health_check_on_borrow,
            .query_timeout_ms = pool.query_timeout_ms,
        });
    } else {
        opts.min_connections = min_conns;
        opts.max_connections = max_conns;
        opts.max_wait_ms = pool.max_wait_ms;
        opts.max_idle_secs = pool.max_idle_secs;
        opts.max_lifetime_secs = pool.max_lifetime_secs;
        opts.health_check_on_borrow = pool.health_check_on_borrow;
        opts.query_timeout_ms = pool.query_timeout_ms;
    }
    // zent ≥1.1 only: keep older Options shapes (and tests) compiling.
    if (@hasField(Options, "health_check_interval_ms")) {
        opts.health_check_interval_ms = pool.health_check_interval_ms;
    }
    // zent ≥1.2 only (PostgreSQL opt-in): keep older Options shapes compiling.
    if (@hasField(Options, "preserve_prepared_on_reset")) {
        opts.preserve_prepared_on_reset = pool.preserve_prepared_on_reset;
    }
    return opts;
}

/// Convenience: options from a full `AppSettings` (uses `.zent_pool`).
pub fn optionsFromSettings(comptime Options: type, settings: zmodu.AppSettings) Options {
    return optionsFromZentPool(Options, settings.zent_pool);
}

/// Refuse `:memory:`, empty temporary paths, and non-shared `file::memory:` URIs
/// before constructing `PooledEnv` (each pool conn = separate DB).
pub fn requireFileSqlite(path: []const u8) error{MemorySqliteNeedsStoreEnv}!void {
    if (path.len == 0 or zmodu.app_settings.isMemorySqlite(path)) return error.MemorySqliteNeedsStoreEnv;
    if (std.mem.startsWith(u8, path, "file::memory:") and std.mem.indexOf(u8, path, "cache=shared") == null) {
        return error.MemorySqliteNeedsStoreEnv;
    }
}

/// Open file-backed SQLite with `PooledEnv` sized from `ZentPool`.
/// Rejects `:memory:` — use `StoreEnv` / `TestEnv` instead.
///
/// Note: `PooledEnv.Options` currently forwards **min/max** only; idle/lifetime/
/// wait from `ZentPool` apply when you `ConnPool.init` yourself via
/// `optionsFromZentPool`.
pub fn openPooledSqlite(
    comptime Infos: anytype,
    allocator: std.mem.Allocator,
    path: []const u8,
    pool_cfg: zmodu.app_settings.ZentPool,
) !PooledEnv(SQLiteDriver, Infos) {
    try requireFileSqlite(path);
    const max_conns = @max(pool_cfg.max_connections, 1);
    const min_conns = @min(@max(pool_cfg.min_connections, 1), max_conns);
    return PooledEnv(SQLiteDriver, Infos).open(allocator, path, .{
        .min_connections = min_conns,
        .max_connections = max_conns,
    });
}

/// Same as `openPooledSqlite` using `settings.database.sqlite_path` + `settings.zent_pool`.
pub fn openPooledSqliteFromSettings(
    comptime Infos: anytype,
    allocator: std.mem.Allocator,
    settings: zmodu.AppSettings,
) !PooledEnv(SQLiteDriver, Infos) {
    return openPooledSqlite(Infos, allocator, settings.database.sqlite_path, settings.zent_pool);
}

test "optionsFromZentPool production preset shape" {
    const Options = struct {
        min_connections: usize = 1,
        max_connections: usize = 8,
        max_wait_ms: u32 = 0,
        max_idle_secs: u32 = 300,
        max_lifetime_secs: u32 = 3600,
        health_check_on_borrow: bool = true,
        health_check_interval_ms: u64 = 0,
        preserve_prepared_on_reset: bool = false,
        query_timeout_ms: ?u32 = null,

        pub fn productionRecommended() @This() {
            return .{
                .min_connections = 4,
                .max_connections = 16,
                .max_wait_ms = 2000,
                .health_check_interval_ms = 5000,
            };
        }

        pub fn with(self: @This(), overlay: anytype) @This() {
            var o = self;
            const s = @typeInfo(@TypeOf(overlay)).@"struct";
            inline for (s.field_names) |fname| {
                @field(o, fname) = @field(overlay, fname);
            }
            return o;
        }
    };
    const zpool = zmodu.app_settings.ZentPool{
        .min_connections = 4,
        .max_connections = 16,
        .max_wait_ms = 2000,
        .max_idle_secs = 300,
        .max_lifetime_secs = 3600,
        .query_timeout_ms = null,
        .health_check_on_borrow = true,
        .health_check_interval_ms = 5000,
        .preserve_prepared_on_reset = true,
        .production_preset = true,
    };
    const opts = optionsFromZentPool(Options, zpool);
    try std.testing.expect(opts.min_connections == 4);
    try std.testing.expect(opts.max_connections == 16);
    try std.testing.expect(opts.max_wait_ms == 2000);
    try std.testing.expectEqual(@as(u64, 5000), opts.health_check_interval_ms);
    try std.testing.expect(opts.preserve_prepared_on_reset);
}

test "requireFileSqlite rejects memory path" {
    try std.testing.expectError(error.MemorySqliteNeedsStoreEnv, requireFileSqlite(":memory:"));
    try requireFileSqlite("app.db");
}

test "optionsFromZentPool clamps zero and inverted pool bounds" {
    const Options = struct {
        min_connections: usize = 1,
        max_connections: usize = 8,
        max_wait_ms: u32 = 0,
        max_idle_secs: u32 = 300,
        max_lifetime_secs: u32 = 3600,
        health_check_on_borrow: bool = true,
        query_timeout_ms: ?u32 = null,
    };
    const zero_pool = zmodu.app_settings.ZentPool{
        .min_connections = 0,
        .max_connections = 0,
        .max_wait_ms = 0,
        .max_idle_secs = 300,
        .max_lifetime_secs = 3600,
        .query_timeout_ms = null,
        .health_check_on_borrow = true,
        .health_check_interval_ms = 0,
        .preserve_prepared_on_reset = false,
        .production_preset = false,
    };
    const opts_zero = optionsFromZentPool(Options, zero_pool);
    try std.testing.expectEqual(@as(usize, 1), opts_zero.min_connections);
    try std.testing.expectEqual(@as(usize, 1), opts_zero.max_connections);

    const inverted_pool = zmodu.app_settings.ZentPool{
        .min_connections = 10,
        .max_connections = 4,
        .max_wait_ms = 0,
        .max_idle_secs = 300,
        .max_lifetime_secs = 3600,
        .query_timeout_ms = null,
        .health_check_on_borrow = true,
        .health_check_interval_ms = 0,
        .preserve_prepared_on_reset = false,
        .production_preset = false,
    };
    const opts_inv = optionsFromZentPool(Options, inverted_pool);
    try std.testing.expectEqual(@as(usize, 4), opts_inv.min_connections);
    try std.testing.expectEqual(@as(usize, 4), opts_inv.max_connections);
}

test "requireFileSqlite rejects empty and unshared memory URI" {
    try std.testing.expectError(error.MemorySqliteNeedsStoreEnv, requireFileSqlite(""));
    try std.testing.expectError(error.MemorySqliteNeedsStoreEnv, requireFileSqlite("file::memory:"));
    try std.testing.expectError(error.MemorySqliteNeedsStoreEnv, requireFileSqlite("file::memory:?mode=memory"));
    try requireFileSqlite("file::memory:?cache=shared");
}
