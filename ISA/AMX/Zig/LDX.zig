//! Typed mirror of the LDX AMX instruction contract.

pub const name = "LDX";
pub const family = "MEMORY";
pub const opcode: u5 = 0;
pub const source = @embedFile("../MEMORY/LDX.inc");
pub const form_ids = [_][]const u8{ "single_64_byte_register", "multiple_register_transfer" };
pub const form_count = form_ids.len;
