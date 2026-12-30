//! Chrome stdio framing and the restricted Polter IPC wire format.
//! The executable rejects requests until a trusted bootstrap can supply
//! a verified Polter instance and a ticket bound to the live connection.

const std = @import("std");
const builtin = @import("builtin");
const mac_bootstrap = @import("mac_bootstrap.zig");

const max_request_bytes = 256;
const max_document_bytes = 128;

const Count = struct {
    sequence: u64,
    count: u64,
};

const Document = struct {
    bytes: [max_document_bytes]u8,
    len: usize,
};

const BrowserRequest = union(enum) {
    share: Document,
    publish: Count,
    stop,
};

const Ticket = [32]u8;

const IpcRequest = union(enum) {
    // Only an already mutually verified stream may carry this request.
    // The document is a binding input, never a credential.
    open: Document,
    redeem: Ticket,
    publish: Count,
    stop,

    fn writeLine(self: IpcRequest, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .open => |document| try writer.print(
                "{{\"method\":\"web_host_open\",\"document\":\"{s}\"}}\n",
                .{document.bytes[0..document.len]},
            ),
            .redeem => |ticket| {
                var hex = std.fmt.bytesToHex(ticket, .lower);
                defer std.crypto.secureZero(u8, &hex);
                try writer.print("{{\"method\":\"web_host_redeem\",\"ticket\":\"{s}\"}}\n", .{hex});
            },
            .publish => |update| try writer.print(
                "{{\"method\":\"web_host_publish\",\"sequence\":{d},\"count\":{d}}}\n",
                .{ update.sequence, update.count },
            ),
            .stop => try writer.writeAll("{\"method\":\"web_host_stop\"}\n"),
        }
    }
};

// Only for the delayed open reply on the verified IPC stream. The caller
// must clear the reply buffer and the returned ticket after redemption.
fn parseOpenReply(allocator: std.mem.Allocator, body: []const u8) !?Ticket {
    if (body.len > max_request_bytes or !std.unicode.utf8ValidateSlice(body)) return error.InvalidReply;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidReply;
    const object = parsed.value.object;
    const ok = object.get("ok") orelse return error.InvalidReply;
    if (ok != .bool) return error.InvalidReply;
    if (!ok.bool) {
        if (object.count() != 1) return error.InvalidReply;
        return null;
    }
    if (object.count() != 2) return error.InvalidReply;
    const hex = object.get("ticket") orelse return error.InvalidReply;
    var ticket: Ticket = undefined;
    errdefer std.crypto.secureZero(u8, &ticket);
    if (hex != .string or hex.string.len != ticket.len * 2) return error.InvalidReply;
    _ = std.fmt.hexToBytes(&ticket, hex.string) catch return error.InvalidReply;
    return ticket;
}

fn pairedOperation(request: BrowserRequest) ?IpcRequest {
    return switch (request) {
        .share => null,
        .publish => |update| .{ .publish = update },
        .stop => .stop,
    };
}

fn unsigned(value: std.json.Value) !u64 {
    if (value != .number_string) return error.InvalidRequest;
    const digits = value.number_string;
    for (digits) |digit| {
        if (!std.ascii.isDigit(digit)) return error.InvalidRequest;
    }
    return std.fmt.parseInt(u64, digits, 10) catch error.InvalidRequest;
}

fn parseRequest(allocator: std.mem.Allocator, body: []const u8) !BrowserRequest {
    if (!std.unicode.utf8ValidateSlice(body)) return error.InvalidRequest;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{
        .duplicate_field_behavior = .@"error",
        .parse_numbers = false,
    });
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidRequest;
    const object = parsed.value.object;
    const kind = object.get("type") orelse return error.InvalidRequest;
    if (kind != .string) return error.InvalidRequest;

    if (std.mem.eql(u8, kind.string, "share")) {
        if (object.count() != 2) return error.InvalidRequest;
        const document = object.get("document") orelse return error.InvalidRequest;
        if (document != .string) return error.InvalidRequest;
        const name = document.string;
        if (name.len == 0 or name.len > max_document_bytes) return error.InvalidRequest;
        for (name) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return error.InvalidRequest;
        }
        var bytes: [max_document_bytes]u8 = @splat(0);
        @memcpy(bytes[0..name.len], name);
        return .{ .share = .{ .bytes = bytes, .len = name.len } };
    }
    if (std.mem.eql(u8, kind.string, "publish")) {
        if (object.count() != 3) return error.InvalidRequest;
        const sequence = try unsigned(object.get("sequence") orelse return error.InvalidRequest);
        const count = try unsigned(object.get("count") orelse return error.InvalidRequest);
        if (sequence == 0) return error.InvalidRequest;
        return .{ .publish = .{ .sequence = sequence, .count = count } };
    }
    if (std.mem.eql(u8, kind.string, "stop") and object.count() == 1) return .stop;
    return error.InvalidRequest;
}

