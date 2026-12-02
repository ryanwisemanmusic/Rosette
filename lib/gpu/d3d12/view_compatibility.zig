//! Conservative DXGI format-cast rules for D3D12 resource views.
//!
//! This checks only whether a typed view format belongs to a recognized
//! typeless resource family. It does not imply that a device supports the
//! format or that the format is valid for a particular SRV/RTV/DSV/UAV kind;
//! those require view-kind validation and a host capability query.

const dxgi_format = @import("dxgi_format.zig");

pub const Verdict = enum {
    exact_typed_match,
    compatible_typeless_cast,
    typeless_view_format,
    incompatible_typed_view,
    unknown_resource_format,
    unknown_view_format,
};

/// Evaluate a resource/view format pair without coercing raw DXGI values.
/// Typed resources are kept exact. Typeless resources can be interpreted only
/// through a typed member of one of the format families modeled below.
pub fn validate(resource_format: u32, view_format: u32) Verdict {
    if (isTypelessResourceFormat(view_format)) return .typeless_view_format;
    if (!isKnownTypedOrPartialViewFormat(view_format)) return .unknown_view_format;

    if (!isKnownResourceFormat(resource_format)) return .unknown_resource_format;
    if (resource_format == view_format) return .exact_typed_match;
    if (familyContains(resource_format, view_format)) return .compatible_typeless_cast;
    return .incompatible_typed_view;
}

fn isTypelessResourceFormat(format: u32) bool {
    return switch (format) {
        dxgi_format.Dxgi.r16g16b16a16_typeless,
        dxgi_format.Dxgi.r8g8b8a8_typeless,
        dxgi_format.Dxgi.r32_typeless,
        dxgi_format.Dxgi.r24g8_typeless,
        dxgi_format.Dxgi.b8g8r8a8_typeless,
        => true,
        else => false,
    };
}

fn isKnownResourceFormat(format: u32) bool {
    return isTypelessResourceFormat(format) or switch (format) {
        dxgi_format.Dxgi.r16g16b16a16_float,
        dxgi_format.Dxgi.r16g16b16a16_unorm,
        dxgi_format.Dxgi.r16g16b16a16_uint,
        dxgi_format.Dxgi.r16g16b16a16_snorm,
        dxgi_format.Dxgi.r16g16b16a16_sint,
        dxgi_format.Dxgi.r8g8b8a8_unorm,
        dxgi_format.Dxgi.r8g8b8a8_unorm_srgb,
        dxgi_format.Dxgi.r8g8b8a8_uint,
        dxgi_format.Dxgi.r8g8b8a8_snorm,
        dxgi_format.Dxgi.r8g8b8a8_sint,
        dxgi_format.Dxgi.d32_float,
        dxgi_format.Dxgi.r32_float,
        dxgi_format.Dxgi.r32_uint,
        dxgi_format.Dxgi.r32_sint,
        dxgi_format.Dxgi.d24_unorm_s8_uint,
        dxgi_format.Dxgi.b8g8r8a8_unorm,
        dxgi_format.Dxgi.b8g8r8a8_unorm_srgb,
        => true,
        else => false,
    };
}

fn isKnownTypedOrPartialViewFormat(format: u32) bool {
    return isKnownResourceFormat(format) or switch (format) {
        dxgi_format.Dxgi.r24_unorm_x8_typeless,
        dxgi_format.Dxgi.x24_typeless_g8_uint,
        => true,
        else => false,
    };
}

fn familyContains(resource_format: u32, view_format: u32) bool {
    return switch (resource_format) {
        dxgi_format.Dxgi.r16g16b16a16_typeless => contains(view_format, &.{
            dxgi_format.Dxgi.r16g16b16a16_float,
            dxgi_format.Dxgi.r16g16b16a16_unorm,
            dxgi_format.Dxgi.r16g16b16a16_uint,
            dxgi_format.Dxgi.r16g16b16a16_snorm,
            dxgi_format.Dxgi.r16g16b16a16_sint,
        }),
        dxgi_format.Dxgi.r8g8b8a8_typeless => contains(view_format, &.{
            dxgi_format.Dxgi.r8g8b8a8_unorm,
            dxgi_format.Dxgi.r8g8b8a8_unorm_srgb,
            dxgi_format.Dxgi.r8g8b8a8_uint,
            dxgi_format.Dxgi.r8g8b8a8_snorm,
            dxgi_format.Dxgi.r8g8b8a8_sint,
        }),
        dxgi_format.Dxgi.r32_typeless => contains(view_format, &.{
            dxgi_format.Dxgi.d32_float,
            dxgi_format.Dxgi.r32_float,
            dxgi_format.Dxgi.r32_uint,
            dxgi_format.Dxgi.r32_sint,
        }),
        dxgi_format.Dxgi.r24g8_typeless => contains(view_format, &.{
            dxgi_format.Dxgi.d24_unorm_s8_uint,
            dxgi_format.Dxgi.r24_unorm_x8_typeless,
            dxgi_format.Dxgi.x24_typeless_g8_uint,
        }),
        dxgi_format.Dxgi.b8g8r8a8_typeless => contains(view_format, &.{
            dxgi_format.Dxgi.b8g8r8a8_unorm,
            dxgi_format.Dxgi.b8g8r8a8_unorm_srgb,
        }),
        else => false,
    };
}

