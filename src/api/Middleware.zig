//! Lightweight middleware for zmodu HTTP server.
//!
//! Recommended production middleware chain (order matters):
//!   recover → requestId → cors → jwtAuth → csrf → rateLimit → handler
//!
//! Example:
//!   server.addMiddleware(zmodu.http_middleware.recover());
//!   server.addMiddleware(zmodu.http_middleware.requestId());
//!   server.addMiddleware(try zmodu.http_middleware.cors(.{}));
//!   server.addMiddleware(try zmodu.http_middleware.jwtAuth("my-secret"));
//!   // Production (wall-clock exp): share a SecurityModule initialized with initWithIo
//!   server.addMiddleware(zmodu.http_middleware.jwtAuthWithSecurity(&sec));
//!   server.addMiddleware(try zmodu.http_middleware.csrf());
//!
//! STRUCTURE:
//!   §1  Reject hooks & envelopes —— AuthRejectFn, defaultReject, problemReject, envelopeReject
//!   §2  CORS —— CorsConfig and the cors middleware
//!   §3  Core middleware —— requestId, logging, maxBodySize, requestTimeout, recover, legacy jwtAuth
//!   §4  Catalog JWT & permission loading —— jwtAuthFromCatalog*, CatalogPermissionLoader, attachIdentity
//!   §5  Pluggable auth backends —— AuthBackend and authFromCatalog (catalog = sole bypass truth)
//!   §6  Token extraction, JWT backend & tenant resolver —— extract*, jwtBackend*, tenantResolver
//!   §7  Module gate & permission gate —— moduleGate, permissionMatches*, permissionGate*
//!   §8  CSRF & security headers —— csrf, csrfWith/CsrfConfig, csrfMintSignedToken, defaultSecurityHeaders, securityHeaders, defaultCsp
//!   §9  Tests —— auth / CORS / CSRF / gate unit tests
//!
//! Every section carries a matching `// ==== §N ... ====` anchor — `grep "§4"` jumps there.

const std = @import("std");
const RouteRegistrar = @import("RouteRegistrar.zig").RouteRegistrar;
const api = @import("Server.zig");
const Time = @import("../core/Time.zig");
const SecurityModule = @import("../security/SecurityModule.zig").SecurityModule;
const ProblemDetails = @import("../http/ProblemDetails.zig").ProblemDetails;

// ==== §1  Reject hooks & envelopes ====

/// Consumer hook for auth rejections: renders the 401/403/500 body in any
/// envelope dialect without forking middleware. Default = `ctx.sendError`.
pub const AuthRejectFn = *const fn (ctx: *api.Context, status: u16, message: []const u8) anyerror!void;

/// Default rejection renderer: the legacy envelope
/// `{"code":status,"msg":…,"data":null}` via `ctx.sendError`.
///
/// `ctx.sendError` honours the process-wide error renderer, so a gate that
/// leaves `.reject` at this default follows `http.useRfc7807Errors()`. Use
/// `ctx.sendErrorEnvelope` from a custom renderer if you need the envelope
/// unconditionally.
pub fn defaultReject(ctx: *api.Context, status: u16, message: []const u8) anyerror!void {
    try ctx.sendError(status, message);
}

/// Rejection renderer emitting RFC 7807 ProblemDetails with `instance` set to
/// the request path, and media type `application/problem+json`.
///
/// Install process-wide with `setDefaultReject(problemReject)` /
/// `useRfc7807Errors()`, or per gate with `.reject = problemReject`.
pub fn problemReject(ctx: *api.Context, status: u16, message: []const u8) anyerror!void {
    const problem = ProblemDetails.init(status, message, ctx.path);
    const json = try problem.toJson(ctx.allocator);
    defer ctx.allocator.free(json);
    try ctx.json(status, json);
    try ctx.setHeader("Content-Type", "application/problem+json");
}

/// `api.TransportErrorFn` implementation: RFC 7807 body for errors raised
/// before routing, allocated into the caller's scratch buffer.
pub fn problemTransportBody(status: u16, message: []const u8, buf: []u8) api.TransportErrorBody {
    const problem = ProblemDetails.init(status, message, null);
    return .{
        .content_type = "application/problem+json",
        .body = problem.writeToBuf(buf),
    };
}

/// Install the process-wide renderer for in-chain errors — every internal
/// `ctx.sendError` / `ctx.sendErrorResponse` (moduleGate 403/404, CSRF 413/403,
/// request-timeout 408, the uncaught-handler 500, static-file errors) plus any
/// gate left at the `.reject = defaultReject` default.
///
/// Pass `null` to restore the legacy envelope. Call once at startup: the global
/// is read per request and is not synchronised with in-flight traffic.
pub fn setDefaultReject(renderer: ?AuthRejectFn) void {
    // `defaultReject` writes through `ctx.sendError`, which is the call the
    // renderer hook intercepts — installing it as the renderer would recurse.
    // `null` is how "keep the legacy envelope" is expressed.
    const resolved: ?AuthRejectFn = if (renderer) |f| (if (f == defaultReject) null else f) else null;
    api.setErrorRenderer(resolved);
}

/// Make every framework-generated error body RFC 7807 ProblemDetails, in one
/// call — both the middleware-chain sites and the pre-routing transport errors
/// (408/413/431/503). Call once during startup, before `app.start()`.
///
/// Handlers that already use `ctx.json` / `http.respondErr`, and gates given an
/// explicit `.reject` (e.g. `envelopeReject(.thinkphp)`), are unaffected.
pub fn useRfc7807Errors() void {
    setDefaultReject(problemReject);
    api.setTransportErrorRenderer(problemTransportBody);
}

/// Remove the process-wide renderers installed by `useRfc7807Errors`, restoring
/// the legacy envelope and `{"error":…}` bodies. Intended for tests.
pub fn clearDefaultReject() void {
    api.setErrorRenderer(null);
    api.setTransportErrorRenderer(null);
}

/// Rejection renderer for an envelope dialect: 401 → `ctx.unauth` (ThinkPHP
/// `{code:-1}` etc.); other statuses keep the HTTP status with an aligned code.
pub fn envelopeReject(dialect: api.EnvelopeDialect) AuthRejectFn {
    return switch (dialect) {
        inline else => |d| struct {
            fn reject(ctx: *api.Context, status: u16, message: []const u8) anyerror!void {
                if (status == 401) {
                    ctx.setEnvelope(d);
                    return ctx.unauth(message);
                }
                try ctx.respondEnvelope(status, @intCast(status), message, "null");
            }
        }.reject,
    };
}

// ==== §2  CORS ====

/// CORS middleware configuration
pub const CorsConfig = struct {
    allow_origins: []const []const u8 = &.{"*"},
    allow_methods: []const u8 = "GET,POST,PUT,DELETE,PATCH,HEAD,OPTIONS",
    allow_headers: []const u8 = "Content-Type,Authorization",
    max_age: u32 = 86400,
};

/// Parse an `Origin` header value (`scheme://host[:port]`) strictly and test
/// whether it satisfies a single `allow_origins` entry:
/// - `"*"` matches any origin
/// - `"*.example.com"` matches `http(s)://<label>.example.com[:port]`
/// - `"https://*.example.com"` matches only `https://<label>.example.com[:port]`
/// - Any other value requires exact string equality.
///
/// Rejects forged strings containing paths, queries, fragments, userinfo (`@`),
/// whitespace, or non-http(s) schemes (e.g. `https://evil.com/.example.com`,
/// `javascript://.example.com`).
fn corsOriginMatches(origin: []const u8, allowed: []const u8) bool {
    if (std.mem.eql(u8, allowed, "*")) return true;

    const Wildcard = struct { scheme: ?[]const u8, suffix: []const u8 };
    const wildcard: Wildcard = blk: {
        if (std.mem.startsWith(u8, allowed, "*.")) {
            break :blk .{ .scheme = null, .suffix = allowed[1..] };
        }
        if (std.mem.startsWith(u8, allowed, "https://*.")) {
            break :blk .{ .scheme = "https", .suffix = allowed["https://*".len..] };
        }
        if (std.mem.startsWith(u8, allowed, "http://*.")) {
            break :blk .{ .scheme = "http", .suffix = allowed["http://*".len..] };
        }
        return std.mem.eql(u8, allowed, origin);
    };

    const sep = std.mem.indexOf(u8, origin, "://") orelse return false;
    const scheme = origin[0..sep];
    const authority = origin[sep + 3 ..];
    if (authority.len == 0) return false;

    if (wildcard.scheme) |req_scheme| {
        if (!std.ascii.eqlIgnoreCase(scheme, req_scheme)) return false;
    } else {
        if (!std.ascii.eqlIgnoreCase(scheme, "https") and !std.ascii.eqlIgnoreCase(scheme, "http")) {
            return false;
        }
    }

    // Origin header must be strictly `scheme://host[:port]` (no path/query/userinfo/whitespace).
    for (authority) |c| {
        if (c == '/' or c == '?' or c == '#' or c == '@' or c == '\\' or c <= 0x20 or c == 0x7f) {
            return false;
        }
    }

    const host = if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| blk: {
        const port_part = authority[colon + 1 ..];
        if (port_part.len == 0) return false;
        for (port_part) |c| {
            if (c < '0' or c > '9') return false;
        }
        break :blk authority[0..colon];
    } else authority;

    // Require at least one non-empty subdomain label before `.example.com`.
    if (host.len <= wildcard.suffix.len) return false;
    const label_end = host.len - wildcard.suffix.len;
    if (host[label_end - 1] == '.') return false;
    if (host[0] == '.') return false;
    return std.ascii.eqlIgnoreCase(host[label_end..], wildcard.suffix);
}

/// CORS middleware — per-instance config allocated once at setup
/// (`error.OutOfMemory` when that allocation fails).
pub fn cors(config: CorsConfig) error{OutOfMemory}!api.Middleware {
    // An empty allowlist rejects every cross-origin request — including the
    // preflight — with no other signal, which reads as "CORS is broken" during
    // integration. Default is `&.{"*"}` (allow all), so this only fires when a
    // caller deliberately passed an empty list.
    if (config.allow_origins.len == 0) {
        std.log.warn("[cors] allow_origins is empty: every cross-origin request (and preflight) will be rejected with 403", .{});
    }
    // Per-instance configuration on `user_data` (allocated once, process
    // lifetime): multiple Servers / registrations with different configs no
    // longer overwrite each other via module-level statics.
    const cfg = try std.heap.page_allocator.create(CorsConfig);
    cfg.* = config;
    return .{
        .func = struct {
            fn mw(ctx: *api.Context, next: api.HandlerFn, user_data: ?*anyopaque) anyerror!void {
                const c: *const CorsConfig = @ptrCast(@alignCast(user_data.?));
                // `header()` is case-insensitive (RFC 9110): request header keys are
                // lowercased at parse time, so `ctx.headers.get("Origin")` would never
                // match a browser's `Origin:` header and every origin would be treated
                // as same-origin. Regression test: "cors matches Origin case-insensitively".
                const origin = ctx.header("Origin") orelse "";

                // Validate origin against whitelist; reject if not allowed
                var origin_allowed = false;
                if (std.mem.eql(u8, origin, "")) {
                    origin_allowed = true; // Same-origin request
                } else {
                    for (c.allow_origins) |allowed| {
                        if (corsOriginMatches(origin, allowed)) {
                            origin_allowed = true;
                            break;
                        }
                    }
                }

                if (!origin_allowed) {
                    ctx.status_code = 403;
                    ctx.responded = true;
                    return;
                }

                var has_wildcard = false;
                for (c.allow_origins) |allowed| {
                    if (std.mem.eql(u8, allowed, "*")) {
                        has_wildcard = true;
                        break;
                    }
                }
                if (has_wildcard) {
                    try ctx.setHeader("Access-Control-Allow-Origin", "*");
                } else if (origin.len > 0) {
                    try ctx.setHeader("Access-Control-Allow-Origin", origin);
                    try ctx.setHeader("Vary", "Origin");
                } else if (c.allow_origins.len > 0) {
                    try ctx.setHeader("Vary", "Origin");
                }
                try ctx.setHeader("Access-Control-Allow-Methods", c.allow_methods);
                try ctx.setHeader("Access-Control-Allow-Headers", c.allow_headers);
                const max_age_str = try ctx.allocator.print("{d}", .{c.max_age});
                defer ctx.allocator.free(max_age_str);
                try ctx.setHeader("Access-Control-Max-Age", max_age_str);
                if (ctx.method == .OPTIONS) {
                    ctx.status_code = 204;
                    ctx.responded = true;
                    return;
                }
                try next(ctx);
            }
        }.mw,
        .user_data = cfg,
    };
}

// ==== §3  Core middleware ====

var request_id_counter = std.atomic.Value(u64).init(0);

/// Request ID middleware - adds X-Request-Id header
pub fn requestId() api.Middleware {
    return .{
        .func = struct {
            fn mw(ctx: *api.Context, next: api.HandlerFn, _: ?*anyopaque) anyerror!void {
                // Format into a stack buffer: `setHeader` owns its own copy, so
                // the old `allocator.print` bought an extra alloc+free per
                // request for nothing. Width 16 over u64 is exact.
                var id_buf: [16]u8 = undefined;
                const id = std.fmt.bufPrint(&id_buf, "{x:0>16}", .{request_id_counter.fetchAdd(1, .monotonic)}) catch "0000000000000000";
                try ctx.setHeader("X-Request-Id", id);
                try next(ctx);
            }
        }.mw,
    };
}

/// Configuration for `loggingWith`.
pub const LoggingOptions = struct {
    /// Fraction of requests to log, clamped to `0.0..1.0`.
    /// `1.0` (default) logs every request; `0.01` logs roughly 1%.
    /// `0.0` disables the middleware's log line (the handler still runs).
    sample_rate: f32 = 1.0,
    /// `std.log` level for the per-request line. Default `.info`.
    level: std.log.Level = .info,
};

var log_sample_counter = std.atomic.Value(u64).init(0);

/// Logging middleware - logs request method, path, status and duration.
/// Default: every request at `.info`; see `loggingWith` for sampling/level.
pub fn logging() api.Middleware {
    return loggingWith(.{});
}

/// Configurable logging middleware (`sample_rate`, `level`).
/// `level` is comptime so `std.log`'s compile-time filtering still applies.
pub fn loggingWith(comptime opts: LoggingOptions) api.Middleware {
    const sample_ppm: u32 = blk: {
        if (!(opts.sample_rate > 0.0)) break :blk 0;
        if (opts.sample_rate >= 1.0) break :blk 1_000_000;
        const ppm = @as(u64, @intFromFloat(@as(f64, opts.sample_rate) * 1_000_000.0));
        break :blk @intCast(@max(ppm, 1));
    };
    return .{
        .func = struct {
            fn mw(ctx: *api.Context, next: api.HandlerFn, _: ?*anyopaque) anyerror!void {
                if (sample_ppm == 0) {
                    try next(ctx);
                    return;
                }
                const start_ms = Time.monotonicNowMilliseconds();
                try next(ctx);
                if (sample_ppm < 1_000_000) {
                    const n = log_sample_counter.fetchAdd(1, .monotonic);
                    if (n % 1_000_000 >= sample_ppm) return;
                }
                const elapsed = Time.monotonicNowMilliseconds() - start_ms;
                switch (opts.level) {
                    .debug => std.log.debug("{s} {s} {d} {d}ms", .{
                        ctx.method.toString(),
                        ctx.raw_path,
                        ctx.status_code,
                        elapsed,
                    }),
                    .info => std.log.info("{s} {s} {d} {d}ms", .{
                        ctx.method.toString(),
                        ctx.raw_path,
                        ctx.status_code,
                        elapsed,
                    }),
                    .warn => std.log.warn("{s} {s} {d} {d}ms", .{
                        ctx.method.toString(),
                        ctx.raw_path,
                        ctx.status_code,
                        elapsed,
                    }),
                    .err => std.log.err("{s} {s} {d} {d}ms", .{
                        ctx.method.toString(),
                        ctx.raw_path,
                        ctx.status_code,
                        elapsed,
                    }),
                }
            }
        }.mw,
    };
}

/// Max body size middleware
pub fn maxBodySize(max_size: usize) api.Middleware {
    return .{
        .func = struct {
            fn mw(ctx: *api.Context, next: api.HandlerFn, user_data: ?*anyopaque) anyerror!void {
                const limit = @as(usize, @intFromPtr(user_data));
                if (ctx.body) |body| {
                    if (body.len > limit) {
                        try ctx.sendError(413, "Payload Too Large");
                        return;
                    }
                }
                try next(ctx);
            }
        }.mw,
        .user_data = @ptrFromInt(max_size),
    };
}

/// Request timeout middleware — marks the response 504 when the handler
/// exceeded the budget (post-hoc: fiber-based handlers cannot be preempted).
pub fn requestTimeout(timeout_ms: u64) api.Middleware {
    return .{
        .func = struct {
            fn mw(ctx: *api.Context, next: api.HandlerFn, user_data: ?*anyopaque) anyerror!void {
                const budget_ms: i64 = @intCast(@intFromPtr(user_data));
                const start_ms = Time.monotonicNowMilliseconds();
                try next(ctx);
                if (Time.monotonicNowMilliseconds() - start_ms > budget_ms and !ctx.responded) {
                    try ctx.sendError(504, "Gateway Timeout");
                }
            }
        }.mw,
        .user_data = @ptrFromInt(timeout_ms),
    };
}

/// Recovery middleware - catches panics and returns 500
pub fn recover() api.Middleware {
    return .{
        .func = struct {
            fn mw(ctx: *api.Context, next: api.HandlerFn, _: ?*anyopaque) anyerror!void {
                next(ctx) catch |err| {
                    std.log.warn("Handler panic: {any}", .{err});
                    if (!ctx.responded) {
                        try ctx.sendError(500, "Internal Server Error");
                    }
                };
            }
        }.mw,
    };
}

/// JWT auth middleware — validates Bearer token via `SecurityModule.verifyToken`.
/// Uses `ctx.io` for wall-clock expiry when set; falls back to monotonic in unit tests.
///
/// The ephemeral `SecurityModule` here is a zero-allocation struct, so per-request
/// construction is free. The expiry argument is irrelevant for verification (the
/// token's own `exp` claim is checked) — it only matters for token GENERATION,
/// so use `jwtAuthWithSecurity` / `AppSecurity` when you also issue tokens.
pub fn jwtAuth(secret: []const u8) error{OutOfMemory}!api.Middleware {
    const secret_copy = try std.heap.page_allocator.create([]const u8);
    secret_copy.* = secret;
    return .{
        .func = struct {
            fn mw(ctx: *api.Context, next: api.HandlerFn, user_data: ?*anyopaque) anyerror!void {
                const stored: []const u8 = @as(*const []const u8, @ptrCast(@alignCast(user_data.?))).*;
                // Expiry 0: verification-only module, never generates tokens.
                var sec = if (ctx.io) |io|
                    SecurityModule.initWithIo(ctx.allocator, stored, 0, io)
                else
                    SecurityModule.init(ctx.allocator, stored, 0);
                try verifyJwtAndNext(&sec, ctx, next);
            }
        }.mw,
        .user_data = @ptrCast(secret_copy),
    };
}

/// JWT auth using a long-lived `SecurityModule` (prefer `initWithIo` in production).
pub fn jwtAuthWithSecurity(security: *SecurityModule) api.Middleware {
    return .{
        .func = struct {
            fn mw(ctx: *api.Context, next: api.HandlerFn, user_data: ?*anyopaque) anyerror!void {
                try verifyJwtAndNext(@ptrCast(@alignCast(user_data.?)), ctx, next);
            }
        }.mw,
        .user_data = security,
    };
}

// ==== §4  Catalog JWT & permission loading ====

fn verifyJwtAndNext(sec: *SecurityModule, ctx: *api.Context, next: api.HandlerFn) !void {
    try verifyJwtLoadPermsAndNext(sec, ctx, next, null, defaultReject);
}

fn joinCsv(allocator: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    if (parts.len == 0) return try allocator.dupe(u8, "");
    var total: usize = 0;
    for (parts, 0..) |p, i| {
        total += p.len;
        if (i > 0) total += 1;
    }
    const buf = try allocator.alloc(u8, total);
    var off: usize = 0;
    for (parts, 0..) |p, i| {
        if (i > 0) {
            buf[off] = ',';
            off += 1;
        }
        @memcpy(buf[off..][0..p.len], p);
        off += p.len;
    }
    return buf;
}

/// Input for `CatalogPermissionLoader` — identity + portal roles after JWT verify.
/// Simple loaders (static table / CatalogPermDb) may ignore `sub`/`aud`.
/// Multi-realm apps (e.g. shop/supplier/admin RBAC tables) use them to query per-user grants.
pub const CatalogPermLoadInput = struct {
    /// JWT `sub` (user id string).
    sub: []const u8,
    /// JWT `aud` (tenant / app id string).
    aud: []const u8,
    /// JWT `roles` slice (portal / coarse roles).
    roles: []const []const u8,
};

/// Optional: map identity + JWT roles → fine-grained permission codes (CSV on `permissions` attr).
pub const CatalogPermissionLoader = *const fn (
    allocator: std.mem.Allocator,
    input: CatalogPermLoadInput,
) anyerror![]u8;

