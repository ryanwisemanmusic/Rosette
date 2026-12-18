pub const name = "V_FFBL_B32";
pub const family = "VOP1";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x03a;
pub const source = @embedFile("../../BITPOSITION/V_FFBL_B32.inc");
pub const lowering = "decoder_only";
