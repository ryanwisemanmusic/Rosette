//! Typed mirror of the FMA64 AMX instruction contract.

pub const name = "FMA64";
pub const family = "ARITHMETIC";
pub const opcode: u5 = 10;
pub const source = @embedFile("../ARITHMETIC/FMA64.inc");
pub const form_ids = [_][]const u8{ "fma64_matrix_outer_product", "fma64_vector_pointwise", "fma64_product_only", "fma64_x_plus_z", "fma64_x_only", "fma64_y_plus_z", "fma64_y_only", "fma64_z_only", "fma64_zero" };
pub const form_count = form_ids.len;
