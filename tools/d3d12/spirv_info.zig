//! Offline SPIR-V requirement inspection for the D3D12 backend.
//!
//! This reports selected device requirements from a SPIR-V module. It does
//! not validate instructions beyond their word bounds, execute code, or claim
//! that a particular adapter can create a pipeline.

const std = @import("std");
const spirv_requirements = @import("spirv_requirements");

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len != 2) {
        std.debug.print("usage: spirv-info <module.spv>\n", .{});
        return error.InvalidArguments;
    }

    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        init.io,
        args[1],
        allocator,
        .limited(256 * 1024 * 1024),
    );
    const module = try spirv_requirements.Module.analyze(bytes);
    const requirements = module.requirements;
    std.debug.print(
        "SPIR-V: version={d}.{d} id_bound={d} addressing={s} memory_model={s} requirements(vulkan_memory_model={} device_scope={} descriptor_indexing={} buffer_device_address={} geometry={} tessellation={} unmodeled_capability={} unsupported_addressing={} unsupported_memory_model={})\n",
        .{
            (module.version >> 16) & 0xFF,
            (module.version >> 8) & 0xFF,
            module.id_bound,
            @tagName(requirements.addressing_model),
            @tagName(requirements.memory_model),
            requirements.vulkan_memory_model,
            requirements.device_scope_memory_model,
            requirements.descriptor_indexing,
            requirements.buffer_device_address,
            requirements.geometry_shader,
            requirements.tessellation_shader,
            requirements.unmodeled_capability,
            requirements.unsupported_addressing_model,
            requirements.unsupported_memory_model,
        },
    );
}
