//! Register-register XCHG forms for the raw i386 guest bridge.
//!
//! Memory XCHG uses the same guest atomic transaction boundary as the raw
//! bridge's other read-modify-write instructions. The i386 interpreter retires
//! an instruction as one guest operation, so no guest instruction can observe
//! the intermediate read/write state.

const highway = @import("isa_highway");
const raw_decode = @import("raw_decoder.zig");
const reg_map = @import("register_mapping.zig");

pub const ExecuteError = error{ InvalidInstruction, InvalidPrefix, AtomicMemoryUnsupported, MemoryAccessUnsupported };

pub fn execute(regs: *reg_map.RegisterFile, decoded: raw_decode.DecodedInstruction) ExecuteError!void {
    if (decoded.op != .xchg_rm) return error.InvalidInstruction;
    if (decoded.repeated) return error.InvalidPrefix;

    switch (decoded.operand orelse return error.InvalidInstruction) {
        .reg => |rm_register| {
            if (decoded.locked) return error.InvalidPrefix;
            if (decoded.width == .bits8) {
                const rm = decoded.byte_rm_register orelse return error.InvalidInstruction;
                const register = decoded.byte_register orelse return error.InvalidInstruction;
                const old_rm = regs.getByte(rm);
                const old_register = regs.getByte(register);
                regs.setByte(rm, old_register);
                regs.setByte(register, old_rm);
                return;
            }

            if (decoded.width == .bits16) {
                const register = decoded.register orelse return error.InvalidInstruction;
                const old_rm = regs.get16(rm_register);
                const old_register = regs.get16(register);
                regs.set16(rm_register, old_register);
                regs.set16(register, old_rm);
                return;
            }
            if (decoded.width == .bits32) {
                const register = decoded.register orelse return error.InvalidInstruction;
                const old_rm = regs.get(rm_register);
                const old_register = regs.get(register);
                regs.set(rm_register, old_register);
                regs.set(register, old_rm);
                return;
            }
            return error.InvalidInstruction;
        },
        .mem => return error.AtomicMemoryUnsupported,
    }
}

pub fn executeMemory(
    regs: *reg_map.RegisterFile,
    memory: *reg_map.Memory,
    address: u32,
    decoded: raw_decode.DecodedInstruction,
) ExecuteError!void {
    if (decoded.op != .xchg_rm or decoded.repeated) return error.InvalidInstruction;
    if (decoded.width != .bits8 and decoded.width != .bits16 and decoded.width != .bits32) return error.InvalidInstruction;
    const source = decoded.register orelse return error.InvalidInstruction;
    if (decoded.operand == null or decoded.operand.? != .mem) return error.InvalidInstruction;

    // XCHG with a memory operand is implicitly locked even without a LOCK
    // prefix. Keep the range check and transaction metadata shared with other
    // atomic raw-bridge operations before touching guest memory.
    const atomic = highway.validateAtomic(address, decoded.width, true);
    if (!atomic.allowed()) return error.MemoryAccessUnsupported;
    const range = highway.validateRange(memory.base, memory.data.len, address, decoded.width, .atomic_read_modify_write, true);
    if (!range.allowed()) return error.MemoryAccessUnsupported;

    const memory_value: u64 = switch (decoded.width) {
        .bits8 => memory.read8(address),
        .bits16 => memory.read16(address),
        .bits32 => memory.read32(address),
        .bits64 => unreachable,
    };
    const register_value: u64 = switch (decoded.width) {
        .bits8 => regs.getByte(decoded.byte_register orelse return error.InvalidInstruction),
        .bits16 => regs.get16(source),
        .bits32 => regs.get(source),
        .bits64 => unreachable,
    };

    var transaction = highway.beginAtomic(address, decoded.width, .sequential, true, memory_value);
    switch (decoded.width) {
        .bits8 => memory.write8(address, @truncate(register_value)),
        .bits16 => memory.write16(address, @truncate(register_value)),
        .bits32 => memory.write32(address, @truncate(register_value)),
        .bits64 => unreachable,
    }
    highway.commitAtomic(&transaction, register_value);

    switch (decoded.width) {
        .bits8 => regs.setByte(decoded.byte_register orelse return error.InvalidInstruction, @truncate(memory_value)),
        .bits16 => regs.set16(source, @truncate(memory_value)),
        .bits32 => regs.set(source, @truncate(memory_value)),
        .bits64 => unreachable,
    }
}

