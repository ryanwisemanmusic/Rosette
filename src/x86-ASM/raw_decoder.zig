const std = @import("std");
const scaffold = @import("decode_scaffold.zig");
const reg_map = @import("register_mapping.zig");
const isa_registry = @import("isa_registry");
const highway = @import("isa_highway");

const ModRm = scaffold.ModRm;
const Sib = scaffold.Sib;
const Register = reg_map.Register;
const ByteRegister = reg_map.ByteRegister;
pub const SegmentOverride = scaffold.SegmentOverride;

pub const max_instruction_len = 15;

pub const DecodeStatus = enum {
    executable,
    recognized_unimplemented,
    invalid,
};

pub const ControlKind = enum {
    none,
    near_jump,
    conditional_jump,
    near_call,
    near_return,
};

pub const RawOp = enum {
    invalid,
    recognized_unimplemented,
    nop,
    ret,
    jmp_rel,
    jcc_rel,
    loop_rel,
    call_rel,
    push_reg,
    pop_reg,
    push_segment,
    pop_segment,
    mov_segment_store,
    mov_segment_load,
    pop_rm,
    pusha,
    popa,
    leave,
    sign_extend_accumulator,
    bswap_reg,
    push_imm,
    push_flags,
    pop_flags,
    lahf,
    sahf,
    clear_carry_flag,
    set_carry_flag,
    complement_carry_flag,
    cpuid,
    decimal_adjust,
    ascii_adjust,
    salc,
    rdtsc,
    movmsk,
    pmovmskb,
    pextrw,
    xlat,
    bit_scan,
    mov_byte_reg_imm,
    mov_reg_imm,
    mov_rm,
    mov_immediate_rm,
    mov_extend,
    xchg_eax_reg,
    xchg_rm,
    arpl,
    xadd,
    cmpxchg,
    cmpxchg8b,
    prefetch,
    sfence,
    lfence,
    mfence,
    mxcsr_load,
    mxcsr_store,
    lea,
    binary,
    binary_immediate,
    sse_move,
    sse_packed,
    sse_scalar,
    emms,
    group3_mul,
    group3_imul,
    group3_neg,
    group3_not,
    group3_div,
    group3_idiv,
    imul_rm,
    imul_immediate,
    inc_reg,
    dec_reg,
    set_direction_flag,
    clear_direction_flag,
    setcc,
    group4_inc,
    group4_dec,
    group5_inc,
    group5_dec,
    group2_shift,
    double_shift,
    bit_test_immediate,
    bit_test_register,
    cmovcc,
    group5_call,
    group5_jmp,
    group5_push,
    string_movs,
    string_cmps,
    string_lods,
    string_stos,
    string_scas,
    x87,
};

pub const EffectiveAddress = struct {
    absolute: ?u32 = null,
    base: ?Register = null,
    index: ?Register = null,
    scale: u8 = 1,
    displacement: i32 = 0,

    pub fn resolve(self: EffectiveAddress, regs: *const reg_map.RegisterFile) ?u32 {
        // x86 computes 32-bit effective offsets modulo 2^32. The memory
        // access itself remains checked against the guest's mapped ranges.
        return self.resolveWrapping(regs);
    }

    /// LEA computes a 32-bit effective offset, so arithmetic wraps modulo
    /// 2^32 instead of reporting an address-overflow fault.
    pub fn resolveWrapping(self: EffectiveAddress, regs: *const reg_map.RegisterFile) u32 {
        var value: u32 = self.absolute orelse 0;
        if (self.base) |base| value +%= regs.get(base);
        if (self.index) |index| value +%= regs.get(index) *% @as(u32, self.scale);
        const displacement_bits: u32 = @bitCast(self.displacement);
        value +%= displacement_bits;
        return value;
    }
};

pub const Rm32 = union(enum) {
    reg: Register,
    mem: EffectiveAddress,
};

pub const XmmMoveKind = enum {
    packed_aligned,
    packed_unaligned,
    scalar32,
    scalar64,
    /// MMX MOVQ transfers one 64-bit value and aliases the x87 data state.
    mmx_qword,
    /// MMX MOVD transfers one 32-bit value and clears the high MMX dword.
    mmx_dword,
    /// SSE2 MOVQ load form zeroes the upper 64 bits of the destination XMM.
    qword_zero_upper,
    /// SSE2 MOVQ store/register form transfers the low qword and clears an
    /// XMM register destination's upper qword.
    qword_store_zero_upper,
    /// MOVLPS/MOVLPD and MOVHPS/MOVHPD preserve the opposite XMM half.
    low_qword_partial,
    high_qword_partial,
    dword,
};

pub const SsePackedKind = enum {
    xor,
    and_bits,
    and_not_bits,
    or_bits,
    unpack_low_words,
    unpack_low_dwords,
    unpack_low_bytes,
    unpack_low_qwords,
    unpack_high_words,
    unpack_high_bytes,
    unpack_high_dwords,
    unpack_high_qwords,
    add_bytes,
    add_signed_saturate_words,
    average_unsigned_bytes,
    average_unsigned_words,
    maximum_unsigned_bytes,
    pack_signed_words_to_signed_bytes,
    compare_equal_bytes,
    compare_equal_words,
    compare_equal_dwords,
    add_words,
    add_dwords,
    subtract_words,
    subtract_dwords,
    subtract_bytes,
    subtract_signed_bytes_saturate,
    multiply_low_words,
    multiply_add_words,
    pack_signed_words_to_unsigned_bytes,
    pack_signed_dwords_to_signed_words,
    multiply_high_signed_words,
    multiply_high_signed_words_round,
    multiply_high_unsigned_words,
    multiply_unsigned_bytes_signed_bytes_saturate_words,
    horizontal_add_signed_words_saturate,
    convert_i32x4_to_f32x4,
    convert_f32x4_to_i32x4,
    truncate_f32x4_to_i32x4,
    convert_i32x2_to_f64x2,
    convert_f64x2_to_i32x2,
    truncate_f64x2_to_i32x2,
    mask_move_bytes,
    insert_word,
    shift_right_arithmetic_words,
    shift_right_logical_words,
    shift_left_logical_words,
    shift_right_logical_dwords,
    shift_right_arithmetic_dwords,
    shift_left_logical_dwords,
    shift_right_logical_qwords,
    shift_left_logical_qwords,
    shift_right_bytes,
    shift_left_bytes,
    shuffle_dwords,
    shuffle_low_words,
    shuffle_high_words,
    shuffle_mmx_words,
    shuffle_float_dwords,
    unpack_low_float,
    unpack_high_float,
    horizontal_add_float,
    compare_float,
    float_add,
    float_subtract,
    float_multiply,
    mmx_float_add,
    mmx_float_subtract,
    mmx_float_reverse_subtract,
    mmx_float_multiply,
    mmx_float_accumulate,
    mmx_i32_to_float,
    mmx_float_compare_equal,
    mmx_float_compare_greater_equal,
    mmx_float_compare_greater,
    float_minimum,
    float_maximum,
};

pub const SseScalarKind = enum {
    add,
    subtract,
    multiply,
    divide,
    minimum,
    maximum,
    square_root,
    reciprocal_square_root,
    reciprocal,
    convert_i32_to_float,
    convert_float_to_i32,
    truncate_float_to_i32,
    convert_ss_to_sd,
    convert_sd_to_ss,
    convert_pd_to_ps,
    convert_ps_to_pd,
    compare_ordered,
    compare_unordered,
};

const GroupInfo = struct {
    op: RawOp,
    mnemonic: []const u8,
    control: ControlKind,
    executable: bool,
    reason: []const u8,
};

pub const DecodedInstruction = struct {
    address: u32,
    len: u8,
    bytes: [max_instruction_len]u8 = [_]u8{0} ** max_instruction_len,
    opcode: u8,
    modrm: ?ModRm = null,
    sib: ?Sib = null,
    op: RawOp,
    status: DecodeStatus,
    control: ControlKind = .none,
    mnemonic: []const u8,
    isa_path: []const u8,
    operand: ?Rm32 = null,
    register: ?Register = null,
    immediate: u32 = 0,
    shift_from_cl: bool = false,
    binary_op: ?highway.BinaryOp = null,
    width: highway.Width = .bits32,
    source_width: highway.Width = .bits32,
    sign_extend: bool = false,
    condition: u4 = 0,
    byte_register: ?ByteRegister = null,
    byte_rm_register: ?ByteRegister = null,
    xmm_register: ?u3 = null,
    xmm_move_kind: ?XmmMoveKind = null,
    sse_packed_kind: ?SsePackedKind = null,
    sse_scalar_kind: ?SseScalarKind = null,
    sse_scalar_double: bool = false,
    mmx_form: bool = false,
    sse_packed_immediate: bool = false,
    sse_packed_double: bool = false,
    sse_packed_scalar: bool = false,
    xmm_store: bool = false,
    xmm_gpr_transfer: bool = false,
    locked: bool = false,
    repeated: bool = false,
    repeat_not_equal: bool = false,
    address_size_override: bool = false,
    segment_override: ?scaffold.SegmentOverride = null,
    /// Segment-stack opcodes use an implicit segment register; this is kept
    /// separate from `segment_override`, which describes an explicit EA.
    segment_register: ?scaffold.SegmentOverride = null,
    transfer: ?highway.ControlTransfer = null,
    target: u32 = 0,
    text: [96]u8 = [_]u8{0} ** 96,
    text_len: u8 = 0,
    unsupported_reason: []const u8 = "",

    pub fn textSlice(self: *const DecodedInstruction) []const u8 {
        return self.text[0..self.text_len];
    }
};

const PrefixState = struct {
    operand_size_override: bool = false,
    address_size_override: bool = false,
    count: u8 = 0,
    locked: bool = false,
    repeated: bool = false,
    repeat_not_equal: bool = false,
    segment_override: ?scaffold.SegmentOverride = null,
};

fn reg32Name(reg: Register) []const u8 {
    return switch (reg) {
        .eax => "eax",
        .ecx => "ecx",
        .edx => "edx",
        .ebx => "ebx",
        .esp => "esp",
        .ebp => "ebp",
        .esi => "esi",
        .edi => "edi",
    };
}

fn reg16Name(reg: Register) []const u8 {
    return switch (reg) {
        .eax => "ax",
        .ecx => "cx",
        .edx => "dx",
        .ebx => "bx",
        .esp => "sp",
        .ebp => "bp",
        .esi => "si",
        .edi => "di",
    };
}

fn byteRegisterName(reg: ByteRegister) []const u8 {
    return switch (reg.base) {
        .eax => if (reg.high) "ah" else "al",
        .ecx => if (reg.high) "ch" else "cl",
        .edx => if (reg.high) "dh" else "dl",
        .ebx => if (reg.high) "bh" else "bl",
        .esp, .ebp, .esi, .edi => unreachable,
    };
}

fn conditionMnemonic(condition: u4) []const u8 {
    return switch (condition) {
        0x0 => "jo",
        0x1 => "jno",
        0x2 => "jb",
        0x3 => "jae",
        0x4 => "je",
        0x5 => "jne",
        0x6 => "jbe",
        0x7 => "ja",
        0x8 => "js",
        0x9 => "jns",
        0xA => "jp",
        0xB => "jnp",
        0xC => "jl",
        0xD => "jge",
        0xE => "jle",
        0xF => "jg",
    };
}

fn setccMnemonic(condition: u4) []const u8 {
    return switch (condition) {
        0x0 => "seto",
        0x1 => "setno",
        0x2 => "setb",
        0x3 => "setae",
        0x4 => "sete",
        0x5 => "setne",
        0x6 => "setbe",
        0x7 => "seta",
        0x8 => "sets",
        0x9 => "setns",
        0xA => "setp",
        0xB => "setnp",
        0xC => "setl",
        0xD => "setge",
        0xE => "setle",
        0xF => "setg",
    };
}

fn cmovMnemonic(condition: u4) []const u8 {
    const names = [_][]const u8{
        "cmovo", "cmovno", "cmovb",  "cmovae",
        "cmove", "cmovne", "cmovbe", "cmova",
        "cmovs", "cmovns", "cmovp",  "cmovnp",
        "cmovl", "cmovge", "cmovle", "cmovg",
    };
    return names[condition];
}

fn conditionIsaPath(condition: u4) []const u8 {
    return switch (condition) {
        0x0 => "JMP/JO.inc",
        0x1 => "JMP/JNO.inc",
        0x2 => "JMP/JB.inc",
        0x3 => "JMP/JAE.inc",
        0x4 => "JMP/JE.inc",
        0x5 => "JMP/JNE.inc",
        0x6 => "JMP/JBE.inc",
        0x7 => "JMP/JA.inc",
        0x8 => "JMP/JS.inc",
        0x9 => "JMP/JNS.inc",
        0xA => "JMP/JP.inc",
        0xB => "JMP/JNP.inc",
        0xC => "JMP/JL.inc",
        0xD => "JMP/JGE.inc",
        0xE => "JMP/JLE.inc",
        0xF => "JMP/JG.inc",
    };
}

fn registerFromBits(bits: u3) Register {
    return @enumFromInt(@as(u4, bits));
}

fn readU8(cursor: *scaffold.DecodeCursor) !u8 {
    return cursor.readU8();
}

fn readU32(cursor: *scaffold.DecodeCursor) !u32 {
    var result: u32 = 0;
    for (0..4) |shift| {
        result |= @as(u32, try readU8(cursor)) << @intCast(shift * 8);
    }
    return result;
}

fn readU16(cursor: *scaffold.DecodeCursor) !u16 {
    return @as(u16, try readU8(cursor)) | (@as(u16, try readU8(cursor)) << 8);
}

fn readI32(cursor: *scaffold.DecodeCursor) !i32 {
    return @bitCast(try readU32(cursor));
}

fn readI8(cursor: *scaffold.DecodeCursor) !i8 {
    return @bitCast(try readU8(cursor));
}

