//! SSRF-guarded, fail-closed external HTTP tool connector for FDE integrations
//! (customer ERP / CRM / Webhook / internal APIs).
//!
//! Security defaults:
//! - Empty `allowed_hosts` is **fail-closed** (`error.HostNotAllowed`).
//! - Private, loopback, link-local, and cloud metadata IPs are blocked unless
//!   `allow_private_ips = true` is explicitly opted in. Decimal/hex/octal/short
//!   IPv4 forms, leading-zero quads (octal *and* decimal interpretations),
//!   percent-encoded hosts, trailing-dot names, and IPv6 embeddings of a
//!   private IPv4 address are classified the same as dotted quads. IPv4-translated
//!   (`::ffff:0:0/96`), local NAT64 (`64:ff9b:1::/48`), Teredo, ISATAP, site-local
//!   `fec0::/10`, IPv6 multicast, IPv4 multicast/reserved/broadcast, and
//!   TEST-NET-1 are blocked the same way.
//! - `call` also resolves hostnames and rejects any private answer, and the
//!   HTTPS client does not follow redirects (a 302 to metadata would otherwise
//!   skip the allowlist).
//! - Model-supplied relative paths are checked so they cannot override the
//!   configured host (`://`, leading `//`, CRLF/NUL, userinfo `@`, `..` segments).
//! - Methods are limited to GET/POST/PUT/PATCH/DELETE/HEAD. `auth_header`
//!   and `auth_value` must both be set or both be omitted.

const std = @import("std");
const HttpClient = @import("../http/HttpClient.zig").HttpClient;
const CircuitBreaker = @import("../resilience/CircuitBreaker.zig").CircuitBreaker;

pub const ConnectorConfig = struct {
    name: []const u8,
    base_url: []const u8,
    /// Host allowlist (case-insensitive). **Empty = fail-closed** (`error.HostNotAllowed`).
    allowed_hosts: []const []const u8 = &.{},
    /// When false (default), blocks loopback, RFC1918, link-local/cloud metadata,
    /// unspecified, and unique-local IPv6 addresses.
    allow_private_ips: bool = false,
    auth_header: ?[]const u8 = null,
    auth_value: ?[]const u8 = null,
    /// End-to-end deadline for one `call` (validation, DNS resolution, dial,
    /// TLS handshake, request, and response read), enforced by canceling the
    /// in-flight async call and returning `error.Timeout`. Cancellation is
    /// cooperative: an operation that cannot observe cancellation may still
    /// finish after the deadline. `0` disables the deadline.
    timeout_ms: u64 = 10_000,
    max_response_bytes: usize = 1024 * 1024,
    circuit_breaker: ?*CircuitBreaker = null,
};

pub const ConnectorResponse = struct {
    status_code: u16,
    body: []u8,

    pub fn deinit(self: *ConnectorResponse, allocator: std.mem.Allocator) void {
        if (self.body.len > 0) allocator.free(self.body);
        self.* = .{ .status_code = 0, .body = &.{} };
    }
};

