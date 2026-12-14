//! A CVDisplayLink that is only ever started, stopped, or re-targeted
//! from the main thread.
//!
//! ## Why start and stop must happen on the main thread
//!
//! CoreVideo's `CVDisplayLinkStop` clears the link's running flag and
//! then waits, once and unconditionally, for the link's IO thread to
//! notice and exit. While it waits, the link's mutex is released. If any
//! thread calls `CVDisplayLinkStart` during that wait, the flag is set
//! again and a second IO thread is created. The first IO thread wakes up,
//! sees the flag set, and keeps running. Nothing ever signals the waiting
//! `CVDisplayLinkStop`, so it blocks forever.
//!
//! CoreVideo itself performs exactly this stop and start sequence, on the
//! main thread, inside its display reconfiguration callback. That fires
//! whenever the display the link is bound to changes mode, which happens
//! on display sleep and wake, resolution changes, and hotplug.
//! `CVDisplayLinkSetCurrentCGDisplay` performs the same sequence. None of
//! these calls take a lock that protects against each other.
//!
//! So a start or stop issued from the render thread can collide with
//! CoreVideo's own, and whichever side loses is stuck in
//! `CVDisplayLinkStop` forever. In Ghostty that first wedged the render
//! thread, then the main thread as soon as it waited on the renderer, and
//! the whole app froze. See
//! https://github.com/ghostty-org/ghostty/discussions/14150.
//!
//! The fix is to issue every state change from the main thread, where it
//! is serialized with CoreVideo's own reconfiguration handling simply by
//! running on the same thread.
const DisplayLink = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const macos = @import("macos");
const xev = @import("../global.zig").xev;

const log = std.log.scoped(.display_link);

alloc: Allocator,

/// The underlying CVDisplayLink. Its state is only changed on the
/// main thread.
link: *macos.video.DisplayLink,

/// Set by `close`. A sync that was already queued when `close` ran
/// sees this, skips its work, and frees the struct. Main thread only.
closed: bool = false,

/// Whether a successful start still needs a confirmed stop. Main thread only.
needs_stop: bool = false,

/// A stop failed, so CoreVideo may still call into this object. Main thread only.
retained_for_callback: bool = false,

/// Guards draw_now through notify so close can detach it and drain an
/// in-flight notification even when CoreVideo cannot confirm a stop.
callback_lock: std.c.os_unfair_lock = .{},
draw_now: ?*xev.Async,

/// The requested running state and the latest explicit display update.
requested_running: std.atomic.Value(bool) = .init(false),
pending_display: std.atomic.Value(u32) = .init(0),

/// True while a sync is queued on the main thread and has not yet
/// started. Used to collapse many requests into one sync, and by
/// `close` to know whether a queued sync still needs this struct.
sync_queued: std.atomic.Value(bool) = .init(false),

/// Create a stopped display link that wakes draw_now on each refresh.
/// This can be called from any thread. Creating a link and setting its
/// callback do not change its running state, so they do not collide
/// with CoreVideo's reconfiguration handling.
///
/// Fails if no display is available, which can happen briefly while
/// the session is locked or a display is asleep. Callers can continue
/// without vsync and try again later.
pub fn create(alloc: Allocator, draw_now: *xev.Async) !*DisplayLink {
    const link = try macos.video.DisplayLink.createWithActiveCGDisplays();
    errdefer link.release();
    const self = try alloc.create(DisplayLink);
    errdefer alloc.destroy(self);
    self.* = .{ .alloc = alloc, .link = link, .draw_now = draw_now };
    try link.setOutputCallback(DisplayLink, &outputCallback, self);
    return self;
}

fn outputCallback(_: *macos.video.DisplayLink, userdata: ?*DisplayLink) void {
    userdata.?.notifyDraw({}, notifyAsync);
}

fn notifyAsync(_: void, draw_now: *xev.Async) void {
    draw_now.notify() catch |err| {
        log.err("error notifying draw_now err={}", .{err});
    };
}

