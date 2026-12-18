pub const name = "V_FFBH_I32";
pub const family = "VOP1";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x03b;
pub const source = @embedFile("../../BITPOSITION/V_FFBH_I32.inc");
pub const lowering = "decoder_only";
