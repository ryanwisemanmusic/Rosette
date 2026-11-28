//! Bounded structural recognizers used by the offline Mach-O compatibility
//! audit. A structurally valid file is not considered runtime-supported until
//! the target's consumer and Rosette's matching reader are both identified.

const std = @import("std");
const goldsrc_bsp = @import("goldsrc_bsp.zig");
const goldsrc_mdl = @import("goldsrc_mdl.zig");
const goldsrc_nod = @import("goldsrc_nod.zig");
const goldsrc_wad = @import("goldsrc_wad.zig");

pub const Status = enum {
    valid_structure,
    nonconforming_structure,
    malformed_structure,
    recognized_code_unanalyzed,
    recognized_format_unvalidated,
    unknown_format,
};

pub const Finding = struct {
    format: []const u8,
    status: Status,
    detail: []const u8,
    wave_info: ?WaveInfo = null,
    sprite_info: ?SpriteInfo = null,
};

pub const SpriteInfo = struct {
    width: u32,
    height: u32,
    frame_count: u32,
};

pub const WaveInfo = struct {
    format_tag: u16,
    channels: u16,
    samples_per_second: u32,
    average_bytes_per_second: u32,
    block_align: u16,
    bits_per_sample: u16,
    format_chunk_bytes: u32,
    data_bytes: u64,
    pcm_layout_valid: bool,
    missing_odd_chunk_padding: bool = false,
};

const unknown = Finding{ .format = "unknown", .status = .unknown_format, .detail = "no structural recognizer is assigned" };

pub fn inspect(path: []const u8, bytes: []const u8) Finding {
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "\x00\x00\x00\x01Bud1")) return inspectDsStore(bytes);
    const ext = std.ascii.allocLowerString(std.heap.page_allocator, std.fs.path.extension(path)) catch return unknown;
    defer std.heap.page_allocator.free(ext);

    if (std.mem.eql(u8, ext, ".bsp")) return inspectBsp(bytes);
    if (std.mem.eql(u8, ext, ".wad")) return inspectWad(bytes);
    if (std.mem.eql(u8, ext, ".mdl")) return inspectStudioModel(bytes);
    if (std.mem.eql(u8, ext, ".spr")) return inspectSprite(bytes);
    if (std.mem.eql(u8, ext, ".tga")) return inspectTga(bytes);
    if (std.mem.eql(u8, ext, ".wav")) return inspectWav(bytes);
    if (std.mem.eql(u8, ext, ".bmp")) return inspectBmp(bytes);
    if (std.mem.eql(u8, ext, ".jpg") or std.mem.eql(u8, ext, ".jpeg")) return inspectJpeg(bytes);
    if (std.mem.eql(u8, ext, ".gif")) return inspectGif(bytes);
    if (std.mem.eql(u8, ext, ".ico")) return inspectIco(bytes);
    if (std.mem.eql(u8, ext, ".icns")) return inspectIcns(bytes);
    if (std.mem.eql(u8, ext, ".ttf")) return inspectTrueType(bytes);
    if (std.mem.eql(u8, ext, ".avi")) return inspectAvi(bytes);
    if (std.mem.eql(u8, ext, ".webm")) return inspectWebm(bytes);
    if (std.mem.eql(u8, ext, ".mp3")) return inspectMp3(bytes);
    if (std.mem.eql(u8, ext, ".lmp")) return inspectLegacyPicture(path, bytes);
    if (std.mem.eql(u8, ext, ".ds_store")) return inspectDsStore(bytes);
    if (std.mem.eql(u8, ext, ".1") or std.mem.eql(u8, ext, ".2") or std.mem.eql(u8, ext, ".3")) return inspectText(bytes, ext);
    if (std.mem.eql(u8, ext, ".nod")) return inspectNodeGraph(bytes);
    if (std.mem.eql(u8, ext, ".nrp")) return inspectText(bytes, ext);
    if (std.mem.eql(u8, ext, ".exe") or std.mem.eql(u8, ext, ".dll") or
        std.mem.eql(u8, ext, ".asi") or std.mem.eql(u8, ext, ".so") or
        std.mem.eql(u8, ext, ".flt") or std.mem.eql(u8, ext, ".mix"))
    {
        return inspectExecutableContainer(bytes);
    }
    if (std.mem.eql(u8, ext, ".vdf") or std.mem.eql(u8, ext, ".res")) return inspectKeyValues(bytes);
    if (isTextExtension(ext)) return inspectText(bytes, ext);
    return unknown;
}

fn isTextExtension(ext: []const u8) bool {
    const text_extensions = [_][]const u8{
        ".txt", ".cfg",  ".scr",      ".rc",         ".lst", ".sc",     ".inf",  ".qc",
        ".ls",  ".gam",  ".htm",      ".html",       ".sh",  ".log",    ".vert", ".frag",
        ".xml", ".json", ".ini",      ".bat",        ".cmd", ".vmt",    ".vsh",  ".psh",
        ".asm", ".def",  ".manifest", ".properties", ".nut", ".script",
    };
    for (text_extensions) |candidate| if (std.mem.eql(u8, ext, candidate)) return true;
    return false;
}

fn inspectText(bytes: []const u8, ext: []const u8) Finding {
    const is_shader = std.mem.eql(u8, ext, ".vert") or std.mem.eql(u8, ext, ".frag") or
        std.mem.eql(u8, ext, ".vsh") or std.mem.eql(u8, ext, ".psh");
    const format = if (is_shader) "shader source text" else "text/script";
    if (std.unicode.utf8ValidateSlice(bytes)) {
        return valid(format, "UTF-8 is valid; script/configuration directives and Rosette host behavior are not interpreted by this structural check");
    }
    if (utf16Bom(bytes)) |endian| {
        if (validUtf16(bytes, endian)) return valid(format, if (endian == .little)
            "UTF-16LE with BOM is valid; text semantics and Rosette host behavior are not interpreted"
        else
            "UTF-16BE with BOM is valid; text semantics and Rosette host behavior are not interpreted");
        return bad(format, "UTF-16 text has a truncated code unit or invalid surrogate pair");
    }
    if (bytes.len >= 4 and bytes[0] != 0 and bytes[1] == 0 and bytes[2] != 0 and bytes[3] == 0 and validUtf16WithoutBom(bytes, .little)) {
        return result(format, .recognized_format_unvalidated, "BOM-less UTF-16LE pattern is detected and code units are valid; encoding intent and text semantics remain unverified");
    }
    if (bytes.len >= 4 and bytes[0] == 0 and bytes[1] != 0 and bytes[2] == 0 and bytes[3] != 0 and validUtf16WithoutBom(bytes, .big)) {
        return result(format, .recognized_format_unvalidated, "BOM-less UTF-16BE pattern is detected and code units are valid; encoding intent and text semantics remain unverified");
    }
    if (validWindows1252(bytes)) return valid(format, "Windows-1252 single-byte text is structurally decodable; directives and Rosette host behavior are not interpreted");
    return bad(format, "file extension indicates text but bytes are not valid UTF-8, BOM-marked UTF-16, or Windows-1252");
}

fn inspectKeyValues(bytes: []const u8) Finding {
    const format = "Valve KeyValues";
    if (utf16Bom(bytes)) |endian| {
        if (!validUtf16(bytes, endian)) return bad(format, "UTF-16 KeyValues has a truncated code unit or invalid surrogate pair");
        const allocator = std.heap.page_allocator;
        const decoded = decodeUtf16Alloc(allocator, bytes, endian) catch return result(format, .recognized_format_unvalidated, "valid UTF-16 encoding was detected, but normalization allocation failed");
        defer allocator.free(decoded);
        if (!validateKeyValuesWithoutTerminator(decoded)) return bad(format, "UTF-16 KeyValues tokens, key/value pairs, quotes, or braces are unbalanced");
        return valid(format, "UTF-16 KeyValues token stream and object braces are balanced; directives and consumer-specific schema remain unverified");
    }
    const has_utf8_bom = bytes.len >= 3 and std.mem.eql(u8, bytes[0..3], "\xEF\xBB\xBF");
    if (!std.unicode.utf8ValidateSlice(bytes) and !validWindows1252(bytes)) return bad(format, "KeyValues input is not valid UTF-8, BOM-marked UTF-16, or Windows-1252");
    const source = if (has_utf8_bom) bytes[3..] else bytes;
    if (!validateKeyValuesWithoutTerminator(source)) return bad(format, "KeyValues tokens, key/value pairs, quotes, or braces are unbalanced");
    return valid(format, "KeyValues token stream and object braces are balanced; directives and consumer-specific schema remain unverified");
}

fn validateKeyValuesWithoutTerminator(bytes: []const u8) bool {
    var end = bytes.len;
    // Valve resource files in this install use both terminal NUL and NUL
    // followed by a line ending. Trim only terminal padding; embedded NULs
    // remain a structural failure.
    while (end > 0 and (bytes[end - 1] == 0 or std.ascii.isWhitespace(bytes[end - 1]))) end -= 1;
    const source = bytes[0..end];
    if (std.mem.indexOfScalar(u8, source, 0) != null) return false;
    return validateKeyValues(source);
}

fn utf16Bom(bytes: []const u8) ?std.builtin.Endian {
    if (bytes.len < 2) return null;
    if (std.mem.eql(u8, bytes[0..2], "\xFF\xFE")) return .little;
    if (std.mem.eql(u8, bytes[0..2], "\xFE\xFF")) return .big;
    return null;
}

fn readUtf16Unit(bytes: []const u8, offset: usize, endian: std.builtin.Endian) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], endian);
}

fn validUtf16(bytes: []const u8, endian: std.builtin.Endian) bool {
    if (bytes.len < 2 or (bytes.len - 2) % 2 != 0) return false;
    return validateUtf16Units(bytes, 2, endian);
}

fn validUtf16WithoutBom(bytes: []const u8, endian: std.builtin.Endian) bool {
    if (bytes.len == 0 or bytes.len % 2 != 0) return false;
    return validateUtf16Units(bytes, 0, endian);
}

fn validateUtf16Units(bytes: []const u8, start: usize, endian: std.builtin.Endian) bool {
    var offset = start;
    while (offset < bytes.len) : (offset += 2) {
        const unit = readUtf16Unit(bytes, offset, endian);
        if (unit >= 0xD800 and unit <= 0xDBFF) {
            offset += 2;
            if (offset >= bytes.len) return false;
            const low = readUtf16Unit(bytes, offset, endian);
            if (low < 0xDC00 or low > 0xDFFF) return false;
        } else if (unit >= 0xDC00 and unit <= 0xDFFF) {
            return false;
        }
    }
    return true;
}

fn decodeUtf16Alloc(allocator: std.mem.Allocator, bytes: []const u8, endian: std.builtin.Endian) ![]u8 {
    const count = (bytes.len - 2) / 2;
    const units = try allocator.alloc(u16, count);
    defer allocator.free(units);
    for (units, 0..) |*unit, index| unit.* = readUtf16Unit(bytes, 2 + index * 2, endian);
    return std.unicode.utf16LeToUtf8Alloc(allocator, units);
}

fn validWindows1252(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (byte == 0 or byte == 0x81 or byte == 0x8D or byte == 0x8F or byte == 0x90 or byte == 0x9D) return false;
    }
    return true;
}

const KvText = struct {
    value: []const u8,
    line: usize,
};

const KvToken = union(enum) { text: KvText, open, close, eof, invalid };

