//! Bounded structural validation for GoldSrc GRAPH_VERSION 16 node graphs.
//!
//! The on-disk file contains a 32-bit little-endian image of engine records,
//! including pointer-shaped fields. Pointer values are intentionally treated
//! as opaque markers: the engine resets and resolves them after loading. This
//! validator checks serialized extents, graph relationships, routing phrases,
//! spatial lookup tables, and the saved link hash table. It does not prove
//! that a particular engine build accepts or uses the graph at runtime.

const std = @import("std");

const graph_header_size: usize = 8396;
const node_stride: usize = 88;
const link_stride: usize = 24;
const distance_stride: usize = 16;
const node_limit: usize = 1024;
const link_limit: usize = 32768;
const range_count: usize = 256;
const cache_count: usize = 128;
const hash_prime_count: usize = 16;
const graph_version: i32 = 16;

const graph_range_start_offset: usize = 40;
const graph_range_end_offset: usize = graph_range_start_offset + 3 * range_count * 4;
const graph_region_min_offset: usize = 6244;
const graph_region_max_offset: usize = 6256;
const graph_cache_offset: usize = 6268;
const graph_hash_primes_offset: usize = 8316;
const graph_hash_count_offset: usize = 8384;

pub const Summary = struct {
    error_detail: ?[]const u8 = null,
    supported_version: bool = false,
    trailing_bytes: usize = 0,
    node_count: usize = 0,
    link_count: usize = 0,
    route_bytes: usize = 0,
    decoded_route_tables: u64 = 0,
};

/// Validates a version-16 graph image without dereferencing serialized pointer
/// fields. Unsupported graph generations are recognized but left unparsed.
pub fn inspect(bytes: []const u8) Summary {
    var summary = Summary{};
    const version = readI32(bytes, 0) orelse return fail(summary, "node graph version field is truncated");
    if (version != graph_version) return summary;
    summary.supported_version = true;

    const fixed_end = 4 + graph_header_size;
    if (bytes.len < fixed_end) return fail(summary, "version-16 node graph header is truncated");

    const node_raw = readI32(bytes, 28) orelse return fail(summary, "node count field is truncated");
    const link_raw = readI32(bytes, 32) orelse return fail(summary, "link count field is truncated");
    const route_raw = readI32(bytes, 36) orelse return fail(summary, "route byte count field is truncated");
    const hash_raw = readI32(bytes, fixed_end - 12) orelse return fail(summary, "hash table count field is truncated");
    if (node_raw <= 0 or @as(usize, @intCast(node_raw)) > node_limit) return fail(summary, "node count is outside the version-16 engine limit");
    if (link_raw < 0 or @as(usize, @intCast(link_raw)) > link_limit) return fail(summary, "link count cannot be represented by the serialized signed-short hash entries");
    if (route_raw < 0) return fail(summary, "route byte count is negative");
    if (hash_raw <= 0) return fail(summary, "link hash table count is not positive");

    summary.node_count = @intCast(node_raw);
    summary.link_count = @intCast(link_raw);
    summary.route_bytes = @intCast(route_raw);
    const hash_count: usize = @intCast(hash_raw);
    const expected_hash_count = (summary.link_count * 3) / 2 + 3;
    if (hash_count != expected_hash_count) return fail(summary, "link hash table count does not match the version-16 graph construction rule");

    const node_offset = fixed_end;
    const node_bytes = std.math.mul(usize, summary.node_count, node_stride) catch return fail(summary, "node table size overflows");
    const link_offset = std.math.add(usize, node_offset, node_bytes) catch return fail(summary, "link table offset overflows");
    const link_bytes = std.math.mul(usize, summary.link_count, link_stride) catch return fail(summary, "link table size overflows");
    const distance_offset = std.math.add(usize, link_offset, link_bytes) catch return fail(summary, "distance table offset overflows");
    const distance_bytes = std.math.mul(usize, summary.node_count, distance_stride) catch return fail(summary, "distance table size overflows");
    const route_offset = std.math.add(usize, distance_offset, distance_bytes) catch return fail(summary, "route table offset overflows");
    const hash_offset = std.math.add(usize, route_offset, summary.route_bytes) catch return fail(summary, "route table end overflows");
    const hash_bytes = std.math.mul(usize, hash_count, 2) catch return fail(summary, "link hash table size overflows");
    const expected_end = std.math.add(usize, hash_offset, hash_bytes) catch return fail(summary, "node graph extent overflows");
    if (expected_end > bytes.len) return fail(summary, "version-16 node, link, distance, route, or hash data is truncated");
    summary.trailing_bytes = bytes.len - expected_end;

    if (!validateGraphScalars(bytes, summary.node_count)) return fail(summary, "graph region bounds, cache coordinates, or cache node references are invalid");

    const allocator = std.heap.page_allocator;
    const owned_links = allocator.alloc(u8, summary.link_count) catch return fail(summary, "link coverage validation allocation failed");
    defer allocator.free(owned_links);
    @memset(owned_links, 0);

    for (0..summary.node_count) |node_index| {
        const base = node_offset + node_index * node_stride;
        if (validateNode(bytes, base, summary.node_count, summary.link_count, summary.route_bytes)) |detail| return fail(summary, detail);
        const first: usize = @intCast(readI32(bytes, base + 36).?);
        const count: usize = @intCast(readI32(bytes, base + 32).?);
        for (first..first + count) |link_index| {
            if (owned_links[link_index] != 0) return fail(summary, "node link spans overlap");
            owned_links[link_index] = 1;
            const link_base = link_offset + link_index * link_stride;
            if (readI32(bytes, link_base).? != @as(i32, @intCast(node_index))) return fail(summary, "node link span contains a link owned by another node");
        }
    }
    for (owned_links) |owned| if (owned == 0) return fail(summary, "one or more link records are not owned by a node span");

    const adjacency_size = std.math.mul(usize, summary.node_count, summary.node_count) catch return fail(summary, "adjacency validation size overflows");
    const adjacency = allocator.alloc(u8, adjacency_size) catch return fail(summary, "route edge validation allocation failed");
    defer allocator.free(adjacency);
    @memset(adjacency, 0);
    if (!validateLinks(bytes, link_offset, summary.node_count, summary.link_count, adjacency)) {
        return fail(summary, "link record has an invalid endpoint, capability mask, or weight");
    }

    if (!validateSpatialTables(bytes, node_offset, distance_offset, summary.node_count)) {
        return fail(summary, "sorted-node or region range table does not match the serialized nodes");
    }

    if (!validateRouteTables(bytes, node_offset, route_offset, summary.node_count, summary.route_bytes, adjacency, &summary)) {
        return fail(summary, "a compressed route phrase is malformed, out of bounds, or does not select an outgoing edge");
    }

    if (!validateHashTable(bytes, link_offset, hash_offset, summary.node_count, summary.link_count, hash_count)) {
        return fail(summary, "saved link hash table cannot be reconstructed from its link records and probe parameters");
    }
    return summary;
}

