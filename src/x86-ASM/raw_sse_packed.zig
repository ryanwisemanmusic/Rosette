//! SSE packed logical and low-lane unpack operations used by the i386 bridge.
//! Only XMM forms admitted by raw_decoder execute here; MMX and invalid prefix
//! combinations remain fail-closed.

const std = @import("std");
const raw_decode = @import("raw_decoder.zig");
const reg_map = @import("register_mapping.zig");
const highway = @import("isa_highway");
const raw_sse_scalar = @import("raw_sse_scalar.zig");

const RegisterFile = reg_map.RegisterFile;
const Memory = reg_map.Memory;

pub const ExecuteError = error{
    InvalidInstruction,
    InvalidAddress,
    UnmappedMemory,
    UnmaskedSseException,
};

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

fn readVector(memory: *const Memory, address: u32) ExecuteError![16]u8 {
    const second = std.math.add(u32, address, 8) catch return error.InvalidAddress;
    if (!highway.validateRange(memory.base, memory.data.len, address, .bits64, .read, true).allowed() or
        !highway.validateRange(memory.base, memory.data.len, second, .bits64, .read, true).allowed())
        return error.UnmappedMemory;
    var result: [16]u8 = undefined;
    std.mem.writeInt(u32, result[0..4], memory.read32(address), .little);
    std.mem.writeInt(u32, result[4..8], memory.read32(address + 4), .little);
    std.mem.writeInt(u32, result[8..12], memory.read32(second), .little);
    std.mem.writeInt(u32, result[12..16], memory.read32(second + 4), .little);
    return result;
}

fn readMmx(memory: *const Memory, address: u32) ExecuteError![16]u8 {
    if (!highway.validateRange(memory.base, memory.data.len, address, .bits64, .read, true).allowed())
        return error.UnmappedMemory;
    const high_address = std.math.add(u32, address, 4) catch return error.InvalidAddress;
    var result = [_]u8{0} ** 16;
    std.mem.writeInt(u64, result[0..8], @as(u64, memory.read32(address)) | (@as(u64, memory.read32(high_address)) << 32), .little);
    return result;
}

const ShiftDirection = enum { left, right, arithmetic_right };
const ShiftConfig = struct { bits: u8, direction: ShiftDirection };

fn readPackedLane(bytes: *const [16]u8, offset: usize, lane_bits: u8) u64 {
    return switch (lane_bits) {
        16 => std.mem.readInt(u16, bytes[offset..][0..2], .little),
        32 => std.mem.readInt(u32, bytes[offset..][0..4], .little),
        64 => std.mem.readInt(u64, bytes[offset..][0..8], .little),
        else => unreachable,
    };
}

fn writePackedLane(bytes: *[16]u8, offset: usize, lane_bits: u8, value: u64) void {
    switch (lane_bits) {
        16 => std.mem.writeInt(u16, bytes[offset..][0..2], @truncate(value), .little),
        32 => std.mem.writeInt(u32, bytes[offset..][0..4], @truncate(value), .little),
        64 => std.mem.writeInt(u64, bytes[offset..][0..8], value, .little),
        else => unreachable,
    }
}

fn shiftPackedLanes(
    old_destination: *const [16]u8,
    result: *[16]u8,
    active_bytes: usize,
    kind: raw_decode.SsePackedKind,
    count: u64,
) void {
    const config: ShiftConfig = switch (kind) {
        .shift_right_logical_words => .{ .bits = @as(u8, 16), .direction = ShiftDirection.right },
        .shift_right_arithmetic_words => .{ .bits = @as(u8, 16), .direction = ShiftDirection.arithmetic_right },
        .shift_left_logical_words => .{ .bits = @as(u8, 16), .direction = ShiftDirection.left },
        .shift_right_logical_dwords => .{ .bits = @as(u8, 32), .direction = ShiftDirection.right },
        .shift_right_arithmetic_dwords => .{ .bits = @as(u8, 32), .direction = ShiftDirection.arithmetic_right },
        .shift_left_logical_dwords => .{ .bits = @as(u8, 32), .direction = ShiftDirection.left },
        .shift_right_logical_qwords => .{ .bits = @as(u8, 64), .direction = ShiftDirection.right },
        .shift_left_logical_qwords => .{ .bits = @as(u8, 64), .direction = ShiftDirection.left },
        else => unreachable,
    };
    const lane_bits = config.bits;
    const lane_bytes: usize = lane_bits / 8;
    const mask: u64 = switch (lane_bits) {
        16 => std.math.maxInt(u16),
        32 => std.math.maxInt(u32),
        64 => std.math.maxInt(u64),
        else => unreachable,
    };
    var offset: usize = 0;
    while (offset < active_bytes) : (offset += lane_bytes) {
        const lane = readPackedLane(old_destination, offset, lane_bits);
        const negative = if (lane_bits == 16)
            @as(i16, @bitCast(@as(u16, @truncate(lane)))) < 0
        else
            @as(i32, @bitCast(@as(u32, @truncate(lane)))) < 0;
        const shifted: u64 = if (count >= lane_bits) blk: {
            break :blk if (config.direction == .arithmetic_right and negative) mask else 0;
        } else blk: {
            const amount: u6 = @intCast(count);
            break :blk switch (config.direction) {
                .left => (lane << amount) & mask,
                .right => lane >> amount,
                .arithmetic_right => if (lane_bits == 16)
                    @as(u64, @bitCast(@as(i64, @as(i16, @bitCast(@as(u16, @truncate(lane))))) >> amount)) & mask
                else
                    @as(u64, @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(lane))))) >> amount)) & mask,
            };
        };
        writePackedLane(result, offset, lane_bits, shifted);
    }
}

fn shiftPackedBytes(
    old_destination: *const [16]u8,
    result: *[16]u8,
    count: u64,
    active_bytes: usize,
    direction: ShiftDirection,
) void {
    result.* = [_]u8{0} ** 16;
    if (count >= active_bytes) return;
    const distance: usize = @intCast(count);
    for (0..active_bytes) |destination| {
        const source = switch (direction) {
            .right => destination + distance,
            .left => if (destination < distance) continue else destination - distance,
            .arithmetic_right => unreachable,
        };
        if (source < active_bytes) result[destination] = old_destination[source];
    }
}

fn sourceVector(decoded: raw_decode.DecodedInstruction, regs: *const RegisterFile, memory: *const Memory) ExecuteError![16]u8 {
    const operand = decoded.operand orelse return error.InvalidInstruction;
    if (decoded.mmx_form) {
        const modrm = decoded.modrm orelse return error.InvalidInstruction;
        return switch (operand) {
            .reg => blk: {
                var bytes = [_]u8{0} ** 16;
                std.mem.writeInt(u64, bytes[0..8], regs.fpu.mmx[modrm.rm], .little);
                break :blk bytes;
            },
            .mem => {
                const address = try resolveAddress(decoded, regs);
                return try readMmx(memory, address);
            },
        };
    }
    return switch (operand) {
        .reg => |register| regs.fpu.xmm[@intCast(@intFromEnum(register))],
        .mem => {
            const address = try resolveAddress(decoded, regs);
            return try readVector(memory, address);
        },
    };
}

fn executeMaskedMove(regs: *RegisterFile, memory: *Memory, decoded: raw_decode.DecodedInstruction) ExecuteError!void {
    const modrm = decoded.modrm orelse return error.InvalidInstruction;
    if (modrm.mod != 3) return error.InvalidInstruction;
    const byte_count: usize = if (decoded.mmx_form) 8 else 16;
    var source = [_]u8{0} ** 16;
    var mask = [_]u8{0} ** 16;
    if (decoded.mmx_form) {
        std.mem.writeInt(u64, source[0..8], regs.fpu.mmx[modrm.reg], .little);
        std.mem.writeInt(u64, mask[0..8], regs.fpu.mmx[modrm.rm], .little);
    } else {
        source = regs.fpu.xmm[modrm.reg];
        mask = regs.fpu.xmm[modrm.rm];
    }

    const segment = decoded.segment_override orelse .ds;
    const segment_base = switch (segment) {
        .cs => regs.cs_desc.base,
        .ds => regs.ds_desc.base,
        .es => regs.es_desc.base,
        .fs => regs.fs_desc.base,
        .gs => regs.gs_desc.base,
        .ss => regs.ss_desc.base,
    };
    var addresses: [16]u32 = undefined;
    var selected = [_]bool{false} ** 16;
    for (0..byte_count) |lane| {
        if (mask[lane] & 0x80 == 0) continue;
        const offset = regs.edi +% @as(u32, @intCast(lane));
        const address = std.math.add(u32, segment_base, offset) catch return error.InvalidAddress;
        if (!highway.validateRange(memory.base, memory.data.len, address, .bits8, .write, true).allowed())
            return error.UnmappedMemory;
        addresses[lane] = address;
        selected[lane] = true;
    }

    // Validate every selected lane before committing any store. The bridge
    // currently stops rather than delivering a guest page fault, so this
    // preserves transactional state on an unhandled fault boundary.
    for (0..byte_count) |lane| {
        if (selected[lane]) memory.write8(addresses[lane], source[lane]);
    }
    if (decoded.mmx_form) {
        regs.fpu.mmx_active = true;
        regs.fpu.x87_top = 0;
        regs.fpu.tag = 0;
        regs.fpu.status &= ~@as(u16, 0x3800);
    }
}

fn executeInsertWord(regs: *RegisterFile, memory: *Memory, decoded: raw_decode.DecodedInstruction) ExecuteError!void {
    const destination = decoded.xmm_register orelse return error.InvalidInstruction;
    const source: u16 = switch (decoded.operand orelse return error.InvalidInstruction) {
        .reg => |register| @truncate(regs.get(register)),
        .mem => blk: {
            const address = try resolveAddress(decoded, regs);
            if (!highway.validateRange(memory.base, memory.data.len, address, .bits16, .read, true).allowed()) return error.UnmappedMemory;
            break :blk memory.read16(address);
        },
    };
    executeInsertWordValue(regs, decoded, destination, source);
}

