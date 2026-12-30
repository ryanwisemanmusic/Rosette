//! C-locale character tests and conversions use only the calling guest's
//! registers. The ordinary dispatcher uses the same classification function.
const std = @import("std");
const locale = @import("c_locale_classification.zig");

const Operation = enum { classify, lower, upper };

fn operation(name: []const u8) ?Operation {
    if (name.len < 3) return null;
    if (std.mem.eql(u8, name, "tolower")) return .lower;
    if (std.mem.eql(u8, name, "toupper")) return .upper;
    inline for (.{ "isalnum", "isalpha", "isblank", "iscntrl", "isgraph", "islower", "isprint", "ispunct", "isspace", "isupper", "isxdigit" }) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return .classify;
    }
    return null;
}

fn isModule(dll: []const u8) bool {
    inline for (.{
        "msvcrt.dll",                       "ucrtbase.dll",                      "ucrtbased.dll",
        "api-ms-win-crt-string-l1-1-0.dll", "api-ms-win-crt-private-l1-1-0.dll",
    }) |candidate| {
        if (std.ascii.eqlIgnoreCase(dll, candidate)) return true;
    }
    return false;
}

pub fn tryFunction(host: anytype, state: anytype, dll: []const u8, name: []const u8, rip: ?u64) bool {
    const State = @TypeOf(state.*);
    if (comptime !@hasDecl(State, "windowsFastCrtImportMayBypassRuntimeLock") or
        !@hasDecl(State, "windowsGuestContextField") or
        !@hasField(State, "windows_runtime_enabled") or !@hasField(State, "diagnose_abi")) return false;
    if (name.len < 2 or (name[0] != 'i' and name[0] != 't')) return false;
    const op = operation(name) orelse return false;
    if (!isModule(dll) or rip == null or !state.windows_runtime_enabled or state.diagnose_abi or
        !state.windowsFastCrtImportMayBypassRuntimeLock()) return false;

    const scope = host.begin(state);
    defer host.end(state, scope);
    const regs = state.windowsGuestContextField("regs");
    const value = regs.rcx;
    regs.rax = switch (op) {
        .classify => @intFromBool(locale.cLocaleIsWideClass(value, locale.cLocaleWctypeDescriptor(name[2..]))),
        .lower => if (value >= 'A' and value <= 'Z') value + ('a' - 'A') else value,
        .upper => if (value >= 'a' and value <= 'z') value - ('a' - 'A') else value,
    };
    host.completeCall(state, rip);
    return true;
}
