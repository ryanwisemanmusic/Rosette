//! VEX F16C packed f32-to-f16 conversion support.
//!
//! The conversion is performed from the source bit pattern rather than
//! through the host's default f16 cast, because VCVTPS2PH supports four
//! rounding modes and can select the guest MXCSR rounding mode.
const std = @import("std");

pub const RoundingMode = enum(u2) {
    nearest_even = 0,
    down = 1,
    up = 2,
    toward_zero = 3,
};

pub fn roundingMode(immediate: u8, mxcsr: u32) RoundingMode {
    const encoded: u2 = if ((immediate & 0x04) != 0)
        @truncate((mxcsr >> 13) & 0x03)
    else
        @truncate(immediate & 0x03);
    return @enumFromInt(encoded);
}

fn roundMagnitude(value: u32, shift: u32, negative: bool, mode: RoundingMode) u32 {
    if (value == 0) return 0;

    const quotient: u32 = if (shift < 32) value >> @intCast(shift) else 0;
    const remainder_nonzero = if (shift >= 32)
        value != 0
    else
        (value & ((@as(u32, 1) << @intCast(shift)) - 1)) != 0;
    if (!remainder_nonzero) return quotient;

    const increment = switch (mode) {
        .nearest_even => blk: {
            if (shift == 0 or shift >= 32) break :blk false;
            const remainder = value & ((@as(u32, 1) << @intCast(shift)) - 1);
            const halfway = @as(u32, 1) << @intCast(shift - 1);
            break :blk remainder > halfway or (remainder == halfway and (quotient & 1) != 0);
        },
        .down => negative,
        .up => !negative,
        .toward_zero => false,
    };
    return quotient + @as(u32, @intFromBool(increment));
}

fn overflowToHalf(sign: u16, negative: bool, mode: RoundingMode) u16 {
    const infinity = switch (mode) {
        .nearest_even => true,
        .down => negative,
        .up => !negative,
        .toward_zero => false,
    };
    const magnitude: u16 = if (infinity) 0x7C00 else 0x7BFF;
    return sign | magnitude;
}

/// Convert the raw IEEE-754 binary32 bits to binary16, honoring the RC mode
/// used by VCVTPS2PH. `MXCSR` exception status is maintained by the runtime's
/// broader floating-point policy; this helper models the numerical result.
pub fn f32BitsToF16(value: u32, mode: RoundingMode) u16 {
    const sign: u16 = @truncate((value >> 16) & 0x8000);
    const negative = sign != 0;
    const exponent: u32 = (value >> 23) & 0xFF;
    const fraction = value & 0x007F_FFFF;

    if (exponent == 0xFF) {
        if (fraction == 0) return sign | 0x7C00;
        // Preserve the high payload bits and quiet signaling NaNs.
        const payload: u16 = @truncate(fraction >> 13);
        return sign | 0x7C00 | payload | 0x0200;
    }

    if (exponent == 0) {
        if (fraction == 0) return sign;
        // Every binary32 subnormal is smaller than a binary16 subnormal. The
        // directed modes can still round a nonzero value to the least half.
        return sign | @as(u16, @intCast(roundMagnitude(fraction, 125, negative, mode)));
    }

    var half_exponent: i32 = @as(i32, @intCast(exponent)) - 112;
    const significand = fraction | 0x0080_0000;
    if (half_exponent > 30) return overflowToHalf(sign, negative, mode);

    if (half_exponent <= 0) {
        const shift: u32 = @intCast(14 - half_exponent);
        const subnormal = roundMagnitude(significand, shift, negative, mode);
        // Rounding the largest subnormal can carry into the least normal.
        return sign | @as(u16, @intCast(@min(subnormal, 0x0400)));
    }

    var rounded_significand = roundMagnitude(significand, 13, negative, mode);
    if (rounded_significand == 0x0800) {
        rounded_significand = 0;
        half_exponent += 1;
        if (half_exponent > 30) return overflowToHalf(sign, negative, mode);
    }
    return sign |
        (@as(u16, @intCast(half_exponent)) << 10) |
        @as(u16, @truncate(rounded_significand - 0x0400));
}

/// Convert four or eight packed f32 lanes into their little-endian f16 bit
/// patterns. The returned XMM image is zero above the produced lanes, as
/// required by the VEX destination width.
pub fn convertPacked(source: [32]u8, vector_256: bool, mode: RoundingMode) [16]u8 {
    var result = [_]u8{0} ** 16;
    const lane_count: usize = if (vector_256) 8 else 4;
    for (0..lane_count) |lane| {
        const source_offset = lane * 4;
        const source_bits = std.mem.readInt(u32, source[source_offset..][0..4], .little);
        const half_bits = f32BitsToF16(source_bits, mode);
        std.mem.writeInt(u16, result[lane * 2 ..][0..2], half_bits, .little);
    }
    return result;
}

