//! Redis client for zigzero
//!
//! Provides Redis operations aligned with go-zero's redis functionality.
//!
//! STRUCTURE:
//!   §1  RESP framing —— ReplyReader, readWholeReply, writeCmd
//!   §2  Config & connection —— RedisConfig, Redis lifecycle, pooled stream borrow/release
//!   §3  Command surface —— get/set/del/incr/expire, list and hash ops, pub-sub, lock/unlock
//!   §4  Cluster & locks —— crc16/keySlot, ClusterNode, RedisCluster, Lock
//!   §5  Tests —— unit tests plus RESP framing regression tests
//!
//! Every section carries a matching `// ==== §N ... ====` anchor — `grep "§3"` jumps there.

const std = @import("std");
const builtin = @import("builtin");
const errors = @import("../sqlx/errors.zig");
const netdial = @import("../core/netdial.zig");
const sockread = @import("../core/sockread.zig");
const Time = @import("../core/Time.zig");

// ==== §1  RESP framing ====

/// Write command bytes to the Redis stream.
/// Must flush: `Writer.writeAll` only fills the buffer; without flush the
/// RESP command never reaches Redis and the subsequent read hangs forever.
///
/// The old code did a single `readSome` per command, which is wrong on two
/// counts: a reply larger than the buffer was truncated (and the remainder
/// stayed in the socket, desynchronising every later command), and a reply
/// split across TCP segments was parsed half-formed. This reader frames by
/// RESP instead: `+`/`-`/`:` run to CRLF, `$`/`*` read the declared byte count.
///
/// `timeout_ms` is a real read deadline (poll before each blocking read) —
/// `RedisConfig.read_timeout_ms` used to be declared and never read.
const ReplyReader = struct {
    stream: std.Io.net.Stream,
    io: std.Io,
    allocator: std.mem.Allocator,
    timeout_ms: u32,
    buf: [4096]u8 = undefined,
    pos: usize = 0,
    len: usize = 0,

    fn deadlineExpired(self: *ReplyReader) !void {
        if (self.timeout_ms == 0) return;
        var fds = [1]std.posix.pollfd{.{
            .fd = self.stream.socket.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&fds, @intCast(self.timeout_ms)) catch return error.RedisTimeout;
        if (ready == 0) return error.RedisTimeout;
    }

    fn fillBuf(self: *ReplyReader) !void {
        try self.deadlineExpired();
        const n = sockread.readSome(self.stream, &self.buf) catch return error.RedisError;
        if (n == 0) return error.RedisError;
        self.pos = 0;
        self.len = n;
    }

    fn readByte(self: *ReplyReader) !u8 {
        if (self.pos == self.len) try self.fillBuf();
        const b = self.buf[self.pos];
        self.pos += 1;
        return b;
    }

    /// Append one CRLF-terminated line, CRLF included, so `out` holds the exact
    /// wire bytes the pre-framing code used to hand to the parsers.
    fn readLine(self: *ReplyReader, out: *std.ArrayList(u8), max_total_bytes: u64) !void {
        while (true) {
            if (self.pos == self.len) try self.fillBuf();
            const avail = self.buf[self.pos..self.len];
            if (std.mem.indexOfScalar(u8, avail, '\r')) |cr_off| {
                const take = cr_off + 1; // include '\r'
                if (@as(u64, take) > max_total_bytes or @as(u64, out.items.len) > max_total_bytes - @as(u64, take)) {
                    return error.RedisError;
                }
                try out.appendSlice(self.allocator, avail[0..take]);
                self.pos += take;
                if (@as(u64, out.items.len) >= max_total_bytes) return error.RedisError;
                const nl = try self.readByte();
                if (nl != '\n') return error.RedisError;
                try out.append(self.allocator, nl);
                return;
            }
            // No '\r' yet in the current buffered chunk: append all of it and refill.
            if (@as(u64, avail.len) > max_total_bytes or @as(u64, out.items.len) > max_total_bytes - @as(u64, avail.len)) {
                return error.RedisError;
            }
            try out.appendSlice(self.allocator, avail);
            self.pos = self.len;
        }
    }

    fn readExact(self: *ReplyReader, out: *std.ArrayList(u8), count: usize, max_total_bytes: u64) !void {
        if (@as(u64, count) > max_total_bytes or @as(u64, out.items.len) > max_total_bytes - @as(u64, count)) {
            return error.RedisError;
        }
        var remaining = count;
        // 1. Drain whatever is already buffered.
        if (self.pos < self.len and remaining > 0) {
            const avail = self.len - self.pos;
            const take = @min(avail, remaining);
            try out.appendSlice(self.allocator, self.buf[self.pos .. self.pos + take]);
            self.pos += take;
            remaining -= take;
        }
        if (remaining == 0) return;

        // 2. For large payloads (>= buf.len), read directly into `out` to avoid an extra copy.
        try out.ensureUnusedCapacity(self.allocator, remaining);
        while (remaining >= self.buf.len) {
            try self.deadlineExpired();
            const dst = out.allocatedSlice()[out.items.len .. out.items.len + remaining];
            const n = sockread.readSome(self.stream, dst) catch return error.RedisError;
            if (n == 0) return error.RedisError;
            out.items.len += n;
            remaining -= n;
        }

        // 3. Tail (< buf.len): refill `self.buf` so trailing `\r\n` or pipelined replies come along for free.
        while (remaining > 0) {
            if (self.pos == self.len) try self.fillBuf();
            const take = @min(self.len - self.pos, remaining);
            try out.appendSlice(self.allocator, self.buf[self.pos .. self.pos + take]);
            self.pos += take;
            remaining -= take;
        }
    }

    /// Consume the CRLF that terminates a bulk body. It has to come off the
    /// socket, not be synthesised: a phantom CRLF left in the stream shifts the
    /// next reply by two bytes and every later command misparses.
    fn readCrlf(self: *ReplyReader, out: *std.ArrayList(u8), max_total_bytes: u64) !void {
        const start = out.items.len;
        try self.readExact(out, 2, max_total_bytes);
        if (!std.mem.eql(u8, out.items[start..], "\r\n")) return error.RedisError;
    }

    /// Read a `$`/`*` length line: the digits are returned, the whole line
    /// (CRLF included) is appended to `out`.
    fn readCount(self: *ReplyReader, out: *std.ArrayList(u8), max_total_bytes: u64) !i64 {
        var line = std.ArrayList(u8).empty;
        defer line.deinit(self.allocator);
        try self.readLine(&line, max_count_line_bytes);
        if (@as(u64, line.items.len) > max_total_bytes or @as(u64, out.items.len) > max_total_bytes - @as(u64, line.items.len)) {
            return error.RedisError;
        }
        try out.appendSlice(self.allocator, line.items);
        return std.fmt.parseInt(i64, std.mem.trimEnd(u8, line.items, "\r\n"), 10) catch error.RedisError;
    }
};

/// How deep a RESP reply may nest. A `*1\r\n` array costs four bytes per level
/// and this decoder recurses once per level, so an unbounded peer could flatten
/// the stack with a short stream — the reason a limit exists at all. 32 is far
/// past anything a real command answers with (the deepest shapes are ~3).
const max_reply_depth: u32 = 32;

/// Cumulative cap for one complete RESP reply (simple line, bulk string, or
/// nested array), in bytes. Enforced across every line, bulk body, and array
/// element so a `*N\r\n` fan-out or unterminated line cannot bypass the limit.
const max_reply_bytes: u64 = 64 * 1024 * 1024;

/// Maximum elements accepted in a single RESP `*` array.
const max_reply_elements: i64 = 1_000_000;

/// Maximum byte length of a `$`/`*` count header line (`-1\r\n` .. `i64\r\n`).
const max_count_line_bytes: u64 = 64;

/// Frame one complete RESP reply into `out`, keeping the wire shape
/// (`+OK\r\n`, `:12\r\n`, `$5\r\nhello\r\n`, `*-1\r\n`) so a command's
/// existing parsing keeps working on a now-complete buffer.
fn readWholeReply(reader: *ReplyReader, out: *std.ArrayList(u8)) !void {
    return readWholeReplyBounded(reader, out, max_reply_bytes);
}

fn readWholeReplyBounded(reader: *ReplyReader, out: *std.ArrayList(u8), max_total_bytes: u64) !void {
    return readWholeReplyAt(reader, out, 0, max_total_bytes);
}

fn readWholeReplyAt(reader: *ReplyReader, out: *std.ArrayList(u8), depth: u32, max_total_bytes: u64) !void {
    if (out.items.len >= max_total_bytes) return error.RedisError;
    const type_byte = try reader.readByte();
    try out.append(reader.allocator, type_byte);
    switch (type_byte) {
        // Simple string / error / integer: one line.
        '+', '-', ':' => try reader.readLine(out, max_total_bytes),
        '$' => {
            const len = try reader.readCount(out, max_total_bytes);
            if (len < -1) return error.RedisError;
            if (len >= 0) {
                const body_len: u64 = @intCast(len);
                if (body_len > max_total_bytes or @as(u64, out.items.len) > max_total_bytes - body_len) {
                    return error.RedisError;
                }
                try reader.readExact(out, @intCast(body_len), max_total_bytes);
                try reader.readCrlf(out, max_total_bytes);
            }
        },
        '*' => {
            const count = try reader.readCount(out, max_total_bytes);
            if (count < -1 or count > max_reply_elements) return error.RedisError;
            if (depth >= max_reply_depth) return error.RedisError;
            var i: i64 = 0;
            while (i < count) : (i += 1) try readWholeReplyAt(reader, out, depth + 1, max_total_bytes);
        },
        else => return error.RedisError,
    }
}

fn writeCmd(stream: *const std.Io.net.Stream, io: std.Io, cmd: []const u8) errors.Result {
    var wbuf: [8192]u8 = undefined;
    var wstream = stream.writer(io, &wbuf);
    wstream.interface.writeAll(cmd) catch return error.RedisError;
    wstream.interface.flush() catch return error.RedisError;
}

/// Parse a framed RESP bulk string (`$-1\r\n` → `null`, `$0\r\n\r\n` → `""`,
/// `$N\r\n<N bytes>\r\n` → owned copy). Rejects non-bulk replies (e.g. `-ERR`).
fn parseBulkString(allocator: std.mem.Allocator, response: []const u8) errors.ResultT(?[]const u8) {
    if (response.len < 4 or response[0] != '$') return error.RedisError;
    const end_idx = std.mem.indexOfPos(u8, response, 1, "\r\n") orelse return error.RedisError;
    const len = std.fmt.parseInt(i64, response[1..end_idx], 10) catch return error.RedisError;
    if (len == -1) return null;
    if (len < 0) return error.RedisError;
    const n: usize = std.math.cast(usize, len) orelse return error.RedisError;
    const value_start = end_idx + 2;
    if (value_start > response.len or n > response.len - value_start) return error.RedisError;
    return allocator.dupe(u8, response[value_start .. value_start + n]) catch return error.RedisError;
}

// ==== §2  Config & connection ====

/// Redis configuration
pub const RedisConfig = struct {
    /// Literal IPv4 (or IPv6) address: `connect` resolves it with
    /// `IpAddress.parseIp4`, which does no DNS. The default used to be
    /// `"localhost"`, which that parser rejects with `error.InvalidCharacter` —
    /// so the default config could never connect, and the three live tests
    /// (which only checked that `REDIS_URL` was *set*, then connected with these
    /// defaults) failed with `error.RedisError` against a perfectly healthy
    /// server. `fromUrl` is what turns a `REDIS_URL` into this.
    host: []const u8 = "127.0.0.1",
    port: u16 = 6379,
    /// ACL username (Redis 6+). With `password`, `connect` sends `AUTH user pass`.
    /// Slices may alias the `fromUrl` input — keep that URL alive for the config lifetime.
    username: ?[]const u8 = null,
    /// `requirepass` / ACL password. `connect` and every new pooled dial send `AUTH`.
    password: ?[]const u8 = null,
    /// Logical DB index. Non-zero → `SELECT` after AUTH on every new connection.
    db: u32 = 0,
    pool_size: u32 = 100,
    /// Optional bounded wait (ms) when all pooled connections are busy.
    /// `0` fails fast with `error.RedisError` (pre-existing behavior).
    pool_wait_timeout_ms: u32 = 0,
    read_timeout_ms: u32 = 3000,
    write_timeout_ms: u32 = 3000,
    /// Bound on the TCP dial itself; `0` keeps the kernel's default (the
    /// pre-existing behaviour). A wedged peer whose SYNs go unanswered
    /// otherwise costs that default — measured >25 s on macOS for a
    /// black-holed link-local address.
    connect_timeout_ms: u32 = 0,
    /// Set by `rediss://` URLs. `connect` returns `RedisTlsNotSupported` —
    /// there is no client TLS yet; fail-closed beats silent plaintext.
    use_tls: bool = false,

    /// Config from a URL-shaped address (`redis://user:pass@127.0.0.1:6379/2`).
    /// Parses host/port, optional `user:password@` (or `:password@`), and `/db` path.
    /// `rediss://` sets `use_tls` (connect refuses until TLS exists).
    /// Credential and host slices alias `url` — caller owns the string lifetime.
    pub fn fromUrl(url: []const u8) RedisConfig {
        var cfg = RedisConfig{};
        if (std.mem.startsWith(u8, url, "rediss://")) cfg.use_tls = true;

        var rest = url;
        if (std.mem.indexOf(u8, rest, "://")) |i| rest = rest[i + 3 ..];

        var userinfo: ?[]const u8 = null;
        if (std.mem.lastIndexOfScalar(u8, rest, '@')) |i| {
            userinfo = rest[0..i];
            rest = rest[i + 1 ..];
        }

        var path: ?[]const u8 = null;
        if (std.mem.indexOfAny(u8, rest, "/?#")) |i| {
            path = rest[i..];
            rest = rest[0..i];
        }

        if (std.mem.lastIndexOfScalar(u8, rest, ':')) |i| {
            // Inside brackets is an IPv6 literal, not a port.
            if (std.mem.indexOfScalar(u8, rest, '[') == null) {
                cfg.port = std.fmt.parseInt(u16, rest[i + 1 ..], 10) catch cfg.port;
                rest = rest[0..i];
            }
        }
        if (rest.len > 0) cfg.host = rest;

        if (userinfo) |ui| {
            if (std.mem.indexOfScalar(u8, ui, ':')) |colon| {
                const user = ui[0..colon];
                const pass = ui[colon + 1 ..];
                if (user.len > 0) cfg.username = user;
                if (pass.len > 0) cfg.password = pass;
            } else if (ui.len > 0) {
                // `redis://password@host` — treat whole userinfo as password.
                cfg.password = ui;
            }
        }

        if (path) |p| {
            if (p.len >= 2 and p[0] == '/') {
                var end: usize = 1;
                while (end < p.len and p[end] >= '0' and p[end] <= '9') : (end += 1) {}
                if (end > 1) {
                    cfg.db = std.fmt.parseInt(u32, p[1..end], 10) catch 0;
                }
            }
        }
        return cfg;
    }
};

/// Redis client for zigzero
pub const Redis = struct {
    /// Serialises commands when there is no pool (`pool_size <= 1`).
    stream_mu: std.Io.Mutex = .init,
    allocator: std.mem.Allocator,
    config: RedisConfig,
    stream: ?std.Io.net.Stream = null,
    io: std.Io,
    /// Optional connection pool (enabled when pool_size > 1).
    pool: ?ConnPool = null,
    pool_mu: std.Io.Mutex = .init,

    const ConnPool = struct {
        streams: []?std.Io.net.Stream,
        in_use: []bool,

        fn init(allocator: std.mem.Allocator, size: u32) !ConnPool {
            const n = @max(size, 1);
            const streams = try allocator.alloc(?std.Io.net.Stream, n);
            errdefer allocator.free(streams);
            @memset(streams, null);
            const in_use = try allocator.alloc(bool, n);
            @memset(in_use, false);
            return .{ .streams = streams, .in_use = in_use };
        }

        fn deinit(self: *ConnPool, allocator: std.mem.Allocator, io: std.Io) void {
            for (self.streams) |maybe| {
                if (maybe) |s| s.close(io);
            }
            allocator.free(self.streams);
            allocator.free(self.in_use);
        }
    };

    /// Create a new Redis client
    pub fn new(allocator: std.mem.Allocator, io: std.Io, cfg: RedisConfig) !Redis {
        var client = Redis{
            .allocator = allocator,
            .config = cfg,
            .stream = null,
            .io = io,
        };
        if (cfg.pool_size > 1) {
            client.pool = try ConnPool.init(allocator, cfg.pool_size);
        }
        return client;
    }

    /// Deinitialize Redis client
    pub fn deinit(self: *Redis) void {
        if (self.pool) |*p| {
            p.deinit(self.allocator, self.io);
            self.pool = null;
        }
        if (self.stream) |s| {
            s.close(self.io);
            self.stream = null;
        }
        self.* = undefined;
    }

    /// Connect to Redis server (opens primary stream; pool fills on demand).
    /// Runs `AUTH` / `SELECT` when configured (#25) before returning success.
    pub fn connect(self: *Redis) !void {
        if (self.config.use_tls) return error.RedisTlsNotSupported;
        const address = std.Io.net.IpAddress.parseIp4(self.config.host, self.config.port) catch return error.RedisError;
        // netdial, not std: a signal inside std's blocking connect panics on
        // the EINTR retry's EISCONN (`errnoBug`) — core/netdial.zig.
        const s = netdial.connectTimeout(self.io, address, self.config.connect_timeout_ms) catch return error.RedisError;
        errdefer s.close(self.io);
        // `write_timeout_ms` used to be declared and never applied: a stalled
        // Redis made writes block forever (and held `stream_mu` while doing it).
        sockread.setSendTimeout(s, self.config.write_timeout_ms);
        try self.handshakeStream(s);
        self.stream = s;
    }

    /// AUTH / SELECT on a freshly dialed stream. Shared by `connect` and pool fills.
    fn handshakeStream(self: *Redis, stream: std.Io.net.Stream) errors.Result {
        if (self.config.password) |password| {
            const cmd = if (self.config.username) |user|
                self.allocator.print(
                    "*3\r\n$4\r\nAUTH\r\n${d}\r\n{s}\r\n${d}\r\n{s}\r\n",
                    .{ user.len, user, password.len, password },
                ) catch return error.RedisError
            else
                self.allocator.print(
                    "*2\r\n$4\r\nAUTH\r\n${d}\r\n{s}\r\n",
                    .{ password.len, password },
                ) catch return error.RedisError;
            defer self.allocator.free(cmd);
            try self.expectSimpleOk(stream, cmd, error.RedisAuthFailed);
        }
        if (self.config.db != 0) {
            const db_digits = std.fmt.count("{d}", .{self.config.db});
            const cmd = self.allocator.print(
                "*2\r\n$6\r\nSELECT\r\n${d}\r\n{d}\r\n",
                .{ db_digits, self.config.db },
            ) catch return error.RedisError;
            defer self.allocator.free(cmd);
            try self.expectSimpleOk(stream, cmd, error.RedisSelectFailed);
        }
    }

    fn expectSimpleOk(self: *Redis, stream: std.Io.net.Stream, cmd: []const u8, fail: errors.Error) errors.Result {
        writeCmd(&stream, self.io, cmd) catch return fail;
        var response_list = std.ArrayList(u8).empty;
        defer response_list.deinit(self.allocator);
        var reply_reader = ReplyReader{
            .stream = stream,
            .io = self.io,
            .allocator = self.allocator,
            .timeout_ms = self.config.read_timeout_ms,
        };
        readWholeReply(&reply_reader, &response_list) catch return fail;
        const response = response_list.items;
        if (response.len >= 5 and std.mem.eql(u8, response[0..5], "+OK\r\n")) return;
        return fail;
    }

    /// Borrowed connection handle. Named on purpose: an inline struct type
    /// would not be assignable between `acquireStream` / `releaseStream` /
    /// `evictStream` even with identical fields.
    pub const Borrowed = struct { stream: std.Io.net.Stream, pool_idx: ?usize };

    /// Borrow a pooled connection (or the primary stream when pool_size <= 1).
    ///
    /// The single-stream case takes `stream_mu` for the whole command: without
    /// it two request fibers interleave their writes and each reads the other's
    /// reply (the desync that produced 500s and then hung endpoints forever
    /// under concurrency with `pool_size = 1`).
    fn acquireStream(self: *Redis) errors.ResultT(Borrowed) {
        if (self.pool) |*p| {
            const wait_ms = self.config.pool_wait_timeout_ms;
            const deadline_ms: i64 = if (wait_ms > 0)
                Time.monotonicNowMilliseconds() +| @as(i64, wait_ms)
            else
                0;

            while (true) {
                var dial_slot: ?usize = null;
                {
                    self.pool_mu.lock(self.io) catch return error.RedisError;
                    defer self.pool_mu.unlock(self.io);

                    // Pass 1: reuse an already-open idle connection before dialing a new one.
                    for (p.streams, 0..) |slot, i| {
                        if (!p.in_use[i] and slot != null) {
                            p.in_use[i] = true;
                            return .{ .stream = slot.?, .pool_idx = i };
                        }
                    }

                    // Pass 2: reserve an empty slot and dial OUTSIDE `pool_mu` so a slow
                    // connect/AUTH/SELECT never stalls other pooled commands.
                    for (p.streams, 0..) |slot, i| {
                        if (!p.in_use[i] and slot == null) {
                            p.in_use[i] = true;
                            dial_slot = i;
                            break;
                        }
                    }
                }

                if (dial_slot) |idx| {
                    errdefer {
                        self.pool_mu.lockUncancelable(self.io);
                        p.in_use[idx] = false;
                        self.pool_mu.unlock(self.io);
                    }
                    if (self.config.use_tls) return error.RedisTlsNotSupported;
                    const address = std.Io.net.IpAddress.parseIp4(self.config.host, self.config.port) catch return error.RedisError;
                    const s = netdial.connectTimeout(self.io, address, self.config.connect_timeout_ms) catch return error.RedisError;
                    sockread.setSendTimeout(s, self.config.write_timeout_ms);
                    self.handshakeStream(s) catch |err| {
                        s.close(self.io);
                        return err;
                    };
                    self.pool_mu.lockUncancelable(self.io);
                    p.streams[idx] = s;
                    self.pool_mu.unlock(self.io);
                    return .{ .stream = s, .pool_idx = idx };
                }

                if (wait_ms == 0 or Time.monotonicNowMilliseconds() >= deadline_ms) {
                    return error.RedisError; // pool exhausted
                }
                std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(1), .awake) catch return error.RedisError;
            }
        }
        self.stream_mu.lock(self.io) catch return error.RedisError;
        const s = self.stream orelse {
            self.stream_mu.unlock(self.io);
            return error.RedisError;
        };
        return .{ .stream = s, .pool_idx = null };
    }

    /// Write a command, and treat a *write* failure like a read failure: the
    /// stream's framing can no longer be trusted (the command may have gone out
    /// whole, in part, or not at all), so it must never be handed to the next
    /// borrower. Before this, only the read path called `evictStream`, so a write
    /// failure put a desynchronised connection back in the pool — the next
    /// borrower could then read the *previous* client's reply (a `$` line parses
    /// as a bulk string), i.e. silently return someone else's data for `get` /
    /// `rPop` / `hGet`.
    fn writeCmdEvicting(self: *Redis, borrowed: Borrowed, cmd: []const u8) errors.Result {
        writeCmd(&borrowed.stream, self.io, cmd) catch {
            self.evictStream(borrowed);
            return error.RedisError;
        };
    }

    /// Hand a borrowed connection back to the pool.
    ///
    /// Uncancelable: `std.Io.Mutex.lock` fails only with `error.Canceled`, and
    /// the old `catch return` skipped the one statement that gives the slot back
    /// — `in_use[idx]` stayed `true` for good, so the pool permanently lost that
    /// slot and, after `pool_size` such releases, failed every command with
    /// `error.RedisError` while nothing was actually in flight. There is no error
    /// channel here (commands call this from a `defer`) and the critical section
    /// is one flag store, so waiting is the honest answer. Same rule as
    /// `pool.Pool.release`, `sqlx.ConnPool.release` and `im.BufferPool.release`.
    fn releaseStream(self: *Redis, pool_idx: ?usize) void {
        const idx = pool_idx orelse {
            self.stream_mu.unlock(self.io);
            return;
        };
        if (self.pool) |*p| {
            self.pool_mu.lockUncancelable(self.io);
            defer self.pool_mu.unlock(self.io);
            if (idx < p.in_use.len) p.in_use[idx] = false;
        }
    }

    /// Drop the stream we just failed on instead of returning it to the pool:
    /// a desynchronised connection must never be handed to the next borrower.
    ///
    /// Uncancelable, for the same reason as `releaseStream` — and the old
    /// `catch return` here was worse: it skipped the `close` as well as the slot
    /// bookkeeping, so the connection being evicted for desynchronisation stayed
    /// in the pool *and* its fd leaked.
    fn evictStream(self: *Redis, borrowed: Borrowed) void {
        if (self.pool) |*p| {
            const idx = borrowed.pool_idx orelse {
                borrowed.stream.close(self.io);
                return;
            };
            self.pool_mu.lockUncancelable(self.io);
            defer self.pool_mu.unlock(self.io);
            if (idx < p.streams.len) {
                if (p.streams[idx]) |s| s.close(self.io);
                p.streams[idx] = null;
                p.in_use[idx] = false;
            }
            return;
        }
        borrowed.stream.close(self.io);
        if (self.stream) |s| {
            if (s.socket.handle == borrowed.stream.socket.handle) self.stream = null;
        }
    }

    /// Disconnect from Redis server
    pub fn disconnect(self: *Redis) void {
        if (self.stream) |s| {
            s.close(self.io);
            self.stream = null;
        }
    }

    // ==== §3  Command surface ====

    /// Get a value by key
    pub fn get(self: *Redis, key: []const u8) errors.ResultT(?[]const u8) {
        const borrowed = try self.acquireStream();
        defer self.releaseStream(borrowed.pool_idx);
        const stream = borrowed.stream;
        {
            const cmd = self.allocator.print("*2\r\n$3\r\nGET\r\n${d}\r\n{s}\r\n", .{ key.len, key }) catch return error.RedisError;
            defer self.allocator.free(cmd);

            try self.writeCmdEvicting(borrowed, cmd);

            var response_list = std.ArrayList(u8).empty;
            defer response_list.deinit(self.allocator);
            var reply_reader = ReplyReader{ .stream = stream, .io = self.io, .allocator = self.allocator, .timeout_ms = self.config.read_timeout_ms };
            readWholeReply(&reply_reader, &response_list) catch {
                self.evictStream(borrowed);
                return error.RedisError;
            };
            const response = response_list.items;
            return parseBulkString(self.allocator, response);
        }
    }

    /// Set a value with expiration
    pub fn set(self: *Redis, key: []const u8, value: []const u8, ex_seconds: ?u32) errors.Result {
        const borrowed = try self.acquireStream();
        defer self.releaseStream(borrowed.pool_idx);
        const stream = borrowed.stream;
        const cmd = if (ex_seconds) |ex|
            self.allocator.print("*5\r\n$3\r\nSET\r\n${d}\r\n{s}\r\n${d}\r\n{s}\r\n$2\r\nEX\r\n${d}\r\n{d}\r\n", .{ key.len, key, value.len, value, std.fmt.count("{d}", .{ex}), ex }) catch return error.RedisError
        else
            self.allocator.print("*3\r\n$3\r\nSET\r\n${d}\r\n{s}\r\n${d}\r\n{s}\r\n", .{ key.len, key, value.len, value }) catch return error.RedisError;
        defer self.allocator.free(cmd);

        try self.writeCmdEvicting(borrowed, cmd);

        var response_list = std.ArrayList(u8).empty;
        defer response_list.deinit(self.allocator);
        var reply_reader = ReplyReader{ .stream = stream, .io = self.io, .allocator = self.allocator, .timeout_ms = self.config.read_timeout_ms };
        readWholeReply(&reply_reader, &response_list) catch {
            self.evictStream(borrowed);
            return error.RedisError;
        };
        const response = response_list.items;
        if (response.len >= 3 and response[0] == '+') return;
        return error.RedisError;
    }

    /// Set a value only if key doesn't exist
    pub fn setNX(self: *Redis, key: []const u8, value: []const u8) errors.ResultT(bool) {
        const borrowed = try self.acquireStream();
        defer self.releaseStream(borrowed.pool_idx);
        const stream = borrowed.stream;
        const cmd = self.allocator.print("*3\r\n$5\r\nSETNX\r\n${d}\r\n{s}\r\n${d}\r\n{s}\r\n", .{ key.len, key, value.len, value }) catch return error.RedisError;
        defer self.allocator.free(cmd);

        try self.writeCmdEvicting(borrowed, cmd);

        var response_list = std.ArrayList(u8).empty;
        defer response_list.deinit(self.allocator);
        var reply_reader = ReplyReader{ .stream = stream, .io = self.io, .allocator = self.allocator, .timeout_ms = self.config.read_timeout_ms };
        readWholeReply(&reply_reader, &response_list) catch {
            // Framing failed or the deadline passed: this connection's byte
            // stream can no longer be trusted, so it must not go back to the pool.
            self.evictStream(borrowed);
            return error.RedisError;
        };
        const response = response_list.items;

        if (response.len > 1 and response[0] == ':') {
            const val = std.fmt.parseInt(i32, std.mem.trimEnd(u8, response[1..], "\r\n"), 10) catch return error.RedisError;
            return val == 1;
        }
        return error.RedisError;
    }

    /// Delete keys
    pub fn del(self: *Redis, keys: []const []const u8) errors.ResultT(u32) {
        // Nothing to delete is a real "0 deleted", not a failure.
        if (keys.len == 0) return 0;
        const borrowed = try self.acquireStream();
        defer self.releaseStream(borrowed.pool_idx);
        const stream = borrowed.stream;
        var cmd_builder: std.ArrayList(u8) = std.ArrayList(u8).empty;
        defer cmd_builder.deinit(self.allocator);

        try cmd_builder.print(self.allocator, "*{d}\r\n$3\r\nDEL\r\n", .{keys.len + 1});
        for (keys) |key| {
            try cmd_builder.print(self.allocator, "${d}\r\n{s}\r\n", .{ key.len, key });
        }

        try self.writeCmdEvicting(borrowed, cmd_builder.items);

        var response_list = std.ArrayList(u8).empty;
        defer response_list.deinit(self.allocator);
        var reply_reader = ReplyReader{ .stream = stream, .io = self.io, .allocator = self.allocator, .timeout_ms = self.config.read_timeout_ms };
        readWholeReply(&reply_reader, &response_list) catch {
            // Framing failed or the deadline passed: this connection's byte
            // stream can no longer be trusted, so it must not go back to the pool.
            self.evictStream(borrowed);
            return error.RedisError;
        };
        const response = response_list.items;

        if (response.len > 1 and response[0] == ':') {
            const val = std.fmt.parseInt(u32, std.mem.trimEnd(u8, response[1..], "\r\n"), 10) catch return error.RedisError;
            return val;
        }
        return error.RedisError;
    }

    pub const KvPair = struct {
        key: []const u8,
        value: []const u8,
    };

    /// Free the slice returned by `mget`.
    pub fn freeMgetResults(allocator: std.mem.Allocator, items: []?[]const u8) void {
        for (items) |maybe| {
            if (maybe) |v| allocator.free(v);
        }
        allocator.free(items);
    }

    /// Batch-fetch multiple keys in a single round-trip (`MGET k1 k2 ...`).
    /// Caller owns the returned slice and each non-null value; release with `freeMgetResults`.
    pub fn mget(self: *Redis, keys: []const []const u8) errors.ResultT([]?[]const u8) {
        if (keys.len == 0) {
            return self.allocator.alloc(?[]const u8, 0) catch return error.RedisError;
        }
        const borrowed = try self.acquireStream();
        defer self.releaseStream(borrowed.pool_idx);
        const stream = borrowed.stream;

        var cmd_builder = std.ArrayList(u8).empty;
        defer cmd_builder.deinit(self.allocator);
        cmd_builder.print(self.allocator, "*{d}\r\n$4\r\nMGET\r\n", .{keys.len + 1}) catch return error.RedisError;
        for (keys) |key| {
            cmd_builder.print(self.allocator, "${d}\r\n{s}\r\n", .{ key.len, key }) catch return error.RedisError;
        }

        try self.writeCmdEvicting(borrowed, cmd_builder.items);

        var response_list = std.ArrayList(u8).empty;
        defer response_list.deinit(self.allocator);
        var reply_reader = ReplyReader{ .stream = stream, .io = self.io, .allocator = self.allocator, .timeout_ms = self.config.read_timeout_ms };
        readWholeReply(&reply_reader, &response_list) catch {
            self.evictStream(borrowed);
            return error.RedisError;
        };

        return parseBulkArray(self.allocator, response_list.items, keys.len);
    }

    /// Batch-write multiple key/value pairs in a single round-trip (`MSET k1 v1 k2 v2 ...`).
    pub fn mset(self: *Redis, pairs: []const KvPair) errors.Result {
        if (pairs.len == 0) return;
        const borrowed = try self.acquireStream();
        defer self.releaseStream(borrowed.pool_idx);
        const stream = borrowed.stream;

        const arg_count = std.math.mul(usize, pairs.len, 2) catch return error.RedisError;
        const total_args = std.math.add(usize, arg_count, 1) catch return error.RedisError;

        var cmd_builder = std.ArrayList(u8).empty;
        defer cmd_builder.deinit(self.allocator);
        cmd_builder.print(self.allocator, "*{d}\r\n$4\r\nMSET\r\n", .{total_args}) catch return error.RedisError;
        for (pairs) |pair| {
            cmd_builder.print(self.allocator, "${d}\r\n{s}\r\n${d}\r\n{s}\r\n", .{
                pair.key.len,
                pair.key,
                pair.value.len,
                pair.value,
            }) catch return error.RedisError;
        }

        try self.writeCmdEvicting(borrowed, cmd_builder.items);

        var response_list = std.ArrayList(u8).empty;
        defer response_list.deinit(self.allocator);
        var reply_reader = ReplyReader{ .stream = stream, .io = self.io, .allocator = self.allocator, .timeout_ms = self.config.read_timeout_ms };
        readWholeReply(&reply_reader, &response_list) catch {
            self.evictStream(borrowed);
            return error.RedisError;
        };
        const response = response_list.items;
        if (response.len >= 3 and response[0] == '+') return;
        return error.RedisError;
    }

    /// Free the raw RESP reply slices returned by `pipeline`.
    pub fn freePipelineResults(allocator: std.mem.Allocator, replies: [][]const u8) void {
        for (replies) |r| allocator.free(r);
        allocator.free(replies);
    }

    /// Execute `commands` (each command is a slice of RESP argument strings, e.g. `&.{ "GET", "k1" }`)
    /// in one batched write and read back all framed raw RESP replies via a single buffered reader.
    /// Caller owns the returned array and each reply slice; release with `freePipelineResults`.
    pub fn pipeline(self: *Redis, commands: []const []const []const u8) errors.ResultT([][]const u8) {
        if (commands.len == 0) {
            return self.allocator.alloc([]const u8, 0) catch return error.RedisError;
        }
        const borrowed = try self.acquireStream();
        defer self.releaseStream(borrowed.pool_idx);
        const stream = borrowed.stream;

        var cmd_builder = std.ArrayList(u8).empty;
        defer cmd_builder.deinit(self.allocator);
        for (commands) |argv| {
            if (argv.len == 0) return error.RedisError;
            cmd_builder.print(self.allocator, "*{d}\r\n", .{argv.len}) catch return error.RedisError;
            for (argv) |arg| {
                cmd_builder.print(self.allocator, "${d}\r\n{s}\r\n", .{ arg.len, arg }) catch return error.RedisError;
            }
        }

        // Allocate the reply table *before* the write. Once the batch is on the
        // wire the connection owes us `commands.len` replies; an allocation that
        // fails after that point returned without evicting, so the connection
        // went back to the pool mid-batch and the next borrower read this
        // batch's replies as its own. Failing here leaves nothing sent.
        const replies = self.allocator.alloc([]const u8, commands.len) catch return error.RedisError;
        var filled: usize = 0;
        errdefer {
            for (replies[0..filled]) |r| self.allocator.free(r);
            self.allocator.free(replies);
        }

        try self.writeCmdEvicting(borrowed, cmd_builder.items);

        var reply_reader = ReplyReader{
            .stream = stream,
            .io = self.io,
            .allocator = self.allocator,
            .timeout_ms = self.config.read_timeout_ms,
        };
        for (0..commands.len) |i| {
            var response_list = std.ArrayList(u8).empty;
            errdefer response_list.deinit(self.allocator);
            readWholeReply(&reply_reader, &response_list) catch {
                self.evictStream(borrowed);
                return error.RedisError;
            };
            replies[i] = response_list.toOwnedSlice(self.allocator) catch {
                self.evictStream(borrowed);
                return error.RedisError;
            };
            filled = i + 1;
        }
        return replies;
    }

    fn parseBulkArray(allocator: std.mem.Allocator, response: []const u8, expected_len: usize) errors.ResultT([]?[]const u8) {
        if (response.len < 4 or response[0] != '*') return error.RedisError;
        const head_end = std.mem.indexOfPos(u8, response, 1, "\r\n") orelse return error.RedisError;
        const count_i64 = std.fmt.parseInt(i64, response[1..head_end], 10) catch return error.RedisError;
        if (count_i64 < 0) return error.RedisError;
        const count = std.math.cast(usize, count_i64) orelse return error.RedisError;
        if (count != expected_len) return error.RedisError;

        const out = allocator.alloc(?[]const u8, count) catch return error.RedisError;
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |maybe| {
                if (maybe) |v| allocator.free(v);
            }
            allocator.free(out);
        }

        var pos = head_end + 2;
        for (0..count) |i| {
            if (pos >= response.len or response[pos] != '$') return error.RedisError;
            const len_end = std.mem.indexOfPos(u8, response, pos + 1, "\r\n") orelse return error.RedisError;
            const blen = std.fmt.parseInt(i64, response[pos + 1 .. len_end], 10) catch return error.RedisError;
            pos = len_end + 2;
            if (blen == -1) {
                out[i] = null;
                filled = i + 1;
                continue;
            }
            if (blen < 0) return error.RedisError;
            const n = std.math.cast(usize, blen) orelse return error.RedisError;
            if (n > response.len - pos or response.len - pos - n < 2) return error.RedisError;
            if (!std.mem.eql(u8, response[pos + n .. pos + n + 2], "\r\n")) return error.RedisError;
            out[i] = allocator.dupe(u8, response[pos .. pos + n]) catch return error.RedisError;
            filled = i + 1;
            pos += n + 2;
        }
        return out;
    }

    /// Check if key exists
    pub fn exists(self: *Redis, key: []const u8) errors.ResultT(bool) {
        const borrowed = try self.acquireStream();
        defer self.releaseStream(borrowed.pool_idx);
        const stream = borrowed.stream;
        const cmd = self.allocator.print("*2\r\n$6\r\nEXISTS\r\n${d}\r\n{s}\r\n", .{ key.len, key }) catch return error.RedisError;
        defer self.allocator.free(cmd);

        try self.writeCmdEvicting(borrowed, cmd);

        var response_list = std.ArrayList(u8).empty;
        defer response_list.deinit(self.allocator);
        var reply_reader = ReplyReader{ .stream = stream, .io = self.io, .allocator = self.allocator, .timeout_ms = self.config.read_timeout_ms };
        readWholeReply(&reply_reader, &response_list) catch {
            // Framing failed or the deadline passed: this connection's byte
            // stream can no longer be trusted, so it must not go back to the pool.
            self.evictStream(borrowed);
            return error.RedisError;
        };
        const response = response_list.items;

        if (response.len > 1 and response[0] == ':') {
            const val = std.fmt.parseInt(i32, std.mem.trimEnd(u8, response[1..], "\r\n"), 10) catch return error.RedisError;
            return val == 1;
        }
        return error.RedisError;
    }

    /// Increment a value
    pub fn incr(self: *Redis, key: []const u8) errors.ResultT(i64) {
        const borrowed = self.acquireStream() catch return error.RedisError;
        defer self.releaseStream(borrowed.pool_idx);
        const stream = borrowed.stream;
        const cmd = self.allocator.print("*2\r\n$4\r\nINCR\r\n${d}\r\n{s}\r\n", .{ key.len, key }) catch return error.RedisError;
        defer self.allocator.free(cmd);

        try self.writeCmdEvicting(borrowed, cmd);

        var response_list = std.ArrayList(u8).empty;
        defer response_list.deinit(self.allocator);
        var reply_reader = ReplyReader{ .stream = stream, .io = self.io, .allocator = self.allocator, .timeout_ms = self.config.read_timeout_ms };
        readWholeReply(&reply_reader, &response_list) catch {
            // Framing failed or the deadline passed: this connection's byte
            // stream can no longer be trusted, so it must not go back to the pool.
            self.evictStream(borrowed);
            return error.RedisError;
        };
        const response = response_list.items;

        if (response.len > 1 and response[0] == ':') {
            const val = std.fmt.parseInt(i64, std.mem.trimEnd(u8, response[1..], "\r\n"), 10) catch return error.RedisError;
            return val;
        }
        return error.RedisError;
    }

    /// Decrement a value
    pub fn decr(self: *Redis, key: []const u8) errors.ResultT(i64) {
        const borrowed = self.acquireStream() catch return error.RedisError;
        defer self.releaseStream(borrowed.pool_idx);
        const stream = borrowed.stream;
        const cmd = self.allocator.print("*2\r\n$4\r\nDECR\r\n${d}\r\n{s}\r\n", .{ key.len, key }) catch return error.RedisError;
        defer self.allocator.free(cmd);

        try self.writeCmdEvicting(borrowed, cmd);

        var response_list = std.ArrayList(u8).empty;
        defer response_list.deinit(self.allocator);
        var reply_reader = ReplyReader{ .stream = stream, .io = self.io, .allocator = self.allocator, .timeout_ms = self.config.read_timeout_ms };
        readWholeReply(&reply_reader, &response_list) catch {
            // Framing failed or the deadline passed: this connection's byte
            // stream can no longer be trusted, so it must not go back to the pool.
            self.evictStream(borrowed);
            return error.RedisError;
        };
        const response = response_list.items;

        if (response.len > 1 and response[0] == ':') {
            const val = std.fmt.parseInt(i64, std.mem.trimEnd(u8, response[1..], "\r\n"), 10) catch return error.RedisError;
            return val;
        }
        return error.RedisError;
    }

    /// Expire a key
    pub fn expire(self: *Redis, key: []const u8, seconds: u32) errors.Result {
        const borrowed = self.acquireStream() catch return error.RedisError;
        defer self.releaseStream(borrowed.pool_idx);
        const stream = borrowed.stream;
        const cmd = self.allocator.print("*3\r\n$6\r\nEXPIRE\r\n${d}\r\n{s}\r\n${d}\r\n{d}\r\n", .{ key.len, key, std.fmt.count("{d}", .{seconds}), seconds }) catch return error.RedisError;
        defer self.allocator.free(cmd);

        try self.writeCmdEvicting(borrowed, cmd);

        var response_list = std.ArrayList(u8).empty;
        defer response_list.deinit(self.allocator);
        var reply_reader = ReplyReader{ .stream = stream, .io = self.io, .allocator = self.allocator, .timeout_ms = self.config.read_timeout_ms };
        readWholeReply(&reply_reader, &response_list) catch {
            self.evictStream(borrowed);
            return error.RedisError;
        };
        const response = response_list.items;
        if (response.len > 1 and response[0] == ':') return;
        return error.RedisError;
    }

    /// Get remaining TTL
    pub fn ttl(self: *Redis, key: []const u8) errors.ResultT(i64) {
        const borrowed = try self.acquireStream();
        defer self.releaseStream(borrowed.pool_idx);
        const stream = borrowed.stream;
        const cmd = self.allocator.print("*2\r\n$3\r\nTTL\r\n${d}\r\n{s}\r\n", .{ key.len, key }) catch return error.RedisError;
        defer self.allocator.free(cmd);

        try self.writeCmdEvicting(borrowed, cmd);

        var response_list = std.ArrayList(u8).empty;
        defer response_list.deinit(self.allocator);
        var reply_reader = ReplyReader{ .stream = stream, .io = self.io, .allocator = self.allocator, .timeout_ms = self.config.read_timeout_ms };
        readWholeReply(&reply_reader, &response_list) catch {
            // Framing failed or the deadline passed: this connection's byte
            // stream can no longer be trusted, so it must not go back to the pool.
            self.evictStream(borrowed);
            return error.RedisError;
        };
        const response = response_list.items;

        if (response.len > 1 and response[0] == ':') {
            const val = std.fmt.parseInt(i64, std.mem.trimEnd(u8, response[1..], "\r\n"), 10) catch return error.RedisError;
            return val;
        }
        return error.RedisError;
    }

    /// Acquire a distributed lock
    pub fn lock(self: *Redis, key: []const u8, value: []const u8, ttl_seconds: u32) errors.ResultT(bool) {
        const borrowed = try self.acquireStream();
        defer self.releaseStream(borrowed.pool_idx);
        const stream = borrowed.stream;
        const px: u64 = @as(u64, ttl_seconds) * 1000;
        const px_len = std.fmt.count("{d}", .{px});
        var cmd_builder: std.ArrayList(u8) = std.ArrayList(u8).empty;
        defer cmd_builder.deinit(self.allocator);
        // RESP array of 6 bulk strings: SET, key, value, NX, PX, <px-ms>.
        try cmd_builder.print(self.allocator, "*6\r\n$3\r\nSET\r\n", .{});
        try cmd_builder.print(self.allocator, "${d}\r\n{s}\r\n", .{ key.len, key });
        try cmd_builder.print(self.allocator, "${d}\r\n{s}\r\n", .{ value.len, value });
        try cmd_builder.print(self.allocator, "$2\r\nNX\r\n$2\r\nPX\r\n", .{});
        try cmd_builder.print(self.allocator, "${d}\r\n{d}\r\n", .{ px_len, px });

        try self.writeCmdEvicting(borrowed, cmd_builder.items);

        var response_list = std.ArrayList(u8).empty;
        defer response_list.deinit(self.allocator);
        var reply_reader = ReplyReader{ .stream = stream, .io = self.io, .allocator = self.allocator, .timeout_ms = self.config.read_timeout_ms };
        readWholeReply(&reply_reader, &response_list) catch {
            // Framing failed or the deadline passed: this connection's byte
            // stream can no longer be trusted, so it must not go back to the pool.
            self.evictStream(borrowed);
            return error.RedisError;
        };
        const response = response_list.items;

        if (response.len >= 3 and std.mem.eql(u8, response[0..3], "+OK")) {
            return true;
        }
        // A losing `SET ... NX` answers with a nil bulk string — the server
        // telling us the key is held elsewhere. That is an answer; any other
        // reply (an `-ERR`, say) is not, and must not read as "not acquired".
        if (response.len >= 4 and std.mem.eql(u8, response[0..4], "$-1\r")) {
            return false;
        }
        return error.RedisError;
    }

    /// Release a distributed lock
    pub fn unlock(self: *Redis, key: []const u8) errors.Result {
        const borrowed = try self.acquireStream();
        defer self.releaseStream(borrowed.pool_idx);
        const stream = borrowed.stream;
        const cmd = self.allocator.print("*2\r\n$3\r\nDEL\r\n${d}\r\n{s}\r\n", .{ key.len, key }) catch return error.RedisError;
        defer self.allocator.free(cmd);

        try self.writeCmdEvicting(borrowed, cmd);

        var response_list = std.ArrayList(u8).empty;
        defer response_list.deinit(self.allocator);
        var reply_reader = ReplyReader{ .stream = stream, .io = self.io, .allocator = self.allocator, .timeout_ms = self.config.read_timeout_ms };
        readWholeReply(&reply_reader, &response_list) catch {
            self.evictStream(borrowed);
            return error.RedisError;
        };
        const response = response_list.items;

        // DEL answers with an integer count; 0 means "the lock had already
        // expired" and still counts as released. Any other reply — an `-ERR`,
        // say — leaves us not knowing, which is not a success.
        if (response.len > 1 and response[0] == ':') {
            return;
        }
        return error.RedisError;
    }

    /// List operations
    pub fn lPush(self: *Redis, key: []const u8, value: []const u8) errors.ResultT(u32) {
        const borrowed = self.acquireStream() catch return error.RedisError;
        defer self.releaseStream(borrowed.pool_idx);
        const stream = borrowed.stream;
        const cmd = self.allocator.print("*3\r\n$5\r\nLPUSH\r\n${d}\r\n{s}\r\n${d}\r\n{s}\r\n", .{ key.len, key, value.len, value }) catch return error.RedisError;
        defer self.allocator.free(cmd);

        try self.writeCmdEvicting(borrowed, cmd);

        var response_list = std.ArrayList(u8).empty;
        defer response_list.deinit(self.allocator);
        var reply_reader = ReplyReader{ .stream = stream, .io = self.io, .allocator = self.allocator, .timeout_ms = self.config.read_timeout_ms };
        readWholeReply(&reply_reader, &response_list) catch {
            // Framing failed or the deadline passed: this connection's byte
            // stream can no longer be trusted, so it must not go back to the pool.
            self.evictStream(borrowed);
            return error.RedisError;
        };
        const response = response_list.items;

        if (response.len > 1 and response[0] == ':') {
            const val = std.fmt.parseInt(u32, std.mem.trimEnd(u8, response[1..], "\r\n"), 10) catch return error.RedisError;
            return val;
        }
        return error.RedisError;
    }

    pub fn rPop(self: *Redis, key: []const u8) errors.ResultT(?[]const u8) {
        const borrowed = self.acquireStream() catch return error.RedisError;
        defer self.releaseStream(borrowed.pool_idx);
        const stream = borrowed.stream;
        const cmd = self.allocator.print("*2\r\n$4\r\nRPOP\r\n${d}\r\n{s}\r\n", .{ key.len, key }) catch return error.RedisError;
        defer self.allocator.free(cmd);

        try self.writeCmdEvicting(borrowed, cmd);

        var response_list = std.ArrayList(u8).empty;
        defer response_list.deinit(self.allocator);
        var reply_reader = ReplyReader{ .stream = stream, .io = self.io, .allocator = self.allocator, .timeout_ms = self.config.read_timeout_ms };
        readWholeReply(&reply_reader, &response_list) catch {
            // Framing failed or the deadline passed: this connection's byte
            // stream can no longer be trusted, so it must not go back to the pool.
            self.evictStream(borrowed);
            return error.RedisError;
        };
        const response = response_list.items;
        return parseBulkString(self.allocator, response);
    }

    /// Hash operations
    pub fn hSet(self: *Redis, key: []const u8, field: []const u8, value: []const u8) errors.ResultT(bool) {
        const borrowed = self.acquireStream() catch return error.RedisError;
        defer self.releaseStream(borrowed.pool_idx);
        const stream = borrowed.stream;
        const cmd = self.allocator.print("*4\r\n$4\r\nHSET\r\n${d}\r\n{s}\r\n${d}\r\n{s}\r\n${d}\r\n{s}\r\n", .{
            key.len, key, field.len, field, value.len, value,
        }) catch return error.RedisError;
        defer self.allocator.free(cmd);

        try self.writeCmdEvicting(borrowed, cmd);

        var response_list = std.ArrayList(u8).empty;
        defer response_list.deinit(self.allocator);
        var reply_reader = ReplyReader{ .stream = stream, .io = self.io, .allocator = self.allocator, .timeout_ms = self.config.read_timeout_ms };
        readWholeReply(&reply_reader, &response_list) catch {
            // Framing failed or the deadline passed: this connection's byte
            // stream can no longer be trusted, so it must not go back to the pool.
            self.evictStream(borrowed);
            return error.RedisError;
        };
        const response = response_list.items;

        if (response.len > 1 and response[0] == ':') {
            const val = std.fmt.parseInt(i32, std.mem.trimEnd(u8, response[1..], "\r\n"), 10) catch return error.RedisError;
            return val == 1;
        }
        return error.RedisError;
    }

    pub fn hGet(self: *Redis, key: []const u8, field: []const u8) errors.ResultT(?[]const u8) {
        const borrowed = self.acquireStream() catch return error.RedisError;
        defer self.releaseStream(borrowed.pool_idx);
        const stream = borrowed.stream;
        const cmd = self.allocator.print("*3\r\n$4\r\nHGET\r\n${d}\r\n{s}\r\n${d}\r\n{s}\r\n", .{
            key.len, key, field.len, field,
        }) catch return error.RedisError;
        defer self.allocator.free(cmd);

        try self.writeCmdEvicting(borrowed, cmd);

        var response_list = std.ArrayList(u8).empty;
        defer response_list.deinit(self.allocator);
        var reply_reader = ReplyReader{ .stream = stream, .io = self.io, .allocator = self.allocator, .timeout_ms = self.config.read_timeout_ms };
        readWholeReply(&reply_reader, &response_list) catch {
            // Framing failed or the deadline passed: this connection's byte
            // stream can no longer be trusted, so it must not go back to the pool.
            self.evictStream(borrowed);
            return error.RedisError;
        };
        const response = response_list.items;
        return parseBulkString(self.allocator, response);
    }

    /// Pub/Sub
    pub fn publish(self: *Redis, channel: []const u8, message: []const u8) errors.ResultT(u32) {
        const borrowed = self.acquireStream() catch return error.RedisError;
        defer self.releaseStream(borrowed.pool_idx);
        const stream = borrowed.stream;
        const cmd = self.allocator.print("*3\r\n$7\r\nPUBLISH\r\n${d}\r\n{s}\r\n${d}\r\n{s}\r\n", .{
            channel.len, channel, message.len, message,
        }) catch return error.RedisError;
        defer self.allocator.free(cmd);

        try self.writeCmdEvicting(borrowed, cmd);

        var response_list = std.ArrayList(u8).empty;
        defer response_list.deinit(self.allocator);
        var reply_reader = ReplyReader{ .stream = stream, .io = self.io, .allocator = self.allocator, .timeout_ms = self.config.read_timeout_ms };
        readWholeReply(&reply_reader, &response_list) catch {
            // Framing failed or the deadline passed: this connection's byte
            // stream can no longer be trusted, so it must not go back to the pool.
            self.evictStream(borrowed);
            return error.RedisError;
        };
        const response = response_list.items;

        if (response.len > 1 and response[0] == ':') {
            const val = std.fmt.parseInt(u32, std.mem.trimEnd(u8, response[1..], "\r\n"), 10) catch return error.RedisError;
            return val;
        }
        return error.RedisError;
    }
};

