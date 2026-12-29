//! A single-use plan for a synchronous native managed-tab action. The
//! owning App stores it only while the action is on its main-thread stack.
//! IDs are process-wide and never reused. Only core constructs plans.

const ManagedCliTab = @This();
const std = @import("std");
const Bus = @import("Bus.zig");
const ListenerId = @import("Server.zig").ListenerId;
const LaunchKey = @import("WebDebuggerLaunch.zig").Key;

pub const Id = enum(u64) { _ };

/// Only installed during the synchronous host finish action. A correct
/// attempt consumes the gate even if subsequent scope checks fail.
pub const Confirmation = struct {
    plan_id: Id,
    key: LaunchKey,
    status: enum { waiting, rejected, accepted } = .waiting,

    pub fn claim(self: *Confirmation, id: Id, key: LaunchKey) bool {
        if (self.status != .waiting or self.plan_id != id or !self.key.eql(key)) return false;
        self.status = .rejected;
        return true;
    }
};

/// Main owns plan_id. Workers publish completion after their last use of
/// the Surface. Swift keeps the exact handle alive through state 2.
pub const Rollback = struct {
    plan_id: u64 = 0,
    requested: std.atomic.Value(bool) = .init(false),
    start: std.Io.Event = .unset,
    committed: std.atomic.Value(bool) = .init(false),
    closing: std.atomic.Value(bool) = .init(false),
    spawn_boundary: @import("../Command.zig").SpawnBoundary = .{},
    renderer_stop: std.atomic.Value(bool) = .init(false),
    io_done: std.atomic.Value(bool) = .init(false),
    renderer_done: std.atomic.Value(bool) = .init(false),

    pub fn commit(self: *Rollback, io: std.Io) void {
        self.committed.store(true, .release);
        self.start.set(io);
    }

    pub fn close(self: *Rollback) void {
        self.spawn_boundary.close();
        self.closing.store(true, .release);
    }

    pub fn cancel(self: *Rollback, io: std.Io) void {
        self.close();
        self.requested.store(true, .release);
        self.start.set(io);
    }

    pub fn waitForCommit(self: *Rollback, io: std.Io) bool {
        self.start.waitUncancelable(io);
        return self.committed.load(.acquire) and !self.closing.load(.acquire);
    }

    pub fn state(self: *const Rollback, plan_id: u64) u8 {
        // The accepted path can own a real child and never publishes a
        // provisional rollback acknowledgment.
        if (plan_id == 0 or self.plan_id != plan_id or self.committed.load(.acquire) or
            !self.requested.load(.acquire)) return 0;
        if (self.io_done.load(.acquire) and self.renderer_done.load(.acquire)) return 2;
        return 1;
    }
};
/// A separate stop check for an already committed worker. The owner keeps
/// this completion alive until its one and only loop invocation ends.
pub const StopPoll = struct {
    const xev = @import("../global.zig").xev;

    timer: xev.Timer,
    completion: xev.Completion = .{},
    requested: *const std.atomic.Value(bool),
    tick: ?struct { userdata: *anyopaque, callback: *const fn (*anyopaque) void } = null,

    pub fn init(requested: *const std.atomic.Value(bool)) !StopPoll {
        return .{ .timer = try xev.Timer.init(), .requested = requested };
    }

    pub fn arm(self: *StopPoll, loop: *xev.Loop) void {
        self.timer.run(loop, &self.completion, 100, StopPoll, self, check);
    }

    fn check(
        self: ?*StopPoll,
        loop: *xev.Loop,
        _: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        const poll = self orelse return .disarm;
        result catch {
            loop.stop();
            return .disarm;
        };
        if (poll.requested.load(.acquire)) {
            loop.stop();
        } else {
            if (poll.tick) |tick| tick.callback(tick.userdata);
            poll.arm(loop);
        }
        return .disarm;
    }
};

pub const Claim = struct {
    listener_id: ListenerId,
    argv: []const [:0]const u8,
    cwd: [:0]const u8,
};

const State = union(enum) {
    offered,
    claimed,
    failed,
    created: LaunchKey,
};

id: Id,
source: Bus.Id,
deadline_ms: u64,
arena: std.heap.ArenaAllocator,
data: Claim,
state: State = .offered,

var next_id: std.atomic.Value(u64) = .init(1);

fn allocateId() error{ManagedTabIdExhausted}!Id {
    var candidate = next_id.load(.monotonic);
    while (candidate != 0) {
        if (next_id.cmpxchgWeak(candidate, candidate +% 1, .monotonic, .monotonic)) |actual| {
            candidate = actual;
        } else return @enumFromInt(candidate);
    }
    return error.ManagedTabIdExhausted;
}

