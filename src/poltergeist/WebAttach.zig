//! The independently authorized attach channel only transports this action
//! list and its redacted response shapes.
const std = @import("std");
const Value = std.json.Value;
const Object = std.json.ObjectMap;
const Document = @import("WebDom.zig").Document;

pub const command_limit = 2048;
pub const result_limit = 16384;

pub const Scope = enum {
    observe,
    control,
    interact,

    pub fn allows(self: Scope, action: Action) bool {
        return switch (self) {
            .observe => !action.executionControl(),
            .control => !action.interaction(),
            .interact => action.interaction(),
        };
    }
};

pub const Action = enum {
    scripts,
    setBreakpoint,
    removeBreakpoint,
    stack,
    stepOver,
    stepInto,
    stepOut,
    @"resume",
    console,
    network,
    dom,
    css,
    performance,
    click,
    input,

    pub fn interaction(self: Action) bool {
        return self == .click or self == .input;
    }

    pub fn executionControl(self: Action) bool {
        return switch (self) {
            .setBreakpoint, .removeBreakpoint, .stepOver, .stepInto, .stepOut, .@"resume", .click, .input => true,
            else => false,
        };
    }
};

pub const Request = struct {
    action: Action,
    args: Object,

    /// The wire parser owns args and hands its values over for normalization.
    pub fn parse(action_value: ?Value, args_value: ?Value) ?Request {
        const action = std.meta.stringToEnum(Action, text(action_value) orelse return null) orelse return null;
        const args = object(args_value) orelse return null;
        const valid = switch (action) {
            .scripts => args.count() == 0 or (args.count() == 1 and normalizeU32(args.getPtr("cursor"))),
            .setBreakpoint => normalizeLocation(args),
            .removeBreakpoint => args.count() == 1 and identifier(args.get("breakpointId")) != null,
            .dom, .css, .click => args.count() == 1 and selector(args.get("selector")),
            .input => args.count() == 2 and selector(args.get("selector")) and
                if (text(args.get("text"))) |s| s.len <= command_limit and std.unicode.utf8ValidateSlice(s) else false,
            else => args.count() == 0,
        };
        return if (valid) .{ .action = action, .args = args } else null;
    }

    fn scriptOffset(self: Request) u32 {
        return unsigned(u32, self.args.get("cursor")) orelse 0;
    }
};

pub const Result = struct { id: u32, document: Document, value: ?Value };
pub const Open = struct { document: Document, scope: Scope };
pub const Approved = struct { id: u32, document: Document };
pub const Message = union(enum) { attach_open: Open, attach_stop, attach_approved: Approved, attach_result: Result };

pub fn parse(alloc: std.mem.Allocator, body: []const u8) !Message {
    if (body.len == 0 or body.len > result_limit or !std.unicode.utf8ValidateSlice(body) or
        std.mem.findAny(u8, body, "\r\n") != null) return error.InvalidAttachFrame;
    const value = try std.json.parseFromSliceLeaky(Value, alloc, body, .{
        .duplicate_field_behavior = .@"error",
        .parse_numbers = false,
    });
    const fields = object(value) orelse return error.InvalidAttachFrame;
    const tag = std.meta.stringToEnum(std.meta.Tag(Message), text(fields.get("type")) orelse return error.InvalidAttachFrame) orelse
        return error.InvalidAttachFrame;
    if (tag != .attach_result and body.len > command_limit) return error.InvalidAttachFrame;
    return switch (tag) {
        .attach_open => open: {
            if (fields.count() != 3) return error.InvalidAttachFrame;
            const scope = std.meta.stringToEnum(Scope, text(fields.get("scope")) orelse return error.InvalidAttachFrame) orelse
                return error.InvalidAttachFrame;
            break :open .{ .attach_open = .{ .document = try Document.parse(fields.get("document")), .scope = scope } };
        },
        .attach_stop => if (fields.count() == 1) .attach_stop else error.InvalidAttachFrame,
        .attach_approved => approved: {
            if (fields.count() != 3) return error.InvalidAttachFrame;
            const id = unsigned(u32, fields.get("id")) orelse return error.InvalidAttachFrame;
            if (id == 0) return error.InvalidAttachFrame;
            break :approved .{ .attach_approved = .{ .id = id, .document = try Document.parse(fields.get("document")) } };
        },
        .attach_result => result: {
            const ok = fields.get("ok") orelse return error.InvalidAttachFrame;
            if (ok != .bool or fields.count() != @as(usize, if (ok.bool) 5 else 4)) return error.InvalidAttachFrame;
            const id = unsigned(u32, fields.get("id")) orelse return error.InvalidAttachFrame;
            if (id == 0) return error.InvalidAttachFrame;
            break :result .{ .attach_result = .{
                .id = id,
                .document = try Document.parse(fields.get("document")),
                .value = if (ok.bool) fields.get("result") orelse return error.InvalidAttachFrame else null,
            } };
        },
    };
}

