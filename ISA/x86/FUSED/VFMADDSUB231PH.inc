// FUSED/VFMADDSUB231PH.inc
source_isa = "x86"
target_isa = "arm64_neon"
x86_table = "FUSED/VFMADDSUB231PH.inc"
x86_handler = "x86_vfmaddsub231ph"
neon_lowering = "arm64_neon_fmaddsub_ph"
lowering_kind = "arm64_documented_contract"

name = "VFMADDSUB231PH"
aliases = []
category = "fused"
feature = "AVX512-FP16"
element_type = "float"
element_size = 16

encodings = [
    { opcode = "EVEX.128.66.MAP6.W0 B6 /r", form = "VFMADDSUB231PH xmm1{k1}{z}, xmm2, xmm3/m128/m16bcst", op_en = "B", feature = "AVX512-FP16 AVX512VL", vector_length = 128, encoding = "EVEX" },
    { opcode = "EVEX.256.66.MAP6.W0 B6 /r", form = "VFMADDSUB231PH ymm1{k1}{z}, xmm2, xmm3/m256/m16bcst", op_en = "B", feature = "AVX512-FP16 AVX512VL", vector_length = 256, encoding = "EVEX" },
    { opcode = "EVEX.512.66.MAP6.W0 B6 /r", form = "VFMADDSUB231PH zmm1{k1}{z}, xmm2, xmm3/m512/m16bcst{er}", op_en = "B", feature = "AVX512-FP16", vector_length = 512, encoding = "EVEX" },
]

operand_encoding = {
  A = ["ModRM:reg (r,w)", "VEX.vvvv (r)", "ModRM:r/m (r)"],
  B = ["ModRM:reg (r,w)", "EVEX.vvvv (r)", "ModRM:r/m (r)"]
}

flags_written = []
simd_fp_exceptions = ["Invalid", "Denormal", "Overflow", "Underflow", "Precision"]

semantic_general = """
Performs a fused multiply-alternating-add/subtract operation on packed FP16 floating-point values. Multiplies the second source operand with the third source operand, alternately adds (odd elements) and subtracts (even elements) from the first source operand (destination), performs rounding, and stores the result in the destination (first source operand).
"""

handler = "x86_vfmaddsub231ph"
jit_lowering = "arm64_vfmaddsub231ph"
fallback = "zig_x86_vfmaddsub231ph"

neon_register_model = "x86 SIMD/FMA registers mapped to ARM64 V registers."
neon_flag_model = "No flags updated."
neon_assembly = "// ARM64: FMLA/FMLS/FMUL/ADD/SUB sequences"
neon_notes = ["The x86 encoding, operands, semantic text, exceptions, and notes above are intentionally preserved as the source contract."]
abi_contract = ["x86_table_shape", "neon_mirror_shape", "arm64_lowering_shape", "full_scope_preserved"]
