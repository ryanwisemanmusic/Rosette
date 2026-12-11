// SET/MWAITX.inc
// ARM64/NEON mirror generated from ISA/x86/SET/MWAITX.inc.

source_isa = "x86"
target_isa = "arm64_neon"
x86_table = "SET/MWAITX.inc"
x86_handler = "x86_mwaitx"
neon_lowering = "arm64_cooperative_wait"
lowering_kind = "arm64_documented_contract"

name = "MWAITX"
aliases = []
category = "monitoring"
feature = "MONITORX"
element_type = "integer"
element_size = 0

encodings = [
  { opcode = "0F 01 FB", form = "MWAITX", op_en = "ZO", feature = "MONITORX", vector_length = 0, encoding = "legacy" }
]

operand_encoding = { ZO = [] }

reads = ["EAX", "ECX", "EBX"]
writes = []
flags_read = []
flags_written = []

semantic_general = """
Waits on the range armed by MONITORX, with an implementation-defined optimized
state and optional timeout. EAX carries C-state hints; ECX[0] is the interrupt
break-event extension and ECX[1] enables the EBX timeout. The instruction has
the same architecturally visible register state as NOP. Support is reported by
CPUID.80000001H:ECX[29].
"""

exceptions = [
  "#UD if CPUID.80000001H:ECX[29] = 0",
  "#GP(0) if unsupported ECX extension bits are set",
  "#UD if the LOCK prefix is used"
]

handler = "x86_mwaitx"
jit_lowering = "arm64_cooperative_wait"
fallback = "zig_mwaitx"

neon_register_model = "MWAITX preserves all guest registers and flags; a guest slice yield models leaving the wait state."
neon_flag_model = "No flags are modified."
neon_assembly = "// NEON lowering: cooperative guest-thread yield"
neon_notes = ["The wait condition is rechecked by guest code after a scheduler yield."]

abi_contract = ["x86_table_shape", "neon_mirror_shape", "arm64_lowering_shape", "full_scope_preserved"]
