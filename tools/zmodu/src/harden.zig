//! `zmodu harden` — static performance and security best-practice scan.
//!
//! Same shape as `zmodu doctor`: source only, blocking findings exit 1,
//! advisory findings print and do not fail, and a question the text cannot
//! answer is reported as `n/a` instead of a guessed pass.
//!
//! Module SQL, Bearer, entropy, and query-tenant rules that `zmodu audit`
//! already owns stay in audit. This scan covers the composition root audit
//! does not read (`src/main.zig`, middleware) and the module rules audit
//! does not yet name (unguarded uploads, `queryParam("tenant_id")`).

const std = @import("std");
const Io = std.Io;
const tenant_audit = @import("tenant_audit.zig");

pub const usage =
    \\Usage: zmodu harden [dir] [--json]
    \\
    \\Static performance and security scan of an application project.
    \\Blocking findings exit 1. Advisory findings are printed and do not fail.
    \\
    \\  --json       machine-readable report
    \\  -h, --help   show this help
    \\
;

pub const Finding = struct {
    rule: []const u8,
    blocking: bool,
    file: []const u8,
    line: usize,
    message: []const u8,
};

pub const Report = struct {
    findings: []Finding,
    http: bool,
    notes: []const []const u8,

    pub fn deinit(self: *Report, allocator: std.mem.Allocator) void {
        for (self.findings) |f| {
            allocator.free(f.file);
            allocator.free(f.message);
        }
        allocator.free(self.findings);
        for (self.notes) |n| allocator.free(n);
        allocator.free(self.notes);
        self.* = undefined;
    }

    pub fn blockingCount(self: Report) usize {
        var n: usize = 0;
        for (self.findings) |f| {
            if (f.blocking) n += 1;
        }
        return n;
    }

    pub fn hasRule(self: Report, rule: []const u8) bool {
        for (self.findings) |f| {
            if (std.mem.eql(u8, f.rule, rule)) return true;
        }
        return false;
    }
};

const Site = struct {
    file: []const u8 = "",
    line: usize = 0,
};

const ScanState = struct {
    http: bool = false,
    protected: bool = false,
    auth_install: bool = false,
    profile: bool = false,
    preflight: bool = false,
    smp: bool = false,
    panic_hook: bool = false,
    conn_cap: bool = false,
    main_seen: bool = false,
    default_public: bool = false,
    inherited_route: bool = false,
    protected_site: Site = .{},
    inherited_site: Site = .{},
    http_site: Site = .{},
};

/// Scan `root` (a project directory). Caller owns the report.
pub fn scan(io: Io, allocator: std.mem.Allocator, root: []const u8) !Report {
    var findings: std.ArrayList(Finding) = .empty;
    errdefer freeFindings(allocator, &findings);
    var notes: std.ArrayList([]const u8) = .empty;
    errdefer freeNotes(allocator, &notes);

    var state = ScanState{};
    defer {
        if (state.http_site.file.len != 0) allocator.free(state.http_site.file);
        if (state.protected_site.file.len != 0) allocator.free(state.protected_site.file);
        if (state.inherited_site.file.len != 0) allocator.free(state.inherited_site.file);
    }
    const src = try std.fs.path.join(allocator, &.{ root, "src" });
    defer allocator.free(src);

    // Optional `.zmodu/rules.json` severity/enablement overrides for harden
    // rules. A `harden` object overrides the shared `rules` object.
    const rules_path = try std.fs.path.join(allocator, &.{ root, ".zmodu", "rules.json" });
    defer allocator.free(rules_path);
    var rules_bytes: ?[]u8 = null;
    defer if (rules_bytes) |b| allocator.free(b);
    var rules_parsed: ?std.json.Parsed(std.json.Value) = null;
    defer if (rules_parsed) |pr| pr.deinit();
    var hrules = HardenRules{};
    if (std.Io.Dir.cwd().readFileAlloc(io, rules_path, allocator, .limited(1024 * 1024))) |bytes| {
        rules_bytes = bytes;
        if (std.json.parseFromSlice(std.json.Value, allocator, bytes, .{})) |pr| {
            rules_parsed = pr;
            if (pr.value == .object) {
                if (pr.value.object.get("rules")) |v| {
                    if (v == .object) hrules.rules_obj = v.object;
                }
                if (pr.value.object.get("harden")) |v| {
                    if (v == .object) hrules.harden_obj = v.object;
                }
            }
        } else |err| {
            if (err == error.OutOfMemory) return err;
        }
    } else |err| {
        if (err == error.OutOfMemory) return err;
    }
    var identity_types: std.ArrayList([]const u8) = .empty;
    defer freeNames(allocator, &identity_types);
    var tenant_types: std.ArrayList([]const u8) = .empty;
    defer freeNames(allocator, &tenant_types);
    if (dirExists(io, src)) {
        try collectIdentityTypes(io, allocator, root, "src", 0, &identity_types);
        try collectTypeAliases(io, allocator, root, "src", &identity_types);
        try collectTenantTypes(io, allocator, root, "src", 0, &tenant_types);
        try collectTypeAliases(io, allocator, root, "src", &tenant_types);
        try walk(io, allocator, root, "src", 0, &state, &findings, identity_types.items, tenant_types.items, hrules);
    } else {
        try appendOwnedName(allocator, &notes, "n/a: no src/ directory; nothing to scan");
    }

    // Omitted `.auth` inherits the router default, which is `.jwt` unless the
    // project sets `default_auth = .public`.
    if (!state.protected and state.inherited_route and !state.default_public) {
        state.protected = true;
        state.protected_site = state.inherited_site;
        state.inherited_site = .{};
    }
    if (state.protected and !state.auth_install) {
        try addFinding(allocator, &findings, "auth-missing", true, state.protected_site.file, state.protected_site.line, "route requires jwt by declaration or by the default auth, and no catalog auth install was found (jwtAuthFromCatalog, authFromCatalog, or jwtAuthMiddleware)");
    }

    if (!state.http) {
        try appendOwnedName(allocator, &notes, "n/a: project starts no HTTP server; production wiring rules skipped");
    } else {
        if (!state.profile) {
            try addFinding(allocator, &findings, "production-profile", false, state.http_site.file, state.http_site.line, "HTTP server starts without http.productionProfile");
        }
        if (!state.preflight) {
            try addFinding(allocator, &findings, "preflight", false, state.http_site.file, state.http_site.line, "HTTP server starts without zmodu.Preflight.run");
        }
        if (!state.smp) {
            try addFinding(allocator, &findings, "allocator", false, state.http_site.file, state.http_site.line, "HTTP process does not use std.heap.smp_allocator");
        }
        if (!state.panic_hook) {
            try addFinding(allocator, &findings, "panic-hook", false, "src/main.zig", 1, "application root does not declare pub const panic = zmodu.panicHook");
        }
        if (!state.profile and !state.conn_cap) {
            try addFinding(allocator, &findings, "conn-cap", false, state.http_site.file, state.http_site.line, "HTTP server has no visible connection cap (productionProfile, applyHttp, or max_connections)");
        }
    }
    if (!state.main_seen and dirExists(io, src)) {
        try appendOwnedName(allocator, &notes, "n/a: src/main.zig was not found; composition-root wiring was read from the files that exist");
    }

    const owned_findings = try findings.toOwnedSlice(allocator);
    errdefer {
        for (owned_findings) |f| {
            allocator.free(f.file);
            allocator.free(f.message);
        }
        allocator.free(owned_findings);
    }
    const owned_notes = try notes.toOwnedSlice(allocator);
    return .{
        .findings = owned_findings,
        .http = state.http,
        .notes = owned_notes,
    };
}

pub fn run(io: Io, allocator: std.mem.Allocator, args: []const []const u8) u8 {
    var dir: []const u8 = ".";
    var saw_dir = false;
    var json = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            writeOut(io, usage) catch return 1;
            return 0;
        }
        if (std.mem.eql(u8, arg, "--json") or std.mem.eql(u8, arg, "-j")) {
            json = true;
            continue;
        }
        if (arg.len > 0 and arg[0] == '-') return 2;
        if (saw_dir) return 2;
        saw_dir = true;
        dir = arg;
    }

    var dir_handle = std.Io.Dir.cwd().openDir(io, dir, .{}) catch |err| {
        std.debug.print("harden: cannot scan '{s}': {s}\n", .{ dir, @errorName(err) });
        return 2;
    };
    dir_handle.close(io);

    var report = scan(io, allocator, dir) catch |err| {
        std.debug.print("harden: cannot scan '{s}': {s}\n", .{ dir, @errorName(err) });
        return 2;
    };
    defer report.deinit(allocator);

    if (json) {
        renderJson(io, report) catch return 2;
    } else {
        renderText(io, report) catch return 2;
    }
    return if (report.blockingCount() > 0) 1 else 0;
}

const max_walk_depth: usize = 64;

fn walk(
    io: Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    rel: []const u8,
    depth: usize,
    state: *ScanState,
    findings: *std.ArrayList(Finding),
    identity_types: []const []const u8,
    tenant_types: []const []const u8,
    rules: HardenRules,
) !void {
    if (depth >= max_walk_depth) return;
    const abs = try std.fs.path.join(allocator, &.{ root, rel });
    defer allocator.free(abs);
    var dir = std.Io.Dir.cwd().openDir(io, abs, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) {
            if (skipDir(entry.name)) continue;
            const child = try std.fs.path.join(allocator, &.{ rel, entry.name });
            defer allocator.free(child);
            try walk(io, allocator, root, child, depth + 1, state, findings, identity_types, tenant_types, rules);
            continue;
        }
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        if (skipFile(rel, entry.name)) continue;
        const file_rel = try std.fs.path.join(allocator, &.{ rel, entry.name });
        defer allocator.free(file_rel);
        const file_abs = try std.fs.path.join(allocator, &.{ root, file_rel });
        defer allocator.free(file_abs);
        const content = std.Io.Dir.cwd().readFileAlloc(io, file_abs, allocator, .limited(4 * 1024 * 1024)) catch |err| {
            if (err == error.OutOfMemory) return err;
            continue;
        };
        defer allocator.free(content);
        try scanFile(allocator, file_rel, entry.name, content, state, findings, identity_types, tenant_types, rules);
    }
}

fn scanFile(
    allocator: std.mem.Allocator,
    rel: []const u8,
    base: []const u8,
    content: []const u8,
    state: *ScanState,
    findings: *std.ArrayList(Finding),
    identity_types: []const []const u8,
    tenant_types: []const []const u8,
    rules: HardenRules,
) !void {
    const code = try stripComments(allocator, content);
    defer allocator.free(code);

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);
    var split = std.mem.splitScalar(u8, code, '\n');
    while (split.next()) |line| try lines.append(allocator, line);

    if (std.mem.eql(u8, base, "main.zig")) state.main_seen = true;
    try scanRouteTable(allocator, rel, code, state);
    const reconciled = fileReconcilesIdentity(code);
    try scanExtractQuery(allocator, rel, content, code, identity_types, findings, rules);
    try scanExtractPath(allocator, rel, content, code, identity_types, findings, reconciled);
    try scanJsonIdentity(allocator, rel, content, code, identity_types, tenant_types, findings, rules);
    try scanBoundIdentity(allocator, rel, content, code, identity_types, findings, rules);
    try scanParsedBody(allocator, rel, content, code, identity_types, findings, rules);
    try scanJsonLookup(allocator, rel, content, code, findings, rules);

    var upload_line: usize = 0;
    var guarded = false;
    var profile_line: usize = 0;
    var route_line: usize = 0;
    var win_buf: [2048]u8 = undefined;
    var aliases: std.ArrayList([]const u8) = .empty;
    defer aliases.deinit(allocator);
    var key_aliases: std.ArrayList([]const u8) = .empty;
    defer key_aliases.deinit(allocator);
    var query_maps: std.ArrayList([]const u8) = .empty;
    defer query_maps.deinit(allocator);
    var form_maps: std.ArrayList([]const u8) = .empty;
    defer form_maps.deinit(allocator);
    var param_maps: std.ArrayList([]const u8) = .empty;
    defer param_maps.deinit(allocator);

    for (lines.items, 0..) |raw, i| {
        const idx = i + 1;
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (trimmed.len == 0) continue;
        const window = statementWindow(lines.items, i, &win_buf);
        if (prngAliasName(trimmed, window)) |alias| try aliases.append(allocator, alias);
        if (identityKeyAlias(trimmed)) |alias| try key_aliases.append(allocator, alias);
        if (mapAlias(trimmed, "ctx.query")) |alias| try query_maps.append(allocator, alias);
        if (mapAlias(trimmed, "ctx.form")) |alias| try form_maps.append(allocator, alias);
        if (mapAlias(trimmed, "ctx.params")) |alias| try param_maps.append(allocator, alias);

        if (std.mem.eql(u8, base, "main.zig") and std.mem.indexOf(u8, trimmed, "panicHook") != null) {
            state.panic_hook = true;
        }
        if (containsAuthInstall(trimmed)) state.auth_install = true;
        if (std.mem.indexOf(u8, window, "default_auth") != null and std.mem.indexOf(u8, window, ".public") != null) {
            state.default_public = true;
        }
        if (std.mem.indexOf(u8, trimmed, "productionProfile") != null) {
            state.profile = true;
            if (profile_line == 0) profile_line = idx;
        }
        if (std.mem.indexOf(u8, trimmed, "Preflight") != null) state.preflight = true;
        if (std.mem.indexOf(u8, trimmed, "smp_allocator") != null) state.smp = true;
        if (std.mem.indexOf(u8, trimmed, "applyHttp") != null or
            std.mem.indexOf(u8, trimmed, "max_connections") != null or
            std.mem.indexOf(u8, trimmed, "default_max_connections") != null)
        {
            state.conn_cap = true;
        }
        if (std.mem.indexOf(u8, trimmed, "UploadGuard") != null or
            std.mem.indexOf(u8, trimmed, "extractMultipartGuarded") != null)
        {
            guarded = true;
        }
        if (isUploadParse(trimmed) and upload_line == 0) upload_line = idx;

        if (isHttpStart(window) and (std.mem.indexOf(u8, trimmed, "Server") != null or std.mem.indexOf(u8, trimmed, ".init") != null)) {
            state.http = true;
            if (state.http_site.file.len == 0) {
                state.http_site = .{ .file = try allocator.dupe(u8, rel), .line = idx };
            }
        }
        if (isProtected(window) and startsProtected(trimmed)) {
            state.protected = true;
            if (state.protected_site.file.len == 0) {
                state.protected_site = .{ .file = try allocator.dupe(u8, rel), .line = idx };
            }
        }
        // The window of `fn main` spans the body, so the line itself must
        // name the registration. Otherwise the function header looks like
        // the first route and a later productionProfile is reported as late.
        if (mentionsRouteRegister(trimmed) and isRouteRegister(window) and route_line == 0) route_line = idx;

        const raw_line = originalLine(content, idx);
        if (!ignored(raw_line, "timeout-disabled") and timeoutDisabled(window) and mentionsTimeout(trimmed)) {
            try addFinding(allocator, findings, "timeout-disabled", true, rel, idx, "header, body, request, write, or websocket timeout is set to 0, which disables the deadline");
        }
        // Advisory hot-path checks: the signals that cost real throughput in
        // production. They print but do not fail harden/CI.
        if (!ignored(raw_line, "access-log-enabled") and
            std.mem.indexOf(u8, trimmed, "access_log = true") != null)
        {
            try addFinding(allocator, findings, "access-log-enabled", false, rel, idx, "access_log ring is enabled: it takes a lock and copies strings per request; keep it off unless you read getEntries()/toJson()");
        }
        if (!ignored(raw_line, "liveness-middleware") and
            std.mem.indexOf(u8, trimmed, "liveness_bypass_middleware = false") != null)
        {
            try addFinding(allocator, findings, "liveness-middleware", false, rel, idx, "liveness probe runs the full middleware chain; leave liveness_bypass_middleware at its default (true) unless probes must appear in middleware metrics");
        }
        if (!ignored(raw_line, "hot-path-log") and
            std.mem.indexOf(u8, trimmed, "std.log.") != null and
            (std.mem.indexOf(u8, window, "ctx.") != null or std.mem.indexOf(u8, trimmed, "ctx.") != null))
        {
            try addFinding(allocator, findings, "hot-path-log", false, rel, idx, "per-request log in the request path; prefer ctx.logScope, loggingWith(.{ .sample_rate, .level }), or disable production access/trace logs");
        }
        if (!ignored(raw_line, "borrow-health-check") and
            std.mem.indexOf(u8, trimmed, "ZENT_POOL_HEALTH_CHECK_ON_BORROW") != null and
            std.mem.indexOf(u8, trimmed, "false") == null and
            !healthCheckIntervalConfigured(code))
        {
            try addFinding(allocator, findings, "borrow-health-check", false, rel, idx, "pool health check on every borrow runs a query per checkout; prefer background health checks");
        }
        const alias_seed = aliasSeed(window, aliases.items) and std.mem.indexOf(u8, window, ".init") != null and
            (std.mem.indexOf(u8, trimmed, ".init") != null or aliasMention(trimmed, aliases.items));
        if (!ignored(raw_line, "weak-entropy") and ((weakEntropy(window) and startsEntropy(trimmed)) or alias_seed)) {
            try addFinding(allocator, findings, "weak-entropy", true, rel, idx, "non-CSPRNG entropy source; use std.Io.randomSecure");
        }
        const alias_key = startsTenantRead(trimmed) and aliasKeyUsed(window, key_aliases.items);
        const map_alias = (aliasMapRead(trimmed, query_maps.items) or aliasMapRead(trimmed, form_maps.items)) and
            (identityKeyIn(window) or aliasKeyUsed(window, key_aliases.items));
        const resolver_query = std.mem.indexOf(u8, trimmed, "tenantResolver") != null and tenantResolverFromQuery(window);
        if ((startsTenantRead(trimmed) and (tenantFromQuery(window) or alias_key)) or map_alias or resolver_query) {
            try addTenantFinding(allocator, findings, rules, "tenant-from-query", content, rel, idx, "tenant or user identity is read from the query string");
        }
        const path_alias = startsPathRead(trimmed) and aliasKeyUsed(window, key_aliases.items);
        const param_alias = aliasMapRead(trimmed, param_maps.items) and (identityKeyIn(window) or aliasKeyUsed(window, key_aliases.items));
        if (!reconciled and !ignored(raw_line, "tenant-from-path") and ((startsPathRead(trimmed) and (identityKeyIn(window) or path_alias)) or param_alias)) {
            try addFinding(allocator, findings, "tenant-from-path", true, rel, idx, "tenant or user identity is read from the route path");
        }
        if (!ignored(raw_line, "x402-allow-all") and std.mem.indexOf(u8, trimmed, "verifyPaymentAllowAll") != null) {
            try addFinding(allocator, findings, "x402-allow-all", true, rel, idx, "x402 verifier accepts every payment; production must stay fail-closed");
        }
    }

    if (upload_line != 0 and !guarded and !lineIgnored(content, upload_line, "upload-unguarded")) {
        try addFinding(allocator, findings, "upload-unguarded", true, rel, upload_line, "multipart upload is parsed without UploadGuard");
    }
    if (profile_line != 0 and route_line != 0 and profile_line > route_line and !lineIgnored(content, profile_line, "profile-after-route")) {
        try addFinding(allocator, findings, "profile-after-route", true, rel, profile_line, "productionProfile runs after routes are registered, so its middleware is not on those routes");
    }
}

