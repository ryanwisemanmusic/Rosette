//! Consecutive descriptor-set lookups within a single update. No mapping
//! survives the call, so pool resets and handle reuse cannot stale it.
const std = @import("std");

pub const FirstSet = struct {
    key: u64 = 0,
    value: u64 = 0,

    pub fn resolve(self: *FirstSet, key: u64, context: anytype, comptime lookup: anytype) ?u64 {
        if (key == 0) return null;
        if (self.key == key) return self.value;
        const value = lookup(context, key) orelse return null;
        self.* = .{ .key = key, .value = value };
        return value;
    }
};

test "consecutive set lookup checks misses, changes and fresh lifetime" {
    const Source = struct {
        calls: u32 = 0,
        value: ?u64 = 10,
        fn lookup(self: *@This(), _: u64) ?u64 {
            self.calls += 1;
            return self.value;
        }
    };
    var source: Source = .{};
    var cache: FirstSet = .{};
    try std.testing.expectEqual(@as(?u64, 10), cache.resolve(1, &source, Source.lookup));
    try std.testing.expectEqual(@as(?u64, 10), cache.resolve(1, &source, Source.lookup));
    try std.testing.expectEqual(@as(u32, 1), source.calls);
    source.value = null;
    try std.testing.expect(cache.resolve(2, &source, Source.lookup) == null);
    try std.testing.expect(cache.resolve(2, &source, Source.lookup) == null);
    try std.testing.expect(cache.resolve(0, &source, Source.lookup) == null);
    try std.testing.expectEqual(@as(u32, 3), source.calls);
    source.value = 20;
    cache = .{};
    try std.testing.expectEqual(@as(?u64, 20), cache.resolve(1, &source, Source.lookup));
}

/// Consecutive resource identities within one descriptor update. The registry
/// already has a thread-local cache for alternating handles.
pub const Recent = FirstSet;

/// Separate caches prevent equal numeric handles from different Vulkan types
/// aliasing. The caller discards this object at the end of each update.
pub const Resources = struct {
    sets: FirstSet = .{},
    buffers: Recent = .{},
    samplers: Recent = .{},
    image_views: Recent = .{},
    buffer_views: Recent = .{},
};

test "consecutive resources do not cache misses or retain stale keys" {
    const Source = struct {
        calls: usize = 0,
        fn lookup(self: *@This(), key: u64) ?u64 {
            self.calls += 1;
            return if (key == 9) null else key + 100;
        }
    };
    var source: Source = .{};
    var cache: Recent = .{};
    for (1..5) |key| {
        for (0..5) |_| {
            try std.testing.expectEqual(@as(?u64, key + 100), cache.resolve(key, &source, Source.lookup));
        }
    }
    try std.testing.expectEqual(@as(usize, 4), source.calls);
    try std.testing.expect(cache.resolve(9, &source, Source.lookup) == null);
    try std.testing.expect(cache.resolve(9, &source, Source.lookup) == null);
    try std.testing.expect(cache.resolve(0, &source, Source.lookup) == null);
    try std.testing.expectEqual(@as(usize, 6), source.calls);
    _ = cache.resolve(3, &source, Source.lookup);
    try std.testing.expectEqual(@as(usize, 7), source.calls);
}
