//! Initialize the primary PE32 image's static TLS and TEB TLS vector.
//!
//! The executor reserves a flat guest address range.  This loader state keeps
//! the Windows TLS pointers inside that guest range and copies the image's TLS
//! template into a private block before the entry point runs.
const std = @import("std");
const parser = @import("pe_parser.zig");
const Executor = @import("x86_asm").instruction_operations.Executor;

const tls_directory_index: usize = 9;
const tls_directory32_size: u32 = 24;
const page_size: u32 = 0x1000;
const teb_tls_pointer_offset: u32 = 0x2C;
const max_static_tls_bytes: u32 = 16 * 1024 * 1024;
const max_tls_callbacks: u32 = 256;

pub const Layout = struct {
    region_start: u32,
    region_size: u32,
    vector: u32,
    block: ?u32,
    module_index: ?u32,
    template_size: u32,
};

pub const CallbackList = struct {
    array_address: u32,
    count: u16,
};

pub const SetupError = error{
    InvalidTlsDirectory,
    StaticTlsTooLarge,
    StaticTlsIndexOutOfRange,
    GuestAddressOverflow,
    GuestMemoryOutOfRange,
    InvalidTlsVector,
    ModuleTlsCallbacksUnsupported,
    MissingTeb,
};

fn alignUp(value: u32, alignment: u32) SetupError!u32 {
    const sum = std.math.add(u32, value, alignment - 1) catch return error.GuestAddressOverflow;
    return sum & ~(alignment - 1);
}

fn guestBytes(ex: *Executor, address: u32, length: usize) ?[]u8 {
    if (address < ex.mem.base) return null;
    const offset: usize = @intCast(address - ex.mem.base);
    if (offset > ex.mem.data.len or length > ex.mem.data.len - offset) return null;
    return ex.mem.data[offset .. offset + length];
}

fn translateImageVa(image: *const parser.Image, load_base: u32, address: u32, allow_end: bool) SetupError!u32 {
    const preferred_base = std.math.cast(u32, image.image_base) orelse return error.InvalidTlsDirectory;
    const loaded_end = std.math.add(u32, load_base, image.size_of_image) catch return error.GuestAddressOverflow;
    const preferred_end = std.math.add(u32, preferred_base, image.size_of_image) catch return error.GuestAddressOverflow;

    // TLS directory fields are absolute VAs. The PE mapper relocates those
    // fields when an image cannot use its preferred base, so accept either
    // representation and normalize it back to an RVA before validating it.
    const rva = if (address >= load_base and (address < loaded_end or (allow_end and address == loaded_end)))
        address - load_base
    else if (address >= preferred_base and (address < preferred_end or (allow_end and address == preferred_end)))
        address - preferred_base
    else
        return error.InvalidTlsDirectory;

    if (rva > image.size_of_image or (!allow_end and rva == image.size_of_image)) return error.InvalidTlsDirectory;
    return std.math.add(u32, load_base, rva) catch error.GuestAddressOverflow;
}

/// Validate and enumerate a PE32 image's TLS callback array after mapping.
/// Callback addresses must resolve to executable code in this same image;
/// malformed or unterminated arrays are rejected before the loader mutates
/// the process TLS vector.
pub fn moduleCallbacks(ex: *Executor, image: *const parser.Image, load_base: u32) SetupError!?CallbackList {
    const directory = image.dataDirectory(tls_directory_index) orelse return null;
    if (directory.size < tls_directory32_size or directory.virtual_address > image.size_of_image or
        tls_directory32_size > image.size_of_image - directory.virtual_address)
    {
        return error.InvalidTlsDirectory;
    }
    const directory_address = std.math.add(u32, load_base, directory.virtual_address) catch return error.GuestAddressOverflow;
    const directory_bytes = guestBytes(ex, directory_address, tls_directory32_size) orelse return error.GuestMemoryOutOfRange;
    const callbacks_va = std.mem.readInt(u32, directory_bytes[12..16], .little);
    if (callbacks_va == 0) return null;
    const array_address = try translateImageVa(image, load_base, callbacks_va, false);
    var count: u32 = 0;
    while (count < max_tls_callbacks) : (count += 1) {
        const byte_offset = std.math.mul(u32, count, @sizeOf(u32)) catch return error.GuestAddressOverflow;
        const slot = std.math.add(u32, array_address, byte_offset) catch return error.GuestAddressOverflow;
        if (guestBytes(ex, slot, 4) == null) return error.GuestMemoryOutOfRange;
        const callback_va = ex.mem.read32(slot);
        if (callback_va == 0) return .{ .array_address = array_address, .count = @intCast(count) };
        const callback = try translateImageVa(image, load_base, callback_va, false);
        const callback_rva = callback - load_base;
        const section = image.sectionForRva(callback_rva) orelse return error.InvalidTlsDirectory;
        if (!section.isExecutable()) return error.InvalidTlsDirectory;
    }
    return error.InvalidTlsDirectory;
}