fn fail(summary: Summary, detail: []const u8) Summary {
    var failed = summary;
    failed.error_detail = detail;
    return failed;
}

fn validateGraphScalars(bytes: []const u8, node_count: usize) bool {
    const shortest = readF32(bytes, 4 + 6184) orelse return false;
    if (!std.math.isFinite(shortest)) return false;
    for (0..3) |axis| {
        const min = readF32(bytes, 4 + graph_region_min_offset + axis * 4) orelse return false;
        const max = readF32(bytes, 4 + graph_region_max_offset + axis * 4) orelse return false;
        if (!std.math.isFinite(min) or !std.math.isFinite(max) or min > max) return false;
    }
    for (0..cache_count) |index| {
        const base = 4 + graph_cache_offset + index * 16;
        if (!finiteFloats(bytes, base, 3)) return false;
        const node = readI16(bytes, base + 12) orelse return false;
        if (node < -1 or node >= @as(i16, @intCast(node_count))) return false;
    }
    return true;
}

fn validateNode(
    bytes: []const u8,
    base: usize,
    node_count: usize,
    link_count: usize,
    route_bytes: usize,
) ?[]const u8 {
    if (!finiteFloats(bytes, base, 6) or !finiteFloats(bytes, base + 72, 1) or !finiteFloats(bytes, base + 84, 1)) {
        return "node coordinate, route-distance, or hint-yaw float is non-finite";
    }
    const flags = readI32(bytes, base + 28) orelse return "node record is truncated";
    if (@as(u32, @bitCast(flags)) & ~@as(u32, 7) != 0) return "node capability flags contain unknown bits";
    const count_raw = readI32(bytes, base + 32) orelse return "node link count is truncated";
    const first_raw = readI32(bytes, base + 36) orelse return "node first-link index is truncated";
    if (count_raw < 0 or first_raw < 0) return "node link span uses a negative count or index";
    const count: usize = @intCast(count_raw);
    const first: usize = @intCast(first_raw);
    if (first > link_count or count > link_count - first) return "node link span escapes the link table";
    const previous = readI32(bytes, base + 76) orelse return "node previous-node index is truncated";
    if (previous < -1 or previous >= @as(i32, @intCast(node_count))) return "node previous-node reference is invalid";

    for (0..8) |table_index| {
        const offset = readI32(bytes, base + 40 + table_index * 4) orelse return "node compressed-route offset is truncated";
        if (offset < -1) return "node compressed-route offset uses an invalid negative sentinel";
        if (offset >= 0 and @as(usize, @intCast(offset)) >= route_bytes) return "node compressed-route offset escapes the route blob";
    }
    return null;
}

