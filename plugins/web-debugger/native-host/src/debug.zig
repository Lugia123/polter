//! Independent read-only DOM transport. The count host has its own executable,
//! signature role, protocol, and authorization.

const std = @import("std");
const builtin = @import("builtin");
const mac_bootstrap = @import("mac_bootstrap.zig");
const attach = @import("attach_protocol.zig");

const dom_frame_limit = 512;
const max_frame = 16 * 1024;
pub const Mode = enum {
    dom,
    attach,

    fn sizeLimit(self: Mode, side: Side) usize {
        return switch (self) {
            .dom => dom_frame_limit,
            .attach => if (side == .chrome) max_frame else 2 * 1024,
        };
    }
};
const max_document = 128;
const approval_seconds = 30;
const session_seconds = 60;
const read_seconds = 3;

const Clock = std.Io.Clock.Timestamp;
const Side = enum { chrome, app };

const Frame = struct {
    bytes: [max_frame]u8 = @splat(0),
    len: usize = 0,

    fn init(data: []const u8) Frame {
        var frame: Frame = .{ .len = data.len };
        @memcpy(frame.bytes[0..data.len], data);
        return frame;
    }

    fn body(frame: *const Frame) []const u8 {
        return frame.bytes[0..frame.len];
    }
};

fn readFrame(reader: *std.Io.Reader, side: Side, mode: Mode) !?Frame {
    const limit = mode.sizeLimit(side);
    if (side == .chrome) {
        var prefix: [4]u8 = undefined;
        const n = try reader.readSliceShort(&prefix);
        if (n == 0) return null;
        if (n != prefix.len) return error.InvalidFrame;
        const len: u32 = @bitCast(prefix);
        if (len == 0 or len > limit) return error.InvalidFrame;
        var frame: Frame = .{ .len = len };
        try reader.readSliceAll(frame.bytes[0..len]);
        return frame;
    }

    const line = reader.peekDelimiterInclusive('\n') catch |err| switch (err) {
        error.EndOfStream => return if (reader.bufferedLen() == 0) null else error.InvalidFrame,
        else => return err,
    };
    defer reader.toss(line.len);
    if (line.len <= 1 or line.len > limit + 1) return error.InvalidFrame;
    return Frame.init(line[0 .. line.len - 1]);
}

fn writeFrame(writer: *std.Io.Writer, side: Side, frame: *const Frame) !void {
    if (side == .chrome) {
        const prefix: [4]u8 = @bitCast(@as(u32, @intCast(frame.len)));
        try writer.writeAll(&prefix);
    }
    try writer.writeAll(frame.body());
    if (side == .app) try writer.writeByte('\n');
    try writer.flush();
}

const Document = struct {
    bytes: [max_document]u8 = @splat(0),
    len: usize,

    fn parse(value: ?std.json.Value) !Document {
        const v = value orelse return error.InvalidMessage;
        if (v != .string or v.string.len == 0 or v.string.len > max_document)
            return error.InvalidMessage;
        for (v.string) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return error.InvalidMessage;
        }
        var document: Document = .{ .len = v.string.len };
        @memcpy(document.bytes[0..document.len], v.string);
        return document;
    }

    fn matches(self: Document, other: Document) bool {
        return std.mem.eql(u8, self.bytes[0..self.len], other.bytes[0..other.len]);
    }
};

const Request = struct { id: u32, document: Document, action: ?attach.Action = null, ok: bool = false };
const Message = union(enum) {
    debug_open: Document,
    attach_open: struct { document: Document, scope: attach.Scope },
    attach_approved: Request,
    debug_ready: bool,
    dom_read: Request,
    dom_result: Request,
    debug_cancel: Request,
    debug_stop,
};

fn number(value: ?std.json.Value) !u32 {
    const v = value orelse return error.InvalidMessage;
    if (v != .number_string) return error.InvalidMessage;
    for (v.number_string) |c| {
        if (!std.ascii.isDigit(c)) return error.InvalidMessage;
    }
    return std.fmt.parseInt(u32, v.number_string, 10) catch error.InvalidMessage;
}

