pub const name = "V_RSQ_F32";
pub const family = "VOP1";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x02e;
pub const source = @embedFile("../../SQUARE_ROOT/V_RSQ_F32.inc");
pub const lowering = "decoder_only";