fn validateLinks(bytes: []const u8, link_offset: usize, node_count: usize, link_count: usize, adjacency: []u8) bool {
    for (0..link_count) |index| {
        const base = link_offset + index * link_stride;
        const source = readI32(bytes, base) orelse return false;
        const destination = readI32(bytes, base + 4) orelse return false;
        const flags = readI32(bytes, base + 16) orelse return false;
        const weight = readF32(bytes, base + 20) orelse return false;
        if (source < 0 or source >= @as(i32, @intCast(node_count)) or destination < 0 or destination >= @as(i32, @intCast(node_count))) return false;
        if (@as(u32, @bitCast(flags)) & ~@as(u32, 0x1f) != 0) return false;
        if (!std.math.isFinite(weight) or weight < 0) return false;
        const matrix_index = @as(usize, @intCast(source)) * node_count + @as(usize, @intCast(destination));
        adjacency[matrix_index] = 1;
    }
    return true;
}

fn validateSpatialTables(bytes: []const u8, node_offset: usize, distance_offset: usize, node_count: usize) bool {
    var present: [3][range_count]bool = undefined;
    var first_positions: [3][range_count]usize = undefined;
    var last_positions: [3][range_count]usize = undefined;
    for (0..3) |axis| {
        @memset(&present[axis], false);
    }

    for (0..3) |axis| {
        var seen: [node_limit]bool = [_]bool{false} ** node_limit;
        for (0..node_count) |position| {
            const node_raw = readI32(bytes, distance_offset + position * distance_stride + axis * 4) orelse return false;
            if (node_raw < 0 or node_raw >= @as(i32, @intCast(node_count))) return false;
            const node: usize = @intCast(node_raw);
            if (seen[node]) return false;
            seen[node] = true;
            const code = bytes[node_offset + node * node_stride + 24 + axis];
            if (!present[axis][code]) {
                present[axis][code] = true;
                first_positions[axis][code] = position;
            }
            last_positions[axis][code] = position;
        }
        for (seen[0..node_count]) |was_seen| if (!was_seen) return false;
    }

    for (0..3) |axis| {
        for (0..range_count) |code| {
            const file_start = readI32(bytes, 4 + graph_range_start_offset + axis * range_count * 4 + code * 4) orelse return false;
            const file_end = readI32(bytes, 4 + graph_range_end_offset + axis * range_count * 4 + code * 4) orelse return false;
            if (present[axis][code]) {
                if (file_start != @as(i32, @intCast(first_positions[axis][code])) or file_end != @as(i32, @intCast(last_positions[axis][code]))) return false;
            } else if (file_start != 255 or file_end != 0) {
                return false;
            }
        }
    }
    return true;
}

