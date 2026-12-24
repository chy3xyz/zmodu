//! Message queue facade over pluggable backends — **publish-oriented**, not a
//! full broker client.
//!
//! Positioning: user-facing convenience; **no in-tree consumer**. The
//! framework's own messaging paths are the transactional `outbox` and the typed
//! event buses, so nothing under `src/` constructs a `MessageQueue`.
//!
//! Backend status:
//! - `in_memory` — `publish` + `InMemoryBackend.consume` (per-topic FIFO in
//!   process). Pull is on the backend, not on `Consumer`.
//! - `nats` — **publish only** (forwards to `NatsClient.publish`). Needs a live
//!   NATS server. For subscribe/queue-group delivery use `NatsClient` directly.
//!
//! Redis / Kafka arms were removed: they only returned
//! `error.BackendUnimplemented`. Wire `data.redis` / `KafkaConnector` instead.
//!
//! `Consumer` is a **topic-name registry only**: `subscribe` dupes strings into
//! an ArrayList. There is no poll/recv/delivery loop on any backend. Do not
//! treat `createConsumer` as a working subscriber.

const std = @import("std");
const Nats = @import("Nats.zig");

/// Publish-oriented queue facade (`in_memory` / `nats`). Not a Kafka/Redis client.
pub const MessageQueue = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    backend: QueueBackend,

    pub const Message = struct {
        id: []const u8,
        topic: []const u8,
        payload: []const u8,
        headers: std.StringHashMap([]const u8),
        timestamp: i64,
        delivery_count: u32 = 0,
        priority: u8 = 0,
    };

    pub const QueueBackend = union(enum) {
        in_memory: *InMemoryBackend,
        nats: *NatsBackend,
    };

    /// Producer handle: publishes messages to the queue backend.
    pub const Producer = struct {
        backend: *QueueBackend,

        /// Publishes `msg` through the configured backend.
        pub fn publish(self: *Producer, msg: Message) !void {
            switch (self.backend.*) {
                .in_memory => |backend| try backend.publish(msg),
                .nats => |backend| try backend.publish(msg),
            }
        }
    };

    /// Topic-name registry only — **not** a delivery handle.
    ///
    /// `subscribe` records names for the caller's bookkeeping. It does not talk
    /// to NATS, does not drain `InMemoryBackend`, and exposes no `poll`/`recv`.
    /// Pull from `InMemoryBackend.consume`, or use `NatsClient.subscribe*`.
    pub const Consumer = struct {
        allocator: std.mem.Allocator,
        backend: *QueueBackend,
        topics: std.ArrayList([]const u8),

        pub fn init(allocator: std.mem.Allocator, backend: *QueueBackend) Consumer {
            return .{
                .allocator = allocator,
                .backend = backend,
                .topics = std.ArrayList([]const u8).empty,
            };
        }

        pub fn deinit(self: *Consumer) void {
            for (self.topics.items) |topic| {
                self.allocator.free(topic);
            }
            self.topics.deinit(self.allocator);
            self.* = undefined;
        }

        /// Records `topic` locally. Does not register with the backend.
        pub fn subscribe(self: *Consumer, topic: []const u8) !void {
            const topic_copy = try self.allocator.dupe(u8, topic);
            errdefer self.allocator.free(topic_copy);
            try self.topics.append(self.allocator, topic_copy);
        }
    };

    /// In-memory backend: one FIFO queue (ArrayList) per topic.
    pub const InMemoryBackend = struct {
        allocator: std.mem.Allocator,
        queues: std.StringHashMap(std.ArrayList(Message)),

        pub fn init(allocator: std.mem.Allocator) InMemoryBackend {
            return .{
                .allocator = allocator,
                .queues = std.StringHashMap(std.ArrayList(Message)).init(allocator),
            };
        }

        pub fn deinit(self: *InMemoryBackend) void {
            var iter = self.queues.iterator();
            while (iter.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
                entry.value_ptr.deinit(self.allocator);
            }
            self.queues.deinit();
            self.* = undefined;
        }

        pub fn publish(self: *InMemoryBackend, msg: Message) !void {
            const gop = try self.queues.getOrPut(msg.topic);
            if (!gop.found_existing) {
                const topic_copy = self.allocator.dupe(u8, msg.topic) catch |err| {
                    _ = self.queues.remove(msg.topic);
                    return err;
                };
                gop.key_ptr.* = topic_copy;
                gop.value_ptr.* = std.ArrayList(Message).empty;
            }
            try gop.value_ptr.append(self.allocator, msg);
        }

        pub fn consume(self: *InMemoryBackend, topic: []const u8) !?Message {
            const queue = self.queues.getPtr(topic) orelse return null;
            if (queue.items.len == 0) return null;
            return queue.orderedRemove(0);
        }
    };

    /// NATS publish-only backend (default: localhost:4222).
    ///
    /// No `consume` here — use `Nats.NatsClient.subscribe` / `subscribeGroup`.
    pub const NatsBackend = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        client: Nats.NatsClient,

        pub fn init(allocator: std.mem.Allocator, io: std.Io, config: Nats.NatsConfig) !NatsBackend {
            var client = Nats.NatsClient.init(allocator, io, config);
            errdefer client.deinit();
            try client.connect();
            return .{ .allocator = allocator, .io = io, .client = client };
        }

        pub fn deinit(self: *NatsBackend) void {
            self.client.deinit();
            self.* = undefined;
        }

        pub fn publish(self: *NatsBackend, msg: Message) !void {
            try self.client.publish(msg.topic, msg.payload);
        }
    };

    pub fn init(allocator: std.mem.Allocator, backend: QueueBackend) Self {
        return .{
            .allocator = allocator,
            .backend = backend,
        };
    }

    pub fn createProducer(self: *Self) Producer {
        return .{ .backend = &self.backend };
    }

    /// Returns a topic-name registry. See `Consumer` — not a live subscriber.
    pub fn createConsumer(self: *Self) Consumer {
        return Consumer.init(self.allocator, &self.backend);
    }
};

