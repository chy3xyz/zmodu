//! Cluster-wide metrics for multi-node deployments.
//!
//! Exposes node count, message rates, and partition distribution
//! as Prometheus-compatible gauges and counters.

const std = @import("std");

pub const ClusterMetrics = struct {
    const Self = @This();

    /// Cap on peer-labeled bus gauges in Prometheus (#15/#22). Exports the
    /// **worst** peers by depth → oldest → drops; omitted count is a separate
    /// gauge. Full set: `snapshotPeerOutboxes`.
    pub const max_peer_bus_stats: usize = 32;
    pub const max_peer_id_bytes: usize = 64;

    pub const PeerBusStatView = struct {
        peer_id: []const u8,
        depth: u64,
        oldest_queued_ms: u64,
        dropped_queue_full: u64,
    };

    fn peerWorse(a: PeerBusStatView, b: PeerBusStatView) bool {
        if (a.depth != b.depth) return a.depth > b.depth;
        if (a.oldest_queued_ms != b.oldest_queued_ms) return a.oldest_queued_ms > b.oldest_queued_ms;
        if (a.dropped_queue_full != b.dropped_queue_full) return a.dropped_queue_full > b.dropped_queue_full;
        return false;
    }

    allocator: std.mem.Allocator,
    node_count: std.atomic.Value(u64),
    leader_epoch: std.atomic.Value(u64),
    messages_sent: std.atomic.Value(u64),
    messages_received: std.atomic.Value(u64),
    messages_failed: std.atomic.Value(u64),
    bytes_sent: std.atomic.Value(u64),
    bytes_received: std.atomic.Value(u64),
    partition_count: std.atomic.Value(u64),
    /// Inbound frames dropped on MAC verification failure, across both cluster
    /// planes (Raft port and event bus). A rising counter is the telltale of a
    /// key mismatch, a revoked peer still sending, or forgery attempts — before
    /// this it was a `log.debug` nobody saw.
    auth_failures: std.atomic.Value(u64),
    /// §7: local log compactions completed (`maybeCompactLog`), InstallSnapshot
    /// chunks sent to peers, and InstallSnapshot chunks received from a leader.
    snapshots_compacted: std.atomic.Value(u64),
    snapshots_sent: std.atomic.Value(u64),
    snapshots_received: std.atomic.Value(u64),

    /// Bus outbox (#11 / 1.1-B). Aggregate counters stay label-free; per-peer
    /// gauges (#15) are capped at `max_peer_bus_stats` so scrapes stay bounded.
    bus_enqueue_total: std.atomic.Value(u64),
    bus_dropped_queue_full: std.atomic.Value(u64),
    bus_dropped_send_failed: std.atomic.Value(u64),
    bus_dropped_quarantined: std.atomic.Value(u64),
    bus_drained_total: std.atomic.Value(u64),
    bus_queue_depth: std.atomic.Value(u64),
    bus_queue_depth_max: std.atomic.Value(u64),
    bus_oldest_queued_ms: std.atomic.Value(u64),
    /// #16 at-least-once inflight window (opt-in).
    bus_reliable_acked_total: std.atomic.Value(u64),
    bus_reliable_retry_total: std.atomic.Value(u64),
    bus_reliable_expired_total: std.atomic.Value(u64),
    bus_reliable_inflight: std.atomic.Value(u64),
    /// #21: at-least-once fail-open / capability degrade (label-free totals).
    bus_reliable_degraded_peer_unsupported_total: std.atomic.Value(u64),
    bus_reliable_degraded_inflight_full_total: std.atomic.Value(u64),
    /// #16 Phase 2 durable journal observability.
    bus_reliable_durable_enabled: std.atomic.Value(u64),
    bus_reliable_durable_recovered_total: std.atomic.Value(u64),
    bus_reliable_durable_compact_total: std.atomic.Value(u64),
    /// #13a periodic `AddressBook.rediscover`
    resolve_failures: std.atomic.Value(u64),
    resolve_changed: std.atomic.Value(u64),
    /// #13c `auto_mesh_bus` reconciles
    mesh_connects: std.atomic.Value(u64),
    mesh_disconnects: std.atomic.Value(u64),
    mesh_reconnects: std.atomic.Value(u64),

    peer_mu: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    peer_bus_len: std.atomic.Value(usize),
    /// #22: peers with outboxes not present in the capped gauge table.
    peer_bus_omitted: std.atomic.Value(u64),
    peer_bus_ids: [max_peer_bus_stats][max_peer_id_bytes]u8,
    peer_bus_id_lens: [max_peer_bus_stats]u8,
    peer_bus_depth: [max_peer_bus_stats]std.atomic.Value(u64),
    peer_bus_oldest_ms: [max_peer_bus_stats]std.atomic.Value(u64),
    peer_bus_dropped: [max_peer_bus_stats]std.atomic.Value(u64),

    fn lockPeers(self: *Self) void {
        while (self.peer_mu.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlockPeers(self: *Self) void {
        self.peer_mu.store(false, .release);
    }

    fn appendEscapedLabel(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
        for (s) |c| {
            switch (c) {
                '\\' => try out.appendSlice(allocator, "\\\\"),
                '"' => try out.appendSlice(allocator, "\\\""),
                '\n' => try out.appendSlice(allocator, "\\n"),
                '\r' => try out.appendSlice(allocator, "\\r"),
                else => try out.append(allocator, c),
            }
        }
    }

    pub fn init(_: std.mem.Allocator) Self {
        var self: Self = .{
            .allocator = undefined,
            .node_count = std.atomic.Value(u64).init(0),
            .leader_epoch = std.atomic.Value(u64).init(0),
            .messages_sent = std.atomic.Value(u64).init(0),
            .messages_received = std.atomic.Value(u64).init(0),
            .messages_failed = std.atomic.Value(u64).init(0),
            .bytes_sent = std.atomic.Value(u64).init(0),
            .bytes_received = std.atomic.Value(u64).init(0),
            .partition_count = std.atomic.Value(u64).init(0),
            .auth_failures = std.atomic.Value(u64).init(0),
            .snapshots_compacted = std.atomic.Value(u64).init(0),
            .snapshots_sent = std.atomic.Value(u64).init(0),
            .snapshots_received = std.atomic.Value(u64).init(0),
            .bus_enqueue_total = std.atomic.Value(u64).init(0),
            .bus_dropped_queue_full = std.atomic.Value(u64).init(0),
            .bus_dropped_send_failed = std.atomic.Value(u64).init(0),
            .bus_dropped_quarantined = std.atomic.Value(u64).init(0),
            .bus_drained_total = std.atomic.Value(u64).init(0),
            .bus_queue_depth = std.atomic.Value(u64).init(0),
            .bus_queue_depth_max = std.atomic.Value(u64).init(0),
            .bus_oldest_queued_ms = std.atomic.Value(u64).init(0),
            .bus_reliable_acked_total = std.atomic.Value(u64).init(0),
            .bus_reliable_retry_total = std.atomic.Value(u64).init(0),
            .bus_reliable_expired_total = std.atomic.Value(u64).init(0),
            .bus_reliable_inflight = std.atomic.Value(u64).init(0),
            .bus_reliable_degraded_peer_unsupported_total = std.atomic.Value(u64).init(0),
            .bus_reliable_degraded_inflight_full_total = std.atomic.Value(u64).init(0),
            .bus_reliable_durable_enabled = std.atomic.Value(u64).init(0),
            .bus_reliable_durable_recovered_total = std.atomic.Value(u64).init(0),
            .bus_reliable_durable_compact_total = std.atomic.Value(u64).init(0),
            .resolve_failures = std.atomic.Value(u64).init(0),
            .resolve_changed = std.atomic.Value(u64).init(0),
            .mesh_connects = std.atomic.Value(u64).init(0),
            .mesh_disconnects = std.atomic.Value(u64).init(0),
            .mesh_reconnects = std.atomic.Value(u64).init(0),
            .peer_bus_len = std.atomic.Value(usize).init(0),
            .peer_bus_omitted = std.atomic.Value(u64).init(0),
            .peer_bus_ids = undefined,
            .peer_bus_id_lens = undefined,
            .peer_bus_depth = undefined,
            .peer_bus_oldest_ms = undefined,
            .peer_bus_dropped = undefined,
        };
        @memset(&self.peer_bus_id_lens, 0);
        for (&self.peer_bus_depth) |*v| v.* = std.atomic.Value(u64).init(0);
        for (&self.peer_bus_oldest_ms) |*v| v.* = std.atomic.Value(u64).init(0);
        for (&self.peer_bus_dropped) |*v| v.* = std.atomic.Value(u64).init(0);
        return self;
    }

    pub fn setNodeCount(self: *Self, n: u64) void {
        self.node_count.store(n, .monotonic);
    }
    pub fn incMessagesSent(self: *Self, bytes: u64) void {
        _ = self.messages_sent.fetchAdd(1, .monotonic);
        _ = self.bytes_sent.fetchAdd(bytes, .monotonic);
    }
    pub fn incMessagesReceived(self: *Self, bytes: u64) void {
        _ = self.messages_received.fetchAdd(1, .monotonic);
        _ = self.bytes_received.fetchAdd(bytes, .monotonic);
    }
    pub fn incMessagesFailed(self: *Self) void {
        _ = self.messages_failed.fetchAdd(1, .monotonic);
    }
    pub fn setLeaderEpoch(self: *Self, epoch: u64) void {
        self.leader_epoch.store(epoch, .monotonic);
    }
    pub fn setPartitionCount(self: *Self, n: u64) void {
        self.partition_count.store(n, .monotonic);
    }
    pub fn incAuthFailures(self: *Self) void {
        _ = self.auth_failures.fetchAdd(1, .monotonic);
    }
    pub fn incSnapshotsCompacted(self: *Self) void {
        _ = self.snapshots_compacted.fetchAdd(1, .monotonic);
    }
    pub fn incSnapshotsSent(self: *Self) void {
        _ = self.snapshots_sent.fetchAdd(1, .monotonic);
    }
    pub fn incSnapshotsReceived(self: *Self) void {
        _ = self.snapshots_received.fetchAdd(1, .monotonic);
    }

    pub fn incBusEnqueue(self: *Self) void {
        _ = self.bus_enqueue_total.fetchAdd(1, .monotonic);
    }
    pub fn incBusDroppedQueueFull(self: *Self) void {
        _ = self.bus_dropped_queue_full.fetchAdd(1, .monotonic);
    }
    pub fn incBusDroppedSendFailed(self: *Self) void {
        _ = self.bus_dropped_send_failed.fetchAdd(1, .monotonic);
    }
    pub fn incBusDroppedQuarantined(self: *Self) void {
        _ = self.bus_dropped_quarantined.fetchAdd(1, .monotonic);
    }
    pub fn setBusQueueDepth(self: *Self, sum: u64, max_depth: u64, oldest_ms: u64) void {
        self.bus_queue_depth.store(sum, .monotonic);
        self.bus_queue_depth_max.store(max_depth, .monotonic);
        self.bus_oldest_queued_ms.store(oldest_ms, .monotonic);
    }
    pub fn incBusDrained(self: *Self) void {
        _ = self.bus_drained_total.fetchAdd(1, .monotonic);
    }
    pub fn incBusReliableAcked(self: *Self) void {
        _ = self.bus_reliable_acked_total.fetchAdd(1, .monotonic);
    }
    pub fn addBusReliableRetry(self: *Self, n: u64) void {
        if (n == 0) return;
        _ = self.bus_reliable_retry_total.fetchAdd(n, .monotonic);
    }
    pub fn addBusReliableExpired(self: *Self, n: u64) void {
        if (n == 0) return;
        _ = self.bus_reliable_expired_total.fetchAdd(n, .monotonic);
    }
    pub fn setBusReliableInflight(self: *Self, n: u64) void {
        self.bus_reliable_inflight.store(n, .monotonic);
    }
    pub fn incBusReliableDegradedPeerUnsupported(self: *Self) void {
        _ = self.bus_reliable_degraded_peer_unsupported_total.fetchAdd(1, .monotonic);
    }
    pub fn incBusReliableDegradedInflightFull(self: *Self) void {
        _ = self.bus_reliable_degraded_inflight_full_total.fetchAdd(1, .monotonic);
    }
    pub fn setBusReliableDurableEnabled(self: *Self, on: bool) void {
        self.bus_reliable_durable_enabled.store(if (on) 1 else 0, .monotonic);
    }
    pub fn addBusReliableDurableRecovered(self: *Self, n: u64) void {
        if (n == 0) return;
        _ = self.bus_reliable_durable_recovered_total.fetchAdd(n, .monotonic);
    }
    pub fn incBusReliableDurableCompact(self: *Self) void {
        _ = self.bus_reliable_durable_compact_total.fetchAdd(1, .monotonic);
    }
    /// Replace the capped per-peer bus gauge table (#15/#22). Selects the worst
    /// `max_peer_bus_stats` peers (depth → oldest → drops); stores omitted count.
    /// Aggregates / `snapshotPeerOutboxes` still see every peer.
    pub fn setPeerBusStats(self: *Self, stats: []const PeerBusStatView) void {
        var idx_buf: [512]usize = undefined;
        const consider = @min(stats.len, idx_buf.len);
        var i: usize = 0;
        while (i < consider) : (i += 1) idx_buf[i] = i;
        if (consider > 1) {
            std.mem.sort(usize, idx_buf[0..consider], stats, struct {
                fn lessThan(ctx: []const PeerBusStatView, a: usize, b: usize) bool {
                    return peerWorse(ctx[a], ctx[b]);
                }
            }.lessThan);
        }
        const n = @min(consider, max_peer_bus_stats);
        self.lockPeers();
        defer self.unlockPeers();
        i = 0;
        while (i < n) : (i += 1) {
            const s = stats[idx_buf[i]];
            const src = s.peer_id;
            const copy_len = @min(src.len, max_peer_id_bytes);
            @memcpy(self.peer_bus_ids[i][0..copy_len], src[0..copy_len]);
            if (copy_len < max_peer_id_bytes) {
                @memset(self.peer_bus_ids[i][copy_len..], 0);
            }
            self.peer_bus_id_lens[i] = @intCast(copy_len);
            self.peer_bus_depth[i].store(s.depth, .monotonic);
            self.peer_bus_oldest_ms[i].store(s.oldest_queued_ms, .monotonic);
            self.peer_bus_dropped[i].store(s.dropped_queue_full, .monotonic);
        }
        while (i < max_peer_bus_stats) : (i += 1) {
            self.peer_bus_id_lens[i] = 0;
            self.peer_bus_depth[i].store(0, .monotonic);
            self.peer_bus_oldest_ms[i].store(0, .monotonic);
            self.peer_bus_dropped[i].store(0, .monotonic);
        }
        self.peer_bus_len.store(n, .release);
        const omitted: u64 = if (stats.len > n) @intCast(stats.len - n) else 0;
        self.peer_bus_omitted.store(omitted, .monotonic);
    }
    pub fn addResolveFailures(self: *Self, n: u64) void {
        if (n == 0) return;
        _ = self.resolve_failures.fetchAdd(n, .monotonic);
    }
    pub fn addResolveChanged(self: *Self, n: u64) void {
        if (n == 0) return;
        _ = self.resolve_changed.fetchAdd(n, .monotonic);
    }
    pub fn incMeshConnects(self: *Self) void {
        _ = self.mesh_connects.fetchAdd(1, .monotonic);
    }
    pub fn incMeshDisconnects(self: *Self) void {
        _ = self.mesh_disconnects.fetchAdd(1, .monotonic);
    }
    pub fn incMeshReconnects(self: *Self) void {
        _ = self.mesh_reconnects.fetchAdd(1, .monotonic);
    }

    /// Export in Prometheus text format.
    pub fn toPrometheus(self: *Self, allocator: std.mem.Allocator) ![]const u8 {
        const head = try allocator.print(
            \\# HELP zigmodu_cluster_nodes_active Number of active cluster nodes
            \\# TYPE zigmodu_cluster_nodes_active gauge
            \\zigmodu_cluster_nodes_active {d}
            \\# HELP zigmodu_cluster_leader_epoch Current leader election term
            \\# TYPE zigmodu_cluster_leader_epoch counter
            \\zigmodu_cluster_leader_epoch {d}
            \\# HELP zigmodu_cluster_messages_sent_total Total cluster messages sent
            \\# TYPE zigmodu_cluster_messages_sent_total counter
            \\zigmodu_cluster_messages_sent_total {d}
            \\# HELP zigmodu_cluster_messages_received_total Total cluster messages received
            \\# TYPE zigmodu_cluster_messages_received_total counter
            \\zigmodu_cluster_messages_received_total {d}
            \\# HELP zigmodu_cluster_messages_failed_total Failed cluster message deliveries
            \\# TYPE zigmodu_cluster_messages_failed_total counter
            \\zigmodu_cluster_messages_failed_total {d}
            \\# HELP zigmodu_cluster_bytes_sent_total Total bytes sent over cluster transport
            \\# TYPE zigmodu_cluster_bytes_sent_total counter
            \\zigmodu_cluster_bytes_sent_total {d}
            \\# HELP zigmodu_cluster_bytes_received_total Total bytes received over cluster transport
            \\# TYPE zigmodu_cluster_bytes_received_total counter
            \\zigmodu_cluster_bytes_received_total {d}
            \\# HELP zigmodu_cluster_partitions Number of consistent hash partitions
            \\# TYPE zigmodu_cluster_partitions gauge
            \\zigmodu_cluster_partitions {d}
            \\# HELP zigmodu_cluster_auth_failures_total Inbound cluster frames dropped on MAC verification failure (Raft port + event bus)
            \\# TYPE zigmodu_cluster_auth_failures_total counter
            \\zigmodu_cluster_auth_failures_total {d}
            \\# HELP zigmodu_cluster_snapshots_compacted_total Raft log compactions completed on this node
            \\# TYPE zigmodu_cluster_snapshots_compacted_total counter
            \\zigmodu_cluster_snapshots_compacted_total {d}
            \\# HELP zigmodu_cluster_snapshots_sent_total Raft InstallSnapshot chunks this node sent to peers
            \\# TYPE zigmodu_cluster_snapshots_sent_total counter
            \\zigmodu_cluster_snapshots_sent_total {d}
            \\# HELP zigmodu_cluster_snapshots_received_total Raft InstallSnapshot chunks this node received from a leader
            \\# TYPE zigmodu_cluster_snapshots_received_total counter
            \\zigmodu_cluster_snapshots_received_total {d}
            \\# HELP zigmodu_cluster_bus_enqueue_total Bus outbox enqueue successes
            \\# TYPE zigmodu_cluster_bus_enqueue_total counter
            \\zigmodu_cluster_bus_enqueue_total {d}
            \\# HELP zigmodu_cluster_bus_dropped_queue_full_total Bus frames dropped or evicted on full outbox
            \\# TYPE zigmodu_cluster_bus_dropped_queue_full_total counter
            \\zigmodu_cluster_bus_dropped_queue_full_total {d}
            \\# HELP zigmodu_cluster_bus_dropped_send_failed_total Bus frames that failed on socket send
            \\# TYPE zigmodu_cluster_bus_dropped_send_failed_total counter
            \\zigmodu_cluster_bus_dropped_send_failed_total {d}
            \\# HELP zigmodu_cluster_bus_dropped_quarantined_total Bus peers quarantined after repeated send failures
            \\# TYPE zigmodu_cluster_bus_dropped_quarantined_total counter
            \\zigmodu_cluster_bus_dropped_quarantined_total {d}
            \\# HELP zigmodu_cluster_bus_drained_total Bus outbox frames successfully sent by the drain loop
            \\# TYPE zigmodu_cluster_bus_drained_total counter
            \\zigmodu_cluster_bus_drained_total {d}
            \\# HELP zigmodu_cluster_bus_queue_depth Sum of per-peer outbox depths
            \\# TYPE zigmodu_cluster_bus_queue_depth gauge
            \\zigmodu_cluster_bus_queue_depth {d}
            \\# HELP zigmodu_cluster_bus_queue_depth_max Max single-peer outbox depth
            \\# TYPE zigmodu_cluster_bus_queue_depth_max gauge
            \\zigmodu_cluster_bus_queue_depth_max {d}
            \\# HELP zigmodu_cluster_bus_oldest_queued_ms Age of the oldest queued bus frame
            \\# TYPE zigmodu_cluster_bus_oldest_queued_ms gauge
            \\zigmodu_cluster_bus_oldest_queued_ms {d}
            \\# HELP zigmodu_cluster_bus_reliable_acked_total At-least-once frames cleared by __bus_ack (#16)
            \\# TYPE zigmodu_cluster_bus_reliable_acked_total counter
            \\zigmodu_cluster_bus_reliable_acked_total {d}
            \\# HELP zigmodu_cluster_bus_reliable_retry_total At-least-once resend attempts (#16)
            \\# TYPE zigmodu_cluster_bus_reliable_retry_total counter
            \\zigmodu_cluster_bus_reliable_retry_total {d}
            \\# HELP zigmodu_cluster_bus_reliable_expired_total At-least-once frames dropped after max_retries (#16)
            \\# TYPE zigmodu_cluster_bus_reliable_expired_total counter
            \\zigmodu_cluster_bus_reliable_expired_total {d}
            \\# HELP zigmodu_cluster_bus_reliable_inflight Unacked at-least-once frames in memory (#16)
            \\# TYPE zigmodu_cluster_bus_reliable_inflight gauge
            \\zigmodu_cluster_bus_reliable_inflight {d}
            \\# HELP zigmodu_cluster_bus_reliable_degraded_peer_unsupported_total At-least-once skipped: peer has no ack_v1 (#21)
            \\# TYPE zigmodu_cluster_bus_reliable_degraded_peer_unsupported_total counter
            \\zigmodu_cluster_bus_reliable_degraded_peer_unsupported_total {d}
            \\# HELP zigmodu_cluster_bus_reliable_degraded_inflight_full_total At-least-once skipped: inflight window full (#21)
            \\# TYPE zigmodu_cluster_bus_reliable_degraded_inflight_full_total counter
            \\zigmodu_cluster_bus_reliable_degraded_inflight_full_total {d}
            \\
        , .{
            self.node_count.load(.monotonic),
            self.leader_epoch.load(.monotonic),
            self.messages_sent.load(.monotonic),
            self.messages_received.load(.monotonic),
            self.messages_failed.load(.monotonic),
            self.bytes_sent.load(.monotonic),
            self.bytes_received.load(.monotonic),
            self.partition_count.load(.monotonic),
            self.auth_failures.load(.monotonic),
            self.snapshots_compacted.load(.monotonic),
            self.snapshots_sent.load(.monotonic),
            self.snapshots_received.load(.monotonic),
            self.bus_enqueue_total.load(.monotonic),
            self.bus_dropped_queue_full.load(.monotonic),
            self.bus_dropped_send_failed.load(.monotonic),
            self.bus_dropped_quarantined.load(.monotonic),
            self.bus_drained_total.load(.monotonic),
            self.bus_queue_depth.load(.monotonic),
            self.bus_queue_depth_max.load(.monotonic),
            self.bus_oldest_queued_ms.load(.monotonic),
            self.bus_reliable_acked_total.load(.monotonic),
            self.bus_reliable_retry_total.load(.monotonic),
            self.bus_reliable_expired_total.load(.monotonic),
            self.bus_reliable_inflight.load(.monotonic),
            self.bus_reliable_degraded_peer_unsupported_total.load(.monotonic),
            self.bus_reliable_degraded_inflight_full_total.load(.monotonic),
        });
        defer allocator.free(head);

        // Second print: Zig format calls cap at 32 args; durable + mesh live here.
        const mid = try allocator.print(
            \\# HELP zigmodu_cluster_bus_reliable_durable_enabled Durable inflight journal configured (#16 Phase 2)
            \\# TYPE zigmodu_cluster_bus_reliable_durable_enabled gauge
            \\zigmodu_cluster_bus_reliable_durable_enabled {d}
            \\# HELP zigmodu_cluster_bus_reliable_durable_recovered_total Frames restored from durable journal (#16 Phase 2)
            \\# TYPE zigmodu_cluster_bus_reliable_durable_recovered_total counter
            \\zigmodu_cluster_bus_reliable_durable_recovered_total {d}
            \\# HELP zigmodu_cluster_bus_reliable_durable_compact_total Durable journal compact completions (#16 Phase 2)
            \\# TYPE zigmodu_cluster_bus_reliable_durable_compact_total counter
            \\zigmodu_cluster_bus_reliable_durable_compact_total {d}
            \\# HELP zigmodu_cluster_resolve_failures_total DNS resolve failures during AddressBook.rediscover
            \\# TYPE zigmodu_cluster_resolve_failures_total counter
            \\zigmodu_cluster_resolve_failures_total {d}
            \\# HELP zigmodu_cluster_resolve_changed_total Peer address changes detected by rediscover
            \\# TYPE zigmodu_cluster_resolve_changed_total counter
            \\zigmodu_cluster_resolve_changed_total {d}
            \\# HELP zigmodu_cluster_mesh_connects_total auto_mesh_bus new peer connects
            \\# TYPE zigmodu_cluster_mesh_connects_total counter
            \\zigmodu_cluster_mesh_connects_total {d}
            \\# HELP zigmodu_cluster_mesh_disconnects_total auto_mesh_bus peer removals
            \\# TYPE zigmodu_cluster_mesh_disconnects_total counter
            \\zigmodu_cluster_mesh_disconnects_total {d}
            \\# HELP zigmodu_cluster_mesh_reconnects_total auto_mesh_bus address-change reconnects
            \\# TYPE zigmodu_cluster_mesh_reconnects_total counter
            \\zigmodu_cluster_mesh_reconnects_total {d}
            \\# HELP zigmodu_cluster_bus_peer_metrics_omitted Peers with outboxes not in the top-N gauge table (#22)
            \\# TYPE zigmodu_cluster_bus_peer_metrics_omitted gauge
            \\zigmodu_cluster_bus_peer_metrics_omitted {d}
            \\
        , .{
            self.bus_reliable_durable_enabled.load(.monotonic),
            self.bus_reliable_durable_recovered_total.load(.monotonic),
            self.bus_reliable_durable_compact_total.load(.monotonic),
            self.resolve_failures.load(.monotonic),
            self.resolve_changed.load(.monotonic),
            self.mesh_connects.load(.monotonic),
            self.mesh_disconnects.load(.monotonic),
            self.mesh_reconnects.load(.monotonic),
            self.peer_bus_omitted.load(.monotonic),
        });
        defer allocator.free(mid);

        // Snapshot peer table under short spinlock so concurrent setPeerBusStats
        // cannot tear peer_bus_ids / peer_bus_id_lens, without holding the lock
        // across heap allocation.
        var snap_ids: [max_peer_bus_stats][max_peer_id_bytes]u8 = undefined;
        var snap_lens: [max_peer_bus_stats]u8 = undefined;
        var snap_depth: [max_peer_bus_stats]u64 = undefined;
        var snap_oldest: [max_peer_bus_stats]u64 = undefined;
        var snap_dropped: [max_peer_bus_stats]u64 = undefined;
        var peer_n: usize = 0;
        {
            self.lockPeers();
            defer self.unlockPeers();
            peer_n = @min(self.peer_bus_len.load(.acquire), max_peer_bus_stats);
            var j: usize = 0;
            while (j < peer_n) : (j += 1) {
                const l = @min(@as(usize, self.peer_bus_id_lens[j]), max_peer_id_bytes);
                snap_lens[j] = @intCast(l);
                if (l > 0) @memcpy(snap_ids[j][0..l], self.peer_bus_ids[j][0..l]);
                snap_depth[j] = self.peer_bus_depth[j].load(.monotonic);
                snap_oldest[j] = self.peer_bus_oldest_ms[j].load(.monotonic);
                snap_dropped[j] = self.peer_bus_dropped[j].load(.monotonic);
            }
        }
        if (peer_n == 0) {
            const joined = try allocator.alloc(u8, head.len + mid.len);
            @memcpy(joined[0..head.len], head);
            @memcpy(joined[head.len..], mid);
            return joined;
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, head);
        try out.appendSlice(allocator, mid);

        try out.appendSlice(allocator,
            \\# HELP zigmodu_cluster_bus_peer_queue_depth Per-peer outbox depth (top-N by pressure)
            \\# TYPE zigmodu_cluster_bus_peer_queue_depth gauge
            \\# HELP zigmodu_cluster_bus_peer_oldest_queued_ms Per-peer oldest queued frame age
            \\# TYPE zigmodu_cluster_bus_peer_oldest_queued_ms gauge
            \\# HELP zigmodu_cluster_bus_peer_dropped_queue_full_total Per-peer outbox overflow drops
            \\# TYPE zigmodu_cluster_bus_peer_dropped_queue_full_total counter
            \\
        );
        var i: usize = 0;
        while (i < peer_n) : (i += 1) {
            const id_len = snap_lens[i];
            if (id_len == 0) continue;
            const id = snap_ids[i][0..id_len];
            try out.appendSlice(allocator, "zigmodu_cluster_bus_peer_queue_depth{peer=\"");
            try appendEscapedLabel(allocator, &out, id);
            try out.print(allocator, "\"}} {d}\n", .{snap_depth[i]});

            try out.appendSlice(allocator, "zigmodu_cluster_bus_peer_oldest_queued_ms{peer=\"");
            try appendEscapedLabel(allocator, &out, id);
            try out.print(allocator, "\"}} {d}\n", .{snap_oldest[i]});

            try out.appendSlice(allocator, "zigmodu_cluster_bus_peer_dropped_queue_full_total{peer=\"");
            try appendEscapedLabel(allocator, &out, id);
            try out.print(allocator, "\"}} {d}\n", .{snap_dropped[i]});
        }
        return try out.toOwnedSlice(allocator);
    }
};

test "ClusterMetrics counters" {
    const allocator = std.testing.allocator;
    var m = ClusterMetrics.init(allocator);

    m.setNodeCount(3);
    m.incMessagesSent(100);
    m.incMessagesReceived(200);
    m.incMessagesFailed();
    m.setLeaderEpoch(5);

    try std.testing.expectEqual(@as(u64, 3), m.node_count.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1), m.messages_sent.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1), m.messages_received.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1), m.messages_failed.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 100), m.bytes_sent.load(.monotonic));
}