// ==== §4  Cluster & locks ====

/// CRC16 for Redis cluster slot calculation
fn crc16(data: []const u8) u16 {
    const table = [_]u16{
        0x0000, 0x1021, 0x2042, 0x3063, 0x4084, 0x50a5, 0x60c6, 0x70e7,
        0x8108, 0x9129, 0xa14a, 0xb16b, 0xc18c, 0xd1ad, 0xe1ce, 0xf1ef,
        0x1231, 0x0210, 0x3273, 0x2252, 0x52b5, 0x4294, 0x72f7, 0x62d6,
        0x9339, 0x8318, 0xb37b, 0xa35a, 0xd3bd, 0xc39c, 0xf3ff, 0xe3de,
        0x2462, 0x3443, 0x0420, 0x1401, 0x64e6, 0x74c7, 0x44a4, 0x5485,
        0xa56a, 0xb54b, 0x8528, 0x9509, 0xe5ee, 0xf5cf, 0xc5ac, 0xd58d,
        0x3653, 0x2672, 0x1611, 0x0630, 0x76d7, 0x66f6, 0x5695, 0x46b4,
        0xb75b, 0xa77a, 0x9719, 0x8738, 0xf7df, 0xe7fe, 0xd79d, 0xc7bc,
        0x48c4, 0x58e5, 0x6886, 0x78a7, 0x0840, 0x1861, 0x2802, 0x3823,
        0xc9cc, 0xd9ed, 0xe98e, 0xf9af, 0x8948, 0x9969, 0xa90a, 0xb92b,
        0x5af5, 0x4ad4, 0x7ab7, 0x6a96, 0x1a71, 0x0a50, 0x3a33, 0x2a12,
        0xdbfd, 0xcbdc, 0xfbbf, 0xeb9e, 0x9b79, 0x8b58, 0xbb3b, 0xab1a,
        0x6ca6, 0x7c87, 0x4ce4, 0x5cc5, 0x2c22, 0x3c03, 0x0c60, 0x1c41,
        0xedae, 0xfd8f, 0xcdec, 0xddcd, 0xad2a, 0xbd0b, 0x8d68, 0x9d49,
        0x7e97, 0x6eb6, 0x5ed5, 0x4ef4, 0x3e13, 0x2e32, 0x1e51, 0x0e70,
        0xff9f, 0xefbe, 0xdfdd, 0xcffc, 0xbf1b, 0xaf3a, 0x9f59, 0x8f78,
        0x9188, 0x81a9, 0xb1ca, 0xa1eb, 0xd10c, 0xc12d, 0xf14e, 0xe16f,
        0x1080, 0x00a1, 0x30c2, 0x20e3, 0x5004, 0x4025, 0x7046, 0x6067,
        0x83b9, 0x9398, 0xa3fb, 0xb3da, 0xc33d, 0xd31c, 0xe37f, 0xf35e,
        0x02b1, 0x1290, 0x22f3, 0x32d2, 0x4235, 0x5214, 0x6277, 0x7256,
        0xb5ea, 0xa5cb, 0x95a8, 0x8589, 0xf56e, 0xe54f, 0xd52c, 0xc50d,
        0x34e2, 0x24c3, 0x14a0, 0x0481, 0x7466, 0x6447, 0x5424, 0x4405,
        0xa7db, 0xb7fa, 0x8799, 0x97b8, 0xe75f, 0xf77e, 0xc71d, 0xd73c,
        0x26d3, 0x36f2, 0x0691, 0x16b0, 0x6657, 0x7676, 0x4615, 0x5634,
        0xd94c, 0xc96d, 0xf90e, 0xe92f, 0x99c8, 0x89e9, 0xb98a, 0xa9ab,
        0x5844, 0x4865, 0x7806, 0x6827, 0x18c0, 0x08e1, 0x3882, 0x28a3,
        0xcb7d, 0xdb5c, 0xeb3f, 0xfb1e, 0x8bf9, 0x9bd8, 0xabbb, 0xbb9a,
        0x4a75, 0x5a54, 0x6a37, 0x7a16, 0x0af1, 0x1ad0, 0x2ab3, 0x3a92,
        0xfd2e, 0xed0f, 0xdd6c, 0xcd4d, 0xbdaa, 0xad8b, 0x9de8, 0x8dc9,
        0x7c26, 0x6c07, 0x5c64, 0x4c45, 0x3ca2, 0x2c83, 0x1ce0, 0x0cc1,
        0xef1f, 0xff3e, 0xcf5d, 0xdf7c, 0xaf9b, 0xbfba, 0x8fd9, 0x9ff8,
        0x6e17, 0x7e36, 0x4e55, 0x5e74, 0x2e93, 0x3eb2, 0x0ed1, 0x1ef0,
    };
    var crc: u16 = 0;
    for (data) |byte| {
        crc = (crc << 8) ^ table[((crc >> 8) ^ byte) & 0xFF];
    }
    return crc;
}

