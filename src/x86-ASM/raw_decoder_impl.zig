//! Legacy i386 and SIMD decode routines; shared decode records live in raw_decoder.zig.

const std = @import("std");
const scaffold = @import("decode_scaffold.zig");
const reg_map = @import("register_mapping.zig");
const isa_registry = @import("isa_registry");
const highway = @import("isa_highway");
const raw_decoder = @import("raw_decoder.zig");
const ModRm = scaffold.ModRm;
const Sib = scaffold.Sib;
const Register = reg_map.Register;
const ByteRegister = reg_map.ByteRegister;
const SegmentOverride = raw_decoder.SegmentOverride;
const max_instruction_len = raw_decoder.max_instruction_len;
const ControlKind = raw_decoder.ControlKind;
const RawOp = raw_decoder.RawOp;
const EffectiveAddress = raw_decoder.EffectiveAddress;
const Rm32 = raw_decoder.Rm32;
const XmmMoveKind = raw_decoder.XmmMoveKind;
const SsePackedKind = raw_decoder.SsePackedKind;
const SseScalarKind = raw_decoder.SseScalarKind;
const DecodedInstruction = raw_decoder.DecodedInstruction;
const PrefixState = raw_decoder.decoder_support._PrefixState;
const GroupInfo = raw_decoder.decoder_support._GroupInfo;

fn decodeX87(address: u32, opcode: u8, cursor: *scaffold.DecodeCursor, prefixes: PrefixState, bytes: []const u8) !DecodedInstruction {
    const modrm = try cursor.readModRm();
    var sib: ?Sib = null;
    const operand = try raw_decoder.decoder_support._parseRm32(cursor, modrm, &sib);
    const mnemonic = raw_decoder.decoder_support._x87Mnemonic(opcode, modrm);
    const supported = raw_decoder.decoder_support._x87EncodingSupported(opcode, modrm) and !prefixes.locked and !prefixes.repeated;
    var result = raw_decoder.decoder_support._makeBase(address, opcode, if (supported) .x87 else .recognized_unimplemented, if (supported) .executable else .recognized_unimplemented, mnemonic);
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
        try raw_decoder.decoder_support._appendText(&result, "{s}", .{mnemonic});
    } else {
        var rm_buf: [64]u8 = undefined;
        const rm_text = try raw_decoder.decoder_support._formatRm32(&rm_buf, operand);
        try raw_decoder.decoder_support._appendText(&result, "{s} {s}", .{ mnemonic, rm_text });
    }
    return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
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
    const rm = try raw_decoder.decoder_support._parseRm32(cursor, modrm, &sib);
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
    var result = raw_decoder.decoder_support._makeBase(address, opcode, .sse_move, if (supported) .executable else .recognized_unimplemented, mnemonic);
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
        try raw_decoder.decoder_support._formatRm32(&rm_buf, rm)
    else
        try std.fmt.bufPrint(&rm_buf, "{s}{d}", .{ if (result.mmx_form) "mm" else "xmm", modrm.rm });
    const xmm_name = try std.fmt.bufPrint(&xmm_buf, "{s}{d}", .{ if (result.mmx_form) "mm" else "xmm", modrm.reg });
    if (is_store) {
        try raw_decoder.decoder_support._appendText(&result, "{s} {s}, {s}", .{ mnemonic, rm_text, xmm_name });
    } else {
        try raw_decoder.decoder_support._appendText(&result, "{s} {s}, {s}", .{ mnemonic, xmm_name, rm_text });
    }
    return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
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
    const rm = try raw_decoder.decoder_support._parseRm32(cursor, modrm, &sib);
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
    const immediate = if (has_immediate) try raw_decoder.decoder_support._readU8(cursor) else 0;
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
    var result = raw_decoder.decoder_support._makeBase(address, opcode, .sse_packed, if (encoding_valid) .executable else .recognized_unimplemented, mnemonic);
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
        try std.fmt.bufPrint(&rm_buf, "{s}", .{raw_decoder.decoder_support._reg32Name(rm.reg)})
    else if (is_immediate_shift)
        try std.fmt.bufPrint(&rm_buf, "{s}{d}, {d}", .{ if (mmx_form) "mm" else "xmm", modrm.rm, immediate })
    else if (modrm.mod == 3)
        try std.fmt.bufPrint(&rm_buf, "{s}{d}", .{ if (mmx_form) "mm" else "xmm", modrm.rm })
    else
        try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
    const xmm_name = try std.fmt.bufPrint(&xmm_buf, "{s}{d}", .{ if (mmx_form) "mm" else "xmm", modrm.reg });
    if (is_immediate_shift) {
        try raw_decoder.decoder_support._appendText(&result, "{s} {s}", .{ mnemonic, rm_text });
    } else if (opcode == 0x70 or opcode == 0xC6) {
        try raw_decoder.decoder_support._appendText(&result, "{s} {s}, {s}, 0x{X:0>2}", .{ mnemonic, xmm_name, rm_text, immediate });
    } else if (opcode == 0xC4) {
        try raw_decoder.decoder_support._appendText(&result, "pinsrw {s}{d}, {s}, 0x{X:0>2}", .{ if (mmx_form) "mm" else "xmm", modrm.reg, rm_text, immediate });
    } else {
        try raw_decoder.decoder_support._appendText(&result, "{s} {s}, {s}", .{ mnemonic, xmm_name, rm_text });
    }
    return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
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
    const rm = try raw_decoder.decoder_support._parseRm32(cursor, modrm, &sib);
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
    var result = raw_decoder.decoder_support._makeBase(address, opcode, .sse_packed, if (valid) .executable else .recognized_unimplemented, mnemonic);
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
        try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
    const destination_text = try std.fmt.bufPrint(&destination_buf, "{s}{d}", .{ if (result.mmx_form) "mm" else "xmm", modrm.reg });
    try raw_decoder.decoder_support._appendText(&result, "{s} {s}, {s}", .{ mnemonic, destination_text, rm_text });
    return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
}

fn decode3DNow(address: u32, cursor: *scaffold.DecodeCursor, prefixes: PrefixState, bytes: []const u8) !DecodedInstruction {
    const modrm = try cursor.readModRm();
    var sib: ?Sib = null;
    const rm = try raw_decoder.decoder_support._parseRm32(cursor, modrm, &sib);
    const selector = try raw_decoder.decoder_support._readU8(cursor);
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
    var result = raw_decoder.decoder_support._makeBase(address, 0x0F, if (valid) .sse_packed else .recognized_unimplemented, if (valid) .executable else .recognized_unimplemented, mnemonic);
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
        try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
    const destination_text = try std.fmt.bufPrint(&destination_buf, "mm{d}", .{modrm.reg});
    try raw_decoder.decoder_support._appendText(&result, "{s} {s}, {s}", .{ mnemonic, destination_text, rm_text });
    return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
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
    const rm = try raw_decoder.decoder_support._parseRm32(cursor, modrm, &sib);
    const compare_imm: u8 = if (opcode == 0xC2) try raw_decoder.decoder_support._readU8(cursor) else 0;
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
    var result = raw_decoder.decoder_support._makeBase(address, opcode, .sse_packed, if (valid) .executable else .recognized_unimplemented, mnemonic);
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
        try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
    const destination_text = try std.fmt.bufPrint(&destination_buf, "xmm{d}", .{modrm.reg});
    if (has_compare) {
        try raw_decoder.decoder_support._appendText(&result, "{s} {s}, {s}, 0x{X:0>2}", .{ mnemonic, destination_text, rm_text, compare_imm });
    } else {
        try raw_decoder.decoder_support._appendText(&result, "{s} {s}, {s}", .{ mnemonic, destination_text, rm_text });
    }
    return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
}

fn decodePrefetch(address: u32, opcode: u8, cursor: *scaffold.DecodeCursor, prefixes: PrefixState, bytes: []const u8) !DecodedInstruction {
    const modrm = try cursor.readModRm();
    var sib: ?Sib = null;
    const rm = try raw_decoder.decoder_support._parseRm32(cursor, modrm, &sib);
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
    var result = raw_decoder.decoder_support._makeBase(address, opcode, if (valid) .prefetch else .recognized_unimplemented, if (valid) .executable else .recognized_unimplemented, mnemonic);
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
    const rm_text = try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
    try raw_decoder.decoder_support._appendText(&result, "{s} {s}", .{ mnemonic, rm_text });
    return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
}

