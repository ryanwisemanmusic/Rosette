//! Native Zig xxHash implementations. The vendored C library remains available
//! as an independent reference. Hash values use the xxHash numeric convention.
//! Based on xxHash by Yann Collet. See LICENSE for the BSD 2-Clause terms.
const std = @import("std");
const secret = @import("secret.zig").bytes;

pub const XxHash32 = std.hash.XxHash32;
pub const XxHash64 = std.hash.XxHash64;
pub const Hash128 = extern struct { low64: u64, high64: u64 };

const p1: u64 = 0x9E3779B185EBCA87;
const p2: u64 = 0xC2B2AE3D27D4EB4F;
const p3: u64 = 0x165667B19E3779F9;
const p4: u64 = 0x85EBCA77C2B2AE63;
const p32_1: u64 = 0x9E3779B1;
const mx1: u64 = 0x165667919E3779F9;
const mx2: u64 = 0x9FB21C651E98DF25;

inline fn read64(p: []const u8) u64 {
    return std.mem.readInt(u64, p[0..8], .little);
}
inline fn read32(p: []const u8) u32 {
    return std.mem.readInt(u32, p[0..4], .little);
}
inline fn avalanche(x: u64) u64 {
    const y = (x ^ (x >> 37)) *% mx1;
    return y ^ (y >> 32);
}
inline fn avalanche64(x: u64) u64 {
    var y = (x ^ (x >> 33)) *% p2;
    y = (y ^ (y >> 29)) *% p3;
    return y ^ (y >> 32);
}
inline fn product(a: u64, b: u64) Hash128 {
    const wide = @as(u128, a) * @as(u128, b);
    return .{ .low64 = @truncate(wide), .high64 = @truncate(wide >> 64) };
}
inline fn fold(a: u64, b: u64) u64 {
    const p = product(a, b);
    return p.low64 ^ p.high64;
}
inline fn mix16(input: []const u8, key: []const u8, seed: u64) u64 {
    return fold(read64(input) ^ (read64(key) +% seed), read64(input[8..]) ^ (read64(key[8..]) -% seed));
}

fn short64(input: []const u8, seed: u64) u64 {
    const n = input.len;
    if (n > 8) {
        const lo = read64(input) ^ ((read64(secret[24..]) ^ read64(secret[32..])) +% seed);
        const hi = read64(input[n - 8 ..]) ^ ((read64(secret[40..]) ^ read64(secret[48..])) -% seed);
        return avalanche(@as(u64, n) +% @byteSwap(lo) +% hi +% fold(lo, hi));
    }
    if (n >= 4) {
        const s = seed ^ (@as(u64, @byteSwap(@as(u32, @truncate(seed)))) << 32);
        const v = @as(u64, read32(input[n - 4 ..])) + (@as(u64, read32(input)) << 32);
        var h = v ^ ((read64(secret[8..]) ^ read64(secret[16..])) -% s);
        h = (h ^ std.math.rotl(u64, h, 49) ^ std.math.rotl(u64, h, 24)) *% mx2;
        h = (h ^ ((h >> 35) +% @as(u64, n))) *% mx2;
        return h ^ (h >> 28);
    }
    if (n != 0) {
        const combined = @as(u32, input[0]) << 16 | @as(u32, input[n >> 1]) << 24 |
            @as(u32, input[n - 1]) | @as(u32, @intCast(n)) << 8;
        return avalanche64(@as(u64, combined) ^ ((read32(&secret) ^ read32(secret[4..])) +% seed));
    }
    return avalanche64(seed ^ (read64(secret[56..]) ^ read64(secret[64..])));
}

