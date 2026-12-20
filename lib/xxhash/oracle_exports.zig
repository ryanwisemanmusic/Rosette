//! Test-only C ABI for differential checks. No C dependency in the implementation.
const h = @import("root.zig");
export fn zig_xxh3_64(p: [*]const u8, n: usize, seed: u64) u64 {
    return h.xxh3_64(p[0..n], seed);
}
export fn zig_xxh3_128(p: [*]const u8, n: usize, seed: u64, out: *h.Hash128) void {
    out.* = h.xxh3_128(p[0..n], seed);
}
export fn zig_xxh32(p: [*]const u8, n: usize, seed: u32) u32 {
    return h.XxHash32.hash(seed, p[0..n]);
}
export fn zig_xxh64(p: [*]const u8, n: usize, seed: u64) u64 {
    return h.XxHash64.hash(seed, p[0..n]);
}

export fn zig_xxh3_64_unseeded(p: [*]const u8, n: usize) u64 {
    return h.xxh3_64_unseeded(p[0..n]);
}
