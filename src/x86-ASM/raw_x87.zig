//! Bounded x87 subset for the raw PE32 interpreter.
//!
//! The maze loader's injected DLL uses the classic x87 control-word, scalar
//! load/store, compare, and basic arithmetic instructions during startup. This
//! module keeps the architectural stack and tags in RegisterFile.FpuState;
//! values use f64 precision, so 80-bit intermediates and unlisted encodings are
//! still reported as unsupported rather than silently misdecoded.
const std = @import("std");
const reg_map = @import("register_mapping.zig");
const raw_decode = @import("raw_decoder.zig");

pub const ExecuteError = error{
    UnsupportedEncoding,
    InvalidEffectiveAddress,
    UnmappedMemory,
    UnmaskedPrecisionException,
};

const tag_valid: u2 = 0;
const tag_zero: u2 = 1;
const tag_special: u2 = 2;
const tag_empty: u2 = 3;
const status_invalid: u16 = 1 << 0;
const status_precision: u16 = 1 << 5;
const status_stack_fault: u16 = 1 << 6;
const status_c0: u16 = 1 << 8;
const status_c1: u16 = 1 << 9;
const status_c2: u16 = 1 << 10;
const status_c3: u16 = 1 << 14;
const status_condition_mask: u16 = status_c0 | status_c1 | status_c2 | status_c3;
const status_top_mask: u16 = 0x3800;

fn top(fpu: *const reg_map.FpuState) u3 {
    return @truncate(fpu.x87_top);
}

fn physical(fpu: *const reg_map.FpuState, logical: u3) u3 {
    return top(fpu) +% logical;
}

fn tagAt(fpu: *const reg_map.FpuState, index: u3) u2 {
    const shift: u4 = @as(u4, index) * 2;
    return @truncate(fpu.tag >> shift);
}

fn setTag(fpu: *reg_map.FpuState, index: u3, tag: u2) void {
    const shift: u4 = @as(u4, index) * 2;
    const mask: u16 = @as(u16, 3) << shift;
    fpu.tag = (fpu.tag & ~mask) | (@as(u16, tag) << shift);
}

fn syncTop(fpu: *reg_map.FpuState) void {
    fpu.x87_top = top(fpu);
    fpu.status = (fpu.status & ~status_top_mask) | (@as(u16, fpu.x87_top) << 11);
}

fn classify(value: f64) u2 {
    if (value == 0.0) return tag_zero;
    if (std.math.isFinite(value)) return tag_valid;
    return tag_special;
}

fn stackFault(fpu: *reg_map.FpuState, overflow: bool) void {
    fpu.status |= status_invalid | status_stack_fault;
    if (overflow) fpu.status |= status_c1 else fpu.status &= ~status_c1;
}

fn push(fpu: *reg_map.FpuState, value: f64) bool {
    const next = top(fpu) -% 1;
    if (tagAt(fpu, next) != tag_empty) {
        stackFault(fpu, true);
        syncTop(fpu);
        return false;
    }
    fpu.x87_top = next;
    fpu.x87_stack[next] = value;
    fpu.x87_exact_integer_mask &= ~(@as(u8, 1) << next);
    setTag(fpu, next, classify(value));
    syncTop(fpu);
    return true;
}

fn pushInteger(fpu: *reg_map.FpuState, value: i64) void {
    if (!push(fpu, @floatFromInt(value))) return;
    const index = top(fpu);
    fpu.x87_exact_integer[index] = value;
    fpu.x87_exact_integer_mask |= @as(u8, 1) << index;
}

fn get(fpu: *reg_map.FpuState, logical: u3) ?f64 {
    const index = physical(fpu, logical);
    if (tagAt(fpu, index) == tag_empty) {
        stackFault(fpu, false);
        syncTop(fpu);
        return null;
    }
    return fpu.x87_stack[index];
}

fn set(fpu: *reg_map.FpuState, logical: u3, value: f64) bool {
    const index = physical(fpu, logical);
    if (tagAt(fpu, index) == tag_empty) {
        stackFault(fpu, false);
        syncTop(fpu);
        return false;
    }
    fpu.x87_stack[index] = value;
    fpu.x87_exact_integer_mask &= ~(@as(u8, 1) << index);
    setTag(fpu, index, classify(value));
    syncTop(fpu);
    return true;
}

fn pop(fpu: *reg_map.FpuState) ?f64 {
    const index = top(fpu);
    if (tagAt(fpu, index) == tag_empty) {
        stackFault(fpu, false);
        syncTop(fpu);
        return null;
    }
    const value = fpu.x87_stack[index];
    setTag(fpu, index, tag_empty);
    fpu.x87_exact_integer_mask &= ~(@as(u8, 1) << index);
    fpu.x87_top = index +% 1;
    syncTop(fpu);
    return value;
}

fn inRange(memory: *const reg_map.Memory, address: u32, size: usize) bool {
    if (address < memory.base) return false;
    const offset: usize = @intCast(address - memory.base);
    return offset <= memory.data.len and size <= memory.data.len - offset;
}

fn resolveAddress(regs: *const reg_map.RegisterFile, decoded: raw_decode.DecodedInstruction) ?u32 {
    const operand = decoded.operand orelse return null;
    const offset = switch (operand) {
        .mem => |effective| effective.resolve(regs) orelse return null,
        .reg => return null,
    };
    const segment_base: u32 = switch (decoded.segment_override orelse return offset) {
        .cs => regs.cs_desc.base,
        .ds => regs.ds_desc.base,
        .es => regs.es_desc.base,
        .fs => regs.fs_desc.base,
        .gs => regs.gs_desc.base,
        .ss => regs.ss_desc.base,
    };
    return std.math.add(u32, segment_base, offset) catch null;
}

fn read64(memory: *const reg_map.Memory, address: u32) ExecuteError!u64 {
    if (!inRange(memory, address, 8)) return error.UnmappedMemory;
    const high_address = std.math.add(u32, address, 4) catch return error.UnmappedMemory;
    return @as(u64, memory.read32(address)) | (@as(u64, memory.read32(high_address)) << 32);
}

fn readFloat32(memory: *const reg_map.Memory, address: u32) ExecuteError!f64 {
    if (!inRange(memory, address, 4)) return error.UnmappedMemory;
    return @floatCast(@as(f32, @bitCast(memory.read32(address))));
}

fn readSignedInt32(memory: *const reg_map.Memory, address: u32) ExecuteError!f64 {
    if (!inRange(memory, address, 4)) return error.UnmappedMemory;
    return @floatFromInt(@as(i32, @bitCast(memory.read32(address))));
}

fn readSignedInt16(memory: *const reg_map.Memory, address: u32) ExecuteError!f64 {
    if (!inRange(memory, address, 2)) return error.UnmappedMemory;
    return @floatFromInt(@as(i16, @bitCast(memory.read16(address))));
}

fn roundFistpValue(value: f64, control: u16) ?i64 {
    if (!std.math.isFinite(value)) return null;

    const rounded = switch ((control >> 10) & 3) {
        0 => blk: {
            const lower = @floor(value);
            const fraction = value - lower;
            if (fraction < 0.5) break :blk lower;
            if (fraction > 0.5) break :blk lower + 1.0;
            // Round-to-nearest-even, including negative half-way values.
            break :blk if (@rem(lower, 2.0) == 0.0) lower else lower + 1.0;
        },
        1 => @floor(value),
        2 => @ceil(value),
        3 => @trunc(value),
        else => unreachable,
    };

    // f64 represents the signed 64-bit boundary exactly, but not INT64_MAX.
    // Reject 2^63 while permitting -2^63 before the checked conversion.
    const signed_limit: f64 = 9223372036854775808.0;
    if (rounded < -signed_limit or rounded >= signed_limit) return null;
    return @intFromFloat(rounded);
}

fn roundIntegral(value: f64, control: u16) f64 {
    if (!std.math.isFinite(value) or value == 0.0 or @abs(value) >= 4_503_599_627_370_496.0) return value;

    const rounded = switch ((control >> 10) & 3) {
        0 => blk: {
            const lower = @floor(value);
            const fraction = value - lower;
            if (fraction < 0.5) break :blk lower;
            if (fraction > 0.5) break :blk lower + 1.0;
            // IEEE round-to-nearest-even. Checking the lower integer also
            // handles negative halfway values correctly.
            break :blk if (@rem(lower, 2.0) == 0.0) lower else lower + 1.0;
        },
        1 => @floor(value),
        2 => @ceil(value),
        3 => @trunc(value),
        else => unreachable,
    };

    // Preserve the sign bit when a small negative value rounds to zero.
    if (rounded == 0.0 and std.math.signbit(value)) return -0.0;
    return rounded;
}