fn parsePrefixes(cursor: *scaffold.DecodeCursor) !PrefixState {
    var prefixes = PrefixState{};
    while (cursor.remaining() > 0 and cursor.offset < max_instruction_len) {
        const byte = cursor.bytes[cursor.offset];
        switch (byte) {
            0x66 => prefixes.operand_size_override = true,
            0x67 => prefixes.address_size_override = true,
            0xF0 => prefixes.locked = true,
            0xF2 => {
                prefixes.repeated = true;
                prefixes.repeat_not_equal = true;
            },
            0xF3 => {
                prefixes.repeated = true;
                prefixes.repeat_not_equal = false;
            },
            0x2E => prefixes.segment_override = .cs,
            0x36 => prefixes.segment_override = .ss,
            0x3E => prefixes.segment_override = .ds,
            0x26 => prefixes.segment_override = .es,
            0x64 => prefixes.segment_override = .fs,
            0x65 => prefixes.segment_override = .gs,
            else => break,
        }
        _ = try readU8(cursor);
        prefixes.count +|= 1;
    }
    return prefixes;
}

fn parseRm32(cursor: *scaffold.DecodeCursor, modrm: ModRm, out_sib: *?Sib) !Rm32 {
    if (modrm.mod == 3) {
        return .{ .reg = registerFromBits(modrm.rm) };
    }

    var mem = EffectiveAddress{};
    if (modrm.mod == 0 and modrm.rm == 5) {
        mem.absolute = try readU32(cursor);
        return .{ .mem = mem };
    }

    if (modrm.rm == 4) {
        const sib = try cursor.readSib();
        out_sib.* = sib;
        mem.scale = switch (sib.scale) {
            0 => 1,
            1 => 2,
            2 => 4,
            3 => 8,
        };
        if (sib.index != 4) mem.index = registerFromBits(sib.index);
        if (modrm.mod == 0 and sib.base == 5) {
            mem.absolute = try readU32(cursor);
        } else {
            mem.base = registerFromBits(sib.base);
        }
    } else {
        mem.base = registerFromBits(modrm.rm);
    }

    mem.displacement = switch (modrm.mod) {
        0 => 0,
        1 => @as(i32, try readI8(cursor)),
        2 => try readI32(cursor),
        else => unreachable,
    };
    return .{ .mem = mem };
}

fn appendText(result: *DecodedInstruction, comptime fmt: []const u8, args: anytype) !void {
    const text = try std.fmt.bufPrint(&result.text, fmt, args);
    result.text_len = @intCast(text.len);
}

fn displacementMagnitude(displacement: i32) u32 {
    const bits: u32 = @bitCast(displacement);
    return if (displacement < 0) 0 -% bits else bits;
}

fn formatRm32(buf: []u8, rm: Rm32) ![]const u8 {
    return switch (rm) {
        .reg => |reg| std.fmt.bufPrint(buf, "{s}", .{reg32Name(reg)}),
        .mem => |mem| blk: {
            if (mem.absolute) |absolute| {
                if (mem.base == null and mem.index == null and mem.displacement == 0) {
                    break :blk try std.fmt.bufPrint(buf, "[0x{X:0>8}]", .{absolute});
                }
            }
            if (mem.base) |base| {
                if (mem.index) |index| {
                    if (mem.displacement == 0) {
                        break :blk try std.fmt.bufPrint(buf, "[{s}+{s}*{d}]", .{ reg32Name(base), reg32Name(index), mem.scale });
                    }
                    if (mem.displacement < 0) {
                        break :blk try std.fmt.bufPrint(buf, "[{s}+{s}*{d}-0x{X}]", .{ reg32Name(base), reg32Name(index), mem.scale, displacementMagnitude(mem.displacement) });
                    }
                    break :blk try std.fmt.bufPrint(buf, "[{s}+{s}*{d}+0x{X}]", .{ reg32Name(base), reg32Name(index), mem.scale, @as(u32, @intCast(mem.displacement)) });
                }
                if (mem.displacement == 0) {
                    break :blk try std.fmt.bufPrint(buf, "[{s}]", .{reg32Name(base)});
                }
                if (mem.displacement < 0) {
                    break :blk try std.fmt.bufPrint(buf, "[{s}-0x{X}]", .{ reg32Name(base), displacementMagnitude(mem.displacement) });
                }
                break :blk try std.fmt.bufPrint(buf, "[{s}+0x{X}]", .{ reg32Name(base), @as(u32, @intCast(mem.displacement)) });
            }
            if (mem.index) |index| {
                if (mem.displacement == 0) {
                    break :blk try std.fmt.bufPrint(buf, "[{s}*{d}]", .{ reg32Name(index), mem.scale });
                }
                if (mem.displacement < 0) {
                    break :blk try std.fmt.bufPrint(buf, "[{s}*{d}-0x{X}]", .{ reg32Name(index), mem.scale, displacementMagnitude(mem.displacement) });
                }
                break :blk try std.fmt.bufPrint(buf, "[{s}*{d}+0x{X}]", .{ reg32Name(index), mem.scale, @as(u32, @intCast(mem.displacement)) });
            }
            break :blk try std.fmt.bufPrint(buf, "[0x{X:0>8}]", .{mem.absolute orelse 0});
        },
    };
}

fn relTarget(address: u32, len: usize, rel: i32) u32 {
    const next = address +% @as(u32, @intCast(len));
    return next +% @as(u32, @bitCast(rel));
}

fn sourcePathForMnemonic(mnemonic: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(mnemonic, "add")) return "ADD/ADD.inc";
    if (std.ascii.eqlIgnoreCase(mnemonic, "adc")) return "ADC-SBB/ADC.inc";
    if (std.ascii.eqlIgnoreCase(mnemonic, "bit_and")) return "AND/AND.inc";
    if (std.ascii.eqlIgnoreCase(mnemonic, "bit_or")) return "OR/OR.inc";
    if (std.ascii.eqlIgnoreCase(mnemonic, "bit_xor")) return "XOR/XOR.inc";
    if (std.ascii.eqlIgnoreCase(mnemonic, "call")) return "CALL-RET/CALL.inc";
    if (std.ascii.eqlIgnoreCase(mnemonic, "cmp")) return "CMP/CMP.inc";
    if (std.ascii.eqlIgnoreCase(mnemonic, "dec")) return "INC-DEC/DEC.inc";
    if (std.ascii.eqlIgnoreCase(mnemonic, "inc")) return "INC-DEC/INC.inc";
    if (std.ascii.eqlIgnoreCase(mnemonic, "idiv")) return "DIV/DIV.inc";
    if (std.ascii.eqlIgnoreCase(mnemonic, "div")) return "DIV/DIV.inc";
    if (std.ascii.eqlIgnoreCase(mnemonic, "jmp")) return "JMP/JMP.inc";
    if (std.ascii.eqlIgnoreCase(mnemonic, "leave")) return "CALL-RET/LEAVE.inc";
    if (std.ascii.eqlIgnoreCase(mnemonic, "mov")) return "MOV/MOV.inc";
    if (std.ascii.eqlIgnoreCase(mnemonic, "nop")) return "INTERNAL/NOP";
    if (std.ascii.eqlIgnoreCase(mnemonic, "neg")) return "NEG/NEG.inc";
    if (std.ascii.eqlIgnoreCase(mnemonic, "not")) return "NOT/NOT.inc";
    if (std.ascii.eqlIgnoreCase(mnemonic, "pop")) return "POP/POP.inc";
    if (std.ascii.eqlIgnoreCase(mnemonic, "push")) return "PUSH/PUSH.inc";
    if (std.ascii.eqlIgnoreCase(mnemonic, "ret")) return "CALL-RET/RET.inc";
    if (std.ascii.eqlIgnoreCase(mnemonic, "sbb")) return "ADC-SBB/SBB.inc";
    if (std.ascii.eqlIgnoreCase(mnemonic, "sub")) return "SUB/SUB.inc";
    if (std.ascii.eqlIgnoreCase(mnemonic, "test")) return "TEST/TEST.inc";
    return "UNKNOWN";
}

fn finish(result: *DecodedInstruction, bytes: []const u8, len: usize) !DecodedInstruction {
    result.len = @intCast(len);
    const copy_len = @min(bytes.len, @min(len, result.bytes.len));
    @memcpy(result.bytes[0..copy_len], bytes[0..copy_len]);
    return result.*;
}

fn makeBase(address: u32, opcode: u8, op: RawOp, status: DecodeStatus, mnemonic: []const u8) DecodedInstruction {
    return .{
        .address = address,
        .len = 0,
        .opcode = opcode,
        .op = op,
        .status = status,
        .mnemonic = mnemonic,
        .isa_path = sourcePathForMnemonic(mnemonic),
    };
}

fn segmentName(segment: scaffold.SegmentOverride) []const u8 {
    return switch (segment) {
        .cs => "cs",
        .ds => "ds",
        .es => "es",
        .fs => "fs",
        .gs => "gs",
        .ss => "ss",
    };
}

fn decodeSegmentStack(
    address: u32,
    opcode: u8,
    segment: scaffold.SegmentOverride,
    is_push: bool,
    cursor: *scaffold.DecodeCursor,
    prefixes: PrefixState,
    bytes: []const u8,
) !DecodedInstruction {
    const prefixes_valid = !prefixes.locked and !prefixes.repeated;
    const supported = is_push and prefixes_valid;
    var result = makeBase(
        address,
        opcode,
        if (is_push) .push_segment else .pop_segment,
        if (supported) .executable else .recognized_unimplemented,
        if (is_push) "push" else "pop",
    );
    result.segment_register = segment;
    result.width = if (prefixes.operand_size_override) .bits16 else .bits32;
    result.locked = prefixes.locked;
    result.repeated = prefixes.repeated;
    result.address_size_override = prefixes.address_size_override;
    result.isa_path = "PUSH-POP/SEGMENT";
    if (!supported) {
        result.unsupported_reason = if (!prefixes_valid)
            "LOCK/REP prefixes are invalid for segment-register stack instructions"
        else
            "POP segment requires descriptor loading, selector validation, and guest exception delivery";
    }
    try appendText(&result, "{s} {s}", .{ if (is_push) "push" else "pop", segmentName(segment) });
    return finish(&result, bytes, cursor.offset);
}

fn decodeSegmentMove(
    address: u32,
    opcode: u8,
    cursor: *scaffold.DecodeCursor,
    prefixes: PrefixState,
    bytes: []const u8,
) !DecodedInstruction {
    const modrm = try cursor.readModRm();
    var sib: ?Sib = null;
    const operand = try parseRm32(cursor, modrm, &sib);
    const is_load = opcode == 0x8E;
    const selected_segment: ?scaffold.SegmentOverride = switch (modrm.reg) {
        0 => .es,
        1 => .cs,
        2 => .ss,
        3 => .ds,
        4 => .fs,
        5 => .gs,
        else => null,
    };
    const prefixes_valid = !prefixes.locked and !prefixes.repeated;
    const valid_register = selected_segment != null and !(is_load and selected_segment.? == .cs);
    const supported = !is_load and prefixes_valid and valid_register;
    var result = makeBase(
        address,
        opcode,
        if (is_load) .mov_segment_load else .mov_segment_store,
        if (supported) .executable else .recognized_unimplemented,
        "mov",
    );
    result.modrm = modrm;
    result.sib = sib;
    result.operand = operand;
    result.width = .bits16;
    result.segment_register = selected_segment;
    result.segment_override = prefixes.segment_override;
    result.locked = prefixes.locked;
    result.repeated = prefixes.repeated;
    result.isa_path = "MOV/SEGMENT";
    if (!supported) {
        result.unsupported_reason = if (!prefixes_valid)
            "LOCK/REP prefixes are invalid for MOV segment-register forms"
        else if (!valid_register)
            if (selected_segment != null) "MOV cannot load CS" else "reserved segment-register encoding"
        else
            "loading a segment register requires descriptor validation, cache reload, and guest exception delivery";
    }
    var operand_text: [64]u8 = undefined;
    const destination: []const u8 = switch (operand) {
        .reg => |register| reg16Name(register),
        .mem => try formatRm32(&operand_text, operand),
    };
    if (is_load) {
        try appendText(&result, "mov {s}, {s}", .{ segmentName(selected_segment orelse .ds), destination });
    } else {
        try appendText(&result, "mov {s}, {s}", .{ destination, segmentName(selected_segment orelse .ds) });
    }
    return finish(&result, bytes, cursor.offset);
}

fn decodeSseIntegerExtract(
    address: u32,
    opcode: u8,
    cursor: *scaffold.DecodeCursor,
    prefixes: PrefixState,
    bytes: []const u8,
) !DecodedInstruction {
    const modrm = try cursor.readModRm();
    var sib: ?Sib = null;
    const operand = try parseRm32(cursor, modrm, &sib);
    const immediate: u32 = if (opcode == 0xC5) try readU8(cursor) else 0;
    const modrm_register_source = modrm.mod == 3;
    const prefixes_valid = !prefixes.locked and !prefixes.repeated;
    const valid = modrm_register_source and prefixes_valid;
    const op: RawOp = switch (opcode) {
        0x50 => .movmsk,
        0xD7 => .pmovmskb,
        0xC5 => .pextrw,
        else => unreachable,
    };
    const mnemonic: []const u8 = switch (opcode) {
        0x50 => if (prefixes.operand_size_override) "movmskpd" else "movmskps",
        0xD7 => "pmovmskb",
        0xC5 => "pextrw",
        else => unreachable,
    };
    var result = makeBase(address, opcode, op, if (valid) .executable else .recognized_unimplemented, mnemonic);
    result.modrm = modrm;
    result.sib = sib;
    result.operand = operand;
    result.register = registerFromBits(modrm.reg);
    result.xmm_register = modrm.rm;
    result.width = .bits32;
    result.immediate = immediate;
    result.mmx_form = (opcode == 0xD7 or opcode == 0xC5) and !prefixes.operand_size_override;
    result.sse_packed_double = opcode == 0x50 and prefixes.operand_size_override;
    result.segment_override = prefixes.segment_override;
    result.locked = prefixes.locked;
    result.repeated = prefixes.repeated;
    result.isa_path = "SSE/INTEGER-EXTRACT";
    if (!valid) {
        result.unsupported_reason = if (prefixes.locked or prefixes.repeated)
            "LOCK/REP prefixes are invalid for packed integer extraction"
        else
            "packed integer extraction requires an XMM/MMX register source";
    }
    var source_buf: [16]u8 = undefined;
    const source_name = if (opcode == 0x50 or prefixes.operand_size_override)
        try std.fmt.bufPrint(&source_buf, "xmm{d}", .{modrm.rm})
    else
        try std.fmt.bufPrint(&source_buf, "mm{d}", .{modrm.rm});
    if (opcode == 0xC5) {
        try appendText(&result, "{s} {s}, {d}", .{ mnemonic, reg32Name(result.register.?), immediate });
    } else {
        try appendText(&result, "{s} {s}, {s}", .{ mnemonic, reg32Name(result.register.?), source_name });
    }
    return finish(&result, bytes, cursor.offset);
}

