//! SALC execution for the checked raw i386 guest bridge.
//!
//! SALC is undocumented, but its observed x86 behavior is stable: it copies
//! CF to every bit of AL and leaves the rest of the machine state unchanged.

const reg_map = @import("register_mapping.zig");

pub fn execute(regs: *reg_map.RegisterFile) void {
    regs.setByte(.{ .base = .eax }, if (regs.flags.cf != 0) 0xFF else 0x00);
}

test "SALC maps carry to AL and preserves all other state" {
    const std = @import("std");
    var regs: reg_map.RegisterFile = .{
        .eax = 0xA1B2_C3D4,
        .flags = reg_map.Flags.fromRaw(0x0000_0AD7),
    };

    execute(&regs);

    try std.testing.expectEqual(@as(u32, 0xA1B2_C3FF), regs.eax);
    try std.testing.expectEqual(@as(u32, 0x0000_0AD7), regs.flags.raw());

    regs.flags.cf = 0;
    execute(&regs);
    try std.testing.expectEqual(@as(u32, 0xA1B2_C300), regs.eax);
}
