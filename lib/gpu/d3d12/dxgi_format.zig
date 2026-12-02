//! Backend-neutral subset mapping for Windows DXGI_FORMAT values.
//!
//! D3D12 resources and views may use different typed formats, particularly
//! when the resource is created typeless. This mapper only claims exact
//! support where Rosette's common GPU ABI has a matching format; it preserves
//! the raw DXGI value for the frontend and reports view-dependent or
//! unsupported values explicitly.

pub const Dxgi = struct {
    pub const unknown: u32 = 0;
    pub const r16g16b16a16_typeless: u32 = 9;
    pub const r16g16b16a16_float: u32 = 10;
    pub const r16g16b16a16_unorm: u32 = 11;
    pub const r16g16b16a16_uint: u32 = 12;
    pub const r16g16b16a16_snorm: u32 = 13;
    pub const r16g16b16a16_sint: u32 = 14;
    pub const r8g8b8a8_typeless: u32 = 27;
    pub const r8g8b8a8_unorm: u32 = 28;
    pub const r8g8b8a8_unorm_srgb: u32 = 29;
    pub const r8g8b8a8_uint: u32 = 30;
    pub const r8g8b8a8_snorm: u32 = 31;
    pub const r8g8b8a8_sint: u32 = 32;
    pub const r32_typeless: u32 = 39;
    pub const d32_float: u32 = 40;
    pub const r32_float: u32 = 41;
    pub const r32_uint: u32 = 42;
    pub const r32_sint: u32 = 43;
    pub const r24g8_typeless: u32 = 44;
    pub const d24_unorm_s8_uint: u32 = 45;
    pub const r24_unorm_x8_typeless: u32 = 46;
    pub const x24_typeless_g8_uint: u32 = 47;
    pub const b8g8r8a8_unorm: u32 = 87;
    pub const b8g8r8a8_typeless: u32 = 90;
    pub const b8g8r8a8_unorm_srgb: u32 = 91;
    pub const bc1_typeless: u32 = 70;
    pub const bc1_unorm: u32 = 71;
    pub const bc1_unorm_srgb: u32 = 72;
    pub const bc2_typeless: u32 = 73;
    pub const bc2_unorm: u32 = 74;
    pub const bc2_unorm_srgb: u32 = 75;
    pub const bc3_typeless: u32 = 76;
    pub const bc3_unorm: u32 = 77;
    pub const bc3_unorm_srgb: u32 = 78;
    pub const bc4_typeless: u32 = 79;
    pub const bc4_unorm: u32 = 80;
    pub const bc4_snorm: u32 = 81;
    pub const bc5_typeless: u32 = 82;
    pub const bc5_unorm: u32 = 83;
    pub const bc5_snorm: u32 = 84;
    pub const bc6h_typeless: u32 = 94;
    pub const bc6h_uf16: u32 = 95;
    pub const bc6h_sf16: u32 = 96;
    pub const bc7_typeless: u32 = 97;
    pub const bc7_unorm: u32 = 98;
    pub const bc7_unorm_srgb: u32 = 99;
};

pub const Classification = enum {
    exact,
    view_dependent,
    unsupported,
};

/// Neutral meanings consumed by the Rosette GPU adapter. These are semantic
/// tags rather than guest or backend ABI values; the adapter explicitly maps
/// them into its negotiated GPU API.
pub const CommonFormat = enum {
    rgba8_unorm,
    bgra8_unorm,
    rgba16_float,
    r32_uint,
    d24_unorm_s8,
    d32_float,
    bc1_rgba_unorm,
    bc1_rgba_srgb,
    bc2_unorm,
    bc2_srgb,
    bc3_unorm,
    bc3_srgb,
    bc4_unorm,
    bc4_snorm,
    bc5_unorm,
    bc5_snorm,
    bc6h_ufloat,
    bc6h_sfloat,
    bc7_unorm,
    bc7_srgb,
};