fn validateRouteTables(
    bytes: []const u8,
    node_offset: usize,
    route_offset: usize,
    node_count: usize,
    route_bytes: usize,
    adjacency: []const u8,
    summary: *Summary,
) bool {
    const route_data = bytes[route_offset .. route_offset + route_bytes];
    for (0..node_count) |source| {
        const base = node_offset + source * node_stride;
        for (0..8) |table_index| {
            const offset_raw = readI32(bytes, base + 40 + table_index * 4) orelse return false;
            if (offset_raw == -1) continue;
            if (offset_raw < 0) return false;
            var cursor: usize = @intCast(offset_raw);
            var destination: usize = 0;
            while (destination < node_count) {
                if (cursor >= route_data.len) return false;
                const control = @as(i8, @bitCast(route_data[cursor]));
                cursor += 1;
                if (control < 0) {
                    const run: usize = @intCast(-@as(i16, control));
                    if (run == 0 or run > node_count - destination) return false;
                    for (destination..destination + run) |target| {
                        if (target != source and adjacency[source * node_count + target] == 0) return false;
                    }
                    destination += run;
                } else {
                    if (cursor >= route_data.len) return false;
                    const delta = @as(i8, @bitCast(route_data[cursor]));
                    cursor += 1;
                    const run: usize = @as(usize, @intCast(control)) + 1;
                    if (run > node_count - destination) return false;
                    var target = @as(i64, @intCast(source)) + delta;
                    if (target >= node_count) target -= @as(i64, @intCast(node_count)) else if (target < 0) target += @as(i64, @intCast(node_count));
                    if (target < 0 or target >= @as(i64, @intCast(node_count))) return false;
                    const matrix_index = source * node_count + @as(usize, @intCast(target));
                    if (@as(usize, @intCast(target)) != source and adjacency[matrix_index] == 0) return false;
                    destination += run;
                }
            }
            summary.decoded_route_tables += 1;
        }
    }
    return true;
}

fn validateHashTable(
    bytes: []const u8,
    link_offset: usize,
    hash_offset: usize,
    node_count: usize,
    link_count: usize,
    hash_count: usize,
) bool {
    const allocator = std.heap.page_allocator;
    const rebuilt = allocator.alloc(i16, hash_count) catch return false;
    defer allocator.free(rebuilt);
    @memset(rebuilt, -1);
    var empty_count: usize = 0;

    for (0..hash_count) |slot| {
        const stored = readI16(bytes, hash_offset + slot * 2) orelse return false;
        if (stored == -1) {
            empty_count += 1;
        } else if (stored < 0 or @as(usize, @intCast(stored)) >= link_count) {
            return false;
        }
    }
    if (empty_count == 0) return false;

    for (0..link_count) |link_index| {
        const base = link_offset + link_index * link_stride;
        const source_raw = readI32(bytes, base) orelse return false;
        const destination_raw = readI32(bytes, base + 4) orelse return false;
        if (source_raw < 0 or destination_raw < 0 or source_raw >= @as(i32, @intCast(node_count)) or destination_raw >= @as(i32, @intCast(node_count))) return false;
        const source: i16 = @intCast(source_raw);
        const destination: i16 = @intCast(destination_raw);
        var pair: [4]u8 = undefined;
        std.mem.writeInt(i16, pair[0..2], source, .little);
        std.mem.writeInt(i16, pair[2..4], destination, .little);
        const hash = std.hash.crc.Crc32.hash(&pair);
        const step = readI32(bytes, 4 + graph_hash_primes_offset + (hash & 15) * 4) orelse return false;
        if (step <= 0 or @as(usize, @intCast(step)) >= hash_count or gcd(@intCast(step), hash_count) != 1) return false;
        var slot: usize = (hash >> 4) % hash_count;
        var probes: usize = 0;
        while (rebuilt[slot] != -1) {
            if (probes >= hash_count) return false;
            slot += @intCast(step);
            if (slot >= hash_count) slot -= hash_count;
            probes += 1;
        }
        if (link_index > std.math.maxInt(i16)) return false;
        rebuilt[slot] = @intCast(link_index);
    }

    for (rebuilt, 0..) |expected, slot| {
        if (readI16(bytes, hash_offset + slot * 2) != expected) return false;
    }
    return true;
}

fn gcd(left: usize, right: usize) usize {
    var a = left;
    var b = right;
    while (b != 0) {
        const remainder = a % b;
        a = b;
        b = remainder;
    }
    return a;
}

fn finiteFloats(bytes: []const u8, offset: usize, count: usize) bool {
    for (0..count) |index| {
        const value = readF32(bytes, offset + index * 4) orelse return false;
        if (!std.math.isFinite(value)) return false;
    }
    return true;
}

fn readI16(bytes: []const u8, offset: usize) ?i16 {
    if (offset > bytes.len or bytes.len - offset < 2) return null;
    return std.mem.readInt(i16, bytes[offset..][0..2], .little);
}

fn readI32(bytes: []const u8, offset: usize) ?i32 {
    if (offset > bytes.len or bytes.len - offset < 4) return null;
    return std.mem.readInt(i32, bytes[offset..][0..4], .little);
}

fn readF32(bytes: []const u8, offset: usize) ?f32 {
    const bits = readI32(bytes, offset) orelse return null;
    return @bitCast(bits);
}