fn notifyDraw(self: *DisplayLink, context: anytype, comptime notify: anytype) void {
    // A skipped wake during teardown is harmless.
    if (!std.c.os_unfair_lock_trylock(&self.callback_lock)) return;
    defer std.c.os_unfair_lock_unlock(&self.callback_lock);
    if (self.draw_now) |draw_now| notify(context, draw_now);
}

/// Stop and release the display link. The pointer is invalid after
/// this call.
///
/// Must be called on the main thread. Stopping waits for CoreVideo's
/// IO thread to exit, and that is only safe on the main thread, where
/// CoreVideo's own stop and start also run and so cannot restart the
/// link while we wait. Our apprts always destroy surfaces on the main
/// thread.
///
/// The callback's draw handle can be freed after this returns, even
/// if CoreVideo failed to stop.
///
/// No other method may be called on this link after or concurrently
/// with `close`. In practice the render thread that makes those calls
/// has already exited by the time the renderer is deinitialized.
pub fn close(self: *DisplayLink) void {
    self.closeWithLink(self.link, lockCallback);
}

fn lockCallback(lock: *std.c.os_unfair_lock, _: anytype) void {
    std.c.os_unfair_lock_lock(lock);
}

fn closeWithLink(self: *DisplayLink, link: anytype, comptime lock: anytype) void {
    assert(!self.closed);
    self.closed = true;

    if (self.needs_stop or link.isRunning()) self.stop(link) catch |err| {
        // CoreVideo can still hold the callback context after a failed
        // stop. Keep both objects alive, but sever the draw handle below.
        self.retained_for_callback = true;
        log.warn("error closing display link; retained callback context err={}", .{err});
    };

    lock(&self.callback_lock, link);
    self.draw_now = null;
    std.c.os_unfair_lock_unlock(&self.callback_lock);

    if (self.retained_for_callback) return;
    link.release();

    // A queued sync still needs the struct to observe closed.
    if (!self.sync_queued.load(.seq_cst)) self.destroy();
}

fn stop(self: *DisplayLink, link: anytype) !void {
    try link.stop();
    self.needs_stop = false;
}

fn destroy(self: *DisplayLink) void {
    const alloc = self.alloc;
    self.* = undefined;
    alloc.destroy(self);
}

/// Returns true if the link is running right now, meaning CoreVideo is
/// invoking the output callback on every display refresh.
///
/// This reports the link's actual state, not the state most recently
/// requested with `setRunning`. The two differ briefly after a request,
/// and also when a start failed or CoreVideo stopped the link itself
/// during a display reconfiguration. Can be called from any thread.
pub fn isRunning(self: *DisplayLink) bool {
    return self.link.isRunning();
}

/// Request that the link run, or stop running. Never blocks.
///
/// The change is applied shortly after on the main thread. Until then
/// `isRunning` keeps reporting the old state. Calling this repeatedly
/// with the same value is cheap, and calling it with alternating values
/// in quick succession results in at most one real change.
///
/// This and `setDisplay` must be called from a single thread, which
/// for the renderer is the render thread. That thread is the only
/// writer of the requested state, so no compare-and-swap is needed.
pub fn setRunning(self: *DisplayLink, running: bool) void {
    if (self.requestRunning(running, self.link)) self.queueSync();
}

fn requestRunning(self: *DisplayLink, running: bool, link: anytype) bool {
    const changed = self.requested_running.swap(running, .seq_cst) != running;
    // An in-flight sync may still be applying the previous request.
    // Queue changes even if the link happens to match right now.
    return changed or running != link.isRunning();
}

/// Request that the link be bound to the given CGDirectDisplayID, so
/// that it follows that display's refresh rate. Never blocks.
///
/// Call this when the window moves to a different screen. A display ID
/// of zero means no display and is ignored. See `setRunning` for the
/// threading requirement.
pub fn setDisplay(self: *DisplayLink, display_id: u32) void {
    if (display_id == 0) return;
    self.pending_display.store(display_id, .seq_cst);
    self.queueSync();
}

