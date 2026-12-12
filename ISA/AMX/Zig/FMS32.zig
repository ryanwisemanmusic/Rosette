//! Typed mirror of the FMS32 AMX instruction contract.

pub const name = "FMS32";
pub const family = "ARITHMETIC";
pub const opcode: u5 = 13;
pub const source = @embedFile("../ARITHMETIC/FMS32.inc");
pub const form_ids = [_][]const u8{ "fms32_matrix_outer_product", "fms32_vector_pointwise", "fms32_product_only", "fms32_x_plus_z", "fms32_x_only", "fms32_y_plus_z", "fms32_y_only", "fms32_z_only", "fms32_zero" };
pub const form_count = form_ids.len;