test "version-16 graph validates ranges, links, route phrases, and hash lookup" {
    const header_end = 4 + graph_header_size;
    const node_offset = header_end;
    const link_offset = node_offset + node_stride;
    const distance_offset = link_offset + link_stride;
    const route_offset = distance_offset + distance_stride;
    const hash_offset = route_offset + 1;
    var bytes = [_]u8{0} ** (hash_offset + 8);
    std.mem.writeInt(i32, bytes[0..4], graph_version, .little);
    std.mem.writeInt(i32, bytes[28..32], 1, .little);
    std.mem.writeInt(i32, bytes[32..36], 1, .little);
    std.mem.writeInt(i32, bytes[36..40], 1, .little);
    std.mem.writeInt(i32, bytes[4 + graph_hash_count_offset ..][0..4], 4, .little);

    // One node owns one self-link; every route table encodes a one-entry
    // sequence phrase (-1), and each spatial ordering contains node zero.
    bytes[node_offset + 24] = 0;
    bytes[node_offset + 25] = 0;
    bytes[node_offset + 26] = 0;
    std.mem.writeInt(i32, bytes[node_offset + 28 ..][0..4], 1, .little);
    std.mem.writeInt(i32, bytes[node_offset + 32 ..][0..4], 1, .little);
    std.mem.writeInt(i32, bytes[node_offset + 36 ..][0..4], 0, .little);
    std.mem.writeInt(i32, bytes[node_offset + 76 ..][0..4], 0, .little);
    for (0..8) |index| std.mem.writeInt(i32, bytes[node_offset + 40 + index * 4 ..][0..4], 0, .little);
    for (0..3) |axis| std.mem.writeInt(i32, bytes[distance_offset + axis * 4 ..][0..4], 0, .little);
    bytes[route_offset] = 0xFF;
    std.mem.writeInt(i32, bytes[link_offset..][0..4], 0, .little);
    std.mem.writeInt(i32, bytes[link_offset + 4 ..][0..4], 0, .little);
    std.mem.writeInt(i32, bytes[link_offset + 16 ..][0..4], 1, .little);
    std.mem.writeInt(u32, bytes[link_offset + 20 ..][0..4], 0, .little);
    for (0..3) |axis| {
        std.mem.writeInt(i32, bytes[4 + graph_range_start_offset + axis * range_count * 4 ..][0..4], 0, .little);
        std.mem.writeInt(i32, bytes[4 + graph_range_end_offset + axis * range_count * 4 ..][0..4], 0, .little);
        for (1..range_count) |code| {
            std.mem.writeInt(i32, bytes[4 + graph_range_start_offset + axis * range_count * 4 + code * 4 ..][0..4], 255, .little);
        }
    }
    for (0..3) |axis| {
        std.mem.writeInt(u32, bytes[4 + graph_region_min_offset + axis * 4 ..][0..4], 0, .little);
        std.mem.writeInt(u32, bytes[4 + graph_region_max_offset + axis * 4 ..][0..4], 0, .little);
    }
    for (0..cache_count) |index| {
        std.mem.writeInt(i16, bytes[4 + graph_cache_offset + index * 16 + 12 ..][0..2], -1, .little);
    }
    for (0..hash_prime_count) |index| std.mem.writeInt(i32, bytes[4 + graph_hash_primes_offset + index * 4 ..][0..4], 1, .little);
    for (0..4) |slot| std.mem.writeInt(i16, bytes[hash_offset + slot * 2 ..][0..2], -1, .little);
    var pair = [_]u8{ 0, 0, 0, 0 };
    const hash = std.hash.crc.Crc32.hash(&pair);
    std.mem.writeInt(i16, bytes[hash_offset + ((hash >> 4) % 4) * 2 ..][0..2], 0, .little);

    const summary = inspect(&bytes);
    try std.testing.expect(summary.error_detail == null);
    try std.testing.expect(summary.supported_version);
    try std.testing.expectEqual(@as(usize, 1), summary.node_count);
    try std.testing.expectEqual(@as(usize, 1), summary.link_count);
    try std.testing.expectEqual(@as(u64, 8), summary.decoded_route_tables);
}

