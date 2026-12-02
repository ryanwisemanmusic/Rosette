//! Backend-neutral D3D12 render-target-view descriptor records.
//!
//! This codec preserves the public Texture2D RTV shape in a compact record.
//! The runtime tracks the resource identity in its descriptor-heap sidecar;
//! no Vulkan or Metal handle is embedded here.

const std = @import("std");

pub const description_bytes: usize = 24;
pub const guest_record_bytes: usize = 16;
pub const max_encoded_format: u32 = (1 << 9) - 1;

pub const Description = struct {
    format: u32,
    dimension: u32,
    payload: [16]u8,
};

pub const Error = error{ Truncated, UnsupportedFormat };

/// D3D12_RENDER_TARGET_VIEW_DESC is two UINTs and a 16-byte largest union.
/// The encoder currently accepts Texture2D views at the runtime boundary.
pub fn decodeDescription(bytes: []const u8) Error!Description {
    if (bytes.len < description_bytes) return error.Truncated;
    const format = readU32(bytes, 0);
    if (format > max_encoded_format) return error.UnsupportedFormat;
    return .{
        .format = format,
        .dimension = readU32(bytes, 4),
        .payload = bytes[8..24].*,
    };
}

/// Encode one resource-backed Texture2D RTV. Header bits identify the record
/// version, descriptor kind, format, and dimension; mip/plane remain explicit.
pub fn encodeResource(description: Description) [guest_record_bytes]u8 {
    var record = [_]u8{0} ** guest_record_bytes;
    const header = @as(u32, 4) | // resource view kind: RTV
        (@as(u32, 1) << 3) | // record version
        (description.format << 5) |
        (description.dimension << 14);
    std.mem.writeInt(u32, record[0..4], header, .little);
    @memcpy(record[4..16], description.payload[0..12]);
    return record;
}

pub fn readU32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

test "D3D12 RTV wire description uses the 24-byte Texture2D layout" {
    var raw = [_]u8{0} ** description_bytes;
    std.mem.writeInt(u32, raw[0..4], 28, .little); // RGBA8_UNORM.
    std.mem.writeInt(u32, raw[4..8], 4, .little); // D3D12_RTV_DIMENSION_TEXTURE2D.
    std.mem.writeInt(u32, raw[8..12], 0, .little); // MipSlice.
    std.mem.writeInt(u32, raw[12..16], 0, .little); // PlaneSlice.
    const decoded = try decodeDescription(&raw);
    const record = encodeResource(decoded);
    try std.testing.expectEqual(@as(u32, 4 | (1 << 3) | (28 << 5) | (4 << 14)), readU32(&record, 0));
    try std.testing.expectEqual(@as(u32, 0), readU32(&record, 4));
    try std.testing.expectError(error.Truncated, decodeDescription(raw[0..23]));
}
