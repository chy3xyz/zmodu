//! Deterministic PII and secret redaction for FDE field delivery.
//!
//! A single left-to-right scan replaces emails, phones, bearer tokens, API
//! keys, mainland China ID cards, and caller-supplied literals with stable
//! tokens. The original buffer is not modified. Allocation failure returns
//! an error and never a partial `Result`. Input longer than 1 MiB is
//! `error.RedactInputTooLarge`.

const std = @import("std");

pub const max_input_len: usize = 1024 * 1024;
pub const max_literal_count: usize = 64;
pub const max_literal_bytes: usize = 16 * 1024;

pub const Kind = enum { email, phone, bearer, api_key, id_card, custom };

pub const Options = struct {
    emails: bool = true,
    phones: bool = true,
    bearer: bool = true,
    api_keys: bool = true,
    id_cards: bool = true,
    /// Extra literal secrets to replace (exact substring, case-sensitive).
    literals: []const []const u8 = &.{},
};

pub const Stats = struct {
    emails: usize = 0,
    phones: usize = 0,
    bearer: usize = 0,
    api_keys: usize = 0,
    id_cards: usize = 0,
    literals: usize = 0,

    pub fn total(self: Stats) usize {
        return self.emails + self.phones + self.bearer + self.api_keys + self.id_cards + self.literals;
    }
};

pub const Result = struct {
    text: []u8, // owned
    stats: Stats,

    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        self.* = .{ .text = &.{}, .stats = .{} };
    }
};

const token_email = "[redacted-email]";
const token_phone = "[redacted-phone]";
const token_bearer = "[redacted-bearer]";
const token_key = "[redacted-key]";
const token_id = "[redacted-id]";
const token_literal = "[redacted]";

/// Longest first so `[redacted]` is not treated as a prefix of the others.
const skip_tokens = [_][]const u8{
    token_bearer,
    token_email,
    token_phone,
    token_key,
    token_id,
    token_literal,
};

const Match = struct {
    len: usize,
    kind: Kind,
    replacement: []const u8,
};

/// Returns owned redacted copy. Original is not modified.
pub fn redact(allocator: std.mem.Allocator, input: []const u8, options: Options) !Result {
    if (input.len > max_input_len) return error.RedactInputTooLarge;
    if (options.literals.len > max_literal_count) return error.RedactLiteralLimit;
    var literal_bytes: usize = 0;
    for (options.literals) |lit| {
        literal_bytes = std.math.add(usize, literal_bytes, lit.len) catch return error.RedactLiteralLimit;
        if (literal_bytes > max_literal_bytes) return error.RedactLiteralLimit;
    }

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    var stats: Stats = .{};
    var i: usize = 0;
    // Pre-index literal hits once. The per-byte path previously compared every
    // literal against every byte (cost: input_len × literals × literal_len).
    var literal_lens: ?[]u32 = null;
    if (options.literals.len > 0 and input.len > 0) {
        const lens = try allocator.alloc(u32, input.len);
        @memset(lens, 0);
        for (options.literals) |lit| {
            if (lit.len == 0) continue;
            var at: usize = 0;
            while (std.mem.indexOfPos(u8, input, at, lit)) |hit| {
                if (lit.len > lens[hit]) lens[hit] = @intCast(lit.len);
                at = hit + 1;
            }
        }
        literal_lens = lens;
    }
    defer if (literal_lens) |lens| allocator.free(lens);
    var match_options = options;
    match_options.literals = &.{};
    while (i < input.len) {
        if (skipReplacementLen(input, i)) |n| {
            try buf.appendSlice(allocator, input[i .. i + n]);
            i += n;
            continue;
        }

        var best: ?Match = null;
        if (literal_lens) |lens| {
            if (lens[i] > 0) best = .{ .len = lens[i], .kind = .custom, .replacement = token_literal };
        }
        consider(&best, bestMatch(input, i, match_options));
        if (best) |m| {
            try buf.appendSlice(allocator, m.replacement);
            bump(&stats, m.kind);
            i += m.len;
            continue;
        }

        try buf.append(allocator, input[i]);
        i += 1;
    }

    return .{
        .text = try buf.toOwnedSlice(allocator),
        .stats = stats,
    };
}

