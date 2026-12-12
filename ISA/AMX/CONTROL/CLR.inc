# CONTROL/CLR.inc
# Reverse-engineered Apple AMX contract. Not an Apple-published or stable ISA specification.
schema_version = 3
name = "CLR"
family = "CONTROL"
operation_class = "clear"
source_isa = "apple_silicon_amx_reverse_engineered"
target_isa = "apple_amx_experimental"
opcode = 17
instruction_word_mask = "0xfffffc00"
instruction_word_value = "0x00201000"
instruction_opcode_bits = "9:5"
instruction_opcode_value = 17
selector_bits = "4:0"
instruction_width_bits = 32
argument_width_bits = 64
documentation_status = "reverse_engineered_not_Apple_published"
runtime_execution = "not_enabled"
lowering_status = "bounded_symbolic_plan_only"
operation = "Clear AMX state; all AMX registers become uninitialized and need not be preserved across a context switch."
syntax = "AMX operation selected by opcode plus a selected GPR payload (except SET/CLR immediates)"
encodings = [
  { opcode = 17, word_mask = "0xfffffc00", word_value = "0x00201000", selector_field = "bits 4:0", operand = "immediate" },
]
operand_encoding = [
  { operation_operand = "opcode 17 immediate 1", payload_source = "none", payload_width = "none" },
]
reads = ["AMX state"]
writes = ["AMX state and register initialization state"]
implicit_reads = ["AMX enabled state"]
implicit_writes = ["AMX register file"]
flags_read = []
flags_written = []
flags_affected = "AArch64 NZCV effects are not reported for these instruction families in the reference material."
operand_fields = [
  { name = "fixed instruction bits", bits = "31:10", meaning = "Must match the observed reserved-space word value 0x201000.", condition = "all forms" },
  { name = "opcode", bits = "9:5", meaning = "Selects observed opcode 17; aliases are resolved as documented below.", condition = "all forms" },
  { name = "operation immediate", bits = "4:0", meaning = "Must be 1; opcode 17 immediate 0 selects SET, immediate 1 selects CLR, and other values remain unclassified.", condition = "all forms" },
]
mode_notes = ["The instruction word contains the family opcode and a selector; most semantics live in the selected 64-bit GPR payload.", "The encoding is in AArch64 reserved instruction space and is not an Apple-supported programming contract.", "The operation has no implementation guarantee on a different Apple CPU generation or operating-system context."]
exceptions_and_faults = ["The reference describes register state as uninitialized after CLR; behavior for repeated CLR is not asserted here."]
unsupported_cases = ["Native AMX instruction execution is not enabled by this record.", "Unclassified opcode/selector or overloaded-opcode payload combinations.", "Generation-specific modes without an identified target CPU."]
validation_sources = ["corsix/amx setclr.md", "corsix/amx aarch64.h encoding macro", "IACR 2024 AMX instruction taxonomy"]
source_confidence = "operation and payload fields are reverse-engineered; generation-specific behavior must be checked before native execution"
semantic_general = "Clear AMX state; all AMX registers become uninitialized and need not be preserved across a context switch. The CLR immediate is exactly one; it releases/invalidates coprocessor state."
forms = [
  { id = "clear_release_state", predicate = "opcode=17 and immediate=1", semantics = "Clear AMX state and mark AMX registers uninitialized.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
]
