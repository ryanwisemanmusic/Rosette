schema_version = 1
name = "V_LSHL_ADD_U32"
source_isa = "amd_gfx10_1"
target_isa = "metal_msl"
format = "VOP3A"
opcode = "0x346"
category = "integer_arithmetic"
operands = ["VDST:u8", "SRC0:u9", "SRC1:u9", "SRC2:u9", "source modifiers"]
reads = ["SRC0", "SRC1", "SRC2"]
writes = ["VDST"]
side_effects = []
encoding = "word[31:26]=0b110101, opcode=word[25:16], VDST=word[7:0], operand fields in word 1"
semantic = "VDST = (SRC0 << SRC1) + SRC2 modulo 2^32."
lowering = "decoder_only"
classified_in_this_pass = true
validation = ["RDNA ISA reference", "LLVM llvm-mc gfx1010 encoding"]
