//! Conservative Vulkan layout planning for the backend-neutral D3D12 root
//! signature model. This produces binding numbers and push-constant ranges;
//! it does not create Vulkan objects or translate DXIL register references.

const std = @import("std");
const d3d12 = @import("d3d12_backend");
const root = d3d12.root_signature;

/// D3D12 descriptor ranges don't say whether the referenced resource is an
/// image or buffer. Keep this semantic class neutral until descriptor payload
/// decoding has selected the actual VkDescriptorType.
pub const DescriptorClass = enum {
    sampler,
    constant_buffer,
    read_only_resource,
    writable_resource,
};

pub const ResourceShape = enum {
    not_applicable,
    buffer,
    view_dependent,
};

pub const Stage = struct {
    pub const vertex: u32 = 0x0000_0001;
    pub const tessellation_control: u32 = 0x0000_0002;
    pub const tessellation_evaluation: u32 = 0x0000_0004;
    pub const geometry: u32 = 0x0000_0008;
    pub const fragment: u32 = 0x0000_0010;
    pub const compute: u32 = 0x0000_0020;
    pub const task: u32 = 0x0000_0040;
    pub const mesh: u32 = 0x0000_0080;
    pub const d3d12_known: u32 = vertex | tessellation_control | tessellation_evaluation |
        geometry | fragment | compute | task | mesh;
};

pub const Limits = struct {
    max_bindings: u32,
    max_descriptors_per_binding: u32,
    max_push_constant_bytes: u32,
    /// Vulkan shader-stage bits used by this PSO, not every stage the device
    /// can support. This narrows D3D12 ALL visibility to the active pipeline.
    active_shader_stages: u32,
    supported_shader_stages: u32,
    sampler_anisotropy_enabled: bool = false,
    max_sampler_anisotropy: f32 = 1,
    sampler_mirror_clamp_to_edge: bool = false,
};

pub const SamplerPlan = struct {
    min_filter: u32,
    mag_filter: u32,
    mipmap_mode: u32,
    address_u: u32,
    address_v: u32,
    address_w: u32,
    mip_lod_bias: f32,
    anisotropy_enable: bool,
    max_anisotropy: f32,
    compare_enable: bool,
    compare_op: u32,
    border_color: u32,
    min_lod: f32,
    max_lod: f32,
};

pub const DescriptorBinding = struct {
    binding: u32,
    descriptor_class: DescriptorClass,
    resource_shape: ResourceShape,
    descriptor_count: u32,
    stage_flags: u32,
    root_parameter_index: u32,
    range_index: ?u32,
    shader_register: u32,
    register_space: u32,
    table_offset: ?u32,
    immutable_sampler: ?SamplerPlan,
};

pub const PushConstantRange = struct {
    offset: u32,
    size: u32,
    stage_flags: u32,
    root_parameter_index: u32,
    shader_register: u32,
    register_space: u32,
};

pub const Layout = struct {
    descriptor_binding_count: u32,
    push_constant_range_count: u32,
    push_constant_bytes: u32,
    descriptor_set_count: u32,
    root_cost_dwords: u32,
    static_sampler_count: u32,
};

pub const Error = root.Error || error{
    OutputTooSmall,
    TooManyBindings,
    DescriptorLimitExceeded,
    UnboundedDescriptorRange,
    PushConstantLimitExceeded,
    UnsupportedRootSignatureFlag,
    VisibilityDeniedByRootFlags,
    UnsupportedShaderStage,
    EmptyPipelineStages,
    UnsupportedStaticSamplerFlags,
    UnsupportedSamplerFilter,
    UnsupportedSamplerAddressMode,
    UnsupportedSamplerFeature,
    InvalidStaticSampler,
    SamplerAnisotropyLimitExceeded,
};

