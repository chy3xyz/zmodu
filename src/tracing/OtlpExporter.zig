//! OpenTelemetry (OTLP/HTTP JSON) Exporter for DistributedTracer.
//! Serializes spans to OTLP JSON and POSTs to a collector endpoint with retries.

const std = @import("std");
const DistributedTracer = @import("DistributedTracer.zig").DistributedTracer;
const Span = DistributedTracer.Span;
const HttpClient = @import("../http/HttpClient.zig").HttpClient;

pub const ExportOptions = struct {
    /// Extra attempts after the first try (total tries = 1 + max_retries).
    max_retries: u32 = 3,
    retry_base_ms: u64 = 100,
    /// Cap for HttpClient connection pool / socket timeout.
    timeout_ms: u64 = 5_000,
};

/// Extra request header for collector auth (Grafana Cloud, API keys, …).
pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const InitOptions = struct {
    service_name: []const u8,
    endpoint_url: []const u8,
    /// Copied into the exporter; empty = Content-Type only.
    headers: []const Header = &.{},
    /// Optional resource attribute `deployment.environment` (empty = omit).
    deployment_environment: []const u8 = "",
    /// Optional resource attribute `service.version` (empty = omit).
    service_version: []const u8 = "",
};

pub const OtlpExporter = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    service_name: []const u8,
    endpoint_url: []const u8,
    deployment_environment: []const u8,
    service_version: []const u8,
    /// Owned name/value pairs applied on every export POST.
    headers: []Header,
    /// The exporter's `HttpClient`, created on the first export and kept until
    /// `deinit` so the connection it pools survives from one export to the next.
    /// A client per export re-dials (and, for `https://`, re-handshakes and
    /// re-reads the system CA bundle) on every push.
    ///
    /// Published once, by atomic compare-exchange, rather than under a mutex: two
    /// threads racing on the first export each build a client and the loser
    /// drops its own never-used one (`HttpClient.init` allocates nothing, so that
    /// discard closes no connection). Nothing swaps this pointer again until
    /// `deinit`, so every reader sees the same fully initialized client — and
    /// `HttpClient` is thread-safe for concurrent requests.
    client: std.atomic.Value(?*HttpClient) = .init(null),

    pub fn init(allocator: std.mem.Allocator, service_name: []const u8, endpoint_url: []const u8) !Self {
        return initWith(allocator, .{ .service_name = service_name, .endpoint_url = endpoint_url });
    }

    pub fn initWith(allocator: std.mem.Allocator, opts: InitOptions) !Self {
        const service_copy = try allocator.dupe(u8, opts.service_name);
        errdefer allocator.free(service_copy);
        const endpoint_copy = try allocator.dupe(u8, opts.endpoint_url);
        errdefer allocator.free(endpoint_copy);
        const env_copy = try allocator.dupe(u8, opts.deployment_environment);
        errdefer allocator.free(env_copy);
        const ver_copy = try allocator.dupe(u8, opts.service_version);
        errdefer allocator.free(ver_copy);
        const headers = try dupHeaders(allocator, opts.headers);
        errdefer freeHeaders(allocator, headers);
        return .{
            .allocator = allocator,
            .service_name = service_copy,
            .endpoint_url = endpoint_copy,
            .deployment_environment = env_copy,
            .service_version = ver_copy,
            .headers = headers,
        };
    }

    fn dupHeaders(allocator: std.mem.Allocator, src: []const Header) ![]Header {
        if (src.len == 0) return &.{};
        const out = try allocator.alloc(Header, src.len);
        errdefer allocator.free(out);
        var i: usize = 0;
        errdefer {
            for (out[0..i]) |h| {
                allocator.free(h.name);
                allocator.free(h.value);
            }
        }
        while (i < src.len) : (i += 1) {
            const name_copy = try allocator.dupe(u8, src[i].name);
            errdefer allocator.free(name_copy);
            const val_copy = try allocator.dupe(u8, src[i].value);
            out[i] = .{
                .name = name_copy,
                .value = val_copy,
            };
        }
        return out;
    }

    fn freeHeaders(allocator: std.mem.Allocator, headers: []Header) void {
        for (headers) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        if (headers.len > 0) allocator.free(headers);
    }

    /// Frees the resident client along with the strings.
    ///
    /// Contract (inherited from `HttpClient.deinit`, which asserts its pool is
    /// idle): no export may be in flight while this runs. Every export releases
    /// its connection before it returns, so calling `deinit` after the exporting
    /// thread has joined is enough — `deinit` while an `exportSpans` call is
    /// still on another thread is a use-after-free.
    pub fn deinit(self: *Self) void {
        if (self.client.swap(null, .acq_rel)) |client| {
            client.deinit();
            self.allocator.destroy(client);
        }
        self.allocator.free(self.service_name);
        self.allocator.free(self.endpoint_url);
        self.allocator.free(self.deployment_environment);
        self.allocator.free(self.service_version);
        freeHeaders(self.allocator, self.headers);
        self.* = undefined;
    }

    /// This exporter's resident client, created on first use.
    ///
    /// `timeout_ms` is the caller's `ExportOptions.timeout_ms` and is applied on
    /// every call: it is the plain-`http://` socket budget (`HttpClient`'s TLS
    /// path does not read it), so a call that changes it must not be ignored.
    /// That assignment is a plain field store, so concurrent exports of one
    /// exporter should agree on the value — the alternative would be a client per
    /// call, which is what this replaces.
    ///
    /// The `io` of the first call is the one the client keeps; it is the
    /// process-wide scheduler, so later calls passing another `std.Io` still
    /// work as long as it is the same one the app started with.
    fn acquireClient(self: *Self, io: std.Io, timeout_ms: u64) !*HttpClient {
        if (self.client.load(.acquire)) |client| {
            client.timeout_ms = timeout_ms;
            return client;
        }

        const client = try self.allocator.create(HttpClient);
        client.* = HttpClient.init(self.allocator, io, 2, timeout_ms);

        // `cmpxchgStrong` wraps its result again when the payload is already
        // optional, hence the `.?`: a non-null result *is* the "another thread
        // won" case, and null means this thread published.
        if (self.client.cmpxchgStrong(null, client, .release, .acquire)) |published| {
            const existing = published.?;
            // Ours never served a request, so tearing it down frees nothing but
            // the struct itself.
            client.deinit();
            self.allocator.destroy(client);
            existing.timeout_ms = timeout_ms;
            return existing;
        }
        return client;
    }

    fn appendJsonString(allocator: std.mem.Allocator, list: *std.ArrayList(u8), s: []const u8) !void {
        try list.append(allocator, '"');
        for (s) |c| {
            switch (c) {
                '"' => try list.appendSlice(allocator, "\\\""),
                '\\' => try list.appendSlice(allocator, "\\\\"),
                '\n' => try list.appendSlice(allocator, "\\n"),
                '\r' => try list.appendSlice(allocator, "\\r"),
                '\t' => try list.appendSlice(allocator, "\\t"),
                else => {
                    if (c < 0x20) {
                        var hex: [6]u8 = undefined;
                        const written = try std.fmt.bufPrint(&hex, "\\u{x:0>4}", .{c});
                        try list.appendSlice(allocator, written);
                    } else {
                        try list.append(allocator, c);
                    }
                },
            }
        }
        try list.append(allocator, '"');
    }

    fn appendOtlpAttributes(allocator: std.mem.Allocator, list: *std.ArrayList(u8), attrs: std.StringHashMap([]const u8)) !void {
        try list.appendSlice(allocator, "[");
        var first = true;
        var iter = attrs.iterator();
        while (iter.next()) |entry| {
            if (!first) try list.appendSlice(allocator, ",");
            first = false;
            try list.appendSlice(allocator, "{\"key\":");
            try appendJsonString(allocator, list, entry.key_ptr.*);
            try list.appendSlice(allocator, ",\"value\":{\"stringValue\":");
            try appendJsonString(allocator, list, entry.value_ptr.*);
            try list.appendSlice(allocator, "}}");
        }
        try list.appendSlice(allocator, "]");
    }

    fn otlpStatusCode(status: Span.SpanStatus) u8 {
        return switch (status) {
            .UNSET => 0,
            .OK => 1,
            .ERROR => 2,
        };
    }

    /// Serialize a slice of spans into OTLP JSON payload format (#26: attributes /
    /// status / events + Unix-epoch timestamps).
    pub fn serializeSpansJson(self: *Self, spans: []const Span) ![]const u8 {
        var list = std.ArrayList(u8).empty;
        errdefer list.deinit(self.allocator);

        try list.appendSlice(self.allocator, "{\"resourceSpans\":[{\"resource\":{\"attributes\":[{\"key\":\"service.name\",\"value\":{\"stringValue\":");
        try appendJsonString(self.allocator, &list, self.service_name);
        try list.appendSlice(self.allocator, "}}");
        if (self.deployment_environment.len > 0) {
            try list.appendSlice(self.allocator, ",{\"key\":\"deployment.environment\",\"value\":{\"stringValue\":");
            try appendJsonString(self.allocator, &list, self.deployment_environment);
            try list.appendSlice(self.allocator, "}}");
        }
        if (self.service_version.len > 0) {
            try list.appendSlice(self.allocator, ",{\"key\":\"service.version\",\"value\":{\"stringValue\":");
            try appendJsonString(self.allocator, &list, self.service_version);
            try list.appendSlice(self.allocator, "}}");
        }
        try list.appendSlice(self.allocator, "]},\"scopeSpans\":[{\"spans\":[");

        var first_span = true;
        for (spans) |span| {
            if (!span.sampled) continue;
            if (!first_span) try list.appendSlice(self.allocator, ",");
            first_span = false;
            const tid = try span.trace_id.toString(self.allocator);
            defer self.allocator.free(tid);
            const sid = try span.span_id.toString(self.allocator);
            defer self.allocator.free(sid);

            const st_ns: u64 = @intCast(@max(0, span.start_time_unix_ns));
            const et_ns: u64 = @intCast(@max(0, span.end_time_unix_ns orelse span.start_time_unix_ns));

            try list.appendSlice(self.allocator, "{\"traceId\":");
            try appendJsonString(self.allocator, &list, tid);
            try list.appendSlice(self.allocator, ",\"spanId\":");
            try appendJsonString(self.allocator, &list, sid);
            if (span.parent_span_id) |parent| {
                const pid = try parent.toString(self.allocator);
                defer self.allocator.free(pid);
                try list.appendSlice(self.allocator, ",\"parentSpanId\":");
                try appendJsonString(self.allocator, &list, pid);
            }
            try list.appendSlice(self.allocator, ",\"name\":");
            try appendJsonString(self.allocator, &list, span.name);
            try list.print(self.allocator, ",\"kind\":{d},\"startTimeUnixNano\":\"{d}\",\"endTimeUnixNano\":\"{d}\"", .{ @backingInt(span.kind), st_ns, et_ns });

            try list.appendSlice(self.allocator, ",\"attributes\":");
            try appendOtlpAttributes(self.allocator, &list, span.attributes);

            try list.appendSlice(self.allocator, ",\"events\":[");
            for (span.events.items, 0..) |event, ei| {
                if (ei > 0) try list.appendSlice(self.allocator, ",");
                const ev_ns: u64 = @intCast(@max(0, event.timestamp_unix_ns));
                try list.print(self.allocator, "{{\"timeUnixNano\":\"{d}\",\"name\":", .{ev_ns});
                try appendJsonString(self.allocator, &list, event.name);
                try list.appendSlice(self.allocator, ",\"attributes\":");
                try appendOtlpAttributes(self.allocator, &list, event.attributes);
                try list.appendSlice(self.allocator, "}");
            }
            try list.appendSlice(self.allocator, "]");

            try list.print(self.allocator, ",\"status\":{{\"code\":{d}", .{otlpStatusCode(span.status)});
            if (span.status_message) |msg| {
                try list.appendSlice(self.allocator, ",\"message\":");
                try appendJsonString(self.allocator, &list, msg);
            }
            try list.appendSlice(self.allocator, "}}");
            try list.appendSlice(self.allocator, "}");
        }

        try list.appendSlice(self.allocator, "]}]}]}");
        return list.toOwnedSlice(self.allocator);
    }

    /// OTLP/HTTP: retryable statuses (throttle + server errors).
    pub fn isRetryableStatus(status_code: u16) bool {
        return status_code == 429 or status_code >= 500;
    }

    /// POST serialized spans to `endpoint_url` (OTLP/HTTP JSON).
    /// Retries on transport errors and retryable HTTP statuses.
    /// No-op (no HTTP) when every span is unsampled.
    pub fn exportSpans(self: *Self, io: std.Io, spans: []const Span, opts: ExportOptions) !void {
        var any_sampled = false;
        for (spans) |s| {
            if (s.sampled) {
                any_sampled = true;
                break;
            }
        }
        if (!any_sampled) return;

        const json = try self.serializeSpansJson(spans);
        defer self.allocator.free(json);
        try self.postJsonWithRetry(io, json, opts);
    }

    fn postOnce(self: *Self, client: *HttpClient, json: []const u8) !HttpClient.HttpResponse {
        var req = HttpClient.HttpRequest.init(self.allocator, "POST", self.endpoint_url);
        defer req.deinit();
        try req.setBody(json);
        try req.setHeader("Content-Type", "application/json");
        for (self.headers) |h| {
            try req.setHeader(h.name, h.value);
        }
        return client.request(req);
    }

    pub fn postJsonWithRetry(self: *Self, io: std.Io, json: []const u8, opts: ExportOptions) !void {
        if (!std.mem.startsWith(u8, self.endpoint_url, "http://") and
            !std.mem.startsWith(u8, self.endpoint_url, "https://"))
        {
            return error.InvalidOtlpEndpoint;
        }

        const client = try self.acquireClient(io, opts.timeout_ms);

        var attempt: u32 = 0;
        const max_attempts: u64 = @as(u64, opts.max_retries) + 1;
        var last_err: anyerror = error.OtlpExportFailed;

        while (@as(u64, attempt) < max_attempts) : (attempt += 1) {
            var resp = self.postOnce(client, json) catch |err| {
                last_err = err;
                if (@as(u64, attempt) + 1 >= max_attempts) return err;
                try sleepBackoff(io, opts.retry_base_ms, attempt);
                continue;
            };
            defer resp.deinit();

            if (resp.isSuccess()) return;

            last_err = error.OtlpExportFailed;
            if (!isRetryableStatus(resp.status_code) or @as(u64, attempt) + 1 >= max_attempts) {
                std.log.warn("OTLP export failed: HTTP {d} endpoint={s}", .{ resp.status_code, self.endpoint_url });
                return error.OtlpExportFailed;
            }
            std.log.warn("OTLP export retryable HTTP {d}, attempt {d}/{d}", .{ resp.status_code, @as(u64, attempt) + 1, max_attempts });
            try sleepBackoff(io, opts.retry_base_ms, attempt);
        }
        return last_err;
    }
};

