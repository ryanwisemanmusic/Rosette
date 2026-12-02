//! Backend-neutral D3D12 constant-buffer-view descriptions.
//!
//! A CBV stores a guest GPU virtual address, never a host pointer. A selected
//! renderer must resolve it through the D3D12 resource map before binding it.

const std = @import("std");

pub const description_bytes: usize = 16;
pub const guest_record_bytes: usize = 32;
pub const placement_alignment: u64 = 256;
pub const maximum_size: u32 = 64 * 1024;

pub const Description = struct {
    buffer_location: u64,
    size_in_bytes: u32,
    null_descriptor: bool,
};

pub const Error = error{ Truncated, InvalidAddress, InvalidSize, InvalidRecord };

pub fn decodeDescription(bytes: []const u8) Error!Description {
    if (bytes.len < description_bytes) return error.Truncated;
    const buffer_location = std.mem.readInt(u64, bytes[0..8], .little);
    const size_in_bytes = std.mem.readInt(u32, bytes[8..12], .little);
    // DirectX specifies SizeInBytes=0 as an unbound/null CBV. In that case
    // BufferLocation is ignored and may be zero; canonicalize it to zero.
    if (size_in_bytes == 0) return .{ .buffer_location = 0, .size_in_bytes = 0, .null_descriptor = true };
    if (buffer_location == 0 or buffer_location % placement_alignment != 0) return error.InvalidAddress;
    if (size_in_bytes > maximum_size or size_in_bytes % placement_alignment != 0) return error.InvalidSize;
    return .{ .buffer_location = buffer_location, .size_in_bytes = size_in_bytes, .null_descriptor = false };
}

/// A view record contains the guest GPU address and its byte range. It does
/// not imply that the address is currently mapped to a native GPU resource.
pub fn encode(description: Description) [guest_record_bytes]u8 {
    var bytes = [_]u8{0} ** guest_record_bytes;
    std.mem.writeInt(u32, bytes[0..4], (@as(u32, 1) << 3) | if (description.null_descriptor) (@as(u32, 1) << 31) else 0, .little); // kind 0: CBV, version 1.
    std.mem.writeInt(u64, bytes[4..12], description.buffer_location, .little);
    std.mem.writeInt(u32, bytes[12..16], description.size_in_bytes, .little);
    return bytes;
}

pub fn decodeGuestRecord(bytes: []const u8) Error!Description {
    if (bytes.len < guest_record_bytes) return error.Truncated;
    const header = std.mem.readInt(u32, bytes[0..4], .little);
    if ((header & 0x7) != 0 or ((header >> 3) & 0x3) != 1 or (header & 0x7FFF_FFE0) != 0) return error.InvalidRecord;
    const description = try decodeDescription(bytes[4..20]);
    if (description.null_descriptor != ((header >> 31) != 0)) return error.InvalidRecord;
    return description;
}

test "D3D12 CBV ABI enforces guest address and size alignment" {
    var raw = [_]u8{0} ** description_bytes;
    std.mem.writeInt(u64, raw[0..8], 0x1_0000_0100, .little);
    std.mem.writeInt(u32, raw[8..12], 0x100, .little);
    const description = try decodeDescription(&raw);
    const decoded = try decodeGuestRecord(&encode(description));
    try std.testing.expectEqual(description.buffer_location, decoded.buffer_location);
    try std.testing.expectEqual(description.size_in_bytes, decoded.size_in_bytes);

    @memset(&raw, 0);
    const null_description = try decodeDescription(&raw);
    try std.testing.expect(null_description.null_descriptor);
    const null_record = try decodeGuestRecord(&encode(null_description));
    try std.testing.expect(null_record.null_descriptor);

    std.mem.writeInt(u64, raw[0..8], 0x1_0000_0101, .little);
    std.mem.writeInt(u32, raw[8..12], 0x100, .little);
    try std.testing.expectError(error.InvalidAddress, decodeDescription(&raw));
    std.mem.writeInt(u64, raw[0..8], 0x1_0000_0100, .little);
    std.mem.writeInt(u32, raw[8..12], 0x101, .little);
    try std.testing.expectError(error.InvalidSize, decodeDescription(&raw));
}
