//! Host OS capacity limits that affect `std.Io.Threaded` connection dispatch.
//!
//! On Darwin, each blocked connection fiber holds an OS thread. The process
//! ceiling is `kern.num_taskthreads` (often 4096) — see GitHub #24 /
//! `docs/reference/ROUTE_TABLE.md` §5.1. Linux/io_uring paths are not bound by
//! this sysctl.

const std = @import("std");
const builtin = @import("builtin");

/// Threads reserved for the accept loop, metrics, and short-lived workers when
/// deriving a recommended `max_connections` from the Darwin task-thread ceiling.
pub const default_thread_headroom: usize = 64;

/// `kern.num_taskthreads` on Darwin/iOS; `null` on other targets or on probe failure.
pub fn taskThreadLimit() ?usize {
    if (builtin.target.os.tag != .macos and builtin.target.os.tag != .ios) return null;
    var value: u32 = 0;
    var len: usize = @sizeOf(u32);
    const rc = std.c.sysctlbyname("kern.num_taskthreads", &value, &len, null, 0);
    if (rc != 0 or len != @sizeOf(u32) or value == 0) return null;
    return value;
}

/// Soft planning ceiling for blocked connections under Threaded Io on Darwin:
/// `taskThreadLimit - headroom`. `null` when the host has no such ceiling (or
/// the probe failed).
pub fn threadedIoConnectionCeiling(headroom: usize) ?usize {
    const limit = taskThreadLimit() orelse return null;
    if (limit <= headroom) return 1;
    return limit - headroom;
}

/// Same as `threadedIoConnectionCeiling(default_thread_headroom)`.
pub fn recommendedMaxConnections() ?usize {
    return threadedIoConnectionCeiling(default_thread_headroom);
}

/// True when `max_connections` (0 = unlimited) is likely to hit Darwin's
/// task-thread wall under Threaded Io.
pub fn exceedsThreadedIoBudget(max_connections: usize, headroom: usize) bool {
    const ceiling = threadedIoConnectionCeiling(headroom) orelse return false;
    if (max_connections == 0) return true;
    return max_connections > ceiling;
}

test "taskThreadLimit is set on Darwin and absent elsewhere" {
    const limit = taskThreadLimit();
    switch (builtin.target.os.tag) {
        .macos, .ios => {
            try std.testing.expect(limit != null);
            try std.testing.expect(limit.? >= 64);
            const ceiling = recommendedMaxConnections().?;
            try std.testing.expect(ceiling < limit.?);
            try std.testing.expect(exceedsThreadedIoBudget(0, default_thread_headroom));
            try std.testing.expect(exceedsThreadedIoBudget(limit.?, default_thread_headroom));
            try std.testing.expect(!exceedsThreadedIoBudget(ceiling, default_thread_headroom));
        },
        else => {
            try std.testing.expect(limit == null);
            try std.testing.expect(recommendedMaxConnections() == null);
            try std.testing.expect(!exceedsThreadedIoBudget(100_000, default_thread_headroom));
        },
    }
}