fn boolean(value: ?std.json.Value) !bool {
    const v = value orelse return error.InvalidMessage;
    return if (v == .bool) v.bool else error.InvalidMessage;
}

fn parse(allocator: std.mem.Allocator, body: []const u8) !Message {
    return parseMode(allocator, body, .dom, null);
}

fn parseMode(allocator: std.mem.Allocator, body: []const u8, mode: Mode, action: ?attach.Action) !Message {
    // Raw messages are forwarded only after validation. Reject embedded line
    // delimiters before converting Chrome framing to LF-delimited IPC.
    if (!std.unicode.utf8ValidateSlice(body) or std.mem.findAny(u8, body, "\r\n") != null)
        return error.InvalidMessage;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{
        .duplicate_field_behavior = .@"error",
        .parse_numbers = false,
    });
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidMessage;
    const object = parsed.value.object;
    const kind = object.get("type") orelse return error.InvalidMessage;
    if (kind != .string) return error.InvalidMessage;
    const tag = messageTag(mode, kind.string) orelse return error.InvalidMessage;
    if (mode == .attach and tag != .dom_result and body.len > mode.sizeLimit(.app))
        return error.InvalidFrame;
    return switch (tag) {
        .debug_open => if (object.count() == 2)
            .{ .debug_open = try Document.parse(object.get("document")) }
        else
            error.InvalidMessage,
        .attach_open => blk: {
            if (object.count() != 3) return error.InvalidMessage;
            const scope = object.get("scope") orelse return error.InvalidMessage;
            if (scope != .string) return error.InvalidMessage;
            break :blk .{ .attach_open = .{
                .document = try Document.parse(object.get("document")),
                .scope = std.meta.stringToEnum(attach.Scope, scope.string) orelse return error.InvalidMessage,
            } };
        },
        .debug_ready => if (object.count() == 2)
            .{ .debug_ready = try boolean(object.get("ok")) }
        else
            error.InvalidMessage,
        .debug_stop => if (object.count() == 1) .debug_stop else error.InvalidMessage,
        .dom_read, .dom_result, .debug_cancel, .attach_approved => blk: {
            var request: Request = .{
                .id = try number(object.get("id")),
                .document = try Document.parse(object.get("document")),
            };
            if (request.id == 0) return error.InvalidMessage;
            if (tag == .dom_result) {
                const ok = try boolean(object.get("ok"));
                request.ok = ok;
                if (mode == .attach) {
                    if (object.count() != @as(usize, if (ok) 5 else 4)) return error.InvalidMessage;
                    if (ok and !attach.response(action orelse return error.UnexpectedMessage, object.get("result")))
                        return error.InvalidMessage;
                    break :blk .{ .dom_result = request };
                }
                if (object.count() != @as(usize, if (ok) 7 else 4)) return error.InvalidMessage;
                if (ok) {
                    _ = try number(object.get("elements"));
                    _ = try number(object.get("links"));
                    _ = try number(object.get("forms"));
                }
                break :blk .{ .dom_result = request };
            }
            if (mode == .attach and tag == .dom_read) {
                if (object.count() != 5) return error.InvalidMessage;
                request.action = attach.request(object.get("action"), object.get("args")) orelse
                    return error.InvalidMessage;
            } else if (object.count() != 3) return error.InvalidMessage;
            break :blk switch (tag) {
                .dom_read => .{ .dom_read = request },
                .attach_approved => .{ .attach_approved = request },
                else => .{ .debug_cancel = request },
            };
        },
    };
}