fn readRequest(allocator: std.mem.Allocator, reader: *std.Io.Reader) !?BrowserRequest {
    var prefix: [4]u8 = undefined;
    const read = try reader.readSliceShort(&prefix);
    if (read == 0) return null;
    if (read != prefix.len) return error.InvalidFrame;
    const length: u32 = @bitCast(prefix);
    if (length == 0 or length > max_request_bytes) return error.InvalidFrame;
    var buffer: [max_request_bytes]u8 = undefined;
    const body = buffer[0..length];
    try reader.readSliceAll(body);
    return try parseRequest(allocator, body);
}

fn writeResponse(writer: *std.Io.Writer, ok: bool) !void {
    const response = if (ok) "{\"ok\":true}" else "{\"ok\":false}";
    const length: u32 = @intCast(response.len);
    const prefix: [4]u8 = @bitCast(length);
    try writer.writeAll(&prefix);
    try writer.writeAll(response);
    try writer.flush();
}

// Internal handoff from trusted native code only. The provider owns cleanup
// on refusal/error and must honor the supplied approval deadline and job
// cancellation. On success it transfers the original, exclusively owned
// stream opened by this host and accepted by the user-selected App. The
// authenticated rendezvous binds both endpoints to this connection generation.
// No Chrome frame, argv, environment variable, or path supplies this stream.
const SelectedConnection = struct {
    stream: std.Io.net.Stream,

    fn close(context: *anyopaque, io: std.Io) void {
        const self: *SelectedConnection = @ptrCast(@alignCast(context));
        self.stream.close(io);
    }
};

const TrustedBootstrap = *const fn (std.Io, std.Io.Clock.Timestamp) anyerror!?SelectedConnection;

const BootstrapEvent = union(enum) {
    chrome: anyerror!?BrowserRequest,
    selected: anyerror!void,
    deadline: std.Io.Cancelable!void,
};

fn selectConnection(
    io: std.Io,
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    bootstrap: TrustedBootstrap,
    deadline: std.Io.Clock.Timestamp,
) !?SelectedConnection {
    var selected: ?SelectedConnection = null;
    defer if (selected) |connection| connection.stream.close(io);
    var events: [3]BootstrapEvent = undefined;
    var race: std.Io.Select(BootstrapEvent) = .init(io, &events);
    {
        defer race.cancelDiscard();
        try race.concurrent(.chrome, readRequest, .{ allocator, reader });
        try race.concurrent(.deadline, std.Io.Clock.Timestamp.wait, .{ deadline, io });
        try race.concurrent(.selected, acquireConnection, .{ io, bootstrap, deadline, &selected });
        switch (try race.await()) {
            .chrome => return error.ChromeClosed,
            .deadline => return error.ApprovalExpired,
            .selected => |result| try result,
        }
    }
    const handoff = selected;
    selected = null;
    return handoff;
}

fn acquireConnection(
    io: std.Io,
    bootstrap: TrustedBootstrap,
    deadline: std.Io.Clock.Timestamp,
    selected: *?SelectedConnection,
) !void {
    selected.* = try bootstrap(io, deadline);
}

fn publishedBootstrap(io: std.Io, deadline: std.Io.Clock.Timestamp) !?SelectedConnection {
    const stream = (try mac_bootstrap.connect(io, deadline)) orelse return null;
    return .{ .stream = stream };
}

// The session owns the verified stream after the handoff.
const VerifiedIpc = struct {
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    context: *anyopaque,
    close: *const fn (*anyopaque, std.Io) void,
};

