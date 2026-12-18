//! RDNA2 (GFX10.3) ISA source-contract registry root.

pub const schema = @import("Zig/root.zig");

test "all canonical RDNA2 VOP3P contracts are registered" {
    try @import("std").testing.expectEqual(@as(usize, 29), schema.vop3p_instruction_contracts.len);
}
