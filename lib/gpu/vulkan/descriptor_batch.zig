//! Merge adjacent, forward-contiguous descriptor binds with identical
//! command buffer, bind point, layout and dispatch function. Dynamic offsets
//! are ordered by set, binding and array element in Vulkan.
const owned = @import("owned_command_payloads.zig");

pub fn append(first: *owned.DescriptorSets, next: *const owned.DescriptorSets) bool {
    if (first.function != next.function or first.command_buffer != next.command_buffer or
        first.bind_point != next.bind_point or first.layout != next.layout or
        first.set_count == 0 or next.set_count == 0 or
        first.first_set > 31 or first.set_count > 32 - first.first_set or
        next.first_set != first.first_set + first.set_count or
        next.set_count > 32 - first.set_count or
        first.dynamic_count > 64 or next.dynamic_count > 64 - first.dynamic_count) return false;
    @memcpy(first.sets[first.set_count..][0..next.set_count], next.sets[0..next.set_count]);
    @memcpy(first.offsets[first.dynamic_count..][0..next.dynamic_count], next.offsets[0..next.dynamic_count]);
    first.set_count += next.set_count;
    first.dynamic_count += next.dynamic_count;
    return true;
}

test "adjacent descriptor binds retain ordered offsets and reject incompatible ranges" {
    const std = @import("std");
    const Calls = struct {
        fn bind(_: @import("abi.zig").CommandBuffer, _: u32, _: u64, _: u32, _: u32, _: [*]const u64, _: u32, _: ?[*]const u32) callconv(.c) void {}
    };
    var a = owned.DescriptorSets.init(Calls.bind, @ptrFromInt(16), 0, 4, 2, &.{ 10, 11 }, &.{ 1, 2 }).?;
    var b = owned.DescriptorSets.init(Calls.bind, @ptrFromInt(16), 0, 4, 4, &.{12}, &.{3}).?;
    try std.testing.expect(append(&a, &b));
    try std.testing.expectEqualSlices(u64, &.{ 10, 11, 12 }, a.sets[0..a.set_count]);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, a.offsets[0..a.dynamic_count]);
    try std.testing.expect(!append(&a, &b));
    b.first_set = 5;
    b.layout = 9;
    try std.testing.expect(!append(&a, &b));
}
