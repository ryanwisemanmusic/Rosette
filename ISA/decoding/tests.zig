//! Aggregated test root for the ISA/decoding family files.
//!
//! Each family file carries its own `test` blocks (13 total).  Because the
//! decoder module is consumed via `-M` deps (whose test blocks do not run
//! under `zig test -Mroot=...`), this root imports every family file directly
//! so those tests execute under `zig build check`, and forces full analysis
//! of each family's public surface with `refAllDecls`.

const std = @import("std");

// Runtime ABI handshake exports required by the runtime_abi_handshake module
// (mirrors src/x64-ASM/decoder_test_root.zig).
pub export fn rosette_debug_enabled() c_int {
    return 0;
}

pub export fn rosette_debug_log_path() [*:0]const u8 {
    return "".ptr;
}

pub export fn rosette_runtime_abi_fail_fast_enabled() c_int {
    return 0;
}

const types = @import("types.zig");
const prefix = @import("prefix.zig");
const addressing = @import("addressing.zig");
const cpu = @import("cpu.zig");
const legacy = @import("legacy.zig");
const coverage = @import("coverage.zig");
const twobyte = @import("twobyte.zig");
const vex = @import("vex.zig");
const groups = @import("groups.zig");

test "legacy MOV decodes the register form used by the Windows message loop" {
    // Win32WindowedAppContext::RunMainMessageLoop contains `mov ebx, eax`
    // (89 C3). Keep this exact ModR/M form in the shared decoder contract so
    // a production decoder regression cannot hide behind the broader MOV
    // family tests.
    const decoded = legacy.decodeLegacyInstruction(
        &[_]u8{ 0x89, 0xC3, 0x8D, 0x43, 0x01 },
        .long64,
    );
    try std.testing.expectEqual(types.Op.mov_reg32_reg32, decoded.op);
    try std.testing.expectEqual(types.RegId.bl_bx_ebx_rbx, decoded.dst_reg);
    try std.testing.expectEqual(types.RegId.al_ax_eax_rax, decoded.src_reg);
    try std.testing.expectEqual(@as(u8, 2), decoded.len);
    try std.testing.expect(decoded.is_reg_form);
}

test "prefixed short conditional branch length includes ignored REP prefix" {
    const decoded = legacy.decodeLegacyInstruction(&.{ 0xF2, 0x75, 0xEF }, .long64);
    try std.testing.expectEqual(types.Op.jcc_rel8, decoded.op);
    try std.testing.expectEqual(@as(u8, 3), decoded.len);
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -17))), decoded.addr);
}

