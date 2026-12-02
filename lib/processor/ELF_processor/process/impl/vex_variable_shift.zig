//! AVX2 variable per-dword shift semantics shared by VPSRLVD, VPSRAVD,
//! and VPSLLVD execution paths.
const std = @import("std");

pub const Operation = enum {
    shift_left_logical,
    shift_right_logical,
    shift_right_arithmetic,
};

/// Apply a VEX variable dword shift to four or eight lanes. Counts at or above
/// 32 produce zero for logical shifts and the source sign bit for arithmetic
/// right shift. Unused YMM bytes remain zero for the VEX.128 form.
pub fn apply(lhs: [32]u8, counts: [32]u8, vector_256: bool, operation: Operation) [32]u8 {
    var result = [_]u8{0} ** 32;
    const lane_count: usize = if (vector_256) 8 else 4;
    for (0..lane_count) |lane| {
        const offset = lane * 4;
        const value = std.mem.readInt(u32, lhs[offset..][0..4], .little);
        const count = std.mem.readInt(u32, counts[offset..][0..4], .little);
        const shifted: u32 = if (count >= 32) switch (operation) {
            .shift_left_logical, .shift_right_logical => 0,
            .shift_right_arithmetic => if ((value & 0x8000_0000) != 0) 0xFFFF_FFFF else 0,
        } else blk: {
            const amount: u5 = @truncate(count);
            break :blk switch (operation) {
                .shift_left_logical => value << amount,
                .shift_right_logical => value >> amount,
                .shift_right_arithmetic => @bitCast(@as(i32, @bitCast(value)) >> amount),
            };
        };
        std.mem.writeInt(u32, result[offset..][0..4], shifted, .little);
    }
    return result;
}

test "VPSLLVD shifts per dword and clears unused lanes" {
    var lhs = [_]u8{0} ** 32;
    var counts = [_]u8{0} ** 32;
    std.mem.writeInt(u32, lhs[0..4], 1, .little);
    std.mem.writeInt(u32, lhs[4..8], 0x8000_0000, .little);
    std.mem.writeInt(u32, lhs[8..12], 0x1234_5678, .little);
    std.mem.writeInt(u32, counts[0..4], 1, .little);
    std.mem.writeInt(u32, counts[4..8], 1, .little);
    std.mem.writeInt(u32, counts[8..12], 32, .little);
    std.mem.writeInt(u32, lhs[16..20], 3, .little);
    std.mem.writeInt(u32, counts[16..20], 2, .little);

    const xmm = apply(lhs, counts, false, .shift_left_logical);
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, xmm[0..4], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, xmm[4..8], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, xmm[8..12], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, xmm[16..20], .little));

    const ymm = apply(lhs, counts, true, .shift_left_logical);
    try std.testing.expectEqual(@as(u32, 12), std.mem.readInt(u32, ymm[16..20], .little));
}

test "VPSRLVD and VPSRAVD handle high counts and signed fill" {
    var lhs = [_]u8{0} ** 32;
    var counts = [_]u8{0} ** 32;
    std.mem.writeInt(u32, lhs[0..4], 0x8000_0000, .little);
    std.mem.writeInt(u32, lhs[4..8], 0x8000_0000, .little);
    std.mem.writeInt(u32, counts[0..4], 31, .little);
    std.mem.writeInt(u32, counts[4..8], 0xFFFF_FFFF, .little);

    const logical = apply(lhs, counts, false, .shift_right_logical);
    const arithmetic = apply(lhs, counts, false, .shift_right_arithmetic);
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, logical[0..4], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, logical[4..8], .little));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), std.mem.readInt(u32, arithmetic[0..4], .little));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), std.mem.readInt(u32, arithmetic[4..8], .little));
}
