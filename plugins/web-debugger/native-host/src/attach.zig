const transport = @import("debug.zig");

pub fn main() u8 {
    return transport.mainFor(.attach);
}
