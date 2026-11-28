//! Deeper, bounded checks for the original GoldSrc BSP30 map format.
//!
//! The record layouts and lump indices follow Valve's published bspfile.h.
//! These checks establish on-disk structure and cross-reference integrity;
//! they do not claim that Rosette's renderer, collision code, or entity system
//! consumes the map with matching behavior.

const std = @import("std");
const goldsrc_entities = @import("goldsrc_entities.zig");

const header_bytes: usize = 124;
const lump_count = 15;
// dnode children use signed 16-bit negative leaf references encoded as
// -(leaf_index + 1), so 32768 is the representable leaf-index count. Valve's
// original compiler workspace limit is lower and is not a file-format limit.
const max_representable_leafs = 32768;

const Lump = struct {
    offset: usize,
    length: usize,
};

pub const ExternalTexture = struct {
    texture_index: usize,
    name: [16]u8,
};

pub const EntityModelReference = goldsrc_entities.ModelReference;

pub const ResourceReferences = struct {
    worldspawn_count: usize,
    worldspawn_wad_value: ?[]const u8,
    worldspawn_wad_conflict: bool,
    external_textures: []const ExternalTexture,
    entity_model_references: []const EntityModelReference,
};

const fixed_records = [_]struct { lump: usize, stride: usize }{
    .{ .lump = 1, .stride = 20 }, // planes
    .{ .lump = 3, .stride = 12 }, // vertices
    .{ .lump = 5, .stride = 24 }, // nodes
    .{ .lump = 6, .stride = 40 }, // texture info
    .{ .lump = 7, .stride = 20 }, // faces
    .{ .lump = 9, .stride = 8 }, // clipnodes
    .{ .lump = 10, .stride = 28 }, // leaves
    .{ .lump = 11, .stride = 2 }, // marksurfaces
    .{ .lump = 12, .stride = 4 }, // edges
    .{ .lump = 13, .stride = 4 }, // surfedges
    .{ .lump = 14, .stride = 64 }, // models
};

/// Returns null when the BSP30 static structure passes. A returned string is
/// a stable finding detail suitable for the file-level audit report.
pub fn validate(bytes: []const u8) ?[]const u8 {
    if (bytes.len < header_bytes) return "BSP30 header is truncated";
    if (readU32(bytes, 0) != 30) return "BSP version is not 30";

    var lumps: [lump_count]Lump = undefined;
    for (0..lump_count) |index| {
        const table_offset = 4 + index * 8;
        const offset = readU32(bytes, table_offset) orelse return "BSP lump directory is truncated";
        const length = readU32(bytes, table_offset + 4) orelse return "BSP lump directory is truncated";
        const start: usize = @intCast(offset);
        const size: usize = @intCast(length);
        if (size != 0 and (start < header_bytes or !rangeFits(bytes.len, start, size))) {
            return "BSP lump range escapes the file or overlaps its header";
        }
        lumps[index] = .{ .offset = start, .length = size };
    }

    for (fixed_records) |record| {
        if (lumps[record.lump].length % record.stride != 0) {
            return "BSP fixed-record lump length is not a whole number of records";
        }
    }

    const entity_bytes = if (lumps[0].length == 0)
        &.{}
    else
        bytes[lumps[0].offset .. lumps[0].offset + lumps[0].length];
    const entities = goldsrc_entities.inspect(entity_bytes);
    if (entities.error_detail) |detail| return detail;

    const plane_count = lumps[1].length / 20;
    const vertex_count = lumps[3].length / 12;
    const node_count = lumps[5].length / 24;
    const texinfo_count = lumps[6].length / 40;
    const face_count = lumps[7].length / 20;
    const clipnode_count = lumps[9].length / 8;
    const leaf_count = lumps[10].length / 28;
    const marksurface_count = lumps[11].length / 2;
    const edge_count = lumps[12].length / 4;
    const surfedge_count = lumps[13].length / 4;
    const model_count = lumps[14].length / 64;

    if (plane_count == 0 or node_count == 0 or leaf_count == 0 or model_count == 0) {
        return "BSP world geometry is missing a plane, node, leaf, or model record";
    }
    if (leaf_count > max_representable_leafs) return "BSP leaf count exceeds the signed-child-index range of BSP30 nodes";
    if (model_count > 400) return "BSP model count exceeds Valve's BSP30 map-design bound";

    if (validatePlanes(bytes, lumps[1], plane_count)) |detail| return detail;
    if (validateVertices(bytes, lumps[3], vertex_count)) |detail| return detail;

    const texture_count = validateTextureLump(bytes, lumps[2]) orelse return "BSP texture directory or embedded mip texture payload is malformed";
    if (validateTexinfo(bytes, lumps[6], texinfo_count, texture_count)) |detail| return detail;
    if (validateEdges(bytes, lumps[12], edge_count, vertex_count)) |detail| return detail;
    if (validateSurfedges(bytes, lumps[13], surfedge_count, edge_count)) |detail| return detail;
    if (validateFaces(bytes, lumps, face_count, plane_count, texinfo_count, surfedge_count)) |detail| return detail;
    if (validateNodes(bytes, lumps[5], node_count, plane_count, leaf_count, face_count)) |detail| return detail;
    if (validateClipnodes(bytes, lumps[9], clipnode_count, plane_count)) |detail| return detail;
    if (validateMarksurfaces(bytes, lumps[11], marksurface_count, face_count)) |detail| return detail;
    if (validateLeaves(bytes, lumps, leaf_count, marksurface_count)) |detail| return detail;
    if (validateModels(bytes, lumps, model_count, node_count, clipnode_count, leaf_count, face_count)) |detail| return detail;
    if (validateVisibilityStreams(bytes, lumps, leaf_count, model_count)) |detail| return detail;

    return null;
}