const SessionPhase = enum { opening, redeeming, active, publishing, stopping, finishing };

const IpcLine = struct {
    bytes: [max_request_bytes]u8 = @splat(0),
    len: usize,
};

fn readIpcLine(reader: *std.Io.Reader) !?IpcLine {
    const line = reader.peekDelimiterInclusive('\n') catch |err| switch (err) {
        error.EndOfStream => return if (reader.bufferedLen() == 0) null else error.InvalidReply,
        else => return err,
    };
    // The reader owns mutable backing storage. Erase the consumed bytes
    // before its next use, including any ticket from the delayed open reply.
    defer {
        std.crypto.secureZero(u8, reader.buffered()[0..line.len]);
        reader.toss(line.len);
    }
    if (line.len - 1 > max_request_bytes) return error.InvalidReply;
    var result: IpcLine = .{ .len = line.len - 1 };
    @memcpy(result.bytes[0..result.len], line[0..result.len]);
    return result;
}

fn parseAck(allocator: std.mem.Allocator, body: []const u8) !bool {
    const parsed = try std.json.parseFromSlice(struct { ok: bool }, allocator, body, .{});
    defer parsed.deinit();
    return parsed.value.ok;
}

// Keep writes cancellable as well as reads. A peer which stops consuming
// output cannot prevent the other peer's EOF from ending the session.
const SessionWriter = struct {
    io: std.Io,
    writer: *std.Io.Writer,
    mutex: std.Io.Mutex = .init,

    fn send(self: *SessionWriter, request: IpcRequest, approval_deadline: ?std.Io.Clock.Timestamp) !void {
        var message = request;
        defer std.crypto.secureZero(u8, std.mem.asBytes(&message));
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (approval_deadline) |deadline| {
            if (std.Io.Clock.Timestamp.now(self.io, .awake).compare(.gte, deadline))
                return error.ApprovalExpired;
        }
        defer std.crypto.secureZero(u8, self.writer.buffer);
        try message.writeLine(self.writer);
        try self.writer.flush();
    }

    fn reply(self: *SessionWriter, ok: bool, finish: bool) !bool {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        try writeResponse(self.writer, ok);
        return finish;
    }
};

const SessionEvent = union(enum) {
    chrome: anyerror!?BrowserRequest,
    ipc: anyerror!?IpcLine,
    sent: anyerror!void,
    replied: anyerror!bool,
    deadline: std.Io.Cancelable!void,
};

fn sessionDeadline(io: std.Io, seconds: i64) std.Io.Clock.Timestamp {
    return .fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(seconds) });
}

// The caller has consumed the share frame and hands over only a mutually
// verified IPC stream. On return it exits the native host, closing Chrome's
// stdio port. All reads/writes must use a cancellation-capable Io backend.
fn serveVerified(
    io: std.Io,
    allocator: std.mem.Allocator,
    chrome_reader: *std.Io.Reader,
    chrome_writer: *std.Io.Writer,
    ipc: VerifiedIpc,
    document: Document,
    approval_deadline: std.Io.Clock.Timestamp,
) !void {
    return runSession(io, allocator, chrome_reader, chrome_writer, ipc, .opening, approval_deadline, .{ .open = document });
}

