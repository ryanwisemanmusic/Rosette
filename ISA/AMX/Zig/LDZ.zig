//! Typed mirror of the LDZ AMX instruction contract.

pub const name = "LDZ";
pub const family = "MEMORY";
pub const opcode: u5 = 4;
pub const source = @embedFile("../MEMORY/LDZ.inc");
pub const form_ids = [_][]const u8{ "single_64_byte_register", "multiple_128_byte_pair" };
pub const form_count = form_ids.len;