const HardenRules = struct {
    rules_obj: ?std.json.ObjectMap = null,
    harden_obj: ?std.json.ObjectMap = null,

    fn setting(self: HardenRules, rule: []const u8) ?std.json.ObjectMap {
        if (self.harden_obj) |h| {
            if (h.get(rule)) |v| {
                if (v == .object) return v.object;
            }
        }
        if (self.rules_obj) |r| {
            if (r.get(rule)) |v| {
                if (v == .object) return v.object;
            }
        }
        return null;
    }

    fn enabled(self: HardenRules, rule: []const u8) bool {
        const obj = self.setting(rule) orelse return true;
        if (obj.get("enabled")) |v| {
            if (v == .bool and !v.bool) return false;
        }
        return true;
    }

    fn blocking(self: HardenRules, rule: []const u8, default_blocking: bool) bool {
        const obj = self.setting(rule) orelse return default_blocking;
        if (obj.get("severity")) |v| {
            if (v == .string) {
                if (std.ascii.eqlIgnoreCase(v.string, "warn") or std.ascii.eqlIgnoreCase(v.string, "warning")) return false;
            }
        }
        return default_blocking;
    }
};

/// Emit a tenant-from-query / tenant-from-body finding honoring line ignores,
/// `.zmodu/rules.json` overrides, and super-admin guard advisory downgrade.
fn addTenantFinding(
    allocator: std.mem.Allocator,
    findings: *std.ArrayList(Finding),
    rules: HardenRules,
    rule: []const u8,
    content: []const u8,
    rel: []const u8,
    line: usize,
    message: []const u8,
) !void {
    if (lineIgnored(content, line, rule)) return;
    if (!rules.enabled(rule)) return;
    var blocking = rules.blocking(rule, true);
    var buf: [256]u8 = undefined;
    var final_message: []const u8 = message;
    if (tenant_audit.hasSuperAdminGuard(content, line)) {
        blocking = false;
        final_message = std.fmt.bufPrint(&buf, "{s} (superadmin-guarded (advisory))", .{message}) catch message;
    }
    try addFinding(allocator, findings, rule, blocking, rel, line, final_message);
}

fn addFinding(
    allocator: std.mem.Allocator,
    findings: *std.ArrayList(Finding),
    rule: []const u8,
    blocking: bool,
    file: []const u8,
    line: usize,
    message: []const u8,
) !void {
    const file_copy = try allocator.dupe(u8, file);
    errdefer allocator.free(file_copy);
    const msg_copy = try allocator.dupe(u8, message);
    errdefer allocator.free(msg_copy);
    try findings.append(allocator, .{
        .rule = rule,
        .blocking = blocking,
        .file = file_copy,
        .line = line,
        .message = msg_copy,
    });
}

fn freeFindings(allocator: std.mem.Allocator, findings: *std.ArrayList(Finding)) void {
    for (findings.items) |f| {
        allocator.free(f.file);
        allocator.free(f.message);
    }
    findings.deinit(allocator);
}

fn freeNotes(allocator: std.mem.Allocator, notes: *std.ArrayList([]const u8)) void {
    for (notes.items) |n| allocator.free(n);
    notes.deinit(allocator);
}

fn freeNames(allocator: std.mem.Allocator, names: *std.ArrayList([]const u8)) void {
    for (names.items) |n| allocator.free(n);
    names.deinit(allocator);
}

/// Duplicate `s` into `list`. The helper owns the copy until append succeeds,
/// so a failed append cannot strand it, and the guard ends when this returns.
fn appendOwnedName(allocator: std.mem.Allocator, list: *std.ArrayList([]const u8), s: []const u8) !void {
    const owned = try allocator.dupe(u8, s);
    errdefer allocator.free(owned);
    try list.append(allocator, owned);
}

fn collectIdentityTypes(
    io: Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    rel: []const u8,
    depth: usize,
    names: *std.ArrayList([]const u8),
) !void {
    if (depth >= max_walk_depth) return;
    const abs = try std.fs.path.join(allocator, &.{ root, rel });
    defer allocator.free(abs);
    var dir = std.Io.Dir.cwd().openDir(io, abs, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) {
            if (skipDir(entry.name)) continue;
            const child = try std.fs.path.join(allocator, &.{ rel, entry.name });
            defer allocator.free(child);
            try collectIdentityTypes(io, allocator, root, child, depth + 1, names);
            continue;
        }
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        if (skipFile(rel, entry.name)) continue;
        const file_abs = try std.fs.path.join(allocator, &.{ root, rel, entry.name });
        defer allocator.free(file_abs);
        const content = std.Io.Dir.cwd().readFileAlloc(io, file_abs, allocator, .limited(4 * 1024 * 1024)) catch |err| {
            if (err == error.OutOfMemory) return err;
            continue;
        };
        defer allocator.free(content);
        const code = try stripComments(allocator, content);
        defer allocator.free(code);
        try rememberIdentityTypes(allocator, code, names);
    }
}

fn collectTenantTypes(
    io: Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    rel: []const u8,
    depth: usize,
    names: *std.ArrayList([]const u8),
) !void {
    if (depth >= max_walk_depth) return;
    const abs = try std.fs.path.join(allocator, &.{ root, rel });
    defer allocator.free(abs);
    var dir = std.Io.Dir.cwd().openDir(io, abs, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) {
            if (skipDir(entry.name)) continue;
            const child = try std.fs.path.join(allocator, &.{ rel, entry.name });
            defer allocator.free(child);
            try collectTenantTypes(io, allocator, root, child, depth + 1, names);
            continue;
        }
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        if (skipFile(rel, entry.name)) continue;
        const file_abs = try std.fs.path.join(allocator, &.{ root, rel, entry.name });
        defer allocator.free(file_abs);
        const content = std.Io.Dir.cwd().readFileAlloc(io, file_abs, allocator, .limited(4 * 1024 * 1024)) catch |err| {
            if (err == error.OutOfMemory) return err;
            continue;
        };
        defer allocator.free(content);
        const code = try stripComments(allocator, content);
        defer allocator.free(code);
        try rememberTenantTypes(allocator, code, names);
    }
}

fn collectTypeAliases(
    io: Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    rel: []const u8,
    names: *std.ArrayList([]const u8),
) !void {
    var aliases: std.ArrayList(TypeAlias) = .empty;
    defer freeAliases(allocator, &aliases);
    try rememberAliasesIn(io, allocator, root, rel, 0, &aliases);
    try resolveTypeAliases(allocator, names, aliases.items);
}

const TypeAlias = struct {
    name: []const u8,
    target: []const u8,
};

fn freeAliases(allocator: std.mem.Allocator, aliases: *std.ArrayList(TypeAlias)) void {
    for (aliases.items) |alias| {
        allocator.free(alias.name);
        allocator.free(alias.target);
    }
    aliases.deinit(allocator);
}

fn rememberAliasesIn(
    io: Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    rel: []const u8,
    depth: usize,
    aliases: *std.ArrayList(TypeAlias),
) !void {
    if (depth >= max_walk_depth) return;
    const abs = try std.fs.path.join(allocator, &.{ root, rel });
    defer allocator.free(abs);
    var dir = std.Io.Dir.cwd().openDir(io, abs, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) {
            if (skipDir(entry.name)) continue;
            const child = try std.fs.path.join(allocator, &.{ rel, entry.name });
            defer allocator.free(child);
            try rememberAliasesIn(io, allocator, root, child, depth + 1, aliases);
            continue;
        }
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        if (skipFile(rel, entry.name)) continue;
        const file_abs = try std.fs.path.join(allocator, &.{ root, rel, entry.name });
        defer allocator.free(file_abs);
        const content = std.Io.Dir.cwd().readFileAlloc(io, file_abs, allocator, .limited(4 * 1024 * 1024)) catch |err| {
            if (err == error.OutOfMemory) return err;
            continue;
        };
        defer allocator.free(content);
        const code = try stripComments(allocator, content);
        defer allocator.free(code);
        try rememberTypeAliases(allocator, code, aliases);
    }
}

fn rememberTypeAliases(allocator: std.mem.Allocator, code: []const u8, aliases: *std.ArrayList(TypeAlias)) !void {
    var lines = std.mem.splitScalar(u8, code, '\n');
    while (lines.next()) |line| {
        const parsed = typeAliasDecl(std.mem.trim(u8, line, " \t\r")) orelse continue;
        const owned_name = try allocator.dupe(u8, parsed.name);
        errdefer allocator.free(owned_name);
        const owned_target = try allocator.dupe(u8, parsed.target);
        errdefer allocator.free(owned_target);
        try aliases.append(allocator, .{
            .name = owned_name,
            .target = owned_target,
        });
    }
}

fn typeAliasDecl(line: []const u8) ?struct { name: []const u8, target: []const u8 } {
    var rest = line;
    if (std.mem.startsWith(u8, rest, "pub ")) rest = std.mem.trimStart(u8, rest["pub ".len..], " \t");
    if (std.mem.startsWith(u8, rest, "const ")) {
        rest = rest["const ".len..];
    } else if (std.mem.startsWith(u8, rest, "var ")) {
        rest = rest["var ".len..];
    } else return null;
    rest = std.mem.trimStart(u8, rest, " \t");
    var n: usize = 0;
    while (n < rest.len and identChar(rest[n])) : (n += 1) {}
    if (n == 0) return null;
    const name = rest[0..n];
    const eq = std.mem.indexOfScalar(u8, rest, '=') orelse return null;
    var value = std.mem.trim(u8, rest[eq + 1 ..], " \t;");
    if (value.len == 0 or value[0] == '"' or std.mem.startsWith(u8, value, "struct")) return null;
    const begin = value;
    while (value.len > 0 and (identChar(value[0]) or value[0] == '.')) value = value[1..];
    if (value.len != 0 or begin.len == 0) return null;
    const target = if (std.mem.lastIndexOfScalar(u8, begin, '.')) |dot| begin[dot + 1 ..] else begin;
    if (target.len == 0) return null;
    return .{ .name = name, .target = target };
}

fn resolveTypeAliases(allocator: std.mem.Allocator, names: *std.ArrayList([]const u8), aliases: []const TypeAlias) !void {
    var grew = true;
    while (grew) {
        grew = false;
        for (aliases) |alias| {
            if (nameListed(names.items, alias.name)) continue;
            if (!nameListed(names.items, alias.target)) continue;
            try appendOwnedName(allocator, names, alias.name);
            grew = true;
        }
    }
}

