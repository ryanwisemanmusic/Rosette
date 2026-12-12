//! Typed mirror of the EXTRH AMX instruction contract.

pub const name = "EXTRH";
pub const family = "DATA_MOVEMENT";
pub const opcode: u5 = 8;
pub const source = @embedFile("../DATA_MOVEMENT/EXTRH.inc");
pub const form_ids = [_][]const u8{ "z_row_copy_to_x", "z_row_convert_to_x", "z_row_convert_to_y" };
pub const form_count = form_ids.len;
