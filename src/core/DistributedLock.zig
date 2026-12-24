//! Cross-instance mutual exclusion for background work — cron jobs and
//! migrations.
//!
//! Background work that must not run twice across replicas needs a lock that
//! lives outside the process. This module gives one small vtable-based
//! interface plus a table-backed implementation that works on SQLite,
//! PostgreSQL and MySQL through the framework's sqlx client, so it carries no
//! dialect branch and is testable in memory:
//!
//! ```zig
//! var sql_lock = zmodu.scheduler.DistributedLock.SqlLock(@TypeOf(db)).init(
//!     allocator, io, &db, "zmodu_lock",
//! );
//! defer sql_lock.deinit();
//!
//! cron.setLock(sql_lock.lock());        // one replica runs each job per minute
//! runner.setLock(sql_lock.lock());      // one replica applies migrations
//! ```
//!
//! Semantics: acquire is "insert a row if nobody holds it", release is a
//! delete scoped to our own owner id, and a holder that dies without releasing
//! is reaped once `ttl_ms` passes. A job whose runtime exceeds its TTL can be
//! run concurrently by another replica in the next window — set the TTL above
//! the worst-case job duration.
//!
//! Release is best-effort *and* allocation-free: it reports nothing to its
//! caller, so it builds its statement on the stack rather than through the
//! allocator, and a database failure there is logged with the TTL as the
//! backstop. Nothing a caller can do would change either outcome.
//!
//! Postgres users who prefer server-side advisory locks can implement the same
//! `Lock` interface over `pg_try_advisory_lock` / `pg_advisory_unlock`
//! (MySQL: `GET_LOCK` / `RELEASE_LOCK`) — the call sites only need
//! `tryAcquire(name, ttl_ms)` and `release(name)`.

const std = @import("std");
const Time = @import("Time.zig");

/// Type-erased lock handle. Copyable; the backing object must outlive it.
pub const Lock = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Returns true when this caller now holds `name` for `ttl_ms`.
        /// Errors are real failures (connection down, bad table name) and are
        /// deliberately distinct from "held by someone else" (false).
        tryAcquire: *const fn (ptr: *anyopaque, name: []const u8, ttl_ms: u64) anyerror!bool,
        /// Idempotent; only releases the lock if this owner holds it. Returns
        /// nothing, so an implementation must not have a failure the caller
        /// needs to see: `SqlLock` builds its statement on the stack (no
        /// allocation to lose) and logs a database failure, leaving the TTL as
        /// the backstop.
        release: *const fn (ptr: *anyopaque, name: []const u8) void,
    };

    pub fn tryAcquire(self: Lock, name: []const u8, ttl_ms: u64) anyerror!bool {
        return self.vtable.tryAcquire(self.ptr, name, ttl_ms);
    }

    pub fn release(self: Lock, name: []const u8) void {
        self.vtable.release(self.ptr, name);
    }
};

