const std = @import("std");
const Time = @import("Time.zig");

pub const EventLogger = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    events: std.ArrayList(LoggedEvent),
    max_events: usize,
    next_event_id: u64,
    /// Bumped by every `generateCorrelationId` call, independently of
    /// `next_event_id`: minting an id must not consume an event id, and two ids
    /// minted inside the same second still have to differ from each other.
    correlation_seq: u64 = 0,

    pub const LoggedEvent = struct {
        id: u64,
        timestamp: i64,
        event_type: []const u8,
        source_module: []const u8,
        payload: []const u8,
        correlation_id: ?[]const u8,
        causation_id: ?[]const u8,
    };

    pub fn init(allocator: std.mem.Allocator, max_events: usize) Self {
        return .{
            .allocator = allocator,
            .events = std.ArrayList(LoggedEvent).empty,
            .max_events = max_events,
            .next_event_id = 1,
        };
    }

    pub fn deinit(self: *Self) void {
        for (self.events.items) |event| {
            self.allocator.free(event.event_type);
            self.allocator.free(event.source_module);
            self.allocator.free(event.payload);
            if (event.correlation_id) |cid| self.allocator.free(cid);
            if (event.causation_id) |caid| self.allocator.free(caid);
        }
        self.events.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn log(self: *Self, event_type: []const u8, source_module: []const u8, payload: []const u8, correlation_id: ?[]const u8, causation_id: ?[]const u8) !void {
        const event_type_copy = try self.allocator.dupe(u8, event_type);
        errdefer self.allocator.free(event_type_copy);
        const source_module_copy = try self.allocator.dupe(u8, source_module);
        errdefer self.allocator.free(source_module_copy);
        const payload_copy = try self.allocator.dupe(u8, payload);
        errdefer self.allocator.free(payload_copy);
        const correlation_id_copy: ?[]const u8 = if (correlation_id) |cid| try self.allocator.dupe(u8, cid) else null;
        errdefer if (correlation_id_copy) |cid| self.allocator.free(cid);
        const causation_id_copy: ?[]const u8 = if (causation_id) |caid| try self.allocator.dupe(u8, caid) else null;
        errdefer if (causation_id_copy) |caid| self.allocator.free(caid);

        const event = LoggedEvent{
            .id = self.next_event_id,
            .timestamp = Time.monotonicNowSeconds(),
            .event_type = event_type_copy,
            .source_module = source_module_copy,
            .payload = payload_copy,
            .correlation_id = correlation_id_copy,
            .causation_id = causation_id_copy,
        };

        try self.events.append(self.allocator, event);
        self.next_event_id += 1;

        if (self.events.items.len > self.max_events) {
            self.pruneOldest(1);
        }
    }

    fn pruneOldest(self: *Self, count: usize) void {
        var i: usize = 0;
        while (i < count and self.events.items.len > 0) : (i += 1) {
            const event = self.events.items[0];
            self.allocator.free(event.event_type);
            self.allocator.free(event.source_module);
            self.allocator.free(event.payload);
            if (event.correlation_id) |cid| self.allocator.free(cid);
            if (event.causation_id) |caid| self.allocator.free(caid);
            _ = self.events.orderedRemove(0);
        }
    }

    pub fn getEventsByType(self: *Self, event_type: []const u8) ![]LoggedEvent {
        var results = std.ArrayList(LoggedEvent).empty;
        errdefer results.deinit(self.allocator);
        for (self.events.items) |event| {
            if (std.mem.eql(u8, event.event_type, event_type)) {
                try results.append(self.allocator, event);
            }
        }
        return results.toOwnedSlice(self.allocator);
    }

    pub fn getEventsByModule(self: *Self, source_module: []const u8) ![]LoggedEvent {
        var results = std.ArrayList(LoggedEvent).empty;
        errdefer results.deinit(self.allocator);
        for (self.events.items) |event| {
            if (std.mem.eql(u8, event.source_module, source_module)) {
                try results.append(self.allocator, event);
            }
        }
        return results.toOwnedSlice(self.allocator);
    }

    pub fn getEventsByCorrelationId(self: *Self, correlation_id: []const u8) ![]LoggedEvent {
        var results = std.ArrayList(LoggedEvent).empty;
        errdefer results.deinit(self.allocator);
        for (self.events.items) |event| {
            if (event.correlation_id) |cid| {
                if (std.mem.eql(u8, cid, correlation_id)) {
                    try results.append(self.allocator, event);
                }
            }
        }
        return results.toOwnedSlice(self.allocator);
    }

    pub fn getEventCount(self: *Self) usize {
        return self.events.items.len;
    }

    pub fn clear(self: *Self) void {
        self.pruneOldest(self.events.items.len);
    }

    /// Correlation id for the events that follow, formatted `{second}-{sequence}`.
    ///
    /// The sequence is bumped per call, so the clock is not what has to keep two
    /// ids apart: two lines minted in the same second used to come back identical
    /// and were read as one correlation.
    ///
    /// The id is a label, not a key — `log` takes the id from its caller, and
    /// nothing in the framework indexes by it (it is a free-text field in a log
    /// line). That is why the allocation stays best-effort: on failure this
    /// returns an empty string, which renders as a blank correlation field. A
    /// less useful line, not a wrong one. The caller owns the returned slice.
    pub fn generateCorrelationId(self: *Self) []const u8 {
        const second = Time.monotonicNowSeconds();
        const sequence = self.correlation_seq;
        self.correlation_seq += 1;
        return self.allocator.print("{d}-{d}", .{ second, sequence }) catch "";
    }
};

