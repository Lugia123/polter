//! The thread that reads the machine every `period_ms` and splits it by
//! pane (task 1993, #1985): `procscan` then `ledger`, off the app thread.
//!
//! The app hands it the panes (`setPanes`) and takes what it found
//! (`take`), both under the mutex; `fire` says a reading is ready, and the
//! app picks it up on its next tick -- the same shape as `ControlWake`.
//! Nothing here judges anything: what a reading means is the app's.

const ResourceSampler = @This();

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const procscan = @import("procscan.zig");
const ledger = @import("ledger.zig");

/// How often the machine is read.
pub const period_ms: u64 = 2_000;

io: Io,
/// Used from the thread: must be safe to share.
alloc: Allocator,
fire: *const fn (ctx: *anyopaque) void,
ctx: *anyopaque,

mutex: Io.Mutex = .init,
panes: []ledger.Pane = &.{},
all_panes: []ledger.Pane = &.{},
pane_epoch: u64 = 0,
result: ?Reading = null,
stopping: bool = false,
generation: std.atomic.Value(u32) = .init(0),
thread: ?std.Thread = null,

/// How many readings were taken, for the test.
readings: std.atomic.Value(u64) = .init(0),

pub fn start(self: *ResourceSampler) std.Thread.SpawnError!void {
    self.thread = try std.Thread.spawn(.{}, main, .{self});
}

pub fn stop(self: *ResourceSampler) void {
    if (self.thread) |t| {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.mutex.unlock(self.io);
        _ = self.generation.fetchAdd(1, .release);
        self.io.futexWake(u32, &self.generation.raw, 1);
        t.join();
        self.thread = null;
    }
    self.alloc.free(self.panes);
    self.panes = &.{};
    self.alloc.free(self.all_panes);
    self.all_panes = &.{};
    if (self.result) |r| {
        self.alloc.free(r.usage);
        self.alloc.free(r.procs);
        self.alloc.free(r.all_panes);
    }
    self.result = null;
}

/// The panes the next reading is split by. Copied.
pub fn setPanes(self: *ResourceSampler, panes: []const ledger.Pane, all_panes: []const ledger.Pane, epoch: u64) Allocator.Error!void {
    const copy = try self.alloc.dupe(ledger.Pane, panes);
    errdefer self.alloc.free(copy);
    const all = try self.alloc.dupe(ledger.Pane, all_panes);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.alloc.free(self.panes);
    self.panes = copy;
    self.alloc.free(self.all_panes);
    self.all_panes = all;
    self.pane_epoch = epoch;
}

/// One reading: each pane's totals, and the process table they came from.
///
/// **Both, from the same scan.** The overall reading (task 2149) needs the
/// processes themselves -- which of them is an embedded chat and which an
/// MCP sidecar is a question about arguments, not about sums -- and a second
/// `procscan.scan` for it would be a second reading of a machine that had
/// moved on, two seconds' worth of disagreement between two pages of the
/// same thing.
pub const Reading = struct {
    usage: []ledger.Usage,
    /// The whole process table, as it was read.
    procs: []procscan.Proc,
    // The exact pane list for this scan, including chats, and its
    // App-owned lifecycle epoch. Neither is inferred at consumption.
    all_panes: []ledger.Pane,
    pane_epoch: u64,

    pub fn deinit(self: Reading, alloc: Allocator) void {
        alloc.free(self.usage);
        alloc.free(self.procs);
        alloc.free(self.all_panes);
    }
};

/// The latest reading, if one came since the last take. The caller owns it
/// and frees all its owned slices with Reading.deinit.
pub fn take(self: *ResourceSampler) ?Reading {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const r = self.result;
    self.result = null;
    return r;
}

fn main(self: *ResourceSampler) void {
    while (true) {
        const seen = self.generation.load(.acquire);
        self.mutex.lockUncancelable(self.io);
        const stopping = self.stopping;
        self.mutex.unlock(self.io);
        if (stopping) return;

        self.read() catch {};

        const deadline: Io.Clock.Timestamp = .fromNow(self.io, .{ .raw = .fromMilliseconds(period_ms), .clock = .awake });
        self.io.futexWaitTimeout(u32, &self.generation.raw, seen, .{ .deadline = deadline }) catch {};
    }
}

const PaneSnapshot = struct {
    panes: []ledger.Pane,
    all_panes: []ledger.Pane,
    epoch: u64,
};

fn snapshot(self: *ResourceSampler) Allocator.Error!PaneSnapshot {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const panes = try self.alloc.dupe(ledger.Pane, self.panes);
    errdefer self.alloc.free(panes);
    return .{
        .panes = panes,
        .all_panes = try self.alloc.dupe(ledger.Pane, self.all_panes),
        .epoch = self.pane_epoch,
    };
}

