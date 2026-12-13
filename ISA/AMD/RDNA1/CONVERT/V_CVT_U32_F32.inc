schema_version = 1
name = "V_CVT_U32_F32"
source_isa = "amd_gfx10_1"
target_isa = "metal_msl"
format = "VOP1"
opcode = "0x007"
category = "convert"
operands = ["VDST:u8", "SRC0:u9"]
reads = ["SRC0"]
writes = ["VDST"]
side_effects = []
encoding = "word[31:25]=0b0111111, opcode=word[16:9], VDST=word[24:17], SRC0=word[8:0]"
semantic = "Convert 32-bit floating point SRC0 to unsigned 32-bit integer using the instruction rounding contract."
lowering = "decoder_only"
classified_in_this_pass = false
validation = ["RDNA ISA reference", "LLVM llvm-mc gfx1010 encoding"]
