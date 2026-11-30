//! D3D12 graphics fixed-function state to Vulkan pipeline-state plan.
//!
//! The planner consumes already decoded guest descriptions and selected-device
//! feature/format facts. It returns values only; it does not create a Vulkan
//! pipeline or infer the guest's dynamic input layout, blend factor, viewport,
//! stencil reference, shader linkage, or command-list state.

const std = @import("std");
const d3d12 = @import("d3d12_backend");
const resource_plan = @import("d3d12_resource_plan");
const state = d3d12.pipeline_state;
const formats = d3d12.dxgi_format;
const linkage = d3d12.pipeline_linkage;

pub const Vk = struct {
    pub const format_undefined: u32 = 0;
    pub const format_r8g8b8a8_unorm: u32 = 37;
    pub const format_b8g8r8a8_unorm: u32 = 44;
    pub const format_r16g16b16a16_sfloat: u32 = 97;
    pub const format_r32_uint: u32 = 98;
    pub const format_d24_unorm_s8_uint: u32 = 129;
    pub const format_d32_sfloat: u32 = 126;

    pub const topology_point_list: u32 = 0;
    pub const topology_line_list: u32 = 1;
    pub const topology_line_strip: u32 = 2;
    pub const topology_triangle_list: u32 = 3;
    pub const topology_triangle_strip: u32 = 4;
    pub const topology_line_list_adjacency: u32 = 6;
    pub const topology_line_strip_adjacency: u32 = 7;
    pub const topology_triangle_list_adjacency: u32 = 8;
    pub const topology_triangle_strip_adjacency: u32 = 9;
    pub const topology_patch_list: u32 = 10;

    pub const polygon_fill: u32 = 0;
    pub const polygon_line: u32 = 1;
    pub const cull_none: u32 = 0;
    pub const cull_front: u32 = 1;
    pub const cull_back: u32 = 2;
    pub const front_clockwise: u32 = 0;
    pub const front_counter_clockwise: u32 = 1;

    pub const blend_zero: u32 = 0;
    pub const blend_one: u32 = 1;
    pub const blend_src_color: u32 = 2;
    pub const blend_one_minus_src_color: u32 = 3;
    pub const blend_dst_color: u32 = 4;
    pub const blend_one_minus_dst_color: u32 = 5;
    pub const blend_src_alpha: u32 = 6;
    pub const blend_one_minus_src_alpha: u32 = 7;
    pub const blend_dst_alpha: u32 = 8;
    pub const blend_one_minus_dst_alpha: u32 = 9;
    pub const blend_constant_color: u32 = 10;
    pub const blend_one_minus_constant_color: u32 = 11;
    pub const blend_constant_alpha: u32 = 12;
    pub const blend_one_minus_constant_alpha: u32 = 13;
    pub const blend_src_alpha_saturate: u32 = 14;
    pub const blend_src1_color: u32 = 15;
    pub const blend_one_minus_src1_color: u32 = 16;
    pub const blend_src1_alpha: u32 = 17;
    pub const blend_one_minus_src1_alpha: u32 = 18;

    pub const blend_op_add: u32 = 0;
    pub const blend_op_subtract: u32 = 1;
    pub const blend_op_reverse_subtract: u32 = 2;
    pub const blend_op_min: u32 = 3;
    pub const blend_op_max: u32 = 4;

    pub const logic_clear: u32 = 0;
    pub const logic_and: u32 = 1;
    pub const logic_and_reverse: u32 = 2;
    pub const logic_copy: u32 = 3;
    pub const logic_and_inverted: u32 = 4;
    pub const logic_noop: u32 = 5;
    pub const logic_xor: u32 = 6;
    pub const logic_or: u32 = 7;
    pub const logic_nor: u32 = 8;
    pub const logic_equivalent: u32 = 9;
    pub const logic_invert: u32 = 10;
    pub const logic_or_reverse: u32 = 11;
    pub const logic_copy_inverted: u32 = 12;
    pub const logic_or_inverted: u32 = 13;
    pub const logic_nand: u32 = 14;
    pub const logic_set: u32 = 15;

    pub const compare_never: u32 = 0;
    pub const compare_less: u32 = 1;
    pub const compare_equal: u32 = 2;
    pub const compare_less_equal: u32 = 3;
    pub const compare_greater: u32 = 4;
    pub const compare_not_equal: u32 = 5;
    pub const compare_greater_equal: u32 = 6;
    pub const compare_always: u32 = 7;

    pub const stencil_keep: u32 = 0;
    pub const stencil_zero: u32 = 1;
    pub const stencil_replace: u32 = 2;
    pub const stencil_increment_clamp: u32 = 3;
    pub const stencil_decrement_clamp: u32 = 4;
    pub const stencil_invert: u32 = 5;
    pub const stencil_increment_wrap: u32 = 6;
    pub const stencil_decrement_wrap: u32 = 7;
};

pub const Features = struct {
    /// Vulkan VkSampleCountFlagBits mask, queried for the target attachments.
    sample_counts: u32 = 1,
    color_attachment_formats: []const u32,
    blendable_color_attachment_formats: []const u32 = &.{},
    depth_stencil_formats: []const u32,
    fill_mode_non_solid: bool = false,
    depth_clamp: bool = false,
    depth_bias_clamp: bool = false,
    logic_op: bool = false,
    dual_src_blend: bool = false,
    geometry_shader: bool = false,
    tessellation_shader: bool = false,
};

pub const BlendAttachment = struct {
    blend_enable: bool,
    source_color: u32,
    destination_color: u32,
    color_operation: u32,
    source_alpha: u32,
    destination_alpha: u32,
    alpha_operation: u32,
    color_write_mask: u32,
};

