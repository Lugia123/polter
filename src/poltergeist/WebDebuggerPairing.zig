//! Trusted, in-memory adapter for one Web Debugger count lease.
//!
//! The host must serialize calls and supply time from one monotonic clock.
//! Host identities come from the authenticated transport, with a fresh
//! connection ID on each connection. The consent handler supplies the verified
//! document, a fresh increasing page generation, and the checked task, seat,
//! terminal and live CLI session. Recheck that authorization on redeem and read.
//! No transport, browser, MCP or UI entry point is wired here.

const WebDebuggerPairing = @This();

const std = @import("std");
const WebDebugger = @import("WebDebugger.zig");

pub const Ticket = [32]u8;
pub const ticket_ttl_ms: u64 = 15_000;

pub const Host = struct {
    instance: u64,
    connection: u64,
};

pub const Scope = struct {
    host: Host,
    binding: WebDebugger.Binding,
};

const Pending = struct {
    scope: Scope,
    principal: WebDebugger.Principal,
    ticket: Ticket,
    deadline_ms: u64,
};

core: WebDebugger,
last_generation: u64 = 0,
pending: ?Pending = null,
active: ?Scope = null,

pub fn init(allocator: std.mem.Allocator) WebDebuggerPairing {
    return .{ .core = WebDebugger.init(allocator) };
}

pub fn deinit(self: *WebDebuggerPairing) void {
    self.clearPending();
    self.core.deinit();
    self.* = undefined;
}

/// Issue after explicit user consent for this authenticated host and document.
/// Deliver the returned ticket only to that host. A new ticket replaces the
/// pending ticket. The current count remains available until successful redeem.
pub fn issue(
    self: *WebDebuggerPairing,
    io: std.Io,
    host: Host,
    checked: ?WebDebugger.Access,
    now_ms: u64,
) (std.Io.RandomSecureError || error{OutOfMemory})!?Ticket {
    self.expire(now_ms);
    const access = checked orelse return null;
    const binding = access.binding;
    const generation = binding.page.generation;
    if (host.instance == 0 or host.connection == 0 or generation <= self.last_generation or
        binding.page.document == 0 or binding.lease == 0 or access.principal.task == 0 or
        access.principal.terminal == 0 or access.principal.seat.len == 0 or
        access.principal.session.len == 0) return null;

    const deadline_ms = std.math.add(u64, now_ms, ticket_ttl_ms) catch return null;
    const allocator = self.core.allocator;
    var principal = access.principal;
    principal.seat = try allocator.dupe(u8, principal.seat);
    errdefer allocator.free(principal.seat);
    principal.session = try allocator.dupe(u8, principal.session);
    errdefer allocator.free(principal.session);

    var ticket: Ticket = undefined;
    defer std.crypto.secureZero(u8, &ticket);
    try io.randomSecure(&ticket);

    self.clearPending();
    self.pending = .{
        .scope = .{ .host = host, .binding = binding },
        .principal = principal,
        .ticket = ticket,
        .deadline_ms = deadline_ms,
    };
    self.last_generation = generation;
    return ticket;
}

/// Redeem using the actual authenticated sender and freshly checked access.
/// An exact match spends the ticket before attempting to install the lease.
pub fn redeem(
    self: *WebDebuggerPairing,
    host: Host,
    checked: ?WebDebugger.Access,
    ticket: Ticket,
    now_ms: u64,
    duration_ms: u64,
) error{OutOfMemory}!bool {
    self.expire(now_ms);
    const access = checked orelse return false;
    const pending = if (self.pending) |*p| p else return false;
    const scope: Scope = .{ .host = host, .binding = access.binding };
    if (!sameScope(pending.scope, scope) or !samePrincipal(pending.principal, access.principal) or
        !std.crypto.timing_safe.eql(Ticket, pending.ticket, ticket)) return false;

    self.clearPending();
    // Construct the new lease before replacing the current one so a failed
    // grant cannot evict the existing count.
    var replacement = WebDebugger.init(self.core.allocator);
    if (!replacement.connect(scope.binding.page)) return false;
    if (!try replacement.grant(access, now_ms, duration_ms)) return false;
    self.core.deinit();
    self.core = replacement;
    self.active = scope;
    return true;
}

/// The transport supplies the authenticated sender and callback's bound scope.
pub fn publish(self: *WebDebuggerPairing, scope: Scope, now_ms: u64, sequence: u64, count: u64) bool {
    const active = self.active orelse return false;
    if (!sameScope(active, scope)) return false;
    return self.core.publish(scope.binding, now_ms, sequence, count);
}

