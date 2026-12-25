const std = @import("std");
const crypto = std.crypto;
const Time = @import("../core/Time.zig");
const types = @import("../http/types.zig");
const JwksKeyRing = @import("JwksKeyRing.zig").JwksKeyRing;
const PasswordEncoder = @import("PasswordEncoder.zig").PasswordEncoder;
const SlidingWindowRateLimiter = @import("../resilience/RateLimiter.zig").SlidingWindowRateLimiter;
const SpinLock = @import("../core/SpinLock.zig").SpinLock;

/// Security module - provides authentication, authorization and encryption
pub const SecurityModule = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    jwt_secret: []const u8,
    token_expiry_seconds: i64,
    io: ?std.Io = null,
    /// Optional multi-key ring for zero-downtime secret rotation. When set,
    /// tokens are signed with the primary key (`kid` in the header) and
    /// verified against whichever key the token names — so an old key can stay
    /// valid during the rollout window. Must outlive the module.
    keyring: ?*JwksKeyRing = null,

    /// `verifyPassword`'s error set — identical to `PasswordEncoder.PasswordError`
    /// so an app can handle both verifiers with one `switch`.
    pub const PasswordError = PasswordEncoder.PasswordError;

    pub fn init(allocator: std.mem.Allocator, jwt_secret: []const u8, token_expiry_seconds: i64) Self {
        return .{
            .allocator = allocator,
            .jwt_secret = jwt_secret,
            .token_expiry_seconds = token_expiry_seconds,
            .io = null,
        };
    }

    pub fn initWithIo(allocator: std.mem.Allocator, jwt_secret: []const u8, token_expiry_seconds: i64, io: std.Io) Self {
        return .{
            .allocator = allocator,
            .jwt_secret = jwt_secret,
            .token_expiry_seconds = token_expiry_seconds,
            .io = io,
        };
    }

    /// Wall clock when `io` is set (production); monotonic fallback for unit tests.
    fn nowSeconds(self: *const Self) i64 {
        if (self.io) |io| return Time.wallClockSeconds(io);
        return Time.monotonicNowSeconds();
    }

    /// Parse Bearer token from Authorization header (case-sensitive prefix per RFC 6750).
    pub fn extractBearerToken(auth_header: []const u8) ?[]const u8 {
        const prefix = "Bearer ";
        if (std.mem.startsWith(u8, auth_header, prefix)) return auth_header[prefix.len..];
        return null;
    }

    pub fn deinit(self: *Self) void {
        self.* = undefined;
    }

    /// JWT Token structure
    pub const JwtToken = struct {
        header: JwtHeader,
        payload: JwtPayload,
        signature: []const u8,

        pub const JwtHeader = struct {
            alg: []const u8 = "HS256",
            typ: []const u8 = "JWT",
            kid: ?[]const u8 = null,
        };

        pub const JwtPayload = struct {
            sub: []const u8, // subject (user id)
            iss: []const u8, // issuer
            aud: []const u8, // audience
            exp: i64, // expiration time
            iat: i64, // issued at
            roles: []const []const u8, // user roles
            /// Credential version for server-side revocation (0 = legacy token).
            ver: i64 = 0,
        };

        /// Build the JWT token string (header.payload.signature)
        pub fn toString(self: JwtToken, allocator: std.mem.Allocator) ![]const u8 {
            // Base64 encode header
            const header_json = try std.json.Stringify.valueAlloc(allocator, self.header, .{});
            defer allocator.free(header_json);
            const header_b64 = try base64UrlEncode(allocator, header_json);
            defer allocator.free(header_b64);

            // Base64 encode payload
            const payload_json = try std.json.Stringify.valueAlloc(allocator, self.payload, .{});
            defer allocator.free(payload_json);
            const payload_b64 = try base64UrlEncode(allocator, payload_json);
            defer allocator.free(payload_b64);

            // Create signature base
            const signature_base = try allocator.print("{s}.{s}", .{ header_b64, payload_b64 });
            defer allocator.free(signature_base);

            // Return final token
            return allocator.print("{s}.{s}.{s}", .{ header_b64, payload_b64, self.signature });
        }
    };

    /// Generate a JWT token
    pub fn generateToken(
        self: *Self,
        user_id: []const u8,
        roles: []const []const u8,
    ) ![]const u8 {
        return self.generateTokenWithTenant(user_id, roles, "zmodu-app");
    }

    /// Generate a JWT token with tenant_id as the aud claim
    pub fn generateTokenWithTenant(
        self: *Self,
        user_id: []const u8,
        roles: []const []const u8,
        tenant_id: []const u8,
    ) ![]const u8 {
        return self.generateTokenWithTenantAndVersion(user_id, roles, tenant_id, 0);
    }

    /// Like `generateTokenWithTenant` but carries a credential version so the
    /// application can revoke tokens server-side (bump the user's version).
    pub fn generateTokenWithTenantAndVersion(
        self: *Self,
        user_id: []const u8,
        roles: []const []const u8,
        tenant_id: []const u8,
        ver: i64,
    ) ![]const u8 {
        const now = self.nowSeconds();
        const exp = now +| self.token_expiry_seconds;

        const header = JwtToken.JwtHeader{ .kid = self.signingKid() };
        const payload = JwtToken.JwtPayload{
            .sub = user_id,
            .iss = "zmodu",
            .aud = tenant_id,
            .exp = exp,
            .iat = now,
            .roles = roles,
            .ver = ver,
        };

        // Create signature base
        const header_json = try std.json.Stringify.valueAlloc(self.allocator, header, .{});
        defer self.allocator.free(header_json);
        const header_b64 = try base64UrlEncode(self.allocator, header_json);
        defer self.allocator.free(header_b64);

        const payload_json = try std.json.Stringify.valueAlloc(self.allocator, payload, .{});
        defer self.allocator.free(payload_json);
        const payload_b64 = try base64UrlEncode(self.allocator, payload_json);
        defer self.allocator.free(payload_b64);

        const signature_base = try self.allocator.print("{s}.{s}", .{ header_b64, payload_b64 });
        defer self.allocator.free(signature_base);

        // Generate signature using HMAC-SHA256 (primary key when a keyring is set)
        const signature = try self.signWith(signature_base, self.signingSecret());
        defer self.allocator.free(signature);

        // Build the token string directly, avoiding an intermediate struct
        return self.allocator.print("{s}.{s}.{s}", .{ header_b64, payload_b64, signature });
    }

    /// Enable key rotation. Keys live in `ring` (primary signs, all verify).
    pub fn setKeyring(self: *Self, ring: *JwksKeyRing) void {
        self.keyring = ring;
    }

    /// kid that new tokens carry (null without a keyring).
    pub fn signingKid(self: *const Self) ?[]const u8 {
        const ring = self.keyring orelse return null;
        const primary = ring.getPrimaryKey() orelse return null;
        return primary.kid;
    }

    fn signingSecret(self: *const Self) []const u8 {
        const ring = self.keyring orelse return self.jwt_secret;
        const primary = ring.getPrimaryKey() orelse return self.jwt_secret;
        return primary.secret;
    }

    const ParsedJwtHeader = struct {
        alg: []const u8,
        kid: ?[]const u8 = null,
    };

    /// Verification secret for a token: the key its `kid` names, falling back
    /// to the module secret only for tokens that carry no `kid` at all (issued
    /// before rotation). A `kid` that is empty, names no key we hold, or arrives
    /// without a keyring is rejected rather than silently checked against the
    /// default secret — an empty `"kid":""` used to select that default.
    fn verificationSecret(self: *const Self, kid_opt: ?[]const u8) ![]const u8 {
        const kid = kid_opt orelse return self.jwt_secret;
        if (kid.len == 0) return error.UnknownKeyId;
        const ring = self.keyring orelse return error.UnknownKeyId;
        const key = ring.getKey(kid) orelse return error.UnknownKeyId;
        return key.secret;
    }

    pub fn verifyToken(self: *Self, token_string: []const u8) !JwtToken.JwtPayload {
        // Split token (must be exactly 3 parts: header.payload.signature)
        var parts = std.mem.splitSequence(u8, token_string, ".");
        const header_b64 = parts.next() orelse return error.InvalidToken;
        const payload_b64 = parts.next() orelse return error.InvalidToken;
        const signature = parts.next() orelse return error.InvalidToken;
        if (parts.next() != null) return error.InvalidToken;

        // Parse JWT header strictly as JSON (prevents alg confusion attacks such
        // as `{"alg":"none","typ":"HS256"}` bypassing substring checks).
        const header_json = try base64UrlDecode(self.allocator, header_b64);
        defer self.allocator.free(header_json);
        const parsed_header = std.json.parseFromSlice(
            ParsedJwtHeader,
            self.allocator,
            header_json,
            .{ .ignore_unknown_fields = true },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidToken,
        };
        defer parsed_header.deinit();

        if (!std.mem.eql(u8, parsed_header.value.alg, "HS256")) {
            return error.UnsupportedAlgorithm;
        }

        // Verify signature
        const signature_base = try self.allocator.print("{s}.{s}", .{ header_b64, payload_b64 });
        defer self.allocator.free(signature_base);

        const verify_secret = try self.verificationSecret(parsed_header.value.kid);
        const expected_signature = try self.signWith(signature_base, verify_secret);
        defer self.allocator.free(expected_signature);

        // Constant-time comparison to prevent timing side-channel
        if (signature.len != expected_signature.len or
            !timingSafeSliceEql(signature, expected_signature))
        {
            return error.InvalidSignature;
        }

        // Decode payload
        const payload_json = try base64UrlDecode(self.allocator, payload_b64);
        defer self.allocator.free(payload_json);

        const parsed = try std.json.parseFromSlice(JwtToken.JwtPayload, self.allocator, payload_json, .{});
        defer parsed.deinit();

        // Check expiration
        const now = self.nowSeconds();
        if (now > parsed.value.exp) {
            return error.TokenExpired;
        }

        // Copy to owned memory so caller doesn't depend on parsed lifetime
        var roles = try self.allocator.alloc([]const u8, parsed.value.roles.len);
        errdefer self.allocator.free(roles);
        var copied_roles: usize = 0;
        errdefer for (roles[0..copied_roles]) |role| self.allocator.free(role);
        for (parsed.value.roles, 0..) |role, i| {
            roles[i] = try self.allocator.dupe(u8, role);
            copied_roles += 1;
        }

        // Same shape as the role copies above, and for the same reason: the
        // struct literal's fields are allocated left to right, so a failure on
        // `.iss` used to strand the `.sub` copy (and a failure on `.aud` used to
        // strand both) — the caller never receives the payload, so nobody can
        // free it. Hoist each copy and give it its own `errdefer`.
        const sub = try self.allocator.dupe(u8, parsed.value.sub);
        errdefer self.allocator.free(sub);
        const iss = try self.allocator.dupe(u8, parsed.value.iss);
        errdefer self.allocator.free(iss);
        const aud = try self.allocator.dupe(u8, parsed.value.aud);
        errdefer self.allocator.free(aud);

        return JwtToken.JwtPayload{
            .sub = sub,
            .iss = iss,
            .aud = aud,
            .exp = parsed.value.exp,
            .iat = parsed.value.iat,
            .roles = roles,
            .ver = parsed.value.ver,
        };
    }

    pub fn freePayload(self: *Self, payload: JwtToken.JwtPayload) void {
        self.allocator.free(payload.sub);
        self.allocator.free(payload.iss);
        self.allocator.free(payload.aud);
        for (payload.roles) |role| {
            self.allocator.free(role);
        }
        self.allocator.free(payload.roles);
    }

    /// HMAC-SHA256 signature
    fn sign(self: *Self, data: []const u8) ![]const u8 {
        return self.signWith(data, self.jwt_secret);
    }

    fn signWith(self: *Self, data: []const u8, secret: []const u8) ![]const u8 {
        // HMAC keyed with the empty string is public knowledge: anyone can mint a
        // token that verifies against it. Refuse to sign or verify with it — an
        // empty `jwt_secret` is a configuration fault, not a usable key.
        if (secret.len == 0) return error.EmptySigningSecret;
        var hmac = crypto.auth.hmac.sha2.HmacSha256.init(secret);
        hmac.update(data);
        // SAFETY: Buffer is immediately filled by hmac.final() before use
        var result: [32]u8 = undefined;
        hmac.final(&result);
        return try base64UrlEncode(self.allocator, &result);
    }

    pub fn hashPassword(self: *Self, password: []const u8) ![]const u8 {
        // The salt must come from the OS entropy source. A module built with
        // `init` (no `io`) has no entropy source at all, so hashing is
        // refused rather than done with a predictable salt.
        const io = self.io orelse return error.EntropyUnavailable;
        var salt: [16]u8 = undefined;
        defer std.crypto.secureZero(u8, &salt);
        try std.Io.randomSecure(io, &salt);

        // SAFETY: Buffer is immediately filled by pbkdf2() before use.
        // The length is the one `verifyPassword` accepts — writing a different
        // one here would make every stored hash unverifiable.
        var derived_key: [PasswordEncoder.derived_key_len]u8 = undefined;
        defer std.crypto.secureZero(u8, &derived_key);
        try crypto.pwhash.pbkdf2(
            &derived_key,
            password,
            &salt,
            100000, // iterations (OWASP 2021: 120k minimum; 100k close enough, fast on ARM64)
            crypto.auth.hmac.sha2.HmacSha256,
        );

        // Format: $pbkdf2$iterations$salt$hash
        const salt_b64 = try base64Encode(self.allocator, &salt);
        defer self.allocator.free(salt_b64);
        const hash_b64 = try base64Encode(self.allocator, &derived_key);
        defer self.allocator.free(hash_b64);

        return self.allocator.print("$pbkdf2$100000${s}${s}", .{ salt_b64, hash_b64 });
    }

    /// Verify password.
    ///
    /// `false` is a genuine mismatch; an error means **we** could not check the
    /// credential (the stored record is unusable, or the process is out of
    /// memory). Never render an error as 401 "bad credentials" — that turns an
    /// operational fault into an invisible wrong-password rate.
    pub fn verifyPassword(self: *Self, password: []const u8, hash: []const u8) PasswordError!bool {
        // Parse hash: $pbkdf2$<iterations>$<salt>$<hash>
        if (!std.mem.startsWith(u8, hash, "$")) return error.MalformedStoredHash;
        var parts = std.mem.splitSequence(u8, hash, "$");
        _ = parts.next(); // empty leading segment before '$'
        const algo = parts.next() orelse return error.MalformedStoredHash;
        if (!std.mem.eql(u8, algo, "pbkdf2")) return error.MalformedStoredHash;
        const iter_str = parts.next() orelse return error.MalformedStoredHash;
        const iterations = std.fmt.parseInt(u32, iter_str, 10) catch return error.MalformedStoredHash;
        const salt_b64 = parts.next() orelse return error.MalformedStoredHash;
        const expected_hash_b64 = parts.next() orelse return error.MalformedStoredHash;
        if (parts.next() != null) return error.MalformedStoredHash;

        // Decode the stored digest instead of re-encoding the derived key: the
        // comparison then needs no allocation after the PBKDF2 work, and a
        // stored value that is not a digest is reported as a corrupt record
        // rather than compared as text and answered "wrong password".
        const salt = try decodeStoredField(self.allocator, salt_b64);
        defer self.allocator.free(salt);

        const expected_hash = try decodeStoredField(self.allocator, expected_hash_b64);
        defer self.allocator.free(expected_hash);

        if (expected_hash.len != PasswordEncoder.derived_key_len) return error.MalformedStoredHash;

        // SAFETY: Buffer is immediately filled by pbkdf2() before use
        var derived_key: [PasswordEncoder.derived_key_len]u8 = undefined;
        defer std.crypto.secureZero(u8, &derived_key);
        crypto.pwhash.pbkdf2(
            &derived_key,
            password,
            salt,
            iterations,
            crypto.auth.hmac.sha2.HmacSha256,
        ) catch |err| switch (err) {
            // rounds < 1: the stored parameters are corrupt, not the password.
            error.WeakParameters, error.OutputTooLong => return error.MalformedStoredHash,
        };

        // Constant-time comparison to prevent timing side-channel
        return timingSafeSliceEql(&derived_key, expected_hash[0..PasswordEncoder.derived_key_len]);
    }

    /// Check whether the payload carries the given role
    pub fn hasRole(payload: JwtToken.JwtPayload, role: []const u8) bool {
        for (payload.roles) |r| {
            if (std.mem.eql(u8, r, role)) {
                return true;
            }
        }
        return false;
    }

    /// Check whether the payload carries any of the given roles
    pub fn hasAnyRole(payload: JwtToken.JwtPayload, roles: []const []const u8) bool {
        for (roles) |role| {
            if (hasRole(payload, role)) {
                return true;
            }
        }
        return false;
    }

    /// Check whether the payload carries all of the given roles
    pub fn hasAllRoles(payload: JwtToken.JwtPayload, roles: []const []const u8) bool {
        for (roles) |role| {
            if (!hasRole(payload, role)) {
                return false;
            }
        }
        return true;
    }
};

