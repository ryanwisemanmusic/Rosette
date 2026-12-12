//! Bounded decoder/classifier for the observed Apple AMX instruction word.
//!
//! The encoding is reverse-engineered, not Apple-published. Decoding the
//! instruction word alone identifies the operation family. Some mnemonic
//! aliases (notably EXTRH/EXTRX and EXTRV/EXTRY) require the selected GPR's
//! 64-bit payload and are therefore not guessed by `decode`.

const std = @import("std");

pub const instruction_mask: u32 = 0xffff_fc00;
pub const instruction_value: u32 = 0x0020_1000;

/// The 23 observed opcode IDs. Opcode 17 has two immediate mnemonics; opcode
/// 8 and 9 each select between two operation families using the GPR payload.
pub const Operation = enum {
    ldx,
    ldy,
    stx,
    sty,
    ldz,
    stz,
    ldzi,
    stzi,
    extract_h_or_x,
    extract_v_or_y,
    fma64,
    fms64,
    fma32,
    fms32,
    mac16,
    fma16,
    fms16,
    set,
    clr,
    vecint,
    vecfp,
    matint,
    matfp,
    genlut,
};

/// Stable per-mnemonic names used by the detailed `.inc` contracts.
pub const Mnemonic = enum {
    set,
    clr,
    ldx,
    ldy,
    stx,
    sty,
    ldz,
    stz,
    ldzi,
    stzi,
    fma64,
    fms64,
    fma32,
    fms32,
    mac16,
    fma16,
    fms16,
    vecint,
    vecfp,
    matint,
    matfp,
    extrx,
    extry,
    extrh,
    extrv,
    genlut,
};

/// Ninety-nine enumerated operand forms. These are mode contracts, not
/// additional opcode numbers and not claims that direct execution is
/// implemented.
pub const Form = enum {
    activate_zero_state,
    clear_release_state,
    ldx_single_64_byte_register,
    ldx_multiple_register_transfer,
    ldy_single_64_byte_register,
    ldy_multiple_register_transfer,
    stx_single_64_byte_register,
    stx_multiple_128_byte_pair,
    sty_single_64_byte_register,
    sty_multiple_128_byte_pair,
    ldz_single_64_byte_register,
    ldz_multiple_128_byte_pair,
    stz_single_64_byte_register,
    stz_multiple_128_byte_pair,
    ldzi_interleaved_left_half,
    ldzi_interleaved_right_half,
    stzi_interleaved_left_half,
    stzi_interleaved_right_half,
    fma64_matrix_outer_product,
    fma64_vector_pointwise,
    fma64_product_only,
    fma64_x_plus_z,
    fma64_x_only,
    fma64_y_plus_z,
    fma64_y_only,
    fma64_z_only,
    fma64_zero,
    fms64_matrix_outer_product,
    fms64_vector_pointwise,
    fms64_product_only,
    fms64_x_plus_z,
    fms64_x_only,
    fms64_y_plus_z,
    fms64_y_only,
    fms64_z_only,
    fms64_zero,
    fma32_matrix_outer_product,
    fma32_vector_pointwise,
    fma32_product_only,
    fma32_x_plus_z,
    fma32_x_only,
    fma32_y_plus_z,
    fma32_y_only,
    fma32_z_only,
    fma32_zero,
    fms32_matrix_outer_product,
    fms32_vector_pointwise,
    fms32_product_only,
    fms32_x_plus_z,
    fms32_x_only,
    fms32_y_plus_z,
    fms32_y_only,
    fms32_z_only,
    fms32_zero,
    fma16_matrix_outer_product,
    fma16_vector_pointwise,
    fma16_product_only,
    fma16_x_plus_z,
    fma16_x_only,
    fma16_y_plus_z,
    fma16_y_only,
    fma16_z_only,
    fma16_zero,
    fms16_matrix_outer_product,
    fms16_vector_pointwise,
    fms16_product_only,
    fms16_x_plus_z,
    fms16_x_only,
    fms16_y_plus_z,
    fms16_y_only,
    fms16_z_only,
    fms16_zero,
    mac16_matrix_integer_outer_product,
    mac16_vector_integer_pointwise,
    mac16_product_only,
    mac16_x_plus_z,
    mac16_x_only,
    mac16_y_plus_z,
    mac16_y_only,
    mac16_z_only,
    mac16_zero,
    vecint_vector_alu,
    vecint_indexed_load,
    vecfp_vector_alu,
    vecfp_indexed_load,
    matint_matrix_alu,
    matint_indexed_load,
    matfp_matrix_alu,
    matfp_indexed_load,
    extrx_copy_y_register_to_x,
    extry_copy_x_register_to_y,
    extrh_z_row_copy_to_x,
    extrh_z_row_convert_to_x,
    extrh_z_row_convert_to_y,
    extrv_z_column_copy_to_y,
    extrv_z_column_convert_to_x,
    extrv_z_column_convert_to_y,
    genlut_generate_index_data,
    genlut_indexed_lookup_load,
};

