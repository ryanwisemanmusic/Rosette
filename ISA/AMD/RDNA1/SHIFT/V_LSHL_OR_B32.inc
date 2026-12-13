schema_version = 1
name = "V_LSHL_OR_B32"
source_isa = "amd_gfx10_1"
target_isa = "metal_msl"
format = "VOP3A"
opcode = "0x36f"
category = "integer"
operands = ["VDST:u8", "SRC0:u9", "SRC1:u9", "SRC2:u9"]
reads = ["SRC0", "SRC1", "SRC2"]
writes = ["VDST"]
side_effects = []
encoding = "word[31:26]=0b110101, opcode=word[25:16], VDST=word[7:0], SRC0=word[8:0] of word1, SRC1=word[17:9] of word1, SRC2=word[26:18] of word1"
semantic = "VDST = (SRC0 << (SRC1 & 31)) | SRC2, with 32-bit wraparound."
lowering = "compute_conformance_msl"
classified_in_this_pass = true
validation = ["AMD RDNA 1.0 ISA reference", "LLVM llvm-mc gfx1010 disassembly", "RDNA1 MSL conformance test"]