/// Extracts only the BSP's declared worldspawn WAD value and texture headers
/// whose mip offsets show that pixel data is absent from the map. The caller
/// still has to match the declared WAD candidates and validate texture lumps.
/// A null result means the minimum directories/entities could not be safely
/// interpreted; this is intentionally independent of full engine behavior.
pub fn collectResourceReferences(allocator: std.mem.Allocator, bytes: []const u8) !?ResourceReferences {
    if (bytes.len < header_bytes or readU32(bytes, 0) != 30) return null;
    const entity_lump = readLump(bytes, 0) orelse return null;
    const texture_lump = readLump(bytes, 2) orelse return null;
    const entity_bytes = if (entity_lump.length == 0)
        &.{}
    else
        bytes[entity_lump.offset .. entity_lump.offset + entity_lump.length];
    const entities = goldsrc_entities.inspect(entity_bytes);
    if (entities.error_detail != null) return null;
    const model_references = (try goldsrc_entities.collectModelReferences(allocator, entity_bytes)) orelse return null;

    var external: std.ArrayList(ExternalTexture) = .empty;
    if (texture_lump.length != 0) {
        if (texture_lump.length < 4) return null;
        const count_raw = readI32(bytes, texture_lump.offset) orelse return null;
        if (count_raw < 0 or count_raw > 512) return null;
        const count: usize = @intCast(count_raw);
        const directory_bytes = std.math.mul(usize, count, 4) catch return null;
        if (!rangeFits(texture_lump.length, 4, directory_bytes)) return null;

        for (0..count) |index| {
            const raw = readI32(bytes, texture_lump.offset + 4 + index * 4) orelse return null;
            if (raw == -1) continue; // Unused texture slot, not an external name.
            if (raw < 0) return null;
            const header: usize = @intCast(raw);
            if (!rangeFits(texture_lump.length, header, 40)) return null;
            var all_mips_absent = true;
            for (0..4) |mip| {
                const offset = readU32(bytes, texture_lump.offset + header + 24 + mip * 4) orelse return null;
                all_mips_absent = all_mips_absent and offset == 0;
            }
            if (!all_mips_absent) continue;
            var name: [16]u8 = undefined;
            @memcpy(&name, bytes[texture_lump.offset + header ..][0..name.len]);
            try external.append(allocator, .{ .texture_index = index, .name = name });
        }
    }

    return .{
        .worldspawn_count = entities.worldspawn_count,
        .worldspawn_wad_value = entities.worldspawn_wad_value,
        .worldspawn_wad_conflict = entities.worldspawn_wad_conflict,
        .external_textures = try external.toOwnedSlice(allocator),
        .entity_model_references = model_references,
    };
}