pub const Instruction = struct {
    operation: Operation,
    opcode: u5,
    /// The low five instruction bits are a GPR selector, except SET/CLR.
    selector_or_immediate: u5,
    operand_kind: enum { gpr_selector, immediate },
    raw_word: u32,
};

pub const Classification = struct {
    mnemonic: Mnemonic,
    form: Form,
};

pub const Decoded = union(enum) {
    not_amx,
    instruction: Instruction,
    unclassified: struct {
        opcode: u5,
        selector_or_immediate: u5,
        raw_word: u32,
    },
};

/// Recognize the fixed instruction word and opcode. For opcodes 8/9, this
/// returns the overloaded family; use `classify` with the GPR payload to
/// distinguish the concrete instruction form.
pub fn decode(word: u32) Decoded {
    if ((word & instruction_mask) != instruction_value) return .not_amx;

    const opcode: u5 = @truncate(word >> 5);
    const selector_or_immediate: u5 = @truncate(word);
    const operation = operationForOpcode(opcode, selector_or_immediate) orelse
        return .{ .unclassified = .{
            .opcode = opcode,
            .selector_or_immediate = selector_or_immediate,
            .raw_word = word,
        } };
    return .{ .instruction = .{
        .operation = operation,
        .opcode = opcode,
        .selector_or_immediate = selector_or_immediate,
        .operand_kind = if (opcode == 17) .immediate else .gpr_selector,
        .raw_word = word,
    } };
}

/// Resolve the mnemonic and the 99 enumerated forms. `gpr_payload` is
/// required for every non-control instruction; its bits are not part of the
/// 32-bit instruction word.
pub fn classify(instruction: Instruction, gpr_payload: ?u64) ?Classification {
    if (instruction.operand_kind == .immediate) return switch (instruction.operation) {
        .set => .{ .mnemonic = .set, .form = .activate_zero_state },
        .clr => .{ .mnemonic = .clr, .form = .clear_release_state },
        else => null,
    };

    const payload = gpr_payload orelse return null;
    const vector_mode = ((payload >> 63) & 1) != 0;
    if (isArithmetic(instruction.operation)) {
        const skip_mask: u3 = (@as(u3, @intFromBool(bit(payload, 29))) << 2) |
            (@as(u3, @intFromBool(bit(payload, 28))) << 1) |
            @as(u3, @intFromBool(bit(payload, 27)));
        return classifyArithmetic(instruction.operation, vector_mode, skip_mask);
    }
    return switch (instruction.operation) {
        .ldx => .{ .mnemonic = .ldx, .form = if (bit(payload, 62)) .ldx_multiple_register_transfer else .ldx_single_64_byte_register },
        .ldy => .{ .mnemonic = .ldy, .form = if (bit(payload, 62)) .ldy_multiple_register_transfer else .ldy_single_64_byte_register },
        .stx => .{ .mnemonic = .stx, .form = if (bit(payload, 62)) .stx_multiple_128_byte_pair else .stx_single_64_byte_register },
        .sty => .{ .mnemonic = .sty, .form = if (bit(payload, 62)) .sty_multiple_128_byte_pair else .sty_single_64_byte_register },
        .ldz => .{ .mnemonic = .ldz, .form = if (bit(payload, 62)) .ldz_multiple_128_byte_pair else .ldz_single_64_byte_register },
        .stz => .{ .mnemonic = .stz, .form = if (bit(payload, 62)) .stz_multiple_128_byte_pair else .stz_single_64_byte_register },
        .ldzi => .{ .mnemonic = .ldzi, .form = if (bit(payload, 56)) .ldzi_interleaved_right_half else .ldzi_interleaved_left_half },
        .stzi => .{ .mnemonic = .stzi, .form = if (bit(payload, 56)) .stzi_interleaved_right_half else .stzi_interleaved_left_half },
        .fma64, .fms64, .fma32, .fms32, .mac16, .fma16, .fms16 => unreachable,
        .vecint => .{ .mnemonic = .vecint, .form = if (bit(payload, 53)) .vecint_indexed_load else .vecint_vector_alu },
        .vecfp => .{ .mnemonic = .vecfp, .form = if (bit(payload, 53)) .vecfp_indexed_load else .vecfp_vector_alu },
        .matint => .{ .mnemonic = .matint, .form = if (bit(payload, 53)) .matint_indexed_load else .matint_matrix_alu },
        .matfp => .{ .mnemonic = .matfp, .form = if (bit(payload, 53)) .matfp_indexed_load else .matfp_matrix_alu },
        .extract_h_or_x => classifyExtractH(payload),
        .extract_v_or_y => classifyExtractV(payload),
        .genlut => .{ .mnemonic = .genlut, .form = if (((payload >> 53) & 0xf) <= 6) .genlut_generate_index_data else .genlut_indexed_lookup_load },
        .set, .clr => null,
    };
}