fn writeFloat32(memory: *reg_map.Memory, address: u32, value: f64) ExecuteError!void {
    if (!inRange(memory, address, 4)) return error.UnmappedMemory;
    memory.write32(address, @bitCast(@as(f32, @floatCast(value))));
}

fn write64(memory: *reg_map.Memory, address: u32, value: u64) ExecuteError!void {
    if (!inRange(memory, address, 8)) return error.UnmappedMemory;
    const high_address = std.math.add(u32, address, 4) catch return error.UnmappedMemory;
    memory.write32(address, @truncate(value));
    memory.write32(high_address, @truncate(value >> 32));
}

fn writeExtended80(memory: *reg_map.Memory, address: u32, value: f64) ExecuteError!void {
    if (!inRange(memory, address, 10)) return error.UnmappedMemory;
    const bits: u64 = @bitCast(value);
    const negative = (bits >> 63) != 0;
    const exponent64: u16 = @truncate((bits >> 52) & 0x7FF);
    const fraction = bits & 0x000F_FFFF_FFFF_FFFF;
    var exponent80: u16 = 0;
    var significand: u64 = 0;

    if (exponent64 == 0x7FF) {
        exponent80 = 0x7FFF;
        significand = 0x8000_0000_0000_0000 | (fraction << 11);
    } else if (exponent64 == 0 and fraction == 0) {
        exponent80 = 0;
        significand = 0;
    } else if (exponent64 != 0) {
        exponent80 = exponent64 + 15_360;
        significand = 0x8000_0000_0000_0000 | (fraction << 11);
    } else {
        // Normalize an f64 subnormal into the extended exponent/significand
        // representation. The source x87 model currently stores values as
        // f64, so this is exact for that model's value, not recovered 80-bit
        // precision that was already discarded by prior arithmetic.
        const highest_bit: i32 = 63 - @as(i32, @intCast(@clz(fraction)));
        const unbiased_exponent = highest_bit - 1074;
        exponent80 = @intCast(unbiased_exponent + 16_383);
        significand = fraction << @intCast(63 - highest_bit);
    }

    try write64(memory, address, significand);
    const sign_exponent_address = std.math.add(u32, address, 8) catch return error.UnmappedMemory;
    memory.write16(sign_exponent_address, exponent80 | (if (negative) @as(u16, 0x8000) else 0));
}

fn write16(memory: *reg_map.Memory, address: u32, value: u16) ExecuteError!void {
    if (!inRange(memory, address, 2)) return error.UnmappedMemory;
    memory.write16(address, value);
}

const IntegerConversion = struct { bits: u64, invalid: bool };

fn integerResult(value: f64, control: u16, width: u8) IntegerConversion {
    const rounded = roundFistpValue(value, control) orelse return .{ .bits = invalidIntegerBits(width), .invalid = true };
    switch (width) {
        16 => {
            if (rounded < std.math.minInt(i16) or rounded > std.math.maxInt(i16)) return .{ .bits = @as(u16, @bitCast(@as(i16, std.math.minInt(i16)))), .invalid = true };
            return .{ .bits = @as(u16, @bitCast(@as(i16, @intCast(rounded)))), .invalid = false };
        },
        32 => {
            if (rounded < std.math.minInt(i32) or rounded > std.math.maxInt(i32)) return .{ .bits = @as(u32, @bitCast(@as(i32, std.math.minInt(i32)))), .invalid = true };
            return .{ .bits = @as(u32, @bitCast(@as(i32, @intCast(rounded)))), .invalid = false };
        },
        64 => return .{ .bits = @bitCast(rounded), .invalid = false },
        else => return .{ .bits = invalidIntegerBits(width), .invalid = true },
    }
}

fn exactIntegerResult(value: i64, width: u8) IntegerConversion {
    switch (width) {
        16 => {
            if (value < @as(i64, std.math.minInt(i16)) or value > @as(i64, std.math.maxInt(i16)))
                return .{ .bits = invalidIntegerBits(width), .invalid = true };
            return .{ .bits = @as(u16, @bitCast(@as(i16, @intCast(value)))), .invalid = false };
        },
        32 => {
            if (value < @as(i64, std.math.minInt(i32)) or value > @as(i64, std.math.maxInt(i32)))
                return .{ .bits = invalidIntegerBits(width), .invalid = true };
            return .{ .bits = @as(u32, @bitCast(@as(i32, @intCast(value)))), .invalid = false };
        },
        64 => return .{ .bits = @bitCast(value), .invalid = false },
        else => return .{ .bits = invalidIntegerBits(width), .invalid = true },
    }
}

fn invalidIntegerBits(width: u8) u64 {
    return switch (width) {
        16 => @as(u16, @bitCast(@as(i16, std.math.minInt(i16)))),
        32 => @as(u32, @bitCast(@as(i32, std.math.minInt(i32)))),
        64 => @as(u64, @bitCast(@as(i64, std.math.minInt(i64)))),
        else => 0,
    };
}

fn writeInteger(memory: *reg_map.Memory, address: u32, width: u8, bits: u64) ExecuteError!void {
    switch (width) {
        16 => {
            if (!inRange(memory, address, 2)) return error.UnmappedMemory;
            memory.write16(address, @truncate(bits));
        },
        32 => {
            if (!inRange(memory, address, 4)) return error.UnmappedMemory;
            memory.write32(address, @truncate(bits));
        },
        64 => try write64(memory, address, bits),
        else => return error.UnsupportedEncoding,
    }
}

fn writeIntegerFromSt0(
    fpu: *reg_map.FpuState,
    memory: *reg_map.Memory,
    address: u32,
    width: u8,
    control: u16,
    pop_after: bool,
) ExecuteError!void {
    const byte_width: usize = width / 8;
    if (!inRange(memory, address, byte_width)) return error.UnmappedMemory;
    const value = get(fpu, 0) orelse return;
    const index = physical(fpu, 0);
    const bit = @as(u8, 1) << index;
    const converted = if (fpu.x87_exact_integer_mask & bit != 0)
        exactIntegerResult(fpu.x87_exact_integer[index], width)
    else
        integerResult(value, control, width);
    try writeInteger(memory, address, width, converted.bits);
    if (converted.invalid) fpu.status |= status_invalid;
    if (pop_after) _ = pop(fpu);
}

fn readPackedBcd(memory: *const reg_map.Memory, address: u32) ExecuteError!i64 {
    if (!inRange(memory, address, 10)) return error.UnmappedMemory;
    var magnitude: u64 = 0;
    var place: u64 = 1;
    for (0..9) |byte_index| {
        const byte = memory.read8(address + @as(u32, @intCast(byte_index)));
        const least_significant_digit = byte & 0x0F;
        const most_significant_digit = byte >> 4;
        if (least_significant_digit > 9 or most_significant_digit > 9) return error.UnsupportedEncoding;
        magnitude += @as(u64, least_significant_digit) * place;
        place *= 10;
        magnitude += @as(u64, most_significant_digit) * place;
        place *= 10;
    }
    if (magnitude > 999_999_999_999_999_999) return error.UnsupportedEncoding;
    const signed: i64 = @intCast(magnitude);
    return if (memory.read8(address + 9) & 0x80 != 0) -signed else signed;
}

fn writePackedBcd(memory: *reg_map.Memory, address: u32, value: i64) ExecuteError!void {
    if (!inRange(memory, address, 10)) return error.UnmappedMemory;
    var magnitude: u64 = @intCast(if (value < 0) -value else value);
    for (0..9) |byte_index| {
        const least_significant_digit: u8 = @intCast(magnitude % 10);
        magnitude /= 10;
        const most_significant_digit: u8 = @intCast(magnitude % 10);
        magnitude /= 10;
        memory.write8(address + @as(u32, @intCast(byte_index)), least_significant_digit | (most_significant_digit << 4));
    }
    memory.write8(address + 9, if (value < 0) 0x80 else 0);
}

fn writePackedBcdIndefinite(memory: *reg_map.Memory, address: u32) ExecuteError!void {
    if (!inRange(memory, address, 10)) return error.UnmappedMemory;
    const indefinite = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0xC0, 0xFF, 0xFF };
    for (indefinite, 0..) |byte, index| memory.write8(address + @as(u32, @intCast(index)), byte);
}

fn loadPackedBcdToSt0(fpu: *reg_map.FpuState, memory: *const reg_map.Memory, address: u32) ExecuteError!void {
    const integer = try readPackedBcd(memory, address);
    if (integer == 0 and memory.read8(address + 9) & 0x80 != 0) {
        _ = push(fpu, -0.0);
    } else {
        pushInteger(fpu, integer);
    }
}