fn x87Mnemonic(opcode: u8, modrm: ModRm) []const u8 {
    if (modrm.mod == 3) {
        if (opcode == 0xDB and modrm.reg == 4 and modrm.rm == 3) return "fninit";
        if ((opcode == 0xDA or opcode == 0xDB) and modrm.reg <= 3) return switch (modrm.reg) {
            0 => if (opcode == 0xDA) "fcmovb" else "fcmovnb",
            1 => if (opcode == 0xDA) "fcmove" else "fcmovne",
            2 => if (opcode == 0xDA) "fcmovbe" else "fcmovnbe",
            3 => if (opcode == 0xDA) "fcmovu" else "fcmovnu",
            else => unreachable,
        };
        if (opcode == 0xD8) return switch (modrm.reg) {
            0 => "fadd",
            1 => "fmul",
            2 => "fcom",
            3 => "fcomp",
            4 => "fsub",
            5 => "fsubr",
            6 => "fdiv",
            7 => "fdivr",
        };
        if (opcode == 0xD9 and modrm.reg == 0) return "fld";
        if (opcode == 0xD9 and modrm.reg == 1) return "fxch";
        if (opcode == 0xD9 and modrm.reg == 4 and modrm.rm == 0) return "fchs";
        if (opcode == 0xD9 and modrm.reg == 4 and modrm.rm == 1) return "fabs";
        if (opcode == 0xD9 and modrm.reg == 5) return switch (modrm.rm) {
            0 => "fld1",
            1 => "fldl2t",
            2 => "fldl2e",
            3 => "fldpi",
            4 => "fldlg2",
            5 => "fldln2",
            6 => "fldz",
            else => "x87",
        };
        if (opcode == 0xD9 and modrm.reg == 6 and modrm.rm == 1) return "fyl2x";
        if (opcode == 0xD9 and modrm.reg == 7) return switch (modrm.rm) {
            2 => "fsqrt",
            4 => "frndint",
            6 => "fsin",
            7 => "fcos",
            else => "x87",
        };
        if (opcode == 0xD9 and modrm.reg == 6 and modrm.rm == 7) return "fdecstp";
        if (opcode == 0xD9 and modrm.reg == 7 and modrm.rm == 0) return "fprem";
        if (opcode == 0xDB and modrm.reg == 4 and modrm.rm == 2) return "fnclex";
        if (opcode == 0xDF and modrm.reg == 4 and modrm.rm == 0) return "fnstsw";
        if (opcode == 0xDB and modrm.reg == 5) return "fucomi";
        if (opcode == 0xDB and modrm.reg == 6) return "fcomi";
        if (opcode == 0xDF and modrm.reg == 5) return "fucomip";
        if (opcode == 0xDF and modrm.reg == 6) return "fcomip";
        if (opcode == 0xDE) return switch (modrm.reg) {
            0 => "faddp",
            1 => "fmulp",
            3 => if (modrm.rm == 1) "fcompp" else "x87",
            4 => "fsubrp",
            5 => "fsubp",
            6 => "fdivrp",
            7 => "fdivp",
            else => "x87",
        };
        if (opcode == 0xDD and modrm.reg == 0) return "ffree";
        if (opcode == 0xDD and modrm.reg == 2) return "fst";
        if (opcode == 0xDD and modrm.reg == 3) return "fstp";
        return "x87";
    }
    return switch (opcode) {
        0xD8 => switch (modrm.reg) {
            0 => "fadd",
            1 => "fmul",
            2 => "fcom",
            3 => "fcomp",
            4 => "fsub",
            5 => "fsubr",
            6 => "fdiv",
            7 => "fdivr",
        },
        0xD9 => switch (modrm.reg) {
            0 => "fld",
            2 => "fst",
            3 => "fstp",
            5 => "fldcw",
            7 => "fnstcw",
            else => "x87",
        },
        0xDA => switch (modrm.reg) {
            0 => "fiadd",
            1 => "fimul",
            2 => "ficom",
            3 => "ficomp",
            4 => "fisub",
            5 => "fisubr",
            6 => "fidiv",
            7 => "fidivr",
        },
        0xDB => switch (modrm.reg) {
            0 => "fild",
            1 => "fisttp",
            2 => "fist",
            3 => "fistp",
            5 => "fld",
            7 => "fstp",
            else => "x87",
        },
        0xDC => switch (modrm.reg) {
            0 => "fadd",
            1 => "fmul",
            2 => "fcom",
            3 => "fcomp",
            4 => "fsub",
            5 => "fsubr",
            6 => "fdiv",
            7 => "fdivr",
        },
        0xDE => switch (modrm.reg) {
            0 => "fiadd",
            1 => "fimul",
            2 => "ficom",
            3 => "ficomp",
            4 => "fisub",
            5 => "fisubr",
            6 => "fidiv",
            7 => "fidivr",
        },
        0xDF => switch (modrm.reg) {
            0 => "fild",
            1 => "fisttp",
            2 => "fist",
            3 => "fistp",
            4 => "fbld",
            5 => "fild",
            6 => "fbstp",
            7 => "fistp",
        },
        0xDD => switch (modrm.reg) {
            0 => "fld",
            1 => "fisttp",
            2 => "fst",
            3 => "fstp",
            7 => "fnstsw",
            else => "x87",
        },
        else => "x87",
    };
}

fn x87EncodingSupported(opcode: u8, modrm: ModRm) bool {
    if (modrm.mod == 3) {
        return opcode == 0xD8 or
            (opcode == 0xDC and modrm.reg <= 7) or
            (opcode == 0xD9 and modrm.reg == 0) or
            (opcode == 0xD9 and modrm.reg == 1) or
            (opcode == 0xD9 and modrm.reg == 4 and modrm.rm <= 1) or
            (opcode == 0xD9 and modrm.reg == 5 and modrm.rm <= 6) or
            (opcode == 0xD9 and modrm.reg == 6 and modrm.rm == 1) or
            (opcode == 0xD9 and modrm.reg == 6 and modrm.rm == 7) or
            (opcode == 0xD9 and modrm.reg == 7 and (modrm.rm == 0 or modrm.rm == 2 or modrm.rm == 4 or modrm.rm == 6 or modrm.rm == 7)) or
            ((opcode == 0xDA or opcode == 0xDB) and modrm.reg <= 3) or
            (opcode == 0xDB and modrm.reg == 4 and modrm.rm == 3) or
            (opcode == 0xDB and modrm.reg == 4 and modrm.rm == 2) or
            (opcode == 0xDB and (modrm.reg == 5 or modrm.reg == 6)) or
            (opcode == 0xDF and modrm.reg == 4 and modrm.rm == 0) or
            (opcode == 0xDF and (modrm.reg == 5 or modrm.reg == 6)) or
            (opcode == 0xDE and (modrm.reg == 0 or modrm.reg == 1 or modrm.reg == 4 or modrm.reg == 5 or modrm.reg == 6 or modrm.reg == 7)) or
            (opcode == 0xDE and modrm.reg == 3 and modrm.rm == 1) or
            (opcode == 0xDD and (modrm.reg == 0 or modrm.reg == 2 or modrm.reg == 3));
    }
    return switch (opcode) {
        0xD9 => modrm.reg == 0 or modrm.reg == 2 or modrm.reg == 3 or modrm.reg == 5 or modrm.reg == 7, // FLD/FST/FSTP m32real; FLDCW/FNSTCW m16
        0xDB => modrm.reg == 0 or modrm.reg == 1 or modrm.reg == 2 or modrm.reg == 3 or modrm.reg == 5 or modrm.reg == 7, // FILD/FIST/FISTP m32, FISTTP m32, FLD/FSTP m80
        0xDA, 0xDE => true, // Integer FADD/FMUL/FCOM/FCOMP/FSUB/FSUBR/FDIV/FDIVR
        0xD8 => true, // FADD/FMUL/FCOM/FCOMP/FSUB/FSUBR/FDIV/FDIVR m32real
        0xDC => true, // FADD/FMUL/FCOM/FCOMP/FSUB/FSUBR/FDIV/FDIVR m64real
        0xDD => modrm.reg == 0 or modrm.reg == 1 or modrm.reg == 2 or modrm.reg == 3 or modrm.reg == 7, // FLD/FISTTP/FST/FSTP m64, FNSTSW m16
        0xDF => modrm.reg == 0 or modrm.reg == 1 or modrm.reg == 2 or modrm.reg == 3 or modrm.reg == 4 or modrm.reg == 5 or modrm.reg == 6 or modrm.reg == 7, // Integer stores/loads and packed-BCD FBLD/FBSTP
        else => false,
    };
}

const raw_decoder_impl = @import("raw_decoder_impl.zig");
pub const decodeInstruction = raw_decoder_impl.decodeInstruction;

pub fn validateGlobalIsaCoverage() void {
    const required = [_][]const u8{
        "ADD",
        "AND",
        "CALL",
        "CMP",
        "DEC",
        "INC",
        "JMP",
        "MOV",
        "POP",
        "PUSH",
        "RET",
        "SUB",
        "TEST",
        "XOR",
    };
    for (required) |name| {
        std.debug.assert(isa_registry.x86.findByName(name) != null);
    }
}

test "portable register arithmetic decodes through the ISA highway" {
    const add = try decodeInstruction(0x00401000, &.{ 0x01, 0xC8 });
    try std.testing.expectEqual(RawOp.binary, add.op);
    try std.testing.expectEqual(DecodeStatus.executable, add.status);
    try std.testing.expectEqual(highway.BinaryOp.add, add.binary_op.?);
    try std.testing.expectEqual(highway.Width.bits32, add.width);

    const sbb = try decodeInstruction(0x00401002, &.{ 0x19, 0xC9 });
    try std.testing.expectEqual(RawOp.binary, sbb.op);
    try std.testing.expectEqual(highway.BinaryOp.sbb, sbb.binary_op.?);
    try std.testing.expectEqualStrings("ADC-SBB/SBB.inc", sbb.isa_path);

    const memory = try decodeInstruction(0x00401004, &.{ 0x29, 0x08 });
    try std.testing.expectEqual(RawOp.binary, memory.op);
    try std.testing.expectEqual(DecodeStatus.executable, memory.status);
    try std.testing.expectEqual(highway.BinaryOp.sub, memory.binary_op.?);

    const high_bytes = try decodeInstruction(0x00401006, &.{ 0x28, 0xE5 });
    try std.testing.expectEqual(highway.Width.bits8, high_bytes.width);
    try std.testing.expect(high_bytes.byte_register.?.high);
    try std.testing.expect(high_bytes.byte_rm_register.?.high);
}

test "raw PE decodes REP MOVS widths, segment overrides, and non-REP form" {
    const rep_dword = try decodeInstruction(0x00401000, &.{ 0xF3, 0xA5 });
    try std.testing.expectEqual(RawOp.string_movs, rep_dword.op);
    try std.testing.expectEqual(DecodeStatus.executable, rep_dword.status);
    try std.testing.expectEqual(highway.Width.bits32, rep_dword.width);
    try std.testing.expect(rep_dword.repeated);
    try std.testing.expectEqualStrings("rep movsd", rep_dword.textSlice());

    const word = try decodeInstruction(0x00401002, &.{ 0x66, 0xA5 });
    try std.testing.expectEqual(highway.Width.bits16, word.width);
    try std.testing.expect(!word.repeated);

    const source_override = try decodeInstruction(0x00401004, &.{ 0x64, 0xF2, 0xA4 });
    try std.testing.expectEqual(highway.Width.bits8, source_override.width);
    try std.testing.expectEqual(scaffold.SegmentOverride.fs, source_override.segment_override.?);
    try std.testing.expect(source_override.repeated);
}

test "raw PE decodes SCAS widths and repeat conditions" {
    const repne_byte = try decodeInstruction(0x00401000, &.{ 0xF2, 0xAE });
    try std.testing.expectEqual(RawOp.string_scas, repne_byte.op);
    try std.testing.expectEqual(highway.Width.bits8, repne_byte.width);
    try std.testing.expect(repne_byte.repeated);
    try std.testing.expect(repne_byte.repeat_not_equal);
    try std.testing.expectEqualStrings("repne scasb", repne_byte.textSlice());

    const repe_word = try decodeInstruction(0x00401002, &.{ 0xF3, 0x66, 0xAF });
    try std.testing.expectEqual(highway.Width.bits16, repe_word.width);
    try std.testing.expect(repe_word.repeated);
    try std.testing.expect(!repe_word.repeat_not_equal);
    try std.testing.expectEqualStrings("repe scasw", repe_word.textSlice());

    const single_dword = try decodeInstruction(0x00401005, &.{0xAF});
    try std.testing.expectEqual(highway.Width.bits32, single_dword.width);
    try std.testing.expect(!single_dword.repeated);
    try std.testing.expectEqualStrings("scasd", single_dword.textSlice());
}

