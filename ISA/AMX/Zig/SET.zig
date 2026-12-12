//! Typed mirror of the SET AMX instruction contract.

pub const name = "SET";
pub const family = "CONTROL";
pub const opcode: u5 = 17;
pub const source = @embedFile("../CONTROL/SET.inc");
pub const form_ids = [_][]const u8{"activate_zero_state"};
pub const form_count = form_ids.len;
