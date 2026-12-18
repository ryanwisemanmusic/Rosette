pub const name = "V_ADD_F32";
pub const family = "VOP2";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x003;
pub const source = @embedFile("../../ADD/V_ADD_F32.inc");
pub const lowering = "decoder_only";
