//! Loader-facing ICD bridge. All Vulkan objects and entry points belong to
//! the selected backend. This does not implement a Metal driver.
const std = @import("std");

pub const Result = i32;
pub const Proc = ?*const anyopaque;
pub const GetProc = *const fn (?*anyopaque, [*:0]const u8) callconv(.c) Proc;
pub const Negotiate = *const fn (*u32) callconv(.c) Result;
pub const success: Result = 0;
pub const incompatible_driver: Result = -9;
// Interface 5 avoids claiming adapter sorting support.
pub const max_interface: u32 = 5;

pub const Backend = struct {
    get_instance: GetProc,
    get_physical: GetProc,
    negotiate: Negotiate,

    pub fn negotiateVersion(self: Backend, requested: *u32) Result {
        var version: u32 = @min(requested.*, max_interface);
        if (version < 4) return incompatible_driver;
        const result = self.negotiate(&version);
        if (result != success or version < 4 or version > @min(requested.*, max_interface)) return incompatible_driver;
        requested.* = version;
        return success;
    }
};

pub fn absoluteBackendPath(path: []const u8) bool {
    return path.len > 1 and path[0] == '/' and std.mem.indexOfScalar(u8, path, 0) == null and
        std.mem.endsWith(u8, path, ".dylib") and
        !std.mem.eql(u8, std.fs.path.basename(path), "libvulkan_rosette.dylib");
}

test "backend paths reject relative paths and the bridge itself" {
    try std.testing.expect(absoluteBackendPath("/opt/homebrew/lib/libMoltenVK.dylib"));
    for ([_][]const u8{ "libMoltenVK.dylib", "/tmp/libvulkan_rosette.dylib", "/tmp/a.so", "/tmp/a\x00.dylib" }) |path| {
        try std.testing.expect(!absoluteBackendPath(path));
    }
}

test "negotiation caps the backend and rejects unsupported versions" {
    const Fake = struct {
        var seen: u32 = 0;
        fn negotiate(version: *u32) callconv(.c) Result {
            seen = version.*;
            version.* = @min(version.*, 4);
            return success;
        }
        fn get(_: ?*anyopaque, _: [*:0]const u8) callconv(.c) Proc {
            return null;
        }
    };
    const backend: Backend = .{ .get_instance = Fake.get, .get_physical = Fake.get, .negotiate = Fake.negotiate };
    var version: u32 = 7;
    try std.testing.expectEqual(success, backend.negotiateVersion(&version));
    try std.testing.expectEqual(@as(u32, 5), Fake.seen);
    try std.testing.expectEqual(@as(u32, 4), version);
    version = 3;
    try std.testing.expectEqual(incompatible_driver, backend.negotiateVersion(&version));
}