/// Queue a sync onto the main thread, unless one is already queued and
/// has not started yet.
///
/// A sync that has already started clears `sync_queued` before it reads
/// the requested state, so a request that arrives too late for it will
/// queue another sync rather than be lost.
fn queueSync(self: *DisplayLink) void {
    if (self.sync_queued.swap(true, .seq_cst)) return;
    macos.dispatch.c.dispatch_async_f(
        macos.dispatch.c.dispatch_get_main_queue(),
        self,
        &syncCallback,
    );
}

fn syncCallback(ud: ?*anyopaque) callconv(.c) void {
    const self: *DisplayLink = @ptrCast(@alignCast(ud.?));

    // Clear this before reading the requested state. See queueSync.
    self.sync_queued.store(false, .seq_cst);

    if (self.closed) {
        if (!self.retained_for_callback) self.destroy();
        return;
    }

    self.sync(self.link);
}

/// Make the link's actual state match the requested state. Main thread
/// only. Every CoreVideo call that changes the link's state is made
/// from here or from `close`.
fn sync(self: *DisplayLink, link: anytype) void {
    // Consume each explicit update once, even if it repeats the same ID.
    // A failed bind is retried by the next update, not by frame syncs.
    const display_id = self.pending_display.swap(0, .seq_cst);
    if (display_id != 0) {
        log.info("updating display link display id={}", .{display_id});
        // CoreVideo may stop and restart the link internally.
        link.setCurrentCGDisplay(display_id) catch |err| {
            log.warn("error setting display link display id err={}", .{err});
        };
    }

    const requested = self.requested_running.load(.seq_cst);
    const running = link.isRunning();
    if (requested and !running) {
        // If this fails the link stays stopped. The renderer notices
        // through isRunning and draws without vsync, and the next
        // request retries. This is logged at debug level because a
        // display can be unavailable for a while, such as during a
        // locked session, and we would otherwise log once per frame.
        link.start() catch |err| {
            log.debug("error starting display link err={}", .{err});
            return;
        };
        self.needs_stop = true;
    } else if (!requested and running) {
        self.stop(link) catch |err| {
            log.warn("error stopping display link err={}", .{err});
        };
    }
}

const TestLink = struct {
    bind_attempts: usize = 0,
    running: bool = false,
    released: bool = false,
    fail_stop: bool = false,
    reverse_on_start: ?*DisplayLink = null,
    reverse_queues_sync: bool = false,
    output: ?*TestOutput = null,

    fn setCurrentCGDisplay(self: *TestLink, _: u32) !void {
        self.bind_attempts += 1;
        if (self.bind_attempts == 1) return error.TestBindFailed;
    }

    fn isRunning(self: *TestLink) bool {
        return self.running;
    }

    fn start(self: *TestLink) !void {
        if (self.reverse_on_start) |owner| {
            self.reverse_queues_sync = owner.requestRunning(false, self);
        }
        self.running = true;
    }

    fn stop(self: *TestLink) !void {
        if (self.fail_stop) return error.TestStopFailed;
        self.running = false;
    }

    fn release(self: *TestLink) void {
        self.released = true;
    }
};

const TestOutput = struct {
    owner: *DisplayLink,
    entered: std.Io.Event = .unset,
    finish: std.Io.Event = .unset,
    close_progress: std.Io.Event = .unset,
    close_returned: std.Io.Event = .unset,
    close_contended: bool = false,
    verified_wait: bool = false,
    notifications: usize = 0,

    fn run(self: *TestOutput) void {
        self.owner.notifyDraw(self, notify);
    }

    fn notify(self: *TestOutput, _: *xev.Async) void {
        self.notifications += 1;
        self.entered.set(std.testing.io);
        self.finish.waitUncancelable(std.testing.io);
    }

    fn lockForClose(lock: *std.c.os_unfair_lock, link: *TestLink) void {
        const self = link.output.?;
        self.close_contended = !std.c.os_unfair_lock_trylock(lock);
        self.close_progress.set(std.testing.io);
        if (self.close_contended) std.c.os_unfair_lock_lock(lock);
    }

    fn verifyCloseWait(self: *TestOutput) void {
        self.close_progress.waitUncancelable(std.testing.io);
        self.verified_wait = self.close_contended and !self.close_returned.isSet();
        self.finish.set(std.testing.io);
    }
};

