//! Minimal circuit breaker adapter for sqlx (zigzero-compatible API)

const std = @import("std");
const Time = @import("../core/Time.zig");

/// Simple circuit breaker compatible with zigzero sqlx expectations.
///
/// Does not store `std.Io`: callers pass the live `Io` into `allow` /
/// `recordSuccess` / `recordFailure` so futex waits always use a handle
/// that outlives the call (typically `Client.io`).
pub const CircuitBreaker = struct {
    const Self = @This();

    state: enum { closed, open, half_open } = .closed,
    failure_count: u32 = 0,
    success_count: u32 = 0,
    failure_threshold: u32 = 5,
    success_threshold: u32 = 2,
    timeout_ms: u64 = 5000,
    last_failure_ms: i64 = 0,
    /// Single-probe gate while `.half_open` so recovery doesn't trigger a thundering herd.
    half_open_in_flight: bool = false,
    mutex: std.Io.Mutex = .init,

    pub fn new() Self {
        return .{};
    }

    /// Read-only availability check that does NOT transition `.open -> .half_open`
    /// or consume the single `.half_open` probe slot. Used by read-replica routing
    /// (`Client.readTarget`) before delegating to the replica's own `allow()` call.
    pub fn isAvailable(self: *Self, io: std.Io) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        return switch (self.state) {
            .closed => true,
            .half_open => !self.half_open_in_flight,
            .open => Time.monotonicNowMilliseconds() - self.last_failure_ms >= @as(i64, @intCast(self.timeout_ms)),
        };
    }

    /// Release an in-flight `.half_open` probe slot without counting a failure
    /// or success (e.g. when the database answered with an acceptable domain
    /// error like `error.NotFound`, proving the transport is healthy).
    pub fn releaseProbe(self: *Self, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (self.state == .half_open) {
            self.half_open_in_flight = false;
        }
    }

    pub fn allow(self: *Self, io: std.Io) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        switch (self.state) {
            .closed => return true,
            .half_open => {
                if (self.half_open_in_flight) return false;
                self.half_open_in_flight = true;
                return true;
            },
            .open => {
                const now = Time.monotonicNowMilliseconds();
                if (now - self.last_failure_ms >= @as(i64, @intCast(self.timeout_ms))) {
                    self.state = .half_open;
                    self.success_count = 0;
                    self.half_open_in_flight = true;
                    return true;
                }
                return false;
            },
        }
    }

    pub fn recordSuccess(self: *Self, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        switch (self.state) {
            .closed => {
                self.failure_count = 0;
            },
            .half_open => {
                self.half_open_in_flight = false;
                self.success_count += 1;
                if (self.success_count >= self.success_threshold) {
                    self.state = .closed;
                    self.failure_count = 0;
                    self.success_count = 0;
                }
            },
            .open => {},
        }
    }

    pub fn recordFailure(self: *Self, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        self.failure_count += 1;
        self.last_failure_ms = Time.monotonicNowMilliseconds();

        switch (self.state) {
            .closed => {
                if (self.failure_count >= self.failure_threshold) {
                    self.state = .open;
                }
            },
            .half_open => {
                self.state = .open;
                self.success_count = 0;
                self.half_open_in_flight = false;
            },
            .open => {},
        }
    }
};

test "CircuitBreaker opens after threshold failures and rejects" {
    var cb = CircuitBreaker.new();
    cb.failure_threshold = 3;
    try std.testing.expect(cb.allow(std.testing.io));
    cb.recordFailure(std.testing.io);
    cb.recordFailure(std.testing.io);
    try std.testing.expect(cb.allow(std.testing.io));
    cb.recordFailure(std.testing.io);
    try std.testing.expect(!cb.allow(std.testing.io)); // open
}

test "CircuitBreaker half-opens after timeout and closes on success" {
    var cb = CircuitBreaker.new();
    cb.failure_threshold = 2;
    cb.timeout_ms = 1000;
    cb.recordFailure(std.testing.io);
    cb.recordFailure(std.testing.io);
    try std.testing.expect(!cb.allow(std.testing.io)); // open

    // Force the timeout to have elapsed.
    cb.last_failure_ms = @import("../core/Time.zig").monotonicNowSeconds() * 1000 - 5000;
    try std.testing.expect(cb.allow(std.testing.io)); // half-open

    cb.recordSuccess(std.testing.io);
    try std.testing.expect(cb.allow(std.testing.io)); // still half-open (1/2)
    cb.recordSuccess(std.testing.io);
    try std.testing.expect(cb.allow(std.testing.io)); // closed again
}

test "CircuitBreaker half-open failure re-opens" {
    var cb = CircuitBreaker.new();
    cb.failure_threshold = 1;
    cb.timeout_ms = 1000;
    cb.recordFailure(std.testing.io);
    try std.testing.expect(!cb.allow(std.testing.io)); // open
    cb.last_failure_ms = @import("../core/Time.zig").monotonicNowSeconds() * 1000 - 5000;
    try std.testing.expect(cb.allow(std.testing.io)); // half-open
    cb.recordFailure(std.testing.io);
    try std.testing.expect(!cb.allow(std.testing.io)); // back to open
}

test "CircuitBreaker half-open gates concurrent probes and honors sub-second timeout_ms" {
    var cb = CircuitBreaker.new();
    cb.failure_threshold = 1;
    cb.success_threshold = 2;
    cb.timeout_ms = 30;
    cb.recordFailure(std.testing.io);
    try std.testing.expect(!cb.allow(std.testing.io)); // open

    // Sleep past sub-second timeout (would fail with whole-second precision).
    std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(45), .awake) catch |err| {
        std.debug.print("sleep err: {s}\n", .{@errorName(err)});
    };

    // Exactly one probe is allowed in flight while half-open.
    try std.testing.expect(cb.allow(std.testing.io));
    try std.testing.expect(!cb.allow(std.testing.io));

    // Completing the probe releases the half-open gate for the next probe.
    cb.recordSuccess(std.testing.io);
    try std.testing.expect(cb.allow(std.testing.io));
    cb.recordSuccess(std.testing.io);
    try std.testing.expectEqual(@TypeOf(cb.state).closed, cb.state);
}

test "CircuitBreaker isAvailable does not consume half-open probe and releaseProbe frees it" {
    var cb = CircuitBreaker.new();
    cb.failure_threshold = 1;
    cb.success_threshold = 2;
    cb.timeout_ms = 20;
    cb.recordFailure(std.testing.io);
    try std.testing.expect(!cb.isAvailable(std.testing.io));

    std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(30), .awake) catch |err| {
        std.debug.print("sleep err: {s}\n", .{@errorName(err)});
    };

    // Repeated read-only peeks must stay true and keep state `.open` (not consume probe).
    try std.testing.expect(cb.isAvailable(std.testing.io));
    try std.testing.expect(cb.isAvailable(std.testing.io));
    try std.testing.expectEqual(@TypeOf(cb.state).open, cb.state);

    // Acquiring the probe consumes the single half-open slot.
    try std.testing.expect(cb.allow(std.testing.io));
    try std.testing.expect(!cb.isAvailable(std.testing.io));
    try std.testing.expect(!cb.allow(std.testing.io));

    // Releasing the probe (e.g. acceptable domain error) re-opens the slot.
    cb.releaseProbe(std.testing.io);
    try std.testing.expect(cb.isAvailable(std.testing.io));
    try std.testing.expect(cb.allow(std.testing.io));
}
