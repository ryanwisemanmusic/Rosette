//! Semantic traits for decoded GFX10.1 image instructions.
//!
//! Decoding an MIMG word identifies its fields; this module explains the
//! operation those fields describe. It deliberately stops before choosing a
//! host texture format, descriptor binding, or shader-language instruction.

const std = @import("std");
const isa = @import("gfx10_1_isa");

pub const CoordinateKind = enum { none, integer_texel, floating_sample };
pub const LodMode = enum { none, implicit, bias, explicit_level, zero_level, explicit_gradients };

pub const Semantics = struct {
    operation: isa.mimg.Opcode,
    class: isa.mimg.OperationClass,
    dimension: isa.mimg.Dimension,
    coordinate_kind: CoordinateKind,
    lod_mode: LodMode,
    uses_sampler: bool,
    comparison_sample: bool,
    uses_offset: bool,
    lod_clamp: bool,
    resource_sgpr_base: u7,
    sampler_sgpr_base: ?u7,
    destination_dmask: u4,
    destination_is_16_bit: bool,
    address_is_16_bit: bool,
};

/// Resolve common MIMG semantic attributes from the decoded GFX10.1 opcode.
/// Unknown opcode IDs remain unknown at the decoder and return `null` here.
pub fn describe(instruction: isa.mimg.Instruction) ?Semantics {
    const operation = instruction.operation orelse return null;
    const class = instruction.operation_class orelse return null;
    const uses_sampler = samplerRequired(operation, class);
    return .{
        .operation = operation,
        .class = class,
        .dimension = instruction.dimension,
        .coordinate_kind = coordinateKind(operation, class),
        .lod_mode = lodMode(operation, class),
        .uses_sampler = uses_sampler,
        .comparison_sample = isComparison(operation),
        .uses_offset = hasOffset(operation),
        .lod_clamp = hasLodClamp(operation),
        .resource_sgpr_base = instruction.resource_sgpr_base,
        .sampler_sgpr_base = if (uses_sampler) instruction.sampler_sgpr_base else null,
        .destination_dmask = instruction.dmask,
        .destination_is_16_bit = instruction.d16,
        .address_is_16_bit = instruction.a16,
    };
}

fn coordinateKind(operation: isa.mimg.Opcode, class: isa.mimg.OperationClass) CoordinateKind {
    return switch (class) {
        .sample, .gather => .floating_sample,
        .query => if (operation == .image_get_lod) .floating_sample else .none,
        .load, .store, .atomic => .integer_texel,
    };
}

fn samplerRequired(operation: isa.mimg.Opcode, class: isa.mimg.OperationClass) bool {
    return switch (class) {
        .sample, .gather => true,
        .query => operation == .image_get_lod,
        .load, .store, .atomic => false,
    };
}

fn lodMode(operation: isa.mimg.Opcode, class: isa.mimg.OperationClass) LodMode {
    if (class == .gather) return switch (operation) {
        .image_gather4_l, .image_gather4_c_l, .image_gather4_l_o, .image_gather4_c_l_o => .explicit_level,
        .image_gather4_lz, .image_gather4_c_lz, .image_gather4_lz_o, .image_gather4_c_lz_o => .zero_level,
        .image_gather4_b, .image_gather4_c_b, .image_gather4_b_o, .image_gather4_c_b_o => .bias,
        else => .implicit,
    };
    return switch (operation) {
        .image_sample_l, .image_sample_c_l, .image_sample_l_o, .image_sample_c_l_o => .explicit_level,
        .image_sample_lz, .image_sample_c_lz, .image_sample_lz_o, .image_sample_c_lz_o => .zero_level,
        .image_sample_b, .image_sample_b_cl, .image_sample_c_b, .image_sample_c_b_cl, .image_sample_b_o, .image_sample_b_cl_o, .image_sample_c_b_o, .image_sample_c_b_cl_o => .bias,
        .image_sample_d, .image_sample_d_cl, .image_sample_c_d, .image_sample_c_d_cl, .image_sample_d_o, .image_sample_d_cl_o, .image_sample_c_d_o, .image_sample_c_d_cl_o, .image_sample_d_g16, .image_sample_d_cl_g16, .image_sample_c_d_g16, .image_sample_c_d_cl_g16, .image_sample_d_o_g16, .image_sample_d_cl_o_g16, .image_sample_c_d_o_g16, .image_sample_c_d_cl_o_g16, .image_sample_cd, .image_sample_cd_cl, .image_sample_c_cd, .image_sample_c_cd_cl, .image_sample_cd_o, .image_sample_cd_cl_o, .image_sample_c_cd_o, .image_sample_c_cd_cl_o => .explicit_gradients,
        else => if (class == .sample or operation == .image_get_lod) .implicit else .none,
    };
}

fn isComparison(operation: isa.mimg.Opcode) bool {
    return switch (operation) {
        .image_sample_c, .image_sample_c_cl, .image_sample_c_d, .image_sample_c_d_cl, .image_sample_c_l, .image_sample_c_b, .image_sample_c_b_cl, .image_sample_c_lz, .image_sample_c_o, .image_sample_c_cl_o, .image_sample_c_d_o, .image_sample_c_d_cl_o, .image_sample_c_l_o, .image_sample_c_b_o, .image_sample_c_b_cl_o, .image_sample_c_lz_o, .image_sample_c_cd, .image_sample_c_cd_cl, .image_sample_c_cd_o, .image_sample_c_cd_cl_o, .image_sample_c_d_g16, .image_sample_c_d_cl_g16, .image_sample_c_d_o_g16, .image_sample_c_d_cl_o_g16, .image_gather4_c, .image_gather4_c_cl, .image_gather4_c_l, .image_gather4_c_b, .image_gather4_c_b_cl, .image_gather4_c_lz, .image_gather4_c_o, .image_gather4_c_cl_o, .image_gather4_c_l_o, .image_gather4_c_b_o, .image_gather4_c_b_cl_o, .image_gather4_c_lz_o => true,
        else => false,
    };
}

