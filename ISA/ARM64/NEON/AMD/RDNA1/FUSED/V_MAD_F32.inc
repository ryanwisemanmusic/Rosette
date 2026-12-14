# RDNA1/FUSED/V_MAD_F32.inc
# Generated source-specific RDNA-to-ARM64 mapping; this is not executable lowering.
schema_version = 1
name = "V_MAD_F32"
source_instruction = "V_MAD_F32"
source_isa = "amd_gfx10_1"
source_profile = "gfx10_1"
source_family = "VOP3A"
source_opcode = "0x141"
source_contract_path = "ISA/AMD/RDNA1/FUSED/V_MAD_F32.inc"
source_encoding = "word[31:26]=0b110101, opcode=word[25:16], VDST=word[7:0], operand fields in word 1"
source_operands = ["VDST:u8", "SRC0:u9", "SRC1:u9", "SRC2:u9", "source modifiers"]
source_reads = ["SRC0", "SRC1", "SRC2"]
source_writes = ["VDST"]
source_side_effects = []
source_semantic = "Three-source single-precision multiply-add; RDNA1 VOP3A modifier and fusion semantics apply."
target_isa = "arm64"
target_backend = "compatibility_helper"
mapping_kind = "compatibility_helper"
target_operations = ["gfx10_1_mad_f32(src0, src1, src2, modifiers, guest_fp_mode)"]
mapping_references = ["https://gpuopen.com/wp-content/uploads/2019/08/RDNA_Shader_ISA_5August2019.pdf", "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab"]
target_semantic = "Perform the RDNA1 three-source multiply-add with its encoded modifier and fusion semantics."
preconditions = ["Map each AMD wave lane to the same 32-bit element in the staged ARM64 vector stream.", "Apply the AMD EXEC active-lane mask before committing destination lanes; preserve inactive destination lanes where the source instruction is predicated.", "The contract describes a translation choice only; it does not enable GPU-to-CPU dispatch.", "Honor VOP3A source modifiers, clamp, output modifier, and operand selection before choosing a native sequence.", "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path."]
semantic_gaps = ["Do not assume MAD and FMA have identical fusion/rounding behavior; the source contract distinguishes the instructions."]
amx_disposition = "not_selected"
amx_operation = ""
amx_contract_paths = []
amx_reason = "The AMX FMA plan would be unsafe for unsupported VOP3A modifiers and unqualified MAD fusion behavior."
fallback = "Refuse this lowering and retain the existing compatibility path until its source-specific semantics are implemented."
execution_status = "documentation_only_no_runtime_dispatch"
proof_status = "mapping_contract_not_differentially_proven"