fn rememberIdentityTypes(allocator: std.mem.Allocator, code: []const u8, names: *std.ArrayList([]const u8)) !void {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, code, from, "struct")) |at| {
        const name = structNameBefore(code, at) orelse {
            from = at + "struct".len;
            continue;
        };
        const open = std.mem.indexOfPos(u8, code, at, "{") orelse break;
        const close = matchingBrace(code, open) orelse break;
        if (bodyHasIdentityField(code[open .. close + 1]) and !nameListed(names.items, name)) {
            try appendOwnedName(allocator, names, name);
        }
        from = open + 1;
    }
}

fn rememberTenantTypes(allocator: std.mem.Allocator, code: []const u8, names: *std.ArrayList([]const u8)) !void {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, code, from, "struct")) |at| {
        const name = structNameBefore(code, at) orelse {
            from = at + "struct".len;
            continue;
        };
        const open = std.mem.indexOfPos(u8, code, at, "{") orelse break;
        const close = matchingBrace(code, open) orelse break;
        if (bodyHasTenantField(code[open .. close + 1]) and !nameListed(names.items, name)) {
            try appendOwnedName(allocator, names, name);
        }
        from = open + 1;
    }
}

fn structNameBefore(code: []const u8, struct_at: usize) ?[]const u8 {
    var i = struct_at;
    while (i > 0 and (code[i - 1] == ' ' or code[i - 1] == '\t' or code[i - 1] == '\n' or code[i - 1] == '\r')) i -= 1;
    if (i == 0 or code[i - 1] != '=') return null;
    i -= 1;
    while (i > 0 and (code[i - 1] == ' ' or code[i - 1] == '\t')) i -= 1;
    const end = i;
    while (i > 0 and identChar(code[i - 1])) i -= 1;
    if (i == end) return null;
    return code[i..end];
}

fn matchingBrace(code: []const u8, open: usize) ?usize {
    var depth: i32 = 0;
    var in_string = false;
    var in_char = false;
    var i = open;
    while (i < code.len) : (i += 1) {
        const c = code[i];
        if (c == '\n') {
            in_string = false;
            in_char = false;
            continue;
        }
        if (in_string) {
            if (c == '\\' and i + 1 < code.len and code[i + 1] != '\n') {
                i += 1;
                continue;
            }
            if (c == '"') in_string = false;
            continue;
        }
        if (in_char) {
            if (c == '\\' and i + 1 < code.len and code[i + 1] != '\n') {
                i += 1;
                continue;
            }
            if (c == '\'') in_char = false;
            continue;
        }
        if (c == '"') {
            in_string = true;
            continue;
        }
        if (c == '\'') {
            in_char = true;
            continue;
        }
        if (c == '{') depth += 1;
        if (c == '}') {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

fn bodyHasNamedField(body: []const u8, fields: []const []const u8) bool {
    for (fields) |field| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, body, from, field)) |at| {
            const before_ok = at == 0 or !identChar(body[at - 1]);
            var after = at + field.len;
            while (after < body.len and (body[after] == ' ' or body[after] == '\t' or body[after] == '\n' or body[after] == '\r')) : (after += 1) {}
            if (before_ok and after < body.len and body[after] == ':') return true;
            from = at + 1;
        }
    }
    return false;
}

fn bodyHasIdentityField(body: []const u8) bool {
    return bodyHasNamedField(body, &.{ "tenant_id", "tenantId", "user_id", "userId", "org_id", "orgId", "app_id", "appId", "workspace_id", "company_id", "shop_id" });
}

fn bodyHasTenantField(body: []const u8) bool {
    return bodyHasNamedField(body, &.{ "tenant_id", "tenantId", "org_id", "orgId", "app_id", "appId", "workspace_id", "company_id", "shop_id" });
}

fn functionStampsCallerUser(code: []const u8, at: usize) bool {
    // Scope the exemption to the function containing this bindJson call.
    // A file-level check let one correctly audited handler hide another one.
    var search: usize = 0;
    var span_start: ?usize = null;
    var span_end: usize = 0;
    while (std.mem.indexOfPos(u8, code, search, "fn ")) |fn_at| {
        search = fn_at + 3;
        if (fn_at > at) break;
        const open = std.mem.indexOfScalarPos(u8, code, search, '{') orelse break;
        const close = matchingBrace(code, open) orelse continue;
        if (fn_at < at and at < close) {
            span_start = fn_at;
            span_end = close;
        }
    }
    const start = span_start orelse return false;
    const body = code[start..span_end];
    const reads_caller = std.mem.indexOf(u8, body, "requireCaller") != null or
        std.mem.indexOf(u8, body, "requireUserId") != null or
        std.mem.indexOf(u8, body, "userIdInt") != null;
    const stamps = std.mem.indexOf(u8, body, ".user_id = caller") != null or
        std.mem.indexOf(u8, body, ".userId = caller") != null;
    return reads_caller and stamps;
}

fn nameListed(names: []const []const u8, name: []const u8) bool {
    for (names) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

fn scanExtractQuery(
    allocator: std.mem.Allocator,
    rel: []const u8,
    content: []const u8,
    code: []const u8,
    identity_types: []const []const u8,
    findings: *std.ArrayList(Finding),
    rules: HardenRules,
) !void {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, code, from, "extractQuery")) |at| {
        from = at + "extractQuery".len;
        if (!callTypeHasIdentity(code, from, true, identity_types)) continue;
        const line = lineOf(code, at);
        try addTenantFinding(allocator, findings, rules, "tenant-from-query", content, rel, line, "tenant or user identity is read from the query string");
    }
}

fn scanExtractPath(
    allocator: std.mem.Allocator,
    rel: []const u8,
    content: []const u8,
    code: []const u8,
    identity_types: []const []const u8,
    findings: *std.ArrayList(Finding),
    reconciled: bool,
) !void {
    if (reconciled) return;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, code, from, "extractPath")) |at| {
        from = at + "extractPath".len;
        if (at > 0 and identChar(code[at - 1])) continue;
        if (!callTypeHasIdentity(code, from, true, identity_types)) continue;
        const line = lineOf(code, at);
        if (lineIgnored(content, line, "tenant-from-path")) continue;
        try addFinding(allocator, findings, "tenant-from-path", true, rel, line, "tenant or user identity is read from the route path");
    }
}

fn scanJsonLookup(
    allocator: std.mem.Allocator,
    rel: []const u8,
    content: []const u8,
    code: []const u8,
    findings: *std.ArrayList(Finding),
    rules: HardenRules,
) !void {
    if (std.mem.indexOf(u8, code, "ctx.body") == null) return;
    if (std.mem.indexOf(u8, code, "parseFromSlice") == null) return;
    const value_parse = std.mem.indexOf(u8, code, "std.json.Value") != null or
        std.mem.indexOf(u8, code, "object.get") != null;
    if (!value_parse) return;

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);
    var split = std.mem.splitScalar(u8, code, '\n');
    while (split.next()) |line| try lines.append(allocator, line);

    var win_buf: [2048]u8 = undefined;
    for (lines.items, 0..) |raw, i| {
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (trimmed.len == 0) continue;
        if (!startsJsonGet(trimmed)) continue;
        const window = statementWindow(lines.items, i, &win_buf);
        if (std.mem.indexOf(u8, window, "query.get") != null or std.mem.indexOf(u8, window, "form.get") != null) continue;
        if (!identityKeyIn(window)) continue;
        const line = i + 1;
        try addTenantFinding(allocator, findings, rules, "tenant-from-body", content, rel, line, "tenant or user identity is read from the request body");
    }
}

fn startsJsonGet(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "object.get") != null or hasCall(line, "get");
}

fn fileReconcilesIdentity(code: []const u8) bool {
    return std.mem.indexOf(u8, code, "requireTenantId") != null or
        std.mem.indexOf(u8, code, "requireUserId") != null or
        std.mem.indexOf(u8, code, "tenantId(") != null or
        std.mem.indexOf(u8, code, "userId(") != null or
        std.mem.indexOf(u8, code, "getAttr(\"tenant_id\")") != null or
        std.mem.indexOf(u8, code, "getAttr(\"user_id\")") != null;
}

fn scanJsonIdentity(
    allocator: std.mem.Allocator,
    rel: []const u8,
    content: []const u8,
    code: []const u8,
    identity_types: []const []const u8,
    tenant_types: []const []const u8,
    findings: *std.ArrayList(Finding),
    rules: HardenRules,
) !void {
    const calls = [_]struct { name: []const u8, second: bool }{
        .{ .name = "extractJsonValidated", .second = true },
        .{ .name = "extractJsonLoose", .second = true },
        .{ .name = "extractJson", .second = true },
        .{ .name = "bindJsonLoose", .second = false },
        .{ .name = "bindJson", .second = false },
    };
    for (calls) |call| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, code, from, call.name)) |at| {
            from = at + call.name.len;
            // `extractJson` is a prefix of the longer names; those are scanned
            // by their own entries, and the longer name is not a call of this one.
            if (call.second and at > 0 and identChar(code[at - 1])) continue;
            if (!call.second and std.mem.startsWith(u8, code[at..], "bindJsonLoose") and std.mem.eql(u8, call.name, "bindJson")) continue;
            if (std.mem.eql(u8, call.name, "extractJson") and longerExtract(code, at)) continue;
            if (!callTypeHasIdentity(code, from, call.second, identity_types)) continue;
            const type_start = typeArgStart(code, from, call.second) orelse continue;
            if (!typeHasTenantIdentity(code, type_start, tenant_types) and functionStampsCallerUser(code, at)) continue;
            const line = lineOf(code, at);
            try addTenantFinding(allocator, findings, rules, "tenant-from-body", content, rel, line, "tenant or user identity is read from the request body");
        }
    }
}

fn longerExtract(code: []const u8, at: usize) bool {
    return std.mem.startsWith(u8, code[at..], "extractJsonValidated") or std.mem.startsWith(u8, code[at..], "extractJsonLoose");
}

fn callTypeHasIdentity(code: []const u8, after_name: usize, second: bool, names: []const []const u8) bool {
    const start = typeArgStart(code, after_name, second) orelse return false;
    return typeHasIdentity(code, start, names);
}

fn typeArgStart(code: []const u8, after_name: usize, second: bool) ?usize {
    var i = after_name;
    while (i < code.len and (code[i] == ' ' or code[i] == '\t' or code[i] == '\n' or code[i] == '\r')) : (i += 1) {}
    if (i >= code.len or code[i] != '(') return null;
    i += 1;
    if (!second) return i;
    var depth: i32 = 1;
    var in_string = false;
    var in_char = false;
    var comma: ?usize = null;
    while (i < code.len) : (i += 1) {
        const c = code[i];
        if (c == '\n') {
            in_string = false;
            in_char = false;
            continue;
        }
        if (in_string) {
            if (c == '\\' and i + 1 < code.len and code[i + 1] != '\n') {
                i += 1;
                continue;
            }
            if (c == '"') in_string = false;
            continue;
        }
        if (in_char) {
            if (c == '\\' and i + 1 < code.len and code[i + 1] != '\n') {
                i += 1;
                continue;
            }
            if (c == '\'') in_char = false;
            continue;
        }
        if (c == '"') {
            in_string = true;
            continue;
        }
        if (c == '\'') {
            in_char = true;
            continue;
        }
        if (c == '(') depth += 1;
        if (c == ')') {
            depth -= 1;
            if (depth == 0) break;
        }
        if (c == ',' and depth == 1 and comma == null) comma = i;
    }
    return (comma orelse return null) + 1;
}

fn typeHasTenantIdentity(code: []const u8, start: usize, names: []const []const u8) bool {
    var i = start;
    while (i < code.len) {
        while (i < code.len and (code[i] == ' ' or code[i] == '\t' or code[i] == '\n' or code[i] == '\r')) : (i += 1) {}
        if (i >= code.len) return false;
        if (code[i] == '?' or code[i] == '*') {
            i += 1;
            continue;
        }
        if (code[i] == '[') {
            const close = std.mem.indexOfScalarPos(u8, code, i, ']') orelse return false;
            i = close + 1;
            continue;
        }
        if (std.mem.startsWith(u8, code[i..], "const ")) {
            i += "const ".len;
            continue;
        }
        break;
    }
    if (std.mem.startsWith(u8, code[i..], "struct")) {
        const open = std.mem.indexOfPos(u8, code, i, "{") orelse return false;
        const close = matchingBrace(code, open) orelse return false;
        return bodyHasTenantField(code[open .. close + 1]);
    }
    const begin = i;
    while (i < code.len and (identChar(code[i]) or code[i] == '.')) : (i += 1) {}
    if (i == begin) return false;
    const raw = code[begin..i];
    const name = if (std.mem.lastIndexOfScalar(u8, raw, '.')) |dot| raw[dot + 1 ..] else raw;
    var needle_buf: [96]u8 = undefined;
    const needle = std.fmt.bufPrint(&needle_buf, "const {s} = struct", .{name}) catch return false;
    if (std.mem.indexOf(u8, code, needle)) |at| {
        const open = std.mem.indexOfPos(u8, code, at, "{") orelse return false;
        const close = matchingBrace(code, open) orelse return false;
        return bodyHasTenantField(code[open .. close + 1]);
    }
    return nameListed(names, name);
}

fn typeHasIdentity(code: []const u8, start: usize, names: []const []const u8) bool {
    var i = start;
    while (i < code.len) {
        while (i < code.len and (code[i] == ' ' or code[i] == '\t' or code[i] == '\n' or code[i] == '\r')) : (i += 1) {}
        if (i >= code.len) return false;
        if (code[i] == '?' or code[i] == '*') {
            i += 1;
            continue;
        }
        if (code[i] == '[') {
            const close = std.mem.indexOfScalarPos(u8, code, i, ']') orelse return false;
            i = close + 1;
            continue;
        }
        if (std.mem.startsWith(u8, code[i..], "const ")) {
            i += "const ".len;
            continue;
        }
        break;
    }
    if (std.mem.startsWith(u8, code[i..], "struct")) {
        const open = std.mem.indexOfPos(u8, code, i, "{") orelse return false;
        const close = matchingBrace(code, open) orelse return false;
        return bodyHasIdentityField(code[open .. close + 1]);
    }
    const begin = i;
    while (i < code.len and (identChar(code[i]) or code[i] == '.')) : (i += 1) {}
    if (i == begin) return false;
    const raw = code[begin..i];
    const name = if (std.mem.lastIndexOfScalar(u8, raw, '.')) |dot| raw[dot + 1 ..] else raw;
    return nameListed(names, name);
}

fn callReadsBody(code: []const u8, call: []const u8) bool {
    if (std.mem.indexOf(u8, call, "ctx.body") != null or std.mem.indexOf(u8, call, ".body") != null) return true;
    var lines = std.mem.splitScalar(u8, code, '\n');
    while (lines.next()) |line| {
        const local = bodyLocalName(std.mem.trim(u8, line, " \t\r")) orelse continue;
        if (identUsed(call, local)) return true;
    }
    return false;
}

