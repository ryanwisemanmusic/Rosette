pub const name = "V_MUL_I32_I24";
pub const family = "VOP2";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x009;
pub const source = @embedFile("../../MUL/V_MUL_I32_I24.inc");
pub const lowering = "alu_compute_msl_v1";
