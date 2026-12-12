//! Typed mirror of the MAC16 AMX instruction contract.

pub const name = "MAC16";
pub const family = "ARITHMETIC";
pub const opcode: u5 = 14;
pub const source = @embedFile("../ARITHMETIC/MAC16.inc");
pub const form_ids = [_][]const u8{ "mac16_matrix_integer_outer_product", "mac16_vector_integer_pointwise", "mac16_product_only", "mac16_x_plus_z", "mac16_x_only", "mac16_y_plus_z", "mac16_y_only", "mac16_z_only", "mac16_zero" };
pub const form_count = form_ids.len;