test "MessageQueue InMemoryBackend publish and consume" {
    const allocator = std.testing.allocator;
    var backend = MessageQueue.InMemoryBackend.init(allocator);
    defer backend.deinit();

    const msg = MessageQueue.Message{
        .id = "msg-1",
        .topic = "orders",
        .payload = "{\"order_id\":123}",
        .headers = std.StringHashMap([]const u8).init(allocator),
        .timestamp = 0,
    };

    try backend.publish(msg);
    const consumed = try backend.consume("orders");
    try std.testing.expect(consumed != null);
    try std.testing.expectEqualStrings("msg-1", consumed.?.id);
    try std.testing.expectEqualStrings("orders", consumed.?.topic);

    const empty = try backend.consume("orders");
    try std.testing.expect(empty == null);
}

test "MessageQueue Producer and Consumer" {
    const allocator = std.testing.allocator;
    var backend = MessageQueue.InMemoryBackend.init(allocator);
    defer backend.deinit();

    var mq = MessageQueue.init(allocator, .{ .in_memory = &backend });
    var producer = mq.createProducer();
    var consumer = mq.createConsumer();
    defer consumer.deinit();

    try consumer.subscribe("events");
    try std.testing.expectEqual(@as(usize, 1), consumer.topics.items.len);
    try std.testing.expectEqualStrings("events", consumer.topics.items[0]);

    const msg = MessageQueue.Message{
        .id = "evt-1",
        .topic = "events",
        .payload = "hello",
        .headers = std.StringHashMap([]const u8).init(allocator),
        .timestamp = 0,
    };

    try producer.publish(msg);
    const consumed = try backend.consume("events");
    try std.testing.expect(consumed != null);
    try std.testing.expectEqualStrings("hello", consumed.?.payload);
}

test "MessageQueue Consumer is a name registry only — no poll/recv/delivery API" {
    // Pin the honesty contract: createConsumer must not grow a fake delivery
    // surface. Pull stays on InMemoryBackend; NATS subscribe stays on NatsClient.
    try std.testing.expect(!@hasDecl(MessageQueue.Consumer, "poll"));
    try std.testing.expect(!@hasDecl(MessageQueue.Consumer, "recv"));
    try std.testing.expect(!@hasDecl(MessageQueue.Consumer, "next"));
    try std.testing.expect(!@hasDecl(MessageQueue.Consumer, "consume"));
    try std.testing.expect(!@hasDecl(MessageQueue.NatsBackend, "consume"));

    const allocator = std.testing.allocator;
    var backend = MessageQueue.InMemoryBackend.init(allocator);
    defer backend.deinit();

    var mq = MessageQueue.init(allocator, .{ .in_memory = &backend });
    var producer = mq.createProducer();
    var consumer = mq.createConsumer();
    defer consumer.deinit();

    try consumer.subscribe("orders");
    try producer.publish(.{
        .id = "m1",
        .topic = "orders",
        .payload = "x",
        .headers = std.StringHashMap([]const u8).init(allocator),
        .timestamp = 1,
    });

    // subscribe did not drain or bind the backend — the message is still there
    // for an explicit backend.consume (the only in-process pull path).
    try std.testing.expectEqual(@as(usize, 1), consumer.topics.items.len);
    const still = try backend.consume("orders");
    try std.testing.expect(still != null);
    try std.testing.expectEqualStrings("m1", still.?.id);
}