/// Lower root-parameter metadata into one Vulkan set and sequential binding
/// numbers. Register/space identity remains attached to each binding for the
/// shader translator. Limits must come from the selected physical device.
/// Caller-provided scratch and output slices are checked before writing.
pub fn plan(
    description: root.Description,
    limits: Limits,
    expanded_scratch: []root.Binding,
    descriptors_out: []DescriptorBinding,
    push_constants_out: []PushConstantRange,
) Error!Layout {
    const summary = try root.analyze(description);
    if (limits.active_shader_stages == 0) return error.EmptyPipelineStages;
    if ((limits.active_shader_stages & ~Stage.d3d12_known) != 0 or
        (limits.active_shader_stages & ~limits.supported_shader_stages) != 0)
    {
        return error.UnsupportedShaderStage;
    }
    if (expanded_scratch.len < summary.binding_count) return error.OutputTooSmall;
    const expanded_count = try root.expand(description, expanded_scratch);

    if ((description.flags & (root.RootFlags.allow_stream_output |
        root.RootFlags.local_root_signature |
        root.RootFlags.directly_indexed_cbv_srv_uav |
        root.RootFlags.directly_indexed_sampler)) != 0)
    {
        return error.UnsupportedRootSignatureFlag;
    }

    var descriptor_count: usize = 0;
    var push_count: usize = 0;
    var push_bytes: u32 = 0;
    for (expanded_scratch[0..expanded_count]) |binding| {
        const stage_flags = try mapVisibility(binding.visibility_mask, description.flags, limits.active_shader_stages);
        if (stage_flags == 0) continue;
        if (binding.static_sampler) |sampler| _ = try makeSampler(sampler, limits);
        if (binding.kind == .root_constants) {
            push_count += 1;
            const size = std.math.mul(u32, binding.descriptor_count, 4) catch
                return error.PushConstantLimitExceeded;
            push_bytes = std.math.add(u32, push_bytes, size) catch
                return error.PushConstantLimitExceeded;
        } else {
            descriptor_count += 1;
            if (binding.descriptor_count == root.unbounded_range) return error.UnboundedDescriptorRange;
            if (binding.descriptor_count > limits.max_descriptors_per_binding) return error.DescriptorLimitExceeded;
        }
    }

    if (descriptor_count > limits.max_bindings) return error.TooManyBindings;
    if (descriptor_count > descriptors_out.len) return error.OutputTooSmall;
    if (push_count > push_constants_out.len) return error.OutputTooSmall;
    if (push_bytes > limits.max_push_constant_bytes) return error.PushConstantLimitExceeded;

    // Validate every stage mask before touching caller output. The data write
    // pass below can therefore only fail on invariants already checked here.
    for (expanded_scratch[0..expanded_count]) |binding| {
        const stage_flags = try mapVisibility(binding.visibility_mask, description.flags, limits.active_shader_stages);
        if (stage_flags == 0) continue;
        if ((stage_flags & ~limits.supported_shader_stages) != 0) return error.UnsupportedShaderStage;
    }

    var descriptor_index: u32 = 0;
    var push_offset: u32 = 0;
    var push_index: usize = 0;
    var static_sampler_count: u32 = 0;
    for (expanded_scratch[0..expanded_count]) |binding| {
        const stage_flags = mapVisibility(binding.visibility_mask, description.flags, limits.active_shader_stages) catch unreachable;
        if (stage_flags == 0) continue;

        if (binding.kind == .root_constants) {
            const size = binding.descriptor_count * 4;
            push_constants_out[push_index] = .{
                .offset = push_offset,
                .size = size,
                .stage_flags = stage_flags,
                .root_parameter_index = binding.parameter_index,
                .shader_register = binding.shader_register,
                .register_space = binding.register_space,
            };
            push_index += 1;
            push_offset += size;
            continue;
        }

        const immutable_sampler = if (binding.static_sampler) |sampler| blk: {
            static_sampler_count += 1;
            break :blk try makeSampler(sampler, limits);
        } else null;
        descriptors_out[descriptor_index] = .{
            .binding = descriptor_index,
            .descriptor_class = descriptorClass(binding),
            .resource_shape = resourceShape(binding),
            .descriptor_count = binding.descriptor_count,
            .stage_flags = stage_flags,
            .root_parameter_index = binding.parameter_index,
            .range_index = binding.range_index,
            .shader_register = binding.shader_register,
            .register_space = binding.register_space,
            .table_offset = binding.table_offset,
            .immutable_sampler = immutable_sampler,
        };
        descriptor_index += 1;
    }

    return .{
        .descriptor_binding_count = descriptor_index,
        .push_constant_range_count = @intCast(push_count),
        .push_constant_bytes = push_bytes,
        .descriptor_set_count = @intFromBool(descriptor_index != 0),
        .root_cost_dwords = summary.root_cost_dwords,
        .static_sampler_count = static_sampler_count,
    };
}

