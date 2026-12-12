//! Typed mirror of the MATFP AMX instruction contract.

pub const name = "MATFP";
pub const family = "MATRIX";
pub const opcode: u5 = 21;
pub const source = @embedFile("../MATRIX/MATFP.inc");
pub const form_ids = [_][]const u8{ "matrix_alu", "indexed_load" };
pub const form_count = form_ids.len;
