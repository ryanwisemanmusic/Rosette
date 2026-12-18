pub const name = "V_SAT_PK_U8_I16";
pub const family = "VOP1";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x062;
pub const source = @embedFile("../../PACK/V_SAT_PK_U8_I16.inc");
pub const lowering = "decoder_only";
