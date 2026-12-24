//! Transactional Outbox Pattern — guarantees at-least-once event delivery.
//!
//! Writes events to an `outbox` table in the same DB transaction as business data.
//! A background poller reads unprocessed events and publishes to DistributedEventBus.
//!
//! Architecture:
//!   Business Tx { INSERT order + INSERT outbox } → commit
//!   OutboxPoller reads outbox → DistributedEventBus.publish()
//!   On success → mark outbox entry as processed
//!   On failure → increment retry_count, move to DLQ after max_retries

const std = @import("std");
const EventBus = @import("../core/EventBus.zig").TypedEventBus;
const Time = @import("../core/Time.zig");
const sqlx = @import("../sqlx/sqlx.zig");

/// A single outbox message stored in the database.
pub const OutboxEntry = struct {
    id: i64,
    topic: []const u8,
    payload: []const u8,
    tenant_id: ?i64 = null,
    status: OutboxStatus,
    retry_count: u32,
    max_retries: u32,
    created_at: i64,
    updated_at: i64,
    error_message: ?[]const u8,
};

/// Message lifecycle in the outbox.
pub const OutboxStatus = enum(u8) {
    pending = 0, // Awaiting first delivery attempt
    processing = 1, // Currently being delivered
    delivered = 2, // Successfully published
    failed = 3, // All retries exhausted, moved to DLQ
};

/// Configuration for the outbox publisher.
pub const OutboxConfig = struct {
    /// Maximum number of times to retry a failed message.
    max_retries: u32 = 5,

    /// Minimum delay between retry attempts (seconds).
    retry_delay_seconds: u64 = 30,

    /// How many entries to poll per batch.
    batch_size: usize = 100,

    /// Polling interval for the background poller (milliseconds).
    poll_interval_ms: u64 = 1000,

    /// After this many seconds, unprocessed entries are considered stale.
    stale_threshold_seconds: u64 = 300,
};

/// Outbox table DDL dialect.
pub const OutboxDialect = enum {
    mysql,
    postgres,
    sqlite,
};

