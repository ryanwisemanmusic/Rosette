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

fn decodeX87(address: u32, opcode: u8, cursor: *scaffold.DecodeCursor, prefixes: PrefixState, bytes: []const u8) !DecodedInstruction {
    const modrm = try cursor.readModRm();
    var sib: ?Sib = null;
    const operand = try parseRm32(cursor, modrm, &sib);
    const mnemonic = x87Mnemonic(opcode, modrm);
    const supported = x87EncodingSupported(opcode, modrm) and !prefixes.locked and !prefixes.repeated;
    var result = makeBase(address, opcode, if (supported) .x87 else .recognized_unimplemented, if (supported) .executable else .recognized_unimplemented, mnemonic);
    result.isa_path = "X87/X87.inc";
    result.modrm = modrm;
    result.sib = sib;
    result.operand = operand;
    result.segment_override = prefixes.segment_override;
    result.width = switch (opcode) {
        0xD9 => if (modrm.reg == 5 or modrm.reg == 7) .bits16 else .bits32,
        0xD8 => .bits32,
        // The generic width enum has no 80-bit member. The executor selects
        // the explicit 10-byte m80 range for DB /5,/7 and DF /4,/6.
        0xDB => if (modrm.reg <= 3) .bits32 else .bits64,
        0xDA => .bits32,
        0xDE => .bits16,
        0xDF => if (modrm.reg == 4 or modrm.reg == 5 or modrm.reg == 6 or modrm.reg == 7) .bits64 else .bits16,
        0xDC => .bits64,
        0xDD => if (modrm.reg == 7) .bits16 else .bits64,
        else => .bits32,
    };
    if (!supported) {
        result.unsupported_reason = if (prefixes.locked or prefixes.repeated)
            "LOCK/REP prefixes are not valid on this supported x87 subset"
        else
            "x87 encoding is decoded but not implemented by the PE raw bridge";
    }

    if (modrm.mod == 3) {
        try appendText(&result, "{s}", .{mnemonic});
    } else {
        var rm_buf: [64]u8 = undefined;
        const rm_text = try formatRm32(&rm_buf, operand);
        try appendText(&result, "{s} {s}", .{ mnemonic, rm_text });
    }
    return finish(&result, bytes, cursor.offset);
}

fn decodeXmmMove(
    address: u32,
    opcode: u8,
    cursor: *scaffold.DecodeCursor,
    prefixes: PrefixState,
    bytes: []const u8,
) !DecodedInstruction {
    const modrm = try cursor.readModRm();
    var sib: ?Sib = null;
    const rm = try parseRm32(cursor, modrm, &sib);
    var kind: XmmMoveKind = undefined;
    var mnemonic: []const u8 = undefined;
    var supported = !prefixes.locked;
    var gpr_transfer = false;
    switch (opcode) {
        0x28, 0x29 => {
            kind = .packed_aligned;
            mnemonic = if (prefixes.operand_size_override) "movapd" else "movaps";
            if (prefixes.repeated) supported = false;
        },
        0x2B => {
            kind = .packed_aligned;
            mnemonic = if (prefixes.operand_size_override) "movntpd" else "movntps";
            if (prefixes.repeated or modrm.mod == 3) supported = false;
        },
        0x10, 0x11 => {
            if (prefixes.repeated) {
                kind = if (prefixes.repeat_not_equal) .scalar64 else .scalar32;
                mnemonic = if (prefixes.repeat_not_equal) "movsd" else "movss";
            } else if (prefixes.operand_size_override) {
                kind = .packed_unaligned;
                mnemonic = "movupd";
            } else {
                kind = .packed_unaligned;
                mnemonic = "movups";
            }
        },
        0x12, 0x13, 0x16, 0x17 => {
            const high = opcode == 0x16 or opcode == 0x17;
            kind = if (high) .high_qword_partial else .low_qword_partial;
            mnemonic = if (modrm.mod == 3 and !prefixes.operand_size_override)
                (if (high) "movlhps" else "movhlps")
            else if (prefixes.operand_size_override)
                (if (high) "movhpd" else "movlpd")
            else
                (if (high) "movhps" else "movlps");
            if (prefixes.repeated or (modrm.mod == 3 and (prefixes.operand_size_override or opcode == 0x13 or opcode == 0x17))) supported = false;
        },
        0xE7 => {
            if (prefixes.operand_size_override and !prefixes.repeated) {
                kind = .packed_aligned;
                mnemonic = "movntdq";
                if (modrm.mod == 3) supported = false;
            } else if (!prefixes.operand_size_override and !prefixes.repeated) {
                kind = .mmx_qword;
                mnemonic = "movntq";
                if (modrm.mod == 3) supported = false;
            } else {
                kind = .packed_aligned;
                mnemonic = "movntdq";
                supported = false;
            }
        },
        0xD6 => {
            kind = .qword_store_zero_upper;
            mnemonic = "movq";
            if (!prefixes.operand_size_override or prefixes.repeated) supported = false;
        },
        0x6F, 0x7F => {
            if (prefixes.operand_size_override and !prefixes.repeated) {
                kind = .packed_aligned;
                mnemonic = "movdqa";
            } else if (prefixes.repeated and !prefixes.repeat_not_equal and !prefixes.operand_size_override) {
                kind = .packed_unaligned;
                mnemonic = "movdqu";
            } else if (!prefixes.operand_size_override and !prefixes.repeated) {
                kind = .mmx_qword;
                mnemonic = "movq";
            } else {
                kind = .packed_aligned;
                mnemonic = "movdqa";
                supported = false;
            }
        },
        0x6E => {
            kind = if (!prefixes.operand_size_override and !prefixes.repeated) .mmx_dword else .dword;
            mnemonic = "movd";
            gpr_transfer = kind == .dword;
            if (prefixes.repeated or (!prefixes.operand_size_override and kind != .mmx_dword)) supported = false;
        },
        0x7E => {
            if (prefixes.repeated and !prefixes.repeat_not_equal and !prefixes.operand_size_override) {
                kind = .qword_zero_upper;
                mnemonic = "movq";
            } else if (!prefixes.operand_size_override and !prefixes.repeated) {
                kind = .mmx_dword;
                mnemonic = "movd";
            } else {
                kind = .dword;
                mnemonic = "movd";
                gpr_transfer = true;
                if (!prefixes.operand_size_override or prefixes.repeated) supported = false;
            }
        },
        else => unreachable,
    }
    if (modrm.mod == 3 and (kind == .packed_aligned or kind == .packed_unaligned or kind == .scalar32 or kind == .scalar64) and prefixes.locked) {
        supported = false;
    }
    const is_store = opcode == 0x29 or opcode == 0x2B or opcode == 0x11 or opcode == 0x13 or opcode == 0x17 or opcode == 0x7F or opcode == 0xE7 or opcode == 0xD6 or
        (opcode == 0x7E and (gpr_transfer or kind == .mmx_dword));
    if (prefixes.repeated and prefixes.operand_size_override) supported = false;
    var result = makeBase(address, opcode, .sse_move, if (supported) .executable else .recognized_unimplemented, mnemonic);
    result.modrm = modrm;
    result.sib = sib;
    result.operand = rm;
    result.xmm_register = modrm.reg;
    result.xmm_move_kind = kind;
    result.mmx_form = kind == .mmx_qword or kind == .mmx_dword;
    result.xmm_store = is_store;
    result.xmm_gpr_transfer = gpr_transfer;
    result.segment_override = prefixes.segment_override;
    result.locked = prefixes.locked;
    result.isa_path = "SSE/MOVE";
    if (!supported) {
        result.unsupported_reason = if (prefixes.locked)
            "LOCK is invalid for legacy SSE move instructions"
        else if (gpr_transfer)
            "this MOVD encoding requires the legacy XMM prefix form"
        else
            "prefix combination is not supported for this legacy SSE move";
    }
    var rm_buf: [64]u8 = undefined;
    var xmm_buf: [16]u8 = undefined;
    const rm_text = if (gpr_transfer or kind == .mmx_dword or modrm.mod != 3)
        try formatRm32(&rm_buf, rm)
    else
        try std.fmt.bufPrint(&rm_buf, "{s}{d}", .{ if (result.mmx_form) "mm" else "xmm", modrm.rm });
    const xmm_name = try std.fmt.bufPrint(&xmm_buf, "{s}{d}", .{ if (result.mmx_form) "mm" else "xmm", modrm.reg });
    if (is_store) {
        try appendText(&result, "{s} {s}, {s}", .{ mnemonic, rm_text, xmm_name });
    } else {
        try appendText(&result, "{s} {s}, {s}", .{ mnemonic, xmm_name, rm_text });
    }
    return finish(&result, bytes, cursor.offset);
}

fn isXmmMoveOpcode(opcode: u8) bool {
    return opcode == 0x10 or opcode == 0x11 or opcode == 0x28 or opcode == 0x29 or opcode == 0x2B or
        opcode == 0x12 or opcode == 0x13 or opcode == 0x16 or opcode == 0x17 or
        opcode == 0x6E or opcode == 0x6F or opcode == 0x7E or opcode == 0x7F or opcode == 0xE7 or opcode == 0xD6;
}

