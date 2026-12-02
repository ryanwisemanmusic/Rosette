//! Bounded reader for the DXIL program payload inside a DXBC container.
//!
//! This validates the fixed program header and returns a borrowed view of the
//! LLVM bitcode. It does not validate DXIL instructions, verify the container
//! hash, or translate shaders. A backend must still run an appropriate DXIL
//! validator/translator before creating a host shader module.

const std = @import("std");
const dxbc_container = @import("dxbc_container.zig");

pub const ShaderKind = enum(u16) {
    pixel = 0,
    vertex = 1,
    geometry = 2,
    hull = 3,
    domain = 4,
    compute = 5,
    library = 6,
    ray_generation = 7,
    intersection = 8,
    any_hit = 9,
    closest_hit = 10,
    miss = 11,
    callable = 12,
    mesh = 13,
    amplification = 14,
    invalid = 15,
    _,
};

pub const Error = dxbc_container.Error || error{
    MissingDxilProgram,
    TruncatedProgramHeader,
    InvalidProgramSize,
    InvalidBitcodeMagic,
    InvalidBitcodeVersion,
    InvalidBitcodeOffset,
    InvalidBitcodeSize,
};

pub const Program = struct {
    shader_kind: ShaderKind,
    raw_shader_kind: u16,
    shader_model_major: u4,
    shader_model_minor: u4,
    dxil_version_major: u8,
    dxil_version_minor: u8,
    bitcode: []const u8,
    declared_program_size: u32,
};

const program_header_size: u32 = 24;
const bitcode_header_offset: u32 = 8;
const bitcode_header_size: u32 = 16;
const dxil_magic = dxbc_container.fourCc("DXIL");

/// Parse a complete DXBC container and locate its DXIL program part.
pub fn parseContainer(bytes: []const u8) Error!Program {
    const container = try dxbc_container.parse(bytes);
    const chunk = container.findKind(.dxil) orelse return error.MissingDxilProgram;
    return try parseProgramPart(chunk.payload);
}

