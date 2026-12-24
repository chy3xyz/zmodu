//! One-shot cluster bootstrap — **the facade** for the distributed stack.
//!
//! Wires together PeerDiscovery → DistributedEventBus → ClusterMembership →
//! RaftElection and hands out the entry points an app needs, so nobody has to
//! assemble the parts (and forget to drive one of them) themselves:
//!
//!   `start()` / `stop()`   — bring the stack (and, with a `.transport`, its
//!                            inbound Raft listener) up and down
//!   `tick()`               — one step of *everything*: gossip/health, then the
//!                            read side, then `raft.tick()`
//!   `pick(key)`            — rendezvous routing over the healthy members
//!   `getView()`            — the refcounted read side, for what `pick` does not cover
//!   `healthJson(allocator)`— the cluster health report
//!   `get{EventBus,Membership,Raft,Metrics}()` — the raw handles
//!
//! Usage:
//!   var cluster = try ClusterBootstrap.init(allocator, io, .{
//!       .node_id = "node-1",
//!       .port = 9000,
//!       .peers = &.{"node-2@127.0.0.1:9001", "node-3@127.0.0.1:9002"},
//!   });
//!   defer cluster.deinit();
//!   try cluster.start();
//!   try cluster.tick();                                // your loop / a runtime timer
//!   const owner = cluster.pick("order-1") orelse return error.NoHealthyNode;

const std = @import("std");
const Time = @import("../Time.zig");
const netdial = @import("../netdial.zig");
const PeerDiscovery = @import("PeerDiscovery.zig").PeerDiscovery;
const NetworkTransport = @import("NetworkTransport.zig");
const RaftTransport = @import("RaftTransport.zig");
const ClusterMembership = @import("../ClusterMembership.zig").ClusterMembership;
const DistributedEventBus = @import("../DistributedEventBus.zig").DistributedEventBus;
const OutboundConfig = @import("../DistributedEventBus.zig").OutboundConfig;
const DeliveryMode = @import("../DistributedEventBus.zig").DeliveryMode;
const OverflowPolicy = @import("../eventbus/OutboundQueue.zig").OverflowPolicy;
const RaftElection = @import("RaftElection.zig").RaftElection;
const RaftState = @import("RaftElection.zig").RaftState;
const ElectionConfig = @import("RaftElection.zig").ElectionConfig;
const PeerKey = @import("RaftElection.zig").PeerKey;
const VoteRequest = @import("RaftElection.zig").VoteRequest;
const AppendEntriesRequest = @import("RaftElection.zig").AppendEntriesRequest;
const AppendEntriesResponse = @import("RaftElection.zig").AppendEntriesResponse;
const InstallSnapshotRequest = @import("RaftElection.zig").InstallSnapshotRequest;
const InstallSnapshotResponse = @import("RaftElection.zig").InstallSnapshotResponse;
const Snapshotter = @import("RaftElection.zig").Snapshotter;
const default_snapshot_chunk_bytes = @import("RaftElection.zig").default_snapshot_chunk_bytes;
const default_max_snapshot_bytes = @import("RaftElection.zig").default_max_snapshot_bytes;
const raft_recommended_snapshot_threshold_entries = @import("RaftElection.zig").recommended_snapshot_threshold_entries;
const ClusterMetrics = @import("ClusterMetrics.zig").ClusterMetrics;
const ClusterHealth = @import("ClusterHealth.zig");
const StreamFactory = @import("StreamFactory.zig").StreamFactory;
const stream_factory_plain = @import("StreamFactory.zig").plain;
const MembershipView = @import("../../cluster/MembershipView.zig").MembershipView;
const Member = @import("../../cluster/ClusterView.zig").Member;

/// Read-side view handed out by `getView()`. 16 members / 2 generations is the
/// documented 3–7 node sweet spot with headroom; bump it for bigger clusters.
pub const view_members = 16;
pub const view_generations = 2;
pub const View = MembershipView(view_members, view_generations);

pub const BootstrapConfig = struct {
    node_id: []const u8,
    /// The node's cluster port: the membership advertises it, and with a
    /// `.transport` the inbound Raft listener binds it (`start()`). Do not also
    /// hand it to `DistributedEventBus.start(port)`.
    port: u16 = 9000,
    /// Static peers, each `"<id>@<host>:<port>"` with the `@<id>` part
    /// **optional** at the parser level (`PeerDiscovery`):
    ///   `"node-b@127.0.0.1:9001"` → raft peer `node-b`, address `127.0.0.1:9001`
    ///   `"127.0.0.1:9001"`        → raft peer `127.0.0.1` (id falls back to host)
    ///
    /// A **multi-node** cluster (`raft_cluster_size > 1`) requires the id: Raft
    /// credits a ballot against `raft.peers[].id` while a node answers a vote with
    /// its own `node_id`, so a peer identified by its host can never be credited —
    /// the vote is dropped and the cluster never elects a leader. `start()` refuses
    /// that shape with `error.PeerIdRequired` rather than running dead.
    peers: []const []const u8 = &.{},
    raft_cluster_size: usize = 3,
    /// Bring your own Raft transport. The built-in one is a stub, so a multi-node
    /// cluster is **refused** unless this is set or the caller acknowledges with
    /// `allow_stub_raft_transport`. What a real transport must do is written out in
    /// `docs/reference/DISTRIBUTED.md`「真选主要什么」（出站发送 + 入站分发到
    /// `RaftElection.handleVoteRequest` / `handleVoteResponse` / `handleAppendEntries`
    /// 并在同一连接上回包）—— 出站由这个 vtable 提供，**入站由 `start()` 自己监听
    /// `port` 并分发**（`RaftTransport.handleConnection`），所以自带的传输只需要管发。
    transport: ?RaftElection.ElectionTransport = null,
    /// Leader election needs votes to actually travel, and the built-in Raft
    /// transport is a **stub** (see `start()`). So a cluster with
    /// `raft_cluster_size > 1` refuses to start unless this is set — which is the
    /// acknowledgement "this process runs membership + the read side only;
    /// elections happen elsewhere, or not at all". `raft_cluster_size <= 1`
    /// (single node) needs no acknowledgement.
    allow_stub_raft_transport: bool = false,
    /// 32-byte pre-shared key authenticating the cluster port. Source it from
    /// `security.SecretsManager` (env > file > vault); the framework deliberately
    /// does not read it for you. Required for a multi-node cluster with a real
    /// `.transport` — see the gate in `start()` — **unless** per-node keys below
    /// are configured instead.
    ///
    /// A shared key authenticates the frame but binds no identity: any holder of
    /// it can appear as any node. `own_key` / `peer_keys` close that (A-1); when
    /// either is set the shared key is ignored on this port (`RaftTransport.zig`
    /// §A-1 — a fallback would re-open the impersonation hole).
    cluster_secret: ?[32]u8 = null,
    /// A-1 per-node identity: this node's own signing key (frames it sends are
    /// keyed with it; peers verify them against the `peer_keys` entry for this
    /// node's id). Forwarded to `ElectionConfig.own_key` — and, when no
    /// `cluster_secret` is set, also to the event bus (`setOwnKey`), so the
    /// stronger scheme does not leave the event port bare. Every node of a
    /// per-node cluster sets its own; a node without one refuses to serve or
    /// send rather than drift onto the unauthenticated wire.
    own_key: ?[32]u8 = null,
    /// A-1 per-node identity: one entry per *other* node — `id` is the Raft node
    /// id (the same string `peers` declares), `key` that node's own key. This is
    /// a symmetric pre-shared-key scheme, so the "peer key" for node B is the
    /// same secret B sets as its `own_key`. Forwarded to
    /// `ElectionConfig.peer_keys` (which deep-copies) — and, when no
    /// `cluster_secret` is set, also to the event bus (`setPeerKey` per entry).
    /// Setting either this or `own_key` switches the port to per-node mode and
    /// satisfies the `ClusterAuthRequired` gate in `start()`.
    peer_keys: []const PeerKey = &.{},
    /// Loud acknowledgement that a multi-node cluster runs **unauthenticated**.
    /// Same idiom as `allow_stub_raft_transport`: refuse unless set.
    allow_unauthenticated_cluster: bool = false,
    /// When false, a multi-node cluster with a real transport may not authenticate
    /// with **only** `cluster_secret` (shared MAC — any holder can appear as any
    /// peer). Production should set this false and supply `own_key` /
    /// `peer_keys` (A-1). Default true keeps shared-secret deployments that
    /// already ship. Same loud-ack idiom as `allow_unauthenticated_cluster`.
    allow_shared_cluster_secret: bool = true,
    /// §7 log compaction, automatic trigger on every role — forwarded to
    /// `ElectionConfig.snapshot_threshold_entries`. `0` (the default) keeps the
    /// pre-feature behaviour: the log grows until the app calls
    /// `getRaft().?.compactLog(...)` itself. Production should set
    /// `recommended_snapshot_threshold_entries` (or call
    /// `withRecommendedLogCompaction`) so the log cannot grow without bound.
    snapshot_threshold_entries: usize = 0,
    /// Where snapshot bytes come from when the threshold fires — forwarded to
    /// `ElectionConfig.snapshotter`. When null the framework stores a
    /// **placeholder** (a parseable debug summary of the compacted range); the
    /// application state machine is the app's, so restoring application state
    /// from a snapshot is the app's job (`raft.snapshot_data` is the store
    /// either way).
    snapshotter: ?Snapshotter = null,
    snapshotter_ctx: ?*anyopaque = null,
    /// Per-frame payload cap for InstallSnapshot chunks — forwarded to
    /// `ElectionConfig.snapshot_chunk_bytes`.
    snapshot_chunk_bytes: usize = default_snapshot_chunk_bytes,
    /// Total-bytes cap on one InstallSnapshot accumulation — forwarded to
    /// `ElectionConfig.max_snapshot_bytes` (`0` disables the bound). A
    /// misbehaving leader can otherwise grow a follower's `pending_snapshot`
    /// without limit.
    max_snapshot_bytes: usize = default_max_snapshot_bytes,
    /// Per-peer bus outbox (#11 / 1.1). Default `queue_capacity = 0` keeps sync
    /// fan-out. Forwarded via `DistributedEventBus.setOutboundConfig` before the
    /// bus listens.
    outbound: OutboundConfig = .{},
    /// #13a: how often `tick()` re-resolves every `AddressBook` host (0 = off).
    /// Suggested production value: `5000`. Dial paths already re-resolve on
    /// connect failure; this catches silent IP churn before the next failed dial.
    rediscover_every_ms: u32 = 0,
    /// #13b: DNS SRV zone for peer discovery (null = off). Merged with `peers`
    /// at `start()` via `PeerDiscovery.resolveWithIo`. Id = first label of the
    /// SRV target; host = full target hostname.
    srv_domain: ?[]const u8 = null,
    /// Service+proto labels for SRV (default `_zigmodu._tcp.<srv_domain>`).
    srv_service: []const u8 = "_zigmodu._tcp",
    /// Nameserver for the UDP SRV query (IPv4 literal or hostname).
    srv_nameserver: []const u8 = "127.0.0.1",
    srv_nameserver_port: u16 = 53,
    srv_timeout_ms: u32 = 2000,
    /// #13c: each `tick()` reconciles the event-bus peer set with the membership
    /// view (connect missing, disconnect departed, reconnect on address change).
    /// Default **false** — static dials / tests are unchanged; zim production
    /// turns this on with `rediscover_every_ms`.
    auto_mesh_bus: bool = false,
    /// #12 stream wrap (default identity). Forwarded to the event bus and the
    /// Raft inbound `ClusterServer`. Outbound Raft dials from an app-supplied
    /// `TransportImpl` need `impl.setStreamFactory` separately.
    stream_factory: StreamFactory = stream_factory_plain,
    /// Loud ack that a multi-node cluster may dial non-loopback peers in
    /// plaintext (no TLS / sidecar assumed). Default **true** keeps VPC-plain
    /// deployments; set false in production when the edge policy forbids it
    /// (pair with sidecar mTLS). Same idiom as `allow_unauthenticated_cluster`.
    allow_plaintext_cluster: bool = true,

    /// Suggested production value for `snapshot_threshold_entries`. The field
    /// default stays `0` (off) so existing clusters do not suddenly compact;
    /// call sites that want the production shape set this explicitly (or via
    /// `withRecommendedLogCompaction`).
    pub const recommended_snapshot_threshold_entries: usize =
        raft_recommended_snapshot_threshold_entries;

    /// Copy of `self` with `snapshot_threshold_entries` set to
    /// `recommended_snapshot_threshold_entries`. Opt-in; the struct default
    /// remains `0`.
    pub fn withRecommendedLogCompaction(self: BootstrapConfig) BootstrapConfig {
        var c = self;
        c.snapshot_threshold_entries = recommended_snapshot_threshold_entries;
        return c;
    }
};

