//! Client-side load balancing for zmodu distributed services.
//!
//! Supports:
//! - Round-robin (atomic counter)
//! - Random (multi-source seeded PRNG)
//! - Least-connections (connection-count tracking)
//!
//! Positioning: user-facing cluster building block; no in-tree consumer. Its data
//! source is `PeerDiscovery` ("service name → peers"), which is a *different fact*
//! from the read side's "member id → address + health", so `ClusterBootstrap`
//! deliberately does not drive it — request paths route with `ClusterView.pick` /
//! `pickRanked` (`docs/reference/DISTRIBUTED.md`). An app that wants canary or
//! least-connections policy assembles `PeerDiscovery` + `LoadBalancer` itself.
//! - Canary routing (weighted traffic splitting)
//!
//! Usage:
//!   var disco = PeerDiscovery.init(allocator, .{});
//!   defer disco.deinit();
//!   try disco.registerPeer("svc1", "10.0.0.1", 8080);
//!   try disco.registerService("api", .{ .id = "svc1", .host = "10.0.0.1", .port = 8080 });
//!   var lb = LoadBalancer.init(allocator, .round_robin, &disco);
//!   defer lb.deinit();
//!   const peer = lb.next("api");

const std = @import("std");
const PeerDiscovery = @import("PeerDiscovery.zig").PeerDiscovery;
const Peer = @import("PeerDiscovery.zig").Peer;
const Time = @import("../Time.zig");

pub const Strategy = enum { round_robin, random, least_connections };

