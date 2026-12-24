const std = @import("std");
const Event = @import("../core/Event.zig").Event;
const ArrayList = std.array_list.Managed;

/// ╔═══════════════════════════════════════════════════════════════╗
/// ║  DEPRECATED API                                                ║
/// ║───────────────────────────────────────────────────────────────║
/// ║  This API will be removed in a future version.                 ║
/// ║  Please use: zmodu.Application.init(...)                     ║
/// ╚═══════════════════════════════════════════════════════════════╝
///
/// Simplified Module interface using VTable pattern
/// Provides runtime polymorphism without circular dependencies
///
/// DEPRECATED: This API is no longer recommended.
/// Use the Application API instead for better type safety and features.
pub const Module = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        name: *const fn (*anyopaque) []const u8,
        init: *const fn (*anyopaque, *anyopaque) anyerror!void,
        start: *const fn (*anyopaque) anyerror!void,
        stop: *const fn (*anyopaque) void,
        dependencies: ?*const fn (*anyopaque) []const []const u8 = null,
        on_event: ?*const fn (*anyopaque, Event) void = null,
    };

    pub fn name(self: Module) []const u8 {
        return self.vtable.name(self.ptr);
    }

    pub fn init(self: Module, app: *anyopaque) !void {
        return self.vtable.init(self.ptr, app);
    }

    pub fn start(self: Module) !void {
        return self.vtable.start(self.ptr);
    }

    pub fn stop(self: Module) void {
        return self.vtable.stop(self.ptr);
    }

    pub fn dependencies(self: Module) []const []const u8 {
        if (self.vtable.dependencies) |dep_fn| {
            return dep_fn(self.ptr);
        }
        return &[_][]const u8{};
    }

    pub fn onEvent(self: Module, event: Event) void {
        if (self.vtable.on_event) |handler| {
            handler(self.ptr, event);
        }
    }
};

/// DEPRECATED: Use zmodu.Application instead
/// Auto-generate Module interface from implementation struct
///
/// This API is deprecated and will be removed in a future version.
pub fn ModuleImpl(comptime T: type) type {
    return struct {
        pub fn interface(ptr: *T) Module {
            const gen = struct {
                pub fn name(ctx: *anyopaque) []const u8 {
                    const self: *T = @ptrCast(@alignCast(ctx));
                    return @call(.auto, T.name, .{self});
                }

                pub fn init(ctx: *anyopaque, app_ctx: *anyopaque) !void {
                    const self: *T = @ptrCast(@alignCast(ctx));
                    if (@hasDecl(T, "init")) {
                        return @call(.auto, T.init, .{ self, app_ctx });
                    }
                }

                pub fn start(ctx: *anyopaque) !void {
                    const self: *T = @ptrCast(@alignCast(ctx));
                    if (@hasDecl(T, "start")) {
                        return @call(.auto, T.start, .{self});
                    }
                }

                pub fn stop(ctx: *anyopaque) void {
                    const self: *T = @ptrCast(@alignCast(ctx));
                    if (@hasDecl(T, "stop")) {
                        @call(.auto, T.stop, .{self});
                    }
                }

                pub fn dependencies(ctx: *anyopaque) []const []const u8 {
                    const self: *T = @ptrCast(@alignCast(ctx));
                    if (@hasDecl(T, "dependencies")) {
                        return @call(.auto, T.dependencies, .{self});
                    }
                    return &[_][]const u8{};
                }

                pub fn on_event(ctx: *anyopaque, evt: Event) void {
                    const self: *T = @ptrCast(@alignCast(ctx));
                    if (@hasDecl(T, "onEvent")) {
                        @call(.auto, T.onEvent, .{ self, evt });
                    }
                }
            };

            const has_deps = @hasDecl(T, "dependencies");
            const has_event = @hasDecl(T, "onEvent");

            return Module{
                .ptr = ptr,
                .vtable = &.{
                    .name = gen.name,
                    .init = gen.init,
                    .start = gen.start,
                    .stop = gen.stop,
                    .dependencies = if (has_deps) gen.dependencies else null,
                    .on_event = if (has_event) gen.on_event else null,
                },
            };
        }
    };
}

