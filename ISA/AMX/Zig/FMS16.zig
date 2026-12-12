//! Typed mirror of the FMS16 AMX instruction contract.

pub const name = "FMS16";
pub const family = "ARITHMETIC";
pub const opcode: u5 = 16;
pub const source = @embedFile("../ARITHMETIC/FMS16.inc");
pub const form_ids = [_][]const u8{ "fms16_matrix_outer_product", "fms16_vector_pointwise", "fms16_product_only", "fms16_x_plus_z", "fms16_x_only", "fms16_y_plus_z", "fms16_y_only", "fms16_z_only", "fms16_zero" };
pub const form_count = form_ids.len;
