pub const name = "V_MAX3_F32";
pub const family = "VOP3A";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x154;
pub const source = @embedFile("../../MIN-MAX/V_MAX3_F32.inc");
pub const lowering = "decoder_only";