fn bump(stats: *Stats, kind: Kind) void {
    switch (kind) {
        .email => stats.emails += 1,
        .phone => stats.phones += 1,
        .bearer => stats.bearer += 1,
        .api_key => stats.api_keys += 1,
        .id_card => stats.id_cards += 1,
        .custom => stats.literals += 1,
    }
}

fn skipReplacementLen(input: []const u8, i: usize) ?usize {
    const rest = input[i..];
    for (skip_tokens) |tok| {
        if (std.mem.startsWith(u8, rest, tok)) return tok.len;
    }
    return null;
}

fn bestMatch(input: []const u8, i: usize, options: Options) ?Match {
    var best: ?Match = null;

    consider(&best, matchLiteral(input, i, options.literals));
    if (options.bearer) consider(&best, matchBearer(input, i));
    if (options.api_keys) {
        consider(&best, matchApiKey(input, i));
        consider(&best, matchJwt(input, i));
    }
    if (options.emails) consider(&best, matchEmail(input, i));
    if (options.id_cards) consider(&best, matchIdCard(input, i));
    if (options.phones) consider(&best, matchPhone(input, i));

    return best;
}

fn consider(best: *?Match, candidate: ?Match) void {
    const m = candidate orelse return;
    if (m.len == 0) return;
    if (best.*) |cur| {
        if (m.len > cur.len) best.* = m;
    } else {
        best.* = m;
    }
}

fn matchLiteral(input: []const u8, i: usize, literals: []const []const u8) ?Match {
    const rest = input[i..];
    var best_len: usize = 0;
    for (literals) |lit| {
        if (lit.len == 0) continue;
        if (lit.len <= best_len) continue;
        if (std.mem.startsWith(u8, rest, lit)) best_len = lit.len;
    }
    if (best_len == 0) return null;
    return .{ .len = best_len, .kind = .custom, .replacement = token_literal };
}

fn matchBearer(input: []const u8, i: usize) ?Match {
    const rest = input[i..];
    if (rest.len < "bearer".len + 1 + 8) return null;
    if (!std.ascii.eqlIgnoreCase(rest[0..6], "bearer")) return null;
    if (i > 0 and isIdentChar(input[i - 1])) return null;

    var j: usize = 6;
    if (j >= rest.len or !isBearerSep(rest[j])) return null;
    while (j < rest.len and isBearerSep(rest[j])) j += 1;

    const token_start = j;
    while (j < rest.len and !isTokenBreak(rest[j])) j += 1;
    if (j - token_start < 8) return null;

    return .{ .len = j, .kind = .bearer, .replacement = token_bearer };
}

fn matchApiKey(input: []const u8, i: usize) ?Match {
    const prefixes = [_][]const u8{ "sk_live_", "sk_test_", "sk-", "AKIA", "ASIA", "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_" };
    const rest = input[i..];
    if (i > 0 and isKeyPrefixBoundary(input[i - 1])) return null;

    for (prefixes) |prefix| {
        if (rest.len < prefix.len + 8) continue;
        const aws_key_id = std.mem.eql(u8, prefix, "AKIA") or std.mem.eql(u8, prefix, "ASIA");
        if (prefix.len == 3 or aws_key_id) {
            if (!std.ascii.eqlIgnoreCase(rest[0..prefix.len], prefix)) continue;
        } else if (!std.mem.startsWith(u8, rest, prefix)) continue;
        var j = prefix.len;
        while (j < rest.len and isKeyChar(rest[j])) j += 1;
        if (j - prefix.len < 8) continue;
        return .{ .len = j, .kind = .api_key, .replacement = token_key };
    }
    return null;
}