pub const Rasterization = struct {
    polygon_mode: u32,
    cull_mode: u32,
    front_face: u32,
    depth_clamp_enable: bool,
    depth_bias_enable: bool,
    depth_bias_constant_factor: f32,
    depth_bias_clamp: f32,
    depth_bias_slope_factor: f32,
};

pub const Multisample = struct {
    rasterization_samples: u32,
    alpha_to_coverage_enable: bool,
    alpha_to_one_enable: bool,
    sample_mask: u32,
};

pub const StencilFace = struct {
    fail_operation: u32,
    pass_operation: u32,
    depth_fail_operation: u32,
    compare_operation: u32,
    compare_mask: u32,
    write_mask: u32,
};

pub const DepthStencil = struct {
    depth_test_enable: bool,
    depth_write_enable: bool,
    depth_compare_operation: u32,
    stencil_test_enable: bool,
    front: StencilFace,
    back: StencilFace,
    stencil_reference_is_dynamic: bool,
};

pub const Plan = struct {
    primitive_topology: u32,
    primitive_restart_enable: bool,
    patch_control_points: u8,
    render_target_count: u8,
    color_formats: [8]u32,
    depth_stencil_format: u32,
    logic_op_enable: bool,
    logic_operation: u32,
    blend_constants_are_dynamic: bool,
    rasterization: Rasterization,
    multisample: Multisample,
    depth_stencil: DepthStencil,
};

pub const Error = error{
    TooManyRenderTargets,
    EmptyOrUnsupportedTopology,
    TopologyTypeMismatch,
    InvalidStripCut,
    StripCutRequiresStripTopology,
    AdjacencyRequiresGeometryShader,
    TessellationStagesRequired,
    UnsupportedShaderStage,
    UnsupportedRenderTargetFormat,
    UnsupportedDepthStencilFormat,
    RenderTargetFormatNotSupportedByDevice,
    DepthFormatNotSupportedByDevice,
    DepthStencilFormatRequired,
    StencilFormatRequired,
    UnsupportedSampleCount,
    UnsupportedSampleQuality,
    UnsupportedFillMode,
    UnsupportedCullMode,
    NonFiniteRasterizerValue,
    UnsupportedDepthClipMode,
    UnsupportedDepthBiasClamp,
    UnsupportedForcedSampleCount,
    UnsupportedConservativeRasterization,
    UnsupportedLineRasterization,
    UnsupportedBlendFactor,
    UnsupportedBlendOperation,
    UnsupportedLogicOperation,
    InvalidBlendState,
    UnsupportedLogicOperationFeature,
    UnsupportedDualSourceBlend,
    BlendUnsupportedForFormat,
    DualSourceBlendTargetUnsupported,
    UnsupportedComparisonFunction,
    UnsupportedStencilOperation,
    InvalidColorWriteMask,
    OutputTooSmall,
};

/// Plan one D3D12 graphics PSO for a specific IA topology and selected host
/// device. Format support must come from vkGetPhysicalDeviceFormatProperties
/// for the negotiated adapter; an unlisted format is refused. The caller
/// supplies output storage so malformed guest counts cannot allocate memory.
pub fn plan(
    description: state.Description,
    topology: u32,
    strip_cut: u32,
    shader_stages: u16,
    features: Features,
    attachments_out: []BlendAttachment,
) Error!Plan {
    if (description.render_target_count > 8) return error.TooManyRenderTargets;
    if (attachments_out.len < description.render_target_count) return error.OutputTooSmall;

    const topology_plan = try mapTopology(description.primitive_topology_type, topology, strip_cut, shader_stages, features);
    const sample_count = description.sample_count;
    if (!validSampleCount(sample_count) or (features.sample_counts & sample_count) == 0) return error.UnsupportedSampleCount;
    if (description.sample_quality != 0) return error.UnsupportedSampleQuality;

    var color_formats = [_]u32{Vk.format_undefined} ** 8;
    for (0..description.render_target_count) |index| {
        const host_format = try mapColorFormat(description.render_target_formats[index]);
        if (!contains(features.color_attachment_formats, host_format)) return error.RenderTargetFormatNotSupportedByDevice;
        const target = blendTarget(description.blend, index);
        if (target.blend_enable and !contains(features.blendable_color_attachment_formats, host_format)) {
            return error.BlendUnsupportedForFormat;
        }
        if (target.blend_enable and usesDualSourceBlend(target) and index != 0) return error.DualSourceBlendTargetUnsupported;
        color_formats[index] = host_format;
    }

    const depth_format = if (description.depth_stencil_format == formats.Dxgi.unknown)
        Vk.format_undefined
    else
        try mapDepthFormat(description.depth_stencil_format);
    if (depth_format != Vk.format_undefined and !contains(features.depth_stencil_formats, depth_format)) {
        return error.DepthFormatNotSupportedByDevice;
    }
    if ((description.depth_stencil.depth_enable or description.depth_stencil.stencil_enable) and
        depth_format == Vk.format_undefined) return error.DepthStencilFormatRequired;
    if (description.depth_stencil.stencil_enable and depth_format != Vk.format_d24_unorm_s8_uint) {
        return error.StencilFormatRequired;
    }

    const rasterization = try mapRasterizer(description.rasterizer, topology, sample_count, features);
    const depth_stencil = try mapDepthStencil(description.depth_stencil, depth_format);
    const blend_plan = try validateBlend(description.blend, description.render_target_count, features);

    var attachment_index: usize = 0;
    while (attachment_index < description.render_target_count) : (attachment_index += 1) {
        const target = blendTarget(description.blend, attachment_index);
        if (target.write_mask & ~@as(u8, 0x0f) != 0) return error.InvalidColorWriteMask;
        // Validate all enums before writing any caller output.
        _ = try mapBlendFactor(target.source_color, features, target.blend_enable);
        _ = try mapBlendFactor(target.destination_color, features, target.blend_enable);
        _ = try mapBlendFactor(target.source_alpha, features, target.blend_enable);
        _ = try mapBlendFactor(target.destination_alpha, features, target.blend_enable);
        _ = try mapBlendOperation(target.color_operation);
        _ = try mapBlendOperation(target.alpha_operation);
    }

    for (0..description.render_target_count) |index| {
        const target = blendTarget(description.blend, index);
        attachments_out[index] = .{
            .blend_enable = target.blend_enable,
            .source_color = if (target.blend_enable) mapBlendFactor(target.source_color, features, true) catch unreachable else Vk.blend_one,
            .destination_color = if (target.blend_enable) mapBlendFactor(target.destination_color, features, true) catch unreachable else Vk.blend_zero,
            .color_operation = if (target.blend_enable) mapBlendOperation(target.color_operation) catch unreachable else Vk.blend_op_add,
            .source_alpha = if (target.blend_enable) mapBlendFactor(target.source_alpha, features, true) catch unreachable else Vk.blend_one,
            .destination_alpha = if (target.blend_enable) mapBlendFactor(target.destination_alpha, features, true) catch unreachable else Vk.blend_zero,
            .alpha_operation = if (target.blend_enable) mapBlendOperation(target.alpha_operation) catch unreachable else Vk.blend_op_add,
            .color_write_mask = target.write_mask,
        };
    }

    const sample_mask = if (sample_count == 32) description.sample_mask else description.sample_mask & ((@as(u32, 1) << @as(u5, @intCast(sample_count))) - 1);
    return .{
        .primitive_topology = topology_plan.vk_topology,
        .primitive_restart_enable = topology_plan.primitive_restart,
        .patch_control_points = topology_plan.patch_control_points,
        .render_target_count = @intCast(description.render_target_count),
        .color_formats = color_formats,
        .depth_stencil_format = depth_format,
        .logic_op_enable = blend_plan.logic_op_enable,
        .logic_operation = blend_plan.logic_operation,
        .blend_constants_are_dynamic = blend_plan.blend_constants_dynamic,
        .rasterization = rasterization,
        .multisample = .{
            .rasterization_samples = sample_count,
            .alpha_to_coverage_enable = description.blend.alpha_to_coverage,
            .alpha_to_one_enable = false,
            .sample_mask = sample_mask,
        },
        .depth_stencil = depth_stencil,
    };
}

