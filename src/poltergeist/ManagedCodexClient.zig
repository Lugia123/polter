//! Worker-only owner of a dedicated, verified Codex app-server child and its
//! private JSONL stdio. Each invocation selects at most one root. This is
//! not a TUI client, a user-input/approval path, or evidence of an MCP flow.

const std = @import("std");
const builtin = @import("builtin");
const Session = @import("ManagedCodexSession.zig");
const Launch = @import("WebDebuggerLaunch.zig");
const process_info = @import("process_info.zig");

const Clock = std.Io.Clock.Timestamp;
const max_frame = 1024 * 1024;
const max_output = 64 * 1024;
const poll_interval_ms = 20;
const initialize_id = 0;
var next_pipe = std.atomic.Value(u64).init(1);

const Darwin = struct {
    extern "c" fn getpgid(std.c.pid_t) std.c.pid_t;
};

pub const Cancellation = struct {
    requested: std.atomic.Value(bool) = .init(false),

    pub fn request(self: *Cancellation) void {
        self.requested.store(true, .release);
    }

    pub fn isRequested(self: *const Cancellation) bool {
        return self.requested.load(.acquire);
    }
};

pub const ProcessIdentity = struct {
    pid: u64,
    started: u64,

    fn isLive(self: ProcessIdentity) bool {
        const observed = process_info.of(self.pid) orelse return false;
        return !observed.zombie and observed.started == self.started;
    }
};

/// These callbacks belong to the approved native launcher. Preflight verifies
/// the exact executable and effective configuration for the fixed argv.
/// The executable path must remain protected from replacement through exec.
/// Only the app-server may use the authority pipe: no shared/secondary
/// endpoint and no authority descriptors inherited by its descendants.
/// Child verifies the running image of the
/// OS-returned process using stable kernel identity and pinned signing policy.
/// Both must check cancellation and honor the plan's absolute deadline.
pub const Verifier = struct {
    context: *anyopaque,
    preflight: *const fn (*anyopaque, *const LaunchPlan, []const []const u8, *const Cancellation) bool,
    child: *const fn (*anyopaque, *const LaunchPlan, ProcessIdentity, *const Cancellation) bool,
};

pub const LaunchPlan = struct {
    launch: Launch.Key,
    native_executable: []const u8,
    cwd: []const u8,
    environment: *const std.process.Environ.Map,
    intent: Session.Intent,
    deadline: Clock,
    operation_timeout: std.Io.Duration,
    verifier: Verifier,
};

pub const Event = union(enum) {
    attest: Session.Attestation,
    revoke: Session.Attestation,
    closed: Session.Source,
};

/// Callbacks are invoked in order on the worker and must be nonblocking.
/// opened(true) transfers the reference to the receiver. On false the
/// worker releases it. The worker always owns and reaps the actual child.
/// After accepted opened, exactly one closed is sent, after any revoke.
pub const Sink = struct {
    context: *anyopaque,
    opened: *const fn (*anyopaque, Session.Source, Launch.ProcessRef) bool,
    event: *const fn (*anyopaque, Event) void,
};

