//! CPU-only baseline comparison for binary32-to-binary16 conversion.
const std = @import("std");
const current = @import("root.zig");
const fromF32Bits = current.fromF32Bits;
pub fn contract(input: []const u32, output: []u16) void {
    std.debug.assert(input.len == output.len);
    var i: usize = 0;
    if (comptime @import("builtin").cpu.arch == .aarch64) {
        const U = @Vector(8, u32);
        const H = @Vector(8, u16);
        while (input.len - i >= 8) : (i += 8) {
            const raw: U = input[i..][0..8].*;
            const magnitude = raw & @as(U, @splat(0x7fffffff));
            const exp = (raw >> @splat(23)) & @as(U, @splat(255));
            // Keep subnormal handling independent of FPCR and avoid feeding
            // signaling NaNs to floating-point instructions.
            if (@reduce(.Or, (exp >= @as(U, @splat(103))) & (exp < @as(U, @splat(113))))) {
                for (input[i..][0..8], output[i..][0..8]) |f, *h| h.* = fromF32Bits(f);
                continue;
            }
            const normal = (exp >= @as(U, @splat(113))) & (exp < @as(U, @splat(143)));
            const safe = @select(u32, normal, magnitude, @as(U, @splat(0)));
            const value: @Vector(8, f32) = @bitCast(safe);
            const rounded: @Vector(8, f16) = @floatCast(value);
            const rounded_bits: H = @bitCast(rounded);
            const widened: @Vector(8, f32) = @floatCast(rounded);
            const widened_bits: U = @bitCast(widened);
            // Correct rounding toward zero using the original magnitude.
            const adjusted = rounded_bits -% @as(H, @intFromBool(widened_bits > magnitude));
            const special: H = @as(H, @splat(0x7c00)) |
                @as(H, @intCast(@select(u32, exp == @as(U, @splat(255)), (raw & @as(U, @splat(0x7fffff))) >> @splat(13), @as(U, @splat(0)))));
            const sign: H = @intCast((raw >> @splat(16)) & @as(U, @splat(0x8000)));
            output[i..][0..8].* = sign | @select(u16, exp >= @as(U, @splat(143)), special, adjusted);
        }
    }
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

fn now() u64 {
    var t: std.c.timespec = undefined;
    std.debug.assert(std.c.clock_gettime(.MONOTONIC, &t) == 0);
    return @as(u64, @intCast(t.sec)) * std.time.ns_per_s + @as(u64, @intCast(t.nsec));
}
fn sample(comptime baseline: bool, input: []const u32, output: []u16) u64 {
    const start = now();
    for (0..200) |_| {
        if (baseline) contract(input, output) else current.contract(input, output);
        std.mem.doNotOptimizeAway(output.ptr);
        std.mem.doNotOptimizeAway(output[0]);
    }
    return now() - start;
}
pub fn main() void {
    var random = std.Random.DefaultPrng.init(42);
    var input: [65536]u32 = undefined;
    var a: [65536]u16 = undefined;
    var b: [65536]u16 = undefined;
    for (0..3) |distribution| {
        for (&input) |*v| {
            v.* = switch (distribution) {
                0 => random.random().int(u32),
                1 => 0x3f000000 | (random.random().int(u32) & 0x00ffffff),
                else => 0x33000000 | (random.random().int(u32) & 0x057fffff),
            };
        }
        contract(&input, &a);
        current.contract(&input, &b);
        if (!std.mem.eql(u16, &a, &b)) @panic("conversion mismatch");
        for (0..7) |pair| {
            for (0..2) |arm| {
                const baseline = (pair + arm) % 2 == 0;
                const ns = if (baseline) sample(true, &input, &a) else sample(false, &input, &b);
                std.debug.print("HALF_CONTRACT distribution={d} pair={d} baseline={} ns={d}\n", .{ distribution, pair, baseline, ns });
            }
        }
    }
}
