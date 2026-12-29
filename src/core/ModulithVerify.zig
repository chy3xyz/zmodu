//! Modulith boundary scan shared by `zmodu.modulith.verify` and `zmodu doctor`.
//!
//! The scan is textual. It discovers `module.zig` under `src/modules` and
//! `src/apps`, then checks cross-module imports against each module's public
//! surface and declared dependencies. A module that also declares `domains`
//! gets the subdomain checks. Findings are data; the caller decides the exit
//! code. A declared dependency may exist only to order startup, so a
//! dependency with no matching `@import` is not reported.

const std = @import("std");
const Io = std.Io;
const Dir = std.Io.Dir;

/// Files another module may import when `Module.public` is empty.
/// `root.zig` is the composition-root barrel (`main`, tests) and may re-export
/// `persistence.zig`; a module that imports another module's barrel would
/// therefore reach a private file through a public name.
pub const default_public = [_][]const u8{ "service.zig", "api.zig", "model.zig", "events.zig" };

/// Default globs for composition roots (`main`, test harnesses, wiring barrels).
/// These files may construct modules and reach their private files such as
/// `module.zig` or `persistence.zig`.
pub const default_composition_roots = [_][]const u8{
    "src/*.zig",
    "src/tests/**",
    "src/bootstrap/**",
    "src/wiring/**",
    "src/composition/**",
};

pub const Options = struct {
    root: []const u8 = ".",
    /// Module pairs acknowledged as `"from->to"`.
    /// This waives a missing `dependencies` entry. It does not waive a private file.
    allow: []const []const u8 = &.{},
    /// Subdomain edges acknowledged as `"shop/order->shop/catalog"`.
    /// This waives a missing `allowed` entry. It does not waive a private file.
    allow_domain: []const []const u8 = &.{},
    /// Glob patterns (relative to the project root) for files treated as
    /// composition roots. Empty keeps `default_composition_roots`.
    composition_roots: []const []const u8 = &.{},
    /// Baseline file path for ratcheting legacy findings. Relative paths are
    /// resolved against `root`; `#` starts a comment line. One canonical
    /// `kind|module|from_domain|to_domain|file|target` key per line. When set,
    /// `Report.ok()` fails only on blocking findings whose key is not in the
    /// baseline (unless `baseline_gates` is false). A missing file is treated
    /// as an empty baseline.
    baseline: ?[]const u8 = null,
    /// Whether `Report.ok()` applies the loaded baseline. Set false to inspect
    /// every finding while keeping baseline metadata on the report.
    baseline_gates: bool = true,
};

pub const Finding = struct {
    kind: []const u8,
    module: []const u8,
    from_domain: []const u8,
    to_domain: []const u8,
    file: []const u8,
    target: []const u8,
    message: []const u8,
    blocking: bool,

    pub fn deinit(self: Finding, allocator: std.mem.Allocator) void {
        allocator.free(self.kind);
        allocator.free(self.module);
        allocator.free(self.from_domain);
        allocator.free(self.to_domain);
        allocator.free(self.file);
        allocator.free(self.target);
        allocator.free(self.message);
    }

    /// Canonical baseline key: `kind|module|from_domain|to_domain|file|target`.
    /// Deliberately excludes line numbers so editing nearby code does not churn
    /// the baseline file.
    pub fn key(self: Finding, allocator: std.mem.Allocator) ![]u8 {
        return allocator.print("{s}|{s}|{s}|{s}|{s}|{s}", .{
            self.kind,
            self.module,
            self.from_domain,
            self.to_domain,
            self.file,
            self.target,
        });
    }

    fn keyBuf(self: Finding, buf: []u8) ![]u8 {
        return std.fmt.bufPrint(buf, "{s}|{s}|{s}|{s}|{s}|{s}", .{
            self.kind,
            self.module,
            self.from_domain,
            self.to_domain,
            self.file,
            self.target,
        });
    }
};

pub const KindCount = struct {
    kind: []const u8,
    count: usize,
};

pub const Module = struct {
    name: []const u8,
    dir: []const u8,
    file: []const u8,
    deps: []const []const u8,
    public: []const []const u8,
    /// True when `.public_mode = .replace` makes a non-empty `public` list the
    /// entire cross-module surface instead of extending the default four files.
    public_replace: bool,
    allowed_dependencies: []const []const u8,
    publishes: []const []const u8,
    listens: []const []const u8,
    is_internal: bool,
    domains: []Domain,
    aggregate: []const []const u8,

    pub fn deinit(self: *Module, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.dir);
        allocator.free(self.file);
        freeList(allocator, self.deps);
        freeList(allocator, self.public);
        freeList(allocator, self.allowed_dependencies);
        freeList(allocator, self.publishes);
        freeList(allocator, self.listens);
        freeList(allocator, self.aggregate);
        for (self.domains) |*domain| domain.deinit(allocator);
        allocator.free(self.domains);
        self.* = undefined;
    }
};

pub const Domain = struct {
    name: []const u8,
    path: []const u8,
    public: []const []const u8,
    allowed: []const []const u8,
    owns: []const []const u8,
    interfaces: []Interface,

    fn deinit(self: *Domain, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.path);
        freeList(allocator, self.public);
        freeList(allocator, self.allowed);
        freeList(allocator, self.owns);
        for (self.interfaces) |*iface| iface.deinit(allocator);
        allocator.free(self.interfaces);
        self.* = undefined;
    }
};

pub const Interface = struct {
    name: []const u8,
    files: []const []const u8,

    fn deinit(self: *Interface, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        freeList(allocator, self.files);
        self.* = undefined;
    }
};

pub const Report = struct {
    modules: []Module,
    findings: []Finding,
    /// Keys loaded from `Options.baseline`; owned when `baseline_configured`.
    baseline_keys: []const []const u8 = &.{},
    baseline_configured: bool = false,
    baseline_gates: bool = true,

    pub fn deinit(self: *Report, allocator: std.mem.Allocator) void {
        for (self.modules) |*module| module.deinit(allocator);
        allocator.free(self.modules);
        for (self.findings) |finding| finding.deinit(allocator);
        allocator.free(self.findings);
        if (self.baseline_configured) {
            for (self.baseline_keys) |key| allocator.free(key);
            allocator.free(self.baseline_keys);
        }
        self.* = undefined;
    }

    /// Gate result. Without a baseline this is "no blocking findings"; with
    /// `Options.baseline` and `baseline_gates = true` it is "no *new* blocking
    /// findings" (legacy keys already in the baseline are acknowledged).
    pub fn ok(self: Report) bool {
        const gated = self.baseline_configured and self.baseline_gates;
        for (self.findings) |finding| {
            if (!finding.blocking) continue;
            if (gated and self.hasKeyFor(finding)) continue;
            return false;
        }
        return true;
    }

    pub fn isBaselined(self: Report, finding: Finding, allocator: std.mem.Allocator) !bool {
        _ = allocator;
        return self.hasKeyFor(finding);
    }

    fn hasKeyFor(self: Report, finding: Finding) bool {
        return self.hasKey(finding);
    }

    fn hasKey(self: Report, finding: Finding) bool {
        if (!self.baseline_configured or self.baseline_keys.len == 0) return false;
        var buf: [4096]u8 = undefined;
        const key = finding.keyBuf(&buf) catch return false;
        for (self.baseline_keys) |entry| {
            if (std.mem.eql(u8, entry, key)) return true;
        }
        return false;
    }

    fn hasKeyString(self: Report, key: []const u8) bool {
        for (self.baseline_keys) |entry| {
            if (std.mem.eql(u8, entry, key)) return true;
        }
        return false;
    }

    /// Findings not acknowledged by the loaded baseline. Returned findings are
    /// deep-copied and owned by the caller; free with `freeFindings`.
    pub fn newFindings(self: Report, allocator: std.mem.Allocator) ![]Finding {
        var out = std.ArrayList(Finding).empty;
        errdefer {
            for (out.items) |finding| finding.deinit(allocator);
            out.deinit(allocator);
        }
        for (self.findings) |finding| {
            if (self.baseline_configured and self.hasKey(finding)) continue;
            const copy = try duplicateFinding(allocator, finding);
            errdefer copy.deinit(allocator);
            try out.append(allocator, copy);
        }
        return out.toOwnedSlice(allocator);
    }

    /// Baseline keys that no longer match any current finding, newest ratchet
    /// shrink candidates. Owned by the caller; free with `freeKeys`.
    pub fn staleFindings(self: Report, allocator: std.mem.Allocator) ![][]const u8 {
        var stale = std.ArrayList([]const u8).empty;
        errdefer {
            for (stale.items) |key| allocator.free(key);
            stale.deinit(allocator);
        }
        if (!self.baseline_configured) return stale.toOwnedSlice(allocator);
        var matched = try allocator.alloc(bool, self.baseline_keys.len);
        defer allocator.free(matched);
        @memset(matched, false);
        for (self.findings) |finding| {
            var buf: [4096]u8 = undefined;
            const key = finding.keyBuf(&buf) catch continue;
            for (self.baseline_keys, 0..) |entry, i| {
                if (std.mem.eql(u8, entry, key)) matched[i] = true;
            }
        }
        for (self.baseline_keys, 0..) |entry, i| {
            if (matched[i]) continue;
            const dup = try allocator.dupe(u8, entry);
            stale.append(allocator, dup) catch |err| {
                allocator.free(dup);
                return err;
            };
        }
        return stale.toOwnedSlice(allocator);
    }

    /// Pretend a key was acknowledged without editing the baseline (used by
    /// callers that build a report view). Does not affect `findings`.
    pub fn isBaselineKey(self: Report, key: []const u8) bool {
        return self.hasKeyString(key);
    }

    /// Counts by finding kind in first-seen order. Kind slices borrow `findings`.
    pub fn kindCounts(self: Report, allocator: std.mem.Allocator) ![]KindCount {
        var counts = std.ArrayList(KindCount).empty;
        errdefer counts.deinit(allocator);
        for (self.findings) |finding| {
            var found = false;
            for (counts.items) |*entry| {
                if (std.mem.eql(u8, entry.kind, finding.kind)) {
                    entry.count += 1;
                    found = true;
                    break;
                }
            }
            if (!found) try counts.append(allocator, .{ .kind = finding.kind, .count = 1 });
        }
        return counts.toOwnedSlice(allocator);
    }

    /// JSON rendering of the library report (`zmodu doctor --json` minus wiring
    /// and graph data). Returned slice is owned by the caller.
    pub fn renderJson(self: Report, allocator: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        const w = &out.writer;
        try w.print("{{\"ok\":{},\"modules\":[", .{self.ok()});
        for (self.modules, 0..) |module, i| {
            if (i > 0) try w.writeAll(",");
            try w.writeAll("{\"name\":");
            try writeJsonString(w, module.name);
            try w.writeAll(",\"file\":");
            try writeJsonString(w, module.file);
            try w.writeAll("}");
        }
        try w.writeAll("],\"findings\":[");
        for (self.findings, 0..) |finding, i| {
            if (i > 0) try w.writeAll(",");
            try w.writeAll("{\"kind\":");
            try writeJsonString(w, finding.kind);
            try w.writeAll(",\"module\":");
            try writeJsonString(w, finding.module);
            try w.writeAll(",\"from_domain\":");
            try writeJsonString(w, finding.from_domain);
            try w.writeAll(",\"to_domain\":");
            try writeJsonString(w, finding.to_domain);
            try w.writeAll(",\"file\":");
            try writeJsonString(w, finding.file);
            try w.writeAll(",\"target\":");
            try writeJsonString(w, finding.target);
            try w.writeAll(",\"message\":");
            try writeJsonString(w, finding.message);
            var buf: [4096]u8 = undefined;
            const key = finding.keyBuf(&buf) catch "";
            try w.writeAll(",\"key\":");
            try writeJsonString(w, key);
            try w.print(",\"blocking\":{},\"baselined\":{}}}", .{ finding.blocking, self.hasKey(finding) });
        }
        try w.writeAll("],\"kind_counts\":{");
        const counts = try self.kindCounts(allocator);
        defer allocator.free(counts);
        for (counts, 0..) |entry, i| {
            if (i > 0) try w.writeAll(",");
            try writeJsonString(w, entry.kind);
            try w.print(":{d}", .{entry.count});
        }
        try w.writeAll("},\"baseline\":{\"configured\":");
        try w.print("{},\"entries\":{d},\"stale\":[", .{ self.baseline_configured, self.baseline_keys.len });
        const stale = try self.staleFindings(allocator);
        defer freeKeys(allocator, stale);
        for (stale, 0..) |entry, i| {
            if (i > 0) try w.writeAll(",");
            try writeJsonString(w, entry);
        }
        try w.writeAll("]}}");
        return out.toOwnedSlice();
    }
};

fn duplicateFinding(allocator: std.mem.Allocator, finding: Finding) !Finding {
    const kind = try allocator.dupe(u8, finding.kind);
    errdefer allocator.free(kind);
    const module = try allocator.dupe(u8, finding.module);
    errdefer allocator.free(module);
    const from_domain = try allocator.dupe(u8, finding.from_domain);
    errdefer allocator.free(from_domain);
    const to_domain = try allocator.dupe(u8, finding.to_domain);
    errdefer allocator.free(to_domain);
    const file = try allocator.dupe(u8, finding.file);
    errdefer allocator.free(file);
    const target = try allocator.dupe(u8, finding.target);
    errdefer allocator.free(target);
    const message = try allocator.dupe(u8, finding.message);
    return .{
        .kind = kind,
        .module = module,
        .from_domain = from_domain,
        .to_domain = to_domain,
        .file = file,
        .target = target,
        .message = message,
        .blocking = finding.blocking,
    };
}

pub fn freeFindings(allocator: std.mem.Allocator, findings: []Finding) void {
    for (findings) |finding| finding.deinit(allocator);
    allocator.free(findings);
}

pub fn freeKeys(allocator: std.mem.Allocator, keys: []const []const u8) void {
    for (keys) |key| allocator.free(key);
    allocator.free(keys);
}

fn writeJsonString(w: anytype, text: []const u8) !void {
    try w.writeByte('"');
    for (text) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => {
                if (c < 0x20) {
                    try w.print("\\u00{x:0>2}", .{c});
                } else {
                    try w.writeByte(c);
                }
            },
        }
    }
    try w.writeByte('"');
}

pub fn verify(io: Io, allocator: std.mem.Allocator, options: Options) !Report {
    var modules = std.ArrayList(Module).empty;
    errdefer {
        for (modules.items) |*module| module.deinit(allocator);
        modules.deinit(allocator);
    }
    try discover(io, allocator, options.root, "src/modules", &modules);
    try discover(io, allocator, options.root, "src/apps", &modules);

    var findings = std.ArrayList(Finding).empty;
    errdefer {
        for (findings.items) |finding| finding.deinit(allocator);
        findings.deinit(allocator);
    }

    try flagModuleSymlinks(io, allocator, options.root, "src/modules", &findings);
    try flagModuleSymlinks(io, allocator, options.root, "src/apps", &findings);
    try checkDeclarations(allocator, modules.items, &findings);
    try checkPublicDeclarations(io, allocator, options.root, modules.items, &findings);
    try scanImports(io, allocator, options, modules.items, &findings);
    try scanLayerImports(io, allocator, options.root, modules.items, &findings);
    try scanPublicReexports(io, allocator, options.root, modules.items, &findings);
    try scanShared(io, allocator, options, modules.items, &findings);
    try scanEvents(io, allocator, options.root, modules.items, &findings);
    try scanOwns(io, allocator, options.root, modules.items, &findings);

    var baseline_keys: []const []const u8 = &.{};
    var baseline_configured = false;
    if (options.baseline) |path| {
        baseline_keys = try loadBaselineKeys(io, allocator, options.root, path);
        errdefer freeKeys(allocator, baseline_keys);
        baseline_configured = true;
    }

    return .{
        .modules = try modules.toOwnedSlice(allocator),
        .findings = try findings.toOwnedSlice(allocator),
        .baseline_keys = baseline_keys,
        .baseline_configured = baseline_configured,
        .baseline_gates = options.baseline_gates,
    };
}

pub const baseline_header = "# modulith baseline: kind|module|from_domain|to_domain|file|target\n";

/// Resolve a baseline path: absolute paths are used verbatim, relative paths
/// are relative to the project `root`.
pub fn resolveBaselinePath(allocator: std.mem.Allocator, root: []const u8, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return allocator.dupe(u8, path);
    return std.fs.path.join(allocator, &.{ root, path });
}

