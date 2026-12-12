//! Typed mirror of the STY AMX instruction contract.

pub const name = "STY";
pub const family = "MEMORY";
pub const opcode: u5 = 3;
pub const source = @embedFile("../MEMORY/STY.inc");
pub const form_ids = [_][]const u8{ "single_64_byte_register", "multiple_128_byte_pair" };
pub const form_count = form_ids.len;
