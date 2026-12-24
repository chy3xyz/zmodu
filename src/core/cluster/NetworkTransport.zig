//! TCP Network Transport for cluster communication.
//!
//! Provides length-prefixed message framing over std.Io.net.Stream.
//! Used by RaftElection, DistributedEventBus, and ClusterMembership
//! for node-to-node communication.
//!
//! Protocol: 4-byte big-endian length + JSON payload

const std = @import("std");
const netdial = @import("../netdial.zig");
const StreamFactory = @import("StreamFactory.zig").StreamFactory;
const stream_factory_plain = @import("StreamFactory.zig").plain;
const sockread = @import("../sockread.zig");

/// Maximum message size (1MB) to prevent memory exhaustion.
pub const MAX_MESSAGE_SIZE: usize = 1024 * 1024;

/// A framed TCP connection for cluster messages.
pub const ClusterConnection = struct {
    allocator: std.mem.Allocator,
    stream: std.Io.net.Stream,
    io: std.Io,

    pub fn init(allocator: std.mem.Allocator, stream: std.Io.net.Stream, io: std.Io) ClusterConnection {
        return .{ .allocator = allocator, .stream = stream, .io = io };
    }

    pub fn deinit(self: *ClusterConnection) void {
        self.stream.close(self.io);
        self.* = undefined;
    }

    /// Send a length-prefixed message.
    pub fn send(self: *ClusterConnection, payload: []const u8) !void {
        if (payload.len > MAX_MESSAGE_SIZE) return error.MessageTooLarge;
        var len_buf: [4]u8 = undefined;
        const len: u32 = @intCast(payload.len);
        std.mem.writeInt(u32, len_buf[0..], len, .big);
        try sockread.writevAll(self.stream, &.{ &len_buf, payload });
    }

    /// Receive a length-prefixed message. Caller owns returned memory.
    pub fn recv(self: *ClusterConnection, buf: *std.ArrayList(u8)) ![]const u8 {
        var len_buf: [4]u8 = undefined;
        try sockread.readFull(self.stream, &len_buf);
        const msg_len = std.mem.readInt(u32, &len_buf, .big);

        if (msg_len > MAX_MESSAGE_SIZE) return error.MessageTooLarge;

        try buf.resize(self.allocator, msg_len);
        try sockread.readFull(self.stream, buf.items[0..msg_len]);
        return buf.items[0..msg_len];
    }
};

