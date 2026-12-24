//! `multipart/form-data` parsing — file uploads and mixed forms, in memory,
//! with the limits that keep an upload endpoint from being a memory bomb.
//!
//! ```zig
//! // inside a handler
//! var form = try ctx.multipart(.{});
//! defer form.deinit();
//! const title = form.value("title");                    // text field
//! if (form.file("avatar")) |f| { ... f.data, f.filename ... }
//! ```
//!
//! Ownership: every string in `Part` and the parts themselves belong to the
//! `Form`; call `deinit()` when done. Parsing keeps the whole body in memory
//! (the framework already buffers the request), so the `Config` limits are the
//! real protection — set `max_total_bytes` to what your upload endpoint should
//! ever accept, and let `413`/`400` surface rather than allocating blindly.
//!
//! **Order of limits (the trap):** the request body is rejected with `413` by
//! `Server.Config.max_body_size` (default 8 MB) while it is still being read —
//! *before* `parse` is ever called, so before any `Config` limit here is
//! consulted. The defaults (part 8 MB, total 32 MB) therefore cannot fire on a
//! default server: the body never gets that far. Raising these numbers without
//! raising `max_body_size` changes nothing. Use `Config.forBodyLimit` to set the
//! pair from one number, and see `BEST_PRACTICES.md`「上传与 multipart」.
//!
//! ```zig
//! var server = zmodu.http.Server.initWithConfig(io, alloc, .{ .max_body_size = 64 << 20 });
//! const cfg = zmodu.http.Multipart.Config.forBodyLimit(64 << 20);
//! ```
//!
//! Streaming large uploads straight to disk is deliberately out of scope: the
//! request body is already buffered by the parser, so a streaming API would
//! pretend to save memory it cannot save.

const std = @import("std");

pub const Config = struct {
    /// Maximum number of parts (text + file).
    max_parts: usize = 64,
    /// Maximum size of a single part's data.
    max_part_bytes: usize = 8 * 1024 * 1024,
    /// Maximum size across all parts. Only reachable once the server accepts a
    /// body this large — `Server.Config.max_body_size` (default 8 MB) rejects
    /// first, see the module doc.
    max_total_bytes: usize = 32 * 1024 * 1024,

    /// Limits subdivided from a server body limit, so the two numbers cannot
    /// disagree: one part may use the whole body, parts together may not exceed
    /// it. Pass the same value you gave `Server.Config.max_body_size`.
    pub fn forBodyLimit(body_limit: usize) Config {
        return .{
            .max_part_bytes = body_limit,
            .max_total_bytes = body_limit,
        };
    }
};

test "Config.forBodyLimit keeps the multipart limits inside the body limit" {
    const cfg = Config.forBodyLimit(64 << 20);
    try std.testing.expectEqual(@as(usize, 64 << 20), cfg.max_total_bytes);
    try std.testing.expectEqual(@as(usize, 64 << 20), cfg.max_part_bytes);
    // A part cannot claim more than the total, which is what keeps the pair
    // consistent when the body limit is raised.
    try std.testing.expect(cfg.max_part_bytes <= cfg.max_total_bytes);
}

/// Failures `parse` reports for a request body.
///
/// `src/api/Extract.zig` (`extractMultipart`) is the reference consumer and turns
/// them into statuses: 415 for `NotMultipart`, 413 for the size errors, 400 for
/// everything else. `Allocator.Error` is deliberately not rendered there — it is a
/// 500 owned by the server's error path, not a client mistake.
pub const Error = error{
    /// `Content-Type` is not `multipart/form-data` at all. Answer 415 and tell the
    /// client the expected media type.
    NotMultipart,
    /// `Content-Type` says multipart/form-data but carries no `boundary=`
    /// parameter, so parts cannot be framed. Answer 400.
    MissingBoundary,
    /// The body does not match its own framing: no opening `--boundary`, no
    /// blank line between part headers and payload, or no closing delimiter.
    /// Answer 400.
    MalformedPart,
    /// More parts than `Config.max_parts`. Answer 400, or raise the cap if the
    /// endpoint legitimately accepts more.
    TooManyParts,
    /// A single part's payload exceeds `Config.max_part_bytes`. Answer 413.
    PartTooLarge,
    /// The whole body exceeds `Config.max_total_bytes`. Answer 413 — and remember
    /// `Server.Config.max_body_size` is checked first, so this one may never fire
    /// unless the two limits are kept in sync via `Config.forBodyLimit`.
    PayloadTooLarge,
} || std.mem.Allocator.Error;