fn matchEmail(input: []const u8, i: usize) ?Match {
    if (i > 0 and isEmailChar(input[i - 1])) return null;

    var j = i;
    while (j < input.len and isEmailChar(input[j])) j += 1;
    if (j == i) return null;
    if (j >= input.len or input[j] != '@') return null;
    const local_len = j - i;
    if (local_len == 0) return null;

    j += 1;
    const domain_start = j;
    while (j < input.len and isEmailChar(input[j])) j += 1;
    if (j == domain_start) return null;

    var domain = input[domain_start..j];
    while (domain.len > 0 and domain[domain.len - 1] == '.') {
        domain = domain[0 .. domain.len - 1];
        j -= 1;
    }
    if (domain.len == 0) return null;
    if (domain[0] == '.' or domain[domain.len - 1] == '.') return null;
    if (std.mem.indexOfScalar(u8, domain, '.') == null) return null;

    return .{ .len = j - i, .kind = .email, .replacement = token_email };
}

fn matchIdCard(input: []const u8, i: usize) ?Match {
    if (i >= input.len or !std.ascii.isDigit(input[i])) return null;

    var compact: [18]u8 = undefined;
    var n: usize = 0;
    var j = i;
    var saw_sep = false;
    while (j < input.len and n < 18) {
        const c = input[j];
        if (std.ascii.isDigit(c) or (n == 17 and (c == 'X' or c == 'x'))) {
            compact[n] = c;
            n += 1;
            j += 1;
            continue;
        }
        if ((c == ' ' or c == '-') and n > 0 and n < 18 and j + 1 < input.len) {
            const next = input[j + 1];
            if (std.ascii.isDigit(next) or (n == 17 and (next == 'X' or next == 'x'))) {
                saw_sep = true;
                j += 1;
                continue;
            }
        }
        break;
    }
    if (n != 18) return null;

    const glued_left = i > 0 and std.ascii.isDigit(input[i - 1]);
    const glued_right = j < input.len and std.ascii.isDigit(input[j]);
    if (saw_sep) {
        if (glued_left or glued_right) return null;
        if (!plausibleIdBirth(compact[0..])) return null;
    } else if (glued_left or glued_right) {
        if (!plausibleIdBirth(compact[0..])) return null;
    }

    return .{ .len = j - i, .kind = .id_card, .replacement = token_id };
}

fn plausibleIdBirth(id: []const u8) bool {
    if (id.len < 14) return false;
    const year = std.fmt.parseInt(u16, id[6..10], 10) catch return false;
    const month = std.fmt.parseInt(u8, id[10..12], 10) catch return false;
    const day = std.fmt.parseInt(u8, id[12..14], 10) catch return false;
    if (year < 1900 or year > 2100) return false;
    if (month < 1 or month > 12) return false;
    if (day < 1 or day > 31) return false;
    return true;
}

fn matchPhone(input: []const u8, start: usize) ?Match {
    if (matchCnMobile(input, start)) |m| return m;
    if (start > 0 and std.ascii.isDigit(input[start - 1])) return null;

    var i = start;
    if (i < input.len and input[i] == '+') i += 1;
    if (i >= input.len or !std.ascii.isDigit(input[i])) return null;

    var digits: usize = 0;
    var last_sep = false;
    while (i < input.len) {
        const c = input[i];
        if (std.ascii.isDigit(c)) {
            digits += 1;
            if (digits > 15) return null;
            last_sep = false;
            i += 1;
            continue;
        }
        const sep_len = phoneSepLen(input, i);
        if (sep_len > 0 and digits > 0) {
            var k = i;
            while (k < input.len) {
                const n = phoneSepLen(input, k);
                if (n == 0) break;
                k += n;
            }
            if (k < input.len and std.ascii.isDigit(input[k]) and k > i) {
                last_sep = true;
                i = k;
                continue;
            }
        }
        break;
    }

    if (digits < 8 or digits > 15) return null;
    if (last_sep) return null;
    if (i < input.len and std.ascii.isDigit(input[i])) return null;
    // Bare 4-digit years never reach here (min 8 digits); keep the guard explicit.
    if (digits == 4) return null;

    return .{ .len = i - start, .kind = .phone, .replacement = token_phone };
}