const TopologyPlan = struct { vk_topology: u32, primitive_restart: bool, patch_control_points: u8 = 0 };

fn mapTopology(
    topology_type: u32,
    topology: u32,
    strip_cut: u32,
    shader_stages: u16,
    features: Features,
) Error!TopologyPlan {
    const mapped = switch (topology) {
        state.PrimitiveTopology.point_list => TopologyPlan{ .vk_topology = Vk.topology_point_list, .primitive_restart = false },
        state.PrimitiveTopology.line_list => TopologyPlan{ .vk_topology = Vk.topology_line_list, .primitive_restart = false },
        state.PrimitiveTopology.line_strip => TopologyPlan{ .vk_topology = Vk.topology_line_strip, .primitive_restart = strip_cut != state.StripCut.disabled },
        state.PrimitiveTopology.triangle_list => TopologyPlan{ .vk_topology = Vk.topology_triangle_list, .primitive_restart = false },
        state.PrimitiveTopology.triangle_strip => TopologyPlan{ .vk_topology = Vk.topology_triangle_strip, .primitive_restart = strip_cut != state.StripCut.disabled },
        state.PrimitiveTopology.line_list_adjacency => TopologyPlan{ .vk_topology = Vk.topology_line_list_adjacency, .primitive_restart = false },
        state.PrimitiveTopology.line_strip_adjacency => TopologyPlan{ .vk_topology = Vk.topology_line_strip_adjacency, .primitive_restart = strip_cut != state.StripCut.disabled },
        state.PrimitiveTopology.triangle_list_adjacency => TopologyPlan{ .vk_topology = Vk.topology_triangle_list_adjacency, .primitive_restart = false },
        state.PrimitiveTopology.triangle_strip_adjacency => TopologyPlan{ .vk_topology = Vk.topology_triangle_strip_adjacency, .primitive_restart = strip_cut != state.StripCut.disabled },
        else => if (topology >= state.PrimitiveTopology.patch_list_1 and topology <= state.PrimitiveTopology.patch_list_32)
            TopologyPlan{
                .vk_topology = Vk.topology_patch_list,
                .primitive_restart = false,
                .patch_control_points = @intCast(topology - state.PrimitiveTopology.patch_list_1 + 1),
            }
        else
            return error.EmptyOrUnsupportedTopology,
    };

    if (strip_cut > state.StripCut.value_0xffff_ffff) return error.InvalidStripCut;
    if (mapped.primitive_restart and strip_cut == state.StripCut.disabled) return error.InvalidStripCut;
    if (!mapped.primitive_restart and strip_cut != state.StripCut.disabled) return error.StripCutRequiresStripTopology;
    if (topologyType(topology) != topology_type) return error.TopologyTypeMismatch;

    if (isAdjacency(topology)) {
        if (!features.geometry_shader or (shader_stages & stageBit(.geometry)) == 0) return error.AdjacencyRequiresGeometryShader;
    }
    if (mapped.patch_control_points != 0) {
        if (!features.tessellation_shader or
            (shader_stages & stageBit(.hull)) == 0 or
            (shader_stages & stageBit(.domain)) == 0) return error.TessellationStagesRequired;
    }
    const unsupported_guest_stages = stageBit(.mesh) | stageBit(.amplification) | stageBit(.compute);
    if ((shader_stages & unsupported_guest_stages) != 0) return error.UnsupportedShaderStage;
    return mapped;
}