fn executeInsertWordValue(
    regs: *RegisterFile,
    decoded: raw_decode.DecodedInstruction,
    destination: u3,
    value: u16,
) void {
    var bytes = [_]u8{0} ** 16;
    if (decoded.mmx_form) {
        std.mem.writeInt(u64, bytes[0..8], regs.fpu.mmx[destination], .little);
    } else {
        bytes = regs.fpu.xmm[destination];
    }
    const lane_count: u8 = if (decoded.mmx_form) 4 else 8;
    const lane: usize = decoded.immediate & (lane_count - 1);
    std.mem.writeInt(u16, bytes[lane * 2 ..][0..2], value, .little);
    if (decoded.mmx_form) {
        commitMmx(regs, destination, std.mem.readInt(u64, bytes[0..8], .little));
    } else {
        regs.fpu.xmm[destination] = bytes;
    }
}

fn threeDNowOperand(bits: u32) f32 {
    // AMD 3DNow treats exponent zero as signed zero. Infinities and NaNs are
    // documented as unsupported inputs; preserve IEEE behavior for those
    // encodings as the deterministic bridge policy.
    if (bits & 0x7F80_0000 == 0) return @bitCast(bits & 0x8000_0000);
    return @bitCast(bits);
}

fn threeDNowArithmetic(kind: raw_decode.SsePackedKind, lhs_bits: u32, rhs_bits: u32) u32 {
    const lhs = threeDNowOperand(lhs_bits);
    const rhs = threeDNowOperand(rhs_bits);
    const value: f32 = switch (kind) {
        .mmx_float_add, .mmx_float_accumulate => lhs + rhs,
        .mmx_float_subtract => lhs - rhs,
        .mmx_float_reverse_subtract => rhs - lhs,
        .mmx_float_multiply => lhs * rhs,
        else => unreachable,
    };
    const value_bits: u32 = @bitCast(value);
    const exponent = value_bits & 0x7F80_0000;
    if (exponent == 0x7F80_0000 and value_bits & 0x007F_FFFF == 0)
        return (value_bits & 0x8000_0000) | 0x7F7F_FFFF;
    if (exponent == 0) return value_bits & 0x8000_0000;
    return value_bits;
}

fn execute3DNow(regs: *RegisterFile, memory: *Memory, decoded: raw_decode.DecodedInstruction, kind: raw_decode.SsePackedKind) ExecuteError!void {
    const destination = decoded.xmm_register orelse return error.InvalidInstruction;
    if (!decoded.mmx_form) return error.InvalidInstruction;
    const source = try sourceVector(decoded, regs, memory);
    var result: [8]u8 = undefined;
    const old_destination = regs.fpu.mmx[destination];
    switch (kind) {
        .mmx_float_add, .mmx_float_subtract, .mmx_float_reverse_subtract, .mmx_float_multiply => for (0..2) |lane| {
            const offset = lane * 4;
            const lhs_bits: u32 = @truncate(old_destination >> @as(u6, @intCast(lane * 32)));
            const rhs_bits = std.mem.readInt(u32, source[offset..][0..4], .little);
            std.mem.writeInt(u32, result[offset..][0..4], threeDNowArithmetic(kind, lhs_bits, rhs_bits), .little);
        },
        .mmx_float_accumulate => {
            const lhs_low: u32 = @truncate(old_destination);
            const lhs_high: u32 = @truncate(old_destination >> 32);
            const rhs_low = std.mem.readInt(u32, source[0..4], .little);
            const rhs_high = std.mem.readInt(u32, source[4..8], .little);
            std.mem.writeInt(u32, result[0..4], threeDNowArithmetic(.mmx_float_accumulate, lhs_low, lhs_high), .little);
            std.mem.writeInt(u32, result[4..8], threeDNowArithmetic(.mmx_float_accumulate, rhs_low, rhs_high), .little);
        },
        .mmx_i32_to_float => for (0..2) |lane| {
            const offset = lane * 4;
            const source_integer: i32 = @bitCast(std.mem.readInt(u32, source[offset..][0..4], .little));
            const converted: f32 = @floatFromInt(source_integer);
            std.mem.writeInt(u32, result[offset..][0..4], @bitCast(converted), .little);
        },
        .mmx_float_compare_equal, .mmx_float_compare_greater_equal, .mmx_float_compare_greater => for (0..2) |lane| {
            const offset = lane * 4;
            const lhs_bits: u32 = @truncate(old_destination >> @as(u6, @intCast(lane * 32)));
            const rhs_bits = std.mem.readInt(u32, source[offset..][0..4], .little);
            const lhs = threeDNowOperand(lhs_bits);
            const rhs = threeDNowOperand(rhs_bits);
            const matched = switch (kind) {
                .mmx_float_compare_equal => lhs == rhs,
                .mmx_float_compare_greater_equal => lhs >= rhs,
                .mmx_float_compare_greater => lhs > rhs,
                else => unreachable,
            };
            std.mem.writeInt(u32, result[offset..][0..4], if (matched) std.math.maxInt(u32) else 0, .little);
        },
        else => return error.InvalidInstruction,
    }
    commitMmx(regs, destination, std.mem.readInt(u64, result[0..8], .little));
}

fn commitMmx(regs: *RegisterFile, destination: u3, value: u64) void {
    regs.fpu.mmx[destination] = value;
    regs.fpu.mmx_active = true;
    regs.fpu.x87_top = 0;
    regs.fpu.tag = 0;
    regs.fpu.status &= ~@as(u16, 0x3800);
}

