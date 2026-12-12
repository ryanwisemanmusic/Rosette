# AMX instruction-contract manifest; detailed records are one per mnemonic.
schema_version = 3
name = "Apple Silicon AMX observed instruction families"
source_isa = "apple_silicon_amx_reverse_engineered"
format = "aarch64_reserved_instruction_word_plus_selected_gpr_payload"
word_mask = "0xfffffc00"
word_value = "0x00201000"
opcode_bits = "9:5"
operand_selector_bits = "4:0"
unique_opcode_values = 23
mnemonic_contracts = 26
instruction_forms = 99
additional_input_disable_forms = 49
status = "experimental_reverse_engineered"
execution = "not_enabled"
translator = "bounded gfx10.1 single-VALU compute subset to symbolic FMA32/FMS32 AMX vector plan"
validation = ["corsix/amx per-instruction documentation", "IACR 2024 AMX taxonomy", "Apple Accelerate public API docs"]
instruction_files = [
  "CONTROL/SET.inc",
  "CONTROL/CLR.inc",
  "MEMORY/LDX.inc",
  "MEMORY/LDY.inc",
  "MEMORY/STX.inc",
  "MEMORY/STY.inc",
  "MEMORY/LDZ.inc",
  "MEMORY/STZ.inc",
  "MEMORY/LDZI.inc",
  "MEMORY/STZI.inc",
  "ARITHMETIC/FMA64.inc",
  "ARITHMETIC/FMS64.inc",
  "ARITHMETIC/FMA32.inc",
  "ARITHMETIC/FMS32.inc",
  "ARITHMETIC/FMA16.inc",
  "ARITHMETIC/FMS16.inc",
  "ARITHMETIC/MAC16.inc",
  "VECTOR/VECINT.inc",
  "VECTOR/VECFP.inc",
  "MATRIX/MATINT.inc",
  "MATRIX/MATFP.inc",
  "DATA_MOVEMENT/EXTRX.inc",
  "DATA_MOVEMENT/EXTRY.inc",
  "DATA_MOVEMENT/EXTRH.inc",
  "DATA_MOVEMENT/EXTRV.inc",
  "LOOKUP/GENLUT.inc",
]