pub const LoadBalancer = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    strategy: Strategy,
    discovery: *PeerDiscovery,
    /// Round-robin atomic counter
    counter: u64,
    /// PRNG for random strategy (stored by value — never a dangling stack ptr)
    prng: std.Random.DefaultPrng,
    /// Connection counts per peer (keyed by "host:port") for least_connections
    connections: std.StringHashMap(u64),
    /// Percentage (0.0–1.0) of traffic routed to canary peers
    canary_weight: f64,
    /// Peers marked as canary
    canary_peers: std.ArrayList(Peer),

    /// Initialize a LoadBalancer with the given strategy and discovery instance.
    pub fn init(allocator: std.mem.Allocator, strategy: Strategy, discovery: *PeerDiscovery) Self {
        // Multi-source entropy seed
        var seed: u64 = @bitCast(Time.monotonicNowMilliseconds());
        seed ^= @intFromPtr(discovery);
        seed ^= @intFromPtr(&seed);
        seed ^= @intFromPtr(allocator.ptr);

        return .{
            .allocator = allocator,
            .strategy = strategy,
            .discovery = discovery,
            .counter = std.math.maxInt(u64),
            .prng = std.Random.DefaultPrng.init(seed),
            .connections = std.StringHashMap(u64).init(allocator),
            .canary_weight = 0.0,
            .canary_peers = std.ArrayList(Peer).empty,
        };
    }

    /// Free all internal resources.
    pub fn deinit(self: *Self) void {
        var conn_it = self.connections.iterator();
        while (conn_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.connections.deinit();

        for (self.canary_peers.items) |p| {
            self.allocator.free(p.id);
            self.allocator.free(p.host);
        }
        self.canary_peers.deinit(self.allocator);

        self.* = undefined;
    }

    /// Pick next peer for the given service using the configured strategy.
    /// Returns null if no peers are available.
    pub fn next(self: *Self, service_name: []const u8) ?Peer {
        const peers = self.discovery.discoverService(service_name);
        if (peers == null or peers.?.len == 0) return null;
        const peer_list = peers.?;

        // Canary routing: if canary_weight > 0 and we have canary peers,
        // route a fraction of traffic to canary.
        if (self.canary_weight > 0.0 and self.canary_peers.items.len > 0) {
            const roll = self.prng.random().float(f64);
            if (roll < self.canary_weight) {
                const canary_idx = @min(@as(usize, @intFromFloat(@floor(roll / self.canary_weight * @as(f64, @floatFromInt(self.canary_peers.items.len))))), self.canary_peers.items.len - 1);
                return Peer{
                    .id = self.canary_peers.items[canary_idx].id,
                    .host = self.canary_peers.items[canary_idx].host,
                    .port = self.canary_peers.items[canary_idx].port,
                };
            }
        }

        return switch (self.strategy) {
            .round_robin => {
                self.counter +%= 1;
                const idx = self.counter % peer_list.len;
                return peer_list[idx];
            },
            .random => {
                const idx = self.prng.random().uintLessThan(usize, peer_list.len);
                return peer_list[idx];
            },
            .least_connections => blk: {
                if (peer_list.len == 1) break :blk peer_list[0];

                var best_idx: usize = 0;
                var best_count: u64 = std.math.maxInt(u64);

                for (peer_list, 0..) |peer, i| {
                    // A peer whose count cannot be read is passed over rather than
                    // assumed idle (see `getConnectionCount`); with every peer
                    // unreadable this keeps the previous answer, `peer_list[0]`.
                    const count = self.getConnectionCount(peer) orelse continue;
                    if (count < best_count) {
                        best_count = count;
                        best_idx = i;
                    }
                }
                break :blk peer_list[best_idx];
            },
        };
    }

    /// Record a connection result. For least_connections strategy, success=true
    /// increments the connection count, success=false decrements it.
    /// peer_key should be in "host:port" format (e.g., "10.0.0.1:8080").
    ///
    /// The map owns its keys (`deinit` frees every one of them), so the caller's
    /// slice is copied *before* it goes in: a failure of that copy — or of the
    /// map's own growth — is reported instead of leaving the map holding the
    /// caller's memory. A failed call records nothing, so the count can never
    /// disagree with what the map holds.
    pub fn recordResult(self: *Self, peer_key: []const u8, success: bool) !void {
        if (self.strategy != .least_connections) return;

        if (success) {
            const owned = try self.allocator.dupe(u8, peer_key);
            const gop = self.connections.getOrPut(owned) catch |err| {
                self.allocator.free(owned);
                return err;
            };
            if (gop.found_existing) {
                self.allocator.free(owned);
            } else {
                gop.value_ptr.* = 0;
            }
            gop.value_ptr.* +%= 1;
        } else {
            if (self.connections.getPtr(peer_key)) |count| {
                count.* -|= 1; // saturating subtraction
            }
        }
    }

    /// Set canary routing weight. weight should be in range [0.0, 1.0].
    pub fn setCanaryWeight(self: *Self, weight: f64) void {
        if (std.math.isNan(weight)) {
            self.canary_weight = 0.0;
            return;
        }
        self.canary_weight = @max(0.0, @min(1.0, weight));
    }

    /// Add a peer to the canary set. The host string is duped for the peer's
    /// `id` too — a canary is picked by address, so it carries no id of its own
    /// (the same "no id declared → the host doubles as the id" rule
    /// `PeerDiscovery` applies to a static peer without an `@id`).
    pub fn addCanaryPeer(self: *Self, host: []const u8, port: u16) !void {
        const id_dup = try self.allocator.dupe(u8, host);
        errdefer self.allocator.free(id_dup);
        const host_dup = try self.allocator.dupe(u8, host);
        errdefer self.allocator.free(host_dup);
        try self.canary_peers.append(self.allocator, .{ .id = id_dup, .host = host_dup, .port = port });
    }

    /// Internal: get current connection count for a peer, or `null` when the peer
    /// cannot be keyed at all. `null` is deliberately not `0`: `.least_connections`
    /// prefers the smallest count, so collapsing "unreadable" into "idle" sends
    /// traffic *to* the peer whose count is unknown.
    fn getConnectionCount(self: *const Self, peer: Peer) ?u64 {
        // Build key inline; the common case allocates nothing. The fallback below
        // is the key builder `recordResult` writes with, so both sides agree on
        // the string — it is only reached for a host nothing can hold on the
        // stack (longer than any legal name + ":65535").
        var buf: [128]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "{s}:{d}", .{ peer.host, peer.port })) |key| {
            return self.connections.get(key) orelse 0;
        } else |_| {
            const owned = peerKey(self.allocator, peer) catch |err| {
                std.log.warn("[LoadBalancer] cannot key peer {s}:{d} ({s}); it has no comparable connection count", .{ peer.host, peer.port, @errorName(err) });
                return null;
            };
            defer self.allocator.free(owned);
            return self.connections.get(owned) orelse 0;
        }
    }

    /// Build a peer key string. Caller owns the returned memory.
    fn peerKey(allocator: std.mem.Allocator, peer: Peer) ![]const u8 {
        return try allocator.print("{s}:{d}", .{ peer.host, peer.port });
    }
};

