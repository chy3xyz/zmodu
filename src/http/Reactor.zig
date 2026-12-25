//! Event-driven sharded HTTP/1.1 Reactor (`kqueue` on macOS/BSD, `epoll` on Linux).
//!
//! Replaces 1-OS-thread-per-connection (`std.Io.Threaded.groupConcurrent`) on
//! the HTTP/1.1 keep-alive hot path with `N` reactor shard threads (`O(cpu_count)`),
//! eliminating OS thread oversubscription and scheduling tail-latency cliffs at
//! high keep-alive concurrency (`c >= 50..10k`).
//!
//! Two handler execution modes:
//! - `worker_threads == 0` (inline): handlers run directly on the owning reactor
//!   shard thread (zero thread hops, lowest p99/p999 for non-blocking / in-memory
//!   handlers).
//! - `worker_threads > 0` (offload): reactor shards handle non-blocking socket
//!   I/O and HTTP framing while a fixed-size `M`-thread worker pool executes
//!   synchronous/blocking handlers (DB / SQLx / zent / outbound RPC) so a slow
//!   query never stalls other keep-alive connections on the shard.
//!
//! Connections that require dedicated stream ownership (HTTP/2 prior-knowledge,
//! `h2c` upgrade, WebSocket upgrade, or SSE `Accept: text/event-stream`) are
//! detached from the poller, restored to blocking mode, and handed off seamlessly
//! to `Server.dispatchReactorHandoff` (`conn_group.concurrent`).

const std = @import("std");
const builtin = @import("builtin");
const Time = @import("../core/Time.zig");
const server_mod = @import("../api/Server.zig");
const Server = server_mod.Server;
const RouteRegistrar = @import("../api/RouteRegistrar.zig").RouteRegistrar;
const Context = @import("types.zig").Context;
const WsFramer = @import("WsFramer.zig").WsFramer;
const NetworkProbe = @import("../test/NetworkProbe.zig");

const os_tag = builtin.target.os.tag;

pub const backend_kind: enum { kqueue, epoll, unsupported } = switch (os_tag) {
    .macos, .ios, .freebsd, .netbsd, .openbsd, .dragonfly => .kqueue,
    .linux => .epoll,
    else => .unsupported,
};

pub const supported: bool = backend_kind != .unsupported;

pub const Config = struct {
    /// Number of reactor shard threads. `0` = auto (`@min(@max(cpu_count, 1), 8)`).
    shards: usize = 0,
    /// Fixed-size worker pool for handler execution. `0` = inline on shard thread.
    worker_threads: usize = 0,
    /// Optional bounded queue cap for `worker_threads > 0` (`0` = unbounded;
    /// `> 0` sheds overflow with HTTP 503 + `reactor_worker_rejected_total`).
    worker_queue_cap: usize = 0,
};

/// Set or clear `O_NONBLOCK` on a socket or pipe fd via `fcntl`.
fn setNonBlocking(fd: std.posix.fd_t, nonblock: bool) !void {
    if (!supported) return error.Unsupported;
    const flags_rc = std.c.fcntl(fd, std.posix.F.GETFL, @as(c_int, 0));
    if (flags_rc < 0) return error.FcntlFailed;
    const nb_bit: c_int = @intCast(@as(u32, @bitCast(std.posix.O{ .NONBLOCK = true })));
    const next_flags: c_int = if (nonblock) (flags_rc | nb_bit) else (flags_rc & ~nb_bit);
    if (std.c.fcntl(fd, std.posix.F.SETFL, next_flags) < 0) return error.FcntlFailed;
}

const ReadyEvent = struct {
    udata: usize,
    readable: bool,
    writable: bool,
    eof_or_err: bool,
};

/// Thin cross-platform poller (`kqueue` on macOS/BSD, `epoll` on Linux).
const Poller = struct {
    fd: std.posix.fd_t = -1,

    fn init() !Poller {
        switch (backend_kind) {
            .kqueue => {
                const kq = std.c.kqueue();
                if (kq < 0) return error.PollerInitFailed;
                return .{ .fd = kq };
            },
            .epoll => {
                const rc = std.os.linux.epoll_create1(std.os.linux.EPOLL.CLOEXEC);
                const err = std.os.linux.errno(rc);
                if (err != .SUCCESS) return error.PollerInitFailed;
                return .{ .fd = @intCast(rc) };
            },
            .unsupported => return error.Unsupported,
        }
    }

    fn deinit(self: *Poller) void {
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
    }

    fn addRead(self: *Poller, target_fd: std.posix.fd_t, udata: usize) !void {
        switch (backend_kind) {
            .kqueue => {
                var ev = [1]std.c.Kevent{.{
                    .ident = @intCast(target_fd),
                    .filter = std.c.EVFILT.READ,
                    .flags = std.c.EV.ADD | std.c.EV.ENABLE,
                    .fflags = 0,
                    .data = 0,
                    .udata = udata,
                }};
                const rc = std.c.kevent(self.fd, &ev, 1, &ev, 0, null);
                if (rc < 0) return error.PollerCtlFailed;
            },
            .epoll => {
                var ev = std.os.linux.epoll_event{
                    .events = std.os.linux.EPOLL.IN | std.os.linux.EPOLL.RDHUP,
                    .data = .{ .u64 = @intCast(udata) },
                };
                const rc = std.os.linux.epoll_ctl(self.fd, std.os.linux.EPOLL.CTL_ADD, target_fd, &ev);
                if (std.os.linux.errno(rc) != .SUCCESS) return error.PollerCtlFailed;
            },
            .unsupported => return error.Unsupported,
        }
    }

    fn setEvents(self: *Poller, target_fd: std.posix.fd_t, udata: usize, want_read: bool, want_write: bool) !void {
        switch (backend_kind) {
            .kqueue => {
                var evs: [2]std.c.Kevent = .{
                    .{
                        .ident = @intCast(target_fd),
                        .filter = std.c.EVFILT.READ,
                        .flags = if (want_read) (std.c.EV.ADD | std.c.EV.ENABLE) else (std.c.EV.ADD | std.c.EV.DISABLE),
                        .fflags = 0,
                        .data = 0,
                        .udata = udata,
                    },
                    .{
                        .ident = @intCast(target_fd),
                        .filter = std.c.EVFILT.WRITE,
                        .flags = if (want_write) (std.c.EV.ADD | std.c.EV.ENABLE) else (std.c.EV.ADD | std.c.EV.DISABLE),
                        .fflags = 0,
                        .data = 0,
                        .udata = udata,
                    },
                };
                const rc = std.c.kevent(self.fd, &evs, 2, &evs, 0, null);
                if (rc < 0) return error.PollerCtlFailed;
            },
            .epoll => {
                var mask: u32 = 0;
                if (want_read) mask |= std.os.linux.EPOLL.IN | std.os.linux.EPOLL.RDHUP;
                if (want_write) mask |= std.os.linux.EPOLL.OUT;
                var ev = std.os.linux.epoll_event{
                    .events = mask,
                    .data = .{ .u64 = @intCast(udata) },
                };
                const rc = std.os.linux.epoll_ctl(self.fd, std.os.linux.EPOLL.CTL_MOD, target_fd, &ev);
                if (std.os.linux.errno(rc) != .SUCCESS) return error.PollerCtlFailed;
            },
            .unsupported => return error.Unsupported,
        }
    }

    fn del(self: *Poller, target_fd: std.posix.fd_t) void {
        switch (backend_kind) {
            .kqueue => {
                var evs: [2]std.c.Kevent = .{
                    .{
                        .ident = @intCast(target_fd),
                        .filter = std.c.EVFILT.READ,
                        .flags = std.c.EV.DELETE,
                        .fflags = 0,
                        .data = 0,
                        .udata = 0,
                    },
                    .{
                        .ident = @intCast(target_fd),
                        .filter = std.c.EVFILT.WRITE,
                        .flags = std.c.EV.DELETE,
                        .fflags = 0,
                        .data = 0,
                        .udata = 0,
                    },
                };
                // Best-effort: WRITE filter may never have been added.
                const read_ev: [*]const std.c.Kevent = (&evs[0])[0..1];
                const write_ev: [*]const std.c.Kevent = (&evs[1])[0..1];
                _ = std.c.kevent(self.fd, read_ev, 1, &evs, 0, null);
                _ = std.c.kevent(self.fd, write_ev, 1, &evs, 0, null);
            },
            .epoll => {
                _ = std.os.linux.epoll_ctl(self.fd, std.os.linux.EPOLL.CTL_DEL, target_fd, null);
            },
            .unsupported => {},
        }
    }

    fn wait(self: *Poller, out: []ReadyEvent, timeout_ms: i32) usize {
        switch (backend_kind) {
            .kqueue => {
                var raw: [128]std.c.Kevent = undefined;
                const cap = @min(out.len, raw.len);
                const ts = std.c.timespec{
                    .sec = @divTrunc(timeout_ms, 1000),
                    .nsec = @as(isize, @rem(timeout_ms, 1000)) * 1_000_000,
                };
                const rc = std.c.kevent(self.fd, &raw, 0, &raw, @intCast(cap), &ts);
                if (rc <= 0) return 0;
                const n: usize = @intCast(rc);
                for (0..n) |i| {
                    const ev = raw[i];
                    out[i] = .{
                        .udata = ev.udata,
                        .readable = ev.filter == std.c.EVFILT.READ,
                        .writable = ev.filter == std.c.EVFILT.WRITE,
                        .eof_or_err = (ev.flags & (std.c.EV.EOF | std.c.EV.ERROR)) != 0,
                    };
                }
                return n;
            },
            .epoll => {
                var raw: [128]std.os.linux.epoll_event = undefined;
                const cap = @min(out.len, raw.len);
                const rc = std.os.linux.epoll_wait(self.fd, &raw, @intCast(cap), timeout_ms);
                if (std.os.linux.errno(rc) != .SUCCESS) return 0;
                const n: usize = @intCast(rc);
                for (0..n) |i| {
                    const ev = raw[i];
                    out[i] = .{
                        .udata = @intCast(ev.data.u64),
                        .readable = (ev.events & (std.os.linux.EPOLL.IN | std.os.linux.EPOLL.RDHUP)) != 0,
                        .writable = (ev.events & std.os.linux.EPOLL.OUT) != 0,
                        .eof_or_err = (ev.events & (std.os.linux.EPOLL.ERR | std.os.linux.EPOLL.HUP)) != 0,
                    };
                }
                return n;
            },
            .unsupported => return 0,
        }
    }
};