fn messageTag(mode: Mode, name: []const u8) ?std.meta.Tag(Message) {
    if (mode == .dom) {
        const tag = std.meta.stringToEnum(std.meta.Tag(Message), name) orelse return null;
        return if (tag == .attach_open or tag == .attach_approved) null else tag;
    }
    const attach_tags = std.StaticStringMap(std.meta.Tag(Message)).initComptime(.{
        .{ "attach_open", .attach_open },
        .{ "attach_approved", .attach_approved },
        .{ "attach_ready", .debug_ready },
        .{ "attach_run", .dom_read },
        .{ "attach_result", .dom_result },
        .{ "attach_cancel", .debug_cancel },
        .{ "attach_stop", .debug_stop },
    });
    return attach_tags.get(name);
}

fn expires(now: Clock, seconds: i64) Clock {
    return .{ .clock = .awake, .raw = now.raw.addDuration(.fromSeconds(seconds)) };
}

const State = struct {
    document: Document,
    deadline: Clock,
    phase: enum { approval, active, closed } = .approval,
    last_id: u32 = 0,
    pending: ?Clock = null,
    pending_action: ?attach.Action = null,
    scope: ?attach.Scope = null,
    awaiting_interaction: bool = false,

    fn effectiveDeadline(self: State) Clock {
        const request = self.pending orelse return self.deadline;
        return if (request.compare(.lt, self.deadline)) request else self.deadline;
    }

    const Action = enum { app, chrome, deny, close };

    fn receive(self: *State, side: Side, message: Message, now: Clock) !Action {
        if (now.compare(.gte, self.effectiveDeadline())) return error.Expired;
        switch (message) {
            .debug_open, .attach_open => return error.UnexpectedMessage,
            .debug_stop => {
                self.phase = .closed;
                self.pending = null;
                self.pending_action = null;
                return .close;
            },
            .debug_ready => |ok| {
                if (side != .app or self.phase != .approval) return error.UnexpectedMessage;
                self.phase = if (ok) .active else .closed;
                if (ok) self.deadline = expires(now, session_seconds);
                return if (ok) .chrome else .deny;
            },
            .dom_read => |request| {
                if (side != .app or self.phase != .active or self.pending != null or
                    request.id <= self.last_id or !self.document.matches(request.document))
                    return error.UnexpectedMessage;
                if (self.scope) |scope| {
                    if (!scope.allows(request.action orelse return error.UnexpectedMessage))
                        return error.UnexpectedMessage;
                }
                self.last_id = request.id;
                self.awaiting_interaction = self.scope == .interact;
                self.pending = expires(now, if (self.awaiting_interaction) approval_seconds else read_seconds);
                self.pending_action = request.action;
                return .chrome;
            },
            .attach_approved => |request| {
                if (side != .chrome or self.phase != .active or self.pending == null or
                    !self.awaiting_interaction or request.id != self.last_id or !self.document.matches(request.document))
                    return error.UnexpectedMessage;
                self.awaiting_interaction = false;
                self.pending = expires(now, read_seconds);
                return .app;
            },
            .dom_result, .debug_cancel => |request| {
                const expected: Side = if (message == .dom_result) .chrome else .app;
                if (side != expected or self.phase != .active or self.pending == null or
                    request.id != self.last_id or !self.document.matches(request.document))
                    return error.UnexpectedMessage;
                if (message == .dom_result and request.ok and self.awaiting_interaction)
                    return error.UnexpectedMessage;
                self.awaiting_interaction = false;
                self.pending = null;
                self.pending_action = null;
                if (message == .debug_cancel) {
                    self.phase = .closed;
                    return .close;
                }
                return .app;
            },
        }
    }
};

const Outbound = struct {
    frame: Frame,
    deadline: Clock,
    finish: bool = false,
};

const Outbox = std.Io.Queue(Outbound);

fn enqueue(queue: *Outbox, io: std.Io, message: Outbound) !void {
    if (try queue.put(io, &.{message}, 0) != 1) return error.Backpressure;
}

const WriteEvent = union(enum) {
    written: anyerror!void,
    deadline: std.Io.Cancelable!void,
};

