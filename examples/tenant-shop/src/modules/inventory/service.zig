const zmodu = @import("zmodu");
const model = @import("model.zig");
const persistence = @import("persistence.zig");

/// Cross-module transaction helpers. Other modules import this file, not persistence.zig.
pub const Tx = persistence.Tx;

pub fn InventoryService(comptime Persistence: type) type {
    return struct {
        const Self = @This();
        persistence: Persistence,

        pub fn init(p: Persistence) Self {
            return .{ .persistence = p };
        }

        pub fn listByTenant(self: *Self, tenant_id: i64) !zmodu.data.sqlx.QueryResult(model.Inventory) {
            return try self.persistence.findByTenant(tenant_id);
        }

        pub fn setQty(self: *Self, tenant_id: i64, product_id: i64, qty: i64) !void {
            const now: i64 = @intCast(zmodu.time.monotonicNowSeconds());
            try self.persistence.upsert(.{
                .id = 0,
                .tenant_id = tenant_id,
                .product_id = product_id,
                .qty = qty,
                .reserved = 0,
                .updated_at = now,
            });
        }
    };
}
