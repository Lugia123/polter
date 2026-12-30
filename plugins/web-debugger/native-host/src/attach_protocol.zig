//! Closed action and response schema for the independently approved attach port.
const std = @import("std");
const Value = std.json.Value;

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
};

pub const Scope = enum {
    observe,
    control,
    interact,

    pub fn allows(self: Scope, action: Action) bool {
        return switch (self) {
            .observe => switch (action) {
                .scripts, .stack, .console, .network, .dom, .css, .performance => true,
                else => false,
            },
            .control => action != .click and action != .input,
            .interact => action == .click or action == .input,
        };
    }
};

const Record = enum { script, frame, console, network };

fn object(value: Value) ?std.json.ObjectMap {
    return if (value == .object) value.object else null;
}

fn text(value: ?Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

fn identifier(value: ?Value) bool {
    const id = text(value) orelse return false;
    return std.mem.trim(u8, id, " \t\r\n").len > 0;
}

fn boolean(value: ?Value) bool {
    return if (value) |v| v == .bool else false;
}

fn unsigned(value: ?Value) ?u32 {
    const v = value orelse return null;
    if (v != .number_string) return null;
    for (v.number_string) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u32, v.number_string, 10) catch null;
}

fn u32Value(value: ?Value) bool {
    return unsigned(value) != null;
}

fn selector(value: ?Value) bool {
    const s = text(value) orelse return false;
    const utf8 = std.unicode.Utf8View.init(s) catch return false;
    var it = utf8.iterator();
    var count: usize = 0;
    while (it.nextCodepoint()) |_| {
        count += 1;
        if (count > 512) return false;
    }
    return identifier(value);
}

fn functionName(value: ?Value) bool {
    const s = text(value) orelse return false;
    const utf8 = std.unicode.Utf8View.init(s) catch return false;
    var it = utf8.iterator();
    var units: usize = 0;
    while (it.nextCodepoint()) |cp| {
        if (cp <= 0x1f or (cp >= 0x7f and cp <= 0x9f)) return false;
        units += if (cp > 0xffff) @as(usize, 2) else 1;
        if (units > 256) return false;
    }
    return true;
}

fn finiteNumber(value: ?Value) ?f64 {
    const v = value orelse return null;
    if (v != .number_string) return null;
    const n = std.fmt.parseFloat(f64, v.number_string) catch return null;
    return if (std.math.isFinite(n)) n else null;
}

fn validLocation(fields: std.json.ObjectMap) bool {
    if (!identifier(fields.get("scriptId")) or !u32Value(fields.get("lineNumber"))) return false;
    if (fields.get("columnNumber")) |column| return fields.count() == 3 and u32Value(column);
    return fields.count() == 2;
}

pub fn request(action_value: ?Value, args_value: ?Value) ?Action {
    const name = text(action_value) orelse return null;
    const args = object(args_value orelse return null) orelse return null;
    const action = std.meta.stringToEnum(Action, name) orelse return null;
    const good = switch (action) {
        .setBreakpoint => validLocation(args),
        .removeBreakpoint => args.count() == 1 and identifier(args.get("breakpointId")),
        .scripts => args.count() == 0 or (args.count() == 1 and u32Value(args.get("cursor"))),
        .dom, .css, .click => args.count() == 1 and selector(args.get("selector")),
        .input => args.count() == 2 and selector(args.get("selector")) and text(args.get("text")) != null,
        else => args.count() == 0,
    };
    return if (good) action else null;
}

fn validRecord(kind: Record, entry: Value) bool {
    const fields = object(entry) orelse return false;
    return switch (kind) {
        .script => fields.count() == 2 and identifier(fields.get("scriptId")) and text(fields.get("url")) != null,
        .frame => fields.count() == @as(usize, if (fields.contains("columnNumber")) 5 else 4) and
            identifier(fields.get("scriptId")) and functionName(fields.get("functionName")) and
            text(fields.get("url")) != null and u32Value(fields.get("lineNumber")) and
            (!fields.contains("columnNumber") or u32Value(fields.get("columnNumber"))),
        .console => validConsoleSummary(fields),
        .network => validNetworkSummary(fields),
    };
}

