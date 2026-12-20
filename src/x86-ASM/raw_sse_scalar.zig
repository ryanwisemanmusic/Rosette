//! Scalar legacy SSE floating-point operations for the PE32 raw interpreter.
//!
//! The implementation uses IEEE host arithmetic plus binary128 intermediates
//! for the basic binary32/binary64 arithmetic and MXCSR-directed narrowing.
//! Approximate reciprocal instructions are permitted to differ within their
//! architectural error bound. Full SIMD exception delivery and every x86
//! denormal/NaN payload corner remain separate proof obligations.

const std = @import("std");
const raw_decode = @import("raw_decoder.zig");
const reg_map = @import("register_mapping.zig");
const highway = @import("isa_highway");

const RegisterFile = reg_map.RegisterFile;
const Memory = reg_map.Memory;
const DecodedInstruction = raw_decode.DecodedInstruction;
const SseScalarKind = raw_decode.SseScalarKind;
const ModRm = @import("decode_scaffold.zig").ModRm;

pub const ExecuteError = error{
    InvalidInstruction,
    InvalidAddress,
    UnmappedMemory,
    UnmaskedSseException,
};

const mxcsr_invalid: u32 = 1 << 0;
const mxcsr_denormal: u32 = 1 << 1;
const mxcsr_divide_zero: u32 = 1 << 2;
const mxcsr_overflow: u32 = 1 << 3;
const mxcsr_underflow: u32 = 1 << 4;
const mxcsr_precision: u32 = 1 << 5;
const mxcsr_exception_mask: u32 = 0x3F;
const mxcsr_rounding_mask: u32 = 0x6000;