/// OutboxPublisher — embedded within a business service, writes to outbox table.
pub const OutboxPublisher = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    config: OutboxConfig,

    pub fn init(allocator: std.mem.Allocator, config: OutboxConfig) Self {
        return .{ .allocator = allocator, .config = config };
    }

    /// Build SQL to create the outbox table (MySQL dialect — the value this
    /// returned before dialects existed; kept so existing callers are not
    /// broken).
    ///
    /// Prefer `ensureTable` (when you have a client) or `migrationSqlFor`: this
    /// no-argument form answers MySQL DDL, and SQLite / PostgreSQL reject
    /// `BIGINT AUTO_INCREMENT`.
    pub fn migrationSql() []const u8 {
        return migrationSqlWithDialect(.mysql);
    }

    /// Build the outbox DDL for `driver` — the dialect-safe form of
    /// `migrationSql()`.
    pub fn migrationSqlFor(driver: sqlx.Driver) []const u8 {
        return migrationSqlWithDialect(switch (driver) {
            .sqlite => .sqlite,
            .postgres => .postgres,
            .mysql => .mysql,
        });
    }

    /// Create the outbox table (and index) on `client`'s connection, in its
    /// dialect. Call once at startup; `CREATE TABLE/INDEX IF NOT EXISTS` makes
    /// it idempotent. Executes table and index DDL as separate statements so
    /// SQLite (`sqlite3_prepare_v2`, which stops at the first `;`) and single-
    /// statement PG paths always create `idx_status_created`.
    pub fn ensureTable(client: *sqlx.Client) !void {
        const full = migrationSqlFor(client.config.driver);
        var it = std.mem.splitScalar(u8, full, ';');
        while (it.next()) |raw| {
            const stmt = std.mem.trim(u8, raw, " \t\r\n");
            if (stmt.len == 0) continue;
            _ = try client.exec(stmt, &.{});
        }
    }

    /// Build SQL to create the outbox table for the given dialect.
    /// `tenant_id` is nullable for backwards compatibility with single-tenant
    /// deployments; multi-tenant SaaS should scope writes via
    /// `buildInsertForTenant` and filter readers by the column.
    pub fn migrationSqlWithDialect(dialect: OutboxDialect) []const u8 {
        return switch (dialect) {
            .mysql =>
            \\CREATE TABLE IF NOT EXISTS event_outbox (
            \\    id BIGINT AUTO_INCREMENT PRIMARY KEY,
            \\    topic VARCHAR(255) NOT NULL,
            \\    payload TEXT NOT NULL,
            \\    tenant_id BIGINT NULL,
            \\    status TINYINT NOT NULL DEFAULT 0,
            \\    retry_count INT NOT NULL DEFAULT 0,
            \\    max_retries INT NOT NULL DEFAULT 5,
            \\    created_at BIGINT NOT NULL,
            \\    updated_at BIGINT NOT NULL,
            \\    error_message TEXT NULL,
            \\    INDEX idx_status_created (status, created_at)
            \\);
            ,
            .postgres =>
            \\CREATE TABLE IF NOT EXISTS event_outbox (
            \\    id BIGSERIAL PRIMARY KEY,
            \\    topic VARCHAR(255) NOT NULL,
            \\    payload TEXT NOT NULL,
            \\    tenant_id BIGINT NULL,
            \\    status SMALLINT NOT NULL DEFAULT 0,
            \\    retry_count INT NOT NULL DEFAULT 0,
            \\    max_retries INT NOT NULL DEFAULT 5,
            \\    created_at BIGINT NOT NULL,
            \\    updated_at BIGINT NOT NULL,
            \\    error_message TEXT NULL
            \\);
            \\CREATE INDEX IF NOT EXISTS idx_status_created ON event_outbox (status, created_at);
            ,
            .sqlite =>
            \\CREATE TABLE IF NOT EXISTS event_outbox (
            \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
            \\    topic TEXT NOT NULL,
            \\    payload TEXT NOT NULL,
            \\    tenant_id INTEGER NULL,
            \\    status INTEGER NOT NULL DEFAULT 0,
            \\    retry_count INTEGER NOT NULL DEFAULT 0,
            \\    max_retries INTEGER NOT NULL DEFAULT 5,
            \\    created_at INTEGER NOT NULL,
            \\    updated_at INTEGER NOT NULL,
            \\    error_message TEXT NULL
            \\);
            \\CREATE INDEX IF NOT EXISTS idx_status_created ON event_outbox (status, created_at);
            ,
        };
    }

    /// Column list shared by both INSERT shapes; they differ only in the
    /// `tenant_id` slot (bound parameter vs. NULL literal), never in column
    /// order or placeholder count.
    const insert_columns =
        "INSERT INTO event_outbox (topic, payload, tenant_id, status, retry_count, max_retries, created_at, updated_at)\n";

    /// Unscoped insert: five placeholders — `tenant_id` is a NULL literal, so
    /// it consumes no slot. Bind order: topic, payload, max_retries,
    /// created_at, updated_at.
    const insert_sql_unscoped = insert_columns ++ "VALUES (?, ?, NULL, 0, 0, ?, ?, ?)";

    /// Tenant-scoped insert: six placeholders — `tenant_id` is bound in slot 3.
    /// Bind order: topic, payload, tenant_id, max_retries, created_at, updated_at.
    const insert_sql_tenant = insert_columns ++ "VALUES (?, ?, ?, 0, 0, ?, ?, ?)";

    /// Generate the INSERT SQL for an outbox entry (tenant-scoped variant).
    /// Caller should execute this within a transaction alongside business data,
    /// binding `params` in declaration order (see `insert_sql_tenant`).
    pub fn buildInsertForTenant(
        self: *Self,
        topic: []const u8,
        payload: []const u8,
        tenant_id: i64,
    ) !OutboxInsert {
        return self.buildInsertWithTenant(topic, payload, tenant_id);
    }

    /// Generate the INSERT SQL for an outbox entry (no tenant).
    /// Caller should execute this within a transaction alongside business data,
    /// binding `params` in declaration order (see `insert_sql_unscoped`).
    pub fn buildInsert(
        self: *Self,
        topic: []const u8,
        payload: []const u8,
    ) !OutboxInsert {
        return self.buildInsertWithTenant(topic, payload, null);
    }

    fn buildInsertWithTenant(
        self: *Self,
        topic: []const u8,
        payload: []const u8,
        tenant_id: ?i64,
    ) OutboxInsert {
        const now = Time.monotonicNowSeconds();

        return OutboxInsert{
            .sql = if (tenant_id == null) insert_sql_unscoped else insert_sql_tenant,
            .params = .{
                .topic = topic,
                .payload = payload,
                .tenant_id = tenant_id,
                .max_retries = self.config.max_retries,
                .created_at = now,
                .updated_at = now,
            },
        };
    }

    /// Prepared INSERT statement for binding into a SQL transaction. `sql`'s
    /// placeholders follow `params` in declaration order — the tenant-scoped
    /// shape carries one extra placeholder in slot 3 (`tenant_id`).
    pub const OutboxInsert = struct {
        sql: []const u8,
        params: struct {
            topic: []const u8,
            payload: []const u8,
            tenant_id: ?i64 = null,
            max_retries: u32,
            created_at: i64,
            updated_at: i64,
        },
    };

    /// Policy for explicitly resubmitting failed (DLQ) outbox entries —
    /// mirrors Spring Modulith's `FailedEventPublications.resubmit()` +
    /// staleness monitor: only entries matching the criteria move back to
    /// `pending` and are picked up by the poller again.
    pub const OutboxResubmitPolicy = struct {
        /// Only resubmit entries whose final `retry_count` is <= this.
        /// `null` = no limit (all failed entries).
        max_attempts: ?u32 = null,
        /// Only resubmit entries last updated at least this many seconds ago.
        /// `null` = no time gate (resubmit immediately).
        older_than_seconds: ?u64 = null,
        /// Restrict to one tenant's entries. `null` = all tenants.
        tenant_id: ?i64 = null,
    };

    /// Build the resubmit UPDATE: failed entries → pending with a fresh
    /// retry budget. Caller executes it and can report rows_affected.
    /// `now_ms` is the monotonic clock value used for the staleness gate.
    pub fn buildResubmit(self: *Self, policy: OutboxResubmitPolicy, now_ms: i64) ![]const u8 {
        var sql = std.ArrayList(u8).empty;
        defer sql.deinit(self.allocator);
        try sql.appendSlice(self.allocator, "UPDATE event_outbox SET status = 0, retry_count = 0, error_message = NULL, updated_at = ");
        var num_buf: [24]u8 = undefined;
        try sql.appendSlice(self.allocator, try std.fmt.bufPrint(&num_buf, "{d}", .{@divTrunc(now_ms, 1000)}));
        try sql.appendSlice(self.allocator, " WHERE status = 3");
        if (policy.max_attempts) |m| {
            try sql.appendSlice(self.allocator, " AND retry_count <= ");
            try sql.appendSlice(self.allocator, try std.fmt.bufPrint(&num_buf, "{d}", .{m}));
        }
        if (policy.older_than_seconds) |secs| {
            try sql.appendSlice(self.allocator, " AND updated_at <= ");
            const now_s = @divTrunc(now_ms, 1000);
            const delta = std.math.cast(i64, secs) orelse std.math.maxInt(i64);
            const cutoff = std.math.sub(i64, now_s, delta) catch std.math.minInt(i64);
            try sql.appendSlice(self.allocator, try std.fmt.bufPrint(&num_buf, "{d}", .{cutoff}));
        }
        if (policy.tenant_id) |t| {
            try sql.appendSlice(self.allocator, " AND tenant_id = ");
            try sql.appendSlice(self.allocator, try std.fmt.bufPrint(&num_buf, "{d}", .{t}));
        }
        return sql.toOwnedSlice(self.allocator);
    }

    /// External contract mapping: internal topic → stable external topic.
    /// Mirrors Spring Modulith's `@Externalized("$target::$key")` — the
    /// internal domain event name is replaced by the contract exposed to
    /// downstream consumers, so topic renames don't break subscribers.
    pub const ExternalTopicMapping = struct {
        internal: []const u8,
        external: []const u8,
    };

    /// Result of `externalize` — the insert plus ownership info so the
    /// caller can free allocated topic/payload (the envelope is always
    /// allocated; the topic only when remapped).
    pub const ExternalizedInsert = struct {
        insert: OutboxInsert,
        topic_owned: bool = false,

        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            if (self.topic_owned) allocator.free(self.insert.params.topic);
            allocator.free(self.insert.params.payload); // envelope always owned
        }
    };

    /// Apply externalization to a publish: map the internal topic to its
    /// external contract and wrap the payload in a stable envelope
    /// `{"event":"<external>","data":<payload>}`. Caller executes
    /// `result.insert` inside the business transaction and calls
    /// `result.deinit(allocator)` after binding.
    pub fn externalize(
        self: *Self,
        topic: []const u8,
        payload: []const u8,
        tenant_id: ?i64,
        mappings: []const ExternalTopicMapping,
    ) !ExternalizedInsert {
        var external_topic = topic;
        for (mappings) |m| {
            if (std.mem.eql(u8, m.internal, topic)) {
                external_topic = m.external;
                break;
            }
        }
        const topic_owned = !std.mem.eql(u8, external_topic, topic);
        var owned_topic: ?[]const u8 = null;
        errdefer if (owned_topic) |t| self.allocator.free(t);
        if (topic_owned) {
            owned_topic = try self.allocator.dupe(u8, external_topic);
            external_topic = owned_topic.?;
        }
        const escaped_topic = try std.json.Stringify.valueAlloc(self.allocator, external_topic, .{});
        defer self.allocator.free(escaped_topic);
        const envelope = try self.allocator.print("{{\"event\":{s},\"data\":{s}}}", .{ escaped_topic, payload });
        errdefer self.allocator.free(envelope);
        const insert = if (tenant_id) |t|
            try self.buildInsertForTenant(external_topic, envelope, t)
        else
            try self.buildInsert(external_topic, envelope);
        return .{ .insert = insert, .topic_owned = topic_owned };
    }
};

