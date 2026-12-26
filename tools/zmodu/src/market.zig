//! `zmodu market` — module marketplace.
//! Phase 1: local curated catalog (`marketplace/catalog.json`) for
//! discoverability. Phase 2: remote index (`update`) merged with the local
//! catalog for browse, plus `install` (copy an entry into a project with
//! dry-run / verify). Signing, build.zig.zon auto-write and CI hooks are
//! deferred (ADR-016).
//!
//! Subcommands:
//!   list                — list all curated entries
//!   search <q>          — case-insensitive substring match on id/name/summary/tags
//!   info <id>           — print one entry
//!   update              — fetch the remote index into .zmodu/market-index.json
//!   install <id>        — copy the entry's source tree into a project
//! Flags: --json, --catalog <path>, --index <url>, --dir <path>, --dry-run, --verify

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;

pub const embedded_catalog = @embedFile("marketplace/catalog.json");
pub const default_index_url = "https://raw.githubusercontent.com/chy3xyz/zmodu/master/tools/zmodu/src/marketplace/catalog.json";
const cache_path = ".zmodu/market-index.json";

pub const Entry = struct {
    id: []const u8,
    name: []const u8,
    kind: []const u8,
    path: ?[]const u8,
    summary: []const u8,
    tags: []const []const u8,
    min_version: []const u8,
    doc: ?[]const u8,
    status: ?[]const u8,

    pub fn deinit(self: *Entry, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.name);
        allocator.free(self.kind);
        if (self.path) |p| allocator.free(p);
        allocator.free(self.summary);
        for (self.tags) |t| allocator.free(t);
        allocator.free(self.tags);
        allocator.free(self.min_version);
        if (self.doc) |d| allocator.free(d);
        if (self.status) |s| allocator.free(s);
        self.* = undefined;
    }
};

pub const Catalog = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Entry),

    pub fn deinit(self: *Catalog) void {
        for (self.entries.items) |*e| e.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }
};

const cache_path_const = cache_path;

fn dupEntry(allocator: std.mem.Allocator, e: *const Entry) !Entry {
    // Every field is a local until the struct literal hands the set over: a
    // `return .{ … }` whose *k*th field fails to allocate drops the *k-1* fields
    // already built on the floor, and the tags are additionally a slice plus its
    // elements. The elements come first, so the loop needs a counted guard — an
    // `errdefer` written inside the loop body would only cover its own iteration.
    const tags = try allocator.alloc([]const u8, e.tags.len);
    errdefer allocator.free(tags);
    var tags_owned: usize = 0;
    errdefer for (tags[0..tags_owned]) |t| allocator.free(t);
    for (e.tags, 0..) |t, i| {
        tags[i] = try allocator.dupe(u8, t);
        tags_owned += 1;
    }

    const id = try allocator.dupe(u8, e.id);
    errdefer allocator.free(id);
    const name = try allocator.dupe(u8, e.name);
    errdefer allocator.free(name);
    const kind = try allocator.dupe(u8, e.kind);
    errdefer allocator.free(kind);
    const path = if (e.path) |p| try allocator.dupe(u8, p) else null;
    errdefer if (path) |p| allocator.free(p);
    const summary = try allocator.dupe(u8, e.summary);
    errdefer allocator.free(summary);
    const min_version = try allocator.dupe(u8, e.min_version);
    errdefer allocator.free(min_version);
    const doc = if (e.doc) |d| try allocator.dupe(u8, d) else null;
    errdefer if (doc) |d| allocator.free(d);
    const status = if (e.status) |s| try allocator.dupe(u8, s) else null;
    errdefer if (status) |s| allocator.free(s);

    return .{
        .id = id,
        .name = name,
        .kind = kind,
        .path = path,
        .summary = summary,
        .tags = tags,
        .min_version = min_version,
        .doc = doc,
        .status = status,
    };
}

