//! XADD execution for the raw i386 guest bridge.
//!
//! Kept separate from the instruction dispatch table so read/modify/write
//! operand ordering and LOCK validation stay independently reviewable.

const std = @import("std");
const raw_decode = @import("raw_decoder.zig");
const reg_map = @import("register_mapping.zig");
const highway = @import("isa_highway");

const Register = reg_map.Register;
const ByteRegister = reg_map.ByteRegister;
const RegisterFile = reg_map.RegisterFile;
const Memory = reg_map.Memory;
const Width = highway.Width;

pub const ExecuteError = error{
    InvalidInstruction,
    InvalidPrefix,
    InvalidAddress,
    UnmappedMemory,
    AtomicAccessRejected,
};

fn readRegister(regs: *const RegisterFile, register: Register, width: Width) u64 {
    return switch (width) {
        .bits8 => regs.get8(register),
        .bits16 => regs.get16(register),
        .bits32, .bits64 => regs.get(register),
    };
}

fn writeRegister(regs: *RegisterFile, register: Register, width: Width, value: u64) void {
    switch (width) {
        .bits8 => regs.set8(register, @truncate(value)),
        .bits16 => regs.set16(register, @truncate(value)),
        .bits32, .bits64 => regs.set(register, @truncate(value)),
    }
}

fn readByteRegister(regs: *const RegisterFile, register: ByteRegister) u8 {
    return regs.getByte(register);
}

fn writeByteRegister(regs: *RegisterFile, register: ByteRegister, value: u8) void {
    regs.setByte(register, value);
}

fn readMemory(memory: *const Memory, address: u32, width: Width) u64 {
    return switch (width) {
        .bits8 => memory.read8(address),
        .bits16 => memory.read16(address),
        .bits32, .bits64 => memory.read32(address),
    };
}

fn writeMemory(memory: *Memory, address: u32, width: Width, value: u64) void {
    switch (width) {
        .bits8 => memory.write8(address, @truncate(value)),
        .bits16 => memory.write16(address, @truncate(value)),
        .bits32, .bits64 => memory.write32(address, @truncate(value)),
    }
}

fn segmentBase(regs: *const RegisterFile, segment: raw_decode.SegmentOverride) u32 {
    return switch (segment) {
        .cs => regs.cs_desc.base,
        .ds => regs.ds_desc.base,
        .es => regs.es_desc.base,
        .fs => regs.fs_desc.base,
        .gs => regs.gs_desc.base,
        .ss => regs.ss_desc.base,
    };
}

fn linearAddress(decoded: raw_decode.DecodedInstruction, regs: *const RegisterFile) ExecuteError!u32 {
    const operand = decoded.operand orelse return error.InvalidInstruction;
    const effective = switch (operand) {
        .mem => |address| address.resolve(regs) orelse return error.InvalidAddress,
        .reg => return error.InvalidInstruction,
    };
    const base = if (decoded.segment_override) |segment| segmentBase(regs, segment) else 0;
    return std.math.add(u32, base, effective) catch error.InvalidAddress;
}

/// Executes XADD after validating the entire memory operation before the
/// first state write. The returned error is intentionally converted by the
/// caller into the usual guest stop diagnostic.
pub fn execute(
    regs: *RegisterFile,
    memory: *Memory,
    decoded: raw_decode.DecodedInstruction,
) ExecuteError!void {
    if (decoded.op != .xadd or decoded.repeated) return error.InvalidInstruction;
    const width = decoded.width;
    const source_register = decoded.register orelse return error.InvalidInstruction;

    switch (decoded.operand orelse return error.InvalidInstruction) {
        .reg => |destination_register| {
            if (decoded.locked) return error.InvalidPrefix;
            if (width == .bits8) {
                const source = decoded.byte_register orelse return error.InvalidInstruction;
                const destination = decoded.byte_rm_register orelse return error.InvalidInstruction;
                const old_destination = readByteRegister(regs, destination);
                const old_source = readByteRegister(regs, source);
                const evaluated = highway.evaluate(.add, width, old_destination, old_source, regs.flags.raw());
                regs.flags = reg_map.Flags.fromRaw(evaluated.rflags);
                writeByteRegister(regs, destination, @truncate(evaluated.value));
                // XADD writes the old destination to the source after writing
                // the sum. This also gives deterministic behavior for aliases.
                writeByteRegister(regs, source, old_destination);
            } else {
                const old_destination = readRegister(regs, destination_register, width);
                const old_source = readRegister(regs, source_register, width);
                const evaluated = highway.evaluate(.add, width, old_destination, old_source, regs.flags.raw());
                regs.flags = reg_map.Flags.fromRaw(evaluated.rflags);
                writeRegister(regs, destination_register, width, evaluated.value);
                writeRegister(regs, source_register, width, old_destination);
            }
        },
        .mem => {
            const address = try linearAddress(decoded, regs);
            const atomic = highway.validateAtomic(address, width, decoded.locked);
            if (!atomic.allowed()) return error.AtomicAccessRejected;
            const access: highway.MemoryAccess = if (decoded.locked)
                .atomic_read_modify_write
            else
                .write;
            const range = highway.validateRange(memory.base, memory.data.len, address, width, access, true);
            if (!range.allowed()) return error.UnmappedMemory;

            const old_source: u64 = if (width == .bits8)
                readByteRegister(regs, decoded.byte_register orelse return error.InvalidInstruction)
            else
                readRegister(regs, source_register, width);
            const old_destination = readMemory(memory, address, width);
            var transaction = highway.beginAtomic(address, width, .sequential, decoded.locked, old_destination);
            const evaluated = highway.evaluate(.add, width, old_destination, old_source, regs.flags.raw());
            writeMemory(memory, address, width, evaluated.value);
            if (decoded.locked) highway.commitAtomic(&transaction, evaluated.value);
            regs.flags = reg_map.Flags.fromRaw(evaluated.rflags);
            if (width == .bits8) {
                writeByteRegister(regs, decoded.byte_register orelse return error.InvalidInstruction, @truncate(old_destination));
            } else {
                writeRegister(regs, source_register, width, old_destination);
            }
        },
    }
}
