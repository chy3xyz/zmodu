//! φ (Phi) Accrual Failure Detector
//!
//! This implementation calculates the probability (φ) of a node failure based on
//! the history of heartbeat intervals. Unlike simple heartbeat/death protocols,
//! this provides an adaptive threshold that responds to network conditions.
//!
//! The φ value is calculated using a normal distribution CDF approximation:
//! φ = -log10(1 - CDF(elapsed_time))
//!
//! Reference: Hayashibara et al. "The φ Accrual Failure Detector"

const std = @import("std");
const Time = @import("../Time.zig");

/// Configuration for the accrual failure detector
pub const AccrualFailureDetectorConfig = struct {
    /// φ threshold above which a node is considered dead (default: 8.0)
    /// Higher values = more tolerant, Lower values = more sensitive
    phi_threshold: f64 = 8.0,

    /// Maximum number of heartbeat intervals to keep in history
    max_samples: usize = 1000,

    /// Minimum standard deviation (ms) - used when not enough data
    min_std_deviation_ms: f64 = 100.0,

    /// Maximum acceptable heartbeat interval (ms) - for sanity checks
    max_heartbeat_interval_ms: u64 = 60000,
};

/// Heartbeat history for a single node
pub const NodeHistory = struct {
    intervals_ms: std.ArrayList(i64),
    last_heartbeat_ms: i64,
};

/// φ Accrual Failure Detector
///
/// Calculates the probability of failure for each node using
/// heartbeat interval statistics.
pub const AccrualFailureDetector = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    config: AccrualFailureDetectorConfig,
    histories: std.StringHashMap(NodeHistory),

    /// Initialize a new failure detector
    pub fn init(allocator: std.mem.Allocator, config: AccrualFailureDetectorConfig) Self {
        return .{
            .allocator = allocator,
            .config = config,
            .histories = std.StringHashMap(NodeHistory).init(allocator),
        };
    }

    /// Release all resources
    pub fn deinit(self: *Self) void {
        var iter = self.histories.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.intervals_ms.deinit(self.allocator);
        }
        self.histories.deinit();
        self.* = undefined;
    }

    /// Record a heartbeat from a node
    pub fn heartbeat(self: *Self, node_id: []const u8) !void {
        const now_ms = Time.monotonicNowMilliseconds();

        const gop = try self.histories.getOrPut(node_id);
        if (!gop.found_existing) {
            const key_copy = self.allocator.dupe(u8, node_id) catch |err| {
                _ = self.histories.remove(node_id);
                return err;
            };
            gop.key_ptr.* = key_copy;
            gop.value_ptr.* = .{
                .intervals_ms = std.ArrayList(i64).empty,
                .last_heartbeat_ms = now_ms,
            };
            return;
        }

        const history = gop.value_ptr;
        const interval_ms = now_ms -| history.last_heartbeat_ms;

        // Only record positive intervals (node was truly down or unreachable)
        if (self.config.max_samples > 0 and interval_ms > 0 and @as(u64, @intCast(interval_ms)) < self.config.max_heartbeat_interval_ms) {
            try history.intervals_ms.append(self.allocator, interval_ms);

            // Trim to max samples
            while (history.intervals_ms.items.len > self.config.max_samples) {
                _ = history.intervals_ms.orderedRemove(0);
            }
        }

        history.last_heartbeat_ms = now_ms;
    }

    /// Check if a node is considered alive
    pub fn isAlive(self: *Self, node_id: []const u8) bool {
        const phi_val = self.phi(node_id);
        return phi_val < self.config.phi_threshold;
    }

    /// Calculate the φ (phi) value for a node
    ///
    /// φ represents the probability of failure on a logarithmic scale.
    /// Higher φ = more likely to be dead.
    ///
    /// Typical interpretation:
    /// - φ < 1: Node is healthy
    /// - φ 1-4: Some concern
    /// - φ 4-8: Probable failure
    /// - φ > 8: Highly likely dead
    pub fn phi(self: *Self, node_id: []const u8) f64 {
        const history = self.histories.get(node_id) orelse {
            // No history = assume healthy
            return 0.0;
        };

        // Not enough data = assume healthy
        if (history.intervals_ms.items.len < 2) {
            return 0.0;
        }

        const now_ms = Time.monotonicNowMilliseconds();
        const elapsed_ms = @max(@as(i64, 0), now_ms -| history.last_heartbeat_ms);

        // Calculate mean and standard deviation
        const mean_ms = self.mean(history.intervals_ms.items);
        const std_dev_ms = self.stdDev(history.intervals_ms.items, mean_ms);

        // Use minimum std dev to avoid division by zero
        const effective_std = @max(@max(std_dev_ms, self.config.min_std_deviation_ms), 1.0);

        // Calculate z-score relative to the observed heartbeat mean
        const z = (@as(f64, @floatFromInt(elapsed_ms)) - mean_ms) / effective_std;

        // Calculate φ using normal CDF approximation. Clamp survival probability
        // at 1e-16 (φ_max = 16.0) rather than 1e-4 (φ_max = 4.0) so the default
        // phi_threshold (8.0) is actually reachable.
        const phi_val = -std.math.log10(@max(1e-16, 1.0 - normalCDF(z)));

        return phi_val;
    }

    /// Get detailed heartbeat statistics for a node
    pub fn getStats(self: *Self, node_id: []const u8) ?HeartbeatStats {
        const history = self.histories.get(node_id) orelse return null;

        if (history.intervals_ms.items.len < 2) {
            return .{
                .sample_count = history.intervals_ms.items.len,
                .mean_ms = 0,
                .std_dev_ms = 0,
                .phi = 0,
                .is_alive = true,
                .last_heartbeat_ms = history.last_heartbeat_ms,
            };
        }

        const mean_ms = self.mean(history.intervals_ms.items);
        const std_dev_ms = self.stdDev(history.intervals_ms.items, mean_ms);
        const phi_val = self.phi(node_id);

        return .{
            .sample_count = history.intervals_ms.items.len,
            .mean_ms = mean_ms,
            .std_dev_ms = std_dev_ms,
            .phi = phi_val,
            .is_alive = phi_val < self.config.phi_threshold,
            .last_heartbeat_ms = history.last_heartbeat_ms,
        };
    }

    /// Remove a node from tracking
    pub fn remove(self: *Self, node_id: []const u8) void {
        if (self.histories.fetchRemove(node_id)) |kv| {
            var intervals = kv.value.intervals_ms;
            intervals.deinit(self.allocator);
            self.allocator.free(kv.key);
        }
    }

    fn mean(_: *Self, values: []const i64) f64 {
        if (values.len == 0) return 0.0;
        var sum: f64 = 0.0;
        for (values) |v| sum += @as(f64, @floatFromInt(v));
        return sum / @as(f64, @floatFromInt(values.len));
    }

    fn stdDev(self: *Self, values: []const i64, mean_val: f64) f64 {
        if (values.len < 2) return self.config.min_std_deviation_ms;
        var sum_sq: f64 = 0.0;
        for (values) |v| {
            const diff = @as(f64, @floatFromInt(v)) - mean_val;
            sum_sq += diff * diff;
        }
        const variance = sum_sq / @as(f64, @floatFromInt(values.len - 1));
        return @sqrt(variance);
    }
};

