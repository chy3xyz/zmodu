const std = @import("std");

const ServiceWrapper = struct {
    ptr: *anyopaque,
    type_name: []const u8,
    type_hash: u64, // Add type hash for runtime validation
    /// true → the container destroys the instance on remove/deinit
    /// (instance must come from `allocator.create`); false → borrowed,
    /// only the wrapper is freed.
    owned: bool,
    vtable: *const VTable,

    const VTable = struct {
        destroy: *const fn (*anyopaque, std.mem.Allocator) void,
    };

    fn create(comptime T: type, instance: *T, allocator: std.mem.Allocator, owned: bool) !*ServiceWrapper {
        const type_name = @typeName(T);
        const wrapper = try allocator.create(ServiceWrapper);
        errdefer allocator.destroy(wrapper);
        wrapper.* = .{
            .ptr = instance,
            .type_name = try allocator.dupe(u8, type_name),
            .type_hash = comptime std.hash.Crc32.hash(type_name), // Compile-time type hash calculation
            .owned = owned,
            .vtable = &comptime VTable{
                .destroy = struct {
                    fn destroy(service_ptr: *anyopaque, alloc: std.mem.Allocator) void {
                        const typed_ptr: *T = @ptrCast(@alignCast(service_ptr));
                        alloc.destroy(typed_ptr);
                    }
                }.destroy,
            },
        };
        return wrapper;
    }

    fn destroy(self: *ServiceWrapper, allocator: std.mem.Allocator) void {
        allocator.free(self.type_name);
        if (self.owned) self.vtable.destroy(self.ptr, allocator);
        allocator.destroy(self);
    }
};

pub const Container = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    services: std.StringHashMap(*ServiceWrapper),
    deinitialized: bool = false,
    /// Once frozen, register/remove are rejected and `get` is a lock-free
    /// read — safe for concurrent handlers because the map never mutates.
    /// Application freezes its container after all modules have started.
    frozen: bool = false,

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .services = std.StringHashMap(*ServiceWrapper).init(allocator),
        };
    }

    pub fn deinit(self: *Self) void {
        self.deinitialized = true;
        var iter = self.services.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.destroy(self.allocator);
        }
        self.services.deinit();
        self.* = undefined;
    }

    /// Freeze the container: further registration is rejected with
    /// `error.ContainerFrozen`. Call once the startup wiring is complete.
    pub fn freeze(self: *Self) void {
        self.frozen = true;
    }

    /// Register an owned service — the container destroys `instance` (which
    /// must come from `allocator.create`) on remove/deinit.
    pub fn register(self: *Self, comptime T: type, name: []const u8, instance: *T) !void {
        if (self.frozen) return error.ContainerFrozen;
        const wrapper = try ServiceWrapper.create(T, instance, self.allocator, true);
        errdefer wrapper.destroy(self.allocator);
        const gop = try self.services.getOrPut(name);
        if (gop.found_existing) {
            gop.value_ptr.*.destroy(self.allocator);
        } else {
            gop.key_ptr.* = self.allocator.dupe(u8, name) catch |err| {
                self.services.removeByPtr(gop.key_ptr);
                return err;
            };
        }
        gop.value_ptr.* = wrapper;
    }

    /// Register a borrowed service (stack-allocated or externally owned
    /// instance). The container never destroys it; the caller must outlive
    /// the container.
    pub fn registerBorrowed(self: *Self, comptime T: type, name: []const u8, instance: *T) !void {
        if (self.frozen) return error.ContainerFrozen;
        const wrapper = try ServiceWrapper.create(T, instance, self.allocator, false);
        errdefer wrapper.destroy(self.allocator);
        const gop = try self.services.getOrPut(name);
        if (gop.found_existing) {
            gop.value_ptr.*.destroy(self.allocator);
        } else {
            gop.key_ptr.* = self.allocator.dupe(u8, name) catch |err| {
                self.services.removeByPtr(gop.key_ptr);
                return err;
            };
        }
        gop.value_ptr.* = wrapper;
    }

    /// Returns null if deinitialized or service not found.
    pub fn get(self: *Self, comptime T: type, name: []const u8) ?*T {
        if (self.deinitialized) return null;
        const wrapper = self.services.get(name) orelse return null;
        const expected_type = @typeName(T);
        const expected_hash = comptime std.hash.Crc32.hash(expected_type);

        // Fast path: O(1) hash comparison
        if (wrapper.type_hash != expected_hash) {
            std.log.warn("Type mismatch for service '{s}': expected {s}, got {s}", .{
                name,
                expected_type,
                wrapper.type_name,
            });
            return null;
        }

        // Slow path: verify no hash collision
        if (!std.mem.eql(u8, wrapper.type_name, expected_type)) {
            std.log.warn("Type mismatch for service '{s}': expected {s}, got {s}", .{
                name,
                expected_type,
                wrapper.type_name,
            });
            return null;
        }

        return @ptrCast(@alignCast(wrapper.ptr));
    }

    /// Comptime-optimized get for known service names
    /// Eliminates runtime string comparison when name is comptime-known
    pub fn getComptime(self: *Self, comptime T: type, comptime name: []const u8) ?*T {
        if (self.deinitialized) return null;
        const wrapper = self.services.get(name) orelse return null;
        const expected_type = @typeName(T);
        // In comptime context, this comparison may be optimized away
        if (!std.mem.eql(u8, wrapper.type_name, expected_type)) {
            std.log.warn("Type mismatch for service '{s}': expected {s}, got {s}", .{
                name,
                expected_type,
                wrapper.type_name,
            });
            return null;
        }
        return @ptrCast(@alignCast(wrapper.ptr));
    }

    pub fn contains(self: *Self, name: []const u8) bool {
        return self.services.contains(name);
    }

    pub fn remove(self: *Self, name: []const u8) void {
        if (self.frozen) {
            std.log.warn("Container is frozen; ignoring remove('{s}')", .{name});
            return;
        }
        if (self.services.fetchRemove(name)) |kv| {
            self.allocator.free(kv.key);
            kv.value.destroy(self.allocator);
        }
    }

    pub fn serviceCount(self: *Self) usize {
        return self.services.count();
    }
};

