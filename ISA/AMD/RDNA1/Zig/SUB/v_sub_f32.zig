pub const name = "V_SUB_F32";
pub const family = "VOP2";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x004;
pub const source = @embedFile("../../SUB/V_SUB_F32.inc");
pub const lowering = "decoder_only";
