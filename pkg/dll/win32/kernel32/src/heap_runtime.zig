//! Kernel32 heap allocation flag semantics.
//!
//! Guest heap ownership and address bounds are handled by the shared PE32
//! runtime. This module contains the behavior specific to Kernel32's HeapAlloc
//! flags so other allocation APIs can keep their own flag contracts.

pub const heap_zero_memory: u32 = 0x0000_0008;
pub const process_heap_handle: u64 = 0xFFFF_F000_0000_0100;

/// HeapFree and RtlFreeHeap return a Win32 BOOLEAN/BOOL result. Returning
/// zero after a successful release makes allocators treat ordinary frees as
/// failures and can drive guest runtimes into their panic path.
pub fn freeResult(succeeded: bool) u64 {
    return if (succeeded) 1 else 0;
}

/// GlobalFree and LocalFree return NULL on success, or the original handle on
/// failure. Keep this distinct from HeapFree's BOOL return convention.
pub fn globalFreeResult(succeeded: bool, handle: u64) u64 {
    return if (succeeded) 0 else handle;
}

/// Windows uses SIZE_T(-1) to report that an allocation is not a valid block
/// in the requested heap. Rosette's PE heap records preserve the requested
/// block size, which is the value HeapSize promises to return.
pub fn allocationSize(records: anytype, guest_base: u64) ?u64 {
    for (records) |record| {
        if (record.active and record.guest_base == guest_base) return record.length;
    }
    return null;
}

pub fn initializeAllocation(flags: u32, allocation: []u8) void {
    if (flags & heap_zero_memory != 0) @memset(allocation, 0);
}