/// Parse baseline text: one key per line, blank lines and `#` comments ignored.
pub fn parseBaseline(allocator: std.mem.Allocator, content: []const u8) ![][]const u8 {
    var keys = std.ArrayList([]const u8).empty;
    errdefer {
        for (keys.items) |key| allocator.free(key);
        keys.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const dup = try allocator.dupe(u8, line);
        keys.append(allocator, dup) catch |err| {
            allocator.free(dup);
            return err;
        };
    }
    return keys.toOwnedSlice(allocator);
}

/// Load baseline keys from `path` (relative to `root`). A missing file is an
/// empty baseline so the first `--update-baseline` / strict gate run works.
pub fn loadBaselineKeys(io: Io, allocator: std.mem.Allocator, root: []const u8, path: []const u8) ![][]const u8 {
    const full = try resolveBaselinePath(allocator, root, path);
    defer allocator.free(full);
    const content = Dir.cwd().readFileAlloc(io, full, allocator, Io.Limit.limited(4 << 20)) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.FileNotFound => return allocator.alloc([]const u8, 0),
        else => return err,
    };
    defer allocator.free(content);
    return parseBaseline(allocator, content);
}

/// Format sorted, de-duplicated baseline text from findings.
pub fn formatBaseline(allocator: std.mem.Allocator, findings: []const Finding) ![]u8 {
    var keys = std.ArrayList([]const u8).empty;
    defer {
        for (keys.items) |key| allocator.free(key);
        keys.deinit(allocator);
    }
    for (findings) |finding| {
        const key = try finding.key(allocator);
        var duplicate = false;
        for (keys.items) |existing| {
            if (std.mem.eql(u8, existing, key)) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) {
            allocator.free(key);
            continue;
        }
        try keys.append(allocator, key);
    }
    std.mem.sort([]const u8, keys.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, baseline_header);
    for (keys.items) |key| {
        try out.appendSlice(allocator, key);
        try out.append(allocator, '\n');
    }
    return out.toOwnedSlice(allocator);
}

/// Write a baseline file for the findings (sorted unique keys). Returns the
/// number of entries written.
pub fn saveBaseline(
    io: Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    path: []const u8,
    findings: []const Finding,
) !usize {
    const full = try resolveBaselinePath(allocator, root, path);
    defer allocator.free(full);
    if (std.fs.path.dirname(full)) |dir| {
        Dir.cwd().createDirPath(io, dir) catch |err| {
            if (err != error.PathAlreadyExists) return err;
        };
    }
    const content = try formatBaseline(allocator, findings);
    defer allocator.free(content);
    try Dir.cwd().writeFile(io, .{ .sub_path = full, .data = content });
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        count += 1;
    }
    return count;
}

fn discover(
    io: Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    rel_root: []const u8,
    out: *std.ArrayList(Module),
) !void {
    const abs = try std.fs.path.join(allocator, &.{ root, rel_root });
    defer allocator.free(abs);
    var dir = Dir.cwd().openDir(io, abs, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.eql(u8, std.fs.path.basename(entry.path), "module.zig")) continue;
        const file = try joinSlash(allocator, &.{ rel_root, entry.path });
        defer allocator.free(file);
        const dir_rel = std.fs.path.dirname(file) orelse rel_root;
        const abs_file = try std.fs.path.join(allocator, &.{ root, file });
        defer allocator.free(abs_file);
        const src = Dir.cwd().readFileAlloc(io, abs_file, allocator, Io.Limit.limited(1 << 20)) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        defer allocator.free(src);
        var module = try parseModule(allocator, src, dir_rel, file);
        errdefer module.deinit(allocator);
        try out.append(allocator, module);
    }
}

fn flagModuleSymlinks(
    io: Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    rel_root: []const u8,
    out: *std.ArrayList(Finding),
) !void {
    const abs = try std.fs.path.join(allocator, &.{ root, rel_root });
    defer allocator.free(abs);
    var dir = Dir.cwd().openDir(io, abs, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .sym_link) continue;
        const rel = try joinSlash(allocator, &.{ rel_root, entry.path });
        defer allocator.free(rel);
        try appendFinding(
            allocator,
            out,
            "module-symlink",
            std.fs.path.basename(entry.path),
            "",
            "",
            rel,
            rel,
            "module path contains a symlink; doctor refuses to skip architecture checks",
            true,
        );
    }
}

fn parseModule(allocator: std.mem.Allocator, src: []const u8, dir: []const u8, file: []const u8) !Module {
    const body = infoBody(src) orelse src;
    const fallback = std.fs.path.basename(dir);
    const name_lit = topString(body, ".name") orelse fallback;
    const dir_owned = try allocator.dupe(u8, dir);
    errdefer allocator.free(dir_owned);
    const file_owned = try allocator.dupe(u8, file);
    errdefer allocator.free(file_owned);
    return .{
        .name = try allocator.dupe(u8, name_lit),
        .dir = dir_owned,
        .file = file_owned,
        .deps = try topList(allocator, body, ".dependencies"),
        .public = try topList(allocator, body, ".public"),
        .public_replace = topEnumIs(body, ".public_mode", "replace"),
        .allowed_dependencies = try topList(allocator, body, ".allowed_dependencies"),
        .publishes = try topList(allocator, body, ".publishes"),
        .listens = try topList(allocator, body, ".listens"),
        .is_internal = topTrue(body, ".is_internal"),
        .domains = try parseDomains(allocator, body),
        .aggregate = try topList(allocator, body, ".aggregate"),
    };
}

fn infoBody(src: []const u8) ?[]const u8 {
    const key = std.mem.indexOf(u8, src, "pub const info") orelse return null;
    const open = std.mem.indexOfScalarPos(u8, src, key, '{') orelse return null;
    const close = matchBrace(src, open) orelse return null;
    return src[open + 1 .. close];
}

