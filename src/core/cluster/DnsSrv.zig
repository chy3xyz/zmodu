//! Minimal DNS SRV client (GitHub #13b / 1.1-E).
//!
//! Zero new dependencies: encode a query, parse answers, optional UDP exchange.
//! Zig 0.17.1 `HostName.lookup` is A/AAAA only — SRV needs this path.
//!
//! Production: `PeerDiscovery` with `srv_domain` + `srv_nameserver`.
//! Tests: `parseResponse` against fixed fixtures (no network).

const std = @import("std");
const builtin = @import("builtin");
const netdial = @import("../netdial.zig");

pub const qtype_srv: u16 = 33;
pub const qclass_in: u16 = 1;

pub const SrvRecord = struct {
    priority: u16,
    weight: u16,
    port: u16,
    /// Absolute hostname without trailing dot. Owned when returned from `lookupSrv`.
    target: []const u8,

    pub fn deinit(self: SrvRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.target);
    }
};

pub fn deinitRecords(allocator: std.mem.Allocator, records: []SrvRecord) void {
    for (records) |r| r.deinit(allocator);
    allocator.free(records);
}

/// Build `_service._proto.<domain>` (no trailing dot).
pub fn buildSrvQname(allocator: std.mem.Allocator, service: []const u8, domain: []const u8) ![]u8 {
    const svc = std.mem.trim(u8, service, ".");
    const dom = std.mem.trim(u8, domain, ".");
    return allocator.print("{s}.{s}", .{ svc, dom });
}

/// First DNS label of `target` (e.g. `node-b.example.com` → `node-b`).
pub fn shortId(target: []const u8) []const u8 {
    const t = std.mem.trim(u8, target, ".");
    if (std.mem.indexOfScalar(u8, t, '.')) |dot| return t[0..dot];
    return t;
}

/// Encode a DNS query for `qname` (e.g. `_zigmodu._tcp.example.com`).
pub fn encodeQuery(allocator: std.mem.Allocator, id: u16, qname: []const u8) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);

    try buf.appendSlice(allocator, &[_]u8{
        @intCast(id >> 8), @intCast(id & 0xff),
        0x01, 0x00, // RD
        0x00, 0x01, // QDCOUNT=1
        0x00, 0x00, // ANCOUNT
        0x00, 0x00, // NSCOUNT
        0x00, 0x00, // ARCOUNT
    });
    try appendName(allocator, &buf, qname);
    try buf.appendSlice(allocator, &[_]u8{
        @intCast(qtype_srv >> 8), @intCast(qtype_srv & 0xff),
        @intCast(qclass_in >> 8), @intCast(qclass_in & 0xff),
    });
    return try buf.toOwnedSlice(allocator);
}

fn appendName(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), name: []const u8) !void {
    const trimmed = std.mem.trim(u8, name, ".");
    var it = std.mem.splitScalar(u8, trimmed, '.');
    while (it.next()) |label| {
        if (label.len == 0 or label.len > 63) return error.InvalidName;
        try buf.append(allocator, @intCast(label.len));
        try buf.appendSlice(allocator, label);
    }
    try buf.append(allocator, 0);
}

