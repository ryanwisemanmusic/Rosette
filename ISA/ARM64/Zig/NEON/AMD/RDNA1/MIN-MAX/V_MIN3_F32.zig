//! ARM64 mapping contract for AMD RDNA1 V_MIN3_F32.
//! This record does not emit or execute a host instruction sequence.

const schema = @import("../../../../mapping.zig");

pub const rdna_instruction = "V_MIN3_F32";
pub const source_profile = "gfx10_1";

pub const mapping = schema.InstructionMapping{
    .source_instruction = rdna_instruction,
    .source_family = "VOP3A",
    .source_opcode = "0x151",
    .source_profile = "gfx10_1",
    .source_encoding = "word[31:26]=0b110101, opcode=word[25:16], VDST=word[7:0], operand fields in word 1",
    .source_operands = &.{ "VDST:u8", "SRC0:u9", "SRC1:u9", "SRC2:u9", "source modifiers" },
    .source_reads = &.{ "SRC0", "SRC1", "SRC2" },
    .source_writes = &.{ "VDST" },
    .source_side_effects = &.{  },
    .source_semantic = "Three-source single-precision minimum with RDNA1 NaN and modifier behavior.",
    .backend = .compatibility_helper,
    .kind = .compatibility_helper,
    .target_operations = &.{ "gfx10_1_min3_f32(src0_bits, src1_bits, src2_bits, guest_fp_mode)" },
    .mapping_references = &.{ "https://gpuopen.com/wp-content/uploads/2019/08/RDNA_Shader_ISA_5August2019.pdf",
    "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab" },
    .preconditions = &.{ "Map each AMD wave lane to the same 32-bit element in the staged ARM64 vector stream.",
    "Apply the AMD EXEC active-lane mask before committing destination lanes; preserve inactive destination lanes where the source instruction is predicated.",
    "The contract describes a translation choice only; it does not enable GPU-to-CPU dispatch.",
    "Apply VOP3A source and output modifiers before or after selection in the source-defined order.",
    "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path." },
    .semantic_gaps = &.{ "A chain of NEON FMIN instructions may change NaN propagation and signed-zero selection." },
    .target_semantic = "Select the source-defined minimum of three f32 values while preserving RDNA1 modifier and NaN rules.",
    .amx_disposition = .not_selected,
    .amx_operation = "",
    .amx_contract_paths = &.{  },
    .amx_reason = "The AMX VECFP min mode is not a direct three-source RDNA MIN3 contract.",
    .fallback = "Refuse this lowering and retain the existing compatibility path until its source-specific semantics are implemented.",
    .source_contract_path = "ISA/AMD/RDNA1/MIN-MAX/V_MIN3_F32.inc",
    .mapping_contract_path = "ISA/ARM64/NEON/AMD/RDNA1/MIN-MAX/V_MIN3_F32.inc",
    .mapping_contract = @embedFile("../../../../../NEON/AMD/RDNA1/MIN-MAX/V_MIN3_F32.inc"),
};