fn matchBrace(src: []const u8, open: usize) ?usize {
    var depth: usize = 0;
    var i = open;
    while (i < src.len) : (i += 1) {
        const c = src[i];
        if (c == '"') {
            i += 1;
            while (i < src.len and src[i] != '"') : (i += 1) {
                if (src[i] == '\\' and i + 1 < src.len) i += 1;
            }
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

fn topString(body: []const u8, field: []const u8) ?[]const u8 {
    const at = topField(body, field) orelse return null;
    return literalAfter(body, at + field.len);
}

fn topTrue(body: []const u8, field: []const u8) bool {
    const at = topField(body, field) orelse return false;
    const rest = std.mem.trimStart(u8, body[at + field.len ..], " \t\r\n=");
    return std.mem.startsWith(u8, rest, "true");
}

fn topEnumIs(body: []const u8, field: []const u8, value: []const u8) bool {
    const at = topField(body, field) orelse return false;
    var i = skipTrivia(body, at + field.len);
    if (i >= body.len or body[i] != '=') return false;
    i = skipTrivia(body, i + 1);
    if (i < body.len and body[i] == '.') i += 1;
    const ident = identAt(body, i) orelse return false;
    return std.mem.eql(u8, ident, value);
}

fn topList(allocator: std.mem.Allocator, body: []const u8, field: []const u8) ![]const []const u8 {
    const at = topField(body, field) orelse return allocator.alloc([]const u8, 0);
    return parseListAt(allocator, body, at);
}

fn topField(body: []const u8, field: []const u8) ?usize {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        const c = body[i];
        if (c == '"') {
            i += 1;
            while (i < body.len and body[i] != '"') : (i += 1) {
                if (body[i] == '\\' and i + 1 < body.len) i += 1;
            }
            continue;
        }
        if (c == '{') depth += 1;
        if (c == '}') {
            if (depth > 0) depth -= 1;
        }
        if (depth == 0 and std.mem.startsWith(u8, body[i..], field)) {
            const after = i + field.len;
            if (after >= body.len or !isIdentChar(body[after])) return i;
        }
    }
    return null;
}

fn parseListAt(allocator: std.mem.Allocator, src: []const u8, at: usize) ![]const []const u8 {
    const open = std.mem.indexOfScalarPos(u8, src, at, '{') orelse return allocator.alloc([]const u8, 0);
    const close = matchBrace(src, open) orelse return allocator.alloc([]const u8, 0);
    var items = std.ArrayList([]const u8).empty;
    errdefer {
        for (items.items) |item| allocator.free(item);
        items.deinit(allocator);
    }
    var i = open;
    while (i < close) : (i += 1) {
        if (src[i] != '"') continue;
        const end = std.mem.indexOfScalarPos(u8, src, i + 1, '"') orelse break;
        const owned = try allocator.dupe(u8, src[i + 1 .. end]);
        items.append(allocator, owned) catch |err| {
            allocator.free(owned);
            return err;
        };
        i = end;
    }
    return items.toOwnedSlice(allocator);
}

fn parseDomains(allocator: std.mem.Allocator, body: []const u8) ![]Domain {
    const at = topField(body, ".domains") orelse return allocator.alloc(Domain, 0);
    const open = std.mem.indexOfScalarPos(u8, body, at, '{') orelse return allocator.alloc(Domain, 0);
    const close = matchBrace(body, open) orelse return allocator.alloc(Domain, 0);
    const slice = body[open + 1 .. close];
    var domains = std.ArrayList(Domain).empty;
    errdefer {
        for (domains.items) |*domain| domain.deinit(allocator);
        domains.deinit(allocator);
    }
    var i: usize = 0;
    while (i < slice.len) : (i += 1) {
        if (slice[i] != '{') continue;
        const end = matchBrace(slice, i) orelse break;
        const chunk = slice[i + 1 .. end];
        // A subdomain object starts with its own fields. Nested interface
        // objects are consumed with the parent and are not separate domains.
        if (topField(chunk, ".path") == null) {
            i = end;
            continue;
        }
        const name = topString(chunk, ".name") orelse "";
        const path = topString(chunk, ".path") orelse "";
        try domains.append(allocator, .{
            .name = try allocator.dupe(u8, name),
            .path = try allocator.dupe(u8, path),
            .public = try topList(allocator, chunk, ".public"),
            .allowed = try topList(allocator, chunk, ".allowed"),
            .owns = try topList(allocator, chunk, ".owns"),
            .interfaces = try parseInterfaces(allocator, chunk),
        });
        i = end;
    }
    return domains.toOwnedSlice(allocator);
}

fn parseInterfaces(allocator: std.mem.Allocator, chunk: []const u8) ![]Interface {
    const at = topField(chunk, ".interfaces") orelse return allocator.alloc(Interface, 0);
    const open = std.mem.indexOfScalarPos(u8, chunk, at, '{') orelse return allocator.alloc(Interface, 0);
    const close = matchBrace(chunk, open) orelse return allocator.alloc(Interface, 0);
    const slice = chunk[open + 1 .. close];
    var out = std.ArrayList(Interface).empty;
    errdefer {
        for (out.items) |*iface| iface.deinit(allocator);
        out.deinit(allocator);
    }
    var i: usize = 0;
    while (i < slice.len) : (i += 1) {
        if (slice[i] != '{') continue;
        const end = matchBrace(slice, i) orelse break;
        const body = slice[i + 1 .. end];
        const name = topString(body, ".name") orelse "";
        try out.append(allocator, .{
            .name = try allocator.dupe(u8, name),
            .files = try topList(allocator, body, ".files"),
        });
        i = end;
    }
    return out.toOwnedSlice(allocator);
}

fn checkDeclarations(allocator: std.mem.Allocator, modules: []const Module, out: *std.ArrayList(Finding)) !void {
    for (modules, 0..) |module, i| {
        for (modules[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.name, module.name)) {
                const msg = try std.fmt.allocPrint(allocator, "duplicate module name '{s}'", .{module.name});
                defer allocator.free(msg);
                try appendFinding(allocator, out, "duplicate-module-name", module.name, "", "", module.file, earlier.file, msg, true);
            }
        }
        if (module.allowed_dependencies.len > 0) {
            for (module.allowed_dependencies) |allowed| {
                if (findModule(modules, allowed) == null) {
                    const msg = try std.fmt.allocPrint(allocator, "allowed dependency '{s}' does not match any module", .{allowed});
                    defer allocator.free(msg);
                    try appendFinding(allocator, out, "allowed-dependency", module.name, "", allowed, module.file, "", msg, true);
                }
            }
            for (module.deps) |dep| {
                if (!contains(module.allowed_dependencies, dep)) {
                    const msg = try std.fmt.allocPrint(allocator, "dependency '{s}' is not in allowed_dependencies", .{dep});
                    defer allocator.free(msg);
                    try appendFinding(allocator, out, "allowed-dependency", module.name, "", dep, module.file, "", msg, true);
                }
            }
        }
        for (module.deps) |dep| {
            const target = findModule(modules, dep) orelse continue;
            if (target.is_internal) {
                const msg = try std.fmt.allocPrint(allocator, "module '{s}' depends on internal module '{s}'", .{ module.name, dep });
                defer allocator.free(msg);
                try appendFinding(allocator, out, "internal-dependency", module.name, "", dep, module.file, "", msg, true);
            }
        }
        try flagPrivatePublicList(allocator, module, module.public, "", out);
        for (module.domains) |domain| {
            try flagPrivatePublicList(allocator, module, domain.public, domain.name, out);
            for (domain.interfaces) |iface| {
                try flagPrivatePublicList(allocator, module, iface.files, domain.name, out);
            }
        }
        for (module.domains, 0..) |domain, domain_i| {
            if (!safePath(domain.path)) {
                try appendFinding(allocator, out, "domain-decl-unreadable", module.name, domain.name, "", module.file, domain.path, "subdomain path must be relative and must not contain '..'", true);
            }
            for (domain.interfaces, 0..) |iface, iface_i| {
                if (iface.name.len == 0) {
                    try appendFinding(allocator, out, "interface-decl-invalid", module.name, domain.name, "", module.file, "", "interface name must not be empty", true);
                }
                if (iface.files.len == 0) {
                    const msg = try allocator.print("interface '{s}' declares no files", .{iface.name});
                    defer allocator.free(msg);
                    try appendFinding(allocator, out, "interface-decl-invalid", module.name, domain.name, "", module.file, iface.name, msg, true);
                }
                if (iface.name.len > 0 and domainIndex(module.domains, iface.name) != null) {
                    const msg = try allocator.print("interface name '{s}' conflicts with a subdomain name", .{iface.name});
                    defer allocator.free(msg);
                    try appendFinding(allocator, out, "interface-duplicate", module.name, domain.name, "", module.file, iface.name, msg, true);
                }
                var duplicate_reported = false;
                for (module.domains[0..domain_i]) |earlier| {
                    for (earlier.interfaces) |prev| {
                        if (std.mem.eql(u8, prev.name, iface.name)) {
                            const msg = try allocator.print("interface '{s}' is declared more than once in module '{s}'", .{ iface.name, module.name });
                            defer allocator.free(msg);
                            try appendFinding(allocator, out, "interface-duplicate", module.name, domain.name, earlier.name, module.file, iface.name, msg, true);
                            duplicate_reported = true;
                            break;
                        }
                    }
                    if (duplicate_reported) break;
                }
                if (!duplicate_reported) {
                    for (domain.interfaces[0..iface_i]) |prev| {
                        if (!std.mem.eql(u8, prev.name, iface.name)) continue;
                        const msg = try allocator.print("interface '{s}' is declared more than once in module '{s}'", .{ iface.name, module.name });
                        defer allocator.free(msg);
                        try appendFinding(allocator, out, "interface-duplicate", module.name, domain.name, "", module.file, iface.name, msg, true);
                        break;
                    }
                }
            }
            for (module.domains[0..domain_i]) |earlier| {
                if (std.mem.eql(u8, earlier.name, domain.name) or std.mem.eql(u8, earlier.path, domain.path)) {
                    try appendFinding(allocator, out, "domain-decl-unreadable", module.name, domain.name, "", module.file, "", "subdomain name or path is repeated", true);
                }
            }
            for (domain.owns) |owned| {
                for (module.domains[0..domain_i]) |earlier| {
                    if (contains(earlier.owns, owned)) {
                        const msg = try std.fmt.allocPrint(allocator, "schema '{s}' is owned by both '{s}' and '{s}'", .{ owned, earlier.name, domain.name });
                        defer allocator.free(msg);
                        try appendFinding(allocator, out, "schema-owner-conflict", module.name, domain.name, earlier.name, module.file, owned, msg, true);
                    }
                }
            }
            for (domain.allowed) |target| {
                if (std.mem.eql(u8, target, domain.name)) {
                    try appendFinding(allocator, out, "domain-decl-unreadable", module.name, domain.name, target, module.file, target, "subdomain allows itself", true);
                } else if (domainIndex(module.domains, target) == null and interfaceOwner(module.domains, target) == null) {
                    const msg = try std.fmt.allocPrint(allocator, "subdomain '{s}' allows unknown target '{s}'", .{ domain.name, target });
                    defer allocator.free(msg);
                    try appendFinding(allocator, out, "domain-decl-unreadable", module.name, domain.name, target, module.file, target, msg, true);
                }
            }
        }
        if (try domainCyclePath(allocator, module.domains)) |path| {
            defer allocator.free(path);
            const msg = try allocator.print(
                "subdomain allowed-graph has a cycle: {s}; make every edge mutual or merge these subdomains into one",
                .{path},
            );
            defer allocator.free(msg);
            try appendFinding(allocator, out, "domain-cycle", module.name, "", "", module.file, path, msg, true);
        }
        for (module.aggregate, 0..) |path, path_i| {
            if (!safePath(path)) {
                try appendFinding(allocator, out, "domain-decl-unreadable", module.name, "", "", module.file, path, "aggregate path must be relative and must not contain '..'", true);
            }
            for (module.aggregate[0..path_i]) |earlier| {
                if (std.mem.eql(u8, earlier, path)) {
                    try appendFinding(allocator, out, "domain-decl-unreadable", module.name, "", "", module.file, path, "aggregate path is repeated", true);
                }
            }
            for (module.domains) |domain| {
                if (std.mem.eql(u8, domain.path, path)) {
                    try appendFinding(allocator, out, "domain-decl-unreadable", module.name, domain.name, "", module.file, path, "aggregate path is also a subdomain path", true);
                }
            }
        }
    }
}

fn checkPublicDeclarations(
    io: Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    modules: []const Module,
    out: *std.ArrayList(Finding),
) !void {
    for (modules) |module| {
        try checkPublicList(io, allocator, root, module, module.dir, module.public, "", out);
        for (module.domains) |domain| {
            const base = try joinSlash(allocator, &.{ module.dir, domain.path });
            defer allocator.free(base);
            try checkPublicList(io, allocator, root, module, base, domain.public, domain.name, out);
            for (domain.interfaces) |iface| {
                try checkPublicList(io, allocator, root, module, base, iface.files, domain.name, out);
            }
        }
    }
}

fn checkPublicList(
    io: Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    module: Module,
    base_dir: []const u8,
    listed: []const []const u8,
    domain_name: []const u8,
    out: *std.ArrayList(Finding),
) !void {
    for (listed, 0..) |item, i| {
        for (listed[0..i]) |earlier| {
            if (!std.mem.eql(u8, earlier, item)) continue;
            const msg = try allocator.print("public surface lists '{s}' more than once", .{item});
            defer allocator.free(msg);
            try appendFinding(allocator, out, "public-decl-duplicate", module.name, domain_name, "", module.file, item, msg, true);
        }
        if (!safePath(item) or item.len == 0) {
            const msg = try allocator.print("public surface lists '{s}', which must be a relative path inside the module", .{item});
            defer allocator.free(msg);
            try appendFinding(allocator, out, "public-decl-missing", module.name, domain_name, "", module.file, item, msg, true);
            continue;
        }
        const rel = try joinSlash(allocator, &.{ base_dir, item });
        defer allocator.free(rel);
        const abs = try std.fs.path.join(allocator, &.{ root, rel });
        defer allocator.free(abs);
        const stat = Dir.cwd().statFile(io, abs, .{}) catch {
            const msg = try allocator.print("public surface lists '{s}', but '{s}' does not exist", .{ item, rel });
            defer allocator.free(msg);
            try appendFinding(allocator, out, "public-decl-missing", module.name, domain_name, "", module.file, item, msg, true);
            continue;
        };
        if (stat.kind != .file) {
            const msg = try allocator.print("public surface lists '{s}', but '{s}' is not a file", .{ item, rel });
            defer allocator.free(msg);
            try appendFinding(allocator, out, "public-decl-missing", module.name, domain_name, "", module.file, item, msg, true);
        }
    }
}

fn scanImports(
    io: Io,
    allocator: std.mem.Allocator,
    options: Options,
    modules: []Module,
    out: *std.ArrayList(Finding),
) !void {
    for (modules) |*module| {
        const abs_dir = try std.fs.path.join(allocator, &.{ options.root, module.dir });
        defer allocator.free(abs_dir);
        var dir = Dir.cwd().openDir(io, abs_dir, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var walker = try dir.walk(allocator);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
            const rel_file = try joinSlash(allocator, &.{ module.dir, entry.path });
            defer allocator.free(rel_file);
            if (nestedModule(modules, module.dir, rel_file)) continue;

            const abs_file = try std.fs.path.join(allocator, &.{ options.root, rel_file });
            defer allocator.free(abs_file);
            const content = Dir.cwd().readFileAlloc(io, abs_file, allocator, Io.Limit.limited(1 << 20)) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            defer allocator.free(content);

            if (module.domains.len > 0) {
                try checkDomainFile(allocator, options, module, entry.path, rel_file, content, out);
            }

            var imports = ImportIter{ .content = content };
            while (imports.next()) |target| {
                if (!std.mem.endsWith(u8, target, ".zig")) continue;
                const resolved = try resolveImport(allocator, rel_file, target);
                defer allocator.free(resolved);
                const dest_index = moduleOfPath(modules, resolved) orelse continue;
                if (std.mem.eql(u8, modules[dest_index].dir, module.dir)) continue;
                const dest = &modules[dest_index];
                const pair = try std.fmt.allocPrint(allocator, "{s}->{s}", .{ module.name, dest.name });
                defer allocator.free(pair);
                if (!contains(module.deps, dest.name) and !contains(options.allow, pair)) {
                    const msg = try allocator.print(
                        "module '{s}' imports '{s}' but dependencies does not list it; add '{s}' to Module.dependencies in module.zig",
                        .{ module.name, dest.name, dest.name },
                    );
                    defer allocator.free(msg);
                    try appendFinding(allocator, out, "undeclared-module-import", module.name, "", dest.name, rel_file, resolved, msg, true);
                }
                const within = resolved[dest.dir.len + 1 ..];
                if (!isPublicFile(dest, within)) {
                    const surface = try publicSurface(allocator, dest);
                    defer allocator.free(surface);
                    const msg = try allocator.print(
                        "cross-module import must use the public surface of '{s}', got '{s}'; public surface: {s} (or re-exported Tx) instead",
                        .{ dest.name, within, surface },
                    );
                    defer allocator.free(msg);
                    try appendFinding(allocator, out, "module-private-file", module.name, "", dest.name, rel_file, resolved, msg, true);
                }
            }
        }
    }
}

fn scanPublicReexports(
    io: Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    modules: []const Module,
    out: *std.ArrayList(Finding),
) !void {
    for (modules) |module| {
        const abs_dir = try std.fs.path.join(allocator, &.{ root, module.dir });
        defer allocator.free(abs_dir);
        var dir = Dir.cwd().openDir(io, abs_dir, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var walker = try dir.walk(allocator);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
            const rel_file = try joinSlash(allocator, &.{ module.dir, entry.path });
            defer allocator.free(rel_file);
            if (nestedModule(modules, module.dir, rel_file)) continue;
            const within = rel_file[module.dir.len + 1 ..];
            const module_public = isPublicFile(&module, within);
            const domain_public = domainPublicFile(&module, within);
            if (!module_public and domain_public == null) continue;
            const abs_file = try std.fs.path.join(allocator, &.{ root, rel_file });
            defer allocator.free(abs_file);
            const content = Dir.cwd().readFileAlloc(io, abs_file, allocator, Io.Limit.limited(1 << 20)) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            defer allocator.free(content);
            if (module_public) try checkReexports(allocator, &module, rel_file, content, null, out);
            if (domain_public) |domain_index| {
                try checkReexports(allocator, &module, rel_file, content, domain_index, out);
            }
        }
    }
}

/// A public file may re-export one declaration from a private file
/// (`pub const Tx = @import("persistence.zig").Tx`). Re-exporting the file
/// itself hands every caller the private module.
fn checkReexports(
    allocator: std.mem.Allocator,
    module: *const Module,
    rel_file: []const u8,
    content: []const u8,
    domain_index: ?usize,
    out: *std.ArrayList(Finding),
) !void {
    var aliases = std.ArrayList(Alias).empty;
    defer aliases.deinit(allocator);

    var pos: usize = 0;
    while (nextImportLiteral(content, &pos)) |hit| {
        if (!std.mem.endsWith(u8, hit.path, ".zig")) continue;
        if (!wholeImportCall(content, hit.after)) continue;
        const binding = bindingBefore(content, hit.at) orelse continue;
        if (binding.public) {
            try flagPrivateReexport(allocator, module, rel_file, hit.path, domain_index, out);
        } else {
            try aliases.append(allocator, .{ .name = binding.name, .target = hit.path });
        }
    }

    var grew = true;
    while (grew) {
        grew = false;
        var scan: usize = 0;
        while (nextConstBinding(content, &scan)) |binding| {
            if (binding.public) continue;
            const target = aliasNameTarget(aliases.items, content, binding.rhs) orelse continue;
            if (aliasNamed(aliases.items, binding.name)) continue;
            try aliases.append(allocator, .{ .name = binding.name, .target = target });
            grew = true;
        }
    }

    var pub_scan: usize = 0;
    while (nextConstBinding(content, &pub_scan)) |binding| {
        if (!binding.public) continue;
        const target = aliasNameTarget(aliases.items, content, binding.rhs) orelse continue;
        try flagPrivateReexport(allocator, module, rel_file, target, domain_index, out);
    }

    try flagUsingnamespaceAliases(allocator, module, rel_file, content, domain_index, aliases.items, out);
}

const Alias = struct {
    name: []const u8,
    target: []const u8,
};

fn flagPrivateReexport(
    allocator: std.mem.Allocator,
    module: *const Module,
    rel_file: []const u8,
    target: []const u8,
    domain_index: ?usize,
    out: *std.ArrayList(Finding),
) !void {
    const resolved = try resolveImport(allocator, rel_file, target);
    defer allocator.free(resolved);
    if (resolved.len <= module.dir.len or !std.mem.startsWith(u8, resolved, module.dir) or resolved[module.dir.len] != '/') return;
    const within = resolved[module.dir.len + 1 ..];
    if (domain_index) |index| {
        const domain = module.domains[index];
        if (within.len <= domain.path.len or !std.mem.startsWith(u8, within, domain.path) or within[domain.path.len] != '/') return;
        const in_domain = within[domain.path.len + 1 ..];
        if (contains(domain.public, in_domain)) return;
        const msg = try allocator.print(
            "public domain file '{s}' re-exports private file '{s}'; expose a thin wrapper or public DTO instead",
            .{ rel_file, in_domain },
        );
        defer allocator.free(msg);
        try appendFinding(allocator, out, "public-reexport-private", module.name, domain.name, "", rel_file, in_domain, msg, true);
        return;
    }
    if (isPublicFile(module, within)) return;
    if (isSubdomainPublicFile(module, within)) return;
    const msg = try allocator.print(
        "public file '{s}' re-exports private file '{s}'; expose a thin wrapper or public DTO instead",
        .{ rel_file, target },
    );
    defer allocator.free(msg);
    try appendFinding(allocator, out, "public-reexport-private", module.name, "", "", rel_file, within, msg, true);
}

const ConstBinding = struct {
    name: []const u8,
    rhs: usize,
    public: bool,
};

fn nextConstBinding(content: []const u8, pos: *usize) ?ConstBinding {
    while (pos.* < content.len) {
        const at = nextCodeMarker(content, "const", pos.*) orelse return null;
        pos.* = at + "const".len;
        if (at > 0 and isIdentChar(content[at - 1])) continue;
        if (at + "const".len < content.len and isIdentChar(content[at + "const".len])) continue;
        var i = skipTrivia(content, at + "const".len);
        const name = identAt(content, i) orelse continue;
        i = skipTrivia(content, i + name.len);
        if (i >= content.len or content[i] != '=') continue;
        const rhs = skipTrivia(content, i + 1);
        var public = false;
        var before = at;
        while (before > 0 and isImportSpace(content[before - 1])) before -= 1;
        if (before >= 3 and std.mem.eql(u8, content[before - 3 .. before], "pub")) {
            if (before == 3 or !isIdentChar(content[before - 4])) public = true;
        }
        return .{ .name = name, .rhs = rhs, .public = public };
    }
    return null;
}

fn bindingBefore(content: []const u8, at: usize) ?ConstBinding {
    var i = at;
    while (i > 0 and isImportSpace(content[i - 1])) i -= 1;
    if (i == 0 or content[i - 1] != '=') return null;
    i -= 1;
    while (i > 0 and isImportSpace(content[i - 1])) i -= 1;
    const name_end = i;
    while (i > 0 and isIdentChar(content[i - 1])) i -= 1;
    if (i == name_end) return null;
    const name = content[i..name_end];
    while (i > 0 and isImportSpace(content[i - 1])) i -= 1;
    if (i < "const".len or !std.mem.eql(u8, content[i - "const".len .. i], "const")) return null;
    const const_at = i - "const".len;
    if (const_at > 0 and isIdentChar(content[const_at - 1])) return null;
    var public = false;
    var before = const_at;
    while (before > 0 and isImportSpace(content[before - 1])) before -= 1;
    if (before >= 3 and std.mem.eql(u8, content[before - 3 .. before], "pub")) {
        if (before == 3 or !isIdentChar(content[before - 4])) public = true;
    }
    return .{ .name = name, .rhs = at, .public = public };
}

fn wholeImportCall(content: []const u8, after_quote: usize) bool {
    var i = skipTrivia(content, after_quote);
    if (i < content.len and content[i] == ',') i = skipTrivia(content, i + 1);
    if (i >= content.len or content[i] != ')') return false;
    i = skipTrivia(content, i + 1);
    // `.Tx` selects one declaration. The bare import re-exports the file.
    return i >= content.len or content[i] != '.';
}

fn aliasNameTarget(aliases: []const Alias, content: []const u8, rhs: usize) ?[]const u8 {
    const name = identAt(content, rhs) orelse return null;
    const after = skipTrivia(content, rhs + name.len);
    if (after < content.len and content[after] == '.') return null;
    for (aliases) |alias| {
        if (std.mem.eql(u8, alias.name, name)) return alias.target;
    }
    return null;
}

fn aliasNamed(aliases: []const Alias, name: []const u8) bool {
    for (aliases) |alias| {
        if (std.mem.eql(u8, alias.name, name)) return true;
    }
    return false;
}

fn flagUsingnamespaceAliases(
    allocator: std.mem.Allocator,
    module: *const Module,
    rel_file: []const u8,
    content: []const u8,
    domain_index: ?usize,
    aliases: []const Alias,
    out: *std.ArrayList(Finding),
) !void {
    var pos: usize = 0;
    while (nextCodeMarker(content, "usingnamespace", pos)) |at| {
        pos = at + "usingnamespace".len;
        if (at > 0 and isIdentChar(content[at - 1])) continue;
        var before = at;
        while (before > 0 and isImportSpace(content[before - 1])) before -= 1;
        if (before < 3 or !std.mem.eql(u8, content[before - 3 .. before], "pub")) continue;
        if (before > 3 and isIdentChar(content[before - 4])) continue;
        const rhs = skipTrivia(content, pos);
        if (std.mem.startsWith(u8, content[rhs..], "@import")) {
            var import_pos = rhs;
            const hit = nextImportLiteral(content, &import_pos) orelse continue;
            if (!wholeImportCall(content, hit.after)) continue;
            try flagPrivateReexport(allocator, module, rel_file, hit.path, domain_index, out);
            continue;
        }
        const target = aliasNameTarget(aliases, content, rhs) orelse continue;
        try flagPrivateReexport(allocator, module, rel_file, target, domain_index, out);
    }
}

fn identAt(content: []const u8, at: usize) ?[]const u8 {
    if (at >= content.len or !isIdentChar(content[at])) return null;
    var end = at + 1;
    while (end < content.len and isIdentChar(content[end])) end += 1;
    return content[at..end];
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn domainPublicFile(module: *const Module, within: []const u8) ?usize {
    const index = ownerOf(module.domains, within) orelse return null;
    const domain = module.domains[index];
    if (within.len <= domain.path.len) return null;
    const in_domain = within[domain.path.len + 1 ..];
    if (staysInsideModule(in_domain)) return null;
    if (contains(domain.public, in_domain)) return index;
    return null;
}

fn checkDomainFile(
    allocator: std.mem.Allocator,
    options: Options,
    module: *const Module,
    rel_in_module: []const u8,
    rel_file: []const u8,
    content: []const u8,
    out: *std.ArrayList(Finding),
) !void {
    const owner = ownerOf(module.domains, rel_in_module);
    if (owner == null) {
        if (!isCompositionFile(module, rel_in_module)) {
            try appendFinding(
                allocator,
                out,
                "undeclared-domain-dir",
                module.name,
                "",
                "",
                rel_file,
                "",
                "zig file is not under any declared subdomain path; place it under a subdomain, add it to Module.domains, or declare its directory in Module.aggregate",
                true,
            );
            return;
        }
        // Module-root `module.zig` and `root.zig` wire the module and may reach
        // subdomain internals. Every other composition file, including a nested
        // aggregate directory, may import only a subdomain's public surface.
        if (isModuleRootBarrel(rel_in_module)) return;
        try checkRootDomainImports(allocator, module, rel_file, content, out);
        return;
    }
    const from = owner.?;
    var imports = ImportIter{ .content = content };
    while (imports.next()) |target| {
        if (!std.mem.endsWith(u8, target, ".zig")) continue;
        const resolved = try resolveImport(allocator, rel_file, target);
        defer allocator.free(resolved);
        if (!std.mem.startsWith(u8, resolved, module.dir)) continue;
        if (resolved.len <= module.dir.len or resolved[module.dir.len] != '/') continue;
        const rel = resolved[module.dir.len + 1 ..];
        const dest = ownerOf(module.domains, rel) orelse {
            if (isCompositionFile(module, rel)) {
                const msg = try allocator.print(
                    "subdomain '{s}' must not import composition file '{s}'; move shared types into a subdomain public surface or coordinate via composition/eventBus",
                    .{ module.domains[from].name, rel },
                );
                defer allocator.free(msg);
                try appendFinding(allocator, out, "domain-imports-aggregate", module.name, module.domains[from].name, "", rel_file, resolved, msg, true);
            }
            continue;
        };
        if (dest == from) continue;
        const within = rel[module.domains[dest].path.len + 1 ..];
        const edge = try std.fmt.allocPrint(allocator, "{s}/{s}->{s}/{s}", .{ module.name, module.domains[from].name, module.name, module.domains[dest].name });
        defer allocator.free(edge);
        const acknowledged = contains(options.allow_domain, edge);
        if (!domainAllows(module.domains[from], module.domains[dest], within) and !acknowledged) {
            const msg = try allocator.print(
                "subdomain '{s}' imports '{s}' but allowed does not list it; add '{s}' to subdomain allowed or coordinate via composition/eventBus",
                .{ module.domains[from].name, module.domains[dest].name, module.domains[dest].name },
            );
            defer allocator.free(msg);
            try appendFinding(allocator, out, "domain-import-not-allowed", module.name, module.domains[from].name, module.domains[dest].name, rel_file, resolved, msg, true);
            continue;
        }
        if (staysInsideModule(within) or !(domainFilePublic(module.domains[from], module.domains[dest], within) or (acknowledged and contains(module.domains[dest].public, within)))) {
            const msg = try allocator.print(
                "cross-domain import must use the public surface of '{s}', got '{s}'; import a file listed in public/interfaces instead",
                .{ module.domains[dest].name, within },
            );
            defer allocator.free(msg);
            try appendFinding(allocator, out, "domain-private-file", module.name, module.domains[from].name, module.domains[dest].name, rel_file, resolved, msg, true);
        }
    }
}

fn checkRootDomainImports(
    allocator: std.mem.Allocator,
    module: *const Module,
    rel_file: []const u8,
    content: []const u8,
    out: *std.ArrayList(Finding),
) !void {
    var imports = ImportIter{ .content = content };
    while (imports.next()) |target| {
        if (!std.mem.endsWith(u8, target, ".zig")) continue;
        const resolved = try resolveImport(allocator, rel_file, target);
        defer allocator.free(resolved);
        if (resolved.len <= module.dir.len or !std.mem.startsWith(u8, resolved, module.dir) or resolved[module.dir.len] != '/') continue;
        const rel = resolved[module.dir.len + 1 ..];
        const dest = ownerOf(module.domains, rel) orelse continue;
        const within = rel[module.domains[dest].path.len + 1 ..];
        if (compositionMayImport(module.domains[dest], within)) continue;
        const msg = try allocator.print(
            "composition file must use the public surface of '{s}', got '{s}'; import a file listed in public/interfaces instead",
            .{ module.domains[dest].name, within },
        );
        defer allocator.free(msg);
        try appendFinding(allocator, out, "domain-private-file", module.name, "", module.domains[dest].name, rel_file, resolved, msg, true);
    }
}

fn isModuleRootBarrel(rel_in_module: []const u8) bool {
    return std.mem.eql(u8, rel_in_module, "module.zig") or std.mem.eql(u8, rel_in_module, "root.zig");
}

fn parentDir(rel: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, rel, '/') orelse return "";
    return rel[0..slash];
}

fn isCompositionFile(module: *const Module, rel_in_module: []const u8) bool {
    if (ownerOf(module.domains, rel_in_module) != null) return false;
    const dir = parentDir(rel_in_module);
    if (dir.len == 0) return true;
    return contains(module.aggregate, dir);
}

fn compositionMayImport(domain: Domain, within: []const u8) bool {
    if (staysInsideModule(within)) return false;
    if (contains(domain.public, within)) return true;
    for (domain.interfaces) |iface| {
        if (contains(iface.files, within)) return true;
    }
    return false;
}

fn domainAllows(from: Domain, dest: Domain, within: []const u8) bool {
    if (contains(from.allowed, dest.name)) return true;
    for (dest.interfaces) |iface| {
        if (contains(from.allowed, iface.name) and contains(iface.files, within)) return true;
    }
    return false;
}

fn domainFilePublic(from: Domain, dest: Domain, within: []const u8) bool {
    if (staysInsideModule(within)) return false;
    if (contains(from.allowed, dest.name) and contains(dest.public, within)) return true;
    for (dest.interfaces) |iface| {
        if (contains(from.allowed, iface.name) and contains(iface.files, within)) return true;
    }
    return false;
}

fn mayImportPersistence(base: []const u8) bool {
    if (std.mem.eql(u8, base, "service.zig") or
        std.mem.eql(u8, base, "persistence.zig") or
        std.mem.eql(u8, base, "module.zig") or
        std.mem.eql(u8, base, "root.zig") or
        std.mem.eql(u8, base, "test.zig") or
        std.mem.eql(u8, base, "tests.zig")) return true;
    if (std.mem.startsWith(u8, base, "service_") and std.mem.endsWith(u8, base, ".zig")) return true;
    if (std.mem.startsWith(u8, base, "tests_") and std.mem.endsWith(u8, base, ".zig")) return true;
    if (std.mem.startsWith(u8, base, "test_") and std.mem.endsWith(u8, base, ".zig")) return true;
    if (std.mem.endsWith(u8, base, "_test.zig")) return true;
    return false;
}

/// These files stay inside the module even when a public list names them.
fn staysInsideModule(path: []const u8) bool {
    const base = std.fs.path.basename(path);
    return std.mem.eql(u8, base, "persistence.zig") or
        std.mem.eql(u8, base, "root.zig") or
        std.mem.eql(u8, base, "module.zig");
}

fn flagPrivatePublicList(
    allocator: std.mem.Allocator,
    module: Module,
    listed: []const []const u8,
    domain_name: []const u8,
    out: *std.ArrayList(Finding),
) !void {
    for (listed) |path| {
        if (!staysInsideModule(path)) continue;
        const msg = try std.fmt.allocPrint(allocator, "public surface must not list '{s}'", .{path});
        defer allocator.free(msg);
        try appendFinding(allocator, out, "public-surface-private", module.name, domain_name, "", module.file, path, msg, true);
    }
}

/// Persistence stays behind `service.zig`. Composition files and module tests
/// may open it; every other file in the module goes through the service.
fn scanLayerImports(
    io: Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    modules: []const Module,
    out: *std.ArrayList(Finding),
) !void {
    for (modules) |module| {
        const abs_dir = try std.fs.path.join(allocator, &.{ root, module.dir });
        defer allocator.free(abs_dir);
        var dir = Dir.cwd().openDir(io, abs_dir, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var walker = try dir.walk(allocator);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
            const base = std.fs.path.basename(entry.path);
            if (mayImportPersistence(base)) continue;
            const rel_file = try joinSlash(allocator, &.{ module.dir, entry.path });
            defer allocator.free(rel_file);
            if (nestedModule(modules, module.dir, rel_file)) continue;
            const abs_file = try std.fs.path.join(allocator, &.{ root, rel_file });
            defer allocator.free(abs_file);
            const content = Dir.cwd().readFileAlloc(io, abs_file, allocator, Io.Limit.limited(1 << 20)) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            defer allocator.free(content);
            var imports = ImportIter{ .content = content };
            while (imports.next()) |target| {
                if (!std.mem.endsWith(u8, target, ".zig")) continue;
                const resolved = try resolveImport(allocator, rel_file, target);
                defer allocator.free(resolved);
                if (resolved.len <= module.dir.len or !std.mem.startsWith(u8, resolved, module.dir) or resolved[module.dir.len] != '/') continue;
                if (!std.mem.eql(u8, std.fs.path.basename(resolved), "persistence.zig")) continue;
                const msg = try std.fmt.allocPrint(allocator, "{s} must not import persistence.zig; use service.zig", .{base});
                defer allocator.free(msg);
                try appendFinding(allocator, out, "layer-persistence-import", module.name, "", "", rel_file, resolved, msg, true);
            }
        }
    }
}

fn scanShared(
    io: Io,
    allocator: std.mem.Allocator,
    options: Options,
    modules: []const Module,
    out: *std.ArrayList(Finding),
) !void {
    if (modules.len == 0) return;
    const abs_src = try std.fs.path.join(allocator, &.{ options.root, "src" });
    defer allocator.free(abs_src);
    var dir = Dir.cwd().openDir(io, abs_src, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const rel_file = try joinSlash(allocator, &.{ "src", entry.path });
        defer allocator.free(rel_file);
        if (moduleOfPath(modules, rel_file) != null) continue;
        if (isCompositionRoot(rel_file, options)) continue;
        const abs_file = try std.fs.path.join(allocator, &.{ options.root, rel_file });
        defer allocator.free(abs_file);
        const content = Dir.cwd().readFileAlloc(io, abs_file, allocator, Io.Limit.limited(1 << 20)) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        defer allocator.free(content);
        var imports = ImportIter{ .content = content };
        while (imports.next()) |target| {
            if (!std.mem.endsWith(u8, target, ".zig")) continue;
            const resolved = try resolveImport(allocator, rel_file, target);
            defer allocator.free(resolved);
            const dest_index = moduleOfPath(modules, resolved) orelse continue;
            const dest = &modules[dest_index];
            const within = resolved[dest.dir.len + 1 ..];
            if (isPublicFile(dest, within)) continue;
            const msg = try std.fmt.allocPrint(allocator, "shared file must use the public surface of '{s}', got '{s}'", .{ dest.name, within });
            defer allocator.free(msg);
            try appendFinding(allocator, out, "shared-private-file", dest.name, "", "", rel_file, resolved, msg, true);
        }
    }
}

fn isCompositionRoot(rel_file: []const u8, options: Options) bool {
    const patterns = if (options.composition_roots.len > 0) options.composition_roots else &default_composition_roots;
    for (patterns) |pattern| {
        if (globMatch(pattern, rel_file)) return true;
    }
    return false;
}

fn globMatch(pattern: []const u8, text: []const u8) bool {
    return globMatchAt(pattern, 0, text, 0);
}

fn globMatchAt(pattern: []const u8, p_start: usize, text: []const u8, t_start: usize) bool {
    var p = p_start;
    var t = t_start;
    while (p < pattern.len) {
        if (pattern[p] == '*') {
            if (p + 1 < pattern.len and pattern[p + 1] == '*') {
                var next = p + 2;
                while (next < pattern.len and pattern[next] == '*') next += 1;
                // Trailing `**` matches the rest of the path.
                if (next == pattern.len) return true;
                // `**/` also matches zero directories.
                if (pattern[next] == '/' and globMatchAt(pattern, next + 1, text, t)) return true;
                var k = t;
                while (k <= text.len) : (k += 1) {
                    if (globMatchAt(pattern, next, text, k)) return true;
                }
                return false;
            }
            var k = t;
            while (true) {
                if (globMatchAt(pattern, p + 1, text, k)) return true;
                if (k >= text.len or text[k] == '/') break;
                k += 1;
            }
            return false;
        }
        if (t >= text.len or pattern[p] != text[t]) return false;
        p += 1;
        t += 1;
    }
    return t == text.len;
}

fn scanEvents(io: Io, allocator: std.mem.Allocator, root: []const u8, modules: []const Module, out: *std.ArrayList(Finding)) !void {
    for (modules) |module| {
        if (module.publishes.len == 0 and module.listens.len == 0) continue;
        const seen_publishes = try allocator.alloc(bool, module.publishes.len);
        defer allocator.free(seen_publishes);
        @memset(seen_publishes, false);
        const seen_listens = try allocator.alloc(bool, module.listens.len);
        defer allocator.free(seen_listens);
        @memset(seen_listens, false);

        const abs_dir = try std.fs.path.join(allocator, &.{ root, module.dir });
        defer allocator.free(abs_dir);
        var dir = Dir.cwd().openDir(io, abs_dir, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var walker = try dir.walk(allocator);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
            const rel_file = try joinSlash(allocator, &.{ module.dir, entry.path });
            defer allocator.free(rel_file);
            if (nestedModule(modules, module.dir, rel_file)) continue;
            const abs_file = try std.fs.path.join(allocator, &.{ root, rel_file });
            defer allocator.free(abs_file);
            const content = Dir.cwd().readFileAlloc(io, abs_file, allocator, Io.Limit.limited(1 << 20)) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            defer allocator.free(content);

            // Typed `eventBus(T)` use.
            var search: usize = 0;
            while (nextCodeMarker(content, "eventBus", search)) |at| {
                const after_name = at + "eventBus".len;
                search = after_name;
                if (at > 0 and isIdentChar(content[at - 1])) continue;
                if (after_name < content.len and isIdentChar(content[after_name])) continue;
                const open = skipTrivia(content, after_name);
                if (open >= content.len or content[open] != '(') continue;
                const event = typeArg(content, open + 1) orelse continue;
                const publishes = busUses(content, open + 1, ".publish(");
                const listens = busUses(content, open + 1, ".subscribe(");
                if (publishes) {
                    if (!markDeclared(module.publishes, seen_publishes, event)) {
                        const msg = try std.fmt.allocPrint(allocator, "module '{s}' publishes '{s}' but publishes does not list it", .{ module.name, event });
                        defer allocator.free(msg);
                        try appendFinding(allocator, out, "event-undeclared", module.name, "", "", rel_file, event, msg, true);
                    }
                }
                if (listens) {
                    if (!markDeclared(module.listens, seen_listens, event)) {
                        const msg = try std.fmt.allocPrint(allocator, "module '{s}' listens to '{s}' but listens does not list it", .{ module.name, event });
                        defer allocator.free(msg);
                        try appendFinding(allocator, out, "event-undeclared", module.name, "", "", rel_file, event, msg, true);
                    }
                }
            }

            // String-event convention: `publish("event_name", ...)` / `subscribe("event_name", ...)`.
            var publish_pos: usize = 0;
            while (nextStringEventCall(content, "publish", &publish_pos)) |event| {
                if (markDeclared(module.publishes, seen_publishes, event)) continue;
                const msg = try std.fmt.allocPrint(allocator, "module '{s}' publishes '{s}' but publishes does not list it", .{ module.name, event });
                defer allocator.free(msg);
                try appendFinding(allocator, out, "event-undeclared", module.name, "", "", rel_file, event, msg, true);
            }
            var subscribe_pos: usize = 0;
            while (nextStringEventCall(content, "subscribe", &subscribe_pos)) |event| {
                if (markDeclared(module.listens, seen_listens, event)) continue;
                const msg = try std.fmt.allocPrint(allocator, "module '{s}' listens to '{s}' but listens does not list it", .{ module.name, event });
                defer allocator.free(msg);
                try appendFinding(allocator, out, "event-undeclared", module.name, "", "", rel_file, event, msg, true);
            }
        }

        for (module.publishes, 0..) |event, i| {
            if (seen_publishes[i]) continue;
            const msg = try allocator.print("module '{s}' declares publishes '{s}' but no publish use was found", .{ module.name, event });
            defer allocator.free(msg);
            try appendFinding(allocator, out, "event-declared-unused", module.name, "", "", module.file, event, msg, false);
        }
        for (module.listens, 0..) |event, i| {
            if (seen_listens[i]) continue;
            const msg = try allocator.print("module '{s}' declares listens '{s}' but no subscribe use was found", .{ module.name, event });
            defer allocator.free(msg);
            try appendFinding(allocator, out, "event-declared-unused", module.name, "", "", module.file, event, msg, false);
        }
    }
}

fn markDeclared(declared: []const []const u8, seen: []bool, event: []const u8) bool {
    for (declared, 0..) |name, i| {
        if (std.mem.eql(u8, name, event)) {
            seen[i] = true;
            return true;
        }
    }
    return false;
}

/// Next `publish("event", …)` / `subscribe("event", …)` call in code (comments
/// and string literals are skipped). `pos` advances past the event literal.
fn nextStringEventCall(content: []const u8, method: []const u8, pos: *usize) ?[]const u8 {
    while (nextCodeMarker(content, method, pos.*)) |at| {
        pos.* = at + method.len;
        if (at > 0 and isIdentChar(content[at - 1])) continue;
        if (pos.* < content.len and isIdentChar(content[pos.*])) continue;
        var j = skipTrivia(content, pos.*);
        if (j >= content.len or content[j] != '(') continue;
        j = skipTrivia(content, j + 1);
        if (j >= content.len or content[j] != '"') continue;
        const event = stringAt(content, j) orelse continue;
        pos.* = j + 1 + event.len + 1;
        return event;
    }
    return null;
}

/// True when `needle` appears in code after this `eventBus(...)` and before
/// the next `eventBus` site. A file that both publishes and subscribes is
/// attributed per bus, not as a whole-file flag applied to every event type.
fn busUses(content: []const u8, start: usize, needle: []const u8) bool {
    const end = nextCodeMarker(content, "eventBus", start) orelse content.len;
    return nextCodeMarker(content[0..end], needle, start) != null;
}

fn scanOwns(io: Io, allocator: std.mem.Allocator, root: []const u8, modules: []const Module, out: *std.ArrayList(Finding)) !void {
    for (modules) |module| {
        var declared = false;
        for (module.domains) |domain| {
            if (domain.owns.len > 0) declared = true;
        }
        if (!declared) continue;
        const abs_dir = try std.fs.path.join(allocator, &.{ root, module.dir });
        defer allocator.free(abs_dir);
        var dir = Dir.cwd().openDir(io, abs_dir, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var walker = try dir.walk(allocator);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
            const owner = ownerOf(module.domains, entry.path) orelse continue;
            const rel_file = try joinSlash(allocator, &.{ module.dir, entry.path });
            defer allocator.free(rel_file);
            const abs_file = try std.fs.path.join(allocator, &.{ root, rel_file });
            defer allocator.free(abs_file);
            const content = Dir.cwd().readFileAlloc(io, abs_file, allocator, Io.Limit.limited(1 << 20)) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            defer allocator.free(content);
            try checkOwnedSqlTableNames(allocator, module, owner, rel_file, content, out);
            try checkOwnedSchemaCalls(allocator, module, owner, rel_file, content, out);
        }
    }
}

/// Scans a file starting at `start`, skipping comments and string/char literals.
/// Returns the next index where `marker` appears as code, or null.
fn nextCodeMarker(content: []const u8, marker: []const u8, start: usize) ?usize {
    var i = start;
    while (i < content.len) {
        if (content[i] == '/' and i + 1 < content.len and content[i + 1] == '/') {
            i += 2;
            while (i < content.len and content[i] != '\n') : (i += 1) {}
            continue;
        }
        if (content[i] == '/' and i + 1 < content.len and content[i + 1] == '*') {
            i = skipBlockComment(content, i) orelse return null;
            continue;
        }
        if (content[i] == '\\' and i + 1 < content.len and content[i + 1] == '\\') {
            i += 2;
            while (i < content.len and content[i] != '\n') : (i += 1) {}
            continue;
        }
        if (content[i] == '"' or content[i] == '\'') {
            const end = skipQuoted(content, i) orelse return null;
            i = end;
            continue;
        }
        if (std.mem.startsWith(u8, content[i..], marker)) return i;
        i += 1;
    }
    return null;
}

fn skipQuoted(content: []const u8, open: usize) ?usize {
    const quote = content[open];
    var i = open + 1;
    while (i < content.len) {
        if (content[i] == '\\') {
            i += 2;
            continue;
        }
        if (content[i] == quote) return i + 1;
        i += 1;
    }
    return null;
}

/// Skip a `/* ... */` block comment, supporting nesting. Returns the index just
/// after the closing `*/`, or null when the comment is unterminated.
fn skipBlockComment(content: []const u8, start: usize) ?usize {
    var i = start + 2;
    var depth: usize = 1;
    while (i + 1 < content.len) {
        if (content[i] == '/' and content[i + 1] == '*') {
            depth += 1;
            i += 2;
            continue;
        }
        if (content[i] == '*' and content[i + 1] == '/') {
            depth -= 1;
            i += 2;
            if (depth == 0) return i;
            continue;
        }
        i += 1;
    }
    return null;
}

fn stringAt(content: []const u8, quote_open: usize) ?[]const u8 {
    if (quote_open >= content.len or content[quote_open] != '"') return null;
    var i = quote_open + 1;
    const start = i;
    while (i < content.len) {
        if (content[i] == '\\') {
            i += 2;
            continue;
        }
        if (content[i] == '"') return content[start..i];
        i += 1;
    }
    return null;
}

fn sqlTableNameAfter(content: []const u8, at: usize) ?[]const u8 {
    const marker = "sql_table_name";
    if (at > 0 and (isIdentChar(content[at - 1]) or content[at - 1] == '.')) return null;
    const after_marker = at + marker.len;
    if (after_marker < content.len and isIdentChar(content[after_marker])) return null;
    var i = skipTrivia(content, after_marker);
    if (i < content.len and content[i] == ':') {
        i += 1;
        while (i < content.len and content[i] != '=' and content[i] != ';') : (i += 1) {}
    }
    i = skipTrivia(content, i);
    if (i >= content.len or content[i] != '=') return null;
    i = skipTrivia(content, i + 1);
    return stringAt(content, i);
}

fn checkOwnedSqlTableNames(
    allocator: std.mem.Allocator,
    module: Module,
    owner: usize,
    rel_file: []const u8,
    content: []const u8,
    out: *std.ArrayList(Finding),
) !void {
    var search: usize = 0;
    while (nextCodeMarker(content, "sql_table_name", search)) |at| {
        search = at + "sql_table_name".len;
        const table = sqlTableNameAfter(content, at) orelse continue;
        try reportUnownedTable(allocator, module, owner, rel_file, table, out);
    }
}

fn checkOwnedSchemaCalls(
    allocator: std.mem.Allocator,
    module: Module,
    owner: usize,
    rel_file: []const u8,
    content: []const u8,
    out: *std.ArrayList(Finding),
) !void {
    var search: usize = 0;
    while (nextCodeMarker(content, "Schema", search)) |at| {
        search = at + "Schema".len;
        if (at > 0 and isIdentChar(content[at - 1])) continue;
        const after_marker = at + "Schema".len;
        if (after_marker < content.len and isIdentChar(content[after_marker])) continue;
        var i = skipTrivia(content, after_marker);
        if (i >= content.len or content[i] != '(') continue;
        i = skipTrivia(content, i + 1);
        const table = stringAt(content, i) orelse continue;
        try reportUnownedTable(allocator, module, owner, rel_file, table, out);
    }
}

fn reportUnownedTable(
    allocator: std.mem.Allocator,
    module: Module,
    owner: usize,
    rel_file: []const u8,
    table: []const u8,
    out: *std.ArrayList(Finding),
) !void {
    if (contains(module.domains[owner].owns, table)) return;
    const msg = try allocator.print(
        "schema '{s}' is not owned by subdomain '{s}'; add '{s}' to subdomain owns or move the query into the owning subdomain",
        .{ table, module.domains[owner].name, table },
    );
    defer allocator.free(msg);
    try appendFinding(allocator, out, "schema-unowned", module.name, module.domains[owner].name, "", rel_file, table, msg, true);
}

fn isSubdomainPublicFile(module: *const Module, within: []const u8) bool {
    if (domainPublicFile(module, within) != null) return true;
    const index = ownerOf(module.domains, within) orelse return false;
    const domain = module.domains[index];
    if (within.len <= domain.path.len) return false;
    const in_domain = within[domain.path.len + 1 ..];
    if (staysInsideModule(in_domain)) return false;
    for (domain.interfaces) |iface| {
        if (contains(iface.files, in_domain)) return true;
    }
    return false;
}

fn publicSurface(allocator: std.mem.Allocator, module: *const Module) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var seen = std.ArrayList([]const u8).empty;
    defer seen.deinit(allocator);
    const include_default = !module.public_replace or module.public.len == 0;
    if (include_default) {
        for (default_public) |name| {
            try appendSurfaceName(allocator, &out, &seen, name);
        }
    }
    for (module.public) |name| {
        try appendSurfaceName(allocator, &out, &seen, name);
    }
    return out.toOwnedSlice(allocator);
}

