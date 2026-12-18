# RDNA1/SUB/V_SUB_NC_U32.inc
# Generated source-specific RDNA-to-ARM64 mapping; this is not executable lowering.
schema_version = 1
name = "V_SUB_NC_U32"
source_instruction = "V_SUB_NC_U32"
source_isa = "amd_gfx10_1"
source_profile = "gfx10_1"
source_family = "VOP2"
source_opcode = "0x026"
source_contract_path = "ISA/AMD/RDNA1/SUB/V_SUB_NC_U32.inc"
source_encoding = "word[31]=0, opcode=word[30:25] (<0x3e), VDST=word[24:17], SRC1=word[16:9], SRC0=word[8:0]"
source_operands = ["VDST:u8", "SRC0:u9", "SRC1:u8"]
source_reads = ["SRC0", "SRC1"]
source_writes = ["VDST"]
source_side_effects = []
source_semantic = "VDST = SRC0 - SRC1 modulo 2^32; no carry output is produced."
target_isa = "arm64"
target_backend = "neon"
mapping_kind = "neon_instruction"
target_operations = ["SUB Vdst.4S, Vsrc0.4S, Vsrc1.4S"]
mapping_references = ["https://gpuopen.com/wp-content/uploads/2019/08/RDNA_Shader_ISA_5August2019.pdf", "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab"]
target_semantic = "Subtract modulo 2^32 per lane and do not publish a carry result."
preconditions = ["Map each AMD wave lane to the same 32-bit element in the staged ARM64 vector stream.", "Apply the AMD EXEC active-lane mask before committing destination lanes; preserve inactive destination lanes where the source instruction is predicated.", "The contract describes a translation choice only; it does not enable GPU-to-CPU dispatch.", "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path."]
semantic_gaps = []
amx_disposition = "not_selected"
amx_operation = ""
amx_contract_paths = []
amx_reason = "NEON SUB naturally wraps at 32 bits; the source instruction exposes no carry output."
fallback = "Refuse this lowering and retain the existing compatibility path until its source-specific semantics are implemented."
execution_status = "documentation_only_no_runtime_dispatch"
proof_status = "mapping_contract_not_differentially_proven"
