pub const name = "V_LOG_F32";
pub const family = "VOP1";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x027;
pub const source = @embedFile("../../ARITHMETIC/V_LOG_F32.inc");
pub const lowering = "decoder_only";
