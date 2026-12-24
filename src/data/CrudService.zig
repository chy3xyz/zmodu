//! Generic CRUD service — eliminates the per-module `list/get/create/update/
//! delete` passthrough boilerplate and turns writes into events
//! ("CRUD 即事件源"). Modules only supply persistence (duck-typed
//! `list/get/create/update/delete`) and an optional validate hook.

const std = @import("std");
const event_bus = @import("../core/EventBus.zig");
const result_set = @import("ResultSet.zig");

pub fn CrudEvent(comptime Entity: type) type {
    // Carrier reference to the comptime parameter: on this Zig version a
    // generic whose parameter is only discarded (`_ = Entity;`) is memoized
    // into ONE type for all instantiations — `CrudEvent(A) == CrudEvent(B)` —
    // so type-level isolation between entities silently collapses (same trap
    // as RaftTransport.TransportImpl, see its comment). The decl below keeps
    // each instantiation distinct.
    return union(enum) {
        pub const entity_type: type = Entity;
        created: i64,
        updated: i64,
        deleted: i64,
    };
}

pub fn CrudService(comptime Entity: type, comptime P: type) type {
    return struct {
        const Self = @This();

        persistence: *P,
        event_bus: ?*event_bus.ThreadSafeEventBus(CrudEvent(Entity)) = null,
        /// Optional validation hook called by create/update.
        validate: ?*const fn (Entity) anyerror!void = null,

        pub fn init(p: *P) Self {
            return .{ .persistence = p };
        }

        pub fn setEventBus(self: *Self, bus: *event_bus.ThreadSafeEventBus(CrudEvent(Entity))) void {
            self.event_bus = bus;
        }

        fn publish(self: *Self, e: CrudEvent(Entity)) void {
            if (self.event_bus) |bus| bus.publish(e);
        }

        /// Arena-backed read: items borrow one arena (no per-string copy) —
        /// callers `defer result.deinit(allocator)` once.
        pub fn list(self: *Self, org_id: i64, page: usize, size: usize, sort: ?result_set.SortSpec) !result_set.ResultSet(Entity) {
            return self.persistence.list(org_id, page, size, sort);
        }

        pub fn get(self: *Self, allocator: std.mem.Allocator, org_id: i64, id: i64) !?Entity {
            return self.persistence.get(allocator, org_id, id);
        }

        pub fn create(self: *Self, e: Entity) !i64 {
            if (self.validate) |v| try v(e);
            const id = try self.persistence.create(e);
            self.publish(.{ .created = id });
            return id;
        }

        fn enforceTenantField(comptime field_name: []const u8, e: Entity, org_id: i64) error{TenantMismatch}!Entity {
            var out = e;
            const F = @TypeOf(@field(out, field_name));
            if (F == i64) {
                const cur = @field(out, field_name);
                if (cur != 0 and cur != org_id) return error.TenantMismatch;
                @field(out, field_name) = org_id;
            } else if (F == ?i64) {
                if (@field(out, field_name)) |cur| {
                    if (cur != 0 and cur != org_id) return error.TenantMismatch;
                }
                @field(out, field_name) = org_id;
            }
            return out;
        }

        fn enforceTenant(e: Entity, org_id: i64) error{TenantMismatch}!Entity {
            if (@hasDecl(Entity, "sql_tenant_column")) {
                const col_opt: ?[]const u8 = comptime Entity.sql_tenant_column;
                if (col_opt) |col| {
                    if (@hasField(Entity, col)) {
                        return enforceTenantField(col, e, org_id);
                    }
                }
                return e;
            }
            if (@hasField(Entity, "org_id")) return enforceTenantField("org_id", e, org_id);
            if (@hasField(Entity, "tenant_id")) return enforceTenantField("tenant_id", e, org_id);
            if (@hasField(Entity, "app_id")) return enforceTenantField("app_id", e, org_id);
            return e;
        }

        pub fn update(self: *Self, e: Entity, org_id: i64) !void {
            const scoped = try enforceTenant(e, org_id);
            if (self.validate) |v| try v(scoped);
            try self.persistence.update(scoped, org_id);
            self.publish(.{ .updated = scoped.id });
        }

        pub fn delete(self: *Self, org_id: i64, id: i64) !void {
            try self.persistence.delete(org_id, id);
            self.publish(.{ .deleted = id });
        }
    };
}

