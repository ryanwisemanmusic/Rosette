//! Declared COM-base exports used by the PE32 WinRT apartment probe and PE64
//! WinRT capability probes.

const std = @import("std");
const export_contract = @import("dll_win32_export_contract");

pub const dll_name = "combase.dll";
pub const stem = "combase";
pub const match_prefix = "";
pub const subsystem_name = "component_object";

pub const degraded_imports = [_][]const u8{
    "RoActivateInstance",
    "RoGetActivationFactory",
};

pub const exports = [_]export_contract.Export{
    .{ .name = "RoActivateInstance", .arity = 2, .convention = .hresult, .behaviour = .modelled, .reviewed = true, .note = "clears the guest output pointer and reports that no host WinRT class factory is available" },
    .{ .name = "RoGetActivationFactory", .arity = 3, .convention = .hresult, .behaviour = .modelled, .reviewed = true, .note = "clears the guest output pointer and reports that no host WinRT class factory is available" },
    .{ .name = "RoInitialize", .arity = 1, .convention = .hresult, .behaviour = .modelled, .reviewed = true, .note = "tracks the PE32 guest's COM apartment count for supported WinRT initialization modes" },
    .{ .name = "RoUninitialize", .arity = 0, .convention = .void_call, .behaviour = .modelled, .zero_is_an_answer = true, .reviewed = true, .note = "releases a matching guest apartment initialization reference" },
};

pub const surface = export_contract.Surface{
    .dll_name = dll_name,
    .stem = stem,
    .exports = &exports,
};

pub fn matches(name: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(name, stem)) return true;
    return name.len == stem.len + 4 and
        std.ascii.eqlIgnoreCase(name[0..stem.len], stem) and
        std.ascii.eqlIgnoreCase(name[stem.len..], ".dll");
}

pub fn hasDegradedImport(function_name: []const u8) bool {
    for (degraded_imports) |known| {
        if (std.mem.eql(u8, function_name, known)) return true;
    }
    return false;
}

pub fn findExport(function_name: []const u8) ?export_contract.Export {
    return surface.find(function_name);
}