fn matchCnMobile(input: []const u8, i: usize) ?Match {
    if (i + 11 > input.len) return null;
    if (input[i] != '1') return null;
    if (input[i + 1] < '3' or input[i + 1] > '9') return null;
    var k: usize = 2;
    while (k < 11) : (k += 1) {
        if (!std.ascii.isDigit(input[i + k])) return null;
    }
    // Isolated numbers keep the general phone matcher (spaces/dashes/+86).
    // This path exists so two concatenated mobiles are still redacted.
    const glued_left = i > 0 and std.ascii.isDigit(input[i - 1]);
    const glued_right = i + 11 < input.len and std.ascii.isDigit(input[i + 11]);
    if (!glued_left and !glued_right) return null;
    return .{ .len = 11, .kind = .phone, .replacement = token_phone };
}

fn isEmailChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '%' or c == '+' or c == '-';
}

fn isKeyChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn isKeyPrefixBoundary(c: u8) bool {
    // `_` is a separator (`foo_sk-…`, `x_AKIA…`), not part of the key token.
    return std.ascii.isAlphanumeric(c);
}

fn isPhoneSep(c: u8) bool {
    return c == ' ' or c == '-' or c == '.' or c == '\t' or c == '(' or c == ')';
}

/// ASCII phone separators plus NBSP and fullwidth hyphen-minus.
fn phoneSepLen(input: []const u8, i: usize) usize {
    if (i >= input.len) return 0;
    if (isPhoneSep(input[i])) return 1;
    if (i + 1 < input.len and input[i] == 0xC2 and input[i + 1] == 0xA0) return 2;
    if (i + 2 < input.len and input[i] == 0xEF and input[i + 1] == 0xBC and input[i + 2] == 0x8D) return 3;
    return 0;
}

fn isJwtChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_';
}

/// Compact JWS (`eyJ` header.payload.sig). Requires three non-empty segments.
fn matchJwt(input: []const u8, i: usize) ?Match {
    const rest = input[i..];
    if (rest.len < 16) return null;
    if (!std.mem.startsWith(u8, rest, "eyJ")) return null;
    if (i > 0 and isJwtChar(input[i - 1])) return null;

    var j: usize = 0;
    var dots: usize = 0;
    var seg: usize = 0;
    while (j < rest.len) : (j += 1) {
        const c = rest[j];
        if (c == '.') {
            if (seg == 0) return null;
            dots += 1;
            if (dots > 2) return null;
            seg = 0;
            continue;
        }
        if (!isJwtChar(c)) break;
        seg += 1;
    }
    if (dots != 2 or seg == 0) return null;
    return .{ .len = j, .kind = .api_key, .replacement = token_key };
}

fn isBearerSep(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == ':';
}

fn isTokenBreak(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or
        c == '"' or c == '\'' or c == ',' or c == '}' or c == ']' or c == ';';
}

test "redact: email phone bearer api key and id card are replaced" {
    const allocator = std.testing.allocator;
    const input =
        "mail ops@example.com tel +86 138 0013 8000 auth Bearer tokentok1 key sk-abcdefghij id 11010119900307891X";

    var result = try redact(allocator, input, .{});
    defer result.deinit(allocator);

    try std.testing.expect(std.mem.indexOf(u8, result.text, "ops@example.com") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.text, "138") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.text, "Bearer tokentok1") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.text, "sk-abcdefghij") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.text, "11010119900307891X") == null);

    try std.testing.expect(std.mem.indexOf(u8, result.text, token_email) != null);
    try std.testing.expect(std.mem.indexOf(u8, result.text, token_phone) != null);
    try std.testing.expect(std.mem.indexOf(u8, result.text, token_bearer) != null);
    try std.testing.expect(std.mem.indexOf(u8, result.text, token_key) != null);
    try std.testing.expect(std.mem.indexOf(u8, result.text, token_id) != null);

    try std.testing.expectEqual(@as(usize, 1), result.stats.emails);
    try std.testing.expectEqual(@as(usize, 1), result.stats.phones);
    try std.testing.expectEqual(@as(usize, 1), result.stats.bearer);
    try std.testing.expectEqual(@as(usize, 1), result.stats.api_keys);
    try std.testing.expectEqual(@as(usize, 1), result.stats.id_cards);
    try std.testing.expectEqual(@as(usize, 0), result.stats.literals);
    try std.testing.expectEqual(@as(usize, 5), result.stats.total());
}

