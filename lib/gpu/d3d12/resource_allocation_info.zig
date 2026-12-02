//! Conservative D3D12 resource allocation sizing shared by host backends.
//!
//! D3D12 texture allocation requirements are adapter-specific. This module
//! supplies the portable buffer rule only; texture allocation information
//! must come from the active backend's real resource memory-requirements query.

const std = @import("std");
const resource_desc = @import("resource_desc.zig");

pub const AllocationInfo = struct {
    size_in_bytes: u64,
    alignment: u64,
};

pub const default_buffer_alignment: u64 = resource_desc.Alignment.default_buffer;
pub const default_texture_alignment: u64 = resource_desc.Alignment.default_texture;
pub const unsupported_value: u64 = std.math.maxInt(u64);

/// Return a deterministic size for D3D12 layouts with portable sizing. Null means
/// that the caller must ask the active device backend or return the D3D12
/// unsupported-allocation sentinel; it never substitutes a guessed format.
pub fn calculate(description: resource_desc.Description) ?AllocationInfo {
    const normalized = resource_desc.normalize(description) catch return null;
    if (normalized.unknown_flag_bits != 0) return null;

    if (normalized.class == .buffer) {
        const alignment = if (description.alignment == 0) default_buffer_alignment else description.alignment;
        return .{
            .size_in_bytes = alignUp(description.width, alignment) orelse return null,
            .alignment = alignment,
        };
    }
    return null;
}

fn alignUp(value: u64, alignment: u64) ?u64 {
    if (alignment == 0 or !std.math.isPowerOfTwo(alignment)) return null;
    const adjusted = std.math.add(u64, value, alignment - 1) catch return null;
    return adjusted & ~(alignment - 1);
}

test "D3D12 texture allocation sizing requires the active device backend" {
    try std.testing.expect(calculate(.{
        .dimension = resource_desc.Dimension.texture_2d,
        .width = 1920,
        .height = 1080,
        .format = 28,
        .flags = resource_desc.Flag.allow_render_target,
    }) == null);
}

test "D3D12 buffers retain exact byte length rounded to placement alignment" {
    const info = calculate(.{
        .dimension = resource_desc.Dimension.buffer,
        .width = 182_452_224,
        .layout = resource_desc.Layout.row_major,
    }).?;
    try std.testing.expectEqual(@as(u64, 182_452_224), info.size_in_bytes);
    try std.testing.expectEqual(@as(u64, 65_536), info.alignment);
}

test "D3D12 allocation sizing refuses layouts requiring device-specific tiling" {
    try std.testing.expect(calculate(.{
        .dimension = resource_desc.Dimension.texture_2d,
        .width = 1920,
        .height = 1080,
        .mip_levels = 2,
        .format = 28,
    }) == null);
    try std.testing.expect(calculate(.{
        .dimension = resource_desc.Dimension.texture_2d,
        .width = 1920,
        .height = 1080,
        .format = 0xDEAD_BEEF,
    }) == null);
}