pub const Part = struct {
    /// Field name from `Content-Disposition`.
    name: []const u8,
    /// Present only for file parts.
    filename: ?[]const u8 = null,
    /// `Content-Type` of this part, when the client sent one.
    content_type: ?[]const u8 = null,
    /// The part's data (for a file part: the file bytes).
    data: []const u8,
};

pub const Form = struct {
    allocator: std.mem.Allocator,
    parts: std.ArrayList(Part) = .empty,

    pub fn deinit(self: *Form) void {
        for (self.parts.items) |p| {
            self.allocator.free(p.name);
            self.allocator.free(p.data);
            if (p.filename) |f| self.allocator.free(f);
            if (p.content_type) |c| self.allocator.free(c);
        }
        self.parts.deinit(self.allocator);
        self.* = undefined;
    }

    /// Value of the first **non-file** part with this name (file parts have a
    /// `filename` and are skipped so a text lookup cannot silently return a
    /// blob).
    pub fn value(self: *const Form, name: []const u8) ?[]const u8 {
        for (self.parts.items) |p| {
            if (p.filename == null and std.mem.eql(u8, p.name, name)) return p.data;
        }
        return null;
    }

    /// First file part with this field name.
    pub fn file(self: *const Form, name: []const u8) ?*const Part {
        for (self.parts.items) |*p| {
            if (p.filename != null and std.mem.eql(u8, p.name, name)) return p;
        }
        return null;
    }

    /// Every part with this name, text or file.
    pub fn count(self: *const Form, name: []const u8) usize {
        var n: usize = 0;
        for (self.parts.items) |p| {
            if (std.mem.eql(u8, p.name, name)) n += 1;
        }
        return n;
    }

    /// Text fields as a map (file parts excluded) — the bridge to
    /// `Context.bindStringMap`, so `bindMultipart` reuses the same binding
    /// contract as `bindForm`.
    pub fn textFields(self: *const Form, allocator: std.mem.Allocator) !std.StringHashMap([]const u8) {
        var map = std.StringHashMap([]const u8).init(allocator);
        errdefer map.deinit();
        for (self.parts.items) |p| {
            if (p.filename != null) continue;
            if (map.contains(p.name)) continue; // first wins, like value()
            try map.put(p.name, p.data);
        }
        return map;
    }
};

fn isMultipartMediaType(content_type: []const u8) bool {
    const semi = std.mem.indexOfScalar(u8, content_type, ';') orelse content_type.len;
    const media = std.mem.trim(u8, content_type[0..semi], " \t");
    return std.ascii.eqlIgnoreCase(media, "multipart/form-data");
}

/// Extract the boundary token from a `Content-Type` header value.
/// Media type and parameter names are matched case-insensitively per RFC 2045/9110.
pub fn boundaryFrom(content_type: []const u8) ?[]const u8 {
    if (!isMultipartMediaType(content_type)) return null;
    const semi = std.mem.indexOfScalar(u8, content_type, ';') orelse return null;
    var it = std.mem.splitScalar(u8, content_type[semi + 1 ..], ';');
    while (it.next()) |raw_param| {
        const param = std.mem.trim(u8, raw_param, " \t");
        const eq = std.mem.indexOfScalar(u8, param, '=') orelse continue;
        const key = std.mem.trim(u8, param[0..eq], " \t");
        if (!std.ascii.eqlIgnoreCase(key, "boundary")) continue;
        var rest = std.mem.trim(u8, param[eq + 1 ..], " \t");
        if (rest.len == 0) return null;
        if (rest[0] == '"') {
            const end = std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse return null;
            rest = rest[1..end];
        } else {
            var end: usize = 0;
            while (end < rest.len and rest[end] != ' ' and rest[end] != '\t') end += 1;
            rest = rest[0..end];
        }
        if (rest.len == 0) return null;
        if (std.mem.indexOfAny(u8, rest, "\r\n") != null) return null;
        return rest;
    }
    return null;
}