fn isArithmetic(operation: Operation) bool {
    return switch (operation) {
        .fma64, .fms64, .fma32, .fms32, .mac16, .fma16, .fms16 => true,
        else => false,
    };
}

fn classifyArithmetic(operation: Operation, vector_mode: bool, skip_mask: u3) Classification {
    const mnemonic: Mnemonic = switch (operation) {
        .fma64 => .fma64,
        .fms64 => .fms64,
        .fma32 => .fma32,
        .fms32 => .fms32,
        .mac16 => .mac16,
        .fma16 => .fma16,
        .fms16 => .fms16,
        else => unreachable,
    };
    const form: Form = switch (operation) {
        .fma64 => arithmeticForm(.{ .matrix = .fma64_matrix_outer_product, .vector = .fma64_vector_pointwise, .skip = .{ .fma64_product_only, .fma64_x_plus_z, .fma64_x_only, .fma64_y_plus_z, .fma64_y_only, .fma64_z_only, .fma64_zero } }, vector_mode, skip_mask),
        .fms64 => arithmeticForm(.{ .matrix = .fms64_matrix_outer_product, .vector = .fms64_vector_pointwise, .skip = .{ .fms64_product_only, .fms64_x_plus_z, .fms64_x_only, .fms64_y_plus_z, .fms64_y_only, .fms64_z_only, .fms64_zero } }, vector_mode, skip_mask),
        .fma32 => arithmeticForm(.{ .matrix = .fma32_matrix_outer_product, .vector = .fma32_vector_pointwise, .skip = .{ .fma32_product_only, .fma32_x_plus_z, .fma32_x_only, .fma32_y_plus_z, .fma32_y_only, .fma32_z_only, .fma32_zero } }, vector_mode, skip_mask),
        .fms32 => arithmeticForm(.{ .matrix = .fms32_matrix_outer_product, .vector = .fms32_vector_pointwise, .skip = .{ .fms32_product_only, .fms32_x_plus_z, .fms32_x_only, .fms32_y_plus_z, .fms32_y_only, .fms32_z_only, .fms32_zero } }, vector_mode, skip_mask),
        .mac16 => arithmeticForm(.{ .matrix = .mac16_matrix_integer_outer_product, .vector = .mac16_vector_integer_pointwise, .skip = .{ .mac16_product_only, .mac16_x_plus_z, .mac16_x_only, .mac16_y_plus_z, .mac16_y_only, .mac16_z_only, .mac16_zero } }, vector_mode, skip_mask),
        .fma16 => arithmeticForm(.{ .matrix = .fma16_matrix_outer_product, .vector = .fma16_vector_pointwise, .skip = .{ .fma16_product_only, .fma16_x_plus_z, .fma16_x_only, .fma16_y_plus_z, .fma16_y_only, .fma16_z_only, .fma16_zero } }, vector_mode, skip_mask),
        .fms16 => arithmeticForm(.{ .matrix = .fms16_matrix_outer_product, .vector = .fms16_vector_pointwise, .skip = .{ .fms16_product_only, .fms16_x_plus_z, .fms16_x_only, .fms16_y_plus_z, .fms16_y_only, .fms16_z_only, .fms16_zero } }, vector_mode, skip_mask),
        else => unreachable,
    };
    return .{ .mnemonic = mnemonic, .form = form };
}

