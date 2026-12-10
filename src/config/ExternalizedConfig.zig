const std = @import("std");

/// Externalized configuration manager.
/// Multiple sources are supported: environment variables, config files, or any custom loader.
/// Config hot reload is supported through file watching.
///
/// **Breaking (APP_CONFIG batch):** `addListener` takes `(ctx, cb)`; `watchFile` uses
/// `PathLoaderFn(allocator, io, path)` so loaders need no captured filepath (use
/// `jsonFlatFileLoader`).
pub const ExternalizedConfig = struct {
    const Self = @This();

    /// Property loader for `addSource` (no path — capture or ignore).
    pub const LoaderFn = *const fn (std.mem.Allocator) anyerror!std.StringHashMap([]const u8);

    /// File loader for `watchFile` / hot reload — path and `io` are arguments.
    pub const PathLoaderFn = *const fn (std.mem.Allocator, std.Io, []const u8) anyerror!std.StringHashMap([]const u8);

    /// Change notification: `ctx` is whatever was passed to `addListener` (e.g. `*Server`).
    pub const ChangeFn = *const fn (ctx: ?*anyopaque, key: []const u8, value: []const u8) void;

    pub const Listener = struct {
        ctx: ?*anyopaque = null,
        cb: ChangeFn,
    };

    allocator: std.mem.Allocator,
    io: std.Io,
    sources: std.ArrayList(ConfigSource),
    properties: std.StringHashMap([]const u8),
    listeners: std.ArrayList(Listener),
    file_watchers: std.ArrayList(FileWatcher),
    watch_thread: ?std.Thread = null,
    should_stop: std.atomic.Value(bool),
    watch_interval_ms: u64,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Self {
        return .{
            .allocator = allocator,
            .io = io,
            .sources = std.ArrayList(ConfigSource).empty,
            .properties = std.StringHashMap([]const u8).init(allocator),
            .listeners = std.ArrayList(Listener).empty,
            .file_watchers = std.ArrayList(FileWatcher).empty,
            .watch_thread = null,
            .should_stop = std.atomic.Value(bool).init(false),
            .watch_interval_ms = 1000,
        };
    }

    pub const ConfigSource = struct {
        name: []const u8,
        priority: u8, // Priority, lower number = higher priority
        loader: LoaderFn,
    };

    /// File watcher - watches a config file for changes.
    pub const FileWatcher = struct {
        filepath: []const u8,
        last_modified: i128,
        loader: PathLoaderFn,
    };

    pub const WatchConfig = struct {
        interval_ms: u64 = 1000, // Default: check every 1 second
    };

    pub fn deinit(self: *Self) void {
        // Stop the watch thread
        self.stopWatching();

        // Free all config values
        var prop_iter = self.properties.iterator();
        while (prop_iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.properties.deinit();
        self.sources.deinit(self.allocator);
        self.listeners.deinit(self.allocator);

        // Free the file watchers
        for (self.file_watchers.items) |*watcher| {
            self.allocator.free(watcher.filepath);
        }
        self.file_watchers.deinit(self.allocator);
        self.* = undefined;
    }

    /// Add a config source.
    pub fn addSource(self: *Self, name: []const u8, priority: u8, loader: LoaderFn) !void {
        try self.sources.append(self.allocator, .{
            .name = name,
            .priority = priority,
            .loader = loader,
        });

        // Sort by priority
        std.sort.insertion(ConfigSource, self.sources.items, {}, compareSourcePriority);
    }

    /// Convenience: load from environment variables with a prefix.
    pub fn addEnvSource(self: *Self, prefix: []const u8) !void {
        const S = struct {
            var stored_prefix: []const u8 = undefined;
            fn loader(alloc: std.mem.Allocator) anyerror!std.StringHashMap([]const u8) {
                var map = std.StringHashMap([]const u8).init(alloc);
                var environ = std.process.Environ.empty;
                var env_map = try environ.createMap(alloc);
                defer env_map.deinit();
                var env_iter = env_map.iterator();
                while (env_iter.next()) |entry| {
                    if (std.mem.startsWith(u8, entry.key_ptr.*, stored_prefix)) {
                        const key = try alloc.dupe(u8, entry.key_ptr.*[stored_prefix.len..]);
                        const val = try alloc.dupe(u8, entry.value_ptr.*);
                        try map.put(key, val);
                    }
                }
                return map;
            }
        };
        S.stored_prefix = prefix;
        try self.addSource("env", 100, S.loader);
    }

    fn compareSourcePriority(_: void, a: ConfigSource, b: ConfigSource) bool {
        return a.priority < b.priority;
    }

    /// Load config from all sources, in priority order.
    pub fn load(self: *Self) !void {
        std.log.info("Loading configuration from {d} sources", .{self.sources.items.len});

        for (self.sources.items) |source| {
            std.log.info("Loading from source: {s} (priority: {d})", .{ source.name, source.priority });

            var source_props = try source.loader(self.allocator);
            defer {
                var iter = source_props.iterator();
                while (iter.next()) |entry| {
                    self.allocator.free(entry.key_ptr.*);
                    self.allocator.free(entry.value_ptr.*);
                }
                source_props.deinit();
            }

            var iter = source_props.iterator();
            while (iter.next()) |entry| {
                const key = try self.allocator.dupe(u8, entry.key_ptr.*);
                const value = try self.allocator.dupe(u8, entry.value_ptr.*);

                // Key already exists: free the old value, the later source wins
                if (self.properties.get(key)) |old_value| {
                    self.allocator.free(old_value);
                }

                try self.properties.put(key, value);
            }
        }

        std.log.info("Loaded {d} configuration properties", .{self.properties.count()});
    }

    /// Get a config value.
    pub fn get(self: *Self, key: []const u8) ?[]const u8 {
        return self.properties.get(key);
    }

    /// Get a config value, falling back to a default when the key is missing.
    pub fn getOrDefault(self: *Self, key: []const u8, default_value: []const u8) []const u8 {
        return self.properties.get(key) orelse default_value;
    }

    /// Get an integer config value; null when the key is missing or fails to parse.
    pub fn getInt(self: *Self, key: []const u8) ?i64 {
        const value = self.properties.get(key) orelse return null;
        return std.fmt.parseInt(i64, value, 10) catch |err| {
            std.log.warn("Failed to parse integer config '{s}' with value '{s}': {s}", .{ key, value, @errorName(err) });
            return null;
        };
    }

    /// Get an integer config value; null when missing, parse errors are returned to the caller.
    pub fn getIntOrError(self: *Self, key: []const u8) !?i64 {
        const value = self.properties.get(key) orelse return null;
        return try std.fmt.parseInt(i64, value, 10);
    }

    /// Get a boolean config value: true/1/yes/on and false/0/no/off; other values give null.
    pub fn getBool(self: *Self, key: []const u8) ?bool {
        const value = self.properties.get(key) orelse return null;
        if (std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "yes") or std.mem.eql(u8, value, "on")) {
            return true;
        }
        if (std.mem.eql(u8, value, "false") or std.mem.eql(u8, value, "0") or std.mem.eql(u8, value, "no") or std.mem.eql(u8, value, "off")) {
            return false;
        }
        return null;
    }

    /// Validate the required config keys. Returns the list of missing keys (empty = all present).
    /// The caller owns the returned slice and decides how to report the error.
    pub fn validateRequired(self: *Self, required_keys: []const []const u8, allocator: std.mem.Allocator) ![]const []const u8 {
        var missing = std.ArrayList([]const u8).empty;
        for (required_keys) |key| {
            if (self.properties.get(key) == null) {
                try missing.append(allocator, key);
            }
        }
        return missing.toOwnedSlice(allocator);
    }

    /// Set a config value, then notify the listeners.
    pub fn set(self: *Self, key: []const u8, value: []const u8) !void {
        const key_copy = try self.allocator.dupe(u8, key);
        const value_copy = try self.allocator.dupe(u8, value);

        if (self.properties.fetchRemove(key_copy)) |old_kv| {
            self.allocator.free(old_kv.key);
            self.allocator.free(old_kv.value);
        }

        try self.properties.put(key_copy, value_copy);

        // Notify the listeners
        for (self.listeners.items) |listener| {
            listener.cb(listener.ctx, key, value);
        }
    }

    /// Add a config change listener. Pass `server` (or other state) as `ctx` for hot-apply.
    /// Example: `try ext.addListener(server, http.Server.externalizedConfigListener);`
    pub fn addListener(self: *Self, ctx: ?*anyopaque, cb: ChangeFn) !void {
        try self.listeners.append(self.allocator, .{ .ctx = ctx, .cb = cb });
    }

    /// Add a config file watcher (used for hot reload). Prefer `jsonFlatFileLoader`.
    pub fn watchFile(self: *Self, filepath: []const u8, loader: PathLoaderFn) !void {
        const path_copy = try self.allocator.dupe(u8, filepath);
        errdefer self.allocator.free(path_copy);

        // Get file initial modification time
        const stat = std.Io.Dir.cwd().statFile(self.io, filepath, .{}) catch |err| {
            std.log.warn("Cannot get file status {s}: {}", .{ filepath, err });
            // File may not exist yet; use 0 so a later successful stat triggers a reload
            const watcher = FileWatcher{
                .filepath = path_copy,
                .last_modified = 0,
                .loader = loader,
            };
            try self.file_watchers.append(self.allocator, watcher);
            return;
        };

        const watcher = FileWatcher{
            .filepath = path_copy,
            .last_modified = @as(i128, @intCast(stat.mtime.nanoseconds)),
            .loader = loader,
        };
        try self.file_watchers.append(self.allocator, watcher);

        std.log.info("Start watching config file: {s}", .{filepath});
    }

    /// Start config watching (hot reload).
    pub fn watch(self: *Self, config: WatchConfig) !void {
        if (self.watch_thread != null) {
            std.log.warn("Config watcher already running", .{});
            return;
        }

        self.watch_interval_ms = config.interval_ms;
        self.should_stop.store(false, .release);

        // Create the watch thread
        self.watch_thread = try std.Thread.spawn(.{}, watchThreadFn, .{self});

        std.log.info("Config hot-reload started (interval: {d}ms)", .{config.interval_ms});
    }

    /// Stop config watching.
    pub fn stopWatching(self: *Self) void {
        if (self.watch_thread) |thread| {
            self.should_stop.store(true, .release);
            thread.join();
            self.watch_thread = null;
            std.log.info("Config watcher stopped", .{});
        }
    }

    /// Watch thread entry point.
    fn watchThreadFn(self: *Self) void {
        while (!self.should_stop.load(.acquire)) {
            self.checkFileChanges() catch |err| {
                std.log.err("Error checking file changes: {}", .{err});
            };

            // Sleep in short slices so `stopWatching` can join promptly.
            // (0.17: do not use removed `std.Thread.sleep`; busy-loop without
            // sleep spun a core and never waited for mtime changes.)
            var remaining_ms = self.watch_interval_ms;
            while (remaining_ms > 0 and !self.should_stop.load(.acquire)) {
                const sleep_ms: u64 = @min(remaining_ms, 100);
                std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(@intCast(sleep_ms)), .real) catch break;
                remaining_ms -= sleep_ms;
            }
        }
    }

    /// Check file changes and reload
    fn checkFileChanges(self: *Self) !void {
        for (self.file_watchers.items) |*watcher| {
            const stat = std.Io.Dir.cwd().statFile(self.io, watcher.filepath, .{}) catch |err| {
                // File may not exist or be inaccessible; only FileNotFound is skipped
                if (err == error.FileNotFound) {
                    std.log.warn("Config file not found: {s}", .{watcher.filepath});
                    continue;
                }
                return err;
            };

            if (@as(i128, @intCast(stat.mtime.nanoseconds)) > watcher.last_modified) {
                std.log.info("Config file change detected: {s}", .{watcher.filepath});
                watcher.last_modified = @as(i128, @intCast(stat.mtime.nanoseconds));

                // Reload the config
                try self.reloadFromWatcher(watcher.*);
            }
        }
    }

    /// Reload config from watcher (path passed into PathLoaderFn).
    fn reloadFromWatcher(self: *Self, watcher: FileWatcher) !void {
        var new_props = try watcher.loader(self.allocator, self.io, watcher.filepath);
        defer freeOwnedMap(self.allocator, &new_props);

        // Record which keys changed
        var changed_keys = std.ArrayList([]const u8).empty;
        defer {
            for (changed_keys.items) |key| {
                self.allocator.free(key);
            }
            changed_keys.deinit(self.allocator);
        }

        // Apply the new config
        var iter = new_props.iterator();
        while (iter.next()) |entry| {
            const key = entry.key_ptr.*;
            const new_value = entry.value_ptr.*;

            if (self.properties.get(key)) |old_value| {
                if (!std.mem.eql(u8, old_value, new_value)) {
                    // Value changed
                    const key_copy = try self.allocator.dupe(u8, key);
                    try changed_keys.append(self.allocator, key_copy);

                    // Update the config (existing HashMap key pointer stays owned)
                    self.allocator.free(old_value);
                    const new_value_copy = try self.allocator.dupe(u8, new_value);
                    try self.properties.put(key, new_value_copy);

                    std.log.info("Config updated: {s} = {s}", .{ key, new_value });
                }
            } else {
                // New key
                const key_copy = try self.allocator.dupe(u8, key);
                try changed_keys.append(self.allocator, key_copy);

                const key_copy2 = try self.allocator.dupe(u8, key);
                const value_copy = try self.allocator.dupe(u8, new_value);
                try self.properties.put(key_copy2, value_copy);

                std.log.info("Config added: {s} = {s}", .{ key, new_value });
            }
        }

        // Notify the listeners
        for (changed_keys.items) |key| {
            if (self.properties.get(key)) |value| {
                for (self.listeners.items) |listener| {
                    listener.cb(listener.ctx, key, value);
                }
            }
        }

        std.log.info("Config file reload done, {d} changes", .{changed_keys.items.len});
    }

    /// Check whether watching is currently active.
    pub fn isWatching(self: *Self) bool {
        return self.watch_thread != null;
    }

    /// Number of registered file watchers.
    pub fn getWatcherCount(self: *Self) usize {
        return self.file_watchers.items.len;
    }

    /// Refresh the config (reload every source from scratch).
    pub fn refresh(self: *Self) !void {
        std.log.info("Manual config refresh...", .{});

        // Clear the existing config
        var iter = self.properties.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.properties.clearRetainingCapacity();

        // Reload
        try self.load();
        std.log.info("Config refresh done", .{});
    }

    /// Print all config properties.
    pub fn printAll(self: *Self) void {
        std.log.info("=== Configuration Properties ===", .{});
        var iter = self.properties.iterator();
        while (iter.next()) |entry| {
            std.log.info("  {s} = {s}", .{ entry.key_ptr.*, entry.value_ptr.* });
        }
    }
};

