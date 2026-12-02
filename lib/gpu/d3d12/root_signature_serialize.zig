//! DXBC serialization for a validated D3D12 root-signature description.
//!
//! This produces the portable RTS0 chunk consumed by D3D12 CreateRootSignature.
//! It preserves raw root-signature and version 1.2 sampler flags so
//! bits are not silently erased; backend capability checks remain responsible
//! for deciding whether those flags can execute.

const std = @import("std");
const dxbc = @import("dxbc_container.zig");
const root = @import("root_signature.zig");

pub const Version = enum(u32) {
    v1_0 = 1,
    v1_1 = 2,
    v1_2 = 3,
};

const root_header_bytes: usize = 24;
const parameter_header_bytes: usize = 12;
const max_total_ranges: usize = 4096;
const dxbc_header_bytes: usize = 32;
const dxbc_chunk_header_bytes: usize = 8;

/// Serialize the API-neutral description into one DXBC container with an RTS0
/// part. The caller owns the returned allocation.
pub fn serialize(
    allocator: std.mem.Allocator,
    description: root.Description,
    version: Version,
) ![]u8 {
    if (description.parameters.len > root.max_parameters) return error.TooManyParameters;

    // Validate all known Windows semantics while retaining any opaque console
    // flag bits verbatim in the serialized header for a later Xbox backend.
    var validated = description;
    validated.flags &= root.RootFlags.known;
    _ = try root.analyze(validated);

    const range_count = try totalRangeCount(description);
    if (range_count > max_total_ranges) return error.TooManyBindings;

    const root_payload_size = try serializedRootSize(description, version, range_count);
    const chunk_size = try add(dxbc_chunk_header_bytes, root_payload_size);
    const full_size = try add(try add(dxbc_header_bytes, 4), chunk_size);
    if (full_size > std.math.maxInt(u32)) return error.SerializedSizeOverflow;

    const bytes = try allocator.alloc(u8, full_size);
    errdefer allocator.free(bytes);
    @memset(bytes, 0);

    writeU32(bytes, 0, dxbc.magic);
    writeU32(bytes, 20, 1);
    writeU32(bytes, 24, @intCast(full_size));
    writeU32(bytes, 28, 1);
    const chunk_offset = dxbc_header_bytes + 4;
    writeU32(bytes, dxbc_header_bytes, @intCast(chunk_offset));
    writeU32(bytes, chunk_offset, dxbc.fourCc("RTS0"));
    writeU32(bytes, chunk_offset + 4, @intCast(root_payload_size));

    try writeRootPayload(bytes[chunk_offset + dxbc_chunk_header_bytes ..], description, version);
    const digest = dxbcChecksum(bytes[20..]);
    @memcpy(bytes[4..20], &digest);
    return bytes;
}

fn totalRangeCount(description: root.Description) !usize {
    var count: usize = 0;
    for (description.parameters) |parameter| {
        if (parameter.value == .descriptor_table) {
            count = try add(count, parameter.value.descriptor_table.len);
        }
    }
    return count;
}

fn serializedRootSize(description: root.Description, version: Version, range_count: usize) !usize {
    var size = try add(root_header_bytes, try mul(description.parameters.len, parameter_header_bytes));
    const range_stride: usize = if (version == .v1_0) 20 else 24;
    for (description.parameters) |parameter| {
        size = try add(size, switch (parameter.value) {
            .descriptor_table => |ranges| try add(8, try mul(ranges.len, range_stride)),
            .constants => 12,
            .descriptor => if (version == .v1_0) 8 else 12,
        });
    }
    _ = range_count;
    return add(size, try mul(description.static_samplers.len, if (version == .v1_2) 56 else 52));
}