fn writeBefore(io: std.Io, writer: *std.Io.Writer, side: Side, message: *const Outbound) !void {
    if (Clock.now(io, .awake).compare(.gte, message.deadline)) return error.Expired;
    var events: [2]WriteEvent = undefined;
    var selection: std.Io.Select(WriteEvent) = .init(io, &events);
    defer selection.cancelDiscard();
    try selection.concurrent(.written, writeFrame, .{ writer, side, &message.frame });
    try selection.concurrent(.deadline, Clock.wait, .{ message.deadline, io });
    return switch (try selection.await()) {
        .written => |result| result,
        .deadline => error.Expired,
    };
}

fn writeLoop(io: std.Io, writer: *std.Io.Writer, side: Side, queue: *Outbox) !void {
    while (true) {
        const message = try queue.getOne(io);
        try writeBefore(io, writer, side, &message);
        if (message.finish) return;
    }
}

fn tick(io: std.Io) std.Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(20), .awake);
}

const RelayEvent = union(enum) {
    chrome: anyerror!?Frame,
    app: anyerror!?Frame,
    chrome_output: anyerror!void,
    app_output: anyerror!void,
    tick: std.Io.Cancelable!void,
};

fn relay(
    io: std.Io,
    allocator: std.mem.Allocator,
    chrome_reader: *std.Io.Reader,
    chrome_writer: *std.Io.Writer,
    app_reader: *std.Io.Reader,
    app_writer: *std.Io.Writer,
    open: Frame,
    state: State,
    mode: Mode,
) !void {
    var session = state;
    var chrome_queue: [1]Outbound = undefined;
    // An interaction can emit approval and its result back-to-back.
    var app_queue: [2]Outbound = undefined;
    var to_chrome: Outbox = .init(&chrome_queue);
    var to_app: Outbox = .init(&app_queue);
    var events: [5]RelayEvent = undefined;
    var select: std.Io.Select(RelayEvent) = .init(io, &events);
    defer select.cancelDiscard();

    try select.concurrent(.chrome, readFrame, .{ chrome_reader, .chrome, mode });
    try select.concurrent(.app, readFrame, .{ app_reader, .app, mode });
    try select.concurrent(.chrome_output, writeLoop, .{ io, chrome_writer, .chrome, &to_chrome });
    try select.concurrent(.app_output, writeLoop, .{ io, app_writer, .app, &to_app });
    try select.concurrent(.tick, tick, .{io});
    try enqueue(&to_app, io, .{ .frame = open, .deadline = state.deadline });

    while (true) {
        const event = try select.await();
        const now = Clock.now(io, .awake);
        const deadline = session.effectiveDeadline();
        if (now.compare(.gte, deadline)) return error.Expired;
        switch (event) {
            .tick => |result| {
                try result;
                try select.concurrent(.tick, tick, .{io});
            },
            .chrome_output, .app_output => |result| return result,
            .chrome, .app => |result| {
                const frame = (try result) orelse return;
                const side: Side = if (event == .chrome) .chrome else .app;
                const message = try parseMode(allocator, frame.body(), mode, session.pending_action);
                const action = try session.receive(side, message, now);
                switch (action) {
                    .close => return,
                    .deny => try enqueue(&to_chrome, io, .{ .frame = frame, .deadline = deadline, .finish = true }),
                    .chrome => try enqueue(&to_chrome, io, .{
                        .frame = frame,
                        .deadline = if (message == .debug_ready) deadline else session.effectiveDeadline(),
                    }),
                    .app => {
                        const updated = session.effectiveDeadline();
                        const bounded = if (updated.compare(.lt, deadline)) updated else deadline;
                        try enqueue(&to_app, io, .{ .frame = frame, .deadline = bounded });
                    },
                }
                if (action == .deny) continue;
                switch (side) {
                    .chrome => try select.concurrent(.chrome, readFrame, .{ chrome_reader, .chrome, mode }),
                    .app => try select.concurrent(.app, readFrame, .{ app_reader, .app, mode }),
                }
            },
        }
    }
}

