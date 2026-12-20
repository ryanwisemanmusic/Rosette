//! Segment-register PUSH support for the checked raw i386 guest bridge.
//!
//! PUSH reads the selector without changing the segment cache. POP is left
//! explicitly unsupported in the decoder until descriptor lookup, selector
//! validation, cache reload, and guest exception delivery are modeled.

const std = @import("std");
const raw_decode = @import("raw_decoder.zig");
const reg_map = @import("register_mapping.zig");
const highway = @import("isa_highway");

pub const ExecuteError = error{
    InvalidInstruction,
    InvalidAddress,
    UnmappedMemory,
};

fn selector(regs: *const reg_map.RegisterFile, segment: raw_decode.SegmentOverride) u16 {
    const value: u32 = switch (segment) {
        .cs => regs.cs,
        .ds => regs.ds,
        .es => regs.es,
        .fs => regs.fs,
        .gs => regs.gs,
        .ss => regs.ss,
    };
    return @truncate(value);
}

pub fn executePushSegment(
    regs: *reg_map.RegisterFile,
    memory: *reg_map.Memory,
    decoded: raw_decode.DecodedInstruction,
) ExecuteError!void {
    if (decoded.op != .push_segment or decoded.locked or decoded.repeated) return error.InvalidInstruction;
    const segment = decoded.segment_register orelse return error.InvalidInstruction;
    const stack_width: highway.Width = switch (decoded.width) {
        .bits16 => .bits16,
        .bits32 => .bits32,
        else => return error.InvalidInstruction,
    };
    const stack_bytes: u32 = if (stack_width == .bits16) 2 else 4;
    const next_esp = regs.esp -% stack_bytes;
    if (!highway.validateRange(memory.base, memory.data.len, next_esp, stack_width, .write, true).allowed())
        return error.UnmappedMemory;

    // The selector is architecturally 16 bits. The 32-bit form stores its
    // zero-extended value; the 16-bit form stores only the selector word.
    const value = selector(regs, segment);
    regs.esp = next_esp;
    memory.stack_hint = next_esp;
    if (stack_width == .bits16) {
        memory.write16(next_esp, value);
    } else {
        memory.write32(next_esp, value);
    }
}

fn linearAddress(
    regs: *const reg_map.RegisterFile,
    decoded: raw_decode.DecodedInstruction,
) ExecuteError!u32 {
    const effective = switch (decoded.operand orelse return error.InvalidInstruction) {
        .mem => |address| address.resolveWrapping(regs),
        .reg => return error.InvalidInstruction,
    };
    const base: u32 = if (decoded.segment_override) |segment| switch (segment) {
        .cs => regs.cs_desc.base,
        .ds => regs.ds_desc.base,
        .es => regs.es_desc.base,
        .fs => regs.fs_desc.base,
        .gs => regs.gs_desc.base,
        .ss => regs.ss_desc.base,
    } else 0;
    return std.math.add(u32, base, effective) catch error.InvalidAddress;
}

pub fn executeStoreSegment(
    regs: *reg_map.RegisterFile,
    memory: *reg_map.Memory,
    decoded: raw_decode.DecodedInstruction,
) ExecuteError!void {
    if (decoded.op != .mov_segment_store or decoded.locked or decoded.repeated or decoded.width != .bits16)
        return error.InvalidInstruction;
    const segment = decoded.segment_register orelse return error.InvalidInstruction;
    const value = selector(regs, segment);
    switch (decoded.operand orelse return error.InvalidInstruction) {
        .reg => |destination| regs.set16(destination, value),
        .mem => {
            const address = try linearAddress(regs, decoded);
            if (!highway.validateRange(memory.base, memory.data.len, address, .bits16, .write, true).allowed())
                return error.UnmappedMemory;
            memory.write16(address, value);
        },
    }
}

test "PUSH segment stores the selected selector and decrements the stack" {
    const decoder = @import("raw_decoder.zig");
    var regs: reg_map.RegisterFile = .{ .esp = 0x1010, .fs = 0x1234_ABCD };
    var storage = [_]u8{0xEE} ** 64;
    var memory = reg_map.Memory.fromSlice(&storage);
    memory.base = 0x1000;

    const push_fs = try decoder.decodeInstruction(0x2000, &.{ 0x0F, 0xA0 });
    try std.testing.expectEqual(decoder.DecodeStatus.executable, push_fs.status);
    try executePushSegment(&regs, &memory, push_fs);
    try std.testing.expectEqual(@as(u32, 0x100C), regs.esp);
    try std.testing.expectEqual(@as(u32, 0x0000_ABCD), memory.read32(0x100C));

    regs.esp = 0x1020;
    regs.ds = 0xFACE_9876;
    const push_ds16 = try decoder.decodeInstruction(0x2002, &.{ 0x66, 0x1E });
    try std.testing.expectEqual(highway.Width.bits16, push_ds16.width);
    try executePushSegment(&regs, &memory, push_ds16);
    try std.testing.expectEqual(@as(u32, 0x101E), regs.esp);
    try std.testing.expectEqual(@as(u16, 0x9876), memory.read16(0x101E));
}

test "PUSH segment leaves stack state unchanged when destination is unmapped" {
    const decoder = @import("raw_decoder.zig");
    var regs: reg_map.RegisterFile = .{ .esp = 0x1000, .cs = 0x8 };
    var storage = [_]u8{0xAA} ** 16;
    var memory = reg_map.Memory.fromSlice(&storage);
    memory.base = 0x1000;

    const push_cs = try decoder.decodeInstruction(0x2100, &.{0x0E});
    try std.testing.expectError(error.UnmappedMemory, executePushSegment(&regs, &memory, push_cs));
    try std.testing.expectEqual(@as(u32, 0x1000), regs.esp);
    try std.testing.expectEqual(@as(u8, 0xAA), memory.read8(0x1000));
}

test "MOV from segment stores the selector to register and memory destinations" {
    const decoder = @import("raw_decoder.zig");
    var regs: reg_map.RegisterFile = .{ .eax = 0xCAFE_0000, .ecx = 0x1040, .ds = 0xBEEF, .fs = 0x1234 };
    var storage = [_]u8{0} ** 128;
    var memory = reg_map.Memory.fromSlice(&storage);
    memory.base = 0x1000;

    const ds_to_ax = try decoder.decodeInstruction(0x2200, &.{ 0x8C, 0xD8 });
    try std.testing.expectEqual(decoder.DecodeStatus.executable, ds_to_ax.status);
    try executeStoreSegment(&regs, &memory, ds_to_ax);
    try std.testing.expectEqual(@as(u32, 0xCAFE_BEEF), regs.eax);

    const fs_to_memory = try decoder.decodeInstruction(0x2202, &.{ 0x8C, 0x21 });
    try executeStoreSegment(&regs, &memory, fs_to_memory);
    try std.testing.expectEqual(@as(u16, 0x1234), memory.read16(0x1040));
}