test "LoadBalancer round_robin cycles" {
    const allocator = std.testing.allocator;
    var disco = PeerDiscovery.init(allocator, .{});
    defer disco.deinit();

    try disco.registerPeer("s1", "10.0.0.1", 8080);
    try disco.registerPeer("s2", "10.0.0.2", 8080);
    try disco.registerPeer("s3", "10.0.0.3", 8080);
    try disco.registerService("api", .{ .id = "s1", .host = "10.0.0.1", .port = 8080 });
    try disco.registerService("api", .{ .id = "s2", .host = "10.0.0.2", .port = 8080 });
    try disco.registerService("api", .{ .id = "s3", .host = "10.0.0.3", .port = 8080 });

    var lb = LoadBalancer.init(allocator, .round_robin, &disco);
    defer lb.deinit();

    // First round
    const p0 = lb.next("api") orelse return error.NoPeer;
    const p1 = lb.next("api") orelse return error.NoPeer;
    const p2 = lb.next("api") orelse return error.NoPeer;
    // Second round — should cycle
    const p3 = lb.next("api") orelse return error.NoPeer;
    const p4 = lb.next("api") orelse return error.NoPeer;

    try std.testing.expect(std.mem.eql(u8, p0.host, "10.0.0.1"));
    try std.testing.expect(std.mem.eql(u8, p1.host, "10.0.0.2"));
    try std.testing.expect(std.mem.eql(u8, p2.host, "10.0.0.3"));
    try std.testing.expect(std.mem.eql(u8, p3.host, "10.0.0.1"));
    try std.testing.expect(std.mem.eql(u8, p4.host, "10.0.0.2"));
}

test "LoadBalancer random distributes" {
    const allocator = std.testing.allocator;
    var disco = PeerDiscovery.init(allocator, .{});
    defer disco.deinit();

    try disco.registerPeer("a", "10.0.0.1", 8080);
    try disco.registerPeer("b", "10.0.0.2", 8080);
    try disco.registerService("api", .{ .id = "a", .host = "10.0.0.1", .port = 8080 });
    try disco.registerService("api", .{ .id = "b", .host = "10.0.0.2", .port = 8080 });

    // Use fixed seed for deterministic test
    var lb = LoadBalancer{
        .allocator = allocator,
        .strategy = .random,
        .discovery = &disco,
        .counter = 0,
        .prng = std.Random.DefaultPrng.init(0xDEADBEEF),
        .connections = std.StringHashMap(u64).init(allocator),
        .canary_weight = 0.0,
        .canary_peers = std.ArrayList(Peer).empty,
    };
    defer lb.deinit();

    var counts: [2]u32 = .{ 0, 0 };
    const iterations: usize = 1000;
    for (0..iterations) |_| {
        const p = lb.next("api") orelse return error.NoPeer;
        if (std.mem.eql(u8, p.host, "10.0.0.1")) {
            counts[0] += 1;
        } else {
            counts[1] += 1;
        }
    }

    // With 1000 iterations and fixed seed, verify distribution is reasonable
    try std.testing.expect(counts[0] >= 400);
    try std.testing.expect(counts[1] >= 400);
    try std.testing.expectEqual(@as(u32, 1000), counts[0] + counts[1]);
}

test "LoadBalancer canary routing" {
    const allocator = std.testing.allocator;
    var disco = PeerDiscovery.init(allocator, .{});
    defer disco.deinit();

    try disco.registerPeer("main-1", "10.0.0.1", 8080);
    try disco.registerPeer("main-2", "10.0.0.2", 8080);
    try disco.registerService("api", .{ .id = "main-1", .host = "10.0.0.1", .port = 8080 });
    try disco.registerService("api", .{ .id = "main-2", .host = "10.0.0.2", .port = 8080 });

    // Use fixed seed for deterministic test
    var lb = LoadBalancer{
        .allocator = allocator,
        .strategy = .random,
        .discovery = &disco,
        .counter = 0,
        .prng = std.Random.DefaultPrng.init(0xCAFE1234),
        .connections = std.StringHashMap(u64).init(allocator),
        .canary_weight = 0.0,
        .canary_peers = std.ArrayList(Peer).empty,
    };
    defer lb.deinit();

    // Add canary peer and set weight to 30%
    try lb.addCanaryPeer("10.0.0.99", 9090);
    lb.setCanaryWeight(0.3);

    var canary_count: u32 = 0;
    var main_count: u32 = 0;
    const iterations: usize = 1000;
    for (0..iterations) |_| {
        const p = lb.next("api") orelse return error.NoPeer;
        if (std.mem.eql(u8, p.host, "10.0.0.99")) {
            canary_count += 1;
        } else {
            main_count += 1;
        }
    }

    try std.testing.expectEqual(iterations, canary_count + main_count);
    // With 30% weight, expect a reasonable number of canary hits
    try std.testing.expect(canary_count >= 200);
    try std.testing.expect(canary_count <= 400);
    // Make sure main path still gets the majority
    try std.testing.expect(main_count >= 500);
}