/// Derives the client key an auth attempt is counted against. Writes into
/// `scratch` when it needs storage; the returned slice is valid for the request.
/// `null` puts the request in one shared bucket.
pub const AuthClientKeyFn = *const fn (ctx: *types.Context, scratch: []u8) ?[]const u8;

/// Default key: the TCP peer address when the transport exposes one (HTTP/1.1
/// fiber path). HTTP/2 and reactor dispatch carry no peer address on the
/// `Context`, so those requests share one bucket — pass a key function there.
pub fn peerAddressKey(ctx: *types.Context, scratch: []u8) ?[]const u8 {
    const stream = ctx.stream orelse return null;
    switch (stream.socket.address) {
        .ip4 => |a| {
            scratch[0] = 4;
            @memcpy(scratch[1..5], &a.bytes);
            return scratch[0..5];
        },
        .ip6 => |a| {
            scratch[0] = 6;
            @memcpy(scratch[1..17], &a.bytes);
            return scratch[0..17];
        },
    }
}

/// Per-client sliding-window counters behind `authRateLimitMiddleware`.
///
/// Each client gets an exact window (`SlidingWindowRateLimiter`): at most
/// `max_attempts` accepted in any `window_seconds` interval. The earlier
/// token-bucket used `ceil(max/window)` refill tokens per second on top of the
/// burst, which admitted `max + window * refill` attempts per window (5 per 60s
/// allowed about 65) and was one global bucket, so a single client could lock
/// every other client out.
const AuthAttemptLimits = struct {
    /// Upper bound on tracked clients. At the cap, idle clients (empty window)
    /// are reclaimed first; if every tracked client is still active, a new
    /// client is refused rather than given an untracked budget.
    const max_clients: usize = 65_536;

    allocator: std.mem.Allocator,
    max_attempts: u32,
    window_seconds: u32,
    guard: SpinLock = .{},
    clients: std.StringHashMap(*SlidingWindowRateLimiter),

    const Verdict = enum { allowed, limited };

    fn init(allocator: std.mem.Allocator, max_attempts: u32, window_seconds: u32) AuthAttemptLimits {
        return .{
            .allocator = allocator,
            .max_attempts = max_attempts,
            .window_seconds = window_seconds,
            .clients = std.StringHashMap(*SlidingWindowRateLimiter).init(allocator),
        };
    }

    fn deinit(self: *AuthAttemptLimits) void {
        var it = self.clients.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.clients.deinit();
        self.* = undefined;
    }

    /// Records one attempt by `client`. Allocation failure is returned to the
    /// caller, which turns it into a failed request — never an admitted one.
    fn tryAcquire(self: *AuthAttemptLimits, client: []const u8) !Verdict {
        self.guard.lock();
        defer self.guard.unlock();

        if (self.clients.get(client)) |lim| {
            return if (lim.tryAcquire()) .allowed else .limited;
        }
        if (self.clients.count() >= max_clients and !self.pruneIdleLocked()) return .limited;

        const key = try self.allocator.dupe(u8, client);
        errdefer self.allocator.free(key);
        const lim = try self.allocator.create(SlidingWindowRateLimiter);
        errdefer self.allocator.destroy(lim);
        lim.* = try SlidingWindowRateLimiter.init(self.allocator, "auth_attempts", self.window_seconds, self.max_attempts);
        errdefer lim.deinit();
        try self.clients.put(key, lim);
        return if (lim.tryAcquire()) .allowed else .limited;
    }

    /// Caller holds the guard. Drops one client whose window is empty; such a
    /// client carries no budget that a fresh entry would not also have.
    fn pruneIdleLocked(self: *AuthAttemptLimits) bool {
        var it = self.clients.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.*.currentCount() != 0) continue;
            const doomed = self.clients.fetchRemove(entry.key_ptr.*) orelse return false;
            self.allocator.free(doomed.key);
            doomed.value.deinit();
            self.allocator.destroy(doomed.value);
            return true;
        }
        return false;
    }
};

