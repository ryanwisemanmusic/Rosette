//! IEEE binary16 conversion. The default matches half.hpp's indeterminate
//! rounding on IEEE binary32: truncate the significand and overflow to infinity.
const std = @import("std");

pub fn toF32Bits(value: u16) u32 {
    const sign = @as(u32, value & 0x8000) << 16;
    const exp: u32 = (value >> 10) & 31;
    const frac: u32 = value & 1023;
    if (exp == 31) return sign | 0x7f800000 | (frac << 13);
    if (exp != 0) return sign | ((exp + 112) << 23) | (frac << 13);
    if (frac == 0) return sign;
    const shift: u5 = @intCast(@clz(frac) - 21);
    return sign | ((113 - @as(u32, shift)) << 23) | (((frac << shift) & 1023) << 13);
}

pub fn fromF32Bits(bits: u32) u16 {
    const sign: u16 = @truncate((bits >> 16) & 0x8000);
    const exp = (bits >> 23) & 255;
    const frac = bits & 0x7fffff;
    if (exp >= 143) return sign | 0x7c00 | (if (exp == 255) @as(u16, @truncate(frac >> 13)) else 0);
    if (exp >= 113) return sign | @as(u16, @truncate(((exp - 112) << 10) | (frac >> 13)));
    if (exp < 103) return sign;
    return sign | @as(u16, @truncate((frac | 0x800000) >> @as(u5, @intCast(126 - exp))));
}

pub fn toFloat(value: u16) f32 {
    return @bitCast(toF32Bits(value));
}

pub fn fromFloat(value: f32) u16 {
    return fromF32Bits(@bitCast(value));
}

// Non-overlapping input and output. Lengths must match.
pub fn expand(input: []const u16, output: []u32) void {
    std.debug.assert(input.len == output.len);
    var i: usize = 0;
    if (comptime @import("builtin").cpu.arch == .aarch64) {
        while (input.len - i >= 8) : (i += 8) {
            const bits: @Vector(8, u16) = input[i..][0..8].*;
            const raw: @Vector(8, u32) = @intCast(bits);
            const exp = (raw >> @splat(10)) & @as(@Vector(8, u32), @splat(31));
            // Handle subnormals with integer conversion even when FPCR flushes
            // half subnormals. Avoid converting signaling NaNs in hardware.
            if (@reduce(.Or, (exp == @as(@Vector(8, u32), @splat(0))) &
                ((raw & @as(@Vector(8, u32), @splat(1023))) != @as(@Vector(8, u32), @splat(0)))))
            {
                for (input[i..][0..8], output[i..][0..8]) |item, *out| out.* = toF32Bits(item);
                continue;
            }
            const normal = (exp != @as(@Vector(8, u32), @splat(31)));
            const safe_bits: @Vector(8, u16) = @intCast(@select(u32, normal, raw, @as(@Vector(8, u32), @splat(0))));
            const values: @Vector(8, f16) = @bitCast(safe_bits);
            const wide: @Vector(8, f32) = @floatCast(values);
            const result: @Vector(8, u32) = @bitCast(wide);
            // Hardware conversion quiets signaling NaNs. Preserve the
            // reference library's payload and sign for every NaN.
            const payload = ((raw & @as(@Vector(8, u32), @splat(0x8000))) << @splat(16)) |
                @as(@Vector(8, u32), @splat(0x7f800000)) |
                ((raw & @as(@Vector(8, u32), @splat(1023))) << @splat(13));
            output[i..][0..8].* = @select(u32, normal, result, payload);
        }
    }
    const V = @Vector(4, u32);
    while (input.len - i >= 4) : (i += 4) {
        const h: @Vector(4, u16) = input[i..][0..4].*;
        const v: V = @intCast(h);
        const exp = (v >> @splat(10)) & @as(V, @splat(31));
        const normal = ((v & @as(V, @splat(0x8000))) << @splat(16)) |
            ((exp + @as(V, @splat(112))) << @splat(23)) |
            ((v & @as(V, @splat(1023))) << @splat(13));
        if (@reduce(.Or, (exp == @as(V, @splat(0))) | (exp == @as(V, @splat(31))))) {
            for (input[i..][0..4], output[i..][0..4]) |item, *out| out.* = toF32Bits(item);
        } else output[i..][0..4].* = normal;
    }
    for (input[i..], output[i..]) |item, *out| out.* = toF32Bits(item);
}

