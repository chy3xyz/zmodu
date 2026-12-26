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

pub const Options = struct {
    root: []const u8 = ".",
    /// Module pairs acknowledged as `"from->to"`.
    /// This waives a missing `dependencies` entry. It does not waive a private file.
    allow: []const []const u8 = &.{},
    /// Subdomain edges acknowledged as `"shop/order->shop/catalog"`.
    /// This waives a missing `allowed` entry. It does not waive a private file.
    allow_domain: []const []const u8 = &.{},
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
};

pub const Module = struct {
    name: []const u8,
    dir: []const u8,
    file: []const u8,
    deps: []const []const u8,
    public: []const []const u8,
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

    pub fn deinit(self: *Report, allocator: std.mem.Allocator) void {
        for (self.modules) |*module| module.deinit(allocator);
        allocator.free(self.modules);
        for (self.findings) |finding| finding.deinit(allocator);
        allocator.free(self.findings);
        self.* = undefined;
    }

    pub fn ok(self: Report) bool {
        for (self.findings) |finding| {
            if (finding.blocking) return false;
        }
        return true;
    }
};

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
    try scanImports(io, allocator, options, modules.items, &findings);
    try scanLayerImports(io, allocator, options.root, modules.items, &findings);
    try scanPublicReexports(io, allocator, options.root, modules.items, &findings);
    try scanShared(io, allocator, options, modules.items, &findings);
    try scanEvents(io, allocator, options.root, modules.items, &findings);
    try scanOwns(io, allocator, options.root, modules.items, &findings);

    return .{
        .modules = try modules.toOwnedSlice(allocator),
        .findings = try findings.toOwnedSlice(allocator),
    };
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
        if (depth == 0 and std.mem.startsWith(u8, body[i..], field)) return i;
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
        if (domainCycle(module.domains)) {
            try appendFinding(allocator, out, "domain-cycle", module.name, "", "", module.file, "", "subdomain allowed-graph has a cycle", true);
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
                    const msg = try allocator.print(
                        "cross-module import must use the public surface of '{s}', got '{s}'; import service.zig/model.zig/events.zig (or re-exported Tx) instead",
                        .{ dest.name, within },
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
        const at = std.mem.indexOfPos(u8, content, pos.*, "const") orelse return null;
        pos.* = at + "const".len;
        if (at > 0 and isIdentChar(content[at - 1])) continue;
        if (at + "const".len < content.len and isIdentChar(content[at + "const".len])) continue;
        if (lineIsComment(content, at)) continue;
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
    while (std.mem.indexOfPos(u8, content, pos, "usingnamespace")) |at| {
        pos = at + "usingnamespace".len;
        if (at > 0 and isIdentChar(content[at - 1])) continue;
        if (lineIsComment(content, at)) continue;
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
    return std.mem.eql(u8, base, "service.zig") or
        std.mem.eql(u8, base, "persistence.zig") or
        std.mem.eql(u8, base, "module.zig") or
        std.mem.eql(u8, base, "root.zig") or
        std.mem.eql(u8, base, "test.zig") or
        std.mem.eql(u8, base, "tests.zig");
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
        if (compositionRoot(rel_file)) continue;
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

fn compositionRoot(rel_file: []const u8) bool {
    if (!std.mem.startsWith(u8, rel_file, "src/")) return false;
    const rest = rel_file["src/".len..];
    if (std.mem.indexOfScalar(u8, rest, '/') == null) return true;
    return std.mem.startsWith(u8, rest, "tests/");
}

fn scanEvents(io: Io, allocator: std.mem.Allocator, root: []const u8, modules: []const Module, out: *std.ArrayList(Finding)) !void {
    for (modules) |module| {
        if (module.publishes.len == 0 and module.listens.len == 0) continue;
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
            var i: usize = 0;
            while (std.mem.indexOfPos(u8, content, i, "eventBus(")) |at| {
                i = at + "eventBus(".len;
                const event = typeArg(content, i) orelse continue;
                const publishes = busUses(content, at, ".publish(");
                const listens = busUses(content, at, ".subscribe(");
                if (publishes and !contains(module.publishes, event)) {
                    const msg = try std.fmt.allocPrint(allocator, "module '{s}' publishes '{s}' but publishes does not list it", .{ module.name, event });
                    defer allocator.free(msg);
                    try appendFinding(allocator, out, "event-undeclared", module.name, "", "", rel_file, event, msg, true);
                }
                if (listens and !contains(module.listens, event)) {
                    const msg = try std.fmt.allocPrint(allocator, "module '{s}' listens to '{s}' but listens does not list it", .{ module.name, event });
                    defer allocator.free(msg);
                    try appendFinding(allocator, out, "event-undeclared", module.name, "", "", rel_file, event, msg, true);
                }
            }
        }
    }
}

/// True when `needle` appears after this `eventBus(` and before the next one.
/// A file that both publishes and subscribes is attributed per bus, not as a
/// whole-file flag applied to every event type in the file.
fn busUses(content: []const u8, bus_at: usize, needle: []const u8) bool {
    const start = bus_at + "eventBus(".len;
    const end = std.mem.indexOfPos(u8, content, start, "eventBus(") orelse content.len;
    return std.mem.indexOfPos(u8, content[0..end], start, needle) != null;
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
            try checkOwnedNames(allocator, module, owner, rel_file, content, "sql_table_name", out);
            try checkOwnedNames(allocator, module, owner, rel_file, content, "Schema(", out);
        }
    }
}

