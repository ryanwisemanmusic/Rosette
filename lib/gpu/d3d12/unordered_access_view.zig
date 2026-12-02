//! Backend-neutral D3D12 unordered-access-view descriptions.
//!
//! This module preserves UAV descriptor fields needed by a host descriptor
//! writer. It does not create a Vulkan or Metal descriptor or bind a resource.

const std = @import("std");
const dxgi_format = @import("dxgi_format.zig");

pub const description_bytes: usize = 40;
pub const guest_record_bytes: usize = 32;
pub const max_encoded_format: u32 = (1 << 9) - 1;

pub const Dimension = enum(u32) {
    buffer = 1,
    texture_1d = 2,
    texture_1d_array = 3,
    texture_2d = 4,
    texture_2d_array = 5,
    texture_3d = 8,
};

pub const Description = struct {
    format: u32,
    dimension: Dimension,
    buffer_flags: u32,
    payload: [24]u8,
};

pub const GuestRecord = struct {
    format: u16,
    dimension: Dimension,
    buffer_flags: u3,
    null_resource: bool,
    payload: [24]u8,
};

pub const Error = error{
    Truncated,
    UnsupportedFormat,
    InvalidDimension,
    InvalidBufferFlags,
    InvalidBufferDescription,
    InvalidRecord,
};

/// Decode the public D3D12_UNORDERED_ACCESS_VIEW_DESC x64 layout.
/// Buffer UAV flags occupy bytes 32..36; the descriptor union's first 24
/// bytes are retained in the 32-byte Rosette record.
pub fn decodeDescription(bytes: []const u8, has_counter_resource: bool) Error!Description {
    if (bytes.len < description_bytes) return error.Truncated;
    const format = readU32(bytes, 0);
    if (format > max_encoded_format) return error.UnsupportedFormat;
    const dimension = std.enums.fromInt(Dimension, readU32(bytes, 4)) orelse return error.InvalidDimension;
    const flags = if (dimension == .buffer) readU32(bytes, 32) else 0;
    switch (dimension) {
        .buffer => {
            if ((flags & ~@as(u32, 7)) != 0 or (flags & 6) == 6) return error.InvalidBufferFlags;
            const structure_stride = readU32(bytes, 20);
            const counter_offset = std.mem.readInt(u64, bytes[24..32], .little);
            if (counter_offset != 0 and !has_counter_resource) return error.InvalidBufferDescription;
            if ((flags & 1) != 0) {
                if (format != dxgi_format.Dxgi.r32_typeless or structure_stride != 0) return error.InvalidBufferDescription;
            } else if (format == dxgi_format.Dxgi.unknown) {
                if (structure_stride == 0) return error.InvalidBufferDescription;
            } else if (dxgi_format.map(format).classification == .unsupported) {
                return error.UnsupportedFormat;
            }
            if ((flags & 6) != 0 and !has_counter_resource) return error.InvalidBufferDescription;
        },
        .texture_1d, .texture_1d_array, .texture_2d, .texture_2d_array, .texture_3d => {
            if (format == dxgi_format.Dxgi.unknown or dxgi_format.map(format).classification == .unsupported) return error.UnsupportedFormat;
        },
    }

    return .{
        .format = format,
        .dimension = dimension,
        .buffer_flags = flags,
        .payload = bytes[8..32].*,
    };
}

/// Encode a null UAV. Resource-null UAVs read as zero and discard writes; the
/// descriptor's resource-independent type, format, flags, and view union are
/// retained so a backend can construct the matching null binding.
pub fn encodeNullResource(description: Description) [guest_record_bytes]u8 {
    return encode(description, true);
}

/// Encode a resource-backed UAV. Resource identity is tracked separately by
/// the descriptor heap sidecar, just as it is for SRV and RTV descriptors.
pub fn encodeResource(description: Description) [guest_record_bytes]u8 {
    return encode(description, false);
}