pub fn contract(input: []const u32, output: []u16) void {
    std.debug.assert(input.len == output.len);
    var i: usize = 0;
    // Four lanes of integer operations preserve truncation and NaN payloads
    // without depending on the host floating-point rounding mode.
    const V = @Vector(4, u32);
    while (input.len - i >= 4) : (i += 4) {
        const v: V = input[i..][0..4].*;
        const exp = (v >> @splat(23)) & @as(V, @splat(255));
        const sign = (v >> @splat(16)) & @as(V, @splat(0x8000));
        const frac = v & @as(V, @splat(0x7fffff));
        const normal = ((exp -% @as(V, @splat(112))) << @splat(10)) |
            ((v >> @splat(13)) & @as(V, @splat(1023)));
        var finite = @select(u32, exp < @as(V, @splat(113)), @as(V, @splat(0)), normal);
        if (@reduce(.Or, (exp >= @as(V, @splat(103))) & (exp < @as(V, @splat(113))))) {
            const shift: @Vector(4, u5) = @intCast((@as(V, @splat(126)) -% exp) & @as(V, @splat(31)));
            const sub = (frac | @as(V, @splat(0x800000))) >> shift;
            finite = @select(u32, exp < @as(V, @splat(113)), @select(u32, exp < @as(V, @splat(103)), @as(V, @splat(0)), sub), normal);
        }
        const nan = @select(u32, exp == @as(V, @splat(255)), frac >> @splat(13), @as(V, @splat(0)));
        const h = sign | @select(u32, exp >= @as(V, @splat(143)), @as(V, @splat(0x7c00)) | nan, finite);
        const packed_half: @Vector(4, u16) = @intCast(h);
        output[i..][0..4].* = packed_half;
    }
    for (input[i..], output[i..]) |v, *out| out.* = fromF32Bits(v);
}

test "all binary16 values round trip including NaN payloads" {
    for (0..65536) |i| {
        const h: u16 = @intCast(i);
        try std.testing.expectEqual(h, fromF32Bits(toF32Bits(h)));
    }
    try std.testing.expectEqual(@as(u32, 0x33800000), toF32Bits(1));
    try std.testing.expectEqual(@as(u32, 0x3f800000), toF32Bits(0x3c00));
    try std.testing.expectEqual(@as(u16, 0x3c00), fromF32Bits(0x3f801fff));
    try std.testing.expectEqual(@as(u16, 0x7c00), fromF32Bits(0x47800000));
    try std.testing.expectEqual(@as(u16, 0x8000), fromF32Bits(0x80000001));
}

test "bulk conversions match scalar across special values and tails" {
    var half_bits: [65536]u16 = undefined;
    var wide: [65536]u32 = undefined;
    var back: [65536]u16 = undefined;
    for (&half_bits, 0..) |*v, i| v.* = @intCast(i);
    expand(&half_bits, &wide);
    contract(&wide, &back);
    for (half_bits, wide, back) |h, f, b| {
        try std.testing.expectEqual(toF32Bits(h), f);
        try std.testing.expectEqual(h, b);
    }
    var random = std.Random.DefaultPrng.init(123);
    for (&wide) |*v| v.* = random.random().int(u32);
    contract(wide[1..], back[1..]);
    for (wide[1..], back[1..]) |f, h| try std.testing.expectEqual(fromF32Bits(f), h);
}

test "bulk contraction matches scalar at every exponent and significand boundary" {
    var input: [2048]u32 = undefined;
    var output: [2048]u16 = undefined;
    var rng = std.Random.DefaultPrng.init(0x51a7);
    for (0..32) |_| {
        for (&input) |*bits| bits.* = rng.random().int(u32);
        contract(&input, &output);
        for (input, output) |bits, half| try std.testing.expectEqual(fromF32Bits(bits), half);
    }
    for (0..256) |exp| {
        for (0..input.len) |i| {
            const fraction: u32 = @as(u32, @truncate(i / 2)) << 13;
            input[i] = (@as(u32, @intCast(exp)) << 23) | fraction |
                (if (i % 2 != 0) @as(u32, 0x80000000) else 0);
        }
        contract(&input, &output);
        for (input, output) |bits, half| try std.testing.expectEqual(fromF32Bits(bits), half);
    }
}
