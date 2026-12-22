const catalog = @import("../../catalog/service.zig");

pub fn place() i64 {
    return catalog.featured().id;
}
