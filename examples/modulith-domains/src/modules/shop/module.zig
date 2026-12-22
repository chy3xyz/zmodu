const zmodu = @import("zmodu");

pub const info = zmodu.api.Module{
    .name = "shop",
    .description = "Shop with catalog and order subdomains",
    .aggregate = &.{"trade"},
    .domains = &.{
        .{
            .name = "catalog",
            .path = "catalog",
            .public = &.{ "service.zig", "model.zig" },
            .owns = &.{"products"},
        },
        .{
            .name = "trade.order",
            .path = "trade/order",
            .public = &.{"service.zig"},
            .allowed = &.{"catalog"},
            .owns = &.{"orders"},
        },
    },
};

pub fn init() !void {}
pub fn deinit() void {}