pub fn execute(regs: *RegisterFile, memory: *Memory, decoded: raw_decode.DecodedInstruction) ExecuteError!void {
    if (decoded.op != .sse_packed) return error.InvalidInstruction;
    const kind = decoded.sse_packed_kind orelse return error.InvalidInstruction;
    const destination = decoded.xmm_register orelse return error.InvalidInstruction;
    if (kind == .mask_move_bytes) return executeMaskedMove(regs, memory, decoded);
    if (kind == .insert_word) return executeInsertWord(regs, memory, decoded);
    if (kind == .compare_float) return raw_sse_scalar.executeComparePacked(regs, memory, decoded);
    if (kind == .mmx_float_add or kind == .mmx_float_subtract or kind == .mmx_float_reverse_subtract or kind == .mmx_float_multiply or
        kind == .mmx_float_accumulate or kind == .mmx_i32_to_float or kind == .mmx_float_compare_equal or
        kind == .mmx_float_compare_greater_equal or kind == .mmx_float_compare_greater)
        return execute3DNow(regs, memory, decoded, kind);
    switch (kind) {
        .float_add,
        .float_subtract,
        .float_multiply,
        .float_minimum,
        .float_maximum,
        .horizontal_add_float,
        .convert_i32x4_to_f32x4,
        .convert_f32x4_to_i32x4,
        .truncate_f32x4_to_i32x4,
        .convert_i32x2_to_f64x2,
        .convert_f64x2_to_i32x2,
        .truncate_f64x2_to_i32x2,
        => return raw_sse_scalar.executePacked(regs, memory, decoded),
        else => {},
    }
    const active_bytes: usize = if (decoded.mmx_form) 8 else 16;
    const source = if (decoded.sse_packed_immediate)
        [_]u8{0} ** 16
    else
        try sourceVector(decoded, regs, memory);
    var old_destination = [_]u8{0} ** 16;
    if (decoded.mmx_form) {
        std.mem.writeInt(u64, old_destination[0..8], regs.fpu.mmx[destination], .little);
    } else {
        old_destination = regs.fpu.xmm[destination];
    }
    var result: [16]u8 = undefined;

    switch (kind) {
        .xor => for (0..active_bytes) |lane| {
            result[lane] = old_destination[lane] ^ source[lane];
        },
        .and_bits => for (0..active_bytes) |lane| {
            result[lane] = old_destination[lane] & source[lane];
        },
        .and_not_bits => for (0..active_bytes) |lane| {
            result[lane] = ~old_destination[lane] & source[lane];
        },
        .or_bits => for (0..active_bytes) |lane| {
            result[lane] = old_destination[lane] | source[lane];
        },
        .unpack_low_bytes => {
            for (0..active_bytes / 2) |lane| {
                result[lane * 2] = old_destination[lane];
                result[lane * 2 + 1] = source[lane];
            }
        },
        .unpack_high_bytes => {
            for (0..active_bytes / 2) |lane| {
                result[lane * 2] = old_destination[lane + active_bytes / 2];
                result[lane * 2 + 1] = source[lane + active_bytes / 2];
            }
        },
        .unpack_low_float, .unpack_high_float => {
            const lane_bytes: usize = if (decoded.sse_packed_double) 8 else 4;
            const lane_count = active_bytes / lane_bytes;
            const half = lane_count / 2;
            const source_base = if (kind == .unpack_high_float) half else 0;
            for (0..half) |lane| {
                const input_lane = source_base + lane;
                const input_offset = input_lane * lane_bytes;
                const output_offset = lane * 2 * lane_bytes;
                @memcpy(result[output_offset..][0..lane_bytes], old_destination[input_offset..][0..lane_bytes]);
                @memcpy(result[output_offset + lane_bytes ..][0..lane_bytes], source[input_offset..][0..lane_bytes]);
            }
        },
        .unpack_low_words => {
            for (0..active_bytes / 4) |lane| {
                const offset = lane * 2;
                std.mem.copyForwards(u8, result[(lane * 4)..][0..2], old_destination[offset..][0..2]);
                std.mem.copyForwards(u8, result[(lane * 4 + 2)..][0..2], source[offset..][0..2]);
            }
        },
        .unpack_high_words => {
            for (0..active_bytes / 4) |lane| {
                const offset = lane * 2 + active_bytes / 2;
                std.mem.copyForwards(u8, result[(lane * 4)..][0..2], old_destination[offset..][0..2]);
                std.mem.copyForwards(u8, result[(lane * 4 + 2)..][0..2], source[offset..][0..2]);
            }
        },
        .unpack_high_dwords => {
            for (0..active_bytes / 8) |lane| {
                const offset = lane * 4 + active_bytes / 2;
                std.mem.copyForwards(u8, result[(lane * 8)..][0..4], old_destination[offset..][0..4]);
                std.mem.copyForwards(u8, result[(lane * 8 + 4)..][0..4], source[offset..][0..4]);
            }
        },
        .unpack_high_qwords => {
            @memcpy(result[0..8], old_destination[8..16]);
            @memcpy(result[8..16], source[8..16]);
        },
        .pack_signed_words_to_signed_bytes => {
            const word_count = active_bytes / 2;
            for (0..word_count) |lane| {
                const offset = lane * 2;
                const lhs: i16 = @bitCast(std.mem.readInt(u16, old_destination[offset..][0..2], .little));
                const rhs: i16 = @bitCast(std.mem.readInt(u16, source[offset..][0..2], .little));
                const packed_lhs: i8 = @intCast(std.math.clamp(lhs, std.math.minInt(i8), std.math.maxInt(i8)));
                const packed_rhs: i8 = @intCast(std.math.clamp(rhs, std.math.minInt(i8), std.math.maxInt(i8)));
                result[lane] = @bitCast(packed_lhs);
                result[lane + word_count] = @bitCast(packed_rhs);
            }
        },
        .add_bytes => {
            for (0..active_bytes) |lane| result[lane] = old_destination[lane] +% source[lane];
        },
        .subtract_bytes => {
            for (0..active_bytes) |lane| result[lane] = old_destination[lane] -% source[lane];
        },
        .maximum_unsigned_bytes => {
            for (0..active_bytes) |lane| result[lane] = @max(old_destination[lane], source[lane]);
        },
        .add_signed_saturate_words => {
            for (0..active_bytes / 2) |lane| {
                const offset = lane * 2;
                const lhs: i16 = @bitCast(std.mem.readInt(u16, old_destination[offset..][0..2], .little));
                const rhs: i16 = @bitCast(std.mem.readInt(u16, source[offset..][0..2], .little));
                const sum: i16 = @intCast(std.math.clamp(@as(i32, lhs) + @as(i32, rhs), std.math.minInt(i16), std.math.maxInt(i16)));
                std.mem.writeInt(u16, result[offset..][0..2], @bitCast(sum), .little);
            }
        },
        .average_unsigned_bytes => {
            for (0..active_bytes) |lane| {
                result[lane] = @intCast((@as(u16, old_destination[lane]) + @as(u16, source[lane]) + 1) >> 1);
            }
        },
        .average_unsigned_words => {
            for (0..active_bytes / 2) |lane| {
                const offset = lane * 2;
                const lhs = std.mem.readInt(u16, old_destination[offset..][0..2], .little);
                const rhs = std.mem.readInt(u16, source[offset..][0..2], .little);
                std.mem.writeInt(u16, result[offset..][0..2], @intCast((@as(u32, lhs) + @as(u32, rhs) + 1) >> 1), .little);
            }
        },
        .compare_equal_bytes => {
            for (0..active_bytes) |lane| {
                result[lane] = if (old_destination[lane] == source[lane]) 0xFF else 0;
            }
        },
        .compare_equal_words, .compare_equal_dwords => {
            const lane_bits: u8 = if (kind == .compare_equal_words) 16 else 32;
            const lane_bytes: usize = lane_bits / 8;
            const lane_mask: u64 = if (lane_bits == 16) 0xFFFF else 0xFFFF_FFFF;
            for (0..active_bytes / lane_bytes) |lane| {
                const offset = lane * lane_bytes;
                const lhs = readPackedLane(&old_destination, offset, lane_bits);
                const rhs = readPackedLane(&source, offset, lane_bits);
                writePackedLane(&result, offset, lane_bits, if (lhs == rhs) lane_mask else 0);
            }
        },
        .unpack_low_dwords => {
            for (0..active_bytes / 8) |lane| {
                const offset = lane * 4;
                std.mem.copyForwards(u8, result[(lane * 8)..][0..4], old_destination[offset..][0..4]);
                std.mem.copyForwards(u8, result[(lane * 8 + 4)..][0..4], source[offset..][0..4]);
            }
        },
        .unpack_low_qwords => {
            @memcpy(result[0..8], old_destination[0..8]);
            @memcpy(result[8..16], source[0..8]);
        },
        .add_words => {
            for (0..active_bytes / 2) |lane| {
                const offset = lane * 2;
                const lhs = std.mem.readInt(u16, old_destination[offset..][0..2], .little);
                const rhs = std.mem.readInt(u16, source[offset..][0..2], .little);
                std.mem.writeInt(u16, result[offset..][0..2], lhs +% rhs, .little);
            }
        },
        .add_dwords => {
            for (0..active_bytes / 4) |lane| {
                const offset = lane * 4;
                const lhs = std.mem.readInt(u32, old_destination[offset..][0..4], .little);
                const rhs = std.mem.readInt(u32, source[offset..][0..4], .little);
                std.mem.writeInt(u32, result[offset..][0..4], lhs +% rhs, .little);
            }
        },
        .subtract_words => {
            for (0..active_bytes / 2) |lane| {
                const offset = lane * 2;
                const lhs = std.mem.readInt(u16, old_destination[offset..][0..2], .little);
                const rhs = std.mem.readInt(u16, source[offset..][0..2], .little);
                std.mem.writeInt(u16, result[offset..][0..2], lhs -% rhs, .little);
            }
        },
        .subtract_dwords => {
            for (0..active_bytes / 4) |lane| {
                const offset = lane * 4;
                const lhs = std.mem.readInt(u32, old_destination[offset..][0..4], .little);
                const rhs = std.mem.readInt(u32, source[offset..][0..4], .little);
                std.mem.writeInt(u32, result[offset..][0..4], lhs -% rhs, .little);
            }
        },
        .subtract_signed_bytes_saturate => {
            for (0..active_bytes) |lane| {
                const lhs: i8 = @bitCast(old_destination[lane]);
                const rhs: i8 = @bitCast(source[lane]);
                const difference = @as(i16, lhs) - @as(i16, rhs);
                result[lane] = @bitCast(@as(i8, @intCast(std.math.clamp(difference, -128, 127))));
            }
        },
        .multiply_low_words => {
            for (0..active_bytes / 2) |lane| {
                const offset = lane * 2;
                const lhs = std.mem.readInt(u16, old_destination[offset..][0..2], .little);
                const rhs = std.mem.readInt(u16, source[offset..][0..2], .little);
                const product = @as(u32, lhs) * @as(u32, rhs);
                std.mem.writeInt(u16, result[offset..][0..2], @truncate(product), .little);
            }
        },
        .multiply_high_unsigned_words => {
            for (0..active_bytes / 2) |lane| {
                const offset = lane * 2;
                const lhs = std.mem.readInt(u16, old_destination[offset..][0..2], .little);
                const rhs = std.mem.readInt(u16, source[offset..][0..2], .little);
                const product = @as(u32, lhs) * @as(u32, rhs);
                std.mem.writeInt(u16, result[offset..][0..2], @truncate(product >> 16), .little);
            }
        },
        .multiply_high_signed_words => {
            for (0..active_bytes / 2) |lane| {
                const offset = lane * 2;
                const lhs: i16 = @bitCast(std.mem.readInt(u16, old_destination[offset..][0..2], .little));
                const rhs: i16 = @bitCast(std.mem.readInt(u16, source[offset..][0..2], .little));
                const product: i32 = @as(i32, lhs) * @as(i32, rhs);
                const high: u16 = @truncate(@as(u32, @bitCast(product)) >> 16);
                std.mem.writeInt(u16, result[offset..][0..2], high, .little);
            }
        },
        .multiply_high_signed_words_round => {
            for (0..active_bytes / 2) |lane| {
                const offset = lane * 2;
                const lhs: i16 = @bitCast(std.mem.readInt(u16, old_destination[offset..][0..2], .little));
                const rhs: i16 = @bitCast(std.mem.readInt(u16, source[offset..][0..2], .little));
                const product: i32 = @as(i32, lhs) * @as(i32, rhs);
                const rounded = @as(u32, @bitCast(product)) +% 0x8000;
                std.mem.writeInt(u16, result[offset..][0..2], @truncate(rounded >> 16), .little);
            }
        },
        .multiply_unsigned_bytes_signed_bytes_saturate_words => {
            for (0..active_bytes / 2) |lane| {
                const offset = lane * 2;
                const lhs0 = @as(i32, old_destination[offset]) * @as(i32, @as(i8, @bitCast(source[offset])));
                const lhs1 = @as(i32, old_destination[offset + 1]) * @as(i32, @as(i8, @bitCast(source[offset + 1])));
                const sum = lhs0 + lhs1;
                const saturated: i16 = @intCast(std.math.clamp(sum, std.math.minInt(i16), std.math.maxInt(i16)));
                std.mem.writeInt(u16, result[offset..][0..2], @bitCast(saturated), .little);
            }
        },
        .horizontal_add_signed_words_saturate => {
            const output_lanes = active_bytes / 2;
            const source_half = active_bytes / 2;
            for (0..output_lanes / 2) |lane| {
                const old_offset = lane * 4;
                const old_lhs: i16 = @bitCast(std.mem.readInt(u16, old_destination[old_offset..][0..2], .little));
                const old_rhs: i16 = @bitCast(std.mem.readInt(u16, old_destination[old_offset + 2 ..][0..2], .little));
                const old_sum: i16 = @intCast(std.math.clamp(@as(i32, old_lhs) + @as(i32, old_rhs), std.math.minInt(i16), std.math.maxInt(i16)));
                std.mem.writeInt(u16, result[lane * 2 ..][0..2], @bitCast(old_sum), .little);

                const src_offset = lane * 4;
                const src_lhs: i16 = @bitCast(std.mem.readInt(u16, source[src_offset..][0..2], .little));
                const src_rhs: i16 = @bitCast(std.mem.readInt(u16, source[src_offset + 2 ..][0..2], .little));
                const src_sum: i16 = @intCast(std.math.clamp(@as(i32, src_lhs) + @as(i32, src_rhs), std.math.minInt(i16), std.math.maxInt(i16)));
                std.mem.writeInt(u16, result[(lane + source_half / 2) * 2 ..][0..2], @bitCast(src_sum), .little);
            }
        },
        .multiply_add_words => {
            for (0..active_bytes / 4) |lane| {
                const first_offset = lane * 4;
                const second_offset = first_offset + 2;
                const lhs0: i16 = @bitCast(std.mem.readInt(u16, old_destination[first_offset..][0..2], .little));
                const rhs0: i16 = @bitCast(std.mem.readInt(u16, source[first_offset..][0..2], .little));
                const lhs1: i16 = @bitCast(std.mem.readInt(u16, old_destination[second_offset..][0..2], .little));
                const rhs1: i16 = @bitCast(std.mem.readInt(u16, source[second_offset..][0..2], .little));
                const product0 = @as(i32, lhs0) * @as(i32, rhs0);
                const product1 = @as(i32, lhs1) * @as(i32, rhs1);
                const sum = product0 +% product1;
                std.mem.writeInt(u32, result[first_offset..][0..4], @bitCast(sum), .little);
            }
        },
        .pack_signed_words_to_unsigned_bytes => {
            for (0..active_bytes / 2) |lane| {
                const offset = lane * 2;
                const lhs = @as(i16, @bitCast(std.mem.readInt(u16, old_destination[offset..][0..2], .little)));
                const rhs = @as(i16, @bitCast(std.mem.readInt(u16, source[offset..][0..2], .little)));
                result[lane] = saturateSignedWordToUnsignedByte(lhs);
                result[lane + active_bytes / 2] = saturateSignedWordToUnsignedByte(rhs);
            }
        },
        .pack_signed_dwords_to_signed_words => {
            for (0..active_bytes / 4) |lane| {
                const offset = lane * 4;
                const lhs: i32 = @bitCast(std.mem.readInt(u32, old_destination[offset..][0..4], .little));
                const rhs: i32 = @bitCast(std.mem.readInt(u32, source[offset..][0..4], .little));
                const saturated_lhs: i16 = @intCast(std.math.clamp(lhs, std.math.minInt(i16), std.math.maxInt(i16)));
                const saturated_rhs: i16 = @intCast(std.math.clamp(rhs, std.math.minInt(i16), std.math.maxInt(i16)));
                std.mem.writeInt(u16, result[lane * 2 ..][0..2], @bitCast(saturated_lhs), .little);
                std.mem.writeInt(u16, result[(lane + active_bytes / 4) * 2 ..][0..2], @bitCast(saturated_rhs), .little);
            }
        },
        .shuffle_dwords => {
            result = [_]u8{0} ** 16;
            for (0..4) |lane| {
                const source_lane = (decoded.immediate >> @as(u5, @intCast(lane * 2))) & 3;
                const source_offset: usize = @as(usize, source_lane) * 4;
                @memcpy(result[lane * 4 ..][0..4], source[source_offset..][0..4]);
            }
        },
        .shuffle_mmx_words => {
            result = [_]u8{0} ** 16;
            for (0..4) |lane| {
                const source_lane = (decoded.immediate >> @as(u5, @intCast(lane * 2))) & 3;
                const source_offset: usize = @as(usize, source_lane) * 2;
                @memcpy(result[lane * 2 ..][0..2], source[source_offset..][0..2]);
            }
        },
        .shuffle_low_words, .shuffle_high_words => {
            result = source;
            for (0..4) |lane| {
                const selector = (decoded.immediate >> @as(u5, @intCast(lane * 2))) & 3;
                const destination_lane: usize = if (kind == .shuffle_low_words) lane else lane + 4;
                const source_lane: usize = if (kind == .shuffle_low_words) selector else @as(usize, selector) + 4;
                const offset = destination_lane * 2;
                @memcpy(result[offset..][0..2], source[(source_lane * 2)..][0..2]);
            }
        },
        .shuffle_float_dwords => {
            result = [_]u8{0} ** 16;
            for (0..4) |lane| {
                const selector = (decoded.immediate >> @as(u5, @intCast(lane * 2))) & 3;
                const source_lane: usize = @as(usize, selector);
                const source_bytes = if (lane < 2) &old_destination else &source;
                @memcpy(result[lane * 4 ..][0..4], source_bytes[source_lane * 4 ..][0..4]);
            }
        },
        .shift_right_arithmetic_words,
        .shift_right_logical_words,
        .shift_left_logical_words,
        .shift_right_logical_dwords,
        .shift_right_arithmetic_dwords,
        .shift_left_logical_dwords,
        .shift_right_logical_qwords,
        .shift_left_logical_qwords,
        => {
            const count: u64 = if (decoded.sse_packed_immediate)
                decoded.immediate
            else
                std.mem.readInt(u64, source[0..8], .little);
            shiftPackedLanes(&old_destination, &result, active_bytes, kind, count);
        },
        .shift_right_bytes, .shift_left_bytes => shiftPackedBytes(
            &old_destination,
            &result,
            decoded.immediate,
            active_bytes,
            if (kind == .shift_right_bytes) .right else .left,
        ),
        .float_add, .float_subtract, .float_multiply, .float_minimum, .float_maximum, .horizontal_add_float, .compare_float, .mmx_float_add, .mmx_float_subtract, .mmx_float_reverse_subtract, .mmx_float_multiply, .mmx_float_accumulate, .mmx_i32_to_float, .mmx_float_compare_equal, .mmx_float_compare_greater_equal, .mmx_float_compare_greater, .mask_move_bytes, .insert_word, .convert_i32x4_to_f32x4, .convert_f32x4_to_i32x4, .truncate_f32x4_to_i32x4, .convert_i32x2_to_f64x2, .convert_f64x2_to_i32x2, .truncate_f64x2_to_i32x2 => unreachable,
    }
    if (decoded.mmx_form) {
        commitMmx(regs, destination, std.mem.readInt(u64, result[0..8], .little));
    } else {
        regs.fpu.xmm[destination] = result;
    }
}