fn storePackedBcdFromSt0(fpu: *reg_map.FpuState, memory: *reg_map.Memory, address: u32) ExecuteError!void {
    if (!inRange(memory, address, 10)) return error.UnmappedMemory;
    const value = get(fpu, 0) orelse return;
    const index = physical(fpu, 0);
    const exact_bit = @as(u8, 1) << index;
    const exact = fpu.x87_exact_integer_mask & exact_bit != 0;
    const rounded = if (exact) fpu.x87_exact_integer[index] else roundFistpValue(value, fpu.control);
    fpu.status &= ~status_c1;
    if (rounded) |integer| {
        if (integer < -999_999_999_999_999_999 or integer > 999_999_999_999_999_999) {
            try writePackedBcdIndefinite(memory, address);
            fpu.status |= status_invalid;
        } else {
            if (!exact and @as(f64, @floatFromInt(integer)) != value) {
                fpu.status |= status_precision;
                if (fpu.control & status_precision == 0) return error.UnmaskedPrecisionException;
                if (@as(f64, @floatFromInt(integer)) > value) fpu.status |= status_c1;
            }
            try writePackedBcd(memory, address, integer);
        }
    } else {
        try writePackedBcdIndefinite(memory, address);
        fpu.status |= status_invalid;
    }
    _ = pop(fpu);
}

fn readExtended80(memory: *const reg_map.Memory, address: u32) ExecuteError!f64 {
    if (!inRange(memory, address, 10)) return error.UnmappedMemory;
    const significand = try read64(memory, address);
    const sign_exp_address = std.math.add(u32, address, 8) catch return error.UnmappedMemory;
    const sign_exp = memory.read16(sign_exp_address);
    const negative = (sign_exp & 0x8000) != 0;
    const exponent: i32 = @intCast(sign_exp & 0x7FFF);
    if (exponent == 0x7FFF) {
        if (significand == 0x8000_0000_0000_0000) {
            const sign_bit: u64 = if (negative) @as(u64, 1) << 63 else 0;
            return @bitCast(sign_bit | 0x7FF0_0000_0000_0000);
        }
        return std.math.nan(f64);
    }
    if (significand == 0) return if (negative) -0.0 else 0.0;
    const unbiased: i32 = (if (exponent == 0) 1 else exponent) - 16383;
    const scale: f64 = @floatFromInt(unbiased - 63);
    const magnitude = @as(f64, @floatFromInt(significand)) * std.math.exp2(scale);
    return if (negative) -magnitude else magnitude;
}

fn compare(fpu: *reg_map.FpuState, lhs: f64, rhs: f64, pop_after: bool) void {
    fpu.status &= ~status_condition_mask;
    if (std.math.isNan(lhs) or std.math.isNan(rhs)) {
        fpu.status |= status_c0 | status_c2 | status_c3;
    } else if (lhs < rhs) {
        fpu.status |= status_c0;
    } else if (lhs == rhs) {
        fpu.status |= status_c3;
    }
    if (pop_after) _ = pop(fpu);
    syncTop(fpu);
}

fn arithmetic(fpu: *reg_map.FpuState, extension: u3, rhs: f64) void {
    const lhs = get(fpu, 0) orelse return;
    const value: f64 = switch (extension) {
        0 => lhs + rhs, // FADD
        1 => lhs * rhs, // FMUL
        4 => lhs - rhs, // FSUB
        5 => rhs - lhs, // FSUBR
        6 => lhs / rhs, // FDIV
        7 => rhs / lhs, // FDIVR
        else => unreachable,
    };
    _ = set(fpu, 0, value);
}

fn isSignalingNan(value: f64) bool {
    const bits: u64 = @bitCast(value);
    const exponent = bits & 0x7FF0_0000_0000_0000;
    const fraction = bits & 0x000F_FFFF_FFFF_FFFF;
    const quiet_bit = bits & 0x0008_0000_0000_0000;
    return exponent == 0x7FF0_0000_0000_0000 and fraction != 0 and quiet_bit == 0;
}

fn compareToIntegerFlags(regs: *reg_map.RegisterFile, lhs: f64, rhs: f64, signal_quiet_nan: bool) void {
    const cf: u32 = 1 << 0;
    const pf: u32 = 1 << 2;
    const af: u32 = 1 << 4;
    const zf: u32 = 1 << 6;
    const sf: u32 = 1 << 7;
    const of: u32 = 1 << 11;
    const updated = cf | pf | af | zf | sf | of;
    var flags = regs.flags.raw() & ~updated;
    const unordered = std.math.isNan(lhs) or std.math.isNan(rhs);
    if (unordered) {
        flags |= cf | pf | zf;
        if (signal_quiet_nan or isSignalingNan(lhs) or isSignalingNan(rhs)) regs.fpu.status |= status_invalid;
    } else if (lhs < rhs) {
        flags |= cf;
    } else if (lhs == rhs) {
        flags |= zf;
    }
    regs.flags = reg_map.Flags.fromRaw(flags);
}