/// Parse SRV answers from a DNS response message. Ignores non-SRV RRs.
pub fn parseResponse(allocator: std.mem.Allocator, msg: []const u8) ![]SrvRecord {
    if (msg.len < 12) return error.TruncatedMessage;
    const ancount = std.mem.readInt(u16, msg[6..8], .big);
    var off: usize = 12;

    // Skip questions
    const qdcount = std.mem.readInt(u16, msg[4..6], .big);
    var q: u16 = 0;
    while (q < qdcount) : (q += 1) {
        off = try skipName(msg, off);
        if (off + 4 > msg.len) return error.TruncatedMessage;
        off += 4; // QTYPE + QCLASS
    }

    var list = std.ArrayList(SrvRecord).empty;
    errdefer {
        for (list.items) |r| r.deinit(allocator);
        list.deinit(allocator);
    }

    var ai: u16 = 0;
    while (ai < ancount) : (ai += 1) {
        off = try skipName(msg, off);
        if (off + 10 > msg.len) return error.TruncatedMessage;
        const rtype = std.mem.readInt(u16, msg[off..][0..2], .big);
        // class at off+2, ttl at off+4
        const rdlen = std.mem.readInt(u16, msg[off + 8 ..][0..2], .big);
        off += 10;
        if (off + rdlen > msg.len) return error.TruncatedMessage;
        const rdata_off = off;
        off += rdlen;

        if (rtype != qtype_srv) continue;
        if (rdlen < 7) return error.TruncatedRdata;
        const rdata = msg[rdata_off .. rdata_off + rdlen];
        const priority = std.mem.readInt(u16, rdata[0..2], .big);
        const weight = std.mem.readInt(u16, rdata[2..4], .big);
        const port = std.mem.readInt(u16, rdata[4..6], .big);
        var name_buf: [255]u8 = undefined;
        // Target name starts at byte 6 of RDATA (absolute offset in `msg`).
        const target_raw = try readName(msg, rdata_off + 6, &name_buf);
        const target = try allocator.dupe(u8, std.mem.trim(u8, target_raw, "."));
        errdefer allocator.free(target);
        try list.append(allocator, .{
            .priority = priority,
            .weight = weight,
            .port = port,
            .target = target,
        });
    }

    // Lower priority first, then higher weight (RFC 2782 selection is more
    // involved; sort is enough for discovery merge order).
    std.mem.sort(SrvRecord, list.items, {}, struct {
        fn less(_: void, lhs: SrvRecord, rhs: SrvRecord) bool {
            if (lhs.priority != rhs.priority) return lhs.priority < rhs.priority;
            return lhs.weight > rhs.weight;
        }
    }.less);

    return try list.toOwnedSlice(allocator);
}

fn skipName(msg: []const u8, start: usize) !usize {
    var off = start;
    var jumps: usize = 0;
    while (off < msg.len) {
        const len = msg[off];
        if (len == 0) return off + 1;
        if (len >= 0xc0) {
            // Compression pointer — name ends here for the purpose of skipping.
            if (off + 2 > msg.len) return error.TruncatedMessage;
            return off + 2;
        }
        if (len > 63) return error.InvalidName;
        off += 1 + @as(usize, len);
        jumps += 1;
        if (jumps > 128) return error.InvalidName;
    }
    return error.TruncatedMessage;
}

fn readName(msg: []const u8, start: usize, out: *[255]u8) ![]const u8 {
    var off = start;
    var out_len: usize = 0;
    var jumps: usize = 0;
    var first = true;
    while (off < msg.len) {
        const len = msg[off];
        if (len == 0) {
            if (out_len == 0) return out[0..0];
            return out[0..out_len];
        }
        if (len >= 0xc0) {
            if (off + 2 > msg.len) return error.TruncatedMessage;
            const ptr = (@as(usize, len & 0x3f) << 8) | msg[off + 1];
            if (ptr >= msg.len) return error.InvalidPointer;
            off = ptr;
            jumps += 1;
            if (jumps > 128) return error.InvalidName;
            continue;
        }
        if (len > 63) return error.InvalidName;
        off += 1;
        if (off + len > msg.len) return error.TruncatedMessage;
        if (!first) {
            if (out_len >= out.len) return error.NameTooLong;
            out[out_len] = '.';
            out_len += 1;
        }
        first = false;
        if (out_len + len > out.len) return error.NameTooLong;
        @memcpy(out[out_len..][0..len], msg[off..][0..len]);
        out_len += len;
        off += len;
    }
    return error.TruncatedMessage;
}

/// UDP SRV lookup against `nameserver` (IPv4 literal or hostname). Empty slice
/// on timeout / refused — callers treat that as "no SRV peers", not fatal.
pub fn lookupSrv(
    allocator: std.mem.Allocator,
    io: std.Io,
    qname: []const u8,
    nameserver: []const u8,
    nameserver_port: u16,
    timeout_ms: u32,
) ![]SrvRecord {
    var txid_bytes: [2]u8 = undefined;
    try std.Io.randomSecure(io, &txid_bytes);
    const txid = std.mem.readInt(u16, &txid_bytes, .big);
    const query = try encodeQuery(allocator, txid, qname);
    defer allocator.free(query);

    const addr = netdial.resolveHost(io, nameserver, nameserver_port) catch
        return try allocator.alloc(SrvRecord, 0);
    // DNS over UDP (datagram). Failures → empty slice (not fatal for discovery).
    return lookupSrvUdp(allocator, query, addr, timeout_ms) catch
        try allocator.alloc(SrvRecord, 0);
}

