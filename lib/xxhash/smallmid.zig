//! Unseeded XXH3-64 for AArch64 inputs of 33–64 bytes.
const secret = @import("secret.zig").bytes;
const Table = extern struct { key: [192]u8, prime: u64, mul: u64 };
const table: Table = .{ .key = secret, .prime = 0x9E3779B185EBCA87, .mul = 0x165667919E3779F9 };
pub inline fn hash(p: []const u8) u64 {
    return asm volatile (
        \\ldp x15, x16, [%[key], #192]
        \\mul x8, %[n], x15
        \\ldp x9, x10, [%[p], #0]
        \\ldp x11, x12, [%[key], #0]
        \\eor x9, x9, x11
        \\eor x10, x10, x12
        \\ldp x13, x14, [%[end], #-16]
        \\ldp x11, x12, [%[key], #16]
        \\eor x13, x13, x11
        \\eor x14, x14, x12
        \\mul x17, x9, x10
        \\umulh x9, x9, x10
        \\eor x9, x9, x17
        \\add x8, x8, x9
        \\mul x17, x13, x14
        \\umulh x13, x13, x14
        \\eor x13, x13, x17
        \\add x8, x8, x13
        \\ldp x9, x10, [%[p], #16]
        \\ldp x11, x12, [%[key], #32]
        \\eor x9, x9, x11
        \\eor x10, x10, x12
        \\ldp x13, x14, [%[end], #-32]
        \\ldp x11, x12, [%[key], #48]
        \\eor x13, x13, x11
        \\eor x14, x14, x12
        \\mul x17, x9, x10
        \\umulh x9, x9, x10
        \\eor x9, x9, x17
        \\add x8, x8, x9
        \\mul x17, x13, x14
        \\umulh x13, x13, x14
        \\eor x13, x13, x17
        \\add x8, x8, x13
        \\eor x8, x8, x8, lsr #37
        \\mul x8, x8, x16
        \\eor %[out], x8, x8, lsr #32
        : [out] "=&r" (-> u64),
        : [p] "r" (p.ptr),
          [n] "r" (p.len),
          [key] "r" (&table),
          [end] "r" (p.ptr + p.len),
        : .{ .x8 = true, .x9 = true, .x10 = true, .x11 = true, .x12 = true, .x13 = true, .x14 = true, .x15 = true, .x16 = true, .x17 = true, .memory = true });
}