const ArithmeticForms = struct { matrix: Form, vector: Form, skip: [7]Form };

fn arithmeticForm(forms: ArithmeticForms, vector_mode: bool, skip_mask: u3) Form {
    if (skip_mask == 0) return if (vector_mode) forms.vector else forms.matrix;
    return forms.skip[@as(usize, skip_mask - 1)];
}

fn classifyExtractH(payload: u64) Classification {
    if (((payload >> 26) & 0b11) == 0b10) return .{ .mnemonic = .extrx, .form = .extrx_copy_y_register_to_x };
    if (!bit(payload, 26)) return .{ .mnemonic = .extrh, .form = .extrh_z_row_copy_to_x };
    return .{
        .mnemonic = .extrh,
        .form = if (bit(payload, 10)) .extrh_z_row_convert_to_y else .extrh_z_row_convert_to_x,
    };
}

fn classifyExtractV(payload: u64) Classification {
    if (((payload >> 26) & 0b11) == 0b10) return .{ .mnemonic = .extry, .form = .extry_copy_x_register_to_y };
    if (!bit(payload, 26)) return .{ .mnemonic = .extrv, .form = .extrv_z_column_copy_to_y };
    return .{
        .mnemonic = .extrv,
        .form = if (bit(payload, 10)) .extrv_z_column_convert_to_y else .extrv_z_column_convert_to_x,
    };
}

fn bit(value: u64, index: u6) bool {
    return ((value >> index) & 1) != 0;
}

fn operationForOpcode(opcode: u5, selector: u5) ?Operation {
    return switch (opcode) {
        0 => .ldx,
        1 => .ldy,
        2 => .stx,
        3 => .sty,
        4 => .ldz,
        5 => .stz,
        6 => .ldzi,
        7 => .stzi,
        8 => .extract_h_or_x,
        9 => .extract_v_or_y,
        10 => .fma64,
        11 => .fms64,
        12 => .fma32,
        13 => .fms32,
        14 => .mac16,
        15 => .fma16,
        16 => .fms16,
        17 => switch (selector) {
            0 => .set,
            1 => .clr,
            else => null,
        },
        18 => .vecint,
        19 => .vecfp,
        20 => .matint,
        21 => .matfp,
        22 => .genlut,
        else => null,
    };
}

/// Assemble the observed instruction word. This only constructs the word;
/// it does not execute or validate the operation-specific GPR payload.
pub fn encodeWord(opcode: u5, selector_or_immediate: u5) u32 {
    return instruction_value + (@as(u32, opcode) << 5) + selector_or_immediate;
}

test "decoder recognizes opcode families and leaves opcode 8/9 overloaded" {
    const word = encodeWord(10, 3);
    const decoded = decode(word);
    try std.testing.expect(decoded == .instruction);
    try std.testing.expectEqual(Operation.fma64, decoded.instruction.operation);
    try std.testing.expectEqual(@as(u5, 10), decoded.instruction.opcode);
    try std.testing.expectEqual(@as(u5, 3), decoded.instruction.selector_or_immediate);
    try std.testing.expect(classify(decoded.instruction, null) == null);

    const extract = decode(encodeWord(8, 4));
    try std.testing.expectEqual(Operation.extract_h_or_x, extract.instruction.operation);
    const classified = classify(extract.instruction, 0) orelse unreachable;
    try std.testing.expectEqual(Mnemonic.extrh, classified.mnemonic);
}

test "AMX overloaded extracts use GPR payload discriminators" {
    const opcode8 = decode(encodeWord(8, 3)).instruction;
    const opcode9 = decode(encodeWord(9, 4)).instruction;
    const extrx = classify(opcode8, @as(u64, 0b10) << 26).?;
    const extrh = classify(opcode8, (@as(u64, 1) << 26) | (@as(u64, 1) << 10)).?;
    const extry = classify(opcode9, @as(u64, 0b10) << 26).?;
    const extrv = classify(opcode9, @as(u64, 1) << 26).?;
    try std.testing.expectEqual(Mnemonic.extrx, extrx.mnemonic);
    try std.testing.expectEqual(Form.extrx_copy_y_register_to_x, extrx.form);
    try std.testing.expectEqual(Mnemonic.extrh, extrh.mnemonic);
    try std.testing.expectEqual(Form.extrh_z_row_convert_to_y, extrh.form);
    try std.testing.expectEqual(Mnemonic.extry, extry.mnemonic);
    try std.testing.expectEqual(Mnemonic.extrv, extrv.mnemonic);
}

