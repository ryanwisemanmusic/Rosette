//! BSF/BSR execution for the raw i386 guest bridge.

const std = @import("std");
const raw_decode = @import("raw_decoder.zig");
const reg_map = @import("register_mapping.zig");
const highway = @import("isa_highway");

pub const ExecuteError = error{
    InvalidInstruction,
    InvalidAddress,
    UnmappedMemory,
};

fn segmentBase(regs: *const reg_map.RegisterFile, segment: raw_decode.SegmentOverride) u32 {
    return switch (segment) {
        .cs => regs.cs_desc.base,
        .ds => regs.ds_desc.base,
        .es => regs.es_desc.base,
        .fs => regs.fs_desc.base,
        .gs => regs.gs_desc.base,
        .ss => regs.ss_desc.base,
    };
}

fn sourceValue(regs: *const reg_map.RegisterFile, memory: *const reg_map.Memory, decoded: raw_decode.DecodedInstruction) ExecuteError!u32 {
    const width = decoded.width;
    return switch (decoded.operand orelse return error.InvalidInstruction) {
        .reg => |source| if (width == .bits16) regs.get16(source) else if (width == .bits32) regs.get(source) else error.InvalidInstruction,
        .mem => |effective| blk: {
            if (width != .bits16 and width != .bits32) return error.InvalidInstruction;
            const offset = effective.resolveWrapping(regs);
            const linear = @as(u64, if (decoded.segment_override) |segment| segmentBase(regs, segment) else 0) + offset;
            if (linear > std.math.maxInt(u32)) return error.InvalidAddress;
            const address: u32 = @intCast(linear);
            if (!highway.validateRange(memory.base, memory.data.len, address, width, .read, true).allowed()) return error.UnmappedMemory;
            break :blk if (width == .bits16) memory.read16(address) else memory.read32(address);
        },
    };
}

pub fn execute(regs: *reg_map.RegisterFile, memory: *const reg_map.Memory, decoded: raw_decode.DecodedInstruction) ExecuteError!void {
    if (decoded.op != .bit_scan or (decoded.opcode != 0xBC and decoded.opcode != 0xBD) or decoded.locked or decoded.repeated)
        return error.InvalidInstruction;
    if (decoded.width != .bits16 and decoded.width != .bits32) return error.InvalidInstruction;

    const source = try sourceValue(regs, memory, decoded);
    if (source == 0) {
        regs.flags.zf = 1;
        return;
    }

    const index: u32 = index: {
        if (decoded.opcode == 0xBC) {
            if (decoded.width == .bits16) break :index @intCast(@ctz(@as(u16, @truncate(source))));
            break :index @intCast(@ctz(source));
        }
        if (decoded.width == .bits16) {
            const value: u16 = @truncate(source);
            break :index 15 - @as(u32, @intCast(@clz(value)));
        }
        break :index 31 - @as(u32, @intCast(@clz(source)));
    };

    const destination = decoded.register orelse return error.InvalidInstruction;
    if (decoded.width == .bits16) {
        regs.set16(destination, @truncate(index));
    } else {
        regs.set(destination, index);
    }
    regs.flags.zf = 0;
}

test "BSF/BSR set only ZF and leave destination unchanged for zero source" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: reg_map.RegisterFile = .{};
    var storage = [_]u8{0} ** 16;
    var memory = reg_map.Memory.fromSlice(&storage);
    memory.base = 0x1000;

    regs.eax = 0xA5A5_5A5A;
    regs.flags = reg_map.Flags.fromRaw(0x0000_0AD7);
    const bsf_zero = try decoder.decodeInstruction(0x2000, &.{ 0x0F, 0xBC, 0xC3 });
    try execute(&regs, &memory, bsf_zero);
    try testing.expectEqual(@as(u32, 0xA5A5_5A5A), regs.eax);
    try testing.expectEqual(@as(u1, 1), regs.flags.zf);
    try testing.expectEqual(@as(u32, 0x0000_0AD7), regs.flags.raw());

    regs.ebx = 0x0000_0200;
    const bsr = try decoder.decodeInstruction(0x2003, &.{ 0x0F, 0xBD, 0xCB });
    try execute(&regs, &memory, bsr);
    try testing.expectEqual(@as(u32, 9), regs.ecx);
    try testing.expectEqual(@as(u1, 0), regs.flags.zf);
}

test "BSR reads a checked word operand and preserves upper destination bits" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: reg_map.RegisterFile = .{};
    var storage = [_]u8{0} ** 16;
    var memory = reg_map.Memory.fromSlice(&storage);
    memory.base = 0x3000;
    regs.esi = 0x3004;
    regs.eax = 0xFACE_BEEF;
    memory.write16(regs.esi, 0x0400);

    const decoded = try decoder.decodeInstruction(0x4000, &.{ 0x66, 0x0F, 0xBD, 0x06 });
    try execute(&regs, &memory, decoded);
    try testing.expectEqual(@as(u32, 0xFACE_000A), regs.eax);
    try testing.expectEqual(@as(u1, 0), regs.flags.zf);
}