/// Build `BootstrapConfig` from `zmodu.app_settings.ClusterBootstrapView` (or any
/// duck-typed struct with the same fields) plus `peers` / A-1 `peer_keys`.
/// `transport` and SRV nameserver knobs stay at defaults — set them after.
/// `bus_connect_timeout_ms` on the view is app-side dial policy (not a Bootstrap field).
pub fn bootstrapConfigFromApp(
    view: anytype,
    peers: []const []const u8,
    peer_keys: []const PeerKey,
) BootstrapConfig {
    const overflow: OverflowPolicy = blk: {
        const tag = @tagName(view.outbound_overflow);
        if (std.mem.eql(u8, tag, "drop_newest")) break :blk .drop_newest;
        if (std.mem.eql(u8, tag, "disconnect")) break :blk .disconnect;
        break :blk .drop_oldest;
    };
    const delivery: DeliveryMode = blk: {
        if (@hasField(@TypeOf(view), "outbound_delivery")) {
            const tag = @tagName(view.outbound_delivery);
            if (std.mem.eql(u8, tag, "at_least_once")) break :blk .at_least_once;
        }
        break :blk .at_most_once;
    };
    return .{
        .node_id = view.node_id,
        .port = view.port,
        .peers = peers,
        .raft_cluster_size = view.raft_cluster_size,
        .cluster_secret = view.cluster_secret,
        .own_key = view.own_key,
        .peer_keys = peer_keys,
        .allow_shared_cluster_secret = view.allow_shared_cluster_secret,
        .allow_unauthenticated_cluster = view.allow_unauthenticated_cluster,
        .allow_plaintext_cluster = if (@hasField(@TypeOf(view), "allow_plaintext_cluster"))
            view.allow_plaintext_cluster
        else
            true,
        .snapshot_threshold_entries = view.snapshot_threshold_entries,
        .outbound = .{
            .queue_capacity = view.outbound_queue_capacity,
            .drain_batch = view.outbound_drain_batch,
            .overflow = overflow,
            .delivery = delivery,
            .ack_timeout_ms = if (@hasField(@TypeOf(view), "outbound_ack_timeout_ms"))
                view.outbound_ack_timeout_ms
            else
                1_000,
            .max_inflight = if (@hasField(@TypeOf(view), "outbound_max_inflight"))
                view.outbound_max_inflight
            else
                64,
            .max_retries = if (@hasField(@TypeOf(view), "outbound_max_retries"))
                view.outbound_max_retries
            else
                8,
            .durable_inflight_path = blk: {
                if (@hasField(@TypeOf(view), "outbound_durable_inflight_path")) {
                    const p = view.outbound_durable_inflight_path;
                    if (p.len > 0) break :blk p;
                }
                break :blk null;
            },
        },
        .rediscover_every_ms = view.rediscover_every_ms,
        .srv_domain = if (view.srv_domain.len == 0) null else view.srv_domain,
        .auto_mesh_bus = view.auto_mesh_bus,
    };
}