fn makeSampler(sampler: root.StaticSampler, limits: Limits) Error!SamplerPlan {
    if (sampler.flags != 0) return error.UnsupportedStaticSamplerFlags;
    if ((sampler.filter & ~@as(u32, 0x1ff)) != 0) return error.UnsupportedSamplerFilter;
    if (!std.math.isFinite(sampler.mip_lod_bias) or !std.math.isFinite(sampler.min_lod) or
        !std.math.isFinite(sampler.max_lod) or sampler.min_lod > sampler.max_lod)
    {
        return error.InvalidStaticSampler;
    }

    const reduction = sampler.filter & 0x180;
    const filter = sampler.filter & 0x7f;
    const comparison = switch (reduction) {
        0 => false,
        0x80 => true,
        else => return error.UnsupportedSamplerFilter,
    };

    const anisotropic = (filter & 0x40) != 0;
    const min_type = (filter >> 4) & 0x3;
    const mag_type = (filter >> 2) & 0x3;
    const mip_type = filter & 0x3;
    if (anisotropic) {
        if ((filter != 0x54 and filter != 0x55) or min_type != 1 or mag_type != 1) {
            return error.UnsupportedSamplerFilter;
        }
        if (!limits.sampler_anisotropy_enabled) return error.UnsupportedSamplerFeature;
        if (sampler.max_anisotropy == 0 or sampler.max_anisotropy > 16) return error.InvalidStaticSampler;
        const requested: f32 = @floatFromInt(sampler.max_anisotropy);
        if (!std.math.isFinite(limits.max_sampler_anisotropy) or limits.max_sampler_anisotropy < 1 or
            requested > limits.max_sampler_anisotropy)
        {
            return error.SamplerAnisotropyLimitExceeded;
        }
    } else if (min_type > 1 or mag_type > 1 or mip_type > 1) {
        return error.UnsupportedSamplerFilter;
    }

    const address_u = try mapAddressMode(sampler.address_u, limits);
    const address_v = try mapAddressMode(sampler.address_v, limits);
    const address_w = try mapAddressMode(sampler.address_w, limits);
    const comparison_op = try mapComparison(sampler.comparison_func);
    const border: u32 = switch (sampler.border_color) {
        0 => 0, // VK_BORDER_COLOR_FLOAT_TRANSPARENT_BLACK
        1 => 2, // VK_BORDER_COLOR_FLOAT_OPAQUE_BLACK
        2 => 4, // VK_BORDER_COLOR_FLOAT_OPAQUE_WHITE
        else => return error.InvalidStaticSampler,
    };

    return .{
        .min_filter = min_type,
        .mag_filter = mag_type,
        .mipmap_mode = mip_type,
        .address_u = address_u,
        .address_v = address_v,
        .address_w = address_w,
        .mip_lod_bias = sampler.mip_lod_bias,
        .anisotropy_enable = anisotropic,
        .max_anisotropy = if (anisotropic) @floatFromInt(sampler.max_anisotropy) else 1,
        .compare_enable = comparison,
        .compare_op = comparison_op,
        .border_color = border,
        .min_lod = sampler.min_lod,
        .max_lod = sampler.max_lod,
    };
}

fn mapAddressMode(mode: u32, limits: Limits) Error!u32 {
    return switch (mode) {
        1 => 0, // D3D12 WRAP -> VK_SAMPLER_ADDRESS_MODE_REPEAT
        2 => 1, // MIRROR -> MIRRORED_REPEAT
        3 => 2, // CLAMP -> CLAMP_TO_EDGE
        4 => 3, // BORDER -> CLAMP_TO_BORDER
        5 => if (limits.sampler_mirror_clamp_to_edge) 4 else error.UnsupportedSamplerFeature,
        else => error.UnsupportedSamplerAddressMode,
    };
}

