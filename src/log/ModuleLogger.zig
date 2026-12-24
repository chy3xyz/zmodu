const std = @import("std");

/// Module-specific logger with context
pub const ModuleLogger = struct {
    const Self = @This();

    module_name: []const u8,

    pub fn init(module_name: []const u8) Self {
        return .{
            .module_name = module_name,
        };
    }

    pub fn debug(self: *const Self, comptime fmt: []const u8, args: anytype) void {
        std.log.debug("[{s}] " ++ fmt, .{self.module_name} ++ args);
    }

    pub fn info(self: *const Self, comptime fmt: []const u8, args: anytype) void {
        std.log.info("[{s}] " ++ fmt, .{self.module_name} ++ args);
    }

    pub fn warn(self: *const Self, comptime fmt: []const u8, args: anytype) void {
        std.log.warn("[{s}] " ++ fmt, .{self.module_name} ++ args);
    }

    pub fn err(self: *const Self, comptime fmt: []const u8, args: anytype) void {
        std.log.err("[{s}] " ++ fmt, .{self.module_name} ++ args);
    }

    /// The framework log scope: `scope("module")` returns a namespace whose
    /// lines are prefixed with `[module]`, and `withField` binds borrowed
    /// fields onto every line it emits — the trace-id hook (see `ScopeImpl`).
    pub const LogScope = ScopeImpl;
};