pub fn init(
    alloc: std.mem.Allocator,
    listener_id: ListenerId,
    source: Bus.Id,
    deadline_ms: u64,
    argv: []const [:0]const u8,
    cwd: []const u8,
) !ManagedCliTab {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const own = arena.allocator();
    const args = try own.alloc([:0]const u8, argv.len);
    for (argv, args) |arg, *dest| dest.* = try own.dupeZ(u8, arg);
    const directory = try own.dupeZ(u8, cwd);
    return .{
        .id = try allocateId(),
        .source = source,
        .deadline_ms = deadline_ms,
        .arena = arena,
        .data = .{ .listener_id = listener_id, .argv = args, .cwd = directory },
    };
}

pub fn deinit(self: *ManagedCliTab) void {
    self.arena.deinit();
    self.* = undefined;
}

fn matches(self: *const ManagedCliTab, id: Id, listener_id: ?ListenerId, now_ms: u64) bool {
    return self.id == id and self.data.listener_id == listener_id and now_ms < self.deadline_ms;
}

/// Borrowed argv and cwd remain valid only within the synchronous action.
/// No failed or completed claim can be tried a second time.
pub fn claim(self: *ManagedCliTab, id: Id, listener_id: ?ListenerId, now_ms: u64) ?Claim {
    if (self.state != .offered or self.id != id) return null;
    self.state = .failed;
    if (!self.matches(id, listener_id, now_ms)) return null;
    self.state = .claimed;
    return self.data;
}

pub fn claimedListener(self: *const ManagedCliTab) ?ListenerId {
    return if (self.state == .claimed) self.data.listener_id else null;
}

pub fn canStart(self: *const ManagedCliTab, listener_id: ListenerId, now_ms: u64, source_present: bool) bool {
    return self.state == .claimed and source_present and self.matches(self.id, listener_id, now_ms);
}

pub fn canCommit(self: *const ManagedCliTab, listener_id: ?ListenerId, now_ms: u64, source_present: bool, actual: ?LaunchKey) bool {
    const recorded = self.receipt() orelse return false;
    const key = actual orelse return false;
    return source_present and self.matches(self.id, listener_id, now_ms) and recorded.eql(key);
}

/// Only the successful claimant calls this when actual creation failed.
pub fn fail(self: *ManagedCliTab, id: Id) void {
    if (self.id == id and self.state == .claimed) self.state = .failed;
}

/// Receipt records ownership even if the time or listener changed during
/// construction. canCommit checks live scope and failure uses this receipt.
pub fn recordSurface(self: *ManagedCliTab, id: Id, key: LaunchKey) bool {
    if (self.state != .claimed or self.id != id) return false;
    self.state = .failed;
    const surface_id = key.terminal_id;
    if (key.listener_id != self.data.listener_id or surface_id == 0 or
        surface_id == Bus.not_a_terminal or surface_id == self.source) return false;
    self.state = .{ .created = key };
    return true;
}

pub fn receipt(self: *const ManagedCliTab) ?LaunchKey {
    return switch (self.state) {
        .created => |key| key,
        else => null,
    };
}

test "3928: managed tab claim is single-use and only creation records a receipt" {
    const t = std.testing;
    const listener_id: ListenerId = @enumFromInt(1);
    var plan = try init(t.allocator, listener_id, 42, 100, &.{ "/cli", "one arg" }, "/work");
    defer plan.deinit();
    try t.expect(!plan.recordSurface(plan.id, testKey(listener_id, 43)));
    const options = plan.claim(plan.id, listener_id, 1).?;
    try t.expectEqualStrings("/work", options.cwd);
    try t.expectEqualStrings("one arg", options.argv[1]);
    try t.expect(plan.claim(plan.id, listener_id, 1) == null);
    try t.expect(plan.receipt() == null);
    try t.expect(plan.recordSurface(plan.id, testKey(listener_id, 43)));
    try t.expect(plan.receipt().?.eql(testKey(listener_id, 43)));
    try t.expect(!plan.recordSurface(plan.id, testKey(listener_id, 44)));
    try t.expect(plan.receipt().?.eql(testKey(listener_id, 43)));
}

