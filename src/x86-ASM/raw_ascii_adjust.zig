//! AAM/AAD execution for the raw i386 guest bridge.
//!
//! The base is an encoded immediate, not an implicit decimal constant. AAM
//! with base zero is rejected by decode because x86 raises #DE and this bridge
//! does not yet deliver guest divide exceptions. Undefined AF/CF/OF bits are
//! preserved so this helper does not invent an architectural result for them.

const std = @import("std");
const reg_map = @import("register_mapping.zig");

pub const ExecuteError = error{ InvalidOpcode, DivideError };

fn setSzp(regs: *reg_map.RegisterFile, value: u8) void {
    regs.flags.sf = @truncate(value >> 7);
    regs.flags.zf = @intFromBool(value == 0);
    regs.flags.pf = @intFromBool((@popCount(value) & 1) == 0);
}

pub fn execute(regs: *reg_map.RegisterFile, opcode: u8, base: u8) ExecuteError!void {
    const al = regs.getByte(.{ .base = .eax });
    const ah = regs.getByte(.{ .base = .eax, .high = true });
    switch (opcode) {
        0xD4 => {
            if (base == 0) return error.DivideError;
            regs.setByte(.{ .base = .eax, .high = true }, al / base);
            const adjusted_al = al % base;
            regs.setByte(.{ .base = .eax }, adjusted_al);
            setSzp(regs, adjusted_al);
        },
        0xD5 => {
            const adjusted_al: u8 = @truncate(@as(u16, al) + @as(u16, ah) * base);
            regs.setByte(.{ .base = .eax, .high = true }, 0);
            regs.setByte(.{ .base = .eax }, adjusted_al);
            setSzp(regs, adjusted_al);
        },
        else => return error.InvalidOpcode,
    }
}

test "AAM uses its immediate base, updates AX and defined flags" {
    var regs: reg_map.RegisterFile = .{};
    regs.eax = 0xCAFE_007B;
    regs.flags = reg_map.Flags.fromRaw(0x0000_08D5);

    try execute(&regs, 0xD4, 10);

    try std.testing.expectEqual(@as(u32, 0xCAFE_0309), regs.eax);
    try std.testing.expectEqual(@as(u1, 0), regs.flags.sf);
    try std.testing.expectEqual(@as(u1, 0), regs.flags.zf);
    try std.testing.expectEqual(@as(u1, 1), regs.flags.pf);
    try std.testing.expectEqual(@as(u1, 1), regs.flags.cf); // Undefined; preserved.
    try std.testing.expectEqual(@as(u1, 1), regs.flags.af); // Undefined; preserved.
    try std.testing.expectEqual(@as(u1, 1), regs.flags.of); // Undefined; preserved.
}

test "AAD uses its immediate base, clears AH and sets SF/ZF/PF" {
    var regs: reg_map.RegisterFile = .{};
    regs.eax = 0xBEEF_0309;
    regs.flags = reg_map.Flags.fromRaw(0x0000_0810);

    try execute(&regs, 0xD5, 10);

    try std.testing.expectEqual(@as(u32, 0xBEEF_0027), regs.eax);
    try std.testing.expectEqual(@as(u1, 0), regs.flags.sf);
    try std.testing.expectEqual(@as(u1, 0), regs.flags.zf);
    try std.testing.expectEqual(@as(u1, 1), regs.flags.pf);
    try std.testing.expectEqual(@as(u1, 1), regs.flags.af); // Undefined; preserved.
    try std.testing.expectEqual(@as(u1, 1), regs.flags.of); // Undefined; preserved.
}

test "AAM base zero remains an explicit divide exception" {
    var regs: reg_map.RegisterFile = .{};
    try std.testing.expectError(error.DivideError, execute(&regs, 0xD4, 0));
}