fn bodyLocalName(line: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, line, "ctx.body") == null) return null;
    var rest = line;
    if (std.mem.startsWith(u8, rest, "pub ")) rest = std.mem.trimStart(u8, rest["pub ".len..], " \t");
    if (std.mem.startsWith(u8, rest, "const ")) {
        rest = rest["const ".len..];
    } else if (std.mem.startsWith(u8, rest, "var ")) {
        rest = rest["var ".len..];
    } else return null;
    rest = std.mem.trimStart(u8, rest, " \t");
    var n: usize = 0;
    while (n < rest.len and identChar(rest[n])) : (n += 1) {}
    if (n == 0) return null;
    return rest[0..n];
}

fn identUsed(text: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, name)) |at| {
        const before_ok = at == 0 or !identChar(text[at - 1]);
        const after = at + name.len;
        const after_ok = after == text.len or !identChar(text[after]);
        if (before_ok and after_ok) return true;
        from = at + 1;
    }
    return false;
}

fn scanBoundIdentity(
    allocator: std.mem.Allocator,
    rel: []const u8,
    content: []const u8,
    code: []const u8,
    identity_types: []const []const u8,
    findings: *std.ArrayList(Finding),
    rules: HardenRules,
) !void {
    const names = [_][]const u8{ "bindMultipart", "bindQuery", "bindForm" };
    for (names) |name| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, code, from, name)) |at| {
            from = at + name.len;
            if (at > 0 and identChar(code[at - 1])) continue;
            if (!callTypeHasIdentity(code, from, false, identity_types)) continue;
            const line = lineOf(code, at);
            try addTenantFinding(allocator, findings, rules, "tenant-from-query", content, rel, line, "tenant or user identity is read from the query string");
        }
    }
}

fn scanParsedBody(
    allocator: std.mem.Allocator,
    rel: []const u8,
    content: []const u8,
    code: []const u8,
    identity_types: []const []const u8,
    findings: *std.ArrayList(Finding),
    rules: HardenRules,
) !void {
    const names = [_][]const u8{ "parseFromSliceLeaky", "parseFromSlice" };
    for (names) |name| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, code, from, name)) |at| {
            from = at + name.len;
            if (std.mem.eql(u8, name, "parseFromSlice") and std.mem.startsWith(u8, code[at..], "parseFromSliceLeaky")) continue;
            if (!callTypeHasIdentity(code, from, false, identity_types)) continue;
            const call = callText(code, from) orelse continue;
            if (!callReadsBody(code, call)) continue;
            const line = lineOf(code, at);
            try addTenantFinding(allocator, findings, rules, "tenant-from-body", content, rel, line, "tenant or user identity is read from the request body");
        }
    }
}

fn callText(code: []const u8, after_name: usize) ?[]const u8 {
    var i = after_name;
    while (i < code.len and (code[i] == ' ' or code[i] == '\t' or code[i] == '\n' or code[i] == '\r')) : (i += 1) {}
    if (i >= code.len or code[i] != '(') return null;
    const start = i;
    var depth: i32 = 0;
    var in_string = false;
    var in_char = false;
    while (i < code.len) : (i += 1) {
        const c = code[i];
        if (c == '\n') {
            in_string = false;
            in_char = false;
            continue;
        }
        if (in_string) {
            if (c == '\\' and i + 1 < code.len and code[i + 1] != '\n') {
                i += 1;
                continue;
            }
            if (c == '"') in_string = false;
            continue;
        }
        if (in_char) {
            if (c == '\\' and i + 1 < code.len and code[i + 1] != '\n') {
                i += 1;
                continue;
            }
            if (c == '\'') in_char = false;
            continue;
        }
        if (c == '"') {
            in_string = true;
            continue;
        }
        if (c == '\'') {
            in_char = true;
            continue;
        }
        if (c == '(') depth += 1;
        if (c == ')') {
            depth -= 1;
            if (depth == 0) return code[start .. i + 1];
        }
    }
    return null;
}

fn identityKeyAlias(line: []const u8) ?[]const u8 {
    var rest = line;
    if (std.mem.startsWith(u8, rest, "pub ")) rest = std.mem.trimStart(u8, rest["pub ".len..], " \t");
    if (std.mem.startsWith(u8, rest, "const ")) {
        rest = rest["const ".len..];
    } else if (std.mem.startsWith(u8, rest, "var ")) {
        rest = rest["var ".len..];
    } else return null;
    rest = std.mem.trimStart(u8, rest, " \t");
    var n: usize = 0;
    while (n < rest.len and identChar(rest[n])) : (n += 1) {}
    if (n == 0) return null;
    const name = rest[0..n];
    const eq = std.mem.indexOfScalar(u8, rest, '=') orelse return null;
    const value = std.mem.trim(u8, rest[eq + 1 ..], " \t;");
    if (identityKeyIn(value)) return name;
    return null;
}

fn aliasKeyUsed(window: []const u8, aliases: []const []const u8) bool {
    for (aliases) |alias| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, window, from, alias)) |at| {
            const before_ok = at == 0 or !identChar(window[at - 1]);
            const after = at + alias.len;
            const after_ok = after == window.len or !identChar(window[after]);
            if (before_ok and after_ok) return true;
            from = at + 1;
        }
    }
    return false;
}

fn scanRouteTable(allocator: std.mem.Allocator, rel: []const u8, code: []const u8, state: *ScanState) !void {
    if (std.mem.indexOf(u8, code, "RouteSpec") == null and std.mem.indexOf(u8, code, "SseSpec") == null) return;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, code, from, ".handler")) |at| {
        from = at + ".handler".len;
        const entry = routeEntry(code, at) orelse continue;
        const line = lineOf(code, at);
        switch (classifyRoute(entry)) {
            .public => {},
            .explicit => {
                state.protected = true;
                if (state.protected_site.file.len == 0) {
                    state.protected_site = .{ .file = try allocator.dupe(u8, rel), .line = line };
                }
            },
            .inherited => {
                state.inherited_route = true;
                if (state.inherited_site.file.len == 0) {
                    state.inherited_site = .{ .file = try allocator.dupe(u8, rel), .line = line };
                }
            },
        }
    }
}

const RouteClass = enum { public, explicit, inherited };

fn classifyRoute(entry: []const u8) RouteClass {
    if (std.mem.indexOf(u8, entry, ".permission") != null or std.mem.indexOf(u8, entry, ".roles") != null) return .explicit;
    const auth_at = std.mem.indexOf(u8, entry, ".auth") orelse return .inherited;
    const rest = entry[auth_at..];
    if (std.mem.indexOf(u8, rest, ".jwt") != null or std.mem.indexOf(u8, rest, ".optional") != null) return .explicit;
    if (std.mem.indexOf(u8, rest, ".public") != null) return .public;
    return .inherited;
}

fn isInsideLiteral(code: []const u8, pos: usize) bool {
    const line_start = if (std.mem.lastIndexOfScalar(u8, code[0..pos], '\n')) |nl| nl + 1 else 0;
    var in_string = false;
    var in_char = false;
    var i = line_start;
    while (i < pos) : (i += 1) {
        const c = code[i];
        if (in_string) {
            if (c == '\\' and i + 1 < pos) {
                i += 1;
                continue;
            }
            if (c == '"') in_string = false;
            continue;
        }
        if (in_char) {
            if (c == '\\' and i + 1 < pos) {
                i += 1;
                continue;
            }
            if (c == '\'') in_char = false;
            continue;
        }
        if (c == '"') {
            in_string = true;
            continue;
        }
        if (c == '\'') {
            in_char = true;
            continue;
        }
    }
    return in_string or in_char;
}

fn routeEntry(code: []const u8, handler_at: usize) ?[]const u8 {
    var depth: i32 = 0;
    var i = handler_at;
    var start: ?usize = null;
    while (i > 0) {
        i -= 1;
        const c = code[i];
        if (c == '}' and !isInsideLiteral(code, i)) depth += 1;
        if (c == '{' and !isInsideLiteral(code, i)) {
            if (depth == 0) {
                start = i;
                break;
            }
            depth -= 1;
        }
    }
    const open = start orelse return null;
    const close = matchingBrace(code, open) orelse return null;
    return code[open .. close + 1];
}

fn lineOf(code: []const u8, at: usize) usize {
    var line: usize = 1;
    for (code[0..at]) |c| {
        if (c == '\n') line += 1;
    }
    return line;
}

fn dirExists(io: Io, path: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

fn skipDir(name: []const u8) bool {
    return std.mem.eql(u8, name, ".git") or
        std.mem.eql(u8, name, ".zig-cache") or
        std.mem.eql(u8, name, "zig-cache") or
        std.mem.eql(u8, name, "zig-out");
}

fn skipFile(rel_dir: []const u8, name: []const u8) bool {
    if (std.mem.eql(u8, name, "test.zig") or std.mem.eql(u8, name, "tests.zig")) return true;
    if (std.mem.indexOf(u8, rel_dir, "/tests") != null) return true;
    if (std.mem.endsWith(u8, rel_dir, "tests")) return true;
    return false;
}

fn containsAuthInstall(content: []const u8) bool {
    return std.mem.indexOf(u8, content, "jwtAuthFromCatalog") != null or
        std.mem.indexOf(u8, content, "authFromCatalog") != null or
        std.mem.indexOf(u8, content, "jwtAuthMiddleware") != null;
}

fn isHttpStart(line: []const u8) bool {
    return hasCall(line, "Server.init") or hasCall(line, "Server.initWithConfig") or
        (std.mem.indexOf(u8, line, "Server") != null and (hasCall(line, ".init") or hasCall(line, ".initWithConfig")));
}

fn isProtected(line: []const u8) bool {
    const jwt = std.mem.indexOf(u8, line, ".auth") != null and
        (std.mem.indexOf(u8, line, ".jwt") != null or std.mem.indexOf(u8, line, ".optional") != null);
    return jwt or std.mem.indexOf(u8, line, ".permission") != null or std.mem.indexOf(u8, line, ".roles") != null;
}

fn startsProtected(line: []const u8) bool {
    return std.mem.indexOf(u8, line, ".auth") != null or
        std.mem.indexOf(u8, line, ".permission") != null or
        std.mem.indexOf(u8, line, ".roles") != null;
}

fn mentionsRouteRegister(line: []const u8) bool {
    if (std.mem.indexOf(u8, line, "mountAll") != null or
        std.mem.indexOf(u8, line, "addRoute") != null or
        std.mem.indexOf(u8, line, "registerRoutes") != null or
        std.mem.indexOf(u8, line, ".mount(") != null) return true;
    const methods = [_][]const u8{ ".get(", ".post(", ".put(", ".delete(", ".patch(", ".head(", ".options(", ".ws(" };
    for (methods) |method| {
        if (std.mem.indexOf(u8, line, method) != null) return true;
    }
    return false;
}

fn isRouteRegister(line: []const u8) bool {
    if (std.mem.indexOf(u8, line, "mountAll") != null or
        std.mem.indexOf(u8, line, "addRoute") != null or
        std.mem.indexOf(u8, line, "registerRoutes") != null or
        mountCall(line)) return true;
    return runtimeRouteCall(line);
}

fn mountCall(text: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, ".mount(")) |at| {
        if (callCommaCount(text[at + ".mount".len ..]) >= 1) return true;
        from = at + ".mount(".len;
    }
    return false;
}

/// Runtime scope routes take a path, a handler, and user data. A lookup such
/// as `catalog_slot.get()` or `map.get(key)` does not.
fn runtimeRouteCall(text: []const u8) bool {
    const methods = [_][]const u8{ ".get(", ".post(", ".put(", ".delete(", ".patch(", ".head(", ".options(", ".ws(" };
    for (methods) |method| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, text, from, method)) |at| {
            if (callCommaCount(text[at + method.len - 1 ..]) >= 2) return true;
            from = at + method.len;
        }
    }
    return false;
}

fn callCommaCount(call: []const u8) usize {
    if (call.len == 0 or call[0] != '(') return 0;
    var depth: i32 = 0;
    var commas: usize = 0;
    var in_string = false;
    var in_char = false;
    var i: usize = 0;
    while (i < call.len) : (i += 1) {
        const c = call[i];
        if (c == '\n') {
            in_string = false;
            in_char = false;
            continue;
        }
        if (in_string) {
            if (c == '\\' and i + 1 < call.len and call[i + 1] != '\n') {
                i += 1;
                continue;
            }
            if (c == '"') in_string = false;
            continue;
        }
        if (in_char) {
            if (c == '\\' and i + 1 < call.len and call[i + 1] != '\n') {
                i += 1;
                continue;
            }
            if (c == '\'') in_char = false;
            continue;
        }
        if (c == '"') {
            in_string = true;
            continue;
        }
        if (c == '\'') {
            in_char = true;
            continue;
        }
        if (c == '(' or c == '[' or c == '{') depth += 1;
        if (c == ')' or c == ']' or c == '}') {
            depth -= 1;
            if (depth == 0) return commas;
        }
        if (c == ',' and depth == 1) commas += 1;
    }
    return commas;
}

fn isUploadParse(line: []const u8) bool {
    if (std.mem.indexOf(u8, line, "extractMultipartGuarded") != null) return false;
    return std.mem.indexOf(u8, line, "extractMultipart") != null or
        std.mem.indexOf(u8, line, "bindMultipart") != null or
        hasCall(line, "Multipart.parse") or
        hasCall(line, ".multipart");
}

fn mentionsTimeout(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "header_timeout_ms") != null or
        std.mem.indexOf(u8, line, "body_timeout_ms") != null or
        std.mem.indexOf(u8, line, "response_write_timeout_ms") != null or
        std.mem.indexOf(u8, line, "ws_write_timeout_ms") != null or
        std.mem.indexOf(u8, line, "request_timeout_ms") != null;
}

fn timeoutDisabled(line: []const u8) bool {
    return assignsZero(line, "header_timeout_ms") or
        assignsZero(line, "body_timeout_ms") or
        assignsZero(line, "response_write_timeout_ms") or
        assignsZero(line, "ws_write_timeout_ms") or
        assignsZero(line, "request_timeout_ms");
}

fn assignsZero(line: []const u8, field: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, line, from, field)) |at| {
        from = at + field.len;
        if (at > 0 and identChar(line[at - 1])) continue;
        const rest = std.mem.trimStart(u8, line[at + field.len ..], " \t");
        if (!std.mem.startsWith(u8, rest, "=") or std.mem.startsWith(u8, rest, "==")) continue;
        const value = std.mem.trimStart(u8, rest[1..], " \t");
        if (rhsIsZero(value)) return true;
    }
    return false;
}

fn isZeroIntLiteral(tok: []const u8) bool {
    if (tok.len == 0) return false;
    const val = std.fmt.parseInt(u64, tok, 0) catch return false;
    return val == 0;
}