pub const ClusterBootstrap = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    io: std.Io,
    config: BootstrapConfig,

    bus: ?*DistributedEventBus = null,
    membership: ?*ClusterMembership = null,
    raft: ?*RaftElection = null,
    /// The vtable handed to `RaftElection` (the app's `.transport`, or the stub).
    /// It lives here because the raft keeps a **pointer** to it — see `start()`.
    election_transport: RaftElection.ElectionTransport = undefined,
    metrics: ClusterMetrics,
    /// Accepts inbound Raft RPCs on `config.port` — only when a `.transport` was
    /// supplied (see `start()`); the accept loop runs on `inbound_thread`, one
    /// handler fiber per connection, and each of those is handed `self` as the
    /// handler context (a `threadlocal` owner cannot work once handlers run off
    /// the accept thread).
    server: NetworkTransport.ClusterServer,
    inbound_thread: ?std.Thread = null,
    /// peer id → `host:port`, filled from `config.peers` in `start()`: the inbound
    /// dispatch resolves a granted vote's candidate through it.
    addresses: RaftTransport.AddressBook,
    /// Read side fed by `tick()`. Request paths use it instead of the
    /// membership hash map (`acquire`/`pick`, see `cluster/MembershipView.zig`).
    view: View,
    /// Monotonic ms of the last `addresses.rediscover` (#13a); 0 = never.
    last_rediscover_ms: i64 = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: BootstrapConfig) !Self {
        return .{
            .allocator = allocator,
            .io = io,
            .config = config,
            .metrics = ClusterMetrics.init(allocator),
            .server = NetworkTransport.ClusterServer.init(allocator, io, config.port),
            .addresses = RaftTransport.AddressBook.init(allocator),
            .view = View.init(allocator),
        };
    }

    pub fn deinit(self: *Self) void {
        self.stop();
        self.view.deinit();
        self.addresses.deinit();
        self.* = undefined;
    }

    /// Start all cluster services.
    pub fn start(self: *Self) !void {
        // 1. Discover peers (static + optional DNS SRV #13b)
        var disco = PeerDiscovery.init(self.allocator, .{
            .static_peers = self.config.peers,
            .local_port = self.config.port,
            .srv_domain = self.config.srv_domain,
            .srv_service = self.config.srv_service,
            .srv_nameserver = self.config.srv_nameserver,
            .srv_nameserver_port = self.config.srv_nameserver_port,
            .srv_timeout_ms = self.config.srv_timeout_ms,
        });
        // Order matters: `deinit()` poisons the struct (`self.* = undefined`), and
        // `deinitResolved` reads `self.allocator` — so it must run *before* it.
        // Deferred first = runs last (LIFO).
        defer disco.deinit();
        const peers = try disco.resolveWithIo(self.io);
        defer disco.deinitResolved(peers);
        self.metrics.addResolveFailures(disco.srv_resolve_failures);
        self.metrics.setNodeCount(1 + peers.len);

        // #12 plaintext gate: multi-node + non-loopback peer + no loud ack.
        if (!self.config.allow_plaintext_cluster and self.config.raft_cluster_size > 1) {
            for (peers) |p| {
                if (!hostIsLoopback(p.host)) {
                    std.log.warn(
                        "[ClusterBootstrap] refusing to start node {s}: peer {s}:{d} is not loopback and " ++
                            "`allow_plaintext_cluster` is false (cluster sockets stay plaintext until a " ++
                            "StreamFactory TLS impl or sidecar mTLS is in place). Acknowledge with " ++
                            "`.allow_plaintext_cluster = true`, or keep peers on loopback / deploy the sidecar.",
                        .{ self.config.node_id, p.host, p.port },
                    );
                    return error.PlaintextClusterForbidden;
                }
            }
        }

        // 2. Create event bus (node communication backbone)
        const bus = try self.allocator.create(DistributedEventBus);
        {
            errdefer self.allocator.destroy(bus);
            bus.* = try DistributedEventBus.init(self.allocator, self.io, self.config.node_id);
        }
        self.bus = bus;
        bus.setMetrics(&self.metrics);
        bus.setStreamFactory(self.config.stream_factory);
        self.server.setStreamFactory(self.config.stream_factory);
        try bus.setOutboundConfig(self.config.outbound);
        // The bus is its own inbound surface — its own listener, its own wire
        // format (`docs/reference/DISTRIBUTED.md`) — so the
        // same key has to reach it: an authenticated Raft port next to an
        // unauthenticated event port would leave the audit item open. There is
        // **one** secret source here (`config.cluster_secret`, the one the gate
        // above judged), never a second one.
        if (self.config.cluster_secret) |key| bus.setClusterSecret(key);
        // Always forward A-1 material when present. Skipping it whenever
        // `cluster_secret` was set left the bus with authEnabled but no
        // `own_key`/`peer_keys` — inbound refused, outbound `PeerKeyMissing`
        // (issue #5). `setClusterSecret` also derives per-node keys from the
        // secret so the shared-only path works; explicit keys below override.
        if (self.config.own_key) |key| bus.setOwnKey(key);
        for (self.config.peer_keys) |pk| try bus.setPeerKey(pk.id, pk.key);

        // 3. Create cluster membership (gossip + health)
        const addr = try std.Io.net.IpAddress.parseIp4("0.0.0.0", self.config.port);
        const member = try self.allocator.create(ClusterMembership);
        {
            errdefer self.allocator.destroy(member);
            member.* = try ClusterMembership.init(self.allocator, self.io, self.config.node_id, addr, bus);
        }
        self.membership = member;
        try member.start(.{});

        // 4. Create RaftElection (leader election)
        //
        // `config.transport` may be supplied by the app (a real network transport).
        // Without one we fall back to a **stub**: `sendVoteRequest` is a no-op and
        // `sendAppendEntries` always fails, so a multi-node election cannot make
        // progress. Refuse loudly rather than elect a "leader" no peer ever voted
        // for — a single-node cluster has nothing to elect, and a process that only
        // wants membership + the read side acknowledges with
        // `.allow_stub_raft_transport = true`.
        if (self.config.transport == null and self.config.raft_cluster_size > 1 and !self.config.allow_stub_raft_transport) {
            // `warn`, not `err`: the returned error is the loud part, and the test
            // harness treats an `err`-level log as a failure by itself.
            std.log.warn(
                "[ClusterBootstrap] refusing to start node {s}: raft_cluster_size={d} but no Raft transport was supplied " ++
                    "and the built-in one is a stub (votes go nowhere). Pass `.transport`, or acknowledge with " ++
                    "`.allow_stub_raft_transport = true` to run membership + read side only.",
                .{ self.config.node_id, self.config.raft_cluster_size },
            );
            return error.RaftTransportUnavailable;
        }
        // The other half of the same honesty, one level up: a multi-node cluster
        // with a real transport but no pre-shared key runs the cluster port
        // **unauthenticated** — TCP-reachable means cluster member
        // (`docs/reference/DISTRIBUTED.md`: anyone who can connect can win a
        // vote, forge a leader, or clear the log). Refuse unless the app either
        // supplies a key or says so out loud. `raft_cluster_size <= 1` needs no
        // key: there is no peer to talk to. A-1 per-node credentials
        // (`own_key` / `peer_keys`) satisfy this gate just as `cluster_secret`
        // does — they are the stronger scheme, not an exemption from it.
        if (self.config.transport != null and self.config.raft_cluster_size > 1 and
            self.config.cluster_secret == null and self.config.own_key == null and
            self.config.peer_keys.len == 0 and !self.config.allow_unauthenticated_cluster)
        {
            // `warn`, not `err`: the returned error is the loud part, and the test
            // harness treats an `err`-level log as a failure by itself.
            std.log.warn(
                "[ClusterBootstrap] refusing to start node {s}: raft_cluster_size={d} with a real transport but no " ++
                    "`cluster_secret` and no per-node `own_key`/`peer_keys`, so every frame on the cluster port would be " ++
                    "unauthenticated. Set `cluster_secret` (or the A-1 per-node keys) from SecretsManager, or acknowledge " ++
                    "with `.allow_unauthenticated_cluster = true`.",
                .{ self.config.node_id, self.config.raft_cluster_size },
            );
            return error.ClusterAuthRequired;
        }
        // Stronger honesty for A-1: a shared `cluster_secret` authenticates
        // frames but binds no identity — any holder can appear as any peer.
        // Production must opt into that weaker shape (default true keeps the
        // shared-secret deployments that already ship). Per-node credentials
        // (`own_key` / `peer_keys`) satisfy this gate; when both are set the
        // transport already prefers per-node and ignores the shared key.
        {
            const has_per_node = self.config.own_key != null or self.config.peer_keys.len > 0;
            if (self.config.transport != null and self.config.raft_cluster_size > 1 and
                self.config.cluster_secret != null and !has_per_node and
                !self.config.allow_shared_cluster_secret)
            {
                std.log.warn(
                    "[ClusterBootstrap] refusing to start node {s}: raft_cluster_size={d} authenticates with only " ++
                        "`cluster_secret` (shared MAC — any key holder can impersonate any peer). Supply A-1 " ++
                        "`own_key`/`peer_keys`, or acknowledge with `.allow_shared_cluster_secret = true`.",
                    .{ self.config.node_id, self.config.raft_cluster_size },
                );
                return error.SharedClusterSecretForbidden;
            }
        }
        // The third thing a multi-node cluster cannot infer: **who its peers are**.
        // Raft counts a granted ballot against `self.peers[].id` (`peerId` in
        // `RaftElection.zig`), while a node answers a vote with its own `node_id`
        // (`RaftTransport.zig`: `encodeVoteResponse(..., raft.local_id)`). A peer
        // added under its host string therefore never matches: `peerId` returns
        // null, the vote is dropped, `quorumSize()` is never reached and the
        // cluster runs forever without a leader — the address book keyed by host
        // drops the relayed vote response for the same reason
        // (`docs/reference/DISTRIBUTED.md`). Such a cluster is **already** a
        // dead one, so refusing it is not a regression: it turns a silent
        // no-leader-ever into a startup error. `PeerDiscovery.resolve` reports
        // "no `@id` was given" as `id == host`; a single node
        // (`raft_cluster_size <= 1`) has no ballot to reject.
        if (self.config.raft_cluster_size > 1) {
            for (peers) |p| {
                if (!std.mem.eql(u8, p.id, p.host)) continue;
                // `warn`, not `err`: the returned error is the loud part, and the test
                // harness treats an `err`-level log as a failure by itself.
                std.log.warn(
                    "[ClusterBootstrap] refusing to start node {s}: peer {s}:{d} declares no id (`id` fell back to its host " ++
                        "string), and Raft credits a vote only against `raft.peers[].id` — the peer's ballots would be dropped " ++
                        "and this cluster would never elect a leader. Write that peer as `\"<node_id>@{s}:{d}\"` in `.peers`.",
                    .{ self.config.node_id, p.host, p.port, p.host, p.port },
                );
                return error.PeerIdRequired;
            }
        }
        const election_cfg = ElectionConfig{
            .cluster_secret = self.config.cluster_secret,
            .own_key = self.config.own_key,
            .peer_keys = self.config.peer_keys,
            .snapshot_threshold_entries = self.config.snapshot_threshold_entries,
            .snapshot_chunk_bytes = self.config.snapshot_chunk_bytes,
            .max_snapshot_bytes = self.config.max_snapshot_bytes,
            .snapshotter = self.config.snapshotter,
            .snapshotter_ctx = self.config.snapshotter_ctx,
        };
        const S = struct {
            var transport_impl: ?struct {
                sendVoteRequest: *const fn (?[]const u8, []const u8, VoteRequest) void,
                sendAppendEntries: *const fn (?[]const u8, []const u8, AppendEntriesRequest) AppendEntriesResponse,
                sendInstallSnapshot: *const fn (?[]const u8, []const u8, InstallSnapshotRequest) InstallSnapshotResponse,
            } = null;
        };
        if (S.transport_impl == null) {
            S.transport_impl = .{
                .sendVoteRequest = struct {
                    fn f(_: ?[]const u8, _: []const u8, _: VoteRequest) void {}
                }.f,
                .sendAppendEntries = struct {
                    fn f(_: ?[]const u8, _: []const u8, _: AppendEntriesRequest) AppendEntriesResponse {
                        return AppendEntriesResponse{ .term = 0, .success = false, .match_index = 0 };
                    }
                }.f,
                // The stub's snapshot half, same "lost message" answer as the
                // AppendEntries stub's `success = false`.
                .sendInstallSnapshot = struct {
                    fn f(_: ?[]const u8, _: []const u8, _: InstallSnapshotRequest) InstallSnapshotResponse {
                        return InstallSnapshotResponse{ .term = 0 };
                    }
                }.f,
            };
        }
        const stub_transport: RaftElection.ElectionTransport = @ptrCast(@alignCast(@constCast(&S.transport_impl.?)));
        // Stored in a field, not a local: `RaftElection` keeps a pointer to it, and
        // a `start()` local dies with the stack frame — the first election would
        // then jump through a dead function pointer.
        self.election_transport = self.config.transport orelse stub_transport;
        const raft = try self.allocator.create(RaftElection);
        {
            errdefer self.allocator.destroy(raft);
            raft.* = try RaftElection.init(self.allocator, self.config.node_id, &.{}, election_cfg, &self.election_transport);
        }
        self.raft = raft;
        raft.setMetrics(&self.metrics);

        // Add peers to Raft **by id** — that is the name their ballots are counted
        // under (a peer answers a vote with its `node_id`, so `addPeer(p.host)`
        // here would drop every vote it sends; see the id gate above). The address
        // book stays keyed by the same id but carries the `host:port` it is
        // reachable at, which is what the inbound relay needs to turn a vote
        // response's candidate back into a dialable endpoint — identity and
        // address are deliberately two facts.
        for (peers) |p| {
            try raft.addPeer(p.id);
            try self.addresses.add(p.id, p.host, p.port);
        }

        // 5. Inbound Raft RPCs: with a real transport the peers' votes and
        //    AppendEntries arrive here, and `RaftTransport.handleConnection`
        //    dispatches them into this node's raft (and answers on the same
        //    connection). Without one there is nothing to answer — the outbound
        //    half is a stub — so the behaviour is exactly as before.
        if (self.config.transport != null) {
            self.inbound_thread = try std.Thread.spawn(.{}, runInbound, .{self});
            // `ClusterServer.start` flips `running` right after a successful
            // listen; a taken port has to fail the boot rather than leave the
            // cluster's votes unanswered while the node pretends to be up.
            var spins: usize = 0;
            while (!self.server.running.load(.monotonic) and spins < 2000) : (spins += 1) {
                std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(1), .awake) catch |err| {
                    std.log.debug("[ClusterBootstrap] inbound listen wait ({})", .{err});
                };
            }
            if (!self.server.running.load(.monotonic)) {
                self.inbound_thread.?.join();
                self.inbound_thread = null;
                std.log.warn("[ClusterBootstrap] node {s}: cannot listen for Raft RPCs on port {d}", .{
                    self.config.node_id, self.config.port,
                });
                return error.RaftInboundListenFailed;
            }
            std.log.info("[ClusterBootstrap] node {s}: inbound Raft RPCs on port {d}", .{
                self.config.node_id, self.config.port,
            });
        }

        // 6. Leader change callback: member.onLeaderChange(callback) already available

        std.log.info("[ClusterBootstrap] Node {s} started on port {d} with {d} peers", .{
            self.config.node_id, self.config.port, peers.len,
        });
    }

    /// Tear the stack down. Idempotent: terminal cleanup hangs off `deinit()`, and
    /// an explicit `stop()` before it must not reach into torn-down memory.
    pub fn stop(self: *Self) void {
        // First: the accept loop **and its handler fibers** hold `self.raft` and
        // `&self.addresses`, so both have to be gone before either is destroyed.
        // `server.stop()` waits for the fibers (and the accept loop cannot hand
        // it another one after that); the join below reaps the accept thread.
        if (self.inbound_thread) |thread| {
            self.inbound_thread = null;
            const was_running = self.server.running.load(.monotonic);
            self.server.stop();
            // The loop is blocked in `accept`, which a closed listener does not
            // reliably wake — a connection nobody serves is what does (the same
            // trick `RaftTransport.InboundServer` uses).
            if (was_running) wakeAccept(self.io, self.config.port);
            thread.join();
        }
        if (self.membership) |m| {
            m.deinit();
            self.allocator.destroy(m);
            self.membership = null;
        }
        if (self.bus) |b| {
            b.deinit();
            self.allocator.destroy(b);
            self.bus = null;
        }
        if (self.raft) |r| {
            r.deinit();
            self.allocator.destroy(r);
            self.raft = null;
        }
        // `stop()`, not `deinit()`: `deinit` poisons the struct, and a second
        // `stop()` would then read undefined memory (and close a garbage fd).
        self.server.stop();
    }

    /// Accept loop for inbound Raft RPCs. One RPC per connection, matching the
    /// outbound side, which dials per call. Blocks until `stop()`.
    ///
    /// The dispatch runs on this thread while the app's own `tick()` drives the
    /// same `RaftElection`; the serialization is the raft's own lock
    /// (`RaftElection.RaftLock`), not anything the facade arranges — see
    /// `RaftTransport.handleConnection`.
    fn runInbound(self: *Self) void {
        self.server.start(&onInboundConnection, self) catch |err| {
            std.log.debug("[ClusterBootstrap] inbound Raft server on port {d} exited ({})", .{ self.config.port, err });
        };
    }

    fn onInboundConnection(context: ?*anyopaque, conn: NetworkTransport.ClusterConnection) void {
        var owned = conn;
        defer owned.deinit();
        const ctx = context orelse {
            std.log.debug("[ClusterBootstrap] inbound connection with no server context", .{});
            return;
        };
        const self: *Self = @ptrCast(@alignCast(ctx));
        const raft = self.raft orelse return;
        RaftTransport.handleConnection(raft, &self.addresses, &owned);
    }

    /// The config this node was booted with — read-only entry point for the
    /// facades that report on it (e.g. `ClusterHealth.healthJson`).
    pub fn getConfig(self: *const Self) *const BootstrapConfig {
        return &self.config;
    }

    pub fn getMetrics(self: *Self) *ClusterMetrics {
        return &self.metrics;
    }
    pub fn getEventBus(self: *Self) ?*DistributedEventBus {
        return self.bus;
    }
    pub fn getMembership(self: *Self) ?*ClusterMembership {
        return self.membership;
    }
    /// The raw `RaftElection` — **an unsynchronized pointer, and it stays one**.
    ///
    /// A `*RaftElection` cannot be made safe by giving this accessor a lock:
    /// whatever the caller does *after* it returns is what raises the data race,
    /// so a lock here would suggest a guarantee it does not give. The contract
    /// is therefore explicit:
    ///
    ///   * one **driver thread per raft**. `tick()` and the `handle*` RPCs each
    ///     serialize themselves (`RaftElection.lock`), but a *caller* that drives
    ///     this raft from a thread other than the one `ClusterBootstrap.tick()`
    ///     runs on is responsible for that — either drive it from the same thread
    ///     (the wiring this facade assumes), or hold `raft.lock` around the whole
    ///     sequence you need to be atomic.
    ///   * **reads are the same rule.** The accessors take the raft's lock, so a
    ///     read cannot come back torn; a *sequence* of reads (or reading a
    ///     returned borrow like `getLogEntry().command` / `getLeader()` after
    ///     another call) is not covered.
    ///   * the raft is owned by this bootstrap: `stop()` destroys it, so nothing
    ///     may use the pointer afterwards, and `deinit()` is not synchronized.
    ///
    /// In short: use `tick()`/`pick()`/`getView()`/`healthJson()` from a request
    /// path, and treat this pointer as reachable only from the thread that drives
    /// the cluster.
    pub fn getRaft(self: *Self) ?*RaftElection {
        return self.raft;
    }

    // ── A-3: runtime key rotation & revocation ──────────────────────────────
    //
    // One call reaches **both** cluster planes: the event bus
    // (`DistributedEventBus`, long-lived connections) and the raft
    // (`RaftElection`, one short connection per RPC). A plane that does not
    // exist (node not started, or no raft) is skipped. `SecretsManager` stays
    // the source of truth — these are the operational hooks a secrets watcher
    // calls when a key changes; the three-phase rotation sequence is in
    // `docs/reference/DISTRIBUTED.md`「密钥轮换与撤销」. None of them changes the wire
    // format.

    /// Swap this node's own signing key on both planes. Frames signed after
    /// the call use `new_key`; peers accept it once their window for this node
    /// covers it (their `rotatePeerKey(this, new_key)` came first).
    pub fn rotateOwnKey(self: *Self, new_key: [32]u8) void {
        if (self.bus) |bus| bus.rotateOwnKey(new_key);
        if (self.raft) |raft| raft.rotateOwnKey(new_key);
    }

    /// Rotate a peer's credential on both planes: `new_key` is current, the old
    /// current stays acceptable as the window's `previous` until
    /// `setPeerKey` / `dropPreviousPeerKey` closes it.
    pub fn rotatePeerKey(self: *Self, peer_id: []const u8, new_key: [32]u8) !void {
        if (self.bus) |bus| try bus.rotatePeerKey(peer_id, new_key);
        if (self.raft) |raft| try raft.rotatePeerKey(peer_id, new_key);
    }

    /// Overwrite a peer's credential on both planes and close any open
    /// rotation window — phase ③ of the rotation sequence.
    pub fn setPeerKey(self: *Self, peer_id: []const u8, key: [32]u8) !void {
        if (self.bus) |bus| try bus.setPeerKey(peer_id, key);
        if (self.raft) |raft| try raft.setPeerKey(peer_id, key);
    }

    /// Close a peer's rotation window on both planes without touching the
    /// current key. True when the entry existed on at least one plane.
    pub fn dropPreviousPeerKey(self: *Self, peer_id: []const u8) bool {
        var found = false;
        if (self.bus) |bus| found = bus.dropPreviousPeerKey(peer_id) or found;
        if (self.raft) |raft| found = raft.dropPreviousPeerKey(peer_id) or found;
        return found;
    }

    /// Revoke a peer's credential on both planes. The bus half
    /// (`DistributedEventBus.removePeerKey`) also closes every connection bound
    /// to that id; the raft half (`RaftElection.revokePeerKey`) makes its
    /// frames and RPCs fail closed from the next one on. True when the entry
    /// existed on at least one plane.
    pub fn revokePeerKey(self: *Self, peer_id: []const u8) error{OutOfMemory}!bool {
        var found = false;
        if (self.bus) |bus| found = bus.removePeerKey(peer_id) or found;
        if (self.raft) |raft| found = (try raft.revokePeerKey(peer_id)) or found;
        return found;
    }

    /// The read side: refcounted membership snapshots + rendezvous routing.
    /// Request paths use `getView().acquire()/.release()` (or `.pick(key)`);
    /// they must not read the membership map.
    pub fn getView(self: *Self) *View {
        return &self.view;
    }

    /// Read-side routing for a request path: rendezvous over the *healthy*
    /// members (forwarded from the view). The same key keeps landing on the same
    /// member until membership changes — and a member that is merely suspect is
    /// not a candidate.
    pub fn pick(self: *Self, key: []const u8) ?Member {
        return self.view.pick(key);
    }

    /// The cluster health report as JSON (`ClusterHealth.healthJson`). The caller
    /// owns the returned string — serve it from a `/cluster/health` route or a
    /// metrics scrape hook.
    pub fn healthJson(self: *Self, allocator: std.mem.Allocator) ![]const u8 {
        return ClusterHealth.healthJson(allocator, self);
    }

    /// Advance the cluster one step: one gossip/health pass, then refresh the
    /// read side, then one Raft step. **Nothing calls this for you** — both the
    /// membership loop (`ClusterMembership.runOnce`) and the Raft loop
    /// (`RaftElection.tick`) are externally driven by design, so drive it from
    /// your own loop or a runtime timer:
    ///
    /// ```zig
    /// _ = try worker.after(1000, .tick);   // runtime timer → Worker.handle → cluster.tick()
    /// ```
    ///
    /// `error.ReadersBusy` is not a failure: a request path was mid-read, so the
    /// view keeps its previous generation and the next tick publishes again.
    ///
    /// The Raft step is what starts elections and sends heartbeats; without a
    /// `.transport` the built-in one is a stub, so it changes local state only.
    ///
    /// No lock is taken here: with a `.transport`, `start()` has an accept thread
    /// dispatching peers' RPCs into the same `RaftElection`, and both sides are
    /// serialized by the raft's own lock (`raft.tick()` takes it around the
    /// decide/apply phases — the outbound IO between them runs unlocked — as
    /// does every `handle*` the inbound dispatch calls — see
    /// `RaftElection.RaftLock` and `RaftTransport.handleConnection`).
    pub fn tick(self: *Self) !void {
        const member = self.membership orelse return;
        try member.runOnce();
        self.view.sync(member) catch |err| switch (err) {
            error.ReadersBusy => {},
            else => return err,
        };
        if (self.raft) |raft| try raft.tick();
        self.maybeRediscover();
        self.maybeAutoMeshBus();
    }

    /// #13a: periodic DNS refresh of the Raft address book when
    /// `rediscover_every_ms > 0`.
    fn maybeRediscover(self: *Self) void {
        const every = self.config.rediscover_every_ms;
        if (every == 0) return;
        if (self.addresses.entries.count() == 0) return;
        const now = Time.monotonicNowMilliseconds();
        if (self.last_rediscover_ms != 0 and now - self.last_rediscover_ms < every) return;
        self.last_rediscover_ms = now;
        const stats = self.addresses.rediscover(self.io);
        self.metrics.addResolveFailures(stats.failures);
        self.metrics.addResolveChanged(stats.changed);
        if (stats.changed > 0) {
            std.log.info(
                "[ClusterBootstrap] rediscover: {d}/{d} peer address(es) changed ({d} resolve failure(s))",
                .{ stats.changed, stats.checked, stats.failures },
            );
        }
    }

    /// #13c: copy the membership view then reconcile the event bus (blocking
    /// dials happen **after** `view.release` so readers are not held).
    fn maybeAutoMeshBus(self: *Self) void {
        if (!self.config.auto_mesh_bus) return;
        const bus = self.bus orelse return;

        var id_bufs: [view_members][64]u8 = undefined;
        var addr_bufs: [view_members][64]u8 = undefined;
        var members: [view_members]Member = undefined;
        var n: usize = 0;
        {
            const snap = self.view.acquire();
            defer self.view.release(snap);
            for (snap.members) |m| {
                if (n >= view_members) break;
                if (m.id.len == 0 or m.id.len >= id_bufs[0].len) continue;
                if (m.address.len >= addr_bufs[0].len) continue;
                @memcpy(id_bufs[n][0..m.id.len], m.id);
                @memcpy(addr_bufs[n][0..m.address.len], m.address);
                members[n] = .{
                    .id = id_bufs[n][0..m.id.len],
                    .address = addr_bufs[n][0..m.address.len],
                    .healthy = m.healthy,
                };
                n += 1;
            }
        }
        syncEventBusMesh(self.allocator, self.io, bus, self.config.node_id, members[0..n], &self.metrics);
    }
};

