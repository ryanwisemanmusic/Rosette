//! Bounded WAD2/WAD3 archive and GoldSrc texture-lump validation.
//!
//! WAD3 MIPTEX, cached QPIC, and GoldSrc qfont records are checked
//! structurally. Other lump classes and compressed records remain opaque;
//! this module does not claim that an engine can render or load an archive.

const std = @import("std");
const resources = @import("goldsrc_resources.zig");

pub const TextureName = resources.TextureName;

pub const Summary = struct {
    is_wad3: bool = false,
    error_detail: ?[]const u8 = null,
    lump_count: u64 = 0,
    miptex_count: u64 = 0,
    qpic_count: u64 = 0,
    font_count: u64 = 0,
    opaque_count: u64 = 0,
    compressed_count: u64 = 0,
};

const Entry = struct {
    offset: usize,
    disk_size: usize,
    kind: u8,
};

pub fn inspect(bytes: []const u8) Summary {
    var summary = Summary{};
    if (bytes.len < 12) return fail(summary, "header is truncated");
    const is_wad2 = std.mem.eql(u8, bytes[0..4], "WAD2");
    summary.is_wad3 = std.mem.eql(u8, bytes[0..4], "WAD3");
    if (!is_wad2 and !summary.is_wad3) return fail(summary, "WAD2/WAD3 signature is absent");

    const count_raw = readU32(bytes, 4) orelse return fail(summary, "lump count is truncated");
    const directory_raw = readU32(bytes, 8) orelse return fail(summary, "directory offset is truncated");
    const count: usize = @intCast(count_raw);
    const directory: usize = @intCast(directory_raw);
    const directory_bytes = std.math.mul(usize, count, 32) catch return fail(summary, "directory size overflows");
    if (count > 1_000_000 or directory < 12 or !rangeFits(bytes.len, directory, directory_bytes)) {
        return fail(summary, "lump directory is outside the file or overlaps the header");
    }
    const directory_end = directory + directory_bytes;
    summary.lump_count = count_raw;

    for (0..count) |index| {
        const base = directory + index * 32;
        const offset_raw = readU32(bytes, base) orelse return fail(summary, "lump entry is truncated");
        const disk_raw = readU32(bytes, base + 4) orelse return fail(summary, "lump entry is truncated");
        const unpacked_raw = readU32(bytes, base + 8) orelse return fail(summary, "lump entry is truncated");
        const kind = bytes[base + 12];
        const compression = bytes[base + 13];
        const offset: usize = @intCast(offset_raw);
        const disk_size: usize = @intCast(disk_raw);
        const unpacked_size: usize = @intCast(unpacked_raw);

        // Empty marker entries are legal in WAD archives. They have no data
        // range to inspect, but their advertised uncompressed size must also
        // be empty.
        if (disk_size == 0) {
            if (unpacked_size != 0) return fail(summary, "empty lump advertises a non-empty unpacked payload");
            summary.opaque_count += 1;
            continue;
        }
        if (unpacked_size == 0 or offset < 12 or !rangeFits(bytes.len, offset, disk_size)) {
            return fail(summary, "lump payload is outside the file or has an invalid unpacked size");
        }
        const payload_end = offset + disk_size;
        if (offset < directory_end and directory < payload_end) {
            return fail(summary, "lump payload overlaps the directory");
        }

        if (compression != 0) {
            summary.compressed_count += 1;
            summary.opaque_count += 1;
            continue;
        }
        if (disk_size != unpacked_size) return fail(summary, "uncompressed lump has unequal stored and unpacked lengths");

        const entry = Entry{
            .offset = offset,
            .disk_size = disk_size,
            .kind = kind,
        };
        if (!summary.is_wad3) {
            summary.opaque_count += 1;
            continue;
        }

        const payload = bytes[entry.offset .. entry.offset + entry.disk_size];
        switch (entry.kind) {
            0x43 => {
                if (validateMiptex(payload)) |detail| return fail(summary, detail);
                summary.miptex_count += 1;
            },
            0x42 => {
                if (validateQpic(payload)) |detail| return fail(summary, detail);
                summary.qpic_count += 1;
            },
            0x46 => {
                if (validateFont(payload)) |detail| return fail(summary, detail);
                summary.font_count += 1;
            },
            // Decal palettes and vendor-specific lumps have different
            // consumers/layouts. Keep their extents checked but don't infer
            // their internal schema from a type byte alone.
            else => summary.opaque_count += 1,
        }
    }
    return summary;
}