fn rhsIsZero(value: []const u8) bool {
    if (value.len == 0) return false;
    if (value[0] == '0') {
        var end: usize = 0;
        while (end < value.len and (std.ascii.isAlphanumeric(value[end]) or value[end] == '_')) : (end += 1) {}
        if (end < value.len and value[end] == '.') return false;
        return isZeroIntLiteral(value[0..end]);
    }
    if (!std.mem.startsWith(u8, value, "@as(")) return false;
    const comma = std.mem.lastIndexOfScalar(u8, value, ',') orelse return false;
    const tail = std.mem.trim(u8, value[comma + 1 ..], " \t);,");
    return isZeroIntLiteral(tail);
}

fn hasWeakIoRandom(line: []const u8) bool {
    const needle = "std.Io.random";
    const secure = "std.Io.randomSecure";
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, line, from, needle)) |at| {
        if (std.mem.startsWith(u8, line[at..], secure)) {
            from = at + secure.len;
            continue;
        }
        return true;
    }
    return false;
}

fn startsEntropy(line: []const u8) bool {
    return hasWeakIoRandom(line) or
        std.mem.indexOf(u8, line, "std.crypto.random") != null or
        weakPrngName(line);
}

fn weakEntropy(line: []const u8) bool {
    return hasWeakIoRandom(line) or
        std.mem.indexOf(u8, line, "std.crypto.random") != null or
        weakPrngSeed(line);
}

fn weakPrngSeed(line: []const u8) bool {
    if (std.mem.indexOf(u8, line, ".init") == null) return false;
    return weakPrngName(line);
}

fn weakPrngName(line: []const u8) bool {
    const weak = [_][]const u8{
        "DefaultPrng", "DefaultCsprng", "Xoshiro256", "Xoroshiro128", "Pcg",
        "Isaac64",     "Sfc64",         "RomuTrio",   "SplitMix64",
    };
    for (weak) |name| {
        if (std.mem.indexOf(u8, line, name) != null) return true;
    }
    return false;
}

/// `const Rng = std.Random.Xoshiro256` — the seed call may be on a later line.
fn prngAliasName(line: []const u8, window: []const u8) ?[]const u8 {
    if (!weakPrngName(window) or std.mem.indexOf(u8, window, ".init") != null) return null;
    var rest = line;
    if (std.mem.startsWith(u8, rest, "pub ")) rest = std.mem.trimStart(u8, rest["pub ".len..], " \t");
    if (std.mem.startsWith(u8, rest, "const ")) {
        rest = rest["const ".len..];
    } else if (std.mem.startsWith(u8, rest, "var ")) {
        rest = rest["var ".len..];
    } else return null;
    rest = std.mem.trimStart(u8, rest, " \t");
    var n: usize = 0;
    while (n < rest.len and (std.ascii.isAlphanumeric(rest[n]) or rest[n] == '_')) : (n += 1) {}
    if (n == 0) return null;
    return rest[0..n];
}

fn aliasSeed(window: []const u8, aliases: []const []const u8) bool {
    for (aliases) |alias| {
        if (aliasInit(window, alias)) return true;
    }
    return false;
}

fn aliasMention(text: []const u8, aliases: []const []const u8) bool {
    for (aliases) |alias| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, text, from, alias)) |at| {
            const before_ok = at == 0 or !identChar(text[at - 1]);
            const after = at + alias.len;
            const after_ok = after == text.len or !identChar(text[after]);
            if (before_ok and after_ok) return true;
            from = at + 1;
        }
    }
    return false;
}

fn aliasInit(text: []const u8, alias: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, alias)) |at| {
        const before_ok = at == 0 or !identChar(text[at - 1]);
        const after = at + alias.len;
        const after_ok = after == text.len or !identChar(text[after]);
        if (before_ok and after_ok) {
            var i = after;
            while (i < text.len and (text[i] == ' ' or text[i] == '\t')) : (i += 1) {}
            if (std.mem.startsWith(u8, text[i..], ".init")) return true;
        }
        from = at + 1;
    }
    return false;
}

fn identChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn startsTenantRead(line: []const u8) bool {
    if (std.mem.indexOf(u8, line, "tenant_source") != null) return true;
    if (std.mem.indexOf(u8, line, "query.get") != null or formMapRead(line)) return true;
    if (std.mem.indexOf(u8, line, "query.contains") != null or formContains(line)) return true;
    return tenantReadCall(line);
}

fn tenantReadCall(line: []const u8) bool {
    const names = [_][]const u8{
        "queryParam",       "queryStr",    "queryInt",   "requestParam",
        "nestedParam",      "paramPath",   "formValue",  "formValues",
        "formArray",        "queryValues", "queryArray", "extractQueryToken",
        "extractFormToken",
    };
    for (names) |name| {
        if (hasCall(line, name)) return true;
    }
    return false;
}

fn tenantFromQuery(line: []const u8) bool {
    if (std.mem.indexOf(u8, line, "tenant_source") != null and std.mem.indexOf(u8, line, ".query") != null) return true;
    if (!startsTenantRead(line) and !tenantReadName(line) and
        std.mem.indexOf(u8, line, "query.get") == null and
        !formMapRead(line) and
        std.mem.indexOf(u8, line, "query.contains") == null and
        !formContains(line)) return false;
    return identityKeyIn(line);
}

fn identityKeyIn(text: []const u8) bool {
    const keys = [_][]const u8{ "tenant_id", "tenantId", "user_id", "userId", "org_id", "orgId", "app_id", "appId", "workspace_id", "company_id", "shop_id" };
    for (keys) |key| {
        var exact_buf: [32]u8 = undefined;
        const exact = std.fmt.bufPrint(&exact_buf, "\"{s}\"", .{key}) catch continue;
        if (std.mem.indexOf(u8, text, exact) != null) return true;
        var dotted_buf: [40]u8 = undefined;
        const dotted = std.fmt.bufPrint(&dotted_buf, ".{s}\"", .{key}) catch continue;
        if (std.mem.indexOf(u8, text, dotted) != null) return true;
        var bracket_buf: [40]u8 = undefined;
        const bracket = std.fmt.bufPrint(&bracket_buf, "[{s}]", .{key}) catch continue;
        if (std.mem.indexOf(u8, text, bracket) != null) return true;
    }
    return false;
}

fn startsPathRead(line: []const u8) bool {
    if (std.mem.indexOf(u8, line, "params.get") != null or std.mem.indexOf(u8, line, "params.contains") != null) return true;
    return hasCall(line, "paramInt") or hasCall(line, "paramStr") or hasCall(line, "pathParam") or hasCall(line, "param");
}

fn formMapRead(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "form.get") != null or std.mem.indexOf(u8, line, "form.?.get") != null;
}

fn formContains(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "form.contains") != null or std.mem.indexOf(u8, line, "form.?.contains") != null;
}

fn mapAlias(line: []const u8, source: []const u8) ?[]const u8 {
    var rest = line;
    if (std.mem.startsWith(u8, rest, "pub ")) rest = std.mem.trimStart(u8, rest["pub ".len..], " \t");
    if (std.mem.startsWith(u8, rest, "const ")) {
        rest = rest["const ".len..];
    } else if (std.mem.startsWith(u8, rest, "var ")) {
        rest = rest["var ".len..];
    } else return null;
    rest = std.mem.trimStart(u8, rest, " \t");
    var n: usize = 0;
    while (n < rest.len and identChar(rest[n])) : (n += 1) {}
    if (n == 0) return null;
    const name = rest[0..n];
    const eq = std.mem.indexOfScalar(u8, rest, '=') orelse return null;
    var value = std.mem.trim(u8, rest[eq + 1 ..], " \t;");
    if (!std.mem.startsWith(u8, value, source)) return null;
    value = value[source.len..];
    if (value.len > 0 and identChar(value[0])) return null;
    return name;
}

fn aliasMapRead(line: []const u8, aliases: []const []const u8) bool {
    for (aliases) |alias| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, line, from, alias)) |at| {
            const before_ok = at == 0 or !identChar(line[at - 1]);
            var i = at + alias.len;
            if (before_ok and i < line.len and line[i] == '.') {
                i += 1;
                if (std.mem.startsWith(u8, line[i..], "get") or std.mem.startsWith(u8, line[i..], "contains")) return true;
            }
            from = at + 1;
        }
    }
    return false;
}

fn tenantResolverFromQuery(window: []const u8) bool {
    const at = std.mem.indexOf(u8, window, "query_keys") orelse return true;
    const eq = std.mem.indexOfScalarPos(u8, window, at, '=') orelse return true;
    const value = std.mem.trimStart(u8, window[eq + 1 ..], " \t\r\n");
    return !(std.mem.startsWith(u8, value, "&.{}") or std.mem.startsWith(u8, value, ".{}"));
}

fn tenantReadName(line: []const u8) bool {
    const names = [_][]const u8{
        "queryParam",       "queryStr",    "queryInt",   "requestParam",
        "nestedParam",      "paramPath",   "formValue",  "formValues",
        "formArray",        "queryValues", "queryArray", "extractQueryToken",
        "extractFormToken",
    };
    for (names) |name| {
        if (std.mem.indexOf(u8, line, name) != null) return true;
    }
    return std.mem.indexOf(u8, line, "query.get") != null or formMapRead(line) or
        std.mem.indexOf(u8, line, "query.contains") != null or formContains(line);
}

fn hasCall(text: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, name)) |at| {
        // `requestParam(` contains the letters `param(`. A path read must not
        // treat that longer name as `param`.
        const bounded = name.len == 0 or !identChar(name[0]) or at == 0 or !identChar(text[at - 1]);
        var i = at + name.len;
        while (i < text.len and (text[i] == ' ' or text[i] == '\t')) : (i += 1) {}
        if (bounded and i < text.len and text[i] == '(') return true;
        from = at + 1;
    }
    return false;
}

/// Join the statement that starts on `start`. A following line is included
/// only while this statement is still open, so the next call cannot lend
/// its argument, `.init`, or `= 0` to this one.
fn statementWindow(lines: []const []const u8, start: usize, buf: []u8) []const u8 {
    var n: usize = 0;
    var depth: i32 = 0;
    var i = start;
    const end = @min(lines.len, start + 8);
    while (i < end) : (i += 1) {
        const line = std.mem.trim(u8, lines[i], " \t\r");
        if (line.len == 0) {
            if (depth <= 0 and n != 0 and !endsOpen(buf[0..n])) break;
            continue;
        }
        if (n != 0 and n < buf.len) {
            buf[n] = ' ';
            n += 1;
        }
        const take = @min(line.len, buf.len - n);
        @memcpy(buf[n..][0..take], line[0..take]);
        n += take;
        depth = scanDepth(line, depth);
        if (n == buf.len) break;
        if (depth > 0) continue;
        if (hasTerminator(line) or !statementContinues(lines, i, buf[0..n])) break;
    }
    return buf[0..n];
}

fn hasTerminator(line: []const u8) bool {
    var depth: i32 = 0;
    var in_string = false;
    var in_char = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (in_string) {
            if (c == '\\' and i + 1 < line.len) {
                i += 1;
                continue;
            }
            if (c == '"') in_string = false;
            continue;
        }
        if (in_char) {
            if (c == '\\' and i + 1 < line.len) {
                i += 1;
                continue;
            }
            if (c == '\'') in_char = false;
            continue;
        }
        if (c == '"') {
            in_string = true;
            continue;
        }
        if (c == '\'') {
            in_char = true;
            continue;
        }
        if (c == '(' or c == '[' or c == '{') depth += 1;
        if (c == ')' or c == ']' or c == '}') depth -= 1;
        if (depth <= 0 and (c == ';' or c == ',')) return true;
    }
    return false;
}

fn endsOpen(text: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, text, " \t");
    if (trimmed.len == 0) return false;
    const c = trimmed[trimmed.len - 1];
    return c == '=' or c == '(' or c == ',' or c == '.' or c == '+' or c == '-' or c == '*' or c == '/' or c == '|';
}

fn statementContinues(lines: []const []const u8, i: usize, text: []const u8) bool {
    if (endsOpen(text)) return true;
    var j = i + 1;
    while (j < lines.len) : (j += 1) {
        const next = std.mem.trim(u8, lines[j], " \t\r");
        if (next.len == 0) continue;
        return next[0] == '.' or next[0] == '=' or next[0] == ')' or next[0] == '(' or next[0] == '"' or next[0] == ',';
    }
    return false;
}

fn scanDepth(line: []const u8, start: i32) i32 {
    var depth = start;
    var in_string = false;
    var in_char = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (in_string) {
            if (c == '\\' and i + 1 < line.len) {
                i += 1;
                continue;
            }
            if (c == '"') in_string = false;
            continue;
        }
        if (in_char) {
            if (c == '\\' and i + 1 < line.len) {
                i += 1;
                continue;
            }
            if (c == '\'') in_char = false;
            continue;
        }
        if (c == '"') {
            in_string = true;
            continue;
        }
        if (c == '\'') {
            in_char = true;
            continue;
        }
        if (c == '(' or c == '[' or c == '{') depth += 1;
        if (c == ')' or c == ']' or c == '}') depth -= 1;
    }
    return depth;
}

fn originalLine(content: []const u8, line_no: usize) []const u8 {
    var lines = std.mem.splitScalar(u8, content, '\n');
    var idx: usize = 1;
    while (lines.next()) |line| : (idx += 1) {
        if (idx == line_no) return line;
    }
    return "";
}

/// A configured health-check interval is either a real Zig identifier in code
/// (e.g. `.health_check_interval_ms = 5000`) or the environment-variable name
/// passed as a call argument (e.g. `getEnv("ZENT_POOL_HEALTH_CHECK_INTERVAL_MS")`).
/// Comments are already stripped from `code`; string/char literals are skipped
/// for the identifier check, and a bare string literal is not an argument.
fn healthCheckIntervalConfigured(code: []const u8) bool {
    return codeHasIdentifier(code, "health_check_interval_ms") or
        codeHasEnvVarArg(code, "ZENT_POOL_HEALTH_CHECK_INTERVAL_MS");
}

fn codeHasIdentifier(code: []const u8, ident: []const u8) bool {
    var i: usize = 0;
    while (i < code.len) {
        const c = code[i];
        if (c == '"' or c == '\'') {
            i = skipQuotedLiteral(code, i) orelse return false;
            continue;
        }
        if (std.mem.startsWith(u8, code[i..], ident)) {
            const before_ok = i == 0 or !identChar(code[i - 1]);
            const end = i + ident.len;
            const after_ok = end >= code.len or !identChar(code[end]);
            if (before_ok and after_ok) return true;
        }
        i += 1;
    }
    return false;
}

fn codeHasEnvVarArg(code: []const u8, env_name: []const u8) bool {
    var i: usize = 0;
    while (i < code.len) {
        const c = code[i];
        if (c == '\'') {
            i = skipQuotedLiteral(code, i) orelse return false;
            continue;
        }
        if (c != '"') {
            i += 1;
            continue;
        }
        var j = i + 1;
        while (j < code.len) {
            if (code[j] == '\\') {
                j += 2;
                continue;
            }
            if (code[j] == '"') break;
            j += 1;
        }
        if (j >= code.len) return false;
        if (std.mem.eql(u8, code[i + 1 .. j], env_name) and isDirectCallArg(code, i, j + 1)) return true;
        i = j + 1;
    }
    return false;
}

