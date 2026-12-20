//! ARM64 mapping contract for AMD RDNA1 V_CMPX_NE_U64.
//! This record does not emit or execute a host instruction sequence.

const schema = @import("../../../../mapping.zig");

pub const rdna_instruction = "V_CMPX_NE_U64";
pub const source_profile = "gfx10_1";
pub const source_value_type = "u64";
pub const source_predicate = "not_equal";
pub const source_mask_destination = "exec";

pub const mapping = schema.InstructionMapping{
    .source_instruction = rdna_instruction,
    .source_family = "VOPC",
    .source_opcode = "0x0f5",
    .source_profile = "gfx10_1",
    .source_encoding = "word[31:25]=0b111110, OP=word[24:17], SRC1=word[16:9], SRC0=word[8:0]",
    .source_operands = &.{ "SRC0:u9 (unsigned u64 operand selected by the encoded operand class; VGPR encoding uses a register pair)", "SRC1:u8 (VGPR register-pair index carrying unsigned u64)" },
    .source_reads = &.{ "SRC0", "SRC1", "EXEC" },
    .source_writes = &.{ "EXEC" },
    .source_side_effects = &.{ "active_wave_mask_update" },
    .source_semantic = "EXEC[lane] = S0 <> S1; sources are unsigned u64 values.",
    .source_value_type = "u64",
    .source_predicate = "not_equal",
    .source_mask_destination = "exec",
    .backend = .neon,
    .kind = .neon_sequence,
    .target_operations = &.{ "CMEQ Vpred.2D, Vs0.2D, Vs1.2D",
    "NOT Vpred.16B, Vpred.16B",
    "ROSETTE_PACK_LANE_PREDICATES_TO_EXEC(Vpred.2D, wave_width, lane_order)" },
    .mapping_references = &.{ "https://gpuopen.com/wp-content/uploads/2019/08/RDNA_Shader_ISA_5August2019.pdf",
    "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab" },
    .preconditions = &.{ "Use the signed or unsigned compare operation matching the source value type; do not infer signedness from register bits.",
    "Preserve the source integer width and lane order, including 64-bit VGPR pairs.",
    "Pack predicates using the exact wave width and source lane order for EXEC.",
    "For floating-point comparisons, preserve the source FP mode and unordered/NaN behavior exactly.",
    "Update EXEC by intersecting the predicate with the prior active-lane mask; never reactivate an inactive lane.",
    "Stage each source wave lane into an ARM64 vector element with the same width and numeric interpretation.",
    "Respect the incoming active-lane mask before committing each comparison result.",
    "This mapping describes a translation choice only; it does not enable GPU-to-CPU dispatch.",
    "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path." },
    .semantic_gaps = &.{ "The mapping is a contract only; source modifiers, full wave execution state, mask packing, and differential validation remain unimplemented." },
    .target_semantic = "Compute the not_equal u64 predicate per staged lane, generate all-one/zero lane predicates, then pack lanes into EXEC in source lane order.",
    .amx_disposition = .not_selected,
    .amx_operation = "",
    .amx_contract_paths = &.{  },
    .amx_reason = "Lane-wise comparisons and numeric-class tests use NEON compare or bit-classification operations; AMX tile arithmetic has no direct predicate-mask lowering.",
    .fallback = "Keep this source instruction unlowered until all comparison semantics, source modifiers, wave masks, and differential checks are implemented.",
    .source_contract_path = "ISA/AMD/RDNA1/CMP/V_CMPX_NE_U64.inc",
    .mapping_contract_path = "ISA/ARM64/NEON/AMD/RDNA1/CMP/V_CMPX_NE_U64.inc",
    .mapping_contract = @embedFile("../../../../../NEON/AMD/RDNA1/CMP/V_CMPX_NE_U64.inc"),
};
