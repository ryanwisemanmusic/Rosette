# VECTOR/VECINT.inc
# Reverse-engineered Apple AMX contract. Not an Apple-published or stable ISA specification.
schema_version = 3
name = "VECINT"
family = "VECTOR"
operation_class = "vecint"
source_isa = "apple_silicon_amx_reverse_engineered"
target_isa = "apple_amx_experimental"
opcode = 18
instruction_word_mask = "0xfffffc00"
instruction_word_value = "0x00201000"
instruction_opcode_bits = "9:5"
instruction_opcode_value = 18
selector_bits = "4:0"
instruction_width_bits = 32
argument_width_bits = 64
documentation_status = "reverse_engineered_not_Apple_published"
runtime_execution = "not_enabled"
lowering_status = "bounded_symbolic_plan_only"
operation = "Integer vector ALU, indexed loads, lane masks, shuffle, broadcast, shifts, saturation, and packed-width forms."
syntax = "AMX operation selected by opcode plus a selected GPR payload (except SET/CLR immediates)"
encodings = [
  { opcode = 18, word_mask = "0xfffffc00", word_value = "0x00201000", selector_field = "bits 4:0", operand = "GPR64 payload" },
]
operand_encoding = [
  { operation_operand = "bits 4:0 selects the 64-bit payload GPR", payload_source = "AArch64 GPR value at execution", payload_width = "64 bits" },
]
reads = ["selected GPR payload"]
writes = ["selected X/Y/Z lanes or indexed destination"]
implicit_reads = ["AMX enabled state"]
implicit_writes = ["AMX register file"]
flags_read = []
flags_written = []
flags_affected = "AArch64 NZCV effects are not reported for these instruction families in the reference material."
operand_fields = [
  { name = "fixed instruction bits", bits = "31:10", meaning = "Must match the observed reserved-space word value 0x201000.", condition = "all forms" },
  { name = "opcode", bits = "9:5", meaning = "Selects observed opcode 18; aliases are resolved as documented below.", condition = "all forms" },
  { name = "GPR selector", bits = "4:0", meaning = "Selects the AArch64 GPR whose 64-bit value carries the operation-specific argument; it is not an inline pointer or an immediate.", condition = "all forms" },
  { name = "indexed-load selector", bits = "53", meaning = "0 selects the operation's ALU form; 1 interprets mode/index fields as an indexed load.", condition = "all forms" },
  { name = "indexed source bank", bits = "47", meaning = "Selects X or Y as the index source in indexed-load mode.", condition = "payload.bit53=1" },
  { name = "index register and width", bits = "51:48", meaning = "Three-bit register selector plus one-bit u2/u4 index-width selector.", condition = "payload.bit53=1" },
  { name = "ALU mode", bits = "52:47", meaning = "Observed VECINT mode values: 0,1,2,3,4,5,6,7,8,9,10,11,12; unlisted values are no-op/unknown only where the reference explicitly says so.", condition = "payload.bit53=0" },
  { name = "lane-width mode", bits = "45:42", meaning = "Selects packed X/Y/Z lane widths; validity is coupled to ALU mode and operation generation.", condition = "payload.bit53=0" },
  { name = "write-enable / broadcast", bits = "38:32", meaning = "Mode/value pair for lane masking or broadcast; encoding differs for vector versus matrix operation.", condition = "payload.bit31=0" },
  { name = "multi-vector mode", bits = "31", meaning = "On M2 and later, enables two/four-vector operation; observed as zero on M1.", condition = "generation dependent" },
  { name = "X/Y shuffle and sign controls", bits = "29:26", meaning = "Select X/Y lane shuffles and integer input signedness, or FP operation-specific ignored bits.", condition = "ALU mode" },
  { name = "Z row selector", bits = "25:20", meaning = "Selects destination Z row(s); ignored low/high bits depend on lane width and multi-vector mode.", condition = "ALU mode" },
  { name = "X/Y byte offsets", bits = "18:10 and 8:0", meaning = "Selects byte offsets into X and Y register pools; alignment depends on lane width.", condition = "ALU mode" },
]
mode_notes = ["The instruction word contains the family opcode and a selector; most semantics live in the selected 64-bit GPR payload.", "The encoding is in AArch64 reserved instruction space and is not an Apple-supported programming contract.", "The operation has no implementation guarantee on a different Apple CPU generation or operating-system context.", "ALU-mode, lane-width, indexed-load, lane-enable, and multi-vector fields form operation-specific combinations; invalid combinations are not inferred.", "M2/M3/M4-only modes are identified in the mode table and must be rejected on unsupported generations."]
exceptions_and_faults = ["Unrecognized mode combinations are not assigned semantics.", "Integer narrowing, accumulator wrap/truncation, signedness, and shift corner cases must be preserved by an implementation."]
unsupported_cases = ["Native AMX instruction execution is not enabled by this record.", "Unclassified opcode/selector or overloaded-opcode payload combinations.", "Generation-specific modes without an identified target CPU.", "Indexed-load semantics are not executable until guest addresses, index packing, bounds, and destination bank are validated."]
validation_sources = ["corsix/amx vecint.md", "corsix/amx aarch64.h encoding macro", "IACR 2024 AMX instruction taxonomy"]
source_confidence = "operation and payload fields are reverse-engineered; generation-specific behavior must be checked before native execution"
semantic_general = "Integer vector ALU, indexed loads, lane masks, shuffle, broadcast, shifts, saturation, and packed-width forms. Opcode classification alone is insufficient; the payload and generation select the concrete arithmetic mode."
forms = [
  { id = "vector_alu", predicate = "payload.bit53=0", semantics = "Apply selected integer ALU mode to lane-wise X, Y, and Z values under the selected lane/write mask.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
  { id = "indexed_load", predicate = "payload.bit53=1", semantics = "Use packed indices from the selected X or Y vector to load the indexed register data.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
]

alu_modes = [
  { mode = 0, operation = "z + ((x*y) >> shift)", notes = "baseline integer multiply-accumulate" },
  { mode = 1, operation = "z - ((x*y) >> shift)", notes = "integer multiply-subtract" },
  { mode = 2, operation = "z + ((x+y) >> shift)", notes = "selected write-enable modes can suppress X or Y" },
  { mode = 3, operation = "z - ((x+y) >> shift)", notes = "selected write-enable modes can suppress X or Y" },
  { mode = 4, operation = "z >> shift or saturate(z >> shift)", notes = "rounding and saturation are separately selected" },
  { mode = 5, operation = "signed saturating z + ((x*y*2) >> 16)", notes = "rounding behavior observed" },
  { mode = 6, operation = "signed saturating z - ((x*y*2) >> 16)", notes = "rounding behavior observed" },
  { mode = 7, operation = "no-op", notes = "documented no-op mode" },
  { mode = 8, operation = "z + ((x*y) >> shift)", notes = "alternate packed-width mode" },
  { mode = 9, operation = "z + popcount(~(x ^ y))", notes = "population-count/XNOR mode" },
  { mode = 10, operation = "(x*y) >> shift", notes = "M2 and later" },
  { mode = 11, operation = "z + (x >> shift)", notes = "M2 and later" },
  { mode = 12, operation = "z + (y >> shift)", notes = "M2 and later" },
]
