//! Bounded worker pool for async task execution.
//! Tasks are submitted to a queue and executed by a fixed number of workers.

const std = @import("std");
const Time = @import("Time.zig");

pub const max_worker_count = 128;

pub const Task = struct {
    run: *const fn (ctx: ?*anyopaque, io: std.Io) void,
    ctx: ?*anyopaque,
};

pub const WorkerPool = struct {
    const Self = @This();

    /// Shared state is heap-allocated so worker threads have a stable pointer
    /// even after `WorkerPool.init` returns and the `WorkerPool` value is moved.
    const Shared = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        ring: []Task,
        head: usize,
        len: usize,
        mu: std.Io.Mutex,
        cond: std.Io.Condition,
        shutdown: bool,
        max_pending: usize,
        total_workers: usize,
        active_workers: std.atomic.Value(usize),
        completed_tasks: std.atomic.Value(u64),
        rejected_tasks: std.atomic.Value(u64),
    };

    pub const WorkerPoolStats = struct {
        pending_count: usize,
        max_pending: usize,
        active_workers: usize,
        total_workers: usize,
        completed_tasks: u64,
        rejected_tasks: u64,
        utilization_pct: f32,

        fn appendPromEscaped(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, raw: []const u8) !void {
            for (raw) |c| {
                switch (c) {
                    '\\' => try buf.appendSlice(allocator, "\\\\"),
                    '"' => try buf.appendSlice(allocator, "\\\""),
                    '\n' => try buf.appendSlice(allocator, "\\n"),
                    '\r' => try buf.appendSlice(allocator, "\\r"),
                    else => try buf.append(allocator, c),
                }
            }
        }

        /// Render as Prometheus text format with the given `pool` label.
        /// Caller owns the returned slice and must `allocator.free(it)`.
        pub fn toPrometheusFormat(
            self: WorkerPoolStats,
            allocator: std.mem.Allocator,
            pool_name: []const u8,
        ) ![]u8 {
            var escaped_name: std.ArrayList(u8) = .empty;
            defer escaped_name.deinit(allocator);
            try appendPromEscaped(&escaped_name, allocator, pool_name);
            const label = escaped_name.items;

            return allocator.print(
                "# HELP zigmodu_workerpool_pending_tasks Tasks waiting in the worker pool queue.\n" ++
                    "# TYPE zigmodu_workerpool_pending_tasks gauge\n" ++
                    "zigmodu_workerpool_pending_tasks{{pool=\"{s}\"}} {d}\n\n" ++
                    "# HELP zigmodu_workerpool_max_pending Maximum queue capacity.\n" ++
                    "# TYPE zigmodu_workerpool_max_pending gauge\n" ++
                    "zigmodu_workerpool_max_pending{{pool=\"{s}\"}} {d}\n\n" ++
                    "# HELP zigmodu_workerpool_active_workers Workers currently executing a task.\n" ++
                    "# TYPE zigmodu_workerpool_active_workers gauge\n" ++
                    "zigmodu_workerpool_active_workers{{pool=\"{s}\"}} {d}\n\n" ++
                    "# HELP zigmodu_workerpool_total_workers Configured worker thread count.\n" ++
                    "# TYPE zigmodu_workerpool_total_workers gauge\n" ++
                    "zigmodu_workerpool_total_workers{{pool=\"{s}\"}} {d}\n\n" ++
                    "# HELP zigmodu_workerpool_completed_tasks_total Tasks that ran to completion.\n" ++
                    "# TYPE zigmodu_workerpool_completed_tasks_total counter\n" ++
                    "zigmodu_workerpool_completed_tasks_total{{pool=\"{s}\"}} {d}\n\n" ++
                    "# HELP zigmodu_workerpool_rejected_tasks_total Tasks rejected because queue was full or pool was shutting down.\n" ++
                    "# TYPE zigmodu_workerpool_rejected_tasks_total counter\n" ++
                    "zigmodu_workerpool_rejected_tasks_total{{pool=\"{s}\"}} {d}\n\n" ++
                    "# HELP zigmodu_workerpool_utilization Fraction of workers currently active (0.0 to 1.0).\n" ++
                    "# TYPE zigmodu_workerpool_utilization gauge\n" ++
                    "zigmodu_workerpool_utilization{{pool=\"{s}\"}} {d:.3}\n",
                .{
                    label, self.pending_count,
                    label, self.max_pending,
                    label, self.active_workers,
                    label, self.total_workers,
                    label, self.completed_tasks,
                    label, self.rejected_tasks,
                    label, self.utilization_pct,
                },
            );
        }
    };

    allocator: std.mem.Allocator,
    shared: *Shared,
    threads: std.ArrayList(std.Thread),
    name: []const u8,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        name: []const u8,
        worker_count: u32,
        max_pending: usize,
    ) !Self {
        if (worker_count == 0 or worker_count > max_worker_count) {
            return error.ConfigurationError;
        }

        const name_copy = try allocator.dupe(u8, name);
        errdefer allocator.free(name_copy);

        const ring: []Task = if (max_pending > 0) try allocator.alloc(Task, max_pending) else &.{};
        errdefer if (ring.len > 0) allocator.free(ring);

        const shared = try allocator.create(Shared);
        errdefer allocator.destroy(shared);

        shared.* = .{
            .allocator = allocator,
            .io = io,
            .ring = ring,
            .head = 0,
            .len = 0,
            .mu = .init,
            .cond = .init,
            .shutdown = false,
            .max_pending = max_pending,
            .total_workers = worker_count,
            .active_workers = std.atomic.Value(usize).init(0),
            .completed_tasks = std.atomic.Value(u64).init(0),
            .rejected_tasks = std.atomic.Value(u64).init(0),
        };

        var threads = std.ArrayList(std.Thread).empty;
        errdefer {
            // On failure after workers have been spawned: stop them, join them,
            // then free the thread list. `shared` is still valid because this
            // errdefer runs before we return the WorkerPool value.
            signalShutdown(shared);

            for (threads.items) |thread| {
                thread.join();
            }
            threads.deinit(allocator);
        }

        try threads.ensureTotalCapacity(allocator, worker_count);
        for (0..worker_count) |_| {
            const thread = try std.Thread.spawn(.{}, workerLoop, .{shared});
            threads.appendAssumeCapacity(thread);
        }

        return .{
            .allocator = allocator,
            .shared = shared,
            .threads = threads,
            .name = name_copy,
        };
    }

    /// Signal workers to shut down. New dispatches are rejected after this.
    /// `deinit` calls this automatically; call it explicitly if you need to
    /// stop accepting work before releasing the pool.
    pub fn shutdown(self: *Self) void {
        signalShutdown(self.shared);
    }

    pub fn deinit(self: *Self) void {
        self.shutdown();
        for (self.threads.items) |thread| {
            thread.join();
        }
        self.threads.deinit(self.allocator);
        if (self.shared.ring.len > 0) self.allocator.free(self.shared.ring);
        self.allocator.destroy(self.shared);
        self.allocator.free(self.name);
        self.* = undefined;
    }

    /// Submit a task. Returns false if the queue is full or shutting down.
    pub fn dispatch(self: *Self, task: Task) bool {
        const shared = self.shared;
        shared.mu.lock(shared.io) catch {
            _ = shared.rejected_tasks.fetchAdd(1, .monotonic);
            return false;
        };
        defer shared.mu.unlock(shared.io);

        if (shared.shutdown or shared.len >= shared.max_pending) {
            _ = shared.rejected_tasks.fetchAdd(1, .monotonic);
            return false;
        }

        const tail = (shared.head + shared.len) % shared.ring.len;
        shared.ring[tail] = task;
        shared.len += 1;
        shared.cond.signal(shared.io);
        return true;
    }

    pub fn pendingCount(self: *Self) usize {
        const shared = self.shared;
        // Uncancelable: `0` is not "I could not read it", it is the answer
        // "nothing is queued" — and it is what `isOverloaded` (and every scrape
        // built on `stats()`) acts on. A canceled `lock` here therefore *raises*
        // the pool's apparent headroom at exactly the moment the pool is
        // contended, which is the one moment the reading matters: the caller
        // keeps admitting work into a queue that is full. Same shape as
        // `core/cluster/LoadBalancer.zig`'s fabricated fallbacks. Callers are the
        // handler path (`ModuleRuntime.isOverloaded`) and metrics scrapes —
        // cancelable tasks. No error channel, and the critical section is one
        // length read.
        shared.mu.lockUncancelable(shared.io);
        defer shared.mu.unlock(shared.io);
        return shared.len;
    }

    /// Retrieve runtime statistics of this worker pool
    pub fn stats(self: *Self) WorkerPoolStats {
        const shared = self.shared;
        const pending = self.pendingCount();
        const active = shared.active_workers.load(.monotonic);
        const total = shared.total_workers;
        const util = if (total > 0) @as(f32, @floatFromInt(active)) / @as(f32, @floatFromInt(total)) else 0.0;

        return .{
            .pending_count = pending,
            .max_pending = shared.max_pending,
            .active_workers = active,
            .total_workers = total,
            .completed_tasks = shared.completed_tasks.load(.monotonic),
            .rejected_tasks = shared.rejected_tasks.load(.monotonic),
            .utilization_pct = util,
        };
    }

    /// Backpressure check: returns true if queue or worker capacity is above threshold_pct (0.0 to 1.0)
    pub fn isOverloaded(self: *Self, threshold_pct: f32) bool {
        const st = self.stats();
        const pending_pct = if (st.max_pending > 0) @as(f32, @floatFromInt(st.pending_count)) / @as(f32, @floatFromInt(st.max_pending)) else 0.0;
        return (st.utilization_pct >= threshold_pct) or (pending_pct >= threshold_pct);
    }

    fn workerLoop(shared: *Shared) void {
        while (true) {
            // Uncancelable: `return` retires the worker for good, while
            // `total_workers` keeps reporting it — so a lost critical section
            // here silently shrinks the pool, and every task the pool still
            // admits has one fewer thread to run it. The mutex is released
            // across `cond.wait` below, so this cannot become an unbounded wait,
            // and the body has no error channel to propagate into.
            shared.mu.lockUncancelable(shared.io);

            while (shared.len == 0 and !shared.shutdown) {
                // Uncancelable: `wait`'s only error is `error.Canceled`, and the
                // only reason a worker is waiting is an empty queue — so taking
                // that error out of the loop lands on the `return` below and
                // retires this thread for good, while `total_workers` keeps
                // reporting it and every task the pool still admits has one
                // fewer thread to run it. `waitUncancelable` re-parks on a
                // spurious wake and the loop above re-checks the queue; the wait
                // is bounded by `shutdown`'s broadcast, and the mutex is
                // released across it. (A worker thread spawned with
                // `std.Thread.spawn` has no cancelation context for
                // `error.Canceled` to arrive from, but the pool should not rest
                // on that.)
                shared.cond.waitUncancelable(shared.io, &shared.mu);
            }

            if (shared.len == 0) {
                shared.mu.unlock(shared.io);
                return;
            }

            const task = shared.ring[shared.head];
            shared.head = (shared.head + 1) % shared.ring.len;
            shared.len -= 1;
            _ = shared.active_workers.fetchAdd(1, .monotonic);
            shared.mu.unlock(shared.io);

            task.run(task.ctx, shared.io);
            _ = shared.active_workers.fetchSub(1, .monotonic);
            _ = shared.completed_tasks.fetchAdd(1, .monotonic);
        }
    }
};

