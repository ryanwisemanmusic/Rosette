pub const name = "V_MAC_F32";
pub const family = "VOP2";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x01f;
pub const source = @embedFile("../../FUSED/V_MAC_F32.inc");
pub const lowering = "compute_conformance_msl";