test "redact: options can disable a class" {
    const allocator = std.testing.allocator;
    const input = "ops@example.com and 13800138000";

    var kept = try redact(allocator, input, .{ .emails = false });
    defer kept.deinit(allocator);

    try std.testing.expect(std.mem.indexOf(u8, kept.text, "ops@example.com") != null);
    try std.testing.expect(std.mem.indexOf(u8, kept.text, "13800138000") == null);
    try std.testing.expectEqual(@as(usize, 0), kept.stats.emails);
    try std.testing.expectEqual(@as(usize, 1), kept.stats.phones);
}

test "redact: literal secret is replaced" {
    const allocator = std.testing.allocator;
    const input = "token=super-secret-value; keep=ok";

    var result = try redact(allocator, input, .{ .literals = &.{"super-secret-value"} });
    defer result.deinit(allocator);

    try std.testing.expect(std.mem.indexOf(u8, result.text, "super-secret-value") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.text, token_literal) != null);
    try std.testing.expectEqual(@as(usize, 1), result.stats.literals);
    try std.testing.expectEqual(@as(usize, 1), result.stats.total());
}

test "redact: already-redacted tokens are stable" {
    const allocator = std.testing.allocator;
    const input = "ops@example.com Bearer tokentok1 sk-abcdefghij";

    var first = try redact(allocator, input, .{});
    defer first.deinit(allocator);

    var second = try redact(allocator, first.text, .{});
    defer second.deinit(allocator);

    try std.testing.expectEqualStrings(first.text, second.text);
    try std.testing.expectEqual(@as(usize, 0), second.stats.total());
}

test "redact: oversized input errors" {
    const allocator = std.testing.allocator;
    const huge = try allocator.alloc(u8, max_input_len + 1);
    defer allocator.free(huge);
    @memset(huge, 'a');

    try std.testing.expectError(error.RedactInputTooLarge, redact(allocator, huge, .{}));
}

test "redact: sentence email, tab bearer, json bearer, glued phones, kebab key" {
    const allocator = std.testing.allocator;

    var email = try redact(allocator, "Please write ops@example.com.", .{});
    defer email.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, email.text, "ops@example.com") == null);
    try std.testing.expectEqual(@as(usize, 1), email.stats.emails);

    var bearer_tab = try redact(allocator, "Bearer\ttokentok1xxxx", .{});
    defer bearer_tab.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, bearer_tab.text, "tokentok1xxxx") == null);
    try std.testing.expectEqual(@as(usize, 1), bearer_tab.stats.bearer);

    var json_bearer = try redact(allocator, "{\"authorization\":\"Bearer tokentok1\",\"email\":\"ops@example.com\"}", .{});
    defer json_bearer.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, json_bearer.text, "tokentok1") == null);
    try std.testing.expect(std.mem.indexOf(u8, json_bearer.text, "ops@example.com") == null);
    try std.testing.expect(std.mem.indexOf(u8, json_bearer.text, "\"email\"") != null);

    var glued = try redact(allocator, "1380013800013900139000", .{});
    defer glued.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, glued.text, "13800138000") == null);
    try std.testing.expect(std.mem.indexOf(u8, glued.text, "13900139000") == null);
    try std.testing.expectEqual(@as(usize, 2), glued.stats.phones);

    var glued_id = try redact(allocator, "1380013800011010119900307891X", .{});
    defer glued_id.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, glued_id.text, "13800138000") == null);
    try std.testing.expect(std.mem.indexOf(u8, glued_id.text, "11010119900307891X") == null);

    var kebab = try redact(allocator, "use-sk-abcdefghij now", .{});
    defer kebab.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, kebab.text, "sk-abcdefghij") == null);
    try std.testing.expectEqual(@as(usize, 1), kebab.stats.api_keys);
}