fn appendSurfaceName(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    seen: *std.ArrayList([]const u8),
    name: []const u8,
) !void {
    if (staysInsideModule(name)) return;
    if (contains(seen.items, name)) return;
    try seen.append(allocator, name);
    if (out.items.len > 0) try out.appendSlice(allocator, ", ");
    try out.appendSlice(allocator, name);
}

fn isPublicFile(module: *const Module, within: []const u8) bool {
    if (staysInsideModule(within)) return false;
    if (module.public_replace and module.public.len > 0) return contains(module.public, within);
    if (contains(module.public, within)) return true;
    for (default_public) |name| {
        if (std.mem.eql(u8, name, within)) return true;
    }
    return false;
}

fn nestedModule(modules: []const Module, parent_dir: []const u8, rel_file: []const u8) bool {
    const owner = moduleOfPath(modules, rel_file) orelse return false;
    return !std.mem.eql(u8, modules[owner].dir, parent_dir);
}

fn moduleOfPath(modules: []const Module, rel_file: []const u8) ?usize {
    var best: ?usize = null;
    var best_len: usize = 0;
    for (modules, 0..) |module, i| {
        if (rel_file.len <= module.dir.len) continue;
        if (!std.mem.startsWith(u8, rel_file, module.dir)) continue;
        if (rel_file[module.dir.len] != '/') continue;
        if (module.dir.len >= best_len) {
            best = i;
            best_len = module.dir.len;
        }
    }
    return best;
}