/// OutboxPoller — background task that reads from outbox and publishes events.
pub const OutboxPoller = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    config: OutboxConfig,
    outbox_table: []const u8,
    publisher_fn: *const fn (topic: []const u8, payload: []const u8) anyerror!void,
    error_handler_fn: ?*const fn (entry: OutboxEntry) void,

    pub fn init(
        allocator: std.mem.Allocator,
        config: OutboxConfig,
        publisher: *const fn (topic: []const u8, payload: []const u8) anyerror!void,
    ) Self {
        return .{
            .allocator = allocator,
            .config = config,
            .outbox_table = "event_outbox",
            .publisher_fn = publisher,
            .error_handler_fn = null,
        };
    }

    /// Set a custom error handler for failed messages.
    pub fn onError(self: *Self, handler: *const fn (entry: OutboxEntry) void) void {
        self.error_handler_fn = handler;
    }

    /// Build the SELECT query to fetch pending outbox entries.
    pub fn buildSelectPending(self: *Self) ![]const u8 {
        return self.allocator.print(
            "SELECT id, topic, payload, tenant_id, status, retry_count, max_retries, created_at, updated_at, error_message FROM {s} WHERE status IN (0, 1) AND retry_count < max_retries ORDER BY created_at ASC LIMIT {d}",
            .{ self.outbox_table, self.config.batch_size },
        );
    }

    /// Build the UPDATE query to mark an entry as processing.
    pub fn buildMarkProcessing(self: *Self, entry_id: i64) ![]const u8 {
        const now = Time.monotonicNowSeconds();
        return self.allocator.print(
            "UPDATE {s} SET status = 1, updated_at = {d} WHERE id = {d}",
            .{ self.outbox_table, now, entry_id },
        );
    }

    /// Build the UPDATE query to mark an entry as delivered.
    pub fn buildMarkDelivered(self: *Self, entry_id: i64) ![]const u8 {
        const now = Time.monotonicNowSeconds();
        return self.allocator.print(
            "UPDATE {s} SET status = 2, updated_at = {d} WHERE id = {d}",
            .{ self.outbox_table, now, entry_id },
        );
    }

    fn escapeSqlLiteral(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(allocator);
        for (raw) |c| {
            if (c == '\'') {
                try out.appendSlice(allocator, "''");
            } else if (c == 0) {
                continue;
            } else {
                try out.append(allocator, c);
            }
        }
        return out.toOwnedSlice(allocator);
    }

    /// Build the UPDATE query to record a retry failure.
    pub fn buildMarkRetry(self: *Self, entry_id: i64, retry_count: u32, error_msg: []const u8) ![]const u8 {
        try sqlx.validateIdentifier(self.outbox_table);
        const now = Time.monotonicNowSeconds();
        const safe_err = try escapeSqlLiteral(self.allocator, error_msg);
        defer self.allocator.free(safe_err);
        return self.allocator.print(
            "UPDATE {s} SET retry_count = {d}, error_message = '{s}', updated_at = {d} WHERE id = {d}",
            .{ self.outbox_table, retry_count, safe_err, now, entry_id },
        );
    }

    /// Build the UPDATE query to mark an entry as permanently failed.
    pub fn buildMarkFailed(self: *Self, entry_id: i64, error_msg: []const u8) ![]const u8 {
        try sqlx.validateIdentifier(self.outbox_table);
        const now = Time.monotonicNowSeconds();
        const safe_err = try escapeSqlLiteral(self.allocator, error_msg);
        defer self.allocator.free(safe_err);
        return self.allocator.print(
            "UPDATE {s} SET status = 3, error_message = '{s}', updated_at = {d} WHERE id = {d}",
            .{ self.outbox_table, safe_err, now, entry_id },
        );
    }

    /// Process one outbox entry — publish it and update status.
    /// Called by the poller for each pending entry.
    pub fn processEntry(self: *Self, entry: OutboxEntry) void {
        // Attempt to publish
        self.publisher_fn(entry.topic, entry.payload) catch |err| {
            const new_retry_count = entry.retry_count + 1;
            const err_msg = @errorName(err);

            if (new_retry_count >= entry.max_retries) {
                // Max retries exhausted — mark as failed
                std.log.warn("[Outbox] Permanently failed: topic={s}, id={d}, error={s}", .{
                    entry.topic, entry.id, err_msg,
                });
                if (self.error_handler_fn) |handler| {
                    var failed_entry = entry;
                    failed_entry.retry_count = new_retry_count;
                    failed_entry.error_message = err_msg;
                    handler(failed_entry);
                }
            } else {
                // Will retry on next poll cycle
                std.log.warn("[Outbox] Delivery failed (attempt {d}/{d}): topic={s}, id={d}, error={s}", .{
                    new_retry_count, entry.max_retries, entry.topic, entry.id, err_msg,
                });
            }
            return;
        };

        // Success
        std.log.debug("[Outbox] Delivered: topic={s}, id={d}", .{ entry.topic, entry.id });
    }
};