/// Calculate Redis cluster slot for a key
fn keySlot(key: []const u8) u16 {
    // Handle hash tags: only the part between { and } is hashed
    var start: usize = 0;
    var end: usize = key.len;
    if (std.mem.indexOfScalar(u8, key, '{')) |s| {
        if (std.mem.indexOfScalar(u8, key[s..], '}')) |e| {
            if (e > 1) {
                start = s + 1;
                end = s + e;
            }
        }
    }
    return crc16(key[start..end]) % 16384;
}

/// Redis cluster node configuration
pub const ClusterNode = struct {
    host: []const u8,
    port: u16,
};

/// Redis cluster client
pub const RedisCluster = struct {
    allocator: std.mem.Allocator,
    /// The io every node client is built with. It is a constructor parameter
    /// because `addNode` used to build each node with `std.testing.io`, which is
    /// `@compileError("not testing")` outside a test build (std/testing.zig:24) —
    /// so the cluster could only ever be created from inside this file's tests,
    /// and any application calling `addNode` failed to compile. Same defect class
    /// as `RedisCooldownStore`. `Redis` carries the io it was built with, and
    /// every command on the node uses it, so one io for the whole cluster is the
    /// honest shape (mirrors `Redis.new` / `Cache.init`).
    io: std.Io,
    nodes: std.ArrayList(Redis),
    node_configs: std.ArrayList(RedisConfig),

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Self {
        return .{
            .allocator = allocator,
            .io = io,
            .nodes = std.ArrayList(Redis).empty,
            .node_configs = std.ArrayList(RedisConfig).empty,
        };
    }

    pub fn deinit(self: *Self) void {
        for (self.nodes.items) |*node| {
            node.deinit();
        }
        self.nodes.deinit(self.allocator);
        for (self.node_configs.items) |*cfg| {
            self.allocator.free(cfg.host);
        }
        self.node_configs.deinit(self.allocator);
        self.* = undefined;
    }

    /// Add a node. `nodes` and `node_configs` are parallel — `selectNode`
    /// routes by the former, `deinit` walks both — so the pair is recorded in
    /// one step: both buffers are grown up front, and the two appends after
    /// `Redis.new` cannot fail. Nothing falls between them, so no config can
    /// outlive its node and no partially built node can be left behind.
    ///
    /// There is deliberately no `errdefer redis.deinit()` after `Redis.new`:
    /// `appendAssumeCapacity` has no error path (it asserts capacity, and an
    /// assertion is not an error), so nothing past that point can return an
    /// error here, and an unwind no input can reach is a safety claim no test
    /// can exercise. A fallible step added between `Redis.new` and the appends
    /// has to reinstate that unwinding with itself.
    pub fn addNode(self: *Self, host: []const u8, port: u16) !void {
        const host_copy = try self.allocator.dupe(u8, host);
        errdefer self.allocator.free(host_copy);
        const cfg = RedisConfig{ .host = host_copy, .port = port };

        try self.node_configs.ensureUnusedCapacity(self.allocator, 1);
        try self.nodes.ensureUnusedCapacity(self.allocator, 1);

        // `const`: nothing after this can mutate it (there is no unwind left to
        // run against it — see the doc comment above).
        const redis = try Redis.new(self.allocator, self.io, cfg);

        self.node_configs.appendAssumeCapacity(cfg);
        self.nodes.appendAssumeCapacity(redis);
    }

    fn selectNode(self: *Self, key: []const u8) ?*Redis {
        if (self.nodes.items.len == 0) return null;
        if (self.nodes.items.len == 1) return &self.nodes.items[0];
        const slot = keySlot(key);
        const idx = slot % @as(u16, @intCast(self.nodes.items.len));
        return &self.nodes.items[idx];
    }

    pub fn connect(self: *Self) !void {
        for (self.nodes.items) |*node| {
            node.connect() catch |err| std.log.warn("[Redis] node connect failed: {}", .{err});
        }
    }

    pub fn get(self: *Self, key: []const u8) errors.ResultT(?[]const u8) {
        const node = self.selectNode(key) orelse return error.RedisError;
        return node.get(key);
    }

    pub fn set(self: *Self, key: []const u8, value: []const u8, ex_seconds: ?u32) errors.Result {
        const node = self.selectNode(key) orelse return error.RedisError;
        return node.set(key, value, ex_seconds);
    }

    pub fn del(self: *Self, keys: []const []const u8) errors.ResultT(u32) {
        if (keys.len == 0) return 0;
        const node = self.selectNode(keys[0]) orelse return error.RedisError;
        return node.del(keys);
    }

    pub fn exists(self: *Self, key: []const u8) errors.ResultT(bool) {
        const node = self.selectNode(key) orelse return error.RedisError;
        return node.exists(key);
    }

    pub fn incr(self: *Self, key: []const u8) errors.ResultT(i64) {
        const node = self.selectNode(key) orelse return error.RedisError;
        return node.incr(key);
    }

    pub fn decr(self: *Self, key: []const u8) errors.ResultT(i64) {
        const node = self.selectNode(key) orelse return error.RedisError;
        return node.decr(key);
    }

    pub fn expire(self: *Self, key: []const u8, seconds: u32) errors.Result {
        const node = self.selectNode(key) orelse return error.RedisError;
        return node.expire(key, seconds);
    }

    pub fn ttl(self: *Self, key: []const u8) errors.ResultT(i64) {
        const node = self.selectNode(key) orelse return error.RedisError;
        return node.ttl(key);
    }

    pub fn hSet(self: *Self, key: []const u8, field: []const u8, value: []const u8) errors.ResultT(bool) {
        const node = self.selectNode(key) orelse return error.RedisError;
        return node.hSet(key, field, value);
    }

    pub fn hGet(self: *Self, key: []const u8, field: []const u8) errors.ResultT(?[]const u8) {
        const node = self.selectNode(key) orelse return error.RedisError;
        return node.hGet(key, field);
    }
};