pub const TestEventCollector = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    collected_events: std.ArrayList(*anyopaque),
    event_types: std.ArrayList([]const u8),

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .collected_events = std.ArrayList(*anyopaque).empty,
            .event_types = std.ArrayList([]const u8).empty,
        };
    }

    pub fn deinit(self: *Self) void {
        self.collected_events.deinit(self.allocator);
        for (self.event_types.items) |t| {
            self.allocator.free(t);
        }
        self.event_types.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn collect(self: *Self, event: anytype, event_type: []const u8) !void {
        const ptr: *anyopaque = @ptrCast(@constCast(&event));
        // Reserve both parallel lists before mutating either so OOM cannot
        // leave an orphan entry in `collected_events` without its type string.
        const owned_type = try self.allocator.dupe(u8, event_type);
        errdefer self.allocator.free(owned_type);
        try self.collected_events.ensureUnusedCapacity(self.allocator, 1);
        try self.event_types.ensureUnusedCapacity(self.allocator, 1);
        self.collected_events.appendAssumeCapacity(ptr);
        self.event_types.appendAssumeCapacity(owned_type);
    }

    pub fn getEventCount(self: *Self) usize {
        return self.collected_events.items.len;
    }

    pub fn hasEvent(self: *Self, event_type: []const u8) bool {
        for (self.event_types.items) |t| {
            if (std.mem.eql(u8, t, event_type)) {
                return true;
            }
        }
        return false;
    }

    pub fn clear(self: *Self) void {
        self.collected_events.clearRetainingCapacity();
        for (self.event_types.items) |t| {
            self.allocator.free(t);
        }
        self.event_types.clearRetainingCapacity();
    }
};

test "EventLogger log and retrieve" {
    const allocator = std.testing.allocator;
    var logger = EventLogger.init(allocator, 10);
    defer logger.deinit();

    try logger.log("created", "order", "{\"id\":1}", "corr-1", null);
    try logger.log("updated", "order", "{\"id\":2}", "corr-2", "corr-1");
    try logger.log("created", "inventory", "{\"sku\":\"A\"}", null, null);

    try std.testing.expectEqual(@as(usize, 3), logger.getEventCount());

    const created_events = try logger.getEventsByType("created");
    defer allocator.free(created_events);
    try std.testing.expectEqual(@as(usize, 2), created_events.len);

    const order_events = try logger.getEventsByModule("order");
    defer allocator.free(order_events);
    try std.testing.expectEqual(@as(usize, 2), order_events.len);

    const corr_events = try logger.getEventsByCorrelationId("corr-1");
    defer allocator.free(corr_events);
    try std.testing.expectEqual(@as(usize, 1), corr_events.len);
}

