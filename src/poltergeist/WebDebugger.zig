//! In-memory, single-page Web Debugger error count.
//!
//! Serialize calls and pass milliseconds from one monotonic clock. The trusted
//! caller checks the open task, successful dispatch, current terminal and live
//! CLI session on every grant and read. Browser consent, page eligibility and
//! the authenticated host connection are also checked at the calling boundary.
//! Only opaque identifiers and an aggregate count cross this interface.
const WebDebugger = @This();

const std = @import("std");
const Tasks = @import("Tasks.zig");

/// The implicit task owner has no named squad seat. Encode it outside the
/// set of native seat labels for count-lease identity.
pub const owner_seat = "\x00";

pub const max_lease_ms: u64 = 60_000;

pub const Principal = struct {
    task: Tasks.TaskId,
    seat: []const u8,
    terminal: Tasks.Id,
    session: []const u8,

    fn valid(self: Principal) bool {
        return self.task != 0 and self.seat.len != 0 and
            self.terminal != Tasks.nobody and self.session.len != 0;
    }

    fn eql(self: Principal, other: Principal) bool {
        return self.task == other.task and self.terminal == other.terminal and
            std.mem.eql(u8, self.seat, other.seat) and
            std.mem.eql(u8, self.session, other.session);
    }
};

/// The caller assigns a strictly increasing generation to each binding,
/// including when a new document is bound on the same physical connection.
pub const Page = struct {
    generation: u64,
    document: u64,

    fn eql(self: Page, other: Page) bool {
        return self.generation == other.generation and self.document == other.document;
    }
};

pub const Access = struct {
    principal: Principal,
    binding: Binding,
};

/// Issued by the trusted consent handler. Lease numbers increase within a page
/// generation. Include the binding in every callback, even delayed callbacks.
pub const Binding = struct {
    page: Page,
    lease: u64,
};

pub const Read = union(enum) {
    unauthorized,
    disconnected,
    count: u64,
};

const Lease = struct {
    principal: Principal,
    deadline_ms: u64,
};

const Live = struct {
    sequence: u64 = 0,
    count: u64 = 0,
};

allocator: std.mem.Allocator,
page: Page = .{ .generation = 0, .document = 0 },
last_lease: u64 = 0,
lease: ?Lease = null,
live: ?Live = null,

pub fn init(allocator: std.mem.Allocator) WebDebugger {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *WebDebugger) void {
    self.clearLease();
    self.* = undefined;
}

/// Called after the host and document have been verified. A new binding drops
/// any previous consent and count. Replaying a connection cannot reopen it.
pub fn connect(self: *WebDebugger, page: Page) bool {
    if (page.generation <= self.page.generation or page.document == 0) return false;
    self.clearLease();
    self.page = page;
    self.last_lease = 0;
    self.live = .{};
    return true;
}

/// A null context means the task/dispatch/session check failed. A grant always
/// requires fresh browser consent. Both identity strings are copied.
pub fn grant(self: *WebDebugger, checked: ?Access, now_ms: u64, duration_ms: u64) error{OutOfMemory}!bool {
    self.expire(now_ms);
    const access = checked orelse return false;
    const binding = access.binding;
    if (!access.principal.valid() or !self.page.eql(binding.page) or self.live == null or
        self.lease != null or binding.lease <= self.last_lease or
        duration_ms == 0 or duration_ms > max_lease_ms) return false;
    const deadline_ms = std.math.add(u64, now_ms, duration_ms) catch return false;

    var principal = access.principal;
    principal.seat = try self.allocator.dupe(u8, principal.seat);
    errdefer self.allocator.free(principal.seat);
    principal.session = try self.allocator.dupe(u8, principal.session);
    self.last_lease = binding.lease;
    self.lease = .{ .principal = principal, .deadline_ms = deadline_ms };
    self.live = .{};
    return true;
}

/// Cumulative count for this consent. Strictly increasing sequence numbers
/// reject reordered reports, including reports with an unchanged count.
pub fn publish(self: *WebDebugger, binding: Binding, now_ms: u64, sequence: u64, count: u64) bool {
    self.expire(now_ms);
    if (!self.matches(binding) or self.lease == null) return false;
    const live = if (self.live) |*current| current else return false;
    if (sequence <= live.sequence or count < live.count) return false;
    live.* = .{ .sequence = sequence, .count = count };
    return true;
}

pub fn read(self: *WebDebugger, checked: ?Access, now_ms: u64) Read {
    self.expire(now_ms);
    const access = checked orelse return .unauthorized;
    const lease = self.lease orelse return .unauthorized;
    if (!self.matches(access.binding) or !lease.principal.eql(access.principal)) return .unauthorized;
    const live = self.live orelse return .disconnected;
    return .{ .count = live.count };
}

/// Consent-scoped revocation. A delayed stop cannot clear another lease.
pub fn revoke(self: *WebDebugger, binding: Binding) void {
    if (self.matches(binding)) self.clearLease();
}

/// Clear the count immediately. The bound principal can learn that the host
/// disconnected until the old deadline or an explicit revocation.
pub fn disconnect(self: *WebDebugger, page: Page, now_ms: u64) void {
    self.expire(now_ms);
    if (self.page.eql(page)) self.live = null;
}

/// Monotonic deadline of the exact grant, even if the page has disconnected.
pub fn deadline(self: *const WebDebugger, binding: Binding) ?u64 {
    if (!self.matches(binding)) return null;
    const lease = self.lease orelse return null;
    return lease.deadline_ms;
}