test "LoadBalancer least_connections" {
    const allocator = std.testing.allocator;
    var disco = PeerDiscovery.init(allocator, .{});
    defer disco.deinit();

    try disco.registerPeer("lc1", "10.0.0.1", 8080);
    try disco.registerPeer("lc2", "10.0.0.2", 8080);
    try disco.registerService("api", .{ .id = "lc1", .host = "10.0.0.1", .port = 8080 });
    try disco.registerService("api", .{ .id = "lc2", .host = "10.0.0.2", .port = 8080 });

    var lb = LoadBalancer.init(allocator, .least_connections, &disco);
    defer lb.deinit();

    // First two should go to different peers (0 connections each)
    _ = lb.next("api") orelse return error.NoPeer;
    // Record result for 10.0.0.1
    try lb.recordResult("10.0.0.1:8080", true);

    const p1 = lb.next("api") orelse return error.NoPeer;
    // Now 10.0.0.2 should have 0 connections, so next should go there
    try std.testing.expect(std.mem.eql(u8, p1.host, "10.0.0.2"));

    // Record a connection for 10.0.0.2 as well
    try lb.recordResult("10.0.0.2:8080", true);
    // Both have 1 connection now; next returns the first one in list
    const p2 = lb.next("api") orelse return error.NoPeer;
    // Either is fine; just verify we get a valid peer
    try std.testing.expect(
        std.mem.eql(u8, p2.host, "10.0.0.1") or std.mem.eql(u8, p2.host, "10.0.0.2"),
    );

    // Release a connection from 10.0.0.1
    try lb.recordResult("10.0.0.1:8080", false);
    // Now 10.0.0.1 has 0, 10.0.0.2 has 1 → next should pick 10.0.0.1
    const p3 = lb.next("api") orelse return error.NoPeer;
    try std.testing.expect(std.mem.eql(u8, p3.host, "10.0.0.1"));
}

test "LoadBalancer empty service returns null" {
    const allocator = std.testing.allocator;
    var disco = PeerDiscovery.init(allocator, .{});
    defer disco.deinit();

    var lb = LoadBalancer.init(allocator, .round_robin, &disco);
    defer lb.deinit();

    try std.testing.expect(lb.next("nonexistent") == null);
}

// `recordResult` used to put the caller's key into the map and only then
// replace it with an owned copy (`catch return`). When that copy failed the map
// kept the borrowed slice, and `deinit` frees every key in the map — so the
// caller's buffer was freed here too, while the count was left un-incremented
// (which biases `.least_connections`). Every allocation index is failed in turn:
// the failure has to be reported, nothing may be recorded, and no key in the map
// may be the caller's memory.
test "LoadBalancer least_connections: an allocation failure never keeps a borrowed key" {
    const allocator = std.testing.allocator;
    var disco = PeerDiscovery.init(allocator, .{});
    defer disco.deinit();

    try disco.registerPeer("lc1", "10.0.0.1", 8080);
    try disco.registerService("api", .{ .id = "lc1", .host = "10.0.0.1", .port = 8080 });

    // Heap-allocated on purpose: a map that stored this slice instead of a copy
    // would free it in `deinit`, and so would the `defer` below.
    const key = try allocator.dupe(u8, "10.0.0.1:8080");
    defer allocator.free(key);

    var fail_at: usize = 0;
    while (fail_at < 8) : (fail_at += 1) {
        var probing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_at });
        var lb = LoadBalancer.init(probing.allocator(), .least_connections, &disco);
        defer lb.deinit();

        lb.recordResult(key, true) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            // Reported, and nothing recorded: the count cannot disagree with
            // what the map holds.
            try std.testing.expectEqual(@as(usize, 0), lb.connections.count());
        };

        var keys = lb.connections.keyIterator();
        while (keys.next()) |stored| {
            try std.testing.expect(stored.ptr != key.ptr);
        }
    }

    // With a working allocator the count and the stored value agree.
    var lb = LoadBalancer.init(allocator, .least_connections, &disco);
    defer lb.deinit();
    try lb.recordResult(key, true);
    try std.testing.expectEqual(@as(usize, 1), lb.connections.count());
    try std.testing.expectEqual(@as(u64, 1), lb.connections.get("10.0.0.1:8080").?);
}

