//! Stable guest-side descriptor handle arithmetic.
//!
//! D3D12 descriptor handles are opaque integers whose increment is selected
//! by the implementation. Rosette publishes these logical increments to the
//! guest and must use the same values in its descriptor heap registry. They
//! are independent of Vulkan descriptor sizes or Metal argument-buffer layout.

const std = @import("std");

pub const HeapType = enum(u32) {
    cbv_srv_uav = 0,
    sampler = 1,
    render_target = 2,
    depth_stencil = 3,
};

pub const Error = error{ UnknownHeapType, HandleOverflow };

/// Rosette's guest ABI slot sizes. Resource descriptors have a 32-byte
/// record; the other descriptor classes use 16-byte records. These values
/// must not be replaced with `VkDescriptor*` sizes: the guest never sees host
/// descriptor storage.
pub fn incrementForRawType(raw_type: u32) ?u32 {
    if (raw_type > @intFromEnum(HeapType.depth_stencil)) return null;
    const heap_type: HeapType = @enumFromInt(raw_type);
    return switch (heap_type) {
        .cbv_srv_uav => 32,
        .sampler, .render_target, .depth_stencil => 16,
    };
}

pub fn rangeBytes(raw_type: u32, descriptor_count: u32) Error!u64 {
    const increment = incrementForRawType(raw_type) orelse return error.UnknownHeapType;
    return std.math.mul(u64, descriptor_count, increment) catch error.HandleOverflow;
}

pub fn handleAt(raw_type: u32, base: u64, index: u32) Error!u64 {
    const increment = incrementForRawType(raw_type) orelse return error.UnknownHeapType;
    const offset = std.math.mul(u64, index, increment) catch return error.HandleOverflow;
    return std.math.add(u64, base, offset) catch error.HandleOverflow;
}

test "guest descriptor increments are stable across host backends" {
    try std.testing.expectEqual(@as(?u32, 32), incrementForRawType(0));
    try std.testing.expectEqual(@as(?u32, 16), incrementForRawType(1));
    try std.testing.expectEqual(@as(?u32, 16), incrementForRawType(2));
    try std.testing.expectEqual(@as(?u32, 16), incrementForRawType(3));
    try std.testing.expect(incrementForRawType(4) == null);
    try std.testing.expectEqual(@as(u64, 96), try rangeBytes(0, 3));
    try std.testing.expectEqual(@as(u64, 0x1020), try handleAt(0, 0x1000, 1));
    try std.testing.expectError(error.UnknownHeapType, rangeBytes(4, 1));
    try std.testing.expectError(error.HandleOverflow, handleAt(0, std.math.maxInt(u64) - 1, 1));
}