test "version-16 graph rejects an invalid compressed route edge" {
    const node_offset = 4 + graph_header_size;
    const link_offset = node_offset + 2 * node_stride;
    const distance_offset = link_offset + link_stride;
    const route_offset = distance_offset + 2 * distance_stride;
    const hash_offset = route_offset + 4;
    var bytes = [_]u8{0} ** (hash_offset + 8);
    std.mem.writeInt(i32, bytes[0..4], graph_version, .little);
    std.mem.writeInt(i32, bytes[28..32], 2, .little);
    std.mem.writeInt(i32, bytes[32..36], 1, .little);
    std.mem.writeInt(i32, bytes[36..40], 4, .little);
    std.mem.writeInt(i32, bytes[4 + graph_hash_count_offset ..][0..4], 4, .little);

    // Node zero owns one self-link. Its route stream is syntactically valid,
    // but the first destination incorrectly selects non-neighbor node one.
    std.mem.writeInt(i32, bytes[node_offset + 28 ..][0..4], 1, .little);
    std.mem.writeInt(i32, bytes[node_offset + 32 ..][0..4], 1, .little);
    std.mem.writeInt(i32, bytes[node_offset + 36 ..][0..4], 0, .little);
    std.mem.writeInt(i32, bytes[node_offset + 76 ..][0..4], 0, .little);
    std.mem.writeInt(i32, bytes[node_offset + node_stride + 28 ..][0..4], 1, .little);
    std.mem.writeInt(i32, bytes[node_offset + node_stride + 32 ..][0..4], 0, .little);
    std.mem.writeInt(i32, bytes[node_offset + node_stride + 36 ..][0..4], 1, .little);
    std.mem.writeInt(i32, bytes[node_offset + node_stride + 76 ..][0..4], 1, .little);
    for (0..8) |index| {
        std.mem.writeInt(i32, bytes[node_offset + 40 + index * 4 ..][0..4], if (index == 0) 0 else -1, .little);
        std.mem.writeInt(i32, bytes[node_offset + node_stride + 40 + index * 4 ..][0..4], -1, .little);
    }
    bytes[node_offset + node_stride + 24] = 1;
    bytes[node_offset + node_stride + 25] = 1;
    bytes[node_offset + node_stride + 26] = 1;
    for (0..3) |axis| {
        std.mem.writeInt(i32, bytes[distance_offset + axis * 4 ..][0..4], 0, .little);
        std.mem.writeInt(i32, bytes[distance_offset + distance_stride + axis * 4 ..][0..4], 1, .little);
    }
    bytes[route_offset..][0..4].* = .{ 0, 1, 0, 0 };
    std.mem.writeInt(i32, bytes[link_offset..][0..4], 0, .little);
    std.mem.writeInt(i32, bytes[link_offset + 4 ..][0..4], 0, .little);
    std.mem.writeInt(i32, bytes[link_offset + 16 ..][0..4], 1, .little);
    for (0..3) |axis| {
        const start = 4 + graph_range_start_offset + axis * range_count * 4;
        const end = 4 + graph_range_end_offset + axis * range_count * 4;
        std.mem.writeInt(i32, bytes[start..][0..4], 0, .little);
        std.mem.writeInt(i32, bytes[end..][0..4], 0, .little);
        std.mem.writeInt(i32, bytes[start + 4 ..][0..4], 1, .little);
        std.mem.writeInt(i32, bytes[end + 4 ..][0..4], 1, .little);
        for (2..range_count) |code| std.mem.writeInt(i32, bytes[start + code * 4 ..][0..4], 255, .little);
    }
    for (0..3) |axis| {
        std.mem.writeInt(u32, bytes[4 + graph_region_min_offset + axis * 4 ..][0..4], 0, .little);
        std.mem.writeInt(u32, bytes[4 + graph_region_max_offset + axis * 4 ..][0..4], 0, .little);
    }
    for (0..cache_count) |index| std.mem.writeInt(i16, bytes[4 + graph_cache_offset + index * 16 + 12 ..][0..2], -1, .little);
    for (0..hash_prime_count) |index| std.mem.writeInt(i32, bytes[4 + graph_hash_primes_offset + index * 4 ..][0..4], 1, .little);
    for (0..4) |slot| std.mem.writeInt(i16, bytes[hash_offset + slot * 2 ..][0..2], -1, .little);
    const hash = std.hash.crc.Crc32.hash(&[_]u8{ 0, 0, 0, 0 });
    std.mem.writeInt(i16, bytes[hash_offset + ((hash >> 4) % 4) * 2 ..][0..2], 0, .little);
    try std.testing.expect(inspect(&bytes).error_detail != null);
}