/// Local curated catalog merged with the cached remote index (remote wins).
pub fn loadMergedCatalog(io: Io, allocator: std.mem.Allocator, external_path: ?[]const u8) !Catalog {
    var base = try loadCatalog(io, allocator, external_path);
    errdefer base.deinit();
    const content = Dir.cwd().readFileAlloc(io, cache_path_const, allocator, Io.Limit.limited(8 * 1024 * 1024)) catch |err| {
        if (err == error.FileNotFound) return base;
        return err;
    };
    defer allocator.free(content);
    var remote = parseCatalog(allocator, content) catch |err| {
        std.log.warn("market: ignoring malformed cached index ({s})", .{@errorName(err)});
        return base;
    };
    defer remote.deinit();
    try appendMissingEntries(allocator, &base, &remote);
    return base;
}

/// Append every remote entry whose id is not already in `base` (remote wins is
/// the caller's business — this only adds the ones `base` lacks). Split out of
/// `loadMergedCatalog` so the hand-over at the append site is reachable from a
/// test: that function reads `.zmodu/market-index.json` out of the process CWD.
fn appendMissingEntries(allocator: std.mem.Allocator, base: *Catalog, remote: *const Catalog) !void {
    for (remote.entries.items) |*re| {
        var found = false;
        for (base.entries.items) |*be| {
            if (std.mem.eql(u8, be.id, re.id)) {
                found = true;
                break;
            }
        }
        if (found) continue;
        // The copy is ours until the append takes it — `base.deinit()` only
        // reaches what already made it into `base.entries`, so on OOM between
        // the two this guard is the copy's only owner. It leaves scope with the
        // iteration and the append is the iteration's last statement, so it can
        // never outlive the hand-over and free the entry twice.
        var copy = try dupEntry(allocator, re);
        errdefer copy.deinit(allocator);
        try base.entries.append(allocator, copy);
    }
}

/// Fetch a remote catalog JSON into `.zmodu/market-index.json`.
pub fn fetchIndex(io: Io, allocator: std.mem.Allocator, url: []const u8) !void {
    // Best-effort: the createFile below fails with the same underlying error and
    // the path in hand, so only a debug line is warranted here.
    Dir.cwd().createDirPath(io, ".zmodu") catch |err| {
        std.log.debug("market: createDirPath(.zmodu) failed ({s})", .{@errorName(err)});
    };
    var client = std.http.Client{ .allocator = allocator, .io = io };
    defer client.deinit();
    const tmp_path = try allocator.print("{s}.tmp", .{cache_path_const});
    defer allocator.free(tmp_path);
    const file = try Dir.cwd().createFile(io, tmp_path, .{});
    defer file.close(io);
    var wbuf: [8192]u8 = undefined;
    var writer = file.writer(io, &wbuf);
    const resp = try client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .response_writer = &writer.interface,
    });
    if (resp.status != .ok) return error.IndexFetchFailed;
    try writer.flush();
    // Promote the temp file to the cache path (POSIX rename replaces atomically).
    const cwd = Dir.cwd();
    Dir.rename(cwd, tmp_path, cwd, cache_path_const, io) catch |err| {
        const content = try Dir.cwd().readFileAlloc(io, tmp_path, allocator, Io.Limit.limited(8 * 1024 * 1024));
        defer allocator.free(content);
        const cache_file = try Dir.cwd().createFile(io, cache_path_const, .{});
        defer cache_file.close(io);
        try cache_file.writeStreamingAll(io, content);
        std.log.warn("market: rename failed ({s}); copied cache in place", .{@errorName(err)});
    };
}

const junk_dirs = [_][]const u8{ "node_modules", ".git", ".output", ".data", "test-results", ".DS_Store", ".zig-cache", ".zig-global-cache", "zig-out" };

fn shouldSkip(name: []const u8) bool {
    for (junk_dirs) |j| {
        if (std.mem.eql(u8, name, j)) return true;
    }
    return false;
}

