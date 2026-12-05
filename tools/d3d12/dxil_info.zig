//! Offline structural inspection of a DXBC/DXIL shader container.
//!
//! This prints only validated container and program-header facts. It does not
//! dump shader code, validate DXIL semantics, or run the shader.

const std = @import("std");
const dxil_program = @import("dxil_program");

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len != 2) {
        std.debug.print("usage: dxil-info <dxbc-or-dxil-container>\n", .{});
        return error.InvalidArguments;
    }

    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        init.io,
        args[1],
        allocator,
        .limited(256 * 1024 * 1024),
    );
    const program = try dxil_program.parseContainer(bytes);
    std.debug.print(
        "DXIL container: shader={s} raw_kind={d} shader_model={d}.{d} dxil={d}.{d} program_bytes={d} bitcode_bytes={d}\n",
        .{
            @tagName(program.shader_kind),
            program.raw_shader_kind,
            program.shader_model_major,
            program.shader_model_minor,
            program.dxil_version_major,
            program.dxil_version_minor,
            program.declared_program_size,
            program.bitcode.len,
        },
    );
}
