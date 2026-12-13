schema_version = 1
name = "V_SUB_NC_U32"
source_isa = "amd_gfx10_1"
target_isa = "metal_msl"
format = "VOP2"
opcode = "0x026"
category = "integer_arithmetic"
operands = ["VDST:u8", "SRC0:u9", "SRC1:u8"]
reads = ["SRC0", "SRC1"]
writes = ["VDST"]
side_effects = []
encoding = "word[31]=0, opcode=word[30:25] (<0x3e), VDST=word[24:17], SRC1=word[16:9], SRC0=word[8:0]"
semantic = "VDST = SRC0 - SRC1 modulo 2^32; no carry output is produced."
lowering = "alu_compute_msl_v1"
classified_in_this_pass = true
validation = ["RDNA ISA reference", "LLVM llvm-mc gfx1010 encoding"]
