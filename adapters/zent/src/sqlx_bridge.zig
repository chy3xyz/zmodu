//! Bridge `zent.sql_driver.Driver` / `ConnPool` / `StoreEnv` / `PooledEnv` into
//! `zmodu.data.sqlx.Client` so every zmodu component that accepts `*sqlx.Client`
//! or `*zmodu.data.SqlxBackend` (AI ops, `DistributedLock.SqlLock`,
//! `TransactionJournal`, `OutboxPublisher` / `OutboxConsumer`, `CatalogPermDb`,
//! `X402Store`, `MigrationRunner`, etc.) automatically runs on the app's
//! existing `zent` driver / connection pool — even when `zmodu` is compiled
//! with `-Ddb=none`.
//!
//! Usage:
//! ```zig
//! // Single-connection StoreEnv / TestEnv:
//! var sqlx_client = try zmodu_zent.sqlxClientFromEnv(allocator, io, &env);
//! defer sqlx_client.deinit();
//!
//! // Or from PooledEnv / ConnPool (concurrent, no double pooling):
//! var sqlx_client = try zmodu_zent.sqlxClientFromEnv(allocator, io, &pooled_env);
//! defer sqlx_client.deinit();
//!
//! var backend = zmodu.data.SqlxBackend{ .client = &sqlx_client, .allocator = allocator };
//! const LockT = zmodu.DistributedLock.SqlLock(zmodu.data.sqlx.Client);
//! var lock = try LockT.init(allocator, io, &sqlx_client, "zmodu_locks", .sqlite);
//! ```

const std = @import("std");
const zmodu = @import("zmodu");
const zent = @import("zent");

const sqlx = zmodu.data.sqlx;
const zdriver = zent.sql_driver;
const zvalue = zent.sql.Value;

pub const BridgeOptions = struct {
    /// Set `true` when `driver` is backed by a thread-safe connection pool
    /// (e.g. `ConnPool.asDriver()`). Queries and execs then bypass `sqlx`'s
    /// `single_conn_mu`, and each `beginTx()` borrows an independent
    /// `zent.sql_driver.Tx` from the pool.
    internally_pooled: bool = false,
};

/// Map a `zent` dialect to `sqlx.Driver` so dialect-aware zmodu components
/// (`SqlLock`, `Outbox`, `RunAuditStore`, `X402Store`, `CatalogPermDb`, …)
/// emit matching SQL automatically.
pub fn mapDialect(d: zent.sql_dialect.Dialect) sqlx.Driver {
    return switch (d.kind()) {
        .sqlite, .unknown => .sqlite,
        .postgres => .postgres,
        .mysql => .mysql,
    };
}

/// Map a `zent.sql_driver.Error` into `sqlx.errors.Error`, preserving
/// constraint, connection, timeout, and transaction classifications.
pub fn mapError(err: anyerror) sqlx.errors.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.UniqueViolation,
        error.NotNullViolation,
        error.ForeignKeyViolation,
        => error.ConstraintViolation,
        error.ConnectionFailed,
        error.PingFailed,
        error.PoolClosed,
        => error.DatabaseConnectionFailed,
        error.PoolExhausted,
        error.PoolWaitTimeout,
        error.LockTimeout,
        error.QueryTimeout,
        => error.Timeout,
        error.TxFailed,
        error.DeadlockDetected,
        error.SerializationFailure,
        error.OptimisticLockConflict,
        => error.TransactionFailed,
        else => error.QueryFailed,
    };
}

const FactoryState = struct {
    allocator: std.mem.Allocator,
    driver: zdriver.Driver,

    fn openFn(ptr: *anyopaque, allocator: std.mem.Allocator) sqlx.errors.ResultT(sqlx.Conn) {
        const self: *FactoryState = @ptrCast(@alignCast(ptr));
        const conn = allocator.create(ZentConn) catch return error.OutOfMemory;
        conn.* = .{
            .allocator = allocator,
            .driver = self.driver,
        };
        return conn.toConn();
    }

    fn deinitFn(ptr: *anyopaque) void {
        const self: *FactoryState = @ptrCast(@alignCast(ptr));
        self.allocator.destroy(self);
    }
};

