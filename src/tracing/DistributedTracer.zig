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
    /// Root-span sample probability in `[0, 1]` (default `1.0` = always).
    /// Child / continued spans inherit the parent's / remote `sampled` bit.
    sample_probability: f64 = 1.0,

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

        pub fn toString(self: TraceId, allocator: std.mem.Allocator) ![]u8 {
            return allocator.print("{x:016}{x:016}", .{ self.high, self.low });
        }

        /// Parse 32 lowercase/uppercase hex chars (OTLP / W3C trace-id).
        pub fn parseHex(s: []const u8) ?TraceId {
            if (s.len != 32) return null;
            const high = std.fmt.parseInt(u64, s[0..16], 16) catch return null;
            const low = std.fmt.parseInt(u64, s[16..32], 16) catch return null;
            if (high == 0 and low == 0) return null; // W3C: all-zero invalid
            return .{ .high = high, .low = low };
        }

        pub fn eql(a: TraceId, b: TraceId) bool {
            return a.high == b.high and a.low == b.low;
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

        pub fn toString(self: SpanId, allocator: std.mem.Allocator) ![]u8 {
            return allocator.print("{x:016}", .{self.id});
        }

        /// Parse 16 hex chars (OTLP / W3C span-id). All-zero is invalid.
        pub fn parseHex(s: []const u8) ?SpanId {
            if (s.len != 16) return null;
            const id = std.fmt.parseInt(u64, s, 16) catch return null;
            if (id == 0) return null;
            return .{ .id = id };
        }
    };

    /// Remote parent recovered from inbound headers (`extractContext`).
    pub const PropagatedContext = struct {
        trace_id: TraceId,
        parent_span_id: ?SpanId = null,
        /// W3C `traceparent` flags sampled bit (default true when absent).
        sampled: bool = true,
    };

    pub const Span = struct {
        io: std.Io,
        trace_id: TraceId,
        span_id: SpanId,
        parent_span_id: ?SpanId,
        name: []const u8,
        /// OTLP span kind (default INTERNAL).
        kind: SpanKind,
        /// When false, keep for local timing but skip OTLP export / outbound flags=00.
        sampled: bool,
        /// Monotonic ns — duration / relative timing only (#26).
        start_time: i64,
        end_time: ?i64,
        /// Unix-epoch ns for OTLP `startTimeUnixNano` (#26).
        start_time_unix_ns: i64,
        end_time_unix_ns: ?i64,
        attributes: std.StringHashMap([]const u8),
        events: std.ArrayList(SpanEvent),
        status: SpanStatus,
        /// Optional OTLP status `message` (owned; freed in `deinit`).
        status_message: ?[]const u8 = null,

        pub const SpanEvent = struct {
            name: []const u8,
            /// Monotonic ns (duration-relative).
            timestamp: i64,
            /// Unix-epoch ns for OTLP event `timeUnixNano`.
            timestamp_unix_ns: i64,
            attributes: std.StringHashMap([]const u8),
        };

        /// OTLP `span.kind` numeric codes (proto enum).
        pub const SpanKind = enum(u8) {
            unspecified = 0,
            internal = 1,
            server = 2,
            client = 3,
            producer = 4,
            consumer = 5,
        };

        pub const SpanStatus = enum {
            UNSET,
            OK,
            ERROR,
        };

        pub fn init(
            allocator: std.mem.Allocator,
            io: std.Io,
            trace_id: TraceId,
            span_id: SpanId,
            parent_span_id: ?SpanId,
            name: []const u8,
            sampled: bool,
        ) !Span {
            return .{
                .io = io,
                .trace_id = trace_id,
                .span_id = span_id,
                .parent_span_id = parent_span_id,
                .name = try allocator.dupe(u8, name),
                .kind = .internal,
                .sampled = sampled,
                .start_time = Time.monotonicNow(),
                .end_time = null,
                .start_time_unix_ns = Time.wallClockNanoseconds(io),
                .end_time_unix_ns = null,
                .attributes = std.StringHashMap([]const u8).init(allocator),
                .events = std.ArrayList(SpanEvent).empty,
                .status = .UNSET,
                .status_message = null,
            };
        }

        pub fn deinit(self: *Span, allocator: std.mem.Allocator) void {
            allocator.free(self.name);
            if (self.status_message) |msg| allocator.free(msg);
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
            const value_copy = try allocator.dupe(u8, value);
            errdefer allocator.free(value_copy);
            const gop = try self.attributes.getOrPut(key);
            if (gop.found_existing) {
                allocator.free(gop.value_ptr.*);
                gop.value_ptr.* = value_copy;
                return;
            }
            const key_copy = allocator.dupe(u8, key) catch |err| {
                _ = self.attributes.remove(key);
                return err;
            };
            gop.key_ptr.* = key_copy;
            gop.value_ptr.* = value_copy;
        }

        pub fn setStatus(self: *Span, status: SpanStatus) void {
            self.status = status;
        }

        /// Set status and an owned message (replaces any previous message).
        pub fn setStatusMessage(self: *Span, allocator: std.mem.Allocator, status: SpanStatus, message: []const u8) !void {
            const copy = try allocator.dupe(u8, message);
            if (self.status_message) |old| allocator.free(old);
            self.status = status;
            self.status_message = copy;
        }

        pub fn setKind(self: *Span, kind: SpanKind) void {
            self.kind = kind;
        }

        pub fn addEvent(self: *Span, allocator: std.mem.Allocator, name: []const u8) !void {
            const name_copy = try allocator.dupe(u8, name);
            errdefer allocator.free(name_copy);
            try self.events.append(allocator, .{
                .name = name_copy,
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

    fn decideRootSample(self: *const Self) bool {
        if (self.sample_probability >= 1.0) return true;
        if (self.sample_probability <= 0.0) return false;
        return (Sampler.ProbabilitySampler{ .probability = self.sample_probability }).shouldSample();
    }

    /// Create new trace (root). Sampling uses `sample_probability`.
    pub fn startTrace(self: *Self, span_name: []const u8) !*Span {
        const trace_id = TraceId.generate();
        const span_id = SpanId.generate();

        const span = try self.allocator.create(Span);
        errdefer self.allocator.destroy(span);
        span.* = try Span.init(self.allocator, self.io, trace_id, span_id, null, span_name, self.decideRootSample());
        errdefer span.deinit(self.allocator);

        try self.active_spans.append(self.allocator, span);
        return span;
    }

    /// Continue a remote trace (`extractContext` → this). Inherits remote `sampled`.
    pub fn startContinued(self: *Self, ctx: PropagatedContext, span_name: []const u8) !*Span {
        const span_id = SpanId.generate();
        const span = try self.allocator.create(Span);
        errdefer self.allocator.destroy(span);
        span.* = try Span.init(self.allocator, self.io, ctx.trace_id, span_id, ctx.parent_span_id, span_name, ctx.sampled);
        errdefer span.deinit(self.allocator);
        try self.active_spans.append(self.allocator, span);
        return span;
    }

    /// Create child span (inherits parent `sampled`).
    pub fn startSpan(self: *Self, parent: *Span, span_name: []const u8) !*Span {
        const span_id = SpanId.generate();

        const span = try self.allocator.create(Span);
        errdefer self.allocator.destroy(span);
        span.* = try Span.init(self.allocator, self.io, parent.trace_id, span_id, parent.span_id, span_name, parent.sampled);
        errdefer span.deinit(self.allocator);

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
        const Tag = struct { key: []const u8, value: []const u8 };
        const JaegerSpan = struct {
            traceID: []const u8,
            spanID: []const u8,
            parentSpanID: ?[]const u8 = null,
            operationName: []const u8,
            startTime: i64,
            duration: i64,
            tags: []const Tag,
        };

        const trace_id_str = try span.trace_id.toString(allocator);
        defer allocator.free(trace_id_str);
        const span_id_str = try span.span_id.toString(allocator);
        defer allocator.free(span_id_str);
        const parent_id_str: ?[]u8 = if (span.parent_span_id) |p| try p.toString(allocator) else null;
        defer if (parent_id_str) |p| allocator.free(p);

        const tags = try allocator.alloc(Tag, span.attributes.count());
        defer allocator.free(tags);
        var idx: usize = 0;
        var iter = span.attributes.iterator();
        while (iter.next()) |entry| {
            tags[idx] = .{ .key = entry.key_ptr.*, .value = entry.value_ptr.* };
            idx += 1;
        }

        const duration: i64 = if (span.end_time) |et| @max(@as(i64, 0), et -| span.start_time) else 0;
        return std.json.Stringify.valueAlloc(allocator, JaegerSpan{
            .traceID = trace_id_str,
            .spanID = span_id_str,
            .parentSpanID = parent_id_str,
            .operationName = span.name,
            .startTime = span.start_time,
            .duration = duration,
            .tags = tags[0..idx],
        }, .{ .emit_null_optional_fields = false });
    }

    /// Export as Zipkin format
    pub fn exportZipkin(self: *Self, span: *Span, allocator: std.mem.Allocator) ![]const u8 {
        const Endpoint = struct { serviceName: []const u8 };
        const ZipkinSpan = struct {
            traceId: []const u8,
            id: []const u8,
            name: []const u8,
            timestamp: i64,
            duration: ?i64 = null,
            localEndpoint: Endpoint,
        };

        const trace_id_str = try span.trace_id.toString(allocator);
        defer allocator.free(trace_id_str);
        const span_id_str = try span.span_id.toString(allocator);
        defer allocator.free(span_id_str);

        const dur_us: ?i64 = if (span.end_time) |et| @divFloor(@max(@as(i64, 0), et -| span.start_time), 1000) else null;
        const payload = [1]ZipkinSpan{.{
            .traceId = trace_id_str,
            .id = span_id_str,
            .name = span.name,
            .timestamp = @divFloor(span.start_time, 1000),
            .duration = dur_us,
            .localEndpoint = .{ .serviceName = self.service_name },
        }};
        return std.json.Stringify.valueAlloc(allocator, payload, .{ .emit_null_optional_fields = false });
    }

    /// Propagate context (cross-service calls).
    ///
    /// Writes owned `x-trace-id` / `x-span-id` / `traceparent` into `headers`.
    /// `headers.allocator` must be `self.allocator`. Free each entry before
    /// `headers.deinit()` (see `freePropagatedHeaders`).
    pub fn injectContext(self: *Self, span: *Span, headers: *std.StringHashMap([]const u8)) !void {
        var tid: ?[]u8 = try span.trace_id.toString(self.allocator);
        errdefer if (tid) |p| self.allocator.free(p);
        var sid: ?[]u8 = try span.span_id.toString(self.allocator);
        errdefer if (sid) |p| self.allocator.free(p);
        const flags: []const u8 = if (span.sampled) "01" else "00";
        var tp: ?[]u8 = try self.allocator.print("00-{s}-{s}-{s}", .{ tid.?, sid.?, flags });
        errdefer if (tp) |p| self.allocator.free(p);

        try upsertHeader(self.allocator, headers, "x-trace-id", tid.?);
        tid = null;
        try upsertHeader(self.allocator, headers, "x-span-id", sid.?);
        sid = null;
        try upsertHeader(self.allocator, headers, "traceparent", tp.?);
        tp = null;
    }

    /// Free keys/values written by `injectContext` (or equivalent owned puts).
    pub fn freePropagatedHeaders(allocator: std.mem.Allocator, headers: *std.StringHashMap([]const u8)) void {
        var iter = headers.iterator();
        while (iter.next()) |e| {
            allocator.free(e.key_ptr.*);
            allocator.free(e.value_ptr.*);
        }
        headers.clearRetainingCapacity();
    }

    fn upsertHeader(
        allocator: std.mem.Allocator,
        headers: *std.StringHashMap([]const u8),
        key_lit: []const u8,
        value: []const u8,
    ) !void {
        const key = try allocator.dupe(u8, key_lit);
        errdefer allocator.free(key);
        const gop = try headers.getOrPut(key);
        if (gop.found_existing) {
            allocator.free(key);
            allocator.free(gop.value_ptr.*);
            gop.value_ptr.* = value;
        } else {
            gop.value_ptr.* = value;
        }
    }

    /// Extract context from inbound headers. Prefers W3C `traceparent`, then
    /// `x-trace-id` (+ optional `x-span-id`). Invalid / all-zero ids → null.
    pub fn extractContext(self: *Self, headers: std.StringHashMap([]const u8)) ?PropagatedContext {
        _ = self;
        if (headers.get("traceparent")) |tp| {
            if (parseTraceparent(tp)) |ctx| return ctx;
        }
        const tid_s = headers.get("x-trace-id") orelse return null;
        const trace_id = TraceId.parseHex(tid_s) orelse return null;
        const parent = if (headers.get("x-span-id")) |sid|
            SpanId.parseHex(sid)
        else
            null;
        return .{ .trace_id = trace_id, .parent_span_id = parent, .sampled = true };
    }

    /// `00-{32 hex}-{16 hex}-{2 hex flags}` (W3C Trace Context).
    pub fn parseTraceparent(s: []const u8) ?PropagatedContext {
        // version(2) + '-' + trace(32) + '-' + span(16) + '-' + flags(2) = 55
        if (s.len < 55) return null;
        if (s[2] != '-' or s[35] != '-' or s[52] != '-') return null;
        const version = std.fmt.parseInt(u8, s[0..2], 16) catch return null;
        // W3C Trace Context forbids version 0xff; version 00 has exact length 55.
        if (version == 0xff) return null;
        if (version == 0x00 and s.len != 55) return null;
        const trace_id = TraceId.parseHex(s[3..35]) orelse return null;
        const parent = SpanId.parseHex(s[36..52]) orelse return null;
        const flags = std.fmt.parseInt(u8, s[53..55], 16) catch return null;
        return .{
            .trace_id = trace_id,
            .parent_span_id = parent,
            .sampled = (flags & 0x01) != 0,
        };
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

    // Overwriting an attribute must not leak, and quotes/newlines must export as valid JSON.
    try span.setAttribute(allocator, "http.target", "/a\"b\nc");
    try span.setAttribute(allocator, "http.target", "/x\"y\nz");
    const jaeger2 = try tracer.exportJaeger(span, allocator);
    defer allocator.free(jaeger2);
    var parsed_j = try std.json.parseFromSlice(std.json.Value, allocator, jaeger2, .{});
    defer parsed_j.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed_j.value.object.get("tags").?.array.items.len);

    // Invalid version ff or trailing garbage on v00 must be rejected.
    try std.testing.expect(DistributedTracer.parseTraceparent("ff-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01") == null);
    try std.testing.expect(DistributedTracer.parseTraceparent("00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01-extra") == null);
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
    defer {
        DistributedTracer.freePropagatedHeaders(allocator, &headers);
        headers.deinit();
    }

    try tracer.injectContext(span, &headers);
    try std.testing.expect(headers.get("x-trace-id") != null);
    try std.testing.expect(headers.get("x-span-id") != null);
    try std.testing.expect(headers.get("traceparent") != null);

    const extracted = tracer.extractContext(headers) orelse return error.TestUnexpectedResult;
    try std.testing.expect(DistributedTracer.TraceId.eql(extracted.trace_id, span.trace_id));
    try std.testing.expect(extracted.parent_span_id != null);
    try std.testing.expect(extracted.parent_span_id.?.id == span.span_id.id);

    const continued = try tracer.startContinued(extracted, "downstream");
    defer {
        tracer.endSpan(continued);
        continued.deinit(allocator);
        allocator.destroy(continued);
    }
    try std.testing.expect(DistributedTracer.TraceId.eql(continued.trace_id, span.trace_id));
    try std.testing.expect(continued.parent_span_id.?.id == span.span_id.id);
}

test "TraceId.parseHex and parseTraceparent" {
    const TraceId = DistributedTracer.TraceId;
    const SpanId = DistributedTracer.SpanId;
    const tid = TraceId.parseHex("0af7651916cd43dd8448eb211c80319c") orelse return error.TestUnexpectedResult;
    try std.testing.expect(tid.high == 0x0af7651916cd43dd);
    try std.testing.expect(tid.low == 0x8448eb211c80319c);
    try std.testing.expect(TraceId.parseHex("00000000000000000000000000000000") == null);
    try std.testing.expect(SpanId.parseHex("0000000000000000") == null);

    const ctx = DistributedTracer.parseTraceparent("00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01") orelse return error.TestUnexpectedResult;
    try std.testing.expect(TraceId.eql(ctx.trace_id, tid));
    try std.testing.expect(ctx.parent_span_id.?.id == 0xb7ad6b7169203331);
    try std.testing.expect(ctx.sampled);

    const unsampled = DistributedTracer.parseTraceparent("00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-00") orelse return error.TestUnexpectedResult;
    try std.testing.expect(!unsampled.sampled);
}

test "DistributedTracer sample_probability 0 marks root unsampled; child inherits" {
    const allocator = std.testing.allocator;
    var tracer = try DistributedTracer.init(allocator, "t", "svc", std.testing.io);
    defer tracer.deinit();
    tracer.sample_probability = 0.0;

    const root = try tracer.startTrace("root");
    defer {
        tracer.endSpan(root);
        root.deinit(allocator);
        allocator.destroy(root);
    }
    try std.testing.expect(!root.sampled);

    const child = try tracer.startSpan(root, "child");
    defer {
        tracer.endSpan(child);
        child.deinit(allocator);
        allocator.destroy(child);
    }
    try std.testing.expect(!child.sampled);
}

test "Sampler" {
    var sampler = Sampler.ProbabilitySampler{ .probability = 0.0 };
    try std.testing.expect(!sampler.shouldSample());

    sampler.probability = 1.0;
    try std.testing.expect(sampler.shouldSample());

    try std.testing.expect(Sampler.AlwaysOnSampler.shouldSample());
}