/// State behind the middleware: the limits, how a request names its client, and
/// the advertised `Retry-After` text.
const AuthRateLimitState = struct {
    limits: AuthAttemptLimits,
    key_fn: AuthClientKeyFn,
    retry_after: []const u8,
};

/// Rate-limited auth middleware — prevents brute-force attacks.
///
/// Allows `max_attempts` requests per client in any `window_seconds` window
/// (exact sliding window), keyed by the TCP peer address. Returns 429 on excess.
/// Use `authRateLimitKeyedMiddleware` to key by something else (for example a
/// username, or a client IP taken from a trusted proxy header).
///
/// The rejection is answered through the `Context` response channel
/// (`status_code` + `response_headers` + `response_body`, i.e. `ctx.sendError`),
/// never by writing to `ctx.stream` directly: `ctx.stream` is the HTTP/1.1
/// socket handle and is `null` on the HTTP/2 adapter by construction (that
/// adapter has no mid-response channel — see `Server.http2RouterSiteHandler`),
/// so a raw write there is a null dereference on H2 *and* mis-framed on H1 (the
/// body bytes reach the socket ahead of the status line). Going through the
/// Context lets each transport write the response it owns: `writeResponse` on
/// H1, the `SiteResponse` on H2.
///
/// `Retry-After` carries the configured window length in seconds. It reaches
/// **both** transports: the H2 `SiteResponse` channel carries every response
/// header the handler set, not just `content-type`.
///
/// `allocator` owns the limiter state, which lives for the process (the returned
/// `Middleware` carries it as `user_data`; nothing frees it).
pub fn authRateLimitMiddleware(
    allocator: std.mem.Allocator,
    max_attempts: u32,
    window_seconds: u32,
) !types.Middleware {
    return authRateLimitKeyedMiddleware(allocator, max_attempts, window_seconds, peerAddressKey);
}

