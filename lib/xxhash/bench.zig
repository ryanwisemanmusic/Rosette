//! Offline CPU comparison. Pass the path to a locally built xxHash dylib.
//! zig build-exe lib/xxhash/bench.zig -O ReleaseFast -lc
const std = @import("std");
const hash = @import("root.zig");
const HashFn = *const fn ([*]const u8, usize, u64) callconv(.c) u64;

noinline fn zigHash(p: [*]const u8, n: usize, seed: u64) callconv(.c) u64 {
    return hash.xxh3_64(p[0..n], seed);
}

const ZeroHashFn = *const fn ([*]const u8, usize) callconv(.c) u64;

noinline fn zigZero(p: [*]const u8, n: usize) callconv(.c) u64 {
    return hash.xxh3_64_unseeded(p[0..n]);
}

fn cpuNs() u64 {
    var stamp: std.c.timespec = undefined;
    std.debug.assert(std.c.clock_gettime(.THREAD_CPUTIME_ID, &stamp) == 0);
    return @as(u64, @intCast(stamp.sec)) * std.time.ns_per_s + @as(u64, @intCast(stamp.nsec));
}

const Sample = struct { ns: u64, checksum: u64 };

noinline fn measure(f: HashFn, data: []const u8, n: usize, iterations: usize) Sample {
    var checksum: u64 = 0;
    const start = cpuNs();
    for (0..iterations) |i| {
        // Vary both address and seed, including unaligned inputs.
        const offset = (i *% 17) & 31;
        checksum +%= f(data.ptr + offset, n, @intCast(i & 7));
    }
    return .{ .ns = cpuNs() - start, .checksum = checksum };
}

noinline fn measureZero(f: ZeroHashFn, data: []const u8, n: usize, iterations: usize) Sample {
    var checksum: u64 = 0;
    const start = cpuNs();
    for (0..iterations) |i| {
        const offset = (i *% 17) & 31;
        checksum +%= f(data.ptr + offset, n);
    }
    return .{ .ns = cpuNs() - start, .checksum = checksum };
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedReferenceLibraryPath;
    var lib = try std.DynLib.open(args[1]);
    defer lib.close();
    const reference = lib.lookup(HashFn, "XXH3_64bits_withSeed") orelse return error.MissingSymbol;
    const allocator = std.heap.page_allocator;
    const data = try allocator.alloc(u8, 1024 * 1024 + 32);
    defer allocator.free(data);
    var prng = std.Random.DefaultPrng.init(12345);
    prng.random().bytes(data);
    const reference_zero = lib.lookup(ZeroHashFn, "XXH3_64bits") orelse return error.MissingSymbol;
    for ([_]usize{ 0, 1, 2, 3, 4, 8, 9, 12, 16, 17, 24, 32, 33, 40, 48, 56, 64, 65, 80, 96, 112, 128, 129, 144, 160, 176, 192, 208, 224, 240, 241, 256, 384, 512, 768, 1024, 4096, 65536, 1024 * 1024 }) |n| {
        const iterations = @max(128, (16 * 1024 * 1024) / @max(n, 8));
        _ = measureZero(zigZero, data, n, 64);
        _ = measureZero(reference_zero, data, n, 64);
        var zig_times: [7]u64 = undefined;
        var c_times: [7]u64 = undefined;
        for (0..7) |i| {
            const first = if (i % 2 == 0) measureZero(zigZero, data, n, iterations) else measureZero(reference_zero, data, n, iterations);
            const second = if (i % 2 == 0) measureZero(reference_zero, data, n, iterations) else measureZero(zigZero, data, n, iterations);
            if (first.checksum != second.checksum) return error.ChecksumMismatch;
            zig_times[i] = if (i % 2 == 0) first.ns else second.ns;
            c_times[i] = if (i % 2 == 0) second.ns else first.ns;
        }
        std.mem.sort(u64, &zig_times, {}, std.sort.asc(u64));
        std.mem.sort(u64, &c_times, {}, std.sort.asc(u64));
        std.debug.print("unseeded bytes={d} iterations={d} zig_ns={d} c_ns={d} c/zig={d:.3}\n", .{
            n,                                                                           iterations, zig_times[3], c_times[3],
            @as(f64, @floatFromInt(c_times[3])) / @as(f64, @floatFromInt(zig_times[3])),
        });
    }
    for ([_]usize{ 8, 32, 64, 256, 4096, 65536, 1024 * 1024 }) |n| {
        const iterations = @max(128, (16 * 1024 * 1024) / @max(n, 8));
        _ = measure(zigHash, data, n, 64);
        _ = measure(reference, data, n, 64);
        var zig_times: [7]u64 = undefined;
        var c_times: [7]u64 = undefined;
        for (0..7) |i| {
            const first = if (i % 2 == 0) measure(zigHash, data, n, iterations) else measure(reference, data, n, iterations);
            const second = if (i % 2 == 0) measure(reference, data, n, iterations) else measure(zigHash, data, n, iterations);
            if (first.checksum != second.checksum) return error.ChecksumMismatch;
            zig_times[i] = if (i % 2 == 0) first.ns else second.ns;
            c_times[i] = if (i % 2 == 0) second.ns else first.ns;
        }
        std.mem.sort(u64, &zig_times, {}, std.sort.asc(u64));
        std.mem.sort(u64, &c_times, {}, std.sort.asc(u64));
        std.debug.print("bytes={d} iterations={d} zig_ns={d} c_ns={d} c/zig={d:.3}\n", .{
            n,                                                                           iterations, zig_times[3], c_times[3],
            @as(f64, @floatFromInt(c_times[3])) / @as(f64, @floatFromInt(zig_times[3])),
        });
    }
}