fn topologyType(topology: u32) u32 {
    return switch (topology) {
        state.PrimitiveTopology.point_list => state.PrimitiveTopologyType.point,
        state.PrimitiveTopology.line_list,
        state.PrimitiveTopology.line_strip,
        state.PrimitiveTopology.line_list_adjacency,
        state.PrimitiveTopology.line_strip_adjacency,
        => state.PrimitiveTopologyType.line,
        state.PrimitiveTopology.triangle_list,
        state.PrimitiveTopology.triangle_strip,
        state.PrimitiveTopology.triangle_fan,
        state.PrimitiveTopology.triangle_list_adjacency,
        state.PrimitiveTopology.triangle_strip_adjacency,
        => state.PrimitiveTopologyType.triangle,
        else => if (topology >= state.PrimitiveTopology.patch_list_1 and topology <= state.PrimitiveTopology.patch_list_32)
            state.PrimitiveTopologyType.patch
        else
            state.PrimitiveTopologyType.undefined_topology,
    };
}

fn isAdjacency(topology: u32) bool {
    return topology >= state.PrimitiveTopology.line_list_adjacency and
        topology <= state.PrimitiveTopology.triangle_strip_adjacency;
}

fn mapRasterizer(
    rasterizer: state.RasterizerDescription,
    topology: u32,
    sample_count: u32,
    features: Features,
) Error!Rasterization {
    const polygon_mode = switch (rasterizer.fill_mode) {
        state.FillMode.solid => Vk.polygon_fill,
        state.FillMode.wireframe => if (features.fill_mode_non_solid) Vk.polygon_line else return error.UnsupportedFillMode,
        else => return error.UnsupportedFillMode,
    };
    const cull_mode = switch (rasterizer.cull_mode) {
        state.CullMode.none => Vk.cull_none,
        state.CullMode.front => Vk.cull_front,
        state.CullMode.back => Vk.cull_back,
        else => return error.UnsupportedCullMode,
    };
    if (!std.math.isFinite(rasterizer.depth_bias_clamp) or
        !std.math.isFinite(rasterizer.slope_scaled_depth_bias)) return error.NonFiniteRasterizerValue;
    if (!rasterizer.depth_clip_enable and !features.depth_clamp) return error.UnsupportedDepthClipMode;
    if (rasterizer.depth_bias_clamp != 0 and !features.depth_bias_clamp) return error.UnsupportedDepthBiasClamp;
    if (rasterizer.forced_sample_count != 0) return error.UnsupportedForcedSampleCount;
    if (rasterizer.conservative_rasterization != 0) return error.UnsupportedConservativeRasterization;
    const line_topology = topology == state.PrimitiveTopology.line_list or
        topology == state.PrimitiveTopology.line_strip or
        topology == state.PrimitiveTopology.line_list_adjacency or
        topology == state.PrimitiveTopology.line_strip_adjacency;
    if (line_topology and sample_count > 1 and
        (!rasterizer.multisample_enable or rasterizer.antialiased_line_enable))
    {
        return error.UnsupportedLineRasterization;
    }
    return .{
        .polygon_mode = polygon_mode,
        .cull_mode = cull_mode,
        .front_face = if (rasterizer.front_counter_clockwise) Vk.front_counter_clockwise else Vk.front_clockwise,
        .depth_clamp_enable = !rasterizer.depth_clip_enable,
        .depth_bias_enable = rasterizer.depth_bias != 0 or rasterizer.depth_bias_clamp != 0 or rasterizer.slope_scaled_depth_bias != 0,
        .depth_bias_constant_factor = @floatFromInt(rasterizer.depth_bias),
        .depth_bias_clamp = rasterizer.depth_bias_clamp,
        .depth_bias_slope_factor = rasterizer.slope_scaled_depth_bias,
    };
}

fn mapDepthStencil(depth: state.DepthStencilDescription, depth_format: u32) Error!DepthStencil {
    if ((depth.stencil_enable or depth.depth_enable) and depth_format == Vk.format_undefined) return error.DepthStencilFormatRequired;
    if (depth.stencil_enable and depth_format != Vk.format_d24_unorm_s8_uint) return error.StencilFormatRequired;
    return .{
        .depth_test_enable = depth.depth_enable,
        .depth_write_enable = depth.depth_enable and depth.depth_write_all,
        .depth_compare_operation = try mapComparison(depth.depth_function),
        .stencil_test_enable = depth.stencil_enable,
        .front = try mapStencilFace(depth.front_face, depth.stencil_read_mask, depth.stencil_write_mask),
        .back = try mapStencilFace(depth.back_face, depth.stencil_read_mask, depth.stencil_write_mask),
        .stencil_reference_is_dynamic = depth.stencil_enable,
    };
}

fn mapStencilFace(face: state.DepthStencilOperation, read_mask: u8, write_mask: u8) Error!StencilFace {
    return .{
        .fail_operation = try mapStencilOperation(face.stencil_fail),
        .pass_operation = try mapStencilOperation(face.stencil_pass),
        .depth_fail_operation = try mapStencilOperation(face.stencil_depth_fail),
        .compare_operation = try mapComparison(face.stencil_function),
        .compare_mask = read_mask,
        .write_mask = write_mask,
    };
}

const BlendValidation = struct { logic_op_enable: bool, logic_operation: u32, blend_constants_dynamic: bool };

