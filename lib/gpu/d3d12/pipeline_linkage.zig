//! Backend-neutral validation of D3D12 shader-stage combinations.
//!
//! This catches malformed or unsupported stage sets before a Vulkan/Metal
//! adapter compiles shader modules or creates a pipeline. It does not link
//! shader interfaces or claim host feature support.

const dxil_program = @import("dxil_program.zig");

pub const Stage = enum(u4) {
    pixel = 0,
    vertex = 1,
    geometry = 2,
    hull = 3,
    domain = 4,
    compute = 5,
    mesh = 13,
    amplification = 14,
};

pub const Error = error{
    EmptyStageSet,
    UnsupportedShaderKind,
    DuplicateShaderStage,
    MissingVertexOrMeshStage,
    VertexAndMeshStageConflict,
    HullDomainPairRequired,
    AmplificationRequiresMesh,
    GeometryMeshConflict,
    ComputePipelineRequiresSingleShader,
    GraphicsShaderInComputePipeline,
    ComputeShaderInGraphicsPipeline,
};

pub const GraphicsStages = struct {
    mask: u16,

    pub fn contains(self: GraphicsStages, stage: Stage) bool {
        return (self.mask & stageBit(stage)) != 0;
    }
};

/// Validate a graphics PSO's present shader stages. The caller still owns
/// input/output signature linking, root-signature compatibility, and host
/// support checks after this shape validation succeeds.
pub fn validateGraphics(programs: []const dxil_program.Program) Error!GraphicsStages {
    if (programs.len == 0) return error.EmptyStageSet;

    var mask: u16 = 0;
    for (programs) |program| {
        const stage = stageFromProgram(program) orelse return error.UnsupportedShaderKind;
        const bit = stageBit(stage);
        if ((mask & bit) != 0) return error.DuplicateShaderStage;
        if (stage == .compute) return error.ComputeShaderInGraphicsPipeline;
        mask |= bit;
    }

    const stages = GraphicsStages{ .mask = mask };
    const has_vertex = stages.contains(.vertex);
    const has_mesh = stages.contains(.mesh);
    const has_hull = stages.contains(.hull);
    const has_domain = stages.contains(.domain);
    const has_amplification = stages.contains(.amplification);
    const has_geometry = stages.contains(.geometry);

    if (has_vertex and has_mesh) return error.VertexAndMeshStageConflict;
    if (!has_vertex and !has_mesh) return error.MissingVertexOrMeshStage;
    if (has_hull != has_domain) return error.HullDomainPairRequired;
    if (has_amplification and !has_mesh) return error.AmplificationRequiresMesh;
    if (has_geometry and has_mesh) return error.GeometryMeshConflict;
    return stages;
}

/// A D3D12 compute PSO contains one compute shader and no graphics stages.
pub fn validateCompute(programs: []const dxil_program.Program) Error!void {
    if (programs.len == 0) return error.EmptyStageSet;
    if (programs.len != 1) return error.ComputePipelineRequiresSingleShader;
    const stage = stageFromProgram(programs[0]) orelse return error.UnsupportedShaderKind;
    if (stage != .compute) return error.GraphicsShaderInComputePipeline;
}

fn stageFromProgram(program: dxil_program.Program) ?Stage {
    return switch (program.shader_kind) {
        .pixel => .pixel,
        .vertex => .vertex,
        .geometry => .geometry,
        .hull => .hull,
        .domain => .domain,
        .compute => .compute,
        .mesh => .mesh,
        .amplification => .amplification,
        else => null,
    };
}

fn stageBit(stage: Stage) u16 {
    return @as(u16, 1) << @intFromEnum(stage);
}

fn fixtureProgram(kind: dxil_program.ShaderKind) dxil_program.Program {
    return .{
        .shader_kind = kind,
        .raw_shader_kind = @intFromEnum(kind),
        .shader_model_major = 6,
        .shader_model_minor = 6,
        .dxil_version_major = 1,
        .dxil_version_minor = 8,
        .bitcode = &.{},
        .declared_program_size = 0,
    };
}

test "graphics pipeline admits vertex/pixel and mesh/amplification stage families" {
    const basic = [_]dxil_program.Program{ fixtureProgram(.vertex), fixtureProgram(.pixel) };
    const basic_stages = try validateGraphics(&basic);
    try @import("std").testing.expect(basic_stages.contains(.vertex));
    try @import("std").testing.expect(basic_stages.contains(.pixel));

    const mesh = [_]dxil_program.Program{ fixtureProgram(.amplification), fixtureProgram(.mesh), fixtureProgram(.pixel) };
    const mesh_stages = try validateGraphics(&mesh);
    try @import("std").testing.expect(mesh_stages.contains(.mesh));
    try @import("std").testing.expect(mesh_stages.contains(.amplification));
}

test "graphics stage set rejects duplicates, missing front end, and compute" {
    const duplicate = [_]dxil_program.Program{ fixtureProgram(.vertex), fixtureProgram(.vertex) };
    try @import("std").testing.expectError(error.DuplicateShaderStage, validateGraphics(&duplicate));

    const pixel_only = [_]dxil_program.Program{fixtureProgram(.pixel)};
    try @import("std").testing.expectError(error.MissingVertexOrMeshStage, validateGraphics(&pixel_only));

    const compute = [_]dxil_program.Program{fixtureProgram(.compute)};
    try @import("std").testing.expectError(error.ComputeShaderInGraphicsPipeline, validateGraphics(&compute));
}

test "graphics stage set enforces tessellation and mesh family constraints" {
    const hull_only = [_]dxil_program.Program{ fixtureProgram(.vertex), fixtureProgram(.hull) };
    try @import("std").testing.expectError(error.HullDomainPairRequired, validateGraphics(&hull_only));

    const amplification_without_mesh = [_]dxil_program.Program{ fixtureProgram(.vertex), fixtureProgram(.amplification) };
    try @import("std").testing.expectError(error.AmplificationRequiresMesh, validateGraphics(&amplification_without_mesh));

    const vertex_and_mesh = [_]dxil_program.Program{ fixtureProgram(.vertex), fixtureProgram(.mesh) };
    try @import("std").testing.expectError(error.VertexAndMeshStageConflict, validateGraphics(&vertex_and_mesh));

    const geometry_and_mesh = [_]dxil_program.Program{ fixtureProgram(.geometry), fixtureProgram(.mesh) };
    try @import("std").testing.expectError(error.GeometryMeshConflict, validateGraphics(&geometry_and_mesh));
}

test "compute PSO contains exactly one compute program" {
    const compute = [_]dxil_program.Program{fixtureProgram(.compute)};
    try validateCompute(&compute);

    const vertex = [_]dxil_program.Program{fixtureProgram(.vertex)};
    try @import("std").testing.expectError(error.GraphicsShaderInComputePipeline, validateCompute(&vertex));

    const mixed = [_]dxil_program.Program{ fixtureProgram(.compute), fixtureProgram(.pixel) };
    try @import("std").testing.expectError(error.ComputePipelineRequiresSingleShader, validateCompute(&mixed));
}

test "unknown shader kind is preserved by DXIL parser and refused for pipeline creation" {
    var unknown = fixtureProgram(.invalid);
    unknown.raw_shader_kind = 0x51;
    const programs = [_]dxil_program.Program{unknown};
    try @import("std").testing.expectError(error.UnsupportedShaderKind, validateGraphics(&programs));
}
