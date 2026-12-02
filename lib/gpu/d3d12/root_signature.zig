//! Backend-neutral D3D12 root-signature layout analysis.
//!
//! A Windows guest frontend can translate the guest's validated root
//! signature description into this model before a shader backend assigns
//! Metal argument-buffer or Vulkan descriptor bindings. The model contains no
//! host API handles and does not claim that a pipeline was created.

const std = @import("std");

pub const unbounded_range: u32 = std.math.maxInt(u32);
pub const append_offset: u32 = std.math.maxInt(u32);
pub const max_root_cost_dwords: u32 = 64;
pub const max_parameters: usize = 64;

pub const Visibility = enum(u32) {
    all = 0,
    vertex = 1,
    hull = 2,
    domain = 3,
    geometry = 4,
    pixel = 5,
    amplification = 6,
    mesh = 7,

    pub fn stageMask(self: Visibility) u8 {
        return switch (self) {
            .all => 0x7f,
            .vertex => 1 << 0,
            .hull => 1 << 1,
            .domain => 1 << 2,
            .geometry => 1 << 3,
            .pixel => 1 << 4,
            .amplification => 1 << 5,
            .mesh => 1 << 6,
        };
    }
};

pub const BindingKind = enum(u8) { cbv, srv, uav, sampler, root_constants };
pub const RangeType = enum(u32) { srv = 0, uav = 1, cbv = 2, sampler = 3 };

pub const RootFlags = struct {
    pub const allow_input_assembler_input_layout: u32 = 0x001;
    pub const deny_vertex_shader_root_access: u32 = 0x002;
    pub const deny_hull_shader_root_access: u32 = 0x004;
    pub const deny_domain_shader_root_access: u32 = 0x008;
    pub const deny_geometry_shader_root_access: u32 = 0x010;
    pub const deny_pixel_shader_root_access: u32 = 0x020;
    pub const allow_stream_output: u32 = 0x040;
    pub const local_root_signature: u32 = 0x080;
    pub const deny_amplification_shader_root_access: u32 = 0x100;
    pub const deny_mesh_shader_root_access: u32 = 0x200;
    pub const directly_indexed_cbv_srv_uav: u32 = 0x400;
    pub const directly_indexed_sampler: u32 = 0x800;
    pub const known: u32 = 0x0fff;
};

pub const RangeFlags = struct {
    pub const descriptors_volatile: u32 = 0x00001;
    pub const data_volatile: u32 = 0x00002;
    pub const data_static_while_set_at_execute: u32 = 0x00004;
    pub const data_static: u32 = 0x00008;
    pub const descriptors_static_keeping_buffer_bounds_checks: u32 = 0x10000;
    pub const known: u32 = 0x1000f;
};

pub const RootDescriptorFlags = struct {
    pub const data_volatile: u32 = 0x2;
    pub const data_static_while_set_at_execute: u32 = 0x4;
    pub const data_static: u32 = 0x8;
    pub const known: u32 = 0xe;
};

pub const DescriptorRange = struct {
    range_type: RangeType,
    descriptor_count: u32,
    base_register: u32,
    register_space: u32 = 0,
    flags: u32 = 0,
    table_offset: u32 = append_offset,
};

pub const RootDescriptor = struct {
    binding_kind: BindingKind,
    shader_register: u32,
    register_space: u32 = 0,
    flags: u32 = 0,
};

pub const RootConstants = struct {
    shader_register: u32,
    register_space: u32 = 0,
    value_count: u32,
};

pub const Parameter = struct {
    visibility: Visibility = .all,
    value: union(enum) {
        descriptor_table: []const DescriptorRange,
        constants: RootConstants,
        descriptor: RootDescriptor,
    },
};

pub const StaticSampler = struct {
    /// Raw D3D12 enum values are kept here so host adapters can map the full
    /// sampler state instead of treating register identity as sufficient.
    filter: u32 = 0x55, // D3D12_FILTER_ANISOTROPIC
    address_u: u32 = 1, // D3D12_TEXTURE_ADDRESS_MODE_WRAP
    address_v: u32 = 1,
    address_w: u32 = 1,
    mip_lod_bias: f32 = 0,
    max_anisotropy: u32 = 16,
    comparison_func: u32 = 4, // D3D12_COMPARISON_FUNC_LESS_EQUAL
    border_color: u32 = 2, // D3D12_STATIC_BORDER_COLOR_OPAQUE_WHITE
    min_lod: f32 = 0,
    max_lod: f32 = std.math.floatMax(f32),
    shader_register: u32,
    register_space: u32 = 0,
    visibility: Visibility = .all,
    flags: u32 = 0,
};

pub const Description = struct {
    parameters: []const Parameter,
    static_samplers: []const StaticSampler = &.{},
    flags: u32 = 0,
};