fn hostIsLoopback(host: []const u8) bool {
    return std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "localhost") or
        std.mem.eql(u8, host, "::1") or
        std.mem.eql(u8, host, "0.0.0.0");
}

/// Parse `host:port` (last colon). IPv6 literals without brackets are not supported.
pub fn parseHostPort(spec: []const u8) ?struct { host: []const u8, port: u16 } {
    const colon = std.mem.lastIndexOfScalar(u8, spec, ':') orelse return null;
    if (colon == 0 or colon + 1 >= spec.len) return null;
    const port = std.fmt.parseInt(u16, spec[colon + 1 ..], 10) catch return null;
    return .{ .host = spec[0..colon], .port = port };
}

fn memberIdPresent(members: []const Member, id: []const u8) bool {
    for (members) |m| {
        if (std.mem.eql(u8, m.id, id)) return true;
    }
    return false;
}

fn findBusPeer(peers: []const DistributedEventBus.NodeSnapshot.Peer, id: []const u8) ?DistributedEventBus.NodeSnapshot.Peer {
    for (peers) |p| {
        if (std.mem.eql(u8, p.id, id)) return p;
    }
    return null;
}

/// #13c: reconcile `bus` peers with a membership census (connect / disconnect /
/// reconnect on address change). Safe to call from tests without a full bootstrap.
pub fn syncEventBusMesh(
    allocator: std.mem.Allocator,
    io: std.Io,
    bus: *DistributedEventBus,
    self_id: []const u8,
    members: []const Member,
    metrics: ?*ClusterMetrics,
) void {
    {
        var snap = bus.snapshotNodes(allocator) catch return;
        defer snap.deinit();
        // Drop bus peers that left membership (or were never meant to be self).
        for (snap.peers) |peer| {
            if (std.mem.eql(u8, peer.id, self_id) or !memberIdPresent(members, peer.id)) {
                bus.disconnectNode(peer.id);
                if (metrics) |m| m.incMeshDisconnects();
            }
        }
    }

    // Fresh snapshot after removals so "already present" checks stay accurate.
    var snap = bus.snapshotNodes(allocator) catch return;
    defer snap.deinit();

    for (members) |m| {
        if (std.mem.eql(u8, m.id, self_id)) continue;
        if (m.address.len == 0) continue;
        const hp = parseHostPort(m.address) orelse continue;
        const addr = netdial.resolveHost(io, hp.host, hp.port) catch {
            if (metrics) |met| met.addResolveFailures(1);
            continue;
        };

        if (findBusPeer(snap.peers, m.id)) |existing| {
            if (existing.address.eql(&addr)) continue;
            bus.disconnectNode(m.id);
            bus.connectToNode(m.id, addr) catch |err| {
                std.log.warn("[ClusterBootstrap] auto_mesh reconnect {s} failed: {}", .{ m.id, err });
                continue;
            };
            if (metrics) |met| met.incMeshReconnects();
        } else {
            bus.connectToNode(m.id, addr) catch |err| {
                std.log.warn("[ClusterBootstrap] auto_mesh connect {s} failed: {}", .{ m.id, err });
                continue;
            };
            if (metrics) |met| met.incMeshConnects();
        }
    }
}

