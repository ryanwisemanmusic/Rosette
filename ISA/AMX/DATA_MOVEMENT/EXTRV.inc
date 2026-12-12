# DATA_MOVEMENT/EXTRV.inc
# Reverse-engineered Apple AMX contract. Not an Apple-published or stable ISA specification.
schema_version = 3
name = "EXTRV"
family = "DATA_MOVEMENT"
operation_class = "extrv"
source_isa = "apple_silicon_amx_reverse_engineered"
target_isa = "apple_amx_experimental"
opcode = 9
instruction_word_mask = "0xfffffc00"
instruction_word_value = "0x00201000"
instruction_opcode_bits = "9:5"
instruction_opcode_value = 9
selector_bits = "4:0"
instruction_width_bits = 32
argument_width_bits = 64
documentation_status = "reverse_engineered_not_Apple_published"
runtime_execution = "not_enabled"
lowering_status = "bounded_symbolic_plan_only"
operation = "Extract a Z column into X or Y, optionally converting lane width; opcode 9 is resolved by GPR payload bits."
syntax = "AMX operation selected by opcode plus a selected GPR payload (except SET/CLR immediates)"
encodings = [
  { opcode = 9, word_mask = "0xfffffc00", word_value = "0x00201000", selector_field = "bits 4:0", operand = "GPR64 payload" },
]
operand_encoding = [
  { operation_operand = "bits 4:0 selects the 64-bit payload GPR", payload_source = "AArch64 GPR value at execution", payload_width = "64 bits" },
]
reads = ["selected GPR payload"]
writes = ["selected X, Y, or Z registers"]
implicit_reads = ["AMX enabled state"]
implicit_writes = ["AMX register file"]
flags_read = []
flags_written = []
flags_affected = "AArch64 NZCV effects are not reported for these instruction families in the reference material."
operand_fields = [
  { name = "fixed instruction bits", bits = "31:10", meaning = "Must match the observed reserved-space word value 0x201000.", condition = "all forms" },
  { name = "opcode", bits = "9:5", meaning = "Selects observed opcode 9; aliases are resolved as documented below.", condition = "all forms" },
  { name = "GPR selector", bits = "4:0", meaning = "Selects the AArch64 GPR whose 64-bit value carries the operation-specific argument; it is not an inline pointer or an immediate.", condition = "all forms" },
  { name = "overloaded operation discriminator", bits = "27:26", meaning = "For opcode 8/9, value 0b10 selects EXTRX/EXTRY. Bit26=0 selects plain EXTRH/EXTRV. Bit26=1 selects conversion form.", condition = "opcode 8 or 9" },
  { name = "destination bank", bits = "10", meaning = "For conversion form, 0 selects X and 1 selects Y; ignored for plain copy modes.", condition = "EXTRH/EXTRV conversion" },
  { name = "Z row or column", bits = "25:20", meaning = "Selects the source Z row (EXTRH) or column (EXTRV); effective bits depend on multi-vector mode.", condition = "EXTRH/EXTRV" },
  { name = "lane width mode", bits = "63 and 14:11", meaning = "Selects source and destination element widths. Conversion forms may also use shift, rounding, saturation, and signedness controls.", condition = "conversion forms" },
  { name = "lane enable mode/value", bits = "38:32", meaning = "Controls enabled destination lanes; multi-vector interpretations are generation dependent.", condition = "conversion forms" },
  { name = "destination byte offset", bits = "8:0", meaning = "Selects output byte offset in X or Y register storage.", condition = "all forms" },
]
mode_notes = ["The instruction word contains the family opcode and a selector; most semantics live in the selected 64-bit GPR payload.", "The encoding is in AArch64 reserved instruction space and is not an Apple-supported programming contract.", "The operation has no implementation guarantee on a different Apple CPU generation or operating-system context."]
exceptions_and_faults = ["Reserved opcode, selector, discriminator, or mode values remain unclassified unless a form predicate explicitly covers them."]
unsupported_cases = ["Native AMX instruction execution is not enabled by this record.", "Unclassified opcode/selector or overloaded-opcode payload combinations.", "Generation-specific modes without an identified target CPU."]
validation_sources = ["corsix/amx extr_v.md", "corsix/amx aarch64.h encoding macro", "IACR 2024 AMX instruction taxonomy"]
source_confidence = "operation and payload fields are reverse-engineered; generation-specific behavior must be checked before native execution"
semantic_general = "Extract a Z column into X or Y, optionally converting lane width; opcode 9 is resolved by GPR payload bits. Opcode 8/9 resolution requires the selected GPR payload; the 32-bit instruction word alone is ambiguous."
forms = [
  { id = "z_column_copy_to_y", predicate = "opcode=9 and payload.bit26=0", semantics = "Copy the selected Z column to Y.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
  { id = "z_column_convert_to_x", predicate = "opcode=9 and payload.bit26=1 and payload.bit10=0", semantics = "Convert/extract the selected Z column to X using the lane-width mode.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
  { id = "z_column_convert_to_y", predicate = "opcode=9 and payload.bit26=1 and payload.bit10=1", semantics = "Convert/extract the selected Z column to Y using the lane-width mode.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
]