fn ownerOf(domains: []const Domain, rel_path: []const u8) ?usize {
    var best: ?usize = null;
    var best_len: usize = 0;
    for (domains, 0..) |domain, i| {
        if (domain.path.len == 0) continue;
        if (rel_path.len <= domain.path.len) continue;
        if (!std.mem.startsWith(u8, rel_path, domain.path)) continue;
        if (rel_path[domain.path.len] != '/') continue;
        if (domain.path.len >= best_len) {
            best = i;
            best_len = domain.path.len;
        }
    }
    return best;
}

const ImportIter = struct {
    content: []const u8,
    pos: usize = 0,

    fn next(self: *ImportIter) ?[]const u8 {
        var import_pos = self.pos;
        const import_hit = nextImportLiteral(self.content, &import_pos);
        var embed_pos = self.pos;
        const embed_hit = nextEmbedLiteral(self.content, &embed_pos);
        if (import_hit == null and embed_hit == null) return null;
        const hit = if (import_hit == null)
            embed_hit.?
        else if (embed_hit == null)
            import_hit.?
        else if (import_hit.?.at <= embed_hit.?.at)
            import_hit.?
        else
            embed_hit.?;
        self.pos = hit.after;
        return hit.path;
    }
};

pub const ImportLiteralHit = struct {
    path: []const u8,
    at: usize,
    /// Index just after the closing quote of the path.
    after: usize,
};

/// Next literal `@import` path. Spaces, newlines, and comments may sit between
/// `@import`, `(`, and the string. Only code positions are matched: `@import`
/// text inside line/block comments, string literals, or multiline `\\` strings
/// is ignored. `pos` advances past the match.
pub fn nextImportLiteral(content: []const u8, pos: *usize) ?ImportLiteralHit {
    return nextBuiltinLiteral(content, "@import", pos);
}

/// Same scan for `@embedFile`.
pub fn nextEmbedLiteral(content: []const u8, pos: *usize) ?ImportLiteralHit {
    return nextBuiltinLiteral(content, "@embedFile", pos);
}

fn nextBuiltinLiteral(content: []const u8, builtin: []const u8, pos: *usize) ?ImportLiteralHit {
    var i = pos.*;
    while (i < content.len) {
        const c = content[i];
        if (c == '/' and i + 1 < content.len and content[i + 1] == '/') {
            i += 2;
            while (i < content.len and content[i] != '\n') : (i += 1) {}
            continue;
        }
        if (c == '/' and i + 1 < content.len and content[i + 1] == '*') {
            i = skipBlockComment(content, i) orelse break;
            continue;
        }
        if (c == '\\' and i + 1 < content.len and content[i + 1] == '\\') {
            i += 2;
            while (i < content.len and content[i] != '\n') : (i += 1) {}
            continue;
        }
        if (c == '"' or c == '\'') {
            i = skipQuoted(content, i) orelse break;
            continue;
        }
        if (std.mem.startsWith(u8, content[i..], builtin)) {
            const at = i;
            const after_builtin = at + builtin.len;
            if ((at == 0 or !isIdentChar(content[at - 1])) and
                (after_builtin >= content.len or !isIdentChar(content[after_builtin])))
            {
                var j = skipTrivia(content, after_builtin);
                if (j < content.len and content[j] == '(') {
                    j = skipTrivia(content, j + 1);
                    if (j < content.len and content[j] == '"') {
                        const start = j + 1;
                        var k = start;
                        while (k < content.len) : (k += 1) {
                            if (content[k] == '\\') {
                                k += 1;
                                continue;
                            }
                            if (content[k] == '"') {
                                const after = k + 1;
                                pos.* = after;
                                return .{ .path = content[start..k], .at = at, .after = after };
                            }
                        }
                        pos.* = content.len;
                        return null;
                    }
                }
            }
            i = after_builtin;
            continue;
        }
        i += 1;
    }
    pos.* = content.len;
    return null;
}

fn skipTrivia(content: []const u8, start: usize) usize {
    var i = start;
    while (i < content.len) {
        if (isImportSpace(content[i])) {
            i += 1;
            continue;
        }
        if (content[i] == '/' and i + 1 < content.len and content[i + 1] == '/') {
            i += 2;
            while (i < content.len and content[i] != '\n') i += 1;
            continue;
        }
        if (content[i] == '/' and i + 1 < content.len and content[i + 1] == '*') {
            i = skipBlockComment(content, i) orelse content.len;
            continue;
        }
        break;
    }
    return i;
}

fn isImportSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

fn resolveImport(allocator: std.mem.Allocator, from_file: []const u8, target: []const u8) ![]u8 {
    const from_dir = std.fs.path.dirname(from_file) orelse "";
    var parts = std.ArrayList([]const u8).empty;
    defer parts.deinit(allocator);
    var dir_it = std.mem.splitScalar(u8, from_dir, '/');
    while (dir_it.next()) |part| {
        if (part.len > 0) try parts.append(allocator, part);
    }
    var tar_it = std.mem.splitScalar(u8, target, '/');
    while (tar_it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len > 0) _ = parts.pop();
            continue;
        }
        try parts.append(allocator, part);
    }
    return joinSlash(allocator, parts.items);
}

fn joinSlash(allocator: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    for (parts, 0..) |part, i| {
        if (part.len == 0) continue;
        if (out.items.len > 0) try out.append(allocator, '/');
        _ = i;
        try out.appendSlice(allocator, part);
    }
    for (out.items) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    return out.toOwnedSlice(allocator);
}

fn safePath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/' or path[0] == '\\') return false;
    for (path) |c| {
        if (c == '\\' or c == ':' or c == 0) return false;
    }
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

fn domainCyclePath(allocator: std.mem.Allocator, domains: []const Domain) !?[]u8 {
    if (domains.len == 0) return null;
    const visited = try allocator.alloc(bool, domains.len);
    defer allocator.free(visited);
    var stack = std.ArrayList(usize).empty;
    defer stack.deinit(allocator);
    for (domains, 0..) |domain, from| {
        for (domain.allowed) |target| {
            const to = domainIndex(domains, target) orelse interfaceOwner(domains, target) orelse continue;
            if (to == from) continue;
            // An edge whose reverse exists is a reciprocal dependency. A cycle
            // is allowed only when every edge on it is reciprocal, so only
            // non-reciprocal edges can start a blocking cycle.
            if (allowsDomain(domains, to, from)) continue;
            @memset(visited, false);
            stack.clearRetainingCapacity();
            visited[to] = true;
            try stack.append(allocator, to);
            if (!try domainReachable(allocator, domains, to, from, visited, &stack)) continue;
            return try renderCycleFromEdge(allocator, domains, from, stack.items);
        }
    }
    return null;
}

