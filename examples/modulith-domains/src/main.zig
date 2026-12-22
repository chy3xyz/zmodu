const std = @import("std");
const shop = @import("modules/shop/module.zig");
const order = @import("modules/shop/trade/order/service.zig");

pub fn main() void {
    std.debug.print("{s} order={d}\n", .{ shop.info.name, order.place() });
}