fn signalShutdown(shared: *WorkerPool.Shared) void {
    // Uncancelable: this is the shutdown path. `deinit` calls this and then
    // `thread.join()`s every worker; a canceled `lock` returning early would
    // leave `shutdown` unset and the broadcast unsent, so workers stay parked
    // in `cond.wait` and the join never returns.
    shared.mu.lockUncancelable(shared.io);
    defer shared.mu.unlock(shared.io);

    shared.shutdown = true;
    shared.cond.broadcast(shared.io);
}

test "WorkerPool executes dispatched tasks" {
    const allocator = std.testing.allocator;

    const Ctx = struct {
        var counter: std.atomic.Value(u32) = .init(0);
        fn run(ctx: ?*anyopaque, io: std.Io) void {
            _ = ctx;
            _ = io;
            _ = @This().counter.fetchAdd(1, .monotonic);
        }
    };

    var pool = try WorkerPool.init(allocator, std.testing.io, "test", 2, 16);
    defer pool.deinit();

    for (0..10) |_| {
        try std.testing.expect(pool.dispatch(.{ .run = Ctx.run, .ctx = null }));
    }

    const deadline = Time.monotonicNowMilliseconds() + 5000;
    while (Ctx.counter.load(.monotonic) < 10) {
        if (Time.monotonicNowMilliseconds() >= deadline) return error.Timeout;
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expectEqual(@as(u32, 10), Ctx.counter.load(.monotonic));
}

// The reachable half of what `workerLoop`'s uncancelable wait guarantees. The
// other half — a wait that fails with `error.Canceled` — cannot be driven from
// a test: `std.Io.Mutex`/`Condition` waits are only cancelation points for a
// thread that has a cancelation context, and a pool worker is a bare
// `std.Thread.spawn`ed thread (`Threaded.Thread.checkCancel` returns
// immediately when `Thread.current` is null, and the parking futex registers
// such a thread as non-cancelable). What *is* reachable is a worker coming back
// from its wait with nothing to do — so this drives exactly that and checks the
// worker is still in the pool afterwards.
test "WorkerPool keeps its workers across an idle wait" {
    const allocator = std.testing.allocator;

    const Ctx = struct {
        var counter = std.atomic.Value(u32).init(0);
        fn run(ctx: ?*anyopaque, io: std.Io) void {
            _ = ctx;
            _ = io;
            _ = @This().counter.fetchAdd(1, .monotonic);
        }
    };

    var pool = try WorkerPool.init(allocator, std.testing.io, "test-idle", 2, 8);
    defer pool.deinit();
    Ctx.counter.store(0, .monotonic);

    // Let both workers reach the wait — the queue is empty and nothing is
    // shutting down — then wake them for no reason at all.
    var spins: u32 = 0;
    while (pool.shared.cond.state.load(.monotonic).waiters < 2 and spins < 500_000_000) : (spins += 1) std.atomic.spinLoopHint();
    try std.testing.expect(pool.shared.cond.state.load(.monotonic).waiters >= 2);
    pool.shared.cond.broadcast(std.testing.io);

    // Waking with an empty queue must leave them parked, not retired: both have
    // to run a task, and the pool must still report both.
    try std.testing.expect(pool.dispatch(.{ .run = Ctx.run, .ctx = null }));
    try std.testing.expect(pool.dispatch(.{ .run = Ctx.run, .ctx = null }));
    const deadline = Time.monotonicNowMilliseconds() + 5000;
    while (Ctx.counter.load(.monotonic) < 2) {
        if (Time.monotonicNowMilliseconds() >= deadline) return error.Timeout;
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expectEqual(@as(u32, 2), Ctx.counter.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 2), pool.stats().total_workers);
}

test "WorkerPool rejects when queue is full" {
    const allocator = std.testing.allocator;

    const Ctx = struct {
        flag: std.atomic.Value(bool) = .init(false),

        fn run(ctx: ?*anyopaque, io: std.Io) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            while (!self.flag.load(.acquire)) {
                std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1), .awake) catch {};
            }
        }
    };

    // Keep the single worker busy until the test ends. With max_pending=1 the
    // queue+worker capacity is at most two tasks, so the third dispatch is
    // deterministically rejected.
    var ctx: Ctx = .{};
    var pool = try WorkerPool.init(allocator, std.testing.io, "full", 1, 1);
    defer {
        ctx.flag.store(true, .release);
        pool.deinit();
    }

    try std.testing.expect(pool.dispatch(.{ .run = Ctx.run, .ctx = &ctx }));
    _ = pool.dispatch(.{ .run = Ctx.run, .ctx = &ctx }); // may accept or reject
    try std.testing.expect(!pool.dispatch(.{ .run = Ctx.run, .ctx = &ctx }));
}

