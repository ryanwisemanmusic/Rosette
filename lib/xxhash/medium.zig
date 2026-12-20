//! AArch64 unseeded XXH3 for 17–32 byte inputs. The caller checks the length.
const std = @import("std");
const secret = @import("secret.zig").bytes;
const Table = extern struct { key: [32]u8, prime: u64, mul: u64 };
const table: Table = .{ .key = secret[0..32].*, .prime = 0x9E3779B185EBCA87, .mul = 0x165667919E3779F9 };
pub inline fn hash(p: []const u8) u64 {
    return asm volatile (
        \\ldp x9, x10, [%[p]]
        \\ldp x11, x12, [%[key]]
        \\eor x9, x9, x11
        \\eor x10, x10, x12
        \\mul x13, x9, x10
        \\umulh x9, x9, x10
        \\eor x9, x9, x13
        \\add x14, %[p], %[n]
        \\ldp x10, x11, [x14, #-16]
        \\ldp x12, x13, [%[key], #16]
        \\eor x10, x10, x12
        \\eor x11, x11, x13
        \\mul x12, x10, x11
        \\umulh x10, x10, x11
        \\eor x10, x10, x12
        \\ldp x11, x12, [%[key], #32]
        \\madd x9, %[n], x11, x9
        \\add x9, x9, x10
        \\eor x9, x9, x9, lsr #37
        \\mul x9, x9, x12
        \\eor %[result], x9, x9, lsr #32
        : [result] "=&r" (-> u64),
        : [p] "r" (p.ptr),
          [n] "r" (p.len),
          [key] "r" (&table),
        : .{ .x9 = true, .x10 = true, .x11 = true, .x12 = true, .x13 = true, .x14 = true, .memory = true });
}
