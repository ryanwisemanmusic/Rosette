//! Narrow, explicit import inventory for VCRUNTIME140.dll.
//! Unknown VCRUNTIME exports remain unsupported rather than falling through
//! to a generic C-runtime answer.

const std = @import("std");

pub fn isKnownImport(dll_name: []const u8, function_name: []const u8) bool {
    if (!std.ascii.eqlIgnoreCase(dll_name, "vcruntime140.dll") and
        !std.ascii.eqlIgnoreCase(dll_name, "vcruntime140")) return false;
    return std.mem.eql(u8, function_name, "wcsrchr") or
        std.mem.eql(u8, function_name, "_set_purecall_handler");
}

pub fn handle(comptime api: type, state: anytype, dll_name: []const u8, function_name: []const u8, direct_return_rip: ?u64) bool {
    if (!isKnownImport(dll_name, function_name) or !std.mem.eql(u8, function_name, "_set_purecall_handler")) return false;

    const handler = api._arg(state, 0, direct_return_rip);
    const previous = state.windows_purecall_handler;
    state.windows_purecall_handler = handler;
    api._guestStateField(state, "regs").*.rax = previous;
    if (state.diagnose_abi) {
        api._log.info("VCRUNTIME purecall handler registered: handler=0x{x} previous=0x{x}", .{ handler, previous });
    }
    api._finish(state, direct_return_rip);
    return true;
}

test "only the exact VCRUNTIME wide reverse-search import is admitted" {
    try std.testing.expect(isKnownImport("VCRUNTIME140.dll", "wcsrchr"));
    try std.testing.expect(isKnownImport("vcruntime140.dll", "wcsrchr"));
    try std.testing.expect(isKnownImport("VCRUNTIME140.dll", "_set_purecall_handler"));
    try std.testing.expect(!isKnownImport("vcruntime140.dll", "wcschr"));
    try std.testing.expect(!isKnownImport("third_party.dll", "wcsrchr"));
}