fn encode(description: Description, null_resource: bool) [guest_record_bytes]u8 {
    var bytes = [_]u8{0} ** guest_record_bytes;
    const header = @as(u32, 2) | // resource view kind: UAV
        (@as(u32, 1) << 3) | // record version
        (description.format << 5) |
        (@intFromEnum(description.dimension) << 14) |
        (description.buffer_flags << 18) |
        (if (null_resource) (@as(u32, 1) << 31) else 0);
    std.mem.writeInt(u32, bytes[0..4], header, .little);
    @memcpy(bytes[4..28], &description.payload);
    return bytes;
}

pub fn decodeGuestRecord(bytes: []const u8) Error!GuestRecord {
    if (bytes.len < guest_record_bytes) return error.Truncated;
    const header = readU32(bytes, 0);
    if ((header & 0x7) != 2 or ((header >> 3) & 0x3) != 1) return error.InvalidRecord;
    const dimension = std.enums.fromInt(Dimension, (header >> 14) & 0xF) orelse return error.InvalidDimension;
    const flags: u3 = @truncate((header >> 18) & 0x7);
    if (dimension != .buffer and flags != 0) return error.InvalidBufferFlags;
    return .{
        .format = @intCast((header >> 5) & max_encoded_format),
        .dimension = dimension,
        .buffer_flags = flags,
        .null_resource = (header >> 31) != 0,
        .payload = bytes[4..28].*,
    };
}

fn readU32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

test "D3D12 UAV ABI round-trips the observed typed null Texture1D view" {
    var raw = [_]u8{0} ** description_bytes;
    std.mem.writeInt(u32, raw[0..4], dxgi_format.Dxgi.r32_uint, .little);
    std.mem.writeInt(u32, raw[4..8], @intFromEnum(Dimension.texture_1d), .little);
    const description = try decodeDescription(&raw, false);
    const encoded = encodeNullResource(description);
    const decoded = try decodeGuestRecord(&encoded);
    try std.testing.expectEqual(dxgi_format.Dxgi.r32_uint, decoded.format);
    try std.testing.expectEqual(Dimension.texture_1d, decoded.dimension);
    try std.testing.expect(decoded.null_resource);
}

test "D3D12 UAV ABI round-trips a resource-backed Texture2D view" {
    var raw = [_]u8{0} ** description_bytes;
    std.mem.writeInt(u32, raw[0..4], 28, .little); // RGBA8_UNORM.
    std.mem.writeInt(u32, raw[4..8], @intFromEnum(Dimension.texture_2d), .little);
    std.mem.writeInt(u32, raw[8..12], 2, .little); // MipSlice.
    const description = try decodeDescription(&raw, false);
    const encoded = encodeResource(description);
    const decoded = try decodeGuestRecord(&encoded);
    try std.testing.expectEqual(Dimension.texture_2d, decoded.dimension);
    try std.testing.expectEqual(@as(u16, 28), decoded.format);
    try std.testing.expect(!decoded.null_resource);
    try std.testing.expectEqual(@as(u32, 2), readU32(&decoded.payload, 0));
}

test "D3D12 UAV ABI rejects bad types formats and missing counter resources" {
    var raw = [_]u8{0} ** description_bytes;
    std.mem.writeInt(u32, raw[0..4], dxgi_format.Dxgi.r32_uint, .little);
    std.mem.writeInt(u32, raw[4..8], @intFromEnum(Dimension.texture_1d), .little);
    std.mem.writeInt(u32, raw[4..8], 6, .little); // multisample UAV dimension is invalid.
    try std.testing.expectError(error.InvalidDimension, decodeDescription(&raw, false));

    std.mem.writeInt(u32, raw[4..8], @intFromEnum(Dimension.texture_1d), .little);
    std.mem.writeInt(u32, raw[0..4], 191, .little); // unknown to Rosette's DXGI map.
    try std.testing.expectError(error.UnsupportedFormat, decodeDescription(&raw, false));

    @memset(&raw, 0);
    std.mem.writeInt(u32, raw[4..8], @intFromEnum(Dimension.buffer), .little);
    std.mem.writeInt(u32, raw[0..4], dxgi_format.Dxgi.unknown, .little);
    std.mem.writeInt(u32, raw[20..24], 16, .little); // structured stride
    std.mem.writeInt(u32, raw[32..36], 4, .little); // counter flag
    try std.testing.expectError(error.InvalidBufferDescription, decodeDescription(&raw, false));
}