const KvLexer = struct {
    bytes: []const u8,
    cursor: usize = 0,
    line: usize = 1,

    fn next(self: *KvLexer) KvToken {
        self.skipSpaceAndComments();
        if (self.cursor >= self.bytes.len) return .eof;
        const byte = self.bytes[self.cursor];
        if (byte == '{') {
            self.cursor += 1;
            return .open;
        }
        if (byte == '}') {
            self.cursor += 1;
            return .close;
        }
        const token_line = self.line;
        if (byte == '"') {
            const text = self.skipQuoted() orelse return .invalid;
            return .{ .text = .{ .value = text, .line = token_line } };
        }
        const start = self.cursor;
        while (self.cursor < self.bytes.len) : (self.cursor += 1) {
            const current = self.bytes[self.cursor];
            if (std.ascii.isWhitespace(current) or current == '{' or current == '}' or current == '"') break;
            if (current == '/' and self.cursor + 1 < self.bytes.len and self.bytes[self.cursor + 1] == '/') break;
        }
        if (self.cursor == start) return .invalid;
        return .{ .text = .{ .value = self.bytes[start..self.cursor], .line = token_line } };
    }

    fn skipQuoted(self: *KvLexer) ?[]const u8 {
        self.cursor += 1;
        const start = self.cursor;
        while (self.cursor < self.bytes.len) {
            const byte = self.bytes[self.cursor];
            if (byte == '"') {
                const text = self.bytes[start..self.cursor];
                self.cursor += 1;
                return text;
            }
            if (byte == '\\') {
                if (self.cursor + 1 >= self.bytes.len) return null;
                if (self.bytes[self.cursor + 1] == '\n') self.line += 1;
                self.cursor += 2;
                continue;
            }
            if (byte == '\n') self.line += 1;
            self.cursor += 1;
        }
        return null;
    }

    fn skipSpaceAndComments(self: *KvLexer) void {
        while (self.cursor < self.bytes.len) {
            if (std.ascii.isWhitespace(self.bytes[self.cursor])) {
                if (self.bytes[self.cursor] == '\n') self.line += 1;
                self.cursor += 1;
                continue;
            }
            if (self.bytes[self.cursor] == '/' and self.cursor + 1 < self.bytes.len and self.bytes[self.cursor + 1] == '/') {
                while (self.cursor < self.bytes.len and self.bytes[self.cursor] != '\n') self.cursor += 1;
                continue;
            }
            break;
        }
    }
};

fn validateKeyValues(bytes: []const u8) bool {
    var lexer = KvLexer{ .bytes = bytes };
    var pending_key = false;
    var depth: usize = 0;
    var root_pairs: usize = 0;
    while (true) {
        switch (lexer.next()) {
            .text => {
                if (pending_key) {
                    pending_key = false; // scalar value completes a pair
                    if (depth == 0) root_pairs += 1;
                } else {
                    pending_key = true;
                }
            },
            .open => {
                if (!pending_key or depth == 128) return false;
                pending_key = false;
                if (depth == 0) root_pairs += 1;
                depth += 1;
            },
            .close => {
                if (depth == 0 or pending_key) return false;
                depth -= 1;
            },
            .eof => return depth == 0 and !pending_key and (root_pairs != 0 or bytes.len == 0),
            .invalid => return false,
        }
    }
}

pub const KeyValuePair = struct {
    key: []const u8,
    value: []const u8,
    line: usize,
};

/// Collects scalar pairs for one KeyValues key after the same bounded syntax
/// validator used by the asset recognizer. Returned strings borrow `bytes`.
/// UTF-16 inputs are intentionally rejected here until callers have an explicit
/// decoding policy for their consumer contract.
pub fn collectKeyValuesForKey(allocator: std.mem.Allocator, bytes: []const u8, wanted_key: []const u8) ![]KeyValuePair {
    if (utf16Bom(bytes) != null) return error.UnsupportedEncoding;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidKeyValues;
    var end = bytes.len;
    while (end > 0 and (bytes[end - 1] == 0 or std.ascii.isWhitespace(bytes[end - 1]))) end -= 1;
    const source = bytes[0..end];
    if (std.mem.indexOfScalar(u8, source, 0) != null or !validateKeyValues(source)) return error.InvalidKeyValues;

    var result_pairs: std.ArrayList(KeyValuePair) = .empty;
    var lexer = KvLexer{ .bytes = source };
    var pending_key: ?KvText = null;
    while (true) {
        switch (lexer.next()) {
            .text => |text| {
                if (pending_key) |key| {
                    if (std.ascii.eqlIgnoreCase(key.value, wanted_key)) {
                        try result_pairs.append(allocator, .{ .key = key.value, .value = text.value, .line = key.line });
                    }
                    pending_key = null;
                } else {
                    pending_key = text;
                }
            },
            .open, .close => pending_key = null,
            .eof => break,
            .invalid => return error.InvalidKeyValues,
        }
    }
    return result_pairs.toOwnedSlice(allocator);
}

fn result(format: []const u8, status: Status, detail: []const u8) Finding {
    return .{ .format = format, .status = status, .detail = detail };
}

fn bad(format: []const u8, detail: []const u8) Finding {
    return result(format, .malformed_structure, detail);
}

fn valid(format: []const u8, detail: []const u8) Finding {
    return result(format, .valid_structure, detail);
}

