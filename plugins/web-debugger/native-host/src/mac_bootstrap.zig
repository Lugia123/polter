//! Host-only adapter for the publisher's signed, per-login Mach broker.
const std = @import("std");
const builtin = @import("builtin");

const Handle = opaque {};
extern "c" fn polter_web_debugger_bootstrap_begin(u64) ?*Handle;
extern "c" fn polter_web_debugger_bootstrap_poll(*Handle) c_int;
extern "c" fn polter_web_debugger_bootstrap_finish(*Handle) void;

pub fn connect(io: std.Io, deadline: std.Io.Clock.Timestamp) !?std.Io.net.Stream {
    if (comptime builtin.os.tag != .macos) return null;
    if (deadline.clock != .awake) return null;
    // On Darwin Zig's awake clock uses CLOCK_UPTIME_RAW. The same absolute
    // nanosecond deadline goes to the broker, the data socket and the caller.
    const ns = std.math.cast(u64, deadline.raw.nanoseconds) orelse return null;
    const handle = polter_web_debugger_bootstrap_begin(ns) orelse return null;
    defer polter_web_debugger_bootstrap_finish(handle);
    while (std.Io.Clock.Timestamp.now(io, .awake).compare(.lt, deadline)) {
        const result = polter_web_debugger_bootstrap_poll(handle);
        if (result == -1) return null;
        if (result >= 0) {
            const stream: std.Io.net.Stream = .{
                .socket = .{
                    .handle = result,
                    // The transport is AF_UNIX. Zig's Stream API only needs the FD.
                    .address = .{ .ip4 = .loopback(0) },
                },
            };
            if (std.Io.Clock.Timestamp.now(io, .awake).compare(.lt, deadline)) return stream;
            stream.close(io);
            return null;
        }
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    return null;
}