fn decodeSsePacked(
    address: u32,
    opcode: u8,
    cursor: *scaffold.DecodeCursor,
    prefixes: PrefixState,
    bytes: []const u8,
) !DecodedInstruction {
    const modrm = try cursor.readModRm();
    var sib: ?Sib = null;
    const rm = try parseRm32(cursor, modrm, &sib);
    const kind: SsePackedKind = switch (opcode) {
        0x54 => .and_bits,
        0x55 => .and_not_bits,
        0x56 => .or_bits,
        0x57 => .xor,
        0x60 => .unpack_low_bytes,
        0x61 => .unpack_low_words,
        0x62 => .unpack_low_dwords,
        0x63 => .pack_signed_words_to_signed_bytes,
        0x68 => .unpack_high_bytes,
        0x69 => .unpack_high_words,
        0x6A => .unpack_high_dwords,
        0x6D => .unpack_high_qwords,
        0xE0 => .average_unsigned_bytes,
        0xE3 => .average_unsigned_words,
        0xED => .add_signed_saturate_words,
        0x74 => .compare_equal_bytes,
        0x75 => .compare_equal_words,
        0x76 => .compare_equal_dwords,
        0x67 => .pack_signed_words_to_unsigned_bytes,
        0x6B => .pack_signed_dwords_to_signed_words,
        0x6C => .unpack_low_qwords,
        0xC4 => .insert_word,
        0x71 => switch (modrm.reg) {
            4 => .shift_right_arithmetic_words,
            6 => .shift_left_logical_words,
            else => .shift_right_logical_words,
        },
        0x72 => switch (modrm.reg) {
            4 => .shift_right_arithmetic_dwords,
            6 => .shift_left_logical_dwords,
            else => .shift_right_logical_dwords,
        },
        0x73 => switch (modrm.reg) {
            3 => .shift_right_bytes,
            6 => .shift_left_logical_qwords,
            7 => .shift_left_bytes,
            else => .shift_right_logical_qwords,
        },
        0x70 => if (prefixes.operand_size_override)
            .shuffle_dwords
        else if (prefixes.repeated and prefixes.repeat_not_equal)
            .shuffle_low_words
        else if (prefixes.repeated)
            .shuffle_high_words
        else
            .shuffle_mmx_words,
        0xC6 => .shuffle_float_dwords,
        0xD1 => .shift_right_logical_words,
        0xD2 => .shift_right_logical_dwords,
        0xD3 => .shift_right_logical_qwords,
        0xD5 => .multiply_low_words,
        0xDE => .maximum_unsigned_bytes,
        0xE5 => .multiply_high_signed_words,
        0xE4 => .multiply_high_unsigned_words,
        0xDB => .and_bits,
        0xE1 => .shift_right_arithmetic_words,
        0xE2 => .shift_right_arithmetic_dwords,
        0xE9 => .subtract_signed_bytes_saturate,
        0xEB => .or_bits,
        0xEF => .xor,
        0xFD => .add_words,
        0xFE => .add_dwords,
        0xFC => .add_bytes,
        0xF5 => .multiply_add_words,
        0xF7 => .mask_move_bytes,
        0xF1 => .shift_left_logical_words,
        0xF2 => .shift_left_logical_dwords,
        0xF3 => .shift_left_logical_qwords,
        0xF9 => .subtract_words,
        0xFA => .subtract_dwords,
        0xF8 => .subtract_bytes,
        else => unreachable,
    };
    const mnemonic: []const u8 = switch (kind) {
        .xor => if (opcode == 0xEF) "pxor" else if (prefixes.operand_size_override) "xorpd" else "xorps",
        .and_bits => if (opcode == 0xDB) "pand" else if (prefixes.operand_size_override) "andpd" else "andps",
        .and_not_bits => if (prefixes.operand_size_override) "andnpd" else "andnps",
        .or_bits => if (opcode == 0xEB) "por" else if (prefixes.operand_size_override) "orpd" else "orps",
        .unpack_low_words => "punpcklwd",
        .unpack_low_dwords => "punpckldq",
        .unpack_low_bytes => "punpcklbw",
        .unpack_low_qwords => "punpcklqdq",
        .unpack_high_words => "punpckhwd",
        .unpack_high_bytes => "punpckhbw",
        .unpack_high_dwords => "punpckhdq",
        .unpack_high_qwords => "punpckhqdq",
        .add_bytes => "paddb",
        .add_signed_saturate_words => "paddsw",
        .average_unsigned_bytes => "pavgb",
        .average_unsigned_words => "pavgw",
        .maximum_unsigned_bytes => "pmaxub",
        .pack_signed_words_to_signed_bytes => "packsswb",
        .compare_equal_bytes => "pcmpeqb",
        .compare_equal_words => "pcmpeqw",
        .compare_equal_dwords => "pcmpeqd",
        .add_words => "paddw",
        .add_dwords => "paddd",
        .subtract_words => "psubw",
        .subtract_dwords => "psubd",
        .subtract_bytes => "psubb",
        .subtract_signed_bytes_saturate => "psubsb",
        .multiply_low_words => "pmullw",
        .multiply_add_words => "pmaddwd",
        .pack_signed_words_to_unsigned_bytes => "packuswb",
        .pack_signed_dwords_to_signed_words => "packssdw",
        .multiply_high_signed_words => "pmulhw",
        .multiply_high_signed_words_round => "pmulhrw",
        .multiply_high_unsigned_words => "pmulhuw",
        .multiply_unsigned_bytes_signed_bytes_saturate_words => "pmaddubsw",
        .horizontal_add_signed_words_saturate => "phaddsw",
        .mask_move_bytes => if (prefixes.operand_size_override) "maskmovdqu" else "maskmovq",
        .insert_word => "pinsrw",
        .shift_right_arithmetic_words => "psraw",
        .shift_right_logical_words => "psrlw",
        .shift_left_logical_words => "psllw",
        .shift_right_logical_dwords => "psrld",
        .shift_right_arithmetic_dwords => "psrad",
        .shift_left_logical_dwords => "pslld",
        .shift_right_logical_qwords => "psrlq",
        .shift_left_logical_qwords => "psllq",
        .shift_right_bytes => "psrldq",
        .shift_left_bytes => "pslldq",
        .shuffle_dwords => "pshufd",
        .shuffle_low_words => "pshuflw",
        .shuffle_high_words => "pshufhw",
        .shuffle_mmx_words => "pshufw",
        .shuffle_float_dwords => "shufps",
        .unpack_low_float => if (prefixes.operand_size_override) "unpcklpd" else "unpcklps",
        .unpack_high_float => if (prefixes.operand_size_override) "unpckhpd" else "unpckhps",
        .horizontal_add_float => if (prefixes.operand_size_override) "haddpd" else "haddps",
        .compare_float => unreachable,
        .float_add => "addps/addpd",
        .float_subtract => "subps/subpd",
        .float_multiply => "mulps/mulpd",
        .mmx_float_add => "pfadd",
        .mmx_float_subtract => "pfsub",
        .mmx_float_reverse_subtract => "pfsubr",
        .mmx_float_multiply => "pfmul",
        .mmx_float_accumulate => "pfacc",
        .mmx_i32_to_float => "pi2fd",
        .mmx_float_compare_equal => "pfcmpeq",
        .mmx_float_compare_greater_equal => "pfcmpge",
        .mmx_float_compare_greater => "pfcmpgt",
        .float_minimum => "minps/minpd",
        .float_maximum => "maxps/maxpd",
        .convert_i32x4_to_f32x4,
        .convert_f32x4_to_i32x4,
        .truncate_f32x4_to_i32x4,
        .convert_i32x2_to_f64x2,
        .convert_f64x2_to_i32x2,
        .truncate_f64x2_to_i32x2,
        => unreachable,
    };
    const is_immediate_shift = opcode == 0x71 or opcode == 0x72 or opcode == 0x73;
    const has_immediate = is_immediate_shift or opcode == 0x70 or opcode == 0xC4 or opcode == 0xC6;
    const immediate = if (has_immediate) try readU8(cursor) else 0;
    const is_byte_shift = kind == .shift_right_bytes or kind == .shift_left_bytes;
    const mmx_form = !prefixes.operand_size_override and !prefixes.repeated and
        isMmxIntegerPackedOpcode(opcode) and !is_byte_shift;
    const repeat_prefix_valid = !prefixes.repeated or
        (opcode == 0x70 and !prefixes.operand_size_override);
    const prefixes_valid = !prefixes.locked and repeat_prefix_valid and switch (kind) {
        .xor, .and_bits, .and_not_bits, .or_bits => if (opcode >= 0xDB) mmx_form or prefixes.operand_size_override else true,
        .unpack_low_words,
        .unpack_low_dwords,
        .unpack_low_bytes,
        .unpack_low_qwords,
        .unpack_high_words,
        .unpack_high_bytes,
        .unpack_high_dwords,
        .multiply_high_unsigned_words,
        .subtract_bytes,
        .add_bytes,
        .add_signed_saturate_words,
        .average_unsigned_bytes,
        .average_unsigned_words,
        .pack_signed_words_to_signed_bytes,
        .compare_equal_bytes,
        .compare_equal_words,
        .compare_equal_dwords,
        .add_words,
        .add_dwords,
        .subtract_words,
        .subtract_dwords,
        .subtract_signed_bytes_saturate,
        .multiply_low_words,
        .multiply_add_words,
        .pack_signed_words_to_unsigned_bytes,
        .pack_signed_dwords_to_signed_words,
        .multiply_high_signed_words,
        .multiply_high_signed_words_round,
        .multiply_unsigned_bytes_signed_bytes_saturate_words,
        .horizontal_add_signed_words_saturate,
        .insert_word,
        .shift_right_arithmetic_words,
        .shift_right_logical_words,
        .shift_left_logical_words,
        .shift_right_logical_dwords,
        .shift_right_arithmetic_dwords,
        .shift_left_logical_dwords,
        .shift_right_logical_qwords,
        .shift_left_logical_qwords,
        => mmx_form or prefixes.operand_size_override,
        .mask_move_bytes => mmx_form or prefixes.operand_size_override,
        .unpack_high_qwords => prefixes.operand_size_override,
        .maximum_unsigned_bytes => mmx_form or prefixes.operand_size_override,
        .shift_right_bytes, .shift_left_bytes => prefixes.operand_size_override,
        .shuffle_dwords => prefixes.operand_size_override and !prefixes.repeated,
        .shuffle_low_words => prefixes.repeated and prefixes.repeat_not_equal and !prefixes.operand_size_override,
        .shuffle_high_words => prefixes.repeated and !prefixes.repeat_not_equal and !prefixes.operand_size_override,
        .shuffle_mmx_words => mmx_form,
        .shuffle_float_dwords => !prefixes.operand_size_override,
        .float_add,
        .float_subtract,
        .float_multiply,
        .unpack_low_float,
        .unpack_high_float,
        .horizontal_add_float,
        .compare_float,
        .mmx_float_add,
        .mmx_float_subtract,
        .mmx_float_reverse_subtract,
        .mmx_float_multiply,
        .mmx_float_accumulate,
        .mmx_i32_to_float,
        .mmx_float_compare_equal,
        .mmx_float_compare_greater_equal,
        .mmx_float_compare_greater,
        .float_minimum,
        .float_maximum,
        .convert_i32x4_to_f32x4,
        .convert_f32x4_to_i32x4,
        .truncate_f32x4_to_i32x4,
        .convert_i32x2_to_f64x2,
        .convert_f64x2_to_i32x2,
        .truncate_f64x2_to_i32x2,
        => false,
    };
    const immediate_extension_valid = switch (opcode) {
        0x71 => (modrm.reg == 2 and kind == .shift_right_logical_words) or
            (modrm.reg == 4 and kind == .shift_right_arithmetic_words) or
            (modrm.reg == 6 and kind == .shift_left_logical_words),
        0x72 => (modrm.reg == 2 and kind == .shift_right_logical_dwords) or
            (modrm.reg == 4 and kind == .shift_right_arithmetic_dwords) or
            (modrm.reg == 6 and kind == .shift_left_logical_dwords),
        0x73 => (modrm.reg == 2 and kind == .shift_right_logical_qwords) or
            (modrm.reg == 3 and kind == .shift_right_bytes) or
            (modrm.reg == 6 and kind == .shift_left_logical_qwords) or
            (modrm.reg == 7 and kind == .shift_left_bytes),
        else => true,
    };
    const encoding_valid = prefixes_valid and
        (!is_immediate_shift or (immediate_extension_valid and modrm.mod == 3)) and
        (kind != .mask_move_bytes or modrm.mod == 3) and
        (opcode != 0xC6 or (!prefixes.repeated and !prefixes.operand_size_override));
    const destination_reg: u3 = if (is_immediate_shift) modrm.rm else modrm.reg;
    var result = makeBase(address, opcode, .sse_packed, if (encoding_valid) .executable else .recognized_unimplemented, mnemonic);
    result.modrm = modrm;
    result.sib = sib;
    result.operand = if (is_immediate_shift) null else rm;
    result.xmm_register = destination_reg;
    result.sse_packed_kind = kind;
    result.sse_packed_immediate = is_immediate_shift or opcode == 0xC4;
    result.mmx_form = mmx_form;
    result.immediate = immediate;
    result.segment_override = prefixes.segment_override;
    result.locked = prefixes.locked;
    result.isa_path = "SSE/PACKED";
    if (!encoding_valid) {
        result.unsupported_reason = if (prefixes.locked)
            "LOCK is invalid for legacy SSE packed operations"
        else if (prefixes.repeated)
            "REP prefixes are invalid for legacy SSE packed operations"
        else if ((is_immediate_shift and (!immediate_extension_valid or modrm.mod != 3)) or (opcode == 0xC6 and modrm.mod != 3))
            "the packed shift immediate form requires its defined ModRM extension and a register destination"
        else
            "the MMX form is not implemented; use the 66-prefixed XMM form";
    }
    var rm_buf: [64]u8 = undefined;
    var xmm_buf: [16]u8 = undefined;
    const rm_text = if (opcode == 0xC4 and modrm.mod == 3)
        try std.fmt.bufPrint(&rm_buf, "{s}", .{reg32Name(rm.reg)})
    else if (is_immediate_shift)
        try std.fmt.bufPrint(&rm_buf, "{s}{d}, {d}", .{ if (mmx_form) "mm" else "xmm", modrm.rm, immediate })
    else if (modrm.mod == 3)
        try std.fmt.bufPrint(&rm_buf, "{s}{d}", .{ if (mmx_form) "mm" else "xmm", modrm.rm })
    else
        try formatRm32(&rm_buf, rm);
    const xmm_name = try std.fmt.bufPrint(&xmm_buf, "{s}{d}", .{ if (mmx_form) "mm" else "xmm", modrm.reg });
    if (is_immediate_shift) {
        try appendText(&result, "{s} {s}", .{ mnemonic, rm_text });
    } else if (opcode == 0x70 or opcode == 0xC6) {
        try appendText(&result, "{s} {s}, {s}, 0x{X:0>2}", .{ mnemonic, xmm_name, rm_text, immediate });
    } else if (opcode == 0xC4) {
        try appendText(&result, "pinsrw {s}{d}, {s}, 0x{X:0>2}", .{ if (mmx_form) "mm" else "xmm", modrm.reg, rm_text, immediate });
    } else {
        try appendText(&result, "{s} {s}, {s}", .{ mnemonic, xmm_name, rm_text });
    }
    return finish(&result, bytes, cursor.offset);
}

fn decodeSsePacked38(
    address: u32,
    opcode: u8,
    cursor: *scaffold.DecodeCursor,
    prefixes: PrefixState,
    bytes: []const u8,
) !DecodedInstruction {
    const modrm = try cursor.readModRm();
    var sib: ?Sib = null;
    const rm = try parseRm32(cursor, modrm, &sib);
    const kind: ?SsePackedKind = switch (opcode) {
        0x03 => .horizontal_add_signed_words_saturate,
        0x04 => .multiply_unsigned_bytes_signed_bytes_saturate_words,
        else => null,
    };
    const mnemonic = if (kind) |packed_kind| switch (packed_kind) {
        .horizontal_add_signed_words_saturate => "phaddsw",
        .multiply_unsigned_bytes_signed_bytes_saturate_words => "pmaddubsw",
        else => unreachable,
    } else "ssse3-0f38";
    const valid = kind != null and !prefixes.locked and !prefixes.repeated;
    var result = makeBase(address, opcode, .sse_packed, if (valid) .executable else .recognized_unimplemented, mnemonic);
    result.modrm = modrm;
    result.sib = sib;
    result.operand = rm;
    result.xmm_register = modrm.reg;
    result.sse_packed_kind = kind;
    result.mmx_form = !prefixes.operand_size_override;
    result.segment_override = prefixes.segment_override;
    result.locked = prefixes.locked;
    result.repeated = prefixes.repeated;
    result.isa_path = "SSSE3/PACKED";
    if (!valid) result.unsupported_reason = if (kind == null)
        "0F 38 opcode is not implemented by the PE raw bridge"
    else if (prefixes.locked)
        "LOCK is invalid for SSSE3 packed operations"
    else
        "REP prefixes are invalid for SSSE3 packed operations";

    var rm_buf: [64]u8 = undefined;
    var destination_buf: [16]u8 = undefined;
    const rm_text = if (modrm.mod == 3)
        try std.fmt.bufPrint(&rm_buf, "{s}{d}", .{ if (result.mmx_form) "mm" else "xmm", modrm.rm })
    else
        try formatRm32(&rm_buf, rm);
    const destination_text = try std.fmt.bufPrint(&destination_buf, "{s}{d}", .{ if (result.mmx_form) "mm" else "xmm", modrm.reg });
    try appendText(&result, "{s} {s}, {s}", .{ mnemonic, destination_text, rm_text });
    return finish(&result, bytes, cursor.offset);
}

fn decode3DNow(address: u32, cursor: *scaffold.DecodeCursor, prefixes: PrefixState, bytes: []const u8) !DecodedInstruction {
    const modrm = try cursor.readModRm();
    var sib: ?Sib = null;
    const rm = try parseRm32(cursor, modrm, &sib);
    const selector = try readU8(cursor);
    const kind: ?SsePackedKind = switch (selector) {
        0x9E => .mmx_float_add,
        0x9A => .mmx_float_subtract,
        0xAA => .mmx_float_reverse_subtract,
        0x0D => .mmx_i32_to_float,
        0xBF => .average_unsigned_bytes,
        0x90 => .mmx_float_compare_greater_equal,
        0xA0 => .mmx_float_compare_greater,
        0xAE => .mmx_float_accumulate,
        0xB0 => .mmx_float_compare_equal,
        0xB7 => .multiply_high_signed_words_round,
        0xB4 => .mmx_float_multiply,
        else => null,
    };
    const mnemonic: []const u8 = switch (selector) {
        0x9E => "pfadd",
        0x9A => "pfsub",
        0xAA => "pfsubr",
        0x0D => "pi2fd",
        0xBF => "pavgusb",
        0x90 => "pfcmpge",
        0xA0 => "pfcmpgt",
        0xAE => "pfacc",
        0xB0 => "pfcmpeq",
        0xB7 => "pmulhrw",
        0xB4 => "pfmul",
        else => "3dnow",
    };
    const valid = kind != null and !prefixes.locked and !prefixes.repeated and !prefixes.operand_size_override;
    var result = makeBase(address, 0x0F, if (valid) .sse_packed else .recognized_unimplemented, if (valid) .executable else .recognized_unimplemented, mnemonic);
    result.modrm = modrm;
    result.sib = sib;
    result.operand = rm;
    result.xmm_register = modrm.reg;
    result.sse_packed_kind = kind;
    result.mmx_form = true;
    result.segment_override = prefixes.segment_override;
    result.locked = prefixes.locked;
    result.repeated = prefixes.repeated;
    result.isa_path = "3DNOW/MMX-PACKED-FLOAT";
    if (!valid) result.unsupported_reason = if (kind == null)
        "3DNow selector is not implemented by the PE raw bridge"
    else if (prefixes.locked)
        "LOCK is invalid for 3DNow instructions"
    else
        "REP and operand-size prefixes are not admitted for these 3DNow forms";

    var rm_buf: [64]u8 = undefined;
    var destination_buf: [16]u8 = undefined;
    const rm_text = if (modrm.mod == 3)
        try std.fmt.bufPrint(&rm_buf, "mm{d}", .{modrm.rm})
    else
        try formatRm32(&rm_buf, rm);
    const destination_text = try std.fmt.bufPrint(&destination_buf, "mm{d}", .{modrm.reg});
    try appendText(&result, "{s} {s}, {s}", .{ mnemonic, destination_text, rm_text });
    return finish(&result, bytes, cursor.offset);
}

