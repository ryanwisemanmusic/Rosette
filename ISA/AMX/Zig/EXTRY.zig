//! Typed mirror of the EXTRY AMX instruction contract.

pub const name = "EXTRY";
pub const family = "DATA_MOVEMENT";
pub const opcode: u5 = 9;
pub const source = @embedFile("../DATA_MOVEMENT/EXTRY.inc");
pub const form_ids = [_][]const u8{"copy_x_register_to_y"};
pub const form_count = form_ids.len;