fn skipQuotedLiteral(code: []const u8, open: usize) ?usize {
    const quote = code[open];
    var i = open + 1;
    while (i < code.len) {
        if (code[i] == '\\') {
            i += 2;
            continue;
        }
        if (code[i] == quote) return i + 1;
        i += 1;
    }
    return null;
}

fn isDirectCallArg(code: []const u8, open_quote: usize, after_quote: usize) bool {
    var p = open_quote;
    var saw_prev = false;
    while (p > 0) {
        p -= 1;
        if (!std.ascii.isWhitespace(code[p])) {
            saw_prev = true;
            break;
        }
    }
    if (!saw_prev or (code[p] != '(' and code[p] != ',')) return false;
    var n = after_quote;
    while (n < code.len and std.ascii.isWhitespace(code[n])) n += 1;
    return n < code.len and (code[n] == ')' or code[n] == ',');
}

fn stripComments(allocator: std.mem.Allocator, src: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, src.len);
    var i: usize = 0;
    var in_string = false;
    var in_char = false;
    var block = false;
    var line_string = false;
    if (std.mem.startsWith(u8, src, "\xEF\xBB\xBF")) {
        out[0] = ' ';
        out[1] = ' ';
        out[2] = ' ';
        i = 3;
    }
    if (i < src.len) {
        const rest = std.mem.trimStart(u8, src[i..], " \t");
        line_string = std.mem.startsWith(u8, rest, "\\\\");
    }
    while (i < src.len) {
        const c = src[i];
        if (c == '\n') {
            out[i] = '\n';
            in_string = false;
            in_char = false;
            line_string = false;
            i += 1;
            if (!block and i < src.len) {
                const rest = std.mem.trimStart(u8, src[i..], " \t");
                line_string = std.mem.startsWith(u8, rest, "\\\\");
            }
            continue;
        }
        if (block) {
            out[i] = ' ';
            if (c == '*' and i + 1 < src.len and src[i + 1] == '/') {
                out[i + 1] = ' ';
                block = false;
                i += 2;
                continue;
            }
            i += 1;
            continue;
        }
        if (line_string) {
            out[i] = ' ';
            i += 1;
            continue;
        }
        if (in_string) {
            out[i] = c;
            if (c == '\\' and i + 1 < src.len and src[i + 1] != '\n') {
                out[i + 1] = src[i + 1];
                i += 2;
                continue;
            }
            if (c == '"') in_string = false;
            i += 1;
            continue;
        }
        if (in_char) {
            out[i] = c;
            if (c == '\\' and i + 1 < src.len and src[i + 1] != '\n') {
                out[i + 1] = src[i + 1];
                i += 2;
                continue;
            }
            if (c == '\'') in_char = false;
            i += 1;
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            while (i < src.len and src[i] != '\n') : (i += 1) out[i] = ' ';
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            out[i] = ' ';
            out[i + 1] = ' ';
            block = true;
            i += 2;
            continue;
        }
        if (c == '"') in_string = true;
        if (c == '\'') in_char = true;
        out[i] = c;
        i += 1;
    }
    return out;
}

fn findLineComment(line: []const u8) ?usize {
    const start = if (std.mem.startsWith(u8, line, "\xEF\xBB\xBF")) @as(usize, 3) else @as(usize, 0);
    const lead = std.mem.trimStart(u8, line[start..], " \t");
    if (std.mem.startsWith(u8, lead, "\\\\")) return null;
    var in_string = false;
    var in_char = false;
    var i: usize = start;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (in_string) {
            if (c == '\\' and i + 1 < line.len) {
                i += 1;
                continue;
            }
            if (c == '"') in_string = false;
            continue;
        }
        if (in_char) {
            if (c == '\\' and i + 1 < line.len) {
                i += 1;
                continue;
            }
            if (c == '\'') in_char = false;
            continue;
        }
        if (c == '"') {
            in_string = true;
            continue;
        }
        if (c == '\'') {
            in_char = true;
            continue;
        }
        if (c == '/' and i + 1 < line.len and line[i + 1] == '/') return i;
    }
    return null;
}

fn hasIgnoreToken(rest: []const u8, token: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, rest, ", \t\r");
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, token)) return true;
    }
    return false;
}

fn ignored(line: []const u8, rule: []const u8) bool {
    const comment_start = findLineComment(line) orelse return false;
    const comment = line[comment_start..];
    if (std.mem.indexOf(u8, comment, "harden: ignore ")) |at| {
        if (hasIgnoreToken(comment[at + "harden: ignore ".len ..], rule)) return true;
    }
    // Exact `audit: ignore` marker (also shared with `zmodu audit`).
    if (std.mem.indexOf(u8, comment, "audit: ignore")) |at| {
        const rest_raw = comment[at + "audit: ignore".len ..];
        // Reject `audit: ignored` or other non-delimiter continuations.
        if (rest_raw.len > 0 and rest_raw[0] != ' ' and rest_raw[0] != '\t' and rest_raw[0] != ',' and rest_raw[0] != '\r') return false;
        const rest = std.mem.trim(u8, rest_raw, " \t\r");
        // Bare `// audit: ignore` follows audit.zig lineHasIgnore convention.
        if (rest.len == 0) return true;
        if (hasIgnoreToken(rest, rule)) return true;
        if (isTenantIdentityRule(rule) and hasIgnoreToken(rest, "b22")) return true;
        if (std.mem.eql(u8, rule, "weak-entropy") and hasIgnoreToken(rest, "b24")) return true;
    }
    return false;
}

fn isTenantIdentityRule(rule: []const u8) bool {
    return std.mem.eql(u8, rule, "tenant-from-query") or std.mem.eql(u8, rule, "tenant-from-body");
}

fn lineIgnored(content: []const u8, line_no: usize, rule: []const u8) bool {
    var lines = std.mem.splitScalar(u8, content, '\n');
    var idx: usize = 1;
    while (lines.next()) |line| : (idx += 1) {
        if (idx == line_no) return ignored(line, rule);
    }
    return false;
}

fn writeSanitizedText(w: anytype, s: []const u8) !void {
    const hex_digits = "0123456789abcdef";
    for (s) |c| {
        if (c < 0x20 or c == 0x7f) {
            const esc = [4]u8{ '\\', 'x', hex_digits[c >> 4], hex_digits[c & 0x0f] };
            try w.writeAll(&esc);
        } else {
            try w.writeByte(c);
        }
    }
}

fn renderText(io: Io, report: Report) !void {
    var buf: [4096]u8 = undefined;
    var file = Io.File.stdout();
    var writer = file.writer(io, &buf);
    const w = &writer.interface;
    try w.print("harden: http={s} blocking={d} findings={d}\n", .{
        if (report.http) "yes" else "no",
        report.blockingCount(),
        report.findings.len,
    });
    for (report.notes) |n| {
        try w.writeAll("  ");
        try writeSanitizedText(w, n);
        try w.writeByte('\n');
    }
    for (report.findings) |f| {
        const sev = if (f.blocking) "error" else "warn";
        try w.print("  [{s}] {s} ", .{ sev, f.rule });
        try writeSanitizedText(w, f.file);
        try w.print(":{d} ", .{f.line});
        try writeSanitizedText(w, f.message);
        try w.writeByte('\n');
    }
    try w.flush();
}

/// Run the harden scan and return the JSON report as an owned slice (used by `zmodu mcp`).
pub fn hardenJsonFor(io: Io, allocator: std.mem.Allocator, project_dir: []const u8) ![]u8 {
    var report = try scan(io, allocator, project_dir);
    defer report.deinit(allocator);

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try writeJson(report, &out.writer);
    return out.toOwnedSlice();
}

fn renderJson(io: Io, report: Report) !void {
    var buf: [8192]u8 = undefined;
    var file = Io.File.stdout();
    var writer = file.writer(io, &buf);
    const w = &writer.interface;
    try writeJson(report, w);
    try w.flush();
}

fn writeJsonStr(w: anytype, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => if (c < 0x20) {
                try w.print("\\u{x:0>4}", .{c});
            } else {
                try w.writeByte(c);
            },
        }
    }
    try w.writeByte('"');
}

fn writeJson(report: Report, w: anytype) !void {
    try w.print("{{\"pass\":{s},\"http\":{s},\"blocking\":{d},\"findings\":[", .{
        if (report.blockingCount() == 0) "true" else "false",
        if (report.http) "true" else "false",
        report.blockingCount(),
    });
    for (report.findings, 0..) |f, i| {
        if (i != 0) try w.writeAll(",");
        try w.writeAll("{\"rule\":");
        try writeJsonStr(w, f.rule);
        try w.print(",\"blocking\":{s},\"file\":", .{if (f.blocking) "true" else "false"});
        try writeJsonStr(w, f.file);
        try w.print(",\"line\":{d},\"message\":", .{f.line});
        try writeJsonStr(w, f.message);
        try w.writeAll("}");
    }
    try w.writeAll("],\"notes\":[");
    for (report.notes, 0..) |n, i| {
        if (i != 0) try w.writeAll(",");
        try writeJsonStr(w, n);
    }
    try w.writeAll("]}\n");
}

fn writeOut(io: Io, text: []const u8) !void {
    var buf: [2048]u8 = undefined;
    var file = Io.File.stdout();
    var writer = file.writer(io, &buf);
    try writer.interface.writeAll(text);
    try writer.interface.flush();
}

fn writeProject(io: Io, dir: std.Io.Dir, files: []const struct { path: []const u8, data: []const u8 }) !void {
    for (files) |f| {
        if (std.fs.path.dirname(f.path)) |parent| {
            try dir.createDirPath(io, parent);
        }
        try dir.writeFile(io, .{ .sub_path = f.path, .data = f.data });
    }
}

fn scanTmp(io: Io, allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) !Report {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buf);
    return scan(io, allocator, path_buf[0..path_len]);
}

test "harden flags a protected route with no catalog auth install" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data = "pub fn main() void {}\n" },
        .{ .path = "src/modules/order/api.zig", .data =
        \\pub const routes = [_]u8{};
        \\// route
        \\const meta = .{ .auth = .jwt };
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("auth-missing"));
    try std.testing.expect(report.blockingCount() >= 1);
}

test "harden accepts catalog auth installed outside main" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data = "pub fn main() void {}\n" },
        .{ .path = "src/modules/order/api.zig", .data = "const meta = .{ .permission = \"order:read\" };\n" },
        .{ .path = "src/middleware/root.zig", .data = "pub fn jwtAuthMiddleware() void { _ = jwtAuthFromCatalogWithPermissions; }\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("auth-missing"));
}

test "harden flags multipart parse without UploadGuard" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/file/api.zig", .data = "const form = try http.extractMultipart(ctx, mp);\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("upload-unguarded"));
}

test "harden accepts multipart parse paired with UploadGuard" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/file/api.zig", .data =
        \\const form = try http.extractMultipart(ctx, mp);
        \\try http.UploadGuard.checkForm(&form, .{});
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("upload-unguarded"));
}

test "harden flags productionProfile registered after routes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data =
        \\pub fn main() !void {
        \\    try router.mountAll(.{});
        \\    try http.productionProfile(&server, .{}, &profile);
        \\}
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("profile-after-route"));
}

test "harden accepts productionProfile before routes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data =
        \\pub fn main() !void {
        \\    var server = http.Server.init(io, allocator, 8080);
        \\    try http.productionProfile(&server, .{ .max_connections = 16 }, &profile);
        \\    try router.mountAll(.{});
        \\}
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("profile-after-route"));
    try std.testing.expect(!report.hasRule("production-profile"));
}

test "harden flags a disabled header timeout" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data = "server.header_timeout_ms = 0;\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("timeout-disabled"));
}

test "harden flags weak entropy and ignores randomSecure" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data =
        \\pub fn main() void {
        \\    std.Io.random(io, &buf);
        \\    std.Io.randomSecure(io, &buf);
        \\}
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    var weak: usize = 0;
    for (report.findings) |f| {
        if (std.mem.eql(u8, f.rule, "weak-entropy")) weak += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), weak);
}

test "harden flags tenant id read from the query string" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/product/api.zig", .data = "const s = ctx.queryParam(\"tenant_id\") orelse return;\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("tenant-from-query"));
}

test "leftover batch37: harden flags org_id read from the query string" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/orders/api.zig", .data = "const s = ctx.queryParam(\"org_id\") orelse return;\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("tenant-from-query"));
}

test "leftover batch38: harden allows body user_id when the handler stamps the caller" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/notes/api.zig", .data =
        \\const NotesWrite = struct { id: ?i64 = null, user_id: i64, title: []const u8 };
        \\fn create(ctx: *http.Context) !void {
        \\    const caller_id = (try requireCaller(ctx)) orelse return;
        \\    const admin = http.permissionMatchesWith(ctx, "system:admin", .{ .mode = .rbac });
        \\    var entity = ctx.bindJson(NotesWrite) catch return;
        \\    if (!admin) entity.user_id = caller_id;
        \\    _ = entity;
        \\}
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("tenant-from-body"));
}

test "leftover batch38: harden flags nested write DTO user_id when the handler does not stamp the caller" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/notes/api.zig", .data =
        \\pub const NotesApi = struct {
        \\    const NotesWrite = struct { id: ?i64 = null, user_id: i64, title: []const u8 };
        \\    fn create(ctx: *http.Context) !void {
        \\        const incoming = ctx.bindJson(NotesWrite) catch return;
        \\        _ = incoming;
        \\    }
        \\};
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("tenant-from-body"));
}

test "leftover batch38: harden still flags tenant model bind even when the handler stamps the caller" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/notes/model.zig", .data =
        \\pub const Notes = struct { id: ?i64 = null, tenant_id: i64 = 0, user_id: i64, title: []const u8 };
        \\
        },
        .{ .path = "src/modules/notes/api.zig", .data =
        \\const caller_id = (try requireCaller(ctx)) orelse return;
        \\var entity = ctx.bindJson(model.Notes) catch return;
        \\entity.user_id = caller_id;
        \\_ = entity;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("tenant-from-body"));
}

test "harden treats a missing production profile as advisory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data =
        \\pub const panic = zmodu.panicHook;
        \\pub fn main() !void {
        \\    const allocator = std.heap.smp_allocator;
        \\    var server = zmodu.http.Server.init(io, allocator, 8080);
        \\    _ = server;
        \\}
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.http);
    try std.testing.expect(report.hasRule("production-profile"));
    try std.testing.expectEqual(@as(usize, 0), report.blockingCount());
}

test "harden honors an audit tenant exemption on the same line" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/product/api.zig", .data = "const s = ctx.queryParam(\"tenant_id\") orelse return; // audit: ignore b22 public demo\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("tenant-from-query"));
}