fn validateBlend(blend: state.BlendDescription, render_target_count: u32, features: Features) Error!BlendValidation {
    var logic_enabled = false;
    var logic_operation: ?u32 = null;
    var blend_constants_dynamic = false;
    for (0..render_target_count) |index| {
        const target = blendTarget(blend, index);
        if (target.blend_enable and target.logic_op_enable) return error.InvalidBlendState;
        if (target.logic_op_enable) {
            if (!features.logic_op) return error.UnsupportedLogicOperationFeature;
            if (blend.independent_blend) return error.InvalidBlendState;
            const mapped = try mapLogicOperation(target.logic_operation);
            if (logic_operation) |previous| {
                if (previous != mapped) return error.InvalidBlendState;
            } else {
                logic_operation = mapped;
            }
            logic_enabled = true;
        }
        for ([_]u32{ target.source_color, target.destination_color, target.source_alpha, target.destination_alpha }) |factor| {
            _ = try mapBlendFactor(factor, features, target.blend_enable);
            if (target.blend_enable and (factor == state.BlendFactor.blend_factor or factor == state.BlendFactor.inv_blend_factor or
                factor == state.BlendFactor.blend_factor_alpha or factor == state.BlendFactor.inv_blend_factor_alpha))
            {
                blend_constants_dynamic = true;
            }
        }
        _ = try mapBlendOperation(target.color_operation);
        _ = try mapBlendOperation(target.alpha_operation);
    }
    return .{
        .logic_op_enable = logic_enabled,
        .logic_operation = logic_operation orelse Vk.logic_noop,
        .blend_constants_dynamic = blend_constants_dynamic,
    };
}

fn blendTarget(blend: state.BlendDescription, index: usize) state.RenderTargetBlend {
    return if (blend.independent_blend) blend.render_targets[index] else blend.render_targets[0];
}

fn usesDualSourceBlend(target: state.RenderTargetBlend) bool {
    return target.source_color == state.BlendFactor.src1_color or
        target.source_color == state.BlendFactor.inv_src1_color or
        target.destination_color == state.BlendFactor.src1_color or
        target.destination_color == state.BlendFactor.inv_src1_color or
        target.source_alpha == state.BlendFactor.src1_alpha or
        target.source_alpha == state.BlendFactor.inv_src1_alpha or
        target.destination_alpha == state.BlendFactor.src1_alpha or
        target.destination_alpha == state.BlendFactor.inv_src1_alpha;
}

fn mapColorFormat(raw: u32) Error!u32 {
    const mapping = formats.map(raw);
    if (mapping.classification != .exact) return error.UnsupportedRenderTargetFormat;
    const common = mapping.common_format orelse return error.UnsupportedRenderTargetFormat;
    if (common == .d24_unorm_s8 or common == .d32_float or
        common == .bc1_rgba_unorm or common == .bc1_rgba_srgb or
        common == .bc2_unorm or common == .bc2_srgb or
        common == .bc3_unorm or common == .bc3_srgb or
        common == .bc4_unorm or common == .bc4_snorm or
        common == .bc5_unorm or common == .bc5_snorm or
        common == .bc6h_ufloat or common == .bc6h_sfloat or
        common == .bc7_unorm or common == .bc7_srgb) return error.UnsupportedRenderTargetFormat;
    return resource_plan.toVulkanFormat(common) orelse error.UnsupportedRenderTargetFormat;
}

fn mapDepthFormat(raw: u32) Error!u32 {
    const mapping = formats.map(raw);
    if (mapping.classification != .exact) return error.UnsupportedDepthStencilFormat;
    const common = mapping.common_format orelse return error.UnsupportedDepthStencilFormat;
    if (common != .d24_unorm_s8 and common != .d32_float) return error.UnsupportedDepthStencilFormat;
    return resource_plan.toVulkanFormat(common) orelse error.UnsupportedDepthStencilFormat;
}

fn mapBlendFactor(raw: u32, features: Features, active: bool) Error!u32 {
    return switch (raw) {
        state.BlendFactor.zero => Vk.blend_zero,
        state.BlendFactor.one => Vk.blend_one,
        state.BlendFactor.src_color => Vk.blend_src_color,
        state.BlendFactor.inv_src_color => Vk.blend_one_minus_src_color,
        state.BlendFactor.src_alpha => Vk.blend_src_alpha,
        state.BlendFactor.inv_src_alpha => Vk.blend_one_minus_src_alpha,
        state.BlendFactor.dest_alpha => Vk.blend_dst_alpha,
        state.BlendFactor.inv_dest_alpha => Vk.blend_one_minus_dst_alpha,
        state.BlendFactor.dest_color => Vk.blend_dst_color,
        state.BlendFactor.inv_dest_color => Vk.blend_one_minus_dst_color,
        state.BlendFactor.src_alpha_sat => Vk.blend_src_alpha_saturate,
        state.BlendFactor.blend_factor => Vk.blend_constant_color,
        state.BlendFactor.inv_blend_factor => Vk.blend_one_minus_constant_color,
        state.BlendFactor.src1_color => if (features.dual_src_blend or !active) Vk.blend_src1_color else error.UnsupportedDualSourceBlend,
        state.BlendFactor.inv_src1_color => if (features.dual_src_blend or !active) Vk.blend_one_minus_src1_color else error.UnsupportedDualSourceBlend,
        state.BlendFactor.src1_alpha => if (features.dual_src_blend or !active) Vk.blend_src1_alpha else error.UnsupportedDualSourceBlend,
        state.BlendFactor.inv_src1_alpha => if (features.dual_src_blend or !active) Vk.blend_one_minus_src1_alpha else error.UnsupportedDualSourceBlend,
        state.BlendFactor.blend_factor_alpha => Vk.blend_constant_alpha,
        state.BlendFactor.inv_blend_factor_alpha => Vk.blend_one_minus_constant_alpha,
        else => error.UnsupportedBlendFactor,
    };
}

