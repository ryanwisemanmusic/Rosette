//! Elide only adjacent, identical ordinary descriptor writes in a single
//! admitted update. Copies and extension payloads retain their original order.
const std = @import("std");
const abi = @import("abi.zig");

fn equal(a: abi.WriteDescriptorSet, b: abi.WriteDescriptorSet) bool {
    if (a.p_next != null or b.p_next != null or a.s_type != b.s_type or
        a.dst_set != b.dst_set or a.dst_binding != b.dst_binding or
        a.dst_array_element != b.dst_array_element or a.descriptor_count != b.descriptor_count or
        a.descriptor_type != b.descriptor_type or a.descriptor_count == 0) return false;
    const count: usize = a.descriptor_count;
    switch (a.descriptor_type) {
        0, 1, 2, 3, 10 => {
            const x = a.image_info orelse return false;
            const y = b.image_info orelse return false;
            for (x[0..count], y[0..count]) |p, q| {
                if (p.sampler != q.sampler or p.image_view != q.image_view or p.image_layout != q.image_layout) return false;
            }
        },
        6, 7, 8, 9 => {
            const x = a.buffer_info orelse return false;
            const y = b.buffer_info orelse return false;
            for (x[0..count], y[0..count]) |p, q| {
                if (p.buffer != q.buffer or p.offset != q.offset or p.range != q.range) return false;
            }
        },
        4, 5 => {
            const x = a.texel_buffer_view orelse return false;
            const y = b.texel_buffer_view orelse return false;
            if (!std.mem.eql(u64, x[0..count], y[0..count])) return false;
        },
        else => return false,
    }
    return true;
}

/// Input pointers must already refer to fully validated native scratch arrays.
/// Output must not alias input. Return the number of retained writes.
pub fn compact(input: []const abi.WriteDescriptorSet, output: []abi.WriteDescriptorSet) usize {
    std.debug.assert(output.len >= input.len);
    var used: usize = 0;
    for (input) |write| {
        if (used != 0 and equal(output[used - 1], write)) continue;
        output[used] = write;
        used += 1;
    }
    return used;
}

test "only adjacent identical native writes are removed" {
    const a = [_]abi.DescriptorBufferInfo{.{ .buffer = 3, .offset = 4, .range = 8 }};
    const b = [_]abi.DescriptorBufferInfo{.{ .buffer = 3, .offset = 5, .range = 8 }};
    const first = abi.WriteDescriptorSet{ .dst_set = 1, .descriptor_type = 6, .descriptor_count = 1, .buffer_info = &a };
    var changed = first;
    changed.buffer_info = &b;
    var extension = first;
    extension.p_next = @ptrFromInt(1);
    const input = [_]abi.WriteDescriptorSet{ first, first, changed, first, extension, extension };
    var out: [input.len]abi.WriteDescriptorSet = undefined;
    try std.testing.expectEqual(@as(usize, 5), compact(&input, &out));
    try std.testing.expectEqual(@as(u64, 5), out[1].buffer_info.?[0].offset);
    try std.testing.expect(out[3].p_next != null);
}

test "image and texel payloads compare values rather than pointers" {
    const x = [_]abi.DescriptorImageInfo{.{ .sampler = 2, .image_view = 3, .image_layout = 4 }};
    const y = [_]abi.DescriptorImageInfo{.{ .sampler = 2, .image_view = 3, .image_layout = 4, ._padding = 9 }};
    var a = abi.WriteDescriptorSet{ .descriptor_type = 1, .descriptor_count = 1, .image_info = &x };
    var b = a;
    b.image_info = &y;
    try std.testing.expect(equal(a, b));
    const views = [_]u64{ 4, 5 };
    a = .{ .descriptor_type = 4, .descriptor_count = 2, .texel_buffer_view = &views };
    b = a;
    try std.testing.expect(equal(a, b));
    b.dst_array_element = 1;
    try std.testing.expect(!equal(a, b));
}
