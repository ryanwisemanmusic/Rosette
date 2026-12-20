//! Legacy BCD and ASCII adjust instructions for the raw i386 guest bridge.
//!
//! Intel defines the AL/AX transformations and AF/CF results; OF and the
//! remaining status flags are documented as undefined for these forms. The
//! bridge preserves undefined flag bits while calculating the defined ones.

const reg_map = @import("register_mapping.zig");

pub const ExecuteError = error{InvalidOpcode};

fn setSzp(regs: *reg_map.RegisterFile, value: u8) void {
    regs.flags.sf = @truncate(value >> 7);
    regs.flags.zf = @intFromBool(value == 0);
    regs.flags.pf = @intFromBool((@popCount(value) & 1) == 0);
}

pub fn execute(regs: *reg_map.RegisterFile, opcode: u8) ExecuteError!void {
    const old_al = regs.getByte(.{ .base = .eax });
    const old_cf = regs.flags.cf;
    const old_af = regs.flags.af;
    var al = old_al;

    switch (opcode) {
        0x27 => {
            var carry: u1 = 0;
            regs.flags.cf = 0;
            if ((old_al & 0x0F) > 9 or old_af != 0) {
                const sum = @as(u16, old_al) + 6;
                al = @truncate(sum);
                carry = @intFromBool(sum > 0xFF) | old_cf;
                regs.flags.af = 1;
            } else {
                regs.flags.af = 0;
            }
            if (old_al > 0x99 or old_cf != 0) {
                al +%= 0x60;
                carry = 1;
            }
            regs.flags.cf = carry;
            regs.setByte(.{ .base = .eax }, al);
            setSzp(regs, al);
        },
        0x2F => {
            var carry: u1 = 0;
            regs.flags.cf = 0;
            if ((old_al & 0x0F) > 9 or old_af != 0) {
                al -%= 6;
                carry = @intFromBool(old_al < 6) | old_cf;
                regs.flags.af = 1;
            } else {
                regs.flags.af = 0;
            }
            if (old_al > 0x99 or old_cf != 0) {
                al -%= 0x60;
                carry = 1;
            }
            regs.flags.cf = carry;
            regs.setByte(.{ .base = .eax }, al);
            setSzp(regs, al);
        },
        0x37, 0x3F => {
            const adjust = (old_al & 0x0F) > 9 or old_af != 0;
            if (adjust) {
                const old_ax = regs.get16(.eax);
                const new_ax = if (opcode == 0x37) old_ax +% 0x0106 else old_ax -% 0x0106;
                regs.set16(.eax, new_ax);
                regs.flags.af = 1;
                regs.flags.cf = 1;
            } else {
                regs.flags.af = 0;
                regs.flags.cf = 0;
            }
            regs.setByte(.{ .base = .eax }, regs.getByte(.{ .base = .eax }) & 0x0F);
        },
        else => return error.InvalidOpcode,
    }
}

test "DAA/DAS apply nibble and decimal corrections with defined flags" {
    const testing = @import("std").testing;
    var regs: reg_map.RegisterFile = .{};
    regs.eax = 0xA5A5_009A;
    regs.flags = reg_map.Flags.fromRaw(0x0000_0A00);

    try execute(&regs, 0x27);
    try testing.expectEqual(@as(u32, 0xA5A5_0000), regs.eax);
    try testing.expectEqual(@as(u1, 1), regs.flags.cf);
    try testing.expectEqual(@as(u1, 1), regs.flags.af);
    try testing.expectEqual(@as(u1, 1), regs.flags.zf);
    try testing.expectEqual(@as(u1, 1), regs.flags.pf);
    try testing.expectEqual(@as(u1, 0), regs.flags.sf);
    try testing.expectEqual(@as(u1, 1), regs.flags.of); // Undefined; preserved.

    regs.eax = 0x0012_3400;
    regs.flags.af = 1;
    regs.flags.cf = 0;
    try execute(&regs, 0x2F);
    try testing.expectEqual(@as(u32, 0x0012_34FA), regs.eax);
    try testing.expectEqual(@as(u1, 1), regs.flags.cf);
    try testing.expectEqual(@as(u1, 1), regs.flags.af);
    try testing.expectEqual(@as(u1, 1), regs.flags.sf);
}

test "AAA/AAS adjust AX then mask AL while preserving undefined flags" {
    const testing = @import("std").testing;
    var regs: reg_map.RegisterFile = .{};
    regs.eax = 0xDEAD_02FA;
    regs.flags.of = 1;
    try execute(&regs, 0x37);
    try testing.expectEqual(@as(u32, 0xDEAD_0400), regs.eax);
    try testing.expectEqual(@as(u1, 1), regs.flags.cf);
    try testing.expectEqual(@as(u1, 1), regs.flags.af);
    try testing.expectEqual(@as(u1, 1), regs.flags.of);

    regs.eax = 0xBEEF_0200;
    regs.flags.af = 1;
    regs.flags.cf = 0;
    try execute(&regs, 0x3F);
    try testing.expectEqual(@as(u32, 0xBEEF_00FA), regs.eax);
    try testing.expectEqual(@as(u1, 1), regs.flags.cf);
    try testing.expectEqual(@as(u1, 1), regs.flags.af);
    try testing.expectEqual(@as(u1, 1), regs.flags.of);
}
