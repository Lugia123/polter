//! Chrome Native Messaging probe host for the chrome-gemini-web extension.
//!
//! This program speaks exactly one protocol: Chrome's Native Messaging frame
//! format, a 4-byte length in the host's native byte order followed by a UTF-8
//! JSON body. It accepts exactly one request per process, answers it, and
//! exits. The only accepted requests are `{"type":"version"}` and
//! `{"type":"status"}`. Anything else is refused silently: no bytes on stdout,
//! no bytes on stderr, exit status 1.
//!
//! It never opens a file, inspects an environment variable, reads a
//! credential, runs a command, opens a socket, or talks to Polter, an agent
//! CLI, Chrome, or a web page. It is a fixed version/status probe used for
//! install detection and nothing more.

const std = @import("std");

/// Largest request body accepted. The two valid bodies are 18 bytes; the cap
/// exists so that a hostile length prefix is refused before a single body
/// byte is read. Chrome documents 64 MiB as the ceiling for a message sent
/// to a native host, so this component is far stricter than the wire format
/// requires.
pub const max_request_bytes: u32 = 256;

/// Chrome documents a 1 MiB ceiling for a message from the host to the
/// browser. Every fixed response is far below it; a unit test holds it.
pub const chrome_max_response_bytes: usize = 1024 * 1024;

/// The protocol revision reported in every response.
pub const protocol_version: u32 = 1;

/// The component version. Keep in sync with build.zig.zon.
pub const component_version = "0.1.0";

/// Built from the constants above so the reported protocol number cannot
/// drift from the code that checks requests.
pub const response_version = std.fmt.comptimePrint(
    "{{\"protocol\":{d},\"version\":\"{s}\"}}",
    .{ protocol_version, component_version },
);

pub const response_status = std.fmt.comptimePrint(
    "{{\"protocol\":{d},\"status\":\"not-connected\"}}",
    .{protocol_version},
);

/// Why a frame was refused. The reason is internal to this file and its
/// tests; on the wire every rejection is the same silence plus exit status 1.
pub const Rejection = enum {
    /// Fewer than four prefix bytes were available before EOF.
    truncated_prefix,
    /// The declared body length is zero.
    zero_length,
    /// The declared body length exceeds `max_request_bytes`.
    too_large,
    /// EOF arrived before the declared body length was read.
    truncated_payload,
    /// The body is not valid UTF-8.
    invalid_utf8,
    /// The body is not a JSON object in the fixed schema.
    invalid_json,
    /// The object has no `type` member.
    empty_object,
    /// A member other than `type` was present.
    unknown_field,
    /// `type` appeared more than once.
    duplicate_field,
    /// The `type` value is neither `version` nor `status`.
    unknown_kind,
    /// Bytes follow the closing brace that are not JSON whitespace.
    trailing_data,
};

/// What one run of `serve` did.
pub const Outcome = union(enum) {
    /// One fixed response was written; the payload is its full frame length.
    answered: usize,
    /// stdout reached EOF cleanly before any frame byte arrived.
    closed,
    /// The frame was refused; nothing was written.
    rejected: Rejection,
};

const ParseError = error{
    InvalidJson,
    EmptyObject,
    UnknownField,
    DuplicateField,
    UnknownKind,
    TrailingData,
};

const Query = enum { version, status };

/// A strict parser for the two accepted requests. It deliberately does not
/// implement the whole JSON grammar: escapes, numbers, nested values, and
/// arrays are not part of the fixed schema and are refused as invalid JSON
/// rather than interpreted. Duplicate members are detected by the member
/// loop, not by a "last one wins" map.
const Parser = struct {
    bytes: []const u8,
    index: usize = 0,

    fn peek(self: *const Parser) ?u8 {
        return if (self.index < self.bytes.len) self.bytes[self.index] else null;
    }

    fn advance(self: *Parser) ?u8 {
        const byte = self.peek() orelse return null;
        self.index += 1;
        return byte;
    }

    fn expect(self: *Parser, want: u8) ParseError!void {
        if (self.advance() != want) return error.InvalidJson;
    }

    fn skipWhitespace(self: *Parser) void {
        while (self.peek()) |byte| {
            switch (byte) {
                ' ', '\t', '\n', '\r' => self.index += 1,
                else => return,
            }
        }
    }

    /// A JSON string with no escape sequences. The schema's names and values
    /// are plain ASCII, so an escape is not part of it.
    fn parseString(self: *Parser) ParseError![]const u8 {
        try self.expect('"');
        const start = self.index;
        while (self.advance()) |byte| {
            switch (byte) {
                '"' => return self.bytes[start .. self.index - 1],
                '\\' => return error.InvalidJson,
                0x00...0x1f => return error.InvalidJson,
                else => {},
            }
        }
        return error.InvalidJson;
    }
};

