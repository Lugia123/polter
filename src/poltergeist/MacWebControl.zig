//! The App half of the signed native rendezvous. One worker owns the public
//! Mach client. Server workers alone access their borrowed Unix descriptors.
const Control = @This();
const std = @import("std");
const Server = @import("Server.zig");
const c = @import("web-host-control-c");

const io = std.Io.Threaded.global_single_threaded;
const alloc = std.heap.page_allocator;
const Message = c.struct_polter_web_control_message;
const Secret = [c.POLTER_WEB_CONTROL_TOKEN_SIZE]u8;
const zero: Secret = @splat(0);
const approval_ns = 30 * std.time.ns_per_s;
const command_ns = 2 * std.time.ns_per_s;
var next_offer_id: std.atomic.Value(u64) = .init(1);
var signature_busy: std.atomic.Value(bool) = .init(false);

extern "c" fn polter_app_web_control_available() bool;
extern "c" fn polter_app_web_control_release_agent() ?[*:0]const u8;
extern "c" fn polter_app_web_control_uptime_ns() u64;
extern "c" fn polter_app_web_control_peer(fd: c_int, token: *Secret) bool;
extern "c" fn polter_app_web_control_verify(role: u32, token: *const Secret) bool;
extern "c" fn polter_app_web_control_transfer(fd: c_int, output: bool, bytes: [*]u8, len: usize) c_int;

pub const Offer = struct { id: u64, role: u32 };

const Grant = struct {
    token: Secret,
    app_proof: Secret,
    host_proof: Secret,

    fn clear(self: *Grant) void {
        std.crypto.secureZero(u8, std.mem.asBytes(self));
    }
};
const Selection = struct {
    id: u64,
    role: u32,
    deadline: u64,
    request: Secret,
    phase: enum { offered, choose, choosing, arm, arming, armed, decline, consumed, spent } = .offered,
    grant: ?Grant = null,
    reserved: bool = false,

    fn clear(self: *Selection) void {
        if (self.grant) |*grant| grant.clear();
        std.crypto.secureZero(u8, &self.request);
    }
};
const Spent = struct { token: Secret, deadline: u64 };
const Flight = struct { message: Message, deadline: u64, sent: bool = false };

refs: std.atomic.Value(usize) = .init(1),
gate: std.Io.Mutex = .init,
closed: bool = false,
transport_closed: std.atomic.Value(bool) = .init(true),
listener: ?Server.ListenerId = null,
registered: bool = false,
selection: ?Selection = null,
spent: [8]?Spent = @splat(null),

pub fn create() !?*Control {
    if (!polter_app_web_control_available()) return null;
    const self = try alloc.create(Control);
    self.* = .{};
    return self;
}

pub fn releaseAgentName() ?[*:0]const u8 {
    return polter_app_web_control_release_agent();
}

pub fn transportClosed(self: *const Control) bool {
    return self.transport_closed.load(.acquire);
}

pub fn finished(self: *Control) bool {
    self.gate.lockUncancelable(io.io());
    defer self.gate.unlock(io.io());
    return self.closed and self.transportClosed();
}

pub fn retain(self: *Control) void {
    _ = self.refs.fetchAdd(1, .monotonic);
}

pub fn release(self: *Control) void {
    if (self.refs.fetchSub(1, .acq_rel) != 1) return;
    self.clearSelection();
    alloc.destroy(self);
}

pub fn stop(self: *Control) void {
    self.gate.lockUncancelable(io.io());
    defer self.gate.unlock(io.io());
    self.closed = true;
    self.clearSelection();
}

