//! Typed mirror of the VECFP AMX instruction contract.

pub const name = "VECFP";
pub const family = "VECTOR";
pub const opcode: u5 = 19;
pub const source = @embedFile("../VECTOR/VECFP.inc");
pub const form_ids = [_][]const u8{ "vector_alu", "indexed_load" };
pub const form_count = form_ids.len;
