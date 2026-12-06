//! Vulkan resource-creation plans for validated D3D12 descriptions.
//!
//! The plan is intentionally data-only. A Vulkan runtime still has to query
//! format support, memory requirements, limits, and allocate/bind memory
//! before creating the resource. Unsupported guest tiling and view-dependent
//! formats are rejected rather than reinterpreted.

const d3d12 = @import("d3d12_backend");
// Keep the plan outside lib/gpu so the standalone PE runner can import it as
// its own module without creating a second owner for files in the GPU package.
// The host ABI remains the canonical one exported by the runner's GPU module.
pub const VulkanAbi = @import("gpu").vulkan.abi;
pub const Description = d3d12.resource_desc.Description;
const abi = VulkanAbi;
const std = @import("std");

const BufferUsage = struct {
    const transfer_source: u32 = 0x0000_0001;
    const transfer_destination: u32 = 0x0000_0002;
    const uniform: u32 = 0x0000_0010;
    const storage: u32 = 0x0000_0020;
    const index: u32 = 0x0000_0040;
    const vertex: u32 = 0x0000_0080;
    const indirect: u32 = 0x0000_0100;
};

const ImageUsage = struct {
    const transfer_source: u32 = 0x0000_0001;
    const transfer_destination: u32 = 0x0000_0002;
    const sampled: u32 = 0x0000_0004;
    const storage: u32 = 0x0000_0008;
    const color_attachment: u32 = 0x0000_0010;
    const depth_stencil_attachment: u32 = 0x0000_0020;
};

const ImageType = struct {
    const one_d: u32 = 0;
    const two_d: u32 = 1;
    const three_d: u32 = 2;
};

pub const Error = d3d12.resource_desc.Error || error{
    UnknownResourceFlag,
    UnsupportedFormat,
    ViewDependentFormat,
    UnsupportedHostTiling,
    UnsupportedSampleCount,
    UnsupportedSampleQuality,
    ImageWidthExceedsHostLimit,
    ColorUsageRequiresColorFormat,
    DepthUsageRequiresDepthFormat,
};

pub const BufferPlan = struct {
    size: u64,
    usage: u32,
    guest_alignment: u64,
};

pub const ImagePlan = struct {
    image_type: u32,
    format: u32,
    width: u32,
    height: u32,
    depth: u32,
    mip_levels: u32,
    array_layers: u32,
    samples: u32,
    usage: u32,
    tiling: u32,
    guest_alignment: u64,
};

pub const Plan = union(enum) {
    buffer: BufferPlan,
    image: ImagePlan,
};

/// Build a host resource request after D3D12 structural validation. The
/// resource description does not carry heap residency or view format choices;
/// the caller must reconcile those separately before driver creation.
pub fn make(description: d3d12.resource_desc.Description) Error!Plan {
    const normalized = try d3d12.resource_desc.normalize(description);
    if (normalized.unknown_flag_bits != 0) return error.UnknownResourceFlag;

    if (normalized.class == .buffer) return .{
        .buffer = .{
            .size = description.width,
            // D3D12 buffers can later be bound as vertex/index/constant/structured
            // resources. Creating a broadly usable Vulkan buffer avoids guessing
            // from a resource-state snapshot taken before the first use.
            .usage = BufferUsage.transfer_source | BufferUsage.transfer_destination |
                BufferUsage.uniform | BufferUsage.storage | BufferUsage.index |
                BufferUsage.vertex | BufferUsage.indirect,
            .guest_alignment = if (description.alignment == 0)
                d3d12.resource_desc.Alignment.default_buffer
            else
                description.alignment,
        },
    };

    if (description.layout == d3d12.resource_desc.Layout.row_major or
        description.layout == d3d12.resource_desc.Layout.standard_swizzle_64kb)
    {
        return error.UnsupportedHostTiling;
    }
    if (description.layout != d3d12.resource_desc.Layout.unknown) return error.UnsupportedHostTiling;
    if (description.width > std.math.maxInt(u32)) return error.ImageWidthExceedsHostLimit;
    if (!isPowerOfTwo(description.sample_count)) return error.UnsupportedSampleCount;
    if (description.sample_quality != 0) return error.UnsupportedSampleQuality;

    const mapped = normalized.format orelse return error.UnsupportedFormat;
    if (mapped.classification == .view_dependent) return error.ViewDependentFormat;
    if (mapped.classification != .exact) return error.UnsupportedFormat;
    const common_format = mapped.common_format orelse return error.UnsupportedFormat;
    const host_format = toVulkanFormat(common_format) orelse return error.UnsupportedFormat;
    const depth_format = common_format == .d24_unorm_s8 or common_format == .d32_float;

    if ((description.flags & d3d12.resource_desc.Flag.allow_render_target) != 0 and depth_format) {
        return error.ColorUsageRequiresColorFormat;
    }
    if ((description.flags & d3d12.resource_desc.Flag.allow_depth_stencil) != 0 and !depth_format) {
        return error.DepthUsageRequiresDepthFormat;
    }

    var usage = ImageUsage.transfer_source | ImageUsage.transfer_destination;
    if ((description.flags & d3d12.resource_desc.Flag.deny_shader_resource) == 0) usage |= ImageUsage.sampled;
    if ((description.flags & d3d12.resource_desc.Flag.allow_render_target) != 0) usage |= ImageUsage.color_attachment;
    if ((description.flags & d3d12.resource_desc.Flag.allow_depth_stencil) != 0) usage |= ImageUsage.depth_stencil_attachment;
    if ((description.flags & d3d12.resource_desc.Flag.allow_unordered_access) != 0) usage |= ImageUsage.storage;

    const is_3d = normalized.class == .texture_3d;
    const image_type = switch (normalized.class) {
        .texture_1d => ImageType.one_d,
        .texture_2d => ImageType.two_d,
        .texture_3d => ImageType.three_d,
        .buffer => unreachable,
    };
    return .{ .image = .{
        .image_type = image_type,
        .format = host_format,
        .width = @intCast(description.width),
        .height = description.height,
        .depth = if (is_3d) description.depth_or_array_size else 1,
        .mip_levels = if (description.mip_levels == 0)
            normalized.theoretical_max_mip_levels
        else
            description.mip_levels,
        .array_layers = if (is_3d) 1 else description.depth_or_array_size,
        .samples = description.sample_count,
        .usage = usage,
        .tiling = abi.IMAGE_TILING_OPTIMAL,
        .guest_alignment = if (description.alignment == 0)
            d3d12.resource_desc.Alignment.default_texture
        else
            description.alignment,
    } };
}

