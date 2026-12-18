pub const name = "V_MIN3_F32";
pub const family = "VOP3A";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x151;
pub const source = @embedFile("../../MIN-MAX/V_MIN3_F32.inc");
pub const lowering = "decoder_only";