/// The owner may call this on a timer so idle expiration also clears state.
pub fn expire(self: *WebDebugger, now_ms: u64) void {
    if (self.lease) |lease| {
        if (now_ms >= lease.deadline_ms) self.clearLease();
    }
}

fn matches(self: *const WebDebugger, binding: Binding) bool {
    return self.page.eql(binding.page) and self.last_lease == binding.lease;
}

fn clearLease(self: *WebDebugger) void {
    if (self.lease) |lease| {
        self.allocator.free(lease.principal.seat);
        self.allocator.free(lease.principal.session);
        self.lease = null;
    }
    if (self.live != null) self.live = .{};
}

const test_access: Access = .{
    .principal = .{ .task = 3919, .seat = "worker", .terminal = 17, .session = "test-session" },
    .binding = .{ .page = .{ .generation = 1, .document = 12 }, .lease = 1 },
};

test "WebDebugger requires the currently dispatched identity and exact page and lease" {
    const testing = std.testing;
    var debugger = init(testing.allocator);
    defer debugger.deinit();
    try testing.expect(debugger.connect(test_access.binding.page));
    try testing.expect(!try debugger.grant(null, 100, 20));
    var invalid = test_access;
    invalid.principal.session = "";
    try testing.expect(!try debugger.grant(invalid, 100, 20));
    try testing.expect(try debugger.grant(test_access, 100, 20));
    try testing.expectEqual(Read{ .count = 0 }, debugger.read(test_access, 100));
    try testing.expectEqual(@as(Read, .unauthorized), debugger.read(null, 100));

    var wrong_task = test_access;
    wrong_task.principal.task += 1;
    var wrong_seat = test_access;
    wrong_seat.principal.seat = "other";
    var wrong_terminal = test_access;
    wrong_terminal.principal.terminal += 1;
    var wrong_session = test_access;
    wrong_session.principal.session = "replacement-session";
    var wrong_document = test_access;
    wrong_document.binding.page.document += 1;
    var wrong_generation = test_access;
    wrong_generation.binding.page.generation += 1;
    var wrong_lease = test_access;
    wrong_lease.binding.lease += 1;
    for ([_]Access{ wrong_task, wrong_seat, wrong_terminal, wrong_session, wrong_document, wrong_generation, wrong_lease }) |access| {
        try testing.expectEqual(@as(Read, .unauthorized), debugger.read(access, 101));
    }
}

test "WebDebugger count is monotonic and expiry rejects reads and late reports" {
    const testing = std.testing;
    var debugger = init(testing.allocator);
    defer debugger.deinit();
    const binding = test_access.binding;
    try testing.expect(debugger.connect(binding.page));
    try testing.expect(!try debugger.grant(test_access, 100, 0));
    try testing.expect(!try debugger.grant(test_access, 100, max_lease_ms + 1));
    try testing.expect(!try debugger.grant(test_access, std.math.maxInt(u64), 1));
    try testing.expect(try debugger.grant(test_access, 100, 20));
    try testing.expect(debugger.publish(binding, 102, 2, 4));
    try testing.expect(!debugger.publish(binding, 103, 1, 99));
    try testing.expect(!debugger.publish(binding, 104, 2, 99));
    try testing.expect(!debugger.publish(binding, 105, 3, 3));
    try testing.expect(debugger.publish(binding, 106, 3, 4));
    try testing.expectEqual(Read{ .count = 4 }, debugger.read(test_access, 119));
    try testing.expectEqual(@as(Read, .unauthorized), debugger.read(test_access, 120));
    try testing.expect(!debugger.publish(binding, 120, 4, 5));
    try testing.expect(!try debugger.grant(test_access, 120, 20));
}

test "WebDebugger revocation, disconnect and rebinding reject callbacks from older consent" {
    const testing = std.testing;
    var debugger = init(testing.allocator);
    defer debugger.deinit();
    const binding = test_access.binding;
    try testing.expect(debugger.connect(binding.page));
    try testing.expect(try debugger.grant(test_access, 100, 20));
    debugger.revoke(binding);
    try testing.expectEqual(@as(Read, .unauthorized), debugger.read(test_access, 101));
    try testing.expect(!debugger.publish(binding, 101, 1, 99));
    try testing.expect(!try debugger.grant(test_access, 101, 20));

    var replacement = test_access;
    replacement.binding.lease += 1;
    try testing.expect(try debugger.grant(replacement, 102, 20));
    debugger.revoke(binding);
    try testing.expect(!debugger.publish(binding, 103, 1, 99));
    try testing.expect(debugger.publish(replacement.binding, 103, 1, 5));
    debugger.disconnect(binding.page, 104);
    try testing.expectEqual(@as(Read, .disconnected), debugger.read(replacement, 104));
    try testing.expectEqual(@as(Read, .unauthorized), debugger.read(test_access, 104));
    try testing.expect(!debugger.publish(replacement.binding, 104, 2, 6));
    try testing.expect(!debugger.connect(binding.page));
    debugger.revoke(replacement.binding);
    try testing.expectEqual(@as(Read, .unauthorized), debugger.read(replacement, 104));

    var next = replacement;
    next.binding.page.generation += 1;
    next.binding.page.document += 1;
    next.binding.lease = 1;
    try testing.expect(debugger.connect(next.binding.page));
    try testing.expect(try debugger.grant(next, 105, 20));
    debugger.disconnect(binding.page, 106);
    try testing.expectEqual(@as(Read, .unauthorized), debugger.read(replacement, 106));
    try testing.expect(!debugger.publish(replacement.binding, 106, 3, 10));
    try testing.expectEqual(Read{ .count = 0 }, debugger.read(next, 106));
}