pub const ScopedContainer = struct {
    const Self = @This();

    parent: ?*Container,
    local: Container,
    scope_name: []const u8,

    pub fn init(allocator: std.mem.Allocator, scope_name: []const u8, parent: ?*Container) Self {
        return .{
            .parent = parent,
            .local = Container.init(allocator),
            .scope_name = scope_name,
        };
    }

    pub fn deinit(self: *Self) void {
        self.local.deinit();
        self.* = undefined;
    }

    pub fn register(self: *Self, comptime T: type, name: []const u8, instance: *T) !void {
        try self.local.register(T, name, instance);
    }

    /// Register a borrowed service in this scope — the scope never destroys it.
    /// Use it for stack-allocated or externally owned per-request objects:
    /// handing such a pointer to `register` would make `deinit` free memory the
    /// scope does not own.
    pub fn registerBorrowed(self: *Self, comptime T: type, name: []const u8, instance: *T) !void {
        try self.local.registerBorrowed(T, name, instance);
    }

    pub fn get(self: *Self, comptime T: type, name: []const u8) ?*T {
        if (self.local.get(T, name)) |svc| {
            return svc;
        }
        if (self.parent) |parent| {
            return parent.get(T, name);
        }
        return null;
    }

    pub fn contains(self: *Self, name: []const u8) bool {
        return self.local.contains(name) or (self.parent != null and self.parent.?.contains(name));
    }

    /// Drop **this scope's own** registration; the parent is never reached.
    /// A scope that unregistered a shared service would leave every other reader
    /// of the parent container holding a destroyed service, so the fall-through
    /// that `get`/`contains` have is intentionally absent here.
    pub fn remove(self: *Self, name: []const u8) void {
        self.local.remove(name);
    }

    /// Number of services registered **in this scope**, excluding the parent's.
    /// Counting across the parent (or a chain of scopes) is ill-defined: the same
    /// name can be registered at both levels and would then count twice, while
    /// the parent's count can change under a scope that does not own it.
    pub fn serviceCount(self: *Self) usize {
        return self.local.serviceCount();
    }
};

test "Container register get remove" {
    const allocator = std.testing.allocator;

    var container = Container.init(allocator);
    defer container.deinit();

    const DbType = struct {
        connected: bool = true,
    };
    const db = try allocator.create(DbType);
    db.* = .{ .connected = true };

    try container.register(DbType, "database", db);
    try std.testing.expect(container.contains("database"));
    try std.testing.expectEqual(@as(usize, 1), container.serviceCount());

    const retrieved = container.get(DbType, "database").?;
    try std.testing.expect(retrieved.connected);

    container.remove("database");
    try std.testing.expect(!container.contains("database"));
    try std.testing.expectEqual(@as(usize, 0), container.serviceCount());
}

test "Container type mismatch returns null" {
    const allocator = std.testing.allocator;

    var container = Container.init(allocator);
    defer container.deinit();

    const DbType = struct { id: i32 = 1 };
    const db = try allocator.create(DbType);
    db.* = .{ .id = 1 };
    try container.register(DbType, "db", db);

    const wrong_type = container.get(i32, "db");
    try std.testing.expect(wrong_type == null);
}

test "ScopedContainer parent resolution" {
    const allocator = std.testing.allocator;

    var parent = Container.init(allocator);
    defer parent.deinit();

    var scoped = ScopedContainer.init(allocator, "request", &parent);
    defer scoped.deinit();

    const SvcType = struct { value: i32 = 10 };
    const svc = try allocator.create(SvcType);
    svc.* = .{ .value = 10 };
    try parent.register(SvcType, "svc", svc);

    try std.testing.expect(scoped.contains("svc"));
    const retrieved = scoped.get(SvcType, "svc").?;
    try std.testing.expectEqual(@as(i32, 10), retrieved.value);
}