pub const ExternalConnector = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    io: std.Io,
    config: ConnectorConfig,
    http_client: HttpClient,

    /// Initialize an external connector.
    ///
    /// Validates that `config.base_url` uses `http://` or `https://`, contains
    /// no CRLF/NUL/userinfo, and has a valid host. Note that `allowed_hosts` is
    /// enforced on every `call` (and via `validateTarget`), so an empty
    /// allowlist stays fail-closed.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: ConnectorConfig) !Self {
        _ = try extractValidatedHost(config.base_url);
        var client = HttpClient.init(allocator, io, 4, config.timeout_ms);
        client.max_response_bytes = config.max_response_bytes;
        // A followed HTTPS redirect would skip host allowlist / private-IP checks.
        client.follow_redirects = false;
        // A retried POST/PATCH can repeat a mutation after a transport error.
        // The connector is used for side-effecting calls, so do not replay.
        client.retry_policy.max_retries = 0;
        return .{
            .allocator = allocator,
            .io = io,
            .config = config,
            .http_client = client,
        };
    }

    pub fn deinit(self: *Self) void {
        self.http_client.deinit();
        self.* = undefined;
    }

    /// Pure, deterministic target validation:
    /// - Rejects CRLF/NUL control bytes and userinfo (`@`).
    /// - Requires `http://` or `https://`.
    /// - Rejects empty `allowed_hosts` (fail-closed) and any unlisted host.
    /// - Rejects private / loopback / cloud metadata IPs unless `allow_private_ips` is true.
    pub fn validateTarget(config: ConnectorConfig, full_url: []const u8) !void {
        const raw_host = try extractValidatedHost(full_url);
        var host_buf: [256]u8 = undefined;
        const host = try decodeHost(raw_host, &host_buf);

        if (config.allowed_hosts.len == 0) return error.HostNotAllowed;

        var matched = false;
        for (config.allowed_hosts) |allowed| {
            var allowed_buf: [256]u8 = undefined;
            const decoded_allowed = decodeHost(stripIpv6Brackets(allowed), &allowed_buf) catch continue;
            if (std.ascii.eqlIgnoreCase(host, decoded_allowed)) {
                matched = true;
                break;
            }
        }
        if (!matched) return error.HostNotAllowed;

        if (!config.allow_private_ips and isPrivateOrBlockedHost(host)) {
            return error.PrivateIpBlocked;
        }
    }

    /// Execute an HTTP request against `base_url + path` with SSRF validation,
    /// optional circuit breaker, auth header, and idempotency key.
    pub fn call(
        self: *Self,
        allocator: std.mem.Allocator,
        method: []const u8,
        path: []const u8,
        body: ?[]const u8,
        idempotency_key: ?[]const u8,
    ) !ConnectorResponse {
        if (self.config.timeout_ms == 0) {
            return self.callInner(allocator, method, path, body, idempotency_key);
        }
        const clamped_ms: i64 = @intCast(@min(self.config.timeout_ms, @as(u64, std.math.maxInt(i64))));
        const timeout: std.Io.Timeout = .{ .duration = .{
            .raw = std.Io.Duration.fromMilliseconds(clamped_ms),
            .clock = .awake,
        } };
        const State = struct {
            self: *Self,
            allocator: std.mem.Allocator,
            method: []const u8,
            path: []const u8,
            body: ?[]const u8,
            idempotency_key: ?[]const u8,
            done: std.Io.Event = .unset,

            fn run(st: *@This()) anyerror!ConnectorResponse {
                defer st.done.set(st.self.io);
                return st.self.callInner(st.allocator, st.method, st.path, st.body, st.idempotency_key);
            }
        };
        var state = State{
            .self = self,
            .allocator = allocator,
            .method = method,
            .path = path,
            .body = body,
            .idempotency_key = idempotency_key,
        };
        var future = self.io.async(State.run, .{&state});
        state.done.waitTimeout(self.io, timeout) catch |err| switch (err) {
            error.Timeout => {
                if (future.cancel(self.io)) |response| {
                    var discarded = response;
                    discarded.deinit(allocator);
                } else |cancel_err| {
                    std.log.debug("[connector] deadline cancel: {s}", .{@errorName(cancel_err)});
                }
                return error.Timeout;
            },
            error.Canceled => {
                if (future.cancel(self.io)) |response| {
                    var discarded = response;
                    discarded.deinit(allocator);
                } else |cancel_err| {
                    std.log.debug("[connector] caller cancellation: {s}", .{@errorName(cancel_err)});
                }
                return error.Canceled;
            },
        };
        return future.await(self.io);
    }

    fn callInner(
        self: *Self,
        allocator: std.mem.Allocator,
        method: []const u8,
        path: []const u8,
        body: ?[]const u8,
        idempotency_key: ?[]const u8,
    ) !ConnectorResponse {
        try validateMethod(method);
        try validateRelativePath(path);
        if ((self.config.auth_header == null) != (self.config.auth_value == null)) {
            return error.InvalidHeader;
        }
        if (idempotency_key) |k| {
            if (hasControlChars(k)) return error.InvalidHeader;
        }
        if (self.config.auth_header) |h| {
            if (hasControlChars(h)) return error.InvalidHeader;
        }
        if (self.config.auth_value) |v| {
            if (hasControlChars(v)) return error.InvalidHeader;
        }

        const full_url = try joinBaseAndPath(allocator, self.config.base_url, path);
        defer allocator.free(full_url);

        try validateTarget(self.config, full_url);
        const raw_host = try extractValidatedHost(full_url);
        var host_buf: [256]u8 = undefined;
        const host = try decodeHost(raw_host, &host_buf);
        const parsed_url = std.Uri.parse(full_url) catch return error.InvalidUrl;
        const port: u16 = if (parsed_url.port) |p| blk: {
            if (p > std.math.maxInt(u16)) return error.InvalidUrl;
            break :blk @intCast(p);
        } else if (std.ascii.eqlIgnoreCase(parsed_url.scheme, "https")) 443 else 80;
        // Validate every DNS answer, then pin one address on the request so
        // HttpClient does not resolve the name a second time (DNS rebinding).
        const is_https = std.ascii.eqlIgnoreCase(parsed_url.scheme, "https");
        const pinned_addr = try resolveForConnection(self.io, host, self.config.allow_private_ips, port, is_https);

        if (self.config.circuit_breaker) |cb| {
            if (!cb.canAccept()) return error.CircuitOpen;
        }

        var req = HttpClient.HttpRequest.init(allocator, method, full_url);
        defer req.deinit();
        req.pinned_addr = pinned_addr;

        if (self.config.auth_header) |hdr| {
            if (self.config.auth_value) |val| {
                try req.setHeader(hdr, val);
            }
        }
        if (body) |b| {
            try req.setHeader("Content-Type", "application/json");
            try req.setBody(b);
        }
        if (idempotency_key) |key| {
            try req.setHeader("Idempotency-Key", key);
        }

        var resp = self.http_client.request(req) catch |err| {
            if (self.config.circuit_breaker) |cb| cb.onFailure();
            return err;
        };
        defer resp.deinit();

        if (self.config.circuit_breaker) |cb| {
            if (resp.status_code >= 500) {
                cb.onFailure();
            } else {
                cb.onSuccess();
            }
        }

        const owned_body = try allocator.dupe(u8, resp.body);
        return .{
            .status_code = resp.status_code,
            .body = owned_body,
        };
    }
};

fn hasControlChars(s: []const u8) bool {
    for (s) |c| {
        if (c == '\r' or c == '\n' or c == 0) return true;
    }
    return false;
}

fn validateMethod(method: []const u8) !void {
    if (method.len == 0 or hasControlChars(method)) return error.InvalidMethod;
    const allowed = [_][]const u8{ "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD" };
    for (allowed) |ok| {
        if (std.ascii.eqlIgnoreCase(method, ok)) return;
    }
    return error.InvalidMethod;
}