fn runSession(
    io: std.Io,
    allocator: std.mem.Allocator,
    chrome_reader: *std.Io.Reader,
    chrome_writer: *std.Io.Writer,
    ipc: VerifiedIpc,
    initial_phase: SessionPhase,
    approval_deadline: std.Io.Clock.Timestamp,
    opening_request: ?IpcRequest,
) !void {
    defer ipc.close(ipc.context, io);
    if (ipc.reader.buffer.len > max_request_bytes + 1) return error.InvalidIpcBuffer;
    var events: [8]SessionEvent = undefined;
    defer std.crypto.secureZero(u8, std.mem.asBytes(&events));
    var to_ipc: SessionWriter = .{ .io = io, .writer = ipc.writer };
    var to_chrome: SessionWriter = .{ .io = io, .writer = chrome_writer };
    var select: std.Io.Select(SessionEvent) = .init(io, &events);
    defer select.cancelDiscard();
    var phase = initial_phase;
    var closing_deadline: ?std.Io.Clock.Timestamp = null;
    try select.concurrent(.chrome, readRequest, .{ allocator, chrome_reader });
    try select.concurrent(.ipc, readIpcLine, .{ipc.reader});
    if (opening_request) |request| {
        try select.concurrent(.deadline, std.Io.Clock.Timestamp.wait, .{ approval_deadline, io });
        try select.concurrent(.sent, SessionWriter.send, .{ &to_ipc, request, approval_deadline });
    }

    while (true) {
        var event = try select.await();
        defer std.crypto.secureZero(u8, std.mem.asBytes(&event));
        const now = std.Io.Clock.Timestamp.now(io, .awake);
        if ((phase == .opening or phase == .redeeming) and now.compare(.gte, approval_deadline)) return;
        if (closing_deadline) |deadline| {
            if (now.compare(.gte, deadline)) return;
        }
        switch (event) {
            .chrome => |result| {
                const request = (try result) orelse return;
                if (request == .stop and phase != .active) return;
                if (phase != .active) return error.UnexpectedChromeRequest;
                const operation = pairedOperation(request) orelse return error.UnexpectedChromeRequest;
                phase = if (request == .stop) .stopping else .publishing;
                try select.concurrent(.sent, SessionWriter.send, .{ &to_ipc, operation, null });
                try select.concurrent(.chrome, readRequest, .{ allocator, chrome_reader });
            },
            .ipc => |result| {
                var line = (try result) orelse return;
                defer std.crypto.secureZero(u8, &line.bytes);
                const body = line.bytes[0..line.len];
                switch (phase) {
                    .opening => {
                        if (try parseOpenReply(allocator, body)) |received| {
                            var ticket = received;
                            defer std.crypto.secureZero(u8, &ticket);
                            phase = .redeeming;
                            try select.concurrent(.sent, SessionWriter.send, .{
                                &to_ipc, IpcRequest{ .redeem = ticket }, approval_deadline,
                            });
                        } else {
                            phase = .finishing;
                            try select.concurrent(.replied, SessionWriter.reply, .{ &to_chrome, false, true });
                        }
                    },
                    .redeeming, .publishing, .stopping => {
                        const ok = try parseAck(allocator, body);
                        const finish = !ok or phase == .stopping;
                        try select.concurrent(.replied, SessionWriter.reply, .{ &to_chrome, ok, finish });
                        phase = if (finish) .finishing else .active;
                    },
                    .active, .finishing => return error.UnexpectedIpcReply,
                }
                // A final IPC reply may be followed immediately by EOF.
                // Let the pending Chrome reply finish within its window.
                // In every other phase keep watching for idle IPC EOF.
                if (phase != .finishing) try select.concurrent(.ipc, readIpcLine, .{ipc.reader});
            },
            .sent => |result| try result,
            .replied => |result| if (try result) return,
            .deadline => |result| try result,
        }
        if (closing_deadline == null and (phase == .stopping or phase == .finishing)) {
            const deadline = sessionDeadline(io, 2);
            closing_deadline = deadline;
            try select.concurrent(.deadline, std.Io.Clock.Timestamp.wait, .{ deadline, io });
        }
    }
}

fn denyChrome(writer: *std.Io.Writer) !bool {
    try writeResponse(writer, false);
    return false;
}

fn serveChrome(
    io: std.Io,
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    trusted_bootstrap: ?TrustedBootstrap,
) !bool {
    const approval_deadline = sessionDeadline(io, 30);
    const request = (try readRequest(allocator, reader)) orelse return true;
    if (request != .share) return denyChrome(writer);
    const bootstrap = trusted_bootstrap orelse return denyChrome(writer);
    if (comptime builtin.os.tag != .macos) return denyChrome(writer);

    if (approval_deadline.untilNow(io).raw.nanoseconds >= 0) return denyChrome(writer);
    var connection = (selectConnection(io, allocator, reader, bootstrap, approval_deadline) catch |err| {
        if (err == error.ChromeClosed) return false;
        return denyChrome(writer);
    }) orelse return denyChrome(writer);
    if (approval_deadline.untilNow(io).raw.nanoseconds >= 0) {
        connection.stream.close(io);
        return denyChrome(writer);
    }

    var input_buffer: [max_request_bytes + 1]u8 = undefined;
    var output_buffer: [max_request_bytes]u8 = undefined;
    var ipc_reader = connection.stream.reader(io, &input_buffer);
    var ipc_writer = connection.stream.writer(io, &output_buffer);
    // runSession owns the single close from this point, including errors.
    try serveVerified(io, allocator, reader, writer, .{
        .reader = &ipc_reader.interface,
        .writer = &ipc_writer.interface,
        .context = &connection,
        .close = SelectedConnection.close,
    }, request.share, approval_deadline);
    return true;
}

