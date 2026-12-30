//! Internal App-to-preparer handoff for an explicitly managed squad tab.
//! No field in this request or result is an MCP authentication credential.

const std = @import("std");
const Allocator = std.mem.Allocator;
const agent_cli = @import("agent_cli.zig");
const ListenerId = @import("Server.zig").ListenerId;

pub const cli = "codex";
pub const timeout_ms = 20_000;

/// App owns one reference; the trusted preparer owns another. Every
/// string is copied into an arena independent of App. A worker must
/// return through a live main-thread owner and never retain the App.
pub const Request = struct {
    refs: std.atomic.Value(usize) = .init(1),
    cancelled: std.atomic.Value(bool) = .init(false),
    arena: std.heap.ArenaAllocator,
    worker_started: std.Io.Timestamp,
    scope: Scope,

    pub const Scope = struct {
        source: u64,
        task: u64,
        member: []const u8,
        group: []const u8,
        role: []const u8,
        cwd: []const u8,
        home: []const u8,
        search_path: []const u8,
        adapter: []const u8,
        adapter_request: []const u8,
        developer_instructions_arg: []const u8,
        listener: ListenerId,
        deadline_ms: u64,

        pub fn eql(self: Scope, other: Scope) bool {
            const equal = std.mem.eql;
            return self.source == other.source and self.task == other.task and
                self.listener == other.listener and
                equal(u8, self.member, other.member) and equal(u8, self.group, other.group) and
                equal(u8, self.role, other.role) and equal(u8, self.cwd, other.cwd) and
                equal(u8, self.home, other.home) and equal(u8, self.search_path, other.search_path) and
                equal(u8, self.adapter, other.adapter) and equal(u8, self.adapter_request, other.adapter_request) and
                equal(u8, self.developer_instructions_arg, other.developer_instructions_arg);
        }
    };

    pub fn create(scope: Scope) !*Request {
        const alloc = std.heap.page_allocator;
        const self = try alloc.create(Request);
        errdefer alloc.destroy(self);
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const a = arena.allocator();
        self.* = .{
            .arena = undefined,
            .worker_started = .now(@import("../global.zig").io(), .awake),
            .scope = .{
                .source = scope.source,
                .task = scope.task,
                .member = try a.dupe(u8, scope.member),
                .group = try a.dupe(u8, scope.group),
                .role = try a.dupe(u8, scope.role),
                .cwd = try a.dupe(u8, scope.cwd),
                .home = try a.dupe(u8, scope.home),
                .search_path = try a.dupe(u8, scope.search_path),
                .adapter = try a.dupe(u8, scope.adapter),
                .adapter_request = try a.dupe(u8, scope.adapter_request),
                .developer_instructions_arg = try a.dupe(u8, scope.developer_instructions_arg),
                .listener = scope.listener,
                .deadline_ms = scope.deadline_ms,
            },
        };
        self.arena = arena;
        return self;
    }

    /// Usable off-main, including while the App has no pending tick.
    pub fn shouldCancel(self: *const Request, io: std.Io) bool {
        return self.cancelled.load(.acquire) or
            self.worker_started.untilNow(io, .awake).toMilliseconds() >= timeout_ms;
    }

    /// Returns the prior App reference only for the identical live object.
    pub fn take(slot: *?*Request, expected: *Request) ?*Request {
        if (slot.* != expected) return null;
        slot.* = null;
        return expected;
    }

    pub fn retain(self: *Request) *Request {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn release(self: *Request) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.arena.deinit();
        std.heap.page_allocator.destroy(self);
    }
};

/// Constructed only by the trusted preparation transport. It must reverify
/// the effective adapter, execute only that adapter, resolve the actual
/// native Codex executable (no script/wrapper), and attest this exact result.
/// Borrowed by App only for completion; the transport owns all these bytes.
pub const Result = struct {
    request: *Request,
    adapter: []const u8,
    native_executable: []const u8,
    launch: agent_cli.Launch,
    verification: ?Verification = null,

    /// Only the trusted preparation transport constructs this after it
    /// has independently verified the native binary, protected exec path
    /// and capabilities. Both values come from trusted inputs, never
    /// from the launch response. Borrowed until App completion returns.
    pub const Verification = struct {
        hook_argv: []const []const u8,
        developer_instructions_arg: []const u8,
    };

    pub fn argv(self: Result, arena: Allocator) ![]const [:0]const u8 {
        const verified = self.verification orelse return error.ManagedAdapterCapabilityUnverified;
        if (!std.mem.eql(u8, self.adapter, self.request.scope.adapter) or
            !std.fs.path.isAbsolutePosix(self.native_executable) or self.launch.env.len != 0 or
            self.launch.auto_approve or !self.launch.hooks or self.launch.hooks_heard != .first_turn)
            return error.ManagedAdapterResultUnsupported;

        if (verified.hook_argv.len % 2 != 0) return error.ManagedAdapterCapabilityUnverified;
        var index: usize = 0;
        while (index < verified.hook_argv.len) : (index += 2) {
            if (!std.mem.eql(u8, verified.hook_argv[index], "-c") or
                !std.mem.startsWith(u8, verified.hook_argv[index + 1], "hooks."))
                return error.ManagedAdapterCapabilityUnverified;
        }

        const args = self.launch.argv;
        if (args.len != 4 + verified.hook_argv.len or verified.hook_argv.len == 0 or
            !std.mem.eql(u8, args[0], cli) or !std.mem.eql(u8, args[1], "--no-daemon") or
            !std.mem.eql(u8, args[2], "-c") or
            !std.mem.eql(u8, verified.developer_instructions_arg, self.request.scope.developer_instructions_arg) or
            !std.mem.eql(u8, args[3], verified.developer_instructions_arg))
            return error.ManagedAdapterArgumentsUnsupported;
        for (args[4..], verified.hook_argv) |arg, expected| {
            if (!std.mem.eql(u8, arg, expected)) return error.ManagedAdapterArgumentsUnsupported;
        }

        const out = try arena.alloc([:0]const u8, self.launch.argv.len);
        out[0] = try arena.dupeZ(u8, self.native_executable);
        for (out[1..], self.launch.argv[1..]) |*dest, arg| dest.* = try arena.dupeZ(u8, arg);
        return out;
    }
};