/// Collects WAD3 directory names only for uncompressed type-0x43 MIPTEX
/// entries whose payload passed `inspect`. Compressed/opaque entries are not
/// accepted as proven texture candidates. A null result means the WAD
/// container is malformed or is not WAD3.
pub fn collectMiptexNames(allocator: std.mem.Allocator, bytes: []const u8) !?[]TextureName {
    const summary = inspect(bytes);
    if (summary.error_detail != null or !summary.is_wad3) return null;
    const count_raw = readU32(bytes, 4) orelse return null;
    const directory_raw = readU32(bytes, 8) orelse return null;
    const count: usize = @intCast(count_raw);
    const directory: usize = @intCast(directory_raw);
    if (!rangeFits(bytes.len, directory, count * 32)) return null;

    var names: std.ArrayList(TextureName) = .empty;
    for (0..count) |index| {
        const entry = directory + index * 32;
        if (bytes[entry + 12] != 0x43 or bytes[entry + 13] != 0) continue;
        var name: TextureName = undefined;
        @memcpy(&name, bytes[entry + 16 ..][0..name.len]);
        try names.append(allocator, name);
    }
    return try names.toOwnedSlice(allocator);
}

fn fail(summary: Summary, detail: []const u8) Summary {
    var failed = summary;
    failed.error_detail = detail;
    return failed;
}

fn validateMiptex(payload: []const u8) ?[]const u8 {
    if (payload.len < 40) return "WAD3 MIPTEX header is truncated";
    const width_raw = readU32(payload, 16) orelse return "WAD3 MIPTEX width is truncated";
    const height_raw = readU32(payload, 20) orelse return "WAD3 MIPTEX height is truncated";
    const width: usize = @intCast(width_raw);
    const height: usize = @intCast(height_raw);
    if (width == 0 or height == 0 or width > 16384 or height > 16384) return "WAD3 MIPTEX dimensions are invalid";

    var starts: [4]usize = undefined;
    var ends: [4]usize = undefined;
    for (0..4) |level| {
        const relative_raw = readU32(payload, 24 + level * 4) orelse return "WAD3 MIPTEX mip directory is truncated";
        const relative: usize = @intCast(relative_raw);
        const mip_width = @max(@as(usize, 1), width >> @intCast(level));
        const mip_height = @max(@as(usize, 1), height >> @intCast(level));
        const mip_bytes = std.math.mul(usize, mip_width, mip_height) catch return "WAD3 MIPTEX mip size overflows";
        if (relative < 40 or !rangeFits(payload.len, relative, mip_bytes)) return "WAD3 MIPTEX mip pixels are outside the lump";
        starts[level] = relative;
        ends[level] = relative + mip_bytes;
    }
    for (0..4) |left| for (left + 1..4) |right| {
        if (starts[left] < ends[right] and starts[right] < ends[left]) return "WAD3 MIPTEX mip levels overlap";
    };

    const pixels_end = @max(@max(ends[0], ends[1]), @max(ends[2], ends[3]));
    const palette_count = readU16(payload, pixels_end) orelse return "WAD3 MIPTEX palette count is truncated";
    if (palette_count != 256) return "WAD3 MIPTEX palette is not 256 colors";
    const palette_start = pixels_end + 2;
    const palette_bytes = 256 * 3;
    if (!rangeFits(payload.len, palette_start, palette_bytes)) return "WAD3 MIPTEX RGB palette is truncated";
    if (!validZeroPadding(payload, palette_start + palette_bytes)) return "WAD3 MIPTEX has unexplained trailing bytes after its palette";
    return null;
}

