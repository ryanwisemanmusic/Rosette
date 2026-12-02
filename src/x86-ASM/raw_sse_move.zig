//! Legacy SSE register/memory move semantics for the i386 raw guest bridge.
//!
//! This module deliberately covers only the decoded move families admitted by
//! raw_decoder. Unsupported encodings remain visible to the fail-closed path.

const std = @import("std");
const raw_decode = @import("raw_decoder.zig");
const reg_map = @import("register_mapping.zig");
const highway = @import("isa_highway");

const Register = reg_map.Register;
const RegisterFile = reg_map.RegisterFile;
const Memory = reg_map.Memory;
const Width = highway.Width;

pub const ExecuteError = error{
    InvalidInstruction,
    InvalidAddress,
    UnmappedMemory,
    MisalignedMemoryOperand,
};

fn xmmIndex(encoded: u3) usize {
    return @intCast(encoded);
}

fn resolveAddress(decoded: raw_decode.DecodedInstruction, regs: *const RegisterFile) ExecuteError!u32 {
    const operand = decoded.operand orelse return error.InvalidInstruction;
    const effective = switch (operand) {
        .mem => |address| address.resolve(regs) orelse return error.InvalidAddress,
        .reg => return error.InvalidInstruction,
    };
    const base: u32 = switch (decoded.segment_override orelse return effective) {
        .cs => regs.cs_desc.base,
        .ds => regs.ds_desc.base,
        .es => regs.es_desc.base,
        .fs => regs.fs_desc.base,
        .gs => regs.gs_desc.base,
        .ss => regs.ss_desc.base,
    };
    return std.math.add(u32, base, effective) catch error.InvalidAddress;
}

fn validateSpan(memory: *const Memory, address: u32, byte_count: usize, access: highway.MemoryAccess) bool {
    if (byte_count == 4) return highway.validateRange(memory.base, memory.data.len, address, .bits32, access, true).allowed();
    if (byte_count == 8) return highway.validateRange(memory.base, memory.data.len, address, .bits64, access, true).allowed();
    if (byte_count != 16) return false;
    const second = std.math.add(u32, address, 8) catch return false;
    return highway.validateRange(memory.base, memory.data.len, address, .bits64, access, true).allowed() and
        highway.validateRange(memory.base, memory.data.len, second, .bits64, access, true).allowed();
}

fn readSpan(memory: *const Memory, address: u32, byte_count: usize) [16]u8 {
    var bytes = [_]u8{0} ** 16;
    var offset: usize = 0;
    while (offset < byte_count) : (offset += 4) {
        const current = address + @as(u32, @intCast(offset));
        std.mem.writeInt(u32, bytes[offset..][0..4], memory.read32(current), .little);
    }
    return bytes;
}

fn writeSpan(memory: *Memory, address: u32, bytes: [16]u8, byte_count: usize) void {
    var offset: usize = 0;
    while (offset < byte_count) : (offset += 4) {
        const current = address + @as(u32, @intCast(offset));
        memory.write32(current, std.mem.readInt(u32, bytes[offset..][0..4], .little));
    }
}

fn checkMemory(memory: *const Memory, address: u32, byte_count: usize, access: highway.MemoryAccess, aligned: bool) ExecuteError!void {
    if (aligned and address & 0x0F != 0) return error.MisalignedMemoryOperand;
    if (!validateSpan(memory, address, byte_count, access)) return error.UnmappedMemory;
}

fn readGpr(regs: *const RegisterFile, register: Register) u32 {
    return regs.get(register);
}

fn writeGpr(regs: *RegisterFile, register: Register, value: u32) void {
    regs.set(register, value);
}