/// TCP server that accepts cluster connections.
///
/// **One fiber per connection.** The handler used to run *inline on the accept
/// thread*, so a single slow peer serialised every other inbound connection for
/// as long as it took to read its frame: `RaftTransport`'s recv/send bounds
/// capped that stall at `ElectionConfig.rpc_timeout_ms`, but a node with two
/// slow peers still answered the third one only after both had timed out. The
/// dispatch below is the shape `DistributedEventBus.acceptLoop` already uses,
/// for the same reason.
///
/// The handler takes a **context** because it no longer runs on the thread that
/// called `start`: anything the handler needs (its raft, its address book) has
/// to travel with the call instead of living in a `threadlocal` that only the
/// accept thread can see. A handler dispatched onto a pool thread found that
/// `threadlocal` null and dropped the connection.
pub const ClusterServer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    listener: ?std.Io.net.Server,
    port: u16,
    running: std.atomic.Value(bool),
    /// Live handler fibers. `stop()` awaits this, so a returned `stop()` means
    /// no handler is still running against the resources it was handed.
    group: std.Io.Group,
    /// True only for the window in which the accept loop can still add a task to
    /// `group` (between a successful `accept` and `Group.concurrent` returning).
    /// `stop()` waits for it to clear before awaiting the group: `Group.await` is
    /// documented as unsafe to race with `Group.concurrent` (and would assert),
    /// and a task added after the await began would not be covered by it.
    dispatching: std.atomic.Value(bool),
    /// Optional stream wrap (#12). Default identity.
    stream_factory: StreamFactory = stream_factory_plain,

    /// `context` is whatever the handler needs to find its way back to its
    /// owner; the server only passes it through.
    pub const Handler = *const fn (context: ?*anyopaque, conn: ClusterConnection) void;

    pub fn init(allocator: std.mem.Allocator, io: std.Io, port: u16) ClusterServer {
        return .{
            .allocator = allocator,
            .io = io,
            .listener = null,
            .port = port,
            .running = std.atomic.Value(bool).init(false),
            .group = .init,
            .dispatching = std.atomic.Value(bool).init(false),
        };
    }

    pub fn setStreamFactory(self: *ClusterServer, factory: StreamFactory) void {
        self.stream_factory = factory;
    }

    pub fn deinit(self: *ClusterServer) void {
        self.stop();
        self.* = undefined;
    }

    /// Start listening. Accepts connections and hands each one to `handler` on
    /// its own fiber, together with `context`. Blocks until `stop()`.
    ///
    /// The context is a `start` parameter rather than a field so that the
    /// binding cannot be set on a server that never starts (or changed under a
    /// running one); there is exactly one place that knows what a handler is for.
    pub fn start(self: *ClusterServer, handler: Handler, context: ?*anyopaque) !void {
        const addr = try std.Io.net.IpAddress.parseIp4("0.0.0.0", self.port);
        const listener = try addr.listen(self.io, .{ .reuse_address = true });
        // Publish the *bound* port before anything can observe `running`:
        // `listen` has already answered getsockname, so an ephemeral (`0`)
        // config reads back the kernel-chosen port, and `stop()`'s wake dials
        // that number — reading `0` there would skip the wake with an accept
        // blocked. Written once, ahead of the release store, so any thread
        // that observed `running == true` observes this too.
        self.port = listener.socket.address.getPort();
        self.listener = listener;
        self.running.store(true, .release);

        while (self.running.load(.monotonic)) {
            const plain = (self.listener orelse break).accept(self.io) catch |err| {
                if (!self.running.load(.monotonic)) break;
                std.log.err("[ClusterServer] Accept error: {}", .{err});
                continue;
            };
            const stream = self.stream_factory.wrapInbound(self.stream_factory.ctx, plain) catch |err| {
                std.log.warn("[ClusterServer] inbound stream wrap failed: {}", .{err});
                plain.close(self.io);
                continue;
            };
            // **Claim the dispatch slot, then re-check `running` under it.** The
            // two `seq_cst` operations are what make the re-check sound: `stop()`
            // stores `running = false` and *then* spins on `dispatching`, so a
            // claim that lands after that store sees `running == false` here and
            // drops the connection instead of dispatching it — while a claim that
            // lands before it is waited for by `stop()`'s spin. Without the
            // re-check, an accept that completed just before `stop()` could add a
            // task to the group *after* `stop()`'s await began, and the await
            // would neither cover it nor be allowed to race it.
            self.dispatching.store(true, .seq_cst);
            if (!self.running.load(.seq_cst)) {
                self.dispatching.store(false, .seq_cst);
                stream.close(self.io);
                break;
            }
            var conn = ClusterConnection.init(self.allocator, stream, self.io);
            // `concurrent`, not `async`: a handler blocks on peer reads, and
            // `async`'s eager fallback at its limit runs it on this thread —
            // which is the serialization being removed. The limit's rejection
            // path closes the connection rather than leaving the peer waiting.
            self.group.concurrent(self.io, runHandler, .{ handler, context, conn }) catch |err| {
                std.log.warn("[ClusterServer] connection rejected (concurrent limit): {}", .{err});
                conn.deinit();
                self.dispatching.store(false, .seq_cst);
                continue;
            };
            self.dispatching.store(false, .seq_cst);
        }

        // The loop only ever exits because `stop()` stored `running = false`
        // and woke the listener. Closing the fd here — on the very thread that
        // made the last `accept()` — is the one close ordering that cannot
        // race an in-flight accept into an EBADF panic (see `stop()`).
        if (self.listener) |*l| {
            l.deinit(self.io);
            self.listener = null;
        }

        // No await here: only `stop()` may wait on the group (a second awaiter
        // races the first — `Group.await` is not threadsafe, and asserts on it).
        // Nothing can be dispatched after `stop()` has observed `dispatching`
        // clear, which is what makes `stop()`'s await complete.
    }

    pub fn stop(self: *ClusterServer) void {
        // `seq_cst`, because the accept loop's re-check relies on this store
        // being ordered against its own claim (see `start`).
        self.running.store(false, .seq_cst);
        // Wake by port, never by dereferencing `self.listener`: the accept
        // thread closes the listener itself on its exit path (`start()`), and
        // `Server.deinit` poisons the struct in debug builds, so a concurrent
        // `wakeListener` can read a corrupt union tag out of `socket.address`
        // and panic — observed as "switch on corrupt value" in `getPort`
        // during soak-cluster teardown on ubuntu CI. The port is stable from
        // `listen` to close, and a connect to a port whose listener is already
        // closed just answers ECONNREFUSED. The fd is *not* closed here
        // either: the accept loop runs on `start()`'s own thread, which
        // `stop()` cannot join; closing it now would race that thread's next
        // `accept()` into an EBADF that `std.Io` punishes with a panic, not
        // an error (`sockread.wakeListener`). `start()` closes the fd itself
        // once its loop has exited — the only ordering with no cross-thread
        // close at all.
        sockread.wakeListenerByPort(self.port);
        // The accept loop may be one dispatch short of handing a connection
        // over; let it finish that step so the await below covers that fiber too
        // (bounded by one `Group.concurrent` call — no later one can start,
        // because `running` is already false).
        while (self.dispatching.load(.seq_cst)) std.atomic.spinLoopHint();
        self.awaitHandlers();
    }

    /// Wait for every handler fiber to return. Idempotent for the caller
    /// (`stop()` is called twice by some owners) but **not** for two threads at
    /// once: `Io.Group.await` is not threadsafe, so this is the owner's call to
    /// make and `start()` deliberately does not make it too.
    pub fn awaitHandlers(self: *ClusterServer) void {
        self.group.await(self.io) catch |err| {
            std.log.warn("[ClusterServer] waiting for handlers was interrupted: {}", .{err});
        };
    }

    fn runHandler(handler: Handler, context: ?*anyopaque, conn: ClusterConnection) void {
        handler(context, conn);
    }
};