fn resolveAddress(decoded: DecodedInstruction, regs: *const RegisterFile) ExecuteError!u32 {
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

fn readMemoryScalar(memory: *const Memory, address: u32, double: bool) ExecuteError!u64 {
    const width: highway.Width = if (double) .bits64 else .bits32;
    if (!highway.validateRange(memory.base, memory.data.len, address, width, .read, true).allowed())
        return error.UnmappedMemory;
    if (double) {
        const high_address = std.math.add(u32, address, 4) catch return error.InvalidAddress;
        return @as(u64, memory.read32(address)) | (@as(u64, memory.read32(high_address)) << 32);
    }
    return memory.read32(address);
}

fn writeMemoryScalar(memory: *Memory, address: u32, double: bool, bits: u64) ExecuteError!void {
    const width: highway.Width = if (double) .bits64 else .bits32;
    if (!highway.validateRange(memory.base, memory.data.len, address, width, .write, true).allowed())
        return error.UnmappedMemory;
    memory.write32(address, @truncate(bits));
    if (double) {
        const high_address = std.math.add(u32, address, 4) catch return error.InvalidAddress;
        memory.write32(high_address, @truncate(bits >> 32));
    }
}

fn sourceFloatBits(decoded: DecodedInstruction, regs: *const RegisterFile, memory: *const Memory, double: bool) ExecuteError!u64 {
    const modrm: ModRm = decoded.modrm orelse return error.InvalidInstruction;
    if (modrm.mod == 3) {
        const lane = regs.fpu.xmm[modrm.rm];
        if (double) return std.mem.readInt(u64, lane[0..8], .little);
        return std.mem.readInt(u32, lane[0..4], .little);
    }
    return readMemoryScalar(memory, try resolveAddress(decoded, regs), double);
}

fn sourceI32(decoded: DecodedInstruction, regs: *const RegisterFile, memory: *const Memory) ExecuteError!i32 {
    const modrm: ModRm = decoded.modrm orelse return error.InvalidInstruction;
    if (modrm.mod == 3) return @bitCast(regs.get(@enumFromInt(modrm.rm)));
    return @bitCast(@as(u32, @truncate(try readMemoryScalar(memory, try resolveAddress(decoded, regs), false))));
}

fn writeXmmLow(regs: *RegisterFile, destination: u3, width: u8, bits: u64) void {
    if (width == 64) {
        std.mem.writeInt(u64, regs.fpu.xmm[destination][0..8], bits, .little);
    } else {
        std.mem.writeInt(u32, regs.fpu.xmm[destination][0..4], @truncate(bits), .little);
    }
}

fn readXmmLow(regs: *const RegisterFile, source: u3, width: u8) u64 {
    if (width == 64) return std.mem.readInt(u64, regs.fpu.xmm[source][0..8], .little);
    return std.mem.readInt(u32, regs.fpu.xmm[source][0..4], .little);
}

fn isNan32(bits: u32) bool {
    return (bits & 0x7F80_0000) == 0x7F80_0000 and (bits & 0x007F_FFFF) != 0;
}

fn isSignalingNan32(bits: u32) bool {
    return isNan32(bits) and (bits & 0x0040_0000) == 0;
}

fn isNan64(bits: u64) bool {
    return (bits & 0x7FF0_0000_0000_0000) == 0x7FF0_0000_0000_0000 and
        (bits & 0x000F_FFFF_FFFF_FFFF) != 0;
}

fn isSignalingNan64(bits: u64) bool {
    return isNan64(bits) and (bits & 0x0008_0000_0000_0000) == 0;
}

fn isSubnormal32(bits: u32) bool {
    return (bits & 0x7F80_0000) == 0 and (bits & 0x007F_FFFF) != 0;
}

fn isSubnormal64(bits: u64) bool {
    return (bits & 0x7FF0_0000_0000_0000) == 0 and (bits & 0x000F_FFFF_FFFF_FFFF) != 0;
}

fn raiseMxcsr(regs: *RegisterFile, exceptions: u32) ExecuteError!void {
    const flags = exceptions & mxcsr_exception_mask;
    regs.fpu.mxcsr |= flags;
    const masks = (regs.fpu.mxcsr >> 7) & mxcsr_exception_mask;
    if ((flags & ~masks) != 0) return error.UnmaskedSseException;
}

fn nextUp32(value: f32) f32 {
    if (std.math.isNan(value) or value == std.math.inf(f32)) return value;
    if (value == 0) return @bitCast(@as(u32, 1));
    const bits: u32 = @bitCast(value);
    return @bitCast(if (value > 0) bits +% 1 else bits -% 1);
}

fn nextDown32(value: f32) f32 {
    if (std.math.isNan(value) or value == -std.math.inf(f32)) return value;
    if (value == 0) return @bitCast(@as(u32, 0x8000_0001));
    const bits: u32 = @bitCast(value);
    return @bitCast(if (value > 0) bits -% 1 else bits +% 1);
}

fn nextUp64(value: f64) f64 {
    if (std.math.isNan(value) or value == std.math.inf(f64)) return value;
    if (value == 0) return @bitCast(@as(u64, 1));
    const bits: u64 = @bitCast(value);
    return @bitCast(if (value > 0) bits +% 1 else bits -% 1);
}

fn nextDown64(value: f64) f64 {
    if (std.math.isNan(value) or value == -std.math.inf(f64)) return value;
    if (value == 0) return @bitCast(@as(u64, 0x8000_0000_0000_0001));
    const bits: u64 = @bitCast(value);
    return @bitCast(if (value > 0) bits -% 1 else bits +% 1);
}

fn roundF32(exact: f128, mode: u2) f32 {
    var rounded: f32 = @floatCast(exact);
    if (!std.math.isFinite(exact) or !std.math.isFinite(rounded)) {
        if (std.math.isFinite(exact) and std.math.isInf(rounded)) {
            if (mode == 1 and rounded > 0) rounded = nextDown32(rounded);
            if (mode == 2 and rounded < 0) rounded = nextUp32(rounded);
            if (mode == 3) rounded = if (rounded > 0) nextDown32(rounded) else nextUp32(rounded);
        }
        return rounded;
    }
    const back: f128 = @floatCast(rounded);
    if (mode == 1 and back > exact) rounded = nextDown32(rounded) else if (mode == 2 and back < exact) rounded = nextUp32(rounded) else if (mode == 3 and ((exact > 0 and back > exact) or (exact < 0 and back < exact))) {
        rounded = if (exact > 0) nextDown32(rounded) else nextUp32(rounded);
    }
    return rounded;
}

fn roundF64(exact: f128, mode: u2) f64 {
    var rounded: f64 = @floatCast(exact);
    if (!std.math.isFinite(exact) or !std.math.isFinite(rounded)) {
        if (std.math.isFinite(exact) and std.math.isInf(rounded)) {
            if (mode == 1 and rounded > 0) rounded = nextDown64(rounded);
            if (mode == 2 and rounded < 0) rounded = nextUp64(rounded);
            if (mode == 3) rounded = if (rounded > 0) nextDown64(rounded) else nextUp64(rounded);
        }
        return rounded;
    }
    const back: f128 = @floatCast(rounded);
    if (mode == 1 and back > exact) rounded = nextDown64(rounded) else if (mode == 2 and back < exact) rounded = nextUp64(rounded) else if (mode == 3 and ((exact > 0 and back > exact) or (exact < 0 and back < exact))) {
        rounded = if (exact > 0) nextDown64(rounded) else nextUp64(rounded);
    }
    return rounded;
}

fn mxcsrRoundingMode(regs: *const RegisterFile) u2 {
    return @truncate((regs.fpu.mxcsr & mxcsr_rounding_mask) >> 13);
}

fn floatToI32(value: f64, mode: u2) ?i32 {
    if (!std.math.isFinite(value)) return null;
    const rounded: f64 = switch (mode) {
        0 => blk: {
            const floor_value = @floor(value);
            const fraction = value - floor_value;
            if (fraction < 0.5) break :blk floor_value;
            if (fraction > 0.5) break :blk floor_value + 1.0;
            break :blk if (@rem(floor_value, 2.0) == 0.0) floor_value else floor_value + 1.0;
        },
        1 => @floor(value),
        2 => @ceil(value),
        3 => @trunc(value),
    };
    if (rounded < -2147483648.0 or rounded >= 2147483648.0) return null;
    return @intFromFloat(rounded);
}

fn compareFlags(regs: *RegisterFile, lhs: f64, rhs: f64, unordered: bool) void {
    regs.flags.of = 0;
    regs.flags.sf = 0;
    regs.flags.af = 0;
    if (std.math.isNan(lhs) or std.math.isNan(rhs)) {
        regs.flags.cf = 1;
        regs.flags.pf = 1;
        regs.flags.zf = 1;
    } else {
        regs.flags.cf = @intFromBool(lhs < rhs);
        regs.flags.pf = 0;
        regs.flags.zf = @intFromBool(lhs == rhs);
    }
    _ = unordered;
}

fn exactBinary(kind: SseScalarKind, lhs: f128, rhs: f128) f128 {
    return switch (kind) {
        .add => lhs + rhs,
        .subtract => lhs - rhs,
        .multiply => lhs * rhs,
        .divide => lhs / rhs,
        else => unreachable,
    };
}

fn scalarInvalid(kind: SseScalarKind, lhs: f128, rhs: f128, lhs_nan: bool, rhs_nan: bool) bool {
    if (lhs_nan or rhs_nan) return true;
    return switch (kind) {
        .add => std.math.isInf(lhs) and std.math.isInf(rhs) and ((lhs < 0) != (rhs < 0)),
        .subtract => std.math.isInf(lhs) and std.math.isInf(rhs) and ((lhs < 0) == (rhs < 0)),
        .multiply => (lhs == 0 and std.math.isInf(rhs)) or (rhs == 0 and std.math.isInf(lhs)),
        .divide => (lhs == 0 and rhs == 0) or (std.math.isInf(lhs) and std.math.isInf(rhs)),
        .square_root => lhs < 0,
        else => false,
    };
}

fn comparePredicate(predicate: u3, unordered: bool, lhs: f64, rhs: f64) bool {
    return switch (predicate) {
        0 => !unordered and lhs == rhs,
        1 => !unordered and lhs < rhs,
        2 => !unordered and lhs <= rhs,
        3 => unordered,
        4 => unordered or lhs != rhs,
        5 => unordered or !(lhs < rhs),
        6 => unordered or !(lhs <= rhs),
        7 => !unordered,
    };
}

/// Execute legacy CMPPS/CMPPD/CMPSS/CMPSD (0F C2). The low three immediate
/// bits select the original SSE predicate set; packed forms update each lane,
/// while scalar forms preserve the destination's upper lanes.
pub fn executeComparePacked(regs: *RegisterFile, memory: *Memory, decoded: DecodedInstruction) ExecuteError!void {
    if (decoded.op != .sse_packed or decoded.sse_packed_kind != .compare_float) return error.InvalidInstruction;
    const modrm = decoded.modrm orelse return error.InvalidInstruction;
    const destination = decoded.xmm_register orelse return error.InvalidInstruction;
    const double = decoded.sse_packed_double;
    const scalar = decoded.sse_packed_scalar;
    const lane_bytes: usize = if (double) 8 else 4;
    const lane_count: usize = if (scalar) 1 else if (double) 2 else 4;
    const predicate: u3 = @truncate(decoded.immediate);

    var source = [_]u8{0} ** 16;
    if (modrm.mod == 3) {
        source = regs.fpu.xmm[modrm.rm];
    } else {
        const address = try resolveAddress(decoded, regs);
        if (scalar) {
            const bits = try readMemoryScalar(memory, address, double);
            if (double) {
                std.mem.writeInt(u64, source[0..8], bits, .little);
            } else {
                std.mem.writeInt(u32, source[0..4], @truncate(bits), .little);
            }
        } else {
            const second = std.math.add(u32, address, 8) catch return error.InvalidAddress;
            if (!highway.validateRange(memory.base, memory.data.len, address, .bits64, .read, true).allowed() or
                !highway.validateRange(memory.base, memory.data.len, second, .bits64, .read, true).allowed())
                return error.UnmappedMemory;
            std.mem.writeInt(u32, source[0..4], memory.read32(address), .little);
            std.mem.writeInt(u32, source[4..8], memory.read32(address + 4), .little);
            std.mem.writeInt(u32, source[8..12], memory.read32(second), .little);
            std.mem.writeInt(u32, source[12..16], memory.read32(second + 4), .little);
        }
    }

    const daz = (regs.fpu.mxcsr & (1 << 6)) != 0;
    var result = regs.fpu.xmm[destination];
    var exceptions: u32 = 0;
    const predicate_signals_qnan = predicate == 1 or predicate == 2 or predicate == 5 or predicate == 6;
    for (0..lane_count) |lane| {
        const offset = lane * lane_bytes;
        var lhs_bits: u64 = if (double)
            std.mem.readInt(u64, regs.fpu.xmm[destination][offset..][0..8], .little)
        else
            std.mem.readInt(u32, regs.fpu.xmm[destination][offset..][0..4], .little);
        var rhs_bits: u64 = if (double)
            std.mem.readInt(u64, source[offset..][0..8], .little)
        else
            std.mem.readInt(u32, source[offset..][0..4], .little);

        const lhs_denormal = if (double) isSubnormal64(lhs_bits) else isSubnormal32(@truncate(lhs_bits));
        const rhs_denormal = if (double) isSubnormal64(rhs_bits) else isSubnormal32(@truncate(rhs_bits));
        if (!daz and (lhs_denormal or rhs_denormal)) exceptions |= mxcsr_denormal;
        if (daz) {
            if (lhs_denormal) lhs_bits &= if (double) 0x8000_0000_0000_0000 else 0x8000_0000;
            if (rhs_denormal) rhs_bits &= if (double) 0x8000_0000_0000_0000 else 0x8000_0000;
        }

        const lhs_nan = if (double) isNan64(lhs_bits) else isNan32(@truncate(lhs_bits));
        const rhs_nan = if (double) isNan64(rhs_bits) else isNan32(@truncate(rhs_bits));
        const lhs_snan = if (double) isSignalingNan64(lhs_bits) else isSignalingNan32(@truncate(lhs_bits));
        const rhs_snan = if (double) isSignalingNan64(rhs_bits) else isSignalingNan32(@truncate(rhs_bits));
        if (lhs_snan or rhs_snan or (predicate_signals_qnan and (lhs_nan or rhs_nan))) exceptions |= mxcsr_invalid;

        const lhs_value: f64 = if (double)
            @as(f64, @bitCast(lhs_bits))
        else
            @as(f64, @floatCast(@as(f32, @bitCast(@as(u32, @truncate(lhs_bits))))));
        const rhs_value: f64 = if (double)
            @as(f64, @bitCast(rhs_bits))
        else
            @as(f64, @floatCast(@as(f32, @bitCast(@as(u32, @truncate(rhs_bits))))));
        const unordered = lhs_nan or rhs_nan;
        const matched = comparePredicate(predicate, unordered, lhs_value, rhs_value);
        if (double) {
            std.mem.writeInt(u64, result[offset..][0..8], if (matched) std.math.maxInt(u64) else 0, .little);
        } else {
            std.mem.writeInt(u32, result[offset..][0..4], if (matched) std.math.maxInt(u32) else 0, .little);
        }
    }
    try raiseMxcsr(regs, exceptions);
    regs.fpu.xmm[destination] = result;
}

fn executePackedFloatConversion(regs: *RegisterFile, memory: *Memory, decoded: DecodedInstruction, kind: SseScalarKind) ExecuteError!void {
    const destination = decoded.xmm_register orelse return error.InvalidInstruction;
    const source_length: usize = if (kind == .convert_pd_to_ps) 16 else 8;
    const source = try readPackedConversionSource(decoded, regs, memory, source_length);
    var result = [_]u8{0} ** 16;
    var exceptions: u32 = 0;
    const daz = (regs.fpu.mxcsr & (1 << 6)) != 0;

    if (kind == .convert_pd_to_ps) {
        for (0..2) |lane| {
            const source_bits = std.mem.readInt(u64, source[lane * 8 ..][0..8], .little);
            const subnormal = isSubnormal64(source_bits);
            if (subnormal and !daz) exceptions |= mxcsr_denormal;
            const input: f64 = if (subnormal and daz)
                (if (source_bits >> 63 == 0) 0.0 else -0.0)
            else
                @bitCast(source_bits);
            if (isSignalingNan64(source_bits)) exceptions |= mxcsr_invalid;
            const exact: f128 = @floatCast(input);
            const converted = roundF32(exact, mxcsrRoundingMode(regs));
            if (std.math.isFinite(input) and !std.math.isFinite(converted)) exceptions |= mxcsr_overflow | mxcsr_precision;
            if (std.math.isFinite(input) and @as(f64, converted) != input) exceptions |= mxcsr_precision;
            if (input != 0 and std.math.isFinite(input) and
                (@abs(converted) < std.math.floatMin(f32) or converted == 0) and @as(f64, converted) != input)
            {
                exceptions |= mxcsr_underflow;
            }
            std.mem.writeInt(u32, result[lane * 4 ..][0..4], @bitCast(converted), .little);
        }
    } else if (kind == .convert_ps_to_pd) {
        for (0..2) |lane| {
            const source_bits = std.mem.readInt(u32, source[lane * 4 ..][0..4], .little);
            const subnormal = isSubnormal32(source_bits);
            if (subnormal and !daz) exceptions |= mxcsr_denormal;
            const input: f32 = if (subnormal and daz)
                (if (source_bits >> 31 == 0) 0.0 else -0.0)
            else
                @bitCast(source_bits);
            if (isSignalingNan32(source_bits)) exceptions |= mxcsr_invalid;
            const converted: f64 = input;
            std.mem.writeInt(u64, result[lane * 8 ..][0..8], @bitCast(converted), .little);
        }
    } else {
        return error.InvalidInstruction;
    }

    try raiseMxcsr(regs, exceptions);
    regs.fpu.xmm[destination] = result;
}

pub fn execute(regs: *RegisterFile, memory: *Memory, decoded: DecodedInstruction) ExecuteError!void {
    if (decoded.op != .sse_scalar) return error.InvalidInstruction;
    const kind = decoded.sse_scalar_kind orelse return error.InvalidInstruction;
    const modrm = decoded.modrm orelse return error.InvalidInstruction;

    if (kind == .convert_pd_to_ps or kind == .convert_ps_to_pd)
        return executePackedFloatConversion(regs, memory, decoded, kind);

    if (!decoded.repeated and (kind == .convert_i32_to_float or kind == .convert_float_to_i32 or kind == .truncate_float_to_i32))
        return executePackedMmxConversion(regs, memory, decoded, kind, modrm);

    if (kind == .convert_i32_to_float) {
        const source = try sourceI32(decoded, regs, memory);
        const destination = decoded.xmm_register orelse return error.InvalidInstruction;
        const double = decoded.sse_scalar_double;
        if (double) {
            const exact: f128 = @floatFromInt(source);
            const converted = roundF64(exact, mxcsrRoundingMode(regs));
            try raiseMxcsr(regs, if (@as(f128, converted) != exact) mxcsr_precision else 0);
            writeXmmLow(regs, destination, 64, @bitCast(converted));
        } else {
            const exact: f128 = @floatFromInt(source);
            const converted = roundF32(exact, mxcsrRoundingMode(regs));
            try raiseMxcsr(regs, if (@as(f128, converted) != exact) mxcsr_precision else 0);
            writeXmmLow(regs, destination, 32, @as(u32, @bitCast(converted)));
        }
        return;
    }

    if (kind == .convert_float_to_i32 or kind == .truncate_float_to_i32) {
        const double = decoded.sse_scalar_double;
        const source_bits = try sourceFloatBits(decoded, regs, memory, double);
        const source = if (double) @as(f64, @bitCast(source_bits)) else @as(f64, @floatCast(@as(f32, @bitCast(@as(u32, @truncate(source_bits))))));
        const mode: u2 = if (kind == .truncate_float_to_i32) 3 else mxcsrRoundingMode(regs);
        const converted = floatToI32(source, mode);
        if (converted) |integer| {
            if (@as(f64, @floatFromInt(integer)) != source) try raiseMxcsr(regs, mxcsr_precision);
        } else {
            try raiseMxcsr(regs, mxcsr_invalid);
        }
        const destination = decoded.register orelse return error.InvalidInstruction;
        regs.set(destination, @bitCast(converted orelse std.math.minInt(i32)));
        return;
    }

    const source_double = switch (kind) {
        .convert_ss_to_sd => false,
        .convert_sd_to_ss => true,
        else => decoded.sse_scalar_double,
    };
    const source_bits = try sourceFloatBits(decoded, regs, memory, source_double);
    const destination = decoded.xmm_register orelse return error.InvalidInstruction;
    const destination_double = switch (kind) {
        .convert_ss_to_sd => true,
        .convert_sd_to_ss => false,
        else => decoded.sse_scalar_double,
    };

    if (kind == .compare_ordered or kind == .compare_unordered) {
        const lhs_bits = readXmmLow(regs, modrm.reg, if (destination_double) 64 else 32);
        const lhs_nan = if (destination_double) isNan64(lhs_bits) else isNan32(@truncate(lhs_bits));
        const rhs_nan = if (source_double) isNan64(source_bits) else isNan32(@truncate(source_bits));
        const lhs_snan = if (destination_double) isSignalingNan64(lhs_bits) else isSignalingNan32(@truncate(lhs_bits));
        const rhs_snan = if (source_double) isSignalingNan64(source_bits) else isSignalingNan32(@truncate(source_bits));
        const signals_invalid = if (kind == .compare_ordered) lhs_nan or rhs_nan else lhs_snan or rhs_snan;
        if (signals_invalid) try raiseMxcsr(regs, mxcsr_invalid);
        const lhs = if (destination_double) @as(f64, @bitCast(lhs_bits)) else @as(f64, @floatCast(@as(f32, @bitCast(@as(u32, @truncate(lhs_bits))))));
        const rhs = if (source_double) @as(f64, @bitCast(source_bits)) else @as(f64, @floatCast(@as(f32, @bitCast(@as(u32, @truncate(source_bits))))));
        compareFlags(regs, lhs, rhs, kind == .compare_unordered);
        return;
    }

    if (kind == .convert_ss_to_sd) {
        const source = @as(f32, @bitCast(@as(u32, @truncate(source_bits))));
        const converted: f64 = source;
        writeXmmLow(regs, destination, 64, @bitCast(converted));
        return;
    }
    if (kind == .convert_sd_to_ss) {
        const source: f64 = @bitCast(source_bits);
        const converted: f32 = @floatCast(source);
        var exceptions: u32 = 0;
        if (std.math.isFinite(source) and !std.math.isFinite(converted)) exceptions |= mxcsr_overflow | mxcsr_precision;
        if (std.math.isFinite(source) and @as(f64, converted) != source) exceptions |= mxcsr_precision;
        if (source != 0 and std.math.isFinite(source) and (@abs(converted) < std.math.floatMin(f32) or converted == 0) and @as(f64, converted) != source)
            exceptions |= mxcsr_underflow;
        try raiseMxcsr(regs, exceptions);
        writeXmmLow(regs, destination, 32, @as(u32, @bitCast(converted)));
        return;
    }

    const lhs_bits = readXmmLow(regs, destination, if (destination_double) 64 else 32);
    const lhs_nan = if (destination_double) isNan64(lhs_bits) else isNan32(@truncate(lhs_bits));
    const rhs_nan = if (source_double) isNan64(source_bits) else isNan32(@truncate(source_bits));
    const lhs = if (destination_double) @as(f128, @floatCast(@as(f64, @bitCast(lhs_bits)))) else @as(f128, @floatCast(@as(f32, @bitCast(@as(u32, @truncate(lhs_bits))))));
    const rhs = if (source_double) @as(f128, @floatCast(@as(f64, @bitCast(source_bits)))) else @as(f128, @floatCast(@as(f32, @bitCast(@as(u32, @truncate(source_bits))))));

    if (kind == .minimum or kind == .maximum) {
        if (isSignalingNan32(@truncate(lhs_bits)) and !destination_double or isSignalingNan64(lhs_bits) and destination_double or
            isSignalingNan32(@truncate(source_bits)) and !source_double or isSignalingNan64(source_bits) and source_double)
        {
            try raiseMxcsr(regs, mxcsr_invalid);
        }
        const use_source = lhs_nan or rhs_nan or lhs == rhs or (kind == .minimum and lhs > rhs) or (kind == .maximum and lhs < rhs);
        const result_bits = if (use_source) source_bits else lhs_bits;
        writeXmmLow(regs, destination, if (destination_double) 64 else 32, result_bits);
        return;
    }

    var exceptions: u32 = 0;
    const lhs_snan = if (destination_double) isSignalingNan64(lhs_bits) else isSignalingNan32(@truncate(lhs_bits));
    const rhs_snan = if (source_double) isSignalingNan64(source_bits) else isSignalingNan32(@truncate(source_bits));
    if (scalarInvalid(kind, lhs, rhs, lhs_snan, rhs_snan)) exceptions |= mxcsr_invalid;
    if (kind == .divide and rhs == 0 and lhs != 0 and !lhs_nan) exceptions |= mxcsr_divide_zero;

    var exact: f128 = undefined;
    switch (kind) {
        .add, .subtract, .multiply, .divide => exact = exactBinary(kind, lhs, rhs),
        .square_root => {
            if (lhs < 0) {
                exact = std.math.nan(f128);
            } else {
                exact = @sqrt(lhs);
            }
        },
        .reciprocal => exact = 1.0 / lhs,
        .reciprocal_square_root => exact = 1.0 / @sqrt(lhs),
        else => return error.InvalidInstruction,
    }

    var result_bits: u64 = undefined;
    if (destination_double) {
        const rounded = roundF64(exact, mxcsrRoundingMode(regs));
        if (@as(f128, rounded) != exact and std.math.isFinite(exact)) exceptions |= mxcsr_precision;
        if (std.math.isFinite(exact) and std.math.isInf(rounded)) exceptions |= mxcsr_overflow | mxcsr_precision;
        if (exact != 0 and std.math.isFinite(exact) and (@abs(rounded) < std.math.floatMin(f64) or rounded == 0) and @as(f128, rounded) != exact)
            exceptions |= mxcsr_underflow;
        result_bits = @bitCast(rounded);
    } else {
        const rounded = roundF32(exact, mxcsrRoundingMode(regs));
        if (@as(f128, rounded) != exact and std.math.isFinite(exact)) exceptions |= mxcsr_precision;
        if (std.math.isFinite(exact) and std.math.isInf(rounded)) exceptions |= mxcsr_overflow | mxcsr_precision;
        if (exact != 0 and std.math.isFinite(exact) and (@abs(rounded) < std.math.floatMin(f32) or rounded == 0) and @as(f128, rounded) != exact)
            exceptions |= mxcsr_underflow;
        result_bits = @as(u32, @bitCast(rounded));
    }
    try raiseMxcsr(regs, exceptions);
    writeXmmLow(regs, destination, if (destination_double) 64 else 32, result_bits);
}

fn executePackedMmxConversion(
    regs: *RegisterFile,
    memory: *Memory,
    decoded: DecodedInstruction,
    kind: SseScalarKind,
    modrm: ModRm,
) ExecuteError!void {
    const destination = decoded.xmm_register orelse return error.InvalidInstruction;
    const double = decoded.sse_scalar_double;
    var exceptions: u32 = 0;

    if (kind == .convert_i32_to_float) {
        const source: u64 = if (modrm.mod == 3)
            regs.fpu.mmx[modrm.rm]
        else
            try readMemoryScalar(memory, try resolveAddress(decoded, regs), true);
        var result = regs.fpu.xmm[destination];
        for (0..2) |lane| {
            const integer: i32 = @bitCast(@as(u32, @truncate(source >> @as(u6, @intCast(lane * 32)))));
            if (double) {
                const converted: f64 = @floatFromInt(integer);
                std.mem.writeInt(u64, result[lane * 8 ..][0..8], @bitCast(converted), .little);
            } else {
                const exact: f128 = @floatFromInt(integer);
                const converted = roundF32(exact, mxcsrRoundingMode(regs));
                if (@as(f128, converted) != exact) exceptions |= mxcsr_precision;
                std.mem.writeInt(u32, result[lane * 4 ..][0..4], @bitCast(converted), .little);
            }
        }
        try raiseMxcsr(regs, exceptions);
        regs.fpu.xmm[destination] = result;
        return;
    }

    const source_length: usize = if (double) 16 else 8;
    const source = try readPackedConversionSource(decoded, regs, memory, source_length);
    const mode: u2 = if (kind == .truncate_float_to_i32) 3 else mxcsrRoundingMode(regs);
    const daz = (regs.fpu.mxcsr & (1 << 6)) != 0;
    var result: u64 = 0;
    for (0..2) |lane| {
        const bits: u64 = if (double)
            std.mem.readInt(u64, source[lane * 8 ..][0..8], .little)
        else
            std.mem.readInt(u32, source[lane * 4 ..][0..4], .little);
        const subnormal = if (double) isSubnormal64(bits) else isSubnormal32(@truncate(bits));
        if (subnormal and !daz) exceptions |= mxcsr_denormal;
        const value: f64 = if (subnormal and daz) blk: {
            const sign_bit: u64 = if (double) 1 << 63 else 1 << 31;
            break :blk if (bits & sign_bit == 0) 0.0 else -0.0;
        } else if (double) @as(f64, @bitCast(bits)) else @as(f64, @floatCast(@as(f32, @bitCast(@as(u32, @truncate(bits))))));
        const converted = floatToI32(value, mode);
        const integer: i32 = if (converted) |valid| blk: {
            if (@as(f64, @floatFromInt(valid)) != value) exceptions |= mxcsr_precision;
            break :blk valid;
        } else blk: {
            exceptions |= mxcsr_invalid;
            break :blk std.math.minInt(i32);
        };
        result |= @as(u64, @as(u32, @bitCast(integer))) << @as(u6, @intCast(lane * 32));
    }
    try raiseMxcsr(regs, exceptions);
    regs.fpu.mmx[destination] = result;
    regs.fpu.mmx_active = true;
    regs.fpu.x87_top = 0;
    regs.fpu.tag = 0;
    regs.fpu.status &= ~@as(u16, 0x3800);
}

/// Execute the packed add/subtract/multiply/min/max subset through the same
/// MXCSR rounding and exception path used by scalar SSE. Every source lane is
/// read before any destination lane is committed, so memory faults and
/// unmasked floating-point exceptions leave the destination vector unchanged.
pub fn executePacked(regs: *RegisterFile, memory: *Memory, decoded: DecodedInstruction) ExecuteError!void {
    if (decoded.op != .sse_packed) return error.InvalidInstruction;
    const kind = decoded.sse_packed_kind orelse return error.InvalidInstruction;
    if (isPackedConversion(kind)) return executePackedConversion(regs, memory, decoded, kind);
    const modrm = decoded.modrm orelse return error.InvalidInstruction;
    const destination = decoded.xmm_register orelse return error.InvalidInstruction;
    const double = decoded.sse_packed_double;
    const lane_bytes: usize = if (double) 8 else 4;
    const lane_count: usize = if (double) 2 else 4;
    const horizontal = kind == .horizontal_add_float;
    const horizontal_half = lane_count / 2;

    var source_bits = [_]u8{0} ** 16;
    if (modrm.mod == 3) {
        source_bits = regs.fpu.xmm[modrm.rm];
    } else {
        const address = try resolveAddress(decoded, regs);
        const second = std.math.add(u32, address, 8) catch return error.InvalidAddress;
        if (!highway.validateRange(memory.base, memory.data.len, address, .bits64, .read, true).allowed() or
            !highway.validateRange(memory.base, memory.data.len, second, .bits64, .read, true).allowed())
            return error.UnmappedMemory;
        std.mem.writeInt(u32, source_bits[0..4], memory.read32(address), .little);
        std.mem.writeInt(u32, source_bits[4..8], memory.read32(address + 4), .little);
        std.mem.writeInt(u32, source_bits[8..12], memory.read32(second), .little);
        std.mem.writeInt(u32, source_bits[12..16], memory.read32(second + 4), .little);
    }

    const old_destination = regs.fpu.xmm[destination];
    var result = old_destination;
    var exceptions: u32 = 0;
    for (0..lane_count) |lane| {
        const offset = lane * lane_bytes;
        const lhs_vector = if (horizontal and lane >= horizontal_half) source_bits else old_destination;
        const rhs_vector = if (horizontal) lhs_vector else source_bits;
        const lhs_lane = if (horizontal) (lane % horizontal_half) * 2 else lane;
        const rhs_lane = if (horizontal) lhs_lane + 1 else lane;
        const lhs_offset = lhs_lane * lane_bytes;
        const rhs_offset = rhs_lane * lane_bytes;
        const lhs_bits: u64 = if (double)
            std.mem.readInt(u64, lhs_vector[lhs_offset..][0..8], .little)
        else
            std.mem.readInt(u32, lhs_vector[lhs_offset..][0..4], .little);
        const rhs_bits: u64 = if (double)
            std.mem.readInt(u64, rhs_vector[rhs_offset..][0..8], .little)
        else
            std.mem.readInt(u32, rhs_vector[rhs_offset..][0..4], .little);
        const lhs_nan = if (double) isNan64(lhs_bits) else isNan32(@truncate(lhs_bits));
        const rhs_nan = if (double) isNan64(rhs_bits) else isNan32(@truncate(rhs_bits));
        const lhs_snan = if (double) isSignalingNan64(lhs_bits) else isSignalingNan32(@truncate(lhs_bits));
        const rhs_snan = if (double) isSignalingNan64(rhs_bits) else isSignalingNan32(@truncate(rhs_bits));
        const lhs: f128 = if (double)
            @floatCast(@as(f64, @bitCast(lhs_bits)))
        else
            @floatCast(@as(f32, @bitCast(@as(u32, @truncate(lhs_bits)))));
        const rhs: f128 = if (double)
            @floatCast(@as(f64, @bitCast(rhs_bits)))
        else
            @floatCast(@as(f32, @bitCast(@as(u32, @truncate(rhs_bits)))));

        const result_bits: u64 = switch (kind) {
            .float_minimum, .float_maximum => blk: {
                if (lhs_snan or rhs_snan) exceptions |= mxcsr_invalid;
                const take_source = lhs_nan or rhs_nan or lhs == rhs or
                    (kind == .float_minimum and lhs > rhs) or
                    (kind == .float_maximum and lhs < rhs);
                break :blk if (take_source) rhs_bits else lhs_bits;
            },
            .float_add, .float_subtract, .float_multiply, .horizontal_add_float => blk: {
                const scalar_kind: SseScalarKind = switch (kind) {
                    .float_add, .horizontal_add_float => .add,
                    .float_subtract => .subtract,
                    .float_multiply => .multiply,
                    else => unreachable,
                };
                if (scalarInvalid(scalar_kind, lhs, rhs, lhs_snan, rhs_snan)) exceptions |= mxcsr_invalid;
                const exact = exactBinary(scalar_kind, lhs, rhs);
                if (double) {
                    const rounded = roundF64(exact, mxcsrRoundingMode(regs));
                    if (@as(f128, rounded) != exact and std.math.isFinite(exact)) exceptions |= mxcsr_precision;
                    if (std.math.isFinite(exact) and std.math.isInf(rounded)) exceptions |= mxcsr_overflow | mxcsr_precision;
                    if (exact != 0 and std.math.isFinite(exact) and (@abs(rounded) < std.math.floatMin(f64) or rounded == 0) and @as(f128, rounded) != exact)
                        exceptions |= mxcsr_underflow;
                    break :blk @bitCast(rounded);
                }
                const rounded = roundF32(exact, mxcsrRoundingMode(regs));
                if (@as(f128, rounded) != exact and std.math.isFinite(exact)) exceptions |= mxcsr_precision;
                if (std.math.isFinite(exact) and std.math.isInf(rounded)) exceptions |= mxcsr_overflow | mxcsr_precision;
                if (exact != 0 and std.math.isFinite(exact) and (@abs(rounded) < std.math.floatMin(f32) or rounded == 0) and @as(f128, rounded) != exact)
                    exceptions |= mxcsr_underflow;
                break :blk @as(u32, @bitCast(rounded));
            },
            else => return error.InvalidInstruction,
        };
        if (double) {
            std.mem.writeInt(u64, result[offset..][0..8], result_bits, .little);
        } else {
            std.mem.writeInt(u32, result[offset..][0..4], @truncate(result_bits), .little);
        }
    }
    try raiseMxcsr(regs, exceptions);
    regs.fpu.xmm[destination] = result;
}

fn isPackedConversion(kind: raw_decode.SsePackedKind) bool {
    return switch (kind) {
        .convert_i32x4_to_f32x4,
        .convert_f32x4_to_i32x4,
        .truncate_f32x4_to_i32x4,
        .convert_i32x2_to_f64x2,
        .convert_f64x2_to_i32x2,
        .truncate_f64x2_to_i32x2,
        => true,
        else => false,
    };
}

fn readPackedConversionSource(
    decoded: DecodedInstruction,
    regs: *const RegisterFile,
    memory: *const Memory,
    length: usize,
) ExecuteError![16]u8 {
    const modrm = decoded.modrm orelse return error.InvalidInstruction;
    if (modrm.mod == 3) return regs.fpu.xmm[modrm.rm];

    const address = try resolveAddress(decoded, regs);
    if (!highway.validateRange(memory.base, memory.data.len, address, .bits64, .read, true).allowed())
        return error.UnmappedMemory;
    if (length == 16) {
        const high_address = std.math.add(u32, address, 8) catch return error.InvalidAddress;
        if (!highway.validateRange(memory.base, memory.data.len, high_address, .bits64, .read, true).allowed())
            return error.UnmappedMemory;
    }

    var result = [_]u8{0} ** 16;
    std.mem.writeInt(u32, result[0..4], memory.read32(address), .little);
    std.mem.writeInt(u32, result[4..8], memory.read32(address + 4), .little);
    if (length == 16) {
        std.mem.writeInt(u32, result[8..12], memory.read32(address + 8), .little);
        std.mem.writeInt(u32, result[12..16], memory.read32(address + 12), .little);
    }
    return result;
}

fn executePackedConversion(
    regs: *RegisterFile,
    memory: *Memory,
    decoded: DecodedInstruction,
    kind: raw_decode.SsePackedKind,
) ExecuteError!void {
    const destination = decoded.xmm_register orelse return error.InvalidInstruction;
    const source_length: usize = switch (kind) {
        .convert_i32x2_to_f64x2 => 8,
        .convert_i32x4_to_f32x4, .convert_f32x4_to_i32x4, .truncate_f32x4_to_i32x4, .convert_f64x2_to_i32x2, .truncate_f64x2_to_i32x2 => 16,
        else => return error.InvalidInstruction,
    };
    const source = try readPackedConversionSource(decoded, regs, memory, source_length);
    var result = [_]u8{0} ** 16;
    var exceptions: u32 = 0;

    switch (kind) {
        .convert_i32x4_to_f32x4 => for (0..4) |lane| {
            const offset = lane * 4;
            const integer: i32 = @bitCast(std.mem.readInt(u32, source[offset..][0..4], .little));
            const exact: f128 = @floatFromInt(integer);
            const converted = roundF32(exact, mxcsrRoundingMode(regs));
            if (@as(f128, converted) != exact) exceptions |= mxcsr_precision;
            std.mem.writeInt(u32, result[offset..][0..4], @bitCast(converted), .little);
        },
        .convert_i32x2_to_f64x2 => for (0..2) |lane| {
            const offset = lane * 4;
            const integer: i32 = @bitCast(std.mem.readInt(u32, source[offset..][0..4], .little));
            const converted: f64 = @floatFromInt(integer);
            std.mem.writeInt(u64, result[lane * 8 ..][0..8], @bitCast(converted), .little);
        },
        .convert_f32x4_to_i32x4, .truncate_f32x4_to_i32x4 => {
            const mode: u2 = if (kind == .truncate_f32x4_to_i32x4) 3 else mxcsrRoundingMode(regs);
            const daz = (regs.fpu.mxcsr & (1 << 6)) != 0;
            for (0..4) |lane| {
                const offset = lane * 4;
                const bits = std.mem.readInt(u32, source[offset..][0..4], .little);
                const subnormal = isSubnormal32(bits);
                if (subnormal and !daz) exceptions |= mxcsr_denormal;
                const value = if (subnormal and daz)
                    @as(f64, if (bits >> 31 == 0) 0.0 else -0.0)
                else
                    @as(f64, @floatCast(@as(f32, @bitCast(bits))));
                const converted = floatToI32(value, mode);
                if (converted) |integer| {
                    if (@as(f64, @floatFromInt(integer)) != value) exceptions |= mxcsr_precision;
                    std.mem.writeInt(u32, result[offset..][0..4], @bitCast(integer), .little);
                } else {
                    exceptions |= mxcsr_invalid;
                    std.mem.writeInt(u32, result[offset..][0..4], 0x8000_0000, .little);
                }
            }
        },
        .convert_f64x2_to_i32x2, .truncate_f64x2_to_i32x2 => {
            const mode: u2 = if (kind == .truncate_f64x2_to_i32x2) 3 else mxcsrRoundingMode(regs);
            const daz = (regs.fpu.mxcsr & (1 << 6)) != 0;
            for (0..2) |lane| {
                const offset = lane * 8;
                const bits = std.mem.readInt(u64, source[offset..][0..8], .little);
                const subnormal = isSubnormal64(bits);
                if (subnormal and !daz) exceptions |= mxcsr_denormal;
                const value = if (subnormal and daz)
                    @as(f64, if (bits >> 63 == 0) 0.0 else -0.0)
                else
                    @as(f64, @bitCast(bits));
                const converted = floatToI32(value, mode);
                if (converted) |integer| {
                    if (@as(f64, @floatFromInt(integer)) != value) exceptions |= mxcsr_precision;
                    std.mem.writeInt(u32, result[lane * 4 ..][0..4], @bitCast(integer), .little);
                } else {
                    exceptions |= mxcsr_invalid;
                    std.mem.writeInt(u32, result[lane * 4 ..][0..4], 0x8000_0000, .little);
                }
            }
        },
        else => return error.InvalidInstruction,
    }

    try raiseMxcsr(regs, exceptions);
    regs.fpu.xmm[destination] = result;
}

test "scalar SSE arithmetic and comparisons preserve architectural lanes and flags" {
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&bytes);
    memory.base = 0x1000;
    regs.fpu.xmm[0] = .{ 0, 0, 128, 63, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0, 0xAA, 0xBB };
    regs.fpu.xmm[1] = .{ 0, 0, 0, 64, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3 };
    const addss = try decoder.decodeInstruction(0x2000, &.{ 0xF3, 0x0F, 0x58, 0xC1 });
    try std.testing.expectEqual(decoder.DecodeStatus.executable, addss.status);
    try execute(&regs, &memory, addss);
    try std.testing.expectEqual(@as(f32, 3.0), @as(f32, @bitCast(std.mem.readInt(u32, regs.fpu.xmm[0][0..4], .little))));
    try std.testing.expectEqualSlices(u8, &.{ 9, 8, 7, 6, 5, 4, 3, 2, 1, 0, 0xAA, 0xBB }, regs.fpu.xmm[0][4..16]);

    @memcpy(regs.fpu.xmm[0][0..4], regs.fpu.xmm[1][0..4]);
    regs.flags.of = 1;
    regs.flags.sf = 1;
    regs.flags.af = 1;
    const ucomiss = try decoder.decodeInstruction(0x2004, &.{ 0x0F, 0x2E, 0xC1 });
    try execute(&regs, &memory, ucomiss);
    try std.testing.expectEqual(@as(u1, 1), regs.flags.zf);
    try std.testing.expectEqual(@as(u1, 0), regs.flags.cf);
    try std.testing.expectEqual(@as(u1, 0), regs.flags.pf);
    try std.testing.expectEqual(@as(u1, 0), regs.flags.of);
    try std.testing.expectEqual(@as(u1, 0), regs.flags.sf);
    try std.testing.expectEqual(@as(u1, 0), regs.flags.af);
}

