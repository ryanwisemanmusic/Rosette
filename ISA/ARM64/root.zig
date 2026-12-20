//! ARM64 mapping package root, including backend contracts and their Zig mirrors.

pub const registry = @import("Zig/root.zig");
pub const schema = registry.schema;
pub const instruction_mappings = registry.instruction_mappings;