test "all form selectors classify vector matrix loads and control operations" {
    const fma32 = decode(encodeWord(12, 5)).instruction;
    try std.testing.expectEqual(Form.fma32_matrix_outer_product, classify(fma32, 0).?.form);
    try std.testing.expectEqual(Form.fma32_vector_pointwise, classify(fma32, @as(u64, 1) << 63).?.form);

    const ldx = decode(encodeWord(0, 0)).instruction;
    try std.testing.expectEqual(Form.ldx_single_64_byte_register, classify(ldx, 0).?.form);
    try std.testing.expectEqual(Form.ldx_multiple_register_transfer, classify(ldx, @as(u64, 1) << 62).?.form);

    const vecint = decode(encodeWord(18, 2)).instruction;
    try std.testing.expectEqual(Form.vecint_vector_alu, classify(vecint, 0).?.form);
    try std.testing.expectEqual(Form.vecint_indexed_load, classify(vecint, @as(u64, 1) << 53).?.form);

    const set = decode(encodeWord(17, 0)).instruction;
    const clr = decode(encodeWord(17, 1)).instruction;
    try std.testing.expectEqual(Form.activate_zero_state, classify(set, null).?.form);
    try std.testing.expectEqual(Form.clear_release_state, classify(clr, null).?.form);
    try std.testing.expect(decode(encodeWord(17, 2)) == .unclassified);
}

test "FMA and MAC16 input-disable bits classify all 49 additional forms" {
    const opcodes = [_]u5{ 10, 11, 12, 13, 14, 15, 16 };
    const skip_forms = [_][7]Form{
        .{ .fma64_product_only, .fma64_x_plus_z, .fma64_x_only, .fma64_y_plus_z, .fma64_y_only, .fma64_z_only, .fma64_zero },
        .{ .fms64_product_only, .fms64_x_plus_z, .fms64_x_only, .fms64_y_plus_z, .fms64_y_only, .fms64_z_only, .fms64_zero },
        .{ .fma32_product_only, .fma32_x_plus_z, .fma32_x_only, .fma32_y_plus_z, .fma32_y_only, .fma32_z_only, .fma32_zero },
        .{ .fms32_product_only, .fms32_x_plus_z, .fms32_x_only, .fms32_y_plus_z, .fms32_y_only, .fms32_z_only, .fms32_zero },
        .{ .mac16_product_only, .mac16_x_plus_z, .mac16_x_only, .mac16_y_plus_z, .mac16_y_only, .mac16_z_only, .mac16_zero },
        .{ .fma16_product_only, .fma16_x_plus_z, .fma16_x_only, .fma16_y_plus_z, .fma16_y_only, .fma16_z_only, .fma16_zero },
        .{ .fms16_product_only, .fms16_x_plus_z, .fms16_x_only, .fms16_y_plus_z, .fms16_y_only, .fms16_z_only, .fms16_zero },
    };
    for (opcodes, skip_forms) |opcode, forms| {
        const instruction = decode(encodeWord(opcode, 3)).instruction;
        for (forms, 1..) |expected, mask| {
            // skip_mask maps X/Y/Z to bits 29/28/27.
            const skip_payload = @as(u64, @intFromBool((mask & 4) != 0)) << 29 |
                @as(u64, @intFromBool((mask & 2) != 0)) << 28 |
                @as(u64, @intFromBool((mask & 1) != 0)) << 27;
            try std.testing.expectEqual(expected, classify(instruction, skip_payload).?.form);
        }
    }
}

test "instruction encoder and decoder keep observed mask and reject adjacent words" {
    for (0..23) |raw_opcode| {
        if (raw_opcode == 17) continue;
        const decoded = decode(encodeWord(@intCast(raw_opcode), 7));
        try std.testing.expect(decoded == .instruction);
        try std.testing.expectEqual(@as(u5, @intCast(raw_opcode)), decoded.instruction.opcode);
    }
    try std.testing.expect(decode(0xd503_201f) == .not_amx); // AArch64 NOP
    try std.testing.expect(decode(0x0020_1400) == .not_amx); // Adjacent non-matching fixed bits
    try std.testing.expect(decode(encodeWord(23, 0)) == .unclassified);
}