fn le16(bytes: []const u8, offset: usize) ?u16 {
    if (offset > bytes.len or bytes.len - offset < 2) return null;
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn le32(bytes: []const u8, offset: usize) ?u32 {
    if (offset > bytes.len or bytes.len - offset < 4) return null;
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn be16(bytes: []const u8, offset: usize) ?u16 {
    if (offset > bytes.len or bytes.len - offset < 2) return null;
    return std.mem.readInt(u16, bytes[offset..][0..2], .big);
}

fn be32(bytes: []const u8, offset: usize) ?u32 {
    if (offset > bytes.len or bytes.len - offset < 4) return null;
    return std.mem.readInt(u32, bytes[offset..][0..4], .big);
}

fn rangeFits(total: usize, start: usize, length: usize) bool {
    return start <= total and length <= total - start;
}

fn inspectBsp(bytes: []const u8) Finding {
    const format = "GoldSrc BSP";
    if (bytes.len < 124) return bad(format, "header or 15-lump directory is truncated");
    const version = le32(bytes, 0) orelse return bad(format, "missing version");
    if (version != 30) return result(format, .unknown_format, "BSP signature found, but version is not GoldSrc BSP30");
    if (goldsrc_bsp.validate(bytes)) |detail| return bad(format, detail);
    return valid(format, "BSP30 entity token/key-value structure, fixed-record alignment, geometry values, cross-lump references, embedded mip extents, and bounded PVS rows validate; entity schema, palette interpretation, rendering, collision behavior, and runtime loading remain unverified");
}

fn inspectWad(bytes: []const u8) Finding {
    const format = "GoldSrc WAD";
    if (bytes.len < 4 or (!std.mem.eql(u8, bytes[0..4], "WAD2") and !std.mem.eql(u8, bytes[0..4], "WAD3"))) {
        return result(format, .unknown_format, "extension is .wad but WAD2/WAD3 signature is absent");
    }
    const summary = goldsrc_wad.inspect(bytes);
    if (summary.error_detail) |detail| return bad(format, detail);
    if (!summary.is_wad3) return result("WAD2", .recognized_format_unvalidated, "archive header, directory, and stored ranges validate; WAD2 lump semantics and runtime loading remain unverified");
    if (summary.opaque_count != 0 or summary.compressed_count != 0) {
        return result("WAD3", .recognized_format_unvalidated, "archive bounds and recognized MIPTEX/cached QPIC/qfont payloads validate; other/empty/compressed lumps remain opaque and runtime loading is unverified");
    }
    return valid("WAD3", "archive bounds and all MIPTEX/cached QPIC/qfont payloads validate; texture decoding, palette interpretation, and runtime loading remain unverified");
}

fn inspectStudioModel(bytes: []const u8) Finding {
    const format = "GoldSrc studio model";
    if (bytes.len < 76) return bad(format, "IDST header is truncated");
    const is_model = std.mem.eql(u8, bytes[0..4], "IDST");
    const is_sequence_group = std.mem.eql(u8, bytes[0..4], "IDSQ");
    if (!is_model and !is_sequence_group) return result(format, .unknown_format, ".mdl extension has no IDST/IDSQ signature");
    const version = le32(bytes, 4) orelse return bad(format, "missing model version");
    if (version != 10) {
        const declared_length = le32(bytes, 72) orelse return bad(format, "missing declared model length");
        if (declared_length < 76 or declared_length > bytes.len) return bad(format, "declared model length is outside the file");
        return result(format, .recognized_format_unvalidated, "known GoldSrc model signature has a version other than 10; version-specific table layout is not validated");
    }
    const summary = goldsrc_mdl.inspect(bytes);
    if (summary.error_detail) |detail| return bad(format, detail);
    if (is_sequence_group) return result("GoldSrc sequence group", .recognized_format_unvalidated, "IDSQ v10 header and declared length validate; sequence animation records require their parent IDST descriptors and runtime loading remains unverified");
    if (summary.external_animation_sequences != 0 or summary.opaque_deformation_groups != 0 or summary.trailing_bytes != 0) {
        return result(format, .recognized_format_unvalidated, "IDST v10 tables, references, mesh command streams, embedded texture ranges, and local animation runs validate; external sequence groups, deformation payloads, trailing bytes, and runtime decoding remain unverified");
    }
    return valid(format, "IDST v10 tables, references, mesh command streams, embedded texture ranges, and local compressed animation runs validate; engine decoding and rendering remain unverified");
}

fn inspectSprite(bytes: []const u8) Finding {
    const format = "GoldSrc sprite";
    if (bytes.len < 40) return bad(format, "IDSP header is truncated");
    if (!std.mem.eql(u8, bytes[0..4], "IDSP")) return result(format, .unknown_format, ".spr extension has no IDSP signature");
    const version = le32(bytes, 4) orelse return bad(format, "missing sprite version");
    if (version != 2) return result(format, .unknown_format, "IDSP signature found, but version is not GoldSrc sprite v2");
    const sprite_type = le32(bytes, 8) orelse return bad(format, "missing sprite type");
    const texture_format = le32(bytes, 12) orelse return bad(format, "missing sprite texture format");
    const width = le32(bytes, 20) orelse return bad(format, "missing sprite width");
    const height = le32(bytes, 24) orelse return bad(format, "missing sprite height");
    const frames = le32(bytes, 28) orelse return bad(format, "missing sprite frame count");
    if (width == 0 or height == 0 or frames == 0 or width > 16384 or height > 16384) return bad(format, "invalid sprite dimensions or frame count");
    if (sprite_type > 4 or texture_format > 3 or frames > 1_000_000) return bad(format, "sprite type, texture format, or frame count is outside the supported GoldSrc range");

    var cursor: usize = 40;
    // GoldSrc sprite generators may emit a 256-entry RGB palette. The engine
    // format also permits the no-palette variant, so only skip it when the
    // exact palette count marker is present.
    if (le16(bytes, cursor)) |palette_count| {
        if (palette_count == 256) {
            cursor += 2;
            if (!rangeFits(bytes.len, cursor, 256 * 3)) return bad(format, "256-color palette is truncated");
            cursor += 256 * 3;
        }
    }

    var parsed_frames: u32 = 0;
    while (parsed_frames < frames) : (parsed_frames += 1) {
        const frame_kind = le32(bytes, cursor) orelse return bad(format, "frame type is truncated");
        cursor += 4;
        if (frame_kind == 0) {
            cursor = parseSpriteFrame(bytes, cursor) orelse return bad(format, "single-frame header or indexed pixels are truncated");
        } else if (frame_kind == 1) {
            const group_frames = le32(bytes, cursor) orelse return bad(format, "group frame count is truncated");
            cursor += 4;
            if (group_frames == 0 or group_frames > 1_000_000) return bad(format, "group frame count is invalid");
            const intervals_size = std.math.mul(usize, group_frames, 4) catch return bad(format, "group interval table overflows");
            if (!rangeFits(bytes.len, cursor, intervals_size)) return bad(format, "group interval table is truncated");
            cursor += intervals_size;
            for (0..group_frames) |_| {
                cursor = parseSpriteFrame(bytes, cursor) orelse return bad(format, "group frame header or indexed pixels are truncated");
            }
        } else {
            return bad(format, "frame type is neither single nor grouped");
        }
    }
    if (cursor != bytes.len) return result(format, .unknown_format, "IDSP header and frame payloads are valid, but trailing bytes remain unclassified");
    return .{
        .format = format,
        .status = .valid_structure,
        .detail = "IDSP v2 header, optional palette, frame directory, and indexed pixel extents are in bounds; sprite rendering semantics remain unverified",
        .sprite_info = .{ .width = width, .height = height, .frame_count = frames },
    };
}

fn parseSpriteFrame(bytes: []const u8, offset: usize) ?usize {
    if (!rangeFits(bytes.len, offset, 16)) return null;
    const width = le32(bytes, offset + 8) orelse return null;
    const height = le32(bytes, offset + 12) orelse return null;
    if (width == 0 or height == 0 or width > 16384 or height > 16384) return null;
    const pixels = std.math.mul(usize, width, height) catch return null;
    const payload = offset + 16;
    if (!rangeFits(bytes.len, payload, pixels)) return null;
    return payload + pixels;
}

fn inspectTga(bytes: []const u8) Finding {
    const format = "Targa";
    if (bytes.len < 18) return bad(format, "header is truncated");
    const id_length: usize = bytes[0];
    const color_map_type = bytes[1];
    const image_type = bytes[2];
    const width = le16(bytes, 12) orelse return bad(format, "missing width");
    const height = le16(bytes, 14) orelse return bad(format, "missing height");
    const depth = bytes[16];
    if (width == 0 or height == 0) return bad(format, "zero image dimension");
    const rle = image_type == 9 or image_type == 10 or image_type == 11;
    const base_type: u8 = if (rle) image_type - 8 else image_type;
    if (color_map_type > 1 or (base_type != 1 and base_type != 2 and base_type != 3)) return result(format, .unknown_format, "unsupported Targa image or color-map type");
    if ((base_type == 1 and depth != 8 and depth != 16) or
        (base_type == 2 and depth != 15 and depth != 16 and depth != 24 and depth != 32) or
        (base_type == 3 and depth != 8 and depth != 16)) return bad(format, "pixel depth is invalid for the Targa image type");
    var cursor: usize = 18;
    if (!rangeFits(bytes.len, cursor, id_length)) return bad(format, "image identifier is truncated");
    cursor += id_length;
    if (color_map_type == 1) {
        const first = le16(bytes, 3) orelse return bad(format, "truncated color-map descriptor");
        const count = le16(bytes, 5) orelse return bad(format, "truncated color-map descriptor");
        const map_depth = bytes[7];
        if (count == 0 or map_depth == 0 or map_depth > 32) return bad(format, "invalid color-map descriptor");
        const map_bytes = std.math.mul(usize, count, (map_depth + 7) / 8) catch return bad(format, "color-map size overflows");
        if (!rangeFits(bytes.len, cursor, map_bytes)) return bad(format, "color-map payload is truncated");
        cursor += map_bytes;
        if (base_type == 1 and first > std.math.maxInt(u16) - count) return bad(format, "color-map index range overflows");
    } else if (base_type == 1) return bad(format, "indexed image omits its color map");

    const pixels = std.math.mul(usize, width, height) catch return bad(format, "pixel count overflows");
    const pixel_bytes = (depth + 7) / 8;
    if (!rle) {
        const required = std.math.mul(usize, pixels, pixel_bytes) catch return bad(format, "pixel data size overflows");
        if (!rangeFits(bytes.len, cursor, required)) return bad(format, "uncompressed pixels are truncated");
        return valid(format, "Targa header and uncompressed pixel payload are in bounds; image interpretation/runtime texture upload remain unverified");
    }

    var emitted: usize = 0;
    while (emitted < pixels) {
        if (!rangeFits(bytes.len, cursor, 1)) return bad(format, "RLE packet header is truncated");
        const packet = bytes[cursor];
        cursor += 1;
        const run = @as(usize, packet & 0x7f) + 1;
        if (run > pixels - emitted) return bad(format, "RLE packet expands beyond the image dimensions");
        const payload_pixels = if (packet & 0x80 != 0) 1 else run;
        const payload_bytes = std.math.mul(usize, payload_pixels, pixel_bytes) catch return bad(format, "RLE payload size overflows");
        if (!rangeFits(bytes.len, cursor, payload_bytes)) return bad(format, "RLE packet payload is truncated");
        cursor += payload_bytes;
        emitted += run;
    }
    return valid(format, "Targa header and RLE packet stream cover exactly the declared pixels; runtime texture upload remains unverified");
}

fn inspectWav(bytes: []const u8) Finding {
    const format = "RIFF/WAVE";
    if (bytes.len < 12) return bad(format, "RIFF/WAVE header is truncated");
    if (!std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) return result(format, .unknown_format, "WAV extension has no RIFF/WAVE signature");
    const riff_size = le32(bytes, 4) orelse return bad(format, "missing RIFF size");
    const riff_end = std.math.add(usize, 8, riff_size) catch return bad(format, "RIFF extent overflows");
    if (riff_end > bytes.len or riff_end < 12) return bad(format, "RIFF extent lies outside the file");
    var cursor: usize = 12;
    var has_fmt = false;
    var has_data = false;
    var missing_odd_chunk_padding = false;
    var format_tag: u16 = 0;
    var channels: u16 = 0;
    var samples_per_second: u32 = 0;
    var average_bytes_per_second: u32 = 0;
    var block_align: u16 = 0;
    var bits_per_sample: u16 = 0;
    var format_chunk_bytes: u32 = 0;
    var data_bytes: u64 = 0;
    while (cursor < riff_end) {
        if (!rangeFits(riff_end, cursor, 8)) return bad(format, "trailing bytes cannot form a complete RIFF chunk header");
        const chunk_size = le32(bytes, cursor + 4) orelse return bad(format, "truncated RIFF chunk header");
        const payload_start = cursor + 8;
        if (!rangeFits(riff_end, payload_start, chunk_size)) return bad(format, "RIFF chunk payload exceeds the declared container");
        if (std.mem.eql(u8, bytes[cursor..][0..4], "fmt ")) {
            if (chunk_size < 16) return bad(format, "WAVE fmt chunk is shorter than PCM base fields");
            if (has_fmt) return result(format, .nonconforming_structure, "WAVE contains multiple fmt chunks; the active stream format is ambiguous");
            format_tag = le16(bytes, payload_start) orelse return bad(format, "WAVE format tag is truncated");
            channels = le16(bytes, payload_start + 2) orelse return bad(format, "WAVE channel count is truncated");
            samples_per_second = le32(bytes, payload_start + 4) orelse return bad(format, "WAVE sample rate is truncated");
            average_bytes_per_second = le32(bytes, payload_start + 8) orelse return bad(format, "WAVE average byte rate is truncated");
            block_align = le16(bytes, payload_start + 12) orelse return bad(format, "WAVE block alignment is truncated");
            bits_per_sample = le16(bytes, payload_start + 14) orelse return bad(format, "WAVE sample width is truncated");
            if (chunk_size == 17) return bad(format, "WAVE fmt chunk ends in a partial extension-size field");
            if (chunk_size >= 18) {
                const extension_bytes = le16(bytes, payload_start + 16) orelse return bad(format, "WAVE fmt extension-size field is truncated");
                if (extension_bytes > chunk_size - 18) return bad(format, "WAVE fmt extension exceeds its chunk extent");
                if (format_tag == 1 and extension_bytes != 0) return result(format, .nonconforming_structure, "PCM WAVE fmt chunk declares a nonempty codec extension");
            }
            format_chunk_bytes = chunk_size;
            has_fmt = true;
        } else if (std.mem.eql(u8, bytes[cursor..][0..4], "data")) {
            data_bytes = std.math.add(u64, data_bytes, chunk_size) catch return bad(format, "combined WAVE data extent overflows");
            has_data = true;
        }
        const padded = @as(usize, chunk_size) + (chunk_size & 1);
        const payload_end = payload_start + @as(usize, chunk_size);
        if (chunk_size & 1 != 0 and rangeFits(riff_end, payload_start, padded)) {
            const next_chunk_at_payload_end = looksLikeChunkHeader(bytes, riff_end, payload_end);
            const next_chunk_after_pad = looksLikeChunkHeader(bytes, riff_end, payload_end + 1);
            if (next_chunk_at_payload_end and !next_chunk_after_pad) {
                missing_odd_chunk_padding = true;
                cursor = payload_end;
            } else {
                cursor = payload_start + padded;
            }
        } else if (chunk_size & 1 != 0 and payload_end == riff_end) {
            // Several shipped GoldSrc sound files end at the odd-sized data
            // payload without a final RIFF pad byte. Preserve that distinction
            // so the audit reports a legacy nonconformance, not bad extents.
            missing_odd_chunk_padding = true;
            cursor = payload_end;
        } else {
            if (!rangeFits(riff_end, payload_start, padded)) return bad(format, "RIFF chunk padding exceeds the declared container");
            cursor = payload_start + padded;
        }
    }
    if (!has_fmt or !has_data) return bad(format, "WAVE stream is missing fmt or data chunk");
    var info = WaveInfo{
        .format_tag = format_tag,
        .channels = channels,
        .samples_per_second = samples_per_second,
        .average_bytes_per_second = average_bytes_per_second,
        .block_align = block_align,
        .bits_per_sample = bits_per_sample,
        .format_chunk_bytes = format_chunk_bytes,
        .data_bytes = data_bytes,
        .pcm_layout_valid = false,
        .missing_odd_chunk_padding = missing_odd_chunk_padding,
    };
    if (format_tag == 1) {
        if (channels == 0 or samples_per_second == 0 or bits_per_sample == 0 or block_align == 0 or average_bytes_per_second == 0) {
            return .{
                .format = format,
                .status = .malformed_structure,
                .detail = "PCM WAVE format has a zero channel, rate, width, alignment, or byte-rate field",
                .wave_info = info,
            };
        }
        const bytes_per_sample = (@as(u64, bits_per_sample) + 7) / 8;
        const expected_align = std.math.mul(u64, channels, bytes_per_sample) catch return bad(format, "PCM WAVE expected block alignment overflows");
        const expected_rate = std.math.mul(u64, samples_per_second, expected_align) catch return bad(format, "PCM WAVE expected byte rate overflows");
        if (expected_align != block_align or expected_rate != average_bytes_per_second or data_bytes % block_align != 0) {
            return .{
                .format = format,
                .status = .nonconforming_structure,
                .detail = "PCM WAVE block alignment, average byte rate, or data-frame extent disagrees with its format fields",
                .wave_info = info,
            };
        }
        info.pcm_layout_valid = true;
    }
    if (missing_odd_chunk_padding) return .{
        .format = format,
        .status = .nonconforming_structure,
        .detail = "WAVE chunks are traversable but one odd-sized chunk omits the RIFF pad byte; codec and Rosette audio-path support remain unverified",
        .wave_info = info,
    };
    return .{
        .format = format,
        .status = .valid_structure,
        .detail = "RIFF chunk extents and WAVE format fields validate; audio decoding and Rosette playback remain unverified",
        .wave_info = info,
    };
}

fn looksLikeChunkHeader(bytes: []const u8, riff_end: usize, offset: usize) bool {
    if (!rangeFits(riff_end, offset, 8)) return false;
    const id = bytes[offset .. offset + 4];
    for (id) |byte| {
        if (byte < 0x20 or byte > 0x7e) return false;
    }
    const chunk_size = le32(bytes, offset + 4) orelse return false;
    return chunk_size <= riff_end - (offset + 8);
}

fn inspectBmp(bytes: []const u8) Finding {
    const format = "BMP";
    if (bytes.len < 26) return bad(format, "BMP header is truncated");
    if (!std.mem.eql(u8, bytes[0..2], "BM")) return result(format, .unknown_format, "BMP extension has no BM signature");
    const declared_size = le32(bytes, 2) orelse return bad(format, "missing declared BMP size");
    const pixel_offset = le32(bytes, 10) orelse return bad(format, "missing pixel offset");
    const dib_size = le32(bytes, 14) orelse return bad(format, "missing DIB header size");
    if (dib_size < 12 or !rangeFits(bytes.len, 14, dib_size)) return bad(format, "DIB header is too short or truncated");
    if (declared_size > bytes.len or declared_size < pixel_offset or pixel_offset > bytes.len) return bad(format, "declared size or pixel offset is outside the file");
    if (dib_size >= 40) {
        const width = le32(bytes, 18) orelse return bad(format, "missing bitmap width");
        const height = le32(bytes, 22) orelse return bad(format, "missing bitmap height");
        if (width == 0 or height == 0) return bad(format, "invalid bitmap dimensions");
    }
    return valid(format, "BMP and DIB headers and pixel offset are in bounds; pixel compression and runtime image decoding remain unverified");
}

fn inspectNodeGraph(bytes: []const u8) Finding {
    const format = "GoldSrc node graph candidate";
    const summary = goldsrc_nod.inspect(bytes);
    if (summary.error_detail) |detail| return bad(format, detail);
    if (!summary.supported_version) return result(format, .recognized_format_unvalidated, "node graph version word is present but does not match the validated version-16 layout");
    if (summary.trailing_bytes != 0) return result(format, .nonconforming_structure, "version-16 nodes, links, spatial ranges, routes, and saved hash table validate, but trailing bytes follow the declared graph payload");
    return valid(format, "version-16 node/link ownership, spatial lookup tables, compressed route tables and their next-hop edges, and CRC-probed link hash table validate; serialized pointer fixups and engine runtime use remain unverified");
}

fn inspectJpeg(bytes: []const u8) Finding {
    const format = "JPEG";
    if (bytes.len < 4 or !std.mem.eql(u8, bytes[0..2], "\xFF\xD8")) return result(format, .unknown_format, "JPEG extension has no start-of-image marker");
    var cursor: usize = 2;
    var saw_frame = false;
    var saw_scan = false;
    var saw_eoi = false;
    while (cursor < bytes.len) {
        if (bytes[cursor] != 0xFF) return bad(format, "marker stream contains a byte outside entropy-coded data");
        while (cursor < bytes.len and bytes[cursor] == 0xFF) cursor += 1;
        if (cursor >= bytes.len) return bad(format, "marker prefix is truncated");
        const marker = bytes[cursor];
        cursor += 1;
        if (marker == 0x00 or marker == 0xD8) return bad(format, "unexpected stuffed byte or nested start-of-image marker");
        if (marker == 0xD9) {
            saw_eoi = true;
            break;
        }
        if (marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7)) continue;
        const segment_length = be16(bytes, cursor) orelse return bad(format, "marker segment length is truncated");
        if (segment_length < 2 or !rangeFits(bytes.len, cursor, segment_length)) return bad(format, "marker segment lies outside the file");
        const segment_start = cursor + 2;
        const segment_end = cursor + segment_length;
        if (isJpegFrameMarker(marker)) {
            if (segment_length < 8) return bad(format, "frame header is shorter than its fixed fields");
            const height = be16(bytes, segment_start + 1) orelse return bad(format, "frame height is truncated");
            const width = be16(bytes, segment_start + 3) orelse return bad(format, "frame width is truncated");
            const components = bytes[segment_start + 5];
            if (height == 0 or width == 0 or components == 0 or segment_length != 8 + @as(u16, components) * 3) return bad(format, "frame dimensions or component table are inconsistent");
            saw_frame = true;
        }
        if (marker == 0xDA) {
            if (segment_length < 6) return bad(format, "scan header is shorter than its fixed fields");
            const component_count = bytes[segment_start];
            if (component_count == 0 or segment_length != 6 + @as(u16, component_count) * 2) return bad(format, "scan component table is inconsistent");
            saw_scan = true;
            cursor = segment_end;
            while (cursor < bytes.len) {
                if (bytes[cursor] != 0xFF) {
                    cursor += 1;
                    continue;
                }
                if (cursor + 1 >= bytes.len) return bad(format, "entropy data ends in a truncated marker prefix");
                const next = bytes[cursor + 1];
                if (next == 0x00 or (next >= 0xD0 and next <= 0xD7)) {
                    cursor += 2;
                    continue;
                }
                break;
            }
            continue;
        }
        cursor = segment_end;
    }
    if (!saw_frame or !saw_scan or !saw_eoi) return bad(format, "JPEG is missing a frame, image scan, or end-of-image marker");
    if (cursor != bytes.len) return result(format, .recognized_format_unvalidated, "JPEG marker/scan extents are bounded but bytes follow the end-of-image marker");
    return valid(format, "JPEG marker segments, dimensions, scan extents, and end marker are bounded; entropy decoding, color transforms, and image API support remain unverified");
}

fn isJpegFrameMarker(marker: u8) bool {
    return (marker >= 0xC0 and marker <= 0xC3) or (marker >= 0xC5 and marker <= 0xC7) or
        (marker >= 0xC9 and marker <= 0xCB) or (marker >= 0xCD and marker <= 0xCF);
}

fn inspectGif(bytes: []const u8) Finding {
    const format = "GIF";
    if (bytes.len < 13 or (!std.mem.eql(u8, bytes[0..6], "GIF87a") and !std.mem.eql(u8, bytes[0..6], "GIF89a"))) return result(format, .unknown_format, "GIF extension has no GIF87a/GIF89a header");
    const width = le16(bytes, 6) orelse return bad(format, "logical screen width is truncated");
    const height = le16(bytes, 8) orelse return bad(format, "logical screen height is truncated");
    if (width == 0 or height == 0) return bad(format, "logical screen dimensions are zero");
    const packed_flags = bytes[10];
    var cursor: usize = 13;
    if (packed_flags & 0x80 != 0) {
        const table_size: usize = 3 * (@as(usize, 1) << @as(u4, @intCast((packed_flags & 7) + 1)));
        if (!rangeFits(bytes.len, cursor, table_size)) return bad(format, "global color table is truncated");
        cursor += table_size;
    }
    var image_count: usize = 0;
    while (cursor < bytes.len) {
        const introducer = bytes[cursor];
        cursor += 1;
        if (introducer == 0x3B) {
            if (image_count == 0) return bad(format, "GIF trailer occurs before an image descriptor");
            if (cursor != bytes.len) return result(format, .recognized_format_unvalidated, "GIF subblocks and image descriptors are bounded but bytes follow the trailer");
            return valid(format, "GIF logical screen, color tables, extension/image subblocks, and trailer are bounded; LZW decoding and animation behavior remain unverified");
        }
        if (introducer == 0x21) {
            if (!rangeFits(bytes.len, cursor, 1)) return bad(format, "extension label is truncated");
            cursor += 1;
            cursor = skipGifSubBlocks(bytes, cursor) orelse return bad(format, "extension subblock chain is truncated");
            continue;
        }
        if (introducer != 0x2C) return bad(format, "unexpected byte in GIF block stream");
        if (!rangeFits(bytes.len, cursor, 9)) return bad(format, "image descriptor is truncated");
        const image_width = le16(bytes, cursor + 4) orelse return bad(format, "image width is truncated");
        const image_height = le16(bytes, cursor + 6) orelse return bad(format, "image height is truncated");
        const image_packed = bytes[cursor + 8];
        if (image_width == 0 or image_height == 0) return bad(format, "image frame dimensions are zero");
        cursor += 9;
        if (image_packed & 0x80 != 0) {
            const table_size: usize = 3 * (@as(usize, 1) << @as(u4, @intCast((image_packed & 7) + 1)));
            if (!rangeFits(bytes.len, cursor, table_size)) return bad(format, "local color table is truncated");
            cursor += table_size;
        }
        if (cursor >= bytes.len or bytes[cursor] < 2 or bytes[cursor] > 8) return bad(format, "LZW minimum code size is missing or outside the GIF range");
        cursor = skipGifSubBlocks(bytes, cursor + 1) orelse return bad(format, "image data subblock chain is truncated");
        image_count += 1;
    }
    return bad(format, "GIF trailer is missing");
}

fn skipGifSubBlocks(bytes: []const u8, start: usize) ?usize {
    var cursor = start;
    while (cursor < bytes.len) {
        const size: usize = bytes[cursor];
        cursor += 1;
        if (size == 0) return cursor;
        if (!rangeFits(bytes.len, cursor, size)) return null;
        cursor += size;
    }
    return null;
}

fn inspectIco(bytes: []const u8) Finding {
    const format = "Windows icon/cursor directory";
    if (bytes.len < 6) return bad(format, "ICONDIR header is truncated");
    const reserved = le16(bytes, 0) orelse return bad(format, "reserved header field is truncated");
    const kind = le16(bytes, 2) orelse return bad(format, "icon type is truncated");
    const count = le16(bytes, 4) orelse return bad(format, "image count is truncated");
    if (reserved != 0 or (kind != 1 and kind != 2) or count == 0) return bad(format, "reserved field, icon/cursor type, or image count is invalid");
    const table_size = std.math.mul(usize, count, 16) catch return bad(format, "directory size overflows");
    const payload_start = 6 + table_size;
    if (!rangeFits(bytes.len, 6, table_size)) return bad(format, "image directory is truncated");
    for (0..count) |index| {
        const entry = 6 + index * 16;
        const image_size = le32(bytes, entry + 8) orelse return bad(format, "image byte count is truncated");
        const image_offset = le32(bytes, entry + 12) orelse return bad(format, "image offset is truncated");
        if (bytes[entry + 3] != 0 or image_size == 0 or image_offset < payload_start or !rangeFits(bytes.len, image_offset, image_size)) return bad(format, "image entry reserved byte or payload extent is invalid");
    }
    return valid(format, "ICONDIR and every embedded image range are bounded; image bitmap/PNG semantics and platform icon handling remain unverified");
}

fn inspectIcns(bytes: []const u8) Finding {
    const format = "Apple ICNS icon";
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..4], "icns")) return result(format, .unknown_format, "ICNS extension has no icns container signature");
    const declared = be32(bytes, 4) orelse return bad(format, "container length is truncated");
    if (declared < 8 or declared > bytes.len) return bad(format, "declared ICNS container range is outside the file");
    var cursor: usize = 8;
    while (cursor < declared) {
        if (!rangeFits(declared, cursor, 8)) return bad(format, "ICNS chunk header is truncated");
        const chunk_length = be32(bytes, cursor + 4) orelse return bad(format, "ICNS chunk length is truncated");
        if (chunk_length < 8 or !rangeFits(declared, cursor, chunk_length)) return bad(format, "ICNS chunk range is outside the declared container");
        cursor += chunk_length;
    }
    if (cursor != declared) return bad(format, "ICNS chunk boundaries do not end at the container extent");
    if (declared != bytes.len) return result(format, .recognized_format_unvalidated, "ICNS chunk directory is bounded but trailing file bytes remain");
    return valid(format, "ICNS chunk stream and declared container size are bounded; embedded image decoders and Cocoa icon consumption remain unverified");
}