fn sleepBackoff(io: std.Io, base_ms: u64, attempt: u32) !void {
    const shift: u6 = @intCast(@min(attempt, 6));
    const delay_ms = base_ms *| (@as(u64, 1) << shift);
    const delay_ns = delay_ms *| std.time.ns_per_ms;
    try std.Io.sleep(io, .{ .nanoseconds = @intCast(delay_ns) }, .real);
}

test "OtlpExporter JSON serialization" {
    const allocator = std.testing.allocator;
    var exporter = try OtlpExporter.init(allocator, "shop-service", "http://localhost:4318/v1/traces");
    defer exporter.deinit();

    var tracer = try DistributedTracer.init(allocator, "test-tracer", "shop-service", std.testing.io);
    defer tracer.deinit();

    const span = try tracer.startTrace("GET /api/users");
    defer {
        tracer.endSpan(span);
        span.deinit(allocator);
        allocator.destroy(span);
    }
    try span.setAttribute(allocator, "http.method", "GET");
    try span.addEvent(allocator, "handler.enter");
    span.setKind(.server);
    try span.setStatusMessage(allocator, .ERROR, "boom");
    span.end();

    const spans = &[_]Span{span.*};
    const json = try exporter.serializeSpansJson(spans);
    defer allocator.free(json);

    try std.testing.expect(std.mem.containsAtLeast(u8, json, 1, "shop-service"));
    try std.testing.expect(std.mem.containsAtLeast(u8, json, 1, "GET /api/users"));
    try std.testing.expect(std.mem.containsAtLeast(u8, json, 1, "http.method"));
    try std.testing.expect(std.mem.containsAtLeast(u8, json, 1, "handler.enter"));
    try std.testing.expect(std.mem.containsAtLeast(u8, json, 1, "\"kind\":2"));
    try std.testing.expect(std.mem.containsAtLeast(u8, json, 1, "\"status\":{\"code\":2,\"message\":\"boom\"}"));
    // Unix-epoch ns for 2020..2100 is roughly 1.5e18 .. 4e18 — not monotonic ~1e19.
    const marker = "\"startTimeUnixNano\":\"";
    const idx = std.mem.indexOf(u8, json, marker) orelse return error.TestUnexpectedResult;
    const start = idx + marker.len;
    const end = std.mem.indexOfScalar(u8, json[start..], '"') orelse return error.TestUnexpectedResult;
    const st = try std.fmt.parseInt(u64, json[start .. start + end], 10);
    try std.testing.expect(st > 1_500_000_000_000_000_000);
    try std.testing.expect(st < 4_000_000_000_000_000_000);
}

