//! Agent guard — the rule that an agent is **not allowed to act by default**.
//!
//! The product requirement this file implements:
//!
//! > Agent → Proposal → Risk → Execution —— **AI Agent 默认不能直接交易**
//!
//! Everything else an agent needs (identity, memory, skills, budgets, hooks,
//! metrics) already exists in this directory. What did not exist was the *gate*:
//! a place where "which actions may this agent take, and who said so" is decided
//! once, explicitly, and cannot be forgotten by a handler that calls a tool
//! directly.
//!
//! ## Two axes, both fail-closed
//!
//! 1. **Class.** Actions are typed: `read` (look at data), `propose` (produce a
//!    request for a human or another system), `execute` (change the world). The
//!    class carries its own default: `execute` is denied unless the policy turns
//!    it on *and* names the action — a settings typo can therefore not silently
//!    hand an agent the trading API.
//! 2. **Name.** The allow list is empty by default, i.e. **an agent with no policy
//!    can do nothing**. Adding a name is a deliberate, reviewable line; `deny`
//!    always wins over `allow`, so a broad allow can be carved back without
//!    re-listing everything.
//!
//! Budget is the third check, in the same function, because "the agent stopped
//! because it ran out of tokens" must not depend on the caller remembering to ask.
//!
//! ## What this is not
//!
//! It is not an authorization system for *end users* — that is `security/` (JWT,
//! RBAC, catalog permissions). This gate is about **the agent's own authority**:
//! what is this automated actor permitted to do at all, before any question of
//! which user it acts for.

const std = @import("std");
const budget_mod = @import("budget.zig");

/// What kind of thing the agent is trying to do. The class decides which default
/// applies, so the "execute everything" mistake has to be made explicitly.
pub const Action = enum {
    /// Read data the agent was pointed at.
    read,
    /// Produce a proposal / draft / order request for someone else to accept.
    propose,
    /// Take an effect (submit, cancel, transfer, publish).
    execute,
};

pub const Mode = enum {
    /// Enforce policy normally; permitted `execute` actions run.
    enforce,
    /// Dry-run / shadow mode: `read` and `propose` behave normally, while any
    /// `execute` action that passes `deny`/`allow`/`allow_execute`/budget is
    /// intercepted with `shadow_would_execute` instead of running.
    shadow,
};

pub const Decision = enum {
    allowed,
    /// Not on the allow list (which is empty by default).
    denied_not_listed,
    /// Explicitly denied (and `deny` beats `allow`).
    denied_explicitly,
    /// An `execute` action that *is* listed, while the policy still forbids
    /// execution. (An unlisted execute is reported as `denied_not_listed`: that
    /// is the reason that would still stand after flipping `allow_execute`.)
    denied_execute_class,
    /// Token budget exhausted.
    denied_budget,
    /// Policy and budget permit this `execute` action, but `mode == .shadow`
    /// intercepted it before any side effect could occur.
    shadow_would_execute,
};

pub const Permissions = struct {
    /// Actions this agent may perform. **Empty means none** — an agent without an
    /// explicit policy is inert.
    allow: []const []const u8 = &.{},
    /// Always wins over `allow`; lets a broad list be narrowed without rewriting it.
    deny: []const []const u8 = &.{},
    /// Execution is a second switch on purpose: listing "order.submit" in `allow`
    /// is not enough, someone has to say "this agent may execute" too.
    allow_execute: bool = false,
    /// Enforcement mode. `.shadow` intercepts permitted `execute` actions with
    /// `.shadow_would_execute` so an agent can dry-run against production data.
    mode: Mode = .enforce,

    /// Pure decision, no accounting. `Guard.check` is the accounting version.
    ///
    /// The reported reason is the one that is actually binding: `deny` first
    /// (it overrides everything), then the listing, then the execute class. So an
    /// unlisted `execute` says `denied_not_listed` even when `allow_execute` is
    /// also off — turning that switch on would change nothing, and naming it
    /// would send an operator to the wrong knob.
    pub fn permits(self: Permissions, action: Action, name: []const u8) Decision {
        if (contains(self.deny, name)) return .denied_explicitly;
        if (!contains(self.allow, name)) return .denied_not_listed;
        if (action == .execute and !self.allow_execute) return .denied_execute_class;
        if (action == .execute and self.mode == .shadow) return .shadow_would_execute;
        return .allowed;
    }

    pub fn isInert(self: Permissions) bool {
        for (self.allow) |name| {
            if (!contains(self.deny, name)) return false;
        }
        return true;
    }
};

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |entry| {
        if (std.mem.eql(u8, entry, name)) return true;
    }
    return false;
}