fn inspectTrueType(bytes: []const u8) Finding {
    const format = "TrueType/OpenType font";
    if (bytes.len < 12) return bad(format, "sfnt header is truncated");
    const signature = be32(bytes, 0) orelse return bad(format, "sfnt signature is truncated");
    if (signature != 0x00010000 and signature != 0x4F54544F and signature != 0x74727565 and signature != 0x74797031) return result(format, .unknown_format, "font extension has an unrecognized sfnt signature");
    const tables = be16(bytes, 4) orelse return bad(format, "table count is truncated");
    if (tables == 0 or tables > 4096) return bad(format, "sfnt table count is zero or exceeds the audit limit");
    const directory_size = std.math.mul(usize, tables, 16) catch return bad(format, "table directory size overflows");
    if (!rangeFits(bytes.len, 12, directory_size)) return bad(format, "sfnt table directory is truncated");
    for (0..tables) |index| {
        const entry = 12 + index * 16;
        const offset = be32(bytes, entry + 8) orelse return bad(format, "font table offset is truncated");
        const length = be32(bytes, entry + 12) orelse return bad(format, "font table length is truncated");
        if (!rangeFits(bytes.len, offset, length)) return bad(format, "font table payload escapes the file");
    }
    return valid(format, "sfnt header, table directory, and all table payload extents are bounded; glyph/metrics validation and font rendering remain unverified");
}