fn mapBlendOperation(raw: u32) Error!u32 {
    return switch (raw) {
        state.BlendOperation.add => Vk.blend_op_add,
        state.BlendOperation.subtract => Vk.blend_op_subtract,
        state.BlendOperation.reverse_subtract => Vk.blend_op_reverse_subtract,
        state.BlendOperation.minimum => Vk.blend_op_min,
        state.BlendOperation.maximum => Vk.blend_op_max,
        else => error.UnsupportedBlendOperation,
    };
}

fn mapLogicOperation(raw: u32) Error!u32 {
    return switch (raw) {
        state.LogicOperation.clear => Vk.logic_clear,
        state.LogicOperation.set => Vk.logic_set,
        state.LogicOperation.copy => Vk.logic_copy,
        state.LogicOperation.copy_inverted => Vk.logic_copy_inverted,
        state.LogicOperation.noop => Vk.logic_noop,
        state.LogicOperation.invert => Vk.logic_invert,
        state.LogicOperation.and_op => Vk.logic_and,
        state.LogicOperation.nand => Vk.logic_nand,
        state.LogicOperation.or_op => Vk.logic_or,
        state.LogicOperation.nor => Vk.logic_nor,
        state.LogicOperation.xor => Vk.logic_xor,
        state.LogicOperation.equivalent => Vk.logic_equivalent,
        state.LogicOperation.and_reverse => Vk.logic_and_reverse,
        state.LogicOperation.and_inverted => Vk.logic_and_inverted,
        state.LogicOperation.or_reverse => Vk.logic_or_reverse,
        state.LogicOperation.or_inverted => Vk.logic_or_inverted,
        else => error.UnsupportedLogicOperation,
    };
}

fn mapComparison(raw: u32) Error!u32 {
    return switch (raw) {
        state.ComparisonFunction.never => Vk.compare_never,
        state.ComparisonFunction.less => Vk.compare_less,
        state.ComparisonFunction.equal => Vk.compare_equal,
        state.ComparisonFunction.less_equal => Vk.compare_less_equal,
        state.ComparisonFunction.greater => Vk.compare_greater,
        state.ComparisonFunction.not_equal => Vk.compare_not_equal,
        state.ComparisonFunction.greater_equal => Vk.compare_greater_equal,
        state.ComparisonFunction.always => Vk.compare_always,
        else => error.UnsupportedComparisonFunction,
    };
}

fn mapStencilOperation(raw: u32) Error!u32 {
    return switch (raw) {
        state.StencilOperation.keep => Vk.stencil_keep,
        state.StencilOperation.zero => Vk.stencil_zero,
        state.StencilOperation.replace => Vk.stencil_replace,
        state.StencilOperation.increment_saturate => Vk.stencil_increment_clamp,
        state.StencilOperation.decrement_saturate => Vk.stencil_decrement_clamp,
        state.StencilOperation.invert => Vk.stencil_invert,
        state.StencilOperation.increment => Vk.stencil_increment_wrap,
        state.StencilOperation.decrement => Vk.stencil_decrement_wrap,
        else => error.UnsupportedStencilOperation,
    };
}

fn validSampleCount(count: u32) bool {
    return count == 1 or count == 2 or count == 4 or count == 8 or count == 16 or count == 32;
}

fn contains(values: []const u32, value: u32) bool {
    for (values) |candidate| if (candidate == value) return true;
    return false;
}

fn stageBit(stage: linkage.Stage) u16 {
    return @as(u16, 1) << @intFromEnum(stage);
}

fn defaultFeatures() Features {
    return .{
        .sample_counts = 1 | 2 | 4,
        .color_attachment_formats = &.{ Vk.format_r8g8b8a8_unorm, Vk.format_b8g8r8a8_unorm, Vk.format_r16g16b16a16_sfloat, Vk.format_r32_uint },
        .blendable_color_attachment_formats = &.{ Vk.format_r8g8b8a8_unorm, Vk.format_b8g8r8a8_unorm, Vk.format_r16g16b16a16_sfloat },
        .depth_stencil_formats = &.{ Vk.format_d24_unorm_s8_uint, Vk.format_d32_sfloat },
    };
}

fn defaultDescription() state.Description {
    return .{
        .primitive_topology_type = state.PrimitiveTopologyType.triangle,
        .render_target_count = 1,
        .render_target_formats = .{ formats.Dxgi.r8g8b8a8_unorm, 0, 0, 0, 0, 0, 0, 0 },
        .depth_stencil_format = formats.Dxgi.d24_unorm_s8_uint,
    };
}

test "triangle PSO lowers default fixed state and retains attachment formats" {
    var attachments: [1]BlendAttachment = undefined;
    const result = try plan(defaultDescription(), state.PrimitiveTopology.triangle_list, state.StripCut.disabled, stageBit(.vertex) | stageBit(.pixel), defaultFeatures(), &attachments);
    try std.testing.expectEqual(Vk.topology_triangle_list, result.primitive_topology);
    try std.testing.expectEqual(Vk.format_r8g8b8a8_unorm, result.color_formats[0]);
    try std.testing.expectEqual(Vk.format_d24_unorm_s8_uint, result.depth_stencil_format);
    try std.testing.expectEqual(Vk.cull_back, result.rasterization.cull_mode);
    try std.testing.expect(result.depth_stencil.depth_test_enable);
    try std.testing.expect(result.depth_stencil.depth_write_enable);
    try std.testing.expectEqual(Vk.compare_less, result.depth_stencil.depth_compare_operation);
    try std.testing.expectEqual(Vk.blend_one, attachments[0].source_color);
    try std.testing.expectEqual(Vk.blend_zero, attachments[0].destination_color);
}

