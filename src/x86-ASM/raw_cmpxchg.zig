//! CMPXCHG byte, word, and dword execution for the raw i386 guest bridge.
//!
//! This is shared processor behavior. DLL packages describe imported DLL
//! contracts; they do not own CPU instruction implementations.

const std = @import("std");
const raw_decode = @import("raw_decoder.zig");
const reg_map = @import("register_mapping.zig");
const highway = @import("isa_highway");

const ByteRegister = reg_map.ByteRegister;
const Memory = reg_map.Memory;
const Register = reg_map.Register;
const RegisterFile = reg_map.RegisterFile;
const Width = highway.Width;

pub const ExecuteError = error{
    InvalidAddress,
    InvalidInstruction,
    InvalidPrefix,
    AtomicAccessRejected,
    UnmappedMemory,
};

fn readRegister(regs: *const RegisterFile, register: Register, width: Width) u32 {
    return switch (width) {
        .bits8 => regs.get8(register),
        .bits16 => regs.get16(register),
        .bits32 => regs.get(register),
        .bits64 => unreachable,
    };
}

fn writeRegister(regs: *RegisterFile, register: Register, width: Width, value: u32) void {
    switch (width) {
        .bits8 => regs.set8(register, @truncate(value)),
        .bits16 => regs.set16(register, @truncate(value)),
        .bits32 => regs.set(register, value),
        .bits64 => unreachable,
    }
}

fn readByte(regs: *const RegisterFile, register: ByteRegister) u8 {
    return regs.getByte(register);
}

fn writeByte(regs: *RegisterFile, register: ByteRegister, value: u8) void {
    regs.setByte(register, value);
}

fn readMemory(memory: *const Memory, address: u32, width: Width) u32 {
    return switch (width) {
        .bits8 => memory.read8(address),
        .bits16 => memory.read16(address),
        .bits32 => memory.read32(address),
        .bits64 => unreachable,
    };
}

fn writeMemory(memory: *Memory, address: u32, width: Width, value: u32) void {
    switch (width) {
        .bits8 => memory.write8(address, @truncate(value)),
        .bits16 => memory.write16(address, @truncate(value)),
        .bits32 => memory.write32(address, value),
        .bits64 => unreachable,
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

/// Execute CMPXCHG after validating a complete memory operand before changing
/// registers, flags, or guest memory. The executor is single-threaded, so its
/// checked read/compare/write sequence is one guest instruction boundary.
pub fn execute(regs: *RegisterFile, memory: *Memory, decoded: raw_decode.DecodedInstruction) ExecuteError!void {
    if (decoded.op != .cmpxchg or decoded.repeated or decoded.width == .bits64)
        return error.InvalidInstruction;

    const width = decoded.width;
    const source_register = decoded.register orelse return error.InvalidInstruction;
    const accumulator: u32 = if (width == .bits8)
        readByte(regs, .{ .base = .eax })
    else
        readRegister(regs, .eax, width);
    const source: u32 = if (width == .bits8)
        readByte(regs, decoded.byte_register orelse return error.InvalidInstruction)
    else
        readRegister(regs, source_register, width);

    switch (decoded.operand orelse return error.InvalidInstruction) {
        .reg => |destination_register| {
            if (decoded.locked) return error.InvalidPrefix;
            const destination: u32 = if (width == .bits8)
                readByte(regs, decoded.byte_rm_register orelse return error.InvalidInstruction)
            else
                readRegister(regs, destination_register, width);
            const compared = highway.evaluate(.cmp, width, accumulator, destination, regs.flags.raw());
            regs.flags = reg_map.Flags.fromRaw(compared.rflags);
            if (accumulator == destination) {
                if (width == .bits8)
                    writeByte(regs, decoded.byte_rm_register.?, @truncate(source))
                else
                    writeRegister(regs, destination_register, width, source);
            } else if (width == .bits8) {
                writeByte(regs, .{ .base = .eax }, @truncate(destination));
            } else {
                writeRegister(regs, .eax, width, destination);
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

            const destination = readMemory(memory, address, width);
            const compared = highway.evaluate(.cmp, width, accumulator, destination, regs.flags.raw());
            regs.flags = reg_map.Flags.fromRaw(compared.rflags);
            if (accumulator == destination) {
                var transaction = highway.beginAtomic(address, width, .sequential, decoded.locked, destination);
                writeMemory(memory, address, width, source);
                if (decoded.locked) highway.commitAtomic(&transaction, source);
            } else if (width == .bits8) {
                writeByte(regs, .{ .base = .eax }, @truncate(destination));
            } else {
                writeRegister(regs, .eax, width, destination);
            }
        },
    }
}