// The publisher adapter returns only after verifying the original stream
// against the running App's signature and the broker's one-shot proof.
pub const Bootstrap = *const fn (std.Io, Clock) anyerror!?std.Io.net.Stream;

fn selectStream(io: std.Io, connect: Bootstrap, deadline: Clock, out: *?std.Io.net.Stream) !void {
    out.* = try connect(io, deadline);
}

const StartEvent = union(enum) {
    chrome: anyerror!?Frame,
    connected: anyerror!void,
    denied: anyerror!void,
    deadline: std.Io.Cancelable!void,
};

fn readOpening(io: std.Io, reader: *std.Io.Reader, deadline: Clock, mode: Mode) !?Frame {
    var events: [2]StartEvent = undefined;
    var selection: std.Io.Select(StartEvent) = .init(io, &events);
    defer selection.cancelDiscard();
    try selection.concurrent(.chrome, readFrame, .{ reader, .chrome, mode });
    try selection.concurrent(.deadline, Clock.wait, .{ deadline, io });
    return switch (try selection.await()) {
        .chrome => |result| result,
        .deadline => error.Expired,
        else => unreachable,
    };
}

fn getVerified(io: std.Io, reader: *std.Io.Reader, connect: Bootstrap, deadline: Clock, mode: Mode) !?std.Io.net.Stream {
    var stream: ?std.Io.net.Stream = null;
    var events: [3]StartEvent = undefined;
    var selection: std.Io.Select(StartEvent) = .init(io, &events);
    defer if (stream) |socket| socket.close(io);
    {
        defer selection.cancelDiscard();
        try selection.concurrent(.chrome, readFrame, .{ reader, .chrome, mode });
        try selection.concurrent(.deadline, Clock.wait, .{ deadline, io });
        try selection.concurrent(.connected, selectStream, .{ io, connect, deadline, &stream });
        switch (try selection.await()) {
            .chrome => return null,
            .deadline => return error.Expired,
            .connected => |result| try result,
            else => unreachable,
        }
    }
    const handoff = stream;
    stream = null;
    return handoff;
}

fn deny(io: std.Io, writer: *std.Io.Writer, mode: Mode) !void {
    const response: Frame = .init(switch (mode) {
        .dom => "{\"type\":\"debug_ready\",\"ok\":false}",
        .attach => "{\"type\":\"attach_ready\",\"ok\":false}",
    });
    var events: [2]StartEvent = undefined;
    var selection: std.Io.Select(StartEvent) = .init(io, &events);
    defer selection.cancelDiscard();
    try selection.concurrent(.denied, writeFrame, .{ writer, .chrome, &response });
    try selection.concurrent(.deadline, Clock.wait, .{ expires(Clock.now(io, .awake), 2), io });
    return switch (try selection.await()) {
        .denied => |result| result,
        .deadline => error.Expired,
        else => unreachable,
    };
}

pub fn serve(io: std.Io, allocator: std.mem.Allocator, reader: *std.Io.Reader, writer: *std.Io.Writer, bootstrap: ?Bootstrap, mode: Mode) !void {
    const deadline = expires(Clock.now(io, .awake), approval_seconds);
    const frame = (try readOpening(io, reader, deadline, mode)) orelse return;
    const opening = try parseMode(allocator, frame.body(), mode, null);
    if (opening != .debug_open and opening != .attach_open) return error.UnexpectedMessage;
    if (builtin.os.tag != .macos or bootstrap == null) return deny(io, writer, mode);
    const stream = (getVerified(io, reader, bootstrap.?, deadline, mode) catch return deny(io, writer, mode)) orelse return;
    defer stream.close(io);
    if (Clock.now(io, .awake).compare(.gte, deadline)) return deny(io, writer, mode);
    var in_buffer: [max_frame + 1]u8 = undefined;
    var out_buffer: [max_frame + 1]u8 = undefined;
    var input = stream.reader(io, in_buffer[0 .. mode.sizeLimit(.app) + 1]);
    var output = stream.writer(io, &out_buffer);
    try relay(io, allocator, reader, writer, &input.interface, &output.interface, frame, .{
        .document = if (opening == .debug_open) opening.debug_open else opening.attach_open.document,
        .scope = if (opening == .attach_open) opening.attach_open.scope else null,
        .deadline = deadline,
    }, mode);
}

