//! Typed mirror of the VECINT AMX instruction contract.

pub const name = "VECINT";
pub const family = "VECTOR";
pub const opcode: u5 = 18;
pub const source = @embedFile("../VECTOR/VECINT.inc");
pub const form_ids = [_][]const u8{ "vector_alu", "indexed_load" };
pub const form_count = form_ids.len;
