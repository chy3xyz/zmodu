const std = @import("std");
const Time = @import("../core/Time.zig");
const SpinLock = @import("../core/SpinLock.zig").SpinLock;

/// Bulkhead pattern — semaphore-based concurrency isolation
///
/// Isolate resources by group so a downstream failure cannot exhaust all resources
/// Similar to Resilience4j Bulkhead / Hystrix Thread Pool Isolation
///
/// Usage:
///   var bulkhead = Bulkhead.init(allocator, "db-pool", 10, 5);
///   try bulkhead.acquire();
///   defer bulkhead.release();
/// // ... protected operation ...
///
/// Semaphore capacity semantics:
/// max_concurrent: maximum concurrency
/// max_queue:      wait queue length (0 = no queue, reject immediately)
pub const Bulkhead = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    name: []const u8,
    /// Number of calls currently active
    active_calls: u32,
    /// Maximum concurrency
    max_concurrent: u32,
    /// Maximum wait queue length
    max_queue: u32,
    /// Number of callers currently waiting
    waiting: u32,
    /// Statistics
    stats: BulkheadStats,
    /// Guards active_calls, waiting, and stats across concurrent callers.
    lock: SpinLock = .{},

    pub const BulkheadStats = struct {
        total_acquired: u64 = 0,
        total_rejected: u64 = 0,
        total_released: u64 = 0,
        peak_concurrent: u32 = 0,
        created_at: i64 = 0,
    };

    pub fn init(allocator: std.mem.Allocator, name: []const u8, max_concurrent: u32, max_queue: u32) !Self {
        const name_copy = try allocator.dupe(u8, name);
        errdefer allocator.free(name_copy);

        return .{
            .allocator = allocator,
            .name = name_copy,
            .active_calls = 0,
            .max_concurrent = max_concurrent,
            .max_queue = max_queue,
            .waiting = 0,
            .stats = .{ .created_at = Time.monotonicNowSeconds() },
        };
    }

    pub fn deinit(self: *Self) void {
        self.allocator.free(self.name);
        self.* = undefined;
    }

    /// Try to acquire the semaphore
    /// Returns true on success, false when busy
    pub fn tryAcquire(self: *Self) bool {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.active_calls < self.max_concurrent) {
            self.active_calls += 1;
            self.stats.total_acquired += 1;
            if (self.active_calls > self.stats.peak_concurrent) {
                self.stats.peak_concurrent = self.active_calls;
            }
            return true;
        }
        self.stats.total_rejected += 1;
        return false;
    }

    /// Acquire the semaphore (blocks until a slot is available when queued)
    pub fn acquire(self: *Self) void {
        if (self.tryAcquire()) return;

        self.lock.lock();
        if (self.max_queue > 0 and self.waiting < self.max_queue) {
            self.waiting += 1;
            while (self.active_calls >= self.max_concurrent) {
                self.lock.unlock();
                std.atomic.spinLoopHint();
                self.lock.lock();
            }
            self.waiting -= 1;
            self.active_calls += 1;
            self.stats.total_acquired += 1;
            if (self.active_calls > self.stats.peak_concurrent) {
                self.stats.peak_concurrent = self.active_calls;
            }
            self.lock.unlock();
            return;
        }
        self.stats.total_rejected += 1;
        self.lock.unlock();
    }

    /// Release the semaphore
    pub fn release(self: *Self) void {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.active_calls > 0) {
            self.active_calls -= 1;
            self.stats.total_released += 1;
        }
    }

    /// Get the current number of active calls
    pub fn getActiveCount(self: *Self) u32 {
        self.lock.lock();
        defer self.lock.unlock();
        return self.active_calls;
    }

    /// Get the maximum concurrency
    pub fn getMaxConcurrent(self: *Self) u32 {
        return self.max_concurrent;
    }

    /// Get the current number of waiting callers
    pub fn getWaitingCount(self: *Self) u32 {
        self.lock.lock();
        defer self.lock.unlock();
        return self.waiting;
    }

    /// Get the statistics
    pub fn getStats(self: *Self) BulkheadStats {
        self.lock.lock();
        defer self.lock.unlock();
        return self.stats;
    }

    /// Check whether the bulkhead is full
    pub fn isFull(self: *Self) bool {
        self.lock.lock();
        defer self.lock.unlock();
        return self.active_calls >= self.max_concurrent;
    }

    /// Get the current utilization (0.0-1.0)
    pub fn getUtilization(self: *Self) f64 {
        if (self.max_concurrent == 0) return 0;
        self.lock.lock();
        const active = self.active_calls;
        self.lock.unlock();
        return @as(f64, @floatFromInt(active)) / @as(f64, @floatFromInt(self.max_concurrent));
    }
};

