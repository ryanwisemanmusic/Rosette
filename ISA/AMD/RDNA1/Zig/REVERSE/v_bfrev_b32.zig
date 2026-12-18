pub const name = "V_BFREV_B32";
pub const family = "VOP1";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x038;
pub const source = @embedFile("../../REVERSE/V_BFREV_B32.inc");
pub const lowering = "decoder_only";