fn readLump(bytes: []const u8, index: usize) ?Lump {
    const table_offset = 4 + index * 8;
    const offset_raw = readU32(bytes, table_offset) orelse return null;
    const length_raw = readU32(bytes, table_offset + 4) orelse return null;
    const offset: usize = @intCast(offset_raw);
    const length: usize = @intCast(length_raw);
    if (length != 0 and (offset < header_bytes or !rangeFits(bytes.len, offset, length))) return null;
    return .{ .offset = offset, .length = length };
}

fn validatePlanes(bytes: []const u8, lump: Lump, count: usize) ?[]const u8 {
    for (0..count) |index| {
        const base = lump.offset + index * 20;
        for (0..4) |component| {
            const value = readF32(bytes, base + component * 4) orelse return "BSP plane record is truncated";
            if (!std.math.isFinite(value)) return "BSP plane contains a non-finite normal or distance";
        }
        const kind = readI32(bytes, base + 16) orelse return "BSP plane record is truncated";
        if (kind < 0 or kind > 5) return "BSP plane type is outside the GoldSrc BSP30 range";
    }
    return null;
}

fn validateVertices(bytes: []const u8, lump: Lump, count: usize) ?[]const u8 {
    for (0..count) |index| {
        const base = lump.offset + index * 12;
        for (0..3) |component| {
            const value = readF32(bytes, base + component * 4) orelse return "BSP vertex record is truncated";
            if (!std.math.isFinite(value)) return "BSP vertex contains a non-finite coordinate";
        }
    }
    return null;
}

fn validateTexinfo(bytes: []const u8, lump: Lump, count: usize, texture_count: usize) ?[]const u8 {
    for (0..count) |index| {
        const base = lump.offset + index * 40;
        for (0..8) |component| {
            const value = readF32(bytes, base + component * 4) orelse return "BSP texture-info record is truncated";
            if (!std.math.isFinite(value)) return "BSP texture-info vector contains a non-finite value";
        }
        const texture_index = readI32(bytes, base + 32) orelse return "BSP texture-info record is truncated";
        if (texture_index < 0 or @as(usize, @intCast(texture_index)) >= texture_count) {
            return "BSP texture-info record references a missing mip texture";
        }
    }
    return null;
}

fn validateEdges(bytes: []const u8, lump: Lump, count: usize, vertex_count: usize) ?[]const u8 {
    for (0..count) |index| {
        const base = lump.offset + index * 4;
        for (0..2) |endpoint| {
            const vertex = readU16(bytes, base + endpoint * 2) orelse return "BSP edge record is truncated";
            if (@as(usize, vertex) >= vertex_count) return "BSP edge references a missing vertex";
        }
    }
    return null;
}

fn validateSurfedges(bytes: []const u8, lump: Lump, count: usize, edge_count: usize) ?[]const u8 {
    for (0..count) |index| {
        const value = readI32(bytes, lump.offset + index * 4) orelse return "BSP surfedge record is truncated";
        const edge_index: u64 = if (value < 0) @intCast(-@as(i64, value)) else @intCast(value);
        if (edge_index >= edge_count) return "BSP signed surfedge references a missing edge";
    }
    return null;
}

fn validateFaces(bytes: []const u8, lumps: [lump_count]Lump, count: usize, plane_count: usize, texinfo_count: usize, surfedge_count: usize) ?[]const u8 {
    const lighting_length = lumps[8].length;
    for (0..count) |index| {
        const base = lumps[7].offset + index * 20;
        const plane = readI16(bytes, base) orelse return "BSP face record is truncated";
        const side = readI16(bytes, base + 2) orelse return "BSP face record is truncated";
        const first_edge = readI32(bytes, base + 4) orelse return "BSP face record is truncated";
        const edge_total = readI16(bytes, base + 8) orelse return "BSP face record is truncated";
        const texinfo = readI16(bytes, base + 10) orelse return "BSP face record is truncated";
        const light_offset = readI32(bytes, base + 16) orelse return "BSP face record is truncated";

        if (plane < 0 or @as(usize, @intCast(plane)) >= plane_count or (side != 0 and side != 1)) {
            return "BSP face references an invalid plane or side";
        }
        if (first_edge < 0 or edge_total < 3 or
            !rangeFits(surfedge_count, @intCast(first_edge), @intCast(edge_total)))
        {
            return "BSP face signed-surfedge span is invalid";
        }
        if (texinfo < 0 or @as(usize, @intCast(texinfo)) >= texinfo_count) {
            return "BSP face references missing texture information";
        }
        if (light_offset < -1 or (light_offset >= 0 and @as(usize, @intCast(light_offset)) >= lighting_length)) {
            return "BSP face light-data offset is outside the lighting lump";
        }
    }
    return null;
}