test "OtlpExporter.init releases the first copy when the second allocation fails" {
    const Scan = struct {
        fn run(a: std.mem.Allocator) !void {
            var exporter = try OtlpExporter.init(a, "svc", "http://127.0.0.1:4318/v1/traces");
            exporter.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Scan.run, .{});
}

test "OtlpExporter emits deployment.environment resource attr" {
    const allocator = std.testing.allocator;
    var exporter = try OtlpExporter.initWith(allocator, .{
        .service_name = "svc",
        .endpoint_url = "http://127.0.0.1:4318/v1/traces",
        .deployment_environment = "staging",
    });
    defer exporter.deinit();
    var tracer = try DistributedTracer.init(allocator, "t", "svc", std.testing.io);
    defer tracer.deinit();
    const span = try tracer.startTrace("x");
    defer {
        tracer.endSpan(span);
        span.deinit(allocator);
        allocator.destroy(span);
    }
    span.end();
    const json = try exporter.serializeSpansJson(&.{span.*});
    defer allocator.free(json);
    try std.testing.expect(std.mem.containsAtLeast(u8, json, 1, "deployment.environment"));
    try std.testing.expect(std.mem.containsAtLeast(u8, json, 1, "staging"));
}

test "OtlpExporter emits service.version resource attr" {
    const allocator = std.testing.allocator;
    var exporter = try OtlpExporter.initWith(allocator, .{
        .service_name = "svc",
        .endpoint_url = "http://127.0.0.1:4318/v1/traces",
        .service_version = "0.43.17",
    });
    defer exporter.deinit();
    var tracer = try DistributedTracer.init(allocator, "t", "svc", std.testing.io);
    defer tracer.deinit();
    const span = try tracer.startTrace("y");
    defer {
        tracer.endSpan(span);
        span.deinit(allocator);
        allocator.destroy(span);
    }
    span.end();
    const json = try exporter.serializeSpansJson(&.{span.*});
    defer allocator.free(json);
    try std.testing.expect(std.mem.containsAtLeast(u8, json, 1, "service.version"));
    try std.testing.expect(std.mem.containsAtLeast(u8, json, 1, "0.43.17"));
}

test "OtlpExporter skips unsampled spans" {
    const allocator = std.testing.allocator;
    var exporter = try OtlpExporter.init(allocator, "svc", "http://127.0.0.1:4318/v1/traces");
    defer exporter.deinit();

    var tracer = try DistributedTracer.init(allocator, "t", "svc", std.testing.io);
    defer tracer.deinit();
    tracer.sample_probability = 0.0;
    const span = try tracer.startTrace("drop-me");
    defer {
        tracer.endSpan(span);
        span.deinit(allocator);
        allocator.destroy(span);
    }
    span.end();
    const json = try exporter.serializeSpansJson(&.{span.*});
    defer allocator.free(json);
    try std.testing.expect(std.mem.containsAtLeast(u8, json, 1, "\"spans\":[]"));
    try std.testing.expect(!std.mem.containsAtLeast(u8, json, 1, "drop-me"));
}

test "OtlpExporter.initWith copies headers" {
    const allocator = std.testing.allocator;
    var exporter = try OtlpExporter.initWith(allocator, .{
        .service_name = "svc",
        .endpoint_url = "http://127.0.0.1:4318/v1/traces",
        .headers = &.{
            .{ .name = "Authorization", .value = "Bearer tok" },
            .{ .name = "X-Scope-OrgID", .value = "1" },
        },
    });
    defer exporter.deinit();
    try std.testing.expect(exporter.headers.len == 2);
    try std.testing.expectEqualStrings("Authorization", exporter.headers[0].name);
    try std.testing.expectEqualStrings("Bearer tok", exporter.headers[0].value);
    try std.testing.expectEqualStrings("X-Scope-OrgID", exporter.headers[1].name);
}

test "OtlpExporter isRetryableStatus" {
    try std.testing.expect(OtlpExporter.isRetryableStatus(429));
    try std.testing.expect(OtlpExporter.isRetryableStatus(503));
    try std.testing.expect(!OtlpExporter.isRetryableStatus(200));
    try std.testing.expect(!OtlpExporter.isRetryableStatus(400));
}

test "OtlpExporter accepts https endpoint (routes via HttpClient TLS)" {
    const allocator = std.testing.allocator;
    var exporter = try OtlpExporter.init(allocator, "svc", "https://collector.example/v1/traces");
    defer exporter.deinit();
    if (exporter.postJsonWithRetry(std.testing.io, "{}", .{ .max_retries = 0 })) |_| {
        return error.ExpectedFailure;
    } else |err| {
        try std.testing.expect(err != error.OtlpTlsNotSupported);
        try std.testing.expect(err != error.InvalidOtlpEndpoint);
    }
}

// ── resident-client connection reuse ─────────────────────────────────────────

/// Loopback HTTP server that counts TCP accepts: it answers every request on a
/// connection with `payload` and leaves the connection open (HTTP/1.1
/// keep-alive). One accept for N requests means the client pooled its
/// connection; N accepts means it dialed per request.
const ReuseProbeServer = struct {
    listener: *std.Io.net.Server,
    payload: []const u8,
    accepts: std.atomic.Value(usize) = .init(0),
    requests: std.atomic.Value(usize) = .init(0),

    fn run(ctx: *@This()) void {
        var first = true;
        while (true) {
            // The first accept waits for the client; afterwards only a short
            // grace period, so a finished test ends instead of hanging on join.
            const wait_ms: i32 = if (first) 5000 else 300;
            first = false;
            if (!probeWaitReadable(ctx.listener.socket.handle, wait_ms)) return;
            const accepted = ctx.listener.accept(std.testing.io) catch return;
            _ = ctx.accepts.fetchAdd(1, .monotonic);
            while (probeReadRequest(accepted)) {
                _ = ctx.requests.fetchAdd(1, .monotonic);
                probeWriteAll(accepted.socket.handle, ctx.payload);
            }
            accepted.close(std.testing.io);
        }
    }
};

/// Poll/read/write by raw syscall: this runs on a thread that shares the testing
/// io scheduler with the test thread, where an io-path read can stall (same
/// reason the HttpClient framing probes do it).
fn probeWaitReadable(fd: std.posix.socket_t, timeout_ms: i32) bool {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    const n = std.posix.poll(&fds, timeout_ms) catch return false;
    return n > 0;
}

/// Read exactly one request — the head plus the body its `Content-Length`
/// promises — so a reused connection starts the next request byte-aligned.
/// False when the peer closed instead of sending one.
fn probeReadRequest(accepted: std.Io.net.Stream) bool {
    var buf: [4096]u8 = undefined;
    var total: usize = 0;
    var body_len: ?usize = null;
    while (total < buf.len) {
        if (!probeWaitReadable(accepted.socket.handle, 1000)) return false;
        const n = std.posix.read(accepted.socket.handle, buf[total..]) catch return false;
        if (n == 0) return false;
        total += n;
        const head_end = std.mem.indexOf(u8, buf[0..total], "\r\n\r\n") orelse continue;
        if (body_len == null) {
            body_len = if (probeHeaderValue(buf[0..head_end], "content-length")) |v|
                std.fmt.parseInt(usize, v, 10) catch 0
            else
                0;
        }
        if (total >= head_end + 4 + body_len.?) return true;
    }
    return false;
}

/// Case-insensitive value of `name` inside a raw request head.
fn probeHeaderValue(head: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitSequence(u8, head, "\r\n");
    while (it.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), name)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

fn probeWriteAll(fd: std.posix.socket_t, bytes: []const u8) void {
    var sent: usize = 0;
    while (sent < bytes.len) {
        const rc = std.posix.system.write(fd, bytes.ptr + sent, bytes.len - sent);
        if (std.posix.errno(rc) != .SUCCESS) return;
        const n: usize = @intCast(rc);
        if (n == 0) return;
        sent += n;
    }
}

test "OtlpExporter reuses one connection across exports (resident client)" {
    const allocator = std.testing.allocator;
    if (!@import("../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    const io = std.testing.io;
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var url_buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1/traces", .{port});

    var server = ReuseProbeServer{
        .listener = &listener,
        .payload = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK",
    };
    const th = try std.Thread.spawn(.{}, ReuseProbeServer.run, .{&server});
    var joined = false;
    defer if (!joined) th.join();

    {
        var exporter = try OtlpExporter.init(allocator, "svc", url);
        defer exporter.deinit();

        var tracer = try DistributedTracer.init(allocator, "reuse", "svc", std.testing.io);
        defer tracer.deinit();
        const span = try tracer.startTrace("otlp.reuse");
        defer {
            tracer.endSpan(span);
            span.deinit(allocator);
            allocator.destroy(span);
        }

        for (0..3) |_| {
            try exporter.exportSpans(io, &.{span.*}, .{ .max_retries = 0, .timeout_ms = 2_000 });
        }

        // Three exports, one socket: the pool's own per-connection counter is the
        // reading that says the same connection served all three (a re-dial would
        // have restarted it at 1). `std.testing.allocator` fails this test if
        // `deinit` below misses the client it allocates.
        const client = exporter.client.load(.acquire) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 1), client.connection_pool.idle_connections.items.len);
        try std.testing.expectEqual(@as(u64, 3), client.connection_pool.idle_connections.items[0].request_count);
    }

    // `deinit` closed the pooled connection, so the probe's read sees EOF and
    // its accept loop ends.
    th.join();
    joined = true;
    try std.testing.expectEqual(@as(usize, 1), server.accepts.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 3), server.requests.load(.monotonic));
}

