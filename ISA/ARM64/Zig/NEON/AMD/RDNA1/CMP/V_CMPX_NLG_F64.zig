//! ARM64 mapping contract for AMD RDNA1 V_CMPX_NLG_F64.
//! This record does not emit or execute a host instruction sequence.

const schema = @import("../../../../mapping.zig");

pub const rdna_instruction = "V_CMPX_NLG_F64";
pub const source_profile = "gfx10_1";
pub const source_value_type = "f64";
pub const source_predicate = "not_ordered_not_equal";
pub const source_mask_destination = "exec";

pub const mapping = schema.InstructionMapping{
    .source_instruction = rdna_instruction,
    .source_family = "VOPC",
    .source_opcode = "0x03a",
    .source_profile = "gfx10_1",
    .source_encoding = "word[31:25]=0b111110, OP=word[24:17], SRC1=word[16:9], SRC0=word[8:0]",
    .source_operands = &.{ "SRC0:u9 (IEEE-754 binary64 operand selected by the encoded operand class; VGPR encoding uses a register pair)", "SRC1:u8 (VGPR register-pair index carrying IEEE-754 binary64)" },
    .source_reads = &.{ "SRC0", "SRC1", "EXEC" },
    .source_writes = &.{ "EXEC" },
    .source_side_effects = &.{ "active_wave_mask_update" },
    .source_semantic = "EXEC[lane] = !(S0 <> S1); sources are IEEE-754 binary64 values.",
    .source_value_type = "f64",
    .source_predicate = "not_ordered_not_equal",
    .source_mask_destination = "exec",
    .backend = .neon,
    .kind = .neon_sequence,
    .target_operations = &.{ "FCMGT Vtmp0.2D, Vs0.2D, Vs1.2D",
    "FCMGT Vtmp1.2D, Vs1.2D, Vs0.2D",
    "ORR Vpred.16B, Vtmp0.16B, Vtmp1.16B",
    "NOT Vpred.16B, Vpred.16B",
    "ROSETTE_PACK_LANE_PREDICATES_TO_EXEC(Vpred.2D, wave_width, lane_order)" },
    .mapping_references = &.{ "https://gpuopen.com/wp-content/uploads/2019/08/RDNA_Shader_ISA_5August2019.pdf",
    "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab",
    "https://www.amd.com/content/dam/amd/en/documents/radeon-tech-docs/instruction-set-architectures/rdna2-shader-instruction-set-architecture.pdf" },
    .preconditions = &.{ "Use 2D floating-point lanes and preserve AMD wave width (32 or 64) and exact lane-to-bit mapping when packing predicates.",
    "Apply the source shader floating-point mode and NaN comparison rules; complementary predicates must preserve unordered behavior rather than being replaced by superficially similar ordered comparisons.",
    "For V_CMPX, preserve the architecture active-lane update behavior of EXEC; do not reactivate previously inactive lanes.",
    "ROSETTE_PACK_LANE_PREDICATES_TO_* is a required lane-mask packing helper, not an ARM instruction and not currently implemented by this contract.",
    "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path." },
    .semantic_gaps = &.{ "No differential test currently proves all IEEE-754 NaN, signaling-NaN, denormal, FP exception-state, and wave-mask edge cases against RDNA1.",
    "The lane-predicate packing helper and full wave execution state are not implemented by this record." },
    .target_semantic = "Compute the not_ordered_not_equal F64 predicate independently for each staged lane, produce a 64-bit all-ones or zero lane predicate, then pack lane results into the EXEC wave mask in source lane order.",
    .amx_disposition = .not_selected,
    .amx_operation = "",
    .amx_contract_paths = &.{  },
    .amx_reason = "AMX is not an appropriate direct lowering for lane-wise floating-point predicates; AdvSIMD compare operations match the vector-lane operation shape, with explicit wave-mask packing.",
    .fallback = "Do not emit this mapping until lane-mask packing, active-lane semantics, floating-point mode, and differential tests are implemented; otherwise retain the unlowered AMD instruction.",
    .source_contract_path = "ISA/AMD/RDNA1/CMP/V_CMPX_NLG_F64.inc",
    .mapping_contract_path = "ISA/ARM64/NEON/AMD/RDNA1/CMP/V_CMPX_NLG_F64.inc",
    .mapping_contract = @embedFile("../../../../../NEON/AMD/RDNA1/CMP/V_CMPX_NLG_F64.inc"),
};
