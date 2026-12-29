//! Offline CPU benchmark for the production handle map and per-update memo.
//! Run with zig run -O ReleaseFast -lc lib/gpu/vulkan/descriptor_translation_bench.zig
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

fn run(source: *Source, cached: bool, repeated: bool) u64 {
    var sum: u64 = 0;
    for (0..150000) |iteration| {
        var cache: memo.FirstSet = .{};
        for (0..8) |element| {
            const slot = if (repeated) (iteration * 17) % 256 else (iteration * 17 + element * 31) % 256;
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
    for ([_]bool{ true, false }) |repeated| {
        // Warm both paths before recording alternating pairs.
        const expected = run(&source, false, repeated);
        if (run(&source, true, repeated) != expected) return error.ChecksumMismatch;
        for (0..7) |pair| {
            for (0..2) |position| {
                const cached = (pair + position) % 2 != 0;
                const start = clock.nowNs();
                const sum = run(&source, cached, repeated);
                const elapsed = clock.nowNs() - start;
                if (sum != expected) return error.ChecksumMismatch;
                std.debug.print("descriptor_translation repeated={} cached={} pair={d} ns={d} checksum={d}\n", .{ repeated, cached, pair, elapsed, sum });
            }
        }
    }
}