/// Distributed lock helper
pub const Lock = struct {
    redis: *Redis,
    key: []const u8,
    value: []const u8,
    acquired: bool = false,

    /// Acquire a lock
    pub fn acquire(redis: *Redis, key: []const u8, value: []const u8, ttl_seconds: u32) errors.ResultT(bool) {
        return redis.lock(key, value, ttl_seconds);
    }

    /// Release a lock
    pub fn release(self: *Lock) errors.Result {
        if (self.acquired) {
            try self.redis.unlock(self.key);
            self.acquired = false;
        }
    }
};

// ==== §5  Tests ====

test "RedisConfig.fromUrl reads host and port from REDIS_URL" {
    const a = RedisConfig.fromUrl("redis://127.0.0.1:6379");
    try std.testing.expectEqualStrings("127.0.0.1", a.host);
    try std.testing.expectEqual(@as(u16, 6379), a.port);

    // A container's published port is the case this exists for: the tests are
    // gated on REDIS_URL, and taking only the host would silently ignore it.
    const b = RedisConfig.fromUrl("redis://10.1.2.3:16379");
    try std.testing.expectEqualStrings("10.1.2.3", b.host);
    try std.testing.expectEqual(@as(u16, 16379), b.port);

    // Credentials and path become password/username/db; host stays clean.
    const c = RedisConfig.fromUrl("redis://user:pass@192.168.1.9:6380/3");
    try std.testing.expectEqualStrings("192.168.1.9", c.host);
    try std.testing.expectEqual(@as(u16, 6380), c.port);
    try std.testing.expectEqualStrings("user", c.username.?);
    try std.testing.expectEqualStrings("pass", c.password.?);
    try std.testing.expectEqual(@as(u32, 3), c.db);

    const c2 = RedisConfig.fromUrl("redis://:secret@10.0.0.1:6379/0");
    try std.testing.expect(c2.username == null);
    try std.testing.expectEqualStrings("secret", c2.password.?);
    try std.testing.expectEqual(@as(u32, 0), c2.db);

    // Bare address: the default port survives.
    const d = RedisConfig.fromUrl("192.168.1.9");
    try std.testing.expectEqualStrings("192.168.1.9", d.host);
    try std.testing.expectEqual(@as(u16, 6379), d.port);

    // The default config describes an address the parser accepts — the whole
    // reason it is a literal and not "localhost".
    const e = RedisConfig{};
    _ = try std.Io.net.IpAddress.parseIp4(e.host, e.port);

    const tls = RedisConfig.fromUrl("rediss://:pw@10.0.0.1:6380/1");
    try std.testing.expect(tls.use_tls);
    try std.testing.expectEqualStrings("10.0.0.1", tls.host);
    try std.testing.expectEqualStrings("pw", tls.password.?);
}