/// The log scope, reachable as `ModuleLogger.LogScope` — the path
/// `zmodu.observability.LogScope` re-exports for consumers.
const ScopeImpl = struct {
    pub const default_level = std.log.Level.info;

    /// One field bound to a scope. Both halves are **borrowed**: nothing is
    /// copied, and no ownership moves to the scope.
    pub const Field = struct {
        key: []const u8,
        value: []const u8,
    };

    /// How many fields one `withField` chain can bind. Bindings past this are
    /// dropped (see `Bound.withField`) rather than failing the caller: a
    /// logger must never be the reason a request fails.
    pub const max_fields = 8;

    /// Stack buffer size `Bound.fieldSuffix` renders its `" key=value …"` into.
    /// A suffix that does not fit is cut at the last whole field.
    pub const suffix_capacity = 256;

    /// Emits one line through the framework's `zmodu` log scope. `level` is
    /// comptime so `std.log`'s compile-time filtering still applies.
    fn emitAt(comptime level: std.log.Level, comptime fmt: []const u8, args: anytype) void {
        const scoped_log = std.log.scoped(.zmodu);
        switch (level) {
            .debug => scoped_log.debug(fmt, args),
            .info => scoped_log.info(fmt, args),
            .warn => scoped_log.warn(fmt, args),
            .err => scoped_log.err(fmt, args),
        }
    }

    pub fn scope(comptime module: []const u8) type {
        return struct {
            const module_prefix = "[" ++ module ++ "] ";

            pub const default_level = std.log.Level.info;

            /// Textual prefix of every line this scope emits — the anchor a
            /// consumer greps or splits on.
            pub const prefix = module_prefix;

            /// A `scope(...)` with fields bound to it, so the fields land on
            /// *every* line the scope emits — that is what makes a log line
            /// findable from a trace and vice versa:
            ///
            /// ```zig
            /// const log = zmodu.observability.LogScope.scope("payments")
            ///     .withField("trace_id", ctx.traceId() orelse "");
            /// log.info("charged {d}", .{amount});
            /// ```
            ///
            /// `withField` borrows both halves; the caller guarantees `value`
            /// (and `key`) stay valid for as long as the bound scope is used.
            pub const Bound = struct {
                /// All-empty default, so an unbound scope carries no
                /// `undefined` bytes even though it never reads them.
                const empty_fields: [max_fields]Field = blk: {
                    var out: [max_fields]Field = undefined;
                    for (&out) |*field| field.* = .{ .key = "", .value = "" };
                    break :blk out;
                };

                fields: [max_fields]Field = empty_fields,
                field_count: usize = 0,

                fn sanitizeCopy(dst: []u8, src: []const u8) void {
                    for (src, 0..) |b, i| {
                        dst[i] = if (b < 0x20 or b == 0x7f) '_' else b;
                    }
                }

                /// Binds `key` to `value` — or **overwrites** the value when
                /// `key` is already bound, keeping the field's original
                /// position. Silent per-key override, not an error, so a
                /// handler can rebind a scope it was handed.
                pub fn withField(self: Bound, key: []const u8, value: []const u8) Bound {
                    var out = self;
                    out.field_count = @min(out.field_count, max_fields);
                    for (out.fields[0..out.field_count]) |*field| {
                        if (std.mem.eql(u8, field.key, key)) {
                            field.value = value;
                            return out;
                        }
                    }
                    if (out.field_count < max_fields) {
                        out.fields[out.field_count] = .{ .key = key, .value = value };
                        out.field_count += 1;
                    }
                    return out;
                }

                /// The `" key=value"` suffix this scope appends to the message.
                /// Empty when nothing is bound — which is why an unbound scope
                /// emits exactly the pre-binding line. ASCII control bytes
                /// (`< 0x20` or `0x7f`) are replaced with `'_'` to prevent
                /// CRLF / ANSI log injection; printable values are otherwise
                /// written verbatim.
                pub fn fieldSuffix(self: Bound, buf: []u8) []const u8 {
                    var used: usize = 0;
                    const count = @min(self.field_count, max_fields);
                    for (self.fields[0..count]) |field| {
                        const avail = buf.len - used;
                        if (avail < 2 or field.key.len > avail - 2 or field.value.len > avail - 2 - field.key.len) {
                            return buf[0..used];
                        }
                        buf[used] = ' ';
                        used += 1;
                        sanitizeCopy(buf[used..][0..field.key.len], field.key);
                        used += field.key.len;
                        buf[used] = '=';
                        used += 1;
                        sanitizeCopy(buf[used..][0..field.value.len], field.value);
                        used += field.value.len;
                    }
                    return buf[0..used];
                }

                pub fn debug(self: Bound, comptime fmt: []const u8, args: anytype) void {
                    self.emit(.debug, fmt, args);
                }

                pub fn info(self: Bound, comptime fmt: []const u8, args: anytype) void {
                    self.emit(.info, fmt, args);
                }

                pub fn warn(self: Bound, comptime fmt: []const u8, args: anytype) void {
                    self.emit(.warn, fmt, args);
                }

                pub fn err(self: Bound, comptime fmt: []const u8, args: anytype) void {
                    self.emit(.err, fmt, args);
                }

                fn emit(self: Bound, comptime level: std.log.Level, comptime fmt: []const u8, args: anytype) void {
                    if (self.field_count == 0) {
                        // No binding: emit the format string this scope emitted
                        // before fields existed, with the caller's args untouched.
                        emitAt(level, module_prefix ++ fmt, args);
                        return;
                    }
                    var buf: [suffix_capacity]u8 = undefined;
                    const suffix = self.fieldSuffix(&buf);
                    emitAt(level, module_prefix ++ fmt ++ "{s}", args ++ .{suffix});
                }
            };

            /// Bind a field to this scope (see `Bound.withField`).
            pub fn withField(key: []const u8, value: []const u8) Bound {
                const empty: Bound = .{};
                return empty.withField(key, value);
            }

            pub fn debug(comptime fmt: []const u8, args: anytype) void {
                std.log.scoped(.zmodu).debug(module_prefix ++ fmt, args);
            }

            pub fn info(comptime fmt: []const u8, args: anytype) void {
                std.log.scoped(.zmodu).info(module_prefix ++ fmt, args);
            }

            pub fn warn(comptime fmt: []const u8, args: anytype) void {
                std.log.scoped(.zmodu).warn(module_prefix ++ fmt, args);
            }

            pub fn err(comptime fmt: []const u8, args: anytype) void {
                std.log.scoped(.zmodu).err(module_prefix ++ fmt, args);
            }
        };
    }
};