fn validateNodes(bytes: []const u8, lump: Lump, count: usize, plane_count: usize, leaf_count: usize, face_count: usize) ?[]const u8 {
    for (0..count) |index| {
        const base = lump.offset + index * 24;
        const plane = readI32(bytes, base) orelse return "BSP node record is truncated";
        const first_face = readU16(bytes, base + 20) orelse return "BSP node record is truncated";
        const face_total = readU16(bytes, base + 22) orelse return "BSP node record is truncated";
        if (plane < 0 or @as(usize, @intCast(plane)) >= plane_count) return "BSP node references a missing plane";
        if (!rangeFits(face_count, first_face, face_total)) return "BSP node face span is outside the face lump";
        for (0..2) |child_index| {
            const child = readI16(bytes, base + 4 + child_index * 2) orelse return "BSP node record is truncated";
            if (child >= 0) {
                if (@as(usize, @intCast(child)) >= count) return "BSP node references a missing child node";
            } else {
                const leaf_index: usize = @intCast(-@as(i32, child) - 1);
                if (leaf_index >= leaf_count) return "BSP node references a missing negative-index leaf";
            }
        }
    }
    return null;
}

fn validateClipnodes(bytes: []const u8, lump: Lump, count: usize, plane_count: usize) ?[]const u8 {
    for (0..count) |index| {
        const base = lump.offset + index * 8;
        const plane = readI32(bytes, base) orelse return "BSP clipnode record is truncated";
        if (plane < 0 or @as(usize, @intCast(plane)) >= plane_count) return "BSP clipnode references a missing plane";
        for (0..2) |child_index| {
            const child = readI16(bytes, base + 4 + child_index * 2) orelse return "BSP clipnode record is truncated";
            if (child >= 0) {
                if (@as(usize, @intCast(child)) >= count) return "BSP clipnode references a missing clipnode";
            } else if (child < -15) {
                return "BSP clipnode uses a contents code outside the published GoldSrc BSP30 range";
            }
        }
    }
    return null;
}

fn validateMarksurfaces(bytes: []const u8, lump: Lump, count: usize, face_count: usize) ?[]const u8 {
    for (0..count) |index| {
        const face = readU16(bytes, lump.offset + index * 2) orelse return "BSP marksurface record is truncated";
        if (@as(usize, face) >= face_count) return "BSP marksurface references a missing face";
    }
    return null;
}

fn validateLeaves(bytes: []const u8, lumps: [lump_count]Lump, count: usize, marksurface_count: usize) ?[]const u8 {
    for (0..count) |index| {
        const base = lumps[10].offset + index * 28;
        const contents = readI32(bytes, base) orelse return "BSP leaf record is truncated";
        const visibility_offset = readI32(bytes, base + 4) orelse return "BSP leaf record is truncated";
        const first_mark = readU16(bytes, base + 20) orelse return "BSP leaf record is truncated";
        const mark_total = readU16(bytes, base + 22) orelse return "BSP leaf record is truncated";
        if (contents >= 0 or contents < -15) return "BSP leaf contents code is outside the published GoldSrc BSP30 range";
        if (visibility_offset < -1 or (visibility_offset >= 0 and @as(usize, @intCast(visibility_offset)) >= lumps[4].length)) {
            return "BSP leaf visibility offset is outside the visibility lump";
        }
        if (!rangeFits(marksurface_count, first_mark, mark_total)) return "BSP leaf marksurface span is outside the marksurface lump";
    }
    return null;
}