fn mapComparison(function: u32) Error!u32 {
    return switch (function) {
        1 => 0, // NEVER
        2 => 1, // LESS
        3 => 2, // EQUAL
        4 => 3, // LESS_OR_EQUAL
        5 => 4, // GREATER
        6 => 5, // NOT_EQUAL
        7 => 6, // GREATER_OR_EQUAL
        8 => 7, // ALWAYS
        else => error.InvalidStaticSampler,
    };
}

fn descriptorClass(binding: root.Binding) DescriptorClass {
    return switch (binding.kind) {
        .cbv => .constant_buffer,
        .srv => .read_only_resource,
        .uav => .writable_resource,
        .sampler => .sampler,
        .root_constants => unreachable,
    };
}

fn resourceShape(binding: root.Binding) ResourceShape {
    return switch (binding.kind) {
        .cbv, .root_constants, .sampler => .not_applicable,
        // Root SRV/UAV descriptors are buffer-only. A table SRV/UAV can name
        // an image, buffer, or texel buffer; its typed view must be resolved
        // before selecting a concrete VkDescriptorType.
        .srv, .uav => if (binding.table_offset == null) .buffer else .view_dependent,
    };
}

fn mapVisibility(mask: u8, flags: u32, active_shader_stages: u32) Error!u32 {
    var stages: u32 = if (mask == 0x7f) Stage.d3d12_known else 0;
    if (mask != 0x7f) {
        if ((mask & (1 << 0)) != 0) stages |= Stage.vertex;
        if ((mask & (1 << 1)) != 0) stages |= Stage.tessellation_control;
        if ((mask & (1 << 2)) != 0) stages |= Stage.tessellation_evaluation;
        if ((mask & (1 << 3)) != 0) stages |= Stage.geometry;
        if ((mask & (1 << 4)) != 0) stages |= Stage.fragment;
        if ((mask & (1 << 5)) != 0) stages |= Stage.task;
        if ((mask & (1 << 6)) != 0) stages |= Stage.mesh;
    }

    if ((flags & root.RootFlags.deny_vertex_shader_root_access) != 0) stages &= ~Stage.vertex;
    if ((flags & root.RootFlags.deny_hull_shader_root_access) != 0) stages &= ~Stage.tessellation_control;
    if ((flags & root.RootFlags.deny_domain_shader_root_access) != 0) stages &= ~Stage.tessellation_evaluation;
    if ((flags & root.RootFlags.deny_geometry_shader_root_access) != 0) stages &= ~Stage.geometry;
    if ((flags & root.RootFlags.deny_pixel_shader_root_access) != 0) stages &= ~Stage.fragment;
    if ((flags & root.RootFlags.deny_amplification_shader_root_access) != 0) stages &= ~Stage.task;
    if ((flags & root.RootFlags.deny_mesh_shader_root_access) != 0) stages &= ~Stage.mesh;
    if (stages == 0) return error.VisibilityDeniedByRootFlags;
    return stages & active_shader_stages;
}

test "root tables and root descriptors become bounded set-zero bindings" {
    const ranges = [_]root.DescriptorRange{
        .{ .range_type = .cbv, .descriptor_count = 2, .base_register = 1, .register_space = 2 },
        .{ .range_type = .srv, .descriptor_count = 3, .base_register = 5, .register_space = 1, .table_offset = 8 },
    };
    const parameters = [_]root.Parameter{
        .{ .visibility = .pixel, .value = .{ .descriptor_table = &ranges } },
        .{ .visibility = .vertex, .value = .{ .descriptor = .{ .binding_kind = .uav, .shader_register = 4, .register_space = 3 } } },
    };
    var scratch: [3]root.Binding = undefined;
    var descriptors: [3]DescriptorBinding = undefined;
    var constants: [0]PushConstantRange = .{};
    const layout = try plan(.{ .parameters = &parameters }, .{
        .max_bindings = 8,
        .max_descriptors_per_binding = 16,
        .max_push_constant_bytes = 128,
        .active_shader_stages = Stage.vertex | Stage.fragment,
        .supported_shader_stages = Stage.d3d12_known,
    }, &scratch, &descriptors, &constants);
    try std.testing.expectEqual(@as(u32, 3), layout.descriptor_binding_count);
    try std.testing.expectEqual(@as(u32, 1), layout.descriptor_set_count);
    try std.testing.expectEqual(@as(u32, 0), descriptors[0].binding);
    try std.testing.expectEqual(DescriptorClass.constant_buffer, descriptors[0].descriptor_class);
    try std.testing.expectEqual(ResourceShape.view_dependent, descriptors[1].resource_shape);
    try std.testing.expectEqual(ResourceShape.buffer, descriptors[2].resource_shape);
    try std.testing.expectEqual(@as(u32, 8), descriptors[1].table_offset.?);
    try std.testing.expectEqual(Stage.fragment, descriptors[0].stage_flags);
    try std.testing.expectEqual(Stage.vertex, descriptors[2].stage_flags);
}