fn checkOwnedNames(
    allocator: std.mem.Allocator,
    module: Module,
    owner: usize,
    rel_file: []const u8,
    content: []const u8,
    marker: []const u8,
    out: *std.ArrayList(Finding),
) !void {
    var search: usize = 0;
    while (std.mem.indexOfPos(u8, content, search, marker)) |at| {
        search = at + marker.len;
        const table = literalAfter(content, search) orelse continue;
        if (contains(module.domains[owner].owns, table)) continue;
        const msg = try allocator.print(
            "schema '{s}' is not owned by subdomain '{s}'; add '{s}' to subdomain owns or move the query into the owning subdomain",
            .{ table, module.domains[owner].name, table },
        );
        defer allocator.free(msg);
        try appendFinding(allocator, out, "schema-unowned", module.name, module.domains[owner].name, "", rel_file, table, msg, true);
    }
}

fn isPublicFile(module: *const Module, within: []const u8) bool {
    if (staysInsideModule(within)) return false;
    if (module.public.len > 0) return contains(module.public, within);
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
        const hit = nextImportLiteral(self.content, &self.pos) orelse return null;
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
/// `@import`, `(`, and the string. `pos` advances past the match.
pub fn nextImportLiteral(content: []const u8, pos: *usize) ?ImportLiteralHit {
    return nextBuiltinLiteral(content, "@import", pos);
}

/// Same scan for `@embedFile`.
pub fn nextEmbedLiteral(content: []const u8, pos: *usize) ?ImportLiteralHit {
    return nextBuiltinLiteral(content, "@embedFile", pos);
}

fn nextBuiltinLiteral(content: []const u8, builtin: []const u8, pos: *usize) ?ImportLiteralHit {
    while (pos.* < content.len) {
        const at = std.mem.indexOfPos(u8, content, pos.*, builtin) orelse return null;
        pos.* = at + builtin.len;
        if (at > 0 and isIdentChar(content[at - 1])) continue;
        if (lineIsComment(content, at)) continue;
        var i = skipTrivia(content, pos.*);
        if (i >= content.len or content[i] != '(') continue;
        i = skipTrivia(content, i + 1);
        if (i >= content.len or content[i] != '"') continue;
        const start = i + 1;
        const end_rel = std.mem.indexOfScalar(u8, content[start..], '"') orelse return null;
        const after = start + end_rel + 1;
        pos.* = after;
        return .{ .path = content[start .. start + end_rel], .at = at, .after = after };
    }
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
            i += 2;
            while (i + 1 < content.len and !(content[i] == '*' and content[i + 1] == '/')) i += 1;
            if (i + 1 < content.len) i += 2 else i = content.len;
            continue;
        }
        break;
    }
    return i;
}

fn isImportSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

fn lineIsComment(content: []const u8, at: usize) bool {
    var start = at;
    while (start > 0 and content[start - 1] != '\n') start -= 1;
    const trimmed = std.mem.trimStart(u8, content[start..at], " \t");
    return std.mem.startsWith(u8, trimmed, "//");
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
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

fn domainCycle(domains: []const Domain) bool {
    if (domains.len == 0 or domains.len > 64) return domains.len > 64;
    var state: [64]u8 = undefined;
    @memset(state[0..domains.len], 0);
    for (domains, 0..) |_, i| {
        if (domainCycleFrom(domains, i, state[0..domains.len])) return true;
    }
    return false;
}

fn domainCycleFrom(domains: []const Domain, index: usize, state: []u8) bool {
    if (state[index] == 1) return true;
    if (state[index] == 2) return false;
    state[index] = 1;
    for (domains[index].allowed) |target| {
        const next = domainIndex(domains, target) orelse interfaceOwner(domains, target) orelse continue;
        if (domainCycleFrom(domains, next, state)) return true;
    }
    state[index] = 2;
    return false;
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