pub const CapabilityRequirement = enum {
    format_rgba8_unorm,
    format_bgra8_unorm,
    format_rgba16_float,
    format_r32_uint,
    format_d24_unorm_s8,
    format_d32_float,
    format_bc1_rgba_unorm,
    format_bc1_rgba_srgb,
    format_bc2_unorm,
    format_bc2_srgb,
    format_bc3_unorm,
    format_bc3_srgb,
    format_bc4_unorm,
    format_bc4_snorm,
    format_bc5_unorm,
    format_bc5_snorm,
    format_bc6h_ufloat,
    format_bc6h_sfloat,
    format_bc7_unorm,
    format_bc7_srgb,
};

pub const Mapping = struct {
    raw_dxgi_format: u32,
    classification: Classification,
    common_format: ?CommonFormat = null,
    required_capability: ?CapabilityRequirement = null,
};

/// Map a raw DXGI_FORMAT numeric value without casting unknown values into an
/// enum or silently substituting a channel/precision layout.
pub fn map(raw: u32) Mapping {
    return switch (raw) {
        Dxgi.r8g8b8a8_unorm => exact(raw, .rgba8_unorm, .format_rgba8_unorm),
        Dxgi.b8g8r8a8_unorm => exact(raw, .bgra8_unorm, .format_bgra8_unorm),
        Dxgi.r16g16b16a16_float => exact(raw, .rgba16_float, .format_rgba16_float),
        Dxgi.r32_uint => exact(raw, .r32_uint, .format_r32_uint),
        Dxgi.d24_unorm_s8_uint => exact(raw, .d24_unorm_s8, .format_d24_unorm_s8),
        Dxgi.d32_float => exact(raw, .d32_float, .format_d32_float),
        Dxgi.bc1_unorm => exact(raw, .bc1_rgba_unorm, .format_bc1_rgba_unorm),
        Dxgi.bc1_unorm_srgb => exact(raw, .bc1_rgba_srgb, .format_bc1_rgba_srgb),
        Dxgi.bc2_unorm => exact(raw, .bc2_unorm, .format_bc2_unorm),
        Dxgi.bc2_unorm_srgb => exact(raw, .bc2_srgb, .format_bc2_srgb),
        Dxgi.bc3_unorm => exact(raw, .bc3_unorm, .format_bc3_unorm),
        Dxgi.bc3_unorm_srgb => exact(raw, .bc3_srgb, .format_bc3_srgb),
        Dxgi.bc4_unorm => exact(raw, .bc4_unorm, .format_bc4_unorm),
        Dxgi.bc4_snorm => exact(raw, .bc4_snorm, .format_bc4_snorm),
        Dxgi.bc5_unorm => exact(raw, .bc5_unorm, .format_bc5_unorm),
        Dxgi.bc5_snorm => exact(raw, .bc5_snorm, .format_bc5_snorm),
        Dxgi.bc6h_uf16 => exact(raw, .bc6h_ufloat, .format_bc6h_ufloat),
        Dxgi.bc6h_sf16 => exact(raw, .bc6h_sfloat, .format_bc6h_sfloat),
        Dxgi.bc7_unorm => exact(raw, .bc7_unorm, .format_bc7_unorm),
        Dxgi.bc7_unorm_srgb => exact(raw, .bc7_srgb, .format_bc7_srgb),
        Dxgi.r16g16b16a16_typeless,
        Dxgi.r8g8b8a8_typeless,
        Dxgi.r32_typeless,
        Dxgi.r24g8_typeless,
        Dxgi.r24_unorm_x8_typeless,
        Dxgi.x24_typeless_g8_uint,
        Dxgi.b8g8r8a8_typeless,
        Dxgi.bc1_typeless,
        Dxgi.bc2_typeless,
        Dxgi.bc3_typeless,
        Dxgi.bc4_typeless,
        Dxgi.bc5_typeless,
        Dxgi.bc6h_typeless,
        Dxgi.bc7_typeless,
        => .{ .raw_dxgi_format = raw, .classification = .view_dependent },
        else => .{ .raw_dxgi_format = raw, .classification = .unsupported },
    };
}

