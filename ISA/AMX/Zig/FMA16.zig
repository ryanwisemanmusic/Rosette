//! Typed mirror of the FMA16 AMX instruction contract.

pub const name = "FMA16";
pub const family = "ARITHMETIC";
pub const opcode: u5 = 15;
pub const source = @embedFile("../ARITHMETIC/FMA16.inc");
pub const form_ids = [_][]const u8{ "fma16_matrix_outer_product", "fma16_vector_pointwise", "fma16_product_only", "fma16_x_plus_z", "fma16_x_only", "fma16_y_plus_z", "fma16_y_only", "fma16_z_only", "fma16_zero" };
pub const form_count = form_ids.len;