const ConnState = enum {
    reading_head,
    reading_body,
    in_worker,
    writing_response,
};

const initial_body_alloc_bytes: usize = 16 * 1024;
const max_retained_write_buf_bytes: usize = 64 * 1024;

const Conn = struct {
    shard: *Shard,
    stream: std.Io.net.Stream,
    fd: std.posix.fd_t,
    state: ConnState = .reading_head,

    /// Read buffer for request head (+ pipelined bytes).
    read_buf: []u8,
    read_off: usize = 0,
    read_end: usize = 0,
    scan_from: usize = 0,

    /// Current request framing state.
    head_bytes: usize = 0,
    body_from_buf: usize = 0,
    body_needed: usize = 0,
    /// Incrementally grown on `arena` as body bytes arrive (prevents upfront
    /// `Content-Length` pre-allocation DoS from slow-POST peers).
    body_buf: std.ArrayList(u8) = .empty,
    parsed_req: ?server_mod.ParsedRequest = null,

    /// Serialized HTTP/1.1 response waiting to flush.
    write_buf: std.ArrayList(u8) = .empty,
    write_off: usize = 0,
    close_after_write: bool = false,
    keep_alive_next: bool = true,

    /// Per-connection arena (reset with 64 KiB retention between requests).
    arena: std.heap.ArenaAllocator,

    req_count: usize = 0,
    is_idle: bool = false,
    head_started: bool = false,
    deadline_ms: i64 = 0,
    write_armed: bool = false,
    read_armed: bool = false,
    closed: bool = false,

    /// Index inside `shard.conns` for O(1) swap-remove on close.
    shard_index: usize = 0,
    /// Intrusive link for `Shard.done_head` (zero-allocation, infallible `postDone`).
    next_done: ?*Conn = null,
    /// Intrusive link for `Shard.pending_free_head` (zero-allocation deferred destroy).
    next_pending_free: ?*Conn = null,

    fn available(self: *const Conn) []const u8 {
        return self.read_buf[self.read_off..self.read_end];
    }

    fn availableMut(self: *Conn) []u8 {
        return self.read_buf[self.read_off..self.read_end];
    }

    fn dataLen(self: *const Conn) usize {
        return self.read_end - self.read_off;
    }

    fn compactIfNeeded(self: *Conn) void {
        if (self.read_off == 0) return;
        if (self.read_end < self.read_buf.len) return;
        const n = self.dataLen();
        if (n == 0) {
            self.read_off = 0;
            self.read_end = 0;
            return;
        }
        std.mem.copyForwards(u8, self.read_buf[0..n], self.read_buf[self.read_off..self.read_end]);
        self.read_off = 0;
        self.read_end = n;
    }

    fn consume(self: *Conn, n: usize) void {
        if (n == 0) return;
        if (n >= self.dataLen()) {
            self.read_off = 0;
            self.read_end = 0;
            return;
        }
        self.read_off += n;
    }

    fn resetForReuse(self: *Conn, stream: std.Io.net.Stream) void {
        self.stream = stream;
        self.fd = stream.socket.handle;
        self.state = .reading_head;
        self.read_off = 0;
        self.read_end = 0;
        self.scan_from = 0;
        self.head_bytes = 0;
        self.body_from_buf = 0;
        self.body_needed = 0;
        self.body_buf = .empty;
        self.parsed_req = null;
        self.write_buf.clearRetainingCapacity();
        self.write_off = 0;
        self.close_after_write = false;
        self.keep_alive_next = true;
        server_mod.resetRequestArena(&self.arena);
        self.req_count = 0;
        self.is_idle = false;
        self.head_started = false;
        self.deadline_ms = 0;
        self.write_armed = false;
        self.read_armed = false;
        self.closed = false;
        self.next_done = null;
        self.next_pending_free = null;
    }

    fn shrinkWriteBufIfOversized(self: *Conn, allocator: std.mem.Allocator) void {
        if (self.write_buf.capacity > max_retained_write_buf_bytes) {
            self.write_buf.deinit(allocator);
            self.write_buf = .empty;
        } else {
            self.write_buf.clearRetainingCapacity();
        }
    }

    fn releaseBuffersForFreelist(self: *Conn, allocator: std.mem.Allocator) void {
        self.body_buf = .empty;
        self.parsed_req = null;
        self.shrinkWriteBufIfOversized(allocator);
        server_mod.resetRequestArena(&self.arena);
    }

    fn destroy(self: *Conn, allocator: std.mem.Allocator) void {
        self.write_buf.deinit(allocator);
        self.arena.deinit();
        allocator.free(self.read_buf);
        allocator.destroy(self);
    }
};

/// Fixed-size worker pool for offloading blocking handlers off reactor shards.
const WorkerPool = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    server: *Server,
    threads: []std.Thread,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    queue: std.ArrayList(*Conn) = .empty,
    queue_head: usize = 0,
    queue_cap: usize = 0,
    stopping: bool = false,

    fn init(allocator: std.mem.Allocator, io: std.Io, server: *Server, count: usize, queue_cap: usize) !*WorkerPool {
        const pool = try allocator.create(WorkerPool);
        errdefer allocator.destroy(pool);
        const threads = try allocator.alloc(std.Thread, count);
        errdefer allocator.free(threads);

        pool.* = .{
            .allocator = allocator,
            .io = io,
            .server = server,
            .threads = threads,
            .queue_cap = queue_cap,
        };

        var spawned: usize = 0;
        errdefer {
            pool.mutex.lockUncancelable(io);
            pool.stopping = true;
            pool.cond.broadcast(io);
            pool.mutex.unlock(io);
            for (threads[0..spawned]) |th| th.join();
            pool.queue.deinit(allocator);
        }

        for (0..count) |i| {
            threads[i] = try std.Thread.spawn(.{ .stack_size = 2 * 1024 * 1024 }, workerMain, .{pool});
            spawned += 1;
        }
        return pool;
    }

    fn submit(self: *WorkerPool, conn: *Conn) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopping) return error.Stopping;
        const depth = self.queue.items.len - self.queue_head;
        if (self.queue_cap != 0 and depth >= self.queue_cap) {
            _ = self.server.reactor_worker_rejected_total.fetchAdd(1, .monotonic);
            return error.QueueFull;
        }
        try self.queue.append(self.allocator, conn);
        _ = self.server.reactor_worker_queue_depth.fetchAdd(1, .monotonic);
        self.cond.signal(self.io);
    }

    fn shutdown(self: *WorkerPool) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);

        for (self.threads) |th| th.join();
        self.queue.deinit(self.allocator);
        self.allocator.free(self.threads);
        self.allocator.destroy(self);
    }

    fn workerMain(self: *WorkerPool) void {
        while (true) {
            const conn: *Conn = blk: {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                while (self.queue_head >= self.queue.items.len) {
                    if (self.stopping) return;
                    self.cond.wait(self.io, &self.mutex) catch |err| {
                        std.log.debug("[Reactor] worker cond wait interrupted: {s}", .{@errorName(err)});
                    };
                }
                const c = self.queue.items[self.queue_head];
                self.queue_head += 1;
                _ = self.server.reactor_worker_queue_depth.fetchSub(1, .monotonic);
                if (self.queue_head >= self.queue.items.len) {
                    self.queue.clearRetainingCapacity();
                    self.queue_head = 0;
                } else if (self.queue_head >= 256 and self.queue_head * 2 >= self.queue.items.len) {
                    const rem = self.queue.items.len - self.queue_head;
                    std.mem.copyForwards(*Conn, self.queue.items[0..rem], self.queue.items[self.queue_head..]);
                    self.queue.items.len = rem;
                    self.queue_head = 0;
                }
                break :blk c;
            };

            const req_ptr = &conn.parsed_req.?;
            conn.keep_alive_next = self.server.dispatchReactorRequest(
                conn.arena.allocator(),
                req_ptr,
                &conn.write_buf,
            );
            conn.parsed_req = null;

            conn.shard.postDone(conn);
        }
    }
};

