pub const name = "V_EXP_F32";
pub const family = "VOP1";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x025;
pub const source = @embedFile("../../ARITHMETIC/V_EXP_F32.inc");
pub const lowering = "decoder_only";
