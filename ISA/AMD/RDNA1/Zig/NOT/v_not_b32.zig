pub const name = "V_NOT_B32";
pub const family = "VOP1";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x037;
pub const source = @embedFile("../../NOT/V_NOT_B32.inc");
pub const lowering = "alu_compute_msl_v1";
