//! ARM64 mapping contract for AMD RDNA2 V_DOT2_F32_F16.
//! This record does not emit or execute a host instruction sequence.

const schema = @import("../../../../mapping.zig");

pub const rdna_instruction = "V_DOT2_F32_F16";
pub const source_shape = "f16x2_to_f32";
pub const source_count: u8 = 3;
pub const source_modifier_fields = &.{ "NEG_HI", "OP_SEL", "OP_SEL_HI2", "CLAMP", "OP_SEL_HI01", "NEG" };
pub const source_required_features = &.{ "dot2_instructions" };
pub const source_profile = "gfx10_3";

pub const mapping = schema.InstructionMapping{
    .source_instruction = rdna_instruction,
    .source_family = "VOP3P",
    .source_opcode = "0x013",
    .source_profile = "gfx10_3",
    .source_encoding = "word0[31:23]=0b110011001; OP=word0[22:16](u7); NEG_HI=word0[10:8]; OP_SEL=word0[13:11]; OP_SEL_HI2=word0[14]; CLAMP=word0[15]; VDST=word0[7:0]; word1 SRC0=bits[8:0], SRC1=bits[17:9], SRC2=bits[26:18], OP_SEL_HI01=bits[28:27], NEG=bits[31:29]",
    .source_operands = &.{ "VDST:u8 (VGPR destination)", "SRC0:u9 (source operand code)", "SRC1:u9 (source operand code)", "SRC2:u9 (source operand code)" },
    .source_reads = &.{ "SRC0", "SRC1", "SRC2" },
    .source_writes = &.{ "VDST" },
    .source_side_effects = &.{ "floating_point_mode_sensitive" },
    .source_semantic = "Multiply the two corresponding packed binary16 pairs, sum the products, then add the binary32 accumulator in source-defined floating-point order.",
    .source_shape = "f16x2_to_f32",
    .source_count = 3,
    .source_modifier_fields = &.{ "NEG_HI", "OP_SEL", "OP_SEL_HI2", "CLAMP", "OP_SEL_HI01", "NEG" },
    .source_required_features = &.{ "dot2_instructions" },
    .backend = .compatibility_helper,
    .kind = .compatibility_helper,
    .target_operations = &.{ "ROSETTE_DOT2_F32_F16_GUEST_FP_ORDER(Vdst, Vs0, Vs1, Vs2)" },
    .mapping_references = &.{ "https://www.amd.com/content/dam/amd/en/documents/radeon-tech-docs/instruction-set-architectures/rdna2-shader-instruction-set-architecture.pdf",
    "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab" },
    .preconditions = &.{ "Treat each guest wave lane's packed 32-bit source as independent from adjacent guest lanes.",
    "Decode and apply all OP_SEL, OP_SEL_HI, NEG, NEG_HI, and CLAMP fields according to the source opcode's exact modifier applicability.",
    "Preserve guest EXEC predication, destination partial-write behavior, and source lane order.",
    "For floating-point operations, use the guest rounding, denormal, NaN, signed-zero, and exception rules.",
    "This per-instruction helper name is a contract only; it is not implemented or dispatched by the current translator.",
    "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path." },
    .semantic_gaps = &.{ "The listed helper/sequence has not been implemented or differentially validated against AMD's GFX10 profile.",
    "Feature-gated NEON dot instructions may be used only after runtime CPU-feature checks; scalar/vector fallback semantics must remain identical." },
    .target_semantic = "Multiply the two corresponding packed binary16 pairs, sum the products, then add the binary32 accumulator in source-defined floating-point order.",
    .amx_disposition = .not_selected,
    .amx_operation = "",
    .amx_contract_paths = &.{  },
    .amx_reason = "No source-exact AMX plan currently covers this packed operation, its reductions, or modifier fields.",
    .fallback = "Keep the AMD instruction unlowered until the named helper implements every modifier and edge case, then validate against a source ISA oracle.",
    .source_contract_path = "ISA/AMD/RDNA2/DOT_PRODUCT/V_DOT2_F32_F16.inc",
    .mapping_contract_path = "ISA/ARM64/NEON/AMD/RDNA2/DOT_PRODUCT/V_DOT2_F32_F16.inc",
    .mapping_contract = @embedFile("../../../../../NEON/AMD/RDNA2/DOT_PRODUCT/V_DOT2_F32_F16.inc"),
};
