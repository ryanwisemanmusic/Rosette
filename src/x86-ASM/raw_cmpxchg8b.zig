//! CMPXCHG8B execution for the raw i386 guest bridge.
//!
//! The guest is retired one instruction at a time, so this checked
//! read/compare/write sequence is indivisible to other guest instructions in
//! the current single-threaded bridge. LOCK ordering remains explicit in the
//! shared transaction metadata for tracing and future parallel execution.

const raw_decode = @import("raw_decoder.zig");
const reg_map = @import("register_mapping.zig");
const highway = @import("isa_highway");

pub const ExecuteError = error{
    InvalidInstruction,
    InvalidPrefix,
    UnmappedMemory,
    AtomicAccessRejected,
};

pub fn execute(
    regs: *reg_map.RegisterFile,
    memory: *reg_map.Memory,
    address: u32,
    decoded: raw_decode.DecodedInstruction,
) ExecuteError!void {
    if (decoded.op != .cmpxchg8b) return error.InvalidInstruction;
    if (decoded.repeated or decoded.width != .bits64) return error.InvalidPrefix;
    if (decoded.operand == null or decoded.operand.? != .mem) return error.InvalidInstruction;

    const atomic = highway.validateAtomic(address, .bits64, decoded.locked);
    if (!atomic.allowed()) return error.AtomicAccessRejected;
    const access: highway.MemoryAccess = if (decoded.locked)
        .atomic_read_modify_write
    else
        .write;
    const range = highway.validateRange(memory.base, memory.data.len, address, .bits64, access, true);
    if (!range.allowed()) return error.UnmappedMemory;

    const old_low = memory.read32(address);
    const old_high = memory.read32(address +% 4);
    const old_value = (@as(u64, old_high) << 32) | old_low;
    const expected = (@as(u64, regs.edx) << 32) | regs.eax;
    const desired = (@as(u64, regs.ecx) << 32) | regs.ebx;
    var transaction = highway.beginAtomic(address, .bits64, .sequential, decoded.locked, old_value);

    if (old_value == expected) {
        memory.write32(address, regs.ebx);
        memory.write32(address +% 4, regs.ecx);
        if (decoded.locked) highway.commitAtomic(&transaction, desired);
        regs.flags.zf = 1;
    } else {
        regs.eax = old_low;
        regs.edx = old_high;
        regs.flags.zf = 0;
    }
}