fn validateQpic(payload: []const u8) ?[]const u8 {
    if (payload.len < 10) return "WAD3 cached QPIC header is truncated";
    const width_raw = readU32(payload, 0) orelse return "WAD3 cached QPIC width is truncated";
    const height_raw = readU32(payload, 4) orelse return "WAD3 cached QPIC height is truncated";
    const width: usize = @intCast(width_raw);
    const height: usize = @intCast(height_raw);
    if (width == 0 or height == 0 or width > 16384 or height > 16384) return "WAD3 cached QPIC dimensions are invalid";
    const pixel_bytes = std.math.mul(usize, width, height) catch return "WAD3 cached QPIC pixel size overflows";
    const palette_count_offset = std.math.add(usize, 8, pixel_bytes) catch return "WAD3 cached QPIC pixel offset overflows";
    const palette_count = readU16(payload, palette_count_offset) orelse return "WAD3 cached QPIC indexed pixels are truncated";
    if (palette_count != 256) return "WAD3 cached QPIC palette is not 256 colors";
    const palette_start = palette_count_offset + 2;
    if (!rangeFits(payload.len, palette_start, 256 * 3)) return "WAD3 cached QPIC RGB palette is truncated";
    if (!validZeroPadding(payload, palette_start + 256 * 3)) return "WAD3 cached QPIC has unexplained trailing bytes after its palette";
    return null;
}

fn validateFont(payload: []const u8) ?[]const u8 {
    // Valve's common/qfont.h defines four 32-bit fields followed by 256
    // { int16 startoffset, int16 charwidth } records. The pixel atlas in the
    // installed TFC fonts is 256 pixels wide; height is the qfont header's
    // second field. The qfont width field bounds individual glyph advances.
    const header_size = 16 + 256 * 4;
    if (payload.len < header_size) return "WAD3 qfont header or 256-entry glyph table is truncated";

    const max_glyph_width_raw = readU32(payload, 0) orelse return "WAD3 qfont maximum glyph width is truncated";
    const atlas_height_raw = readU32(payload, 4) orelse return "WAD3 qfont atlas height is truncated";
    const row_count_raw = readU32(payload, 8) orelse return "WAD3 qfont row count is truncated";
    const row_height_raw = readU32(payload, 12) orelse return "WAD3 qfont row height is truncated";
    const max_glyph_width: usize = @intCast(max_glyph_width_raw);
    const atlas_height: usize = @intCast(atlas_height_raw);
    const row_count: usize = @intCast(row_count_raw);
    const row_height: usize = @intCast(row_height_raw);

    if (max_glyph_width == 0 or max_glyph_width > 256 or atlas_height == 0 or atlas_height > 16384 or
        row_count == 0 or row_count > 256 or row_height == 0 or row_height > atlas_height)
    {
        return "WAD3 qfont dimensions or row metrics are outside supported structural bounds";
    }
    const rows_height = std.math.mul(usize, row_count, row_height) catch return "WAD3 qfont row extent overflows";
    if (rows_height > atlas_height) return "WAD3 qfont rows exceed the atlas height";

    const atlas_bytes = std.math.mul(usize, 256, atlas_height) catch return "WAD3 qfont atlas size overflows";
    const palette_count_offset = std.math.add(usize, header_size, atlas_bytes) catch return "WAD3 qfont atlas offset overflows";
    const palette_marker = readU16(payload, palette_count_offset) orelse return "WAD3 qfont atlas or palette marker is truncated";
    const palette_bytes: usize = switch (palette_marker) {
        // Both encodings occur in the installed game data: some font lumps
        // store 256 RGB entries, while others store the equivalent 768 bytes.
        256, 768 => 256 * 3,
        else => return "WAD3 qfont palette marker is neither 256 colors nor 768 RGB bytes",
    };
    const palette_start = palette_count_offset + 2;
    const payload_end = std.math.add(usize, palette_start, palette_bytes) catch return "WAD3 qfont palette extent overflows";
    if (!rangeFits(payload.len, palette_start, palette_bytes)) return "WAD3 qfont RGB palette is truncated";
    if (!validZeroPaddingAtMost(payload, payload_end, 64)) return "WAD3 qfont has excessive or non-zero unexplained bytes after its palette";

    for (0..256) |index| {
        const info_offset = 16 + index * 4;
        const start_raw = readI16(payload, info_offset) orelse return "WAD3 qfont glyph offset is truncated";
        const width_raw = readI16(payload, info_offset + 2) orelse return "WAD3 qfont glyph width is truncated";
        if (width_raw == 0) continue;
        if (start_raw < 0 or width_raw < 0) return "WAD3 qfont glyph has a negative atlas offset or width";
        const start: usize = @intCast(start_raw);
        const glyph_width: usize = @intCast(width_raw);
        if (glyph_width > max_glyph_width) return "WAD3 qfont glyph width exceeds the declared maximum";
        const x = start % 256;
        const y = start / 256;
        if (x + glyph_width > 256 or y + row_height > atlas_height) {
            return "WAD3 qfont glyph rectangle exceeds the indexed atlas";
        }
    }
    return null;
}

