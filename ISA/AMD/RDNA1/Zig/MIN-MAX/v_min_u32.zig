pub const name = "V_MIN_U32";
pub const family = "VOP2";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x013;
pub const source = @embedFile("../../MIN-MAX/V_MIN_U32.inc");
pub const lowering = "alu_compute_msl_v1";
