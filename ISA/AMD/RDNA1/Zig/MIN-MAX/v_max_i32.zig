pub const name = "V_MAX_I32";
pub const family = "VOP2";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x012;
pub const source = @embedFile("../../MIN-MAX/V_MAX_I32.inc");
pub const lowering = "alu_compute_msl_v1";
