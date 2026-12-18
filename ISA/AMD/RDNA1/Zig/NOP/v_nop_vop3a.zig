pub const name = "V_NOP";
pub const family = "VOP3A";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x180;
pub const source = @embedFile("../../NOP/V_NOP_VOP3A.inc");
pub const lowering = "alu_compute_msl_v1";