/// The owner keeps the inputs alive until run returns. A new child needs its
/// own Launch.Key. Call on a dedicated macOS worker, never on the App thread.
pub fn run(
    io: std.Io,
    allocator: std.mem.Allocator,
    plan_or_none: ?LaunchPlan,
    cancellation: *const Cancellation,
    sink: Sink,
) !void {
    if (comptime builtin.os.tag != .macos) return error.UnsupportedPlatform;
    const plan = plan_or_none orelse return error.UntrustedLaunch;
    if (!validPath(plan.native_executable) or !validPath(plan.cwd) or plan.deadline.clock != .awake or
        plan.operation_timeout.nanoseconds <= 0 or !validIntent(plan.intent))
        return error.InvalidLaunchPlan;
    try checkBudget(io, plan.deadline, cancellation);
    // Reject structurally invalid launch keys before any process creation.
    const source: Session.Source = .{ .launch = plan.launch, .pipe_id = try newPipeId() };
    var session = try Session.init(source);

    const argv = [_][]const u8{ plan.native_executable, "app-server", "--listen", "stdio://" };
    if (!plan.verifier.preflight(plan.verifier.context, &plan, &argv, cancellation))
        return error.UntrustedLaunch;
    try checkBudget(io, plan.deadline, cancellation);

    var child = try std.process.spawn(io, .{
        .argv = &argv,
        .cwd = .{ .path = plan.cwd },
        .environ_map = plan.environment,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = 0,
    });
    defer stopAndReap(io, &child);
    try checkBudget(io, plan.deadline, cancellation);

    const pid = child.id orelse return error.InvalidChild;
    if (pid <= 1 or Darwin.getpgid(pid) != pid) return error.InvalidChild;
    const input = child.stdin orelse return error.InvalidPipe;
    const output = child.stdout orelse return error.InvalidPipe;
    if (input.handle == output.handle) return error.InvalidPipe;
    try configurePipe(input.handle, true);
    try configurePipe(output.handle, false);

    var owned: ?Launch.ProcessRef = Launch.ProcessRef.capturePosix(@intCast(pid)) orelse
        return error.ChildExited;
    defer if (owned) |*ref| ref.deinit();
    const sampled = owned.?.posix;
    const process: ProcessIdentity = .{ .pid = sampled.pid, .started = sampled.started };
    if (!plan.verifier.child(plan.verifier.context, &plan, process, cancellation))
        return error.UntrustedChild;
    try checkBudget(io, plan.deadline, cancellation);
    if (!process.isLive()) return error.ChildExited;

    const inbound = try allocator.alloc(u8, max_frame);
    defer allocator.free(inbound);
    const outbound = try allocator.alloc(u8, max_output);
    defer allocator.free(outbound);
    if (!sink.opened(sink.context, source, owned.?)) return error.SourceRefused;
    owned = null;
    var worker: Worker = .{
        .io = io,
        .allocator = allocator,
        .plan = &plan,
        .cancellation = cancellation,
        .sink = sink,
        .process = process,
        .session = &session,
        .inbound = inbound,
        .outbound = .{ .buffer = outbound },
        .deadline = operationDeadline(io, &plan),
    };
    defer {
        worker.publishUpdate(session.disconnect(source));
        closePipes(io, &child);
        sink.event(sink.context, .{ .closed = source });
    }
    try worker.outbound.queue(.{
        .id = initialize_id,
        .method = "initialize",
        .params = .{ .clientInfo = .{ .name = "polter-managed", .version = "1" } },
    });
    return worker.drive(input.handle, output.handle);
}

