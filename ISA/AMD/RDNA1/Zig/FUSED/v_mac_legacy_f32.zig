pub const name = "V_MAC_LEGACY_F32";
pub const family = "VOP2";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x006;
pub const source = @embedFile("../../FUSED/V_MAC_LEGACY_F32.inc");
pub const lowering = "decoder_only";
