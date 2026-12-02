//! Backend-neutral D3D12 shader-resource-view descriptions.
//!
//! The Windows ABI description is decoded into a compact Rosette guest record.
//! A renderer may later consume that record to build a Vulkan descriptor or
//! Metal resource binding. This module does not create host GPU objects.

const std = @import("std");

pub const description_bytes: usize = 40;
pub const guest_record_bytes: usize = 32;
pub const max_encoded_format: u32 = (1 << 9) - 1;
pub const max_component_mapping: u32 = (1 << 13) - 1;

pub const Dimension = enum(u32) {
    buffer = 1,
    texture_1d = 2,
    texture_1d_array = 3,
    texture_2d = 4,
    texture_2d_array = 5,
    texture_2d_ms = 6,
    texture_2d_ms_array = 7,
    texture_3d = 8,
    texture_cube = 9,
    texture_cube_array = 10,
};

pub const Description = struct {
    format: u32,
    dimension: Dimension,
    component_mapping: u32,
    payload: [24]u8,
};

pub const GuestRecord = struct {
    format: u16,
    dimension: Dimension,
    component_mapping: u16,
    null_resource: bool,
    payload: [24]u8,
};

pub const Error = error{
    Truncated,
    UnsupportedFormat,
    InvalidDimension,
    InvalidComponentMapping,
    InvalidRecord,
};

/// Decode the public x64 D3D12_SHADER_RESOURCE_VIEW_DESC layout: three UINTs,
/// one padding word, and the largest 24-byte view union.
pub fn decodeDescription(bytes: []const u8) Error!Description {
    if (bytes.len < description_bytes) return error.Truncated;
    const format = readU32(bytes, 0);
    if (format > max_encoded_format) return error.UnsupportedFormat;
    const raw_dimension = readU32(bytes, 4);
    const dimension = std.enums.fromInt(Dimension, raw_dimension) orelse return error.InvalidDimension;
    const component_mapping = readU32(bytes, 8);
    if (component_mapping > max_component_mapping) return error.InvalidComponentMapping;
    return .{
        .format = format,
        .dimension = dimension,
        .component_mapping = component_mapping,
        .payload = bytes[16..40].*,
    };
}

/// Encode a typed null SRV as a compact, versioned Rosette record. The record
/// keeps the complete D3D12 view union, plus enough header bits to identify its
/// type and interpretation; no resource pointer is present for a null view.
pub fn encodeNullResource(description: Description) [guest_record_bytes]u8 {
    return encode(description, true);
}

/// Encode a typed SRV record whose resource object is tracked by the runtime's
/// descriptor-heap sidecar. The fixed 32-byte guest descriptor keeps the
/// public view union; the resource identity is stored separately because a
/// D3D12 descriptor itself does not own an ID3D12Resource reference.
pub fn encodeResource(description: Description) [guest_record_bytes]u8 {
    return encode(description, false);
}

fn encode(description: Description, null_resource: bool) [guest_record_bytes]u8 {
    var bytes = [_]u8{0} ** guest_record_bytes;
    const header = @as(u32, 1) | // resource view kind: SRV
        (@as(u32, 1) << 3) | // record version
        (description.format << 5) |
        (@intFromEnum(description.dimension) << 14) |
        (description.component_mapping << 18) |
        (if (null_resource) (@as(u32, 1) << 31) else 0);
    std.mem.writeInt(u32, bytes[0..4], header, .little);
    @memcpy(bytes[4..28], &description.payload);
    return bytes;
}

/// Decode a guest record for the future host descriptor encoder. Unknown
/// versions or non-SRV records are rejected rather than guessed.
pub fn decodeGuestRecord(bytes: []const u8) Error!GuestRecord {
    if (bytes.len < guest_record_bytes) return error.Truncated;
    const header = readU32(bytes, 0);
    if ((header & 0x7) != 1 or ((header >> 3) & 0x3) != 1) return error.InvalidRecord;
    const format = (header >> 5) & max_encoded_format;
    const raw_dimension = (header >> 14) & 0xF;
    const dimension = std.enums.fromInt(Dimension, raw_dimension) orelse return error.InvalidDimension;
    const component_mapping = (header >> 18) & max_component_mapping;
    return .{
        .format = @intCast(format),
        .dimension = dimension,
        .component_mapping = @intCast(component_mapping),
        .null_resource = (header >> 31) != 0,
        .payload = bytes[4..28].*,
    };
}

fn readU32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

test "D3D12 SRV ABI decodes and round-trips a typed null texture view" {
    var raw = [_]u8{0} ** description_bytes;
    std.mem.writeInt(u32, raw[0..4], 28, .little); // DXGI_FORMAT_R8G8B8A8_UNORM
    std.mem.writeInt(u32, raw[4..8], @intFromEnum(Dimension.texture_2d), .little);
    std.mem.writeInt(u32, raw[8..12], 0x1688, .little); // default component mapping
    std.mem.writeInt(u32, raw[16..20], 2, .little); // most detailed mip
    std.mem.writeInt(u32, raw[20..24], 7, .little); // mip levels
    std.mem.writeInt(u32, raw[24..28], 0, .little); // plane slice
    std.mem.writeInt(u32, raw[28..32], 0, .little); // minimum LOD clamp

    const description = try decodeDescription(&raw);
    const encoded = encodeNullResource(description);
    const record = try decodeGuestRecord(&encoded);
    try std.testing.expectEqual(@as(u16, 28), record.format);
    try std.testing.expectEqual(Dimension.texture_2d, record.dimension);
    try std.testing.expectEqual(@as(u16, 0x1688), record.component_mapping);
    try std.testing.expect(record.null_resource);
    try std.testing.expectEqualSlices(u8, raw[16..40], &record.payload);
}

test "D3D12 SRV decoder rejects truncation and unsupported enum fields" {
    var raw = [_]u8{0} ** description_bytes;
    try std.testing.expectError(error.Truncated, decodeDescription(raw[0..39]));
    std.mem.writeInt(u32, raw[4..8], 0, .little);
    try std.testing.expectError(error.InvalidDimension, decodeDescription(&raw));
    std.mem.writeInt(u32, raw[4..8], @intFromEnum(Dimension.texture_2d), .little);
    std.mem.writeInt(u32, raw[8..12], 0x2000, .little);
    try std.testing.expectError(error.InvalidComponentMapping, decodeDescription(&raw));
}

test "guest SRV record rejects unknown tags and versions" {
    var bytes = [_]u8{0} ** guest_record_bytes;
    try std.testing.expectError(error.InvalidRecord, decodeGuestRecord(&bytes));
    std.mem.writeInt(u32, bytes[0..4], 1 | (2 << 3) | (@as(u32, 1) << 31), .little);
    try std.testing.expectError(error.InvalidRecord, decodeGuestRecord(&bytes));
}
