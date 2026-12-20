//! LOOP/LOOPcc counter semantics for the raw i386 guest bridge.
//!
//! Address size selects CX versus ECX. These instructions do not modify
//! EFLAGS; callers handle the resulting control transfer and target check.

const reg_map = @import("register_mapping.zig");

pub const ExecuteError = error{InvalidOpcode};

pub fn execute(regs: *reg_map.RegisterFile, opcode: u8, address_size_override: bool) ExecuteError!bool {
    if (opcode == 0xE3) {
        const count = if (address_size_override) regs.get16(.ecx) else regs.ecx;
        return count == 0;
    }
    if (opcode < 0xE0 or opcode > 0xE2) return error.InvalidOpcode;

    const count: u32 = if (address_size_override) blk: {
        const next = regs.get16(.ecx) -% 1;
        regs.set16(.ecx, next);
        break :blk next;
    } else blk: {
        regs.ecx -%= 1;
        break :blk regs.ecx;
    };
    if (count == 0) return false;
    return switch (opcode) {
        0xE0 => regs.flags.zf == 0,
        0xE1 => regs.flags.zf != 0,
        0xE2 => true,
        else => error.InvalidOpcode,
    };
}

test "LOOP family decrements the address-sized count without changing flags" {
    const testing = @import("std").testing;
    var regs: reg_map.RegisterFile = .{};
    regs.ecx = 0xAABB_CCDD;
    regs.flags = reg_map.Flags.fromRaw(0x0000_0AD7);

    try testing.expect(try execute(&regs, 0xE2, false));
    try testing.expectEqual(@as(u32, 0xAABB_CCDC), regs.ecx);
    try testing.expectEqual(@as(u32, 0x0000_0AD7), regs.flags.raw());

    regs.ecx = 0x1234_0001;
    try testing.expect(!try execute(&regs, 0xE2, true));
    try testing.expectEqual(@as(u32, 0x1234_0000), regs.ecx);
    try testing.expectEqual(@as(u32, 0x0000_0AD7), regs.flags.raw());
}

test "LOOPNE and LOOPE gate the decremented count using the original ZF" {
    const testing = @import("std").testing;
    var regs: reg_map.RegisterFile = .{};
    regs.ecx = 2;
    regs.flags.zf = 0;
    try testing.expect(try execute(&regs, 0xE0, false));
    try testing.expectEqual(@as(u32, 1), regs.ecx);
    try testing.expectEqual(@as(u1, 0), regs.flags.zf);

    regs.ecx = 2;
    regs.flags.zf = 1;
    try testing.expect(try execute(&regs, 0xE1, false));
    try testing.expectEqual(@as(u32, 1), regs.ecx);
    try testing.expectEqual(@as(u1, 1), regs.flags.zf);
}

test "JCXZ/JECXZ tests the address-sized count and does not change it" {
    const testing = @import("std").testing;
    var regs: reg_map.RegisterFile = .{};
    regs.ecx = 0x0001_0000;
    try testing.expect(try execute(&regs, 0xE3, true));
    try testing.expect(!try execute(&regs, 0xE3, false));
    try testing.expectEqual(@as(u32, 0x0001_0000), regs.ecx);
}
