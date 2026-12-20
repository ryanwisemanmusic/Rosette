const std = @import("std");
const s = @import("secret.zig").bytes;
inline fn r(comptime off: usize) u64 {
    return std.mem.readInt(u64, s[off..][0..8], .little);
}
const Table = extern struct { lo: u64, hi: u64, mid: u64, mx1: u64, mx2: u64, p2: u64, p3: u64, small: u64, empty: u64 };
const table: Table = .{ .lo = r(24) ^ r(32), .hi = r(40) ^ r(48), .mid = r(8) ^ r(16), .mx1 = 0x165667919E3779F9, .mx2 = 0x9FB21C651E98DF25, .p2 = 0xC2B2AE3D27D4EB4F, .p3 = 0x165667B19E3779F9, .small = @as(u64, std.mem.readInt(u32, s[0..4], .little) ^ std.mem.readInt(u32, s[4..8], .little)), .empty = r(56) ^ r(64) };
pub inline fn hash(p: []const u8) u64 {
    const n = p.len;
    if (n > 8) return asm volatile (
        \\ldr x9, [%[p]]
        \\add x10, %[p], %[n]
        \\ldur x10, [x10, #-8]
        \\ldp x11, x12, [%[t]]
        \\eor x9, x9, x11
        \\eor x10, x10, x12
        \\rev x14, x9
        \\mul x13, x9, x10
        \\umulh x9, x9, x10
        \\eor x9, x9, x13
        \\add x9, x9, x10
        \\add x9, x9, x14
        \\add x9, x9, %[n]
        \\ldr x10, [%[t], #24]
        \\eor x9, x9, x9, lsr #37
        \\mul x9, x9, x10
        \\eor %[out], x9, x9, lsr #32
        : [out] "=&r" (-> u64),
        : [p] "r" (p.ptr),
          [n] "r" (n),
          [t] "r" (&table),
        : .{ .x9 = true, .x10 = true, .x11 = true, .x12 = true, .x13 = true, .x14 = true, .memory = true });
    if (n >= 4) return asm volatile (
        \\ldr w9, [%[p]]
        \\add x10, %[p], %[n]
        \\ldur w10, [x10, #-4]
        \\orr x9, x10, x9, lsl #32
        \\ldr x10, [%[t], #16]
        \\eor x9, x9, x10
        \\ror x10, x9, #15
        \\eor x10, x10, x9, ror #40
        \\eor x9, x9, x10
        \\ldr x10, [%[t], #32]
        \\mul x9, x9, x10
        \\add x11, %[n], x9, lsr #35
        \\eor x9, x9, x11
        \\mul x9, x9, x10
        \\eor %[out], x9, x9, lsr #28
        : [out] "=&r" (-> u64),
        : [p] "r" (p.ptr),
          [n] "r" (n),
          [t] "r" (&table),
        : .{ .x9 = true, .x10 = true, .x11 = true, .memory = true });
    if (n == 0) return 0x2d06800538d394c2;
    const combined = (@as(u32, p[0]) << 16) | (@as(u32, p[n >> 1]) << 24) | p[n - 1] | (@as(u32, @intCast(n)) << 8);
    var h = @as(u64, combined) ^ table.small;
    h = (h ^ (h >> 33)) *% table.p2;
    h = (h ^ (h >> 29)) *% table.p3;
    return h ^ (h >> 32);
}
