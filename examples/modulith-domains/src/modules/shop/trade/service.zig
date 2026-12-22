const catalog = @import("../catalog/service.zig");
const order = @import("order/service.zig");

pub fn summary() i64 {
    return catalog.featured().id + order.place();
}