fn short128(input: []const u8, seed: u64) Hash128 {
    const n = input.len;
    if (n > 8) {
        const lo = read64(input);
        const hi = read64(input[n - 8 ..]) ^ ((read64(secret[48..]) ^ read64(secret[56..])) +% seed);
        var p = product(lo ^ read64(input[n - 8 ..]) ^ ((read64(secret[32..]) ^ read64(secret[40..])) -% seed), p1);
        p.low64 +%= @as(u64, n - 1) << 54;
        p.high64 +%= hi +% @as(u64, @as(u32, @truncate(hi))) *% (0x85EBCA77 - 1);
        p.low64 ^= @byteSwap(p.high64);
        var q = product(p.low64, p2);
        q.high64 +%= p.high64 *% p2;
        return .{ .low64 = avalanche(q.low64), .high64 = avalanche(q.high64) };
    }
    if (n >= 4) {
        const s = seed ^ (@as(u64, @byteSwap(@as(u32, @truncate(seed)))) << 32);
        const v = @as(u64, read32(input)) | (@as(u64, read32(input[n - 4 ..])) << 32);
        var p = product(v ^ ((read64(secret[16..]) ^ read64(secret[24..])) +% s), p1 +% (@as(u64, n) << 2));
        p.high64 +%= p.low64 << 1;
        p.low64 ^= p.high64 >> 3;
        p.low64 = (p.low64 ^ (p.low64 >> 35)) *% mx2;
        return .{ .low64 = p.low64 ^ (p.low64 >> 28), .high64 = avalanche(p.high64) };
    }
    if (n != 0) {
        const combined = @as(u32, input[0]) << 16 | @as(u32, input[n >> 1]) << 24 |
            @as(u32, input[n - 1]) | @as(u32, @intCast(n)) << 8;
        return .{
            .low64 = avalanche64(@as(u64, combined) ^ ((read32(&secret) ^ read32(secret[4..])) +% seed)),
            .high64 = avalanche64(@as(u64, std.math.rotl(u32, @byteSwap(combined), 13)) ^ ((read32(secret[8..]) ^ read32(secret[12..])) -% seed)),
        };
    }
    return .{
        .low64 = avalanche64(seed ^ (read64(secret[64..]) ^ read64(secret[72..]))),
        .high64 = avalanche64(seed ^ (read64(secret[80..]) ^ read64(secret[88..]))),
    };
}

fn mix32(acc: *Hash128, a: []const u8, b: []const u8, key: []const u8, seed: u64) void {
    acc.low64 +%= mix16(a, key, seed);
    acc.low64 ^= read64(b) +% read64(b[8..]);
    acc.high64 +%= mix16(b, key[16..], seed);
    acc.high64 ^= read64(a) +% read64(a[8..]);
}
fn finish128(acc: Hash128, n: usize, seed: u64) Hash128 {
    return .{
        .low64 = avalanche(acc.low64 +% acc.high64),
        .high64 = 0 -% avalanche(acc.low64 *% p1 +% acc.high64 *% p4 +% ((@as(u64, n) -% seed) *% p2)),
    };
}

fn longSecret(seed: u64) [192]u8 {
    var result: [192]u8 = undefined;
    for (0..12) |i| {
        const off = i * 16;
        std.mem.writeInt(u64, result[off..][0..8], read64(secret[off..]) +% seed, .little);
        std.mem.writeInt(u64, result[off + 8 ..][0..8], read64(secret[off + 8 ..]) -% seed, .little);
    }
    return result;
}

const Lanes = @Vector(8, u64);
const initial = Lanes{ 0xC2B2AE3D, p1, p2, p3, p4, 0x85EBCA77, 0x27D4EB2F165667C5, p32_1 };

inline fn stripe(acc: *Lanes, input: []const u8, key: []const u8) void {
    var data: [8]u64 = undefined;
    var keys: [8]u64 = undefined;
    inline for (0..8) |i| {
        data[i] = read64(input[i * 8 ..]);
        keys[i] = read64(key[i * 8 ..]);
    }
    const d: Lanes = data;
    const k = d ^ @as(Lanes, keys);
    acc.* +%= @shuffle(u64, d, undefined, [_]i32{ 1, 0, 3, 2, 5, 4, 7, 6 });
    acc.* +%= (k & @as(Lanes, @splat(0xffffffff))) *% (k >> @splat(32));
}

fn scramble(acc: *Lanes, key: *const [192]u8) void {
    var keys: [8]u64 = undefined;
    inline for (0..8) |i| keys[i] = read64(key[128 + i * 8 ..]);
    acc.* = (acc.* ^ (acc.* >> @splat(47)) ^ @as(Lanes, keys)) *% @as(Lanes, @splat(p32_1));
}

fn longAcc(input: []const u8, key: *const [192]u8) Lanes {
    var acc = initial;
    const blocks = (input.len - 1) / 1024;
    if (comptime @import("builtin").cpu.arch == .aarch64) {
        if (blocks != 0) {
            var lanes: [8]u64 = acc;
            @import("neon.zig").blocks(&lanes, input.ptr, key, blocks);
            acc = lanes;
        }
    } else {
        for (0..blocks) |b| {
            for (0..16) |s| stripe(&acc, input[b * 1024 + s * 64 ..], key[s * 8 ..]);
            scramble(&acc, key);
        }
    }
    const remaining = input[blocks * 1024 ..];
    const count = (remaining.len - 1) / 64;
    if (comptime @import("builtin").cpu.arch == .aarch64) {
        var lanes: [8]u64 = acc;
        @import("tail.zig").tail(&lanes, remaining.ptr, key, count, input[input.len - 64 ..].ptr);
        acc = lanes;
    } else {
        for (0..count) |s| stripe(&acc, remaining[s * 64 ..], key[s * 8 ..]);
        stripe(&acc, input[input.len - 64 ..], key[121..]);
    }
    return acc;
}