/// Single-instance lock: always acquires. This is the no-lock default, so a
/// deployment that never configures a lock keeps its previous behavior.
pub const NoopLock = struct {
    var instance: NoopLock = .{};

    pub fn lock(self: *NoopLock) Lock {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    const vtable = Lock.VTable{
        .tryAcquire = tryAcquire,
        .release = release,
    };

    fn tryAcquire(_: *anyopaque, _: []const u8, _: u64) anyerror!bool {
        return true;
    }

    fn release(_: *anyopaque, _: []const u8) void {}
};

/// SQL dialects the table-backed lock knows how to claim rows on. The caller
/// states it (rather than the lock sniffing the client type) because `Client`
/// is duck-typed here.
pub const Dialect = enum { sqlite, postgres, mysql };

/// Table-backed lock. `Client` is the framework sqlx client (or any type with
/// `exec(sql, params)` returning `.rows_affected` and
/// `queryRows(T, sql, params)`).
///
/// Claiming is a single atomic statement (`INSERT … ON CONFLICT DO NOTHING`,
/// or `INSERT IGNORE` on MySQL), so two replicas racing on the same name can
/// never both win — and contention is not an error, just `rows_affected == 0`.
pub fn SqlLock(comptime Client: type) type {
    return struct {
        const Self = @This();

        /// The statement `release` runs. It is formatted into a stack buffer
        /// (`release_sql_max`), never allocated — see `release`.
        const release_sql_fmt = "DELETE FROM {s} WHERE name = ? AND owner = ?";
        const release_sql_max = release_sql_fmt.len - "{s}".len + max_table_name_len;

        allocator: std.mem.Allocator,
        io: std.Io,
        client: *Client,
        table: []const u8,
        dialect: Dialect,
        owner: [16]u8,
        table_ready: bool = false,

        pub fn init(allocator: std.mem.Allocator, io: std.Io, client: *Client, table: []const u8, dialect: Dialect) !Self {
            if (!isSafeIdentifier(table)) return error.InvalidLockTable;
            // The owner id *is* the lock's ownership credential: `tryAcquire`
            // treats a matching owner as a re-entrant hold and `release` deletes
            // `WHERE owner = ?`. Two replicas deriving the same owner would both
            // enter the critical section, and one would free the other's lock — so
            // this needs a real CSPRNG, not `std.Io.random` (falls back to
            // pid+wall-clock+ASLR, per AGENTS.md "CSPRNG"). Entropy failure is
            // reported, never downgraded to a weaker source.
            var seed: [8]u8 = undefined;
            try std.Io.randomSecure(io, &seed);
            const owner = std.fmt.bytesToHex(seed, .lower);
            return .{
                .allocator = allocator,
                .io = io,
                .client = client,
                .table = try allocator.dupe(u8, table),
                .dialect = dialect,
                .owner = owner,
            };
        }

        pub fn deinit(self: *Self) void {
            self.allocator.free(self.table);
            self.* = undefined;
        }

        pub fn lock(self: *Self) Lock {
            return .{ .ptr = @ptrCast(self), .vtable = &vtable };
        }

        const vtable = Lock.VTable{
            .tryAcquire = tryAcquire,
            .release = release,
        };

        fn tryAcquire(ptr: *anyopaque, name: []const u8, ttl_ms: u64) anyerror!bool {
            const self: *Self = @ptrCast(@alignCast(ptr));
            try self.ensureTable();

            const now_ms = Time.wallClockMilliseconds(self.io);
            const ttl_i64: i64 = std.math.cast(i64, ttl_ms) orelse std.math.maxInt(i64);
            const expires = std.math.add(i64, now_ms, ttl_i64) catch std.math.maxInt(i64);

            // Reap a holder that died without releasing (best effort: another
            // replica's cleanup is equally fine).
            const reap_sql = try self.allocator.print("DELETE FROM {s} WHERE name = ? AND expires_at <= ?", .{self.table});
            defer self.allocator.free(reap_sql);
            _ = self.client.exec(reap_sql, &.{ .{ .string = name }, .{ .int = now_ms } }) catch |err| std.log.debug("[lock] reap of '{s}' failed ({s}); a stale row may linger until the next attempt", .{ name, @errorName(err) });

            // Atomic claim: exactly one racer gets rows_affected == 1.
            const insert_sql = switch (self.dialect) {
                .sqlite, .postgres => try self.allocator.print("INSERT INTO {s} (name, owner, expires_at) VALUES (?, ?, ?) ON CONFLICT(name) DO NOTHING", .{self.table}),
                .mysql => try self.allocator.print("INSERT IGNORE INTO {s} (name, owner, expires_at) VALUES (?, ?, ?)", .{self.table}),
            };
            defer self.allocator.free(insert_sql);
            const res = try self.client.exec(insert_sql, &.{
                .{ .string = name },
                .{ .string = &self.owner },
                .{ .int = expires },
            });
            if (res.rows_affected > 0) return true;

            // No row inserted: either another owner holds it, we already hold
            // it (re-entrant call / lease renewal), or the previous holder
            // released between our INSERT and now. An owner-scoped UPDATE
            // refreshes `expires_at` atomically on re-entry and returns 0
            // without throwing a spurious error on release races.
            const renew_sql = try self.allocator.print("UPDATE {s} SET expires_at = ? WHERE name = ? AND owner = ?", .{self.table});
            defer self.allocator.free(renew_sql);
            const renew_res = try self.client.exec(renew_sql, &.{
                .{ .int = expires },
                .{ .string = name },
                .{ .string = &self.owner },
            });
            return renew_res.rows_affected > 0;
        }

        fn release(ptr: *anyopaque, name: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(ptr));
            // Built on the stack, not with `allocPrint`: this is the end of the
            // critical section and the vtable gives it no error channel, so an
            // allocation failure here cannot be reported and used to strand the
            // lock until its TTL (`catch return`, which is what this was, said
            // nothing at all). `init` bounds the table name (`isSafeIdentifier`)
            // and the rest of the statement is fixed text, so the buffer always
            // fits.
            var buf: [release_sql_max]u8 = undefined;
            const sql = std.fmt.bufPrint(&buf, release_sql_fmt, .{self.table}) catch |err| {
                // Unreachable while the two bounds above agree; kept so a future
                // table rule cannot turn this back into a silent non-release.
                std.log.warn("[lock] release of '{s}' could not build its statement ({s}); ttl will expire it", .{ name, @errorName(err) });
                return;
            };
            _ = self.client.exec(sql, &.{ .{ .string = name }, .{ .string = &self.owner } }) catch |err| std.log.debug("[lock] release of '{s}' failed ({s}); ttl will expire it", .{ name, @errorName(err) });
        }

        fn ensureTable(self: *Self) !void {
            if (self.table_ready) return;
            // VARCHAR(191): fits MySQL's index limit even on older utf8mb4
            // configurations; BIGINT is portable across the three drivers.
            const ddl = try self.allocator.print("CREATE TABLE IF NOT EXISTS {s} (name VARCHAR(191) PRIMARY KEY, owner VARCHAR(64) NOT NULL, expires_at BIGINT NOT NULL)", .{self.table});
            defer self.allocator.free(ddl);
            _ = try self.client.exec(ddl, &.{});
            self.table_ready = true;
        }
    };
}