fn hasOffset(operation: isa.mimg.Opcode) bool {
    return switch (operation) {
        .image_sample_o, .image_sample_cl_o, .image_sample_d_o, .image_sample_d_cl_o, .image_sample_l_o, .image_sample_b_o, .image_sample_b_cl_o, .image_sample_lz_o, .image_sample_c_o, .image_sample_c_cl_o, .image_sample_c_d_o, .image_sample_c_d_cl_o, .image_sample_c_l_o, .image_sample_c_b_o, .image_sample_c_b_cl_o, .image_sample_c_lz_o, .image_sample_cd_o, .image_sample_cd_cl_o, .image_sample_c_cd_o, .image_sample_c_cd_cl_o, .image_sample_d_o_g16, .image_sample_d_cl_o_g16, .image_sample_c_d_o_g16, .image_sample_c_d_cl_o_g16, .image_gather4_o, .image_gather4_cl_o, .image_gather4_l_o, .image_gather4_b_o, .image_gather4_b_cl_o, .image_gather4_lz_o, .image_gather4_c_o, .image_gather4_c_cl_o, .image_gather4_c_l_o, .image_gather4_c_b_o, .image_gather4_c_b_cl_o, .image_gather4_c_lz_o => true,
        else => false,
    };
}

fn hasLodClamp(operation: isa.mimg.Opcode) bool {
    return switch (operation) {
        .image_sample_cl, .image_sample_d_cl, .image_sample_b_cl, .image_sample_c_cl, .image_sample_c_d_cl, .image_sample_c_b_cl, .image_sample_cl_o, .image_sample_d_cl_o, .image_sample_b_cl_o, .image_sample_c_cl_o, .image_sample_c_d_cl_o, .image_sample_c_b_cl_o, .image_sample_cd_cl, .image_sample_cd_cl_o, .image_sample_c_cd_cl, .image_sample_c_cd_cl_o, .image_sample_d_cl_g16, .image_sample_c_d_cl_g16, .image_sample_d_cl_o_g16, .image_sample_c_d_cl_o_g16, .image_gather4_cl, .image_gather4_b_cl, .image_gather4_c_cl, .image_gather4_c_b_cl, .image_gather4_cl_o, .image_gather4_b_cl_o, .image_gather4_c_cl_o, .image_gather4_c_b_cl_o => true,
        else => false,
    };
}

test "GFX10.1 MIMG sample exposes sampler, floating coordinates, and implicit LOD" {
    const decoded = try isa.mimg.decode(&.{ 0xf080_0808, 0x0141_0c0d });
    const semantics = describe(decoded).?;
    try @import("std").testing.expectEqual(isa.mimg.OperationClass.sample, semantics.class);
    try @import("std").testing.expect(semantics.uses_sampler);
    try @import("std").testing.expectEqual(CoordinateKind.floating_sample, semantics.coordinate_kind);
    try @import("std").testing.expectEqual(LodMode.implicit, semantics.lod_mode);
    try std.testing.expectEqual(@as(u7, 4), semantics.resource_sgpr_base);
    try std.testing.expectEqual(@as(?u7, 40), semantics.sampler_sgpr_base);
}

test "GFX10.1 MIMG load and atomic operations do not consume sampler SGPRs" {
    const load = describe(try isa.mimg.decode(&.{ sampleWord(0x00, .d2), 0 })).?;
    try @import("std").testing.expect(!load.uses_sampler);
    try @import("std").testing.expectEqual(CoordinateKind.integer_texel, load.coordinate_kind);
    try @import("std").testing.expect(load.sampler_sgpr_base == null);

    const atomic = describe(try isa.mimg.decode(&.{ sampleWord(0x11, .d2), 0 })).?;
    try @import("std").testing.expectEqual(isa.mimg.OperationClass.atomic, atomic.class);
    try @import("std").testing.expect(!atomic.uses_sampler);

    const dimensions = describe(try isa.mimg.decode(&.{ sampleWord(0x0e, .d2), 0 })).?;
    try std.testing.expectEqual(CoordinateKind.none, dimensions.coordinate_kind);
}

test "GFX10.1 MIMG suffix traits retain comparison, gradients, offset, and clamp" {
    const compared = describe(try isa.mimg.decode(&.{ sampleWord(0x28, .d2), 0 })).?;
    try @import("std").testing.expect(compared.comparison_sample);

    const explicit = describe(try isa.mimg.decode(&.{ sampleWord(0x22, .d2), 0 })).?;
    try @import("std").testing.expectEqual(LodMode.explicit_gradients, explicit.lod_mode);

    const offset = describe(try isa.mimg.decode(&.{ sampleWord(0x30, .d2), 0 })).?;
    try @import("std").testing.expect(offset.uses_offset);

    const clamped = describe(try isa.mimg.decode(&.{ sampleWord(0x21, .d2), 0 })).?;
    try @import("std").testing.expect(clamped.lod_clamp);
}

fn sampleWord(opcode: u8, dimension: isa.mimg.Dimension) u32 {
    return 0xf000_0008 |
        (@as(u32, opcode & 0x7f) << 18) |
        (@as(u32, opcode >> 7)) |
        (@as(u32, @intFromEnum(dimension)) << 3) |
        (@as(u32, 1) << 8);
}
