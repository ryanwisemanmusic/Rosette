//! Classic 32-bit Mach-O local relocation support.
//!
//! Older i386 images may have no dyld rebase bytecode and instead describe
//! absolute image pointers through LC_DYSYMTAB's local relocation table.

const std = @import("std");
const loader = @import("loader.zig");

const r_abs: u32 = 0;
const r_scattered: u32 = 0x8000_0000;
const generic_reloc_vanilla: u32 = 0;
const generic_reloc_pb_la_ptr: u32 = 3;
const pointer_length: u32 = 2;

/// Apply the supported classic local relocations to an already mapped image.
/// Returns the number of pointers whose stored value received the image slide.
pub fn applyLocal(
    image: loader.Image,
    slide: u32,
    guest_base: u32,
    guest_memory: []u8,
) !u32 {
    if (slide == 0 or image.local_relocations.count == 0) return 0;
    if (image.dyld.rebase_size != 0) return error.ClassicAndDyldRebasesBothPresent;
    if (image.segments.len == 0) return error.RelocationsWithoutSegments;

    const table_size = std.math.mul(u32, image.local_relocations.count, 8) catch return error.MalformedRelocationTable;
    const records = image.fileRange(image.local_relocations.offset, table_size) orelse return error.TruncatedRelocationTable;
    const relocation_base = std.math.add(u32, image.segments[0].vmaddr, slide) catch return error.RelocationBaseOverflow;
    var applied: u32 = 0;

    for (0..image.local_relocations.count) |index| {
        const offset: usize = index * 8;
        const address_word = std.mem.readInt(u32, records[offset..][0..4], .little);
        const metadata = std.mem.readInt(u32, records[offset + 4 ..][0..4], .little);
        const is_scattered = address_word & r_scattered != 0;

        var address_offset: u32 = undefined;
        var relocation_type: u32 = undefined;
        var length: u32 = undefined;
        var symbol_number: u32 = r_abs;
        var is_external = false;

        if (is_scattered) {
            address_offset = address_word & 0x00ff_ffff;
            relocation_type = (address_word >> 24) & 0x0f;
            length = (address_word >> 28) & 0x03;
        } else {
            address_offset = address_word;
            symbol_number = metadata & 0x00ff_ffff;
            length = (metadata >> 25) & 0x03;
            is_external = (metadata & (1 << 27)) != 0;
            relocation_type = metadata >> 28;
        }

        // Absolute symbols need no rebasing. A scattered prebound lazy pointer
        // is restored later by symbol binding, so it is also left untouched.
        if (!is_scattered and symbol_number == r_abs) continue;
        if (is_scattered and relocation_type == generic_reloc_pb_la_ptr) continue;
        if (is_external) return error.ExternalRecordInLocalRelocations;
        if (length != pointer_length) return error.UnsupportedLocalRelocationWidth;
        if (relocation_type != generic_reloc_vanilla) return error.UnsupportedLocalRelocationType;

        const address = std.math.add(u32, relocation_base, address_offset) catch return error.RelocationAddressOverflow;
        if (!imageContainsMappedWord(image, slide, address)) return error.RelocationOutsideImage;
        if (address < guest_base) return error.RelocationOutsideGuestMemory;
        const memory_offset: usize = @intCast(address - guest_base);
        if (memory_offset > guest_memory.len or guest_memory.len - memory_offset < 4) return error.RelocationOutsideGuestMemory;

        const value = std.mem.readInt(u32, guest_memory[memory_offset..][0..4], .little);
        const rebased = std.math.add(u32, value, slide) catch return error.RebasedPointerOverflow;
        std.mem.writeInt(u32, guest_memory[memory_offset..][0..4], rebased, .little);
        applied = std.math.add(u32, applied, 1) catch return error.RelocationCountOverflow;
    }

    return applied;
}

fn imageContainsMappedWord(image: loader.Image, slide: u32, address: u32) bool {
    for (image.segments) |segment| {
        const start = std.math.add(u32, segment.vmaddr, slide) catch continue;
        const end = std.math.add(u32, start, segment.vmsize) catch continue;
        if (address >= start and address <= end and end - address >= 4) return true;
    }
    return false;
}