test "scalar SSE conversions honor truncation and MXCSR rounding" {
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&bytes);
    memory.base = 0x1000;
    regs.eax = 0xFFFF_FFFD;
    const cvtsi2ss = try decoder.decodeInstruction(0x3000, &.{ 0xF3, 0x0F, 0x2A, 0xC0 });
    try execute(&regs, &memory, cvtsi2ss);
    try std.testing.expectEqual(@as(f32, -3.0), @as(f32, @bitCast(std.mem.readInt(u32, regs.fpu.xmm[0][0..4], .little))));

    regs.fpu.xmm[1] = .{ 0, 0, 168, 64 } ++ ([_]u8{0} ** 12); // 5.25f
    regs.fpu.mxcsr = 0x1F80 | 0x4000; // round toward +infinity
    const cvtss2si = try decoder.decodeInstruction(0x3004, &.{ 0xF3, 0x0F, 0x2D, 0xC1 });
    try execute(&regs, &memory, cvtss2si);
    try std.testing.expectEqual(@as(u32, 6), regs.eax);

    regs.fpu.xmm[1] = .{ 0, 0, 248, 64 } ++ ([_]u8{0} ** 12); // 7.75f
    const cvttss2si = try decoder.decodeInstruction(0x3008, &.{ 0xF3, 0x0F, 0x2C, 0xC1 });
    try execute(&regs, &memory, cvttss2si);
    try std.testing.expectEqual(@as(u32, 7), regs.eax);
}