/// Best-effort identity for `.optional` routes: attach `user_id`/`tenant_id`/
/// `roles` when a valid Bearer token is present, and do nothing at all when it
/// is missing, malformed, expired or unknown. Never writes a response and never
/// 401s — that is the whole difference from `verifyJwtLoadPermsAndNext`.
///
/// Token-level failures are logged rather than swallowed silently (a bare
/// `catch {}` is banned on this path by the project's own gate) and leave the
/// request anonymous. Failures on *our* side — a keyring miss, an arena that
/// refuses an allocation — are returned instead, so the caller fails the
/// request closed rather than proceeding with half an identity. The roles CSV
/// is built before the first attribute write precisely so the "half" cannot be
/// `user_id` without `roles`: every role gate reads that as "no roles granted",
/// and no handler can tell it apart from an identity with no roles.
pub fn attachIdentityBestEffort(sec: *SecurityModule, ctx: *api.Context) !void {
    _ = try attachIdentityBestEffortWithResult(sec, ctx);
}

fn attachIdentityBestEffortWithResult(sec: *SecurityModule, ctx: *api.Context) !bool {
    const auth = ctx.headers.get("authorization") orelse return false;
    const token = SecurityModule.extractBearerToken(auth) orelse {
        std.log.debug("[auth] optional route {s} {s}: malformed Authorization header", .{ ctx.method.toString(), ctx.path });
        return false;
    };
    const payload = sec.verifyToken(token) catch |err| {
        if (noteVerifyFailure(ctx, err)) return err;
        return false;
    };
    defer sec.freePayload(payload);
    if (jwtSubIsNonPositiveNumeric(payload.sub)) return false;

    var roles_csv: []const u8 = "";
    var roles_owned = false;
    if (payload.roles.len > 0) {
        roles_csv = joinCsv(ctx.allocator, payload.roles) catch |err| {
            std.log.warn("[auth] optional route {s} {s}: roles attr build failed ({s})", .{ ctx.method.toString(), ctx.path, @errorName(err) });
            return err;
        };
        roles_owned = true;
    }
    defer {
        if (roles_owned) ctx.allocator.free(roles_csv);
    }

    try ctx.setAttr("user_id", payload.sub);
    if (payload.aud.len > 0) try ctx.setAttr("tenant_id", payload.aud);
    try ctx.setAttr("roles", roles_csv);
    return true;
}

/// Shared permission-loader helper for routes where identity attrs (`user_id`,
/// `tenant_id`, `roles`) are already populated on `ctx`. Returns `false` if it
/// already rejected the request with 500.
fn loadCatalogPermissionsForCtx(
    ctx: *api.Context,
    load: CatalogPermissionLoader,
    reject: AuthRejectFn,
) !bool {
    var roles_list = std.ArrayList([]const u8).empty;
    defer roles_list.deinit(ctx.allocator);
    if (ctx.rolesCsv()) |csv| {
        var it = std.mem.splitScalar(u8, csv, ',');
        while (it.next()) |r| {
            const trimmed = std.mem.trim(u8, r, " \t");
            if (trimmed.len > 0) try roles_list.append(ctx.allocator, trimmed);
        }
    }
    const perms_csv = load(ctx.allocator, .{
        .sub = ctx.userId() orelse "",
        .aud = ctx.tenantId() orelse "",
        .roles = roles_list.items,
    }) catch |err| {
        std.log.warn("auth perm loader failed: {s}", .{@errorName(err)});
        try reject(ctx, 500, "Failed to load permissions");
        return false;
    };
    defer ctx.allocator.free(perms_csv);
    try ctx.setAttr("permissions", perms_csv);
    return true;
}

/// Numeric JWT `sub` values `<= 0` are not identities. Non-numeric subs
/// (`u1`, `user-42`) stay valid for catalog JWT.
fn jwtSubIsNonPositiveNumeric(sub: []const u8) bool {
    const n = std.fmt.parseInt(i64, sub, 10) catch return false;
    return n <= 0;
}

fn verifyJwtLoadPermsAndNext(
    sec: *SecurityModule,
    ctx: *api.Context,
    next: api.HandlerFn,
    loader: ?CatalogPermissionLoader,
    reject: AuthRejectFn,
) !void {
    const auth = ctx.headers.get("authorization") orelse {
        try reject(ctx, 401, "Unauthorized");
        return;
    };
    const token = SecurityModule.extractBearerToken(auth) orelse {
        try reject(ctx, 401, "Unauthorized");
        return;
    };

    const payload = sec.verifyToken(token) catch |err| {
        if (noteVerifyFailure(ctx, err)) {
            try reject(ctx, 500, "Authentication unavailable");
            return;
        }
        try reject(ctx, 401, "Unauthorized");
        return;
    };
    defer sec.freePayload(payload);
    if (jwtSubIsNonPositiveNumeric(payload.sub)) {
        try reject(ctx, 401, "Unauthorized");
        return;
    }

    try ctx.setAttr("user_id", payload.sub);
    // Only set tenant attr when aud is present — an empty-string attr would
    // shadow the X-Tenant-ID fallback path and fail downstream int parsing.
    if (payload.aud.len > 0) try ctx.setAttr("tenant_id", payload.aud);
    // Comma-separated roles for permissionGate(.roles) and CatalogPermissionLoader.
    if (payload.roles.len > 0) {
        const roles_csv = try joinCsv(ctx.allocator, payload.roles);
        defer ctx.allocator.free(roles_csv);
        try ctx.setAttr("roles", roles_csv);
    } else {
        try ctx.setAttr("roles", "");
    }

    if (loader) |load| {
        const perms_csv = load(ctx.allocator, .{
            .sub = payload.sub,
            .aud = payload.aud,
            .roles = payload.roles,
        }) catch |err| {
            std.log.err("jwt perm loader failed: {s}", .{@errorName(err)});
            try reject(ctx, 500, "Failed to load permissions");
            return;
        };
        defer ctx.allocator.free(perms_csv);
        try ctx.setAttr("permissions", perms_csv);
    }

    try next(ctx);
}

const comptime_router = @import("ComptimeRouter.zig");
const Rbac = @import("../security/Rbac.zig");
const SlotPool = @import("../core/SlotPool.zig").SlotPool;

pub const JwtFromCatalogConfig = struct {
    skip_prefixes: []const []const u8 = &.{ "health", "dashboard", "openapi.json" },
    /// Rejection renderer (default: `{"code":status,"msg":…,"data":null}`).
    /// Use `envelopeReject(.thinkphp)` etc. for consumer envelope dialects.
    reject: AuthRejectFn = defaultReject,
};

/// JWT that skips when catalog marks the route `.public`, or path matches skip_prefixes.
/// Fill `slot` with `slot.set(try router.finish())` after mounts.
pub fn jwtAuthFromCatalog(security: *SecurityModule, slot: *comptime_router.CatalogSlot, config: JwtFromCatalogConfig) error{OutOfMemory}!api.Middleware {
    const Store = struct {
        sec: *SecurityModule,
        catalog_slot: *comptime_router.CatalogSlot,
        cfg: JwtFromCatalogConfig,
    };
    const stored = try std.heap.page_allocator.create(Store);
    stored.* = .{ .sec = security, .catalog_slot = slot, .cfg = config };
    return .{
        .func = struct {
            fn mw(ctx: *api.Context, next: api.HandlerFn, user_data: ?*anyopaque) anyerror!void {
                const st: *const Store = @ptrCast(@alignCast(user_data.?));
                if (comptime_router.pathHasSkipPrefix(ctx.path, st.cfg.skip_prefixes)) {
                    try next(ctx);
                    return;
                }
                if (st.catalog_slot.get()) |cat| {
                    if (cat.isPublic(ctx.method, ctx.path)) {
                        try next(ctx);
                        return;
                    }
                    if (cat.isOptionalAuth(ctx.method, ctx.path)) {
                        try attachIdentityBestEffort(st.sec, ctx);
                        try next(ctx);
                        return;
                    }
                }
                try verifyJwtLoadPermsAndNext(st.sec, ctx, next, null, st.cfg.reject);
            }
        }.mw,
        .user_data = stored,
    };
}

/// Like `jwtAuthFromCatalog`, but loads fine-grained permissions via `loader`
/// into ctx attr `permissions` (CSV). Does **not** overwrite `ctx.user_data`
/// (safe with ComptimeRouter). Pair with `permissionGateWith(..., .{ .mode = .rbac })`.
pub fn jwtAuthFromCatalogWithPermissions(
    security: *SecurityModule,
    slot: *comptime_router.CatalogSlot,
    loader: CatalogPermissionLoader,
    config: JwtFromCatalogConfig,
) error{OutOfMemory}!api.Middleware {
    const Store = struct {
        sec: *SecurityModule,
        catalog_slot: *comptime_router.CatalogSlot,
        cfg: JwtFromCatalogConfig,
        load: CatalogPermissionLoader,
    };
    const stored = try std.heap.page_allocator.create(Store);
    stored.* = .{ .sec = security, .catalog_slot = slot, .cfg = config, .load = loader };
    return .{
        .func = struct {
            fn mw(ctx: *api.Context, next: api.HandlerFn, user_data: ?*anyopaque) anyerror!void {
                const st: *const Store = @ptrCast(@alignCast(user_data.?));
                if (comptime_router.pathHasSkipPrefix(ctx.path, st.cfg.skip_prefixes)) {
                    try next(ctx);
                    return;
                }
                if (st.catalog_slot.get()) |cat| {
                    if (cat.isPublic(ctx.method, ctx.path)) {
                        try next(ctx);
                        return;
                    }
                    if (cat.isOptionalAuth(ctx.method, ctx.path)) {
                        if (try attachIdentityBestEffortWithResult(st.sec, ctx)) {
                            if (!try loadCatalogPermissionsForCtx(ctx, st.load, st.cfg.reject)) return;
                        }
                        try next(ctx);
                        return;
                    }
                }
                try verifyJwtLoadPermsAndNext(st.sec, ctx, next, st.load, st.cfg.reject);
            }
        }.mw,
        .user_data = stored,
    };
}

/// Build a `CatalogPermissionLoader` from a static `RolePermissionTable`.
/// Ignores `sub`/`aud` (role→permission map only).
///
/// Each table gets its own loader: two loaders built from two tables read their
/// own table and never each other's. See `max_table_loader_slots` for how that
/// is possible for a bare function pointer.
///
/// Returns `error.SlotPoolExhausted` when the comptime-sized pool is full —
/// raise `max_table_loader_slots`.
pub fn catalogLoaderFromTable(table: *const Rbac.RolePermissionTable) error{SlotPoolExhausted}!CatalogPermissionLoader {
    return table_loader_trampolines[try TableLoaderSlots.pool.claimOrReuse(table, sameTable)];
}

fn sameTable(a: *const Rbac.RolePermissionTable, b: *const Rbac.RolePermissionTable) bool {
    return a == b;
}

/// Number of independently-bound table loaders one process may build.
///
/// `CatalogPermissionLoader` is a bare `*const fn(allocator, input)`, and a Zig
/// function pointer carries no context — so the table has to be reached through
/// *the function itself*. Each `catalogLoaderFromTable` call claims one slot and
/// returns that slot's own trampoline, which resolves its own table and nothing
/// else.
///
/// A module-level `Holder.tbl` (the shape this replaced) is process-wide
/// instead: the second `catalogLoaderFromTable` retargeted the first loader too,
/// so two apps with two tables enforced whichever table was registered last —
/// silently, and inside the permission check rather than beside it. Giving the
/// loader a context-carrying type would fix it without a bound, but
/// `CatalogPermissionLoader` is public API (passed as a bare fn pointer by the
/// example apps, the CLI template and `docs/reference/ROUTE_TABLE.md`), so the bound is
/// the price of leaving that type — and every call site — alone.
///
/// Slots are claimed at wiring time and never released, so this bounds how many
/// loaders an application *builds*, not how many requests it serves. Past the
/// bound, `catalogLoaderFromTable` fails with `error.SlotPoolExhausted` —
/// raise this constant if an application legitimately builds more. Introspect
/// with `tableLoaderSlotsClaimed()`.
pub const max_table_loader_slots = 64;

const TableLoaderSlots = struct {
    /// One table per claimed slot; unclaimed slots stay `null` and are not
    /// reachable — their trampolines are never handed out.
    var pool: SlotPool(*const Rbac.RolePermissionTable, max_table_loader_slots) = .{};
};

/// Wiring-time budget introspection: how many of `max_table_loader_slots` are
/// already claimed (monotonic; slots are never released). Assert headroom
/// after wiring, e.g. `std.debug.assert(http.tableLoaderSlotsClaimed() <= n)`.
pub fn tableLoaderSlotsClaimed() usize {
    return TableLoaderSlots.pool.count();
}

fn TableLoaderTrampoline(comptime slot: usize) type {
    return struct {
        fn load(allocator: std.mem.Allocator, input: CatalogPermLoadInput) anyerror![]u8 {
            // Fail closed rather than guess: reaching this means the pointer was
            // used without claiming a slot. The caller
            // (`verifyJwtLoadPermsAndNext`) turns a loader error into a 500.
            const table = TableLoaderSlots.pool.get(slot) orelse return error.LoaderSlotEmpty;
            return table.permissionsCsv(allocator, input.roles);
        }
    };
}

/// One distinct function pointer per slot — the identity a bare fn pointer
/// cannot otherwise carry. Every entry reads a different slot, so they are not
/// interchangeable and no optimizer may fold them into one.
const table_loader_trampolines: [max_table_loader_slots]CatalogPermissionLoader = blk: {
    var table: [max_table_loader_slots]CatalogPermissionLoader = undefined;
    for (0..max_table_loader_slots) |i| table[i] = TableLoaderTrampoline(i).load;
    break :blk table;
};

// ==== §5  Pluggable auth backends ====

// ── Pluggable auth backends (catalog = sole bypass truth) ────────────────

/// Pluggable auth backend: verify a request and, on success, write identity
/// via `ctx.setIdentity(...)` (attrs are duped, so token payloads can be
/// freed inside `verifyFn`) and return true. Return false when
/// unauthenticated — the catalog wrapper emits the configured reject
/// envelope. Return `false` **only** for credentials you could actually judge:
/// an error means the check could not be completed (a token store that is down,
/// an allocation failure) and the stack answers 5xx rather than 401, because
/// asking the caller to re-authenticate against a backend that cannot verify
/// anything is no answer. JWT is one backend (`jwtBackend`); Redis/token-service
/// schemes implement the same shape. Keeping attr writes inside the backend
/// avoids any ownership transfer across the verify boundary.
pub const AuthBackend = struct {
    verifyFn: *const fn (ctx: *api.Context, user_data: ?*anyopaque) anyerror!bool,
    user_data: ?*anyopaque = null,
    /// Optional: load fine-grained permission codes after verify (CSV on the
    /// `permissions` attr). See `CatalogPermissionLoader`.
    loadPermissions: ?CatalogPermissionLoader = null,

    pub fn verify(self: *const AuthBackend, ctx: *api.Context) anyerror!bool {
        return self.verifyFn(ctx, self.user_data);
    }
};

pub const AuthFromCatalogConfig = struct {
    skip_prefixes: []const []const u8 = &.{ "health", "dashboard", "openapi.json" },
    /// Rejection renderer (default: `{"code":status,"msg":…,"data":null}`).
    reject: AuthRejectFn = defaultReject,
};

/// Log a verification failure and report whether the caller must treat the
/// request as *unanswered* (`true`) rather than unauthenticated (`false`).
///
/// The failures that mean "this token cannot be trusted" are the client's own
/// problem and stay on the unauthenticated side, logged at debug — every stale
/// credential on a `.public` route would otherwise fill production logs.
/// `UnknownKeyId` is unauthenticated too (re-authenticating gives the client a
/// token with a key we do hold), but it is an operator-facing signal: it means
/// the keyring dropped a key clients still have, so it goes out at warn.
/// Everything else is ours — an allocation failure, a token store that could not
/// be reached. The request was never judged, so it must not be reported as bad
/// credentials: the caller answers 5xx (on a best-effort route it fails the
/// request) instead of asking the client to re-authenticate against a server
/// that cannot verify anything.
fn noteVerifyFailure(ctx: *api.Context, err: anyerror) bool {
    switch (err) {
        // `verifyToken`: bad shape, bad signature, expired, unsupported `alg`,
        // plus the base64 failures its header/payload decode can hand back for a
        // token the client made up (since batch 130 the `url_safe_no_pad`
        // decoder collapses every decode failure to `InvalidEncoding`).
        error.InvalidToken,
        error.InvalidSignature,
        error.TokenExpired,
        error.UnsupportedAlgorithm,
        error.InvalidEncoding,
        => {
            std.log.debug("[auth] {s} {s}: token ignored ({s})", .{ ctx.method.toString(), ctx.path, @errorName(err) });
            return false;
        },
        error.UnknownKeyId => {
            std.log.warn("[auth] {s} {s}: token names an unknown kid — keyring missing a rotated key?", .{ ctx.method.toString(), ctx.path });
            return false;
        },
        else => {
            std.log.warn("[auth] {s} {s}: verification unavailable ({s})", .{ ctx.method.toString(), ctx.path, @errorName(err) });
            return true;
        },
    }
}

/// Catalog-driven auth around any `AuthBackend`: a request is skipped iff the
/// route catalog marks `(method, path)` `.public` (or matches a legacy
/// skip-prefix) — the catalog is the sole bypass truth, no parallel path
/// lists. On success sets identity attrs (`user_id` / `tenant_id` / `roles`)
/// and the optional `permissions` CSV; pair with `permissionGateWith`.
pub fn authFromCatalog(slot: *comptime_router.CatalogSlot, backend: AuthBackend, config: AuthFromCatalogConfig) error{OutOfMemory}!api.Middleware {
    const Store = struct {
        catalog_slot: *comptime_router.CatalogSlot,
        backend: AuthBackend,
        cfg: AuthFromCatalogConfig,
    };
    const stored = try std.heap.page_allocator.create(Store);
    stored.* = .{ .catalog_slot = slot, .backend = backend, .cfg = config };
    return .{
        .func = struct {
            fn mw(ctx: *api.Context, next: api.HandlerFn, user_data: ?*anyopaque) anyerror!void {
                const st: *const Store = @ptrCast(@alignCast(user_data.?));
                if (comptime_router.pathHasSkipPrefix(ctx.path, st.cfg.skip_prefixes)) {
                    try next(ctx);
                    return;
                }
                if (st.catalog_slot.get()) |cat| {
                    if (cat.isOptionalAuth(ctx.method, ctx.path)) {
                        // `.optional`: verify when a token is present, attach the
                        // identity (and permissions when verified), never reject
                        // for the token's own failures (see Auth.optional). A
                        // failure on our side is different: the backend may
                        // already have written part of an identity, so the request
                        // must not proceed as if it had none.
                        const authed = st.backend.verify(ctx) catch |err| blk: {
                            if (noteVerifyFailure(ctx, err)) return err;
                            break :blk false;
                        };
                        if (authed) {
                            if (st.backend.loadPermissions) |load| {
                                if (!try loadCatalogPermissionsForCtx(ctx, load, st.cfg.reject)) return;
                            }
                        }
                        try next(ctx);
                        return;
                    }
                    if (cat.isPublic(ctx.method, ctx.path)) {
                        // Best-effort identity on public routes: when a token is
                        // presented, verify it so handlers may *optionally*
                        // personalize (ctx.userId() / optionalPortalUser) without a
                        // second route or an "optional auth" mode. A bad token must
                        // not fail a public route, but a failure on our side must
                        // not vanish either (`noteVerifyFailure` logs it and asks
                        // for the request to fail); and this stays a real `catch`
                        // instead of a bare `catch {}` (banned by the project's own
                        // gate for I/O paths).
                        if (st.backend.verify(ctx)) |_| {} else |err| {
                            if (noteVerifyFailure(ctx, err)) return err;
                        }
                        try next(ctx);
                        return;
                    }
                }
                const authed = st.backend.verify(ctx) catch |err| {
                    if (noteVerifyFailure(ctx, err)) {
                        try st.cfg.reject(ctx, 500, "Authentication unavailable");
                        return;
                    }
                    try st.cfg.reject(ctx, 401, "Unauthorized");
                    return;
                };
                if (!authed) {
                    try st.cfg.reject(ctx, 401, "Unauthorized");
                    return;
                }
                if (st.backend.loadPermissions) |load| {
                    var roles_list = std.ArrayList([]const u8).empty;
                    defer roles_list.deinit(ctx.allocator);
                    if (ctx.rolesCsv()) |csv| {
                        var it = std.mem.splitScalar(u8, csv, ',');
                        while (it.next()) |r| {
                            const trimmed = std.mem.trim(u8, r, " \t");
                            if (trimmed.len > 0) try roles_list.append(ctx.allocator, trimmed);
                        }
                    }
                    const perms_csv = load(ctx.allocator, .{
                        .sub = ctx.userId() orelse "",
                        .aud = ctx.tenantId() orelse "",
                        .roles = roles_list.items,
                    }) catch |err| {
                        std.log.err("auth perm loader failed: {s}", .{@errorName(err)});
                        try st.cfg.reject(ctx, 500, "Failed to load permissions");
                        return;
                    };
                    defer ctx.allocator.free(perms_csv);
                    try ctx.setAttr("permissions", perms_csv);
                }
                try next(ctx);
            }
        }.mw,
        .user_data = stored,
    };
}

