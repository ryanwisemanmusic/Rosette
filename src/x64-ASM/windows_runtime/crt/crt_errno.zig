//! Guest CRT errno storage is a thread local int, separate from Win32 last error.
const rt = @import("../../windows_runtime.zig");

pub fn getAddress(state: anytype) u64 {
    const storage = rt.guestErrnoStorage(state);
    if (storage.* == 0) {
        storage.* = state.guestAlloc(4, 4) orelse return 0;
        state.write32(storage.*, 0);
    }
    return storage.*;
}

pub fn set(state: anytype, value: u32) void {
    if (comptime !@hasField(@TypeOf(state.*), "windows_crt_globals")) return;
    setGuest(state, value);
}

fn setGuest(state: anytype, value: u32) void {
    const address = getAddress(state);
    if (address != 0 and state.guestMemory(address, 4) != null) state.write32(address, value);
}

pub fn get(state: anytype) u32 {
    const address = getAddress(state);
    return if (address != 0 and state.guestMemory(address, 4) != null) state.read32(address) else 0;
}