/// Outbox stats for monitoring.
pub const OutboxStats = struct {
    pending: usize,
    processing: usize,
    delivered: usize,
    failed: usize,
    total: usize,

    pub fn buildQuery(table_name: []const u8) []const u8 {
        _ = table_name;
        return "SELECT status, COUNT(*) as cnt FROM event_outbox GROUP BY status";
    }
};

// ==================== Tests ====================

/// Number of `?` placeholders in `sql`.
fn countPlaceholders(sql: []const u8) usize {
    return std.mem.count(u8, sql, "?");
}

test "OutboxPublisher buildInsert" {
    const allocator = std.testing.allocator;
    var publisher = OutboxPublisher.init(allocator, .{});
    const insert = try publisher.buildInsert("order.created", "{\"id\":1}");
    try std.testing.expect(insert.sql.len > 0);
    try std.testing.expectEqualStrings("order.created", insert.params.topic);
    try std.testing.expectEqualStrings("{\"id\":1}", insert.params.payload);
    try std.testing.expect(insert.params.tenant_id == null);
    // One placeholder per bound param: a `tenant_id` *placeholder* here would
    // take `max_retries` as the tenant and leave `updated_at` (NOT NULL in every
    // migration dialect) unbound — the ai-ops failure, 2026-09-17.
    try std.testing.expectEqual(@as(usize, 5), countPlaceholders(insert.sql));
    try std.testing.expect(std.mem.indexOf(u8, insert.sql, "VALUES (?, ?, NULL, 0, 0, ?, ?, ?)") != null);
}

