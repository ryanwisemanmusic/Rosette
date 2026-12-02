//! Bounded reader for the DXBC container envelope used by DXBC and DXIL.
//!
//! The parser exposes chunk payloads as borrowed slices into the caller's
//! bytes. It validates every size and offset before returning a container,
//! caps the chunk table, and rejects overlapping chunks. The 16-byte DXBC
//! checksum is retained but not verified here; signature and validator
//! policy belongs to the shader frontend.

pub const max_chunks: u32 = 256;
pub const header_bytes: u32 = 32;
pub const magic: u32 = fourCc("DXBC");

pub const ChunkKind = enum {
    dxil,
    shader_model_4,
    shader_model_5,
    root_signature,
    input_signature,
    output_signature,
    patch_constant_signature,
    pipeline_validation,
    shader_feature_info,
    statistics,
    debug_info,
    other,
};

pub const Error = error{
    TruncatedHeader,
    InvalidMagic,
    UnsupportedVersion,
    DeclaredSizeOutOfBounds,
    ChunkCountLimitExceeded,
    OffsetTableOutOfBounds,
    MisalignedChunkOffset,
    ChunkOverlapsHeader,
    ChunkHeaderOutOfBounds,
    ChunkPayloadOutOfBounds,
    OverlappingChunks,
    InvalidChunkIndex,
};

pub const Chunk = struct {
    fourcc: u32,
    kind: ChunkKind,
    offset: u32,
    payload: []const u8,
};

pub const Container = struct {
    bytes: []const u8,
    declared_size: u32,
    chunk_count: u32,

    pub fn chunkAt(self: Container, index: u32) Error!Chunk {
        if (index >= self.chunk_count) return error.InvalidChunkIndex;
        const table_entry = header_bytes + index * 4;
        const offset = readU32(self.bytes, table_entry);
        const fourcc = readU32(self.bytes, offset);
        const payload_size = readU32(self.bytes, offset + 4);
        const payload_start: usize = @intCast(offset + 8);
        const payload_end = payload_start + @as(usize, @intCast(payload_size));
        return .{
            .fourcc = fourcc,
            .kind = classifyFourCc(fourcc),
            .offset = offset,
            .payload = self.bytes[payload_start..payload_end],
        };
    }

    pub fn find(self: Container, fourcc: u32) ?Chunk {
        for (0..self.chunk_count) |index| {
            const chunk = self.chunkAt(@intCast(index)) catch continue;
            if (chunk.fourcc == fourcc) return chunk;
        }
        return null;
    }

    pub fn findKind(self: Container, kind: ChunkKind) ?Chunk {
        for (0..self.chunk_count) |index| {
            const chunk = self.chunkAt(@intCast(index)) catch continue;
            if (chunk.kind == kind) return chunk;
        }
        return null;
    }
};

/// Validate a DXBC container and return bounded chunk views.
pub fn parse(bytes: []const u8) Error!Container {
    if (bytes.len < @as(usize, header_bytes)) return error.TruncatedHeader;
    if (readU32(bytes, 0) != magic) return error.InvalidMagic;
    if (readU32(bytes, 20) != 1) return error.UnsupportedVersion;

    const declared_size = readU32(bytes, 24);
    const chunk_count = readU32(bytes, 28);
    if (declared_size < header_bytes or @as(u64, declared_size) > bytes.len) return error.DeclaredSizeOutOfBounds;
    if (chunk_count > max_chunks) return error.ChunkCountLimitExceeded;

    const table_end: u64 = @as(u64, header_bytes) + @as(u64, chunk_count) * 4;
    if (table_end > declared_size) return error.OffsetTableOutOfBounds;
    const container = Container{
        .bytes = bytes[0..@as(usize, @intCast(declared_size))],
        .declared_size = declared_size,
        .chunk_count = chunk_count,
    };

    for (0..chunk_count) |index| {
        const chunk_offset = readU32(bytes, header_bytes + @as(u32, @intCast(index)) * 4);
        if ((chunk_offset & 3) != 0) return error.MisalignedChunkOffset;
        if (@as(u64, chunk_offset) < table_end) return error.ChunkOverlapsHeader;
        if (@as(u64, chunk_offset) + 8 > declared_size) return error.ChunkHeaderOutOfBounds;

        const payload_size = readU32(bytes, chunk_offset + 4);
        const chunk_end = @as(u64, chunk_offset) + 8 + payload_size;
        if (chunk_end > declared_size) return error.ChunkPayloadOutOfBounds;

        // Chunk offsets may be listed in any order, so compare each checked
        // range against the earlier ranges instead of assuming sorted input.
        for (0..index) |earlier_index| {
            const earlier_offset = readU32(bytes, header_bytes + @as(u32, @intCast(earlier_index)) * 4);
            const earlier_size = readU32(bytes, earlier_offset + 4);
            const earlier_end = @as(u64, earlier_offset) + 8 + earlier_size;
            if (@as(u64, chunk_offset) < earlier_end and @as(u64, earlier_offset) < chunk_end) {
                return error.OverlappingChunks;
            }
        }
    }
    return container;
}

