//! Lifecycle records for an App-managed, directly spawned CLI. The owner
//! serializes calls. Only the trusted launcher may enroll a process from
//! its own spawn. A launch record alone cannot authenticate a sidecar or
//! issue a session.

const WebDebuggerLaunch = @This();

const std = @import("std");
const builtin = @import("builtin");
const Bus = @import("Bus.zig");
const Server = @import("Server.zig");
const process_info = @import("process_info.zig");
const windows = @import("../os/windows.zig");

pub const LaunchId = enum(u64) { _ };

pub const Key = struct {
    listener_id: Server.ListenerId,
    terminal_id: Bus.Id,
    launch_id: LaunchId,

    pub fn eql(self: Key, other: Key) bool {
        return self.listener_id == other.listener_id and
            self.terminal_id == other.terminal_id and self.launch_id == other.launch_id;
    }
};

/// Records the actual child selected by the managed launcher. POSIX records
/// PID and kernel start time together. Windows retains a real owned process
/// handle. Releasing a reference never terminates the child.
pub const ProcessRef = union(enum) {
    posix: struct { pid: u64, started: u64 },
    windows_handle: windows.HANDLE,

    /// Called at the trusted spawn site with the PID returned by the OS.
    /// Do not call with a PID obtained from an MCP peer or client payload.
    pub fn capturePosix(child_pid: u64) ?ProcessRef {
        if (child_pid == 0) return null;
        const info = process_info.of(child_pid) orelse return null;
        if (info.zombie or info.started == 0) return null;
        return .{ .posix = .{ .pid = child_pid, .started = info.started } };
    }

    /// Transfers the real process handle returned by the trusted spawn site.
    /// On rejection the caller still owns it. It must permit process queries
    /// and synchronization, and must not be a pseudo-handle.
    pub fn takeWindowsChild(child_handle: *?windows.HANDLE) ?ProcessRef {
        if (comptime builtin.os.tag != .windows) return null;
        const handle = child_handle.* orelse return null;
        const owned: ProcessRef = .{ .windows_handle = handle };
        if (!owned.isLive()) return null;
        child_handle.* = null;
        return owned;
    }

    pub fn isLive(self: ProcessRef) bool {
        return switch (self) {
            .posix => |ref| blk: {
                const info = process_info.of(ref.pid) orelse break :blk false;
                break :blk !info.zombie and info.started != 0 and info.started == ref.started;
            },
            .windows_handle => |handle| blk: {
                if (comptime builtin.os.tag != .windows) break :blk false;
                if (handle == windows.INVALID_HANDLE_VALUE or windows.exp.kernel32.GetProcessId(handle) == 0)
                    break :blk false;
                const wait_timeout = 258;
                break :blk windows.exp.kernel32.WaitForSingleObject(handle, 0) == wait_timeout;
            },
        };
    }

    pub fn deinit(self: *ProcessRef) void {
        if (comptime builtin.os.tag == .windows) {
            if (self.* == .windows_handle) _ = windows.exp.kernel32.CloseHandle(self.windows_handle);
        }
        self.* = undefined;
    }
};

const Entry = struct {
    key: Key,
    process: ?ProcessRef = null,
    verified_epoch: ?Server.SessionEpoch = null,
    ended: bool = false,
    source: ?Source = null,
    source_closed: bool = false,
    last_incarnation: u64 = 0,
    attestation: ?SessionAttestation = null,
    flow: ?Server.ManagedMcpFlow = null,

    fn deinit(self: *Entry) void {
        if (self.process) |*process| process.deinit();
    }
};

pub const PipeId = enum(u64) { _ };
pub const Source = struct {
    launch: Key,
    pipe_id: PipeId,

    pub fn eql(self: Source, other: Source) bool {
        return self.launch.eql(other.launch) and self.pipe_id == other.pipe_id;
    }
};

pub const SessionId = struct {
    bytes: [96]u8 = @splat(0),
    len: u8 = 0,

    pub fn slice(self: *const SessionId) []const u8 {
        return self.bytes[0..self.len];
    }

    fn valid(self: SessionId) bool {
        return self.len != 0 and self.len <= self.bytes.len;
    }
};

pub const SessionAttestation = struct {
    source: Source,
    thread_id: SessionId,
    session_id: SessionId,
    incarnation: u64,

    pub fn eql(self: SessionAttestation, other: SessionAttestation) bool {
        return self.thread_id.valid() and self.session_id.valid() and other.thread_id.valid() and other.session_id.valid() and
            self.source.eql(other.source) and self.incarnation == other.incarnation and
            std.mem.eql(u8, self.thread_id.slice(), other.thread_id.slice()) and
            std.mem.eql(u8, self.session_id.slice(), other.session_id.slice());
    }
};

