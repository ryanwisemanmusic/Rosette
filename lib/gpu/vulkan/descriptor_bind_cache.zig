//! Bounded recording-state cache. Invalidate at command-buffer lifecycle and
//! unknown state changes. Proven descriptor-preserving commands may intervene.
const abi = @import("abi.zig");
const owned = @import("owned_command_payloads.zig");
const state = @import("redundant_command_state.zig");

pub const Cache = struct {
    const Slot = struct {
        generation: u64 = 0,
        value: owned.DescriptorSets = undefined,
    };
    slots: [32]Slot = @splat(.{}),
    generation: u64 = 1,
    misses: u16 = 0,
    bypass_remaining: u16 = 0,
    trial_remaining: u8 = 0,
    trial_hit: bool = false,

    pub const Decision = enum { hit, track, bypass };

    /// Called under the command worker's admission lock. A long sequence
    /// of unique binds stops paying for snapshots. Periodic trials can
    /// re-enable caching when a different scene reuses bindings.
    pub fn probe(self: *Cache, value: *const owned.DescriptorSets) Decision {
        if (self.bypass_remaining != 0) {
            self.bypass_remaining -= 1;
            if (self.bypass_remaining == 0) {
                // Bypassed binds may have changed any prior recorded state.
                self.invalidate();
                self.trial_remaining = 32;
                self.trial_hit = false;
            }
            return .bypass;
        }
        const hit = self.matches(value);
        if (self.trial_remaining != 0) {
            self.trial_hit = self.trial_hit or hit;
            self.trial_remaining -= 1;
            if (self.trial_remaining == 0 and !self.trial_hit) {
                self.invalidate();
                self.bypass_remaining = 256;
            }
        } else if (hit) {
            self.misses = 0;
        } else {
            self.misses += 1;
            if (self.misses == 64) {
                self.misses = 0;
                // This bind is still tracked. Start bypassing only after
                // record has completed, on the next probe.
                self.invalidate();
                self.bypass_remaining = 257;
            }
        }
        return if (hit) .hit else .track;
    }

    fn index(command: abi.CommandBuffer, point: u32) usize {
        const address = if (command) |ptr| @intFromPtr(ptr) else 0;
        return ((address >> 4) ^ (address >> 11) ^ @as(usize, point)) % 32;
    }

    pub fn matches(self: *const Cache, value: *const owned.DescriptorSets) bool {
        if (value.command_buffer == null) return false;
        const slot = &self.slots[index(value.command_buffer, value.bind_point)];
        return slot.generation == self.generation and state.sameDescriptorSets(value, &slot.value);
    }

    pub fn record(self: *Cache, value: *const owned.DescriptorSets) void {
        if (value.command_buffer == null or self.bypass_remaining != 0) return;
        const slot = &self.slots[index(value.command_buffer, value.bind_point)];
        // Copy only live array elements. Unused capacity is never compared.
        slot.value.function = value.function;
        slot.value.command_buffer = value.command_buffer;
        slot.value.bind_point = value.bind_point;
        slot.value.layout = value.layout;
        slot.value.first_set = value.first_set;
        slot.value.set_count = value.set_count;
        slot.value.dynamic_count = value.dynamic_count;
        @memcpy(slot.value.sets[0..value.set_count], value.sets[0..value.set_count]);
        @memcpy(slot.value.offsets[0..value.dynamic_count], value.offsets[0..value.dynamic_count]);
        slot.generation = self.generation;
    }

    pub fn invalidate(self: *Cache) void {
        self.generation +%= 1;
        if (self.generation == 0) {
            for (&self.slots) |*slot| slot.generation = 0;
            self.generation = 1;
        }
    }
};