fn merge(acc: Lanes, key: []const u8, start: u64) u64 {
    const lanes: [8]u64 = acc;
    var result = start;
    inline for (0..4) |i| result +%= fold(lanes[2 * i] ^ read64(key[16 * i ..]), lanes[2 * i + 1] ^ read64(key[16 * i + 8 ..]));
    return avalanche(result);
}

fn long128(input: []const u8, seed: u64) Hash128 {
    const key = if (seed == 0) secret else longSecret(seed);
    const acc = longAcc(input, &key);
    return .{
        .low64 = merge(acc, key[11..], @as(u64, input.len) *% p1),
        .high64 = merge(acc, key[117..], ~(@as(u64, input.len) *% p2)),
    };
}

/// XXH3 64-bit, with the standard default secret and optional seed.
pub fn xxh3_64(input: []const u8, seed: u64) u64 {
    const n = input.len;
    if (n <= 16) return short64(input, seed);
    if (n > 240) {
        const key = if (seed == 0) secret else longSecret(seed);
        return merge(longAcc(input, &key), key[11..], @as(u64, n) *% p1);
    }
    var acc = @as(u64, n) *% p1;
    if (n <= 128) {
        for (0..(n + 31) / 32) |i| {
            acc +%= mix16(input[16 * i ..], secret[32 * i ..], seed);
            acc +%= mix16(input[n - 16 * (i + 1) ..], secret[32 * i + 16 ..], seed);
        }
        return avalanche(acc);
    }
    for (0..8) |i| acc +%= mix16(input[16 * i ..], secret[16 * i ..], seed);
    var end = mix16(input[n - 16 ..], secret[119..], seed);
    acc = avalanche(acc);
    for (8..n / 16) |i| end +%= mix16(input[16 * i ..], secret[16 * (i - 8) + 3 ..], seed);
    return avalanche(acc +% end);
}

/// Unseeded XXH3-64. Use this entry when the seed is known to be zero.
pub fn xxh3_64_unseeded(input: []const u8) u64 {
    if (comptime @import("builtin").cpu.arch == .aarch64) {
        if (input.len <= 16) return @import("short.zig").hash(input);
        if (input.len >= 17 and input.len <= 32) return @import("medium.zig").hash(input);
        if (input.len >= 33 and input.len <= 64) return @import("smallmid.zig").hash(input);
        if (input.len >= 65 and input.len <= 240) return @import("mid.zig").hash(input);
    }
    return xxh3_64(input, 0);
}

/// XXH3 128-bit, with the standard default secret and optional seed.
pub fn xxh3_128(input: []const u8, seed: u64) Hash128 {
    const n = input.len;
    if (n <= 16) return short128(input, seed);
    if (n > 240) return long128(input, seed);
    var acc = Hash128{ .low64 = @as(u64, n) *% p1, .high64 = 0 };
    if (n <= 128) {
        var i = (n - 1) / 32 + 1;
        while (i != 0) {
            i -= 1;
            mix32(&acc, input[16 * i ..], input[n - 16 * (i + 1) ..], secret[32 * i ..], seed);
        }
    } else {
        for (0..4) |i| mix32(&acc, input[32 * i ..], input[32 * i + 16 ..], secret[32 * i ..], seed);
        acc.low64 = avalanche(acc.low64);
        acc.high64 = avalanche(acc.high64);
        for (4..n / 32) |i| mix32(&acc, input[32 * i ..], input[32 * i + 16 ..], secret[32 * (i - 4) + 3 ..], seed);
        mix32(&acc, input[n - 16 ..], input[n - 32 ..], secret[103..], 0 -% seed);
    }
    return finish128(acc, n, seed);
}