fn contains(value: u32, values: []const u32) bool {
    for (values) |candidate| {
        if (candidate == value) return true;
    }
    return false;
}

test "recognized typeless resource families admit only listed typed views" {
    const families = [_]struct { resource: u32, views: []const u32 }{
        .{ .resource = dxgi_format.Dxgi.r16g16b16a16_typeless, .views = &.{
            dxgi_format.Dxgi.r16g16b16a16_float,
            dxgi_format.Dxgi.r16g16b16a16_unorm,
            dxgi_format.Dxgi.r16g16b16a16_uint,
            dxgi_format.Dxgi.r16g16b16a16_snorm,
            dxgi_format.Dxgi.r16g16b16a16_sint,
        } },
        .{ .resource = dxgi_format.Dxgi.r8g8b8a8_typeless, .views = &.{
            dxgi_format.Dxgi.r8g8b8a8_unorm,
            dxgi_format.Dxgi.r8g8b8a8_unorm_srgb,
            dxgi_format.Dxgi.r8g8b8a8_uint,
            dxgi_format.Dxgi.r8g8b8a8_snorm,
            dxgi_format.Dxgi.r8g8b8a8_sint,
        } },
        .{ .resource = dxgi_format.Dxgi.r32_typeless, .views = &.{
            dxgi_format.Dxgi.d32_float,
            dxgi_format.Dxgi.r32_float,
            dxgi_format.Dxgi.r32_uint,
            dxgi_format.Dxgi.r32_sint,
        } },
        .{ .resource = dxgi_format.Dxgi.r24g8_typeless, .views = &.{
            dxgi_format.Dxgi.d24_unorm_s8_uint,
            dxgi_format.Dxgi.r24_unorm_x8_typeless,
            dxgi_format.Dxgi.x24_typeless_g8_uint,
        } },
        .{ .resource = dxgi_format.Dxgi.b8g8r8a8_typeless, .views = &.{
            dxgi_format.Dxgi.b8g8r8a8_unorm,
            dxgi_format.Dxgi.b8g8r8a8_unorm_srgb,
        } },
    };

    for (families) |family| {
        for (family.views) |view| {
            try @import("std").testing.expectEqual(Verdict.compatible_typeless_cast, validate(family.resource, view));
        }
    }
}

test "typed resources remain exact and cannot silently change interpretation" {
    try @import("std").testing.expectEqual(
        Verdict.exact_typed_match,
        validate(dxgi_format.Dxgi.r8g8b8a8_unorm, dxgi_format.Dxgi.r8g8b8a8_unorm),
    );
    try @import("std").testing.expectEqual(
        Verdict.incompatible_typed_view,
        validate(dxgi_format.Dxgi.r8g8b8a8_unorm, dxgi_format.Dxgi.r8g8b8a8_unorm_srgb),
    );
    try @import("std").testing.expectEqual(
        Verdict.incompatible_typed_view,
        validate(dxgi_format.Dxgi.r8g8b8a8_typeless, dxgi_format.Dxgi.r32_float),
    );
}

test "a fully typeless format cannot be selected as a view format" {
    try @import("std").testing.expectEqual(
        Verdict.typeless_view_format,
        validate(dxgi_format.Dxgi.r8g8b8a8_typeless, dxgi_format.Dxgi.r8g8b8a8_typeless),
    );
}

test "partial typeless depth formats are retained as valid family view members" {
    try @import("std").testing.expectEqual(
        Verdict.compatible_typeless_cast,
        validate(dxgi_format.Dxgi.r24g8_typeless, dxgi_format.Dxgi.r24_unorm_x8_typeless),
    );
    try @import("std").testing.expectEqual(
        Verdict.compatible_typeless_cast,
        validate(dxgi_format.Dxgi.r24g8_typeless, dxgi_format.Dxgi.x24_typeless_g8_uint),
    );
    try @import("std").testing.expectEqual(
        Verdict.unknown_resource_format,
        validate(dxgi_format.Dxgi.r24_unorm_x8_typeless, dxgi_format.Dxgi.r24_unorm_x8_typeless),
    );
}

test "unknown resource and view values are reported without coercion" {
    try @import("std").testing.expectEqual(Verdict.unknown_view_format, validate(27, 0xdead_beef));
    try @import("std").testing.expectEqual(Verdict.unknown_resource_format, validate(0xdead_beef, 28));
}
