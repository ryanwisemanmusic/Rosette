//! Typed mirror of the STZI AMX instruction contract.

pub const name = "STZI";
pub const family = "MEMORY";
pub const opcode: u5 = 7;
pub const source = @embedFile("../MEMORY/STZI.inc");
pub const form_ids = [_][]const u8{ "interleaved_left_half", "interleaved_right_half" };
pub const form_count = form_ids.len;