// ── tests ─────────────────────────────────────────────────────────────────

const FakeEntity = struct {
    id: i64 = 0,
    org_id: i64 = 0,
    name: []const u8 = "",
};

const FakePersistence = struct {
    created: i64 = 0,
    updated: bool = false,
    last_updated_org_id: i64 = 0,
    deleted: bool = false,

    pub fn list(_: *@This(), _: i64, _: usize, _: usize, _: ?result_set.SortSpec) !result_set.ResultSet(FakeEntity) {
        return result_set.ResultSet(FakeEntity).fromOwned(&[_]FakeEntity{}, null);
    }
    pub fn get(_: *@This(), allocator: std.mem.Allocator, _: i64, id: i64) !?FakeEntity {
        _ = allocator;
        return .{ .id = id };
    }
    pub fn create(self: *@This(), e: FakeEntity) !i64 {
        self.created = e.id;
        return e.id;
    }
    pub fn update(self: *@This(), e: FakeEntity, _: i64) !void {
        self.updated = true;
        self.last_updated_org_id = e.org_id;
    }
    pub fn delete(self: *@This(), _: i64, _: i64) !void {
        self.deleted = true;
    }
};

test "CrudEvent keeps distinct types per entity" {
    // Memoize-trap guard: a generic whose comptime parameter is only
    // discarded collapses into one type on this Zig version, silently
    // merging per-entity bus types. See the comment on CrudEvent.
    try std.testing.expect(CrudEvent(FakeEntity) != CrudEvent(struct { id: i64 }));
}

test "CrudService delegates and publishes events" {
    const allocator = std.testing.allocator;
    var bus = event_bus.ThreadSafeEventBus(CrudEvent(FakeEntity)).init(allocator, std.testing.io);
    defer bus.deinit();
    try bus.subscribe(struct {
        fn h(e: CrudEvent(FakeEntity)) void {
            _ = e;
        }
    }.h);

    var persist = FakePersistence{};
    var svc = CrudService(FakeEntity, FakePersistence).init(&persist);
    svc.setEventBus(&bus);
    const id = try svc.create(.{ .id = 7 });
    try std.testing.expectEqual(@as(i64, 7), id);
    try std.testing.expectEqual(@as(i64, 7), persist.created);
    try svc.update(.{ .id = 7 }, 1);
    try std.testing.expect(persist.updated);
    try std.testing.expectEqual(@as(i64, 1), persist.last_updated_org_id);
    try svc.delete(1, 7);
    try std.testing.expect(persist.deleted);
    try std.testing.expectEqual(@as(usize, 1), bus.subscriberCount());
}

test "CrudService.update rejects cross-tenant entity and pins unset tenant" {
    var persist = FakePersistence{};
    var svc = CrudService(FakeEntity, FakePersistence).init(&persist);

    // Explicit tenant mismatch must fail before touching persistence.
    try std.testing.expectError(error.TenantMismatch, svc.update(.{ .id = 7, .org_id = 99 }, 1));
    try std.testing.expect(!persist.updated);

    // Default (0) org_id on partial DTO is pinned to the authenticated org_id.
    try svc.update(.{ .id = 7, .org_id = 0 }, 42);
    try std.testing.expect(persist.updated);
    try std.testing.expectEqual(@as(i64, 42), persist.last_updated_org_id);

    // Custom sql_tenant_column is honored without disturbing unrelated fields.
    const AppScoped = struct {
        pub const sql_tenant_column: ?[]const u8 = "app_id";
        id: i64 = 0,
        org_id: i64 = 555,
        app_id: i64 = 0,
    };
    const AppPersist = struct {
        last_app_id: i64 = 0,
        pub fn update(self: *@This(), e: AppScoped, _: i64) !void {
            self.last_app_id = e.app_id;
        }
    };
    var app_persist = AppPersist{};
    var app_svc = CrudService(AppScoped, AppPersist).init(&app_persist);
    try std.testing.expectError(error.TenantMismatch, app_svc.update(.{ .id = 1, .app_id = 2 }, 10));
    try app_svc.update(.{ .id = 1, .org_id = 555, .app_id = 0 }, 10);
    try std.testing.expectEqual(@as(i64, 10), app_persist.last_app_id);
}