test "register XCHG swaps byte aliases without touching flags" {
    const testing = @import("std").testing;
    var regs: reg_map.RegisterFile = .{};
    regs.eax = 0xAABB_CC12;
    regs.ebx = 0x1122_3344;
    regs.flags = reg_map.Flags.fromRaw(0x0000_0AD7);
    const decoded = try raw_decode.decodeInstruction(0x1000, &.{ 0x86, 0xE0 }); // xchg al, ah

    try execute(&regs, decoded);

    try testing.expectEqual(@as(u32, 0xAABB_12CC), regs.eax);
    try testing.expectEqual(@as(u32, 0x1122_3344), regs.ebx);
    try testing.expectEqual(@as(u32, 0x0000_0AD7), regs.flags.raw());
}

test "register XCHG honors 16-bit writes and source/destination aliases" {
    const testing = @import("std").testing;
    var regs: reg_map.RegisterFile = .{};
    regs.eax = 0xAABB_1234;
    regs.ecx = 0xCCDD_5678;
    const decoded = try raw_decode.decodeInstruction(0x1000, &.{ 0x66, 0x87, 0xC1 }); // xchg ax, cx

    try execute(&regs, decoded);

    try testing.expectEqual(@as(u32, 0xAABB_5678), regs.eax);
    try testing.expectEqual(@as(u32, 0xCCDD_1234), regs.ecx);
    const same = try raw_decode.decodeInstruction(0x1003, &.{ 0x87, 0xC0 }); // xchg eax, eax
    try execute(&regs, same);
    try testing.expectEqual(@as(u32, 0xAABB_5678), regs.eax);
}

test "memory XCHG swaps values atomically without changing flags" {
    const testing = @import("std").testing;
    var regs: reg_map.RegisterFile = .{};
    var memory = reg_map.Memory.init(testing.allocator, 0x2000);
    defer memory.deinit();
    const address: u32 = 0x1010;
    memory.write32(address, 0xAABB_CCDD);
    regs.eax = 0x1122_3344;
    regs.flags = reg_map.Flags.fromRaw(0x0000_0AD7);
    const decoded = try raw_decode.decodeInstruction(0x1000, &.{ 0x87, 0x01 }); // xchg [ecx], eax
    try executeMemory(&regs, &memory, address, decoded);
    try testing.expectEqual(@as(u32, 0xAABB_CCDD), regs.eax);
    try testing.expectEqual(@as(u32, 0x1122_3344), memory.read32(address));
    try testing.expectEqual(@as(u32, 0x0000_0AD7), regs.flags.raw());
}

test "memory XCHG preserves byte aliases and rejects unmapped spans" {
    const testing = @import("std").testing;
    var regs: reg_map.RegisterFile = .{};
    var memory = reg_map.Memory.init(testing.allocator, 0x2000);
    defer memory.deinit();
    const address: u32 = 0x1011;
    memory.write8(address, 0xAB);
    regs.eax = 0x1234_56CD;
    const decoded = try raw_decode.decodeInstruction(0x1000, &.{ 0x86, 0x01 }); // xchg [ecx], al
    try executeMemory(&regs, &memory, address, decoded);
    try testing.expectEqual(@as(u8, 0xCD), memory.read8(address));
    try testing.expectEqual(@as(u32, 0x1234_56AB), regs.eax);

    try testing.expectError(error.MemoryAccessUnsupported, executeMemory(&regs, &memory, 0x1FFF, decoded));
}
