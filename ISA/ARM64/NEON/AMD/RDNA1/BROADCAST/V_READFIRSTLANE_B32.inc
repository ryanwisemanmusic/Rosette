# RDNA1/BROADCAST/V_READFIRSTLANE_B32.inc
# Generated source-specific RDNA-to-ARM64 mapping; this is not executable lowering.
schema_version = 1
name = "V_READFIRSTLANE_B32"
source_instruction = "V_READFIRSTLANE_B32"
source_isa = "amd_gfx10_1"
source_profile = "gfx10_1"
source_family = "VOP1"
source_opcode = "0x002"
source_contract_path = "ISA/AMD/RDNA1/BROADCAST/V_READFIRSTLANE_B32.inc"
source_encoding = "word[31:25]=0b0111111, opcode=word[16:9], VDST=word[24:17], SRC0=word[8:0]"
source_operands = ["VDST:u8 (VGPR destination)", "SRC0:u9 (VGPR source operand)"]
source_reads = ["SRC0 lane value from wave lane zero"]
source_writes = ["VDST in every active lane"]
source_side_effects = ["wave_width_sensitive"]
source_semantic = "Each active lane receives the 32-bit value of SRC0 from physical wave lane zero."
target_isa = "arm64"
target_backend = "compatibility_helper"
mapping_kind = "compatibility_helper"
target_operations = ["gfx10_1_readfirstlane_b32(wave_values, exec_mask, lane_index)"]
mapping_references = ["https://gpuopen.com/wp-content/uploads/2019/08/RDNA_Shader_ISA_5August2019.pdf", "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab"]
target_semantic = "Broadcast the value from the first active lane in the wave to the executing lanes."
preconditions = ["Preserve the source wave width, active EXEC mask, and architectural lane ordering.", "Select the lowest-index active lane and preserve the source instruction's scalarized destination behavior.", "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path."]
semantic_gaps = ["The wave-wide helper and cross-lane execution state must be implemented before this mapping can execute; a lane-local NEON operation is not equivalent."]
amx_disposition = "not_selected"
amx_operation = ""
amx_contract_paths = []
amx_reason = "AMX is not a wave communication backend; cross-lane broadcast needs an explicit wave execution helper."
fallback = "Refuse this lowering and retain the existing compatibility path until its source-specific semantics are implemented."
execution_status = "documentation_only_no_runtime_dispatch"
proof_status = "mapping_contract_not_differentially_proven"