fn domainReachable(
    allocator: std.mem.Allocator,
    domains: []const Domain,
    current: usize,
    goal: usize,
    visited: []bool,
    stack: *std.ArrayList(usize),
) !bool {
    if (current == goal) return true;
    for (domains[current].allowed) |target| {
        const next = domainIndex(domains, target) orelse interfaceOwner(domains, target) orelse continue;
        if (visited[next]) continue;
        visited[next] = true;
        try stack.append(allocator, next);
        if (try domainReachable(allocator, domains, next, goal, visited, stack)) return true;
        _ = stack.pop();
    }
    return false;
}

fn allowsDomain(domains: []const Domain, from: usize, dest: usize) bool {
    for (domains[from].allowed) |target| {
        const next = domainIndex(domains, target) orelse interfaceOwner(domains, target) orelse continue;
        if (next == dest) return true;
    }
    return false;
}

fn renderCycleFromEdge(
    allocator: std.mem.Allocator,
    domains: []const Domain,
    from: usize,
    cycle_nodes: []const usize,
) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, domains[from].name);
    for (cycle_nodes) |node| {
        try out.appendSlice(allocator, " -> ");
        try out.appendSlice(allocator, domains[node].name);
    }
    return out.toOwnedSlice(allocator);
}

fn domainIndex(domains: []const Domain, name: []const u8) ?usize {
    for (domains, 0..) |domain, i| {
        if (std.mem.eql(u8, domain.name, name)) return i;
    }
    return null;
}

fn interfaceOwner(domains: []const Domain, name: []const u8) ?usize {
    for (domains, 0..) |domain, i| {
        for (domain.interfaces) |iface| {
            if (std.mem.eql(u8, iface.name, name)) return i;
        }
    }
    return null;
}

fn findModule(modules: []const Module, name: []const u8) ?*const Module {
    for (modules) |*module| {
        if (std.mem.eql(u8, module.name, name)) return module;
    }
    return null;
}

fn contains(names: []const []const u8, needle: []const u8) bool {
    for (names) |name| {
        if (std.mem.eql(u8, name, needle)) return true;
    }
    return false;
}

fn literalAfter(src: []const u8, from: usize) ?[]const u8 {
    const q = std.mem.indexOfScalarPos(u8, src, from, '"') orelse return null;
    const end = std.mem.indexOfScalarPos(u8, src, q + 1, '"') orelse return null;
    return src[q + 1 .. end];
}

fn typeArg(src: []const u8, from: usize) ?[]const u8 {
    var i = from;
    while (i < src.len and (src[i] == ' ' or src[i] == '\t')) : (i += 1) {}
    const start = i;
    while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '_' or src[i] == '.')) : (i += 1) {}
    if (i == start) return null;
    const raw = src[start..i];
    if (std.mem.lastIndexOfScalar(u8, raw, '.')) |dot| return raw[dot + 1 ..];
    return raw;
}

fn freeList(allocator: std.mem.Allocator, list: []const []const u8) void {
    for (list) |item| allocator.free(item);
    allocator.free(list);
}

fn appendFinding(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(Finding),
    kind: []const u8,
    module: []const u8,
    from_domain: []const u8,
    to_domain: []const u8,
    file: []const u8,
    target: []const u8,
    message: []const u8,
    blocking: bool,
) !void {
    const owned_kind = try allocator.dupe(u8, kind);
    errdefer allocator.free(owned_kind);
    const owned_module = try allocator.dupe(u8, module);
    errdefer allocator.free(owned_module);
    const owned_from = try allocator.dupe(u8, from_domain);
    errdefer allocator.free(owned_from);
    const owned_to = try allocator.dupe(u8, to_domain);
    errdefer allocator.free(owned_to);
    const owned_file = try allocator.dupe(u8, file);
    errdefer allocator.free(owned_file);
    const owned_target = try allocator.dupe(u8, target);
    errdefer allocator.free(owned_target);
    const owned_message = try allocator.dupe(u8, message);
    errdefer allocator.free(owned_message);
    try out.append(allocator, .{
        .kind = owned_kind,
        .module = owned_module,
        .from_domain = owned_from,
        .to_domain = owned_to,
        .file = owned_file,
        .target = owned_target,
        .message = owned_message,
        .blocking = blocking,
    });
}

fn hasKind(findings: []const Finding, kind: []const u8) bool {
    for (findings) |finding| {
        if (std.mem.eql(u8, finding.kind, kind)) return true;
    }
    return false;
}

test "verify accepts a public import and rejects a private one" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/cart");
    try tmp.dir.createDirPath(io, "src/modules/order");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/module.zig", .data =
        \\pub const info = .{ .name = "cart", .dependencies = &.{} };
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/service.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/persistence.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/order/module.zig", .data =
        \\pub const info = .{ .name = "order", .dependencies = &.{"cart"} };
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/order/service.zig", .data =
        \\const cart = @import("../cart/service.zig");
        \\pub const n = cart.n;
        \\
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var report = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer report.deinit(allocator);
    try std.testing.expect(report.ok());

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/order/service.zig", .data =
        \\const cart = @import("../cart/persistence.zig");
        \\pub const n = cart.n;
        \\
    });
    var bad = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer bad.deinit(allocator);
    try std.testing.expect(!bad.ok());
    try std.testing.expect(hasKind(bad.findings, "module-private-file"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/root.zig", .data =
        \\pub const persistence = @import("persistence.zig");
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/order/service.zig", .data =
        \\const cart = @import("../cart/root.zig");
        \\pub const n = cart.persistence.n;
        \\
    });
    var barrel = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer barrel.deinit(allocator);
    try std.testing.expect(hasKind(barrel.findings, "module-private-file"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data =
        \\const cart = @import("modules/cart/persistence.zig");
        \\pub const n = cart.n;
        \\
    });
    try tmp.dir.createDirPath(io, "src/foundation");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/foundation/db.zig", .data =
        \\const cart = @import("../modules/cart/persistence.zig");
        \\pub const n = cart.n;
        \\
    });
    var shared = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer shared.deinit(allocator);
    try std.testing.expect(hasKind(shared.findings, "shared-private-file"));
    var main_only = false;
    for (shared.findings) |finding| {
        if (std.mem.eql(u8, finding.file, "src/main.zig")) main_only = true;
    }
    try std.testing.expect(!main_only);

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/order/service.zig", .data =
        \\const cart = @import("../cart/service.zig");
        \\pub const n = cart.n;
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/service.zig", .data =
        \\pub const Tx = @import("persistence.zig").Tx;
        \\pub const n = 1;
        \\
    });
    var tx_ok = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer tx_ok.deinit(allocator);
    try std.testing.expect(!hasKind(tx_ok.findings, "public-reexport-private"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/service.zig", .data =
        \\pub const persistence = @import("persistence.zig");
        \\pub const n = 1;
        \\
    });
    var leaked = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer leaked.deinit(allocator);
    try std.testing.expect(hasKind(leaked.findings, "public-reexport-private"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/service.zig", .data =
        \\const persistence = @import("persistence.zig");
        \\pub const store = persistence;
        \\pub const n = 1;
        \\
    });
    var aliased = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer aliased.deinit(allocator);
    try std.testing.expect(hasKind(aliased.findings, "public-reexport-private"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/service.zig", .data =
        \\const persistence = @import("persistence.zig");
        \\pub const Tx = persistence.Tx;
        \\pub const n = 1;
        \\
    });
    var tx_alias = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer tx_alias.deinit(allocator);
    try std.testing.expect(!hasKind(tx_alias.findings, "public-reexport-private"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/order/service.zig", .data =
        \\const cart = @import("../cart/persistence.zig");
        \\pub const n = cart.n;
        \\
    });
    var allowed_private = try verify(io, allocator, .{
        .root = path_buf[0..dir_len],
        .allow = &.{"order->cart"},
    });
    defer allowed_private.deinit(allocator);
    try std.testing.expect(hasKind(allowed_private.findings, "module-private-file"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/order/service.zig", .data =
        \\const cart = @import( "../cart/persistence.zig" );
        \\pub const n = cart.n;
        \\
    });
    var spaced = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer spaced.deinit(allocator);
    try std.testing.expect(hasKind(spaced.findings, "module-private-file"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/order/service.zig", .data =
        \\const cart = @import(
        \\    "../cart/persistence.zig",
        \\);
        \\pub const n = cart.n;
        \\
    });
    var multiline = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer multiline.deinit(allocator);
    try std.testing.expect(hasKind(multiline.findings, "module-private-file"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/order/service.zig", .data =
        \\const cart = @import("../cart/service.zig");
        \\pub const n = cart.n;
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/service.zig", .data =
        \\const persistence = @import( "persistence.zig" );
        \\pub const store = persistence;
        \\
    });
    var spaced_alias = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer spaced_alias.deinit(allocator);
    try std.testing.expect(hasKind(spaced_alias.findings, "public-reexport-private"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/service.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/order/service.zig", .data =
        \\const cart = @import ("../cart/persistence.zig");
        \\pub const n = cart.n;
        \\
    });
    var space_paren = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer space_paren.deinit(allocator);
    try std.testing.expect(hasKind(space_paren.findings, "module-private-file"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/order/service.zig", .data =
        \\const cart = @import
        \\("../cart/persistence.zig");
        \\pub const n = cart.n;
        \\
    });
    var nl_paren = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer nl_paren.deinit(allocator);
    try std.testing.expect(hasKind(nl_paren.findings, "module-private-file"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/order/service.zig", .data =
        \\const cart = @import // keep
        \\("../cart/persistence.zig");
        \\pub const n = cart.n;
        \\
    });
    var comment_paren = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer comment_paren.deinit(allocator);
    try std.testing.expect(hasKind(comment_paren.findings, "module-private-file"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/order/service.zig", .data =
        \\const cart = @import( // keep
        \\    "../cart/persistence.zig");
        \\pub const n = cart.n;
        \\
    });
    var comment_path = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer comment_path.deinit(allocator);
    try std.testing.expect(hasKind(comment_path.findings, "module-private-file"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/order/service.zig", .data =
        \\const cart = @import("../cart/service.zig");
        \\pub const n = cart.n;
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/service.zig", .data =
        \\const persistence = @import ("persistence.zig");
        \\pub const store = persistence;
        \\
    });
    var space_reexport = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer space_reexport.deinit(allocator);
    try std.testing.expect(hasKind(space_reexport.findings, "public-reexport-private"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/service.zig", .data =
        \\const persistence = @import(
        \\    "persistence.zig",
        \\);
        \\pub const store = persistence;
        \\
    });
    var multi_reexport = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer multi_reexport.deinit(allocator);
    try std.testing.expect(hasKind(multi_reexport.findings, "public-reexport-private"));
}

test "verify rejects api and model imports of persistence" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/cart");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/module.zig", .data =
        \\pub const info = .{ .name = "cart", .dependencies = &.{} };
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/persistence.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/service.zig", .data =
        \\const persistence = @import("persistence.zig");
        \\pub const n = persistence.n;
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/api.zig", .data =
        \\const service = @import("service.zig");
        \\pub const n = service.n;
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/model.zig", .data = "pub const n = 1;\n" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var ok_report = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer ok_report.deinit(allocator);
    try std.testing.expect(!hasKind(ok_report.findings, "layer-persistence-import"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/api.zig", .data =
        \\const persistence = @import("persistence.zig");
        \\pub const n = persistence.n;
        \\
    });
    var api_bad = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer api_bad.deinit(allocator);
    try std.testing.expect(hasKind(api_bad.findings, "layer-persistence-import"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/api.zig", .data =
        \\const service = @import("service.zig");
        \\pub const n = service.n;
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/model.zig", .data =
        \\const persistence = @import("persistence.zig");
        \\pub const n = persistence.n;
        \\
    });
    var model_bad = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer model_bad.deinit(allocator);
    try std.testing.expect(hasKind(model_bad.findings, "layer-persistence-import"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/model.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/test.zig", .data =
        \\const persistence = @import("persistence.zig");
        \\pub const n = persistence.n;
        \\
    });
    var test_ok = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer test_ok.deinit(allocator);
    try std.testing.expect(!hasKind(test_ok.findings, "layer-persistence-import"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/events.zig", .data =
        \\const persistence = @import("persistence.zig");
        \\pub const n = persistence.n;
        \\
    });
    var events_bad = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer events_bad.deinit(allocator);
    try std.testing.expect(hasKind(events_bad.findings, "layer-persistence-import"));
}

test "verify keeps persistence, root, and module off the public surface" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/cart");
    try tmp.dir.createDirPath(io, "src/modules/order");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/module.zig", .data =
        \\pub const info = .{ .name = "cart", .dependencies = &.{}, .public = &.{"persistence.zig"} };
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/persistence.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/service.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/order/module.zig", .data =
        \\pub const info = .{ .name = "order", .dependencies = &.{"cart"} };
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/order/service.zig", .data =
        \\const cart = @import("../cart/persistence.zig");
        \\pub const n = cart.n;
        \\
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var listed = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer listed.deinit(allocator);
    try std.testing.expect(hasKind(listed.findings, "public-surface-private"));
    try std.testing.expect(hasKind(listed.findings, "module-private-file"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/module.zig", .data =
        \\pub const info = .{ .name = "cart", .dependencies = &.{}, .public = &.{"root.zig"} };
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/root.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/order/service.zig", .data =
        \\const cart = @import("../cart/root.zig");
        \\pub const n = cart.n;
        \\
    });
    var root_listed = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer root_listed.deinit(allocator);
    try std.testing.expect(hasKind(root_listed.findings, "public-surface-private"));
    try std.testing.expect(hasKind(root_listed.findings, "module-private-file"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/module.zig", .data =
        \\const persist = @import("persistence.zig");
        \\pub const info = .{ .name = "cart", .dependencies = &.{}, .public = &.{"module.zig"} };
        \\pub const n = persist.n;
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/order/service.zig", .data =
        \\const cart = @import("../cart/module.zig");
        \\pub const n = cart.n;
        \\
    });
    var module_listed = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer module_listed.deinit(allocator);
    try std.testing.expect(hasKind(module_listed.findings, "public-surface-private"));
    try std.testing.expect(hasKind(module_listed.findings, "module-private-file"));
}

test "verify rejects a subdomain public list that names persistence" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/shop/catalog");
    try tmp.dir.createDirPath(io, "src/modules/shop/trade");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/module.zig", .data =
        \\pub const info = .{
        \\    .name = "shop",
        \\    .dependencies = &.{},
        \\    .domains = &.{
        \\        .{ .name = "catalog", .path = "catalog", .public = &.{"persistence.zig"} },
        \\        .{ .name = "trade", .path = "trade", .public = &.{"service.zig"}, .allowed = &.{"catalog"} },
        \\    },
        \\};
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/catalog/persistence.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/catalog/service.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/trade/service.zig", .data =
        \\const catalog = @import("../catalog/persistence.zig");
        \\pub const n = catalog.n;
        \\
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var report = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer report.deinit(allocator);
    try std.testing.expect(hasKind(report.findings, "public-surface-private"));
    try std.testing.expect(hasKind(report.findings, "domain-private-file"));
}

test "verify reports a duplicate module name" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/cart");
    try tmp.dir.createDirPath(io, "src/apps/cart");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cart/module.zig", .data =
        \\pub const info = .{ .name = "cart", .dependencies = &.{} };
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/cart/module.zig", .data =
        \\pub const info = .{ .name = "cart", .dependencies = &.{} };
        \\
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var report = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer report.deinit(allocator);
    try std.testing.expect(hasKind(report.findings, "duplicate-module-name"));
}

test "verify rejects unknown allow lists and a public module root reaching a private subdomain file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/shop/catalog");
    try tmp.dir.createDirPath(io, "src/modules/billing");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/module.zig", .data =
        \\pub const info = .{
        \\    .name = "shop",
        \\    .allowed_dependencies = &.{"ghost"},
        \\    .domains = &.{
        \\        .{ .name = "catalog", .path = "catalog", .public = &.{"service.zig"}, .allowed = &.{"ghost"} },
        \\    },
        \\};
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/service.zig", .data =
        \\const catalog = @import("catalog/persistence.zig");
        \\pub const n = catalog.n;
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/catalog/service.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/catalog/persistence.zig", .data = "pub const n = 2;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/billing/module.zig", .data =
        \\pub const info = .{ .name = "billing", .dependencies = &.{"shop"} };
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/billing/service.zig", .data =
        \\const shop = @import("../shop/service.zig");
        \\pub const n = shop.n;
        \\
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var report = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer report.deinit(allocator);
    try std.testing.expect(hasKind(report.findings, "allowed-dependency"));
    try std.testing.expect(hasKind(report.findings, "domain-decl-unreadable"));
    try std.testing.expect(hasKind(report.findings, "domain-private-file"));
}

