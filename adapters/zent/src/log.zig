//! Forward zent `sql_logger.Logger` callbacks to `std.log`.
//!
//! Matches the recipe in `docs/reference/ZENT.md` §6.3 so apps do not
//! re-copy the three closures.

const std = @import("std");
const zent = @import("zent");

fn onQuery(c: zent.sql_logger.LogContext) void {
    std.log.debug("zent query [{s}] {s} ({d}us, {d} rows)", .{
        c.table_name,
        c.sql,
        c.duration_us,
        c.rows_affected,
    });
}

fn onExec(c: zent.sql_logger.LogContext) void {
    std.log.debug("zent exec [{s}] {s} ({d}us, {d} rows)", .{
        c.table_name,
        c.sql,
        c.duration_us,
        c.rows_affected,
    });
}

fn onError(c: zent.sql_logger.LogContext) void {
    std.log.err("zent SQL error [{s}] {s}: {any}", .{
        c.table_name,
        c.sql,
        c.@"error",
    });
}

/// A logger that forwards every callback to `std.log`.
pub fn stdLogLogger() zent.sql_logger.Logger {
    return .{
        .onQuery = onQuery,
        .onExec = onExec,
        .onError = onError,
    };
}

/// Install `stdLogLogger` on an existing generated client.
pub fn installStdLog(comptime infos: []const zent.codegen.graph.TypeInfo, client: *zent.codegen.client.Client(infos)) void {
    zent.codegen.client.SetLogger(infos, client, stdLogLogger());
}

test "stdLogLogger constructs" {
    const logger = stdLogLogger();
    try std.testing.expect(logger.onQuery != null);
    try std.testing.expect(logger.onExec != null);
    try std.testing.expect(logger.onError != null);
}
