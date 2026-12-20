//! Kernel32 thread stack guarantee state for the PE guest runtime.

const teb_stack_base_offset: u64 = 0x08;
const teb_stack_limit_offset: u64 = 0x10;
const error_noaccess: u32 = 998;
const error_invalid_parameter: u32 = 87;

pub const Result = struct {
    success: bool,
    error_code: u32 = 0,
};

/// Applies SetThreadStackGuarantee to the current guest thread. The TEB stack
/// range is the reserve represented by Rosetta's current guest stack mapping.
/// A zero request queries the current guarantee; smaller requests leave the
/// existing guarantee in place, matching Windows' minimum-guarantee behavior.
pub fn setThreadStackGuarantee(state: anytype, parameter: u64) Result {
    if (parameter == 0 or state.guestMemoryConst(parameter, 4) == null) {
        return .{ .success = false, .error_code = error_noaccess };
    }

    const teb = state.windowsGuestContextField("regs").*.segments.gs.base;
    if (teb == 0 or teb > @import("std").math.maxInt(u64) - teb_stack_limit_offset - 8) {
        return .{ .success = false, .error_code = error_invalid_parameter };
    }
    if (state.guestMemoryConst(teb + teb_stack_base_offset, 16) == null) {
        return .{ .success = false, .error_code = error_invalid_parameter };
    }

    const stack_base = state.read64(teb + teb_stack_base_offset);
    const stack_limit = state.read64(teb + teb_stack_limit_offset);
    if (stack_base <= stack_limit) {
        return .{ .success = false, .error_code = error_invalid_parameter };
    }

    const guarantee = state.windowsGuestContextField("windows_stack_guarantee_bytes");
    const previous = guarantee.*;
    const requested = state.read32(parameter);
    if (requested > stack_base - stack_limit) {
        return .{ .success = false, .error_code = error_invalid_parameter };
    }

    state.write32(parameter, previous);
    if (requested > previous) guarantee.* = requested;
    return .{ .success = true };
}