test "harden does not treat comments as auth, profile, or upload guard" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data =
        \\pub fn main() void {
        \\    var server = http.Server.init(io, a, 1);
        \\    // productionProfile Preflight smp_allocator max_connections panicHook
        \\}
        \\
        },
        .{ .path = "src/modules/x/api.zig", .data =
        \\const meta = .{ .auth = .jwt };
        \\const form = try http.extractMultipart(ctx, mp);
        \\// UploadGuard
        \\
        },
        .{ .path = "src/middleware.zig", .data =
        \\// jwtAuthFromCatalog
        \\/* authFromCatalog */
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("auth-missing"));
    try std.testing.expect(report.hasRule("upload-unguarded"));
    try std.testing.expect(report.hasRule("production-profile"));
}

test "harden sees query tenant, entropy, timeout, and server init across spaces and lines" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data =
        \\pub fn main() void {
        \\    var server = http.Server
        \\        .init(io, a, 1);
        \\    std.Io.random (io, &buf);
        \\    server.header_timeout_ms
        \\        = 0;
        \\}
        \\
        },
        .{ .path = "src/modules/x/api.zig", .data =
        \\const a = ctx.queryParam(
        \\    "tenant_id",
        \\);
        \\const b = ctx.queryParam ("user_id") orelse return;
        \\const c = ctx.requestParam("tenant_id") orelse return;
        \\const d = ctx.nestedParam("tenant_id") orelse return;
        \\const meta = .{ .auth =.jwt };
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.http);
    try std.testing.expect(report.hasRule("weak-entropy"));
    try std.testing.expect(report.hasRule("timeout-disabled"));
    try std.testing.expect(report.hasRule("auth-missing"));
    var tenant_hits: usize = 0;
    for (report.findings) |f| {
        if (std.mem.eql(u8, f.rule, "tenant-from-query")) tenant_hits += 1;
    }
    try std.testing.expect(tenant_hits >= 4);
}

test "harden accepts extractMultipartGuarded and flags a seeded PRNG" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/x/api.zig", .data = "const form = try http.extractMultipartGuarded(ctx, cfg);\n" },
        .{ .path = "src/main.zig", .data = "var prng = std.Random.DefaultPrng.init(seed);\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("upload-unguarded"));
    try std.testing.expect(report.hasRule("weak-entropy"));
}

test "harden does not attribute a later tenant query to the previous call" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/dev_auth.zig", .data =
        \\const sub = ctx.queryStr("sub", "1");
        \\const tenant = ctx.queryStr("tenant_id", "1");
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    var hits: usize = 0;
    for (report.findings) |f| {
        if (std.mem.eql(u8, f.rule, "tenant-from-query")) {
            hits += 1;
            try std.testing.expectEqual(@as(usize, 2), f.line);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), hits);
}

test "harden does not flag randomSecure because a later line uses weak entropy" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data =
        \\try std.Io.randomSecure(io, &seed);
        \\std.Io.random(io, &buf);
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    var hits: usize = 0;
    for (report.findings) |f| {
        if (std.mem.eql(u8, f.rule, "weak-entropy")) {
            hits += 1;
            try std.testing.expectEqual(@as(usize, 2), f.line);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), hits);
}

test "harden does not treat a PRNG type name as a seed of a later init" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data =
        \\const Prng = std.Random.DefaultPrng;
        \\var lock = std.Io.Mutex.init;
        \\_ = Prng;
        \\_ = lock;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("weak-entropy"));
}

test "harden flags a PRNG seed split across lines" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data =
        \\var prng = std.Random.DefaultPrng
        \\    .init(seed);
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("weak-entropy"));
}

test "harden flags tenant_source query split across lines" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data =
        \\const cfg = .{
        \\    .tenant_source =
        \\        .query,
        \\};
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("tenant-from-query"));
}

test "harden flags a PRNG seeded through an alias declared earlier" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data =
        \\const Rng = std.Random.Xoshiro256;
        \\var p = Rng.init(seed);
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("weak-entropy"));
    for (report.findings) |f| {
        if (std.mem.eql(u8, f.rule, "weak-entropy")) try std.testing.expectEqual(@as(usize, 2), f.line);
    }
}

test "harden does not treat a PRNG alias as a seed of an unrelated init" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data =
        \\const Rng = std.Random.Xoshiro256;
        \\var lock = std.Io.Mutex.init;
        \\_ = Rng;
        \\_ = lock;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("weak-entropy"));
}

test "harden flags a timeout cleared through @as" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data = "server.header_timeout_ms = @as(u32, 0);\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("timeout-disabled"));
}

test "harden does not flag a non-zero timeout because a later line assigns 0" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data =
        \\server.header_timeout_ms = limit;
        \\retries = 0;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("timeout-disabled"));
}

test "harden flags x402 allow-all verification" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data = "const cfg = .{ .verifier = x402.verifyPaymentAllowAll };\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("x402-allow-all"));
}

test "harden treats an omitted route auth as jwt unless default_auth is public" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data = "pub fn main() void {}\n" },
        .{ .path = "src/modules/order/api.zig", .data =
        \\pub const routes = [_]http.RouteSpec(State){
        \\    .{ .method = .GET, .path = "list", .handler = list },
        \\};
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("auth-missing"));
}

test "harden accepts omitted route auth when the router default is public" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data = "router.default_auth = .public;\n" },
        .{ .path = "src/modules/order/api.zig", .data =
        \\pub const routes = [_]http.RouteSpec(State){
        \\    .{ .method = .GET, .path = "list", .handler = list },
        \\};
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("auth-missing"));
}

test "harden does not flag a route table that is explicitly public" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data = "pub fn main() void {}\n" },
        .{ .path = "src/modules/order/api.zig", .data =
        \\pub const routes = [_]http.RouteSpec(State){
        \\    .{ .method = .GET, .path = "list", .handler = list, .meta = .{ .auth = .public } },
        \\};
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("auth-missing"));
}

test "harden flags tenant id read through form and query helpers" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/api.zig", .data =
        \\const a = ctx.formValue("tenant_id");
        \\const b = ctx.queryValues("user_id");
        \\const c = ctx.queryArray(alloc, "tenantId");
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    var hits: usize = 0;
    for (report.findings) |f| {
        if (std.mem.eql(u8, f.rule, "tenant-from-query")) hits += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), hits);
}

test "harden flags extractQuery of a struct that carries tenant_id" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/catalog/model.zig", .data = "pub const SearchQ = struct { tenant_id: i64, q: []const u8 };\n" },
        .{ .path = "src/modules/catalog/api.zig", .data =
        \\const q = http.extractQuery(ctx, model.SearchQ) catch return;
        \\_ = q;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("tenant-from-query"));
}

test "harden does not flag extractQuery of a struct without an identity field" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/catalog/api.zig", .data =
        \\const SearchQ = struct { q: []const u8, page: u32 = 0 };
        \\const q = http.extractQuery(ctx, SearchQ) catch return;
        \\_ = q;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("tenant-from-query"));
}

test "harden flags productionProfile after a runtime scope route" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data =
        \\pub fn main() !void {
        \\    var server = http.Server.init(io, a, 1);
        \\    try router.scope("/api").get("x", handler, null);
        \\    try http.productionProfile(&server, .{}, &profile);
        \\}
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("profile-after-route"));
}

test "harden flags productionProfile after mount" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data =
        \\pub fn main() !void {
        \\    var server = http.Server.init(io, a, 1);
        \\    try api_v1.mount(OrderApi, &api);
        \\    try http.productionProfile(&server, .{}, &profile);
        \\}
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("profile-after-route"));
}

test "harden flags tenant id bound from a JSON body" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/catalog/api.zig", .data =
        \\const BulkProduct = struct { id: i64, tenant_id: i64 };
        \\const items = ctx.bindJson([]BulkProduct) catch return;
        \\const body = http.extractJsonValidated(ctx, BulkProduct, .{}) catch return;
        \\_ = items;
        \\_ = body;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    var hits: usize = 0;
    for (report.findings) |f| {
        if (std.mem.eql(u8, f.rule, "tenant-from-body")) hits += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), hits);
}

test "harden does not flag a JSON body without an identity field" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/catalog/api.zig", .data =
        \\const CreateQ = struct { name: []const u8 };
        \\const body = ctx.bindJson(CreateQ) catch return;
        \\_ = body;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("tenant-from-body"));
}

test "harden flags Multipart.parse without UploadGuard" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/file/api.zig", .data = "var form = try Multipart.parse(allocator, body, ctype, .{});\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("upload-unguarded"));
}

test "harden flags a disabled request timeout" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data = "server.request_timeout_ms = 0;\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("timeout-disabled"));
}

test "harden flags a query identity key held in a constant" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/api.zig", .data =
        \\const tenant_key = "tenant_id";
        \\const s = ctx.queryStr(tenant_key, "");
        \\_ = s;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("tenant-from-query"));
    for (report.findings) |f| {
        if (std.mem.eql(u8, f.rule, "tenant-from-query")) try std.testing.expectEqual(@as(usize, 2), f.line);
    }
}

test "harden does not flag a constant whose value is not an identity key" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/api.zig", .data =
        \\const key = "name";
        \\const s = ctx.queryStr(key, "");
        \\_ = s;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("tenant-from-query"));
}

test "harden flags bindQuery and bindForm of an identity struct" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/api.zig", .data =
        \\const Q = struct { tenant_id: i64 };
        \\const F = struct { user_id: i64 };
        \\const q = ctx.bindQuery(Q) catch return;
        \\const f = ctx.bindForm(F) catch return;
        \\_ = q;
        \\_ = f;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    var hits: usize = 0;
    for (report.findings) |f| {
        if (std.mem.eql(u8, f.rule, "tenant-from-query")) hits += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), hits);
}

test "harden flags query.get of tenant_id" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/api.zig", .data = "const t = ctx.query.get(\"tenant_id\");\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("tenant-from-query"));
}

test "harden flags parseFromSlice of an identity body" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/api.zig", .data =
        \\const Body = struct { tenant_id: i64 };
        \\const parsed = try std.json.parseFromSlice(Body, alloc, ctx.body orelse "", .{});
        \\_ = parsed;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("tenant-from-body"));
}

test "harden does not flag parseFromSlice of a response body" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data =
        \\const Body = struct { tenant_id: i64 };
        \\const parsed = try std.json.parseFromSlice(Body, alloc, response_body, .{});
        \\_ = parsed;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("tenant-from-body"));
}

test "harden flags a nested query path that ends in tenant_id" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/api.zig", .data =
        \\const a = ctx.nestedParam("user.tenant_id");
        \\const b = ctx.paramPath("filter[user_id]");
        \\_ = a;
        \\_ = b;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    var hits: usize = 0;
    for (report.findings) |f| {
        if (std.mem.eql(u8, f.rule, "tenant-from-query")) hits += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), hits);
}

test "harden flags tenant id taken from a parsed JSON object" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/api.zig", .data =
        \\const v = try std.json.parseFromSlice(std.json.Value, alloc, ctx.body orelse "", .{});
        \\const t = v.value.object.get("tenant_id");
        \\_ = t;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("tenant-from-body"));
}

test "harden does not flag object.get of tenant_id when the file never reads ctx.body" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/api.zig", .data = "const t = row.object.get(\"tenant_id\");\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("tenant-from-body"));
}

test "harden flags extractPath of a struct that carries tenant_id" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/model.zig", .data = "pub const PathQ = struct { tenant_id: i64 };\n" },
        .{ .path = "src/modules/order/api.zig", .data =
        \\const q = http.extractPath(ctx, model.PathQ) catch return;
        \\_ = q;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("tenant-from-path"));
}

test "harden flags a path tenant id that is never checked against the token" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/api.zig", .data = "const t = ctx.paramInt(i64, \"tenant_id\") catch return;\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("tenant-from-path"));
}

test "harden accepts a path tenant id checked against requireTenantId" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/api.zig", .data =
        \\const tenant_id = middleware.requireTenantId(ctx) catch return;
        \\const path_tenant = ctx.paramInt(i64, "tenant_id") catch return;
        \\if (path_tenant != tenant_id) return;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("tenant-from-path"));
}

test "harden flags extractQuery of a wrapped identity struct" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/catalog/model.zig", .data = "pub const SearchQ = struct { tenant_id: i64 };\npub const PlainQ = struct { q: []const u8 };\n" },
        .{ .path = "src/modules/catalog/api.zig", .data =
        \\const a = http.extractQuery(ctx, []model.SearchQ) catch return;
        \\const b = http.extractQuery(ctx, ?model.SearchQ) catch return;
        \\const c = http.extractQuery(ctx, []model.PlainQ) catch return;
        \\_ = a;
        \\_ = b;
        \\_ = c;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    var hits: usize = 0;
    for (report.findings) |f| {
        if (std.mem.eql(u8, f.rule, "tenant-from-query")) hits += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), hits);
}

test "harden flags a pointer or alias of an identity body type" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/model.zig", .data = "pub const BodyQ = struct { tenant_id: i64 };\n" },
        .{ .path = "src/modules/order/api.zig", .data =
        \\const B = model.BodyQ;
        \\const a = ctx.bindJson(*model.BodyQ) catch return;
        \\const b = http.extractJson(ctx, *model.BodyQ) catch return;
        \\const c = try std.json.parseFromSlice(B, alloc, ctx.body orelse "", .{});
        \\_ = a;
        \\_ = b;
        \\_ = c;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    var hits: usize = 0;
    for (report.findings) |f| {
        if (std.mem.eql(u8, f.rule, "tenant-from-body")) hits += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), hits);
}

test "harden flags extractQuery of an anonymous identity struct" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/api.zig", .data = "const q = http.extractQuery(ctx, struct { tenant_id: i64 }) catch return;\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("tenant-from-query"));
}

test "harden flags a nested identity key held in a constant" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/api.zig", .data =
        \\const key = "user.tenant_id";
        \\const t = ctx.nestedParam(key);
        \\_ = t;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("tenant-from-query"));
}

test "harden flags an identity body parsed from a local copy of ctx.body" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/model.zig", .data = "pub const BodyQ = struct { tenant_id: i64 };\npub const Plain = struct { name: []const u8 };\n" },
        .{ .path = "src/modules/order/api.zig", .data =
        \\const body = ctx.body orelse "";
        \\const parsed = try std.json.parseFromSlice(model.BodyQ, alloc, body, .{});
        \\const plain = try std.json.parseFromSlice(model.Plain, alloc, body, .{});
        \\_ = parsed;
        \\_ = plain;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    var hits: usize = 0;
    for (report.findings) |f| {
        if (std.mem.eql(u8, f.rule, "tenant-from-body")) hits += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), hits);
}

test "harden flags tenant id read through an optional form map" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/api.zig", .data = "const t = ctx.form.?.get(\"tenant_id\");\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("tenant-from-query"));
}

test "harden flags tenant id read from the path parameter map" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/api.zig", .data = "const t = ctx.params.get(\"tenant_id\");\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("tenant-from-path"));
}

test "harden flags extractQuery when the identity field has a space before the colon" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/catalog/model.zig", .data = "pub const SearchQ = struct { tenant_id : i64 };\n" },
        .{ .path = "src/modules/catalog/api.zig", .data = "const q = http.extractQuery(ctx, model.SearchQ) catch return;\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("tenant-from-query"));
}

