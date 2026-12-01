const std = @import("std");
const builtin = @import("builtin");
const host = @import("host");
const Outcome = host.Outcome;
const Rejection = host.Rejection;
const serve = host.serve;
const response_version = host.response_version;
const response_status = host.response_status;
const max_request_bytes = host.max_request_bytes;
const chrome_max_response_bytes = host.chrome_max_response_bytes;

// ---------------------------------------------------------------------------
// Tests. Run with `zig build test` from this directory. Every rejection test
// is a negative control for one guard in `serve` or `parseRequest`; each names
// the exact rejection it expects so a removed guard fails loudly instead of
// changing one silence into another.

const testing = std.testing;

const Run = struct {
    outcome: Outcome,
    output: []const u8,
    consumed: usize,
    remaining: []const u8,
};

fn appendFrame(target: []u8, body: []const u8) []u8 {
    std.debug.assert(target.len >= body.len + 4);
    const prefix: [4]u8 = @bitCast(@as(u32, @intCast(body.len)));
    @memcpy(target[0..4], &prefix);
    @memcpy(target[4..][0..body.len], body);
    return target[0 .. body.len + 4];
}

fn runOnce(input: []const u8, output_buffer: []u8) !Run {
    var reader = std.Io.Reader.fixed(input);
    var writer = std.Io.Writer.fixed(output_buffer);
    const outcome = try serve(&reader, &writer);
    return .{
        .outcome = outcome,
        .output = output_buffer[0..writer.end],
        .consumed = reader.seek,
        .remaining = input[reader.seek..],
    };
}

fn expectRejected(run: Run, want: Rejection) !void {
    const got = switch (run.outcome) {
        .rejected => |reason| reason,
        .answered => return error.ExpectedRejection,
        .closed => return error.ExpectedRejection,
    };
    try testing.expectEqual(want, got);
    // A rejection is silent: not one byte may have reached stdout.
    try testing.expectEqual(@as(usize, 0), run.output.len);
}

fn expectAnswered(run: Run, expected_payload: []const u8) !void {
    const answered = switch (run.outcome) {
        .answered => |bytes| bytes,
        .rejected => return error.ExpectedAnswer,
        .closed => return error.ExpectedAnswer,
    };
    try testing.expectEqual(expected_payload.len + 4, answered);

    var expected_buffer: [512]u8 = undefined;
    const expected = appendFrame(&expected_buffer, expected_payload);
    try testing.expectEqualSlices(u8, expected, run.output);
}

test "version query answers exactly one fixed version frame" {
    var input_buffer: [64]u8 = undefined;
    const input = appendFrame(&input_buffer, "{\"type\":\"version\"}");

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(input, &output_buffer);

    try expectAnswered(run, response_version);
    try testing.expectEqual(@as(usize, 0), run.remaining.len);
}

test "status query answers the fixed not-connected status and nothing else" {
    var input_buffer: [64]u8 = undefined;
    const input = appendFrame(&input_buffer, "{\"type\":\"status\"}");

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(input, &output_buffer);

    try expectAnswered(run, response_status);
    try testing.expectEqual(@as(usize, 0), run.remaining.len);
    try testing.expect(std.mem.indexOf(u8, response_status, "\"status\":\"not-connected\"") != null);
    // The probe is not connected to anything; it must never claim it is.
    try testing.expect(std.mem.indexOf(u8, response_status, "\"connected\":true") == null);
}

test "json whitespace around the fixed schema is accepted" {
    var input_buffer: [64]u8 = undefined;
    const input = appendFrame(&input_buffer, " \n\t{ \"type\" : \"status\" }\r\n");

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(input, &output_buffer);

    try expectAnswered(run, response_status);
}

test "a request of exactly the cap is answered" {
    var body_buffer: [max_request_bytes]u8 = undefined;
    const valid = "{\"type\":\"status\"}";
    @memcpy(body_buffer[0..valid.len], valid);
    @memset(body_buffer[valid.len..], ' ');

    var input_buffer: [max_request_bytes + 4]u8 = undefined;
    const input = appendFrame(&input_buffer, &body_buffer);

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(input, &output_buffer);

    try expectAnswered(run, response_status);
}

test "a length one above the cap is rejected before the body is read" {
    // Only the prefix is present. If the cap were checked after the body read
    // this would report `truncated_payload`; the expected value is the point.
    const declared: u32 = max_request_bytes + 1;
    const input: [4]u8 = @bitCast(declared);

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(&input, &output_buffer);

    try expectRejected(run, .too_large);
    try testing.expectEqual(@as(usize, 4), run.consumed);
}

test "a zero length frame is rejected" {
    const input = [_]u8{ 0, 0, 0, 0 };

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(&input, &output_buffer);

    try expectRejected(run, .zero_length);
    try testing.expectEqual(@as(usize, 4), run.consumed);
}

test "a truncated length prefix is rejected" {
    const input = [_]u8{ 0x20, 0x00, 0x00 };

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(&input, &output_buffer);

    try expectRejected(run, .truncated_prefix);
}

test "a truncated body is rejected" {
    var input_buffer: [16]u8 = undefined;
    const declared: [4]u8 = @bitCast(@as(u32, 20));
    @memcpy(input_buffer[0..4], &declared);
    @memcpy(input_buffer[4..9], "{\"typ");

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(input_buffer[0..9], &output_buffer);

    try expectRejected(run, .truncated_payload);
}

