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

// Re-export environment assemblers so apps need one glue import.
pub const StoreEnv = zent.helpers.StoreEnv;
pub const TestEnv = zent.helpers.TestEnv;
pub const PooledEnv = zent.helpers.PooledEnv;
pub const ShardedEnv = zent.helpers.ShardedEnv;

pub const CrudApi = crud.CrudApi;
pub const CrudApiOpts = crud.CrudApiOpts;
pub const TenantSource = crud.TenantSource;

pub const privacyFromCtx = privacy.privacyFromCtx;
pub const PrivacyFromCtxOpts = privacy.PrivacyFromCtxOpts;

pub const respondMasked = json.respondMasked;
pub const maskedArrayJson = json.maskedArrayJson;

pub const stdLogLogger = log.stdLogLogger;
pub const installStdLog = log.installStdLog;

pub const centsToDecimalText = bulk.centsToDecimalText;
pub const setMoneyFields = bulk.setMoneyFields;

test {
    _ = crud;
    _ = privacy;
    _ = json;
    _ = log;
    _ = bulk;
}