/// Environment variable config source; reads the `ZMODU_` prefixed variables.
///
/// The `ZIGMODU_` prefix from before the rename is **not** read any more: the
/// project renamed early, with few external consumers, so the break is a
/// one-time rename rather than a permanently doubled surface.
pub fn envVarLoader(allocator: std.mem.Allocator) !std.StringHashMap([]const u8) {
    var props = std.StringHashMap([]const u8).init(allocator);

    const prefix = "ZMODU_";

    var env_map = std.process.getEnvMap(allocator) catch return props;
    defer env_map.deinit();

    var iter = env_map.iterator();
    while (iter.next()) |entry| {
        const key = entry.key_ptr.*;
        if (!std.mem.startsWith(u8, key, prefix)) continue;
        const prop_key = try allocator.dupe(u8, key[prefix.len..]);
        const value = try allocator.dupe(u8, entry.value_ptr.*);
        try props.put(prop_key, value);
    }

    return props;
}

/// Free a map produced by `loadJsonFileFlat` / `jsonFlatFileLoader` (owns keys+values).
pub fn freeFlatStringMap(allocator: std.mem.Allocator, map: *std.StringHashMap([]const u8)) void {
    var iter = map.iterator();
    while (iter.next()) |entry| {
        allocator.free(entry.key_ptr.*);
        allocator.free(entry.value_ptr.*);
    }
    map.deinit();
}