const max_free_conns: usize = 64;

const Shard = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    server: *Server,
    worker_pool: ?*WorkerPool,
    poller: Poller = .{},
    wake_r: std.posix.fd_t = -1,
    wake_w: std.posix.fd_t = -1,
    wake_pending: std.atomic.Value(bool) = .init(false),
    stopping: std.atomic.Value(bool) = .init(false),

    incoming_mutex: std.Io.Mutex = .init,
    incoming: std.ArrayList(std.Io.net.Stream) = .empty,

    done_mutex: std.Io.Mutex = .init,
    /// Intrusive FIFO queue of completed worker connections (zero-allocation `postDone`).
    done_head: ?*Conn = null,
    done_tail: ?*Conn = null,

    /// Owned exclusively by the shard thread.
    conns: std.ArrayList(*Conn) = .empty,
    free_conns: std.ArrayList(*Conn) = .empty,
    /// Intrusive deferred-destruction list drained after each poller batch so a
    /// second event for the same `udata` in the same batch always observes `closed`.
    pending_free_head: ?*Conn = null,
    last_sweep_ms: i64 = 0,
    thread: ?std.Thread = null,

    fn init(self: *Shard, allocator: std.mem.Allocator, io: std.Io, server: *Server, worker_pool: ?*WorkerPool) !void {
        self.* = .{
            .allocator = allocator,
            .io = io,
            .server = server,
            .worker_pool = worker_pool,
            .last_sweep_ms = Time.monotonicNowMilliseconds(),
        };

        var pipe_fds: [2]std.posix.fd_t = .{ -1, -1 };
        if (std.c.pipe(&pipe_fds) != 0) return error.PipeFailed;
        errdefer {
            _ = std.c.close(pipe_fds[0]);
            _ = std.c.close(pipe_fds[1]);
        }
        try setNonBlocking(pipe_fds[0], true);
        try setNonBlocking(pipe_fds[1], true);

        self.poller = try Poller.init();
        errdefer self.poller.deinit();

        try self.poller.addRead(pipe_fds[0], 0);
        self.wake_r = pipe_fds[0];
        self.wake_w = pipe_fds[1];
    }

    fn startThread(self: *Shard) !void {
        self.thread = try std.Thread.spawn(.{ .stack_size = 2 * 1024 * 1024 }, run, .{self});
    }

    fn wake(self: *Shard) void {
        if (self.wake_w < 0) return;
        if (self.wake_pending.swap(true, .seq_cst)) return;
        const b = [1]u8{1};
        _ = std.c.write(self.wake_w, &b, 1);
    }

    fn drainWakePipe(self: *Shard) void {
        var scratch: [64]u8 = undefined;
        while (true) {
            const rc = std.c.read(self.wake_r, &scratch, scratch.len);
            if (rc <= 0) break;
        }
    }

    fn enqueueStream(self: *Shard, stream: std.Io.net.Stream) !void {
        self.incoming_mutex.lockUncancelable(self.io);
        defer self.incoming_mutex.unlock(self.io);
        if (self.stopping.load(.acquire)) return error.Stopping;
        try self.incoming.append(self.allocator, stream);
        self.wake();
    }

    fn postDone(self: *Shard, conn: *Conn) void {
        conn.next_done = null;
        self.done_mutex.lockUncancelable(self.io);
        if (self.done_tail) |tail| {
            tail.next_done = conn;
            self.done_tail = conn;
        } else {
            self.done_head = conn;
            self.done_tail = conn;
        }
        self.done_mutex.unlock(self.io);
        self.wake();
    }

    fn requestStop(self: *Shard) void {
        self.stopping.store(true, .release);
        self.wake();
    }

    fn joinAndDeinit(self: *Shard) void {
        if (self.thread) |th| {
            th.join();
            self.thread = null;
        }
        // Any streams accepted right as we stopped.
        for (self.incoming.items) |s| {
            _ = self.server.active_connections.fetchSub(1, .monotonic);
            s.close(self.io);
        }
        self.incoming.deinit(self.allocator);
        self.done_head = null;
        self.done_tail = null;
        for (self.free_conns.items) |c| c.destroy(self.allocator);
        self.free_conns.deinit(self.allocator);
        self.drainPendingFree();
        self.conns.deinit(self.allocator);
        self.poller.deinit();
        if (self.wake_r >= 0) _ = std.c.close(self.wake_r);
        if (self.wake_w >= 0) _ = std.c.close(self.wake_w);
        self.wake_r = -1;
        self.wake_w = -1;
    }

    fn acquireConn(self: *Shard, stream: std.Io.net.Stream) !*Conn {
        if (self.free_conns.items.len > 0) {
            const c = self.free_conns.pop().?;
            c.resetForReuse(stream);
            return c;
        }
        const read_cap = @max(self.server.header_limits.max_total_bytes + 1024, 16 * 1024 + 1024);
        const read_buf = try self.allocator.alloc(u8, read_cap);
        errdefer self.allocator.free(read_buf);
        const c = try self.allocator.create(Conn);
        c.* = .{
            .shard = self,
            .stream = stream,
            .fd = stream.socket.handle,
            .read_buf = read_buf,
            .arena = std.heap.ArenaAllocator.init(self.allocator),
        };
        return c;
    }

    fn addConn(self: *Shard, stream: std.Io.net.Stream) void {
        Server.tuneSocket(stream, self.server.socket_buffer_bytes);
        setNonBlocking(stream.socket.handle, true) catch |err| {
            std.log.debug("[Reactor] setNonBlocking failed: {s}", .{@errorName(err)});
            _ = self.server.active_connections.fetchSub(1, .monotonic);
            stream.close(self.io);
            return;
        };
        const conn = self.acquireConn(stream) catch {
            _ = self.server.active_connections.fetchSub(1, .monotonic);
            stream.close(self.io);
            return;
        };
        conn.shard_index = self.conns.items.len;
        self.conns.append(self.allocator, conn) catch {
            _ = self.server.active_connections.fetchSub(1, .monotonic);
            stream.close(self.io);
            conn.destroy(self.allocator);
            return;
        };
        self.poller.addRead(conn.fd, @intFromPtr(conn)) catch {
            _ = self.conns.pop();
            _ = self.server.active_connections.fetchSub(1, .monotonic);
            stream.close(self.io);
            conn.destroy(self.allocator);
            return;
        };
        conn.read_armed = true;
        conn.deadline_ms = deadlineAfter(Time.monotonicNowMilliseconds(), self.server.header_timeout_ms);
        _ = self.server.reactor_connections_active.fetchAdd(1, .monotonic);
    }

    fn detachFromShard(self: *Shard, conn: *Conn) void {
        self.poller.del(conn.fd);
        const idx = conn.shard_index;
        const last = self.conns.items.len - 1;
        if (idx != last) {
            const moved = self.conns.items[last];
            self.conns.items[idx] = moved;
            moved.shard_index = idx;
        }
        _ = self.conns.pop();
        _ = self.server.reactor_connections_active.fetchSub(1, .monotonic);
    }

    fn pushPendingFree(self: *Shard, conn: *Conn) void {
        conn.next_pending_free = self.pending_free_head;
        self.pending_free_head = conn;
    }

    fn retireConn(self: *Shard, conn: *Conn) void {
        conn.releaseBuffersForFreelist(self.allocator);
        if (self.free_conns.items.len < max_free_conns) {
            self.free_conns.append(self.allocator, conn) catch {
                self.pushPendingFree(conn);
            };
        } else {
            self.pushPendingFree(conn);
        }
    }

    fn drainPendingFree(self: *Shard) void {
        var cur = self.pending_free_head;
        self.pending_free_head = null;
        while (cur) |c| {
            const next = c.next_pending_free;
            c.destroy(self.allocator);
            cur = next;
        }
    }

    fn closeConn(self: *Shard, conn: *Conn) void {
        if (conn.closed) return;
        conn.closed = true;
        self.detachFromShard(conn);
        _ = self.server.active_connections.fetchSub(1, .monotonic);
        conn.stream.close(self.io);
        self.retireConn(conn);
    }

    fn handoffConn(self: *Shard, conn: *Conn) void {
        if (conn.closed) return;
        conn.closed = true;
        self.detachFromShard(conn);
        const stream = conn.stream;
        const unread = conn.available();
        const prefetched: ?[]u8 = if (unread.len > 0)
            self.allocator.dupe(u8, unread) catch |err| {
                // Dropping already-read bytes would desynchronize the handed-off
                // stream (H2 preface / WS upgrade / SSE). Close cleanly instead.
                std.log.warn("[Reactor] handoff prefetch dupe failed ({s}); closing connection", .{@errorName(err)});
                _ = self.server.active_connections.fetchSub(1, .monotonic);
                stream.close(self.io);
                self.retireConn(conn);
                return;
            }
        else
            null;
        setNonBlocking(stream.socket.handle, false) catch |err| {
            std.log.debug("[Reactor] restore blocking failed on handoff: {s}", .{@errorName(err)});
        };
        self.retireConn(conn);
        _ = self.server.reactor_handoffs_total.fetchAdd(1, .monotonic);
        // Transfers both fd and active_connections slot ownership to the fiber.
        self.server.dispatchReactorHandoff(stream, prefetched);
    }

    fn run(self: *Shard) void {
        var events: [128]ReadyEvent = undefined;
        var batch_streams: std.ArrayList(std.Io.net.Stream) = .empty;
        defer batch_streams.deinit(self.allocator);

        while (true) {
            // Dekker ordering against `wake()`: clear `wake_pending` *after*
            // any previous pipe drain and *before* inspecting `incoming`/`done`
            // so a producer that enqueues after this store is guaranteed to see
            // `false` and write a fresh byte to the wake pipe.
            self.wake_pending.store(false, .seq_cst);

            // Drain incoming newly accepted connections.
            {
                self.incoming_mutex.lockUncancelable(self.io);
                if (self.incoming.items.len > 0) {
                    std.mem.swap(std.ArrayList(std.Io.net.Stream), &self.incoming, &batch_streams);
                }
                self.incoming_mutex.unlock(self.io);
            }
            for (batch_streams.items) |s| self.addConn(s);
            batch_streams.clearRetainingCapacity();

            // Drain completed worker jobs (intrusive FIFO, zero allocation).
            var done_list: ?*Conn = null;
            {
                self.done_mutex.lockUncancelable(self.io);
                done_list = self.done_head;
                self.done_head = null;
                self.done_tail = null;
                self.done_mutex.unlock(self.io);
            }
            while (done_list) |c| {
                done_list = c.next_done;
                c.next_done = null;
                self.finishExecution(c, c.keep_alive_next);
            }

            if (self.stopping.load(.acquire)) {
                // Keep looping while any connection is still executing on a worker
                // so workers always have a live shard to post completion to.
                var in_worker_count: usize = 0;
                for (self.conns.items) |c| {
                    if (c.state == .in_worker) in_worker_count += 1;
                }
                if (in_worker_count == 0) break;
            }

            const n = self.poller.wait(&events, 50);
            for (events[0..n]) |ev| {
                if (ev.udata == 0) {
                    self.drainWakePipe();
                    continue;
                }
                const conn: *Conn = @ptrFromInt(ev.udata);
                if (conn.closed or conn.state == .in_worker) continue;
                if (ev.writable and conn.state == .writing_response) {
                    self.onWritable(conn);
                    if (conn.closed) continue;
                }
                if (ev.readable and !self.stopping.load(.acquire) and (conn.state == .reading_head or conn.state == .reading_body)) {
                    self.onReadable(conn);
                    if (conn.closed) continue;
                }
                if (ev.eof_or_err and !conn.closed and conn.state != .in_worker) {
                    // `onReadable` already drained any readable bytes above (when
                    // not stopping). Closing unconditionally prevents level-triggered
                    // `EPOLLERR`/`EPOLLHUP` from spinning at 100% CPU until timeout.
                    self.closeConn(conn);
                }
            }
            self.drainPendingFree();

            const now_ms = Time.monotonicNowMilliseconds();
            if (now_ms - self.last_sweep_ms >= 50) {
                self.last_sweep_ms = now_ms;
                self.sweepTimeouts(now_ms);
                self.drainPendingFree();
            }
        }

        // Teardown remaining connections cleanly.
        while (self.conns.items.len > 0) {
            const c = self.conns.items[self.conns.items.len - 1];
            self.closeConn(c);
        }
        self.drainPendingFree();
    }

    fn sweepTimeouts(self: *Shard, now_ms: i64) void {
        var i: usize = 0;
        while (i < self.conns.items.len) {
            const conn = self.conns.items[i];
            if (conn.state == .in_worker or conn.deadline_ms == 0 or now_ms < conn.deadline_ms) {
                i += 1;
                continue;
            }
            switch (conn.state) {
                .reading_head => {
                    if (conn.is_idle and !conn.head_started) {
                        // Quiet keep-alive idle expiration — close without 408.
                        self.closeConn(conn);
                    } else {
                        self.sendTransportErrorAndClose(conn, 408, "Request Timeout", false);
                        if (i < self.conns.items.len and self.conns.items[i] == conn) i += 1;
                    }
                },
                .reading_body => {
                    const is_head = if (conn.parsed_req) |r| r.method == .HEAD else false;
                    self.sendTransportErrorAndClose(conn, 408, "Request Timeout", is_head);
                    if (i < self.conns.items.len and self.conns.items[i] == conn) i += 1;
                },
                .writing_response => {
                    self.closeConn(conn);
                },
                .in_worker => {
                    i += 1;
                },
            }
        }
    }

    fn onReadable(self: *Shard, conn: *Conn) void {
        while (!conn.closed) {
            switch (conn.state) {
                .reading_head => {
                    conn.compactIfNeeded();
                    if (conn.read_end >= conn.read_buf.len) {
                        self.sendTransportErrorAndClose(conn, 431, "Request Header Fields Too Large", false);
                        return;
                    }
                    const rc = std.c.recv(
                        conn.fd,
                        conn.read_buf[conn.read_end..].ptr,
                        conn.read_buf.len - conn.read_end,
                        std.posix.MSG.DONTWAIT,
                    );
                    switch (std.posix.errno(rc)) {
                        .SUCCESS => {
                            const n: usize = @intCast(rc);
                            if (n == 0) {
                                self.closeConn(conn);
                                return;
                            }
                            if (!conn.head_started) {
                                conn.head_started = true;
                                conn.deadline_ms = deadlineAfter(Time.monotonicNowMilliseconds(), self.server.header_timeout_ms);
                            }
                            conn.read_end += n;
                            if (!self.tryAdvanceHead(conn)) return;
                        },
                        .INTR => continue,
                        .AGAIN => return,
                        else => {
                            self.closeConn(conn);
                            return;
                        },
                    }
                },
                .reading_body => {
                    const remaining = conn.body_needed - conn.body_buf.items.len;
                    if (conn.body_buf.items.len == conn.body_buf.capacity) {
                        const next_cap = @min(
                            conn.body_needed,
                            @max(conn.body_buf.capacity *| 2, conn.body_buf.items.len + @min(remaining, initial_body_alloc_bytes)),
                        );
                        conn.body_buf.ensureTotalCapacityPrecise(conn.arena.allocator(), next_cap) catch {
                            const is_head = if (conn.parsed_req) |r| r.method == .HEAD else false;
                            self.sendTransportErrorAndClose(conn, 500, "Internal Server Error", is_head);
                            return;
                        };
                    }
                    const space = @min(remaining, conn.body_buf.capacity - conn.body_buf.items.len);
                    const rc = std.c.recv(
                        conn.fd,
                        conn.body_buf.unusedCapacitySlice().ptr,
                        space,
                        std.posix.MSG.DONTWAIT,
                    );
                    switch (std.posix.errno(rc)) {
                        .SUCCESS => {
                            const n: usize = @intCast(rc);
                            if (n == 0) {
                                const is_head = if (conn.parsed_req) |r| r.method == .HEAD else false;
                                self.sendTransportErrorAndClose(conn, 400, "Bad Request", is_head);
                                return;
                            }
                            conn.body_buf.items.len += n;
                            if (conn.body_buf.items.len >= conn.body_needed) {
                                conn.parsed_req.?.body = conn.body_buf.items[0..conn.body_needed];
                                conn.parsed_req.?.body_borrowed = false;
                                self.startExecution(conn);
                                return;
                            }
                        },
                        .INTR => continue,
                        .AGAIN => return,
                        else => {
                            self.closeConn(conn);
                            return;
                        },
                    }
                },
                .in_worker, .writing_response => return,
            }
        }
    }

    /// Returns true if the read loop should continue (more bytes needed / reading_body),
    /// false if it transitioned out of `reading_head`, blocked, or closed.
    fn tryAdvanceHead(self: *Shard, conn: *Conn) bool {
        return self.tryAdvanceHeadMode(conn, true);
    }

    /// Variant called from inside `onWritable`'s iterative pipelining loop:
    /// prepares the next response in `conn.write_buf` and sets `conn.state = .writing_response`
    /// without recursing into `onWritable`. Returns true iff `conn` is ready to flush.
    fn tryAdvanceHeadNoFlush(self: *Shard, conn: *Conn) bool {
        _ = self.tryAdvanceHeadMode(conn, false);
        return !conn.closed and conn.state == .writing_response;
    }

    fn tryAdvanceHeadMode(self: *Shard, conn: *Conn, flush_immediately: bool) bool {
        const avail = conn.available();
        const search_start = if (conn.scan_from > 3) conn.scan_from - 3 else 0;
        const rel = std.mem.indexOf(u8, avail[search_start..], "\r\n\r\n") orelse {
            conn.scan_from = avail.len;
            return true;
        };
        const head_end = search_start + rel;

        server_mod.resetRequestArena(&conn.arena);
        const arena_alloc = conn.arena.allocator();

        switch (self.server.inspectReactorHead(arena_alloc, conn.availableMut(), head_end)) {
            .handoff => {
                self.handoffConn(conn);
                return false;
            },
            .transport_error => |te| {
                self.prepareTransportErrorAndClose(conn, te.status, te.message, te.is_head, flush_immediately);
                return false;
            },
            .ready => |ready| {
                conn.head_bytes = ready.head_bytes;
                conn.parsed_req = ready.request;
                if (ready.content_len == 0) {
                    conn.body_from_buf = 0;
                    conn.body_needed = 0;
                    conn.body_buf = .empty;
                    self.startExecutionMode(conn, flush_immediately);
                    return false;
                }
                const window = conn.available();
                const extra: usize = if (window.len > ready.head_bytes) window.len - ready.head_bytes else 0;
                if (extra >= ready.content_len) {
                    conn.parsed_req.?.body = window[ready.head_bytes..][0..ready.content_len];
                    conn.parsed_req.?.body_borrowed = true;
                    conn.body_from_buf = ready.content_len;
                    conn.body_needed = ready.content_len;
                    conn.body_buf = .empty;
                    self.startExecutionMode(conn, flush_immediately);
                    return false;
                }
                const initial_cap = @min(ready.content_len, @max(extra, initial_body_alloc_bytes));
                var body_buf: std.ArrayList(u8) = .empty;
                body_buf.ensureTotalCapacityPrecise(arena_alloc, initial_cap) catch {
                    self.prepareTransportErrorAndClose(conn, 500, "Internal Server Error", ready.request.method == .HEAD, flush_immediately);
                    return false;
                };
                conn.body_from_buf = extra;
                if (extra > 0) {
                    body_buf.appendSliceAssumeCapacity(window[ready.head_bytes..][0..extra]);
                }
                conn.body_buf = body_buf;
                conn.body_needed = ready.content_len;
                conn.state = .reading_body;
                conn.deadline_ms = deadlineAfter(Time.monotonicNowMilliseconds(), self.server.body_timeout_ms);
                return true;
            },
        }
    }

    fn startExecution(self: *Shard, conn: *Conn) void {
        self.startExecutionMode(conn, true);
    }

    fn startExecutionMode(self: *Shard, conn: *Conn, flush_immediately: bool) void {
        conn.write_buf.clearRetainingCapacity();
        conn.write_off = 0;
        if (self.worker_pool) |pool| {
            // Disarm fd while worker exclusively owns `conn`.
            self.poller.setEvents(conn.fd, @intFromPtr(conn), false, false) catch |err| {
                std.log.debug("[Reactor] disarm before worker failed: {s}", .{@errorName(err)});
                self.closeConn(conn);
                return;
            };
            conn.read_armed = false;
            conn.write_armed = false;
            conn.state = .in_worker;
            pool.submit(conn) catch |err| {
                if (err == error.QueueFull) {
                    const is_head = if (conn.parsed_req) |r| r.method == .HEAD else false;
                    if (conn.parsed_req) |*r| r.deinit(conn.arena.allocator());
                    conn.parsed_req = null;
                    self.prepareTransportErrorAndClose(conn, 503, "Service Unavailable", is_head, flush_immediately);
                    return;
                }
                if (conn.parsed_req) |*r| r.deinit(conn.arena.allocator());
                conn.parsed_req = null;
                self.closeConn(conn);
                return;
            };
            return;
        }
        const req_ptr = &conn.parsed_req.?;
        const keep_alive = self.server.dispatchReactorRequest(
            conn.arena.allocator(),
            req_ptr,
            &conn.write_buf,
        );
        conn.parsed_req = null;
        self.finishExecutionMode(conn, keep_alive, flush_immediately);
    }

    fn sendTransportErrorAndClose(self: *Shard, conn: *Conn, status: u16, message: []const u8, is_head: bool) void {
        self.prepareTransportErrorAndClose(conn, status, message, is_head, true);
    }

    fn prepareTransportErrorAndClose(self: *Shard, conn: *Conn, status: u16, message: []const u8, is_head: bool, flush_immediately: bool) void {
        conn.write_buf.clearRetainingCapacity();
        conn.write_off = 0;
        conn.parsed_req = null;
        server_mod.serializeTransportErrorToList(self.allocator, &conn.write_buf, status, message, is_head) catch {
            self.closeConn(conn);
            return;
        };
        conn.close_after_write = true;
        conn.state = .writing_response;
        if (flush_immediately) self.onWritable(conn);
    }

    fn finishExecution(self: *Shard, conn: *Conn, keep_alive: bool) void {
        self.finishExecutionMode(conn, keep_alive, true);
    }

    fn finishExecutionMode(self: *Shard, conn: *Conn, keep_alive: bool, flush_immediately: bool) void {
        // Consume the completed request from `read_buf` (borrowed slices were
        // already dropped inside `dispatchReactorRequest`).
        conn.consume(conn.head_bytes + conn.body_from_buf);
        conn.head_bytes = 0;
        conn.body_from_buf = 0;
        conn.body_buf = .empty;
        conn.scan_from = 0;
        conn.req_count += 1;

        conn.close_after_write = !keep_alive or
            conn.req_count >= self.server.max_requests_per_conn or
            !self.server.running.load(.monotonic);

        conn.state = .writing_response;
        if (flush_immediately) self.onWritable(conn);
    }

    /// Flush `conn.write_buf` and, if pipelined requests are already buffered in
    /// `read_buf` (inline mode), drive them iteratively rather than recursing
    /// through `onWritable -> tryAdvanceHead -> startExecution -> onWritable`.
    fn onWritable(self: *Shard, conn: *Conn) void {
        while (!conn.closed and conn.state == .writing_response) {
            const bytes = conn.write_buf.items;
            while (conn.write_off < bytes.len) {
                const rc = std.c.send(
                    conn.fd,
                    bytes[conn.write_off..].ptr,
                    bytes.len - conn.write_off,
                    std.posix.MSG.NOSIGNAL | std.posix.MSG.DONTWAIT,
                );
                switch (std.posix.errno(rc)) {
                    .SUCCESS => {
                        const n: usize = @intCast(rc);
                        if (n == 0) {
                            self.closeConn(conn);
                            return;
                        }
                        conn.write_off += n;
                    },
                    .INTR => continue,
                    .AGAIN => {
                        conn.deadline_ms = deadlineAfter(Time.monotonicNowMilliseconds(), self.server.response_write_timeout_ms);
                        if (!conn.write_armed) {
                            self.poller.setEvents(conn.fd, @intFromPtr(conn), false, true) catch {
                                self.closeConn(conn);
                                return;
                            };
                            conn.read_armed = false;
                            conn.write_armed = true;
                        }
                        return;
                    },
                    else => {
                        self.closeConn(conn);
                        return;
                    },
                }
            }

            // Response completely written.
            conn.shrinkWriteBufIfOversized(self.allocator);
            conn.write_off = 0;

            if (conn.close_after_write) {
                self.closeConn(conn);
                return;
            }

            // Transition cleanly back to keep-alive reading.
            conn.state = .reading_head;
            conn.head_started = false;
            conn.is_idle = conn.dataLen() == 0;
            const next_timeout_ms = if (conn.is_idle)
                self.server.effectiveIdleTimeoutMs()
            else
                self.server.header_timeout_ms;
            conn.deadline_ms = deadlineAfter(Time.monotonicNowMilliseconds(), next_timeout_ms);

            if (!conn.read_armed or conn.write_armed) {
                self.poller.setEvents(conn.fd, @intFromPtr(conn), true, false) catch {
                    self.closeConn(conn);
                    return;
                };
                conn.read_armed = true;
                conn.write_armed = false;
            }

            // Process pipelined bytes already sitting in `read_buf`.
            if (conn.dataLen() == 0) return;
            conn.head_started = true;
            if (!self.tryAdvanceHeadNoFlush(conn)) return;
            // `tryAdvanceHeadNoFlush` transitioned `conn.state` to `.writing_response`
            // (inline execution) or `.reading_body` / `.in_worker`; loop only when
            // there is another response ready to flush immediately.
        }
    }
};

