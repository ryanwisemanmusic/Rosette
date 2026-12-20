//! XLATB lookup through the DS-or-overridden data segment.

const std = @import("std");
const reg_map = @import("register_mapping.zig");
const highway = @import("isa_highway");

pub const ExecuteError = error{
    SegmentAddressOverflow,
    UnmappedMemory,
};

pub fn execute(regs: *reg_map.RegisterFile, memory: *const reg_map.Memory, address_size_16: bool, segment_base: u32) ExecuteError!void {
    const al = regs.getByte(.{ .base = .eax });
    const offset: u32 = if (address_size_16)
        @as(u32, regs.get16(.ebx) +% @as(u16, al))
    else
        regs.ebx +% @as(u32, al);
    const linear = @as(u64, segment_base) + offset;
    if (linear > std.math.maxInt(u32)) return error.SegmentAddressOverflow;
    const address: u32 = @intCast(linear);
    if (!highway.validateRange(memory.base, memory.data.len, address, .bits8, .read, true).allowed())
        return error.UnmappedMemory;
    regs.setByte(.{ .base = .eax }, memory.read8(address));
}

test "XLAT uses address-sized BX/EBX plus AL and preserves other registers" {
    const testing = std.testing;
    var regs: reg_map.RegisterFile = .{};
    var storage = [_]u8{0} ** 32;
    var memory = reg_map.Memory.fromSlice(&storage);
    memory.base = 0x1000;
    regs.eax = 0xAABB_CC03;
    regs.ebx = 0x1234_0004;
    memory.write8(0x1007, 0x5A);
    try execute(&regs, &memory, true, 0);
    try testing.expectEqual(@as(u32, 0xAABB_CC5A), regs.eax);
    try testing.expectEqual(@as(u32, 0x1234_0004), regs.ebx);

    regs.eax = 0x1122_3303;
    regs.ebx = 0x1004;
    memory.write8(0x1007, 0xC7);
    try execute(&regs, &memory, false, 0);
    try testing.expectEqual(@as(u32, 0x1122_33C7), regs.eax);
}

test "XLAT leaves AL unchanged when the translated address is unmapped" {
    const testing = std.testing;
    var regs: reg_map.RegisterFile = .{};
    var storage = [_]u8{0} ** 4;
    var memory = reg_map.Memory.fromSlice(&storage);
    memory.base = 0x2000;
    regs.eax = 0xCAFE_BA00;
    regs.ebx = 0x3000;
    try testing.expectError(error.UnmappedMemory, execute(&regs, &memory, false, 0));
    try testing.expectEqual(@as(u32, 0xCAFE_BA00), regs.eax);
}