test "redis connect refuses rediss without TLS" {
    const allocator = std.testing.allocator;
    var r = try Redis.new(allocator, std.testing.io, RedisConfig.fromUrl("rediss://127.0.0.1:6379"));
    defer r.deinit();
    try std.testing.expectError(error.RedisTlsNotSupported, r.connect());
}

test "redis client" {
    // Requires a running Redis server; set REDIS_URL to enable (e.g. redis://127.0.0.1:6379).
    const redis_url = if (builtin.target.os.tag == .windows) @as(?[]const u8, null) else if (std.c.getenv("REDIS_URL")) |ptr| std.mem.span(ptr) else null;
    if (redis_url == null or redis_url.?.len == 0) return error.SkipZigTest;

    // Host *and port* come from REDIS_URL: the client resolves a literal
    // address (`RedisConfig.host`), and taking only the host would silently
    // ignore a non-default port.
    const cfg = RedisConfig.fromUrl(redis_url.?);
    var redis = try Redis.new(std.testing.allocator, std.testing.io, cfg);
    defer redis.deinit();

    try redis.connect();

    // Test basic operations
    try redis.set("test_key", "test_value", null);
    const value = try redis.get("test_key");
    try std.testing.expect(value != null);
    if (value) |v| {
        try std.testing.expectEqualStrings("test_value", v);
        std.testing.allocator.free(v);
    }

    // Test lock
    const acquired = try Lock.acquire(&redis, "test_lock", "token123", 10);
    try std.testing.expect(acquired);
}