test "ModuleLogger and LogScope construct and log" {
    const logger = ModuleLogger.init("order");
    try std.testing.expectEqualStrings("order", logger.module_name);
    logger.debug("debug {d}", .{1});
    logger.info("info {s}", .{"x"});
    logger.warn("warn {d}", .{2});

    const Scope = ModuleLogger.LogScope.scope("payments");
    Scope.info("scoped {d}", .{3});
    Scope.debug("scoped debug", .{});
}

test "LogScope.withField renders bound fields into the line" {
    const Scope = ModuleLogger.LogScope.scope("payments");
    var buf: [ModuleLogger.LogScope.suffix_capacity]u8 = undefined;

    // One field, then two, in binding order.
    const trace = Scope.withField("trace_id", "4bf92f3577b34da6a3ce929d0e0e4736");
    try std.testing.expectEqualStrings(
        " trace_id=4bf92f3577b34da6a3ce929d0e0e4736",
        trace.fieldSuffix(&buf),
    );
    const both = trace.withField("user_id", "42");
    try std.testing.expectEqualStrings(
        " trace_id=4bf92f3577b34da6a3ce929d0e0e4736 user_id=42",
        both.fieldSuffix(&buf),
    );

    // Rebinding a key overwrites its value, keeping the field's position.
    const rebound = both.withField("trace_id", "0000");
    try std.testing.expectEqualStrings(" trace_id=0000 user_id=42", rebound.fieldSuffix(&buf));

    // Past `max_fields` extra bindings are dropped, not fatal.
    var overflow: Scope.Bound = .{};
    for ([_][]const u8{ "k0", "k1", "k2", "k3", "k4", "k5", "k6", "k7", "k8", "k9" }) |key| {
        overflow = overflow.withField(key, "v");
    }
    try std.testing.expectEqual(ModuleLogger.LogScope.max_fields, overflow.field_count);

    // And a bound scope really emits its line.
    both.info("charged {d}", .{7});
}

test "LogScope without fields emits the historical line" {
    // The compat promise: an unbound scope hands `std.log` the same format
    // string it always did (`prefix ++ fmt`) and the caller's args untouched —
    // no `{}`, no appended key. `Bound` with no binding is that scope.
    const Scope = ModuleLogger.LogScope.scope("orders");
    var buf: [ModuleLogger.LogScope.suffix_capacity]u8 = undefined;
    const unbound: Scope.Bound = .{};

    try std.testing.expectEqualStrings("[orders] ", Scope.prefix);
    try std.testing.expectEqual(0, unbound.field_count);
    const empty = unbound.fieldSuffix(&buf);
    try std.testing.expectEqualStrings("", empty);
    try std.testing.expect(std.mem.indexOf(u8, empty, "trace_id") == null);

    unbound.info("unscoped line", .{});
    Scope.info("bare scope line", .{});
}

test "LogScope.fieldSuffix sanitizes control characters and truncates at whole fields" {
    const Scope = ModuleLogger.LogScope.scope("auth");
    var buf: [ModuleLogger.LogScope.suffix_capacity]u8 = undefined;

    const injected = Scope.withField("trace\nid", "abc\r\n[auth] forged=1\x1b[31m\x00\x7f");
    const rendered = injected.fieldSuffix(&buf);
    try std.testing.expectEqualStrings(
        " trace_id=abc__[auth] forged=1_[31m__",
        rendered,
    );
    try std.testing.expect(std.mem.indexOfAny(u8, rendered, "\r\n\x1b\x00\x7f") == null);

    var tiny: [12]u8 = undefined;
    const two = Scope.withField("a", "1").withField("long_key", "long_value");
    try std.testing.expectEqualStrings(" a=1", two.fieldSuffix(&tiny));

    const bad: Scope.Bound = .{ .field_count = ModuleLogger.LogScope.max_fields + 10 };
    _ = bad.fieldSuffix(&buf);
}