fn writeRootPayload(payload: []u8, description: root.Description, version: Version) !void {
    const parameter_headers_start = if (description.parameters.len == 0) 0 else root_header_bytes;
    writeU32(payload, 0, @intFromEnum(version));
    writeU32(payload, 4, @intCast(description.parameters.len));
    writeU32(payload, 8, @intCast(parameter_headers_start));
    writeU32(payload, 12, @intCast(description.static_samplers.len));
    writeU32(payload, 20, description.flags);

    var cursor = try add(root_header_bytes, try mul(description.parameters.len, parameter_header_bytes));
    for (description.parameters, 0..) |parameter, index| {
        const header = root_header_bytes + index * parameter_header_bytes;
        writeU32(payload, header, parameterType(parameter));
        writeU32(payload, header + 4, @intFromEnum(parameter.visibility));
        writeU32(payload, header + 8, @intCast(cursor));
        switch (parameter.value) {
            .descriptor_table => |ranges| {
                writeU32(payload, cursor, @intCast(ranges.len));
                writeU32(payload, cursor + 4, @intCast(cursor + 8));
                cursor += 8;
                for (ranges) |range| {
                    writeU32(payload, cursor, @intFromEnum(range.range_type));
                    writeU32(payload, cursor + 4, range.descriptor_count);
                    writeU32(payload, cursor + 8, range.base_register);
                    writeU32(payload, cursor + 12, range.register_space);
                    if (version != .v1_0) writeU32(payload, cursor + 16, range.flags);
                    writeU32(payload, cursor + (if (version == .v1_0) @as(usize, 16) else 20), range.table_offset);
                    cursor += if (version == .v1_0) 20 else 24;
                }
            },
            .constants => |constants| {
                writeU32(payload, cursor, constants.shader_register);
                writeU32(payload, cursor + 4, constants.register_space);
                writeU32(payload, cursor + 8, constants.value_count);
                cursor += 12;
            },
            .descriptor => |descriptor| {
                writeU32(payload, cursor, descriptor.shader_register);
                writeU32(payload, cursor + 4, descriptor.register_space);
                if (version != .v1_0) writeU32(payload, cursor + 8, descriptor.flags);
                cursor += if (version == .v1_0) 8 else 12;
            },
        }
    }

    const sampler_offset = if (description.static_samplers.len == 0) 0 else cursor;
    writeU32(payload, 16, @intCast(sampler_offset));
    for (description.static_samplers) |sampler| {
        writeU32(payload, cursor, sampler.filter);
        writeU32(payload, cursor + 4, sampler.address_u);
        writeU32(payload, cursor + 8, sampler.address_v);
        writeU32(payload, cursor + 12, sampler.address_w);
        writeU32(payload, cursor + 16, @bitCast(sampler.mip_lod_bias));
        writeU32(payload, cursor + 20, sampler.max_anisotropy);
        writeU32(payload, cursor + 24, sampler.comparison_func);
        writeU32(payload, cursor + 28, sampler.border_color);
        writeU32(payload, cursor + 32, @bitCast(sampler.min_lod));
        writeU32(payload, cursor + 36, @bitCast(sampler.max_lod));
        writeU32(payload, cursor + 40, sampler.shader_register);
        writeU32(payload, cursor + 44, sampler.register_space);
        writeU32(payload, cursor + 48, @intFromEnum(sampler.visibility));
        if (version == .v1_2) writeU32(payload, cursor + 52, sampler.flags);
        cursor += if (version == .v1_2) 56 else 52;
    }
    std.debug.assert(cursor == payload.len);
}

fn parameterType(parameter: root.Parameter) u32 {
    return switch (parameter.value) {
        .descriptor_table => 0,
        .constants => 1,
        .descriptor => |descriptor| switch (descriptor.binding_kind) {
            .cbv => 2,
            .srv => 3,
            .uav => 4,
            .sampler, .root_constants => unreachable,
        },
    };
}

fn add(a: usize, b: usize) error{SerializedSizeOverflow}!usize {
    return std.math.add(usize, a, b) catch error.SerializedSizeOverflow;
}

fn mul(a: usize, b: usize) error{SerializedSizeOverflow}!usize {
    return std.math.mul(usize, a, b) catch error.SerializedSizeOverflow;
}

fn writeU32(bytes: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[offset..][0..4], value, .little);
}

fn dxbcChecksum(bytes_after_checksum: []const u8) [16]u8 {
    const initial = [_]u32{ 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476 };
    var state = initial;
    var offset: usize = 0;
    while (bytes_after_checksum.len - offset >= 64) : (offset += 64) {
        md5Transform(&state, bytes_after_checksum[offset..][0..64]);
    }

    const tail = bytes_after_checksum[offset..];
    const bit_length: u32 = @truncate(bytes_after_checksum.len * 8);
    var block = [_]u8{0} ** 64;
    @memcpy(block[0..tail.len], tail);
    if (tail.len >= 56) {
        block[tail.len] = 0x80;
        md5Transform(&state, &block);
        block = .{0} ** 64;
        writeU32(&block, 0, bit_length);
        writeU32(&block, 60, (bit_length >> 2) | 1);
        md5Transform(&state, &block);
    } else {
        const after_length = tail.len + 4;
        writeU32(&block, 0, bit_length);
        @memcpy(block[4..][0..tail.len], tail);
        block[after_length] = 0x80;
        writeU32(&block, 60, (bit_length >> 2) | 1);
        md5Transform(&state, &block);
    }

    var digest: [16]u8 = undefined;
    for (state, 0..) |word, index| writeU32(&digest, index * 4, word);
    return digest;
}

fn md5Transform(state: *[4]u32, block: []const u8) void {
    const shifts = [_]u5{
        7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
        5, 9,  14, 20, 5, 9,  14, 20, 5, 9,  14, 20, 5, 9,  14, 20,
        4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
        6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
    };
    const constants = [_]u32{
        0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
        0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
        0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
        0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed, 0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
        0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
        0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
        0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
        0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391,
    };
    var words: [16]u32 = undefined;
    for (&words, 0..) |*word, index| word.* = std.mem.readInt(u32, block[index * 4 ..][0..4], .little);

    var a = state[0];
    var b = state[1];
    var c = state[2];
    var d = state[3];
    for (0..64) |index| {
        var f: u32 = undefined;
        var word_index: usize = undefined;
        if (index < 16) {
            f = (b & c) | (~b & d);
            word_index = index;
        } else if (index < 32) {
            f = (d & b) | (~d & c);
            word_index = (5 * index + 1) % 16;
        } else if (index < 48) {
            f = b ^ c ^ d;
            word_index = (3 * index + 5) % 16;
        } else {
            f = c ^ (b | ~d);
            word_index = (7 * index) % 16;
        }
        const next_a = d;
        d = c;
        c = b;
        const sum = a +% f +% constants[index] +% words[word_index];
        const left_shift = shifts[index];
        const right_shift: u5 = @intCast(32 - @as(u32, left_shift));
        b +%= (sum << left_shift) | (sum >> right_shift);
        a = next_a;
    }
    state[0] +%= a;
    state[1] +%= b;
    state[2] +%= c;
    state[3] +%= d;
}

