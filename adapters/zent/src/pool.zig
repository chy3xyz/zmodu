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
    var opts: Options = if (pool.production_preset and @hasDecl(Options, "productionRecommended"))
        Options.productionRecommended()
    else
        .{};
    if (@hasDecl(Options, "with")) {
        opts = opts.with(.{
            .min_connections = pool.min_connections,
            .max_connections = pool.max_connections,
            .max_wait_ms = pool.max_wait_ms,
            .max_idle_secs = pool.max_idle_secs,
            .max_lifetime_secs = pool.max_lifetime_secs,
            .health_check_on_borrow = pool.health_check_on_borrow,
            .query_timeout_ms = pool.query_timeout_ms,
        });
    } else {
        opts.min_connections = pool.min_connections;
        opts.max_connections = pool.max_connections;
        opts.max_wait_ms = pool.max_wait_ms;
        opts.max_idle_secs = pool.max_idle_secs;
        opts.max_lifetime_secs = pool.max_lifetime_secs;
        opts.health_check_on_borrow = pool.health_check_on_borrow;
        opts.query_timeout_ms = pool.query_timeout_ms;
    }
    return opts;
}

/// Convenience: options from a full `AppSettings` (uses `.zent_pool`).
pub fn optionsFromSettings(comptime Options: type, settings: zmodu.AppSettings) Options {
    return optionsFromZentPool(Options, settings.zent_pool);
}

/// Refuse `:memory:` before constructing `PooledEnv` (each pool conn = separate DB).
pub fn requireFileSqlite(path: []const u8) error{MemorySqliteNeedsStoreEnv}!void {
    if (zmodu.app_settings.isMemorySqlite(path)) return error.MemorySqliteNeedsStoreEnv;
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
    return PooledEnv(SQLiteDriver, Infos).open(allocator, path, .{
        .min_connections = pool_cfg.min_connections,
        .max_connections = pool_cfg.max_connections,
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
        query_timeout_ms: ?u32 = null,

        pub fn productionRecommended() @This() {
            return .{
                .min_connections = 4,
                .max_connections = 16,
                .max_wait_ms = 2000,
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
        .production_preset = true,
    };
    const opts = optionsFromZentPool(Options, zpool);
    try std.testing.expect(opts.min_connections == 4);
    try std.testing.expect(opts.max_connections == 16);
    try std.testing.expect(opts.max_wait_ms == 2000);
}

test "requireFileSqlite rejects memory path" {
    try std.testing.expectError(error.MemorySqliteNeedsStoreEnv, requireFileSqlite(":memory:"));
    try requireFileSqlite("app.db");
}