// ==== §6  Token extraction, JWT backend & tenant resolver ====

// ── Token extractors ──────────────────────────────────────────────────────

/// Common token carrier locations, tried in order by `extractTokenAny`.
pub const TokenSource = enum {
    /// `Authorization: Bearer <token>`.
    bearer,
    /// `X-Token: <token>` header (ThinkPHP-style; optional Bearer prefix stripped).
    x_token,
    /// `?token=` query parameter.
    query,
    /// `token=` form field (application/x-www-form-urlencoded body).
    form,
};

/// Bearer token from the `Authorization` header.
pub fn extractBearer(ctx: *const api.Context) ?[]const u8 {
    const auth = ctx.headers.get("authorization") orelse return null;
    return SecurityModule.extractBearerToken(auth);
}

/// Token from an arbitrary header (e.g. `x-token`); an optional `Bearer `
/// prefix is stripped. Returns null when the header is absent or empty.
pub fn extractHeaderToken(ctx: *const api.Context, name: []const u8) ?[]const u8 {
    const v = ctx.header(name) orelse return null;
    if (v.len == 0) return null;
    return SecurityModule.extractBearerToken(v) orelse v;
}

/// Token from a query parameter (borrowed from the parsed query map).
pub fn extractQueryToken(ctx: *const api.Context, key: []const u8) ?[]const u8 {
    const v = ctx.queryParam(key) orelse return null;
    return if (v.len == 0) null else v;
}

/// Token from a form field (borrowed from the parsed form map).
pub fn extractFormToken(ctx: *const api.Context, key: []const u8) ?[]const u8 {
    const v = ctx.formValue(key) orelse return null;
    return if (v.len == 0) null else v;
}

/// First non-empty token across `sources`, in order.
pub fn extractTokenAny(ctx: *const api.Context, sources: []const TokenSource) ?[]const u8 {
    for (sources) |s| {
        const tok: ?[]const u8 = switch (s) {
            .bearer => extractBearer(ctx),
            .x_token => extractHeaderToken(ctx, "x-token"),
            .query => extractQueryToken(ctx, "token"),
            .form => extractFormToken(ctx, "token"),
        };
        if (tok) |t| return t;
    }
    return null;
}

// ── Built-in JWT backend ──────────────────────────────────────────────────

/// Built-in JWT `AuthBackend` over `SecurityModule`; accepts Bearer and
/// `X-Token` carriers. Pair with `authFromCatalog` (+ `permissionGateWith`).
pub fn jwtBackend(security: *SecurityModule) AuthBackend {
    return .{
        .user_data = security,
        .verifyFn = struct {
            fn verify(ctx: *api.Context, user_data: ?*anyopaque) anyerror!bool {
                const sec: *SecurityModule = @ptrCast(@alignCast(user_data.?));
                const token = extractTokenAny(ctx, &.{ .bearer, .x_token }) orelse return false;
                // Ours, not the token's: a key the deployment does not hold and an
                // allocation that failed. Both leave `verifyFn` as errors —
                // `noteVerifyFailure` at the call site separates them (the keyring
                // miss is an operator signal that still answers 401, the allocation
                // failure is a 5xx). Everything else is the token itself: bad shape,
                // bad signature, expired, bad encoding.
                const payload = sec.verifyToken(token) catch |err| switch (err) {
                    error.UnknownKeyId, error.OutOfMemory => return err,
                    else => return false,
                };
                defer sec.freePayload(payload);
                if (jwtSubIsNonPositiveNumeric(payload.sub)) return false;
                const roles_csv = try joinCsv(ctx.allocator, payload.roles);
                defer ctx.allocator.free(roles_csv);
                try ctx.setIdentity(.{
                    .user_id = payload.sub,
                    .tenant_id = if (payload.aud.len > 0) payload.aud else null,
                    .roles = roles_csv,
                });
                return true;
            }
        }.verify,
    };
}

/// `jwtBackend` + fine-grained permission loading — the generic equivalent of
/// `jwtAuthFromCatalogWithPermissions`.
pub fn jwtBackendWithPermissions(security: *SecurityModule, loader: CatalogPermissionLoader) AuthBackend {
    var b = jwtBackend(security);
    b.loadPermissions = loader;
    return b;
}

// ── Tenant resolver ───────────────────────────────────────────────────────

pub const TenantResolverConfig = struct {
    /// Headers tried in order (lookup is case-insensitive): ThinkPHP-style
    /// `AppID`/`appid`, then common tenant headers.
    headers: []const []const u8 = &.{ "appid", "app-id", "x-tenant-id" },
    /// Query keys tried after headers.
    query_keys: []const []const u8 = &.{"app_id"},
    /// Context attr written on resolution.
    attr_key: []const u8 = "tenant_id",
    /// When true, an unresolved tenant rejects with 400 via `reject`.
    require: bool = false,
    /// When false (default), an existing attr (e.g. JWT `aud`) wins.
    override_existing: bool = false,
    reject: AuthRejectFn = defaultReject,
};

/// Resolves tenant from `AppID`/`appid`/`X-Tenant-Id` headers or `app_id`
/// query param into the `tenant_id` attr (M7). Register before handlers that
/// call `ctx.tenantId()`; with JWT auth, register after it so `aud` wins
/// unless `override_existing` is set.
pub fn tenantResolver(config: TenantResolverConfig) error{OutOfMemory}!api.Middleware {
    const stored = try std.heap.page_allocator.create(TenantResolverConfig);
    stored.* = config;
    return .{
        .func = struct {
            fn mw(ctx: *api.Context, next: api.HandlerFn, user_data: ?*anyopaque) anyerror!void {
                const cfg: *const TenantResolverConfig = @ptrCast(@alignCast(user_data.?));
                if (!cfg.override_existing and ctx.getAttr(cfg.attr_key) != null) {
                    try next(ctx);
                    return;
                }
                var resolved: ?[]const u8 = null;
                for (cfg.headers) |name| {
                    if (ctx.header(name)) |v| {
                        if (v.len > 0) {
                            resolved = v;
                            break;
                        }
                    }
                }
                if (resolved == null) {
                    for (cfg.query_keys) |key| {
                        if (ctx.queryParam(key)) |v| {
                            if (v.len > 0) {
                                resolved = v;
                                break;
                            }
                        }
                    }
                }
                if (resolved) |v| {
                    try ctx.setAttr(cfg.attr_key, v);
                } else if (cfg.require) {
                    try cfg.reject(ctx, 400, "Missing tenant");
                    return;
                }
                try next(ctx);
            }
        }.mw,
        .user_data = stored,
    };
}

// ==== §7  Module gate & permission gate ====

pub const ModuleGateConfig = struct {
    allowed: ?[]const []const u8 = null,
    unknown: enum { allow, deny } = .allow,
    attr_key: []const u8 = "module",
    /// Path prefixes exempt from `unknown = .deny` (infra routes living outside
    /// the ComptimeRouter catalog, e.g. health/metrics probes).
    skip_prefixes: []const []const u8 = &.{ "health", "dashboard", "openapi.json" },
    /// Renderer for the 403 (module not in `allowed`) and 404 (unknown module
    /// under `.deny`). Defaults to the legacy envelope, which itself follows the
    /// process-wide renderer — pass `.reject = problemReject` to force RFC 7807
    /// on this gate, or `.allow` plus a chain-tail middleware to style 404s
    /// yourself.
    reject: AuthRejectFn = defaultReject,
};

/// Resolves catalog module → ctx attr; optional allow-list / deny-unknown.
pub fn moduleGate(slot: *comptime_router.CatalogSlot, config: ModuleGateConfig) error{OutOfMemory}!api.Middleware {
    const Store = struct {
        catalog_slot: *comptime_router.CatalogSlot,
        cfg: ModuleGateConfig,
    };
    const stored = try std.heap.page_allocator.create(Store);
    stored.* = .{ .catalog_slot = slot, .cfg = config };
    return .{
        .func = struct {
            fn mw(ctx: *api.Context, next: api.HandlerFn, user_data: ?*anyopaque) anyerror!void {
                const st: *const Store = @ptrCast(@alignCast(user_data.?));
                const cat = st.catalog_slot.get() orelse {
                    try st.cfg.reject(ctx, 503, "Route catalog not ready");
                    return;
                };
                if (cat.moduleForMethod(ctx.method, ctx.path)) |mod| {
                    try ctx.setAttr(st.cfg.attr_key, mod);
                    if (st.cfg.allowed) |allow| {
                        var ok = false;
                        for (allow) |a| {
                            if (std.mem.eql(u8, a, mod)) {
                                ok = true;
                                break;
                            }
                        }
                        if (!ok) {
                            try st.cfg.reject(ctx, 403, "Module not allowed");
                            return;
                        }
                    }
                } else if (st.cfg.unknown == .deny) {
                    if (!comptime_router.pathHasSkipPrefix(ctx.path, st.cfg.skip_prefixes)) {
                        try st.cfg.reject(ctx, 404, "Unknown route module");
                        return;
                    }
                }
                try next(ctx);
            }
        }.mw,
        .user_data = stored,
    };
}

/// `permission` may be a single code or OR-alternatives separated by `|`.
/// Delegates to `Rbac.exprMatchesCsv` so the gate and the handler-side
/// `Context.permissionMatches` cannot diverge.
pub fn permissionMatchesRoles(roles_csv: []const u8, permission: []const u8) bool {
    return Rbac.exprMatchesCsv(roles_csv, permission);
}

/// See `permissionMatchesRoles`. Delegates to `Rbac.exprMatchesAuthInfo`.
pub fn permissionMatchesAuthInfo(auth: *const Rbac.AuthInfo, permission: []const u8) bool {
    return Rbac.exprMatchesAuthInfo(auth, permission);
}

/// Handler-side counterpart of `permissionGateWith`.
///
/// A gate may accept `portal:user|portal:shop` (OR), after which the handler
/// often still needs to know *which* branch this request satisfied — to pick a
/// response shape, or to run a portal-specific check. Re-implementing the match
/// in the handler is how a route that accepts both portals ends up 403-ing one
/// of them.
///
/// `expr` is the route's expression verbatim. Any attached identity source may
/// satisfy it (AuthInfo, `permissions` attr, `roles` attr).
pub fn permissionMatchesContext(ctx: *const api.Context, expr: []const u8) bool {
    return ctx.permissionMatches(expr);
}

/// `permissionMatchesContext` pinned to one gate's exact semantics — same mode
/// and attr names, so the handler's answer cannot differ from the gate's:
///
///   `http.permissionMatchesWith(ctx, expr, .{ .mode = .rbac })`
///
/// In `.rbac` mode an attached `AuthInfo` is authoritative (the gate does not
/// fall back to the attr), and in `.roles` mode only the roles attr is read.
pub fn permissionMatchesWith(ctx: *const api.Context, expr: []const u8, config: PermissionGateConfig) bool {
    return switch (config.mode) {
        .roles => Rbac.exprMatchesCsv(ctx.getAttr(config.role_attr) orelse "", expr),
        .rbac => blk: {
            if (ctx.authInfo(Rbac.AuthInfo)) |ai| break :blk Rbac.exprMatchesAuthInfo(ai, expr);
            const perms = ctx.getAttr(config.permission_attr) orelse break :blk false;
            break :blk Rbac.exprMatchesCsv(perms, expr);
        },
    };
}

pub const PermissionMode = enum {
    /// Match `RouteMeta.permission` against JWT role names (legacy v1.1).
    roles,
    /// Match against fine-grained permission codes (`permissions` attr and/or AuthInfo).
    rbac,
};

pub const PermissionGateConfig = struct {
    mode: PermissionMode = .roles,
    /// Context attr holding comma-separated JWT roles (set by jwtAuth*).
    role_attr: []const u8 = "roles",
    /// Context attr holding comma-separated permission codes (set by jwtAuthFromCatalogWithPermissions).
    permission_attr: []const u8 = "permissions",
    /// When true, writes matched permission expression to ctx attr `permission`.
    set_permission_attr: bool = true,
    /// When true, routes without a `RouteMeta.permission` are DENIED (403)
    /// instead of passing through. Public routes always pass. Default
    /// `false` = allow-unannotated (current behavior).
    deny_by_default: bool = false,
    /// Rejection renderer (default: `{"code":status,"msg":…,"data":null}`).
    reject: AuthRejectFn = defaultReject,
};

/// Enforces `RouteMeta.permission` (default mode = JWT roles, `|` = OR).
/// Skips public routes and paths without a permission.
pub fn permissionGate(slot: *comptime_router.CatalogSlot) error{OutOfMemory}!api.Middleware {
    return permissionGateWith(slot, .{});
}

pub fn permissionGateWith(slot: *comptime_router.CatalogSlot, config: PermissionGateConfig) error{OutOfMemory}!api.Middleware {
    const Store = struct {
        catalog_slot: *comptime_router.CatalogSlot,
        cfg: PermissionGateConfig,
    };
    // One store per call — a function-level `var` would be process-wide, so a
    // second gate (another server, another catalog slot, another `.mode`) would
    // silently overwrite this one's slot and config. Same shape as
    // `jwtAuthFromCatalog*` / `authFromCatalog` / `tenantResolver` / `moduleGate`.
    const stored = try std.heap.page_allocator.create(Store);
    stored.* = .{ .catalog_slot = slot, .cfg = config };
    return .{
        .func = struct {
            fn mw(ctx: *api.Context, next: api.HandlerFn, user_data: ?*anyopaque) anyerror!void {
                const st: *const Store = @ptrCast(@alignCast(user_data.?));
                const cat = st.catalog_slot.get() orelse {
                    // No catalog = the gate cannot know whether this route is
                    // public, what permission it needs, or whether it is even
                    // registered. It used to call `next` here, which let a
                    // request through un-permission-checked whenever the slot
                    // was not filled (or was filled by a different server).
                    // Rejecting is the fail-closed twin of `jwtAuthFromCatalog*`,
                    // which forces authentication in exactly this state; a gate
                    // has no token to require, so it refuses instead. 503 (and
                    // not 403) keeps a wiring mistake from being read as a
                    // genuine permission denial — same status and wording as
                    // `openApiFromCatalog` for the same condition.
                    try st.cfg.reject(ctx, 503, "Route catalog not ready");
                    return;
                };
                if (cat.isPublic(ctx.method, ctx.path)) {
                    try next(ctx);
                    return;
                }
                // `.optional` routes are public for *auth* purposes but may still
                // carry permission/role metadata, so they fall through to the
                // checks below exactly like `.jwt`.
                // Route-level portal roles (RouteMeta.roles, `|` = OR): matched
                // against the identity roles attr before fine-grained permission.
                if (cat.rolesFor(ctx.method, ctx.path)) |route_roles| {
                    const roles = ctx.getAttr(st.cfg.role_attr) orelse "";
                    if (!permissionMatchesRoles(roles, route_roles)) {
                        try st.cfg.reject(ctx, 403, "Forbidden");
                        return;
                    }
                }
                const perm = cat.permissionFor(ctx.method, ctx.path) orelse {
                    if (st.cfg.deny_by_default) {
                        try st.cfg.reject(ctx, 403, "Forbidden");
                        return;
                    }
                    try next(ctx);
                    return;
                };

                const allowed = switch (st.cfg.mode) {
                    .roles => blk: {
                        const roles = ctx.getAttr(st.cfg.role_attr) orelse break :blk false;
                        break :blk permissionMatchesRoles(roles, perm);
                    },
                    .rbac => blk: {
                        if (ctx.authInfo(Rbac.AuthInfo)) |ai| {
                            break :blk permissionMatchesAuthInfo(ai, perm);
                        }
                        const perms = ctx.getAttr(st.cfg.permission_attr) orelse break :blk false;
                        break :blk permissionMatchesRoles(perms, perm);
                    },
                };
                if (!allowed) {
                    try st.cfg.reject(ctx, 403, "Forbidden");
                    return;
                }
                if (st.cfg.set_permission_attr) {
                    try ctx.setAttr("permission", perm);
                }
                try next(ctx);
            }
        }.mw,
        .user_data = stored,
    };
}

// ==== §8  CSRF & security headers ====

/// Constant-time byte-slice comparison for CSRF tokens.
///
/// Zig 0.17's `std.crypto.timing_safe.eql` only accepts arrays/vectors, so the
/// slice loop is spelled out here (the same shape as `security.PasswordEncoder`).
/// The value a client sends must not decide how long the check takes beyond the
/// single "all bytes equal" bit — that bit is the accept/reject decision itself.
fn constantTimeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, 0..) |x, i| diff |= x ^ b[i];
    // `diff -% 1` borrows to 0xFF exactly when every byte matched; widening to
    // u16 and shifting by 8 turns that into the branchless answer.
    const widened: u16 = diff;
    return (widened -% 1) >> 8 != 0;
}

/// CSRF protection: double-submit cookie **plus** an Origin/Referer gate.
///
/// GET/HEAD/OPTIONS pass through. State-changing methods require an
/// `X-CSRF-Token` header matching the `csrf_token` cookie — compared in
/// constant time — and, when the request carries `Origin` (or a degraded
/// `Referer`), a value naming this server.
///
/// Why the origin gate: plain double-submit is only as strong as the cookie
/// jar. Anyone who can write `csrf_token` on the parent domain — a sibling
/// app, a taken-over subdomain, any page that forgot `__Host-` / domain
/// scoping — can forge both halves of the pair, so the token check alone does
/// not stop a cross-site POST. `Origin` is set by the browser and cannot be
/// forged by page script, so comparing it closes that path.
///
/// Requests with neither header keep the token-only behaviour: CLIs, cron
/// jobs, server-to-server callers and most test harnesses send no `Origin`
/// (browsers always do for a cross-site POST), and rejecting them would be a
/// wire-level break, not a security win.
///
/// The origin gate compares against `Host` only. `X-Forwarded-Host` /
/// `X-Forwarded-Proto` are **not** consulted unless the application opts in via
/// `csrfWith(.{ .trust_forwarded_host = true })` — they are client-supplied
/// headers, so trusting them by default let any client that can set a header
/// name its own origin on both sides of the comparison. A TLS-terminating
/// reverse proxy must therefore either preserve the public `Host`, or be one
/// that overwrites the forwarded headers and opt in explicitly.
///
/// For the plain (`csrf()`) token: it is **not** signed, so it stops a
/// cross-site POST through `Origin` but not an attacker who can write both
/// halves of the pair. Opt into `csrfWith(.{ .sign_key = … })` to make the
/// cookie half unforgeable; see `CsrfConfig` for what signing does and does not
/// cover. Failure is always `403`, and every token branch shares one message.
///
/// Behaviour change (v0.33.x): `X-Forwarded-Host` / `X-Forwarded-Proto` used to
/// be honoured unconditionally. A deployment that relied on them — a front proxy
/// rewriting `Host` to an internal name — must now either preserve the public
/// `Host` or pass `csrfWith(.{ .trust_forwarded_host = true })`; without one of
/// those, state-changing browser requests are refused with `403`.
pub fn csrf() error{OutOfMemory}!api.Middleware {
    return csrfWith(.{});
}

/// `csrf` configuration — see the field docs for the two hardening switches.
pub const CsrfConfig = struct {
    /// Honour `X-Forwarded-Host` / `X-Forwarded-Proto` when matching the
    /// browser-supplied origin. **Default `false`.**
    ///
    /// Turning this on hands the origin comparison a value the client controls
    /// unless the header is guaranteed to be overwritten in transit: a browser
    /// can send `X-Forwarded-Host` whenever the app's CORS policy admits that
    /// header name (or when it is a same-origin request), and `Origin:
    /// https://evil.example.com` + `X-Forwarded-Host: evil.example.com` then
    /// matches itself.
    ///
    /// Only set it behind a proxy you control that **overwrites** both headers
    /// on every request (nginx `proxy_set_header`, Envoy `host_rewrite`, …) and
    /// never forwards a client-supplied value. Prefer keeping the public `Host`
    /// intact; then this flag is not needed at all.
    trust_forwarded_host: bool = false,

    /// HMAC-SHA256 key for a **signed** double-submit token, shape
    /// `nonce.signature` (see `csrfMintSignedToken`). `null` (the default)
    /// keeps the plain unsigned shape.
    ///
    /// Signing is what makes the cookie half unforgeable. Plain double-submit
    /// accepts any pair an attacker can put in place — writing `csrf_token` on
    /// the parent domain is enough — because both halves then come from the
    /// attacker. With a key, only a token this server minted verifies.
    ///
    /// It does **not** bind the token to a session: it stops *forging*, not
    /// *replaying* a token an attacker has already observed, and it carries no
    /// expiry. Binding would need a session id (or a timestamped nonce) in the
    /// wire format, which is an application-level migration.
    ///
    /// The key bytes are caller-owned and must outlive the middleware (same
    /// contract as `jwtAuth`'s secret) — inject them from `AppSecurity` /
    /// `SecretsManager`, never from a constant in the framework. A non-null but
    /// **empty** key is treated as a configuration error: signing is disabled
    /// with a warning rather than shipping tokens anyone can forge.
    sign_key: ?[]const u8 = null,
};