/// `authRateLimitMiddleware` with a caller-chosen client key.
pub fn authRateLimitKeyedMiddleware(
    allocator: std.mem.Allocator,
    max_attempts: u32,
    window_seconds: u32,
    key_fn: AuthClientKeyFn,
) !types.Middleware {
    if (max_attempts == 0 or window_seconds == 0) return error.InvalidArgument;
    const state = try allocator.create(AuthRateLimitState);
    errdefer allocator.destroy(state);
    const retry_after = try allocator.print("{d}", .{window_seconds});
    errdefer allocator.free(retry_after);
    state.* = .{
        .limits = AuthAttemptLimits.init(allocator, max_attempts, window_seconds),
        .key_fn = key_fn,
        .retry_after = retry_after,
    };
    const S = struct {
        fn handler(ctx: *types.Context, next: types.HandlerFn, user_data: ?*anyopaque) anyerror!void {
            const st: *AuthRateLimitState = @ptrCast(@alignCast(user_data orelse return error.InternalError));
            var scratch: [32]u8 = undefined;
            const client = st.key_fn(ctx, &scratch) orelse "";
            if (try st.limits.tryAcquire(client) == .limited) {
                ctx.setHeader("Retry-After", st.retry_after) catch |err| std.log.err("[RateLimit] setHeader failed: {}", .{err});
                try ctx.sendError(429, "Too many requests. Try again later.");
                return;
            }
            try next(ctx);
        }
    };
    return .{ .func = S.handler, .user_data = @ptrCast(state) };
}

/// Constant-time slice comparison (Zig 0.16 `timing_safe.eql` only accepts arrays/vectors)
fn timingSafeSliceEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var acc: u8 = 0;
    for (a, 0..) |x, i| {
        acc |= x ^ b[i];
    }
    const s: u4 = @intCast(@typeInfo(u8).int.bits);
    const extended: u16 = @as(u8, @bitCast(acc));
    return @as(bool, @bitCast(@as(u1, @truncate((extended -% 1) >> s))));
}

/// Base64 URL encoding per RFC 7515 (JWT alphabet `-`/`_`, no padding).
fn base64UrlEncode(allocator: std.mem.Allocator, data: []const u8) ![]const u8 {
    const enc = std.base64.url_safe_no_pad.Encoder;
    const out = try allocator.alloc(u8, enc.calcSize(data.len));
    _ = enc.encode(out, data);
    return out;
}

/// Base64 URL decoding per RFC 7515. Padding is *rejected* — JWT segments never
/// carry `=`; input that the old hand-rolled version tolerated now fails with
/// `error.InvalidEncoding` (stricter, and RFC-correct).
fn base64UrlDecode(allocator: std.mem.Allocator, data: []const u8) ![]const u8 {
    const dec = std.base64.url_safe_no_pad.Decoder;
    const out = try allocator.alloc(u8, dec.calcSizeForSlice(data) catch return error.InvalidEncoding);
    // A failed decode must not leak its buffer — see the test pair below.
    errdefer allocator.free(out);
    dec.decode(out, data) catch return error.InvalidEncoding;
    return out;
}

// A failed `decode` must not leak its buffer. `calcSizeForSlice` accepts this
// length and `decode` rejects the `*`, so the allocation above is live when the
// error is returned — the `errdefer` is what frees it.
//
// This class is invisible to unit tests that use one allocator for both the
// decode and the check: only an allocator that *reports* leaks at the end of the
// test sees it. Before the `errdefer` these two tests fail with
// `error.MemoryLeakDetected`, and a real caller (an invalid token's header or
// payload segment on every failed verification) leaks a small block per attempt.
// (Reported by a downstream project whose shutdown-leak gate caught it in
// production; they are carrying an explicit exemption until this lands.)
test "a base64 decode failure frees its buffer (standard)" {
    const allocator = std.testing.allocator;
    const result = base64Decode(allocator, "AA*A");
    if (result) |decoded| {
        allocator.free(decoded);
        return error.ExpectedDecodeFailure;
    } else |_| {}
}

