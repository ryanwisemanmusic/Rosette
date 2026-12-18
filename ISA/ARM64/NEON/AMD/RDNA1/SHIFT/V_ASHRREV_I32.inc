# RDNA1/SHIFT/V_ASHRREV_I32.inc
# Generated source-specific RDNA-to-ARM64 mapping; this is not executable lowering.
schema_version = 1
name = "V_ASHRREV_I32"
source_instruction = "V_ASHRREV_I32"
source_isa = "amd_gfx10_1"
source_profile = "gfx10_1"
source_family = "VOP2"
source_opcode = "0x018"
source_contract_path = "ISA/AMD/RDNA1/SHIFT/V_ASHRREV_I32.inc"
source_encoding = "word[31]=0, opcode=word[30:25] (<0x3e), VDST=word[24:17], SRC1=word[16:9], SRC0=word[8:0]"
source_operands = ["VDST:u8", "SRC0:u9", "SRC1:u8"]
source_reads = ["SRC0", "SRC1"]
source_writes = ["VDST"]
source_side_effects = []
source_semantic = "VDST = signed SRC1 arithmetically shifted right by (SRC0 & 31)."
target_isa = "arm64"
target_backend = "neon"
mapping_kind = "neon_sequence"
target_operations = ["AND shift count with 31", "negate the normalized count", "SSHL Vdst.4S, Vsrc1.4S, negative_count"]
mapping_references = ["https://gpuopen.com/wp-content/uploads/2019/08/RDNA_Shader_ISA_5August2019.pdf", "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab"]
target_semantic = "Arithmetic-right-shift signed SRC1 by (SRC0 & 31) for every lane."
preconditions = ["Map each AMD wave lane to the same 32-bit element in the staged ARM64 vector stream.", "Apply the AMD EXEC active-lane mask before committing destination lanes; preserve inactive destination lanes where the source instruction is predicated.", "The contract describes a translation choice only; it does not enable GPU-to-CPU dispatch.", "ARM SSHL uses a signed shift amount; negative values request arithmetic right shift.", "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path."]
semantic_gaps = []
amx_disposition = "not_selected"
amx_operation = ""
amx_contract_paths = []
amx_reason = "This is a lane-wise signed shift with an exact NEON SSHL mapping."
fallback = "Refuse this lowering and retain the existing compatibility path until its source-specific semantics are implemented."
execution_status = "documentation_only_no_runtime_dispatch"
proof_status = "mapping_contract_not_differentially_proven"
