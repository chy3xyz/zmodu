const std = @import("std");
const EventBus = @import("./EventBus.zig").EventBus;

/// Ties one event type to one handler on an `EventBus`.
/// Config is stored as-is; only `async_mode` is read back (and ignored).
pub fn ApplicationModuleListener(comptime EventType: type) type {
    return struct {
        const Self = @This();

        /// Listener options; `async_mode` is informational, the rest are unused.
        pub const Config = struct {
            async_mode: bool = true,
            transactional: bool = false,
            condition: ?[]const u8 = null,
        };

        config: Config,
        handler: *const fn (EventType) anyerror!void,
        event_bus: *EventBus(EventType),
        event_type: EventType,

        pub fn init(
            event_bus: *EventBus(EventType),
            handler: *const fn (EventType) anyerror!void,
            config: Config,
            event_type: EventType,
        ) Self {
            return .{
                .event_bus = event_bus,
                .handler = handler,
                .config = config,
                .event_type = event_type,
            };
        }

        /// Subscribe event
        pub fn subscribe(self: *Self) !void {
            const handler_ptr = self.handler;

            const S = struct {
                var current_handler = std.atomic.Value(usize).init(0);
                fn wrapper(event: EventType, _: *anyopaque) void {
                    const raw = current_handler.load(.acquire);
                    if (raw != 0) {
                        const h: *const fn (EventType) anyerror!void = @ptrFromInt(raw);
                        h(event) catch |err| std.log.err("Event handler failed: {}", .{err});
                    }
                }
            };
            S.current_handler.store(@intFromPtr(handler_ptr), .release);
            _ = self.config.async_mode; // delivery mode is informational

            try self.event_bus.subscribe(self.event_type, S.wrapper);
        }

        /// No-op: this listener implementation never removes its subscription.
        pub fn unsubscribe(self: *Self) void {
            _ = self;
            // Nothing to do: subscribe() has no counterpart here
        }
    };
}

/// Tracks which modules listen to which events, keyed by `module:event`.
/// `getModuleListeners` filters the registry by module name.
pub const ModuleListenerRegistry = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    listeners: std.StringHashMap(ListenerInfo),

    pub const ListenerInfo = struct {
        module_name: []const u8,
        event_type: []const u8,
        handler_ptr: *anyopaque,
        is_async: bool,
    };

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .listeners = std.StringHashMap(ListenerInfo).init(allocator),
        };
    }

    pub fn deinit(self: *Self) void {
        var iter = self.listeners.keyIterator();
        while (iter.next()) |key_ptr| {
            self.allocator.free(key_ptr.*);
        }
        self.listeners.deinit();
        self.* = undefined;
    }

    /// Records a listener under `module_name:event_type`; a repeat overwrites it.
    pub fn registerListener(
        self: *Self,
        module_name: []const u8,
        event_type: []const u8,
        handler: *anyopaque,
        is_async: bool,
    ) !void {
        const key = try self.allocator.print("{s}:{s}", .{ module_name, event_type });
        errdefer self.allocator.free(key);

        const gop = try self.listeners.getOrPut(key);
        if (gop.found_existing) {
            self.allocator.free(key);
        } else {
            gop.key_ptr.* = key;
        }
        gop.value_ptr.* = .{
            .module_name = module_name,
            .event_type = event_type,
            .handler_ptr = handler,
            .is_async = is_async,
        };
    }

    /// Get all module listeners
    pub fn getModuleListeners(self: *Self, module_name: []const u8) !std.ArrayList(ListenerInfo) {
        // Validate input
        if (module_name.len == 0) return error.InvalidModuleName;

        var result = std.ArrayList(ListenerInfo).empty;
        errdefer result.deinit(self.allocator);

        var iter = self.listeners.iterator();
        while (iter.next()) |entry| {
            if (std.mem.eql(u8, entry.value_ptr.module_name, module_name)) {
                try result.append(self.allocator, entry.value_ptr.*);
            }
        }

        return result;
    }
};

test "ApplicationModuleListener subscribes and receives published events" {
    const EventType = enum { order_created, order_cancelled };
    var bus = EventBus(EventType).init(std.testing.allocator);
    defer bus.deinit();
    const State = struct {
        var handled: ?EventType = null;
    };
    const Listener = ApplicationModuleListener(EventType);
    var listener = Listener.init(
        &bus,
        struct {
            fn h(event: EventType) anyerror!void {
                State.handled = event;
            }
        }.h,
        .{ .async_mode = false },
        .order_created,
    );
    try listener.subscribe();

    var payload: u8 = 0;
    bus.publish(.order_created, &payload);
    try std.testing.expectEqual(EventType.order_created, State.handled.?);

    // A different event type does not reach this listener.
    State.handled = null;
    bus.publish(.order_cancelled, &payload);
    try std.testing.expectEqual(@as(?EventType, null), State.handled);
}

/// Fan-out of published events to named externalizers (e.g. a message queue).
/// The first externalizer whose `can_handle` returns true receives the event.
pub const EventExternalization = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    externalizers: std.ArrayList(Externalizer),

    pub const Externalizer = struct {
        name: []const u8,
        can_handle: *const fn ([]const u8) bool,
        externalize: *const fn ([]const u8, []const u8) anyerror!void,
    };

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .externalizers = std.ArrayList(Externalizer).empty,
        };
    }

    pub fn deinit(self: *Self) void {
        self.externalizers.deinit(self.allocator);
        self.* = undefined;
    }

    /// Appends an externalizer to the dispatch list.
    pub fn registerExternalizer(self: *Self, externalizer: Externalizer) !void {
        try self.externalizers.append(self.allocator, externalizer);
    }

    /// Sends the event to the first externalizer that can handle it, else warns.
    pub fn externalize(self: *Self, event_type: []const u8, event_data: []const u8) !void {
        for (self.externalizers.items) |externalizer| {
            if (externalizer.can_handle(event_type)) {
                try externalizer.externalize(event_type, event_data);
                return;
            }
        }

        // No suitable externalizer found
        std.log.warn("No externalizer found for event type: {s}", .{event_type});
    }
};

test "ModuleListenerRegistry owns keys across rehash and duplicate overwrite" {
    const allocator = std.testing.allocator;
    var reg = ModuleListenerRegistry.init(allocator);
    defer reg.deinit();

    var h1: u8 = 1;
    var h2: u8 = 2;

    // Insert enough listeners to force map growth/rehashing of stored keys
    // (previously triggered use-after-free because keys were freed on return).
    const events = [_][]const u8{
        "ev0", "ev1", "ev2",  "ev3",  "ev4",  "ev5",  "ev6",  "ev7",
        "ev8", "ev9", "ev10", "ev11", "ev12", "ev13", "ev14", "ev15",
    };
    for (events) |ev| {
        try reg.registerListener("order", ev, &h1, false);
    }

    // Overwriting an existing key must update value without leaking the new key.
    try reg.registerListener("order", "ev0", &h2, true);

    var found = try reg.getModuleListeners("order");
    defer found.deinit(allocator);
    try std.testing.expectEqual(@as(usize, events.len), found.items.len);

    var saw_updated = false;
    for (found.items) |item| {
        if (std.mem.eql(u8, item.event_type, "ev0")) {
            try std.testing.expectEqual(@as(*anyopaque, &h2), item.handler_ptr);
            try std.testing.expect(item.is_async);
            saw_updated = true;
        }
    }
    try std.testing.expect(saw_updated);
}