// Lazy creation is the one place where two threads touch the same field at
// once, so it gets a real race rather than an argument: every thread must come
// away with the same client. `std.testing.allocator` fails this test on any
// leaked byte, which is what catches a thread that lost the race and did not
// free the client it built.
test "OtlpExporter's first-use race publishes one client for every thread" {
    const allocator = std.testing.allocator;
    const thread_count = 8;

    var exporter = try OtlpExporter.init(allocator, "svc", "http://127.0.0.1:1/v1/traces");
    defer exporter.deinit();

    const Race = struct {
        exporter: *OtlpExporter,
        io: std.Io,
        gate: *std.atomic.Value(bool),
        results: *[thread_count]?*HttpClient,

        fn run(self: *@This(), slot: usize) void {
            // Line the threads up so they reach the first-use branch together.
            while (!self.gate.load(.acquire)) std.atomic.spinLoopHint();
            self.results[slot] = self.exporter.acquireClient(self.io, 1_000) catch null;
        }
    };

    var gate = std.atomic.Value(bool).init(false);
    var results: [thread_count]?*HttpClient = @splat(null);
    var race = Race{
        .exporter = &exporter,
        .io = std.testing.io,
        .gate = &gate,
        .results = &results,
    };

    var threads: [thread_count]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| thread.* = try std.Thread.spawn(.{}, Race.run, .{ &race, i });
    gate.store(true, .release);
    for (&threads) |*thread| thread.join();

    const first = results[0] orelse return error.TestUnexpectedResult;
    for (results) |maybe_client| {
        const client = maybe_client orelse return error.TestUnexpectedResult;
        try std.testing.expect(first == client);
    }
    try std.testing.expect(exporter.client.load(.acquire).? == first);
}