/// Per-instance CSRF configuration carried on `user_data` (see `csrfWith`).
const CsrfStore = struct {
    config: CsrfConfig,
};

/// CSRF middleware with explicit configuration. `csrf()` is exactly
/// `csrfWith(.{})`, so the defaults are the conservative ones.
pub fn csrfWith(config: CsrfConfig) error{OutOfMemory}!api.Middleware {
    var resolved = config;
    if (resolved.sign_key) |key| {
        if (key.len == 0) {
            std.log.warn("[csrf] sign_key is empty: token signing disabled (an empty key is public, so every token would be forgeable)", .{});
            resolved.sign_key = null;
        }
    }
    if (resolved.trust_forwarded_host) {
        std.log.warn("[csrf] trust_forwarded_host=true: X-Forwarded-Host/Proto are trusted — the front proxy must overwrite them on every request", .{});
    }
    // Per-instance configuration on `user_data` (allocated once, process
    // lifetime), like `cors` / `securityHeaders`: two middleware registrations
    // with different configs must not share state.
    const stored = try std.heap.page_allocator.create(CsrfStore);
    stored.* = .{ .config = resolved };
    return .{
        .func = struct {
            fn mw(ctx: *api.Context, next: api.HandlerFn, user_data: ?*anyopaque) anyerror!void {
                // No fallback to the defaults when `user_data` is missing: that
                // would let a call spelled `csrfWith(.{ .sign_key = k })` run
                // unsigned — a silent downgrade. `.?` (the same shape `cors` and
                // `securityHeaders` use) panics on a missing handle instead of
                // being undefined behaviour in ReleaseFast.
                const st: *const CsrfStore = @ptrCast(@alignCast(user_data.?));
                switch (ctx.method) {
                    .GET, .HEAD, .OPTIONS => return next(ctx),
                    else => {
                        if (!csrfOriginAllowed(ctx, st.config.trust_forwarded_host)) {
                            try ctx.sendError(403, "CSRF origin mismatch");
                            return;
                        }
                        const header_token = ctx.header("x-csrf-token") orelse "";
                        const cookie_token = csrfCookieToken(ctx.header("cookie") orelse "") orelse "";
                        // One message for every branch below — missing token,
                        // cookie/header mismatch, bad token shape, bad
                        // signature — so the reply never says which one failed.
                        const matched = if (st.config.sign_key) |key|
                            cookie_token.len > 0 and constantTimeEql(cookie_token, header_token) and csrfSignedTokenValid(header_token, key)
                        else
                            cookie_token.len > 0 and constantTimeEql(cookie_token, header_token);
                        if (!matched) {
                            try ctx.sendError(403, "CSRF token mismatch");
                            return;
                        }
                        return next(ctx);
                    },
                }
            }
        }.mw,
        .user_data = stored,
    };
}

/// Nonce width of a signed CSRF token, in bytes, and the hex length it encodes
/// to (`csrfMintSignedToken`).
const csrf_nonce_bytes = 32;
const csrf_hex_len = csrf_nonce_bytes * 2;

/// Mint a signed CSRF token: `nonce-hex + "." + HMAC-SHA256(key, nonce)-hex`,
/// 129 bytes for the built-in shape.
///
/// The nonce comes from `std.Io.randomSecure` — fresh OS entropy on every call,
/// no process-wide seed that one observed token would reveal. The HMAC is taken
/// over the nonce **text** as it appears in the token, which is what fixes the
/// wire format for other implementations.
///
/// Serve the returned string as the `csrf_token` cookie (the framework has no
/// cookie helper — `ctx.setHeader("Set-Cookie", …)` in a handler or an
/// `HttpOnly`-free helper of your own) *and* hand it to the page (meta tag or
/// response body) for the `X-CSRF-Token` header; verify it with
/// `csrfWith(.{ .sign_key = key })` using the same key. The caller owns the
/// returned slice.
pub fn csrfMintSignedToken(allocator: std.mem.Allocator, io: std.Io, sign_key: []const u8) ![]u8 {
    var nonce_bytes: [csrf_nonce_bytes]u8 = undefined;
    try std.Io.randomSecure(io, &nonce_bytes);
    const nonce = std.fmt.bytesToHex(nonce_bytes, .lower);
    var mac: [std.crypto.auth.hmac.sha2.HmacSha256.mac_length]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, &nonce, sign_key);
    return allocator.print("{s}.{s}", .{ nonce, std.fmt.bytesToHex(mac, .lower) });
}

/// Is `token` a well-shaped signed token whose HMAC matches `sign_key`?
///
/// Shape (`nonce.signature`, exactly one dot, non-empty nonce, hex signature of
/// the right width) and signature failures are all `false`; the caller renders a
/// single message for every branch, so a rejected request does not disclose
/// which check failed. The signature comparison itself is constant time.
fn csrfSignedTokenValid(token: []const u8, sign_key: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, token, '.') orelse return false;
    const nonce = token[0..dot];
    const sig_text = token[dot + 1 ..];
    if (nonce.len == 0) return false;
    if (sig_text.len != csrf_hex_len) return false;
    var sig: [std.crypto.auth.hmac.sha2.HmacSha256.mac_length]u8 = undefined;
    // A non-hex signature is a malformed token, not a runtime failure: reject
    // it here instead of letting the hex decoder's error escape.
    _ = std.fmt.hexToBytes(&sig, sig_text) catch return false;
    var expected: [std.crypto.auth.hmac.sha2.HmacSha256.mac_length]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&expected, nonce, sign_key);
    return constantTimeEql(&expected, &sig);
}

/// Value of `csrf_token` in a `Cookie` header, or `null` when absent or blank.
/// The first occurrence wins: the header is a list, and a proxy (or a sibling
/// app on the parent domain) can append another one after it.
fn csrfCookieToken(cookie_header: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, cookie_header, ';');
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " ");
        if (std.mem.startsWith(u8, trimmed, "csrf_token=")) {
            const token = trimmed["csrf_token=".len..];
            return if (token.len > 0) token else null;
        }
    }
    return null;
}

/// `scheme` + authority split out of an `Origin`/`Referer` value.
const OriginValue = struct { scheme: []const u8, host: []const u8 };

/// Parse `scheme://host[:port]` out of `Origin` / `Referer`.
///
/// `null` for anything that is not a plain http(s) origin — including the
/// literal `null` a sandboxed iframe (or a `data:` / `file:` page) sends, which
/// is a shape only a hostile embedding produces.
fn parseOrigin(raw: []const u8) ?OriginValue {
    const trimmed = std.mem.trim(u8, raw, " \t");
    // `Origin` holds a single value; a proxy that rewrites headers may append a
    // list, in which case the first entry is the originating one.
    const value = if (std.mem.indexOfScalar(u8, trimmed, ',')) |comma|
        std.mem.trim(u8, trimmed[0..comma], " \t")
    else
        trimmed;
    if (value.len == 0 or std.mem.eql(u8, value, "null")) return null;

    const sep = std.mem.indexOf(u8, value, "://") orelse return null;
    const scheme = value[0..sep];
    if (!std.ascii.eqlIgnoreCase(scheme, "http") and !std.ascii.eqlIgnoreCase(scheme, "https")) return null;

    var rest = value[sep + 3 ..];
    // `Referer` is a full URL; keep only the authority.
    if (std.mem.indexOfAny(u8, rest, "/?#")) |end| rest = rest[0..end];
    if (rest.len == 0) return null;
    // `user@host` never appears in a browser-sent origin and would hide the
    // real host behind a decoy one.
    if (std.mem.indexOfScalar(u8, rest, '@') != null) return null;
    return .{ .scheme = scheme, .host = rest };
}

const HostPort = struct { host: []const u8, port: ?[]const u8 };

/// Split `host[:port]`, keeping IPv6 literals (`[::1]:8080`) intact and
/// dropping a trailing DNS dot.
fn splitHostPort(raw: []const u8) HostPort {
    var h = std.mem.trim(u8, raw, " \t");
    var port: ?[]const u8 = null;
    if (h.len > 1 and h[0] == '[') {
        if (std.mem.indexOfScalar(u8, h, ']')) |close| {
            if (close + 1 < h.len and h[close + 1] == ':') port = h[close + 2 ..];
            h = h[0 .. close + 1];
        }
    } else if (std.mem.lastIndexOfScalar(u8, h, ':')) |colon| {
        // Exactly one `:` separates a port. Several means an unbracketed IPv6
        // address, which is not a legal `Host` value: leave it whole (it then
        // simply fails to match anything) instead of guessing where the split is.
        if (std.mem.indexOfScalar(u8, h, ':').? == colon) {
            port = h[colon + 1 ..];
            h = h[0..colon];
        }
    }
    if (port) |p| {
        if (p.len == 0) port = null;
    }
    while (h.len > 1 and h[h.len - 1] == '.') h = h[0 .. h.len - 1];
    return .{ .host = h, .port = port };
}

/// Same host and same effective port? Browsers omit default ports from
/// `Origin`; proxies routinely leave `:443` in `Host`, so `example.com:443`
/// and `https://example.com` must count as one origin.
fn hostMatches(expected_raw: []const u8, origin_host_raw: []const u8, origin_scheme: []const u8) bool {
    const expected = splitHostPort(expected_raw);
    const origin = splitHostPort(origin_host_raw);
    if (!std.ascii.eqlIgnoreCase(expected.host, origin.host)) return false;
    const default_port = if (std.ascii.eqlIgnoreCase(origin_scheme, "https")) "443" else "80";
    return std.mem.eql(u8, expected.port orelse default_port, origin.port orelse default_port);
}

/// Match the origin against a comma-separated proxy host list
/// (`X-Forwarded-Host`): any entry may be the one a fronting proxy set.
fn forwardedHostMatches(list: []const u8, origin_host: []const u8, origin_scheme: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |part| {
        const candidate = std.mem.trim(u8, part, " \t");
        if (candidate.len == 0) continue;
        if (hostMatches(candidate, origin_host, origin_scheme)) return true;
    }
    return false;
}

/// A header value, treating a blank one as absent: `Origin:` with an empty
/// value is how some clients spell "not applicable", and the `Referer`
/// fallback should still get its turn.
fn nonBlank(value: ?[]const u8) ?[]const u8 {
    const v = value orelse return null;
    return if (std.mem.trim(u8, v, " \t").len > 0) v else null;
}

/// First non-empty entry of a comma-separated proxy header value.
fn firstForwardedValue(raw: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |part| {
        const value = std.mem.trim(u8, part, " \t");
        if (value.len > 0) return value;
    }
    return null;
}

/// Origin/Referer gate for state-changing requests.
///
/// `true` when the request carries neither header (see `csrf`), or when the
/// browser-supplied origin names *some* candidate host this server answers for —
/// the candidates are tried in turn and one match is enough. With no candidate
/// at all (HTTP/1.0 shape, bare test context) the token check decides rather
/// than the request being refused.
///
/// Only `Host` is a candidate by default. `X-Forwarded-Host` /
/// `X-Forwarded-Proto` enter the comparison only when `trust_forwarded` is set
/// (`CsrfConfig.trust_forwarded_host`): the Context carries no listener or TLS
/// identity of its own, so behind a TLS-terminating proxy the backend name
/// (`127.0.0.1:8080`) never equals the browser's origin — but those headers are
/// client-supplied unless the front proxy overwrites them, which is why the
/// application has to say so explicitly.
fn csrfOriginAllowed(ctx: *api.Context, trust_forwarded: bool) bool {
    const raw = nonBlank(ctx.header("origin")) orelse nonBlank(ctx.header("referer")) orelse return true;
    const origin = parseOrigin(raw) orelse return false;

    var have_candidate = false;
    if (trust_forwarded) {
        // Scheme is checkable only when a proxy told us the client-facing one:
        // without that header the framework has no view of TLS, and the host
        // check below is the load-bearing part.
        if (ctx.header("x-forwarded-proto")) |proto| {
            if (firstForwardedValue(proto)) |scheme| {
                if (!std.ascii.eqlIgnoreCase(scheme, origin.scheme)) return false;
            }
        }
        if (ctx.header("x-forwarded-host")) |forwarded| {
            have_candidate = true;
            if (forwardedHostMatches(forwarded, origin.host, origin.scheme)) return true;
        }
    }
    if (ctx.header("host")) |host| {
        have_candidate = true;
        if (hostMatches(host, origin.host, origin.scheme)) return true;
    }
    return !have_candidate;
}

/// Security response header pair.
pub const SecurityHeader = struct {
    name: []const u8,
    value: []const u8,
};

/// Baseline Content-Security-Policy carried by the opt-in `securityHeaders`
/// middleware. See `defaultSecurityHeaders` for why it is *not* part of the
/// data-only default set.
pub const defaultCsp = "object-src 'none'; base-uri 'self'; frame-ancestors 'none'";

/// Production-grade default security headers (HSTS, frame/type protections,
/// referrer policy) — deliberately **without** a Content-Security-Policy.
///
/// These are the headers that cannot change how a page renders, so they are
/// safe to hand out as data (`zmodu.security.defaultHeaders` aliases this
/// set). A CSP is the one header that *can* break a working site — inline
/// `<script>`, CDN assets, `data:` images all stop loading under a policy that
/// does not name them — so it is not imposed here; an application that wants a
/// policy opts into `securityHeaders`, which supplies `defaultCsp`.
pub const defaultSecurityHeaders = [_]SecurityHeader{
    .{ .name = "Strict-Transport-Security", .value = "max-age=31536000; includeSubDomains" },
    .{ .name = "X-Frame-Options", .value = "DENY" },
    .{ .name = "X-Content-Type-Options", .value = "nosniff" },
    .{ .name = "Referrer-Policy", .value = "strict-origin-when-cross-origin" },
    .{ .name = "X-Permitted-Cross-Domain-Policies", .value = "none" },
    .{ .name = "X-Download-Options", .value = "noopen" },
    .{ .name = "X-DNS-Prefetch-Control", .value = "off" },
};

/// `defaultSecurityHeaders` plus `defaultCsp` — what `securityHeaders(null)`
/// installs, and the set `defaultCsp` is meant to be tightened from.
pub const defaultSecurityHeadersWithCsp = defaultSecurityHeaders ++ [_]SecurityHeader{
    .{ .name = "Content-Security-Policy", .value = defaultCsp },
};

/// Injects security response headers on every response. `null` uses the
/// built-in defaults plus `defaultCsp`; pass a custom slice for a tailored
/// policy (the middleware then sends exactly that slice — no CSP unless the
/// caller included one).
///
/// The built-in CSP is the hardening subset that cannot break rendering:
/// `object-src 'none'` (no plugin/`<embed>` documents), `base-uri 'self'`
/// (an injected `<base href>` cannot move relative URLs off-site) and
/// `frame-ancestors 'none'` (the CSP twin of the `X-Frame-Options: DENY`
/// already in the defaults). No `default-src` / `script-src` / `style-src` /
/// `form-action` here: those are policies only the application can get right —
/// they decide whether its inline scripts, CDNs and payment redirect forms
/// keep working. Add them by passing your own slice.
///
/// One store per call (like `cors` / `moduleGate`): a function-level `var` would
/// be process-wide, so a second `securityHeaders(custom)` in the same process
/// would silently retarget the first middleware's headers too.
pub fn securityHeaders(headers: ?[]const SecurityHeader) error{OutOfMemory}!api.Middleware {
    const Store = struct {
        headers: []const SecurityHeader,
    };
    const stored = try std.heap.page_allocator.create(Store);
    stored.* = .{ .headers = headers orelse &.{} };
    return .{
        .func = struct {
            fn mw(ctx: *api.Context, next: api.HandlerFn, user_data: ?*anyopaque) anyerror!void {
                const st: *const Store = @ptrCast(@alignCast(user_data.?));
                const hdrs: []const SecurityHeader = if (st.headers.len > 0) st.headers else &defaultSecurityHeadersWithCsp;
                for (hdrs) |h| {
                    try ctx.setHeader(h.name, h.value);
                }
                try next(ctx);
            }
        }.mw,
        .user_data = stored,
    };
}

// ==== §9  Tests ====

test "csrf rejects state-changing requests without a matching token" {
    const allocator = std.testing.allocator;
    const mw = try csrf();
    var ctx = try api.Context.init(allocator, .POST, "/api/orders");
    defer ctx.deinit();
    try ctx.headers.put(try allocator.dupe(u8, "cookie"), try allocator.dupe(u8, "csrf_token=abc"));
    try mw.func(&ctx, struct {
        fn h(_: *api.Context) anyerror!void {}
    }.h, mw.user_data);
    try std.testing.expectEqual(@as(u16, 403), ctx.status_code);
    try std.testing.expect(ctx.responded);
}

test "csrf allows matching double-submit tokens" {
    const allocator = std.testing.allocator;
    const mw = try csrf();
    var ctx = try api.Context.init(allocator, .POST, "/api/orders");
    defer ctx.deinit();
    try ctx.headers.put(try allocator.dupe(u8, "cookie"), try allocator.dupe(u8, "csrf_token=tok123"));
    try ctx.headers.put(try allocator.dupe(u8, "x-csrf-token"), try allocator.dupe(u8, "tok123"));
    const State = struct {
        var reached = false;
    };
    try mw.func(&ctx, struct {
        fn h(_: *api.Context) anyerror!void {
            State.reached = true;
        }
    }.h, mw.user_data);
    try std.testing.expect(State.reached);
    try std.testing.expectEqual(@as(u16, 200), ctx.status_code);
}

test "csrf rejects a cross-origin Origin even with a matching double-submit token" {
    const allocator = std.testing.allocator;
    var ctx = try api.Context.init(allocator, .POST, "/api/orders");
    defer ctx.deinit();
    try putRequestHeader(&ctx, "cookie", "csrf_token=tok123");
    try putRequestHeader(&ctx, "x-csrf-token", "tok123");
    try putRequestHeader(&ctx, "host", "app.example.com");
    try putRequestHeader(&ctx, "origin", "https://evil.example.com");

    const S = struct {
        var reached: bool = false;
    };
    S.reached = false;
    const mw = try csrf();
    try mw.func(&ctx, struct {
        fn n(c: *api.Context) anyerror!void {
            _ = c;
            S.reached = true;
        }
    }.n, mw.user_data);

    try std.testing.expectEqual(@as(u16, 403), ctx.status_code);
    try std.testing.expect(ctx.responded);
    try std.testing.expect(!S.reached);
}

test "csrf accepts same-origin Origin and leaves missing Origin/Referer alone" {
    const allocator = std.testing.allocator;
    const mw = try csrf();
    const next = struct {
        fn n(_: *api.Context) anyerror!void {}
    }.n;

    // Same-origin: browser fetch/XHR from the site itself.
    {
        var ctx = try api.Context.init(allocator, .POST, "/api/orders");
        defer ctx.deinit();
        try putRequestHeader(&ctx, "cookie", "csrf_token=tok123");
        try putRequestHeader(&ctx, "x-csrf-token", "tok123");
        try putRequestHeader(&ctx, "host", "app.example.com");
        try putRequestHeader(&ctx, "origin", "https://app.example.com");
        try mw.func(&ctx, next, mw.user_data);
        try std.testing.expect(!ctx.responded);
    }
    // No Origin, no Referer: CLI / cron / server-to-server keep the old
    // token-only behaviour (CSRF defends browsers, not these clients).
    {
        var ctx = try api.Context.init(allocator, .POST, "/api/orders");
        defer ctx.deinit();
        try putRequestHeader(&ctx, "cookie", "csrf_token=tok123");
        try putRequestHeader(&ctx, "x-csrf-token", "tok123");
        try mw.func(&ctx, next, mw.user_data);
        try std.testing.expect(!ctx.responded);
    }
    // Referer fallback carries a full URL, path included; the default port is
    // omitted by browsers and often present in `Host`.
    {
        var ctx = try api.Context.init(allocator, .DELETE, "/api/orders/7");
        defer ctx.deinit();
        try putRequestHeader(&ctx, "cookie", "csrf_token=tok123");
        try putRequestHeader(&ctx, "x-csrf-token", "tok123");
        try putRequestHeader(&ctx, "host", "app.example.com:443");
        try putRequestHeader(&ctx, "referer", "https://app.example.com/admin/orders?page=2");
        try mw.func(&ctx, next, mw.user_data);
        try std.testing.expect(!ctx.responded);
    }
    // A blank `Origin:` counts as absent, so the same-origin Referer still gets
    // its turn instead of the request being refused on an empty value.
    {
        var ctx = try api.Context.init(allocator, .PUT, "/api/orders/7");
        defer ctx.deinit();
        try putRequestHeader(&ctx, "cookie", "csrf_token=tok123");
        try putRequestHeader(&ctx, "x-csrf-token", "tok123");
        try putRequestHeader(&ctx, "host", "app.example.com");
        try putRequestHeader(&ctx, "origin", "");
        try putRequestHeader(&ctx, "referer", "https://app.example.com/admin/orders");
        try mw.func(&ctx, next, mw.user_data);
        try std.testing.expect(!ctx.responded);
    }
}

