//! Kernel32 Fiber Local Storage slots for the current PE32 guest executor.
//!
//! PE32 keeps a per-executor table. The PE64 guest uses the process-wide
//! allocation helpers below and stores values with its active guest-thread
//! context, separate from the TEB's static and dynamic TLS slots.

pub const capacity = 128;
pub const out_of_indexes: u32 = 0xFFFF_FFFF;

pub const Table = struct {
    values: [capacity]u32 = [_]u32{0} ** capacity,
    callbacks: [capacity]u32 = [_]u32{0} ** capacity,
    allocated: [capacity]bool = [_]bool{false} ** capacity,

    pub fn allocate(self: *Table, callback: u32) u32 {
        for (&self.allocated, 0..) |*is_allocated, index| {
            if (is_allocated.*) continue;
            is_allocated.* = true;
            self.values[index] = 0;
            self.callbacks[index] = callback;
            return @intCast(index);
        }
        return out_of_indexes;
    }

    pub fn free(self: *Table, index: u32) bool {
        if (index >= capacity or !self.allocated[index]) return false;
        self.allocated[index] = false;
        self.values[index] = 0;
        self.callbacks[index] = 0;
        return true;
    }

    pub fn get(self: *const Table, index: u32) ?u32 {
        if (index >= capacity or !self.allocated[index]) return null;
        return self.values[index];
    }

    pub fn set(self: *Table, index: u32, value: u32) bool {
        if (index >= capacity or !self.allocated[index]) return false;
        self.values[index] = value;
        return true;
    }
};

/// Process-level FLS allocation for the PE64 runtime. Unlike the PE32
/// `Table`, values are selected from the active guest thread context so a
/// worker never observes its owner's FLS value.
pub const GuestValue = struct {
    valid: bool = false,
    value: u64 = 0,
};

pub fn allocateGuest(state: anytype, callback: u64) u32 {
    for (&state.windows_fls_allocated, 0..) |*allocated, index| {
        if (allocated.*) continue;
        allocated.* = true;
        state.windows_fls_callbacks[index] = callback;
        state.windowsGuestContextField("windows_last_error").* = 0;
        return @intCast(index);
    }
    state.windowsGuestContextField("windows_last_error").* = 8; // ERROR_NOT_ENOUGH_MEMORY
    return out_of_indexes;
}

pub fn getGuest(state: anytype, index: u64) GuestValue {
    if (!isGuestAllocated(state, index)) return .{};
    return .{
        .valid = true,
        .value = state.windowsGuestContextField("windows_fls_slots").*[@intCast(index)],
    };
}

pub fn setGuest(state: anytype, index: u64, value: u64) bool {
    if (!isGuestAllocated(state, index)) {
        state.windowsGuestContextField("windows_last_error").* = 87; // ERROR_INVALID_PARAMETER
        return false;
    }
    state.windowsGuestContextField("windows_fls_slots").*[@intCast(index)] = value;
    state.windowsGuestContextField("windows_last_error").* = 0;
    return true;
}

pub fn freeGuest(state: anytype, index: u64) bool {
    if (!isGuestAllocated(state, index)) {
        state.windowsGuestContextField("windows_last_error").* = 87; // ERROR_INVALID_PARAMETER
        return false;
    }

    const slot: usize = @intCast(index);
    state.windows_fls_allocated[slot] = false;
    state.windows_fls_callbacks[slot] = 0;
    state.windowsGuestContextField("windows_last_error").* = 0;

    // A freed index cannot expose stale data if it is later reused.
    state.windows_fls_slots[slot] = 0;
    for (state.windows_guest_threads) |*thread| {
        thread.context.windows_fls_slots[slot] = 0;
    }
    return true;
}

fn isGuestAllocated(state: anytype, index: u64) bool {
    return index < @as(u64, @intCast(state.windows_fls_allocated.len)) and
        state.windows_fls_allocated[@intCast(index)];
}
