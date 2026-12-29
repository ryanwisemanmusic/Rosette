//! Offline admission cost model. The mock driver is deliberately configurable;
//! its costs are not measurements of MoltenVK or GPU execution.
const std = @import("std");
const abi = @import("abi.zig");
const owned = @import("owned_command_payloads.zig");
const cache_mod = @import("descriptor_bind_cache.zig");
const clock = @import("transport_timing.zig");

const Driver = struct {
    var cost: usize = 0;
    var state: u64 = 0;
    var work: u64 = 0;
    noinline fn bind(_: abi.CommandBuffer, _: u32, layout: u64, _: u32, count: u32, sets: [*]const u64, _: u32, _: ?[*]const u32) callconv(.c) void {
        if (count == 0) return;
        state = sets[0] ^ layout;
        var v = work ^ state;
        for (0..cost) |_| v = (v ^ (v >> 13)) *% 0x9e3779b97f4a7c15;
        work = v;
    }
};

fn run(cached: bool, unique: bool, cost: usize) u64 {
    Driver.cost = cost;
    Driver.state = 0;
    Driver.work = 0;
    var cache: cache_mod.Cache = .{};
    var bind = owned.DescriptorSets.init(Driver.bind, @ptrFromInt(0x1000), 0, 2, 0, &.{3}, &.{}).?;
    var checksum: u64 = 0;
    for (0..200000) |i| {
        if (unique) bind.sets[0] = i + 3;
        if (cached) {
            const decision = cache.probe(&bind);
            if (decision != .hit) {
                bind.execute();
                if (decision == .track) cache.record(&bind);
            }
        } else bind.execute();
        // A draw observes the currently bound state.
        checksum +%= Driver.state;
    }
    return checksum;
}

pub fn main() !void {
    for ([_]bool{ false, true }) |unique| {
        for ([_]usize{ 0, 16, 64 }) |cost| {
            const expected = run(false, unique, cost);
            if (run(true, unique, cost) != expected) return error.StateMismatch;
            for (0..7) |pair| {
                for (0..2) |order| {
                    const cached = (pair + order) % 2 != 0;
                    const start = clock.nowNs();
                    const sum = run(cached, unique, cost);
                    const elapsed = clock.nowNs() - start;
                    if (sum != expected) return error.StateMismatch;
                    std.debug.print("bind_model unique={} mock_work={} cached={} pair={} ns={} checksum={} work={}\n", .{ unique, cost, cached, pair, elapsed, sum, Driver.work });
                }
            }
        }
    }
}
