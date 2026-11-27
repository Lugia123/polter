//! **A host's size probe is not a second execution** (task 3493).
//!
//! The host C door for the `files_*` requests follows a buffer rule: call
//! once with no buffer to learn the length, allocate, call again with the
//! buffer. That is safe for a read, and it was not safe for `files_propose`
//! or `files_commit`: every save proposed twice (the first proposal
//! leaked), and every commit ran twice -- the first wrote, the second
//! answered `no_ticket`/`no_proposal`, and the page showed that as "there
//! is no such ticket" while the file had been written (measured 2026-11-27,
//! t3503: 26 proposes and 13 written + 13 no_proposal for 13 saves).
//!
//! This module is the one place that pair is decided:
//!
//! - a probe executes once and keeps the answer in **one slot on the
//!   calling thread, bound to the app that owns it**;
//! - the matching buffer call copies that answer and executes nothing;
//! - a short buffer **does not consume** the slot: the caller may allocate
//!   the length it was given and ask again, still without executing;
//! - a buffer call without a probe, or with a different request/app,
//!   clears the slot and runs normally;
//! - **a failure never leaves a rereadable length behind**: if the request
//!   cannot be kept before execution, the probe reports 0 and the operation
//!   does not run; if the answer cannot be kept after execution, the probe
//!   reports 0 and the answer is dropped -- the host has no length to read
//!   back, so nothing is replayed.
//!
//! Pure and tested off the hosts: `execute` is the caller's function, and
//! the tests count its calls.

const Door = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

/// One saved probe answer. **Only a probe fills it**; a buffer call is the
/// whole operation and is never cached.
pub const Probe = struct {
    alloc: Allocator = std.heap.page_allocator,
    /// The app this slot belongs to. `ghostty_app_files` is per-app, and a
    /// thread may serve more than one app: a request of one must never be
    /// answered from another's slot.
    app: usize = 0,
    request: ?[]u8 = null,
    answer: ?[]u8 = null,

    pub fn clear(self: *Probe) void {
        if (self.request) |r| self.alloc.free(r);
        if (self.answer) |a| self.alloc.free(a);
        self.request = null;
        self.answer = null;
        self.app = 0;
    }

    pub fn deinit(self: *Probe) void {
        self.clear();
    }

    /// The cached answer for this exact request and app, or null when the
    /// caller must execute it. **Only a complete copy consumes the entry**;
    /// a short buffer leaves it for the caller's larger retry.
    pub fn take(self: *Probe, app: usize, request: []const u8, buf: ?[*]u8, cap: usize) ?usize {
        if (self.app != app) {
            self.clear();
            return null;
        }
        const have = self.request orelse return null;
        const answer = self.answer orelse return null;
        if (!std.mem.eql(u8, have, request)) {
            self.clear();
            return null;
        }
        if (buf) |b| {
            if (answer.len + 1 <= cap) {
                @memcpy(b[0..answer.len], answer);
                b[answer.len] = 0;
                self.clear();
            }
            // **A short buffer keeps the slot.** The length is the same one
            // the probe reported; the caller can allocate it and read again
            // without a second execution.
        }
        return answer.len;
    }

    /// Keep the request **before** executing. A failure here means the
    /// probe has no rereadable length to report, so the operation must not
    /// run at all.
    pub fn reserve(self: *Probe, app: usize, request: []const u8) Allocator.Error!void {
        self.clear();
        const r = try self.alloc.dupe(u8, request);
        self.app = app;
        self.request = r;
    }

    /// Keep the answer after the one execution. A failure drops both the
    /// answer and the request: there is then no length to read back, and the
    /// caller sees 0 rather than a second execution.
    pub fn keep(self: *Probe, answer: []const u8) Allocator.Error!void {
        const a = self.alloc.dupe(u8, answer) catch |err| {
            self.clear();
            return err;
        };
        self.answer = a;
    }
};

/// The persona buffer rule: the real length back, one NUL after it when it
/// fits, and nothing copied when it does not.
pub fn copyJsonOut(json: []const u8, buf: ?[*]u8, cap: usize) usize {
    if (buf) |b| if (json.len + 1 <= cap) {
        @memcpy(b[0..json.len], json);
        b[json.len] = 0;
    };
    return json.len;
}