test "OutboxPublisher buildInsertForTenant" {
    const allocator = std.testing.allocator;
    var publisher = OutboxPublisher.init(allocator, .{});
    const insert = try publisher.buildInsertForTenant("order.created", "{\"id\":1}", 42);
    try std.testing.expectEqual(@as(?i64, 42), insert.params.tenant_id);
    try std.testing.expect(std.mem.indexOf(u8, insert.sql, "tenant_id") != null);
    // The scoped shape binds the tenant, so it has one placeholder more.
    try std.testing.expectEqual(@as(usize, 6), countPlaceholders(insert.sql));
}

test "OutboxPublisher unscoped insert fills every NOT NULL column" {
    const allocator = std.testing.allocator;
    var client = @import("../sqlx/sqlx.zig").Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    // The shipped DDL (table first; the index that follows is not part of the
    // insert contract).
    _ = try client.exec(OutboxPublisher.migrationSqlWithDialect(.sqlite), &.{});

    var publisher = OutboxPublisher.init(allocator, .{ .max_retries = 3 });
    const insert = try publisher.buildInsert("order.created", "{\"id\":1}");
    _ = try client.exec(insert.sql, &.{
        .{ .string = insert.params.topic },
        .{ .string = insert.params.payload },
        .{ .int = @intCast(insert.params.max_retries) },
        .{ .int = insert.params.created_at },
        .{ .int = insert.params.updated_at },
    });

    var cursor = try client.queryCursorEx(
        "SELECT topic, payload, tenant_id, status, max_retries, created_at, updated_at FROM event_outbox",
        &.{},
        .{},
    );
    defer cursor.deinit();
    const row = (try cursor.next()).?;
    try std.testing.expectEqualStrings("order.created", row.get("topic").?.string);
    try std.testing.expectEqualStrings("{\"id\":1}", row.get("payload").?.string);
    // The driver reports SQL NULL as a missing `?Value`, so the tenant column is
    // `== null` (the SELECT above is what makes that unambiguous).
    try std.testing.expectEqual(@as(usize, 7), row.columns.len);
    try std.testing.expect(row.get("tenant_id") == null);
    try std.testing.expectEqual(@as(i64, 0), row.get("status").?.int);
    try std.testing.expectEqual(@as(i64, 3), row.get("max_retries").?.int);
    const created_at = row.get("created_at").?.int;
    try std.testing.expect(created_at > 0);
    try std.testing.expectEqual(created_at, row.get("updated_at").?.int);
}

