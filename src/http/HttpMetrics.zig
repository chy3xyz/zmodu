const std = @import("std");
const Time = @import("../core/Time.zig");

/// HTTP Metrics Middleware — auto-collect request count and latency
///
/// Usage:
///   var collector = HttpMetricsCollector.init();
///   server.addMiddleware(.{ .func = httpMetricsMiddleware(&collector) });
pub fn httpMetricsMiddleware(collector: *HttpMetricsCollector) types.MiddlewareFn {
    _ = collector;
    const S = struct {
        fn handler(ctx: *types.Context, next: types.HandlerFn, user_data: ?*anyopaque) anyerror!void {
            const c: *HttpMetricsCollector = @ptrCast(@alignCast(user_data orelse return error.InternalError));
            const start_ms = Time.monotonicNowMilliseconds();

            c.beginRequest();

            next(ctx) catch |err| {
                const elapsed_ms: f64 = @floatFromInt(@max(Time.monotonicNowMilliseconds() -| start_ms, 0));
                c.endRequest(500, elapsed_ms / 1000.0);
                return err;
            };

            const status: u16 = if (ctx.responded) ctx.status_code else 200;
            const elapsed_ms: f64 = @floatFromInt(@max(Time.monotonicNowMilliseconds() -| start_ms, 0));
            c.endRequest(status, elapsed_ms / 1000.0);
        }
    };

    return S.handler;
}

