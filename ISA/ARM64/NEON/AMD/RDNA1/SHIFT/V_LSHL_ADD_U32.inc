# RDNA1/SHIFT/V_LSHL_ADD_U32.inc
# Generated source-specific RDNA-to-ARM64 mapping; this is not executable lowering.
schema_version = 1
name = "V_LSHL_ADD_U32"
source_instruction = "V_LSHL_ADD_U32"
source_isa = "amd_gfx10_1"
source_profile = "gfx10_1"
source_family = "VOP3A"
source_opcode = "0x346"
source_contract_path = "ISA/AMD/RDNA1/SHIFT/V_LSHL_ADD_U32.inc"
source_encoding = "word[31:26]=0b110101, opcode=word[25:16], VDST=word[7:0], operand fields in word 1"
source_operands = ["VDST:u8", "SRC0:u9", "SRC1:u9", "SRC2:u9", "source modifiers"]
source_reads = ["SRC0", "SRC1", "SRC2"]
source_writes = ["VDST"]
source_side_effects = []
source_semantic = "VDST = (SRC0 << SRC1) + SRC2 modulo 2^32."
target_isa = "arm64"
target_backend = "compatibility_helper"
mapping_kind = "compatibility_helper"
target_operations = ["gfx10_1_lshl_add_u32(src0, src1, src2)"]
mapping_references = ["https://gpuopen.com/wp-content/uploads/2019/08/RDNA_Shader_ISA_5August2019.pdf", "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab"]
target_semantic = "Compute (SRC0 << SRC1) + SRC2 modulo 2^32 with the RDNA1 shift-count and operand rules."
preconditions = ["Map each AMD wave lane to the same 32-bit element in the staged ARM64 vector stream.", "Apply the AMD EXEC active-lane mask before committing destination lanes; preserve inactive destination lanes where the source instruction is predicated.", "The contract describes a translation choice only; it does not enable GPU-to-CPU dispatch.", "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path."]
semantic_gaps = ["A candidate NEON sequence is normalized-count AND + USHL + ADD. Keep it behind a compatibility helper until the source's wide-count behavior is certified."]
amx_disposition = "not_selected"
amx_operation = ""
amx_contract_paths = []
amx_reason = "The current AMX planner does not express this three-input integer shift-add operation."
fallback = "Refuse this lowering and retain the existing compatibility path until its source-specific semantics are implemented."
execution_status = "documentation_only_no_runtime_dispatch"
proof_status = "mapping_contract_not_differentially_proven"