fn validConsoleSummary(fields: std.json.ObjectMap) bool {
    if (!consoleLevel(fields.get("level"))) return false;
    var count: usize = 1;
    for ([_][]const u8{ "sequence", "lineNumber", "columnNumber" }) |key| {
        if (fields.get(key)) |value| {
            if (!u32Value(value)) return false;
            count += 1;
        }
    }
    return fields.count() == count;
}

fn validNetworkSummary(fields: std.json.ObjectMap) bool {
    const method = text(fields.get("method")) orelse return false;
    const methods = enum { GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS };
    if (std.meta.stringToEnum(methods, method) == null) return false;
    var route = text(fields.get("route")) orelse return false;
    if (!std.mem.eql(u8, route, "/") and !std.mem.eql(u8, route, "/:segments")) {
        var segments: usize = 0;
        while (std.mem.startsWith(u8, route, "/:segment")) {
            route = route["/:segment".len..];
            segments += 1;
        }
        if (route.len != 0 or segments == 0 or segments > 8) return false;
    }
    if ((finiteNumber(fields.get("durationMs")) orelse -1) < 0) return false;
    if (fields.contains("status") == fields.contains("failed")) return false;
    if (fields.contains("status")) {
        const status = unsigned(fields.get("status")) orelse return false;
        if (status < 100 or status > 599) return false;
    } else {
        const failure = text(fields.get("failed")) orelse return false;
        const Failure = enum { canceled, blocked, dns, timeout, connection, other };
        if (std.meta.stringToEnum(Failure, failure) == null) return false;
    }
    var count: usize = 4;
    if (fields.get("routeLabel")) |value| {
        const label = text(value) orelse return false;
        if (!std.mem.eql(u8, label, "save")) return false;
        count += 1;
    }
    if (fields.get("requestId")) |value| {
        const id = text(value) orelse return false;
        if (!std.mem.startsWith(u8, id, "p0-") or id.len < 4 or id.len > 12) return false;
        for (id[3..]) |digit| if (!std.ascii.isDigit(digit)) return false;
        count += 1;
    }
    return fields.count() == count;
}

fn consoleLevel(value: ?Value) bool {
    const level = text(value) orelse return false;
    const Level = enum { log, info, debug, warning, warn, @"error", assert, trace, exception };
    return std.meta.stringToEnum(Level, level) != null;
}

fn records(value: ?Value, kind: Record) bool {
    const list = value orelse return false;
    if (list != .array) return false;
    for (list.array.items) |entry| if (!validRecord(kind, entry)) return false;
    return true;
}

pub fn response(action: Action, value: ?Value) bool {
    const fields = object(value orelse return false) orelse return false;
    return switch (action) {
        .scripts => scriptPage(fields),
        .stack => fields.count() == 3 and boolean(fields.get("truncated")) and boolean(fields.get("paused")) and
            records(fields.get("frames"), .frame),
        .console => fields.count() == 2 and boolean(fields.get("truncated")) and records(fields.get("events"), .console),
        .network => fields.count() == 2 and boolean(fields.get("truncated")) and records(fields.get("events"), .network),
        .setBreakpoint => resultBreakpoint(fields),
        .removeBreakpoint, .stepOver, .stepInto, .stepOut, .@"resume", .click, .input => fields.count() == 0,
        .dom => validDomSummary(fields),
        .css => validStyles(fields),
        .performance => validMetrics(fields),
    };
}

fn validDomSummary(fields: std.json.ObjectMap) bool {
    if (!identifier(fields.get("tag")) or !u32Value(fields.get("childCount"))) return false;
    const state = fields.get("state") orelse return fields.count() == 2;
    const State = enum { idle, loading, success, @"error" };
    return fields.count() == 3 and std.meta.stringToEnum(State, text(state) orelse return false) != null;
}

fn scriptPage(fields: std.json.ObjectMap) bool {
    const list = fields.get("scripts") orelse return false;
    const truncated = fields.get("truncated") orelse return false;
    if (truncated != .bool or !records(list, .script)) return false;
    if (fields.get("nextCursor")) |value| {
        const next = unsigned(value) orelse return false;
        // The core knows the requested offset and validates exact progress.
        // A page alone still proves progress is impossible on an empty list.
        return fields.count() == 3 and truncated.bool and list.array.items.len != 0 and
            next >= list.array.items.len;
    }
    return fields.count() == 2;
}