pub fn start(self: *Control, listener: Server.ListenerId, path: []const u8) !void {
    var registration = message(c.POLTER_WEB_CONTROL_REGISTER, listener);
    if (path.len == 0 or path.len >= registration.socket_path.len or path[0] != '/' or
        std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidControlSocketPath;
    const dest: [*]u8 = @ptrCast(&registration.socket_path);
    @memcpy(dest[0..path.len], path);
    {
        self.gate.lockUncancelable(io.io());
        defer self.gate.unlock(io.io());
        if (self.closed or self.listener != null) return error.WebControlUnavailable;
        self.listener = listener;
    }
    self.retain();
    errdefer self.release();
    self.transport_closed.store(false, .release);
    errdefer self.transport_closed.store(true, .release);
    (try std.Thread.spawn(.{}, run, .{ self, registration })).detach();
}

pub fn offer(self: *Control) ?Offer {
    self.gate.lockUncancelable(io.io());
    defer self.gate.unlock(io.io());
    const current = self.selection orelse return null;
    if (self.closed or current.phase != .offered or now() >= current.deadline) return null;
    return .{ .id = current.id, .role = current.role };
}

pub fn choose(self: *Control, id: u64, accept: bool) bool {
    self.gate.lockUncancelable(io.io());
    defer self.gate.unlock(io.io());
    const current = if (self.selection) |*s| s else return false;
    if (self.closed or current.id != id or current.phase != .offered or now() >= current.deadline) return false;
    current.phase = if (accept) .choose else .decline;
    return true;
}

fn now() u64 {
    return polter_app_web_control_uptime_ns();
}

fn message(op: u32, listener: Server.ListenerId) Message {
    var body: Message = std.mem.zeroes(Message);
    body.version = c.POLTER_WEB_CONTROL_VERSION;
    body.operation = op;
    body.generation = @intFromEnum(listener);
    return body;
}

fn clearSelection(self: *Control) void {
    if (self.selection) |*current| current.clear();
    self.selection = null;
}

fn same(a: Secret, b: Secret) bool {
    return std.crypto.timing_safe.eql(Secret, a, b);
}

fn roleValid(role: u32) bool {
    return role == c.POLTER_WEB_CONTROL_COUNT or role == c.POLTER_WEB_CONTROL_DEBUG or role == c.POLTER_WEB_CONTROL_ATTACH;
}

fn offerId() ?u64 {
    var id = next_offer_id.load(.monotonic);
    while (id != 0) {
        id = next_offer_id.cmpxchgWeak(id, id +% 1, .monotonic, .monotonic) orelse return id;
    }
    return null;
}

fn statusFor(input: *const Message, output: Message) bool {
    return input.operation == c.POLTER_WEB_CONTROL_STATUS and input.reply_to == output.operation and
        (input.generation == 0 or input.generation == output.generation) and
        (same(input.request, zero) or same(input.request, output.request));
}

fn acceptControlMessage(self: *Control, input: *const Message, flight: *?Flight, listener: Server.ListenerId) bool {
    self.gate.lockUncancelable(io.io());
    defer self.gate.unlock(io.io());
    if (self.closed or input.version != c.POLTER_WEB_CONTROL_VERSION or input.ok > 1) return false;
    const generation = @intFromEnum(listener);
    const time = now();
    if (input.operation == c.POLTER_WEB_CONTROL_CANCEL and input.reply_to == 0) {
        if (input.generation == generation) {
            if (self.selection) |current| {
                if (same(current.request, input.request)) self.clearSelection();
            }
        }
        return true;
    }
    if (input.operation == c.POLTER_WEB_CONTROL_OFFER) {
        if (input.reply_to != 0 or input.ok != 0 or input.generation != generation or
            !roleValid(input.role) or same(input.request, zero) or input.deadline_uptime_ns <= time or
            input.deadline_uptime_ns - time > approval_ns) return false;
        if (self.selection) |current| {
            if (current.phase == .offered and current.role == input.role and
                !same(current.request, input.request)) return false;
            if (current.phase != .spent) return true;
            self.clearSelection();
        }
        if (!self.registered) return false;
        self.selection = .{
            .id = offerId() orelse return false,
            .role = input.role,
            .deadline = input.deadline_uptime_ns,
            .request = input.request,
        };
        return true;
    }

    const waiting = flight.* orelse return false;
    if (!waiting.sent or time >= waiting.deadline) return false;
    const expected = waiting.message;
    if (input.operation == c.POLTER_WEB_CONTROL_GRANT) {
        if (expected.operation != c.POLTER_WEB_CONTROL_CHOOSE or input.reply_to != expected.operation or
            input.ok != 1 or input.generation != generation or !same(input.request, expected.request)) return false;
        flight.* = null;
        const current = if (self.selection) |*s| s else return true; // CANCEL won.
        if (current.phase != .choosing or !same(current.request, input.request) or
            input.role != current.role or input.deadline_uptime_ns != current.deadline or current.deadline <= time or
            same(input.host_audit_token, zero) or same(input.app_proof, zero) or
            same(input.host_proof, zero) or same(input.host_proof, input.app_proof)) return false;
        current.grant = .{ .token = input.host_audit_token, .app_proof = input.app_proof, .host_proof = input.host_proof };
        current.phase = .arm;
        return true;
    }

    if (!statusFor(input, expected)) return false;
    flight.* = null;
    switch (expected.operation) {
        c.POLTER_WEB_CONTROL_REGISTER => {
            if (input.ok != 1) return false;
            self.registered = true;
        },
        c.POLTER_WEB_CONTROL_CHOOSE => {
            if (input.ok != 0) return false; // Positive choices carry GRANT.
            if (self.selection) |current| if (same(current.request, expected.request)) self.clearSelection();
        },
        c.POLTER_WEB_CONTROL_ARMED => {
            const current = if (self.selection) |*s| s else return true;
            if (!same(current.request, expected.request)) return true;
            if (current.phase == .arming and input.ok == 1 and time < current.deadline) {
                current.phase = .armed;
            } else if (current.phase == .arming) self.clearSelection();
        },
        c.POLTER_WEB_CONTROL_CANCEL => {},
        else => return false,
    }
    return true;
}

fn nextCommand(self: *Control, listener: Server.ListenerId) ?Flight {
    self.gate.lockUncancelable(io.io());
    defer self.gate.unlock(io.io());
    const current = if (self.selection) |*s| s else return null;
    if (self.closed or !self.registered) return null;
    const time = now();
    if (current.phase == .consumed) return null;
    if (current.phase == .spent) {
        if (time >= current.deadline) self.clearSelection();
        return null;
    }
    if (time >= current.deadline) current.phase = .decline;
    const operation: u32 = switch (current.phase) {
        .choose => c.POLTER_WEB_CONTROL_CHOOSE,
        .arm => c.POLTER_WEB_CONTROL_ARMED,
        .decline => c.POLTER_WEB_CONTROL_CANCEL,
        else => return null,
    };
    var body = message(operation, listener);
    body.request = current.request;
    const deadline = if (operation == c.POLTER_WEB_CONTROL_CANCEL) time +| command_ns else @min(current.deadline, time +| command_ns);
    switch (current.phase) {
        .choose => current.phase = .choosing,
        .arm => current.phase = .arming,
        .decline => self.clearSelection(),
        else => unreachable,
    }
    return .{ .message = body, .deadline = deadline };
}

fn running(self: *Control) bool {
    self.gate.lockUncancelable(io.io());
    defer self.gate.unlock(io.io());
    return !self.closed;
}

fn run(self: *Control, registration: Message) void {
    defer self.release();
    defer self.transport_closed.store(true, .release);
    defer self.stop();
    const client = c.polter_web_control_open_app() orelse return;
    defer c.polter_web_control_close(client);
    const listener: Server.ListenerId = @enumFromInt(registration.generation);
    var flight: ?Flight = .{ .message = registration, .deadline = now() +| command_ns };
    while (self.running()) {
        if (flight == null) flight = self.nextCommand(listener);
        if (flight) |*waiting| {
            if (now() >= waiting.deadline) return;
            if (!waiting.sent) switch (c.polter_web_control_send(client, &waiting.message)) {
                1 => waiting.sent = true,
                0 => {},
                else => return,
            };
        }
        for (0..8) |_| {
            var input: Message = undefined;
            switch (c.polter_web_control_poll(client, &input)) {
                0 => break,
                1 => {
                    defer std.crypto.secureZero(u8, std.mem.asBytes(&input));
                    if (!self.acceptControlMessage(&input, &flight, listener)) return;
                },
                else => return,
            }
        }
        std.Io.sleep(io.io(), .fromMilliseconds(20), .awake) catch return;
    }
    // Closing the receive right also invalidates registration if another
    // command was already in flight or the explicit unregister cannot queue.
    if (flight == null) {
        const cancel = message(c.POLTER_WEB_CONTROL_UNREGISTER, listener);
        if (c.polter_web_control_send(client, &cancel) == 1) {
            const deadline = now() +| 100 * std.time.ns_per_ms;
            while (now() < deadline) {
                var input: Message = undefined;
                switch (c.polter_web_control_poll(client, &input)) {
                    0 => {},
                    1 => {
                        defer std.crypto.secureZero(u8, std.mem.asBytes(&input));
                        if (statusFor(&input, cancel)) break;
                    },
                    else => break,
                }
                std.Io.sleep(io.io(), .fromMilliseconds(10), .awake) catch break;
            }
        }
    }
}

fn fromContext(raw: *anyopaque) *Control {
    return @ptrCast(@alignCast(raw));
}
fn retainContext(raw: *anyopaque) void {
    fromContext(raw).retain();
}
fn releaseContext(raw: *anyopaque) void {
    fromContext(raw).release();
}
fn liveContext(raw: *anyopaque) bool {
    return fromContext(raw).running();
}

pub fn verifier(self: *Control) Server.WebHostVerifier {
    return .{ .context = self, .retain = retainContext, .release = releaseContext, .begin = begin };
}

fn begin(raw: *anyopaque, accepted: Server.AcceptedWebHost) Server.WebHostVerifier.Start {
    const self = fromContext(raw);
    const job = create: {
        self.gate.lockUncancelable(io.io());
        defer self.gate.unlock(io.io());
        const time = now();
        var has_evidence = if (self.selection) |current| current.grant != null else false;
        for (&self.spent) |*entry| {
            const value = entry.* orelse continue;
            if (value.deadline <= time) {
                entry.* = null;
            } else has_evidence = true;
        }
        if (!has_evidence) return .ordinary;
        var token: Secret = undefined;
        if (!polter_app_web_control_peer(accepted.fd, &token)) return .reject;
        for (self.spent) |entry| {
            if (entry) |value| if (same(value.token, token)) return .reject;
        }
        const current = if (self.selection) |*candidate| candidate else return .ordinary;
        const grant = if (current.grant) |*value| value else return .ordinary;
        if (!same(grant.token, token)) return .ordinary;
        if (self.closed or self.listener != accepted.listener_id or current.reserved or current.deadline <= time or
            (current.phase != .arming and current.phase != .armed)) return .reject;
        const fresh = alloc.create(Verification) catch return .reject;
        if (signature_busy.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) {
            alloc.destroy(fresh);
            return .reject;
        }
        fresh.* = .{ .control = self, .id = current.id, .role = current.role, .deadline = current.deadline, .grant = grant.* };
        self.retain();
        current.reserved = true;
        break :create fresh;
    };
    const worker = std.Thread.spawn(.{}, Verification.verify, .{job}) catch {
        signature_busy.store(false, .release);
        job.release();
        Verification.finish(job);
        return .reject;
    };
    worker.detach();
    return .{ .pending = .{ .context = job, .poll = Verification.poll, .finish = Verification.finish } };
}

const Verification = struct {
    control: *Control,
    id: u64,
    role: u32,
    deadline: u64,
    grant: Grant,
    refs: std.atomic.Value(u8) = .init(2),
    signature: std.atomic.Value(enum(u8) { pending, passed, denied }) = .init(.pending),
    phase: enum { app_proof, host_proof, ack, complete } = .app_proof,
    offset: usize = 0,
    received: Secret = undefined,

    fn verify(self: *Verification) void {
        defer self.release();
        defer signature_busy.store(false, .release);
        const valid = self.control.running() and now() < self.deadline and polter_app_web_control_verify(self.role, &self.grant.token);
        self.signature.store(if (valid) .passed else .denied, .release);
    }

    fn from(raw: *anyopaque) *Verification {
        return @ptrCast(@alignCast(raw));
    }

    fn release(self: *Verification) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.grant.clear();
        std.crypto.secureZero(u8, &self.received);
        self.control.release();
        alloc.destroy(self);
    }

    fn finish(raw: *anyopaque) void {
        const self = from(raw);
        defer self.release();
        const control = self.control;
        control.gate.lockUncancelable(io.io());
        defer control.gate.unlock(io.io());
        const current = if (control.selection) |*s| s else return;
        if (current.id != self.id) return;
        if (current.phase == .consumed) {
            current.phase = .spent;
        } else if (current.phase != .spent) current.phase = .decline;
    }

    fn poll(raw: *anyopaque, accepted: Server.AcceptedWebHost) ?Server.WebHostVerifier.Result {
        const self = from(raw);
        const control = self.control;
        if (accepted.remainingMs() == 0 or now() >= self.deadline) return .reject;
        switch (self.signature.load(.acquire)) {
            .denied => return .reject,
            .pending => return null,
            .passed => {},
        }

        var token: Secret = undefined;
        if (!polter_app_web_control_peer(accepted.fd, &token) or !same(token, self.grant.token)) return .reject;
        control.gate.lockUncancelable(io.io());
        defer control.gate.unlock(io.io());
        const current = if (control.selection) |*s| s else return .reject;
        if (control.closed or control.listener != accepted.listener_id or current.id != self.id or
            current.role != self.role or now() >= self.deadline) return .reject;
        // Host can reach the Unix listener before the authenticated ARMED
        // status reaches App. Reserve its exact token and wait for that ACK.
        if (current.phase == .arming) return null;
        if (Server.DebugFlow.now() >= accepted.decision_deadline_ms or
            current.phase != (if (self.phase == .ack) SelectionPhase.consumed else .armed)) return .reject;
        var ack: [1]u8 = .{1};
        const bytes: []u8 = switch (self.phase) {
            .app_proof => &self.grant.app_proof,
            .host_proof => &self.received,
            .ack => &ack,
            .complete => unreachable,
        };
        const n = polter_app_web_control_transfer(accepted.fd, self.phase != .host_proof, bytes[self.offset..].ptr, bytes.len - self.offset);
        if (n < 0) return .reject;
        self.offset += @intCast(n);
        if (self.offset != bytes.len) return null;
        self.offset = 0;
        switch (self.phase) {
            .app_proof => self.phase = .host_proof,
            .host_proof => {
                if (!same(self.received, self.grant.host_proof)) return .reject;
                const slot = for (&control.spent) |*entry| {
                    if (entry.* == null or entry.*.?.deadline <= now()) break entry;
                } else return .reject;
                slot.* = .{ .token = token, .deadline = self.deadline };
                if (current.grant) |*grant| grant.clear();
                current.grant = null;
                current.phase = .consumed;
                self.phase = .ack;
            },
            .ack => {
                const remaining = (self.deadline -| now()) / std.time.ns_per_ms;
                if (remaining == 0) return .reject;
                self.phase = .complete;
                current.phase = .spent;
                control.retain();
                return .{ .verified = .{
                    .role = switch (self.role) {
                        c.POLTER_WEB_CONTROL_COUNT => .count,
                        c.POLTER_WEB_CONTROL_DEBUG => .dom,
                        c.POLTER_WEB_CONTROL_ATTACH => .attach,
                        else => unreachable,
                    },
                    .listener_id = accepted.listener_id,
                    .fd = accepted.fd,
                    .approval_deadline_ms = Server.DebugFlow.now() +| remaining,
                    .hooks = .{ .context = control, .retain = retainContext, .release = releaseContext, .control_live = liveContext },
                } };
            },
            .complete => unreachable,
        }
        return null;
    }
};

const SelectionPhase = @FieldType(Selection, "phase");