fn decodeSsePackedFloat(
    address: u32,
    opcode: u8,
    cursor: *scaffold.DecodeCursor,
    prefixes: PrefixState,
    bytes: []const u8,
) !DecodedInstruction {
    const modrm = try cursor.readModRm();
    var sib: ?Sib = null;
    const rm = try parseRm32(cursor, modrm, &sib);
    const compare_imm: u8 = if (opcode == 0xC2) try readU8(cursor) else 0;
    const kind: SsePackedKind = switch (opcode) {
        0x14 => .unpack_low_float,
        0x15 => .unpack_high_float,
        0x5B => if (prefixes.repeated)
            .truncate_f32x4_to_i32x4
        else if (prefixes.operand_size_override)
            .convert_f32x4_to_i32x4
        else
            .convert_i32x4_to_f32x4,
        0xE6 => if (prefixes.repeat_not_equal and prefixes.repeated)
            .truncate_f64x2_to_i32x2
        else if (prefixes.repeated)
            .convert_i32x2_to_f64x2
        else
            .convert_f64x2_to_i32x2,
        0xC2 => .compare_float,
        0x58 => .float_add,
        0x59 => .float_multiply,
        0x5C => .float_subtract,
        0x5D => .float_minimum,
        0x5F => .float_maximum,
        0x7C => .horizontal_add_float,
        else => unreachable,
    };
    const compare_mnemonics = [_][4][]const u8{
        .{ "cmpeqps", "cmpeqpd", "cmpeqss", "cmpeqsd" },
        .{ "cmpltps", "cmpltpd", "cmpltss", "cmpltsd" },
        .{ "cmpleps", "cmplepd", "cmpless", "cmplesd" },
        .{ "cmpunordps", "cmpunordpd", "cmpunordss", "cmpunordsd" },
        .{ "cmpneqps", "cmpneqpd", "cmpneqss", "cmpneqsd" },
        .{ "cmpnltps", "cmpnltpd", "cmpnltss", "cmpnltsd" },
        .{ "cmpnleps", "cmpnlepd", "cmpnless", "cmpnlesd" },
        .{ "cmpordps", "cmpordpd", "cmpordss", "cmpordsd" },
    };
    const has_compare = kind == .compare_float;
    const compare_scalar = has_compare and prefixes.repeated;
    const compare_double = prefixes.operand_size_override or (compare_scalar and prefixes.repeat_not_equal);
    const compare_shape_index: usize = if (compare_scalar) (if (compare_double) 3 else 2) else (if (compare_double) 1 else 0);
    const compare_selector: usize = if (has_compare) @as(usize, compare_imm) else 0;
    const mnemonic: []const u8 = if (has_compare) compare_mnemonics[compare_selector & 7][compare_shape_index] else switch (kind) {
        .float_add => if (prefixes.operand_size_override) "addpd" else "addps",
        .float_subtract => if (prefixes.operand_size_override) "subpd" else "subps",
        .float_multiply => if (prefixes.operand_size_override) "mulpd" else "mulps",
        .float_minimum => if (prefixes.operand_size_override) "minpd" else "minps",
        .float_maximum => if (prefixes.operand_size_override) "maxpd" else "maxps",
        .unpack_low_float => if (prefixes.operand_size_override) "unpcklpd" else "unpcklps",
        .unpack_high_float => if (prefixes.operand_size_override) "unpckhpd" else "unpckhps",
        .horizontal_add_float => if (prefixes.operand_size_override) "haddpd" else "haddps",
        .convert_i32x4_to_f32x4 => "cvtdq2ps",
        .convert_f32x4_to_i32x4 => "cvtps2dq",
        .truncate_f32x4_to_i32x4 => "cvttps2dq",
        .convert_i32x2_to_f64x2 => "cvtdq2pd",
        .convert_f64x2_to_i32x2 => "cvtpd2dq",
        .truncate_f64x2_to_i32x2 => "cvttpd2dq",
        else => unreachable,
    };
    const prefix_valid = switch (opcode) {
        0x14, 0x15 => !prefixes.repeated,
        0x5B => !prefixes.repeat_not_equal and (!prefixes.repeated or !prefixes.operand_size_override),
        0xE6 => (prefixes.repeated and !prefixes.operand_size_override) or
            (!prefixes.repeated and prefixes.operand_size_override),
        0x7C => (prefixes.repeat_not_equal and !prefixes.operand_size_override) or
            (!prefixes.repeated and prefixes.operand_size_override),
        0xC2 => !prefixes.repeated or !prefixes.operand_size_override,
        else => !prefixes.repeated,
    };
    const valid = !prefixes.locked and !prefixes.address_size_override and prefix_valid;
    var result = makeBase(address, opcode, .sse_packed, if (valid) .executable else .recognized_unimplemented, mnemonic);
    result.modrm = modrm;
    result.sib = sib;
    result.operand = rm;
    result.xmm_register = modrm.reg;
    result.sse_packed_kind = kind;
    result.sse_packed_double = if (has_compare)
        compare_double
    else if (kind == .convert_i32x2_to_f64x2 or kind == .convert_f64x2_to_i32x2 or kind == .truncate_f64x2_to_i32x2)
        true
    else
        prefixes.operand_size_override;
    result.sse_packed_scalar = compare_scalar;
    result.immediate = compare_imm;
    result.segment_override = prefixes.segment_override;
    result.locked = prefixes.locked;
    result.repeated = prefixes.repeated;
    result.isa_path = if (opcode == 0x7C) "SSE3/HORIZONTAL-ADD" else "SSE/PACKED-FLOAT";
    if (!valid) result.unsupported_reason = if (prefixes.locked)
        "LOCK is invalid for packed SSE floating-point operations"
    else if (prefixes.address_size_override)
        "address-size override is not implemented for the packed SSE source path"
    else
        "prefix combination is invalid for this packed SSE floating-point operation";
    var rm_buf: [64]u8 = undefined;
    var destination_buf: [16]u8 = undefined;
    const rm_text = if (modrm.mod == 3)
        try std.fmt.bufPrint(&rm_buf, "xmm{d}", .{modrm.rm})
    else
        try formatRm32(&rm_buf, rm);
    const destination_text = try std.fmt.bufPrint(&destination_buf, "xmm{d}", .{modrm.reg});
    if (has_compare) {
        try appendText(&result, "{s} {s}, {s}, 0x{X:0>2}", .{ mnemonic, destination_text, rm_text, compare_imm });
    } else {
        try appendText(&result, "{s} {s}, {s}", .{ mnemonic, destination_text, rm_text });
    }
    return finish(&result, bytes, cursor.offset);
}

fn decodePrefetch(address: u32, opcode: u8, cursor: *scaffold.DecodeCursor, prefixes: PrefixState, bytes: []const u8) !DecodedInstruction {
    const modrm = try cursor.readModRm();
    var sib: ?Sib = null;
    const rm = try parseRm32(cursor, modrm, &sib);
    const mnemonic: []const u8 = if (opcode == 0x0D) switch (modrm.reg) {
        0 => "prefetch",
        1 => "prefetchw",
        else => "prefetch",
    } else switch (modrm.reg) {
        0 => "prefetchnta",
        1 => "prefetcht0",
        2 => "prefetcht1",
        3 => "prefetcht2",
        else => "prefetch",
    };
    const max_group: u3 = if (opcode == 0x0D) 1 else 3;
    const valid = modrm.reg <= max_group and modrm.mod != 3 and !prefixes.locked and !prefixes.repeated and !prefixes.operand_size_override;
    var result = makeBase(address, opcode, if (valid) .prefetch else .recognized_unimplemented, if (valid) .executable else .recognized_unimplemented, mnemonic);
    result.modrm = modrm;
    result.sib = sib;
    result.operand = rm;
    result.segment_override = prefixes.segment_override;
    result.locked = prefixes.locked;
    result.repeated = prefixes.repeated;
    result.isa_path = if (opcode == 0x0D) "CACHE/AMD-PREFETCH-HINT" else "CACHE/PREFETCH-HINT";
    if (!valid) result.unsupported_reason = if (modrm.reg > max_group)
        if (opcode == 0x0D) "0F 0D Group16 extension is undefined" else "0F 18 Group16 extension is undefined"
    else if (modrm.mod == 3)
        "PREFETCH requires a memory address"
    else if (prefixes.locked)
        "LOCK is invalid for PREFETCH hints"
    else if (prefixes.operand_size_override)
        "operand-size override is not admitted for PREFETCH hints"
    else
        "REP prefixes are not admitted for PREFETCH hints";
    var rm_buf: [64]u8 = undefined;
    const rm_text = try formatRm32(&rm_buf, rm);
    try appendText(&result, "{s} {s}", .{ mnemonic, rm_text });
    return finish(&result, bytes, cursor.offset);
}

fn decodeSseFence(address: u32, cursor: *scaffold.DecodeCursor, prefixes: PrefixState, bytes: []const u8) !DecodedInstruction {
    const modrm = try cursor.readModRm();
    var sib: ?Sib = null;
    const rm = try parseRm32(cursor, modrm, &sib);
    const prefix_valid = !prefixes.locked and !prefixes.repeated and
        !prefixes.operand_size_override and !prefixes.address_size_override;
    const fence_kind: ?RawOp = if (modrm.mod == 3 and modrm.rm == 0) switch (modrm.reg) {
        5 => .lfence,
        6 => .mfence,
        7 => .sfence,
        else => null,
    } else null;
    const mxcsr_kind: ?RawOp = if (modrm.mod != 3) switch (modrm.reg) {
        2 => .mxcsr_load,
        3 => .mxcsr_store,
        else => null,
    } else null;
    const selected_op = fence_kind orelse mxcsr_kind;
    const valid = selected_op != null and prefix_valid;
    const op = selected_op orelse .sfence;
    const mnemonic = switch (op) {
        .lfence => "lfence",
        .mfence => "mfence",
        .sfence => "sfence",
        .mxcsr_load => "ldmxcsr",
        .mxcsr_store => "stmxcsr",
        else => unreachable,
    };
    var result = makeBase(address, 0xAE, op, if (valid) .executable else .recognized_unimplemented, mnemonic);
    result.modrm = modrm;
    result.sib = sib;
    result.operand = rm;
    result.width = if (prefixes.operand_size_override) .bits16 else .bits32;
    result.address_size_override = prefixes.address_size_override;
    result.segment_override = prefixes.segment_override;
    result.locked = prefixes.locked;
    result.repeated = prefixes.repeated;
    result.isa_path = if (fence_kind != null) "SSE/MEMORY-ORDER" else "SSE/MXCSR-MEMORY";
    if (!valid) {
        result.unsupported_reason = if (!prefix_valid)
            "LOCK, REP, operand-size, or address-size prefixes are not admitted for 0F AE fence/MXCSR forms"
        else if (selected_op == null)
            "0F AE requires a supported memory /2,/3 MXCSR operation or register LFENCE/MFENCE/SFENCE encoding"
        else
            "invalid 0F AE fence/MXCSR operand form";
    }
    if (op == .mxcsr_load or op == .mxcsr_store) {
        var operand_text: [64]u8 = undefined;
        try appendText(&result, "{s} {s}", .{ mnemonic, try formatRm32(&operand_text, rm) });
    } else {
        try appendText(&result, "{s}", .{mnemonic});
    }
    return finish(&result, bytes, cursor.offset);
}

fn isSsePackedFloatOpcode(opcode: u8, prefixes: PrefixState) bool {
    if (opcode == 0xC2) return true;
    if (opcode == 0x7C) return true;
    if (opcode == 0x5B or opcode == 0xE6) return true;
    if (opcode == 0x14 or opcode == 0x15) return !prefixes.repeated;
    return !prefixes.repeated and (opcode == 0x58 or opcode == 0x59 or opcode == 0x5C or opcode == 0x5D or opcode == 0x5F);
}

fn isSsePackedOpcode(opcode: u8) bool {
    return opcode == 0x54 or opcode == 0x55 or opcode == 0x56 or opcode == 0x57 or
        opcode == 0x60 or opcode == 0x61 or opcode == 0x62 or opcode == 0x63 or opcode == 0x67 or opcode == 0x68 or opcode == 0x70 or opcode == 0xC4 or opcode == 0xC6 or
        opcode == 0x74 or opcode == 0x75 or opcode == 0x76 or
        opcode == 0x69 or opcode == 0x6A or opcode == 0x6B or opcode == 0x6C or opcode == 0x6D or opcode == 0x71 or
        opcode == 0xD1 or opcode == 0xD2 or opcode == 0xD3 or opcode == 0xD5 or opcode == 0xDB or opcode == 0xDE or opcode == 0xE0 or opcode == 0xE1 or opcode == 0xE2 or opcode == 0xE3 or opcode == 0xED or
        opcode == 0xE4 or opcode == 0xE9 or opcode == 0xEB or opcode == 0xEF or opcode == 0xF5 or opcode == 0xF8 or opcode == 0xFC or
        opcode == 0xE5 or opcode == 0xF1 or opcode == 0xF2 or opcode == 0xF3 or opcode == 0xF9 or opcode == 0xFA or opcode == 0xFD or opcode == 0xFE or
        opcode == 0x72 or opcode == 0x73 or opcode == 0xF7;
}

fn isMmxIntegerPackedOpcode(opcode: u8) bool {
    return opcode == 0x60 or opcode == 0x61 or opcode == 0x62 or opcode == 0x63 or opcode == 0x67 or opcode == 0x70 or
        opcode == 0x74 or opcode == 0x75 or opcode == 0x76 or
        opcode == 0x68 or opcode == 0x69 or opcode == 0x6A or opcode == 0x6B or opcode == 0x71 or opcode == 0x72 or opcode == 0x73 or opcode == 0xD1 or opcode == 0xD2 or opcode == 0xD3 or
        opcode == 0xC4 or opcode == 0xD5 or opcode == 0xDB or opcode == 0xDE or opcode == 0xE0 or opcode == 0xE1 or opcode == 0xE3 or opcode == 0xE4 or opcode == 0xE5 or opcode == 0xE9 or opcode == 0xED or
        opcode == 0xE2 or opcode == 0xF1 or opcode == 0xF2 or opcode == 0xF3 or opcode == 0xEB or opcode == 0xEF or opcode == 0xF5 or opcode == 0xF9 or opcode == 0xFC or
        opcode == 0xF8 or opcode == 0xFA or opcode == 0xFD or opcode == 0xFE or opcode == 0xF7;
}

fn isSseScalarOpcode(opcode: u8) bool {
    return opcode == 0x2A or opcode == 0x2C or opcode == 0x2D or opcode == 0x2E or opcode == 0x2F or
        opcode == 0x51 or opcode == 0x52 or opcode == 0x53 or opcode == 0x58 or opcode == 0x59 or
        opcode == 0x5A or opcode == 0x5C or opcode == 0x5D or opcode == 0x5E or opcode == 0x5F;
}