test "raw PE decodes CMPS widths, source segments, and repeat conditions" {
    const repne_byte = try decodeInstruction(0x00401000, &.{ 0xF2, 0xA6 });
    try std.testing.expectEqual(RawOp.string_cmps, repne_byte.op);
    try std.testing.expectEqual(highway.Width.bits8, repne_byte.width);
    try std.testing.expect(repne_byte.repeated);
    try std.testing.expect(repne_byte.repeat_not_equal);
    try std.testing.expectEqualStrings("repne cmpsb", repne_byte.textSlice());

    const repe_word = try decodeInstruction(0x00401002, &.{ 0xF3, 0x66, 0xA7 });
    try std.testing.expectEqual(highway.Width.bits16, repe_word.width);
    try std.testing.expect(repe_word.repeated);
    try std.testing.expect(!repe_word.repeat_not_equal);
    try std.testing.expectEqualStrings("repe cmpsw", repe_word.textSlice());

    const source_override = try decodeInstruction(0x00401005, &.{ 0x64, 0xA6 });
    try std.testing.expectEqual(scaffold.SegmentOverride.fs, source_override.segment_override.?);
    try std.testing.expect(!source_override.repeated);
    try std.testing.expectEqualStrings("cmpsb", source_override.textSlice());
}

test "raw PE decodes CLD and STD direction controls" {
    const clear = try decodeInstruction(0x00401000, &.{0xFC});
    try std.testing.expectEqual(RawOp.clear_direction_flag, clear.op);
    try std.testing.expectEqualStrings("cld", clear.textSlice());
    try std.testing.expectEqualStrings("FLAGS/CLD", clear.isa_path);

    const set = try decodeInstruction(0x00401001, &.{0xFD});
    try std.testing.expectEqual(RawOp.set_direction_flag, set.op);
    try std.testing.expectEqualStrings("std", set.textSlice());
    try std.testing.expectEqualStrings("FLAGS/STD", set.isa_path);
}

test "raw PE decodes MOVZX and MOVSX source widths separately from destinations" {
    const zero_extend_word = try decodeInstruction(0x00401000, &.{ 0x0F, 0xB7, 0x00 });
    try std.testing.expectEqual(RawOp.mov_extend, zero_extend_word.op);
    try std.testing.expectEqual(highway.Width.bits32, zero_extend_word.width);
    try std.testing.expectEqual(highway.Width.bits16, zero_extend_word.source_width);
    try std.testing.expect(!zero_extend_word.sign_extend);

    const sign_extend_byte = try decodeInstruction(0x00401003, &.{ 0x0F, 0xBE, 0xC4 });
    try std.testing.expectEqual(highway.Width.bits8, sign_extend_byte.source_width);
    try std.testing.expect(sign_extend_byte.sign_extend);
    try std.testing.expect(sign_extend_byte.byte_rm_register.?.high);

    const invalid_same_width = try decodeInstruction(0x00401006, &.{ 0x66, 0x0F, 0xBF, 0xC1 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, invalid_same_width.status);
}

test "raw PE decodes accumulator XCHG register forms with operand width" {
    const xchg_esp = try decodeInstruction(0x00401000, &.{0x94});
    try std.testing.expectEqual(RawOp.xchg_eax_reg, xchg_esp.op);
    try std.testing.expectEqual(Register.esp, xchg_esp.register.?);
    try std.testing.expectEqual(highway.Width.bits32, xchg_esp.width);

    const xchg_cx = try decodeInstruction(0x00401001, &.{ 0x66, 0x91 });
    try std.testing.expectEqual(Register.ecx, xchg_cx.register.?);
    try std.testing.expectEqual(highway.Width.bits16, xchg_cx.width);
}

test "raw PE decodes register and memory XCHG as supported forms" {
    const byte_regs = try decodeInstruction(0x00401100, &.{ 0x86, 0xE0 });
    try std.testing.expectEqual(RawOp.xchg_rm, byte_regs.op);
    try std.testing.expectEqual(DecodeStatus.executable, byte_regs.status);
    try std.testing.expectEqual(ByteRegister{ .base = .eax }, byte_regs.byte_rm_register.?);
    try std.testing.expectEqual(ByteRegister{ .base = .eax, .high = true }, byte_regs.byte_register.?);

    const word_regs = try decodeInstruction(0x00401102, &.{ 0x66, 0x87, 0xC1 });
    try std.testing.expectEqual(RawOp.xchg_rm, word_regs.op);
    try std.testing.expectEqual(DecodeStatus.executable, word_regs.status);
    try std.testing.expectEqual(highway.Width.bits16, word_regs.width);

    const memory = try decodeInstruction(0x00401105, &.{ 0x87, 0x01 });
    try std.testing.expectEqual(RawOp.xchg_rm, memory.op);
    try std.testing.expectEqual(DecodeStatus.executable, memory.status);
    try std.testing.expectEqual(@as(u8, 2), memory.len);
    try std.testing.expectEqual(highway.Width.bits32, memory.width);
}

test "raw PE decodes PUSHF and POPF with operand-size overrides" {
    const pushfd = try decodeInstruction(0x00401000, &.{0x9C});
    try std.testing.expectEqual(RawOp.push_flags, pushfd.op);
    try std.testing.expectEqual(highway.Width.bits32, pushfd.width);
    try std.testing.expectEqualStrings("PUSH/PUSHFD.inc", pushfd.isa_path);

    const popfw = try decodeInstruction(0x00401001, &.{ 0x66, 0x9D });
    try std.testing.expectEqual(RawOp.pop_flags, popfw.op);
    try std.testing.expectEqual(highway.Width.bits16, popfw.width);

    const cpuid = try decodeInstruction(0x00401003, &.{ 0x0F, 0xA2 });
    try std.testing.expectEqual(RawOp.cpuid, cpuid.op);
    try std.testing.expectEqual(DecodeStatus.executable, cpuid.status);
    try std.testing.expectEqualStrings("CPU/CPUID.inc", cpuid.isa_path);
}

test "raw PE decodes PUSHA and POPA at both operand widths" {
    const pushad = try decodeInstruction(0x00401000, &.{0x60});
    try std.testing.expectEqual(RawOp.pusha, pushad.op);
    try std.testing.expectEqual(DecodeStatus.executable, pushad.status);
    try std.testing.expectEqual(highway.Width.bits32, pushad.width);
    try std.testing.expectEqualStrings("pushad", pushad.textSlice());

    const popa = try decodeInstruction(0x00401001, &.{ 0x66, 0x61 });
    try std.testing.expectEqual(RawOp.popa, popa.op);
    try std.testing.expectEqual(DecodeStatus.executable, popa.status);
    try std.testing.expectEqual(highway.Width.bits16, popa.width);
    try std.testing.expectEqualStrings("popa", popa.textSlice());
}

test "raw PE decodes immediate byte writes to low and high legacy registers" {
    const mov_ah = try decodeInstruction(0x00401000, &.{ 0xB4, 0x7F });
    try std.testing.expectEqual(RawOp.mov_byte_reg_imm, mov_ah.op);
    try std.testing.expectEqual(DecodeStatus.executable, mov_ah.status);
    try std.testing.expectEqual(@as(u8, 0x7F), @as(u8, @truncate(mov_ah.immediate)));
    try std.testing.expect(mov_ah.byte_register.?.high);
    try std.testing.expectEqualStrings("mov ah, 0x7F", mov_ah.textSlice());
}

test "TEST register and memory forms decode as flag-only AND" {
    const reg_test = try decodeInstruction(0x00401000, &.{ 0x85, 0xC8 });
    try std.testing.expectEqual(RawOp.binary, reg_test.op);
    try std.testing.expectEqual(DecodeStatus.executable, reg_test.status);
    try std.testing.expectEqual(highway.BinaryOp.test_bits, reg_test.binary_op.?);
    try std.testing.expectEqual(highway.Width.bits32, reg_test.width);
    try std.testing.expectEqualStrings("TEST/TEST.inc", reg_test.isa_path);

    const byte_test = try decodeInstruction(0x00401002, &.{ 0x84, 0xE5 });
    try std.testing.expectEqual(highway.Width.bits8, byte_test.width);
    try std.testing.expect(byte_test.byte_register.?.high);
    try std.testing.expect(byte_test.byte_rm_register.?.high);

    const word_test = try decodeInstruction(0x00401004, &.{ 0x66, 0x85, 0xC8 });
    try std.testing.expectEqual(highway.Width.bits16, word_test.width);

    const group3_memory = try decodeInstruction(0x00401007, &.{ 0xF6, 0x40, 0x70, 0x02 });
    try std.testing.expectEqual(RawOp.binary_immediate, group3_memory.op);
    try std.testing.expectEqual(highway.BinaryOp.test_bits, group3_memory.binary_op.?);
    try std.testing.expectEqual(highway.Width.bits8, group3_memory.width);
    try std.testing.expectEqual(@as(u32, 2), group3_memory.immediate);
}

test "TEST accumulator-immediate forms decode with byte word and dword widths" {
    const byte_test = try decodeInstruction(0x00401000, &.{ 0xA8, 0x80 });
    try std.testing.expectEqual(RawOp.binary_immediate, byte_test.op);
    try std.testing.expectEqual(DecodeStatus.executable, byte_test.status);
    try std.testing.expectEqual(highway.BinaryOp.test_bits, byte_test.binary_op.?);
    try std.testing.expectEqual(highway.Width.bits8, byte_test.width);
    try std.testing.expectEqual(@as(u32, 0x80), byte_test.immediate);
    try std.testing.expectEqual(@as(u8, 2), byte_test.len);

    const word_test = try decodeInstruction(0x00401002, &.{ 0x66, 0xA9, 0x02, 0x91 });
    try std.testing.expectEqual(highway.Width.bits16, word_test.width);
    try std.testing.expectEqual(@as(u32, 0x9102), word_test.immediate);
    try std.testing.expectEqual(@as(u8, 4), word_test.len);

    const dword_test = try decodeInstruction(0x00401006, &.{ 0xA9, 0x78, 0x56, 0x34, 0x12 });
    try std.testing.expectEqual(highway.Width.bits32, dword_test.width);
    try std.testing.expectEqual(@as(u32, 0x12345678), dword_test.immediate);
    try std.testing.expectEqual(@as(u8, 5), dword_test.len);
}

test "F7 Group3 decodes NEG, NOT, MUL, DIV and IDIV" {
    const word_test = try decodeInstruction(0x00401000, &.{ 0x66, 0xF7, 0x45, 0x0C, 0x00, 0x01 });
    try std.testing.expectEqual(RawOp.binary_immediate, word_test.op);
    try std.testing.expectEqual(DecodeStatus.executable, word_test.status);
    try std.testing.expectEqual(highway.BinaryOp.test_bits, word_test.binary_op.?);
    try std.testing.expectEqual(highway.Width.bits16, word_test.width);
    try std.testing.expectEqual(@as(u32, 0x100), word_test.immediate);
    try std.testing.expectEqual(@as(u8, 6), word_test.len);

    const neg_esi = try decodeInstruction(0x00401000, &.{ 0xF7, 0xDE });
    try std.testing.expectEqual(RawOp.group3_neg, neg_esi.op);
    try std.testing.expectEqual(DecodeStatus.executable, neg_esi.status);
    try std.testing.expectEqualStrings("NEG/NEG.inc", neg_esi.isa_path);

    const neg_memory = try decodeInstruction(0x00401002, &.{ 0xF7, 0x18 });
    try std.testing.expectEqual(RawOp.group3_neg, neg_memory.op);
    try std.testing.expectEqual(DecodeStatus.executable, neg_memory.status);

    const neg_word = try decodeInstruction(0x00401004, &.{ 0x66, 0xF7, 0xD8 });
    try std.testing.expectEqual(RawOp.group3_neg, neg_word.op);
    try std.testing.expectEqual(highway.Width.bits16, neg_word.width);

    const not_esi = try decodeInstruction(0x00401008, &.{ 0xF7, 0xD6 });
    try std.testing.expectEqual(RawOp.group3_not, not_esi.op);
    try std.testing.expectEqual(DecodeStatus.executable, not_esi.status);
    try std.testing.expectEqualStrings("NOT/NOT.inc", not_esi.isa_path);

    const not_word = try decodeInstruction(0x00401002, &.{ 0x66, 0xF7, 0x10 });
    try std.testing.expectEqual(RawOp.group3_not, not_word.op);
    try std.testing.expectEqual(highway.Width.bits16, not_word.width);

    const multiply = try decodeInstruction(0x00401005, &.{ 0xF7, 0xE6 });
    try std.testing.expectEqual(RawOp.group3_mul, multiply.op);
    try std.testing.expectEqual(DecodeStatus.executable, multiply.status);

    const divide = try decodeInstruction(0x00401007, &.{ 0xF7, 0xF1 });
    try std.testing.expectEqual(RawOp.group3_div, divide.op);
    try std.testing.expectEqual(DecodeStatus.executable, divide.status);
    try std.testing.expectEqual(highway.Width.bits32, divide.width);

    const divide_word = try decodeInstruction(0x00401009, &.{ 0x66, 0xF7, 0xF1 });
    try std.testing.expectEqual(RawOp.group3_div, divide_word.op);
    try std.testing.expectEqual(highway.Width.bits16, divide_word.width);

    const signed_divide = try decodeInstruction(0x0040100C, &.{ 0xF7, 0xF9 });
    try std.testing.expectEqual(RawOp.group3_idiv, signed_divide.op);
    try std.testing.expectEqual(DecodeStatus.executable, signed_divide.status);
    try std.testing.expectEqual(highway.Width.bits32, signed_divide.width);
    try std.testing.expectEqualStrings("idiv", signed_divide.mnemonic);
    try std.testing.expectEqualStrings("DIV/DIV.inc", signed_divide.isa_path);

    const signed_divide_word = try decodeInstruction(0x0040100E, &.{ 0x66, 0xF7, 0xF9 });
    try std.testing.expectEqual(RawOp.group3_idiv, signed_divide_word.op);
    try std.testing.expectEqual(highway.Width.bits16, signed_divide_word.width);
}

test "F6 Group3 decodes byte NEG, NOT and MUL, including high-byte registers" {
    const neg_ah = try decodeInstruction(0x00401000, &.{ 0xF6, 0xDC });
    try std.testing.expectEqual(RawOp.group3_neg, neg_ah.op);
    try std.testing.expectEqual(DecodeStatus.executable, neg_ah.status);
    try std.testing.expectEqual(highway.Width.bits8, neg_ah.width);
    try std.testing.expect(neg_ah.byte_rm_register.?.high);
    try std.testing.expectEqualStrings("ah", neg_ah.textSlice()[4..]);
    try std.testing.expectEqualStrings("NEG/NEG.inc", neg_ah.isa_path);

    const not_cl = try decodeInstruction(0x00401002, &.{ 0xF6, 0xD1 });
    try std.testing.expectEqual(RawOp.group3_not, not_cl.op);
    try std.testing.expectEqual(DecodeStatus.executable, not_cl.status);
    try std.testing.expectEqualStrings("NOT/NOT.inc", not_cl.isa_path);

    const neg_memory = try decodeInstruction(0x00401004, &.{ 0xF6, 0x58, 0x04 });
    try std.testing.expectEqual(RawOp.group3_neg, neg_memory.op);
    try std.testing.expectEqual(DecodeStatus.executable, neg_memory.status);
    try std.testing.expectEqual(highway.Width.bits8, neg_memory.width);

    const multiply = try decodeInstruction(0x00401007, &.{ 0xF6, 0xE1 });
    try std.testing.expectEqual(RawOp.group3_mul, multiply.op);
    try std.testing.expectEqual(DecodeStatus.executable, multiply.status);
}

test "LEAVE decodes with stack operand width" {
    const leave32 = try decodeInstruction(0x00401000, &.{0xC9});
    try std.testing.expectEqual(RawOp.leave, leave32.op);
    try std.testing.expectEqual(highway.Width.bits32, leave32.width);
    try std.testing.expectEqualStrings("CALL-RET/LEAVE.inc", leave32.isa_path);

    const leave16 = try decodeInstruction(0x00401001, &.{ 0x66, 0xC9 });
    try std.testing.expectEqual(RawOp.leave, leave16.op);
    try std.testing.expectEqual(highway.Width.bits16, leave16.width);
}

test "CWD and CDQ decode with accumulator width selected by operand-size prefix" {
    const cdq = try decodeInstruction(0x00401000, &.{0x99});
    try std.testing.expectEqual(RawOp.sign_extend_accumulator, cdq.op);
    try std.testing.expectEqual(DecodeStatus.executable, cdq.status);
    try std.testing.expectEqual(highway.Width.bits32, cdq.width);
    try std.testing.expectEqualStrings("cdq", cdq.mnemonic);
    try std.testing.expectEqual(@as(u8, 1), cdq.len);

    const cwd = try decodeInstruction(0x00401001, &.{ 0x66, 0x99 });
    try std.testing.expectEqual(RawOp.sign_extend_accumulator, cwd.op);
    try std.testing.expectEqual(DecodeStatus.executable, cwd.status);
    try std.testing.expectEqual(highway.Width.bits16, cwd.width);
    try std.testing.expectEqualStrings("cwd", cwd.mnemonic);
    try std.testing.expectEqual(@as(u8, 2), cwd.len);
}

test "RET immediate decodes its fixed 16-bit stack adjustment" {
    const plain = try decodeInstruction(0x00401000, &.{0xC3});
    try std.testing.expectEqual(RawOp.ret, plain.op);
    try std.testing.expectEqual(@as(u32, 0), plain.immediate);

    const cleaned = try decodeInstruction(0x00401001, &.{ 0xC2, 0x08, 0x00 });
    try std.testing.expectEqual(RawOp.ret, cleaned.op);
    try std.testing.expectEqual(DecodeStatus.executable, cleaned.status);
    try std.testing.expectEqual(@as(u32, 8), cleaned.immediate);
    try std.testing.expectEqual(@as(u8, 3), cleaned.len);
}

test "0F AF decodes two-operand signed multiply at selected width" {
    const dword = try decodeInstruction(0x00401000, &.{ 0x0F, 0xAF, 0xC1 });
    try std.testing.expectEqual(RawOp.imul_rm, dword.op);
    try std.testing.expectEqual(DecodeStatus.executable, dword.status);
    try std.testing.expectEqual(Register.eax, dword.register.?);
    try std.testing.expectEqual(highway.Width.bits32, dword.width);

    const word = try decodeInstruction(0x00401003, &.{ 0x66, 0x0F, 0xAF, 0xC1 });
    try std.testing.expectEqual(RawOp.imul_rm, word.op);
    try std.testing.expectEqual(highway.Width.bits16, word.width);
}

test "69 and 6B decode three-operand signed multiply and sign-extend imm8" {
    const dword = try decodeInstruction(0x00401000, &.{ 0x6B, 0xC1, 0xFE });
    try std.testing.expectEqual(RawOp.imul_immediate, dword.op);
    try std.testing.expectEqual(DecodeStatus.executable, dword.status);
    try std.testing.expectEqual(Register.eax, dword.register.?);
    try std.testing.expectEqual(Rm32{ .reg = .ecx }, dword.operand.?);
    try std.testing.expectEqual(highway.Width.bits32, dword.width);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFE), dword.immediate);

    const word = try decodeInstruction(0x00401003, &.{ 0x66, 0x69, 0xC1, 0xFE, 0xFF });
    try std.testing.expectEqual(RawOp.imul_immediate, word.op);
    try std.testing.expectEqual(highway.Width.bits16, word.width);
    try std.testing.expectEqual(@as(u32, 0xFFFE), word.immediate);
}