/// Incremental XXH3. Keeps one block and the final stripe, independent of input size.
/// The same state can produce either digest and can be updated after digesting.
pub const XxHash3 = struct {
    seed: u64,
    key: [192]u8,
    acc: Lanes = initial,
    block: [1024]u8 = undefined,
    last: [64]u8 = undefined,
    buffered: usize = 0,
    last_len: usize = 0,
    total: usize = 0,

    pub fn init(seed: u64) XxHash3 {
        return .{ .seed = seed, .key = if (seed == 0) secret else longSecret(seed) };
    }

    pub fn update(self: *XxHash3, input: []const u8) void {
        if (input.len == 0) return;
        self.total += input.len;
        if (input.len >= 64) {
            @memcpy(&self.last, input[input.len - 64 ..]);
            self.last_len = 64;
        } else {
            const keep = @min(self.last_len, 64 - input.len);
            if (keep != 0) {
                const start = self.last_len - keep;
                std.mem.copyForwards(u8, self.last[0..keep], self.last[start..self.last_len]);
            }
            @memcpy(self.last[keep..][0..input.len], input);
            self.last_len = keep + input.len;
        }
        var remaining = input;
        while (remaining.len != 0) {
            // Keep the final block for finalization, but process complete
            // blocks directly from the input when there is no buffered prefix.
            if (self.buffered == 0 and remaining.len > self.block.len) {
                const count = (remaining.len - 1) / self.block.len;
                if (comptime @import("builtin").cpu.arch == .aarch64) {
                    var lanes: [8]u64 = self.acc;
                    @import("neon.zig").blocks(&lanes, remaining.ptr, &self.key, count);
                    self.acc = lanes;
                } else {
                    for (0..count) |b| {
                        for (0..16) |i| stripe(&self.acc, remaining[b * 1024 + i * 64 ..], self.key[i * 8 ..]);
                        scramble(&self.acc, &self.key);
                    }
                }
                remaining = remaining[count * self.block.len ..];
                continue;
            }
            if (self.buffered == self.block.len) {
                for (0..16) |i| stripe(&self.acc, self.block[i * 64 ..], self.key[i * 8 ..]);
                scramble(&self.acc, &self.key);
                self.buffered = 0;
            }
            const n = @min(remaining.len, self.block.len - self.buffered);
            @memcpy(self.block[self.buffered..][0..n], remaining[0..n]);
            self.buffered += n;
            remaining = remaining[n..];
        }
    }

    fn finalAcc(self: *const XxHash3) Lanes {
        var acc = self.acc;
        const count = (self.buffered - 1) / 64;
        for (0..count) |i| stripe(&acc, self.block[i * 64 ..], self.key[i * 8 ..]);
        stripe(&acc, &self.last, self.key[121..]);
        return acc;
    }

    pub fn final(self: *const XxHash3) u64 {
        if (self.total <= 240) return xxh3_64(self.block[0..self.buffered], self.seed);
        return merge(self.finalAcc(), self.key[11..], @as(u64, self.total) *% p1);
    }

    pub fn final128(self: *const XxHash3) Hash128 {
        if (self.total <= 240) return xxh3_128(self.block[0..self.buffered], self.seed);
        const acc = self.finalAcc();
        return .{
            .low64 = merge(acc, self.key[11..], @as(u64, self.total) *% p1),
            .high64 = merge(acc, self.key[117..], ~(@as(u64, self.total) *% p2)),
        };
    }

    pub const hash = xxh3_64;
    pub const hash128 = xxh3_128;
};

test "standard xxHash vectors and Zig standard library agreement" {
    try std.testing.expectEqual(@as(u32, 0x02cc5d05), XxHash32.hash(0, ""));
    try std.testing.expectEqual(@as(u64, 0xef46db3751d8e999), XxHash64.hash(0, ""));
    try std.testing.expectEqual(@as(u64, 0x2d06800538d394c2), xxh3_64("", 0));
    try std.testing.expectEqual(@as(u64, 0x78af5f94892f3950), xxh3_64("abc", 0));
    var data: [4097]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(0x123456);
    prng.random().bytes(&data);
    for ([_]u64{ 0, 1, 0x123456789abcdef0, ~@as(u64, 0) }) |seed| {
        for (0..data.len + 1) |n| {
            try std.testing.expectEqual(std.hash.XxHash3.hash(seed, data[0..n]), xxh3_64(data[0..n], seed));
            if (seed == 0) try std.testing.expectEqual(xxh3_64(data[0..n], 0), xxh3_64_unseeded(data[0..n]));
        }
    }
}

test "streaming XXH3 matches one-shot across stripe and block boundaries" {
    var data: [8193]u8 = undefined;
    var random = std.Random.DefaultPrng.init(9123);
    random.random().bytes(&data);
    for ([_]u64{ 0, 1, 0xdeadbeef01234567 }) |seed| {
        for ([_]usize{ 1, 3, 17, 63, 64, 65, 239, 240, 241, 1023, 1024, 1025, 4096 }) |chunk| {
            var stream = XxHash3.init(seed);
            var pos: usize = 0;
            while (pos < data.len) {
                const n = @min(chunk, data.len - pos);
                stream.update(data[pos..][0..n]);
                pos += n;
                try std.testing.expectEqual(xxh3_64(data[0..pos], seed), stream.final());
                try std.testing.expectEqual(xxh3_128(data[0..pos], seed), stream.final128());
            }
        }
    }
}