/// Install TEB->ThreadLocalStoragePointer and the executable's module-zero TLS
/// block. This currently handles the primary image; DLL static TLS is managed
/// by the module loader separately.
pub fn initialize(ex: *Executor, image: *const parser.Image, load_base: u32) SetupError!Layout {
    const teb = ex.pe32_stack_start;
    if (teb == 0 or ex.pe32_stack_size < page_size) return error.MissingTeb;
    const teb_end = std.math.add(u32, teb, ex.pe32_stack_size) catch return error.GuestAddressOverflow;
    const region_start = try alignUp(teb_end, page_size);
    const vector_size: u32 = page_size;

    var template_start: ?u32 = null;
    var template_size: u32 = 0;
    var block_size: u32 = 0;
    var index_address: ?u32 = null;
    var module_index: ?u32 = null;

    if (image.dataDirectory(tls_directory_index)) |directory| {
        if (directory.size < tls_directory32_size or directory.virtual_address > image.size_of_image or
            tls_directory32_size > image.size_of_image - directory.virtual_address)
        {
            return error.InvalidTlsDirectory;
        }
        const directory_address = std.math.add(u32, load_base, directory.virtual_address) catch return error.GuestAddressOverflow;
        if (guestBytes(ex, directory_address, tls_directory32_size) == null) return error.GuestMemoryOutOfRange;

        const raw_start_va = ex.mem.read32(directory_address);
        const raw_end_va = ex.mem.read32(directory_address + 4);
        const index_va = ex.mem.read32(directory_address + 8);
        const callbacks_va = ex.mem.read32(directory_address + 12);
        const zero_fill = ex.mem.read32(directory_address + 16);
        if (callbacks_va != 0) {
            const callbacks = try translateImageVa(image, load_base, callbacks_va, false);
            if (guestBytes(ex, callbacks, 4) == null or ex.mem.read32(callbacks) != 0) {
                // A nonempty callback list must be invoked before the PE entry
                // point; do not silently pretend it has been initialized.
                return error.InvalidTlsDirectory;
            }
        }

        if (raw_start_va != 0 or raw_end_va != 0) {
            const raw_start = try translateImageVa(image, load_base, raw_start_va, true);
            const raw_end = try translateImageVa(image, load_base, raw_end_va, true);
            if (raw_end < raw_start) return error.InvalidTlsDirectory;
            template_size = raw_end - raw_start;
            template_start = raw_start;
        }
        block_size = std.math.add(u32, template_size, zero_fill) catch return error.InvalidTlsDirectory;
        if (block_size > max_static_tls_bytes) return error.StaticTlsTooLarge;
        // A module with an empty template still receives a valid slot address.
        block_size = @max(block_size, 1);
        if (index_va != 0) {
            index_address = try translateImageVa(image, load_base, index_va, false);
            if (guestBytes(ex, index_address.?, 4) == null) return error.GuestMemoryOutOfRange;
            module_index = 0;
        }
    }

    const block_region_size = if (block_size == 0) 0 else try alignUp(block_size, page_size);
    const region_size = std.math.add(u32, vector_size, block_region_size) catch return error.GuestAddressOverflow;
    const region_end = std.math.add(u32, region_start, region_size) catch return error.GuestAddressOverflow;
    if (guestBytes(ex, region_start, @intCast(region_size)) == null) return error.GuestMemoryOutOfRange;
    if (teb > std.math.maxInt(u32) - teb_tls_pointer_offset) return error.GuestAddressOverflow;
    if (guestBytes(ex, teb + teb_tls_pointer_offset, 4) == null) return error.GuestMemoryOutOfRange;

    @memset(guestBytes(ex, region_start, @intCast(region_size)).?, 0);
    ex.mem.write32(teb + teb_tls_pointer_offset, region_start);

    var block: ?u32 = null;
    if (block_size != 0) {
        const block_address = std.math.add(u32, region_start, vector_size) catch return error.GuestAddressOverflow;
        if (template_size != 0) {
            const source_address = template_start orelse return error.InvalidTlsDirectory;
            const source = guestBytes(ex, source_address, template_size) orelse return error.GuestMemoryOutOfRange;
            const destination = guestBytes(ex, block_address, template_size) orelse return error.GuestMemoryOutOfRange;
            @memcpy(destination, source);
        }
        ex.mem.write32(region_start, block_address);
        if (index_address) |address| ex.mem.write32(address, 0);
        block = block_address;
    }

    ex.pe32_tls_region_start = region_start;
    ex.pe32_tls_region_size = region_end - region_start;
    return .{
        .region_start = region_start,
        .region_size = region_end - region_start,
        .vector = region_start,
        .block = block,
        .module_index = module_index,
        .template_size = template_size,
    };
}

