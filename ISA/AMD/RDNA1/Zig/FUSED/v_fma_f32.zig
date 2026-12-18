pub const name = "V_FMA_F32";
pub const family = "VOP3A";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x14b;
pub const source = @embedFile("../../FUSED/V_FMA_F32.inc");
pub const lowering = "decoder_only";