test "a base64 url decode failure frees its buffer" {
    const allocator = std.testing.allocator;
    const result = base64UrlDecode(allocator, "AA*A");
    if (result) |decoded| {
        allocator.free(decoded);
        return error.ExpectedDecodeFailure;
    } else |_| {}
}

test "base64url decode rejects padded input (RFC 7515 segments never carry `=`)" {
    const allocator = std.testing.allocator;
    // "QQ==" decoded fine under the hand-rolled decoder (it restored padding
    // before validating). The std `url_safe_no_pad` decoder refuses: padding
    // in a JWT segment is a malformed token, not a style choice.
    const result = base64UrlDecode(allocator, "QQ==");
    if (result) |decoded| {
        allocator.free(decoded);
        return error.ExpectedDecodeFailure;
    } else |_| {}
}

/// Standard Base64 encoding
fn base64Encode(allocator: std.mem.Allocator, data: []const u8) ![]const u8 {
    const encoder = std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=');
    const encoded = try allocator.alloc(u8, encoder.calcSize(data.len));
    _ = encoder.encode(encoded, data);
    return encoded;
}

/// Standard Base64 decoding
fn base64Decode(allocator: std.mem.Allocator, data: []const u8) ![]const u8 {
    const decoder = std.base64.Base64Decoder.init(std.base64.standard_alphabet_chars, '=');
    const decoded = try allocator.alloc(u8, decoder.calcSizeForSlice(data) catch return error.InvalidEncoding);
    errdefer allocator.free(decoded);
    try decoder.decode(decoded, data);
    return decoded;
}

/// Decode one base64 field of a *stored* hash. Text that is not valid base64
/// is a corrupt stored record (`MalformedStoredHash`); only the allocator's own
/// failure stays `OutOfMemory`, so neither can be answered as "wrong password".
fn decodeStoredField(allocator: std.mem.Allocator, data: []const u8) SecurityModule.PasswordError![]const u8 {
    return base64Decode(allocator, data) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.MalformedStoredHash,
    };
}

test "SecurityModule JWT generate and verify" {
    const allocator = std.testing.allocator;
    var sec = SecurityModule.init(allocator, "my-secret-key", 3600);

    const token = try sec.generateToken("user-123", &.{ "admin", "user" });
    defer allocator.free(token);

    const payload = try sec.verifyToken(token);
    defer sec.freePayload(payload);
    try std.testing.expectEqualStrings("user-123", payload.sub);
    try std.testing.expect(payload.exp > 0);
}

test "SecurityModule initWithIo uses wall clock for exp" {
    const allocator = std.testing.allocator;
    var sec = SecurityModule.initWithIo(allocator, "secret", 3600, std.testing.io);
    const token = try sec.generateToken("wall-clock-user", &.{});
    defer allocator.free(token);

    const payload = try sec.verifyToken(token);
    defer sec.freePayload(payload);
    try std.testing.expectEqualStrings("wall-clock-user", payload.sub);
    const now = Time.wallClockSeconds(std.testing.io);
    try std.testing.expect(payload.iat <= now + 2);
    try std.testing.expect(payload.exp >= now);
}

test "SecurityModule JWT expired token" {
    const allocator = std.testing.allocator;
    var sec = SecurityModule.init(allocator, "secret", -1);

    const token = try sec.generateToken("user-1", &.{});
    defer allocator.free(token);

    const result = sec.verifyToken(token);
    try std.testing.expectError(error.TokenExpired, result);
}

test "SecurityModule JWT invalid signature" {
    const allocator = std.testing.allocator;
    var sec = SecurityModule.init(allocator, "secret-a", 3600);

    const token = try sec.generateToken("user-1", &.{});
    defer allocator.free(token);

    var sec2 = SecurityModule.init(allocator, "secret-b", 3600);
    const result = sec2.verifyToken(token);
    try std.testing.expectError(error.InvalidSignature, result);
}

test "SecurityModule password hash and verify" {
    const allocator = std.testing.allocator;
    var sec = SecurityModule.initWithIo(allocator, "secret", 3600, std.testing.io);

    const hash = try sec.hashPassword("my_password");
    defer allocator.free(hash);

    try std.testing.expect(try sec.verifyPassword("my_password", hash));
    try std.testing.expect(!try sec.verifyPassword("wrong_password", hash));
}

test "SecurityModule hashPassword without an io refuses instead of using a weak salt" {
    const allocator = std.testing.allocator;
    var sec = SecurityModule.init(allocator, "secret", 3600);
    try std.testing.expectError(error.EntropyUnavailable, sec.hashPassword("my_password"));
}

// ── Regression: an error on our side is never reported as "wrong password" ──
//
// Before this change both branches below returned `false`: an allocation
// failure and an unusable stored record were indistinguishable from a genuine
// mismatch, so a correct login during memory pressure was answered 401 and a
// corrupt row looked like a bad password.

