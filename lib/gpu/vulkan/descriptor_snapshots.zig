//! Recording-local descriptor proofs. A layout change discards all known sets
//! at that bind point because Vulkan may disturb previously bound sets.
const abi = @import("abi.zig");
const owned = @import("owned_command_payloads.zig");
const equal = @import("redundant_command_state.zig").sameDescriptorSets;

pub const Cache = struct {
    pub const Decision = enum { hit, track, bypass };
    const Slot = struct {
        generation: u64 = 0,
        command: abi.CommandBuffer = null,
        point: u32 = 0,
        layout: u64 = 0,
        function: usize = 0,
        known: u32 = 0,
        sets: [32]u64 = undefined,
        last: owned.DescriptorSets = undefined,
        has_last: bool = false,
    };
    // Four ways retain interleaved command buffers at the same bind point.
    slots: [128]Slot = @splat(.{}),
    victim: [32]u2 = @splat(0),
    collisions: u64 = 0,
    layout_changes: u64 = 0,
    changed_bindings: u64 = 0,
    generation: u64 = 1,
    miss_streak: u8 = 0,
    bypass_left: u16 = 0,
    trial_left: u8 = 0,
    trial_hit: bool = false,

    fn index(v: *const owned.DescriptorSets) usize {
        const address = if (v.command_buffer) |p| @intFromPtr(p) else 0;
        return ((address >> 4) ^ (address >> 11) ^ @as(usize, v.bind_point)) % 32;
    }
    fn valid(v: *const owned.DescriptorSets) bool {
        return v.command_buffer != null and v.layout != 0 and v.set_count != 0 and
            v.first_set < 32 and v.set_count <= 32 - v.first_set and v.dynamic_count <= 64;
    }
    fn commandSlot(self: *const Cache, s: *const Slot, v: *const owned.DescriptorSets) bool {
        return s.generation == self.generation and s.command == v.command_buffer and s.point == v.bind_point;
    }
    fn find(self: *const Cache, v: *const owned.DescriptorSets) ?usize {
        const base = index(v) * 4;
        for (self.slots[base..][0..4], base..) |*slot, i| {
            if (self.commandSlot(slot, v)) return i;
        }
        return null;
    }
    fn sameSlot(self: *const Cache, s: *const Slot, v: *const owned.DescriptorSets) bool {
        return s.generation == self.generation and s.command == v.command_buffer and s.point == v.bind_point and
            s.layout == v.layout and s.function == @intFromPtr(v.function);
    }
    /// Stop maintaining proofs during long runs of changing bindings.
    /// Invalidate on both edges because bypassed commands still change state.
    pub fn probe(self: *Cache, v: *const owned.DescriptorSets) Decision {
        if (self.bypass_left != 0) {
            self.bypass_left -= 1;
            if (self.bypass_left == 0) {
                self.invalidate();
                self.trial_left = 32;
                self.trial_hit = false;
            }
            return .bypass;
        }
        const decision = self.probeProof(v);
        if (decision == .bypass) return decision;
        if (self.trial_left != 0) {
            self.trial_hit = self.trial_hit or decision == .hit;
            self.trial_left -= 1;
            if (self.trial_left == 0 and !self.trial_hit) self.beginBypass();
        } else if (decision == .hit) {
            self.miss_streak = 0;
        } else {
            self.miss_streak += 1;
            if (self.miss_streak == 64) self.beginBypass();
        }
        return decision;
    }

    fn beginBypass(self: *Cache) void {
        self.miss_streak = 0;
        self.invalidate();
        self.bypass_left = 256;
    }

    fn probeProof(self: *Cache, v: *const owned.DescriptorSets) Decision {
        if (!valid(v)) {
            self.invalidate();
            return .bypass;
        }
        const slot = self.find(v) orelse return .track;
        const s = &self.slots[slot];
        if (!self.sameSlot(s, v)) {
            self.layout_changes +|= 1;
            return .track;
        }
        if (v.dynamic_count != 0 and s.has_last and equal(v, &s.last)) return .hit;
        // Dynamic offsets are associated with the whole bind. Only an exact
        // repeat can be elided when the call carries any offsets.
        if (v.dynamic_count != 0) {
            self.changed_bindings +|= 1;
            return .track;
        }
        for (0..v.set_count) |i| {
            const n = @as(usize, v.first_set) + i;
            if (s.known & (@as(u32, 1) << @as(u5, @intCast(n))) == 0 or s.sets[n] != v.sets[i]) {
                self.changed_bindings +|= 1;
                return .track;
            }
        }
        return .hit;
    }
    pub fn record(self: *Cache, v: *const owned.DescriptorSets) void {
        if (!valid(v)) {
            self.invalidate();
            return;
        }
        const bucket = index(v);
        const base = bucket * 4;
        const selected = self.find(v) orelse blk: {
            for (self.slots[base..][0..4], base..) |*slot, i| {
                if (slot.generation != self.generation) break :blk i;
            }
            self.collisions +|= 1;
            const chosen = base + @as(usize, self.victim[bucket]);
            self.victim[bucket] +%= 1;
            break :blk chosen;
        };
        const s = &self.slots[selected];
        if (!self.sameSlot(s, v)) s.* = .{ .generation = self.generation, .command = v.command_buffer, .point = v.bind_point, .layout = v.layout, .function = @intFromPtr(v.function) };
        s.has_last = v.dynamic_count != 0;
        if (s.has_last) {
            s.last.function = v.function;
            s.last.command_buffer = v.command_buffer;
            s.last.bind_point = v.bind_point;
            s.last.layout = v.layout;
            s.last.first_set = v.first_set;
            s.last.set_count = v.set_count;
            s.last.dynamic_count = v.dynamic_count;
            @memcpy(s.last.sets[0..v.set_count], v.sets[0..v.set_count]);
            @memcpy(s.last.offsets[0..v.dynamic_count], v.offsets[0..v.dynamic_count]);
        }
        // Offset-bearing binds replace the affected sets. Keep other proven
        // offset-free sets for this same layout.
        for (0..v.set_count) |i| {
            const n = @as(usize, v.first_set) + i;
            const bit = @as(u32, 1) << @as(u5, @intCast(n));
            if (v.dynamic_count != 0) s.known &= ~bit else {
                s.known |= bit;
                s.sets[n] = v.sets[i];
            }
        }
    }
    pub fn invalidate(self: *Cache) void {
        self.generation +%= 1;
        if (self.generation == 0) {
            for (&self.slots) |*s| s.generation = 0;
            self.generation = 1;
        }
    }
};