test "MMX packed integer-float conversions preserve vector lanes and MMX state" {
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&bytes);
    memory.base = 0x1000;
    regs.fpu.mxcsr = 0x1F80;
    regs.fpu.xmm[0] = [_]u8{0xA5} ** 16;
    regs.fpu.mmx[1] = 0xFFFF_FFFF_0100_0001; // signed dwords: 16,777,217 and -1

    const cvtpi2ps = try decoder.decodeInstruction(0x3100, &.{ 0x0F, 0x2A, 0xC1 });
    try std.testing.expectEqual(decoder.DecodeStatus.executable, cvtpi2ps.status);
    try std.testing.expectEqualStrings("cvtpi2ps xmm0, mm1", cvtpi2ps.textSlice());
    try execute(&regs, &memory, cvtpi2ps);
    try std.testing.expectEqual(@as(u32, 0x4B80_0000), std.mem.readInt(u32, regs.fpu.xmm[0][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0xBF80_0000), std.mem.readInt(u32, regs.fpu.xmm[0][4..8], .little));
    try std.testing.expectEqual([_]u8{0xA5} ** 8, regs.fpu.xmm[0][8..16].*);
    try std.testing.expect((regs.fpu.mxcsr & (1 << 5)) != 0);

    regs.fpu.xmm[0] = [_]u8{0} ** 16;
    const cvtpi2pd = try decoder.decodeInstruction(0x3103, &.{ 0x66, 0x0F, 0x2A, 0xC1 });
    try std.testing.expectEqual(decoder.DecodeStatus.executable, cvtpi2pd.status);
    try std.testing.expectEqualStrings("cvtpi2pd xmm0, mm1", cvtpi2pd.textSlice());
    try execute(&regs, &memory, cvtpi2pd);
    try std.testing.expectEqual(@as(f64, 16_777_217.0), @as(f64, @bitCast(std.mem.readInt(u64, regs.fpu.xmm[0][0..8], .little))));
    try std.testing.expectEqual(@as(f64, -1.0), @as(f64, @bitCast(std.mem.readInt(u64, regs.fpu.xmm[0][8..16], .little))));

    // CVTPS2PI rounds two XMM floats into one MMX destination and enters MMX state.
    regs.fpu.xmm[1] = [_]u8{0} ** 16;
    std.mem.writeInt(u32, regs.fpu.xmm[1][0..4], @bitCast(@as(f32, 2.5)), .little);
    std.mem.writeInt(u32, regs.fpu.xmm[1][4..8], @bitCast(@as(f32, -2.5)), .little);
    const cvtps2pi = try decoder.decodeInstruction(0x3107, &.{ 0x0F, 0x2D, 0xC1 });
    try std.testing.expectEqual(decoder.DecodeStatus.executable, cvtps2pi.status);
    try std.testing.expectEqualStrings("cvtps2pi mm0, xmm1", cvtps2pi.textSlice());
    try execute(&regs, &memory, cvtps2pi);
    try std.testing.expectEqual(@as(u64, 0xFFFF_FFFE_0000_0002), regs.fpu.mmx[0]);
    try std.testing.expect(regs.fpu.mmx_active);

    // CVTT ignores the MXCSR rounding direction and truncates toward zero.
    regs.fpu.mxcsr = 0x5F80;
    std.mem.writeInt(u32, regs.fpu.xmm[1][0..4], @bitCast(@as(f32, 2.75)), .little);
    std.mem.writeInt(u32, regs.fpu.xmm[1][4..8], @bitCast(@as(f32, -2.75)), .little);
    const cvttps2pi = try decoder.decodeInstruction(0x310A, &.{ 0x0F, 0x2C, 0xC1 });
    try std.testing.expectEqual(decoder.DecodeStatus.executable, cvttps2pi.status);
    try execute(&regs, &memory, cvttps2pi);
    try std.testing.expectEqual(@as(u64, 0xFFFF_FFFE_0000_0002), regs.fpu.mmx[0]);

    // The 66-prefixed double forms consume two 64-bit XMM lanes.
    std.mem.writeInt(u64, regs.fpu.xmm[1][0..8], @bitCast(@as(f64, 1.5)), .little);
    std.mem.writeInt(u64, regs.fpu.xmm[1][8..16], @bitCast(@as(f64, -2.5)), .little);
    const cvtpd2pi = try decoder.decodeInstruction(0x310E, &.{ 0x66, 0x0F, 0x2D, 0xC1 });
    try std.testing.expectEqual(decoder.DecodeStatus.executable, cvtpd2pi.status);
    try execute(&regs, &memory, cvtpd2pi);
    try std.testing.expectEqual(@as(u64, 0xFFFF_FFFE_0000_0002), regs.fpu.mmx[0]);

    const cvttpd2pi = try decoder.decodeInstruction(0x3112, &.{ 0x66, 0x0F, 0x2C, 0xC1 });
    try std.testing.expectEqual(decoder.DecodeStatus.executable, cvttpd2pi.status);
    try execute(&regs, &memory, cvttpd2pi);
    try std.testing.expectEqual(@as(u64, 0xFFFF_FFFE_0000_0001), regs.fpu.mmx[0]);

    // A memory source at the end of the guest region confirms CVTPS2PI reads m64.
    memory.write32(0x1038, @bitCast(@as(f32, 3.25)));
    memory.write32(0x103C, @bitCast(@as(f32, -4.75)));
    const cvtps2pi_mem = try decoder.decodeInstruction(0x3116, &.{ 0x0F, 0x2D, 0x05, 0x38, 0x10, 0x00, 0x00 });
    try execute(&regs, &memory, cvtps2pi_mem);
    try std.testing.expectEqual(@as(u64, 0xFFFF_FFFB_0000_0003), regs.fpu.mmx[0]);

    // Unmasked invalid conversion sets MXCSR but does not partially replace MMX.
    regs.fpu.mxcsr = 0x1F00;
    regs.fpu.xmm[1] = [_]u8{0} ** 16;
    std.mem.writeInt(u32, regs.fpu.xmm[1][0..4], 0x7FC0_0001, .little);
    regs.fpu.mmx[0] = 0x1234_5678_9ABC_DEF0;
    try std.testing.expectError(error.UnmaskedSseException, execute(&regs, &memory, cvtps2pi));
    try std.testing.expectEqual(@as(u64, 0x1234_5678_9ABC_DEF0), regs.fpu.mmx[0]);
    try std.testing.expect((regs.fpu.mxcsr & 1) != 0);

    const invalid_mixed_prefix = try decoder.decodeInstruction(0x311B, &.{ 0x66, 0xF3, 0x0F, 0x2A, 0xC1 });
    try std.testing.expectEqual(decoder.DecodeStatus.recognized_unimplemented, invalid_mixed_prefix.status);
}