fn percentDecodeByte(hi: u8, lo: u8) ?u8 {
    const h = std.fmt.charToDigit(hi, 16) catch return null;
    const l = std.fmt.charToDigit(lo, 16) catch return null;
    return (h << 4) | l;
}

fn pathHasDotDotSegment(path: []const u8) bool {
    var it = std.mem.splitAny(u8, path, "/\\");
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return true;
        var decoded: [256]u8 = undefined;
        var di: usize = 0;
        var i: usize = 0;
        while (i < seg.len and di < decoded.len) {
            if (seg[i] == '%' and i + 2 < seg.len) {
                if (percentDecodeByte(seg[i + 1], seg[i + 2])) |b| {
                    decoded[di] = b;
                    di += 1;
                    i += 3;
                    continue;
                }
            }
            decoded[di] = seg[i];
            di += 1;
            i += 1;
        }
        // A segment longer than the decode buffer cannot be validated; reject it
        // instead of silently validating only its first 256 bytes.
        if (i < seg.len) return true;
        if (decodedHasDotDot(decoded[0..di])) return true;
        // Second decode catches `%252e%252e`.
        var twice: [256]u8 = undefined;
        var ti: usize = 0;
        i = 0;
        while (i < di and ti < twice.len) {
            if (decoded[i] == '%' and i + 2 < di) {
                if (percentDecodeByte(decoded[i + 1], decoded[i + 2])) |b| {
                    twice[ti] = b;
                    ti += 1;
                    i += 3;
                    continue;
                }
            }
            twice[ti] = decoded[i];
            ti += 1;
            i += 1;
        }
        if (i < di) return true;
        if (decodedHasDotDot(twice[0..ti])) return true;
    }
    return false;
}

fn decodedHasDotDot(decoded: []const u8) bool {
    if (std.mem.eql(u8, decoded, "..")) return true;
    var it = std.mem.splitAny(u8, decoded, "/\\");
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return true;
    }
    return false;
}

fn validateRelativePath(path: []const u8) !void {
    if (hasControlChars(path)) return error.InvalidPath;
    if (std.mem.indexOf(u8, path, "://") != null) return error.InvalidPath;
    if (std.mem.startsWith(u8, path, "//")) return error.InvalidPath;
    if (std.mem.startsWith(u8, path, "\\")) return error.InvalidPath;
    if (std.mem.startsWith(u8, path, "@")) return error.InvalidPath;
    if (pathHasDotDotSegment(path)) return error.InvalidPath;
}

fn joinBaseAndPath(allocator: std.mem.Allocator, base_url: []const u8, path: []const u8) ![]u8 {
    const trimmed_base = std.mem.trimEnd(u8, base_url, "/");
    if (path.len == 0) {
        return allocator.dupe(u8, trimmed_base);
    }
    if (path[0] == '?') {
        return allocator.print("{s}{s}", .{ trimmed_base, path });
    }
    const trimmed_path = std.mem.trimStart(u8, path, "/");
    return allocator.print("{s}/{s}", .{ trimmed_base, trimmed_path });
}

fn stripIpv6Brackets(host: []const u8) []const u8 {
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') {
        return host[1 .. host.len - 1];
    }
    return host;
}

fn stripZoneId(host: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, host, '%')) |idx| return host[0..idx];
    return host;
}

/// Percent-decode a host. `buf` is used only when the host contains `%`.
fn decodeHost(host: []const u8, buf: *[256]u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, host, '%') == null) return host;
    if (host.len > buf.len) return error.InvalidUrl;
    var o: usize = 0;
    var i: usize = 0;
    while (i < host.len) {
        if (host[i] == '%' and i + 2 < host.len) {
            const hi = hexVal(host[i + 1]);
            const lo = hexVal(host[i + 2]);
            if (hi != null and lo != null) {
                const byte = (hi.? << 4) | lo.?;
                if (byte == 0 or byte == '\r' or byte == '\n' or byte == '/' or byte == '\\' or byte == '@') {
                    return error.InvalidUrl;
                }
                buf[o] = byte;
                o += 1;
                i += 3;
                continue;
            }
        }
        buf[o] = host[i];
        o += 1;
        i += 1;
    }
    return buf[0..o];
}

fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// Extract host (without IPv6 brackets or port) from an `http://` or `https://` URL.
/// Rejects CRLF/NUL, unsupported schemes, userinfo (`@`), and malformed authorities.
fn extractValidatedHost(url: []const u8) ![]const u8 {
    if (hasControlChars(url)) return error.InvalidUrl;

    const rest = blk: {
        if (url.len >= 8 and std.ascii.eqlIgnoreCase(url[0..8], "https://")) {
            break :blk url[8..];
        }
        if (url.len >= 7 and std.ascii.eqlIgnoreCase(url[0..7], "http://")) {
            break :blk url[7..];
        }
        return error.UnsupportedScheme;
    };

    // Authority ends at the first `/`, `?`, or `#`.
    var auth_end: usize = rest.len;
    for (rest, 0..) |c, i| {
        if (c == '/' or c == '?' or c == '#') {
            auth_end = i;
            break;
        }
    }
    const authority = rest[0..auth_end];
    if (authority.len == 0) return error.InvalidUrl;

    // Reject userinfo (`user@host`) and backslashes inside authority.
    for (authority) |c| {
        if (c == '@' or c == '\\' or c == ' ' or c == '\t') return error.InvalidUrl;
    }

    if (authority[0] == '[') {
        const close_idx = std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidUrl;
        const host = authority[1..close_idx];
        if (host.len == 0) return error.InvalidUrl;
        const after = authority[close_idx + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':' or after.len == 1) return error.InvalidUrl;
            _ = std.fmt.parseInt(u16, after[1..], 10) catch return error.InvalidUrl;
        }
        return host;
    }

    if (std.mem.indexOfScalar(u8, authority, ':')) |colon_idx| {
        const host = authority[0..colon_idx];
        const port_str = authority[colon_idx + 1 ..];
        if (host.len == 0 or port_str.len == 0) return error.InvalidUrl;
        _ = std.fmt.parseInt(u16, port_str, 10) catch return error.InvalidUrl;
        return host;
    }

    return authority;
}

