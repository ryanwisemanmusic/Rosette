# ARITHMETIC/MAC16.inc
# Reverse-engineered Apple AMX contract. Not an Apple-published or stable ISA specification.
schema_version = 3
name = "MAC16"
family = "ARITHMETIC"
operation_class = "mac16"
source_isa = "apple_silicon_amx_reverse_engineered"
target_isa = "apple_amx_experimental"
opcode = 14
instruction_word_mask = "0xfffffc00"
instruction_word_value = "0x00201000"
instruction_opcode_bits = "9:5"
instruction_opcode_value = 14
selector_bits = "4:0"
instruction_width_bits = 32
argument_width_bits = 64
documentation_status = "reverse_engineered_not_Apple_published"
runtime_execution = "not_enabled"
lowering_status = "bounded_symbolic_plan_only"
operation = "Signed or unsigned 8/16-bit multiply-accumulate with a programmable right shift."
syntax = "AMX operation selected by opcode plus a selected GPR payload (except SET/CLR immediates)"
encodings = [
  { opcode = 14, word_mask = "0xfffffc00", word_value = "0x00201000", selector_field = "bits 4:0", operand = "GPR64 payload" },
]
operand_encoding = [
  { operation_operand = "bits 4:0 selects the 64-bit payload GPR", payload_source = "AArch64 GPR value at execution", payload_width = "64 bits" },
]
reads = ["selected GPR payload"]
writes = ["selected Z vector or matrix lanes"]
implicit_reads = ["AMX enabled state"]
implicit_writes = ["AMX register file"]
flags_read = []
flags_written = []
flags_affected = "AArch64 NZCV effects are not reported for these instruction families in the reference material."
operand_fields = [
  { name = "fixed instruction bits", bits = "31:10", meaning = "Must match the observed reserved-space word value 0x201000.", condition = "all forms" },
  { name = "opcode", bits = "9:5", meaning = "Selects observed opcode 14; aliases are resolved as documented below.", condition = "all forms" },
  { name = "GPR selector", bits = "4:0", meaning = "Selects the AArch64 GPR whose 64-bit value carries the operation-specific argument; it is not an inline pointer or an immediate.", condition = "all forms" },
  { name = "layout", bits = "63", meaning = "1 selects pointwise vector mode; 0 selects matrix outer-product mode.", condition = "all forms" },
  { name = "Z accumulator width", bits = "62", meaning = "Selects i16/u16 Z rows or i32/u32 interleaved row pairs in matrix mode; ignored in vector mode.", condition = "all forms" },
  { name = "X/Y input widths", bits = "61 and 60", meaning = "Each bit selects i8 inputs on even lanes or i16 inputs; combinations are listed by the source width table.", condition = "all forms" },
  { name = "product right shift", bits = "59:55", meaning = "Five-bit arithmetic right shift with truncation applied to the product before accumulation.", condition = "all forms" },
  { name = "input extension and signedness", bits = "derived from lane width and shift", meaning = "i8 inputs use the low byte of each 16-bit lane with signed extension; i16 interpretation follows the documented shift rule. There is no independent sign-control bit.", condition = "all forms" },
  { name = "X lane-enable mode/value", bits = "47:46 and 45:41", meaning = "Mode/value pair selects enabled X lanes; exact mode meaning follows the documented lane-enable table.", condition = "matrix mode; X in vector mode" },
  { name = "Y lane-enable mode/value", bits = "38:37 and 36:32", meaning = "Mode/value pair selects enabled Y lanes; ignored in vector mode.", condition = "matrix mode" },
  { name = "skip X/Y/Z inputs", bits = "29,28,27", meaning = "Selects the eight documented MAC16 input combinations: MAC, product, shifted X/Y addends, Z passthrough, and zero.", condition = "all forms" },
  { name = "Z row", bits = "25:20", meaning = "Selects the destination Z row; high bits are ignored in matrix mode where specified.", condition = "all forms" },
  { name = "X/Y byte offsets", bits = "18:10 and 8:0", meaning = "Selects byte offsets in X and Y banks; alignment depends on the selected lane widths.", condition = "all forms" },
]
mode_notes = ["The instruction word contains the family opcode and a selector; most semantics live in the selected 64-bit GPR payload.", "The encoding is in AArch64 reserved instruction space and is not an Apple-supported programming contract.", "The operation has no implementation guarantee on a different Apple CPU generation or operating-system context.", "Bits 29, 28, and 27 disable X, Y, and Z independently; the 8 combinations are listed in forms.", "Width, signedness, right shift, accumulator truncation, and generation-specific behavior must be retained independently."]
exceptions_and_faults = ["Unrecognized mode combinations are not assigned semantics.", "Integer narrowing, accumulator wrap/truncation, signedness, and shift corner cases must be preserved by an implementation."]
unsupported_cases = ["Native AMX instruction execution is not enabled by this record.", "Unclassified opcode/selector or overloaded-opcode payload combinations.", "Generation-specific modes without an identified target CPU.", "Input signedness, arithmetic right shift, accumulator width, and lane masks must be preserved before any implementation is enabled."]
validation_sources = ["corsix/amx mac16.md", "corsix/amx aarch64.h encoding macro", "IACR 2024 AMX instruction taxonomy"]
source_confidence = "operation and payload fields are reverse-engineered; generation-specific behavior must be checked before native execution"
semantic_general = "Signed or unsigned 8/16-bit multiply-accumulate with a programmable right shift. Vector/matrix layout and type-width flags are orthogonal to the 3-bit input-disable operation."
forms = [
  { id = "mac16_matrix_integer_outer_product", predicate = "payload.bit63=0 and skip_mask=0", semantics = "Matrix outer-product mode: z += ((x*y) >> shift); independent X/Y lane enables select contributing rows and columns.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
  { id = "mac16_vector_integer_pointwise", predicate = "payload.bit63=1 and skip_mask=0", semantics = "Vector pointwise mode: z += ((x*y) >> shift); the Y lane-enable fields are ignored.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
  { id = "mac16_product_only", predicate = "skip_mask=1; bit63 selects vector or matrix layout", semantics = "Select (x*y)>>shift; vector/matrix layout is independently selected by bit63.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
  { id = "mac16_x_plus_z", predicate = "skip_mask=2; bit63 selects vector or matrix layout", semantics = "Select z+(x>>shift); vector/matrix layout is independently selected by bit63.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
  { id = "mac16_x_only", predicate = "skip_mask=3; bit63 selects vector or matrix layout", semantics = "Select x>>shift; vector/matrix layout is independently selected by bit63.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
  { id = "mac16_y_plus_z", predicate = "skip_mask=4; bit63 selects vector or matrix layout", semantics = "Select z+(y>>shift); vector/matrix layout is independently selected by bit63.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
  { id = "mac16_y_only", predicate = "skip_mask=5; bit63 selects vector or matrix layout", semantics = "Select y>>shift; vector/matrix layout is independently selected by bit63.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
  { id = "mac16_z_only", predicate = "skip_mask=6; bit63 selects vector or matrix layout", semantics = "Select z; vector/matrix layout is independently selected by bit63.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
  { id = "mac16_zero", predicate = "skip_mask=7; bit63 selects vector or matrix layout", semantics = "Select 0; vector/matrix layout is independently selected by bit63.", generation_scope = "M1 unless a mode note specifies M2/M3/M4 behavior", execution_support = "schema_and_plan_only" },
]

width_modes = [
  { id = "matrix_z16_x16_y16", vector_mode = 0, z_width_bit62 = 0, x_i8_bit61 = 0, y_i8_bit60 = 0, semantics = "X/Y are 16-bit lanes; Z uses i16 rows, with the documented shift-zero unsigned input interpretation" },
  { id = "matrix_z16_x16_y8", vector_mode = 0, z_width_bit62 = 0, x_i8_bit61 = 0, y_i8_bit60 = 1, semantics = "X is a 16-bit lane; Y uses the low byte of even 16-bit lanes; Z uses i16 rows" },
  { id = "matrix_z16_x8_y16", vector_mode = 0, z_width_bit62 = 0, x_i8_bit61 = 1, y_i8_bit60 = 0, semantics = "X uses the low byte of even 16-bit lanes; Y is a 16-bit lane; Z uses i16 rows" },
  { id = "matrix_z16_x8_y8", vector_mode = 0, z_width_bit62 = 0, x_i8_bit61 = 1, y_i8_bit60 = 1, semantics = "X/Y use the low bytes of even 16-bit lanes; Z uses i16 rows" },
  { id = "matrix_z32_x16_y16", vector_mode = 0, z_width_bit62 = 1, x_i8_bit61 = 0, y_i8_bit60 = 0, semantics = "X/Y are 16-bit lanes; Z uses i32 values in interleaved row pairs" },
  { id = "matrix_z32_x16_y8", vector_mode = 0, z_width_bit62 = 1, x_i8_bit61 = 0, y_i8_bit60 = 1, semantics = "X is a 16-bit lane; Y uses low bytes of even lanes; Z uses i32 interleaved row pairs" },
  { id = "matrix_z32_x8_y16", vector_mode = 0, z_width_bit62 = 1, x_i8_bit61 = 1, y_i8_bit60 = 0, semantics = "X uses low bytes of even lanes; Y is a 16-bit lane; Z uses i32 interleaved row pairs" },
  { id = "matrix_z32_x8_y8", vector_mode = 0, z_width_bit62 = 1, x_i8_bit61 = 1, y_i8_bit60 = 1, semantics = "X/Y use low bytes of even lanes; Z uses i32 interleaved row pairs" },
  { id = "vector_z16_x16_y16", vector_mode = 1, z_width_bit62 = 0, x_i8_bit61 = 0, y_i8_bit60 = 0, semantics = "Pointwise 16-bit X/Y lanes and i16 Z; bit 62 is ignored" },
  { id = "vector_z16_x16_y8", vector_mode = 1, z_width_bit62 = 0, x_i8_bit61 = 0, y_i8_bit60 = 1, semantics = "Pointwise 16-bit X, low-byte even-lane Y, and i16 Z" },
  { id = "vector_z16_x8_y16", vector_mode = 1, z_width_bit62 = 0, x_i8_bit61 = 1, y_i8_bit60 = 0, semantics = "Pointwise low-byte even-lane X, 16-bit Y, and i16 Z" },
  { id = "vector_z16_x8_y8", vector_mode = 1, z_width_bit62 = 0, x_i8_bit61 = 1, y_i8_bit60 = 1, semantics = "Pointwise low-byte even-lane X/Y and i16 Z" },
]
