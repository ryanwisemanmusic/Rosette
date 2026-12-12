//! Typed mirror of the LDY AMX instruction contract.

pub const name = "LDY";
pub const family = "MEMORY";
pub const opcode: u5 = 1;
pub const source = @embedFile("../MEMORY/LDY.inc");
pub const form_ids = [_][]const u8{ "single_64_byte_register", "multiple_register_transfer" };
pub const form_count = form_ids.len;
