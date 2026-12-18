pub const name = "V_ASHRREV_I32";
pub const family = "VOP2";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x018;
pub const source = @embedFile("../../SHIFT/V_ASHRREV_I32.inc");
pub const lowering = "alu_compute_msl_v1";