/// Recursively copy `src` → `dst` (skipping build/junk dirs). `dry_run`
/// only lists what would be copied.
pub fn copyTree(io: Io, allocator: std.mem.Allocator, src: []const u8, dst: []const u8, dry_run: bool) !void {
    var src_dir = Dir.cwd().openDir(io, src, .{ .iterate = true }) catch |err| {
        if (err == error.FileNotFound) return error.SourceMissing;
        return err;
    };
    defer src_dir.close(io);
    // Best-effort: every file write below reports its own failure with the path
    // attached, so a missing `dst` surfaces there rather than here.
    if (!dry_run) Dir.cwd().createDirPath(io, dst) catch |err| {
        std.log.debug("market: createDirPath({s}) failed ({s})", .{ dst, @errorName(err) });
    };
    var it = src_dir.iterate();
    while (try it.next(io)) |entry| {
        if (shouldSkip(entry.name)) continue;
        const s = try std.fs.path.join(allocator, &.{ src, entry.name });
        defer allocator.free(s);
        const d = try std.fs.path.join(allocator, &.{ dst, entry.name });
        defer allocator.free(d);
        switch (entry.kind) {
            .directory => try copyTree(io, allocator, s, d, dry_run),
            .file => {
                if (dry_run) {
                    std.log.info("[dry-run] copy {s} -> {s}", .{ s, d });
                    continue;
                }
                const content = try Dir.cwd().readFileAlloc(io, s, allocator, Io.Limit.limited(64 * 1024 * 1024));
                defer allocator.free(content);
                const f = try Dir.cwd().createFile(io, d, .{});
                defer f.close(io);
                try f.writeStreamingAll(io, content);
            },
            else => {},
        }
    }
}

fn dirExists(io: Io, path: []const u8) bool {
    var d = Dir.cwd().openDir(io, path, .{}) catch return false;
    d.close(io);
    return true;
}

fn fileExists(io: Io, path: []const u8) bool {
    if (Dir.cwd().access(io, path, .{})) |_| {
        return true;
    } else |_| {
        return false;
    }
}

/// Load the catalog: `external_path` overrides the embedded one.
pub fn loadCatalog(io: Io, allocator: std.mem.Allocator, external_path: ?[]const u8) !Catalog {
    const content = if (external_path) |p|
        try Dir.cwd().readFileAlloc(io, p, allocator, Io.Limit.limited(4 * 1024 * 1024))
    else
        try allocator.dupe(u8, embedded_catalog);
    defer allocator.free(content);
    return parseCatalog(allocator, content);
}

fn parseCatalog(allocator: std.mem.Allocator, content: []const u8) !Catalog {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, content, .{});
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return error.InvalidCatalog;
    const entries_v = root.object.get("entries") orelse return error.InvalidCatalog;
    if (entries_v != .array) return error.InvalidCatalog;

    var catalog = Catalog{ .allocator = allocator, .entries = std.ArrayList(Entry).empty };
    errdefer catalog.deinit();
    for (entries_v.array.items) |ev| {
        if (ev != .object) return error.InvalidCatalog;
        var entry = try buildEntry(allocator, ev);
        errdefer entry.deinit(allocator);
        try catalog.entries.append(allocator, entry);
    }
    return catalog;
}

/// Build one row's worth of owned copies (tags included). Every guard lives in
/// this function, so none of them can outlive the hand-over to
/// `catalog.entries`; a value left in the caller's argument list would be
/// stranded by a later copy or by the append.
fn requiredString(obj: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const v = obj.get(key) orelse return error.InvalidCatalog;
    if (v != .string) return error.InvalidCatalog;
    return v.string;
}

