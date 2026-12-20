//! ARM64 mapping contract for AMD RDNA1 V_CMPX_CLASS_F16.
//! This record does not emit or execute a host instruction sequence.

const schema = @import("../../../../mapping.zig");

pub const rdna_instruction = "V_CMPX_CLASS_F16";
pub const source_profile = "gfx10_1";
pub const source_value_type = "f16";
pub const source_predicate = "class";
pub const source_mask_destination = "exec";

pub const mapping = schema.InstructionMapping{
    .source_instruction = rdna_instruction,
    .source_family = "VOPC",
    .source_opcode = "0x09f",
    .source_profile = "gfx10_1",
    .source_encoding = "word[31:25]=0b111110, OP=word[24:17], SRC1=word[16:9], SRC0=word[8:0]",
    .source_operands = &.{ "SRC0:u9 (IEEE-754 binary16 operand selected by the encoded operand class)", "SRC1:u8 (VGPR numeric-class mask operand; low ten bits select classes)" },
    .source_reads = &.{ "SRC0", "SRC1", "EXEC" },
    .source_writes = &.{ "EXEC" },
    .source_side_effects = &.{ "active_wave_mask_update" },
    .source_semantic = "EXEC[lane] = any class selected by SRC1 bits [9:0] matches SRC0: bit 0 signaling NaN, 1 quiet NaN, 2 negative infinity, 3 negative normal, 4 negative denormal, 5 negative zero, 6 positive zero, 7 positive denormal, 8 positive normal, 9 positive infinity.",
    .source_value_type = "f16",
    .source_predicate = "class",
    .source_mask_destination = "exec",
    .backend = .neon,
    .kind = .neon_sequence,
    .target_operations = &.{ "ROSETTE_FP_CLASS_MASK_TO_PREDICATES_F16(Vpred.8H, Vs0.8H, Vs1.class_mask)",
    "ROSETTE_PACK_LANE_PREDICATES_TO_EXEC(Vpred.8H, wave_width, lane_order)" },
    .mapping_references = &.{ "https://gpuopen.com/wp-content/uploads/2019/08/RDNA_Shader_ISA_5August2019.pdf",
    "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab" },
    .preconditions = &.{ "Implement all ten numeric classes from source bit patterns, including signaling/quiet NaNs, signed zeros, denormals, normals, and infinities.",
    "Preserve the distinction between F16, F32, and F64 source encodings when classifying bit patterns.",
    "Pack predicates using the exact wave width and source lane order for EXEC.",
    "Update EXEC by intersecting the predicate with the prior active-lane mask; never reactivate an inactive lane.",
    "Require ARM64 AdvSIMD FP16 support or route through a semantically equivalent compatibility helper.",
    "Stage each source wave lane into an ARM64 vector element with the same width and numeric interpretation.",
    "Respect the incoming active-lane mask before committing each comparison result.",
    "This mapping describes a translation choice only; it does not enable GPU-to-CPU dispatch.",
    "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path." },
    .semantic_gaps = &.{ "Numeric-class helpers, source-bit preservation, and wave-mask packing are not executable in this mapping catalog.",
    "No source-vs-host differential oracle covers signaling NaNs, denormals, or signed zero for this operation." },
    .target_semantic = "Classify each source lane using the ten AMD numeric-class bits, then pack matching lanes into the EXEC mask in source lane order. The helper is a required semantic operation, not a native ARM instruction.",
    .amx_disposition = .not_selected,
    .amx_operation = "",
    .amx_contract_paths = &.{  },
    .amx_reason = "Lane-wise comparisons and numeric-class tests use NEON compare or bit-classification operations; AMX tile arithmetic has no direct predicate-mask lowering.",
    .fallback = "Keep this source instruction unlowered until all comparison semantics, source modifiers, wave masks, and differential checks are implemented.",
    .source_contract_path = "ISA/AMD/RDNA1/CMP/V_CMPX_CLASS_F16.inc",
    .mapping_contract_path = "ISA/ARM64/NEON/AMD/RDNA1/CMP/V_CMPX_CLASS_F16.inc",
    .mapping_contract = @embedFile("../../../../../NEON/AMD/RDNA1/CMP/V_CMPX_CLASS_F16.inc"),
};
