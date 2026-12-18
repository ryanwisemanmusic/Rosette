pub const name = "V_LSHL_ADD_U32";
pub const family = "VOP3A";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x346;
pub const source = @embedFile("../../SHIFT/V_LSHL_ADD_U32.inc");
pub const lowering = "decoder_only";