test "partial descriptor binds retain only proven compatible sets" {
    const t = @import("std").testing;
    const Calls = struct {
        fn bind(_: abi.CommandBuffer, _: u32, _: u64, _: u32, _: u32, _: [*]const u64, _: u32, _: ?[*]const u32) callconv(.c) void {}
    };
    var c: Cache = .{};
    const cmd: abi.CommandBuffer = @ptrFromInt(0x1000);
    const a = owned.DescriptorSets.init(Calls.bind, cmd, 0, 7, 0, &.{ 11, 12 }, &.{}).?;
    const b = owned.DescriptorSets.init(Calls.bind, cmd, 0, 7, 2, &.{13}, &.{}).?;
    try t.expect(c.probe(&a) == .track);
    c.record(&a);
    c.record(&b);
    const subset = owned.DescriptorSets.init(Calls.bind, cmd, 0, 7, 1, &.{12}, &.{}).?;
    try t.expect(c.probe(&subset) == .hit);
    var dynamic = subset;
    dynamic.dynamic_count = 1;
    dynamic.offsets[0] = 8;
    try t.expect(c.probe(&dynamic) == .track);
    c.record(&dynamic);
    try t.expect(c.probe(&dynamic) == .hit);
    try t.expect(c.probe(&subset) == .track);
    var other = b;
    other.layout = 9;
    c.record(&other);
    try t.expect(c.probe(&a) == .track);
    c.invalidate();
    try t.expect(c.probe(&other) == .track);
    other.first_set = 32;
    try t.expect(c.probe(&other) == .bypass);
}

