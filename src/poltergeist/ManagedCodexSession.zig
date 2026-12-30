//! Session identity for one root on a launcher-owned Codex 0.180.0 stdio
//! connection. The owner must verify the native child and dedicate the
//! pipe to this launch before constructing this state. A Source identifies
//! an already trusted pipe; it is never parsed from a message.
//!
//! The owner serializes calls, keeps this state for the lifetime of the
//! launch, and reserves the numeric request IDs returned by begin. Every
//! thread start/resume must go through begin. A write failure, request
//! timeout or lost transport must call disconnect. Normal TUI traffic and
//! MCP/hook events do not enter this state machine.

const ManagedCodexSession = @This();
const std = @import("std");
const Launch = @import("WebDebuggerLaunch.zig");
const Bus = @import("Bus.zig");

const max_frame_bytes = 1024 * 1024;

pub const PipeId = enum(u64) { _ };

pub const Source = struct {
    launch: Launch.Key,
    pipe_id: PipeId,

    pub fn eql(self: Source, other: Source) bool {
        return self.pipe_id == other.pipe_id and self.launch.eql(other.launch);
    }
};

pub const Id = struct {
    bytes: [96]u8 = @splat(0),
    len: u8,

    pub fn fromText(text: []const u8) ?Id {
        if (text.len == 0 or text.len > 96) return null;
        for (text) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return null;
        }
        var id: Id = .{ .len = @intCast(text.len) };
        @memcpy(id.bytes[0..text.len], text);
        return id;
    }

    pub fn slice(self: *const Id) []const u8 {
        return self.bytes[0..self.len];
    }

    fn eql(self: Id, other: Id) bool {
        return std.mem.eql(u8, self.slice(), other.slice());
    }
};

/// IDs are owned inline. A revoke applies only to this source and
/// incarnation, even if the same root is opened again later.
pub const Attestation = struct {
    source: Source,
    thread_id: Id,
    session_id: Id,
    incarnation: u64,
};

pub const Update = union(enum) {
    none,
    attest: Attestation,
    revoke: Attestation,
};

pub const Intent = union(enum) {
    start,
    resume_root: Id,
};

pub const Begin = union(enum) {
    refused,
    request_id: u32,
    // Beginning a switch revokes the old root. Do not write start/resume
    // until its close has been observed and begin returns a request ID.
    revoke: Attestation,
};

const Pending = struct {
    request_id: u32,
    intent: Intent,
    observed: ?Id = null,

    fn tracked(self: Pending) ?Id {
        return self.observed orelse switch (self.intent) {
            .start => null,
            .resume_root => |id| id,
        };
    }
};

const State = union(enum) {
    idle,
    pending: Pending,
    bound: Attestation,
    retiring: Id,
    ended,
};

source: Source,
state: State = .idle,
last_request: u32 = 0,
last_incarnation: u64 = 0,

pub fn init(source: Source) error{InvalidSource}!ManagedCodexSession {
    if (@intFromEnum(source.pipe_id) == 0 or @intFromEnum(source.launch.listener_id) == 0 or
        @intFromEnum(source.launch.launch_id) == 0 or source.launch.terminal_id == 0 or
        source.launch.terminal_id == Bus.not_a_terminal) return error.InvalidSource;
    return .{ .source = source };
}

/// Ask for a request ID before sending the corresponding stdio request.
/// This gives the writer the only start/resume request allowed in flight.
pub fn begin(self: *ManagedCodexSession, source: Source, intent: Intent) Begin {
    if (!self.source.eql(source)) return .refused;
    switch (self.state) {
        .bound => |old| {
            self.state = .{ .retiring = old.thread_id };
            return .{ .revoke = old };
        },
        .pending => {
            // The previous command could still create a thread.
            self.state = .ended;
            return .refused;
        },
        .retiring, .ended => return .refused,
        .idle => {},
    }
    if (intent == .resume_root) {
        const id = intent.resume_root;
        if (id.len == 0 or id.len > id.bytes.len or Id.fromText(id.slice()) == null) return .refused;
    }
    self.last_request = std.math.add(u32, self.last_request, 1) catch {
        self.state = .ended;
        return .refused;
    };
    self.state = .{ .pending = .{ .request_id = self.last_request, .intent = intent } };
    return .{ .request_id = self.last_request };
}