/// Mirrors Codex adapter.py toml_string, which uses json.dumps with
/// ensure_ascii=False and adds an explicit escape for DEL.
pub fn developerInstructionsArg(arena: Allocator, instructions: []const u8) ![]const u8 {
    if (!std.unicode.utf8ValidateSlice(instructions)) return error.ManagedInvalidInstructions;
    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    try writer.writeAll("developer_instructions=\"");
    for (instructions) |byte| switch (byte) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        0x08 => try writer.writeAll("\\b"),
        '\t' => try writer.writeAll("\\t"),
        '\n' => try writer.writeAll("\\n"),
        0x0c => try writer.writeAll("\\f"),
        '\r' => try writer.writeAll("\\r"),
        0x00...0x07, 0x0b, 0x0e...0x1f, 0x7f => try writer.print("\\u00{x:0>2}", .{byte}),
        else => try writer.writeByte(byte),
    };
    try writer.writeByte('"');
    return out.written();
}

test "3928: managed seat preparation owns its snapshot and checks exact instruction and hook arguments" {
    const t = std.testing;
    var member = [_]u8{'a'};
    const request = try Request.create(.{
        .source = 7,
        .task = 9,
        .member = &member,
        .group = "workers",
        .role = "worker",
        .cwd = "/work",
        .home = "/home",
        .search_path = "/bin",
        .adapter = "/bundle/adapter",
        .adapter_request = "{}",
        .developer_instructions_arg = "developer_instructions=\"任务😀\\u007f\"",
        .listener = @enumFromInt(1),
        .deadline_ms = 100,
    });
    defer request.release();
    const worker = request.retain();
    defer worker.release();
    member[0] = 'b';
    try t.expectEqualStrings("a", worker.scope.member);
    request.cancelled.store(true, .release);
    try t.expect(worker.shouldCancel(t.io));
    const unrelated = try Request.create(worker.scope);
    defer unrelated.release();
    var slot: ?*Request = request;
    try t.expect(Request.take(&slot, unrelated) == null);
    try t.expect(Request.take(&slot, worker) == request);
    try t.expect(Request.take(&slot, worker) == null);

    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var result: Result = .{
        .request = worker,
        .adapter = "/bundle/adapter",
        .native_executable = "/bin/codex",
        .launch = .{
            .argv = &.{ "codex", "-c" },
            .env = &.{},
            .summary = null,
            .notes = &.{},
            .hooks = true,
            .hooks_heard = .first_turn,
        },
    };
    try t.expectError(error.ManagedAdapterCapabilityUnverified, result.argv(arena.allocator()));
    const expected = try developerInstructionsArg(arena.allocator(), "任务😀\x7f");
    try t.expectEqualStrings(worker.scope.developer_instructions_arg, expected);
    const hooks = [_][]const u8{ "-c", "hooks.state={}" };
    result.verification = .{ .hook_argv = &hooks, .developer_instructions_arg = expected };
    try t.expectError(error.ManagedAdapterArgumentsUnsupported, result.argv(arena.allocator()));
    result.launch.argv = &.{ "codex", "--no-daemon", "-c", expected, "-c", "hooks.state={}" };
    try t.expectEqualStrings("/bin/codex", (try result.argv(arena.allocator()))[0]);
    result.launch.argv = &.{ "codex", "--no-daemon", "-c", "developer_instructions=\"tampered\"", "-c", "hooks.state={}" };
    try t.expectError(error.ManagedAdapterArgumentsUnsupported, result.argv(arena.allocator()));
    result.launch.argv = &.{ "codex", "--no-daemon", "-c", expected, "-c", "hooks.state={}", "--approve-for-me" };
    try t.expectError(error.ManagedAdapterArgumentsUnsupported, result.argv(arena.allocator()));
}