test "csrf rejects Origin null, decoy userinfo and a cross-host Referer" {
    const allocator = std.testing.allocator;
    const mw = try csrf();
    const next = struct {
        fn n(_: *api.Context) anyerror!void {}
    }.n;
    // Each value is a shape a hostile page can produce (or a sandboxed iframe):
    // `null`, an authority hiding behind userinfo, another host, garbage.
    const bad_origins = [_][]const u8{
        "null",
        "https://app.example.com@evil.example.com",
        "https://evil.example.com",
        "https://evil.example.com:auth",
        "app.example.com",
    };
    for (bad_origins) |bad| {
        var ctx = try api.Context.init(allocator, .POST, "/api/orders");
        defer ctx.deinit();
        try putRequestHeader(&ctx, "cookie", "csrf_token=tok123");
        try putRequestHeader(&ctx, "x-csrf-token", "tok123");
        try putRequestHeader(&ctx, "host", "app.example.com");
        try putRequestHeader(&ctx, "origin", bad);
        try mw.func(&ctx, next, mw.user_data);
        try std.testing.expectEqual(@as(u16, 403), ctx.status_code);
    }

    var ctx = try api.Context.init(allocator, .POST, "/api/orders");
    defer ctx.deinit();
    try putRequestHeader(&ctx, "cookie", "csrf_token=tok123");
    try putRequestHeader(&ctx, "x-csrf-token", "tok123");
    try putRequestHeader(&ctx, "host", "app.example.com");
    try putRequestHeader(&ctx, "referer", "https://evil.example.com/admin");
    try mw.func(&ctx, next, mw.user_data);
    try std.testing.expectEqual(@as(u16, 403), ctx.status_code);
}

test "csrf compares against X-Forwarded-Host and X-Forwarded-Proto behind a proxy" {
    const allocator = std.testing.allocator;
    // Only the explicit opt-in consults the forwarded headers.
    const mw = try csrfWith(.{ .trust_forwarded_host = true });
    const next = struct {
        fn n(_: *api.Context) anyerror!void {}
    }.n;

    // TLS terminated in front: the backend sees 127.0.0.1, the browser sees
    // https://app.example.com. The proxy headers make that same-origin.
    {
        var ctx = try api.Context.init(allocator, .POST, "/api/orders");
        defer ctx.deinit();
        try putRequestHeader(&ctx, "cookie", "csrf_token=tok123");
        try putRequestHeader(&ctx, "x-csrf-token", "tok123");
        try putRequestHeader(&ctx, "host", "127.0.0.1:8080");
        try putRequestHeader(&ctx, "x-forwarded-host", "app.example.com");
        try putRequestHeader(&ctx, "x-forwarded-proto", "https");
        try putRequestHeader(&ctx, "origin", "https://app.example.com");
        try mw.func(&ctx, next, mw.user_data);
        try std.testing.expect(!ctx.responded);
    }
    // The proxy says the request arrived over http while the browser claims
    // https: not the same origin.
    {
        var ctx = try api.Context.init(allocator, .POST, "/api/orders");
        defer ctx.deinit();
        try putRequestHeader(&ctx, "cookie", "csrf_token=tok123");
        try putRequestHeader(&ctx, "x-csrf-token", "tok123");
        try putRequestHeader(&ctx, "host", "127.0.0.1:8080");
        try putRequestHeader(&ctx, "x-forwarded-host", "app.example.com");
        try putRequestHeader(&ctx, "x-forwarded-proto", "http");
        try putRequestHeader(&ctx, "origin", "https://app.example.com");
        try mw.func(&ctx, next, mw.user_data);
        try std.testing.expectEqual(@as(u16, 403), ctx.status_code);
    }
    // The proxy headers name the site; the browser says it is somewhere else.
    {
        var ctx = try api.Context.init(allocator, .POST, "/api/orders");
        defer ctx.deinit();
        try putRequestHeader(&ctx, "cookie", "csrf_token=tok123");
        try putRequestHeader(&ctx, "x-csrf-token", "tok123");
        try putRequestHeader(&ctx, "host", "127.0.0.1:8080");
        try putRequestHeader(&ctx, "x-forwarded-host", "app.example.com");
        try putRequestHeader(&ctx, "origin", "https://evil.example.com");
        try mw.func(&ctx, next, mw.user_data);
        try std.testing.expectEqual(@as(u16, 403), ctx.status_code);
    }
}

test "csrf ignores a forged X-Forwarded-Host unless the app opts in" {
    const allocator = std.testing.allocator;
    const next = struct {
        fn n(_: *api.Context) anyerror!void {}
    }.n;
    const default_mw = try csrf();
    const trust_mw = try csrfWith(.{ .trust_forwarded_host = true });

    // The exploit the default has to stop: the browser addresses the real site
    // (`Host` is always set to the target, and page script cannot change it),
    // the hostile page names its own origin, and a CORS policy wide enough to
    // admit `x-forwarded-host` lets it add the third header. Whoever sets those
    // three wins unless the forwarded header is ignored by default.
    {
        var ctx = try api.Context.init(allocator, .POST, "/api/orders");
        defer ctx.deinit();
        try putRequestHeader(&ctx, "cookie", "csrf_token=tok123");
        try putRequestHeader(&ctx, "x-csrf-token", "tok123");
        try putRequestHeader(&ctx, "host", "app.example.com");
        try putRequestHeader(&ctx, "x-forwarded-host", "evil.example.com");
        try putRequestHeader(&ctx, "x-forwarded-proto", "https");
        try putRequestHeader(&ctx, "origin", "https://evil.example.com");
        try default_mw.func(&ctx, next, default_mw.user_data);
        try std.testing.expectEqual(@as(u16, 403), ctx.status_code);
    }
    // Opting in re-enables exactly that: the same header pair is accepted. This
    // is the trust the flag asks for, and why it must only be set behind a
    // proxy that overwrites both headers.
    {
        var ctx = try api.Context.init(allocator, .POST, "/api/orders");
        defer ctx.deinit();
        try putRequestHeader(&ctx, "cookie", "csrf_token=tok123");
        try putRequestHeader(&ctx, "x-csrf-token", "tok123");
        try putRequestHeader(&ctx, "host", "app.example.com");
        try putRequestHeader(&ctx, "x-forwarded-host", "evil.example.com");
        try putRequestHeader(&ctx, "x-forwarded-proto", "https");
        try putRequestHeader(&ctx, "origin", "https://evil.example.com");
        try trust_mw.func(&ctx, next, trust_mw.user_data);
        try std.testing.expect(!ctx.responded);
    }
    // Trusting the forwarded host does not stop `Host` from counting: a
    // forwarded candidate that mismatches is not fatal while `Host` matches.
    {
        var ctx = try api.Context.init(allocator, .POST, "/api/orders");
        defer ctx.deinit();
        try putRequestHeader(&ctx, "cookie", "csrf_token=tok123");
        try putRequestHeader(&ctx, "x-csrf-token", "tok123");
        try putRequestHeader(&ctx, "host", "app.example.com");
        try putRequestHeader(&ctx, "x-forwarded-host", "stale.internal");
        try putRequestHeader(&ctx, "origin", "https://app.example.com");
        try trust_mw.func(&ctx, next, trust_mw.user_data);
        try std.testing.expect(!ctx.responded);
    }
    // The deployment the switch exists for: TLS terminated in front, the
    // backend named 127.0.0.1:8080, the public name only in the forward headers.
    {
        var ctx = try api.Context.init(allocator, .POST, "/api/orders");
        defer ctx.deinit();
        try putRequestHeader(&ctx, "cookie", "csrf_token=tok123");
        try putRequestHeader(&ctx, "x-csrf-token", "tok123");
        try putRequestHeader(&ctx, "host", "127.0.0.1:8080");
        try putRequestHeader(&ctx, "x-forwarded-host", "app.example.com");
        try putRequestHeader(&ctx, "x-forwarded-proto", "https");
        try putRequestHeader(&ctx, "origin", "https://app.example.com");
        try trust_mw.func(&ctx, next, trust_mw.user_data);
        try std.testing.expect(!ctx.responded);
    }
}

test "csrfMintSignedToken mints nonce.signature and validates the shape" {
    const allocator = std.testing.allocator;
    const key = "csrf-sign-key-1";

    const token = try csrfMintSignedToken(allocator, std.testing.io, key);
    defer allocator.free(token);
    try std.testing.expectEqual(@as(usize, csrf_hex_len * 2 + 1), token.len);
    const dot = std.mem.indexOfScalar(u8, token, '.').?;
    try std.testing.expectEqual(@as(usize, csrf_hex_len), dot);
    try std.testing.expect(csrfSignedTokenValid(token, key));

    // Fresh OS entropy per call: the same key twice must not repeat a nonce.
    const other = try csrfMintSignedToken(allocator, std.testing.io, key);
    defer allocator.free(other);
    try std.testing.expect(!std.mem.eql(u8, token, other));

    // A changed signature byte, a truncated one, a bare nonce, a foreign key,
    // "no signature" and garbage are all rejected.
    const tampered = try allocator.dupe(u8, token);
    defer allocator.free(tampered);
    tampered[tampered.len - 1] = if (tampered[tampered.len - 1] == 'a') 'b' else 'a';
    try std.testing.expect(!csrfSignedTokenValid(tampered, key));
    try std.testing.expect(!csrfSignedTokenValid(token[0 .. token.len - 2], key));
    try std.testing.expect(!csrfSignedTokenValid(token[0..dot], key));
    try std.testing.expect(!csrfSignedTokenValid(token, "csrf-sign-key-2"));
    try std.testing.expect(!csrfSignedTokenValid("", key));
    try std.testing.expect(!csrfSignedTokenValid(".", key));
    try std.testing.expect(!csrfSignedTokenValid("nonce.nothex", key));

    // The signature is compared as decoded bytes, so hex case does not matter.
    const upper = try allocator.dupe(u8, token);
    defer allocator.free(upper);
    for (upper[dot + 1 ..]) |*c| c.* = std.ascii.toUpper(c.*);
    try std.testing.expect(csrfSignedTokenValid(upper, key));
}

test "csrf with sign_key rejects tampered, unsigned and foreign-key tokens" {
    const allocator = std.testing.allocator;
    const key = "csrf-sign-key-1";
    const mw = try csrfWith(.{ .sign_key = key });

    const S = struct {
        fn next(_: *api.Context) anyerror!void {}
        /// Status of a state-changing request carrying these two halves.
        fn attempt(mw_: api.Middleware, cookie_value: []const u8, header_value: []const u8) !u16 {
            var ctx = try api.Context.init(std.testing.allocator, .POST, "/api/orders");
            defer ctx.deinit();
            const cookie = try std.testing.allocator.print("csrf_token={s}", .{cookie_value});
            defer std.testing.allocator.free(cookie);
            try putRequestHeader(&ctx, "cookie", cookie);
            try putRequestHeader(&ctx, "x-csrf-token", header_value);
            try mw_.func(&ctx, next, mw_.user_data);
            return ctx.status_code;
        }
    };

    const token = try csrfMintSignedToken(allocator, std.testing.io, key);
    defer allocator.free(token);
    try std.testing.expectEqual(@as(u16, 200), try S.attempt(mw, token, token));

    // The forgery signing is meant to stop: an attacker who can write the
    // cookie (parent-domain sibling / taken-over subdomain) echoes its own
    // unsigned value in both halves. Plain double-submit accepts this.
    try std.testing.expectEqual(@as(u16, 403), try S.attempt(mw, "tok123", "tok123"));
    // Same shape as a real token, one hex digit changed.
    const tampered = try allocator.dupe(u8, token);
    defer allocator.free(tampered);
    tampered[tampered.len - 1] = if (tampered[tampered.len - 1] == 'a') 'b' else 'a';
    try std.testing.expectEqual(@as(u16, 403), try S.attempt(mw, tampered, tampered));
    // Minted by a different app (or an attacker who guessed another key).
    const foreign = try csrfMintSignedToken(allocator, std.testing.io, "csrf-sign-key-2");
    defer allocator.free(foreign);
    try std.testing.expectEqual(@as(u16, 403), try S.attempt(mw, foreign, foreign));
    // Both halves must still agree: a stolen valid token in the header alone
    // (or a valid cookie combined with a different header) does not pass.
    try std.testing.expectEqual(@as(u16, 403), try S.attempt(mw, token, tampered));
    try std.testing.expectEqual(@as(u16, 403), try S.attempt(mw, tampered, token));

    // An empty key is a configuration error, not a silent empty-secret signer:
    // signing is dropped (with a warning) and the pair is plain double-submit.
    const unsigned = try csrfWith(.{ .sign_key = "" });
    try std.testing.expectEqual(@as(u16, 200), try S.attempt(unsigned, "tok123", "tok123"));
}

test "csrf blocks a cross-origin POST through the dispatch path" {
    const allocator = std.testing.allocator;
    const Testkit = @import("../http/Testkit.zig");
    var server = api.Server.init(std.testing.io, allocator, 0);
    defer server.deinit();
    try server.addMiddleware(try csrf());
    var group = RouteRegistrar.init(&server, "");
    try group.post("orders", struct {
        fn h(ctx: *api.Context) anyerror!void {
            try ctx.jsonStruct(200, .{ .ok = true });
        }
    }.h, null);

    const cross_origin = [_]Testkit.HeaderPair{
        .{ "cookie", "csrf_token=tok123" },
        .{ "x-csrf-token", "tok123" },
        .{ "host", "app.example.com" },
        .{ "origin", "https://evil.example.com" },
    };
    var resp = try Testkit.dispatchOpts(&server, .POST, "/orders", .{ .headers = &cross_origin });
    defer resp.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 403), resp.status_code);

    const same_origin = [_]Testkit.HeaderPair{
        .{ "cookie", "csrf_token=tok123" },
        .{ "x-csrf-token", "tok123" },
        .{ "host", "app.example.com" },
        .{ "origin", "https://app.example.com" },
    };
    var resp_ok = try Testkit.dispatchOpts(&server, .POST, "/orders", .{ .headers = &same_origin });
    defer resp_ok.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 200), resp_ok.status_code);
}

test "csrf signing holds through the dispatch path" {
    const allocator = std.testing.allocator;
    const Testkit = @import("../http/Testkit.zig");
    const key = "dispatch-sign-key";
    const token = try csrfMintSignedToken(allocator, std.testing.io, key);
    defer allocator.free(token);
    const cookie = try allocator.print("csrf_token={s}", .{token});
    defer allocator.free(cookie);

    var server = api.Server.init(std.testing.io, allocator, 0);
    defer server.deinit();
    try server.addMiddleware(try csrfWith(.{ .sign_key = key }));
    var group = RouteRegistrar.init(&server, "");
    try group.post("orders", struct {
        fn h(ctx: *api.Context) anyerror!void {
            try ctx.jsonStruct(200, .{ .ok = true });
        }
    }.h, null);

    const signed = [_]Testkit.HeaderPair{
        .{ "cookie", cookie },
        .{ "x-csrf-token", token },
    };
    var resp = try Testkit.dispatchOpts(&server, .POST, "/orders", .{ .headers = &signed });
    defer resp.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);

    // The same request with an unsigned value in both halves (what a cookie
    // writer can produce) is refused on the real wire, not just in a unit test.
    const forged = [_]Testkit.HeaderPair{
        .{ "cookie", "csrf_token=tok123" },
        .{ "x-csrf-token", "tok123" },
    };
    var resp_forged = try Testkit.dispatchOpts(&server, .POST, "/orders", .{ .headers = &forged });
    defer resp_forged.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 403), resp_forged.status_code);
}

test "SecurityHeader: defaults carry no CSP, securityHeaders(null) adds one" {
    const allocator = std.testing.allocator;
    const next = struct {
        fn n(_: *api.Context) anyerror!void {}
    }.n;

    // The data-only default set is CSP-free: `security.defaultHeaders` (the
    // alias below) is handed to callers that never opted into a policy.
    for (defaultSecurityHeaders) |h| {
        try std.testing.expect(!std.mem.eql(u8, h.name, "Content-Security-Policy"));
    }
    for (@import("../security/SecurityHeaders.zig").defaultHeaders) |h| {
        try std.testing.expect(!std.mem.eql(u8, h.name, "Content-Security-Policy"));
    }

    // The opt-in middleware, default policy → CSP present.
    {
        const mw = try securityHeaders(null);
        var ctx = try api.Context.init(allocator, .GET, "/");
        defer ctx.deinit();
        try mw.func(&ctx, next, mw.user_data);
        try std.testing.expectEqualStrings(defaultCsp, ctx.response_headers.get("Content-Security-Policy").?);
        try std.testing.expect(ctx.response_headers.get("X-Frame-Options") != null);
    }
    // A caller-supplied slice replaces the whole set (CSP included, if wanted).
    {
        const custom = [_]SecurityHeader{.{ .name = "X-Policy-A", .value = "a" }};
        const mw = try securityHeaders(&custom);
        var ctx = try api.Context.init(allocator, .GET, "/");
        defer ctx.deinit();
        try mw.func(&ctx, next, mw.user_data);
        try std.testing.expect(ctx.response_headers.get("Content-Security-Policy") == null);
        try std.testing.expect(ctx.response_headers.get("Strict-Transport-Security") == null);
    }
}

test "securityHeaders injects defaults and calls through" {
    const allocator = std.testing.allocator;
    const mw = try securityHeaders(null);
    var ctx = try api.Context.init(allocator, .GET, "/");
    defer ctx.deinit();
    const State = struct {
        var reached = false;
    };
    try mw.func(&ctx, struct {
        fn h(_: *api.Context) anyerror!void {
            State.reached = true;
        }
    }.h, mw.user_data);
    try std.testing.expect(State.reached);
    try std.testing.expect(ctx.response_headers.get("Strict-Transport-Security") != null);
    try std.testing.expect(ctx.response_headers.get("X-Frame-Options") != null);
}

test "each securityHeaders instance keeps its own headers" {
    const allocator = std.testing.allocator;
    const custom_a = [_]SecurityHeader{.{ .name = "X-Policy-A", .value = "a" }};
    const custom_b = [_]SecurityHeader{.{ .name = "X-Policy-B", .value = "b" }};
    const mw_a = try securityHeaders(&custom_a);
    const mw_b = try securityHeaders(&custom_b);
    const next = struct {
        fn n(_: *api.Context) anyerror!void {}
    }.n;

    var ctx_a = try api.Context.init(allocator, .GET, "/");
    defer ctx_a.deinit();
    try mw_a.func(&ctx_a, next, mw_a.user_data);
    try std.testing.expectEqualStrings("a", ctx_a.response_headers.get("X-Policy-A").?);
    try std.testing.expect(ctx_a.response_headers.get("X-Policy-B") == null);

    var ctx_b = try api.Context.init(allocator, .GET, "/");
    defer ctx_b.deinit();
    try mw_b.func(&ctx_b, next, mw_b.user_data);
    try std.testing.expectEqualStrings("b", ctx_b.response_headers.get("X-Policy-B").?);
}

test "cors middleware sets headers" {
    const allocator = std.testing.allocator;
    var ctx = try api.Context.init(allocator, .GET, "/test");
    defer ctx.deinit();

    const cfg = CorsConfig{};
    const mw = try cors(cfg);
    const next = struct {
        fn n(c: *api.Context) anyerror!void {
            _ = c;
        }
    }.n;

    try mw.func(&ctx, next, mw.user_data);
    try std.testing.expectEqualStrings("*", ctx.response_headers.get("Access-Control-Allow-Origin").?);
    try std.testing.expectEqualStrings("GET,POST,PUT,DELETE,PATCH,HEAD,OPTIONS", ctx.response_headers.get("Access-Control-Allow-Methods").?);
}

test "cors matches Origin case-insensitively (lowercased request headers)" {
    const allocator = std.testing.allocator;
    var ctx = try api.Context.init(allocator, .GET, "/api/v1/users");
    defer ctx.deinit();
    // Request header keys are lowercased at parse time; a browser's
    // `Origin:` header arrives with key "origin".
    try ctx.headers.put(try allocator.dupe(u8, "origin"), try allocator.dupe(u8, "https://app.example.com"));

    const mw = try cors(.{ .allow_origins = &.{"https://app.example.com"} });
    const next = struct {
        fn n(c: *api.Context) anyerror!void {
            _ = c;
        }
    }.n;

    try mw.func(&ctx, next, mw.user_data);
    try std.testing.expectEqualStrings("https://app.example.com", ctx.response_headers.get("Access-Control-Allow-Origin").?);
    try std.testing.expectEqualStrings("Origin", ctx.response_headers.get("Vary").?);
}

test "cors rejects origins outside the allow-list with 403" {
    const allocator = std.testing.allocator;
    var ctx = try api.Context.init(allocator, .GET, "/api/v1/users");
    defer ctx.deinit();
    try ctx.headers.put(try allocator.dupe(u8, "origin"), try allocator.dupe(u8, "https://evil.example.com"));

    const mw = try cors(.{ .allow_origins = &.{"https://app.example.com"} });
    const next = struct {
        fn n(c: *api.Context) anyerror!void {
            _ = c;
        }
    }.n;

    try mw.func(&ctx, next, mw.user_data);
    try std.testing.expectEqual(@as(u16, 403), ctx.status_code);
    try std.testing.expect(ctx.responded);
}