fn inspectAvi(bytes: []const u8) Finding {
    const format = "RIFF/AVI";
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "AVI ")) return result(format, .unknown_format, "AVI extension has no RIFF/AVI signature");
    const riff_size = le32(bytes, 4) orelse return bad(format, "RIFF size field is truncated");
    const riff_end = std.math.add(usize, 8, riff_size) catch return bad(format, "RIFF extent overflows");
    if (riff_end < 12 or riff_end > bytes.len) return bad(format, "RIFF/AVI extent is outside the file");
    var facts = AviFacts{};
    if (!validateRiffChunks(bytes, 12, riff_end, &facts, 0)) return bad(format, "AVI child chunk or LIST extent is truncated or misaligned");
    if (!facts.saw_header_list or !facts.saw_movie_list or !facts.saw_main_header or !facts.saw_stream_header or !facts.saw_stream_format) {
        return result(format, .recognized_format_unvalidated, "RIFF/AVI chunk bounds are valid but the expected hdrl/movi and stream metadata chunks are incomplete");
    }
    if (riff_end != bytes.len) return result(format, .recognized_format_unvalidated, "RIFF/AVI chunk ranges are bounded but bytes follow the declared RIFF extent");
    return valid(format, "RIFF/AVI chunk and nested LIST extents are bounded; stream codec, index, timing, and playback support remain unverified");
}

const AviFacts = struct {
    saw_header_list: bool = false,
    saw_movie_list: bool = false,
    saw_main_header: bool = false,
    saw_stream_header: bool = false,
    saw_stream_format: bool = false,
};

fn validateRiffChunks(bytes: []const u8, start: usize, end: usize, facts: *AviFacts, depth: usize) bool {
    if (depth > 16) return false;
    var cursor = start;
    while (cursor < end) {
        if (!rangeFits(end, cursor, 8)) return false;
        const size = le32(bytes, cursor + 4) orelse return false;
        const payload = cursor + 8;
        if (!rangeFits(end, payload, size)) return false;
        if (std.mem.eql(u8, bytes[cursor..][0..4], "LIST")) {
            if (size < 4) return false;
            const list_type = bytes[payload..][0..4];
            if (std.mem.eql(u8, list_type, "hdrl")) facts.saw_header_list = true;
            if (std.mem.eql(u8, list_type, "movi")) facts.saw_movie_list = true;
            if (!validateRiffChunks(bytes, payload + 4, payload + size, facts, depth + 1)) return false;
        } else if (std.mem.eql(u8, bytes[cursor..][0..4], "avih")) {
            facts.saw_main_header = true;
        } else if (std.mem.eql(u8, bytes[cursor..][0..4], "strh")) {
            facts.saw_stream_header = true;
        } else if (std.mem.eql(u8, bytes[cursor..][0..4], "strf")) {
            facts.saw_stream_format = true;
        }
        const padded_size = @as(usize, size) + (size & 1);
        if (!rangeFits(end, payload, padded_size)) return false;
        cursor = payload + padded_size;
    }
    return cursor == end;
}

fn inspectWebm(bytes: []const u8) Finding {
    const format = "EBML/Matroska/WebM";
    if (bytes.len < 5 or !std.mem.eql(u8, bytes[0..4], "\x1A\x45\xDF\xA3")) return result(format, .unknown_format, "WebM extension has no EBML header signature");
    const header = readEbmlVint(bytes, 4, false) orelse return bad(format, "EBML header size VINT is truncated or invalid");
    if (header.length == 0 or !rangeFits(bytes.len, 4 + header.length, header.value)) return bad(format, "EBML header payload is outside the file");
    const header_end = 4 + header.length + header.value;
    if (header_end >= bytes.len) return bad(format, "EBML header has no following segment element");
    const segment_id = readEbmlVint(bytes, header_end, true) orelse return bad(format, "Matroska segment ID is truncated");
    if (segment_id.value != 0x18538067) return result(format, .recognized_format_unvalidated, "EBML header is bounded but the following top-level element is not a Matroska Segment");
    const segment_size = readEbmlVint(bytes, header_end + segment_id.length, false) orelse return bad(format, "Matroska segment size VINT is truncated");
    const segment_payload = header_end + segment_id.length + segment_size.length;
    if (!segment_size.unknown_size and !rangeFits(bytes.len, segment_payload, segment_size.value)) return bad(format, "Matroska segment extent is outside the file");
    return result(format, .recognized_format_unvalidated, "EBML header and Matroska Segment extent are bounded; nested EBML schema, codecs, and playback support remain unverified");
}

const EbmlVint = struct { value: usize, length: usize, unknown_size: bool = false };

fn readEbmlVint(bytes: []const u8, offset: usize, preserve_marker: bool) ?EbmlVint {
    if (offset >= bytes.len or bytes[offset] == 0) return null;
    var mask: u8 = 0x80;
    var length: usize = 1;
    while (bytes[offset] & mask == 0) : (length += 1) {
        mask >>= 1;
        if (mask == 0 or length >= 8) return null;
    }
    if (!rangeFits(bytes.len, offset, length)) return null;
    var value: usize = if (preserve_marker) bytes[offset] else bytes[offset] & (mask - 1);
    for (1..length) |index| value = (value << 8) | bytes[offset + index];
    const value_bits = length * 7;
    const unknown_size = !preserve_marker and value_bits < @bitSizeOf(usize) and value == (@as(usize, 1) << @intCast(value_bits)) - 1;
    return .{ .value = value, .length = length, .unknown_size = unknown_size };
}

fn inspectMp3(bytes: []const u8) Finding {
    const format = "MPEG Layer III audio";
    if (bytes.len < 4) return bad(format, "MP3 file is too short for a frame header");
    var cursor: usize = 0;
    if (std.mem.startsWith(u8, bytes, "ID3")) {
        if (bytes.len < 10) return bad(format, "ID3v2 header is truncated");
        const major = bytes[3];
        if (major < 2 or major > 4 or bytes[4] == 0xFF or bytes[5] & 0x0F != 0) return bad(format, "ID3v2 revision or reserved header flags are invalid");
        var tag_size: usize = 0;
        for (bytes[6..10]) |byte| {
            if (byte & 0x80 != 0) return bad(format, "ID3v2 tag size is not synchsafe");
            tag_size = (tag_size << 7) | byte;
        }
        const footer_size: usize = if (major == 4 and bytes[5] & 0x10 != 0) 10 else 0;
        const total = std.math.add(usize, 10 + footer_size, tag_size) catch return bad(format, "ID3v2 extent overflows");
        if (!rangeFits(bytes.len, 0, total)) return bad(format, "ID3v2 tag extent is outside the file");
        if (footer_size != 0 and !std.mem.eql(u8, bytes[10 + tag_size ..][0..3], "3DI")) return bad(format, "ID3v2.4 footer marker is missing");
        cursor = total;
    }
    var end = bytes.len;
    if (end >= cursor + 128 and std.mem.eql(u8, bytes[end - 128 .. end - 125], "TAG")) end -= 128;
    var frame_count: usize = 0;
    while (cursor < end) {
        const frame_size = mp3FrameSize(bytes, cursor) orelse {
            if (frame_count == 0) return bad(format, "audio payload has no bounded MPEG audio frame header");
            return result(format, .recognized_format_unvalidated, "ID3 tag and initial MPEG frames are bounded, but a later byte range is not a frame or recognized trailer");
        };
        if (!rangeFits(end, cursor, frame_size)) return bad(format, "MPEG audio frame extent is truncated");
        cursor += frame_size;
        frame_count += 1;
    }
    if (frame_count == 0) return bad(format, "file contains no MPEG audio frames");
    return valid(format, "ID3 tag and contiguous MPEG frame extents are bounded; Huffman/audio decoding and platform playback support remain unverified");
}

fn mp3FrameSize(bytes: []const u8, offset: usize) ?usize {
    if (!rangeFits(bytes.len, offset, 4)) return null;
    const word = be32(bytes, offset) orelse return null;
    if ((word >> 21) & 0x7FF != 0x7FF) return null;
    const version = (word >> 19) & 3;
    const layer = (word >> 17) & 3;
    const bitrate_index = (word >> 12) & 15;
    const sample_index = (word >> 10) & 3;
    if (version == 1 or layer == 0 or bitrate_index == 0 or bitrate_index == 15 or sample_index == 3) return null;
    const mpeg1_bitrates = [_][14]u16{
        .{ 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448 },
        .{ 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384 },
        .{ 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320 },
    };
    const mpeg2_bitrates = [_][14]u16{
        .{ 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256 },
        .{ 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384 },
        .{ 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160 },
    };
    const table_index: usize = switch (layer) {
        3 => 0,
        2 => 1,
        1 => 2,
        else => return null,
    };
    const bit_rate = @as(usize, if (version == 3) mpeg1_bitrates[table_index][bitrate_index - 1] else mpeg2_bitrates[table_index][bitrate_index - 1]) * 1000;
    const base_sample_rate: usize = switch (sample_index) {
        0 => 44100,
        1 => 48000,
        2 => 32000,
        else => return null,
    };
    const sample_rate = if (version == 3) base_sample_rate else if (version == 2) base_sample_rate / 2 else base_sample_rate / 4;
    const padding: usize = (word >> 9) & 1;
    if (layer == 3) return ((12 * bit_rate / sample_rate) + padding) * 4;
    const coefficient: usize = if (layer == 1 and version != 3) 72 else 144;
    return coefficient * bit_rate / sample_rate + padding;
}

fn inspectLegacyPicture(path: []const u8, bytes: []const u8) Finding {
    const format = "GoldSrc/Quake legacy picture candidate";
    if (std.ascii.eqlIgnoreCase(std.fs.path.basename(path), "colormap.lmp")) return inspectLegacyColormap(bytes);
    if (std.ascii.eqlIgnoreCase(std.fs.path.basename(path), "palette.lmp")) {
        if (bytes.len == 256 * 3) {
            return valid("GoldSrc RGB palette", "the named palette contains exactly 256 RGB triples; palette consumers, channel interpretation, and runtime loading remain unverified");
        }
        return result(format, .recognized_format_unvalidated, "palette.lmp is present but does not have the exact 256-entry RGB extent; its variant and runtime consumer contract remain unverified");
    }
    if (bytes.len < 8) return result(format, .recognized_format_unvalidated, "legacy picture extension is present but the dimension prefix is truncated");
    const width = le32(bytes, 0) orelse return bad(format, "picture width is truncated");
    const height = le32(bytes, 4) orelse return bad(format, "picture height is truncated");
    if (width == 0 or height == 0 or width > 32768 or height > 32768) return result(format, .recognized_format_unvalidated, "legacy picture extension is present but no recognized dimension prefix is found");
    const pixels = std.math.mul(usize, width, height) catch return bad(format, "legacy picture pixel extent overflows");
    if (!rangeFits(bytes.len, 8, pixels)) return bad(format, "indexed image pixels exceed the file extent");
    const palette_marker_offset = 8 + pixels;
    const palette_marker = le16(bytes, palette_marker_offset) orelse return result(format, .recognized_format_unvalidated, "little-endian dimensions and indexed pixel prefix are bounded; no complete palette marker is present");
    if (palette_marker != 256 and palette_marker != 768) return result(format, .recognized_format_unvalidated, "little-endian dimensions and indexed pixel prefix are bounded; palette marker variant and runtime consumer contract are unverified");
    const palette_offset = palette_marker_offset + 2;
    if (!rangeFits(bytes.len, palette_offset, 256 * 3)) return bad(format, "recognized 256-color RGB palette is truncated");
    const trailer = bytes[palette_offset + 256 * 3 ..];
    if (trailer.len > 3) return result(format, .recognized_format_unvalidated, "dimensions, indexed pixels, palette marker, and 256 RGB triples are bounded; an unrecognized trailer remains");
    for (trailer) |byte| {
        if (byte != 0) return result(format, .recognized_format_unvalidated, "dimensions, indexed pixels, palette marker, and 256 RGB triples are bounded; a nonzero trailer remains");
    }
    return valid(format, "little-endian dimensions, indexed pixels, 256-color palette marker, all 256 RGB triples, and at most three zero alignment bytes validate; palette semantics and runtime consumer behavior remain unverified");
}

