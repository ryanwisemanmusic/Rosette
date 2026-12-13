schema_version = 1
name = "V_CVT_F32_U32"
source_isa = "amd_gfx10_1"
target_isa = "metal_msl"
format = "VOP1"
opcode = "0x006"
category = "convert"
operands = ["VDST:u8", "SRC0:u9"]
reads = ["SRC0"]
writes = ["VDST"]
side_effects = []
encoding = "word[31:25]=0b0111111, opcode=word[16:9], VDST=word[24:17], SRC0=word[8:0]"
semantic = "Convert unsigned 32-bit SRC0 to 32-bit floating point using the instruction rounding contract."
lowering = "decoder_only"
classified_in_this_pass = true
validation = ["RDNA ISA reference", "LLVM llvm-mc gfx1010 encoding"]