test "accumulator-immediate ALU opcodes decode operation and operand width" {
    const add_dword = try decodeInstruction(0x00401000, &.{ 0x05, 0x34, 0x12, 0x00, 0x00 });
    try std.testing.expectEqual(RawOp.binary_immediate, add_dword.op);
    try std.testing.expectEqual(highway.BinaryOp.add, add_dword.binary_op.?);
    try std.testing.expectEqual(highway.Width.bits32, add_dword.width);
    try std.testing.expectEqual(@as(u32, 0x1234), add_dword.immediate);

    const sub_byte = try decodeInstruction(0x00401005, &.{ 0x2C, 0x07 });
    try std.testing.expectEqual(highway.BinaryOp.sub, sub_byte.binary_op.?);
    try std.testing.expectEqual(highway.Width.bits8, sub_byte.width);
    try std.testing.expectEqual(@as(u32, 7), sub_byte.immediate);
}

test "FS segment prefixes remain attached to explicit memory operands" {
    const push_exception_list = try decodeInstruction(0x00401000, &.{ 0x64, 0xFF, 0x35, 0, 0, 0, 0 });
    try std.testing.expectEqual(RawOp.group5_push, push_exception_list.op);
    try std.testing.expectEqual(SegmentOverride.fs, push_exception_list.segment_override.?);

    const set_exception_list = try decodeInstruction(0x00401007, &.{ 0x64, 0xA3, 0, 0, 0, 0 });
    try std.testing.expectEqual(RawOp.mov_rm, set_exception_list.op);
    try std.testing.expectEqual(SegmentOverride.fs, set_exception_list.segment_override.?);
}

test "C6 and C7 decode MOV immediate destination widths" {
    const byte_mov = try decodeInstruction(0x00401000, &.{ 0xC6, 0x45, 0xFC, 0x7A });
    try std.testing.expectEqual(RawOp.mov_immediate_rm, byte_mov.op);
    try std.testing.expectEqual(highway.Width.bits8, byte_mov.width);
    try std.testing.expectEqual(@as(u32, 0x7A), byte_mov.immediate);

    const dword_mov = try decodeInstruction(0x00401004, &.{ 0xC7, 0x45, 0xFC, 0xFE, 0xFF, 0xFF, 0xFF });
    try std.testing.expectEqual(RawOp.mov_immediate_rm, dword_mov.op);
    try std.testing.expectEqual(highway.Width.bits32, dword_mov.width);
    try std.testing.expectEqual(std.math.maxInt(u32) - 1, dword_mov.immediate);
}

test "accumulator MOV moffs forms decode with direction and width" {
    const load32 = try decodeInstruction(0x00401000, &.{ 0xA1, 0x00, 0x20, 0x40, 0x00 });
    try std.testing.expectEqual(RawOp.mov_rm, load32.op);
    try std.testing.expectEqual(DecodeStatus.executable, load32.status);
    try std.testing.expectEqual(highway.Width.bits32, load32.width);
    try std.testing.expectEqualStrings("mov eax, [0x00402000]", load32.textSlice());
    switch (load32.operand.?) {
        .mem => |mem| try std.testing.expectEqual(@as(u32, 0x00402000), mem.absolute.?),
        .reg => return error.ExpectedMemoryOperand,
    }

    const store8 = try decodeInstruction(0x00401005, &.{ 0xA2, 0x01, 0x20, 0x40, 0x00 });
    try std.testing.expectEqual(RawOp.mov_rm, store8.op);
    try std.testing.expectEqual(highway.Width.bits8, store8.width);
    try std.testing.expectEqualStrings("mov [0x00402001], al", store8.textSlice());
}

test "short conditional branches retain their condition and signed target" {
    const branch = try decodeInstruction(0x00401000, &.{ 0x74, 0xFE });
    try std.testing.expectEqual(RawOp.jcc_rel, branch.op);
    try std.testing.expectEqual(DecodeStatus.executable, branch.status);
    try std.testing.expectEqual(ControlKind.conditional_jump, branch.control);
    try std.testing.expectEqual(@as(u4, 4), branch.condition);
    try std.testing.expectEqual(@as(u32, 0x00401000), branch.target);
    try std.testing.expectEqualStrings("je 0x00401000", branch.textSlice());
}

test "LEA decodes a SIB effective address without a memory access" {
    const lea_inst = try decodeInstruction(0x00401000, &.{ 0x8D, 0x74, 0x24, 0x10 });
    try std.testing.expectEqual(RawOp.lea, lea_inst.op);
    try std.testing.expectEqual(DecodeStatus.executable, lea_inst.status);
    try std.testing.expectEqual(Register.esi, lea_inst.register.?);
    try std.testing.expectEqualStrings("lea esi, [esp+0x10]", lea_inst.textSlice());
}

test "Group1 immediates and LOCK decode through shared classification" {
    const locked = try decodeInstruction(0x00402000, &.{ 0xF0, 0x83, 0x28, 0x01 });
    try std.testing.expectEqual(RawOp.binary_immediate, locked.op);
    try std.testing.expectEqual(highway.BinaryOp.sub, locked.binary_op.?);
    try std.testing.expect(locked.locked);
    try std.testing.expectEqual(@as(u32, 1), locked.immediate);
}

test "Group2 decodes immediate, CL, and signed arithmetic shifts" {
    const shl = try decodeInstruction(0x00401000, &.{ 0xC1, 0xE0, 0x08 });
    try std.testing.expectEqual(RawOp.group2_shift, shl.op);
    try std.testing.expectEqual(DecodeStatus.executable, shl.status);
    try std.testing.expectEqualStrings("shl eax, 8", shl.textSlice());
    try std.testing.expectEqual(@as(u32, 8), shl.immediate);
    try std.testing.expect(!shl.shift_from_cl);

    const sar = try decodeInstruction(0x00401003, &.{ 0xC1, 0x7D, 0x08, 0x08 });
    try std.testing.expectEqual(RawOp.group2_shift, sar.op);
    try std.testing.expectEqualStrings("sar [ebp+0x8], 8", sar.textSlice());
    try std.testing.expectEqual(@as(u3, 7), sar.modrm.?.reg);

    const rcl = try decodeInstruction(0x00401007, &.{ 0xD3, 0xD0 });
    try std.testing.expectEqual(RawOp.group2_shift, rcl.op);
    try std.testing.expectEqualStrings("rcl eax, cl", rcl.textSlice());
    try std.testing.expect(rcl.shift_from_cl);
}

test "SETcc decodes condition codes and byte register or memory destinations" {
    const set_equal = try decodeInstruction(0x00401000, &.{ 0x0F, 0x94, 0xC0 });
    try std.testing.expectEqual(RawOp.setcc, set_equal.op);
    try std.testing.expectEqual(DecodeStatus.executable, set_equal.status);
    try std.testing.expectEqual(@as(u4, 4), set_equal.condition);
    try std.testing.expectEqualStrings("sete al", set_equal.textSlice());

    const set_not_equal = try decodeInstruction(0x00401003, &.{ 0x0F, 0x95, 0x45, 0xFC });
    try std.testing.expectEqual(RawOp.setcc, set_not_equal.op);
    try std.testing.expectEqualStrings("setne [ebp-0x4]", set_not_equal.textSlice());
    try std.testing.expectEqual(highway.Width.bits8, set_not_equal.width);
}

test "multi-byte NOP decodes addressing bytes without memory semantics" {
    const bytes = [_]u8{ 0x0F, 0x1F, 0x44, 0x00, 0x00 };
    const decoded = try decodeInstruction(0x1000, &bytes);
    try std.testing.expectEqual(RawOp.nop, decoded.op);
    try std.testing.expectEqual(DecodeStatus.executable, decoded.status);
    try std.testing.expectEqual(@as(u8, 5), decoded.len);
    try std.testing.expectEqual(@as(?u32, null), decoded.target);
}

