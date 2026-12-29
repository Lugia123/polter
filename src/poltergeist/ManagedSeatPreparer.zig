//! Strict boundary for managed Codex preparation. This module does not
//! discover or execute programs. Keep the worker's Request reference and
//! result arena alive through the main-thread finish call.
//!
//! The trusted launcher must verify the exact adapter, native executable,
//! effective configuration, and capabilities before calling this module.
//! Its expected hook bytes come from the reviewed hook producer for this
//! request's Polter executable, never from an adapter reply. The launcher
//! must bind the verified executable to the eventual exec and recheck the
//! request deadline. No production evidence provider is supplied here.
const std = @import("std");
const seat = @import("ManagedSeatLaunch.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Object = std.json.ObjectMap;

const max_json_bytes = 64 * 1024;

pub const VerifiedInput = struct {
    request: *const seat.Request,
    adapter: []const u8,
    native_executable: []const u8,
    polter_executable: []const u8,
    hook_argv: []const []const u8,
    native_identity_verified: bool = false,
    adapter_verified: bool = false,
    configuration_verified: bool = false,
    no_daemon_verified: bool = false,
    first_turn_hooks_verified: bool = false,
};

pub const Error = Allocator.Error || error{
    MissingTrustedEvidence,
    ManagedPreparationCancelled,
    InvalidRequest,
    InvalidReply,
    UnsupportedConfiguration,
    UnexpectedArguments,
};

/// Validates the frozen request before an adapter may run. The returned
/// assignment contains the complete task instructions, encoded independently
/// of the response using the reviewed adapter's TOML-basic-string format.
pub fn validateRequest(arena: Allocator, request: *const seat.Request, verified: ?VerifiedInput) Error![]const u8 {
    const trust = verified orelse return error.MissingTrustedEvidence;
    if (request.cancelled.load(.acquire)) return error.ManagedPreparationCancelled;
    if (trust.request != request or !trust.native_identity_verified or !trust.adapter_verified or
        !trust.configuration_verified or !trust.no_daemon_verified or !trust.first_turn_hooks_verified or
        !fixedPath(trust.adapter) or !fixedPath(trust.native_executable) or
        !fixedPath(trust.polter_executable) or std.mem.indexOfScalar(u8, trust.polter_executable, 0x7f) != null or
        !equal(trust.adapter, request.scope.adapter) or
        !validHookShape(trust.hook_argv))
        return error.MissingTrustedEvidence;

    const root = try parseObject(arena, request.scope.adapter_request, error.InvalidRequest);
    if (root.count() != 8 or !versionOne(root) or
        !matchesText(field(root, "cwd"), request.scope.cwd) or
        !matchesText(field(root, "home"), request.scope.home) or
        !matchesText(field(root, "polter"), trust.polter_executable) or
        field(root, "session") != .null or !emptyObject(field(root, "params")))
        return error.UnsupportedConfiguration;
    const role = field(root, "role");
    const cli = field(root, "cli");
    if (role != .object or role.object.count() != 3 or cli != .object or cli.object.count() != 5)
        return error.UnsupportedConfiguration;
    const name = field(role.object, "name");
    const instructions = field(role.object, "instructions");
    if (!matchesText(field(role.object, "key"), request.scope.role) or
        name != .string or !plainText(name.string) or
        instructions != .string or instructions.string.len == 0 or !plainText(instructions.string) or
        !unrestrictedSelection(field(cli.object, "skills")) or
        !unrestrictedSelection(field(cli.object, "mcp")) or
        field(cli.object, "model") != .null or !emptyArray(field(cli.object, "args")) or
        !emptyObject(field(cli.object, "options")))
        return error.UnsupportedConfiguration;

    const assignment = seat.developerInstructionsArg(arena, instructions.string) catch |err| switch (err) {
        error.ManagedInvalidInstructions => return error.UnsupportedConfiguration,
        else => return error.OutOfMemory,
    };
    if (!equal(assignment, request.scope.developer_instructions_arg)) return error.UnsupportedConfiguration;
    return assignment;
}

/// Parses raw adapter output, without falling back to parseLaunch's tolerant
/// types or defaults. On failure the caller cancels that exact Request on App's
/// thread. On success App still consumes, revalidates and commits the request.
pub fn prepare(
    arena: Allocator,
    request: *seat.Request,
    verified: ?VerifiedInput,
    reply: []const u8,
) Error!seat.Result {
    const instructions_arg = try validateRequest(arena, request, verified);
    const trust = verified.?;
    const root = try parseObject(arena, reply, error.InvalidReply);
    if (!versionOne(root) or !emptyObject(field(root, "env")) or
        !boolIs(field(root, "hooks"), true) or !matchesText(field(root, "hooks_heard"), "first_turn"))
        return error.InvalidReply;

    var fields = root.iterator();
    while (fields.next()) |entry| {
        const key = entry.key_ptr.*;
        if (equal(key, "version") or equal(key, "argv") or equal(key, "env") or
            equal(key, "hooks") or equal(key, "hooks_heard") or equal(key, "summary") or equal(key, "notes"))
            continue;
        if (!equal(key, "auto_approve") or !boolIs(entry.value_ptr.*, false)) return error.InvalidReply;
    }

    const summary = field(root, "summary");
    if (summary != .null and (summary != .string or !plainText(summary.string))) return error.InvalidReply;
    const notes = if (root.get("notes")) |value| try stringArray(arena, value) else &.{};

    const argv = try stringArray(arena, field(root, "argv"));
    if (argv.len != 4 + trust.hook_argv.len or !equal(argv[0], seat.cli) or
        !equal(argv[1], "--no-daemon") or !equal(argv[2], "-c") or !equal(argv[3], instructions_arg))
        return error.UnexpectedArguments;
    for (argv[4..], trust.hook_argv) |actual, expected| {
        if (!equal(actual, expected)) return error.UnexpectedArguments;
    }
    // Copy the expectation independently of argv. It must survive the
    // caller's verifier scratch storage and App revalidates this sequence.
    const hook_argv = try arena.alloc([]const u8, trust.hook_argv.len);
    for (hook_argv, trust.hook_argv) |*dest, expected| dest.* = try arena.dupe(u8, expected);
    if (request.cancelled.load(.acquire)) return error.ManagedPreparationCancelled;

    return .{
        .request = request,
        .adapter = try arena.dupe(u8, trust.adapter),
        .native_executable = try arena.dupe(u8, trust.native_executable),
        .launch = .{
            .argv = argv,
            .env = &.{},
            .summary = if (summary == .string) summary.string else null,
            .notes = notes,
            .hooks = true,
            .hooks_heard = .first_turn,
        },
        .verification = .{
            .hook_argv = hook_argv,
            .developer_instructions_arg = instructions_arg,
        },
    };
}

fn parseObject(arena: Allocator, input: []const u8, invalid: Error) Error!Object {
    if (input.len > max_json_bytes or !std.unicode.utf8ValidateSlice(input)) return invalid;
    const value = std.json.parseFromSliceLeaky(Value, arena, input, .{
        .allocate = .alloc_always,
        .parse_numbers = false,
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else invalid;
    return if (value == .object) value.object else invalid;
}

// An absent field must not be accepted as an explicit JSON null.
fn field(object: Object, key: []const u8) Value {
    return object.get(key) orelse .{ .bool = false };
}

fn versionOne(object: Object) bool {
    const value = field(object, "version");
    return value == .number_string and equal(value.number_string, "1");
}

fn equal(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn plainText(value: []const u8) bool {
    return std.mem.indexOfScalar(u8, value, 0) == null and std.unicode.utf8ValidateSlice(value);
}

fn matchesText(value: Value, expected: []const u8) bool {
    return value == .string and equal(value.string, expected);
}

fn boolIs(value: Value, expected: bool) bool {
    return value == .bool and value.bool == expected;
}

fn emptyObject(value: Value) bool {
    return value == .object and value.object.count() == 0;
}

fn emptyArray(value: Value) bool {
    return value == .array and value.array.items.len == 0;
}

fn unrestrictedSelection(value: Value) bool {
    return value == .object and value.object.count() == 2 and
        boolIs(field(value.object, "default"), true) and emptyArray(field(value.object, "except"));
}

fn fixedPath(path: []const u8) bool {
    if (!std.fs.path.isAbsolutePosix(path) or !plainText(path)) return false;
    var components = std.mem.splitScalar(u8, path[1..], '/');
    while (components.next()) |part| {
        if (part.len == 0 or equal(part, ".") or equal(part, "..")) return false;
    }
    return true;
}

const hook_keys = [_][]const u8{
    "hooks.SessionStart=",      "hooks.UserPromptSubmit=", "hooks.Stop=",        "hooks.Interrupt=",
    "hooks.PermissionRequest=", "hooks.PreToolUse=",       "hooks.PostToolUse=", "hooks.state=",
};

fn validHookShape(args: []const []const u8) bool {
    if (args.len != hook_keys.len * 2) return false;
    for (hook_keys, 0..) |key, i| {
        const arg = args[2 * i + 1];
        if (!equal(args[2 * i], "-c") or !std.mem.startsWith(u8, arg, key) or
            arg.len == key.len or !plainText(arg)) return false;
    }
    return true;
}

fn stringArray(arena: Allocator, value: Value) Error![]const []const u8 {
    if (value != .array) return error.InvalidReply;
    const list = try arena.alloc([]const u8, value.array.items.len);
    for (list, value.array.items) |*dest, item| {
        if (item != .string or !plainText(item.string)) return error.InvalidReply;
        dest.* = item.string;
    }
    return list;
}

const fixture_instructions = "developer_instructions=\"任务 😀\\n\\\"seat\\\"\\u007f\"";
const fixture_request =
    \\{"version":1,"cwd":"/work","home":"/home","polter":"/bundle/polter","params":{},"session":null,
    \\"role":{"key":"worker","name":"Worker","instructions":"任务 😀\n\"seat\"\u007f"},
    \\"cli":{"skills":{"default":true,"except":[]},"mcp":{"default":true,"except":[]},"model":null,"args":[],"options":{}}}
;
const fixture_hooks = [_][]const u8{
    "-c", "hooks.SessionStart=[{hooks=[{type=\"command\",command=\"'/bundle/polter' +hook --cli codex SessionStart\",timeout=3}]}]",
    "-c", "hooks.UserPromptSubmit=[{hooks=[{type=\"command\",command=\"'/bundle/polter' +hook --cli codex UserPromptSubmit\",timeout=3}]}]",
    "-c", "hooks.Stop=[{hooks=[{type=\"command\",command=\"'/bundle/polter' +hook --cli codex Stop\",timeout=3}]}]",
    "-c", "hooks.Interrupt=[{hooks=[{type=\"command\",command=\"'/bundle/polter' +hook --cli codex Interrupt\",timeout=3}]}]",
    "-c", "hooks.PermissionRequest=[{hooks=[{type=\"command\",command=\"'/bundle/polter' +hook --cli codex PermissionRequest\",timeout=3}]}]",
    "-c", "hooks.PreToolUse=[{hooks=[{type=\"command\",command=\"'/bundle/polter' +hook --cli codex PreToolUse\",timeout=3}]}]",
    "-c", "hooks.PostToolUse=[{hooks=[{type=\"command\",command=\"'/bundle/polter' +hook --cli codex PostToolUse\",timeout=3}]}]",
    "-c", "hooks.state={\"/<session-flags>/config.toml:session_start:0:0\"={trusted_hash=\"sha256:94add01e12b72737d1c0bb40787febfa6211b44beedd332e1df2467bd934e6f8\"},\"/<session-flags>/config.toml:user_prompt_submit:0:0\"={trusted_hash=\"sha256:8af3f5c34396a46ddccee57180e62c3299432f8d2c03721e35db2ee960d0242e\"},\"/<session-flags>/config.toml:stop:0:0\"={trusted_hash=\"sha256:15029a4b31f3082bcf531e6135fe5387ed54b362609ca5d7da117badfe629c93\"},\"/<session-flags>/config.toml:interrupt:0:0\"={trusted_hash=\"sha256:a2757e54634091d0a6d32bbabe54b3826fdd1c2f989bb7b7aca72838a787f3e2\"},\"/<session-flags>/config.toml:permission_request:0:0\"={trusted_hash=\"sha256:5be9abfd2a2ec92c381d1c1f89eeccee9bd9c0fd7bae5e253e0cfe02328b8a42\"},\"/<session-flags>/config.toml:pre_tool_use:0:0\"={trusted_hash=\"sha256:3f4608b33c1b4008bd567b1b2cb2562aa5ff7c7a02bbe5e0261db600c40e303d\"},\"/<session-flags>/config.toml:post_tool_use:0:0\"={trusted_hash=\"sha256:655f943109449fd4ea64362e90c8871a5895d84175e06ced23a0134535994e00\"}}",
};

fn fixtureRequest(raw: []const u8) !*seat.Request {
    return seat.Request.create(.{
        .source = 7,
        .task = 9,
        .member = "developer",
        .group = "group",
        .role = "worker",
        .cwd = "/work",
        .home = "/home",
        .search_path = "/bin",
        .adapter = "/bundle/adapter.py",
        .adapter_request = raw,
        .listener = @enumFromInt(1),
        .deadline_ms = 100,
        .developer_instructions_arg = fixture_instructions,
    });
}

fn fixtureTrust(request: *const seat.Request) VerifiedInput {
    return .{
        .request = request,
        .adapter = "/bundle/adapter.py",
        .native_executable = "/approved/codex",
        .polter_executable = "/bundle/polter",
        .hook_argv = &fixture_hooks,
        .native_identity_verified = true,
        .adapter_verified = true,
        .configuration_verified = true,
        .no_daemon_verified = true,
        .first_turn_hooks_verified = true,
    };
}

fn fixtureReply(arena: Allocator, args: []const []const u8) ![]const u8 {
    return std.json.Stringify.valueAlloc(arena, .{
        .version = 1,
        .argv = args,
        .env = struct {}{},
        .summary = "0 skill(s) and 0 MCP server(s) switched off",
        .notes = &[_][]const u8{},
        .hooks = true,
        .hooks_heard = "first_turn",
    }, .{});
}

test "3928: strict managed Codex preserves frozen task text and matches the reviewed hooks" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const arena = pool.allocator();
    const request = try fixtureRequest(fixture_request);
    defer request.release();
    const trusted = fixtureTrust(request);
    const args = [_][]const u8{ "codex", "--no-daemon", "-c", fixture_instructions } ++ fixture_hooks;
    const reply = try fixtureReply(arena, &args);

    const result = try prepare(arena, request, trusted, reply);
    try std.testing.expectEqual(request, result.request);
    try std.testing.expectEqualStrings(fixture_instructions, result.verification.?.developer_instructions_arg);
    try std.testing.expectEqualStrings("/approved/codex", (try result.argv(arena))[0]);
    try std.testing.expectError(error.MissingTrustedEvidence, prepare(arena, request, null, reply));
}

test "3928: strict managed Codex refuses tampering, overrides and mis-typed fields" {
    const testing = std.testing;
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const arena = pool.allocator();
    const request = try fixtureRequest(fixture_request);
    defer request.release();
    const trusted = fixtureTrust(request);
    const expected = [_][]const u8{ "codex", "--no-daemon", "-c", fixture_instructions } ++ fixture_hooks;

    var args = expected;
    args[3] = "developer_instructions=\"changed\"";
    try testing.expectError(error.UnexpectedArguments, prepare(arena, request, trusted, try fixtureReply(arena, &args)));
    args = expected;
    args[5] = "hooks.SessionStart=[]";
    try testing.expectError(error.UnexpectedArguments, prepare(arena, request, trusted, try fixtureReply(arena, &args)));

    const added = expected ++ [_][]const u8{"--approve-for-me"};
    try testing.expectError(error.UnexpectedArguments, prepare(arena, request, trusted, try fixtureReply(arena, &added)));

    const valid = try fixtureReply(arena, &expected);
    const bad_env = try std.mem.replaceOwned(u8, arena, valid, "\"env\":{}", "\"env\":{\"bad\":1}");
    try testing.expectError(error.InvalidReply, prepare(arena, request, trusted, bad_env));
    const quoted_version = try std.mem.replaceOwned(u8, arena, valid, "\"version\":1", "\"version\":\"1\"");
    try testing.expectError(error.InvalidReply, prepare(arena, request, trusted, quoted_version));
    const duplicated_version = try std.mem.replaceOwned(u8, arena, valid, "\"version\":1", "\"version\":1,\"version\":1");
    try testing.expectError(error.InvalidReply, prepare(arena, request, trusted, duplicated_version));

    const del_request = try std.mem.replaceOwned(u8, arena, fixture_request, "/bundle/polter", "/bundle/polter\\u007f");
    const del_hook = try fixtureRequest(del_request);
    defer del_hook.release();
    var del_trust = fixtureTrust(del_hook);
    del_trust.polter_executable = "/bundle/polter\x7f";
    try testing.expectError(error.MissingTrustedEvidence, validateRequest(arena, del_hook, del_trust));

    const overridden_request = try std.mem.replaceOwned(u8, arena, fixture_request, "\"options\":{}", "\"options\":{\"approval\":\"bypass\"}");
    const overridden = try fixtureRequest(overridden_request);
    defer overridden.release();
    try testing.expectError(error.UnsupportedConfiguration, validateRequest(arena, overridden, fixtureTrust(overridden)));
}