/// Execute only x87 forms that the decoder has positively admitted. Other
/// escapes stop through the ordinary unsupported-instruction path.
pub fn execute(regs: *reg_map.RegisterFile, memory: *reg_map.Memory, decoded: raw_decode.DecodedInstruction) ExecuteError!void {
    const modrm = decoded.modrm orelse return error.UnsupportedEncoding;
    const fpu = &regs.fpu;
    // FNINIT (DB E3) establishes the architectural x87 defaults. It is valid
    // even after MMX use, where the previous stack tags must be discarded.
    if (decoded.opcode == 0xDB and modrm.mod == 3 and modrm.reg == 4 and modrm.rm == 3) {
        fpu.control = 0x037F;
        fpu.status = 0;
        fpu.tag = 0xFFFF;
        fpu.x87_top = 0;
        @memset(&fpu.x87_stack, 0.0);
        @memset(&fpu.x87_exact_integer, 0);
        fpu.x87_exact_integer_mask = 0;
        fpu.mmx_active = false;
        return;
    }
    if (fpu.mmx_active) return error.UnsupportedEncoding;
    if (modrm.mod == 3) {
        if (decoded.opcode == 0xD9 and modrm.reg == 6 and modrm.rm == 7) {
            // FDECSTP decrements TOP modulo eight and leaves data/tag state
            // and the condition codes untouched.
            fpu.x87_top = top(fpu) -% 1;
            syncTop(fpu);
            return;
        }
        if (decoded.opcode == 0xD9 and modrm.reg == 7 and modrm.rm == 0) {
            const dividend = get(fpu, 0) orelse return;
            const divisor = get(fpu, 1) orelse return;
            if (std.math.isNan(dividend) or std.math.isNan(divisor) or
                !std.math.isFinite(dividend) or divisor == 0.0)
            {
                fpu.status |= status_invalid;
                _ = set(fpu, 0, std.math.nan(f64));
                return;
            }
            const remainder = if (std.math.isFinite(divisor)) @rem(dividend, divisor) else dividend;
            _ = set(fpu, 0, remainder);
            fpu.status &= ~status_condition_mask;
            const quotient = @trunc(dividend / divisor);
            if (std.math.isFinite(quotient)) {
                const low_bits: u3 = @truncate(@as(u64, @bitCast(@as(i64, @intFromFloat(@rem(quotient, 8.0))))));
                fpu.status |= (@as(u16, low_bits >> 2) << 8) |
                    (@as(u16, low_bits & 1) << 9) |
                    (@as(u16, (low_bits >> 1) & 1) << 14);
            }
            return;
        }
        if (decoded.opcode == 0xDD and modrm.reg == 0) {
            // FFREE ST(i) marks the selected physical register empty without
            // moving TOP or changing the stored register bits.
            const index = physical(fpu, modrm.rm);
            setTag(fpu, index, tag_empty);
            fpu.x87_exact_integer_mask &= ~(@as(u8, 1) << index);
            return;
        }
        if ((decoded.opcode == 0xDA or decoded.opcode == 0xDB) and modrm.reg <= 3) {
            const condition = switch (modrm.reg) {
                0 => if (decoded.opcode == 0xDA) regs.flags.cf != 0 else regs.flags.cf == 0,
                1 => if (decoded.opcode == 0xDA) regs.flags.zf != 0 else regs.flags.zf == 0,
                2 => if (decoded.opcode == 0xDA)
                    regs.flags.cf != 0 or regs.flags.zf != 0
                else
                    regs.flags.cf == 0 and regs.flags.zf == 0,
                3 => if (decoded.opcode == 0xDA) regs.flags.pf != 0 else regs.flags.pf == 0,
                else => unreachable,
            };
            if (condition) {
                const source = get(fpu, modrm.rm) orelse return;
                _ = set(fpu, 0, source);
            }
            return;
        }
        if (decoded.opcode == 0xD8) {
            const lhs = get(fpu, 0) orelse return;
            const rhs = get(fpu, modrm.rm) orelse return;
            switch (modrm.reg) {
                2 => compare(fpu, lhs, rhs, false), // FCOM ST(i)
                3 => compare(fpu, lhs, rhs, true), // FCOMP ST(i)
                else => arithmetic(fpu, modrm.reg, rhs),
            }
            return;
        }
        if (decoded.opcode == 0xDC) {
            const destination = get(fpu, modrm.rm) orelse return;
            const source = get(fpu, 0) orelse return;
            switch (modrm.reg) {
                0 => _ = set(fpu, modrm.rm, destination + source), // FADD ST(i), ST(0)
                1 => _ = set(fpu, modrm.rm, destination * source), // FMUL ST(i), ST(0)
                2 => compare(fpu, source, destination, false), // FCOM ST(i)
                3 => compare(fpu, source, destination, true), // FCOMP ST(i)
                4 => _ = set(fpu, modrm.rm, source - destination), // FSUBR ST(i), ST(0)
                5 => _ = set(fpu, modrm.rm, destination - source), // FSUB ST(i), ST(0)
                6 => _ = set(fpu, modrm.rm, source / destination), // FDIVR ST(i), ST(0)
                7 => _ = set(fpu, modrm.rm, destination / source), // FDIV ST(i), ST(0)
            }
            return;
        }
        if (decoded.opcode == 0xD9 and modrm.reg == 0) {
            const value = get(fpu, modrm.rm) orelse return; // FLD ST(i)
            _ = push(fpu, value);
            return;
        }
        if (decoded.opcode == 0xD9 and modrm.reg == 1) {
            if (modrm.rm != 0) {
                const st0 = get(fpu, 0) orelse return;
                const sti = get(fpu, modrm.rm) orelse return;
                _ = set(fpu, 0, sti);
                _ = set(fpu, modrm.rm, st0);
            }
            return;
        }
        if (decoded.opcode == 0xD9 and modrm.reg == 4 and (modrm.rm == 0 or modrm.rm == 1)) {
            const value = get(fpu, 0) orelse return;
            _ = set(fpu, 0, if (modrm.rm == 0) -value else @abs(value));
            return;
        }
        if (decoded.opcode == 0xD9 and modrm.reg == 5) {
            const value: ?f64 = switch (modrm.rm) {
                0 => 1.0, // FLD1
                1 => 3.32192809488736234787, // FLDL2T
                2 => 1.44269504088896340736, // FLDL2E
                3 => 3.14159265358979323846, // FLDPI
                4 => 0.30102999566398119521, // FLDLG2
                5 => 0.69314718055994530942, // FLDLN2
                6 => 0.0, // FLDZ
                else => null,
            };
            if (value) |constant| {
                _ = push(fpu, constant);
                return;
            }
        }
        if (decoded.opcode == 0xD9 and modrm.reg == 7) {
            const value = get(fpu, 0) orelse return;
            switch (modrm.rm) {
                2 => {
                    if (value < 0.0) {
                        fpu.status |= status_invalid;
                        _ = set(fpu, 0, std.math.nan(f64));
                    } else {
                        _ = set(fpu, 0, @sqrt(value));
                    }
                },
                6, 7 => {
                    if (!std.math.isFinite(value) or @abs(value) >= 9_223_372_036_854_775_808.0) {
                        fpu.status |= status_c2;
                    } else {
                        fpu.status &= ~status_c2;
                        _ = set(fpu, 0, if (modrm.rm == 6) @sin(value) else @cos(value));
                    }
                },
                4 => {
                    const rounded = roundIntegral(value, fpu.control);
                    if (rounded != value) {
                        fpu.status |= status_precision;
                        if (fpu.control & status_precision == 0) return error.UnmaskedPrecisionException;
                        _ = set(fpu, 0, rounded);
                    }
                },
                else => return error.UnsupportedEncoding,
            }
            syncTop(fpu);
            return;
        }
        if (decoded.opcode == 0xD9 and modrm.reg == 6 and modrm.rm == 1) {
            const x = get(fpu, 0) orelse return; // ST(0)
            const y = get(fpu, 1) orelse return; // ST(1)
            _ = set(fpu, 1, y * @log2(x)); // FYL2X: ST(1) = ST(1) * log2(ST(0))
            _ = pop(fpu);
            return;
        }
        if (decoded.opcode == 0xDE and modrm.reg == 3 and modrm.rm == 1) {
            const lhs = get(fpu, 0) orelse return;
            const rhs = get(fpu, 1) orelse return;
            compare(fpu, lhs, rhs, false);
            _ = pop(fpu);
            _ = pop(fpu);
            syncTop(fpu);
            return;
        }
        if (decoded.opcode == 0xDE and (modrm.reg == 0 or modrm.reg == 1 or modrm.reg == 4 or modrm.reg == 5 or modrm.reg == 6 or modrm.reg == 7)) {
            const destination = get(fpu, modrm.rm) orelse return;
            const source = get(fpu, 0) orelse return;
            const result = switch (modrm.reg) {
                0 => destination + source, // FADDP ST(i), ST(0)
                1 => destination * source, // FMULP ST(i), ST(0)
                4 => source - destination, // FSUBRP ST(i), ST(0)
                5 => destination - source, // FSUBP ST(i), ST(0)
                6 => source / destination, // FDIVRP ST(i), ST(0)
                7 => destination / source, // FDIVP ST(i), ST(0)
                else => unreachable,
            };
            _ = set(fpu, modrm.rm, result);
            _ = pop(fpu);
            return;
        }
        if ((decoded.opcode == 0xDB and (modrm.reg == 5 or modrm.reg == 6)) or
            (decoded.opcode == 0xDF and (modrm.reg == 5 or modrm.reg == 6)))
        {
            const lhs = get(fpu, 0) orelse return;
            const rhs = get(fpu, modrm.rm) orelse return;
            const fcomi = modrm.reg == 6;
            compareToIntegerFlags(regs, lhs, rhs, fcomi);
            if (decoded.opcode == 0xDF) _ = pop(fpu);
            return;
        }
        if (decoded.opcode == 0xDD and (modrm.reg == 2 or modrm.reg == 3)) {
            const value = get(fpu, 0) orelse return;
            _ = set(fpu, modrm.rm, value); // FST/FSTP ST(i)
            if (modrm.reg == 3) _ = pop(fpu);
            return;
        }
        if (decoded.opcode == 0xDB and modrm.reg == 4 and modrm.rm == 2) {
            fpu.status &= ~@as(u16, 0x80FF); // FNCLEX
            syncTop(fpu);
            return;
        }
        if (decoded.opcode == 0xDF and modrm.reg == 4 and modrm.rm == 0) {
            regs.set16(.eax, fpu.status); // FNSTSW AX
            return;
        }
        return error.UnsupportedEncoding;
    }

    const address = resolveAddress(regs, decoded) orelse return error.InvalidEffectiveAddress;
    switch (decoded.opcode) {
        0xD8 => {
            const rhs = try readFloat32(memory, address);
            switch (modrm.reg) {
                2 => {
                    const lhs = get(fpu, 0) orelse return;
                    compare(fpu, lhs, rhs, false); // FCOM m32real
                },
                3 => {
                    const lhs = get(fpu, 0) orelse return;
                    compare(fpu, lhs, rhs, true); // FCOMP m32real
                },
                else => arithmetic(fpu, modrm.reg, rhs),
            }
        },
        0xD9 => {
            switch (modrm.reg) {
                0 => _ = push(fpu, try readFloat32(memory, address)), // FLD m32real
                2, 3 => {
                    const value = get(fpu, 0) orelse return;
                    try writeFloat32(memory, address, value); // FST/FSTP m32real
                    if (modrm.reg == 3) _ = pop(fpu);
                },
                5 => {
                    if (!inRange(memory, address, 2)) return error.UnmappedMemory;
                    fpu.control = memory.read16(address); // FLDCW m16
                },
                7 => try write16(memory, address, fpu.control), // FNSTCW m16
                else => return error.UnsupportedEncoding,
            }
        },
        0xDA => {
            const rhs = try readSignedInt32(memory, address);
            switch (modrm.reg) {
                2 => {
                    const lhs = get(fpu, 0) orelse return;
                    compare(fpu, lhs, rhs, false); // FICOM m32int
                },
                3 => {
                    const lhs = get(fpu, 0) orelse return;
                    compare(fpu, lhs, rhs, true); // FICOMP m32int
                },
                else => arithmetic(fpu, modrm.reg, rhs),
            }
        },
        0xDB => switch (modrm.reg) {
            0 => {
                if (!inRange(memory, address, 4)) return error.UnmappedMemory;
                const signed = @as(i32, @bitCast(memory.read32(address)));
                pushInteger(fpu, signed); // FILD m32
            },
            1 => try writeIntegerFromSt0(fpu, memory, address, 32, (fpu.control & ~@as(u16, 0x0C00)) | 0x0C00, true), // FISTTP m32
            2 => try writeIntegerFromSt0(fpu, memory, address, 32, fpu.control, false), // FIST m32
            3 => try writeIntegerFromSt0(fpu, memory, address, 32, fpu.control, true), // FISTP m32
            5 => _ = push(fpu, try readExtended80(memory, address)), // FLD m80
            7 => {
                if (!inRange(memory, address, 10)) return error.UnmappedMemory;
                const value = get(fpu, 0) orelse return;
                try writeExtended80(memory, address, value); // FSTP m80
                _ = pop(fpu);
            },
            else => return error.UnsupportedEncoding,
        },
        0xDC => {
            const rhs: f64 = @bitCast(try read64(memory, address));
            switch (modrm.reg) {
                2, 3 => {
                    const lhs = get(fpu, 0) orelse return;
                    compare(fpu, lhs, rhs, modrm.reg == 3); // FCOM/FCOMP m64real
                },
                else => arithmetic(fpu, modrm.reg, rhs),
            }
        },
        0xDE => {
            const rhs = try readSignedInt16(memory, address);
            switch (modrm.reg) {
                2 => {
                    const lhs = get(fpu, 0) orelse return;
                    compare(fpu, lhs, rhs, false); // FICOM m16int
                },
                3 => {
                    const lhs = get(fpu, 0) orelse return;
                    compare(fpu, lhs, rhs, true); // FICOMP m16int
                },
                else => arithmetic(fpu, modrm.reg, rhs),
            }
        },
        0xDF => switch (modrm.reg) {
            0 => pushInteger(fpu, @intFromFloat(try readSignedInt16(memory, address))), // FILD m16int
            1 => try writeIntegerFromSt0(fpu, memory, address, 16, (fpu.control & ~@as(u16, 0x0C00)) | 0x0C00, true), // FISTTP m16
            2 => try writeIntegerFromSt0(fpu, memory, address, 16, fpu.control, false), // FIST m16
            3 => try writeIntegerFromSt0(fpu, memory, address, 16, fpu.control, true), // FISTP m16
            5 => {
                if (!inRange(memory, address, 8)) return error.UnmappedMemory;
                const signed = @as(i64, @bitCast(try read64(memory, address)));
                pushInteger(fpu, signed); // FILD m64int
            },
            4 => try loadPackedBcdToSt0(fpu, memory, address), // FBLD m80bcd
            6 => try storePackedBcdFromSt0(fpu, memory, address), // FBSTP m80bcd
            7 => try writeIntegerFromSt0(fpu, memory, address, 64, fpu.control, true), // FISTP m64int
        },
        0xDD => switch (modrm.reg) {
            0 => _ = push(fpu, @as(f64, @bitCast(try read64(memory, address)))), // FLD m64
            1 => try writeIntegerFromSt0(fpu, memory, address, 64, (fpu.control & ~@as(u16, 0x0C00)) | 0x0C00, true), // FISTTP m64
            2, 3 => {
                const value = get(fpu, 0) orelse return;
                try write64(memory, address, @bitCast(value)); // FST/FSTP m64real
                if (modrm.reg == 3) _ = pop(fpu);
            },
            7 => try write16(memory, address, fpu.status), // FNSTSW m16
            else => return error.UnsupportedEncoding,
        },
        else => return error.UnsupportedEncoding,
    }
}

