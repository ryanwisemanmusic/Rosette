//! CPU-only comparison of per-update resource lookups against the handle map.
//! Run with zig run -O ReleaseFast -lc lib/gpu/vulkan/descriptor_resources_bench.zig
const std = @import("std");
const registry = @import("handle_map_registry.zig");
const memo = @import("descriptor_translation_cache.zig");
const clock = @import("transport_timing.zig");

const Source = struct {
    map: [256]registry.Entry = @splat(.{}),
    fn lookup(self: *Source, key: u64) ?u64 {
        return registry.Entry.findReal(&self.map, key);
    }
};

fn run(source: *Source, cached: bool, pattern: usize) u64 {
    var sum: u64 = 0;
    for (0..150000) |iteration| {
        var cache: memo.Recent = .{};
        for (0..8) |element| {
            const slot = switch (pattern) {
                0 => (iteration * 17) % 256,
                1 => (iteration * 17 + element % 4 * 31) % 256,
                else => (iteration * 17 + element * 31) % 256,
            };
            const key: u64 = @as(u64, @intCast(slot + 1)) * 0x10001;
            const value = if (cached)
                cache.resolve(key, source, Source.lookup).?
            else
                Source.lookup(source, key).?;
            sum +%= value;
        }
    }
    return sum;
}

pub fn main() !void {
    var source: Source = .{};
    for (0..source.map.len) |i| {
        const key: u64 = @as(u64, @intCast(i + 1)) * 0x10001;
        if (registry.Entry.alloc(&source.map, key, key + 17) != .inserted) return error.InvalidSetup;
    }
    for (0..3) |pattern| {
        const expected = run(&source, false, pattern);
        if (run(&source, true, pattern) != expected) return error.ChecksumMismatch;
        for (0..7) |pair| {
            var elapsed: [2]u64 = undefined;
            for (0..2) |order| {
                const side = order ^ (pair & 1);
                const start = clock.nowNs();
                const sum = run(&source, side != 0, pattern);
                elapsed[side] = clock.nowNs() - start;
                if (sum != expected) return error.ChecksumMismatch;
            }
            std.debug.print("descriptor_resources pattern={d} pair={d} original_ns={d} cached_ns={d} checksum={d}\n", .{ pattern, pair, elapsed[0], elapsed[1], expected });
        }
    }
}
