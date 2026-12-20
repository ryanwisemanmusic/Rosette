//! Windows HIP runtime boundary facts (amdhip64_6.dll and amdhip64_7.dll).
//!
//! Rosette has no AMD driver and no ROCm or HIP path on the host it runs on, so
//! the only honest device answer here is that no HIP device exists. This
//! package names the two exports an AMD detector reads and the hipError_t values
//! they return. It reads no device and writes no guest memory.

const std = @import("std");
const export_contract = @import("dll_win32_export_contract");

pub const dll_name = "amdhip64_6.dll";
pub const stem = "amdhip64_6";
pub const match_prefix = "";
pub const subsystem_name = "graphics_stack";
pub const degraded_imports = [_][]const u8{};

// hipError_t values from hip/hip_runtime_api.h. Untyped so they coerce into the
// 64-bit result register without a cast at each use.
pub const hip_success = 0;
pub const hip_error_invalid_value = 1;
pub const hip_error_no_device = 100;
pub const hip_error_invalid_device = 101;

/// The exports a HIP device detector imports from either runtime version.
pub const exports = [_]export_contract.Export{
    .{
        .name = "hipGetDeviceCount",
        .arity = 1,
        .convention = .zero_count,
        .behaviour = .modelled,
        .zero_is_an_answer = true,
        .reviewed = true,
        .note = "hipError_t: hipSuccess is zero. Writes the device count to the int* argument, which is zero on this host, and returns hipErrorNoDevice",
    },
    .{
        .name = "hipGetDevicePropertiesR0600",
        .arity = 2,
        .convention = .zero_count,
        .behaviour = .modelled,
        .zero_is_an_answer = true,
        .reviewed = true,
        .note = "hipError_t: no device exists on this host, so every device index returns hipErrorInvalidDevice and nothing is written",
    },
};

pub const surface = export_contract.Surface{
    .dll_name = dll_name,
    .stem = stem,
    .exports = &exports,
};

/// What this library's ABI says about one export, or null when it is not one of
/// the two exports above.
pub fn findExport(function_name: []const u8) ?export_contract.Export {
    return surface.find(function_name);
}

/// True for either runtime version, by file name or by stem.
pub fn matches(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "amdhip64_6") or
        std.ascii.eqlIgnoreCase(name, "amdhip64_6.dll") or
        std.ascii.eqlIgnoreCase(name, "amdhip64_7") or
        std.ascii.eqlIgnoreCase(name, "amdhip64_7.dll");
}

pub fn hasDegradedImport(_: []const u8) bool {
    return false;
}

test "the HIP surface names exactly the two detector exports, each declared once" {
    try std.testing.expectEqual(@as(usize, 2), exports.len);
    try std.testing.expect(!export_contract.hasDuplicate(&exports));
    try std.testing.expect(findExport("hipGetDeviceCount") != null);
    try std.testing.expect(findExport("hipGetDevicePropertiesR0600") != null);
    try std.testing.expect(findExport("hipMalloc") == null);
}

test "both HIP runtime versions match and nothing else does" {
    try std.testing.expect(matches("amdhip64_6.dll"));
    try std.testing.expect(matches("AMDHIP64_7"));
    try std.testing.expect(!matches("amdhip64_5.dll"));
    try std.testing.expect(!matches("vulkan-1.dll"));
}
