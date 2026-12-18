# RDNA1/SHIFT/V_LSHL_OR_B32.inc
# Generated source-specific RDNA-to-ARM64 mapping; this is not executable lowering.
schema_version = 1
name = "V_LSHL_OR_B32"
source_instruction = "V_LSHL_OR_B32"
source_isa = "amd_gfx10_1"
source_profile = "gfx10_1"
source_family = "VOP3A"
source_opcode = "0x36f"
source_contract_path = "ISA/AMD/RDNA1/SHIFT/V_LSHL_OR_B32.inc"
source_encoding = "word[31:26]=0b110101, opcode=word[25:16], VDST=word[7:0], SRC0=word[8:0] of word1, SRC1=word[17:9] of word1, SRC2=word[26:18] of word1"
source_operands = ["VDST:u8", "SRC0:u9", "SRC1:u9", "SRC2:u9"]
source_reads = ["SRC0", "SRC1", "SRC2"]
source_writes = ["VDST"]
source_side_effects = []
source_semantic = "VDST = (SRC0 << (SRC1 & 31)) | SRC2, with 32-bit wraparound."
target_isa = "arm64"
target_backend = "neon"
mapping_kind = "neon_sequence"
target_operations = ["AND Vshift.4S, Vsrc1.4S, #31", "USHL Vtmp.4S, Vsrc0.4S, Vshift.4S", "ORR Vdst.16B, Vtmp.16B, Vsrc2.16B"]
mapping_references = ["https://gpuopen.com/wp-content/uploads/2019/08/RDNA_Shader_ISA_5August2019.pdf", "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab"]
target_semantic = "Shift each SRC0 lane left by the low five bits of SRC1, then OR the shifted result with SRC2."
preconditions = ["Map each AMD wave lane to the same 32-bit element in the staged ARM64 vector stream.", "Apply the AMD EXEC active-lane mask before committing destination lanes; preserve inactive destination lanes where the source instruction is predicated.", "The contract describes a translation choice only; it does not enable GPU-to-CPU dispatch.", "Keep the 32-bit lane width and modulo shift-count behavior exact.", "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path."]
semantic_gaps = []
amx_disposition = "not_selected"
amx_operation = ""
amx_contract_paths = []
amx_reason = "This is a per-lane integer shift and merge; AdvSIMD USHL/ORR is the relevant documented host path."
fallback = "Refuse this lowering and retain the existing compatibility path until its source-specific semantics are implemented."
execution_status = "documentation_only_no_runtime_dispatch"
proof_status = "mapping_contract_not_differentially_proven"