pub fn main() u8 {
    return mainFor(.dom);
}

pub fn mainFor(mode: Mode) u8 {
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var in_buffer: [max_frame]u8 = undefined;
    var out_buffer: [max_frame + 4]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(io, &in_buffer);
    var output = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    serve(
        io,
        std.heap.page_allocator,
        &input.interface,
        &output.interface,
        if (builtin.os.tag == .macos) mac_bootstrap.connect else null,
        mode,
    ) catch return 1;
    return 0;
}

test "Debug DOM host requires separate approval for reads" {
    const now = Clock.now(std.testing.io, .awake);
    const document = try Document.parse(.{ .string = "page-1" });
    var state: State = .{ .document = document, .deadline = expires(now, approval_seconds) };
    const read: Message = .{ .dom_read = .{ .id = 1, .document = document } };
    try std.testing.expectError(error.UnexpectedMessage, state.receive(.app, read, now));
    try std.testing.expectError(error.UnexpectedMessage, state.receive(.chrome, .{ .debug_ready = true }, now));
    try std.testing.expectEqual(.chrome, try state.receive(.app, .{ .debug_ready = true }, now));
    try std.testing.expectEqual(.chrome, try state.receive(.app, read, now));
}

test "Debug DOM host rejects a second in-flight read, mismatched and late results" {
    const now = Clock.now(std.testing.io, .awake);
    const document = try Document.parse(.{ .string = "page-1" });
    const other = try Document.parse(.{ .string = "page-2" });
    var state: State = .{ .document = document, .deadline = expires(now, session_seconds), .phase = .active };
    const first: Request = .{ .id = 1, .document = document };
    try std.testing.expectEqual(.chrome, try state.receive(.app, .{ .dom_read = first }, now));
    try std.testing.expectError(error.UnexpectedMessage, state.receive(
        .app,
        .{ .dom_read = .{ .id = 2, .document = document } },
        now,
    ));
    try std.testing.expectError(error.UnexpectedMessage, state.receive(
        .chrome,
        .{ .dom_result = .{ .id = 1, .document = other } },
        now,
    ));
    var canceled = state;
    try std.testing.expectEqual(.close, try canceled.receive(.app, .{ .debug_cancel = first }, now));
    try std.testing.expectError(error.UnexpectedMessage, canceled.receive(.chrome, .{ .dom_result = first }, now));
    try std.testing.expectError(error.Expired, state.receive(
        .chrome,
        .{ .dom_result = first },
        expires(now, read_seconds),
    ));
    try std.testing.expectEqual(.app, try state.receive(.chrome, .{ .dom_result = first }, now));
    try std.testing.expectError(error.UnexpectedMessage, state.receive(.chrome, .{ .dom_result = first }, now));
    try std.testing.expectError(error.UnexpectedMessage, state.receive(.app, .{ .dom_read = first }, now));
}

test "Debug DOM host accepts only bounded read-only counters" {
    const allocator = std.testing.allocator;
    const success = "{\"type\":\"dom_result\",\"id\":1,\"document\":\"page-1\",\"ok\":true," ++
        "\"elements\":0,\"links\":4294967295,\"forms\":0}";
    try std.testing.expectEqual(@as(u32, 1), (try parse(allocator, success)).dom_result.id);
    const failure = "{\"type\":\"dom_result\",\"id\":1,\"document\":\"page-1\",\"ok\":false}";
    try std.testing.expectEqual(@as(u32, 1), (try parse(allocator, failure)).dom_result.id);
    for ([_][]const u8{
        "{\"type\":\"dom_result\",\"id\":1,\"document\":\"doc\",\"ok\":false,\"elements\":0}",
        "{\"type\":\"dom_result\",\"id\":1,\"document\":\"doc\",\"ok\":true,\"elements\":0,\"links\":0,\"forms\":4294967296}",
        "{\"type\":\"dom_read\",\"id\":0,\"document\":\"doc\"}",
        "{\"type\":\"dom_read\",\"id\":1,\"document\":\"doc\",\"id\":2}",
        "{\"type\":\"debug_open\",\n\"document\":\"doc\"}",
        "{\"type\":\"debug_open\",\"document\":\"doc\",\"authorized\":true}",
        "{\"type\":\"publish\",\"sequence\":1,\"count\":0}",
    }) |invalid| {
        if (parse(allocator, invalid)) |_| return error.AcceptedInvalidMessage else |_| {}
    }
}