// The two VEX prefixes are not two instruction sets. A two-byte VEX is exactly
// a three-byte VEX with R unextended, X and B unused, the 0F map and W=0 — so
// `C5 b …` and `C4 E1 (b & 0x7F) …` must decode to the same instruction, and
// any opcode only one of them knows is a latent invalid-instruction crash.
//
// It is latent because which form a compiler emits is a register-allocation
// detail: the short form cannot reach xmm8 and above, so the long form appears
// the first time a hot loop spills into a high register and not before. That is
// exactly how `vucomisd xmm8, xmm8` — Xenia's NaN check — killed a run after
// six billion instructions, while the same comparison on xmm0 had been decoding
// for the entire startup.
//
// Sweeping it is cheap and turns "wait for a crash" into a build failure.
test "the two-byte and three-byte VEX forms decode the same 0F opcodes" {
    const legacy_decode = legacy.decodeLegacyInstruction;
    var gaps: usize = 0;
    for (0..256) |opcode_index| {
        const opcode: u8 = @intCast(opcode_index);
        for ([_]u8{ 0, 1, 2, 3 }) |pp| {
            for ([_]u8{ 0, 4 }) |l| {
                // vvvv left unused (1111) so the encoding is legal for both
                // two- and three-operand forms.
                const control: u8 = (0x0F << 3) | l | pp;
                // Sweep ModRM.reg as well as the opcode. For a *group* opcode
                // — 0F 71/72/73 and friends — the instruction is selected by
                // ModRM.reg, not by the opcode byte, so a fixed ModRM tests one
                // arbitrary member of the group and silently skips the rest.
                // That is exactly how the immediate-count packed shifts stayed
                // missing from the three-byte path: with reg=0 both forms
                // agreed on rejecting a group member that does not exist, and
                // the real members were never encoded.
                for (0..8) |reg| {
                    const modrm: u8 = 0xC1 | (@as(u8, @intCast(reg)) << 3);
                    const two_byte = [_]u8{ 0xC5, 0x80 | control, opcode, modrm, 0, 0, 0, 0, 0x0F };
                    const three_byte = [_]u8{ 0xC4, 0xE1, control, opcode, modrm, 0, 0, 0, 0, 0x0F };
                    const short_form = legacy_decode(&two_byte, .long64);
                    const long_form = legacy_decode(&three_byte, .long64);
                    if (short_form.op == .invalid) continue;
                    if (long_form.op == short_form.op) continue;
                    gaps += 1;
                    std.debug.print(
                        "VEX form mismatch: opcode=0x{X:0>2} pp={d} L={d} modrm_reg={d} two_byte={s} three_byte={s}\n",
                        .{ opcode, pp, l >> 2, reg, @tagName(short_form.op), @tagName(long_form.op) },
                    );
                }
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), gaps);
}

test "three-byte VEX decodes the reported VPMAXSD instruction" {
    const bytes = [_]u8{ 0xC4, 0xE2, 0x71, 0x3D, 0xCA };
    const decoded = vex.decodeVex3(&bytes, 0);
    try std.testing.expectEqual(types.Op.vpmaxsd, decoded.op);
    try std.testing.expectEqual(@as(u8, 1), decoded.xmm_dst);
    try std.testing.expectEqual(@as(u8, 1), decoded.xmm_src); // VEX.vvvv
    try std.testing.expectEqual(@as(u8, 2), decoded.xmm_src2); // ModRM.rm
    try std.testing.expect(decoded.is_reg_form);
    try std.testing.expect(!decoded.vector_256);
    try std.testing.expectEqual(@as(u8, 5), decoded.len);

    // Exercise the dispatch route used by the processor, not only the VEX
    // helper itself.
    const dispatched = legacy.decodeLegacyInstruction(&bytes, .long64);
    try std.testing.expectEqual(types.Op.vpmaxsd, dispatched.op);
}

test "shared VEX fallback preserves memory base, SIB, and RIP-relative operands" {
    const base_bytes = [_]u8{ 0xC4, 0x62, 0x21, 0xB9, 0x81, 0xC4, 0x00, 0x00, 0x00 };
    const base = vex.decodeVex3(&base_bytes, 0);
    try std.testing.expectEqual(types.Op.vfmadd231ss, base.op);
    try std.testing.expect(!base.is_reg_form);
    try std.testing.expectEqual(@as(u64, 0xC4), base.addr);
    try std.testing.expect(base.sib_has_base);
    try std.testing.expectEqual(types.RegId.cl_cx_ecx_rcx, base.sib_base_reg);
    try std.testing.expect(!base.sib_has_index);
    try std.testing.expect(!base.rip_relative);

    // The same shared parser must retain both SIB registers and scale.
    const sib_bytes = [_]u8{ 0xC4, 0xE2, 0x21, 0xB9, 0x84, 0x8B, 0xC4, 0x00, 0x00, 0x00 };
    const sib = vex.decodeVex3(&sib_bytes, 0);
    try std.testing.expectEqual(types.Op.vfmadd231ss, sib.op);
    try std.testing.expect(sib.sib_has_base);
    try std.testing.expectEqual(types.RegId.bl_bx_ebx_rbx, sib.sib_base_reg);
    try std.testing.expect(sib.sib_has_index);
    try std.testing.expectEqual(types.RegId.cl_cx_ecx_rcx, sib.sib_index_reg);
    try std.testing.expectEqual(@as(u2, 2), sib.sib_scale);

    // ModRM 00/101 is RIP-relative (without a SIB byte), not an absolute
    // displacement and not a four-byte pseudo-SIB as the old helper treated it.
    const rip_bytes = [_]u8{ 0xC4, 0xE2, 0x21, 0xB9, 0x05, 0x34, 0x12, 0x00, 0x00 };
    const rip = vex.decodeVex3(&rip_bytes, 0);
    try std.testing.expectEqual(types.Op.vfmadd231ss, rip.op);
    try std.testing.expect(rip.rip_relative);
    try std.testing.expect(!rip.sib_has_base);
    try std.testing.expect(!rip.sib_has_index);
    try std.testing.expectEqual(@as(u64, 0x1234), rip.addr);
}

test "VEX VCVTPS2PH decodes reversed destination and source operands" {
    // The invalid-instruction boundary observed during Xbox PE startup:
    // vcvtps2ph xmm0, xmm6, 3. The instruction stores packed half results
    // through ModR/M.r/m and reads packed singles from ModR/M.reg.
    const register_bytes = [_]u8{ 0xC4, 0xE3, 0x79, 0x1D, 0xF0, 0x03 };
    const register = vex.decodeVex3(&register_bytes, 0);
    try std.testing.expectEqual(types.Op.vcvtps2ph, register.op);
    try std.testing.expectEqual(@as(u8, 0), register.xmm_dst); // ModR/M.r/m destination
    try std.testing.expectEqual(@as(u8, 6), register.xmm_src); // ModR/M.reg source
    try std.testing.expect(register.is_reg_form);
    try std.testing.expect(register.uses_imm);
    try std.testing.expectEqual(@as(u64, 3), register.imm);
    try std.testing.expect(!register.vector_256);
    try std.testing.expectEqual(@as(u8, 6), register.len);

    // VEX.256 reads eight f32 lanes from YMM and writes 128 output bits.
    const ymm_bytes = [_]u8{ 0xC4, 0xE3, 0x7D, 0x1D, 0xF0, 0x04 };
    const ymm = vex.decodeVex3(&ymm_bytes, 0);
    try std.testing.expectEqual(types.Op.vcvtps2ph, ymm.op);
    try std.testing.expect(ymm.vector_256);
    try std.testing.expectEqual(@as(u8, 0), ymm.xmm_dst);
    try std.testing.expectEqual(@as(u8, 6), ymm.xmm_src);
}

test "VEX VCVTPS2PH retains a memory destination address" {
    // vcvtps2ph qword ptr [rcx+0x20], xmm6, 3
    const bytes = [_]u8{ 0xC4, 0xE3, 0x79, 0x1D, 0x71, 0x20, 0x03 };
    const decoded = vex.decodeVex3(&bytes, 0);
    try std.testing.expectEqual(types.Op.vcvtps2ph, decoded.op);
    try std.testing.expect(!decoded.is_reg_form);
    try std.testing.expectEqual(@as(u64, 0x20), decoded.addr);
    try std.testing.expect(decoded.sib_has_base);
    try std.testing.expectEqual(types.RegId.cl_cx_ecx_rcx, decoded.sib_base_reg);
    try std.testing.expectEqual(@as(u8, 6), decoded.xmm_src);
    try std.testing.expectEqual(@as(u8, 7), decoded.len);
}

test "VEX variable dword shifts retain both source operands" {
    // VPSLLVD xmm0, xmm9, xmm0: ModR/M.reg is the destination, vvvv is the
    // first source, and ModR/M.r/m is the per-lane count vector.
    const bytes = [_]u8{ 0xC4, 0xE2, 0x31, 0x47, 0xC0 };
    const decoded = vex.decodeVex3(&bytes, 0);
    try std.testing.expectEqual(types.Op.vpsllvd, decoded.op);
    try std.testing.expectEqual(@as(u8, 0), decoded.xmm_dst);
    try std.testing.expectEqual(@as(u8, 9), decoded.xmm_src);
    try std.testing.expectEqual(@as(u8, 0), decoded.xmm_src2);
    try std.testing.expect(decoded.is_reg_form);
}

test "production VEX decoder accepts VPTEST with reserved vvvv and both widths" {
    const xmm_bytes = [_]u8{ 0xC4, 0xE2, 0x79, 0x17, 0xC9 };
    const xmm = legacy.decodeLegacyInstruction(&xmm_bytes, .long64);
    try std.testing.expectEqual(types.Op.vptest, xmm.op);
    try std.testing.expectEqual(@as(u8, 1), xmm.xmm_src);
    try std.testing.expectEqual(@as(u8, 1), xmm.xmm_src2);
    try std.testing.expect(xmm.is_reg_form);
    try std.testing.expect(!xmm.vector_256);

    const ymm_bytes = [_]u8{ 0xC4, 0xE2, 0x7D, 0x17, 0xC1 };
    const ymm = legacy.decodeLegacyInstruction(&ymm_bytes, .long64);
    try std.testing.expectEqual(types.Op.vptest, ymm.op);
    try std.testing.expect(ymm.vector_256);

    // VEX.vvvv is reserved for VPTEST and must be encoded as all ones.
    const bad_reserved = [_]u8{ 0xC4, 0xE2, 0x71, 0x17, 0xC9 };
    try std.testing.expectEqual(types.Op.invalid, legacy.decodeLegacyInstruction(&bad_reserved, .long64).op);
}

test "production VEX decoder accepts BMI1 BEXTR and separates it from BMI2 shifts" {
    // BEXTR r11, r11, rsi: no mandatory VEX.pp prefix, W=1, and the
    // control operand is carried by VEX.vvvv.
    const bytes = [_]u8{ 0xC4, 0x42, 0xC8, 0xF7, 0xDB };
    const decoded = legacy.decodeLegacyInstruction(&bytes, .long64);
    try std.testing.expectEqual(types.Op.bextr, decoded.op);
    try std.testing.expectEqual(types.OperandSize.bits64, decoded.size);
    try std.testing.expectEqual(types.RegId.r11b_r11w_r11d_r11, decoded.dst_reg);
    try std.testing.expectEqual(types.RegId.r11b_r11w_r11d_r11, decoded.src_reg);
    try std.testing.expectEqual(types.RegId.dh_si_esi_rsi, decoded.src_reg2);
    try std.testing.expectEqual(@as(u8, 5), decoded.len);
}

test "three-byte VEX decodes long-form VMOVQ XMM loads" {
    // Xenia emits this high-register form while preparing Vulkan state:
    // vmovq xmm8, qword ptr [r12+4]. The encoding has VEX.L=1, but VMOVQ
    // still writes only the low 64 bits and clears the rest of the XMM value.
    const bytes = [_]u8{ 0xC4, 0x41, 0x7A, 0x7E, 0x44, 0x24, 0x04 };
    const decoded = vex.decodeVex3(&bytes, 0);
    try std.testing.expectEqual(types.Op.vmovq_xmm_mem64, decoded.op);
    try std.testing.expectEqual(@as(u8, 8), decoded.xmm_dst);
    try std.testing.expectEqual(types.RegId.r12b_r12w_r12d_r12, decoded.sib_base_reg);
    try std.testing.expectEqual(@as(u64, 4), decoded.addr);
    try std.testing.expectEqual(@as(u8, 7), decoded.len);
    try std.testing.expect(!decoded.vector_256);

    const dispatched = legacy.decodeLegacyInstruction(&bytes, .long64);
    try std.testing.expectEqual(types.Op.vmovq_xmm_mem64, dispatched.op);
}

test "VEX packed arithmetic shifts decode in both the C5 and C4 forms" {
    // Regression: `C5 F1 E2 CC` (VPSRAD xmm1, xmm1, xmm4) raised SIGILL inside
    // Xenia's shader translator. E1/E2 were absent from *both* VEX opcode
    // tables, which is why the C5-vs-C4 symmetry test above did not catch it:
    // it proves the two paths agree, and they agreed on being wrong. Coverage
    // of a specific encoding needs a test that names the encoding.
    const two_byte = vex.decodeVex2(&[_]u8{ 0xC5, 0xF1, 0xE2, 0xCC }, 0);
    try std.testing.expectEqual(types.Op.vpsrad, two_byte.op);
    try std.testing.expectEqual(@as(u8, 1), two_byte.xmm_dst); // ModRM.reg
    try std.testing.expectEqual(@as(u8, 1), two_byte.xmm_src); // VEX.vvvv
    try std.testing.expectEqual(@as(u8, 4), two_byte.xmm_src2); // ModRM.rm = count
    try std.testing.expect(two_byte.is_reg_form);

    // Same operation through the three-byte form.
    const three_byte = vex.decodeVex3(&[_]u8{ 0xC4, 0xE1, 0x71, 0xE2, 0xCC }, 0);
    try std.testing.expectEqual(types.Op.vpsrad, three_byte.op);
    try std.testing.expectEqual(types.Op.vpsraw, vex.decodeVex2(&[_]u8{ 0xC5, 0xF1, 0xE1, 0xCC }, 0).op);
    try std.testing.expectEqual(types.Op.vpsraw, vex.decodeVex3(&[_]u8{ 0xC4, 0xE1, 0x71, 0xE1, 0xCC }, 0).op);
}

test "VEX2 VSHUFPD decodes its mandatory 66 packed-double form" {
    const decoded = vex.decodeVex2(&[_]u8{ 0xC5, 0xF9, 0xC6, 0xC8, 0x01 }, 0);
    try std.testing.expectEqual(types.Op.vshufpd, decoded.op);
    try std.testing.expectEqual(@as(u8, 1), decoded.xmm_dst);
    try std.testing.expectEqual(@as(u8, 0), decoded.xmm_src);
    try std.testing.expectEqual(@as(u8, 0), decoded.xmm_src2);
    try std.testing.expect(decoded.is_reg_form);
    try std.testing.expect(decoded.uses_imm);
    try std.testing.expectEqual(@as(u8, 5), decoded.len);

    const dispatched = legacy.decodeLegacyInstruction(&[_]u8{ 0xC5, 0xF9, 0xC6, 0xC8, 0x01 }, .long64);
    try std.testing.expectEqual(types.Op.vshufpd, dispatched.op);
}

test "VEX move-mask decodes through the production legacy dispatch" {
    // VMOVMSKPD eax, ymm0 — this is the exact instruction that stopped the
    // Xenia graphics bootstrap after Vulkan shader-module creation began.
    const bytes = [_]u8{ 0xC5, 0xFD, 0x50, 0xC0 };
    const decoded = vex.decodeVex2(&bytes, 0);
    try std.testing.expectEqual(types.Op.vmovmskpd, decoded.op);
    try std.testing.expectEqual(@as(u8, 0), decoded.xmm_src);
    try std.testing.expectEqual(types.RegId.al_ax_eax_rax, decoded.dst_reg);
    try std.testing.expect(decoded.vector_256);
    try std.testing.expect(decoded.is_reg_form);
    try std.testing.expectEqual(@as(u8, 4), decoded.len);

    const dispatched = legacy.decodeLegacyInstruction(&bytes, .long64);
    try std.testing.expectEqual(types.Op.vmovmskpd, dispatched.op);
    try std.testing.expectEqual(@as(u8, 4), dispatched.len);
}

test "VEX register half-move decodes through the production legacy dispatch" {
    // VMOVLHPS xmm1, xmm2, xmm1 — C5 E8 16 C9. The register form is a
    // three-source instruction: VEX.vvvv supplies xmm2 and ModR/M.r/m
    // supplies the second xmm1 source. It is distinct from the memory
    // VMOVHPS form that shares opcode 0x16.
    const bytes = [_]u8{ 0xC5, 0xE8, 0x16, 0xC9 };
    const decoded = vex.decodeVex2(&bytes, 0);
    try std.testing.expectEqual(types.Op.vmovlhps, decoded.op);
    try std.testing.expectEqual(@as(u8, 1), decoded.xmm_dst);
    try std.testing.expectEqual(@as(u8, 2), decoded.xmm_src);
    try std.testing.expectEqual(@as(u8, 1), decoded.xmm_src2);
    try std.testing.expect(decoded.is_reg_form);
    try std.testing.expectEqual(@as(u8, 4), decoded.len);

    const dispatched = legacy.decodeLegacyInstruction(&bytes, .long64);
    try std.testing.expectEqual(types.Op.vmovlhps, dispatched.op);
    try std.testing.expectEqual(@as(u8, 4), dispatched.len);
}

test "VEX VMOVHLPS preserves both explicit source roles" {
    // VMOVHLPS xmm0, xmm1, xmm2: low <- xmm2.high, high <- xmm1.high.
    const bytes = [_]u8{ 0xC5, 0xF0, 0x12, 0xC2 };
    const decoded = vex.decodeVex2(&bytes, 0);
    try std.testing.expectEqual(types.Op.vmovhlps, decoded.op);
    try std.testing.expectEqual(@as(u8, 0), decoded.xmm_dst);
    try std.testing.expectEqual(@as(u8, 1), decoded.xmm_src);
    try std.testing.expectEqual(@as(u8, 2), decoded.xmm_src2);
    try std.testing.expect(decoded.is_reg_form);
    try std.testing.expectEqual(types.Op.vmovhlps, legacy.decodeLegacyInstruction(&bytes, .long64).op);
}

test "VEX packed single/double conversions decode through both production forms" {
    // VCVTPD2PS xmm0, xmm0 — the exact register-form instruction that stopped
    // the latest Xenia graphics bootstrap. The F9 control byte carries the
    // mandatory 66 prefix; it is not the reverse conversion.
    const pd2ps = [_]u8{ 0xC5, 0xF9, 0x5A, 0xC0 };
    const pd2ps_decoded = vex.decodeVex2(&pd2ps, 0);
    try std.testing.expectEqual(types.Op.vcvtpd2ps, pd2ps_decoded.op);
    try std.testing.expectEqual(@as(u8, 0), pd2ps_decoded.xmm_dst);
    try std.testing.expectEqual(@as(u8, 0), pd2ps_decoded.xmm_src2);
    try std.testing.expect(pd2ps_decoded.is_reg_form);
    try std.testing.expectEqual(@as(u8, 4), pd2ps_decoded.len);
    try std.testing.expectEqual(types.Op.vcvtpd2ps, legacy.decodeLegacyInstruction(&pd2ps, .long64).op);

    // Keep the unprefixed reverse direction covered as well.
    const ps2pd = [_]u8{ 0xC5, 0xF8, 0x5A, 0xC0 };
    const ps2pd_decoded = vex.decodeVex2(&ps2pd, 0);
    try std.testing.expectEqual(types.Op.vcvtps2pd, ps2pd_decoded.op);
    try std.testing.expectEqual(types.Op.vcvtps2pd, legacy.decodeLegacyInstruction(&ps2pd, .long64).op);

    // The C4 path is the form used when register allocation selects xmm8+ or
    // when the instruction requests a 256-bit source/destination shape.
    const wide_pd2ps = [_]u8{ 0xC4, 0xE1, 0x7D, 0x5A, 0xC1 };
    const wide_decoded = vex.decodeVex3(&wide_pd2ps, 0);
    try std.testing.expectEqual(types.Op.vcvtpd2ps, wide_decoded.op);
    try std.testing.expect(wide_decoded.vector_256);
    try std.testing.expectEqual(types.Op.vcvtpd2ps, legacy.decodeLegacyInstruction(&wide_pd2ps, .long64).op);
}

test "VEX immediate shift group 4 is arithmetic, not a left shift" {
    // The immediate form was worse than missing: group 4 fell into an `else`
    // that produced the *left* logical shift, so `vpsraw $3, xmm, xmm` executed
    // as `vpsllw`. A wrong answer, silently, rather than a refused decode.
    const sraw = vex.decodeVex2(&[_]u8{ 0xC5, 0xE9, 0x71, 0xE2, 0x03 }, 0);
    try std.testing.expectEqual(types.Op.vpsraw, sraw.op);
    try std.testing.expectEqual(@as(u64, 3), sraw.imm);
    try std.testing.expect(sraw.uses_imm);

    const srad = vex.decodeVex2(&[_]u8{ 0xC5, 0xE9, 0x72, 0xE2, 0x02 }, 0);
    try std.testing.expectEqual(types.Op.vpsrad, srad.op);

    // The neighbouring groups must keep their previous meanings.
    try std.testing.expectEqual(types.Op.vpsrlw, vex.decodeVex2(&[_]u8{ 0xC5, 0xE9, 0x71, 0xD2, 0x03 }, 0).op);
    try std.testing.expectEqual(types.Op.vpsllw, vex.decodeVex2(&[_]u8{ 0xC5, 0xE9, 0x71, 0xF2, 0x03 }, 0).op);
    // There is no packed arithmetic quadword shift below AVX-512; group 4 of
    // 0x73 must stay refused rather than aliasing onto vpsllq.
    try std.testing.expectEqual(types.Op.invalid, vex.decodeVex2(&[_]u8{ 0xC5, 0xE9, 0x73, 0xE2, 0x03 }, 0).op);
}

test "VEX short-form PEXTRW decodes the 0F C5 encoding with ModRM.reg as the destination" {
    // VEX.128.66.0F.W0 C5 /r ib is RMI: ModRM.reg is the GPR written, r/m the
    // XMM read. llvm-mc: C5 79 C5 E9 01 = vpextrw r13d, xmm1, 1.
    const decoded = vex.decodeVex2(&[_]u8{ 0xC5, 0x79, 0xC5, 0xE9, 0x01 }, 0);
    try std.testing.expectEqual(types.Op.vpextrw, decoded.op);
    try std.testing.expectEqual(@as(u8, 5), decoded.len);
    try std.testing.expectEqual(@as(u8, 1), decoded.xmm_src);
    try std.testing.expectEqual(types.RegId.r13b_r13w_r13d_r13, decoded.dst_reg);
    try std.testing.expect(decoded.is_reg_form);
    try std.testing.expectEqual(@as(u64, 1), decoded.imm);

    // C5 F9 C5 C4 02 = vpextrw eax, xmm4, 2. Read the 0F3A way this wrote
    // register 4 - rsp - and retired Halo 3's RENDER thread mid campaign load.
    const render = vex.decodeVex2(&[_]u8{ 0xC5, 0xF9, 0xC5, 0xC4, 0x02 }, 0);
    try std.testing.expectEqual(types.Op.vpextrw, render.op);
    try std.testing.expectEqual(types.RegId.al_ax_eax_rax, render.dst_reg);
    try std.testing.expectEqual(@as(u8, 4), render.xmm_src);

    // The C5 form has no memory operand.
    try std.testing.expectEqual(types.Op.invalid, vex.decodeVex2(&[_]u8{ 0xC5, 0xF9, 0xC5, 0x04, 0x24, 0x02 }, 0).op);
}

test "VEX packed floating-point unpack decodes both VEX widths" {
    // C5 D8 14 C2: VUNPCKLPS xmm0, xmm4, xmm2.
    const short = vex.decodeVex2(&[_]u8{ 0xC5, 0xD8, 0x14, 0xC2 }, 0);
    try std.testing.expectEqual(types.Op.vunpcklps, short.op);
    try std.testing.expectEqual(@as(u8, 4), short.xmm_src);
    try std.testing.expectEqual(@as(u8, 2), short.xmm_src2);
    try std.testing.expectEqual(@as(u8, 4), short.len);
    try std.testing.expect(short.is_reg_form);

    // C4 E1 75 15 C2: VUNPCKHPD xmm0, xmm1, xmm2.
    const long = vex.decodeVex3(&[_]u8{ 0xC4, 0xE1, 0x75, 0x15, 0xC2 }, 0);
    try std.testing.expectEqual(types.Op.vunpckhpd, long.op);
    try std.testing.expectEqual(@as(u8, 1), long.xmm_src);
    try std.testing.expectEqual(@as(u8, 2), long.xmm_src2);
    try std.testing.expectEqual(@as(u8, 5), long.len);
    try std.testing.expect(long.is_reg_form);
}

test "VEX VPMADDWD decodes through both production forms" {
    // C5 A1 F5 DA: VPMADDWD xmm3, xmm11, xmm2. This is the exact short-form
    // instruction that stopped the Xenia graphics setup path after Vulkan
    // frame resources had been created.
    const short = [_]u8{ 0xC5, 0xA1, 0xF5, 0xDA };
    const short_decoded = vex.decodeVex2(&short, 0);
    try std.testing.expectEqual(types.Op.vpmaddwd, short_decoded.op);
    try std.testing.expectEqual(@as(u8, 3), short_decoded.xmm_dst);
    try std.testing.expectEqual(@as(u8, 11), short_decoded.xmm_src);
    try std.testing.expectEqual(@as(u8, 2), short_decoded.xmm_src2);
    try std.testing.expect(short_decoded.is_reg_form);
    try std.testing.expect(!short_decoded.vector_256);
    try std.testing.expectEqual(@as(u8, 4), short_decoded.len);
    try std.testing.expectEqual(types.Op.vpmaddwd, legacy.decodeLegacyInstruction(&short, .long64).op);

    // C4 E1 7D F5 DA: the corresponding 256-bit three-byte spelling.
    const long = [_]u8{ 0xC4, 0xE1, 0x7D, 0xF5, 0xDA };
    const long_decoded = vex.decodeVex3(&long, 0);
    try std.testing.expectEqual(types.Op.vpmaddwd, long_decoded.op);
    try std.testing.expectEqual(@as(u8, 3), long_decoded.xmm_dst);
    try std.testing.expectEqual(@as(u8, 0), long_decoded.xmm_src);
    try std.testing.expectEqual(@as(u8, 2), long_decoded.xmm_src2);
    try std.testing.expect(long_decoded.vector_256);
    try std.testing.expectEqual(@as(u8, 5), long_decoded.len);
    try std.testing.expectEqual(types.Op.vpmaddwd, legacy.decodeLegacyInstruction(&long, .long64).op);
}

test "VEX packed min/max decodes through the production three-byte path" {
    // Regression: `C4 E2 71 39 CA` (VPMINSD xmm1, xmm1, xmm2) raised SIGILL in
    // Xenia's shader translator. All eight of 0F38 38..3F had `Op` members and
    // a complete table in `decodeVexMap38` — but `decodeVex3` is what
    // `legacy.zig` calls for a C4 prefix, and it named only 0x3D. A second
    // opcode table that the production path never consults looks exactly like
    // coverage, which is why this test exercises `decodeVex3` specifically.
    const crash = vex.decodeVex3(&[_]u8{ 0xC4, 0xE2, 0x71, 0x39, 0xCA }, 0);
    try std.testing.expectEqual(types.Op.vpminsd, crash.op);
    try std.testing.expectEqual(@as(u8, 1), crash.xmm_dst); // ModRM.reg
    try std.testing.expectEqual(@as(u8, 1), crash.xmm_src); // VEX.vvvv
    try std.testing.expectEqual(@as(u8, 2), crash.xmm_src2); // ModRM.rm
    try std.testing.expect(crash.is_reg_form);

    const expected = [_]types.Op{
        .vpminsb, .vpminsd, .vpminuw, .vpminud,
        .vpmaxsb, .vpmaxsd, .vpmaxuw, .vpmaxud,
    };
    for (expected, 0..) |want, index| {
        const opcode: u8 = @intCast(0x38 + index);
        const decoded = vex.decodeVex3(&[_]u8{ 0xC4, 0xE2, 0x71, opcode, 0xCA }, 0);
        try std.testing.expectEqual(want, decoded.op);
    }
}

test "VEX 128-bit lane insertion and extraction preserve operand direction" {
    // VINSERTF128 ymm0, ymm0, xmm1, 0.
    const insert_f = vex.decodeVex3(&[_]u8{ 0xC4, 0xE3, 0x7D, 0x18, 0xC1, 0x00 }, 0);
    try std.testing.expectEqual(types.Op.vinsertf128, insert_f.op);
    try std.testing.expectEqual(@as(u8, 0), insert_f.xmm_dst);
    try std.testing.expectEqual(@as(u8, 0), insert_f.xmm_src);
    try std.testing.expectEqual(@as(u8, 1), insert_f.xmm_src2);
    try std.testing.expect(insert_f.is_reg_form);
    try std.testing.expectEqual(@as(u64, 0), insert_f.imm);
    try std.testing.expectEqual(@as(u8, 6), insert_f.len);

    // VEXTRACTF128 xmm1, ymm0, 1. The source is ModRM.reg and the
    // destination is ModRM.r/m; a generic NDS decoder would swap these.
    const extract_f = vex.decodeVex3(&[_]u8{ 0xC4, 0xE3, 0x7D, 0x19, 0xC1, 0x01 }, 0);
    try std.testing.expectEqual(types.Op.vextractf128, extract_f.op);
    try std.testing.expectEqual(@as(u8, 0), extract_f.xmm_src);
    try std.testing.expectEqual(@as(u8, 1), extract_f.xmm_dst);
    try std.testing.expect(extract_f.is_reg_form);
    try std.testing.expectEqual(@as(u64, 1), extract_f.imm);

    // VINSERTI128 uses the same lane semantics with the AVX2 opcode 38.
    const insert_i = vex.decodeVex3(&[_]u8{ 0xC4, 0xE3, 0x7D, 0x38, 0xC1, 0x01 }, 0);
    try std.testing.expectEqual(types.Op.vinserti128, insert_i.op);
    try std.testing.expectEqual(@as(u8, 0), insert_i.xmm_dst);
    try std.testing.expectEqual(@as(u8, 0), insert_i.xmm_src);
    try std.testing.expectEqual(@as(u8, 1), insert_i.xmm_src2);
    try std.testing.expectEqual(@as(u64, 1), insert_i.imm);
}

test "VEX integer lane alias, two-source permutation, and min-position decode" {
    // VEXTRACTI128 xmm1, ymm0, 1. The integer opcode is normalized to the
    // same bitwise lane executor used by VEXTRACTF128.
    const extract_i = vex.decodeVex3(&[_]u8{ 0xC4, 0xE3, 0x7D, 0x39, 0xC1, 0x01 }, 0);
    try std.testing.expectEqual(types.Op.vextractf128, extract_i.op);
    try std.testing.expectEqual(@as(u8, 0), extract_i.xmm_src);
    try std.testing.expectEqual(@as(u8, 1), extract_i.xmm_dst);
    try std.testing.expect(extract_i.is_reg_form);
    try std.testing.expectEqual(@as(u64, 1), extract_i.imm);
    try std.testing.expectEqual(@as(u8, 6), extract_i.len);

    // VPERM2F128 ymm0, ymm2, ymm1, 0x1B.
    const permute = vex.decodeVex3(&[_]u8{ 0xC4, 0xE3, 0x6D, 0x06, 0xC1, 0x1B }, 0);
    try std.testing.expectEqual(types.Op.vperm2f128, permute.op);
    try std.testing.expectEqual(@as(u8, 0), permute.xmm_dst);
    try std.testing.expectEqual(@as(u8, 2), permute.xmm_src);
    try std.testing.expectEqual(@as(u8, 1), permute.xmm_src2);
    try std.testing.expect(permute.is_reg_form);
    try std.testing.expect(permute.vector_256);
    try std.testing.expectEqual(@as(u64, 0x1B), permute.imm);
    try std.testing.expectEqual(@as(u8, 6), permute.len);

    // VPHMINPOSUW xmm0, xmm1. VEX.vvvv is reserved and must not become SRC2.
    const min_position = vex.decodeVex3(&[_]u8{ 0xC4, 0xE2, 0x79, 0x41, 0xC1 }, 0);
    try std.testing.expectEqual(types.Op.vphminposuw, min_position.op);
    try std.testing.expectEqual(@as(u8, 0), min_position.xmm_dst);
    try std.testing.expectEqual(@as(u8, 1), min_position.xmm_src);
    try std.testing.expect(min_position.is_reg_form);
    try std.testing.expect(!min_position.vector_256);
    try std.testing.expectEqual(@as(u8, 5), min_position.len);
}

test "VPSHUFLW and VPSHUFHW decode in both VEX forms" {
    // The mandatory-prefix mapping is intentionally explicit here: pp=11b is
    // F2 (low words), while pp=10b is F3 (high words). VEX.vvvv is reserved
    // and therefore encoded as 1111 in both forms.
    const low_two = [_]u8{ 0xC5, 0xFB, 0x70, 0xC1, 0x1B };
    const high_two = [_]u8{ 0xC5, 0xFA, 0x70, 0xC1, 0x1B };
    try std.testing.expectEqual(types.Op.vpshuflw, vex.decodeVex2(&low_two, 0).op);
    try std.testing.expectEqual(types.Op.vpshufhw, vex.decodeVex2(&high_two, 0).op);
    try std.testing.expectEqual(types.Op.vpshuflw, legacy.decodeLegacyInstruction(&low_two, .long64).op);
    try std.testing.expectEqual(types.Op.vpshufhw, legacy.decodeLegacyInstruction(&high_two, .long64).op);

    const low_three = [_]u8{ 0xC4, 0xE1, 0x7B, 0x70, 0xC1, 0x1B };
    const high_three = [_]u8{ 0xC4, 0xE1, 0x7A, 0x70, 0xC1, 0x1B };
    try std.testing.expectEqual(types.Op.vpshuflw, vex.decodeVex3(&low_three, 0).op);
    try std.testing.expectEqual(types.Op.vpshufhw, vex.decodeVex3(&high_three, 0).op);
    try std.testing.expectEqual(@as(u8, 1), vex.decodeVex3(&low_three, 0).xmm_src);
    try std.testing.expectEqual(@as(u64, 0x1B), vex.decodeVex3(&low_three, 0).imm);

    // Encoded vvvv != 1111 is reserved for these unary forms; accepting it
    // would turn malformed bytes into a valid instruction with a phantom
    // source register.
    try std.testing.expectEqual(types.Op.invalid, vex.decodeVex2(&[_]u8{ 0xC5, 0xF3, 0x70, 0xC1, 0x1B }, 0).op);
}

test "legacy PSHUFLW and PSHUFHW decode their mandatory prefixes and imm8" {
    const low_bytes = [_]u8{ 0xF2, 0x0F, 0x70, 0xC8, 0x00 };
    const high_bytes = [_]u8{ 0xF3, 0x0F, 0x70, 0xC8, 0x1B };
    const low = legacy.decodeLegacyInstruction(&low_bytes, .long64);
    const high = legacy.decodeLegacyInstruction(&high_bytes, .long64);

    try std.testing.expectEqual(types.Op.vpshuflw, low.op);
    try std.testing.expectEqual(types.Op.vpshufhw, high.op);
    try std.testing.expect(low.legacy_sse and high.legacy_sse);
    try std.testing.expectEqual(@as(u8, 1), low.xmm_dst);
    try std.testing.expectEqual(@as(u8, 0), low.xmm_src);
    try std.testing.expectEqual(@as(u64, 0), low.imm);
    try std.testing.expectEqual(@as(u64, 0x1B), high.imm);
    try std.testing.expectEqual(@as(u8, 5), low.len);
    try std.testing.expectEqual(@as(u8, 5), high.len);

    // The unprefixed form is MMX PSHUFW, which this XMM runtime does not
    // admit; conflicting mandatory prefixes are reserved here as well.
    try std.testing.expectEqual(types.Op.invalid, legacy.decodeLegacyInstruction(&.{ 0x0F, 0x70, 0xC8, 0x00 }, .long64).op);
    try std.testing.expectEqual(types.Op.invalid, legacy.decodeLegacyInstruction(&.{ 0x66, 0xF2, 0x0F, 0x70, 0xC8, 0x00 }, .long64).op);
    try std.testing.expectEqual(types.Op.invalid, legacy.decodeLegacyInstruction(&.{ 0xF2, 0x0F, 0x70, 0xC8 }, .long64).op);
}

test "INT 29h decodes as the Windows fast-fail boundary only in long mode" {
    const decoded = legacy.decodeLegacyInstruction(&.{ 0xCD, 0x29 }, .long64);
    try std.testing.expectEqual(types.Op.windows_fast_fail, decoded.op);
    try std.testing.expectEqual(@as(u64, 0x29), decoded.imm);
    try std.testing.expectEqual(@as(u8, 2), decoded.len);
    try std.testing.expectEqual(types.Op.invalid, legacy.decodeLegacyInstruction(&.{ 0xCD, 0x2E }, .long64).op);
    try std.testing.expectEqual(types.Op.invalid, legacy.decodeLegacyInstruction(&.{ 0xCD, 0x29 }, .protected).op);
}

test "VMASKMOV and VPALIGNR decode their distinct VEX operand roles" {
    // VEX.256.66.0F38.2C /r: VMASKMOVPS ymm0, ymm1, [rcx]. The mask is
    // VEX.vvvv, while ModRM.reg is the load destination.
    const mask_load = [_]u8{ 0xC4, 0xE2, 0x75, 0x2C, 0x01 };
    const decoded_load = vex.decodeVex3(&mask_load, 0);
    try std.testing.expectEqual(types.Op.vmaskmovps_load, decoded_load.op);
    try std.testing.expectEqual(@as(u8, 0), decoded_load.xmm_dst);
    try std.testing.expectEqual(@as(u8, 1), decoded_load.xmm_src);
    try std.testing.expect(!decoded_load.is_reg_form);
    try std.testing.expect(decoded_load.vector_256);
    try std.testing.expectEqual(@as(u8, 5), decoded_load.len);

    // VEX.256.66.0F38.2F /r: VMASKMOVPD [rcx], ymm0, ymm1. Stores reverse
    // the data/mask roles but retain the same VEX.vvvv mask encoding.
    const mask_store = [_]u8{ 0xC4, 0xE2, 0x75, 0x2F, 0x01 };
    const decoded_store = vex.decodeVex3(&mask_store, 0);
    try std.testing.expectEqual(types.Op.vmaskmovpd_store, decoded_store.op);
    try std.testing.expectEqual(@as(u8, 0), decoded_store.xmm_src);
    try std.testing.expectEqual(@as(u8, 1), decoded_store.xmm_src2);
    try std.testing.expect(!decoded_store.is_reg_form);
    try std.testing.expect(decoded_store.vector_256);
    try std.testing.expectEqual(@as(u8, 5), decoded_store.len);

    // The register form is reserved for VMASKMOV and must not be accepted as
    // a normal vector operation with an accidental register-to-register path.
    try std.testing.expectEqual(
        types.Op.invalid,
        vex.decodeVex3(&[_]u8{ 0xC4, 0xE2, 0x75, 0x2C, 0xC1 }, 0).op,
    );

    // V PALIGNR is NDS: VEX.vvvv is SRC1 and ModRM.r/m is SRC2. The known
    // AVX2 encoding is vpalignr ymm2, ymm6, ymm4, 7.
    const align_bytes = [_]u8{ 0xC4, 0xE3, 0x4D, 0x0F, 0xD4, 0x07 };
    const decoded_align = vex.decodeVex3(&align_bytes, 0);
    try std.testing.expectEqual(types.Op.vpalignr, decoded_align.op);
    try std.testing.expectEqual(@as(u8, 2), decoded_align.xmm_dst);
    try std.testing.expectEqual(@as(u8, 6), decoded_align.xmm_src);
    try std.testing.expectEqual(@as(u8, 4), decoded_align.xmm_src2);
    try std.testing.expect(decoded_align.is_reg_form);
    try std.testing.expect(decoded_align.vector_256);
    try std.testing.expectEqual(@as(u64, 7), decoded_align.imm);
    try std.testing.expectEqual(@as(u8, 6), decoded_align.len);
}

test "VPUNPCK unpack family decodes in both VEX forms with correct opcodes" {
    // The unpack family spans 66.0F 60-6D: LBW/LWD/LDQ at 60-62, HBW/HWD/HDQ
    // at 68-6A, LQDQ at 6C, HQDQ at 6D. Regression: 0x6D (VPUNPCKHQDQ) was
    // absent from both decodeVex2 and decodeVex3, so the op had an execution
    // arm it could never reach and any byte sequence it should decode fell
    // through as invalid; and the test-only decodeVexInstruction table mapped
    // 0x68/0x69 to the qword ops and 0x64-0x66 to unpack instead of the
    // packed compares, contradicting Intel SDM and the x86 .inc tables.
    const two_byte = [_]struct { bytes: [4]u8, want: types.Op }{
        .{ .bytes = .{ 0xC5, 0xF9, 0x60, 0xC1 }, .want = .vpunpcklbw },
        .{ .bytes = .{ 0xC5, 0xF9, 0x61, 0xC1 }, .want = .vpunpcklwd },
        .{ .bytes = .{ 0xC5, 0xF9, 0x68, 0xC1 }, .want = .vpunpckhbw },
        .{ .bytes = .{ 0xC5, 0xF9, 0x69, 0xC1 }, .want = .vpunpckhwd },
        .{ .bytes = .{ 0xC5, 0xF9, 0x6A, 0xC1 }, .want = .vpunpckhdq },
        .{ .bytes = .{ 0xC5, 0xF9, 0x6C, 0xC1 }, .want = .vpunpcklqdq },
        .{ .bytes = .{ 0xC5, 0xF9, 0x6D, 0xC1 }, .want = .vpunpckhqdq },
    };
    for (two_byte) |c| {
        const decoded = vex.decodeVex2(&c.bytes, 0);
        try std.testing.expectEqual(c.want, decoded.op);
        // Both sources are live: VEX.vvvv lands in xmm_src, ModRM.rm in xmm_src2.
        try std.testing.expectEqual(@as(u8, 1), decoded.xmm_src2);
    }

    const three_byte = [_]struct { bytes: [5]u8, want: types.Op }{
        .{ .bytes = .{ 0xC4, 0xE1, 0x79, 0x60, 0xC1 }, .want = .vpunpcklbw },
        .{ .bytes = .{ 0xC4, 0xE1, 0x79, 0x61, 0xC1 }, .want = .vpunpcklwd },
        .{ .bytes = .{ 0xC4, 0xE1, 0x79, 0x68, 0xC1 }, .want = .vpunpckhbw },
        .{ .bytes = .{ 0xC4, 0xE1, 0x79, 0x69, 0xC1 }, .want = .vpunpckhwd },
        .{ .bytes = .{ 0xC4, 0xE1, 0x79, 0x6A, 0xC1 }, .want = .vpunpckhdq },
        .{ .bytes = .{ 0xC4, 0xE1, 0x79, 0x6C, 0xC1 }, .want = .vpunpcklqdq },
        .{ .bytes = .{ 0xC4, 0xE1, 0x79, 0x6D, 0xC1 }, .want = .vpunpckhqdq },
    };
    for (three_byte) |c| {
        const decoded = vex.decodeVex3(&c.bytes, 0);
        try std.testing.expectEqual(c.want, decoded.op);
        try std.testing.expectEqual(@as(u8, 1), decoded.xmm_src2);
    }

    // 0x64-0x66 are the packed signed compares, not unpack ops.
    try std.testing.expectEqual(types.Op.vpcmpgtb, vex.decodeVex2(&[_]u8{ 0xC5, 0xF9, 0x64, 0xC1 }, 0).op);
    try std.testing.expectEqual(types.Op.vpcmpgtw, vex.decodeVex2(&[_]u8{ 0xC5, 0xF9, 0x65, 0xC1 }, 0).op);
    try std.testing.expectEqual(types.Op.vpcmpgtd, vex.decodeVex2(&[_]u8{ 0xC5, 0xF9, 0x66, 0xC1 }, 0).op);
}

test "VEX packed narrowing family decodes in the two-byte form" {
    const cases = [_]struct { opcode: u8, want: types.Op }{
        .{ .opcode = 0x63, .want = .vpacksswb },
        .{ .opcode = 0x67, .want = .vpackuswb },
        .{ .opcode = 0x6B, .want = .vpackssdw },
    };
    for (cases) |case| {
        const bytes = [_]u8{ 0xC5, 0xF9, case.opcode, 0xC1 };
        const decoded = vex.decodeVex2(&bytes, 0);
        try std.testing.expectEqual(case.want, decoded.op);
        try std.testing.expectEqual(@as(u8, 0), decoded.xmm_dst);
        try std.testing.expectEqual(@as(u8, 0), decoded.xmm_src);
        try std.testing.expectEqual(@as(u8, 1), decoded.xmm_src2);
        try std.testing.expect(decoded.is_reg_form);
        try std.testing.expectEqual(@as(u8, 4), decoded.len);
    }
}

test "VEX operand roles cover arithmetic moves and scalar lane forms" {
    // VPSUBD xmm3, xmm2, xmm1: VEX.vvvv is SRC1 and ModR/M.r/m is SRC2.
    const sub = vex.decodeVex2(&[_]u8{ 0xC5, 0xE9, 0xFA, 0xD9 }, 0);
    try std.testing.expectEqual(types.Op.vpsubd, sub.op);
    try std.testing.expectEqual(@as(u8, 3), sub.xmm_dst);
    try std.testing.expectEqual(@as(u8, 2), sub.xmm_src);
    try std.testing.expectEqual(@as(u8, 1), sub.xmm_src2);

    // VMOVDQA xmm2, xmm3 in the register-form store encoding. The ModR/M
    // direction is opposite the load form: ModR/M.reg is the source and
    // ModR/M.r/m is the destination.
    const store = vex.decodeVex2(&[_]u8{ 0xC5, 0xF9, 0x7F, 0xDA }, 0);
    try std.testing.expectEqual(types.Op.vmovdqa_xmm_xmm, store.op);
    try std.testing.expectEqual(@as(u8, 2), store.xmm_dst);
    try std.testing.expectEqual(@as(u8, 3), store.xmm_src);

    // VROUNDPS xmm0, xmm1, 0: unary VEX form, with VEX.vvvv reserved.
    const round = vex.decodeVex3(&[_]u8{ 0xC4, 0xE3, 0x79, 0x08, 0xC1, 0x00 }, 0);
    try std.testing.expectEqual(types.Op.vroundps, round.op);
    try std.testing.expectEqual(@as(u8, 0), round.xmm_dst);
    try std.testing.expectEqual(@as(u8, 1), round.xmm_src);
    try std.testing.expect(round.uses_imm);

    // VPINSRB xmm1, xmm2, eax, 5: the scalar source is a GPR, not xmm0.
    const insert = vex.decodeVex3(&[_]u8{ 0xC4, 0xE3, 0x69, 0x20, 0xC8, 0x05 }, 0);
    try std.testing.expectEqual(types.Op.vpinsrb_xmm_xmm_reg32, insert.op);
    try std.testing.expectEqual(@as(u8, 1), insert.xmm_dst);
    try std.testing.expectEqual(@as(u8, 2), insert.xmm_src);
    try std.testing.expectEqual(types.RegId.al_ax_eax_rax, insert.src_reg);
    try std.testing.expect(insert.is_reg_form);

    // VPEXTRD ecx, xmm0, 2: the vector source is ModR/M.reg and the GPR
    // destination is ModR/M.r/m.
    const extract = vex.decodeVex3(&[_]u8{ 0xC4, 0xE3, 0x79, 0x16, 0xC1, 0x02 }, 0);
    try std.testing.expectEqual(types.Op.vpextrd, extract.op);
    try std.testing.expectEqual(@as(u8, 0), extract.xmm_src);
    try std.testing.expectEqual(types.RegId.cl_cx_ecx_rcx, extract.dst_reg);
    try std.testing.expect(extract.is_reg_form);

    // VPEXTRQ rbx, xmm0, 2: opcode 16 with VEX.W=1 selects the qword form.
    const extract_q = vex.decodeVex3(&[_]u8{ 0xC4, 0xE3, 0xF9, 0x16, 0xC3, 0x02 }, 0);
    try std.testing.expectEqual(types.Op.vpextrq, extract_q.op);
    try std.testing.expectEqual(@as(u8, 0), extract_q.xmm_src);
    try std.testing.expectEqual(types.RegId.bl_bx_ebx_rbx, extract_q.dst_reg);
    try std.testing.expectEqual(@as(u64, 2), extract_q.imm);
    try std.testing.expect(extract_q.is_reg_form);
}

test "VEX.W selects the operand width wherever x86 says it does" {
    // A W1 form decoded as its W0 sibling is the silent kind of decoder
    // defect: both are valid, so nothing faults, and only the data is wrong.
    // 0F3A 22 W1 (VPINSRQ) decoded as VPINSRD inserted a dword into lane 1
    // instead of a qword into the upper half; Xenia's deque iterator rebuild
    // turned that into the 2026-10-03 campaign-launch heap walk.
    const Case = struct { bytes: []const u8, op: types.Op, size: types.Size };
    const cases = [_]Case{
        .{ .bytes = &.{ 0xC4, 0xE1, 0x79, 0x6E, 0xC0 }, .op = .vmovd_xmm_reg32, .size = .bits32 }, // vmovd xmm0, eax
        .{ .bytes = &.{ 0xC4, 0xC1, 0xF9, 0x6E, 0xC6 }, .op = .vmovq_xmm_reg64, .size = .bits64 }, // vmovq xmm0, r14
        .{ .bytes = &.{ 0xC4, 0xE1, 0x79, 0x7E, 0xC0 }, .op = .vmovd_reg32_xmm, .size = .bits32 }, // vmovd eax, xmm0
        .{ .bytes = &.{ 0xC4, 0xE1, 0xF9, 0x7E, 0xC0 }, .op = .vmovq_reg64_xmm, .size = .bits64 }, // vmovq rax, xmm0
        .{ .bytes = &.{ 0xC4, 0xE3, 0x79, 0x16, 0xC0, 0x01 }, .op = .vpextrd, .size = .bits32 }, // vpextrd eax, xmm0, 1
        .{ .bytes = &.{ 0xC4, 0xE3, 0xF9, 0x16, 0xC0, 0x01 }, .op = .vpextrq, .size = .bits64 }, // vpextrq rax, xmm0, 1
        .{ .bytes = &.{ 0xC4, 0xE3, 0x71, 0x22, 0xCB, 0x01 }, .op = .vpinsrd, .size = .bits32 }, // vpinsrd xmm1, xmm1, ebx, 1
        .{ .bytes = &.{ 0xC4, 0xE3, 0xF1, 0x22, 0xCB, 0x01 }, .op = .vpinsrq, .size = .bits64 }, // vpinsrq xmm1, xmm1, rbx, 1
        .{ .bytes = &.{ 0xC4, 0xE3, 0xF1, 0x22, 0x08, 0x01 }, .op = .vpinsrq, .size = .bits64 }, // vpinsrq xmm1, xmm1, [rax], 1
        .{ .bytes = &.{ 0xC4, 0xE1, 0x7A, 0x2A, 0xC0 }, .op = .vcvtsi2ss_xmm_reg, .size = .bits32 }, // vcvtsi2ss xmm0, xmm0, eax
        .{ .bytes = &.{ 0xC4, 0xE1, 0xFA, 0x2A, 0xC0 }, .op = .vcvtsi2ss_xmm_reg, .size = .bits64 }, // vcvtsi2ss xmm0, xmm0, rax
        .{ .bytes = &.{ 0xC4, 0xE1, 0x7B, 0x2A, 0xC0 }, .op = .vcvtsi2sd_xmm_reg, .size = .bits32 }, // vcvtsi2sd xmm0, xmm0, eax
        .{ .bytes = &.{ 0xC4, 0xE1, 0xFB, 0x2A, 0xC0 }, .op = .vcvtsi2sd_xmm_reg, .size = .bits64 }, // vcvtsi2sd xmm0, xmm0, rax
        .{ .bytes = &.{ 0xC4, 0xE1, 0x7A, 0x2C, 0xC0 }, .op = .vcvttss2si, .size = .bits32 }, // vcvttss2si eax, xmm0
        .{ .bytes = &.{ 0xC4, 0xE1, 0xFA, 0x2C, 0xC0 }, .op = .vcvttss2si, .size = .bits64 }, // vcvttss2si rax, xmm0
        .{ .bytes = &.{ 0xC4, 0xE1, 0xFB, 0x2C, 0xC0 }, .op = .vcvttsd2si, .size = .bits64 }, // vcvttsd2si rax, xmm0
        .{ .bytes = &.{ 0xC4, 0xE1, 0xFA, 0x2D, 0xC0 }, .op = .vcvtss2si, .size = .bits64 }, // vcvtss2si rax, xmm0
        .{ .bytes = &.{ 0xC4, 0xE1, 0xFB, 0x2D, 0xC0 }, .op = .vcvtsd2si, .size = .bits64 }, // vcvtsd2si rax, xmm0
        .{ .bytes = &.{ 0xC4, 0xE2, 0x60, 0xF2, 0xC1 }, .op = .andn, .size = .bits32 }, // andn eax, ebx, ecx
        .{ .bytes = &.{ 0xC4, 0xE2, 0xE0, 0xF2, 0xC1 }, .op = .andn, .size = .bits64 }, // andn rax, rbx, rcx
        .{ .bytes = &.{ 0xC4, 0xE2, 0x71, 0xF7, 0xC3 }, .op = .shlx, .size = .bits32 }, // shlx eax, ebx, ecx
        .{ .bytes = &.{ 0xC4, 0xE2, 0xF1, 0xF7, 0xC3 }, .op = .shlx, .size = .bits64 }, // shlx rax, rbx, rcx
        .{ .bytes = &.{ 0xC4, 0xE2, 0xF3, 0xF7, 0xC3 }, .op = .shrx, .size = .bits64 }, // shrx rax, rbx, rcx
        .{ .bytes = &.{ 0xC4, 0xE2, 0xF2, 0xF7, 0xC3 }, .op = .sarx, .size = .bits64 }, // sarx rax, rbx, rcx
        .{ .bytes = &.{ 0xC4, 0xE3, 0x7B, 0xF0, 0xC3, 0x03 }, .op = .rorx, .size = .bits32 }, // rorx eax, ebx, 3
        .{ .bytes = &.{ 0xC4, 0xE3, 0xFB, 0xF0, 0xC3, 0x03 }, .op = .rorx, .size = .bits64 }, // rorx rax, rbx, 3
        .{ .bytes = &.{ 0xC4, 0xE2, 0xF0, 0xF5, 0xC3 }, .op = .bzhi, .size = .bits64 }, // bzhi rax, rbx, rcx
        .{ .bytes = &.{ 0xC4, 0xE2, 0xE3, 0xF6, 0xC1 }, .op = .mulx, .size = .bits64 }, // mulx rax, rbx, rcx
        .{ .bytes = &.{ 0xC4, 0xE2, 0x78, 0xF3, 0xDF }, .op = .blsi, .size = .bits32 }, // blsi eax, edi
        .{ .bytes = &.{ 0xC4, 0xE2, 0xF8, 0xF3, 0xDF }, .op = .blsi, .size = .bits64 }, // blsi rax, rdi
        // ModRM reg selects the operation: /1 blsr, /2 blsmsk, /3 blsi (Intel SDM).
        .{ .bytes = &.{ 0xC4, 0xE2, 0x78, 0xF3, 0xD7 }, .op = .blsmsk, .size = .bits32 }, // blsmsk eax, edi
        .{ .bytes = &.{ 0xC4, 0xE2, 0x78, 0xF3, 0xCF }, .op = .blsr, .size = .bits32 }, // blsr eax, edi
    };
    for (cases) |case| {
        const decoded = legacy.decodeLegacyInstruction(case.bytes, .long64);
        if (decoded.op != case.op or decoded.size != case.size or decoded.len != case.bytes.len) {
            std.debug.print("VEX.W: bytes={any} decoded op={s} size={s} len={d}, expected op={s} size={s} len={d}\n", .{
                case.bytes, @tagName(decoded.op), @tagName(decoded.size), decoded.len, @tagName(case.op), @tagName(case.size), case.bytes.len,
            });
            return error.TestUnexpectedResult;
        }
    }
    // 0F3A 23 and 2A are not VEX instructions; VPINSRW lives at 0F C4.
    try std.testing.expectEqual(types.Op.invalid, legacy.decodeLegacyInstruction(&.{ 0xC4, 0xE3, 0xF1, 0x23, 0xCB, 0x01 }, .long64).op);
    try std.testing.expectEqual(types.Op.invalid, legacy.decodeLegacyInstruction(&.{ 0xC4, 0xE3, 0x71, 0x2A, 0xC8, 0x01 }, .long64).op);
    try std.testing.expectEqual(types.Op.vpinsrw, legacy.decodeLegacyInstruction(&.{ 0xC5, 0xF1, 0xC4, 0xC8, 0x03 }, .long64).op);
}

test "AVX2 VPERMQ immediate decodes only its 256-bit W1 form" {
    const bytes = [_]u8{ 0xC4, 0xE3, 0xFD, 0x00, 0xC0, 0x50 };
    const decoded = legacy.decodeLegacyInstruction(&bytes, .long64);
    try std.testing.expectEqual(types.Op.vpermq, decoded.op);
    try std.testing.expect(decoded.vector_256);
    try std.testing.expect(decoded.uses_imm);
    try std.testing.expectEqual(@as(u8, 0x50), decoded.imm);
    try std.testing.expectEqual(@as(u8, 0), decoded.xmm_dst);
    try std.testing.expectEqual(@as(u8, 0), decoded.xmm_src);
    const production = vex.decodeVex3(&bytes, 0);
    try std.testing.expectEqual(types.Op.vpermq, production.op);
    try std.testing.expectEqual(@as(u8, 0x50), @as(u8, @truncate(production.imm)));
    try std.testing.expectEqual(types.Op.invalid, legacy.decodeLegacyInstruction(&.{ 0xC4, 0xE3, 0x79, 0x00, 0xC0, 0x50 }, .long64).op);
    try std.testing.expectEqual(types.Op.invalid, legacy.decodeLegacyInstruction(&.{ 0xC4, 0xE3, 0x85, 0x00, 0xC0, 0x50 }, .long64).op);
}

test "AVX2 VPBROADCASTB decodes the VEX.128 and VEX.256 forms" {
    const xmm_bytes = [_]u8{ 0xC4, 0xE2, 0x79, 0x78, 0xC1 };
    const ymm_bytes = [_]u8{ 0xC4, 0xE2, 0x7D, 0x78, 0xC1 };

    const xmm = legacy.decodeLegacyInstruction(&xmm_bytes, .long64);
    try std.testing.expectEqual(types.Op.vpbroadcastb, xmm.op);
    try std.testing.expectEqual(types.Size.bits8, xmm.size);
    try std.testing.expectEqual(@as(u8, 0), xmm.xmm_dst);
    try std.testing.expectEqual(@as(u8, 1), xmm.xmm_src);
    try std.testing.expect(!xmm.vector_256);

    const ymm = vex.decodeVex3(&ymm_bytes, 0);
    try std.testing.expectEqual(types.Op.vpbroadcastb, ymm.op);
    try std.testing.expectEqual(types.Size.bits8, ymm.size);
    try std.testing.expect(ymm.vector_256);
    try std.testing.expectEqual(@as(u8, 0), ymm.xmm_dst);
    try std.testing.expectEqual(@as(u8, 1), ymm.xmm_src);

    const memory_bytes = [_]u8{ 0xC4, 0xE2, 0x79, 0x78, 0x05, 0, 0, 0, 0 };
    const memory = legacy.decodeLegacyInstruction(&memory_bytes, .long64);
    try std.testing.expectEqual(types.Op.vpbroadcastb, memory.op);
    try std.testing.expect(!memory.is_reg_form);
    try std.testing.expectEqual(@as(u8, memory_bytes.len), memory.len);
}

/// Whether an operation's tag names a byte register operand (`_reg8`).
fn tagHasByteRegister(name: []const u8) bool {
    var parts = std.mem.splitScalar(u8, name, '_');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "reg8")) return true;
    }
    return false;
}