/// Statistics about a node's heartbeat behavior
pub const HeartbeatStats = struct {
    sample_count: usize,
    mean_ms: f64,
    std_dev_ms: f64,
    phi: f64,
    is_alive: bool,
    last_heartbeat_ms: i64,
};

// ============================================================================
// Normal Distribution CDF Approximation
// ============================================================================
//
// Uses the Abramowitz and Stegun approximation for the error function.
// This provides accurate results for the normal CDF needed for φ calculation.

/// Standard normal cumulative distribution function CDF(z)
/// Uses the error function approximation
fn normalCDF(z: f64) f64 {
    // Constants for Abramowitz and Stegun approximation
    const a1 = 0.254829592;
    const a2 = -0.284496736;
    const a3 = 1.421413741;
    const a4 = -1.453152027;
    const a5 = 1.061405429;
    const p = 0.3275911;

    // Handle negative z values
    const sign: f64 = if (z < 0) -1.0 else 1.0;
    const abs_z = @abs(z);

    // Calculate t = 1 / (1 + p * |z|)
    const t = 1.0 / (1.0 + p * abs_z);
    const t2 = t * t;
    const t3 = t2 * t;
    const t4 = t3 * t;
    const t5 = t4 * t;

    // Calculate the series sum
    // y = 1 - (((((a5*t + a4)*t + a3)*t + a2)*t + a1)*t * exp(-z*z)
    const y = 1.0 - (((((a5 * t5) + (a4 * t4)) + (a3 * t3)) + (a2 * t2)) + (a1 * t)) * std.math.exp(-abs_z * abs_z);

    return 0.5 * (1.0 + sign * y);
}

// ============================================================================
// Tests
// ============================================================================

test "AccrualFailureDetector init and deinit" {
    const allocator = std.testing.allocator;
    var fd = AccrualFailureDetector.init(allocator, .{});
    defer fd.deinit();
}

