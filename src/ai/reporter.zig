//! Business reporting: run configured SQL queries and render a Markdown
//! report. Pair with `zmodu.ai.trigger` for scheduled delivery (cron → run →
//! outbox writeback) or call `generate` directly from an API route.

const std = @import("std");
const SqlxBackend = @import("../data.zig").SqlxBackend;
const sqlx = @import("../data.zig").sqlx;

pub const ReportQuery = struct {
    name: []const u8,
    sql: []const u8,
    args: []const sqlx.Value = &.{},
};

pub const BusinessReporter = struct {
    allocator: std.mem.Allocator,
    backend: *SqlxBackend,
    title: []const u8,
    queries: []const ReportQuery,
    max_rows: usize = 20,

    pub fn init(
        allocator: std.mem.Allocator,
        backend: *SqlxBackend,
        title: []const u8,
        queries: []const ReportQuery,
    ) BusinessReporter {
        return .{ .allocator = allocator, .backend = backend, .title = title, .queries = queries };
    }

    /// Run every query and render a Markdown report (caller owns the string).
    pub fn generate(self: *BusinessReporter, allocator: std.mem.Allocator) ![]const u8 {
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(allocator);

        try buf.appendSlice(allocator, "# ");
        try appendMdLine(&buf, allocator, self.title);
        try buf.appendSlice(allocator, "\n\n");

        for (self.queries) |q| {
            try buf.appendSlice(allocator, "## ");
            try appendMdLine(&buf, allocator, q.name);
            try buf.appendSlice(allocator, "\n");

            var cursor = try self.backend.client.queryCursorEx(q.sql, q.args, .{});
            defer cursor.deinit();

            var first = true;
            var rows: usize = 0;
            while (rows < self.max_rows) {
                const row = (try cursor.next()) orelse break;
                rows += 1;
                if (first) {
                    try buf.appendSlice(allocator, "|");
                    for (row.columns) |c| {
                        try buf.appendSlice(allocator, " ");
                        try appendMdCell(&buf, allocator, c);
                        try buf.appendSlice(allocator, " |");
                    }
                    try buf.appendSlice(allocator, "\n|");
                    for (row.columns) |_| try buf.appendSlice(allocator, "---|");
                    try buf.appendSlice(allocator, "\n");
                    first = false;
                }
                try buf.appendSlice(allocator, "|");
                for (row.values) |v| {
                    try buf.appendSlice(allocator, " ");
                    switch (v orelse .null) {
                        .null => try buf.appendSlice(allocator, "null"),
                        .bool => |b| try buf.appendSlice(allocator, if (b) "true" else "false"),
                        .int => |i| try buf.print(allocator, "{d}", .{i}),
                        .float => |f| try buf.print(allocator, "{d}", .{f}),
                        .string => |s| try appendMdCell(&buf, allocator, s),
                    }
                    try buf.appendSlice(allocator, " |");
                }
                try buf.appendSlice(allocator, "\n");
            }
            if (first) try buf.appendSlice(allocator, "_no rows_\n");
            try buf.appendSlice(allocator, "\n");
        }

        return buf.toOwnedSlice(allocator);
    }
};

fn appendMdLine(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8) !void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '\r' => {
                if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
                try buf.append(allocator, ' ');
            },
            '\n' => try buf.append(allocator, ' '),
            else => |ch| try buf.append(allocator, ch),
        }
    }
}

fn appendMdCell(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8) !void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '|' => try buf.appendSlice(allocator, "\\|"),
            '\r' => {
                if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
                try buf.append(allocator, ' ');
            },
            '\n' => try buf.append(allocator, ' '),
            else => |ch| try buf.append(allocator, ch),
        }
    }
}

test "BusinessReporter renders queries as Markdown" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE orders (id INTEGER PRIMARY KEY, amount INTEGER, status TEXT)", &.{});
    _ = try client.exec("INSERT INTO orders (amount, status) VALUES (100, 'paid'), (50, 'failed')", &.{});

    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    const queries = [_]ReportQuery{
        .{ .name = "order summary", .sql = "SELECT amount, status FROM orders ORDER BY amount DESC" },
    };
    var reporter = BusinessReporter.init(allocator, &backend, "Daily Orders", &queries);
    const report = try reporter.generate(allocator);
    defer allocator.free(report);

    try std.testing.expect(std.mem.indexOf(u8, report, "# Daily Orders") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "## order summary") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "100") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "failed") != null);
}

test "BusinessReporter escapes Markdown table cells and headings" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE orders (id INTEGER PRIMARY KEY, amount INTEGER, status TEXT)", &.{});
    _ = try client.exec(
        "INSERT INTO orders (amount, status) VALUES (100, ?)",
        &.{.{ .string = "paid | fake\\|col\r\n## Injected" }},
    );

    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    const queries = [_]ReportQuery{
        .{ .name = "summary\r\n## Evil", .sql = "SELECT amount, status AS \"col|name\" FROM orders" },
    };
    var reporter = BusinessReporter.init(allocator, &backend, "Daily\n# Injected", &queries);
    const report = try reporter.generate(allocator);
    defer allocator.free(report);

    try std.testing.expect(std.mem.indexOf(u8, report, "# Daily # Injected\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "## summary ## Evil\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "| amount | col\\|name |\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "| 100 | paid \\| fake\\\\\\|col ## Injected |\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "\n# Injected") == null);
    try std.testing.expect(std.mem.indexOf(u8, report, "\n## Evil") == null);
    try std.testing.expect(std.mem.indexOf(u8, report, "\n## Injected") == null);
}

test "BusinessReporter respects max_rows including zero" {
    const allocator = std.testing.allocator;
    var client = sqlx.Client.init(allocator, std.testing.io, .{ .driver = .sqlite, .sqlite_path = ":memory:" });
    defer client.deinit();
    try client.connect();
    _ = try client.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, label TEXT)", &.{});
    _ = try client.exec("INSERT INTO items (label) VALUES ('first'), ('second'), ('third')", &.{});

    var backend = SqlxBackend{ .allocator = allocator, .client = &client };
    const queries = [_]ReportQuery{
        .{ .name = "items", .sql = "SELECT label FROM items ORDER BY id" },
    };

    var rep_two = BusinessReporter.init(allocator, &backend, "Two", &queries);
    rep_two.max_rows = 2;
    const out_two = try rep_two.generate(allocator);
    defer allocator.free(out_two);
    try std.testing.expect(std.mem.indexOf(u8, out_two, "first") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_two, "second") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_two, "third") == null);

    var rep_zero = BusinessReporter.init(allocator, &backend, "Zero", &queries);
    rep_zero.max_rows = 0;
    const out_zero = try rep_zero.generate(allocator);
    defer allocator.free(out_zero);
    try std.testing.expect(std.mem.indexOf(u8, out_zero, "_no rows_") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_zero, "first") == null);
}