pub const BoundSession = struct {
    attestation: SessionAttestation,
    flow: Server.ManagedMcpFlow,

    pub fn eql(self: BoundSession, other: BoundSession) bool {
        return self.attestation.eql(other.attestation) and self.flow.eql(other.flow);
    }
};

pub const SessionChange = struct {
    previous: ?BoundSession = null,
    epoch: ?Server.SessionEpoch = null,
};

pub const MacEvidenceTarget = struct {
    key: Key,
    pid: c_int,
    started: u64,
};

pub const Error = std.mem.Allocator.Error || error{
    InvalidScope,
    AlreadyManaged,
    LaunchIdExhausted,
    StaleLaunch,
};

alloc: std.mem.Allocator,
entries: std.AutoHashMapUnmanaged(Bus.Id, Entry) = .empty,

// A verifier callback may outlive a registry. Never recycle launch IDs
// within the Polter process, including on counter exhaustion.
var next_launch_id: std.atomic.Value(u64) = .init(1);

fn newLaunchId() error{LaunchIdExhausted}!LaunchId {
    var candidate = next_launch_id.load(.monotonic);
    while (candidate != 0) {
        if (next_launch_id.cmpxchgWeak(candidate, candidate +% 1, .monotonic, .monotonic)) |actual| {
            candidate = actual;
        } else return @enumFromInt(candidate);
    }
    return error.LaunchIdExhausted;
}

pub fn init(alloc: std.mem.Allocator) WebDebuggerLaunch {
    return .{ .alloc = alloc };
}

pub fn deinit(self: *WebDebuggerLaunch) void {
    var it = self.entries.valueIterator();
    while (it.next()) |entry| entry.deinit();
    self.entries.deinit(self.alloc);
    self.* = undefined;
}

/// Reserve a generation before the trusted direct spawn. A failed spawn
/// must retire its key. An already managed terminal requires explicit
/// restart or retirement with the previous key.
pub fn begin(self: *WebDebuggerLaunch, listener_id: Server.ListenerId, terminal_id: Bus.Id) Error!Key {
    if (@intFromEnum(listener_id) == 0 or terminal_id == 0 or terminal_id == Bus.not_a_terminal)
        return error.InvalidScope;
    if (self.entries.contains(terminal_id)) return error.AlreadyManaged;
    const key: Key = .{
        .listener_id = listener_id,
        .terminal_id = terminal_id,
        .launch_id = try newLaunchId(),
    };
    try self.entries.put(self.alloc, terminal_id, .{ .key = key });
    return key;
}

/// Replace an unassociated launch before respawning. The owner must retire
/// any associated server state before reserving a replacement.
pub fn restart(self: *WebDebuggerLaunch, previous: Key) error{ StaleLaunch, AssociatedSession, LaunchIdExhausted }!Key {
    const entry = self.find(previous) orelse return error.StaleLaunch;
    if (entry.verified_epoch != null) return error.AssociatedSession;
    var key = previous;
    key.launch_id = try newLaunchId();
    entry.deinit();
    entry.* = .{ .key = key };
    return key;
}

/// On success the registry owns the process reference and clears the input.
/// A stale, duplicate, or dead attachment leaves it with the launcher.
pub fn attach(self: *WebDebuggerLaunch, key: Key, child: *?ProcessRef) bool {
    const entry = self.find(key) orelse return false;
    const process = child.* orelse return false;
    if (entry.ended or entry.process != null or !process.isLive()) return false;
    entry.process = process;
    child.* = null;
    return true;
}

/// Borrowed on the App thread until the next registry mutation. A worker
/// must take its own OS reference and have its result rechecked against the
/// full key. Liveness alone proves neither the executable nor its session.
pub fn liveProcess(self: *const WebDebuggerLaunch, key: Key) ?*const ProcessRef {
    const entry = self.entries.getPtr(key.terminal_id) orelse return null;
    if (!entry.key.eql(key) or entry.ended) return null;
    const process = if (entry.process) |*ref| ref else return null;
    return if (process.isLive()) process else null;
}

/// The verified private stdio owner issues the pipe ID and transfers the
/// attached child reference once. A failed enrollment leaves it with the
/// caller. A replacement pipe must reserve a new launch key.
pub fn openSource(self: *WebDebuggerLaunch, source: Source, child: *?ProcessRef) bool {
    if (@intFromEnum(source.pipe_id) == 0) return false;
    const entry = self.find(source.launch) orelse return false;
    if (entry.source != null or entry.verified_epoch != null) return false;
    if (!self.attach(source.launch, child)) return false;
    entry.source = source;
    return true;
}