/// Longest table name the lock accepts. Table names cannot be bound, so they are
/// interpolated into the statements — and this bound is what lets `release` size
/// its statement buffer at comptime instead of allocating it.
const max_table_name_len = 64;

/// Table names are interpolated into DDL/DML (they cannot be bound), so they
/// must be a plain identifier.
fn isSafeIdentifier(name: []const u8) bool {
    if (name.len == 0 or name.len > max_table_name_len) return false;
    for (name, 0..) |c, i| {
        const ok = std.ascii.isAlphanumeric(c) or c == '_';
        if (!ok) return false;
        if (i == 0 and std.ascii.isDigit(c)) return false;
    }
    return true;
}

test "noop lock always acquires and release is a no-op" {
    var noop: NoopLock = .{};
    const l = noop.lock();
    try std.testing.expect(try l.tryAcquire("job", 1000));
    l.release("job");
}

test "SqlLock: second owner cannot take a held lock, then can after release" {
    const allocator = std.testing.allocator;
    var db = @import("../sqlx/sqlx.zig").Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:", .max_open_conns = 2, .max_idle_conns = 1 });
    defer db.deinit();

    var a = try SqlLock(@TypeOf(db)).init(allocator, std.testing.io, &db, "zmodu_lock_test", .sqlite);
    defer a.deinit();
    var b = try SqlLock(@TypeOf(db)).init(allocator, std.testing.io, &db, "zmodu_lock_test", .sqlite);
    defer b.deinit();

    // A holds it: B is rejected (this is the two-replica case).
    try std.testing.expect(try a.lock().tryAcquire("cron:nightly", 60_000));
    try std.testing.expect(!try b.lock().tryAcquire("cron:nightly", 60_000));

    // Different names never contend.
    try std.testing.expect(try b.lock().tryAcquire("cron:hourly", 60_000));
    try std.testing.expect(!try a.lock().tryAcquire("cron:hourly", 60_000));

    // Release hands it over.
    a.lock().release("cron:nightly");
    try std.testing.expect(try b.lock().tryAcquire("cron:nightly", 60_000));
    // ...and the former holder can no longer take it back while B owns it.
    try std.testing.expect(!try a.lock().tryAcquire("cron:nightly", 60_000));
    // Different names never contend.
    try std.testing.expect(try a.lock().tryAcquire("cron:weekly", 60_000));
}

