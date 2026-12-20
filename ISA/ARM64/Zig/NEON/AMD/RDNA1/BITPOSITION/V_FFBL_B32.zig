//! ARM64 mapping contract for AMD RDNA1 V_FFBL_B32.
//! This record does not emit or execute a host instruction sequence.

const schema = @import("../../../../mapping.zig");

pub const rdna_instruction = "V_FFBL_B32";
pub const source_profile = "gfx10_1";

pub const mapping = schema.InstructionMapping{
    .source_instruction = rdna_instruction,
    .source_family = "VOP1",
    .source_opcode = "0x03a",
    .source_profile = "gfx10_1",
    .source_encoding = "word[31:25]=0b0111111, opcode=word[16:9], VDST=word[24:17], SRC0=word[8:0]",
    .source_operands = &.{ "VDST:u8", "SRC0:u9" },
    .source_reads = &.{ "SRC0" },
    .source_writes = &.{ "VDST" },
    .source_side_effects = &.{  },
    .source_semantic = "Return the bit-scan-low result for SRC0.",
    .backend = .neon,
    .kind = .neon_sequence,
    .target_operations = &.{ "RBIT Vtmp.16B, Vsrc.16B",
    "REV32 Vtmp.16B, Vtmp.16B",
    "CLZ Vdst.4S, Vtmp.4S",
    "select 0xffffffff when the CLZ result is 32" },
    .mapping_references = &.{ "https://gpuopen.com/wp-content/uploads/2019/08/RDNA_Shader_ISA_5August2019.pdf",
    "https://documentation-service.arm.com/static/6245c734b059dc5ff9a8bdab" },
    .preconditions = &.{ "Map each AMD wave lane to the same 32-bit element in the staged ARM64 vector stream.",
    "Apply the AMD EXEC active-lane mask before committing destination lanes; preserve inactive destination lanes where the source instruction is predicated.",
    "The contract describes a translation choice only; it does not enable GPU-to-CPU dispatch.",
    "This record is a source-specific ARM64 mapping contract; it does not activate a native execution path." },
    .semantic_gaps = &.{ "The zero-input correction is required; raw CLZ(0) returns 32 rather than the AMD all-ones sentinel." },
    .target_semantic = "Return the least-significant set-bit index per 32-bit lane; zero input produces 0xffffffff.",
    .amx_disposition = .not_selected,
    .amx_operation = "",
    .amx_contract_paths = &.{  },
    .amx_reason = "A scalar bit-scan is more direct and exact on NEON than on the AMX tile datapath.",
    .fallback = "Refuse this lowering and retain the existing compatibility path until its source-specific semantics are implemented.",
    .source_contract_path = "ISA/AMD/RDNA1/BITPOSITION/V_FFBL_B32.inc",
    .mapping_contract_path = "ISA/ARM64/NEON/AMD/RDNA1/BITPOSITION/V_FFBL_B32.inc",
    .mapping_contract = @embedFile("../../../../../NEON/AMD/RDNA1/BITPOSITION/V_FFBL_B32.inc"),
};