fn object(value: ?Value) ?Object {
    const v = value orelse return null;
    return if (v == .object) v.object else null;
}

fn text(value: ?Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

fn boundedText(value: ?Value, limit: usize) ?[]const u8 {
    const s = text(value) orelse return null;
    const utf8 = std.unicode.Utf8View.init(s) catch return null;
    var it = utf8.iterator();
    var length: usize = 0;
    while (it.nextCodepoint()) |codepoint| {
        length += if (codepoint > 0xffff) @as(usize, 2) else 1;
        if (length > limit) return null;
    }
    return s;
}

fn nonblank(value: ?Value, limit: usize) ?[]const u8 {
    const s = boundedText(value, limit) orelse return null;
    return if (hasNonblank(s)) s else null;
}

fn selector(value: ?Value) bool {
    const s = text(value) orelse return false;
    const length = std.unicode.utf8CountCodepoints(s) catch return false;
    return length <= 512 and hasNonblank(s);
}

fn hasNonblank(s: []const u8) bool {
    var codepoints = (std.unicode.Utf8View.init(s) catch return false).iterator();
    while (codepoints.nextCodepoint()) |c| switch (c) {
        0x9...0xd, 0x20, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => {},
        else => return true,
    };
    return false;
}

fn identifier(value: ?Value) ?[]const u8 {
    const s = nonblank(value, 1024) orelse return null;
    for (s) |c| if (std.ascii.isControl(c)) return null;
    return s;
}

fn unsigned(comptime T: type, value: ?Value) ?T {
    const v = value orelse return null;
    return switch (v) {
        .integer => std.math.cast(T, v.integer),
        .number_string => blk: {
            for (v.number_string) |c| if (!std.ascii.isDigit(c)) return null;
            break :blk std.fmt.parseInt(T, v.number_string, 10) catch null;
        },
        else => null,
    };
}

fn finite(value: Value) ?f64 {
    const number = switch (value) {
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return null,
        .float => |n| n,
        .integer => |n| @as(f64, @floatFromInt(n)),
        else => return null,
    };
    return if (std.math.isFinite(number)) number else null;
}

fn location(fields: Object) bool {
    if (identifier(fields.get("scriptId")) == null or unsigned(u32, fields.get("lineNumber")) == null) return false;
    if (fields.get("columnNumber")) |column| return fields.count() == 3 and unsigned(u32, column) != null;
    return fields.count() == 2;
}

fn normalizeU32(value: ?*Value) bool {
    const v = value orelse return false;
    const number = finite(v.*) orelse return false;
    if (number < 0 or number > std.math.maxInt(u32) or @trunc(number) != number) return false;
    v.* = .{ .integer = @intFromFloat(number) };
    return true;
}

fn normalizeLocation(fields: Object) bool {
    if (identifier(fields.get("scriptId")) == null) return false;
    if (fields.getPtr("columnNumber")) |column| {
        if (fields.count() != 3 or !normalizeU32(column)) return false;
    } else if (fields.count() != 2) return false;
    return normalizeU32(fields.getPtr("lineNumber"));
}

fn oneOf(value: []const u8, options: []const []const u8) bool {
    for (options) |item| if (std.mem.eql(u8, value, item)) return true;
    return false;
}

fn boolean(value: ?Value) bool {
    return if (value) |v| v == .bool else false;
}

fn safeScriptUrl(value: ?Value) bool {
    const s = boundedText(value, 1024) orelse return false;
    if (s.len == 0) return true;
    for (s) |c| if (std.ascii.isControl(c) or c == '\\') return false;
    const uri = std.Uri.parse(s) catch return false;
    return oneOf(uri.scheme, &.{ "http", "https" }) and uri.host != null and
        uri.user == null and uri.password == null and uri.query == null and uri.fragment == null;
}

fn safeRoute(route: []const u8) bool {
    if (oneOf(route, &.{ "/", "/:segments" })) return true;
    const segment = "/:segment";
    if (route.len == 0 or route.len % segment.len != 0 or route.len / segment.len > 8) return false;
    for (0..route.len / segment.len) |index| {
        if (!std.mem.eql(u8, route[index * segment.len ..][0..segment.len], segment)) return false;
    }
    return true;
}

const Record = enum { script, frame, console, network };

fn record(kind: Record, value: Value) bool {
    const fields = object(value) orelse return false;
    return switch (kind) {
        .script => fields.count() == 2 and identifier(fields.get("scriptId")) != null and safeScriptUrl(fields.get("url")),
        .frame => frame: {
            const name = boundedText(fields.get("functionName"), 256) orelse break :frame false;
            for (name) |c| if (std.ascii.isControl(c)) break :frame false;
            const column = fields.get("columnNumber");
            break :frame fields.count() == @as(usize, if (column == null) 4 else 5) and
                identifier(fields.get("scriptId")) != null and
                safeScriptUrl(fields.get("url")) and unsigned(u32, fields.get("lineNumber")) != null and
                (column == null or unsigned(u32, column) != null);
        },
        .console => console: {
            if (!oneOf(text(fields.get("level")) orelse "", &.{
                "log", "info", "debug", "warning", "warn", "error", "assert", "trace", "exception",
            })) break :console false;
            var count: usize = 1;
            for ([_][]const u8{ "sequence", "lineNumber", "columnNumber" }) |key| {
                if (fields.get(key)) |number| {
                    if (unsigned(u32, number) == null) break :console false;
                    count += 1;
                }
            }
            break :console fields.count() == count;
        },
        .network => network: {
            const method = text(fields.get("method")) orelse break :network false;
            const route = text(fields.get("route")) orelse break :network false;
            const duration = finite(fields.get("durationMs") orelse break :network false) orelse break :network false;
            if (!oneOf(method, &.{ "GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS" }) or
                !safeRoute(route) or duration < 0) break :network false;
            if (fields.get("failed")) |failure| {
                if (fields.contains("status") or !oneOf(text(failure) orelse "", &.{
                    "canceled", "blocked", "dns", "timeout", "connection", "other",
                })) break :network false;
            } else {
                const status = unsigned(u16, fields.get("status")) orelse break :network false;
                if (status < 100 or status > 599) break :network false;
            }
            var count: usize = 4;
            if (fields.get("routeLabel")) |label| {
                if (!std.mem.eql(u8, text(label) orelse "", "save")) break :network false;
                count += 1;
            }
            if (fields.get("requestId")) |value_id| {
                const id = text(value_id) orelse break :network false;
                if (!std.mem.startsWith(u8, id, "p0-") or id.len < 4 or id.len > 12)
                    break :network false;
                for (id[3..]) |c| if (!std.ascii.isDigit(c)) break :network false;
                count += 1;
            }
            break :network fields.count() == count;
        },
    };
}

fn records(value: ?Value, kind: Record) bool {
    const list = value orelse return false;
    if (list != .array) return false;
    for (list.array.items) |entry| if (!record(kind, entry)) return false;
    return true;
}

fn cssLength(s: []const u8) bool {
    if (std.mem.eql(u8, s, "normal")) return true;
    if (!std.mem.endsWith(u8, s, "px")) return false;
    const number = s[@as(usize, if (s[0] == '-') 1 else 0) .. s.len - 2];
    var parts = std.mem.splitScalar(u8, number, '.');
    while (parts.next()) |part| {
        if (part.len == 0 or part.len > 6) return false;
        for (part) |digit| if (!std.ascii.isDigit(digit)) return false;
    }
    return std.mem.count(u8, number, ".") <= 1;
}

fn styles(value: ?Value) bool {
    const fields = object(value) orelse return false;
    var iter = fields.iterator();
    while (iter.next()) |entry| {
        const name = entry.key_ptr.*;
        const style = text(entry.value_ptr.*) orelse return false;
        const valid = if (std.mem.eql(u8, name, "display"))
            oneOf(style, &.{ "none", "block", "inline", "inline-block", "flex", "inline-flex", "grid", "inline-grid", "contents", "table", "table-cell", "list-item" })
        else if (std.mem.eql(u8, name, "visibility"))
            oneOf(style, &.{ "visible", "hidden", "collapse" })
        else if (std.mem.eql(u8, name, "position"))
            oneOf(style, &.{ "static", "relative", "absolute", "fixed", "sticky" })
        else if (oneOf(name, &.{ "overflow-x", "overflow-y" }))
            oneOf(style, &.{ "visible", "hidden", "scroll", "auto", "clip" })
        else
            oneOf(name, &.{ "width", "height", "font-size", "line-height" }) and cssLength(style);
        if (!valid) return false;
    }
    return true;
}

fn metrics(value: ?Value) bool {
    const fields = object(value) orelse return false;
    var iter = fields.iterator();
    while (iter.next()) |entry| {
        if (!oneOf(entry.key_ptr.*, &.{
            "Documents",           "Frames",         "Nodes",        "LayoutCount",    "RecalcStyleCount", "LayoutDuration",
            "RecalcStyleDuration", "ScriptDuration", "TaskDuration", "JSHeapUsedSize", "JSHeapTotalSize",  "DomContentLoaded",
            "NavigationStart",
        }) or finite(entry.value_ptr.*) == null) return false;
    }
    return true;
}

pub fn validResult(request: Request, value: Value) bool {
    const fields = object(value) orelse return false;
    return switch (request.action) {
        .scripts => scripts: {
            const truncated = fields.get("truncated") orelse break :scripts false;
            const scripts = fields.get("scripts");
            if (truncated != .bool or !records(scripts, .script)) break :scripts false;
            const next = fields.get("nextCursor") orelse break :scripts fields.count() == 2;
            const count = std.math.cast(u32, scripts.?.array.items.len) orelse break :scripts false;
            const offset = std.math.add(u32, request.scriptOffset(), count) catch break :scripts false;
            break :scripts fields.count() == 3 and truncated.bool and count > 0 and unsigned(u32, next) == offset;
        },
        .stack => fields.count() == 3 and boolean(fields.get("truncated")) and boolean(fields.get("paused")) and records(fields.get("frames"), .frame),
        .console => fields.count() == 2 and boolean(fields.get("truncated")) and records(fields.get("events"), .console),
        .network => fields.count() == 2 and boolean(fields.get("truncated")) and records(fields.get("events"), .network),
        .setBreakpoint => breakpoint: {
            const actual = object(fields.get("actualLocation")) orelse break :breakpoint false;
            break :breakpoint fields.count() == 2 and identifier(fields.get("breakpointId")) != null and
                location(actual) and std.mem.eql(u8, identifier(actual.get("scriptId")).?, identifier(request.args.get("scriptId")).?);
        },
        .removeBreakpoint, .stepOver, .stepInto, .stepOut, .@"resume", .click, .input => fields.count() == 0,
        .dom => dom: {
            if (fields.get("state")) |state| {
                if (fields.count() != 3 or !oneOf(text(state) orelse "", &.{ "idle", "loading", "success", "error" }))
                    break :dom false;
            } else if (fields.count() != 2) break :dom false;
            break :dom oneOf(text(fields.get("tag")) orelse "", &.{
                "a",        "article", "button", "div",    "form",  "h1",      "h2",     "h3",   "img",   "input",
                "label",    "li",      "main",   "option", "p",     "section", "select", "span", "table", "td",
                "textarea", "th",      "tr",     "ul",     "other",
            }) and unsigned(u53, fields.get("childCount")) != null;
        },
        .css => fields.count() == 1 and styles(fields.get("styles")),
        .performance => fields.count() == 1 and metrics(fields.get("metrics")),
    };
}

pub const Handles = struct {
    const alloc = std.heap.page_allocator;
    scripts: std.StringHashMapUnmanaged(void) = .empty,
    breakpoints: std.StringHashMapUnmanaged(void) = .empty,
    next_script_cursor: ?u32 = null,

    pub fn deinit(self: *Handles) void {
        for ([_]*std.StringHashMapUnmanaged(void){ &self.scripts, &self.breakpoints }) |map| {
            var iter = map.keyIterator();
            while (iter.next()) |key| alloc.free(key.*);
            map.deinit(alloc);
        }
    }

    pub fn allows(self: *const Handles, request: Request) bool {
        return switch (request.action) {
            .scripts => request.scriptOffset() == 0 or self.next_script_cursor == request.scriptOffset(),
            .setBreakpoint => self.scripts.contains(identifier(request.args.get("scriptId")).?),
            .removeBreakpoint => self.breakpoints.contains(identifier(request.args.get("breakpointId")).?),
            else => true,
        };
    }

    fn add(map: *std.StringHashMapUnmanaged(void), id: []const u8) !void {
        if (map.contains(id)) return;
        if (map.count() >= 4096) return error.TooManyAttachHandles;
        const copy = try alloc.dupe(u8, id);
        errdefer alloc.free(copy);
        try map.put(alloc, copy, {});
    }

    /// Called only for a schema-checked result belonging to the current operation.
    pub fn observe(self: *Handles, request: Request, value: Value) !void {
        const fields = value.object;
        switch (request.action) {
            .scripts, .stack => {
                const key = if (request.action == .scripts) "scripts" else "frames";
                for (fields.get(key).?.array.items) |entry|
                    try add(&self.scripts, identifier(entry.object.get("scriptId")).?);
                if (request.action == .scripts)
                    self.next_script_cursor = unsigned(u32, fields.get("nextCursor"));
            },
            .setBreakpoint => try add(&self.breakpoints, identifier(fields.get("breakpointId")).?),
            .removeBreakpoint => {
                if (self.breakpoints.fetchRemove(identifier(request.args.get("breakpointId")).?)) |entry|
                    alloc.free(entry.key);
            },
            else => {},
        }
    }
};

test "attach stack accepts a missing column and selectors count Unicode scalars" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const parsed = try parse(aa,
        \\{"type":"attach_result","id":1,"document":"doc","ok":true,"result":{"paused":true,"truncated":false,"frames":[{"functionName":"f","scriptId":"a","url":"","lineNumber":0}]}}
    );
    try std.testing.expect(validResult(.{ .action = .stack, .args = .empty }, parsed.attach_result.value.?));
    const invalid = try parse(aa,
        \\{"type":"attach_result","id":1,"document":"doc","ok":true,"result":{"paused":true,"truncated":false,"frames":[{"functionName":"f","scriptId":"a","url":"","lineNumber":0,"columnNumber":null}]}}
    );
    try std.testing.expect(!validResult(.{ .action = .stack, .args = .empty }, invalid.attach_result.value.?));

    const scalars = "😀" ** 512;
    try std.testing.expect(selector(.{ .string = scalars }));
    try std.testing.expect(!selector(.{ .string = scalars ++ "a" }));
}

