//! Focused UCRT file-mode imports used during PE process initialization.
//!
//! This layer only models `_set_fmode`'s process-global value. Per-file text
//! translation remains a separate CRT behavior and is not implied here.

const std = @import("std");

pub fn isKnownImport(dll_name: []const u8, function_name: []const u8) bool {
    const is_stdio = std.ascii.eqlIgnoreCase(dll_name, "api-ms-win-crt-stdio-l1-1-0.dll") or
        std.ascii.eqlIgnoreCase(dll_name, "api-ms-win-crt-stdio-l1-1-0") or
        std.ascii.eqlIgnoreCase(dll_name, "ucrtbase.dll") or
        std.ascii.eqlIgnoreCase(dll_name, "ucrtbase");
    return is_stdio and std.mem.eql(u8, function_name, "_set_fmode");
}

pub fn handle(comptime api: type, state: anytype, dll_name: []const u8, function_name: []const u8, direct_return_rip: ?u64) bool {
    if (!isKnownImport(dll_name, function_name)) return false;

    const requested: u32 = @truncate(api._arg(state, 0, direct_return_rip));
    // UCRT accepts _O_TEXT, _O_BINARY, and the legacy _O_WTEXT mode for this
    // API. The first value is the startup call observed in the supplied PE.
    if (requested != 0x4000 and requested != 0x8000 and requested != 0x10000) {
        api._guestStateField(state, "windows_last_error").* = 22; // EINVAL
        api._guestStateField(state, "regs").*.rax = 22;
        api._finish(state, direct_return_rip);
        return true;
    }

    api._stdio_flush.initStorage(state, &state.windows_fmode_storage);
    if (state.windows_fmode_storage == 0) {
        api._guestStateField(state, "windows_last_error").* = 12; // ENOMEM
        api._guestStateField(state, "regs").*.rax = 12;
    } else {
        state.write32(state.windows_fmode_storage, requested);
        api._guestStateField(state, "windows_last_error").* = 0;
        api._guestStateField(state, "regs").*.rax = 0;
    }
    api._finish(state, direct_return_rip);
    return true;
}