pub fn execute(regs: *RegisterFile, memory: *Memory, decoded: raw_decode.DecodedInstruction) ExecuteError!void {
    if (decoded.op != .sse_move) return error.InvalidInstruction;
    const kind = decoded.xmm_move_kind orelse return error.InvalidInstruction;
    const vector_reg = xmmIndex(decoded.xmm_register orelse return error.InvalidInstruction);
    const operand = decoded.operand orelse return error.InvalidInstruction;
    const byte_count: usize = switch (kind) {
        .packed_aligned, .packed_unaligned => 16,
        .scalar64, .mmx_qword, .qword_zero_upper, .qword_store_zero_upper, .low_qword_partial, .high_qword_partial => 8,
        .scalar32, .mmx_dword, .dword => 4,
    };
    const aligned = kind == .packed_aligned;
    const access: highway.MemoryAccess = if (decoded.xmm_store) .write else .read;

    if (decoded.mmx_form) {
        if (kind != .mmx_qword and kind != .mmx_dword) return error.InvalidInstruction;
        const modrm = decoded.modrm orelse return error.InvalidInstruction;
        const transfer_bytes: usize = if (kind == .mmx_qword) 8 else 4;
        if (decoded.xmm_store) {
            const value = regs.fpu.mmx[vector_reg];
            switch (operand) {
                .reg => |destination| {
                    if (kind == .mmx_dword) {
                        writeGpr(regs, destination, @truncate(value));
                    } else {
                        regs.fpu.mmx[@intCast(@intFromEnum(destination))] = value;
                    }
                },
                .mem => {
                    const address = try resolveAddress(decoded, regs);
                    try checkMemory(memory, address, transfer_bytes, .write, false);
                    memory.write32(address, @truncate(value));
                    if (transfer_bytes == 8) {
                        const upper = std.math.add(u32, address, 4) catch return error.InvalidAddress;
                        memory.write32(upper, @truncate(value >> 32));
                    }
                },
            }
        } else {
            const value = switch (operand) {
                .reg => if (kind == .mmx_dword)
                    @as(u64, readGpr(regs, @enumFromInt(modrm.rm)))
                else
                    regs.fpu.mmx[modrm.rm],
                .mem => blk: {
                    const address = try resolveAddress(decoded, regs);
                    try checkMemory(memory, address, transfer_bytes, .read, false);
                    const low: u64 = memory.read32(address);
                    if (transfer_bytes == 4) break :blk low;
                    const upper = std.math.add(u32, address, 4) catch return error.InvalidAddress;
                    break :blk low | (@as(u64, memory.read32(upper)) << 32);
                },
            };
            regs.fpu.mmx[vector_reg] = if (transfer_bytes == 4) @as(u64, @as(u32, @truncate(value))) else value;
        }
        regs.fpu.mmx_active = true;
        regs.fpu.x87_top = 0;
        regs.fpu.tag = 0;
        regs.fpu.status &= ~@as(u16, 0x3800);
        return;
    }

    if (decoded.xmm_gpr_transfer) {
        if (decoded.xmm_store) {
            const value = std.mem.readInt(u32, regs.fpu.xmm[vector_reg][0..4], .little);
            switch (operand) {
                .reg => |gpr| writeGpr(regs, gpr, value),
                .mem => {
                    const address = try resolveAddress(decoded, regs);
                    try checkMemory(memory, address, byte_count, .write, false);
                    memory.write32(address, value);
                },
            }
        } else {
            const value = switch (operand) {
                .reg => |gpr| readGpr(regs, gpr),
                .mem => blk: {
                    const address = try resolveAddress(decoded, regs);
                    try checkMemory(memory, address, byte_count, .read, false);
                    break :blk memory.read32(address);
                },
            };
            regs.fpu.xmm[vector_reg] = [_]u8{0} ** 16;
            std.mem.writeInt(u32, regs.fpu.xmm[vector_reg][0..4], value, .little);
        }
        return;
    }

    switch (kind) {
        .packed_aligned, .packed_unaligned => {
            if (decoded.xmm_store) {
                const source = regs.fpu.xmm[vector_reg];
                switch (operand) {
                    .reg => |destination| regs.fpu.xmm[xmmIndex(@intCast(@intFromEnum(destination)))] = source,
                    .mem => {
                        const address = try resolveAddress(decoded, regs);
                        try checkMemory(memory, address, byte_count, .write, aligned);
                        writeSpan(memory, address, source, byte_count);
                    },
                }
            } else {
                const source = switch (operand) {
                    .reg => |source| regs.fpu.xmm[xmmIndex(@intCast(@intFromEnum(source)))],
                    .mem => blk: {
                        const address = try resolveAddress(decoded, regs);
                        try checkMemory(memory, address, byte_count, access, aligned);
                        break :blk readSpan(memory, address, byte_count);
                    },
                };
                regs.fpu.xmm[vector_reg] = source;
            }
        },
        .scalar32, .scalar64 => {
            if (decoded.xmm_store) {
                const source = regs.fpu.xmm[vector_reg];
                switch (operand) {
                    .reg => |destination| {
                        const target = &regs.fpu.xmm[xmmIndex(@intCast(@intFromEnum(destination)))];
                        @memcpy(target[0..byte_count], source[0..byte_count]);
                    },
                    .mem => {
                        const address = try resolveAddress(decoded, regs);
                        try checkMemory(memory, address, byte_count, .write, false);
                        writeSpan(memory, address, source, byte_count);
                    },
                }
            } else switch (operand) {
                .reg => |source_index| {
                    const source = regs.fpu.xmm[xmmIndex(@intCast(@intFromEnum(source_index)))];
                    @memcpy(regs.fpu.xmm[vector_reg][0..byte_count], source[0..byte_count]);
                },
                .mem => {
                    const address = try resolveAddress(decoded, regs);
                    try checkMemory(memory, address, byte_count, .read, false);
                    const source = readSpan(memory, address, byte_count);
                    regs.fpu.xmm[vector_reg] = [_]u8{0} ** 16;
                    @memcpy(regs.fpu.xmm[vector_reg][0..byte_count], source[0..byte_count]);
                },
            }
        },
        .qword_zero_upper => {
            const low_qword = switch (operand) {
                .reg => |source_index| regs.fpu.xmm[@intCast(@intFromEnum(source_index))][0..8].*,
                .mem => blk: {
                    const address = try resolveAddress(decoded, regs);
                    try checkMemory(memory, address, 8, .read, false);
                    const value = @as(u64, memory.read32(address)) |
                        (@as(u64, memory.read32(address + 4)) << 32);
                    var bytes: [8]u8 = undefined;
                    std.mem.writeInt(u64, &bytes, value, .little);
                    break :blk bytes;
                },
            };
            regs.fpu.xmm[vector_reg] = [_]u8{0} ** 16;
            @memcpy(regs.fpu.xmm[vector_reg][0..8], &low_qword);
        },
        .qword_store_zero_upper => {
            const low_qword = regs.fpu.xmm[vector_reg][0..8].*;
            switch (operand) {
                .reg => |destination| {
                    const target = &regs.fpu.xmm[xmmIndex(@intCast(@intFromEnum(destination)))];
                    target.* = [_]u8{0} ** 16;
                    @memcpy(target[0..8], &low_qword);
                },
                .mem => {
                    const address = try resolveAddress(decoded, regs);
                    try checkMemory(memory, address, 8, .write, false);
                    memory.write32(address, std.mem.readInt(u32, low_qword[0..4], .little));
                    memory.write32(address + 4, std.mem.readInt(u32, low_qword[4..8], .little));
                },
            }
        },
        .low_qword_partial, .high_qword_partial => {
            const high = kind == .high_qword_partial;
            const target_offset: usize = if (high) 8 else 0;
            if (decoded.xmm_store) {
                const address = switch (operand) {
                    .mem => try resolveAddress(decoded, regs),
                    .reg => return error.InvalidInstruction,
                };
                try checkMemory(memory, address, 8, .write, false);
                memory.write32(address, std.mem.readInt(u32, regs.fpu.xmm[vector_reg][target_offset..][0..4], .little));
                const upper_address = std.math.add(u32, address, 4) catch return error.InvalidAddress;
                memory.write32(upper_address, std.mem.readInt(u32, regs.fpu.xmm[vector_reg][target_offset + 4 ..][0..4], .little));
            } else {
                var transferred: [8]u8 = undefined;
                switch (operand) {
                    .reg => |source_gpr| {
                        const source = regs.fpu.xmm[@intCast(@intFromEnum(source_gpr))];
                        const source_offset: usize = if (decoded.opcode == 0x12) 8 else 0;
                        @memcpy(&transferred, source[source_offset..][0..8]);
                    },
                    .mem => {
                        const address = try resolveAddress(decoded, regs);
                        try checkMemory(memory, address, 8, .read, false);
                        const loaded = readSpan(memory, address, 8);
                        @memcpy(&transferred, loaded[0..8]);
                    },
                }
                @memcpy(regs.fpu.xmm[vector_reg][target_offset..][0..8], &transferred);
            }
        },
        .mmx_qword, .mmx_dword => unreachable,
        .dword => unreachable,
    }
}

