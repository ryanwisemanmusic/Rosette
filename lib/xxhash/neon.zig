//! ARM64 XXH3 full-block accumulation using six NEON lanes and two scalar lanes.
//! Four stripes per loop iteration; the caller supplies complete 1024-byte blocks.
pub fn blocks(acc: *[8]u64, input: [*]const u8, key: [*]const u8, count: usize) void {
    var ip = input;
    var kp: [*]const u8 = key;
    var ct = count;
    asm volatile (
        \\ldr q0, [%[acc], #0]
        \\ldr q1, [%[acc], #16]
        \\ldr q2, [%[acc], #32]
        \\ldp x8, x9, [%[acc], #48]
        \\cbz %[count], 4f
        \\mov w17, #0x79b1
        \\movk w17, #0x9e37, lsl #16
        \\movi v23.4s, #0
        \\ins v23.s[1], w17
        \\ins v23.s[3], w17
        \\dup v24.4s, w17
        \\1:
        \\mov %[key], %[base]
        \\mov x16, #4
        \\2:
        \\ldr q4, [%[input], #0]
        \\ldr q5, [%[input], #16]
        \\ldr q6, [%[input], #32]
        \\ldr q16, [%[key], #0]
        \\ldr q17, [%[key], #16]
        \\ldr q18, [%[key], #32]
        \\eor v16.16b, v16.16b, v4.16b
        \\eor v17.16b, v17.16b, v5.16b
        \\eor v18.16b, v18.16b, v6.16b
        \\uzp1 v20.4s, v16.4s, v17.4s
        \\uzp2 v21.4s, v16.4s, v17.4s
        \\ext v4.16b, v4.16b, v4.16b, #8
        \\ext v5.16b, v5.16b, v5.16b, #8
        \\umlal v4.2d, v20.2s, v21.2s
        \\umlal2 v5.2d, v20.4s, v21.4s
        \\xtn v20.2s, v18.2d
        \\shrn v21.2s, v18.2d, #32
        \\ext v6.16b, v6.16b, v6.16b, #8
        \\umlal v6.2d, v20.2s, v21.2s
        \\add v0.2d, v0.2d, v4.2d
        \\add v1.2d, v1.2d, v5.2d
        \\add v2.2d, v2.2d, v6.2d
        \\ldp x12, x13, [%[input], #48]
        \\ldp x14, x15, [%[key], #48]
        \\eor x14, x14, x12
        \\eor x15, x15, x13
        \\add x8, x8, x13
        \\add x9, x9, x12
        \\lsr x12, x14, #32
        \\lsr x13, x15, #32
        \\umaddl x8, w14, w12, x8
        \\umaddl x9, w15, w13, x9
        \\ldr q4, [%[input], #64]
        \\ldr q5, [%[input], #80]
        \\ldr q6, [%[input], #96]
        \\add x15, %[key], #8
        \\ldr q16, [x15, #0]
        \\ldr q17, [x15, #16]
        \\ldr q18, [x15, #32]
        \\eor v16.16b, v16.16b, v4.16b
        \\eor v17.16b, v17.16b, v5.16b
        \\eor v18.16b, v18.16b, v6.16b
        \\uzp1 v20.4s, v16.4s, v17.4s
        \\uzp2 v21.4s, v16.4s, v17.4s
        \\ext v4.16b, v4.16b, v4.16b, #8
        \\ext v5.16b, v5.16b, v5.16b, #8
        \\umlal v4.2d, v20.2s, v21.2s
        \\umlal2 v5.2d, v20.4s, v21.4s
        \\xtn v20.2s, v18.2d
        \\shrn v21.2s, v18.2d, #32
        \\ext v6.16b, v6.16b, v6.16b, #8
        \\umlal v6.2d, v20.2s, v21.2s
        \\add v0.2d, v0.2d, v4.2d
        \\add v1.2d, v1.2d, v5.2d
        \\add v2.2d, v2.2d, v6.2d
        \\ldp x12, x13, [%[input], #112]
        \\ldp x14, x15, [%[key], #56]
        \\eor x14, x14, x12
        \\eor x15, x15, x13
        \\add x8, x8, x13
        \\add x9, x9, x12
        \\lsr x12, x14, #32
        \\lsr x13, x15, #32
        \\umaddl x8, w14, w12, x8
        \\umaddl x9, w15, w13, x9
        \\ldr q4, [%[input], #128]
        \\ldr q5, [%[input], #144]
        \\ldr q6, [%[input], #160]
        \\add x15, %[key], #16
        \\ldr q16, [x15, #0]
        \\ldr q17, [x15, #16]
        \\ldr q18, [x15, #32]
        \\eor v16.16b, v16.16b, v4.16b
        \\eor v17.16b, v17.16b, v5.16b
        \\eor v18.16b, v18.16b, v6.16b
        \\uzp1 v20.4s, v16.4s, v17.4s
        \\uzp2 v21.4s, v16.4s, v17.4s
        \\ext v4.16b, v4.16b, v4.16b, #8
        \\ext v5.16b, v5.16b, v5.16b, #8
        \\umlal v4.2d, v20.2s, v21.2s
        \\umlal2 v5.2d, v20.4s, v21.4s
        \\xtn v20.2s, v18.2d
        \\shrn v21.2s, v18.2d, #32
        \\ext v6.16b, v6.16b, v6.16b, #8
        \\umlal v6.2d, v20.2s, v21.2s
        \\add v0.2d, v0.2d, v4.2d
        \\add v1.2d, v1.2d, v5.2d
        \\add v2.2d, v2.2d, v6.2d
        \\ldp x12, x13, [%[input], #176]
        \\ldp x14, x15, [%[key], #64]
        \\eor x14, x14, x12
        \\eor x15, x15, x13
        \\add x8, x8, x13
        \\add x9, x9, x12
        \\lsr x12, x14, #32
        \\lsr x13, x15, #32
        \\umaddl x8, w14, w12, x8
        \\umaddl x9, w15, w13, x9
        \\ldr q4, [%[input], #192]
        \\ldr q5, [%[input], #208]
        \\ldr q6, [%[input], #224]
        \\add x15, %[key], #24
        \\ldr q16, [x15, #0]
        \\ldr q17, [x15, #16]
        \\ldr q18, [x15, #32]
        \\eor v16.16b, v16.16b, v4.16b
        \\eor v17.16b, v17.16b, v5.16b
        \\eor v18.16b, v18.16b, v6.16b
        \\uzp1 v20.4s, v16.4s, v17.4s
        \\uzp2 v21.4s, v16.4s, v17.4s
        \\ext v4.16b, v4.16b, v4.16b, #8
        \\ext v5.16b, v5.16b, v5.16b, #8
        \\umlal v4.2d, v20.2s, v21.2s
        \\umlal2 v5.2d, v20.4s, v21.4s
        \\xtn v20.2s, v18.2d
        \\shrn v21.2s, v18.2d, #32
        \\ext v6.16b, v6.16b, v6.16b, #8
        \\umlal v6.2d, v20.2s, v21.2s
        \\add v0.2d, v0.2d, v4.2d
        \\add v1.2d, v1.2d, v5.2d
        \\add v2.2d, v2.2d, v6.2d
        \\ldp x12, x13, [%[input], #240]
        \\ldp x14, x15, [%[key], #72]
        \\eor x14, x14, x12
        \\eor x15, x15, x13
        \\add x8, x8, x13
        \\add x9, x9, x12
        \\lsr x12, x14, #32
        \\lsr x13, x15, #32
        \\umaddl x8, w14, w12, x8
        \\umaddl x9, w15, w13, x9
        \\add %[input], %[input], #256
        \\add %[key], %[key], #32
        \\subs x16, x16, #1
        \\b.ne 2b
        \\ushr v4.2d, v0.2d, #47
        \\eor v0.16b, v0.16b, v4.16b
        \\ldr q16, [%[base], #128]
        \\eor v0.16b, v0.16b, v16.16b
        \\mul v4.4s, v0.4s, v23.4s
        \\xtn v20.2s, v0.2d
        \\umull v0.2d, v20.2s, v24.2s
        \\add v0.2d, v0.2d, v4.2d
        \\ushr v4.2d, v1.2d, #47
        \\eor v1.16b, v1.16b, v4.16b
        \\ldr q16, [%[base], #144]
        \\eor v1.16b, v1.16b, v16.16b
        \\mul v4.4s, v1.4s, v23.4s
        \\xtn v20.2s, v1.2d
        \\umull v1.2d, v20.2s, v24.2s
        \\add v1.2d, v1.2d, v4.2d
        \\ushr v4.2d, v2.2d, #47
        \\eor v2.16b, v2.16b, v4.16b
        \\ldr q16, [%[base], #160]
        \\eor v2.16b, v2.16b, v16.16b
        \\mul v4.4s, v2.4s, v23.4s
        \\xtn v20.2s, v2.2d
        \\umull v2.2d, v20.2s, v24.2s
        \\add v2.2d, v2.2d, v4.2d
        \\eor x8, x8, x8, lsr #47
        \\ldr x14, [%[base], #176]
        \\eor x8, x8, x14
        \\mul x8, x8, x17
        \\eor x9, x9, x9, lsr #47
        \\ldr x14, [%[base], #184]
        \\eor x9, x9, x14
        \\mul x9, x9, x17
        \\subs %[count], %[count], #1
        \\b.ne 1b
        \\4:
        \\str q0, [%[acc], #0]
        \\str q1, [%[acc], #16]
        \\str q2, [%[acc], #32]
        \\stp x8, x9, [%[acc], #48]
        : [input] "+&r" (ip),
          [key] "+&r" (kp),
          [count] "+&r" (ct),
        : [acc] "r" (acc),
          [base] "r" (key),
        : .{ .x8 = true, .x9 = true, .x10 = true, .x11 = true, .x12 = true, .x13 = true, .x14 = true, .x15 = true, .x16 = true, .x17 = true, .v0 = true, .v1 = true, .v2 = true, .v3 = true, .v4 = true, .v5 = true, .v6 = true, .v7 = true, .v16 = true, .v17 = true, .v18 = true, .v19 = true, .v20 = true, .v21 = true, .v22 = true, .v23 = true, .v24 = true, .memory = true });
}
