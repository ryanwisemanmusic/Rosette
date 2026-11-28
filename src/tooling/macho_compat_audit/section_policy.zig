//! Conservative Mach-O section classification for offline compatibility scans.
//!
//! Some historical i386 images give coalesced constant sections instruction
//! attributes even though their section name and contents identify data. Keep
//! those sections out of linear decoding and CFG roots; executable text and
//! stub sections remain governed by their attributes and standard names.

const std = @import("std");

const attr_pure_instructions: u32 = 0x8000_0000;
const attr_some_instructions: u32 = 0x0000_0400;

pub fn isKnownDataSection(name: []const u8) bool {
    return std.mem.eql(u8, name, "__const_coal");
}

pub fn isInstructionSection(name: []const u8, flags: u32) bool {
    if (isKnownDataSection(name)) return false;
    const has_instruction_attributes = flags & (attr_pure_instructions | attr_some_instructions) != 0;
    return has_instruction_attributes or
        std.mem.eql(u8, name, "__text") or
        std.mem.startsWith(u8, name, "__stub") or
        std.mem.eql(u8, name, "__symbol_stub");
}

test "coalesced constants do not become CFG roots from stale instruction attributes" {
    const testing = std.testing;
    try testing.expect(isKnownDataSection("__const_coal"));
    try testing.expect(!isInstructionSection("__const_coal", attr_pure_instructions | attr_some_instructions));
    try testing.expect(isInstructionSection("__text", 0));
    try testing.expect(isInstructionSection("__stub_helper", 0));
    try testing.expect(isInstructionSection("__text", attr_pure_instructions));
}