fn isPrivateIpv4(b: [4]u8) bool {
    // 0.0.0.0/8 (unspecified / "this network")
    if (b[0] == 0) return true;
    // 127.0.0.0/8 (loopback)
    if (b[0] == 127) return true;
    // 10.0.0.0/8 (RFC1918)
    if (b[0] == 10) return true;
    // 172.16.0.0/12 (RFC1918)
    if (b[0] == 172 and b[1] >= 16 and b[1] <= 31) return true;
    // 192.168.0.0/16 (RFC1918)
    if (b[0] == 192 and b[1] == 168) return true;
    // 169.254.0.0/16 (link-local & AWS/GCP/Azure metadata 169.254.169.254)
    if (b[0] == 169 and b[1] == 254) return true;
    // 100.64.0.0/10 (CGNAT / shared address space)
    if (b[0] == 100 and (b[1] & 0xC0) == 64) return true;
    // 192.0.2.0/24 TEST-NET-1 (documentation; not a public peer)
    // 192.0.0.0/24 IETF special purpose (includes Oracle metadata 192.0.0.192),
    // 192.88.99.0/24 6to4 relay, 198.18.0.0/15 benchmark,
    // 198.51.100.0/24 and 203.0.113.0/24 documentation TEST-NET.
    if (b[0] == 192 and b[1] == 0 and (b[2] == 0 or b[2] == 2)) return true;
    if (b[0] == 192 and b[1] == 88 and b[2] == 99) return true;
    if (b[0] == 198 and (b[1] == 18 or b[1] == 19)) return true;
    if (b[0] == 198 and b[1] == 51 and b[2] == 100) return true;
    if (b[0] == 203 and b[1] == 0 and b[2] == 113) return true;
    // 224.0.0.0/4 multicast, 240.0.0.0/4 reserved, 255.255.255.255 broadcast
    if (b[0] >= 224) return true;
    return false;
}

