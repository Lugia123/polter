//! App end of the independent native DOM host protocol.
const std = @import("std");

pub const frame_limit = 512;
pub const approval_ms = 30_000;
pub const session_ms = 60_000;
pub const read_ms = 3_000;

pub const Document = struct {
    bytes: [128]u8 = undefined,
    len: usize,

    pub fn slice(self: *const Document) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn parse(value: ?std.json.Value) !Document {
        const field = value orelse return error.InvalidDomFrame;
        if (field != .string or field.string.len == 0 or field.string.len > 128) return error.InvalidDomFrame;
        for (field.string) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return error.InvalidDomFrame;
        }
        var result: Document = .{ .len = field.string.len };
        @memcpy(result.bytes[0..result.len], field.string);
        return result;
    }
};

pub const Counts = struct { elements: u32, links: u32, forms: u32 };
pub const Result = struct { id: u32, document: Document, counts: ?Counts };
pub const Message = union(enum) { debug_open: Document, debug_stop, dom_result: Result };

fn number(value: ?std.json.Value) !u32 {
    const field = value orelse return error.InvalidDomFrame;
    if (field != .number_string) return error.InvalidDomFrame;
    for (field.number_string) |c| if (!std.ascii.isDigit(c)) return error.InvalidDomFrame;
    return std.fmt.parseInt(u32, field.number_string, 10) catch error.InvalidDomFrame;
}

pub fn parse(body: []const u8) !Message {
    if (body.len == 0 or body.len > frame_limit or !std.unicode.utf8ValidateSlice(body) or
        std.mem.findAny(u8, body, "\r\n") != null) return error.InvalidDomFrame;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, body, .{
        .duplicate_field_behavior = .@"error",
        .parse_numbers = false,
    });
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidDomFrame;
    const object = parsed.value.object;
    const kind = object.get("type") orelse return error.InvalidDomFrame;
    if (kind != .string) return error.InvalidDomFrame;
    const tag = std.meta.stringToEnum(std.meta.Tag(Message), kind.string) orelse return error.InvalidDomFrame;
    return switch (tag) {
        .debug_open => if (object.count() == 2)
            .{ .debug_open = try Document.parse(object.get("document")) }
        else
            error.InvalidDomFrame,
        .debug_stop => if (object.count() == 1) .debug_stop else error.InvalidDomFrame,
        .dom_result => result: {
            const ok = object.get("ok") orelse return error.InvalidDomFrame;
            if (ok != .bool or object.count() != @as(usize, if (ok.bool) 7 else 4)) return error.InvalidDomFrame;
            const id = try number(object.get("id"));
            if (id == 0) return error.InvalidDomFrame;
            break :result .{ .dom_result = .{
                .id = id,
                .document = try Document.parse(object.get("document")),
                .counts = if (ok.bool) .{
                    .elements = try number(object.get("elements")),
                    .links = try number(object.get("links")),
                    .forms = try number(object.get("forms")),
                } else null,
            } };
        },
    };
}
