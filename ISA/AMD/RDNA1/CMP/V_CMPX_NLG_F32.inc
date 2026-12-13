schema_version = 1
name = "V_CMPX_NLG_F32"
source_isa = "amd_gfx10_1"
target_isa = "metal_msl"
format = "VOPC"
opcode = "0x01a"
category = "floating_point_compare"
operands = ["SRC0:u9 (IEEE-754 binary32 operand selected by the encoded operand class)", "SRC1:u8 (VGPR lane carrying IEEE-754 binary32)"]
reads = ["SRC0", "SRC1", "EXEC"]
writes = ["EXEC"]
side_effects = ["active_wave_mask_update"]
encoding = "word[31:25]=0b111110, OP=word[24:17], SRC1=word[16:9], SRC0=word[8:0]"
semantic = "EXEC[lane] = !(S0 <> S1); sources are IEEE-754 binary32 values."
lowering = "decoder_only"
classified_in_this_pass = true
validation = ["AMD RDNA Shader ISA VOPC opcode table", "AMD RDNA 2 ISA cross-check where the opcode family is shared", "LLVM GFX10 assembler syntax/opcode table"]
value_type = "f32"
predicate = "not_ordered_not_equal"
mask_destination = "exec"