pub fn read(self: *WebDebuggerPairing, checked: ?WebDebugger.Access, now_ms: u64) WebDebugger.Read {
    self.expire(now_ms);
    return self.core.read(checked, now_ms);
}

/// Cancel the exact consent, including a ticket that has yet to be redeemed.
pub fn revoke(self: *WebDebuggerPairing, scope: Scope) void {
    if (self.pending) |*pending| {
        if (sameScope(pending.scope, scope)) self.clearPending();
    }
    if (self.active) |active| {
        if (!sameScope(active, scope)) return;
        self.core.revoke(scope.binding);
        self.active = null;
    }
}

/// A physical connection closed. Drop its pending consent and live count.
pub fn disconnect(self: *WebDebuggerPairing, host: Host, now_ms: u64) void {
    if (self.pending) |*pending| {
        if (sameHost(pending.scope.host, host)) self.clearPending();
    }
    if (self.active) |active| {
        if (sameHost(active.host, host)) self.core.disconnect(active.binding.page, now_ms);
    }
}

/// Deadline for this connection and grant only. A replaced request cannot
/// acquire the deadline or revoke the authorization of its replacement.
pub fn deadline(self: *const WebDebuggerPairing, scope: Scope) ?u64 {
    if (self.pending) |pending| {
        if (sameScope(pending.scope, scope)) return pending.deadline_ms;
    }
    const active = self.active orelse return null;
    if (!sameScope(active, scope)) return null;
    return self.core.deadline(scope.binding);
}

/// Called on the serialized state owner with time from its monotonic clock.
pub fn expireScope(self: *WebDebuggerPairing, scope: Scope, now_ms: u64) bool {
    const at = self.deadline(scope) orelse return false;
    if (now_ms < at) return false;
    self.revoke(scope);
    return true;
}

pub fn expire(self: *WebDebuggerPairing, now_ms: u64) void {
    if (self.pending) |*pending| {
        if (now_ms >= pending.deadline_ms) self.clearPending();
    }
    self.core.expire(now_ms);
}

fn clearPending(self: *WebDebuggerPairing) void {
    if (self.pending) |*pending| {
        std.crypto.secureZero(u8, &pending.ticket);
        self.core.allocator.free(pending.principal.seat);
        self.core.allocator.free(pending.principal.session);
        self.pending = null;
    }
}

fn sameHost(a: Host, b: Host) bool {
    return a.instance == b.instance and a.connection == b.connection;
}

pub fn sameScope(a: Scope, b: Scope) bool {
    return sameHost(a.host, b.host) and a.binding.page.generation == b.binding.page.generation and
        a.binding.page.document == b.binding.page.document and a.binding.lease == b.binding.lease;
}

fn samePrincipal(a: WebDebugger.Principal, b: WebDebugger.Principal) bool {
    return a.task == b.task and a.terminal == b.terminal and std.mem.eql(u8, a.seat, b.seat) and
        std.mem.eql(u8, a.session, b.session);
}

const test_access: WebDebugger.Access = .{
    .principal = .{ .task = 3922, .seat = "developer", .terminal = 17, .session = "session" },
    .binding = .{ .page = .{ .generation = 1, .document = 12 }, .lease = 1 },
};
const test_host: Host = .{ .instance = 1, .connection = 2 };

test "WebDebuggerPairing redeems once for the exact checked sender and access" {
    const testing = std.testing;
    var pairing = init(testing.allocator);
    defer pairing.deinit();
    const scope: Scope = .{ .host = test_host, .binding = test_access.binding };

    try testing.expect((try pairing.issue(testing.io, test_host, null, 100)) == null);
    const ticket = (try pairing.issue(testing.io, test_host, test_access, 100)).?;
    try testing.expect(!pairing.publish(scope, 100, 1, 7));
    try testing.expect(!try pairing.redeem(test_host, null, ticket, 100, 20));
    try testing.expect(!try pairing.redeem(.{ .instance = 9, .connection = 2 }, test_access, ticket, 100, 20));
    try testing.expect(!try pairing.redeem(.{ .instance = 1, .connection = 9 }, test_access, ticket, 100, 20));

    var wrong_document = test_access;
    wrong_document.binding.page.document += 1;
    try testing.expect(!try pairing.redeem(test_host, wrong_document, ticket, 100, 20));
    var wrong_session = test_access;
    wrong_session.principal.session = "replacement";
    try testing.expect(!try pairing.redeem(test_host, wrong_session, ticket, 100, 20));
    var wrong_ticket = ticket;
    wrong_ticket[0] ^= 1;
    try testing.expect(!try pairing.redeem(test_host, test_access, wrong_ticket, 100, 20));
    try testing.expect(try pairing.redeem(test_host, test_access, ticket, 100, 20));
    try testing.expect(!try pairing.redeem(test_host, test_access, ticket, 101, 20));

    var wrong_sender = scope;
    wrong_sender.host.connection += 1;
    try testing.expect(!pairing.publish(wrong_sender, 101, 1, 99));
    try testing.expect(pairing.publish(scope, 101, 1, 7));
    try testing.expectEqual(WebDebugger.Read{ .count = 7 }, pairing.read(test_access, 101));
    try testing.expect(!pairing.publish(scope, 120, 2, 8));
}