test "without REX a byte register operand is AH..BH, never SPL..DIL" {
    // `RegId.highByte()` is false, so a raw id 4-7 in a byte operand reads
    // SPL/BPL/SIL/DIL. Without a REX prefix x86 means AH/CH/DH/BH there, which
    // `decodeRegister` encodes as ids 0-3 with the high8 flag. Five decode
    // paths kept the raw id: F6 (libstdc++'s `testb $8, %ah` tested RSP's low
    // byte), 84, the C0/D0/D2 shifts, 0F B0/C0 and FE. Every one-byte and 0F
    // opcode, every register ModR/M and every memory form's reg field, is
    // held to the rule here.
    var checked: usize = 0;
    for ([_]bool{ false, true }) |two_byte| {
        var opcode: u16 = 0;
        while (opcode <= 0xFF) : (opcode += 1) {
            if (two_byte and (opcode == 0x38 or opcode == 0x3A)) continue;
            var modrm: u16 = 0;
            while (modrm <= 0xFF) : (modrm += 1) {
                // Register forms, plus `[rax]` for each reg field.
                if (modrm < 0xC0 and (modrm & 0xC7) != 0) continue;
                var bytes = [_]u8{0} ** 8;
                var count: usize = 0;
                if (two_byte) {
                    bytes[count] = 0x0F;
                    count += 1;
                }
                bytes[count] = @intCast(opcode);
                bytes[count + 1] = @intCast(modrm);
                // Room for any immediate.
                count += 6;
                const decoded = legacy.decodeLegacyInstruction(bytes[0..count], .long64);
                if (decoded.op == .invalid) continue;
                const name = @tagName(decoded.op);
                if (decoded.size != .bits8 and !tagHasByteRegister(name)) continue;
                checked += 1;
                // MOVZX/MOVSX write a full register from a byte source.
                const wide_destination = std.mem.startsWith(u8, name, "movzx") or std.mem.startsWith(u8, name, "movsx");
                const dst = @intFromEnum(decoded.dst_reg);
                const src = @intFromEnum(decoded.src_reg);
                const dst_misread = !wide_destination and dst >= 4 and dst <= 7 and !decoded.dst_high8;
                const src_misread = src >= 4 and src <= 7 and !decoded.src_high8;
                if (dst_misread or src_misread) {
                    std.debug.print("byte register without REX decoded as SPL..DIL: {s}{x:0>2} {x:0>2} -> {s} dst={s}{s} src={s}{s}\n", .{
                        if (two_byte) "0F " else "", opcode,                                   modrm,
                        name,                        @tagName(decoded.dst_reg),                if (decoded.dst_high8) "(high8)" else "",
                        @tagName(decoded.src_reg),   if (decoded.src_high8) "(high8)" else "",
                    });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
    // A census that admitted nothing would pass vacuously.
    try std.testing.expect(checked > 4000);

    // With any REX prefix the same codes are SPL..DIL.
    const spl = legacy.decodeLegacyInstruction(&.{ 0x40, 0xFE, 0xC4 }, .long64);
    try std.testing.expectEqual(types.Op.inc_reg8, spl.op);
    try std.testing.expectEqual(@as(u8, 4), @intFromEnum(spl.dst_reg));
    try std.testing.expect(!spl.dst_high8);
    const ah = legacy.decodeLegacyInstruction(&.{ 0xF6, 0xC4, 0x08 }, .long64);
    try std.testing.expectEqual(types.Op.test_reg8_imm8, ah.op);
    try std.testing.expectEqual(@as(u8, 0), @intFromEnum(ah.dst_reg));
    try std.testing.expect(ah.dst_high8);
}

test "fixed-width opcodes keep their width whatever the prefixes say" {
    // FE is INC/DEC r/m8 and 84 is TEST r/m8 under every prefix; 66 0F AF is
    // a 16-bit IMUL; and FF's INC/DEC carry their width in `size`, which the
    // LOCK paths size their atomics from.
    const Case = struct { bytes: []const u8, op: types.Op, size: types.Size };
    const cases = [_]Case{
        .{ .bytes = &.{ 0xFE, 0x00 }, .op = .inc_mem8, .size = .bits8 }, // incb [rax]
        .{ .bytes = &.{ 0x66, 0xFE, 0x08 }, .op = .dec_mem8, .size = .bits8 }, // 66 is ignored
        .{ .bytes = &.{ 0x48, 0xFE, 0xC1 }, .op = .inc_reg8, .size = .bits8 }, // REX.W is ignored
        .{ .bytes = &.{ 0xFE, 0xCD }, .op = .dec_reg8, .size = .bits8 }, // decb %ch
        .{ .bytes = &.{ 0xFF, 0x00 }, .op = .inc_mem32, .size = .bits32 },
        .{ .bytes = &.{ 0x66, 0xFF, 0x00 }, .op = .inc_mem16, .size = .bits16 },
        .{ .bytes = &.{ 0xF0, 0x48, 0xFF, 0x43, 0x20 }, .op = .inc_mem64, .size = .bits64 }, // lock incq [rbx+0x20]
        .{ .bytes = &.{ 0xF0, 0x48, 0xFF, 0x08 }, .op = .dec_mem64, .size = .bits64 }, // lock decq [rax]
        .{ .bytes = &.{ 0x48, 0x84, 0xC0 }, .op = .test_reg8_reg8, .size = .bits8 },
        .{ .bytes = &.{ 0x66, 0x84, 0x00 }, .op = .test_mem8_reg8, .size = .bits8 },
        .{ .bytes = &.{ 0x66, 0x0F, 0xAF, 0xD1 }, .op = .imul_reg16_reg16, .size = .bits16 }, // imul dx, cx
        .{ .bytes = &.{ 0x66, 0x44, 0x0F, 0xAF, 0x4C, 0x50, 0xFA }, .op = .imul_reg16_mem16, .size = .bits16 }, // xenia_canary.exe
        .{ .bytes = &.{ 0x0F, 0xAF, 0xD1 }, .op = .imul_reg32_reg32, .size = .bits32 },
        .{ .bytes = &.{ 0x48, 0x0F, 0xAF, 0xD1 }, .op = .imul_reg64_reg64, .size = .bits64 },
    };
    for (cases) |case| {
        const decoded = legacy.decodeLegacyInstruction(case.bytes, .long64);
        if (decoded.op != case.op or decoded.size != case.size or decoded.len != case.bytes.len) {
            std.debug.print("fixed width: bytes={any} decoded op={s} size={s} len={d}, expected op={s} size={s} len={d}\n", .{
                case.bytes, @tagName(decoded.op), @tagName(decoded.size), decoded.len, @tagName(case.op), @tagName(case.size), case.bytes.len,
            });
            return error.TestUnexpectedResult;
        }
    }
}

test "LOCK prefix survives grouped arithmetic and Xenia reference-count decoding" {
    // These are the shipped XObject::Retain/Release bytes. Losing LOCK turns
    // each reference update into a load/store race between title workers.
    const Case = struct { bytes: []const u8, op: types.Op, size: types.Size };
    const cases = [_]Case{
        .{ .bytes = &.{ 0xF0, 0xFF, 0x41, 0x18 }, .op = .inc_mem32, .size = .bits32 },
        .{ .bytes = &.{ 0xF0, 0xFF, 0x49, 0x18 }, .op = .dec_mem32, .size = .bits32 },
        .{ .bytes = &.{ 0xF0, 0xFE, 0x01 }, .op = .inc_mem8, .size = .bits8 },
        .{ .bytes = &.{ 0xF0, 0x66, 0xFF, 0x09 }, .op = .dec_mem16, .size = .bits16 },
        .{ .bytes = &.{ 0xF0, 0x48, 0xFF, 0x01 }, .op = .inc_mem64, .size = .bits64 },
        .{ .bytes = &.{ 0xF0, 0x83, 0x41, 0x18, 0x01 }, .op = .add_mem32_imm8, .size = .bits32 },
        .{ .bytes = &.{ 0xF0, 0x81, 0x69, 0x18, 0x01, 0, 0, 0 }, .op = .sub_mem32_imm32, .size = .bits32 },
        .{ .bytes = &.{ 0xF0, 0xF6, 0x19 }, .op = .neg_mem8, .size = .bits8 },
        .{ .bytes = &.{ 0xF0, 0x48, 0xF7, 0x11 }, .op = .not_mem64, .size = .bits64 },
    };
    for (cases) |case| {
        const decoded = legacy.decodeLegacyInstruction(case.bytes, .long64);
        try std.testing.expectEqual(case.op, decoded.op);
        try std.testing.expectEqual(case.size, decoded.size);
        try std.testing.expectEqual(case.bytes.len, decoded.len);
        try std.testing.expectEqual(types.RegId.cl_cx_ecx_rcx, decoded.sib_base_reg);
        try std.testing.expect(decoded.sib_has_base);
        try std.testing.expect(decoded.lock);
        // The unprefixed form must remain unprefixed.
        try std.testing.expect(!legacy.decodeLegacyInstruction(case.bytes[1..], .long64).lock);
    }
    // Preserve illegal LOCK too, so executors reject it rather than silently
    // accepting a register-only update or an indirect control transfer.
    try std.testing.expect(legacy.decodeLegacyInstruction(&.{ 0xF0, 0xFF, 0xC1 }, .long64).lock);
    try std.testing.expect(legacy.decodeLegacyInstruction(&.{ 0xF0, 0xFF, 0x11 }, .long64).lock);
}

test "every decoder family analyzes cleanly (refAllDecls)" {
    std.testing.refAllDecls(types);
    std.testing.refAllDecls(coverage);
    std.testing.refAllDecls(prefix);
    std.testing.refAllDecls(addressing);
    std.testing.refAllDecls(cpu);
    std.testing.refAllDecls(legacy);
    std.testing.refAllDecls(twobyte);
    std.testing.refAllDecls(vex);
    std.testing.refAllDecls(groups);
}

// The complete group-1 matrix, decoded from real encodings.
//
// Group 1 is `0x80`/`0x81`/`0x83` with the operation in ModRM.reg, and the
// opcode it produces used to be derived as `@intFromEnum(base) + (size -
// bits8)`. That is only correct while every family declares four contiguous
// members. `sbb` declared one. `48 83 D8 08` (`sbb rax, 8`) therefore indexed
// past its family and resolved to `add_reg64_imm32`: it decoded, it executed,
// and it added — ignoring the borrow and the carry flag — with no diagnostic
// anywhere. A run has no way to notice that.
//
// The mapping is explicit now, and this walks all eight operations across both
// immediate widths, all four operand widths and both destination kinds,
// checking the opcode by name. Deriving the expected name the same way the
// tables do would prove nothing, so the names are spelled out.
test "every group 1 encoding decodes to its own operation" {
    const Case = struct { op: u3, name: []const u8 };
    const cases = [_]Case{
        .{ .op = 0, .name = "add" }, .{ .op = 1, .name = "or" },
        .{ .op = 2, .name = "adc" }, .{ .op = 3, .name = "sbb" },
        .{ .op = 4, .name = "and" }, .{ .op = 5, .name = "sub" },
        .{ .op = 6, .name = "xor" }, .{ .op = 7, .name = "cmp" },
    };

    for (cases) |case| {
        const reg_modrm: u8 = 0xC0 | (@as(u8, case.op) << 3); // mod=11, rm=rax
        const mem_modrm: u8 = 0x40 | (@as(u8, case.op) << 3); // mod=01, rm=[rax+disp8]

        // 0x83: sign-extended imm8, register and memory, 32- and 64-bit.
        {
            const bytes = [_]u8{ 0x83, reg_modrm, 0x08 };
            const d = legacy.decodeLegacyInstruction(&bytes, .long64);
            try expectOpNamed(d.op, case.name, "reg32_imm8");
        }
        {
            const bytes = [_]u8{ 0x48, 0x83, reg_modrm, 0x08 };
            const d = legacy.decodeLegacyInstruction(&bytes, .long64);
            try expectOpNamed(d.op, case.name, "reg64_imm8");
        }
        {
            // The reported failure: `48 83 50 08 00` is `adc qword ptr
            // [rax+8], 0` and decoded as `invalid`.
            const bytes = [_]u8{ 0x48, 0x83, mem_modrm, 0x08, 0x00 };
            const d = legacy.decodeLegacyInstruction(&bytes, .long64);
            try expectOpNamed(d.op, case.name, "mem64_imm8");
            try std.testing.expectEqual(@as(u8, 5), d.len);
        }
        {
            const bytes = [_]u8{ 0x83, mem_modrm, 0x08, 0x00 };
            const d = legacy.decodeLegacyInstruction(&bytes, .long64);
            try expectOpNamed(d.op, case.name, "mem32_imm8");
        }

        // 0x80: byte operand, register and memory.
        {
            const bytes = [_]u8{ 0x80, reg_modrm, 0x08 };
            const d = legacy.decodeLegacyInstruction(&bytes, .long64);
            try expectOpNamed(d.op, case.name, "reg8_imm8");
        }
        {
            const bytes = [_]u8{ 0x80, mem_modrm, 0x08, 0x00 };
            const d = legacy.decodeLegacyInstruction(&bytes, .long64);
            try expectOpNamed(d.op, case.name, "mem8_imm8");
        }

        // 0x81: full-width immediate. The 64-bit form sign-extends imm32.
        {
            const bytes = [_]u8{ 0x81, reg_modrm, 0x39, 0x01, 0x00, 0x00 };
            const d = legacy.decodeLegacyInstruction(&bytes, .long64);
            try expectOpNamed(d.op, case.name, "reg32_imm32");
            try std.testing.expectEqual(@as(u64, 0x139), d.imm);
        }
        {
            const bytes = [_]u8{ 0x48, 0x81, reg_modrm, 0x39, 0x01, 0x00, 0x00 };
            const d = legacy.decodeLegacyInstruction(&bytes, .long64);
            try expectOpNamed(d.op, case.name, "reg64_imm32");
        }
        {
            const bytes = [_]u8{ 0x48, 0x81, mem_modrm, 0x08, 0x39, 0x01, 0x00, 0x00 };
            const d = legacy.decodeLegacyInstruction(&bytes, .long64);
            try expectOpNamed(d.op, case.name, "mem64_imm32");
        }
        {
            const bytes = [_]u8{ 0x81, mem_modrm, 0x08, 0x39, 0x01, 0x00, 0x00 };
            const d = legacy.decodeLegacyInstruction(&bytes, .long64);
            try expectOpNamed(d.op, case.name, "mem32_imm32");
        }
        {
            const bytes = [_]u8{ 0x66, 0x81, reg_modrm, 0x39, 0x01 };
            const d = legacy.decodeLegacyInstruction(&bytes, .long64);
            try expectOpNamed(d.op, case.name, "reg16_imm32");
        }
    }
}

// `sbb rax, 8`, the encoding that silently added. Kept as its own case so the
// regression is findable by the instruction rather than by the matrix.
test "sbb with a sign-extended byte immediate is a subtraction" {
    const bytes = [_]u8{ 0x48, 0x83, 0xD8, 0x08 };
    const d = legacy.decodeLegacyInstruction(&bytes, .long64);
    try std.testing.expectEqual(types.Op.sbb_reg64_imm8, d.op);
    try std.testing.expectEqual(@as(u64, 8), d.imm);
    try std.testing.expectEqual(types.Size.bits64, d.size);
    try std.testing.expectEqual(@as(u8, 4), d.len);
}

fn expectOpNamed(op: types.Op, family: []const u8, suffix: []const u8) !void {
    var expected: [64]u8 = undefined;
    const want = std.fmt.bufPrint(&expected, "{s}_{s}", .{ family, suffix }) catch unreachable;
    const actual = @tagName(op);
    if (!std.mem.eql(u8, want, actual)) {
        std.debug.print("group 1: expected {s}, decoded {s}\n", .{ want, actual });
        return error.WrongGroup1Opcode;
    }
}

// SHLD/SHRD, both count sources and both destination kinds.
//
// `48 0F A4 D0 20` — `shld rax, rdx, 32` at guest 0x744871 — decoded as
// `invalid` because the whole family was absent: no opcode, no decode, no
// execution. ModRM.reg is the *source* whose bits fill the vacated end, not a
// second destination, so a decoder that treats it like the neighbouring
// `0F A3` bit-test forms gets the operands backwards.
test "double-precision shifts decode with the fill register as the source" {
    // The reported encoding.
    {
        const bytes = [_]u8{ 0x48, 0x0F, 0xA4, 0xD0, 0x20 };
        const d = legacy.decodeLegacyInstruction(&bytes, .long64);
        try std.testing.expectEqual(types.Op.shld_reg_imm8, d.op);
        try std.testing.expectEqual(types.Size.bits64, d.size);
        try std.testing.expectEqual(@as(u64, 32), d.imm);
        try std.testing.expectEqual(@as(u8, 5), d.len);
        // rm=rax is the destination, reg=rdx is the fill source.
        try std.testing.expectEqual(types.RegId.al_ax_eax_rax, d.dst_reg);
        try std.testing.expectEqual(types.RegId.dl_dx_edx_rdx, d.src_reg);
    }

    const Case = struct { opcode: u8, imm: bool, op_reg: types.Op, op_mem: types.Op };
    const cases = [_]Case{
        .{ .opcode = 0xA4, .imm = true, .op_reg = .shld_reg_imm8, .op_mem = .shld_mem_imm8 },
        .{ .opcode = 0xA5, .imm = false, .op_reg = .shld_reg_cl, .op_mem = .shld_mem_cl },
        .{ .opcode = 0xAC, .imm = true, .op_reg = .shrd_reg_imm8, .op_mem = .shrd_mem_imm8 },
        .{ .opcode = 0xAD, .imm = false, .op_reg = .shrd_reg_cl, .op_mem = .shrd_mem_cl },
    };
    for (cases) |case| {
        // Register destination, 32- and 64-bit.
        {
            var bytes = [_]u8{ 0x0F, case.opcode, 0xD0, 0x04 };
            const d = legacy.decodeLegacyInstruction(bytes[0..if (case.imm) 4 else 3], .long64);
            try std.testing.expectEqual(case.op_reg, d.op);
            try std.testing.expectEqual(types.Size.bits32, d.size);
        }
        {
            var bytes = [_]u8{ 0x48, 0x0F, case.opcode, 0xD0, 0x04 };
            const d = legacy.decodeLegacyInstruction(bytes[0..if (case.imm) 5 else 4], .long64);
            try std.testing.expectEqual(case.op_reg, d.op);
            try std.testing.expectEqual(types.Size.bits64, d.size);
        }
        // Memory destination: mod=01 rm=rax with a byte displacement.
        {
            var bytes = [_]u8{ 0x48, 0x0F, case.opcode, 0x50, 0x08, 0x04 };
            const d = legacy.decodeLegacyInstruction(bytes[0..if (case.imm) 6 else 5], .long64);
            try std.testing.expectEqual(case.op_mem, d.op);
            try std.testing.expectEqual(types.Size.bits64, d.size);
        }
        // 16-bit operand through the 0x66 prefix.
        {
            var bytes = [_]u8{ 0x66, 0x0F, case.opcode, 0xD0, 0x04 };
            const d = legacy.decodeLegacyInstruction(bytes[0..if (case.imm) 5 else 4], .long64);
            try std.testing.expectEqual(case.op_reg, d.op);
            try std.testing.expectEqual(types.Size.bits16, d.size);
        }
    }
}

test "the VEX blend family is complete across both lane widths" {
    // VEX.128.66.0F3A.W0 0D /r ib -- vblendpd xmm1, xmm1, xmm2, 1.  This is
    // what an ordinary AVX double-precision blend compiles to; it had no
    // decoder entry while its single-precision neighbour at 0x0C did, so a
    // run that had already presented a frame stopped on it as an invalid
    // instruction.
    const blend_pd = [_]u8{ 0xC4, 0xE3, 0x71, 0x0D, 0xCA, 0x01 };
    const decoded_pd = legacy.decodeLegacyInstruction(&blend_pd, .long64);
    try std.testing.expectEqual(types.Op.vblendpd, decoded_pd.op);
    try std.testing.expectEqual(@as(u8, 1), decoded_pd.xmm_dst);
    try std.testing.expectEqual(@as(u8, 1), decoded_pd.xmm_src);
    try std.testing.expectEqual(@as(u8, 2), decoded_pd.xmm_src2);
    try std.testing.expect(decoded_pd.is_reg_form);
    try std.testing.expectEqual(@as(u64, 1), decoded_pd.imm);
    try std.testing.expectEqual(@as(u8, 6), decoded_pd.len);

    // The 256-bit form and the single-precision neighbour still decode.
    const blend_pd_256 = [_]u8{ 0xC4, 0xE3, 0x75, 0x0D, 0xCA, 0x03 };
    const decoded_256 = legacy.decodeLegacyInstruction(&blend_pd_256, .long64);
    try std.testing.expectEqual(types.Op.vblendpd, decoded_256.op);
    try std.testing.expect(decoded_256.vector_256);

    const blend_ps = [_]u8{ 0xC4, 0xE3, 0x71, 0x0C, 0xCA, 0x01 };
    try std.testing.expectEqual(
        types.Op.vblendps,
        legacy.decodeLegacyInstruction(&blend_ps, .long64).op,
    );
}

test "a ModRM r/m memory operand never reaches a register conversion" {
    // VEX.128.66.0F3A.W0 17 /r ib -- vextractps.  The memory form writes a
    // 32-bit destination in memory, so `readModRM` returns an effective
    // address in the same field the register form uses for a register id.
    // Converting that unconditionally aborted the process on an ordinary
    // instruction: `vextractps dword ptr [rax], xmm0, 1` was enough to kill a
    // run that had already presented its first frame.
    const memory_form = [_]u8{ 0xC4, 0xE3, 0x79, 0x17, 0x00, 0x01 };
    const decoded_memory = legacy.decodeLegacyInstruction(&memory_form, .long64);
    try std.testing.expectEqual(types.Op.vextractps, decoded_memory.op);
    try std.testing.expect(!decoded_memory.is_reg_form);
    try std.testing.expectEqual(@as(u64, 1), decoded_memory.imm);
    try std.testing.expectEqual(@as(u8, 6), decoded_memory.len);

    // The register form still names its GPR destination.
    const register_form = [_]u8{ 0xC4, 0xE3, 0x79, 0x17, 0xC1, 0x02 };
    const decoded_register = legacy.decodeLegacyInstruction(&register_form, .long64);
    try std.testing.expectEqual(types.Op.vextractps, decoded_register.op);
    try std.testing.expect(decoded_register.is_reg_form);
    try std.testing.expectEqual(types.RegId.cl_cx_ecx_rcx, decoded_register.dst_reg);
    try std.testing.expectEqual(@as(u64, 2), decoded_register.imm);

    // The conversion helpers themselves are total: a register-form field
    // round-trips, and an address cannot escape the register file.
    try std.testing.expectEqual(types.RegId.r15b_r15w_r15d_r15, addressing.rmRegister(15));
    try std.testing.expectEqual(types.RegId.al_ax_eax_rax, addressing.rmRegister(0x1_4000_0000));
    try std.testing.expectEqual(@as(u8, 9), addressing.rmVectorIndex(9));
    try std.testing.expect(addressing.rmVectorIndex(0xFFFF_FFFF_FFFF_FFFF) <= 15);
}

// The opcode-space census lives beside the decoder it measures, so its tests
// run wherever the decoder's do.
test {
    _ = coverage;
}