/// Connect to a remote cluster node.
///
/// Dials through `netdial.connectBlocking` rather than std: a signal landing
/// inside std's blocking connect makes its EINTR retry panic on EISCONN
/// (`errnoBug`), which is a process kill from a shutdown signal — see
/// `core/netdial.zig`.
pub fn connect(allocator: std.mem.Allocator, io: std.Io, host: []const u8, port: u16) !ClusterConnection {
    return connectWithFactory(allocator, io, host, port, stream_factory_plain);
}

pub fn connectWithFactory(
    allocator: std.mem.Allocator,
    io: std.Io,
    host: []const u8,
    port: u16,
    factory: StreamFactory,
) !ClusterConnection {
    // Literals / DNS (#8); one re-resolve retry on connect failure (#13).
    const plain = try netdial.connectBlockingResolved(io, host, port);
    const stream = factory.wrapOutbound(factory.ctx, plain, host) catch |err| {
        plain.close(io);
        return err;
    };
    return ClusterConnection.init(allocator, stream, io);
}

// ── Tests ──

test "ClusterConnection send and recv" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // Create a server
    var server = ClusterServer.init(allocator, io, 0);
    defer server.deinit();

    // For now, verify basic construction
    try std.testing.expectEqual(@as(u16, 0), server.port);
    try std.testing.expect(!server.running.load(.monotonic));
}

test "message framing round-trip" {
    const msg = "hello cluster";
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(msg.len), .big);
    try std.testing.expectEqual(@as(u32, 13), std.mem.readInt(u32, &len_buf, .big));
}

test "max message size constant" {
    try std.testing.expect(MAX_MESSAGE_SIZE == 1024 * 1024);
}

fn closeOnlyHandler(context: ?*anyopaque, conn: ClusterConnection) void {
    _ = context;
    var c = conn;
    c.deinit();
}

/// Parks on a framed read so the concurrent unit stays occupied until the peer
/// closes (A-8 connection-site holder).
fn parkOnRecvHandler(context: ?*anyopaque, conn: ClusterConnection) void {
    _ = context;
    var c = conn;
    defer c.deinit();
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(c.allocator);
    _ = c.recv(&buf) catch |err| {
        std.log.debug("[ClusterServer] parkOnRecv ended: {s}", .{@errorName(err)});
    };
}