test "WebDebuggerPairing expires tickets and invalidates pending consent on disconnect" {
    const testing = std.testing;
    var pairing = init(testing.allocator);
    defer pairing.deinit();

    const ticket = (try pairing.issue(testing.io, test_host, test_access, 100)).?;
    const ticket_deadline_ms = 100 + ticket_ttl_ms;
    try testing.expect(!try pairing.redeem(test_host, test_access, ticket, ticket_deadline_ms, 20));

    var next = test_access;
    next.binding.page.generation += 1;
    const next_ticket = (try pairing.issue(testing.io, test_host, next, ticket_deadline_ms)).?;
    pairing.disconnect(test_host, ticket_deadline_ms + 1);
    try testing.expect(!try pairing.redeem(test_host, next, next_ticket, ticket_deadline_ms + 1, 20));
}

test "WebDebuggerPairing rejects stale updates and revocations after reconnect" {
    const testing = std.testing;
    var pairing = init(testing.allocator);
    defer pairing.deinit();

    const old: Scope = .{ .host = test_host, .binding = test_access.binding };
    const ticket = (try pairing.issue(testing.io, old.host, test_access, 100)).?;
    try testing.expect(try pairing.redeem(old.host, test_access, ticket, 101, 20));
    try testing.expect(pairing.publish(old, 102, 1, 7));
    pairing.disconnect(old.host, 103);
    try testing.expect(!pairing.publish(old, 103, 2, 8));
    try testing.expectEqual(@as(WebDebugger.Read, .disconnected), pairing.read(test_access, 103));

    var next = test_access;
    next.binding.page.generation += 1;
    const current: Scope = .{
        .host = .{ .instance = old.host.instance, .connection = old.host.connection + 1 },
        .binding = next.binding,
    };
    const next_ticket = (try pairing.issue(testing.io, current.host, next, 104)).?;
    try testing.expect(try pairing.redeem(current.host, next, next_ticket, 105, 20));
    pairing.revoke(old);
    pairing.disconnect(old.host, 106);
    try testing.expect(!pairing.publish(old, 106, 2, 99));
    try testing.expect(pairing.publish(current, 106, 1, 3));
    try testing.expectEqual(WebDebugger.Read{ .count = 3 }, pairing.read(next, 106));
    pairing.revoke(current);
    try testing.expect(!pairing.publish(current, 107, 2, 4));
}

test "3928: idle expiry clears only the matching lease before flow cancellation" {
    const testing = std.testing;
    var pairing = init(testing.allocator);
    defer pairing.deinit();
    const host: Host = .{ .instance = 1, .connection = 1 };
    const scope: Scope = .{ .host = host, .binding = test_access.binding };
    const ticket = (try pairing.issue(testing.io, host, test_access, 100)).?;
    try testing.expect(try pairing.redeem(host, test_access, ticket, 110, WebDebugger.max_lease_ms));
    const deadline_ms = 110 + WebDebugger.max_lease_ms;
    try testing.expectEqual(@as(?u64, deadline_ms), pairing.deadline(scope));
    try testing.expect(!pairing.expireScope(scope, 111));

    var replacement = test_access;
    replacement.binding.page.generation += 1;
    const new_host: Host = .{ .instance = 1, .connection = 2 };
    const new_scope: Scope = .{ .host = new_host, .binding = replacement.binding };
    const new_ticket = (try pairing.issue(testing.io, new_host, replacement, 112)).?;
    try testing.expect(try pairing.redeem(new_host, replacement, new_ticket, 113, WebDebugger.max_lease_ms));
    try testing.expect(!pairing.expireScope(scope, deadline_ms));
    try testing.expectEqual(WebDebugger.Read{ .count = 0 }, pairing.read(replacement, deadline_ms));

    try testing.expect(pairing.expireScope(new_scope, 113 + WebDebugger.max_lease_ms));
    try testing.expectEqual(@as(WebDebugger.Read, .unauthorized), pairing.read(replacement, 113 + WebDebugger.max_lease_ms));
    try testing.expect(!pairing.expireScope(new_scope, 113 + WebDebugger.max_lease_ms));
}