fn inspectLegacyColormap(bytes: []const u8) Finding {
    const format = "Quake-family legacy colormap";
    const row_bytes: usize = 256;
    const row_count: usize = 64;
    const lookup_bytes = row_bytes * row_count;
    if (bytes.len != lookup_bytes + 1) return result(format, .recognized_format_unvalidated, "expected 64 rows of 256 palette indices followed by one fullbright-cutoff byte; another colormap variant remains unverified");

    const fullbright_start = row_bytes - @as(usize, bytes[lookup_bytes]);
    for (0..row_count) |row| {
        for (fullbright_start..row_bytes) |color| {
            if (bytes[row * row_bytes + color] != color) {
                return result(format, .nonconforming_structure, "a fullbright palette index is remapped in a lookup row, contrary to the preserved-index rule");
            }
        }
    }
    return valid(format, "exact 64-by-256 lookup extent, trailing fullbright-cutoff byte, and preserved fullbright indices validate; non-fullbright shading values, palette correspondence, renderer interpretation, and runtime use remain unverified");
}

fn inspectDsStore(bytes: []const u8) Finding {
    const format = "Apple Desktop Services Store";
    if (bytes.len < 36 or !std.mem.eql(u8, bytes[0..8], "\x00\x00\x00\x01Bud1")) return result(format, .unknown_format, "DS_Store extension has no recognized Bud1 header or minimum block map");
    return result(format, .recognized_format_unvalidated, "Bud1 container signature and minimum header length are present; B-tree records, offsets, and consumer behavior are not parsed");
}

fn inspectExecutableContainer(bytes: []const u8) Finding {
    if (bytes.len >= 64 and std.mem.eql(u8, bytes[0..2], "MZ")) {
        const pe_offset = le32(bytes, 0x3c) orelse return bad("PE", "missing PE header offset");
        if (!rangeFits(bytes.len, pe_offset, 24) or !std.mem.eql(u8, bytes[pe_offset..][0..4], "PE\x00\x00")) return bad("PE", "PE signature or COFF header is outside the file");
        const machine = le16(bytes, @as(usize, pe_offset) + 4) orelse return bad("PE", "missing machine type");
        const section_count = le16(bytes, @as(usize, pe_offset) + 6) orelse return bad("PE", "missing section count");
        const optional_size = le16(bytes, @as(usize, pe_offset) + 20) orelse return bad("PE", "missing optional-header size");
        if (optional_size < 2 or !rangeFits(bytes.len, @as(usize, pe_offset) + 24, optional_size)) return bad("PE", "optional header is truncated");
        const optional_magic = le16(bytes, @as(usize, pe_offset) + 24) orelse return bad("PE", "optional-header magic is missing");
        if ((machine == 0x014c and optional_magic != 0x010b) or (machine == 0x8664 and optional_magic != 0x020b)) return bad("PE", "COFF machine and PE32/PE32+ optional-header magic disagree");
        const section_table = @as(usize, pe_offset) + 24 + optional_size;
        const table_size = std.math.mul(usize, section_count, 40) catch return bad("PE", "section table size overflows");
        if (!rangeFits(bytes.len, section_table, table_size)) return bad("PE", "section table is truncated");
        const arch = switch (machine) {
            0x014c => "i386",
            0x8664 => "x86_64",
            0xaa64 => "arm64",
            else => "unknown-machine",
        };
        return result("PE", .recognized_code_unanalyzed, if (std.mem.eql(u8, arch, "i386")) "well-bounded PE32 candidate (i386); machine code/imports are outside this Mach-O audit" else "well-bounded PE candidate; machine code/imports are outside this Mach-O audit");
    }
    if (bytes.len >= 20 and std.mem.eql(u8, bytes[0..4], "\x7fELF")) {
        if ((bytes[4] != 1 and bytes[4] != 2) or (bytes[5] != 1 and bytes[5] != 2)) return bad("ELF", "invalid ELF class or byte order");
        if (bytes[6] != 1) return bad("ELF", "unsupported ELF identification version");
        const endian: std.builtin.Endian = if (bytes[5] == 1) .little else .big;
        const is_64 = bytes[4] == 2;
        const required_header_size: usize = if (is_64) 64 else 52;
        if (bytes.len < required_header_size) return bad("ELF", "ELF header is truncated");
        const file_type = readU16(bytes, 16, endian) orelse return bad("ELF", "missing ELF file type");
        if (file_type != 1 and file_type != 2 and file_type != 3) return result("ELF", .unknown_format, "ELF container has an unsupported file type");
        const machine = std.mem.readInt(u16, bytes[18..20], endian);
        const header_size_offset: usize = if (is_64) 52 else 40;
        const program_offset_offset: usize = if (is_64) 32 else 28;
        const section_offset_offset: usize = if (is_64) 40 else 32;
        const program_entry_size_offset: usize = if (is_64) 54 else 42;
        const program_count_offset: usize = if (is_64) 56 else 44;
        const section_entry_size_offset: usize = if (is_64) 58 else 46;
        const section_count_offset: usize = if (is_64) 60 else 48;
        const declared_header_size = readU16(bytes, header_size_offset, endian) orelse return bad("ELF", "missing ELF header size");
        if (declared_header_size < required_header_size or declared_header_size > bytes.len) return bad("ELF", "declared ELF header size is invalid");
        const program_offset = readUnsignedOffset(bytes, program_offset_offset, endian, is_64) orelse return bad("ELF", "program-header offset is truncated");
        const section_offset = readUnsignedOffset(bytes, section_offset_offset, endian, is_64) orelse return bad("ELF", "section-header offset is truncated");
        const program_entry_size = readU16(bytes, program_entry_size_offset, endian) orelse return bad("ELF", "program-header entry size is missing");
        const program_count = readU16(bytes, program_count_offset, endian) orelse return bad("ELF", "program-header count is missing");
        const section_entry_size = readU16(bytes, section_entry_size_offset, endian) orelse return bad("ELF", "section-header entry size is missing");
        const section_count = readU16(bytes, section_count_offset, endian) orelse return bad("ELF", "section-header count is missing");
        const minimum_program_entry_size: u16 = if (is_64) 56 else 32;
        const minimum_section_entry_size: u16 = if (is_64) 64 else 40;
        if ((program_count != 0 and program_entry_size < minimum_program_entry_size) or
            (section_count != 0 and section_entry_size < minimum_section_entry_size)) return bad("ELF", "program or section entry size is smaller than the selected ELF class requires");
        const program_bytes = std.math.mul(usize, program_entry_size, program_count) catch return bad("ELF", "program-header table size overflows");
        const section_bytes = std.math.mul(usize, section_entry_size, section_count) catch return bad("ELF", "section-header table size overflows");
        if ((program_count != 0 and !rangeFits(bytes.len, program_offset, program_bytes)) or
            (section_count != 0 and !rangeFits(bytes.len, section_offset, section_bytes))) return bad("ELF", "program or section table is outside the file");
        const arch = switch (machine) {
            3 => "i386",
            62 => "x86_64",
            183 => "arm64",
            else => "other-machine",
        };
        return result("ELF", .recognized_code_unanalyzed, if (std.mem.eql(u8, arch, "i386")) "ELF image is i386 and program/section tables are bounded; symbols and instruction semantics are outside this Mach-O audit" else "ELF image machine and table bounds identified; symbols and instruction semantics are outside this Mach-O audit");
    }
    return result("unknown-code-container", .recognized_code_unanalyzed, "code-bearing extension is present but PE/ELF signature is not recognized");
}

fn readU16(bytes: []const u8, offset: usize, endian: std.builtin.Endian) ?u16 {
    if (offset > bytes.len or bytes.len - offset < 2) return null;
    return std.mem.readInt(u16, bytes[offset..][0..2], endian);
}

fn readUnsignedOffset(bytes: []const u8, offset: usize, endian: std.builtin.Endian, is_64: bool) ?usize {
    if (is_64) {
        if (offset > bytes.len or bytes.len - offset < 8) return null;
        return std.math.cast(usize, std.mem.readInt(u64, bytes[offset..][0..8], endian));
    }
    const value = le32(bytes, offset) orelse return null;
    return @intCast(value);
}

test "GoldSrc BSP rejects missing world model and header-overlapping lump" {
    var bytes = [_]u8{0} ** 125;
    std.mem.writeInt(u32, bytes[0..4], 30, .little);
    std.mem.writeInt(u32, bytes[4..8], 124, .little);
    std.mem.writeInt(u32, bytes[8..12], 1, .little);
    try std.testing.expectEqual(Status.malformed_structure, inspect("map.bsp", &bytes).status);
    std.mem.writeInt(u32, bytes[4..8], 123, .little);
    try std.testing.expectEqual(Status.malformed_structure, inspect("map.bsp", &bytes).status);
}

test "WAD directory and lump ranges are bounded" {
    var bytes = [_]u8{0} ** 44;
    @memcpy(bytes[0..4], "WAD2");
    std.mem.writeInt(u32, bytes[4..8], 1, .little);
    std.mem.writeInt(u32, bytes[8..12], 12, .little);
    std.mem.writeInt(u32, bytes[12..16], 44, .little);
    try std.testing.expectEqual(Status.recognized_format_unvalidated, inspect("textures.wad", &bytes).status);
    std.mem.writeInt(u32, bytes[16..20], 1, .little);
    std.mem.writeInt(u32, bytes[20..24], 1, .little);
    try std.testing.expectEqual(Status.malformed_structure, inspect("textures.wad", &bytes).status);
}

test "WAD3 cached picture payload is wired through the archive inspector" {
    var bytes = [_]u8{0} ** 824;
    @memcpy(bytes[0..4], "WAD3");
    std.mem.writeInt(u32, bytes[4..8], 1, .little);
    std.mem.writeInt(u32, bytes[8..12], 792, .little);
    std.mem.writeInt(u32, bytes[792..796], 12, .little);
    std.mem.writeInt(u32, bytes[796..800], 780, .little);
    std.mem.writeInt(u32, bytes[800..804], 780, .little);
    bytes[804] = 0x42; // cached QPIC
    // The payload starts at byte 12: one indexed pixel follows its 8-byte header.
    std.mem.writeInt(u32, bytes[12..16], 1, .little);
    std.mem.writeInt(u32, bytes[16..20], 1, .little);
    bytes[20] = 7;
    std.mem.writeInt(u16, bytes[21..23], 256, .little);
    try std.testing.expectEqual(Status.valid_structure, inspect("cached.wad", &bytes).status);
    std.mem.writeInt(u16, bytes[21..23], 255, .little);
    try std.testing.expectEqual(Status.malformed_structure, inspect("cached.wad", &bytes).status);
}

