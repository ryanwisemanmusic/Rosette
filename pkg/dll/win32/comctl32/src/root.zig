//! Static ABI facts for the Windows common-controls library.

const std = @import("std");
const export_contract = @import("dll_win32_export_contract");

pub const dll_name = "comctl32.dll";
pub const stem = "comctl32";
pub const match_prefix = "";
pub const subsystem_name = "windowing";

pub const pe32_fallbacks: []const export_contract.Pe32ImportFallback = &.{};
pub const degraded_imports: []const []const u8 = &.{};

pub fn matches(name: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(name, stem)) return true;
    return name.len == stem.len + 4 and
        std.ascii.eqlIgnoreCase(name[0..stem.len], stem) and
        std.ascii.eqlIgnoreCase(name[stem.len..], ".dll");
}

pub fn hasDegradedImport(function_name: []const u8) bool {
    _ = function_name;
    return false;
}

pub const exports = [_]export_contract.Export{
    .{ .name = "InitCommonControlsEx", .arity = 1, .convention = .bool32, .behaviour = .modelled, .reviewed = true, .note = "validates INITCOMMONCONTROLSEX and records the requested class groups for the guest process" },
};

pub const surface = export_contract.Surface{
    .dll_name = dll_name,
    .stem = stem,
    .exports = &exports,
};

pub fn findExport(function_name: []const u8) ?export_contract.Export {
    return surface.find(function_name);
}