const freeOwnedMap = freeFlatStringMap;

fn putFlat(allocator: std.mem.Allocator, out: *std.StringHashMap([]const u8), key: []const u8, value: []const u8) !void {
    const k = try allocator.dupe(u8, key);
    errdefer allocator.free(k);
    const v = try allocator.dupe(u8, value);
    errdefer allocator.free(v);
    if (out.fetchRemove(k)) |old| {
        allocator.free(old.key);
        allocator.free(old.value);
    }
    try out.put(k, v);
}

/// Flatten `std.json.Value` into dotted string keys (objects nested; arrays as `.0`, `.1`, …).
/// Caller owns every key/value in `out`.
pub fn flattenJsonValue(allocator: std.mem.Allocator, prefix: []const u8, value: std.json.Value, out: *std.StringHashMap([]const u8)) !void {
    switch (value) {
        .null => try putFlat(allocator, out, prefix, "null"),
        .bool => |b| try putFlat(allocator, out, prefix, if (b) "true" else "false"),
        .integer => |i| {
            var buf: [32]u8 = undefined;
            const s = try std.fmt.bufPrint(&buf, "{d}", .{i});
            try putFlat(allocator, out, prefix, s);
        },
        .float => |f| {
            var buf: [64]u8 = undefined;
            const s = try std.fmt.bufPrint(&buf, "{d}", .{f});
            try putFlat(allocator, out, prefix, s);
        },
        .number_string => |s| try putFlat(allocator, out, prefix, s),
        .string => |s| try putFlat(allocator, out, prefix, s),
        .array => |arr| {
            for (arr.items, 0..) |item, i| {
                const child = if (prefix.len == 0)
                    try allocator.print("{d}", .{i})
                else
                    try allocator.print("{s}.{d}", .{ prefix, i });
                defer allocator.free(child);
                try flattenJsonValue(allocator, child, item, out);
            }
        },
        .object => |obj| {
            var it = obj.iterator();
            while (it.next()) |entry| {
                const child = if (prefix.len == 0)
                    try allocator.dupe(u8, entry.key_ptr.*)
                else
                    try allocator.print("{s}.{s}", .{ prefix, entry.key_ptr.* });
                defer allocator.free(child);
                try flattenJsonValue(allocator, child, entry.value_ptr.*, out);
            }
        },
    }
}