fn saturateSignedWordToUnsignedByte(value: i16) u8 {
    if (value <= 0) return 0;
    if (value >= 255) return 255;
    return @intCast(value);
}

test "packed equality comparisons write all-ones or zero per lane" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;
    regs.fpu.xmm[0] = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    regs.fpu.xmm[1] = .{ 1, 0, 3, 0, 5, 0, 0, 8, 0, 10, 0, 12, 13, 0, 15, 0 };
    const pcmpeqb = try decoder.decodeInstruction(0x3600, &.{ 0x66, 0x0F, 0x74, 0xC1 });
    try execute(&regs, &memory, pcmpeqb);
    try testing.expectEqual([_]u8{ 0xFF, 0, 0xFF, 0, 0xFF, 0, 0, 0xFF, 0, 0xFF, 0, 0xFF, 0xFF, 0, 0xFF, 0 }, regs.fpu.xmm[0]);

    regs.fpu.xmm[0] = .{ 1, 0, 2, 0, 3, 0, 4, 0, 5, 0, 6, 0, 7, 0, 8, 0 };
    regs.fpu.xmm[1] = .{ 1, 0, 0, 0, 3, 0, 0, 0, 5, 0, 0, 0, 7, 0, 0, 0 };
    const pcmpeqw = try decoder.decodeInstruction(0x3604, &.{ 0x66, 0x0F, 0x75, 0xC1 });
    try execute(&regs, &memory, pcmpeqw);
    try testing.expectEqual([_]u8{ 0xFF, 0xFF, 0, 0, 0xFF, 0xFF, 0, 0, 0xFF, 0xFF, 0, 0, 0xFF, 0xFF, 0, 0 }, regs.fpu.xmm[0]);

    regs.fpu.mmx[0] = 0x0000_0002_0000_0001;
    regs.fpu.mmx[1] = 0x0000_0000_0000_0001;
    const pcmpeqd = try decoder.decodeInstruction(0x3608, &.{ 0x0F, 0x76, 0xC1 });
    try execute(&regs, &memory, pcmpeqd);
    try testing.expectEqual(@as(u64, 0x0000_0000_FFFF_FFFF), regs.fpu.mmx[0]);
}

test "MMX and SSE2 add, average, and signed-pack lanes match saturation rules" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;

    regs.fpu.mmx[0] = 0xFFFF_FFFF_FFFF_FFFF;
    regs.fpu.mmx[1] = 0x0101_0101_0101_0101;
    const paddb = try decoder.decodeInstruction(0x3700, &.{ 0x0F, 0xFC, 0xC1 });
    try execute(&regs, &memory, paddb);
    try testing.expectEqual(@as(u64, 0), regs.fpu.mmx[0]);

    regs.fpu.xmm[0] = .{ 0, 0x80, 0xFF, 0x7F, 0xFF, 0xFF, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    regs.fpu.xmm[1] = .{ 0xFF, 0xFF, 1, 0, 2, 0, 0xFE, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0 };
    const paddsw = try decoder.decodeInstruction(0x3703, &.{ 0x0F, 0xED, 0xC1 });
    try execute(&regs, &memory, paddsw);
    try testing.expectEqual([_]u8{ 0, 0x80, 0xFF, 0x7F, 1, 0, 0xFF, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0 }, regs.fpu.xmm[0]);

    regs.fpu.xmm[0] = .{ 0, 0, 0, 0x80 } ++ ([_]u8{0} ** 12);
    regs.fpu.xmm[1] = .{ 1, 1, 0xFF, 0xFF } ++ ([_]u8{0} ** 12);
    const pavgb = try decoder.decodeInstruction(0x3707, &.{ 0x66, 0x0F, 0xE0, 0xC1 });
    try execute(&regs, &memory, pavgb);
    try testing.expectEqual(@as(u8, 1), regs.fpu.xmm[0][0]);
    try testing.expectEqual(@as(u8, 1), regs.fpu.xmm[0][1]);
    try testing.expectEqual(@as(u8, 128), regs.fpu.xmm[0][2]);
    try testing.expectEqual(@as(u8, 192), regs.fpu.xmm[0][3]);

    regs.fpu.mmx[0] = 0x0000_8000_7FFF_FFFF;
    regs.fpu.mmx[1] = 0x0000_7FFF_8000_8000;
    const packsswb = try decoder.decodeInstruction(0x370B, &.{ 0x0F, 0x63, 0xC1 });
    try execute(&regs, &memory, packsswb);
    try testing.expectEqual(@as(u64, 0x007F_8080_0080_7FFF), regs.fpu.mmx[0]);
}

