pub const name = "V_SIN_F32";
pub const family = "VOP1";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x035;
pub const source = @embedFile("../../TRIG/V_SIN_F32.inc");
pub const lowering = "decoder_only";