test "x87 stack tags, status top, load/store, and compare pop" {
    var regs = reg_map.RegisterFile{};
    var memory = reg_map.Memory.fromSlice(try std.testing.allocator.alloc(u8, 0x2000));
    defer std.testing.allocator.free(memory.data);
    memory.base = 0x0040_0000;
    @memset(memory.data, 0);
    const value_address = memory.base + 0x100;
    const value_bits: u64 = @bitCast(@as(f64, 2.0));
    memory.write32(value_address, @truncate(value_bits));
    memory.write32(value_address + 4, @truncate(value_bits >> 32));

    const fld = try raw_decode.decodeInstruction(0x1000, &.{ 0xDD, 0x05, 0x00, 0x01, 0x40, 0x00 });
    try execute(&regs, &memory, fld);
    try std.testing.expectEqual(@as(u8, 7), regs.fpu.x87_top);
    try std.testing.expectEqual(@as(u2, tag_valid), tagAt(&regs.fpu, 7));

    const fld1 = try raw_decode.decodeInstruction(0x1006, &.{ 0xD9, 0xE8 });
    try execute(&regs, &memory, fld1);
    const fcomp = try raw_decode.decodeInstruction(0x1008, &.{ 0xDC, 0x1D, 0x00, 0x01, 0x40, 0x00 });
    try execute(&regs, &memory, fcomp);
    try std.testing.expect((regs.fpu.status & status_c0) != 0);
    try std.testing.expectEqual(@as(u8, 7), regs.fpu.x87_top);
    try std.testing.expectEqual(@as(u2, tag_empty), tagAt(&regs.fpu, 6));
}

test "x87 integer conversions honor RC, truncation, widths, and stack effects" {
    const data = try std.testing.allocator.alloc(u8, 0x2000);
    defer std.testing.allocator.free(data);
    @memset(data, 0);
    var memory = reg_map.Memory.fromSlice(data);
    memory.base = 0x0040_0000;
    const target = memory.base + 0x100;
    var regs = reg_map.RegisterFile{};

    // FISTTP m32 always truncates even while the x87 control word requests
    // round-up. It also pops ST(0).
    regs.fpu.control = 0x0B7F;
    try std.testing.expect(push(&regs.fpu, 3.75));
    const fisttp32 = try raw_decode.decodeInstruction(0x1000, &.{ 0xDB, 0x0D, 0x00, 0x01, 0x40, 0x00 });
    try std.testing.expectEqual(raw_decode.DecodeStatus.executable, fisttp32.status);
    try std.testing.expectEqual(@as(u8, 32), fisttp32.width.bits());
    try execute(&regs, &memory, fisttp32);
    try std.testing.expectEqual(@as(u32, 3), memory.read32(target));
    try std.testing.expectEqual(@as(u2, tag_empty), tagAt(&regs.fpu, top(&regs.fpu)));

    // FIST m16 uses RC=round-up and leaves the source stack entry in place.
    try std.testing.expect(push(&regs.fpu, 3.25));
    const fist16 = try raw_decode.decodeInstruction(0x1006, &.{ 0xDF, 0x15, 0x00, 0x01, 0x40, 0x00 });
    try std.testing.expectEqual(raw_decode.DecodeStatus.executable, fist16.status);
    try std.testing.expectEqual(@as(u8, 16), fist16.width.bits());
    try execute(&regs, &memory, fist16);
    try std.testing.expectEqual(@as(u16, 4), memory.read16(target));
    try std.testing.expectEqual(@as(u2, tag_valid), tagAt(&regs.fpu, top(&regs.fpu)));

    // FISTP m16 returns the indefinite integer and sets IE for overflow,
    // while still applying its architectural pop behavior.
    _ = pop(&regs.fpu);
    try std.testing.expect(push(&regs.fpu, 40_000.0));
    const fistp16 = try raw_decode.decodeInstruction(0x100C, &.{ 0xDF, 0x1D, 0x00, 0x01, 0x40, 0x00 });
    try execute(&regs, &memory, fistp16);
    try std.testing.expectEqual(@as(u16, 0x8000), memory.read16(target));
    try std.testing.expect((regs.fpu.status & status_invalid) != 0);
    try std.testing.expectEqual(@as(u2, tag_empty), tagAt(&regs.fpu, top(&regs.fpu)));

    // FILD m64 is exact for this value (below 2^53), but the f64 stack model
    // intentionally makes no exactness claim for every possible i64 operand.
    const integer: i64 = -123_456_789_012;
    try write64(&memory, target, @bitCast(integer));
    const fild64 = try raw_decode.decodeInstruction(0x1012, &.{ 0xDF, 0x2D, 0x00, 0x01, 0x40, 0x00 });
    try std.testing.expectEqual(raw_decode.DecodeStatus.executable, fild64.status);
    try std.testing.expectEqual(@as(u8, 64), fild64.width.bits());
    try execute(&regs, &memory, fild64);
    try std.testing.expectEqual(@as(f64, @floatFromInt(integer)), get(&regs.fpu, 0).?);

    // FSTP m80 writes the ten-byte extended format derived from the modeled
    // f64 value, then pops. It cannot restore precision lost earlier.
    try std.testing.expect(set(&regs.fpu, 0, 1.5));
    const fstp80 = try raw_decode.decodeInstruction(0x1018, &.{ 0xDB, 0x3D, 0x00, 0x01, 0x40, 0x00 });
    try std.testing.expectEqual(raw_decode.DecodeStatus.executable, fstp80.status);
    try execute(&regs, &memory, fstp80);
    try std.testing.expectEqual(@as(u64, 0xC000_0000_0000_0000), try read64(&memory, target));
    try std.testing.expectEqual(@as(u16, 0x3FFF), memory.read16(target + 8));
    try std.testing.expectEqual(@as(u2, tag_empty), tagAt(&regs.fpu, top(&regs.fpu)));
}