fn validZeroPadding(bytes: []const u8, start: usize) bool {
    if (start > bytes.len or bytes.len - start > 3) return false;
    for (bytes[start..]) |byte| if (byte != 0) return false;
    return true;
}

fn validZeroPaddingAtMost(bytes: []const u8, start: usize, max_padding: usize) bool {
    if (start > bytes.len or bytes.len - start > max_padding) return false;
    for (bytes[start..]) |byte| if (byte != 0) return false;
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

test "WAD3 MIPTEX validates all mip levels and the indexed palette" {
    var payload = [_]u8{0} ** 832;
    std.mem.writeInt(u32, payload[16..20], 4, .little);
    std.mem.writeInt(u32, payload[20..24], 4, .little);
    std.mem.writeInt(u32, payload[24..28], 40, .little);
    std.mem.writeInt(u32, payload[28..32], 56, .little);
    std.mem.writeInt(u32, payload[32..36], 60, .little);
    std.mem.writeInt(u32, payload[36..40], 61, .little);
    // 4x4 + 2x2 + 1x1 + 1x1 pixels end at 62; append palette count and RGB.
    payload[62] = 0;
    payload[63] = 1;
    try std.testing.expectEqual(@as(?[]const u8, null), validateMiptex(&payload));
    payload[28] = 55; // overlap mip zero
    try std.testing.expectEqualStrings("WAD3 MIPTEX mip levels overlap", validateMiptex(&payload).?);
}

test "WAD3 cached QPIC validates indexed pixels, palette and padding" {
    var payload = [_]u8{0} ** 780;
    std.mem.writeInt(u32, payload[0..4], 1, .little);
    std.mem.writeInt(u32, payload[4..8], 1, .little);
    payload[8] = 7;
    std.mem.writeInt(u16, payload[9..11], 256, .little);
    try std.testing.expectEqual(@as(?[]const u8, null), validateQpic(&payload));
    std.mem.writeInt(u16, payload[9..11], 255, .little);
    try std.testing.expectEqualStrings("WAD3 cached QPIC palette is not 256 colors", validateQpic(&payload).?);
}

test "WAD3 archive keeps empty font marker opaque" {
    var bytes = [_]u8{0} ** 44;
    @memcpy(bytes[0..4], "WAD3");
    std.mem.writeInt(u32, bytes[4..8], 1, .little);
    std.mem.writeInt(u32, bytes[8..12], 12, .little);
    std.mem.writeInt(u32, bytes[12..16], 44, .little);
    std.mem.writeInt(u32, bytes[16..20], 0, .little);
    std.mem.writeInt(u32, bytes[20..24], 0, .little);
    bytes[24] = 0x46;
    const summary = inspect(&bytes);
    try std.testing.expect(summary.error_detail == null);
    try std.testing.expectEqual(@as(u64, 1), summary.opaque_count);
}

test "WAD3 directory collector returns only bounded MIPTEX names" {
    var bytes = [_]u8{0} ** (12 + 832 + 32);
    @memcpy(bytes[0..4], "WAD3");
    std.mem.writeInt(u32, bytes[4..8], 1, .little);
    std.mem.writeInt(u32, bytes[8..12], 12 + 832, .little);
    // 4x4 miptex with four bounded mip levels and a 256-color palette.
    std.mem.writeInt(u32, bytes[12 + 16 ..][0..4], 4, .little);
    std.mem.writeInt(u32, bytes[12 + 20 ..][0..4], 4, .little);
    std.mem.writeInt(u32, bytes[12 + 24 ..][0..4], 40, .little);
    std.mem.writeInt(u32, bytes[12 + 28 ..][0..4], 56, .little);
    std.mem.writeInt(u32, bytes[12 + 32 ..][0..4], 60, .little);
    std.mem.writeInt(u32, bytes[12 + 36 ..][0..4], 61, .little);
    std.mem.writeInt(u16, bytes[12 + 62 ..][0..2], 256, .little);
    const directory = 12 + 832;
    std.mem.writeInt(u32, bytes[directory..][0..4], 12, .little);
    std.mem.writeInt(u32, bytes[directory + 4 ..][0..4], 832, .little);
    std.mem.writeInt(u32, bytes[directory + 8 ..][0..4], 832, .little);
    bytes[directory + 12] = 0x43;
    @memcpy(bytes[directory + 16 ..][0..5], "BRICK");
    const names = (try collectMiptexNames(std.testing.allocator, &bytes)).?;
    defer std.testing.allocator.free(names);
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("BRICK", resources.nameSlice(&names[0]));
    bytes[directory + 13] = 1;
    const compressed_names = (try collectMiptexNames(std.testing.allocator, &bytes)).?;
    defer std.testing.allocator.free(compressed_names);
    try std.testing.expectEqual(@as(usize, 0), compressed_names.len);
}

test "WAD3 qfont validates glyph rectangles and either observed palette marker" {
    const header_size = 16 + 256 * 4;
    const atlas_bytes = 256 * 4;
    const palette_bytes = 256 * 3;
    const payload_len = header_size + atlas_bytes + 2 + palette_bytes + 2;
    var payload = [_]u8{0} ** payload_len;
    std.mem.writeInt(u32, payload[0..4], 4, .little);
    std.mem.writeInt(u32, payload[4..8], 4, .little);
    std.mem.writeInt(u32, payload[8..12], 1, .little);
    std.mem.writeInt(u32, payload[12..16], 4, .little);
    std.mem.writeInt(i16, payload[16 + 65 * 4 ..][0..2], 0, .little);
    std.mem.writeInt(i16, payload[18 + 65 * 4 ..][0..2], 3, .little);
    const palette_offset = header_size + atlas_bytes;
    std.mem.writeInt(u16, payload[palette_offset..][0..2], 256, .little);
    try std.testing.expectEqual(@as(?[]const u8, null), validateFont(&payload));

    std.mem.writeInt(u16, payload[palette_offset..][0..2], 768, .little);
    try std.testing.expectEqual(@as(?[]const u8, null), validateFont(&payload));

    std.mem.writeInt(i16, payload[16 + 65 * 4 ..][0..2], 1023, .little);
    try std.testing.expectEqualStrings("WAD3 qfont glyph rectangle exceeds the indexed atlas", validateFont(&payload).?);
}

test "WAD3 qfont accepts bounded zero padding and rejects nonzero tails" {
    const header_size = 16 + 256 * 4;
    const atlas_bytes = 256 * 4;
    const palette_offset = header_size + atlas_bytes;
    var payload = [_]u8{0} ** (header_size + atlas_bytes + 2 + 768 + 1);
    std.mem.writeInt(u32, payload[0..4], 4, .little);
    std.mem.writeInt(u32, payload[4..8], 4, .little);
    std.mem.writeInt(u32, payload[8..12], 1, .little);
    std.mem.writeInt(u32, payload[12..16], 4, .little);
    std.mem.writeInt(u16, payload[palette_offset..][0..2], 768, .little);
    payload[payload.len - 1] = 0;
    try std.testing.expectEqual(@as(?[]const u8, null), validateFont(&payload));
    payload[payload.len - 1] = 1;
    try std.testing.expectEqualStrings("WAD3 qfont has excessive or non-zero unexplained bytes after its palette", validateFont(&payload).?);
    payload[payload.len - 1] = 0;
    payload[palette_offset] = 0;
    payload[palette_offset + 1] = 4; // invalid 1024-byte encoding
    try std.testing.expectEqualStrings("WAD3 qfont palette marker is neither 256 colors nor 768 RGB bytes", validateFont(&payload).?);
}
