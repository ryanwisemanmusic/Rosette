# LOOKUP/GENLUT.inc
# Reverse-engineered Apple AMX contract. Not an Apple-published or stable ISA specification.
schema_version = 3
name = "GENLUT"
family = "LOOKUP"
operation_class = "genlut"
source_isa = "apple_silicon_amx_reverse_engineered"
target_isa = "apple_amx_experimental"
opcode = 22
instruction_word_mask = "0xfffffc00"
instruction_word_value = "0x00201000"
instruction_opcode_bits = "9:5"
instruction_opcode_value = 22
selector_bits = "4:0"
instruction_width_bits = 32
argument_width_bits = 64
documentation_status = "reverse_engineered_not_Apple_published"
runtime_execution = "not_enabled"
lowering_status = "bounded_symbolic_plan_only"
operation = "Generate index vectors or perform table-indexed loads into X, Y, or Z."
syntax = "AMX operation selected by opcode plus a selected GPR payload (except SET/CLR immediates)"
encodings = [
  { opcode = 22, word_mask = "0xfffffc00", word_value = "0x00201000", selector_field = "bits 4:0", operand = "GPR64 payload" },
]
operand_encoding = [
  { operation_operand = "bits 4:0 selects the 64-bit payload GPR", payload_source = "AArch64 GPR value at execution", payload_width = "64 bits" },
]
reads = ["selected GPR payload"]
writes = ["selected X/Y/Z destination or generated index vector"]
implicit_reads = ["AMX enabled state"]
implicit_writes = ["AMX register file"]
flags_read = []
flags_written = []
flags_affected = "AArch64 NZCV effects are not reported for these instruction families in the reference material."
operand_fields = [
  { name = "fixed instruction bits", bits = "31:10", meaning = "Must match the observed reserved-space word value 0x201000.", condition = "all forms" },
  { name = "opcode", bits = "9:5", meaning = "Selects observed opcode 22; aliases are resolved as documented below.", condition = "all forms" },
  { name = "GPR selector", bits = "4:0", meaning = "Selects the AArch64 GPR whose 64-bit value carries the operation-specific argument; it is not an inline pointer or an immediate.", condition = "all forms" },
  { name = "table register", bits = "62:60", meaning = "Selects one of eight table registers.", condition = "all forms" },
  { name = "table bank", bits = "59", meaning = "Selects Y when set; X when clear.", condition = "all forms" },
  { name = "lookup/generate mode", bits = "56:53", meaning = "Modes 0..6 generate indices; modes 7..15 perform indexed lookup with type/index widths and lane counts from the mode table.", condition = "all forms" },
  { name = "destination bank", bits = "26 and 25", meaning = "For lookup, bit26 selects Z versus X/Y and bit25 selects X versus Y when bit26=0.", condition = "lookup modes" },
  { name = "destination register", bits = "25:20", meaning = "Selects X/Y/Z destination index; field split depends on destination bank.", condition = "lookup modes" },
  { name = "source bank and byte offset", bits = "10 and 8:0", meaning = "Selects X or Y as the packed-index source and its byte offset.", condition = "lookup modes" },
]
mode_notes = ["The instruction word contains the family opcode and a selector; most semantics live in the selected 64-bit GPR payload.", "The encoding is in AArch64 reserved instruction space and is not an Apple-supported programming contract.", "The operation has no implementation guarantee on a different Apple CPU generation or operating-system context."]
exceptions_and_faults = ["Reserved opcode, selector, discriminator, or mode values remain unclassified unless a form predicate explicitly covers them."]
unsupported_cases = ["Native AMX instruction execution is not enabled by this record.", "Unclassified opcode/selector or overloaded-opcode payload combinations.", "Generation-specific modes without an identified target CPU.", "Indexed-load semantics are not executable until guest addresses, index packing, bounds, and destination bank are validated."]
validation_sources = ["corsix/amx genlut.md", "corsix/amx aarch64.h encoding macro", "IACR 2024 AMX instruction taxonomy"]
source_confidence = "operation and payload fields are reverse-engineered; generation-specific behavior must be checked before native execution"
semantic_general = "Generate index vectors or perform table-indexed loads into X, Y, or Z. The payload mode selects one of seven index-generation or nine indexed-lookup data shapes."
forms = [
  { id = "generate_index_data", predicate = "payload.bits56:53 in 0..6", semantics = "Generate an index vector in X or Y for a later indexed operation.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
  { id = "indexed_lookup_load", predicate = "payload.bits56:53 in 7..15", semantics = "Expand packed indices through the selected table and write a 64-byte result to X, Y, or Z.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
]

mode_table = [
  { mode = 0, data_type = "f32", index_type = "u4", lane_count = 16, direction = "generate" },
  { mode = 1, data_type = "f16/bf16", index_type = "u5", lane_count = 32, direction = "generate" },
  { mode = 2, data_type = "f64", index_type = "u4", lane_count = 8, direction = "generate" },
  { mode = 3, data_type = "i32", index_type = "u4", lane_count = 16, direction = "generate" },
  { mode = 4, data_type = "i16", index_type = "u5", lane_count = 32, direction = "generate" },
  { mode = 5, data_type = "u32", index_type = "u4", lane_count = 16, direction = "generate" },
  { mode = 6, data_type = "u16", index_type = "u5", lane_count = 32, direction = "generate" },
  { mode = 7, data_type = "any32", index_type = "u2", lane_count = 16, direction = "lookup" },
  { mode = 8, data_type = "any16", index_type = "u2", lane_count = 32, direction = "lookup" },
  { mode = 9, data_type = "any8", index_type = "u2", lane_count = 64, direction = "lookup" },
  { mode = 10, data_type = "any64", index_type = "u4", lane_count = 8, direction = "lookup" },
  { mode = 11, data_type = "any32", index_type = "u4", lane_count = 16, direction = "lookup" },
  { mode = 12, data_type = "any16", index_type = "u4", lane_count = 32, direction = "lookup" },
  { mode = 13, data_type = "any8", index_type = "u4", lane_count = 64, direction = "lookup" },
  { mode = 14, data_type = "any16", index_type = "u5", lane_count = 32, direction = "lookup" },
  { mode = 15, data_type = "any8", index_type = "u5", lane_count = 64, direction = "lookup" },
]
