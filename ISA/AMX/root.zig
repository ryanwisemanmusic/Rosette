//! Root for the opt-in, reverse-engineered AMX encoding research area.

pub const schema = @embedFile("AMX.inc");
pub const Zig = @import("Zig/root.zig");

test {
    _ = schema;
    _ = Zig;
}
