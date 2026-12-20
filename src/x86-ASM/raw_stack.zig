//! Checked raw PE stack operations that need instruction-specific address rules.
//! POP r/m reads the stack value first, then evaluates a memory destination
//! using the incremented stack pointer as required by the x86 POP encoding.

const std = @import("std");
const raw_decode = @import("raw_decoder.zig");
const reg_map = @import("register_mapping.zig");
const highway = @import("isa_highway");

const RegisterFile = reg_map.RegisterFile;
const Memory = reg_map.Memory;

pub const ExecuteError = error{
    InvalidInstruction,
    InvalidAddress,
    UnmappedMemory,
};

fn readWidth(memory: *const Memory, address: u32, width: highway.Width) u32 {
    return switch (width) {
        .bits16 => memory.read16(address),
        .bits32 => memory.read32(address),
        else => unreachable,
    };
}

fn writeWidth(memory: *Memory, address: u32, width: highway.Width, value: u32) void {
    switch (width) {
        .bits16 => memory.write16(address, @truncate(value)),
        .bits32 => memory.write32(address, value),
        else => unreachable,
    }
}

fn resolveDestination(decoded: raw_decode.DecodedInstruction, regs: *const RegisterFile) ExecuteError!u32 {
    const operand = decoded.operand orelse return error.InvalidInstruction;
    const offset = switch (operand) {
        .mem => |effective| effective.resolveWrapping(regs),
        .reg => return error.InvalidInstruction,
    };
    const base: u32 = switch (decoded.segment_override orelse return offset) {
        .cs => regs.cs_desc.base,
        .ds => regs.ds_desc.base,
        .es => regs.es_desc.base,
        .fs => regs.fs_desc.base,
        .gs => regs.gs_desc.base,
        .ss => regs.ss_desc.base,
    };
    return std.math.add(u32, base, offset) catch error.InvalidAddress;
}

pub fn executePopRm(regs: *RegisterFile, memory: *Memory, decoded: raw_decode.DecodedInstruction) ExecuteError!void {
    if (decoded.op != .pop_rm or (decoded.width != .bits16 and decoded.width != .bits32)) return error.InvalidInstruction;
    const modrm = decoded.modrm orelse return error.InvalidInstruction;
    if (modrm.reg != 0) return error.InvalidInstruction;
    const stack_bytes: u32 = if (decoded.width == .bits16) 2 else 4;
    const source_width: highway.Width = decoded.width;
    if (!highway.validateRange(memory.base, memory.data.len, regs.esp, source_width, .read, true).allowed())
        return error.UnmappedMemory;
    const popped = readWidth(memory, regs.esp, source_width);
    const next_esp = regs.esp +% stack_bytes;

    switch (decoded.operand orelse return error.InvalidInstruction) {
        .reg => |destination| {
            regs.esp = next_esp;
            if (decoded.width == .bits16) {
                regs.set16(destination, @truncate(popped));
            } else {
                regs.set(destination, popped);
            }
        },
        .mem => {
            var post_pop_regs = regs.*;
            post_pop_regs.esp = next_esp;
            const destination = try resolveDestination(decoded, &post_pop_regs);
            if (!highway.validateRange(memory.base, memory.data.len, destination, source_width, .write, true).allowed())
                return error.UnmappedMemory;
            writeWidth(memory, destination, source_width, popped);
            regs.esp = next_esp;
        },
    }
}

test "POP r/m consumes source before memory destination and uses advanced ESP" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var storage = [_]u8{0} ** 128;
    var memory = Memory.fromSlice(&storage);
    memory.base = 0x1000;

    regs.esp = 0x1010;
    regs.ecx = 0x1020;
    memory.write32(regs.esp, 0xCAFE_BABE);
    const pop_ecx_indirect = try decoder.decodeInstruction(0x2000, &.{ 0x8F, 0x01 });
    try testing.expectEqual(decoder.DecodeStatus.executable, pop_ecx_indirect.status);
    try executePopRm(&regs, &memory, pop_ecx_indirect);
    try testing.expectEqual(@as(u32, 0x1014), regs.esp);
    try testing.expectEqual(@as(u32, 0xCAFE_BABE), memory.read32(0x1020));

    regs.esp = 0x1030;
    memory.write32(regs.esp, 0x1234_5678);
    const pop_esp_indirect = try decoder.decodeInstruction(0x2002, &.{ 0x8F, 0x04, 0x24 });
    try executePopRm(&regs, &memory, pop_esp_indirect);
    try testing.expectEqual(@as(u32, 0x1034), regs.esp);
    try testing.expectEqual(@as(u32, 0x1234_5678), memory.read32(0x1034));
}

test "POP r/m leaves ESP and memory unchanged when destination faults" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var storage = [_]u8{0} ** 16;
    var memory = Memory.fromSlice(&storage);
    memory.base = 0x1000;
    regs.esp = 0x1000;
    regs.ecx = 0x2000;
    memory.write32(regs.esp, 0xDEAD_BEEF);
    const pop_ecx_indirect = try decoder.decodeInstruction(0x2100, &.{ 0x8F, 0x01 });
    try testing.expectError(error.UnmappedMemory, executePopRm(&regs, &memory, pop_ecx_indirect));
    try testing.expectEqual(@as(u32, 0x1000), regs.esp);
    try testing.expectEqual(@as(u32, 0xDEAD_BEEF), memory.read32(0x1000));
}
