# RDNA1/MOV/V_MOV_B32.inc
# Generated source-specific RDNA-to-ARM64 mapping; this is not executable lowering.
schema_version = 1
name = "V_MOV_B32"
source_instruction = "V_MOV_B32"
source_isa = "amd_gfx10_1"
source_profile = "gfx10_1"
source_family = "VOP1"
source_opcode = "0x001"
source_contract_path = "ISA/AMD/RDNA1/MOV/V_MOV_B32.inc"
source_encoding = "word[31:25]=0b0111111, opcode=word[16:9], VDST=word[24:17], SRC0=word[8:0]"
source_operands = ["VDST:u8", "SRC0:u9"]
source_reads = ["SRC0"]
source_writes = ["VDST"]
source_side_effects = []
source_semantic = "VDST receives the 32-bit bit pattern of SRC0."
target_isa = "arm64"
target_backend = "neon"
mapping_kind = "neon_instruction"
target_operations = ["ORR Vdst.16B, Vsrc.16B, Vsrc.16B"]
mapping_references = ["https://gpuopen.com/wp-content/uploads/2019/08/RDNA_Shader_ISA_5August2019.pdf", "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab"]
target_semantic = "Copy all 32 source bits per lane; no numeric conversion is performed."
preconditions = ["Map each AMD wave lane to the same 32-bit element in the staged ARM64 vector stream.", "Apply the AMD EXEC active-lane mask before committing destination lanes; preserve inactive destination lanes where the source instruction is predicated.", "The contract describes a translation choice only; it does not enable GPU-to-CPU dispatch.", "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path."]
semantic_gaps = []
amx_disposition = "not_selected"
amx_operation = ""
amx_contract_paths = []
amx_reason = "A vector move belongs on NEON/register allocation; AMX bank loads are not a substitute for a VGPR move."
fallback = "Refuse this lowering and retain the existing compatibility path until its source-specific semantics are implemented."
execution_status = "documentation_only_no_runtime_dispatch"
proof_status = "mapping_contract_not_differentially_proven"
