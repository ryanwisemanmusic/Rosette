//! Structural validation for D3D12 resource descriptions.
//!
//! The Windows frontend can pass the guest's raw descriptor here before it
//! negotiates a host resource. This validates API-level shape constraints and
//! preserves unknown flags/formats for later capability checks; it does not
//! claim that a Metal or Vulkan adapter can allocate the requested resource.

const dxgi_format = @import("dxgi_format.zig");

pub const Dimension = struct {
    pub const unknown: u32 = 0;
    pub const buffer: u32 = 1;
    pub const texture_1d: u32 = 2;
    pub const texture_2d: u32 = 3;
    pub const texture_3d: u32 = 4;
};

pub const Layout = struct {
    pub const unknown: u32 = 0;
    pub const row_major: u32 = 1;
    pub const standard_swizzle_64kb: u32 = 3;
};

pub const Alignment = struct {
    pub const default_buffer: u64 = 64 * 1024;
    pub const small_texture: u64 = 4 * 1024;
    pub const default_texture: u64 = 64 * 1024;
    pub const msaa_texture: u64 = 4 * 1024 * 1024;
};

pub const Flag = struct {
    pub const allow_render_target: u32 = 0x1;
    pub const allow_depth_stencil: u32 = 0x2;
    pub const allow_unordered_access: u32 = 0x4;
    pub const deny_shader_resource: u32 = 0x8;
    pub const allow_cross_adapter: u32 = 0x10;
    pub const allow_simultaneous_access: u32 = 0x20;
    const known: u32 = allow_render_target | allow_depth_stencil |
        allow_unordered_access | deny_shader_resource | allow_cross_adapter |
        allow_simultaneous_access;
};

pub const Usage = struct {
    pub const color_attachment: u32 = 1 << 0;
    pub const depth_stencil_attachment: u32 = 1 << 1;
    pub const unordered_access: u32 = 1 << 2;
    pub const shader_resource_denied: u32 = 1 << 3;
    pub const cross_adapter: u32 = 1 << 4;
    pub const simultaneous_access: u32 = 1 << 5;
};

pub const ResourceClass = enum {
    buffer,
    texture_1d,
    texture_2d,
    texture_3d,
};

pub const Description = struct {
    dimension: u32,
    alignment: u64 = 0,
    width: u64,
    height: u32 = 1,
    depth_or_array_size: u16 = 1,
    mip_levels: u16 = 1,
    format: u32 = dxgi_format.Dxgi.unknown,
    sample_count: u32 = 1,
    sample_quality: u32 = 0,
    layout: u32 = Layout.unknown,
    flags: u32 = 0,
};

pub const Normalized = struct {
    class: ResourceClass,
    raw: Description,
    /// Zero preserves D3D12's automatic mip-count request.
    requested_mip_levels: u16,
    theoretical_max_mip_levels: u7,
    usage: u32,
    unknown_flag_bits: u32,
    /// Null for buffers. Non-exact texture mappings remain explicitly
    /// view-dependent or unsupported for the host adapter to resolve.
    format: ?dxgi_format.Mapping,
};

pub const Error = error{
    UnknownDimension,
    ZeroWidth,
    ZeroHeight,
    ZeroDepthOrArraySize,
    InvalidBufferShape,
    InvalidTextureShape,
    InvalidSampleDescription,
    MultisamplingRequiresTexture2DAttachment,
    UnsupportedMultisampleCombination,
    ResourceRequiresSingleMip,
    InvalidBufferAlignment,
    InvalidTextureAlignment,
    MipCountExceedsDimensions,
};

