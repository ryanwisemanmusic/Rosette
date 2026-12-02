//! Backend-neutral D3D12 graphics-pipeline fixed-function state.
//!
//! These are the guest API's scalar values, not Vulkan values. Host adapters
//! must validate and lower them after device feature and format queries.

pub const PrimitiveTopologyType = struct {
    pub const undefined_topology: u32 = 0;
    pub const point: u32 = 1;
    pub const line: u32 = 2;
    pub const triangle: u32 = 3;
    pub const patch: u32 = 4;
};

pub const PrimitiveTopology = struct {
    pub const point_list: u32 = 1;
    pub const line_list: u32 = 2;
    pub const line_strip: u32 = 3;
    pub const triangle_list: u32 = 4;
    pub const triangle_strip: u32 = 5;
    pub const triangle_fan: u32 = 6;
    pub const line_list_adjacency: u32 = 10;
    pub const line_strip_adjacency: u32 = 11;
    pub const triangle_list_adjacency: u32 = 12;
    pub const triangle_strip_adjacency: u32 = 13;
    pub const patch_list_1: u32 = 33;
    pub const patch_list_4: u32 = 36;
    pub const patch_list_32: u32 = 64;
};

pub const StripCut = struct {
    pub const disabled: u32 = 0;
    pub const value_0xffff: u32 = 1;
    pub const value_0xffff_ffff: u32 = 2;
};

pub const FillMode = struct {
    pub const wireframe: u32 = 2;
    pub const solid: u32 = 3;
};

pub const CullMode = struct {
    pub const none: u32 = 1;
    pub const front: u32 = 2;
    pub const back: u32 = 3;
};

pub const BlendFactor = struct {
    pub const zero: u32 = 1;
    pub const one: u32 = 2;
    pub const src_color: u32 = 3;
    pub const inv_src_color: u32 = 4;
    pub const src_alpha: u32 = 5;
    pub const inv_src_alpha: u32 = 6;
    pub const dest_alpha: u32 = 7;
    pub const inv_dest_alpha: u32 = 8;
    pub const dest_color: u32 = 9;
    pub const inv_dest_color: u32 = 10;
    pub const src_alpha_sat: u32 = 11;
    pub const blend_factor: u32 = 14;
    pub const inv_blend_factor: u32 = 15;
    pub const src1_color: u32 = 16;
    pub const inv_src1_color: u32 = 17;
    pub const src1_alpha: u32 = 18;
    pub const inv_src1_alpha: u32 = 19;
    pub const blend_factor_alpha: u32 = 20;
    pub const inv_blend_factor_alpha: u32 = 21;
};

pub const BlendOperation = struct {
    pub const add: u32 = 1;
    pub const subtract: u32 = 2;
    pub const reverse_subtract: u32 = 3;
    pub const minimum: u32 = 4;
    pub const maximum: u32 = 5;
};

pub const LogicOperation = struct {
    pub const clear: u32 = 0;
    pub const set: u32 = 1;
    pub const copy: u32 = 2;
    pub const copy_inverted: u32 = 3;
    pub const noop: u32 = 4;
    pub const invert: u32 = 5;
    pub const and_op: u32 = 6;
    pub const nand: u32 = 7;
    pub const or_op: u32 = 8;
    pub const nor: u32 = 9;
    pub const xor: u32 = 10;
    pub const equivalent: u32 = 11;
    pub const and_reverse: u32 = 12;
    pub const and_inverted: u32 = 13;
    pub const or_reverse: u32 = 14;
    pub const or_inverted: u32 = 15;
};

pub const ComparisonFunction = struct {
    pub const never: u32 = 1;
    pub const less: u32 = 2;
    pub const equal: u32 = 3;
    pub const less_equal: u32 = 4;
    pub const greater: u32 = 5;
    pub const not_equal: u32 = 6;
    pub const greater_equal: u32 = 7;
    pub const always: u32 = 8;
};