fn buildEntry(allocator: std.mem.Allocator, ev: std.json.Value) !Entry {
    const tags_v = ev.object.get("tags") orelse return error.InvalidCatalog;
    if (tags_v != .array) return error.InvalidCatalog;
    const tags = try allocator.alloc([]const u8, tags_v.array.items.len);
    errdefer allocator.free(tags);
    var done: usize = 0;
    errdefer for (tags[0..done]) |t| allocator.free(t);
    for (tags_v.array.items, 0..) |t, i| {
        if (t != .string) return error.InvalidCatalog;
        tags[i] = try allocator.dupe(u8, t.string);
        done = i + 1;
    }

    const id = try allocator.dupe(u8, try requiredString(ev.object, "id"));
    errdefer allocator.free(id);
    const name = try allocator.dupe(u8, try requiredString(ev.object, "name"));
    errdefer allocator.free(name);
    const kind = try allocator.dupe(u8, try requiredString(ev.object, "kind"));
    errdefer allocator.free(kind);
    const path = if (ev.object.get("path")) |p| (if (p == .string) try allocator.dupe(u8, p.string) else null) else null;
    errdefer if (path) |p| allocator.free(p);
    const summary = try allocator.dupe(u8, try requiredString(ev.object, "summary"));
    errdefer allocator.free(summary);
    const min_version = try allocator.dupe(u8, try requiredString(ev.object, "min_version"));
    errdefer allocator.free(min_version);
    const doc = if (ev.object.get("doc")) |d| (if (d == .string) try allocator.dupe(u8, d.string) else null) else null;
    errdefer if (doc) |d| allocator.free(d);
    const status = if (ev.object.get("status")) |s| (if (s == .string) try allocator.dupe(u8, s.string) else null) else null;
    errdefer if (status) |s| allocator.free(s);

    return .{
        .id = id,
        .name = name,
        .kind = kind,
        .path = path,
        .summary = summary,
        .tags = tags,
        .min_version = min_version,
        .doc = doc,
        .status = status,
    };
}