test "root constants become aligned ranges and account against device limit" {
    const parameters = [_]root.Parameter{
        .{ .visibility = .vertex, .value = .{ .constants = .{ .shader_register = 2, .register_space = 1, .value_count = 4 } } },
        .{ .visibility = .pixel, .value = .{ .constants = .{ .shader_register = 7, .value_count = 3 } } },
    };
    var scratch: [2]root.Binding = undefined;
    var descriptors: [0]DescriptorBinding = .{};
    var constants: [2]PushConstantRange = undefined;
    const layout = try plan(.{ .parameters = &parameters }, .{
        .max_bindings = 1,
        .max_descriptors_per_binding = 1,
        .max_push_constant_bytes = 64,
        .active_shader_stages = Stage.vertex | Stage.fragment,
        .supported_shader_stages = Stage.d3d12_known,
    }, &scratch, &descriptors, &constants);
    try std.testing.expectEqual(@as(u32, 28), layout.push_constant_bytes);
    try std.testing.expectEqual(@as(u32, 0), constants[0].offset);
    try std.testing.expectEqual(@as(u32, 16), constants[1].offset);
    try std.testing.expectEqual(@as(u32, 12), constants[1].size);
    try std.testing.expectError(error.PushConstantLimitExceeded, plan(.{ .parameters = &parameters }, .{
        .max_bindings = 1,
        .max_descriptors_per_binding = 1,
        .max_push_constant_bytes = 27,
        .active_shader_stages = Stage.vertex | Stage.fragment,
        .supported_shader_stages = Stage.d3d12_known,
    }, &scratch, &descriptors, &constants));
}

test "ALL visibility narrows to active PSO stages and drops unused root parameters" {
    const ranges = [_]root.DescriptorRange{.{ .range_type = .srv, .descriptor_count = 1, .base_register = 0 }};
    const parameters = [_]root.Parameter{
        .{ .visibility = .all, .value = .{ .descriptor_table = &ranges } },
        .{ .visibility = .pixel, .value = .{ .constants = .{ .shader_register = 1, .value_count = 4 } } },
    };
    var scratch: [2]root.Binding = undefined;
    var descriptors: [1]DescriptorBinding = undefined;
    var constants: [0]PushConstantRange = .{};
    const layout = try plan(.{ .parameters = &parameters }, .{
        .max_bindings = 4,
        .max_descriptors_per_binding = 4,
        .max_push_constant_bytes = 128,
        .active_shader_stages = Stage.vertex,
        .supported_shader_stages = Stage.vertex | Stage.fragment,
    }, &scratch, &descriptors, &constants);
    try std.testing.expectEqual(@as(u32, 1), layout.descriptor_binding_count);
    try std.testing.expectEqual(@as(u32, 0), layout.push_constant_range_count);
    try std.testing.expectEqual(Stage.vertex, descriptors[0].stage_flags);
}