fn read(self: *ResourceSampler) Allocator.Error!void {
    const snap = try self.snapshot();
    defer self.alloc.free(snap.panes);
    errdefer self.alloc.free(snap.all_panes);

    // No panes: no reading, but still a turn of the app's, which hands the
    // panes over -- the first reading of a session starts with none.
    const procs = if (snap.all_panes.len == 0) try self.alloc.alloc(procscan.Proc, 0) else try procscan.scan(self.alloc);
    errdefer self.alloc.free(procs);
    try self.finishReading(snap, procs);
}

// Both the real scanner and the synthetic fixture hand over ownership of
// the process table and all-pane snapshot only on success.
fn finishReading(self: *ResourceSampler, snap: PaneSnapshot, procs: []procscan.Proc) Allocator.Error!void {
    const usage = try ledger.account(self.alloc, procs, snap.panes);
    self.publish(.{ .usage = usage, .procs = procs, .all_panes = snap.all_panes, .pane_epoch = snap.epoch });
}

fn publish(self: *ResourceSampler, reading: Reading) void {
    self.mutex.lockUncancelable(self.io);
    if (self.result) |old| old.deinit(self.alloc);
    self.result = reading;
    self.mutex.unlock(self.io);
    _ = self.readings.fetchAdd(1, .monotonic);
    self.fire(self.ctx);
}

test "1993: the sampler reads this process's tree and says so" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const testing = std.testing;
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const Count = struct {
        n: std.atomic.Value(u32) = .init(0),
        fn fire(ctx: *anyopaque) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            _ = c.n.fetchAdd(1, .release);
        }
    };
    var c: Count = .{};
    var s: ResourceSampler = .{ .io = threaded.io(), .alloc = testing.allocator, .fire = Count.fire, .ctx = &c };
    // This test binary as a pane of its own: its own pid is the root.
    const panes: []const ledger.Pane = &.{.{ .id = 0x1993, .root = @intCast(std.c.getpid()), .tty = null }};
    try s.setPanes(panes, panes, 1);
    try s.start();
    defer s.stop();
    var waited: u32 = 0;
    while (c.n.load(.acquire) == 0 and waited < 5_000) : (waited += 10) try Io.sleep(threaded.io(), .fromMilliseconds(10), .awake);
    const got = s.take() orelse return error.NoReading;
    defer got.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 0x1993), got.usage[0].id);
    try testing.expect(got.usage[0].procs >= 1);
    try testing.expect(got.usage[0].mem > 1 << 20);
    // The table the totals came from travels with them (task 2149): this
    // process is in it.
    const me: u32 = @intCast(std.c.getpid());
    const mine = for (got.procs) |p| {
        if (p.pid == me) break p;
    } else return error.NotFound;
    try testing.expect(mine.footprint > 1 << 20);
}

test "3572: sampler publication carries the exact in-flight epoch and both pane lists" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const Fire = struct {
        fn call(_: *anyopaque) void {}
    };
    var dummy: u8 = 0;
    var s: ResourceSampler = .{ .io = testing.io, .alloc = alloc, .fire = Fire.call, .ctx = &dummy };
    defer s.stop();

    const old = [_]ledger.Pane{
        .{ .id = 1, .root = 100, .tty = null },
        .{ .id = 2, .root = 200, .tty = null },
    };
    try s.setPanes(old[0..1], &old, 1);
    {
        const snap = try s.snapshot();
        defer alloc.free(snap.panes);
        errdefer alloc.free(snap.all_panes);
        // App replaces the published lists twice, close then undo, before
        // this scan is finished. Neither replacement belongs to its result.
        try s.setPanes(&.{}, old[1..], 2);
        var restored = old;
        restored[0].root = 300;
        restored[1].root = 400;
        try s.setPanes(restored[0..1], &restored, 3);
        const procs = try alloc.dupe(procscan.Proc, &.{.{
            .pid = 100,
            .ppid = 0,
            .tdev = procscan.no_tty,
            .footprint = 1024,
            .comm = @splat(0),
            .comm_len = 0,
        }});
        errdefer alloc.free(procs);
        try s.finishReading(snap, procs);
    }
    const got = s.take() orelse return error.NoReading;
    // After successful publication the reading owns these allocations.
    defer got.deinit(alloc);
    try testing.expectEqual(@as(u64, 1), got.pane_epoch);
    try testing.expectEqual(@as(usize, 2), got.all_panes.len);
    try testing.expectEqual(@as(u64, 2), got.all_panes[1].id);
    try testing.expectEqual(@as(u32, 200), got.all_panes[1].root);
    try testing.expectEqual(@as(usize, 1), got.usage.len);
    try testing.expectEqual(@as(u64, 1024), got.usage[0].mem);
}