/// Validate structure rules that are independent of adapter capabilities.
/// Device limits, format support, allocation alignment and heap compatibility
/// are intentionally left for the backend's feature-query/creation step.
pub fn normalize(desc: Description) Error!Normalized {
    if (desc.width == 0) return error.ZeroWidth;

    const class: ResourceClass = switch (desc.dimension) {
        Dimension.buffer => .buffer,
        Dimension.texture_1d => .texture_1d,
        Dimension.texture_2d => .texture_2d,
        Dimension.texture_3d => .texture_3d,
        else => return error.UnknownDimension,
    };

    if (desc.sample_count == 0) return error.InvalidSampleDescription;

    if (class == .buffer) {
        if (desc.height != 1 or desc.depth_or_array_size != 1 or desc.mip_levels != 1 or
            desc.format != dxgi_format.Dxgi.unknown or desc.sample_count != 1 or
            desc.sample_quality != 0 or desc.layout != Layout.row_major)
        {
            return error.InvalidBufferShape;
        }
        if (desc.alignment != 0 and desc.alignment != Alignment.default_buffer) {
            return error.InvalidBufferAlignment;
        }
    } else {
        if (desc.height == 0) return error.ZeroHeight;
        if (desc.depth_or_array_size == 0) return error.ZeroDepthOrArraySize;
        if (desc.format == dxgi_format.Dxgi.unknown) return error.InvalidTextureShape;
        if (class == .texture_1d and desc.height != 1) return error.InvalidTextureShape;
        if (desc.alignment != 0 and desc.alignment != Alignment.small_texture and
            desc.alignment != Alignment.default_texture and desc.alignment != Alignment.msaa_texture)
        {
            return error.InvalidTextureAlignment;
        }
        if (class != .texture_2d and (desc.sample_count != 1 or desc.sample_quality != 0)) {
            return error.MultisamplingRequiresTexture2DAttachment;
        }
        const multisampled = desc.sample_count > 1 or desc.sample_quality != 0;
        if (multisampled) {
            if ((desc.flags & (Flag.allow_render_target | Flag.allow_depth_stencil)) == 0) {
                return error.MultisamplingRequiresTexture2DAttachment;
            }
            if (desc.mip_levels != 1 or (desc.flags & Flag.allow_cross_adapter) != 0) {
                return error.ResourceRequiresSingleMip;
            }
            if (desc.layout == Layout.standard_swizzle_64kb or
                (desc.flags & (Flag.allow_unordered_access | Flag.allow_simultaneous_access)) != 0)
            {
                return error.UnsupportedMultisampleCombination;
            }
        } else if ((desc.flags & Flag.allow_cross_adapter) != 0 and desc.mip_levels != 1) {
            return error.ResourceRequiresSingleMip;
        }
    }

    const max_mips = theoreticalMaxMipLevels(desc, class);
    if (desc.mip_levels != 0 and desc.mip_levels > max_mips) {
        return error.MipCountExceedsDimensions;
    }

    return .{
        .class = class,
        .raw = desc,
        .requested_mip_levels = desc.mip_levels,
        .theoretical_max_mip_levels = max_mips,
        .usage = mapUsage(desc.flags),
        .unknown_flag_bits = desc.flags & ~Flag.known,
        .format = if (class == .buffer) null else dxgi_format.map(desc.format),
    };
}

fn mapUsage(flags: u32) u32 {
    var usage: u32 = 0;
    if ((flags & Flag.allow_render_target) != 0) usage |= Usage.color_attachment;
    if ((flags & Flag.allow_depth_stencil) != 0) usage |= Usage.depth_stencil_attachment;
    if ((flags & Flag.allow_unordered_access) != 0) usage |= Usage.unordered_access;
    if ((flags & Flag.deny_shader_resource) != 0) usage |= Usage.shader_resource_denied;
    if ((flags & Flag.allow_cross_adapter) != 0) usage |= Usage.cross_adapter;
    if ((flags & Flag.allow_simultaneous_access) != 0) usage |= Usage.simultaneous_access;
    return usage;
}

fn theoreticalMaxMipLevels(desc: Description, class: ResourceClass) u7 {
    if (class == .buffer) return 1;
    var largest = desc.width;
    if (class != .texture_1d) largest = @max(largest, desc.height);
    if (class == .texture_3d) largest = @max(largest, desc.depth_or_array_size);
    return @intCast(@bitSizeOf(u64) - @clz(largest));
}

test "buffers require the D3D12 buffer descriptor shape" {
    const normalized = try normalize(.{ .dimension = Dimension.buffer, .width = 4096, .layout = Layout.row_major });
    try @import("std").testing.expectEqual(ResourceClass.buffer, normalized.class);
    try @import("std").testing.expect(normalized.format == null);
    try @import("std").testing.expectEqual(@as(u7, 1), normalized.theoretical_max_mip_levels);

    try @import("std").testing.expectError(error.InvalidBufferShape, normalize(.{
        .dimension = Dimension.buffer,
        .width = 4096,
        .layout = Layout.unknown,
    }));
    try @import("std").testing.expectError(error.InvalidBufferShape, normalize(.{
        .dimension = Dimension.buffer,
        .width = 4096,
        .layout = Layout.row_major,
        .height = 2,
    }));
    try @import("std").testing.expectError(error.InvalidBufferAlignment, normalize(.{
        .dimension = Dimension.buffer,
        .width = 4096,
        .layout = Layout.row_major,
        .alignment = Alignment.small_texture,
    }));
}