/// HTTP Metrics collector (lightweight — no PrometheusMetrics dep)
/// Lock-free atomic counters so high-concurrency keep-alive threads never
/// form a spinlock convoy under OS thread oversubscription.
pub const HttpMetricsCollector = struct {
    const Self = @This();

    /// Upper bounds (ms) of the built-in latency histogram. The final bucket
    /// counts everything above the last bound. Fixed cardinality keeps the
    /// collector cheap and lock-free (one atomic add per request).
    pub const latency_bucket_upper_ms = [_]f64{ 1, 5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000 };
    pub const latency_bucket_count = latency_bucket_upper_ms.len + 1;

    /// Request counter
    request_count: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// Count by status code
    status_counts: [6]std.atomic.Value(u64) = .{
        std.atomic.Value(u64).init(0),
        std.atomic.Value(u64).init(0),
        std.atomic.Value(u64).init(0),
        std.atomic.Value(u64).init(0),
        std.atomic.Value(u64).init(0),
        std.atomic.Value(u64).init(0),
    },
    /// Latency histogram buckets (`latency_bucket_count` slots: one per upper
    /// bound plus the overflow slot). Atomic like the counters, so recording
    /// does not reintroduce a lock next to the existing min/max/total.
    latency_buckets: [latency_bucket_count]std.atomic.Value(u64) = @splat(std.atomic.Value(u64).init(0)),
    /// Total latency (seconds, f64 bits updated via atomic CAS)
    total_duration_bits: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// Min latency (seconds, f64 bits updated via atomic CAS)
    min_duration_bits: std.atomic.Value(u64) = std.atomic.Value(u64).init(@bitCast(std.math.floatMax(f64))),
    /// Max latency (seconds, f64 bits updated via atomic CAS)
    max_duration_bits: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// In-flight request count
    in_flight: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    const StatusBucket = enum(usize) {
        info = 0, // 1xx
        success = 1, // 2xx
        redirect = 2, // 3xx
        client_error = 3, // 4xx
        server_error = 4, // 5xx
        unknown = 5,
    };

    pub fn init() Self {
        return .{};
    }

    fn atomicAddF64(slot: *std.atomic.Value(u64), delta: f64) void {
        if (delta == 0) return;
        var cur = slot.load(.monotonic);
        while (true) {
            const cur_f: f64 = @bitCast(cur);
            const next_bits: u64 = @bitCast(cur_f + delta);
            cur = slot.cmpxchgWeak(cur, next_bits, .monotonic, .monotonic) orelse return;
        }
    }

    fn atomicMinF64(slot: *std.atomic.Value(u64), val: f64) void {
        var cur = slot.load(.monotonic);
        while (true) {
            const cur_f: f64 = @bitCast(cur);
            if (!(val < cur_f)) return;
            const next_bits: u64 = @bitCast(val);
            cur = slot.cmpxchgWeak(cur, next_bits, .monotonic, .monotonic) orelse return;
        }
    }

    fn atomicMaxF64(slot: *std.atomic.Value(u64), val: f64) void {
        var cur = slot.load(.monotonic);
        while (true) {
            const cur_f: f64 = @bitCast(cur);
            if (!(val > cur_f)) return;
            const next_bits: u64 = @bitCast(val);
            cur = slot.cmpxchgWeak(cur, next_bits, .monotonic, .monotonic) orelse return;
        }
    }

    fn statusBucket(status: u16) usize {
        return switch (status) {
            100...199 => @backingInt(StatusBucket.info),
            200...299 => @backingInt(StatusBucket.success),
            300...399 => @backingInt(StatusBucket.redirect),
            400...499 => @backingInt(StatusBucket.client_error),
            500...599 => @backingInt(StatusBucket.server_error),
            else => @backingInt(StatusBucket.unknown),
        };
    }

    /// Mark a request started (lock-free, thread-safe).
    pub fn beginRequest(self: *Self) void {
        _ = self.in_flight.fetchAdd(1, .monotonic);
    }

    /// Mark a request finished and record its status/duration (lock-free, thread-safe).
    pub fn endRequest(self: *Self, status: u16, duration_seconds: f64) void {
        var cur = self.in_flight.load(.monotonic);
        while (cur > 0) {
            cur = self.in_flight.cmpxchgWeak(cur, cur - 1, .monotonic, .monotonic) orelse break;
        }
        self.recordRequest(status, duration_seconds);
    }

    /// Record one completed in-flight request in a single call: decrements
    /// `in_flight` (clamped at 0) and records status + duration.
    pub fn observe(self: *Self, status: u16, duration_seconds: f64) void {
        self.endRequest(status, duration_seconds);
    }

    /// Record one request (backward-compatible: counters only, no in_flight).
    pub fn recordRequest(self: *Self, status: u16, duration_seconds: f64) void {
        _ = self.request_count.fetchAdd(1, .monotonic);
        _ = self.status_counts[statusBucket(status)].fetchAdd(1, .monotonic);
        atomicAddF64(&self.total_duration_bits, duration_seconds);
        atomicMinF64(&self.min_duration_bits, duration_seconds);
        atomicMaxF64(&self.max_duration_bits, duration_seconds);
        self.recordLatencyBucket(duration_seconds);
    }

    fn recordLatencyBucket(self: *Self, duration_seconds: f64) void {
        const seconds = if (std.math.isNan(duration_seconds) or duration_seconds < 0) 0.0 else duration_seconds;
        const ms = seconds * 1000.0;
        var idx = latency_bucket_upper_ms.len;
        for (latency_bucket_upper_ms, 0..) |upper, i| {
            if (ms <= upper) {
                idx = i;
                break;
            }
        }
        _ = self.latency_buckets[idx].fetchAdd(1, .monotonic);
    }

    /// Approximate latency percentile (0.0..1.0) in milliseconds from the
    /// fixed buckets (returns the bucket upper bound; the overflow bucket
    /// reports `latency_bucket_upper_ms[last]`). Returns 0 when no requests.
    pub fn percentileMs(self: *Self, percentile: f64) f64 {
        const p = std.math.clamp(percentile, 0.0, 1.0);
        var total: u64 = 0;
        var counts: [latency_bucket_count]u64 = undefined;
        for (&counts, 0..) |*slot, i| {
            slot.* = self.latency_buckets[i].load(.monotonic);
            total += slot.*;
        }
        if (total == 0) return 0;
        const target = @max(@as(u64, 1), @as(u64, @intFromFloat(@ceil(p * @as(f64, @floatFromInt(total))))));
        var cumulative: u64 = 0;
        for (counts, 0..) |n, i| {
            cumulative += n;
            if (cumulative >= target) {
                return if (i < latency_bucket_upper_ms.len) latency_bucket_upper_ms[i] else latency_bucket_upper_ms[latency_bucket_upper_ms.len - 1];
            }
        }
        return latency_bucket_upper_ms[latency_bucket_upper_ms.len - 1];
    }

    /// Average latency
    pub fn avgDuration(self: *Self) f64 {
        const count = self.request_count.load(.monotonic);
        if (count == 0) return 0;
        const total: f64 = @bitCast(self.total_duration_bits.load(.monotonic));
        return total / @as(f64, @floatFromInt(count));
    }

    /// Request rate (req/s — caller provides elapsed_seconds)
    pub fn requestRate(self: *Self, elapsed_seconds: f64) f64 {
        if (!(elapsed_seconds > 0.0)) return 0;
        return @as(f64, @floatFromInt(self.request_count.load(.monotonic))) / elapsed_seconds;
    }

    /// Snapshot current counts (lock-free, thread-safe).
    pub fn snapshot(self: *Self) struct {
        request_count: u64,
        status_counts: [6]u64,
        in_flight: u64,
        min_duration_seconds: f64,
        max_duration_seconds: f64,
        latency_bucket_counts: [latency_bucket_count]u64,
    } {
        var counts: [6]u64 = undefined;
        for (&counts, 0..) |*slot, i| {
            slot.* = self.status_counts[i].load(.monotonic);
        }
        var buckets: [latency_bucket_count]u64 = undefined;
        for (&buckets, 0..) |*slot, i| {
            slot.* = self.latency_buckets[i].load(.monotonic);
        }
        return .{
            .request_count = self.request_count.load(.monotonic),
            .status_counts = counts,
            .in_flight = self.in_flight.load(.monotonic),
            .min_duration_seconds = @bitCast(self.min_duration_bits.load(.monotonic)),
            .max_duration_seconds = @bitCast(self.max_duration_bits.load(.monotonic)),
            .latency_bucket_counts = buckets,
        };
    }

    /// Generate human-readable report
    pub fn generateReport(self: *Self, allocator: std.mem.Allocator) ![]const u8 {
        const snap = self.snapshot();
        const total_dur: f64 = @bitCast(self.total_duration_bits.load(.monotonic));
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(allocator);

        const Emit = struct {
            fn f(target: *std.ArrayList(u8), alloc: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
                const s = try alloc.print(fmt, args);
                defer alloc.free(s);
                try target.appendSlice(alloc, s);
            }
        };

        const avg_ms = if (snap.request_count == 0)
            0
        else
            (total_dur / @as(f64, @floatFromInt(snap.request_count))) * 1000;

        try buf.appendSlice(allocator, "═══════════════════════════════════\n");
        try buf.appendSlice(allocator, "  HTTP Metrics Report\n");
        try buf.appendSlice(allocator, "═══════════════════════════════════\n\n");

        try Emit.f(&buf, allocator, "  Total Requests:    {d}\n", .{snap.request_count});
        try Emit.f(&buf, allocator, "  In Flight:         {d}\n", .{snap.in_flight});
        try Emit.f(&buf, allocator, "  2xx Responses:     {d}\n", .{snap.status_counts[@backingInt(StatusBucket.success)]});
        try Emit.f(&buf, allocator, "  4xx Responses:     {d}\n", .{snap.status_counts[@backingInt(StatusBucket.client_error)]});
        try Emit.f(&buf, allocator, "  5xx Responses:     {d}\n", .{snap.status_counts[@backingInt(StatusBucket.server_error)]});
        const min_ms = if (snap.request_count == 0) 0.0 else snap.min_duration_seconds * 1000.0;
        try Emit.f(&buf, allocator, "  Avg Duration:      {d:.3}ms\n", .{avg_ms});
        try Emit.f(&buf, allocator, "  Min Duration:      {d:.3}ms\n", .{min_ms});
        try Emit.f(&buf, allocator, "  Max Duration:      {d:.3}ms\n", .{snap.max_duration_seconds * 1000});
        try Emit.f(&buf, allocator, "  p50 Latency:       {d:.3}ms\n", .{self.percentileMs(0.50)});
        try Emit.f(&buf, allocator, "  p95 Latency:       {d:.3}ms\n", .{self.percentileMs(0.95)});
        try Emit.f(&buf, allocator, "  p99 Latency:       {d:.3}ms\n", .{self.percentileMs(0.99)});

        return buf.toOwnedSlice(allocator);
    }
};

