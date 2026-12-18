pub const name = "V_SUBREV_F32";
pub const family = "VOP2";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x005;
pub const source = @embedFile("../../SUB/V_SUBREV_F32.inc");
pub const lowering = "decoder_only";