/// Verify that a UDP DNS response matches our query transaction ID, has the QR
/// (response) bit set, and carries RCODE=0 (NOERROR).
fn validateResponseHeader(query: []const u8, resp: []const u8) error{InvalidResponse}!void {
    if (query.len < 2 or resp.len < 12) return error.InvalidResponse;
    if (resp[0] != query[0] or resp[1] != query[1]) return error.InvalidResponse;
    if ((resp[2] & 0x80) == 0) return error.InvalidResponse; // QR must be 1 (response)
    if ((resp[3] & 0x0f) != 0) return error.InvalidResponse; // RCODE must be NOERROR (0)
}

fn lookupSrvUdp(
    allocator: std.mem.Allocator,
    query: []const u8,
    addr: std.Io.net.IpAddress,
    timeout_ms: u32,
) ![]SrvRecord {
    // Same raw-syscall shape as `netdial` / `sockread`: wrappers map several
    // errno values to unreachable/panic on this toolchain.
    if (builtin.target.os.tag == .windows) return error.UnsupportedOs;

    var storage: std.Io.Threaded.PosixAddress = undefined;
    const addr_len = std.Io.Threaded.addressToPosix(&addr, &storage);

    const rc = std.posix.system.socket(
        std.Io.Threaded.posixAddressFamily(&addr),
        std.posix.SOCK.DGRAM,
        0,
    );
    const fd: std.posix.socket_t = switch (std.posix.errno(rc)) {
        .SUCCESS => @intCast(rc),
        else => return error.SocketFailed,
    };
    defer std.Io.Threaded.closeFd(fd);

    var tv = std.posix.timeval{
        .sec = @intCast(timeout_ms / 1000),
        .usec = @intCast((timeout_ms % 1000) * 1000),
    };
    _ = std.posix.system.setsockopt(
        fd,
        std.posix.SOL.SOCKET,
        std.posix.SO.RCVTIMEO,
        @ptrCast(&tv),
        @sizeOf(std.posix.timeval),
    );
    _ = std.posix.system.setsockopt(
        fd,
        std.posix.SOL.SOCKET,
        std.posix.SO.SNDTIMEO,
        @ptrCast(&tv),
        @sizeOf(std.posix.timeval),
    );

    const sent = std.c.sendto(fd, query.ptr, query.len, 0, &storage.any, addr_len);
    if (sent < 0) return error.SendFailed;

    var resp_buf: [2048]u8 = undefined;
    const n = std.c.recvfrom(fd, &resp_buf, resp_buf.len, 0, null, null);
    if (n <= 0) return try allocator.alloc(SrvRecord, 0);
    const resp = resp_buf[0..@intCast(n)];
    try validateResponseHeader(query, resp);
    return try parseResponse(allocator, resp);
}

// ── Tests (fixtures, no network) ────────────────────────────────────────────

test "buildSrvQname and shortId" {
    const allocator = std.testing.allocator;
    const q = try buildSrvQname(allocator, "_zigmodu._tcp", "example.com");
    defer allocator.free(q);
    try std.testing.expectEqualStrings("_zigmodu._tcp.example.com", q);
    try std.testing.expectEqualStrings("node-b", shortId("node-b.example.com."));
    try std.testing.expectEqualStrings("solo", shortId("solo"));
}

