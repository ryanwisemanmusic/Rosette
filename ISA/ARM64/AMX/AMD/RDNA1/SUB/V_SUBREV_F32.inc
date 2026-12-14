# RDNA1/SUB/V_SUBREV_F32.inc
# Generated source-specific RDNA-to-ARM64 mapping; this is not executable lowering.
schema_version = 1
name = "V_SUBREV_F32"
source_instruction = "V_SUBREV_F32"
source_isa = "amd_gfx10_1"
source_profile = "gfx10_1"
source_family = "VOP2"
source_opcode = "0x005"
source_contract_path = "ISA/AMD/RDNA1/SUB/V_SUBREV_F32.inc"
source_encoding = "word[31]=0, opcode=word[30:25] (<0x3e), VDST=word[24:17], SRC1=word[16:9], SRC0=word[8:0]"
source_operands = ["VDST:u8", "SRC0:u9", "SRC1:u8"]
source_reads = ["SRC0", "SRC1"]
source_writes = ["VDST"]
source_side_effects = []
source_semantic = "VDST = SRC1 - SRC0 under the active floating-point mode."
target_isa = "arm64"
target_backend = "amx"
mapping_kind = "amx_symbolic_plan"
target_operations = ["AMX FMS32 vector mode", "disable Y; bind X=SRC0 and Z=SRC1"]
mapping_references = ["https://gpuopen.com/wp-content/uploads/2019/08/RDNA_Shader_ISA_5August2019.pdf", "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab", "https://github.com/corsix/amx"]
target_semantic = "Represent SRC1 - SRC0 as the AMX FMS32 z-x form with X=SRC0 and Z=SRC1."
preconditions = ["Use the existing bounded RDNA1-to-AMX symbolic planner: gather VGPR lanes into contiguous 64-byte staging vectors and scatter the result back.", "Require wave32 or wave64, the planner's full-active-wave condition, VGPR operands, and no unsupported source/output modifiers.", "Match guest FPCR-equivalent rounding, denormal, NaN, and exception behavior before any future execution is enabled.", "The contract describes a symbolic plan only; native AMX execution remains disabled.", "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path."]
semantic_gaps = ["The AMX bridge is experimental and requires differential FP mode/denormal/exception validation before execution."]
amx_disposition = "selected_bounded_plan"
amx_operation = "FMS32 vector input-disable mask 0b010"
amx_contract_paths = ["ISA/AMX/ARITHMETIC/FMS32.inc"]
amx_reason = "The bounded planner already recognizes V_SUBREV_F32 and deliberately reverses the FMS operands."
fallback = "Refuse this lowering and retain the existing compatibility path until its source-specific semantics are implemented."
execution_status = "documentation_only_no_runtime_dispatch"
proof_status = "mapping_contract_not_differentially_proven"
