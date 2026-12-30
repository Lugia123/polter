const std = @import("std");

const Role = enum {
    count,
    debug,
    attach,

    fn source(self: Role) []const u8 {
        return switch (self) {
            .count => "src/main.zig",
            .debug => "src/debug.zig",
            .attach => "src/attach.zig",
        };
    }

    fn binary(self: Role) []const u8 {
        return switch (self) {
            .count => "polter-web-debugger-native-host",
            .debug => "polter-web-debugger-debug-native-host",
            .attach => "polter-web-debugger-attach-native-host",
        };
    }
};

const release_header_name = "polter-web-debugger-release.h";

const ReleaseInputs = struct {
    header: std.Build.LazyPath,
    agents: std.Build.LazyPath,
};

fn addPolicyFlags(
    host: *std.Build.Module,
    flags: *std.ArrayList([]const u8),
    header: ?std.Build.LazyPath,
) void {
    const path = header orelse return;
    host.addIncludePath(path.dirname());
    // A named -include can fail Zig's cache lookup before Clang searches -I.
    flags.append(host.owner.allocator, "-DPOLTER_WEB_DEBUGGER_USE_RELEASE_HEADER") catch @panic("out of memory");
}

fn prepareRelease(b: *std.Build, policy_path: []const u8) ReleaseInputs {
    const generate = b.addSystemCommand(&.{ "python3", "-B" });
    generate.addFileArg(b.path("broker/prepare_release.py"));
    generate.addFileArg(.{ .cwd_relative = policy_path });
    generate.addFileArg(b.path("broker/LaunchAgent.plist.in"));
    const header = generate.addOutputFileArg(release_header_name);
    const agents = generate.addOutputDirectoryArg("LaunchAgents");
    return .{ .header = header, .agents = agents };
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const filters = b.option([][]const u8, "test-filter", "Filter host unit tests by name") orelse &.{};
    const mac = target.result.os.tag == .macos;
    const header_path = b.option([]const u8, "mac-bootstrap-policy", "Approved macOS publisher C header path");
    const release_path = b.option([]const u8, "mac-release-policy", "Approved macOS release JSON policy path");
    if (header_path != null and release_path != null)
        @panic("Supply only one of -Dmac-release-policy and -Dmac-bootstrap-policy");
    if (release_path != null and !mac) @panic("-Dmac-release-policy requires a macOS target");
    const release = if (release_path) |path| prepareRelease(b, path) else null;
    const policy: ?std.Build.LazyPath = if (release) |inputs|
        inputs.header
    else if (header_path) |header|
        b.addWriteFiles().addCopyFile(.{ .cwd_relative = header }, release_header_name)
    else
        null;
    const app_helpers = if (mac) b.step("install-app-helpers", "Stage the native hosts under Contents/Helpers") else null;
    if (app_helpers) |helpers| {
        const broker = addMacBroker(b, target, optimize, policy);
        const prepare = b.step("prepare-mac-release", "Export the App's approved release header");
        const install = b.step("install-mac-release", "Stage the broker, native hosts and bundled LaunchAgent");
        if (release) |inputs| {
            const header_install = b.addInstallHeaderFile(inputs.header, release_header_name);
            prepare.dependOn(&header_install.step);
            const agent_install = b.addInstallDirectory(.{
                .source_dir = inputs.agents,
                .install_dir = .prefix,
                .install_subdir = "Contents/Library/LaunchAgents",
            });
            install.dependOn(&agent_install.step);
            install.dependOn(broker);
            install.dependOn(helpers);
        } else {
            const missing = b.addFail("macOS release packaging requires -Dmac-release-policy");
            prepare.dependOn(&missing.step);
            install.dependOn(&missing.step);
        }
    }

    for ([_]Role{ .count, .debug, .attach }) |role| {
        if (!mac and role != .count) continue;
        const host = b.createModule(.{
            .root_source_file = b.path(role.source()),
            .target = target,
            .optimize = optimize,
        });
        if (mac) addMacBootstrap(b, host, role, policy);

        const binary = b.addExecutable(.{ .name = role.binary(), .root_module = host });
        b.installArtifact(binary);

        if (app_helpers) |step| {
            const stage = b.addInstallArtifact(binary, .{
                .dest_dir = .{ .override = .{ .custom = "Contents/Helpers" } },
            });
            step.dependOn(&stage.step);
        }

        // The debug module also houses attach protocol tests.
        if (role == .attach) continue;
        const tests = b.addTest(.{
            .name = if (role == .count) "web-debugger-host-test" else "web-debugger-debug-host-test",
            .root_module = host,
            .filters = filters,
        });
        const test_step = if (role == .count) "test" else "test-debug";
        b.step(test_step, "Run the host unit tests").dependOn(&b.addRunArtifact(tests).step);
    }
}

fn addMacBootstrap(b: *std.Build, host: *std.Build.Module, role: Role, policy: ?std.Build.LazyPath) void {
    host.link_libc = true;
    var flags: std.ArrayList([]const u8) = .empty;
    flags.append(b.allocator, "-fblocks") catch @panic("out of memory");
    switch (role) {
        .count => {},
        .debug => flags.append(b.allocator, "-DPOLTER_WEB_DEBUGGER_NATIVE_DEBUG=1") catch @panic("out of memory"),
        .attach => flags.append(b.allocator, "-DPOLTER_WEB_DEBUGGER_NATIVE_ATTACH=1") catch @panic("out of memory"),
    }
    addPolicyFlags(host, &flags, policy);
    host.addCSourceFile(.{ .file = b.path("src/mac_bootstrap.c"), .flags = flags.items });
    host.addCSourceFile(.{ .file = b.path("control/mach_control.c"), .flags = flags.items });
    host.linkSystemLibrary("bsm", .{});
    host.linkFramework("Security", .{});
    host.linkFramework("CoreFoundation", .{});
}

fn addMacBroker(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    policy: ?std.Build.LazyPath,
) *std.Build.Step {
    const broker = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    var flags: std.ArrayList([]const u8) = .empty;
    flags.append(b.allocator, "-fblocks") catch @panic("out of memory");
    addPolicyFlags(broker, &flags, policy);
    broker.addCSourceFile(.{ .file = b.path("broker/main.c"), .flags = flags.items });
    broker.addCSourceFile(.{ .file = b.path("control/mach_control.c"), .flags = flags.items });
    broker.linkFramework("CoreFoundation", .{});
    broker.linkFramework("Security", .{});
    broker.linkSystemLibrary("bsm", .{});
    const binary = b.addExecutable(.{ .name = "polter-web-debugger-broker", .root_module = broker });
    const stage = b.addInstallArtifact(binary, .{
        .dest_dir = .{ .override = .{ .custom = "Contents/Helpers" } },
    });
    const install = b.step("install-broker", "Stage the native macOS Mach broker under Contents/Helpers");
    install.dependOn(&stage.step);
    return install;
}