test "CMOVcc decodes condition and register or memory source" {
    const register_source = try decodeInstruction(0x00401000, &.{ 0x0F, 0x4F, 0xC1 });
    try std.testing.expectEqual(RawOp.cmovcc, register_source.op);
    try std.testing.expectEqual(DecodeStatus.executable, register_source.status);
    try std.testing.expectEqual(Register.eax, register_source.register.?);
    try std.testing.expectEqual(@as(u4, 0xF), register_source.condition);
    try std.testing.expectEqualStrings("cmovg eax, ecx", register_source.textSlice());

    const memory_source = try decodeInstruction(0x00401003, &.{ 0x66, 0x0F, 0x44, 0x45, 0xFC });
    try std.testing.expectEqual(RawOp.cmovcc, memory_source.op);
    try std.testing.expectEqual(highway.Width.bits16, memory_source.width);
    try std.testing.expectEqualStrings("cmove ax, [ebp-0x4]", memory_source.textSlice());
}

test "near conditional branches decode two-byte rel32 encodings" {
    const branch = try decodeInstruction(0x00401000, &.{ 0x0F, 0x84, 0x05, 0, 0, 0 });
    try std.testing.expectEqual(RawOp.jcc_rel, branch.op);
    try std.testing.expectEqual(ControlKind.conditional_jump, branch.control);
    try std.testing.expectEqual(@as(u4, 4), branch.condition);
    try std.testing.expectEqual(@as(u32, 0x0040100B), branch.target);
    try std.testing.expectEqual(@as(u8, 6), branch.len);
}

test "legacy INC and DEC register opcodes retain operand width" {
    const increment = try decodeInstruction(0x00401000, &.{0x40});
    try std.testing.expectEqual(RawOp.inc_reg, increment.op);
    try std.testing.expectEqual(Register.eax, increment.register.?);
    try std.testing.expectEqual(highway.Width.bits32, increment.width);

    const decrement = try decodeInstruction(0x00401001, &.{ 0x66, 0x4F });
    try std.testing.expectEqual(RawOp.dec_reg, decrement.op);
    try std.testing.expectEqual(Register.edi, decrement.register.?);
    try std.testing.expectEqual(highway.Width.bits16, decrement.width);
}

test "Group5 INC and DEC memory operands decode as executable" {
    const increment = try decodeInstruction(0x00401000, &.{ 0xFF, 0x46, 0x08 });
    try std.testing.expectEqual(RawOp.group5_inc, increment.op);
    try std.testing.expectEqual(DecodeStatus.executable, increment.status);
    try std.testing.expectEqual(highway.Width.bits32, increment.width);
    try std.testing.expectEqualStrings("inc [esi+0x8]", increment.textSlice());

    const decrement = try decodeInstruction(0x00401003, &.{ 0x66, 0xFF, 0x4D, 0xFC });
    try std.testing.expectEqual(RawOp.group5_dec, decrement.op);
    try std.testing.expectEqual(DecodeStatus.executable, decrement.status);
    try std.testing.expectEqual(highway.Width.bits16, decrement.width);
}

test "Group4 byte INC and DEC decode high-byte registers and memory" {
    const decrement = try decodeInstruction(0x00401000, &.{ 0xFE, 0xCC });
    try std.testing.expectEqual(RawOp.group4_dec, decrement.op);
    try std.testing.expectEqual(DecodeStatus.executable, decrement.status);
    try std.testing.expectEqual(highway.Width.bits8, decrement.width);
    try std.testing.expectEqualStrings("dec ah", decrement.textSlice());
    try std.testing.expect(decrement.byte_rm_register.?.high);

    const increment = try decodeInstruction(0x00401002, &.{ 0xFE, 0x46, 0x08 });
    try std.testing.expectEqual(RawOp.group4_inc, increment.op);
    try std.testing.expectEqual(DecodeStatus.executable, increment.status);
    try std.testing.expectEqual(highway.Width.bits8, increment.width);
    try std.testing.expectEqualStrings("inc [esi+0x8]", increment.textSlice());
}

test "decodes Group5 absolute indirect JMP through global ISA table" {
    validateGlobalIsaCoverage();
    const bytes = [_]u8{ 0xFF, 0x25, 0x00, 0x20, 0x40, 0x00 };
    const inst = try decodeInstruction(0x0041F7A2, &bytes);
    try std.testing.expectEqual(RawOp.group5_jmp, inst.op);
    try std.testing.expectEqual(@as(u8, 6), inst.len);
    try std.testing.expectEqualStrings("jmp", inst.mnemonic);
    try std.testing.expectEqualStrings("JMP/JMP.inc", inst.isa_path);
    try std.testing.expectEqualStrings("jmp [0x00402000]", inst.textSlice());
    switch (inst.operand.?) {
        .mem => |mem| try std.testing.expectEqual(@as(u32, 0x00402000), mem.absolute.?),
        .reg => return error.ExpectedMemoryOperand,
    }
}

test "decodes Group5 absolute indirect CALL and PUSH" {
    const call_bytes = [_]u8{ 0xFF, 0x15, 0x08, 0x20, 0x40, 0x00 };
    const call = try decodeInstruction(0x00401000, &call_bytes);
    try std.testing.expectEqual(RawOp.group5_call, call.op);
    try std.testing.expectEqualStrings("CALL-RET/CALL.inc", call.isa_path);

    const push_bytes = [_]u8{ 0xFF, 0x35, 0x0C, 0x20, 0x40, 0x00 };
    const push = try decodeInstruction(0x00401006, &push_bytes);
    try std.testing.expectEqual(RawOp.group5_push, push.op);
    try std.testing.expectEqualStrings("PUSH/PUSH.inc", push.isa_path);
}

test "x87 PE startup subset decodes memory and register forms with full lengths" {
    const fld_qword = try decodeInstruction(0x1000, &.{ 0xDD, 0x05, 0x70, 0xC4, 0x00, 0x10 });
    try std.testing.expectEqual(RawOp.x87, fld_qword.op);
    try std.testing.expectEqual(DecodeStatus.executable, fld_qword.status);
    try std.testing.expectEqual(@as(u8, 6), fld_qword.len);
    try std.testing.expectEqualStrings("fld", fld_qword.mnemonic);
    try std.testing.expectEqual(@as(u3, 0), fld_qword.modrm.?.reg);

    const fdiv = try decodeInstruction(0x1006, &.{ 0xDC, 0x75, 0xF0 });
    try std.testing.expectEqual(RawOp.x87, fdiv.op);
    try std.testing.expectEqual(DecodeStatus.executable, fdiv.status);
    try std.testing.expectEqual(@as(u8, 3), fdiv.len);
    try std.testing.expectEqualStrings("fdiv", fdiv.mnemonic);

    const fnstsw_ax = try decodeInstruction(0x1009, &.{ 0xDF, 0xE0 });
    try std.testing.expectEqual(RawOp.x87, fnstsw_ax.op);
    try std.testing.expectEqual(DecodeStatus.executable, fnstsw_ax.status);
    try std.testing.expectEqualStrings("fnstsw", fnstsw_ax.mnemonic);

    const unimplemented = try decodeInstruction(0x100B, &.{ 0xD8, 0xC0 });
    try std.testing.expectEqual(RawOp.recognized_unimplemented, unimplemented.op);
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, unimplemented.status);
    try std.testing.expectEqual(@as(u8, 2), unimplemented.len);

    const fwait = try decodeInstruction(0x100D, &.{0x9B});
    try std.testing.expectEqual(RawOp.nop, fwait.op);
    try std.testing.expectEqual(DecodeStatus.executable, fwait.status);
    try std.testing.expectEqual(@as(u8, 1), fwait.len);
    try std.testing.expectEqualStrings("fwait", fwait.mnemonic);

    const fnstcw = try decodeInstruction(0x100E, &.{ 0xD9, 0x7D, 0x20 });
    try std.testing.expectEqual(RawOp.x87, fnstcw.op);
    try std.testing.expectEqual(DecodeStatus.executable, fnstcw.status);
    try std.testing.expectEqual(@as(u8, 3), fnstcw.len);
    try std.testing.expectEqualStrings("fnstcw", fnstcw.mnemonic);

    const fistp = try decodeInstruction(0x1011, &.{ 0xDB, 0x9D, 0x24, 0xFF, 0xFF, 0xFF });
    try std.testing.expectEqual(RawOp.x87, fistp.op);
    try std.testing.expectEqual(DecodeStatus.executable, fistp.status);
    try std.testing.expectEqual(@as(u8, 6), fistp.len);
    try std.testing.expectEqualStrings("fistp", fistp.mnemonic);
}