test "legacy SSE move operand sizes and zeroing rules" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;
    regs.eax = 0x1010;
    regs.fpu.xmm[1] = [_]u8{0xA5} ** 16;
    memory.write32(0x1010, 0x1234_5678);

    const scalar_load = try decoder.decodeInstruction(0x2000, &.{ 0xF3, 0x0F, 0x10, 0x08 });
    try execute(&regs, &memory, scalar_load);
    try testing.expectEqual(@as(u32, 0x1234_5678), std.mem.readInt(u32, regs.fpu.xmm[1][0..4], .little));
    try testing.expectEqual([_]u8{0} ** 12, regs.fpu.xmm[1][4..16].*);

    regs.fpu.xmm[2] = [_]u8{0xCC} ** 16;
    regs.fpu.xmm[1][0..4].* = [_]u8{ 1, 2, 3, 4 };
    const scalar_register = try decoder.decodeInstruction(0x2004, &.{ 0xF3, 0x0F, 0x10, 0xD1 });
    try execute(&regs, &memory, scalar_register);
    try testing.expectEqual([_]u8{ 1, 2, 3, 4 }, regs.fpu.xmm[2][0..4].*);
    try testing.expectEqual([_]u8{0xCC} ** 12, regs.fpu.xmm[2][4..16].*);

    regs.ecx = 0xDEAD_BEEF;
    const movd_load = try decoder.decodeInstruction(0x2008, &.{ 0x66, 0x0F, 0x6E, 0xC1 });
    try execute(&regs, &memory, movd_load);
    try testing.expectEqual(@as(u32, 0xDEAD_BEEF), std.mem.readInt(u32, regs.fpu.xmm[0][0..4], .little));
    try testing.expectEqual([_]u8{0} ** 12, regs.fpu.xmm[0][4..16].*);
}