test "x87 FISTTP m16 ignores RC and preserves signed truncation" {
    const data = try std.testing.allocator.alloc(u8, 0x2000);
    defer std.testing.allocator.free(data);
    @memset(data, 0);
    var memory = reg_map.Memory.fromSlice(data);
    memory.base = 0x0040_0000;
    const target = memory.base + 0x100;
    var regs = reg_map.RegisterFile{};
    regs.fpu.control = 0x037F; // round-to-nearest
    try std.testing.expect(push(&regs.fpu, -3.75));

    const fisttp16 = try raw_decode.decodeInstruction(0x2000, &.{ 0xDF, 0x0D, 0x00, 0x01, 0x40, 0x00 });
    try execute(&regs, &memory, fisttp16);
    try std.testing.expectEqual(@as(u16, @bitCast(@as(i16, -3))), memory.read16(target));
    try std.testing.expectEqual(@as(u2, tag_empty), tagAt(&regs.fpu, top(&regs.fpu)));
}

test "x87 FRNDINT honors RC, preserves signed zero, and raises masked precision" {
    const cases = [_]struct { input: f64, rc: u2, expected: f64 }{
        .{ .input = 1.5, .rc = 0, .expected = 2.0 },
        .{ .input = 2.5, .rc = 0, .expected = 2.0 },
        .{ .input = -1.5, .rc = 0, .expected = -2.0 },
        .{ .input = -2.5, .rc = 0, .expected = -2.0 },
        .{ .input = -1.2, .rc = 1, .expected = -2.0 },
        .{ .input = -1.2, .rc = 2, .expected = -1.0 },
        .{ .input = -1.9, .rc = 3, .expected = -1.0 },
        .{ .input = -0.25, .rc = 0, .expected = -0.0 },
    };

    const decoded = try raw_decode.decodeInstruction(0x1000, &.{ 0xD9, 0xFC });
    try std.testing.expectEqual(raw_decode.DecodeStatus.executable, decoded.status);
    try std.testing.expectEqualStrings("frndint", decoded.mnemonic);

    const data = try std.testing.allocator.alloc(u8, 0x100);
    defer std.testing.allocator.free(data);
    @memset(data, 0);
    var memory = reg_map.Memory.fromSlice(data);
    memory.base = 0x0040_0000;

    for (cases) |case| {
        var regs = reg_map.RegisterFile{};
        regs.fpu.control = 0x037F | (@as(u16, case.rc) << 10);
        try std.testing.expect(push(&regs.fpu, case.input));
        try execute(&regs, &memory, decoded);
        const actual = get(&regs.fpu, 0).?;
        try std.testing.expectEqual(@as(u64, @bitCast(case.expected)), @as(u64, @bitCast(actual)));
        try std.testing.expectEqual(@as(u3, 7), regs.fpu.x87_top);
        try std.testing.expectEqual(if (case.expected == 0.0) tag_zero else tag_valid, tagAt(&regs.fpu, 7));
        if (case.input != case.expected) {
            try std.testing.expect((regs.fpu.status & status_precision) != 0);
        }
    }

    var unmasked = reg_map.RegisterFile{};
    unmasked.fpu.control = 0x035F; // precision exception mask cleared
    try std.testing.expect(push(&unmasked.fpu, 1.25));
    try std.testing.expectError(error.UnmaskedPrecisionException, execute(&unmasked, &memory, decoded));
    try std.testing.expectEqual(@as(f64, 1.25), get(&unmasked.fpu, 0).?);
    try std.testing.expect((unmasked.fpu.status & status_precision) != 0);
}

test "x87 logarithm constants and FYL2X execute the loader's natural-log sequence" {
    var regs = reg_map.RegisterFile{};
    const data = try std.testing.allocator.alloc(u8, 0x2000);
    defer std.testing.allocator.free(data);
    @memset(data, 0);
    var memory = reg_map.Memory.fromSlice(data);
    memory.base = 0x0040_0000;
    const input_address = memory.base + 0x100;
    try write64(&memory, input_address, @bitCast(@as(f64, 8.0)));

    const fldln2 = try raw_decode.decodeInstruction(0x1000, &.{ 0xD9, 0xED });
    try std.testing.expectEqual(raw_decode.RawOp.x87, fldln2.op);
    try std.testing.expectEqual(raw_decode.DecodeStatus.executable, fldln2.status);
    try execute(&regs, &memory, fldln2);

    const fld_x = try raw_decode.decodeInstruction(0x1002, &.{ 0xDD, 0x05, 0x00, 0x01, 0x40, 0x00 });
    try execute(&regs, &memory, fld_x);
    const fyl2x = try raw_decode.decodeInstruction(0x1008, &.{ 0xD9, 0xF1 });
    try std.testing.expectEqual(raw_decode.RawOp.x87, fyl2x.op);
    try std.testing.expectEqual(raw_decode.DecodeStatus.executable, fyl2x.status);
    try execute(&regs, &memory, fyl2x);

    try std.testing.expectEqual(@as(u3, 7), regs.fpu.x87_top);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0 * 0.69314718055994530942), get(&regs.fpu, 0).?, 1e-12);
}

test "x87 register compare exchange and pop forms execute" {
    var regs = reg_map.RegisterFile{};
    var empty_memory: [0]u8 = .{};
    var memory = reg_map.Memory.fromSlice(&empty_memory);
    _ = push(&regs.fpu, 2.0);
    _ = push(&regs.fpu, 1.0);

    const fcom = try raw_decode.decodeInstruction(0x1000, &.{ 0xD8, 0xD1 });
    try std.testing.expectEqual(raw_decode.DecodeStatus.executable, fcom.status);
    try execute(&regs, &memory, fcom);
    try std.testing.expect((regs.fpu.status & status_c0) != 0);

    const fxch = try raw_decode.decodeInstruction(0x1002, &.{ 0xD9, 0xC9 });
    try execute(&regs, &memory, fxch);
    try std.testing.expectEqual(@as(f64, 2.0), get(&regs.fpu, 0).?);
    try std.testing.expectEqual(@as(f64, 1.0), get(&regs.fpu, 1).?);

    const fstp_st0 = try raw_decode.decodeInstruction(0x1004, &.{ 0xDD, 0xD8 });
    try execute(&regs, &memory, fstp_st0);
    try std.testing.expectEqual(@as(u3, 7), regs.fpu.x87_top);
    try std.testing.expectEqual(@as(f64, 1.0), get(&regs.fpu, 0).?);
}