/// Parse a multipart body. `content_type` is the request's `Content-Type`.
pub fn parse(allocator: std.mem.Allocator, body: []const u8, content_type: []const u8, config: Config) Error!Form {
    const boundary = boundaryFrom(content_type) orelse {
        return if (!isMultipartMediaType(content_type))
            Error.NotMultipart
        else
            Error.MissingBoundary;
    };
    if (config.max_total_bytes > 0 and body.len > config.max_total_bytes) return Error.PayloadTooLarge;

    const delim = try allocator.print("--{s}", .{boundary});
    defer allocator.free(delim);

    var form = Form{ .allocator = allocator };
    errdefer form.deinit();

    // Walk `--boundary` occurrences; the payload of a part is everything up to
    // the next delimiter (minus its trailing CRLF).
    var pos: usize = std.mem.indexOf(u8, body, delim) orelse return Error.MalformedPart;
    while (true) {
        pos += delim.len;
        // Closing delimiter is `--boundary--`.
        if (pos + 1 < body.len and body[pos] == '-' and body[pos + 1] == '-') break;
        // Skip CRLF after the delimiter; a bare LF is tolerated.
        if (pos < body.len and body[pos] == '\r') pos += 1;
        if (pos < body.len and body[pos] == '\n') pos += 1;

        if (form.parts.items.len >= config.max_parts) return Error.TooManyParts;

        // Pick whichever header terminator (`\r\n\r\n` or `\n\n`) occurs first
        // so a later part's `\r\n\r\n` cannot swallow an earlier `\n\n` part.
        const crlf_end = std.mem.indexOf(u8, body[pos..], "\r\n\r\n");
        const lf_end = std.mem.indexOf(u8, body[pos..], "\n\n");
        const header_end: usize = blk: {
            if (crlf_end) |c| {
                if (lf_end) |l| break :blk if (l < c) l else c;
                break :blk c;
            }
            break :blk lf_end orelse return Error.MalformedPart;
        };
        const sep_len: usize = if (crlf_end != null and (lf_end == null or crlf_end.? <= lf_end.?)) 4 else 2;
        const headers = body[pos .. pos + header_end];
        const data_start = pos + header_end + sep_len;

        const next = std.mem.indexOf(u8, body[data_start..], delim) orelse return Error.MalformedPart;
        var data_end = data_start + next;
        // Strip the CRLF/LF that belongs to the delimiter line, never stepping
        // back before `data_start` on an empty part (`next == 0`).
        if (next >= 2 and body[data_end - 2] == '\r' and body[data_end - 1] == '\n') {
            data_end -= 2;
        } else if (next >= 1 and body[data_end - 1] == '\n') {
            data_end -= 1;
        }

        const data = body[data_start..data_end];
        if (config.max_part_bytes > 0 and data.len > config.max_part_bytes) return Error.PartTooLarge;

        const disposition = headerValue(headers, "content-disposition") orelse return Error.MalformedPart;
        const name = dispositionParam(disposition, "name") orelse return Error.MalformedPart;
        const filename = dispositionParam(disposition, "filename");
        const part_type = headerValue(headers, "content-type");

        const name_copy = try allocator.dupe(u8, name);
        errdefer allocator.free(name_copy);
        const filename_copy = if (filename) |f| try allocator.dupe(u8, f) else null;
        errdefer if (filename_copy) |f| allocator.free(f);
        const part_type_copy = if (part_type) |c| try allocator.dupe(u8, c) else null;
        errdefer if (part_type_copy) |c| allocator.free(c);
        const data_copy = try allocator.dupe(u8, data);
        errdefer allocator.free(data_copy);

        try form.parts.append(allocator, .{
            .name = name_copy,
            .filename = filename_copy,
            .content_type = part_type_copy,
            .data = data_copy,
        });

        pos = data_start + next;
    }

    return form;
}

/// Case-insensitive header lookup over a raw header block.
pub fn headerValue(headers: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, headers, '\n');
    while (it.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), name)) continue;
        return std.mem.trim(u8, line[colon + 1 ..], " ");
    }
    return null;
}

/// Extract `key="value"` (or `key=value`) from a `Content-Disposition` value
/// (parameter names matched case-insensitively per RFC 6266/9110).
pub fn dispositionParam(disposition: []const u8, key: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i + key.len < disposition.len) : (i += 1) {
        const before_ok = i == 0 or disposition[i - 1] == ';' or disposition[i - 1] == ' ' or disposition[i - 1] == '\t';
        if (before_ok and disposition[i + key.len] == '=' and std.ascii.eqlIgnoreCase(disposition[i .. i + key.len], key)) {
            var rest = disposition[i + key.len + 1 ..];
            if (rest.len > 0 and rest[0] == '"') {
                const end = std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse return null;
                return rest[1..end];
            }
            var end: usize = 0;
            while (end < rest.len and rest[end] != ';' and rest[end] != ' ' and rest[end] != '\t') end += 1;
            rest = rest[0..end];
            return if (rest.len > 0) rest else null;
        }
    }
    return null;
}