pub fn fourCc(tag: *const [4]u8) u32 {
    return @as(u32, tag[0]) |
        (@as(u32, tag[1]) << 8) |
        (@as(u32, tag[2]) << 16) |
        (@as(u32, tag[3]) << 24);
}

pub fn classifyFourCc(value: u32) ChunkKind {
    if (value == fourCc("DXIL")) return .dxil;
    if (value == fourCc("SHDR")) return .shader_model_4;
    if (value == fourCc("SHEX")) return .shader_model_5;
    if (value == fourCc("RTS0")) return .root_signature;
    if (value == fourCc("ISGN") or value == fourCc("ISG1") or value == fourCc("ISG5")) return .input_signature;
    if (value == fourCc("OSGN") or value == fourCc("OSG1") or value == fourCc("OSG5")) return .output_signature;
    if (value == fourCc("PCSG") or value == fourCc("PSG1") or value == fourCc("PSG5")) return .patch_constant_signature;
    if (value == fourCc("PSV0")) return .pipeline_validation;
    if (value == fourCc("SFI0")) return .shader_feature_info;
    if (value == fourCc("STAT")) return .statistics;
    if (value == fourCc("ILDB") or value == fourCc("ILDN") or value == fourCc("PDBI")) return .debug_info;
    return .other;
}

fn readU32(bytes: []const u8, offset: u32) u32 {
    const index: usize = @intCast(offset);
    return @as(u32, bytes[index]) |
        (@as(u32, bytes[index + 1]) << 8) |
        (@as(u32, bytes[index + 2]) << 16) |
        (@as(u32, bytes[index + 3]) << 24);
}

fn writeU32(bytes: []u8, offset: usize, value: u32) void {
    bytes[offset] = @truncate(value);
    bytes[offset + 1] = @truncate(value >> 8);
    bytes[offset + 2] = @truncate(value >> 16);
    bytes[offset + 3] = @truncate(value >> 24);
}

fn fixture() [56]u8 {
    var bytes = [_]u8{0} ** 56;
    writeU32(&bytes, 0, magic);
    writeU32(&bytes, 20, 1);
    writeU32(&bytes, 24, @intCast(bytes.len));
    writeU32(&bytes, 28, 1);
    writeU32(&bytes, 32, 36);
    writeU32(&bytes, 36, fourCc("DXIL"));
    writeU32(&bytes, 40, 12);
    @memcpy(bytes[44..56], "dxil-payload");
    return bytes;
}

test "DXBC envelope returns a bounded DXIL chunk and ignores trailing host bytes" {
    var bytes = fixture();
    var with_trailer = [_]u8{0} ** 60;
    @memcpy(with_trailer[0..bytes.len], &bytes);
    const parsed = try parse(&with_trailer);
    try @import("std").testing.expectEqual(@as(u32, 56), parsed.declared_size);
    try @import("std").testing.expectEqual(@as(u32, 1), parsed.chunk_count);
    const chunk = parsed.findKind(.dxil).?;
    try @import("std").testing.expectEqual(fourCc("DXIL"), chunk.fourcc);
    try @import("std").testing.expectEqualSlices(u8, "dxil-payload", chunk.payload);
    try @import("std").testing.expectError(error.InvalidChunkIndex, parsed.chunkAt(1));
}

test "DXBC parser rejects malformed header, count, offsets, and overlaps" {
    var bytes = fixture();
    bytes[0] = 0;
    try @import("std").testing.expectError(error.InvalidMagic, parse(&bytes));

    bytes = fixture();
    writeU32(&bytes, 28, max_chunks + 1);
    try @import("std").testing.expectError(error.ChunkCountLimitExceeded, parse(&bytes));

    bytes = fixture();
    writeU32(&bytes, 32, 34);
    try @import("std").testing.expectError(error.MisalignedChunkOffset, parse(&bytes));

    bytes = fixture();
    writeU32(&bytes, 40, 0xffff_ffff);
    try @import("std").testing.expectError(error.ChunkPayloadOutOfBounds, parse(&bytes));

    var overlapping = [_]u8{0} ** 64;
    writeU32(&overlapping, 0, magic);
    writeU32(&overlapping, 20, 1);
    writeU32(&overlapping, 24, @intCast(overlapping.len));
    writeU32(&overlapping, 28, 2);
    writeU32(&overlapping, 32, 40);
    writeU32(&overlapping, 36, 48);
    writeU32(&overlapping, 40, fourCc("RTS0"));
    writeU32(&overlapping, 44, 8);
    writeU32(&overlapping, 48, fourCc("DXIL"));
    writeU32(&overlapping, 52, 0);
    try @import("std").testing.expectError(error.OverlappingChunks, parse(&overlapping));
}

test "container signature and root signature chunks are classified without coercion" {
    try @import("std").testing.expectEqual(ChunkKind.dxil, classifyFourCc(fourCc("DXIL")));
    try @import("std").testing.expectEqual(ChunkKind.root_signature, classifyFourCc(fourCc("RTS0")));
    try @import("std").testing.expectEqual(ChunkKind.other, classifyFourCc(fourCc("UNKN")));
}