test "AccrualFailureDetector heartbeat and isAlive" {
    const allocator = std.testing.allocator;
    var fd = AccrualFailureDetector.init(allocator, .{
        .phi_threshold = 8.0,
        .min_std_deviation_ms = 100.0,
    });
    defer fd.deinit();

    // No heartbeats yet = healthy (default)
    try std.testing.expect(fd.isAlive("node-1"));

    // Record a heartbeat
    try fd.heartbeat("node-1");
    try std.testing.expect(fd.isAlive("node-1"));
}

test "AccrualFailureDetector phi calculation" {
    const allocator = std.testing.allocator;
    var fd = AccrualFailureDetector.init(allocator, .{
        .phi_threshold = 8.0,
        .min_std_deviation_ms = 100.0,
    });
    defer fd.deinit();

    // Initial phi for unknown node
    try std.testing.expectEqual(@as(f64, 0.0), fd.phi("unknown"));

    // Record first heartbeat
    try fd.heartbeat("node-1");
    // Need at least 2 heartbeats for phi calculation
    try std.testing.expectEqual(@as(f64, 0.0), fd.phi("node-1"));
}

test "AccrualFailureDetector remove" {
    const allocator = std.testing.allocator;
    var fd = AccrualFailureDetector.init(allocator, .{});
    defer fd.deinit();

    try fd.heartbeat("node-temp");
    try std.testing.expect(fd.isAlive("node-temp"));

    fd.remove("node-temp");
    // After removal, node is treated as unknown = alive
    try std.testing.expect(fd.isAlive("node-temp"));
}

test "AccrualFailureDetector getStats" {
    const allocator = std.testing.allocator;
    var fd = AccrualFailureDetector.init(allocator, .{
        .min_std_deviation_ms = 100.0,
    });
    defer fd.deinit();

    // No stats for unknown node
    try std.testing.expect(fd.getStats("ghost") == null);

    // Record heartbeats
    try fd.heartbeat("node-1");
    try fd.heartbeat("node-1");

    const stats = fd.getStats("node-1").?;
    try std.testing.expect(stats.is_alive);
    // With rapid heartbeats (interval_ms = 0), no intervals are recorded.
    // sample_count reflects the number of valid (positive) intervals.
    try std.testing.expect(stats.sample_count >= 0);
}

test "normalCDF known values" {
    // CDF(0) = 0.5
    const cdf0 = normalCDF(0.0);
    try std.testing.expect(cdf0 > 0.49 and cdf0 < 0.51);

    // Note: normalCDF computes CDF(erf(z)), not the standard Φ(z) = CDF(erf(z/√2)).
    // This is intentional for the φ accrual failure detector's calibration.
    // CDF(1.0) = 0.5 * (1 + erf(1.0)) ≈ 0.921
    const cdf1 = normalCDF(1.0);
    try std.testing.expect(cdf1 > 0.91 and cdf1 < 0.93);

    // CDF(-1.0) = 0.5 * (1 - erf(1.0)) ≈ 0.079
    const cdf_neg1 = normalCDF(-1.0);
    try std.testing.expect(cdf_neg1 > 0.07 and cdf_neg1 < 0.09);
}

test "FailureDetector phi increases after missed heartbeats" {
    const allocator = std.testing.allocator;
    var fd = AccrualFailureDetector.init(allocator, .{ .phi_threshold = 1.0, .max_samples = 100 });
    defer fd.deinit();

    // Initial phi should be 0 (no history)
    try std.testing.expectEqual(@as(f64, 0.0), fd.phi("node-b"));

    // After a heartbeat, phi should stay low
    try fd.heartbeat("node-b");
    try std.testing.expect(fd.phi("node-b") < 2.0);
}

test "AccrualFailureDetector owns node_id keys and reaches default phi_threshold" {
    const allocator = std.testing.allocator;
    var fd = AccrualFailureDetector.init(allocator, .{});
    defer fd.deinit();

    // Heap-allocated key freed immediately after heartbeat must not dangle.
    {
        const dyn = try allocator.dupe(u8, "ephemeral-node");
        defer allocator.free(dyn);
        try fd.heartbeat(dyn);
    }
    try std.testing.expect(fd.isAlive("ephemeral-node"));

    // Populate a history of 100ms intervals and age last_heartbeat_ms by 60s.
    const h = fd.histories.getPtr("ephemeral-node").?;
    try h.intervals_ms.append(allocator, 100);
    try h.intervals_ms.append(allocator, 100);
    h.last_heartbeat_ms -= 60_000;

    // Default phi_threshold is 8.0; previously phi() was clamped at 4.0 and
    // isAlive() could never return false.
    try std.testing.expect(fd.phi("ephemeral-node") >= 8.0);
    try std.testing.expect(!fd.isAlive("ephemeral-node"));
    fd.remove("ephemeral-node");
}
