// Incremental Generation — SHA256 hash tracking for generated file manifest
const std = @import("std");
const Io = std.Io;

pub const HASH_FILE_NAME = ".zmodu/generated_hashes.json";

pub const HashEntry = struct {
    path: []const u8,
    hash: [64]u8,
};

/// Compute SHA256 hex digest of content.
pub fn sha256Hex(content: []const u8) [64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(content, &hash, .{});
    var hex: [64]u8 = undefined;
    const hex_chars = "0123456789abcdef";
    for (hash, 0..) |byte, i| {
        hex[i * 2] = hex_chars[byte >> 4];
        hex[i * 2 + 1] = hex_chars[byte & 0x0f];
    }
    return hex;
}

/// Check if a file matches its stored hash in the manifest.
/// Returns true if unchanged (hash matches), false if modified or not in manifest.
pub fn isUnchanged(allocator: std.mem.Allocator, io: Io, project_dir: []const u8, relative_path: []const u8, manifest_files: *const std.StringHashMap([64]u8)) bool {
    const stored_hash = manifest_files.get(relative_path) orelse return false;

    var full_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const full_path = std.fmt.bufPrint(&full_path_buf, "{s}/{s}", .{ project_dir, relative_path }) catch return false;

    const content = Io.Dir.cwd().readFileAlloc(io, full_path, allocator, Io.Limit.limited(10 * 1024 * 1024)) catch return false;
    defer allocator.free(content);

    const current_hash = sha256Hex(content);
    return std.mem.eql(u8, &stored_hash, &current_hash);
}

/// Save a hash manifest to the project's .zmodu/generated_hashes.json.
pub fn saveManifest(allocator: std.mem.Allocator, io: Io, project_dir: []const u8, entries: []const HashEntry, version: []const u8) !void {
    // Ensure .zmodu/ dir exists
    var dotmodu_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dotmodu_path = try std.fmt.bufPrint(&dotmodu_buf, "{s}/.zmodu", .{project_dir});
    Io.Dir.cwd().createDirPath(io, dotmodu_path) catch |err| {
        if (err != error.PathAlreadyExists) return err;
    };

    const path = try allocator.print("{s}/{s}", .{ project_dir, HASH_FILE_NAME });
    defer allocator.free(path);

    // Build JSON manually with full RFC 8259 string escaping.
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);

    try buf.appendSlice(allocator, "{\n  \"generated_at\": \"2026-01-01T00:00:00Z\",\n  \"zmodu_version\": \"");
    try appendJsonEscaped(allocator, &buf, version);
    try buf.appendSlice(allocator, "\",\n  \"files\": {\n");
    for (entries, 0..) |entry, i| {
        try buf.appendSlice(allocator, "    \"");
        try appendJsonEscaped(allocator, &buf, entry.path);
        try buf.appendSlice(allocator, "\": \"");
        try buf.appendSlice(allocator, &entry.hash);
        try buf.appendSlice(allocator, "\"");
        if (i < entries.len - 1) try buf.appendSlice(allocator, ",");
        try buf.appendSlice(allocator, "\n");
    }
    try buf.appendSlice(allocator, "  }\n}\n");

    // Atomic write: write to a unique temp file in `.zmodu/` then rename so a
    // crash or concurrent writer never leaves a half-written manifest on disk.
    var nonce: [8]u8 = undefined;
    try std.Io.randomSecure(io, &nonce);
    var nonce_hex: [16]u8 = undefined;
    const hex_chars = "0123456789abcdef";
    for (nonce, 0..) |b, i| {
        nonce_hex[i * 2] = hex_chars[b >> 4];
        nonce_hex[i * 2 + 1] = hex_chars[b & 0x0f];
    }
    const tmp_path = try allocator.print("{s}.tmp.{s}", .{ path, &nonce_hex });
    defer allocator.free(tmp_path);

    const cwd = Io.Dir.cwd();
    errdefer cwd.deleteFile(io, tmp_path) catch |err| {
        std.log.debug("incremental: failed to remove temp manifest '{s}': {s}", .{ tmp_path, @errorName(err) });
    };
    {
        const file = try cwd.createFile(io, tmp_path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, buf.items);
    }
    try Io.Dir.rename(cwd, tmp_path, cwd, path, io);
}

fn appendJsonEscaped(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), s: []const u8) !void {
    const hex_chars = "0123456789abcdef";
    for (s) |c| {
        switch (c) {
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '"' => try buf.appendSlice(allocator, "\\\""),
            '\n' => try buf.appendSlice(allocator, "\\n"),
            '\r' => try buf.appendSlice(allocator, "\\r"),
            '\t' => try buf.appendSlice(allocator, "\\t"),
            else => if (c < 0x20) {
                const esc = [6]u8{ '\\', 'u', '0', '0', hex_chars[c >> 4], hex_chars[c & 0x0f] };
                try buf.appendSlice(allocator, &esc);
            } else {
                try buf.append(allocator, c);
            },
        }
    }
}