/// ╔═══════════════════════════════════════════════════════════════╗
/// ║  DEPRECATED API                                                ║
/// ║───────────────────────────────────────────────────────────────║
/// ║  This API will be removed in a future version.                 ║
/// ║  Please use: zmodu.Application.init(...)                     ║
/// ╚═══════════════════════════════════════════════════════════════╝
///
/// Simplified Application container
///
/// DEPRECATED: This API is no longer recommended.
/// Use the Application API instead for better type safety and features.
pub const App = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    modules: ArrayList(Module),
    state: State,

    pub const State = enum {
        initialized,
        started,
        stopped,
    };

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .modules = ArrayList(Module).init(allocator),
            .state = .initialized,
        };
    }

    pub fn deinit(self: *Self) void {
        if (self.state == .started) {
            self.stop();
        }
        self.modules.deinit();
        self.* = undefined;
    }

    pub fn register(self: *Self, module: Module) !void {
        try self.modules.append(module);
    }

    pub fn start(self: *Self) !void {
        if (self.state == .started) return;

        for (self.modules.items) |mod| {
            try mod.init(self);
        }

        var started_count: usize = 0;
        errdefer {
            var i = started_count;
            while (i > 0) {
                i -= 1;
                self.modules.items[i].stop();
            }
        }

        for (self.modules.items) |mod| {
            try mod.start();
            started_count += 1;
        }

        self.state = .started;
    }

    pub fn stop(self: *Self) void {
        if (self.state != .started) return;

        var i: usize = self.modules.items.len;
        while (i > 0) {
            i -= 1;
            self.modules.items[i].stop();
        }

        self.state = .stopped;
    }

    pub fn publish(self: *Self, event: Event) void {
        for (self.modules.items) |mod| {
            mod.onEvent(event);
        }
    }

    pub fn moduleCount(self: *Self) usize {
        return self.modules.items.len;
    }
};

test "ModuleImpl interface generation" {
    const MockModule = struct {
        pub fn name(self: *@This()) []const u8 {
            _ = self;
            return "mock-module";
        }
        pub fn init(self: *@This(), app: *anyopaque) !void {
            _ = self;
            _ = app;
        }
        pub fn start(self: *@This()) !void {
            _ = self;
        }
        pub fn stop(self: *@This()) void {
            _ = self;
        }
        pub fn dependencies(self: *@This()) []const []const u8 {
            _ = self;
            return &.{"dep1"};
        }
    };

    var mock = MockModule{};
    const module = ModuleImpl(MockModule).interface(&mock);

    try std.testing.expectEqualStrings("mock-module", module.name());
    try std.testing.expectEqual(@as(usize, 1), module.dependencies().len);
    try std.testing.expectEqualStrings("dep1", module.dependencies()[0]);
}

test "App register start stop publish" {
    const allocator = std.testing.allocator;

    const MockModule = struct {
        started: bool = false,
        stopped: bool = false,
        last_event: ?Event = null,

        pub fn name(self: *@This()) []const u8 {
            _ = self;
            return "event-mock";
        }
        pub fn init(self: *@This(), app: *anyopaque) !void {
            _ = app;
            _ = self;
        }
        pub fn start(self: *@This()) !void {
            self.started = true;
        }
        pub fn stop(self: *@This()) void {
            self.stopped = true;
        }
        pub fn onEvent(self: *@This(), evt: Event) void {
            self.last_event = evt;
        }
    };

    var app = App.init(allocator);
    defer app.deinit();

    var mock = MockModule{};
    const module = ModuleImpl(MockModule).interface(&mock);

    try app.register(module);
    try std.testing.expectEqual(@as(usize, 1), app.moduleCount());

    try app.start();
    try std.testing.expect(mock.started);

    const evt = Event{ .module_init = .{ .module_name = "test", .timestamp = 1 } };
    app.publish(evt);
    try std.testing.expect(mock.last_event != null);

    app.stop();
    try std.testing.expect(mock.stopped);
}

test "App start rolls back already-started modules on failure" {
    const allocator = std.testing.allocator;

    const Recorder = struct {
        order: [2]u8 = .{ 0, 0 },
        len: usize = 0,
    };

    const OkModule = struct {
        id: u8,
        rec: *Recorder,
        pub fn name(self: *@This()) []const u8 {
            _ = self;
            return "ok";
        }
        pub fn init(self: *@This(), app_ctx: *anyopaque) !void {
            _ = self;
            _ = app_ctx;
        }
        pub fn start(self: *@This()) !void {
            _ = self;
        }
        pub fn stop(self: *@This()) void {
            self.rec.order[self.rec.len] = self.id;
            self.rec.len += 1;
        }
    };

    const FailModule = struct {
        stopped: bool = false,
        pub fn name(self: *@This()) []const u8 {
            _ = self;
            return "fail";
        }
        pub fn init(self: *@This(), app_ctx: *anyopaque) !void {
            _ = self;
            _ = app_ctx;
        }
        pub fn start(self: *@This()) !void {
            _ = self;
            return error.StartFailed;
        }
        pub fn stop(self: *@This()) void {
            self.stopped = true;
        }
    };

    var rec = Recorder{};
    var m1 = OkModule{ .id = 1, .rec = &rec };
    var m2 = OkModule{ .id = 2, .rec = &rec };
    var m3 = FailModule{};

    var app = App.init(allocator);
    defer app.deinit();
    try app.register(ModuleImpl(OkModule).interface(&m1));
    try app.register(ModuleImpl(OkModule).interface(&m2));
    try app.register(ModuleImpl(FailModule).interface(&m3));

    try std.testing.expectError(error.StartFailed, app.start());
    try std.testing.expectEqual(App.State.initialized, app.state);
    try std.testing.expectEqual(@as(usize, 2), rec.len);
    try std.testing.expectEqual(@as(u8, 2), rec.order[0]);
    try std.testing.expectEqual(@as(u8, 1), rec.order[1]);
    try std.testing.expect(!m3.stopped);
}
