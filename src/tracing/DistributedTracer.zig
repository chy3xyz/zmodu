const std = @import("std");
const Time = @import("../core/Time.zig");

var prng_seed = std.atomic.Value(u64).init(0);

/// Distributed tracer
pub const DistributedTracer = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    io: std.Io,
    tracer_name: []const u8,
    service_name: []const u8,
    active_spans: std.ArrayList(*Span),

    pub const TraceId = struct {
        high: u64,
        low: u64,

        pub fn generate() TraceId {
            return .{
                .high = blk: {
                    var prng = std.Random.DefaultPrng.init(prng_seed.fetchAdd(1, .monotonic));
                    break :blk prng.random().int(u64);
                },
                .low = blk: {
                    var prng = std.Random.DefaultPrng.init(prng_seed.fetchAdd(1, .monotonic));
                    break :blk prng.random().int(u64);
                },
            };
        }

        pub fn toString(self: TraceId, allocator: std.mem.Allocator) ![]const u8 {
            return allocator.print("{x:016}{x:016}", .{ self.high, self.low });
        }
    };

    pub const SpanId = struct {
        id: u64,

        pub fn generate() SpanId {
            return .{ .id = blk: {
                var prng = std.Random.DefaultPrng.init(prng_seed.fetchAdd(1, .monotonic));
                break :blk prng.random().int(u64);
            } };
        }

        pub fn toString(self: SpanId, allocator: std.mem.Allocator) ![]const u8 {
            return allocator.print("{x:016}", .{self.id});
        }
    };

    pub const Span = struct {
        io: std.Io,
        trace_id: TraceId,
        span_id: SpanId,
        parent_span_id: ?SpanId,
        name: []const u8,
        /// Monotonic ns — duration / relative timing only (#26).
        start_time: i64,
        end_time: ?i64,
        /// Unix-epoch ns for OTLP `startTimeUnixNano` (#26).
        start_time_unix_ns: i64,
        end_time_unix_ns: ?i64,
        attributes: std.StringHashMap([]const u8),
        events: std.ArrayList(SpanEvent),
        status: SpanStatus,

        pub const SpanEvent = struct {
            name: []const u8,
            /// Monotonic ns (duration-relative).
            timestamp: i64,
            /// Unix-epoch ns for OTLP event `timeUnixNano`.
            timestamp_unix_ns: i64,
            attributes: std.StringHashMap([]const u8),
        };

        pub const SpanStatus = enum {
            UNSET,
            OK,
            ERROR,
        };

        pub fn init(allocator: std.mem.Allocator, io: std.Io, trace_id: TraceId, span_id: SpanId, parent_span_id: ?SpanId, name: []const u8) !Span {
            return .{
                .io = io,
                .trace_id = trace_id,
                .span_id = span_id,
                .parent_span_id = parent_span_id,
                .name = try allocator.dupe(u8, name),
                .start_time = Time.monotonicNow(),
                .end_time = null,
                .start_time_unix_ns = Time.wallClockNanoseconds(io),
                .end_time_unix_ns = null,
                .attributes = std.StringHashMap([]const u8).init(allocator),
                .events = std.ArrayList(SpanEvent).empty,
                .status = .UNSET,
            };
        }

        pub fn deinit(self: *Span, allocator: std.mem.Allocator) void {
            allocator.free(self.name);
            var iter = self.attributes.iterator();
            while (iter.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                allocator.free(entry.value_ptr.*);
            }
            self.attributes.deinit();

            for (self.events.items) |*event| {
                allocator.free(event.name);
                var attr_iter = event.attributes.iterator();
                while (attr_iter.next()) |entry| {
                    allocator.free(entry.key_ptr.*);
                    allocator.free(entry.value_ptr.*);
                }
                event.attributes.deinit();
            }
            self.events.deinit(allocator);
            self.* = undefined;
        }

        pub fn setAttribute(self: *Span, allocator: std.mem.Allocator, key: []const u8, value: []const u8) !void {
            const key_copy = try allocator.dupe(u8, key);
            const value_copy = try allocator.dupe(u8, value);
            try self.attributes.put(key_copy, value_copy);
        }

        pub fn addEvent(self: *Span, allocator: std.mem.Allocator, name: []const u8) !void {
            try self.events.append(allocator, .{
                .name = try allocator.dupe(u8, name),
                .timestamp = Time.monotonicNow(),
                .timestamp_unix_ns = Time.wallClockNanoseconds(self.io),
                .attributes = std.StringHashMap([]const u8).init(allocator),
            });
        }

        pub fn end(self: *Span) void {
            self.end_time = Time.monotonicNow();
            self.end_time_unix_ns = Time.wallClockNanoseconds(self.io);
        }
    };

    pub fn init(allocator: std.mem.Allocator, tracer_name: []const u8, service_name: []const u8, io: std.Io) !Self {
        const tracer_copy = try allocator.dupe(u8, tracer_name);
        errdefer allocator.free(tracer_copy);
        const service_copy = try allocator.dupe(u8, service_name);
        errdefer allocator.free(service_copy);
        return .{
            .allocator = allocator,
            .io = io,
            .tracer_name = tracer_copy,
            .service_name = service_copy,
            .active_spans = std.ArrayList(*Span).empty,
        };
    }

    pub fn deinit(self: *Self) void {
        self.allocator.free(self.tracer_name);
        self.allocator.free(self.service_name);

        for (self.active_spans.items) |span| {
            span.deinit(self.allocator);
            self.allocator.destroy(span);
        }
        self.active_spans.deinit(self.allocator);
        self.* = undefined;
    }

    /// Create new trace
    pub fn startTrace(self: *Self, span_name: []const u8) !*Span {
        const trace_id = TraceId.generate();
        const span_id = SpanId.generate();

        const span = try self.allocator.create(Span);
        span.* = try Span.init(self.allocator, self.io, trace_id, span_id, null, span_name);

        try self.active_spans.append(self.allocator, span);
        return span;
    }

    /// Create child span
    pub fn startSpan(self: *Self, parent: *Span, span_name: []const u8) !*Span {
        const span_id = SpanId.generate();

        const span = try self.allocator.create(Span);
        span.* = try Span.init(self.allocator, self.io, parent.trace_id, span_id, parent.span_id, span_name);

        try self.active_spans.append(self.allocator, span);
        return span;
    }

    /// End span
    pub fn endSpan(self: *Self, span: *Span) void {
        span.end();
        // Remove from active list
        for (self.active_spans.items, 0..) |s, i| {
            if (s == span) {
                _ = self.active_spans.orderedRemove(i);
                break;
            }
        }
    }

    /// Export as Jaeger format
    pub fn exportJaeger(_self: *Self, span: *Span, allocator: std.mem.Allocator) ![]const u8 {
        _ = _self;
        var buf = std.ArrayList(u8).empty;

        const trace_id_str = try span.trace_id.toString(allocator);
        defer allocator.free(trace_id_str);
        const span_id_str = try span.span_id.toString(allocator);
        defer allocator.free(span_id_str);

        try buf.appendSlice(allocator, "{");
        try buf.print(allocator, "\"traceID\":\"{s}\",", .{trace_id_str});
        try buf.print(allocator, "\"spanID\":\"{s}\",", .{span_id_str});
        if (span.parent_span_id) |parent| {
            const parent_id_str = try parent.toString(allocator);
            defer allocator.free(parent_id_str);
            try buf.print(allocator, "\"parentSpanID\":\"{s}\",", .{parent_id_str});
        }
        try buf.print(allocator, "\"operationName\":\"{s}\",", .{span.name});
        try buf.print(allocator, "\"startTime\":{d},", .{span.start_time});
        try buf.print(allocator, "\"duration\":{d},", .{if (span.end_time) |et| et - span.start_time else 0});
        try buf.appendSlice(allocator, "\"tags\":[");

        var first = true;
        var iter = span.attributes.iterator();
        while (iter.next()) |entry| {
            if (!first) try buf.appendSlice(allocator, ",");
            first = false;
            try buf.print(allocator, "{{\"key\":\"{s}\",\"value\":\"{s}\"}}", .{ entry.key_ptr.*, entry.value_ptr.* });
        }

        try buf.appendSlice(allocator, "]}");
        return buf.toOwnedSlice(allocator);
    }

    /// Export as Zipkin format
    pub fn exportZipkin(self: *Self, span: *Span, allocator: std.mem.Allocator) ![]const u8 {
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(allocator);

        const trace_id_str = try span.trace_id.toString(allocator);
        defer allocator.free(trace_id_str);
        const span_id_str = try span.span_id.toString(allocator);
        defer allocator.free(span_id_str);

        try buf.appendSlice(allocator, "[");
        try buf.appendSlice(allocator, "{");
        try buf.print(allocator, "\"traceId\":\"{s}\",", .{trace_id_str});
        try buf.print(allocator, "\"id\":\"{s}\",", .{span_id_str});
        try buf.print(allocator, "\"name\":\"{s}\",", .{span.name});
        try buf.print(allocator, "\"timestamp\":{d},", .{@divFloor(span.start_time, 1000)});
        if (span.end_time) |et| {
            try buf.print(allocator, "\"duration\":{d},", .{@divFloor(et - span.start_time, 1000)});
        }
        try buf.print(allocator, "\"localEndpoint\":{{\"serviceName\":\"{s}\"}}", .{self.service_name});
        try buf.appendSlice(allocator, "}");
        try buf.appendSlice(allocator, "]");

        return buf.toOwnedSlice(allocator);
    }

    /// Propagate context (cross-service calls)
    pub fn injectContext(self: *Self, span: *Span, headers: *std.StringHashMap([]const u8)) !void {
        const trace_id_str = try span.trace_id.toString(self.allocator);
        defer self.allocator.free(trace_id_str);

        const span_id_str = try span.span_id.toString(self.allocator);
        defer self.allocator.free(span_id_str);

        try headers.put("x-trace-id", trace_id_str);
        try headers.put("x-span-id", span_id_str);
    }

    /// Extract context (from inbound request)
    pub fn extractContext(self: *Self, headers: std.StringHashMap([]const u8)) ?TraceId {
        _ = self;
        if (headers.get("x-trace-id")) |_| {
            // Simplified: generate new trace id
            return TraceId.generate();
        }
        return null;
    }
};