test "verifyPassword reports every induced allocation failure as OutOfMemory" {
    const allocator = std.testing.allocator;
    var sec = SecurityModule.initWithIo(allocator, "secret", 3600, std.testing.io);
    const hash = try sec.hashPassword("correct horse battery staple");
    defer allocator.free(hash);

    const Scan = struct {
        fn run(alloc: std.mem.Allocator, stored: []const u8) !void {
            var squeezed = SecurityModule.initWithIo(alloc, "secret", 3600, std.testing.io);
            // The credential is correct, so anything but OutOfMemory is a wrong
            // answer: `checkAllAllocationFailures` propagates it as-is.
            try std.testing.expect(try squeezed.verifyPassword("correct horse battery staple", stored));
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{hash});
}

test "verifyPassword refuses an unusable stored hash instead of answering false" {
    const allocator = std.testing.allocator;
    var sec = SecurityModule.initWithIo(allocator, "secret", 3600, std.testing.io);
    const password = "correct horse battery staple";

    const unusable = [_][]const u8{
        "",
        "plaintext-password",
        "$pbkdf2$100000$c2FsdA==$aGFzaA==", // digest of the wrong length
        "$pbkdf2$not-a-number$c2FsdA==$aGFzaA==",
        "$pbkdf2$100000$not*base64$aGFzaA==",
        "$pbkdf2$100000$c2FsdA==$not*base64",
        "$pbkdf2$100000$c2FsdA==",
        "$bcrypt$100000$c2FsdA==$aGFzaA==",
        "$pbkdf2$0$c2FsdA==$aGFzaA==",
    };
    for (unusable) |stored| {
        try std.testing.expectError(error.MalformedStoredHash, sec.verifyPassword(password, stored));
    }
}

test "verifyPassword refuses a digest longer than the derived key (no prefix match)" {
    const allocator = std.testing.allocator;
    var sec = SecurityModule.initWithIo(allocator, "secret", 3600, std.testing.io);
    const password = "correct horse battery staple";

    var salt: [16]u8 = undefined;
    @memset(&salt, 0x2a);
    var derived: [PasswordEncoder.derived_key_len]u8 = undefined;
    try crypto.pwhash.pbkdf2(&derived, password, &salt, 1000, crypto.auth.hmac.sha2.HmacSha256);

    var longer: [PasswordEncoder.derived_key_len + 1]u8 = undefined;
    @memcpy(longer[0..PasswordEncoder.derived_key_len], &derived);
    longer[PasswordEncoder.derived_key_len] = 0xAB;

    const salt_b64 = try base64Encode(allocator, &salt);
    defer allocator.free(salt_b64);
    const longer_b64 = try base64Encode(allocator, &longer);
    defer allocator.free(longer_b64);
    const stored = try allocator.print("$pbkdf2$1000${s}${s}", .{ salt_b64, longer_b64 });
    defer allocator.free(stored);

    try std.testing.expectError(error.MalformedStoredHash, sec.verifyPassword(password, stored));
}

test "SecurityModule role checking" {
    const payload = SecurityModule.JwtToken.JwtPayload{
        .sub = "user",
        .iss = "zmodu",
        .aud = "app",
        .exp = 0 + 3600,
        .iat = 0,
        .roles = &.{ "admin", "user" },
    };

    try std.testing.expect(SecurityModule.hasRole(payload, "admin"));
    try std.testing.expect(!SecurityModule.hasRole(payload, "guest"));
    try std.testing.expect(SecurityModule.hasAnyRole(payload, &.{ "guest", "admin" }));
    try std.testing.expect(SecurityModule.hasAllRoles(payload, &.{ "admin", "user" }));
    try std.testing.expect(!SecurityModule.hasAllRoles(payload, &.{ "admin", "guest" }));
}

test "SecurityModule rejects malformed tokens with extra parts" {
    const allocator = std.testing.allocator;
    var sec = SecurityModule.init(allocator, "secret", 3600);

    const malformed = "header.payload.sig.extra_part";
    try std.testing.expectError(error.InvalidToken, sec.verifyToken(malformed));
}

test "SecurityModule token credential version roundtrip" {
    const allocator = std.testing.allocator;
    var sec = SecurityModule.init(allocator, "my-secret-key", 3600);

    // Legacy path carries ver=0.
    const legacy = try sec.generateTokenWithTenant("user-1", &.{"user"}, "tenant-1");
    defer allocator.free(legacy);
    const lp = try sec.verifyToken(legacy);
    defer sec.freePayload(lp);
    try std.testing.expectEqual(@as(i64, 0), lp.ver);

    // Versioned path carries the credential version (server-side revocation).
    const v = try sec.generateTokenWithTenantAndVersion("user-1", &.{"user"}, "tenant-1", 7);
    defer allocator.free(v);
    const p = try sec.verifyToken(v);
    defer sec.freePayload(p);
    try std.testing.expectEqual(@as(i64, 7), p.ver);
    try std.testing.expectEqualStrings("user-1", p.sub);
}

test "keyring rotation: old tokens stay valid, unknown kid is rejected" {
    const allocator = std.testing.allocator;
    var ring = JwksKeyRing.init(allocator);
    defer ring.deinit();

    var sec = SecurityModule.init(allocator, "legacy-default-secret", 3600);
    sec.setKeyring(&ring);

    // v1 signs.
    try ring.addKey("v1", "secret-2025-aaaaaaaaaaaaaaaaaaaaaa", true);
    const t1 = try sec.generateTokenWithTenant("user-1", &.{"user"}, "tenant-1");
    defer allocator.free(t1);
    try std.testing.expectEqualStrings("v1", sec.signingKid().?);
    const p1 = try sec.verifyToken(t1);
    defer sec.freePayload(p1);
    try std.testing.expectEqualStrings("user-1", p1.sub);

    // Rotate: v2 becomes primary, v1 stays in the ring for the rollout window.
    try ring.addKey("v2", "secret-2026-bbbbbbbbbbbbbbbbbbbbbb", true);
    const t2 = try sec.generateTokenWithTenant("user-2", &.{"user"}, "tenant-1");
    defer allocator.free(t2);
    try std.testing.expectEqualStrings("v2", sec.signingKid().?);

    // Both verify: no forced logout during the rotation.
    const p2 = try sec.verifyToken(t2);
    defer sec.freePayload(p2);
    try std.testing.expectEqualStrings("user-2", p2.sub);
    const p1_again = try sec.verifyToken(t1);
    defer sec.freePayload(p1_again);
    try std.testing.expectEqualStrings("user-1", p1_again.sub);

    // A token naming a key we no longer hold is rejected, not silently checked
    // against the primary secret.
    const forged_header = "{\"alg\":\"HS256\",\"typ\":\"JWT\",\"kid\":\"v9\"}";
    const header_b64 = try base64UrlEncode(allocator, forged_header);
    defer allocator.free(header_b64);
    var parts = std.mem.splitScalar(u8, t2, '.');
    _ = parts.next();
    const payload_b64 = parts.next().?;
    const forged = try allocator.print("{s}.{s}.{s}", .{ header_b64, payload_b64, parts.next().? });
    defer allocator.free(forged);
    try std.testing.expectError(error.UnknownKeyId, sec.verifyToken(forged));
}

/// Build a compact JWT from raw header/payload JSON signed with `secret`, the
/// way an attacker would — no `SecurityModule` involved. Caller frees.
fn forgeToken(allocator: std.mem.Allocator, header_json: []const u8, payload_json: []const u8, secret: []const u8) ![]const u8 {
    const h = try base64UrlEncode(allocator, header_json);
    defer allocator.free(h);
    const p = try base64UrlEncode(allocator, payload_json);
    defer allocator.free(p);
    const base = try allocator.print("{s}.{s}", .{ h, p });
    defer allocator.free(base);
    var mac: [crypto.auth.hmac.sha2.HmacSha256.mac_length]u8 = undefined;
    crypto.auth.hmac.sha2.HmacSha256.create(&mac, base, secret);
    const sig = try base64UrlEncode(allocator, &mac);
    defer allocator.free(sig);
    return allocator.print("{s}.{s}", .{ base, sig });
}

const forge_payload =
    "{\"sub\":\"mallory\",\"iss\":\"zmodu\",\"aud\":\"t\",\"exp\":4102444800,\"iat\":0,\"roles\":[\"admin\"]}";

test "an empty jwt_secret cannot mint or accept tokens (HMAC keyed with \"\" is public)" {
    const allocator = std.testing.allocator;
    var sec = SecurityModule.init(allocator, "", 3600);

    // Issuing with the empty key is refused outright.
    try std.testing.expectError(error.EmptySigningSecret, sec.generateTokenWithTenant("u", &.{"user"}, "t"));

    // A token forged with the empty key verifies against nothing.
    const forged = try forgeToken(allocator, "{\"alg\":\"HS256\",\"typ\":\"JWT\"}", forge_payload, "");
    defer allocator.free(forged);
    try std.testing.expectError(error.EmptySigningSecret, sec.verifyToken(forged));
}

test "an empty kid is rejected, not checked against the default secret" {
    const allocator = std.testing.allocator;
    // A real, correctly-signed token under the module secret, but the header
    // names the key as "" — which used to select that same default secret.
    var sec = SecurityModule.init(allocator, "legacy-default-secret", 3600);
    const forged = try forgeToken(allocator, "{\"alg\":\"HS256\",\"typ\":\"JWT\",\"kid\":\"\"}", forge_payload, "legacy-default-secret");
    defer allocator.free(forged);
    try std.testing.expectError(error.UnknownKeyId, sec.verifyToken(forged));
}

test "a kid arriving at a module with no keyring is rejected" {
    const allocator = std.testing.allocator;
    var sec = SecurityModule.init(allocator, "legacy-default-secret", 3600);
    const forged = try forgeToken(allocator, "{\"alg\":\"HS256\",\"typ\":\"JWT\",\"kid\":\"v1\"}", forge_payload, "legacy-default-secret");
    defer allocator.free(forged);
    try std.testing.expectError(error.UnknownKeyId, sec.verifyToken(forged));
}

test "a keyring-only deployment with an empty jwt_secret cannot accept kid-less forgeries" {
    const allocator = std.testing.allocator;
    var ring = JwksKeyRing.init(allocator);
    defer ring.deinit();
    try ring.addKey("v1", "secret-2026-cccccccccccccccccccccccc", true);

    var sec = SecurityModule.init(allocator, "", 3600);
    sec.setKeyring(&ring);

    // Legacy kid-less tokens fall back to `jwt_secret`, which is empty: refused.
    const forged = try forgeToken(allocator, "{\"alg\":\"HS256\",\"typ\":\"JWT\"}", forge_payload, "");
    defer allocator.free(forged);
    try std.testing.expectError(error.EmptySigningSecret, sec.verifyToken(forged));

    // And a real token from the ring still verifies.
    const good = try sec.generateTokenWithTenant("alice", &.{"user"}, "t");
    defer allocator.free(good);
    const payload = try sec.verifyToken(good);
    defer sec.freePayload(payload);
    try std.testing.expectEqualStrings("alice", payload.sub);
}

test "without a keyring the header has no kid (previous behavior)" {
    const allocator = std.testing.allocator;
    var sec = SecurityModule.init(allocator, "plain-secret", 3600);
    try std.testing.expect(sec.signingKid() == null);
    const token = try sec.generateTokenWithTenant("u", &.{"user"}, "t");
    defer allocator.free(token);
    const payload = try sec.verifyToken(token);
    defer sec.freePayload(payload);
    try std.testing.expectEqualStrings("u", payload.sub);
}

// Token assembly is a chain of six borrowed buffers (header JSON, its base64,
// payload JSON, its base64, the signing base, the signature) held by `defer`s
// that all unwind through one return path. `checkAllAllocationFailures` fails
// each allocation in turn — the JSON stringifier's own growth, both base64
// buffers, the `allocPrint`s and the HMAC signature — and requires the error to
// surface with every earlier buffer released.
test "generateTokenWithTenantAndVersion survives every allocation point failing (OOM scan)" {
    const allocator = std.testing.allocator;

    const Scan = struct {
        fn run(alloc: std.mem.Allocator, secret: []const u8, roles: []const []const u8) !void {
            var sec = SecurityModule.init(alloc, secret, 3600);
            const token = try sec.generateTokenWithTenantAndVersion("user-1", roles, "tenant-1", 3);
            defer alloc.free(token);
            try std.testing.expect(token.len > 0);
            try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, token, "."));
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{
        "scan-secret-0123456789abcdef",
        &.{ "user", "admin" },
    });
}

