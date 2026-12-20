//! ARPL selector RPL adjustment for the PE32 raw guest bridge.
//! The instruction is admitted only for unprefixed protected-mode 16-bit operands.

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

fn resolveAddress(decoded: raw_decode.DecodedInstruction, regs: *const RegisterFile) ExecuteError!u32 {
    const operand = decoded.operand orelse return error.InvalidInstruction;
    const effective = switch (operand) {
        .mem => |address| address.resolve(regs) orelse return error.InvalidAddress,
        .reg => return error.InvalidInstruction,
    };
    const base: u32 = switch (decoded.segment_override orelse return effective) {
        .cs => regs.cs_desc.base,
        .ds => regs.ds_desc.base,
        .es => regs.es_desc.base,
        .fs => regs.fs_desc.base,
        .gs => regs.gs_desc.base,
        .ss => regs.ss_desc.base,
    };
    return std.math.add(u32, base, effective) catch error.InvalidAddress;
}

pub fn execute(regs: *RegisterFile, memory: *Memory, decoded: raw_decode.DecodedInstruction) ExecuteError!void {
    if (decoded.op != .arpl or decoded.status != .executable or decoded.width != .bits16 or decoded.locked or decoded.repeated)
        return error.InvalidInstruction;
    const source_register = decoded.register orelse return error.InvalidInstruction;
    const source = regs.get16(source_register);
    const old_destination: u16 = switch (decoded.operand orelse return error.InvalidInstruction) {
        .reg => |destination| regs.get16(destination),
        .mem => blk: {
            const address = try resolveAddress(decoded, regs);
            if (!highway.validateRange(memory.base, memory.data.len, address, .bits16, .read, true).allowed())
                return error.UnmappedMemory;
            break :blk memory.read16(address);
        },
    };
    const destination_rpl = old_destination & 3;
    const source_rpl = source & 3;
    const adjust = destination_rpl < source_rpl;
    if (adjust) {
        const new_destination = (old_destination & ~@as(u16, 3)) | source_rpl;
        switch (decoded.operand.?) {
            .reg => |destination| regs.set16(destination, new_destination),
            .mem => {
                const address = try resolveAddress(decoded, regs);
                if (!highway.validateRange(memory.base, memory.data.len, address, .bits16, .write, true).allowed())
                    return error.UnmappedMemory;
                memory.write16(address, new_destination);
            },
        }
    }
    regs.flags.zf = @intFromBool(adjust);
}

test "ARPL changes only a lower destination RPL and reports ZF" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var storage = [_]u8{0} ** 32;
    var memory = Memory.fromSlice(&storage);
    memory.base = 0x1000;

    regs.set16(.eax, 0x1001);
    regs.set16(.ecx, 0x2003);
    regs.flags.cf = 1;
    const reg_form = try decoder.decodeInstruction(0x2000, &.{ 0x63, 0xC8 });
    try testing.expectEqual(decoder.DecodeStatus.executable, reg_form.status);
    try execute(&regs, &memory, reg_form);
    try testing.expectEqual(@as(u16, 0x1003), regs.get16(.eax));
    try testing.expectEqual(@as(u1, 1), regs.flags.zf);
    try testing.expectEqual(@as(u1, 1), regs.flags.cf);

    regs.set16(.eax, 0x3003);
    regs.set16(.ecx, 0x2001);
    try execute(&regs, &memory, reg_form);
    try testing.expectEqual(@as(u16, 0x3003), regs.get16(.eax));
    try testing.expectEqual(@as(u1, 0), regs.flags.zf);

    regs.eax = 0x1010;
    regs.set16(.ecx, 0x5002);
    memory.write16(0x1010, 0x4000);
    const memory_form = try decoder.decodeInstruction(0x2002, &.{ 0x63, 0x08 });
    try execute(&regs, &memory, memory_form);
    try testing.expectEqual(@as(u16, 0x4002), memory.read16(0x1010));
    try testing.expectEqual(@as(u1, 1), regs.flags.zf);
}