fn deadlineAfter(now_ms: i64, timeout_ms: u32) i64 {
    if (timeout_ms == 0) return 0;
    return now_ms + @as(i64, timeout_ms);
}

pub const Reactor = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    shards: []Shard,
    worker_pool: ?*WorkerPool,
    next_shard: std.atomic.Value(usize) = .init(0),

    pub fn init(allocator: std.mem.Allocator, io: std.Io, server: *Server, cfg: Config) !*Reactor {
        if (!supported) return error.Unsupported;

        const shard_count: usize = if (cfg.shards != 0)
            cfg.shards
        else blk: {
            const cpus = std.Thread.getCpuCount() catch 4;
            break :blk @min(@max(cpus, 1), 8);
        };

        const r = try allocator.create(Reactor);
        errdefer allocator.destroy(r);

        const worker_pool: ?*WorkerPool = if (cfg.worker_threads > 0)
            try WorkerPool.init(allocator, io, server, cfg.worker_threads, cfg.worker_queue_cap)
        else
            null;
        errdefer if (worker_pool) |wp| wp.shutdown();

        const shards = try allocator.alloc(Shard, shard_count);
        errdefer allocator.free(shards);

        var initialized: usize = 0;
        errdefer {
            for (shards[0..initialized]) |*s| {
                s.requestStop();
                s.joinAndDeinit();
            }
        }

        for (shards) |*s| {
            try s.init(allocator, io, server, worker_pool);
            initialized += 1;
        }
        for (shards) |*s| {
            try s.startThread();
        }

        r.* = .{
            .allocator = allocator,
            .io = io,
            .shards = shards,
            .worker_pool = worker_pool,
        };
        return r;
    }

    pub fn dispatch(self: *Reactor, stream: std.Io.net.Stream) !void {
        const idx = self.next_shard.fetchAdd(1, .monotonic) % self.shards.len;
        try self.shards[idx].enqueueStream(stream);
    }

    pub fn stopAndDeinit(self: *Reactor) void {
        // Signal shards to stop accepting new reads, then drain worker pool first
        // so every in-flight worker completion lands on a live shard before shard
        // threads exit.
        for (self.shards) |*s| s.requestStop();
        if (self.worker_pool) |wp| {
            wp.shutdown();
            self.worker_pool = null;
        }
        for (self.shards) |*s| s.requestStop();
        for (self.shards) |*s| s.joinAndDeinit();
        self.allocator.free(self.shards);
        self.allocator.destroy(self);
    }
};

