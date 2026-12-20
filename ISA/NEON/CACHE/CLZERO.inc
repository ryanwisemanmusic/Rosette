// CACHE/CLZERO.inc
// ARM64 mirror of the x86 CLZERO guest-visible cache-line contract.

source_isa = "arm64_neon"
target_isa = "x86"
x86_table = "CACHE/CLZERO.inc"
neon_lowering = "arm64_guest_line_zero"
lowering_kind = "arm64_documented_contract"

name = "CLZERO"
aliases = []
category = "cache_control"
feature = "clzero"
element_type = "none"
element_size = 0

encodings = [
  { opcode = "0F 01 FC", form = "CLZERO", op_en = "ZO", feature = "clzero", vector_length = 0, encoding = "legacy" }
]

operand_encoding = {
  ZO = []
}

simd_fp_exceptions = []

semantic_general = """
Mirror of the x86-visible contract: zero the guest cache line addressed by
RAX/EAX, using the line size reported by CPUID leaf 1 EBX[15:8].
"""

handler = "x86_clzero"
jit_lowering = "arm64_guest_line_zero"
fallback = "zig_clzero"

neon_register_model = """
The runtime helper computes the effective guest address, validates the whole
line as a guest write, and then clears those guest bytes.
"""

neon_flag_model = """
CLZERO does not modify flags.
"""

neon_assembly = """
// Runtime helper: zero the guest-visible line described by CPUID leaf 1.
"""

neon_notes = [
  "The lowering is a guest-memory helper; no host cache primitive is treated as the x86 instruction."
]

abi_contract = ["x86_table_shape", "neon_mirror_shape", "arm64_lowering_shape", "full_scope_preserved"]