test "scalar SSE unordered compare reports masked COMISS invalid" {
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&bytes);
    memory.base = 0x1000;
    regs.fpu.xmm[0] = .{ 1, 0, 192, 127 } ++ ([_]u8{0} ** 12); // quiet NaN
    regs.fpu.xmm[1] = .{ 0, 0, 128, 63 } ++ ([_]u8{0} ** 12);
    const ucomiss = try decoder.decodeInstruction(0x4000, &.{ 0x0F, 0x2E, 0xC1 });
    try execute(&regs, &memory, ucomiss);
    try std.testing.expectEqual(@as(u32, 0), regs.fpu.mxcsr & mxcsr_invalid);
    try std.testing.expectEqual(@as(u1, 1), regs.flags.cf);
    try std.testing.expectEqual(@as(u1, 1), regs.flags.pf);
    try std.testing.expectEqual(@as(u1, 1), regs.flags.zf);

    const comiss = try decoder.decodeInstruction(0x4003, &.{ 0x0F, 0x2F, 0xC1 });
    try execute(&regs, &memory, comiss);
    try std.testing.expectEqual(mxcsr_invalid, regs.fpu.mxcsr & mxcsr_invalid);
}

test "packed SSE add subtract multiply min and max use XMM lane widths and MXCSR" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&bytes);
    memory.base = 0x1000;

    const left = [_]f32{ 1.0, -2.5, 3.0, 4.25 };
    const right = [_]f32{ 5.0, 0.5, -7.0, 0.75 };
    for (left, 0..) |value, lane| std.mem.writeInt(u32, regs.fpu.xmm[0][lane * 4 ..][0..4], @bitCast(value), .little);
    for (right, 0..) |value, lane| std.mem.writeInt(u32, regs.fpu.xmm[1][lane * 4 ..][0..4], @bitCast(value), .little);

    const addps = try decoder.decodeInstruction(0x5000, &.{ 0x0F, 0x58, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, addps.status);
    try testing.expectEqual(decoder.SsePackedKind.float_add, addps.sse_packed_kind.?);
    try executePacked(&regs, &memory, addps);
    const add_expected = [_]f32{ 6.0, -2.0, -4.0, 5.0 };
    for (add_expected, 0..) |value, lane| try testing.expectEqual(value, @as(f32, @bitCast(std.mem.readInt(u32, regs.fpu.xmm[0][lane * 4 ..][0..4], .little))));

    const mulps = try decoder.decodeInstruction(0x5003, &.{ 0x0F, 0x59, 0xC1 });
    try executePacked(&regs, &memory, mulps);
    const mul_expected = [_]f32{ 30.0, -1.0, 28.0, 3.75 };
    for (mul_expected, 0..) |value, lane| try testing.expectEqual(value, @as(f32, @bitCast(std.mem.readInt(u32, regs.fpu.xmm[0][lane * 4 ..][0..4], .little))));

    regs.fpu.xmm[0] = [_]u8{0} ** 16;
    regs.fpu.xmm[1] = [_]u8{0} ** 16;
    std.mem.writeInt(u64, regs.fpu.xmm[0][0..8], @bitCast(@as(f64, 9.5)), .little);
    std.mem.writeInt(u64, regs.fpu.xmm[0][8..16], @bitCast(@as(f64, -2.0)), .little);
    std.mem.writeInt(u64, regs.fpu.xmm[1][0..8], @bitCast(@as(f64, 3.0)), .little);
    std.mem.writeInt(u64, regs.fpu.xmm[1][8..16], @bitCast(@as(f64, 1.5)), .little);
    const subpd = try decoder.decodeInstruction(0x5006, &.{ 0x66, 0x0F, 0x5C, 0xC1 });
    try testing.expect(subpd.sse_packed_double);
    try executePacked(&regs, &memory, subpd);
    try testing.expectEqual(@as(f64, 6.5), @as(f64, @bitCast(std.mem.readInt(u64, regs.fpu.xmm[0][0..8], .little))));
    try testing.expectEqual(@as(f64, -3.5), @as(f64, @bitCast(std.mem.readInt(u64, regs.fpu.xmm[0][8..16], .little))));

    regs.fpu.xmm[0] = [_]u8{0} ** 16;
    regs.fpu.xmm[1] = [_]u8{0} ** 16;
    std.mem.writeInt(u32, regs.fpu.xmm[1][0..4], 0x8000_0000, .little);
    const minps = try decoder.decodeInstruction(0x500A, &.{ 0x0F, 0x5D, 0xC1 });
    try executePacked(&regs, &memory, minps);
    try testing.expectEqual(@as(u32, 0x8000_0000), std.mem.readInt(u32, regs.fpu.xmm[0][0..4], .little));

    regs.fpu.xmm[0] = [_]u8{0} ** 16;
    std.mem.writeInt(u32, regs.fpu.xmm[0][0..4], 0x7F80_0001, .little); // signaling NaN
    const before = regs.fpu.xmm[0];
    regs.fpu.mxcsr &= ~(1 << 7); // unmask invalid
    try testing.expectError(error.UnmaskedSseException, executePacked(&regs, &memory, addps));
    try testing.expectEqual(before, regs.fpu.xmm[0]);
    try testing.expect((regs.fpu.mxcsr & mxcsr_invalid) != 0);
}