test "OtlpExporter live HTTP export" {
    const builtin = @import("builtin");
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const ep_c = std.c.getenv("OTLP_ENDPOINT") orelse return error.SkipZigTest;
    const ep = std.mem.span(ep_c);
    if (ep.len == 0) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var exporter = try OtlpExporter.init(allocator, "zmodu-test", ep);
    defer exporter.deinit();

    var tracer = try DistributedTracer.init(allocator, "live", "zmodu-test", std.testing.io);
    defer tracer.deinit();
    const span = try tracer.startTrace("otlp.live");
    defer {
        tracer.endSpan(span);
        span.deinit(allocator);
        allocator.destroy(span);
    }

    try exporter.exportSpans(io, &.{span.*}, .{ .max_retries = 1, .timeout_ms = 2_000 });
}

test "OtlpExporter.initWith headers leaks nothing on any allocation failure" {
    const Scan = struct {
        fn run(a: std.mem.Allocator) !void {
            var exporter = try OtlpExporter.initWith(a, .{
                .service_name = "svc",
                .endpoint_url = "http://127.0.0.1:4318/v1/traces",
                .headers = &.{
                    .{ .name = "Authorization", .value = "Bearer tok" },
                    .{ .name = "X-Tenant", .value = "t1" },
                },
            });
            exporter.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Scan.run, .{});
}
