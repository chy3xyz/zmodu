//! `zmodu_zent` — best-practice adapter for zmodu + zent.
//!
//! Framework core (`zmodu`) stays free of a zent dependency. Apps that want
//! the combo depend on `zmodu`, `zent`, and this package together.
//! Docs: `docs/reference/ZENT.md` § Adapter.

const zent = @import("zent");

pub const crud = @import("crud.zig");
pub const privacy = @import("privacy.zig");
pub const json = @import("json.zig");
pub const log = @import("log.zig");
pub const bulk = @import("bulk.zig");
pub const errors = @import("errors.zig");
pub const scan = @import("scan.zig");
pub const sqlite = @import("sqlite.zig");
pub const pool = @import("pool.zig");
pub const preflight = @import("preflight.zig");
pub const sqlx_bridge = @import("sqlx_bridge.zig");

pub const optionsFromZentPool = pool.optionsFromZentPool;
pub const optionsFromSettings = pool.optionsFromSettings;
pub const requireFileSqlite = pool.requireFileSqlite;
pub const openPooledSqlite = pool.openPooledSqlite;
pub const openPooledSqliteFromSettings = pool.openPooledSqliteFromSettings;
pub const dbCheckPing = preflight.dbCheckPing;
pub const dbCheckFn = preflight.dbCheckFn;
pub const sqlxClient = sqlx_bridge.sqlxClient;
pub const sqlxClientFromPool = sqlx_bridge.sqlxClientFromPool;
pub const sqlxClientFromEnv = sqlx_bridge.sqlxClientFromEnv;
pub const BridgeOptions = sqlx_bridge.BridgeOptions;

// Re-export environment assemblers so apps need one glue import.
pub const StoreEnv = zent.helpers.StoreEnv;
pub const TestEnv = zent.helpers.TestEnv;
pub const PooledEnv = zent.helpers.PooledEnv;
pub const ShardedEnv = zent.helpers.ShardedEnv;

pub const CrudApi = crud.CrudApi;
pub const CrudApiOpts = crud.CrudApiOpts;
pub const TenantSource = crud.TenantSource;

pub const privacyFromCtx = privacy.privacyFromCtx;
pub const withPrivacyFromCtx = privacy.withPrivacyFromCtx;
pub const PrivacyFromCtxOpts = privacy.PrivacyFromCtxOpts;

pub const respondMasked = json.respondMasked;
pub const maskedArrayJson = json.maskedArrayJson;

pub const stdLogLogger = log.stdLogLogger;
pub const installStdLog = log.installStdLog;

pub const centsToDecimalText = bulk.centsToDecimalText;
pub const setMoneyFields = bulk.setMoneyFields;
pub const setMoneyFieldsNamed = bulk.setMoneyFieldsNamed;
pub const MoneyArgs = bulk.MoneyArgs;

pub const installZentErrorMap = errors.installZentErrorMap;
pub const installZentErrorMapExtra = errors.installZentErrorMapExtra;
pub const zentErrorMappings = errors.zentErrorMappings;
pub const zent_error_map = errors.zent_error_map;

pub const deinitScanRows = scan.deinitScanRows;
pub const freeScanRow = scan.freeScanRow;
pub const respondScan = scan.respondScan;
pub const respondScanOne = scan.respondScanOne;
pub const respondScanBorrowed = scan.respondScanBorrowed;

test {
    _ = crud;
    _ = privacy;
    _ = json;
    _ = log;
    _ = bulk;
    _ = errors;
    _ = scan;
    _ = sqlite;
    _ = pool;
    _ = preflight;
    _ = sqlx_bridge;
}
