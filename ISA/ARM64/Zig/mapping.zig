//! Shared typed schema for AMD RDNA1 and RDNA2 to ARM64 mapping records.

pub const Backend = enum {
    amx,
    neon,
    compatibility_helper,
    none,
};

pub const Kind = enum {
    amx_symbolic_plan,
    neon_instruction,
    neon_sequence,
    compatibility_helper,
    no_operation,
};

pub const AmxDisposition = enum {
    selected_bounded_plan,
    not_selected,
    not_applicable,
};

pub const InstructionMapping = struct {
    source_instruction: []const u8,
    source_profile: []const u8 = "",
    source_family: []const u8,
    source_opcode: []const u8,
    source_encoding: []const u8 = "",
    source_operands: []const []const u8 = &.{},
    source_reads: []const []const u8 = &.{},
    source_writes: []const []const u8 = &.{},
    source_side_effects: []const []const u8 = &.{},
    source_semantic: []const u8 = "",
    source_value_type: []const u8 = "",
    source_predicate: []const u8 = "",
    source_mask_destination: []const u8 = "",
    source_shape: []const u8 = "",
    source_count: u8 = 0,
    source_modifier_fields: []const []const u8 = &.{},
    source_required_features: []const []const u8 = &.{},
    backend: Backend,
    kind: Kind,
    target_operations: []const []const u8,
    mapping_references: []const []const u8,
    preconditions: []const []const u8,
    semantic_gaps: []const []const u8,
    target_semantic: []const u8,
    amx_disposition: AmxDisposition,
    amx_operation: []const u8,
    amx_contract_paths: []const []const u8,
    amx_reason: []const u8,
    fallback: []const u8,
    source_contract_path: []const u8,
    mapping_contract_path: []const u8,
    mapping_contract: []const u8,
};

pub fn verifyInstructionMapping(mapping: InstructionMapping, expected_name: []const u8) !void {
    const std = @import("std");
    try std.testing.expectEqualStrings(expected_name, mapping.source_instruction);
    try std.testing.expect(mapping.source_family.len != 0);
    try std.testing.expect(mapping.source_opcode.len != 0);
    try std.testing.expect(mapping.target_semantic.len != 0);
    try std.testing.expect(mapping.preconditions.len != 0);
    try std.testing.expect(mapping.mapping_contract.len != 0);
    try std.testing.expect(mapping.source_contract_path.len != 0);
    try std.testing.expect(mapping.mapping_contract_path.len != 0);
    try std.testing.expect(std.mem.indexOf(u8, mapping.mapping_contract, expected_name) != null);
    try std.testing.expect(std.mem.indexOf(u8, mapping.mapping_contract, "documentation_only_no_runtime_dispatch") != null);
    if (mapping.backend == .amx) {
        try std.testing.expectEqual(AmxDisposition.selected_bounded_plan, mapping.amx_disposition);
        try std.testing.expect(mapping.amx_operation.len != 0);
    } else {
        try std.testing.expect(mapping.amx_disposition != .selected_bounded_plan);
    }
}
