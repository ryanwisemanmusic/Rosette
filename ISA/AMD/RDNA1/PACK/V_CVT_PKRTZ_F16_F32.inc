schema_version = 1
name = "V_CVT_PKRTZ_F16_F32"
source_isa = "amd_gfx10_1"
target_isa = "metal_msl"
format = "VOP2"
opcode = "0x02f"
category = "convert"
operands = ["VDST:u8", "SRC0:u9", "SRC1:u8"]
reads = ["SRC0", "SRC1"]
writes = ["VDST"]
side_effects = []
encoding = "word[31]=0, opcode=word[30:25] (<0x3e), VDST=word[24:17], SRC1=word[16:9], SRC0=word[8:0]"
semantic = "Convert and pack two single-precision inputs to half-precision with round-toward-zero behavior."
lowering = "decoder_only"
classified_in_this_pass = false
validation = ["RDNA ISA reference", "LLVM llvm-mc gfx1010 encoding"]
