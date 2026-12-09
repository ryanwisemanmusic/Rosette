//! Per-process dynamic-module context for PE32 child executors.
//!
//! A child image can load temporary modules outside its image directory.
//! Its resolver uses the inherited guest working directory for mapped Windows
//! temp paths, while ordinary app-local module lookup still follows the image.
const std = @import("std");
const Executor = @import("x86_asm").instruction_operations.Executor;
const module_runtime = @import("pe32_module_runtime.zig");

pub const Runtime = struct {
    loader: module_runtime.Runtime,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        child_image_path: []const u8,
        file_sandbox_root: []const u8,
    ) Runtime {
        return .{ .loader = module_runtime.Runtime.initWithFileSandboxRoot(allocator, io, child_image_path, file_sandbox_root) };
    }

    pub fn bind(self: *Runtime, executor: *Executor) void {
        executor.module_api_context = @ptrCast(&self.loader);
        executor.module_api_handler = module_runtime.Runtime.moduleApi;
        executor.module_path_lookup_context = @ptrCast(&self.loader);
        executor.module_path_lookup = module_runtime.Runtime.lookupModulePath;
    }

    pub fn deinit(self: *Runtime) void {
        self.loader.deinit();
    }
};

test "child module runtime binds an executor to its own loader context" {
    const allocator = std.testing.allocator;
    var executor = Executor.init(allocator, 0x1000);
    defer executor.deinit();

    var runtime = Runtime{ .loader = undefined };
    runtime.bind(&executor);

    try std.testing.expect(executor.module_api_handler != null);
    try std.testing.expectEqual(@intFromPtr(&runtime.loader), @intFromPtr(executor.module_api_context.?));
}