test "attach scripts continues only from the latest returned offset" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var handles: Handles = .{};
    defer handles.deinit();
    const first: Request = .{ .action = .scripts, .args = .empty };
    var args: Object = .empty;
    try args.put(aa, "cursor", .{ .integer = 1 });
    const next: Request = .{ .action = .scripts, .args = args };
    var breakpoint_args: Object = .empty;
    try breakpoint_args.put(aa, "scriptId", .{ .string = "b" });
    const breakpoint: Request = .{ .action = .setBreakpoint, .args = breakpoint_args };

    try std.testing.expect(handles.allows(first));
    try std.testing.expect(!handles.allows(next));
    try std.testing.expect(!handles.allows(breakpoint));
    const page = try std.json.parseFromSliceLeaky(Value, aa,
        \\{"scripts":[{"scriptId":"a","url":""}],"truncated":true,"nextCursor":1}
    , .{});
    try std.testing.expect(validResult(first, page));
    try std.testing.expect(!validResult(next, page));
    try handles.observe(first, page);
    try std.testing.expect(handles.allows(next));
    try std.testing.expect(!handles.allows(breakpoint));
    const last = try std.json.parseFromSliceLeaky(Value, aa,
        \\{"scripts":[{"scriptId":"b","url":""}],"truncated":true}
    , .{});
    try std.testing.expect(validResult(next, last));
    try handles.observe(next, last);
    try std.testing.expect(!handles.allows(next));
    try std.testing.expect(handles.allows(breakpoint));
}

test "attach scope and interaction frames are explicit" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const open = try parse(aa,
        \\{"type":"attach_open","document":"doc","scope":"interact"}
    );
    try std.testing.expectEqual(Scope.interact, open.attach_open.scope);
    try std.testing.expect(!Scope.observe.allows(.input));
    try std.testing.expect(!Scope.control.allows(.click));
    try std.testing.expect(!Scope.interact.allows(.dom));
    try std.testing.expect(Scope.interact.allows(.input));
    try std.testing.expectError(error.InvalidAttachFrame, parse(aa,
        \\{"type":"attach_open","document":"doc"}
    ));
    const approved = try parse(aa,
        \\{"type":"attach_approved","id":1,"document":"doc"}
    );
    try std.testing.expectEqual(@as(u32, 1), approved.attach_approved.id);
    try std.testing.expectError(error.InvalidAttachFrame, parse(aa,
        \\{"type":"attach_approved","id":1,"document":"doc","text":"unexpected"}
    ));

    const echoed = try std.json.parseFromSliceLeaky(Value, aa,
        \\{"text":"unexpected"}
    , .{});
    try std.testing.expect(!validResult(.{ .action = .input, .args = .empty }, echoed));
}