fn isPowerOfTwo(value: u32) bool {
    return value != 0 and (value & (value - 1)) == 0;
}

pub fn toVulkanFormat(format: d3d12.dxgi_format.CommonFormat) ?u32 {
    return switch (format) {
        .rgba8_unorm => 37,
        .bgra8_unorm => 44,
        .rgba16_float => 97,
        .r32_uint => 98,
        .d24_unorm_s8 => 129,
        .d32_float => 126,
        .bc1_rgba_unorm => abi.FORMAT_BC1_RGBA_UNORM_BLOCK,
        .bc1_rgba_srgb => abi.FORMAT_BC1_RGBA_SRGB_BLOCK,
        .bc2_unorm => abi.FORMAT_BC2_UNORM_BLOCK,
        .bc2_srgb => abi.FORMAT_BC2_SRGB_BLOCK,
        .bc3_unorm => abi.FORMAT_BC3_UNORM_BLOCK,
        .bc3_srgb => abi.FORMAT_BC3_SRGB_BLOCK,
        .bc4_unorm => abi.FORMAT_BC4_UNORM_BLOCK,
        .bc4_snorm => abi.FORMAT_BC4_SNORM_BLOCK,
        .bc5_unorm => abi.FORMAT_BC5_UNORM_BLOCK,
        .bc5_snorm => abi.FORMAT_BC5_SNORM_BLOCK,
        .bc6h_ufloat => abi.FORMAT_BC6H_UFLOAT_BLOCK,
        .bc6h_sfloat => abi.FORMAT_BC6H_SFLOAT_BLOCK,
        .bc7_unorm => abi.FORMAT_BC7_UNORM_BLOCK,
        .bc7_srgb => abi.FORMAT_BC7_SRGB_BLOCK,
    };
}

test "buffer plan preserves size and guest alignment while exposing binding roles" {
    const plan = try make(.{
        .dimension = d3d12.resource_desc.Dimension.buffer,
        .width = 4096,
        .layout = d3d12.resource_desc.Layout.row_major,
    });
    const buffer = plan.buffer;
    try @import("std").testing.expectEqual(@as(u64, 4096), buffer.size);
    try @import("std").testing.expectEqual(d3d12.resource_desc.Alignment.default_buffer, buffer.guest_alignment);
    try @import("std").testing.expect(buffer.usage & BufferUsage.vertex != 0);
    try @import("std").testing.expect(buffer.usage & BufferUsage.index != 0);
    try @import("std").testing.expect(buffer.usage & BufferUsage.uniform != 0);
    try @import("std").testing.expect(buffer.usage & BufferUsage.storage != 0);
}