pub fn main() u8 {
    const allocator = std.heap.page_allocator;
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var input_buffer: [256]u8 = undefined;
    var output_buffer: [32]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(io, &input_buffer);
    var stdout = std.Io.File.stdout().writerStreaming(io, &output_buffer);
    const ok = serveChrome(
        io,
        allocator,
        &stdin.interface,
        &stdout.interface,
        if (builtin.os.tag == .macos) publishedBootstrap else null,
    ) catch return 1;
    return if (ok) 0 else 1;
}

test "Web Debugger host rejects an unpaired share and emits only a framed denial" {
    const body = "{\"type\":\"share\",\"document\":\"doc-123\"}";
    const length: u32 = body.len;
    const prefix: [4]u8 = @bitCast(length);
    var frame: [4 + body.len]u8 = undefined;
    @memcpy(frame[0..4], &prefix);
    @memcpy(frame[4..], body);
    var reader: std.Io.Reader = .fixed(&frame);
    var storage: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&storage);
    try std.testing.expect(!try serveChrome(std.testing.io, std.testing.allocator, &reader, &writer, null));
    const response = writer.buffered();
    const response_length: u32 = @bitCast(response[0..4].*);
    try std.testing.expectEqual(@as(usize, response_length), response.len - 4);
    try std.testing.expectEqualStrings("{\"ok\":false}", response[4..]);
}

test "Web Debugger host rejects oversized, partial and zero-length Chrome frames" {
    const oversize: [4]u8 = @bitCast(@as(u32, max_request_bytes + 1));
    var large: std.Io.Reader = .fixed(&oversize);
    var partial: std.Io.Reader = .fixed(oversize[0..3]);
    var zero: std.Io.Reader = .fixed(&.{ 0, 0, 0, 0 });
    try std.testing.expectError(error.InvalidFrame, readRequest(std.testing.allocator, &large));
    try std.testing.expectError(error.InvalidFrame, readRequest(std.testing.allocator, &partial));
    try std.testing.expectError(error.InvalidFrame, readRequest(std.testing.allocator, &zero));
    const truncated: [4]u8 = @bitCast(@as(u32, 1));
    var missing_body: std.Io.Reader = .fixed(&truncated);
    try std.testing.expectError(error.EndOfStream, readRequest(std.testing.allocator, &missing_body));
}

test "Web Debugger host rejects Chrome-supplied authorization and malformed counts" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{
        "{\"type\":\"share\",\"document\":\"doc\",\"ticket\":\"none\"}",
        "{\"type\":\"share\",\"document\":\"https://example.test\"}",
        "{\"type\":\"stop\",\"task\":3928}",
        "{\"type\":\"web_host_redeem\"}",
        "{\"type\":\"publish\",\"sequence\":1,\"count\":-0}",
        "{\"type\":\"publish\",\"sequence\":1,\"count\":1e2}",
        "{\"type\":\"publish\",\"sequence\":1,\"count\":18446744073709551616}",
        "{\"type\":\"publish\",\"sequence\":0,\"count\":0}",
        "{\"type\":\"publish\",\"sequence\":1,\"count\":0,\"count\":1}",
    }) |body| {
        if (parseRequest(allocator, body)) |_| return error.AcceptedInvalidRequest else |_| {}
    }
}

