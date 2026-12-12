//! Typed mirror of the CLR AMX instruction contract.

pub const name = "CLR";
pub const family = "CONTROL";
pub const opcode: u5 = 17;
pub const source = @embedFile("../CONTROL/CLR.inc");
pub const form_ids = [_][]const u8{"clear_release_state"};
pub const form_count = form_ids.len;