// The same defect seen from the allocator: the key that used to end up in the
// map was a string literal the map cannot own, and `deinit` frees every key —
// a bus error in `.rodata`. The table is grown beforehand, so the single
// allocation `recordResult` still performs is the key copy, the one
// `FailingAllocator` fails.
test "LoadBalancer deinit frees only the keys the map owns" {
    const allocator = std.testing.allocator;
    var disco = PeerDiscovery.init(allocator, .{});
    defer disco.deinit();

    try disco.registerPeer("lc1", "10.0.0.1", 8080);
    try disco.registerService("api", .{ .id = "lc1", .host = "10.0.0.1", .port = 8080 });

    var lb = LoadBalancer.init(allocator, .least_connections, &disco);
    defer lb.deinit();

    try lb.connections.ensureTotalCapacity(8);

    var probing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    lb.allocator = probing.allocator();

    // The copy fails → reported → nothing recorded → `deinit` has no key to
    // free, so the literal never reaches the allocator.
    try std.testing.expectError(error.OutOfMemory, lb.recordResult("10.0.0.1:8080", true));
    try std.testing.expectEqual(@as(usize, 0), lb.connections.count());
}

// `getConnectionCount` builds the lookup key in a fixed stack buffer and used to
// report `0` when it did not fit — the same reading as "no connections at all",
// which is the reading `.least_connections` prefers. A peer whose count cannot be
// read therefore *attracted* traffic instead of being passed over. The key read
// here is the one `recordResult` stored, so the two sides have to agree on it;
// "cannot be read" must not collapse into "idle".
test "LoadBalancer least_connections: an unreadable count is not read as idle" {
    const allocator = std.testing.allocator;
    var disco = PeerDiscovery.init(allocator, .{});
    defer disco.deinit();

    // Registered first, so "index 0" and "the least loaded peer" differ: the
    // long-hosted peer carries the higher count and must not be chosen.
    const long_host = try allocator.alloc(u8, 200);
    defer allocator.free(long_host);
    @memset(long_host, 'h');

    try disco.registerService("api", .{ .id = "long", .host = long_host, .port = 8080 });
    try disco.registerService("api", .{ .id = "short", .host = "10.0.0.1", .port = 8080 });

    var lb = LoadBalancer.init(allocator, .least_connections, &disco);
    defer lb.deinit();

    const long_key = try allocator.print("{s}:8080", .{long_host});
    defer allocator.free(long_key);
    for (0..7) |_| try lb.recordResult(long_key, true);
    try lb.recordResult("10.0.0.1:8080", true);

    // The owning-key fallback is the only allocation left in `next`, and it is
    // denied: the count is then genuinely unknowable.
    var probing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    lb.allocator = probing.allocator();

    const picked = lb.next("api") orelse return error.NoPeer;
    try std.testing.expect(std.mem.eql(u8, picked.host, "10.0.0.1"));
}

test "LoadBalancer.init owns its PRNG by value (no stack UAF on .random / canary)" {
    const allocator = std.testing.allocator;
    var disco = PeerDiscovery.init(allocator, .{});
    defer disco.deinit();
    try disco.registerService("api", .{ .id = "p1", .host = "10.0.0.1", .port = 8080 });
    try disco.registerService("api", .{ .id = "p2", .host = "10.0.0.2", .port = 8080 });

    var lb = LoadBalancer.init(allocator, .random, &disco);
    defer lb.deinit();
    try lb.addCanaryPeer("10.0.0.99", 9090);
    lb.setCanaryWeight(std.math.nan(f64));
    try std.testing.expectEqual(@as(f64, 0.0), lb.canary_weight);
    lb.setCanaryWeight(0.5);

    // Clobber stack frames below us and exercise the PRNG repeatedly.
    var scratch: [256]u8 = @splat(0xAA);
    std.mem.doNotOptimizeAway(&scratch);
    for (0..64) |_| {
        try std.testing.expect(lb.next("api") != null);
    }
}