fn validateModels(bytes: []const u8, lumps: [lump_count]Lump, count: usize, node_count: usize, clipnode_count: usize, leaf_count: usize, face_count: usize) ?[]const u8 {
    for (0..count) |index| {
        const base = lumps[14].offset + index * 64;
        for (0..9) |component| {
            const value = readF32(bytes, base + component * 4) orelse return "BSP model record is truncated";
            if (!std.math.isFinite(value)) return "BSP model bounds/origin contain a non-finite value";
        }
        for (0..3) |axis| {
            const minimum = readF32(bytes, base + axis * 4).?;
            const maximum = readF32(bytes, base + 12 + axis * 4).?;
            if (minimum > maximum) return "BSP model bounds have a minimum greater than their maximum";
        }
        const world_node = readI32(bytes, base + 36) orelse return "BSP model record is truncated";
        if (world_node < 0 or @as(usize, @intCast(world_node)) >= node_count) return "BSP model hull zero references a missing BSP node";
        for (1..4) |hull_index| {
            const headnode = readI32(bytes, base + 36 + hull_index * 4) orelse return "BSP model record is truncated";
            if (headnode < -15) return "BSP model hull uses an unknown negative contents code";
            if (headnode >= 0 and @as(usize, @intCast(headnode)) > clipnode_count) {
                return "BSP model hull references a clipnode beyond the permitted empty-hull sentinel";
            }
        }
        const visleafs = readI32(bytes, base + 52) orelse return "BSP model record is truncated";
        const first_face = readI32(bytes, base + 56) orelse return "BSP model record is truncated";
        const face_total = readI32(bytes, base + 60) orelse return "BSP model record is truncated";
        if (visleafs < 0 or @as(usize, @intCast(visleafs)) > leaf_count) return "BSP model visible-leaf count is outside the leaf lump";
        if (first_face < 0 or face_total < 0 or !rangeFits(face_count, @intCast(first_face), @intCast(face_total))) {
            return "BSP model face span is outside the face lump";
        }
    }
    return null;
}

fn validateTextureLump(bytes: []const u8, lump: Lump) ?usize {
    if (lump.length < 4) return null;
    const texture_count_raw = readI32(bytes, lump.offset) orelse return null;
    if (texture_count_raw < 0 or texture_count_raw > 512) return null;
    const texture_count: usize = @intCast(texture_count_raw);
    const directory_bytes = std.math.mul(usize, texture_count, 4) catch return null;
    if (!rangeFits(lump.length, 4, directory_bytes)) return null;

    for (0..texture_count) |index| {
        const entry_offset = lump.offset + 4 + index * 4;
        const texture_offset_raw = readI32(bytes, entry_offset) orelse return null;
        if (texture_offset_raw == -1) continue; // External WAD texture.
        if (texture_offset_raw < 0) return null;
        const texture_offset: usize = @intCast(texture_offset_raw);
        if (!rangeFits(lump.length, texture_offset, 40)) return null;
        const width_raw = readU32(bytes, lump.offset + texture_offset + 16) orelse return null;
        const height_raw = readU32(bytes, lump.offset + texture_offset + 20) orelse return null;
        const width: usize = @intCast(width_raw);
        const height: usize = @intCast(height_raw);
        if (width == 0 or height == 0 or width > 16384 or height > 16384) return null;

        var offsets: [4]usize = undefined;
        var zero_count: usize = 0;
        for (0..4) |level| {
            const mip_offset = readU32(bytes, lump.offset + texture_offset + 24 + level * 4) orelse return null;
            offsets[level] = @intCast(mip_offset);
            if (mip_offset == 0) zero_count += 1;
        }
        if (zero_count == 4) continue; // Header-only texture entry; pixels may be in a WAD.
        if (zero_count != 0) return null;

        var starts: [4]usize = undefined;
        var ends: [4]usize = undefined;
        for (0..4) |level| {
            const mip_offset = offsets[level];
            if (mip_offset < 40) return null;
            const mip_width = @max(@as(usize, 1), width >> @intCast(level));
            const mip_height = @max(@as(usize, 1), height >> @intCast(level));
            const mip_bytes = std.math.mul(usize, mip_width, mip_height) catch return null;
            const start = std.math.add(usize, texture_offset, mip_offset) catch return null;
            if (!rangeFits(lump.length, start, mip_bytes)) return null;
            starts[level] = start;
            ends[level] = start + mip_bytes;
        }
        for (0..4) |left| for (left + 1..4) |right| {
            if (starts[left] < ends[right] and starts[right] < ends[left]) return null;
        };
    }
    return texture_count;
}