test "verify discovers src/apps and keeps an allowed domain edge from waiving a private file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/apps/shop/catalog");
    try tmp.dir.createDirPath(io, "src/apps/shop/trade/order");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/shop/module.zig", .data =
        \\pub const info = .{
        \\    .name = "shop",
        \\    .domains = &.{
        \\        .{ .name = "catalog", .path = "catalog", .public = &.{"service.zig"}, .owns = &.{"products"} },
        \\        .{ .name = "trade.order", .path = "trade/order", .public = &.{"service.zig"}, .allowed = &.{"catalog.api"}, .owns = &.{"orders"},
        \\           .interfaces = &.{} },
        \\        .{ .name = "catalog-api-holder", .path = "holder", .public = &.{} },
        \\    },
        \\};
        \\
    });
    // The interface lives on catalog. Rewrite the declaration in the assertion tree below.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/shop/module.zig", .data =
        \\pub const info = .{
        \\    .name = "shop",
        \\    .domains = &.{
        \\        .{ .name = "catalog", .path = "catalog", .public = &.{"service.zig"}, .owns = &.{"products"},
        \\           .interfaces = &.{ .{ .name = "catalog.api", .files = &.{"api.zig"} } } },
        \\        .{ .name = "trade.order", .path = "trade/order", .public = &.{"service.zig"}, .allowed = &.{"catalog.api"}, .owns = &.{"orders"} },
        \\    },
        \\};
        \\
    });
    try tmp.dir.createDirPath(io, "src/apps/shop/holder");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/shop/catalog/service.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/shop/catalog/api.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/shop/catalog/persistence.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/shop/catalog/model.zig", .data =
        \\pub const Product = struct { pub const sql_table_name = "products"; };
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/shop/trade/order/model.zig", .data =
        \\pub const Order = struct { pub const sql_table_name = "orders"; };
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/shop/trade/order/service.zig", .data =
        \\const catalog = @import("../../catalog/api.zig");
        \\pub const n = catalog.n;
        \\
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var report = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer report.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), report.modules.len);
    try std.testing.expect(report.ok());

    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/shop/trade/order/service.zig", .data =
        \\const catalog = @import("../../catalog/persistence.zig");
        \\pub const n = catalog.n;
        \\
    });
    var bad = try verify(io, allocator, .{
        .root = path_buf[0..dir_len],
        .allow_domain = &.{"shop/trade.order->shop/catalog"},
    });
    defer bad.deinit(allocator);
    try std.testing.expect(hasKind(bad.findings, "domain-private-file"));
}

test "verify rejects an undeclared event and a duplicate schema owner" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/shop/catalog");
    try tmp.dir.createDirPath(io, "src/modules/shop/orders");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/module.zig", .data =
        \\pub const info = .{
        \\    .name = "shop",
        \\    .publishes = &.{"OrderCreated"},
        \\    .domains = &.{
        \\        .{ .name = "catalog", .path = "catalog", .owns = &.{"orders"} },
        \\        .{ .name = "orders", .path = "orders", .owns = &.{"orders"} },
        \\    },
        \\};
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/catalog/service.zig", .data =
        \\pub fn emit(ctx: anytype) !void {
        \\    const bus = try ctx.eventBus(PaymentCaptured);
        \\    try bus.publish(.{});
        \\}
        \\pub fn other(ctx: anytype) !void {
        \\    _ = try ctx.eventBus(OrderCreated);
        \\}
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/orders/model.zig", .data =
        \\pub const Order = Schema("orders", .{});
        \\
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var report = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer report.deinit(allocator);
    try std.testing.expect(hasKind(report.findings, "schema-owner-conflict"));
    try std.testing.expect(hasKind(report.findings, "event-undeclared"));
    var flagged_created = false;
    var flagged_captured = false;
    for (report.findings) |finding| {
        if (!std.mem.eql(u8, finding.kind, "event-undeclared")) continue;
        if (std.mem.eql(u8, finding.target, "OrderCreated")) flagged_created = true;
        if (std.mem.eql(u8, finding.target, "PaymentCaptured")) flagged_captured = true;
    }
    try std.testing.expect(flagged_captured);
    try std.testing.expect(!flagged_created);
}

test "leftover batch31: directory symlink modules are a blocking finding" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "hidden/secret_mod");
    try tmp.dir.writeFile(io, .{
        .sub_path = "hidden/secret_mod/persistence.zig",
        .data = "pub const x = 1;\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "hidden/secret_mod/api.zig",
        .data =
        \\const persistence = @import("persistence.zig");
        \\pub const y = persistence.x;
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "hidden/secret_mod/service.zig",
        .data = "pub const z = 1;\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "hidden/secret_mod/model.zig",
        .data = "pub const M = struct {};\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "hidden/secret_mod/module.zig",
        .data =
        \\pub const info = .{ .name = "secret_mod", .description = "x", .dependencies = &.{} };
        \\pub fn init() !void {}
        \\pub fn deinit() void {}
        \\
        ,
    });
    try tmp.dir.createDirPath(io, "src/modules");
    try tmp.dir.symLink(io, "../../hidden/secret_mod", "src/modules/secret_mod", .{ .is_directory = true });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var report = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer report.deinit(allocator);
    try std.testing.expect(!report.ok());
    try std.testing.expect(hasKind(report.findings, "module-symlink"));
}

test "verify accepts a nested aggregate directory and keeps its imports on the public surface" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/apps/shop/catalog");
    try tmp.dir.createDirPath(io, "src/apps/shop/trade/order");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/shop/module.zig", .data =
        \\pub const info = .{
        \\    .name = "shop",
        \\    .aggregate = &.{"trade"},
        \\    .domains = &.{
        \\        .{ .name = "catalog", .path = "catalog", .public = &.{"service.zig"} },
        \\        .{ .name = "trade.order", .path = "trade/order", .public = &.{"service.zig"} },
        \\    },
        \\};
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/shop/catalog/service.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/shop/catalog/persistence.zig", .data = "pub const n = 2;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/shop/trade/order/service.zig", .data = "pub const n = 3;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/shop/trade/order/persistence.zig", .data = "pub const n = 4;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/shop/trade/service.zig", .data =
        \\const order = @import("order/service.zig");
        \\pub const n = order.n;
        \\
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var ok = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer ok.deinit(allocator);
    try std.testing.expect(ok.ok());

    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/shop/trade/service.zig", .data =
        \\const order = @import("order/persistence.zig");
        \\pub const n = order.n;
        \\
    });
    var private = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer private.deinit(allocator);
    try std.testing.expect(hasKind(private.findings, "domain-private-file"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/shop/trade/service.zig", .data =
        \\const order = @import("order/service.zig");
        \\pub const n = order.n;
        \\
    });
    try tmp.dir.createDirPath(io, "src/apps/shop/trade/misc");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/shop/trade/misc/x.zig", .data = "pub const n = 5;\n" });
    var undeclared = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer undeclared.deinit(allocator);
    try std.testing.expect(hasKind(undeclared.findings, "undeclared-domain-dir"));

    try tmp.dir.deleteFile(io, "src/apps/shop/trade/misc/x.zig");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/shop/trade/order/service.zig", .data =
        \\const trade = @import("../service.zig");
        \\pub const n = trade.n;
        \\
    });
    var upward = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer upward.deinit(allocator);
    try std.testing.expect(hasKind(upward.findings, "domain-imports-aggregate"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/shop/module.zig", .data =
        \\pub const info = .{
        \\    .name = "shop",
        \\    .domains = &.{
        \\        .{ .name = "catalog", .path = "catalog", .public = &.{"service.zig"} },
        \\        .{ .name = "trade.order", .path = "trade/order", .public = &.{"service.zig"} },
        \\    },
        \\};
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/apps/shop/trade/order/service.zig", .data = "pub const n = 3;\n" });
    var missing = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer missing.deinit(allocator);
    try std.testing.expect(hasKind(missing.findings, "undeclared-domain-dir"));
}

test "domainFilePublic checks all allowed interfaces and domain+interface combinations without early exit" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src/modules/shop/catalog");
    try tmp.dir.createDirPath(io, "src/modules/shop/orders");
    try tmp.dir.createDirPath(io, "src/modules/shop/billing");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/module.zig", .data =
        \\pub const info = .{
        \\    .name = "shop",
        \\    .domains = &.{
        \\        .{
        \\            .name = "catalog",
        \\            .path = "catalog",
        \\            .public = &.{"service.zig"},
        \\            .interfaces = &.{
        \\                .{ .name = "catalog.read", .files = &.{"query.zig"} },
        \\                .{ .name = "catalog.write", .files = &.{"command.zig"} },
        \\            },
        \\        },
        \\        .{
        \\            .name = "orders",
        \\            .path = "orders",
        \\            .public = &.{"service.zig"},
        \\            .allowed = &.{ "catalog.read", "catalog.write" },
        \\        },
        \\        .{
        \\            .name = "billing",
        \\            .path = "billing",
        \\            .public = &.{"service.zig"},
        \\            .allowed = &.{ "catalog", "catalog.write" },
        \\        },
        \\    },
        \\};
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/catalog/service.zig", .data = "pub const s = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/catalog/query.zig", .data = "pub const q = 2;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/catalog/command.zig", .data = "pub const c = 3;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/catalog/internal.zig", .data = "pub const i = 4;\n" });

    // `orders` uses the SECOND declared interface (`catalog.write` -> `command.zig`)
    // alongside the first (`catalog.read` -> `query.zig`). Previously `domainFilePublic`
    // returned `contains(iface_0.files, "command.zig")` == false on the first match!
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/orders/service.zig", .data =
        \\const q = @import("../catalog/query.zig");
        \\const c = @import("../catalog/command.zig");
        \\pub const n = q.q + c.c;
        \\
    });
    // `billing` allows both `catalog` (`service.zig`) and `catalog.write` (`command.zig`).
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/billing/service.zig", .data =
        \\const s = @import("../catalog/service.zig");
        \\const c = @import("../catalog/command.zig");
        \\pub const n = s.s + c.c;
        \\
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var ok_report = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer ok_report.deinit(allocator);
    try std.testing.expect(ok_report.ok());

    // Importing an unexposed file (`internal.zig`) must still be rejected.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/orders/service.zig", .data =
        \\const bad = @import("../catalog/internal.zig");
        \\pub const n = bad.i;
        \\
    });
    var bad_report = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer bad_report.deinit(allocator);
    try std.testing.expect(!bad_report.ok());
    try std.testing.expect(hasKind(bad_report.findings, "domain-import-not-allowed") or hasKind(bad_report.findings, "domain-private-file"));
}

test "doctor flags a symlinked module nested below a group directory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "hidden/secret_mod");
    try tmp.dir.writeFile(io, .{
        .sub_path = "hidden/secret_mod/module.zig",
        .data = "pub const info = .{ .name = \"secret_mod\", .description = \"x\", .dependencies = &.{} };\n",
    });
    try tmp.dir.createDirPath(io, "src/modules/group");
    try tmp.dir.symLink(io, "../../../hidden/secret_mod", "src/modules/group/secret_mod", .{ .is_directory = true });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var report = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer report.deinit(allocator);
    try std.testing.expect(!report.ok());
    try std.testing.expect(hasKind(report.findings, "module-symlink"));
}

test "verify owns scans only declarations, not aliases, member access, or comments" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/demo/kernel");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/module.zig", .data =
        \\pub const info = .{
        \\    .name = "demo",
        \\    .domains = &.{
        \\        .{ .name = "kernel", .path = "kernel", .public = &.{"model.zig"}, .owns = &.{ "demo_pending", "demo_commission" } },
        \\    },
        \\};
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/kernel/model.zig", .data =
        \\pub const DemoPending = struct {
        \\    pub const sql_table_name: []const u8 = "demo_pending";
        \\    pub const table_name = sql_table_name;
        \\    pub const json_names = [_]struct { db: []const u8, json: []const u8 }{
        \\        .{ .db = "id", .json = "id" },
        \\    };
        \\    id: ?i64 = null,
        \\};
        \\// sql_table_name = "comment_table";
        \\// Schema("comment_schema", .{});
        \\pub const DemoCommission = struct {
        \\    pub const sql_table_name = "demo_commission";
        \\    period: []const u8 = "";
        \\};
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/kernel/persistence.zig", .data =
        \\pub fn upsertSql(comptime T: type) []const u8 {
        \\    // sql_table_name = "sql_comment_table";
        \\    return "INSERT INTO " ++ T.sql_table_name ++ " (id) VALUES ($1)";
        \\}
        \\
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var ok = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer ok.deinit(allocator);
    try std.testing.expect(ok.ok());
    try std.testing.expect(!hasKind(ok.findings, "schema-unowned"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/kernel/model.zig", .data =
        \\pub const DemoPending = struct { pub const sql_table_name: []const u8 = "demo_pending"; };
        \\pub const Extra = struct { pub const sql_table_name: []const u8 = "unowned_table"; };
        \\pub const Other = Schema("unowned_schema", .{});
        \\
    });
    var bad = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer bad.deinit(allocator);
    var saw_table = false;
    var saw_schema = false;
    for (bad.findings) |finding| {
        if (!std.mem.eql(u8, finding.kind, "schema-unowned")) continue;
        if (std.mem.eql(u8, finding.target, "unowned_table")) saw_table = true;
        if (std.mem.eql(u8, finding.target, "unowned_schema")) saw_schema = true;
    }
    try std.testing.expect(saw_table);
    try std.testing.expect(saw_schema);
}

test "verify treats bootstrap/wiring/composition files and configured globs as composition roots" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/demo");
    try tmp.dir.createDirPath(io, "src/bootstrap");
    try tmp.dir.createDirPath(io, "src/foundation");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/module.zig", .data =
        \\pub const info = .{ .name = "demo", .dependencies = &.{} };
        \\pub const model = @import("model.zig");
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/model.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/bootstrap/wire.zig", .data =
        \\const demo = @import("../modules/demo/module.zig");
        \\pub const n = demo.model.n;
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/foundation/db.zig", .data =
        \\const demo = @import("../modules/demo/module.zig");
        \\pub const n = demo.model.n;
        \\
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var report = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer report.deinit(allocator);
    var flagged_bootstrap = false;
    var flagged_foundation = false;
    for (report.findings) |finding| {
        if (!std.mem.eql(u8, finding.kind, "shared-private-file")) continue;
        if (std.mem.eql(u8, finding.file, "src/bootstrap/wire.zig")) flagged_bootstrap = true;
        if (std.mem.eql(u8, finding.file, "src/foundation/db.zig")) flagged_foundation = true;
    }
    try std.testing.expect(!flagged_bootstrap);
    try std.testing.expect(flagged_foundation);

    var configured = try verify(io, allocator, .{
        .root = path_buf[0..dir_len],
        .composition_roots = &.{ "src/bootstrap/**", "src/foundation/**" },
    });
    defer configured.deinit(allocator);
    try std.testing.expect(configured.ok());
}

test "composition-root globs support ** across zero or more directories" {
    try std.testing.expect(globMatch("src/*.zig", "src/main.zig"));
    try std.testing.expect(!globMatch("src/*.zig", "src/nested/main.zig"));
    try std.testing.expect(globMatch("src/**/wire.zig", "src/wire.zig"));
    try std.testing.expect(globMatch("src/**/wire.zig", "src/bootstrap/wire.zig"));
    try std.testing.expect(globMatch("src/**/wire.zig", "src/a/b/wire.zig"));
    try std.testing.expect(globMatch("src/bootstrap/**", "src/bootstrap/wire.zig"));
    try std.testing.expect(!globMatch("src/bootstrap/**", "src/foundation/wire.zig"));
    try std.testing.expect(!safePath("../outside.zig"));
    try std.testing.expect(!safePath("nested\\outside.zig"));
}