test "x87 DE pop arithmetic and double-pop decode precisely" {
    const fdivp = try decodeInstruction(0x1000, &.{ 0xDE, 0xF9 });
    try std.testing.expectEqual(DecodeStatus.executable, fdivp.status);
    try std.testing.expectEqualStrings("fdivp", fdivp.mnemonic);

    const fcompp = try decodeInstruction(0x1002, &.{ 0xDE, 0xD9 });
    try std.testing.expectEqual(DecodeStatus.executable, fcompp.status);
    try std.testing.expectEqualStrings("fcompp", fcompp.mnemonic);

    const reserved_group = try decodeInstruction(0x1004, &.{ 0xDE, 0xD0 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, reserved_group.status);
}

test "x87 compare-to-EFLAGS forms decode with their pop behavior" {
    const fucomi = try decodeInstruction(0x1000, &.{ 0xDB, 0xE9 });
    try std.testing.expectEqual(DecodeStatus.executable, fucomi.status);
    try std.testing.expectEqualStrings("fucomi", fucomi.mnemonic);

    const fcomi = try decodeInstruction(0x1002, &.{ 0xDB, 0xF1 });
    try std.testing.expectEqual(DecodeStatus.executable, fcomi.status);
    try std.testing.expectEqualStrings("fcomi", fcomi.mnemonic);

    const fucomip = try decodeInstruction(0x1004, &.{ 0xDF, 0xE9 });
    try std.testing.expectEqual(DecodeStatus.executable, fucomip.status);
    try std.testing.expectEqualStrings("fucomip", fucomip.mnemonic);

    const fcomip = try decodeInstruction(0x1006, &.{ 0xDF, 0xF1 });
    try std.testing.expectEqual(DecodeStatus.executable, fcomip.status);
    try std.testing.expectEqualStrings("fcomip", fcomip.mnemonic);
}

test "SAHF decodes as an executable flag transfer" {
    const sahf = try decodeInstruction(0x1000, &.{0x9E});
    try std.testing.expectEqual(RawOp.sahf, sahf.op);
    try std.testing.expectEqual(DecodeStatus.executable, sahf.status);
    try std.testing.expectEqual(@as(u8, 1), sahf.len);
    try std.testing.expectEqualStrings("sahf", sahf.mnemonic);
}

test "operand-size override MOV immediate consumes a 16-bit immediate" {
    const decoded = try decodeInstruction(0x00401000, &.{ 0x66, 0xB8, 0x01, 0x00, 0xF6, 0xC2, 0x08 });
    try std.testing.expectEqual(RawOp.mov_reg_imm, decoded.op);
    try std.testing.expectEqual(DecodeStatus.executable, decoded.status);
    try std.testing.expectEqual(@as(u8, 4), decoded.len);
    try std.testing.expectEqual(highway.Width.bits16, decoded.width);
    try std.testing.expectEqual(@as(u32, 1), decoded.immediate);
    try std.testing.expectEqualStrings("ax", reg16Name(decoded.register.?));
}

test "PE32 effective address arithmetic wraps before guest range validation" {
    var regs: reg_map.RegisterFile = .{};
    regs.eax = 0x0201_DA60;
    regs.ebp = 0xFE53_EE38;
    const address = EffectiveAddress{
        .base = .eax,
        .index = .ebp,
        .scale = 1,
        .displacement = -4,
    };
    try std.testing.expectEqual(@as(?u32, 0x0055_C894), address.resolve(&regs));
}

test "PE32 operand formatting handles minimum signed displacement" {
    var buffer: [48]u8 = undefined;
    const formatted = try formatRm32(&buffer, .{ .mem = .{
        .base = .eax,
        .displacement = std.math.minInt(i32),
    } });
    try std.testing.expectEqualStrings("[eax-0x80000000]", formatted);
}

test "XADD decodes byte, operand-sized, LOCK, and invalid prefix forms" {
    const byte = try decodeInstruction(0x1000, &.{ 0x0F, 0xC0, 0xE0 }); // xadd al, ah
    try std.testing.expectEqual(RawOp.xadd, byte.op);
    try std.testing.expectEqual(DecodeStatus.executable, byte.status);
    try std.testing.expectEqual(highway.Width.bits8, byte.width);
    try std.testing.expectEqual(@as(u8, 3), byte.len);
    try std.testing.expectEqualStrings("xadd al, ah", byte.textSlice());

    const word = try decodeInstruction(0x1003, &.{ 0x66, 0x0F, 0xC1, 0xC8 }); // xadd ax, cx
    try std.testing.expectEqual(RawOp.xadd, word.op);
    try std.testing.expectEqual(DecodeStatus.executable, word.status);
    try std.testing.expectEqual(highway.Width.bits16, word.width);
    try std.testing.expectEqualStrings("xadd ax, cx", word.textSlice());

    const locked_memory = try decodeInstruction(0x1007, &.{ 0xF0, 0x0F, 0xC1, 0x08 });
    try std.testing.expectEqual(RawOp.xadd, locked_memory.op);
    try std.testing.expectEqual(DecodeStatus.executable, locked_memory.status);
    try std.testing.expect(locked_memory.locked);

    const locked_register = try decodeInstruction(0x100B, &.{ 0xF0, 0x0F, 0xC1, 0xC8 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, locked_register.status);
    try std.testing.expectEqualStrings("LOCK requires a memory destination for XADD", locked_register.unsupported_reason);

    const repeated = try decodeInstruction(0x100F, &.{ 0xF3, 0x0F, 0xC1, 0x08 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, repeated.status);
    try std.testing.expectEqualStrings("REP prefixes are invalid for XADD", repeated.unsupported_reason);
}

test "legacy SSE move decoder records prefix, direction, and vector width" {
    const aligned = try decodeInstruction(0x1000, &.{ 0x0F, 0x28, 0x00 });
    try std.testing.expectEqual(RawOp.sse_move, aligned.op);
    try std.testing.expectEqual(DecodeStatus.executable, aligned.status);
    try std.testing.expectEqual(XmmMoveKind.packed_aligned, aligned.xmm_move_kind.?);
    try std.testing.expect(!aligned.xmm_store);

    const scalar32 = try decodeInstruction(0x1003, &.{ 0xF3, 0x0F, 0x10, 0x08 });
    try std.testing.expectEqual(DecodeStatus.executable, scalar32.status);
    try std.testing.expectEqual(XmmMoveKind.scalar32, scalar32.xmm_move_kind.?);

    const scalar64 = try decodeInstruction(0x1007, &.{ 0xF2, 0x0F, 0x11, 0x08 });
    try std.testing.expectEqual(DecodeStatus.executable, scalar64.status);
    try std.testing.expectEqual(XmmMoveKind.scalar64, scalar64.xmm_move_kind.?);
    try std.testing.expect(scalar64.xmm_store);

    const movd = try decodeInstruction(0x100B, &.{ 0x66, 0x0F, 0x6E, 0xC1 });
    try std.testing.expectEqual(DecodeStatus.executable, movd.status);
    try std.testing.expect(movd.xmm_gpr_transfer);

    const dqa = try decodeInstruction(0x100F, &.{ 0x66, 0x0F, 0x6F, 0x00 });
    try std.testing.expectEqual(DecodeStatus.executable, dqa.status);
    try std.testing.expectEqual(XmmMoveKind.packed_aligned, dqa.xmm_move_kind.?);

    const dqu = try decodeInstruction(0x1013, &.{ 0xF3, 0x0F, 0x6F, 0x00 });
    try std.testing.expectEqual(DecodeStatus.executable, dqu.status);
    try std.testing.expectEqual(XmmMoveKind.packed_unaligned, dqu.xmm_move_kind.?);

    const mmx_qword = try decodeInstruction(0x1017, &.{ 0x0F, 0x6F, 0xC1 });
    try std.testing.expectEqual(DecodeStatus.executable, mmx_qword.status);
    try std.testing.expectEqual(XmmMoveKind.mmx_qword, mmx_qword.xmm_move_kind.?);
    try std.testing.expect(mmx_qword.mmx_form);

    const sse2_qword = try decodeInstruction(0x101A, &.{ 0xF3, 0x0F, 0x7E, 0xC1 });
    try std.testing.expectEqual(DecodeStatus.executable, sse2_qword.status);
    try std.testing.expectEqual(XmmMoveKind.qword_zero_upper, sse2_qword.xmm_move_kind.?);
    try std.testing.expect(!sse2_qword.xmm_store);

    const wrong_qword_prefix = try decodeInstruction(0x101C, &.{ 0xF2, 0x0F, 0x7E, 0xC1 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, wrong_qword_prefix.status);

    const mmx_dword_load = try decodeInstruction(0x101E, &.{ 0x0F, 0x6E, 0xC1 });
    try std.testing.expectEqual(DecodeStatus.executable, mmx_dword_load.status);
    try std.testing.expectEqual(XmmMoveKind.mmx_dword, mmx_dword_load.xmm_move_kind.?);
    try std.testing.expect(mmx_dword_load.mmx_form);

    const mmx_dword_store = try decodeInstruction(0x1021, &.{ 0x0F, 0x7E, 0xC1 });
    try std.testing.expectEqual(DecodeStatus.executable, mmx_dword_store.status);
    try std.testing.expect(mmx_dword_store.xmm_store);
    try std.testing.expectEqualStrings("movd ecx, mm0", mmx_dword_store.textSlice());

    const invalid_lock = try decodeInstruction(0x1024, &.{ 0xF0, 0x0F, 0x28, 0x00 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, invalid_lock.status);
}

test "MMX packed forms and EMMS are distinguished from XMM encodings" {
    const mmx = try decodeInstruction(0x1000, &.{ 0x0F, 0xFD, 0xC1 });
    try std.testing.expectEqual(RawOp.sse_packed, mmx.op);
    try std.testing.expectEqual(DecodeStatus.executable, mmx.status);
    try std.testing.expect(mmx.mmx_form);
    try std.testing.expectEqualStrings("paddw", mmx.mnemonic);

    const xmm = try decodeInstruction(0x1003, &.{ 0x66, 0x0F, 0xFD, 0xC1 });
    try std.testing.expectEqual(DecodeStatus.executable, xmm.status);
    try std.testing.expect(!xmm.mmx_form);

    const emms = try decodeInstruction(0x1007, &.{ 0x0F, 0x77 });
    try std.testing.expectEqual(RawOp.emms, emms.op);
    try std.testing.expectEqual(DecodeStatus.executable, emms.status);

    const invalid_prefix = try decodeInstruction(0x1009, &.{ 0x66, 0x0F, 0x77 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, invalid_prefix.status);
}

test "BSWAP and accumulator sign extension decode by their defined widths" {
    const bswap = try decodeInstruction(0x1000, &.{ 0x0F, 0xC8 });
    try std.testing.expectEqual(RawOp.bswap_reg, bswap.op);
    try std.testing.expectEqual(DecodeStatus.executable, bswap.status);
    try std.testing.expectEqual(Register.eax, bswap.register.?);

    const invalid_bswap_width = try decodeInstruction(0x1002, &.{ 0x66, 0x0F, 0xC8 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, invalid_bswap_width.status);

    const cwde = try decodeInstruction(0x1005, &.{0x98});
    try std.testing.expectEqual(RawOp.sign_extend_accumulator, cwde.op);
    try std.testing.expectEqualStrings("cwde", cwde.mnemonic);
    try std.testing.expectEqual(highway.Width.bits32, cwde.width);

    const cbw = try decodeInstruction(0x1006, &.{ 0x66, 0x98 });
    try std.testing.expectEqualStrings("cbw", cbw.mnemonic);
    try std.testing.expectEqual(highway.Width.bits16, cbw.width);
}

test "packed shuffle prefixes select their specified element groups" {
    const pshufd = try decodeInstruction(0x3400, &.{ 0x66, 0x0F, 0x70, 0xC1, 0x1B });
    try std.testing.expectEqual(DecodeStatus.executable, pshufd.status);
    try std.testing.expectEqual(SsePackedKind.shuffle_dwords, pshufd.sse_packed_kind.?);
    const pshuflw = try decodeInstruction(0x3405, &.{ 0xF2, 0x0F, 0x70, 0xC1, 0x1B });
    try std.testing.expectEqual(DecodeStatus.executable, pshuflw.status);
    try std.testing.expectEqual(SsePackedKind.shuffle_low_words, pshuflw.sse_packed_kind.?);
    const pshufhw = try decodeInstruction(0x340A, &.{ 0xF3, 0x0F, 0x70, 0xC1, 0x1B });
    try std.testing.expectEqual(DecodeStatus.executable, pshufhw.status);
    try std.testing.expectEqual(SsePackedKind.shuffle_high_words, pshufhw.sse_packed_kind.?);
    const pshufw = try decodeInstruction(0x340F, &.{ 0x0F, 0x70, 0xC1, 0x1B });
    try std.testing.expectEqual(DecodeStatus.executable, pshufw.status);
    try std.testing.expectEqual(SsePackedKind.shuffle_mmx_words, pshufw.sse_packed_kind.?);
    try std.testing.expect(pshufw.mmx_form);
    const shufps = try decodeInstruction(0x3413, &.{ 0x0F, 0xC6, 0xC1, 0x1B });
    try std.testing.expectEqual(DecodeStatus.executable, shufps.status);
    try std.testing.expectEqual(SsePackedKind.shuffle_float_dwords, shufps.sse_packed_kind.?);
}

test "PREFETCH hints decode only defined memory forms and SFENCE is exact" {
    const prefetchnta = try decodeInstruction(0x3500, &.{ 0x0F, 0x18, 0x00 });
    try std.testing.expectEqual(RawOp.prefetch, prefetchnta.op);
    try std.testing.expectEqual(DecodeStatus.executable, prefetchnta.status);
    try std.testing.expectEqualStrings("prefetchnta", prefetchnta.mnemonic);

    const prefetcht2 = try decodeInstruction(0x3503, &.{ 0x0F, 0x18, 0x18 });
    try std.testing.expectEqual(DecodeStatus.executable, prefetcht2.status);
    try std.testing.expectEqualStrings("prefetcht2", prefetcht2.mnemonic);

    const invalid_group = try decodeInstruction(0x3506, &.{ 0x0F, 0x18, 0x20 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, invalid_group.status);
    const invalid_register_operand = try decodeInstruction(0x3509, &.{ 0x0F, 0x18, 0xC0 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, invalid_register_operand.status);

    const amd_prefetch = try decodeInstruction(0x350A, &.{ 0x0F, 0x0D, 0x00 });
    try std.testing.expectEqual(RawOp.prefetch, amd_prefetch.op);
    try std.testing.expectEqual(DecodeStatus.executable, amd_prefetch.status);
    try std.testing.expectEqualStrings("prefetch", amd_prefetch.mnemonic);
    const amd_prefetchw = try decodeInstruction(0x350D, &.{ 0x0F, 0x0D, 0x08 });
    try std.testing.expectEqual(DecodeStatus.executable, amd_prefetchw.status);
    try std.testing.expectEqualStrings("prefetchw", amd_prefetchw.mnemonic);
    const invalid_amd_prefetch_group = try decodeInstruction(0x3510, &.{ 0x0F, 0x0D, 0x10 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, invalid_amd_prefetch_group.status);
    const invalid_amd_prefetch_register = try decodeInstruction(0x3513, &.{ 0x0F, 0x0D, 0xC0 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, invalid_amd_prefetch_register.status);

    const sfence = try decodeInstruction(0x350C, &.{ 0x0F, 0xAE, 0xF8 });
    try std.testing.expectEqual(RawOp.sfence, sfence.op);
    try std.testing.expectEqual(DecodeStatus.executable, sfence.status);
    try std.testing.expectEqual(@as(u8, 3), sfence.len);

    const lfence = try decodeInstruction(0x350F, &.{ 0x0F, 0xAE, 0xE8 });
    try std.testing.expectEqual(RawOp.lfence, lfence.op);
    try std.testing.expectEqual(DecodeStatus.executable, lfence.status);
    const mfence = try decodeInstruction(0x3512, &.{ 0x0F, 0xAE, 0xF0 });
    try std.testing.expectEqual(RawOp.mfence, mfence.op);
    try std.testing.expectEqual(DecodeStatus.executable, mfence.status);
    const invalid_fence = try decodeInstruction(0x3515, &.{ 0x0F, 0xAE, 0xF1 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, invalid_fence.status);

    const ldmxcsr = try decodeInstruction(0x3518, &.{ 0x0F, 0xAE, 0x55, 0xEC });
    try std.testing.expectEqual(RawOp.mxcsr_load, ldmxcsr.op);
    try std.testing.expectEqual(DecodeStatus.executable, ldmxcsr.status);
    try std.testing.expectEqual(@as(u8, 4), ldmxcsr.len);
    const stmxcsr = try decodeInstruction(0x351C, &.{ 0x0F, 0xAE, 0x5D, 0xE8 });
    try std.testing.expectEqual(RawOp.mxcsr_store, stmxcsr.op);
    try std.testing.expectEqual(DecodeStatus.executable, stmxcsr.status);

    const prefixed_fence = try decodeInstruction(0x351F, &.{ 0x66, 0x0F, 0xAE, 0xF8 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, prefixed_fence.status);
}

test "3DNow floating arithmetic decodes the trailing selector byte" {
    const pfadd = try decodeInstruction(0x3538, &.{ 0x0F, 0x0F, 0xC1, 0x9E });
    try std.testing.expectEqual(RawOp.sse_packed, pfadd.op);
    try std.testing.expectEqual(DecodeStatus.executable, pfadd.status);
    try std.testing.expectEqual(SsePackedKind.mmx_float_add, pfadd.sse_packed_kind.?);
    try std.testing.expect(pfadd.mmx_form);
    try std.testing.expectEqualStrings("pfadd", pfadd.mnemonic);
    try std.testing.expectEqual(@as(u8, 4), pfadd.len);

    const pfsub = try decodeInstruction(0x353C, &.{ 0x0F, 0x0F, 0xC1, 0x9A });
    try std.testing.expectEqual(DecodeStatus.executable, pfsub.status);
    try std.testing.expectEqual(SsePackedKind.mmx_float_subtract, pfsub.sse_packed_kind.?);

    const pfsubr = try decodeInstruction(0x353E, &.{ 0x0F, 0x0F, 0xC1, 0xAA });
    try std.testing.expectEqual(DecodeStatus.executable, pfsubr.status);
    try std.testing.expectEqualStrings("pfsubr", pfsubr.mnemonic);
    const pi2fd = try decodeInstruction(0x353F, &.{ 0x0F, 0x0F, 0xC1, 0x0D });
    try std.testing.expectEqual(DecodeStatus.executable, pi2fd.status);
    try std.testing.expectEqualStrings("pi2fd", pi2fd.mnemonic);

    const pfmul = try decodeInstruction(0x3540, &.{ 0x0F, 0x0F, 0xC1, 0xB4 });
    try std.testing.expectEqual(DecodeStatus.executable, pfmul.status);
    try std.testing.expectEqual(SsePackedKind.mmx_float_multiply, pfmul.sse_packed_kind.?);

    const pfacc = try decodeInstruction(0x3544, &.{ 0x0F, 0x0F, 0xC1, 0xAE });
    try std.testing.expectEqual(DecodeStatus.executable, pfacc.status);
    try std.testing.expectEqualStrings("pfacc", pfacc.mnemonic);
    const pfcmpge = try decodeInstruction(0x3548, &.{ 0x0F, 0x0F, 0xC1, 0x90 });
    try std.testing.expectEqual(DecodeStatus.executable, pfcmpge.status);
    const pfcmpgt = try decodeInstruction(0x354C, &.{ 0x0F, 0x0F, 0xC1, 0xA0 });
    try std.testing.expectEqual(DecodeStatus.executable, pfcmpgt.status);
    const pfcmpeq = try decodeInstruction(0x3550, &.{ 0x0F, 0x0F, 0xC1, 0xB0 });
    try std.testing.expectEqual(DecodeStatus.executable, pfcmpeq.status);
    const pavgusb = try decodeInstruction(0x3554, &.{ 0x0F, 0x0F, 0xC1, 0xBF });
    try std.testing.expectEqual(DecodeStatus.executable, pavgusb.status);
    try std.testing.expectEqualStrings("pavgusb", pavgusb.mnemonic);
    const pmulhrw = try decodeInstruction(0x3558, &.{ 0x0F, 0x0F, 0xC1, 0xB7 });
    try std.testing.expectEqual(DecodeStatus.executable, pmulhrw.status);
    try std.testing.expectEqualStrings("pmulhrw", pmulhrw.mnemonic);

    const unsupported_selector = try decodeInstruction(0x355C, &.{ 0x0F, 0x0F, 0xC1, 0x96 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, unsupported_selector.status);
    try std.testing.expectEqual(@as(u8, 4), unsupported_selector.len);
}

test "carry flag controls decode with exact mnemonics and reject LOCK" {
    const stc = try decodeInstruction(0x3520, &.{0xF9});
    try std.testing.expectEqual(RawOp.set_carry_flag, stc.op);
    try std.testing.expectEqual(DecodeStatus.executable, stc.status);
    try std.testing.expectEqualStrings("stc", stc.mnemonic);

    const clc = try decodeInstruction(0x3521, &.{0xF8});
    try std.testing.expectEqual(RawOp.clear_carry_flag, clc.op);
    try std.testing.expectEqual(DecodeStatus.executable, clc.status);

    const cmc = try decodeInstruction(0x3522, &.{0xF5});
    try std.testing.expectEqual(RawOp.complement_carry_flag, cmc.op);
    try std.testing.expectEqual(DecodeStatus.executable, cmc.status);

    const invalid_lock = try decodeInstruction(0x3523, &.{ 0xF0, 0xF9 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, invalid_lock.status);
}

test "LAHF decodes as the accumulator-high flags transfer" {
    const lahf = try decodeInstruction(0x3530, &.{0x9F});
    try std.testing.expectEqual(RawOp.lahf, lahf.op);
    try std.testing.expectEqual(DecodeStatus.executable, lahf.status);
    try std.testing.expectEqual(@as(u8, 1), lahf.len);
    try std.testing.expectEqualStrings("lahf", lahf.mnemonic);
}

test "LOOP family decodes signed short branches and address-sized JCXZ" {
    const loopne = try decodeInstruction(0x1000, &.{ 0xE0, 0xFC });
    try std.testing.expectEqual(RawOp.loop_rel, loopne.op);
    try std.testing.expectEqual(DecodeStatus.executable, loopne.status);
    try std.testing.expectEqualStrings("loopne", loopne.mnemonic);
    try std.testing.expectEqual(@as(u32, 0x0FFE), loopne.target);
    try std.testing.expectEqual(ControlKind.conditional_jump, loopne.control);

    const loop = try decodeInstruction(0x2000, &.{ 0xE2, 0x7F });
    try std.testing.expectEqual(DecodeStatus.executable, loop.status);
    try std.testing.expectEqual(@as(u32, 0x2081), loop.target);

    const jcxz = try decodeInstruction(0x3000, &.{ 0x67, 0xE3, 0x00 });
    try std.testing.expectEqual(RawOp.loop_rel, jcxz.op);
    try std.testing.expectEqual(DecodeStatus.executable, jcxz.status);
    try std.testing.expectEqualStrings("jcxz", jcxz.mnemonic);
    try std.testing.expect(jcxz.address_size_override);

    const locked = try decodeInstruction(0x4000, &.{ 0xF0, 0xE2, 0x00 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, locked.status);
}

test "LODS decodes REP forms and address-size override explicitly" {
    const lodsb = try decodeInstruction(0x5000, &.{0xAC});
    try std.testing.expectEqual(RawOp.string_lods, lodsb.op);
    try std.testing.expectEqual(DecodeStatus.executable, lodsb.status);
    try std.testing.expectEqual(highway.Width.bits8, lodsb.width);

    const rep_lodsw = try decodeInstruction(0x5001, &.{ 0xF3, 0x66, 0xAD });
    try std.testing.expectEqual(RawOp.string_lods, rep_lodsw.op);
    try std.testing.expectEqual(DecodeStatus.executable, rep_lodsw.status);
    try std.testing.expectEqual(highway.Width.bits16, rep_lodsw.width);
    try std.testing.expect(rep_lodsw.repeated);
    try std.testing.expect(!rep_lodsw.repeat_not_equal);

    const addr16 = try decodeInstruction(0x5004, &.{ 0x67, 0xF2, 0xAD });
    try std.testing.expectEqual(RawOp.string_lods, addr16.op);
    try std.testing.expectEqual(DecodeStatus.executable, addr16.status);
    try std.testing.expect(addr16.address_size_override);
    try std.testing.expect(addr16.repeated);
    try std.testing.expect(addr16.repeat_not_equal);

    const invalid_lock = try decodeInstruction(0x5007, &.{ 0xF0, 0xAC });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, invalid_lock.status);
}

test "decimal adjust operations decode explicitly and reject LOCK" {
    const cases = [_]struct { bytes: []const u8, mnemonic: []const u8 }{
        .{ .bytes = &.{0x27}, .mnemonic = "daa" },
        .{ .bytes = &.{0x2F}, .mnemonic = "das" },
        .{ .bytes = &.{0x37}, .mnemonic = "aaa" },
        .{ .bytes = &.{0x3F}, .mnemonic = "aas" },
    };
    for (cases) |case| {
        const decoded = try decodeInstruction(0x6000, case.bytes);
        try std.testing.expectEqual(RawOp.decimal_adjust, decoded.op);
        try std.testing.expectEqual(DecodeStatus.executable, decoded.status);
        try std.testing.expectEqualStrings(case.mnemonic, decoded.mnemonic);
    }

    const locked = try decodeInstruction(0x6010, &.{ 0xF0, 0x2F });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, locked.status);
}

test "AAM and AAD decode their immediate base and keep AAM zero fail closed" {
    const aam = try decodeInstruction(0x6100, &.{ 0xD4, 10 });
    try std.testing.expectEqual(RawOp.ascii_adjust, aam.op);
    try std.testing.expectEqual(DecodeStatus.executable, aam.status);
    try std.testing.expectEqual(@as(u32, 10), aam.immediate);
    try std.testing.expectEqual(@as(u8, 2), aam.len);

    const aad = try decodeInstruction(0x6102, &.{ 0xD5, 12 });
    try std.testing.expectEqual(RawOp.ascii_adjust, aad.op);
    try std.testing.expectEqual(DecodeStatus.executable, aad.status);
    try std.testing.expectEqual(@as(u32, 12), aad.immediate);

    const aam_zero = try decodeInstruction(0x6104, &.{ 0xD4, 0 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, aam_zero.status);
    try std.testing.expectEqual(@as(u8, 2), aam_zero.len);
    try std.testing.expect(std.mem.indexOf(u8, aam_zero.unsupported_reason, "#DE") != null);

    const locked = try decodeInstruction(0x6106, &.{ 0xF0, 0xD5, 10 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, locked.status);
    try std.testing.expectEqual(@as(u8, 3), locked.len);
}

test "SALC decodes as a one-byte carry-to-AL operation" {
    const salc = try decodeInstruction(0x6110, &.{0xD6});
    try std.testing.expectEqual(RawOp.salc, salc.op);
    try std.testing.expectEqual(DecodeStatus.executable, salc.status);
    try std.testing.expectEqual(@as(u8, 1), salc.len);

    const locked = try decodeInstruction(0x6111, &.{ 0xF0, 0xD6 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, locked.status);
    const repeated = try decodeInstruction(0x6113, &.{ 0xF3, 0xD6 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, repeated.status);
}

test "XLAT and address-size override are decoded for the raw bridge" {
    const xlat = try decodeInstruction(0x7000, &.{0xD7});
    try std.testing.expectEqual(RawOp.xlat, xlat.op);
    try std.testing.expectEqual(DecodeStatus.executable, xlat.status);
    try std.testing.expectEqualStrings("xlat", xlat.mnemonic);

    const addr16 = try decodeInstruction(0x7001, &.{ 0x67, 0xD7 });
    try std.testing.expectEqual(RawOp.xlat, addr16.op);
    try std.testing.expectEqual(DecodeStatus.executable, addr16.status);
    try std.testing.expect(addr16.address_size_override);
}

test "BSF and BSR decode register and memory operands with operand width" {
    const bsf = try decodeInstruction(0x7010, &.{ 0x0F, 0xBC, 0xC3 });
    try std.testing.expectEqual(RawOp.bit_scan, bsf.op);
    try std.testing.expectEqual(DecodeStatus.executable, bsf.status);
    try std.testing.expectEqualStrings("bsf", bsf.mnemonic);
    try std.testing.expectEqual(Register.eax, bsf.register.?);

    const bsr_word = try decodeInstruction(0x7013, &.{ 0x66, 0x0F, 0xBD, 0x06 });
    try std.testing.expectEqual(RawOp.bit_scan, bsr_word.op);
    try std.testing.expectEqual(DecodeStatus.executable, bsr_word.status);
    try std.testing.expectEqualStrings("bsr", bsr_word.mnemonic);
    try std.testing.expectEqual(highway.Width.bits16, bsr_word.width);
}

test "RDTSC is decoded as a deterministic virtual counter read" {
    const rdtsc = try decodeInstruction(0x7100, &.{ 0x0F, 0x31 });
    try std.testing.expectEqual(RawOp.rdtsc, rdtsc.op);
    try std.testing.expectEqual(DecodeStatus.executable, rdtsc.status);
    try std.testing.expectEqual(@as(u8, 2), rdtsc.len);

    const address_prefix = try decodeInstruction(0x7102, &.{ 0x67, 0x0F, 0x31 });
    try std.testing.expectEqual(RawOp.rdtsc, address_prefix.op);
    try std.testing.expectEqual(DecodeStatus.executable, address_prefix.status);
    try std.testing.expect(address_prefix.address_size_override);

    const locked = try decodeInstruction(0x7105, &.{ 0xF0, 0x0F, 0x31 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, locked.status);
    const repeated = try decodeInstruction(0x7108, &.{ 0xF3, 0x0F, 0x31 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, repeated.status);
}

test "FEMMS decodes into the same architectural state transition as EMMS" {
    const femms = try decodeInstruction(0x7200, &.{ 0x0F, 0x0E });
    try std.testing.expectEqual(RawOp.emms, femms.op);
    try std.testing.expectEqual(DecodeStatus.executable, femms.status);
    try std.testing.expectEqualStrings("femms", femms.mnemonic);
    try std.testing.expectEqualStrings("MMX/FEMMS", femms.isa_path);

    const locked = try decodeInstruction(0x7202, &.{ 0xF0, 0x0F, 0x0E });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, locked.status);
}

test "MOV segment-register encodings distinguish safe stores from descriptor loads" {
    const ds_to_ax = try decodeInstruction(0x7300, &.{ 0x8C, 0xD8 });
    try std.testing.expectEqual(RawOp.mov_segment_store, ds_to_ax.op);
    try std.testing.expectEqual(DecodeStatus.executable, ds_to_ax.status);
    try std.testing.expectEqual(highway.Width.bits16, ds_to_ax.width);
    try std.testing.expectEqual(SegmentOverride.ds, ds_to_ax.segment_register.?);
    try std.testing.expectEqualStrings("mov ax, ds", ds_to_ax.textSlice());

    const fs_load = try decodeInstruction(0x7302, &.{ 0x8E, 0xE0 });
    try std.testing.expectEqual(RawOp.mov_segment_load, fs_load.op);
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, fs_load.status);
    try std.testing.expect(std.mem.indexOf(u8, fs_load.unsupported_reason, "descriptor validation") != null);

    const load_cs = try decodeInstruction(0x7304, &.{ 0x8E, 0xC8 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, load_cs.status);
    try std.testing.expectEqualStrings("MOV cannot load CS", load_cs.unsupported_reason);

    const reserved = try decodeInstruction(0x7306, &.{ 0x8C, 0xF0 });
    try std.testing.expectEqual(DecodeStatus.recognized_unimplemented, reserved.status);
    try std.testing.expectEqualStrings("reserved segment-register encoding", reserved.unsupported_reason);
}
pub const decoder_support = struct {
    pub const _reg32Name = reg32Name;
    pub const _reg16Name = reg16Name;
    pub const _byteRegisterName = byteRegisterName;
    pub const _conditionMnemonic = conditionMnemonic;
    pub const _setccMnemonic = setccMnemonic;
    pub const _cmovMnemonic = cmovMnemonic;
    pub const _conditionIsaPath = conditionIsaPath;
    pub const _registerFromBits = registerFromBits;
    pub const _readU8 = readU8;
    pub const _readU32 = readU32;
    pub const _readU16 = readU16;
    pub const _readI32 = readI32;
    pub const _readI8 = readI8;
    pub const _parsePrefixes = parsePrefixes;
    pub const _parseRm32 = parseRm32;
    pub const _appendText = appendText;
    pub const _formatRm32 = formatRm32;
    pub const _finish = finish;
    pub const _makeBase = makeBase;
    pub const _decodeSegmentStack = decodeSegmentStack;
    pub const _decodeSegmentMove = decodeSegmentMove;
    pub const _decodeSseIntegerExtract = decodeSseIntegerExtract;
    pub const _x87Mnemonic = x87Mnemonic;
    pub const _x87EncodingSupported = x87EncodingSupported;
    pub const _PrefixState = PrefixState;
    pub const _GroupInfo = GroupInfo;
};