/// The one place the two-call protocol is decided. `execute` runs at most
/// once per probe/read pair.
///
/// **On a probe, an allocation failure returns 0** -- not an error the host
/// could turn into a length -- and does not execute (request copy) or does
/// not leave an answer behind (answer copy). A caller that ignores 0 and
/// calls with a buffer will run the operation once there; that is the
/// caller's doing, not a replay by this function, and the host never does
/// it. A buffer call with no cached match runs once and caches nothing.
pub fn door(
    app: usize,
    probe: *Probe,
    request: []const u8,
    buf: ?[*]u8,
    cap: usize,
    execute: anytype,
    ctx: anytype,
) Allocator.Error!usize {
    if (probe.take(app, request, buf, cap)) |n| return n;

    if (buf == null) {
        // **Reserve before running.** If the request cannot be kept, the
        // probe has no answer to be read later and reports 0 without
        // executing.
        probe.reserve(app, request) catch return 0;
        const answer = execute(ctx, request) catch |err| {
            probe.clear();
            return err;
        };
        // **Executed once; the answer must be kept or reported as 0.** A
        // length without a cached answer would make the buffer call execute
        // the side effect again.
        probe.keep(answer) catch return 0;
        return answer.len;
    }

    // A buffer call with no cached match is the whole operation: one
    // execution, nothing kept.
    const answer = try execute(ctx, request);
    return copyJsonOut(answer, buf, cap);
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

fn testExecute(calls: *usize, request: []const u8) Allocator.Error![]const u8 {
    _ = request;
    calls.* += 1;
    return "{\"status\":\"written\"}";
}

const probe_request = "{\"method\":\"files_propose\"}";

test "3493: a files size probe executes the request once" {
    var probe: Probe = .{ .alloc = testing.allocator };
    defer probe.deinit();
    var calls: usize = 0;

    const need = try Door.door(1, &probe, probe_request, null, 0, testExecute, &calls);
    try testing.expectEqual(@as(usize, 1), calls);
    var buf: [64]u8 = undefined;
    const wrote = try Door.door(1, &probe, probe_request, &buf, buf.len, testExecute, &calls);
    try testing.expectEqual(@as(usize, 1), calls);
    try testing.expectEqual(need, wrote);
    try testing.expectEqualStrings("{\"status\":\"written\"}", buf[0..wrote]);

    // **A buffer call with no probe is one execution, and caches
    // nothing.** There is no replay path for a failed or repeated
    // operation.
    _ = try Door.door(1, &probe, probe_request, &buf, buf.len, testExecute, &calls);
    try testing.expectEqual(@as(usize, 2), calls);
}

test "3493: a short buffer does not consume the probe and executes nothing" {
    var probe: Probe = .{ .alloc = testing.allocator };
    defer probe.deinit();
    var calls: usize = 0;
    const need = try Door.door(1, &probe, probe_request, null, 0, testExecute, &calls);
    try testing.expectEqual(@as(usize, 1), calls);
    // `cap == need` is one byte short of the NUL: no complete copy.
    var short: [64]u8 = [_]u8{0} ** 64;
    const again = try Door.door(1, &probe, probe_request, &short, need, testExecute, &calls);
    try testing.expectEqual(need, again);
    try testing.expectEqual(@as(usize, 1), calls);
    // The caller allocates the length it was given and reads: still one
    // execution.
    try testing.expectEqual(@as(usize, 0), short[0]); // nothing copied
    var full: [64]u8 = undefined;
    const wrote = try Door.door(1, &probe, probe_request, &full, full.len, testExecute, &calls);
    try testing.expectEqual(@as(usize, 1), calls);
    try testing.expectEqual(need, wrote);
    try testing.expectEqualStrings("{\"status\":\"written\"}", full[0..wrote]);
}

test "3493: a request of one app is never served from another app's slot" {
    var probe: Probe = .{ .alloc = testing.allocator };
    defer probe.deinit();
    var calls: usize = 0;
    _ = try Door.door(1, &probe, probe_request, null, 0, testExecute, &calls);
    try testing.expectEqual(@as(usize, 1), calls);
    var buf: [64]u8 = undefined;
    // App 2 must not read app 1's answer.
    _ = try Door.door(2, &probe, probe_request, &buf, buf.len, testExecute, &calls);
    try testing.expectEqual(@as(usize, 2), calls);
    // App 1's slot was cleared by the app mismatch; its read executes.
    _ = try Door.door(1, &probe, probe_request, &buf, buf.len, testExecute, &calls);
    try testing.expectEqual(@as(usize, 3), calls);
}

test "3493: a request that cannot be kept before execution does not run" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var probe: Probe = .{ .alloc = failing.allocator() };
    defer probe.deinit();
    var calls: usize = 0;
    const n = try Door.door(1, &probe, probe_request, null, 0, testExecute, &calls);
    try testing.expectEqual(@as(usize, 0), n);
    try testing.expectEqual(@as(usize, 0), calls);

    var buf: [64]u8 = undefined;
    // The host that ignores 0 runs the operation once here; this function
    // does not replay it.
    _ = try Door.door(1, &probe, probe_request, &buf, buf.len, testExecute, &calls);
    try testing.expectEqual(@as(usize, 1), calls);
}

test "3493: an answer that cannot be kept reports 0 and is not rereadable" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    var probe: Probe = .{ .alloc = failing.allocator() };
    defer probe.deinit();
    var calls: usize = 0;
    const n = try Door.door(1, &probe, probe_request, null, 0, testExecute, &calls);
    try testing.expectEqual(@as(usize, 0), n);
    try testing.expectEqual(@as(usize, 1), calls);
    // No cached answer, so a host that ignored 0 would execute once; the
    // host's contract is that it does not.
    var buf: [64]u8 = undefined;
    _ = try Door.door(1, &probe, probe_request, &buf, buf.len, testExecute, &calls);
    try testing.expectEqual(@as(usize, 2), calls);
}