fn decodeSseFence(address: u32, cursor: *scaffold.DecodeCursor, prefixes: PrefixState, bytes: []const u8) !DecodedInstruction {
    const modrm = try cursor.readModRm();
    var sib: ?Sib = null;
    const rm = try raw_decoder.decoder_support._parseRm32(cursor, modrm, &sib);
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
    var result = raw_decoder.decoder_support._makeBase(address, 0xAE, op, if (valid) .executable else .recognized_unimplemented, mnemonic);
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
        try raw_decoder.decoder_support._appendText(&result, "{s} {s}", .{ mnemonic, try raw_decoder.decoder_support._formatRm32(&operand_text, rm) });
    } else {
        try raw_decoder.decoder_support._appendText(&result, "{s}", .{mnemonic});
    }
    return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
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
    const rm = try raw_decoder.decoder_support._parseRm32(cursor, modrm, &sib);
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
        0x5A => if (scalar_single)
            .convert_ss_to_sd
        else if (scalar_double)
            .convert_sd_to_ss
        else if (packed_double)
            .convert_pd_to_ps
        else
            .convert_ps_to_pd,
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
        0x5A => (scalar_single or scalar_double or (!prefixes.repeated and !prefixes.locked)) and !prefixes.locked,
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
    var result = raw_decoder.decoder_support._makeBase(address, opcode, .sse_scalar, if (valid_opcode_prefix) .executable else .recognized_unimplemented, mnemonic);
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
        result.register = raw_decoder.decoder_support._registerFromBits(modrm.reg);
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
        try std.fmt.bufPrint(&rm_buf, "{s}", .{raw_decoder.decoder_support._reg32Name(raw_decoder.decoder_support._registerFromBits(modrm.rm))})
    else if (modrm.mod == 3)
        try std.fmt.bufPrint(&rm_buf, "xmm{d}", .{modrm.rm})
    else
        try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
    const destination_text = if (has_gpr_destination)
        (if (result.width == .bits16) raw_decoder.decoder_support._reg16Name(result.register.?) else raw_decoder.decoder_support._reg32Name(result.register.?))
    else if (has_mmx_destination)
        try std.fmt.bufPrint(&destination_buf, "mm{d}", .{modrm.reg})
    else
        try std.fmt.bufPrint(&destination_buf, "xmm{d}", .{modrm.reg});
    if (opcode == 0x2E or opcode == 0x2F) {
        try raw_decoder.decoder_support._appendText(&result, "{s} xmm{d}, {s}", .{ mnemonic, modrm.reg, source_text });
    } else {
        try raw_decoder.decoder_support._appendText(&result, "{s} {s}, {s}", .{ mnemonic, destination_text, source_text });
    }
    return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
}

