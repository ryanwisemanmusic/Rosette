//! Typed mirror of the LDZI AMX instruction contract.

pub const name = "LDZI";
pub const family = "MEMORY";
pub const opcode: u5 = 6;
pub const source = @embedFile("../MEMORY/LDZI.inc");
pub const form_ids = [_][]const u8{ "interleaved_left_half", "interleaved_right_half" };
pub const form_count = form_ids.len;