test "Container freeze rejects further registration" {
    const allocator = std.testing.allocator;

    var container = Container.init(allocator);
    defer container.deinit();

    const SvcType = struct { id: i32 = 1 };
    const svc = try allocator.create(SvcType);
    svc.* = .{};
    try container.register(SvcType, "svc", svc);
    container.freeze();

    const svc2 = try allocator.create(SvcType);
    defer allocator.destroy(svc2);
    try std.testing.expectError(error.ContainerFrozen, container.register(SvcType, "svc2", svc2));
    try std.testing.expectError(error.ContainerFrozen, container.registerBorrowed(SvcType, "svc2", svc2));

    // Reads still work after freeze
    try std.testing.expect(container.get(SvcType, "svc") != null);
    container.remove("svc"); // no-op while frozen
    try std.testing.expect(container.contains("svc"));
}

test "Container registerBorrowed does not destroy the instance" {
    const allocator = std.testing.allocator;

    var borrowed_instance: i64 = 7; // stack-allocated: would be UB if container destroyed it
    var container = Container.init(allocator);
    try container.registerBorrowed(i64, "n", &borrowed_instance);
    try std.testing.expectEqual(@as(i64, 7), container.get(i64, "n").?.*);
    container.deinit(); // must only free the wrapper
    try std.testing.expectEqual(@as(i64, 7), borrowed_instance);
}

test "ScopedContainer remove and serviceCount stay local" {
    const allocator = std.testing.allocator;

    var parent = Container.init(allocator);
    defer parent.deinit();

    var scoped = ScopedContainer.init(allocator, "request", &parent);
    defer scoped.deinit();

    const SvcType = struct { value: i32 = 0 };

    const parent_svc = try allocator.create(SvcType);
    parent_svc.* = .{ .value = 100 };
    try parent.register(SvcType, "shared", parent_svc);

    const local_svc = try allocator.create(SvcType);
    local_svc.* = .{ .value = 7 };
    try scoped.register(SvcType, "local", local_svc);

    // Same name at both levels: the scope's registration wins for resolution
    // and is counted once, by the scope.
    const shadow_svc = try allocator.create(SvcType);
    shadow_svc.* = .{ .value = 8 };
    try scoped.register(SvcType, "shared", shadow_svc);
    try std.testing.expectEqual(@as(i32, 8), scoped.get(SvcType, "shared").?.value);

    try std.testing.expectEqual(@as(usize, 2), scoped.serviceCount());
    try std.testing.expectEqual(@as(usize, 1), parent.serviceCount());

    scoped.remove("shared");
    try std.testing.expectEqual(@as(usize, 1), scoped.serviceCount());
    // Removing is local-only: the parent's service survived, and the name now
    // resolves back through the fall-through.
    try std.testing.expect(parent.contains("shared"));
    try std.testing.expectEqual(@as(i32, 100), scoped.get(SvcType, "shared").?.value);
    try std.testing.expectEqual(@as(i32, 100), parent.get(SvcType, "shared").?.value);

    // A name the scope never registered is a no-op, not a parent removal.
    scoped.remove("shared");
    try std.testing.expectEqual(@as(i32, 100), scoped.get(SvcType, "shared").?.value);
}

test "ScopedContainer registerBorrowed does not destroy the instance" {
    const allocator = std.testing.allocator;

    var borrowed: i64 = 42; // stack-allocated: destroying it would be UB
    var scoped = ScopedContainer.init(allocator, "request", null);
    defer scoped.deinit();

    try scoped.registerBorrowed(i64, "n", &borrowed);
    try std.testing.expectEqual(@as(i64, 42), scoped.get(i64, "n").?.*);
    try std.testing.expect(scoped.contains("n"));
    try std.testing.expectEqual(@as(usize, 1), scoped.serviceCount());

    scoped.remove("n");
    try std.testing.expectEqual(@as(usize, 0), scoped.serviceCount());
    try std.testing.expectEqual(@as(i64, 42), borrowed);
}

test "Container register overwrite destroys previous owned service without leak" {
    const allocator = std.testing.allocator;
    var container = Container.init(allocator);
    defer container.deinit();

    const Svc = struct { v: i32 };
    const first = try allocator.create(Svc);
    first.* = .{ .v = 1 };
    try container.register(Svc, "svc", first);

    const second = try allocator.create(Svc);
    second.* = .{ .v = 2 };
    try container.register(Svc, "svc", second);

    try std.testing.expectEqual(@as(usize, 1), container.serviceCount());
    try std.testing.expectEqual(@as(i32, 2), container.get(Svc, "svc").?.v);
}

test "Container owns key copies after caller frees dynamic name" {
    const allocator = std.testing.allocator;
    var container = Container.init(allocator);
    defer container.deinit();

    var val: u64 = 99;
    {
        const dyn_name = try allocator.dupe(u8, "ephemeral-service-key");
        defer allocator.free(dyn_name);
        try container.registerBorrowed(u64, dyn_name, &val);
    }
    try std.testing.expectEqual(@as(u64, 99), container.get(u64, "ephemeral-service-key").?.*);
    container.remove("ephemeral-service-key");
    try std.testing.expect(!container.contains("ephemeral-service-key"));
}
