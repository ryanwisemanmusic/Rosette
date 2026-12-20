//! ARM64 mapping contract for AMD RDNA1 V_CNDMASK_B32.
//! This record does not emit or execute a host instruction sequence.

const schema = @import("../../../../mapping.zig");

pub const rdna_instruction = "V_CNDMASK_B32";
pub const source_profile = "gfx10_1";

pub const mapping = schema.InstructionMapping{
    .source_instruction = rdna_instruction,
    .source_family = "VOP2",
    .source_opcode = "0x001",
    .source_profile = "gfx10_1",
    .source_encoding = "word[31]=0, opcode=word[30:25] (<0x3e), VDST=word[24:17], SRC1=word[16:9], SRC0=word[8:0]",
    .source_operands = &.{ "VDST:u8", "SRC0:u9", "SRC1:u8" },
    .source_reads = &.{ "SRC0", "SRC1" },
    .source_writes = &.{ "VDST" },
    .source_side_effects = &.{ "VCC" },
    .source_semantic = "Select SRC1 or SRC0 for each lane using VCC.",
    .backend = .neon,
    .kind = .neon_sequence,
    .target_operations = &.{ "expand the per-lane VCC bit to an all-zero/all-one 32-bit mask",
    "BSL Vdst.16B, Vsrc1.16B, Vsrc0.16B" },
    .mapping_references = &.{ "https://gpuopen.com/wp-content/uploads/2019/08/RDNA_Shader_ISA_5August2019.pdf",
    "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab" },
    .preconditions = &.{ "Map each AMD wave lane to the same 32-bit element in the staged ARM64 vector stream.",
    "Apply the AMD EXEC active-lane mask before committing destination lanes; preserve inactive destination lanes where the source instruction is predicated.",
    "The contract describes a translation choice only; it does not enable GPU-to-CPU dispatch.",
    "Materialize the wave VCC bit for each lane; BSL's mask bit selects SRC1 and clear bits select SRC0.",
    "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path." },
    .semantic_gaps = &.{ "Preserve the full wave VCC mask independently from the ARM64 SIMD predicate state." },
    .target_semantic = "Choose SRC1 where the lane's VCC bit is set and SRC0 otherwise.",
    .amx_disposition = .not_selected,
    .amx_operation = "",
    .amx_contract_paths = &.{  },
    .amx_reason = "VCC-driven lane selection is a NEON bit-select; AMX does not provide the required wave condition-code contract.",
    .fallback = "Refuse this lowering and retain the existing compatibility path until its source-specific semantics are implemented.",
    .source_contract_path = "ISA/AMD/RDNA1/SELECT/V_CNDMASK_B32.inc",
    .mapping_contract_path = "ISA/ARM64/NEON/AMD/RDNA1/SELECT/V_CNDMASK_B32.inc",
    .mapping_contract = @embedFile("../../../../../NEON/AMD/RDNA1/SELECT/V_CNDMASK_B32.inc"),
};
