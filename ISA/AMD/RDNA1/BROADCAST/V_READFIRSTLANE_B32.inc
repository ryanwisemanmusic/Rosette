schema_version = 1
name = "V_READFIRSTLANE_B32"
source_isa = "amd_gfx10_1"
target_isa = "metal_msl"
format = "VOP1"
opcode = "0x002"
category = "wave_data_movement"
operands = ["VDST:u8 (VGPR destination)", "SRC0:u9 (VGPR source operand)"]
reads = ["SRC0 lane value from wave lane zero"]
writes = ["VDST in every active lane"]
side_effects = ["wave_width_sensitive"]
encoding = "word[31:25]=0b0111111, opcode=word[16:9], VDST=word[24:17], SRC0=word[8:0]"
semantic = "Each active lane receives the 32-bit value of SRC0 from physical wave lane zero."
lowering = "alu_compute_msl_simd32_v1"
classified_in_this_pass = true
validation = ["AMD RDNA Shader ISA VOP1 operation table", "LLVM AMDGPU GFX10 instruction definitions", "Metal SIMD-group lowering is guarded to width 32"]