test "MMX MOVQ aliases MMX state and SSE2 MOVQ zeroes the high qword" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;
    regs.eax = 0x1010;
    regs.fpu.mmx[1] = 0x0123_4567_89AB_CDEF;

    const mmx_register = try decoder.decodeInstruction(0x2000, &.{ 0x0F, 0x6F, 0xC1 });
    try execute(&regs, &memory, mmx_register);
    try testing.expectEqual(@as(u64, 0x0123_4567_89AB_CDEF), regs.fpu.mmx[0]);
    try testing.expect(regs.fpu.mmx_active);
    try testing.expectEqual(@as(u16, 0), regs.fpu.tag);

    regs.fpu.mmx[2] = 0xFEDC_BA98_7654_3210;
    const mmx_store = try decoder.decodeInstruction(0x2003, &.{ 0x0F, 0x7F, 0x10 });
    try execute(&regs, &memory, mmx_store);
    try testing.expectEqual(@as(u32, 0x7654_3210), memory.read32(0x1010));
    try testing.expectEqual(@as(u32, 0xFEDC_BA98), memory.read32(0x1014));

    regs.fpu.xmm[1] = [_]u8{0xA5} ** 16;
    regs.fpu.xmm[2] = [_]u8{0x5A} ** 16;
    const sse2_register = try decoder.decodeInstruction(0x2006, &.{ 0xF3, 0x0F, 0x7E, 0xD1 });
    try execute(&regs, &memory, sse2_register);
    try testing.expectEqual(regs.fpu.xmm[1][0..8].*, regs.fpu.xmm[2][0..8].*);
    try testing.expectEqual([_]u8{0} ** 8, regs.fpu.xmm[2][8..16].*);

    regs.ecx = 0xA1B2_C3D4;
    const mmx_dword_load = try decoder.decodeInstruction(0x200A, &.{ 0x0F, 0x6E, 0xC1 });
    try execute(&regs, &memory, mmx_dword_load);
    try testing.expectEqual(@as(u64, 0x0000_0000_A1B2_C3D4), regs.fpu.mmx[0]);

    regs.fpu.mmx[1] = 0xFEDC_BA98_7654_3210;
    const mmx_dword_store = try decoder.decodeInstruction(0x200D, &.{ 0x0F, 0x7E, 0xC9 });
    try execute(&regs, &memory, mmx_dword_store);
    try testing.expectEqual(@as(u32, 0x7654_3210), regs.ecx);
}