fn currentBound(entry: *const Entry) ?BoundSession {
    return .{ .attestation = entry.attestation orelse return null, .flow = entry.flow orelse return null };
}

fn clearSession(entry: *Entry) SessionChange {
    const change: SessionChange = .{ .previous = currentBound(entry), .epoch = entry.verified_epoch };
    entry.attestation = null;
    entry.flow = null;
    entry.verified_epoch = null;
    return change;
}

/// Records a trusted session update. This alone never authorizes a socket.
pub fn attestSession(self: *WebDebuggerLaunch, attestation: SessionAttestation) ?SessionChange {
    const key = attestation.source.launch;
    if (!attestation.thread_id.valid() or !attestation.session_id.valid() or
        attestation.incarnation == 0 or self.liveProcess(key) == null) return null;
    const entry = self.find(key) orelse return null;
    const source = entry.source orelse return null;
    if (entry.source_closed or !source.eql(attestation.source)) return null;
    if (attestation.incarnation <= entry.last_incarnation) {
        const existing = entry.attestation orelse return null;
        return if (existing.eql(attestation)) .{} else null;
    }
    const change = clearSession(entry);
    entry.last_incarnation = attestation.incarnation;
    entry.attestation = attestation;
    return change;
}

pub fn revokeSession(self: *WebDebuggerLaunch, attestation: SessionAttestation) ?SessionChange {
    const entry = self.find(attestation.source.launch) orelse return null;
    const existing = entry.attestation orelse return null;
    if (!existing.eql(attestation)) return null;
    // Keep the incarnation watermark when removing this authorization.
    return clearSession(entry);
}

pub fn closeSource(self: *WebDebuggerLaunch, source: Source) ?SessionChange {
    const entry = self.find(source.launch) orelse return null;
    const enrolled = entry.source orelse return null;
    if (!enrolled.eql(source) or entry.source_closed) return null;
    entry.source_closed = true;
    return clearSession(entry);
}

/// Each incarnation can name only one original MCP connection. The
/// independent transport proof still has to pass before the epoch commits.
pub fn selectOriginalFlow(self: *WebDebuggerLaunch, binding: BoundSession) bool {
    const key = binding.attestation.source.launch;
    if (binding.flow.listener_id != key.listener_id or binding.flow.terminal_id != key.terminal_id or
        self.liveProcess(key) == null) return false;
    const entry = self.find(key) orelse return false;
    const current = entry.attestation orelse return false;
    if (!current.eql(binding.attestation)) return false;
    if (entry.flow) |previous| return previous.eql(binding.flow);
    entry.flow = binding.flow;
    return true;
}

pub fn macEvidenceTarget(self: *const WebDebuggerLaunch, binding: BoundSession) ?MacEvidenceTarget {
    const key = binding.attestation.source.launch;
    const entry = self.entries.getPtr(key.terminal_id) orelse return null;
    const current = currentBound(entry) orelse return null;
    if (!current.eql(binding)) return null;
    const process = self.liveProcess(key) orelse return null;
    const ref = switch (process.*) {
        .posix => |ref| ref,
        else => return null,
    };
    return .{
        .key = key,
        .pid = std.math.cast(c_int, ref.pid) orelse return null,
        .started = ref.started,
    };
}

/// Precheck the exact launch before the verifier issues a server epoch.
pub fn expectsVerifiedEpoch(self: *const WebDebuggerLaunch, key: Key, previous: ?Server.SessionEpoch) bool {
    const entry = self.entries.getPtr(key.terminal_id) orelse return false;
    if (!builtin.is_test and currentBound(entry) == null) return false;
    return entry.verified_epoch == previous and self.liveProcess(key) != null;
}

/// Compare-and-set the App association after a fresh epoch was registered
/// with Server. It must advance; late callbacks cannot restore older epochs.
pub fn associateVerifiedEpoch(
    self: *WebDebuggerLaunch,
    key: Key,
    previous: ?Server.SessionEpoch,
    epoch: Server.SessionEpoch,
) bool {
    const previous_number: u64 = if (previous) |value| @intFromEnum(value) else 0;
    if (@intFromEnum(epoch) <= previous_number) return false;
    if (!self.expectsVerifiedEpoch(key, previous)) return false;
    self.find(key).?.verified_epoch = epoch;
    return true;
}

