//! Optional stream wrapping for cluster sockets (#12 / 1.1-G).
//!
//! Default is identity (`plain`): zero behaviour change. Production confidentiality
//! still uses the sidecar (`examples/production-deploy/cluster-sidecar/`); this
//! seam exists so a future std server-TLS (or other) implementation can plug in
//! without rewriting dial/accept call sites.
//!
//! Ownership: a non-identity wrap that returns a *different* stream must close
//! the plain socket. Identity wrappers return the same `Stream` and must not
//! double-close.

const std = @import("std");

pub const Stream = std.Io.net.Stream;

pub const StreamFactory = struct {
    ctx: *anyopaque = undefined,
    wrapInbound: *const fn (ctx: *anyopaque, stream: Stream) anyerror!Stream = wrapIdentity,
    wrapOutbound: *const fn (ctx: *anyopaque, stream: Stream, peer_host: []const u8) anyerror!Stream = wrapIdentityOutbound,

    fn wrapIdentity(_: *anyopaque, stream: Stream) anyerror!Stream {
        return stream;
    }
    fn wrapIdentityOutbound(_: *anyopaque, stream: Stream, _: []const u8) anyerror!Stream {
        return stream;
    }
};

/// Default factory: no wrapping.
pub const plain: StreamFactory = .{};

fn tlsInboundUnavailable(_: *anyopaque, _: Stream) anyerror!Stream {
    return error.TlsUnavailable;
}
fn tlsOutboundUnavailable(_: *anyopaque, _: Stream, _: []const u8) anyerror!Stream {
    return error.TlsUnavailable;
}

/// Placeholder until std exposes server TLS. Dial/accept will fail closed if set.
pub fn tlsUnavailableFactory() StreamFactory {
    return .{
        .wrapInbound = tlsInboundUnavailable,
        .wrapOutbound = tlsOutboundUnavailable,
    };
}

test "plain factory is identity" {
    const io = std.testing.io;
    // Synthetic stream handles are not required — only the function pointers.
    _ = io;
    const f = plain;
    // Call with a zeroed stream-shaped value is unsafe; check pointers instead.
    try std.testing.expect(f.wrapInbound == StreamFactory.wrapIdentity);
    try std.testing.expect(f.wrapOutbound == StreamFactory.wrapIdentityOutbound);
}

test "tlsUnavailableFactory refuses wrap" {
    const f = tlsUnavailableFactory();
    const dummy: Stream = undefined;
    try std.testing.expectError(error.TlsUnavailable, f.wrapInbound(f.ctx, dummy));
    try std.testing.expectError(error.TlsUnavailable, f.wrapOutbound(f.ctx, dummy, "peer"));
}

test "recording factory counts wraps" {
    const Counter = struct {
        inbound: usize = 0,
        outbound: usize = 0,

        fn wrapIn(ctx: *anyopaque, stream: Stream) anyerror!Stream {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.inbound += 1;
            return stream;
        }
        fn wrapOut(ctx: *anyopaque, stream: Stream, _: []const u8) anyerror!Stream {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.outbound += 1;
            return stream;
        }
    };
    var counter: Counter = .{};
    const f = StreamFactory{
        .ctx = &counter,
        .wrapInbound = Counter.wrapIn,
        .wrapOutbound = Counter.wrapOut,
    };
    const dummy: Stream = undefined;
    _ = try f.wrapInbound(f.ctx, dummy);
    _ = try f.wrapOutbound(f.ctx, dummy, "h");
    _ = try f.wrapOutbound(f.ctx, dummy, "h2");
    try std.testing.expectEqual(@as(usize, 1), counter.inbound);
    try std.testing.expectEqual(@as(usize, 2), counter.outbound);
}