test "Web Debugger host keeps share separate from paired count and stop" {
    const allocator = std.testing.allocator;
    const share = try parseRequest(allocator, "{\"type\":\"share\",\"document\":\"doc-123\"}");
    try std.testing.expectEqualStrings("doc-123", share.share.bytes[0..share.share.len]);
    try std.testing.expect(pairedOperation(share) == null);

    var storage: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&storage);
    try (IpcRequest{ .open = share.share }).writeLine(&writer);
    try (IpcRequest{ .redeem = @splat(0xab) }).writeLine(&writer);
    const count = try parseRequest(allocator, "{\"type\":\"publish\",\"sequence\":1,\"count\":0}");
    try pairedOperation(count).?.writeLine(&writer);
    const stop = try parseRequest(allocator, "{\"type\":\"stop\"}");
    try pairedOperation(stop).?.writeLine(&writer);
    try std.testing.expectEqualStrings(
        "{\"method\":\"web_host_open\",\"document\":\"doc-123\"}\n" ++
            "{\"method\":\"web_host_redeem\",\"ticket\":\"abababababababababababababababababababababababababababababababab\"}\n" ++
            "{\"method\":\"web_host_publish\",\"sequence\":1,\"count\":0}\n" ++
            "{\"method\":\"web_host_stop\"}\n",
        writer.buffered(),
    );
}

test "Web Debugger host accepts a ticket only in a successful open reply" {
    const allocator = std.testing.allocator;
    const hex = "abababababababababababababababababababababababababababababababab";
    const expected: Ticket = @splat(0xab);
    try std.testing.expectEqual(
        @as(?Ticket, expected),
        try parseOpenReply(allocator, "{\"ok\":true,\"ticket\":\"" ++ hex ++ "\"}"),
    );
    try std.testing.expect(try parseOpenReply(allocator, "{\"ok\":false}") == null);
    try std.testing.expectError(error.InvalidReply, parseOpenReply(allocator, "{\"ok\":true}"));
    try std.testing.expectError(
        error.InvalidReply,
        parseOpenReply(allocator, "{\"ok\":false,\"ticket\":\"" ++ hex ++ "\"}"),
    );
}

test "Web Debugger host sends neither open nor redeem after waiting past the approval deadline" {
    const DelayedLock = struct {
        sender: *SessionWriter,
        elapsed: std.Io.Timestamp = .zero,

        const vtable: std.Io.VTable = blk: {
            var table = std.Io.failing.vtable.*;
            table.now = now;
            table.futexWait = wait;
            table.futexWake = wake;
            break :blk table;
        };

        fn now(context: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            std.debug.assert(clock == .awake);
            const self: *@This() = @ptrCast(@alignCast(context.?));
            return self.elapsed;
        }

        fn wait(context: ?*anyopaque, _: *const u32, _: u32, _: std.Io.Timeout) std.Io.Cancelable!void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            // Deterministically release the held lock at the deadline.
            self.elapsed = .{ .nanoseconds = 1 };
            self.sender.mutex.unlock(self.sender.io);
        }

        fn wake(_: ?*anyopaque, _: *const u32, _: u32) void {}
    };

    const share = try parseRequest(std.testing.allocator, "{\"type\":\"share\",\"document\":\"doc-123\"}");
    const requests = [_]IpcRequest{ .{ .open = share.share }, .{ .redeem = @splat(0xa5) } };
    const deadline: std.Io.Clock.Timestamp = .{ .clock = .awake, .raw = .{ .nanoseconds = 1 } };
    for (requests) |request| {
        var storage: [256]u8 = @splat(0);
        var writer: std.Io.Writer = .fixed(&storage);
        var sender: SessionWriter = .{ .io = undefined, .writer = &writer };
        var lock: DelayedLock = .{ .sender = &sender };
        sender.io = .{ .userdata = &lock, .vtable = &DelayedLock.vtable };
        try std.testing.expect(sender.mutex.tryLock());
        try std.testing.expectError(error.ApprovalExpired, sender.send(request, deadline));
        try std.testing.expectEqual(deadline.raw.nanoseconds, lock.elapsed.nanoseconds);
        try std.testing.expectEqual(@as(usize, 0), writer.buffered().len);
    }
}

