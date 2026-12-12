# ARITHMETIC/FMS32.inc
# Reverse-engineered Apple AMX contract. Not an Apple-published or stable ISA specification.
schema_version = 3
name = "FMS32"
family = "ARITHMETIC"
operation_class = "fms32"
source_isa = "apple_silicon_amx_reverse_engineered"
target_isa = "apple_amx_experimental"
opcode = 13
instruction_word_mask = "0xfffffc00"
instruction_word_value = "0x00201000"
instruction_opcode_bits = "9:5"
instruction_opcode_value = 13
selector_bits = "4:0"
instruction_width_bits = 32
argument_width_bits = 64
documentation_status = "reverse_engineered_not_Apple_published"
runtime_execution = "not_enabled"
lowering_status = "bounded_symbolic_plan_only"
operation = "Fused multiply-subtract of f32 values, with documented mixed-f16 input modes."
syntax = "AMX operation selected by opcode plus a selected GPR payload (except SET/CLR immediates)"
encodings = [
  { opcode = 13, word_mask = "0xfffffc00", word_value = "0x00201000", selector_field = "bits 4:0", operand = "GPR64 payload" },
]
operand_encoding = [
  { operation_operand = "bits 4:0 selects the 64-bit payload GPR", payload_source = "AArch64 GPR value at execution", payload_width = "64 bits" },
]
reads = ["selected GPR payload"]
writes = ["selected Z vector or matrix lanes"]
implicit_reads = ["AMX enabled state", "FPCR for floating-point forms"]
implicit_writes = ["AMX register file"]
flags_read = []
flags_written = []
flags_affected = "AArch64 NZCV effects are not reported for these instruction families in the reference material."
operand_fields = [
  { name = "fixed instruction bits", bits = "31:10", meaning = "Must match the observed reserved-space word value 0x201000.", condition = "all forms" },
  { name = "opcode", bits = "9:5", meaning = "Selects observed opcode 13; aliases are resolved as documented below.", condition = "all forms" },
  { name = "GPR selector", bits = "4:0", meaning = "Selects the AArch64 GPR whose 64-bit value carries the operation-specific argument; it is not an inline pointer or an immediate.", condition = "all forms" },
  { name = "layout", bits = "63", meaning = "1 selects lane-wise vector mode; 0 selects the matrix outer product.", condition = "all forms" },
  { name = "FMA16 accumulator width", bits = "62", meaning = "For FMA16/FMS16 matrix mode only: 0 uses f16 Z rows; 1 uses f32 Z with interleaved row pairs.", condition = "FMA16/FMS16 matrix" },
  { name = "FMA32 X width", bits = "61", meaning = "For FMA32/FMS32: selects f16 X on even lanes when set; otherwise input width follows the operation width.", condition = "FMA32/FMS32" },
  { name = "FMA32 Y width", bits = "60", meaning = "For FMA32/FMS32: selects f16 Y on even lanes when set; otherwise input width follows the operation width.", condition = "FMA32/FMS32" },
  { name = "X lane-enable mode/value", bits = "47:46 and 45:41", meaning = "Two-bit mode plus five-bit value; mode 0 selects all/odd/even/no lanes, mode 1 selects one lane, mode 2 selects first N (zero means all), mode 3 selects last N (zero means all).", condition = "matrix mode; X in vector mode" },
  { name = "Y lane-enable mode/value", bits = "38:37 and 36:32", meaning = "Two-bit mode plus five-bit value using the corresponding X mask rules; ignored in vector mode.", condition = "matrix mode" },
  { name = "skip X/Y/Z inputs", bits = "29, 28, 27", meaning = "Three independent input-disable bits. Their eight combinations select FMA/FMS, product, add/subtract, passthrough, or zero forms; mask encoding is recorded in forms.", condition = "all forms" },
  { name = "Z row", bits = "25:20", meaning = "Selects the destination row; high bits are ignored in matrix mode where specified.", condition = "all forms" },
  { name = "X byte offset", bits = "18:10", meaning = "Selects the byte offset into the X bank; lane-width alignment constraints apply.", condition = "all forms" },
  { name = "Y byte offset", bits = "8:0", meaning = "Selects the byte offset into the Y bank; lane-width alignment constraints apply.", condition = "all forms" },
  { name = "ignored fields", bits = "59:48, 40:39, 31:30, 26, 19, 9", meaning = "Ignored by the observed operation family; kept distinct from address, selector, and enable bits.", condition = "all forms" },
]
mode_notes = ["The instruction word contains the family opcode and a selector; most semantics live in the selected 64-bit GPR payload.", "The encoding is in AArch64 reserved instruction space and is not an Apple-supported programming contract.", "The operation has no implementation guarantee on a different Apple CPU generation or operating-system context.", "Bits 29, 28, and 27 disable X, Y, and Z independently; the 8 combinations are listed in forms.", "FPCR, NaN handling, denormals, rounding, and generation-specific mixed-width behavior require external execution-context matching."]
exceptions_and_faults = ["Unrecognized mode combinations are not assigned semantics.", "Floating-point exception flags and FPCR corner cases are not fully modeled by this schema."]
unsupported_cases = ["Native AMX instruction execution is not enabled by this record.", "Unclassified opcode/selector or overloaded-opcode payload combinations.", "Generation-specific modes without an identified target CPU.", "No claim of bit-exact parity with AMD RDNA shader floating-point behavior without matching denormal, rounding, masking, and exception controls."]
validation_sources = ["corsix/amx fms.md", "corsix/amx aarch64.h encoding macro", "IACR 2024 AMX instruction taxonomy"]
source_confidence = "operation and payload fields are reverse-engineered; generation-specific behavior must be checked before native execution"
semantic_general = "Fused multiply-subtract of f32 values, with documented mixed-f16 input modes. Vector/matrix layout and type-width flags are orthogonal to the 3-bit input-disable operation."
forms = [
  { id = "fms32_matrix_outer_product", predicate = "payload.bit63=0 and skip_mask=0", semantics = "Matrix outer-product mode: z -= x*y; independent X/Y lane enables select contributing rows and columns.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
  { id = "fms32_vector_pointwise", predicate = "payload.bit63=1 and skip_mask=0", semantics = "Vector pointwise mode: z -= x*y; the Y lane-enable fields are ignored.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
  { id = "fms32_product_only", predicate = "skip_mask=1; bit63 selects vector or matrix layout", semantics = "Select -x*y; vector/matrix layout is independently selected by bit63.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
  { id = "fms32_x_plus_z", predicate = "skip_mask=2; bit63 selects vector or matrix layout", semantics = "Select z-x; vector/matrix layout is independently selected by bit63.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
  { id = "fms32_x_only", predicate = "skip_mask=3; bit63 selects vector or matrix layout", semantics = "Select -x; vector/matrix layout is independently selected by bit63.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
  { id = "fms32_y_plus_z", predicate = "skip_mask=4; bit63 selects vector or matrix layout", semantics = "Select z-y; vector/matrix layout is independently selected by bit63.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
  { id = "fms32_y_only", predicate = "skip_mask=5; bit63 selects vector or matrix layout", semantics = "Select -y; vector/matrix layout is independently selected by bit63.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
  { id = "fms32_z_only", predicate = "skip_mask=6; bit63 selects vector or matrix layout", semantics = "Select z; vector/matrix layout is independently selected by bit63.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
  { id = "fms32_zero", predicate = "skip_mask=7; bit63 selects vector or matrix layout", semantics = "Select -0; vector/matrix layout is independently selected by bit63.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
]
