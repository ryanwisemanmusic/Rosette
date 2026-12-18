pub const name = "V_MUL_LEGACY_F32";
pub const family = "VOP2";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x007;
pub const source = @embedFile("../../MUL/V_MUL_LEGACY_F32.inc");
pub const lowering = "decoder_only";