/// BulkheadRegistry — manages multiple Bulkhead instances
pub const BulkheadRegistry = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    bulkheads: std.StringHashMap(*Bulkhead),

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .bulkheads = std.StringHashMap(*Bulkhead).init(allocator),
        };
    }

    pub fn deinit(self: *Self) void {
        var iter = self.bulkheads.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.value_ptr.*.name);
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.bulkheads.deinit();
        self.* = undefined;
    }

    pub fn getOrCreate(self: *Self, name: []const u8, max_concurrent: u32, max_queue: u32) !*Bulkhead {
        if (self.bulkheads.get(name)) |bh| return bh;

        const bh = try self.allocator.create(Bulkhead);
        errdefer self.allocator.destroy(bh);
        bh.* = try Bulkhead.init(self.allocator, name, max_concurrent, max_queue);
        errdefer bh.deinit();
        try self.bulkheads.put(bh.name, bh);
        return bh;
    }

    pub fn get(self: *Self, name: []const u8) ?*Bulkhead {
        return self.bulkheads.get(name);
    }
};

// ─────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────

test "Bulkhead basic acquire release" {
    const allocator = std.testing.allocator;
    var bh = try Bulkhead.init(allocator, "test", 5, 0);
    defer bh.deinit();

    try std.testing.expect(bh.tryAcquire());
    try std.testing.expectEqual(@as(u32, 1), bh.getActiveCount());

    bh.release();
    try std.testing.expectEqual(@as(u32, 0), bh.getActiveCount());
}

test "Bulkhead max concurrent enforcement" {
    const allocator = std.testing.allocator;
    var bh = try Bulkhead.init(allocator, "test", 2, 0);
    defer bh.deinit();

    try std.testing.expect(bh.tryAcquire());
    try std.testing.expect(bh.tryAcquire());
    // The third one should fail
    try std.testing.expect(!bh.tryAcquire());

    try std.testing.expect(bh.isFull());
}

test "Bulkhead stats" {
    const allocator = std.testing.allocator;
    var bh = try Bulkhead.init(allocator, "stats-test", 2, 0);
    defer bh.deinit();

    try std.testing.expect(bh.tryAcquire());
    try std.testing.expect(bh.tryAcquire());
    try std.testing.expect(!bh.tryAcquire()); // rejected

    const stats = bh.getStats();
    try std.testing.expectEqual(@as(u64, 2), stats.total_acquired);
    try std.testing.expectEqual(@as(u64, 1), stats.total_rejected);
    try std.testing.expectEqual(@as(u32, 2), stats.peak_concurrent);
}

test "Bulkhead utilization" {
    const allocator = std.testing.allocator;
    var bh = try Bulkhead.init(allocator, "util", 10, 0);
    defer bh.deinit();

    try std.testing.expect(bh.tryAcquire());
    try std.testing.expect(bh.tryAcquire());

    const util = bh.getUtilization();
    try std.testing.expect(util > 0.19 and util < 0.21); // ~20%
}

test "BulkheadRegistry get or create" {
    const allocator = std.testing.allocator;
    var registry = BulkheadRegistry.init(allocator);
    defer registry.deinit();

    const bh1 = try registry.getOrCreate("db", 10, 5);
    const bh2 = try registry.getOrCreate("db", 10, 5);

    // Should return the same instance
    try std.testing.expect(bh1 == bh2);

    try std.testing.expect(bh1.tryAcquire());
    try std.testing.expectEqual(@as(u32, 1), bh1.getActiveCount());
}

test "Bulkhead queue full rejection" {
    const allocator = std.testing.allocator;
    var bh = try Bulkhead.init(allocator, "queue-test", 3, 2);
    defer bh.deinit();

    // Exhaust concurrent slots
    try std.testing.expect(bh.tryAcquire());
    try std.testing.expect(bh.tryAcquire());
    try std.testing.expect(bh.tryAcquire());
    try std.testing.expectEqual(@as(u32, 3), bh.getActiveCount());

    // Next call should be rejected (queue full + no concurrent slots)
    try std.testing.expect(!bh.tryAcquire());

    // Release and re-acquire should work
    bh.release();
    try std.testing.expect(bh.tryAcquire());
}