test "partial XMM qword moves preserve the other half and MOVNTDQ enforces alignment" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0} ** 128;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;
    regs.eax = 0x1010;
    regs.fpu.xmm[0] = [_]u8{0xA5} ** 16;
    regs.fpu.xmm[1] = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    memory.write32(0x1010, 0x1122_3344);
    memory.write32(0x1014, 0x5566_7788);

    const movlpd = try decoder.decodeInstruction(0x2100, &.{ 0x66, 0x0F, 0x12, 0x00 });
    try testing.expectEqual(decoder.DecodeStatus.executable, movlpd.status);
    try execute(&regs, &memory, movlpd);
    try testing.expectEqual([_]u8{ 0x44, 0x33, 0x22, 0x11, 0x88, 0x77, 0x66, 0x55 }, regs.fpu.xmm[0][0..8].*);
    try testing.expectEqual([_]u8{0xA5} ** 8, regs.fpu.xmm[0][8..16].*);

    const movhlps = try decoder.decodeInstruction(0x2104, &.{ 0x0F, 0x12, 0xC1 });
    try execute(&regs, &memory, movhlps);
    try testing.expectEqual([_]u8{ 8, 9, 10, 11, 12, 13, 14, 15 }, regs.fpu.xmm[0][0..8].*);
    try testing.expectEqual([_]u8{0xA5} ** 8, regs.fpu.xmm[0][8..16].*);

    regs.eax = 0x1020;
    const movntdq = try decoder.decodeInstruction(0x2107, &.{ 0x66, 0x0F, 0xE7, 0x00 });
    try testing.expectEqual(decoder.DecodeStatus.executable, movntdq.status);
    try execute(&regs, &memory, movntdq);
    try testing.expectEqual(@as(u32, 0x0B0A_0908), memory.read32(0x1020));
    try testing.expectEqual(@as(u32, 0x0F0E_0D0C), memory.read32(0x1024));

    regs.eax = 0x1021;
    try testing.expectError(error.MisalignedMemoryOperand, execute(&regs, &memory, movntdq));
}

test "non-temporal XMM/MMX stores and SSE2 MOVQ store use checked destinations" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0} ** 128;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;
    regs.eax = 0x1020;
    regs.fpu.xmm[0] = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    regs.fpu.mmx[1] = 0x0123_4567_89AB_CDEF;

    const movntps = try decoder.decodeInstruction(0x2200, &.{ 0x0F, 0x2B, 0x00 });
    try testing.expectEqual(decoder.DecodeStatus.executable, movntps.status);
    try testing.expectEqualStrings("movntps", movntps.mnemonic);
    try execute(&regs, &memory, movntps);
    try testing.expectEqual(@as(u32, 0x0302_0100), memory.read32(0x1020));

    regs.eax = 0x1040;
    const movntpd = try decoder.decodeInstruction(0x2203, &.{ 0x66, 0x0F, 0x2B, 0x00 });
    try testing.expectEqual(decoder.DecodeStatus.executable, movntpd.status);
    try testing.expectEqualStrings("movntpd", movntpd.mnemonic);
    try execute(&regs, &memory, movntpd);
    try testing.expectEqual(@as(u32, 0x0B0A_0908), memory.read32(0x1040));

    regs.eax = 0x1060;
    const movntq = try decoder.decodeInstruction(0x2207, &.{ 0x0F, 0xE7, 0x08 });
    try testing.expectEqual(decoder.DecodeStatus.executable, movntq.status);
    try testing.expect(movntq.mmx_form);
    try testing.expectEqualStrings("movntq", movntq.mnemonic);
    try execute(&regs, &memory, movntq);
    try testing.expectEqual(@as(u32, 0x89AB_CDEF), memory.read32(0x1060));
    try testing.expectEqual(@as(u32, 0x0123_4567), memory.read32(0x1064));

    regs.eax = 0x1080;
    const movq_store = try decoder.decodeInstruction(0x220A, &.{ 0x66, 0x0F, 0xD6, 0x00 });
    try testing.expectEqual(decoder.DecodeStatus.executable, movq_store.status);
    try execute(&regs, &memory, movq_store);
    try testing.expectEqual(@as(u32, 0x0302_0100), memory.read32(0x1080));
    try testing.expectEqual(@as(u32, 0x0706_0504), memory.read32(0x1084));

    const movq_register = try decoder.decodeInstruction(0x220E, &.{ 0x66, 0x0F, 0xD6, 0xC1 });
    try execute(&regs, &memory, movq_register);
    try testing.expectEqual(regs.fpu.xmm[0][0..8].*, regs.fpu.xmm[1][0..8].*);
    try testing.expectEqual([_]u8{0} ** 8, regs.fpu.xmm[1][8..16].*);
}