fn sseScalarMnemonic(opcode: u8, prefixes: PrefixState) []const u8 {
    const ss = prefixes.repeated and !prefixes.repeat_not_equal;
    const sd = prefixes.repeated and prefixes.repeat_not_equal;
    const packed_double = prefixes.operand_size_override and !prefixes.repeated;
    return switch (opcode) {
        0x2A => if (ss) "cvtsi2ss" else if (sd) "cvtsi2sd" else if (packed_double) "cvtpi2pd" else "cvtpi2ps",
        0x2C => if (ss) "cvttss2si" else if (sd) "cvttsd2si" else if (packed_double) "cvttpd2pi" else "cvttps2pi",
        0x2D => if (ss) "cvtss2si" else if (sd) "cvtsd2si" else if (packed_double) "cvtpd2pi" else "cvtps2pi",
        0x2E => if (packed_double) "ucomisd" else "ucomiss",
        0x2F => if (packed_double) "comisd" else "comiss",
        0x51 => if (ss) "sqrtss" else if (sd) "sqrtsd" else if (packed_double) "sqrtpd" else "sqrtps",
        0x52 => if (ss) "rsqrtss" else if (packed_double) "rsqrtpd" else "rsqrtps",
        0x53 => if (ss) "rcpss" else "rcpps",
        0x58 => if (ss) "addss" else if (sd) "addsd" else if (packed_double) "addpd" else "addps",
        0x59 => if (ss) "mulss" else if (sd) "mulsd" else if (packed_double) "mulpd" else "mulps",
        0x5A => if (ss) "cvtss2sd" else if (sd) "cvtsd2ss" else if (packed_double) "cvtpd2ps" else "cvtps2pd",
        0x5C => if (ss) "subss" else if (sd) "subsd" else if (packed_double) "subpd" else "subps",
        0x5D => if (ss) "minss" else if (sd) "minsd" else if (packed_double) "minpd" else "minps",
        0x5E => if (ss) "divss" else if (sd) "divsd" else if (packed_double) "divpd" else "divps",
        0x5F => if (ss) "maxss" else if (sd) "maxsd" else if (packed_double) "maxpd" else "maxps",
        else => unreachable,
    };
}

fn decodeSseScalar(
    address: u32,
    opcode: u8,
    cursor: *scaffold.DecodeCursor,
    prefixes: PrefixState,
    bytes: []const u8,
) !DecodedInstruction {
    const modrm = try cursor.readModRm();
    var sib: ?Sib = null;
    const rm = try parseRm32(cursor, modrm, &sib);
    const mnemonic = sseScalarMnemonic(opcode, prefixes);
    const scalar_single = prefixes.repeated and !prefixes.repeat_not_equal and !prefixes.operand_size_override;
    const scalar_double = prefixes.repeated and prefixes.repeat_not_equal and !prefixes.operand_size_override;
    const packed_double = prefixes.operand_size_override and !prefixes.repeated;
    const kind: SseScalarKind = switch (opcode) {
        0x2A => .convert_i32_to_float,
        0x2C => .truncate_float_to_i32,
        0x2D => .convert_float_to_i32,
        0x2E => .compare_unordered,
        0x2F => .compare_ordered,
        0x51 => .square_root,
        0x52 => .reciprocal_square_root,
        0x53 => .reciprocal,
        0x58 => .add,
        0x59 => .multiply,
        0x5A => if (scalar_single) .convert_ss_to_sd else .convert_sd_to_ss,
        0x5C => .subtract,
        0x5D => .minimum,
        0x5E => .divide,
        0x5F => .maximum,
        else => unreachable,
    };
    const packed_mmx_form = (opcode == 0x2A or opcode == 0x2C or opcode == 0x2D) and !prefixes.repeated;
    const valid_prefix = switch (opcode) {
        0x2A, 0x2C, 0x2D => (scalar_single or scalar_double or packed_mmx_form) and
            !(prefixes.repeated and prefixes.operand_size_override) and !prefixes.locked,
        0x2E, 0x2F => !prefixes.repeated and !prefixes.locked,
        0x51, 0x52, 0x53 => (scalar_single or scalar_double) and !prefixes.locked and (opcode == 0x51 or scalar_single),
        0x5A => (scalar_single or scalar_double) and !prefixes.locked,
        0x58, 0x59, 0x5C, 0x5D, 0x5E, 0x5F => (scalar_single or scalar_double) and !prefixes.locked,
        else => false,
    };
    const valid_opcode_prefix = valid_prefix and !prefixes.address_size_override;
    const is_float_to_integer = opcode == 0x2C or opcode == 0x2D;
    const is_integer_to_float = opcode == 0x2A;
    const has_gpr_destination = is_float_to_integer and !packed_mmx_form;
    const has_mmx_destination = is_float_to_integer and packed_mmx_form;
    const is_packed_encoding = packed_mmx_form or (!scalar_single and !scalar_double and opcode != 0x2E and opcode != 0x2F);
    const is_double = scalar_double or (packed_double and (opcode == 0x2A or opcode == 0x2C or opcode == 0x2D or opcode == 0x2E or opcode == 0x2F));
    var result = makeBase(address, opcode, .sse_scalar, if (valid_opcode_prefix) .executable else .recognized_unimplemented, mnemonic);
    result.modrm = modrm;
    result.sib = sib;
    result.operand = rm;
    result.sse_scalar_kind = kind;
    result.sse_scalar_double = is_double;
    result.width = if (is_double and !has_gpr_destination) .bits64 else .bits32;
    result.segment_override = prefixes.segment_override;
    result.locked = prefixes.locked;
    result.repeated = prefixes.repeated;
    result.repeat_not_equal = prefixes.repeat_not_equal;
    result.isa_path = "SSE/SCALAR";
    if (has_gpr_destination) {
        result.register = registerFromBits(modrm.reg);
    } else {
        result.xmm_register = modrm.reg;
    }
    if (!valid_opcode_prefix) {
        result.unsupported_reason = if (prefixes.locked)
            "LOCK is invalid for legacy SSE scalar operations"
        else if (prefixes.address_size_override)
            "address-size override is not admitted for the current SSE scalar memory path"
        else if (is_packed_encoding)
            "packed SSE form is recognized but not implemented by the scalar execution path"
        else
            "prefix combination is not supported for this SSE scalar operation";
    }

    var rm_buf: [64]u8 = undefined;
    var destination_buf: [16]u8 = undefined;
    const source_text = if (packed_mmx_form and opcode == 0x2A and modrm.mod == 3)
        try std.fmt.bufPrint(&rm_buf, "mm{d}", .{modrm.rm})
    else if (packed_mmx_form and (opcode == 0x2C or opcode == 0x2D) and modrm.mod == 3)
        try std.fmt.bufPrint(&rm_buf, "xmm{d}", .{modrm.rm})
    else if (is_integer_to_float and modrm.mod == 3)
        try std.fmt.bufPrint(&rm_buf, "{s}", .{reg32Name(registerFromBits(modrm.rm))})
    else if (modrm.mod == 3)
        try std.fmt.bufPrint(&rm_buf, "xmm{d}", .{modrm.rm})
    else
        try formatRm32(&rm_buf, rm);
    const destination_text = if (has_gpr_destination)
        (if (result.width == .bits16) reg16Name(result.register.?) else reg32Name(result.register.?))
    else if (has_mmx_destination)
        try std.fmt.bufPrint(&destination_buf, "mm{d}", .{modrm.reg})
    else
        try std.fmt.bufPrint(&destination_buf, "xmm{d}", .{modrm.reg});
    if (opcode == 0x2E or opcode == 0x2F) {
        try appendText(&result, "{s} xmm{d}, {s}", .{ mnemonic, modrm.reg, source_text });
    } else {
        try appendText(&result, "{s} {s}, {s}", .{ mnemonic, destination_text, source_text });
    }
    return finish(&result, bytes, cursor.offset);
}

