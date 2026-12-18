# RDNA1/NOP/V_NOP.inc
# Generated source-specific RDNA-to-ARM64 mapping; this is not executable lowering.
schema_version = 1
name = "V_NOP"
source_instruction = "V_NOP"
source_isa = "amd_gfx10_1"
source_profile = "gfx10_1"
source_family = "VOP1"
source_opcode = "0x000"
source_contract_path = "ISA/AMD/RDNA1/NOP/V_NOP.inc"
source_encoding = "word[31:25]=0b0111111, opcode=word[16:9], VDST=word[24:17], SRC0=word[8:0]"
source_operands = ["VDST:u8", "SRC0:u9"]
source_reads = ["SRC0"]
source_writes = ["VDST"]
source_side_effects = []
source_semantic = "No data operands; the vector operation is a no-op."
target_isa = "arm64"
target_backend = "none"
mapping_kind = "no_operation"
target_operations = []
mapping_references = ["https://gpuopen.com/wp-content/uploads/2019/08/RDNA_Shader_ISA_5August2019.pdf", "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab"]
target_semantic = "No data operation; preserve only the source instruction's sequencing and instruction-count/accounting effects."
preconditions = ["Do not erase the decoded instruction if guest accounting, breakpoints, or trace semantics observe it.", "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path."]
semantic_gaps = []
amx_disposition = "not_applicable"
amx_operation = ""
amx_contract_paths = []
amx_reason = "There is no data operation to route to AMX or NEON."
fallback = "Retain as an explicit no-op in the guest instruction stream when instruction accounting requires it."
execution_status = "documentation_only_no_runtime_dispatch"
proof_status = "mapping_contract_not_differentially_proven"
