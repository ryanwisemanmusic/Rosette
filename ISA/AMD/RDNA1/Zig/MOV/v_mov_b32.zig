pub const name = "V_MOV_B32";
pub const family = "VOP1";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x001;
pub const source = @embedFile("../../MOV/V_MOV_B32.inc");
pub const lowering = "alu_compute_msl_v1";
