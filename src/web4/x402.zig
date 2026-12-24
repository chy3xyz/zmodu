//! HTTP 402 / x402 monetization helpers (production-ready).
//!
//! Payment verification is **fail-closed by default**. Production code must
//! inject an explicit `PaymentVerifier` (on-chain check, allow-list, etc.).
//! Never treat a bare `verifyPayment` / missing verifier as "paid".
//!
//! `x402_store.X402Store` is a **ledger, not a verifier**: it persists invoices,
//! binds each one to the payer it was issued to, and records that each one was
//! redeemed exactly once (anti-replay), while `middleware.x402Middleware` always
//! consults `X402Config.verifier` for validity — configured store or not. The
//! store never turns an unverified proof into a paid request.

const std = @import("std");

/// HTTP 402 Payment Required — Web4 monetization protocol.
/// Server returns 402 with invoice; client pays and retries with proof.
pub const Currency = enum { usdc, eth, sol, btc };

pub const Invoice = struct {
    id: []const u8,
    payee_did: []const u8, // DID of payment recipient
    amount: u64,
    currency: Currency,
    chain_id: u64 = 1, // Ethereum mainnet
    deadline: i64, // Unix timestamp
    description: []const u8,
};

/// Write a 402 response with invoice as properly JSON-escaped body.
pub fn writePaymentRequired(ctx: anytype, allocator: std.mem.Allocator, invoice: Invoice) !void {
    const currency_str = switch (invoice.currency) {
        .usdc => "USDC",
        .eth => "ETH",
        .sol => "SOL",
        .btc => "BTC",
    };
    const body = try std.json.Stringify.valueAlloc(allocator, .{
        .code = @as(u16, 402),
        .msg = "Payment Required",
        .data = .{
            .invoice_id = invoice.id,
            .payee = invoice.payee_did,
            .amount = invoice.amount,
            .currency = currency_str,
            .deadline = invoice.deadline,
            .description = invoice.description,
        },
    }, .{});
    defer allocator.free(body);
    try ctx.json(402, body);
}

/// Parse x402 payment proof from request headers.
pub fn parseProof(allocator: std.mem.Allocator, headers: anytype) !?PaymentProof {
    const tx_hash = try headers.getFirst("x402-tx-hash") orelse return null;
    const invoice_id = try headers.getFirst("x402-invoice-id") orelse return null;
    const owned_tx = try allocator.dupe(u8, tx_hash);
    errdefer allocator.free(owned_tx);
    const owned_inv = try allocator.dupe(u8, invoice_id);
    return .{ .tx_hash = owned_tx, .invoice_id = owned_inv };
}

pub const PaymentProof = struct {
    tx_hash: []const u8,
    invoice_id: []const u8,
};

/// Pluggable verifier — required for any “paid” decision in production.
pub const PaymentVerifier = *const fn (proof: PaymentProof) bool;

/// Fail-closed default: always reject. Safe for accidental use in hot paths.
pub fn verifyPaymentReject(_: PaymentProof) bool {
    return false;
}

/// Dev-only: always accept. Must be passed explicitly — never the default.
pub fn verifyPaymentAllowAll(_: PaymentProof) bool {
    return true;
}

/// Verify with an explicit verifier (preferred API).
pub fn verifyWith(verifier: PaymentVerifier, proof: PaymentProof) bool {
    return verifier(proof);
}

/// Fail-closed convenience (same as `verifyPaymentReject`).
/// Kept for call-site compatibility; does **not** accept payments.
pub fn verifyPayment(proof: PaymentProof) bool {
    return verifyPaymentReject(proof);
}

/// x402 middleware helper: check for valid payment proof.
/// Uses fail-closed default verifier unless `verifier` is provided.
pub fn checkPayment(allocator: std.mem.Allocator, headers: anytype) !bool {
    return checkPaymentWith(allocator, headers, verifyPaymentReject);
}

pub fn checkPaymentWith(allocator: std.mem.Allocator, headers: anytype, verifier: PaymentVerifier) !bool {
    if (try parseProof(allocator, headers)) |proof| {
        defer allocator.free(proof.tx_hash);
        defer allocator.free(proof.invoice_id);
        return verifyWith(verifier, proof);
    }
    return false;
}

test "create invoice" {
    const inv = Invoice{
        .id = "inv-001",
        .payee_did = "did:key:z6Mk...",
        .amount = 1000000, // $1.00 USDC (6 decimals)
        .currency = .usdc,
        .deadline = 0,
        .description = "API access — 1000 requests",
    };
    try std.testing.expectEqualStrings("inv-001", inv.id);
}

test "verify payment fail-closed by default" {
    const proof = PaymentProof{ .tx_hash = "0xabc...", .invoice_id = "inv-001" };
    try std.testing.expect(!verifyPayment(proof));
    try std.testing.expect(!verifyPaymentReject(proof));
}

test "verifyPaymentAllowAll is explicit opt-in" {
    const proof = PaymentProof{ .tx_hash = "0xabc...", .invoice_id = "inv-001" };
    try std.testing.expect(verifyWith(verifyPaymentAllowAll, proof));
}

test "writePaymentRequired escapes special JSON characters in invoice fields" {
    const allocator = std.testing.allocator;
    const MockCtx = struct {
        status: u16 = 0,
        captured: []u8 = &.{},
        alloc: std.mem.Allocator,

        pub fn json(self: *@This(), status: u16, body: []const u8) !void {
            self.status = status;
            self.captured = try self.alloc.dupe(u8, body);
        }
    };

    var ctx = MockCtx{ .alloc = allocator };
    defer if (ctx.captured.len > 0) allocator.free(ctx.captured);

    try writePaymentRequired(&ctx, allocator, .{
        .id = "inv-\"1\"",
        .payee_did = "did:key:z\\test",
        .amount = 42,
        .currency = .usdc,
        .deadline = 1700000000,
        .description = "line1\n\"injected\":true",
    });

    try std.testing.expectEqual(@as(u16, 402), ctx.status);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, ctx.captured, .{});
    defer parsed.deinit();
    const data = parsed.value.object.get("data").?.object;
    try std.testing.expectEqualStrings("inv-\"1\"", data.get("invoice_id").?.string);
    try std.testing.expectEqualStrings("did:key:z\\test", data.get("payee").?.string);
    try std.testing.expectEqualStrings("line1\n\"injected\":true", data.get("description").?.string);
}
