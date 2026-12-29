const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const host = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    if (target.result.os.tag == .macos) {
        host.link_libc = true;
        host.addCSourceFile(.{ .file = b.path("../platform/macos/peer_signature.c") });
        host.linkFramework("Security", .{});
        host.linkFramework("CoreFoundation", .{});
    }
    b.installArtifact(b.addExecutable(.{
        .name = "polter-web-debugger-native-host",
        .root_module = host,
    }));

    const filters = b.option([][]const u8, "test-filter", "Filter host unit tests by name") orelse &.{};
    const tests = b.addTest(.{
        .name = "web-debugger-host-test",
        .root_module = host,
        .filters = filters,
    });
    b.step("test", "Run the host unit tests").dependOn(&b.addRunArtifact(tests).step);
}