/// Server already replaced the previous epoch, but the new association
/// could not be committed. Clear only the old epoch still held by this
/// exact launch. This works even when liveness cannot be read or it ended.
pub fn clearVerifiedEpoch(self: *WebDebuggerLaunch, key: Key, expected: Server.SessionEpoch) bool {
    const entry = self.find(key) orelse return false;
    if (entry.verified_epoch != expected) return false;
    entry.verified_epoch = null;
    return true;
}

/// Cheap gate for Server's slots lock. The association already checked the
/// process; this checks scope and the synchronous ended mark without OS I/O.
pub fn verifiedEpochLive(
    self: *const WebDebuggerLaunch,
    listener_id: Server.ListenerId,
    terminal_id: Bus.Id,
    epoch: Server.SessionEpoch,
) bool {
    const entry = self.entries.getPtr(terminal_id) orelse return false;
    if (!builtin.is_test and currentBound(entry) == null) return false;
    return entry.key.listener_id == listener_id and !entry.ended and entry.verified_epoch == epoch;
}

pub const Retired = struct {
    verified_epoch: ?Server.SessionEpoch,
};

/// Called on exit, failed spawn, or destruction with the original key.
pub fn retireAssociated(self: *WebDebuggerLaunch, key: Key) ?Retired {
    _ = self.find(key) orelse return null;
    var removed = self.entries.fetchRemove(key.terminal_id).?;
    removed.value.deinit();
    return .{ .verified_epoch = removed.value.verified_epoch };
}

/// Convenience for the unassociated lifecycle. A caller with a registered
/// epoch must consume it through retireAssociated and revoke it at Server.
pub fn retire(self: *WebDebuggerLaunch, key: Key) bool {
    const entry = self.find(key) orelse return false;
    if (entry.verified_epoch != null) return false;
    return self.retireAssociated(key) != null;
}

/// Stop admission immediately on a child exit or IO startup failure. The
/// App thread subsequently retires the record and revokes its association.
pub fn markEnded(self: *WebDebuggerLaunch, key: Key) bool {
    const entry = self.find(key) orelse return false;
    if (entry.ended) return false;
    entry.ended = true;
    return true;
}

pub fn firstEndedKey(self: *const WebDebuggerLaunch) ?Key {
    var it = self.entries.valueIterator();
    while (it.next()) |entry| {
        if (entry.ended) return entry.key;
    }
    return null;
}

/// Used by the owner while draining registrations before listener shutdown.
pub fn firstKey(self: *const WebDebuggerLaunch) ?Key {
    var it = self.entries.valueIterator();
    return if (it.next()) |entry| entry.key else null;
}

fn find(self: *WebDebuggerLaunch, key: Key) ?*Entry {
    const entry = self.entries.getPtr(key.terminal_id) orelse return null;
    return if (entry.key.eql(key)) entry else null;
}

test "3928: managed launch restart and terminal reuse reject late retirement" {
    const t = std.testing;
    var launches = init(t.allocator);
    defer launches.deinit();

    const listener_id: Server.ListenerId = @enumFromInt(1);
    const first = try launches.begin(listener_id, 42);
    try t.expect(launches.liveProcess(first) == null);
    try t.expectError(error.AlreadyManaged, launches.begin(listener_id, 42));

    const running = try launches.restart(first);
    try t.expect(first.launch_id != running.launch_id);
    try t.expect(!launches.retire(first));
    try t.expectError(error.StaleLaunch, launches.restart(first));
    try t.expect(launches.retire(running));

    const reused = try launches.begin(@enumFromInt(2), 42);
    try t.expect(running.launch_id != reused.launch_id);
    try t.expect(!launches.retire(running));
    var wrong_listener = reused;
    wrong_listener.listener_id = listener_id;
    try t.expect(!launches.retire(wrong_listener));
    try t.expect(launches.retire(reused));
}