/// Revoke as soon as the trusted owner decides to switch. An unloaded or
/// closed event for the old root is required before opening another root.
pub fn invalidateSelection(self: *ManagedCodexSession, source: Source) Update {
    if (!self.source.eql(source)) return .none;
    return switch (self.state) {
        .bound => |old| unbind: {
            self.state = .{ .retiring = old.thread_id };
            break :unbind .{ .revoke = old };
        },
        .pending => self.end(),
        else => .none,
    };
}

/// EOF, timeout, process exit, or loss of the exclusive pipe is terminal.
pub fn disconnect(self: *ManagedCodexSession, source: Source) Update {
    if (!self.source.eql(source)) return .none;
    return self.end();
}

pub fn receive(self: *ManagedCodexSession, source: Source, allocator: std.mem.Allocator, frame: []const u8) Update {
    if (!self.source.eql(source) or self.state == .ended) return .none;
    if (frame.len == 0 or frame.len > max_frame_bytes or !std.unicode.utf8ValidateSlice(frame))
        return self.end();
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, frame, .{
        .parse_numbers = false,
        .duplicate_field_behavior = .@"error",
    }) catch return self.end();
    defer parsed.deinit();
    const message = object(parsed.value) orelse return self.end();
    if (message.get("method")) |value| {
        const method = string(value) orelse return self.end();
        return self.notification(message, method);
    }
    return self.response(message);
}

fn response(self: *ManagedCodexSession, message: std.json.ObjectMap) Update {
    const pending = switch (self.state) {
        .pending => |value| value,
        else => return .none,
    };
    const id = message.get("id") orelse return .none;
    if (id != .number_string or id.number_string.len == 0) return .none;
    for (id.number_string) |byte| {
        if (!std.ascii.isDigit(byte)) return .none;
    }
    if ((std.fmt.parseInt(u32, id.number_string, 10) catch return .none) != pending.request_id)
        return .none;
    if (message.get("error") != null) return self.end();

    const result = object(message.get("result")) orelse return self.end();
    const thread = object(result.get("thread")) orelse return self.end();
    const root = rootIdentity(thread) orelse return self.end();
    const status = threadStatus(thread.get("status")) orelse return self.end();
    if (status != .loaded) return self.end();
    if (pending.tracked()) |expected| {
        if (!expected.eql(root.thread_id)) return self.end();
    }
    self.last_incarnation = std.math.add(u64, self.last_incarnation, 1) catch return self.end();
    const attestation: Attestation = .{
        .source = self.source,
        .thread_id = root.thread_id,
        .session_id = root.session_id,
        .incarnation = self.last_incarnation,
    };
    self.state = .{ .bound = attestation };
    return .{ .attest = attestation };
}

const Notice = enum { started, status, closed, removed, turn };

fn notification(self: *ManagedCodexSession, message: std.json.ObjectMap, method: []const u8) Update {
    const kinds = std.StaticStringMap(Notice).initComptime(.{
        .{ "thread/started", .started },
        .{ "thread/status/changed", .status },
        .{ "thread/closed", .closed },
        .{ "thread/archived", .removed },
        .{ "thread/deleted", .removed },
        .{ "turn/started", .turn },
    });
    const kind = kinds.get(method) orelse return .none;
    if (message.get("id") != null) return self.end();
    const params = object(message.get("params")) orelse return self.end();
    if (kind == .started) {
        const thread = object(params.get("thread")) orelse return self.end();
        const root = rootIdentity(thread) orelse return self.end();
        return self.observeRoot(root.thread_id);
    }

    const text = string(params.get("threadId")) orelse return self.end();
    const id = Id.fromText(text) orelse return self.end();
    switch (kind) {
        .started => unreachable,
        .turn => return self.observeRoot(id),
        .closed => return self.closedRoot(id),
        .removed => return if (self.state == .pending or self.matchesRoot(id)) self.end() else .none,
        .status => return switch (threadStatus(params.get("status")) orelse return self.end()) {
            .loaded => self.observeRoot(id),
            .not_loaded => self.closedRoot(id),
            .failed => if (self.state == .pending or self.matchesRoot(id)) self.end() else .none,
        },
    }
}