// ==== Tests ====

fn waitForServerReady(server: *Server, io: std.Io) !u16 {
    var attempts: usize = 0;
    while (!server.running.load(.acquire) and attempts < 200) : (attempts += 1) {
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(5), .awake) catch |err| std.log.debug("sleep interrupted: {}", .{err});
    }
    if (!server.running.load(.acquire)) return error.ServerNotReady;
    const listener = server.listener orelse return error.ServerNotReady;
    return listener.socket.address.getPort();
}

fn readUntilContains(stream: std.Io.net.Stream, buf: []u8, needle: []const u8) ![]const u8 {
    var total: usize = 0;
    while (total < buf.len) {
        const n = try std.posix.read(stream.socket.handle, buf[total..]);
        if (n == 0) break;
        total += n;
        if (std.mem.indexOf(u8, buf[0..total], needle) != null) break;
    }
    return buf[0..total];
}

test "Reactor inline mode: keep-alive, pipelining, POST body, 404, 413, Connection close" {
    if (!supported or !NetworkProbe.available()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var server = Server.initWithConfig(io, allocator, .{
        .port = 0,
        .max_body_size = 64,
        .io_mode = .reactor,
        .reactor_shards = 2,
        .reactor_worker_threads = 0,
    });
    defer server.deinit();

    try server.addRoute(.{
        .method = .GET,
        .path = "/ping",
        .handler = struct {
            fn h(ctx: *Context) anyerror!void {
                try ctx.text(200, "pong");
            }
        }.h,
    });
    try server.addRoute(.{
        .method = .POST,
        .path = "/echo",
        .handler = struct {
            fn h(ctx: *Context) anyerror!void {
                try ctx.text(200, ctx.body orelse "");
            }
        }.h,
    });

    const thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *Server) void {
            s.start() catch |err| std.log.debug("reactor test server start exited: {}", .{err});
        }
    }.run, .{&server});
    defer {
        server.stop();
        thread.join();
    }

    const port = try waitForServerReady(&server, io);
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);

    // 1. Keep-alive GET + POST + pipelined two GETs + 404 + Connection: close.
    {
        var stream = try addr.connect(io, .{ .mode = .stream });
        defer stream.close(io);

        var wbuf: [1024]u8 = undefined;
        var writer = stream.writer(io, &wbuf);
        var out: [4096]u8 = undefined;

        try writer.interface.writeAll("GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n");
        try writer.interface.flush();
        const r1 = try readUntilContains(stream, &out, "pong");
        try std.testing.expect(std.mem.indexOf(u8, r1, "200 OK") != null);

        // POST with body split across two writes to exercise `.reading_body`.
        try writer.interface.writeAll("POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 11\r\n\r\nhello");
        try writer.interface.flush();
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch |err| std.log.debug("sleep interrupted: {}", .{err});
        try writer.interface.writeAll(" world");
        try writer.interface.flush();
        const r2 = try readUntilContains(stream, &out, "hello world");
        try std.testing.expect(std.mem.indexOf(u8, r2, "200 OK") != null);

        // Pipelined 2x GET + final Connection: close 404.
        try writer.interface.writeAll(
            "GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
                "GET /missing HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
        );
        try writer.interface.flush();
        const r3 = try readUntilContains(stream, &out, "Not Found");
        try std.testing.expect(std.mem.indexOf(u8, r3, "pong") != null);
        try std.testing.expect(std.mem.indexOf(u8, r3, "404 Not Found") != null);
    }

    // 2. Oversized Content-Length -> 413 Payload Too Large.
    {
        var stream = try addr.connect(io, .{ .mode = .stream });
        defer stream.close(io);

        var wbuf: [512]u8 = undefined;
        var writer = stream.writer(io, &wbuf);
        try writer.interface.writeAll("POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1024\r\n\r\n");
        try writer.interface.flush();

        var out: [1024]u8 = undefined;
        const r = try readUntilContains(stream, &out, "Payload Too Large");
        try std.testing.expect(std.mem.indexOf(u8, r, "HTTP/1.1 413 ") != null);
    }
}

