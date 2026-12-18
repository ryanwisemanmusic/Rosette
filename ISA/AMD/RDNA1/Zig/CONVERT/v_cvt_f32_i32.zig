pub const name = "V_CVT_F32_I32";
pub const family = "VOP1";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x005;
pub const source = @embedFile("../../CONVERT/V_CVT_F32_I32.inc");
pub const lowering = "decoder_only";
