//! Path traversal protection — sanitize user-supplied file paths.
//!
//! Rejects paths containing "..", null bytes, or absolute paths.
//! Returns sanitized basename-only path for safe file operations.

const std = @import("std");

/// Validate and sanitize a user-supplied path for safe file operations.
/// Returns the sanitized path (may point into input or be the original).
/// Rejects paths containing "..", null bytes, control chars, drive/stream
/// colons, leading slashes (including after `./` stripping), or backslashes.
pub fn sanitizePath(path: []const u8) ![]const u8 {
    if (path.len == 0) return error.InvalidPath;

    for (path) |c| {
        // Reject null bytes, control characters, backslash, and drive/ADS colon.
        if (c <= 0x1f or c == 0x7f or c == '\\' or c == ':') return error.InvalidPath;
    }

    // Reject path traversal sequences
    if (std.mem.containsAtLeast(u8, path, 1, "..")) return error.InvalidPath;

    // Reject absolute paths
    if (path[0] == '/') return error.InvalidPath;

    // Strip leading ./
    var sanitized = path;
    while (sanitized.len >= 2 and sanitized[0] == '.' and sanitized[1] == '/') {
        sanitized = sanitized[2..];
    }

    // Re-check after stripping `./` so inputs like `.//etc/passwd`, `./`, or `.`
    // cannot smuggle an absolute or empty path past the leading-slash guard.
    if (sanitized.len == 0 or sanitized[0] == '/' or std.mem.eql(u8, sanitized, ".")) {
        return error.InvalidPath;
    }

    return sanitized;
}

test "rejects path traversal" {
    try std.testing.expectError(error.InvalidPath, sanitizePath("../etc/passwd"));
    try std.testing.expectError(error.InvalidPath, sanitizePath("foo/../../bar"));
    try std.testing.expectError(error.InvalidPath, sanitizePath(".."));
}

test "rejects null bytes" {
    try std.testing.expectError(error.InvalidPath, sanitizePath("foo\x00bar"));
}

test "rejects absolute paths" {
    try std.testing.expectError(error.InvalidPath, sanitizePath("/etc/passwd"));
    // `.//etc/passwd` previously stripped `./` and returned `/etc/passwd`!
    try std.testing.expectError(error.InvalidPath, sanitizePath(".//etc/passwd"));
    try std.testing.expectError(error.InvalidPath, sanitizePath("././/etc/passwd"));
}

test "rejects backslash, drive colons, dot-only, and control chars" {
    try std.testing.expectError(error.InvalidPath, sanitizePath("foo\\bar"));
    try std.testing.expectError(error.InvalidPath, sanitizePath("C:/Windows/win.ini"));
    try std.testing.expectError(error.InvalidPath, sanitizePath("."));
    try std.testing.expectError(error.InvalidPath, sanitizePath("./"));
    try std.testing.expectError(error.InvalidPath, sanitizePath("foo\nbar"));
}

test "accepts safe paths" {
    try std.testing.expectEqualStrings("foo/bar.txt", try sanitizePath("foo/bar.txt"));
    try std.testing.expectEqualStrings("file.txt", try sanitizePath("./file.txt"));
    try std.testing.expectEqualStrings("subdir/file.txt", try sanitizePath("subdir/file.txt"));
}

test "rejects empty path" {
    try std.testing.expectError(error.InvalidPath, sanitizePath(""));
}
