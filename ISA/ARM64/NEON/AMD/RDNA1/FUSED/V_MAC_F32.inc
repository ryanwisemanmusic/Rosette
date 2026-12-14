# RDNA1/FUSED/V_MAC_F32.inc
# Generated source-specific RDNA-to-ARM64 mapping; this is not executable lowering.
schema_version = 1
name = "V_MAC_F32"
source_instruction = "V_MAC_F32"
source_isa = "amd_gfx10_1"
source_profile = "gfx10_1"
source_family = "VOP2"
source_opcode = "0x01f"
source_contract_path = "ISA/AMD/RDNA1/FUSED/V_MAC_F32.inc"
source_encoding = "word[31]=0, opcode=word[30:25] (<0x3e), VDST=word[24:17], SRC1=word[16:9], SRC0=word[8:0]"
source_operands = ["VDST:u8", "SRC0:u9", "SRC1:u8"]
source_reads = ["VDST", "SRC0", "SRC1"]
source_writes = ["VDST"]
source_side_effects = []
source_semantic = "VDST = SRC0 * SRC1 + old VDST; multiplication and addition are separate non-fused operations."
target_isa = "arm64"
target_backend = "neon"
mapping_kind = "neon_sequence"
target_operations = ["FMUL Vproduct.4S, Vsrc0.4S, Vsrc1.4S", "FADD Vdst.4S, Vproduct.4S, Vdst.4S"]
mapping_references = ["https://gpuopen.com/wp-content/uploads/2019/08/RDNA_Shader_ISA_5August2019.pdf", "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab"]
target_semantic = "Multiply SRC0 and SRC1, round the product to f32, then add the old destination as a distinct f32 operation."
preconditions = ["Map each AMD wave lane to the same 32-bit element in the staged ARM64 vector stream.", "Apply the AMD EXEC active-lane mask before committing destination lanes; preserve inactive destination lanes where the source instruction is predicated.", "The contract describes a translation choice only; it does not enable GPU-to-CPU dispatch.", "Disable FP contraction and materialize the rounded product before FADD.", "Match the guest FP mode, denormal handling, NaN rules, and exception state.", "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path."]
semantic_gaps = ["A strict, non-contracted host lowering and differential coverage for all guest FP modes are still required before treating this as bit-exact."]
amx_disposition = "not_selected"
amx_operation = ""
amx_contract_paths = []
amx_reason = "AMX FMA is fused and would not preserve the separate multiply/add rounding boundary of V_MAC_F32."
fallback = "Refuse this lowering and retain the existing compatibility path until its source-specific semantics are implemented."
execution_status = "documentation_only_no_runtime_dispatch"
proof_status = "mapping_contract_not_differentially_proven"