// Verification allocates a chain of single-owner buffers (header JSON, the
// signing base, the expected signature, the payload JSON, the parsed payload's
// backing store, then the caller-owned copies) and the owned copies are handed
// back as a *value* — there is no `defer` at the call site to unwind them, so
// every copy needs its own `errdefer`. Failing each allocation in turn pins that
// down: a payload half-copied when the allocator gives up must release the parts
// already copied, not leak them to the caller who never received them.
test "verifyToken survives every allocation point failing (OOM scan)" {
    const allocator = std.testing.allocator;
    var sec = SecurityModule.init(allocator, "scan-secret-0123456789abcdef", 3600);
    const token = try sec.generateTokenWithTenant("user-1", &.{ "user", "admin" }, "tenant-1");
    defer allocator.free(token);

    const Scan = struct {
        fn run(alloc: std.mem.Allocator, secret: []const u8, raw: []const u8) !void {
            var squeezed = SecurityModule.init(alloc, secret, 3600);
            const payload = try squeezed.verifyToken(raw);
            defer squeezed.freePayload(payload);
            try std.testing.expectEqualStrings("user-1", payload.sub);
            try std.testing.expectEqualStrings("tenant-1", payload.aud);
            try std.testing.expectEqual(@as(usize, 2), payload.roles.len);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{
        "scan-secret-0123456789abcdef",
        token,
    });
}

// ── Fuzz: the JWT verifier only errors or succeeds ─────────────────────────
//
// `verifyToken` is where an `Authorization: Bearer` value lands once the
// catalog middleware strips the prefix: three base64url segments of
// attacker-controlled bytes. Arbitrary input may produce a payload or an
// error — never a crash, an out-of-bounds read, or a leak. The secret is
// fixed so the token is the only fuzzed variable. The input is cut at the
// first NUL (a header value cannot carry one): that is what lets a corpus
// token replay byte-exact instead of trailing zero padding into the
// signature segment, so the full success path — payload copies included —
// runs under the testing allocator and a missed `freePayload` half turns
// red instead of leaking silently.

const fuzz_jwt_secret = "fuzz-secret-fuzz-secret-fuzz-sec";

fn fuzzJwtVerify(_: void, smith: *std.testing.Smith) !void {
    var raw: [4096]u8 = undefined;
    smith.bytes(&raw);

    var sec = SecurityModule.init(std.testing.allocator, fuzz_jwt_secret, 3600);
    const payload = sec.verifyToken(std.mem.sliceTo(&raw, 0)) catch return;
    sec.freePayload(payload);
}

test "fuzz: jwt verifyToken only errors or succeeds on arbitrary bytes" {
    const allocator = std.testing.allocator;

    // A genuine token signed with the fuzz secret (the success path), and a
    // well-formed one signed with a different secret (the InvalidSignature
    // path). Both come from the real generator so the shapes stay in sync
    // with the code under test.
    var sec = SecurityModule.init(allocator, fuzz_jwt_secret, 3600);
    const valid = try sec.generateToken("fuzz-user", &.{"user"});
    defer allocator.free(valid);
    var sec_wrong = SecurityModule.init(allocator, "fuzz-secret-wrong-wrong-wrong-wr", 3600);
    const wrong_secret = try sec_wrong.generateToken("fuzz-user", &.{"user"});
    defer allocator.free(wrong_secret);
    // One segment far past any real JWT's size (no dots at all).
    const huge_segment = try allocator.alloc(u8, 4096);
    defer allocator.free(huge_segment);
    @memset(huge_segment, 'A');

    const corpus = [_][]const u8{
        valid,
        wrong_secret,
        "a.b", // two segments
        "a.b.c.d", // four segments
        "..", // three empty segments
        "e30..AAAA", // header `{}` — no HS256 in it
        "eyJhbGciOiJub25lIn0.e30.AAAA", // {"alg":"none"} — alg confusion shape
        "!!!.???.***", // outside the base64url alphabet
        huge_segment,
        "", // empty token
        "not-a-token", // no dots at all
    };
    try std.testing.fuzz({}, fuzzJwtVerify, .{ .corpus = &corpus });
}

test "JWT verifyToken strictly parses header JSON (rejects alg:none with HS256 in another field)" {
    const allocator = std.testing.allocator;
    var sec = SecurityModule.init(allocator, "test-secret-key-32-bytes-minimum!", 3600);

    // Crafted header: {"alg":"none","typ":"HS256"} contains `"HS256"` as a
    // substring, so the previous `containsAtLeast` check would have accepted it.
    const crafted_hdr_b64 = try base64UrlEncode(allocator, "{\"alg\":\"none\",\"typ\":\"HS256\"}");
    defer allocator.free(crafted_hdr_b64);
    const payload_b64 = try base64UrlEncode(allocator, "{\"sub\":\"admin\",\"iss\":\"zmodu\",\"aud\":\"t\",\"exp\":9999999999,\"iat\":1,\"roles\":[\"admin\"]}");
    defer allocator.free(payload_b64);
    const sig_base = try allocator.print("{s}.{s}", .{ crafted_hdr_b64, payload_b64 });
    defer allocator.free(sig_base);
    const sig = try sec.signWith(sig_base, sec.jwt_secret);
    defer allocator.free(sig);
    const forged = try allocator.print("{s}.{s}", .{ sig_base, sig });
    defer allocator.free(forged);

    try std.testing.expectError(error.UnsupportedAlgorithm, sec.verifyToken(forged));

    // Malformed header JSON containing `"HS256"` must also be rejected.
    const broken_hdr_b64 = try base64UrlEncode(allocator, "not-json \"HS256\"");
    defer allocator.free(broken_hdr_b64);
    const broken = try allocator.print("{s}.{s}.sig", .{ broken_hdr_b64, payload_b64 });
    defer allocator.free(broken);
    try std.testing.expectError(error.InvalidToken, sec.verifyToken(broken));
}

test "authRateLimitMiddleware: handles max_attempts < window_seconds without zero refill rate" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // Zero arguments are rejected explicitly instead of dividing by zero.
    try std.testing.expectError(error.InvalidArgument, authRateLimitMiddleware(arena.allocator(), 5, 0));
    try std.testing.expectError(error.InvalidArgument, authRateLimitMiddleware(arena.allocator(), 0, 60));

    // Requests without a peer address share one bucket; that bucket admits
    // exactly `max_attempts` per window — the old token-bucket let 5-per-60s
    // through about 65 times in a minute.
    const mw = try authRateLimitMiddleware(arena.allocator(), 5, 60);
    const Passed = struct {
        var count: usize = 0;
        fn handler(_: *types.Context) anyerror!void {
            count += 1;
        }
    };
    Passed.count = 0;
    for (0..70) |_| {
        var ctx = try types.Context.init(allocator, .POST, "/login");
        defer ctx.deinit();
        try mw.func(&ctx, Passed.handler, mw.user_data);
    }
    try std.testing.expectEqual(@as(usize, 5), Passed.count);
}