/// Poke a listener whose accept loop is blocked, so it can observe `running=false`.
///
/// netdial rather than std: the wake is a blocking connect like any other, and
/// std's panics when a signal interrupts it (EINTR retry → EISCONN → errnoBug).
fn wakeAccept(io: std.Io, port: u16) void {
    const addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", port) catch return;
    const stream = netdial.connectBlocking(io, addr) catch return;
    stream.close(io);
}

test "ClusterBootstrap initialization" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var cluster = try ClusterBootstrap.init(allocator, io, .{
        .node_id = "test-node",
        .port = 19000,
        .peers = &.{},
        // Single node: nothing to elect, so the stub transport is fine.
        .raft_cluster_size = 1,
    });
    defer cluster.deinit();

    // Before any tick: the view is the empty cluster (generation 0), not garbage.
    try std.testing.expectEqual(@as(usize, 0), cluster.getView().stats().members);

    try cluster.start();
    try std.testing.expect(cluster.getEventBus() != null);
    try std.testing.expect(cluster.getMembership() != null);
    try std.testing.expect(cluster.getRaft() != null);

    const m = cluster.getMetrics();
    try std.testing.expectEqual(@as(u64, 1), m.node_count.load(.monotonic));

    // One tick drives gossip/health *and* publishes the read side — the wiring
    // that used to be missing on both ends.
    try cluster.tick();
    const snap = cluster.getView().acquire();
    defer cluster.getView().release(snap);
    try std.testing.expectEqual(@as(usize, 1), snap.count());
    try std.testing.expectEqualStrings("test-node", snap.find("test-node").?.id);
    try std.testing.expect(snap.find("test-node").?.healthy);
}

// The bootstrap path forwards snapshot knobs into `ElectionConfig` by named
// field, so a default that drifts from the election-side constant would
// silently bind cluster users to a different bound than direct Raft users
// get (batch 169's review flagged exactly this gap for `max_snapshot_bytes`).
test "ClusterBootstrap forwards snapshot bounds with the election defaults" {
    try std.testing.expectEqual(
        @import("RaftElection.zig").default_max_snapshot_bytes,
        (BootstrapConfig{ .node_id = "" }).max_snapshot_bytes,
    );
    try std.testing.expectEqual(
        @import("RaftElection.zig").default_snapshot_chunk_bytes,
        (BootstrapConfig{ .node_id = "" }).snapshot_chunk_bytes,
    );

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var cluster = try ClusterBootstrap.init(allocator, io, .{
        .node_id = "test-node",
        // Not in the 19000–19005 range the sibling tests use: OrbStack port
        // forwards on this host squat that range and a fixed port here then
        // collides with an unrelated container.
        .port = 19191,
        .peers = &.{},
        .raft_cluster_size = 1,
        .max_snapshot_bytes = 4096,
    });
    defer cluster.deinit();
    try cluster.start();
    try std.testing.expectEqual(@as(usize, 4096), cluster.getRaft().?.config.max_snapshot_bytes);
}