pub fn decodeInstruction(address: u32, bytes: []const u8) !DecodedInstruction {
    if (bytes.len == 0) return error.EndOfStream;

    var cursor = scaffold.DecodeCursor{ .bytes = bytes[0..@min(bytes.len, max_instruction_len)] };
    const prefixes = try parsePrefixes(&cursor);
    const opcode = try readU8(&cursor);

    const raw_address_override_supported = (opcode >= 0xE0 and opcode <= 0xE3) or opcode == 0xAC or opcode == 0xAD or opcode == 0xD7 or
        opcode == 0x06 or opcode == 0x07 or opcode == 0x0E or opcode == 0x16 or opcode == 0x17 or opcode == 0x1E or opcode == 0x1F or
        opcode == 0x27 or opcode == 0x2F or opcode == 0x37 or opcode == 0x3F or opcode == 0xD4 or opcode == 0xD5 or opcode == 0xD6 or
        (opcode == 0x0F and cursor.remaining() > 0 and switch (cursor.bytes[cursor.offset]) {
            0x0E, 0x31, 0x50, 0xA0, 0xA1, 0xA8, 0xA9, 0xC5, 0xD7 => true,
            else => false,
        });
    if (prefixes.address_size_override and !raw_address_override_supported) {
        var result = makeBase(address, opcode, .recognized_unimplemented, .recognized_unimplemented, "address-size-override");
        result.isa_path = "UNKNOWN";
        result.unsupported_reason = "16-bit addressing forms are not executable in the PE raw bridge yet";
        try appendText(&result, "db 0x{X:0>2}", .{opcode});
        return finish(&result, bytes, cursor.offset);
    }

    if (opcode >= 0xD8 and opcode <= 0xDF) return decodeX87(address, opcode, &cursor, prefixes, bytes);

    switch (opcode) {
        0x8C, 0x8E => return decodeSegmentMove(address, opcode, &cursor, prefixes, bytes),
        0x06, 0x07, 0x0E, 0x16, 0x17, 0x1E, 0x1F => {
            const is_push = opcode == 0x06 or opcode == 0x0E or opcode == 0x16 or opcode == 0x1E;
            const segment: scaffold.SegmentOverride = switch (opcode) {
                0x06, 0x07 => .es,
                0x0E => .cs,
                0x16, 0x17 => .ss,
                0x1E, 0x1F => .ds,
                else => unreachable,
            };
            return decodeSegmentStack(address, opcode, segment, is_push, &cursor, prefixes, bytes);
        },
        0x63 => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try parseRm32(&cursor, modrm, &sib);
            const valid = !prefixes.locked and !prefixes.repeated and !prefixes.operand_size_override;
            var result = makeBase(address, opcode, .arpl, if (valid) .executable else .recognized_unimplemented, "arpl");
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.register = registerFromBits(modrm.reg);
            result.width = .bits16;
            result.segment_override = prefixes.segment_override;
            result.locked = prefixes.locked;
            result.repeated = prefixes.repeated;
            result.isa_path = "ARPL";
            if (!valid) {
                result.unsupported_reason = if (prefixes.locked)
                    "LOCK is invalid for ARPL"
                else if (prefixes.repeated)
                    "REP prefixes are invalid for ARPL"
                else
                    "operand-size override is not admitted for the fixed 16-bit ARPL form";
            }
            var rm_buf: [64]u8 = undefined;
            const rm_text = if (modrm.mod == 3)
                try std.fmt.bufPrint(&rm_buf, "{s}", .{reg16Name(registerFromBits(modrm.rm))})
            else
                try formatRm32(&rm_buf, rm);
            try appendText(&result, "arpl {s}, {s}", .{ rm_text, reg16Name(result.register.?) });
            return finish(&result, bytes, cursor.offset);
        },
        0x40...0x47, 0x48...0x4F => {
            const is_increment = opcode < 0x48;
            const register: Register = @enumFromInt(@as(u4, @truncate(opcode & 7)));
            const mnemonic = if (is_increment) "inc" else "dec";
            var result = makeBase(address, opcode, if (is_increment) .inc_reg else .dec_reg, .executable, mnemonic);
            result.register = register;
            result.width = if (prefixes.operand_size_override) .bits16 else .bits32;
            try appendText(&result, "{s} {s}", .{ mnemonic, if (result.width == .bits16) reg16Name(register) else reg32Name(register) });
            return finish(&result, bytes, cursor.offset);
        },
        0x0F => {
            const second = try readU8(&cursor);
            if (second == 0x31) {
                const valid = !prefixes.locked and !prefixes.repeated;
                var result = makeBase(address, second, .rdtsc, if (valid) .executable else .recognized_unimplemented, "rdtsc");
                result.locked = prefixes.locked;
                result.repeated = prefixes.repeated;
                result.address_size_override = prefixes.address_size_override;
                result.isa_path = "RDTSC";
                if (!valid) result.unsupported_reason = "LOCK/REP prefixes are invalid for RDTSC";
                try appendText(&result, "rdtsc", .{});
                return finish(&result, bytes, cursor.offset);
            } else if (second == 0x50 or second == 0xC5 or second == 0xD7) {
                return decodeSseIntegerExtract(address, second, &cursor, prefixes, bytes);
            } else if (second == 0x0E) {
                const valid = !prefixes.locked and !prefixes.repeated and !prefixes.operand_size_override;
                var result = makeBase(address, second, .emms, if (valid) .executable else .recognized_unimplemented, "femms");
                result.locked = prefixes.locked;
                result.repeated = prefixes.repeated;
                result.isa_path = "MMX/FEMMS";
                if (!valid) result.unsupported_reason = "prefixes are invalid for FEMMS";
                try appendText(&result, "femms", .{});
                return finish(&result, bytes, cursor.offset);
            } else if (second == 0xA0 or second == 0xA1 or second == 0xA8 or second == 0xA9) {
                const is_push = second == 0xA0 or second == 0xA8;
                const segment: scaffold.SegmentOverride = if (second == 0xA0 or second == 0xA1) .fs else .gs;
                return decodeSegmentStack(address, second, segment, is_push, &cursor, prefixes, bytes);
            } else if (second == 0x38) {
                const third = try readU8(&cursor);
                return decodeSsePacked38(address, third, &cursor, prefixes, bytes);
            } else if (second == 0x0F) {
                return decode3DNow(address, &cursor, prefixes, bytes);
            } else if (second == 0x18 or second == 0x0D) {
                return decodePrefetch(address, second, &cursor, prefixes, bytes);
            } else if (second == 0xAE) {
                return decodeSseFence(address, &cursor, prefixes, bytes);
            } else if (isXmmMoveOpcode(second)) {
                return decodeXmmMove(address, second, &cursor, prefixes, bytes);
            } else if (isSsePackedFloatOpcode(second, prefixes)) {
                return decodeSsePackedFloat(address, second, &cursor, prefixes, bytes);
            } else if (isSseScalarOpcode(second)) {
                return decodeSseScalar(address, second, &cursor, prefixes, bytes);
            } else if (isSsePackedOpcode(second)) {
                return decodeSsePacked(address, second, &cursor, prefixes, bytes);
            } else if (second == 0x77) {
                const valid = !prefixes.locked and !prefixes.repeated and !prefixes.operand_size_override;
                var result = makeBase(address, second, .emms, if (valid) .executable else .recognized_unimplemented, "emms");
                result.isa_path = "MMX/EMMS";
                if (!valid) result.unsupported_reason = "prefixes are invalid for EMMS";
                try appendText(&result, "emms", .{});
                return finish(&result, bytes, cursor.offset);
            } else if (second == 0x1F) {
                const modrm = try cursor.readModRm();
                var sib: ?Sib = null;
                const rm = try parseRm32(&cursor, modrm, &sib);
                var result = makeBase(address, second, .nop, .executable, "nop");
                result.modrm = modrm;
                result.sib = sib;
                result.operand = rm;
                result.segment_override = prefixes.segment_override;
                if (modrm.reg != 0) {
                    result.op = .recognized_unimplemented;
                    result.status = .recognized_unimplemented;
                    result.unsupported_reason = "0F 1F is only defined for the /0 multi-byte NOP form";
                }
                var rm_buf: [64]u8 = undefined;
                const rm_text = try formatRm32(&rm_buf, rm);
                try appendText(&result, "nop {s}", .{rm_text});
                return finish(&result, bytes, cursor.offset);
            } else if (second == 0xA2) {
                var result = makeBase(address, second, .cpuid, .executable, "cpuid");
                result.isa_path = "CPU/CPUID.inc";
                try appendText(&result, "cpuid", .{});
                return finish(&result, bytes, cursor.offset);
            } else if (second >= 0x80 and second <= 0x8F) {
                const relative = try readI32(&cursor);
                const condition: u4 = @truncate(second & 0x0F);
                const mnemonic = conditionMnemonic(condition);
                var result = makeBase(address, second, .jcc_rel, .executable, mnemonic);
                result.control = .conditional_jump;
                result.condition = condition;
                result.isa_path = conditionIsaPath(condition);
                result.transfer = highway.relativeControl(.conditional_jump, address, @intCast(cursor.offset), relative, true);
                result.target = @truncate(result.transfer.?.target);
                try appendText(&result, "{s} 0x{X:0>8}", .{ mnemonic, result.target });
                return finish(&result, bytes, cursor.offset);
            } else if (second >= 0x40 and second <= 0x4F) {
                const modrm = try cursor.readModRm();
                var sib: ?Sib = null;
                const rm = try parseRm32(&cursor, modrm, &sib);
                const condition: u4 = @truncate(second & 0x0F);
                const mnemonic = cmovMnemonic(condition);
                var result = makeBase(address, second, .cmovcc, .executable, mnemonic);
                result.modrm = modrm;
                result.sib = sib;
                result.operand = rm;
                result.register = registerFromBits(modrm.reg);
                result.width = if (prefixes.operand_size_override) .bits16 else .bits32;
                result.condition = condition;
                result.segment_override = prefixes.segment_override;
                result.locked = prefixes.locked;
                result.repeated = prefixes.repeated;
                result.isa_path = "CMOVcc";
                if (prefixes.locked or prefixes.repeated) {
                    result.op = .recognized_unimplemented;
                    result.status = .recognized_unimplemented;
                    result.unsupported_reason = "LOCK/REP prefixes are invalid for CMOVcc";
                }
                var rm_buf: [64]u8 = undefined;
                const rm_text = try formatRm32(&rm_buf, rm);
                try appendText(&result, "{s} {s}, {s}", .{ mnemonic, if (result.width == .bits16) reg16Name(result.register.?) else reg32Name(result.register.?), rm_text });
                return finish(&result, bytes, cursor.offset);
            } else if (second >= 0x90 and second <= 0x9F) {
                const modrm = try cursor.readModRm();
                var sib: ?Sib = null;
                const rm = try parseRm32(&cursor, modrm, &sib);
                const condition: u4 = @truncate(second & 0x0F);
                const mnemonic = setccMnemonic(condition);
                var result = makeBase(address, second, .setcc, .executable, mnemonic);
                result.modrm = modrm;
                result.sib = sib;
                result.operand = rm;
                result.width = .bits8;
                result.condition = condition;
                result.segment_override = prefixes.segment_override;
                result.locked = prefixes.locked;
                if (modrm.mod == 3) result.byte_rm_register = ByteRegister.fromEncoding(modrm.rm);
                if (prefixes.locked) {
                    result.op = .recognized_unimplemented;
                    result.status = .recognized_unimplemented;
                    result.unsupported_reason = "LOCK is invalid on SETcc";
                }
                var rm_buf: [64]u8 = undefined;
                const rm_text = if (result.byte_rm_register) |byte_reg|
                    try std.fmt.bufPrint(&rm_buf, "{s}", .{byteRegisterName(byte_reg)})
                else
                    try formatRm32(&rm_buf, rm);
                try appendText(&result, "{s} {s}", .{ mnemonic, rm_text });
                return finish(&result, bytes, cursor.offset);
            } else if (second == 0xB6 or second == 0xB7 or second == 0xBE or second == 0xBF) {
                const modrm = try cursor.readModRm();
                var sib: ?Sib = null;
                const rm = try parseRm32(&cursor, modrm, &sib);
                const source_width: highway.Width = if (second == 0xB6 or second == 0xBE) .bits8 else .bits16;
                const destination_width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
                const sign_extend = second == 0xBE or second == 0xBF;
                const destination = registerFromBits(modrm.reg);
                const mnemonic: []const u8 = if (sign_extend) "movsx" else "movzx";
                var result = makeBase(address, second, .mov_extend, .executable, mnemonic);
                result.modrm = modrm;
                result.sib = sib;
                result.operand = rm;
                result.register = destination;
                result.width = destination_width;
                result.source_width = source_width;
                result.sign_extend = sign_extend;
                result.segment_override = prefixes.segment_override;
                result.locked = prefixes.locked;
                result.isa_path = if (sign_extend) "MOV/MOVSX.inc" else "MOV/MOVZX.inc";
                if (destination_width.bits() <= source_width.bits()) {
                    result.op = .recognized_unimplemented;
                    result.status = .recognized_unimplemented;
                    result.unsupported_reason = "MOVSX/MOVZX destination must be wider than its source";
                } else if (prefixes.locked) {
                    result.op = .recognized_unimplemented;
                    result.status = .recognized_unimplemented;
                    result.unsupported_reason = "LOCK is invalid for MOVSX/MOVZX";
                }
                var rm_buf: [64]u8 = undefined;
                const rm_text = if (source_width == .bits8 and modrm.mod == 3) blk: {
                    result.byte_rm_register = ByteRegister.fromEncoding(modrm.rm);
                    break :blk try std.fmt.bufPrint(&rm_buf, "{s}", .{byteRegisterName(result.byte_rm_register.?)});
                } else try formatRm32(&rm_buf, rm);
                const destination_text = if (destination_width == .bits16) reg16Name(destination) else reg32Name(destination);
                try appendText(&result, "{s} {s}, {s}", .{ mnemonic, destination_text, rm_text });
                return finish(&result, bytes, cursor.offset);
            } else if (second == 0xBC or second == 0xBD) {
                const modrm = try cursor.readModRm();
                var sib: ?Sib = null;
                const rm = try parseRm32(&cursor, modrm, &sib);
                const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
                const mnemonic: []const u8 = if (second == 0xBC) "bsf" else "bsr";
                const valid = !prefixes.locked and !prefixes.repeated;
                var result = makeBase(address, second, if (valid) .bit_scan else .recognized_unimplemented, if (valid) .executable else .recognized_unimplemented, mnemonic);
                result.modrm = modrm;
                result.sib = sib;
                result.operand = rm;
                result.register = registerFromBits(modrm.reg);
                result.width = width;
                result.segment_override = prefixes.segment_override;
                result.locked = prefixes.locked;
                result.repeated = prefixes.repeated;
                result.isa_path = "BIT-SCAN/BSF-BSR";
                if (!valid) result.unsupported_reason = if (prefixes.locked)
                    "LOCK is invalid for BSF/BSR"
                else
                    "REP prefixes are invalid for BSF/BSR";
                var rm_buf: [64]u8 = undefined;
                const rm_text = try formatRm32(&rm_buf, rm);
                const destination = if (width == .bits16) reg16Name(result.register.?) else reg32Name(result.register.?);
                try appendText(&result, "{s} {s}, {s}", .{ mnemonic, destination, rm_text });
                return finish(&result, bytes, cursor.offset);
            } else if (second == 0xAF) {
                const modrm = try cursor.readModRm();
                var sib: ?Sib = null;
                const rm = try parseRm32(&cursor, modrm, &sib);
                const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
                const destination = registerFromBits(modrm.reg);
                var result = makeBase(address, second, .imul_rm, .executable, "imul");
                result.modrm = modrm;
                result.sib = sib;
                result.operand = rm;
                result.register = destination;
                result.width = width;
                result.segment_override = prefixes.segment_override;
                result.locked = prefixes.locked;
                if (prefixes.locked) {
                    result.op = .recognized_unimplemented;
                    result.status = .recognized_unimplemented;
                    result.unsupported_reason = "LOCK is invalid on two-operand IMUL";
                }
                var rm_buf: [64]u8 = undefined;
                const rm_text = try formatRm32(&rm_buf, rm);
                try appendText(&result, "imul {s}, {s}", .{ if (width == .bits16) reg16Name(destination) else reg32Name(destination), rm_text });
                return finish(&result, bytes, cursor.offset);
            } else if (second == 0xC0 or second == 0xC1) {
                const modrm = try cursor.readModRm();
                var sib: ?Sib = null;
                const rm = try parseRm32(&cursor, modrm, &sib);
                const width: highway.Width = if (second == 0xC0)
                    .bits8
                else if (prefixes.operand_size_override)
                    .bits16
                else
                    .bits32;
                const source = registerFromBits(modrm.reg);
                var result = makeBase(address, second, .xadd, .executable, "xadd");
                result.modrm = modrm;
                result.sib = sib;
                result.operand = rm;
                result.register = source;
                result.width = width;
                result.segment_override = prefixes.segment_override;
                result.locked = prefixes.locked;
                result.isa_path = "XADD/XADD.inc";
                if (width == .bits8) result.byte_register = ByteRegister.fromEncoding(modrm.reg);
                if (modrm.mod == 3 and width == .bits8) result.byte_rm_register = ByteRegister.fromEncoding(modrm.rm);
                if (prefixes.repeated or (prefixes.locked and modrm.mod == 3)) {
                    result.op = .recognized_unimplemented;
                    result.status = .recognized_unimplemented;
                    result.unsupported_reason = if (prefixes.repeated)
                        "REP prefixes are invalid for XADD"
                    else
                        "LOCK requires a memory destination for XADD";
                }
                var rm_buf: [64]u8 = undefined;
                const rm_text = if (width == .bits8 and modrm.mod == 3)
                    try std.fmt.bufPrint(&rm_buf, "{s}", .{byteRegisterName(result.byte_rm_register.?)})
                else
                    try formatRm32(&rm_buf, rm);
                const source_text = if (width == .bits8)
                    byteRegisterName(result.byte_register.?)
                else if (width == .bits16)
                    reg16Name(source)
                else
                    reg32Name(source);
                try appendText(&result, "xadd {s}, {s}", .{ rm_text, source_text });
                return finish(&result, bytes, cursor.offset);
            } else if (second == 0xA4 or second == 0xA5 or second == 0xAC or second == 0xAD) {
                const modrm = try cursor.readModRm();
                var sib: ?Sib = null;
                const rm = try parseRm32(&cursor, modrm, &sib);
                const uses_cl = second == 0xA5 or second == 0xAD;
                const immediate: u32 = if (uses_cl) 0 else try readU8(&cursor);
                const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
                const is_left = second == 0xA4 or second == 0xA5;
                const mnemonic = if (is_left) "shld" else "shrd";
                const source = registerFromBits(modrm.reg);
                var result = makeBase(address, second, .double_shift, .executable, mnemonic);
                result.modrm = modrm;
                result.sib = sib;
                result.operand = rm;
                result.register = source;
                result.width = width;
                result.immediate = immediate;
                result.shift_from_cl = uses_cl;
                result.segment_override = prefixes.segment_override;
                result.locked = prefixes.locked;
                if (prefixes.locked and modrm.mod == 3) {
                    result.op = .recognized_unimplemented;
                    result.status = .recognized_unimplemented;
                    result.unsupported_reason = "LOCK requires a memory destination for SHLD/SHRD";
                }
                var rm_buf: [64]u8 = undefined;
                const rm_text = try formatRm32(&rm_buf, rm);
                if (uses_cl) {
                    try appendText(&result, "{s} {s}, {s}, cl", .{ mnemonic, rm_text, reg32Name(source) });
                } else {
                    try appendText(&result, "{s} {s}, {s}, {d}", .{ mnemonic, rm_text, reg32Name(source), immediate });
                }
                return finish(&result, bytes, cursor.offset);
            } else if (second == 0xBA) {
                const modrm = try cursor.readModRm();
                var sib: ?Sib = null;
                const rm = try parseRm32(&cursor, modrm, &sib);
                const immediate: u32 = try readU8(&cursor);
                const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
                const mnemonic: []const u8 = switch (modrm.reg) {
                    4 => "bt",
                    5 => "bts",
                    6 => "btr",
                    7 => "btc",
                    else => "db",
                };
                var result = makeBase(address, second, .bit_test_immediate, .executable, mnemonic);
                result.modrm = modrm;
                result.sib = sib;
                result.operand = rm;
                result.width = width;
                result.immediate = immediate;
                result.segment_override = prefixes.segment_override;
                result.locked = prefixes.locked;
                if (modrm.reg < 4) {
                    result.op = .recognized_unimplemented;
                    result.status = .recognized_unimplemented;
                    result.unsupported_reason = "0F BA requires Group8 extensions /4 through /7";
                } else if (prefixes.locked and (modrm.reg == 4 or modrm.mod == 3)) {
                    result.op = .recognized_unimplemented;
                    result.status = .recognized_unimplemented;
                    result.unsupported_reason = "LOCK is valid only for memory BTS/BTR/BTC";
                }
                var rm_buf: [64]u8 = undefined;
                const rm_text = try formatRm32(&rm_buf, rm);
                try appendText(&result, "{s} {s}, {d}", .{ mnemonic, rm_text, immediate });
                return finish(&result, bytes, cursor.offset);
            } else if (second == 0xA3 or second == 0xAB or second == 0xB3 or second == 0xBB) {
                const modrm = try cursor.readModRm();
                var sib: ?Sib = null;
                const rm = try parseRm32(&cursor, modrm, &sib);
                const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
                const source = registerFromBits(modrm.reg);
                const mnemonic: []const u8 = switch (second) {
                    0xA3 => "bt",
                    0xAB => "bts",
                    0xB3 => "btr",
                    0xBB => "btc",
                    else => unreachable,
                };
                var result = makeBase(address, second, .bit_test_register, .executable, mnemonic);
                result.modrm = modrm;
                result.sib = sib;
                result.operand = rm;
                result.register = source;
                result.width = width;
                result.segment_override = prefixes.segment_override;
                result.locked = prefixes.locked;
                if (prefixes.repeated or (prefixes.locked and (second == 0xA3 or modrm.mod == 3))) {
                    result.op = .recognized_unimplemented;
                    result.status = .recognized_unimplemented;
                    result.unsupported_reason = if (prefixes.repeated)
                        "REP prefixes are invalid on BT/BTS/BTR/BTC"
                    else if (second == 0xA3)
                        "LOCK is invalid on read-only BT"
                    else
                        "LOCK is valid only for memory BTS/BTR/BTC";
                }
                var rm_buf: [64]u8 = undefined;
                const rm_text = try formatRm32(&rm_buf, rm);
                const source_text = if (width == .bits16) reg16Name(source) else reg32Name(source);
                try appendText(&result, "{s} {s}, {s}", .{ mnemonic, rm_text, source_text });
                return finish(&result, bytes, cursor.offset);
            } else if (second >= 0xC8 and second <= 0xCF) {
                const register: Register = @enumFromInt(@as(u4, @truncate(second & 7)));
                var result = makeBase(address, second, .bswap_reg, .executable, "bswap");
                result.register = register;
                result.width = .bits32;
                result.locked = prefixes.locked;
                result.repeated = prefixes.repeated;
                if (prefixes.locked or prefixes.repeated or prefixes.operand_size_override) {
                    result.op = .recognized_unimplemented;
                    result.status = .recognized_unimplemented;
                    result.unsupported_reason = if (prefixes.operand_size_override)
                        "16-bit BSWAP is not defined by the i386 raw bridge"
                    else
                        "LOCK/REP prefixes are invalid on BSWAP";
                }
                try appendText(&result, "bswap {s}", .{reg32Name(register)});
                return finish(&result, bytes, cursor.offset);
            }
            var result = makeBase(address, opcode, .recognized_unimplemented, .recognized_unimplemented, "db");
            result.isa_path = "UNKNOWN";
            result.unsupported_reason = "two-byte opcode is not decoded by the PE raw bridge yet";
            try appendText(&result, "db 0x0F, 0x{X:0>2}", .{second});
            return finish(&result, bytes, cursor.offset);
        },
        0x27, 0x2F, 0x37, 0x3F => {
            const mnemonic: []const u8 = switch (opcode) {
                0x27 => "daa",
                0x2F => "das",
                0x37 => "aaa",
                0x3F => "aas",
                else => unreachable,
            };
            const valid = !prefixes.locked;
            var result = makeBase(address, opcode, if (valid) .decimal_adjust else .recognized_unimplemented, if (valid) .executable else .recognized_unimplemented, mnemonic);
            result.isa_path = "BCD/DECIMAL-ADJUST";
            result.locked = prefixes.locked;
            if (!valid) result.unsupported_reason = "LOCK is invalid for decimal-adjust instructions";
            try appendText(&result, "{s}", .{mnemonic});
            return finish(&result, bytes, cursor.offset);
        },
        0xD4, 0xD5 => {
            const base = try readU8(&cursor);
            const is_aam = opcode == 0xD4;
            const valid = !prefixes.locked and !prefixes.repeated and (!is_aam or base != 0);
            var result = makeBase(address, opcode, if (valid) .ascii_adjust else .recognized_unimplemented, if (valid) .executable else .recognized_unimplemented, if (is_aam) "aam" else "aad");
            result.immediate = base;
            result.isa_path = if (is_aam) "BCD/AAM" else "BCD/AAD";
            result.locked = prefixes.locked;
            result.repeated = prefixes.repeated;
            if (!valid) result.unsupported_reason = if (prefixes.locked)
                "LOCK is invalid for AAM/AAD"
            else if (prefixes.repeated)
                "REP prefixes are invalid for AAM/AAD"
            else
                "AAM base zero raises #DE; raw bridge cannot deliver guest divide exceptions yet";
            try appendText(&result, "{s} {d}", .{ if (is_aam) "aam" else "aad", base });
            return finish(&result, bytes, cursor.offset);
        },
        0xD6 => {
            // SALC is an undocumented, but long-established x86 instruction:
            // AL becomes 0xFF when CF is set and 0 otherwise. Operand/address
            // size and segment prefixes do not change its operation. LOCK and
            // REP are not admitted by this bridge.
            const valid = !prefixes.locked and !prefixes.repeated;
            var result = makeBase(address, opcode, if (valid) .salc else .recognized_unimplemented, if (valid) .executable else .recognized_unimplemented, "salc");
            result.isa_path = "FLAGS/SALC";
            result.locked = prefixes.locked;
            result.repeated = prefixes.repeated;
            if (!valid) result.unsupported_reason = if (prefixes.locked)
                "LOCK is invalid for SALC"
            else
                "REP prefixes are not admitted for SALC";
            try appendText(&result, "salc", .{});
            return finish(&result, bytes, cursor.offset);
        },
        0x9C, 0x9D => {
            const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
            const is_push = opcode == 0x9C;
            var result = makeBase(address, opcode, if (is_push) .push_flags else .pop_flags, .executable, if (is_push) "pushf" else "popf");
            result.width = width;
            result.isa_path = if (is_push)
                (if (width == .bits16) "PUSH/PUSHF.inc" else "PUSH/PUSHFD.inc")
            else
                "UNKNOWN";
            try appendText(&result, "{s}", .{if (is_push) (if (width == .bits16) "pushf" else "pushfd") else if (width == .bits16) "popf" else "popfd"});
            return finish(&result, bytes, cursor.offset);
        },
        0x9E => {
            var result = makeBase(address, opcode, .sahf, .executable, "sahf");
            result.isa_path = "FLAGS/SAHF";
            try appendText(&result, "sahf", .{});
            return finish(&result, bytes, cursor.offset);
        },
        0x9F => {
            var result = makeBase(address, opcode, .lahf, .executable, "lahf");
            result.isa_path = "FLAGS/LAHF";
            try appendText(&result, "lahf", .{});
            return finish(&result, bytes, cursor.offset);
        },
        0xF5, 0xF8, 0xF9 => {
            const op: RawOp = switch (opcode) {
                0xF5 => .complement_carry_flag,
                0xF8 => .clear_carry_flag,
                0xF9 => .set_carry_flag,
                else => unreachable,
            };
            const mnemonic: []const u8 = switch (opcode) {
                0xF5 => "cmc",
                0xF8 => "clc",
                0xF9 => "stc",
                else => unreachable,
            };
            var result = makeBase(address, opcode, op, .executable, mnemonic);
            result.isa_path = "FLAGS/CARRY-CONTROL";
            if (prefixes.locked) {
                result.op = .recognized_unimplemented;
                result.status = .recognized_unimplemented;
                result.unsupported_reason = "LOCK is invalid on carry-flag control instructions";
            }
            try appendText(&result, "{s}", .{mnemonic});
            return finish(&result, bytes, cursor.offset);
        },
        0x99 => {
            const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
            const mnemonic: []const u8 = if (width == .bits16) "cwd" else "cdq";
            var result = makeBase(address, opcode, .sign_extend_accumulator, .executable, mnemonic);
            result.width = width;
            result.locked = prefixes.locked;
            result.repeated = prefixes.repeated;
            result.isa_path = "CONVERT/CWD-CDQ.inc";
            if (prefixes.locked or prefixes.repeated) {
                result.op = .recognized_unimplemented;
                result.status = .recognized_unimplemented;
                result.unsupported_reason = "LOCK/REP prefixes are invalid on CWD/CDQ";
            }
            try appendText(&result, "{s}", .{mnemonic});
            return finish(&result, bytes, cursor.offset);
        },
        0x98 => {
            const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
            const mnemonic: []const u8 = if (width == .bits16) "cbw" else "cwde";
            var result = makeBase(address, opcode, .sign_extend_accumulator, .executable, mnemonic);
            result.width = width;
            result.locked = prefixes.locked;
            result.repeated = prefixes.repeated;
            result.isa_path = "CONVERT/CBW-CWDE.inc";
            if (prefixes.locked or prefixes.repeated) {
                result.op = .recognized_unimplemented;
                result.status = .recognized_unimplemented;
                result.unsupported_reason = "LOCK/REP prefixes are invalid on CBW/CWDE";
            }
            try appendText(&result, "{s}", .{mnemonic});
            return finish(&result, bytes, cursor.offset);
        },
        0x90 => {
            var result = makeBase(address, opcode, .nop, .executable, "nop");
            try appendText(&result, "nop", .{});
            return finish(&result, bytes, cursor.offset);
        },
        0xE0...0xE3 => {
            const displacement = try readI8(&cursor);
            const mnemonic: []const u8 = switch (opcode) {
                0xE0 => "loopne",
                0xE1 => "loope",
                0xE2 => "loop",
                0xE3 => if (prefixes.address_size_override) "jcxz" else "jecxz",
                else => unreachable,
            };
            const valid = !prefixes.locked and !prefixes.repeated;
            var result = makeBase(address, opcode, if (valid) .loop_rel else .recognized_unimplemented, if (valid) .executable else .recognized_unimplemented, mnemonic);
            result.control = .conditional_jump;
            result.address_size_override = prefixes.address_size_override;
            result.transfer = highway.relativeControl(.conditional_jump, address, @intCast(cursor.offset), displacement, true);
            result.target = @truncate(result.transfer.?.target);
            result.isa_path = "LOOP/LOOP.inc";
            if (!valid) {
                result.unsupported_reason = if (prefixes.locked)
                    "LOCK is invalid for LOOP/JECXZ"
                else
                    "REP prefixes are invalid for LOOP/JECXZ";
            }
            try appendText(&result, "{s} 0x{X:0>8}", .{ mnemonic, result.target });
            return finish(&result, bytes, cursor.offset);
        },
        0x9B => {
            // The raw PE model executes x87 operations synchronously and does
            // not queue deferred x87 exceptions, so FWAIT only advances EIP.
            var result = makeBase(address, opcode, .nop, .executable, "fwait");
            result.isa_path = "X87/X87.inc";
            try appendText(&result, "fwait", .{});
            return finish(&result, bytes, cursor.offset);
        },
        0xFC, 0xFD => {
            const set = opcode == 0xFD;
            var result = makeBase(address, opcode, if (set) .set_direction_flag else .clear_direction_flag, .executable, if (set) "std" else "cld");
            result.isa_path = if (set) "FLAGS/STD" else "FLAGS/CLD";
            try appendText(&result, "{s}", .{if (set) "std" else "cld"});
            return finish(&result, bytes, cursor.offset);
        },
        0xD7 => {
            const valid = !prefixes.locked;
            var result = makeBase(address, opcode, if (valid) .xlat else .recognized_unimplemented, if (valid) .executable else .recognized_unimplemented, "xlat");
            result.address_size_override = prefixes.address_size_override;
            result.segment_override = prefixes.segment_override;
            result.isa_path = "XLAT/XLATB";
            if (!valid) result.unsupported_reason = "LOCK is invalid for XLAT";
            try appendText(&result, "xlat", .{});
            return finish(&result, bytes, cursor.offset);
        },
        0x91...0x97 => {
            const register: Register = @enumFromInt(@as(u4, @truncate(opcode & 7)));
            const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
            var result = makeBase(address, opcode, .xchg_eax_reg, .executable, "xchg");
            result.register = register;
            result.width = width;
            result.isa_path = "XCHG/XCHG.inc";
            if (prefixes.locked) {
                result.op = .recognized_unimplemented;
                result.status = .recognized_unimplemented;
                result.unsupported_reason = "LOCK is invalid for register XCHG";
            }
            const accumulator = if (width == .bits16) "ax" else "eax";
            const other = if (width == .bits16) reg16Name(register) else reg32Name(register);
            try appendText(&result, "xchg {s}, {s}", .{ accumulator, other });
            return finish(&result, bytes, cursor.offset);
        },
        0xAC, 0xAD => {
            const width: highway.Width = if (opcode == 0xAC)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            const mnemonic: []const u8 = if (width == .bits8) "lodsb" else if (width == .bits16) "lodsw" else "lodsd";
            const valid = !prefixes.locked;
            var result = makeBase(address, opcode, if (valid) .string_lods else .recognized_unimplemented, if (valid) .executable else .recognized_unimplemented, mnemonic);
            result.width = width;
            result.segment_override = prefixes.segment_override;
            result.repeated = prefixes.repeated;
            result.repeat_not_equal = prefixes.repeat_not_equal;
            result.address_size_override = prefixes.address_size_override;
            result.isa_path = "STRING-OPS/LODS";
            if (!valid) result.unsupported_reason = "LOCK is invalid for LODS";
            const repeat_text: []const u8 = if (!prefixes.repeated) "" else if (prefixes.repeat_not_equal) "repne " else "rep ";
            try appendText(&result, "{s}{s}", .{ repeat_text, mnemonic });
            return finish(&result, bytes, cursor.offset);
        },
        0xA4, 0xA5 => {
            const width: highway.Width = if (opcode == 0xA4)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            const mnemonic: []const u8 = if (width == .bits8) "movsb" else if (width == .bits16) "movsw" else "movsd";
            var result = makeBase(address, opcode, .string_movs, .executable, mnemonic);
            result.width = width;
            result.segment_override = prefixes.segment_override;
            result.repeated = prefixes.repeated;
            result.isa_path = "STRING-OPS/MOVS";
            if (prefixes.locked) {
                result.op = .recognized_unimplemented;
                result.status = .recognized_unimplemented;
                result.unsupported_reason = "LOCK is invalid for MOVS";
            }
            try appendText(&result, "{s}{s}", .{ if (prefixes.repeated) "rep " else "", mnemonic });
            return finish(&result, bytes, cursor.offset);
        },
        0xA6, 0xA7 => {
            const width: highway.Width = if (opcode == 0xA6)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            const mnemonic: []const u8 = if (width == .bits8) "cmpsb" else if (width == .bits16) "cmpsw" else "cmpsd";
            var result = makeBase(address, opcode, .string_cmps, .executable, mnemonic);
            result.width = width;
            result.segment_override = prefixes.segment_override;
            result.repeated = prefixes.repeated;
            result.repeat_not_equal = prefixes.repeat_not_equal;
            result.isa_path = "STRING-OPS/CMPS";
            if (prefixes.locked) {
                result.op = .recognized_unimplemented;
                result.status = .recognized_unimplemented;
                result.unsupported_reason = "LOCK is invalid for CMPS";
            }
            const repeat_text: []const u8 = if (!prefixes.repeated) "" else if (prefixes.repeat_not_equal) "repne " else "repe ";
            try appendText(&result, "{s}{s}", .{ repeat_text, mnemonic });
            return finish(&result, bytes, cursor.offset);
        },
        0xAA, 0xAB => {
            const width: highway.Width = if (opcode == 0xAA)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            const mnemonic: []const u8 = if (width == .bits8) "stosb" else if (width == .bits16) "stosw" else "stosd";
            var result = makeBase(address, opcode, .string_stos, .executable, mnemonic);
            result.width = width;
            result.repeated = prefixes.repeated;
            result.isa_path = "STRING-OPS/STOS";
            if (prefixes.locked) {
                result.op = .recognized_unimplemented;
                result.status = .recognized_unimplemented;
                result.unsupported_reason = "LOCK is invalid for STOS";
            }
            try appendText(&result, "{s}{s}", .{ if (prefixes.repeated) "rep " else "", mnemonic });
            return finish(&result, bytes, cursor.offset);
        },
        0xAE, 0xAF => {
            const width: highway.Width = if (opcode == 0xAE)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            const mnemonic: []const u8 = if (width == .bits8) "scasb" else if (width == .bits16) "scasw" else "scasd";
            var result = makeBase(address, opcode, .string_scas, .executable, mnemonic);
            result.width = width;
            result.repeated = prefixes.repeated;
            result.repeat_not_equal = prefixes.repeat_not_equal;
            result.isa_path = "STRING-OPS/SCAS";
            if (prefixes.locked) {
                result.op = .recognized_unimplemented;
                result.status = .recognized_unimplemented;
                result.unsupported_reason = "LOCK is invalid for SCAS";
            }
            const repeat_text: []const u8 = if (!prefixes.repeated) "" else if (prefixes.repeat_not_equal) "repne " else "repe ";
            try appendText(&result, "{s}{s}", .{ repeat_text, mnemonic });
            return finish(&result, bytes, cursor.offset);
        },
        0xC2, 0xC3 => {
            const stack_cleanup = if (opcode == 0xC2) try readU16(&cursor) else 0;
            var result = makeBase(address, opcode, .ret, .executable, "ret");
            result.control = .near_return;
            result.immediate = stack_cleanup;
            if (opcode == 0xC2) {
                try appendText(&result, "ret 0x{X}", .{stack_cleanup});
            } else {
                try appendText(&result, "ret", .{});
            }
            return finish(&result, bytes, cursor.offset);
        },
        0x60, 0x61 => {
            const is_pusha = opcode == 0x60;
            const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
            const mnemonic = if (is_pusha)
                (if (width == .bits16) "pusha" else "pushad")
            else
                (if (width == .bits16) "popa" else "popad");
            const supported = !prefixes.locked and !prefixes.repeated;
            var result = makeBase(
                address,
                opcode,
                if (is_pusha) .pusha else .popa,
                if (supported) .executable else .recognized_unimplemented,
                mnemonic,
            );
            result.width = width;
            result.isa_path = if (is_pusha) "PUSH/PUSHA.inc" else "POP/POPA.inc";
            if (!supported) result.unsupported_reason = "LOCK/REP prefixes are invalid for PUSHA/POPA";
            try appendText(&result, "{s}", .{mnemonic});
            return finish(&result, bytes, cursor.offset);
        },
        0x50...0x57 => {
            const reg: Register = @enumFromInt(@as(u4, @truncate(opcode - 0x50)));
            var result = makeBase(address, opcode, .push_reg, .executable, "push");
            result.register = reg;
            try appendText(&result, "push {s}", .{reg32Name(reg)});
            return finish(&result, bytes, cursor.offset);
        },
        0x58...0x5F => {
            const reg: Register = @enumFromInt(@as(u4, @truncate(opcode - 0x58)));
            var result = makeBase(address, opcode, .pop_reg, .executable, "pop");
            result.register = reg;
            try appendText(&result, "pop {s}", .{reg32Name(reg)});
            return finish(&result, bytes, cursor.offset);
        },
        0xC9 => {
            var result = makeBase(address, opcode, .leave, .executable, "leave");
            result.width = if (prefixes.operand_size_override) .bits16 else .bits32;
            try appendText(&result, "leave", .{});
            return finish(&result, bytes, cursor.offset);
        },
        0x68 => {
            const imm = try readU32(&cursor);
            var result = makeBase(address, opcode, .push_imm, .executable, "push");
            result.immediate = imm;
            try appendText(&result, "push 0x{X:0>8}", .{imm});
            return finish(&result, bytes, cursor.offset);
        },
        0x6A => {
            const imm8 = try readI8(&cursor);
            var result = makeBase(address, opcode, .push_imm, .executable, "push");
            result.immediate = @as(u32, @bitCast(@as(i32, imm8)));
            try appendText(&result, "push {d}", .{imm8});
            return finish(&result, bytes, cursor.offset);
        },
        0x69, 0x6B => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try parseRm32(&cursor, modrm, &sib);
            const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
            const immediate: u32 = if (opcode == 0x6B)
                @bitCast(@as(i32, try readI8(&cursor)))
            else if (width == .bits16)
                @as(u32, try readU16(&cursor))
            else
                try readU32(&cursor);
            const destination = registerFromBits(modrm.reg);
            var result = makeBase(address, opcode, .imul_immediate, .executable, "imul");
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.register = destination;
            result.width = width;
            result.immediate = immediate;
            result.segment_override = prefixes.segment_override;
            result.locked = prefixes.locked;
            result.isa_path = "IMUL/IMUL-IMMEDIATE.inc";
            if (prefixes.locked) {
                result.op = .recognized_unimplemented;
                result.status = .recognized_unimplemented;
                result.unsupported_reason = "LOCK is invalid on immediate IMUL";
            }
            var rm_buf: [64]u8 = undefined;
            const rm_text = try formatRm32(&rm_buf, rm);
            try appendText(&result, "imul {s}, {s}, 0x{X}", .{
                if (width == .bits16) reg16Name(destination) else reg32Name(destination),
                rm_text,
                immediate,
            });
            return finish(&result, bytes, cursor.offset);
        },
        0xB0...0xB7 => {
            const reg = ByteRegister.fromEncoding(@truncate(opcode - 0xB0));
            const immediate = try readU8(&cursor);
            const supported = !prefixes.locked and !prefixes.repeated;
            var result = makeBase(
                address,
                opcode,
                .mov_byte_reg_imm,
                if (supported) .executable else .recognized_unimplemented,
                "mov",
            );
            result.byte_register = reg;
            result.width = .bits8;
            result.immediate = immediate;
            if (!supported) result.unsupported_reason = "LOCK/REP prefixes are invalid for MOV r8, imm8";
            try appendText(&result, "mov {s}, 0x{X:0>2}", .{ byteRegisterName(reg), immediate });
            return finish(&result, bytes, cursor.offset);
        },
        0xB8...0xBF => {
            const reg: Register = @enumFromInt(@as(u4, @truncate(opcode - 0xB8)));
            const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
            const imm: u32 = if (width == .bits16) try readU16(&cursor) else try readU32(&cursor);
            var result = makeBase(address, opcode, .mov_reg_imm, .executable, "mov");
            result.register = reg;
            result.width = width;
            result.immediate = imm;
            try appendText(&result, "mov {s}, 0x{X}", .{ if (width == .bits16) reg16Name(reg) else reg32Name(reg), imm });
            return finish(&result, bytes, cursor.offset);
        },
        0xE8 => {
            const rel = try readI32(&cursor);
            var result = makeBase(address, opcode, .call_rel, .executable, "call");
            result.control = .near_call;
            result.transfer = highway.relativeControl(.call, address, @intCast(cursor.offset), rel, true);
            result.target = @truncate(result.transfer.?.target);
            try appendText(&result, "call 0x{X:0>8}", .{result.target});
            return finish(&result, bytes, cursor.offset);
        },
        0xE9 => {
            const rel = try readI32(&cursor);
            var result = makeBase(address, opcode, .jmp_rel, .executable, "jmp");
            result.control = .near_jump;
            result.transfer = highway.relativeControl(.jump, address, @intCast(cursor.offset), rel, true);
            result.target = @truncate(result.transfer.?.target);
            try appendText(&result, "jmp 0x{X:0>8}", .{result.target});
            return finish(&result, bytes, cursor.offset);
        },
        0x70...0x7F => {
            const relative = try readI8(&cursor);
            const condition: u4 = @truncate(opcode & 0x0F);
            const mnemonic = conditionMnemonic(condition);
            var result = makeBase(address, opcode, .jcc_rel, .executable, mnemonic);
            result.control = .conditional_jump;
            result.condition = condition;
            result.isa_path = conditionIsaPath(condition);
            result.transfer = highway.relativeControl(.conditional_jump, address, @intCast(cursor.offset), relative, true);
            result.target = @truncate(result.transfer.?.target);
            try appendText(&result, "{s} 0x{X:0>8}", .{ mnemonic, result.target });
            return finish(&result, bytes, cursor.offset);
        },
        0x84, 0x85 => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try parseRm32(&cursor, modrm, &sib);
            var rm_buf: [64]u8 = undefined;
            const rm_text = try formatRm32(&rm_buf, rm);
            const width: highway.Width = if (opcode == 0x84)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            var result = makeBase(address, opcode, .binary, .executable, "test");
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.register = registerFromBits(modrm.reg);
            result.binary_op = .test_bits;
            result.width = width;
            result.segment_override = prefixes.segment_override;
            if (width == .bits8) {
                result.byte_register = ByteRegister.fromEncoding(modrm.reg);
                if (modrm.mod == 3) result.byte_rm_register = ByteRegister.fromEncoding(modrm.rm);
            }
            try appendText(&result, "test {s}, {s}", .{ rm_text, reg32Name(registerFromBits(modrm.reg)) });
            return finish(&result, bytes, cursor.offset);
        },
        0xA8, 0xA9 => {
            const width: highway.Width = if (opcode == 0xA8)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            const immediate: u32 = if (width == .bits8)
                @as(u32, try readU8(&cursor))
            else if (width == .bits16)
                @as(u32, try readU16(&cursor))
            else
                try readU32(&cursor);
            var result = makeBase(address, opcode, .binary_immediate, .executable, "test");
            result.operand = .{ .reg = .eax };
            result.register = .eax;
            result.binary_op = .test_bits;
            result.width = width;
            result.immediate = immediate;
            result.isa_path = "TEST/TEST.inc";
            if (width == .bits8) result.byte_rm_register = ByteRegister.fromEncoding(0);
            try appendText(&result, "test {s}, 0x{X}", .{
                if (width == .bits8) "al" else if (width == .bits16) "ax" else "eax",
                immediate,
            });
            return finish(&result, bytes, cursor.offset);
        },
        0x04,
        0x05,
        0x0C,
        0x0D,
        0x14,
        0x15,
        0x1C,
        0x1D,
        0x24,
        0x25,
        0x2C,
        0x2D,
        0x34,
        0x35,
        0x3C,
        0x3D,
        => {
            const encoding = highway.classifyGroup1(@truncate((opcode >> 3) & 7));
            const width: highway.Width = if ((opcode & 1) == 0)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            const immediate: u32 = if (width == .bits8)
                @as(u32, try readU8(&cursor))
            else if (width == .bits16)
                @as(u32, try readU16(&cursor))
            else
                try readU32(&cursor);
            var result = makeBase(address, opcode, .binary_immediate, .executable, @tagName(encoding.op));
            result.operand = .{ .reg = .eax };
            result.register = .eax;
            result.binary_op = encoding.op;
            result.width = width;
            result.immediate = immediate;
            result.locked = prefixes.locked;
            if (width == .bits8) result.byte_rm_register = ByteRegister.fromEncoding(0);
            try appendText(&result, "{s} {s}, 0x{X}", .{
                @tagName(encoding.op),
                if (width == .bits8) "al" else if (width == .bits16) "ax" else "eax",
                immediate,
            });
            return finish(&result, bytes, cursor.offset);
        },
        0xEB => {
            const rel = @as(i32, try readI8(&cursor));
            var result = makeBase(address, opcode, .jmp_rel, .executable, "jmp");
            result.control = .near_jump;
            result.transfer = highway.relativeControl(.jump, address, @intCast(cursor.offset), rel, true);
            result.target = @truncate(result.transfer.?.target);
            try appendText(&result, "jmp 0x{X:0>8}", .{result.target});
            return finish(&result, bytes, cursor.offset);
        },
        0x00...0x03, 0x08...0x0B, 0x10...0x13, 0x18...0x1B, 0x20...0x23, 0x28...0x2B, 0x30...0x33, 0x38...0x3B => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try parseRm32(&cursor, modrm, &sib);
            var rm_buf: [64]u8 = undefined;
            const rm_text = try formatRm32(&rm_buf, rm);
            const encoding = highway.classifyLegacyBinaryOpcode(opcode).?;
            const binary_op = encoding.op;
            const mnemonic = @tagName(binary_op);
            const width: highway.Width = if ((opcode & 1) == 0)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            var result = makeBase(address, opcode, .binary, .executable, mnemonic);
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.register = registerFromBits(modrm.reg);
            result.binary_op = binary_op;
            result.width = width;
            result.locked = prefixes.locked;
            result.segment_override = prefixes.segment_override;
            if (width == .bits8) {
                result.byte_register = ByteRegister.fromEncoding(modrm.reg);
                if (modrm.mod == 3) result.byte_rm_register = ByteRegister.fromEncoding(modrm.rm);
            }
            if (encoding.direction == .register_destination) {
                try appendText(&result, "{s} {s}, {s}", .{ mnemonic, reg32Name(registerFromBits(modrm.reg)), rm_text });
            } else {
                try appendText(&result, "{s} {s}, {s}", .{ mnemonic, rm_text, reg32Name(registerFromBits(modrm.reg)) });
            }
            return finish(&result, bytes, cursor.offset);
        },
        0x80, 0x81, 0x83 => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try parseRm32(&cursor, modrm, &sib);
            const encoding = highway.classifyGroup1(modrm.reg);
            const width: highway.Width = if (opcode == 0x80)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            const immediate: u32 = if (opcode == 0x80 or opcode == 0x83)
                @as(u32, @bitCast(@as(i32, try readI8(&cursor))))
            else if (width == .bits16)
                try readU16(&cursor)
            else
                try readU32(&cursor);
            var result = makeBase(address, opcode, .binary_immediate, .executable, @tagName(encoding.op));
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.binary_op = encoding.op;
            result.width = width;
            result.immediate = immediate;
            result.locked = prefixes.locked;
            result.segment_override = prefixes.segment_override;
            if (width == .bits8 and modrm.mod == 3) result.byte_rm_register = ByteRegister.fromEncoding(modrm.rm);
            try appendText(&result, "{s} r/m, 0x{X}", .{ @tagName(encoding.op), immediate });
            return finish(&result, bytes, cursor.offset);
        },
        0xF7 => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try parseRm32(&cursor, modrm, &sib);
            const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
            const is_test = modrm.reg == 0;
            const is_not = modrm.reg == 2;
            const is_neg = modrm.reg == 3;
            const is_unsigned_multiply = modrm.reg == 4;
            const is_signed_multiply = modrm.reg == 5;
            const is_unsigned_divide = modrm.reg == 6;
            const is_signed_divide = modrm.reg == 7;
            const test_immediate: u32 = if (!is_test)
                0
            else if (width == .bits16)
                try readU16(&cursor)
            else
                try readU32(&cursor);
            var result = makeBase(
                address,
                opcode,
                if (is_test) .binary_immediate else if (is_neg) .group3_neg else if (is_not) .group3_not else if (is_unsigned_multiply) .group3_mul else if (is_signed_multiply) .group3_imul else if (is_unsigned_divide) .group3_div else if (is_signed_divide) .group3_idiv else .recognized_unimplemented,
                if (is_test or is_neg or is_not or is_unsigned_multiply or is_signed_multiply or is_unsigned_divide or is_signed_divide) .executable else .recognized_unimplemented,
                if (is_test) "test" else if (is_neg) "neg" else if (is_not) "not" else if (is_unsigned_multiply) "mul" else if (is_signed_multiply) "imul" else if (is_unsigned_divide) "div" else if (is_signed_divide) "idiv" else "group3",
            );
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.width = width;
            result.locked = prefixes.locked;
            result.segment_override = prefixes.segment_override;
            if (is_test) {
                result.binary_op = .test_bits;
                result.immediate = test_immediate;
                result.isa_path = "TEST/TEST.inc";
                var rm_buf: [64]u8 = undefined;
                const rm_text = try formatRm32(&rm_buf, rm);
                try appendText(&result, "test {s}, 0x{X}", .{ rm_text, test_immediate });
            } else if (is_neg or is_not or is_unsigned_multiply or is_signed_multiply or is_unsigned_divide or is_signed_divide) {
                var rm_buf: [64]u8 = undefined;
                const rm_text = try formatRm32(&rm_buf, rm);
                const mnemonic: []const u8 = if (is_neg) "neg" else if (is_not) "not" else if (is_unsigned_multiply) "mul" else if (is_signed_multiply) "imul" else if (is_signed_divide) "idiv" else "div";
                if (is_unsigned_multiply or is_signed_multiply) result.isa_path = "MUL/MUL.inc";
                if (is_unsigned_divide or is_signed_divide) result.isa_path = "DIV/DIV.inc";
                try appendText(&result, "{s} {s}", .{ mnemonic, rm_text });
            } else {
                result.isa_path = "UNKNOWN";
                result.unsupported_reason = "F7 Group3 extension is not implemented in the PE raw bridge yet";
                try appendText(&result, "group3 /{d}", .{modrm.reg});
            }
            return finish(&result, bytes, cursor.offset);
        },
        0xF6 => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try parseRm32(&cursor, modrm, &sib);
            const is_test = modrm.reg == 0;
            const is_not = modrm.reg == 2;
            const is_neg = modrm.reg == 3;
            const is_unsigned_multiply = modrm.reg == 4;
            const is_signed_multiply = modrm.reg == 5;
            const is_unsigned_divide = modrm.reg == 6;
            const is_signed_divide = modrm.reg == 7;
            if (!is_test and !is_not and !is_neg and !is_unsigned_multiply and !is_signed_multiply and !is_unsigned_divide and !is_signed_divide) {
                var result = makeBase(address, opcode, .recognized_unimplemented, .recognized_unimplemented, "group3");
                result.modrm = modrm;
                result.sib = sib;
                result.operand = rm;
                result.width = .bits8;
                result.isa_path = "UNKNOWN";
                result.unsupported_reason = "F6 Group3 extension is not implemented in the PE raw bridge yet";
                try appendText(&result, "group3 /{d}", .{modrm.reg});
                return finish(&result, bytes, cursor.offset);
            }
            const immediate = if (is_test) try cursor.readU8() else 0;
            const op: RawOp = if (is_test) .binary_immediate else if (is_neg) .group3_neg else if (is_not) .group3_not else if (is_unsigned_multiply) .group3_mul else if (is_signed_multiply) .group3_imul else if (is_unsigned_divide) .group3_div else .group3_idiv;
            const mnemonic: []const u8 = if (is_test) "test" else if (is_neg) "neg" else if (is_not) "not" else if (is_unsigned_multiply) "mul" else if (is_signed_multiply) "imul" else if (is_unsigned_divide) "div" else "idiv";
            var result = makeBase(address, opcode, op, .executable, mnemonic);
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.width = .bits8;
            if (is_unsigned_multiply or is_signed_multiply) result.isa_path = "MUL/MUL.inc";
            if (is_unsigned_divide or is_signed_divide) result.isa_path = "DIV/DIV.inc";
            result.locked = prefixes.locked;
            result.segment_override = prefixes.segment_override;
            if (modrm.mod == 3) result.byte_rm_register = ByteRegister.fromEncoding(modrm.rm);
            if (is_test) {
                result.binary_op = .test_bits;
                result.immediate = immediate;
            }
            var rm_buf: [64]u8 = undefined;
            const rm_text = if (result.byte_rm_register) |byte_reg|
                try std.fmt.bufPrint(&rm_buf, "{s}", .{byteRegisterName(byte_reg)})
            else
                try formatRm32(&rm_buf, rm);
            if (is_test) {
                try appendText(&result, "test {s}, 0x{X}", .{ rm_text, immediate });
            } else {
                try appendText(&result, "{s} {s}", .{ mnemonic, rm_text });
            }
            return finish(&result, bytes, cursor.offset);
        },
        0xC0, 0xC1, 0xD0, 0xD1, 0xD2, 0xD3 => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try parseRm32(&cursor, modrm, &sib);
            const width: highway.Width = if (opcode == 0xC0 or opcode == 0xD0 or opcode == 0xD2)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            const from_cl = opcode == 0xD2 or opcode == 0xD3;
            const immediate: u32 = if (opcode == 0xC0 or opcode == 0xC1)
                @as(u32, try readU8(&cursor))
            else if (opcode == 0xD0 or opcode == 0xD1)
                1
            else
                0;
            const mnemonic = switch (modrm.reg) {
                0 => "rol",
                1 => "ror",
                2 => "rcl",
                3 => "rcr",
                4, 6 => "shl",
                5 => "shr",
                7 => "sar",
            };
            var result = makeBase(address, opcode, .group2_shift, .executable, mnemonic);
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.width = width;
            result.immediate = immediate;
            result.shift_from_cl = from_cl;
            result.segment_override = prefixes.segment_override;
            result.locked = prefixes.locked;
            if (prefixes.locked) {
                result.op = .recognized_unimplemented;
                result.status = .recognized_unimplemented;
                result.unsupported_reason = "LOCK is not valid on x86 Group2 shifts and rotates";
            }
            var rm_buf: [64]u8 = undefined;
            const rm_text = try formatRm32(&rm_buf, rm);
            if (from_cl) {
                try appendText(&result, "{s} {s}, cl", .{ mnemonic, rm_text });
            } else {
                try appendText(&result, "{s} {s}, {d}", .{ mnemonic, rm_text, immediate });
            }
            return finish(&result, bytes, cursor.offset);
        },
        0x88...0x8B => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try parseRm32(&cursor, modrm, &sib);
            var rm_buf: [64]u8 = undefined;
            const rm_text = try formatRm32(&rm_buf, rm);
            const width: highway.Width = if ((opcode & 1) == 0)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            var result = makeBase(address, opcode, .mov_rm, .executable, "mov");
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.width = width;
            result.register = registerFromBits(modrm.reg);
            result.segment_override = prefixes.segment_override;
            if (width == .bits8) {
                result.byte_register = ByteRegister.fromEncoding(modrm.reg);
                if (modrm.mod == 3) result.byte_rm_register = ByteRegister.fromEncoding(modrm.rm);
            }
            const d = (opcode >> 1) & 1;
            if (d == 1) {
                try appendText(&result, "mov {s}, {s}", .{ reg32Name(registerFromBits(modrm.reg)), rm_text });
            } else {
                try appendText(&result, "mov {s}, {s}", .{ rm_text, reg32Name(registerFromBits(modrm.reg)) });
            }
            return finish(&result, bytes, cursor.offset);
        },
        0xC6, 0xC7 => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try parseRm32(&cursor, modrm, &sib);
            const width: highway.Width = if (opcode == 0xC6)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            const immediate = if (width == .bits8)
                @as(u32, try readU8(&cursor))
            else if (width == .bits16)
                @as(u32, try readU16(&cursor))
            else
                try readU32(&cursor);
            const is_mov = modrm.reg == 0;
            var result = makeBase(
                address,
                opcode,
                if (is_mov) .mov_immediate_rm else .recognized_unimplemented,
                if (is_mov) .executable else .recognized_unimplemented,
                "mov",
            );
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.width = width;
            result.immediate = immediate;
            result.segment_override = prefixes.segment_override;
            if (!is_mov) {
                result.isa_path = "UNKNOWN";
                result.unsupported_reason = "C6/C7 Group11 extension is not MOV /0";
            }
            var rm_buf: [64]u8 = undefined;
            const rm_text = try formatRm32(&rm_buf, rm);
            try appendText(&result, "mov {s}, 0x{X}", .{ rm_text, immediate });
            return finish(&result, bytes, cursor.offset);
        },
        0xA0...0xA3 => {
            const target_address = try readU32(&cursor);
            const width: highway.Width = if ((opcode & 1) == 0)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            var result = makeBase(address, opcode, .mov_rm, .executable, "mov");
            result.operand = .{ .mem = .{ .absolute = target_address } };
            result.register = .eax;
            result.width = width;
            result.segment_override = prefixes.segment_override;
            if (width == .bits8) result.byte_register = .{ .base = .eax };
            const text_width_register = if (width == .bits8) "al" else if (width == .bits16) "ax" else "eax";
            if ((opcode & 2) == 0) {
                try appendText(&result, "mov {s}, [0x{X:0>8}]", .{ text_width_register, target_address });
            } else {
                try appendText(&result, "mov [0x{X:0>8}], {s}", .{ target_address, text_width_register });
            }
            return finish(&result, bytes, cursor.offset);
        },
        0x8D => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try parseRm32(&cursor, modrm, &sib);
            if (modrm.mod == 3) {
                var result = makeBase(address, opcode, .recognized_unimplemented, .recognized_unimplemented, "lea");
                result.unsupported_reason = "LEA requires a memory addressing form";
                return finish(&result, bytes, cursor.offset);
            }
            var rm_buf: [64]u8 = undefined;
            const rm_text = try formatRm32(&rm_buf, rm);
            var result = makeBase(address, opcode, .lea, .executable, "lea");
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.register = registerFromBits(modrm.reg);
            result.width = if (prefixes.operand_size_override) .bits16 else .bits32;
            result.segment_override = prefixes.segment_override;
            try appendText(&result, "lea {s}, {s}", .{ reg32Name(result.register.?), rm_text });
            return finish(&result, bytes, cursor.offset);
        },
        0x86, 0x87 => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try parseRm32(&cursor, modrm, &sib);
            const width: highway.Width = if (opcode == 0x86)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            const memory_operand = modrm.mod != 3;
            const valid = !prefixes.repeated and (memory_operand or !prefixes.locked);
            var result = makeBase(address, opcode, if (valid) .xchg_rm else .recognized_unimplemented, if (valid) .executable else .recognized_unimplemented, "xchg");
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.register = registerFromBits(modrm.reg);
            result.width = width;
            result.segment_override = prefixes.segment_override;
            result.locked = prefixes.locked;
            result.repeated = prefixes.repeated;
            result.isa_path = "XCHG/XCHG.inc";
            if (!valid) {
                result.unsupported_reason = if (prefixes.repeated)
                    "REP prefixes are invalid for XCHG"
                else
                    "LOCK is invalid for register XCHG";
            }

            if (width == .bits8) {
                result.byte_register = ByteRegister.fromEncoding(modrm.reg);
                if (modrm.mod == 3) result.byte_rm_register = ByteRegister.fromEncoding(modrm.rm);
            }
            if (modrm.mod == 3) {
                const rm_register = registerFromBits(modrm.rm);
                const lhs = if (width == .bits8) byteRegisterName(result.byte_rm_register.?) else if (width == .bits16) reg16Name(rm_register) else reg32Name(rm_register);
                const rhs = if (width == .bits8) byteRegisterName(result.byte_register.?) else if (width == .bits16) reg16Name(result.register.?) else reg32Name(result.register.?);
                try appendText(&result, "xchg {s}, {s}", .{ lhs, rhs });
            } else {
                var rm_buf: [64]u8 = undefined;
                const rm_text = try formatRm32(&rm_buf, rm);
                const register_text = if (width == .bits8) byteRegisterName(result.byte_register.?) else if (width == .bits16) reg16Name(result.register.?) else reg32Name(result.register.?);
                try appendText(&result, "xchg {s}, {s}", .{ rm_text, register_text });
            }
            return finish(&result, bytes, cursor.offset);
        },
        0x8F => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try parseRm32(&cursor, modrm, &sib);
            const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
            const valid = modrm.reg == 0 and !prefixes.locked and !prefixes.repeated;
            var result = makeBase(address, opcode, if (valid) .pop_rm else .recognized_unimplemented, if (valid) .executable else .recognized_unimplemented, "pop");
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.width = width;
            result.segment_override = prefixes.segment_override;
            result.locked = prefixes.locked;
            result.repeated = prefixes.repeated;
            result.isa_path = "STACK/POP-RM";
            if (!valid) result.unsupported_reason = if (modrm.reg != 0)
                "8F Group1 is defined only for the /0 POP form"
            else if (prefixes.locked)
                "LOCK is invalid for POP r/m"
            else
                "REP prefixes are invalid for POP r/m";
            var rm_buf: [64]u8 = undefined;
            const rm_text = try formatRm32(&rm_buf, rm);
            try appendText(&result, "pop {s}", .{rm_text});
            return finish(&result, bytes, cursor.offset);
        },
        0xFE => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try parseRm32(&cursor, modrm, &sib);
            const info: GroupInfo = switch (modrm.reg) {
                0 => .{ .op = RawOp.group4_inc, .mnemonic = "inc", .control = ControlKind.none, .executable = true, .reason = "" },
                1 => .{ .op = RawOp.group4_dec, .mnemonic = "dec", .control = ControlKind.none, .executable = true, .reason = "" },
                else => .{ .op = RawOp.recognized_unimplemented, .mnemonic = "group4", .control = ControlKind.none, .executable = false, .reason = "undefined Group4 extension" },
            };
            var result = makeBase(address, opcode, info.op, if (info.executable) .executable else .recognized_unimplemented, info.mnemonic);
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.width = .bits8;
            result.segment_override = prefixes.segment_override;
            result.locked = prefixes.locked;
            if (modrm.mod == 3) {
                result.byte_rm_register = ByteRegister.fromEncoding(modrm.rm);
                if (prefixes.locked) {
                    result.op = .recognized_unimplemented;
                    result.status = .recognized_unimplemented;
                    result.unsupported_reason = "LOCK is invalid for register INC/DEC";
                }
                try appendText(&result, "{s} {s}", .{ info.mnemonic, byteRegisterName(result.byte_rm_register.?) });
            } else {
                var rm_buf: [64]u8 = undefined;
                const rm_text = try formatRm32(&rm_buf, rm);
                try appendText(&result, "{s} {s}", .{ info.mnemonic, rm_text });
            }
            return finish(&result, bytes, cursor.offset);
        },
        0xFF => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try parseRm32(&cursor, modrm, &sib);
            var rm_buf: [64]u8 = undefined;
            const rm_text = try formatRm32(&rm_buf, rm);
            const group_op = modrm.reg;
            const info: GroupInfo = switch (group_op) {
                0 => .{ .op = RawOp.group5_inc, .mnemonic = "inc", .control = ControlKind.none, .executable = true, .reason = "" },
                1 => .{ .op = RawOp.group5_dec, .mnemonic = "dec", .control = ControlKind.none, .executable = true, .reason = "" },
                2 => .{ .op = RawOp.group5_call, .mnemonic = "call", .control = ControlKind.near_call, .executable = true, .reason = "" },
                4 => .{ .op = RawOp.group5_jmp, .mnemonic = "jmp", .control = ControlKind.near_jump, .executable = true, .reason = "" },
                6 => .{ .op = RawOp.group5_push, .mnemonic = "push", .control = ControlKind.none, .executable = true, .reason = "" },
                3 => .{ .op = RawOp.recognized_unimplemented, .mnemonic = "call", .control = ControlKind.near_call, .executable = false, .reason = "far CALL is decoded but not executable in the raw bridge yet" },
                5 => .{ .op = RawOp.recognized_unimplemented, .mnemonic = "jmp", .control = ControlKind.near_jump, .executable = false, .reason = "far JMP is decoded but not executable in the raw bridge yet" },
                else => .{ .op = RawOp.recognized_unimplemented, .mnemonic = "group5", .control = ControlKind.none, .executable = false, .reason = "undefined Group5 extension" },
            };
            var result = makeBase(address, opcode, info.op, if (info.executable) .executable else .recognized_unimplemented, info.mnemonic);
            result.control = info.control;
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.width = if (prefixes.operand_size_override) .bits16 else .bits32;
            result.segment_override = prefixes.segment_override;
            result.unsupported_reason = info.reason;
            try appendText(&result, "{s} {s}", .{ info.mnemonic, rm_text });
            return finish(&result, bytes, cursor.offset);
        },
        else => {
            var result = makeBase(address, opcode, .recognized_unimplemented, .recognized_unimplemented, "db");
            result.isa_path = "UNKNOWN";
            result.unsupported_reason = "opcode is not decoded by the PE raw bridge yet";
            try appendText(&result, "db 0x{X:0>2}", .{opcode});
            return finish(&result, bytes, cursor.offset);
        },
    }
}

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
