schema_version = 1
name = "V_RSQ_F32"
source_isa = "amd_gfx10_1"
target_isa = "metal_msl"
format = "VOP1"
opcode = "0x02e"
category = "floating_point"
operands = ["VDST:u8", "SRC0:u9"]
reads = ["SRC0"]
writes = ["VDST"]
side_effects = []
encoding = "word[31:25]=0b0111111, opcode=word[16:9], VDST=word[24:17], SRC0=word[8:0]"
semantic = "Compute the hardware-defined reciprocal-square-root approximation of SRC0."
lowering = "decoder_only"
classified_in_this_pass = true
validation = ["RDNA ISA reference", "LLVM llvm-mc gfx1010 encoding"]
