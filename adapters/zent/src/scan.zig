//! HTTP helpers for zent `Query.Scan*` report pages (v0.97.5+).
//!
//! Ownership (do not mix):
//! - `Scan` / `ScanStrict` → `Managed(Row)` + `deinitScanRows` (or `respondScan`)
//! - `ScanIn` / `ScanStrictIn` / `ScanOneIn*` → request/`ArenaAllocator` only
//!   (`arena.deinit()`; never `deinitScanRows`)
//! Prefer `ScanStrict` for Aggregate / Modify report DTOs so a mistyped
//! alias is `error.MissingColumn` instead of a silent zero.

const std = @import("std");
const zmodu = @import("zmodu");
const http = zmodu.http;
const zent = @import("zent");

/// Re-export: free owned DTO strings then the `Scan` list.
pub const deinitScanRows = zent.codegen.deinitScanRows;

/// Free a single `ScanOne` / `ScanOneStrict` row (owned strings).
pub fn freeScanRow(comptime Row: type, allocator: std.mem.Allocator, row: *const Row) void {
    zent.sql_scan.freeDto(Row, allocator, row);
}

/// Respond with a `Scan` / `ScanStrict` page and release it. `rows` must be
/// the `Managed` returned by the query (same allocator the client used).
pub fn respondScan(
    ctx: *http.Context,
    status: u16,
    comptime Row: type,
    rows: *std.array_list.Managed(Row),
) !void {
    defer deinitScanRows(Row, rows);
    try ctx.jsonStruct(status, rows.items);
}

/// Respond with a single `ScanOne` row and free its owned strings via
/// `allocator` (the query / client allocator — not necessarily `ctx.allocator`).
pub fn respondScanOne(
    ctx: *http.Context,
    status: u16,
    comptime Row: type,
    allocator: std.mem.Allocator,
    row: *Row,
) !void {
    defer freeScanRow(Row, allocator, row);
    try ctx.jsonStruct(status, row.*);
}

/// Arena / request-owned `ScanIn` page: respond only (caller owns lifetime).
pub fn respondScanBorrowed(ctx: *http.Context, status: u16, rows: anytype) !void {
    try ctx.jsonStruct(status, rows);
}

test "deinitScanRows is a no-op on empty Managed" {
    const Row = struct { n: i64 = 0 };
    var rows = std.array_list.Managed(Row).init(std.testing.allocator);
    defer deinitScanRows(Row, &rows);
    deinitScanRows(Row, &rows); // second call must stay safe
}

test "respondScan serializes and frees" {
    const allocator = std.testing.allocator;
    const Row = struct { id: i64, name: []const u8 };
    var rows = std.array_list.Managed(Row).init(allocator);
    const name = try allocator.dupe(u8, "x");
    try rows.append(.{ .id = 1, .name = name });

    var ctx = try http.Context.init(allocator, .GET, "/");
    defer ctx.deinit();
    try respondScan(&ctx, 200, Row, &rows);
    try std.testing.expectEqual(@as(u16, 200), ctx.status_code);
    try std.testing.expect(std.mem.indexOf(u8, ctx.response_body.items, "\"id\":1") != null);
    try std.testing.expectEqual(@as(usize, 0), rows.items.len);
}