test "strip cut maps to Vulkan primitive restart only for strip topology" {
    var desc = defaultDescription();
    desc.depth_stencil_format = formats.Dxgi.unknown;
    desc.depth_stencil.depth_enable = false;
    desc.primitive_topology_type = state.PrimitiveTopologyType.triangle;
    var attachments: [1]BlendAttachment = undefined;
    const with_restart = try plan(desc, state.PrimitiveTopology.triangle_strip, state.StripCut.value_0xffff, stageBit(.vertex), defaultFeatures(), &attachments);
    try std.testing.expect(with_restart.primitive_restart_enable);
    try std.testing.expectError(error.StripCutRequiresStripTopology, plan(desc, state.PrimitiveTopology.triangle_list, state.StripCut.value_0xffff, stageBit(.vertex), defaultFeatures(), &attachments));
    try std.testing.expectError(error.TopologyTypeMismatch, plan(desc, state.PrimitiveTopology.point_list, state.StripCut.disabled, stageBit(.vertex), defaultFeatures(), &attachments));
}

test "patch topology requires paired tessellation stages and preserves control points" {
    var desc = defaultDescription();
    desc.primitive_topology_type = state.PrimitiveTopologyType.patch;
    var features = defaultFeatures();
    features.tessellation_shader = true;
    var attachments: [1]BlendAttachment = undefined;
    const tessellation_stages = stageBit(.vertex) | stageBit(.hull) | stageBit(.domain);
    const patch = try plan(desc, state.PrimitiveTopology.patch_list_4, state.StripCut.disabled, tessellation_stages, features, &attachments);
    try std.testing.expectEqual(@as(u8, 4), patch.patch_control_points);
    try std.testing.expectError(error.TessellationStagesRequired, plan(desc, state.PrimitiveTopology.patch_list_4, state.StripCut.disabled, stageBit(.vertex), features, &attachments));
}

test "adjacency topology requires enabled geometry shader stage" {
    var desc = defaultDescription();
    var features = defaultFeatures();
    features.geometry_shader = true;
    var attachments: [1]BlendAttachment = undefined;
    try std.testing.expectError(error.AdjacencyRequiresGeometryShader, plan(desc, state.PrimitiveTopology.triangle_list_adjacency, state.StripCut.disabled, stageBit(.vertex), features, &attachments));
    desc.primitive_topology_type = state.PrimitiveTopologyType.triangle;
    _ = try plan(desc, state.PrimitiveTopology.triangle_list_adjacency, state.StripCut.disabled, stageBit(.vertex) | stageBit(.geometry), features, &attachments);
}

test "independent blending maps factors operations write masks and blend constants" {
    var desc = defaultDescription();
    desc.render_target_count = 2;
    desc.render_target_formats[1] = formats.Dxgi.b8g8r8a8_unorm;
    desc.blend.independent_blend = true;
    desc.blend.render_targets[0] = .{
        .blend_enable = true,
        .source_color = state.BlendFactor.src_alpha,
        .destination_color = state.BlendFactor.inv_src_alpha,
        .color_operation = state.BlendOperation.reverse_subtract,
        .source_alpha = state.BlendFactor.blend_factor,
        .destination_alpha = state.BlendFactor.inv_blend_factor_alpha,
        .write_mask = 0x5,
    };
    desc.blend.render_targets[1] = .{ .write_mask = 0x3 };
    var attachments: [2]BlendAttachment = undefined;
    const result = try plan(desc, state.PrimitiveTopology.triangle_list, state.StripCut.disabled, stageBit(.vertex) | stageBit(.pixel), defaultFeatures(), &attachments);
    try std.testing.expectEqual(Vk.format_b8g8r8a8_unorm, result.color_formats[1]);
    try std.testing.expect(result.blend_constants_are_dynamic);
    try std.testing.expectEqual(Vk.blend_src_alpha, attachments[0].source_color);
    try std.testing.expectEqual(Vk.blend_one_minus_src_alpha, attachments[0].destination_color);
    try std.testing.expectEqual(Vk.blend_op_reverse_subtract, attachments[0].color_operation);
    try std.testing.expectEqual(@as(u32, 0x5), attachments[0].color_write_mask);
}

test "blend format support and dual-source attachment placement are checked" {
    var desc = defaultDescription();
    desc.render_target_formats[0] = formats.Dxgi.r32_uint;
    desc.blend.render_targets[0].blend_enable = true;
    var attachments: [1]BlendAttachment = undefined;
    try std.testing.expectError(error.BlendUnsupportedForFormat, plan(desc, state.PrimitiveTopology.triangle_list, state.StripCut.disabled, stageBit(.vertex), defaultFeatures(), &attachments));

    desc = defaultDescription();
    desc.render_target_count = 2;
    desc.render_target_formats[1] = formats.Dxgi.b8g8r8a8_unorm;
    desc.blend.independent_blend = true;
    desc.blend.render_targets[1].blend_enable = true;
    desc.blend.render_targets[1].source_color = state.BlendFactor.src1_color;
    var two_attachments: [2]BlendAttachment = undefined;
    var features = defaultFeatures();
    features.dual_src_blend = true;
    try std.testing.expectError(error.DualSourceBlendTargetUnsupported, plan(desc, state.PrimitiveTopology.triangle_list, state.StripCut.disabled, stageBit(.vertex), features, &two_attachments));

    desc = defaultDescription();
    desc.blend.render_targets[0].source_color = state.BlendFactor.src1_color;
    const inactive_factor = try plan(desc, state.PrimitiveTopology.triangle_list, state.StripCut.disabled, stageBit(.vertex), defaultFeatures(), &attachments);
    try std.testing.expect(!inactive_factor.blend_constants_are_dynamic);
    try std.testing.expectEqual(Vk.blend_one, attachments[0].source_color);
}