test "OutboxPublisher migrationSql" {
    const sql = OutboxPublisher.migrationSql();
    try std.testing.expect(std.mem.indexOf(u8, sql, "CREATE TABLE IF NOT EXISTS event_outbox") != null);
    try std.testing.expect(std.mem.indexOf(u8, sql, "PRIMARY KEY") != null);
    try std.testing.expect(std.mem.indexOf(u8, sql, "idx_status_created") != null);
    try std.testing.expect(std.mem.indexOf(u8, sql, "tenant_id BIGINT NULL") != null);
}

test "OutboxPublisher migrationSql dialects" {
    const pg = OutboxPublisher.migrationSqlWithDialect(.postgres);
    try std.testing.expect(std.mem.indexOf(u8, pg, "BIGSERIAL") != null);
    try std.testing.expect(std.mem.indexOf(u8, pg, "tenant_id BIGINT NULL") != null);
    try std.testing.expect(std.mem.indexOf(u8, pg, "CREATE INDEX IF NOT EXISTS idx_status_created") != null);

    const sqlite = OutboxPublisher.migrationSqlWithDialect(.sqlite);
    try std.testing.expect(std.mem.indexOf(u8, sqlite, "AUTOINCREMENT") != null);
    try std.testing.expect(std.mem.indexOf(u8, sqlite, "tenant_id INTEGER NULL") != null);

    const mysql = OutboxPublisher.migrationSqlWithDialect(.mysql);
    try std.testing.expectEqualStrings(OutboxPublisher.migrationSql(), mysql);
}

test "OutboxPublisher migrationSqlFor maps the driver, ensureTable builds the table" {
    // `migrationSql()` answers MySQL DDL; the driver-aware entry points must
    // not hand SQLite a `BIGINT AUTO_INCREMENT`.
    try std.testing.expectEqualStrings(OutboxPublisher.migrationSqlWithDialect(.sqlite), OutboxPublisher.migrationSqlFor(.sqlite));
    try std.testing.expectEqualStrings(OutboxPublisher.migrationSqlWithDialect(.postgres), OutboxPublisher.migrationSqlFor(.postgres));
    try std.testing.expectEqualStrings(OutboxPublisher.migrationSql(), OutboxPublisher.migrationSqlFor(.mysql));
    try std.testing.expect(std.mem.indexOf(u8, OutboxPublisher.migrationSqlFor(.sqlite), "AUTO_INCREMENT") == null);

    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    try OutboxPublisher.ensureTable(&client);
    // Idempotent: a second startup call must not fail.
    try OutboxPublisher.ensureTable(&client);
}