test "cors instances with different configs stay isolated (no static overwrite)" {
    const allocator = std.testing.allocator;
    const next = struct {
        fn n(c: *api.Context) anyerror!void {
            _ = c;
        }
    }.n;

    // Register the first instance, then a second with a different whitelist.
    // With the old module-level static storage, mw_b would overwrite mw_a's
    // config and a.example.com would be rejected.
    const mw_a = try cors(.{ .allow_origins = &.{"https://a.example.com"} });
    const mw_b = try cors(.{ .allow_origins = &.{"https://b.example.com"} });

    var ctx_a = try api.Context.init(allocator, .GET, "/api/v1/users");
    defer ctx_a.deinit();
    try ctx_a.headers.put(try allocator.dupe(u8, "origin"), try allocator.dupe(u8, "https://a.example.com"));
    try mw_a.func(&ctx_a, next, mw_a.user_data);
    try std.testing.expectEqualStrings("https://a.example.com", ctx_a.response_headers.get("Access-Control-Allow-Origin").?);

    var ctx_b = try api.Context.init(allocator, .GET, "/api/v1/users");
    defer ctx_b.deinit();
    try ctx_b.headers.put(try allocator.dupe(u8, "origin"), try allocator.dupe(u8, "https://b.example.com"));
    try mw_b.func(&ctx_b, next, mw_b.user_data);
    try std.testing.expectEqualStrings("https://b.example.com", ctx_b.response_headers.get("Access-Control-Allow-Origin").?);
}

test "cors wildcard subdomain rejects forged origins and enforces scheme" {
    // Valid subdomains (including multi-level and explicit port).
    try std.testing.expect(corsOriginMatches("https://app.example.com", "*.example.com"));
    try std.testing.expect(corsOriginMatches("http://a.b.example.com:8443", "*.example.com"));
    try std.testing.expect(corsOriginMatches("https://app.example.com", "https://*.example.com"));

    // Scheme enforcement when wildcard specifies scheme.
    try std.testing.expect(!corsOriginMatches("http://app.example.com", "https://*.example.com"));

    // Forged origins ending in `.example.com` via path, query, fragment, userinfo, or bad scheme.
    try std.testing.expect(!corsOriginMatches("https://evil.com/.example.com", "*.example.com"));
    try std.testing.expect(!corsOriginMatches("https://evil.com?.example.com", "*.example.com"));
    try std.testing.expect(!corsOriginMatches("https://evil.com#.example.com", "*.example.com"));
    try std.testing.expect(!corsOriginMatches("https://evil.com@.example.com", "*.example.com"));
    try std.testing.expect(!corsOriginMatches("javascript://.example.com", "*.example.com"));
    try std.testing.expect(!corsOriginMatches("https://.example.com", "*.example.com"));
    try std.testing.expect(!corsOriginMatches("https://notexample.com", "*.example.com"));
    try std.testing.expect(!corsOriginMatches("https://example.com", "*.example.com"));
}

test "cors same-origin request without Origin header does not emit empty Access-Control-Allow-Origin" {
    const allocator = std.testing.allocator;
    const next = struct {
        fn n(c: *api.Context) anyerror!void {
            _ = c;
        }
    }.n;

    const mw = try cors(.{ .allow_origins = &.{"https://app.example.com"} });
    var ctx = try api.Context.init(allocator, .GET, "/api/v1/ping");
    defer ctx.deinit();

    try mw.func(&ctx, next, mw.user_data);
    try std.testing.expectEqual(@as(?[]const u8, null), ctx.response_headers.get("Access-Control-Allow-Origin"));
    try std.testing.expectEqualStrings("Origin", ctx.response_headers.get("Vary").?);
}

test "maxBodySize middleware rejects large payload" {
    const allocator = std.testing.allocator;
    var ctx = try api.Context.init(allocator, .POST, "/test");
    defer ctx.deinit();
    ctx.body = "this is a test body that is longer than ten bytes";

    const mw = maxBodySize(10);
    const next = struct {
        fn n(c: *api.Context) anyerror!void {
            _ = c;
        }
    }.n;

    try mw.func(&ctx, next, mw.user_data);
    try std.testing.expectEqual(@as(u16, 413), ctx.status_code);
    try std.testing.expect(ctx.responded);
}

test "recover middleware catches panic" {
    const allocator = std.testing.allocator;
    var ctx = try api.Context.init(allocator, .GET, "/test");
    defer ctx.deinit();

    const mw = recover();
    const next = struct {
        fn n(c: *api.Context) anyerror!void {
            _ = c;
            return error.SomePanic;
        }
    }.n;

    try mw.func(&ctx, next, mw.user_data);
    try std.testing.expectEqual(@as(u16, 500), ctx.status_code);
    try std.testing.expect(ctx.responded);
}

test "jwtAuth middleware rejects missing authorization" {
    const allocator = std.testing.allocator;
    var ctx = try api.Context.init(allocator, .GET, "/test");
    defer ctx.deinit();

    const mw = try jwtAuth("secret");
    const next = struct {
        fn n(c: *api.Context) anyerror!void {
            _ = c;
        }
    }.n;

    try mw.func(&ctx, next, mw.user_data);
    try std.testing.expectEqual(@as(u16, 401), ctx.status_code);
    try std.testing.expect(ctx.responded);
}

fn putRequestHeader(ctx: *api.Context, key: []const u8, value: []const u8) !void {
    try ctx.putRequestHeader(key, value);
}

fn putBearerAuth(ctx: *api.Context, token: []const u8) !void {
    const v = try ctx.allocator.print("Bearer {s}", .{token});
    defer ctx.allocator.free(v);
    try ctx.putRequestHeader("authorization", v);
}

test "jwtAuth middleware accepts valid token" {
    const allocator = std.testing.allocator;
    var sec = SecurityModule.init(allocator, "secret", 3600);
    const token = try sec.generateToken("user-1", &.{});
    defer allocator.free(token);

    var ctx = try api.Context.init(allocator, .GET, "/test");
    defer ctx.deinit();
    try putBearerAuth(&ctx, token);

    const S = struct {
        var reached: bool = false;
    };
    S.reached = false;
    const mw = try jwtAuth("secret");
    const next = struct {
        fn n(c: *api.Context) anyerror!void {
            _ = c;
            S.reached = true;
        }
    }.n;

    try mw.func(&ctx, next, mw.user_data);
    try std.testing.expect(S.reached);
    try std.testing.expect(!ctx.responded);
}

test "jwtAuth middleware rejects tampered token" {
    const allocator = std.testing.allocator;
    var sec = SecurityModule.init(allocator, "secret", 3600);
    const token = try sec.generateToken("user-1", &.{});
    defer allocator.free(token);

    var tampered = try allocator.dupe(u8, token);
    defer allocator.free(tampered);
    if (tampered.len > 10) tampered[tampered.len - 5] +%= 1;

    var ctx = try api.Context.init(allocator, .GET, "/test");
    defer ctx.deinit();
    try putBearerAuth(&ctx, tampered);

    const mw = try jwtAuth("secret");
    const next = struct {
        fn n(c: *api.Context) anyerror!void {
            _ = c;
        }
    }.n;

    try mw.func(&ctx, next, mw.user_data);
    try std.testing.expectEqual(@as(u16, 401), ctx.status_code);
    try std.testing.expect(ctx.responded);
}

test "jwtAuth middleware rejects expired token" {
    const allocator = std.testing.allocator;
    var sec = SecurityModule.init(allocator, "secret", -1);
    const token = try sec.generateToken("user-1", &.{});
    defer allocator.free(token);

    var ctx = try api.Context.init(allocator, .GET, "/test");
    defer ctx.deinit();
    try putBearerAuth(&ctx, token);

    const mw = try jwtAuth("secret");
    const next = struct {
        fn n(c: *api.Context) anyerror!void {
            _ = c;
        }
    }.n;

    try mw.func(&ctx, next, mw.user_data);
    try std.testing.expectEqual(@as(u16, 401), ctx.status_code);
    try std.testing.expect(ctx.responded);
}

test "jwtAuthWithSecurity uses wall clock from SecurityModule io" {
    const allocator = std.testing.allocator;
    var sec = SecurityModule.initWithIo(allocator, "secret", 3600, std.testing.io);
    const token = try sec.generateToken("user-1", &.{});
    defer allocator.free(token);

    var ctx = try api.Context.init(allocator, .GET, "/test");
    defer ctx.deinit();
    ctx.io = std.testing.io;
    try putBearerAuth(&ctx, token);

    var reached = false;
    const mw = jwtAuthWithSecurity(&sec);
    const next = struct {
        fn n(c: *api.Context) anyerror!void {
            _ = c;
        }
    }.n;

    try mw.func(&ctx, next, mw.user_data);
    reached = !ctx.responded;
    try std.testing.expect(reached);
}

test "csrf middleware rejects POST without matching token" {
    const allocator = std.testing.allocator;
    var ctx = try api.Context.init(allocator, .POST, "/test");
    defer ctx.deinit();

    const mw = try csrf();
    const next = struct {
        fn n(c: *api.Context) anyerror!void {
            _ = c;
        }
    }.n;

    try mw.func(&ctx, next, mw.user_data);
    try std.testing.expectEqual(@as(u16, 403), ctx.status_code);
    try std.testing.expect(ctx.responded);
}

test "csrf middleware accepts POST with double-submit token" {
    const allocator = std.testing.allocator;
    var ctx = try api.Context.init(allocator, .POST, "/test");
    defer ctx.deinit();
    try putRequestHeader(&ctx, "x-csrf-token", "abc123");
    try putRequestHeader(&ctx, "cookie", "csrf_token=abc123");

    const S = struct {
        var reached: bool = false;
    };
    S.reached = false;
    const mw = try csrf();
    const next = struct {
        fn n(c: *api.Context) anyerror!void {
            _ = c;
            S.reached = true;
        }
    }.n;

    try mw.func(&ctx, next, mw.user_data);
    try std.testing.expect(S.reached);
    try std.testing.expect(!ctx.responded);
}

test "csrf middleware allows GET without token" {
    const allocator = std.testing.allocator;
    var ctx = try api.Context.init(allocator, .GET, "/test");
    defer ctx.deinit();

    const S = struct {
        var reached: bool = false;
    };
    S.reached = false;
    const mw = try csrf();
    const next = struct {
        fn n(c: *api.Context) anyerror!void {
            _ = c;
            S.reached = true;
        }
    }.n;

    try mw.func(&ctx, next, mw.user_data);
    try std.testing.expect(S.reached);
}

test "jwtAuthFromCatalog skips public and skip_prefixes" {
    const alloc = std.testing.allocator;
    var entries = try alloc.alloc(comptime_router.CatalogEntry, 1);
    entries[0] = .{
        .method = .GET,
        .path = try alloc.dupe(u8, "api/v1/open"),
        .auth = .public,
        .module = "open",
    };
    var slot: comptime_router.CatalogSlot = .{};
    defer slot.deinit();
    slot.set(.{ .allocator = alloc, .entries = entries });

    var sec = SecurityModule.init(alloc, "test-secret", 3600);
    const mw = try jwtAuthFromCatalog(&sec, &slot, .{});
    const next = struct {
        fn n(_: *api.Context) anyerror!void {}
    }.n;

    var pub_ctx = try api.Context.init(alloc, .GET, "/api/v1/open");
    defer pub_ctx.deinit();
    try mw.func(&pub_ctx, next, mw.user_data);
    try std.testing.expect(!pub_ctx.responded);

    var health_ctx = try api.Context.init(alloc, .GET, "/health/live");
    defer health_ctx.deinit();
    try mw.func(&health_ctx, next, mw.user_data);
    try std.testing.expect(!health_ctx.responded);

    var priv_ctx = try api.Context.init(alloc, .GET, "/api/v1/secret");
    defer priv_ctx.deinit();
    try mw.func(&priv_ctx, next, mw.user_data);
    try std.testing.expectEqual(@as(u16, 401), priv_ctx.status_code);
}

test "moduleGate sets attr and can deny unknown" {
    const alloc = std.testing.allocator;
    var entries = try alloc.alloc(comptime_router.CatalogEntry, 1);
    entries[0] = .{
        .method = .GET,
        .path = try alloc.dupe(u8, "api/v1/users"),
        .auth = .jwt,
        .module = "user",
    };
    var slot: comptime_router.CatalogSlot = .{};
    defer slot.deinit();
    slot.set(.{ .allocator = alloc, .entries = entries });

    const mw = try moduleGate(&slot, .{ .unknown = .deny });
    const next = struct {
        fn n(_: *api.Context) anyerror!void {}
    }.n;

    var ok_ctx = try api.Context.init(alloc, .GET, "/api/v1/users");
    defer ok_ctx.deinit();
    try mw.func(&ok_ctx, next, mw.user_data);
    try std.testing.expectEqualStrings("user", ok_ctx.getAttr("module").?);

    var bad_ctx = try api.Context.init(alloc, .GET, "/api/v1/nope");
    defer bad_ctx.deinit();
    try mw.func(&bad_ctx, next, mw.user_data);
    try std.testing.expectEqual(@as(u16, 404), bad_ctx.status_code);
}

test "permissionGate requires role matching RouteMeta.permission" {
    const alloc = std.testing.allocator;
    var entries = try alloc.alloc(comptime_router.CatalogEntry, 1);
    entries[0] = .{
        .method = .DELETE,
        .path = try alloc.dupe(u8, "api/v1/tenants/{id}"),
        .auth = .jwt,
        .module = "tenant",
        .permission = "admin",
    };
    var slot: comptime_router.CatalogSlot = .{};
    defer slot.deinit();
    slot.set(.{ .allocator = alloc, .entries = entries });

    const mw = try permissionGate(&slot);
    const next = struct {
        fn n(_: *api.Context) anyerror!void {}
    }.n;

    var deny_ctx = try api.Context.init(alloc, .DELETE, "/api/v1/tenants/1");
    defer deny_ctx.deinit();
    try deny_ctx.setAttr("roles", "user");
    try mw.func(&deny_ctx, next, mw.user_data);
    try std.testing.expectEqual(@as(u16, 403), deny_ctx.status_code);

    var allow_ctx = try api.Context.init(alloc, .DELETE, "/api/v1/tenants/1");
    defer allow_ctx.deinit();
    try allow_ctx.setAttr("roles", "user,admin");
    try mw.func(&allow_ctx, next, mw.user_data);
    try std.testing.expect(!allow_ctx.responded);
    try std.testing.expectEqualStrings("admin", allow_ctx.getAttr("permission").?);
}

test "permissionMatchesRoles supports OR alternatives" {
    try std.testing.expect(permissionMatchesRoles("user,owner", "admin|owner"));
    try std.testing.expect(!permissionMatchesRoles("user", "admin|owner"));
    try std.testing.expect(permissionMatchesRoles(" admin ", "admin"));
}

test "permissionGate accepts any OR alternative" {
    const alloc = std.testing.allocator;
    var entries = try alloc.alloc(comptime_router.CatalogEntry, 1);
    entries[0] = .{
        .method = .DELETE,
        .path = try alloc.dupe(u8, "api/v1/tenants/{id}"),
        .auth = .jwt,
        .module = "tenant",
        .permission = "admin|owner",
    };
    var slot: comptime_router.CatalogSlot = .{};
    defer slot.deinit();
    slot.set(.{ .allocator = alloc, .entries = entries });

    const mw = try permissionGate(&slot);
    const next = struct {
        fn n(_: *api.Context) anyerror!void {}
    }.n;

    var ok_ctx = try api.Context.init(alloc, .DELETE, "/api/v1/tenants/1");
    defer ok_ctx.deinit();
    try ok_ctx.setAttr("roles", "owner");
    try mw.func(&ok_ctx, next, mw.user_data);
    try std.testing.expect(!ok_ctx.responded);
}

test "each permissionGateWith keeps its own catalog slot and config" {
    const alloc = std.testing.allocator;
    // Gate A: slot A marks the route `.jwt` + permission "admin".
    var entries_a = try alloc.alloc(comptime_router.CatalogEntry, 1);
    entries_a[0] = .{
        .method = .GET,
        .path = try alloc.dupe(u8, "api/v1/tenants"),
        .auth = .jwt,
        .module = "tenant",
        .permission = "admin",
    };
    var slot_a: comptime_router.CatalogSlot = .{};
    defer slot_a.deinit();
    slot_a.set(.{ .allocator = alloc, .entries = entries_a });

    // Gate B: slot B has the same path with no permission, and denies
    // unannotated routes.
    var entries_b = try alloc.alloc(comptime_router.CatalogEntry, 1);
    entries_b[0] = .{
        .method = .GET,
        .path = try alloc.dupe(u8, "api/v1/tenants"),
        .auth = .jwt,
        .module = "tenant",
    };
    var slot_b: comptime_router.CatalogSlot = .{};
    defer slot_b.deinit();
    slot_b.set(.{ .allocator = alloc, .entries = entries_b });

    const mw_a = try permissionGateWith(&slot_a, .{});
    const mw_b = try permissionGateWith(&slot_b, .{ .deny_by_default = true });
    const S = struct {
        var reached = false;
        fn n(_: *api.Context) anyerror!void {
            reached = true;
        }
    };

    // A gate must read the slot and config it was built with. Sharing one
    // function-level `var` made the second call overwrite the first, so mw_a
    // would have run against slot_b / deny_by_default and 403'd here.
    S.reached = false;
    var ctx_a = try api.Context.init(alloc, .GET, "/api/v1/tenants");
    defer ctx_a.deinit();
    try ctx_a.setAttr("roles", "admin");
    try mw_a.func(&ctx_a, S.n, mw_a.user_data);
    try std.testing.expect(!ctx_a.responded);
    try std.testing.expect(S.reached);

    // mw_b keeps `.deny_by_default`: the route carries no permission → 403.
    S.reached = false;
    var ctx_b = try api.Context.init(alloc, .GET, "/api/v1/tenants");
    defer ctx_b.deinit();
    try ctx_b.setAttr("roles", "admin");
    try mw_b.func(&ctx_b, S.n, mw_b.user_data);
    try std.testing.expectEqual(@as(u16, 403), ctx_b.status_code);
    try std.testing.expect(!S.reached);
}

