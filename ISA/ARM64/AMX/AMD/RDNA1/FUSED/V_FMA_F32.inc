# RDNA1/FUSED/V_FMA_F32.inc
# Generated source-specific RDNA-to-ARM64 mapping; this is not executable lowering.
schema_version = 1
name = "V_FMA_F32"
source_instruction = "V_FMA_F32"
source_isa = "amd_gfx10_1"
source_profile = "gfx10_1"
source_family = "VOP3A"
source_opcode = "0x14b"
source_contract_path = "ISA/AMD/RDNA1/FUSED/V_FMA_F32.inc"
source_encoding = "word[31:26]=0b110101, opcode=word[25:16], VDST=word[7:0], operand fields in word 1"
source_operands = ["VDST:u8", "SRC0:u9", "SRC1:u9", "SRC2:u9", "source modifiers"]
source_reads = ["SRC0", "SRC1", "SRC2"]
source_writes = ["VDST"]
source_side_effects = []
source_semantic = "Three-source single-precision fused multiply-add with encoded source/output modifiers."
target_isa = "arm64"
target_backend = "amx"
mapping_kind = "amx_symbolic_plan"
target_operations = ["AMX FMA32 vector mode", "bind X=SRC0, Y=SRC1, Z=SRC2"]
mapping_references = ["https://gpuopen.com/wp-content/uploads/2019/08/RDNA_Shader_ISA_5August2019.pdf", "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab", "https://github.com/corsix/amx"]
target_semantic = "Represent SRC0 * SRC1 + SRC2 with AMX FMA32 vector mode when all source modifiers, clamp, output modifier, and operand selection are zero."
preconditions = ["Use the existing bounded RDNA1-to-AMX symbolic planner: gather VGPR lanes into contiguous 64-byte staging vectors and scatter the result back.", "Require wave32 or wave64, the planner's full-active-wave condition, VGPR operands, and no unsupported source/output modifiers.", "Match guest FPCR-equivalent rounding, denormal, NaN, and exception behavior before any future execution is enabled.", "The contract describes a symbolic plan only; native AMX execution remains disabled.", "Require three VGPR source operands and zero abs/negate/output/clamp/operand-select modifiers.", "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path."]
semantic_gaps = ["The planner refuses all source and output modifiers; preserve the normal shader path for those encodings.", "RDNA and AMX FP accuracy/denormal/NaN/exception parity is not established by a syntactic mapping."]
amx_disposition = "selected_bounded_plan"
amx_operation = "FMA32 vector, skip mask 0"
amx_contract_paths = ["ISA/AMX/ARITHMETIC/FMA32.inc"]
amx_reason = "The current planner accepts this exact unmodified VOP3A operation and rejects other modifier combinations."
fallback = "Refuse this lowering and retain the existing compatibility path until its source-specific semantics are implemented."
execution_status = "documentation_only_no_runtime_dispatch"
proof_status = "mapping_contract_not_differentially_proven"