test "3928: managed tab rejects another plan, a stale listener, expiry and failed creation" {
    const t = std.testing;
    const listener_id: ListenerId = @enumFromInt(1);
    const other_listener: ListenerId = @enumFromInt(2);
    var plan = try init(t.allocator, listener_id, 42, 100, &.{"/cli"}, "/work");
    defer plan.deinit();
    var other = try init(t.allocator, listener_id, 42, 100, &.{"/cli"}, "/work");
    defer other.deinit();
    try t.expect(other.claim(plan.id, listener_id, 1) == null);
    try t.expect(plan.claim(plan.id, other_listener, 1) == null);
    try t.expect(plan.claim(plan.id, listener_id, 1) == null);
    try t.expect(other.claim(other.id, listener_id, 99) != null);
    const late_key = testKey(listener_id, 43);
    try t.expect(other.recordSurface(other.id, late_key));
    try t.expect(!other.canCommit(listener_id, 100, true, late_key));
    try t.expect(other.receipt().?.eql(late_key));

    var expired = try init(t.allocator, listener_id, 42, 100, &.{"/cli"}, "/work");
    defer expired.deinit();
    try t.expect(expired.claim(expired.id, listener_id, 100) == null);
    try t.expect(expired.claim(expired.id, listener_id, 99) == null);

    var failed = try init(t.allocator, listener_id, 42, 100, &.{"/cli"}, "/work");
    defer failed.deinit();
    try t.expect(failed.claim(failed.id, listener_id, 1) != null);
    failed.fail(failed.id);
    try t.expect(failed.claim(failed.id, listener_id, 2) == null);
    try t.expect(!failed.recordSurface(failed.id, testKey(listener_id, 43)));
}

fn testKey(listener_id: ListenerId, terminal_id: Bus.Id) LaunchKey {
    return .{ .listener_id = listener_id, .terminal_id = terminal_id, .launch_id = @enumFromInt(1) };
}

test "3928: managed tab revalidates scope and retains exact rollback receipt" {
    const t = std.testing;
    const listener_id: ListenerId = @enumFromInt(1);
    const next_listener: ListenerId = @enumFromInt(2);
    var plan = try init(t.allocator, listener_id, 42, 100, &.{"/cli"}, "/work");
    defer plan.deinit();
    try t.expect(plan.claim(plan.id, listener_id, 1) != null);
    try t.expect(!plan.canStart(listener_id, 2, false));
    try t.expect(!plan.canStart(next_listener, 2, true));
    try t.expect(!plan.canStart(listener_id, 100, true));
    try t.expect(plan.canStart(listener_id, 2, true));
    const key = testKey(listener_id, 43);
    try t.expect(plan.recordSurface(plan.id, key));
    try t.expect(plan.canCommit(listener_id, 99, true, key));
    try t.expect(!plan.canCommit(listener_id, 99, false, key));
    try t.expect(!plan.canCommit(next_listener, 99, true, key));
    try t.expect(!plan.canCommit(listener_id, 100, true, key));
    try t.expect(!plan.canCommit(listener_id, 99, true, null));
    var replacement = key;
    replacement.launch_id = @enumFromInt(2);
    try t.expect(!plan.canCommit(listener_id, 99, true, replacement));
    try t.expect(plan.receipt().?.eql(key));
}

test "3928: refused managed rollback remains observable until both workers drain" {
    const t = std.testing;
    var rollback: Rollback = .{ .plan_id = 42 };
    try t.expectEqual(@as(u8, 0), rollback.state(42));
    rollback.requested.store(true, .release);
    try t.expectEqual(@as(u8, 0), rollback.state(43));
    try t.expectEqual(@as(u8, 1), rollback.state(42));
    rollback.io_done.store(true, .release);
    try t.expectEqual(@as(u8, 1), rollback.state(42));
    rollback.renderer_done.store(true, .release);
    try t.expectEqual(@as(u8, 2), rollback.state(42));
}

test "3928: managed rollback opens the worker gate without permitting startup" {
    const t = std.testing;
    var rolled_back: Rollback = .{ .plan_id = 42 };
    rolled_back.cancel(t.io);
    try t.expect(!rolled_back.waitForCommit(t.io));
    try t.expect(!rolled_back.waitForCommit(t.io));
    try t.expectEqual(@as(u8, 1), rolled_back.state(42));

    var accepted: Rollback = .{ .plan_id = 43 };
    accepted.commit(t.io);
    try t.expect(accepted.waitForCommit(t.io));
    try t.expectEqual(@as(u8, 0), accepted.state(43));
}

test "3928: managed confirmation rejects a substituted receipt and consumes a failed matching call" {
    const t = std.testing;
    const listener: ListenerId = @enumFromInt(1);
    const key = testKey(listener, 42);
    const plan: Id = @enumFromInt(7);
    var gate: Confirmation = .{ .plan_id = plan, .key = key };
    var replacement = key;
    replacement.launch_id = @enumFromInt(2);
    try t.expect(!gate.claim(plan, replacement));
    try t.expect(!gate.claim(@enumFromInt(8), key));
    try t.expect(gate.claim(plan, key));
    try t.expect(gate.status == .rejected);
    try t.expect(!gate.claim(plan, key));
}