/// Build a `sqlx.Client` backed by an existing `zent.sql_driver.Driver`.
///
/// Ownership: `Client.deinit()` frees the bridge state only — it does **not**
/// close the underlying `zent` driver or `ConnPool`, which remains owned by
/// the caller.
pub fn sqlxClient(
    allocator: std.mem.Allocator,
    io: std.Io,
    driver: zdriver.Driver,
    opts: BridgeOptions,
) !sqlx.Client {
    const state = try allocator.create(FactoryState);
    errdefer allocator.destroy(state);
    state.* = .{
        .allocator = allocator,
        .driver = driver,
    };

    const dialect = mapDialect(driver.dialect());
    return sqlx.Client.openExternal(allocator, io, dialect, .{
        .ptr = state,
        .open = FactoryState.openFn,
        .deinit = FactoryState.deinitFn,
        .internally_pooled = opts.internally_pooled,
    });
}

/// Convenience wrapper for `*zent.sql_pool.ConnPool(D)` (or any pointer with
/// `asDriver() zdriver.Driver`). Automatically enables `internally_pooled`.
pub fn sqlxClientFromPool(
    allocator: std.mem.Allocator,
    io: std.Io,
    pool: anytype,
) !sqlx.Client {
    return sqlxClient(allocator, io, pool.asDriver(), .{ .internally_pooled = true });
}

/// Convenience wrapper for `*StoreEnv`, `*TestEnv`, or `*PooledEnv`.
/// Auto-detects pooled vs single-connection environments at comptime.
pub fn sqlxClientFromEnv(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: anytype,
) !sqlx.Client {
    const EnvT = @TypeOf(env.*);
    if (@hasField(EnvT, "pool")) {
        return sqlxClient(allocator, io, env.pool.asDriver(), .{ .internally_pooled = true });
    }
    if (@hasDecl(EnvT, "driver")) {
        return sqlxClient(allocator, io, env.driver(), .{ .internally_pooled = false });
    }
    @compileError("sqlxClientFromEnv expects *PooledEnv, *StoreEnv, or *TestEnv");
}