test "Reactor worker pool mode: 32 concurrent keep-alive clients" {
    if (!supported or !NetworkProbe.available()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var server = Server.initWithConfig(io, allocator, .{
        .port = 0,
        .io_mode = .reactor,
        .reactor_shards = 2,
        .reactor_worker_threads = 4,
    });
    defer server.deinit();

    try server.addRoute(.{
        .method = .GET,
        .path = "/work/{id}",
        .handler = struct {
            fn h(ctx: *Context) anyerror!void {
                const id = ctx.param("id") orelse "0";
                try ctx.jsonStruct(200, .{ .id = id, .ok = true });
            }
        }.h,
    });

    const thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *Server) void {
            s.start() catch |err| std.log.debug("reactor test server start exited: {}", .{err});
        }
    }.run, .{&server});
    defer {
        server.stop();
        thread.join();
    }

    const port = try waitForServerReady(&server, io);

    const ClientRunner = struct {
        fn run(io_in: std.Io, p: u16, cid: usize, ok_count: *std.atomic.Value(u32)) void {
            const addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", p) catch return;
            var stream = addr.connect(io_in, .{ .mode = .stream }) catch return;
            defer stream.close(io_in);

            var wbuf: [512]u8 = undefined;
            var writer = stream.writer(io_in, &wbuf);
            var out: [1024]u8 = undefined;
            var req_buf: [128]u8 = undefined;

            var i: usize = 0;
            while (i < 5) : (i += 1) {
                const req = std.fmt.bufPrint(&req_buf, "GET /work/{d} HTTP/1.1\r\nHost: localhost\r\n\r\n", .{cid}) catch return;
                writer.interface.writeAll(req) catch return;
                writer.interface.flush() catch return;
                const resp = readUntilContains(stream, &out, "\"ok\":true") catch return;
                if (std.mem.indexOf(u8, resp, "200 OK") != null) {
                    _ = ok_count.fetchAdd(1, .monotonic);
                }
            }
        }
    };

    var ok_count: std.atomic.Value(u32) = .init(0);
    var clients: [32]std.Thread = undefined;
    for (&clients, 0..) |*t, i| {
        t.* = try std.Thread.spawn(.{}, ClientRunner.run, .{ io, port, i, &ok_count });
    }
    for (&clients) |*t| t.join();

    try std.testing.expectEqual(@as(u32, 32 * 5), ok_count.load(.acquire));
}

test "Reactor enforces slowloris header timeout (408) and idle close" {
    if (!supported or !NetworkProbe.available()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var server = Server.initWithConfig(io, allocator, .{
        .port = 0,
        .io_mode = .reactor,
        .reactor_shards = 1,
        .header_timeout_ms = 120,
        .idle_timeout_ms = 120,
    });
    defer server.deinit();

    try server.addRoute(.{
        .method = .GET,
        .path = "/ok",
        .handler = struct {
            fn h(ctx: *Context) anyerror!void {
                try ctx.text(200, "ok");
            }
        }.h,
    });

    const thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *Server) void {
            s.start() catch |err| std.log.debug("reactor test server start exited: {}", .{err});
        }
    }.run, .{&server});
    defer {
        server.stop();
        thread.join();
    }

    const port = try waitForServerReady(&server, io);
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);

    // 1. Slowloris incomplete head -> 408 Request Timeout.
    {
        var stream = try addr.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var wbuf: [128]u8 = undefined;
        var writer = stream.writer(io, &wbuf);
        try writer.interface.writeAll("GET /ok HTTP/1.1\r\nHost: local");
        try writer.interface.flush();

        var out: [1024]u8 = undefined;
        const r = try readUntilContains(stream, &out, "Request Timeout");
        try std.testing.expect(std.mem.indexOf(u8, r, "HTTP/1.1 408 ") != null);
    }

    // 2. Keep-alive idle after completed request -> quiet EOF (no 408).
    {
        var stream = try addr.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var wbuf: [128]u8 = undefined;
        var writer = stream.writer(io, &wbuf);
        try writer.interface.writeAll("GET /ok HTTP/1.1\r\nHost: localhost\r\n\r\n");
        try writer.interface.flush();

        var out: [1024]u8 = undefined;
        const r = try readUntilContains(stream, &out, "ok");
        try std.testing.expect(std.mem.indexOf(u8, r, "200 OK") != null);

        // Wait for idle timeout; peer should see EOF with zero extra bytes.
        const n = std.posix.read(stream.socket.handle, &out) catch 0;
        try std.testing.expectEqual(@as(usize, 0), n);
    }
}

