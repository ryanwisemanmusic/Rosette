//! Checked LODS/REP LODS execution for the raw i386 guest bridge.
//!
//! The address-size attribute selects SI/CX versus ESI/ECX. Each element is
//! validated before changing the accumulator or source index, so a later REP
//! fault preserves completed iterations and leaves the faulting iteration
//! untouched.

const std = @import("std");
const reg_map = @import("register_mapping.zig");
const highway = @import("isa_highway");

const RegisterFile = reg_map.RegisterFile;
const Memory = reg_map.Memory;

pub const ExecuteError = error{
    InvalidWidth,
    SegmentAddressOverflow,
    UnmappedMemory,
};

fn count(regs: *const RegisterFile, address_size_16: bool) u32 {
    return if (address_size_16) regs.get16(.ecx) else regs.ecx;
}

fn setCount(regs: *RegisterFile, address_size_16: bool, value: u32) void {
    if (address_size_16) {
        regs.set16(.ecx, @truncate(value));
    } else {
        regs.ecx = value;
    }
}

fn sourceIndex(regs: *const RegisterFile, address_size_16: bool) u32 {
    return if (address_size_16) regs.get16(.esi) else regs.esi;
}

fn setSourceIndex(regs: *RegisterFile, address_size_16: bool, value: u32) void {
    if (address_size_16) {
        regs.set16(.esi, @truncate(value));
    } else {
        regs.esi = value;
    }
}

fn read(memory: *const Memory, address: u32, width: highway.Width) u32 {
    return switch (width) {
        .bits8 => memory.read8(address),
        .bits16 => memory.read16(address),
        .bits32 => memory.read32(address),
        else => unreachable,
    };
}

fn writeAccumulator(regs: *RegisterFile, width: highway.Width, value: u32) void {
    switch (width) {
        .bits8 => regs.setByte(.{ .base = .eax }, @truncate(value)),
        .bits16 => regs.set16(.eax, @truncate(value)),
        .bits32 => regs.eax = value,
        else => unreachable,
    }
}

pub fn execute(
    regs: *RegisterFile,
    memory: *const Memory,
    width: highway.Width,
    repeated: bool,
    address_size_16: bool,
    segment_base: u32,
) ExecuteError!void {
    if (width != .bits8 and width != .bits16 and width != .bits32) return error.InvalidWidth;
    if (repeated and count(regs, address_size_16) == 0) return;

    const element_bytes: u32 = width.bits() / 8;
    while (true) {
        const offset = sourceIndex(regs, address_size_16);
        const linear64 = @as(u64, segment_base) + offset;
        if (linear64 > std.math.maxInt(u32)) return error.SegmentAddressOverflow;
        const address: u32 = @intCast(linear64);
        if (!highway.validateRange(memory.base, memory.data.len, address, width, .read, true).allowed())
            return error.UnmappedMemory;

        writeAccumulator(regs, width, read(memory, address, width));
        const next_index = if (regs.flags.df == 0) offset +% element_bytes else offset -% element_bytes;
        setSourceIndex(regs, address_size_16, next_index);

        if (!repeated) return;
        setCount(regs, address_size_16, count(regs, address_size_16) -% 1);
        if (count(regs, address_size_16) == 0) return;
    }
}

test "LODSB preserves upper EAX and updates source index by direction" {
    const testing = std.testing;
    var regs: RegisterFile = .{};
    var storage = [_]u8{0} ** 16;
    var memory = Memory.fromSlice(&storage);
    memory.base = 0x1000;
    regs.eax = 0xAABB_CCDD;
    regs.esi = 0x1003;
    memory.write8(0x1003, 0x42);

    try execute(&regs, &memory, .bits8, false, false, 0);
    try testing.expectEqual(@as(u32, 0xAABB_CC42), regs.eax);
    try testing.expectEqual(@as(u32, 0x1004), regs.esi);

    regs.flags.df = 1;
    regs.esi = 0x1003;
    try execute(&regs, &memory, .bits8, false, false, 0);
    try testing.expectEqual(@as(u32, 0x1002), regs.esi);
}

test "REP LODSW uses CX and SI under address-size override and preserves flags" {
    const testing = std.testing;
    var regs: RegisterFile = .{};
    var storage = [_]u8{0} ** 8;
    var memory = Memory.fromSlice(&storage);
    memory.base = 0x2000;
    regs.eax = 0xCAFE_0000;
    regs.ecx = 0x1234_0002;
    regs.esi = 0x5678_0001;
    regs.flags = reg_map.Flags.fromRaw(0x0000_0AD7);
    memory.write16(0x2001, 0x1111);
    memory.write16(0x2003, 0x2222);

    try execute(&regs, &memory, .bits16, true, true, 0);
    try testing.expectEqual(@as(u32, 0xCAFE_2222), regs.eax);
    try testing.expectEqual(@as(u32, 0x1234_0000), regs.ecx);
    try testing.expectEqual(@as(u32, 0x5678_0005), regs.esi);
    try testing.expectEqual(@as(u32, 0x0000_0AD7), regs.flags.raw());
}

test "REP LODS with zero count does not read memory or alter state" {
    const testing = std.testing;
    var regs: RegisterFile = .{};
    var storage = [_]u8{0} ** 4;
    var memory = Memory.fromSlice(&storage);
    memory.base = 0x3000;
    regs.eax = 0x1234_5678;
    regs.ecx = 0;
    regs.esi = 0xDEAD_BEEF;

    try execute(&regs, &memory, .bits32, true, false, 0);
    try testing.expectEqual(@as(u32, 0x1234_5678), regs.eax);
    try testing.expectEqual(@as(u32, 0), regs.ecx);
    try testing.expectEqual(@as(u32, 0xDEAD_BEEF), regs.esi);
}