test "f32 to f16 converts normal, subnormal, infinity, and NaN values" {
    try std.testing.expectEqual(@as(u16, 0x3C00), f32BitsToF16(0x3F80_0000, .nearest_even)); // 1
    try std.testing.expectEqual(@as(u16, 0xC000), f32BitsToF16(0xC000_0000, .nearest_even)); // -2
    try std.testing.expectEqual(@as(u16, 0x7BFF), f32BitsToF16(0x477F_E000, .nearest_even)); // 65504
    try std.testing.expectEqual(@as(u16, 0x7C00), f32BitsToF16(0x7F80_0000, .nearest_even)); // +inf
    try std.testing.expectEqual(@as(u16, 0xFC00), f32BitsToF16(0xFF80_0000, .nearest_even)); // -inf
    try std.testing.expectEqual(@as(u16, 0x0001), f32BitsToF16(0x3380_0000, .nearest_even)); // 2^-24
    try std.testing.expectEqual(@as(u16, 0x0400), f32BitsToF16(0x3880_0000, .nearest_even)); // 2^-14
    try std.testing.expectEqual(@as(u16, 0x7E00), f32BitsToF16(0x7FC0_0000, .nearest_even)); // quiet NaN
}

test "f32 to f16 honors all four directed rounding modes" {
    const halfway_above_one = 0x3F80_1000; // 1 + 2^-11, exactly halfway
    try std.testing.expectEqual(@as(u16, 0x3C00), f32BitsToF16(halfway_above_one, .nearest_even));
    try std.testing.expectEqual(@as(u16, 0x3C00), f32BitsToF16(halfway_above_one, .down));
    try std.testing.expectEqual(@as(u16, 0x3C01), f32BitsToF16(halfway_above_one, .up));
    try std.testing.expectEqual(@as(u16, 0x3C00), f32BitsToF16(halfway_above_one, .toward_zero));
    try std.testing.expectEqual(@as(u16, 0xBC01), f32BitsToF16(halfway_above_one | 0x8000_0000, .down));
    try std.testing.expectEqual(@as(u16, 0x8001), f32BitsToF16(0xB300_0000, .down)); // -2^-25
    try std.testing.expectEqual(@as(u16, 0x8000), f32BitsToF16(0xB300_0000, .up));
}

test "f32 to f16 overflow follows the sign and rounding direction" {
    try std.testing.expectEqual(@as(u16, 0x7C00), f32BitsToF16(0x4788_B800, .nearest_even)); // 70000
    try std.testing.expectEqual(@as(u16, 0x7BFF), f32BitsToF16(0x4788_B800, .down));
    try std.testing.expectEqual(@as(u16, 0x7C00), f32BitsToF16(0x4788_B800, .up));
    try std.testing.expectEqual(@as(u16, 0xFBFF), f32BitsToF16(0xC788_B800, .up));
    try std.testing.expectEqual(@as(u16, 0xFC00), f32BitsToF16(0xC788_B800, .down));
}

test "VCVTPS2PH selects immediate or MXCSR rounding and clears unused output" {
    try std.testing.expectEqual(RoundingMode.nearest_even, roundingMode(0x04, 0x0000));
    try std.testing.expectEqual(RoundingMode.up, roundingMode(0x04, 0x4000));
    try std.testing.expectEqual(RoundingMode.toward_zero, roundingMode(0x03, 0x4000));

    var source = [_]u8{0} ** 32;
    std.mem.writeInt(u32, source[0..4], 0x3F80_0000, .little);
    std.mem.writeInt(u32, source[4..8], 0x4000_0000, .little);
    std.mem.writeInt(u32, source[16..20], 0x4040_0000, .little);
    const xmm = convertPacked(source, false, .nearest_even);
    try std.testing.expectEqual(@as(u16, 0x3C00), std.mem.readInt(u16, xmm[0..2], .little));
    try std.testing.expectEqual(@as(u16, 0x4000), std.mem.readInt(u16, xmm[2..4], .little));
    try std.testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, xmm[8..16], .little));

    const ymm = convertPacked(source, true, .nearest_even);
    try std.testing.expectEqual(@as(u16, 0x4200), std.mem.readInt(u16, ymm[8..10], .little));
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, ymm[10..12], .little));
}
