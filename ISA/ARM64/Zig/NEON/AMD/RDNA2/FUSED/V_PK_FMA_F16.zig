//! ARM64 mapping contract for AMD RDNA2 V_PK_FMA_F16.
//! This record does not emit or execute a host instruction sequence.

const schema = @import("../../../../mapping.zig");

pub const rdna_instruction = "V_PK_FMA_F16";
pub const source_shape = "f16x2";
pub const source_count: u8 = 3;
pub const source_modifier_fields = &.{ "NEG_HI", "OP_SEL", "OP_SEL_HI2", "CLAMP", "OP_SEL_HI01", "NEG" };
pub const source_required_features = &.{  };
pub const source_profile = "gfx10_3";

pub const mapping = schema.InstructionMapping{
    .source_instruction = rdna_instruction,
    .source_family = "VOP3P",
    .source_opcode = "0x00e",
    .source_profile = "gfx10_3",
    .source_encoding = "word0[31:23]=0b110011001; OP=word0[22:16](u7); NEG_HI=word0[10:8]; OP_SEL=word0[13:11]; OP_SEL_HI2=word0[14]; CLAMP=word0[15]; VDST=word0[7:0]; word1 SRC0=bits[8:0], SRC1=bits[17:9], SRC2=bits[26:18], OP_SEL_HI01=bits[28:27], NEG=bits[31:29]",
    .source_operands = &.{ "VDST:u8 (VGPR destination)", "SRC0:u9 (source operand code)", "SRC1:u9 (source operand code)", "SRC2:u9 (source operand code)" },
    .source_reads = &.{ "SRC0", "SRC1", "SRC2" },
    .source_writes = &.{ "VDST" },
    .source_side_effects = &.{ "floating_point_mode_sensitive" },
    .source_semantic = "Compute a fused multiply-add independently for the low and high IEEE-754 binary16 lanes.",
    .source_shape = "f16x2",
    .source_count = 3,
    .source_modifier_fields = &.{ "NEG_HI", "OP_SEL", "OP_SEL_HI2", "CLAMP", "OP_SEL_HI01", "NEG" },
    .source_required_features = &.{  },
    .backend = .neon,
    .kind = .neon_sequence,
    .target_operations = &.{ "MOV Vdst.8H, Vs2.8H",
    "FMLA Vdst.8H, Vs0.8H, Vs1.8H" },
    .mapping_references = &.{ "https://www.amd.com/content/dam/amd/en/documents/radeon-tech-docs/instruction-set-architectures/rdna2-shader-instruction-set-architecture.pdf",
    "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab" },
    .preconditions = &.{ "Pack each guest lane as one 32-bit NEON lane, then reinterpret groups as adjacent halfwords; never mix the two halfwords belonging to different guest lanes.",
    "Apply the source instruction's OP_SEL and OP_SEL_HI selection before the mapped arithmetic; this direct form is valid only when the selected fields reduce to the listed operands.",
    "Require CLAMP=0 and no active NEG/NEG_HI modifiers for these direct forms; route other modifier combinations through a semantic helper.",
    "Preserve guest EXEC predication before committing each result lane.",
    "Require ARM64 AdvSIMD FP16 support and establish the guest rounding, denormal, NaN, and exception mode before use.",
    "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path." },
    .semantic_gaps = &.{ "This is a mapping contract, not emitted code. A register allocator and wave-lane staging ABI are not yet connected.",
    "Modifier variants and guest FP exception/denormal behavior are outside the direct sequence and must fall back until implemented.",
    "No bit-exact differential proof currently covers binary16 exceptional values or FP status flags." },
    .target_semantic = "Operate on the two packed halfwords carried in each guest 32-bit lane; the NEON vector groups guest lanes while preserving the paired-halfword layout.",
    .amx_disposition = .not_selected,
    .amx_operation = "",
    .amx_contract_paths = &.{  },
    .amx_reason = "The current AMX plan accepts only a restricted F32 FMA/FMS stream; it does not define packed halfword or VOP3P modifier behavior.",
    .fallback = "Refuse modifier variants or unsupported FP modes; preserve the decoded AMD instruction for a future exact helper path.",
    .source_contract_path = "ISA/AMD/RDNA2/FUSED/V_PK_FMA_F16.inc",
    .mapping_contract_path = "ISA/ARM64/NEON/AMD/RDNA2/FUSED/V_PK_FMA_F16.inc",
    .mapping_contract = @embedFile("../../../../../NEON/AMD/RDNA2/FUSED/V_PK_FMA_F16.inc"),
};