test "x87 conditional moves obey EFLAGS and skip the source on a false condition" {
    var regs = reg_map.RegisterFile{};
    var empty_memory: [0]u8 = .{};
    var memory = reg_map.Memory.fromSlice(&empty_memory);
    _ = push(&regs.fpu, 1.0);
    _ = push(&regs.fpu, 2.0);

    regs.flags.cf = 1;
    const fcmovb = try raw_decode.decodeInstruction(0x1000, &.{ 0xDA, 0xC1 }); // fcmovb st(0), st(1)
    try std.testing.expectEqual(raw_decode.DecodeStatus.executable, fcmovb.status);
    try std.testing.expectEqualStrings("fcmovb", fcmovb.mnemonic);
    try execute(&regs, &memory, fcmovb);
    try std.testing.expectEqual(@as(f64, 1.0), get(&regs.fpu, 0).?);

    regs.flags.cf = 0;
    _ = set(&regs.fpu, 0, 7.0);
    const false_fcmovb = try raw_decode.decodeInstruction(0x1002, &.{ 0xDA, 0xC1 });
    try execute(&regs, &memory, false_fcmovb);
    try std.testing.expectEqual(@as(f64, 7.0), get(&regs.fpu, 0).?);

    regs.flags.zf = 0;
    const fcmovne = try raw_decode.decodeInstruction(0x1004, &.{ 0xDB, 0xC1 });
    try std.testing.expectEqualStrings("fcmovne", fcmovne.mnemonic);
    try execute(&regs, &memory, fcmovne);
    try std.testing.expectEqual(@as(f64, 1.0), get(&regs.fpu, 0).?);

    setTag(&regs.fpu, physical(&regs.fpu, 1), tag_empty);
    regs.fpu.status &= ~status_invalid;
    regs.flags.cf = 0;
    try execute(&regs, &memory, false_fcmovb);
    try std.testing.expectEqual(@as(u16, 0), regs.fpu.status & status_invalid);
}

test "x87 DE pop arithmetic uses operand order and advances TOP" {
    const Case = struct {
        opcode: u8,
        modrm: u8,
        expected: f64,
    };
    const cases = [_]Case{
        .{ .opcode = 0xDE, .modrm = 0xC1, .expected = 3.0 }, // FADDP
        .{ .opcode = 0xDE, .modrm = 0xC9, .expected = 2.0 }, // FMULP
        .{ .opcode = 0xDE, .modrm = 0xE1, .expected = -1.0 }, // FSUBRP
        .{ .opcode = 0xDE, .modrm = 0xE9, .expected = 1.0 }, // FSUBP
        .{ .opcode = 0xDE, .modrm = 0xF1, .expected = 0.5 }, // FDIVRP
        .{ .opcode = 0xDE, .modrm = 0xF9, .expected = 2.0 }, // FDIVP
    };

    var empty_memory: [0]u8 = .{};
    var memory = reg_map.Memory.fromSlice(&empty_memory);
    for (cases) |case| {
        var regs = reg_map.RegisterFile{};
        _ = push(&regs.fpu, 2.0); // ST(1)
        _ = push(&regs.fpu, 1.0); // ST(0)
        const decoded = try raw_decode.decodeInstruction(0x1000, &.{ case.opcode, case.modrm });
        try std.testing.expectEqual(raw_decode.DecodeStatus.executable, decoded.status);
        try execute(&regs, &memory, decoded);
        try std.testing.expectEqual(@as(u3, 6), regs.fpu.x87_top);
        try std.testing.expectApproxEqAbs(case.expected, get(&regs.fpu, 0).?, 1e-12);
    }
}

test "x87 FCOMPP compares ST0 with ST1 and pops twice" {
    var regs = reg_map.RegisterFile{};
    var empty_memory: [0]u8 = .{};
    var memory = reg_map.Memory.fromSlice(&empty_memory);
    _ = push(&regs.fpu, 2.0);
    _ = push(&regs.fpu, 1.0);

    const fcompp = try raw_decode.decodeInstruction(0x1000, &.{ 0xDE, 0xD9 });
    try std.testing.expectEqual(raw_decode.DecodeStatus.executable, fcompp.status);
    try execute(&regs, &memory, fcompp);

    try std.testing.expectEqual(@as(u3, 0), regs.fpu.x87_top);
    try std.testing.expect((regs.fpu.status & status_c0) != 0);
    try std.testing.expect((regs.fpu.status & status_c3) == 0);
    try std.testing.expectEqual(tag_empty, tagAt(&regs.fpu, 6));
    try std.testing.expectEqual(tag_empty, tagAt(&regs.fpu, 7));
}

test "x87 FUCOMI and FCOMIP transfer compare results to EFLAGS" {
    var empty_memory: [0]u8 = .{};
    var memory = reg_map.Memory.fromSlice(&empty_memory);

    var fucomi_regs = reg_map.RegisterFile{};
    _ = push(&fucomi_regs.fpu, 3.0);
    _ = push(&fucomi_regs.fpu, 2.0);
    const fucomi = try raw_decode.decodeInstruction(0x1000, &.{ 0xDB, 0xE9 });
    try execute(&fucomi_regs, &memory, fucomi);
    try std.testing.expectEqual(@as(u3, 6), fucomi_regs.fpu.x87_top);
    try std.testing.expect((fucomi_regs.flags.raw() & 1) != 0); // CF: ST(0) < ST(1)
    try std.testing.expect((fucomi_regs.flags.raw() & ((1 << 6) | (1 << 2))) == 0);

    var fcomip_regs = reg_map.RegisterFile{};
    _ = push(&fcomip_regs.fpu, 3.0);
    _ = push(&fcomip_regs.fpu, 2.0);
    const fcomip = try raw_decode.decodeInstruction(0x1000, &.{ 0xDF, 0xF1 });
    try execute(&fcomip_regs, &memory, fcomip);
    try std.testing.expectEqual(@as(u3, 7), fcomip_regs.fpu.x87_top);
    try std.testing.expect((fcomip_regs.flags.raw() & 1) != 0);
}

test "FUCOMI quiet NaN does not raise invalid while FCOMI does" {
    var empty_memory: [0]u8 = .{};
    var memory = reg_map.Memory.fromSlice(&empty_memory);

    var fucomi_regs = reg_map.RegisterFile{};
    _ = push(&fucomi_regs.fpu, 1.0);
    _ = push(&fucomi_regs.fpu, std.math.nan(f64));
    const fucomi = try raw_decode.decodeInstruction(0x1000, &.{ 0xDB, 0xE9 });
    try execute(&fucomi_regs, &memory, fucomi);
    try std.testing.expect((fucomi_regs.fpu.status & status_invalid) == 0);
    try std.testing.expect((fucomi_regs.flags.raw() & ((1 << 0) | (1 << 2) | (1 << 6))) == ((1 << 0) | (1 << 2) | (1 << 6)));

    var fcomi_regs = reg_map.RegisterFile{};
    _ = push(&fcomi_regs.fpu, 1.0);
    _ = push(&fcomi_regs.fpu, std.math.nan(f64));
    const fcomi = try raw_decode.decodeInstruction(0x1000, &.{ 0xDB, 0xF1 });
    try execute(&fcomi_regs, &memory, fcomi);
    try std.testing.expect((fcomi_regs.fpu.status & status_invalid) != 0);
}

test "x87 DC register arithmetic writes ST(i) and handles ST(0)" {
    var regs = reg_map.RegisterFile{};
    var empty_memory: [0]u8 = .{};
    var memory = reg_map.Memory.fromSlice(&empty_memory);
    _ = push(&regs.fpu, 3.0);
    _ = push(&regs.fpu, 2.0);

    const add = try raw_decode.decodeInstruction(0x1000, &.{ 0xDC, 0xC1 });
    try std.testing.expectEqual(raw_decode.RawOp.x87, add.op);
    try std.testing.expectEqual(raw_decode.DecodeStatus.executable, add.status);
    try execute(&regs, &memory, add);
    try std.testing.expectEqual(@as(f64, 2.0), get(&regs.fpu, 0).?);
    try std.testing.expectEqual(@as(f64, 5.0), get(&regs.fpu, 1).?);

    // The filesystem dylib's startup sequence uses DC C0 to double ST(0).
    const double = try raw_decode.decodeInstruction(0x1002, &.{ 0xDC, 0xC0 });
    try std.testing.expectEqual(raw_decode.DecodeStatus.executable, double.status);
    try execute(&regs, &memory, double);
    try std.testing.expectEqual(@as(f64, 4.0), get(&regs.fpu, 0).?);
}

test "x87 extended load and control-word access preserve boundaries" {
    var regs = reg_map.RegisterFile{};
    const data = try std.testing.allocator.alloc(u8, 0x2000);
    defer std.testing.allocator.free(data);
    @memset(data, 0);
    var memory = reg_map.Memory.fromSlice(data);
    memory.base = 0x0040_0000;
    const address = memory.base + 0x100;
    // 1.5 as extended80: exponent 16383 and significand 1.5 * 2^63.
    memory.write32(address, 0x0000_0000);
    memory.write32(address + 4, 0xC000_0000);
    memory.write16(address + 8, 0x3FFF);
    const fld80 = try raw_decode.decodeInstruction(0x1000, &.{ 0xDB, 0x2D, 0x00, 0x01, 0x40, 0x00 });
    try execute(&regs, &memory, fld80);
    try std.testing.expectEqual(@as(f64, 1.5), get(&regs.fpu, 0).?);

    memory.write16(address + 0x20, 0x027F);
    regs.ebp = address;
    const fldcw = try raw_decode.decodeInstruction(0x1006, &.{ 0xD9, 0x6D, 0x20 });
    try execute(&regs, &memory, fldcw);
    try std.testing.expectEqual(@as(u16, 0x027F), regs.fpu.control);

    memory.write16(address + 0x22, 0);
    const fnstcw = try raw_decode.decodeInstruction(0x1009, &.{ 0xD9, 0x7D, 0x22 });
    try execute(&regs, &memory, fnstcw);
    try std.testing.expectEqual(@as(u16, 0x027F), memory.read16(address + 0x22));
}