/// A permission policy plus the accounting that makes refusals visible: a denied
/// agent that looks healthy is exactly the failure this gate exists to prevent.
pub const Guard = struct {
    permissions: Permissions = .{},
    budget: budget_mod.Budget = budget_mod.Budget.init(0),
    allowed: u64 = 0,
    denied_not_listed: u64 = 0,
    denied_explicitly: u64 = 0,
    denied_execute_class: u64 = 0,
    denied_budget: u64 = 0,
    shadow_would_execute: u64 = 0,

    pub fn init(permissions: Permissions) Guard {
        return .{ .permissions = permissions };
    }

    /// Decide, and count. Returns the decision instead of an error so a caller can
    /// log *why* (the counters make that distinction visible across the process).
    ///
    /// `estimated_tokens` is charged only when the action is allowed — a refused
    /// or shadow-intercepted action must not cost execution budget, while still
    /// honoring budget limits so shadow runs observe realistic exhaustion.
    pub fn check(self: *Guard, action: Action, name: []const u8, estimated_tokens: u64) Decision {
        const decision = self.permissions.permits(action, name);
        switch (decision) {
            .denied_not_listed => {
                _ = @atomicRmw(u64, &self.denied_not_listed, .Add, 1, .monotonic);
                return .denied_not_listed;
            },
            .denied_explicitly => {
                _ = @atomicRmw(u64, &self.denied_explicitly, .Add, 1, .monotonic);
                return .denied_explicitly;
            },
            .denied_execute_class => {
                _ = @atomicRmw(u64, &self.denied_execute_class, .Add, 1, .monotonic);
                return .denied_execute_class;
            },
            .denied_budget => {
                _ = @atomicRmw(u64, &self.denied_budget, .Add, 1, .monotonic);
                return .denied_budget;
            },
            .shadow_would_execute => {
                if (estimated_tokens > 0 and self.budget.remainingTokens() < estimated_tokens) {
                    _ = @atomicRmw(u64, &self.denied_budget, .Add, 1, .monotonic);
                    return .denied_budget;
                }
                _ = @atomicRmw(u64, &self.shadow_would_execute, .Add, 1, .monotonic);
                return .shadow_would_execute;
            },
            .allowed => {},
        }

        if (estimated_tokens > 0) {
            if (!self.budget.tryConsume(estimated_tokens)) {
                _ = @atomicRmw(u64, &self.denied_budget, .Add, 1, .monotonic);
                return .denied_budget;
            }
        }
        _ = @atomicRmw(u64, &self.allowed, .Add, 1, .monotonic);
        return .allowed;
    }

    /// Number of permitted `execute` actions intercepted by `.shadow` mode.
    pub fn shadowCount(self: *const Guard) u64 {
        return @atomicLoad(u64, &self.shadow_would_execute, .monotonic);
    }

    /// True when every action would be refused — the policy grants nothing, so the
    /// agent cannot act at all. Callers use it to fail a misconfiguration loudly at
    /// startup instead of discovering it as "the agent does nothing".
    pub fn isInert(self: *const Guard) bool {
        return self.permissions.isInert();
    }

    pub fn stats(self: *Guard) Stats {
        return .{
            .allowed = @atomicLoad(u64, &self.allowed, .monotonic),
            .denied_not_listed = @atomicLoad(u64, &self.denied_not_listed, .monotonic),
            .denied_explicitly = @atomicLoad(u64, &self.denied_explicitly, .monotonic),
            .denied_execute_class = @atomicLoad(u64, &self.denied_execute_class, .monotonic),
            .denied_budget = @atomicLoad(u64, &self.denied_budget, .monotonic),
            .shadow_would_execute = @atomicLoad(u64, &self.shadow_would_execute, .monotonic),
            .tokens_used = self.budget.usedTokens(),
            .tokens_remaining = self.budget.remainingTokens(),
        };
    }

    pub const Stats = struct {
        allowed: u64,
        denied_not_listed: u64,
        denied_explicitly: u64,
        denied_execute_class: u64,
        denied_budget: u64,
        shadow_would_execute: u64 = 0,
        tokens_used: u64,
        tokens_remaining: u64,
    };
};

// ─────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────

test "Guard: an agent with no policy can do nothing" {
    var guard = Guard.init(.{});
    try std.testing.expect(guard.isInert());
    try std.testing.expectEqual(Decision.denied_not_listed, guard.check(.read, "market.quote", 0));
    try std.testing.expectEqual(Decision.denied_not_listed, guard.check(.propose, "order.draft", 0));
    try std.testing.expectEqual(Decision.denied_not_listed, guard.check(.execute, "order.submit", 0));
    try std.testing.expectEqual(@as(u64, 3), guard.stats().denied_not_listed);
    try std.testing.expectEqual(@as(u64, 0), guard.stats().allowed);
}

