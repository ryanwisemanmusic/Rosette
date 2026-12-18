pub const name = "V_SUB_NC_U32";
pub const family = "VOP2";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x026;
pub const source = @embedFile("../../SUB/V_SUB_NC_U32.inc");
pub const lowering = "alu_compute_msl_v1";