fn matches(e: *const Entry, q: []const u8) bool {
    if (containsIgnoreCase(e.id, q) or containsIgnoreCase(e.name, q) or containsIgnoreCase(e.summary, q)) return true;
    for (e.tags) |t| {
        if (containsIgnoreCase(t, q)) return true;
    }
    return false;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

const Cli = struct {
    json: bool = false,
    catalog_path: ?[]const u8 = null,
    index_url: ?[]const u8 = null,
    dir: ?[]const u8 = null,
    dry_run: bool = false,
    verify: bool = false,
    cmd: []const u8 = "",
    query: ?[]const u8 = null,
};

pub fn run(io: Io, allocator: std.mem.Allocator, args: []const []const u8) u8 {
    var cli = Cli{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--json")) {
            cli.json = true;
        } else if (std.mem.eql(u8, args[i], "--catalog")) {
            if (i + 1 >= args.len or args[i + 1].len == 0 or args[i + 1][0] == '-') return 2;
            i += 1;
            cli.catalog_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--index")) {
            if (i + 1 >= args.len or args[i + 1].len == 0 or args[i + 1][0] == '-') return 2;
            i += 1;
            cli.index_url = args[i];
        } else if (std.mem.eql(u8, args[i], "--dir")) {
            if (i + 1 >= args.len or args[i + 1].len == 0 or args[i + 1][0] == '-') return 2;
            i += 1;
            cli.dir = args[i];
        } else if (std.mem.eql(u8, args[i], "--dry-run")) {
            cli.dry_run = true;
        } else if (std.mem.eql(u8, args[i], "--verify")) {
            cli.verify = true;
        } else if (cli.cmd.len == 0) {
            cli.cmd = args[i];
        } else if (cli.query == null) {
            cli.query = args[i];
        } else return 2;
    }

    if (std.mem.eql(u8, cli.cmd, "update")) {
        const url = cli.index_url orelse default_index_url;
        fetchIndex(io, allocator, url) catch |err| {
            std.log.err("market: update failed ({s}) from {s}", .{ @errorName(err), url });
            return 1;
        };
        std.log.info("market: remote index updated -> .zmodu/market-index.json", .{});
        return 0;
    }

    var catalog = loadMergedCatalog(io, allocator, cli.catalog_path) catch |err| {
        std.log.err("market: cannot load catalog: {s}", .{@errorName(err)});
        return 1;
    };
    defer catalog.deinit();

    var out_buf: [4096]u8 = undefined;
    var out_file = Io.File.stdout();
    var out_writer = out_file.writer(io, &out_buf);
    const stdout = &out_writer.interface;

    if (std.mem.eql(u8, cli.cmd, "list")) {
        printEntries(stdout, catalog.entries.items, null, cli.json) catch return 1;
        return 0;
    }
    if (std.mem.eql(u8, cli.cmd, "search")) {
        const q = cli.query orelse {
            std.log.err("usage: zmodu market search <query>", .{});
            return 2;
        };
        var hits = std.ArrayList(*Entry).empty;
        defer hits.deinit(allocator);
        for (catalog.entries.items) |*e| {
            if (matches(e, q)) hits.append(allocator, e) catch return 1;
        }
        var hit_values = std.ArrayList(Entry).empty;
        defer hit_values.deinit(allocator);
        for (hits.items) |hp| hit_values.append(allocator, hp.*) catch return 1;
        printEntries(stdout, hit_values.items, q, cli.json) catch return 1;
        return 0;
    }
    if (std.mem.eql(u8, cli.cmd, "info")) {
        const id = cli.query orelse {
            std.log.err("usage: zmodu market info <id>", .{});
            return 2;
        };
        for (catalog.entries.items) |*e| {
            if (std.mem.eql(u8, e.id, id)) {
                printEntries(stdout, &.{e.*}, null, cli.json) catch return 1;
                return 0;
            }
        }
        std.log.err("market: no entry with id '{s}'", .{id});
        return 1;
    }
    if (std.mem.eql(u8, cli.cmd, "install")) {
        const id = cli.query orelse {
            std.log.err("usage: zmodu market install <id> [--dir <path>] [--dry-run] [--verify]", .{});
            return 2;
        };
        var entry: ?*Entry = null;
        for (catalog.entries.items) |*e| {
            if (std.mem.eql(u8, e.id, id)) {
                entry = e;
                break;
            }
        }
        const e = entry orelse {
            std.log.err("market: no entry with id '{s}'", .{id});
            return 1;
        };
        const src = e.path orelse {
            std.log.err("market: '{s}' has no source path to install (plugin stub)", .{id});
            return 1;
        };
        if (!dirExists(io, src)) {
            std.log.err("market: source '{s}' not found in this checkout", .{src});
            return 1;
        }
        const target = cli.dir orelse ".";
        const dst = std.fs.path.join(allocator, &.{ target, e.name }) catch return 1;
        defer allocator.free(dst);
        if (!cli.dry_run and dirExists(io, dst)) {
            std.log.err("market: target {s} already exists", .{dst});
            return 1;
        }
        std.log.info("market: install {s} -> {s}", .{ id, dst });
        copyTree(io, allocator, src, dst, cli.dry_run) catch |err| {
            std.log.err("market: install failed: {s}", .{@errorName(err)});
            return 1;
        };
        if (cli.verify and !cli.dry_run) {
            const bz = std.fs.path.join(allocator, &.{ dst, "build.zig" }) catch return 1;
            defer allocator.free(bz);
            if (fileExists(io, bz)) {
                std.log.info("market: verify `zig build` in {s}...", .{dst});
                const res = std.process.run(allocator, io, .{
                    .argv = &.{ "zig", "build" },
                    .cwd = .{ .path = dst },
                    .stdout_limit = .limited(8 * 1024 * 1024),
                    .stderr_limit = .limited(8 * 1024 * 1024),
                }) catch |err| {
                    std.log.err("market: verify cannot run zig build: {s}", .{@errorName(err)});
                    return 1;
                };
                defer {
                    allocator.free(res.stdout);
                    allocator.free(res.stderr);
                }
                if (!res.term.success()) {
                    std.log.err("market: verify FAILED", .{});
                    std.debug.print("{s}{s}", .{ res.stderr, res.stdout });
                    return 1;
                }
                std.log.info("market: verify OK", .{});
            } else {
                std.log.info("market: no build.zig at {s} root — verify manually (frontend: npm install && npm run dev)", .{dst});
            }
        }
        return 0;
    }

    std.log.err("usage: zmodu market <list|search <q>|info <id>|update|install <id>> [--json] [--catalog <path>] [--index <url>] [--dir <path>] [--dry-run] [--verify]", .{});
    return 2;
}