/// Worker used by the concurrent-incr test: INCR one key, ignoring errors
/// (caller asserts the final count so any lost increment fails the test).
fn concurrentIncrWorker(r: *Redis, k: []const u8) void {
    _ = r.incr(k) catch |err| {
        std.log.debug("[redis] concurrent incr worker failed: {s}", .{@errorName(err)});
    };
}

test "redis concurrent incr" {
    // Requires a running Redis server; set REDIS_URL to enable
    // (e.g. redis://127.0.0.1:6379). Spawns many threads that concurrently
    // INCR the same key through the connection pool and asserts the final
    // value equals the thread count — i.e. no two commands ever interleave
    // on a shared socket, and the pool hands out exclusive connections.
    const redis_url = if (builtin.target.os.tag == .windows) @as(?[]const u8, null) else if (std.c.getenv("REDIS_URL")) |ptr| std.mem.span(ptr) else null;
    if (redis_url == null or redis_url.?.len == 0) return error.SkipZigTest;

    const raw = redis_url.?;
    const after_scheme = if (std.mem.startsWith(u8, raw, "redis://")) raw["redis://".len..] else raw;
    const host = if (std.mem.indexOfScalar(u8, after_scheme, ':')) |i| after_scheme[0..i] else after_scheme;

    const threads_n: usize = 64;
    // Pool larger than the thread count so acquireStream never exhausts.
    const cfg = RedisConfig{ .host = host, .pool_size = 128 };
    var redis = try Redis.new(std.testing.allocator, std.testing.io, cfg);
    defer redis.deinit();
    try redis.connect();

    const key = "zmodu_concurrent_incr_test";
    _ = redis.del(&[_][]const u8{key}) catch {};

    var threads: [threads_n]std.Thread = undefined;
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, concurrentIncrWorker, .{ &redis, key });
    }
    for (&threads) |*t| t.join();

    const final_val = try redis.get(key);
    if (final_val) |v| {
        defer std.testing.allocator.free(v);
        const parsed = std.fmt.parseInt(i64, v, 10) catch return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(i64, threads_n), parsed);
    } else {
        try std.testing.expect(false); // key should exist with value == threads_n
    }
}

test "resp protocol parsing" {
    // Test parsing RESP simple strings
    const simple_string = "+OK\r\n";
    try std.testing.expectEqualStrings("OK", simple_string[1..3]);
}

test "redis cluster slot calculation" {
    try std.testing.expectEqual(@as(u16, 12182), keySlot("foo"));
    try std.testing.expectEqual(@as(u16, 5474), keySlot("{user}:123"));
    try std.testing.expectEqual(@as(u16, 5474), keySlot("{user}:456"));
}

test "redis cluster init" {
    const allocator = std.testing.allocator;
    var cluster = RedisCluster.init(allocator, std.testing.io);
    defer cluster.deinit();

    try cluster.addNode("127.0.0.1", 7000);
    try cluster.addNode("127.0.0.1", 7001);
    try cluster.addNode("127.0.0.1", 7002);

    try std.testing.expectEqual(@as(usize, 3), cluster.nodes.items.len);
    // The two arrays are parallel: one config per node, same order, and the
    // config a node routes with is the one the cluster recorded for it.
    try std.testing.expectEqual(cluster.nodes.items.len, cluster.node_configs.items.len);
    for (cluster.node_configs.items, 0..) |cfg, i| {
        try std.testing.expectEqualStrings("127.0.0.1", cfg.host);
        try std.testing.expectEqual(cluster.nodes.items[i].config.port, cfg.port);
    }

    // Verify consistent routing for the same key
    const node1 = cluster.selectNode("mykey");
    const node2 = cluster.selectNode("mykey");
    try std.testing.expectEqual(node1, node2);
}

// Regression: `addNode` used to hand `std.testing.io` to `Redis.new`, and that
// declaration is `@compileError("not testing")` outside a test build
// (std/testing.zig:24) — the cluster was a test-only type that no application
// could compile against. The io now comes in through `RedisCluster.init`, and
// this test drives the whole path with a real io: `addNode` builds the node,
// `connect` opens the socket with that io, and a command round-trips through it,
// which is only possible if the io reaches `Redis.new` intact. Skipped unless
// REDIS_URL is set.
test "redis cluster: addNode nodes carry the cluster io and work" {
    const redis_url = if (builtin.target.os.tag == .windows) @as(?[]const u8, null) else if (std.c.getenv("REDIS_URL")) |ptr| std.mem.span(ptr) else null;
    if (redis_url == null or redis_url.?.len == 0) return error.SkipZigTest;

    const cfg = RedisConfig.fromUrl(redis_url.?);
    const allocator = std.testing.allocator;
    var cluster = RedisCluster.init(allocator, std.testing.io);
    defer cluster.deinit();

    try cluster.addNode(cfg.host, cfg.port);
    try std.testing.expectEqual(@as(usize, 1), cluster.nodes.items.len);
    // The io the cluster was built with is the one the node client holds:
    // `Redis.new` copies it into the client, which is what every command uses.
    try std.testing.expect(cluster.nodes.items[0].io.vtable == std.testing.io.vtable);

    try cluster.connect();

    try cluster.set("zigmodu_cluster_test_key", "cluster_value", null);
    const value = try cluster.get("zigmodu_cluster_test_key");
    try std.testing.expect(value != null);
    if (value) |v| {
        defer allocator.free(v);
        try std.testing.expectEqualStrings("cluster_value", v);
    }
}

// `addNode` used to be three bare `try`s over three allocations with no
// unwinding at all: `dupe` then `node_configs.append` then `Redis.new` then
// `nodes.append`. Every one of the three later failure points left damage
// behind — `node_configs.append` failing leaked `host_copy`, `nodes.append`
// failing leaked the whole `Redis` (and the pool `Redis.new` had just
// allocated for it), and `Redis.new` failing left a config with no node, which
// breaks the one invariant the two arrays have: they are parallel.
// `selectNode` routes by `nodes`, `deinit` walks both, and a config that
// outlives its node is a cluster that reports a node it does not have.
//
// The two tests below walk every allocation `addNode` makes. Both need a pool:
// with `pool_size <= 1` `Redis.new` allocates nothing, the dangerous index
// ("the node could not be built") would not exist, and the divergence would be
// untestable.

/// Report `addNode`'s post-failure state the way the two arrays have to agree
/// on it. Returns the number of ways they do not, so a run can list all of
/// them instead of stopping at the first.
fn addNodeOutOfStep(failing: *std.testing.FailingAllocator, fail_index: usize, alloc_count: usize, nodes_len: usize, configs_len: usize) usize {
    var failures: usize = 0;

    if (!failing.has_induced_failure) {
        std.debug.print("fail_index {d}/{d}: no allocation was refused\n", .{ fail_index, alloc_count });
        failures += 1;
    }
    if (nodes_len != configs_len or nodes_len != 0) {
        std.debug.print(
            "fail_index {d}/{d}: nodes.items.len = {d}, node_configs.items.len = {d} — the arrays are out of step\n",
            .{ fail_index, alloc_count, nodes_len, configs_len },
        );
        failures += 1;
    }

    return failures;
}

test "redis cluster: a failed addNode leaves the cluster unchanged and leaks nothing" {
    const host = "127.0.0.1";
    const port: u16 = 7000;

    // An unfailed run first: it says exactly how many allocations `addNode`
    // makes, so each of them can be armed in turn without hardcoding an index
    // that the next `std.ArrayList` growth strategy would move.
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    {
        var cluster = RedisCluster.init(counting.allocator(), std.testing.io);
        defer cluster.deinit();
        try cluster.addNode(host, port);
        try std.testing.expectEqual(@as(usize, 1), cluster.nodes.items.len);
    }
    const alloc_count = counting.alloc_index;

    var failures: usize = 0;
    for (0..alloc_count) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        {
            var cluster = RedisCluster.init(failing.allocator(), std.testing.io);
            defer cluster.deinit();

            const result = cluster.addNode(host, port);
            failures += addNodeOutOfStep(&failing, fail_index, alloc_count, cluster.nodes.items.len, cluster.node_configs.items.len);
            if (result) |_| {
                std.debug.print("fail_index {d}/{d}: addNode succeeded although an allocation was refused\n", .{ fail_index, alloc_count });
                failures += 1;
            } else |err| {
                if (err != error.OutOfMemory) {
                    std.debug.print("fail_index {d}/{d}: addNode reported {s}, not error.OutOfMemory\n", .{ fail_index, alloc_count, @errorName(err) });
                    failures += 1;
                }
            }

            // Memory is back: an intact cluster takes the node, in both arrays,
            // so the failed call must not have spent the state it needs for it.
            failing.fail_index = std.math.maxInt(usize);
            const retry = cluster.addNode(host, port);
            if (retry) |_| {
                if (cluster.nodes.items.len != 1 or cluster.node_configs.items.len != 1 or
                    !std.mem.eql(u8, cluster.node_configs.items[0].host, host))
                {
                    std.debug.print(
                        "fail_index {d}/{d}: the retry left nodes.items.len = {d}, node_configs.items.len = {d}, host = \"{s}\"\n",
                        .{ fail_index, alloc_count, cluster.nodes.items.len, cluster.node_configs.items.len, cluster.node_configs.items[0].host },
                    );
                    failures += 1;
                }
            } else |err| {
                std.debug.print("fail_index {d}/{d}: the retry after OOM failed with {s}\n", .{ fail_index, alloc_count, @errorName(err) });
                failures += 1;
            }
        }

        if (failing.allocated_bytes != failing.freed_bytes) {
            std.debug.print(
                "fail_index {d}/{d}: leaked {d} of {d} allocated bytes ({d} allocations, {d} deallocations)\n",
                .{ fail_index, alloc_count, failing.allocated_bytes - failing.freed_bytes, failing.allocated_bytes, failing.allocations, failing.deallocations },
            );
            failures += 1;
        }
    }

    try std.testing.expectEqual(@as(usize, 0), failures);
}

// The same requirement across a longer sequence than any one index, checked by
// the std helper: it makes each allocation fail in turn and requires that the
// failure surfaces as exactly `error.OutOfMemory` with nothing left allocated.
// The caught-OOM arm is what lets the invariant be asserted on the failure path
// too — the helper accepts a re-thrown `error.OutOfMemory`, so the lengths are
// checked before it is handed back, and the stack trace it prints on a mismatch
// names the allocation that leaked.
test "redis cluster: every allocation failure inside addNode is reported and leaks nothing" {
    const Scan = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var cluster = RedisCluster.init(allocator, std.testing.io);
            defer cluster.deinit();

            cluster.addNode("127.0.0.1", 7000) catch |err| switch (err) {
                error.OutOfMemory => {
                    try std.testing.expectEqual(cluster.nodes.items.len, cluster.node_configs.items.len);
                    return error.OutOfMemory;
                },
                else => |e| return e,
            };
            try std.testing.expectEqual(cluster.nodes.items.len, cluster.node_configs.items.len);
            try std.testing.expectEqual(@as(usize, 1), cluster.nodes.items.len);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Scan.run, .{});
}

// ── RESP framing & single-stream locking (regression tests for the desync bug) ──

/// socketpair-based fake peer: no network permission needed, fully deterministic.
fn testPair() ?[2]std.posix.socket_t {
    var fds: [2]std.posix.socket_t = undefined;
    const rc = std.posix.system.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds);
    return switch (std.posix.errno(rc)) {
        .SUCCESS => fds,
        else => null,
    };
}

fn testReader(stream: std.Io.net.Stream, allocator: std.mem.Allocator, timeout_ms: u32) ReplyReader {
    return .{ .stream = stream, .io = std.testing.io, .allocator = allocator, .timeout_ms = timeout_ms };
}

/// Write a whole slice to the fake peer. Hand-counting the length for
/// `system.write` is a trap: `"$5\r\nhe"` is 6 bytes, so asking for 7 ships the
/// literal's NUL sentinel down the socket and the reader then sees a reply that
/// never came from Redis.
fn peerWriteAll(fd: std.posix.socket_t, bytes: []const u8) void {
    var sent: usize = 0;
    while (sent < bytes.len) {
        const rc = std.posix.system.write(fd, bytes[sent..].ptr, bytes[sent..].len);
        if (std.posix.errno(rc) != .SUCCESS) return;
        const n: usize = @intCast(rc);
        if (n == 0) return;
        sent += n;
    }
}

test "readWholeReply frames a bulk value split across writes" {
    const allocator = std.testing.allocator;
    const fds = testPair() orelse return error.SkipZigTest;
    const stream = std.Io.net.Stream{ .socket = .{ .handle = fds[0], .address = undefined } };
    defer stream.close(std.testing.io);
    defer _ = std.posix.system.close(fds[1]);

    // "$5\r\nhello\r\n" delivered in three TCP-sized bites, the body straddling
    // two of them — the old single `readSome` parse produced a truncated value
    // and left "llo\r\n" in the socket to poison the next command.
    peerWriteAll(fds[1], "$5\r\nhe");
    peerWriteAll(fds[1], "llo");
    peerWriteAll(fds[1], "\r\n");

    var reader = testReader(stream, allocator, 2000);
    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    try readWholeReply(&reader, &out);
    try std.testing.expectEqualStrings("$5\r\nhello\r\n", out.items);
}