test "logic operations obey D3D12 blending restrictions and Vulkan feature gate" {
    var desc = defaultDescription();
    desc.blend.render_targets[0].logic_op_enable = true;
    desc.blend.render_targets[0].logic_operation = state.LogicOperation.xor;
    var attachments: [1]BlendAttachment = undefined;
    try std.testing.expectError(error.UnsupportedLogicOperationFeature, plan(desc, state.PrimitiveTopology.triangle_list, state.StripCut.disabled, stageBit(.vertex), defaultFeatures(), &attachments));
    var features = defaultFeatures();
    features.logic_op = true;
    const result = try plan(desc, state.PrimitiveTopology.triangle_list, state.StripCut.disabled, stageBit(.vertex), features, &attachments);
    try std.testing.expect(result.logic_op_enable);
    try std.testing.expectEqual(Vk.logic_xor, result.logic_operation);
    desc.blend.independent_blend = true;
    try std.testing.expectError(error.InvalidBlendState, plan(desc, state.PrimitiveTopology.triangle_list, state.StripCut.disabled, stageBit(.vertex), features, &attachments));
}

test "device format support and D3D12 sample quality are checked before output" {
    var desc = defaultDescription();
    var attachments: [1]BlendAttachment = .{.{ .blend_enable = false, .source_color = 77, .destination_color = 0, .color_operation = 0, .source_alpha = 0, .destination_alpha = 0, .alpha_operation = 0, .color_write_mask = 0 }};
    var features = defaultFeatures();
    features.color_attachment_formats = &.{};
    try std.testing.expectError(error.RenderTargetFormatNotSupportedByDevice, plan(desc, state.PrimitiveTopology.triangle_list, state.StripCut.disabled, stageBit(.vertex), features, &attachments));
    try std.testing.expectEqual(@as(u32, 77), attachments[0].source_color);
    features = defaultFeatures();
    desc.sample_quality = 1;
    try std.testing.expectError(error.UnsupportedSampleQuality, plan(desc, state.PrimitiveTopology.triangle_list, state.StripCut.disabled, stageBit(.vertex), features, &attachments));
}

test "wireframe, depth clamp, depth bias clamp, and unsupported modes are explicit" {
    var desc = defaultDescription();
    desc.rasterizer.fill_mode = state.FillMode.wireframe;
    var attachments: [1]BlendAttachment = undefined;
    try std.testing.expectError(error.UnsupportedFillMode, plan(desc, state.PrimitiveTopology.triangle_list, state.StripCut.disabled, stageBit(.vertex), defaultFeatures(), &attachments));
    var features = defaultFeatures();
    features.fill_mode_non_solid = true;
    features.depth_clamp = true;
    features.depth_bias_clamp = true;
    desc.rasterizer.depth_clip_enable = false;
    desc.rasterizer.depth_bias_clamp = 1;
    desc.rasterizer.depth_bias = -3;
    const result = try plan(desc, state.PrimitiveTopology.triangle_list, state.StripCut.disabled, stageBit(.vertex), features, &attachments);
    try std.testing.expect(result.rasterization.depth_clamp_enable);
    try std.testing.expect(result.rasterization.depth_bias_enable);
    try std.testing.expectEqual(@as(f32, -3), result.rasterization.depth_bias_constant_factor);
    desc.rasterizer.forced_sample_count = 1;
    try std.testing.expectError(error.UnsupportedForcedSampleCount, plan(desc, state.PrimitiveTopology.triangle_list, state.StripCut.disabled, stageBit(.vertex), features, &attachments));
}

test "stencil state maps operations and marks the guest reference as Vulkan dynamic state" {
    var desc = defaultDescription();
    desc.depth_stencil.stencil_enable = true;
    desc.depth_stencil.front_face.stencil_pass = state.StencilOperation.increment_saturate;
    var attachments: [1]BlendAttachment = undefined;
    const result = try plan(desc, state.PrimitiveTopology.triangle_list, state.StripCut.disabled, stageBit(.vertex), defaultFeatures(), &attachments);
    try std.testing.expect(result.depth_stencil.stencil_reference_is_dynamic);
    try std.testing.expectEqual(Vk.stencil_increment_clamp, result.depth_stencil.front.pass_operation);
    desc.depth_stencil_format = formats.Dxgi.d32_float;
    try std.testing.expectError(error.StencilFormatRequired, plan(desc, state.PrimitiveTopology.triangle_list, state.StripCut.disabled, stageBit(.vertex), defaultFeatures(), &attachments));
}

test "sample mask is clipped to attachment samples and unsupported guest stages fail" {
    var desc = defaultDescription();
    desc.sample_count = 4;
    desc.sample_mask = 0xffff_ffff;
    var attachments: [1]BlendAttachment = undefined;
    const result = try plan(desc, state.PrimitiveTopology.triangle_list, state.StripCut.disabled, stageBit(.vertex), defaultFeatures(), &attachments);
    try std.testing.expectEqual(@as(u32, 0xf), result.multisample.sample_mask);
    try std.testing.expectError(error.UnsupportedShaderStage, plan(desc, state.PrimitiveTopology.triangle_list, state.StripCut.disabled, stageBit(.vertex) | stageBit(.mesh), defaultFeatures(), &attachments));
}
