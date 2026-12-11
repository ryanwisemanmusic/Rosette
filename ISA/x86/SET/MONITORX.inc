// SET/MONITORX.inc
// Source contract: AMD MONITORX — establish a monitored address range.

source_isa = "x86"
target_isa = "arm64_neon"
x86_table = "SET/MONITORX.inc"
x86_handler = "x86_monitorx"
neon_lowering = "arm64_cooperative_monitor"
lowering_kind = "arm64_documented_contract"

name = "MONITORX"
aliases = []
category = "monitoring"
feature = "MONITORX"
element_type = "integer"
element_size = 0

encodings = [
  { opcode = "0F 01 FA", form = "MONITORX", op_en = "ZO", feature = "MONITORX", vector_length = 0, encoding = "legacy" }
]

operand_encoding = { ZO = [] }

reads = ["rAX", "ECX", "EDX", "[rAX]"]
writes = []
flags_read = []
flags_written = []

semantic_general = """
Establishes a linear address range for MONITORX/MWAITX. The effective address
comes from rAX with DS as the default segment; segment overrides are allowed.
ECX extensions are reserved and must be zero. EDX hints are currently ignored.
The instruction performs the same segmentation and paging checks as a one-byte
read. Support is reported by CPUID.80000001H:ECX[29].
"""

exceptions = [
  "#UD if CPUID.80000001H:ECX[29] = 0",
  "#GP(0) if ECX is nonzero",
  "#SS/#GP/#PF for the corresponding one-byte memory reference checks",
  "#UD if the LOCK prefix is used"
]

handler = "x86_monitorx"
jit_lowering = "arm64_cooperative_monitor"
fallback = "zig_monitorx"

neon_register_model = "MONITORX does not modify guest registers; the implicit rAX address is validated through guest memory."
neon_flag_model = "No flags are modified."
neon_assembly = "// NEON lowering: validate one-byte guest address"
neon_notes = ["MWAITX uses a cooperative guest scheduling yield; host monitor state is not exposed to the guest."]

abi_contract = ["x86_table_shape", "neon_mirror_shape", "arm64_lowering_shape", "full_scope_preserved"]