const ParkedTestReader = struct {
    event: std.Io.Event = .unset,
    reader: std.Io.Reader = .{
        .buffer = &.{},
        .seek = 0,
        .end = 0,
        .vtable = &.{ .stream = stream },
    },

    fn stream(reader: *std.Io.Reader, _: *std.Io.Writer, _: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *ParkedTestReader = @fieldParentPtr("reader", reader);
        self.event.wait(std.testing.io) catch return error.ReadFailed;
        return error.EndOfStream;
    }
};

fn recordTestClose(context: *anyopaque, _: std.Io) void {
    const closed: *usize = @ptrCast(@alignCast(context));
    closed.* += 1;
}

test "Web Debugger host closes an idle session on IPC EOF without a Chrome publish" {
    var chrome: ParkedTestReader = .{};
    var ipc_reader: std.Io.Reader = .fixed("");
    var chrome_bytes: [64]u8 = undefined;
    var chrome_writer: std.Io.Writer = .fixed(&chrome_bytes);
    var ipc_bytes: [256]u8 = undefined;
    var ipc_writer: std.Io.Writer = .fixed(&ipc_bytes);
    var close_count: usize = 0;
    try runSession(
        std.testing.io,
        std.testing.allocator,
        &chrome.reader,
        &chrome_writer,
        .{ .reader = &ipc_reader, .writer = &ipc_writer, .context = &close_count, .close = recordTestClose },
        .active,
        sessionDeadline(std.testing.io, 30),
        null,
    );
    try std.testing.expectEqual(@as(usize, 1), close_count);
    try std.testing.expectEqual(@as(usize, 0), chrome_writer.buffered().len);
    try std.testing.expectEqual(@as(usize, 0), ipc_writer.buffered().len);
}

test "Web Debugger host cancels pending approval on Chrome stop or EOF" {
    const body = "{\"type\":\"stop\"}";
    const prefix: [4]u8 = @bitCast(@as(u32, body.len));
    const stop_frame = prefix ++ body.*;
    const share = try parseRequest(std.testing.allocator, "{\"type\":\"share\",\"document\":\"doc-123\"}");

    for ([_][]const u8{ "", &stop_frame }) |input| {
        var chrome: std.Io.Reader = .fixed(input);
        var pending_ipc: ParkedTestReader = .{};
        var chrome_bytes: [64]u8 = undefined;
        var chrome_writer: std.Io.Writer = .fixed(&chrome_bytes);
        var ipc_bytes: [256]u8 = undefined;
        var ipc_writer: std.Io.Writer = .fixed(&ipc_bytes);
        var close_count: usize = 0;
        try serveVerified(
            std.testing.io,
            std.testing.allocator,
            &chrome,
            &chrome_writer,
            .{ .reader = &pending_ipc.reader, .writer = &ipc_writer, .context = &close_count, .close = recordTestClose },
            share.share,
            sessionDeadline(std.testing.io, 30),
        );
        try std.testing.expectEqual(@as(usize, 1), close_count);
        try std.testing.expectEqual(@as(usize, 0), chrome_writer.buffered().len);
    }
}

test "Web Debugger host flushes the final Chrome reply when IPC closes after denial" {
    var chrome: ParkedTestReader = .{};
    var denial = "{\"ok\":false}\n".*;
    var ipc_reader: std.Io.Reader = .fixed(&denial);
    var chrome_bytes: [64]u8 = undefined;
    var chrome_writer: std.Io.Writer = .fixed(&chrome_bytes);
    var ipc_bytes: [256]u8 = undefined;
    var ipc_writer: std.Io.Writer = .fixed(&ipc_bytes);
    var close_count: usize = 0;
    const share = try parseRequest(std.testing.allocator, "{\"type\":\"share\",\"document\":\"doc-123\"}");

    try serveVerified(
        std.testing.io,
        std.testing.allocator,
        &chrome.reader,
        &chrome_writer,
        .{ .reader = &ipc_reader, .writer = &ipc_writer, .context = &close_count, .close = recordTestClose },
        share.share,
        sessionDeadline(std.testing.io, 30),
    );
    const reply = chrome_writer.buffered();
    try std.testing.expectEqual(@as(usize, 4 + "{\"ok\":false}".len), reply.len);
    try std.testing.expectEqualStrings("{\"ok\":false}", reply[4..]);
    try std.testing.expectEqual(@as(usize, 1), close_count);
}