test "verify lets service_* and test files import persistence" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/demo");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/module.zig", .data =
        \\pub const info = .{ .name = "demo", .dependencies = &.{} };
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/persistence.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/service.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/service_split.zig", .data =
        \\const p = @import("persistence.zig");
        \\pub const n = p.n;
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/service_split_test.zig", .data =
        \\const p = @import("persistence.zig");
        \\pub const n = p.n;
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/api.zig", .data =
        \\const p = @import("persistence.zig");
        \\pub const n = p.n;
        \\
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var report = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer report.deinit(allocator);
    var flagged = std.ArrayList([]const u8).empty;
    defer flagged.deinit(allocator);
    for (report.findings) |finding| {
        if (std.mem.eql(u8, finding.kind, "layer-persistence-import")) try flagged.append(allocator, finding.file);
    }
    try std.testing.expectEqual(@as(usize, 1), flagged.items.len);
    try std.testing.expect(std.mem.eql(u8, flagged.items[0], "src/modules/demo/api.zig"));
}

test "verify extends the default public surface, allows public re-export of subdomain public, and reports the real surface" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/demo/kernel");
    try tmp.dir.createDirPath(io, "src/modules/consumer");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/module.zig", .data =
        \\pub const info = .{
        \\    .name = "demo",
        \\    .domains = &.{
        \\        .{ .name = "kernel", .path = "kernel", .public = &.{"types.zig"} },
        \\    },
        \\};
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/kernel/types.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/service.zig", .data =
        \\pub const types = @import("kernel/types.zig");
        \\pub const n = types.n;
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/api.zig", .data =
        \\const service = @import("service.zig");
        \\pub const n = service.n;
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/model.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/events.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/consumer/module.zig", .data =
        \\pub const info = .{ .name = "consumer", .dependencies = &.{"demo"} };
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/consumer/service.zig", .data =
        \\const api = @import("../demo/api.zig");
        \\const model = @import("../demo/model.zig");
        \\const types = @import("../demo/kernel/types.zig");
        \\pub const n = api.n + model.n + types.n;
        \\
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);

    var first = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer first.deinit(allocator);
    try std.testing.expect(!hasKind(first.findings, "public-reexport-private"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/module.zig", .data =
        \\pub const info = .{
        \\    .name = "demo",
        \\    .public = &.{ "service.zig", "kernel/types.zig" },
        \\    .domains = &.{
        \\        .{ .name = "kernel", .path = "kernel", .public = &.{"types.zig"} },
        \\    },
        \\};
        \\
    });
    var extended = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer extended.deinit(allocator);
    try std.testing.expect(extended.ok());

    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/module.zig", .data =
        \\pub const info = .{
        \\    .name = "demo",
        \\    .public = &.{"service.zig"},
        \\    .public_mode = .replace,
        \\    .domains = &.{
        \\        .{ .name = "kernel", .path = "kernel", .public = &.{"types.zig"} },
        \\    },
        \\};
        \\
    });
    var replaced = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer replaced.deinit(allocator);
    var saw_surface = false;
    for (replaced.findings) |finding| {
        if (!std.mem.eql(u8, finding.kind, "module-private-file")) continue;
        if (std.mem.indexOf(u8, finding.message, "public surface: service.zig") != null and
            std.mem.indexOf(u8, finding.message, "model.zig/events.zig") == null) saw_surface = true;
    }
    try std.testing.expect(saw_surface);
}

test "verify reports missing or duplicate public declarations" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/demo/kernel");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/module.zig", .data =
        \\pub const info = .{
        \\    .name = "demo",
        \\    .public = &.{ "service.zig", "service.zig", "ghost.zig" },
        \\    .domains = &.{
        \\        .{ .name = "kernel", .path = "kernel", .public = &.{"missing.zig"} },
        \\    },
        \\};
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/service.zig", .data = "pub const n = 1;\n" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var report = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer report.deinit(allocator);
    try std.testing.expect(hasKind(report.findings, "public-decl-duplicate"));
    var missing: usize = 0;
    for (report.findings) |finding| {
        if (std.mem.eql(u8, finding.kind, "public-decl-missing")) missing += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), missing);
}

test "verify accepts mutual subdomain cycles and reports a non-mutual cycle path" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/demo/engine");
    try tmp.dir.createDirPath(io, "src/modules/demo/dataset");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/module.zig", .data =
        \\pub const info = .{
        \\    .name = "demo",
        \\    .domains = &.{
        \\        .{ .name = "engine", .path = "engine", .public = &.{"service.zig"}, .allowed = &.{"dataset"} },
        \\        .{ .name = "dataset", .path = "dataset", .public = &.{"service.zig"}, .allowed = &.{"engine"} },
        \\    },
        \\};
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/engine/service.zig", .data =
        \\const d = @import("../dataset/service.zig");
        \\pub const n = d.n;
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/dataset/service.zig", .data =
        \\const e = @import("../engine/service.zig");
        \\pub const n = e.n;
        \\
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var mutual = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer mutual.deinit(allocator);
    try std.testing.expect(mutual.ok());
    try std.testing.expect(!hasKind(mutual.findings, "domain-cycle"));

    try tmp.dir.createDirPath(io, "src/modules/cyc/a");
    try tmp.dir.createDirPath(io, "src/modules/cyc/b");
    try tmp.dir.createDirPath(io, "src/modules/cyc/c");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cyc/module.zig", .data =
        \\pub const info = .{
        \\    .name = "cyc",
        \\    .domains = &.{
        \\        .{ .name = "a", .path = "a", .public = &.{"service.zig"}, .allowed = &.{"b"} },
        \\        .{ .name = "b", .path = "b", .public = &.{"service.zig"}, .allowed = &.{"c"} },
        \\        .{ .name = "c", .path = "c", .public = &.{"service.zig"}, .allowed = &.{"a"} },
        \\    },
        \\};
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cyc/a/service.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cyc/b/service.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/cyc/c/service.zig", .data = "pub const n = 1;\n" });
    var cyclic = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer cyclic.deinit(allocator);
    var saw_cycle = false;
    for (cyclic.findings) |finding| {
        if (!std.mem.eql(u8, finding.kind, "domain-cycle")) continue;
        if (std.mem.indexOf(u8, finding.message, "a -> b -> c -> a") != null) saw_cycle = true;
    }
    try std.testing.expect(saw_cycle);
}

test "verify rejects a non-mutual cycle that shares an edge with a mutual cycle" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/shop/a");
    try tmp.dir.createDirPath(io, "src/modules/shop/b");
    try tmp.dir.createDirPath(io, "src/modules/shop/c");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/module.zig", .data =
        \\pub const info = .{
        \\    .name = "shop",
        \\    .domains = &.{
        \\        .{ .name = "a", .path = "a", .public = &.{"service.zig"}, .allowed = &.{ "b", "c" } },
        \\        .{ .name = "b", .path = "b", .public = &.{"service.zig"}, .allowed = &.{"a"} },
        \\        .{ .name = "c", .path = "c", .public = &.{"service.zig"}, .allowed = &.{"b"} },
        \\    },
        \\};
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/a/service.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/b/service.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/shop/c/service.zig", .data = "pub const n = 1;\n" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var report = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer report.deinit(allocator);
    var saw_cycle = false;
    for (report.findings) |finding| {
        if (!std.mem.eql(u8, finding.kind, "domain-cycle")) continue;
        if (std.mem.indexOf(u8, finding.message, "a -> c -> b -> a") != null) saw_cycle = true;
    }
    try std.testing.expect(saw_cycle);
    try std.testing.expect(!report.ok());
}

test "verify baseline ratchets legacy findings and reports stale keys" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/demo");
    try tmp.dir.createDirPath(io, "src/modules/consumer");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/module.zig", .data =
        \\pub const info = .{ .name = "demo", .dependencies = &.{} };
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/persistence.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/consumer/module.zig", .data =
        \\pub const info = .{ .name = "consumer", .dependencies = &.{"demo"} };
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/consumer/service.zig", .data =
        \\const p = @import("../demo/persistence.zig");
        \\pub const n = p.n;
        \\
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const root = path_buf[0..dir_len];

    var before = try verify(io, allocator, .{ .root = root, .baseline = "modulith_baseline.txt" });
    defer before.deinit(allocator);
    try std.testing.expect(!before.ok());
    const new_before = try before.newFindings(allocator);
    defer freeFindings(allocator, new_before);
    try std.testing.expect(new_before.len > 0);
    const key = try new_before[0].key(allocator);
    defer allocator.free(key);
    try std.testing.expect(std.mem.indexOf(u8, key, "|consumer|") != null);

    const written = try saveBaseline(io, allocator, root, "modulith_baseline.txt", before.findings);
    try std.testing.expect(written == before.findings.len);

    var after = try verify(io, allocator, .{ .root = root, .baseline = "modulith_baseline.txt" });
    defer after.deinit(allocator);
    try std.testing.expect(after.ok());
    const new_after = try after.newFindings(allocator);
    defer freeFindings(allocator, new_after);
    try std.testing.expectEqual(@as(usize, 0), new_after.len);
    const stale_after = try after.staleFindings(allocator);
    defer freeKeys(allocator, stale_after);
    try std.testing.expectEqual(@as(usize, 0), stale_after.len);

    // A new violation beyond the baseline still fails the gate.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/consumer/extra.zig", .data =
        \\const p = @import("../demo/persistence.zig");
        \\pub const m = p.n;
        \\
    });
    var regression = try verify(io, allocator, .{ .root = root, .baseline = "modulith_baseline.txt" });
    defer regression.deinit(allocator);
    try std.testing.expect(!regression.ok());
    const new_regression = try regression.newFindings(allocator);
    defer freeFindings(allocator, new_regression);
    try std.testing.expectEqual(@as(usize, 1), new_regression.len);

    // Removing the legacy import leaves a stale baseline key but the gate passes.
    try tmp.dir.deleteFile(io, "src/modules/consumer/extra.zig");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/consumer/service.zig", .data = "pub const n = 2;\n" });
    var shrunk = try verify(io, allocator, .{ .root = root, .baseline = "modulith_baseline.txt" });
    defer shrunk.deinit(allocator);
    try std.testing.expect(shrunk.ok());
    const stale_shrunk = try shrunk.staleFindings(allocator);
    defer freeKeys(allocator, stale_shrunk);
    try std.testing.expect(stale_shrunk.len > 0);
}

test "verify treats @embedFile like @import for private cross-module files" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/demo");
    try tmp.dir.createDirPath(io, "src/modules/consumer");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/module.zig", .data =
        \\pub const info = .{ .name = "demo", .dependencies = &.{} };
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/persistence.zig", .data = "pub const secret = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/consumer/module.zig", .data =
        \\pub const info = .{ .name = "consumer", .dependencies = &.{"demo"} };
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/consumer/service.zig", .data =
        \\const src = @embedFile("../demo/persistence.zig");
        \\pub const len = src.len;
        \\
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var report = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer report.deinit(allocator);
    try std.testing.expect(hasKind(report.findings, "module-private-file"));
    try std.testing.expect(!report.ok());
}

test "verify ignores @import and @embedFile text inside comments and strings" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/demo");
    try tmp.dir.createDirPath(io, "src/modules/consumer");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/module.zig", .data =
        \\pub const info = .{ .name = "demo", .dependencies = &.{} };
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/persistence.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/consumer/module.zig", .data =
        \\pub const info = .{ .name = "consumer", .dependencies = &.{"demo"} };
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/consumer/service.zig", .data =
        \\// @import("../demo/persistence.zig")
        \\/* block: @import("../demo/persistence.zig") and @embedFile("../demo/persistence.zig") */
        \\pub const x = 1; // trailing: @import("../demo/persistence.zig")
        \\const doc =
        \\    \\ multiline @import("../demo/persistence.zig")
        \\;
        \\const literal = "@import(\"../demo/persistence.zig\") @embedFile(\"../demo/persistence.zig\")";
        \\pub const n = x + doc.len + literal.len;
        \\
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var report = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer report.deinit(allocator);
    try std.testing.expect(report.ok());
    try std.testing.expect(!hasKind(report.findings, "module-private-file"));

    // A real import after those comments is still detected.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/consumer/service.zig", .data =
        \\/* @import("../demo/persistence.zig") */
        \\const p = @import("../demo/persistence.zig");
        \\pub const n = p.n;
        \\
    });
    var bad = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer bad.deinit(allocator);
    try std.testing.expect(hasKind(bad.findings, "module-private-file"));
}

test "verify reports duplicate or empty interfaces and missing interface files" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/demo/engine");
    try tmp.dir.createDirPath(io, "src/modules/demo/dataset");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/module.zig", .data =
        \\pub const info = .{
        \\    .name = "demo",
        \\    .dependencies = &.{},
        \\    .domains = &.{
        \\        .{ .name = "engine", .path = "engine", .public = &.{"service.zig"},
        \\           .interfaces = &.{ .{ .name = "engine.api", .files = &.{"ghost.zig"} } } },
        \\        .{ .name = "dataset", .path = "dataset", .public = &.{"service.zig"},
        \\           .interfaces = &.{
        \\               .{ .name = "engine.api", .files = &.{"service.zig"} },
        \\               .{ .name = "", .files = &.{} },
        \\           }, .allowed = &.{"engine.api"} },
        \\    },
        \\};
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/engine/service.zig", .data = "pub const n = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/demo/dataset/service.zig", .data = "pub const n = 2;\n" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var report = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer report.deinit(allocator);
    try std.testing.expect(hasKind(report.findings, "interface-duplicate"));
    try std.testing.expect(hasKind(report.findings, "interface-decl-invalid"));
    try std.testing.expect(hasKind(report.findings, "public-decl-missing"));
    try std.testing.expect(!report.ok());
}

test "verify checks string publish/subscribe events and reports dangling declarations" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/custom");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/custom/module.zig", .data =
        \\pub const info = .{
        \\    .name = "custom",
        \\    .dependencies = &.{},
        \\    .publishes = &.{"policy_created"},
        \\    .listens = &.{ "policy_settled", "never_used" },
        \\};
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/custom/service.zig", .data =
        \\pub fn emit(bus: anytype) !void {
        \\    // bus.publish("commented_out", .{});
        \\    const text = "bus.publish(\"in_string\", .{})";
        \\    _ = text;
        \\    try bus.publish("policy_deleted", .{});
        \\    try bus.subscribe("policy_settled", handler);
        \\}
        \\fn handler(_: anytype) void {}
        \\
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var report = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer report.deinit(allocator);
    try std.testing.expect(!report.ok());
    var saw_deleted = false;
    var saw_settled_declared = false;
    var saw_unused = false;
    for (report.findings) |finding| {
        if (std.mem.eql(u8, finding.kind, "event-undeclared") and std.mem.eql(u8, finding.target, "policy_deleted")) saw_deleted = true;
        if (std.mem.eql(u8, finding.kind, "event-undeclared") and std.mem.eql(u8, finding.target, "policy_settled")) saw_settled_declared = true;
        if (std.mem.eql(u8, finding.kind, "event-declared-unused") and std.mem.eql(u8, finding.target, "never_used") and !finding.blocking) saw_unused = true;
        if (std.mem.eql(u8, finding.target, "commented_out") or std.mem.eql(u8, finding.target, "in_string")) {
            return error.UnexpectedFinding;
        }
    }
    try std.testing.expect(saw_deleted);
    try std.testing.expect(!saw_settled_declared);
    try std.testing.expect(saw_unused);
}

test "verify counts eventBus acquisition only for the matching publish or subscribe call" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/modules/orders");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/orders/module.zig", .data =
        \\pub const info = .{
        \\    .name = "orders",
        \\    .dependencies = &.{},
        \\    .publishes = &.{"OrderCreated"},
        \\    .listens = &.{ "OrderCreated", "OrderCancelled" },
        \\};
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/modules/orders/service.zig", .data =
        \\pub fn emit(ctx: anytype) !void {
        \\    const bus = try ctx.eventBus(OrderCreated);
        \\    try bus.publish(.{});
        \\}
        \\pub fn acquireOnly(ctx: anytype) !void {
        \\    _ = try ctx.eventBus(OrderCancelled);
        \\}
        \\
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    var report = try verify(io, allocator, .{ .root = path_buf[0..dir_len] });
    defer report.deinit(allocator);
    var created_unused: usize = 0;
    var cancelled_unused: usize = 0;
    for (report.findings) |finding| {
        try std.testing.expect(!std.mem.eql(u8, finding.kind, "event-undeclared"));
        if (!std.mem.eql(u8, finding.kind, "event-declared-unused")) continue;
        try std.testing.expect(!finding.blocking);
        if (std.mem.eql(u8, finding.target, "OrderCreated")) created_unused += 1;
        if (std.mem.eql(u8, finding.target, "OrderCancelled")) cancelled_unused += 1;
    }
    // publishes(OrderCreated) is satisfied by publish; listens(OrderCreated)
    // and listens(OrderCancelled) are not, even though both buses were acquired.
    try std.testing.expectEqual(@as(usize, 1), created_unused);
    try std.testing.expectEqual(@as(usize, 1), cancelled_unused);
}