const testing = std.testing;

test "boundary and disposition parsing" {
    try testing.expectEqualStrings("----WebKitFormBoundaryABC", boundaryFrom("multipart/form-data; boundary=----WebKitFormBoundaryABC").?);
    try testing.expectEqualStrings("xyz", boundaryFrom("multipart/form-data; boundary=\"xyz\"").?);
    try testing.expectEqualStrings("abc", boundaryFrom("multipart/form-data; charset=utf-8; boundary=abc; foo=bar").?);
    try testing.expect(boundaryFrom("multipart/form-data") == null);
    try testing.expect(boundaryFrom("application/json") == null);

    try testing.expectEqualStrings("avatar", dispositionParam("form-data; name=\"avatar\"; filename=\"a.png\"", "name").?);
    try testing.expectEqualStrings("a.png", dispositionParam("form-data; name=\"avatar\"; filename=\"a.png\"", "filename").?);
    try testing.expect(dispositionParam("form-data; name=\"x\"", "filename") == null);
    // `name` must not match inside another parameter (`filename`).
    try testing.expectEqualStrings("n", dispositionParam("form-data; filename=\"f\"; name=\"n\"", "name").?);
}

test "parse a mixed form with a file part" {
    const allocator = testing.allocator;
    const body =
        "--BND\r\n" ++
        "Content-Disposition: form-data; name=\"title\"\r\n" ++
        "\r\n" ++
        "Quarterly report\r\n" ++
        "--BND\r\n" ++
        "Content-Disposition: form-data; name=\"avatar\"; filename=\"a.png\"\r\n" ++
        "Content-Type: image/png\r\n" ++
        "\r\n" ++
        "\x89PNG\r\n" ++
        "--BND--\r\n";

    var form = try parse(allocator, body, "multipart/form-data; boundary=BND", .{});
    defer form.deinit();

    try testing.expectEqual(@as(usize, 2), form.parts.items.len);
    try testing.expectEqualStrings("Quarterly report", form.value("title").?);
    try testing.expect(form.file("title") == null); // text lookup skips blobs
    const f = form.file("avatar").?;
    try testing.expectEqualStrings("a.png", f.filename.?);
    try testing.expectEqualStrings("image/png", f.content_type.?);
    try testing.expectEqualStrings("\x89PNG", f.data);
    // The payload kept its own CRLF, the delimiter's CRLF was stripped.
    try testing.expect(std.mem.indexOf(u8, f.data, "\r\n--") == null);
}

test "parse rejects non-multipart, missing boundary and oversized parts" {
    const allocator = testing.allocator;
    try testing.expectError(Error.NotMultipart, parse(allocator, "", "application/json", .{}));
    try testing.expectError(Error.MissingBoundary, parse(allocator, "", "multipart/form-data", .{}));

    const body = "--B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n12345\r\n--B--\r\n";
    try testing.expectError(Error.PartTooLarge, parse(allocator, body, "multipart/form-data; boundary=B", .{ .max_part_bytes = 3 }));
    try testing.expectError(Error.PayloadTooLarge, parse(allocator, body, "multipart/form-data; boundary=B", .{ .max_total_bytes = 4 }));
    try testing.expectError(Error.TooManyParts, parse(allocator, body, "multipart/form-data; boundary=B", .{ .max_parts = 0 }));

    // A part without Content-Disposition is malformed, not silently dropped.
    const bad = "--B\r\nContent-Type: text/plain\r\n\r\nx\r\n--B--\r\n";
    try testing.expectError(Error.MalformedPart, parse(allocator, bad, "multipart/form-data; boundary=B", .{}));
}

test "textFields bridge feeds the loose struct binder" {
    const allocator = testing.allocator;
    const body =
        "--B\r\nContent-Disposition: form-data; name=\"full_name\"\r\n\r\nZhang San\r\n" ++
        "--B\r\nContent-Disposition: form-data; name=\"age\"\r\n\r\n42\r\n" ++
        "--B\r\nContent-Disposition: form-data; name=\"avatar\"; filename=\"a.txt\"\r\n\r\nblob\r\n" ++
        "--B--\r\n";
    var form = try parse(allocator, body, "multipart/form-data; boundary=B", .{});
    defer form.deinit();

    var map = try form.textFields(allocator);
    defer map.deinit();
    try testing.expectEqualStrings("Zhang San", map.get("full_name").?);
    try testing.expectEqual(@as(usize, 2), map.count()); // file part excluded
}