test "SSSE3 horizontal and mixed-sign multiply-add saturate words" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;

    regs.fpu.mmx[0] = 0x7FFF_0001_8000_FFFF;
    regs.fpu.mmx[1] = 0x0001_0001_FFFF_FFFF;
    const phaddsw = try decoder.decodeInstruction(0x3610, &.{ 0x0F, 0x38, 0x03, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, phaddsw.status);
    try execute(&regs, &memory, phaddsw);
    try testing.expectEqual(@as(u64, 0x0002_FFFE_7FFF_8000), regs.fpu.mmx[0]);

    regs.fpu.xmm[0] = .{ 255, 255, 1, 1, 1, 0, 1, 0, 1, 0, 1, 0, 0, 0, 0, 0 };
    regs.fpu.xmm[1] = .{ 127, 127, 127, 127, 1, 0, 1, 0, 1, 0, 1, 0, 0, 0, 0, 0 };
    const pmaddubsw = try decoder.decodeInstruction(0x3614, &.{ 0x66, 0x0F, 0x38, 0x04, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, pmaddubsw.status);
    try execute(&regs, &memory, pmaddubsw);
    try testing.expectEqual(@as(u16, 32767), std.mem.readInt(u16, regs.fpu.xmm[0][0..2], .little));
    try testing.expectEqual(@as(i16, 1), @as(i16, @bitCast(std.mem.readInt(u16, regs.fpu.xmm[0][2..4], .little))));
}

test "3DNow PFADD PFSUB and PFMUL operate on two packed single lanes" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;

    const lhs_low: u32 = @bitCast(@as(f32, 1.25));
    const lhs_high: u32 = @bitCast(@as(f32, -2.0));
    const rhs_low: u32 = @bitCast(@as(f32, 0.75));
    const rhs_high: u32 = @bitCast(@as(f32, 3.5));
    regs.fpu.mmx[0] = @as(u64, lhs_low) | (@as(u64, lhs_high) << 32);
    regs.fpu.mmx[1] = @as(u64, rhs_low) | (@as(u64, rhs_high) << 32);
    const pfadd = try decoder.decodeInstruction(0x3620, &.{ 0x0F, 0x0F, 0xC1, 0x9E });
    try testing.expectEqual(decoder.DecodeStatus.executable, pfadd.status);
    try execute(&regs, &memory, pfadd);
    const add_low: u32 = @bitCast(@as(f32, 2.0));
    const add_high: u32 = @bitCast(@as(f32, 1.5));
    try testing.expectEqual(@as(u64, add_low) | (@as(u64, add_high) << 32), regs.fpu.mmx[0]);
    try testing.expect(regs.fpu.mmx_active);

    const sub_lhs_low: u32 = @bitCast(@as(f32, 4.0));
    const sub_lhs_high: u32 = @bitCast(@as(f32, 7.0));
    const sub_rhs_low: u32 = @bitCast(@as(f32, 1.0));
    const sub_rhs_high: u32 = @bitCast(@as(f32, 3.0));
    regs.fpu.mmx[0] = @as(u64, sub_lhs_low) | (@as(u64, sub_lhs_high) << 32);
    regs.fpu.mmx[1] = @as(u64, sub_rhs_low) | (@as(u64, sub_rhs_high) << 32);
    const pfsub = try decoder.decodeInstruction(0x3624, &.{ 0x0F, 0x0F, 0xC1, 0x9A });
    try execute(&regs, &memory, pfsub);
    const sub_low: u32 = @bitCast(@as(f32, 3.0));
    const sub_high: u32 = @bitCast(@as(f32, 4.0));
    try testing.expectEqual(@as(u64, sub_low) | (@as(u64, sub_high) << 32), regs.fpu.mmx[0]);

    const mul_lhs_low: u32 = @bitCast(@as(f32, 2.0));
    const mul_lhs_high: u32 = @bitCast(@as(f32, -4.0));
    const mul_rhs_low: u32 = @bitCast(@as(f32, 3.0));
    const mul_rhs_high: u32 = @bitCast(@as(f32, 0.5));
    regs.fpu.mmx[0] = @as(u64, mul_lhs_low) | (@as(u64, mul_lhs_high) << 32);
    regs.fpu.mmx[1] = @as(u64, mul_rhs_low) | (@as(u64, mul_rhs_high) << 32);
    const pfmul = try decoder.decodeInstruction(0x3628, &.{ 0x0F, 0x0F, 0xC1, 0xB4 });
    try execute(&regs, &memory, pfmul);
    const mul_low: u32 = @bitCast(@as(f32, 6.0));
    const mul_high: u32 = @bitCast(@as(f32, -2.0));
    try testing.expectEqual(@as(u64, mul_low) | (@as(u64, mul_high) << 32), regs.fpu.mmx[0]);
}

test "3DNow PFACC comparisons PAVGUSB and PMULHRW preserve MMX semantics" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;

    const one: u32 = @bitCast(@as(f32, 1.0));
    const two: u32 = @bitCast(@as(f32, 2.0));
    const four: u32 = @bitCast(@as(f32, 4.0));
    const eight: u32 = @bitCast(@as(f32, 8.0));
    regs.fpu.mmx[0] = @as(u64, one) | (@as(u64, two) << 32);
    regs.fpu.mmx[1] = @as(u64, four) | (@as(u64, eight) << 32);
    const pfacc = try decoder.decodeInstruction(0x3630, &.{ 0x0F, 0x0F, 0xC1, 0xAE });
    try execute(&regs, &memory, pfacc);
    const three: u32 = @bitCast(@as(f32, 3.0));
    const twelve: u32 = @bitCast(@as(f32, 12.0));
    try testing.expectEqual(@as(u64, three) | (@as(u64, twelve) << 32), regs.fpu.mmx[0]);

    const seven: u32 = @bitCast(@as(f32, 7.0));
    const minus_three: u32 = @bitCast(@as(f32, -3.0));
    const minus_four: u32 = @bitCast(@as(f32, -4.0));
    regs.fpu.mmx[0] = @as(u64, four) | (@as(u64, seven) << 32);
    regs.fpu.mmx[1] = @as(u64, one) | (@as(u64, three) << 32);
    const pfsubr = try decoder.decodeInstruction(0x3632, &.{ 0x0F, 0x0F, 0xC1, 0xAA });
    try execute(&regs, &memory, pfsubr);
    try testing.expectEqual(@as(u64, minus_three) | (@as(u64, minus_four) << 32), regs.fpu.mmx[0]);

    regs.fpu.mmx[1] = @as(u64, 42) | (@as(u64, @as(u32, @bitCast(@as(i32, -12)))) << 32);
    const pi2fd = try decoder.decodeInstruction(0x3633, &.{ 0x0F, 0x0F, 0xC1, 0x0D });
    try execute(&regs, &memory, pi2fd);
    const forty_two: u32 = @bitCast(@as(f32, 42.0));
    const minus_twelve: u32 = @bitCast(@as(f32, -12.0));
    try testing.expectEqual(@as(u64, forty_two) | (@as(u64, minus_twelve) << 32), regs.fpu.mmx[0]);

    const neg_two: u32 = @bitCast(@as(f32, -2.0));
    const neg_three: u32 = @bitCast(@as(f32, -3.0));
    regs.fpu.mmx[0] = @as(u64, one) | (@as(u64, neg_two) << 32);
    regs.fpu.mmx[1] = @as(u64, one) | (@as(u64, neg_three) << 32);
    const pfcmpge = try decoder.decodeInstruction(0x3634, &.{ 0x0F, 0x0F, 0xC1, 0x90 });
    try execute(&regs, &memory, pfcmpge);
    try testing.expectEqual(@as(u64, 0x0000_0000_FFFF_FFFF), regs.fpu.mmx[0]);

    regs.fpu.mmx[0] = @as(u64, 1) | (@as(u64, 10) << 8) | (@as(u64, 254) << 16) | (@as(u64, 255) << 24);
    regs.fpu.mmx[1] = @as(u64, 2) | (@as(u64, 11) << 8) | (@as(u64, 0) << 16) | (@as(u64, 254) << 24);
    const pavgusb = try decoder.decodeInstruction(0x3638, &.{ 0x0F, 0x0F, 0xC1, 0xBF });
    try execute(&regs, &memory, pavgusb);
    try testing.expectEqual(@as(u64, 2) | (@as(u64, 11) << 8) | (@as(u64, 127) << 16) | (@as(u64, 255) << 24), regs.fpu.mmx[0] & 0xFFFF_FFFF);

    regs.fpu.mmx[0] = 0x8807_EC22_7FFE_FFFF;
    regs.fpu.mmx[1] = 0xD250_5321_7007_FFFF;
    const pmulhrw = try decoder.decodeInstruction(0x363C, &.{ 0x0F, 0x0F, 0xC1, 0xB7 });
    try execute(&regs, &memory, pmulhrw);
    try testing.expectEqual(@as(u64, 0x1569_F98C_3803_0000), regs.fpu.mmx[0]);
}

test "MASKMOVDQU and MASKMOVQ write only selected bytes" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0xAA} ** 64;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;
    regs.edi = 0x1010;
    regs.fpu.xmm[0] = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    regs.fpu.xmm[1] = .{ 0x80, 0x7F, 0, 0xFF, 0, 0, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0x80 };
    const maskmovdqu = try decoder.decodeInstruction(0x3620, &.{ 0x66, 0x0F, 0xF7, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, maskmovdqu.status);
    try testing.expectEqualStrings("maskmovdqu", maskmovdqu.mnemonic);
    try execute(&regs, &memory, maskmovdqu);
    try testing.expectEqual(@as(u8, 1), memory.read8(0x1010));
    try testing.expectEqual(@as(u8, 0xAA), memory.read8(0x1011));
    try testing.expectEqual(@as(u8, 4), memory.read8(0x1013));
    try testing.expectEqual(@as(u8, 7), memory.read8(0x1016));
    try testing.expectEqual(@as(u8, 16), memory.read8(0x101F));
    try testing.expectEqual(@as(u8, 0xAA), memory.read8(0x1012));

    regs.edi = 0x1020;
    regs.fpu.mmx[0] = 0x0807_0605_0403_0201;
    regs.fpu.mmx[1] = 0x0000_0000_8000_8000;
    const maskmovq = try decoder.decodeInstruction(0x3624, &.{ 0x0F, 0xF7, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, maskmovq.status);
    try testing.expect(maskmovq.mmx_form);
    try testing.expectEqualStrings("maskmovq", maskmovq.mnemonic);
    try execute(&regs, &memory, maskmovq);
    try testing.expectEqual(@as(u8, 0xAA), memory.read8(0x1020));
    try testing.expectEqual(@as(u8, 2), memory.read8(0x1021));
    try testing.expectEqual(@as(u8, 4), memory.read8(0x1023));
    try testing.expect(regs.fpu.mmx_active);
}

test "MASKMOV preflights selected lanes before committing stores" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0xAA} ** 16;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;
    regs.edi = 0x100F;
    regs.fpu.xmm[0] = [_]u8{0x55} ** 16;
    regs.fpu.xmm[1] = [_]u8{0} ** 16;
    regs.fpu.xmm[1][0] = 0x80;
    regs.fpu.xmm[1][1] = 0x80;
    const instruction = try decoder.decodeInstruction(0x3630, &.{ 0x66, 0x0F, 0xF7, 0xC1 });
    try testing.expectError(error.UnmappedMemory, execute(&regs, &memory, instruction));
    try testing.expectEqual(@as(u8, 0xAA), memory.read8(0x100F));
}