fn isPrivateIpv6(b: [16]u8) bool {
    // :: (unspecified)
    if (std.mem.eql(u8, &b, &@as([16]u8, @splat(0)))) return true;
    // ::1 (loopback)
    const loopback = [16]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    if (std.mem.eql(u8, &b, &loopback)) return true;
    // fe80::/10 (link-local)
    if (b[0] == 0xfe and (b[1] & 0xc0) == 0x80) return true;
    // fc00::/7 (unique local fc00:: / fd00::)
    if ((b[0] & 0xfe) == 0xfc) return true;
    // ::ffff:a.b.c.d (IPv4-mapped IPv6)
    const v4_mapped = [12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
    if (std.mem.eql(u8, b[0..12], &v4_mapped)) {
        return isPrivateIpv4(.{ b[12], b[13], b[14], b[15] });
    }
    // ::a.b.c.d (IPv4-compatible IPv6), excluding :: and ::1 already handled.
    const v4_compat_prefix = [12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    if (std.mem.eql(u8, b[0..12], &v4_compat_prefix)) {
        return isPrivateIpv4(.{ b[12], b[13], b[14], b[15] });
    }
    // ::ffff:0:a.b.c.d (IPv4-translated, RFC 2765)
    const v4_translated = [12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 0, 0 };
    if (std.mem.eql(u8, b[0..12], &v4_translated)) {
        return isPrivateIpv4(.{ b[12], b[13], b[14], b[15] });
    }
    // 64:ff9b::/96 well-known NAT64 prefix
    if (b[0] == 0x00 and b[1] == 0x64 and b[2] == 0xff and b[3] == 0x9b) {
        var z: usize = 4;
        var nat64 = true;
        while (z < 12) : (z += 1) {
            if (b[z] != 0) {
                nat64 = false;
                break;
            }
        }
        if (nat64) return isPrivateIpv4(.{ b[12], b[13], b[14], b[15] });
        // 64:ff9b:1::/48 local-use NAT64 (RFC 8215) is not a public peer.
        if (b[4] == 0x00 and b[5] == 0x01) return true;
    }
    // 2002::/16 6to4 embeds the IPv4 address in bytes 2..6
    if (b[0] == 0x20 and b[1] == 0x02) {
        return isPrivateIpv4(.{ b[2], b[3], b[4], b[5] });
    }
    // 2001::/32 Teredo: server IPv4 in bytes 4..8, client IPv4 XOR 0xff in the tail
    if (b[0] == 0x20 and b[1] == 0x01 and b[2] == 0 and b[3] == 0) {
        if (isPrivateIpv4(.{ b[4], b[5], b[6], b[7] })) return true;
        return isPrivateIpv4(.{ b[12] ^ 0xff, b[13] ^ 0xff, b[14] ^ 0xff, b[15] ^ 0xff });
    }
    // ISATAP interface id ::/02:00:5efe:a.b.c.d
    const isatap = (b[8] == 0x00 or b[8] == 0x02) and b[9] == 0x00 and b[10] == 0x5e and b[11] == 0xfe;
    if (isatap) return isPrivateIpv4(.{ b[12], b[13], b[14], b[15] });
    // fec0::/10 deprecated site-local
    if (b[0] == 0xfe and (b[1] & 0xc0) == 0xc0) return true;
    // ff00::/8 multicast
    if (b[0] == 0xff) return true;
    return false;
}

fn stripTrailingDots(host: []const u8) []const u8 {
    var h = host;
    while (h.len > 0 and h[h.len - 1] == '.') h = h[0 .. h.len - 1];
    return h;
}

const LeadingZeroMode = enum { octal, decimal };

fn parseLoosePart(part: []const u8, mode: LeadingZeroMode) ?u32 {
    if (part.len == 0) return null;
    if (part.len >= 2 and part[0] == '0' and (part[1] == 'x' or part[1] == 'X')) {
        if (part.len == 2) return null;
        return std.fmt.parseInt(u32, part[2..], 16) catch null;
    }
    if (mode == .octal and part.len >= 2 and part[0] == '0') {
        for (part) |c| {
            if (c < '0' or c > '7') return null;
        }
        return std.fmt.parseInt(u32, part, 8) catch null;
    }
    for (part) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    return std.fmt.parseInt(u32, part, 10) catch null;
}

/// inet_aton-style IPv4: decimal, hex, octal, and 1–4 part forms (`127.1`).
fn parseLooseIpv4(host: []const u8, mode: LeadingZeroMode) ?[4]u8 {
    var parts: [4]u32 = undefined;
    var n: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= host.len) : (i += 1) {
        if (i == host.len or host[i] == '.') {
            if (n >= 4) return null;
            parts[n] = parseLoosePart(host[start..i], mode) orelse return null;
            n += 1;
            start = i + 1;
        }
    }
    if (n == 0) return null;

    var value: u32 = 0;
    switch (n) {
        1 => value = parts[0],
        2 => {
            if (parts[0] > 0xff or parts[1] > 0x00ff_ffff) return null;
            value = (parts[0] << 24) | parts[1];
        },
        3 => {
            if (parts[0] > 0xff or parts[1] > 0xff or parts[2] > 0xffff) return null;
            value = (parts[0] << 24) | (parts[1] << 16) | parts[2];
        },
        4 => {
            if (parts[0] > 0xff or parts[1] > 0xff or parts[2] > 0xff or parts[3] > 0xff) return null;
            value = (parts[0] << 24) | (parts[1] << 16) | (parts[2] << 8) | parts[3];
        },
        else => return null,
    }
    return .{
        @truncate(value >> 24),
        @truncate(value >> 16),
        @truncate(value >> 8),
        @truncate(value),
    };
}

fn looseIpv4IsLiteral(host: []const u8) bool {
    return parseLooseIpv4(host, .octal) != null or parseLooseIpv4(host, .decimal) != null;
}

/// Fail closed: a leading-zero quad is private if *either* the octal or the
/// decimal interpretation is private. macOS `getaddrinfo("0127.0.0.1")`
/// resolves to 127.0.0.1; a pure octal parse would call it 87.0.0.1.
fn looseIpv4IsPrivate(host: []const u8) bool {
    if (parseLooseIpv4(host, .octal)) |bytes| {
        if (isPrivateIpv4(bytes)) return true;
    }
    if (parseLooseIpv4(host, .decimal)) |bytes| {
        if (isPrivateIpv4(bytes)) return true;
    }
    return false;
}

fn addressIsPrivate(addr: std.Io.net.IpAddress) bool {
    return switch (addr) {
        .ip4 => |v4| isPrivateIpv4(v4.bytes),
        .ip6 => |v6| isPrivateIpv6(v6.bytes),
    };
}

fn isPrivateOrBlockedHost(host: []const u8) bool {
    const no_zone = stripZoneId(host);
    const canon = stripTrailingDots(no_zone);
    if (canon.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(canon, "localhost")) return true;
    if (canon.len > ".localhost".len and std.ascii.endsWithIgnoreCase(canon, ".localhost")) {
        return true;
    }

    if (looseIpv4IsLiteral(canon)) return looseIpv4IsPrivate(canon);

    if (std.Io.net.IpAddress.parse(canon, 0)) |addr| {
        return addressIsPrivate(addr);
    } else |_| {}

    return false;
}

/// Resolve a hostname and reject the call when any answer is private.
/// Literal IPs are already classified by `validateTarget`.
fn resolveForConnection(io: std.Io, host: []const u8, allow_private_ips: bool, port: u16, prefer_ipv4: bool) !?std.Io.net.IpAddress {
    const no_zone = stripZoneId(host);
    const canon = stripTrailingDots(no_zone);
    if (looseIpv4IsLiteral(canon)) return null;
    if (std.Io.net.IpAddress.parse(canon, port)) |addr| {
        if (!allow_private_ips and addressIsPrivate(addr)) return error.PrivateIpBlocked;
        // An IPv6 literal is already an address, not a DNS name: there is no
        // second resolution to pin, so let std's normal IPv6 path handle it.
        if (prefer_ipv4 and addr == .ip6) return null;
        return addr;
    } else |_| {}

    const name = std.Io.net.HostName.init(canon) catch return error.InvalidUrl;
    var lookup_buffer: [32]std.Io.net.HostName.LookupResult = undefined;
    var lookup_queue: std.Io.Queue(std.Io.net.HostName.LookupResult) = .init(&lookup_buffer);
    var lookup_future = io.async(std.Io.net.HostName.lookup, .{ name, io, &lookup_queue, .{ .port = port } });
    defer lookup_future.cancel(io) catch |err| {
        std.log.debug("[connector] lookup cancel: {s}", .{@errorName(err)});
    };

    var first: ?std.Io.net.IpAddress = null;
    var first_ipv4: ?std.Io.net.IpAddress = null;
    while (lookup_queue.getOne(io)) |dns_result| {
        switch (dns_result) {
            .address => |address| {
                if (!allow_private_ips and addressIsPrivate(address)) return error.PrivateIpBlocked;
                if (first == null) first = address;
                if (first_ipv4 == null and address == .ip4) first_ipv4 = address;
            },
            .canonical_name => {},
        }
    } else |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Closed => try lookup_future.await(io),
    }
    const chosen: ?std.Io.net.IpAddress = if (prefer_ipv4) (first_ipv4 orelse first) else first;
    return chosen orelse error.HostNotAllowed;
}

