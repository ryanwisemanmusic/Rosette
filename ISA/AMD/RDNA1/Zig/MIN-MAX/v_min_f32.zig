pub const name = "V_MIN_F32";
pub const family = "VOP2";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x00f;
pub const source = @embedFile("../../MIN-MAX/V_MIN_F32.inc");
pub const lowering = "decoder_only";