test "packed SSE XOR and low unpack preserve lane order" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;
    regs.fpu.xmm[0] = .{ 0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF };
    regs.fpu.xmm[1] = .{ 0xFF, 0xEE, 0xDD, 0xCC, 0xBB, 0xAA, 0x99, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11, 0x00 };

    const xorps = try decoder.decodeInstruction(0x2000, &.{ 0x0F, 0x57, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, xorps.status);
    try execute(&regs, &memory, xorps);
    try testing.expectEqual([_]u8{0xFF} ** 16, regs.fpu.xmm[0]);

    regs.fpu.xmm[0] = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    regs.fpu.xmm[1] = .{ 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31 };
    const unpack_words = try decoder.decodeInstruction(0x2003, &.{ 0x66, 0x0F, 0x61, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, unpack_words.status);
    try execute(&regs, &memory, unpack_words);
    try testing.expectEqual([_]u8{ 0, 1, 16, 17, 2, 3, 18, 19, 4, 5, 20, 21, 6, 7, 22, 23 }, regs.fpu.xmm[0]);

    regs.fpu.xmm[0] = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    const unpack_dwords = try decoder.decodeInstruction(0x2007, &.{ 0x66, 0x0F, 0x62, 0xC1 });
    try execute(&regs, &memory, unpack_dwords);
    try testing.expectEqual([_]u8{ 0, 1, 2, 3, 16, 17, 18, 19, 4, 5, 6, 7, 20, 21, 22, 23 }, regs.fpu.xmm[0]);
}

test "packed SSE memory source is validated before destination changes" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    regs.eax = 0x1010;
    regs.fpu.xmm[0] = [_]u8{0xA5} ** 16;
    var memory_bytes = [_]u8{0} ** 12;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;
    const xorps = try decoder.decodeInstruction(0x2000, &.{ 0x0F, 0x57, 0x00 });
    try testing.expectError(error.UnmappedMemory, execute(&regs, &memory, xorps));
    try testing.expectEqual([_]u8{0xA5} ** 16, regs.fpu.xmm[0]);
}

test "MMX packed arithmetic uses 64-bit registers and enables EMMS guard state" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;
    regs.fpu.mmx[0] = 0x0002_0001_0004_0003;
    regs.fpu.mmx[1] = 0x0001_0002_0003_0004;

    const paddw = try decoder.decodeInstruction(0x3000, &.{ 0x0F, 0xFD, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, paddw.status);
    try testing.expect(paddw.mmx_form);
    try execute(&regs, &memory, paddw);
    try testing.expectEqual(@as(u64, 0x0003_0003_0007_0007), regs.fpu.mmx[0]);
    try testing.expect(regs.fpu.mmx_active);
    try testing.expectEqual(@as(u16, 0), regs.fpu.tag);
    try testing.expectEqual(@as(u8, 0), regs.fpu.x87_top);

    regs.fpu.mmx[0] = 0x0123_4567_89AB_CDEF;
    regs.fpu.mmx[1] = 0x00FF_00FF_00FF_00FF;
    const pxor = try decoder.decodeInstruction(0x3003, &.{ 0x0F, 0xEF, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, pxor.status);
    try testing.expect(pxor.mmx_form);
    try execute(&regs, &memory, pxor);
    try testing.expectEqual(@as(u64, 0x01DC_4598_8954_CD10), regs.fpu.mmx[0]);
}

test "packed SSE integer lanes wrap, interleave, saturate, and shift arithmetically" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;

    regs.fpu.xmm[0] = [_]u8{0xFF} ** 16;
    regs.fpu.xmm[1] = .{ 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0 };
    const paddw = try decoder.decodeInstruction(0x2000, &.{ 0x66, 0x0F, 0xFD, 0xC1 });
    try execute(&regs, &memory, paddw);
    try testing.expectEqual([_]u8{0} ** 16, regs.fpu.xmm[0]);

    regs.fpu.xmm[0] = .{ 0xFF, 0x80, 1, 0, 0xFF, 0x7F, 0x80, 0x00, 0, 0, 1, 0, 0xFF, 0xFF, 0x00, 0x01 };
    regs.fpu.xmm[1] = .{ 0, 0, 1, 0, 0xFF, 0, 0, 1, 0xFF, 0xFF, 0xFF, 0x7F, 0x80, 0, 0x2A, 0 };
    const packuswb = try decoder.decodeInstruction(0x2004, &.{ 0x66, 0x0F, 0x67, 0xC1 });
    try execute(&regs, &memory, packuswb);
    try testing.expectEqual([_]u8{ 0, 1, 255, 128, 0, 1, 0, 255, 0, 1, 255, 255, 0, 255, 128, 42 }, regs.fpu.xmm[0]);

    regs.fpu.xmm[0] = .{ 0x00, 0x80, 0x01, 0, 0xFF, 0xFF, 0xFF, 0x7F, 0x80, 0, 0, 0, 0xFF, 0x7F, 0, 0 };
    const psraw = try decoder.decodeInstruction(0x2008, &.{ 0x66, 0x0F, 0x71, 0xE0, 0x01 }); // xmm0 >>= 1, signed words
    try execute(&regs, &memory, psraw);
    try testing.expectEqual([_]u8{ 0x00, 0xC0, 0x00, 0, 0xFF, 0xFF, 0xFF, 0x3F, 0x40, 0, 0, 0, 0xFF, 0x3F, 0, 0 }, regs.fpu.xmm[0]);
}

test "MMX and SSE2 packed shifts select exact lane and immediate forms" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;
    regs.fpu.mmx[1] = 0x8000_0001_8000_0001;

    const psllw = try decoder.decodeInstruction(0x3200, &.{ 0x0F, 0x71, 0xF1, 0x01 });
    try testing.expectEqual(decoder.DecodeStatus.executable, psllw.status);
    try testing.expectEqual(decoder.SsePackedKind.shift_left_logical_words, psllw.sse_packed_kind.?);
    try testing.expect(psllw.mmx_form);
    try execute(&regs, &memory, psllw);
    try testing.expectEqual(@as(u64, 0x0000_0002_0000_0002), regs.fpu.mmx[1]);

    regs.fpu.mmx[1] = 0x8000_0001_8000_0001;
    const psrad = try decoder.decodeInstruction(0x3204, &.{ 0x0F, 0x72, 0xE1, 0x01 });
    try testing.expectEqual(decoder.SsePackedKind.shift_right_arithmetic_dwords, psrad.sse_packed_kind.?);
    try execute(&regs, &memory, psrad);
    try testing.expectEqual(@as(u64, 0xC000_0000_C000_0000), regs.fpu.mmx[1]);

    regs.fpu.xmm[1] = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    const psrldq = try decoder.decodeInstruction(0x3208, &.{ 0x66, 0x0F, 0x73, 0xD9, 0x04 });
    try testing.expectEqual(decoder.DecodeStatus.executable, psrldq.status);
    try testing.expect(!psrldq.mmx_form);
    try execute(&regs, &memory, psrldq);
    try testing.expectEqual([_]u8{ 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 0, 0, 0, 0 }, regs.fpu.xmm[1]);

    const invalid_extension = try decoder.decodeInstruction(0x320D, &.{ 0x0F, 0x72, 0xC1, 0x01 });
    try testing.expectEqual(decoder.DecodeStatus.recognized_unimplemented, invalid_extension.status);
}