test "WorkerPool shutdown rejects new dispatches and drains queue" {
    const allocator = std.testing.allocator;

    const Ctx = struct {
        var counter: std.atomic.Value(u32) = .init(0);
        fn run(ctx: ?*anyopaque, io: std.Io) void {
            _ = ctx;
            _ = io;
            _ = @This().counter.fetchAdd(1, .monotonic);
        }
    };

    var pool = try WorkerPool.init(allocator, std.testing.io, "shutdown", 2, 16);
    defer pool.deinit();

    try std.testing.expect(pool.dispatch(.{ .run = Ctx.run, .ctx = null }));
    pool.shutdown();
    try std.testing.expect(!pool.dispatch(.{ .run = Ctx.run, .ctx = null }));

    const deadline = Time.monotonicNowMilliseconds() + 5000;
    while (Ctx.counter.load(.monotonic) < 1) {
        if (Time.monotonicNowMilliseconds() >= deadline) return error.Timeout;
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expectEqual(@as(u32, 1), Ctx.counter.load(.monotonic));
}

test "WorkerPool rejects worker_count == 0" {
    const allocator = std.testing.allocator;
    const pool = WorkerPool.init(allocator, std.testing.io, "zero", 0, 1);
    try std.testing.expectError(error.ConfigurationError, pool);
}

test "WorkerPool rejects worker_count above max_worker_count" {
    const allocator = std.testing.allocator;
    const pool = WorkerPool.init(allocator, std.testing.io, "huge", max_worker_count + 1, 1);
    try std.testing.expectError(error.ConfigurationError, pool);
}

test "WorkerPool stats and isOverloaded backpressure" {
    const allocator = std.testing.allocator;

    const Ctx = struct {
        flag: std.atomic.Value(bool) = .init(false),
        fn run(ctx: ?*anyopaque, io: std.Io) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            while (!self.flag.load(.acquire)) {
                std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1), .awake) catch {};
            }
        }
    };

    var ctx: Ctx = .{};
    var pool = try WorkerPool.init(allocator, std.testing.io, "stats-test", 1, 1);

    try std.testing.expect(pool.dispatch(.{ .run = Ctx.run, .ctx = &ctx }));
    _ = pool.dispatch(.{ .run = Ctx.run, .ctx = &ctx });

    const st = pool.stats();
    try std.testing.expectEqual(@as(usize, 1), st.total_workers);
    try std.testing.expect(pool.isOverloaded(0.50));

    ctx.flag.store(true, .release);
    pool.deinit();
}