fn validateVisibilityStreams(bytes: []const u8, lumps: [lump_count]Lump, leaf_count: usize, model_count: usize) ?[]const u8 {
    const visibility_lump = lumps[4];
    const model_base = lumps[14].offset;
    const world_visleafs = readI32(bytes, model_base + 52) orelse return "BSP world-model visible-leaf count is missing";
    if (world_visleafs < 0) return "BSP world-model visible-leaf count is negative";
    const output_bytes: usize = (@as(usize, @intCast(world_visleafs)) + 7) / 8;

    var offsets: [max_representable_leafs]usize = undefined;
    var offset_count: usize = 0;
    for (0..leaf_count) |index| {
        const raw = readI32(bytes, lumps[10].offset + index * 28 + 4) orelse return "BSP leaf record is truncated";
        if (raw < 0) continue;
        const offset: usize = @intCast(raw);
        if (offset >= visibility_lump.length) return "BSP visibility stream begins outside its lump";
        offsets[offset_count] = offset;
        offset_count += 1;
    }
    if (offset_count == 0 or output_bytes == 0) return null;

    std.mem.sort(usize, offsets[0..offset_count], {}, std.sort.asc(usize));
    var unique_count: usize = 0;
    for (offsets[0..offset_count]) |offset| {
        if (unique_count == 0 or offsets[unique_count - 1] != offset) {
            offsets[unique_count] = offset;
            unique_count += 1;
        }
    }

    for (0..unique_count) |index| {
        const start = offsets[index];
        const end = if (index + 1 < unique_count) offsets[index + 1] else visibility_lump.length;
        if (!decompressesAtLeastOneVisRow(bytes, visibility_lump, start, end, output_bytes)) {
            return "BSP compressed visibility stream is truncated, has a zero-length run, or cannot fill one world PVS row before the next stream";
        }
    }
    _ = model_count;
    return null;
}

fn decompressesAtLeastOneVisRow(bytes: []const u8, lump: Lump, start: usize, end: usize, output_bytes: usize) bool {
    if (start >= end or end > lump.length) return false;
    var input = start;
    var output: usize = 0;
    while (output < output_bytes) {
        if (input >= end) return false;
        const value = bytes[lump.offset + input];
        input += 1;
        if (value != 0) {
            output += 1;
            continue;
        }
        if (input >= end) return false;
        const run = bytes[lump.offset + input];
        input += 1;
        if (run == 0) return false;
        output = std.math.add(usize, output, run) catch return false;
    }
    return true;
}

fn rangeFits(total: usize, start: usize, length: usize) bool {
    return start <= total and length <= total - start;
}