test "ClusterBootstrap wires its metrics into the bus and the raft" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var cluster = try ClusterBootstrap.init(allocator, io, .{
        .node_id = "metrics-node",
        .port = 19760,
        .peers = &.{},
        // Single node: nothing to elect with, so the stub transport is fine.
        .raft_cluster_size = 1,
    });
    defer cluster.deinit();
    try cluster.start();

    // Same sink, by pointer identity — the bus's frame counters and the raft's
    // epoch gauge both land in what `getMetrics` hands out.
    try std.testing.expect(cluster.getEventBus().?.metrics.? == cluster.getMetrics());
    try std.testing.expect(cluster.getRaft().?.metrics.? == cluster.getMetrics());

    // And the wiring is live: a single-node cluster elects itself once the
    // election timeout (150-300 ms wall-clock) has elapsed, and becoming
    // leader moves the epoch gauge to this node's own term.
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(400), .awake) catch {};
    try cluster.tick();
    const raft = cluster.getRaft().?;
    try std.testing.expect(raft.isLeader());
    try std.testing.expectEqual(raft.getTerm(), cluster.getMetrics().leader_epoch.load(.monotonic));
}

test "ClusterBootstrap accepts an app-supplied Raft transport" {
    const allocator = std.testing.allocator;
    // With a transport supplied the node also opens the inbound listener (on
    // `port`), so this test needs loopback sockets — like the RaftTransport ones.
    if (!@import("../../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    // A "real" transport for this test: it records nothing, but it is *not* the
    // stub — which is the point (the guard only fires without one).
    const Impl = struct {
        fn sendVote(_: ?[]const u8, _: []const u8, _: VoteRequest) void {}
        fn sendAppend(_: ?[]const u8, _: []const u8, _: AppendEntriesRequest) AppendEntriesResponse {
            return .{ .term = 7, .success = true, .match_index = 1 };
        }
        fn sendSnapshot(_: ?[]const u8, _: []const u8, _: InstallSnapshotRequest) InstallSnapshotResponse {
            return .{ .term = 0 };
        }
    };
    var vtable = struct {
        sendVoteRequest: *const fn (?[]const u8, []const u8, VoteRequest) void = Impl.sendVote,
        sendAppendEntries: *const fn (?[]const u8, []const u8, AppendEntriesRequest) AppendEntriesResponse = Impl.sendAppend,
        sendInstallSnapshot: *const fn (?[]const u8, []const u8, InstallSnapshotRequest) InstallSnapshotResponse = Impl.sendSnapshot,
    }{};
    const transport: RaftElection.ElectionTransport = @ptrCast(@alignCast(&vtable));

    // `raft_cluster_size` stays at its default 3: with a transport supplied this
    // must start — the *stub* guard needs no acknowledgement here. The cluster
    // secret is the other requirement a multi-node cluster with a real transport
    // has (see the gate tests below), and the peer carries the `@id` a multi-node
    // cluster needs to credit its votes.
    var cluster = try ClusterBootstrap.init(allocator, std.testing.io, .{
        .node_id = "byo-transport-node",
        .port = 19004,
        .peers = &.{"peer-node@127.0.0.1:19005"},
        .transport = transport,
        .cluster_secret = @splat(0x11),
    });
    defer cluster.deinit();
    try cluster.start();
    try std.testing.expect(cluster.getRaft() != null);
    // A supplied transport brings the inbound half with it: the node listens for
    // peers' votes / AppendEntries on its cluster port.
    try std.testing.expect(cluster.server.running.load(.monotonic));
    try cluster.tick();
}

test "ClusterBootstrap refuses a multi-node cluster without a real Raft transport" {
    const allocator = std.testing.allocator;

    // Default `raft_cluster_size` is 3 and the built-in Raft transport is a stub,
    // so this must fail loudly instead of electing a leader nobody voted for.
    // (The peer carries an `@id` so this config isolates *that* gate: a missing id
    // is `PeerIdRequired`, refused one gate later.)
    var refusing = try ClusterBootstrap.init(allocator, std.testing.io, .{
        .node_id = "refusing-node",
        .port = 19002,
        .peers = &.{"peer-node@127.0.0.1:19003"},
    });
    defer refusing.deinit();
    try std.testing.expectError(error.RaftTransportUnavailable, refusing.start());

    // Acknowledged form: membership + read side only, no elections claimed.
    var acked = try ClusterBootstrap.init(allocator, std.testing.io, .{
        .node_id = "acked-node",
        .port = 19003,
        .peers = &.{"peer-node@127.0.0.1:19002"},
        .allow_stub_raft_transport = true,
    });
    defer acked.deinit();
    try acked.start();
    try acked.tick();

    const view = acked.getView();
    const snap = view.acquire();
    defer view.release(snap);
    try std.testing.expect(snap.count() >= 1);
    try std.testing.expect(snap.find("acked-node") != null);
}

/// The vtable the cluster-secret gate tests hand in as `.transport`. They are
/// about the gate, not about the transport, so this only has to be *not* the
/// built-in stub (`Impl` above); it is never dialled.
const GateTransport = struct {
    fn sendVote(_: ?[]const u8, _: []const u8, _: VoteRequest) void {}
    fn sendAppend(_: ?[]const u8, _: []const u8, _: AppendEntriesRequest) AppendEntriesResponse {
        return .{ .term = 0, .success = false, .match_index = 0 };
    }
    fn sendSnapshot(_: ?[]const u8, _: []const u8, _: InstallSnapshotRequest) InstallSnapshotResponse {
        return .{ .term = 0 };
    }
};

fn gateTransport() RaftElection.ElectionTransport {
    const S = struct {
        var vtable = struct {
            sendVoteRequest: *const fn (?[]const u8, []const u8, VoteRequest) void = GateTransport.sendVote,
            sendAppendEntries: *const fn (?[]const u8, []const u8, AppendEntriesRequest) AppendEntriesResponse = GateTransport.sendAppend,
            sendInstallSnapshot: *const fn (?[]const u8, []const u8, InstallSnapshotRequest) InstallSnapshotResponse = GateTransport.sendSnapshot,
        }{};
    };
    return @ptrCast(@alignCast(&S.vtable));
}

test "ClusterBootstrap refuses a multi-node cluster without a cluster secret" {
    const allocator = std.testing.allocator;

    // Same shape as the `RaftTransportUnavailable` case above, one layer up: a
    // real transport (so votes would actually travel) with no pre-shared key means
    // the cluster port answers anyone who can reach it. The gate fires before the
    // inbound listener is spawned, so this needs no socket.
    var refusing = try ClusterBootstrap.init(allocator, std.testing.io, .{
        .node_id = "unauthenticated-node",
        .port = 19010,
        .peers = &.{"peer-node@127.0.0.1:19011"},
        .raft_cluster_size = 3,
        .transport = gateTransport(),
    });
    defer refusing.deinit();
    try std.testing.expectError(error.ClusterAuthRequired, refusing.start());
}

test "ClusterBootstrap starts a multi-node cluster that has a cluster secret" {
    const allocator = std.testing.allocator;
    if (!@import("../../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    // The gate's positive control: it keys off `cluster_secret`, not off
    // "multi-node with a transport" — so supplying a key must start the node.
    const secret: [32]u8 = @splat(0x2b);
    var authed = try ClusterBootstrap.init(allocator, std.testing.io, .{
        .node_id = "authenticated-node",
        .port = 19012,
        .peers = &.{"peer-node@127.0.0.1:19013"},
        .raft_cluster_size = 3,
        .transport = gateTransport(),
        .cluster_secret = secret,
    });
    defer authed.deinit();

    try authed.start();
    // The secret reached the raft, which is what `RaftTransport` reads on every
    // frame — outbound (`TransportImpl`) and inbound (`handleConnection`).
    try std.testing.expectEqual(secret, authed.getRaft().?.config.cluster_secret.?);
    // …and the bus, which is a **separate** inbound surface with its own listener
    // and its own wire format: leaving it keyless would keep the third call site
    // of §3.3 unauthenticated.
    try std.testing.expectEqual(secret, authed.getEventBus().?.cluster_secret.?);
}

test "ClusterBootstrap refuses shared-only cluster_secret when allow_shared_cluster_secret is false" {
    const allocator = std.testing.allocator;

    // A-1 production gate: shared MAC authenticates frames but binds no
    // identity. Opting out of that weaker shape must refuse before the
    // inbound listener starts (no socket needed — same as ClusterAuthRequired).
    const secret: [32]u8 = @splat(0x2c);
    var refusing = try ClusterBootstrap.init(allocator, std.testing.io, .{
        .node_id = "shared-forbidden-node",
        .port = 19016,
        .peers = &.{"peer-node@127.0.0.1:19017"},
        .raft_cluster_size = 3,
        .transport = gateTransport(),
        .cluster_secret = secret,
        .allow_shared_cluster_secret = false,
    });
    defer refusing.deinit();
    try std.testing.expectError(error.SharedClusterSecretForbidden, refusing.start());

    // Per-node credentials satisfy the same gate without acknowledging shared.
    const own: [32]u8 = @splat(0xa2);
    const peer: [32]u8 = @splat(0xb3);
    const peer_keys = [_]PeerKey{.{ .id = "peer-node", .key = peer }};
    var keyed = try ClusterBootstrap.init(allocator, std.testing.io, .{
        .node_id = "shared-forbidden-ok",
        .port = 19018,
        .peers = &.{"peer-node@127.0.0.1:19019"},
        .raft_cluster_size = 3,
        .transport = gateTransport(),
        .own_key = own,
        .peer_keys = &peer_keys,
        .allow_shared_cluster_secret = false,
    });
    defer keyed.deinit();
    if (!@import("../../test/NetworkProbe.zig").available()) return error.SkipZigTest;
    try keyed.start();
    try std.testing.expectEqual(own, keyed.getRaft().?.config.own_key.?);
}

test "BootstrapConfig.withRecommendedLogCompaction sets the production threshold" {
    const base = BootstrapConfig{
        .node_id = "compact-helper",
        .snapshot_threshold_entries = 0,
    };
    try std.testing.expectEqual(@as(usize, 0), base.snapshot_threshold_entries);
    const prod = base.withRecommendedLogCompaction();
    try std.testing.expectEqual(
        BootstrapConfig.recommended_snapshot_threshold_entries,
        prod.snapshot_threshold_entries,
    );
    try std.testing.expectEqual(@as(usize, 1024), prod.snapshot_threshold_entries);
}

test "ClusterBootstrap starts a multi-node cluster on per-node keys without a cluster secret" {
    const allocator = std.testing.allocator;
    if (!@import("../../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    // The A-1 positive control for the `ClusterAuthRequired` gate: per-node
    // credentials are the stronger scheme, so they must satisfy it on their own.
    const own: [32]u8 = @splat(0xa1);
    const peer: [32]u8 = @splat(0xb2);
    const peer_keys = [_]PeerKey{.{ .id = "peer-node", .key = peer }};
    var keyed = try ClusterBootstrap.init(allocator, std.testing.io, .{
        .node_id = "pernode-node",
        .port = 19014,
        .peers = &.{"peer-node@127.0.0.1:19015"},
        .raft_cluster_size = 3,
        .transport = gateTransport(),
        .own_key = own,
        .peer_keys = &peer_keys,
    });
    defer keyed.deinit();

    try keyed.start();
    const raft_cfg = &keyed.getRaft().?.config;
    try std.testing.expectEqual(own, raft_cfg.own_key.?);
    try std.testing.expectEqual(@as(usize, 1), raft_cfg.peer_keys.len);
    try std.testing.expectEqualStrings("peer-node", raft_cfg.peer_keys[0].id);
    try std.testing.expectEqual(peer, raft_cfg.peer_keys[0].key);
    // The raft deep-copies (the caller's slice may die with the config it came
    // from), so the stored id must not alias the test's literal-backed entry.
    try std.testing.expect(raft_cfg.peer_keys[0].id.ptr != peer_keys[0].id.ptr);
    // The bus is a separate surface, but with no `cluster_secret` configured
    // the same per-node material is now forwarded to it — otherwise the event
    // port would run the bare-frame path next to an authenticated raft port.
    // (With a `cluster_secret` set, the bus keeps that instead: existing
    // deployments change zero behaviour.)
    const bus = keyed.getEventBus().?;
    try std.testing.expect(bus.cluster_secret == null);
    try std.testing.expectEqual(own, bus.own_key.?);
    try std.testing.expectEqual(@as(usize, 1), bus.peer_keys.count());
    try std.testing.expect(bus.peer_keys.get("peer-node") != null);
    try std.testing.expectEqual(peer, bus.peer_keys.get("peer-node").?.current);
}

test "ClusterBootstrap refuses a multi-node cluster whose peers carry no id" {
    const allocator = std.testing.allocator;

    // Every other gate is satisfied — real transport, pre-shared key — and the
    // only thing wrong is the peer grammar: `"127.0.0.1:19031"` parses with the
    // host as the id (`PeerDiscovery`), which is the shape that could never
    // credit that peer's vote. Refusing it is not a regression: that cluster
    // already had no leader and never would (`docs/reference/DISTRIBUTED.md`).
    var refusing = try ClusterBootstrap.init(allocator, std.testing.io, .{
        .node_id = "idless-node",
        .port = 19030,
        .peers = &.{"127.0.0.1:19031"},
        .raft_cluster_size = 3,
        .transport = gateTransport(),
        .cluster_secret = @splat(0x3c),
    });
    defer refusing.deinit();
    try std.testing.expectError(error.PeerIdRequired, refusing.start());

    // Positive control: the same config with the ids declared starts.
    if (!@import("../../test/NetworkProbe.zig").available()) return error.SkipZigTest;
    var named = try ClusterBootstrap.init(allocator, std.testing.io, .{
        .node_id = "named-node",
        .port = 19032,
        .peers = &.{"peer-node@127.0.0.1:19033"},
        .raft_cluster_size = 3,
        .transport = gateTransport(),
        .cluster_secret = @splat(0x3c),
    });
    defer named.deinit();
    try named.start();
    // The peer entered the raft (self + one), and it entered under the declared id:
    // that name is what `handleVoteResponse` looks the ballot up by.
    try std.testing.expectEqual(@as(usize, 2), named.getRaft().?.clusterSize());
    try std.testing.expect(named.server.running.load(.monotonic));
}

test "ClusterBootstrap starts an acknowledged unauthenticated multi-node cluster" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!@import("../../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    // The loud opt-out, the same idiom as `allow_stub_raft_transport`: the cluster
    // runs, on bare frames, because the app said so.
    var acked = try ClusterBootstrap.init(allocator, io, .{
        .node_id = "acked-unauth-node",
        .port = 19014,
        .peers = &.{"peer-node@127.0.0.1:19015"},
        .raft_cluster_size = 3,
        .transport = gateTransport(),
        .allow_unauthenticated_cluster = true,
    });
    defer acked.deinit();

    try acked.start();
    try std.testing.expect(acked.server.running.load(.monotonic));
    // "Unauthenticated" is exactly this: the raft has no key, so frames are bare.
    // The bus is a separate inbound surface, and one secret source means it is
    // keyless for the same reason rather than by its own decision.
    try std.testing.expect(acked.getRaft().?.config.cluster_secret == null);
    try std.testing.expect(acked.getEventBus().?.cluster_secret == null);
}

test "ClusterBootstrap needs no cluster secret for a single node" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!@import("../../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    // One node has no peer to talk to, so the gate must not fire — and no
    // acknowledgement is needed to say that.
    var solo = try ClusterBootstrap.init(allocator, io, .{
        .node_id = "solo-node",
        .port = 19016,
        .peers = &.{},
        .raft_cluster_size = 1,
        .transport = gateTransport(),
    });
    defer solo.deinit();

    try solo.start();
    try std.testing.expect(solo.server.running.load(.monotonic));
    try std.testing.expect(solo.getRaft().?.config.cluster_secret == null);
}

test "ClusterBootstrap facade: single node routes, reports health, stops twice" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var cluster = try ClusterBootstrap.init(allocator, io, .{
        .node_id = "facade-node",
        .port = 19720,
        .peers = &.{},
        .raft_cluster_size = 1,
    });
    defer cluster.deinit();

    try cluster.start();
    // Several consecutive ticks must be harmless on their own (membership + view +
    // raft). Whether this node ended up leading is another workflow's business.
    var i: usize = 0;
    while (i < 3) : (i += 1) try cluster.tick();

    const snap = cluster.getView().acquire();
    defer cluster.getView().release(snap);
    try std.testing.expectEqual(@as(usize, 1), snap.count());
    try std.testing.expectEqualStrings("facade-node", snap.find("facade-node").?.id);

    // Rendezvous routing: with one member every key has the same answer.
    try std.testing.expectEqualStrings("facade-node", cluster.pick("order-1").?.id);
    try std.testing.expectEqualStrings("facade-node", cluster.pick("order-2").?.id);

    const json = try cluster.healthJson(allocator);
    defer allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("UP", parsed.value.object.get("status").?.string);
    const cluster_obj = parsed.value.object.get("cluster").?.object;
    try std.testing.expectEqual(@as(i64, 1), cluster_obj.get("nodes_active").?.integer);

    // Terminal cleanup is `deinit()`; an explicit stop before it must be safe to
    // repeat (and `deinit` below adds one more).
    cluster.stop();
    cluster.stop();
}

test "ClusterBootstrap drives raft.tick and serves inbound Raft RPCs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!@import("../../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    // Counts what the outbound half is asked to send. The peer is not dialled,
    // which is the point: `tick()` has to reach the transport by itself.
    const Counting = struct {
        var votes_sent: usize = 0;
        fn sendVote(_: ?[]const u8, _: []const u8, _: VoteRequest) void {
            votes_sent += 1;
        }
        fn sendAppend(_: ?[]const u8, _: []const u8, _: AppendEntriesRequest) AppendEntriesResponse {
            return .{ .term = 0, .success = false, .match_index = 0 };
        }
        fn sendSnapshot(_: ?[]const u8, _: []const u8, _: InstallSnapshotRequest) InstallSnapshotResponse {
            return .{ .term = 0 };
        }
    };
    var vtable = struct {
        sendVoteRequest: *const fn (?[]const u8, []const u8, VoteRequest) void = Counting.sendVote,
        sendAppendEntries: *const fn (?[]const u8, []const u8, AppendEntriesRequest) AppendEntriesResponse = Counting.sendAppend,
        sendInstallSnapshot: *const fn (?[]const u8, []const u8, InstallSnapshotRequest) InstallSnapshotResponse = Counting.sendSnapshot,
    }{};
    const transport: RaftElection.ElectionTransport = @ptrCast(@alignCast(&vtable));

    var cluster = try ClusterBootstrap.init(allocator, io, .{
        .node_id = "raft-node",
        .port = 19730,
        .peers = &.{"peer-node@127.0.0.1:19731"},
        .raft_cluster_size = 2,
        .transport = transport,
        // This test drives the **bare** frame shape on purpose (it writes an
        // unsigned vote request by hand below), so it runs unauthenticated —
        // which is what the acknowledgement is for.
        .allow_unauthenticated_cluster = true,
    });
    defer cluster.deinit();
    try cluster.start();

    // 1. `tick()` drives raft: the election timeout is wall-clock (150-300 ms), so
    //    wait it out and tick once — the term moves and a vote request goes out.
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(400), .awake) catch {};
    try cluster.tick();
    const raft = cluster.getRaft().?;
    try std.testing.expect(raft.getTerm() >= 1);
    try std.testing.expect(Counting.votes_sent >= 1);

    // 2. Inbound: what a peer's `sendVoteRequest` puts on the wire is dispatched
    //    into this node's raft and answered on the same connection.
    const term_before = raft.getTerm();
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 19730);
    const stream = try addr.connect(io, .{ .mode = .stream });
    var conn = NetworkTransport.ClusterConnection.init(allocator, stream, io);
    defer conn.deinit();

    var frame = std.ArrayList(u8).empty;
    defer frame.deinit(allocator);
    try RaftTransport.encodeVoteRequest(&frame, allocator, .{
        .term = term_before + 5,
        .candidate_id = "peer-node",
        .last_log_index = 0,
        .last_log_term = 0,
    });
    try conn.send(frame.items);

    var reply = std.ArrayList(u8).empty;
    defer reply.deinit(allocator);
    const bytes = try conn.recv(&reply);
    const decoded = try RaftTransport.decodeVoteResponse(allocator, bytes);
    defer allocator.free(decoded.responder_id);
    // `peer-node` is a configured member, so it gets the ballot. The `@id` in the
    // config above is what makes that true: peers are named by id, and a bare
    // `host:port` would fall back to the host string, leaving even this candidate
    // unlisted (docs/reference/DISTRIBUTED.md).
    try std.testing.expect(decoded.resp.vote_granted);
    try std.testing.expectEqualStrings("raft-node", decoded.responder_id);
    try std.testing.expectEqual(term_before + 5, decoded.resp.term);
    try std.testing.expectEqual(term_before + 5, raft.getTerm());

    // 2b. The other direction: a candidate that is **not** in `self.peers` gets no
    //     ballot, and is refused before any state moves — its higher term is not
    //     adopted either (docs/reference/DISTRIBUTED.md). Answering rather
    //     than dropping is deliberate: the sender learns only that it lost a vote.
    const term_after_member = raft.getTerm();
    {
        const stream2 = try addr.connect(io, .{ .mode = .stream });
        var conn2 = NetworkTransport.ClusterConnection.init(allocator, stream2, io);
        defer conn2.deinit();

        var frame2 = std.ArrayList(u8).empty;
        defer frame2.deinit(allocator);
        try RaftTransport.encodeVoteRequest(&frame2, allocator, .{
            .term = term_after_member + 100,
            .candidate_id = "unlisted-node",
            .last_log_index = 0,
            .last_log_term = 0,
        });
        try conn2.send(frame2.items);

        var reply2 = std.ArrayList(u8).empty;
        defer reply2.deinit(allocator);
        const bytes2 = try conn2.recv(&reply2);
        const decoded2 = try RaftTransport.decodeVoteResponse(allocator, bytes2);
        defer allocator.free(decoded2.responder_id);
        try std.testing.expect(!decoded2.resp.vote_granted);
        try std.testing.expectEqualStrings("raft-node", decoded2.responder_id);
        try std.testing.expectEqual(term_after_member, decoded2.resp.term);
    }
    try std.testing.expectEqual(term_after_member, raft.getTerm());

    // 3. Stopping the node (with its inbound thread) is safe to repeat.
    cluster.stop();
    cluster.stop();
}

// A `ClusterBootstrap`-configured cluster elects a leader — the defect this test
// exists for (`docs/reference/DISTRIBUTED.md`). The config below is the
// real shape (`peers` as `"<id>@<host>:<port>"`), and `start()` hands the **id**
// to `raft.addPeer`. With `addPeer(p.host)` the peer would be named `127.0.0.1`,
// `handleVoteResponse(…, "node-b")` would find nothing in `raft.peers[].id`, drop
// the ballot and leave this node a candidate forever — the `isLeader()` assertion
// below is what goes red, not a compile error.
//
// No socket is needed: the stub transport is acknowledged (the vote response is
// fed in by hand), and `transport == null` means no inbound listener is spawned.
test "a ClusterBootstrap-configured cluster elects a leader (peers credited by id)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var cluster = try ClusterBootstrap.init(allocator, io, .{
        .node_id = "node-a",
        .port = 19750,
        .peers = &.{"node-b@127.0.0.1:19751"},
        .raft_cluster_size = 2,
        .allow_stub_raft_transport = true,
    });
    defer cluster.deinit();
    try cluster.start();

    const raft = cluster.getRaft().?;
    try std.testing.expectEqual(@as(usize, 2), raft.clusterSize());

    // One tick past the election timeout (wall-clock, 150–300 ms) makes this node
    // a candidate for a new term.
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(400), .awake) catch |err| {
        std.log.debug("[test] election-timeout wait ({})", .{err});
    };
    try cluster.tick();
    try std.testing.expectEqual(RaftState.candidate, raft.getState());

    // node-b grants, naming itself the way it does on the wire: its `node_id`.
    // Self + that grant is a majority of two.
    try raft.handleVoteResponse(.{ .term = raft.getTerm(), .vote_granted = true }, "node-b");
    try std.testing.expect(raft.isLeader());
    try std.testing.expectEqualStrings("node-a", raft.getLeader().?);
}

