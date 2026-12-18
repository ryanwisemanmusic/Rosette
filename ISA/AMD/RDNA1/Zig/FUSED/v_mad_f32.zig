pub const name = "V_MAD_F32";
pub const family = "VOP3A";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x141;
pub const source = @embedFile("../../FUSED/V_MAD_F32.inc");
pub const lowering = "decoder_only";