// A notice can narrow the pending identity or invalidate the chosen root.
// Only a matching command response can publish an attestation.
fn observeRoot(self: *ManagedCodexSession, id: Id) Update {
    switch (self.state) {
        .pending => |*pending| {
            if (pending.tracked()) |tracked| {
                if (!tracked.eql(id)) return self.end();
            }
            pending.observed = id;
        },
        .bound, .retiring => if (!self.matchesRoot(id)) return self.end(),
        .idle => return self.end(),
        .ended => {},
    }
    return .none;
}

fn matchesRoot(self: *const ManagedCodexSession, id: Id) bool {
    return switch (self.state) {
        .pending => |pending| if (pending.tracked()) |tracked| tracked.eql(id) else false,
        .bound => |current| current.thread_id.eql(id),
        .retiring => |retired| retired.eql(id),
        .idle, .ended => false,
    };
}

fn closedRoot(self: *ManagedCodexSession, id: Id) Update {
    // A start response can be delayed behind a close notification even
    // before the server has introduced the new root. Do not let that
    // response activate a potentially retired thread.
    if (self.state == .pending) return self.end();
    if (!self.matchesRoot(id)) return .none;
    return switch (self.state) {
        .bound => |old| revoked: {
            self.state = .idle;
            break :revoked .{ .revoke = old };
        },
        .retiring => settled: {
            self.state = .idle;
            break :settled .none;
        },
        else => unreachable,
    };
}

fn end(self: *ManagedCodexSession) Update {
    const old = self.state;
    self.state = .ended;
    return switch (old) {
        .bound => |attestation| .{ .revoke = attestation },
        else => .none,
    };
}

fn object(value: ?std.json.Value) ?std.json.ObjectMap {
    const given = value orelse return null;
    return if (given == .object) given.object else null;
}

fn string(value: ?std.json.Value) ?[]const u8 {
    const given = value orelse return null;
    return if (given == .string) given.string else null;
}

const Root = struct { thread_id: Id, session_id: Id };

fn rootIdentity(thread: std.json.ObjectMap) ?Root {
    // Equality is a conservative prerequisite, not proof of a root:
    // Codex 0.180.0 can return equal IDs for a fork with forkedFromId.
    for ([_][]const u8{ "forkedFromId", "parentThreadId", "attachedToThreadId" }) |key| {
        if (thread.get(key)) |value| {
            if (value != .null) return null;
        }
    }
    const thread_id = Id.fromText(string(thread.get("id")) orelse return null) orelse return null;
    const session_id = Id.fromText(string(thread.get("sessionId")) orelse return null) orelse return null;
    if (!thread_id.eql(session_id)) return null;
    return .{ .thread_id = thread_id, .session_id = session_id };
}

const ThreadStatus = enum { loaded, not_loaded, failed };

fn threadStatus(value: ?std.json.Value) ?ThreadStatus {
    const status = object(value) orelse return null;
    const name = string(status.get("type")) orelse return null;
    if (std.mem.eql(u8, name, "idle") or std.mem.eql(u8, name, "active")) return .loaded;
    if (std.mem.eql(u8, name, "notLoaded")) return .not_loaded;
    if (std.mem.eql(u8, name, "systemError")) return .failed;
    return null;
}

const test_source: Source = .{
    .launch = .{ .listener_id = @enumFromInt(1), .terminal_id = 2, .launch_id = @enumFromInt(3) },
    .pipe_id = @enumFromInt(4),
};
const test_reply =
    \\{"id":1,"result":{"thread":{"id":"root","sessionId":"root","status":{"type":"idle"}}}}
;
const test_started =
    \\{"method":"thread/started","params":{"thread":{"id":"root","sessionId":"root","status":{"type":"idle"}}}}
;
const test_closed =
    \\{"method":"thread/closed","params":{"threadId":"root"}}
