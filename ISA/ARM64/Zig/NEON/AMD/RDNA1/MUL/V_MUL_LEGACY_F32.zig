//! ARM64 mapping contract for AMD RDNA1 V_MUL_LEGACY_F32.
//! This record does not emit or execute a host instruction sequence.

const schema = @import("../../../../mapping.zig");

pub const rdna_instruction = "V_MUL_LEGACY_F32";
pub const source_profile = "gfx10_1";

pub const mapping = schema.InstructionMapping{
    .source_instruction = rdna_instruction,
    .source_family = "VOP2",
    .source_opcode = "0x007",
    .source_profile = "gfx10_1",
    .source_encoding = "word[31]=0, opcode=word[30:25] (<0x3e), VDST=word[24:17], SRC1=word[16:9], SRC0=word[8:0]",
    .source_operands = &.{ "VDST:u8", "SRC0:u9", "SRC1:u8" },
    .source_reads = &.{ "SRC0", "SRC1" },
    .source_writes = &.{ "VDST" },
    .source_side_effects = &.{  },
    .source_semantic = "Legacy single-precision multiply form; exact denormal behavior depends on the active FP mode.",
    .backend = .compatibility_helper,
    .kind = .compatibility_helper,
    .target_operations = &.{ "gfx10_1_mul_legacy_f32(src0, src1, guest_fp_mode)" },
    .mapping_references = &.{ "https://gpuopen.com/wp-content/uploads/2019/08/RDNA_Shader_ISA_5August2019.pdf",
    "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab" },
    .preconditions = &.{ "Map each AMD wave lane to the same 32-bit element in the staged ARM64 vector stream.",
    "Apply the AMD EXEC active-lane mask before committing destination lanes; preserve inactive destination lanes where the source instruction is predicated.",
    "The contract describes a translation choice only; it does not enable GPU-to-CPU dispatch.",
    "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path." },
    .semantic_gaps = &.{ "AArch64 FMUL is only a candidate when guest flush, NaN, and exception controls match the legacy source behavior." },
    .target_semantic = "Perform the legacy single-precision multiply with its RDNA1 denormal and rounding behavior.",
    .amx_disposition = .not_selected,
    .amx_operation = "",
    .amx_contract_paths = &.{  },
    .amx_reason = "The AMX FMA product form is not selected until its FP behavior is proven equal to the legacy opcode.",
    .fallback = "Refuse this lowering and retain the existing compatibility path until its source-specific semantics are implemented.",
    .source_contract_path = "ISA/AMD/RDNA1/MUL/V_MUL_LEGACY_F32.inc",
    .mapping_contract_path = "ISA/ARM64/NEON/AMD/RDNA1/MUL/V_MUL_LEGACY_F32.inc",
    .mapping_contract = @embedFile("../../../../../NEON/AMD/RDNA1/MUL/V_MUL_LEGACY_F32.inc"),
};