/// Parse a DXIL chunk payload (not the 8-byte outer DXBC chunk header).
pub fn parseProgramPart(payload: []const u8) Error!Program {
    if (payload.len < program_header_size) return error.TruncatedProgramHeader;

    const program_version = readU32(payload, 0);
    const size_in_words = readU32(payload, 4);
    const declared_program_size = std.math.mul(u32, size_in_words, 4) catch return error.InvalidProgramSize;
    if (declared_program_size < program_header_size or declared_program_size > payload.len) {
        return error.InvalidProgramSize;
    }

    const dxil_magic_value = readU32(payload, bitcode_header_offset);
    if (dxil_magic_value != dxil_magic) return error.InvalidBitcodeMagic;
    const dxil_version = readU32(payload, bitcode_header_offset + 4);
    const bitcode_offset = readU32(payload, bitcode_header_offset + 8);
    const bitcode_size = readU32(payload, bitcode_header_offset + 12);
    if (bitcode_offset < bitcode_header_size) return error.InvalidBitcodeOffset;

    const bitcode_end = std.math.add(u64, bitcode_offset, bitcode_size) catch return error.InvalidBitcodeSize;
    const program_payload_size: u64 = @as(u64, declared_program_size) - bitcode_header_offset;
    if (bitcode_size == 0 or bitcode_end > program_payload_size) return error.InvalidBitcodeSize;

    const bitcode_start: usize = @intCast(bitcode_header_offset + bitcode_offset);
    const bitcode_end_index: usize = @intCast(bitcode_header_offset + bitcode_end);
    const shader_kind_raw: u16 = @truncate(program_version >> 16);
    const shader_major: u4 = @truncate((program_version >> 4) & 0xf);
    const shader_minor: u4 = @truncate(program_version & 0xf);

    return .{
        .shader_kind = if (shader_kind_raw <= @intFromEnum(ShaderKind.invalid))
            @enumFromInt(shader_kind_raw)
        else
            .invalid,
        .raw_shader_kind = shader_kind_raw,
        .shader_model_major = shader_major,
        .shader_model_minor = shader_minor,
        .dxil_version_major = @truncate(dxil_version >> 8),
        .dxil_version_minor = @truncate(dxil_version),
        .bitcode = payload[bitcode_start..bitcode_end_index],
        .declared_program_size = declared_program_size,
    };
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

fn dxilPartFixture() [40]u8 {
    var bytes = [_]u8{0} ** 40;
    // Vertex shader model 6.0; DXIL 1.0; four-byte LLVM bitcode sentinel.
    writeU32(&bytes, 0, (@as(u32, @intFromEnum(ShaderKind.vertex)) << 16) | 0x60);
    writeU32(&bytes, 4, @intCast(bytes.len / 4));
    writeU32(&bytes, 8, dxil_magic);
    writeU32(&bytes, 12, 0x100);
    writeU32(&bytes, 16, bitcode_header_size);
    writeU32(&bytes, 20, 4);
    @memcpy(bytes[24..28], "BC\xc0\xde");
    return bytes;
}

fn dxbcFixture() [84]u8 {
    var bytes = [_]u8{0} ** 84;
    const payload = dxilPartFixture();
    writeU32(&bytes, 0, dxbc_container.magic);
    writeU32(&bytes, 20, 1);
    writeU32(&bytes, 24, @intCast(bytes.len));
    writeU32(&bytes, 28, 1);
    writeU32(&bytes, 32, 36);
    writeU32(&bytes, 36, dxbc_container.fourCc("DXIL"));
    writeU32(&bytes, 40, @intCast(payload.len));
    @memcpy(bytes[44..84], &payload);
    return bytes;
}

test "DXIL program parser returns stage, versions, and a bounded LLVM payload" {
    const program_bytes = dxilPartFixture();
    const program = try parseProgramPart(&program_bytes);
    try std.testing.expectEqual(ShaderKind.vertex, program.shader_kind);
    try std.testing.expectEqual(@as(u4, 6), program.shader_model_major);
    try std.testing.expectEqual(@as(u4, 0), program.shader_model_minor);
    try std.testing.expectEqual(@as(u8, 1), program.dxil_version_major);
    try std.testing.expectEqual(@as(u8, 0), program.dxil_version_minor);
    try std.testing.expectEqual(@as(u32, 40), program.declared_program_size);
    try std.testing.expectEqualSlices(u8, "BC\xc0\xde", program.bitcode);
}

test "DXIL parser composes with the bounded outer container parser" {
    const bytes = dxbcFixture();
    const program = try parseContainer(&bytes);
    try std.testing.expectEqual(ShaderKind.vertex, program.shader_kind);
    try std.testing.expectEqualSlices(u8, "BC\xc0\xde", program.bitcode);

    var no_dxil = bytes;
    writeU32(&no_dxil, 36, dxbc_container.fourCc("RTS0"));
    try std.testing.expectError(error.MissingDxilProgram, parseContainer(&no_dxil));
}

test "DXIL parser rejects bad header sizes, magic, version ranges, and bitcode bounds" {
    var bytes = dxilPartFixture();
    try std.testing.expectError(error.TruncatedProgramHeader, parseProgramPart(bytes[0..23]));

    bytes = dxilPartFixture();
    writeU32(&bytes, 4, 5);
    try std.testing.expectError(error.InvalidProgramSize, parseProgramPart(&bytes));

    bytes = dxilPartFixture();
    writeU32(&bytes, 8, 0);
    try std.testing.expectError(error.InvalidBitcodeMagic, parseProgramPart(&bytes));

    bytes = dxilPartFixture();
    writeU32(&bytes, 16, 15);
    try std.testing.expectError(error.InvalidBitcodeOffset, parseProgramPart(&bytes));

    bytes = dxilPartFixture();
    writeU32(&bytes, 16, 0xffff_ffff);
    try std.testing.expectError(error.InvalidBitcodeSize, parseProgramPart(&bytes));

    bytes = dxilPartFixture();
    writeU32(&bytes, 20, 0);
    try std.testing.expectError(error.InvalidBitcodeSize, parseProgramPart(&bytes));

    bytes = dxilPartFixture();
    writeU32(&bytes, 4, 0xffff_ffff);
    try std.testing.expectError(error.InvalidProgramSize, parseProgramPart(&bytes));
}

test "unknown DXIL shader kinds remain explicit and are not coerced to a stage" {
    var bytes = dxilPartFixture();
    writeU32(&bytes, 0, (@as(u32, 0x50) << 16) | 0x60);
    const program = try parseProgramPart(&bytes);
    try std.testing.expectEqual(ShaderKind.invalid, program.shader_kind);
    try std.testing.expectEqual(@as(u16, 0x50), program.raw_shader_kind);
}