test "OutboxPublisher buildResubmit full reset" {
    const allocator = std.testing.allocator;
    var publisher = OutboxPublisher.init(allocator, .{});
    const sql = try publisher.buildResubmit(.{}, 1_000_000);
    defer allocator.free(sql);
    try std.testing.expect(std.mem.indexOf(u8, sql, "SET status = 0, retry_count = 0, error_message = NULL") != null);
    try std.testing.expect(std.mem.indexOf(u8, sql, "WHERE status = 3") != null);
    // No policy → no extra WHERE clauses.
    try std.testing.expect(std.mem.indexOf(u8, sql, "AND retry_count") == null);
}

test "OutboxPublisher buildResubmit honors policy" {
    const allocator = std.testing.allocator;
    var publisher = OutboxPublisher.init(allocator, .{});
    const now_ms: i64 = 1_000_000;
    const sql = try publisher.buildResubmit(.{
        .max_attempts = 3,
        .older_than_seconds = 60,
        .tenant_id = 42,
    }, now_ms);
    defer allocator.free(sql);
    try std.testing.expect(std.mem.indexOf(u8, sql, "AND retry_count <= 3") != null);
    try std.testing.expect(std.mem.indexOf(u8, sql, "AND updated_at <= 940") != null); // 1000 - 60
    try std.testing.expect(std.mem.indexOf(u8, sql, "AND tenant_id = 42") != null);
}

test "OutboxPublisher externalize maps topic and wraps envelope" {
    const allocator = std.testing.allocator;
    var publisher = OutboxPublisher.init(allocator, .{});
    const mappings = [_]OutboxPublisher.ExternalTopicMapping{
        .{ .internal = "order.created", .external = "orders.created.v1" },
    };
    var ext = try publisher.externalize("order.created", "{\"id\":1}", 7, &mappings);
    defer ext.deinit(allocator);
    try std.testing.expectEqualStrings("orders.created.v1", ext.insert.params.topic);
    try std.testing.expect(std.mem.indexOf(u8, ext.insert.params.payload, "{\"event\":\"orders.created.v1\",\"data\":{\"id\":1}}") != null);
    try std.testing.expectEqual(@as(?i64, 7), ext.insert.params.tenant_id);
    try std.testing.expect(ext.topic_owned);
}

test "OutboxPublisher externalize passthrough when unmapped" {
    const allocator = std.testing.allocator;
    var publisher = OutboxPublisher.init(allocator, .{});
    const mappings = [_]OutboxPublisher.ExternalTopicMapping{
        .{ .internal = "order.created", .external = "orders.created.v1" },
    };
    var ext = try publisher.externalize("other.event", "{\"x\":1}", null, &mappings);
    defer ext.deinit(allocator);
    try std.testing.expectEqualStrings("other.event", ext.insert.params.topic);
    try std.testing.expect(!ext.topic_owned);
}