test "texture dimensions validate shape and mip bounds" {
    const texture_1d = try normalize(.{
        .dimension = Dimension.texture_1d,
        .width = 1024,
        .format = dxgi_format.Dxgi.r8g8b8a8_unorm,
    });
    try @import("std").testing.expectEqual(ResourceClass.texture_1d, texture_1d.class);
    try @import("std").testing.expectEqual(@as(u7, 11), texture_1d.theoretical_max_mip_levels);

    const texture_3d = try normalize(.{
        .dimension = Dimension.texture_3d,
        .width = 256,
        .height = 128,
        .depth_or_array_size = 32,
        .mip_levels = 0,
        .format = dxgi_format.Dxgi.r16g16b16a16_float,
    });
    try @import("std").testing.expectEqual(@as(u7, 9), texture_3d.theoretical_max_mip_levels);
    try @import("std").testing.expectEqual(@as(u16, 0), texture_3d.requested_mip_levels);

    try @import("std").testing.expectError(error.InvalidTextureShape, normalize(.{
        .dimension = Dimension.texture_1d,
        .width = 1024,
        .height = 2,
        .format = dxgi_format.Dxgi.r8g8b8a8_unorm,
    }));
    try @import("std").testing.expectError(error.MipCountExceedsDimensions, normalize(.{
        .dimension = Dimension.texture_2d,
        .width = 16,
        .height = 8,
        .mip_levels = 6,
        .format = dxgi_format.Dxgi.r8g8b8a8_unorm,
    }));
}

test "multisampling only passes structural checks for 2D attachment textures" {
    const msaa = try normalize(.{
        .dimension = Dimension.texture_2d,
        .width = 1280,
        .height = 720,
        .format = dxgi_format.Dxgi.r8g8b8a8_unorm,
        .sample_count = 4,
        .flags = Flag.allow_render_target,
    });
    try @import("std").testing.expectEqual(Usage.color_attachment, msaa.usage);

    try @import("std").testing.expectError(error.MultisamplingRequiresTexture2DAttachment, normalize(.{
        .dimension = Dimension.texture_2d,
        .width = 1280,
        .height = 720,
        .format = dxgi_format.Dxgi.r8g8b8a8_unorm,
        .sample_count = 4,
    }));
    try @import("std").testing.expectError(error.ResourceRequiresSingleMip, normalize(.{
        .dimension = Dimension.texture_2d,
        .width = 1280,
        .height = 720,
        .format = dxgi_format.Dxgi.r8g8b8a8_unorm,
        .sample_count = 4,
        .mip_levels = 2,
        .flags = Flag.allow_render_target,
    }));
    try @import("std").testing.expectError(error.MultisamplingRequiresTexture2DAttachment, normalize(.{
        .dimension = Dimension.texture_3d,
        .width = 128,
        .height = 128,
        .depth_or_array_size = 8,
        .format = dxgi_format.Dxgi.r8g8b8a8_unorm,
        .sample_count = 4,
        .flags = Flag.allow_render_target,
    }));
    try @import("std").testing.expectError(error.UnsupportedMultisampleCombination, normalize(.{
        .dimension = Dimension.texture_2d,
        .width = 1280,
        .height = 720,
        .format = dxgi_format.Dxgi.r8g8b8a8_unorm,
        .sample_count = 4,
        .flags = Flag.allow_render_target | Flag.allow_unordered_access,
    }));
    try @import("std").testing.expectError(error.ResourceRequiresSingleMip, normalize(.{
        .dimension = Dimension.texture_2d,
        .width = 1280,
        .height = 720,
        .format = dxgi_format.Dxgi.r8g8b8a8_unorm,
        .flags = Flag.allow_cross_adapter,
        .mip_levels = 0,
    }));
}

test "format and future resource flags stay visible to the backend" {
    const typeless = try normalize(.{
        .dimension = Dimension.texture_2d,
        .width = 64,
        .height = 64,
        .format = dxgi_format.Dxgi.r8g8b8a8_typeless,
        .flags = Flag.allow_unordered_access | 0x8000_0000,
    });
    try @import("std").testing.expectEqual(dxgi_format.Classification.view_dependent, typeless.format.?.classification);
    try @import("std").testing.expectEqual(Usage.unordered_access, typeless.usage);
    try @import("std").testing.expectEqual(@as(u32, 0x8000_0000), typeless.unknown_flag_bits);

    const unknown_format = try normalize(.{
        .dimension = Dimension.texture_2d,
        .width = 64,
        .height = 64,
        .format = 0xdead_beef,
    });
    try @import("std").testing.expectEqual(dxgi_format.Classification.unsupported, unknown_format.format.?.classification);
    try @import("std").testing.expectEqual(@as(u32, 0xdead_beef), unknown_format.format.?.raw_dxgi_format);
}

test "invalid dimension and zero extent are rejected without device access" {
    try @import("std").testing.expectError(error.ZeroWidth, normalize(.{ .dimension = Dimension.buffer, .width = 0, .layout = Layout.row_major }));
    try @import("std").testing.expectError(error.UnknownDimension, normalize(.{ .dimension = Dimension.unknown, .width = 1 }));
    try @import("std").testing.expectError(error.InvalidSampleDescription, normalize(.{ .dimension = Dimension.buffer, .width = 1, .layout = Layout.row_major, .sample_count = 0 }));
}
