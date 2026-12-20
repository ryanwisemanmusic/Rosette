//! MXCSR memory operations and x86 memory fences for the checked i386 bridge.
//! LDMXCSR validates reserved bits before changing guest state; memory accesses
//! use the normal checked guest mapping and never index host memory directly.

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
    ReservedMxcsrBits,
};

/// The modeled SSE MXCSR fields are bits 0 through 15. Upper bits are
/// reserved and an LDMXCSR value containing them raises #GP architecturally;
/// the raw bridge keeps the guest state unchanged and reports the fault.
pub const modeled_mxcsr_mask: u32 = 0x0000_FFFF;

fn memoryAddress(regs: *const RegisterFile, decoded: raw_decode.DecodedInstruction) ExecuteError!u32 {
    const address = switch (decoded.operand orelse return error.InvalidInstruction) {
        .mem => |effective| effective.resolve(regs) orelse return error.InvalidAddress,
        .reg => return error.InvalidInstruction,
    };
    const segment = decoded.segment_override orelse defaultSegment(decoded);
    const base: u32 = switch (segment) {
        .cs => regs.cs_desc.base,
        .ds => regs.ds_desc.base,
        .es => regs.es_desc.base,
        .fs => regs.fs_desc.base,
        .gs => regs.gs_desc.base,
        .ss => regs.ss_desc.base,
    };
    return std.math.add(u32, base, address) catch error.InvalidAddress;
}

fn defaultSegment(decoded: raw_decode.DecodedInstruction) raw_decode.SegmentOverride {
    const effective = switch (decoded.operand orelse return .ds) {
        .mem => |address| address,
        .reg => return .ds,
    };
    if (effective.base) |base| {
        return switch (base) {
            .ebp, .esp => .ss,
            else => .ds,
        };
    }
    return .ds;
}

fn validateMxcsrAddress(memory: *const Memory, address: u32, access: highway.MemoryAccess) ExecuteError!void {
    if (!highway.validateRange(memory.base, memory.data.len, address, .bits32, access, true).allowed())
        return error.UnmappedMemory;
}

fn fence() void {
    // The bridge has no guest memory-model fence primitive narrower than this
    // one. A sequentially consistent fence safely implements LFENCE, MFENCE,
    // and SFENCE, at the cost of being stronger than the guest requested.
    var barrier = std.atomic.Value(u8).init(0);
    _ = barrier.swap(0, .seq_cst);
}

pub fn execute(regs: *RegisterFile, memory: *Memory, decoded: raw_decode.DecodedInstruction) ExecuteError!void {
    if (decoded.locked or decoded.repeated or decoded.address_size_override) return error.InvalidInstruction;
    switch (decoded.op) {
        .lfence, .mfence, .sfence => {
            if (decoded.width != .bits32) return error.InvalidInstruction;
            fence();
        },
        .mxcsr_load, .mxcsr_store => {
            if (decoded.width != .bits32) return error.InvalidInstruction;
            const address = try memoryAddress(regs, decoded);
            if (decoded.op == .mxcsr_load) {
                try validateMxcsrAddress(memory, address, .read);
                const value = memory.read32(address);
                if (value & ~modeled_mxcsr_mask != 0) return error.ReservedMxcsrBits;
                regs.fpu.mxcsr = value;
            } else {
                try validateMxcsrAddress(memory, address, .write);
                memory.write32(address, regs.fpu.mxcsr & modeled_mxcsr_mask);
            }
        },
        else => return error.InvalidInstruction,
    }
}

test "MXCSR load and store use checked guest memory and preserve state on invalid data" {
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{ .ebp = 0x1040 };
    var storage = [_]u8{0} ** 128;
    var memory = Memory.fromSlice(&storage);
    memory.base = 0x1000;

    const load = try decoder.decodeInstruction(0x3000, &.{ 0x0F, 0xAE, 0x55, 0xF0 }); // [ebp-0x10]
    try std.testing.expectEqual(decoder.DecodeStatus.executable, load.status);
    memory.write32(0x1030, 0x0000_E1BF);
    try execute(&regs, &memory, load);
    try std.testing.expectEqual(@as(u32, 0x0000_E1BF), regs.fpu.mxcsr);

    const store = try decoder.decodeInstruction(0x3004, &.{ 0x0F, 0xAE, 0x5D, 0xF4 }); // [ebp-0x0C]
    try std.testing.expectEqual(decoder.DecodeStatus.executable, store.status);
    try execute(&regs, &memory, store);
    try std.testing.expectEqual(@as(u32, 0x0000_E1BF), memory.read32(0x1034));

    memory.write32(0x1030, 0x8000_0000);
    try std.testing.expectError(error.ReservedMxcsrBits, execute(&regs, &memory, load));
    try std.testing.expectEqual(@as(u32, 0x0000_E1BF), regs.fpu.mxcsr);
}

test "LFENCE MFENCE and SFENCE decode to ordered supported operations" {
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var storage = [_]u8{0};
    var memory = Memory.fromSlice(&storage);

    const lfence = try decoder.decodeInstruction(0x3100, &.{ 0x0F, 0xAE, 0xE8 });
    try std.testing.expectEqual(decoder.RawOp.lfence, lfence.op);
    try std.testing.expectEqual(decoder.DecodeStatus.executable, lfence.status);
    try execute(&regs, &memory, lfence);

    const mfence = try decoder.decodeInstruction(0x3103, &.{ 0x0F, 0xAE, 0xF0 });
    try std.testing.expectEqual(decoder.RawOp.mfence, mfence.op);
    try std.testing.expectEqual(decoder.DecodeStatus.executable, mfence.status);
    try execute(&regs, &memory, mfence);

    const sfence = try decoder.decodeInstruction(0x3106, &.{ 0x0F, 0xAE, 0xF8 });
    try std.testing.expectEqual(decoder.RawOp.sfence, sfence.op);
    try std.testing.expectEqual(decoder.DecodeStatus.executable, sfence.status);
    try execute(&regs, &memory, sfence);
}