pub const StencilOperation = struct {
    pub const keep: u32 = 1;
    pub const zero: u32 = 2;
    pub const replace: u32 = 3;
    pub const increment_saturate: u32 = 4;
    pub const decrement_saturate: u32 = 5;
    pub const invert: u32 = 6;
    pub const increment: u32 = 7;
    pub const decrement: u32 = 8;
};

pub const RenderTargetBlend = struct {
    blend_enable: bool = false,
    logic_op_enable: bool = false,
    source_color: u32 = BlendFactor.one,
    destination_color: u32 = BlendFactor.zero,
    color_operation: u32 = BlendOperation.add,
    source_alpha: u32 = BlendFactor.one,
    destination_alpha: u32 = BlendFactor.zero,
    alpha_operation: u32 = BlendOperation.add,
    logic_operation: u32 = LogicOperation.noop,
    write_mask: u8 = 0x0f,
};

pub const BlendDescription = struct {
    alpha_to_coverage: bool = false,
    independent_blend: bool = false,
    render_targets: [8]RenderTargetBlend = [_]RenderTargetBlend{.{}} ** 8,
};

pub const RasterizerDescription = struct {
    fill_mode: u32 = FillMode.solid,
    cull_mode: u32 = CullMode.back,
    front_counter_clockwise: bool = false,
    depth_bias: i32 = 0,
    depth_bias_clamp: f32 = 0,
    slope_scaled_depth_bias: f32 = 0,
    depth_clip_enable: bool = true,
    multisample_enable: bool = false,
    antialiased_line_enable: bool = false,
    forced_sample_count: u32 = 0,
    conservative_rasterization: u32 = 0,
};

pub const DepthStencilOperation = struct {
    stencil_fail: u32 = StencilOperation.keep,
    stencil_depth_fail: u32 = StencilOperation.keep,
    stencil_pass: u32 = StencilOperation.keep,
    stencil_function: u32 = ComparisonFunction.always,
};

pub const DepthStencilDescription = struct {
    depth_enable: bool = true,
    depth_write_all: bool = true,
    depth_function: u32 = ComparisonFunction.less,
    stencil_enable: bool = false,
    stencil_read_mask: u8 = 0xff,
    stencil_write_mask: u8 = 0xff,
    front_face: DepthStencilOperation = .{},
    back_face: DepthStencilOperation = .{},
};

/// The fixed-function portion of D3D12_GRAPHICS_PIPELINE_STATE_DESC. Shader
/// bytecode/root signature and input layout are validated by their own models.
pub const Description = struct {
    primitive_topology_type: u32 = PrimitiveTopologyType.undefined_topology,
    render_target_count: u32 = 0,
    render_target_formats: [8]u32 = [_]u32{0} ** 8,
    depth_stencil_format: u32 = 0,
    sample_count: u32 = 1,
    sample_quality: u32 = 0,
    sample_mask: u32 = 0xffff_ffff,
    blend: BlendDescription = .{},
    rasterizer: RasterizerDescription = .{},
    depth_stencil: DepthStencilDescription = .{},
};

test "D3D12 fixed-function defaults mirror the documented default descriptors" {
    const d = Description{};
    try @import("std").testing.expectEqual(FillMode.solid, d.rasterizer.fill_mode);
    try @import("std").testing.expectEqual(CullMode.back, d.rasterizer.cull_mode);
    try @import("std").testing.expect(d.rasterizer.depth_clip_enable);
    try @import("std").testing.expect(d.depth_stencil.depth_enable);
    try @import("std").testing.expect(d.depth_stencil.depth_write_all);
    try @import("std").testing.expectEqual(ComparisonFunction.less, d.depth_stencil.depth_function);
    try @import("std").testing.expect(!d.depth_stencil.stencil_enable);
    try @import("std").testing.expect(!d.blend.render_targets[0].blend_enable);
    try @import("std").testing.expectEqual(BlendFactor.one, d.blend.render_targets[0].source_color);
    try @import("std").testing.expectEqual(BlendFactor.zero, d.blend.render_targets[0].destination_color);
}