/// Load hash manifest from disk. Returns an empty map if the file doesn't exist.
/// The map's keys are allocated: release them with `freeManifest`, not `deinit`.
pub fn loadManifest(allocator: std.mem.Allocator, io: Io, project_dir: []const u8) std.StringHashMap([64]u8) {
    var map = std.StringHashMap([64]u8).init(allocator);

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ project_dir, HASH_FILE_NAME }) catch return map;

    const content = Io.Dir.cwd().readFileAlloc(io, path, allocator, Io.Limit.limited(10 * 1024 * 1024)) catch return map;
    defer allocator.free(content);

    parseManifest(allocator, content, &map) catch {
        // The keys are separate allocations (`freeManifest` releases them), so
        // dropping the entries without freeing them would strand every key read
        // before the failure. The entries array is kept and released by
        // `freeManifest` via `map.deinit`.
        var keys = map.keyIterator();
        while (keys.next()) |key| allocator.free(key.*);
        map.clearRetainingCapacity();
    };

    return map;
}

/// Free a map from `loadManifest`: its keys are separate allocations that
/// `std.StringHashMap.deinit` does not know about.
pub fn freeManifest(allocator: std.mem.Allocator, map: *std.StringHashMap([64]u8)) void {
    var keys = map.keyIterator();
    while (keys.next()) |key| allocator.free(key.*);
    map.deinit();
}

/// Parse the `"files"` object out of a manifest JSON body.
/// Only entries inside `"files"` whose value is a valid 64-character hex string
/// are loaded; malformed/truncated JSON returns an error so callers treat the
/// manifest as empty rather than partially trusting corrupted data.
fn parseManifest(allocator: std.mem.Allocator, raw_content: []const u8, map: *std.StringHashMap([64]u8)) !void {
    const content = if (std.mem.startsWith(u8, raw_content, "\xef\xbb\xbf"))
        raw_content[3..]
    else
        raw_content;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, content, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidManifest;
    const files_val = parsed.value.object.get("files") orelse return error.InvalidManifest;
    if (files_val != .object) return error.InvalidManifest;

    var it = files_val.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .string) continue;
        const value = entry.value_ptr.string;
        if (!isValidSha256Hex(value)) continue;

        var hash: [64]u8 = undefined;
        @memcpy(&hash, value);

        const key = entry.key_ptr.*;
        if (map.getPtr(key)) |existing| {
            existing.* = hash;
            continue;
        }
        // The key copy is built before the `put` instead of inside its argument
        // list: `map` holds its keys as separate allocations, so a `put` that
        // refuses the entry would strand the copy. The guard is scoped to this
        // iteration and disarms at the hand-over.
        const owned = try allocator.dupe(u8, key);
        errdefer allocator.free(owned);
        try map.putNoClobber(owned, hash);
    }
}

fn isValidSha256Hex(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

// ── Tests ──

test "sha256Hex produces consistent 64-char hex" {
    const hash = sha256Hex("hello");
    try std.testing.expectEqual(@as(usize, 64), hash.len);
    const hash2 = sha256Hex("hello");
    try std.testing.expectEqualStrings(&hash, &hash2);
    const hash3 = sha256Hex("world");
    try std.testing.expect(!std.mem.eql(u8, &hash, &hash3));
}

test "sha256Hex different inputs produce different hashes" {
    const a = sha256Hex("aaa");
    const b = sha256Hex("bbb");
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
}

test "manifest round-trips through saveManifest/loadManifest" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir);

    const body = "pub const x = 1;\n";
    const entries = [_]HashEntry{
        .{ .path = "src/main.zig", .hash = sha256Hex(body) },
        .{ .path = "build.zig.zon", .hash = sha256Hex("zon") },
        .{ .path = ".claude/skills/a/SKILL.md", .hash = sha256Hex("skill") },
    };
    // Any string works here — the manifest only stores it. Deliberately not
    // version-shaped: a `0.x.y` literal in this package reads as a hard-coded
    // release version to `scripts/check-version.sh` and fails the gate on the
    // next bump.
    try saveManifest(allocator, io, dir, &entries, "test");

    var manifest = loadManifest(allocator, io, dir);
    defer freeManifest(allocator, &manifest);

    try std.testing.expectEqual(entries.len, manifest.count());
    for (entries) |entry| {
        try std.testing.expectEqualDeep(entry.hash, manifest.get(entry.path).?);
    }
    try std.testing.expect(manifest.get("generated_at") == null);
    try std.testing.expect(manifest.get("files") == null);
}