pub fn decodeInstruction(address: u32, bytes: []const u8) !DecodedInstruction {
    if (bytes.len == 0) return error.EndOfStream;

    var cursor = scaffold.DecodeCursor{ .bytes = bytes[0..@min(bytes.len, max_instruction_len)] };
    const prefixes = try raw_decoder.decoder_support._parsePrefixes(&cursor);
    const opcode = try raw_decoder.decoder_support._readU8(&cursor);

    const raw_address_override_supported = (opcode >= 0xE0 and opcode <= 0xE3) or opcode == 0xAC or opcode == 0xAD or opcode == 0xD7 or
        opcode == 0x06 or opcode == 0x07 or opcode == 0x0E or opcode == 0x16 or opcode == 0x17 or opcode == 0x1E or opcode == 0x1F or
        opcode == 0x27 or opcode == 0x2F or opcode == 0x37 or opcode == 0x3F or opcode == 0xD4 or opcode == 0xD5 or opcode == 0xD6 or
        (opcode == 0x0F and cursor.remaining() > 0 and switch (cursor.bytes[cursor.offset]) {
            0x0E, 0x31, 0x50, 0xA0, 0xA1, 0xA8, 0xA9, 0xC5, 0xD7 => true,
            else => false,
        });
    if (prefixes.address_size_override and !raw_address_override_supported) {
        var result = raw_decoder.decoder_support._makeBase(address, opcode, .recognized_unimplemented, .recognized_unimplemented, "address-size-override");
        result.isa_path = "UNKNOWN";
        result.unsupported_reason = "16-bit addressing forms are not executable in the PE raw bridge yet";
        try raw_decoder.decoder_support._appendText(&result, "db 0x{X:0>2}", .{opcode});
        return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
    }

    if (opcode >= 0xD8 and opcode <= 0xDF) return decodeX87(address, opcode, &cursor, prefixes, bytes);

    switch (opcode) {
        0x8C, 0x8E => return raw_decoder.decoder_support._decodeSegmentMove(address, opcode, &cursor, prefixes, bytes),
        0x06, 0x07, 0x0E, 0x16, 0x17, 0x1E, 0x1F => {
            const is_push = opcode == 0x06 or opcode == 0x0E or opcode == 0x16 or opcode == 0x1E;
            const segment: scaffold.SegmentOverride = switch (opcode) {
                0x06, 0x07 => .es,
                0x0E => .cs,
                0x16, 0x17 => .ss,
                0x1E, 0x1F => .ds,
                else => unreachable,
            };
            return raw_decoder.decoder_support._decodeSegmentStack(address, opcode, segment, is_push, &cursor, prefixes, bytes);
        },
        0x63 => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
            const valid = !prefixes.locked and !prefixes.repeated and !prefixes.operand_size_override;
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .arpl, if (valid) .executable else .recognized_unimplemented, "arpl");
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.register = raw_decoder.decoder_support._registerFromBits(modrm.reg);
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
                try std.fmt.bufPrint(&rm_buf, "{s}", .{raw_decoder.decoder_support._reg16Name(raw_decoder.decoder_support._registerFromBits(modrm.rm))})
            else
                try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
            try raw_decoder.decoder_support._appendText(&result, "arpl {s}, {s}", .{ rm_text, raw_decoder.decoder_support._reg16Name(result.register.?) });
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x40...0x47, 0x48...0x4F => {
            const is_increment = opcode < 0x48;
            const register: Register = @enumFromInt(@as(u4, @truncate(opcode & 7)));
            const mnemonic = if (is_increment) "inc" else "dec";
            var result = raw_decoder.decoder_support._makeBase(address, opcode, if (is_increment) .inc_reg else .dec_reg, .executable, mnemonic);
            result.register = register;
            result.width = if (prefixes.operand_size_override) .bits16 else .bits32;
            try raw_decoder.decoder_support._appendText(&result, "{s} {s}", .{ mnemonic, if (result.width == .bits16) raw_decoder.decoder_support._reg16Name(register) else raw_decoder.decoder_support._reg32Name(register) });
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x0F => {
            const second = try raw_decoder.decoder_support._readU8(&cursor);
            if (second == 0x31) {
                const valid = !prefixes.locked and !prefixes.repeated;
                var result = raw_decoder.decoder_support._makeBase(address, second, .rdtsc, if (valid) .executable else .recognized_unimplemented, "rdtsc");
                result.locked = prefixes.locked;
                result.repeated = prefixes.repeated;
                result.address_size_override = prefixes.address_size_override;
                result.isa_path = "RDTSC";
                if (!valid) result.unsupported_reason = "LOCK/REP prefixes are invalid for RDTSC";
                try raw_decoder.decoder_support._appendText(&result, "rdtsc", .{});
                return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
            } else if (second == 0x50 or second == 0xC5 or second == 0xD7) {
                return raw_decoder.decoder_support._decodeSseIntegerExtract(address, second, &cursor, prefixes, bytes);
            } else if (second == 0x0E) {
                const valid = !prefixes.locked and !prefixes.repeated and !prefixes.operand_size_override;
                var result = raw_decoder.decoder_support._makeBase(address, second, .emms, if (valid) .executable else .recognized_unimplemented, "femms");
                result.locked = prefixes.locked;
                result.repeated = prefixes.repeated;
                result.isa_path = "MMX/FEMMS";
                if (!valid) result.unsupported_reason = "prefixes are invalid for FEMMS";
                try raw_decoder.decoder_support._appendText(&result, "femms", .{});
                return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
            } else if (second == 0xA0 or second == 0xA1 or second == 0xA8 or second == 0xA9) {
                const is_push = second == 0xA0 or second == 0xA8;
                const segment: scaffold.SegmentOverride = if (second == 0xA0 or second == 0xA1) .fs else .gs;
                return raw_decoder.decoder_support._decodeSegmentStack(address, second, segment, is_push, &cursor, prefixes, bytes);
            } else if (second == 0x38) {
                const third = try raw_decoder.decoder_support._readU8(&cursor);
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
                var result = raw_decoder.decoder_support._makeBase(address, second, .emms, if (valid) .executable else .recognized_unimplemented, "emms");
                result.isa_path = "MMX/EMMS";
                if (!valid) result.unsupported_reason = "prefixes are invalid for EMMS";
                try raw_decoder.decoder_support._appendText(&result, "emms", .{});
                return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
            } else if (second == 0x1F) {
                const modrm = try cursor.readModRm();
                var sib: ?Sib = null;
                const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
                var result = raw_decoder.decoder_support._makeBase(address, second, .nop, .executable, "nop");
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
                const rm_text = try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
                try raw_decoder.decoder_support._appendText(&result, "nop {s}", .{rm_text});
                return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
            } else if (second == 0xA2) {
                var result = raw_decoder.decoder_support._makeBase(address, second, .cpuid, .executable, "cpuid");
                result.isa_path = "CPU/CPUID.inc";
                try raw_decoder.decoder_support._appendText(&result, "cpuid", .{});
                return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
            } else if (second >= 0x80 and second <= 0x8F) {
                const relative = try raw_decoder.decoder_support._readI32(&cursor);
                const condition: u4 = @truncate(second & 0x0F);
                const mnemonic = raw_decoder.decoder_support._conditionMnemonic(condition);
                var result = raw_decoder.decoder_support._makeBase(address, second, .jcc_rel, .executable, mnemonic);
                result.control = .conditional_jump;
                result.condition = condition;
                result.isa_path = raw_decoder.decoder_support._conditionIsaPath(condition);
                result.transfer = highway.relativeControl(.conditional_jump, address, @intCast(cursor.offset), relative, true);
                result.target = @truncate(result.transfer.?.target);
                try raw_decoder.decoder_support._appendText(&result, "{s} 0x{X:0>8}", .{ mnemonic, result.target });
                return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
            } else if (second >= 0x40 and second <= 0x4F) {
                const modrm = try cursor.readModRm();
                var sib: ?Sib = null;
                const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
                const condition: u4 = @truncate(second & 0x0F);
                const mnemonic = raw_decoder.decoder_support._cmovMnemonic(condition);
                var result = raw_decoder.decoder_support._makeBase(address, second, .cmovcc, .executable, mnemonic);
                result.modrm = modrm;
                result.sib = sib;
                result.operand = rm;
                result.register = raw_decoder.decoder_support._registerFromBits(modrm.reg);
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
                const rm_text = try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
                try raw_decoder.decoder_support._appendText(&result, "{s} {s}, {s}", .{ mnemonic, if (result.width == .bits16) raw_decoder.decoder_support._reg16Name(result.register.?) else raw_decoder.decoder_support._reg32Name(result.register.?), rm_text });
                return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
            } else if (second >= 0x90 and second <= 0x9F) {
                const modrm = try cursor.readModRm();
                var sib: ?Sib = null;
                const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
                const condition: u4 = @truncate(second & 0x0F);
                const mnemonic = raw_decoder.decoder_support._setccMnemonic(condition);
                var result = raw_decoder.decoder_support._makeBase(address, second, .setcc, .executable, mnemonic);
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
                    try std.fmt.bufPrint(&rm_buf, "{s}", .{raw_decoder.decoder_support._byteRegisterName(byte_reg)})
                else
                    try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
                try raw_decoder.decoder_support._appendText(&result, "{s} {s}", .{ mnemonic, rm_text });
                return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
            } else if (second == 0xB0 or second == 0xB1) {
                const modrm = try cursor.readModRm();
                var sib: ?Sib = null;
                const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
                const width: highway.Width = if (second == 0xB0)
                    .bits8
                else if (prefixes.operand_size_override)
                    .bits16
                else
                    .bits32;
                const source = raw_decoder.decoder_support._registerFromBits(modrm.reg);
                var result = raw_decoder.decoder_support._makeBase(address, second, .cmpxchg, .executable, "cmpxchg");
                result.modrm = modrm;
                result.sib = sib;
                result.operand = rm;
                result.register = source;
                result.width = width;
                result.segment_override = prefixes.segment_override;
                result.locked = prefixes.locked;
                result.repeated = prefixes.repeated;
                result.isa_path = "ATOMIC/CMPXCHG";
                if (width == .bits8) {
                    result.byte_register = ByteRegister.fromEncoding(modrm.reg);
                    if (modrm.mod == 3) result.byte_rm_register = ByteRegister.fromEncoding(modrm.rm);
                }
                if (prefixes.repeated) {
                    result.op = .recognized_unimplemented;
                    result.status = .recognized_unimplemented;
                    result.unsupported_reason = "REP prefixes are invalid for CMPXCHG";
                } else if (prefixes.locked and modrm.mod == 3) {
                    result.op = .recognized_unimplemented;
                    result.status = .recognized_unimplemented;
                    result.unsupported_reason = "LOCK requires a memory destination for CMPXCHG";
                }
                var rm_buf: [64]u8 = undefined;
                const rm_text = if (width == .bits8 and result.byte_rm_register != null)
                    try std.fmt.bufPrint(&rm_buf, "{s}", .{raw_decoder.decoder_support._byteRegisterName(result.byte_rm_register.?)})
                else
                    try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
                const source_text = if (width == .bits8)
                    raw_decoder.decoder_support._byteRegisterName(result.byte_register.?)
                else if (width == .bits16)
                    raw_decoder.decoder_support._reg16Name(source)
                else
                    raw_decoder.decoder_support._reg32Name(source);
                try raw_decoder.decoder_support._appendText(&result, "cmpxchg {s}, {s}", .{ rm_text, source_text });
                return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
            } else if (second == 0xB6 or second == 0xB7 or second == 0xBE or second == 0xBF) {
                const modrm = try cursor.readModRm();
                var sib: ?Sib = null;
                const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
                const source_width: highway.Width = if (second == 0xB6 or second == 0xBE) .bits8 else .bits16;
                const destination_width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
                const sign_extend = second == 0xBE or second == 0xBF;
                const destination = raw_decoder.decoder_support._registerFromBits(modrm.reg);
                const mnemonic: []const u8 = if (sign_extend) "movsx" else "movzx";
                var result = raw_decoder.decoder_support._makeBase(address, second, .mov_extend, .executable, mnemonic);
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
                    break :blk try std.fmt.bufPrint(&rm_buf, "{s}", .{raw_decoder.decoder_support._byteRegisterName(result.byte_rm_register.?)});
                } else try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
                const destination_text = if (destination_width == .bits16) raw_decoder.decoder_support._reg16Name(destination) else raw_decoder.decoder_support._reg32Name(destination);
                try raw_decoder.decoder_support._appendText(&result, "{s} {s}, {s}", .{ mnemonic, destination_text, rm_text });
                return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
            } else if (second == 0xBC or second == 0xBD) {
                const modrm = try cursor.readModRm();
                var sib: ?Sib = null;
                const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
                const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
                const mnemonic: []const u8 = if (second == 0xBC) "bsf" else "bsr";
                const valid = !prefixes.locked and !prefixes.repeated;
                var result = raw_decoder.decoder_support._makeBase(address, second, if (valid) .bit_scan else .recognized_unimplemented, if (valid) .executable else .recognized_unimplemented, mnemonic);
                result.modrm = modrm;
                result.sib = sib;
                result.operand = rm;
                result.register = raw_decoder.decoder_support._registerFromBits(modrm.reg);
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
                const rm_text = try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
                const destination = if (width == .bits16) raw_decoder.decoder_support._reg16Name(result.register.?) else raw_decoder.decoder_support._reg32Name(result.register.?);
                try raw_decoder.decoder_support._appendText(&result, "{s} {s}, {s}", .{ mnemonic, destination, rm_text });
                return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
            } else if (second == 0xAF) {
                const modrm = try cursor.readModRm();
                var sib: ?Sib = null;
                const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
                const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
                const destination = raw_decoder.decoder_support._registerFromBits(modrm.reg);
                var result = raw_decoder.decoder_support._makeBase(address, second, .imul_rm, .executable, "imul");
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
                const rm_text = try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
                try raw_decoder.decoder_support._appendText(&result, "imul {s}, {s}", .{ if (width == .bits16) raw_decoder.decoder_support._reg16Name(destination) else raw_decoder.decoder_support._reg32Name(destination), rm_text });
                return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
            } else if (second == 0xC7) {
                const modrm = try cursor.readModRm();
                var sib: ?Sib = null;
                const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
                var result = raw_decoder.decoder_support._makeBase(address, second, .cmpxchg8b, .executable, "cmpxchg8b");
                result.modrm = modrm;
                result.sib = sib;
                result.operand = rm;
                result.width = .bits64;
                result.segment_override = prefixes.segment_override;
                result.locked = prefixes.locked;
                result.repeated = prefixes.repeated;
                result.isa_path = "ATOMIC/CMPXCHG8B";
                if (modrm.reg != 1 or modrm.mod == 3) {
                    result.op = .recognized_unimplemented;
                    result.status = .recognized_unimplemented;
                    result.unsupported_reason = "CMPXCHG8B requires the /1 memory form";
                } else if (prefixes.repeated) {
                    result.op = .recognized_unimplemented;
                    result.status = .recognized_unimplemented;
                    result.unsupported_reason = "REP prefixes are invalid for CMPXCHG8B";
                } else if (prefixes.operand_size_override) {
                    result.op = .recognized_unimplemented;
                    result.status = .recognized_unimplemented;
                    result.unsupported_reason = "operand-size override is not admitted for CMPXCHG8B";
                }
                var rm_buf: [64]u8 = undefined;
                const rm_text = try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
                try raw_decoder.decoder_support._appendText(&result, "cmpxchg8b {s}", .{rm_text});
                return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
            } else if (second == 0xC0 or second == 0xC1) {
                const modrm = try cursor.readModRm();
                var sib: ?Sib = null;
                const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
                const width: highway.Width = if (second == 0xC0)
                    .bits8
                else if (prefixes.operand_size_override)
                    .bits16
                else
                    .bits32;
                const source = raw_decoder.decoder_support._registerFromBits(modrm.reg);
                var result = raw_decoder.decoder_support._makeBase(address, second, .xadd, .executable, "xadd");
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
                    try std.fmt.bufPrint(&rm_buf, "{s}", .{raw_decoder.decoder_support._byteRegisterName(result.byte_rm_register.?)})
                else
                    try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
                const source_text = if (width == .bits8)
                    raw_decoder.decoder_support._byteRegisterName(result.byte_register.?)
                else if (width == .bits16)
                    raw_decoder.decoder_support._reg16Name(source)
                else
                    raw_decoder.decoder_support._reg32Name(source);
                try raw_decoder.decoder_support._appendText(&result, "xadd {s}, {s}", .{ rm_text, source_text });
                return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
            } else if (second == 0xA4 or second == 0xA5 or second == 0xAC or second == 0xAD) {
                const modrm = try cursor.readModRm();
                var sib: ?Sib = null;
                const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
                const uses_cl = second == 0xA5 or second == 0xAD;
                const immediate: u32 = if (uses_cl) 0 else try raw_decoder.decoder_support._readU8(&cursor);
                const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
                const is_left = second == 0xA4 or second == 0xA5;
                const mnemonic = if (is_left) "shld" else "shrd";
                const source = raw_decoder.decoder_support._registerFromBits(modrm.reg);
                var result = raw_decoder.decoder_support._makeBase(address, second, .double_shift, .executable, mnemonic);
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
                const rm_text = try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
                if (uses_cl) {
                    try raw_decoder.decoder_support._appendText(&result, "{s} {s}, {s}, cl", .{ mnemonic, rm_text, raw_decoder.decoder_support._reg32Name(source) });
                } else {
                    try raw_decoder.decoder_support._appendText(&result, "{s} {s}, {s}, {d}", .{ mnemonic, rm_text, raw_decoder.decoder_support._reg32Name(source), immediate });
                }
                return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
            } else if (second == 0xBA) {
                const modrm = try cursor.readModRm();
                var sib: ?Sib = null;
                const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
                const immediate: u32 = try raw_decoder.decoder_support._readU8(&cursor);
                const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
                const mnemonic: []const u8 = switch (modrm.reg) {
                    4 => "bt",
                    5 => "bts",
                    6 => "btr",
                    7 => "btc",
                    else => "db",
                };
                var result = raw_decoder.decoder_support._makeBase(address, second, .bit_test_immediate, .executable, mnemonic);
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
                const rm_text = try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
                try raw_decoder.decoder_support._appendText(&result, "{s} {s}, {d}", .{ mnemonic, rm_text, immediate });
                return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
            } else if (second == 0xA3 or second == 0xAB or second == 0xB3 or second == 0xBB) {
                const modrm = try cursor.readModRm();
                var sib: ?Sib = null;
                const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
                const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
                const source = raw_decoder.decoder_support._registerFromBits(modrm.reg);
                const mnemonic: []const u8 = switch (second) {
                    0xA3 => "bt",
                    0xAB => "bts",
                    0xB3 => "btr",
                    0xBB => "btc",
                    else => unreachable,
                };
                var result = raw_decoder.decoder_support._makeBase(address, second, .bit_test_register, .executable, mnemonic);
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
                const rm_text = try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
                const source_text = if (width == .bits16) raw_decoder.decoder_support._reg16Name(source) else raw_decoder.decoder_support._reg32Name(source);
                try raw_decoder.decoder_support._appendText(&result, "{s} {s}, {s}", .{ mnemonic, rm_text, source_text });
                return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
            } else if (second >= 0xC8 and second <= 0xCF) {
                const register: Register = @enumFromInt(@as(u4, @truncate(second & 7)));
                var result = raw_decoder.decoder_support._makeBase(address, second, .bswap_reg, .executable, "bswap");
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
                try raw_decoder.decoder_support._appendText(&result, "bswap {s}", .{raw_decoder.decoder_support._reg32Name(register)});
                return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
            }
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .recognized_unimplemented, .recognized_unimplemented, "db");
            result.isa_path = "UNKNOWN";
            result.unsupported_reason = "two-byte opcode is not decoded by the PE raw bridge yet";
            try raw_decoder.decoder_support._appendText(&result, "db 0x0F, 0x{X:0>2}", .{second});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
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
            var result = raw_decoder.decoder_support._makeBase(address, opcode, if (valid) .decimal_adjust else .recognized_unimplemented, if (valid) .executable else .recognized_unimplemented, mnemonic);
            result.isa_path = "BCD/DECIMAL-ADJUST";
            result.locked = prefixes.locked;
            if (!valid) result.unsupported_reason = "LOCK is invalid for decimal-adjust instructions";
            try raw_decoder.decoder_support._appendText(&result, "{s}", .{mnemonic});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xD4, 0xD5 => {
            const base = try raw_decoder.decoder_support._readU8(&cursor);
            const is_aam = opcode == 0xD4;
            const valid = !prefixes.locked and !prefixes.repeated and (!is_aam or base != 0);
            var result = raw_decoder.decoder_support._makeBase(address, opcode, if (valid) .ascii_adjust else .recognized_unimplemented, if (valid) .executable else .recognized_unimplemented, if (is_aam) "aam" else "aad");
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
            try raw_decoder.decoder_support._appendText(&result, "{s} {d}", .{ if (is_aam) "aam" else "aad", base });
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xD6 => {
            // SALC is an undocumented, but long-established x86 instruction:
            // AL becomes 0xFF when CF is set and 0 otherwise. Operand/address
            // size and segment prefixes do not change its operation. LOCK and
            // REP are not admitted by this bridge.
            const valid = !prefixes.locked and !prefixes.repeated;
            var result = raw_decoder.decoder_support._makeBase(address, opcode, if (valid) .salc else .recognized_unimplemented, if (valid) .executable else .recognized_unimplemented, "salc");
            result.isa_path = "FLAGS/SALC";
            result.locked = prefixes.locked;
            result.repeated = prefixes.repeated;
            if (!valid) result.unsupported_reason = if (prefixes.locked)
                "LOCK is invalid for SALC"
            else
                "REP prefixes are not admitted for SALC";
            try raw_decoder.decoder_support._appendText(&result, "salc", .{});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x9C, 0x9D => {
            const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
            const is_push = opcode == 0x9C;
            var result = raw_decoder.decoder_support._makeBase(address, opcode, if (is_push) .push_flags else .pop_flags, .executable, if (is_push) "pushf" else "popf");
            result.width = width;
            result.isa_path = if (is_push)
                (if (width == .bits16) "PUSH/PUSHF.inc" else "PUSH/PUSHFD.inc")
            else
                "UNKNOWN";
            try raw_decoder.decoder_support._appendText(&result, "{s}", .{if (is_push) (if (width == .bits16) "pushf" else "pushfd") else if (width == .bits16) "popf" else "popfd"});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x9E => {
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .sahf, .executable, "sahf");
            result.isa_path = "FLAGS/SAHF";
            try raw_decoder.decoder_support._appendText(&result, "sahf", .{});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x9F => {
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .lahf, .executable, "lahf");
            result.isa_path = "FLAGS/LAHF";
            try raw_decoder.decoder_support._appendText(&result, "lahf", .{});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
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
            var result = raw_decoder.decoder_support._makeBase(address, opcode, op, .executable, mnemonic);
            result.isa_path = "FLAGS/CARRY-CONTROL";
            if (prefixes.locked) {
                result.op = .recognized_unimplemented;
                result.status = .recognized_unimplemented;
                result.unsupported_reason = "LOCK is invalid on carry-flag control instructions";
            }
            try raw_decoder.decoder_support._appendText(&result, "{s}", .{mnemonic});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x99 => {
            const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
            const mnemonic: []const u8 = if (width == .bits16) "cwd" else "cdq";
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .sign_extend_accumulator, .executable, mnemonic);
            result.width = width;
            result.locked = prefixes.locked;
            result.repeated = prefixes.repeated;
            result.isa_path = "CONVERT/CWD-CDQ.inc";
            if (prefixes.locked or prefixes.repeated) {
                result.op = .recognized_unimplemented;
                result.status = .recognized_unimplemented;
                result.unsupported_reason = "LOCK/REP prefixes are invalid on CWD/CDQ";
            }
            try raw_decoder.decoder_support._appendText(&result, "{s}", .{mnemonic});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x98 => {
            const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
            const mnemonic: []const u8 = if (width == .bits16) "cbw" else "cwde";
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .sign_extend_accumulator, .executable, mnemonic);
            result.width = width;
            result.locked = prefixes.locked;
            result.repeated = prefixes.repeated;
            result.isa_path = "CONVERT/CBW-CWDE.inc";
            if (prefixes.locked or prefixes.repeated) {
                result.op = .recognized_unimplemented;
                result.status = .recognized_unimplemented;
                result.unsupported_reason = "LOCK/REP prefixes are invalid on CBW/CWDE";
            }
            try raw_decoder.decoder_support._appendText(&result, "{s}", .{mnemonic});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x90 => {
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .nop, .executable, "nop");
            try raw_decoder.decoder_support._appendText(&result, "nop", .{});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xE0...0xE3 => {
            const displacement = try raw_decoder.decoder_support._readI8(&cursor);
            const mnemonic: []const u8 = switch (opcode) {
                0xE0 => "loopne",
                0xE1 => "loope",
                0xE2 => "loop",
                0xE3 => if (prefixes.address_size_override) "jcxz" else "jecxz",
                else => unreachable,
            };
            const valid = !prefixes.locked and !prefixes.repeated;
            var result = raw_decoder.decoder_support._makeBase(address, opcode, if (valid) .loop_rel else .recognized_unimplemented, if (valid) .executable else .recognized_unimplemented, mnemonic);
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
            try raw_decoder.decoder_support._appendText(&result, "{s} 0x{X:0>8}", .{ mnemonic, result.target });
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x9B => {
            // The raw PE model executes x87 operations synchronously and does
            // not queue deferred x87 exceptions, so FWAIT only advances EIP.
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .nop, .executable, "fwait");
            result.isa_path = "X87/X87.inc";
            try raw_decoder.decoder_support._appendText(&result, "fwait", .{});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xFC, 0xFD => {
            const set = opcode == 0xFD;
            var result = raw_decoder.decoder_support._makeBase(address, opcode, if (set) .set_direction_flag else .clear_direction_flag, .executable, if (set) "std" else "cld");
            result.isa_path = if (set) "FLAGS/STD" else "FLAGS/CLD";
            try raw_decoder.decoder_support._appendText(&result, "{s}", .{if (set) "std" else "cld"});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xD7 => {
            const valid = !prefixes.locked;
            var result = raw_decoder.decoder_support._makeBase(address, opcode, if (valid) .xlat else .recognized_unimplemented, if (valid) .executable else .recognized_unimplemented, "xlat");
            result.address_size_override = prefixes.address_size_override;
            result.segment_override = prefixes.segment_override;
            result.isa_path = "XLAT/XLATB";
            if (!valid) result.unsupported_reason = "LOCK is invalid for XLAT";
            try raw_decoder.decoder_support._appendText(&result, "xlat", .{});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x91...0x97 => {
            const register: Register = @enumFromInt(@as(u4, @truncate(opcode & 7)));
            const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .xchg_eax_reg, .executable, "xchg");
            result.register = register;
            result.width = width;
            result.isa_path = "XCHG/XCHG.inc";
            if (prefixes.locked) {
                result.op = .recognized_unimplemented;
                result.status = .recognized_unimplemented;
                result.unsupported_reason = "LOCK is invalid for register XCHG";
            }
            const accumulator = if (width == .bits16) "ax" else "eax";
            const other = if (width == .bits16) raw_decoder.decoder_support._reg16Name(register) else raw_decoder.decoder_support._reg32Name(register);
            try raw_decoder.decoder_support._appendText(&result, "xchg {s}, {s}", .{ accumulator, other });
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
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
            var result = raw_decoder.decoder_support._makeBase(address, opcode, if (valid) .string_lods else .recognized_unimplemented, if (valid) .executable else .recognized_unimplemented, mnemonic);
            result.width = width;
            result.segment_override = prefixes.segment_override;
            result.repeated = prefixes.repeated;
            result.repeat_not_equal = prefixes.repeat_not_equal;
            result.address_size_override = prefixes.address_size_override;
            result.isa_path = "STRING-OPS/LODS";
            if (!valid) result.unsupported_reason = "LOCK is invalid for LODS";
            const repeat_text: []const u8 = if (!prefixes.repeated) "" else if (prefixes.repeat_not_equal) "repne " else "rep ";
            try raw_decoder.decoder_support._appendText(&result, "{s}{s}", .{ repeat_text, mnemonic });
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xA4, 0xA5 => {
            const width: highway.Width = if (opcode == 0xA4)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            const mnemonic: []const u8 = if (width == .bits8) "movsb" else if (width == .bits16) "movsw" else "movsd";
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .string_movs, .executable, mnemonic);
            result.width = width;
            result.segment_override = prefixes.segment_override;
            result.repeated = prefixes.repeated;
            result.isa_path = "STRING-OPS/MOVS";
            if (prefixes.locked) {
                result.op = .recognized_unimplemented;
                result.status = .recognized_unimplemented;
                result.unsupported_reason = "LOCK is invalid for MOVS";
            }
            try raw_decoder.decoder_support._appendText(&result, "{s}{s}", .{ if (prefixes.repeated) "rep " else "", mnemonic });
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xA6, 0xA7 => {
            const width: highway.Width = if (opcode == 0xA6)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            const mnemonic: []const u8 = if (width == .bits8) "cmpsb" else if (width == .bits16) "cmpsw" else "cmpsd";
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .string_cmps, .executable, mnemonic);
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
            try raw_decoder.decoder_support._appendText(&result, "{s}{s}", .{ repeat_text, mnemonic });
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xAA, 0xAB => {
            const width: highway.Width = if (opcode == 0xAA)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            const mnemonic: []const u8 = if (width == .bits8) "stosb" else if (width == .bits16) "stosw" else "stosd";
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .string_stos, .executable, mnemonic);
            result.width = width;
            result.repeated = prefixes.repeated;
            result.isa_path = "STRING-OPS/STOS";
            if (prefixes.locked) {
                result.op = .recognized_unimplemented;
                result.status = .recognized_unimplemented;
                result.unsupported_reason = "LOCK is invalid for STOS";
            }
            try raw_decoder.decoder_support._appendText(&result, "{s}{s}", .{ if (prefixes.repeated) "rep " else "", mnemonic });
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xAE, 0xAF => {
            const width: highway.Width = if (opcode == 0xAE)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            const mnemonic: []const u8 = if (width == .bits8) "scasb" else if (width == .bits16) "scasw" else "scasd";
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .string_scas, .executable, mnemonic);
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
            try raw_decoder.decoder_support._appendText(&result, "{s}{s}", .{ repeat_text, mnemonic });
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xC2, 0xC3 => {
            const stack_cleanup = if (opcode == 0xC2) try raw_decoder.decoder_support._readU16(&cursor) else 0;
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .ret, .executable, "ret");
            result.control = .near_return;
            result.immediate = stack_cleanup;
            if (opcode == 0xC2) {
                try raw_decoder.decoder_support._appendText(&result, "ret 0x{X}", .{stack_cleanup});
            } else {
                try raw_decoder.decoder_support._appendText(&result, "ret", .{});
            }
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x60, 0x61 => {
            const is_pusha = opcode == 0x60;
            const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
            const mnemonic = if (is_pusha)
                (if (width == .bits16) "pusha" else "pushad")
            else
                (if (width == .bits16) "popa" else "popad");
            const supported = !prefixes.locked and !prefixes.repeated;
            var result = raw_decoder.decoder_support._makeBase(
                address,
                opcode,
                if (is_pusha) .pusha else .popa,
                if (supported) .executable else .recognized_unimplemented,
                mnemonic,
            );
            result.width = width;
            result.isa_path = if (is_pusha) "PUSH/PUSHA.inc" else "POP/POPA.inc";
            if (!supported) result.unsupported_reason = "LOCK/REP prefixes are invalid for PUSHA/POPA";
            try raw_decoder.decoder_support._appendText(&result, "{s}", .{mnemonic});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x50...0x57 => {
            const reg: Register = @enumFromInt(@as(u4, @truncate(opcode - 0x50)));
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .push_reg, .executable, "push");
            result.register = reg;
            try raw_decoder.decoder_support._appendText(&result, "push {s}", .{raw_decoder.decoder_support._reg32Name(reg)});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x58...0x5F => {
            const reg: Register = @enumFromInt(@as(u4, @truncate(opcode - 0x58)));
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .pop_reg, .executable, "pop");
            result.register = reg;
            try raw_decoder.decoder_support._appendText(&result, "pop {s}", .{raw_decoder.decoder_support._reg32Name(reg)});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xC9 => {
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .leave, .executable, "leave");
            result.width = if (prefixes.operand_size_override) .bits16 else .bits32;
            try raw_decoder.decoder_support._appendText(&result, "leave", .{});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x68 => {
            const imm = try raw_decoder.decoder_support._readU32(&cursor);
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .push_imm, .executable, "push");
            result.immediate = imm;
            try raw_decoder.decoder_support._appendText(&result, "push 0x{X:0>8}", .{imm});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x6A => {
            const imm8 = try raw_decoder.decoder_support._readI8(&cursor);
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .push_imm, .executable, "push");
            result.immediate = @as(u32, @bitCast(@as(i32, imm8)));
            try raw_decoder.decoder_support._appendText(&result, "push {d}", .{imm8});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x69, 0x6B => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
            const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
            const immediate: u32 = if (opcode == 0x6B)
                @bitCast(@as(i32, try raw_decoder.decoder_support._readI8(&cursor)))
            else if (width == .bits16)
                @as(u32, try raw_decoder.decoder_support._readU16(&cursor))
            else
                try raw_decoder.decoder_support._readU32(&cursor);
            const destination = raw_decoder.decoder_support._registerFromBits(modrm.reg);
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .imul_immediate, .executable, "imul");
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
            const rm_text = try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
            try raw_decoder.decoder_support._appendText(&result, "imul {s}, {s}, 0x{X}", .{
                if (width == .bits16) raw_decoder.decoder_support._reg16Name(destination) else raw_decoder.decoder_support._reg32Name(destination),
                rm_text,
                immediate,
            });
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xB0...0xB7 => {
            const reg = ByteRegister.fromEncoding(@truncate(opcode - 0xB0));
            const immediate = try raw_decoder.decoder_support._readU8(&cursor);
            const supported = !prefixes.locked and !prefixes.repeated;
            var result = raw_decoder.decoder_support._makeBase(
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
            try raw_decoder.decoder_support._appendText(&result, "mov {s}, 0x{X:0>2}", .{ raw_decoder.decoder_support._byteRegisterName(reg), immediate });
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xB8...0xBF => {
            const reg: Register = @enumFromInt(@as(u4, @truncate(opcode - 0xB8)));
            const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
            const imm: u32 = if (width == .bits16) try raw_decoder.decoder_support._readU16(&cursor) else try raw_decoder.decoder_support._readU32(&cursor);
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .mov_reg_imm, .executable, "mov");
            result.register = reg;
            result.width = width;
            result.immediate = imm;
            try raw_decoder.decoder_support._appendText(&result, "mov {s}, 0x{X}", .{ if (width == .bits16) raw_decoder.decoder_support._reg16Name(reg) else raw_decoder.decoder_support._reg32Name(reg), imm });
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xE8 => {
            const rel = try raw_decoder.decoder_support._readI32(&cursor);
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .call_rel, .executable, "call");
            result.control = .near_call;
            result.transfer = highway.relativeControl(.call, address, @intCast(cursor.offset), rel, true);
            result.target = @truncate(result.transfer.?.target);
            try raw_decoder.decoder_support._appendText(&result, "call 0x{X:0>8}", .{result.target});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xE9 => {
            const rel = try raw_decoder.decoder_support._readI32(&cursor);
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .jmp_rel, .executable, "jmp");
            result.control = .near_jump;
            result.transfer = highway.relativeControl(.jump, address, @intCast(cursor.offset), rel, true);
            result.target = @truncate(result.transfer.?.target);
            try raw_decoder.decoder_support._appendText(&result, "jmp 0x{X:0>8}", .{result.target});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x70...0x7F => {
            const relative = try raw_decoder.decoder_support._readI8(&cursor);
            const condition: u4 = @truncate(opcode & 0x0F);
            const mnemonic = raw_decoder.decoder_support._conditionMnemonic(condition);
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .jcc_rel, .executable, mnemonic);
            result.control = .conditional_jump;
            result.condition = condition;
            result.isa_path = raw_decoder.decoder_support._conditionIsaPath(condition);
            result.transfer = highway.relativeControl(.conditional_jump, address, @intCast(cursor.offset), relative, true);
            result.target = @truncate(result.transfer.?.target);
            try raw_decoder.decoder_support._appendText(&result, "{s} 0x{X:0>8}", .{ mnemonic, result.target });
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x84, 0x85 => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
            var rm_buf: [64]u8 = undefined;
            const rm_text = try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
            const width: highway.Width = if (opcode == 0x84)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .binary, .executable, "test");
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.register = raw_decoder.decoder_support._registerFromBits(modrm.reg);
            result.binary_op = .test_bits;
            result.width = width;
            result.segment_override = prefixes.segment_override;
            if (width == .bits8) {
                result.byte_register = ByteRegister.fromEncoding(modrm.reg);
                if (modrm.mod == 3) result.byte_rm_register = ByteRegister.fromEncoding(modrm.rm);
            }
            try raw_decoder.decoder_support._appendText(&result, "test {s}, {s}", .{ rm_text, raw_decoder.decoder_support._reg32Name(raw_decoder.decoder_support._registerFromBits(modrm.reg)) });
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xA8, 0xA9 => {
            const width: highway.Width = if (opcode == 0xA8)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            const immediate: u32 = if (width == .bits8)
                @as(u32, try raw_decoder.decoder_support._readU8(&cursor))
            else if (width == .bits16)
                @as(u32, try raw_decoder.decoder_support._readU16(&cursor))
            else
                try raw_decoder.decoder_support._readU32(&cursor);
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .binary_immediate, .executable, "test");
            result.operand = .{ .reg = .eax };
            result.register = .eax;
            result.binary_op = .test_bits;
            result.width = width;
            result.immediate = immediate;
            result.isa_path = "TEST/TEST.inc";
            if (width == .bits8) result.byte_rm_register = ByteRegister.fromEncoding(0);
            try raw_decoder.decoder_support._appendText(&result, "test {s}, 0x{X}", .{
                if (width == .bits8) "al" else if (width == .bits16) "ax" else "eax",
                immediate,
            });
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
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
                @as(u32, try raw_decoder.decoder_support._readU8(&cursor))
            else if (width == .bits16)
                @as(u32, try raw_decoder.decoder_support._readU16(&cursor))
            else
                try raw_decoder.decoder_support._readU32(&cursor);
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .binary_immediate, .executable, @tagName(encoding.op));
            result.operand = .{ .reg = .eax };
            result.register = .eax;
            result.binary_op = encoding.op;
            result.width = width;
            result.immediate = immediate;
            result.locked = prefixes.locked;
            if (width == .bits8) result.byte_rm_register = ByteRegister.fromEncoding(0);
            try raw_decoder.decoder_support._appendText(&result, "{s} {s}, 0x{X}", .{
                @tagName(encoding.op),
                if (width == .bits8) "al" else if (width == .bits16) "ax" else "eax",
                immediate,
            });
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xEB => {
            const rel = @as(i32, try raw_decoder.decoder_support._readI8(&cursor));
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .jmp_rel, .executable, "jmp");
            result.control = .near_jump;
            result.transfer = highway.relativeControl(.jump, address, @intCast(cursor.offset), rel, true);
            result.target = @truncate(result.transfer.?.target);
            try raw_decoder.decoder_support._appendText(&result, "jmp 0x{X:0>8}", .{result.target});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x00...0x03, 0x08...0x0B, 0x10...0x13, 0x18...0x1B, 0x20...0x23, 0x28...0x2B, 0x30...0x33, 0x38...0x3B => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
            var rm_buf: [64]u8 = undefined;
            const rm_text = try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
            const encoding = highway.classifyLegacyBinaryOpcode(opcode).?;
            const binary_op = encoding.op;
            const mnemonic = @tagName(binary_op);
            const width: highway.Width = if ((opcode & 1) == 0)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .binary, .executable, mnemonic);
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.register = raw_decoder.decoder_support._registerFromBits(modrm.reg);
            result.binary_op = binary_op;
            result.width = width;
            result.locked = prefixes.locked;
            result.segment_override = prefixes.segment_override;
            if (width == .bits8) {
                result.byte_register = ByteRegister.fromEncoding(modrm.reg);
                if (modrm.mod == 3) result.byte_rm_register = ByteRegister.fromEncoding(modrm.rm);
            }
            if (encoding.direction == .register_destination) {
                try raw_decoder.decoder_support._appendText(&result, "{s} {s}, {s}", .{ mnemonic, raw_decoder.decoder_support._reg32Name(raw_decoder.decoder_support._registerFromBits(modrm.reg)), rm_text });
            } else {
                try raw_decoder.decoder_support._appendText(&result, "{s} {s}, {s}", .{ mnemonic, rm_text, raw_decoder.decoder_support._reg32Name(raw_decoder.decoder_support._registerFromBits(modrm.reg)) });
            }
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x80, 0x81, 0x83 => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
            const encoding = highway.classifyGroup1(modrm.reg);
            const width: highway.Width = if (opcode == 0x80)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            const immediate: u32 = if (opcode == 0x80 or opcode == 0x83)
                @as(u32, @bitCast(@as(i32, try raw_decoder.decoder_support._readI8(&cursor))))
            else if (width == .bits16)
                try raw_decoder.decoder_support._readU16(&cursor)
            else
                try raw_decoder.decoder_support._readU32(&cursor);
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .binary_immediate, .executable, @tagName(encoding.op));
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.binary_op = encoding.op;
            result.width = width;
            result.immediate = immediate;
            result.locked = prefixes.locked;
            result.segment_override = prefixes.segment_override;
            if (width == .bits8 and modrm.mod == 3) result.byte_rm_register = ByteRegister.fromEncoding(modrm.rm);
            try raw_decoder.decoder_support._appendText(&result, "{s} r/m, 0x{X}", .{ @tagName(encoding.op), immediate });
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xF7 => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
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
                try raw_decoder.decoder_support._readU16(&cursor)
            else
                try raw_decoder.decoder_support._readU32(&cursor);
            var result = raw_decoder.decoder_support._makeBase(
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
                const rm_text = try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
                try raw_decoder.decoder_support._appendText(&result, "test {s}, 0x{X}", .{ rm_text, test_immediate });
            } else if (is_neg or is_not or is_unsigned_multiply or is_signed_multiply or is_unsigned_divide or is_signed_divide) {
                var rm_buf: [64]u8 = undefined;
                const rm_text = try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
                const mnemonic: []const u8 = if (is_neg) "neg" else if (is_not) "not" else if (is_unsigned_multiply) "mul" else if (is_signed_multiply) "imul" else if (is_signed_divide) "idiv" else "div";
                if (is_unsigned_multiply or is_signed_multiply) result.isa_path = "MUL/MUL.inc";
                if (is_unsigned_divide or is_signed_divide) result.isa_path = "DIV/DIV.inc";
                try raw_decoder.decoder_support._appendText(&result, "{s} {s}", .{ mnemonic, rm_text });
            } else {
                result.isa_path = "UNKNOWN";
                result.unsupported_reason = "F7 Group3 extension is not implemented in the PE raw bridge yet";
                try raw_decoder.decoder_support._appendText(&result, "group3 /{d}", .{modrm.reg});
            }
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xF6 => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
            const is_test = modrm.reg == 0;
            const is_not = modrm.reg == 2;
            const is_neg = modrm.reg == 3;
            const is_unsigned_multiply = modrm.reg == 4;
            const is_signed_multiply = modrm.reg == 5;
            const is_unsigned_divide = modrm.reg == 6;
            const is_signed_divide = modrm.reg == 7;
            if (!is_test and !is_not and !is_neg and !is_unsigned_multiply and !is_signed_multiply and !is_unsigned_divide and !is_signed_divide) {
                var result = raw_decoder.decoder_support._makeBase(address, opcode, .recognized_unimplemented, .recognized_unimplemented, "group3");
                result.modrm = modrm;
                result.sib = sib;
                result.operand = rm;
                result.width = .bits8;
                result.isa_path = "UNKNOWN";
                result.unsupported_reason = "F6 Group3 extension is not implemented in the PE raw bridge yet";
                try raw_decoder.decoder_support._appendText(&result, "group3 /{d}", .{modrm.reg});
                return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
            }
            const immediate = if (is_test) try cursor.readU8() else 0;
            const op: RawOp = if (is_test) .binary_immediate else if (is_neg) .group3_neg else if (is_not) .group3_not else if (is_unsigned_multiply) .group3_mul else if (is_signed_multiply) .group3_imul else if (is_unsigned_divide) .group3_div else .group3_idiv;
            const mnemonic: []const u8 = if (is_test) "test" else if (is_neg) "neg" else if (is_not) "not" else if (is_unsigned_multiply) "mul" else if (is_signed_multiply) "imul" else if (is_unsigned_divide) "div" else "idiv";
            var result = raw_decoder.decoder_support._makeBase(address, opcode, op, .executable, mnemonic);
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
                try std.fmt.bufPrint(&rm_buf, "{s}", .{raw_decoder.decoder_support._byteRegisterName(byte_reg)})
            else
                try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
            if (is_test) {
                try raw_decoder.decoder_support._appendText(&result, "test {s}, 0x{X}", .{ rm_text, immediate });
            } else {
                try raw_decoder.decoder_support._appendText(&result, "{s} {s}", .{ mnemonic, rm_text });
            }
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xC0, 0xC1, 0xD0, 0xD1, 0xD2, 0xD3 => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
            const width: highway.Width = if (opcode == 0xC0 or opcode == 0xD0 or opcode == 0xD2)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            const from_cl = opcode == 0xD2 or opcode == 0xD3;
            const immediate: u32 = if (opcode == 0xC0 or opcode == 0xC1)
                @as(u32, try raw_decoder.decoder_support._readU8(&cursor))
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
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .group2_shift, .executable, mnemonic);
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.width = width;
            result.immediate = immediate;
            result.shift_from_cl = from_cl;
            result.segment_override = prefixes.segment_override;
            result.locked = prefixes.locked;
            if (width == .bits8 and modrm.mod == 3) {
                result.byte_rm_register = ByteRegister.fromEncoding(modrm.rm);
            }
            if (prefixes.locked) {
                result.op = .recognized_unimplemented;
                result.status = .recognized_unimplemented;
                result.unsupported_reason = "LOCK is not valid on x86 Group2 shifts and rotates";
            }
            var rm_buf: [64]u8 = undefined;
            const rm_text = if (result.byte_rm_register) |byte_reg|
                try std.fmt.bufPrint(&rm_buf, "{s}", .{raw_decoder.decoder_support._byteRegisterName(byte_reg)})
            else
                try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
            if (from_cl) {
                try raw_decoder.decoder_support._appendText(&result, "{s} {s}, cl", .{ mnemonic, rm_text });
            } else {
                try raw_decoder.decoder_support._appendText(&result, "{s} {s}, {d}", .{ mnemonic, rm_text, immediate });
            }
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x88...0x8B => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
            var rm_buf: [64]u8 = undefined;
            const rm_text = try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
            const width: highway.Width = if ((opcode & 1) == 0)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .mov_rm, .executable, "mov");
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.width = width;
            result.register = raw_decoder.decoder_support._registerFromBits(modrm.reg);
            result.segment_override = prefixes.segment_override;
            if (width == .bits8) {
                result.byte_register = ByteRegister.fromEncoding(modrm.reg);
                if (modrm.mod == 3) result.byte_rm_register = ByteRegister.fromEncoding(modrm.rm);
            }
            const d = (opcode >> 1) & 1;
            if (d == 1) {
                try raw_decoder.decoder_support._appendText(&result, "mov {s}, {s}", .{ raw_decoder.decoder_support._reg32Name(raw_decoder.decoder_support._registerFromBits(modrm.reg)), rm_text });
            } else {
                try raw_decoder.decoder_support._appendText(&result, "mov {s}, {s}", .{ rm_text, raw_decoder.decoder_support._reg32Name(raw_decoder.decoder_support._registerFromBits(modrm.reg)) });
            }
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xC6, 0xC7 => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
            const width: highway.Width = if (opcode == 0xC6)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            const immediate = if (width == .bits8)
                @as(u32, try raw_decoder.decoder_support._readU8(&cursor))
            else if (width == .bits16)
                @as(u32, try raw_decoder.decoder_support._readU16(&cursor))
            else
                try raw_decoder.decoder_support._readU32(&cursor);
            const is_mov = modrm.reg == 0;
            var result = raw_decoder.decoder_support._makeBase(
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
            const rm_text = try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
            try raw_decoder.decoder_support._appendText(&result, "mov {s}, 0x{X}", .{ rm_text, immediate });
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xA0...0xA3 => {
            const target_address = try raw_decoder.decoder_support._readU32(&cursor);
            const width: highway.Width = if ((opcode & 1) == 0)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .mov_rm, .executable, "mov");
            result.operand = .{ .mem = .{ .absolute = target_address } };
            result.register = .eax;
            result.width = width;
            result.segment_override = prefixes.segment_override;
            if (width == .bits8) result.byte_register = .{ .base = .eax };
            const text_width_register = if (width == .bits8) "al" else if (width == .bits16) "ax" else "eax";
            if ((opcode & 2) == 0) {
                try raw_decoder.decoder_support._appendText(&result, "mov {s}, [0x{X:0>8}]", .{ text_width_register, target_address });
            } else {
                try raw_decoder.decoder_support._appendText(&result, "mov [0x{X:0>8}], {s}", .{ target_address, text_width_register });
            }
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x8D => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
            if (modrm.mod == 3) {
                var result = raw_decoder.decoder_support._makeBase(address, opcode, .recognized_unimplemented, .recognized_unimplemented, "lea");
                result.unsupported_reason = "LEA requires a memory addressing form";
                return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
            }
            var rm_buf: [64]u8 = undefined;
            const rm_text = try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .lea, .executable, "lea");
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.register = raw_decoder.decoder_support._registerFromBits(modrm.reg);
            result.width = if (prefixes.operand_size_override) .bits16 else .bits32;
            result.segment_override = prefixes.segment_override;
            try raw_decoder.decoder_support._appendText(&result, "lea {s}, {s}", .{ raw_decoder.decoder_support._reg32Name(result.register.?), rm_text });
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x86, 0x87 => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
            const width: highway.Width = if (opcode == 0x86)
                .bits8
            else if (prefixes.operand_size_override)
                .bits16
            else
                .bits32;
            const memory_operand = modrm.mod != 3;
            const valid = !prefixes.repeated and (memory_operand or !prefixes.locked);
            var result = raw_decoder.decoder_support._makeBase(address, opcode, if (valid) .xchg_rm else .recognized_unimplemented, if (valid) .executable else .recognized_unimplemented, "xchg");
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.register = raw_decoder.decoder_support._registerFromBits(modrm.reg);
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
                const rm_register = raw_decoder.decoder_support._registerFromBits(modrm.rm);
                const lhs = if (width == .bits8) raw_decoder.decoder_support._byteRegisterName(result.byte_rm_register.?) else if (width == .bits16) raw_decoder.decoder_support._reg16Name(rm_register) else raw_decoder.decoder_support._reg32Name(rm_register);
                const rhs = if (width == .bits8) raw_decoder.decoder_support._byteRegisterName(result.byte_register.?) else if (width == .bits16) raw_decoder.decoder_support._reg16Name(result.register.?) else raw_decoder.decoder_support._reg32Name(result.register.?);
                try raw_decoder.decoder_support._appendText(&result, "xchg {s}, {s}", .{ lhs, rhs });
            } else {
                var rm_buf: [64]u8 = undefined;
                const rm_text = try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
                const register_text = if (width == .bits8) raw_decoder.decoder_support._byteRegisterName(result.byte_register.?) else if (width == .bits16) raw_decoder.decoder_support._reg16Name(result.register.?) else raw_decoder.decoder_support._reg32Name(result.register.?);
                try raw_decoder.decoder_support._appendText(&result, "xchg {s}, {s}", .{ rm_text, register_text });
            }
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0x8F => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
            const width: highway.Width = if (prefixes.operand_size_override) .bits16 else .bits32;
            const valid = modrm.reg == 0 and !prefixes.locked and !prefixes.repeated;
            var result = raw_decoder.decoder_support._makeBase(address, opcode, if (valid) .pop_rm else .recognized_unimplemented, if (valid) .executable else .recognized_unimplemented, "pop");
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
            const rm_text = try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
            try raw_decoder.decoder_support._appendText(&result, "pop {s}", .{rm_text});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xFE => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
            const info: GroupInfo = switch (modrm.reg) {
                0 => .{ .op = RawOp.group4_inc, .mnemonic = "inc", .control = ControlKind.none, .executable = true, .reason = "" },
                1 => .{ .op = RawOp.group4_dec, .mnemonic = "dec", .control = ControlKind.none, .executable = true, .reason = "" },
                else => .{ .op = RawOp.recognized_unimplemented, .mnemonic = "group4", .control = ControlKind.none, .executable = false, .reason = "undefined Group4 extension" },
            };
            var result = raw_decoder.decoder_support._makeBase(address, opcode, info.op, if (info.executable) .executable else .recognized_unimplemented, info.mnemonic);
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
                try raw_decoder.decoder_support._appendText(&result, "{s} {s}", .{ info.mnemonic, raw_decoder.decoder_support._byteRegisterName(result.byte_rm_register.?) });
            } else {
                var rm_buf: [64]u8 = undefined;
                const rm_text = try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
                try raw_decoder.decoder_support._appendText(&result, "{s} {s}", .{ info.mnemonic, rm_text });
            }
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        0xFF => {
            const modrm = try cursor.readModRm();
            var sib: ?Sib = null;
            const rm = try raw_decoder.decoder_support._parseRm32(&cursor, modrm, &sib);
            var rm_buf: [64]u8 = undefined;
            const rm_text = try raw_decoder.decoder_support._formatRm32(&rm_buf, rm);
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
            var result = raw_decoder.decoder_support._makeBase(address, opcode, info.op, if (info.executable) .executable else .recognized_unimplemented, info.mnemonic);
            result.control = info.control;
            result.modrm = modrm;
            result.sib = sib;
            result.operand = rm;
            result.width = if (prefixes.operand_size_override) .bits16 else .bits32;
            result.segment_override = prefixes.segment_override;
            result.unsupported_reason = info.reason;
            try raw_decoder.decoder_support._appendText(&result, "{s} {s}", .{ info.mnemonic, rm_text });
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
        else => {
            var result = raw_decoder.decoder_support._makeBase(address, opcode, .recognized_unimplemented, .recognized_unimplemented, "db");
            result.isa_path = "UNKNOWN";
            result.unsupported_reason = "opcode is not decoded by the PE raw bridge yet";
            try raw_decoder.decoder_support._appendText(&result, "db 0x{X:0>2}", .{opcode});
            return raw_decoder.decoder_support._finish(&result, bytes, cursor.offset);
        },
    }
}
