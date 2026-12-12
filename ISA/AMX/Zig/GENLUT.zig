//! Typed mirror of the GENLUT AMX instruction contract.

pub const name = "GENLUT";
pub const family = "LOOKUP";
pub const opcode: u5 = 22;
pub const source = @embedFile("../LOOKUP/GENLUT.inc");
pub const form_ids = [_][]const u8{ "generate_index_data", "indexed_lookup_load" };
pub const form_count = form_ids.len;
