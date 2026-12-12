//! Typed mirror of the EXTRV AMX instruction contract.

pub const name = "EXTRV";
pub const family = "DATA_MOVEMENT";
pub const opcode: u5 = 9;
pub const source = @embedFile("../DATA_MOVEMENT/EXTRV.inc");
pub const form_ids = [_][]const u8{ "z_column_copy_to_y", "z_column_convert_to_x", "z_column_convert_to_y" };
pub const form_count = form_ids.len;
