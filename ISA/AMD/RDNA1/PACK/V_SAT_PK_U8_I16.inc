schema_version = 1
name = "V_SAT_PK_U8_I16"
source_isa = "amd_gfx10_1"
target_isa = "metal_msl"
format = "VOP1"
opcode = "0x062"
category = "pack"
operands = ["VDST:u8", "SRC0:u9"]
reads = ["SRC0"]
writes = ["VDST"]
side_effects = []
encoding = "word[31:25]=0b0111111, opcode=word[16:9], VDST=word[24:17], SRC0=word[8:0]"
semantic = "Saturate and pack signed 16-bit SRC0 lanes to unsigned 8-bit lanes."
lowering = "decoder_only"
classified_in_this_pass = true
validation = ["RDNA ISA reference", "LLVM llvm-mc gfx1010 encoding"]