test "one process, two servers: each gate enforces its own catalog" {
    const allocator = std.testing.allocator;
    const Testkit = @import("../http/Testkit.zig");
    const cr = @import("ComptimeRouter.zig");

    // The same binary standing up two `Server` instances — each with its own
    // `Router`, its own `CatalogSlot` and its own route→permission mapping.
    // The test above pins the per-call `Store` against a process-wide `var`;
    // this one observes the whole topology end to end (auth middleware + gate +
    // router + catalog slot), where a `permissionGateWith` that cached the
    // resolved catalog — or read anything process-global — would let one app
    // enforce the other's permissions.
    //
    // Both apps share one auth service (one `SecurityModule`, so one configured
    // JWT secret and identical grants per role): the *only* difference between
    // them is what their catalogs demand. That is what makes a leak visible —
    // the same token must get opposite answers from the two apps.
    var sec = SecurityModule.init(allocator, "two-server-isolation-secret", 3600);
    defer sec.deinit();

    // Role → permission grants, identical in both apps (one RBAC table behind
    // one auth service). A custom loader on purpose: this test is about the
    // gate's own slot/config, so the permission source is a fn that cannot
    // itself be the process-global thing under test. Per-app loader isolation
    // is `catalogLoaderFromTable`'s own test. That is also why the grants are
    // identical here and differ there.
    const load: CatalogPermissionLoader = struct {
        fn load_(al: std.mem.Allocator, input: CatalogPermLoadInput) anyerror![]u8 {
            for (input.roles) |role| {
                if (std.mem.eql(u8, role, "reader")) return al.dupe(u8, "report:read,report:audit");
                if (std.mem.eql(u8, role, "writer")) return al.dupe(u8, "report:write");
            }
            return al.dupe(u8, "");
        }
    }.load_;

    const ShopState = struct {};
    const ShopApi = struct {
        pub const module_name = "shop";
        pub const nest = .{};
        pub const State = @This();

        pub const routes = [_]cr.RouteSpec(State){
            .{ .method = .GET, .path = "status", .handler = public_status, .meta = .{ .auth = .public } },
            .{ .method = .GET, .path = "reports", .handler = echo, .meta = .{ .auth = .jwt, .permission = "report:read" } },
            // Registered here and nowhere else — admin has no such path.
            .{ .method = .GET, .path = "audit", .handler = echo, .meta = .{ .auth = .jwt, .permission = "report:audit" } },
        };

        fn public_status(ctx: *api.Context, _: *State) !void {
            try ctx.jsonStruct(200, .{ .app = module_name, .perm = ctx.getAttr("permission") });
        }
        fn echo(ctx: *api.Context, _: *State) !void {
            try ctx.jsonStruct(200, .{ .app = module_name, .user = ctx.userId(), .perm = ctx.getAttr("permission") });
        }
    };

    const AdminState = struct {};
    const AdminApi = struct {
        pub const module_name = "admin";
        pub const nest = .{};
        pub const State = @This();

        pub const routes = [_]cr.RouteSpec(State){
            // Same path as shop's, `.jwt` here and `.public` there: the auth
            // middleware reads public-ness from the gate's own slot too.
            .{ .method = .GET, .path = "status", .handler = echo, .meta = .{ .auth = .jwt, .permission = "report:read" } },
            // Same method + path as shop's, different required permission —
            // the sharpest form of "different mapping".
            .{ .method = .GET, .path = "reports", .handler = echo, .meta = .{ .auth = .jwt, .permission = "report:write" } },
        };

        fn echo(ctx: *api.Context, _: *State) !void {
            try ctx.jsonStruct(200, .{ .app = module_name, .user = ctx.userId(), .perm = ctx.getAttr("permission") });
        }
    };

    var shop_srv = api.Server.init(std.testing.io, allocator, 0);
    defer shop_srv.deinit();
    var shop_slot: cr.CatalogSlot = .{};
    defer shop_slot.deinit();

    var admin_srv = api.Server.init(std.testing.io, allocator, 0);
    defer admin_srv.deinit();
    var admin_slot: cr.CatalogSlot = .{};
    defer admin_slot.deinit();

    // Production order: middleware first (a route's chain is snapshotted at
    // registration), then routes, then the catalog slot is filled.
    try shop_srv.addMiddleware(try jwtAuthFromCatalogWithPermissions(&sec, &shop_slot, load, .{}));
    try shop_srv.addMiddleware(try permissionGateWith(&shop_slot, .{ .mode = .rbac }));
    try admin_srv.addMiddleware(try jwtAuthFromCatalogWithPermissions(&sec, &admin_slot, load, .{}));
    try admin_srv.addMiddleware(try permissionGateWith(&admin_slot, .{ .mode = .rbac }));

    var shop_state: ShopState = .{};
    var shop_mod: ShopApi = .{};
    var admin_state: AdminState = .{};
    var admin_mod: AdminApi = .{};

    var shop_router = cr.Router(ShopState).init(std.testing.io, allocator, &shop_srv, &shop_state);
    defer shop_router.deinit();
    var admin_router = cr.Router(AdminState).init(std.testing.io, allocator, &admin_srv, &admin_state);
    defer admin_router.deinit();
    {
        var shop_root = shop_router.scope("");
        try shop_root.mountAll(.{.{ .Mod = ShopApi, .state = &shop_mod }});
    }
    {
        var admin_root = admin_router.scope("");
        try admin_root.mountAll(.{.{ .Mod = AdminApi, .state = &admin_mod }});
    }
    shop_slot.set(try shop_router.finish());
    admin_slot.set(try admin_router.finish());

    const reader_tok = try sec.generateTokenWithTenant("reader-1", &.{"reader"}, "tenant-shop");
    defer allocator.free(reader_tok);
    const writer_tok = try sec.generateTokenWithTenant("writer-1", &.{"writer"}, "tenant-shop");
    defer allocator.free(writer_tok);
    const reader_bearer = try allocator.print("Bearer {s}", .{reader_tok});
    defer allocator.free(reader_bearer);
    const writer_bearer = try allocator.print("Bearer {s}", .{writer_tok});
    defer allocator.free(writer_bearer);

    const Hit = struct {
        fn get(srv: *api.Server, path: []const u8, bearer: ?[]const u8) !Testkit.TestResponse {
            const headers = [1]Testkit.HeaderPair{.{ "authorization", bearer orelse "" }};
            var opts = Testkit.DispatchOptions{};
            if (bearer != null) opts.headers = &headers;
            return Testkit.dispatchOpts(srv, .GET, path, opts);
        }
    };

    // Same token, same path, opposite verdicts.
    {
        var resp = try Hit.get(&shop_srv, "/reports", reader_bearer);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"app\":\"shop\"") != null);
        // The matched expression itself must come from shop's catalog.
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"perm\":\"report:read\"") != null);
    }
    {
        var resp = try Hit.get(&admin_srv, "/reports", reader_bearer);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 403), resp.status_code);
    }
    // …and back to the first app: a cache filled while answering admin would
    // show up right here.
    {
        var resp = try Hit.get(&shop_srv, "/reports", reader_bearer);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"perm\":\"report:read\"") != null);
    }
    // The other direction: what admin allows, shop must not.
    {
        var resp = try Hit.get(&shop_srv, "/reports", writer_bearer);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 403), resp.status_code);
    }
    {
        var resp = try Hit.get(&admin_srv, "/reports", writer_bearer);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"app\":\"admin\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"perm\":\"report:write\"") != null);
    }
    {
        var resp = try Hit.get(&shop_srv, "/reports", writer_bearer);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 403), resp.status_code);
    }
    // Public-ness is per app as well: `/status` is anonymous on shop, gated on
    // admin. Leaking the slot would turn the anonymous request into a 401 or
    // the gated one into a 200.
    {
        var resp = try Hit.get(&shop_srv, "/status", null);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"perm\":null") != null);
    }
    {
        var resp = try Hit.get(&admin_srv, "/status", null);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status_code);
    }
    {
        var resp = try Hit.get(&admin_srv, "/status", reader_bearer);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    }
    // Route membership too: `/audit` exists only on shop.
    {
        var resp = try Hit.get(&shop_srv, "/audit", reader_bearer);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"perm\":\"report:audit\"") != null);
    }
    {
        var resp = try Hit.get(&admin_srv, "/audit", reader_bearer);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 404), resp.status_code);
    }
}

test "one process, two servers: each loader table feeds only its own app" {
    const allocator = std.testing.allocator;
    const Testkit = @import("../http/Testkit.zig");
    const cr = @import("ComptimeRouter.zig");

    // Two apps in one binary, two role→permission tables, one auth service (one
    // JWT secret, so one token means the same thing to both). Each app builds
    // its loader with `catalogLoaderFromTable` — the one call shape that used to
    // share a module-level holder, so building app B's loader retargeted app A's
    // loader at B's table and A silently enforced a table it never declared.
    // Unlike the OpenAPI endpoint this is the permission check itself.
    var sec = SecurityModule.init(allocator, "two-table-loader-secret", 3600);
    defer sec.deinit();

    const table_a = Rbac.RolePermissionTable{ .rows = &.{
        .{ .role = "reader", .permissions = &.{"report:read"} },
    } };
    // Grants a code no route in either app demands: "reader" is authorised for
    // nothing that matters here, so app B must refuse.
    const table_b = Rbac.RolePermissionTable{ .rows = &.{
        .{ .role = "reader", .permissions = &.{"report:audit"} },
    } };

    const AppState = struct {};
    const ReportApi = struct {
        pub const module_name = "report";
        pub const nest = .{};
        pub const State = @This();
        pub const routes = [_]cr.RouteSpec(State){
            .{ .method = .GET, .path = "reports", .handler = echo, .meta = .{ .auth = .jwt, .permission = "report:read" } },
        };
        fn echo(ctx: *api.Context, _: *State) !void {
            try ctx.jsonStruct(200, .{ .app = module_name, .perm = ctx.getAttr("permission") });
        }
    };

    var srv_a = api.Server.init(std.testing.io, allocator, 0);
    defer srv_a.deinit();
    var slot_a: cr.CatalogSlot = .{};
    defer slot_a.deinit();
    var srv_b = api.Server.init(std.testing.io, allocator, 0);
    defer srv_b.deinit();
    var slot_b: cr.CatalogSlot = .{};
    defer slot_b.deinit();

    try srv_a.addMiddleware(try jwtAuthFromCatalogWithPermissions(&sec, &slot_a, try catalogLoaderFromTable(&table_a), .{}));
    try srv_a.addMiddleware(try permissionGateWith(&slot_a, .{ .mode = .rbac }));
    try srv_b.addMiddleware(try jwtAuthFromCatalogWithPermissions(&sec, &slot_b, try catalogLoaderFromTable(&table_b), .{}));
    try srv_b.addMiddleware(try permissionGateWith(&slot_b, .{ .mode = .rbac }));

    var state_a: AppState = .{};
    var mod_a: ReportApi = .{};
    var state_b: AppState = .{};
    var mod_b: ReportApi = .{};
    var router_a = cr.Router(AppState).init(std.testing.io, allocator, &srv_a, &state_a);
    defer router_a.deinit();
    var router_b = cr.Router(AppState).init(std.testing.io, allocator, &srv_b, &state_b);
    defer router_b.deinit();
    {
        var root_a = router_a.scope("");
        try root_a.mount(ReportApi, &mod_a);
    }
    {
        var root_b = router_b.scope("");
        try root_b.mount(ReportApi, &mod_b);
    }
    slot_a.set(try router_a.finish());
    slot_b.set(try router_b.finish());

    const reader_tok = try sec.generateTokenWithTenant("reader-1", &.{"reader"}, "tenant-a");
    defer allocator.free(reader_tok);
    const bearer = try allocator.print("Bearer {s}", .{reader_tok});
    defer allocator.free(bearer);

    const Hit = struct {
        fn get(srv: *api.Server, auth: []const u8) !Testkit.TestResponse {
            const headers = [1]Testkit.HeaderPair{.{ "authorization", auth }};
            return Testkit.dispatchOpts(srv, .GET, "/reports", .{ .headers = &headers });
        }
    };

    // A's own table grants `report:read`, which is what A's route demands.
    {
        var resp = try Hit.get(&srv_a, bearer);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"perm\":\"report:read\"") != null);
    }
    // B's table does not.
    {
        var resp = try Hit.get(&srv_b, bearer);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 403), resp.status_code);
    }
    // …and back to A: an A-transparent share of B's table would show up here.
    {
        var resp = try Hit.get(&srv_a, bearer);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    }
}

test "permissionGateWith fails closed before the catalog is ready" {
    const alloc = std.testing.allocator;
    var slot: comptime_router.CatalogSlot = .{}; // never `.set()` — startup window / unwired server
    defer slot.deinit();

    const mw = try permissionGateWith(&slot, .{});
    const S = struct {
        var reached = false;
        fn n(_: *api.Context) anyerror!void {
            reached = true;
        }
    };

    var ctx = try api.Context.init(alloc, .GET, "/api/v1/tenants");
    defer ctx.deinit();
    try mw.func(&ctx, S.n, mw.user_data);

    // Nothing may run un-permission-checked just because the gate cannot see
    // which routes exist. `jwtAuthFromCatalog*` forces authentication in the
    // same state; a gate has no token to demand, so it refuses.
    try std.testing.expect(!S.reached);
    try std.testing.expectEqual(@as(u16, 503), ctx.status_code);
    try std.testing.expect(ctx.responded);
}

test "permissionGate rbac mode uses permissions attr not roles" {
    const alloc = std.testing.allocator;

    var entries = try alloc.alloc(comptime_router.CatalogEntry, 1);
    entries[0] = .{
        .method = .DELETE,
        .path = try alloc.dupe(u8, "api/v1/tenants/{id}"),
        .auth = .jwt,
        .module = "tenant",
        .permission = "tenant:suspend",
    };
    var slot: comptime_router.CatalogSlot = .{};
    defer slot.deinit();
    slot.set(.{ .allocator = alloc, .entries = entries });

    const mw = try permissionGateWith(&slot, .{ .mode = .rbac });
    const next = struct {
        fn n(_: *api.Context) anyerror!void {}
    }.n;

    // Has role admin but no permission code → deny
    var deny_ctx = try api.Context.init(alloc, .DELETE, "/api/v1/tenants/1");
    defer deny_ctx.deinit();
    try deny_ctx.setAttr("roles", "admin");
    try deny_ctx.setAttr("permissions", "tenant:read");
    try mw.func(&deny_ctx, next, mw.user_data);
    try std.testing.expectEqual(@as(u16, 403), deny_ctx.status_code);

    var allow_ctx = try api.Context.init(alloc, .DELETE, "/api/v1/tenants/1");
    defer allow_ctx.deinit();
    try allow_ctx.setAttr("roles", "user");
    try allow_ctx.setAttr("permissions", "tenant:read,tenant:suspend");
    try mw.func(&allow_ctx, next, mw.user_data);
    try std.testing.expect(!allow_ctx.responded);
    try std.testing.expectEqualStrings("tenant:suspend", allow_ctx.getAttr("permission").?);
}

test "jwtAuthFromCatalogWithPermissions loads permission CSV" {
    const alloc = std.testing.allocator;
    var entries = try alloc.alloc(comptime_router.CatalogEntry, 1);
    entries[0] = .{
        .method = .GET,
        .path = try alloc.dupe(u8, "api/v1/tenants"),
        .auth = .jwt,
        .module = "tenant",
    };
    var slot: comptime_router.CatalogSlot = .{};
    defer slot.deinit();
    slot.set(.{ .allocator = alloc, .entries = entries });

    const table = Rbac.RolePermissionTable{ .rows = &.{
        .{ .role = "admin", .permissions = &.{ Rbac.Permissions.tenant_suspend, Rbac.Permissions.tenant_read } },
    } };
    var sec = SecurityModule.init(alloc, "test-secret", 3600);
    const token = try sec.generateTokenWithTenant("u1", &.{"admin"}, "42");
    defer alloc.free(token);

    const mw = try jwtAuthFromCatalogWithPermissions(&sec, &slot, try catalogLoaderFromTable(&table), .{});
    const next = struct {
        fn n(_: *api.Context) anyerror!void {}
    }.n;

    var ctx = try api.Context.init(alloc, .GET, "/api/v1/tenants");
    defer ctx.deinit();
    const auth_hdr = try alloc.print("Bearer {s}", .{token});
    defer alloc.free(auth_hdr);
    try ctx.headers.put(try alloc.dupe(u8, "authorization"), try alloc.dupe(u8, auth_hdr));
    try mw.func(&ctx, next, mw.user_data);
    try std.testing.expect(!ctx.responded);
    try std.testing.expectEqualStrings("u1", ctx.getAttr("user_id").?);
    try std.testing.expectEqualStrings("42", ctx.getAttr("tenant_id").?);
    const perms = ctx.getAttr("permissions").?;
    try std.testing.expect(std.mem.indexOf(u8, perms, "tenant:suspend") != null);
}

test "CatalogPermissionLoader receives sub and aud" {
    const alloc = std.testing.allocator;
    var entries = try alloc.alloc(comptime_router.CatalogEntry, 1);
    entries[0] = .{
        .method = .GET,
        .path = try alloc.dupe(u8, "shop/products"),
        .auth = .jwt,
        .module = "shop",
    };
    var slot: comptime_router.CatalogSlot = .{};
    defer slot.deinit();
    slot.set(.{ .allocator = alloc, .entries = entries });

    const S = struct {
        var seen_sub: []u8 = &.{};
        var seen_aud: []u8 = &.{};
        var seen_role: []u8 = &.{};
        fn load(allocator: std.mem.Allocator, input: CatalogPermLoadInput) anyerror![]u8 {
            // Copy: payload slices are freed after verify returns.
            if (seen_sub.len > 0) allocator.free(seen_sub);
            if (seen_aud.len > 0) allocator.free(seen_aud);
            if (seen_role.len > 0) allocator.free(seen_role);
            seen_sub = try allocator.dupe(u8, input.sub);
            seen_aud = try allocator.dupe(u8, input.aud);
            seen_role = if (input.roles.len > 0) try allocator.dupe(u8, input.roles[0]) else &.{};
            return try allocator.print("portal:shop,shop.product:write@{s}/{s}", .{ input.aud, input.sub });
        }
    };

    var sec = SecurityModule.init(alloc, "test-secret", 3600);
    const token = try sec.generateTokenWithTenant("99", &.{"shop"}, "1001");
    defer alloc.free(token);

    const mw = try jwtAuthFromCatalogWithPermissions(&sec, &slot, S.load, .{});
    const next = struct {
        fn n(_: *api.Context) anyerror!void {}
    }.n;

    var ctx = try api.Context.init(alloc, .GET, "/shop/products");
    defer ctx.deinit();
    const auth_hdr = try alloc.print("Bearer {s}", .{token});
    defer alloc.free(auth_hdr);
    try ctx.headers.put(try alloc.dupe(u8, "authorization"), try alloc.dupe(u8, auth_hdr));
    try mw.func(&ctx, next, mw.user_data);
    defer {
        if (S.seen_sub.len > 0) alloc.free(S.seen_sub);
        if (S.seen_aud.len > 0) alloc.free(S.seen_aud);
        if (S.seen_role.len > 0) alloc.free(S.seen_role);
    }
    try std.testing.expectEqualStrings("99", S.seen_sub);
    try std.testing.expectEqualStrings("1001", S.seen_aud);
    try std.testing.expectEqualStrings("shop", S.seen_role);
    const perms = ctx.getAttr("permissions").?;
    try std.testing.expect(std.mem.indexOf(u8, perms, "1001/99") != null);
}

test "authFromCatalog wraps a custom backend; catalog is sole bypass truth" {
    const alloc = std.testing.allocator;
    var entries = try alloc.alloc(comptime_router.CatalogEntry, 2);
    entries[0] = .{ .method = .GET, .path = try alloc.dupe(u8, "api/open"), .auth = .public, .module = "open" };
    entries[1] = .{ .method = .POST, .path = try alloc.dupe(u8, "api/orders"), .auth = .jwt, .module = "order" };
    var slot: comptime_router.CatalogSlot = .{};
    defer slot.deinit();
    slot.set(.{ .allocator = alloc, .entries = entries });

    // Redis/token-service style backend: accepts `X-Token: good` only.
    const backend = AuthBackend{
        .verifyFn = struct {
            fn verify(ctx: *api.Context, _: ?*anyopaque) anyerror!bool {
                const tok = extractHeaderToken(ctx, "x-token") orelse return false;
                if (!std.mem.eql(u8, tok, "good")) return false;
                try ctx.setIdentity(.{ .user_id = "u-7", .tenant_id = "shop-1", .roles = "admin" });
                return true;
            }
        }.verify,
    };
    const mw = try authFromCatalog(&slot, backend, .{ .reject = envelopeReject(.thinkphp) });
    const next = struct {
        fn n(_: *api.Context) anyerror!void {}
    }.n;

    // public route passes without any token
    var pub_ctx = try api.Context.init(alloc, .GET, "/api/open");
    defer pub_ctx.deinit();
    try mw.func(&pub_ctx, next, mw.user_data);
    try std.testing.expect(!pub_ctx.responded);

    // protected route without token → 401 in ThinkPHP envelope
    var no_ctx = try api.Context.init(alloc, .POST, "/api/orders");
    defer no_ctx.deinit();
    try mw.func(&no_ctx, next, mw.user_data);
    try std.testing.expectEqual(@as(u16, 401), no_ctx.status_code);
    try std.testing.expectEqualStrings("{\"code\":-1,\"msg\":\"Unauthorized\",\"data\":null}", no_ctx.response_body.items);

    // protected route with valid token → identity attrs set
    var ok_ctx = try api.Context.init(alloc, .POST, "/api/orders");
    defer ok_ctx.deinit();
    try ok_ctx.headers.put(try alloc.dupe(u8, "x-token"), try alloc.dupe(u8, "good"));
    try mw.func(&ok_ctx, next, mw.user_data);
    try std.testing.expect(!ok_ctx.responded);
    try std.testing.expectEqualStrings("u-7", ok_ctx.userId().?);
    try std.testing.expectEqualStrings("shop-1", ok_ctx.tenantId().?);
    try std.testing.expectEqualStrings("admin", ok_ctx.rolesCsv().?);
}

test "authFromCatalog with jwtBackend verifies real tokens" {
    const alloc = std.testing.allocator;
    var entries = try alloc.alloc(comptime_router.CatalogEntry, 1);
    entries[0] = .{ .method = .GET, .path = try alloc.dupe(u8, "api/me"), .auth = .jwt, .module = "user" };
    var slot: comptime_router.CatalogSlot = .{};
    defer slot.deinit();
    slot.set(.{ .allocator = alloc, .entries = entries });

    var sec = SecurityModule.init(alloc, "test-secret", 3600);
    const token = try sec.generateTokenWithTenant("42", &.{"admin"}, "tenant-a");
    defer alloc.free(token);

    const mw = try authFromCatalog(&slot, jwtBackend(&sec), .{});
    const next = struct {
        fn n(_: *api.Context) anyerror!void {}
    }.n;

    var ctx = try api.Context.init(alloc, .GET, "/api/me");
    defer ctx.deinit();
    try putBearerAuth(&ctx, token);
    try mw.func(&ctx, next, mw.user_data);
    try std.testing.expect(!ctx.responded);
    try std.testing.expectEqual(@as(?i64, 42), ctx.userIdInt(i64));
    try std.testing.expectEqualStrings("tenant-a", ctx.tenantId().?);

    var bad = try api.Context.init(alloc, .GET, "/api/me");
    defer bad.deinit();
    try mw.func(&bad, next, mw.user_data);
    try std.testing.expectEqual(@as(u16, 401), bad.status_code);
}