const types = @import("types.zig");

// ─────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────

test "HttpMetricsCollector record and stats" {
    var collector = HttpMetricsCollector.init();

    collector.recordRequest(200, 0.010);
    collector.recordRequest(200, 0.020);
    collector.recordRequest(404, 0.005);
    collector.recordRequest(500, 0.100);
    collector.recordRequest(201, 0.015);

    const snap = collector.snapshot();
    try std.testing.expectEqual(@as(u64, 5), snap.request_count);
    try std.testing.expectEqual(@as(u64, 3), snap.status_counts[@backingInt(HttpMetricsCollector.StatusBucket.success)]);
    try std.testing.expectEqual(@as(u64, 1), snap.status_counts[@backingInt(HttpMetricsCollector.StatusBucket.client_error)]);
    try std.testing.expectEqual(@as(u64, 1), snap.status_counts[@backingInt(HttpMetricsCollector.StatusBucket.server_error)]);
}

test "HttpMetricsCollector avg duration" {
    var collector = HttpMetricsCollector.init();

    collector.recordRequest(200, 0.100);
    collector.recordRequest(200, 0.200);
    collector.recordRequest(200, 0.300);

    const avg = collector.avgDuration();
    try std.testing.expect(avg > 0.19 and avg < 0.21);
}

test "HttpMetricsCollector request rate" {
    var collector = HttpMetricsCollector.init();

    collector.recordRequest(200, 0.001);
    collector.recordRequest(200, 0.001);

    const rate = collector.requestRate(1.0); // 2 requests in 1 second
    try std.testing.expectEqual(@as(f64, 2.0), rate);
}