test "ClusterMetrics auth failure and snapshot counters" {
    const allocator = std.testing.allocator;
    var m = ClusterMetrics.init(allocator);

    m.incAuthFailures();
    m.incAuthFailures();
    m.incSnapshotsCompacted();
    m.incSnapshotsSent();
    m.incSnapshotsReceived();
    m.incSnapshotsReceived();

    try std.testing.expectEqual(@as(u64, 2), m.auth_failures.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1), m.snapshots_compacted.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1), m.snapshots_sent.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 2), m.snapshots_received.load(.monotonic));

    const out = try m.toPrometheus(allocator);
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "zigmodu_cluster_auth_failures_total 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "zigmodu_cluster_snapshots_compacted_total 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "zigmodu_cluster_snapshots_sent_total 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "zigmodu_cluster_snapshots_received_total 2") != null);
}

test "ClusterMetrics toPrometheus" {
    const allocator = std.testing.allocator;
    var m = ClusterMetrics.init(allocator);
    m.setNodeCount(5);

    const out = try m.toPrometheus(allocator);
    defer allocator.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "zigmodu_cluster_nodes_active 5") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "# HELP") != null);
}

test "ClusterMetrics bus outbox counters in Prometheus" {
    const allocator = std.testing.allocator;
    var m = ClusterMetrics.init(allocator);
    m.incBusEnqueue();
    m.incBusEnqueue();
    m.incBusDroppedQueueFull();
    m.incBusDroppedSendFailed();
    m.incBusDroppedQuarantined();
    m.incBusDrained();
    m.setBusQueueDepth(7, 4, 12);
    m.setPeerBusStats(&.{
        .{ .peer_id = "n2", .depth = 3, .oldest_queued_ms = 9, .dropped_queue_full = 1 },
    });

    try std.testing.expectEqual(@as(u64, 2), m.bus_enqueue_total.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1), m.bus_dropped_queue_full.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 7), m.bus_queue_depth.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1), m.bus_drained_total.load(.monotonic));

    const out = try m.toPrometheus(allocator);
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "zigmodu_cluster_bus_enqueue_total 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "zigmodu_cluster_bus_dropped_queue_full_total 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "zigmodu_cluster_bus_drained_total 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "zigmodu_cluster_bus_queue_depth_max 4") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "zigmodu_cluster_bus_oldest_queued_ms 12") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "zigmodu_cluster_bus_peer_queue_depth{peer=\"n2\"} 3") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "zigmodu_cluster_bus_peer_dropped_queue_full_total{peer=\"n2\"} 1") != null);

    m.incBusReliableAcked();
    m.addBusReliableRetry(2);
    m.addBusReliableExpired(1);
    m.setBusReliableInflight(3);
    const out2 = try m.toPrometheus(allocator);
    defer allocator.free(out2);
    try std.testing.expect(std.mem.indexOf(u8, out2, "zigmodu_cluster_bus_reliable_acked_total 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out2, "zigmodu_cluster_bus_reliable_retry_total 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, out2, "zigmodu_cluster_bus_reliable_expired_total 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out2, "zigmodu_cluster_bus_reliable_inflight 3") != null);

    m.incBusReliableDegradedPeerUnsupported();
    m.incBusReliableDegradedInflightFull();
    m.incBusReliableDegradedInflightFull();
    const out3 = try m.toPrometheus(allocator);
    defer allocator.free(out3);
    try std.testing.expect(std.mem.indexOf(u8, out3, "zigmodu_cluster_bus_reliable_degraded_peer_unsupported_total 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out3, "zigmodu_cluster_bus_reliable_degraded_inflight_full_total 2") != null);

    m.setBusReliableDurableEnabled(true);
    m.addBusReliableDurableRecovered(4);
    m.incBusReliableDurableCompact();
    m.incBusReliableDurableCompact();
    const out4 = try m.toPrometheus(allocator);
    defer allocator.free(out4);
    try std.testing.expect(std.mem.indexOf(u8, out4, "zigmodu_cluster_bus_reliable_durable_enabled 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out4, "zigmodu_cluster_bus_reliable_durable_recovered_total 4") != null);
    try std.testing.expect(std.mem.indexOf(u8, out4, "zigmodu_cluster_bus_reliable_durable_compact_total 2") != null);
}

test "ClusterMetrics peer gauges select top-N by depth and report omitted" {
    const allocator = std.testing.allocator;
    var m = ClusterMetrics.init(allocator);

    var views: [36]ClusterMetrics.PeerBusStatView = undefined;
    var ids: [36][8]u8 = undefined;
    for (&views, 0..) |*v, i| {
        const written = std.fmt.bufPrint(&ids[i], "p{d}", .{i}) catch unreachable;
        v.* = .{
            .peer_id = written,
            .depth = i, // p35 deepest
            .oldest_queued_ms = 0,
            .dropped_queue_full = 0,
        };
    }
    m.setPeerBusStats(&views);
    try std.testing.expectEqual(@as(u64, 4), m.peer_bus_omitted.load(.monotonic)); // 36-32
    try std.testing.expectEqual(@as(usize, 32), m.peer_bus_len.load(.acquire));

    const out = try m.toPrometheus(allocator);
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "zigmodu_cluster_bus_peer_metrics_omitted 4") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "zigmodu_cluster_bus_peer_queue_depth{peer=\"p35\"} 35") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "zigmodu_cluster_bus_peer_queue_depth{peer=\"p0\"} 0") == null);
}

test "ClusterMetrics toPrometheus escapes peer labels and survives OOM without double-free" {
    const allocator = std.testing.allocator;
    var m = ClusterMetrics.init(allocator);
    m.setPeerBusStats(&.{
        .{ .peer_id = "bad\"peer\\\nline", .depth = 2, .oldest_queued_ms = 5, .dropped_queue_full = 1 },
    });

    const out = try m.toPrometheus(allocator);
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "peer=\"bad\\\"peer\\\\\\nline\"") != null);

    try std.testing.checkAllAllocationFailures(allocator, struct {
        fn run(a: std.mem.Allocator, metrics: *ClusterMetrics) !void {
            const s = try metrics.toPrometheus(a);
            a.free(s);
        }
    }.run, .{&m});
}
