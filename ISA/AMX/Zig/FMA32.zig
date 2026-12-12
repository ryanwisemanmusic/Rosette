//! Typed mirror of the FMA32 AMX instruction contract.

pub const name = "FMA32";
pub const family = "ARITHMETIC";
pub const opcode: u5 = 12;
pub const source = @embedFile("../ARITHMETIC/FMA32.inc");
pub const form_ids = [_][]const u8{ "fma32_matrix_outer_product", "fma32_vector_pointwise", "fma32_product_only", "fma32_x_plus_z", "fma32_x_only", "fma32_y_plus_z", "fma32_y_only", "fma32_z_only", "fma32_zero" };
pub const form_count = form_ids.len;
