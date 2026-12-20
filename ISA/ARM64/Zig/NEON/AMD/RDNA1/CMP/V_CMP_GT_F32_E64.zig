//! ARM64 mapping contract for AMD RDNA1 V_CMP_GT_F32_E64.
//! This record does not emit or execute a host instruction sequence.

const schema = @import("../../../../mapping.zig");

pub const rdna_instruction = "V_CMP_GT_F32_E64";
pub const source_profile = "gfx10_1";

pub const mapping = schema.InstructionMapping{
    .source_instruction = rdna_instruction,
    .source_family = "VOP3A",
    .source_opcode = "0x004",
    .source_profile = "gfx10_1",
    .source_encoding = "word[31:26]=0b110101, opcode=word[25:16], SDST=word[7:0], SRC0=word[8:0] of word1, SRC1=word[17:9] of word1",
    .source_operands = &.{ "SDST:u8 pair", "SRC0:u9", "SRC1:u9" },
    .source_reads = &.{ "SRC0", "SRC1", "EXEC" },
    .source_writes = &.{ "SDST" },
    .source_side_effects = &.{  },
    .source_semantic = "For the executing lane, compare SRC0.f32 > SRC1.f32 and update that lane's bit in the 64-bit SDST mask.",
    .backend = .compatibility_helper,
    .kind = .compatibility_helper,
    .target_operations = &.{ "gfx10_1_compare_gt_f32_wave_mask(src0_bits, src1_bits, exec_mask, destination_mask, wave_lane)" },
    .mapping_references = &.{ "https://gpuopen.com/wp-content/uploads/2019/08/RDNA_Shader_ISA_5August2019.pdf",
    "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab" },
    .preconditions = &.{ "Preserve the source wave width, active EXEC mask, per-lane source values, and destination-mask bits for other lanes.",
    "Match RDNA1 floating-point comparison rules for NaNs and signed zeros.",
    "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path." },
    .semantic_gaps = &.{ "The compatibility helper requires a wave-level execution implementation and differential validation for all floating-point modes." },
    .target_semantic = "Compare the per-lane f32 values and update the corresponding bit in the 64-bit destination mask only for the executing lane.",
    .amx_disposition = .not_selected,
    .amx_operation = "",
    .amx_contract_paths = &.{  },
    .amx_reason = "AMX is not a wave-mask backend; lane comparison results must be merged into the scalar destination mask.",
    .fallback = "Refuse this lowering and retain the existing compatibility path until its source-specific semantics are implemented.",
    .source_contract_path = "ISA/AMD/RDNA1/CMP/V_CMP_GT_F32_E64.inc",
    .mapping_contract_path = "ISA/ARM64/NEON/AMD/RDNA1/CMP/V_CMP_GT_F32_E64.inc",
    .mapping_contract = @embedFile("../../../../../NEON/AMD/RDNA1/CMP/V_CMP_GT_F32_E64.inc"),
};