/// Read a JSON file and flatten to string map. Missing file → empty map (no error).
/// Invalid JSON → error. Max size 1 MiB.
pub fn loadJsonFileFlat(allocator: std.mem.Allocator, io: std.Io, filepath: []const u8) !std.StringHashMap([]const u8) {
    var props = std.StringHashMap([]const u8).init(allocator);
    errdefer freeOwnedMap(allocator, &props);

    const content = std.Io.Dir.cwd().readFileAlloc(io, filepath, allocator, .limited(1024 * 1024)) catch |err| {
        if (err == error.FileNotFound) return props;
        return err;
    };
    defer allocator.free(content);

    if (std.mem.trim(u8, content, " \t\r\n").len == 0) return props;

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, content, .{});
    defer parsed.deinit();
    try flattenJsonValue(allocator, "", parsed.value, &props);
    return props;
}

/// `PathLoaderFn` for `watchFile` — real JSON flatten (replaces the old stub `jsonFileLoader`).
pub fn jsonFlatFileLoader(allocator: std.mem.Allocator, io: std.Io, filepath: []const u8) anyerror!std.StringHashMap([]const u8) {
    return loadJsonFileFlat(allocator, io, filepath);
}

test "ExternalizedConfig basic operations" {
    const allocator = std.testing.allocator;
    var config = ExternalizedConfig.init(allocator, std.testing.io);
    defer config.deinit();

    const testLoader = struct {
        fn load(a: std.mem.Allocator) !std.StringHashMap([]const u8) {
            var props = std.StringHashMap([]const u8).init(a);
            const k = try a.dupe(u8, "app.name");
            const v = try a.dupe(u8, "test-app");
            try props.put(k, v);
            return props;
        }
    }.load;

    try config.addSource("test", 1, testLoader);
    try config.load();

    try std.testing.expectEqualStrings("test-app", config.get("app.name").?);
    try std.testing.expectEqualStrings("default", config.getOrDefault("missing", "default"));

    try config.set("app.port", "8080");
    try std.testing.expectEqual(@as(i64, 8080), config.getInt("app.port").?);
    try config.set("feature.enabled", "true");
    try std.testing.expectEqual(true, config.getBool("feature.enabled").?);
}