test "ClusterBootstrap forwards key rotation and revocation to both planes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // Single node: nothing to elect, the stub transport is fine — this test is
    // about the A-3 facade, not about elections.
    var cluster = try ClusterBootstrap.init(allocator, io, .{
        .node_id = "a3-node",
        .port = 20290,
        .peers = &.{},
        .raft_cluster_size = 1,
    });
    defer cluster.deinit();
    try cluster.start();

    const k1: [32]u8 = @splat(0x11);
    const k2: [32]u8 = @splat(0x22);

    // Before anything is set: nothing to close or revoke, on either plane.
    try std.testing.expect(!cluster.dropPreviousPeerKey("peer-x"));
    try std.testing.expect(!(try cluster.revokePeerKey("peer-x")));

    // rotatePeerKey upserts on both planes; the raft half is directly
    // observable, the bus half answers through the same facade below.
    try cluster.rotatePeerKey("peer-x", k1);
    const raft = cluster.getRaft().?;
    raft.key_lock.acquire();
    try std.testing.expectEqual(@as(usize, 1), raft.config.peer_keys.len);
    try std.testing.expectEqualStrings("peer-x", raft.config.peer_keys[0].id);
    raft.key_lock.release();

    try cluster.rotatePeerKey("peer-x", k2);
    raft.key_lock.acquire();
    try std.testing.expectEqual(k2, raft.config.peer_keys[0].key);
    try std.testing.expectEqual(@as(?[32]u8, k1), raft.config.peer_keys[0].previous);
    raft.key_lock.release();

    try std.testing.expect(cluster.dropPreviousPeerKey("peer-x"));
    raft.key_lock.acquire();
    try std.testing.expectEqual(@as(?[32]u8, null), raft.config.peer_keys[0].previous);
    raft.key_lock.release();

    cluster.rotateOwnKey(k2);
    raft.key_lock.acquire();
    try std.testing.expectEqual(@as(?[32]u8, k2), raft.config.own_key);
    raft.key_lock.release();

    // Revocation reaches both planes: true once, false once the entry is gone
    // (the bus half's `removePeerKey` is what makes the second call false even
    // with the raft already clean).
    try std.testing.expect(try cluster.revokePeerKey("peer-x"));
    raft.key_lock.acquire();
    try std.testing.expectEqual(@as(usize, 0), raft.config.peer_keys.len);
    raft.key_lock.release();
    try std.testing.expect(!(try cluster.revokePeerKey("peer-x")));
}

