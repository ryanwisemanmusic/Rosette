schema_version = 1
name = "V_CMP_GT_F32_E64"
source_isa = "amd_gfx10_1"
target_isa = "metal_msl"
format = "VOP3A"
opcode = "0x004"
category = "comparison"
operands = ["SDST:u8 pair", "SRC0:u9", "SRC1:u9"]
reads = ["SRC0", "SRC1", "EXEC"]
writes = ["SDST"]
side_effects = []
encoding = "word[31:26]=0b110101, opcode=word[25:16], SDST=word[7:0], SRC0=word[8:0] of word1, SRC1=word[17:9] of word1"
semantic = "For the executing lane, compare SRC0.f32 > SRC1.f32 and update that lane's bit in the 64-bit SDST mask."
lowering = "compute_conformance_msl"
classified_in_this_pass = true
validation = ["AMD RDNA 1.0 ISA reference", "LLVM llvm-mc gfx1010 disassembly", "RDNA1 MSL conformance test"]
