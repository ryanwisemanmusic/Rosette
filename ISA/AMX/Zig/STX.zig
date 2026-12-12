//! Typed mirror of the STX AMX instruction contract.

pub const name = "STX";
pub const family = "MEMORY";
pub const opcode: u5 = 2;
pub const source = @embedFile("../MEMORY/STX.inc");
pub const form_ids = [_][]const u8{ "single_64_byte_register", "multiple_128_byte_pair" };
pub const form_count = form_ids.len;