/// Add a DLL's static TLS template to the current thread's existing TLS
/// vector. DLL TLS setup is shared PE loader behavior; Windows API thunks and
/// DLL-specific exports belong in their respective package modules.
pub fn initializeModule(
    ex: *Executor,
    image: *const parser.Image,
    load_base: u32,
    module_index: u32,
) SetupError!?Layout {
    const directory = image.dataDirectory(tls_directory_index) orelse return null;
    if (module_index == 0 or module_index >= page_size / @sizeOf(u32)) {
        return error.StaticTlsIndexOutOfRange;
    }
    if (directory.size < tls_directory32_size or directory.virtual_address > image.size_of_image or
        tls_directory32_size > image.size_of_image - directory.virtual_address)
    {
        return error.InvalidTlsDirectory;
    }

    const vector = ex.pe32_tls_region_start;
    const current_region_size = ex.pe32_tls_region_size;
    if (vector == 0 or current_region_size < page_size) return error.InvalidTlsVector;
    const current_region_end = std.math.add(u32, vector, current_region_size) catch return error.GuestAddressOverflow;
    if (guestBytes(ex, vector, page_size) == null or
        guestBytes(ex, vector, @intCast(current_region_size)) == null)
    {
        return error.GuestMemoryOutOfRange;
    }

    const directory_address = std.math.add(u32, load_base, directory.virtual_address) catch return error.GuestAddressOverflow;
    const directory_bytes = guestBytes(ex, directory_address, tls_directory32_size) orelse return error.GuestMemoryOutOfRange;
    const raw_start_va = std.mem.readInt(u32, directory_bytes[0..4], .little);
    const raw_end_va = std.mem.readInt(u32, directory_bytes[4..8], .little);
    const index_va = std.mem.readInt(u32, directory_bytes[8..12], .little);
    const zero_fill = std.mem.readInt(u32, directory_bytes[16..20], .little);

    if (index_va == 0) return error.InvalidTlsDirectory;
    const index_address = try translateImageVa(image, load_base, index_va, false);
    if (guestBytes(ex, index_address, 4) == null) return error.GuestMemoryOutOfRange;

    _ = try moduleCallbacks(ex, image, load_base);

    var template_start: ?u32 = null;
    var template_size: u32 = 0;
    if (raw_start_va != 0 or raw_end_va != 0) {
        const raw_start = try translateImageVa(image, load_base, raw_start_va, true);
        const raw_end = try translateImageVa(image, load_base, raw_end_va, true);
        if (raw_end < raw_start) return error.InvalidTlsDirectory;
        template_size = raw_end - raw_start;
        template_start = raw_start;
    }
    const unaligned_block_size = std.math.add(u32, template_size, zero_fill) catch return error.InvalidTlsDirectory;
    if (unaligned_block_size > max_static_tls_bytes) return error.StaticTlsTooLarge;
    const block_size = @max(unaligned_block_size, 1);
    const block_region_size = try alignUp(block_size, page_size);
    const block_address = try alignUp(current_region_end, page_size);
    const block_end = std.math.add(u32, block_address, block_region_size) catch return error.GuestAddressOverflow;
    const new_region_size = block_end - vector;
    if (guestBytes(ex, block_address, @intCast(block_region_size)) == null) return error.GuestMemoryOutOfRange;

    const vector_slot_offset = std.math.mul(u32, module_index, @sizeOf(u32)) catch return error.GuestAddressOverflow;
    const vector_slot = std.math.add(u32, vector, vector_slot_offset) catch return error.GuestAddressOverflow;
    if (vector_slot_offset > page_size - @sizeOf(u32) or guestBytes(ex, vector_slot, 4) == null) {
        return error.InvalidTlsVector;
    }
    const template_source = if (template_size == 0) null else blk: {
        const source_address = template_start orelse return error.InvalidTlsDirectory;
        break :blk guestBytes(ex, source_address, @intCast(template_size)) orelse return error.GuestMemoryOutOfRange;
    };
    const destination = guestBytes(ex, block_address, @intCast(block_region_size)) orelse return error.GuestMemoryOutOfRange;
    if (template_source) |source| {
        const source_start: u64 = template_start.?;
        const source_end = source_start + source.len;
        const destination_start: u64 = block_address;
        const destination_end = destination_start + template_size;
        if (source_start < destination_end and destination_start < source_end) return error.InvalidTlsDirectory;
    }

    // All fallible address, vector, and template checks are complete before
    // any guest state is changed.
    @memset(destination, 0);
    if (template_source) |source| @memcpy(destination[0..source.len], source);
    ex.mem.write32(vector_slot, block_address);
    ex.mem.write32(index_address, module_index);
    ex.pe32_tls_region_size = new_region_size;

    return .{
        .region_start = vector,
        .region_size = new_region_size,
        .vector = vector,
        .block = block_address,
        .module_index = module_index,
        .template_size = template_size,
    };
}
