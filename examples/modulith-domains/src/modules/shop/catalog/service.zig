const model = @import("model.zig");

pub fn featured() model.Product {
    return .{ .id = 1 };
}