test "2D resource plan maps exact format flags extent and full mip request" {
    const plan = try make(.{
        .dimension = d3d12.resource_desc.Dimension.texture_2d,
        .width = 1920,
        .height = 1080,
        .mip_levels = 0,
        .format = d3d12.dxgi_format.Dxgi.r8g8b8a8_unorm,
        .flags = d3d12.resource_desc.Flag.allow_render_target | d3d12.resource_desc.Flag.allow_unordered_access,
    });
    const image = plan.image;
    try @import("std").testing.expectEqual(ImageType.two_d, image.image_type);
    try @import("std").testing.expectEqual(@as(u32, 37), image.format);
    try @import("std").testing.expectEqual(@as(u32, 1920), image.width);
    try @import("std").testing.expectEqual(@as(u32, 1080), image.height);
    try @import("std").testing.expectEqual(@as(u32, 1), image.depth);
    try @import("std").testing.expectEqual(@as(u32, 11), image.mip_levels);
    try @import("std").testing.expectEqual(@as(u32, 1), image.array_layers);
    try @import("std").testing.expect(image.usage & ImageUsage.color_attachment != 0);
    try @import("std").testing.expect(image.usage & ImageUsage.storage != 0);
    try @import("std").testing.expect(image.usage & ImageUsage.sampled != 0);
}

test "3D arrays and sample counts are represented without dimension coercion" {
    const volume = try make(.{
        .dimension = d3d12.resource_desc.Dimension.texture_3d,
        .width = 128,
        .height = 64,
        .depth_or_array_size = 16,
        .format = d3d12.dxgi_format.Dxgi.r16g16b16a16_float,
    });
    try @import("std").testing.expectEqual(ImageType.three_d, volume.image.image_type);
    try @import("std").testing.expectEqual(@as(u32, 16), volume.image.depth);
    try @import("std").testing.expectEqual(@as(u32, 1), volume.image.array_layers);

    const multisampled = try make(.{
        .dimension = d3d12.resource_desc.Dimension.texture_2d,
        .width = 128,
        .height = 64,
        .format = d3d12.dxgi_format.Dxgi.r8g8b8a8_unorm,
        .sample_count = 4,
        .flags = d3d12.resource_desc.Flag.allow_render_target,
    });
    try @import("std").testing.expectEqual(@as(u32, 4), multisampled.image.samples);
}

test "compressed texture requests preserve native block format and shader intent" {
    const plan = try make(.{
        .dimension = d3d12.resource_desc.Dimension.texture_2d,
        .width = 1024,
        .height = 512,
        .format = d3d12.dxgi_format.Dxgi.bc7_unorm_srgb,
    });
    try @import("std").testing.expectEqual(abi.FORMAT_BC7_SRGB_BLOCK, plan.image.format);
    try @import("std").testing.expect(plan.image.usage & ImageUsage.sampled != 0);
    try @import("std").testing.expect(plan.image.usage & ImageUsage.transfer_source != 0);
    try @import("std").testing.expect(plan.image.usage & ImageUsage.transfer_destination != 0);
}

test "unknown and typeless formats plus guest-specific layouts fail closed" {
    try @import("std").testing.expectError(error.UnsupportedFormat, make(.{
        .dimension = d3d12.resource_desc.Dimension.texture_2d,
        .width = 32,
        .height = 32,
        .format = 0xdead_beef,
    }));
    try @import("std").testing.expectError(error.ViewDependentFormat, make(.{
        .dimension = d3d12.resource_desc.Dimension.texture_2d,
        .width = 32,
        .height = 32,
        .format = d3d12.dxgi_format.Dxgi.r8g8b8a8_typeless,
    }));
    try @import("std").testing.expectError(error.UnsupportedHostTiling, make(.{
        .dimension = d3d12.resource_desc.Dimension.texture_2d,
        .width = 32,
        .height = 32,
        .format = d3d12.dxgi_format.Dxgi.r8g8b8a8_unorm,
        .layout = d3d12.resource_desc.Layout.standard_swizzle_64kb,
    }));
}

test "invalid host combinations and unknown flags are rejected" {
    try @import("std").testing.expectError(error.ColorUsageRequiresColorFormat, make(.{
        .dimension = d3d12.resource_desc.Dimension.texture_2d,
        .width = 32,
        .height = 32,
        .format = d3d12.dxgi_format.Dxgi.d32_float,
        .flags = d3d12.resource_desc.Flag.allow_render_target,
    }));
    try @import("std").testing.expectError(error.DepthUsageRequiresDepthFormat, make(.{
        .dimension = d3d12.resource_desc.Dimension.texture_2d,
        .width = 32,
        .height = 32,
        .format = d3d12.dxgi_format.Dxgi.r8g8b8a8_unorm,
        .flags = d3d12.resource_desc.Flag.allow_depth_stencil,
    }));
    try @import("std").testing.expectError(error.UnknownResourceFlag, make(.{
        .dimension = d3d12.resource_desc.Dimension.texture_2d,
        .width = 32,
        .height = 32,
        .format = d3d12.dxgi_format.Dxgi.r8g8b8a8_unorm,
        .flags = 0x8000_0000,
    }));
    try @import("std").testing.expectError(error.UnsupportedSampleCount, make(.{
        .dimension = d3d12.resource_desc.Dimension.texture_2d,
        .width = 32,
        .height = 32,
        .format = d3d12.dxgi_format.Dxgi.r8g8b8a8_unorm,
        .sample_count = 3,
        .flags = d3d12.resource_desc.Flag.allow_render_target,
    }));
}
