//! ARM64 mapping contract for AMD RDNA1 V_SAT_PK_U8_I16.
//! This record does not emit or execute a host instruction sequence.

const schema = @import("../../../../mapping.zig");

pub const rdna_instruction = "V_SAT_PK_U8_I16";
pub const source_profile = "gfx10_1";

pub const mapping = schema.InstructionMapping{
    .source_instruction = rdna_instruction,
    .source_family = "VOP1",
    .source_opcode = "0x062",
    .source_profile = "gfx10_1",
    .source_encoding = "word[31:25]=0b0111111, opcode=word[16:9], VDST=word[24:17], SRC0=word[8:0]",
    .source_operands = &.{ "VDST:u8", "SRC0:u9" },
    .source_reads = &.{ "SRC0" },
    .source_writes = &.{ "VDST" },
    .source_side_effects = &.{  },
    .source_semantic = "Saturate and pack signed 16-bit SRC0 lanes to unsigned 8-bit lanes.",
    .backend = .compatibility_helper,
    .kind = .compatibility_helper,
    .target_operations = &.{ "gfx10_1_sat_pk_u8_i16(source_bits)" },
    .mapping_references = &.{ "https://gpuopen.com/wp-content/uploads/2019/08/RDNA_Shader_ISA_5August2019.pdf",
    "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab" },
    .preconditions = &.{ "Map each AMD wave lane to the same 32-bit element in the staged ARM64 vector stream.",
    "Apply the AMD EXEC active-lane mask before committing destination lanes; preserve inactive destination lanes where the source instruction is predicated.",
    "The contract describes a translation choice only; it does not enable GPU-to-CPU dispatch.",
    "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path." },
    .semantic_gaps = &.{ "SQXTUN is a candidate narrowing primitive, but destination packing, unused byte handling, and source lane arrangement must match the RDNA definition before it can replace the helper." },
    .target_semantic = "Saturate signed 16-bit source elements into unsigned 8-bit packed destination elements in the exact RDNA1 byte order.",
    .amx_disposition = .not_selected,
    .amx_operation = "",
    .amx_contract_paths = &.{  },
    .amx_reason = "AMX packed-width forms do not replace the required source-specific saturation and byte packing contract.",
    .fallback = "Refuse this lowering and retain the existing compatibility path until its source-specific semantics are implemented.",
    .source_contract_path = "ISA/AMD/RDNA1/PACK/V_SAT_PK_U8_I16.inc",
    .mapping_contract_path = "ISA/ARM64/NEON/AMD/RDNA1/PACK/V_SAT_PK_U8_I16.inc",
    .mapping_contract = @embedFile("../../../../../NEON/AMD/RDNA1/PACK/V_SAT_PK_U8_I16.inc"),
};