// ── Fuzz: the body parser only errors or succeeds ──────────────────────────
//
// `parse` consumes the whole body of an upload request: any outcome — a Form
// or a refusal — is a pass; a crash, an out-of-bounds read or a leak is not.
// The boundary is a fixed constant so the mutator starts next to real framing
// instead of having to guess a token. The limits are sized to the harness
// buffer (not the 8 MB defaults) so the size-refusal paths are in reach of a
// 4 KiB input, and the testing allocator is what turns a missed free inside
// `parse` into a failed replay.

fn fuzzMultipartBody(_: void, smith: *std.testing.Smith) !void {
    var body: [4096]u8 = undefined;
    smith.bytes(&body);

    var form = parse(std.testing.allocator, &body, "multipart/form-data; boundary=ZmFzZBoundary", .{
        .max_parts = 8,
        .max_part_bytes = 1024,
        .max_total_bytes = 2048,
    }) catch return;
    form.deinit();
}

test "fuzz: multipart body parser only errors or succeeds on arbitrary bytes" {
    const corpus = [_][]const u8{
        // A well-formed single text part.
        "--ZmFzZBoundary\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\nhello\r\n--ZmFzZBoundary--\r\n",
        // A mixed form: text part + file part with a binary payload.
        "--ZmFzZBoundary\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n--ZmFzZBoundary\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a.bin\"\r\nContent-Type: application/octet-stream\r\n\r\n\x00\x01\x02\r\n--ZmFzZBoundary--\r\n",
        // Bare-LF framing, which `parse` tolerates.
        "--ZmFzZBoundary\nContent-Disposition: form-data; name=\"a\"\n\n1\n--ZmFzZBoundary--\n",
        // No closing delimiter.
        "--ZmFzZBoundary\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n",
        // Boundary-shaped text inside a payload.
        "--ZmFzZBoundary\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n--ZmFzZBoundary-not-a-delimiter\r\n--ZmFzZBoundary--\r\n",
        // A part without Content-Disposition is malformed, not dropped.
        "--ZmFzZBoundary\r\nContent-Type: text/plain\r\n\r\nx\r\n--ZmFzZBoundary--\r\n",
        // A header line far longer than the part budget is framed for.
        "--ZmFzZBoundary\r\nContent-Disposition: form-data; name=\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"\r\n\r\nx\r\n--ZmFzZBoundary--\r\n",
        // Empty payload immediately before closing delimiter (used to underflow `data_end < data_start`).
        "--ZmFzZBoundary\r\nContent-Disposition: form-data; name=\"empty\"\r\n\r\n--ZmFzZBoundary--\r\n",
        "",
        "\xff\xfe\xfd\xfc\xfb\xfa",
    };
    try std.testing.fuzz({}, fuzzMultipartBody, .{ .corpus = &corpus });
}

test "parse handles empty part immediately followed by delimiter, mixed CRLF/LF parts, and case-insensitive headers" {
    const allocator = testing.allocator;

    // Previously panicked with slice start > end (`data_end < data_start`).
    const empty_part = "--B\r\nContent-Disposition: form-data; NAME=\"empty\"\r\n\r\n--B--\r\n";
    var f1 = try parse(allocator, empty_part, "Multipart/Form-Data; Boundary=B", .{});
    defer f1.deinit();
    try testing.expectEqual(@as(usize, 1), f1.parts.items.len);
    try testing.expectEqualStrings("", f1.value("empty").?);

    // Mixed: part 1 uses LF-only headers, part 2 uses CRLF headers.
    const mixed =
        "--B\nContent-Disposition: form-data; name=\"first\"\n\nalpha\n" ++
        "--B\r\nContent-Disposition: form-data; name=\"second\"\r\n\r\nbeta\r\n" ++
        "--B--\r\n";
    var f2 = try parse(allocator, mixed, "multipart/form-data; boundary=B", .{});
    defer f2.deinit();
    try testing.expectEqualStrings("alpha", f2.value("first").?);
    try testing.expectEqualStrings("beta", f2.value("second").?);

    // `xboundary=` must not be mistaken for `boundary=`.
    try testing.expect(boundaryFrom("multipart/form-data; xboundary=abc") == null);
    try testing.expect(boundaryFrom("multipart/form-data; boundary=\"bad\r\nline\"") == null);
}