test "SSE3 horizontal add pairs adjacent destination and source lanes" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;

    const left_ps = [_]f32{ 1.0, 2.0, 3.0, 4.0 };
    const right_ps = [_]f32{ 10.0, 20.0, 30.0, 40.0 };
    for (left_ps, 0..) |value, lane| std.mem.writeInt(u32, regs.fpu.xmm[0][lane * 4 ..][0..4], @bitCast(value), .little);
    for (right_ps, 0..) |value, lane| std.mem.writeInt(u32, regs.fpu.xmm[1][lane * 4 ..][0..4], @bitCast(value), .little);
    const haddps = try decoder.decodeInstruction(0x5100, &.{ 0xF2, 0x0F, 0x7C, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, haddps.status);
    try testing.expectEqual(decoder.SsePackedKind.horizontal_add_float, haddps.sse_packed_kind.?);
    try executePacked(&regs, &memory, haddps);
    const expected_ps = [_]f32{ 3.0, 7.0, 30.0, 70.0 };
    for (expected_ps, 0..) |value, lane| try testing.expectEqual(value, @as(f32, @bitCast(std.mem.readInt(u32, regs.fpu.xmm[0][lane * 4 ..][0..4], .little))));

    std.mem.writeInt(u64, regs.fpu.xmm[0][0..8], @bitCast(@as(f64, 1.25)), .little);
    std.mem.writeInt(u64, regs.fpu.xmm[0][8..16], @bitCast(@as(f64, 2.75)), .little);
    std.mem.writeInt(u64, regs.fpu.xmm[1][0..8], @bitCast(@as(f64, 10.5)), .little);
    std.mem.writeInt(u64, regs.fpu.xmm[1][8..16], @bitCast(@as(f64, 20.25)), .little);
    const haddpd = try decoder.decodeInstruction(0x5104, &.{ 0x66, 0x0F, 0x7C, 0xC1 });
    try testing.expectEqual(decoder.DecodeStatus.executable, haddpd.status);
    try executePacked(&regs, &memory, haddpd);
    try testing.expectEqual(@as(f64, 4.0), @as(f64, @bitCast(std.mem.readInt(u64, regs.fpu.xmm[0][0..8], .little))));
    try testing.expectEqual(@as(f64, 30.75), @as(f64, @bitCast(std.mem.readInt(u64, regs.fpu.xmm[0][8..16], .little))));
}