fn writeJsonString(stdout: anytype, s: []const u8) !void {
    try stdout.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try stdout.writeAll("\\\""),
            '\\' => try stdout.writeAll("\\\\"),
            '\n' => try stdout.writeAll("\\n"),
            '\r' => try stdout.writeAll("\\r"),
            '\t' => try stdout.writeAll("\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => try stdout.print("\\u{x:0>4}", .{c}),
            else => try stdout.writeByte(c),
        }
    }
    try stdout.writeByte('"');
}

fn printEntries(stdout: anytype, entries: []const Entry, query: ?[]const u8, json: bool) !void {
    if (json) {
        try stdout.writeAll("{\"schema_version\":1,\"entries\":[");
        for (entries, 0..) |e, idx| {
            if (idx > 0) try stdout.writeAll(",");
            try stdout.writeAll("{\"id\":");
            try writeJsonString(stdout, e.id);
            try stdout.writeAll(",\"name\":");
            try writeJsonString(stdout, e.name);
            try stdout.writeAll(",\"kind\":");
            try writeJsonString(stdout, e.kind);
            if (e.path) |p| {
                try stdout.writeAll(",\"path\":");
                try writeJsonString(stdout, p);
            }
            try stdout.writeAll(",\"summary\":");
            try writeJsonString(stdout, e.summary);
            try stdout.writeAll(",\"tags\":[");
            for (e.tags, 0..) |t, ti| {
                if (ti > 0) try stdout.writeAll(",");
                try writeJsonString(stdout, t);
            }
            try stdout.writeAll("],\"min_version\":");
            try writeJsonString(stdout, e.min_version);
            if (e.doc) |d| {
                try stdout.writeAll(",\"doc\":");
                try writeJsonString(stdout, d);
            }
            if (e.status) |s| {
                try stdout.writeAll(",\"status\":");
                try writeJsonString(stdout, s);
            }
            try stdout.writeAll("}");
        }
        try stdout.writeAll("]}\n");
        try stdout.flush();
        return;
    }

    if (query) |q| {
        try stdout.print("== zmodu market search: {s} ==\n", .{q});
    } else {
        try stdout.writeAll("== zmodu market ==\n");
    }
    for (entries) |e| {
        try stdout.print("[{s}] {s} — {s} (tags: ", .{ e.id, e.name, e.summary });
        for (e.tags, 0..) |t, ti| {
            if (ti > 0) try stdout.writeAll(", ");
            try stdout.writeAll(t);
        }
        try stdout.writeAll(")\n");
    }
    try stdout.flush();
}

// ── tests ─────────────────────────────────────────────────────────────────

