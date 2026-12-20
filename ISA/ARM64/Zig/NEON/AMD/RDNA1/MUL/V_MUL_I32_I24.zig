//! ARM64 mapping contract for AMD RDNA1 V_MUL_I32_I24.
//! This record does not emit or execute a host instruction sequence.

const schema = @import("../../../../mapping.zig");

pub const rdna_instruction = "V_MUL_I32_I24";
pub const source_profile = "gfx10_1";

pub const mapping = schema.InstructionMapping{
    .source_instruction = rdna_instruction,
    .source_family = "VOP2",
    .source_opcode = "0x009",
    .source_profile = "gfx10_1",
    .source_encoding = "word[31]=0, opcode=word[30:25] (<0x3e), VDST=word[24:17], SRC1=word[16:9], SRC0=word[8:0]",
    .source_operands = &.{ "VDST:u8", "SRC0:u9", "SRC1:u8" },
    .source_reads = &.{ "SRC0", "SRC1" },
    .source_writes = &.{ "VDST" },
    .source_side_effects = &.{  },
    .source_semantic = "VDST receives the low 32 bits of the product of signed low-24-bit SRC0 and SRC1.",
    .backend = .neon,
    .kind = .neon_sequence,
    .target_operations = &.{ "SHL Vx.4S, VSRC0.4S, #8",
    "SSHR Vx.4S, Vx.4S, #8",
    "SHL Vy.4S, VSRC1.4S, #8",
    "SSHR Vy.4S, Vy.4S, #8",
    "MUL Vdst.4S, Vx.4S, Vy.4S" },
    .mapping_references = &.{ "https://gpuopen.com/wp-content/uploads/2019/08/RDNA_Shader_ISA_5August2019.pdf",
    "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab" },
    .preconditions = &.{ "Map each AMD wave lane to the same 32-bit element in the staged ARM64 vector stream.",
    "Apply the AMD EXEC active-lane mask before committing destination lanes; preserve inactive destination lanes where the source instruction is predicated.",
    "The contract describes a translation choice only; it does not enable GPU-to-CPU dispatch.",
    "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path." },
    .semantic_gaps = &.{ "The mapping assumes the source's documented signed low-24-bit operand interpretation; validate literal/register source expansion separately." },
    .target_semantic = "Sign-extend each low 24-bit operand, multiply as signed integers, and retain the low 32 result bits.",
    .amx_disposition = .not_selected,
    .amx_operation = "",
    .amx_contract_paths = &.{  },
    .amx_reason = "This is a narrow integer multiply with explicit 24-bit sign extension; NEON's 32-bit lane multiply is the natural route.",
    .fallback = "Refuse this lowering and retain the existing compatibility path until its source-specific semantics are implemented.",
    .source_contract_path = "ISA/AMD/RDNA1/MUL/V_MUL_I32_I24.inc",
    .mapping_contract_path = "ISA/ARM64/NEON/AMD/RDNA1/MUL/V_MUL_I32_I24.inc",
    .mapping_contract = @embedFile("../../../../../NEON/AMD/RDNA1/MUL/V_MUL_I32_I24.inc"),
};