test "readWholeReply frames values larger than one read and nested arrays" {
    const allocator = std.testing.allocator;
    const fds = testPair() orelse return error.SkipZigTest;
    const stream = std.Io.net.Stream{ .socket = .{ .handle = fds[0], .address = undefined } };
    defer stream.close(std.testing.io);
    defer _ = std.posix.system.close(fds[1]);

    // The peer writes from its own thread: a socketpair's buffer is far smaller
    // than the 8 KiB payload, so writing inline before anyone reads deadlocks.
    const Peer = struct {
        fn run(fd: std.posix.socket_t) void {
            const big_len = 8192;
            var header_buf: [32]u8 = undefined;
            const header = std.fmt.bufPrint(&header_buf, "${d}\r\n", .{big_len}) catch return;
            peerWriteAll(fd, header);
            var payload: [1024]u8 = @splat('x');
            var sent: usize = 0;
            while (sent < big_len) : (sent += payload.len) {
                peerWriteAll(fd, payload[0..@min(payload.len, big_len - sent)]);
            }
            peerWriteAll(fd, "\r\n");
            // Nested array (`*2` of `$-1` and `:7`) right after: the int-only
            // commands rely on arrays being framed too.
            peerWriteAll(fd, "*2\r\n$-1\r\n:7\r\n");
        }
    };
    const peer = try std.Thread.spawn(.{}, Peer.run, .{fds[1]});
    defer peer.join();

    var reader = testReader(stream, allocator, 5000);
    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    try readWholeReply(&reader, &out);
    const header_len = "$8192\r\n".len;
    try std.testing.expectEqual(@as(usize, header_len + 8192 + 2), out.items.len);
    try std.testing.expect(std.mem.startsWith(u8, out.items, "$8192\r\n"));
    try std.testing.expectEqual(@as(usize, 8192), std.mem.count(u8, out.items, "x"));

    var out2 = std.ArrayList(u8).empty;
    defer out2.deinit(allocator);
    try readWholeReply(&reader, &out2);
    try std.testing.expectEqualStrings("*2\r\n$-1\r\n:7\r\n", out2.items);
}

test "readWholeReply refuses a reply nested deeper than its bound" {
    const allocator = std.testing.allocator;
    const fds = testPair() orelse return error.SkipZigTest;
    const stream = std.Io.net.Stream{ .socket = .{ .handle = fds[0], .address = undefined } };
    defer stream.close(std.testing.io);
    defer _ = std.posix.system.close(fds[1]);

    // Each `*1\r\n` is four bytes and one level of recursion, so without the bound
    // the *peer* picks how deep this decoder goes — i.e. whether the stack
    // survives a short hostile stream. 200 levels is far past the bound (32) and
    // still a byte count any peer can send.
    const Peer = struct {
        fn run(fd: std.posix.socket_t) void {
            var level: usize = 0;
            while (level < 200) : (level += 1) peerWriteAll(fd, "*1\r\n");
        }
    };
    const peer = try std.Thread.spawn(.{}, Peer.run, .{fds[1]});
    defer peer.join();

    var reader = testReader(stream, allocator, 5000);
    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    try std.testing.expectError(error.RedisError, readWholeReply(&reader, &out));
    // The bound fires while framing, so the buffer holds what was framed up to it
    // and nothing is claimed to be complete.
    try std.testing.expect(out.items.len > 0);
}

test "readWholeReply honors the read deadline instead of blocking forever" {
    const allocator = std.testing.allocator;
    const fds = testPair() orelse return error.SkipZigTest;
    const stream = std.Io.net.Stream{ .socket = .{ .handle = fds[0], .address = undefined } };
    defer stream.close(std.testing.io);
    defer _ = std.posix.system.close(fds[1]);

    // Server accepts the command but never replies: before this, the read
    // blocked forever and the endpoint could not recover without a restart.
    var reader = testReader(stream, allocator, 120);
    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    try std.testing.expectError(error.RedisTimeout, readWholeReply(&reader, &out));
}

test "redis concurrent incr on a single shared stream (pool_size = 1)" {
    // The production shape that failed: `pool_size = 1` means every request
    // fiber shares one socket. Before the fix that path took no lock (commands
    // interleaved: 11/60 requests got `RedisError`, then endpoints hung once the
    // byte stream desynchronised) and there was no read deadline to recover.
    // Requires a running Redis server; set REDIS_URL to enable.
    const redis_url = if (builtin.target.os.tag == .windows) @as(?[]const u8, null) else if (std.c.getenv("REDIS_URL")) |ptr| std.mem.span(ptr) else null;
    if (redis_url == null or redis_url.?.len == 0) return error.SkipZigTest;

    const raw = redis_url.?;
    const after_scheme = if (std.mem.startsWith(u8, raw, "redis://")) raw["redis://".len..] else raw;
    const host = if (std.mem.indexOfScalar(u8, after_scheme, ':')) |i| after_scheme[0..i] else after_scheme;

    const threads_n: usize = 32;
    const cfg = RedisConfig{ .host = host, .pool_size = 1, .read_timeout_ms = 2000 };
    var r = try Redis.new(std.testing.allocator, std.testing.io, cfg);
    defer r.deinit();
    try r.connect();

    const key = "zmodu:test:redis:single-stream";
    _ = r.del(&.{key}) catch {};

    const threads = try std.testing.allocator.alloc(std.Thread, threads_n);
    defer std.testing.allocator.free(threads);
    for (threads) |*t| t.* = try std.Thread.spawn(.{}, concurrentIncrWorker, .{ &r, key });
    for (threads) |t| t.join();

    const final = try r.get(key);
    defer if (final) |v| std.testing.allocator.free(v);
    try std.testing.expect(final != null);
    // Every INCR must have landed: a lost update means two commands interleaved
    // on the shared socket (the bug this test exists for).
    try std.testing.expectEqualStrings("32", final.?);
    _ = r.del(&.{key}) catch {};
}

// ── "no answer" vs "the answer is X" (regression tests for fabricated values) ──

/// A client that has never connected. With `pool_size = 1` there is no pool and
/// `stream` stays null until `connect`, so `acquireStream` fails before any
/// socket is touched: the deterministic stand-in for "Redis is unreachable".
fn offlineClient() !Redis {
    return Redis.new(std.testing.allocator, std.testing.io, .{ .pool_size = 1 });
}

/// A client whose socket is the given socketpair end, so a peer can hand it a
/// canned RESP reply: "the server answered X" without a live server.
fn cannedReplyClient(fd: std.posix.socket_t) !Redis {
    var r = try Redis.new(std.testing.allocator, std.testing.io, .{ .pool_size = 1 });
    r.stream = .{ .socket = .{ .handle = fd, .address = undefined } };
    return r;
}

test "redis: an unreachable server is an error, not a data answer" {
    var r = try offlineClient();
    defer r.deinit();

    // Every one of these used to return *success* carrying the value a caller
    // reads as data — `-1` = "key exists, no expiry", `false` = "already set" /
    // "key absent" / "lock held elsewhere", `0` = "nothing deleted" — a made-up
    // answer to a question that never reached Redis.
    try std.testing.expectError(error.RedisError, r.ttl("k"));
    try std.testing.expectError(error.RedisError, r.setNX("k", "v"));
    try std.testing.expectError(error.RedisError, r.del(&.{"k"}));
    try std.testing.expectError(error.RedisError, r.exists("k"));
    try std.testing.expectError(error.RedisError, r.lock("k", "v", 5));
    try std.testing.expectError(error.RedisError, r.unlock("k"));

    // Control group: commands that already propagated the very same failure.
    try std.testing.expectError(error.RedisError, r.get("k"));
    try std.testing.expectError(error.RedisError, r.set("k", "v", null));
    try std.testing.expectError(error.RedisError, r.incr("k"));
    try std.testing.expectError(error.RedisError, r.hSet("k", "f", "v"));
    try std.testing.expectError(error.RedisError, r.publish("c", "m"));

    // ...while a request that asks for nothing still answers 0 deleted: the
    // empty list is a decision, not an unreachable server.
    try std.testing.expectEqual(@as(u32, 0), try r.del(&.{}));
}

test "redis: a server reply is data, a server error reply is not" {
    const fds = testPair() orelse return error.SkipZigTest;
    var r = try cannedReplyClient(fds[0]);
    defer r.deinit(); // closes fds[0] unless a command already evicted it
    defer _ = std.posix.system.close(fds[1]);

    // In-protocol answers stay values: TTL -1 is "exists, no expiry", -2 is
    // "no such key" — the server talking, not us guessing.
    peerWriteAll(fds[1], ":-1\r\n");
    try std.testing.expectEqual(@as(i64, -1), try r.ttl("k"));
    peerWriteAll(fds[1], ":-2\r\n");
    try std.testing.expectEqual(@as(i64, -2), try r.ttl("k"));

    // SETNX: 1 = we took it, 0 = someone else holds it.
    peerWriteAll(fds[1], ":1\r\n");
    try std.testing.expect(try r.setNX("k", "v"));
    peerWriteAll(fds[1], ":0\r\n");
    try std.testing.expect(!try r.setNX("k", "v"));

    // EXISTS / DEL / HSET return counts.
    peerWriteAll(fds[1], ":1\r\n");
    try std.testing.expect(try r.exists("k"));
    peerWriteAll(fds[1], ":0\r\n");
    try std.testing.expect(!try r.exists("k"));
    peerWriteAll(fds[1], ":2\r\n");
    try std.testing.expectEqual(@as(u32, 2), try r.del(&.{"a"}));
    peerWriteAll(fds[1], ":1\r\n");
    try std.testing.expect(try r.hSet("k", "f", "v"));

    // SET NX PX answers +OK when the lock is ours and a nil bulk when it is not.
    peerWriteAll(fds[1], "+OK\r\n");
    try std.testing.expect(try r.lock("k", "v", 5));
    peerWriteAll(fds[1], "$-1\r\n");
    try std.testing.expect(!try r.lock("k", "v", 5));

    // A `-ERR` reply is the server refusing the command, not an answer to it.
    // These were the sharpest lies: each one came back as plausible data.
    peerWriteAll(fds[1], "-ERR wrong number of arguments for 'ttl' command\r\n");
    try std.testing.expectError(error.RedisError, r.ttl("k"));
    peerWriteAll(fds[1], "-ERR wrong number of arguments for 'setnx' command\r\n");
    try std.testing.expectError(error.RedisError, r.setNX("k", "v"));
    peerWriteAll(fds[1], "-ERR wrong number of arguments for 'del' command\r\n");
    try std.testing.expectError(error.RedisError, r.del(&.{"k"}));
    peerWriteAll(fds[1], "-ERR wrong number of arguments for 'exists' command\r\n");
    try std.testing.expectError(error.RedisError, r.exists("k"));
    peerWriteAll(fds[1], "-ERR wrong number of arguments for 'hset' command\r\n");
    try std.testing.expectError(error.RedisError, r.hSet("k", "f", "v"));
    peerWriteAll(fds[1], "-ERR wrong number of arguments for 'set' command\r\n");
    try std.testing.expectError(error.RedisError, r.lock("k", "v", 5));
    peerWriteAll(fds[1], "-ERR wrong number of arguments for 'del' command\r\n");
    try std.testing.expectError(error.RedisError, r.unlock("k"));
}

// ── a canceled release/eviction must not lose the pooled slot ──
//
// `releaseStream` answered a canceled `pool_mu.lock(io)` with a bare `catch
// return` — before the one statement that gives the slot back. `in_use[idx]`
// stayed `true` for good, so the pool lost a slot for the lifetime of the
// process, and after `pool_size` such releases every later command failed with
// `error.RedisError` while nothing was actually in flight. `evictStream`
// returned even earlier, so it leaked the slot *and* the socket of the
// connection it was supposed to drop.
//
// Neither has an error channel (both are called from a `defer` on the command
// path) and both have to run to completion, so the answer is the one
// `Pool.release`, `sqlx.ConnPool.release`, `im/BufferPool.release` and this
// repo's `cache/Lru.deinit` already use: wait uncancelably. The critical section
// is one flag store.
//
// In both tests the task is parked on `pool_mu` (held by the test thread) with a
// cancel request already placed on its thread, so the lock wait is the
// cancelation point; the gate between the two is pure spinning, which consumes
// nothing.
test "redis: a canceled pool release keeps its slot" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const fds = testPair() orelse return error.SkipZigTest;
    defer _ = std.posix.system.close(fds[1]);

    var r = try Redis.new(allocator, io, .{ .pool_size = 2 });
    defer r.deinit();
    const pool = if (r.pool) |*p| p else return error.TestUnexpectedResult;
    // Slot 0 is borrowed, and its connection is a socketpair, so the pool can
    // hand that same slot out again below without a server.
    pool.streams[0] = .{ .socket = .{ .handle = fds[0], .address = undefined } };
    pool.in_use[0] = true;

    const Task = struct {
        var entered = std.atomic.Value(bool).init(false);
        var open = std.atomic.Value(bool).init(false);

        fn release(redis: *Redis) void {
            entered.store(true, .release);
            while (!open.load(.acquire)) std.atomic.spinLoopHint();
            redis.releaseStream(0);
        }

        fn cancel(thread_io: std.Io, fut: *std.Io.Future(void)) void {
            fut.cancel(thread_io);
        }
    };
    Task.entered.store(false, .monotonic);
    Task.open.store(false, .monotonic);

    try r.pool_mu.lock(io);
    var release_fut = try io.concurrent(Task.release, .{&r});
    while (!Task.entered.load(.acquire)) std.atomic.spinLoopHint();

    var cancel_fut = try io.concurrent(Task.cancel, .{ io, &release_fut });
    // Give the request time to land on the task's thread while it is still gated.
    try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake);

    Task.open.store(true, .release);
    // The task is now inside `releaseStream`: parked on the mutex (it swaps the
    // state to `contended` on its way to the wait), or already gone.
    while (r.pool_mu.state.load(.monotonic) != .contended) std.atomic.spinLoopHint();
    r.pool_mu.unlock(io);

    cancel_fut.await(io);
    release_fut.await(io);

    // The canceled release still gave the slot back ...
    try std.testing.expect(!pool.in_use[0]);
    // ... so the pool hands it out again instead of opening another connection
    // (or, once every slot has been lost this way, failing every command).
    const again = try r.acquireStream();
    try std.testing.expectEqual(@as(?usize, 0), again.pool_idx);
    r.releaseStream(again.pool_idx);
}