test "packed SSE integer opcodes preserve XMM lane and saturation semantics" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;
    regs.fpu.xmm[0] = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    regs.fpu.xmm[1] = .{ 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31 };

    const unpack_bytes_hi = try decoder.decodeInstruction(0x2100, &.{ 0x66, 0x0F, 0x68, 0xC1 });
    try execute(&regs, &memory, unpack_bytes_hi);
    try testing.expectEqual([_]u8{ 8, 24, 9, 25, 10, 26, 11, 27, 12, 28, 13, 29, 14, 30, 15, 31 }, regs.fpu.xmm[0]);

    regs.fpu.xmm[0] = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    const unpack_words_hi = try decoder.decodeInstruction(0x2104, &.{ 0x66, 0x0F, 0x69, 0xC1 });
    try execute(&regs, &memory, unpack_words_hi);
    try testing.expectEqual([_]u8{ 8, 9, 24, 25, 10, 11, 26, 27, 12, 13, 28, 29, 14, 15, 30, 31 }, regs.fpu.xmm[0]);

    regs.fpu.xmm[0] = [_]u8{0xFF} ** 16;
    regs.fpu.xmm[1] = .{ 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const multiply_low = try decoder.decodeInstruction(0x2108, &.{ 0x66, 0x0F, 0xD5, 0xC1 });
    try execute(&regs, &memory, multiply_low);
    try testing.expectEqual([_]u8{ 0xFE, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, regs.fpu.xmm[0]);

    regs.fpu.xmm[0] = [_]u8{0x00} ** 16;
    regs.fpu.xmm[1] = [_]u8{0x00} ** 16;
    for (0..8) |lane| {
        std.mem.writeInt(u16, regs.fpu.xmm[0][lane * 2 ..][0..2], 0x8000, .little);
        std.mem.writeInt(u16, regs.fpu.xmm[1][lane * 2 ..][0..2], 0x8000, .little);
    }
    const multiply_add = try decoder.decodeInstruction(0x210C, &.{ 0x66, 0x0F, 0xF5, 0xC1 });
    try execute(&regs, &memory, multiply_add);
    for (0..4) |lane| try testing.expectEqual(@as(u32, 0x8000_0000), std.mem.readInt(u32, regs.fpu.xmm[0][lane * 4 ..][0..4], .little));

    regs.fpu.xmm[0] = [_]u8{0xFF} ** 16;
    const shift_logical = try decoder.decodeInstruction(0x2110, &.{ 0x66, 0x0F, 0x71, 0xD0, 0x01 });
    try execute(&regs, &memory, shift_logical);
    for (0..8) |lane| try testing.expectEqual(@as(u16, 0x7FFF), std.mem.readInt(u16, regs.fpu.xmm[0][lane * 2 ..][0..2], .little));

    regs.fpu.xmm[0] = [_]u8{0x80} ** 16;
    regs.fpu.xmm[1] = [_]u8{1} ** 16;
    const subtract_saturate = try decoder.decodeInstruction(0x2115, &.{ 0x66, 0x0F, 0xE9, 0xC1 });
    try execute(&regs, &memory, subtract_saturate);
    try testing.expectEqual([_]u8{0x80} ** 16, regs.fpu.xmm[0]);
}

test "packed MMX and SSE2 high-lane, high-product, and signed-pack cases" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;

    regs.fpu.mmx[0] = 0xC000_4000_8000_7FFF;
    regs.fpu.mmx[1] = 0x0004_0004_0002_0002;
    const pmulhw = try decoder.decodeInstruction(0x3300, &.{ 0x0F, 0xE5, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, pmulhw.status);
    try testing.expect(pmulhw.mmx_form);
    try execute(&regs, &memory, pmulhw);
    try testing.expectEqual(@as(u64, 0xFFFF_0001_FFFF_0000), regs.fpu.mmx[0]);

    regs.fpu.xmm[0] = [_]u8{0} ** 16;
    regs.fpu.xmm[1] = [_]u8{0} ** 16;
    for (0..4) |lane| {
        std.mem.writeInt(u32, regs.fpu.xmm[0][lane * 4 ..][0..4], switch (lane) {
            0 => 0x7FFF_FFFF,
            1 => 0x8000_0000,
            else => @intCast(lane + 1),
        }, .little);
        std.mem.writeInt(u32, regs.fpu.xmm[1][lane * 4 ..][0..4], @intCast(lane + 5), .little);
    }
    const packssdw = try decoder.decodeInstruction(0x3303, &.{ 0x66, 0x0F, 0x6B, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, packssdw.status);
    try execute(&regs, &memory, packssdw);
    const packed_words = [_]i16{ 32767, -32768, 3, 4, 5, 6, 7, 8 };
    for (packed_words, 0..) |word, lane| {
        try testing.expectEqual(@as(u16, @bitCast(word)), std.mem.readInt(u16, regs.fpu.xmm[0][lane * 2 ..][0..2], .little));
    }

    for (0..4) |lane| {
        std.mem.writeInt(u32, regs.fpu.xmm[0][lane * 4 ..][0..4], @intCast(lane), .little);
        std.mem.writeInt(u32, regs.fpu.xmm[1][lane * 4 ..][0..4], @intCast(lane + 10), .little);
    }
    const unpack_high_dwords = try decoder.decodeInstruction(0x3307, &.{ 0x66, 0x0F, 0x6A, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, unpack_high_dwords.status);
    try execute(&regs, &memory, unpack_high_dwords);
    try testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, regs.fpu.xmm[0][0..4], .little));
    try testing.expectEqual(@as(u32, 12), std.mem.readInt(u32, regs.fpu.xmm[0][4..8], .little));
    try testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, regs.fpu.xmm[0][8..12], .little));
    try testing.expectEqual(@as(u32, 13), std.mem.readInt(u32, regs.fpu.xmm[0][12..16], .little));
}

test "packed shuffles permute only their architecturally selected source lanes" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;
    for (0..4) |lane| {
        std.mem.writeInt(u32, regs.fpu.xmm[0][lane * 4 ..][0..4], @intCast(lane), .little);
        std.mem.writeInt(u32, regs.fpu.xmm[1][lane * 4 ..][0..4], @intCast(lane + 10), .little);
    }

    const shufps = try decoder.decodeInstruction(0x3500, &.{ 0x0F, 0xC6, 0xC1, 0x1B });
    try execute(&regs, &memory, shufps);
    try testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, regs.fpu.xmm[0][0..4], .little));
    try testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, regs.fpu.xmm[0][4..8], .little));
    try testing.expectEqual(@as(u32, 11), std.mem.readInt(u32, regs.fpu.xmm[0][8..12], .little));
    try testing.expectEqual(@as(u32, 10), std.mem.readInt(u32, regs.fpu.xmm[0][12..16], .little));

    for (0..16) |byte| regs.fpu.xmm[1][byte] = @intCast(byte);
    const pshuflw = try decoder.decodeInstruction(0x3504, &.{ 0xF2, 0x0F, 0x70, 0xC1, 0x1B });
    try execute(&regs, &memory, pshuflw);
    try testing.expectEqual([_]u8{ 6, 7, 4, 5, 2, 3, 0, 1, 8, 9, 10, 11, 12, 13, 14, 15 }, regs.fpu.xmm[0]);

    const pshufhw = try decoder.decodeInstruction(0x3509, &.{ 0xF3, 0x0F, 0x70, 0xC1, 0x1B });
    try execute(&regs, &memory, pshufhw);
    try testing.expectEqual([_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 14, 15, 12, 13, 10, 11, 8, 9 }, regs.fpu.xmm[0]);

    regs.fpu.mmx[1] = 0x0004_0003_0002_0001;
    const pshufw = try decoder.decodeInstruction(0x350E, &.{ 0x0F, 0x70, 0xC1, 0x1B });
    try execute(&regs, &memory, pshufw);
    try testing.expectEqual(@as(u64, 0x0001_0002_0003_0004), regs.fpu.mmx[0]);

    for (0..4) |lane| std.mem.writeInt(u32, regs.fpu.xmm[1][lane * 4 ..][0..4], @as(u32, @intCast(lane + 10)), .little);
    const pshufd = try decoder.decodeInstruction(0x3512, &.{ 0x66, 0x0F, 0x70, 0xC1, 0x1B });
    try execute(&regs, &memory, pshufd);
    try testing.expectEqual(@as(u32, 13), std.mem.readInt(u32, regs.fpu.xmm[0][0..4], .little));
    try testing.expectEqual(@as(u32, 12), std.mem.readInt(u32, regs.fpu.xmm[0][4..8], .little));
    try testing.expectEqual(@as(u32, 11), std.mem.readInt(u32, regs.fpu.xmm[0][8..12], .little));
    try testing.expectEqual(@as(u32, 10), std.mem.readInt(u32, regs.fpu.xmm[0][12..16], .little));
}

test "SSE unpack low and high preserve lane ordering for single and double precision" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;

    for (0..4) |lane| {
        std.mem.writeInt(u32, regs.fpu.xmm[0][lane * 4 ..][0..4], @as(u32, @intCast(lane + 1)), .little);
        std.mem.writeInt(u32, regs.fpu.xmm[1][lane * 4 ..][0..4], @as(u32, @intCast(lane + 11)), .little);
    }
    const unpcklps = try decoder.decodeInstruction(0x3700, &.{ 0x0F, 0x14, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, unpcklps.status);
    try execute(&regs, &memory, unpcklps);
    const expected_low_ps = [_]u32{ 1, 11, 2, 12 };
    for (expected_low_ps, 0..) |value, lane| try testing.expectEqual(value, std.mem.readInt(u32, regs.fpu.xmm[0][lane * 4 ..][0..4], .little));

    const unpckhps = try decoder.decodeInstruction(0x3703, &.{ 0x0F, 0x15, 0xC1 });
    try execute(&regs, &memory, unpckhps);
    const expected_high_ps = [_]u32{ 3, 13, 4, 14 };
    for (expected_high_ps, 0..) |value, lane| try testing.expectEqual(value, std.mem.readInt(u32, regs.fpu.xmm[0][lane * 4 ..][0..4], .little));

    std.mem.writeInt(u64, regs.fpu.xmm[0][0..8], 1, .little);
    std.mem.writeInt(u64, regs.fpu.xmm[0][8..16], 2, .little);
    std.mem.writeInt(u64, regs.fpu.xmm[1][0..8], 11, .little);
    std.mem.writeInt(u64, regs.fpu.xmm[1][8..16], 12, .little);
    const unpcklpd = try decoder.decodeInstruction(0x3706, &.{ 0x66, 0x0F, 0x14, 0xC1 });
    try testing.expect(unpcklpd.sse_packed_double);
    try execute(&regs, &memory, unpcklpd);
    try testing.expectEqual(@as(u64, 1), std.mem.readInt(u64, regs.fpu.xmm[0][0..8], .little));
    try testing.expectEqual(@as(u64, 11), std.mem.readInt(u64, regs.fpu.xmm[0][8..16], .little));

    const unpckhpd = try decoder.decodeInstruction(0x370A, &.{ 0x66, 0x0F, 0x15, 0xC1 });
    try execute(&regs, &memory, unpckhpd);
    try testing.expectEqual(@as(u64, 2), std.mem.readInt(u64, regs.fpu.xmm[0][0..8], .little));
    try testing.expectEqual(@as(u64, 12), std.mem.readInt(u64, regs.fpu.xmm[0][8..16], .little));
}

