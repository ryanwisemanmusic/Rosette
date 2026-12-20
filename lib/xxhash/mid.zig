const std = @import("std");
const secret = @import("secret.zig").bytes;
const Table = extern struct { key: [192]u8, prime: u64, mul: u64 };
const table: Table = .{ .key = secret, .prime = 0x9E3779B185EBCA87, .mul = 0x165667919E3779F9 };
inline fn ptr() *const Table {
    return asm (""
        : [ret] "=r" (-> *const Table),
        : [p] "0" (&table),
    );
}
inline fn read(p: []const u8) u64 {
    return std.mem.readInt(u64, p[0..8], .little);
}
inline fn mix(p: []const u8, k: []const u8) u64 {
    const x = @as(u128, read(p) ^ read(k)) * @as(u128, read(p[8..]) ^ read(k[8..]));
    return @as(u64, @truncate(x)) ^ @as(u64, @truncate(x >> 64));
}
inline fn avalanche(x: u64, mul: u64) u64 {
    const y = (x ^ (x >> 37)) *% mul;
    return y ^ (y >> 32);
}
pub noinline fn hash(p: []const u8) u64 {
    const t = ptr();
    const n = p.len;
    const k = &t.key;
    var acc = @as(u64, n) *% t.prime;
    if (n <= 128) {
        if (n > 32) {
            if (n > 64) {
                if (n > 96) {
                    acc +%= mix(p[48..], k[96..]);
                    acc +%= mix(p[n - 64 ..], k[112..]);
                }
                acc +%= mix(p[32..], k[64..]);
                acc +%= mix(p[n - 48 ..], k[80..]);
            }
            acc +%= mix(p[16..], k[32..]);
            acc +%= mix(p[n - 32 ..], k[48..]);
        }
        acc +%= mix(p, k);
        acc +%= mix(p[n - 16 ..], k[16..]);
        return avalanche(acc, t.mul);
    }
    inline for (0..8) |i| acc +%= mix(p[16 * i ..], k[16 * i ..]);
    var end = mix(p[n - 16 ..], k[119..]);
    acc = avalanche(acc, t.mul);
    inline for (8..15) |i| {
        if (n / 16 > i) end +%= mix(p[16 * i ..], k[16 * (i - 8) + 3 ..]);
    }
    return avalanche(acc +% end, t.mul);
}