test "descriptor cache checks full identity and forgets recording boundaries" {
    const Calls = struct {
        fn sets(_: abi.CommandBuffer, _: u32, _: u64, _: u32, _: u32, _: [*]const u64, _: u32, _: ?[*]const u32) callconv(.c) void {}
    };
    var cache: Cache = .{};
    const a = owned.DescriptorSets.init(Calls.sets, @ptrFromInt(0x1000), 0, 2, 0, &.{ 3, 4 }, &.{ 5, 6 }).?;
    try @import("std").testing.expect(!cache.matches(&a));
    cache.record(&a);
    try @import("std").testing.expect(cache.matches(&a));
    var b = a;
    b.offsets[1] += 1;
    try @import("std").testing.expect(!cache.matches(&b));
    b = a;
    b.layout += 1;
    try @import("std").testing.expect(!cache.matches(&b));
    b = a;
    b.sets[0] += 1;
    cache.record(&b);
    try @import("std").testing.expect(!cache.matches(&a));
    try @import("std").testing.expect(cache.matches(&b));
    cache.invalidate();
    try @import("std").testing.expect(!cache.matches(&b));
}

test "optional descriptor cache admission benchmark" {
    const std = @import("std");
    const raw = std.c.getenv("ROSETTE_DESCRIPTOR_CACHE_BENCH") orelse return error.SkipZigTest;
    if (!std.mem.eql(u8, std.mem.span(raw), "1")) return error.SkipZigTest;
    const Calls = struct {
        var calls: u64 = 0;
        fn sets(_: abi.CommandBuffer, _: u32, _: u64, _: u32, _: u32, _: [*]const u64, _: u32, _: ?[*]const u32) callconv(.c) void {
            calls += 1;
        }
    };
    const value = owned.DescriptorSets.init(Calls.sets, @ptrFromInt(0x1000), 0, 2, 0, &.{ 3, 4, 5, 6 }, &.{ 7, 8 }).?;
    for (0..7) |sample| {
        for (0..2) |position| {
            const cached = (sample + position) % 2 != 0;
            var cache: Cache = .{};
            cache.record(&value);
            Calls.calls = 0;
            const start = @import("transport_timing.zig").nowNs();
            var hits: u64 = 0;
            for (0..200000) |_| {
                if (cached and cache.matches(&value)) {
                    hits += 1;
                } else value.execute();
                std.mem.doNotOptimizeAway(&value);
            }
            const elapsed = @import("transport_timing.zig").nowNs() - start;
            try std.testing.expectEqual(@as(u64, 200000), hits + Calls.calls);
            std.debug.print("descriptor_cache_bench pair={d} cache={} elapsed_ns={d} hits={d} native_mock_calls={d}; mock driver, not GPU time\n", .{ sample, cached, elapsed, hits, Calls.calls });
        }
    }
}

test "adaptive bypass never suppresses a changed binding and resumes on reuse" {
    const std = @import("std");
    const Calls = struct {
        fn sets(_: abi.CommandBuffer, _: u32, _: u64, _: u32, _: u32, _: [*]const u64, _: u32, _: ?[*]const u32) callconv(.c) void {}
    };
    var cache: Cache = .{};
    var bind = owned.DescriptorSets.init(Calls.sets, @ptrFromInt(0x1000), 0, 2, 0, &.{3}, &.{}).?;
    for (0..1000) |i| {
        bind.sets[0] = i + 3;
        const decision = cache.probe(&bind);
        try std.testing.expect(decision != .hit);
        if (decision == .track) cache.record(&bind);
    }
    for (0..600) |_| {
        const decision = cache.probe(&bind);
        if (decision == .track) cache.record(&bind);
    }
    try std.testing.expectEqual(DecisionAlias.hit, cache.probe(&bind));
    cache.invalidate();
    try std.testing.expect(cache.probe(&bind) != .hit);
}
const DecisionAlias = Cache.Decision;

test "bypassed binds cannot leave a stale descriptor proof" {
    const std = @import("std");
    const Calls = struct {
        fn sets(_: abi.CommandBuffer, _: u32, _: u64, _: u32, _: u32, _: [*]const u64, _: u32, _: ?[*]const u32) callconv(.c) void {}
    };
    var cache: Cache = .{};
    var bind = owned.DescriptorSets.init(Calls.sets, @ptrFromInt(0x1000), 0, 2, 0, &.{3}, &.{}).?;
    for (0..64) |i| {
        bind.sets[0] = i + 3;
        try std.testing.expect(cache.probe(&bind) == .track);
        cache.record(&bind);
    }
    const previous = bind;
    for (0..257) |_| {
        bind.sets[0] += 1;
        try std.testing.expect(cache.probe(&bind) == .bypass);
    }
    try std.testing.expect(cache.probe(&previous) != .hit);
}
