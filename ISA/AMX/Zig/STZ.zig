//! Typed mirror of the STZ AMX instruction contract.

pub const name = "STZ";
pub const family = "MEMORY";
pub const opcode: u5 = 5;
pub const source = @embedFile("../MEMORY/STZ.inc");
pub const form_ids = [_][]const u8{ "single_64_byte_register", "multiple_128_byte_pair" };
pub const form_count = form_ids.len;
