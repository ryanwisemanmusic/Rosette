pub const name = "V_NOP";
pub const family = "VOP1";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x000;
pub const source = @embedFile("../../NOP/V_NOP.inc");
pub const lowering = "decoder_only";