test "root signature serializer emits a checksum-valid DXBC RTS0 part" {
    const description: root.Description = .{ .parameters = &.{} };
    const bytes = try serialize(std.testing.allocator, description, .v1_0);
    defer std.testing.allocator.free(bytes);

    const container = try dxbc.parse(bytes);
    try std.testing.expectEqual(@as(u32, 1), container.chunk_count);
    const chunk = container.findKind(.root_signature).?;
    try std.testing.expectEqual(@as(u32, 24), @as(u32, @intCast(chunk.payload.len)));
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, chunk.payload[0..4], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, chunk.payload[4..8], .little));
    try std.testing.expectEqualSlices(u8, &dxbcChecksum(bytes[20..]), bytes[4..20]);
}

test "DXBC checksum matches the vendored reference at padding boundaries" {
    const lengths = [_]usize{ 0, 55, 56, 64, 73 };
    const expected = [_][16]u8{
        .{ 0x14, 0x0d, 0x60, 0xf6, 0xb7, 0x75, 0xe2, 0xba, 0x4e, 0x4a, 0xbe, 0xd4, 0x01, 0xb2, 0xe9, 0xa1 },
        .{ 0xfa, 0x48, 0xe2, 0x9a, 0x5d, 0x03, 0xa0, 0xc5, 0x1c, 0xd7, 0x48, 0x69, 0x4b, 0x2b, 0xfc, 0x4b },
        .{ 0x63, 0xf2, 0xfb, 0xd6, 0x48, 0x1e, 0x96, 0x2f, 0xf9, 0x59, 0x5c, 0xcb, 0x28, 0x57, 0xc5, 0xb2 },
        .{ 0x0f, 0x08, 0xe0, 0xc3, 0xad, 0xb1, 0x4c, 0x4d, 0x5b, 0x9d, 0xca, 0xf9, 0x54, 0x85, 0xf3, 0xac },
        .{ 0x6c, 0x6b, 0xe7, 0xf5, 0xfd, 0x04, 0x9b, 0x01, 0x19, 0xc2, 0xd9, 0xd4, 0x0c, 0xd6, 0xd1, 0x19 },
    };
    for (lengths, 0..) |length, vector_index| {
        const input = try std.testing.allocator.alloc(u8, length);
        defer std.testing.allocator.free(input);
        for (input, 0..) |*byte, index| byte.* = @truncate(index * 17 + 3);
        try std.testing.expectEqualSlices(u8, &expected[vector_index], &dxbcChecksum(input));
    }
}

test "root signature serialization preserves console flag bits and 1.2 sampler flags" {
    const sampler = root.StaticSampler{
        .filter = 0x15,
        .address_u = 3,
        .address_v = 4,
        .address_w = 5,
        .shader_register = 7,
        .register_space = 2,
        .flags = 0x20,
    };
    const description: root.Description = .{
        .parameters = &.{.{ .visibility = .pixel, .value = .{ .constants = .{ .shader_register = 1, .register_space = 3, .value_count = 4 } } }},
        .static_samplers = &.{sampler},
        .flags = 0x0300_0000 | root.RootFlags.allow_input_assembler_input_layout,
    };
    const bytes = try serialize(std.testing.allocator, description, .v1_2);
    defer std.testing.allocator.free(bytes);
    const container = try dxbc.parse(bytes);
    const payload = container.findKind(.root_signature).?.payload;
    try std.testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, payload[0..4], .little));
    try std.testing.expectEqual(description.flags, std.mem.readInt(u32, payload[20..24], .little));
    try std.testing.expectEqual(@as(u32, 0x20), std.mem.readInt(u32, payload[payload.len - 4 ..][0..4], .little));
}

test "root signature serializer rejects invalid root costs and excessive descriptor ranges" {
    const too_expensive: root.Description = .{
        .parameters = &.{.{ .value = .{ .constants = .{ .shader_register = 0, .value_count = 65 } } }},
    };
    try std.testing.expectError(error.RootSignatureCostExceeded, serialize(std.testing.allocator, too_expensive, .v1_1));

    const ranges = try std.testing.allocator.alloc(root.DescriptorRange, max_total_ranges + 1);
    defer std.testing.allocator.free(ranges);
    @memset(ranges, .{ .range_type = .srv, .descriptor_count = 1, .base_register = 0 });
    const too_many: root.Description = .{
        .parameters = &.{.{ .value = .{ .descriptor_table = ranges } }},
    };
    try std.testing.expectError(error.TooManyBindings, serialize(std.testing.allocator, too_many, .v1_1));
}