test "SqlLock: an expired holder (crashed replica) is reaped" {
    const allocator = std.testing.allocator;
    var db = @import("../sqlx/sqlx.zig").Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:", .max_open_conns = 2, .max_idle_conns = 1 });
    defer db.deinit();

    var a = try SqlLock(@TypeOf(db)).init(allocator, std.testing.io, &db, "zmodu_lock_reap", .sqlite);
    defer a.deinit();
    var b = try SqlLock(@TypeOf(db)).init(allocator, std.testing.io, &db, "zmodu_lock_reap", .sqlite);
    defer b.deinit();

    // A takes the lock with an already-elapsed TTL and never releases —
    // exactly what a crashed replica looks like.
    try std.testing.expect(try a.lock().tryAcquire("migration", 0));
    try std.testing.expect(try b.lock().tryAcquire("migration", 60_000));
}

test "SqlLock: the longest table name it accepts still releases" {
    const allocator = std.testing.allocator;
    var db = @import("../sqlx/sqlx.zig").Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:", .max_open_conns = 2, .max_idle_conns = 1 });
    defer db.deinit();

    // `isSafeIdentifier`'s cap is what `release` sizes its stack buffer from, so
    // the widest legal name is the one an off-by-one there would strand.
    var name_buf: [max_table_name_len]u8 = undefined;
    @memset(&name_buf, 't');
    var a = try SqlLock(@TypeOf(db)).init(allocator, std.testing.io, &db, &name_buf, .sqlite);
    defer a.deinit();
    var b = try SqlLock(@TypeOf(db)).init(allocator, std.testing.io, &db, &name_buf, .sqlite);
    defer b.deinit();

    try std.testing.expect(try a.lock().tryAcquire("cron:nightly", 600_000));
    a.lock().release("cron:nightly");
    try std.testing.expect(try b.lock().tryAcquire("cron:nightly", 600_000));
}

test "SqlLock: release still frees the lock when the allocator refuses" {
    const allocator = std.testing.allocator;
    var db = @import("../sqlx/sqlx.zig").Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:", .max_open_conns = 2, .max_idle_conns = 1 });
    defer db.deinit();

    var a = try SqlLock(@TypeOf(db)).init(allocator, std.testing.io, &db, "zmodu_lock_release_oom", .sqlite);
    defer a.deinit();
    var b = try SqlLock(@TypeOf(db)).init(allocator, std.testing.io, &db, "zmodu_lock_release_oom", .sqlite);
    defer b.deinit();

    try std.testing.expect(try a.lock().tryAcquire("cron:nightly", 600_000));
    try std.testing.expect(!try b.lock().tryAcquire("cron:nightly", 600_000));

    // Releasing is the end of the critical section and returns nothing, so a
    // failure here cannot be reported to the caller: any allocation it made
    // would strand the lock until its TTL, with B blocked out for that whole
    // window. Hence the release statement is built on the stack — from here on
    // every allocation through A's own allocator fails, and the hand-over below
    // has to happen anyway.
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    a.allocator = failing.allocator();
    a.lock().release("cron:nightly");

    try std.testing.expect(try b.lock().tryAcquire("cron:nightly", 600_000));
    try std.testing.expect(!failing.has_induced_failure);
}

test "SqlLock rejects unsafe table identifiers" {
    const allocator = std.testing.allocator;
    var db = @import("../sqlx/sqlx.zig").Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:", .max_open_conns = 2, .max_idle_conns = 1 });
    defer db.deinit();
    try std.testing.expectError(error.InvalidLockTable, SqlLock(@TypeOf(db)).init(allocator, std.testing.io, &db, "locks; DROP TABLE users;--", .sqlite));
    try std.testing.expectError(error.InvalidLockTable, SqlLock(@TypeOf(db)).init(allocator, std.testing.io, &db, "", .sqlite));
}

