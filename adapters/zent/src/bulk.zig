//! BulkInsert helpers for exact-money columns.
//!
//! `field.Decimal` is NOT NULL with no column default, and BulkInsert only
//! writes fields the caller `setFieldValue`s — omitting `price` yields
//! `error.NotNullViolation` at Save/SaveOrUpdate. Always set cents + decimal
//! text together.
//!
//! `setFieldValue` takes a **comptime** field name, so helpers bake the
//! column names in as comptime parameters (defaults: `price_cents` / `price`).

const std = @import("std");

/// Format integer cents as decimal text (`100` → `"1.00"`, `-5` → `"-0.05"`).
/// Caller owns the returned slice.
pub fn centsToDecimalText(allocator: std.mem.Allocator, cents: i64) ![]u8 {
    const neg = cents < 0;
    const abs: u64 = @abs(cents);
    const whole = abs / 100;
    const frac = abs % 100;
    if (neg) {
        return try allocator.print("-{d}.{d:0>2}", .{ whole, frac });
    }
    return try allocator.print("{d}.{d:0>2}", .{ whole, frac });
}

pub const MoneyArgs = struct {
    cents: i64,
    /// Exact decimal text. When null, derived from `cents` on `scratch`.
    price: ?[]const u8 = null,
};

/// Set `price_cents` + `price` on a Create / BulkInsert builder.
pub fn setMoneyFields(b: anytype, scratch: std.mem.Allocator, args: MoneyArgs) !void {
    try setMoneyFieldsNamed("price_cents", "price", b, scratch, args);
}

/// Same as `setMoneyFields` with custom comptime column names.
pub fn setMoneyFieldsNamed(
    comptime cents_field: []const u8,
    comptime decimal_field: []const u8,
    b: anytype,
    scratch: std.mem.Allocator,
    args: MoneyArgs,
) !void {
    _ = try b.setFieldValue(cents_field, args.cents);
    if (args.price) |p| {
        _ = try b.setFieldValue(decimal_field, p);
    } else {
        const text = try centsToDecimalText(scratch, args.cents);
        defer scratch.free(text);
        _ = try b.setFieldValue(decimal_field, text);
    }
}

test "centsToDecimalText formats" {
    const a = std.testing.allocator;
    const p = try centsToDecimalText(a, 100);
    defer a.free(p);
    try std.testing.expectEqualStrings("1.00", p);

    const z = try centsToDecimalText(a, 0);
    defer a.free(z);
    try std.testing.expectEqualStrings("0.00", z);

    const n = try centsToDecimalText(a, -5);
    defer a.free(n);
    try std.testing.expectEqualStrings("-0.05", n);

    const big = try centsToDecimalText(a, 1999);
    defer a.free(big);
    try std.testing.expectEqualStrings("19.99", big);
}

test "centsToDecimalText handles minInt(i64) without overflow" {
    const a = std.testing.allocator;
    const min_str = try centsToDecimalText(a, std.math.minInt(i64));
    defer a.free(min_str);
    try std.testing.expectEqualStrings("-92233720368547758.08", min_str);
}
