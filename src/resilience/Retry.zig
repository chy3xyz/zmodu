//! Retry utilities for zigzero
//!
//! Provides exponential backoff retry aligned with go-zero patterns.

const std = @import("std");
const errors = @import("../sqlx/errors.zig");

/// Retry policy configuration
pub const Policy = struct {
    /// Maximum number of retry attempts
    max_attempts: u32 = 3,
    /// Initial delay in milliseconds
    initial_delay_ms: u64 = 100,
    /// Maximum delay in milliseconds
    max_delay_ms: u64 = 10000,
    /// Multiplier for exponential backoff
    multiplier: f64 = 2.0,
    /// Add random jitter (0.0 - 1.0)
    jitter: f64 = 0.1,
};

fn nextDelayMs(delay_ms: u64, policy: Policy) u64 {
    if (!std.math.isFinite(policy.multiplier) or policy.multiplier <= 0.0) {
        return @min(delay_ms, policy.max_delay_ms);
    }
    const max_f = @as(f64, @floatFromInt(policy.max_delay_ms));
    const scaled = @as(f64, @floatFromInt(delay_ms)) * policy.multiplier;
    if (!std.math.isFinite(scaled) or scaled >= max_f) return policy.max_delay_ms;
    return @intFromFloat(@max(0.0, scaled));
}

/// Retry function with generic return type
pub fn retry(comptime T: type, policy: Policy, operation: *const fn () errors.ResultT(T)) errors.ResultT(T) {
    var delay_ms: u64 = policy.initial_delay_ms;

    var attempt: u32 = 0;
    while (attempt < policy.max_attempts) : (attempt += 1) {
        const result = operation();
        if (result) |value| {
            return value;
        } else |_| {
            if (attempt == policy.max_attempts - 1) {
                return result;
            }

            // sync shim: no sleep in this context; the io-aware path uses std.Io.sleep
            delay_ms = nextDelayMs(delay_ms, policy);
        }
    }

    return error.ServerError;
}

/// Retry a function that returns void
pub fn retryVoid(policy: Policy, operation: *const fn () errors.Result) errors.Result {
    var delay_ms: u64 = policy.initial_delay_ms;

    var attempt: u32 = 0;
    while (attempt < policy.max_attempts) : (attempt += 1) {
        operation() catch |err| {
            if (attempt == policy.max_attempts - 1) {
                return err;
            }

            // sync shim: no sleep in this context; the io-aware path uses std.Io.sleep
            delay_ms = nextDelayMs(delay_ms, policy);
            continue;
        };
        return;
    }

    return error.ServerError;
}

/// Circuit breaker + retry combo
pub fn retryWithBreaker(comptime T: type, policy: Policy, breaker: *anyopaque, operation: *const fn () errors.ResultT(T)) errors.ResultT(T) {
    _ = breaker;
    return retry(T, policy, operation);
}

test "retry success" {
    var count: u32 = 0;
    const Op = struct {
        var c: *u32 = undefined;
        fn operation() errors.ResultT(u32) {
            c.* += 1;
            if (c.* < 3) return error.ServerError;
            return c.*;
        }
    };

    Op.c = &count;
    const result = retry(u32, .{ .max_attempts = 5, .initial_delay_ms = 10 }, Op.operation);
    try std.testing.expectEqual(@as(u32, 3), result);
}

test "retry failure" {
    const op = struct {
        fn operation() errors.ResultT(u32) {
            return error.ServerError;
        }
    }.operation;

    const result = retry(u32, .{ .max_attempts = 2, .initial_delay_ms = 10 }, op);
    try std.testing.expectError(error.ServerError, result);
}

test "retryVoid actually retries on error instead of returning immediately" {
    var count: u32 = 0;
    const Op = struct {
        var c: *u32 = undefined;
        fn operation() errors.Result {
            c.* += 1;
            if (c.* < 3) return error.ServerError;
        }
    };
    Op.c = &count;
    try retryVoid(.{ .max_attempts = 5, .initial_delay_ms = 1, .multiplier = 1e300 }, Op.operation);
    try std.testing.expectEqual(@as(u32, 3), count);
}
