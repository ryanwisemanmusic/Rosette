//! The narrowly modeled MSVC STL entry points needed by Windows guests.
//! Unknown decorated C++ imports remain unsupported and fail closed.
const std = @import("std");

const random_device_symbol = "?_Random_device@std@@YAIXZ";

pub fn isKnownImport(dll_name: []const u8, function_name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(dll_name, "msvcp140.dll") and
        std.mem.eql(u8, function_name, random_device_symbol);
}

/// MSVC's std::random_device primitive returns an unsigned 32-bit sample.
/// macOS arc4random is backed by the host CSPRNG and requires no bundled
/// Microsoft runtime binary or proprietary implementation.
pub fn randomDeviceValue() u32 {
    return arc4random();
}

extern fn arc4random() u32;

test "only the exact MSVCP140 random-device export is admitted" {
    try std.testing.expect(isKnownImport("MSVCP140.dll", random_device_symbol));
    try std.testing.expect(isKnownImport("msvcp140.dll", random_device_symbol));
    try std.testing.expect(!isKnownImport("msvcp140.dll", "?other@std@@YAXXZ"));
    try std.testing.expect(!isKnownImport("third_party.dll", random_device_symbol));
}