// ─────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────

test "validateTarget: empty allowed_hosts fails closed" {
    const cfg = ConnectorConfig{
        .name = "erp",
        .base_url = "https://erp.example.com/api",
        .allowed_hosts = &.{},
    };
    try std.testing.expectError(
        error.HostNotAllowed,
        ExternalConnector.validateTarget(cfg, "https://erp.example.com/api/orders"),
    );
}

test "validateTarget: allows listed public host (case-insensitive) and rejects unlisted host" {
    const cfg = ConnectorConfig{
        .name = "erp",
        .base_url = "https://erp.example.com/api",
        .allowed_hosts = &.{"erp.example.com"},
    };
    try ExternalConnector.validateTarget(cfg, "https://ERP.EXAMPLE.COM:443/api/orders");
    try std.testing.expectError(
        error.HostNotAllowed,
        ExternalConnector.validateTarget(cfg, "https://evil.example.com/api/orders"),
    );
}

test "validateTarget: blocks loose IPv4 forms and trailing-dot loopback names" {
    const blocked = [_]struct { host: []const u8, url: []const u8 }{
        .{ .host = "2130706433", .url = "http://2130706433/" },
        .{ .host = "0x7f000001", .url = "http://0x7f000001/" },
        .{ .host = "127.1", .url = "http://127.1/" },
        .{ .host = "0x7f.0.0.1", .url = "http://0x7f.0.0.1/" },
        .{ .host = "0x7f.1", .url = "http://0x7f.1/" },
        .{ .host = "0177.0.0.1", .url = "http://0177.0.0.1/" },
        .{ .host = "0127.0.0.1", .url = "http://0127.0.0.1/" },
        .{ .host = "010.0.0.1", .url = "http://010.0.0.1/" },
        .{ .host = "localhost.", .url = "http://localhost./" },
        .{ .host = "127.0.0.1.", .url = "http://127.0.0.1./" },
        .{ .host = "%31%32%37%2e%30%2e%30%2e%31", .url = "http://%31%32%37%2e%30%2e%30%2e%31/" },
    };
    for (blocked) |entry| {
        const allow = [_][]const u8{entry.host};
        const cfg = ConnectorConfig{
            .name = "ssrf-loose",
            .base_url = entry.url,
            .allowed_hosts = &allow,
            .allow_private_ips = false,
        };
        try std.testing.expectError(
            error.PrivateIpBlocked,
            ExternalConnector.validateTarget(cfg, entry.url),
        );
    }
}