test "ExternalizedConfig listener notification" {
    const allocator = std.testing.allocator;
    var config = ExternalizedConfig.init(allocator, std.testing.io);
    defer config.deinit();

    const testLoader = struct {
        fn load(a: std.mem.Allocator) !std.StringHashMap([]const u8) {
            var props = std.StringHashMap([]const u8).init(a);
            const k = try a.dupe(u8, "key1");
            const v = try a.dupe(u8, "val1");
            try props.put(k, v);
            return props;
        }
    }.load;

    try config.addSource("test", 1, testLoader);
    try config.load();

    var notified = false;
    const listener = struct {
        var flag: *bool = undefined;
        fn cb(ctx: ?*anyopaque, key: []const u8, value: []const u8) void {
            _ = ctx;
            if (std.mem.eql(u8, key, "key1") and std.mem.eql(u8, value, "new_val")) {
                flag.* = true;
            }
        }
    };
    listener.flag = &notified;

    try config.addListener(null, listener.cb);
    try config.set("key1", "new_val");
    try std.testing.expect(notified);
}

test "ExternalizedConfig refresh" {
    const allocator = std.testing.allocator;
    var config = ExternalizedConfig.init(allocator, std.testing.io);
    defer config.deinit();

    const testLoader = struct {
        fn load(a: std.mem.Allocator) !std.StringHashMap([]const u8) {
            var props = std.StringHashMap([]const u8).init(a);
            const k = try a.dupe(u8, "refresh_key");
            const v = try a.dupe(u8, "refreshed");
            try props.put(k, v);
            return props;
        }
    }.load;

    try config.addSource("test", 1, testLoader);
    try config.load();
    try config.refresh();

    try std.testing.expectEqualStrings("refreshed", config.get("refresh_key").?);
}