test "encodeQuery then parseResponse round-trip fixture" {
    const allocator = std.testing.allocator;
    // Response: 1 question + 1 SRV answer (uncompressed names).
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, &[_]u8{
        0x12, 0x34, 0x81, 0x80, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00,
    });
    try appendName(allocator, &buf, "_z._tcp.ex.com");
    try buf.appendSlice(allocator, &[_]u8{ 0x00, 0x21, 0x00, 0x01 });
    try appendName(allocator, &buf, "_z._tcp.ex.com");
    try buf.appendSlice(allocator, &[_]u8{
        0x00, 0x21, 0x00, 0x01,
        0x00, 0x00, 0x00, 0x3c,
    });
    var rdata = std.ArrayList(u8).empty;
    defer rdata.deinit(allocator);
    try rdata.appendSlice(allocator, &[_]u8{ 0x00, 0x0a, 0x00, 0x14, 0x23, 0x29 }); // pri=10 w=20 port=9001
    try appendName(allocator, &rdata, "n1.ex.com");
    var rdlen_be: [2]u8 = undefined;
    std.mem.writeInt(u16, &rdlen_be, @intCast(rdata.items.len), .big);
    try buf.appendSlice(allocator, &rdlen_be);
    try buf.appendSlice(allocator, rdata.items);

    const records = try parseResponse(allocator, buf.items);
    defer deinitRecords(allocator, records);
    try std.testing.expectEqual(@as(usize, 1), records.len);
    try std.testing.expectEqual(@as(u16, 10), records[0].priority);
    try std.testing.expectEqual(@as(u16, 20), records[0].weight);
    try std.testing.expectEqual(@as(u16, 9001), records[0].port);
    try std.testing.expectEqualStrings("n1.ex.com", records[0].target);
}

test "parseResponse skips non-SRV and sorts by priority" {
    const allocator = std.testing.allocator;
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, &[_]u8{
        0x00, 0x01, 0x81, 0x80, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00,
    });
    // Two SRV answers, priorities 20 then 10 — expect sort to 10 first.
    inline for (.{ .{ @as(u16, 20), @as(u16, 9002), "b.ex.com" }, .{ @as(u16, 10), @as(u16, 9001), "a.ex.com" } }) |spec| {
        try appendName(allocator, &buf, "svc.ex.com");
        try buf.appendSlice(allocator, &[_]u8{ 0x00, 0x21, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01 });
        var rdata = std.ArrayList(u8).empty;
        defer rdata.deinit(allocator);
        var pri: [2]u8 = undefined;
        std.mem.writeInt(u16, &pri, spec[0], .big);
        try rdata.appendSlice(allocator, &pri);
        try rdata.appendSlice(allocator, &[_]u8{ 0x00, 0x01 }); // weight
        var port_be: [2]u8 = undefined;
        std.mem.writeInt(u16, &port_be, spec[1], .big);
        try rdata.appendSlice(allocator, &port_be);
        try appendName(allocator, &rdata, spec[2]);
        var rdlen_be: [2]u8 = undefined;
        std.mem.writeInt(u16, &rdlen_be, @intCast(rdata.items.len), .big);
        try buf.appendSlice(allocator, &rdlen_be);
        try buf.appendSlice(allocator, rdata.items);
    }

    const records = try parseResponse(allocator, buf.items);
    defer deinitRecords(allocator, records);
    try std.testing.expectEqual(@as(usize, 2), records.len);
    try std.testing.expectEqual(@as(u16, 10), records[0].priority);
    try std.testing.expectEqualStrings("a.ex.com", records[0].target);
    try std.testing.expectEqual(@as(u16, 20), records[1].priority);
}

test "validateResponseHeader rejects mismatched txid, query packets, and non-zero RCODE" {
    const query = [_]u8{ 0x12, 0x34, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0 };
    const good = [_]u8{ 0x12, 0x34, 0x81, 0x80, 0, 1, 0, 0, 0, 0, 0, 0 };
    const wrong_id = [_]u8{ 0x99, 0x99, 0x81, 0x80, 0, 1, 0, 0, 0, 0, 0, 0 };
    const not_resp = [_]u8{ 0x12, 0x34, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0 };
    const nxdomain = [_]u8{ 0x12, 0x34, 0x81, 0x83, 0, 1, 0, 0, 0, 0, 0, 0 };

    try validateResponseHeader(&query, &good);
    try std.testing.expectError(error.InvalidResponse, validateResponseHeader(&query, &wrong_id));
    try std.testing.expectError(error.InvalidResponse, validateResponseHeader(&query, &not_resp));
    try std.testing.expectError(error.InvalidResponse, validateResponseHeader(&query, &nxdomain));
}