/// Sampler
pub const Sampler = struct {
    pub const AlwaysOnSampler = struct {
        pub fn shouldSample() bool {
            return true;
        }
    };

    pub const ProbabilitySampler = struct {
        probability: f64,

        pub fn shouldSample(self: ProbabilitySampler) bool {
            var prng = std.Random.DefaultPrng.init(prng_seed.fetchAdd(1, .monotonic));
            const random = prng.random().float(f64);
            return random < self.probability;
        }
    };
};

test "DistributedTracer.init releases the first copy when the second allocation fails" {
    const Scan = struct {
        fn run(a: std.mem.Allocator) !void {
            var tracer = try DistributedTracer.init(a, "tracer", "svc", std.testing.io);
            tracer.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Scan.run, .{});
}

test "DistributedTracer trace lifecycle" {
    const allocator = std.testing.allocator;
    var tracer = try DistributedTracer.init(allocator, "test-tracer", "test-service", std.testing.io);
    defer tracer.deinit();

    const span = try tracer.startTrace("root-span");
    try span.setAttribute(allocator, "http.method", "GET");
    try span.addEvent(allocator, "request_started");

    const child = try tracer.startSpan(span, "child-span");
    child.end();
    tracer.endSpan(child);
    child.deinit(allocator);
    allocator.destroy(child);

    span.end();
    tracer.endSpan(span);
    span.deinit(allocator);
    allocator.destroy(span);

    try std.testing.expectEqual(@as(usize, 0), tracer.active_spans.items.len);
}

test "DistributedTracer export formats" {
    const allocator = std.testing.allocator;
    var tracer = try DistributedTracer.init(allocator, "test-tracer", "test-service", std.testing.io);
    defer tracer.deinit();

    const span = try tracer.startTrace("export-span");
    defer {
        span.end();
        tracer.endSpan(span);
        span.deinit(allocator);
        allocator.destroy(span);
    }

    const jaeger = try tracer.exportJaeger(span, allocator);
    defer allocator.free(jaeger);
    try std.testing.expect(std.mem.startsWith(u8, jaeger, "{"));

    const zipkin = try tracer.exportZipkin(span, allocator);
    defer allocator.free(zipkin);
    try std.testing.expect(std.mem.startsWith(u8, zipkin, "["));
}

test "DistributedTracer context propagation" {
    const allocator = std.testing.allocator;
    var tracer = try DistributedTracer.init(allocator, "test-tracer", "test-service", std.testing.io);
    defer tracer.deinit();

    const span = try tracer.startTrace("propagation-span");
    defer {
        span.end();
        tracer.endSpan(span);
        span.deinit(allocator);
        allocator.destroy(span);
    }

    var headers = std.StringHashMap([]const u8).init(allocator);
    defer headers.deinit();

    try tracer.injectContext(span, &headers);
    try std.testing.expect(headers.get("x-trace-id") != null);
    try std.testing.expect(headers.get("x-span-id") != null);

    const maybe_trace = tracer.extractContext(headers);
    try std.testing.expect(maybe_trace != null);
}

test "Sampler" {
    var sampler = Sampler.ProbabilitySampler{ .probability = 0.0 };
    try std.testing.expect(!sampler.shouldSample());

    sampler.probability = 1.0;
    try std.testing.expect(sampler.shouldSample());

    try std.testing.expect(Sampler.AlwaysOnSampler.shouldSample());
}
