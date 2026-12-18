pub const name = "V_LSHRREV_B32";
pub const family = "VOP2";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x016;
pub const source = @embedFile("../../SHIFT/V_LSHRREV_B32.inc");
pub const lowering = "alu_compute_msl_v1";
