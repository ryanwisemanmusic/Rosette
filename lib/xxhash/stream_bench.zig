//! Offline streaming benchmark. Compile with -O ReleaseFast -lc.
const std = @import("std");
const hash = @import("root.zig");
fn ns() u64 {
    var t: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.THREAD_CPUTIME_ID, &t);
    return @as(u64, @intCast(t.sec)) * std.time.ns_per_s + @as(u64, @intCast(t.nsec));
}
noinline fn measure(data: []const u8, chunk: usize, iterations: usize) struct { elapsed: u64, checksum: u64 } {
    const start = ns();
    var sum: u64 = 0;
    for (0..iterations) |i| {
        var h = hash.XxHash3.init(0);
        var pos: usize = 0;
        while (pos < data.len) {
            const n = @min(chunk, data.len - pos);
            h.update(data[pos..][0..n]);
            pos += n;
        }
        sum +%= h.final() ^ i;
    }
    return .{ .elapsed = ns() - start, .checksum = sum };
}
pub fn main() void {
    const data = std.heap.page_allocator.alloc(u8, 1024 * 1024) catch unreachable;
    defer std.heap.page_allocator.free(data);
    var r = std.Random.DefaultPrng.init(42);
    r.random().bytes(data);
    for ([_]usize{ 4096, 65536, 1048576 }) |size| {
        for ([_]usize{ 63, 1024, 4096, 65536, 1048576 }) |chunk| {
            var times: [7]u64 = undefined;
            var checksum: u64 = 0;
            for (&times) |*t| {
                const sample = measure(data[0..size], chunk, @max(8, 32 * 1024 * 1024 / size));
                t.* = sample.elapsed;
                checksum = sample.checksum;
            }
            std.mem.sort(u64, &times, {}, std.sort.asc(u64));
            std.debug.print("size={d} chunk={d} ns={d} checksum={x}\n", .{ size, chunk, times[3], checksum });
        }
    }
}