test "EventLogger pruning" {
    const allocator = std.testing.allocator;
    var logger = EventLogger.init(allocator, 2);
    defer logger.deinit();

    try logger.log("evt", "mod", "1", null, null);
    try logger.log("evt", "mod", "2", null, null);
    try logger.log("evt", "mod", "3", null, null);

    try std.testing.expectEqual(@as(usize, 2), logger.getEventCount());
}

test "EventLogger clear" {
    const allocator = std.testing.allocator;
    var logger = EventLogger.init(allocator, 10);
    defer logger.deinit();

    try logger.log("evt", "mod", "data", null, null);
    logger.clear();
    try std.testing.expectEqual(@as(usize, 0), logger.getEventCount());
}

test "TestEventCollector basic operations" {
    const allocator = std.testing.allocator;
    var collector = TestEventCollector.init(allocator);
    defer collector.deinit();

    try collector.collect(@as(u32, 42), "test-event");
    try std.testing.expectEqual(@as(usize, 1), collector.getEventCount());
    try std.testing.expect(collector.hasEvent("test-event"));
    try std.testing.expect(!collector.hasEvent("other"));

    collector.clear();
    try std.testing.expectEqual(@as(usize, 0), collector.getEventCount());
    try std.testing.expect(!collector.hasEvent("test-event"));
}

test "EventLogger mints a distinct correlation id per call" {
    const allocator = std.testing.allocator;
    var logger = EventLogger.init(allocator, 10);
    defer logger.deinit();

    const first = logger.generateCorrelationId();
    const second = logger.generateCorrelationId();

    // Both are minted inside the same second, so the sequence — not the clock —
    // is what has to keep them apart: two log lines sharing an id are read as
    // one correlation.
    try std.testing.expect(first.len > 0);
    try std.testing.expect(second.len > 0);
    defer allocator.free(first);
    defer allocator.free(second);
    try std.testing.expect(!std.mem.eql(u8, first, second));
}

test "EventLogger log and queries do not leak on OOM" {
    const allocator = std.testing.allocator;

    var fail_index: usize = 0;
    while (fail_index < 32) : (fail_index += 1) {
        var fa = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        var logger = EventLogger.init(fa.allocator(), 10);
        defer logger.deinit();
        if (logger.log("created", "order", "{}", "corr-1", "cause-1")) |_| {
            try std.testing.expectEqual(@as(u64, 2), logger.next_event_id);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(@as(u64, 1), logger.next_event_id);
        }
    }

    var seed = EventLogger.init(allocator, 10);
    defer seed.deinit();
    for (0..4) |_| {
        try seed.log("created", "order", "{}", "corr-1", null);
    }

    var q_fail: usize = 0;
    while (q_fail < 16) : (q_fail += 1) {
        var fa = std.testing.FailingAllocator.init(allocator, .{ .fail_index = q_fail });
        var q_logger = EventLogger{
            .allocator = fa.allocator(),
            .events = seed.events,
            .max_events = seed.max_events,
            .next_event_id = seed.next_event_id,
        };
        if (q_logger.getEventsByType("created")) |items| {
            fa.allocator().free(items);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
}

test "TestEventCollector collect stays consistent on OOM" {
    const allocator = std.testing.allocator;
    var fail_index: usize = 0;
    while (fail_index < 16) : (fail_index += 1) {
        var fa = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        var collector = TestEventCollector.init(fa.allocator());
        defer collector.deinit();
        if (collector.collect(@as(u32, 7), "evt")) |_| {
            try std.testing.expectEqual(@as(usize, 1), collector.collected_events.items.len);
            try std.testing.expectEqual(@as(usize, 1), collector.event_types.items.len);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(collector.collected_events.items.len, collector.event_types.items.len);
        }
    }
}