fn parseRequest(body: []const u8) ParseError!Query {
    var parser: Parser = .{ .bytes = body };

    parser.skipWhitespace();
    try parser.expect('{');
    parser.skipWhitespace();

    if (parser.peek() == '}') {
        parser.index += 1;
        parser.skipWhitespace();
        if (parser.index != body.len) return error.TrailingData;
        return error.EmptyObject;
    }

    var query: ?Query = null;
    while (true) {
        parser.skipWhitespace();
        const name = try parser.parseString();
        if (!std.mem.eql(u8, name, "type")) return error.UnknownField;
        if (query != null) return error.DuplicateField;

        parser.skipWhitespace();
        try parser.expect(':');
        parser.skipWhitespace();

        const value = try parser.parseString();
        if (std.mem.eql(u8, value, "version")) {
            query = .version;
        } else if (std.mem.eql(u8, value, "status")) {
            query = .status;
        } else {
            return error.UnknownKind;
        }

        parser.skipWhitespace();
        const separator = parser.advance() orelse return error.InvalidJson;
        if (separator == '}') break;
        if (separator != ',') return error.InvalidJson;
    }

    parser.skipWhitespace();
    if (parser.index != body.len) return error.TrailingData;
    return query orelse error.EmptyObject;
}

fn rejectionFor(err: ParseError) Rejection {
    return switch (err) {
        error.InvalidJson => .invalid_json,
        error.EmptyObject => .empty_object,
        error.UnknownField => .unknown_field,
        error.DuplicateField => .duplicate_field,
        error.UnknownKind => .unknown_kind,
        error.TrailingData => .trailing_data,
    };
}

/// Serve one request. A rejected frame writes nothing and returns
/// `.rejected`; an I/O failure is returned as an error. The caller owns the
/// process exit status.
pub fn serve(reader: *std.Io.Reader, writer: *std.Io.Writer) !Outcome {
    var prefix: [4]u8 = undefined;
    // `readSliceShort` reports EOF by a short count, never by EndOfStream.
    const prefix_bytes = try reader.readSliceShort(&prefix);
    if (prefix_bytes == 0) return .closed;
    if (prefix_bytes != prefix.len) return .{ .rejected = .truncated_prefix };

    // Chrome's length prefix is in the host's native byte order.
    const declared: u32 = @bitCast(prefix);
    if (declared == 0) return .{ .rejected = .zero_length };
    if (declared > max_request_bytes) return .{ .rejected = .too_large };

    var body_buffer: [max_request_bytes]u8 = undefined;
    const body = body_buffer[0..@as(usize, declared)];
    reader.readSliceAll(body) catch |err| switch (err) {
        error.EndOfStream => return .{ .rejected = .truncated_payload },
        else => return err,
    };

    if (!std.unicode.utf8ValidateSlice(body)) {
        return .{ .rejected = .invalid_utf8 };
    }

    const query = parseRequest(body) catch |err| {
        return .{ .rejected = rejectionFor(err) };
    };

    const payload = switch (query) {
        .version => response_version,
        .status => response_status,
    };
    const payload_len: u32 = @intCast(payload.len);
    const response_prefix: [4]u8 = @bitCast(payload_len);
    try writer.writeAll(&response_prefix);
    try writer.writeAll(payload);
    try writer.flush();

    return .{ .answered = @as(usize, payload_len) + 4 };
}

/// No `std.process.Init` parameter on purpose: the standard start code builds
/// an environment map for that signature. This program must not look at the
/// environment at all, so it takes no arguments and uses the pre-initialized
/// single-threaded Io, which needs no allocator.
pub fn main() u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    var input_buffer: [64]u8 = undefined;
    var output_buffer: [256]u8 = undefined;
    var stdin_reader = std.Io.File.stdin().readerStreaming(io, &input_buffer);
    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &output_buffer);

    const outcome = serve(&stdin_reader.interface, &stdout_writer.interface) catch return 1;
    return switch (outcome) {
        // The response was flushed inside `serve`.
        .answered, .closed => 0,
        .rejected => 1,
    };
}
