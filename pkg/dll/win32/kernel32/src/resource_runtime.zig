//! Read-only access to resources in the mapped PE image.
//!
//! Kernel32 resource handles remain guest addresses: FindResource returns the
//! address of the image's IMAGE_RESOURCE_DATA_ENTRY, while LoadResource and
//! LockResource return the validated guest address of its bytes.

const std = @import("std");

pub const Key = union(enum) {
    id: u16,
    utf16: []const u16,
};

pub const Resource = struct {
    entry_rva: u32,
    data_rva: u32,
    size: u32,
};

const Directory = struct {
    rva: u32,
    size: u32,
};

fn rangeValid(bytes: []const u8, offset: usize, length: usize) bool {
    return offset <= bytes.len and length <= bytes.len - offset;
}

fn readU16(bytes: []const u8, offset: usize) ?u16 {
    if (!rangeValid(bytes, offset, 2)) return null;
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn readU32(bytes: []const u8, offset: usize) ?u32 {
    if (!rangeValid(bytes, offset, 4)) return null;
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn resourceDirectory(bytes: []const u8) ?Directory {
    if (bytes.len < 0x40 or readU16(bytes, 0) != 0x5a4d) return null;
    const pe_offset: usize = readU32(bytes, 0x3c) orelse return null;
    if (!rangeValid(bytes, pe_offset, 24) or readU32(bytes, pe_offset) != 0x0000_4550) return null;

    const optional_size: usize = readU16(bytes, pe_offset + 20) orelse return null;
    const optional_offset = pe_offset + 24;
    if (!rangeValid(bytes, optional_offset, optional_size) or optional_size < 2) return null;
    const magic = readU16(bytes, optional_offset) orelse return null;
    const directory_count_offset: usize = switch (magic) {
        0x10b => 92,
        0x20b => 108,
        else => return null,
    };
    const directories_offset: usize = if (magic == 0x10b) 96 else 112;
    if (optional_size < directories_offset or optional_size < directory_count_offset + 4) return null;
    const directory_count = readU32(bytes, optional_offset + directory_count_offset) orelse return null;
    if (directory_count <= 2 or optional_size < directories_offset + 3 * 8) return null;
    const resource_rva = readU32(bytes, optional_offset + directories_offset + 2 * 8) orelse return null;
    const resource_size = readU32(bytes, optional_offset + directories_offset + 2 * 8 + 4) orelse return null;
    if (resource_rva == 0 or resource_size < 16 or !rangeValid(bytes, resource_rva, resource_size)) return null;
    return .{ .rva = resource_rva, .size = resource_size };
}

fn keyMatches(bytes: []const u8, root_rva: usize, raw_name: u32, key: Key) bool {
    if ((raw_name & 0x8000_0000) == 0) {
        return switch (key) {
            .id => |id| raw_name & 0xffff == id,
            .utf16 => false,
        };
    }
    const name_offset = root_rva + @as(usize, @intCast(raw_name & 0x7fff_ffff));
    const name_length: usize = readU16(bytes, name_offset) orelse return false;
    const byte_length = std.math.mul(usize, name_length, 2) catch return false;
    if (!rangeValid(bytes, name_offset + 2, byte_length)) return false;
    return switch (key) {
        .id => false,
        .utf16 => |wanted| blk: {
            if (wanted.len != name_length) break :blk false;
            for (wanted, 0..) |unit, index| {
                if (readU16(bytes, name_offset + 2 + index * 2) != unit) break :blk false;
            }
            break :blk true;
        },
    };
}

const DirectoryEntry = struct {
    child: u32,
};

fn findEntry(bytes: []const u8, root_rva: usize, directory_offset: u32, key: Key) ?DirectoryEntry {
    const directory = root_rva + @as(usize, @intCast(directory_offset));
    if (!rangeValid(bytes, directory, 16)) return null;
    const named: usize = readU16(bytes, directory + 12) orelse return null;
    const ids: usize = readU16(bytes, directory + 14) orelse return null;
    const count = std.math.add(usize, named, ids) catch return null;
    if (count > 0x10000 or !rangeValid(bytes, directory + 16, count * 8)) return null;
    for (0..count) |index| {
        const entry = directory + 16 + index * 8;
        const raw_name = readU32(bytes, entry) orelse return null;
        if (keyMatches(bytes, root_rva, raw_name, key)) {
            return .{ .child = readU32(bytes, entry + 4) orelse return null };
        }
    }
    return null;
}

fn dataAt(bytes: []const u8, directory: Directory, entry_offset: u32) ?Resource {
    const entry_rva = std.math.add(u32, directory.rva, entry_offset) catch return null;
    const entry: usize = entry_rva;
    if (!rangeValid(bytes, entry, 16)) return null;
    const data_rva = readU32(bytes, entry) orelse return null;
    const data_size = readU32(bytes, entry + 4) orelse return null;
    if (!rangeValid(bytes, data_rva, data_size)) return null;
    return .{ .entry_rva = entry_rva, .data_rva = data_rva, .size = data_size };
}

fn firstData(bytes: []const u8, directory: Directory, child: u32, depth: u8) ?Resource {
    if (depth > 4) return null;
    if ((child & 0x8000_0000) == 0) return dataAt(bytes, directory, child);
    const node: usize = @as(usize, directory.rva) + @as(usize, @intCast(child & 0x7fff_ffff));
    if (!rangeValid(bytes, node, 16)) return null;
    const named: usize = readU16(bytes, node + 12) orelse return null;
    const ids: usize = readU16(bytes, node + 14) orelse return null;
    const count = std.math.add(usize, named, ids) catch return null;
    if (count > 0x10000 or !rangeValid(bytes, node + 16, count * 8)) return null;
    for (0..count) |index| {
        const entry = node + 16 + index * 8;
        const next = readU32(bytes, entry + 4) orelse return null;
        if (firstData(bytes, directory, next, depth + 1)) |resource| return resource;
    }
    return null;
}

fn containsResourceData(bytes: []const u8, directory: Directory, child: u32, target_rva: u32, depth: u8) bool {
    if (depth > 4) return false;
    if ((child & 0x8000_0000) == 0) {
        const resource = dataAt(bytes, directory, child) orelse return false;
        return resource.data_rva == target_rva;
    }
    const node: usize = @as(usize, directory.rva) + @as(usize, @intCast(child & 0x7fff_ffff));
    if (!rangeValid(bytes, node, 16)) return false;
    const named: usize = readU16(bytes, node + 12) orelse return false;
    const ids: usize = readU16(bytes, node + 14) orelse return false;
    const count = std.math.add(usize, named, ids) catch return false;
    if (count > 0x10000 or !rangeValid(bytes, node + 16, count * 8)) return false;
    for (0..count) |index| {
        const next = readU32(bytes, node + 16 + index * 8 + 4) orelse return false;
        if (containsResourceData(bytes, directory, next, target_rva, depth + 1)) return true;
    }
    return false;
}

pub fn containsDataPointer(bytes: []const u8, pointer_offset: u64) bool {
    if (pointer_offset > std.math.maxInt(u32)) return false;
    const directory = resourceDirectory(bytes) orelse return false;
    const root: usize = directory.rva;
    const named: usize = readU16(bytes, root + 12) orelse return false;
    const ids: usize = readU16(bytes, root + 14) orelse return false;
    const count = std.math.add(usize, named, ids) catch return false;
    if (count > 0x10000 or !rangeValid(bytes, root + 16, count * 8)) return false;
    for (0..count) |index| {
        const child = readU32(bytes, root + 16 + index * 8 + 4) orelse return false;
        if (containsResourceData(bytes, directory, child, @intCast(pointer_offset), 0)) return true;
    }
    return false;
}

pub fn find(bytes: []const u8, resource_name: Key, resource_type: Key, language: ?u16) ?Resource {
    const directory = resourceDirectory(bytes) orelse return null;
    const root: usize = directory.rva;
    const type_entry = findEntry(bytes, root, 0, resource_type) orelse return null;
    if ((type_entry.child & 0x8000_0000) == 0) return null;
    const name_directory_offset = type_entry.child & 0x7fff_ffff;
    const name_entry = findEntry(bytes, root, name_directory_offset, resource_name) orelse return null;

    if (language) |lang| {
        if ((name_entry.child & 0x8000_0000) == 0) return dataAt(bytes, directory, name_entry.child);
        const language_entry = findEntry(bytes, root, name_entry.child & 0x7fff_ffff, .{ .id = lang }) orelse return null;
        return firstData(bytes, directory, language_entry.child, 0);
    }
    return firstData(bytes, directory, name_entry.child, 0);
}

pub fn fromHandle(bytes: []const u8, handle_offset: u64) ?Resource {
    const directory = resourceDirectory(bytes) orelse return null;
    if (handle_offset > std.math.maxInt(usize)) return null;
    const offset: usize = @intCast(handle_offset);
    const directory_end = std.math.add(usize, directory.rva, directory.size) catch return null;
    if (offset < directory.rva or offset > directory_end or 16 > directory_end - offset) return null;
    if (!rangeValid(bytes, offset, 16)) return null;
    const data_rva = readU32(bytes, offset) orelse return null;
    const size = readU32(bytes, offset + 4) orelse return null;
    if (!rangeValid(bytes, data_rva, size)) return null;
    return .{ .entry_rva = @intCast(offset), .data_rva = data_rva, .size = size };
}

fn readWideKey(comptime api: type, state: anytype, pointer: u64, storage: *[4096]u16) ?Key {
    if (pointer == 0) return null;
    if (pointer <= 0xffff) return .{ .id = @truncate(pointer) };
    for (0..storage.len) |index| {
        const unit = api._guestWideUnit(state, pointer, index) orelse return null;
        if (unit == 0) return .{ .utf16 = storage[0..index] };
        storage[index] = unit;
    }
    return null;
}

fn readAnsiKey(comptime api: type, state: anytype, pointer: u64, storage: *[4096]u16) ?Key {
    if (pointer == 0) return null;
    if (pointer <= 0xffff) return .{ .id = @truncate(pointer) };
    const string = api._guestCString(state, pointer) orelse return null;
    if (string.len > storage.len) return null;
    for (string, 0..) |byte, index| storage[index] = byte;
    return .{ .utf16 = storage[0..string.len] };
}

pub fn handle(comptime api: type, state: anytype, name: []const u8, direct_return_rip: ?u64) bool {
    const is_find = std.mem.eql(u8, name, "FindResourceW") or std.mem.eql(u8, name, "FindResourceA") or
        std.mem.eql(u8, name, "FindResourceExW") or std.mem.eql(u8, name, "FindResourceExA");
    const is_load = std.mem.eql(u8, name, "LoadResource");
    const is_lock = std.mem.eql(u8, name, "LockResource");
    const is_size = std.mem.eql(u8, name, "SizeofResource");
    const is_free = std.mem.eql(u8, name, "FreeResource");
    if (!is_find and !is_load and !is_lock and !is_size and !is_free) return false;

    const regs = api._guestStateField(state, "regs");
    const last_error = api._guestStateField(state, "windows_last_error");
    const module = if (is_lock or is_free) state.image_low else api._arg(state, 0, direct_return_rip);
    const image_size_u64 = if (state.image_high >= state.image_low) state.image_high - state.image_low else 0;
    const image_size: usize = if (image_size_u64 <= std.math.maxInt(usize)) @intCast(image_size_u64) else 0;
    const image = if ((module == 0 or module == state.image_low) and image_size != 0)
        state.guestMemoryConst(state.image_low, image_size)
    else
        null;

    if (is_find) {
        const extended = std.mem.startsWith(u8, name, "FindResourceEx");
        const wide = std.mem.endsWith(u8, name, "W");
        const name_arg: usize = if (extended) 2 else 1;
        const type_arg: usize = if (extended) 1 else 2;
        const name_pointer = api._arg(state, name_arg, direct_return_rip);
        const type_pointer = api._arg(state, type_arg, direct_return_rip);
        var name_storage: [4096]u16 = undefined;
        var type_storage: [4096]u16 = undefined;
        const resource_name = if (wide)
            readWideKey(api, state, name_pointer, &name_storage)
        else
            readAnsiKey(api, state, name_pointer, &name_storage);
        const resource_type = if (wide)
            readWideKey(api, state, type_pointer, &type_storage)
        else
            readAnsiKey(api, state, type_pointer, &type_storage);
        var language: ?u16 = null;
        if (extended) language = @truncate(api._arg(state, 3, direct_return_rip));

        if (image) |bytes| {
            if (resource_name) |key_name| {
                if (resource_type) |key_type| {
                    if (find(bytes, key_name, key_type, language)) |resource| {
                        regs.*.rax = state.image_low + resource.entry_rva;
                        last_error.* = 0;
                        api._finish(state, direct_return_rip);
                        return true;
                    }
                }
            }
        }
        regs.*.rax = 0;
        last_error.* = if (image == null) 6 else if (resource_type == null) 1813 else if (resource_name == null) 1814 else if (language != null) 1815 else 1814;
        api._finish(state, direct_return_rip);
        return true;
    }

    if (is_free) {
        // FreeResource is a successful no-op for the 32-bit Windows resource
        // model and retained for old applications.
        regs.*.rax = 1;
        last_error.* = 0;
        api._finish(state, direct_return_rip);
        return true;
    }

    if (is_lock) {
        const pointer = api._arg(state, 0, direct_return_rip);
        if (image != null and pointer >= state.image_low and
            containsDataPointer(image.?, pointer - state.image_low))
        {
            regs.*.rax = pointer;
            last_error.* = 0;
        } else {
            regs.*.rax = 0;
            last_error.* = 1812; // ERROR_RESOURCE_DATA_NOT_FOUND
        }
        api._finish(state, direct_return_rip);
        return true;
    }

    if (image) |bytes| {
        const resource_handle = api._arg(state, 1, direct_return_rip);
        if (resource_handle >= state.image_low) {
            if (fromHandle(bytes, resource_handle - state.image_low)) |resource| {
                if (is_size) {
                    regs.*.rax = resource.size;
                    last_error.* = 0;
                } else {
                    regs.*.rax = state.image_low + resource.data_rva;
                    if (is_load) last_error.* = 0;
                }
                api._finish(state, direct_return_rip);
                return true;
            }
        }
    }
    regs.*.rax = 0;
    last_error.* = if (image == null) 6 else 1812; // ERROR_INVALID_HANDLE / RESOURCE_DATA_NOT_FOUND
    api._finish(state, direct_return_rip);
    return true;
}

test "mapped PE resource lookup handles named and ordinal keys" {
    // A compact PE32+ image with one named type/name and one language entry.
    var image = [_]u8{0} ** 0x300;
    std.mem.writeInt(u16, image[0..2], 0x5a4d, .little);
    std.mem.writeInt(u32, image[0x3c..][0..4], 0x80, .little);
    std.mem.writeInt(u32, image[0x80..][0..4], 0x0000_4550, .little);
    std.mem.writeInt(u16, image[0x80 + 20 ..][0..2], 0xf0, .little);
    const opt = 0x80 + 24;
    std.mem.writeInt(u16, image[opt..][0..2], 0x20b, .little);
    std.mem.writeInt(u32, image[opt + 108 ..][0..4], 16, .little);
    std.mem.writeInt(u32, image[opt + 112 + 16 ..][0..4], 0x200, .little);
    std.mem.writeInt(u32, image[opt + 112 + 20 ..][0..4], 0x100, .little);

    // Root type directory: named type "XML" -> name directory at +0x20.
    std.mem.writeInt(u16, image[0x20c..][0..2], 1, .little);
    std.mem.writeInt(u32, image[0x210..][0..4], 0x8000_0040, .little);
    std.mem.writeInt(u32, image[0x214..][0..4], 0x8000_0020, .little);
    // Name directory: "Schema" -> language directory at +0x70.
    std.mem.writeInt(u16, image[0x22c..][0..2], 1, .little);
    std.mem.writeInt(u32, image[0x230..][0..4], 0x8000_0050, .little);
    std.mem.writeInt(u32, image[0x234..][0..4], 0x8000_0070, .little);
    // Language directory: 0x409 -> data entry at +0x90.
    std.mem.writeInt(u16, image[0x27e..][0..2], 1, .little);
    std.mem.writeInt(u32, image[0x280..][0..4], 0x409, .little);
    std.mem.writeInt(u32, image[0x284..][0..4], 0x90, .little);
    std.mem.writeInt(u32, image[0x290..][0..4], 0x2a0, .little);
    std.mem.writeInt(u32, image[0x294..][0..4], 4, .little);

    // Resource names live relative to the resource directory root.
    std.mem.writeInt(u16, image[0x240..][0..2], 3, .little);
    @memcpy(image[0x242..0x248], &[_]u8{ 'X', 0, 'M', 0, 'L', 0 });
    std.mem.writeInt(u16, image[0x250..][0..2], 6, .little);
    @memcpy(image[0x252..0x25e], &[_]u8{ 'S', 0, 'c', 0, 'h', 0, 'e', 0, 'm', 0, 'a', 0 });
    @memcpy(image[0x2a0..0x2a4], "data");

    const found = find(&image, .{ .utf16 = &[_]u16{ 'S', 'c', 'h', 'e', 'm', 'a' } }, .{ .utf16 = &[_]u16{ 'X', 'M', 'L' } }, 0x409).?;
    try std.testing.expectEqual(@as(u32, 0x290), found.entry_rva);
    try std.testing.expectEqual(@as(u32, 0x2a0), found.data_rva);
    try std.testing.expectEqual(@as(u32, 4), found.size);
    try std.testing.expectEqual(found, fromHandle(&image, found.entry_rva).?);
    try std.testing.expect(containsDataPointer(&image, found.data_rva));
    try std.testing.expect(find(&image, .{ .utf16 = &[_]u16{ 'S', 'c', 'h', 'e', 'm', 'a' } }, .{ .id = 10 }, 0x409) == null);
}