pub const Binding = struct {
    parameter_index: u32,
    range_index: ?u32 = null,
    kind: BindingKind,
    shader_register: u32,
    register_space: u32,
    descriptor_count: u32 = 1,
    table_offset: ?u32 = null,
    visibility_mask: u8,
    flags: u32 = 0,
    static_sampler: ?StaticSampler = null,
};

pub const Summary = struct {
    root_cost_dwords: u32 = 0,
    parameter_count: u32 = 0,
    table_range_count: u32 = 0,
    static_sampler_count: u32 = 0,
    binding_count: u32 = 0,
    flags: u32 = 0,
};

pub const Error = error{
    TooManyParameters,
    TooManyBindings,
    UnknownRootFlags,
    RootSignatureCostExceeded,
    EmptyDescriptorTable,
    EmptyDescriptorRange,
    EmptyRootConstants,
    InvalidRootDescriptorKind,
    UnknownRootDescriptorFlags,
    UnknownRangeFlags,
    RangeRegisterOverflow,
    RangeTableOffsetOverflow,
    UnboundedRangeMustBeLast,
    OutputTooSmall,
};

/// Validate the D3D12 root signature limits and return its portable layout
/// summary. Range and register values remain guest values; backend-specific
/// binding limits must be checked separately after device negotiation.
pub fn analyze(description: Description) Error!Summary {
    if (description.parameters.len > max_parameters) return error.TooManyParameters;
    if ((description.flags & ~RootFlags.known) != 0) return error.UnknownRootFlags;
    if (description.static_samplers.len > 4096) return error.TooManyBindings;

    var summary = Summary{
        .parameter_count = @intCast(description.parameters.len),
        .static_sampler_count = @intCast(description.static_samplers.len),
        .flags = description.flags,
    };

    for (description.parameters) |parameter| {
        switch (parameter.value) {
            .descriptor_table => |ranges| {
                if (ranges.len == 0) return error.EmptyDescriptorTable;
                if (ranges.len > 4096) return error.TooManyBindings;
                summary.root_cost_dwords += 1;
                summary.binding_count += @intCast(ranges.len);
                summary.table_range_count += @intCast(ranges.len);
                try validateRanges(ranges);
            },
            .constants => |constants| {
                if (constants.value_count == 0) return error.EmptyRootConstants;
                summary.root_cost_dwords = std.math.add(u32, summary.root_cost_dwords, constants.value_count) catch
                    return error.RootSignatureCostExceeded;
                summary.binding_count += 1;
            },
            .descriptor => |descriptor| {
                if (descriptor.binding_kind == .sampler or descriptor.binding_kind == .root_constants) {
                    return error.InvalidRootDescriptorKind;
                }
                if ((descriptor.flags & ~RootDescriptorFlags.known) != 0) return error.UnknownRootDescriptorFlags;
                summary.root_cost_dwords += 2;
                summary.binding_count += 1;
            },
        }
        if (summary.root_cost_dwords > max_root_cost_dwords) return error.RootSignatureCostExceeded;
    }
    summary.binding_count += @intCast(description.static_samplers.len);
    return summary;
}

/// Expand the logical bindings into caller-owned storage. `analyze` is run
/// first, so an undersized output buffer is rejected before any element is
/// written.
pub fn expand(description: Description, output: []Binding) Error!usize {
    const summary = try analyze(description);
    if (output.len < summary.binding_count) return error.OutputTooSmall;

    var out_index: usize = 0;
    for (description.parameters, 0..) |parameter, parameter_index| {
        const param: u32 = @intCast(parameter_index);
        const visibility = parameter.visibility.stageMask();
        switch (parameter.value) {
            .descriptor_table => |ranges| {
                var append_cursor: u32 = 0;
                for (ranges, 0..) |range, range_index| {
                    const offset = if (range.table_offset == append_offset) append_cursor else range.table_offset;
                    output[out_index] = .{
                        .parameter_index = param,
                        .range_index = @intCast(range_index),
                        .kind = bindingKind(range.range_type),
                        .shader_register = range.base_register,
                        .register_space = range.register_space,
                        .descriptor_count = range.descriptor_count,
                        .table_offset = offset,
                        .visibility_mask = visibility,
                        .flags = range.flags,
                    };
                    out_index += 1;
                    if (range.descriptor_count == unbounded_range) {
                        append_cursor = unbounded_range;
                    } else {
                        append_cursor = offset + range.descriptor_count;
                    }
                }
            },
            .constants => |constants| {
                output[out_index] = .{
                    .parameter_index = param,
                    .kind = .root_constants,
                    .shader_register = constants.shader_register,
                    .register_space = constants.register_space,
                    .descriptor_count = constants.value_count,
                    .visibility_mask = visibility,
                };
                out_index += 1;
            },
            .descriptor => |descriptor| {
                output[out_index] = .{
                    .parameter_index = param,
                    .kind = descriptor.binding_kind,
                    .shader_register = descriptor.shader_register,
                    .register_space = descriptor.register_space,
                    .visibility_mask = visibility,
                    .flags = descriptor.flags,
                };
                out_index += 1;
            },
        }
    }
    for (description.static_samplers) |sampler| {
        output[out_index] = .{
            .parameter_index = std.math.maxInt(u32),
            .kind = .sampler,
            .shader_register = sampler.shader_register,
            .register_space = sampler.register_space,
            .visibility_mask = sampler.visibility.stageMask(),
            .flags = sampler.flags,
            .static_sampler = sampler,
        };
        out_index += 1;
    }
    return out_index;
}