test "GoldSrc v10 studio model checks declared size" {
    var bytes = [_]u8{0} ** 244;
    @memcpy(bytes[0..4], "IDST");
    std.mem.writeInt(u32, bytes[4..8], 10, .little);
    std.mem.writeInt(u32, bytes[72..76], 244, .little);
    try std.testing.expectEqual(Status.valid_structure, inspect("model.mdl", &bytes).status);
    std.mem.writeInt(u32, bytes[72..76], 245, .little);
    try std.testing.expectEqual(Status.malformed_structure, inspect("model.mdl", &bytes).status);
}

test "GoldSrc IDSQ v10 sequence group uses the shared length field" {
    var bytes = [_]u8{0} ** 76;
    @memcpy(bytes[0..4], "IDSQ");
    std.mem.writeInt(u32, bytes[4..8], 10, .little);
    std.mem.writeInt(u32, bytes[72..76], 76, .little);
    try std.testing.expectEqual(Status.recognized_format_unvalidated, inspect("sequence.mdl", &bytes).status);
}

test "GoldSrc sprite validates palette, frame table, and indexed pixels" {
    var bytes = [_]u8{0} ** (40 + 2 + 256 * 3 + 4 + 16 + 1);
    @memcpy(bytes[0..4], "IDSP");
    std.mem.writeInt(u32, bytes[4..8], 2, .little);
    std.mem.writeInt(u32, bytes[8..12], 2, .little); // sprite type
    std.mem.writeInt(u32, bytes[12..16], 1, .little); // texture format
    std.mem.writeInt(u32, bytes[20..24], 1, .little);
    std.mem.writeInt(u32, bytes[24..28], 1, .little);
    std.mem.writeInt(u32, bytes[28..32], 1, .little);
    std.mem.writeInt(u16, bytes[40..42], 256, .little);
    const frame = 40 + 2 + 256 * 3;
    std.mem.writeInt(u32, bytes[frame..][0..4], 0, .little);
    std.mem.writeInt(u32, bytes[frame + 4 ..][0..4], 0, .little); // origin x
    std.mem.writeInt(u32, bytes[frame + 8 ..][0..4], 0, .little); // origin y
    std.mem.writeInt(u32, bytes[frame + 12 ..][0..4], 1, .little);
    std.mem.writeInt(u32, bytes[frame + 16 ..][0..4], 1, .little);
    const valid_sprite = inspect("frame.spr", &bytes);
    try std.testing.expectEqual(Status.valid_structure, valid_sprite.status);
    try std.testing.expect(valid_sprite.sprite_info != null);
    try std.testing.expectEqual(@as(u32, 1), valid_sprite.sprite_info.?.width);
    try std.testing.expectEqual(@as(u32, 1), valid_sprite.sprite_info.?.height);
    try std.testing.expectEqual(@as(u32, 1), valid_sprite.sprite_info.?.frame_count);
    try std.testing.expectEqual(Status.malformed_structure, inspect("frame.spr", bytes[0 .. bytes.len - 1]).status);
}

test "TGA validates uncompressed and RLE pixel streams" {
    var raw = [_]u8{0} ** 22;
    raw[2] = 2;
    std.mem.writeInt(u16, raw[12..14], 1, .little);
    std.mem.writeInt(u16, raw[14..16], 1, .little);
    raw[16] = 24;
    try std.testing.expectEqual(Status.valid_structure, inspect("pixel.tga", &raw).status);
    raw[2] = 10;
    raw[18] = 0x80;
    try std.testing.expectEqual(Status.valid_structure, inspect("pixel.tga", &raw).status);
    raw[18] = 0x81;
    try std.testing.expectEqual(Status.malformed_structure, inspect("pixel.tga", &raw).status);
}

test "WAVE parser walks padded chunks and requires format plus data" {
    var bytes = [_]u8{0} ** 48;
    @memcpy(bytes[0..4], "RIFF");
    std.mem.writeInt(u32, bytes[4..8], 40, .little);
    @memcpy(bytes[8..12], "WAVE");
    @memcpy(bytes[12..16], "fmt ");
    std.mem.writeInt(u32, bytes[16..20], 16, .little);
    std.mem.writeInt(u16, bytes[20..22], 1, .little); // PCM
    std.mem.writeInt(u16, bytes[22..24], 1, .little); // mono
    std.mem.writeInt(u32, bytes[24..28], 8000, .little);
    std.mem.writeInt(u32, bytes[28..32], 8000, .little);
    std.mem.writeInt(u16, bytes[32..34], 1, .little);
    std.mem.writeInt(u16, bytes[34..36], 8, .little);
    @memcpy(bytes[36..40], "data");
    std.mem.writeInt(u32, bytes[40..44], 4, .little);
    const finding = inspect("sound.wav", &bytes);
    try std.testing.expectEqual(Status.valid_structure, finding.status);
    try std.testing.expect(finding.wave_info != null);
    try std.testing.expectEqual(@as(u16, 1), finding.wave_info.?.format_tag);
    try std.testing.expectEqual(@as(u16, 1), finding.wave_info.?.channels);
    try std.testing.expectEqual(@as(u32, 8000), finding.wave_info.?.samples_per_second);
    try std.testing.expectEqual(@as(u64, 4), finding.wave_info.?.data_bytes);
    try std.testing.expect(finding.wave_info.?.pcm_layout_valid);
    std.mem.writeInt(u32, bytes[16..20], 17, .little);
    try std.testing.expectEqual(Status.malformed_structure, inspect("sound.wav", &bytes).status);
}

test "WAVE reports legacy unpadded odd data without claiming a runtime contract" {
    var bytes = [_]u8{0} ** 49;
    @memcpy(bytes[0..4], "RIFF");
    std.mem.writeInt(u32, bytes[4..8], 41, .little);
    @memcpy(bytes[8..12], "WAVE");
    @memcpy(bytes[12..16], "fmt ");
    std.mem.writeInt(u32, bytes[16..20], 16, .little);
    std.mem.writeInt(u16, bytes[20..22], 1, .little);
    std.mem.writeInt(u16, bytes[22..24], 1, .little);
    std.mem.writeInt(u32, bytes[24..28], 8000, .little);
    std.mem.writeInt(u32, bytes[28..32], 8000, .little);
    std.mem.writeInt(u16, bytes[32..34], 1, .little);
    std.mem.writeInt(u16, bytes[34..36], 8, .little);
    @memcpy(bytes[36..40], "data");
    std.mem.writeInt(u32, bytes[40..44], 5, .little);
    const finding = inspect("legacy.wav", &bytes);
    try std.testing.expectEqual(Status.nonconforming_structure, finding.status);
    try std.testing.expect(finding.wave_info.?.pcm_layout_valid);
    try std.testing.expect(finding.wave_info.?.missing_odd_chunk_padding);
}

test "PCM WAVE rejects inconsistent block and average byte rates" {
    var bytes = [_]u8{0} ** 48;
    @memcpy(bytes[0..4], "RIFF");
    std.mem.writeInt(u32, bytes[4..8], 40, .little);
    @memcpy(bytes[8..12], "WAVE");
    @memcpy(bytes[12..16], "fmt ");
    std.mem.writeInt(u32, bytes[16..20], 16, .little);
    std.mem.writeInt(u16, bytes[20..22], 1, .little);
    std.mem.writeInt(u16, bytes[22..24], 1, .little);
    std.mem.writeInt(u32, bytes[24..28], 8000, .little);
    std.mem.writeInt(u32, bytes[28..32], 16000, .little); // should be 8000
    std.mem.writeInt(u16, bytes[32..34], 2, .little); // should be 1
    std.mem.writeInt(u16, bytes[34..36], 8, .little);
    @memcpy(bytes[36..40], "data");
    std.mem.writeInt(u32, bytes[40..44], 4, .little);
    const finding = inspect("inconsistent.wav", &bytes);
    try std.testing.expectEqual(Status.nonconforming_structure, finding.status);
    try std.testing.expect(finding.wave_info != null);
    try std.testing.expect(!finding.wave_info.?.pcm_layout_valid);
}

test "non-PCM WAVE metadata is retained without claiming decoder support" {
    var bytes = [_]u8{0} ** 48;
    @memcpy(bytes[0..4], "RIFF");
    std.mem.writeInt(u32, bytes[4..8], 40, .little);
    @memcpy(bytes[8..12], "WAVE");
    @memcpy(bytes[12..16], "fmt ");
    std.mem.writeInt(u32, bytes[16..20], 16, .little);
    std.mem.writeInt(u16, bytes[20..22], 0x0011, .little); // IMA/DVI ADPCM
    std.mem.writeInt(u16, bytes[22..24], 1, .little);
    std.mem.writeInt(u32, bytes[24..28], 11025, .little);
    std.mem.writeInt(u32, bytes[28..32], 4096, .little);
    std.mem.writeInt(u16, bytes[32..34], 256, .little);
    std.mem.writeInt(u16, bytes[34..36], 4, .little);
    @memcpy(bytes[36..40], "data");
    std.mem.writeInt(u32, bytes[40..44], 4, .little);
    const finding = inspect("compressed.wav", &bytes);
    try std.testing.expectEqual(Status.valid_structure, finding.status);
    try std.testing.expectEqual(@as(u16, 0x0011), finding.wave_info.?.format_tag);
    try std.testing.expect(!finding.wave_info.?.pcm_layout_valid);
}

test "BMP headers and PE container table ranges are checked" {
    var bmp = [_]u8{0} ** 54;
    @memcpy(bmp[0..2], "BM");
    std.mem.writeInt(u32, bmp[2..6], 54, .little);
    std.mem.writeInt(u32, bmp[10..14], 54, .little);
    std.mem.writeInt(u32, bmp[14..18], 40, .little);
    std.mem.writeInt(u32, bmp[18..22], 1, .little);
    std.mem.writeInt(u32, bmp[22..26], 1, .little);
    try std.testing.expectEqual(Status.valid_structure, inspect("image.bmp", &bmp).status);

    var pe = [_]u8{0} ** 128;
    @memcpy(pe[0..2], "MZ");
    std.mem.writeInt(u32, pe[0x3c..0x40], 64, .little);
    @memcpy(pe[64..68], "PE\x00\x00");
    std.mem.writeInt(u16, pe[68..70], 0x014c, .little);
    std.mem.writeInt(u16, pe[84..86], 2, .little); // optional header size
    std.mem.writeInt(u16, pe[88..90], 0x010b, .little);
    try std.testing.expectEqual(Status.recognized_code_unanalyzed, inspect("tool.exe", &pe).status);
    std.mem.writeInt(u32, pe[0x3c..0x40], 120, .little);
    try std.testing.expectEqual(Status.malformed_structure, inspect("tool.exe", &pe).status);
}

test "Valve KeyValues validates nested pairs, BOM, comments, and braces" {
    const good = "\xEF\xBB\xBF\"GameInfo\" { // comment\n \"title\" \"Team Fortress Classic\" \"nested\" { name value } }";
    const bad_kv = "\"GameInfo\" { \"title\" \"missing close\"";
    try std.testing.expectEqual(Status.valid_structure, inspect("gameinfo.vdf", good).status);
    try std.testing.expectEqual(Status.valid_structure, inspect("resource.res", "root { key value }\n").status);
    try std.testing.expectEqual(Status.valid_structure, inspect("resource.res", "root { key value }\n\x00\n").status);
    try std.testing.expectEqual(Status.malformed_structure, inspect("gameinfo.vdf", bad_kv).status);
    try std.testing.expectEqual(Status.malformed_structure, inspect("resource.res", "root { key\x00 value }").status);
}