test "Guard: reading and proposing need listing; executing needs a second switch" {
    var guard = Guard.init(.{
        .allow = &.{ "market.quote", "order.draft", "order.submit" },
    });

    try std.testing.expectEqual(Decision.allowed, guard.check(.read, "market.quote", 0));
    try std.testing.expectEqual(Decision.allowed, guard.check(.propose, "order.draft", 0));
    // Listed, but the policy never said "this agent may execute".
    try std.testing.expectEqual(Decision.denied_execute_class, guard.check(.execute, "order.submit", 0));

    guard.permissions.allow_execute = true;
    try std.testing.expectEqual(Decision.allowed, guard.check(.execute, "order.submit", 0));

    // And deny still wins over the (now execution-capable) allow list.
    guard.permissions.deny = &.{"order.submit"};
    try std.testing.expectEqual(Decision.denied_explicitly, guard.check(.execute, "order.submit", 0));

    const s = guard.stats();
    try std.testing.expectEqual(@as(u64, 3), s.allowed);
    try std.testing.expectEqual(@as(u64, 1), s.denied_execute_class);
    try std.testing.expectEqual(@as(u64, 1), s.denied_explicitly);
}

test "Guard: a refused action costs no budget; an allowed one is charged" {
    var guard = Guard.init(.{ .allow = &.{"market.quote"}, .allow_execute = false });
    guard.budget = budget_mod.Budget.init(100);

    try std.testing.expectEqual(Decision.denied_not_listed, guard.check(.read, "secret.read", 50));
    try std.testing.expectEqual(@as(u64, 0), guard.stats().tokens_used); // refusal is free

    try std.testing.expectEqual(Decision.allowed, guard.check(.read, "market.quote", 60));
    try std.testing.expectEqual(@as(u64, 60), guard.stats().tokens_used);

    // The next allowed action cannot fit: budget denies it, and says so separately.
    try std.testing.expectEqual(Decision.denied_budget, guard.check(.read, "market.quote", 50));
    try std.testing.expectEqual(@as(u64, 1), guard.stats().denied_budget);
    try std.testing.expectEqual(@as(u64, 60), guard.stats().tokens_used); // unchanged by the refusal

    // Within budget it still works, and the accounting is visible.
    try std.testing.expectEqual(Decision.allowed, guard.check(.read, "market.quote", 40));
    try std.testing.expectEqual(@as(u64, 100), guard.stats().tokens_used);
    try std.testing.expectEqual(@as(u64, 0), guard.stats().tokens_remaining);
}

test "Guard: deny shadowing every allow entry is inert and concurrent checks keep exact counts" {
    const shadowed = Guard.init(.{
        .allow = &.{ "a", "b" },
        .deny = &.{ "a", "b" },
    });
    try std.testing.expect(shadowed.isInert());

    var guard = Guard.init(.{ .allow = &.{"market.quote"} });
    const Worker = struct {
        fn run(g: *Guard) void {
            var i: usize = 0;
            while (i < 1000) : (i += 1) {
                _ = g.check(.read, "market.quote", 0);
            }
        }
    };
    const t1 = try std.Thread.spawn(.{}, Worker.run, .{&guard});
    const t2 = try std.Thread.spawn(.{}, Worker.run, .{&guard});
    t1.join();
    t2.join();
    try std.testing.expectEqual(@as(u64, 2000), guard.stats().allowed);
}

test "Guard shadow mode allows read/propose, intercepts execute, and enforces gates" {
    var guard = Guard.init(.{
        .allow = &.{ "market.quote", "order.draft", "order.submit", "order.cancel" },
        .deny = &.{"order.cancel"},
        .allow_execute = true,
        .mode = .shadow,
    });
    guard.budget = budget_mod.Budget.init(100);

    // read and propose still execute normally (and consume budget when charged).
    try std.testing.expectEqual(Decision.allowed, guard.check(.read, "market.quote", 20));
    try std.testing.expectEqual(Decision.allowed, guard.check(.propose, "order.draft", 10));
    try std.testing.expectEqual(@as(u64, 30), guard.stats().tokens_used);

    // Permitted execute is intercepted with shadow_would_execute and does NOT consume execution tokens.
    try std.testing.expectEqual(Decision.shadow_would_execute, guard.check(.execute, "order.submit", 50));
    try std.testing.expectEqual(@as(u64, 1), guard.shadowCount());
    try std.testing.expectEqual(@as(u64, 1), guard.stats().shadow_would_execute);
    try std.testing.expectEqual(@as(u64, 30), guard.stats().tokens_used);

    // Budget exhaustion still denies even in shadow mode.
    try std.testing.expectEqual(Decision.denied_budget, guard.check(.execute, "order.submit", 71));
    try std.testing.expectEqual(@as(u64, 1), guard.stats().denied_budget);
    try std.testing.expectEqual(@as(u64, 1), guard.shadowCount());

    // deny and allow-list gates still bind before shadow interception.
    try std.testing.expectEqual(Decision.denied_explicitly, guard.check(.execute, "order.cancel", 0));
    try std.testing.expectEqual(Decision.denied_not_listed, guard.check(.execute, "unknown.tool", 0));

    // When allow_execute is false, denied_execute_class binds before shadow mode.
    guard.permissions.allow_execute = false;
    try std.testing.expectEqual(Decision.denied_execute_class, guard.check(.execute, "order.submit", 0));
    try std.testing.expectEqual(@as(u64, 1), guard.stats().denied_execute_class);
    try std.testing.expectEqual(@as(u64, 1), guard.shadowCount());
}
