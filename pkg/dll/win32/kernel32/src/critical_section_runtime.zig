//! Kernel32 CRITICAL_SECTION initialization layout and flag rules.
//!
//! Guest-address validation and the PE32 ABI adapter stay in the shared
//! executor. This module owns the Kernel32 structure initialization contract.

const std = @import("std");

pub const structure_size: usize = 24;
pub const no_debug_info_flag: u32 = 0x0100_0000;

pub const InitializeError = error{
    BufferTooSmall,
    InvalidFlags,
};

pub fn initialize(storage: []u8, spin_count: u32, flags: u32) InitializeError!void {
    if (storage.len < structure_size) return error.BufferTooSmall;
    if (flags & ~no_debug_info_flag != 0) return error.InvalidFlags;

    const section = storage[0..structure_size];
    @memset(section, 0);
    std.mem.writeInt(u32, section[4..8], std.math.maxInt(u32), .little);
    std.mem.writeInt(u32, section[20..24], spin_count, .little);
}
