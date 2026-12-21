//! Static ABI facts for the IPHLPAPI Windows DLL package.
const std = @import("std");
const export_contract = @import("dll_win32_export_contract");

pub const dll_name = "IPHLPAPI.dll";
pub const stem = "iphlpapi";
pub const match_prefix = "";
pub const subsystem_name = "system";
pub const degraded_imports = [_][]const u8{};
pub const pe32_fallbacks = @import("pe32_imports.zig").specs;

pub fn matches(name: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(name, stem)) return true;
    return name.len == stem.len + 4 and std.ascii.eqlIgnoreCase(name[0..stem.len], stem) and std.ascii.eqlIgnoreCase(name[stem.len..], ".dll");
}
pub fn hasDegradedImport(function_name: []const u8) bool { _ = function_name; return false; }
pub const exports = [_]export_contract.Export{};
pub const surface = export_contract.Surface{ .dll_name = dll_name, .stem = stem, .exports = &exports };
pub fn findExport(function_name: []const u8) ?export_contract.Export { return surface.find(function_name); }
