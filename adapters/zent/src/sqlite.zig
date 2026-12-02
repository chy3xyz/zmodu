//! SQLite open helpers with explicit zent ≥0.97.5 defaults.
//!
//! `SQLiteDriver.open` already turns `strict_numeric_text` **on** (TEXT-affinity
//! numerics parse like PG/MySQL; `"12.34"` no longer coerces to `12`). These
//! wrappers keep that contract visible at the call site and are the preferred
//! form in zmodu + zent apps.

const std = @import("std");
const zent = @import("zent");

pub const OpenOptions = zent.sql_sqlite.OpenOptions;
pub const SQLiteDriver = zent.sql_sqlite.SQLiteDriver;

/// Open SQLite with production defaults (`strict_numeric_text = true`).
pub fn open(allocator: std.mem.Allocator, path: []const u8) !SQLiteDriver {
    return SQLiteDriver.open(allocator, path);
}

/// Open with explicit options. Prefer documenting overrides at the call site
/// (e.g. `.{ .strict_numeric_text = false }` only when migrating legacy
/// integer-mapped TEXT columns).
pub fn openWithOptions(allocator: std.mem.Allocator, path: []const u8, options: OpenOptions) !SQLiteDriver {
    return SQLiteDriver.openWithOptions(allocator, path, options);
}
