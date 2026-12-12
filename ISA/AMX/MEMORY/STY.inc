# MEMORY/STY.inc
# Reverse-engineered Apple AMX contract. Not an Apple-published or stable ISA specification.
schema_version = 3
name = "STY"
family = "MEMORY"
operation_class = "sty"
source_isa = "apple_silicon_amx_reverse_engineered"
target_isa = "apple_amx_experimental"
opcode = 3
instruction_word_mask = "0xfffffc00"
instruction_word_value = "0x00201000"
instruction_opcode_bits = "9:5"
instruction_opcode_value = 3
selector_bits = "4:0"
instruction_width_bits = 32
argument_width_bits = 64
documentation_status = "reverse_engineered_not_Apple_published"
runtime_execution = "not_enabled"
lowering_status = "bounded_symbolic_plan_only"
operation = "Store one Y register or an adjacent pair to the selected GPR address."
syntax = "AMX operation selected by opcode plus a selected GPR payload (except SET/CLR immediates)"
encodings = [
  { opcode = 3, word_mask = "0xfffffc00", word_value = "0x00201000", selector_field = "bits 4:0", operand = "GPR64 payload" },
]
operand_encoding = [
  { operation_operand = "bits 4:0 selects the 64-bit payload GPR", payload_source = "AArch64 GPR value at execution", payload_width = "64 bits" },
]
reads = ["selected GPR payload"]
writes = ["host memory"]
implicit_reads = ["AMX enabled state"]
implicit_writes = ["AMX register file"]
flags_read = []
flags_written = []
flags_affected = "AArch64 NZCV effects are not reported for these instruction families in the reference material."
operand_fields = [
  { name = "fixed instruction bits", bits = "31:10", meaning = "Must match the observed reserved-space word value 0x201000.", condition = "all forms" },
  { name = "opcode", bits = "9:5", meaning = "Selects observed opcode 3; aliases are resolved as documented below.", condition = "all forms" },
  { name = "GPR selector", bits = "4:0", meaning = "Selects the AArch64 GPR whose 64-bit value carries the operation-specific argument; it is not an inline pointer or an immediate.", condition = "all forms" },
  { name = "store count", bits = "62", meaning = "0 stores one 64-byte register; 1 stores an adjacent 128-byte pair.", condition = "all forms" },
  { name = "Y register index", bits = "58:56", meaning = "Selects the starting Y register for the transfer.", condition = "all forms" },
  { name = "effective address", bits = "55:0", meaning = "Low 56 bits of the selected GPR payload are the host address.", condition = "all forms" },
  { name = "reserved/ignored", bits = "63 and 61:59", meaning = "Ignored by the documented store forms.", condition = "all forms" },
]
mode_notes = ["The instruction word contains the family opcode and a selector; most semantics live in the selected 64-bit GPR payload.", "The encoding is in AArch64 reserved instruction space and is not an Apple-supported programming contract.", "The operation has no implementation guarantee on a different Apple CPU generation or operating-system context.", "Single 64-byte transfers may be unaligned; 128-byte pair transfers require 128-byte alignment."]
exceptions_and_faults = ["Invalid or inaccessible selected-GPR address faults during the transfer.", "Pair/multiple transfer alignment requirements are operation and generation specific."]
unsupported_cases = ["Native AMX instruction execution is not enabled by this record.", "Unclassified opcode/selector or overloaded-opcode payload combinations.", "Generation-specific modes without an identified target CPU."]
validation_sources = ["corsix/amx ldst.md", "corsix/amx aarch64.h encoding macro", "IACR 2024 AMX instruction taxonomy"]
source_confidence = "operation and payload fields are reverse-engineered; generation-specific behavior must be checked before native execution"
semantic_general = "Store one Y register or an adjacent pair to the selected GPR address. The payload contains a low-56-bit address and operation-specific index/count fields."
forms = [
  { id = "single_64_byte_register", predicate = "payload.bit62=0", semantics = "Copy Y[index] to 64 bytes of memory.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
  { id = "multiple_128_byte_pair", predicate = "payload.bit62=1", semantics = "Store two adjacent Y registers to 128-byte-aligned memory.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
]