fn validateRanges(ranges: []const DescriptorRange) Error!void {
    var append_cursor: u32 = 0;
    for (ranges, 0..) |range, index| {
        if (range.descriptor_count == 0) return error.EmptyDescriptorRange;
        if ((range.flags & ~RangeFlags.known) != 0) return error.UnknownRangeFlags;
        if (range.descriptor_count == unbounded_range and index + 1 != ranges.len) {
            return error.UnboundedRangeMustBeLast;
        }
        _ = std.math.add(u32, range.base_register, range.descriptor_count) catch {
            if (range.descriptor_count != unbounded_range) return error.RangeRegisterOverflow;
        };
        const offset = if (range.table_offset == append_offset) append_cursor else range.table_offset;
        if (range.descriptor_count == unbounded_range) {
            append_cursor = unbounded_range;
        } else {
            append_cursor = std.math.add(u32, offset, range.descriptor_count) catch return error.RangeTableOffsetOverflow;
        }
    }
}

fn bindingKind(range_type: RangeType) BindingKind {
    return switch (range_type) {
        .cbv => .cbv,
        .srv => .srv,
        .uav => .uav,
        .sampler => .sampler,
    };
}

test "root signature expansion retains table offsets, register spaces and shader visibility" {
    const ranges = [_]DescriptorRange{
        .{ .range_type = .cbv, .descriptor_count = 2, .base_register = 0, .register_space = 1 },
        .{ .range_type = .srv, .descriptor_count = 4, .base_register = 3, .register_space = 2, .table_offset = 8 },
        .{ .range_type = .sampler, .descriptor_count = unbounded_range, .base_register = 0 },
    };
    const parameters = [_]Parameter{
        .{ .value = .{ .descriptor_table = &ranges } },
        .{ .value = .{ .constants = .{ .shader_register = 5, .register_space = 2, .value_count = 4 } } },
        .{ .visibility = .vertex, .value = .{ .descriptor = .{ .binding_kind = .uav, .shader_register = 7, .register_space = 3 } } },
    };
    const samplers = [_]StaticSampler{.{ .shader_register = 9, .register_space = 4, .visibility = .pixel }};
    const description = Description{ .parameters = &parameters, .static_samplers = &samplers };
    const summary = try analyze(description);
    try std.testing.expectEqual(@as(u32, 7), summary.root_cost_dwords);
    try std.testing.expectEqual(@as(u32, 6), summary.binding_count);
    var bindings: [6]Binding = undefined;
    try std.testing.expectEqual(@as(usize, 6), try expand(description, &bindings));
    try std.testing.expectEqual(@as(?u32, 0), bindings[0].table_offset);
    try std.testing.expectEqual(@as(?u32, 8), bindings[1].table_offset);
    try std.testing.expectEqual(unbounded_range, bindings[2].descriptor_count);
    try std.testing.expectEqual(BindingKind.root_constants, bindings[3].kind);
    try std.testing.expectEqual(BindingKind.uav, bindings[4].kind);
    try std.testing.expectEqual(@as(u8, 1 << 0), bindings[4].visibility_mask);
    try std.testing.expectEqual(@as(u8, 1 << 4), bindings[5].visibility_mask);
}

test "root signature cost and malformed table ranges fail closed" {
    const too_many_constants = [_]Parameter{.{ .value = .{ .constants = .{ .shader_register = 0, .value_count = 65 } } }};
    try std.testing.expectError(error.RootSignatureCostExceeded, analyze(.{ .parameters = &too_many_constants }));
    try std.testing.expectError(error.EmptyDescriptorTable, analyze(.{ .parameters = &.{.{ .value = .{ .descriptor_table = &.{} } }} }));
    try std.testing.expectError(error.UnboundedRangeMustBeLast, analyze(.{ .parameters = &.{.{ .value = .{ .descriptor_table = &.{
        .{ .range_type = .srv, .descriptor_count = unbounded_range, .base_register = 0 },
        .{ .range_type = .uav, .descriptor_count = 1, .base_register = 0 },
    } } }} }));
    try std.testing.expectError(error.UnknownRootFlags, analyze(.{ .parameters = &.{}, .flags = 0x8000_0000 }));
}

test "expansion checks output capacity before writing bindings" {
    const parameters = [_]Parameter{
        .{ .value = .{ .descriptor = .{ .binding_kind = .cbv, .shader_register = 0 } } },
    };
    var output: [0]Binding = .{};
    try std.testing.expectError(error.OutputTooSmall, expand(.{ .parameters = &parameters }, &output));
}