test "legacy SSE compare predicates honor scalar preservation and MXCSR signaling" {
    const testing = std.testing;
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    var memory_bytes = [_]u8{0} ** 64;
    var memory = Memory.fromSlice(&memory_bytes);
    memory.base = 0x1000;

    std.mem.writeInt(u32, regs.fpu.xmm[0][0..4], @bitCast(@as(f32, 1.0)), .little);
    std.mem.writeInt(u32, regs.fpu.xmm[1][0..4], @bitCast(@as(f32, 2.0)), .little);
    regs.fpu.xmm[0][4..16].* = [_]u8{ 0xA5, 0x5A, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
    const cmpneqss = try decoder.decodeInstruction(0x5200, &.{ 0xF3, 0x0F, 0xC2, 0xC1, 0x04 });
    try testing.expectEqual(decoder.DecodeStatus.executable, cmpneqss.status);
    try testing.expectEqual("cmpneqss", cmpneqss.mnemonic);
    try executePacked(&regs, &memory, cmpneqss);
    try testing.expectEqual(std.math.maxInt(u32), std.mem.readInt(u32, regs.fpu.xmm[0][0..4], .little));
    try testing.expectEqual([_]u8{ 0xA5, 0x5A, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }, regs.fpu.xmm[0][4..16].*);

    std.mem.writeInt(u64, regs.fpu.xmm[0][0..8], @bitCast(@as(f64, 1.25)), .little);
    std.mem.writeInt(u64, regs.fpu.xmm[1][0..8], @bitCast(@as(f64, 1.25)), .little);
    const cmpeqsd = try decoder.decodeInstruction(0x5205, &.{ 0xF2, 0x0F, 0xC2, 0xC1, 0x00 });
    try testing.expectEqual(decoder.DecodeStatus.executable, cmpeqsd.status);
    try testing.expectEqual("cmpeqsd", cmpeqsd.mnemonic);
    try executePacked(&regs, &memory, cmpeqsd);
    try testing.expectEqual(std.math.maxInt(u64), std.mem.readInt(u64, regs.fpu.xmm[0][0..8], .little));

    regs.fpu.xmm[0] = [_]u8{0} ** 16;
    regs.fpu.xmm[1] = [_]u8{0} ** 16;
    std.mem.writeInt(u32, regs.fpu.xmm[0][0..4], 0x7FC0_0001, .little); // quiet NaN
    const eq_quiet = try decoder.decodeInstruction(0x520A, &.{ 0x0F, 0xC2, 0xC1, 0x00 });
    try executePacked(&regs, &memory, eq_quiet);
    try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, regs.fpu.xmm[0][0..4], .little));
    try testing.expectEqual(@as(u32, 0), regs.fpu.mxcsr & mxcsr_invalid);

    regs.fpu.xmm[0] = [_]u8{0} ** 16;
    std.mem.writeInt(u32, regs.fpu.xmm[0][0..4], 0x7FC0_0001, .little);
    regs.fpu.mxcsr &= ~(1 << 7); // unmask invalid
    const lt_signaling = try decoder.decodeInstruction(0x520F, &.{ 0x0F, 0xC2, 0xC1, 0x01 });
    const before = regs.fpu.xmm[0];
    try testing.expectError(error.UnmaskedSseException, executePacked(&regs, &memory, lt_signaling));
    try testing.expectEqual(before, regs.fpu.xmm[0]);
    try testing.expect((regs.fpu.mxcsr & mxcsr_invalid) != 0);
}