test "SqlLock: re-entrant tryAcquire refreshes expires_at and huge ttl_ms saturates without panic" {
    const allocator = std.testing.allocator;
    var db = @import("../sqlx/sqlx.zig").Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:", .max_open_conns = 2, .max_idle_conns = 1 });
    defer db.deinit();

    var a = try SqlLock(@TypeOf(db)).init(allocator, std.testing.io, &db, "zmodu_lock_renew", .sqlite);
    defer a.deinit();

    // Acquire with a short TTL, then renew with a longer TTL.
    try std.testing.expect(try a.lock().tryAcquire("job:renew", 5_000));
    const ExpRow = struct { expires_at: i64 };
    var before = try db.queryRows(ExpRow, "SELECT expires_at FROM zmodu_lock_renew WHERE name = 'job:renew'", &.{});
    defer before.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), before.items.len);

    try std.testing.expect(try a.lock().tryAcquire("job:renew", 600_000));
    var after = try db.queryRows(ExpRow, "SELECT expires_at FROM zmodu_lock_renew WHERE name = 'job:renew'", &.{});
    defer after.deinit(allocator);
    try std.testing.expect(after.items[0].expires_at > before.items[0].expires_at + 500_000);

    // Huge ttl_ms saturates safely to i64.max instead of panicking on @intCast/add.
    try std.testing.expect(try a.lock().tryAcquire("job:max_ttl", std.math.maxInt(u64)));
}

// Real-database coverage for the `.postgres` dialect. Opt-in via
// `ZMODU_TEST_PG=1` (CI's `test-postgres` job sets it) plus optional
// `PGHOST` / `PGPORT` / `PGUSER` / `PGPASSWORD` / `PGDATABASE`.
//
// The SQLite path above proves the algorithm; this proves the dialect string
// (`ON CONFLICT (name) DO NOTHING`) and `rows_affected` really behave that way
// on the server.
test "SqlLock claims and reaps locks on a real PostgreSQL" {
    const allocator = std.testing.allocator;
    const enabled = std.c.getenv("ZMODU_TEST_PG") orelse return error.SkipZigTest;
    if (std.mem.eql(u8, std.mem.span(enabled), "0")) return error.SkipZigTest;

    const envVar = struct {
        fn get(comptime name: [:0]const u8, default: []const u8) []const u8 {
            const raw = std.c.getenv(name) orelse return default;
            return std.mem.span(raw);
        }
    };

    const SqlClient = @import("../sqlx/sqlx.zig").Client;
    var db = SqlClient.init(allocator, std.testing.io, .{
        .driver = .postgres,
        .host = envVar.get("PGHOST", "127.0.0.1"),
        .port = std.fmt.parseInt(u16, envVar.get("PGPORT", "5432"), 10) catch 5432,
        .username = envVar.get("PGUSER", "postgres"),
        .password = envVar.get("PGPASSWORD", ""),
        .database = envVar.get("PGDATABASE", "postgres"),
        .max_open_conns = 2,
        .max_idle_conns = 1,
    });
    defer db.deinit();
    try db.connect();

    // Unique table per run so parallel/repeat runs never collide.
    var table_buf: [64]u8 = undefined;
    var seed: [8]u8 = undefined;
    try std.Io.randomSecure(std.testing.io, &seed);
    const table = try std.fmt.bufPrint(&table_buf, "zmodu_lock_pg_{s}", .{std.fmt.bytesToHex(seed, .lower)});
    defer {
        var drop_buf: [96]u8 = undefined;
        const drop = std.fmt.bufPrint(&drop_buf, "DROP TABLE IF EXISTS {s}", .{table}) catch "";
        if (drop.len > 0) _ = db.exec(drop, &.{}) catch {};
    }

    var a = try SqlLock(@TypeOf(db)).init(allocator, std.testing.io, &db, table, .postgres);
    defer a.deinit();
    var b = try SqlLock(@TypeOf(db)).init(allocator, std.testing.io, &db, table, .postgres);
    defer b.deinit();

    // Two replicas race for the same name: exactly one wins.
    try std.testing.expect(try a.lock().tryAcquire("cron:nightly", 60_000));
    try std.testing.expect(!try b.lock().tryAcquire("cron:nightly", 60_000));

    // Release hands it over.
    a.lock().release("cron:nightly");
    try std.testing.expect(try b.lock().tryAcquire("cron:nightly", 60_000));

    // An expired holder (crashed replica) is reaped.
    b.lock().release("cron:nightly");
    try std.testing.expect(try a.lock().tryAcquire("cron:nightly", 0));
    try std.testing.expect(try b.lock().tryAcquire("cron:nightly", 60_000));
}