test "OutboxPoller build queries" {
    const allocator = std.testing.allocator;
    const publisher = struct {
        fn pubFn(topic: []const u8, payload: []const u8) anyerror!void {
            _ = topic;
            _ = payload;
        }
    }.pubFn;

    var poller = OutboxPoller.init(allocator, .{ .batch_size = 10 }, &publisher);

    const select_sql = try poller.buildSelectPending();
    defer allocator.free(select_sql);
    try std.testing.expect(std.mem.indexOf(u8, select_sql, "SELECT") != null);
    try std.testing.expect(std.mem.indexOf(u8, select_sql, "LIMIT 10") != null);

    const mark_sql = try poller.buildMarkDelivered(42);
    defer allocator.free(mark_sql);
    try std.testing.expect(std.mem.indexOf(u8, mark_sql, "status = 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, mark_sql, "id = 42") != null);
}

test "OutboxPoller process entry success" {
    const allocator = std.testing.allocator;
    const State = struct {
        var published: bool = false;
    };

    const publisher = struct {
        fn pubFn(topic: []const u8, payload: []const u8) anyerror!void {
            _ = topic;
            _ = payload;
            State.published = true;
        }
    }.pubFn;

    State.published = false;
    var poller = OutboxPoller.init(allocator, .{}, &publisher);

    const entry = OutboxEntry{
        .id = 1,
        .topic = "test",
        .payload = "data",
        .status = .pending,
        .retry_count = 0,
        .max_retries = 3,
        .created_at = 0,
        .updated_at = 0,
        .error_message = null,
    };

    poller.processEntry(entry);
    try std.testing.expect(State.published);
}

test "OutboxPoller process entry failure" {
    const allocator = std.testing.allocator;
    const State = struct {
        var failed: bool = false;
        var last_topic: []const u8 = "";
    };

    const publisher = struct {
        fn pubFn(topic: []const u8, payload: []const u8) anyerror!void {
            _ = topic;
            _ = payload;
            return error.NetworkError;
        }
    }.pubFn;

    var poller = OutboxPoller.init(allocator, .{ .max_retries = 5 }, &publisher);
    poller.onError(struct {
        fn handler(entry: OutboxEntry) void {
            State.failed = true;
            State.last_topic = entry.topic;
        }
    }.handler);

    // First few retries should not trigger error handler
    const entry1 = OutboxEntry{
        .id = 2,
        .topic = "test.fail",
        .payload = "data",
        .status = .pending,
        .retry_count = 0,
        .max_retries = 5,
        .created_at = 0,
        .updated_at = 0,
        .error_message = null,
    };
    poller.processEntry(entry1);
    try std.testing.expect(!State.failed); // Not yet at max retries

    // Entry at max retries - 1 should not trigger
    const entry2 = OutboxEntry{
        .id = 3,
        .topic = "test.fail",
        .payload = "data",
        .status = .pending,
        .retry_count = 3,
        .max_retries = 5,
        .created_at = 0,
        .updated_at = 0,
        .error_message = null,
    };
    poller.processEntry(entry2);
    try std.testing.expect(!State.failed); // 4 < 5, still retrying

    // Entry at max_retries - 1 (= 4 retries + 1 new = 5 >= 5) should trigger
    const entry3 = OutboxEntry{
        .id = 4,
        .topic = "test.fail",
        .payload = "data",
        .status = .pending,
        .retry_count = 4,
        .max_retries = 5,
        .created_at = 0,
        .updated_at = 0,
        .error_message = null,
    };
    poller.processEntry(entry3);
    try std.testing.expect(State.failed); // 5 >= 5, moved to DLQ
}

test "OutboxStats buildQuery" {
    const sql = OutboxStats.buildQuery("event_outbox");
    try std.testing.expect(std.mem.indexOf(u8, sql, "GROUP BY status") != null);
}

test "OutboxPublisher ensureTable creates index on sqlite, buildResubmit handles huge secs, externalize escapes JSON, and poller escapes quotes" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    try OutboxPublisher.ensureTable(&client);

    const IdxRow = struct { name: []const u8 };
    var idxs = try client.queryRows(IdxRow, "SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'idx_status_created'", &.{});
    defer idxs.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), idxs.items.len);

    var pub_inst = OutboxPublisher.init(allocator, .{});
    const resub = try pub_inst.buildResubmit(.{ .older_than_seconds = std.math.maxInt(u64) }, 1_000_000);
    defer allocator.free(resub);
    try std.testing.expect(std.mem.indexOf(u8, resub, "AND updated_at <= ") != null);

    var ext = try pub_inst.externalize("a\"b\\c", "{\"k\":1}", null, &.{});
    defer ext.deinit(allocator);
    // Envelope must be valid JSON even with quotes and backslashes in topic.
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, ext.insert.params.payload, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("a\"b\\c", parsed.value.object.get("event").?.string);

    const noop = struct {
        fn f(_: []const u8, _: []const u8) anyerror!void {}
    }.f;
    var poller = OutboxPoller.init(allocator, .{}, &noop);
    const retry_sql = try poller.buildMarkRetry(1, 2, "can't connect; DROP TABLE event_outbox");
    defer allocator.free(retry_sql);
    try std.testing.expect(std.mem.indexOf(u8, retry_sql, "error_message = 'can''t connect; DROP TABLE event_outbox'") != null);

    const fail_sql = try poller.buildMarkFailed(1, "it's broken");
    defer allocator.free(fail_sql);
    try std.testing.expect(std.mem.indexOf(u8, fail_sql, "error_message = 'it''s broken'") != null);
}