test "tenantResolver resolves header/query and respects existing attr" {
    const alloc = std.testing.allocator;
    const next = struct {
        fn n(_: *api.Context) anyerror!void {}
    }.n;

    const mw = try tenantResolver(.{});
    var ctx = try api.Context.init(alloc, .POST, "/api/orders");
    defer ctx.deinit();
    try ctx.headers.put(try alloc.dupe(u8, "appid"), try alloc.dupe(u8, "shop-9"));
    try mw.func(&ctx, next, mw.user_data);
    try std.testing.expectEqualStrings("shop-9", ctx.tenantId().?);

    // existing attr (e.g. JWT aud) wins by default
    var ctx2 = try api.Context.init(alloc, .POST, "/api/orders");
    defer ctx2.deinit();
    try ctx2.setAttr("tenant_id", "jwt-tenant");
    try ctx2.headers.put(try alloc.dupe(u8, "appid"), try alloc.dupe(u8, "shop-9"));
    try mw.func(&ctx2, next, mw.user_data);
    try std.testing.expectEqualStrings("jwt-tenant", ctx2.tenantId().?);

    // require → 400 when unresolved
    const mw_req = try tenantResolver(.{ .require = true });
    var ctx3 = try api.Context.init(alloc, .POST, "/api/orders");
    defer ctx3.deinit();
    try mw_req.func(&ctx3, next, mw_req.user_data);
    try std.testing.expectEqual(@as(u16, 400), ctx3.status_code);
}

test "token extractors cover bearer, x-token, query" {
    const alloc = std.testing.allocator;
    var ctx = try api.Context.init(alloc, .GET, "/");
    defer ctx.deinit();

    try std.testing.expect(extractTokenAny(&ctx, &.{ .bearer, .x_token, .query }) == null);
    try ctx.query.put("token", "q-tok"); // Params duplicates internally
    try std.testing.expectEqualStrings("q-tok", extractTokenAny(&ctx, &.{ .bearer, .query }).?);
    try ctx.headers.put(try alloc.dupe(u8, "x-token"), try alloc.dupe(u8, "x-tok"));
    try std.testing.expectEqualStrings("x-tok", extractTokenAny(&ctx, &.{ .x_token, .query }).?);
    try ctx.headers.put(try alloc.dupe(u8, "authorization"), try alloc.dupe(u8, "Bearer b-tok"));
    try std.testing.expectEqualStrings("b-tok", extractTokenAny(&ctx, &.{ .bearer, .x_token }).?);
    // bare header value without Bearer prefix is accepted as-is
    try std.testing.expectEqualStrings("x-tok", extractHeaderToken(&ctx, "x-token").?);
}

test "permissionGate enforces RouteMeta.roles before permission" {
    const alloc = std.testing.allocator;
    var entries = try alloc.alloc(comptime_router.CatalogEntry, 1);
    entries[0] = .{
        .method = .GET,
        .path = try alloc.dupe(u8, "admin-api/setting"),
        .auth = .jwt,
        .module = "setting",
        .roles = "admin|ops",
    };
    var slot: comptime_router.CatalogSlot = .{};
    defer slot.deinit();
    slot.set(.{ .allocator = alloc, .entries = entries });

    const mw = try permissionGateWith(&slot, .{ .reject = envelopeReject(.thinkphp) });
    const next = struct {
        fn n(_: *api.Context) anyerror!void {}
    }.n;

    var deny = try api.Context.init(alloc, .GET, "/admin-api/setting");
    defer deny.deinit();
    try deny.setAttr("roles", "cashier");
    try mw.func(&deny, next, mw.user_data);
    try std.testing.expectEqual(@as(u16, 403), deny.status_code);
    try std.testing.expectEqualStrings("{\"code\":403,\"msg\":\"Forbidden\",\"data\":null}", deny.response_body.items);

    var allow = try api.Context.init(alloc, .GET, "/admin-api/setting");
    defer allow.deinit();
    try allow.setAttr("roles", "ops");
    try mw.func(&allow, next, mw.user_data);
    try std.testing.expect(!allow.responded);
}

test "Auth.optional: identity when a token is valid, no 401 otherwise" {
    const allocator = std.testing.allocator;
    const Testkit = @import("../http/Testkit.zig");
    const cr = @import("ComptimeRouter.zig");

    const AppState = struct {};

    const Api = struct {
        pub const module_name = "profile";
        pub const nest = .{};
        pub const State = @This();

        pub const routes = [_]cr.RouteSpec(State){
            // Public: never sees identity in this middleware stack.
            .{ .method = .GET, .path = "public", .handler = whoami, .meta = .{ .auth = .public } },
            // Optional: same route code, personalized when a token is present.
            .{ .method = .GET, .path = "optional", .handler = whoami, .meta = .{ .auth = .optional } },
            // Required: still 401s without a token.
            .{ .method = .GET, .path = "private", .handler = whoami, .meta = .{ .auth = .jwt } },
        };

        fn whoami(ctx: *@import("Server.zig").Context, _: *State) !void {
            try ctx.jsonStruct(200, .{ .user = ctx.userId() });
        }
    };

    var sec = SecurityModule.init(allocator, "optional-auth-test-secret", 3600);
    defer sec.deinit();
    var slot: cr.CatalogSlot = .{};
    defer slot.deinit();
    var app_state: AppState = .{};
    var api_state: Api = .{};

    var server = @import("Server.zig").Server.init(std.testing.io, allocator, 0);
    defer server.deinit();

    // Ordering matters (and the framework says so): middleware added *after*
    // routes are registered is not part of those routes' chain snapshot.
    try server.addMiddleware(try jwtAuthFromCatalog(&sec, &slot, .{}));

    var router = cr.Router(AppState).init(std.testing.io, allocator, &server, &app_state);
    defer router.deinit();
    var root = router.scope("");
    try root.mountAll(.{.{ .Mod = Api, .state = &api_state }});
    slot.set(try router.finish());

    const token = try sec.generateTokenWithTenant("user-42", &.{"user"}, "tenant-9");
    defer allocator.free(token);
    const bearer = try allocator.print("Bearer {s}", .{token});
    defer allocator.free(bearer);

    // optional, no token → 200 with no identity
    {
        var resp = try Testkit.dispatch(&server, .GET, "/optional", null);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"user\":null") != null);
    }
    // optional, valid token → 200 **with** identity (the whole point)
    {
        var opts = Testkit.DispatchOptions{};
        opts.headers = &.{.{ "authorization", bearer }};
        var resp = try Testkit.dispatchOpts(&server, .GET, "/optional", opts);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"user\":\"user-42\"") != null);
    }
    // optional, garbage token → still 200, still anonymous (never 401)
    {
        var opts = Testkit.DispatchOptions{};
        opts.headers = &.{.{ "authorization", "Bearer not-a-jwt" }};
        var resp = try Testkit.dispatchOpts(&server, .GET, "/optional", opts);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"user\":null") != null);
    }
    // public stays anonymous even with a valid token (documented difference)
    {
        var opts = Testkit.DispatchOptions{};
        opts.headers = &.{.{ "authorization", bearer }};
        var resp = try Testkit.dispatchOpts(&server, .GET, "/public", opts);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"user\":null") != null);
    }
    // jwt still enforces: no token → 401
    {
        var resp = try Testkit.dispatch(&server, .GET, "/private", null);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 401), resp.status_code);
    }
    // jwt with a valid token → 200 with identity
    {
        var opts = Testkit.DispatchOptions{};
        opts.headers = &.{.{ "authorization", bearer }};
        var resp = try Testkit.dispatchOpts(&server, .GET, "/private", opts);
        defer resp.deinit(allocator);
        try std.testing.expectEqual(@as(u16, 200), resp.status_code);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"user\":\"user-42\"") != null);
    }
}

// ── Internal verification failures vs. unauthenticated requests ───────────

test "jwtBackend reports an unknown kid as a server error, not as an anonymous request" {
    const allocator = std.testing.allocator;
    const JwksKeyRing = @import("../security/JwksKeyRing.zig").JwksKeyRing;

    var ring = JwksKeyRing.init(allocator);
    defer ring.deinit();
    // The deployment holds `v1`; the token below names `v9`. That is a keyring
    // misconfiguration (a rotation that dropped a key too early), not a forged
    // token — the operator has to be able to see it.
    try ring.addKey("v1", "secret-2025-aaaaaaaaaaaaaaaaaaaaaa", true);

    var sec = SecurityModule.init(allocator, "fallback-secret-0123456789abcdef", 3600);
    sec.setKeyring(&ring);

    const child = struct {
        fn b64(alloc: std.mem.Allocator, data: []const u8) ![]const u8 {
            const buf = try alloc.alloc(u8, std.base64.url_safe_no_pad.Encoder.calcSize(data.len));
            return std.base64.url_safe_no_pad.Encoder.encode(buf, data);
        }
    };
    const header_b64 = try child.b64(allocator, "{\"alg\":\"HS256\",\"typ\":\"JWT\",\"kid\":\"v9\"}");
    defer allocator.free(header_b64);
    const payload_b64 = try child.b64(allocator, "{\"sub\":\"42\",\"iss\":\"zmodu\",\"aud\":\"tenant-a\",\"exp\":4102444800,\"iat\":0,\"roles\":[],\"ver\":0}");
    defer allocator.free(payload_b64);
    const token = try allocator.print("{s}.{s}.bm90LWEtc2lnbmF0dXJl", .{ header_b64, payload_b64 });
    defer allocator.free(token);

    const backend = jwtBackend(&sec);

    // The error channel is what carries a keyring miss now (it used to be a bare
    // `false`, indistinguishable from a forged token).
    var direct = try api.Context.init(allocator, .GET, "/api/me");
    defer direct.deinit();
    try putBearerAuth(&direct, token);
    try std.testing.expectError(error.UnknownKeyId, backend.verify(&direct));

    // Through the stack the client's answer is still "this token is not
    // trustworthy — re-authenticate" (401): a forged `kid` must not let an
    // unauthenticated caller mint 5xxs. What changed is that the caller classifies
    // the error instead of the backend flattening it, so the keyring miss reaches
    // the operator as a warn log line rather than vanishing.
    var entries = try allocator.alloc(comptime_router.CatalogEntry, 1);
    entries[0] = .{ .method = .GET, .path = try allocator.dupe(u8, "api/me"), .auth = .jwt, .module = "user" };
    var slot: comptime_router.CatalogSlot = .{};
    defer slot.deinit();
    slot.set(.{ .allocator = allocator, .entries = entries });
    const mw = try authFromCatalog(&slot, backend, .{});
    const next = struct {
        fn n(_: *api.Context) anyerror!void {}
    }.n;

    var ctx = try api.Context.init(allocator, .GET, "/api/me");
    defer ctx.deinit();
    try putBearerAuth(&ctx, token);
    try mw.func(&ctx, next, mw.user_data);
    try std.testing.expectEqual(@as(u16, 401), ctx.status_code);

    // Same answer on the legacy catalog path (`jwtAuthFromCatalog`), which runs
    // its own verify pass.
    const legacy = try jwtAuthFromCatalog(&sec, &slot, .{});
    var legacy_ctx = try api.Context.init(allocator, .GET, "/api/me");
    defer legacy_ctx.deinit();
    try putBearerAuth(&legacy_ctx, token);
    try legacy.func(&legacy_ctx, next, legacy.user_data);
    try std.testing.expectEqual(@as(u16, 401), legacy_ctx.status_code);

    // A three-part token the client made up (here: a header that is not even
    // base64) stays a 401 on both paths: the decode failures `verifyToken` can
    // hand back for invented input are not ours, so they must not become 5xxs.
    const garbage = "a.b.c";
    var garbage_ctx = try api.Context.init(allocator, .GET, "/api/me");
    defer garbage_ctx.deinit();
    try putBearerAuth(&garbage_ctx, garbage);
    try legacy.func(&garbage_ctx, next, legacy.user_data);
    try std.testing.expectEqual(@as(u16, 401), garbage_ctx.status_code);

    var garbage_backend_ctx = try api.Context.init(allocator, .GET, "/api/me");
    defer garbage_backend_ctx.deinit();
    try putBearerAuth(&garbage_backend_ctx, garbage);
    try mw.func(&garbage_backend_ctx, next, mw.user_data);
    try std.testing.expectEqual(@as(u16, 401), garbage_backend_ctx.status_code);
}

test "jwtBackend verification allocation failure surfaces as an error, never as 'unauthenticated'" {
    const allocator = std.testing.allocator;
    const secret = "scan-secret-0123456789abcdef";

    // Signed with the module's own secret: verification would answer `true`
    // here, so the only reason it cannot is the allocation we fail.
    var signer = SecurityModule.init(allocator, secret, 3600);
    const token = try signer.generateTokenWithTenant("42", &.{"admin"}, "tenant-a");
    defer allocator.free(token);

    // Fail exactly the *first* allocation inside verification (the header
    // base64 buffer). Deeper allocation points are deliberately not scanned
    // here: `verifyToken` copies its payload through several `try`
    // allocations, a region this file does not own.
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var sec = SecurityModule.init(failing.allocator(), secret, 3600);
    const backend = jwtBackend(&sec);

    var ctx = try api.Context.init(allocator, .GET, "/api/me");
    defer ctx.deinit();
    try putBearerAuth(&ctx, token);

    // OOM on our side must not be reported as "this token is not valid": during
    // memory pressure that reads as a login storm of bad credentials.
    try std.testing.expectError(error.OutOfMemory, backend.verify(&ctx));
    try std.testing.expect(!ctx.responded);

    // And through the stack that becomes a 5xx, not a 401 — the caller cannot fix
    // an allocation failure by re-authenticating.
    var entries = try allocator.alloc(comptime_router.CatalogEntry, 1);
    entries[0] = .{ .method = .GET, .path = try allocator.dupe(u8, "api/me"), .auth = .jwt, .module = "user" };
    var slot: comptime_router.CatalogSlot = .{};
    defer slot.deinit();
    slot.set(.{ .allocator = allocator, .entries = entries });
    const next = struct {
        fn n(_: *api.Context) anyerror!void {}
    }.n;

    // A fresh failing allocator: `fail_index` counts allocations, so reusing the
    // one above would let this call through.
    var failing_again = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var sec_again = SecurityModule.init(failing_again.allocator(), secret, 3600);
    const mw = try authFromCatalog(&slot, jwtBackend(&sec_again), .{});
    var stack_ctx = try api.Context.init(allocator, .GET, "/api/me");
    defer stack_ctx.deinit();
    try putBearerAuth(&stack_ctx, token);
    try mw.func(&stack_ctx, next, mw.user_data);
    try std.testing.expectEqual(@as(u16, 500), stack_ctx.status_code);
}

test "attachIdentityBestEffort never leaves a half-written identity (allocation scan)" {
    const allocator = std.testing.allocator;
    // Verification runs on the backing allocator, so every induced failure here
    // lands on the request-scoped writes this function makes.
    var sec = SecurityModule.init(allocator, "optional-attach-secret-0123456789", 3600);
    const token = try sec.generateTokenWithTenant("42", &.{ "admin", "ops" }, "tenant-a");
    defer allocator.free(token);

    const Scan = struct {
        fn run(scan_alloc: std.mem.Allocator, sec_: *SecurityModule, token_: []const u8) !void {
            var ctx = try api.Context.init(scan_alloc, .GET, "/api/optional");
            defer ctx.deinit();
            try ctx.headers.ensureTotalCapacity(1);
            try putBearerAuth(&ctx, token_);
            // A failure building the identity must fail the request, not hand
            // the handler half of one: `user_id` without `roles` reads as "this
            // user has no roles" to every gate.
            try attachIdentityBestEffort(sec_, &ctx);
            try std.testing.expect(ctx.userId() != null);
            try std.testing.expect(ctx.rolesCsv() != null);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{ &sec, token });
}

test "optional auth populates permissions when bearer token is valid" {
    const allocator = std.testing.allocator;
    var sec = SecurityModule.init(allocator, "optional-perms-secret-0123456789", 3600);
    const token = try sec.generateTokenWithTenant("u-9", &.{"member"}, "t-1");
    defer allocator.free(token);

    var entries = try allocator.alloc(comptime_router.CatalogEntry, 1);
    entries[0] = .{ .method = .GET, .path = try allocator.dupe(u8, "api/feed"), .auth = .optional, .module = "feed" };
    var slot: comptime_router.CatalogSlot = .{};
    defer slot.deinit();
    slot.set(.{ .allocator = allocator, .entries = entries });

    const Loader = struct {
        fn load(a: std.mem.Allocator, in: CatalogPermLoadInput) anyerror![]u8 {
            if (std.mem.eql(u8, in.sub, "u-9")) return try a.dupe(u8, "feed:read,feed:vip");
            return try a.dupe(u8, "");
        }
    };
    const next = struct {
        fn n(c: *api.Context) anyerror!void {
            try c.text(200, c.getAttr("permissions") orelse "anon");
        }
    }.n;

    // 1. jwtAuthFromCatalogWithPermissions
    {
        const mw = try jwtAuthFromCatalogWithPermissions(&sec, &slot, Loader.load, .{});
        var ctx = try api.Context.init(allocator, .GET, "/api/feed");
        defer ctx.deinit();
        try putBearerAuth(&ctx, token);
        try mw.func(&ctx, next, mw.user_data);
        try std.testing.expectEqual(@as(u16, 200), ctx.status_code);
        try std.testing.expectEqualStrings("feed:read,feed:vip", ctx.response_body.items);

        // Anonymous request still passes without permissions.
        var anon = try api.Context.init(allocator, .GET, "/api/feed");
        defer anon.deinit();
        try mw.func(&anon, next, mw.user_data);
        try std.testing.expectEqual(@as(u16, 200), anon.status_code);
        try std.testing.expectEqualStrings("anon", anon.response_body.items);
    }

    // 2. authFromCatalog
    {
        var backend = jwtBackend(&sec);
        backend.loadPermissions = Loader.load;
        const mw = try authFromCatalog(&slot, backend, .{});
        var ctx = try api.Context.init(allocator, .GET, "/api/feed");
        defer ctx.deinit();
        try putBearerAuth(&ctx, token);
        try mw.func(&ctx, next, mw.user_data);
        try std.testing.expectEqual(@as(u16, 200), ctx.status_code);
        try std.testing.expectEqualStrings("feed:read,feed:vip", ctx.response_body.items);
    }
}

test "moduleGate fails closed 503 when catalog slot is not yet populated" {
    const allocator = std.testing.allocator;
    var slot: comptime_router.CatalogSlot = .{};
    const mw = try moduleGate(&slot, .{ .allowed = &.{"order"} });
    var ctx = try api.Context.init(allocator, .GET, "/api/orders");
    defer ctx.deinit();
    var called = false;
    const Next = struct {
        var flag: *bool = undefined;
        fn n(_: *api.Context) anyerror!void {
            flag.* = true;
        }
    };
    Next.flag = &called;
    try mw.func(&ctx, Next.n, mw.user_data);
    try std.testing.expect(!called);
    try std.testing.expectEqual(@as(u16, 503), ctx.status_code);
}

test "jwtAuthFromCatalogWithPermissions refuses numeric sub 0" {
    const alloc = std.testing.allocator;
    var entries = try alloc.alloc(comptime_router.CatalogEntry, 1);
    entries[0] = .{
        .method = .GET,
        .path = try alloc.dupe(u8, "api/v1/notes"),
        .auth = .jwt,
        .module = "notes",
    };
    var slot: comptime_router.CatalogSlot = .{};
    defer slot.deinit();
    slot.set(.{ .allocator = alloc, .entries = entries });

    var sec = SecurityModule.init(alloc, "test-secret", 3600);
    const token = try sec.generateTokenWithTenant("0", &.{"admin"}, "1");
    defer alloc.free(token);

    const table = Rbac.RolePermissionTable{ .rows = &.{
        .{ .role = "admin", .permissions = &.{"system:read"} },
    } };
    const mw = try jwtAuthFromCatalogWithPermissions(&sec, &slot, try catalogLoaderFromTable(&table), .{});
    const next = struct {
        var called: bool = false;
        fn n(_: *api.Context) anyerror!void {
            called = true;
        }
    };
    next.called = false;

    var ctx = try api.Context.init(alloc, .GET, "/api/v1/notes");
    defer ctx.deinit();
    const auth_hdr = try alloc.print("Bearer {s}", .{token});
    defer alloc.free(auth_hdr);
    try ctx.headers.put(try alloc.dupe(u8, "authorization"), try alloc.dupe(u8, auth_hdr));
    try mw.func(&ctx, next.n, mw.user_data);
    try std.testing.expect(!next.called);
    try std.testing.expectEqual(@as(u16, 401), ctx.status_code);
}

test "requestId sets a 16-hex header without allocator.print" {
    const allocator = std.testing.allocator;
    var ctx = try api.Context.init(allocator, .GET, "/ping");
    defer ctx.deinit();

    const mw = requestId();
    const next = struct {
        fn n(_: *api.Context) anyerror!void {}
    }.n;
    try mw.func(&ctx, next, mw.user_data);

    const id = ctx.response_headers.get("X-Request-Id") orelse return error.MissingRequestId;
    try std.testing.expectEqual(@as(usize, 16), id.len);
    for (id) |ch| {
        try std.testing.expect((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f'));
    }
}

test "loggingWith sample_rate=0 still runs the handler" {
    const allocator = std.testing.allocator;
    var ctx = try api.Context.init(allocator, .GET, "/ping");
    defer ctx.deinit();

    const mw = loggingWith(.{ .sample_rate = 0.0, .level = .debug });
    const Next = struct {
        var called: bool = false;
        fn n(_: *api.Context) anyerror!void {
            called = true;
        }
    };
    Next.called = false;
    try mw.func(&ctx, Next.n, mw.user_data);
    try std.testing.expect(Next.called);
}