/// Lightweight per-connection / per-transaction adapter implementing `sqlx.Conn`.
const ZentConn = struct {
    allocator: std.mem.Allocator,
    driver: zdriver.Driver,
    tx: ?zdriver.Tx = null,

    fn activeDriver(self: *ZentConn) zdriver.Driver {
        if (self.tx) |t| return t.inner;
        return self.driver;
    }

    fn toConn(self: *ZentConn) sqlx.Conn {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    const vtable = sqlx.Conn.VTable{
        .query = queryFn,
        .exec = execFn,
        .close = closeFn,
        .ping = pingFn,
        .begin = beginFn,
        .commit = commitFn,
        .rollback = rollbackFn,
        .prepare = prepareFn,
    };

    fn translateSqlIfNeeded(
        allocator: std.mem.Allocator,
        d: zent.sql_dialect.Dialect,
        sql_str: []const u8,
    ) sqlx.errors.ResultT(?[]u8) {
        if (d.kind() != .postgres) return null;
        if (std.mem.indexOfScalar(u8, sql_str, '?') == null) return null;
        return zent.sql_dialect.translatePlaceholdersAlloc(.postgres, allocator, sql_str) catch |err|
            return mapError(err);
    }

    fn convertArg(arg: sqlx.Value) zvalue {
        return switch (arg) {
            .null => .null,
            .bool => |b| .{ .bool = b },
            .int => |i| .{ .int = i },
            .float => |f| .{ .float = f },
            .string => |s| .{ .string = s },
        };
    }

    fn queryFn(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        sql_str: []const u8,
        args: []const sqlx.Value,
    ) sqlx.errors.ResultT(sqlx.Rows) {
        const self: *ZentConn = @ptrCast(@alignCast(ptr));
        const drv = self.activeDriver();

        const translated = try translateSqlIfNeeded(allocator, drv.dialect(), sql_str);
        defer if (translated) |t| allocator.free(t);
        const eff_sql = translated orelse sql_str;

        var stack_args: [16]zvalue = undefined;
        var heap_args: ?[]zvalue = null;
        defer if (heap_args) |ha| allocator.free(ha);
        const zargs: []const zvalue = if (args.len <= stack_args.len) blk: {
            for (args, 0..) |a, i| stack_args[i] = convertArg(a);
            break :blk stack_args[0..args.len];
        } else blk: {
            const ha = allocator.alloc(zvalue, args.len) catch return error.OutOfMemory;
            heap_args = ha;
            for (args, 0..) |a, i| ha[i] = convertArg(a);
            break :blk ha;
        };

        var zrows = drv.query(eff_sql, zargs) catch |err| return mapError(err);
        defer zrows.deinit();

        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const aa = arena.allocator();

        var row_list = std.ArrayList(sqlx.Row).empty;
        var shared_cols: ?[]const []const u8 = null;

        while (zrows.next()) |zrow| {
            const n_cols = zrow.columnCount();
            const cols = shared_cols orelse blk: {
                const names = aa.alloc([]const u8, n_cols) catch return error.OutOfMemory;
                for (0..n_cols) |c| {
                    names[c] = aa.dupe(u8, zrow.columnName(c)) catch return error.OutOfMemory;
                }
                shared_cols = names;
                break :blk names;
            };

            const vals = aa.alloc(?sqlx.Value, n_cols) catch return error.OutOfMemory;
            for (0..n_cols) |c| {
                vals[c] = try readCell(aa, zrow, c);
            }

            row_list.append(aa, .{
                .columns = cols,
                .values = vals,
            }) catch return error.OutOfMemory;
        }
        if (zrows.nextError()) |err| return mapError(err);

        return .{
            .arena = arena,
            .rows = row_list.items,
        };
    }

    fn readCell(aa: std.mem.Allocator, zrow: zdriver.Row, idx: usize) sqlx.errors.ResultT(?sqlx.Value) {
        if (zrow.isNull(idx)) return .null;
        return switch (zrow.columnType(idx)) {
            .null => .null,
            .bool => if (zrow.getBool(idx)) |b| .{ .bool = b } else .null,
            .int => if (zrow.getInt(idx)) |i| .{ .int = i } else .null,
            .float => if (zrow.getFloat(idx)) |f| .{ .float = f } else .null,
            .text => if (zrow.getText(idx)) |s|
                .{ .string = aa.dupe(u8, s) catch return error.OutOfMemory }
            else
                .null,
            .blob => if (zrow.getBlob(idx)) |b|
                .{ .string = aa.dupe(u8, b) catch return error.OutOfMemory }
            else
                .null,
            .unknown => if (zrow.getText(idx)) |s|
                .{ .string = aa.dupe(u8, s) catch return error.OutOfMemory }
            else if (zrow.getInt(idx)) |i|
                .{ .int = i }
            else if (zrow.getFloat(idx)) |f|
                .{ .float = f }
            else if (zrow.getBool(idx)) |b|
                .{ .bool = b }
            else if (zrow.getBlob(idx)) |b|
                .{ .string = aa.dupe(u8, b) catch return error.OutOfMemory }
            else
                .null,
        };
    }

    fn execFn(
        ptr: *anyopaque,
        sql_str: []const u8,
        args: []const sqlx.Value,
    ) sqlx.errors.ResultT(sqlx.ExecResult) {
        const self: *ZentConn = @ptrCast(@alignCast(ptr));
        const drv = self.activeDriver();

        const translated = try translateSqlIfNeeded(self.allocator, drv.dialect(), sql_str);
        defer if (translated) |t| self.allocator.free(t);
        const eff_sql = translated orelse sql_str;

        var stack_args: [16]zvalue = undefined;
        var heap_args: ?[]zvalue = null;
        defer if (heap_args) |ha| self.allocator.free(ha);
        const zargs: []const zvalue = if (args.len <= stack_args.len) blk: {
            for (args, 0..) |a, i| stack_args[i] = convertArg(a);
            break :blk stack_args[0..args.len];
        } else blk: {
            const ha = self.allocator.alloc(zvalue, args.len) catch return error.OutOfMemory;
            heap_args = ha;
            for (args, 0..) |a, i| ha[i] = convertArg(a);
            break :blk ha;
        };

        const res = drv.exec(eff_sql, zargs) catch |err| return mapError(err);
        return .{
            .rows_affected = std.math.cast(u64, res.rows_affected) orelse std.math.maxInt(u64),
            .last_insert_id = res.last_insert_id orelse 0,
        };
    }

    fn closeFn(ptr: *anyopaque) void {
        const self: *ZentConn = @ptrCast(@alignCast(ptr));
        if (self.tx) |t| {
            t.rollback() catch {};
            t.deinit();
            self.tx = null;
        }
        // Do NOT close `self.driver`: owned by the caller's zent env / ConnPool.
        self.allocator.destroy(self);
    }

    fn pingFn(ptr: *anyopaque) sqlx.errors.Result {
        const self: *ZentConn = @ptrCast(@alignCast(ptr));
        self.activeDriver().ping() catch |err| return mapError(err);
    }

    fn beginFn(ptr: *anyopaque) sqlx.errors.Result {
        const self: *ZentConn = @ptrCast(@alignCast(ptr));
        if (self.tx != null) return error.TransactionFailed;
        self.tx = self.driver.beginTx() catch |err| return mapError(err);
    }

    fn commitFn(ptr: *anyopaque) sqlx.errors.Result {
        const self: *ZentConn = @ptrCast(@alignCast(ptr));
        const t = self.tx orelse return error.TransactionFailed;
        self.tx = null;
        defer t.deinit();
        t.commit() catch |err| return mapError(err);
    }

    fn rollbackFn(ptr: *anyopaque) sqlx.errors.Result {
        const self: *ZentConn = @ptrCast(@alignCast(ptr));
        const t = self.tx orelse return error.TransactionFailed;
        self.tx = null;
        defer t.deinit();
        t.rollback() catch |err| return mapError(err);
    }

    fn prepareFn(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        sql_str: []const u8,
    ) sqlx.errors.ResultT(sqlx.Stmt) {
        const self: *ZentConn = @ptrCast(@alignCast(ptr));
        const stmt = allocator.create(ZentStmt) catch return error.OutOfMemory;
        errdefer allocator.destroy(stmt);
        const sql_copy = allocator.dupe(u8, sql_str) catch return error.OutOfMemory;
        stmt.* = .{
            .allocator = allocator,
            .conn = self,
            .sql = sql_copy,
        };
        return stmt.toStmt();
    }
};

/// Statement adapter forwarding to `ZentConn` (zent drivers cache prepared
/// statements internally via `ConnPool.Options.statement_cache`).
const ZentStmt = struct {
    allocator: std.mem.Allocator,
    conn: *ZentConn,
    sql: []u8,

    fn toStmt(self: *ZentStmt) sqlx.Stmt {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = sqlx.Stmt.VTable{
        .query = queryFn,
        .exec = execFn,
        .close = closeFn,
    };

    fn queryFn(ptr: *anyopaque, allocator: std.mem.Allocator, args: []const sqlx.Value) sqlx.errors.ResultT(sqlx.Rows) {
        const self: *ZentStmt = @ptrCast(@alignCast(ptr));
        return ZentConn.queryFn(self.conn, allocator, self.sql, args);
    }

    fn execFn(ptr: *anyopaque, args: []const sqlx.Value) sqlx.errors.ResultT(sqlx.ExecResult) {
        const self: *ZentStmt = @ptrCast(@alignCast(ptr));
        return ZentConn.execFn(self.conn, self.sql, args);
    }

    fn closeFn(ptr: *anyopaque) void {
        const self: *ZentStmt = @ptrCast(@alignCast(ptr));
        self.allocator.free(self.sql);
        self.allocator.destroy(self);
    }
};

// ============================================================================
// End-to-end integration tests: zmodu components running on zent drivers
// ============================================================================

test "sqlx_bridge preserves exact SQL types via Row.columnType (numeric TEXT stays .string)" {
    const allocator = std.testing.allocator;
    var drv = try zent.sql_sqlite.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    var client = try sqlxClient(allocator, std.testing.io, drv.asDriver(), .{});
    defer client.deinit();

    _ = try client.exec(
        "CREATE TABLE items (id INTEGER PRIMARY KEY, price REAL, phone TEXT, note TEXT)",
        &.{},
    );
    _ = try client.exec(
        "INSERT INTO items (id, price, phone, note) VALUES (?, ?, ?, ?)",
        &.{ .{ .int = 42 }, .{ .float = 19.5 }, .{ .string = "13800138000" }, .null },
    );

    var rows = try client.query("SELECT id, price, phone, note FROM items WHERE id = ?", &.{.{ .int = 42 }});
    defer rows.deinit();
    try std.testing.expectEqual(@as(usize, 1), rows.rows.len);

    var row = rows.rows[0];
    try std.testing.expectEqual(@as(i64, 42), row.get("id").?.int);
    try std.testing.expectEqual(@as(f64, 19.5), row.get("price").?.float);
    // Numeric TEXT must stay `.string`, never coerced to `.int`.
    try std.testing.expectEqualStrings("13800138000", row.get("phone").?.string);
    try std.testing.expect(row.get("note").? == .null);

    // Struct scanning works end-to-end.
    const Item = struct { id: i64, price: f64, phone: []const u8, note: ?[]const u8 };
    var scanned = try client.queryRowBorrowed(Item, "SELECT id, price, phone, note FROM items WHERE id = ?", &.{.{ .int = 42 }});
    defer scanned.deinit();
    try std.testing.expectEqual(@as(i64, 42), scanned.value.id);
    try std.testing.expectEqualStrings("13800138000", scanned.value.phone);
    try std.testing.expectEqual(@as(?[]const u8, null), scanned.value.note);
}

test "sqlx_bridge runs zmodu DistributedLock, CatalogPermDb, Outbox, and AI RunAuditStore on zent" {
    const allocator = std.testing.allocator;
    var drv = try zent.sql_sqlite.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    var client = try sqlxClient(allocator, std.testing.io, drv.asDriver(), .{});
    defer client.deinit();
    try client.ping();

    // 1. DistributedLock (SqlLock)
    const LockT = zmodu.DistributedLock.SqlLock(sqlx.Client);
    var lock_a = try LockT.init(allocator, std.testing.io, &client, "zmodu_locks", .sqlite);
    defer lock_a.deinit();
    var lock_b = try LockT.init(allocator, std.testing.io, &client, "zmodu_locks", .sqlite);
    defer lock_b.deinit();
    try std.testing.expect(try lock_a.lock().tryAcquire("cron:billing", 30_000));
    try std.testing.expect(!(try lock_b.lock().tryAcquire("cron:billing", 30_000)));
    lock_a.lock().release("cron:billing");
    try std.testing.expect(try lock_b.lock().tryAcquire("cron:billing", 30_000));
    lock_b.lock().release("cron:billing");

    // 2. CatalogPermDb (security)
    try zmodu.security.CatalogPermDb.ensureSchema(&client);
    try zmodu.security.CatalogPermDb.grant(&client, "admin", "orders:write");
    const perms = try zmodu.security.CatalogPermDb.permissionsCsv(allocator, &client, &.{"admin"});
    defer allocator.free(perms);
    try std.testing.expectEqualStrings("orders:write", perms);

    // 3. TransactionJournal (distributed)
    var backend = zmodu.data.SqlxBackend{ .client = &client, .allocator = allocator };
    var journal = zmodu.TransactionJournal.initWithBackend(allocator, backend);
    defer journal.deinit();
    try journal.migrate();
    try journal.record(.{
        .tx_id = "tx-100",
        .state = .prepared,
        .participants = "inventory,payment",
        .updated_at = 1_700_000_000,
    });
    const in_doubt = try journal.recover(allocator);
    defer zmodu.TransactionJournal.freeInDoubt(allocator, in_doubt);
    try std.testing.expectEqual(@as(usize, 1), in_doubt.len);
    try std.testing.expectEqualStrings("tx-100", in_doubt[0].tx_id);

    // 4. AI RunAuditStore (ai)
    var audit = zmodu.ai.run_audit.RunAuditStore.init(allocator, &backend);
    try audit.migrate();
    try audit.record(.{
        .run_id = "run-42",
        .kind = .agent,
        .status = "completed",
        .tenant_id = 7,
        .steps = 2,
        .duration_ms = 500,
        .prompt_tokens = 120,
        .completion_tokens = 40,
    });
    try std.testing.expectEqual(@as(usize, 1), try audit.count());
}

test "sqlx_bridge supports transactions (commit + rollback) on single conn and zent ConnPool" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db_path = try std.fs.path.join(allocator, &.{ ".zig-cache/tmp", &tmp.sub_path, "bridge_pool.db" });
    defer allocator.free(db_path);

    const Pool = zent.sql_pool.ConnPool(zent.sql_sqlite.SQLiteDriver);
    const Ctx = struct { path: []const u8 };
    var ctx = Ctx{ .path = db_path };
    const connectFn = struct {
        fn connect(raw: ?*anyopaque, a: std.mem.Allocator) anyerror!zent.sql_sqlite.SQLiteDriver {
            const c: *const Ctx = @ptrCast(@alignCast(raw.?));
            return zent.sql_sqlite.SQLiteDriver.open(a, c.path);
        }
    }.connect;

    var pool = try Pool.init(allocator, .{
        .min_connections = 1,
        .max_connections = 4,
        .connectCtx = connectFn,
        .connect_ctx = &ctx,
        .io = std.testing.io,
    });
    defer pool.deinit();

    var client = try sqlxClientFromPool(allocator, std.testing.io, &pool);
    defer client.deinit();

    _ = try client.exec("CREATE TABLE ledger (id INTEGER PRIMARY KEY, amt INTEGER)", &.{});

    // Committed transaction
    {
        var tx = try client.beginTx();
        errdefer tx.rollback() catch {};
        _ = try tx.exec("INSERT INTO ledger (id, amt) VALUES (?, ?)", &.{ .{ .int = 1 }, .{ .int = 500 } });
        try tx.commit();
    }

    // Rolled-back transaction
    {
        var tx = try client.beginTx();
        _ = try tx.exec("INSERT INTO ledger (id, amt) VALUES (?, ?)", &.{ .{ .int = 2 }, .{ .int = 999 } });
        try tx.rollback();
    }

    const total = (try client.queryScalar(i64, "SELECT COUNT(*) FROM ledger", &.{})) orelse 0;
    try std.testing.expectEqual(@as(i64, 1), total);
}