test "unbounded ranges, unavailable stages, and unsupported root flags are refused" {
    const unbounded = [_]root.DescriptorRange{.{ .range_type = .srv, .descriptor_count = root.unbounded_range, .base_register = 0 }};
    const table = [_]root.Parameter{.{ .value = .{ .descriptor_table = &unbounded } }};
    var scratch: [1]root.Binding = undefined;
    var descriptors: [1]DescriptorBinding = undefined;
    var constants: [0]PushConstantRange = .{};
    const limits = Limits{ .max_bindings = 4, .max_descriptors_per_binding = 64, .max_push_constant_bytes = 64, .active_shader_stages = Stage.fragment, .supported_shader_stages = Stage.d3d12_known };
    try std.testing.expectError(error.UnboundedDescriptorRange, plan(.{ .parameters = &table }, limits, &scratch, &descriptors, &constants));

    const mesh = [_]root.Parameter{.{ .visibility = .mesh, .value = .{ .constants = .{ .shader_register = 0, .value_count = 1 } } }};
    var mesh_constants: [1]PushConstantRange = undefined;
    try std.testing.expectError(error.UnsupportedShaderStage, plan(.{ .parameters = &mesh }, .{
        .max_bindings = 0,
        .max_descriptors_per_binding = 0,
        .max_push_constant_bytes = 64,
        .active_shader_stages = Stage.mesh,
        .supported_shader_stages = Stage.vertex | Stage.compute,
    }, &scratch, &descriptors, &mesh_constants));

    const directly_indexed = root.RootFlags.directly_indexed_cbv_srv_uav;
    try std.testing.expectError(error.UnsupportedRootSignatureFlag, plan(.{ .parameters = &.{}, .flags = directly_indexed }, limits, &scratch, &descriptors, &constants));
}

test "static samplers become immutable sampler creation plans" {
    const samplers = [_]root.StaticSampler{.{
        .filter = 0x15,
        .shader_register = 6,
        .register_space = 2,
        .visibility = .pixel,
    }};
    var scratch: [1]root.Binding = undefined;
    var descriptors: [1]DescriptorBinding = undefined;
    var constants: [0]PushConstantRange = .{};
    const layout = try plan(.{ .parameters = &.{}, .static_samplers = &samplers }, .{
        .max_bindings = 4,
        .max_descriptors_per_binding = 4,
        .max_push_constant_bytes = 128,
        .active_shader_stages = Stage.fragment,
        .supported_shader_stages = Stage.d3d12_known,
    }, &scratch, &descriptors, &constants);
    try std.testing.expectEqual(@as(u32, 1), layout.static_sampler_count);
    try std.testing.expectEqual(DescriptorClass.sampler, descriptors[0].descriptor_class);
    try std.testing.expectEqual(ResourceShape.not_applicable, descriptors[0].resource_shape);
    try std.testing.expectEqual(@as(u32, 1), descriptors[0].immutable_sampler.?.min_filter);
    try std.testing.expectEqual(@as(u32, 1), descriptors[0].immutable_sampler.?.mag_filter);
    try std.testing.expectEqual(@as(u32, 1), descriptors[0].immutable_sampler.?.mipmap_mode);
    try std.testing.expectEqual(@as(u32, 6), descriptors[0].shader_register);
}

test "comparison, border, anisotropy, and mirror-once states are mapped with negotiated features" {
    const samplers = [_]root.StaticSampler{
        .{ .filter = 0x95, .address_u = 4, .comparison_func = 2, .border_color = 1, .shader_register = 0, .visibility = .pixel },
        .{ .filter = 0x55, .address_v = 5, .max_anisotropy = 4, .shader_register = 1, .visibility = .pixel },
    };
    var scratch: [2]root.Binding = undefined;
    var descriptors: [2]DescriptorBinding = undefined;
    var constants: [0]PushConstantRange = .{};
    const layout = try plan(.{ .parameters = &.{}, .static_samplers = &samplers }, .{
        .max_bindings = 4,
        .max_descriptors_per_binding = 4,
        .max_push_constant_bytes = 128,
        .active_shader_stages = Stage.fragment,
        .supported_shader_stages = Stage.d3d12_known,
        .sampler_anisotropy_enabled = true,
        .max_sampler_anisotropy = 8,
        .sampler_mirror_clamp_to_edge = true,
    }, &scratch, &descriptors, &constants);
    try std.testing.expectEqual(@as(u32, 2), layout.static_sampler_count);
    try std.testing.expect(descriptors[0].immutable_sampler.?.compare_enable);
    try std.testing.expectEqual(@as(u32, 1), descriptors[0].immutable_sampler.?.compare_op);
    try std.testing.expectEqual(@as(u32, 3), descriptors[0].immutable_sampler.?.address_u);
    try std.testing.expectEqual(@as(u32, 2), descriptors[0].immutable_sampler.?.border_color);
    try std.testing.expect(descriptors[1].immutable_sampler.?.anisotropy_enable);
    try std.testing.expectEqual(@as(f32, 4), descriptors[1].immutable_sampler.?.max_anisotropy);
    try std.testing.expectEqual(@as(u32, 4), descriptors[1].immutable_sampler.?.address_v);
}

