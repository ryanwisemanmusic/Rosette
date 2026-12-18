pub const name = "V_LSHL_OR_B32";
pub const family = "VOP3A";
pub const target_isa = "metal_msl";
pub const opcode: u16 = 0x36f;
pub const source = @embedFile("../../SHIFT/V_LSHL_OR_B32.inc");
pub const lowering = "compute_conformance_msl";