test "Reactor hands off WebSocket upgrade seamlessly to connFiber" {
    if (!supported or !NetworkProbe.available()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var server = Server.initWithConfig(io, allocator, .{
        .port = 0,
        .io_mode = .reactor,
        .reactor_shards = 1,
    });
    defer server.deinit();

    const WsEcho = struct {
        fn onConnect(_: *Context, framer_ptr: ?*anyopaque) ?*anyopaque {
            return framer_ptr;
        }
        fn onMessage(session: ?*anyopaque, payload: []const u8, _: server_mod.WsFrameKind) void {
            const framer: *WsFramer = @ptrCast(@alignCast(session orelse return));
            framer.writeText(payload) catch |err| std.log.debug("ws echo writeText: {}", .{err});
        }
        fn onClose(_: ?*anyopaque) void {}
    };

    var reg = RouteRegistrar.init(&server, "");
    try reg.ws("/ws", WsEcho.onConnect, WsEcho.onMessage, WsEcho.onClose, null);

    const thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *Server) void {
            s.start() catch |err| std.log.debug("reactor test server start exited: {}", .{err});
        }
    }.run, .{&server});
    defer {
        server.stop();
        thread.join();
    }

    const port = try waitForServerReady(&server, io);
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    var stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var wbuf: [512]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    try writer.interface.writeAll(
        "GET /ws HTTP/1.1\r\n" ++
            "Host: localhost\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
            "Sec-WebSocket-Version: 13\r\n\r\n",
    );
    try writer.interface.flush();

    var out: [1024]u8 = undefined;
    const handshake_resp = try readUntilContains(stream, &out, "\r\n\r\n");
    try std.testing.expect(std.mem.indexOf(u8, handshake_resp, "101 Switching Protocols") != null);

    // Send a masked client text frame "hi" and verify server echoes unmasked "hi".
    const frame = [_]u8{
        0x81, // FIN + text
        0x82, // MASK + len 2
        0x11,       0x22,       0x33, 0x44, // mask key
        'h' ^ 0x11, 'i' ^ 0x22,
    };
    try writer.interface.writeAll(&frame);
    try writer.interface.flush();

    var echo_buf: [16]u8 = undefined;
    var got: usize = 0;
    while (got < 4) {
        const n = try std.posix.read(stream.socket.handle, echo_buf[got..]);
        if (n == 0) break;
        got += n;
    }
    try std.testing.expectEqual(@as(usize, 4), got);
    try std.testing.expectEqual(@as(u8, 0x81), echo_buf[0]);
    try std.testing.expectEqual(@as(u8, 0x02), echo_buf[1]);
    try std.testing.expectEqualStrings("hi", echo_buf[2..4]);
    try std.testing.expectEqual(@as(u64, 1), server.reactor_handoffs_total.load(.acquire));
}

test "Reactor streams large response across EAGAIN/writable and keeps connection alive" {
    if (!supported or !NetworkProbe.available()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var server = Server.initWithConfig(io, allocator, .{
        .port = 0,
        .socket_buffer_bytes = 2048, // small send buffer forces partial send + EVFILT.WRITE/EPOLLOUT
        .io_mode = .reactor,
        .reactor_shards = 1,
    });
    defer server.deinit();

    const payload_len: usize = 512 * 1024;
    try server.addRoute(.{
        .method = .GET,
        .path = "/big",
        .handler = struct {
            fn h(ctx: *Context) anyerror!void {
                const big = try ctx.allocator.alloc(u8, 512 * 1024);
                @memset(big, 'Z');
                big[0] = 'A';
                big[big.len - 1] = 'Q';
                try ctx.text(200, big);
            }
        }.h,
    });
    try server.addRoute(.{
        .method = .GET,
        .path = "/after",
        .handler = struct {
            fn h(ctx: *Context) anyerror!void {
                try ctx.text(200, "alive");
            }
        }.h,
    });

    const thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *Server) void {
            s.start() catch |err| std.log.debug("reactor big test server exited: {}", .{err});
        }
    }.run, .{&server});
    defer {
        server.stop();
        thread.join();
    }

    const port = try waitForServerReady(&server, io);
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    var stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var wbuf: [256]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    try writer.interface.writeAll("GET /big HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try writer.interface.flush();

    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(allocator);
    var chunk: [16384]u8 = undefined;
    var header_end: ?usize = null;
    while (true) {
        const n = try std.posix.read(stream.socket.handle, &chunk);
        if (n == 0) break;
        try resp.appendSlice(allocator, chunk[0..n]);
        if (header_end == null) {
            if (std.mem.indexOf(u8, resp.items, "\r\n\r\n")) |idx| {
                header_end = idx + 4;
            }
        }
        if (header_end) |he| {
            if (resp.items.len - he >= payload_len) break;
        }
    }
    const he = header_end orelse return error.MissingHeaders;
    const body = resp.items[he..];
    try std.testing.expectEqual(payload_len, body.len);
    try std.testing.expectEqual(@as(u8, 'A'), body[0]);
    try std.testing.expectEqual(@as(u8, 'Q'), body[body.len - 1]);

    // Same keep-alive socket must still serve a follow-up request cleanly.
    try writer.interface.writeAll("GET /after HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    try writer.interface.flush();
    var out: [512]u8 = undefined;
    const r2 = try readUntilContains(stream, &out, "alive");
    try std.testing.expect(std.mem.indexOf(u8, r2, "200 OK") != null);
}

test "Reactor hands off SSE and HTTP/2 prior-knowledge to connFiber" {
    if (!supported or !NetworkProbe.available()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var server = Server.initWithConfig(io, allocator, .{
        .port = 0,
        .io_mode = .reactor,
        .reactor_shards = 1,
    });
    defer server.deinit();
    server.setHttp2Enabled(true);

    try server.addRoute(.{
        .method = .GET,
        .path = "/events",
        .handler = struct {
            fn h(ctx: *Context) anyerror!void {
                // Handoff to connFiber populates `ctx.stream` for real-time flush.
                if (ctx.stream == null) return error.ExpectedLiveStream;
                try ctx.startChunked(200, "text/event-stream");
                try ctx.writeChunk("data: live-sse\n\n");
                try ctx.endStream();
            }
        }.h,
    });

    const thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *Server) void {
            s.start() catch |err| std.log.debug("reactor handoff test server exited: {}", .{err});
        }
    }.run, .{&server});
    defer {
        server.stop();
        thread.join();
    }

    const port = try waitForServerReady(&server, io);
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);

    // 1. SSE request (`Accept: text/event-stream`) -> handoff to connFiber.
    {
        var stream = try addr.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var wbuf: [256]u8 = undefined;
        var writer = stream.writer(io, &wbuf);
        try writer.interface.writeAll(
            "GET /events HTTP/1.1\r\nHost: localhost\r\nAccept: text/event-stream\r\nConnection: close\r\n\r\n",
        );
        try writer.interface.flush();

        var out: [1024]u8 = undefined;
        const r = try readUntilContains(stream, &out, "data: live-sse");
        try std.testing.expect(std.mem.indexOf(u8, r, "200 OK") != null);
    }

    // 2. HTTP/2 prior-knowledge preface -> handoff to connFiber -> server SETTINGS frame (type 0x04).
    {
        var stream = try addr.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var wbuf: [256]u8 = undefined;
        var writer = stream.writer(io, &wbuf);
        // Client preface + empty client SETTINGS frame (9-byte header: len=0, type=4, flags=0, stream=0).
        const h2_init = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" ++ [_]u8{ 0, 0, 0, 0x04, 0, 0, 0, 0, 0 };
        try writer.interface.writeAll(h2_init);
        try writer.interface.flush();

        var hdr: [9]u8 = undefined;
        var got: usize = 0;
        while (got < 9) {
            const n = try std.posix.read(stream.socket.handle, hdr[got..]);
            if (n == 0) break;
            got += n;
        }
        try std.testing.expectEqual(@as(usize, 9), got);
        try std.testing.expectEqual(@as(u8, 0x04), hdr[3]); // SETTINGS frame
    }

    try std.testing.expectEqual(@as(u64, 2), server.reactor_handoffs_total.load(.acquire));
}