test "redis: a canceled pool eviction still drops the connection and frees its slot" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const fds = testPair() orelse return error.SkipZigTest;
    defer _ = std.posix.system.close(fds[1]);

    var r = try Redis.new(allocator, io, .{ .pool_size = 2 });
    defer r.deinit();
    const pool = if (r.pool) |*p| p else return error.TestUnexpectedResult;
    pool.streams[0] = .{ .socket = .{ .handle = fds[0], .address = undefined } };
    pool.in_use[0] = true;

    const Task = struct {
        var entered = std.atomic.Value(bool).init(false);
        var open = std.atomic.Value(bool).init(false);

        fn evict(redis: *Redis, handle: std.posix.socket_t) void {
            entered.store(true, .release);
            while (!open.load(.acquire)) std.atomic.spinLoopHint();
            redis.evictStream(.{
                .stream = .{ .socket = .{ .handle = handle, .address = undefined } },
                .pool_idx = 0,
            });
        }

        fn cancel(thread_io: std.Io, fut: *std.Io.Future(void)) void {
            fut.cancel(thread_io);
        }
    };
    Task.entered.store(false, .monotonic);
    Task.open.store(false, .monotonic);

    try r.pool_mu.lock(io);
    var evict_fut = try io.concurrent(Task.evict, .{ &r, fds[0] });
    while (!Task.entered.load(.acquire)) std.atomic.spinLoopHint();

    var cancel_fut = try io.concurrent(Task.cancel, .{ io, &evict_fut });
    try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake);

    Task.open.store(true, .release);
    while (r.pool_mu.state.load(.monotonic) != .contended) std.atomic.spinLoopHint();
    r.pool_mu.unlock(io);

    cancel_fut.await(io);
    evict_fut.await(io);

    // The slot is vacant ...
    try std.testing.expect(pool.streams[0] == null);
    try std.testing.expect(!pool.in_use[0]);
    // ... and the connection it held is closed: the other end of the socketpair
    // reads back EOF. Before the fix the eviction returned without closing it,
    // so both the fd and the slot leaked.
    var peel = [1]std.posix.pollfd{.{ .fd = fds[1], .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = try std.posix.poll(&peel, 0);
    try std.testing.expect(ready == 1 and peel[0].revents != 0);
}

test "redis: real server answers arrive as data (TTL -1, SETNX false)" {
    // The other half of the distinction, against a live server: a genuine -1
    // from TTL must still be -1, and a genuine false from SETNX/SET NX must
    // still be false.
    const redis_url = if (builtin.target.os.tag == .windows) @as(?[]const u8, null) else if (std.c.getenv("REDIS_URL")) |ptr| std.mem.span(ptr) else null;
    if (redis_url == null or redis_url.?.len == 0) return error.SkipZigTest;

    var r = try Redis.new(std.testing.allocator, std.testing.io, RedisConfig.fromUrl(redis_url.?));
    defer r.deinit();
    try r.connect();

    const key = "zmodu:test:redis:answers-are-data";
    const lock_key = "zmodu:test:redis:answers-are-data:lock";
    const absent = "zmodu:test:redis:definitely-absent";
    _ = r.del(&.{ key, lock_key }) catch {};

    try r.set(key, "v", null);
    // No expiry set: the server says -1, and that is an answer.
    try std.testing.expectEqual(@as(i64, -1), try r.ttl(key));
    try std.testing.expectEqual(@as(i64, -2), try r.ttl(absent));

    try std.testing.expect(!try r.setNX(key, "other"));
    _ = r.del(&.{key}) catch {};
    try std.testing.expect(try r.setNX(key, "first"));

    try std.testing.expectEqual(@as(u32, 0), try r.del(&.{absent}));

    // The second acquire losing is a value, not a failure.
    try std.testing.expect(try r.lock(lock_key, "t1", 5));
    try std.testing.expect(!try r.lock(lock_key, "t2", 5));
    try r.unlock(lock_key);

    _ = r.del(&.{ key, lock_key }) catch {};
}

test "RESP readWholeReplyBounded rejects cumulative array overflow, unterminated long lines, and invalid negative counts" {
    const allocator = std.testing.allocator;
    const cases = [_]struct {
        wire: []const u8,
        limit: u64,
    }{
        // Array of 4 elements × 8 bytes exceeds cumulative limit of 24 bytes
        // even though each individual bulk string is well under the limit.
        .{ .wire = "*4\r\n$8\r\n12345678\r\n$8\r\n12345678\r\n$8\r\n12345678\r\n$8\r\n12345678\r\n", .limit = 24 },
        // Simple string line exceeding limit without CRLF.
        .{ .wire = "+AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\r\n", .limit = 16 },
        // Invalid negative bulk length (< -1).
        .{ .wire = "$-2\r\n", .limit = 64 },
        // Invalid negative array count (< -1).
        .{ .wire = "*-2\r\n", .limit = 64 },
    };

    for (cases) |c| {
        var fds: [2]std.posix.socket_t = undefined;
        const rc = std.posix.system.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {},
            else => return error.SkipZigTest,
        }
        defer _ = std.posix.system.close(fds[0]);
        defer _ = std.posix.system.close(fds[1]);

        try std.testing.expectEqual(@as(isize, @intCast(c.wire.len)), std.c.write(fds[1], c.wire.ptr, c.wire.len));
        const stream = std.Io.net.Stream{ .socket = .{ .handle = fds[0], .address = undefined } };
        var reader = ReplyReader{
            .stream = stream,
            .io = std.testing.io,
            .allocator = allocator,
            .timeout_ms = 500,
        };
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        try std.testing.expectError(error.RedisError, readWholeReplyBounded(&reader, &out, c.limit));
    }
}

test "parseBulkString distinguishes empty string from nil, and set/expire reject -ERR replies" {
    const allocator = std.testing.allocator;

    // Nil bulk string -> null
    try std.testing.expect((try parseBulkString(allocator, "$-1\r\n")) == null);
    // Empty bulk string -> owned "" (NOT null!)
    const empty = (try parseBulkString(allocator, "$0\r\n\r\n")).?;
    defer allocator.free(empty);
    try std.testing.expectEqualStrings("", empty);
    // Normal bulk string
    const hi = (try parseBulkString(allocator, "$5\r\nhello\r\n")).?;
    defer allocator.free(hi);
    try std.testing.expectEqualStrings("hello", hi);
    // Server error reply -> RedisError
    try std.testing.expectError(error.RedisError, parseBulkString(allocator, "-ERR boom\r\n"));

    // End-to-end over a local socketpair: `set` and `expire` must reject `-ERR`,
    // and `lock` must accept large ttl_seconds without u32 overflow panic.
    var fds: [2]std.posix.socket_t = undefined;
    const rc = std.posix.system.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds);
    switch (std.posix.errno(rc)) {
        .SUCCESS => {},
        else => return error.SkipZigTest,
    }
    defer _ = std.posix.system.close(fds[1]);

    var r = try Redis.new(allocator, std.testing.io, .{ .pool_size = 1, .read_timeout_ms = 500 });
    r.stream = std.Io.net.Stream{ .socket = .{ .handle = fds[0], .address = undefined } };
    defer r.deinit();

    const err_reply = "-READONLY You can't write against a read only replica.\r\n";
    try std.testing.expectEqual(@as(isize, @intCast(err_reply.len)), std.c.write(fds[1], err_reply.ptr, err_reply.len));
    try std.testing.expectError(error.RedisError, r.set("k", "v", null));

    try std.testing.expectEqual(@as(isize, @intCast(err_reply.len)), std.c.write(fds[1], err_reply.ptr, err_reply.len));
    try std.testing.expectError(error.RedisError, r.expire("k", 10));

    // ttl_seconds = 5_000_000 (> u32.max / 1000) used to panic with u32 overflow.
    const ok_reply = "+OK\r\n";
    try std.testing.expectEqual(@as(isize, @intCast(ok_reply.len)), std.c.write(fds[1], ok_reply.ptr, ok_reply.len));
    try std.testing.expect(try r.lock("lk", "tok", 5_000_000));
}

test "redis mget, mset, and pipeline round-trip in one write over socketpair" {
    const allocator = std.testing.allocator;
    const fds = testPair() orelse return error.SkipZigTest;
    defer _ = std.posix.system.close(fds[1]);

    var r = try Redis.new(allocator, std.testing.io, .{ .pool_size = 1, .read_timeout_ms = 1000 });
    r.stream = std.Io.net.Stream{ .socket = .{ .handle = fds[0], .address = undefined } };
    defer r.deinit();

    // 1. MGET: 3 keys -> hit, miss, empty string
    const mget_reply = "*3\r\n$3\r\nfoo\r\n$-1\r\n$0\r\n\r\n";
    peerWriteAll(fds[1], mget_reply);
    const vals = try r.mget(&.{ "k1", "k2", "k3" });
    defer Redis.freeMgetResults(allocator, vals);
    try std.testing.expectEqual(@as(usize, 3), vals.len);
    try std.testing.expectEqualStrings("foo", vals[0].?);
    try std.testing.expect(vals[1] == null);
    try std.testing.expectEqualStrings("", vals[2].?);

    // 2. MSET: 2 pairs -> +OK
    peerWriteAll(fds[1], "+OK\r\n");
    try r.mset(&.{
        .{ .key = "a", .value = "1" },
        .{ .key = "b", .value = "two" },
    });

    // 3. Pipeline: 3 back-to-back replies written in a single burst (buffered reader drains all 3)
    peerWriteAll(fds[1], "+OK\r\n:42\r\n$5\r\nhello\r\n");
    const cmd1 = [_][]const u8{ "SET", "x", "1" };
    const cmd2 = [_][]const u8{ "INCR", "ctr" };
    const cmd3 = [_][]const u8{ "GET", "msg" };
    const cmds = [_][]const []const u8{ &cmd1, &cmd2, &cmd3 };
    const replies = try r.pipeline(&cmds);
    defer Redis.freePipelineResults(allocator, replies);
    try std.testing.expectEqual(@as(usize, 3), replies.len);
    try std.testing.expectEqualStrings("+OK\r\n", replies[0]);
    try std.testing.expectEqualStrings(":42\r\n", replies[1]);
    try std.testing.expectEqualStrings("$5\r\nhello\r\n", replies[2]);
}

test "redis pipeline: no allocation failure leaves a sent batch on a kept connection" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const queued_replies = "+OK\r\n:42\r\n$5\r\nhello\r\n";
    const cmd1 = [_][]const u8{ "SET", "x", "1" };
    const cmd2 = [_][]const u8{ "INCR", "ctr" };
    const cmd3 = [_][]const u8{ "GET", "msg" };
    const cmds = [_][]const []const u8{ &cmd1, &cmd2, &cmd3 };

    // Bytes the client wrote toward the peer: the peer's end of the socketpair
    // is readable exactly when the batch went out.
    const peerHasBytes = struct {
        fn f(fd: std.posix.socket_t) bool {
            var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const n = std.posix.poll(&pfd, 0) catch return false;
            return n > 0;
        }
    }.f;

    // Fail each allocation the call makes in turn, on a fresh socketpair every
    // time, until one run completes with every allocation succeeding.
    var reached_success = false;
    var fail_index: usize = 0;
    while (fail_index < 64 and !reached_success) : (fail_index += 1) {
        const fds = testPair() orelse return error.SkipZigTest;
        peerWriteAll(fds[1], queued_replies);

        var r = try Redis.new(allocator, io, .{ .pool_size = 1, .read_timeout_ms = 1000 });
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        r.allocator = failing.allocator();
        r.stream = std.Io.net.Stream{ .socket = .{ .handle = fds[0], .address = undefined } };

        if (r.pipeline(&cmds)) |replies| {
            Redis.freePipelineResults(failing.allocator(), replies);
            reached_success = true;
        } else |_| {
            // If the batch reached the peer, the connection must have been
            // evicted: a kept connection would hand this batch's unread replies
            // to the next borrower.
            try std.testing.expect(!peerHasBytes(fds[1]) or r.stream == null);
        }
        r.deinit();
        _ = std.posix.system.close(fds[1]);
    }
    try std.testing.expect(reached_success);
}

test "redis pool prefers existing idle slot and releases slot if dial fails outside lock" {
    const allocator = std.testing.allocator;
    const fds = testPair() orelse return error.SkipZigTest;
    defer _ = std.posix.system.close(fds[1]);

    // Configure an invalid host so any fresh dial fails immediately (outside pool_mu).
    var r = try Redis.new(allocator, std.testing.io, .{
        .host = "not-an-ip",
        .pool_size = 2,
        .read_timeout_ms = 500,
    });
    defer r.deinit();

    const pool = if (r.pool) |*p| p else return error.TestUnexpectedResult;
    // Place an open idle stream in slot 1 while slot 0 is empty.
    // Pass 1 must prefer slot 1 instead of dialing slot 0!
    pool.streams[1] = .{ .socket = .{ .handle = fds[0], .address = undefined } };

    const b1 = try r.acquireStream();
    try std.testing.expectEqual(@as(?usize, 1), b1.pool_idx);
    // While slot 1 is in use, acquiring again reserves slot 0 and fails dial cleanly,
    // releasing slot 0 so `in_use[0]` returns to false.
    try std.testing.expectError(error.RedisError, r.acquireStream());
    try std.testing.expect(!pool.in_use[0]);
    r.releaseStream(b1.pool_idx);
    try std.testing.expect(!pool.in_use[1]);
}
