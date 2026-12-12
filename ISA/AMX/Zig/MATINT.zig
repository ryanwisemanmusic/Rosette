//! Typed mirror of the MATINT AMX instruction contract.

pub const name = "MATINT";
pub const family = "MATRIX";
pub const opcode: u5 = 20;
pub const source = @embedFile("../MATRIX/MATINT.inc");
pub const form_ids = [_][]const u8{ "matrix_alu", "indexed_load" };
pub const form_count = form_ids.len;