// Real-database coverage for the `.mysql` dialect (`INSERT IGNORE`). Opt-in
// via `DB=mysql` (CI's `test-mysql` job sets it — note `DB=mysql bash
// scripts/test-fast.sh` does NOT work, the script owns that variable; run
// `DB=mysql zig build test -Ddb=all -Dtest-filter=…` directly) plus the usual
// `MYSQL_HOST` / `MYSQL_PORT` / `MYSQL_USER` / `MYSQL_PASSWORD` /
// `MYSQL_DATABASE` overrides, the same conventions as sqlx's live tests.
//
// The owner id (a `randomSecure` draw in `init`) is driver-independent, so the
// CSPRNG itself needs no per-driver proof; what a live server adds here is
// that the mysql claim statement really behaves as "exactly one racer wins".
test "SqlLock claims and reaps locks on a real MySQL" {
    const sqlx = @import("../sqlx/sqlx.zig");
    if (!sqlx.DriverFeatures.mysql) return error.SkipZigTest;
    const gate = std.c.getenv("DB") orelse return error.SkipZigTest;
    if (!std.mem.eql(u8, std.mem.span(gate), "mysql")) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const envVar = struct {
        fn get(comptime name: [:0]const u8, default: []const u8) []const u8 {
            const raw = std.c.getenv(name) orelse return default;
            return std.mem.span(raw);
        }
    };

    const SqlClient = sqlx.Client;
    var db = SqlClient.init(allocator, std.testing.io, .{
        .driver = .mysql,
        .host = envVar.get("MYSQL_HOST", "127.0.0.1"),
        .port = std.fmt.parseInt(u16, envVar.get("MYSQL_PORT", "3306"), 10) catch 3306,
        .username = envVar.get("MYSQL_USER", "root"),
        .password = envVar.get("MYSQL_PASSWORD", ""),
        .database = envVar.get("MYSQL_DATABASE", "zigzero_test"),
        .max_open_conns = 2,
        .max_idle_conns = 1,
    });
    defer db.deinit();
    try db.connect();

    // Unique table per run so parallel/repeat runs never collide.
    var table_buf: [64]u8 = undefined;
    var seed: [8]u8 = undefined;
    try std.Io.randomSecure(std.testing.io, &seed);
    const table = try std.fmt.bufPrint(&table_buf, "zmodu_lock_mysql_{s}", .{std.fmt.bytesToHex(seed, .lower)});
    defer {
        var drop_buf: [96]u8 = undefined;
        const drop = std.fmt.bufPrint(&drop_buf, "DROP TABLE IF EXISTS {s}", .{table}) catch "";
        // Best-effort teardown: a failed drop only leaves a throwaway table
        // behind, and the next run's name is random anyway — but say so.
        if (drop.len > 0) _ = db.exec(drop, &.{}) catch |err|
            std.log.debug("[lock] mysql test teardown drop failed ({s})", .{@errorName(err)});
    }

    var a = try SqlLock(@TypeOf(db)).init(allocator, std.testing.io, &db, table, .mysql);
    defer a.deinit();
    var b = try SqlLock(@TypeOf(db)).init(allocator, std.testing.io, &db, table, .mysql);
    defer b.deinit();

    // Two replicas race for the same name: exactly one wins.
    try std.testing.expect(try a.lock().tryAcquire("cron:nightly", 60_000));
    try std.testing.expect(!try b.lock().tryAcquire("cron:nightly", 60_000));

    // Release hands it over.
    a.lock().release("cron:nightly");
    try std.testing.expect(try b.lock().tryAcquire("cron:nightly", 60_000));

    // An expired holder (crashed replica) is reaped.
    b.lock().release("cron:nightly");
    try std.testing.expect(try a.lock().tryAcquire("cron:nightly", 0));
    try std.testing.expect(try b.lock().tryAcquire("cron:nightly", 60_000));
}