test "x87 FNSTSW m16 stores the status word without changing the stack" {
    var regs = reg_map.RegisterFile{};
    const data = try std.testing.allocator.alloc(u8, 0x2000);
    defer std.testing.allocator.free(data);
    @memset(data, 0);
    var memory = reg_map.Memory.fromSlice(data);
    memory.base = 0x0040_0000;
    const destination = memory.base + 0x100;
    regs.ebp = destination + 10;
    regs.fpu.x87_top = 2;
    regs.fpu.status = 0x5500;

    const fnstsw = try raw_decode.decodeInstruction(0x1000, &.{ 0xDD, 0x7D, 0xF6 });
    try std.testing.expectEqual(raw_decode.DecodeStatus.executable, fnstsw.status);
    try std.testing.expectEqualStrings("fnstsw [ebp-0xA]", fnstsw.textSlice());
    try std.testing.expectEqual(@as(u8, 16), fnstsw.width.bits());
    try execute(&regs, &memory, fnstsw);
    try std.testing.expectEqual(@as(u16, 0x5500), memory.read16(destination));
    try std.testing.expectEqual(@as(u3, 2), regs.fpu.x87_top);
}

test "x87 m32 arithmetic and comparisons preserve stack behavior" {
    const data = try std.testing.allocator.alloc(u8, 0x2000);
    defer std.testing.allocator.free(data);
    @memset(data, 0);
    var memory = reg_map.Memory.fromSlice(data);
    memory.base = 0x0040_0000;
    const operand_address = memory.base + 0x100;
    memory.write32(operand_address, @bitCast(@as(f32, 2.0)));

    var regs = reg_map.RegisterFile{};
    _ = push(&regs.fpu, 3.0);
    const fmul = try raw_decode.decodeInstruction(0x1000, &.{ 0xD8, 0x0D, 0x00, 0x01, 0x40, 0x00 });
    try std.testing.expectEqual(raw_decode.DecodeStatus.executable, fmul.status);
    try std.testing.expectEqual(raw_decode.RawOp.x87, fmul.op);
    try std.testing.expectEqual(@as(u8, 32), @intFromEnum(fmul.width));
    try execute(&regs, &memory, fmul);
    try std.testing.expectEqual(@as(f64, 6.0), get(&regs.fpu, 0).?);

    memory.write32(operand_address, @bitCast(@as(f32, 10.0)));
    const fcom = try raw_decode.decodeInstruction(0x1006, &.{ 0xD8, 0x15, 0x00, 0x01, 0x40, 0x00 });
    try execute(&regs, &memory, fcom);
    try std.testing.expect((regs.fpu.status & status_c0) != 0);
    try std.testing.expectEqual(@as(f64, 6.0), get(&regs.fpu, 0).?);

    const fcomp = try raw_decode.decodeInstruction(0x100C, &.{ 0xD8, 0x1D, 0x00, 0x01, 0x40, 0x00 });
    try execute(&regs, &memory, fcomp);
    try std.testing.expectEqual(@as(u8, 0), regs.fpu.x87_top);
    try std.testing.expectEqual(@as(u2, tag_empty), tagAt(&regs.fpu, 7));
}

test "x87 m32 store rounds and optional pop is exact" {
    const data = try std.testing.allocator.alloc(u8, 0x2000);
    defer std.testing.allocator.free(data);
    @memset(data, 0);
    var memory = reg_map.Memory.fromSlice(data);
    memory.base = 0x0040_0000;
    const destination = memory.base + 0x100;
    var regs = reg_map.RegisterFile{};
    _ = push(&regs.fpu, 1.0 / 3.0);

    const fst = try raw_decode.decodeInstruction(0x1000, &.{ 0xD9, 0x15, 0x00, 0x01, 0x40, 0x00 });
    try execute(&regs, &memory, fst);
    try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, @floatCast(1.0 / 3.0)))), memory.read32(destination));
    try std.testing.expectEqual(@as(u3, 7), regs.fpu.x87_top);

    const fstp = try raw_decode.decodeInstruction(0x1006, &.{ 0xD9, 0x1D, 0x00, 0x01, 0x40, 0x00 });
    try execute(&regs, &memory, fstp);
    try std.testing.expectEqual(@as(u3, 0), regs.fpu.x87_top);
}

test "x87 integer arithmetic sign-extends m32 and m16 operands" {
    const data = try std.testing.allocator.alloc(u8, 0x2000);
    defer std.testing.allocator.free(data);
    @memset(data, 0);
    var memory = reg_map.Memory.fromSlice(data);
    memory.base = 0x0040_0000;
    const operand_address = memory.base + 0x100;
    memory.write32(operand_address, @bitCast(@as(i32, -4)));
    memory.write16(operand_address + 4, @bitCast(@as(i16, 2)));

    var regs = reg_map.RegisterFile{};
    _ = push(&regs.fpu, 3.0);
    const fimul = try raw_decode.decodeInstruction(0x1000, &.{ 0xDA, 0x0D, 0x00, 0x01, 0x40, 0x00 });
    try std.testing.expectEqual(raw_decode.DecodeStatus.executable, fimul.status);
    try execute(&regs, &memory, fimul);
    try std.testing.expectEqual(@as(f64, -12.0), get(&regs.fpu, 0).?);

    const fisubr = try raw_decode.decodeInstruction(0x1006, &.{ 0xDE, 0x2D, 0x04, 0x01, 0x40, 0x00 });
    try execute(&regs, &memory, fisubr);
    try std.testing.expectEqual(@as(f64, 14.0), get(&regs.fpu, 0).?);
}

test "x87 FISTP m32 rounds, stores, and pops" {
    const data = try std.testing.allocator.alloc(u8, 0x100);
    defer std.testing.allocator.free(data);
    @memset(data, 0);
    var memory = reg_map.Memory.fromSlice(data);
    memory.base = 0x0040_0000;
    const destination = memory.base + 0x40;
    var regs = reg_map.RegisterFile{};
    _ = push(&regs.fpu, -2.5);

    const fistp = try raw_decode.decodeInstruction(0x1000, &.{ 0xDB, 0x1D, 0x40, 0x00, 0x40, 0x00 });
    try std.testing.expectEqual(raw_decode.DecodeStatus.executable, fistp.status);
    try execute(&regs, &memory, fistp);
    try std.testing.expectEqual(@as(i32, -2), @as(i32, @bitCast(memory.read32(destination))));
    try std.testing.expectEqual(@as(u3, 0), regs.fpu.x87_top);

    var invalid_regs = reg_map.RegisterFile{};
    _ = push(&invalid_regs.fpu, std.math.nan(f64));
    try execute(&invalid_regs, &memory, fistp);
    try std.testing.expectEqual(@as(i32, std.math.minInt(i32)), @as(i32, @bitCast(memory.read32(destination))));
    try std.testing.expect((invalid_regs.fpu.status & status_invalid) != 0);
    try std.testing.expectEqual(@as(u3, 0), invalid_regs.fpu.x87_top);
}

test "x87 FNSTSW memory stores the full status word without popping" {
    const data = try std.testing.allocator.alloc(u8, 0x2000);
    defer std.testing.allocator.free(data);
    @memset(data, 0);
    var memory = reg_map.Memory.fromSlice(data);
    memory.base = 0x0040_0000;
    const destination = memory.base + 0x100;
    var regs = reg_map.RegisterFile{};
    regs.fpu.status = 0x7D81;
    _ = push(&regs.fpu, 9.0);
    const top_before = regs.fpu.x87_top;
    const fnstsw = try raw_decode.decodeInstruction(0x1000, &.{ 0xDF, 0x3D, 0x00, 0x01, 0x40, 0x00 });
    try std.testing.expectEqual(raw_decode.DecodeStatus.executable, fnstsw.status);
    try execute(&regs, &memory, fnstsw);
    try std.testing.expectEqual(@as(u16, 0x7D81), memory.read16(destination));
    try std.testing.expectEqual(top_before, regs.fpu.x87_top);
}