test "authRateLimitKeyedMiddleware: one client exhausting its budget does not lock out another" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const Keyed = struct {
        fn byHeader(ctx: *types.Context, _: []u8) ?[]const u8 {
            return ctx.header("x-client");
        }
        var count: usize = 0;
        fn handler(_: *types.Context) anyerror!void {
            count += 1;
        }
    };
    const mw = try authRateLimitKeyedMiddleware(arena.allocator(), 2, 60, Keyed.byHeader);

    // Client A spends its two attempts, then the third is refused with 429.
    Keyed.count = 0;
    for (0..2) |_| {
        var ctx = try types.Context.init(allocator, .POST, "/login");
        defer ctx.deinit();
        try ctx.putRequestHeader("x-client", "a");
        try mw.func(&ctx, Keyed.handler, mw.user_data);
    }
    {
        var ctx = try types.Context.init(allocator, .POST, "/login");
        defer ctx.deinit();
        try ctx.putRequestHeader("x-client", "a");
        try mw.func(&ctx, Keyed.handler, mw.user_data);
        try std.testing.expectEqual(@as(u16, 429), ctx.status_code);
    }
    try std.testing.expectEqual(@as(usize, 2), Keyed.count);

    // Client B is unaffected by A's exhaustion.
    Keyed.count = 0;
    for (0..2) |_| {
        var ctx = try types.Context.init(allocator, .POST, "/login");
        defer ctx.deinit();
        try ctx.putRequestHeader("x-client", "b");
        try mw.func(&ctx, Keyed.handler, mw.user_data);
    }
    try std.testing.expectEqual(@as(usize, 2), Keyed.count);
}

test "SecurityModule.verifyPassword rejects missing leading '$' and trailing segments" {
    const allocator = std.testing.allocator;
    var sec = SecurityModule.initWithIo(allocator, "secret", 3600, std.testing.io);
    const good = try sec.hashPassword("pw");
    defer allocator.free(good);

    const no_lead = try allocator.print("prefix{s}", .{good});
    defer allocator.free(no_lead);
    try std.testing.expectError(error.MalformedStoredHash, sec.verifyPassword("pw", no_lead));

    const trailing = try allocator.print("{s}$extra", .{good});
    defer allocator.free(trailing);
    try std.testing.expectError(error.MalformedStoredHash, sec.verifyPassword("pw", trailing));
}