test "redact: parenthesized phone, dotted phone, newline bearer, uppercase sk" {
    const allocator = std.testing.allocator;

    var paren = try redact(allocator, "call (138) 0013-8000 now", .{});
    defer paren.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, paren.text, "138") == null);
    try std.testing.expectEqual(@as(usize, 1), paren.stats.phones);

    var dotted = try redact(allocator, "call 138.0013.8000 now", .{});
    defer dotted.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, dotted.text, "138.0013.8000") == null);

    var bearer_nl = try redact(allocator, "Bearer\ntokentok1xxxx", .{});
    defer bearer_nl.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, bearer_nl.text, "tokentok1xxxx") == null);

    var bearer_colon = try redact(allocator, "Authorization: Bearer: tokentok1xxxx", .{});
    defer bearer_colon.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, bearer_colon.text, "tokentok1xxxx") == null);

    var upper = try redact(allocator, "key SK-abcdefghij", .{});
    defer upper.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, upper.text, "SK-abcdefghij") == null);
}

test "redact: quoted email and spaced id card" {
    const allocator = std.testing.allocator;

    var quoted = try redact(allocator, "mail \"ops@example.com\" done", .{});
    defer quoted.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, quoted.text, "ops@example.com") == null);

    var spaced = try redact(allocator, "id 110101 19900307 891X end", .{});
    defer spaced.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, spaced.text, "110101") == null);
    try std.testing.expect(std.mem.indexOf(u8, spaced.text, "19900307") == null);

    var dashed = try redact(allocator, "id 110101-19900307-891X end", .{});
    defer dashed.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, dashed.text, "110101") == null);
    try std.testing.expect(std.mem.indexOf(u8, dashed.text, "19900307") == null);
    try std.testing.expectEqual(@as(usize, 1), dashed.stats.id_cards);
}

test "redact: nbsp phone, fullwidth dash phone, github token, jwt" {
    const allocator = std.testing.allocator;

    var nbsp = try redact(allocator, "call 138\u{00a0}0013\u{00a0}8000 now", .{});
    defer nbsp.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, nbsp.text, "138") == null);
    try std.testing.expectEqual(@as(usize, 1), nbsp.stats.phones);

    var wide = try redact(allocator, "138\u{ff0d}0013\u{ff0d}8000", .{});
    defer wide.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, wide.text, "138") == null);

    var gh = try redact(allocator, "token ghp_abcdefghijklmnopqrstuv", .{});
    defer gh.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, gh.text, "ghp_abcdefghijklmnopqrstuv") == null);

    var jwt = try redact(allocator, "tok eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.aaa.bbb end", .{});
    defer jwt.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, jwt.text, "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9") == null);
}

test "redact: underscore-prefixed api keys are replaced" {
    const allocator = std.testing.allocator;
    var glued_sk = try redact(allocator, "foo_sk-abcdefghij done", .{});
    defer glued_sk.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, glued_sk.text, "sk-abcdefghij") == null);
    try std.testing.expectEqual(@as(usize, 1), glued_sk.stats.api_keys);

    var glued_aws = try redact(allocator, "x_AKIAIOSFODNN7EXAMPLE done", .{});
    defer glued_aws.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, glued_aws.text, "AKIAIOSFODNN7EXAMPLE") == null);
    try std.testing.expectEqual(@as(usize, 1), glued_aws.stats.api_keys);
}

test "redact: AWS temporary access key id is replaced" {
    const allocator = std.testing.allocator;
    var result = try redact(allocator, "temp ASIAIOSFODNN7EXAMPLE done", .{});
    defer result.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, result.text, "ASIAIOSFODNN7EXAMPLE") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.text, token_key) != null);
}

test "redact: no leak" {
    const allocator = std.testing.allocator;

    var empty = try redact(allocator, "", .{});
    defer empty.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), empty.text.len);
    try std.testing.expectEqual(@as(usize, 0), empty.stats.total());

    var result = try redact(allocator, "contact ops@example.com", .{});
    defer result.deinit(allocator);
    try std.testing.expect(result.stats.emails == 1);
}