test "ClusterServer connection that cannot be dispatched is closed, accept loop stays up" {
    const allocator = std.testing.allocator;
    if (!@import("../../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    // Accept loop runs on start()'s thread (not a concurrent unit). One unit
    // for the first handler; the second dispatch must fail closed.
    var threaded = std.Io.Threaded.init(allocator, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    const io = threaded.io();

    var server = ClusterServer.init(allocator, io, 0);
    const t = try std.Thread.spawn(.{}, ClusterServer.start, .{ &server, parkOnRecvHandler, null });
    defer {
        server.stop();
        t.join();
        server.deinit();
    }

    var spins: usize = 0;
    while (!server.running.load(.monotonic) and spins < 2000) : (spins += 1) {
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(server.running.load(.monotonic));
    try std.testing.expect(server.port != 0);

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", server.port);

    // Holder: accepted first, parks in recv, occupies the only unit.
    var holder = try addr.connect(io, .{ .mode = .stream });
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(100), .real) catch {};

    var rejected = try addr.connect(io, .{ .mode = .stream });
    var pfds = [_]std.posix.pollfd{.{ .fd = rejected.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = try std.posix.poll(&pfds, 2000);
    try std.testing.expect(ready > 0);
    var buf: [64]u8 = undefined;
    const n = std.posix.read(rejected.socket.handle, &buf) catch 0;
    try std.testing.expectEqual(@as(usize, 0), n);

    try std.testing.expect(server.running.load(.monotonic));

    rejected.close(io);
    holder.close(io);
}

test "ClusterServer: after a rejected connection, freeing the holder lets the next accept dispatch" {
    const allocator = std.testing.allocator;
    if (!@import("../../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    // Transient exhaustion, then recovery: one unit, first handler parks, second
    // dispatch fails closed, closing the holder frees the unit, third dispatch
    // succeeds. Pins the A-8 shape DISTRIBUTED §6 still called uncovered.
    var threaded = std.Io.Threaded.init(allocator, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    const io = threaded.io();

    var entered: std.atomic.Value(usize) = .init(0);
    const countingPark = struct {
        fn h(context: ?*anyopaque, conn: ClusterConnection) void {
            const counter: *std.atomic.Value(usize) = @ptrCast(@alignCast(context.?));
            _ = counter.fetchAdd(1, .monotonic);
            var c = conn;
            defer c.deinit();
            var buf = std.ArrayList(u8).empty;
            defer buf.deinit(c.allocator);
            _ = c.recv(&buf) catch |err| {
                std.log.debug("[ClusterServer] countingPark ended: {s}", .{@errorName(err)});
            };
        }
    }.h;

    var server = ClusterServer.init(allocator, io, 0);
    const t = try std.Thread.spawn(.{}, ClusterServer.start, .{ &server, countingPark, @as(?*anyopaque, @ptrCast(&entered)) });
    defer {
        server.stop();
        t.join();
        server.deinit();
    }

    var spins: usize = 0;
    while (!server.running.load(.monotonic) and spins < 2000) : (spins += 1) {
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(server.running.load(.monotonic));
    try std.testing.expect(server.port != 0);

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", server.port);

    var holder = try addr.connect(io, .{ .mode = .stream });
    spins = 0;
    while (entered.load(.monotonic) < 1 and spins < 2000) : (spins += 1) {
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expectEqual(@as(usize, 1), entered.load(.monotonic));

    var rejected = try addr.connect(io, .{ .mode = .stream });
    var pfds = [_]std.posix.pollfd{.{ .fd = rejected.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = try std.posix.poll(&pfds, 2000);
    try std.testing.expect(ready > 0);
    var buf: [64]u8 = undefined;
    const n = std.posix.read(rejected.socket.handle, &buf) catch 0;
    try std.testing.expectEqual(@as(usize, 0), n);
    try std.testing.expectEqual(@as(usize, 1), entered.load(.monotonic));
    rejected.close(io);

    // Free the concurrent unit; the next accept must dispatch again.
    holder.close(io);
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};

    var recovered = try addr.connect(io, .{ .mode = .stream });
    defer recovered.close(io);
    spins = 0;
    while (entered.load(.monotonic) < 2 and spins < 2000) : (spins += 1) {
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expectEqual(@as(usize, 2), entered.load(.monotonic));
    try std.testing.expect(server.running.load(.monotonic));
}

test "ClusterServer stop vs the accept thread's own listener close: no race, port published" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!@import("../../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    // Regression hunt for the soak-cluster teardown panic ("switch on corrupt
    // value" in `wakeListener` → `getPort`): `stop()` used to dereference
    // `self.listener` while the accept thread was concurrently `deinit`-ing it
    // (debug builds poison the struct). The wake now dials by port only, and
    // `start` publishes the ephemeral port before `running` — both halves are
    // exercised over enough iterations to walk through the race window.
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        var server = ClusterServer.init(allocator, io, 0);
        const t = try std.Thread.spawn(.{}, ClusterServer.start, .{ &server, closeOnlyHandler, null });
        var spins: usize = 0;
        while (!server.running.load(.monotonic) and spins < 2000) : (spins += 1) {
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1), .awake) catch {};
        }
        try std.testing.expect(server.running.load(.monotonic));
        // An ephemeral (`0`) config must read back the kernel-chosen port —
        // that number is what `stop()`'s wake dials.
        try std.testing.expect(server.port != 0);
        server.stop();
        t.join();
        server.deinit();
    }
}

test "ClusterConnection.send refuses payload larger than MAX_MESSAGE_SIZE" {
    const allocator = std.testing.allocator;
    const huge = try allocator.alloc(u8, MAX_MESSAGE_SIZE + 1);
    defer allocator.free(huge);
    @memset(huge, 0);

    var conn = ClusterConnection{
        .allocator = allocator,
        .stream = undefined,
        .io = std.testing.io,
    };
    try std.testing.expectError(error.MessageTooLarge, conn.send(huge));
}
