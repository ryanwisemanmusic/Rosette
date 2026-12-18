pub const name = "V_FMAC_F32";
pub const family = "VOP2";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x02b;
pub const source = @embedFile("../../FUSED/V_FMAC_F32.inc");
pub const lowering = "decoder_only";