;

test "Managed Codex session attests only a matching response on the registered pipe" {
    const t = std.testing;
    const alloc = t.allocator;
    var state = try init(test_source);
    try t.expectEqual(@as(u32, 1), state.begin(test_source, .start).request_id);
    const other: Source = .{ .launch = test_source.launch, .pipe_id = @enumFromInt(5) };
    try t.expect(state.receive(other, alloc, test_reply) == .none);
    try t.expect(state.receive(test_source, alloc, test_started) == .none);
    try t.expect(state.receive(test_source, alloc,
        \\{"id":2,"result":{"thread":{"id":"root","sessionId":"root","status":{"type":"idle"}}}}
    ) == .none);
    const proof = state.receive(test_source, alloc, test_reply).attest;
    try t.expect(proof.source.eql(test_source));
    try t.expectEqualStrings("root", proof.thread_id.slice());
    try t.expectEqualStrings("root", proof.session_id.slice());
    try t.expectEqual(@as(u64, 1), proof.incarnation);
    try t.expect(state.receive(test_source, alloc, test_reply) == .none);
    try t.expectEqualDeep(proof, state.disconnect(test_source).revoke);
    try t.expect(state.receive(test_source, alloc, test_reply) == .none);
}

test "Managed Codex session rejects forks even when the two IDs are equal" {
    const t = std.testing;
    for ([_][]const u8{
        // v0.180.0 can make a fork its own session root while retaining forkedFromId.
        \\{"id":1,"result":{"thread":{"id":"fork","sessionId":"fork","forkedFromId":"older","status":{"type":"idle"}}}}
        ,
        \\{"id":1,"result":{"thread":{"id":"child","sessionId":"child","parentThreadId":"older","status":{"type":"idle"}}}}
        ,
        \\{"id":1,"result":{"thread":{"id":"child","sessionId":"older","status":{"type":"idle"}}}}
        ,
        \\{"id":1,"result":{"thread":{"id":"root","sessionId":"root","status":{"type":"notLoaded"}}}}
        ,
    }) |invalid| {
        var state = try init(test_source);
        _ = state.begin(test_source, .start);
        try t.expect(state.receive(test_source, t.allocator, invalid) == .none);
        try t.expect(state.begin(test_source, .start) == .refused);
    }
}

test "Managed Codex session revokes before rotation and ignores a late response after close" {
    const t = std.testing;
    const alloc = t.allocator;
    var state = try init(test_source);
    _ = state.begin(test_source, .start);
    const old = state.receive(test_source, alloc, test_reply).attest;
    try t.expectEqualDeep(old, state.invalidateSelection(test_source).revoke);
    try t.expect(state.begin(test_source, .start) == .refused);
    try t.expect(state.receive(test_source, alloc, test_closed) == .none);
    try t.expectEqual(@as(u32, 2), state.begin(test_source, .start).request_id);
    const next = state.receive(test_source, alloc,
        \\{"id":2,"result":{"thread":{"id":"next","sessionId":"next","status":{"type":"active"}}}}
    ).attest;
    try t.expectEqual(@as(u64, 2), next.incarnation);
    try t.expect(state.receive(test_source, alloc, test_closed) == .none);
    try t.expectEqualDeep(next, state.disconnect(test_source).revoke);

    var pending = try init(test_source);
    _ = pending.begin(test_source, .start);
    try t.expect(pending.receive(test_source, alloc, test_closed) == .none);
    try t.expect(pending.receive(test_source, alloc, test_reply) == .none);
    try t.expect(pending.begin(test_source, .start) == .refused);
}

test "Managed Codex session revokes on evidence of another loaded thread" {
    const t = std.testing;
    const alloc = t.allocator;
    var state = try init(test_source);
    _ = state.begin(test_source, .start);
    const root = state.receive(test_source, alloc, test_reply).attest;
    try t.expectEqualDeep(root, state.receive(test_source, alloc,
        \\{"method":"turn/started","params":{"threadId":"another"}}
    ).revoke);
    try t.expect(state.begin(test_source, .start) == .refused);
}