fn validPath(path: []const u8) bool {
    if (path.len >= std.fs.max_path_bytes or !std.fs.path.isAbsolutePosix(path) or
        std.mem.findScalar(u8, path, 0) != null or !std.unicode.utf8ValidateSlice(path)) return false;
    var components = std.mem.tokenizeScalar(u8, path, '/');
    while (components.next()) |part| {
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

fn validIntent(intent: Session.Intent) bool {
    return switch (intent) {
        .start => true,
        .resume_root => |id| id.len != 0 and id.len <= id.bytes.len and
            Session.Id.fromText(id.slice()) != null,
    };
}

fn newPipeId() !Session.PipeId {
    var candidate = next_pipe.load(.monotonic);
    while (candidate != 0) {
        if (next_pipe.cmpxchgWeak(candidate, candidate +% 1, .monotonic, .monotonic)) |actual| {
            candidate = actual;
        } else return @enumFromInt(candidate);
    }
    return error.PipeIdsExhausted;
}

fn checkBudget(io: std.Io, deadline: Clock, cancellation: *const Cancellation) !void {
    if (cancellation.isRequested()) return error.Canceled;
    if (Clock.now(io, .awake).compare(.gte, deadline)) return error.Expired;
}

fn operationDeadline(io: std.Io, plan: *const LaunchPlan) Clock {
    const now = Clock.now(io, .awake).raw.nanoseconds;
    const candidate = std.math.add(i96, now, plan.operation_timeout.nanoseconds) catch
        return plan.deadline;
    return .{
        .clock = .awake,
        .raw = .{ .nanoseconds = @min(candidate, plan.deadline.raw.nanoseconds) },
    };
}

fn configurePipe(fd: std.c.fd_t, writer: bool) !void {
    if (fd <= 2) return error.InvalidPipe;
    const descriptor_flags = std.c.fcntl(fd, std.c.F.GETFD);
    const status = std.c.fcntl(fd, std.c.F.GETFL);
    const nonblocking: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
    if (descriptor_flags < 0 or descriptor_flags & 1 == 0 or status < 0 or
        std.c.fcntl(fd, std.c.F.SETFL, status | nonblocking) < 0)
        return error.InvalidPipe;
    if (writer and (std.c.fcntl(fd, std.c.F.SETNOSIGPIPE, @as(c_int, 1)) < 0 or
        std.c.fcntl(fd, std.c.F.GETNOSIGPIPE) != 1)) return error.InvalidPipe;
}

fn closePipes(io: std.Io, child: *std.process.Child) void {
    if (child.stdin) |pipe| pipe.close(io);
    child.stdin = null;
    if (child.stdout) |pipe| pipe.close(io);
    child.stdout = null;
}

fn signalKill(pid: std.c.pid_t) void {
    while (std.posix.errno(std.c.kill(pid, .KILL)) == .INTR) {}
}

fn stopAndReap(io: std.Io, child: *std.process.Child) void {
    closePipes(io, child);
    const pid = child.id orelse return;
    if (pid > 1) {
        // The worker still owns the unreaped original PID. Only signal a
        // group when that exact child is still its leader.
        if (Darwin.getpgid(pid) == pid) signalKill(-pid);
        signalKill(pid);
    }
    // Reaping cannot defer the revoke/closed events. At this point those
    // have been delivered and no other thread owns this child's wait.
    var status: c_int = 0;
    while (std.posix.errno(std.c.waitpid(pid, &status, 0)) == .INTR) {}
    child.id = null;
}

const Outbound = struct {
    buffer: []u8,
    offset: usize = 0,
    len: usize = 0,

    fn pending(self: Outbound) bool {
        return self.offset < self.len;
    }

    fn queue(self: *Outbound, value: anytype) !void {
        if (self.pending()) return error.UnexpectedResponse;
        var writer: std.Io.Writer = .fixed(self.buffer);
        try std.json.Stringify.value(value, .{}, &writer);
        try writer.writeByte('\n');
        self.offset = 0;
        self.len = writer.buffered().len;
    }

    fn write(self: *Outbound, fd: std.c.fd_t) !void {
        const bytes = self.buffer[self.offset..self.len];
        const n = std.c.write(fd, bytes.ptr, bytes.len);
        switch (std.posix.errno(n)) {
            .SUCCESS => if (n > 0) {
                self.offset += @intCast(n);
            } else return error.WriteFailed,
            .INTR, .AGAIN => {},
            else => return error.WriteFailed,
        }
    }
};

const Envelope = union(enum) {
    server_request,
    notification,
    response: struct { id: ?u32, result: ?std.json.Value },
};

fn object(value: ?std.json.Value) ?std.json.ObjectMap {
    const item = value orelse return null;
    return if (item == .object) item.object else null;
}

fn string(value: ?std.json.Value) ?[]const u8 {
    const item = value orelse return null;
    return if (item == .string) item.string else null;
}

fn numericId(value: std.json.Value) ?u32 {
    if (value != .number_string or value.number_string.len == 0) return null;
    for (value.number_string) |digit| if (!std.ascii.isDigit(digit)) return null;
    return std.fmt.parseInt(u32, value.number_string, 10) catch null;
}

fn classify(message: std.json.ObjectMap) !Envelope {
    const id = message.get("id");
    const result = message.get("result");
    const failure = message.get("error");
    const protocol_fields: usize = if (message.get("jsonrpc")) |version| blk: {
        if (!std.mem.eql(u8, string(version) orelse return error.InvalidFrame, "2.0"))
            return error.InvalidFrame;
        break :blk 1;
    } else 0;
    if (message.get("method")) |method| {
        if (result != null or failure != null or (string(method) orelse return error.InvalidFrame).len == 0)
            return error.InvalidFrame;
        const params = message.contains("params");
        if (message.count() != 1 + protocol_fields + @intFromBool(params) + @intFromBool(id != null))
            return error.InvalidFrame;
        if (id) |request_id| {
            if (request_id != .string and numericId(request_id) == null) return error.InvalidFrame;
            return .server_request;
        }
        return .notification;
    }
    if (message.count() != 2 + protocol_fields or (result != null) == (failure != null))
        return error.InvalidFrame;
    if (failure != null and object(failure) == null) return error.InvalidFrame;
    const response_id = id orelse return error.InvalidFrame;
    const number = numericId(response_id);
    if (number == null and response_id != .string) return error.InvalidFrame;
    return .{ .response = .{ .id = number, .result = result } };
}

fn validInitialize(result: ?std.json.Value) bool {
    const fields = object(result) orelse return false;
    for ([_][]const u8{ "codexHome", "platformFamily", "platformOs", "userAgent" }) |key| {
        if (string(fields.get(key)) == null) return false;
    }
    return true;
}

const Worker = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    plan: *const LaunchPlan,
    cancellation: *const Cancellation,
    sink: Sink,
    process: ProcessIdentity,
    session: *Session,
    inbound: []u8,
    inbound_len: usize = 0,
    outbound: Outbound,
    deadline: Clock,
    phase: enum { initialize, initialized_write, root, active } = .initialize,
    request_id: ?u32 = null,
    attestation_published: bool = false,

    fn publishUpdate(self: *Worker, update: Session.Update) void {
        switch (update) {
            .none => {},
            .attest => |proof| {
                self.attestation_published = true;
                self.sink.event(self.sink.context, .{ .attest = proof });
            },
            .revoke => |proof| if (self.attestation_published) {
                self.attestation_published = false;
                self.sink.event(self.sink.context, .{ .revoke = proof });
            },
        }
    }

    fn check(self: *const Worker) !void {
        try checkBudget(self.io, self.deadline, self.cancellation);
        if (!self.process.isLive()) return error.ChildExited;
    }

    fn drive(self: *Worker, input: std.c.fd_t, output: std.c.fd_t) !void {
        var chunk: [16 * 1024]u8 = undefined;
        while (true) {
            try self.check();
            var descriptors = [_]std.c.pollfd{
                .{ .fd = output, .events = std.c.POLL.IN, .revents = 0 },
                .{ .fd = if (self.outbound.pending()) input else -1, .events = std.c.POLL.OUT, .revents = 0 },
            };
            const left_ns = self.deadline.raw.nanoseconds - Clock.now(self.io, .awake).raw.nanoseconds;
            if (left_ns <= 0) return error.Expired;
            const wait_ms: c_int = @intCast(@min(poll_interval_ms, 1 + @divTrunc(left_ns - 1, std.time.ns_per_ms)));
            const count = std.c.poll(&descriptors, descriptors.len, wait_ms);
            switch (std.posix.errno(count)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return error.PollFailed,
            }
            try self.check();
            const write_events = descriptors[1].revents;
            if (write_events & (std.c.POLL.ERR | std.c.POLL.HUP | std.c.POLL.NVAL) != 0)
                return error.PipeClosed;
            if (write_events & std.c.POLL.OUT != 0) {
                try self.outbound.write(input);
                if (self.phase == .initialized_write and !self.outbound.pending())
                    try self.startRoot();
            }

            const read_events = descriptors[0].revents;
            if (read_events & (std.c.POLL.ERR | std.c.POLL.NVAL) != 0) return error.ReadFailed;
            if (read_events & (std.c.POLL.IN | std.c.POLL.HUP) == 0) continue;
            const n = std.c.read(output, &chunk, chunk.len);
            switch (std.posix.errno(n)) {
                .SUCCESS => if (n > 0) {
                    try self.acceptBytes(chunk[0..@intCast(n)]);
                } else return if (self.inbound_len == 0) error.PipeClosed else error.TruncatedFrame,
                .INTR, .AGAIN => {},
                else => return error.ReadFailed,
            }
        }
    }

    fn acceptBytes(self: *Worker, bytes: []const u8) !void {
        var remaining = bytes;
        while (remaining.len != 0) {
            const newline = std.mem.findScalar(u8, remaining, '\n');
            const length = newline orelse remaining.len;
            if (length > self.inbound.len - self.inbound_len) return error.FrameTooLarge;
            @memcpy(self.inbound[self.inbound_len..][0..length], remaining[0..length]);
            self.inbound_len += length;
            if (newline == null) return;
            try self.check();
            try self.acceptFrame(self.inbound[0..self.inbound_len]);
            self.inbound_len = 0;
            remaining = remaining[length + 1 ..];
        }
    }

    fn acceptFrame(self: *Worker, frame: []const u8) !void {
        if (frame.len == 0 or !std.unicode.utf8ValidateSlice(frame)) return error.InvalidFrame;
        const parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, frame, .{
            .parse_numbers = false,
            .duplicate_field_behavior = .@"error",
        });
        defer parsed.deinit();
        switch (try classify(object(parsed.value) orelse return error.InvalidFrame)) {
            .server_request => return error.UnsupportedServerRequest,
            .notification => {
                const update = self.session.receive(self.session.source, self.allocator, frame);
                self.publishUpdate(update);
                if (update == .revoke or self.session.state == .ended) return error.SessionEnded;
            },
            .response => |reply| {
                if (self.outbound.pending()) return error.UnexpectedResponse;
                switch (self.phase) {
                    .initialize => {
                        if (reply.id == null or reply.id.? != initialize_id or !validInitialize(reply.result))
                            return error.InitializeRejected;
                        try self.outbound.queue(.{ .method = "initialized" });
                        self.phase = .initialized_write;
                    },
                    .root => {
                        if (reply.id == null or reply.id != self.request_id or reply.result == null)
                            return error.UnexpectedResponse;
                        const proof = self.session.receive(self.session.source, self.allocator, frame);
                        if (proof != .attest) return error.SessionRejected;
                        // Only notify after rechecking exit, cancellation and
                        // the request deadline following frame validation.
                        try self.check();
                        self.publishUpdate(proof);
                        self.phase = .active;
                        self.deadline = self.plan.deadline;
                    },
                    .initialized_write, .active => return error.UnexpectedResponse,
                }
            },
        }
    }

    fn startRoot(self: *Worker) !void {
        try self.check();
        const id = switch (self.session.begin(self.session.source, self.plan.intent)) {
            .request_id => |id| id,
            else => return error.SessionRejected,
        };
        switch (self.plan.intent) {
            .start => try self.outbound.queue(.{
                .id = id,
                .method = "thread/start",
                .params = .{ .cwd = self.plan.cwd },
            }),
            .resume_root => |root| try self.outbound.queue(.{
                .id = id,
                .method = "thread/resume",
                .params = .{ .threadId = root.slice(), .excludeTurns = true, .cwd = self.plan.cwd },
            }),
        }
        self.request_id = id;
        self.phase = .root;
        self.deadline = operationDeadline(self.io, self.plan);
    }
};