test "samplers reject min-max filters, unsupported mirror modes, and anisotropy limits" {
    const one_sampler = [_]root.StaticSampler{.{ .shader_register = 0, .visibility = .pixel }};
    var scratch: [1]root.Binding = undefined;
    var descriptors: [1]DescriptorBinding = undefined;
    var constants: [0]PushConstantRange = .{};
    const base = Limits{
        .max_bindings = 4,
        .max_descriptors_per_binding = 4,
        .max_push_constant_bytes = 128,
        .active_shader_stages = Stage.fragment,
        .supported_shader_stages = Stage.d3d12_known,
    };
    var sampler = one_sampler;
    sampler[0].filter = 0x115;
    try std.testing.expectError(error.UnsupportedSamplerFilter, plan(.{ .parameters = &.{}, .static_samplers = &sampler }, base, &scratch, &descriptors, &constants));

    sampler[0] = .{ .shader_register = 0, .visibility = .pixel, .address_u = 5 };
    try std.testing.expectError(error.UnsupportedSamplerFeature, plan(.{ .parameters = &.{}, .static_samplers = &sampler }, base, &scratch, &descriptors, &constants));

    sampler[0] = .{ .shader_register = 0, .visibility = .pixel };
    sampler[0].flags = 1;
    try std.testing.expectError(error.UnsupportedStaticSamplerFlags, plan(.{ .parameters = &.{}, .static_samplers = &sampler }, base, &scratch, &descriptors, &constants));

    sampler[0] = .{ .shader_register = 0, .visibility = .pixel, .min_lod = 3, .max_lod = 2 };
    try std.testing.expectError(error.InvalidStaticSampler, plan(.{ .parameters = &.{}, .static_samplers = &sampler }, base, &scratch, &descriptors, &constants));

    sampler[0] = .{ .shader_register = 0, .visibility = .pixel, .filter = 0x400 };
    try std.testing.expectError(error.UnsupportedSamplerFilter, plan(.{ .parameters = &.{}, .static_samplers = &sampler }, base, &scratch, &descriptors, &constants));

    sampler[0] = .{ .shader_register = 0, .visibility = .pixel };
    const anisotropic = Limits{
        .max_bindings = 4,
        .max_descriptors_per_binding = 4,
        .max_push_constant_bytes = 128,
        .active_shader_stages = Stage.fragment,
        .supported_shader_stages = Stage.d3d12_known,
        .sampler_anisotropy_enabled = true,
        .max_sampler_anisotropy = 8,
    };
    try std.testing.expectError(error.SamplerAnisotropyLimitExceeded, plan(.{ .parameters = &.{}, .static_samplers = &sampler }, anisotropic, &scratch, &descriptors, &constants));
}

test "capacity and root-flag denied visibility fail before output mutation" {
    const parameters = [_]root.Parameter{.{ .visibility = .pixel, .value = .{ .descriptor = .{ .binding_kind = .cbv, .shader_register = 0 } } }};
    var scratch: [1]root.Binding = undefined;
    var descriptors: [0]DescriptorBinding = .{};
    var descriptor_slot: [1]DescriptorBinding = undefined;
    var constants: [0]PushConstantRange = .{};
    try std.testing.expectError(error.OutputTooSmall, plan(.{ .parameters = &parameters }, .{
        .max_bindings = 4,
        .max_descriptors_per_binding = 4,
        .max_push_constant_bytes = 128,
        .active_shader_stages = Stage.fragment,
        .supported_shader_stages = Stage.d3d12_known,
    }, &scratch, &descriptors, &constants));
    try std.testing.expectError(error.VisibilityDeniedByRootFlags, plan(.{ .parameters = &parameters, .flags = root.RootFlags.deny_pixel_shader_root_access }, .{
        .max_bindings = 4,
        .max_descriptors_per_binding = 4,
        .max_push_constant_bytes = 128,
        .active_shader_stages = Stage.fragment,
        .supported_shader_stages = Stage.d3d12_known,
    }, &scratch, &descriptor_slot, &constants));
}
