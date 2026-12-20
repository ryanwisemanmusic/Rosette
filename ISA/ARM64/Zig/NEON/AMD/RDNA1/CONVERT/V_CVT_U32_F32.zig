//! ARM64 mapping contract for AMD RDNA1 V_CVT_U32_F32.
//! This record does not emit or execute a host instruction sequence.

const schema = @import("../../../../mapping.zig");

pub const rdna_instruction = "V_CVT_U32_F32";
pub const source_profile = "gfx10_1";

pub const mapping = schema.InstructionMapping{
    .source_instruction = rdna_instruction,
    .source_family = "VOP1",
    .source_opcode = "0x007",
    .source_profile = "gfx10_1",
    .source_encoding = "word[31:25]=0b0111111, opcode=word[16:9], VDST=word[24:17], SRC0=word[8:0]",
    .source_operands = &.{ "VDST:u8", "SRC0:u9" },
    .source_reads = &.{ "SRC0" },
    .source_writes = &.{ "VDST" },
    .source_side_effects = &.{  },
    .source_semantic = "Convert 32-bit floating point SRC0 to unsigned 32-bit integer using the instruction rounding contract.",
    .backend = .compatibility_helper,
    .kind = .compatibility_helper,
    .target_operations = &.{ "gfx10_1_cvt_u32_f32(source_bits, guest_fp_mode)" },
    .mapping_references = &.{ "https://gpuopen.com/wp-content/uploads/2019/08/RDNA_Shader_ISA_5August2019.pdf",
    "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab" },
    .preconditions = &.{ "Map each AMD wave lane to the same 32-bit element in the staged ARM64 vector stream.",
    "Apply the AMD EXEC active-lane mask before committing destination lanes; preserve inactive destination lanes where the source instruction is predicated.",
    "The contract describes a translation choice only; it does not enable GPU-to-CPU dispatch.",
    "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path." },
    .semantic_gaps = &.{ "The source contract does not yet encode enough per-mode conversion detail to select FCVTZU versus another rounding path safely." },
    .target_semantic = "Convert f32 to u32 with the exact RDNA1 rounding, saturation, NaN, infinity, and exception rules.",
    .amx_disposition = .not_selected,
    .amx_operation = "",
    .amx_contract_paths = &.{  },
    .amx_reason = "AMX FMA/FMS cannot represent a float-to-integer conversion.",
    .fallback = "Refuse this lowering and retain the existing compatibility path until its source-specific semantics are implemented.",
    .source_contract_path = "ISA/AMD/RDNA1/CONVERT/V_CVT_U32_F32.inc",
    .mapping_contract_path = "ISA/ARM64/NEON/AMD/RDNA1/CONVERT/V_CVT_U32_F32.inc",
    .mapping_contract = @embedFile("../../../../../NEON/AMD/RDNA1/CONVERT/V_CVT_U32_F32.inc"),
};
