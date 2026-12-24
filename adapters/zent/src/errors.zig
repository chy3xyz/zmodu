//! Map zent / driver errors onto `http.respondErr` statuses.
//!
//! Call `installZentErrorMap()` once at startup (before serving). The slice is
//! process-wide and replaces any prior `http.setErrorMap`; compose with
//! `zentErrorMappings()` if the app needs extra entries.
//!
//! Defaults already cover `NotFound` / `Unauthorized` / `ValidationFailed`;
//! this table fills the zent-shaped gaps (privacy, constraints, Modify/Scan
//! misuse, pool capacity).

const std = @import("std");
const zmodu = @import("zmodu");
const http = zmodu.http;

/// Static map: soft-delete / privacy / constraint / Modify·Scan programmer
/// errors → HTTP. Kept as `pub const` so apps can append their own rows.
pub const zent_error_map = [_]http.ErrorMapping{
    // Auth / privacy / policy
    .{ .err = error.PrivacyDenied, .status = 403 },
    .{ .err = error.InterceptFailed, .status = 403 },
    .{ .err = error.Forbidden, .status = 403 },

    // Client / data shape
    .{ .err = error.NotSingular, .status = 409 },
    .{ .err = error.UniqueViolation, .status = 409 },
    .{ .err = error.ForeignKeyViolation, .status = 409 },
    .{ .err = error.OptimisticLockConflict, .status = 409 },
    .{ .err = error.NotNullViolation, .status = 400 },
    .{ .err = error.ImmutableField, .status = 400 },
    .{ .err = error.ValidationFailed, .status = 400 },
    .{ .err = error.NoFieldsToUpdate, .status = 400 },
    .{ .err = error.EmptyAggregate, .status = 404 },
    .{ .err = error.ValueNotSelected, .status = 400 },

    // Modify / Aggregate misuse (programmer error → 500; do not retry)
    .{ .err = error.ModifyRemovedPredicates, .status = 500 },
    .{ .err = error.ModifyFailed, .status = 500 },
    .{ .err = error.AggregateRequiresScan, .status = 500 },
    .{ .err = error.PagedIncompatibleWithModify, .status = 500 },
    .{ .err = error.JoinWithGroupBy, .status = 500 },
    .{ .err = error.MissingColumn, .status = 500 },
    .{ .err = error.GroupByNotSupported, .status = 500 },

    // Capacity / transient (retry or shed)
    .{ .err = error.PoolExhausted, .status = 503 },
    .{ .err = error.PoolWaitTimeout, .status = 503 },
    .{ .err = error.PoolClosed, .status = 503 },
    .{ .err = error.ReplicaUnavailable, .status = 503 },
    .{ .err = error.ShardUnavailable, .status = 503 },
    .{ .err = error.DeadlockDetected, .status = 503 },
    .{ .err = error.SerializationFailure, .status = 503 },
    .{ .err = error.LockTimeout, .status = 503 },
    .{ .err = error.QueryTimeout, .status = 504 },
    .{ .err = error.ClockUnavailable, .status = 503 },
};

/// Slice view of `zent_error_map` for composition (`setErrorMap(my_map)`).
pub fn zentErrorMappings() []const http.ErrorMapping {
    return &zent_error_map;
}

/// Install the zent error map process-wide. Prefer calling once next to
/// `installStdLog` / `productionProfile`.
pub fn installZentErrorMap() void {
    http.setErrorMap(zentErrorMappings());
}

/// Install zent map **plus** comptime `extra` (app-specific rows such as
/// `InvalidQuantity` → 400). `setErrorMap` replaces the whole table — use this
/// instead of calling `setErrorMap` after `installZentErrorMap`.
///
/// ```zig
/// zmodu_zent.installZentErrorMapExtra(&[_]http.ErrorMapping{
///     .{ .err = error.InvalidQuantity, .status = 400 },
/// });
/// ```
/// `extra` must be `*const [N]http.ErrorMapping` (typed array pointer).
pub fn installZentErrorMapExtra(comptime extra: anytype) void {
    const Combined = struct {
        const map = zent_error_map ++ extra.*;
    };
    http.setErrorMap(&Combined.map);
}

test "installZentErrorMapExtra merges app rows" {
    installZentErrorMapExtra(&[_]http.ErrorMapping{
        .{ .err = error.InvalidQuantity, .status = 400 },
    });
    defer http.clearErrorMap();
    const allocator = std.testing.allocator;
    var ctx = try http.Context.init(allocator, .GET, "/");
    defer ctx.deinit();
    try http.respondErr(&ctx, error.InvalidQuantity);
    try std.testing.expectEqual(@as(u16, 400), ctx.status_code);
    try http.respondErr(&ctx, error.PrivacyDenied);
    try std.testing.expectEqual(@as(u16, 403), ctx.status_code);
}

fn statusFor(err: anyerror) ?u16 {
    for (zent_error_map) |m| {
        if (m.err == err) return m.status;
    }
    return null;
}

test "zent error map covers privacy and constraints" {
    try std.testing.expectEqual(@as(?u16, 403), statusFor(error.PrivacyDenied));
    try std.testing.expectEqual(@as(?u16, 409), statusFor(error.UniqueViolation));
    try std.testing.expectEqual(@as(?u16, 409), statusFor(error.NotSingular));
    try std.testing.expectEqual(@as(?u16, 503), statusFor(error.PoolExhausted));
    try std.testing.expectEqual(@as(?u16, 503), statusFor(error.ReplicaUnavailable));
    try std.testing.expectEqual(@as(?u16, 503), statusFor(error.ShardUnavailable));
    try std.testing.expectEqual(@as(?u16, 500), statusFor(error.AggregateRequiresScan));
    try std.testing.expectEqual(@as(?u16, 500), statusFor(error.ModifyRemovedPredicates));
    try std.testing.expect(statusFor(error.NotFound) == null); // built-in respondErr
}

test "installZentErrorMap is callable" {
    installZentErrorMap();
    defer http.clearErrorMap();
    const allocator = std.testing.allocator;
    var ctx = try http.Context.init(allocator, .GET, "/");
    defer ctx.deinit();
    try http.respondErr(&ctx, error.PrivacyDenied);
    try std.testing.expectEqual(@as(u16, 403), ctx.status_code);
}
