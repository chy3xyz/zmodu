//! In-process DistributedEventBus outbox drain throughput (#15).
//!
//!   zig build bench-bus-fanout -Doptimize=ReleaseFast
//!   zig build bench-bus-fanout -Doptimize=ReleaseFast -- --batch 64 --count 20000
//!
//! Two authenticated loopback peers; publisher enqueues then waits for the
//! shared drain to deliver. Prints publish/s and delivered/s so `drain_batch`
//! + coalesced write can be judged against the ~10k msg/s / peer bar.

const std = @import("std");
const zmodu = @import("zmodu");
const Time = zmodu.Time;

const DistributedEventBus = zmodu.DistributedEventBus;

var g_received: std.atomic.Value(u64) = .init(0);

fn onEvent(_: DistributedEventBus.NetworkEvent) void {
    _ = g_received.fetchAdd(1, .monotonic);
}

const Cfg = struct {
    batch: u32 = 64,
    count: u64 = 20_000,
    payload_len: usize = 300,
    /// 0 = auto-size to `count` so drain throughput is not polluted by drops.
    queue: u32 = 0,
    port_a: u16 = 19151,
    port_b: u16 = 19152,
    wait_ms: u64 = 60_000,
};

fn parseArgs(init: std.process.Init) !Cfg {
    const allocator = init.gpa;
    var cfg: Cfg = .{};
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(allocator);
    {
        var iter = try init.minimal.args.iterateAllocator(allocator);
        defer iter.deinit();
        while (iter.next()) |arg| try list.append(allocator, arg);
    }
    var i: usize = 1;
    while (i < list.items.len) : (i += 1) {
        const a = list.items[i];
        if (std.mem.eql(u8, a, "--batch")) {
            i += 1;
            if (i >= list.items.len) return error.MissingValue;
            cfg.batch = try std.fmt.parseInt(u32, list.items[i], 10);
        } else if (std.mem.eql(u8, a, "--count")) {
            i += 1;
            if (i >= list.items.len) return error.MissingValue;
            cfg.count = try std.fmt.parseInt(u64, list.items[i], 10);
        } else if (std.mem.eql(u8, a, "--payload")) {
            i += 1;
            if (i >= list.items.len) return error.MissingValue;
            cfg.payload_len = try std.fmt.parseInt(usize, list.items[i], 10);
        } else if (std.mem.eql(u8, a, "--queue")) {
            i += 1;
            if (i >= list.items.len) return error.MissingValue;
            cfg.queue = try std.fmt.parseInt(u32, list.items[i], 10);
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            std.debug.print(
                \\bench-bus-fanout — #15/#23 outbox delivered/s
                \\  --batch N     drain_batch (default 64)
                \\  --count N     frames to publish (default 20000)
                \\  --payload N   payload bytes (default 300)
                \\  --queue N     outbox capacity (default 0 = ≥ count; try 1024/4096/16384 for deploy sizing)
                \\
            , .{});
            return error.Help;
        }
    }
    return cfg;
}

fn runOnce(allocator: std.mem.Allocator, io: std.Io, cfg: Cfg, label: []const u8) !void {
    g_received.store(0, .monotonic);

    const secret: [32]u8 = @splat(0x15);
    const topic = "bench.fanout";
    const queue_cap: u32 = if (cfg.queue == 0)
        @intCast(@max(cfg.count + 64, 1024))
    else
        cfg.queue;

    var payload_buf: [4096]u8 = undefined;
    if (cfg.payload_len > payload_buf.len) return error.PayloadTooLarge;
    @memset(payload_buf[0..cfg.payload_len], 'x');
    const payload = payload_buf[0..cfg.payload_len];

    var bus_a = try DistributedEventBus.init(allocator, io, "bench-a");
    defer bus_a.deinit();
    bus_a.setClusterSecret(secret);
    try bus_a.setOutboundConfig(.{
        .queue_capacity = queue_cap,
        .overflow = .drop_oldest,
        .drain_batch = cfg.batch,
    });
    try bus_a.subscribe(topic, onEvent);
    try bus_a.start(cfg.port_a);
    defer bus_a.stop();

    var bus_b = try DistributedEventBus.init(allocator, io, "bench-b");
    defer bus_b.deinit();
    bus_b.setClusterSecret(secret);
    try bus_b.setOutboundConfig(.{
        .queue_capacity = queue_cap,
        .overflow = .drop_oldest,
        .drain_batch = cfg.batch,
    });
    try bus_b.start(cfg.port_b);
    defer bus_b.stop();

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", cfg.port_a);
    try bus_b.connectToNode("bench-a", addr);
    // Settle handshake + outbound reader before flooding the outbox.
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(100), .awake) catch |err| {
        std.log.debug("bench settle sleep: {}", .{err});
    };

    const t0 = Time.monotonicNowMilliseconds();
    var i: u64 = 0;
    while (i < cfg.count) : (i += 1) {
        try bus_b.publish(topic, payload);
    }
    const t_pub = Time.monotonicNowMilliseconds();

    const deadline = t_pub + @as(i64, @intCast(cfg.wait_ms));
    while (g_received.load(.monotonic) < cfg.count) {
        if (Time.monotonicNowMilliseconds() > deadline) break;
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1), .awake) catch |err| {
            std.log.debug("bench wait sleep: {}", .{err});
        };
    }
    const t1 = Time.monotonicNowMilliseconds();

    const got = g_received.load(.monotonic);
    const pub_ms = @max(@as(i64, 1), t_pub - t0);
    // Drain window starts after enqueue so publish CPU does not inflate delivered/s.
    const drain_ms = @max(@as(i64, 1), t1 - t_pub);
    const all_ms = @max(@as(i64, 1), t1 - t0);
    const pub_rate = (@as(f64, @floatFromInt(cfg.count)) * 1000.0) / @as(f64, @floatFromInt(pub_ms));
    const del_rate = (@as(f64, @floatFromInt(got)) * 1000.0) / @as(f64, @floatFromInt(drain_ms));
    const dropped = bus_b.droppedQueueFull();

    std.debug.print(
        \\[{s}] batch={d} count={d} payload={d}B queue={d}
        \\  published={d} in {d}ms → {d:.0} publish/s
        \\  delivered={d}/{d} drain {d}ms (wall {d}ms) → {d:.0} delivered/s  dropped_queue_full={d}
        \\
    ,
        .{
            label,
            cfg.batch,
            cfg.count,
            cfg.payload_len,
            queue_cap,
            cfg.count,
            pub_ms,
            pub_rate,
            got,
            cfg.count,
            drain_ms,
            all_ms,
            del_rate,
            dropped,
        },
    );
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    const cfg0 = parseArgs(init) catch |err| {
        if (err == error.Help) return;
        return err;
    };
    var cfg = cfg0;

    // Compare batch=1 vs requested batch (default 64) on the same host.
    const want_batch = cfg.batch;
    cfg.batch = 1;
    try runOnce(allocator, io, cfg, "drain_batch=1");
    cfg.batch = want_batch;
    cfg.port_a += 10;
    cfg.port_b += 10;
    try runOnce(allocator, io, cfg, "drain_batch=N");
}