test "validateTarget: blocks loopback, RFC1918, cloud metadata, and IPv6 private addresses" {
    const blocked_urls = [_]struct { host: []const u8, url: []const u8 }{
        .{ .host = "127.0.0.1", .url = "http://127.0.0.1:8080/internal" },
        .{ .host = "localhost", .url = "http://localhost:8080/internal" },
        .{ .host = "169.254.169.254", .url = "http://169.254.169.254/latest/meta-data/" },
        .{ .host = "10.0.0.5", .url = "http://10.0.0.5/api" },
        .{ .host = "172.16.0.1", .url = "http://172.16.0.1/api" },
        .{ .host = "192.168.1.1", .url = "http://192.168.1.1/api" },
        .{ .host = "0.0.0.0", .url = "http://0.0.0.0/api" },
        .{ .host = "::1", .url = "http://[::1]:8080/api" },
        .{ .host = "fe80::1", .url = "http://[fe80::1]/api" },
        .{ .host = "fd00::1", .url = "http://[fd00::1]/api" },
        .{ .host = "::ffff:169.254.169.254", .url = "http://[::ffff:169.254.169.254]/latest" },
        .{ .host = "::127.0.0.1", .url = "http://[::127.0.0.1]/internal" },
        .{ .host = "64:ff9b::7f00:1", .url = "http://[64:ff9b::7f00:1]/internal" },
        .{ .host = "2002:7f00:1::", .url = "http://[2002:7f00:1::]/internal" },
        .{ .host = "fe80::1%lo0", .url = "http://[fe80::1%lo0]/internal" },
        .{ .host = "::ffff:0:127.0.0.1", .url = "http://[::ffff:0:127.0.0.1]/internal" },
        .{ .host = "::ffff:0:169.254.169.254", .url = "http://[::ffff:0:169.254.169.254]/latest" },
        .{ .host = "64:ff9b:1::7f00:1", .url = "http://[64:ff9b:1::7f00:1]/internal" },
        .{ .host = "2001:0:4136:e378:8000:63bf:80ff:fffe", .url = "http://[2001:0:4136:e378:8000:63bf:80ff:fffe]/internal" },
        .{ .host = "::5efe:127.0.0.1", .url = "http://[::5efe:127.0.0.1]/internal" },
        .{ .host = "fec0::1", .url = "http://[fec0::1]/internal" },
        .{ .host = "224.0.0.1", .url = "http://224.0.0.1/internal" },
        .{ .host = "239.255.255.250", .url = "http://239.255.255.250/internal" },
        .{ .host = "240.0.0.1", .url = "http://240.0.0.1/internal" },
        .{ .host = "255.255.255.255", .url = "http://255.255.255.255/internal" },
        .{ .host = "192.0.2.1", .url = "http://192.0.2.1/internal" },
    };

    for (blocked_urls) |entry| {
        const allow = [_][]const u8{entry.host};
        const cfg = ConnectorConfig{
            .name = "ssrf-test",
            .base_url = entry.url,
            .allowed_hosts = &allow,
            .allow_private_ips = false,
        };
        try std.testing.expectError(
            error.PrivateIpBlocked,
            ExternalConnector.validateTarget(cfg, entry.url),
        );
    }
}

test "ExternalConnector: rejects path-based host hijacking, userinfo, and CRLF injection" {
    const allocator = std.testing.allocator;
    const cfg = ConnectorConfig{
        .name = "erp",
        .base_url = "https://erp.example.com/v1",
        .allowed_hosts = &.{"erp.example.com"},
    };

    // URL-level userinfo & CRLF & scheme checks
    try std.testing.expectError(
        error.InvalidUrl,
        ExternalConnector.validateTarget(cfg, "https://user@erp.example.com/v1/orders"),
    );
    try std.testing.expectError(
        error.InvalidUrl,
        ExternalConnector.validateTarget(cfg, "https://erp.example.com/v1/orders\r\nX-Injected: 1"),
    );
    try std.testing.expectError(
        error.UnsupportedScheme,
        ExternalConnector.validateTarget(cfg, "file:///etc/passwd"),
    );

    // Path-level host hijacking via call()
    var conn = try ExternalConnector.init(allocator, std.testing.io, cfg);
    defer conn.deinit();

    try std.testing.expectError(
        error.InvalidPath,
        conn.call(allocator, "GET", "//evil.com/x", null, null),
    );
    try std.testing.expectError(
        error.InvalidPath,
        conn.call(allocator, "GET", "https://evil.com/x", null, null),
    );
    try std.testing.expectError(
        error.InvalidPath,
        conn.call(allocator, "GET", "/orders\r\nHost: evil.com", null, null),
    );
    try std.testing.expectError(
        error.InvalidPath,
        conn.call(allocator, "GET", "/../admin", null, null),
    );
    try std.testing.expectError(
        error.InvalidPath,
        conn.call(allocator, "GET", "orders/../../secret", null, null),
    );
    try std.testing.expectError(
        error.InvalidPath,
        conn.call(allocator, "GET", "/%2e%2e/admin", null, null),
    );
    try std.testing.expectError(
        error.InvalidPath,
        conn.call(allocator, "GET", "/orders/%2e%2e/secret", null, null),
    );
    try std.testing.expectError(
        error.InvalidPath,
        conn.call(allocator, "GET", "/%2e%2e%2fadmin", null, null),
    );
    try std.testing.expectError(
        error.InvalidPath,
        conn.call(allocator, "GET", "/orders/%2e%2e%2fsecret", null, null),
    );
    try std.testing.expectError(
        error.InvalidHeader,
        conn.call(allocator, "GET", "/orders", null, "key-1\r\nX-Bad: 1"),
    );
    try std.testing.expectError(
        error.InvalidMethod,
        conn.call(allocator, "FOO", "/orders", null, null),
    );
}

test "ExternalConnector: auth header and value must both be set" {
    const allocator = std.testing.allocator;
    var conn = try ExternalConnector.init(allocator, std.testing.io, .{
        .name = "erp",
        .base_url = "https://erp.example.com/v1",
        .allowed_hosts = &.{"erp.example.com"},
        .auth_header = "Authorization",
    });
    defer conn.deinit();
    try std.testing.expectError(
        error.InvalidHeader,
        conn.call(allocator, "GET", "/orders", null, null),
    );
}

test "ExternalConnector.call rejects 0127.0.0.1 before dial" {
    const allocator = std.testing.allocator;
    var conn = try ExternalConnector.init(allocator, std.testing.io, .{
        .name = "ssrf-loose-call",
        .base_url = "http://0127.0.0.1/",
        .allowed_hosts = &.{"0127.0.0.1"},
        .allow_private_ips = false,
    });
    defer conn.deinit();
    try std.testing.expectError(
        error.PrivateIpBlocked,
        conn.call(allocator, "GET", "/", null, null),
    );
}

