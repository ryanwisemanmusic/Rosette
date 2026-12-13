schema_version = 1
name = "V_CMPX_GE_U64"
source_isa = "amd_gfx10_1"
target_isa = "metal_msl"
format = "VOPC"
opcode = "0x0f6"
category = "integer_compare"
operands = ["SRC0:u9 (unsigned u64 operand selected by the encoded operand class; VGPR encoding uses a register pair)", "SRC1:u8 (VGPR register-pair index carrying unsigned u64)"]
reads = ["SRC0", "SRC1", "EXEC"]
writes = ["EXEC"]
side_effects = ["active_wave_mask_update"]
encoding = "word[31:25]=0b111110, OP=word[24:17], SRC1=word[16:9], SRC0=word[8:0]"
semantic = "EXEC[lane] = S0 >= S1; sources are unsigned u64 values."
lowering = "decoder_only"
classified_in_this_pass = true
validation = ["AMD RDNA Shader ISA VOPC opcode table", "AMD RDNA 2 ISA cross-check where the opcode family is shared", "LLVM GFX10 assembler syntax/opcode table"]
value_type = "u64"
predicate = "greater_or_equal"
mask_destination = "exec"
