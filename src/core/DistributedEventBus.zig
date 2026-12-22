const std = @import("std");
const Time = @import("Time.zig");
const netdial = @import("netdial.zig");
const sockread = @import("sockread.zig");
const TypedEventBus = @import("EventBus.zig").TypedEventBus;
const ArrayList = std.array_list.Managed;

const WAL = @import("eventbus/WAL.zig").WAL;
const WALConfig = @import("eventbus/WAL.zig").WALConfig;
const DLQ = @import("eventbus/DLQ.zig").DLQ;
const DLQConfig = @import("eventbus/DLQ.zig").DLQConfig;
const RequeuedMessage = @import("eventbus/DLQ.zig").RequeuedMessage;
const Partitioner = @import("eventbus/Partitioner.zig").ConsistentHashPartitioner;
const OutboundQueue = @import("eventbus/OutboundQueue.zig").OutboundQueue;
const StreamFactory = @import("cluster/StreamFactory.zig").StreamFactory;
const stream_factory_plain = @import("cluster/StreamFactory.zig").plain;
const OutboundFrame = @import("eventbus/OutboundQueue.zig").Frame;
const roundOutboundCapacity = @import("eventbus/OutboundQueue.zig").roundCapacity;
const NetworkTransport = @import("cluster/NetworkTransport.zig");
const ClusterAuth = @import("cluster/ClusterAuth.zig").ClusterAuth;
const AuthFailLogLimiter = @import("cluster/ClusterAuth.zig").AuthFailLogLimiter;
const ClusterMetrics = @import("cluster/ClusterMetrics.zig").ClusterMetrics;

// ── Wire format for peer traffic (both directions) ──────────────────────────
//
//     [4-byte big-endian len][mac: 32 raw bytes][json]   credentials configured
//     [4-byte big-endian len][json]                      none ("bare")
//
// `len` counts everything after it, so the reader's single `readFull(len)` gets
// the whole message. Before this the bus had **no framing at all**: one
// `readSome` was treated as one message, which lost data both ways — a message
// split across two reads failed to parse, and two messages in one read had the
// second one silently dropped. A MAC over an unframed message cannot be
// verified for the same reason (a split read gives a partial body, so a
// legitimate event would be dropped), which is why framing came first
// (`docs/reference/DISTRIBUTED.md`).
//
// The MAC covers the **json bytes only**. Unlike the Raft port there is no tag
// byte on this surface — the JSON carries its own `"topic"` — so `json` is the
// whole message body, and the raw 32-byte tag is compared with
// `ClusterAuth.timingSafeEql` exactly as `RaftTransport.verifiedRecv` does.
//
// ── Handshake: which node is on the other end of this connection ────────────
//
// A frame's `"source"` is a self-description, and a MAC keyed with one
// cluster-wide secret proves only "some holder of the secret" — anyone with it
// can mint a frame for any id. So the identity is established **once per
// connection**, before any event frame, by the exchange below
// (`docs/reference/DISTRIBUTED.md`):
//
//     ① receiver → dialer   [len][rc: 16]                    rc = fresh, from
//     ② dialer   → receiver [len][dc: 16][claim_id][mac: 32]    `randomSecure`,
//                                       mac = HMAC(own_key, claim_id ++ rc ++ dc)
//     ③ receiver → dialer   [len][receiver_id][mac2: 32]
//                                       mac2 = HMAC(own_key, receiver_id ++ dc)
//
// The receiver speaks first, which is what makes the handshake itself
// unreplayable: a captured response carries the **previous** challenge, so it
// cannot verify against a fresh one. `dc` is the dialer's own freshness and sits
// inside the dialer's MAC, so the receiver's reply binds one exchange rather than
// two unrelated halves; `mac2` is what makes it mutual — the dialer trusts the
// peer too, rather than only being trusted by it.
//
// After a successful bind, on that connection:
//
//     inbound   mac = HMAC(peer_keys[bound_id], json)   + `source == bound_id`
//     outbound  mac = HMAC(own_key, json)
//
// i.e. every node signs what it sends with **its own** key and verifies what it
// receives with **the sender's**, which is exactly the credential the handshake
// proved. (Signing outbound with the peer's key instead would make the two
// directions disagree unless every node's key were the same, i.e. a shared
// secret again — see `docs/reference/DISTRIBUTED.md`).
//
// `"source"` therefore stops being a claim and becomes a fact about the
// connection, checked on every frame. A signed frame still carries a strictly
// increasing `"seq"` inside the MAC'd region, so a captured event frame cannot be
// replayed at a receiver that already accepted a later one from the same sender.
//
// With credentials configured the handshake is mandatory and there is no
// downgrade: an unknown claimant is closed rather than retried, a bad MAC is
// closed, and a bare frame on an authenticated port is simply a failed
// handshake. A bus with no `cluster_secret`, no `own_key` and no `peer_keys` is
// the standalone/dev one `start()` warns about — nothing to authenticate *with*.
//
// `setRecvTimeout` bounds each inbound read, so a peer that connects and then
// sends nothing cannot hold a fiber (`stop()` waits on those fibers). The bound
// is idle-based and sits well above `heartbeat_interval_ms`, which is why a
// connection that is merely quiet — a healthy peer between heartbeats — is not
// torn down.
//
// `setSendTimeout` is the same bound on the way out, and it is about teardown
// rather than throughput: `disconnectNode`/`deinit` wait for an in-flight write
// on a node (`Node.write_lock`), so a peer that stops reading — leaving a write
// parked in the kernel's send buffer — would otherwise wedge the teardown of the
// whole bus, not just that peer's frames.
//
// The peer registry itself (`nodes`) is a single-owner structure: `nodes_lock`
// guards its shape, the lifetime of every entry and the routing ring, so a
// concurrent `connectToNode`/`disconnectNode` cannot free an entry another
// thread is walking. "Single owner" is enforced per entry rather than promised:
// `disconnectNode` *takes* the entry out and hands it to one caller, and
// `connectToNode` reserves its entry **before** it dials, so concurrent callers
// for one id end up with one entry, one socket and one `write_lock` — the
// precondition everything else here relies on. See that field for the lock
// order, and `reserveNode`/`settleConnect` for how the reservation survives a
// blocking dial without holding the lock across it.

/// Length of the `mac32` the send side writes and the receive side strips.
const auth_mac_bytes = 32;

/// Length of the freshness value (`rc` / `dc`) in a handshake. The same size as
/// the AEAD/AES nonces the rest of the tree uses (128 bits): the value only has
/// to be unpredictable, and 128 bits from `randomSecure` is the house default.
const handshake_nonce_bytes = 16;

/// Idle bound on one inbound read: a peer may be quiet for this long before the
/// connection is dropped. `SO_RCVTIMEO` bounds **each** blocking read, and a
/// healthy peer sends a heartbeat every `heartbeat_interval_ms`, so the bound
/// only fires for a peer that is actually silent.
const default_inbound_idle_timeout_ms: u32 = 30_000;

/// How often `heartbeatLoop` writes a heartbeat to every connected node. Must
/// stay comfortably below `default_inbound_idle_timeout_ms`, which is what makes
/// the idle bound safe for a long-lived stream.
const heartbeat_interval_ms: u32 = 5_000;

/// Default bound on **one outbound frame write** (`SO_SNDTIMEO`), applied by
/// `applySendTimeout` to the socket `connectToNode` dialled and to the accepted
/// side of `handleConnection`.
///
/// The mirror of `default_inbound_idle_timeout_ms`, and it exists for a wider
/// reason than a slow peer: a peer that accepts a connection and then stops
/// reading leaves the writer parked in `writeAll` while holding that node's
/// `write_lock`, and every teardown of that node — `disconnectNode`,
/// `closeNodeSocket`'s quarantine, `deinit` — waits for that lock. Without a
/// bound, one non-reading peer can therefore wedge the teardown of the whole
/// bus. The timeout turns the stalled write into `error.WriteTimeout`
/// (`sockread.writeFull`'s mapping of `EAGAIN`), which is the failure path a
/// dead connection already takes: the send fails, the node's failure counter
/// grows, the DLQ gets the message at the threshold and the node is
/// quarantined. 0 disables the bound.
const default_outbound_send_timeout_ms: u32 = 5_000;
const default_connect_timeout_ms: u32 = 5_000;

/// Default teardown budget for outbound writes (`stop_write_grace_ms`): once
/// `stop()` begins, every frame write — including one **already parked** on a
/// peer that stopped reading — must finish or fail by this deadline, however
/// the peer trickles and whatever `SO_SNDTIMEO` does on this platform (issue #27).
const default_stop_write_grace_ms: u32 = 2_000;

/// Cap on one frame body (`mac32 + json`). The same 1 MiB
/// `NetworkTransport.MAX_MESSAGE_SIZE` puts on a Raft frame: same cluster, same
/// kind of socket, and it is checked **before** the body is buffered, so a peer
/// cannot make this node allocate without bound.
const max_frame_size = NetworkTransport.MAX_MESSAGE_SIZE;

/// A-3: a peer's credential as a rotation window. `current` is the only key
/// ever signed with; while `previous` is set, inbound material signed with
/// **either** verifies — that is what makes rotating a live peer's key a
/// no-partition sequence (`docs/reference/DISTRIBUTED.md`「密钥轮换与撤销」). The window
/// is explicit: `rotatePeerKey` opens it, `setPeerKey` / `dropPreviousPeerKey`
/// close it, `removePeerKey` drops the entry altogether.
pub const PeerKeyWindow = struct {
    current: [32]u8,
    previous: ?[32]u8 = null,
};

/// Opt-in per-peer outbound queue (GitHub #11 / 1.1-A). Default keeps the
/// v0.43 sync fan-out path (`queue_capacity = 0`).
pub const DeliveryMode = @import("eventbus/ReliableDelivery.zig").DeliveryMode;
const ReliableDelivery = @import("eventbus/ReliableDelivery.zig");
const InflightWindow = ReliableDelivery.InflightWindow;
const DurableInflight = @import("eventbus/DurableInflight.zig").DurableInflight;

pub const OutboundConfig = struct {
    /// 0 = synchronous send after unlock (default). >0 allocates a bounded
    /// outbox per peer and a shared drain fiber.
    queue_capacity: u32 = 0,
    overflow: @import("eventbus/OutboundQueue.zig").OverflowPolicy = .drop_oldest,
    /// Frames drained per peer per round-robin pass (#15). `0`/`1` = one frame
    /// (pre-#15 shape). Raise (e.g. 32–128) so a shared drain can clear ~10k/s
    /// without per-peer fibers. Clamped to `max_drain_batch` in `setOutboundConfig`.
    drain_batch: u32 = 1,
    /// GitHub #16 / 1.0: default stays at-most-once (zero inflight cost).
    delivery: DeliveryMode = .at_most_once,
    /// Wait before resending an unacked frame (`delivery = .at_least_once`).
    ack_timeout_ms: u32 = 1_000,
    /// Cap on concurrent unacked frames (fail-open: excess stays at-most-once).
    max_inflight: u32 = 64,
    /// Drop from inflight after this many send attempts (including the first).
    max_retries: u32 = 8,
    /// #16 Phase 2: path to an append-only inflight journal (null = memory only).
    /// Borrowed; must outlive the bus (or be a string literal / app-owned buffer).
    /// Only used when `delivery = .at_least_once`.
    durable_inflight_path: ?[]const u8 = null,
};

/// Hard cap for `OutboundConfig.drain_batch` (avoids a misconfig stalling the
/// drain fiber on one peer for too long under `outbound_send_timeout_ms`).
pub const max_drain_batch: u32 = 1024;

/// One peer's outbox view for operators / zim (#15). `peer_id` is allocator-owned
/// when returned from `snapshotPeerOutboxes`; free via `freePeerOutboxSnapshots`.
pub const PeerOutboxSnapshot = struct {
    peer_id: []u8,
    depth: u64,
    oldest_queued_ms: u64,
    dropped_queue_full: u64,
};

pub fn freePeerOutboxSnapshots(allocator: std.mem.Allocator, snaps: []PeerOutboxSnapshot) void {
    for (snaps) |s| allocator.free(s.peer_id);
    allocator.free(snaps);
}

/// Distributed Event Bus for cross-node communication
/// Allows events to be published and subscribed across multiple processes/machines
pub const DistributedEventBus = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    io: std.Io,
    local_bus: TypedEventBus(NetworkEvent),
    topic_callbacks: std.StringHashMap(std.ArrayList(TopicHandler)),
    /// The peer registry. Entries are **heap-allocated** (`*Node`) and owned by
    /// this list; `nodes_lock` guards both the list and that ownership.
    nodes: ArrayList(*Node),
    listener: ?std.Io.net.Server,
    is_running: bool,
    node_id: []const u8,
    heartbeat_thread: ?std.Thread,
    /// Owns accept/handle/heartbeat fibers; awaited in `stop()`.
    fiber_group: std.Io.Group,

    /// Guards the `nodes` registry: the list's structure, the ownership of every
    /// `Node` (and of the `id` slice it holds), the routing ring's mutations —
    /// and therefore every walk that dereferences a node.
    ///
    /// What it is for: `disconnectNode` used to `free(node.id)` and
    /// `swapRemove` the entry with no lock at all, so two threads disconnecting
    /// the same node both freed one `id` (double free) and both compacted the
    /// list (the second removed whatever `swapRemove` had just moved into that
    /// slot). The registry is now a single-owner structure: a mutation happens
    /// only in a critical section, and a walk happens only in one — a walk that
    /// is not inside it can be holding a pointer to an entry a remover is about
    /// to free (`publish`'s fan-out, `sendHeartbeat`, `setPartitioner` and
    /// `connectToNode`'s duplicate scan are all walks).
    ///
    /// Lock order: **`nodes_lock` before `Node.write_lock`**, never the other way
    /// round. Nothing that holds a `write_lock` takes `nodes_lock`.
    ///
    /// Walks that send (`fanOut`, `sendHeartbeat`) **retain** each `*Node`
    /// under this lock, then release the lock before `sendFramed` (issue #7
    /// Phase A). `takeNode` unlinks without freeing; the last `releaseNode`
    /// destroys. That is what keeps a disconnect from freeing an entry a
    /// sender still holds, without parking the registry behind a blocking write.
    ///
    /// Every mutation of the registry happens inside a critical section, and
    /// each one is written as a *take* or a *reservation* so that exactly one
    /// caller can ever own an entry: `takeNode` hands one entry out to the
    /// caller disconnecting it, `reserveNode` creates one **before** the
    /// blocking dial and stores a token in it, and `settleConnect` hands the
    /// dialled connection to the entry whose token matches — never merely to
    /// "the entry for this id". One id therefore has exactly one entry, one
    /// socket and one `write_lock`, however many callers ask for it at once and
    /// whatever is torn down while they dial.
    nodes_lock: std.Io.Mutex = .init,

    /// Source of the reservation tokens `reserveNode` stores in a fresh entry,
    /// drawn and advanced **only under `nodes_lock`** — a plain counter is
    /// enough, and a driver struct would not make the pair (draw, store) any
    /// more atomic than the critical section already does. 1-based, because 0 is
    /// how an entry says "no reservation is in flight for me".
    next_reservation: u64 = 1,

    /// 32-byte cluster PSK. `setClusterSecret` derives per-node keys via
    /// `HMAC-SHA256(secret, node_id)` when `own_key` / `peer_keys` entries are
    /// missing, restoring the shared-secret path that `ClusterBootstrap` and
    /// `DISTRIBUTED.md` document. Explicit `setOwnKey` / `setPeerKey` still win
    /// (no derivation overwrite). Holder of the secret can still impersonate
    /// any id — same tradeoff as the Raft shared path. `null` plus no
    /// `own_key`/`peer_keys` is the bare-frame path `start()` warns about.
    cluster_secret: ?[32]u8 = null,

    /// True once the app called `setOwnKey` / `setPeerKey` / `rotate*`. When
    /// set, missing peer keys are **not** derived from `cluster_secret` (A-1
    /// wins over shared — same rule as RaftTransport; otherwise `removePeerKey`
    /// would be a no-op under a live secret). Shared-only configs leave this
    /// false so `HMAC(secret, id)` fills the gaps.
    per_node_auth: bool = false,

    /// This node's own credential: what it proves at handshake time and the key
    /// it signs everything it sends with (its handshake claim, `mac2`, and every
    /// event frame). Source it from `SecretsManager` and call `setOwnKey`; the
    /// framework does not read keys for you. `null` means this node cannot
    /// complete a handshake at all, so with credentials configured every
    /// connection is closed (`start()` says so, loudly).
    ///
    /// A-3: guarded by `peer_keys_lock` once the bus is running —
    /// `rotateOwnKey` swaps it at runtime while accept fibers and the publish
    /// path read it; both sides take the lock and copy the value out.
    own_key: ?[32]u8 = null,

    /// `peer_id → that node's own key`: how the claim of `peer_id` is verified,
    /// and how frames arriving on a connection bound to `peer_id` are verified.
    /// Filled by the app with `setPeerKey` (the framework has no key channel of
    /// its own), so this table is application configuration rather than
    /// peer-controlled state — unlike `peer_seqs`, which only a verified peer can
    /// grow.
    ///
    /// A-3: the value is a rotation window — `current` verifies and signs,
    /// `previous` only verifies, and only while the window is open
    /// (`rotatePeerKey` opens it, `setPeerKey` / `dropPreviousPeerKey` close it,
    /// `removePeerKey` revokes outright). Lookups copy the value out under
    /// `peer_keys_lock`; the per-frame verify reads the table **per frame**
    /// rather than caching at the handshake, so a rotation reaches a live
    /// connection and a revocation closes it (see `handleConnection`).
    peer_keys: std.StringHashMap(PeerKeyWindow),

    /// Guards `peer_keys` **and** `own_key`: `setPeerKey`/`setOwnKey` are
    /// wiring-time calls but the bus is normally already started when an app
    /// reaches it through `ClusterBootstrap.getEventBus()`, while accept fibers
    /// read the same table — and the A-3 rotation/revocation calls are runtime
    /// by definition. Leaf lock: nothing holding it touches `nodes_lock`,
    /// `write_lock` or IO (`removePeerKey` releases it *before* its
    /// `disconnectNode` half).
    peer_keys_lock: std.Io.Mutex = .init,

    /// Sticky "some credential exists" flag, set by any of the three setters.
    /// `authEnabled` reads it instead of taking `peer_keys_lock`, because
    /// "could not read the table" must never be mistaken for "there are no keys"
    /// (that would be a downgrade to bare frames).
    credentials_configured: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Idle bound handed to `sockread.setRecvTimeout` for every inbound
    /// connection, so a peer that connects and then sends nothing cannot hold a
    /// handle/fiber forever. 0 disables it (the pre-§14 behaviour).
    inbound_idle_timeout_ms: u32 = default_inbound_idle_timeout_ms,

    /// Bound handed to `sockread.setSendTimeout` for every socket this bus
    /// writes frames on, so a peer that stops reading cannot park a writer — and
    /// with it the `write_lock` every teardown of that node waits for. 0
    /// disables it; see `default_outbound_send_timeout_ms` for what the bound
    /// turns into.
    outbound_send_timeout_ms: u32 = default_outbound_send_timeout_ms,

    /// Teardown budget for outbound frame writes. `stop()` publishes
    /// `now + stop_write_grace_ms` in `stop_write_deadline_ms`; every write
    /// (`sendEventFrame`, the coalesced drain batch) polls against it and fails
    /// with `error.WriteTimeout` once it passes — **including a write that was
    /// already parked when `stop()` began**. This is independent of
    /// `outbound_send_timeout_ms` (which bounds *idle* time per write and can be
    /// 0 = off): even with the idle bound disabled, or a peer that trickles one
    /// byte per wait, `stop()` / `deinit` finish within this budget plus one
    /// 100 ms poll slice. The final drain flush at stop still delivers to healthy
    /// peers (the first non-blocking `send` takes the bytes); only stalled peers
    /// hit the deadline. 0 = stalled writes abort at once when stopping.
    stop_write_grace_ms: u32 = default_stop_write_grace_ms,

    /// `Time.monotonicNowMilliseconds()` deadline set by `stop()`; 0 = not
    /// stopping. Cleared by `start()`.
    stop_write_deadline_ms: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),

    /// Bound on the TCP dial to a peer (`connectToNode` and every re-dial
    /// path). 0 keeps the kernel's default. A black-holed peer otherwise
    /// parks the dialling fiber for that default on every attempt.
    connect_timeout_ms: u32 = default_connect_timeout_ms,

    /// Highest `"seq"` accepted per claimed source id, **authenticated path
    /// only**: an entry is created after the frame's MAC verified, so this table
    /// cannot be grown by anyone who does not hold `cluster_secret`.
    peer_seqs: std.StringHashMap(u64),

    /// Guards `peer_seqs`: `handleConnection` runs on several fibers at once.
    seq_lock: std.Io.Mutex = .init,

    /// Next `"seq"` to stamp on an outbound frame (see the wire format above).
    /// Seeded from the host's monotonic clock so that a restarted sender keeps
    /// moving forward rather than colliding with its own history; see
    /// `forgetPeerSeq` for the cases that still roll back.
    next_seq: std.atomic.Value(u64),

    /// The cluster metrics sink, wired by `setMetrics` (which
    /// `ClusterBootstrap.start()` calls on its own instance). All updates are
    /// single atomic fetch-adds/stores, so accept fibers and the publish path
    /// can report without touching any of the bus's locks. Null means "no
    /// sink": a standalone bus simply does not report.
    metrics: ?*ClusterMetrics = null,

    /// Optional stream wrap (#12 / StreamFactory). Default identity — no TLS.
    /// Set before `start()` / `connectToNode` (Bootstrap forwards
    /// `Config.stream_factory`).
    stream_factory: StreamFactory = stream_factory_plain,

    /// Rate limiter for the inbound MAC-failure warn line — see
    /// `ClusterAuth.AuthFailLogLimiter`. Per bus instance: the bound peer's id
    /// is in the line itself.
    auth_fail_log: AuthFailLogLimiter = .{},

    /// Optional distributed components
    partitioner: ?*Partitioner = null,
    wal: ?*WAL = null,
    dlq: ?*DLQ = null,

    /// Soft backpressure: skip fan-out after this many consecutive send failures per node.
    max_send_failures: u32 = 8,

    /// True while the DLQ retry fiber is running.
    dlq_retry_running: bool = false,

    /// Per-peer outbox + drain (#11). Default capacity 0 = sync fan-out.
    outbound: OutboundConfig = .{},
    /// Set by enqueue; cleared by drain when idle. Avoids sleeping while work waits.
    outbound_pending: std.atomic.Value(bool) = .init(false),
    /// Frames rejected or evicted because an outbox was full (before ClusterMetrics Phase C).
    dropped_queue_full: std.atomic.Value(u64) = .init(0),
    /// #16: present only when `outbound.delivery == .at_least_once`.
    reliable: ?InflightWindow = null,
    reliable_mu: std.Io.Mutex = .init,
    /// #16 Phase 2: optional durable journal (null = memory-only Phase 1).
    durable_inflight: ?DurableInflight = null,

    pub const NetworkEvent = struct {
        topic: []const u8,
        payload: []const u8,
        source_node: []const u8,
        timestamp: i64,
        /// Monotonic per sending process, and part of the authenticated region:
        /// a receiver drops a frame that does not move this forward for its
        /// claimed source. 0 when the field is absent (bare frames, or events
        /// rebuilt from the WAL, which never go on the wire).
        seq: u64 = 0,
    };

    /// Topic subscription handler — plain fn or context-carrying callback.
    pub const TopicHandler = union(enum) {
        plain: *const fn (NetworkEvent) void,
        with_ctx: struct {
            ctx: *anyopaque,
            func: *const fn (*anyopaque, NetworkEvent) void,
        },

        fn invoke(self: TopicHandler, event: NetworkEvent) void {
            switch (self) {
                .plain => |f| f(event),
                .with_ctx => |w| w.func(w.ctx, event),
            }
        }
    };

    /// One peer. Heap-allocated and owned by `nodes`: the address is stable for
    /// as long as the entry is registered, so a writer that is mid-frame keeps
    /// the same `socket` field and the same `write_lock` the teardown of that
    /// node waits on (an inline element would move — and its lock would be a
    /// different object — under `swapRemove` and under `append`'s reallocation).
    const Node = struct {
        id: []const u8,
        address: std.Io.net.IpAddress,
        socket: ?std.Io.net.Stream,
        last_seen: i64,
        /// Non-zero while this entry is a **reservation**: a `connectToNode`
        /// caller created it (under `nodes_lock`) and is dialling for it right
        /// now. The value is that caller's token, unique to this reservation and
        /// cleared only by the caller itself (`settleConnect`), which is what
        /// lets a dialer recognise its own entry after the lock has been dropped
        /// without holding a pointer across the dial: the entry may be gone by
        /// then (a `disconnectNode` or `deinit` took it and freed the storage),
        /// so the lookup is by `(id, reservation)` — never by address, which the
        /// allocator is free to hand to another entry.
        ///
        /// The bus's own machinery does not have to special-case a reserved
        /// entry: `socket` is null for the whole window, so `sendFramed` reports
        /// `NotConnected` (no failure counted — see `sendToNode`), `sendHeartbeat`
        /// skips it, and `fanOut` writes nothing to it. It is visible for
        /// routing and counted by `clusterSize` from the moment it is created,
        /// which is the "registered for routing immediately" contract
        /// `connectToNode` has always had for a node it could not reach.
        reservation: u64 = 0,
        /// Consecutive failed sends, reset by a success. Plain `u32` on purpose
        /// and only ever touched atomically *inside the bus* (`@atomicRmw` /
        /// `@atomicLoad` / `@atomicStore`, see `countSendFailure`): the field is
        /// part of the shape callers outside the bus read plainly
        /// (`src/soak_cluster.zig` watermarks it), and a `std.atomic.Value(u32)`
        /// would break them without making the reads any safer. A racing plain
        /// read sees one of the counter's values, never a torn one (a `u32` load
        /// is atomic on every target this framework builds for).
        send_failures: u32 = 0,
        /// Serialises the whole outbound frame build for `socket`: replay-seq
        /// stamp, json serialise, MAC, then the blocking write. `publish` (a
        /// request thread) and `heartbeatLoop` (a fiber) can target the same
        /// peer at the same time — without the lock two `writeAll`s interleave
        /// into one corrupt frame, and even with the write alone locked, a
        /// frame stamped before the lock could reach the socket after a
        /// higher-seq one and be dropped by the receiver's replay gate.
        /// An `Io.Mutex` rather than a spin lock: the guarded section is a
        /// blocking `writeAll`.
        write_lock: std.Io.Mutex = .init,
        /// Registry ownership starts at 1. `fanOut` / `sendHeartbeat` retain
        /// before releasing `nodes_lock`; `takeNode` transfers the registry's
        /// ref to the caller; `releaseNode` destroys at zero (issue #7 Phase A).
        refs: std.atomic.Value(u32) = .init(1),
        /// #16: at most one `outboundReadLoop` per entry (acks on the dialled fd).
        has_outbound_reader: std.atomic.Value(bool) = .init(false),
        /// #21: peer advertised `ack_v1` via `__bus_caps` (or we set after seeing
        /// that). Until true, at-least-once does **not** enter inflight for this
        /// peer (immediate at-most-once — no retry storm on old peers).
        supports_ack: std.atomic.Value(bool) = .init(false),
        /// #21: emit `degraded_peer_unsupported` at most once until reconnect.
        ack_unsupported_noted: std.atomic.Value(bool) = .init(false),
        /// Bounded send queue when `OutboundConfig.queue_capacity > 0`. Null on
        /// the sync path. Owned by this `Node`; freed in `destroyNode`.
        outbox: ?*OutboundQueue = null,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, node_id: []const u8) !Self {
        const id_copy = try allocator.dupe(u8, node_id);
        errdefer allocator.free(id_copy);
        return .{
            .allocator = allocator,
            .io = io,
            .local_bus = TypedEventBus(NetworkEvent).init(allocator),
            .topic_callbacks = std.StringHashMap(std.ArrayList(TopicHandler)).init(allocator),
            .nodes = ArrayList(*Node).init(allocator),
            .listener = null,
            .is_running = false,
            .node_id = id_copy,
            .heartbeat_thread = null,
            .fiber_group = .init,
            .peer_seqs = std.StringHashMap(u64).init(allocator),
            .peer_keys = std.StringHashMap(PeerKeyWindow).init(allocator),
            // Milliseconds since the host booted, in the low bits: a *process*
            // restart on a host that did not reboot therefore resumes ahead of
            // the counter it had reached, so peers keep accepting it. A reboot
            // moves this backwards (see `forgetPeerSeq`).
            .next_seq = std.atomic.Value(u64).init(@intCast(Time.monotonicNowMilliseconds())),
        };
    }

    /// Tear the bus down. The calling constraint is unchanged — the caller owns
    /// the bus for the duration, and `stop()` has to have drained the fibers
    /// (which `deinit` calls itself) — but the *registry* teardown no longer
    /// assumes it is the only thread in the process: it is a critical section
    /// (see `tearDownRegistry`), so a `disconnectNode` racing this one frees each
    /// entry exactly once instead of twice. The other fields (`topic_callbacks`,
    /// `peer_keys`, `local_bus`) are still unguarded: they are wiring-time state
    /// with no background reader.
    pub fn deinit(self: *Self) void {
        self.stop();
        self.allocator.free(self.node_id);
        self.local_bus.deinit();

        var cb_iter = self.topic_callbacks.iterator();
        while (cb_iter.next()) |entry| {
            entry.value_ptr.deinit(self.allocator);
            self.allocator.free(entry.key_ptr.*);
        }
        self.topic_callbacks.deinit();

        var seq_iter = self.peer_seqs.iterator();
        while (seq_iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.peer_seqs.deinit();

        var key_iter = self.peer_keys.iterator();
        while (key_iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.peer_keys.deinit();

        self.tearDownRegistry();
        if (self.reliable) |*w| w.deinit();
        self.reliable = null;
        if (self.durable_inflight) |*d| d.deinit();
        self.durable_inflight = null;
        self.* = undefined;
    }

    /// Take the whole registry out under `nodes_lock` and release what it held.
    ///
    /// The detach is the guarded half — one critical section, after which no
    /// entry is reachable from this bus via the list. Per-entry destruction is
    /// `releaseNode` (refcount): a concurrent `fanOut` that retained an entry
    /// still finishes its send, then the last release frees. A dialing
    /// `connectToNode` holds no entry — it looks its reservation up by
    /// `(id, token)` after taking the lock, finds nothing, and closes the
    /// connection it dialled (`settleConnect`).
    fn tearDownRegistry(self: *Self) void {
        self.lockNodes() catch |err| {
            // Without the lock there is no safe way to free the entries — that
            // is precisely the double free this function exists to prevent — so
            // they are left where they are and reported. Nothing else in the
            // process can still reach them once this returns: the bus is being
            // destroyed.
            std.log.err("[DistributedEventBus] registry teardown skipped: {}", .{err});
            return;
        };
        var doomed = self.nodes;
        self.nodes = ArrayList(*Node).init(self.allocator);
        self.nodes_lock.unlock(self.io);

        for (doomed.items) |node| self.releaseNode(node);
        doomed.deinit();
    }

    /// Bump `node.refs` — caller must pair with `releaseNode`. Only call while
    /// the entry is still reachable (under `nodes_lock`, or after a retain that
    /// already owns a ref).
    fn retainNode(node: *Node) void {
        _ = node.refs.fetchAdd(1, .monotonic);
    }

    /// Drop one ref; destroy when the count hits zero. Must not hold
    /// `nodes_lock` (may wait on `write_lock` inside `destroyNode`).
    fn releaseNode(self: *Self, node: *Node) void {
        if (node.refs.fetchSub(1, .release) != 1) return;
        _ = node.refs.load(.acquire);
        self.destroyNode(node);
    }

    /// Start listening for incoming connections
    ///
    /// The loops dispatched below use `Group.concurrent`, **not** `Group.async`,
    /// and that is load-bearing rather than stylistic. `std.Io.Threaded`'s
    /// `groupAsync` answers an exhausted `async_limit` by running the task body
    /// on the **calling** thread (`std/Io/Threaded.zig:2188-2191` →
    /// `groupAsyncEager`, `:2222-2226`; the limit itself defaults to
    /// `cpu_count - 1`, `:1641`). Every loop here is a `while (self.is_running)`
    /// that never returns by design, so that fallback *is* a `start()` that never
    /// returns: in the 3-node `soak-smoke` the first node consumed the Linux
    /// runner's units and the second node's heartbeat fiber never came back from
    /// `start()`. `groupConcurrent` (`:2245-2270`) has no eager path — past
    /// `concurrent_limit` (`.unlimited` by default, `:40`) it returns
    /// `error.ConcurrencyUnavailable` — which is propagated here, so a bus whose
    /// loops cannot be dispatched says so and stays down instead of hanging.
    ///
    /// The other half of why these are not `async`: `Threaded` decrements
    /// `busy_count` only once a task body *returns* (`:1802`), so a
    /// never-returning loop occupies its unit for the life of the process. At
    /// one unit that is not just "the second bus cannot start" — the entire
    /// process's `async` pool is gone, and every unrelated caller of `async`
    /// silently switches to running its work on its own thread.
    ///
    /// A raw `std.Thread` per loop — what `Cron`, `OutboxConsumer`, `WebMonitor`
    /// and `WorkerPool` do, and what `ClusterServer` (`NetworkTransport.zig`) is
    /// handed by its callers — would also dodge the pool, but `stop()` already
    /// owns these loops via `fiber_group.await`, and the loops themselves are io
    /// calls (`accept`, `std.Io.sleep`): `concurrent` keeps one teardown
    /// mechanism instead of two.
    ///
    /// Where the `ConcurrencyUnavailable` branch is and is not tested
    /// (`std.testing.io` can never produce it — the pinned-limit tests bring
    /// their own bounded `Io.Threaded`) is written down in
    /// `docs/reference/DISTRIBUTED.md` 「并发额度耗尽分支（A-8 定界）」.
    pub fn start(self: *Self, port: u16) !void {
        if (self.is_running) return;
        // A restart after `stop()` must not inherit its (expired) teardown deadline.
        self.stop_write_deadline_ms.store(0, .release);

        const address = try std.Io.net.IpAddress.parseIp4("0.0.0.0", port);
        // Same as NetworkTransport / Server: SO_REUSEADDR so stop()+start() on a
        // fixed port is not blocked by TIME_WAIT from the previous accept cycle
        // (issue #6). Zig's ListenOptions also sets SO_REUSEPORT on POSIX.
        self.listener = try address.listen(self.io, .{ .reuse_address = true });
        self.is_running = true;

        std.log.info("[DistributedEventBus] Node '{s}' listening on port {d}", .{ self.node_id, port });

        // A standalone `start(port)` has no cluster shape to judge, so this is a
        // warning and not a refusal: `ClusterBootstrap.start()` owns the
        // enforced gate (multi-node + real transport + no key =
        // `error.ClusterAuthRequired`), and a single-node bus legitimately has
        // no peer to authenticate. All this entry point can honestly do is be
        // loud, so a standalone deployment is not silently open.
        if (!self.authEnabled()) {
            std.log.warn(
                "[DistributedEventBus] node '{s}' listening on port {d} WITHOUT any credential: any host that can reach " ++
                    "this port may publish events, and every frame is trusted as whatever `source` it claims — " ++
                    "`__heartbeat` included. Call `setOwnKey` + `setPeerKey` (`ClusterBootstrap` calls " ++
                    "`setClusterSecret` for an enforced configuration).",
                .{ self.node_id, port },
            );
        } else if (self.own_key == null) {
            // Authenticated path, but this node has nothing to present: the
            // handshake can never complete, so every peer connection is refused.
            // Fail-closed is the intent — silently accepting bare frames instead
            // would be the downgrade the design forbids — but it is worth saying
            // out loud, because "the bus connects to nobody" has no obvious cause.
            std.log.warn(
                "[DistributedEventBus] node '{s}' listening on port {d} with credentials configured but no `own_key`: " ++
                    "every inbound handshake will be refused. Call `setOwnKey` from SecretsManager.",
                .{ self.node_id, port },
            );
        }

        // Members of `fiber_group`, so their lifetimes are bounded by `stop()`.
        // `concurrent` for the reason in this function's header: none of these
        // loops ever returns on its own.
        self.fiber_group.concurrent(self.io, acceptLoop, .{self}) catch |err| return self.abortStart(err);
        self.heartbeat_thread = null;
        self.fiber_group.concurrent(self.io, heartbeatLoop, .{self}) catch |err| return self.abortStart(err);

        // Start DLQ retry fiber if a DLQ has been configured.
        if (self.dlq != null and !self.dlq_retry_running) {
            self.dlq_retry_running = true;
            self.fiber_group.concurrent(self.io, dlqRetryLoop, .{self}) catch |err| {
                // The loop never ran, so its own `defer` will not clear this.
                self.dlq_retry_running = false;
                return self.abortStart(err);
            };
        }

        // Shared outbox drain (#11). Heartbeats stay on heartbeatLoop (bypass queue).
        if (self.outbound.queue_capacity > 0) {
            self.fiber_group.concurrent(self.io, outboundDrainLoop, .{self}) catch |err| {
                return self.abortStart(err);
            };
        }

        // #16: retry unacked frames even when there is no outbox drain fiber.
        if (self.reliable != null) {
            self.fiber_group.concurrent(self.io, reliableRetryLoop, .{self}) catch |err| {
                return self.abortStart(err);
            };
            // Peers connected before start() still need an outbound reader for acks.
            if (self.lockNodes()) |_| {
                var ids: std.ArrayList([]u8) = .empty;
                defer {
                    for (ids.items) |id| self.allocator.free(id);
                    ids.deinit(self.allocator);
                }
                for (self.nodes.items) |node| {
                    if (node.socket == null) continue;
                    const id = self.allocator.dupe(u8, node.id) catch continue;
                    ids.append(self.allocator, id) catch {
                        self.allocator.free(id);
                        continue;
                    };
                }
                self.nodes_lock.unlock(self.io);
                for (ids.items) |id| self.ensureOutboundReader(id);
            } else |_| {}
        }
    }

    /// Configure per-peer outboxes / delivery mode. Must be called before `start()`.
    /// When `queue_capacity > 0`, existing registry entries that lack an outbox get one.
    /// `delivery = .at_least_once` allocates an in-memory inflight window (#16).
    pub fn setOutboundConfig(self: *Self, cfg: OutboundConfig) !void {
        if (self.is_running) return error.AlreadyStarted;
        var normalized = cfg;
        if (normalized.drain_batch == 0) normalized.drain_batch = 1;
        if (normalized.drain_batch > max_drain_batch) normalized.drain_batch = max_drain_batch;
        self.outbound = normalized;

        if (self.reliable) |*w| {
            w.deinit();
            self.reliable = null;
        }
        if (self.durable_inflight) |*d| {
            d.deinit();
            self.durable_inflight = null;
        }
        if (self.metrics) |m| m.setBusReliableDurableEnabled(false);
        if (normalized.delivery == .at_least_once) {
            self.reliable = InflightWindow.init(
                self.allocator,
                normalized.max_inflight,
                normalized.max_retries,
                normalized.ack_timeout_ms,
            );
            if (normalized.durable_inflight_path) |path| {
                var durable = try DurableInflight.open(self.allocator, self.io, path);
                errdefer durable.deinit();
                const recovered = try durable.recoverInto(&self.reliable.?);
                self.durable_inflight = durable;
                if (self.metrics) |m| {
                    m.setBusReliableDurableEnabled(true);
                    m.addBusReliableDurableRecovered(recovered);
                    m.setBusReliableInflight(self.reliable.?.depth());
                }
                if (recovered > 0) {
                    std.log.info(
                        "[DEB] recovered {d} durable inflight frame(s) from {s}",
                        .{ recovered, path },
                    );
                }
            }
        }

        if (normalized.queue_capacity == 0) return;

        try self.lockNodes();
        defer self.nodes_lock.unlock(self.io);
        for (self.nodes.items) |node| {
            if (node.outbox != null) continue;
            node.outbox = try self.allocOutbox();
        }
    }

    /// Inflight depth when `delivery = .at_least_once`; else 0.
    pub fn reliableInflightDepth(self: *Self) u32 {
        self.reliable_mu.lock(self.io) catch return 0;
        defer self.reliable_mu.unlock(self.io);
        const w = self.reliable orelse return 0;
        return w.depth();
    }

    pub fn outboundConfig(self: *const Self) OutboundConfig {
        return self.outbound;
    }

    pub fn droppedQueueFull(self: *const Self) u64 {
        return self.dropped_queue_full.load(.monotonic);
    }

    /// Copy per-peer outbox depth / age / drop counters (#15). Empty when
    /// outbox mode is off. Caller owns the slice — `freePeerOutboxSnapshots`.
    pub fn snapshotPeerOutboxes(self: *Self, allocator: std.mem.Allocator) ![]PeerOutboxSnapshot {
        try self.lockNodes();
        defer self.nodes_lock.unlock(self.io);

        var list: std.ArrayList(PeerOutboxSnapshot) = .empty;
        errdefer {
            for (list.items) |s| allocator.free(s.peer_id);
            list.deinit(allocator);
        }

        const now = Time.monotonicNowMilliseconds();
        for (self.nodes.items) |node| {
            const box = node.outbox orelse continue;
            const id_copy = try allocator.dupe(u8, node.id);
            errdefer allocator.free(id_copy);
            try list.append(allocator, .{
                .peer_id = id_copy,
                .depth = box.depth(),
                .oldest_queued_ms = box.oldestQueuedMs(now) orelse 0,
                .dropped_queue_full = box.dropped_full.load(.monotonic),
            });
        }
        return try list.toOwnedSlice(allocator);
    }

    /// Unwind a `start()` that could not dispatch one of its loops, so a failed
    /// `start()` leaves the bus exactly as it was found: not running, listener
    /// closed, and nothing of its own still executing behind the caller's back.
    fn abortStart(self: *Self, err: std.Io.ConcurrentError) std.Io.ConcurrentError {
        self.is_running = false;
        if (self.listener) |*l| {
            // Wake only, close after the drain: an accept loop that *was*
            // dispatched may be between its `is_running` check and `accept()`,
            // and accept on a closed fd answers EBADF — a panic in `std.Io`,
            // not a catchable error (see `sockread.wakeListener`).
            sockread.wakeListener(l);
        }
        self.fiber_group.await(self.io) catch |await_err| {
            std.log.err("[DistributedEventBus] fiber drain after a failed start: {}", .{await_err});
        };
        if (self.listener) |*l| {
            l.deinit(self.io);
            self.listener = null;
        }
        // `warn`, not `err`, for the same reason `acceptLoop`'s rejected
        // connection is a `warn`: the caller has the error in hand and is the
        // party that can act on it, and Zig's test runner fails the whole run
        // when a test logs at `err` — so an `err` here would make this path
        // untestable.
        std.log.warn("[DistributedEventBus] node '{s}': loops not dispatched: {}", .{ self.node_id, err });
        return err;
    }

    pub fn stop(self: *Self) void {
        self.is_running = false;
        // Publish the shared write deadline **before** anything waits: a writer
        // parked on a peer that stopped reading (it holds that node's
        // `write_lock`, which `destroyNode` needs) re-reads this on every poll
        // slice, so teardown is bounded by `stop_write_grace_ms` rather than by
        // the peer. First `stop()` wins (`deinit` calls it again).
        const deadline = @max(1, Time.monotonicNowMilliseconds() + @as(i64, self.stop_write_grace_ms));
        _ = self.stop_write_deadline_ms.cmpxchgStrong(0, deadline, .acq_rel, .acquire);
        self.heartbeat_thread = null;
        if (self.listener) |*l| {
            // Wake only, close after the drain — the same EBADF race as
            // `abortStart` above: closing now could put an accept that already
            // passed its `is_running` check onto a closed fd, which `std.Io`
            // punishes with a panic, not an error.
            sockread.wakeListener(l);
        }
        // Drain every member of `fiber_group` — the accept / heartbeat / DLQ
        // loops and the per-connection handlers. `Group.await` covers both
        // dispatch forms: `groupConcurrent` increments the same `num_running`
        // the `async` path does (`std/Io/Threaded.zig:2269-2275`), which is why
        // switching the loops from `async` to `concurrent` left this unchanged.
        // Idempotent.
        self.fiber_group.await(self.io) catch |err| std.log.err("[DEB] Fiber await failed: {}", .{err});
        // The accept loop is gone for sure now — closing the listener is
        // race-free from here on.
        if (self.listener) |*l| {
            l.deinit(self.io);
            self.listener = null;
        }
    }

    /// Apply `inbound_idle_timeout_ms` as `SO_RCVTIMEO` — to an accepted
    /// connection in `handleConnection`, and to the socket `connectToNode` just
    /// opened, because the dialer's first read is also a read that a peer can
    /// simply never answer.
    ///
    /// This is `sockread.setRecvTimeout`'s option with one deliberate
    /// difference: a failure is **logged and survived**. That helper's own
    /// `catch` cannot fire, because `std.posix.setsockopt` maps `EINVAL` to
    /// `unreachable` — and macOS answers `EINVAL` for `SO_RCVTIMEO` on an
    /// AF_UNIX socket whose peer end has already closed, which is exactly the
    /// "connected, then vanished" peer this bound is about. Calling the helper
    /// from the bus would turn that peer into a panic instead of a dropped
    /// connection. The peer being already gone is also why a failure here is
    /// benign: the next read returns EOF immediately.
    fn applyRecvTimeout(self: *Self, conn: std.Io.net.Stream) void {
        const timeout_ms = self.inbound_idle_timeout_ms;
        if (timeout_ms == 0) return;
        const tv = std.posix.timeval{
            .sec = @intCast(timeout_ms / 1000),
            .usec = @intCast((timeout_ms % 1000) * 1000),
        };
        const rc = std.posix.system.setsockopt(
            conn.socket.handle,
            std.posix.SOL.SOCKET,
            std.posix.SO.RCVTIMEO,
            &tv,
            @sizeOf(std.posix.timeval),
        );
        if (rc != 0) {
            std.log.warn(
                "[DEB] SO_RCVTIMEO ({d} ms) not applied (errno {s}): a peer that connects and then says nothing can hold this connection",
                .{ timeout_ms, @tagName(std.posix.errno(rc)) },
            );
        }
    }

    /// Apply `outbound_send_timeout_ms` as `SO_SNDTIMEO` to a socket this bus
    /// writes frames on: the one `connectToNode` dialled, and the accepted side
    /// of `handleConnection` (its handshake replies are writes too). The mirror
    /// of `applyRecvTimeout`, and the same shape as the bound Raft's transport
    /// puts on both directions of an RPC (`RaftTransport.handleConnection`).
    ///
    /// It is `sockread.setSendTimeout`'s option with the same deliberate
    /// difference `applyRecvTimeout` documents: a rejected option is **logged and
    /// survived**, because `std.posix.setsockopt` maps `EINVAL` to `unreachable`
    /// and macOS answers `EINVAL` for the socket options on an `AF_UNIX` socket
    /// whose peer end is already gone. A peer that is already gone is also why
    /// surviving is safe: the next write returns `EPIPE`/`ECONNRESET` on its own.
    ///
    /// What the bound buys is not throughput but bounded teardown. A write that
    /// stalls comes back `EAGAIN`, which `sockread.writeFull` reports as
    /// `error.WriteTimeout` (that is why `sendEventFrame` writes through the raw
    /// helper — see its comment), so the send fails on the ordinary
    /// failure path, the node's `write_lock` is released, and
    /// `disconnectNode`/`deinit` can finish instead of waiting for a peer that
    /// will never read.
    fn applySendTimeout(self: *Self, conn: std.Io.net.Stream) void {
        // The socket always carries the short slice `writeWire` relies on (even
        // with the idle bound off): it is what turns a peer that stopped reading
        // into an `EAGAIN` the write loop can check its deadlines on. The idle
        // bound itself (`outbound_send_timeout_ms`) is enforced by the loop.
        const timeout_ms: u32 = if (self.outbound_send_timeout_ms == 0)
            sockread.write_slice_ms
        else
            @min(self.outbound_send_timeout_ms, sockread.write_slice_ms);
        const tv = std.posix.timeval{
            .sec = @intCast(timeout_ms / 1000),
            .usec = @intCast((timeout_ms % 1000) * 1000),
        };
        const rc = std.posix.system.setsockopt(
            conn.socket.handle,
            std.posix.SOL.SOCKET,
            std.posix.SO.SNDTIMEO,
            &tv,
            @sizeOf(std.posix.timeval),
        );
        if (rc != 0) {
            std.log.warn(
                "[DEB] SO_SNDTIMEO ({d} ms) not applied (errno {s}): a peer that stops reading can park a writer, and every teardown of this node waits for it",
                .{ timeout_ms, @tagName(std.posix.errno(rc)) },
            );
        }
    }

    fn acceptLoop(self: *Self) void {
        var accept_errors: u64 = 0;
        while (self.is_running) {
            if (self.listener) |*l| {
                const plain_conn = l.accept(self.io) catch |err| {
                    accept_errors += 1;
                    // The `continue` below is a busy loop whenever `accept` keeps
                    // failing, and a spinning accept thread starves every other
                    // node in the process. The count is what tells that apart
                    // from a merely idle loop: a failing loop then shows up as a
                    // number instead of as silence. First few and every 1000th,
                    // so the counter cannot itself become the flood; the
                    // `std.log.err` below is the unthrottled signal.
                    if (accept_errors <= 5 or accept_errors % 1000 == 0) {
                        std.log.warn("[DistributedEventBus] node '{s}': accept error #{d}: {s}", .{ self.node_id, accept_errors, @errorName(err) });
                    }
                    if (self.is_running) {
                        std.log.err("[DistributedEventBus] Accept error: {}", .{err});
                    }
                    continue;
                };
                const conn = self.stream_factory.wrapInbound(self.stream_factory.ctx, plain_conn) catch |err| {
                    std.log.warn("[DistributedEventBus] inbound stream wrap failed: {}", .{err});
                    plain_conn.close(self.io);
                    continue;
                };

                // Handle connection in the shared group. Use `concurrent` (not
                // `async`): handleConnection blocks on peer reads, and `async`'s
                // eager fallback at async_limit would run it on the accept
                // thread and freeze the accept loop.
                self.fiber_group.concurrent(self.io, handleConnection, .{ self, conn }) catch |err| {
                    std.log.warn("[DistributedEventBus] connection rejected (concurrent limit): {}", .{err});
                    conn.close(self.io);
                    continue;
                };
            }
        }
    }

    fn heartbeatLoop(self: *Self) void {
        while (self.is_running) {
            // Send heartbeat to all connected nodes (disabled)
            self.sendHeartbeat();
            // The interval a healthy peer is *quiet* for, which is why the
            // inbound idle bound is an order of magnitude larger.
            std.Io.sleep(self.io, .{ .nanoseconds = @as(u64, heartbeat_interval_ms) * 1_000_000 }, .real) catch break;
        }
    }

    fn sendHeartbeat(self: *Self) void {
        const now = Time.monotonicNowSeconds();
        // Same retain/unlock/send/release shape as `fanOut` (#7 Phase A).
        var stack_buf: [64]*Node = undefined;
        var heap_buf: ?[]*Node = null;
        defer if (heap_buf) |b| self.allocator.free(b);

        self.lockNodes() catch return;
        const n = self.nodes.items.len;
        const targets: []*Node = if (n <= stack_buf.len) blk: {
            break :blk stack_buf[0..n];
        } else blk: {
            heap_buf = self.allocator.alloc(*Node, n) catch {
                self.nodes_lock.unlock(self.io);
                std.log.err("[DistributedEventBus] heartbeat snapshot alloc failed", .{});
                return;
            };
            break :blk heap_buf.?;
        };
        for (self.nodes.items, 0..) |node, i| {
            retainNode(node);
            targets[i] = node;
        }
        self.nodes_lock.unlock(self.io);

        defer for (targets) |node| self.releaseNode(node);
        for (targets) |node| {
            if (node.socket != null) {
                self.sendFramed(node, "__heartbeat", self.node_id, now) catch |err| {
                    std.log.warn("[DistributedEventBus] Heartbeat failed to node {s}: {}", .{ node.id, err });
                };
            }
        }
    }

    /// The next `"seq"` this node stamps on an outbound frame. Atomic because
    /// `publish` is called from arbitrary threads while `heartbeatLoop` stamps
    /// its own frames from a fiber; and it is only ever called **under the
    /// per-node write lock** (`sendFramed`), so the number a frame carries
    /// always reflects the order that frame left the connection — the
    /// receiver's replay gate (`acceptSeq`) requires exactly that. One global
    /// counter is the simplest way to be strictly increasing per receiver.
    fn nextSeq(self: *Self) u64 {
        return self.next_seq.fetchAdd(1, .monotonic) + 1;
    }

    /// Write one event frame to `node`'s socket — the single funnel for every
    /// peer-bound byte the bus sends (`publish`, `heartbeatLoop`).
    ///
    /// The replay `"seq"` is stamped **here, under the write lock**, not at the
    /// `publish` call site: the receiver keeps the highest seq it has accepted
    /// per source and drops any frame that does not move that forward
    /// (`acceptSeq`). A frame that drew its seq early but reached the socket
    /// late would invert the wire order, read as a replay, and be silently
    /// dropped — the stream survives, the event does not. Stamping inside the
    /// lock makes wire order and seq order the same thing per connection, and
    /// serialization plus the MAC move in with it because both embed the seq.
    ///
    /// The lock does for ordering what framing did for integrity: two
    /// `writeAll`s can no longer interleave *inside* a frame (a corrupt frame
    /// fails the MAC and drops the connection), and two frames can no longer
    /// swap *positions* on the wire.
    ///
    /// The `node.socket` check also lives inside the lock: a concurrent
    /// quarantine (`recordSendFailure`) or `disconnectNode` takes the socket out
    /// from under it (`takeNodeSocket`), and writing a stale handle would be an
    /// fd-reuse hazard, not just an error.
    fn sendFramed(self: *Self, node: *Node, topic: []const u8, payload: []const u8, timestamp: i64) !void {
        // Fresh seq must be drawn *under* write_lock (FIX2); never pass a
        // pre-drawn seq here — concurrent publishers would invert wire order.
        try self.sendFramedWithSeq(node, topic, payload, timestamp, null, true);
    }

    /// Wire one frame. `seq_override = null` draws `nextSeq()` under the write
    /// lock (normal send). Non-null is for #16 retries / explicit seq (same
    /// seq must leave the socket again). `track_inflight` is false for retries
    /// (already in the window) and for `__bus_ack` itself.
    fn sendFramedWithSeq(
        self: *Self,
        node: *Node,
        topic: []const u8,
        payload: []const u8,
        timestamp: i64,
        seq_override: ?u64,
        track_inflight: bool,
    ) !void {
        var stamped: u64 = undefined;
        {
            node.write_lock.lock(self.io) catch return error.WriteLockUnavailable;
            defer node.write_lock.unlock(self.io);

            const sock = node.socket orelse return error.NotConnected;
            stamped = seq_override orelse self.nextSeq();
            const event = NetworkEvent{
                .topic = topic,
                .payload = payload,
                .source_node = self.node_id,
                .timestamp = timestamp,
                .seq = stamped,
            };
            const json = try serializeEventAlloc(self.allocator, event);
            defer self.allocator.free(json);
            try self.sendEventFrame(sock, json);
        }
        // Track outside write_lock (reliable_mu must not nest under write_lock).
        if (track_inflight) self.maybeTrackAfterSend(node.id, stamped, topic, payload, timestamp);
    }

    fn shouldTrackTopic(topic: []const u8) bool {
        if (std.mem.eql(u8, topic, "__heartbeat")) return false;
        if (std.mem.eql(u8, topic, ReliableDelivery.ack_topic)) return false;
        if (std.mem.eql(u8, topic, ReliableDelivery.caps_topic)) return false;
        return true;
    }

    fn peerSupportsAck(self: *Self, peer_id: []const u8) bool {
        self.lockNodes() catch return false;
        defer self.nodes_lock.unlock(self.io);
        for (self.nodes.items) |node| {
            if (std.mem.eql(u8, node.id, peer_id)) {
                return node.supports_ack.load(.acquire);
            }
        }
        return false;
    }

    fn markPeerSupportsAck(self: *Self, peer_id: []const u8) void {
        self.lockNodes() catch return;
        defer self.nodes_lock.unlock(self.io);
        for (self.nodes.items) |node| {
            if (std.mem.eql(u8, node.id, peer_id)) {
                node.supports_ack.store(true, .release);
                node.ack_unsupported_noted.store(false, .monotonic);
                return;
            }
        }
    }

    fn notePeerUnsupportedOnce(self: *Self, peer_id: []const u8) void {
        self.lockNodes() catch return;
        defer self.nodes_lock.unlock(self.io);
        for (self.nodes.items) |node| {
            if (!std.mem.eql(u8, node.id, peer_id)) continue;
            if (node.supports_ack.load(.acquire)) return;
            const first = node.ack_unsupported_noted.swap(true, .monotonic) == false;
            if (first) {
                if (self.metrics) |m| m.incBusReliableDegradedPeerUnsupported();
                std.log.info(
                    "[DEB] at-least-once degraded for peer '{s}': no ack_v1 (mixed mesh / old peer)",
                    .{peer_id},
                );
            }
            return;
        }
    }

    fn writeCapsOnConn(self: *Self, conn: std.Io.net.Stream) void {
        if (self.reliable == null) return;
        const event = NetworkEvent{
            .topic = ReliableDelivery.caps_topic,
            .payload = ReliableDelivery.caps_payload_ack_v1,
            .source_node = self.node_id,
            .timestamp = Time.monotonicNowMilliseconds(),
            .seq = self.nextSeq(),
        };
        const json = serializeEventAlloc(self.allocator, event) catch return;
        defer self.allocator.free(json);
        self.sendEventFrame(conn, json) catch |err| {
            std.log.debug("[DEB] __bus_caps write failed: {}", .{err});
        };
    }

    fn sendCapsToPeer(self: *Self, peer_id: []const u8) void {
        if (self.reliable == null) return;
        const sock = self.socketForPeer(peer_id) orelse return;
        self.writeCapsOnConn(sock);
    }

    fn handleCapsFrame(self: *Self, event: NetworkEvent, conn: ?std.Io.net.Stream) void {
        if (!std.mem.eql(u8, event.payload, ReliableDelivery.caps_payload_ack_v1)) return;
        self.markPeerSupportsAck(event.source_node);
        // Reply so the advertiser learns we also speak ack_v1.
        if (conn) |c| self.writeCapsOnConn(c);
    }

    fn maybeTrackAfterSend(
        self: *Self,
        peer_id: []const u8,
        seq: u64,
        topic: []const u8,
        payload: []const u8,
        timestamp: i64,
    ) void {
        if (self.reliable == null) return;
        if (!shouldTrackTopic(topic)) return;
        // #21: no inflight / retry until the peer advertised ack_v1.
        if (!self.peerSupportsAck(peer_id)) {
            self.notePeerUnsupportedOnce(peer_id);
            return;
        }
        self.reliable_mu.lock(self.io) catch return;
        defer self.reliable_mu.unlock(self.io);
        const w = &(self.reliable orelse return);
        const tracked = w.track(seq, peer_id, topic, payload, timestamp) catch |err| {
            std.log.warn("[DEB] inflight track failed seq={d}: {}", .{ seq, err });
            return;
        };
        if (!tracked) {
            if (self.metrics) |m| m.incBusReliableDegradedInflightFull();
        } else if (self.durable_inflight) |*d| {
            if (w.by_seq.get(seq)) |frame| {
                d.appendTrack(seq, peer_id, topic, payload, timestamp, frame.attempts, frame.next_attempt_ms) catch |err| {
                    std.log.warn("[DEB] durable inflight append failed seq={d}: {}", .{ seq, err });
                };
            }
        }
        if (self.metrics) |m| m.setBusReliableInflight(w.depth());
    }

    /// Write `__bus_ack` on the connection that just delivered a frame. Prefer
    /// this over the registry path: inbound accepts are not installed as
    /// `Node.socket`, so `sendFramed` to the peer id often has nowhere to go.
    fn writeAckOnConn(self: *Self, conn: std.Io.net.Stream, seq: u64) void {
        if (self.reliable == null) return;
        var buf: [32]u8 = undefined;
        const payload = ReliableDelivery.formatAckPayload(&buf, seq);
        const event = NetworkEvent{
            .topic = ReliableDelivery.ack_topic,
            .payload = payload,
            .source_node = self.node_id,
            .timestamp = Time.monotonicNowMilliseconds(),
            .seq = self.nextSeq(),
        };
        const json = serializeEventAlloc(self.allocator, event) catch return;
        defer self.allocator.free(json);
        // Best-effort ack: a failed write just means the publisher will retry.
        self.sendEventFrame(conn, json) catch |err| {
            std.log.debug("[DEB] __bus_ack write failed seq={d}: {}", .{ seq, err });
        };
    }

    fn applyInboundAck(self: *Self, payload: []const u8) void {
        const seq = ReliableDelivery.parseAckPayload(payload) orelse return;
        self.reliable_mu.lock(self.io) catch return;
        defer self.reliable_mu.unlock(self.io);
        const w = &(self.reliable orelse return);
        if (w.ack(seq)) {
            if (self.durable_inflight) |*d| {
                d.appendAck(seq) catch |err| {
                    std.log.warn("[DEB] durable inflight ack append failed seq={d}: {}", .{ seq, err });
                };
                if (d.maybeCompact(w)) {
                    if (self.metrics) |m| m.incBusReliableDurableCompact();
                }
            }
            if (self.metrics) |m| {
                m.incBusReliableAcked();
                m.setBusReliableInflight(w.depth());
            }
        }
    }

    /// Read the dialled socket for `__bus_ack` (and other peer frames). Needed
    /// because acks travel back on the same TCP connection the publisher wrote.
    fn outboundReadLoop(self: *Self, peer_id: []u8) void {
        defer self.allocator.free(peer_id);
        var msg_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer msg_arena.deinit();
        var body = ArrayList(u8).init(self.allocator);
        defer body.deinit();

        while (self.is_running) {
            const sock = self.socketForPeer(peer_id) orelse {
                std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(20), .real) catch break;
                continue;
            };
            var len_buf: [4]u8 = undefined;
            sockread.readFull(sock, &len_buf) catch {
                std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(20), .real) catch break;
                continue;
            };
            const body_len = std.mem.readInt(u32, &len_buf, .big);
            if (body_len == 0 or body_len > max_frame_size) break;
            body.resize(body_len) catch break;
            sockread.readFull(sock, body.items) catch break;

            const data = blk: {
                if (self.authEnabled()) {
                    const keys = self.peerKey(peer_id) orelse break;
                    break :blk openEventFrameWindowed(keys, body.items) orelse continue;
                }
                break :blk openEventFrame(null, body.items) orelse continue;
            };
            const ma = msg_arena.allocator();
            const maybe_event = parseEvent(ma, data) catch {
                _ = msg_arena.reset(.retain_capacity);
                continue;
            };
            if (maybe_event) |event| {
                if (std.mem.eql(u8, event.topic, ReliableDelivery.ack_topic)) {
                    self.applyInboundAck(event.payload);
                } else if (std.mem.eql(u8, event.topic, ReliableDelivery.caps_topic)) {
                    // Caps on the dialled fd: mark peer; no reply loop (we already hello'd).
                    if (std.mem.eql(u8, event.payload, ReliableDelivery.caps_payload_ack_v1)) {
                        self.markPeerSupportsAck(event.source_node);
                    }
                } else if (!std.mem.eql(u8, event.topic, "__heartbeat")) {
                    // App frames on the dialled socket (unusual one-way mesh).
                    switch (self.admitInbound(event, self.authEnabled())) {
                        .dispatch => {
                            self.publishToTopic(event);
                            self.local_bus.publish(event);
                        },
                        else => {},
                    }
                }
            }
            _ = msg_arena.reset(.retain_capacity);
        }
    }

    fn socketForPeer(self: *Self, peer_id: []const u8) ?std.Io.net.Stream {
        self.lockNodes() catch return null;
        defer self.nodes_lock.unlock(self.io);
        for (self.nodes.items) |node| {
            if (std.mem.eql(u8, node.id, peer_id)) return node.socket;
        }
        return null;
    }

    fn ensureOutboundReader(self: *Self, peer_id: []const u8) void {
        if (self.reliable == null) return;
        if (!self.is_running) return;
        self.lockNodes() catch return;
        var node_ptr: ?*Node = null;
        for (self.nodes.items) |node| {
            if (!std.mem.eql(u8, node.id, peer_id)) continue;
            if (node.socket == null) break;
            if (node.has_outbound_reader.swap(true, .acq_rel)) break;
            node_ptr = node;
            break;
        }
        self.nodes_lock.unlock(self.io);
        const node = node_ptr orelse return;
        const id = self.allocator.dupe(u8, node.id) catch {
            node.has_outbound_reader.store(false, .release);
            return;
        };
        self.fiber_group.concurrent(self.io, outboundReadLoop, .{ self, id }) catch {
            self.allocator.free(id);
            node.has_outbound_reader.store(false, .release);
        };
    }

    /// The teardown half of `sendFramed`'s lock contract: take ownership of
    /// `node`'s socket, nulling the field and handing the handle to **exactly one**
    /// caller.
    ///
    /// Every path that used to close `node.socket` did it through a handle it had
    /// read earlier and without the lock, so two failure paths racing on one dead
    /// connection both closed the same fd, and a teardown could close the fd a
    /// `sendFramed` was writing on — the `close` half of the fd-reuse hazard that
    /// function's own comment describes for writes. POSIX offers no "close only if
    /// it is still mine", so ownership has to be decided here: under the write
    /// lock, where `sendFramed` cannot be mid-write, and by a `swap`-style take
    /// (`orelse return null`) that only one caller can win.
    ///
    /// Closing is then the winner's business, outside the lock — the same reason
    /// the lock is an `Io.Mutex` and not a spin lock: the guarded section is a
    /// blocking `writeAll`, and a blocking `close` has no business waiting inside
    /// it.
    ///
    /// A lock that cannot be acquired (the `Io.Mutex` is cancelable) returns null
    /// *without touching anything*: the node keeps its socket and a later teardown
    /// can still take it. That is the safe side of the two ways this can go wrong —
    /// never close twice, never close a handle nobody took. One caller leaks on
    /// that path and only that one: `disconnectNode` unlinks the node regardless,
    /// so a canceled take there leaves the fd to the process rather than closing a
    /// socket a `sendFramed` may still hold.
    fn takeNodeSocket(self: *Self, node: *Node) ?std.Io.net.Stream {
        node.write_lock.lock(self.io) catch return null;
        const sock = node.socket orelse {
            node.write_lock.unlock(self.io);
            return null;
        };
        node.socket = null;
        node.has_outbound_reader.store(false, .release);
        node.write_lock.unlock(self.io);
        return sock;
    }

    /// Close `node`'s socket, at most once, whatever races with it: the single
    /// funnel for `recordSendFailure`'s quarantine, `disconnectNode` and
    /// `deinit`. Idempotent by construction — a second call finds no socket to
    /// take, so there is no second `close` of anything.
    ///
    /// The `write_lock` it waits on cannot be held while `nodes_lock` is held by
    /// this thread (lock order: `nodes_lock` before `write_lock`), which is why
    /// the one caller that reaches it from inside a walk — the quarantine in
    /// `recordSendFailure` — does not park there: no other writer can be inside
    /// the registry at the same time.
    fn closeNodeSocket(self: *Self, node: *Node) void {
        if (self.takeNodeSocket(node)) |sock| sock.close(self.io);
    }

    /// Take `nodes_lock`, reporting a lock that cannot be acquired instead of
    /// pretending the registry is empty. An `Io.Mutex` is cancelable, so this
    /// returns an error rather than blocking forever; callers decide whether the
    /// work is skippable (`publish` still dispatches locally) or fatal
    /// (`connectToNode` cannot register the node at all).
    fn lockNodes(self: *Self) !void {
        self.nodes_lock.lock(self.io) catch |err| {
            std.log.err("[DistributedEventBus] node registry lock unavailable: {}", .{err});
            return error.NodeRegistryLockUnavailable;
        };
    }

    /// Take `node_id` out of the topology — the registry entry **and** the hash
    /// ring — transferring the registry's refcount to the caller (`releaseNode`
    /// to finish). A second caller finds nothing. Ring mutation stays under
    /// `nodes_lock` so it cannot race `fanOut`'s route read.
    fn takeNode(self: *Self, node_id: []const u8) ?*Node {
        self.lockNodes() catch return null;
        defer self.nodes_lock.unlock(self.io);
        for (self.nodes.items, 0..) |node, i| {
            if (std.mem.eql(u8, node.id, node_id)) {
                if (self.partitioner) |p| {
                    p.removeNode(node_id);
                    if (self.metrics) |m| m.setPartitionCount(@intCast(p.ringSize()));
                }
                return self.nodes.swapRemove(i);
            }
        }
        return null;
    }

    /// The entry registered for `node_id`, or null. `nodes_lock` must be held —
    /// the walk dereferences entries a concurrent remover frees.
    fn findNodeLocked(self: *Self, node_id: []const u8) ?*Node {
        for (self.nodes.items) |node| {
            if (std.mem.eql(u8, node.id, node_id)) return node;
        }
        return null;
    }

    /// Add `node_id` to the routing ring if it is not already there. The caller
    /// holds `nodes_lock` (the lock `fanOut` computes routes under), so the ring
    /// is not read while it is written.
    fn addToRingLocked(self: *Self, node_id: []const u8) void {
        const p = self.partitioner orelse return;
        if (p.nodes.contains(node_id)) return;
        p.addNode(node_id) catch |err| {
            std.log.err("[DistributedEventBus] Failed to add node {s} to partitioner: {}", .{ node_id, err });
            return;
        };
        if (self.metrics) |m| m.setPartitionCount(@intCast(p.ringSize()));
    }

    /// Heap-allocate one registry entry, append it and put it in the ring, all
    /// under `nodes_lock`. The caller owns the socket on failure — nothing is
    /// registered unless the whole thing succeeds.
    fn registerNode(self: *Self, node_id: []const u8, address: std.Io.net.IpAddress, socket: ?std.Io.net.Stream) !*Node {
        try self.lockNodes();
        defer self.nodes_lock.unlock(self.io);
        return self.appendNodeLocked(node_id, address, socket, 0);
    }

    /// The body of `registerNode`/`reserveNode`, with `nodes_lock` held by the
    /// caller: allocate the entry, append it and put it in the ring. It carries
    /// no duplicate check — `reserveNode` is where "one id, one entry" is
    /// enforced.
    ///
    /// `reservation` is 0 for an entry that is usable at once (a socket was
    /// handed in) and the caller's token for one that is still being dialled.
    fn appendNodeLocked(
        self: *Self,
        node_id: []const u8,
        address: std.Io.net.IpAddress,
        socket: ?std.Io.net.Stream,
        reservation: u64,
    ) !*Node {
        const node = try self.allocator.create(Node);
        errdefer self.allocator.destroy(node);
        const id_copy = try self.allocator.dupe(u8, node_id);
        errdefer self.allocator.free(id_copy);

        node.* = .{
            .id = id_copy,
            .address = address,
            .socket = socket,
            .last_seen = Time.monotonicNowSeconds(),
            .reservation = reservation,
            .refs = .init(1),
            .outbox = null,
        };
        errdefer if (node.outbox) |q| {
            q.deinit();
            self.allocator.destroy(q);
        };

        if (self.outbound.queue_capacity > 0) {
            node.outbox = try self.allocOutbox();
        }

        try self.nodes.append(node);
        // The entry is reachable from the registry from here on, so the ring has
        // to know about it too — a route that names a node `fanOut` cannot find
        // is the "unreachable, falling back to broadcast" warning path.
        self.addToRingLocked(id_copy);
        return node;
    }

    /// Create the entry `connectToNode` will dial for — **before** the dial —
    /// and return its reservation token; null when this caller must not dial.
    ///
    /// This is the fix for the window `connectToNode` used to leave open between
    /// its duplicate scan and its registration: the dial is blocking and cannot
    /// happen under `nodes_lock`, so two callers for one id both found nothing in
    /// their scans, both dialled and both registered — two entries for one id,
    /// with two independent `write_lock`s (which is what breaks the per-node
    /// serialisation the rest of this file assumes) and one of them an orphan
    /// nobody routes to and nobody disconnects. Reserving first closes the window
    /// at its source: the second caller's scan finds the first caller's *entry*,
    /// not its absence.
    ///
    /// Null is that "somebody else owns this id" outcome, in either of the two
    /// shapes it can take — an entry that is already connected, or a reservation
    /// another caller is still dialling. Both are handled the same way: the ring
    /// is reconciled (the same work the scan in `connectToNode` does) and the
    /// caller returns without touching the network. Nothing is returned to the
    /// caller but the token, on purpose: the entry may be gone by the time the
    /// dial finishes, so ownership is decided by `(id, token)` later
    /// (`settleConnect`) rather than by a pointer the caller would have to keep
    /// alive.
    fn reserveNode(self: *Self, node_id: []const u8, address: std.Io.net.IpAddress) !?u64 {
        try self.lockNodes();
        defer self.nodes_lock.unlock(self.io);

        if (self.findNodeLocked(node_id) != null) {
            self.addToRingLocked(node_id);
            return null;
        }

        const token = self.next_reservation;
        // 2^64 connects would wrap; skipping 0 keeps every live reservation
        // non-zero, which is how an entry reads as "reserved" everywhere else.
        self.next_reservation = if (token == std.math.maxInt(u64)) 1 else token + 1;
        _ = try self.appendNodeLocked(node_id, address, null, token);
        return token;
    }

    /// The second half of `connectToNode`, under `nodes_lock`: hand the dialled
    /// connection to the entry this caller reserved, or close it.
    ///
    /// The lookup is by `(id, token)` and not by a pointer, because the entry may
    /// have been removed while the dial ran — `disconnectNode`, `deinit` — and
    /// its storage freed; the allocator is free to hand the same address to
    /// another entry. The token is unique to this reservation and is cleared by
    /// nothing else, so "found" means "still mine" and "not found" means a
    /// teardown won the race.
    ///
    /// A teardown winning is not an error: the removal is the newer decision, so
    /// this connection is closed rather than re-registered behind it — which is
    /// also what keeps it from becoming an orphan connection (and an orphan fd).
    /// `stream` is null on every dial/handshake failure, and that case still
    /// installs: the entry stays, tracked for routing and unreachable, exactly
    /// the state `connectToNode` has always left behind for a peer it could not
    /// reach.
    fn settleConnect(self: *Self, node_id: []const u8, token: u64, stream: ?std.Io.net.Stream) void {
        self.lockNodes() catch {
            // Nothing can be registered without the registry lock, and a
            // connection nobody tracks is worse than no connection.
            if (stream) |s| s.close(self.io);
            return;
        };

        var spawn_reader_for: ?[]const u8 = null;
        defer {
            self.nodes_lock.unlock(self.io);
            // Outside nodes_lock: ensureOutboundReader takes it again.
            if (spawn_reader_for) |id| {
                self.ensureOutboundReader(id);
                // #21: advertise ack_v1 so peer can mark supports_ack (and reply).
                self.sendCapsToPeer(id);
            }
        }

        for (self.nodes.items) |node| {
            if (node.reservation != token or !std.mem.eql(u8, node.id, node_id)) continue;
            // The install sits under the node's own write lock: `node.socket` is
            // owned by it (`sendFramed` reads it, `takeNodeSocket` takes it), and
            // this is the documented `nodes_lock` → `write_lock` order, not an
            // inversion. A reserved entry has no socket, so no writer can be
            // inside that lock for long.
            node.write_lock.lock(self.io) catch {
                // A cancelable lock that will not be taken leaves the entry
                // tracked-but-unconnected; clearing the reservation keeps it from
                // reading as "a dial is in flight" forever.
                if (stream) |s| s.close(self.io);
                node.reservation = 0;
                return;
            };
            node.socket = stream;
            node.reservation = 0;
            node.last_seen = Time.monotonicNowSeconds();
            // Fresh connection: wait for caps before inflight (#21).
            node.supports_ack.store(false, .release);
            node.ack_unsupported_noted.store(false, .monotonic);
            node.write_lock.unlock(self.io);
            // #16: dialled sockets must be read for `__bus_ack` (and peer frames).
            if (stream != null) spawn_reader_for = node.id;
            return;
        }

        // The reservation is gone: a `disconnectNode`/`deinit` removed the entry
        // while this caller was dialling, and that removal stands.
        if (stream) |s| s.close(self.io);
    }

    /// Close and free an entry whose refcount has already hit zero. Called
    /// only from `releaseNode`, **without** `nodes_lock` (`closeNodeSocket`
    /// waits on `write_lock`).
    fn destroyNode(self: *Self, node: *Node) void {
        self.closeNodeSocket(node);
        if (node.outbox) |q| {
            q.deinit();
            self.allocator.destroy(q);
            node.outbox = null;
        }
        self.allocator.free(node.id);
        self.allocator.destroy(node);
    }

    fn allocOutbox(self: *Self) !*OutboundQueue {
        const cap = roundOutboundCapacity(self.outbound.queue_capacity);
        const q = try self.allocator.create(OutboundQueue);
        errdefer self.allocator.destroy(q);
        q.* = try OutboundQueue.init(self.allocator, self.io, cap);
        return q;
    }

    /// One bounded wire write: **idle** bound `outbound_send_timeout_ms` (no byte
    /// accepted for that long → `error.WriteTimeout`; 0 = off) plus the shared
    /// teardown deadline `stop()` publishes (`stop_write_grace_ms`). Never blocks
    /// in `send` past one slice — see `sockread.writeFullDeadline` for why `SO_SNDTIMEO` alone
    /// is not enough (issue #27).
    fn writeWire(self: *Self, sock: std.Io.net.Stream, bytes: []const u8) sockread.WriteError!void {
        return sockread.writeFullDeadline(sock, bytes, .{
            .idle_ms = self.outbound_send_timeout_ms,
            .stop_deadline = &self.stop_write_deadline_ms,
        });
    }

    /// Frame `json` for the wire (see the wire-format comment at the top of this
    /// file) and write it with a single `writeAll`-style loop, so the whole
    /// message — MAC included — leaves as one call. The write goes through
    /// `writeWire` (`sockread.writeFullDeadline`), which is the only form that
    /// reports a stalled write as `error.WriteTimeout` instead of aborting inside
    /// std — see the comment at the write below. The MAC is keyed with **this node's own
    /// key**: the peer verifies it with `peer_keys[self.node_id]`, i.e. with the
    /// credential the handshake already proved for this connection.
    ///
    /// The frame is built in one heap buffer sized for this event. The old send
    /// path rendered into a fixed `[4096]u8` scratch array and wrote whatever
    /// came out; `serializeEvent` reports overflow by returning an empty slice,
    /// so an event bigger than the array was written as `""` — nothing on the
    /// wire, no failure recorded (`docs/reference/DISTRIBUTED.md`).
    fn sendEventFrame(self: *Self, sock: std.Io.net.Stream, json: []const u8) !void {
        const mac_len: usize = if (self.authEnabled()) auth_mac_bytes else 0;
        const body_len = mac_len + json.len;
        if (body_len > max_frame_size) return error.MessageTooLarge;

        const frame = try self.allocator.alloc(u8, 4 + body_len);
        defer self.allocator.free(frame);
        std.mem.writeInt(u32, frame[0..4], @intCast(body_len), .big);
        if (mac_len != 0) {
            const key = self.ownKey() orelse return error.PeerKeyMissing;
            std.crypto.auth.hmac.sha2.HmacSha256.create(frame[4..][0..auth_mac_bytes], json, &key);
        }
        @memcpy(frame[4 + mac_len ..], json);

        // Written with the raw helper, not `sock.writer(...)`: `SO_SNDTIMEO`
        // (`applySendTimeout`) surfaces a stalled write as `EAGAIN`, and
        // `std.Io.Threaded`'s posix write path classifies `EAGAIN` as an OS bug —
        // `errnoBug` is `std.debug.panic("programmer bug caused syscall error:
        // {t}")` in a Debug build, an abort from inside std that no caller can
        // catch. `writeWire` maps a stall to `error.WriteTimeout` instead, which
        // the failure path above already knows what to do with
        // (`recordSendFailure` → counter → DLQ at the threshold → quarantine).
        // The whole frame still leaves as one `writeAll`-style loop, so framing is
        // unchanged.
        self.writeWire(sock, frame) catch |err| {
            if (self.metrics) |m| m.incMessagesFailed();
            return err;
        };
        if (self.metrics) |m| m.incMessagesSent(@intCast(frame.len));
    }

    /// The receive half of `sendEventFrame`: return the json inside one frame
    /// body, or null when the frame must be dropped. A drop is terminal for the
    /// connection — the stream cannot be resynchronised past an unauthenticated
    /// frame — which is exactly how `RaftTransport.handleConnection` treats one.
    ///
    /// `sender_key` is the credential of the node this connection is **bound**
    /// to, resolved per frame by the caller (the handshake pins the *id*; the
    /// key table says what verifies — see `openEventFrameWindowed` for the A-3
    /// rotation window). Nothing here reads the frame before its MAC verifies:
    /// the key no longer comes from a
    /// self-description, so this is a straight verify-then-return and the json it
    /// hands back is the first and only parse of those bytes. A null key means
    /// the bare path, where there is nothing to verify against.
    ///
    /// The drops are the `error.ClusterAuthFailed` cases: a body too short to
    /// carry a MAC (a bare frame on an authenticated port — mixed-version
    /// clusters cut over hard), and a MAC that does not match.
    fn openEventFrame(sender_key: ?[32]u8, body: []const u8) ?[]const u8 {
        const key = sender_key orelse return body;
        if (body.len < auth_mac_bytes + 1) {
            std.log.debug("[DEB] dropping connection: {d}-byte body carries no MAC", .{body.len});
            return null;
        }
        const json = body[auth_mac_bytes..];
        // Raw bytes, the same reason `RaftTransport.verifiedRecv` is: the frame
        // carries the tag, raw, not `ClusterAuth.sign`'s hex rendering.
        var expected: [auth_mac_bytes]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&expected, json, &key);
        if (!ClusterAuth.timingSafeEql(&expected, body[0..auth_mac_bytes])) {
            std.log.debug("[DEB] dropping connection: frame MAC does not verify against its bound peer", .{});
            return null;
        }
        return json;
    }

    /// A-3: `openEventFrame` under a rotation window — `current` first, then
    /// `previous` while the window is open. Signing never uses `previous`. At
    /// most two HMACs per frame, and only during a rotation.
    fn openEventFrameWindowed(keys: PeerKeyWindow, body: []const u8) ?[]const u8 {
        if (openEventFrame(keys.current, body)) |json| return json;
        const prev = keys.previous orelse return null;
        return openEventFrame(prev, body);
    }

    /// One inbound frame failed MAC verification against its bound peer: count
    /// it, and say so at warn level — rate-limited (`auth_fail_log`), because a
    /// mis-keyed peer retries in a tight loop and the connection drop does not
    /// slow it down. This sits at the *call site* of `openEventFrameWindowed`
    /// rather than inside `openEventFrame`'s two failure branches on purpose:
    /// those fire per key attempt, and a `previous`-key hit during a rotation
    /// window is routine — only the windowed null is the drop verdict.
    fn noteFrameAuthFailure(self: *Self, peer_id: []const u8) void {
        if (self.metrics) |m| m.incAuthFailures();
        if (self.auth_fail_log.allow(Time.monotonicNowMilliseconds()))
            std.log.warn("[DistributedEventBus] dropping connection: frame from bound peer '{s}' failed MAC verification", .{peer_id});
    }

    /// A connection's identity, settled by the handshake: who the peer proved
    /// it is. The key its frames verify against is **not** cached here — it is
    /// looked up per frame (`handleConnection`), so a rotation window opened by
    /// `rotatePeerKey` reaches a live connection, and a revocation
    /// (`removePeerKey`) closes one.
    const Binding = struct {
        id: []const u8,
    };

    /// ② of the handshake protocol: `[dc: 16][claim_id][mac: 32]`, split into
    /// its parts. Null when the body cannot carry the fixed-size bookends plus a
    /// one-byte claim — a short body is a protocol violation, not a truncation
    /// to retry, and the MAC still has to be verified before any of it is used.
    const HandshakeResponse = struct {
        dc: [handshake_nonce_bytes]u8,
        claim: []const u8,
        mac: [auth_mac_bytes]u8,
    };

    fn parseHandshakeResponse(response: []const u8) ?HandshakeResponse {
        if (response.len < handshake_nonce_bytes + 1 + auth_mac_bytes) return null;
        return .{
            .dc = response[0..handshake_nonce_bytes].*,
            .claim = response[handshake_nonce_bytes .. response.len - auth_mac_bytes],
            .mac = response[response.len - auth_mac_bytes ..][0..auth_mac_bytes].*,
        };
    }

    /// ③ of the handshake protocol: `[receiver_id][mac: 32]`, the receiver's
    /// proof it holds the key the dialer expects. Same null contract as
    /// `parseHandshakeResponse`.
    const HandshakeReply = struct {
        id: []const u8,
        mac: [auth_mac_bytes]u8,
    };

    fn parseHandshakeReply(reply: []const u8) ?HandshakeReply {
        if (reply.len < 1 + auth_mac_bytes) return null;
        return .{
            .id = reply[0 .. reply.len - auth_mac_bytes],
            .mac = reply[reply.len - auth_mac_bytes ..][0..auth_mac_bytes].*,
        };
    }

    /// One length-prefixed handshake message: `[4-byte BE len][body]`. The same
    /// prefix the event frames use, so either side can read either with
    /// `readFull` and neither has to guess where a message ends. False means the
    /// connection is unusable.
    fn writeHandshake(conn: std.Io.net.Stream, body: []const u8) bool {
        if (body.len == 0 or body.len > max_frame_size) return false;
        var len_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &len_buf, @intCast(body.len), .big);
        sockread.writevAll(conn, &.{ &len_buf, body }) catch |err| {
            std.log.debug("[DEB] handshake write failed: {}", .{err});
            return false;
        };
        return true;
    }

    /// Read one handshake body into `allocator` (the caller frees it). Null on
    /// any failure: a length outside the frame bound, a short read, a timeout, or
    /// a peer that speaks another wire version — in every one of those cases the
    /// connection has no usable identity, which is the only thing that matters
    /// here. The old peer's event frame lands in this shape too (its json is not
    /// a handshake), which is the hard cut-over `docs/reference/DISTRIBUTED.md`
    /// §6 describes: it fails, rather than looking fine and going unauthenticated.
    fn readHandshake(conn: std.Io.net.Stream, allocator: std.mem.Allocator) ?[]u8 {
        var len_buf: [4]u8 = undefined;
        sockread.readFull(conn, &len_buf) catch |err| {
            std.log.debug("[DEB] handshake read failed: {}", .{err});
            return null;
        };
        const body_len = std.mem.readInt(u32, &len_buf, .big);
        if (body_len == 0 or body_len > max_frame_size) {
            std.log.debug("[DEB] handshake length {d} outside 1..{d}", .{ body_len, max_frame_size });
            return null;
        }
        const body = allocator.alloc(u8, body_len) catch |err| {
            std.log.debug("[DEB] handshake body of {d} bytes not buffered ({})", .{ body_len, err });
            return null;
        };
        sockread.readFull(conn, body) catch |err| {
            std.log.debug("[DEB] handshake read failed: {}", .{err});
            allocator.free(body);
            return null;
        };
        return body;
    }

    /// The receiving half of the handshake (① and ③ of the protocol comment):
    /// challenge the dialer, verify the claim it answers with, then prove **our**
    /// identity back to it.
    ///
    /// Returns the id bound to this connection (allocated from `self.allocator`;
    /// the caller frees it) together with the key that peer's frames have to be
    /// signed with, or null when the connection must be dropped. Every rejection
    /// here is fail-closed with **no fallback**: an unknown claim is not retried
    /// against the cluster secret, a bad MAC is not treated as a bare frame, and
    /// no path out of this function ends in an accepted unauthenticated
    /// connection.
    fn bindInbound(self: *Self, conn: std.Io.net.Stream) ?Binding {
        const own = self.ownKey() orelse {
            std.log.debug("[DEB] dropping connection: this node has no own_key to bind with", .{});
            return null;
        };
        // The challenge comes from the OS entropy source, never from a clock: the
        // receiver speaks first so that a captured response cannot be replayed,
        // and a predictable challenge would hand that replay straight back.
        var challenge: [handshake_nonce_bytes]u8 = undefined;
        std.Io.randomSecure(self.io, &challenge) catch |err| {
            std.log.warn("[DEB] handshake refused: no entropy for a challenge ({})", .{err});
            return null;
        };
        if (!writeHandshake(conn, &challenge)) return null;

        const response = readHandshake(conn, self.allocator) orelse return null;
        defer self.allocator.free(response);
        // [dc: 16][claim_id][mac: 32]
        const parts = parseHandshakeResponse(response) orelse {
            std.log.debug("[DEB] dropping connection: handshake response is {d} bytes", .{response.len});
            return null;
        };
        const dc = &parts.dc;
        const claim = parts.claim;
        const mac = &parts.mac;

        // The claim is what selects the key; a claim we hold no key for is an
        // unknown peer, not a peer to fall back on. The window (A-3): while the
        // peer's rotation is open, a claim signed with its *previous* key still
        // verifies — that is phase ② of the sequence, the peer mid-swap.
        const claim_keys = self.peerKey(claim) orelse {
            std.log.debug("[DEB] dropping connection: no peer key for handshake claim '{s}'", .{claim});
            return null;
        };
        if (!claimMacVerified(claim_keys, claim, &challenge, dc, mac)) {
            std.log.debug("[DEB] dropping connection: handshake MAC does not verify for claim '{s}'", .{claim});
            return null;
        }

        // ③ The mutual half. Bound to the dialer's own `dc`, so one receiver
        // reply cannot be lifted into a different exchange, and signed with our
        // key so the dialer can verify it against `peer_keys[us]`.
        const reply = self.allocator.alloc(u8, self.node_id.len + auth_mac_bytes) catch |err| {
            std.log.debug("[DEB] dropping connection: handshake reply not allocated ({})", .{err});
            return null;
        };
        defer self.allocator.free(reply);
        @memcpy(reply[0..self.node_id.len], self.node_id);
        var reply_hmac = std.crypto.auth.hmac.sha2.HmacSha256.init(&own);
        reply_hmac.update(self.node_id);
        reply_hmac.update(dc);
        reply_hmac.final(reply[self.node_id.len..][0..auth_mac_bytes]);
        if (!writeHandshake(conn, reply)) return null;

        const id_copy = self.allocator.dupe(u8, claim) catch |err| {
            std.log.debug("[DEB] dropping connection: bound id not stored ({})", .{err});
            return null;
        };
        return .{ .id = id_copy };
    }

    /// One handshake claim MAC (`HMAC(key, claim ++ challenge ++ dc)`) checked
    /// against a key window: current first, then `previous` while the rotation
    /// window is open. Constant-time per candidate, for the same reason
    /// `RaftTransport.verifiedRecv` is: a byte-wise early exit leaks the tag.
    fn claimMacVerified(
        keys: PeerKeyWindow,
        claim: []const u8,
        challenge: *const [handshake_nonce_bytes]u8,
        dc: *const [handshake_nonce_bytes]u8,
        mac: *const [auth_mac_bytes]u8,
    ) bool {
        if (claimMacWith(keys.current, claim, challenge, dc, mac)) return true;
        const prev = keys.previous orelse return false;
        return claimMacWith(prev, claim, challenge, dc, mac);
    }

    fn claimMacWith(
        key: [32]u8,
        claim: []const u8,
        challenge: *const [handshake_nonce_bytes]u8,
        dc: *const [handshake_nonce_bytes]u8,
        mac: *const [auth_mac_bytes]u8,
    ) bool {
        var expected: [auth_mac_bytes]u8 = undefined;
        var h = std.crypto.auth.hmac.sha2.HmacSha256.init(&key);
        h.update(claim);
        h.update(challenge);
        h.update(dc);
        h.final(&expected);
        return ClusterAuth.timingSafeEql(&expected, mac);
    }

    /// The dialer half of the same window check, for the receiver's proof
    /// (`HMAC(key, receiver_id ++ dc)`).
    fn replyMacVerified(keys: PeerKeyWindow, receiver_id: []const u8, dc: *const [handshake_nonce_bytes]u8, mac: *const [auth_mac_bytes]u8) bool {
        if (replyMacWith(keys.current, receiver_id, dc, mac)) return true;
        const prev = keys.previous orelse return false;
        return replyMacWith(prev, receiver_id, dc, mac);
    }

    fn replyMacWith(key: [32]u8, receiver_id: []const u8, dc: *const [handshake_nonce_bytes]u8, mac: *const [auth_mac_bytes]u8) bool {
        var expected: [auth_mac_bytes]u8 = undefined;
        var h = std.crypto.auth.hmac.sha2.HmacSha256.init(&key);
        h.update(receiver_id);
        h.update(dc);
        h.final(&expected);
        return ClusterAuth.timingSafeEql(&expected, mac);
    }

    /// The dialing half of the handshake: read the receiver's challenge, prove
    /// which node this is, and require the receiver to prove itself back before
    /// the connection is used for anything.
    ///
    /// Errors are the fail-closed outcomes; `connectToNode` drops the connection
    /// on every one of them. `PeerKeyMissing` on either side is the case the
    /// design names explicitly: no credential for this link means no link.
    ///
    /// It is reached **only when `authEnabled()`** — the mirror of `bindInbound`
    /// being reached only from `handleConnection`'s own `authEnabled()` guard. On
    /// a bus with no credential at all there is no link to authenticate, so the
    /// bare format is what both directions speak (see `connectToNode`); this
    /// function's first two lines are what makes that guard load-bearing rather
    /// than decorative.
    fn bindOutbound(self: *Self, conn: std.Io.net.Stream, peer_id: []const u8) !void {
        // Both lookups happen **before** a byte is written: there is no point
        // opening an exchange we cannot finish, and no path where a missing key
        // degrades into an unverified connection.
        const own = self.ownKey() orelse return error.PeerKeyMissing;
        const peer_keys = self.peerKey(peer_id) orelse return error.PeerKeyMissing;

        const challenge = readHandshake(conn, self.allocator) orelse return error.HandshakeRejected;
        defer self.allocator.free(challenge);
        if (challenge.len != handshake_nonce_bytes) return error.HandshakeRejected;

        var dc: [handshake_nonce_bytes]u8 = undefined;
        std.Io.randomSecure(self.io, &dc) catch |err| {
            std.log.warn("[DEB] handshake refused: no entropy for a nonce ({})", .{err});
            return error.EntropyUnavailable;
        };

        const response = try self.allocator.alloc(u8, handshake_nonce_bytes + self.node_id.len + auth_mac_bytes);
        defer self.allocator.free(response);
        @memcpy(response[0..handshake_nonce_bytes], &dc);
        @memcpy(response[handshake_nonce_bytes..][0..self.node_id.len], self.node_id);
        var response_hmac = std.crypto.auth.hmac.sha2.HmacSha256.init(&own);
        response_hmac.update(self.node_id);
        response_hmac.update(challenge);
        response_hmac.update(&dc);
        response_hmac.final(response[handshake_nonce_bytes + self.node_id.len ..][0..auth_mac_bytes]);
        if (!writeHandshake(conn, response)) return error.HandshakeRejected;

        const reply = readHandshake(conn, self.allocator) orelse return error.HandshakeRejected;
        defer self.allocator.free(reply);
        const proof = parseHandshakeReply(reply) orelse return error.HandshakeRejected;
        const receiver_id = proof.id;
        // An answer from a node other than the one we dialled is not an answer to
        // this dial (the peer-id discipline of `docs/reference/DISTRIBUTED.md`).
        if (!std.mem.eql(u8, receiver_id, peer_id)) {
            std.log.debug("[DEB] handshake refused: dialled '{s}', answered by '{s}'", .{ peer_id, receiver_id });
            return error.HandshakeRejected;
        }
        // The receiver proves itself with its own key; inside its rotation
        // window a proof signed with the *previous* key still verifies (A-3).
        if (!replyMacVerified(peer_keys, receiver_id, &dc, &proof.mac)) {
            std.log.debug("[DEB] handshake refused: '{s}' did not prove it holds its own key", .{peer_id});
            return error.HandshakeRejected;
        }
    }

    fn handleConnection(self: *Self, conn: std.Io.net.Stream) void {
        defer conn.close(self.io);

        // Bound **each blocking read** — the same `SO_RCVTIMEO` bound Raft's
        // inbound side applies (`sockread.setRecvTimeout`,
        // `ElectionConfig.rpc_timeout_ms`). Without it a peer that connects and
        // then sends nothing holds this handle/fiber forever, and `stop()` waits
        // on those fibers in `fiber_group.await` — a cheap way to stall a node.
        // It covers the handshake reads too, so a peer that opens a connection
        // and never answers the challenge costs the bound rather than the fiber.
        //
        // The bound is per *read* and idle-based rather than per message: this
        // stream is long-lived (a healthy peer is quiet between heartbeats and
        // may be quiet for minutes after the last event), so any bound tighter
        // than `heartbeat_interval_ms` would tear down healthy connections. At
        // 6× the heartbeat interval it only fires for a peer that is *silent*,
        // and 0 still disables it.
        self.applyRecvTimeout(conn);
        // The accepted socket is a write side too: the handshake replies below go
        // out on it. Bounding those is not the point (they are small) — the point
        // is that a reply to a peer that stopped reading must not park this fiber,
        // which `stop()` awaits.
        self.applySendTimeout(conn);

        // Settle the identity **before** the first event frame. The claim only
        // exists on a connection that proved it; there is no event path that runs
        // before this one (`docs/reference/DISTRIBUTED.md`).
        var binding: ?Binding = null;
        defer {
            if (binding) |b| self.allocator.free(b.id);
        }
        if (self.authEnabled()) {
            binding = self.bindInbound(conn) orelse return;
            // #21: advertise ack_v1; dialer marks supports_ack when it reads this
            // on outboundReadLoop (and may reply). Do not mark the peer here —
            // only their caps frame proves they speak ack_v1.
            self.writeCapsOnConn(conn);
        } else if (self.reliable != null) {
            // Bare-path at-least-once (#16 follow-up): still exchange caps/acks.
            // No MAC — suitable for loopback / trusted VPC only; spoofed acks
            // can stop retries. Prefer authenticated mesh in production.
            self.writeCapsOnConn(conn);
        }

        // Use an Arena for parsing-related allocations that can be cleared per message
        var msg_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer msg_arena.deinit();

        // One body buffer for every frame on this connection: `resize` keeps the
        // capacity, so a peer sending many small frames allocates once.
        var body = ArrayList(u8).init(self.allocator);
        defer body.deinit();

        while (self.is_running) {
            const ma = msg_arena.allocator();

            // Raw reads (see core/sockread.zig); `readFull` is what makes the
            // stream a stream: the length prefix says how much the message is,
            // so a frame arriving in two reads is not two messages.
            var len_buf: [4]u8 = undefined;
            sockread.readFull(conn, &len_buf) catch |err| {
                // A peer that went away is routine, so this stays at debug
                // level; EOF is the normal end of a connection, and a receive
                // timeout (`EAGAIN`) is the silent peer this bounds.
                if (self.is_running) std.log.debug("[DEB] Read error: {}", .{err});
                break;
            };
            const body_len = std.mem.readInt(u32, &len_buf, .big);
            if (body_len == 0 or body_len > max_frame_size) {
                // Not recoverable: the stream is desynchronised (or the peer
                // speaks another wire version), and guessing where the next
                // frame starts would hand the parser arbitrary bytes.
                std.log.debug("[DEB] dropping connection: frame length {d} outside 1..{d}", .{ body_len, max_frame_size });
                break;
            }
            body.resize(body_len) catch |err| {
                std.log.debug("[DEB] dropping connection: cannot buffer a {d}-byte frame ({})", .{ body_len, err });
                break;
            };
            sockread.readFull(conn, body.items) catch |err| {
                if (self.is_running) std.log.debug("[DEB] Read error: {}", .{err});
                break;
            };

            // Authenticate before parsing anything at all: the key comes from the
            // binding, not from the frame, so the json handed to `parseEvent`
            // below is the only parse of these bytes. An unauthenticated frame
            // never becomes an event, and it is not a *parse* failure either, so
            // it does not go to the DLQ: the connection is dropped.
            //
            // A-3: the key is looked up **per frame**, not cached at the
            // handshake — a rotation window (`rotatePeerKey`) has to reach a live
            // connection, and a revocation (`removePeerKey`) has to close one.
            // A missing entry on a bound connection is the revoked peer, so the
            // connection is dropped, never read bare.
            const data = blk: {
                if (binding) |b| {
                    const keys = self.peerKey(b.id) orelse {
                        std.log.debug("[DEB] dropping connection: bound peer '{s}' has no key on record (revoked?)", .{b.id});
                        break;
                    };
                    break :blk openEventFrameWindowed(keys, body.items) orelse {
                        self.noteFrameAuthFailure(b.id);
                        break;
                    };
                }
                break :blk openEventFrame(null, body.items) orelse break;
            };

            // Authenticated against the binding (or deliberately bare) and the
            // stream still in sync: one cluster message received. The byte count
            // is the json proper, without the MAC `openEventFrame` stripped.
            if (self.metrics) |m| m.incMessagesReceived(@intCast(data.len));

            // Parse using our arena to avoid multiple tiny heap allocations
            const maybe_event = parseEvent(ma, data) catch |err| switch (err) {
                // The frame was never judged: this node could not make the
                // copies its fields need. That is not a verdict about the
                // peer's bytes — the DLQ entry below says "these are not an
                // event" — and not a reason to drop the connection either: the
                // frame was read in full, so the stream is still in sync and
                // the next frame is read normally. One event is lost, and the
                // log is the only place left that can say why.
                error.OutOfMemory => {
                    // `warn`, not `err`: this is recoverable and local — one
                    // event is lost, the connection and the stream stay healthy
                    // — and the tests that induce it have to be able to watch
                    // the frame be dropped rather than the log be fatal.
                    std.log.warn("[DEB] dropping a {d}-byte frame unread: cannot copy its fields", .{data.len});
                    _ = msg_arena.reset(.retain_capacity);
                    continue;
                },
            };
            if (maybe_event) |event| {
                // The claim in the json is checked against what the handshake
                // proved, and a mismatch is not a dropped event but a dropped
                // connection: a peer that has proven it is `node-a` and then
                // signs a frame saying `node-b` is either confused or hostile,
                // and either way this connection can no longer be attributed.
                if (binding) |b| {
                    if (!std.mem.eql(u8, event.source_node, b.id)) {
                        std.log.debug(
                            "[DEB] dropping connection: frame claims source '{s}' on a connection bound to '{s}'",
                            .{ event.source_node, b.id },
                        );
                        break;
                    }
                }

                switch (self.admitInbound(event, binding != null)) {
                    .dispatch => {
                        if (std.mem.eql(u8, event.topic, ReliableDelivery.ack_topic)) {
                            self.applyInboundAck(event.payload);
                            // Control-plane only — never app-dispatch.
                        } else if (std.mem.eql(u8, event.topic, ReliableDelivery.caps_topic)) {
                            self.handleCapsFrame(event, conn);
                        } else {
                            self.publishToTopic(event);
                            self.local_bus.publish(event);
                            // #16: ack on this conn (inbound accepts have no Node.socket).
                            // Auth path preferred; bare path also acks when reliable
                            // is configured (trusted mesh / loopback).
                            if (self.reliable != null and shouldTrackTopic(event.topic)) {
                                self.writeAckOnConn(conn, event.seq);
                            }
                        }
                    },
                    // Heartbeat or stale seq. #16: re-ack duplicates so a lost
                    // `__bus_ack` does not leave the publisher retrying forever.
                    .drop => {
                        if (self.reliable != null and shouldTrackTopic(event.topic)) {
                            self.writeAckOnConn(conn, event.seq);
                        }
                    },
                    .unreadable => {},
                }
            } else if (self.dlq) |_| {
                // Deserialization failed — push to DLQ for later inspection
                self.pushParseFailureToDlq(data);
            }

            // Clear arena for next message - extremely fast
            _ = msg_arena.reset(.retain_capacity);
        }
    }

    /// What the two receive gates decided about one frame.
    const Admission = enum {
        /// Passed both gates: dispatch it.
        dispatch,
        /// A verdict about the frame itself — a sequence that is not ahead of
        /// the last accepted one, or a heartbeat, which is liveness only. The
        /// gate that decided has logged it.
        drop,
        /// The gates could not be evaluated: this node could not write its own
        /// bookkeeping for the claim. Nothing about the frame or the peer was
        /// decided, so nothing about them is reported; the frame is still
        /// dropped (admitting it unverified would reopen the replay window) on
        /// the real cause, which the gate has logged.
        unreadable,
    };

    /// The two gates after authentication: the replay sequence, then the
    /// heartbeat short-circuit. Only `.dispatch` goes on to be delivered: the
    /// other two answers both mean "this frame is not delivered", but they are
    /// different facts — one is about the frame, the other about this node's
    /// ability to read its own state. `authenticated` is whether this
    /// connection was bound to a peer; only that path carries a sequence, and a
    /// bare frame has nothing to compare.
    fn admitInbound(self: *Self, event: NetworkEvent, authenticated: bool) Admission {
        // Only the authenticated path carries a sequence (it is part of the MAC'd
        // region); a bare frame has nothing to compare.
        if (authenticated) {
            const fresh = self.acceptSeq(event.source_node, event.seq) catch |err| {
                // `warn`, not `err`, for the same reason as the frame-copy
                // failure above: it is a local, recoverable condition (this
                // frame is dropped, the next one is read normally) and the test
                // that induces it has to see the gate answer rather than fail.
                std.log.warn(
                    "[DEB] dropping a frame from '{s}' unread: cannot track its sequence ({})",
                    .{ event.source_node, err },
                );
                return .unreadable;
            };
            if (!fresh) {
                std.log.debug(
                    "[DEB] dropping frame from '{s}' with seq {d}: not ahead of the last accepted one",
                    .{ event.source_node, event.seq },
                );
                return .drop;
            }
        }
        // A frame from a claim we accept still advances that claim's high-water
        // mark above, so a heartbeat counts as being alive; it is just not
        // dispatched.
        if (std.mem.eql(u8, event.topic, "__heartbeat")) return .drop;
        // Caps advance seq like heartbeats but still need the dispatch arm for
        // handleCapsFrame (mark + reply); do not treat as app traffic.
        return .dispatch;
    }

    /// Strictly-increasing per-claim sequence check — the replay defence for the
    /// authenticated path.
    ///
    /// The high-water mark is **not** reset when a peer reconnects: a connection
    /// is not a unit of freshness (an observer can open its own connection and
    /// replay whatever it captured), so a claim's history outlives its sockets.
    /// The residual is written down in `docs/reference/DISTRIBUTED.md`:
    /// a captured frame the receiver has *not* accepted yet — sent on a
    /// connection that had already gone away — is still replayable once.
    ///
    /// Anything reaching this function has already had its MAC verified against
    /// the key for `claim`, so the table cannot be grown by an unauthenticated
    /// peer no matter how many connections it opens.
    ///
    /// `false` is a verdict about the frame: its sequence is not ahead of the
    /// one accepted for this claim. `error.OutOfMemory` / `error.Canceled` are
    /// not — the table could not be written, so the frame's freshness is
    /// *unknown*, and the caller must fail closed (drop it) while reporting the
    /// real cause. Answering `false` for those would blame the peer for this
    /// node's memory pressure in the log, and would look like a replay in it.
    fn acceptSeq(self: *Self, claim: []const u8, seq: u64) error{ Canceled, OutOfMemory }!bool {
        self.seq_lock.lock(self.io) catch return error.Canceled;
        defer self.seq_lock.unlock(self.io);

        const gop = self.peer_seqs.getOrPut(claim) catch return error.OutOfMemory;
        if (gop.found_existing) {
            if (seq <= gop.value_ptr.*) return false;
        } else {
            // The table owns its keys; `claim` lives in the caller's arena. The
            // slot `getOrPut` just made holds that borrowed pointer, so it has
            // to go back out if the copy fails — the table must never keep a
            // key it does not own.
            gop.key_ptr.* = self.allocator.dupe(u8, claim) catch {
                _ = self.peer_seqs.remove(claim);
                return error.OutOfMemory;
            };
        }
        gop.value_ptr.* = seq;
        return true;
    }

    /// Forget the sequence remembered for `claim`, so that node's next frame is
    /// admitted whatever it carries.
    ///
    /// This is the manual escape hatch for the one thing the counter cannot tell
    /// apart from a replay: a sender whose own sequence went *backwards*, i.e. a
    /// host reboot resetting the monotonic seed (`next_seq`) while we stayed up.
    /// It reopens the replay window for that claim until the peer's next frame,
    /// so nothing on the receive path calls it.
    pub fn forgetPeerSeq(self: *Self, claim: []const u8) void {
        self.seq_lock.lock(self.io) catch |err| {
            std.log.warn("[DistributedEventBus] forgetPeerSeq('{s}') not applied: {}", .{ claim, err });
            return;
        };
        defer self.seq_lock.unlock(self.io);
        if (self.peer_seqs.fetchRemove(claim)) |entry| self.allocator.free(entry.key);
    }

    /// One field of a json object, or null when `value` is not an object or the
    /// key is absent.
    fn jsonField(value: std.json.Value, key: []const u8) ?std.json.Value {
        const object = switch (value) {
            .object => |o| o,
            else => return null,
        };
        return object.get(key);
    }

    fn jsonStringField(value: std.json.Value, key: []const u8) ?[]const u8 {
        return switch (jsonField(value, key) orelse return null) {
            .string => |s| s,
            else => null,
        };
    }

    /// `"time"` in what this bus writes is an integer; a string is still read
    /// because the field used to be scraped as text. Unreadable or absent → 0.
    fn jsonTimestamp(value: std.json.Value) i64 {
        return switch (jsonField(value, "time") orelse return 0) {
            .integer => |i| i,
            .string => |s| std.fmt.parseInt(i64, s, 10) catch 0,
            else => 0,
        };
    }

    /// Absent or nonsensical → 0, which the replay check treats as "the oldest
    /// sequence there is": it is accepted once for a claim and never again.
    fn jsonSeq(value: std.json.Value) u64 {
        return switch (jsonField(value, "seq") orelse return 0) {
            .integer => |i| if (i > 0) @intCast(i) else 0,
            .string => |s| std.fmt.parseInt(u64, s, 10) catch 0,
            else => 0,
        };
    }

    /// Parse one event out of `data`, copying its fields into `allocator` (on the
    /// connection path: the per-message arena). Null means "not an event", which
    /// the caller records in the DLQ; `error.OutOfMemory` means the frame was
    /// **never judged** — this node could not allocate the copies — and the
    /// caller (which has no event to free) must report that instead of turning
    /// it into a verdict about the peer's bytes.
    ///
    /// The two channels are separate for a reason. This used to answer `null`
    /// for both, so a failed second or third `dupe` dropped the frame into the
    /// DLQ as malformed *and* leaked the copies already made, and the DLQ is
    /// where an operator looks for a peer speaking the wrong wire format.
    ///
    /// This replaced a substring matcher (`extractJsonValue`) that looked for the
    /// literal `"topic"` / `"payload"` / `"source"` anywhere in the bytes, so
    /// anything a *payload* contained steered the parse: a payload of
    /// `y","source":"node-b` came back as an event **from `node-b`**. Real
    /// parsing also makes the injected-field shape an error rather than a silent
    /// half-message — `std.json`'s default duplicate-key policy rejects it, so
    /// the frame lands in the DLQ instead of being delivered as somebody else.
    ///
    /// Cost per message: one `std.json` tree, allocated from `allocator` and
    /// released again before this returns (`Parsed.deinit`), so on the connection
    /// path it is the arena that already existed — capacity, not growth.
    fn parseEvent(allocator: std.mem.Allocator, data: []const u8) error{OutOfMemory}!?NetworkEvent {
        // The json tree keeps its own `OutOfMemory` apart from its syntax
        // errors: only the first is "not judged", the rest are the DLQ's.
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, data, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        defer parsed.deinit();

        const topic = jsonStringField(parsed.value, "topic") orelse return null;
        const payload = jsonStringField(parsed.value, "payload") orelse return null;
        const source = jsonStringField(parsed.value, "source") orelse return null;

        // One copy at a time, each released again if a later one fails: the
        // failure path returns no event, so nothing else can release these.
        const topic_copy = allocator.dupe(u8, topic) catch return error.OutOfMemory;
        errdefer allocator.free(topic_copy);
        const payload_copy = allocator.dupe(u8, payload) catch return error.OutOfMemory;
        errdefer allocator.free(payload_copy);
        const source_copy = allocator.dupe(u8, source) catch return error.OutOfMemory;

        return NetworkEvent{
            .topic = topic_copy,
            .payload = payload_copy,
            .source_node = source_copy,
            .timestamp = jsonTimestamp(parsed.value),
            .seq = jsonSeq(parsed.value),
        };
    }

    /// Publish event to all connected nodes
    pub fn publish(self: *Self, topic: []const u8, payload: []const u8) !void {
        // Write to WAL for crash recovery if configured
        if (self.wal) |w| {
            _ = w.append(.{
                .topic = topic,
                .payload = payload,
                .source_node = self.node_id,
                .timestamp_ms = Time.monotonicNowMilliseconds(),
            }) catch |err| {
                std.log.err("[DistributedEventBus] WAL append failed: {}", .{err});
            };
        }

        const timestamp = Time.monotonicNowSeconds();
        // The event **local** subscribers see. Its seq is stamped here and is
        // only for local observation; the frame that actually goes on the wire
        // draws a fresh seq per peer inside that peer's write lock
        // (`sendFramed`), because the receiver's replay gate requires wire
        // order == seq order and only the lock knows that order.
        const event = NetworkEvent{
            .topic = topic,
            .payload = payload,
            .source_node = self.node_id,
            .timestamp = timestamp,
            .seq = self.nextSeq(),
        };

        // The wire half, under the registry lock — see `fanOut`. A lock that
        // cannot be taken skips the fan-out; this node's own subscribers are not
        // behind that lock and are still served below.
        self.fanOut(topic, payload, timestamp) catch |err| {
            std.log.warn("[DistributedEventBus] peer fan-out skipped ({})", .{err});
        };

        // Also publish locally
        self.publishToTopic(event);
        self.local_bus.publish(event);
    }

    /// Write one event to the peers this node should send it to: the partition
    /// owner when a partitioner routes it elsewhere, or every connected node.
    ///
    /// Under `nodes_lock`: decide the target set and `retainNode` each entry.
    /// Outside the lock: `sendToNode` (blocking writes). `releaseNode` after.
    /// A concurrent `disconnectNode` unlinks without freeing while we hold a
    /// ref (issue #7 Phase A). Per-peer `write_lock` still serialises frames
    /// and seq on one socket; a slow peer still stalls *its* send, but no longer
    /// holds the registry lock against other peers' fan-out or teardown.
    fn fanOut(self: *Self, topic: []const u8, payload: []const u8, timestamp: i64) !void {
        var stack_buf: [64]*Node = undefined;
        var heap_buf: ?[]*Node = null;
        defer if (heap_buf) |b| self.allocator.free(b);

        try self.lockNodes();

        var mode: enum { local_owner, single, broadcast } = .broadcast;
        var single_name: ?[]const u8 = null;
        var target_count: usize = 0;

        if (self.partitioner) |p| {
            if (p.route(topic)) |target_node| {
                if (std.mem.eql(u8, target_node, self.node_id)) {
                    mode = .local_owner;
                } else {
                    single_name = target_node;
                    var found = false;
                    for (self.nodes.items) |node| {
                        if (std.mem.eql(u8, node.id, target_node)) {
                            retainNode(node);
                            stack_buf[0] = node;
                            target_count = 1;
                            mode = .single;
                            found = true;
                            break;
                        }
                    }
                    if (!found) {
                        std.log.warn("[DistributedEventBus] Partition target '{s}' -> {s} unreachable, falling back to broadcast", .{ topic, target_node });
                        mode = .broadcast;
                    }
                }
            } else {
                std.log.warn("[DistributedEventBus] No partition target for '{s}'", .{topic});
            }
        }

        if (mode == .broadcast) {
            const n = self.nodes.items.len;
            const buf: []*Node = if (n <= stack_buf.len) stack_buf[0..n] else blk: {
                heap_buf = try self.allocator.alloc(*Node, n);
                break :blk heap_buf.?;
            };
            for (self.nodes.items, 0..) |node, i| {
                retainNode(node);
                buf[i] = node;
            }
            target_count = n;
        }

        self.nodes_lock.unlock(self.io);

        const targets: []*Node = if (heap_buf) |h| h[0..target_count] else stack_buf[0..target_count];
        defer for (targets) |node| self.releaseNode(node);

        if (mode == .local_owner) return;

        const use_queue = self.outbound.queue_capacity > 0;
        switch (mode) {
            .local_owner => {},
            .single => {
                if (use_queue) {
                    self.enqueueOutbound(targets[0], topic, payload, timestamp);
                } else {
                    const ok = self.sendToNode(targets[0], topic, payload, timestamp);
                    if (ok) {
                        std.log.info("[DistributedEventBus] Partitioned event '{s}' -> node {s}", .{ topic, single_name.? });
                    } else if (single_name) |name| {
                        std.log.warn("[DistributedEventBus] Partition target '{s}' -> {s} unreachable (send failed)", .{ topic, name });
                    }
                }
            },
            .broadcast => {
                for (targets) |node| {
                    if (use_queue) {
                        self.enqueueOutbound(node, topic, payload, timestamp);
                    } else {
                        _ = self.sendToNode(node, topic, payload, timestamp);
                    }
                }
            },
        }
    }

    fn wakeOutboundDrain(self: *Self) void {
        self.outbound_pending.store(true, .release);
    }

    /// Enqueue one frame for `node`. Caller must have retained `node`. On
    /// `overflow == .disconnect` and a full queue, closes that peer's socket.
    fn enqueueOutbound(self: *Self, node: *Node, topic: []const u8, payload: []const u8, timestamp: i64) void {
        const box = node.outbox orelse {
            // Miswired (config set after register without outbox): fall back sync.
            _ = self.sendToNode(node, topic, payload, timestamp);
            return;
        };

        const topic_copy = self.allocator.dupe(u8, topic) catch {
            if (self.metrics) |m| m.incMessagesFailed();
            return;
        };
        const payload_copy = self.allocator.dupe(u8, payload) catch {
            self.allocator.free(topic_copy);
            if (self.metrics) |m| m.incMessagesFailed();
            return;
        };

        const frame: OutboundFrame = .{
            .topic = topic_copy,
            .payload = payload_copy,
            .timestamp = timestamp,
            .enqueued_ms = Time.monotonicNowMilliseconds(),
        };

        const result = box.enqueue(frame, self.outbound.overflow);
        switch (result) {
            .queued => {
                if (self.metrics) |m| m.incBusEnqueue();
                self.wakeOutboundDrain();
            },
            .evicted_oldest => {
                _ = self.dropped_queue_full.fetchAdd(1, .monotonic);
                if (self.metrics) |m| {
                    m.incBusEnqueue();
                    m.incBusDroppedQueueFull();
                }
                self.wakeOutboundDrain();
            },
            .rejected_newest => {
                frame.deinit(self.allocator);
                _ = self.dropped_queue_full.fetchAdd(1, .monotonic);
                if (self.metrics) |m| m.incBusDroppedQueueFull();
                if (self.outbound.overflow == .disconnect) {
                    self.closeNodeSocket(node);
                }
            },
        }
        self.refreshBusQueueGauges();
    }

    fn outboundDrainLoop(self: *Self) void {
        while (self.is_running) {
            const did = self.drainOutboundPass();
            if (did) continue;
            self.outbound_pending.store(false, .release);
            if (self.outbound_pending.load(.acquire)) continue;
            std.Io.sleep(self.io, .{ .nanoseconds = 1_000_000 }, .real) catch break;
        }
        // Drop anything still queued so destroyNode does not free under drain.
        _ = self.drainOutboundPass();
    }

    /// One round-robin pass: up to `outbound.drain_batch` frames per peer.
    /// Returns true if any frame was sent (or attempted).
    ///
    /// #15: when the peer still has a socket, a send failure stops **this** peer's
    /// batch (so a slow `SO_SNDTIMEO` cannot stack `drain_batch` times before RR
    /// moves on). No-socket peers still consume up to `batch` (at-most-once drop).
    /// Connected peers with `batch > 1` use one coalesced write (`sendFramedBatch`).
    fn drainOutboundPass(self: *Self) bool {
        var stack_buf: [64]*Node = undefined;
        var heap_buf: ?[]*Node = null;
        defer if (heap_buf) |b| self.allocator.free(b);

        self.lockNodes() catch return false;
        const n = self.nodes.items.len;
        const targets: []*Node = if (n <= stack_buf.len) blk: {
            break :blk stack_buf[0..n];
        } else blk: {
            heap_buf = self.allocator.alloc(*Node, n) catch {
                self.nodes_lock.unlock(self.io);
                return false;
            };
            break :blk heap_buf.?;
        };
        for (self.nodes.items, 0..) |node, i| {
            retainNode(node);
            targets[i] = node;
        }
        self.nodes_lock.unlock(self.io);
        defer for (targets) |node| self.releaseNode(node);

        var batch = self.outbound.drain_batch;
        if (batch == 0) batch = 1;
        if (batch > max_drain_batch) batch = max_drain_batch;

        var any = false;
        for (targets) |node| {
            const box = node.outbox orelse continue;
            if (@atomicLoad(u32, &node.send_failures, .monotonic) >= self.max_send_failures) {
                // Quarantined: drop up to batch without touching the wire.
                var dropped: u32 = 0;
                while (dropped < batch) : (dropped += 1) {
                    const frame = box.tryPop() orelse break;
                    frame.deinit(self.allocator);
                    any = true;
                }
                continue;
            }

            var stack_frames: [64]OutboundFrame = undefined;
            var heap_frames: ?[]OutboundFrame = null;
            defer if (heap_frames) |hf| self.allocator.free(hf);
            const frame_slots: []OutboundFrame = if (batch <= stack_frames.len)
                stack_frames[0..batch]
            else blk: {
                heap_frames = self.allocator.alloc(OutboundFrame, batch) catch {
                    // Fall back to single-frame path if alloc fails.
                    const frame = box.tryPop() orelse continue;
                    defer frame.deinit(self.allocator);
                    any = true;
                    if (self.sendToNode(node, frame.topic, frame.payload, frame.timestamp)) {
                        if (self.metrics) |m| m.incBusDrained();
                    }
                    continue;
                };
                break :blk heap_frames.?;
            };

            var n_pop: u32 = 0;
            while (n_pop < batch) : (n_pop += 1) {
                frame_slots[n_pop] = box.tryPop() orelse break;
            }
            if (n_pop == 0) continue;
            any = true;
            const popped = frame_slots[0..n_pop];
            defer for (popped) |f| f.deinit(self.allocator);

            if (node.socket == null) {
                // Cheap NotConnected — consume the batch (at-most-once).
                continue;
            }

            if (n_pop == 1) {
                if (self.sendToNode(node, popped[0].topic, popped[0].payload, popped[0].timestamp)) {
                    if (self.metrics) |m| m.incBusDrained();
                }
                // Failure with live socket: do not pull more this pass (#15 isolation).
                continue;
            }

            const sent_n = self.sendFramedBatch(node, popped) catch 0;
            if (self.metrics) |m| {
                var i: u32 = 0;
                while (i < sent_n) : (i += 1) m.incBusDrained();
            }
            // Partial/zero send: remaining frames in `popped` are dropped (at-most-once);
            // do not continue this peer's batch after a wire failure.
        }
        if (any) self.refreshBusQueueGauges();
        return any;
    }

    /// Under one `write_lock`, stamp seqs and write `frames.len` bus frames as a
    /// single `writeFull` (concatenated). Returns how many frames left the wire
    /// (all-or-nothing: 0 or `frames.len`). On failure, counts one send failure.
    fn sendFramedBatch(self: *Self, node: *Node, frames: []const OutboundFrame) !u32 {
        if (frames.len == 0) return 0;
        if (@atomicLoad(u32, &node.send_failures, .monotonic) >= self.max_send_failures) return error.NotConnected;

        var seq_stack: [64]u64 = undefined;
        var seq_heap: ?[]u64 = null;
        defer if (seq_heap) |h| self.allocator.free(h);
        const seqs: []u64 = if (frames.len <= seq_stack.len)
            seq_stack[0..frames.len]
        else blk: {
            seq_heap = try self.allocator.alloc(u64, frames.len);
            break :blk seq_heap.?;
        };

        // A failed write is recorded **after** the lock scope below: the failure
        // that crosses `max_send_failures` quarantines the node, and the
        // quarantine takes `write_lock` (`closeNodeSocket` → `takeNodeSocket`).
        // `Io.Mutex` is not reentrant, so doing it while holding the lock parked
        // the shared drain fiber on its own lock and stopped every peer's outbox
        // (#28).
        var write_failure: ?anyerror = null;
        locked: {
            node.write_lock.lock(self.io) catch return error.WriteLockUnavailable;
            defer node.write_lock.unlock(self.io);

            const sock = node.socket orelse return error.NotConnected;
            const mac_len: usize = if (self.authEnabled()) auth_mac_bytes else 0;
            const key = if (mac_len != 0) (self.ownKey() orelse return error.PeerKeyMissing) else null;

            var total: usize = 0;
            var jsons: std.ArrayList([]u8) = .empty;
            defer {
                for (jsons.items) |j| self.allocator.free(j);
                jsons.deinit(self.allocator);
            }
            try jsons.ensureTotalCapacity(self.allocator, frames.len);

            for (frames, 0..) |fr, i| {
                const seq = self.nextSeq();
                seqs[i] = seq;
                const event = NetworkEvent{
                    .topic = fr.topic,
                    .payload = fr.payload,
                    .source_node = self.node_id,
                    .timestamp = fr.timestamp,
                    .seq = seq,
                };
                const json = try serializeEventAlloc(self.allocator, event);
                errdefer self.allocator.free(json);
                const body_len = mac_len + json.len;
                if (body_len > max_frame_size) {
                    self.allocator.free(json);
                    return error.MessageTooLarge;
                }
                total += 4 + body_len;
                try jsons.append(self.allocator, json);
            }

            const wire = try self.allocator.alloc(u8, total);
            defer self.allocator.free(wire);
            var off: usize = 0;
            for (jsons.items) |json| {
                const body_len = mac_len + json.len;
                std.mem.writeInt(u32, wire[off..][0..4], @intCast(body_len), .big);
                off += 4;
                if (mac_len != 0) {
                    std.crypto.auth.hmac.sha2.HmacSha256.create(wire[off..][0..auth_mac_bytes], json, &key.?);
                    off += auth_mac_bytes;
                }
                @memcpy(wire[off..][0..json.len], json);
                off += json.len;
            }

            self.writeWire(sock, wire) catch |err| {
                if (self.metrics) |m| m.incMessagesFailed();
                write_failure = err;
                break :locked;
            };
            if (self.metrics) |m| m.incMessagesSent(@intCast(wire.len));
            @atomicStore(u32, &node.send_failures, 0, .monotonic);
        }
        if (write_failure) |err| {
            if (node.socket != null) self.recordSendFailure(node, frames[0].topic, frames[0].payload, err);
            return err;
        }
        for (frames, 0..) |fr, i| {
            self.maybeTrackAfterSend(node.id, seqs[i], fr.topic, fr.payload, fr.timestamp);
        }
        return @intCast(frames.len);
    }

    fn reliableRetryLoop(self: *Self) void {
        while (self.is_running) {
            _ = self.retryReliableDue();
            const ms = self.outbound.ack_timeout_ms;
            const half: u32 = if (ms < 2) 1 else ms / 2;
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(half), .real) catch break;
        }
    }

    /// Resend frames whose ack timed out (#16). Returns how many retries were attempted.
    fn retryReliableDue(self: *Self) u32 {
        const OwnedDue = struct {
            seq: u64,
            peer_id: []u8,
            topic: []u8,
            payload: []u8,
            timestamp: i64,

            fn deinit(d: @This(), allocator: std.mem.Allocator) void {
                allocator.free(d.peer_id);
                allocator.free(d.topic);
                allocator.free(d.payload);
            }
        };

        self.reliable_mu.lock(self.io) catch return 0;
        var due_buf: [32]InflightWindow.Due = undefined;
        var expired_buf: [32]u64 = undefined;
        const collected = blk: {
            const w = &(self.reliable orelse {
                self.reliable_mu.unlock(self.io);
                return 0;
            });
            const r = w.collectDue(Time.monotonicNowMilliseconds(), &due_buf, &expired_buf);
            if (self.durable_inflight) |*d| {
                const n_exp = @min(r.expired, expired_buf.len);
                for (expired_buf[0..n_exp]) |seq| {
                    d.appendExpire(seq) catch |err| {
                        std.log.warn("[DEB] durable inflight expire append failed seq={d}: {}", .{ seq, err });
                    };
                }
                if (r.expired > 0 and d.maybeCompact(w)) {
                    if (self.metrics) |m| m.incBusReliableDurableCompact();
                }
            }
            if (self.metrics) |m| {
                m.addBusReliableRetry(@intCast(r.due));
                m.addBusReliableExpired(@intCast(r.expired));
                m.setBusReliableInflight(w.depth());
            }
            break :blk r;
        };
        const n = collected.due;
        // Own copies: Due slices live in the map and may be freed by ack after unlock.
        var owned: [32]?OwnedDue = @splat(null);
        defer for (&owned) |*slot| {
            if (slot.*) |d| d.deinit(self.allocator);
        };
        for (0..n) |i| {
            const peer = self.allocator.dupe(u8, due_buf[i].peer_id) catch continue;
            const topic = self.allocator.dupe(u8, due_buf[i].topic) catch {
                self.allocator.free(peer);
                continue;
            };
            const payload = self.allocator.dupe(u8, due_buf[i].payload) catch {
                self.allocator.free(topic);
                self.allocator.free(peer);
                continue;
            };
            owned[i] = .{
                .seq = due_buf[i].seq,
                .peer_id = peer,
                .topic = topic,
                .payload = payload,
                .timestamp = due_buf[i].timestamp,
            };
        }
        self.reliable_mu.unlock(self.io);

        var sent: u32 = 0;
        for (0..n) |i| {
            const d = owned[i] orelse continue;
            self.lockNodes() catch continue;
            var target: ?*Node = null;
            for (self.nodes.items) |node| {
                if (std.mem.eql(u8, node.id, d.peer_id)) {
                    retainNode(node);
                    target = node;
                    break;
                }
            }
            self.nodes_lock.unlock(self.io);
            const node = target orelse continue;
            defer self.releaseNode(node);
            self.sendFramedWithSeq(node, d.topic, d.payload, d.timestamp, d.seq, false) catch continue;
            sent += 1;
        }
        return sent;
    }

    /// Snapshot outbox depths into `ClusterMetrics` gauges (sum / max / oldest)
    /// plus a top-N per-peer table for Prometheus (#15/#22).
    fn refreshBusQueueGauges(self: *Self) void {
        const m = self.metrics orelse return;
        self.lockNodes() catch return;
        defer self.nodes_lock.unlock(self.io);

        const now = Time.monotonicNowMilliseconds();
        var sum: u64 = 0;
        var max_d: u64 = 0;
        var oldest_ms: u64 = 0;
        // Collect every peer with an outbox; setPeerBusStats picks top-N.
        var peer_list: std.ArrayList(ClusterMetrics.PeerBusStatView) = .empty;
        defer peer_list.deinit(self.allocator);
        for (self.nodes.items) |node| {
            const box = node.outbox orelse continue;
            const d = box.depth();
            sum += d;
            if (d > max_d) max_d = d;
            const age: u64 = box.oldestQueuedMs(now) orelse 0;
            if (age > oldest_ms) oldest_ms = age;
            peer_list.append(self.allocator, .{
                .peer_id = node.id,
                .depth = d,
                .oldest_queued_ms = age,
                .dropped_queue_full = box.dropped_full.load(.monotonic),
            }) catch continue;
        }
        m.setBusQueueDepth(sum, max_d, oldest_ms);
        m.setPeerBusStats(peer_list.items);
    }

    /// Send one event to a single node as a framed message. Returns true
    /// on success. On failure, increments the node failure counter. The message
    /// is pushed to the DLQ on the single failure that takes the cumulative count
    /// to `max_send_failures` — the same call that quarantines the node.
    ///
    /// `sendFramed` takes the node's write lock and stamps the seq inside it,
    /// so a publish from a request thread can neither interleave with nor
    /// overtake (seq-wise) a heartbeat fiber on the same socket.
    fn sendToNode(self: *Self, node: *Node, topic: []const u8, payload: []const u8, timestamp: i64) bool {
        if (@atomicLoad(u32, &node.send_failures, .monotonic) >= self.max_send_failures) return false;
        self.sendFramed(node, topic, payload, timestamp) catch |err| {
            // Only count a failure that had a socket to fail on — a node whose
            // connection is already gone (`socket == null`) is not failed again,
            // and one that a concurrent quarantine just took reports
            // `error.NotConnected` here. The read is advisory: the handle itself
            // is never taken outside `takeNodeSocket`, which is what makes this
            // safe to do without the lock.
            if (node.socket != null) self.recordSendFailure(node, topic, payload, err);
            return false;
        };
        @atomicStore(u32, &node.send_failures, 0, .monotonic);
        return true;
    }

    /// Count one failed send and report whether **this** call is the one that
    /// crossed `max_send_failures` — the one-shot edge `recordSendFailure` hangs
    /// the DLQ push and the quarantine on.
    ///
    /// The counter is a plain `u32` touched with atomics (see the field's
    /// comment); the edge is claimed by the return value of the add, not by a
    /// load-then-store: every `@atomicRmw` returns a *unique* previous value, so
    /// exactly one caller in a burst can observe the counter move from
    /// `max_send_failures - 1` to the threshold. Two failing threads on one node
    /// therefore produce one quarantine, where a non-atomic `+= 1` plus a
    /// separate `>= max` test let both of them see the threshold — each pushing
    /// the same message to the DLQ and each closing the socket.
    ///
    /// False means "below the threshold", or "already at or above it" (somebody
    /// else's call was the crossing, or the node has been quarantined already and
    /// `sendToNode` no longer reaches this point).
    fn countSendFailure(self: *Self, node: *Node) bool {
        const prev = @atomicRmw(u32, &node.send_failures, .Add, 1, .monotonic);
        if (self.max_send_failures == 0) return false;
        if (prev >= self.max_send_failures) return false;
        return prev + 1 >= self.max_send_failures;
    }

    fn recordSendFailure(self: *Self, node: *Node, topic: []const u8, payload: []const u8, err: anyerror) void {
        const crossed = self.countSendFailure(node);
        // `warn`, not `err`: a peer going away is the handled case (counter →
        // DLQ → quarantine, all metered), and the quarantine path has to stay
        // testable — the test runner fails any artifact that logs at `err`.
        std.log.warn(
            "[DistributedEventBus] Failed to send to node {s} (failures={d}): {}",
            .{ node.id, @atomicLoad(u32, &node.send_failures, .monotonic), err },
        );
        // `messages_failed` is already bumped in `sendEventFrame` on write error.
        if (self.metrics) |m| m.incBusDroppedSendFailed();
        if (!crossed) return;

        if (self.metrics) |m| m.incBusDroppedQuarantined();
        var err_buf: [256]u8 = undefined;
        const err_msg = std.fmt.bufPrint(&err_buf, "Send failed: {}", .{err}) catch "Send failed";
        self.pushToDlq(topic, payload, "SendError", err_msg);
        std.log.warn(
            "[DistributedEventBus] Quarantining node {s} after {d} send failures",
            .{ node.id, @atomicLoad(u32, &node.send_failures, .monotonic) },
        );
        // One owner, one `close`: reachable only from the crossing call above, and
        // the take inside is what makes it at most one close even then.
        self.closeNodeSocket(node);
    }

    fn publishToTopic(self: *Self, event: NetworkEvent) void {
        if (self.topic_callbacks.get(event.topic)) |callbacks| {
            for (callbacks.items) |handler| {
                handler.invoke(event);
            }
        }
    }

    /// Subscribe to events on a specific topic (no context).
    pub fn subscribe(self: *Self, topic: []const u8, callback: *const fn (NetworkEvent) void) !void {
        try self.subscribeHandler(topic, .{ .plain = callback });
    }

    /// Subscribe with an opaque context pointer — used by ClusterMembership etc.
    pub fn subscribeWithContext(
        self: *Self,
        topic: []const u8,
        ctx: *anyopaque,
        callback: *const fn (*anyopaque, NetworkEvent) void,
    ) !void {
        try self.subscribeHandler(topic, .{ .with_ctx = .{ .ctx = ctx, .func = callback } });
    }

    fn subscribeHandler(self: *Self, topic: []const u8, handler: TopicHandler) !void {
        // Existing topic: append in place. Nothing is allocated for the key, so a
        // failed append leaves the list exactly as it was.
        if (self.topic_callbacks.getPtr(topic)) |callbacks| {
            return callbacks.append(self.allocator, handler);
        }

        // New topic: build the entry to completion, then insert it as the *last*
        // fallible step. The old shape (`getOrPut` + a fallible key dupe + the
        // caller's `errdefer`) could both double-free the key (the found-existing
        // branch) and leave the map holding a dangling key (a failed append).
        const topic_copy = try self.allocator.dupe(u8, topic);
        errdefer self.allocator.free(topic_copy);
        var callbacks = std.ArrayList(TopicHandler).empty;
        errdefer callbacks.deinit(self.allocator);
        try callbacks.append(self.allocator, handler);
        try self.topic_callbacks.put(topic_copy, callbacks);
    }

    /// Unsubscribe a plain callback from a topic
    pub fn unsubscribe(self: *Self, topic: []const u8, callback: *const fn (NetworkEvent) void) void {
        if (self.topic_callbacks.getPtr(topic)) |callbacks| {
            for (callbacks.items, 0..) |h, i| {
                switch (h) {
                    .plain => |f| if (f == callback) {
                        _ = callbacks.swapRemove(i);
                        return;
                    },
                    .with_ctx => {},
                }
            }
        }
    }

    pub fn unsubscribeContext(self: *Self, topic: []const u8, ctx: *anyopaque) void {
        if (self.topic_callbacks.getPtr(topic)) |callbacks| {
            for (callbacks.items, 0..) |h, i| {
                switch (h) {
                    .with_ctx => |w| if (w.ctx == ctx) {
                        _ = callbacks.swapRemove(i);
                        return;
                    },
                    .plain => {},
                }
            }
        }
    }

    /// The JSON body of one event — the shape `parseEvent` reads back.
    ///
    /// `"seq"` belongs in this document: the MAC covers these bytes, so the
    /// sequence is authenticated, and the claim the key is derived from has to
    /// travel in the same document as it.
    /// Every literal byte the document has outside the three escaped strings and
    /// the two integers: `{"topic":"","payload":"","source":"","time":,"seq":}`.
    const event_json_overhead: usize = 52;

    /// A cursor over the caller's buffer that **cannot overflow it**: once a write
    /// does not fit, `ok` goes false and every later write is a no-op, so the
    /// caller can finish building and then report the failure once.
    ///
    /// This replaces a `std.fmt` format string. `serializeEvent` and
    /// `eventJsonSize` shared that string so they could not drift — but it
    /// interpolated the payload verbatim, so a payload containing a `"` produced
    /// **invalid JSON** (the receiver's parser rejected the event into the DLQ).
    /// They now share these three writers instead, and `eventJsonSize` mirrors
    /// them exactly; the "cannot drift" property is preserved by construction.
    const JsonWriter = struct {
        buf: []u8,
        i: usize = 0,
        ok: bool = true,

        fn put(self: *JsonWriter, s: []const u8) void {
            if (!self.ok) return;
            if (self.i + s.len > self.buf.len) {
                self.ok = false;
                return;
            }
            @memcpy(self.buf[self.i..][0..s.len], s);
            self.i += s.len;
        }

        /// Write `s` JSON-escaped (no surrounding quotes). Mirrors `escapedLen`.
        fn esc(self: *JsonWriter, s: []const u8) void {
            for (s) |c| {
                switch (c) {
                    '"' => self.put("\\\""),
                    '\\' => self.put("\\\\"),
                    0x08 => self.put("\\b"),
                    0x0c => self.put("\\f"),
                    '\n' => self.put("\\n"),
                    '\r' => self.put("\\r"),
                    '\t' => self.put("\\t"),
                    else => {
                        if (c < 0x20) {
                            // \u00XX, written by hand: no error path, no allocation.
                            var esc4: [6]u8 = .{ '\\', 'u', '0', '0', hexDigit(c >> 4), hexDigit(c & 0xf) };
                            self.put(&esc4);
                        } else {
                            self.put(&[_]u8{c});
                        }
                    },
                }
            }
        }

        /// Write an unsigned integer in decimal. Mirrors `decimalLenU64`.
        /// Separate from `dec` because `seq` is `u64`: routing it through `i64`
        /// panics on a value above `maxInt(i64)` (the drift test found this with
        /// `maxInt(u64)` — a real seq, not a synthetic one).
        fn decU64(self: *JsonWriter, v: u64) void {
            var tmp: [20]u8 = undefined;
            const s = std.fmt.bufPrint(&tmp, "{d}", .{v}) catch {
                self.ok = false;
                return;
            };
            self.put(s);
        }

        /// Write a signed integer in decimal. Mirrors `decimalLen`.
        fn dec(self: *JsonWriter, v: i64) void {
            var tmp: [20]u8 = undefined;
            const s = std.fmt.bufPrint(&tmp, "{d}", .{v}) catch {
                self.ok = false;
                return;
            };
            self.put(s);
        }
    };

    fn hexDigit(v: u8) u8 {
        return if (v < 10) '0' + v else 'a' + (v - 10);
    }

    /// Bytes `s` occupies once escaped — the exact mirror of `JsonWriter.esc`.
    fn escapedLen(s: []const u8) usize {
        var n: usize = 0;
        for (s) |c| n += switch (c) {
            '"', '\\', 0x08, 0x0c, '\n', '\r', '\t' => 2,
            else => if (c < 0x20) @as(usize, 6) else 1,
        };
        return n;
    }

    /// Digits `v` occupies in decimal — the exact mirror of `JsonWriter.decU64`.
    fn decimalLenU64(v: u64) usize {
        var n: usize = 1;
        var x = v;
        while (x >= 10) : (x = @divTrunc(x, 10)) n += 1;
        return n;
    }

    /// Digits `v` occupies in decimal — the exact mirror of `JsonWriter.dec`.
    fn decimalLen(v: i64) usize {
        if (v < 0) {
            // `-minInt(i64)` overflows, so the magnitude is taken in u64 via
            // `-(v + 1) + 1`. (The drift test found this: it feeds `minInt(i64)`,
            // which is a legitimate timestamp.)
            const mag: u64 = @as(u64, @intCast(-(v + 1))) + 1;
            return 1 + decimalLenU64(mag);
        }
        return decimalLenU64(@intCast(v));
    }

    // The two functions above must agree to the byte. `serializeEventAlloc` turns a
    // disagreement into `error.EventTooLarge` and nothing on the wire, so a silent
    // drift would look like "events stopped being delivered" — this is the
    // assertion that catches it at the source instead. It exists because the first
    // version of this rewrite got the overhead wrong by one byte (53 vs 52), which
    // every delivery test immediately reported as `EventTooLarge`.
    test "serializeEvent and eventJsonSize agree, including on escaped fields" {
        const cases = [_]NetworkEvent{
            .{ .topic = "t", .payload = "p", .source_node = "n", .timestamp = 0, .seq = 0 },
            .{ .topic = "a\"b", .payload = "back\\slash", .source_node = "tab\there", .timestamp = -1, .seq = 18446744073709551615 },
            .{ .topic = "line\nbreak", .payload = "\x01\x1f", .source_node = "unicode: \u{4e2d}\u{6587}", .timestamp = std.math.minInt(i64), .seq = 7 },
            .{ .topic = "", .payload = "", .source_node = "", .timestamp = 1234567890, .seq = 42 },
        };
        var buf: [4096]u8 = undefined;
        for (cases) |e| {
            const json = serializeEvent(e, &buf);
            try std.testing.expectEqual(eventJsonSize(e), json.len);
            // And it is real JSON: the parser this receiver uses must accept it.
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
            defer parsed.deinit();
            try std.testing.expectEqualStrings(e.topic, parsed.value.object.get("topic").?.string);
            try std.testing.expectEqualStrings(e.payload, parsed.value.object.get("payload").?.string);
            try std.testing.expectEqualStrings(e.source_node, parsed.value.object.get("source").?.string);
            try std.testing.expectEqual(e.timestamp, parsed.value.object.get("time").?.integer);
        }
    }

    fn serializeEvent(event: NetworkEvent, buf: []u8) []const u8 {
        var w = JsonWriter{ .buf = buf };
        w.put("{\"topic\":\"");
        w.esc(event.topic);
        w.put("\",\"payload\":\"");
        w.esc(event.payload);
        w.put("\",\"source\":\"");
        w.esc(event.source_node);
        w.put("\",\"time\":");
        w.dec(event.timestamp);
        w.put(",\"seq\":");
        w.decU64(event.seq);
        w.put("}");
        // Same overflow contract as before: too small a buffer is reported as an
        // empty slice, never as a truncated document.
        if (!w.ok) return buf[0..0];
        return buf[0..w.i];
    }

    /// Byte count of the JSON `serializeEvent` writes for `event` — `std.fmt.count`
    /// over the same format string, so the two cannot drift.
    fn eventJsonSize(event: NetworkEvent) usize {
        return event_json_overhead +
            escapedLen(event.topic) +
            escapedLen(event.payload) +
            escapedLen(event.source_node) +
            decimalLen(event.timestamp) +
            decimalLenU64(event.seq);
    }

    /// `serializeEvent` into a buffer sized for **this** event, so a payload
    /// larger than any fixed scratch array is sent in full: the old send path
    /// rendered into a `[4096]u8` local, and `serializeEvent` reports overflow by
    /// returning an empty slice, so a bigger event left the node as nothing at
    /// all and no failure was recorded (`docs/reference/DISTRIBUTED.md`).
    fn serializeEventAlloc(allocator: std.mem.Allocator, event: NetworkEvent) ![]u8 {
        const buf = try allocator.alloc(u8, eventJsonSize(event));
        errdefer allocator.free(buf);
        const json = serializeEvent(event, buf);
        // Same format string on both sides, so this cannot fire; it guards the
        // pair against drifting apart, and is never a silently empty frame.
        if (json.len != buf.len) return error.EventTooLarge;
        return buf;
    }

    /// Select the authenticated path (`ClusterBootstrap` does this behind its
    /// multi-node gate, from `config.cluster_secret`). Derives `own_key` from
    /// the secret when one is not already set; `peerKey` falls back to the same
    /// derivation for unknown peers. Prefer explicit A-1 keys in production
    /// (`.allow_shared_cluster_secret = false`).
    pub fn setClusterSecret(self: *Self, key: [32]u8) void {
        self.peer_keys_lock.lock(self.io) catch {
            std.log.err("[DistributedEventBus] cluster secret NOT set: key table lock unavailable", .{});
            return;
        };
        defer self.peer_keys_lock.unlock(self.io);
        self.cluster_secret = key;
        if (self.own_key == null) {
            self.own_key = derivedNodeKey(key, self.node_id);
        }
        self.credentials_configured.store(true, .release);
    }

    /// Shared-secret → per-node key. Same shape as the historical bus
    /// `identityKey` / Raft shared-path tradeoff: anyone with `secret` can
    /// mint any id. Domain is just the node id bytes (no extra prefix) so two
    /// nodes that share a secret agree without a bootstrap round-trip.
    fn derivedNodeKey(secret: [32]u8, node_id: []const u8) [32]u8 {
        var out: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&out, node_id, &secret);
        return out;
    }

    /// Attach the shared cluster metrics sink (frame counters, auth failures,
    /// partition count). Startup-time wiring only — `ClusterBootstrap` does it
    /// before `start` — so the send/receive paths read the pointer lock-free.
    /// Install a stream factory (#12). Call before `start` / dials.
    pub fn setStreamFactory(self: *Self, factory: StreamFactory) void {
        self.stream_factory = factory;
    }

    pub fn setMetrics(self: *Self, metrics: *ClusterMetrics) void {
        self.metrics = metrics;
    }

    /// This node's own credential — what it proves at handshake time and signs
    /// its frames with. Source it from `secrets.SecretsManager`; the framework
    /// deliberately does not read keys for you (the same convention as
    /// `cluster_secret`).
    ///
    /// Runtime-safe (A-3): the write goes through `peer_keys_lock`, as do the
    /// readers, so calling this on a started bus is sound. `rotateOwnKey` is
    /// the same call named for the rotation sequence.
    pub fn setOwnKey(self: *Self, key: [32]u8) void {
        {
            self.peer_keys_lock.lock(self.io) catch {
                std.log.err("[DistributedEventBus] own key NOT set: key table lock unavailable", .{});
                return;
            };
            defer self.peer_keys_lock.unlock(self.io);
            self.own_key = key;
            self.per_node_auth = true;
            self.credentials_configured.store(true, .release);
        }
        // Outside the leaf lock: logging is I/O and must not hold it.
        std.log.info("[DistributedEventBus] own signing key set (rotateOwnKey)", .{});
    }

    /// A-3: swap this node's signing key on a **running** bus. Every frame and
    /// handshake signed after the swap uses `new_key`; peers whose window for
    /// this node still covers the old key (`PeerKeyWindow.previous`, opened by
    /// their `rotatePeerKey`) keep verifying the in-flight old-signed material.
    /// The full no-partition sequence is in `docs/reference/DISTRIBUTED.md`「密钥轮换与撤销」.
    pub fn rotateOwnKey(self: *Self, new_key: [32]u8) void {
        self.setOwnKey(new_key);
    }

    /// How this node verifies `peer_id`: that node's **own** key. Set one per
    /// peer — a cluster member we have no key for cannot be talked to at all
    /// (`connectToNode` returns `error.PeerKeyMissing`) and cannot connect to us
    /// (its claim is closed at the handshake), which is the fail-closed shape
    /// `docs/reference/DISTRIBUTED.md
    ///
    /// An overwrite **closes** the rotation window (`previous` cleared) — this
    /// is phase ③ of the rotation sequence. To keep the old key acceptable
    /// while the peer catches up, use `rotatePeerKey` instead.
    pub fn setPeerKey(self: *Self, peer_id: []const u8, key: [32]u8) !void {
        const id_copy = try self.allocator.dupe(u8, peer_id);
        errdefer self.allocator.free(id_copy);

        {
            self.peer_keys_lock.lock(self.io) catch return error.KeyTableLocked;
            defer self.peer_keys_lock.unlock(self.io);

            const gop = try self.peer_keys.getOrPut(id_copy);
            if (!gop.found_existing) {
                gop.key_ptr.* = id_copy;
            } else {
                self.allocator.free(id_copy);
            }
            gop.value_ptr.* = .{ .current = key, .previous = null };
            self.per_node_auth = true;
            self.credentials_configured.store(true, .release);
        }
        // Outside the leaf lock: logging is I/O and must not hold it.
        std.log.info("[DistributedEventBus] peer key set for '{s}' (setPeerKey: rotation window closed)", .{peer_id});
    }

    /// A-3: rotate `peer_id`'s credential — `new_key` becomes the key its
    /// material must verify against, and the old key stays acceptable as
    /// `previous` until the window is closed (`setPeerKey` /
    /// `dropPreviousPeerKey`). An unknown id is upserted with no window: there
    /// is no old key to keep, and refusing the upsert would only invent a
    /// second way to say `setPeerKey`.
    pub fn rotatePeerKey(self: *Self, peer_id: []const u8, new_key: [32]u8) !void {
        var opened_window = false;
        {
            self.peer_keys_lock.lock(self.io) catch return error.KeyTableLocked;
            defer self.peer_keys_lock.unlock(self.io);

            if (self.peer_keys.getPtr(peer_id)) |entry| {
                entry.previous = entry.current;
                entry.current = new_key;
                self.per_node_auth = true;
                self.credentials_configured.store(true, .release);
                opened_window = true;
            } else {
                const id_copy = try self.allocator.dupe(u8, peer_id);
                errdefer self.allocator.free(id_copy);
                try self.peer_keys.put(id_copy, .{ .current = new_key, .previous = null });
                self.per_node_auth = true;
                self.credentials_configured.store(true, .release);
            }
        }
        // Outside the leaf lock: logging is I/O and must not hold it.
        if (opened_window) {
            std.log.info("[DistributedEventBus] peer key rotated for '{s}' (rotatePeerKey: previous key accepted until the window closes)", .{peer_id});
        } else {
            std.log.info("[DistributedEventBus] peer key rotated for '{s}' (rotatePeerKey: upsert, no previous window)", .{peer_id});
        }
    }

    /// A-3: close `peer_id`'s rotation window — material signed with the
    /// previous key stops verifying on the next frame/handshake. True when the
    /// entry exists (the post-state is "no previous" either way), false for an
    /// unknown id.
    pub fn dropPreviousPeerKey(self: *Self, peer_id: []const u8) bool {
        self.peer_keys_lock.lock(self.io) catch return false;
        defer self.peer_keys_lock.unlock(self.io);
        const entry = self.peer_keys.getPtr(peer_id) orelse return false;
        entry.previous = null;
        return true;
    }

    /// A-3: revoke `peer_id` outright. The entry leaves the table **and every
    /// connection bound to that id is closed** — a revocation that leaves the
    /// firewiring up is decorative: the registry half (`disconnectNode`, which
    /// also wins against a dial still in flight) plus the per-frame key lookup
    /// in `handleConnection`, which drops any surviving inbound connection at
    /// its next frame now that the lookup misses. A re-handshake is refused at
    /// `bindInbound` for the same reason. False when the id had no entry.
    ///
    /// `credentials_configured` deliberately stays set: removing the last peer
    /// key must never flip the bus back to the bare wire format.
    pub fn removePeerKey(self: *Self, peer_id: []const u8) bool {
        const removed = blk: {
            self.peer_keys_lock.lock(self.io) catch return false;
            defer self.peer_keys_lock.unlock(self.io);
            const kv = self.peer_keys.fetchRemove(peer_id) orelse break :blk false;
            self.allocator.free(kv.key);
            break :blk true;
        };
        if (!removed) return false;
        // Outside `peer_keys_lock` (the leaf): `disconnectNode` walks the
        // registry under `nodes_lock` and waits on the node's `write_lock`.
        self.disconnectNode(peer_id);
        std.log.info("[DistributedEventBus] peer key revoked for '{s}' (removePeerKey: entry removed, connections closed)", .{peer_id});
        return true;
    }

    /// The window recorded for `peer_id`, or null — a **value copy**, locked:
    /// the table is read from accept/handle fibers while an app may still be
    /// filling it in, and the A-3 calls above mutate it at runtime. When the
    /// table misses but `cluster_secret` is set, returns a derived current key
    /// (shared-secret path; issue #5).
    fn peerKey(self: *Self, peer_id: []const u8) ?PeerKeyWindow {
        self.peer_keys_lock.lock(self.io) catch return null;
        defer self.peer_keys_lock.unlock(self.io);
        if (self.peer_keys.get(peer_id)) |window| return window;
        if (self.per_node_auth) return null;
        const secret = self.cluster_secret orelse return null;
        return .{ .current = derivedNodeKey(secret, peer_id), .previous = null };
    }

    /// This node's own key, copied out under `peer_keys_lock` — the runtime
    /// readers (`sendEventFrame`, both handshake halves) must not race
    /// `rotateOwnKey` on a 32-byte read. Falls back to deriving from
    /// `cluster_secret` if `own_key` was never set (shared-secret path).
    fn ownKey(self: *Self) ?[32]u8 {
        self.peer_keys_lock.lock(self.io) catch return null;
        defer self.peer_keys_lock.unlock(self.io);
        if (self.own_key) |k| return k;
        if (self.per_node_auth) return null;
        const secret = self.cluster_secret orelse return null;
        return derivedNodeKey(secret, self.node_id);
    }

    /// True once **any** credential is configured: a `cluster_secret`
    /// (`ClusterBootstrap`'s gate judged it), an `own_key`, or any peer key.
    ///
    /// This is the switch between the two wire formats, and it is the reason
    /// there is no downgrade path: once it is true, `handleConnection` requires a
    /// handshake and `connectToNode` requires a peer key, so a bare frame on this
    /// port is a failed handshake rather than an unauthenticated delivery.
    fn authEnabled(self: *Self) bool {
        return self.cluster_secret != null or self.credentials_configured.load(.acquire);
    }

    /// The peer registry's **internal array**, handed out with no lock and no
    /// ownership. Reading it is a data race, and using it can be a
    /// use-after-free — this is the one API in this file that cannot be made
    /// safe from the inside, so the contract is on the caller.
    ///
    /// What is wrong with it, concretely:
    ///   * the slice header is `self.nodes.items`, so it is captured at this
    ///     instant and **not** updated: an `append` from `connectToNode` may
    ///     reallocate the array, and the slice this call returned then points at
    ///     freed memory (every entry in it becomes garbage at once);
    ///   * every `*Node` in it is owned by the registry. `disconnectNode` /
    ///     `deinit` take an entry out and free it (`destroyNode`: socket closed,
    ///     `id` freed, `Node` freed), and a `swapRemove` moves another peer's
    ///     entry into the slot a walk may still be reading.
    ///
    /// So a caller may use this only if it **already** guarantees it is alone
    /// with the bus (single-threaded wiring, or under a lock of its own that
    /// every mutator also takes), and even then only for the duration of one
    /// walk. The bus's own walks do not use it: they run as critical sections
    /// under `nodes_lock`.
    ///
    /// For everything else — a `ClusterMembership`-style census that runs beside
    /// a live gossip path — use `snapshotNodes`, which copies the registry
    /// under `nodes_lock` and hands the copy to the caller. It is the supported
    /// way to observe a live bus, and the reason this function has no safe
    /// variant: a copy is the only shape that cannot be invalidated by the next
    /// mutation.
    pub fn getConnectedNodes(self: *Self) []const *Node {
        return self.nodes.items;
    }

    /// A point-in-time copy of the peer registry, owned by the caller.
    ///
    /// Ownership: `peers` and every `id` in it are allocated from the allocator
    /// passed to `snapshotNodes`, and **nothing else references them** — the
    /// registry can be mutated, torn down or deinited while the caller reads
    /// this. `deinit` frees all of it; that is the only call needed, and the
    /// only one a caller should make. Do not copy the value: like every
    /// owning struct here, two copies would both free the same ids.
    pub const NodeSnapshot = struct {
        /// One peer in the snapshot — a **copy**, so the caller's copy stays
        /// valid however the registry changes afterwards.
        pub const Peer = struct {
            /// Owned by the snapshot (freed by `deinit`).
            id: []const u8,
            address: std.Io.net.IpAddress,
            /// `socket != null` at the moment the snapshot was taken, i.e. "the
            /// entry holds a connection". A reserved entry that is still dialling
            /// reads false, exactly as it does from a walk of the live registry.
            /// Advisory, like every other read of that field: it says nothing
            /// about whether the next frame goes out.
            connected: bool,
            /// The entry's consecutive send-failure counter, read atomically (the
            /// field is a plain `u32` touched with `@atomicRmw` — see `Node`).
            send_failures: u32,
        };

        allocator: std.mem.Allocator,
        peers: []Peer,

        pub fn deinit(self: *NodeSnapshot) void {
            for (self.peers) |peer| self.allocator.free(peer.id);
            self.allocator.free(self.peers);
            self.* = undefined;
        }
    };

    /// Copy the peer registry into a caller-owned snapshot, under `nodes_lock`.
    ///
    /// This is the safe way to walk the peers of a live bus: the lock is taken
    /// once, the whole registry is copied inside it, and the caller reads the
    /// copy afterwards with no lock held and nothing shared with the registry —
    /// so a concurrent `connectToNode` (which may reallocate the array),
    /// `disconnectNode` or `deinit` (both of which free entries) cannot move or
    /// free anything the caller is looking at.
    ///
    /// Why a copy and not a visitor callback: a callback would run **under
    /// `nodes_lock`**, which is where `fanOut` already does its blocking writes,
    /// so it would inherit every problem that makes that deliberate exception
    /// expensive — a callback that takes a moment parks the whole registry,
    /// including the publish path; a callback that calls back into the bus
    /// (`disconnectNode`, `connectToNode`, `publish`) self-deadlocks, because
    /// `Io.Mutex` is not recursive; and a callback that frees or closes would be
    /// mutating the structure it is walking. Copying keeps the critical section
    /// to `alloc + dupe + four field copies` per entry, with no call, no I/O and
    /// no free inside it, which is also why the entries are copied in one
    /// strictly-read direction with nothing to re-enter.
    ///
    /// Cost: one allocation per call (the array, plus one per id). Callers that
    /// walk on a hot path should snapshot at their own cadence rather than per
    /// event — the registry changes only on a connect/disconnect. `nodes_lock` is
    /// not recursive, so this must not be called from inside one of the bus's own
    /// critical sections — which, since the field is private to this file, no
    /// caller outside it can be.
    ///
    /// Errors: the registry lock not being acquirable (`NodeRegistryLockUnavailable`)
    /// or allocation failure. Nothing is left behind either way — every id
    /// already copied is freed before the error returns, and the lock is
    /// released on every path.
    pub fn snapshotNodes(self: *Self, allocator: std.mem.Allocator) !NodeSnapshot {
        try self.lockNodes();
        defer self.nodes_lock.unlock(self.io);

        const peers = try allocator.alloc(NodeSnapshot.Peer, self.nodes.items.len);
        var copied: usize = 0;
        errdefer {
            for (peers[0..copied]) |peer| allocator.free(peer.id);
            allocator.free(peers);
        }

        for (self.nodes.items, peers) |node, *peer| {
            peer.* = .{
                .id = try allocator.dupe(u8, node.id),
                .address = node.address,
                .connected = node.socket != null,
                .send_failures = @atomicLoad(u32, &node.send_failures, .monotonic),
            };
            copied += 1;
        }
        return .{ .allocator = allocator, .peers = peers };
    }

    /// Get node count.
    ///
    /// Unlocked and therefore a snapshot of a moving number: the registry can
    /// change between this call and the next instruction (see
    /// `getConnectedNodes` for what that costs a caller). It exposes no pointer,
    /// so the worst case is a stale count rather than a fault — and taking
    /// `nodes_lock` here would make the call unusable from inside the bus's own
    /// critical sections, where a count is legitimately wanted. Use
    /// `snapshotNodes` when the count and the peers have to agree.
    pub fn getNodeCount(self: *Self) usize {
        return self.nodes.items.len;
    }

    /// Connect to a remote node. The node is registered for routing immediately;
    /// the outbound socket is established opportunistically and may remain null.
    ///
    /// Safe to call concurrently **for the same id**, which is what the
    /// reservation is for: the first caller creates the entry (under
    /// `nodes_lock`) and owns the dial, every later caller finds that entry —
    /// connected, or still being dialled — and returns without a second dial. So
    /// a concurrent pair ends with one entry, one socket and one `write_lock`,
    /// where it used to end with two entries (two locks, one of them an orphan
    /// connection nothing routes to).
    ///
    /// One observable consequence, and it is a deliberate one: the entry exists
    /// from **before** the dial, so a caller that is still dialling is visible —
    /// `getNodeCount`, `clusterSize`, `getConnectedNodes` — with `socket == null`
    /// and in the routing ring. That is the same state a failed dial leaves
    /// behind (`tracked for routing, not reachable`), so there is no new state to
    /// interpret; what is new is that it can be observed a few milliseconds
    /// earlier, while the handshake runs.
    ///
    /// The error set and the dial's own outcomes are unchanged: a missing peer
    /// key is `error.PeerKeyMissing` before any socket is opened, and a refused
    /// connection or handshake is not an error at all — the node is registered
    /// with `socket == null`, "tracked for routing, not reachable". The one
    /// outcome that is *not* visible to the caller is a teardown that won the
    /// race while this call was dialling: the connection is closed and this
    /// returns normally, because the removal (a `disconnectNode`/`deinit`) is the
    /// newer decision and re-registering behind it would resurrect a node
    /// somebody just removed (see `settleConnect`).
    pub fn connectToNode(self: *Self, node_id: []const u8, address: std.Io.net.IpAddress) !void {
        // Already tracked — connected, or a reservation another caller is dialling
        // for right now. Both are walks of the registry, so both are critical
        // sections, and so is the ring reconciliation next to them.
        {
            try self.lockNodes();
            defer self.nodes_lock.unlock(self.io);
            if (self.findNodeLocked(node_id) != null) {
                // Reconcile partitioner state in case the node was removed from
                // the ring while still being tracked here.
                self.addToRingLocked(node_id);
                return;
            }
        }

        // Fail-closed **before** the dial: with credentials configured, a peer we
        // hold no key for is a peer we cannot talk to, and finding that out after
        // connecting — or, worse, falling back to bare frames — is exactly the
        // downgrade `docs/reference/DISTRIBUTED.md
        if (self.authEnabled() and self.peerKey(node_id) == null) return error.PeerKeyMissing;

        // Claim the id **before** the dial. This is the whole duplicate fix: the
        // scan above and the registration below used to be two separate critical
        // sections with a blocking dial between them, so a concurrent second
        // caller saw an empty registry and started a dial of its own. The
        // reservation is that missing "somebody is already on it" state.
        const token = (try self.reserveNode(node_id, address)) orelse return;

        // The dial and the handshake are blocking and deliberately outside the
        // registry lock — the id is reserved now, so nothing has to be guarded
        // while they run, and the entry is inert until the socket is installed
        // (`reservation`, and `socket == null`).
        var stream: ?std.Io.net.Stream = null;
        // netdial, not std's `IpAddress.connect`: a signal landing inside the
        // blocking dial makes std's EINTR retry panic on EISCONN (`errnoBug`)
        // — the batch-112 trap, see core/netdial.zig. The helper's error set
        // is a subset of the std call's, so this catch reads exactly as before.
        stream = netdial.connectTimeout(self.io, address, self.connect_timeout_ms) catch |err| blk: {
            std.log.warn("[DistributedEventBus] Connection to {s} at {any} failed: {}", .{ node_id, address, err });
            break :blk null;
        };
        if (stream) |plain| {
            var host_buf: [128]u8 = undefined;
            const peer_host = std.fmt.bufPrint(&host_buf, "{f}", .{address}) catch node_id;
            stream = self.stream_factory.wrapOutbound(self.stream_factory.ctx, plain, peer_host) catch |err| blk: {
                std.log.warn("[DistributedEventBus] outbound stream wrap for {s} failed: {}", .{ node_id, err });
                plain.close(self.io);
                break :blk null;
            };
        }

        // The identity is settled before the socket is registered anywhere: a
        // peer that cannot prove itself is not a peer, and `socket = null` is how
        // this bus already says "tracked for routing, not reachable". A refused
        // handshake is therefore a *connection* failure, not a fatal error for
        // the caller — the same shape as the connect failure above.
        //
        // Guarded by `authEnabled()` exactly as the receiving half is
        // (`handleConnection`: `if (self.authEnabled()) binding = self.bindInbound(conn)`),
        // and for the same reason: with **no** credential configured there is
        // nothing to authenticate *with*. The guard is what makes the bare path a
        // path in both directions — without it every dial on a credential-less
        // bus is closed again inside `bindOutbound` (`own_key` is null there, so
        // its first line refuses), so the bus could receive bare frames and never
        // send one, and `sendEventFrame`'s bare branch could never run at all
        // (`nodes` is only ever populated by this function).
        //
        // This is not a downgrade door. `authEnabled()` is true as soon as *any*
        // of `cluster_secret` / `own_key` / `peer_keys` is set, and every such
        // configuration still runs the full handshake below and still closes the
        // connection on `PeerKeyMissing` / `HandshakeRejected` — including "this
        // node has no `own_key`" and "no key for this peer" (the latter refused
        // even earlier, above, before the dial).
        if (stream) |s| {
            self.applyRecvTimeout(s);
            // The write half of the same bound: this is the socket every frame to
            // this peer goes out on (`sendFramed` → `sendEventFrame`).
            self.applySendTimeout(s);
            if (self.authEnabled()) {
                self.bindOutbound(s, node_id) catch |err| {
                    std.log.warn("[DistributedEventBus] Peer {s} at {any} refused the handshake: {}", .{ node_id, address, err });
                    s.close(self.io);
                    stream = null;
                };
            }
        }

        // Nothing to clean up on the way out of this function: the socket is
        // handed to the entry **or** closed inside `settleConnect`, which cannot
        // fail. (The `errdefer` that used to close a dialled socket here guarded
        // the registration call, which is now the reservation above the dial.)
        self.settleConnect(node_id, token, stream);
    }

    /// Disconnect from a node.
    ///
    /// Safe to call concurrently for the same node — including from several
    /// threads at once, which used to free one `id` twice and compact the list
    /// twice: `takeNode` removes the entry under the registry lock and hands it
    /// to exactly one caller, and only that caller closes the socket and frees
    /// the id.
    ///
    /// A node whose dial is still in flight is removed the same way, and that is
    /// what makes the removal authoritative: `settleConnect` then finds no
    /// reservation to hand its connection to and closes it, instead of
    /// re-registering a node this call just took out.
    pub fn disconnectNode(self: *Self, node_id: []const u8) void {
        const node = self.takeNode(node_id) orelse return;
        // Logged before the entry is freed, and from the entry's own `id` rather
        // than from `node_id`: the argument is allowed to *be* `node.id` (the
        // natural `for (bus.getConnectedNodes()) |n| bus.disconnectNode(n.id)`),
        // and reading it after `destroyNode` would be a use-after-free in a log
        // line. Everything the argument is needed for (`takeNode`'s comparison,
        // the ring's `removeNode`) has already happened above.
        std.log.info("[DistributedEventBus] Disconnected from node {s}", .{node.id});
        // Refuse further enqueues; drain/destroyNode free remaining frames.
        if (node.outbox) |q| q.close();
        // Outside the registry lock: drop the transferred registry ref. A
        // concurrent fanOut that retained this entry still finishes its send;
        // the last release closes the socket and frees (`releaseNode`).
        self.releaseNode(node);
    }

    /// Return this node's identifier.
    pub fn nodeId(self: *Self) []const u8 {
        return self.node_id;
    }

    /// Total cluster size including this node.
    pub fn clusterSize(self: *Self) usize {
        return 1 + self.nodes.items.len;
    }

    /// Set the consistent-hash partitioner for event routing
    pub fn setPartitioner(self: *Self, p: *Partitioner) void {
        // The ring is read by `fanOut` under `nodes_lock`, so it is written under
        // it too — this is a walk of the registry as well.
        self.lockNodes() catch return;
        defer self.nodes_lock.unlock(self.io);
        self.partitioner = p;
        // Ensure the ring reflects the current topology.
        if (!p.nodes.contains(self.node_id)) {
            p.addNode(self.node_id) catch |err| {
                std.log.err("[DistributedEventBus] Failed to add self to partitioner: {}", .{err});
            };
        }
        for (self.nodes.items) |node| {
            self.addToRingLocked(node.id);
        }
        if (self.metrics) |m| m.setPartitionCount(@intCast(p.ringSize()));
    }

    /// Set the write-ahead log for crash recovery
    pub fn setWal(self: *Self, w: *WAL) void {
        self.wal = w;
    }

    /// Set the dead-letter queue for failed messages and start the retry loop
    /// if the bus is already running.
    pub fn setDlq(self: *Self, d: *DLQ) void {
        self.dlq = d;
        if (self.is_running and !self.dlq_retry_running) {
            self.dlq_retry_running = true;
            // `concurrent`, for the same reason `start()` uses it: this loop
            // never returns on its own, so `async`'s eager fallback would run it
            // *here*, on the caller's thread, and this function would never
            // return either.
            self.fiber_group.concurrent(self.io, dlqRetryLoop, .{self}) catch |err| {
                // `setDlq` has no error channel to put this on, so the signal is
                // a log line plus leaving the flag clear: the DLQ is installed and
                // the loop is not running, which is a state a later `start()` or
                // `setDlq` can retry rather than a claim that it is running.
                // (`warn`, not `err`: see `abortStart`.)
                self.dlq_retry_running = false;
                std.log.warn("[DistributedEventBus] node '{s}': DLQ retry loop not started: {}", .{ self.node_id, err });
            };
        }
    }

    /// Periodic fiber that purges expired DLQ entries and requeues retryable ones.
    fn dlqRetryLoop(self: *Self) void {
        defer self.dlq_retry_running = false;
        while (self.is_running) {
            if (self.dlq) |dlq| {
                _ = dlq.purgeExpired() catch |err| {
                    std.log.err("[DistributedEventBus] DLQ purgeExpired failed: {}", .{err});
                };
                _ = dlq.requeue(self, &dlqRequeueCallback) catch |err| {
                    std.log.err("[DistributedEventBus] DLQ requeue failed: {}", .{err});
                };
            } else break;
            std.Io.sleep(self.io, .{ .nanoseconds = 1_000_000_000 }, .real) catch break; // 1 second
        }
    }

    fn dlqRequeueCallback(ctx: *anyopaque, msg: RequeuedMessage) void {
        const bus: *Self = @ptrCast(@alignCast(ctx));
        bus.publish(msg.topic, msg.payload) catch |err| {
            std.log.err("[DistributedEventBus] DLQ requeue republish failed: {}", .{err});
        };
    }

    /// Manually trigger a DLQ requeue cycle. Useful for tests and for callers
    /// that want to retry failed messages on demand instead of waiting for the fiber.
    pub fn requeueDlqEntries(self: *Self) !usize {
        const dlq = self.dlq orelse return 0;
        return dlq.requeue(self, &dlqRequeueCallback);
    }

    /// Replay events from WAL starting after the last committed position.
    /// Republishes each recovered event through the local bus.
    pub fn replayFromWal(self: *Self) !void {
        const w = self.wal orelse return;
        const from_seq = w.lastCommittedIndex() + 1;
        const entries = try w.readFrom(from_seq);
        defer {
            for (entries) |entry| {
                self.allocator.free(entry.topic);
                self.allocator.free(entry.payload);
                self.allocator.free(entry.source_node);
            }
            self.allocator.free(entries);
        }
        for (entries) |entry| {
            const event = NetworkEvent{
                .topic = entry.topic,
                .payload = entry.payload,
                .source_node = entry.source_node,
                .timestamp = entry.timestamp_ms,
            };
            self.publishToTopic(event);
            self.local_bus.publish(event);
        }
        std.log.info("[DistributedEventBus] Replayed {d} events from WAL (start={d})", .{ entries.len, from_seq });
    }

    /// Push raw data that failed deserialization into the DLQ.
    /// Used internally by handleConnection; also callable from tests.
    fn pushParseFailureToDlq(self: *Self, raw_data: []const u8) void {
        self.pushToDlq("unknown", raw_data, "ParseError", "Failed to deserialize event");
    }

    /// Push a failed message to the DLQ if one is configured.
    fn pushToDlq(self: *Self, topic: []const u8, payload: []const u8, error_type: []const u8, error_message: []const u8) void {
        const dlq = self.dlq orelse return;
        dlq.push(.{
            .topic = topic,
            .payload = payload,
            .error_type = error_type,
            .error_message = error_message,
            .retry_count = 0,
        }) catch |err| {
            std.log.err("[DistributedEventBus] DLQ push failed: {}", .{err});
        };
    }
};

/// Cluster configuration for distributed event bus
pub const ClusterConfig = struct {
    node_id: []const u8,
    listen_port: u16,
    seed_nodes: []const SeedNode,
    heartbeat_interval_ms: u32 = 5000,

    pub const SeedNode = struct {
        id: []const u8,
        host: []const u8,
        port: u16,
    };
};

/// Unique per process: `zig build test` runs its six test binaries in parallel,
/// and two of them sharing a fixed relative directory delete each other's
/// segments mid-test (observed as `error.FileNotFound` from `createSegment`).
fn testWalDir(comptime base: []const u8, buf: *[64]u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "{s}_{d}", .{ base, std.c.getpid() });
}

fn scrubTestWalDir(path: []const u8) void {
    std.Io.Dir.cwd().deleteTree(std.testing.io, path) catch |err| {
        std.log.debug("test wal dir cleanup failed ({s}): {s}", .{ path, @errorName(err) });
    };
}

test "DistributedEventBus init subscribe publish" {
    const allocator = std.testing.allocator;
    var bus = try DistributedEventBus.init(allocator, std.testing.io, "test-node");
    defer bus.deinit();

    try std.testing.expectEqual(@as(usize, 0), bus.getNodeCount());

    var received: bool = false;
    const listener = struct {
        var flag: *bool = undefined;
        fn cb(evt: DistributedEventBus.NetworkEvent) void {
            if (std.mem.eql(u8, evt.topic, "test")) {
                flag.* = true;
            }
        }
    };
    listener.flag = &received;

    try bus.subscribe("test", listener.cb);
    try bus.publish("test", "hello");

    try std.testing.expect(received);
}

test "DistributedEventBus serializeEvent" {
    const event = DistributedEventBus.NetworkEvent{
        .topic = "t1",
        .payload = "p1",
        .source_node = "n1",
        .timestamp = 123,
    };
    var buf: [256]u8 = undefined;
    const serialized = DistributedEventBus.serializeEvent(event, &buf);
    try std.testing.expect(std.mem.containsAtLeast(u8, serialized, 1, "\"topic\":\"t1\""));
    try std.testing.expect(std.mem.containsAtLeast(u8, serialized, 1, "\"time\":123"));
}

test "DistributedEventBus parseEvent" {
    const allocator = std.testing.allocator;
    const data = "{\"topic\":\"test\",\"payload\":\"hello\",\"source\":\"node1\",\"time\":456}";

    const event = (try DistributedEventBus.parseEvent(allocator, data)) orelse {
        return error.ParseFailed;
    };
    defer allocator.free(event.topic);
    defer allocator.free(event.payload);
    defer allocator.free(event.source_node);

    try std.testing.expectEqualStrings("test", event.topic);
    try std.testing.expectEqualStrings("hello", event.payload);
    try std.testing.expectEqualStrings("node1", event.source_node);
    try std.testing.expectEqual(@as(i64, 456), event.timestamp);
}

// `parseEvent` makes three copies into the caller's allocator — one `dupe` per
// field — after the json tree has been built and released inside the call, and
// its caller reads `null` as "not an event": the verdict that puts the frame in
// the DLQ. An allocation failure in the second or third copy used to `return
// null` as well, so the copies already made belonged to nobody **and** a local
// memory failure travelled to the DLQ as a judgement about the peer's data.
// Those are two separate reds, so they are pinned separately.
const EventVerdict = enum { event, not_an_event, out_of_memory };

/// What `handleConnection` reads out of `parseEvent`, made explicit: dispatch
/// it, push it to the DLQ as a parse failure, or report that the frame was never
/// judged at all (the answer a `?NetworkEvent` return cannot carry).
fn classifyEvent(allocator: std.mem.Allocator, data: []const u8) EventVerdict {
    const maybe_event = DistributedEventBus.parseEvent(allocator, data) catch |err| switch (err) {
        error.OutOfMemory => return .out_of_memory,
    };
    return if (maybe_event) |_| .event else .not_an_event;
}

// Red on the old shape: the failed copy returned null while the two copies
// before it stayed allocated — `expected 3426, found 3417` on the byte
// accounting, plus two leaked buffers (5 bytes = "hello", 4 = "test") from the
// harness.
test "DistributedEventBus parseEvent releases the fields copied before a failed copy" {
    const allocator = std.testing.allocator;
    const data = "{\"topic\":\"test\",\"payload\":\"hello\",\"source\":\"node1\",\"time\":456}";

    // The failing index is counted rather than written down, so it stays the
    // *last* field copy — two copies already made — if the json tree's own
    // allocation count ever changes.
    var counting = std.testing.FailingAllocator.init(allocator, .{});
    const ok = (try DistributedEventBus.parseEvent(counting.allocator(), data)) orelse return error.TestUnexpectedResult;
    counting.allocator().free(ok.topic);
    counting.allocator().free(ok.payload);
    counting.allocator().free(ok.source_node);

    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = counting.alloc_index - 1 });
    // The failure is reported, so there is no event for the caller to release:
    // releasing the partial copies is the failing call's own job.
    _ = DistributedEventBus.parseEvent(failing.allocator(), data) catch null;
    try std.testing.expect(failing.has_induced_failure);

    // Every byte the failed call took was given back. The harness would report
    // this leak too; this is the local, immediate reading.
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

// Red on the old shape: `expected out_of_memory, found not_an_event` — the
// induced allocation failure came back as the DLQ verdict.
test "DistributedEventBus parseEvent reports an allocation failure as an error, not as a verdict" {
    const allocator = std.testing.allocator;
    const data = "{\"topic\":\"test\",\"payload\":\"hello\",\"source\":\"node1\",\"time\":456}";

    var counting = std.testing.FailingAllocator.init(allocator, .{});
    const ok = (try DistributedEventBus.parseEvent(counting.allocator(), data)) orelse return error.TestUnexpectedResult;
    counting.allocator().free(ok.topic);
    counting.allocator().free(ok.payload);
    counting.allocator().free(ok.source_node);

    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = counting.alloc_index - 1 });
    const verdict = classifyEvent(failing.allocator(), data);
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(EventVerdict.out_of_memory, verdict);

    // And the verdict the DLQ *is* for still comes back: bytes that are not an
    // event are not an event, whatever the allocator is doing.
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expectEqual(EventVerdict.not_an_event, classifyEvent(failing.allocator(), "not json at all"));
}

test "DistributedEventBus with WAL persistence" {
    const allocator = std.testing.allocator;

    var deb_dir_buf1: [64]u8 = undefined;
    const wal_dir = try testWalDir("wal_test_deb", &deb_dir_buf1);
    scrubTestWalDir(wal_dir);
    defer scrubTestWalDir(wal_dir);

    const wal_config = WALConfig{ .dir_path = wal_dir, .max_segment_size = 1024 * 1024 };
    var wal = try WAL.init(allocator, std.testing.io, wal_config);
    defer wal.deinit();

    var bus = try DistributedEventBus.init(allocator, std.testing.io, "test-node-wal");
    defer bus.deinit();

    bus.setWal(&wal);

    try bus.publish("test-topic", "msg-1");
    try bus.publish("test-topic", "msg-2");
    try bus.publish("test-topic", "msg-3");

    // Verify events were written to WAL
    try std.testing.expectEqual(@as(u64, 3), wal.lastIndex());

    // replayFromWal should not error (may return empty if readFrom is stub)
    try bus.replayFromWal();
}

test "DistributedEventBus DLQ on parse failure" {
    const allocator = std.testing.allocator;

    const dlq_config = DLQConfig{
        .max_age_seconds = 60,
        .retry_cooldown_seconds = 1,
        .max_retries = 3,
        .storage = .memory,
    };
    var dlq = try DLQ.init(allocator, dlq_config);
    defer dlq.deinit();

    var bus = try DistributedEventBus.init(allocator, std.testing.io, "test-node-dlq");
    defer bus.deinit();

    bus.setDlq(&dlq);

    try std.testing.expectEqual(@as(usize, 0), dlq.size());

    // Simulate parse failure by pushing malformed data through the internal helper
    bus.pushParseFailureToDlq("garbage-non-json-data");

    try std.testing.expectEqual(@as(usize, 1), dlq.size());
}

test "DistributedEventBus partitioner adds and removes nodes" {
    const allocator = std.testing.allocator;
    if (!@import("../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    var partitioner = Partitioner.init(allocator, .{ .virtual_nodes_per_node = 10 });
    defer partitioner.deinit();

    var bus = try DistributedEventBus.init(allocator, std.testing.io, "node-1");
    defer bus.deinit();

    bus.setPartitioner(&partitioner);

    // Self is registered automatically.
    try std.testing.expectEqual(@as(usize, 1), partitioner.nodeCount());

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 19001);
    try bus.connectToNode("node-2", addr);

    try std.testing.expectEqual(@as(usize, 2), bus.clusterSize());
    try std.testing.expectEqual(@as(usize, 2), partitioner.nodeCount());

    bus.disconnectNode("node-2");

    try std.testing.expectEqual(@as(usize, 1), bus.clusterSize());
    try std.testing.expectEqual(@as(usize, 1), partitioner.nodeCount());

    // Routing falls back to broadcast when the ring is empty.
    try bus.publish("orders.created", "payload");
}

test "DistributedEventBus DLQ send failure and requeue republish" {
    const allocator = std.testing.allocator;

    var dlq = try DLQ.init(allocator, .{
        .max_age_seconds = 60,
        .retry_cooldown_seconds = 0,
        .max_retries = 3,
        .storage = .memory,
    });
    defer dlq.deinit();

    var bus = try DistributedEventBus.init(allocator, std.testing.io, "dlq-replay");
    defer bus.deinit();

    bus.setDlq(&dlq);

    var received: bool = false;
    const Listener = struct {
        var flag: *bool = undefined;
        fn cb(evt: DistributedEventBus.NetworkEvent) void {
            if (std.mem.eql(u8, evt.topic, "retry.topic") and std.mem.eql(u8, evt.payload, "retry-payload")) {
                flag.* = true;
            }
        }
    };
    Listener.flag = &received;
    try bus.subscribe("retry.topic", Listener.cb);

    // Simulate a send failure landing in the DLQ.
    bus.pushToDlq("retry.topic", "retry-payload", "SendError", "simulated send failure");
    try std.testing.expectEqual(@as(usize, 1), dlq.size());

    // Manually trigger a DLQ requeue; the context-backed callback should republish through this bus.
    const requeued = try bus.requeueDlqEntries();
    try std.testing.expectEqual(@as(usize, 1), requeued);
    try std.testing.expect(received);
}

test "DistributedEventBus WAL replay triggers local subscribers" {
    const allocator = std.testing.allocator;

    var deb_dir_buf2: [64]u8 = undefined;
    const wal_dir = try testWalDir("wal_test_deb", &deb_dir_buf2);
    scrubTestWalDir(wal_dir);
    defer scrubTestWalDir(wal_dir);

    const wal_config = WALConfig{ .dir_path = wal_dir, .max_segment_size = 1024 * 1024 };
    var wal = try WAL.init(allocator, std.testing.io, wal_config);
    defer wal.deinit();

    var bus = try DistributedEventBus.init(allocator, std.testing.io, "wal-replay-bus");
    defer bus.deinit();
    bus.setWal(&wal);

    var received: usize = 0;
    const Listener = struct {
        var count: *usize = undefined;
        fn cb(evt: DistributedEventBus.NetworkEvent) void {
            if (std.mem.eql(u8, evt.topic, "replay.topic")) {
                count.* += 1;
            }
        }
    };
    Listener.count = &received;
    try bus.subscribe("replay.topic", Listener.cb);

    try bus.publish("replay.topic", "msg-1");
    try bus.publish("replay.topic", "msg-2");

    // Reset counter and replay only uncommitted entries.
    received = 0;
    wal.markCommitted(1);
    try bus.replayFromWal();

    try std.testing.expectEqual(@as(usize, 1), received);
}

test "DistributedEventBus DLQ requeue routes to owning bus" {
    const allocator = std.testing.allocator;

    const config = DLQConfig{
        .max_age_seconds = 60,
        .retry_cooldown_seconds = 0,
        .max_retries = 3,
        .storage = .memory,
    };

    var dlq_a = try DLQ.init(allocator, config);
    defer dlq_a.deinit();
    var dlq_b = try DLQ.init(allocator, config);
    defer dlq_b.deinit();

    var bus_a = try DistributedEventBus.init(allocator, std.testing.io, "bus-a");
    defer bus_a.deinit();
    bus_a.setDlq(&dlq_a);

    var bus_b = try DistributedEventBus.init(allocator, std.testing.io, "bus-b");
    defer bus_b.deinit();
    bus_b.setDlq(&dlq_b);

    var received_a: bool = false;
    var received_b: bool = false;

    const ListenerA = struct {
        var flag: *bool = undefined;
        fn cb(evt: DistributedEventBus.NetworkEvent) void {
            if (std.mem.eql(u8, evt.topic, "topic.a") and std.mem.eql(u8, evt.payload, "payload-a")) {
                flag.* = true;
            }
        }
    };
    ListenerA.flag = &received_a;

    const ListenerB = struct {
        var flag: *bool = undefined;
        fn cb(evt: DistributedEventBus.NetworkEvent) void {
            if (std.mem.eql(u8, evt.topic, "topic.b") and std.mem.eql(u8, evt.payload, "payload-b")) {
                flag.* = true;
            }
        }
    };
    ListenerB.flag = &received_b;

    try bus_a.subscribe("topic.a", ListenerA.cb);
    try bus_b.subscribe("topic.b", ListenerB.cb);

    bus_a.pushToDlq("topic.a", "payload-a", "SendError", "simulated");
    bus_b.pushToDlq("topic.b", "payload-b", "SendError", "simulated");

    const requeued_a = try bus_a.requeueDlqEntries();
    try std.testing.expectEqual(@as(usize, 1), requeued_a);
    try std.testing.expect(received_a);
    try std.testing.expect(!received_b);

    const requeued_b = try bus_b.requeueDlqEntries();
    try std.testing.expectEqual(@as(usize, 1), requeued_b);
    try std.testing.expect(received_b);
}

test "DistributedEventBus duplicate connect reconciles partitioner" {
    const allocator = std.testing.allocator;
    if (!@import("../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    var partitioner = Partitioner.init(allocator, .{ .virtual_nodes_per_node = 10 });
    defer partitioner.deinit();

    var bus = try DistributedEventBus.init(allocator, std.testing.io, "node-1");
    defer bus.deinit();

    bus.setPartitioner(&partitioner);

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 19002);
    try bus.connectToNode("node-2", addr);
    try std.testing.expectEqual(@as(usize, 2), partitioner.nodeCount());

    // Simulate an external subsystem removing the node from the ring.
    partitioner.removeNode("node-2");
    try std.testing.expectEqual(@as(usize, 1), partitioner.nodeCount());

    // Reconnecting the same logical node should add it back to the ring.
    try bus.connectToNode("node-2", addr);
    try std.testing.expectEqual(@as(usize, 2), partitioner.nodeCount());
}

// ── Framing + L1 (`docs/reference/DISTRIBUTED.md`) ────────────────
//
// These tests drive `handleConnection` directly over a socketpair: it is the
// bare two-ended stream the framing exists for, and it keeps them off the
// network (`NetworkProbe` gates the loopback ones). The peer half is closed
// before the call, so the framed loop drains what is buffered and stops at EOF
// — no thread and no read timing, except where a split into two separately
// observed reads is the thing under test.

/// The bytes of one bus frame, built the way `sendEventFrame` builds them:
/// `[4-byte BE len][mac32][json]` with a key, `[4-byte BE len][json]` without.
/// The MAC is keyed with the **sender's own** key, which is what the receiver
/// looks up for the peer its handshake bound (`peer_keys[bound_id]`) — so a
/// fixture that MAC'd with the receiver's key, or with a cluster secret, would
/// not be a frame any receiver accepts.
fn testFrame(allocator: std.mem.Allocator, key: ?[32]u8, json: []const u8) ![]u8 {
    const mac_len: usize = if (key != null) auth_mac_bytes else 0;
    const frame = try allocator.alloc(u8, 4 + mac_len + json.len);
    std.mem.writeInt(u32, frame[0..4], @intCast(mac_len + json.len), .big);
    if (key) |k| {
        var mac: [auth_mac_bytes]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, json, &k);
        @memcpy(frame[4..][0..auth_mac_bytes], &mac);
    }
    @memcpy(frame[4 + mac_len ..], json);
    return frame;
}

/// Hand `bytes` to `bus.handleConnection` as the peer end of a fresh socketpair,
/// with the writer half already closed. The writer half is closed *before* the
/// call, so this is only usable on the **bare** path: a bus with credentials
/// sends its challenge first, and a closed peer end turns that into an
/// immediate write error. Authenticated connections need a peer that answers —
/// see `feedAuthed`.
fn feedFrame(bus: *DistributedEventBus, bytes: []const u8) !void {
    var fds: [2]std.posix.socket_t = undefined;
    const rc = std.posix.system.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds);
    switch (std.posix.errno(rc)) {
        .SUCCESS => {},
        else => return error.SkipZigTest,
    }
    const reader_side = std.Io.net.Stream{ .socket = .{ .handle = fds[0], .address = undefined } };
    const writer_side = std.Io.net.Stream{ .socket = .{ .handle = fds[1], .address = undefined } };
    sockread.writeFull(writer_side, bytes) catch |err| {
        writer_side.close(std.testing.io);
        reader_side.close(std.testing.io);
        return err;
    };
    writer_side.close(std.testing.io);
    bus.is_running = true;
    bus.handleConnection(reader_side);
    bus.is_running = false;
}

// ── Driver for authenticated connections ────────────────────────────────────
//
// A bound connection is a *conversation* — receiver challenges, peer answers,
// receiver answers back — so a fixture that only writes bytes is not a peer any
// more. These helpers play the peer end while `handleConnection` runs on
// another thread, which is also what makes "the connection was closed" an
// observable outcome: a frame written after the receiver gave up reaches
// nobody.

/// Both ends of a fresh `socketpair`.
const SocketPair = struct {
    /// Handed to `handleConnection`.
    conn: std.Io.net.Stream,
    /// The peer end the test drives.
    peer: std.Io.net.Stream,
};

fn openSocketPair() !SocketPair {
    var fds: [2]std.posix.socket_t = undefined;
    const rc = std.posix.system.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds);
    switch (std.posix.errno(rc)) {
        .SUCCESS => {},
        else => return error.SkipZigTest,
    }
    return .{
        .conn = std.Io.net.Stream{ .socket = .{ .handle = fds[0], .address = undefined } },
        .peer = std.Io.net.Stream{ .socket = .{ .handle = fds[1], .address = undefined } },
    };
}

/// Read one length-prefixed handshake message from the peer end. Null on EOF or
/// a short read — which is also how "the receiver hung up" shows up here.
fn peerReadMessage(allocator: std.mem.Allocator, sock: std.Io.net.Stream) ?[]u8 {
    var len_buf: [4]u8 = undefined;
    sockread.readFull(sock, &len_buf) catch |err| {
        std.log.debug("[test] peer read stopped: {}", .{err});
        return null;
    };
    const n = std.mem.readInt(u32, &len_buf, .big);
    if (n == 0 or n > max_frame_size) return null;
    const body = allocator.alloc(u8, n) catch return null;
    sockread.readFull(sock, body) catch |err| {
        std.log.debug("[test] peer read stopped mid-message: {}", .{err});
        allocator.free(body);
        return null;
    };
    return body;
}

fn peerWriteMessage(sock: std.Io.net.Stream, body: []const u8) !void {
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(body.len), .big);
    try sockread.writevAll(sock, &.{ &len_buf, body });
}

/// The dialer half, played from the peer end: answer the receiver's challenge as
/// `claim` (signing with `sign_key`) and require the receiver to prove itself
/// with `receiver_key`. Returns the response body it sent, so a test can replay
/// those exact bytes on a fresh connection.
fn peerAnswerChallenge(
    allocator: std.mem.Allocator,
    sock: std.Io.net.Stream,
    claim: []const u8,
    sign_key: [32]u8,
    receiver_id: []const u8,
    receiver_key: [32]u8,
) ![]u8 {
    const challenge = peerReadMessage(allocator, sock) orelse return error.HandshakeRefused;
    defer allocator.free(challenge);
    if (challenge.len != handshake_nonce_bytes) return error.HandshakeRefused;

    var dc: [handshake_nonce_bytes]u8 = undefined;
    std.Io.randomSecure(std.testing.io, &dc) catch return error.EntropyUnavailable;

    const response = try allocator.alloc(u8, handshake_nonce_bytes + claim.len + auth_mac_bytes);
    errdefer allocator.free(response);
    @memcpy(response[0..handshake_nonce_bytes], &dc);
    @memcpy(response[handshake_nonce_bytes..][0..claim.len], claim);
    var claim_hmac = std.crypto.auth.hmac.sha2.HmacSha256.init(&sign_key);
    claim_hmac.update(claim);
    claim_hmac.update(challenge);
    claim_hmac.update(&dc);
    claim_hmac.final(response[handshake_nonce_bytes + claim.len ..][0..auth_mac_bytes]);
    try peerWriteMessage(sock, response);

    // ③ The receiver's half of the mutual exchange, over the `dc` above.
    const reply = peerReadMessage(allocator, sock) orelse return error.HandshakeRefused;
    defer allocator.free(reply);
    if (reply.len < 1 + auth_mac_bytes) return error.HandshakeRefused;
    const reply_id = reply[0 .. reply.len - auth_mac_bytes];
    try std.testing.expectEqualStrings(receiver_id, reply_id);
    var expected: [auth_mac_bytes]u8 = undefined;
    var reply_hmac = std.crypto.auth.hmac.sha2.HmacSha256.init(&receiver_key);
    reply_hmac.update(reply_id);
    reply_hmac.update(&dc);
    reply_hmac.final(&expected);
    try std.testing.expectEqualSlices(u8, &expected, reply[reply.len - auth_mac_bytes ..]);
    return response;
}

/// Write one event frame from the peer end. `key` null writes a bare frame.
fn peerWriteFrame(allocator: std.mem.Allocator, sock: std.Io.net.Stream, key: ?[32]u8, json: []const u8) !void {
    const frame = try testFrame(allocator, key, json);
    defer allocator.free(frame);
    try sockread.writeFull(sock, frame);
}

/// The **receiver** half, played from the peer end — the counterpart of
/// `peerAnswerChallenge`, for tests about what the dialer does with the answer.
/// `reply_key` is the credential the reply is signed with, so a test can hand an
/// otherwise honest receiver the wrong one and watch the dialer refuse it.
/// `claim_key` is what the receiver uses to check the dialer's claim.
fn peerServeAsReceiver(
    allocator: std.mem.Allocator,
    sock: std.Io.net.Stream,
    receiver_id: []const u8,
    reply_key: [32]u8,
    claim_key: [32]u8,
) !void {
    var challenge: [handshake_nonce_bytes]u8 = undefined;
    std.Io.randomSecure(std.testing.io, &challenge) catch return error.EntropyUnavailable;
    try peerWriteMessage(sock, &challenge);

    const response = peerReadMessage(allocator, sock) orelse return error.HandshakeRefused;
    defer allocator.free(response);
    if (response.len < handshake_nonce_bytes + 1 + auth_mac_bytes) return error.HandshakeRefused;
    const dc = response[0..handshake_nonce_bytes];
    const claim = response[handshake_nonce_bytes .. response.len - auth_mac_bytes];
    // The claim is checked before the reply goes out, exactly like the real
    // receiver: an unproven dialer gets nothing back. And like `bindInbound`
    // it *hangs up* — a refusal without the close leaves the dialer's reply
    // read blocked on a socket nobody will ever write to again.
    var expected: [auth_mac_bytes]u8 = undefined;
    var claim_hmac = std.crypto.auth.hmac.sha2.HmacSha256.init(&claim_key);
    claim_hmac.update(claim);
    claim_hmac.update(&challenge);
    claim_hmac.update(dc);
    claim_hmac.final(&expected);
    if (!ClusterAuth.timingSafeEql(&expected, response[response.len - auth_mac_bytes ..][0..auth_mac_bytes])) {
        sock.close(std.testing.io);
        return error.HandshakeRefused;
    }

    const reply = try allocator.alloc(u8, receiver_id.len + auth_mac_bytes);
    defer allocator.free(reply);
    @memcpy(reply[0..receiver_id.len], receiver_id);
    var reply_hmac = std.crypto.auth.hmac.sha2.HmacSha256.init(&reply_key);
    reply_hmac.update(receiver_id);
    reply_hmac.update(dc);
    reply_hmac.final(reply[receiver_id.len..][0..auth_mac_bytes]);
    try peerWriteMessage(sock, reply);
}

/// A `peerServeAsReceiver` running on its own thread, so the test thread can be
/// the dialer (`bindOutbound` blocks reading the challenge).
const ReceiverFixture = struct {
    allocator: std.mem.Allocator,
    sock: std.Io.net.Stream,
    id: []const u8,
    reply_key: [32]u8,
    claim_key: [32]u8,
    err: ?anyerror = null,

    fn run(self: *ReceiverFixture) void {
        peerServeAsReceiver(self.allocator, self.sock, self.id, self.reply_key, self.claim_key) catch |e| {
            self.err = e;
            return;
        };
        self.err = null;
    }
};

/// One authenticated connection to `bus`: complete the handshake as `claim`
/// (holding `sign_key`) and then write every frame in `frames`, MAC'd with
/// `frame_key`. The receiver's own key is taken from `bus.own_key`, so the
/// mutual half of the exchange is checked too.
///
/// A receiver that refuses the handshake simply closes, which is why this does
/// not report an error: the assertion in every refusal test is that nothing was
/// delivered — including the frames written **after** the refusal, since a
/// closed connection has to stay closed.
fn feedAuthed(
    bus: *DistributedEventBus,
    claim: []const u8,
    sign_key: [32]u8,
    frame_key: ?[32]u8,
    frames: []const []const u8,
) void {
    const allocator = std.testing.allocator;
    const pair = openSocketPair() catch {
        std.log.debug("[test] no socketpair on this platform", .{});
        return;
    };

    bus.is_running = true;
    const reader = std.Thread.spawn(.{}, DistributedEventBus.handleConnection, .{ bus, pair.conn }) catch {
        pair.conn.close(std.testing.io);
        pair.peer.close(std.testing.io);
        return;
    };
    defer {
        pair.peer.close(std.testing.io);
        reader.join();
        bus.is_running = false;
    }

    const receiver_key = bus.own_key orelse {
        std.log.debug("[test] feedAuthed needs an own_key on the receiver", .{});
        return;
    };
    const response = peerAnswerChallenge(allocator, pair.peer, claim, sign_key, bus.node_id, receiver_key) catch |err| {
        // Expected for the refusal tests: the receiver hung up instead of
        // answering, and the frames below land on a closed socket.
        std.log.debug("[test] peer handshake ended: {}", .{err});
        for (frames) |json| peerWriteFrame(allocator, pair.peer, frame_key, json) catch |werr| {
            std.log.debug("[test] write to a closed connection: {}", .{werr});
        };
        return;
    };
    allocator.free(response);

    for (frames) |json| {
        peerWriteFrame(allocator, pair.peer, frame_key, json) catch |err| {
            std.log.debug("[test] peer write stopped: {}", .{err});
            return;
        };
    }
}

/// A bus with a subscriber that counts events on one topic. `received` is the
/// caller's counter, so a test can reset it between two feeds.
fn framedBus(allocator: std.mem.Allocator, node_id: []const u8, topic: []const u8, received: *usize) !DistributedEventBus {
    var bus = try DistributedEventBus.init(allocator, std.testing.io, node_id);
    errdefer bus.deinit();
    const Listener = struct {
        var count: *usize = undefined;
        var expected: []const u8 = undefined;
        fn cb(evt: DistributedEventBus.NetworkEvent) void {
            if (std.mem.eql(u8, evt.topic, expected)) count.* += 1;
        }
    };
    Listener.count = received;
    Listener.expected = topic;
    try bus.subscribe(topic, Listener.cb);
    return bus;
}

test "a frame split across two writes delivers exactly one event" {
    const allocator = std.testing.allocator;
    var received: usize = 0;
    var bus = try framedBus(allocator, "split-node", "split.topic", &received);
    defer bus.deinit();

    var json_buf: [600]u8 = undefined;
    const long_payload: [400]u8 = @splat('x');
    const json = DistributedEventBus.serializeEvent(.{
        .topic = "split.topic",
        .payload = &long_payload,
        .source_node = "peer",
        .timestamp = 7,
    }, &json_buf);
    try std.testing.expect(json.len > 400);
    const frame = try testFrame(allocator, null, json);
    defer allocator.free(frame);

    // Split inside the payload string, so the first chunk cannot parse as a
    // complete event on its own (`"source"` has not arrived yet). That is the
    // shape a real TCP stream produces, and the reason why one read cannot be
    // one message: on the old loop the first chunk failed to parse and the
    // second failed too — the event was lost.
    const source_at = std.mem.indexOf(u8, frame, "\"source\"") orelse frame.len;
    const cut = frame.len / 2;
    try std.testing.expect(cut > 16 and cut < source_at);

    var fds: [2]std.posix.socket_t = undefined;
    const rc = std.posix.system.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds);
    switch (std.posix.errno(rc)) {
        .SUCCESS => {},
        else => return error.SkipZigTest,
    }
    const reader_side = std.Io.net.Stream{ .socket = .{ .handle = fds[0], .address = undefined } };
    const writer_side = std.Io.net.Stream{ .socket = .{ .handle = fds[1], .address = undefined } };

    bus.is_running = true;
    const reader = try std.Thread.spawn(.{}, DistributedEventBus.handleConnection, .{ &bus, reader_side });
    try sockread.writeFull(writer_side, frame[0..cut]);
    // Let the reader take the first chunk and block on the rest. Without the
    // gap the kernel hands both chunks over in one read, and the split — the
    // whole point of this test — would never happen.
    std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(100), .awake) catch |err| {
        std.log.debug("[test] inter-chunk wait ({})", .{err});
    };
    try sockread.writeFull(writer_side, frame[cut..]);
    writer_side.close(std.testing.io);
    reader.join();
    bus.is_running = false;

    try std.testing.expectEqual(@as(usize, 1), received);
}

test "two frames in one write deliver both events" {
    const allocator = std.testing.allocator;
    var received: usize = 0;
    var bus = try framedBus(allocator, "pair-node", "pair.topic", &received);
    defer bus.deinit();

    var json_a_buf: [128]u8 = undefined;
    var json_b_buf: [128]u8 = undefined;
    const json_a = DistributedEventBus.serializeEvent(.{
        .topic = "pair.topic",
        .payload = "first",
        .source_node = "peer",
        .timestamp = 1,
    }, &json_a_buf);
    const json_b = DistributedEventBus.serializeEvent(.{
        .topic = "pair.topic",
        .payload = "second",
        .source_node = "peer",
        .timestamp = 2,
    }, &json_b_buf);

    const frame_a = try testFrame(allocator, null, json_a);
    defer allocator.free(frame_a);
    const frame_b = try testFrame(allocator, null, json_b);
    defer allocator.free(frame_b);

    // Both messages in a single write. The old loop read once per message, so
    // the second one was silently discarded — this is that data loss.
    const both = try std.mem.concat(allocator, u8, &.{ frame_a, frame_b });
    defer allocator.free(both);
    try feedFrame(&bus, both);

    try std.testing.expectEqual(@as(usize, 2), received);
}

test "a signed frame round-trips: publish → wire → subscriber" {
    const allocator = std.testing.allocator;
    const sender_key: [32]u8 = @splat(0x5a);
    const receiver_key: [32]u8 = @splat(0x51);
    const topic = "wire.topic";

    // The sender half: a real node with its own credential, writing to the peer
    // end of a socketpair instead of dialling.
    var sender = try DistributedEventBus.init(allocator, std.testing.io, "sender-node");
    defer sender.deinit();
    sender.setOwnKey(sender_key);

    const pair = try openSocketPair();
    const peer_side = pair.conn;
    const bus_side = pair.peer;
    _ = try sender.registerNode("receiver-node", try std.Io.net.IpAddress.parseIp4("127.0.0.1", 19100), peer_side);

    try sender.publish(topic, "signed-payload");

    // What actually went out: `[4-byte BE len][mac32][json]`, `len` covering the
    // MAC and the json, and the MAC over the **json bytes only**.
    var len_buf: [4]u8 = undefined;
    try sockread.readFull(bus_side, &len_buf);
    const body_len = std.mem.readInt(u32, &len_buf, .big);
    const body = try allocator.alloc(u8, body_len);
    defer allocator.free(body);
    try sockread.readFull(bus_side, body);
    bus_side.close(std.testing.io);

    try std.testing.expect(body_len > auth_mac_bytes);
    const json = body[auth_mac_bytes..];
    // The key is the **sender's own**, which is what the receiver looks up for
    // the peer its handshake bound. The receiver's key must not verify, or the
    // two directions would disagree about who signs what.
    var expected_mac: [auth_mac_bytes]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&expected_mac, json, &sender_key);
    try std.testing.expectEqualSlices(u8, &expected_mac, body[0..auth_mac_bytes]);
    var peer_keyed: [auth_mac_bytes]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&peer_keyed, json, &receiver_key);
    try std.testing.expect(!std.mem.eql(u8, &peer_keyed, body[0..auth_mac_bytes]));
    const parsed = (try DistributedEventBus.parseEvent(allocator, json)) orelse return error.TestUnexpectedResult;
    defer allocator.free(parsed.topic);
    defer allocator.free(parsed.payload);
    defer allocator.free(parsed.source_node);
    try std.testing.expectEqualStrings(topic, parsed.topic);
    try std.testing.expectEqualStrings("signed-payload", parsed.payload);
    try std.testing.expectEqualStrings("sender-node", parsed.source_node);

    // …and the same json is what a receiving bus dispatches: the peer plays
    // `sender-node` through a real handshake (holding its own key), and the
    // receiver verifies with the key it holds for that id.
    var received: usize = 0;
    var receiver = try framedBus(allocator, "receiver-node", topic, &received);
    defer receiver.deinit();
    receiver.setOwnKey(receiver_key);
    try receiver.setPeerKey("sender-node", sender_key);
    feedAuthed(&receiver, "sender-node", sender_key, sender_key, &.{json});

    try std.testing.expectEqual(@as(usize, 1), received);
}

test "a frame signed with another key is dropped" {
    const allocator = std.testing.allocator;
    const peer_key: [32]u8 = @splat(0x11);
    const other_key: [32]u8 = @splat(0x22);
    const receiver_key: [32]u8 = @splat(0x23);

    var json_buf: [128]u8 = undefined;
    const json = DistributedEventBus.serializeEvent(.{
        .topic = "key.topic",
        .payload = "confidential",
        .source_node = "peer-a",
        .timestamp = 3,
        .seq = 1,
    }, &json_buf);

    var received: usize = 0;
    var bus = try framedBus(allocator, "key-node", "key.topic", &received);
    defer bus.deinit();
    bus.setOwnKey(receiver_key);
    try bus.setPeerKey("peer-a", peer_key);

    // The handshake succeeds — the peer really does hold `peer_key` — and then it
    // signs the frame with a key the receiver holds nothing for. The key is not
    // negotiated per frame, it is the one the bind established.
    feedAuthed(&bus, "peer-a", peer_key, other_key, &.{json});
    try std.testing.expectEqual(@as(usize, 0), received);

    // Positive control: the same json, from the same bound peer, signed with the
    // key that peer is known by. Delivered — so the assertion above is about the
    // key and not about a frame that could never arrive.
    feedAuthed(&bus, "peer-a", peer_key, peer_key, &.{json});
    try std.testing.expectEqual(@as(usize, 1), received);
}

test "a frame signed with another key is counted as an auth failure in the wired metrics" {
    const allocator = std.testing.allocator;
    const peer_key: [32]u8 = @splat(0x11);
    const other_key: [32]u8 = @splat(0x22);
    const receiver_key: [32]u8 = @splat(0x23);

    var json_buf: [128]u8 = undefined;
    const json = DistributedEventBus.serializeEvent(.{
        .topic = "key.topic",
        .payload = "confidential",
        .source_node = "peer-a",
        .timestamp = 3,
        .seq = 1,
    }, &json_buf);

    var received: usize = 0;
    var bus = try framedBus(allocator, "key-metrics-node", "key.topic", &received);
    defer bus.deinit();
    bus.setOwnKey(receiver_key);
    try bus.setPeerKey("peer-a", peer_key);
    var metrics = ClusterMetrics.init(allocator);
    bus.setMetrics(&metrics);

    // Wrong key: dropped at the MAC check — and now counted, and not received.
    feedAuthed(&bus, "peer-a", peer_key, other_key, &.{json});
    try std.testing.expectEqual(@as(usize, 0), received);
    try std.testing.expectEqual(@as(u64, 1), metrics.auth_failures.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), metrics.messages_received.load(.monotonic));

    // Positive control: the right key delivers and counts as received, and is
    // not itself an auth failure.
    feedAuthed(&bus, "peer-a", peer_key, peer_key, &.{json});
    try std.testing.expectEqual(@as(usize, 1), received);
    try std.testing.expectEqual(@as(u64, 1), metrics.auth_failures.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1), metrics.messages_received.load(.monotonic));
}

test "sendEventFrame counts outbound frames and write failures in the wired metrics" {
    const allocator = std.testing.allocator;
    var bus = try DistributedEventBus.init(allocator, std.testing.io, "metrics-sender");
    defer bus.deinit();
    var metrics = ClusterMetrics.init(allocator);
    bus.setMetrics(&metrics);

    var fds: [2]std.posix.socket_t = undefined;
    const rc = std.posix.system.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds);
    switch (std.posix.errno(rc)) {
        .SUCCESS => {},
        else => return error.SkipZigTest,
    }
    const writer = std.Io.net.Stream{ .socket = .{ .handle = fds[0], .address = undefined } };
    const reader = std.Io.net.Stream{ .socket = .{ .handle = fds[1], .address = undefined } };
    defer reader.close(std.testing.io);

    // No credentials: the bare frame shape, 4-byte length prefix + json.
    const json = "{\"topic\":\"m\",\"payload\":\"x\",\"source\":\"metrics-sender\",\"time\":1}";
    try bus.sendEventFrame(writer, json);
    try std.testing.expectEqual(@as(u64, 1), metrics.messages_sent.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 4 + json.len), metrics.bytes_sent.load(.monotonic));

    // A failed write is counted as a failed delivery (and still reported to the
    // caller — the counter does not swallow the error).
    writer.close(std.testing.io);
    if (bus.sendEventFrame(writer, json)) |_| {
        return error.TestUnexpectedResult;
    } else |_| {}
    try std.testing.expectEqual(@as(u64, 1), metrics.messages_failed.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 1), metrics.messages_sent.load(.monotonic));
}

test "a frame whose json changed after signing is dropped" {
    const allocator = std.testing.allocator;
    const peer_key: [32]u8 = @splat(0x33);
    const receiver_key: [32]u8 = @splat(0x34);

    var json_buf: [128]u8 = undefined;
    const json = DistributedEventBus.serializeEvent(.{
        .topic = "tamper.topic",
        .payload = "original-payload",
        .source_node = "peer-t",
        .timestamp = 4,
        .seq = 1,
    }, &json_buf);
    const frame = try testFrame(allocator, peer_key, json);
    defer allocator.free(frame);

    // Flip one byte of the payload value, leaving the JSON valid and the topic —
    // which is what the subscriber matches on — untouched: a frame that would be
    // counted if it were accepted.
    const payload_at = std.mem.indexOf(u8, frame, "\"payload\":\"") orelse 0;
    try std.testing.expect(payload_at > 0);
    const tampered = try allocator.dupe(u8, frame);
    defer allocator.free(tampered);
    tampered[payload_at + "\"payload\":\"".len] ^= 0x01;
    try std.testing.expect(!std.mem.eql(u8, frame, tampered));
    const tampered_json = tampered[4 + auth_mac_bytes ..];

    var received: usize = 0;
    var bus = try framedBus(allocator, "tamper-node", "tamper.topic", &received);
    defer bus.deinit();
    bus.setOwnKey(receiver_key);
    try bus.setPeerKey("peer-t", peer_key);

    // Positive control: the untampered json on a bound connection is delivered.
    feedAuthed(&bus, "peer-t", peer_key, peer_key, &.{json});
    try std.testing.expectEqual(@as(usize, 1), received);

    // Changed after signing → the MAC no longer matches → the connection is
    // dropped, and nothing is dispatched (the frame never reaches `parseEvent`,
    // so it is not a DLQ entry either). `seq` is one higher so the assertion is
    // about the tag and not about the replay window.
    feedAuthed(&bus, "peer-t", peer_key, peer_key, &.{tampered_json});
    try std.testing.expectEqual(@as(usize, 1), received);
}

test "without a secret the frame is length-prefixed with no MAC, and accepted" {
    const allocator = std.testing.allocator;
    const topic = "bare.topic";

    // Sent by a real node with no secret: the standalone path, which keeps
    // working — "bare" means framed with the MAC omitted, not unframed.
    var sender = try DistributedEventBus.init(allocator, std.testing.io, "bare-sender");
    defer sender.deinit();

    var fds: [2]std.posix.socket_t = undefined;
    const rc = std.posix.system.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds);
    switch (std.posix.errno(rc)) {
        .SUCCESS => {},
        else => return error.SkipZigTest,
    }
    const peer_side = std.Io.net.Stream{ .socket = .{ .handle = fds[0], .address = undefined } };
    const bus_side = std.Io.net.Stream{ .socket = .{ .handle = fds[1], .address = undefined } };
    _ = try sender.registerNode("bare-receiver", try std.Io.net.IpAddress.parseIp4("127.0.0.1", 19101), peer_side);

    try sender.publish(topic, "bare-payload");

    var len_buf: [4]u8 = undefined;
    try sockread.readFull(bus_side, &len_buf);
    const body_len = std.mem.readInt(u32, &len_buf, .big);
    const body = try allocator.alloc(u8, body_len);
    defer allocator.free(body);
    try sockread.readFull(bus_side, body);
    bus_side.close(std.testing.io);

    // The whole body is the json: no MAC bytes anywhere in the frame. Length is
    // the check — re-rendering the parsed event has to come back the same size,
    // which only holds when the frame added nothing to the json.
    const parsed = (try DistributedEventBus.parseEvent(allocator, body)) orelse return error.TestUnexpectedResult;
    defer allocator.free(parsed.topic);
    defer allocator.free(parsed.payload);
    defer allocator.free(parsed.source_node);
    try std.testing.expectEqualStrings(topic, parsed.topic);
    try std.testing.expectEqualStrings("bare-payload", parsed.payload);
    try std.testing.expectEqualStrings("bare-sender", parsed.source_node);
    try std.testing.expect(std.mem.startsWith(u8, body, "{\"topic\":\""));
    try std.testing.expectEqual(body.len, DistributedEventBus.eventJsonSize(parsed));

    var received: usize = 0;
    var receiver = try framedBus(allocator, "bare-receiver", topic, &received);
    defer receiver.deinit();
    // No `setClusterSecret`: this bus is the standalone deployment `start()`
    // warns about.
    try std.testing.expect(receiver.cluster_secret == null);

    const frame = try allocator.alloc(u8, 4 + body_len);
    defer allocator.free(frame);
    @memcpy(frame[0..4], &len_buf);
    @memcpy(frame[4..], body);
    try feedFrame(&receiver, frame);

    try std.testing.expectEqual(@as(usize, 1), received);
}

// ── Closing the five §14 leftovers ──────────────────────────────────────────
//
// Each of these is red under the behaviour it replaced; the mutation that proves
// it is named in `docs/reference/DISTRIBUTED.md

test "a payload containing quoted field names cannot steer the parse" {
    const allocator = std.testing.allocator;
    // Valid JSON whose *payload value* contains the literal `"topic"` and
    // `"source"` (escaped, as real JSON has it). The substring matcher this
    // replaced stopped at the first `"` it met after the key — the escape before
    // `topic` — and read `"source"` out of the payload, so it returned a
    // truncated payload and the wrong source node.
    const json =
        "{\"topic\":\"quoted.topic\",\"payload\":\"say \\\"topic\\\" from \\\"source\\\"\",\"source\":\"node-a\",\"time\":9}";

    const event = (try DistributedEventBus.parseEvent(allocator, json)) orelse return error.TestUnexpectedResult;
    defer allocator.free(event.topic);
    defer allocator.free(event.payload);
    defer allocator.free(event.source_node);

    try std.testing.expectEqualStrings("quoted.topic", event.topic);
    try std.testing.expectEqualStrings("say \"topic\" from \"source\"", event.payload);
    try std.testing.expectEqualStrings("node-a", event.source_node);
    try std.testing.expectEqual(@as(i64, 9), event.timestamp);
}

test "a payload that injects a duplicate field is not delivered as somebody else" {
    const allocator = std.testing.allocator;
    // `serializeEvent` now escapes, so this payload's quotes reach the wire as
    // `\"` and the document has exactly one `"source"` field. That is the fix for
    // the vector this test used to reproduce: the injection is inert, and the
    // event round-trips with the text intact **as payload data**.
    var json_buf: [512]u8 = undefined;
    const json = DistributedEventBus.serializeEvent(.{
        .topic = "inject.topic",
        .payload = "y\",\"source\":\"node-b",
        .source_node = "node-a",
        .timestamp = 11,
    }, &json_buf);
    // The payload's `"source":"node-b"` is inside a JSON string, so the document
    // must NOT contain it as a field…
    try std.testing.expect(!std.mem.containsAtLeast(u8, json, 1, "\"source\":\"node-b\""));
    // …and the real source is still the node that sent it.
    try std.testing.expect(std.mem.containsAtLeast(u8, json, 1, "\"source\":\"node-a\""));

    var received: usize = 0;
    var bus = try framedBus(allocator, "inject-node", "inject.topic", &received);
    defer bus.deinit();

    const frame = try testFrame(allocator, null, json);
    defer allocator.free(frame);
    try feedFrame(&bus, frame);

    // Delivered, with the injected text as *data* — and crucially still attributed
    // to `node-a`, not to the `node-b` the payload tried to install. Before
    // escaping this dispatched an event whose `source_node` was `node-b`; before
    // the JSON parser it read the injected field as the source.
    try std.testing.expectEqual(@as(usize, 1), received);
}

// ── Identity binding: the §7 red-evidence list ──────────────────────────────
//
// `docs/reference/DISTRIBUTED.md
// exists for; #3 is the criterion for the whole design — the previous scheme
// (`identityKey`, a key derived from the value the frame itself claims) **passes**
// it whenever the attacker holds the cluster secret.

test "a claim answered with another node's key is refused" {
    const allocator = std.testing.allocator;
    const node_a_key: [32]u8 = @splat(0xa1);
    const node_b_key: [32]u8 = @splat(0xb2);
    const receiver_key: [32]u8 = @splat(0xc3);

    var json_buf: [256]u8 = undefined;
    const json = DistributedEventBus.serializeEvent(.{
        .topic = "claim.topic",
        .payload = "p",
        .source_node = "node-b",
        .timestamp = 12,
        .seq = 1,
    }, &json_buf);

    var received: usize = 0;
    var bus = try framedBus(allocator, "claim-node", "claim.topic", &received);
    defer bus.deinit();
    bus.setOwnKey(receiver_key);
    try bus.setPeerKey("node-a", node_a_key);
    try bus.setPeerKey("node-b", node_b_key);

    // The claim is `node-b` but the MAC is computed with **node-a's** key — the
    // shape of a member that holds its own credential and tries to appear as
    // somebody else. The receiver keys the check off the claim, so this cannot
    // verify. (This is §7 #1.)
    feedAuthed(&bus, "node-b", node_a_key, node_a_key, &.{json});
    try std.testing.expectEqual(@as(usize, 0), received);

    // Positive control: the same claim signed with the key that claim owns is
    // accepted, so the line above is about *whose* key it is, not about a
    // handshake that could never succeed.
    feedAuthed(&bus, "node-b", node_b_key, node_b_key, &.{json});
    try std.testing.expectEqual(@as(usize, 1), received);
}

test "a replayed handshake is refused on a fresh connection" {
    const allocator = std.testing.allocator;
    const peer_key: [32]u8 = @splat(0xd4);
    const receiver_key: [32]u8 = @splat(0xd5);

    var json_buf: [256]u8 = undefined;
    const json = DistributedEventBus.serializeEvent(.{
        .topic = "replay.handshake",
        .payload = "p",
        .source_node = "node-a",
        .timestamp = 13,
        .seq = 1,
    }, &json_buf);

    var received: usize = 0;
    var bus = try framedBus(allocator, "replay-handshake-node", "replay.handshake", &received);
    defer bus.deinit();
    bus.setOwnKey(receiver_key);
    try bus.setPeerKey("node-a", peer_key);

    // First connection: the exchange succeeds and the response bytes are kept.
    const first = try openSocketPair();
    bus.is_running = true;
    const first_reader = try std.Thread.spawn(.{}, DistributedEventBus.handleConnection, .{ &bus, first.conn });
    const captured = try peerAnswerChallenge(allocator, first.peer, "node-a", peer_key, bus.node_id, receiver_key);
    defer allocator.free(captured);
    first.peer.close(std.testing.io);
    first_reader.join();
    bus.is_running = false;

    // Second connection: the challenge is new, so the recorded response — MAC
    // over the *previous* challenge — cannot verify. (§7 #2: a receiver that did
    // not put its challenge inside the MAC would accept this and be impersonated.)
    const second = try openSocketPair();
    bus.is_running = true;
    const second_reader = try std.Thread.spawn(.{}, DistributedEventBus.handleConnection, .{ &bus, second.conn });
    const fresh_challenge = peerReadMessage(allocator, second.peer) orelse return error.TestUnexpectedResult;
    defer allocator.free(fresh_challenge);
    try peerWriteMessage(second.peer, captured);
    // A connection that was refused must stay refused: even a frame the receiver
    // would otherwise accept on this bound id has to reach nobody.
    peerWriteFrame(allocator, second.peer, peer_key, json) catch |err| {
        std.log.debug("[test] write to a refused connection: {}", .{err});
    };
    second.peer.close(std.testing.io);
    second_reader.join();
    bus.is_running = false;

    try std.testing.expectEqual(@as(usize, 0), received);
}

test "a frame claiming another node on a bound connection is refused, not delivered" {
    const allocator = std.testing.allocator;
    const node_a_key: [32]u8 = @splat(0xe1);
    const node_b_key: [32]u8 = @splat(0xe2);
    const receiver_key: [32]u8 = @splat(0xe3);

    var stolen_buf: [256]u8 = undefined;
    const stolen = DistributedEventBus.serializeEvent(.{
        .topic = "bound.topic",
        .payload = "as-node-b",
        .source_node = "node-b",
        .timestamp = 14,
        .seq = 1,
    }, &stolen_buf);
    var real_buf: [256]u8 = undefined;
    const real = DistributedEventBus.serializeEvent(.{
        .topic = "bound.topic",
        .payload = "as-node-a",
        .source_node = "node-a",
        .timestamp = 15,
        .seq = 2,
    }, &real_buf);

    var received: usize = 0;
    var bus = try framedBus(allocator, "bound-node", "bound.topic", &received);
    defer bus.deinit();
    bus.setOwnKey(receiver_key);
    try bus.setPeerKey("node-a", node_a_key);
    try bus.setPeerKey("node-b", node_b_key);

    // This is §7 #3, the criterion for the whole design: the connection is bound
    // to `node-a` (a real handshake with node-a's key), and then a frame arrives
    // carrying `"source":"node-b"`, signed with node-a's key — i.e. node-a trying
    // to appear as node-b, which is exactly what the old `identityKey` scheme
    // *allowed* for anyone holding the cluster secret.
    //
    // `real` is written **after** `stolen`, and it must not be delivered either:
    // a source mismatch drops the connection, it does not just drop the frame.
    // Without that, an attacker could hide the impersonation attempt at the
    // front of a stream of legitimate-looking events.
    feedAuthed(&bus, "node-a", node_a_key, node_a_key, &.{ stolen, real });

    try std.testing.expectEqual(@as(usize, 0), received);
}

test "an event frame before the handshake is refused" {
    const allocator = std.testing.allocator;
    const peer_key: [32]u8 = @splat(0xf1);
    const receiver_key: [32]u8 = @splat(0xf2);

    var json_buf: [256]u8 = undefined;
    const json = DistributedEventBus.serializeEvent(.{
        .topic = "unbound.topic",
        .payload = "straight-to-the-point",
        .source_node = "node-a",
        .timestamp = 16,
        .seq = 1,
    }, &json_buf);

    var received: usize = 0;
    var bus = try framedBus(allocator, "unbound-node", "unbound.topic", &received);
    defer bus.deinit();
    bus.setOwnKey(receiver_key);
    try bus.setPeerKey("node-a", peer_key);

    // §7 #4: no handshake, just a correctly signed frame on a fresh connection.
    // The first thing an authenticated bus reads must be a handshake response, so
    // this is not an event — it is a malformed answer to the challenge, and the
    // connection goes away. There is no "accept the frame anyway" path.
    const pair = try openSocketPair();
    bus.is_running = true;
    const reader = try std.Thread.spawn(.{}, DistributedEventBus.handleConnection, .{ &bus, pair.conn });

    const challenge = peerReadMessage(allocator, pair.peer);
    try std.testing.expect(challenge != null);
    if (challenge) |c| allocator.free(c);
    peerWriteFrame(allocator, pair.peer, peer_key, json) catch |err| {
        std.log.debug("[test] write to a refused connection: {}", .{err});
    };
    pair.peer.close(std.testing.io);
    reader.join();
    bus.is_running = false;

    try std.testing.expectEqual(@as(usize, 0), received);
}

test "connectToNode refuses a peer with no key before it dials" {
    const allocator = std.testing.allocator;
    var bus = try DistributedEventBus.init(allocator, std.testing.io, "dialer-node");
    defer bus.deinit();
    bus.setOwnKey(@splat(0x77));
    try bus.setPeerKey("node-known", @splat(0x78));

    // §7 #5. The address is deliberately irrelevant: the gate is *before* the
    // dial, so a cluster with credentials never opens a socket it holds no key
    // for (and never falls back to bare frames on the way out).
    const dead = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 1);
    try std.testing.expectError(error.PeerKeyMissing, bus.connectToNode("node-unknown", dead));
    try std.testing.expectError(error.PeerKeyMissing, bus.connectToNode("node-missing-too", dead));

    // The node was not registered either: a refused peer is not a peer.
    try std.testing.expectEqual(@as(usize, 0), bus.getNodeCount());
}

test "the dialer requires the receiver to prove its own identity" {
    const allocator = std.testing.allocator;
    const node_a_key: [32]u8 = @splat(0x91);
    const node_b_key: [32]u8 = @splat(0x92);
    const impostor_key: [32]u8 = @splat(0x93);

    var dialer = try DistributedEventBus.init(allocator, std.testing.io, "node-b");
    defer dialer.deinit();
    dialer.setOwnKey(node_b_key);

    // §7 #6, the positive control: node-b holds node-a's key, node-a proves it
    // holds its own, and the bind completes. Everything below is then about the
    // *proof* and not about a handshake that could never work.
    {
        const pair = try openSocketPair();
        var fixture = ReceiverFixture{
            .allocator = allocator,
            .sock = pair.peer,
            .id = "node-a",
            .reply_key = node_a_key,
            .claim_key = node_b_key,
        };
        const receiver = try std.Thread.spawn(.{}, ReceiverFixture.run, .{&fixture});
        try dialer.setPeerKey("node-a", node_a_key);
        try dialer.bindOutbound(pair.conn, "node-a");
        pair.conn.close(std.testing.io);
        receiver.join();
        try std.testing.expect(fixture.err == null);
    }

    // §7 #7: the same honest receiver, except that it signs its reply with a key
    // that is not the one node-b holds for it. Without the `mac2` check the dialer
    // would accept the connection on the strength of its **own** proof alone —
    // i.e. it would trust "whoever answered", which is the half of the threat the
    // mutual exchange closes.
    {
        const pair = try openSocketPair();
        var fixture = ReceiverFixture{
            .allocator = allocator,
            .sock = pair.peer,
            .id = "node-a",
            .reply_key = impostor_key,
            .claim_key = node_b_key,
        };
        const receiver = try std.Thread.spawn(.{}, ReceiverFixture.run, .{&fixture});
        try std.testing.expectError(error.HandshakeRejected, dialer.bindOutbound(pair.conn, "node-a"));
        pair.conn.close(std.testing.io);
        receiver.join();
        // The fake receiver was not the one that failed: it completed its half.
        try std.testing.expect(fixture.err == null);
    }

    // Both gates are already checked by `connectToNode`; they are checked again
    // inside `bindOutbound` so the dial half cannot be reached without them.
    {
        const pair = try openSocketPair();
        defer pair.peer.close(std.testing.io);
        try std.testing.expectError(error.PeerKeyMissing, dialer.bindOutbound(pair.conn, "node-unknown"));
        pair.conn.close(std.testing.io);
    }
    {
        var keyless = try DistributedEventBus.init(allocator, std.testing.io, "keyless-dialer");
        defer keyless.deinit();
        try keyless.setPeerKey("node-a", node_a_key);
        const pair = try openSocketPair();
        defer pair.peer.close(std.testing.io);
        try std.testing.expectError(error.PeerKeyMissing, keyless.bindOutbound(pair.conn, "node-a"));
        pair.conn.close(std.testing.io);
    }
}

test "two credentialed nodes bind over the network and exchange an event" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!@import("../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    const node_a_key: [32]u8 = @splat(0xaa);
    const node_b_key: [32]u8 = @splat(0xbb);
    const port: u16 = 19018;
    const topic = "e2e.topic";

    // §7 #6, end to end: the accept path (receiver half) and `connectToNode`
    // (dialer half) wired together over a real socket, not just the two halves
    // against a fixture. If the pair disagreed about which key signs in which
    // direction, the frame below would never arrive.
    var received: usize = 0;
    var bus_a = try framedBus(allocator, "node-a", topic, &received);
    defer bus_a.deinit();
    bus_a.setOwnKey(node_a_key);
    try bus_a.setPeerKey("node-b", node_b_key);
    try bus_a.start(port);
    defer bus_a.stop();

    var bus_b = try DistributedEventBus.init(allocator, io, "node-b");
    defer bus_b.deinit();
    bus_b.setOwnKey(node_b_key);
    try bus_b.setPeerKey("node-a", node_a_key);

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    try bus_b.connectToNode("node-a", addr);
    // The handshake is synchronous inside `connectToNode`, so a socket that is
    // still there means both ends completed the bind (`socket = null` is how a
    // refused handshake shows up).
    try std.testing.expectEqual(@as(usize, 1), bus_b.getNodeCount());
    try std.testing.expect(bus_b.nodes.items[0].socket != null);
    // The dialled socket carries the outbound write bound (`applySendTimeout`)
    // next to the inbound one, so a peer that stops reading cannot park this
    // node's writer — and with it the teardown that waits for that writer.
    try std.testing.expect(sndTimeoutMillis(bus_b.nodes.items[0].socket.?) != null);

    try bus_b.publish(topic, "hello");
    // The event is delivered by an accept-side fiber, so give it a moment.
    var waited: usize = 0;
    while (received == 0 and waited < 200) : (waited += 1) {
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch break;
    }
    try std.testing.expectEqual(@as(usize, 1), received);
}

// ── Dispatching N buses must not depend on the io's async pool ──────────────
//
// The red run behind the 2026-09-25 `soak-smoke` hang: `Group.async` has a
// backpressure fallback that *runs the task body on the calling thread* once
// `async_limit` is reached (`std/Io/Threaded.zig:2188-2191` → `groupAsyncEager`,
// `:2222-2226`), and `async_limit` defaults to `cpu_count - 1` (`:1641`). Every
// loop `DistributedEventBus.start()` dispatches is a `while (self.is_running)`
// that never returns, so the fallback *is* a `start()` that never returns: on
// the runner the first node's loops used up the units and the second node's
// `start()` sat inside the accept loop instead of coming back.
//
// The three tests below split that in two. The first pins the fallback itself —
// what `async` does at the limit and what `concurrent` does instead — on an io
// where the limit is 0, so it is visible on any machine. The second is the
// bus-level shape: three buses, sequentially, on an io whose `async_limit` is 1
// (a 2-core runner's default), all of them listening and serving. The third is
// the other half of the contract: when a loop cannot be dispatched at all,
// `start()` reports it instead of hanging or quietly pretending to run.

/// Subscriber sink for the `async_limit` test below. File scope because
/// `subscribe` takes a non-capturing function, so there is nowhere else to put
/// the counter; `hits` is atomic because the callbacks arrive on bus fibers.
const PoolSink = struct {
    const topic = "bus.async-pool";
    var hits = std.atomic.Value(usize).init(0);

    fn onEvent(evt: DistributedEventBus.NetworkEvent) void {
        if (std.mem.eql(u8, evt.topic, topic)) _ = hits.fetchAdd(1, .release);
    }
};

/// A loopback port nothing is listening on: bind, read the number, close.
fn deadLoopbackPort(io: std.Io) !u16 {
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    return listener.socket.address.getPort();
}

test "at async_limit 0 Group.async runs the body on the caller, Group.concurrent does not" {
    const allocator = std.testing.allocator;
    // `.limited(0)`: nothing can be dispatched, so the fallback is unconditional
    // — the mechanism the runner reached by exhausting `cpu_count - 1` units.
    var threaded = std.Io.Threaded.init(allocator, .{ .async_limit = .limited(0) });
    defer threaded.deinit();
    const io = threaded.io();

    var group: std.Io.Group = .init;
    var async_thread = std.atomic.Value(usize).init(0);
    var concurrent_thread = std.atomic.Value(usize).init(0);
    const Caller = struct {
        fn mark(slot: *std.atomic.Value(usize)) void {
            slot.store(std.Thread.getCurrentId(), .release);
        }
    };

    group.async(io, Caller.mark, .{&async_thread});
    // Nothing was dispatched: the body had already run, right here, by the time
    // `async` returned. A never-returning body would never have returned.
    try std.testing.expectEqual(std.Thread.getCurrentId(), async_thread.load(.acquire));

    // `concurrent` consults `concurrent_limit` — `.unlimited` by default
    // (`std/Io/Threaded.zig:40`) — and has no eager path, which is what a loop
    // that never returns has to have.
    try group.concurrent(io, Caller.mark, .{&concurrent_thread});
    try group.await(io);
    try std.testing.expect(concurrent_thread.load(.acquire) != std.Thread.getCurrentId());
}

test "three buses start on an io whose async pool has one unit" {
    const allocator = std.testing.allocator;
    if (!@import("../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    // A 2-core runner's default (`async_limit = cpu_count - 1`,
    // `std/Io/Threaded.zig:1641`) pinned explicitly: the ceiling is a property
    // of the io, so a bigger machine can reproduce the runner's shape — and a
    // 10-core laptop is precisely where this used to pass by accident.
    var threaded = std.Io.Threaded.init(allocator, .{ .async_limit = .limited(1) });
    defer threaded.deinit();
    const io = threaded.io();

    const ids = [_][]const u8{ "pool-bus-a", "pool-bus-b", "pool-bus-c" };
    PoolSink.hits.store(0, .release);

    var buses: [ids.len]DistributedEventBus = undefined;
    var ports: [ids.len]u16 = undefined;
    var opened: usize = 0;
    var started: usize = 0;
    // Teardown covers only the buses that exist: the loop below is where the
    // hang used to happen, so cleaning up cannot assume it ran to the end.
    defer for (buses[0..opened], 0..) |*bus, i| {
        if (i < started) bus.stop();
        bus.deinit();
    };

    for (0..ids.len) |i| {
        buses[i] = try DistributedEventBus.init(allocator, io, ids[i]);
        opened = i + 1;
        // Port 0: the kernel picks one and it is read back below, so there is no
        // window between "find a free port" and "bind it" for something else to
        // take it.
        //
        // One bus at a time, on this one thread. With `Group.async` this call
        // would not return once the pool's single unit was spent — which is the
        // assertion: it is the *return* of `start()` that the runner never saw.
        try buses[i].start(0);
        started = i + 1;
        ports[i] = buses[i].listener.?.socket.address.getPort();
        try std.testing.expect(ports[i] != 0);
    }

    // Started is not enough — the loops have to be running. Bus B dials bus A
    // and publishes; bus A's accept and connection fibers parse the frame and
    // hand it to this subscriber, so a count of one is proof both are alive.
    // Only bus A subscribes: `publish` serves the publisher's own subscribers
    // too (see `publish`), so a subscriber on bus B would count this event
    // twice — once locally, once when the remote copy lands — and which of the
    // two is seen first is a race, not a liveness signal.
    try buses[0].subscribe(PoolSink.topic, PoolSink.onEvent);

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", ports[0]);
    try buses[1].connectToNode(ids[0], addr);
    try buses[1].publish(PoolSink.topic, "hello");
    var waited: usize = 0;
    while (PoolSink.hits.load(.acquire) == 0 and waited < 500) : (waited += 1) {
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch break;
    }
    try std.testing.expectEqual(@as(usize, 1), PoolSink.hits.load(.acquire));
}

test "a bus whose loops cannot be dispatched fails start() instead of hanging" {
    const allocator = std.testing.allocator;
    // Not one concurrent unit available, so every dispatch answers
    // `error.ConcurrencyUnavailable` — the failure the eager fallback used to
    // hide by running the loop on the caller instead.
    var threaded = std.Io.Threaded.init(allocator, .{ .concurrent_limit = .nothing });
    defer threaded.deinit();
    const io = threaded.io();

    var bus = try DistributedEventBus.init(allocator, io, "no-dispatch");
    defer bus.deinit();

    // `deadLoopbackPort` closes its probe listener before `start()` rebinds
    // the number, so under a parallel full-suite run another test binary can
    // take the port in the gap (`error.AddressInUse`). That race is not what
    // this test asserts — the bind never reached the dispatch stage, so the
    // bus state is untouched (listener unassigned, is_running false) and a
    // retry is safe. The ConcurrencyUnavailable assertion itself is
    // deterministic under `.concurrent_limit = .nothing`.
    var attempt: usize = 0;
    var port: u16 = 0;
    while (true) {
        port = try deadLoopbackPort(io);
        var bind_race = false;
        if (bus.start(port)) |_| {
            // start() succeeded with no concurrent units available — the
            // silent eager-fallback regression this test exists to catch.
            try std.testing.expect(false);
        } else |err| switch (err) {
            error.AddressInUse => bind_race = true,
            else => try std.testing.expectEqual(error.ConcurrencyUnavailable, err),
        }
        if (!bind_race) break;
        attempt += 1;
        if (attempt >= 5) return error.AddressInUse;
    }
    // Rolled back rather than half-started, and not a silent downgrade: the bus
    // is down and says so.
    try std.testing.expect(!bus.is_running);
    try std.testing.expect(bus.listener == null);

    // The listener really is closed: the port the failed `start()` had bound
    // (on 0.0.0.0) is bindable again.
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
}

test "a connection that cannot be dispatched is closed, accept loop stays up" {
    const allocator = std.testing.allocator;
    if (!@import("../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    // acceptLoop + heartbeatLoop take both concurrent units; the first inbound
    // `handleConnection` dispatch must then fail. Under `Group.async` that
    // failure would run the handler on the accept thread and freeze accepts.
    var threaded = std.Io.Threaded.init(allocator, .{ .concurrent_limit = .limited(2) });
    defer threaded.deinit();
    const io = threaded.io();

    var bus = try DistributedEventBus.init(allocator, io, "conn-reject");
    defer bus.deinit();

    var port: u16 = 0;
    var attempt: usize = 0;
    while (true) {
        port = try deadLoopbackPort(io);
        if (bus.start(port)) |_| break else |err| switch (err) {
            error.AddressInUse => {
                attempt += 1;
                if (attempt >= 5) return err;
                continue;
            },
            else => return err,
        }
    }
    defer bus.stop();

    // Give the accept fiber a moment to enter `accept`.
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .real) catch {};

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    var rejected = try addr.connect(io, .{ .mode = .stream });
    defer rejected.close(io);

    var pfds = [_]std.posix.pollfd{.{ .fd = rejected.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = try std.posix.poll(&pfds, 2000);
    try std.testing.expect(ready > 0);
    var buf: [64]u8 = undefined;
    const n = std.posix.read(rejected.socket.handle, &buf) catch 0;
    // Closed with no payload: acceptLoop rejected the dispatch instead of
    // handing the socket to handleConnection.
    try std.testing.expectEqual(@as(usize, 0), n);

    // Accept loop survived — still listening.
    try std.testing.expect(bus.is_running);
    try std.testing.expect(bus.listener != null);
}

test "a bare frame on an authenticated port is not delivered" {
    const allocator = std.testing.allocator;
    const peer_key: [32]u8 = @splat(0x81);
    const receiver_key: [32]u8 = @splat(0x82);

    var json_buf: [256]u8 = undefined;
    const json = DistributedEventBus.serializeEvent(.{
        .topic = "downgrade.topic",
        .payload = "bare",
        .source_node = "node-a",
        .timestamp = 17,
        .seq = 1,
    }, &json_buf);

    var received: usize = 0;
    var bus = try framedBus(allocator, "downgrade-node", "downgrade.topic", &received);
    defer bus.deinit();
    bus.setOwnKey(receiver_key);
    try bus.setPeerKey("node-a", peer_key);

    // A peer that reads the challenge and then behaves like an old (or
    // unattended) node: no handshake, a bare frame. That is the downgrade the
    // design forbids — "keys configured but a bare frame arrives → close", with no
    // way back to an unauthenticated delivery on the same port.
    const pair = try openSocketPair();
    bus.is_running = true;
    const reader = try std.Thread.spawn(.{}, DistributedEventBus.handleConnection, .{ &bus, pair.conn });

    const challenge = peerReadMessage(allocator, pair.peer);
    try std.testing.expect(challenge != null);
    if (challenge) |c| allocator.free(c);
    peerWriteFrame(allocator, pair.peer, null, json) catch |err| {
        std.log.debug("[test] write to a refused connection: {}", .{err});
    };
    pair.peer.close(std.testing.io);
    reader.join();
    bus.is_running = false;

    try std.testing.expectEqual(@as(usize, 0), received);
}

test "a replayed frame is dropped even on a fresh connection" {
    const allocator = std.testing.allocator;
    const peer_key: [32]u8 = @splat(0x41);
    const receiver_key: [32]u8 = @splat(0x42);

    var json_buf: [256]u8 = undefined;
    const json = DistributedEventBus.serializeEvent(.{
        .topic = "replay.topic",
        .payload = "once",
        .source_node = "node-r",
        .timestamp = 13,
        .seq = 7,
    }, &json_buf);

    var received: usize = 0;
    var bus = try framedBus(allocator, "replay-node", "replay.topic", &received);
    defer bus.deinit();
    bus.setOwnKey(receiver_key);
    try bus.setPeerKey("node-r", peer_key);

    // Every `feedAuthed` opens a fresh connection *and* a fresh handshake, so
    // this is the reconnect case: the high-water mark is per bound id, not per
    // socket, and a captured frame does not become fresh again by arriving on a
    // new connection that is equally well authenticated.
    feedAuthed(&bus, "node-r", peer_key, peer_key, &.{json});
    try std.testing.expectEqual(@as(usize, 1), received);
    feedAuthed(&bus, "node-r", peer_key, peer_key, &.{json});
    try std.testing.expectEqual(@as(usize, 1), received);
    feedAuthed(&bus, "node-r", peer_key, peer_key, &.{json});
    try std.testing.expectEqual(@as(usize, 1), received);

    // …but a sender moving forward is still delivered: this is a window, not
    // "one frame per claim, ever".
    var newer_buf: [256]u8 = undefined;
    const newer = DistributedEventBus.serializeEvent(.{
        .topic = "replay.topic",
        .payload = "twice",
        .source_node = "node-r",
        .timestamp = 14,
        .seq = 8,
    }, &newer_buf);
    feedAuthed(&bus, "node-r", peer_key, peer_key, &.{newer});
    try std.testing.expectEqual(@as(usize, 2), received);
}

// `acceptSeq` answers two different questions with one `bool`: "is this frame
// ahead of the last accepted one" and "could this node write down its own
// bookkeeping". Only the first is a verdict about the frame. Failing to remember
// a claim used to come back as `false`, which the gate logs as a *replay*: the
// frame is dropped either way (not knowing whether it is fresh means failing
// closed is right), but the reason an operator is shown was the peer's fault
// rather than this node's memory.
//
// Red on the old shape: `expect(accepted)` saw `false` for a claim the table had
// never seen.
test "a claim that cannot be remembered is reported, not read as a replay" {
    const allocator = std.testing.allocator;

    var bus = try DistributedEventBus.init(allocator, std.testing.io, "seq-oom");
    defer bus.deinit();

    // `peer_seqs` is empty, so the first `getOrPut` has to allocate: failing
    // index 0 is exactly "this node cannot remember the claim".
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    bus.allocator = failing.allocator();

    const admission = bus.admitInbound(.{
        .topic = "seq.topic",
        .payload = "p",
        .source_node = "node-a",
        .timestamp = 0,
        .seq = 1,
    }, true);
    const induced = failing.has_induced_failure;
    // Disarm before the assertions and `deinit`, so a later allocation cannot
    // add a second, confusing failure to the report.
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expect(induced);

    // Fail closed — an unverified frame is never delivered — but on the truth:
    // `.unreadable`, not `.drop` (which is the replay verdict).
    try std.testing.expectEqual(DistributedEventBus.Admission.unreadable, admission);
}

test "two writers on one socket produce only whole frames" {
    const allocator = std.testing.allocator;
    const secret: [32]u8 = @splat(0x64);
    const frames_per_writer: usize = 5;

    // A payload far larger than the 4 KiB write buffer, so one frame's write
    // is dozens of syscalls and two writers would interleave *inside* a frame
    // without the per-node lock. That is what the lock removes: with it the
    // reader only ever picks up whole frames whose MAC verifies. (`sendFramed`
    // draws a fresh seq per call now, so the frames differ per send — the
    // reader below re-verifies the MAC of each one.)
    const big_payload = try allocator.alloc(u8, 256 * 1024);
    defer allocator.free(big_payload);
    @memset(big_payload, 'z');

    var bus = try DistributedEventBus.init(allocator, std.testing.io, "writer-node");
    defer bus.deinit();
    // The send path signs with the node's **own** key, so that is the key the
    // reader on the far end has to verify with.
    bus.setOwnKey(secret);

    var fds: [2]std.posix.socket_t = undefined;
    const rc = std.posix.system.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds);
    switch (std.posix.errno(rc)) {
        .SUCCESS => {},
        else => return error.SkipZigTest,
    }
    const peer_side = std.Io.net.Stream{ .socket = .{ .handle = fds[0], .address = undefined } };
    const bus_side = std.Io.net.Stream{ .socket = .{ .handle = fds[1], .address = undefined } };
    const node = try bus.registerNode("node-w", try std.Io.net.IpAddress.parseIp4("127.0.0.1", 19102), bus_side);

    const Writer = struct {
        fn run(b: *DistributedEventBus, n: *DistributedEventBus.Node, bytes: []const u8, frames: usize) void {
            for (0..frames) |_| {
                b.sendFramed(n, "concurrent.topic", bytes, 21) catch |err| {
                    std.log.debug("[test] sendFramed: {}", .{err});
                };
            }
        }
    };
    const w1 = try std.Thread.spawn(.{}, Writer.run, .{ &bus, node, big_payload, frames_per_writer });
    const w2 = try std.Thread.spawn(.{}, Writer.run, .{ &bus, node, big_payload, frames_per_writer });

    // Read like a receiving bus does: the length prefix says how much to expect,
    // and what follows has to be one frame whose MAC verifies against the
    // credential of the node that sent it — its own key.
    const key = secret;
    var good: usize = 0;
    var i: usize = 0;
    while (i < frames_per_writer * 2) : (i += 1) {
        var len_buf: [4]u8 = undefined;
        sockread.readFull(peer_side, &len_buf) catch |err| {
            std.log.debug("[test] reader stopped: {}", .{err});
            break;
        };
        const body_len = std.mem.readInt(u32, &len_buf, .big);
        if (body_len <= auth_mac_bytes or body_len > max_frame_size) break;
        const body = try allocator.alloc(u8, body_len);
        defer allocator.free(body);
        sockread.readFull(peer_side, body) catch |err| {
            std.log.debug("[test] reader stopped mid-frame: {}", .{err});
            break;
        };
        var mac: [auth_mac_bytes]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, body[auth_mac_bytes..], &key);
        if (!std.mem.eql(u8, &mac, body[0..auth_mac_bytes])) break;
        good += 1;
    }

    // Unblock the writers either way: on the corrupt path the readers above have
    // stopped, and a writer blocked on a full send buffer would never return.
    peer_side.close(std.testing.io);
    w1.join();
    w2.join();

    try std.testing.expectEqual(@as(usize, frames_per_writer * 2), good);
}

// ── FIX2: two concurrent publishers, one connection, strict seq order ────────
//
// `Node.write_lock` stops two writers interleaving *inside* a frame, but on its
// own it does not stop them swapping *whole* frames: while the replay `seq` is
// stamped before the lock (in `publish`), a frame that drew the lower seq can
// reach the socket after one that drew a higher seq. The receiver's `acceptSeq`
// reads that inversion as a replay ("not ahead") and drops the older frame —
// the stream survives, one event is silently lost (the soak harness measured
// ~1 loss in 15 with concurrent writers; `src/soak_cluster.zig` `driverMain`
// works around it with one publisher per bus). The fix stamps the seq **inside**
// the write lock, so wire order is seq order per connection. This test is the
// red/green witness: two threads publish on one authenticated connection and
// the receiver must see every frame exactly once, its wire seqs strictly
// increasing (the replay gate's exact requirement). Pre-fix it fails
// probabilistically (swap → drop → short count); post-fix it is deterministic.

test "two publishers on one connection deliver every frame in strict seq order" {
    const allocator = std.testing.allocator;
    const sender_key: [32]u8 = @splat(0x21);
    const receiver_key: [32]u8 = @splat(0x22);
    const topic = "order.topic";
    const per_thread: usize = 1000;
    const total = per_thread * 2;

    // A large payload so the pre-fix stamp→lock window (serialize outside the
    // lock) is wide enough for the race to actually fire within the iteration
    // budget; the numeric head is the per-test delivery counter.
    const payload_len: usize = 32 * 1024;
    const fill = try allocator.alloc(u8, payload_len);
    defer allocator.free(fill);
    @memset(fill, 'q');

    var receiver = try DistributedEventBus.init(allocator, std.testing.io, "rcv");
    defer receiver.deinit();
    receiver.setOwnKey(receiver_key);
    try receiver.setPeerKey("snd", sender_key);
    // Teardown is by closing the connection; no idle bound wanted here.
    receiver.inbound_idle_timeout_ms = 0;

    var sender = try DistributedEventBus.init(allocator, std.testing.io, "snd");
    defer sender.deinit();
    sender.setOwnKey(sender_key);
    try sender.setPeerKey("rcv", receiver_key);

    const pair = try openSocketPair();

    // Receiver side: one `handleConnection` thread is the only writer of
    // `seqs`/`payloads` (dispatch happens on that thread), so the arrays need
    // no lock; `count` is the release/acquire handoff to the polling thread.
    var seqs: [total]u64 = undefined;
    var payloads: [total]u64 = undefined;
    var count = std.atomic.Value(usize).init(0);
    const Rec = struct {
        var seqs_ptr: *[total]u64 = undefined;
        var payloads_ptr: *[total]u64 = undefined;
        var count_ptr: *std.atomic.Value(usize) = undefined;
        fn cb(ev: DistributedEventBus.NetworkEvent) void {
            if (!std.mem.eql(u8, ev.topic, topic)) return;
            const i = count_ptr.load(.monotonic); // single-threaded writer: exact
            seqs_ptr[i] = ev.seq;
            const colon = std.mem.indexOfScalar(u8, ev.payload, ':') orelse {
                payloads_ptr[i] = std.math.maxInt(u64);
                count_ptr.store(i + 1, .release);
                return;
            };
            payloads_ptr[i] = std.fmt.parseInt(u64, ev.payload[0..colon], 10) catch std.math.maxInt(u64);
            count_ptr.store(i + 1, .release);
        }
    };
    Rec.seqs_ptr = &seqs;
    Rec.payloads_ptr = &payloads;
    Rec.count_ptr = &count;
    try receiver.subscribe(topic, Rec.cb);

    receiver.is_running = true;
    const reader = try std.Thread.spawn(.{}, struct {
        fn run(b: *DistributedEventBus, conn: std.Io.net.Stream) void {
            b.handleConnection(conn);
        }
    }.run, .{ &receiver, pair.conn });

    // Settle the identity, then register the connection as the sender's node.
    try sender.bindOutbound(pair.peer, "rcv");
    _ = try sender.registerNode("rcv", try std.Io.net.IpAddress.parseIp4("127.0.0.1", 19103), pair.peer);

    var publish_errors = std.atomic.Value(usize).init(0);
    const Publisher = struct {
        fn run(b: *DistributedEventBus, t: usize, n: usize, padding: []const u8, errs: *std.atomic.Value(usize)) void {
            var buf: [24 + 32 * 1024]u8 = undefined;
            for (0..n) |k| {
                const head = std.fmt.bufPrint(&buf, "{d}:", .{t * n + k}) catch unreachable;
                @memcpy(buf[head.len..][0..padding.len], padding);
                b.publish(topic, buf[0 .. head.len + padding.len]) catch {
                    _ = errs.fetchAdd(1, .monotonic);
                };
            }
        }
    };
    const p1 = try std.Thread.spawn(.{}, Publisher.run, .{ &sender, 0, per_thread, fill, &publish_errors });
    const p2 = try std.Thread.spawn(.{}, Publisher.run, .{ &sender, 1, per_thread, fill, &publish_errors });
    p1.join();
    p2.join();

    // Wait for every frame. Pre-fix, a swapped pair drops a frame at the
    // receiver, so the count stalls well short of `total`; fail fast once the
    // stream has been quiet for a second, but never while frames are still
    // flowing (a slow machine must not flake this).
    var last = count.load(.acquire);
    var quiet_ms: i64 = 0;
    while (count.load(.acquire) < total and quiet_ms < 1000) {
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(10), .awake) catch break;
        const now = count.load(.acquire);
        quiet_ms = if (now == last) quiet_ms + 10 else 0;
        last = now;
    }

    receiver.is_running = false;
    // Close + unregister the connection so the reader's blocking read ends.
    sender.disconnectNode("rcv");
    reader.join();

    try std.testing.expectEqual(@as(usize, 0), publish_errors.load(.acquire));
    const n = count.load(.acquire);
    if (n != total) {
        // Red diagnostic: a swapped pair drops a frame at the receiver (the
        // older seq reads as a replay to `acceptSeq`), so the count stalls
        // short of `total`.
        std.log.err("[test] {d} of {d} frames arrived; the rest were dropped", .{ n, total });
    }
    try std.testing.expectEqual(total, n);
    // Strictly increasing, exactly as the receiver's replay gate enforces.
    // Wire seqs are not necessarily *contiguous* — the same counter is drawn
    // by the local-dispatch stamp in `publish` and by sends to other peers —
    // so the no-loss evidence is the payload set below, not adjacency.
    for (seqs[0 .. n - 1], seqs[1..n]) |a, b| {
        try std.testing.expect(b > a);
    }
    // The delivery counters are exactly 0..total-1, each once: no duplicate,
    // no mis-delivery, nothing lost that the seq check would not catch.
    var seen: [total]bool = @splat(false);
    for (payloads[0..n]) |p| {
        try std.testing.expect(p < total);
        try std.testing.expect(!seen[p]);
        seen[p] = true;
    }
}

// ── FIX2b: the teardown funnel — one owner, one `close`, no close under a writer
//
// `Node.write_lock` serialises whole outbound frames (FIX2), but the two paths
// that *demolish* a connection — `recordSendFailure`'s quarantine and
// `disconnectNode` — closed `node.socket` without it, each through a handle it
// had read earlier. Two failure paths racing on one dead connection therefore
// both closed the same fd, and a teardown could close the fd an in-flight
// `sendFramed` was writing on (the fd-reuse hazard `sendFramed` documents). POSIX
// gives `close` no "only if it is still mine", and `std.Io.Threaded` classifies a
// second close of one fd (`EBADF`) as an OS bug: `recoverableOsBugDetected()`
// is `unreachable` in a Debug build, so the double close is not silent here — it
// aborts the test process from inside std, where nothing can catch it.
//
// The fix is the same shape FIX2 gave the send side: make the lock the single
// owner of the handle. `takeNodeSocket` nulls the field and hands the socket to
// exactly one caller *under the write lock*; only that caller closes it, after
// releasing the lock (so the blocking close is never held inside it). Every
// teardown goes through it, so "the node owns `socket`" and "somebody is about
// to close it" can no longer both be true.
//
// Why there is no "eight threads fail at once" test here, even though that
// scenario is the pre-fix double close (measured: three runs out of three aborted
// with `programmer bug caused syscall error: BADF`, from a `sendFramed` writing on
// the fd a quarantining thread had closed): every route into `recordSendFailure`
// logs at `std.log.err`, and `scripts/test-runner.zig` turns any error-level log
// into a failed artifact of its own — so that test fails the suite whether or not
// the close is fixed. The two below cover the same two claims without logging:
// the teardown must not act while a writer holds the lock (deterministic, and red
// before the fix), and the take is what makes a second close impossible.

/// Is `fd` still in this process's descriptor table? A closed descriptor answers
/// `EBADF` to `fcntl(F_GETFD)`, and that is the only way a test can see "somebody
/// closed it": `Stream.close` returns void and swallows nothing to assert on.
fn fdIsOpen(fd: std.posix.fd_t) bool {
    // The cast is for libc's variadic `fcntl`; the flags are ignored by F_GETFD.
    const rc = std.posix.system.fcntl(fd, std.c.F.GETFD, @as(c_int, 0));
    return std.posix.errno(rc) != .BADF;
}

/// The `SO_SNDTIMEO` bound on `sock`, in milliseconds, or null when the option is
/// unset or unreadable. The only way a test can see that a bound was applied:
/// `setsockopt` returning success says nothing about what the kernel kept.
fn sndTimeoutMillis(sock: std.Io.net.Stream) ?u32 {
    var tv: std.posix.timeval = undefined;
    var len: std.posix.socklen_t = @sizeOf(std.posix.timeval);
    const rc = std.posix.system.getsockopt(
        sock.socket.handle,
        std.posix.SOL.SOCKET,
        std.posix.SO.SNDTIMEO,
        @ptrCast(&tv),
        &len,
    );
    if (std.posix.errno(rc) != .SUCCESS) return null;
    if (tv.sec == 0 and tv.usec == 0) return null;
    return @as(u32, @intCast(tv.sec)) * 1000 + @as(u32, @intCast(@divTrunc(tv.usec, 1000)));
}

test "a teardown never closes a node's socket out from under a writer" {
    const allocator = std.testing.allocator;
    var bus = try DistributedEventBus.init(allocator, std.testing.io, "teardown-node");
    defer bus.deinit();

    const pair = try openSocketPair();
    defer pair.peer.close(std.testing.io);
    const node = try bus.registerNode("gone-peer", try std.Io.net.IpAddress.parseIp4("127.0.0.1", 19104), pair.conn);
    const fd = pair.conn.socket.handle;

    // Holding the lock stands in for a `sendFramed` that has already read
    // `node.socket`: that function keeps the lock across the frame build, the
    // MAC and the blocking write, so this is the region a teardown must not
    // enter. The pointer is taken once and used for the unlock below: the entry
    // is heap-allocated, so a teardown that removes it from `nodes` cannot move —
    // or free — the storage this lock lives in (which is exactly why a teardown
    // can still be said to wait for *this* writer's lock).
    const lock: *std.Io.Mutex = &node.write_lock;
    try lock.lock(std.testing.io);

    var done = std.atomic.Value(bool).init(false);
    const Teardown = struct {
        fn run(b: *DistributedEventBus, flag: *std.atomic.Value(bool)) void {
            b.disconnectNode("gone-peer");
            flag.store(true, .release);
        }
    };
    const teardown = try std.Thread.spawn(.{}, Teardown.run, .{ &bus, &done });

    // Long enough that a teardown which ignores the lock (the pre-fix shape) has
    // returned many times over: it awaits nothing but this lock.
    std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(200), .awake) catch |err| {
        std.log.debug("[test] grace wait ({})", .{err});
    };
    const finished_while_locked = done.load(.acquire);
    const closed_while_locked = !fdIsOpen(fd);

    // Both are true before the fix: `disconnectNode` closes the fd immediately and
    // removes the node, while the "writer" still holds the lock that says the fd
    // is in use. Asserted *before* the unlock, because pre-fix there is nothing
    // left to unlock: the removal poisons this node's storage (`ArrayList.pop`
    // writes `undefined` over the popped element), which is the use-after-free the
    // lock is there to prevent.
    try std.testing.expect(!finished_while_locked);
    try std.testing.expect(!closed_while_locked);

    lock.unlock(std.testing.io);
    teardown.join();
    // And afterwards the teardown did happen — exactly once, with nothing left
    // pointing at the descriptor.
    try std.testing.expect(done.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), bus.nodes.items.len);
    try std.testing.expect(!fdIsOpen(fd));
}

test "the teardown funnel hands each socket to exactly one caller" {
    const allocator = std.testing.allocator;
    var bus = try DistributedEventBus.init(allocator, std.testing.io, "funnel-node");
    defer bus.deinit();

    const pair = try openSocketPair();
    defer pair.peer.close(std.testing.io);
    const node = try bus.registerNode("peer-1", try std.Io.net.IpAddress.parseIp4("127.0.0.1", 19105), pair.conn);
    const fd = pair.conn.socket.handle;

    // One take, one owner: this is the whole fix, and it is what a second
    // `close` of the same fd cannot survive.
    const taken = bus.takeNodeSocket(node);
    try std.testing.expect(taken != null);
    try std.testing.expect(node.socket == null);
    // Nobody else can reach the handle — the state a racing quarantine or
    // disconnect finds, instead of a stale one of its own.
    try std.testing.expect(bus.takeNodeSocket(node) == null);
    // The handle is closed by its owner.
    taken.?.close(std.testing.io);
    try std.testing.expect(!fdIsOpen(fd));

    // Repeating the teardown is a no-op, and it must not go looking for a handle
    // somewhere: a *live* connection that reuses the closed descriptor's number
    // has to come through it untouched. `openSocketPair` takes the lowest free
    // fds and nothing else in this test opens one, so the probe lands on `fd` —
    // asserted, so the check below cannot pass vacuously.
    const probe = try openSocketPair();
    defer probe.peer.close(std.testing.io);
    try std.testing.expectEqual(fd, probe.conn.socket.handle);

    bus.closeNodeSocket(node);
    bus.closeNodeSocket(node);

    try std.testing.expect(fdIsOpen(probe.conn.socket.handle));
    try sockread.writeFull(probe.peer, "x");
    var byte: [1]u8 = undefined;
    try sockread.readFull(probe.conn, &byte);
    try std.testing.expectEqualStrings("x", &byte);
}

// ── FIX3: the registry is a single-owner structure ───────────────────────────
//
// `disconnectNode` freed `node.id` and `swapRemove`d the entry with no lock at
// all, so two threads disconnecting the same node freed one `id` twice and the
// second `swapRemove` removed whatever the first had moved into that slot — on a
// one-node table, an index past the end. The fix is the take: `takeNode` removes
// the entry under `nodes_lock` and hands it to exactly one caller, and only that
// caller (`destroyNode`) closes the socket and frees the id. This test is the
// red/green witness: several threads disconnect one node simultaneously, every
// thread has to return, nothing may be freed twice, and the registry has to be
// empty afterwards. Pre-fix it fails probabilistically (double free, or a
// use-after-free read of the freed id in the scan) — the reproduction rate is
// measured over the whole run rather than a single round.

test "concurrent disconnects of one node free it exactly once" {
    const allocator = std.testing.allocator;
    const racers: usize = 8;
    const rounds: usize = 16;

    for (0..rounds) |_| {
        var bus = try DistributedEventBus.init(allocator, std.testing.io, "race-node");
        defer bus.deinit();

        const pair = try openSocketPair();
        defer pair.peer.close(std.testing.io);
        _ = try bus.registerNode("dup", try std.Io.net.IpAddress.parseIp4("127.0.0.1", 19106), pair.conn);

        // A gate rather than a sleep: every thread has to be past `spawn` and
        // inside `disconnectNode` before any of them finishes, which is the
        // overlap the fix is about.
        var gate = std.atomic.Value(bool).init(false);
        var returned = std.atomic.Value(usize).init(0);
        const Worker = struct {
            fn run(b: *DistributedEventBus, start: *std.atomic.Value(bool), done: *std.atomic.Value(usize)) void {
                while (!start.load(.acquire)) std.atomic.spinLoopHint();
                b.disconnectNode("dup");
                _ = done.fetchAdd(1, .release);
            }
        };

        var threads: [racers]std.Thread = undefined;
        for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Worker.run, .{ &bus, &gate, &returned });
        gate.store(true, .release);
        for (threads) |t| t.join();

        try std.testing.expectEqual(racers, returned.load(.acquire));
        // One thread won the take and removed the entry; the rest found nothing
        // to take and left the registry alone.
        try std.testing.expectEqual(@as(usize, 0), bus.getNodeCount());
        // …and disconnecting a node that is already gone stays a no-op (the
        // pre-fix scan would look at the freed storage here).
        bus.disconnectNode("dup");
        try std.testing.expectEqual(@as(usize, 0), bus.getNodeCount());
    }
}

// ── FIX4: one quarantine per failure streak ──────────────────────────────────
//
// `send_failures` was a plain `u32` written with `+= 1` / `= 0` from every failing
// thread, and every thread that observed the counter at or above
// `max_send_failures` pushed the message to the DLQ (and closed the socket). A
// burst of failures on one node could therefore lose counts to a
// read-modify-write race and enqueue the same message several times. The counter
// is now updated with `@atomicRmw` and the crossing is claimed by the **return
// value** of the add: only the thread whose add takes the counter from `max - 1`
// to `max` goes on to push the DLQ entry and quarantine the node
// (`countSendFailure` → `recordSendFailure`) — which is also why this test can
// call the edge function directly: `recordSendFailure` logs at `err` level, and
// the test runner counts an error-level log as a failed artifact.

test "the quarantine edge is claimed by exactly one failing thread" {
    const allocator = std.testing.allocator;
    var bus = try DistributedEventBus.init(allocator, std.testing.io, "quarantine-node");
    defer bus.deinit();
    bus.max_send_failures = 8;

    const node = try bus.registerNode("flaky", try std.Io.net.IpAddress.parseIp4("127.0.0.1", 19107), null);

    const threads_count: usize = 8;
    const per_thread: usize = 25;
    var crossings = std.atomic.Value(usize).init(0);
    const Failer = struct {
        fn run(b: *DistributedEventBus, n: *DistributedEventBus.Node, count: usize, out: *std.atomic.Value(usize)) void {
            for (0..count) |_| {
                if (b.countSendFailure(n)) _ = out.fetchAdd(1, .monotonic);
            }
        }
    };

    var threads: [threads_count]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Failer.run, .{ &bus, node, per_thread, &crossings });
    for (threads) |t| t.join();

    // No lost update: every failing send is in the count.
    try std.testing.expectEqual(threads_count * per_thread, @atomicLoad(u32, &node.send_failures, .monotonic));
    // No duplicated quarantine: exactly one call was the edge, so exactly one
    // DLQ entry and one `closeNodeSocket` follow from this run.
    try std.testing.expectEqual(@as(usize, 1), crossings.load(.acquire));
}

// ── FIX5: an outbound write is bounded, and a bound is not an abort ──────────
//
// Teardown waits for a node's `write_lock`: `disconnectNode` (`destroyNode` →
// `takeNodeSocket`) and `deinit` both block until an in-flight `sendFramed` on
// that node returns. A peer that accepts a connection and then stops reading
// leaves that writer parked in the kernel's send buffer forever, so one such
// peer can wedge the teardown of the whole bus. `applySendTimeout` bounds the
// write (`SO_SNDTIMEO`), which surfaces as `EAGAIN` — and `EAGAIN` is the reason
// `sendEventFrame` writes through `sockread.writeFull` and not `sock.writer`:
// `std.Io.Threaded`'s posix write path classifies `EAGAIN` as an OS bug and
// **panics** on it (`errnoBug`), where `writeFull` reports `error.WriteTimeout`
// — the ordinary send failure the counter, the DLQ and the quarantine already
// handle. This test is the pair: the bound is really on the socket, and the write
// really gives up on it.

test "an outbound write to a peer that never reads gives up instead of parking" {
    const allocator = std.testing.allocator;
    var bus = try DistributedEventBus.init(allocator, std.testing.io, "stall-node");
    defer bus.deinit();
    // The production bound, shrunk to test size: what is under test is that the
    // write path reports a stalled write at all.
    bus.outbound_send_timeout_ms = 200;

    const pair = try openSocketPair();
    var peer_closed = false;
    defer if (!peer_closed) pair.peer.close(std.testing.io); // nobody ever reads it

    // Exactly what `connectToNode` and `handleConnection` call on a live socket.
    bus.applySendTimeout(pair.conn);
    try std.testing.expect(sndTimeoutMillis(pair.conn) != null);
    const node = try bus.registerNode("slow-peer", try std.Io.net.IpAddress.parseIp4("127.0.0.1", 19109), pair.conn);

    // Far larger than the socket buffer, so a write has to wait for the peer to
    // drain it — which it never does.
    const payload = try allocator.alloc(u8, 256 * 1024);
    defer allocator.free(payload);
    @memset(payload, 's');

    var timed_out = std.atomic.Value(bool).init(false);
    var done = std.atomic.Value(bool).init(false);
    const Writer = struct {
        fn run(
            b: *DistributedEventBus,
            n: *DistributedEventBus.Node,
            bytes: []const u8,
            out: *std.atomic.Value(bool),
            finished: *std.atomic.Value(bool),
        ) void {
            defer finished.store(true, .release);
            for (0..64) |_| {
                b.sendFramed(n, "stall.topic", bytes, 1) catch |err| {
                    if (err == error.WriteTimeout) out.store(true, .release);
                    return;
                };
            }
        }
    };
    const writer = try std.Thread.spawn(.{}, Writer.run, .{ &bus, node, payload, &timed_out, &done });

    // Bounded wait. The bound is 200 ms, so a write path that honours it returns
    // in a few hundred milliseconds; a write path that does not stays blocked
    // until the peer goes away — the state this test exists to exclude.
    var waited_ms: usize = 0;
    while (!done.load(.acquire) and waited_ms < 3000) : (waited_ms += 10) {
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(10), .awake) catch break;
    }
    const stalled = !done.load(.acquire);
    if (stalled) {
        // Let a still-blocked writer fail on its own so the thread can be joined.
        pair.peer.close(std.testing.io);
        peer_closed = true;
    }
    writer.join();

    try std.testing.expect(!stalled);
    try std.testing.expect(timed_out.load(.acquire));
}

// ── Issue #27: `stop()` bounds a writer that is *already parked* ─────────────
//
// `SO_SNDTIMEO` bounds one wait inside `send`, not the write: a peer that drains
// a little (or a platform where the option does not fire) keeps the writer — and
// the node's `write_lock`, which `destroyNode` needs — parked far past the
// configured bound, and `stop()`/`deinit` wait with it. `stop()` now publishes a
// shared deadline that `writeWire` polls against, so teardown no longer depends
// on the peer or on the idle bound (here deliberately 0 = off).

test "stop() ends a writer already parked on a peer that never reads (#27)" {
    const allocator = std.testing.allocator;
    var bus = try DistributedEventBus.init(allocator, std.testing.io, "stop-node");
    defer bus.deinit();
    bus.outbound_send_timeout_ms = 0; // idle bound off: only the teardown deadline can end it
    bus.stop_write_grace_ms = 200;

    const pair = try openSocketPair();
    var peer_closed = false;
    defer if (!peer_closed) pair.peer.close(std.testing.io);
    bus.applySendTimeout(pair.conn); // the short slice writeWire's loop acts on
    const node = try bus.registerNode("stalled-peer", try std.Io.net.IpAddress.parseIp4("127.0.0.1", 19110), pair.conn);

    const payload = try allocator.alloc(u8, 256 * 1024);
    defer allocator.free(payload);
    @memset(payload, 'g');

    var timed_out = std.atomic.Value(bool).init(false);
    var done = std.atomic.Value(bool).init(false);
    const Writer = struct {
        fn run(
            b: *DistributedEventBus,
            n: *DistributedEventBus.Node,
            bytes: []const u8,
            out: *std.atomic.Value(bool),
            finished: *std.atomic.Value(bool),
        ) void {
            defer finished.store(true, .release);
            for (0..64) |_| {
                b.sendFramed(n, "stop.topic", bytes, 1) catch |err| {
                    if (err == error.WriteTimeout) out.store(true, .release);
                    return;
                };
            }
        }
    };
    const writer = try std.Thread.spawn(.{}, Writer.run, .{ &bus, node, payload, &timed_out, &done });

    // Let it park on the full buffer: with the idle bound off it cannot end alone.
    var parked_ms: usize = 0;
    while (parked_ms < 150) : (parked_ms += 10) {
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(10), .awake) catch break;
    }
    try std.testing.expect(!done.load(.acquire));

    const t0 = Time.monotonicNowMilliseconds();
    bus.stop();

    var waited_ms: usize = 0;
    while (!done.load(.acquire) and waited_ms < 3000) : (waited_ms += 10) {
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(10), .awake) catch break;
    }
    const stalled = !done.load(.acquire);
    if (stalled) {
        pair.peer.close(std.testing.io);
        peer_closed = true;
    }
    writer.join();

    try std.testing.expect(!stalled);
    try std.testing.expect(timed_out.load(.acquire));
    try std.testing.expect(Time.monotonicNowMilliseconds() - t0 < 3000);
}

// ── Issue #28: the failure that quarantines must not run under `write_lock` ──
//
// `sendFramedBatch` used to call `recordSendFailure` while holding the node's
// `write_lock`; the failure that crossed `max_send_failures` then quarantined
// through `closeNodeSocket` → `takeNodeSocket`, which locks the same
// (non-reentrant) mutex: the shared drain fiber parked on itself.

test "a batch write that crosses max_send_failures quarantines instead of deadlocking (#28)" {
    const allocator = std.testing.allocator;
    var bus = try DistributedEventBus.init(allocator, std.testing.io, "batch-q-node");
    defer bus.deinit();
    bus.max_send_failures = 1; // the very first failure is the crossing one

    const pair = try openSocketPair();
    bus.applySendTimeout(pair.conn);
    pair.peer.close(std.testing.io); // writes now fail
    const node = try bus.registerNode("gone-peer", try std.Io.net.IpAddress.parseIp4("127.0.0.1", 19111), pair.conn);

    const topic = try allocator.dupe(u8, "batch.topic");
    defer allocator.free(topic);
    const payload = try allocator.dupe(u8, "x");
    defer allocator.free(payload);
    const frames = [_]OutboundFrame{
        .{ .topic = topic, .payload = payload, .timestamp = 1, .enqueued_ms = 0 },
        .{ .topic = topic, .payload = payload, .timestamp = 2, .enqueued_ms = 0 },
    };

    var done = std.atomic.Value(bool).init(false);
    var failed = std.atomic.Value(bool).init(false);
    const Runner = struct {
        fn run(b: *DistributedEventBus, n: *DistributedEventBus.Node, fr: []const OutboundFrame, fin: *std.atomic.Value(bool), out: *std.atomic.Value(bool)) void {
            defer fin.store(true, .release);
            _ = b.sendFramedBatch(n, fr) catch {
                out.store(true, .release);
            };
        }
    };
    const t = try std.Thread.spawn(.{}, Runner.run, .{ &bus, node, &frames, &done, &failed });

    var waited_ms: usize = 0;
    while (!done.load(.acquire) and waited_ms < 3000) : (waited_ms += 10) {
        std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(10), .awake) catch break;
    }
    // A self-deadlocked writer cannot be unblocked from here, and `bus.deinit`
    // would wait for the same lock: fail loudly instead of hanging the suite.
    if (!done.load(.acquire)) @panic("sendFramedBatch self-deadlocked on write_lock while quarantining (#28)");
    t.join();

    try std.testing.expect(failed.load(.acquire));
    try std.testing.expect(node.socket == null); // quarantined: socket taken and closed
}

test "a peer that connects and then says nothing costs the idle bound, not the fiber" {
    const allocator = std.testing.allocator;
    var bus = try DistributedEventBus.init(allocator, std.testing.io, "idle-node");
    defer bus.deinit();
    // The production bound, shrunk to test size: what is under test is that a
    // bound is applied to the inbound read at all.
    bus.inbound_idle_timeout_ms = 200;

    var fds: [2]std.posix.socket_t = undefined;
    const rc = std.posix.system.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds);
    switch (std.posix.errno(rc)) {
        .SUCCESS => {},
        else => return error.SkipZigTest,
    }
    const reader_side = std.Io.net.Stream{ .socket = .{ .handle = fds[0], .address = undefined } };
    const silent_peer = std.Io.net.Stream{ .socket = .{ .handle = fds[1], .address = undefined } };

    var returned = std.atomic.Value(bool).init(false);
    const Reader = struct {
        fn run(b: *DistributedEventBus, conn: std.Io.net.Stream, done: *std.atomic.Value(bool)) void {
            b.is_running = true;
            b.handleConnection(conn);
            done.store(true, .release);
        }
    };
    bus.is_running = true;
    const reader = try std.Thread.spawn(.{}, Reader.run, .{ &bus, reader_side, &returned });
    defer {
        // The peer only lets go here, so a reader without a timeout would block
        // until this line — which is the whole point of the assertion below.
        silent_peer.close(std.testing.io);
        reader.join();
    }

    // Five times the bound, and far less than the peer's own patience.
    std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(1000), .awake) catch |err| {
        std.log.debug("[test] idle wait ({})", .{err});
    };
    try std.testing.expect(returned.load(.acquire));
}

// ── Fuzz: the wire decode surfaces only error or succeed ────────────────────
//
// Every byte a peer can put on this port ends up in one of three parses:
// `openEventFrame` (MAC verify + strip), the two handshake shapes, or
// `parseEvent` (the JSON body). All four are pure functions of the input, so
// they fuzz directly — and the contract under arbitrary bytes is the same as
// everywhere else on this port: null or a value, never a crash.

fn fuzzWireInput(_: void, smith: *std.testing.Smith) !void {
    var bytes: [4096]u8 = undefined;
    smith.bytes(&bytes);

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A fixed key: the interesting variety is in the bytes, not the key, and a
    // constant key still walks both the too-short and the MAC-mismatch paths.
    const key: [32]u8 = @splat(0xa5);

    // The event frame body ([mac: 32][json]) on the authenticated and the
    // bare paths.
    _ = DistributedEventBus.openEventFrame(key, &bytes);
    _ = DistributedEventBus.openEventFrame(null, &bytes);

    // The handshake halves, MAC verify included: a crash in the verify is as
    // much a finding as one in the split.
    if (DistributedEventBus.parseHandshakeResponse(&bytes)) |parts| {
        var expected: [auth_mac_bytes]u8 = undefined;
        var h = std.crypto.auth.hmac.sha2.HmacSha256.init(&key);
        h.update(parts.claim);
        h.update(&parts.dc);
        h.final(&expected);
        _ = ClusterAuth.timingSafeEql(&expected, &parts.mac);
    }
    if (DistributedEventBus.parseHandshakeReply(&bytes)) |proof| {
        var expected: [auth_mac_bytes]u8 = undefined;
        var h = std.crypto.auth.hmac.sha2.HmacSha256.init(&key);
        h.update(proof.id);
        h.final(&expected);
        _ = ClusterAuth.timingSafeEql(&expected, &proof.mac);
    }

    // The JSON body itself.
    // An allocation failure here is the harness's, not a finding about the
    // bytes, so it is reported rather than folded into the body's answer.
    _ = try DistributedEventBus.parseEvent(a, &bytes);
}

test "fuzz: frame open, handshake shapes and event json only error or succeed" {
    const allocator = std.testing.allocator;
    const peer_key: [32]u8 = @splat(0x5a);

    var json_buf: [128]u8 = undefined;
    const json = DistributedEventBus.serializeEvent(.{
        .topic = "fuzz.topic",
        .payload = "payload",
        .source_node = "fuzz-node",
        .timestamp = 1,
        .seq = 1,
    }, &json_buf);

    // Seed bodies (the 4-byte length prefix framing is `readHandshake`'s, not
    // the parse under test): one correctly-signed event frame, one bare json,
    // and both handshake shapes with real MACs so the corpus starts on the
    // success path, not only on rejections.
    const signed = try testFrame(allocator, peer_key, json);
    defer allocator.free(signed);
    const bare = try testFrame(allocator, null, json);
    defer allocator.free(bare);

    const dc: [handshake_nonce_bytes]u8 = @splat(0x11);
    const challenge: [handshake_nonce_bytes]u8 = @splat(0x22);
    var response_buf: [handshake_nonce_bytes + 9 + auth_mac_bytes]u8 = undefined;
    response_buf[0..handshake_nonce_bytes].* = dc;
    @memcpy(response_buf[handshake_nonce_bytes..][0..9], "fuzz-node");
    var response_hmac = std.crypto.auth.hmac.sha2.HmacSha256.init(&peer_key);
    response_hmac.update("fuzz-node");
    response_hmac.update(&challenge);
    response_hmac.update(&dc);
    response_hmac.final(response_buf[handshake_nonce_bytes + 9 ..][0..auth_mac_bytes]);

    var reply_buf: [9 + auth_mac_bytes]u8 = undefined;
    @memcpy(reply_buf[0..9], "fuzz-recv");
    var reply_hmac = std.crypto.auth.hmac.sha2.HmacSha256.init(&peer_key);
    reply_hmac.update("fuzz-recv");
    reply_hmac.update(&dc);
    reply_hmac.final(reply_buf[9..][0..auth_mac_bytes]);

    const corpus = [_][]const u8{
        signed[4..],
        bare[4..],
        response_buf[0..],
        reply_buf[0..],
        json,
        "",
        "\x00",
        "\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff",
    };
    try std.testing.fuzz({}, fuzzWireInput, .{ .corpus = &corpus });
}

// ── FIX6: one id, one entry, however many callers ───────────────────────────
//
// `connectToNode`'s duplicate check and its registration used to sit on either
// side of a blocking dial with **no state in between**, so the check could only
// see "already registered", never "somebody is registering right now": two
// callers for one id both found an empty registry, both dialled and both
// registered. The damage is not the extra entry by itself — it is that the
// second entry has its own `write_lock`, while every other invariant in this
// file assumes one id means one lock (`sendFramed`'s wire order, `takeNode`'s
// "the entry for this id", `disconnectNode`'s at-most-one owner). The orphan
// also keeps a connection nothing routes to and nothing ever disconnects.
//
// The fix reserves the entry **before** the dial (`reserveNode`) and settles it
// **after**, by token (`settleConnect`), so the lock is never held across a
// blocking dial and the window has state in it. This test is the red/green
// witness, and it is deterministic rather than probabilistic (which the
// disconnect race next to it cannot be): the listener *answers* the handshake —
// so the orphan this is about is an established connection, not a failed dial —
// but holds its first answer back, and a dialer parked in that handshake has
// already scanned the registry without registering. That is the exact window,
// widened from microseconds to a fixed delay every racer fits into.
//
// The listener's side is played from the test thread, one `accept` per test, on
// purpose: it means no thread is ever blocked in `accept` when the listener is
// closed, which is the one shape this fixture must avoid — `close` under a
// blocked `accept` is how `std.Io` answers `EBADF`, and `EBADF` there is
// `errnoBug` (a panic), not an error a test could assert on.

test "concurrent connects of one id leave one entry and one connection" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!@import("../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    // Port 0: the kernel picks, and `Socket.address` carries what it picked, so
    // two runs of this test (or a busy machine) cannot collide on a port.
    const bind_addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try bind_addr.listen(io, .{});
    const addr = server.socket.address;

    const own_key: [32]u8 = @splat(0x41);
    const peer_key: [32]u8 = @splat(0x42);

    var bus = try DistributedEventBus.init(allocator, io, "connect-race");
    defer bus.deinit();
    // Credentials, because the window this test is about is the handshake's: on
    // the bare path `connectToNode` registers the moment `connect` returns, so
    // there is nothing to hold back.
    bus.setOwnKey(own_key);
    try bus.setPeerKey("peer-1", peer_key);
    // Shrunk from the 30 s default so that a dialer whose handshake is never
    // answered — what every racer past a *broken* duplicate check becomes, since
    // there is one peer here and one answer — gives up inside this test rather
    // than at the production bound. Comfortably above the 150 ms below.
    bus.inbound_idle_timeout_ms = 600;

    const racers: usize = 4;
    var gate = std.atomic.Value(bool).init(false);
    var returned = std.atomic.Value(usize).init(0);
    var failures = std.atomic.Value(usize).init(0);
    const Caller = struct {
        fn run(
            b: *DistributedEventBus,
            a: std.Io.net.IpAddress,
            start: *std.atomic.Value(bool),
            done: *std.atomic.Value(usize),
            failed: *std.atomic.Value(usize),
        ) void {
            // A gate rather than a sleep: every caller has to be inside
            // `connectToNode` before any of them can be past its dial.
            while (!start.load(.acquire)) std.atomic.spinLoopHint();
            b.connectToNode("peer-1", a) catch |err| {
                std.log.debug("[test] connectToNode: {}", .{err});
                _ = failed.fetchAdd(1, .monotonic);
            };
            _ = done.fetchAdd(1, .release);
        }
    };

    var threads: [racers]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Caller.run, .{ &bus, addr, &gate, &returned, &failures });
    gate.store(true, .release);

    // The other end of the race, played from this thread: take the dial, hold
    // its answer back for a fixed stretch — a dialer parked here has already
    // scanned the registry and not yet registered, which is the window — then
    // let it bind.
    const conn = try server.accept(io);
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(150), .awake) catch |err| {
        std.log.debug("[test] first-answer delay ({})", .{err});
    };
    try peerServeAsReceiver(allocator, conn, "peer-1", peer_key, own_key);
    conn.close(io);

    for (threads) |t| t.join();
    // Nothing is inside `accept` any more (this thread is the only caller and it
    // is done), so closing the listener here cannot land under a blocked accept.
    sockread.closeListener(io, &server);

    try std.testing.expectEqual(@as(usize, 0), failures.load(.acquire));
    try std.testing.expectEqual(racers, returned.load(.acquire));

    // One id ⇒ one entry. Pre-fix this is `racers`: every caller that got past
    // the duplicate check dialled and registered.
    try std.testing.expectEqual(@as(usize, 1), bus.getNodeCount());
    const nodes = bus.getConnectedNodes();
    try std.testing.expectEqualStrings("peer-1", nodes[0].id);
    // …carrying the connection it dialled: the survivor is an established
    // connection, not a socket-less leftover.
    try std.testing.expect(nodes[0].socket != null);

    // So the descriptor belongs to that one entry and dies with it — where the
    // pre-fix shape leaves one live socket per duplicate entry, reachable from
    // nothing the topology knows about.
    const fd = nodes[0].socket.?.socket.handle;
    try std.testing.expect(fdIsOpen(fd));
    bus.disconnectNode("peer-1");
    try std.testing.expectEqual(@as(usize, 0), bus.getNodeCount());
    try std.testing.expect(!fdIsOpen(fd));
}

// The same window from the other side: a caller whose dial is in flight when
// somebody disconnects the id. The reservation is what makes this decidable —
// the finishing caller looks its own entry up by `(id, token)`, finds nothing,
// and closes the connection it dialled instead of re-registering a node the
// caller just removed (or installing its socket on an entry a later connect
// created for the same id).
test "a disconnect during a dial wins, and the dialled connection is closed" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!@import("../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    const bind_addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try bind_addr.listen(io, .{});
    const addr = server.socket.address;

    const own_key: [32]u8 = @splat(0x51);
    const peer_key: [32]u8 = @splat(0x52);

    var bus = try DistributedEventBus.init(allocator, io, "disconnect-race");
    defer bus.deinit();
    bus.setOwnKey(own_key);
    try bus.setPeerKey("peer-1", peer_key);

    const Dialer = struct {
        fn run(b: *DistributedEventBus, a: std.Io.net.IpAddress, done: *std.atomic.Value(bool)) void {
            b.connectToNode("peer-1", a) catch |err| {
                std.log.debug("[test] connectToNode: {}", .{err});
            };
            done.store(true, .release);
        }
    };
    var dialed = std.atomic.Value(bool).init(false);
    const dialer = try std.Thread.spawn(.{}, Dialer.run, .{ &bus, addr, &dialed });

    // The connection arriving is what says the dial is in flight, and it says
    // more than that: a dialer that has been accepted is parked answering the
    // challenge, i.e. past the reservation and short of the registration. The
    // entry is already in the registry here — the state the pre-fix code had no
    // way to express, and the reason its duplicate check could see nothing.
    const conn = try server.accept(io);
    try std.testing.expectEqual(@as(usize, 1), bus.getNodeCount());
    const reserved = bus.getConnectedNodes()[0];
    try std.testing.expectEqualStrings("peer-1", reserved.id);
    // Not a connection yet: the socket is installed by `settleConnect`, after
    // the handshake — which is exactly what the reservation reserves.
    try std.testing.expect(reserved.socket == null);

    // Somebody else decides this node should not be tracked (a membership loop
    // tearing down, `deinit`): the removal is newer than the dial.
    bus.disconnectNode("peer-1");
    try std.testing.expectEqual(@as(usize, 0), bus.getNodeCount());

    // Only now does the dial get its answer, and it settles against a registry
    // that no longer holds its reservation.
    try peerServeAsReceiver(allocator, conn, "peer-1", peer_key, own_key);
    conn.close(io);

    dialer.join();
    sockread.closeListener(io, &server);

    try std.testing.expect(dialed.load(.acquire));
    // The removal stands: no entry was resurrected behind it, which is the
    // decision `settleConnect` makes (and the reason it closes the connection it
    // dialled rather than leaving it owned by nobody).
    try std.testing.expectEqual(@as(usize, 0), bus.getNodeCount());
}

// ── FIX7: `deinit`'s registry teardown is a critical section ────────────────
//
// `deinit` used to walk `nodes` and free the entries with no lock, which made it
// the one mutation of the registry that assumed the caller had kept every other
// thread out — an assumption `stop()` (which drains the fibers) does not make
// true for an application thread that is still inside `disconnectNode` (a
// membership loop shutting down, say). Both of them then freed the same entry:
// two `free`s of one `id`, two `destroy`s of one `Node`, and a walk stepping
// over a list the other side had already compacted with `swapRemove`.
//
// The teardown now takes `nodes_lock` to *take the whole registry out*
// (`tearDownRegistry`), so the entry goes to whoever gets there first and the
// other side finds nothing. This test holds that lock exactly as a registry
// mutation does and asserts the teardown waits for it — the deterministic shape
// the socket-vs-writer test above uses for `write_lock`.

test "deinit's registry teardown waits for the registry lock" {
    const allocator = std.testing.allocator;
    var bus = try DistributedEventBus.init(allocator, std.testing.io, "deinit-race");
    _ = try bus.registerNode("peer-1", try std.Io.net.IpAddress.parseIp4("127.0.0.1", 19111), null);

    // Standing in for a `disconnectNode` (or a walk) inside its critical
    // section: the teardown must not free an entry another thread can still be
    // holding.
    try bus.nodes_lock.lock(std.testing.io);

    var done = std.atomic.Value(bool).init(false);
    const Teardown = struct {
        fn run(b: *DistributedEventBus, flag: *std.atomic.Value(bool)) void {
            b.deinit();
            flag.store(true, .release);
        }
    };
    const teardown = try std.Thread.spawn(.{}, Teardown.run, .{ &bus, &done });

    // Far longer than this teardown takes when it does not wait: everything
    // else it does is a handful of frees.
    std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(200), .awake) catch |err| {
        std.log.debug("[test] grace wait ({})", .{err});
    };
    if (done.load(.acquire)) {
        // Pre-fix: the teardown walked the registry — freeing the entry — while
        // the critical section was held. `deinit` has poisoned the bus by then,
        // so nothing below touches it: the thread is joined and that is all.
        teardown.join();
        return error.RegistryTornDownUnderItsLock;
    }

    // The lock goes back, and *then* the teardown runs to completion.
    bus.nodes_lock.unlock(std.testing.io);
    teardown.join();
    try std.testing.expect(done.load(.acquire));
}

// ── FIX8: observing a live registry means copying it ────────────────────────
//
// `getConnectedNodes()` hands out `nodes.items` — the registry's own array of
// owned `*Node`s — with no lock. That is fine for the code inside this file
// (which holds `nodes_lock` across every walk) and a use-after-free for anyone
// else: `connectToNode` appends (which reallocates the array the caller is
// holding) and `disconnectNode`/`deinit` take an entry out and free it
// (`destroyNode`: socket, id and `Node`), from the gossip path's own thread.
// The soak harness found this the hard way and could only defend against it in
// its own code (one walk per reading, never let a reference out of it);
// `snapshotNodes` is the API that lets a caller do the thing it actually wants.
//
// The test below is the red side of that: one thread rebuilds the registry
// (append, realloc, take, free) while the other walks it — through the snapshot,
// which is a copy and therefore cannot be invalidated.

/// The peer end of the FIX8 fixture: accept and close, until told to stop.
///
/// It exists so the mutator's dials land on a live socket (a `connect` into a
/// listener whose queue is full parks for the kernel's retransmit budget, which
/// turns a busy test into a hung one) without the mutator having to `accept` on
/// the same thread as its dials — the dials and the accepts would then be
/// strictly alternating, which is one more invariant for the test to get right.
///
/// Stopping it is deliberately not "close the listener": a close under a blocked
/// `accept` is `EBADF`, and `std.Io` answers `EBADF` in `accept` with
/// `errnoBug`, a panic no test can catch. The test sets `stop` and then connects
/// once to wake the blocked call, and only closes the listener after this thread
/// has been joined.
const PeerDrain = struct {
    server: *std.Io.net.Server,
    io: std.Io,
    stop: *std.atomic.Value(bool),
    accepted: *std.atomic.Value(usize),

    fn run(self: *PeerDrain) void {
        while (true) {
            const conn = self.server.accept(self.io) catch |err| {
                std.log.debug("[test] peer drain: {}", .{err});
                return;
            };
            conn.close(self.io);
            // Checked *after* the accept: the whole point of the wake-up
            // connection is that it unblocks this call without the listener
            // having been touched.
            if (self.stop.load(.acquire)) return;
            _ = self.accepted.fetchAdd(1, .release);
        }
    }
};

/// Index of `id` in `ids`, or null. The ids a run may see are a fixed table, so
/// "the snapshot holds an id that was never connected" is a property a test can
/// assert — it is what a stale `*Node` (or a freed `id` slice) would violate.
fn idIndex(ids: []const []const u8, id: []const u8) ?usize {
    for (ids, 0..) |candidate, i| {
        if (std.mem.eql(u8, candidate, id)) return i;
    }
    return null;
}

test "a registry snapshot is safe while the registry is being rebuilt" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!@import("../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    // The dials below are deliberately left unauthenticated — what this test
    // needs from `connectToNode` is the registry mutation it performs (reserve,
    // append, install, take, free), and the bare path is the one that does that
    // without a peer having to play the handshake protocol: `PeerDrain` accepts
    // and closes, and the dialled socket is kept (no credential anywhere, so
    // there is nothing to settle — see `connectToNode`). The entries here are
    // therefore connected for real, and there is no warning to mute.
    const bind_addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try bind_addr.listen(io, .{});
    const addr = server.socket.address;

    var bus = try DistributedEventBus.init(allocator, io, "snapshot-race");
    defer bus.deinit();

    const ids: [8][]const u8 = .{ "peer-0", "peer-1", "peer-2", "peer-3", "peer-4", "peer-5", "peer-6", "peer-7" };
    const cycles: usize = 40;

    var stop = std.atomic.Value(bool).init(false);
    var accepted = std.atomic.Value(usize).init(0);
    var drain = PeerDrain{ .server = &server, .io = io, .stop = &stop, .accepted = &accepted };
    const drain_thread = try std.Thread.spawn(.{}, PeerDrain.run, .{&drain});

    var gate = std.atomic.Value(bool).init(false);
    var cycles_done = std.atomic.Value(usize).init(0);
    var mutate_failures = std.atomic.Value(usize).init(0);
    const Mutator = struct {
        fn run(
            b: *DistributedEventBus,
            a: std.Io.net.IpAddress,
            peer_ids: []const []const u8,
            rounds: usize,
            start: *std.atomic.Value(bool),
            done: *std.atomic.Value(usize),
            failed: *std.atomic.Value(usize),
        ) void {
            while (!start.load(.acquire)) std.atomic.spinLoopHint();
            for (0..rounds) |_| {
                // Grow to full size (each append can reallocate the array every
                // walker in the process is holding) …
                for (peer_ids) |id| {
                    b.connectToNode(id, a) catch {
                        _ = failed.fetchAdd(1, .monotonic);
                    };
                }
                // … and empty it again (each take frees an entry, its id and its
                // `Node`).
                for (peer_ids) |id| b.disconnectNode(id);
                _ = done.fetchAdd(1, .release);
            }
        }
    };
    const mutator = try std.Thread.spawn(
        .{},
        Mutator.run,
        .{ &bus, addr, &ids, cycles, &gate, &cycles_done, &mutate_failures },
    );
    gate.store(true, .release);

    // The walker: this thread's whole job is to read the peers while the other
    // one rebuilds them. Every snapshot is a private copy, so it stays valid for
    // as long as it is held — which is the property the old array hands out
    // without.
    var snapshots: usize = 0;
    var peers_seen: usize = 0;
    while (cycles_done.load(.acquire) < cycles) : (snapshots += 1) {
        var snap = try bus.snapshotNodes(allocator);
        defer snap.deinit();

        var seen: [ids.len]bool = @splat(false);
        for (snap.peers) |peer| {
            peers_seen += 1;
            const idx = idIndex(&ids, peer.id) orelse return error.SnapshotHoldsAnIdThatWasNeverConnected;
            // Two entries for one id is what the registry guarantees against
            // (the reservation), and it is worth re-asserting from outside: a
            // snapshot that mixed a freed entry into its copy would show up here
            // as a duplicate or as an unknown id.
            try std.testing.expect(!seen[idx]);
            seen[idx] = true;
        }
    }
    mutator.join();

    // Anchors, so the run cannot pass vacuously: the walker really did overlap
    // the rebuild, and a snapshot taken after the last disconnect is empty —
    // i.e. the copy is that moment's registry, not a stale one.
    try std.testing.expect(snapshots > 0);
    try std.testing.expect(peers_seen > 0);
    {
        var empty = try bus.snapshotNodes(allocator);
        defer empty.deinit();
        try std.testing.expectEqual(@as(usize, 0), empty.peers.len);
    }
    try std.testing.expect(accepted.load(.acquire) > 0);

    stop.store(true, .release);
    if (netdial.connectBlocking(io, addr)) |wake| {
        wake.close(io);
    } else |err| {
        std.log.debug("[test] peer drain wake-up failed: {}", .{err});
    }
    drain_thread.join();
    sockread.closeListener(io, &server);

    try std.testing.expectEqual(@as(usize, 0), mutate_failures.load(.acquire));
    try std.testing.expectEqual(cycles, cycles_done.load(.acquire));
}

test "a snapshot that runs out of memory leaves nothing behind" {
    const allocator = std.testing.allocator;
    var bus = try DistributedEventBus.init(allocator, std.testing.io, "snapshot-oom");
    defer bus.deinit();

    // Three entries, so a failure has a partially copied array to clean up.
    const oom_ids: [3][]const u8 = .{ "oom-0", "oom-1", "oom-2" };
    for (oom_ids, 0..) |id, i| {
        _ = try bus.registerNode(id, try std.Io.net.IpAddress.parseIp4("127.0.0.1", @intCast(19200 + i)), null);
    }

    // `fail_index = 2`: the array allocation succeeds, the first id copy
    // succeeds, the second fails — inside the copy loop, which is where a
    // half-filled snapshot would leak. The leak is reported by the harness
    // (`std.testing.allocator`) rather than asserted here: a snapshot that
    // leaked the ids it had already copied has no return value to inspect.
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 2 });
    try std.testing.expectError(error.OutOfMemory, bus.snapshotNodes(failing.allocator()));

    // The failed call released the registry lock and left the registry alone, so
    // the next snapshot still sees all three — and the fields it copies are the
    // entry's, not leftovers from the failed attempt.
    var snap = try bus.snapshotNodes(allocator);
    defer snap.deinit();
    try std.testing.expectEqual(@as(usize, 3), snap.peers.len);
    for (snap.peers) |peer| {
        try std.testing.expect(idIndex(&oom_ids, peer.id) != null);
        try std.testing.expect(!peer.connected);
        try std.testing.expectEqual(@as(u32, 0), peer.send_failures);
    }
}

// ── FIX9: the bare path connects out, like it receives ──────────────────────
//
// The identity work (48ac894) added the outbound handshake to `connectToNode`
// without the `authEnabled()` guard its receiving half has: on a bus with **no**
// credential at all, every successful dial was closed again inside
// `bindOutbound`, whose first line refuses when there is no `own_key` — which,
// on that configuration, is always. The node stayed registered with
// `socket == null`, nothing was ever delivered, and every connect logged a
// "refused the handshake: PeerKeyMissing" warning. The one configuration the
// docs describe as the bare-frame path (`docs/reference/DISTRIBUTED.md`: "完全没配凭证才是
// 既有的裸帧路径"; `start()`'s warning is supposed to be the only thing
// complaining) could therefore never form an outbound link at all — nor could
// the event-bus mesh of the unauthenticated multi-node cluster `ClusterBootstrap`
// explicitly allows (`.allow_unauthenticated_cluster = true`); its Raft side has
// its own bare-frame path and is unaffected.
//
// The reason it is an oversight rather than a policy:
//   * `connectToNode` itself refuses a missing peer key **only when
//     `authEnabled()`** (`docs/reference/DISTRIBUTED.md
//     conditioned the same way: "配了 `own_key`"，"完全没配任何 key" → 裸帧路径) —
//     so the two halves of one function disagreed about the credential-less case;
//   * `sendEventFrame` writes bare frames exactly when `authEnabled()` is false,
//     and `nodes` is only ever populated by `connectToNode`: with the dial always
//     discarded, that branch was unreachable and the bare wire format had no
//     outbound direction at all;
//   * `handleConnection` accepts and dispatches bare frames — a bus that speaks
//     bare inbound but refuses to speak it outbound cannot form a cluster in
//     either direction, which is the opposite of what the ADR says the bare path
//     is for.
//
// The fix is the receiving side's guard, verbatim. It cannot loosen anything
// credentialed: `authEnabled()` is true as soon as *any* of `cluster_secret` /
// `own_key` / `peer_keys` is set, and every such bus still runs the full
// handshake and still drops the connection on `PeerKeyMissing` /
// `HandshakeRejected` (the tests below this one, and every handshake test in
// this file, run on that path).

test "a bus with no credentials connects outbound and exchanges events" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!@import("../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    const port: u16 = 19031;
    const topic = "bare.e2e.topic";

    // Neither bus is given a key: no `setOwnKey`, no `setPeerKey`, no
    // `setClusterSecret`. This is the standalone/dev configuration `start()`
    // warns about — the warning is the intended output, and the link is meant to
    // work anyway.
    var received: usize = 0;
    var bus_a = try framedBus(allocator, "bare-a", topic, &received);
    defer bus_a.deinit();
    try bus_a.start(port);
    defer bus_a.stop();
    try std.testing.expect(!bus_a.authEnabled());

    var bus_b = try DistributedEventBus.init(allocator, io, "bare-b");
    defer bus_b.deinit();

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    try bus_b.connectToNode("bare-a", addr);

    // The dial survived. Pre-fix this is where it failed: `bindOutbound` had
    // closed the connection for want of an `own_key`, `socket` was null, and the
    // only trace was the warn (the caller still saw success — `socket == null` is
    // how this bus says "tracked for routing, not reachable").
    try std.testing.expectEqual(@as(usize, 1), bus_b.getNodeCount());
    try std.testing.expect(bus_b.nodes.items[0].socket != null);

    // …and it carries traffic, in the bare format the receiver accepts because
    // its own `authEnabled()` is false too: `[4-byte len][json]`, no MAC, no
    // handshake on either end.
    try bus_b.publish(topic, "bare hello");
    var waited: usize = 0;
    while (received == 0 and waited < 200) : (waited += 1) {
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch break;
    }
    try std.testing.expectEqual(@as(usize, 1), received);
}

// The other half of the same boundary, and the reason the guard is on
// `authEnabled()` and not on "does this peer have a key": a bus with **any**
// credential still refuses to talk to a peer it has no key for, before it dials,
// and still refuses to complete a handshake it cannot prove. These two live next
// to the fix so that "the bare path was opened" and "the credentialed path was
// not" are readable in one place.

test "a bus with credentials still fails closed when the handshake cannot complete" {
    const allocator = std.testing.allocator;

    // A key for one peer only: `authEnabled()` is true, so the bus is on the
    // authenticated path as a whole — including for the peer it *does* hold a key
    // for, whose handshake now has to complete against a fixture.
    var bus = try DistributedEventBus.init(allocator, std.testing.io, "half-keyed");
    defer bus.deinit();
    try bus.setPeerKey("node-known", @splat(0x78));

    const peer_key: [32]u8 = @splat(0x79);
    bus.setOwnKey(peer_key);

    // A peer with no key of ours is refused **before the dial** — the address is
    // irrelevant on purpose (`docs/reference/DISTRIBUTED.md`: "在 dial 之前").
    const dead = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 1);
    try std.testing.expectError(error.PeerKeyMissing, bus.connectToNode("node-unknown", dead));
    try std.testing.expectEqual(@as(usize, 0), bus.getNodeCount());

    // And the same bus, dialling a live socket whose peer does not answer the
    // handshake, ends with no connection: the guard did not turn "I have
    // credentials" into "I may skip the handshake".
    const listener_addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listener_addr.listen(std.testing.io, .{});
    defer sockread.closeListener(std.testing.io, &server);

    // Accepted on this thread, which cannot serve the handshake while the dial
    // below is blocked reading its challenge — so the dial is bounded by
    // `inbound_idle_timeout_ms` rather than by a peer that answers.
    bus.inbound_idle_timeout_ms = 200;
    try bus.setPeerKey("node-silent", peer_key);
    const silent_addr = server.socket.address;

    var accepted = std.atomic.Value(bool).init(false);
    const Accept = struct {
        fn run(s: *std.Io.net.Server, io: std.Io, done: *std.atomic.Value(bool)) void {
            const conn = s.accept(io) catch return;
            done.store(true, .release);
            // Hold the connection open and say nothing: the dialer has to give
            // up on its own (`applyRecvTimeout` on the dialled socket, 3× the
            // 200 ms bound above).
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(600), .awake) catch {};
            conn.close(io);
        }
    };
    const acceptor = try std.Thread.spawn(.{}, Accept.run, .{ &server, std.testing.io, &accepted });

    try bus.connectToNode("node-silent", silent_addr);
    acceptor.join();

    try std.testing.expect(accepted.load(.acquire));
    // Registered, but not connected: the handshake was required and was not
    // answered, so the socket was closed rather than used bare.
    try std.testing.expectEqual(@as(usize, 1), bus.getNodeCount());
    try std.testing.expect(bus.nodes.items[0].socket == null);
}

// ── A-3: rotation window & revocation on the wire ───────────────────────────
//
// The window semantics are per-frame (`handleConnection` resolves the key table
// on every frame, never caching it from the handshake), so these tests drive
// live connections through a rotation without reconnecting.

/// An event frame body for the window tests: strictly increasing `seq` per
/// source, because the replay gate (`acceptSeq`) keeps a per-claim high-water
/// mark that outlives connections — two feeds with the same seq would be
/// dropped as replays rather than judged by their keys.
fn windowEventJson(buf: []u8, topic: []const u8, source: []const u8, seq: u64) []const u8 {
    return DistributedEventBus.serializeEvent(.{
        .topic = topic,
        .payload = "x",
        .source_node = source,
        .timestamp = 1,
        .seq = seq,
    }, buf);
}

test "rotation window on the wire: old and new keys verify until the window closes" {
    const allocator = std.testing.allocator;
    const key_a1: [32]u8 = @splat(0xa1); // this node's own, rotated to a2 mid-test
    const key_a2: [32]u8 = @splat(0xa2);
    const key_b1: [32]u8 = @splat(0xb1); // the peer's old key
    const key_b2: [32]u8 = @splat(0xb2); // the peer's new key
    const key_b3: [32]u8 = @splat(0xb3); // overwrite target
    const topic = "a3.window";
    const peer = "node-b";

    var received: usize = 0;
    var bus = try framedBus(allocator, "node-a", topic, &received);
    defer bus.deinit();
    bus.setOwnKey(key_a1);
    try bus.setPeerKey(peer, key_b1);

    var j1: [160]u8 = undefined;
    var j2: [160]u8 = undefined;
    var j3: [160]u8 = undefined;
    var j4: [160]u8 = undefined;
    var j5: [160]u8 = undefined;
    var j6: [160]u8 = undefined;
    const f1 = windowEventJson(&j1, topic, peer, 1);
    const f2 = windowEventJson(&j2, topic, peer, 2);
    const f3 = windowEventJson(&j3, topic, peer, 3);
    const f4 = windowEventJson(&j4, topic, peer, 4);
    const f5 = windowEventJson(&j5, topic, peer, 5);
    const f6 = windowEventJson(&j6, topic, peer, 6);

    // Baseline: the only key on record verifies.
    feedAuthed(&bus, peer, key_b1, key_b1, &.{f1});
    try std.testing.expectEqual(@as(usize, 1), received);

    // ① Open the window: rotate the record to key_b2, key_b1 kept as previous.
    //    Both signs verify — the peer mid-swap (still signing with the old key)
    //    and the peer already swapped. A verifier that looks at `current` only
    //    fails the key_b1 feed here (mutation-tested).
    try bus.rotatePeerKey(peer, key_b2);
    feedAuthed(&bus, peer, key_b2, key_b2, &.{f2});
    try std.testing.expectEqual(@as(usize, 2), received);
    feedAuthed(&bus, peer, key_b1, key_b1, &.{f3});
    try std.testing.expectEqual(@as(usize, 3), received);

    // ③ Close the window: the old key stops verifying (handshake and frame
    //    alike), the new key is untouched.
    try std.testing.expect(bus.dropPreviousPeerKey(peer));
    feedAuthed(&bus, peer, key_b1, key_b1, &.{f4});
    try std.testing.expectEqual(@as(usize, 3), received);
    feedAuthed(&bus, peer, key_b2, key_b2, &.{f4});
    try std.testing.expectEqual(@as(usize, 4), received);

    // `setPeerKey` is the other window closer: an overwrite clears `previous`.
    try bus.rotatePeerKey(peer, key_b3);
    try bus.setPeerKey(peer, key_b3);
    feedAuthed(&bus, peer, key_b2, key_b2, &.{f5});
    try std.testing.expectEqual(@as(usize, 4), received);
    feedAuthed(&bus, peer, key_b3, key_b3, &.{f6});
    try std.testing.expectEqual(@as(usize, 5), received);

    // rotateOwnKey: the receiver's proof (handshake ③) is signed with the new
    // own key from the swap on — checked against both candidates on the raw
    // reply, because a feed's internal check can only prove the positive.
    bus.rotateOwnKey(key_a2);
    const pair = try openSocketPair();
    bus.is_running = true;
    const reader = try std.Thread.spawn(.{}, DistributedEventBus.handleConnection, .{ &bus, pair.conn });
    defer {
        pair.peer.close(std.testing.io);
        reader.join();
        bus.is_running = false;
    }
    const challenge = peerReadMessage(allocator, pair.peer) orelse return error.TestUnexpectedResult;
    defer allocator.free(challenge);
    try std.testing.expectEqual(@as(usize, handshake_nonce_bytes), challenge.len);
    var dc: [handshake_nonce_bytes]u8 = undefined;
    std.Io.randomSecure(std.testing.io, &dc) catch return error.EntropyUnavailable;
    const response = try allocator.alloc(u8, handshake_nonce_bytes + peer.len + auth_mac_bytes);
    defer allocator.free(response);
    @memcpy(response[0..handshake_nonce_bytes], &dc);
    @memcpy(response[handshake_nonce_bytes..][0..peer.len], peer);
    var claim_hmac = std.crypto.auth.hmac.sha2.HmacSha256.init(&key_b3);
    claim_hmac.update(peer);
    claim_hmac.update(challenge);
    claim_hmac.update(&dc);
    claim_hmac.final(response[handshake_nonce_bytes + peer.len ..][0..auth_mac_bytes]);
    try peerWriteMessage(pair.peer, response);

    const reply = peerReadMessage(allocator, pair.peer) orelse return error.TestUnexpectedResult;
    defer allocator.free(reply);
    const proof = DistributedEventBus.parseHandshakeReply(reply) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("node-a", proof.id);
    try std.testing.expect(DistributedEventBus.replyMacVerified(.{ .current = key_a2 }, proof.id, &dc, &proof.mac));
    try std.testing.expect(!DistributedEventBus.replyMacVerified(.{ .current = key_a1 }, proof.id, &dc, &proof.mac));
}

/// One `bindOutbound` against a scripted receiver (`ReceiverFixture`); the
/// dialer's verdict is the returned error, the fixture's own claim check rides
/// along — a fixture failure on an *accepted* bind is a test bug, not a verdict.
fn dialOnce(bus: *DistributedEventBus, reply_key: [32]u8, claim_key: [32]u8) !void {
    const allocator = std.testing.allocator;
    const pair = try openSocketPair();
    var fixture = ReceiverFixture{
        .allocator = allocator,
        .sock = pair.peer,
        .id = "node-a",
        .reply_key = reply_key,
        .claim_key = claim_key,
    };
    const receiver = try std.Thread.spawn(.{}, ReceiverFixture.run, .{&fixture});
    const bind_result = bus.bindOutbound(pair.conn, "node-a");
    pair.conn.close(std.testing.io);
    receiver.join();
    try bind_result;
    if (fixture.err) |e| return e;
}

test "the dialer accepts the receiver's previous key inside the window and refuses it after" {
    const allocator = std.testing.allocator;
    const key_b1: [32]u8 = @splat(0xb1); // dialer's own, rotated to b2 at the end
    const key_b2: [32]u8 = @splat(0xb2);
    const key_a1: [32]u8 = @splat(0xa1); // receiver's old own key
    const key_a2: [32]u8 = @splat(0xa2); // receiver's new own key

    var dialer = try DistributedEventBus.init(allocator, std.testing.io, "node-b");
    defer dialer.deinit();
    dialer.setOwnKey(key_b1);
    try dialer.setPeerKey("node-a", key_a1);

    // Baseline: the receiver proves with the only key on record.
    try dialOnce(&dialer, key_a1, key_b1);

    // Window open: the receiver proving with its new key (current) and with its
    // old key (previous) are both accepted — the window is what lets the two
    // sides rotate without agreeing on the instant.
    try dialer.rotatePeerKey("node-a", key_a2);
    try dialOnce(&dialer, key_a2, key_b1);
    try dialOnce(&dialer, key_a1, key_b1);

    // Window closed: the old proof is refused, the new one still passes.
    try std.testing.expect(dialer.dropPreviousPeerKey("node-a"));
    try std.testing.expectError(error.HandshakeRejected, dialOnce(&dialer, key_a1, key_b1));
    try dialOnce(&dialer, key_a2, key_b1);

    // An overwrite (`setPeerKey`) closes the window too.
    try dialer.rotatePeerKey("node-a", key_a1);
    try dialer.setPeerKey("node-a", key_a2);
    try std.testing.expectError(error.HandshakeRejected, dialOnce(&dialer, key_a1, key_b1));
    try dialOnce(&dialer, key_a2, key_b1);

    // rotateOwnKey changes what the dialer proves with: the receiver checking
    // claims against the new own key accepts, against the old one refuses.
    dialer.rotateOwnKey(key_b2);
    try dialOnce(&dialer, key_a2, key_b2);
    try std.testing.expectError(error.HandshakeRejected, dialOnce(&dialer, key_a2, key_b1));
}

test "peer key revocation closes the live connection and refuses the re-handshake" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!@import("../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    const key_a: [32]u8 = @splat(0xa1);
    const key_b: [32]u8 = @splat(0xb2);
    const topic = "a3.revoke";

    // Fresh ports per run: `start(port)` binds without SO_REUSEADDR, so a
    // previous run of *this* test leaves its accepted connections in
    // TIME_WAIT on 20250/20251 and the next run fails `AddressInUse` (observed
    // 4/5 locally). The product behaviour (a fixed port must be free) is
    // correct; the test is what must not reuse one.
    const now_ms: u64 = @intCast(@import("../core/Time.zig").monotonicNowMilliseconds());
    const port_a: u16 = @intCast(40_000 + now_ms % 5_000);
    const port_b: u16 = @intCast(45_000 + now_ms % 5_000);

    var received: usize = 0;
    var bus_a = try framedBus(allocator, "node-a", topic, &received);
    defer bus_a.deinit();
    bus_a.setOwnKey(key_a);
    try bus_a.setPeerKey("node-b", key_b);
    try bus_a.start(port_a);
    defer bus_a.stop();

    var bus_b = try DistributedEventBus.init(allocator, io, "node-b");
    defer bus_b.deinit();
    bus_b.setOwnKey(key_b);
    try bus_b.setPeerKey("node-a", key_a);
    try bus_b.start(port_b);
    defer bus_b.stop();

    // Both directions bound: b dials a (a's inbound fiber binds "node-b"), and
    // a dials b, so a's *registry* holds a live connection to node-b too.
    try bus_b.connectToNode("node-a", try std.Io.net.IpAddress.parseIp4("127.0.0.1", port_a));
    try bus_a.connectToNode("node-b", try std.Io.net.IpAddress.parseIp4("127.0.0.1", port_b));
    try std.testing.expectEqual(@as(usize, 1), bus_a.getNodeCount());
    try std.testing.expect(bus_a.nodes.items[0].socket != null);

    // Positive control: an event from b lands on a.
    try bus_b.publish(topic, "before-revoke");
    var waited: usize = 0;
    while (received == 0 and waited < 200) : (waited += 1) {
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch break;
    }
    try std.testing.expectEqual(@as(usize, 1), received);

    // Revoke. The registry half is closed and removed *by the call itself* —
    // without the `disconnectNode` half this count stays 1 (mutation-tested).
    try std.testing.expect(bus_a.removePeerKey("node-b"));
    try std.testing.expect(!bus_a.removePeerKey("node-b"));
    try std.testing.expectEqual(@as(usize, 0), bus_a.getNodeCount());

    // The inbound half (b's connection into a, not a registry entry) dies at
    // its next frame: the per-frame key lookup misses and the connection is
    // dropped — the event is never delivered.
    try bus_b.publish(topic, "after-revoke");
    waited = 0;
    while (waited < 40) : (waited += 1) {
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch break;
    }
    try std.testing.expectEqual(@as(usize, 1), received);

    // A re-handshake is refused at bindInbound for the same reason (no key on
    // record): the fresh dial is registered for routing but never connected.
    bus_b.disconnectNode("node-a");
    try bus_b.connectToNode("node-a", try std.Io.net.IpAddress.parseIp4("127.0.0.1", port_a));
    try std.testing.expectEqual(@as(usize, 1), bus_b.getNodeCount());
    try std.testing.expect(bus_b.nodes.items[0].socket == null);
}

test "cluster_secret alone derives keys so connectToNode is not PeerKeyMissing" {
    // Issue #5: setClusterSecret used to flip authEnabled without own/peer keys.
    const allocator = std.testing.allocator;
    const secret: [32]u8 = @splat(0x42);

    var bus = try DistributedEventBus.init(allocator, std.testing.io, "node-a");
    defer bus.deinit();
    bus.setClusterSecret(secret);

    try std.testing.expect(bus.ownKey() != null);
    try std.testing.expect(bus.peerKey("node-b") != null);

    // Still fail-closed for the bare path: credentials are configured.
    try std.testing.expect(bus.authEnabled());
}

test "node refcount defers destroy across disconnect while retained" {
    // Issue #7 Phase A: fanOut retains; disconnect unlinks but does not free
    // until the last releaseNode.
    const allocator = std.testing.allocator;
    var bus = try DistributedEventBus.init(allocator, std.testing.io, "holder");
    defer bus.deinit();

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 1);
    const node = try bus.registerNode("peer", addr, null);
    DistributedEventBus.retainNode(node);
    try std.testing.expectEqual(@as(usize, 1), bus.getNodeCount());

    bus.disconnectNode("peer");
    try std.testing.expectEqual(@as(usize, 0), bus.getNodeCount());
    // Registry ref transferred + released; our retain keeps the entry alive.
    try std.testing.expectEqualStrings("peer", node.id);
    try std.testing.expectEqual(@as(u32, 1), node.refs.load(.monotonic));

    bus.releaseNode(node);
    // Freed — do not touch `node`.
}

test "setOutboundConfig after start returns AlreadyStarted" {
    const allocator = std.testing.allocator;
    var bus = try DistributedEventBus.init(allocator, std.testing.io, "cfg");
    defer bus.deinit();
    bus.is_running = true;
    defer bus.is_running = false;
    try std.testing.expectError(error.AlreadyStarted, bus.setOutboundConfig(.{ .queue_capacity = 8 }));
}

test "outbound drop_oldest caps depth via enqueueOutbound" {
    const allocator = std.testing.allocator;
    var bus = try DistributedEventBus.init(allocator, std.testing.io, "q");
    defer bus.deinit();
    try bus.setOutboundConfig(.{ .queue_capacity = 4, .overflow = .drop_oldest });

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 1);
    const node = try bus.registerNode("peer", addr, null);
    try std.testing.expect(node.outbox != null);

    var i: usize = 0;
    while (i < 10) : (i += 1) {
        bus.enqueueOutbound(node, "t", "x", 0);
    }
    try std.testing.expectEqual(@as(usize, 4), node.outbox.?.depth());
    try std.testing.expect(bus.droppedQueueFull() >= 6);

    // Drain without a live socket: send fails, frames freed.
    while (node.outbox.?.tryPop()) |frame| {
        frame.deinit(allocator);
    }
}

test "outbound drop_newest rejects without growing" {
    const allocator = std.testing.allocator;
    var bus = try DistributedEventBus.init(allocator, std.testing.io, "qn");
    defer bus.deinit();
    try bus.setOutboundConfig(.{ .queue_capacity = 2, .overflow = .drop_newest });

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 2);
    const node = try bus.registerNode("peer", addr, null);
    bus.enqueueOutbound(node, "t", "a", 0);
    bus.enqueueOutbound(node, "t", "b", 0);
    bus.enqueueOutbound(node, "t", "c", 0);
    try std.testing.expectEqual(@as(usize, 2), node.outbox.?.depth());
    try std.testing.expect(bus.droppedQueueFull() >= 1);

    const head = node.outbox.?.tryPop().?;
    defer head.deinit(allocator);
    try std.testing.expectEqualStrings("a", head.payload);
    while (node.outbox.?.tryPop()) |frame| frame.deinit(allocator);
}

test "outbound enqueue updates ClusterMetrics gauges" {
    const allocator = std.testing.allocator;
    var metrics = ClusterMetrics.init(allocator);
    var bus = try DistributedEventBus.init(allocator, std.testing.io, "qm");
    defer bus.deinit();
    bus.setMetrics(&metrics);
    try bus.setOutboundConfig(.{ .queue_capacity = 8, .overflow = .drop_oldest });

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 3);
    const node = try bus.registerNode("peer", addr, null);
    bus.enqueueOutbound(node, "t", "p", 0);
    bus.enqueueOutbound(node, "t", "q", 0);

    try std.testing.expectEqual(@as(u64, 2), metrics.bus_enqueue_total.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 2), metrics.bus_queue_depth.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 2), metrics.bus_queue_depth_max.load(.monotonic));

    while (node.outbox.?.tryPop()) |frame| frame.deinit(allocator);
}

test "drain_batch pops multiple frames per peer in one pass" {
    // #15: shared drain used to send 1 frame/peer/pass (~6k/s ceiling).
    const allocator = std.testing.allocator;
    var bus = try DistributedEventBus.init(allocator, std.testing.io, "batch");
    defer bus.deinit();
    try bus.setOutboundConfig(.{ .queue_capacity = 16, .overflow = .drop_oldest, .drain_batch = 8 });
    try std.testing.expectEqual(@as(u32, 8), bus.outboundConfig().drain_batch);

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 6);
    const node = try bus.registerNode("peer", addr, null);
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        bus.enqueueOutbound(node, "t", "x", 0);
    }
    try std.testing.expectEqual(@as(usize, 10), node.outbox.?.depth());

    // No live socket: sendToNode fails, but frames are still consumed (at-most-once).
    const did = bus.drainOutboundPass();
    try std.testing.expect(did);
    try std.testing.expectEqual(@as(usize, 2), node.outbox.?.depth());

    _ = bus.drainOutboundPass();
    try std.testing.expectEqual(@as(usize, 0), node.outbox.?.depth());
}

test "snapshotPeerOutboxes reports per-peer depth and drops" {
    const allocator = std.testing.allocator;
    var metrics = ClusterMetrics.init(allocator);
    var bus = try DistributedEventBus.init(allocator, std.testing.io, "snap");
    defer bus.deinit();
    bus.setMetrics(&metrics);
    try bus.setOutboundConfig(.{ .queue_capacity = 4, .overflow = .drop_oldest, .drain_batch = 1 });

    const a1 = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 7);
    const a2 = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 8);
    const slow = try bus.registerNode("slow", a1, null);
    const ok = try bus.registerNode("ok", a2, null);

    var i: usize = 0;
    while (i < 6) : (i += 1) bus.enqueueOutbound(slow, "t", "s", 0);
    bus.enqueueOutbound(ok, "t", "o", 0);

    const snaps = try bus.snapshotPeerOutboxes(allocator);
    defer freePeerOutboxSnapshots(allocator, snaps);
    try std.testing.expectEqual(@as(usize, 2), snaps.len);

    var saw_slow = false;
    var saw_ok = false;
    for (snaps) |s| {
        if (std.mem.eql(u8, s.peer_id, "slow")) {
            saw_slow = true;
            try std.testing.expectEqual(@as(u64, 4), s.depth);
            try std.testing.expect(s.dropped_queue_full >= 2);
        } else if (std.mem.eql(u8, s.peer_id, "ok")) {
            saw_ok = true;
            try std.testing.expectEqual(@as(u64, 1), s.depth);
        }
    }
    try std.testing.expect(saw_slow and saw_ok);

    bus.refreshBusQueueGauges();
    const prom = try metrics.toPrometheus(allocator);
    defer allocator.free(prom);
    try std.testing.expect(std.mem.indexOf(u8, prom, "peer=\"slow\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, prom, "peer=\"ok\"") != null);

    while (slow.outbox.?.tryPop()) |frame| frame.deinit(allocator);
    while (ok.outbox.?.tryPop()) |frame| frame.deinit(allocator);
}

test "queued publish stays fast when peer would block on write" {
    // #11 B: with an outbox, publish only enqueues — it must not wait on
    // outbound_send_timeout_ms even if a peer socket would block. Drain is not
    // started so frames sit in the queue (at-most-once still holds).
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var pair = openSocketPair() catch return error.SkipZigTest;
    defer pair.peer.close(io);
    // `pair.conn` is owned by the bus after registerNode.

    var bus = try DistributedEventBus.init(allocator, io, "fast-pub");
    defer bus.deinit();
    try bus.setOutboundConfig(.{ .queue_capacity = 64, .overflow = .drop_oldest });
    bus.outbound_send_timeout_ms = 3_000;
    bus.applySendTimeout(pair.conn);

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 4);
    _ = try bus.registerNode("slow", addr, pair.conn);
    const addr2 = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 5);
    _ = try bus.registerNode("other", addr2, null);

    const t0 = Time.monotonicNowMilliseconds();
    var i: usize = 0;
    while (i < 32) : (i += 1) {
        try bus.publish("bench", "x");
    }
    const elapsed = Time.monotonicNowMilliseconds() - t0;
    // Sync fan-out against a full/unreadable peer would approach N × 3s.
    try std.testing.expect(elapsed < 500);

    var metrics = ClusterMetrics.init(allocator);
    bus.setMetrics(&metrics);
    bus.refreshBusQueueGauges();
    try std.testing.expect(metrics.bus_queue_depth.load(.monotonic) > 0);
}

test "at_least_once OutboundConfig allocates inflight window and clears on ack" {
    const allocator = std.testing.allocator;
    var bus = try DistributedEventBus.init(allocator, std.testing.io, "rel");
    defer bus.deinit();

    try std.testing.expect(bus.reliable == null);
    try bus.setOutboundConfig(.{
        .delivery = .at_least_once,
        .ack_timeout_ms = 50,
        .max_inflight = 4,
        .max_retries = 3,
    });
    try std.testing.expect(bus.reliable != null);
    try std.testing.expectEqual(@as(u32, 0), bus.reliableInflightDepth());
    try std.testing.expectEqual(DeliveryMode.at_least_once, bus.outboundConfig().delivery);

    try std.testing.expect(try bus.reliable.?.track(42, "peer", "orders", "hi", 1));
    try std.testing.expectEqual(@as(u32, 1), bus.reliableInflightDepth());
    bus.applyInboundAck("42");
    try std.testing.expectEqual(@as(u32, 0), bus.reliableInflightDepth());

    // Default mode tears the window down.
    try bus.setOutboundConfig(.{});
    try std.testing.expect(bus.reliable == null);
}

test "at_least_once authenticated mesh clears inflight after peer ack" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!@import("../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    const port_a: u16 = 19042;
    const port_b: u16 = 19043;
    const topic = "reliable.e2e";
    const secret: [32]u8 = @splat(0x16);

    var received: usize = 0;
    var bus_a = try framedBus(allocator, "rel-a", topic, &received);
    defer bus_a.deinit();
    bus_a.setClusterSecret(secret);
    try bus_a.setOutboundConfig(.{ .delivery = .at_least_once, .ack_timeout_ms = 100 });
    try bus_a.start(port_a);
    defer bus_a.stop();

    var bus_b = try DistributedEventBus.init(allocator, io, "rel-b");
    defer bus_b.deinit();
    bus_b.setClusterSecret(secret);
    try bus_b.setOutboundConfig(.{ .delivery = .at_least_once, .ack_timeout_ms = 100 });
    // start() so settleConnect can spawn outboundReadLoop for `__bus_ack`.
    try bus_b.start(port_b);
    defer bus_b.stop();

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port_a);
    try bus_b.connectToNode("rel-a", addr);
    try std.testing.expect(bus_b.nodes.items[0].socket != null);

    try bus_b.publish(topic, "payload-16");
    var waited: usize = 0;
    while ((received == 0 or bus_b.reliableInflightDepth() > 0) and waited < 300) : (waited += 1) {
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch break;
    }
    try std.testing.expectEqual(@as(usize, 1), received);
    try std.testing.expectEqual(@as(u32, 0), bus_b.reliableInflightDepth());
}

test "at_least_once bare-path mesh clears inflight after peer ack" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!@import("../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    // No cluster secret: same caps/ack exchange as the authenticated path, for
    // loopback / trusted-VPC meshes (#16 bare-path follow-up).
    const port_a: u16 = 19044;
    const port_b: u16 = 19045;
    const topic = "reliable.bare";

    var received: usize = 0;
    var bus_a = try framedBus(allocator, "bare-a", topic, &received);
    defer bus_a.deinit();
    try bus_a.setOutboundConfig(.{ .delivery = .at_least_once, .ack_timeout_ms = 100 });
    try bus_a.start(port_a);
    defer bus_a.stop();

    var bus_b = try DistributedEventBus.init(allocator, io, "bare-b");
    defer bus_b.deinit();
    try bus_b.setOutboundConfig(.{ .delivery = .at_least_once, .ack_timeout_ms = 100 });
    try bus_b.start(port_b);
    defer bus_b.stop();

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port_a);
    try bus_b.connectToNode("bare-a", addr);
    try std.testing.expect(bus_b.nodes.items[0].socket != null);

    try bus_b.publish(topic, "payload-bare");
    var waited: usize = 0;
    while ((received == 0 or bus_b.reliableInflightDepth() > 0) and waited < 300) : (waited += 1) {
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch break;
    }
    try std.testing.expectEqual(@as(usize, 1), received);
    try std.testing.expectEqual(@as(u32, 0), bus_b.reliableInflightDepth());
}

test "at_least_once skips inflight until peer advertises ack_v1 (#21)" {
    const allocator = std.testing.allocator;
    var metrics = ClusterMetrics.init(allocator);
    var bus = try DistributedEventBus.init(allocator, std.testing.io, "caps");
    defer bus.deinit();
    bus.setMetrics(&metrics);
    try bus.setOutboundConfig(.{ .delivery = .at_least_once, .max_inflight = 8 });

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 9);
    const node = try bus.registerNode("old-peer", addr, null);
    try std.testing.expect(!node.supports_ack.load(.acquire));

    bus.maybeTrackAfterSend("old-peer", 1, "t", "p", 0);
    try std.testing.expectEqual(@as(u32, 0), bus.reliableInflightDepth());
    try std.testing.expectEqual(@as(u64, 1), metrics.bus_reliable_degraded_peer_unsupported_total.load(.monotonic));

    // Second skip does not double-count.
    bus.maybeTrackAfterSend("old-peer", 2, "t", "p", 0);
    try std.testing.expectEqual(@as(u64, 1), metrics.bus_reliable_degraded_peer_unsupported_total.load(.monotonic));

    bus.markPeerSupportsAck("old-peer");
    bus.maybeTrackAfterSend("old-peer", 3, "t", "p", 0);
    try std.testing.expectEqual(@as(u32, 1), bus.reliableInflightDepth());

    // Fill window → inflight_full degrade.
    var i: u64 = 4;
    while (i < 4 + 8) : (i += 1) {
        bus.maybeTrackAfterSend("old-peer", i, "t", "p", 0);
    }
    bus.maybeTrackAfterSend("old-peer", 99, "t", "p", 0);
    try std.testing.expect(metrics.bus_reliable_degraded_inflight_full_total.load(.monotonic) >= 1);
}

test "durable_inflight_path recovers unacked frames across setOutboundConfig (#16 Phase 2)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const path = "zmodu_test_bus_durable_inflight.jrnl";
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    {
        var bus = try DistributedEventBus.init(allocator, io, "dur-a");
        defer bus.deinit();
        try bus.setOutboundConfig(.{
            .delivery = .at_least_once,
            .max_inflight = 8,
            .durable_inflight_path = path,
        });
        const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 9);
        _ = try bus.registerNode("peer-x", addr, null);
        bus.markPeerSupportsAck("peer-x");
        bus.maybeTrackAfterSend("peer-x", 77, "orders", "body", 100);
        try std.testing.expectEqual(@as(u32, 1), bus.reliableInflightDepth());
        // Leave unacked; deinit closes the journal with the track record intact.
    }

    {
        var metrics = ClusterMetrics.init(allocator);
        var bus = try DistributedEventBus.init(allocator, io, "dur-b");
        defer bus.deinit();
        bus.setMetrics(&metrics);
        try bus.setOutboundConfig(.{
            .delivery = .at_least_once,
            .max_inflight = 8,
            .durable_inflight_path = path,
        });
        try std.testing.expectEqual(@as(u32, 1), bus.reliableInflightDepth());
        try std.testing.expectEqual(@as(u64, 1), metrics.bus_reliable_durable_enabled.load(.monotonic));
        try std.testing.expectEqual(@as(u64, 1), metrics.bus_reliable_durable_recovered_total.load(.monotonic));
        bus.applyInboundAck("77");
        try std.testing.expectEqual(@as(u32, 0), bus.reliableInflightDepth());
    }

    // Fresh open after ack must not resurrect the frame.
    {
        var bus = try DistributedEventBus.init(allocator, io, "dur-c");
        defer bus.deinit();
        try bus.setOutboundConfig(.{
            .delivery = .at_least_once,
            .max_inflight = 8,
            .durable_inflight_path = path,
        });
        try std.testing.expectEqual(@as(u32, 0), bus.reliableInflightDepth());
    }
}

test "DistributedEventBus start then stop then start on a fixed port" {
    // Issue #6: without reuse_address, TIME_WAIT from an accepted connection
    // made the second start AddressInUse on macOS.
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    if (!@import("../test/NetworkProbe.zig").available()) return error.SkipZigTest;

    const port: u16 = 21981;
    var bus = try DistributedEventBus.init(allocator, io, "reuse-a");
    defer bus.deinit();

    try bus.start(port);
    // Open and close one client so an accepted fd enters TIME_WAIT on some hosts.
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    const client = netdial.connectBlocking(io, addr) catch {
        bus.stop();
        return;
    };
    client.close(io);
    bus.stop();

    try bus.start(port);
    bus.stop();
}