test "colliding command buffers retain independent proofs until eviction" {
    const t = @import("std").testing;
    const Calls = struct {
        fn bind(_: abi.CommandBuffer, _: u32, _: u64, _: u32, _: u32, _: [*]const u64, _: u32, _: ?[*]const u32) callconv(.c) void {}
    };
    var cache: Cache = .{};
    const a = owned.DescriptorSets.init(Calls.bind, @ptrFromInt(0x1000), 0, 7, 0, &.{1}, &.{}).?;
    const b = owned.DescriptorSets.init(Calls.bind, @ptrFromInt(0x1200), 0, 7, 0, &.{2}, &.{}).?;
    try t.expectEqual(indexForTest(&a), indexForTest(&b));
    cache.record(&a);
    cache.record(&b);
    try t.expect(cache.probe(&a) == .hit);
    try t.expect(cache.probe(&b) == .hit);
    cache.invalidate();
    try t.expect(cache.probe(&a) == .track);
}

fn indexForTest(v: *const owned.DescriptorSets) usize {
    return Cache.index(v);
}

test "changing descriptors bypass safely and repeated bindings restore proofs" {
    const t = @import("std").testing;
    const Calls = struct {
        fn bind(_: abi.CommandBuffer, _: u32, _: u64, _: u32, _: u32, _: [*]const u64, _: u32, _: ?[*]const u32) callconv(.c) void {}
    };
    var cache: Cache = .{};
    var bind = owned.DescriptorSets.init(Calls.bind, @ptrFromInt(0x1000), 0, 7, 0, &.{1}, &.{}).?;
    for (0..64) |i| {
        bind.sets[0] = i + 1;
        const decision = cache.probe(&bind);
        try t.expect(decision != .hit);
        if (decision == .track) cache.record(&bind);
    }
    const old = bind;
    for (0..256) |i| {
        bind.sets[0] = i + 100;
        try t.expect(cache.probe(&bind) == .bypass);
    }
    try t.expect(cache.probe(&old) == .track);
    cache.record(&old);
    try t.expect(cache.probe(&old) == .hit);
    cache.invalidate();
    try t.expect(cache.probe(&old) == .track);
}

test "optional changing-descriptor admission benchmark" {
    const std = @import("std");
    const raw = std.c.getenv("ROSETTE_DESCRIPTOR_ADMISSION_BENCH") orelse return error.SkipZigTest;
    if (!std.mem.eql(u8, std.mem.span(raw), "1")) return error.SkipZigTest;
    const Calls = struct {
        fn bind(_: abi.CommandBuffer, _: u32, _: u64, _: u32, _: u32, _: [*]const u64, _: u32, _: ?[*]const u32) callconv(.c) void {}
    };
    for (0..7) |pair| {
        for (0..2) |position| {
            const adaptive = (pair + position) % 2 == 1;
            var cache: Cache = .{};
            var bind = owned.DescriptorSets.init(Calls.bind, @ptrFromInt(0x1000), 0, 7, 0, &.{1}, &.{}).?;
            var hits: u64 = 0;
            const start = @import("transport_timing.zig").nowNs();
            for (0..1000000) |i| {
                bind.sets[0] = i + 1;
                const decision = if (adaptive) cache.probe(&bind) else cache.probeProof(&bind);
                if (decision == .hit) hits += 1;
                if (decision == .track) cache.record(&bind);
                std.mem.doNotOptimizeAway(&cache);
            }
            const elapsed = @import("transport_timing.zig").nowNs() - start;
            try std.testing.expectEqual(@as(u64, 0), hits);
            std.debug.print("descriptor_admission_bench pair={d} adaptive={} elapsed_ns={d} hits={d}; changing bindings, no driver calls\n", .{ pair, adaptive, elapsed, hits });
        }
    }
}

test "four colliding command buffers retain exact descriptor proofs" {
    const Calls = struct {
        fn bind(_: abi.CommandBuffer, _: u32, _: u64, _: u32, _: u32, _: [*]const u64, _: u32, _: ?[*]const u32) callconv(.c) void {}
    };
    var cache: Cache = .{};
    var binds: [4]owned.DescriptorSets = undefined;
    var found: usize = 0;
    for (1..65536) |n| {
        const address = n * 16;
        const value = owned.DescriptorSets.init(Calls.bind, @ptrFromInt(address), 0, 7, 0, &.{n}, &.{}).?;
        if (found != 0 and Cache.index(&value) != Cache.index(&binds[0])) continue;
        binds[found] = value;
        cache.record(&value);
        found += 1;
        if (found == binds.len) break;
    }
    try @import("std").testing.expectEqual(binds.len, found);
    for (&binds) |*value| try @import("std").testing.expect(cache.probe(value) == .hit);
}
