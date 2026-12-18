pub const name = "V_CVT_I32_F32";
pub const family = "VOP1";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x008;
pub const source = @embedFile("../../CONVERT/V_CVT_I32_F32.inc");
pub const lowering = "decoder_only";