test "3928: managed spawn reference is transferred only to its exact live reservation" {
    if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const t = std.testing;
    var launches = init(t.allocator);
    defer launches.deinit();
    const first = try launches.begin(@enumFromInt(1), 42);
    const second = try launches.restart(first);

    // The test process supplies a real kernel PID/start-time pair.
    var owned: ?ProcessRef = ProcessRef.capturePosix(@intCast(std.c.getpid())) orelse
        return error.ProcessIdentityUnavailable;
    var reused_pid: ?ProcessRef = owned;
    reused_pid.?.posix.started ^= 1;
    try t.expect(!launches.attach(second, &reused_pid));
    try t.expect(!launches.attach(first, &owned));
    try t.expect(owned != null);
    try t.expect(launches.attach(second, &owned));
    try t.expect(owned == null);
    try t.expect(launches.liveProcess(second) != null);

    const third = try launches.restart(second);
    try t.expect(launches.liveProcess(second) == null);
    try t.expect(launches.liveProcess(third) == null);
    try t.expect(!launches.markEnded(second));

    var fresh = ProcessRef.capturePosix(@intCast(std.c.getpid()));
    try t.expect(launches.attach(third, &fresh));
    const first_epoch: Server.SessionEpoch = @enumFromInt(2);
    const epoch: Server.SessionEpoch = @enumFromInt(3);
    try t.expect(launches.associateVerifiedEpoch(third, null, first_epoch));
    try t.expect(launches.associateVerifiedEpoch(third, first_epoch, epoch));
    try t.expect(!launches.associateVerifiedEpoch(third, null, first_epoch));
    try t.expect(!launches.associateVerifiedEpoch(third, epoch, first_epoch));
    try t.expect(!launches.associateVerifiedEpoch(third, first_epoch, @enumFromInt(4)));
    try t.expectError(error.AssociatedSession, launches.restart(third));
    try t.expect(!launches.retire(third));
    try t.expect(launches.markEnded(third));
    try t.expect(launches.liveProcess(third) == null);
    try t.expect(!launches.associateVerifiedEpoch(third, epoch, @enumFromInt(4)));
    try t.expect(launches.firstEndedKey().?.eql(third));
    try t.expectEqual(@as(?Server.SessionEpoch, epoch), launches.retireAssociated(third).?.verified_epoch);
}

test "managed session revoke matches source incarnation and original MCP flow" {
    if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const t = std.testing;
    var launches = init(t.allocator);
    defer launches.deinit();
    const key = try launches.begin(@enumFromInt(1), 42);
    var process = ProcessRef.capturePosix(@intCast(std.c.getpid()));
    const source: Source = .{ .launch = key, .pipe_id = @enumFromInt(1) };
    try t.expect(!launches.openSource(.{ .launch = key, .pipe_id = @enumFromInt(0) }, &process));
    try t.expect(process != null);
    try t.expect(launches.openSource(source, &process));
    try t.expect(process == null);
    try t.expect(!launches.openSource(source, &process));

    const first: SessionAttestation = .{
        .source = source,
        .thread_id = .{ .bytes = .{'t'} ** 96, .len = 1 },
        .session_id = .{ .bytes = .{'s'} ** 96, .len = 1 },
        .incarnation = 1,
    };
    const original: Server.ManagedMcpFlow = .{ .listener_id = key.listener_id, .terminal_id = key.terminal_id, .id = @enumFromInt(1) };
    const first_binding: BoundSession = .{ .attestation = first, .flow = original };
    try t.expect(!launches.selectOriginalFlow(first_binding));
    try t.expect(launches.attestSession(first) != null);
    try t.expect(launches.selectOriginalFlow(first_binding));
    var different_flow = first_binding;
    different_flow.flow.id = @enumFromInt(2);
    try t.expect(!launches.selectOriginalFlow(different_flow));
    const first_epoch: Server.SessionEpoch = @enumFromInt(1);
    try t.expect(launches.associateVerifiedEpoch(key, null, first_epoch));

    var second = first;
    second.incarnation = 2;
    const superseded = launches.attestSession(second).?;
    try t.expect(superseded.previous.?.eql(first_binding));
    try t.expectEqual(@as(?Server.SessionEpoch, first_epoch), superseded.epoch);
    try t.expect(launches.selectOriginalFlow(.{ .attestation = second, .flow = different_flow.flow }));
    const second_epoch: Server.SessionEpoch = @enumFromInt(2);
    try t.expect(launches.associateVerifiedEpoch(key, null, second_epoch));

    var wrong_source = second;
    wrong_source.source.pipe_id = @enumFromInt(0);
    try t.expect(launches.revokeSession(wrong_source) == null);
    try t.expect(launches.revokeSession(first) == null);
    try t.expect(launches.verifiedEpochLive(key.listener_id, key.terminal_id, second_epoch));
    try t.expectEqual(@as(?Server.SessionEpoch, second_epoch), launches.revokeSession(second).?.epoch);
    try t.expect(launches.attestSession(second) == null);
    try t.expect(!launches.verifiedEpochLive(key.listener_id, key.terminal_id, second_epoch));
    try t.expect(launches.closeSource(source) != null);
    second.incarnation = 3;
    try t.expect(launches.attestSession(second) == null);
}
