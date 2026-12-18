pub const name = "V_READFIRSTLANE_B32";
pub const family = "VOP1";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x002;
pub const source = @embedFile("../../BROADCAST/V_READFIRSTLANE_B32.inc");
pub const lowering = "alu_compute_msl_simd32_v1";
