//! Typed mirror of the EXTRX AMX instruction contract.

pub const name = "EXTRX";
pub const family = "DATA_MOVEMENT";
pub const opcode: u5 = 8;
pub const source = @embedFile("../DATA_MOVEMENT/EXTRX.inc");
pub const form_ids = [_][]const u8{"copy_y_register_to_x"};
pub const form_count = form_ids.len;