test "Reactor worker pool bounded queue sheds overflow with 503" {
    if (!supported or !NetworkProbe.available()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var server = Server.initWithConfig(io, allocator, .{
        .port = 0,
        .io_mode = .reactor,
        .reactor_shards = 1,
        .reactor_worker_threads = 1,
        .reactor_worker_queue_cap = 1,
    });
    defer server.deinit();

    try server.addRoute(.{
        .method = .GET,
        .path = "/slow",
        .handler = struct {
            fn h(ctx: *Context) anyerror!void {
                if (ctx.io) |cio| {
                    std.Io.sleep(cio, std.Io.Duration.fromMilliseconds(80), .awake) catch |err| {
                        std.log.debug("slow handler sleep: {}", .{err});
                    };
                }
                try ctx.text(200, "done");
            }
        }.h,
    });

    const thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *Server) void {
            s.start() catch |err| std.log.debug("reactor queue test server exited: {}", .{err});
        }
    }.run, .{&server});
    defer {
        server.stop();
        thread.join();
    }

    const port = try waitForServerReady(&server, io);

    const Probe = struct {
        fn run(io_in: std.Io, p: u16, ok_cnt: *std.atomic.Value(u32), s503_cnt: *std.atomic.Value(u32)) void {
            const addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", p) catch return;
            var stream = addr.connect(io_in, .{ .mode = .stream }) catch return;
            defer stream.close(io_in);
            var wbuf: [128]u8 = undefined;
            var writer = stream.writer(io_in, &wbuf);
            writer.interface.writeAll("GET /slow HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n") catch return;
            writer.interface.flush() catch return;

            var out: [512]u8 = undefined;
            var total: usize = 0;
            while (total < out.len) {
                const n = std.posix.read(stream.socket.handle, out[total..]) catch break;
                if (n == 0) break;
                total += n;
            }
            const resp = out[0..total];
            if (std.mem.indexOf(u8, resp, "HTTP/1.1 200 ") != null) {
                _ = ok_cnt.fetchAdd(1, .monotonic);
            } else if (std.mem.indexOf(u8, resp, "HTTP/1.1 503 ") != null) {
                _ = s503_cnt.fetchAdd(1, .monotonic);
            }
        }
    };

    var ok_cnt: std.atomic.Value(u32) = .init(0);
    var s503_cnt: std.atomic.Value(u32) = .init(0);
    var clients: [6]std.Thread = undefined;
    for (&clients) |*t| {
        t.* = try std.Thread.spawn(.{}, Probe.run, .{ io, port, &ok_cnt, &s503_cnt });
    }
    for (&clients) |*t| t.join();

    try std.testing.expect(ok_cnt.load(.acquire) >= 1);
    try std.testing.expect(s503_cnt.load(.acquire) >= 1);
    try std.testing.expectEqual(@as(u32, 6), ok_cnt.load(.acquire) + s503_cnt.load(.acquire));
    try std.testing.expect(server.reactor_worker_rejected_total.load(.acquire) >= 1);
    try std.testing.expectEqual(@as(u64, 0), server.reactor_worker_queue_depth.load(.acquire));
}

test "Server.fromEnv parses Reactor environment variables" {
    const allocator = std.testing.allocator;
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HTTP_PORT", "18080");
    try env.put("HTTP_IO_MODE", "reactor");
    try env.put("HTTP_REACTOR_SHARDS", "4");
    try env.put("HTTP_REACTOR_WORKERS", "12");
    try env.put("HTTP_REACTOR_WORKER_QUEUE_CAP", "512");

    var server = try Server.fromEnv(std.testing.io, allocator, &env);
    defer server.deinit();
    try std.testing.expectEqual(@as(u16, 18080), server.port);
    try std.testing.expectEqual(Server.IoMode.reactor, server.io_mode);
    try std.testing.expectEqual(@as(usize, 4), server.reactor_shards);
    try std.testing.expectEqual(@as(usize, 12), server.reactor_worker_threads);
    try std.testing.expectEqual(@as(usize, 512), server.reactor_worker_queue_cap);
}

test "Reactor: incremental body assembly handles multi-chunk payload past initial 16 KiB cap" {
    if (!@import("build_options").net_tests) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var server = Server.initWithConfig(io, allocator, .{
        .port = 0,
        .io_mode = .reactor,
        .reactor_shards = 1,
        .reactor_worker_threads = 0,
        .max_body_size = 256 * 1024,
    });
    defer server.deinit();

    const H = struct {
        fn echoLen(ctx: *server_mod.Context) !void {
            const body = ctx.body orelse "";
            var out_buf: [64]u8 = undefined;
            const first: u8 = if (body.len > 0) body[0] else 0;
            const last: u8 = if (body.len > 0) body[body.len - 1] else 0;
            const line = try std.fmt.bufPrint(&out_buf, "{d}:{c}:{c}", .{ body.len, first, last });
            try ctx.text(200, line);
        }
    };
    try server.addRoute(.{ .method = .POST, .path = "/upload", .handler = H.echoLen });

    var srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *Server) void {
            s.start() catch |err| {
                std.log.debug("reactor test server exit: {s}", .{@errorName(err)});
            };
        }
    }.run, .{&server});
    defer {
        server.stop();
        srv_thread.join();
    }

    const port = try waitForServerReady(&server, io);
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    var stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    // 48 KiB body (exceeds initial 16 KiB body allocation cap) sent in 3 chunks.
    const total_len: usize = 48 * 1024;
    const payload = try allocator.alloc(u8, total_len);
    defer allocator.free(payload);
    @memset(payload, 'x');
    payload[0] = 'A';
    payload[total_len - 1] = 'Z';

    var head_buf: [128]u8 = undefined;
    const head = try std.fmt.bufPrint(
        &head_buf,
        "POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{total_len},
    );
    var wbuf: [256]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    try writer.interface.writeAll(head);
    try writer.interface.writeAll(payload[0..8192]);
    try writer.interface.flush();
    try writer.interface.writeAll(payload[8192..32768]);
    try writer.interface.flush();
    try writer.interface.writeAll(payload[32768..]);
    try writer.interface.flush();

    var resp_buf: [512]u8 = undefined;
    var got: usize = 0;
    while (got < resp_buf.len) {
        const n = std.posix.read(stream.socket.handle, resp_buf[got..]) catch break;
        if (n == 0) break;
        got += n;
    }
    const resp = resp_buf[0..got];
    try std.testing.expect(std.mem.indexOf(u8, resp, "HTTP/1.1 200 ") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "49152:A:Z") != null);
}

test "Reactor: Conn.releaseBuffersForFreelist shrinks oversized write_buf and resets arena" {
    const allocator = std.testing.allocator;
    const conn = try allocator.create(Conn);
    conn.* = .{
        .shard = undefined,
        .stream = undefined,
        .fd = -1,
        .read_buf = try allocator.alloc(u8, 64),
        .arena = std.heap.ArenaAllocator.init(allocator),
    };
    defer conn.destroy(allocator);

    try conn.write_buf.ensureTotalCapacity(allocator, max_retained_write_buf_bytes * 4);
    try conn.write_buf.appendNTimes(allocator, 'a', max_retained_write_buf_bytes * 2);
    _ = try conn.arena.allocator().alloc(u8, 256 * 1024);

    try std.testing.expect(conn.write_buf.capacity > max_retained_write_buf_bytes);
    conn.releaseBuffersForFreelist(allocator);
    try std.testing.expectEqual(@as(usize, 0), conn.write_buf.capacity);
    try std.testing.expectEqual(@as(usize, 0), conn.write_buf.items.len);
}

test "Reactor: intrusive postDone and pending_free require zero allocations" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var shard = Shard{
        .allocator = failing.allocator(),
        .io = io,
        .server = undefined,
        .worker_pool = null,
    };

    const c1 = try allocator.create(Conn);
    c1.* = .{
        .shard = &shard,
        .stream = undefined,
        .fd = -1,
        .read_buf = try allocator.alloc(u8, 16),
        .arena = std.heap.ArenaAllocator.init(allocator),
    };
    const c2 = try allocator.create(Conn);
    c2.* = .{
        .shard = &shard,
        .stream = undefined,
        .fd = -1,
        .read_buf = try allocator.alloc(u8, 16),
        .arena = std.heap.ArenaAllocator.init(allocator),
    };

    // Must not allocate (failing allocator fails on first alloc) and must preserve FIFO order.
    shard.postDone(c1);
    shard.postDone(c2);
    try std.testing.expectEqual(c1, shard.done_head.?);
    try std.testing.expectEqual(c2, shard.done_head.?.next_done.?);
    try std.testing.expectEqual(@as(?*Conn, null), c2.next_done);

    // Intrusive deferred free also requires zero allocations.
    shard.pushPendingFree(c1);
    shard.pushPendingFree(c2);
    shard.allocator = allocator;
    shard.drainPendingFree();
    try std.testing.expectEqual(@as(?*Conn, null), shard.pending_free_head);
}