fn readU16(bytes: []const u8, offset: usize) ?u16 {
    if (!rangeFits(bytes.len, offset, 2)) return null;
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn readI16(bytes: []const u8, offset: usize) ?i16 {
    if (!rangeFits(bytes.len, offset, 2)) return null;
    return std.mem.readInt(i16, bytes[offset..][0..2], .little);
}

fn readU32(bytes: []const u8, offset: usize) ?u32 {
    if (!rangeFits(bytes.len, offset, 4)) return null;
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn readI32(bytes: []const u8, offset: usize) ?i32 {
    if (!rangeFits(bytes.len, offset, 4)) return null;
    return std.mem.readInt(i32, bytes[offset..][0..4], .little);
}

fn readF32(bytes: []const u8, offset: usize) ?f32 {
    const bits = readU32(bytes, offset) orelse return null;
    return @bitCast(bits);
}

test "BSP30 cross-lump references and a compressed visibility row validate" {
    var bytes: [124 + 20 + 24 + 28 + 64 + 4 + 4]u8 = [_]u8{0} ** (124 + 20 + 24 + 28 + 64 + 4 + 4);
    std.mem.writeInt(u32, bytes[0..4], 30, .little);

    var cursor: usize = 124;
    const plane_offset = cursor;
    cursor += 20;
    const node_offset = cursor;
    cursor += 24;
    const leaf_offset = cursor;
    cursor += 28;
    const model_offset = cursor;
    cursor += 64;
    const vis_offset = cursor;
    cursor += 4;
    const texture_offset = cursor;

    const offsets = [_]struct { index: usize, start: usize, size: usize }{
        .{ .index = 1, .start = plane_offset, .size = 20 },
        .{ .index = 4, .start = vis_offset, .size = 4 },
        .{ .index = 5, .start = node_offset, .size = 24 },
        .{ .index = 10, .start = leaf_offset, .size = 28 },
        .{ .index = 14, .start = model_offset, .size = 64 },
        .{ .index = 2, .start = texture_offset, .size = 4 },
    };
    for (offsets) |entry| {
        std.mem.writeInt(u32, bytes[4 + entry.index * 8 ..][0..4], @intCast(entry.start), .little);
        std.mem.writeInt(u32, bytes[8 + entry.index * 8 ..][0..4], @intCast(entry.size), .little);
    }

    // One plane, a node whose two negative children identify leaf zero, and
    // one empty solid leaf. The model's hulls end in valid contents codes.
    std.mem.writeInt(u32, bytes[plane_offset..][0..4], 0x3f800000, .little); // normal x = 1
    std.mem.writeInt(i32, bytes[node_offset..][0..4], 0, .little); // plane 0
    std.mem.writeInt(i16, bytes[node_offset + 4 ..][0..2], -1, .little);
    std.mem.writeInt(i16, bytes[node_offset + 6 ..][0..2], -1, .little);
    std.mem.writeInt(i32, bytes[leaf_offset..][0..4], -2, .little); // CONTENTS_SOLID
    std.mem.writeInt(i32, bytes[leaf_offset + 4 ..][0..4], -1, .little);
    std.mem.writeInt(i32, bytes[model_offset + 36 ..][0..4], 0, .little); // hull zero node
    inline for (1..4) |hull| std.mem.writeInt(i32, bytes[model_offset + 36 + hull * 4 ..][0..4], -1, .little);
    std.mem.writeInt(u32, bytes[vis_offset..][0..4], 1, .little); // one literal byte for one visible leaf
    std.mem.writeInt(i32, bytes[texture_offset..][0..4], 0, .little); // empty texture directory

    try std.testing.expectEqual(@as(?[]const u8, null), validate(&bytes));

    std.mem.writeInt(i16, bytes[node_offset + 4 ..][0..2], -2, .little);
    try std.testing.expectEqualStrings("BSP node references a missing negative-index leaf", validate(&bytes).?);
}

test "BSP30 rejects malformed entity-lump key/value structure" {
    var bytes: [124 + 6]u8 = [_]u8{0} ** (124 + 6);
    std.mem.writeInt(u32, bytes[0..4], 30, .little);
    std.mem.writeInt(u32, bytes[4..8], 124, .little);
    std.mem.writeInt(u32, bytes[8..12], 6, .little);
    @memcpy(bytes[124..], "{\"k\"}\x00");
    try std.testing.expectEqualStrings("BSP entity field key has no paired value", validate(&bytes).?);
}

test "BSP resource scan extracts external miptex names and worldspawn WAD list" {
    const entities = "{ \"wad\" \"C:\\\\maps\\\\base.wad;\" \"classname\" \"worldspawn\" }";
    const texture_length = 4 + 4 + 40;
    var bytes: [header_bytes + entities.len + texture_length]u8 = [_]u8{0} ** (header_bytes + entities.len + texture_length);
    std.mem.writeInt(u32, bytes[0..4], 30, .little);
    std.mem.writeInt(u32, bytes[4..8], header_bytes, .little);
    std.mem.writeInt(u32, bytes[8..12], entities.len, .little);
    const texture_offset = header_bytes + entities.len;
    std.mem.writeInt(u32, bytes[20..24], texture_offset, .little);
    std.mem.writeInt(u32, bytes[24..28], texture_length, .little);
    @memcpy(bytes[header_bytes..][0..entities.len], entities);
    std.mem.writeInt(i32, bytes[texture_offset..][0..4], 1, .little);
    std.mem.writeInt(i32, bytes[texture_offset + 4 ..][0..4], 8, .little);
    @memcpy(bytes[texture_offset + 8 ..][0..5], "BRICK");
    const refs = (try collectResourceReferences(std.testing.allocator, &bytes)).?;
    defer std.testing.allocator.free(refs.external_textures);
    try std.testing.expectEqualStrings("C:\\\\maps\\\\base.wad;", refs.worldspawn_wad_value.?);
    try std.testing.expectEqual(@as(usize, 1), refs.worldspawn_count);
    try std.testing.expectEqual(@as(usize, 1), refs.external_textures.len);
    try std.testing.expectEqualStrings("BRICK", std.mem.sliceTo(&refs.external_textures[0].name, 0));
}