test "ExternalizedConfig file watcher lifecycle" {
    const allocator = std.testing.allocator;
    var config = ExternalizedConfig.init(allocator, std.testing.io);
    defer config.deinit();

    // Create a temp file
    var tmp = try std.Io.Dir.cwd().createFile(std.testing.io, "zmodu_test_config.tmp", .{});
    defer {
        tmp.close(std.testing.io);
        std.Io.Dir.cwd().deleteFile(std.testing.io, "zmodu_test_config.tmp") catch {};
    }
    try tmp.writeStreamingAll(std.testing.io, "{}");

    const dummyLoader = struct {
        fn load(a: std.mem.Allocator, _: std.Io, _: []const u8) !std.StringHashMap([]const u8) {
            return std.StringHashMap([]const u8).init(a);
        }
    }.load;

    try config.watchFile("zmodu_test_config.tmp", dummyLoader);
    try std.testing.expectEqual(@as(usize, 1), config.getWatcherCount());

    try config.watch(.{ .interval_ms = 100 });
    try std.testing.expect(config.isWatching());

    config.stopWatching();
    try std.testing.expect(!config.isWatching());
}

test "jsonFlatFileLoader flattens nested objects" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const path = "zmodu_test_config_flat.json";
    var tmp = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer {
        tmp.close(io);
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
    }
    try tmp.writeStreamingAll(io,
        \\{"http":{"max_connections":128,"header_timeout_ms":5000},"feature":{"enabled":true},"tags":["a","b"]}
    );

    var props = try loadJsonFileFlat(allocator, io, path);
    defer freeOwnedMap(allocator, &props);

    try std.testing.expectEqualStrings("128", props.get("http.max_connections").?);
    try std.testing.expectEqualStrings("5000", props.get("http.header_timeout_ms").?);
    try std.testing.expectEqualStrings("true", props.get("feature.enabled").?);
    try std.testing.expectEqualStrings("a", props.get("tags.0").?);
    try std.testing.expectEqualStrings("b", props.get("tags.1").?);
}

test "jsonFlatFileLoader missing file yields empty map" {
    const allocator = std.testing.allocator;
    var props = try loadJsonFileFlat(allocator, std.testing.io, "zmodu_definitely_missing_config_9f3a.json");
    defer freeOwnedMap(allocator, &props);
    try std.testing.expectEqual(@as(usize, 0), props.count());
}

test "jsonFlatFileLoader rejects invalid JSON" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const path = "zmodu_test_config_bad.json";
    var tmp = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer {
        tmp.close(io);
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
    }
    try tmp.writeStreamingAll(io, "{not-json");

    try std.testing.expectError(error.SyntaxError, loadJsonFileFlat(allocator, io, path));
}
