pub const name = "V_XNOR_B32";
pub const family = "VOP2";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x01e;
pub const source = @embedFile("../../LOGICAL_XNOR/V_XNOR_B32.inc");
pub const lowering = "alu_compute_msl_v1";
