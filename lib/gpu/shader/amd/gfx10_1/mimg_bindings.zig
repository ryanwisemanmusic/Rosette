//! Explicit host-resource binding contracts for GFX10.1 MIMG instructions.
//!
//! This maps the instruction's guest SGPR descriptor location to an adapter
//! supplied host binding. It intentionally does not decode API root tables,
//! guest descriptor heaps, or descriptor bytes into a host object.

const std = @import("std");
const isa = @import("gfx10_1_isa");
const lowering = @import("mimg_lowering.zig");

/// Host shader component type selected by the API adapter for this resource.
/// The guest ISA contains the resource descriptor, but the host API owns the
/// native texture format and therefore supplies this type explicitly.
pub const ValueKind = enum { floating, signed_integer, unsigned_integer };

pub const Error = error{
    DuplicateResourceRegisterBase,
    DuplicateSamplerRegisterBase,
    MissingResourceBinding,
    MissingSamplerBinding,
    ResourceDimensionMismatch,
    ResourceAccessDenied,
};

pub const ResourceBinding = struct {
    guest_sgpr_base: u7,
    host_binding: u16,
    dimension: isa.mimg.Dimension,
    readable: bool,
    writable: bool,
    value_kind: ValueKind = .floating,
};

pub const SamplerBinding = struct {
    guest_sgpr_base: u7,
    host_binding: u16,
};

pub const Layout = struct {
    resources: []const ResourceBinding,
    samplers: []const SamplerBinding = &.{},

    pub fn validate(self: Layout) Error!void {
        for (self.resources, 0..) |binding, index| {
            for (self.resources[index + 1 ..]) |other| {
                if (binding.guest_sgpr_base == other.guest_sgpr_base) return error.DuplicateResourceRegisterBase;
            }
        }
        for (self.samplers, 0..) |binding, index| {
            for (self.samplers[index + 1 ..]) |other| {
                if (binding.guest_sgpr_base == other.guest_sgpr_base) return error.DuplicateSamplerRegisterBase;
            }
        }
    }

    pub fn resolve(self: Layout, plan: lowering.Plan) Error!Resolved {
        try self.validate();
        const resource = findResource(self.resources, plan.resource_sgpr_base) orelse return error.MissingResourceBinding;
        if (resource.dimension != plan.dimension) return error.ResourceDimensionMismatch;
        if ((plan.access == .read and !resource.readable) or
            (plan.access == .write and !resource.writable) or
            (plan.access == .read_write and !(resource.readable and resource.writable)))
        {
            return error.ResourceAccessDenied;
        }

        const sampler_binding = if (plan.sampler_sgpr_base) |base|
            findSampler(self.samplers, base) orelse return error.MissingSamplerBinding
        else
            null;
        return .{
            .resource_host_binding = resource.host_binding,
            .sampler_host_binding = if (sampler_binding) |binding| binding.host_binding else null,
            .resource_guest_sgpr_base = resource.guest_sgpr_base,
            .sampler_guest_sgpr_base = if (sampler_binding) |binding| binding.guest_sgpr_base else null,
            .value_kind = resource.value_kind,
        };
    }
};

pub const Resolved = struct {
    resource_host_binding: u16,
    sampler_host_binding: ?u16,
    resource_guest_sgpr_base: u7,
    sampler_guest_sgpr_base: ?u7,
    value_kind: ValueKind = .floating,
};

fn findResource(bindings: []const ResourceBinding, base: u7) ?ResourceBinding {
    for (bindings) |binding| if (binding.guest_sgpr_base == base) return binding;
    return null;
}

fn findSampler(bindings: []const SamplerBinding, base: u7) ?SamplerBinding {
    for (bindings) |binding| if (binding.guest_sgpr_base == base) return binding;
    return null;
}

test "MIMG bindings require exact resource and sampler SGPR bases" {
    const instruction = try isa.mimg.decode(&.{ 0xf080_0808, 0x0141_0c0d });
    const plan = try lowering.lower(instruction);
    const resources = [_]ResourceBinding{.{
        .guest_sgpr_base = 4,
        .host_binding = 7,
        .dimension = .d2,
        .readable = true,
        .writable = false,
    }};
    const samplers = [_]SamplerBinding{.{ .guest_sgpr_base = 40, .host_binding = 2 }};
    const result = try (Layout{ .resources = &resources, .samplers = &samplers }).resolve(plan);
    try std.testing.expectEqual(@as(u16, 7), result.resource_host_binding);
    try std.testing.expectEqual(@as(?u16, 2), result.sampler_host_binding);
}

test "MIMG binding refuses absent, dimension-mismatched, or inaccessible resources" {
    const instruction = try isa.mimg.decode(&.{ 0xf000_0108, 0x0141_0c0d });
    const plan = try lowering.lower(instruction);
    const absent = Layout{ .resources = &.{} };
    try std.testing.expectError(error.MissingResourceBinding, absent.resolve(plan));

    const wrong_dimension = [_]ResourceBinding{.{
        .guest_sgpr_base = plan.resource_sgpr_base,
        .host_binding = 3,
        .dimension = .d1,
        .readable = true,
        .writable = true,
    }};
    try std.testing.expectError(error.ResourceDimensionMismatch, (Layout{ .resources = &wrong_dimension }).resolve(plan));

    const inaccessible = [_]ResourceBinding{.{
        .guest_sgpr_base = plan.resource_sgpr_base,
        .host_binding = 3,
        .dimension = plan.dimension,
        .readable = false,
        .writable = true,
    }};
    try std.testing.expectError(error.ResourceAccessDenied, (Layout{ .resources = &inaccessible }).resolve(plan));
}

test "MIMG binding validation rejects ambiguous SGPR locations" {
    const resources = [_]ResourceBinding{
        .{ .guest_sgpr_base = 4, .host_binding = 0, .dimension = .d2, .readable = true, .writable = false },
        .{ .guest_sgpr_base = 4, .host_binding = 1, .dimension = .d2, .readable = true, .writable = true },
    };
    try std.testing.expectError(error.DuplicateResourceRegisterBase, (Layout{ .resources = &resources }).validate());
}