test "DisplayLink queues a reversal while a stale start is in flight" {
    var self: DisplayLink = .{
        .alloc = std.testing.allocator,
        .link = undefined,
        .draw_now = null,
    };
    var link: TestLink = .{ .reverse_on_start = &self };
    try std.testing.expect(self.requestRunning(true, &link));
    self.sync(&link);
    try std.testing.expect(link.reverse_queues_sync);
    try std.testing.expect(link.running);
    self.sync(&link);
    try std.testing.expect(!link.running);
}

test "DisplayLink retries a failed binding on explicit same-ID update" {
    var self: DisplayLink = .{
        .alloc = std.testing.allocator,
        .link = undefined,
        .draw_now = null,
    };
    var link: TestLink = .{};
    // Mark a sync queued so setDisplay can exercise the real submission
    // path without scheduling work on the process's main queue.
    self.sync_queued.store(true, .seq_cst);
    self.setDisplay(123);
    self.sync(&link);
    self.sync(&link);
    try std.testing.expectEqual(@as(usize, 1), link.bind_attempts);
    self.setDisplay(123);
    self.sync(&link);
    try std.testing.expectEqual(@as(usize, 2), link.bind_attempts);
}

test "DisplayLink detaches draw_now and keeps the callback context on stop failure" {
    var draw_now: xev.Async = undefined;
    var self: DisplayLink = .{
        .alloc = std.testing.allocator,
        .link = undefined,
        .draw_now = &draw_now,
        .needs_stop = true,
    };
    var output: TestOutput = .{ .owner = &self };
    var link: TestLink = .{ .running = true, .fail_stop = true, .output = &output };
    self.sync_queued.store(true, .seq_cst);

    {
        const callback = try std.Thread.spawn(.{}, TestOutput.run, .{&output});
        defer callback.join();
        defer output.finish.set(std.testing.io);
        try output.entered.waitTimeout(std.testing.io, .{
            .duration = .{ .clock = .awake, .raw = .fromMilliseconds(5000) },
        });
        const controller = try std.Thread.spawn(.{}, TestOutput.verifyCloseWait, .{&output});
        self.closeWithLink(&link, TestOutput.lockForClose);
        output.close_returned.set(std.testing.io);
        // On a missing-lock fault the controller wakes on close returning
        // instead of contention, releases the callback, and lets us assert.
        output.close_progress.set(std.testing.io);
        controller.join();
    }
    try std.testing.expect(output.verified_wait);
    try std.testing.expect(self.draw_now == null);
    try std.testing.expect(!link.released);
    try std.testing.expect(self.retained_for_callback);

    // After close, a late CoreVideo callback cannot use the draw handle.
    output.run();
    try std.testing.expectEqual(@as(usize, 1), output.notifications);
    syncCallback(&self);
    try std.testing.expect(!self.sync_queued.load(.seq_cst));
}

test "DisplayLink reclaims the wrapper after a successful close with a sync queued" {
    const self = try std.testing.allocator.create(DisplayLink);
    self.* = .{
        .alloc = std.testing.allocator,
        .link = undefined,
        .draw_now = null,
        .needs_stop = true,
    };
    var link: TestLink = .{ .running = true };
    self.sync_queued.store(true, .seq_cst);
    self.closeWithLink(&link, lockCallback);
    try std.testing.expect(link.released);
    try std.testing.expect(self.closed);
    try std.testing.expect(self.sync_queued.load(.seq_cst));
    // This must destroy the wrapper without reading its dead native link.
    syncCallback(self);
}