test "clean eof before any frame exits silently" {
    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(&[_]u8{}, &output_buffer);

    switch (run.outcome) {
        .closed => {},
        .rejected => return error.ExpectedClose,
        .answered => return error.ExpectedClose,
    }
    try testing.expectEqual(@as(usize, 0), run.output.len);
}

test "invalid utf8 is rejected before json parsing" {
    var input_buffer: [64]u8 = undefined;
    // A valid-looking request whose value contains a lone 0xFF byte. JSON
    // parsing would call this an unknown kind; UTF-8 validation must win.
    const input = appendFrame(&input_buffer, "{\"type\":\"vers\xffon\"}");

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(input, &output_buffer);

    try expectRejected(run, .invalid_utf8);
}

test "an unknown query kind is rejected" {
    var input_buffer: [64]u8 = undefined;
    const input = appendFrame(&input_buffer, "{\"type\":\"write\"}");

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(input, &output_buffer);

    try expectRejected(run, .unknown_kind);
}

test "an extra field is rejected" {
    var input_buffer: [64]u8 = undefined;
    const input = appendFrame(&input_buffer, "{\"type\":\"version\",\"extra\":true}");

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(input, &output_buffer);

    try expectRejected(run, .unknown_field);
}

test "a duplicate type field is rejected" {
    var input_buffer: [64]u8 = undefined;
    const input = appendFrame(&input_buffer, "{\"type\":\"version\",\"type\":\"status\"}");

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(input, &output_buffer);

    try expectRejected(run, .duplicate_field);
}

test "a non-string query kind is rejected" {
    var input_buffer: [64]u8 = undefined;
    const input = appendFrame(&input_buffer, "{\"type\":1}");

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(input, &output_buffer);

    try expectRejected(run, .invalid_json);
}

test "an empty object is rejected" {
    var input_buffer: [64]u8 = undefined;
    const input = appendFrame(&input_buffer, "{}");

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(input, &output_buffer);

    try expectRejected(run, .empty_object);
}

test "a missing type field is rejected" {
    var input_buffer: [64]u8 = undefined;
    const input = appendFrame(&input_buffer, "{\"kind\":\"version\"}");

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(input, &output_buffer);

    try expectRejected(run, .unknown_field);
}

test "trailing data after the object is rejected" {
    var input_buffer: [64]u8 = undefined;
    const input = appendFrame(&input_buffer, "{\"type\":\"version\"}x");

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(input, &output_buffer);

    try expectRejected(run, .trailing_data);
}

test "an unterminated string is rejected" {
    var input_buffer: [64]u8 = undefined;
    const input = appendFrame(&input_buffer, "{\"type\":\"version}");

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(input, &output_buffer);

    try expectRejected(run, .invalid_json);
}

test "escapes are outside the fixed schema" {
    var input_buffer: [64]u8 = undefined;
    // Backslash-u-0069 would spell "i" in full JSON; the fixed schema names
    // the two strings literally and refuses escapes.
    const input = appendFrame(&input_buffer, "{\"type\":\"vers\\u0069on\"}");

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(input, &output_buffer);

    try expectRejected(run, .invalid_json);
}

test "a raw control byte inside a string is rejected" {
    var input_buffer: [64]u8 = undefined;
    const input = appendFrame(&input_buffer, "{\"type\":\"ver\nsion\"}");

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(input, &output_buffer);

    try expectRejected(run, .invalid_json);
}

test "a non-object root is rejected" {
    var input_buffer: [64]u8 = undefined;
    const input = appendFrame(&input_buffer, "[\"version\"]");

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(input, &output_buffer);

    try expectRejected(run, .invalid_json);
}

test "the schema is case-sensitive" {
    var input_buffer: [64]u8 = undefined;
    const input = appendFrame(&input_buffer, "{\"Type\":\"version\"}");

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(input, &output_buffer);

    try expectRejected(run, .unknown_field);
}

test "repeated frames are not answered; only the first is served" {
    var input_buffer: [128]u8 = undefined;
    const first = appendFrame(&input_buffer, "{\"type\":\"version\"}");
    const second = appendFrame(input_buffer[first.len..], "{\"type\":\"status\"}");
    const input = input_buffer[0 .. first.len + second.len];

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(input, &output_buffer);

    try expectAnswered(run, response_version);
    // Exactly one frame consumed and exactly one response emitted: the second
    // request is left unread, so a Chatty client cannot get a second answer.
    try testing.expectEqual(first.len, run.consumed);
    try testing.expectEqualSlices(u8, second, run.remaining);
}

test "the response length prefix is native byte order" {
    var input_buffer: [64]u8 = undefined;
    const input = appendFrame(&input_buffer, "{\"type\":\"version\"}");

    var output_buffer: [512]u8 = undefined;
    const run = try runOnce(input, &output_buffer);

    const expected_prefix: [4]u8 = @bitCast(@as(u32, @intCast(response_version.len)));
    try testing.expectEqualSlices(u8, &expected_prefix, run.output[0..4]);

    // Chrome reads the prefix in the host's native byte order, so on a
    // little-endian host the first byte is the low byte of the length.
    if (builtin.cpu.arch.endian() == .little) {
        try testing.expectEqual(@as(u8, @intCast(response_version.len)), run.output[0]);
    } else {
        try testing.expectEqual(@as(u8, 0), run.output[0]);
    }
}

test "fixed responses stay below chrome's host-to-browser ceiling" {
    try testing.expect(response_version.len <= chrome_max_response_bytes);
    try testing.expect(response_status.len <= chrome_max_response_bytes);
}
