pub const name = "V_MAX_F32";
pub const family = "VOP2";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x010;
pub const source = @embedFile("../../MIN-MAX/V_MAX_F32.inc");
pub const lowering = "decoder_only";