test "loadManifest balances every allocation it makes (OOM at each point)" {
    // `loadManifest` swallows a parse failure on purpose (an unreadable manifest
    // means "nothing is ours", so everything gets regenerated), which is exactly
    // why the leak cannot be caught with `checkAllAllocationFailures` — the OOM
    // never reaches the harness. Drive a `FailingAllocator` by hand instead:
    // every injected failure must leave bytes-in == bytes-out, whether the
    // manifest came back full, partial or empty.
    const backing = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir = try tmp.dir.realPathFileAlloc(io, ".", backing);
    defer backing.free(dir);

    const entries = [_]HashEntry{
        .{ .path = "src/main.zig", .hash = sha256Hex("a") },
        .{ .path = "src/other.zig", .hash = sha256Hex("b") },
        .{ .path = "build.zig.zon", .hash = sha256Hex("c") },
    };
    try saveManifest(backing, io, dir, &entries, "test");

    // A clean run counts the allocation points the read + parse touch.
    var probe = std.testing.FailingAllocator.init(backing, .{});
    {
        var manifest = loadManifest(probe.allocator(), io, dir);
        freeManifest(probe.allocator(), &manifest);
    }
    const points = probe.alloc_index;
    try std.testing.expect(points >= entries.len);

    var fail: usize = 0;
    while (fail < points) : (fail += 1) {
        var fa = std.testing.FailingAllocator.init(backing, .{ .fail_index = fail });
        var manifest = loadManifest(fa.allocator(), io, dir);
        freeManifest(fa.allocator(), &manifest);
        try std.testing.expectEqual(fa.allocated_bytes, fa.freed_bytes);
    }
}

test "loadManifest reports nothing for an absent manifest" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir);

    var manifest = loadManifest(allocator, io, dir);
    defer freeManifest(allocator, &manifest);
    try std.testing.expectEqual(@as(usize, 0), manifest.count());
}

test "isUnchanged tells our file from an edited one" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir);

    const original = "pub const untouched = true;\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "model.zig", .data = original });

    const entries = [_]HashEntry{
        .{ .path = "model.zig", .hash = sha256Hex(original) },
        .{ .path = "missing.zig", .hash = sha256Hex("gone") },
    };
    try saveManifest(allocator, io, dir, &entries, "test");

    var manifest = loadManifest(allocator, io, dir);
    defer freeManifest(allocator, &manifest);

    try std.testing.expect(isUnchanged(allocator, io, dir, "model.zig", &manifest));
    try std.testing.expect(!isUnchanged(allocator, io, dir, "missing.zig", &manifest));
    try std.testing.expect(!isUnchanged(allocator, io, dir, "never-seen.zig", &manifest));

    // Hand edit → no longer ours.
    try tmp.dir.writeFile(io, .{ .sub_path = "model.zig", .data = "// mine\n" ++ original });
    try std.testing.expect(!isUnchanged(allocator, io, dir, "model.zig", &manifest));
}

test "manifest escapes version and control chars and round-trips escaped paths" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir);

    const entries = [_]HashEntry{
        .{ .path = "src\\win\\file.zig", .hash = sha256Hex("win") },
        .{ .path = "weird\"name\t\x01.zig", .hash = sha256Hex("ctrl") },
    };
    try saveManifest(allocator, io, dir, &entries, "v\"1\n2");

    var manifest = loadManifest(allocator, io, dir);
    defer freeManifest(allocator, &manifest);

    try std.testing.expectEqual(@as(usize, 2), manifest.count());
    try std.testing.expectEqualDeep(entries[0].hash, manifest.get("src\\win\\file.zig").?);
    try std.testing.expectEqualDeep(entries[1].hash, manifest.get("weird\"name\t\x01.zig").?);
}

test "loadManifest ignores non-files 64-char strings, non-hex hashes, and corrupt JSON" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir);

    try tmp.dir.createDirPath(io, ".zmodu");
    const good_hash = sha256Hex("ok");
    const bad_hex = "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz";
    const json_with_bom = try allocator.print(
        "\xef\xbb\xbf{{\"zmodu_version\":\"{s}\",\"files\":{{\"a.zig\":\"{s}\",\"b.zig\":\"{s}\"}}}}\n",
        .{ &good_hash, &good_hash, bad_hex },
    );
    defer allocator.free(json_with_bom);
    try tmp.dir.writeFile(io, .{ .sub_path = HASH_FILE_NAME, .data = json_with_bom });

    var m1 = loadManifest(allocator, io, dir);
    defer freeManifest(allocator, &m1);
    try std.testing.expectEqual(@as(usize, 1), m1.count());
    try std.testing.expect(m1.get("a.zig") != null);
    try std.testing.expect(m1.get("b.zig") == null);
    try std.testing.expect(m1.get("zmodu_version") == null);

    // Truncated / corrupt JSON returns an empty manifest without leaking.
    try tmp.dir.writeFile(io, .{ .sub_path = HASH_FILE_NAME, .data = "{\"files\":{\"a.zig\":\"" });
    var m2 = loadManifest(allocator, io, dir);
    defer freeManifest(allocator, &m2);
    try std.testing.expectEqual(@as(usize, 0), m2.count());
}