fn resultBreakpoint(fields: std.json.ObjectMap) bool {
    if (fields.count() != 2 or !identifier(fields.get("breakpointId"))) return false;
    const location = object(fields.get("actualLocation") orelse return false) orelse return false;
    return validLocation(location);
}

const Style = enum { display, visibility, position, @"overflow-x", @"overflow-y", width, height, @"font-size", @"line-height" };
const Metric = enum {
    Documents,
    Frames,
    Nodes,
    LayoutCount,
    RecalcStyleCount,
    LayoutDuration,
    RecalcStyleDuration,
    ScriptDuration,
    TaskDuration,
    JSHeapUsedSize,
    JSHeapTotalSize,
    DomContentLoaded,
    NavigationStart,
};

fn validStyles(fields: std.json.ObjectMap) bool {
    if (fields.count() != 1) return false;
    const styles = object(fields.get("styles") orelse return false) orelse return false;
    var iterator = styles.iterator();
    while (iterator.next()) |entry| {
        if (std.meta.stringToEnum(Style, entry.key_ptr.*) == null or text(entry.value_ptr.*) == null) return false;
    }
    return true;
}

fn validMetrics(fields: std.json.ObjectMap) bool {
    if (fields.count() != 1) return false;
    const metrics = object(fields.get("metrics") orelse return false) orelse return false;
    var iterator = metrics.iterator();
    while (iterator.next()) |entry| {
        if (std.meta.stringToEnum(Metric, entry.key_ptr.*) == null or finiteNumber(entry.value_ptr.*) == null) return false;
    }
    return true;
}

test "Attach pagination and optional stack fields reject inconsistent wire shapes" {
    const t = std.testing;
    for ([_]struct { action: Action, body: []const u8, ok: bool }{
        .{ .action = .scripts, .body = "{\"scripts\":[{\"scriptId\":\"s\",\"url\":\"\"}],\"truncated\":true,\"nextCursor\":5}", .ok = true },
        .{ .action = .scripts, .body = "{\"scripts\":[],\"truncated\":true}", .ok = true },
        .{ .action = .scripts, .body = "{\"scripts\":[],\"truncated\":true,\"nextCursor\":5}", .ok = false },
        .{ .action = .scripts, .body = "{\"scripts\":[{\"scriptId\":\"s\",\"url\":\"\"}],\"truncated\":false,\"nextCursor\":5}", .ok = false },
        .{ .action = .stack, .body = "{\"paused\":true,\"frames\":[{\"scriptId\":\"s\",\"url\":\"\",\"lineNumber\":0,\"functionName\":\"😀\"}],\"truncated\":false}", .ok = true },
        .{ .action = .stack, .body = "{\"paused\":true,\"frames\":[{\"scriptId\":\"s\",\"url\":\"\",\"lineNumber\":0,\"columnNumber\":null,\"functionName\":\"😀\"}],\"truncated\":false}", .ok = false },
        .{ .action = .stack, .body = "{\"paused\":true,\"frames\":[{\"scriptId\":\"s\",\"url\":\"\",\"lineNumber\":0,\"functionName\":\"a\\u000ab\"}],\"truncated\":false}", .ok = false },
    }) |fixture| {
        const parsed = try std.json.parseFromSlice(Value, t.allocator, fixture.body, .{ .parse_numbers = false });
        defer parsed.deinit();
        try t.expectEqual(fixture.ok, response(fixture.action, parsed.value));
    }
}

test "Attach selectors count Unicode scalars and cursor must be u32" {
    const t = std.testing;
    const scalar = "😀";
    const max = scalar.* ** 512;
    const too_long = scalar.* ** 513;
    try t.expect(selector(.{ .string = &max }));
    try t.expect(!selector(.{ .string = &too_long }));
    const good = try std.json.parseFromSlice(Value, t.allocator, "{\"cursor\":4294967295}", .{ .parse_numbers = false });
    defer good.deinit();
    const bad = try std.json.parseFromSlice(Value, t.allocator, "{\"cursor\":4294967296}", .{ .parse_numbers = false });
    defer bad.deinit();
    try t.expectEqual(Action.scripts, request(.{ .string = "scripts" }, good.value).?);
    try t.expect(request(.{ .string = "scripts" }, bad.value) == null);
}
