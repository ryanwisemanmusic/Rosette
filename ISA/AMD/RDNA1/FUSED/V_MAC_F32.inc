schema_version = 1
name = "V_MAC_F32"
source_isa = "amd_gfx10_1"
target_isa = "metal_msl"
format = "VOP2"
opcode = "0x01f"
category = "floating_point"
operands = ["VDST:u8", "SRC0:u9", "SRC1:u8"]
reads = ["VDST", "SRC0", "SRC1"]
writes = ["VDST"]
side_effects = []
encoding = "word[31]=0, opcode=word[30:25] (<0x3e), VDST=word[24:17], SRC1=word[16:9], SRC0=word[8:0]"
semantic = "VDST = SRC0 * SRC1 + old VDST; multiplication and addition are separate non-fused operations."
lowering = "compute_conformance_msl"
classified_in_this_pass = true
validation = ["AMD RDNA 1.0 ISA reference", "LLVM llvm-mc gfx1010 encoding", "RDNA1 MSL conformance test"]