test "KeyValues image collector returns nested scalar values only" {
    const source = "root {\n image \"gfx/vgui/timer\"\n child {\n image gfx/env/cxrt\n } not_image ignored }\n";
    const pairs = try collectKeyValuesForKey(std.testing.allocator, source, "IMAGE");
    defer std.testing.allocator.free(pairs);
    try std.testing.expectEqual(@as(usize, 2), pairs.len);
    try std.testing.expectEqualStrings("image", pairs[0].key);
    try std.testing.expectEqualStrings("gfx/vgui/timer", pairs[0].value);
    try std.testing.expectEqual(@as(usize, 2), pairs[0].line);
    try std.testing.expectEqualStrings("gfx/env/cxrt", pairs[1].value);
    try std.testing.expectEqual(@as(usize, 4), pairs[1].line);

    try std.testing.expectError(error.UnsupportedEncoding, collectKeyValuesForKey(std.testing.allocator, "\xFF\xFE", "image"));
    try std.testing.expectError(error.InvalidKeyValues, collectKeyValuesForKey(std.testing.allocator, "root { image \"unterminated }", "image"));
}

test "text and shader files only receive an encoding check" {
    try std.testing.expectEqual(Status.valid_structure, inspect("server.cfg", "echo ready\n").status);
    try std.testing.expectEqual(Status.malformed_structure, inspect("server.cfg", &.{ 0xff, 0xfe, 0x00, 0xd8 }).status);
    try std.testing.expect(std.mem.indexOf(u8, inspect("world.vert", "void main() {}\n").detail, "not interpreted") != null);
    try std.testing.expectEqual(Status.valid_structure, inspect("localized.txt", "Windows\x92 text").status);
}

test "Valve text recognizers accept validated UTF-16 BOM input and preserve failures" {
    const utf16le = utf16Literal("root { key value }", .little);
    const utf16be = utf16Literal("plain text", .big);
    try std.testing.expectEqual(Status.valid_structure, inspect("localization.res", &utf16le).status);
    try std.testing.expectEqual(Status.valid_structure, inspect("localized.txt", &utf16be).status);

    var invalid_surrogate = utf16Literal("x", .little);
    invalid_surrogate[2] = 0x00;
    invalid_surrogate[3] = 0xD8; // isolated high surrogate
    try std.testing.expectEqual(Status.malformed_structure, inspect("localized.txt", &invalid_surrogate).status);
}

test "GoldSrc node graph alternate versions remain unvalidated and v16 truncation fails" {
    var bytes = [_]u8{0} ** 4;
    std.mem.writeInt(u32, &bytes, 17, .little);
    try std.testing.expectEqual(Status.recognized_format_unvalidated, inspect("map.nod", &bytes).status);
    std.mem.writeInt(u32, &bytes, 16, .little);
    try std.testing.expectEqual(Status.malformed_structure, inspect("map.nod", &bytes).status);
    try std.testing.expectEqual(Status.malformed_structure, inspect("map.nod", bytes[0..3]).status);
}

test "JPEG validates marker, frame, scan, and terminal extents" {
    var bytes = [_]u8{0} ** 28;
    @memcpy(bytes[0..2], "\xFF\xD8");
    @memcpy(bytes[2..4], "\xFF\xC0");
    std.mem.writeInt(u16, bytes[4..6], 11, .big);
    bytes[6] = 8;
    std.mem.writeInt(u16, bytes[7..9], 1, .big);
    std.mem.writeInt(u16, bytes[9..11], 1, .big);
    bytes[11] = 1;
    bytes[12] = 1;
    bytes[13] = 0x11;
    bytes[14] = 0;
    @memcpy(bytes[15..17], "\xFF\xDA");
    std.mem.writeInt(u16, bytes[17..19], 8, .big);
    bytes[19] = 1;
    bytes[20] = 1;
    bytes[21] = 0;
    bytes[22] = 0;
    bytes[23] = 63;
    bytes[24] = 0;
    bytes[25] = 0x21;
    @memcpy(bytes[26..28], "\xFF\xD9");
    try std.testing.expectEqual(Status.valid_structure, inspect("picture.jpg", &bytes).status);
    bytes[27] = 0;
    try std.testing.expectEqual(Status.malformed_structure, inspect("picture.jpg", &bytes).status);
}

test "GIF validates palettes, subblocks, and image terminator" {
    var bytes = [_]u8{0} ** 28;
    @memcpy(bytes[0..6], "GIF89a");
    std.mem.writeInt(u16, bytes[6..8], 1, .little);
    std.mem.writeInt(u16, bytes[8..10], 1, .little);
    bytes[13] = 0x2C;
    std.mem.writeInt(u16, bytes[18..20], 1, .little);
    std.mem.writeInt(u16, bytes[20..22], 1, .little);
    bytes[23] = 2;
    bytes[24] = 1;
    bytes[25] = 0x44;
    bytes[26] = 0;
    bytes[27] = 0x3B;
    try std.testing.expectEqual(Status.valid_structure, inspect("icon.gif", &bytes).status);
    bytes[26] = 1;
    try std.testing.expectEqual(Status.malformed_structure, inspect("icon.gif", &bytes).status);
}

test "ICO, ICNS, and sfnt directories require bounded payloads" {
    var ico = [_]u8{0} ** 26;
    std.mem.writeInt(u16, ico[2..4], 1, .little);
    std.mem.writeInt(u16, ico[4..6], 1, .little);
    ico[6] = 16;
    ico[7] = 16;
    std.mem.writeInt(u32, ico[14..18], 4, .little);
    std.mem.writeInt(u32, ico[18..22], 22, .little);
    try std.testing.expectEqual(Status.valid_structure, inspect("game.ico", &ico).status);
    std.mem.writeInt(u32, ico[18..22], 23, .little);
    try std.testing.expectEqual(Status.malformed_structure, inspect("game.ico", &ico).status);

    var icns = [_]u8{0} ** 16;
    @memcpy(icns[0..4], "icns");
    std.mem.writeInt(u32, icns[4..8], 16, .big);
    @memcpy(icns[8..12], "icp4");
    std.mem.writeInt(u32, icns[12..16], 8, .big);
    try std.testing.expectEqual(Status.valid_structure, inspect("game.icns", &icns).status);

    var font = [_]u8{0} ** 29;
    std.mem.writeInt(u32, font[0..4], 0x00010000, .big);
    std.mem.writeInt(u16, font[4..6], 1, .big);
    @memcpy(font[12..16], "head");
    std.mem.writeInt(u32, font[20..24], 28, .big);
    std.mem.writeInt(u32, font[24..28], 1, .big);
    try std.testing.expectEqual(Status.valid_structure, inspect("font.ttf", &font).status);
}

test "MP3 frame header is bounded and RIFF/AVI is not certified from its magic alone" {
    var mp3 = [_]u8{0} ** 417;
    @memcpy(mp3[0..4], "\xFF\xFB\x90\x64");
    try std.testing.expectEqual(Status.valid_structure, inspect("audio.mp3", &mp3).status);
    try std.testing.expectEqual(Status.malformed_structure, inspect("audio.mp3", mp3[0..416]).status);

    var avi = [_]u8{0} ** 20;
    @memcpy(avi[0..4], "RIFF");
    std.mem.writeInt(u32, avi[4..8], 12, .little);
    @memcpy(avi[8..12], "AVI ");
    @memcpy(avi[12..16], "JUNK");
    try std.testing.expectEqual(Status.recognized_format_unvalidated, inspect("intro.avi", &avi).status);
    std.mem.writeInt(u32, avi[16..20], 0xFFFF_FFFF, .little);
    try std.testing.expectEqual(Status.malformed_structure, inspect("intro.avi", &avi).status);
}

test "WebM remains unvalidated and legacy picture variants validate conservatively" {
    const webm = [_]u8{ 0x1A, 0x45, 0xDF, 0xA3, 0x80, 0x18, 0x53, 0x80, 0x67, 0xFF };
    try std.testing.expectEqual(Status.recognized_format_unvalidated, inspect("movie.webm", &webm).status);
    var picture = [_]u8{0} ** 9;
    std.mem.writeInt(u32, picture[0..4], 1, .little);
    std.mem.writeInt(u32, picture[4..8], 1, .little);
    try std.testing.expectEqual(Status.recognized_format_unvalidated, inspect("conback.lmp", &picture).status);

    var paletted_picture = [_]u8{0} ** (8 + 1 + 2 + 256 * 3);
    std.mem.writeInt(u32, paletted_picture[0..4], 1, .little);
    std.mem.writeInt(u32, paletted_picture[4..8], 1, .little);
    std.mem.writeInt(u16, paletted_picture[9..11], 256, .little);
    try std.testing.expectEqual(Status.valid_structure, inspect("conback.lmp", &paletted_picture).status);
    std.mem.writeInt(u16, paletted_picture[9..11], 768, .little);
    try std.testing.expectEqual(Status.valid_structure, inspect("conback.lmp", &paletted_picture).status);
    try std.testing.expectEqual(Status.malformed_structure, inspect("conback.lmp", paletted_picture[0..(paletted_picture.len - 1)]).status);

    const palette = [_]u8{0} ** (256 * 3);
    try std.testing.expectEqual(Status.valid_structure, inspect("valve/gfx/palette.lmp", &palette).status);
    try std.testing.expectEqual(Status.recognized_format_unvalidated, inspect("other.lmp", &palette).status);

    var colormap = [_]u8{0} ** (64 * 256 + 1);
    colormap[64 * 256] = 32;
    for (0..64) |row| {
        for (224..256) |color| colormap[row * 256 + color] = @intCast(color);
    }
    try std.testing.expectEqual(Status.valid_structure, inspect("valve/gfx/colormap.lmp", &colormap).status);
    colormap[3 * 256 + 230] = 229;
    try std.testing.expectEqual(Status.nonconforming_structure, inspect("valve/gfx/colormap.lmp", &colormap).status);
    try std.testing.expectEqual(Status.recognized_format_unvalidated, inspect("valve/gfx/colormap.lmp", colormap[0 .. colormap.len - 1]).status);
}

test "DS_Store signature and rotated text log contents are identified" {
    var ds_store = [_]u8{0} ** 36;
    @memcpy(ds_store[0..8], "\x00\x00\x00\x01Bud1");
    try std.testing.expectEqual(Status.recognized_format_unvalidated, inspect(".DS_Store", &ds_store).status);
    try std.testing.expectEqual(Status.valid_structure, inspect("rosette-runtime.log.1", "runtime log\n").status);
}

fn utf16Literal(comptime text: []const u8, comptime endian: std.builtin.Endian) [2 + text.len * 2]u8 {
    var bytes: [2 + text.len * 2]u8 = undefined;
    if (endian == .little) {
        bytes[0] = 0xFF;
        bytes[1] = 0xFE;
    } else {
        bytes[0] = 0xFE;
        bytes[1] = 0xFF;
    }
    for (text, 0..) |byte, index| std.mem.writeInt(u16, bytes[2 + index * 2 ..][0..2], byte, endian);
    return bytes;
}

test "ELF32 validates class-specific header and table extents" {
    var elf = [_]u8{0} ** 52;
    @memcpy(elf[0..4], "\x7fELF");
    elf[4] = 1; // ELFCLASS32
    elf[5] = 1; // little endian
    elf[6] = 1; // ident version
    std.mem.writeInt(u16, elf[16..18], 3, .little); // ET_DYN
    std.mem.writeInt(u16, elf[18..20], 3, .little); // EM_386
    std.mem.writeInt(u16, elf[40..42], 52, .little);
    std.mem.writeInt(u16, elf[42..44], 32, .little);
    std.mem.writeInt(u16, elf[46..48], 40, .little);
    try std.testing.expectEqual(Status.recognized_code_unanalyzed, inspect("module.so", &elf).status);
    std.mem.writeInt(u32, elf[28..32], 48, .little);
    std.mem.writeInt(u16, elf[44..46], 1, .little);
    try std.testing.expectEqual(Status.malformed_structure, inspect("module.so", &elf).status);
}