test "block-compressed DXGI formats map to matching Vulkan-compatible meanings" {
    const cases = [_]struct { raw: u32, common: CommonFormat }{
        .{ .raw = Dxgi.bc1_unorm, .common = .bc1_rgba_unorm },
        .{ .raw = Dxgi.bc1_unorm_srgb, .common = .bc1_rgba_srgb },
        .{ .raw = Dxgi.bc2_unorm, .common = .bc2_unorm },
        .{ .raw = Dxgi.bc3_unorm_srgb, .common = .bc3_srgb },
        .{ .raw = Dxgi.bc4_snorm, .common = .bc4_snorm },
        .{ .raw = Dxgi.bc5_unorm, .common = .bc5_unorm },
        .{ .raw = Dxgi.bc6h_uf16, .common = .bc6h_ufloat },
        .{ .raw = Dxgi.bc6h_sf16, .common = .bc6h_sfloat },
        .{ .raw = Dxgi.bc7_unorm, .common = .bc7_unorm },
        .{ .raw = Dxgi.bc7_unorm_srgb, .common = .bc7_srgb },
    };
    for (cases) |case| {
        const mapped = map(case.raw);
        try @import("std").testing.expectEqual(Classification.exact, mapped.classification);
        try @import("std").testing.expectEqual(case.common, mapped.common_format.?);
    }
    for ([_]u32{ Dxgi.bc1_typeless, Dxgi.bc2_typeless, Dxgi.bc3_typeless, Dxgi.bc4_typeless, Dxgi.bc5_typeless, Dxgi.bc6h_typeless, Dxgi.bc7_typeless }) |raw| {
        try @import("std").testing.expectEqual(Classification.view_dependent, map(raw).classification);
    }
}

fn exact(raw: u32, format: CommonFormat, capability: CapabilityRequirement) Mapping {
    return .{
        .raw_dxgi_format = raw,
        .classification = .exact,
        .common_format = format,
        .required_capability = capability,
    };
}

test "common typed DXGI formats map only to matching Rosette formats" {
    const cases = [_]struct { raw: u32, common: CommonFormat, capability: CapabilityRequirement }{
        .{ .raw = Dxgi.r8g8b8a8_unorm, .common = .rgba8_unorm, .capability = .format_rgba8_unorm },
        .{ .raw = Dxgi.b8g8r8a8_unorm, .common = .bgra8_unorm, .capability = .format_bgra8_unorm },
        .{ .raw = Dxgi.r16g16b16a16_float, .common = .rgba16_float, .capability = .format_rgba16_float },
        .{ .raw = Dxgi.r32_uint, .common = .r32_uint, .capability = .format_r32_uint },
        .{ .raw = Dxgi.d24_unorm_s8_uint, .common = .d24_unorm_s8, .capability = .format_d24_unorm_s8 },
        .{ .raw = Dxgi.d32_float, .common = .d32_float, .capability = .format_d32_float },
    };

    for (cases) |case| {
        const mapping = map(case.raw);
        try @import("std").testing.expectEqual(Classification.exact, mapping.classification);
        try @import("std").testing.expectEqual(case.common, mapping.common_format.?);
        try @import("std").testing.expectEqual(case.capability, mapping.required_capability.?);
        try @import("std").testing.expect(mapping.common_format != null);
        try @import("std").testing.expect(mapping.required_capability != null);
    }
}

test "typeless and sRGB formats never masquerade as an exact linear format" {
    const view_dependent_or_unmodeled = [_]u32{
        Dxgi.r16g16b16a16_typeless,
        Dxgi.r8g8b8a8_typeless,
        Dxgi.r8g8b8a8_unorm_srgb,
        Dxgi.r32_typeless,
        Dxgi.r24g8_typeless,
        Dxgi.r24_unorm_x8_typeless,
        Dxgi.x24_typeless_g8_uint,
        Dxgi.b8g8r8a8_typeless,
        Dxgi.b8g8r8a8_unorm_srgb,
    };
    for (view_dependent_or_unmodeled) |raw| {
        const mapping = map(raw);
        try @import("std").testing.expect(mapping.classification != .exact);
        try @import("std").testing.expect(mapping.common_format == null);
        try @import("std").testing.expect(mapping.required_capability == null);
    }
}

test "unknown DXGI values are retained and refused" {
    const mapping = map(0xdead_beef);
    try @import("std").testing.expectEqual(@as(u32, 0xdead_beef), mapping.raw_dxgi_format);
    try @import("std").testing.expectEqual(Classification.unsupported, mapping.classification);
    try @import("std").testing.expect(mapping.common_format == null);
}