test "Debug DOM host emits a framed denial without trusted identity" {
    const open = "{\"type\":\"debug_open\",\"document\":\"page-1\"}";
    const prefix: [4]u8 = @bitCast(@as(u32, open.len));
    var input: std.Io.Reader = .fixed(&(prefix ++ open.*));
    var storage: [max_frame + 4]u8 = undefined;
    var output: std.Io.Writer = .fixed(&storage);
    try serve(std.testing.io, std.testing.allocator, &input, &output, null, .dom);
    var reply: std.Io.Reader = .fixed(output.buffered());
    const response = (try readFrame(&reply, .chrome, .dom)).?;
    try std.testing.expectEqualStrings("{\"type\":\"debug_ready\",\"ok\":false}", response.body());
    try std.testing.expect((try readFrame(&reply, .chrome, .dom)) == null);
}

test "Attach host requires per-action arguments and result shape" {
    const allocator = std.testing.allocator;
    const run = "{\"type\":\"attach_run\",\"id\":1,\"document\":\"page\",\"action\":\"stepOver\",\"args\":{}}";
    const parsed = try parseMode(allocator, run, .attach, null);
    try std.testing.expectEqual(attach.Action.stepOver, parsed.dom_read.action.?);
    try std.testing.expectError(error.InvalidMessage, parseMode(allocator, run, .dom, null));
    try std.testing.expectError(error.InvalidMessage, parseMode(allocator, "{\"type\":\"attach_run\",\"id\":1,\"document\":\"page\",\"action\":\"stepOver\",\"args\":{\"target\":1}}", .attach, null));
    const result = "{\"type\":\"attach_result\",\"id\":1,\"document\":\"page\",\"ok\":true,\"result\":{\"styles\":{\"display\":\"block\"}}}";
    _ = try parseMode(allocator, result, .attach, .css);
    try std.testing.expectError(error.InvalidMessage, parseMode(allocator, result, .attach, .dom));
}

test "attach interaction approval is single-use and gates success" {
    const t = std.testing;
    const now = Clock.now(t.io, .awake);
    const document = try Document.parse(.{ .string = "doc" });
    const run_request = Request{ .id = 1, .document = document, .action = .click };
    const marker = Message{ .attach_approved = .{ .id = 1, .document = document } };
    const result = Message{ .dom_result = .{ .id = 1, .document = document, .ok = true } };
    var state: State = .{
        .document = document,
        .scope = .interact,
        .phase = .active,
        .deadline = expires(now, session_seconds),
    };
    try t.expectEqual(State.Action.chrome, try state.receive(.app, .{ .dom_read = run_request }, now));
    try t.expectError(error.UnexpectedMessage, state.receive(.chrome, result, now));
    try t.expectError(error.UnexpectedMessage, state.receive(.app, marker, now));
    const approved = expires(now, approval_seconds - 1);
    try t.expectEqual(State.Action.app, try state.receive(.chrome, marker, approved));
    try t.expectError(error.UnexpectedMessage, state.receive(.chrome, marker, approved));
    try t.expectError(error.Expired, state.receive(.chrome, result, expires(approved, read_seconds)));
    try t.expectEqual(State.Action.app, try state.receive(.chrome, result, approved));
}
