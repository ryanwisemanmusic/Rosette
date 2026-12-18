pub const name = "V_COS_F32";
pub const family = "VOP1";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x036;
pub const source = @embedFile("../../TRIG/V_COS_F32.inc");
pub const lowering = "decoder_only";
