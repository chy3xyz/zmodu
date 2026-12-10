//! Preflight helpers for zent clients (no sqlx `queryRows`).

const std = @import("std");
const zmodu = @import("zmodu");

/// Wrap a pointer that implements `ping()` into `Preflight.dbCheck`.
pub fn dbCheckPing(client: anytype) zmodu.Preflight.Check {
    return zmodu.Preflight.dbCheck(client);
}

/// Probe via a custom fn — e.g. zent `Client` one-shot `SELECT 1` without `ping`.
pub fn dbCheckFn(
    ctx: ?*anyopaque,
    probe: *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator) anyerror!void,
) zmodu.Preflight.Check {
    return zmodu.Preflight.dbCheckFn(ctx, probe);
}