test "WorkerPool stats toPrometheusFormat includes expected labels" {
    const allocator = std.testing.allocator;
    const st: WorkerPool.WorkerPoolStats = .{
        .pending_count = 3,
        .max_pending = 16,
        .active_workers = 2,
        .total_workers = 4,
        .completed_tasks = 42,
        .rejected_tasks = 1,
        .utilization_pct = 0.500,
    };

    const out = try st.toPrometheusFormat(allocator, "demo");
    defer allocator.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "zigmodu_workerpool_pending_tasks{pool=\"demo\"} 3") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "zigmodu_workerpool_total_workers{pool=\"demo\"} 4") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "zigmodu_workerpool_completed_tasks_total{pool=\"demo\"} 42") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "zigmodu_workerpool_rejected_tasks_total{pool=\"demo\"} 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "zigmodu_workerpool_utilization{pool=\"demo\"} 0.500") != null);
}

test "WorkerPool stats toPrometheusFormat escapes label metacharacters and ring wraps FIFO" {
    const allocator = std.testing.allocator;
    const st: WorkerPool.WorkerPoolStats = .{
        .pending_count = 0,
        .max_pending = 4,
        .active_workers = 0,
        .total_workers = 1,
        .completed_tasks = 1,
        .rejected_tasks = 0,
        .utilization_pct = 0.0,
    };
    const out = try st.toPrometheusFormat(allocator, "a\"b\\c\nd");
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "pool=\"a\\\"b\\\\c\\nd\"") != null);

    // Exercise ring-buffer wrap-around (16 tasks through a capacity-4 ring on 1 worker).
    const Order = struct {
        var mu: std.Io.Mutex = .init;
        var seen: [16]u32 = undefined;
        var idx: usize = 0;
        var io_ref: std.Io = undefined;
        fn run(ctx: ?*anyopaque, io: std.Io) void {
            const val: u32 = @intCast(@intFromPtr(ctx.?));
            mu.lockUncancelable(io);
            defer mu.unlock(io);
            seen[idx] = val;
            idx += 1;
        }
    };
    Order.idx = 0;
    Order.io_ref = std.testing.io;

    var pool = try WorkerPool.init(allocator, std.testing.io, "ring-wrap", 1, 4);
    defer pool.deinit();
    for (1..17) |v| {
        while (!pool.dispatch(.{ .run = Order.run, .ctx = @ptrFromInt(v) })) {
            std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(1), .awake) catch {};
        }
    }
    const deadline = Time.monotonicNowMilliseconds() + 5000;
    while (true) {
        Order.mu.lockUncancelable(std.testing.io);
        const cur = Order.idx;
        Order.mu.unlock(std.testing.io);
        if (cur >= 16) break;
        if (Time.monotonicNowMilliseconds() >= deadline) return error.Timeout;
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(1), .awake) catch {};
    }
    for (0..16) |i| {
        try std.testing.expectEqual(@as(u32, @intCast(i + 1)), Order.seen[i]);
    }
}
