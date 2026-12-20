const std = @import("std");

pub fn register(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, check: *std.Build.Step) void {
    if (target.result.os.tag != .macos) return;
    const module = b.createModule(.{
        .root_source_file = b.path("lib/gpu/vulkan/icd/exports.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const library = b.addLibrary(.{ .name = "vulkan_rosette", .linkage = .dynamic, .root_module = module });
    const install_library = b.addInstallArtifact(library, .{});
    const install_manifest = b.addInstallFileWithDir(b.path("lib/gpu/vulkan/icd/rosette_icd.json"), .lib, "rosette_icd.json");
    const step = b.step("vulkan-icd", "Build and install the opt-in Vulkan ICD bridge");
    step.dependOn(&install_library.step);
    step.dependOn(&install_manifest.step);
    check.dependOn(&library.step);
}
