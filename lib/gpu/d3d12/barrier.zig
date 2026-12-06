//! Backend-neutral translation of legacy D3D12 resource barriers.
//!
//! A future D3D12 guest frontend can turn guest barrier records into these
//! bounded values. A host adapter is responsible for recording the resulting
//! ordering and state work on its own command stream; this module never
//! exposes a Metal, Vulkan, or Windows pointer.
const resource_state = @import("resource_state.zig");

pub const all_subresources: u32 = 0xffff_ffff;

pub const TransitionFlags = enum(u32) {
    none = 0,
    begin_only = 1,
    end_only = 2,
};

pub const Transition = struct {
    resource: u64,
    subresource: u32 = all_subresources,
    before: u32,
    after: u32,
    flags: TransitionFlags = .none,
};

pub const Uav = struct {
    /// Null means that the barrier orders all UAV accesses on the queue.
    resource: ?u64 = null,
};

pub const Aliasing = struct {
    /// Null preserves D3D12's wildcard-resource meaning.
    before: ?u64 = null,
    after: ?u64 = null,
};

pub const Barrier = union(enum) {
    transition: Transition,
    uav: Uav,
    aliasing: Aliasing,
};

pub const TransitionPhase = enum {
    complete,
    begin,
    end,
};

pub const TransitionOperation = struct {
    resource: u64,
    subresource: u32,
    before: resource_state.Mapping,
    after: resource_state.Mapping,
    phase: TransitionPhase,
};

pub const Operation = union(enum) {
    transition: TransitionOperation,
    uav: Uav,
    aliasing: Aliasing,
};

pub const Error = resource_state.TransitionError || error{
    NullTransitionResource,
    SplitPairMismatch,
    SplitPairCrossesQueues,
    SplitPairRequiresBeginThenEnd,
};

/// Translate a single guest barrier without inventing resource identity or
/// weakening a required ordering edge. A frontend must validate the guest
/// memory range before constructing this value.
pub fn translate(barrier: Barrier, kind: resource_state.ResourceKind) Error!Operation {
    return switch (barrier) {
        .transition => |transition| blk: {
            if (transition.resource == 0) return error.NullTransitionResource;
            const mapped = try resource_state.mapTransition(transition.before, transition.after, kind);
            break :blk .{ .transition = .{
                .resource = transition.resource,
                .subresource = transition.subresource,
                .before = mapped.before,
                .after = mapped.after,
                .phase = switch (transition.flags) {
                    .none => .complete,
                    .begin_only => .begin,
                    .end_only => .end,
                },
            } };
        },
        .uav => |uav| .{ .uav = uav },
        .aliasing => |aliasing| .{ .aliasing = aliasing },
    };
}

/// Check that a pair of split transition records refers to the same resource,
/// subresource, and state edge, and that both command lists execute on one
/// queue. The command-list tracker must additionally ensure no intervening
/// access to the resource occurs before the END_ONLY half.
pub fn validateSplitPair(
    begin: Transition,
    end: Transition,
    begin_queue: u64,
    end_queue: u64,
    kind: resource_state.ResourceKind,
) Error!resource_state.BarrierMapping {
    if (begin.flags != .begin_only or end.flags != .end_only) return error.SplitPairRequiresBeginThenEnd;
    if (begin_queue != end_queue) return error.SplitPairCrossesQueues;
    if (begin.resource == 0 or end.resource == 0) return error.NullTransitionResource;
    if (begin.resource != end.resource or begin.subresource != end.subresource or
        begin.before != end.before or begin.after != end.after)
    {
        return error.SplitPairMismatch;
    }
    return resource_state.mapTransition(begin.before, begin.after, kind);
}

test "transition conversion preserves resource, subresource and split phase" {
    const operation = try translate(.{ .transition = .{
        .resource = 0x1234,
        .subresource = 7,
        .before = resource_state.State.copy_dest,
        .after = resource_state.State.pixel_shader_resource,
        .flags = .begin_only,
    } }, .texture);
    const transition = operation.transition;
    try @import("std").testing.expectEqual(@as(u64, 0x1234), transition.resource);
    try @import("std").testing.expectEqual(@as(u32, 7), transition.subresource);
    try @import("std").testing.expectEqual(TransitionPhase.begin, transition.phase);
    try @import("std").testing.expectEqual(resource_state.Access.transfer_write, transition.before.access);
    try @import("std").testing.expectEqual(resource_state.Access.shader_read, transition.after.access);
}

test "all-subresources and null transition resources remain explicit" {
    const operation = try translate(.{ .transition = .{
        .resource = 1,
        .before = resource_state.State.common,
        .after = resource_state.State.copy_dest,
    } }, .texture);
    try @import("std").testing.expectEqual(all_subresources, operation.transition.subresource);
    try @import("std").testing.expectError(
        error.NullTransitionResource,
        translate(.{ .transition = .{
            .resource = 0,
            .before = resource_state.State.common,
            .after = resource_state.State.copy_dest,
        } }, .buffer),
    );
}

test "UAV and aliasing barriers preserve queue-wide and wildcard ordering" {
    const uav = (try translate(.{ .uav = .{} }, .unknown)).uav;
    try @import("std").testing.expectEqual(@as(?u64, null), uav.resource);
    const aliasing = (try translate(.{ .aliasing = .{ .before = 9 } }, .unknown)).aliasing;
    try @import("std").testing.expectEqual(@as(?u64, 9), aliasing.before);
    try @import("std").testing.expectEqual(@as(?u64, null), aliasing.after);
}

test "split transition pair must match resource edge and queue" {
    const begin = Transition{
        .resource = 11,
        .subresource = 2,
        .before = resource_state.State.copy_dest,
        .after = resource_state.State.non_pixel_shader_resource,
        .flags = .begin_only,
    };
    var end = begin;
    end.flags = .end_only;
    const mapping = try validateSplitPair(begin, end, 4, 4, .texture);
    try @import("std").testing.expectEqual(resource_state.Access.transfer_write, mapping.before.access);
    try @import("std").testing.expectEqual(resource_state.Access.shader_read, mapping.after.access);
    try @import("std").testing.expectError(error.SplitPairCrossesQueues, validateSplitPair(begin, end, 4, 5, .texture));
    end.after = resource_state.State.pixel_shader_resource;
    try @import("std").testing.expectError(error.SplitPairMismatch, validateSplitPair(begin, end, 4, 4, .texture));
}