test "harden flags query and form contains of an identity key" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/api.zig", .data =
        \\const a = ctx.query.contains("tenant_id");
        \\const b = ctx.form.?.contains("user_id");
        \\_ = a;
        \\_ = b;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    var hits: usize = 0;
    for (report.findings) |f| {
        if (std.mem.eql(u8, f.rule, "tenant-from-query")) hits += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), hits);
}

test "harden flags an identity key read through a query or form alias" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/api.zig", .data =
        \\const q = ctx.query;
        \\const f = ctx.form.?;
        \\const a = q.get("tenant_id");
        \\const b = f.get("user_id");
        \\_ = a;
        \\_ = b;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    var hits: usize = 0;
    for (report.findings) |f| {
        if (std.mem.eql(u8, f.rule, "tenant-from-query")) hits += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), hits);
}

test "harden does not flag a query alias that reads a non-identity key" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/api.zig", .data =
        \\const q = ctx.query;
        \\const page = q.get("page");
        \\_ = page;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("tenant-from-query"));
}

test "harden flags tenant id read through a params alias" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/api.zig", .data =
        \\const p = ctx.params;
        \\const t = p.get("tenant_id");
        \\_ = t;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("tenant-from-path"));
}

test "harden flags extractQueryToken of tenant_id" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/api.zig", .data = "const t = extractQueryToken(ctx, \"tenant_id\");\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("tenant-from-query"));
}

test "harden does not flag extractQueryToken of a token key" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/api.zig", .data = "const t = extractQueryToken(ctx, \"token\");\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("tenant-from-query"));
}

test "harden flags tenantResolver that can take the tenant from the query string" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data = "pub fn main() void { _ = http.tenantResolver(.{}); }\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("tenant-from-query"));
}

test "harden accepts tenantResolver with an empty query key list" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data = "pub fn main() void { _ = http.tenantResolver(.{ .query_keys = &.{} }); }\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("tenant-from-query"));
}

test "harden skips HTTP wiring rules when the project starts no server" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data = "pub const panic = zmodu.panicHook;\npub fn main() void {}\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.http);
    try std.testing.expect(!report.hasRule("production-profile"));
    var saw_na = false;
    for (report.notes) |n| {
        if (std.mem.indexOf(u8, n, "n/a") != null) saw_na = true;
    }
    try std.testing.expect(saw_na);
}

test "harden advisory hot-path rules flag log, liveness and cache footguns" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data =
        \\pub fn main() void {
        \\    const cfg = ProductionConfig{ .http = .{ .access_log = true }, .liveness_bypass_middleware = false };
        \\    const name = std.process.getEnvVarOwned("ZENT_POOL_HEALTH_CHECK_ON_BORROW");
        \\    std.log.info("{s}", .{ctx.raw_path});
        \\}
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("access-log-enabled"));
    try std.testing.expect(report.hasRule("liveness-middleware"));
    try std.testing.expect(report.hasRule("hot-path-log"));
    try std.testing.expect(report.hasRule("borrow-health-check"));
    try std.testing.expectEqual(@as(usize, 0), report.blockingCount());
}

test "harden borrow-health-check accepts a configured health check interval" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data =
        \\pub fn main() void {
        \\    _ = "ZENT_POOL_HEALTH_CHECK_ON_BORROW=true";
        \\    const cfg = .{ .health_check_interval_ms = 5000 };
        \\    _ = cfg;
        \\}
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("borrow-health-check"));
}

test "harden borrow-health-check accepts the interval env var when it is read as a call argument" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data =
        \\pub fn main() void {
        \\    _ = "ZENT_POOL_HEALTH_CHECK_ON_BORROW=true";
        \\    const value = getEnvVarOwned(allocator, "ZENT_POOL_HEALTH_CHECK_INTERVAL_MS");
        \\    _ = value;
        \\}
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("borrow-health-check"));
}

test "harden borrow-health-check ignores interval text in strings and comments" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data =
        \\pub fn main() void {
        \\    _ = "ZENT_POOL_HEALTH_CHECK_ON_BORROW=true";
        \\    _ = "ZENT_POOL_HEALTH_CHECK_INTERVAL_MS=5000";
        \\    // .health_check_interval_ms = 5000;
        \\}
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("borrow-health-check"));
}

test "harden writeJson escapes quotes and backslashes into valid JSON" {
    const allocator = std.testing.allocator;
    var findings = [_]Finding{
        .{
            .rule = "weak-entropy",
            .blocking = true,
            .file = "src\\auth\\\"login\".zig",
            .line = 12,
            .message = "use \"std.Io.randomSecure\"\ninstead",
        },
    };
    var notes = [_][]const u8{"note with \"quotes\" and \\slash"};
    const report = Report{
        .http = true,
        .findings = &findings,
        .notes = &notes,
    };

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try writeJson(report, &out.writer);
    const json = try out.toOwnedSlice();
    defer allocator.free(json);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(false, parsed.value.object.get("pass").?.bool);
    const got_file = parsed.value.object.get("findings").?.array.items[0].object.get("file").?.string;
    try std.testing.expectEqualStrings("src\\auth\\\"login\".zig", got_file);
}

test "harden stripComments handles escaped backslashes, multiline strings, and UTF-8 BOM" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data = "\xEF\xBB\xBF" ++
            "pub fn main() void {\n" ++
            "    const sep = \"\\\\\"; // jwtAuthFromCatalog\n" ++
            "    const doc =\n" ++
            "        \\\\jwtAuthFromCatalog\n" ++
            "        \\\\UploadGuard\n" ++
            "    ;\n" ++
            "    _ = sep;\n" ++
            "    _ = doc;\n" ++
            "}\n" },
        .{ .path = "src/modules/x/api.zig", .data = "const meta = .{ .auth = .jwt };\nconst form = try http.extractMultipart(ctx, mp);\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("auth-missing"));
    try std.testing.expect(report.hasRule("upload-unguarded"));
}

test "harden matchingBrace handles char literal quotes inside identity structs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/model.zig", .data = "pub const Q = struct { q: u8 = '\"', tenant_id: i64 };\n" },
        .{ .path = "src/modules/order/api.zig", .data = "const q = http.extractQuery(ctx, model.Q) catch return;\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("tenant-from-query"));
}

test "harden flags multi-line non-default PRNG seeds and ignores long-line randomSecure" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const padding = comptime blk: {
        var p: [2100]u8 = undefined;
        @memset(&p, ' ');
        break :blk p;
    };
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data = "pub fn main() !void {\n" ++
            "    var p = std.Random.Pcg\n" ++
            "        .init(seed);\n" ++
            "    _ = p;\n" ++
            "    " ++ padding ++ "try std.Io.randomSecure(io, &buf);\n" ++
            "}\n" },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    var hits: usize = 0;
    for (report.findings) |f| {
        if (std.mem.eql(u8, f.rule, "weak-entropy")) {
            hits += 1;
            try std.testing.expectEqual(@as(usize, 2), f.line);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), hits);
}

test "harden timeout-disabled ignores non-zero hex literals and flags second assignment" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/main.zig", .data =
        \\server.header_timeout_ms = 0x1000;
        \\server.body_timeout_ms = 0b10000;
        \\if (cfg.request_timeout_ms != 0) server.request_timeout_ms = 0;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    var hits: usize = 0;
    for (report.findings) |f| {
        if (std.mem.eql(u8, f.rule, "timeout-disabled")) {
            hits += 1;
            try std.testing.expectEqual(@as(usize, 3), f.line);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), hits);
}

test "harden ignored requires a real comment and exact rule tokens" {
    try std.testing.expect(!ignored("const s = \"// harden: ignore weak-entropy\"; std.Io.random(io, &b);", "weak-entropy"));
    try std.testing.expect(!ignored("const s = ctx.queryParam(\"tenant_id\"); // audit: ignore b220", "tenant-from-query"));
    try std.testing.expect(ignored("const s = ctx.queryParam(\"tenant_id\"); // audit: ignore b10,b22\r", "tenant-from-query"));
    try std.testing.expect(ignored("std.Io.random(io, &b); // harden: ignore weak-entropy\r", "weak-entropy"));
}

test "harden rememberTypeAliases survives injected OOM without leaking" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(allocator: std.mem.Allocator) !void {
            var aliases: std.ArrayList(TypeAlias) = .empty;
            defer freeAliases(allocator, &aliases);
            try rememberTypeAliases(allocator, "const A = model.B;\npub const C = A;\n", &aliases);
            try std.testing.expectEqual(@as(usize, 2), aliases.items.len);
        }
    }.check, .{});
}

test "harden scopes caller stamping exemption to the same handler" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/notes/api.zig", .data =
        \\const NotesWrite = struct { id: ?i64 = null, user_id: i64, title: []const u8 };
        \\fn good(ctx: *http.Context) !void {
        \\    const caller_id = (try requireCaller(ctx)) orelse return;
        \\    var entity = ctx.bindJson(NotesWrite) catch return;
        \\    entity.user_id = caller_id;
        \\    _ = entity;
        \\}
        \\fn bad(ctx: *http.Context) !void {
        \\    var entity = ctx.bindJson(NotesWrite) catch return;
        \\    _ = entity;
        \\}
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(report.hasRule("tenant-from-body"));
}

test "#53 harden superadmin guard downgrades tenant-from-query and body to advisory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/im/api.zig", .data =
        \\pub fn adminOnline(ctx: *Ctx) !void {
        \\    try requireSuperAdmin(ctx);
        \\    const tid = ctx.queryParam("tenant_id") orelse return;
        \\    _ = tid;
        \\}
        \\pub fn adminBind(ctx: *Ctx) !void {
        \\    if (!isSuperAdmin(ctx)) return error.Forbidden;
        \\    const body = http.extractJson(ctx, Body) catch return;
        \\    _ = body;
        \\}
        \\const Body = struct { tenant_id: i64 };
        \\pub fn normalQuery(ctx: *Ctx) !void {
        \\    const tid = ctx.queryParam("tenant_id") orelse return;
        \\    _ = tid;
        \\}
        \\pub fn commentOnlyGuard(ctx: *Ctx) !void {
        \\    // requireSuperAdmin(ctx) in a comment is not a guard
        \\    const tid = ctx.queryParam("tenant_id") orelse return;
        \\    _ = tid;
        \\}
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);

    var advisory_guarded: usize = 0;
    var blocking_plain: usize = 0;
    for (report.findings) |f| {
        if (!std.mem.eql(u8, f.rule, "tenant-from-query") and !std.mem.eql(u8, f.rule, "tenant-from-body")) continue;
        if (f.line == 3 or f.line == 8) {
            try std.testing.expect(!f.blocking);
            try std.testing.expect(std.mem.indexOf(u8, f.message, "superadmin-guarded (advisory)") != null);
            advisory_guarded += 1;
        } else if (f.line == 13 or f.line == 18) {
            try std.testing.expect(f.blocking);
            blocking_plain += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), advisory_guarded);
    try std.testing.expectEqual(@as(usize, 2), blocking_plain);
    try std.testing.expectEqual(@as(usize, 2), report.blockingCount());
}

test "#53 harden audit b22 and bare audit ignore markers exempt tenant body and query" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeProject(io, tmp.dir, &.{
        .{ .path = "src/modules/order/api.zig", .data =
        \\const Body = struct { tenant_id: i64 };
        \\const a = ctx.queryParam("tenant_id"); // audit: ignore b22
        \\const b = http.extractJson(ctx, Body) catch return; // audit: ignore tenant-from-body
        \\const c = ctx.queryParam("tenant_id"); // audit: ignore
        \\const d = http.extractJson(ctx, Body) catch return; // harden: ignore tenant-from-body
        \\_ = a;
        \\_ = b;
        \\_ = c;
        \\_ = d;
        \\
        },
    });
    var report = try scanTmp(io, allocator, &tmp);
    defer report.deinit(allocator);
    try std.testing.expect(!report.hasRule("tenant-from-query"));
    try std.testing.expect(!report.hasRule("tenant-from-body"));
    try std.testing.expectEqual(@as(usize, 0), report.blockingCount());
}

test "#53 harden rules.json severity warn and enabled false control blocking and findings" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try writeProject(io, tmp.dir, &.{
            .{ .path = ".zmodu/rules.json", .data = "{\"max_deps\": 5, \"rules\": {\"tenant-from-query\": {\"severity\": \"warn\"}, \"tenant-from-body\": {\"severity\": \"warning\"}}}" },
            .{ .path = "src/api.zig", .data =
            \\const Body = struct { tenant_id: i64 };
            \\const q = ctx.queryParam("tenant_id");
            \\const b = http.extractJson(ctx, Body) catch return;
            \\_ = q;
            \\_ = b;
            \\
            },
        });
        var report = try scanTmp(io, allocator, &tmp);
        defer report.deinit(allocator);
        try std.testing.expect(report.hasRule("tenant-from-query"));
        try std.testing.expect(report.hasRule("tenant-from-body"));
        try std.testing.expectEqual(@as(usize, 0), report.blockingCount());
        for (report.findings) |f| {
            if (std.mem.eql(u8, f.rule, "tenant-from-query") or std.mem.eql(u8, f.rule, "tenant-from-body")) {
                try std.testing.expect(!f.blocking);
            }
        }
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const plen = try tmp.dir.realPath(io, &path_buf);
        try std.testing.expectEqual(@as(u8, 0), run(io, allocator, &.{path_buf[0..plen]}));
    }

    {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try writeProject(io, tmp.dir, &.{
            .{ .path = ".zmodu/rules.json", .data = "{\"rules\": {\"tenant-from-query\": {\"enabled\": false}}}" },
            .{ .path = "src/api.zig", .data = "const q = ctx.queryParam(\"tenant_id\");\n" },
        });
        var report = try scanTmp(io, allocator, &tmp);
        defer report.deinit(allocator);
        try std.testing.expect(!report.hasRule("tenant-from-query"));
        try std.testing.expectEqual(@as(usize, 0), report.blockingCount());
    }

    {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try writeProject(io, tmp.dir, &.{
            .{ .path = ".zmodu/rules.json", .data = "{\"rules\": {\"tenant-from-query\": {\"severity\": \"warn\"}}, \"harden\": {\"tenant-from-query\": {\"enabled\": false}}}" },
            .{ .path = "src/api.zig", .data = "const q = ctx.queryParam(\"tenant_id\");\n" },
        });
        var report = try scanTmp(io, allocator, &tmp);
        defer report.deinit(allocator);
        try std.testing.expect(!report.hasRule("tenant-from-query"));
    }

    {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try writeProject(io, tmp.dir, &.{
            .{ .path = "src/api.zig", .data = "const q = ctx.queryParam(\"tenant_id\");\n" },
        });
        var report = try scanTmp(io, allocator, &tmp);
        defer report.deinit(allocator);
        try std.testing.expect(report.hasRule("tenant-from-query"));
        try std.testing.expect(report.blockingCount() >= 1);
    }
}