test "HttpMetricsCollector generate report" {
    const allocator = std.testing.allocator;
    var collector = HttpMetricsCollector.init();

    collector.recordRequest(200, 0.010);
    collector.recordRequest(404, 0.005);

    const report = try collector.generateReport(allocator);
    defer allocator.free(report);

    try std.testing.expect(std.mem.containsAtLeast(u8, report, 1, "HTTP Metrics Report"));
    try std.testing.expect(std.mem.containsAtLeast(u8, report, 1, "Total Requests"));
}

test "HttpMetricsCollector lock-free concurrent updates stay exact" {
    var collector = HttpMetricsCollector.init();
    const threads_n: usize = 8;
    const iters: usize = 500;
    const Worker = struct {
        fn run(c: *HttpMetricsCollector) void {
            for (0..iters) |_| {
                c.beginRequest();
                c.endRequest(200, 0.002);
            }
        }
    };
    var threads: [threads_n]std.Thread = undefined;
    for (&threads) |*th| th.* = try std.Thread.spawn(.{}, Worker.run, .{&collector});
    for (threads) |th| th.join();

    const snap = collector.snapshot();
    try std.testing.expectEqual(@as(u64, threads_n * iters), snap.request_count);
    try std.testing.expectEqual(@as(u64, threads_n * iters), snap.status_counts[@backingInt(HttpMetricsCollector.StatusBucket.success)]);
    try std.testing.expectEqual(@as(u64, 0), snap.in_flight);
    try std.testing.expect(snap.min_duration_seconds <= 0.0021);
    try std.testing.expect(snap.max_duration_seconds >= 0.0019);
}

test "HttpMetricsCollector observe pairs in-flight decrement with recording" {
    var collector = HttpMetricsCollector.init();

    collector.beginRequest();
    collector.beginRequest();
    try std.testing.expectEqual(@as(u64, 2), collector.snapshot().in_flight);

    collector.observe(200, 0.025);
    try std.testing.expectEqual(@as(u64, 1), collector.snapshot().in_flight);
    try std.testing.expectEqual(@as(u64, 1), collector.snapshot().request_count);

    collector.observe(404, 0.005);
    // Extra observe without a matching begin must not underflow in_flight.
    collector.observe(500, 0.001);

    const snap = collector.snapshot();
    try std.testing.expectEqual(@as(u64, 0), snap.in_flight);
    try std.testing.expectEqual(@as(u64, 3), snap.request_count);
    try std.testing.expectEqual(@as(u64, 1), snap.status_counts[@backingInt(HttpMetricsCollector.StatusBucket.success)]);
    try std.testing.expectEqual(@as(u64, 1), snap.status_counts[@backingInt(HttpMetricsCollector.StatusBucket.client_error)]);
    try std.testing.expectEqual(@as(u64, 1), snap.status_counts[@backingInt(HttpMetricsCollector.StatusBucket.server_error)]);
}

test "HttpMetricsCollector zero-request report avoids +inf min duration and guards bad elapsed" {
    const allocator = std.testing.allocator;
    var collector = HttpMetricsCollector.init();

    try std.testing.expectEqual(@as(f64, 0.0), collector.requestRate(-5.0));
    try std.testing.expectEqual(@as(f64, 0.0), collector.requestRate(std.math.nan(f64)));

    const report = try collector.generateReport(allocator);
    defer allocator.free(report);
    try std.testing.expect(std.mem.indexOf(u8, report, "inf") == null);
    try std.testing.expect(std.mem.indexOf(u8, report, "Min Duration:      0.000ms") != null);
}
