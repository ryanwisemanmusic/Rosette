//! Typed mirror of the FMS64 AMX instruction contract.

pub const name = "FMS64";
pub const family = "ARITHMETIC";
pub const opcode: u5 = 11;
pub const source = @embedFile("../ARITHMETIC/FMS64.inc");
pub const form_ids = [_][]const u8{ "fms64_matrix_outer_product", "fms64_vector_pointwise", "fms64_product_only", "fms64_x_plus_z", "fms64_x_only", "fms64_y_plus_z", "fms64_y_only", "fms64_z_only", "fms64_zero" };
pub const form_count = form_ids.len;