test "ExternalConnector.call resolves a public hostname" {
    const allocator = std.testing.allocator;
    if (!@import("../test/NetworkProbe.zig").available()) return error.SkipZigTest;
    var conn = try ExternalConnector.init(allocator, std.testing.io, .{
        .name = "public-host",
        .base_url = "http://example.com/",
        .allowed_hosts = &.{"example.com"},
        .timeout_ms = 10_000,
    });
    defer conn.deinit();
    var resp = try conn.call(allocator, "GET", "/", null, null);
    defer resp.deinit(allocator);
    try std.testing.expect(resp.status_code >= 200 and resp.status_code < 400);
}

test "ExternalConnector.call pins an HTTPS hostname after validation" {
    const allocator = std.testing.allocator;
    if (!@import("../test/NetworkProbe.zig").available()) return error.SkipZigTest;
    var conn = try ExternalConnector.init(allocator, std.testing.io, .{
        .name = "public-https",
        .base_url = "https://example.com/",
        .allowed_hosts = &.{"example.com"},
        .timeout_ms = 10_000,
    });
    defer conn.deinit();
    var resp = try conn.call(allocator, "GET", "/", null, null);
    defer resp.deinit(allocator);
    try std.testing.expect(resp.status_code >= 200 and resp.status_code < 400);
}

test "ExternalConnector: end-to-end loopback call sends auth and Idempotency-Key headers" {
    const allocator = std.testing.allocator;
    if (!@import("../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    const server_addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try server_addr.listen(std.testing.io, .{ .reuse_address = true });
    defer server.deinit(std.testing.io);
    const port = server.socket.address.getPort();

    const Capture = struct {
        server: *std.Io.net.Server,
        saw_auth: std.atomic.Value(bool) = .init(false),
        saw_idem: std.atomic.Value(bool) = .init(false),

        fn run(ctx: *@This()) void {
            const accepted = ctx.server.accept(std.testing.io) catch return;
            defer accepted.close(std.testing.io);
            var buf: [4096]u8 = undefined;
            var fds = [_]std.posix.pollfd{.{
                .fd = accepted.socket.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            _ = std.posix.poll(&fds, 3000) catch return;
            if (fds[0].revents == 0) return;
            const n = std.posix.read(accepted.socket.handle, &buf) catch return;
            const req_bytes = buf[0..n];
            if (std.mem.indexOf(u8, req_bytes, "Authorization: Bearer fde-token-99") != null) {
                ctx.saw_auth.store(true, .release);
            }
            if (std.mem.indexOf(u8, req_bytes, "Idempotency-Key: idem-abc-123") != null) {
                ctx.saw_idem.store(true, .release);
            }
            const body = "{\"status\":\"accepted\",\"order_id\":77}";
            var hbuf: [512]u8 = undefined;
            const resp = std.fmt.bufPrint(
                &hbuf,
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                .{ body.len, body },
            ) catch return;
            _ = std.posix.system.write(accepted.socket.handle, resp.ptr, resp.len);
        }
    };

    var cap = Capture{ .server = &server };
    const th = try std.Thread.spawn(.{}, Capture.run, .{&cap});
    defer th.join();

    var url_buf: [128]u8 = undefined;
    const base_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/api/v1", .{port});

    var cb = try CircuitBreaker.init(allocator, "erp-test", .{
        .failure_threshold = 2,
        .success_threshold = 1,
        .timeout_seconds = 30,
        .half_open_max_calls = 2,
    });
    defer cb.deinit();

    var conn = try ExternalConnector.init(allocator, std.testing.io, .{
        .name = "local-erp",
        .base_url = base_url,
        .allowed_hosts = &.{"127.0.0.1"},
        .allow_private_ips = true,
        .auth_header = "Authorization",
        .auth_value = "Bearer fde-token-99",
        .circuit_breaker = &cb,
    });
    defer conn.deinit();

    var resp = try conn.call(
        allocator,
        "POST",
        "/orders",
        "{\"sku\":\"A1\"}",
        "idem-abc-123",
    );
    defer resp.deinit(allocator);

    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expectEqualStrings("{\"status\":\"accepted\",\"order_id\":77}", resp.body);
    try std.testing.expect(cap.saw_auth.load(.acquire));
    try std.testing.expect(cap.saw_idem.load(.acquire));
    try std.testing.expectEqual(CircuitBreaker.State.CLOSED, cb.getState());
}

test "ExternalConnector.call enforces an end-to-end deadline when the server never responds" {
    const allocator = std.testing.allocator;
    if (!@import("../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    const server_addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try server_addr.listen(std.testing.io, .{ .reuse_address = true });
    defer server.deinit(std.testing.io);
    const port = server.socket.address.getPort();

    var url_buf: [128]u8 = undefined;
    const base_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{port});
    var conn = try ExternalConnector.init(allocator, std.testing.io, .{
        .name = "unresponsive-server",
        .base_url = base_url,
        .allowed_hosts = &.{"127.0.0.1"},
        .allow_private_ips = true,
        .timeout_ms = 100,
    });
    defer conn.deinit();

    const Time = @import("../core/Time.zig");
    const started_ms = Time.monotonicNowMilliseconds();
    try std.testing.expectError(error.Timeout, conn.call(allocator, "GET", "/", null, null));
    const elapsed_ms = Time.monotonicNowMilliseconds() - started_ms;
    try std.testing.expect(elapsed_ms < 2_000);
}