test "parseHostPort splits host and port" {
    const hp = parseHostPort("10.0.0.1:9001") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("10.0.0.1", hp.host);
    try std.testing.expectEqual(@as(u16, 9001), hp.port);
    try std.testing.expect(parseHostPort("no-port") == null);
    try std.testing.expect(parseHostPort(":9") == null);
}

test "ClusterBootstrap refuses non-loopback peers when allow_plaintext_cluster is false" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var cluster = try ClusterBootstrap.init(allocator, io, .{
        .node_id = "node-a",
        .port = 19890,
        .peers = &.{"node-b@10.0.0.2:19891"},
        .raft_cluster_size = 2,
        .allow_stub_raft_transport = true,
        .allow_plaintext_cluster = false,
    });
    defer cluster.deinit();
    try std.testing.expectError(error.PlaintextClusterForbidden, cluster.start());
}

test "syncEventBusMesh connects missing peer then drops departed" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!@import("../../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    const port: u16 = 19881;
    var listener = try DistributedEventBus.init(allocator, io, "node-b");
    defer listener.deinit();
    try listener.start(port);
    defer listener.stop();

    var bus = try DistributedEventBus.init(allocator, io, "node-a");
    defer bus.deinit();

    var metrics = ClusterMetrics.init(allocator);
    const members = [_]Member{
        .{ .id = "node-a", .address = "127.0.0.1:0" },
        .{ .id = "node-b", .address = "127.0.0.1:19881" },
    };
    syncEventBusMesh(allocator, io, &bus, "node-a", &members, &metrics);
    try std.testing.expectEqual(@as(usize, 1), bus.getNodeCount());
    try std.testing.expectEqual(@as(u64, 1), metrics.mesh_connects.load(.monotonic));

    // Empty census → disconnect the mesh peer.
    syncEventBusMesh(allocator, io, &bus, "node-a", &.{}, &metrics);
    try std.testing.expectEqual(@as(usize, 0), bus.getNodeCount());
    try std.testing.expectEqual(@as(u64, 1), metrics.mesh_disconnects.load(.monotonic));
}