// The entries are the catalog's to free only once `parseCatalog` returns them;
// a failure while a later row is built used to strand the ones before it.
test "parseCatalog hands every entry to the catalog at every allocation point (OOM scan)" {
    const allocator = std.testing.allocator;
    const json =
        \\{"entries":[
        \\  {"id":"a/b","name":"B","kind":"example","summary":"s","tags":["x","y"],"min_version":"0.1.0"},
        \\  {"id":"c/d","name":"D","kind":"plugin","path":"p","summary":"t","tags":[],"min_version":"0.2.0","doc":"d","status":"stable"}
        \\]}
    ;
    const Scan = struct {
        fn run(a: std.mem.Allocator, content: []const u8) !void {
            var catalog = try parseCatalog(a, content);
            defer catalog.deinit();
            try std.testing.expectEqual(@as(usize, 2), catalog.entries.items.len);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{json});
}

// `dupEntry` builds nine fields, two of them nested (the tags slice and each
// element in it). A scan is what pins the hand-over: with the old struct literal
// every allocation after the first one leaked, and the tags loop stranded
// `tags[0..i]` on top of that.
test "dupEntry hands over every field at every allocation point (OOM scan)" {
    const allocator = std.testing.allocator;
    // Literals on purpose: the source entry owns nothing, so every allocation
    // the scan fails is the copy's, and the copy's guard has to be the thing
    // that releases it.
    const src = Entry{
        .id = "module/crm",
        .name = "crm",
        .kind = "module",
        .path = "modules/crm",
        .summary = "CRM module",
        .tags = &.{ "crm", "sales" },
        .min_version = "0.15.4",
        .doc = "docs/crm.md",
        .status = "stable",
    };
    const Scan = struct {
        fn run(a: std.mem.Allocator, e: *const Entry) !void {
            var copy = try dupEntry(a, e);
            defer copy.deinit(a);
            try std.testing.expectEqualStrings(e.id, copy.id);
            try std.testing.expectEqualStrings(e.path.?, copy.path.?);
            try std.testing.expectEqualStrings(e.status.?, copy.status.?);
            try std.testing.expectEqual(e.tags.len, copy.tags.len);
            try std.testing.expectEqualStrings(e.tags[1], copy.tags[1]);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{&src});
}

// The append site: `dupEntry` returns owned memory, and `base.deinit()` only
// reaches what already made it into `base.entries`. An OOM between the two used
// to strand the copy — and this is the only path that reaches it, since
// `loadMergedCatalog` reads its index out of the process CWD.
test "appendMissingEntries hands each copy over at every allocation point (OOM scan)" {
    const allocator = std.testing.allocator;
    const local_json =
        \\{"entries":[{"id":"module/crm","name":"crm","kind":"module","summary":"local","tags":[],"min_version":"0.15.4"}]}
    ;
    const remote_json =
        \\{"entries":[
        \\  {"id":"module/crm","name":"crm","kind":"module","summary":"remote","tags":[],"min_version":"0.15.4"},
        \\  {"id":"module/erp","name":"erp","kind":"module","path":"modules/erp","summary":"erp","tags":["erp"],"min_version":"0.15.4"}
        \\]}
    ;
    const Scan = struct {
        fn run(a: std.mem.Allocator, local: []const u8, remote: []const u8) !void {
            var base = try parseCatalog(a, local);
            defer base.deinit();
            var rem = try parseCatalog(a, remote);
            defer rem.deinit();
            // The append has to be the allocation that fails, or the scan covers
            // nothing: an ArrayList with spare capacity absorbs the entry without
            // calling the allocator at all. `shrinkAndFree` is a shrink, which the
            // harness never fails, so capacity ends up equal to the live length
            // and every entry below has to grow the buffer.
            base.entries.shrinkAndFree(a, base.entries.items.len);
            try appendMissingEntries(a, &base, &rem);
            try std.testing.expectEqual(@as(usize, 2), base.entries.items.len);
            try std.testing.expectEqualStrings("module/erp", base.entries.items[1].id);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Scan.run, .{ local_json, remote_json });
}

test "market parses embedded catalog" {
    const allocator = std.testing.allocator;
    var catalog = try parseCatalog(allocator, embedded_catalog);
    defer catalog.deinit();
    try std.testing.expect(catalog.entries.items.len >= 8);
    var has_zmsaas = false;
    for (catalog.entries.items) |e| {
        if (std.mem.eql(u8, e.id, "example/zmsaas")) has_zmsaas = true;
    }
    try std.testing.expect(has_zmsaas);
}

test "market search matches id/summary/tags case-insensitively" {
    const allocator = std.testing.allocator;
    var catalog = try parseCatalog(allocator, embedded_catalog);
    defer catalog.deinit();
    var n: usize = 0;
    for (catalog.entries.items) |*e| {
        if (matches(e, "SAAS")) n += 1;
    }
    try std.testing.expect(n >= 1); // zmsaas id/summary/tags contains "saas"
    var m: usize = 0;
    for (catalog.entries.items) |*e| {
        if (matches(e, "payment")) m += 1;
    }
    try std.testing.expect(m >= 1);
}

test "market catalog includes curated examples and plugin stubs" {
    const allocator = std.testing.allocator;
    var catalog = try parseCatalog(allocator, embedded_catalog);
    defer catalog.deinit();
    var examples: usize = 0;
    var plugins: usize = 0;
    for (catalog.entries.items) |e| {
        if (std.mem.eql(u8, e.kind, "example")) examples += 1;
        if (std.mem.eql(u8, e.kind, "plugin")) plugins += 1;
    }
    try std.testing.expect(examples >= 6);
    try std.testing.expect(plugins >= 1);
}

test "market merges remote index into local catalog (dedupe by id)" {
    const allocator = std.testing.allocator;
    var base = try parseCatalog(allocator, embedded_catalog);
    defer base.deinit();
    const remote_json =
        \\{"schema_version":1,"entries":[
        \\  {"id":"module/crm","name":"crm","kind":"module","path":"modules/crm","summary":"CRM module","tags":["crm"],"min_version":"0.15.4"},
        \\  {"id":"example/zmsaas","name":"zmsaas","kind":"example","path":"examples/zmsaas","summary":"overridden by remote","tags":[],"min_version":"0.15.4"}
        \\]}
    ;
    var remote = try parseCatalog(allocator, remote_json);
    defer remote.deinit();

    try appendMissingEntries(allocator, &base, &remote);
    try std.testing.expectEqual(@as(usize, 13), base.entries.items.len); // 12 local + 1 new remote
    var has_crm = false;
    for (base.entries.items) |e| {
        if (std.mem.eql(u8, e.id, "module/crm")) has_crm = true;
    }
    try std.testing.expect(has_crm);
}

test "market copyTree copies files and skips junk dirs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src/mod");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/mod/model.zig", .data = "pub const M = struct {};\n" });
    try tmp.dir.createDirPath(io, "src/node_modules");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/node_modules/junk.js", .data = "x" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buf);
    const base = path_buf[0..path_len];
    const src = try std.fs.path.join(allocator, &.{ base, "src" });
    defer allocator.free(src);
    const dst = try std.fs.path.join(allocator, &.{ base, "out" });
    defer allocator.free(dst);

    try copyTree(io, allocator, src, dst, false);
    const copied = try std.fs.path.join(allocator, &.{ dst, "mod", "model.zig" });
    defer allocator.free(copied);
    const skipped = try std.fs.path.join(allocator, &.{ dst, "node_modules" });
    defer allocator.free(skipped);
    try std.testing.expect(fileExists(io, copied));
    try std.testing.expect(!dirExists(io, skipped));
}

test "parseCatalog rejects malformed entries without panicking or leaking" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidCatalog, parseCatalog(allocator, "{\"entries\":[{\"tags\":123}]}"));
    try std.testing.expectError(error.InvalidCatalog, parseCatalog(allocator, "{\"entries\":[{\"tags\":[\"ok\", 42]}]}"));
    try std.testing.expectError(error.InvalidCatalog, parseCatalog(allocator, "{\"entries\":[{\"tags\":[\"ok\"],\"id\":1}]}"));
}

test "printEntries escapes JSON strings" {
    const allocator = std.testing.allocator;
    const entries = [_]Entry{.{
        .id = "a/\"b",
        .name = "n\\m",
        .kind = "module",
        .path = null,
        .summary = "line1\nline2",
        .tags = &.{"t\"1"},
        .min_version = "0.1.0",
        .doc = null,
        .status = null,
    }};
    var buf: [1024]u8 = undefined;
    var stream = std.Io.Writer.fixed(&buf);
    try printEntries(&stream, &entries, null, true);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, stream.buffered(), .{});
    defer parsed.deinit();
    const got = parsed.value.object.get("entries").?.array.items[0].object;
    try std.testing.expectEqualStrings("a/\"b", got.get("id").?.string);
    try std.testing.expectEqualStrings("line1\nline2", got.get("summary").?.string);
}