test "new TFC-reachable packed integer forms match lane and source-width rules" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;

    // PUNPCKHQDQ is XMM-only and interleaves the high qwords.
    regs.fpu.xmm[0] = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    regs.fpu.xmm[1] = .{ 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31 };
    const punpckhqdq = try decoder.decodeInstruction(0x3800, &.{ 0x66, 0x0F, 0x6D, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, punpckhqdq.status);
    try execute(&regs, &memory, punpckhqdq);
    try testing.expectEqual([_]u8{ 8, 9, 10, 11, 12, 13, 14, 15, 24, 25, 26, 27, 28, 29, 30, 31 }, regs.fpu.xmm[0]);

    // PMAXUB is available in both MMX-extension and XMM forms.
    regs.fpu.xmm[0] = .{ 0, 255, 5, 100, 255, 0, 17, 128, 9, 9, 200, 1, 2, 3, 4, 5 };
    regs.fpu.xmm[1] = .{ 1, 1, 6, 99, 0, 255, 17, 129, 10, 8, 199, 2, 1, 4, 3, 6 };
    const pmaxub = try decoder.decodeInstruction(0x3804, &.{ 0x66, 0x0F, 0xDE, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, pmaxub.status);
    try execute(&regs, &memory, pmaxub);
    try testing.expectEqual([_]u8{ 1, 255, 6, 100, 255, 255, 17, 129, 10, 9, 200, 2, 2, 4, 4, 6 }, regs.fpu.xmm[0]);

    // PMULHUW keeps bits 31:16 of each unsigned 16x16 product.
    regs.fpu.xmm[0] = [_]u8{0} ** 16;
    regs.fpu.xmm[1] = [_]u8{0} ** 16;
    const lhs_words = [_]u16{ 0xFFFF, 0x8000, 0x7FFF, 0x1234, 0, 1, 0xFFFF, 0x0100 };
    const rhs_words = [_]u16{ 0xFFFF, 2, 2, 0xABCD, 0xFFFF, 0x8000, 1, 0x0100 };
    for (lhs_words, 0..) |value, lane| std.mem.writeInt(u16, regs.fpu.xmm[0][lane * 2 ..][0..2], value, .little);
    for (rhs_words, 0..) |value, lane| std.mem.writeInt(u16, regs.fpu.xmm[1][lane * 2 ..][0..2], value, .little);
    const pmulhuw = try decoder.decodeInstruction(0x3808, &.{ 0x66, 0x0F, 0xE4, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, pmulhuw.status);
    try execute(&regs, &memory, pmulhuw);
    const expected_products = [_]u16{ 0xFFFE, 1, 0, 0x0C37, 0, 0, 0, 1 };
    for (expected_products, 0..) |value, lane| {
        try testing.expectEqual(value, std.mem.readInt(u16, regs.fpu.xmm[0][lane * 2 ..][0..2], .little));
    }

    // PSUBB wraps per byte; the MMX form updates MMX/x87 alias state.
    regs.fpu.mmx[0] = 0x0000_0000_0000_0000;
    regs.fpu.mmx[1] = 0x0102_7F80_FF00_01FF;
    const psubb = try decoder.decodeInstruction(0x380C, &.{ 0x0F, 0xF8, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, psubb.status);
    try testing.expect(psubb.mmx_form);
    try execute(&regs, &memory, psubb);
    try testing.expectEqual(@as(u64, 0xFFFE_81_80_01_00_FF_01), regs.fpu.mmx[0]);
    try testing.expect(regs.fpu.mmx_active);

    // PINSRW takes the low 16 bits of a GPR and selects the lane with imm[2:0].
    regs.ecx = 0xAABB_CCDD;
    regs.fpu.xmm[0] = [_]u8{0x11} ** 16;
    const pinsrw = try decoder.decodeInstruction(0x3810, &.{ 0x66, 0x0F, 0xC4, 0xC1, 0x05 });
    try testing.expectEqual(decoder.DecodeStatus.executable, pinsrw.status);
    try testing.expectEqualStrings("pinsrw xmm0, ecx, 0x05", pinsrw.textSlice());
    try execute(&regs, &memory, pinsrw);
    try testing.expectEqual(@as(u16, 0xCCDD), std.mem.readInt(u16, regs.fpu.xmm[0][10..12], .little));
    try testing.expectEqual([_]u8{ 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0xDD, 0xCC, 0x11, 0x11, 0x11, 0x11 }, regs.fpu.xmm[0]);

    // The memory source is exactly one word, not a 32-bit load.
    memory.write16(0x1010, 0x1234);
    regs.fpu.xmm[0] = [_]u8{0x00} ** 16;
    const pinsrw_mem = try decoder.decodeInstruction(0x3815, &.{ 0x66, 0x0F, 0xC4, 0x05, 0x10, 0x10, 0x00, 0x00, 0x03 });
    try testing.expectEqual(decoder.DecodeStatus.executable, pinsrw_mem.status);
    try execute(&regs, &memory, pinsrw_mem);
    try testing.expectEqual(@as(u16, 0x1234), std.mem.readInt(u16, regs.fpu.xmm[0][6..8], .little));
}

test "packed SSE integer-float conversions honor MXCSR and exact memory widths" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;
    regs.fpu.mxcsr = 0x1F80;

    // CVTDQ2PS rounds each signed dword under MXCSR and sets PE when needed.
    const signed_values = [_]i32{ 16_777_217, -16_777_217, std.math.minInt(i32), std.math.maxInt(i32) };
    for (signed_values, 0..) |value, lane| std.mem.writeInt(u32, regs.fpu.xmm[1][lane * 4 ..][0..4], @bitCast(value), .little);
    const cvtdq2ps = try decoder.decodeInstruction(0x3900, &.{ 0x0F, 0x5B, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, cvtdq2ps.status);
    try testing.expectEqualStrings("cvtdq2ps", cvtdq2ps.mnemonic);
    try execute(&regs, &memory, cvtdq2ps);
    try testing.expectEqual(@as(u32, 0x4B80_0000), std.mem.readInt(u32, regs.fpu.xmm[0][0..4], .little));
    try testing.expectEqual(@as(u32, 0xCB80_0000), std.mem.readInt(u32, regs.fpu.xmm[0][4..8], .little));
    try testing.expectEqual(@as(u32, 0xCF00_0000), std.mem.readInt(u32, regs.fpu.xmm[0][8..12], .little));
    try testing.expectEqual(@as(u32, 0x4F00_0000), std.mem.readInt(u32, regs.fpu.xmm[0][12..16], .little));
    try testing.expect((regs.fpu.mxcsr & (1 << 5)) != 0);

    // The same conversion responds to round-up rather than host default mode.
    regs.fpu.mxcsr = 0x5F80;
    try execute(&regs, &memory, cvtdq2ps);
    try testing.expectEqual(@as(u32, 0x4B80_0001), std.mem.readInt(u32, regs.fpu.xmm[0][0..4], .little));
    try testing.expectEqual(@as(u32, 0xCB80_0000), std.mem.readInt(u32, regs.fpu.xmm[0][4..8], .little));

    // CVTPS2DQ uses the current rounding mode, returns the indefinite integer
    // for invalid lanes, and accumulates both invalid and precision flags.
    regs.fpu.mxcsr = 0x1F80;
    const f32_inputs = [_]f32{ 1.5, -2.5, 2_147_483_648.0, @bitCast(@as(u32, 0x7FC0_0001)) };
    for (f32_inputs, 0..) |value, lane| std.mem.writeInt(u32, regs.fpu.xmm[1][lane * 4 ..][0..4], @bitCast(value), .little);
    const cvtps2dq = try decoder.decodeInstruction(0x3903, &.{ 0x66, 0x0F, 0x5B, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, cvtps2dq.status);
    try testing.expectEqualStrings("cvtps2dq", cvtps2dq.mnemonic);
    try execute(&regs, &memory, cvtps2dq);
    try testing.expectEqual(@as(i32, 2), @as(i32, @bitCast(std.mem.readInt(u32, regs.fpu.xmm[0][0..4], .little))));
    try testing.expectEqual(@as(i32, -2), @as(i32, @bitCast(std.mem.readInt(u32, regs.fpu.xmm[0][4..8], .little))));
    try testing.expectEqual(@as(u32, 0x8000_0000), std.mem.readInt(u32, regs.fpu.xmm[0][8..12], .little));
    try testing.expectEqual(@as(u32, 0x8000_0000), std.mem.readInt(u32, regs.fpu.xmm[0][12..16], .little));
    try testing.expectEqual(@as(u32, 0x21), regs.fpu.mxcsr & 0x3F);

    // If invalid is unmasked, the sticky flag is set but the vector is not committed.
    regs.fpu.mxcsr = 0x1F00;
    regs.fpu.xmm[0] = [_]u8{0xA5} ** 16;
    try testing.expectError(error.UnmaskedSseException, execute(&regs, &memory, cvtps2dq));
    try testing.expectEqual([_]u8{0xA5} ** 16, regs.fpu.xmm[0]);
    try testing.expect((regs.fpu.mxcsr & 1) != 0);

    // CVTTPS2DQ truncates toward zero even when MXCSR requests round-up.
    regs.fpu.mxcsr = 0x5F80;
    regs.fpu.xmm[1] = [_]u8{0} ** 16;
    std.mem.writeInt(u32, regs.fpu.xmm[1][0..4], @bitCast(@as(f32, -2.75)), .little);
    const cvttps2dq = try decoder.decodeInstruction(0x3907, &.{ 0xF3, 0x0F, 0x5B, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, cvttps2dq.status);
    try execute(&regs, &memory, cvttps2dq);
    try testing.expectEqual(@as(i32, -2), @as(i32, @bitCast(std.mem.readInt(u32, regs.fpu.xmm[0][0..4], .little))));

    // CVTDQ2PD's memory source is m64, ending exactly at the memory boundary.
    memory.write32(0x1038, @bitCast(@as(i32, -1234567)));
    memory.write32(0x103C, 0x1234_5678);
    const cvtdq2pd = try decoder.decodeInstruction(0x390B, &.{ 0xF3, 0x0F, 0xE6, 0x05, 0x38, 0x10, 0x00, 0x00 });
    try testing.expectEqual(decoder.DecodeStatus.executable, cvtdq2pd.status);
    try testing.expectEqualStrings("cvtdq2pd", cvtdq2pd.mnemonic);
    try execute(&regs, &memory, cvtdq2pd);
    try testing.expectEqual(@as(f64, -1234567.0), @as(f64, @bitCast(std.mem.readInt(u64, regs.fpu.xmm[0][0..8], .little))));
    try testing.expectEqual(@as(f64, 0x1234_5678), @as(f64, @bitCast(std.mem.readInt(u64, regs.fpu.xmm[0][8..16], .little))));

    // CVTPD2DQ rounds two doubles and zeros the upper half of the XMM result.
    regs.fpu.xmm[1] = [_]u8{0} ** 16;
    std.mem.writeInt(u64, regs.fpu.xmm[1][0..8], @bitCast(@as(f64, 2.5)), .little);
    std.mem.writeInt(u64, regs.fpu.xmm[1][8..16], @bitCast(@as(f64, -2.5)), .little);
    const cvtpd2dq = try decoder.decodeInstruction(0x3913, &.{ 0x66, 0x0F, 0xE6, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, cvtpd2dq.status);
    try testing.expectEqualStrings("cvtpd2dq", cvtpd2dq.mnemonic);
    try execute(&regs, &memory, cvtpd2dq);
    try testing.expectEqual(@as(i32, 2), @as(i32, @bitCast(std.mem.readInt(u32, regs.fpu.xmm[0][0..4], .little))));
    try testing.expectEqual(@as(i32, -2), @as(i32, @bitCast(std.mem.readInt(u32, regs.fpu.xmm[0][4..8], .little))));
    try testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, regs.fpu.xmm[0][8..16], .little));

    const invalid_unprefixed_e6 = try decoder.decodeInstruction(0x3917, &.{ 0x0F, 0xE6, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.recognized_unimplemented, invalid_unprefixed_e6.status);
}
