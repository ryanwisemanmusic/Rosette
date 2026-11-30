//! Conservative D3D12 resource-state barrier recording for Vulkan.
//!
//! This is a backend primitive, not a command-list decoder. The guest-side
//! frontend must first validate the resource identity, resource kind, split
//! barrier pairing, and subresource range. Unsupported Xbox/video states are
//! rejected so the frontend cannot report a barrier as translated when the
//! host API has no equivalent enabled feature.

const std = @import("std");
const abi = @import("gpu").vulkan.abi;
const resource_state = @import("d3d12_backend").resource_state;

pub const Error = resource_state.TransitionError || error{
    UnsupportedState,
    InvalidSubresourceRange,
    NullImage,
};

pub const ImageRange = struct {
    aspect_mask: u32 = abi.IMAGE_ASPECT_COLOR_BIT,
    base_mip_level: u32 = 0,
    level_count: u32 = 1,
    base_array_layer: u32 = 0,
    layer_count: u32 = 1,
};

pub const ImageBarrier = struct {
    src_stage_mask: u32,
    dst_stage_mask: u32,
    barrier: abi.ImageMemoryBarrier,
};

const VkStage = struct {
    pub const top: u32 = 0x0000_0001;
    pub const draw_indirect: u32 = 0x0000_0002;
    pub const vertex_input: u32 = 0x0000_0004;
    pub const compute_shader: u32 = 0x0000_0800;
    pub const transfer: u32 = 0x0000_1000;
    pub const early_fragment_tests: u32 = 0x0000_0100;
    pub const late_fragment_tests: u32 = 0x0000_0200;
    pub const color_output: u32 = 0x0000_0400;
    pub const all_graphics: u32 = 0x0000_8000;
    pub const bottom: u32 = 0x0000_2000;
    pub const all_commands: u32 = 0x0001_0000;
};

const VkAccess = struct {
    pub const indirect_read: u32 = 0x0000_0001;
    pub const index_read: u32 = 0x0000_0002;
    pub const vertex_read: u32 = 0x0000_0004;
    pub const uniform_read: u32 = 0x0000_0008;
    pub const shader_read: u32 = 0x0000_0020;
    pub const shader_write: u32 = 0x0000_0040;
    pub const color_write: u32 = 0x0000_0100;
    pub const depth_read: u32 = 0x0000_0200;
    pub const depth_write: u32 = 0x0000_0400;
    pub const transfer_read: u32 = 0x0000_0800;
    pub const transfer_write: u32 = 0x0000_1000;
    pub const memory_read: u32 = 0x0000_8000;
    pub const memory_write: u32 = 0x0001_0000;
};

const VkImageLayout = struct {
    pub const general: u32 = abi.IMAGE_LAYOUT_GENERAL;
    pub const shader_read_only: u32 = abi.IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    pub const color_attachment: u32 = 2;
    pub const depth_attachment: u32 = 3;
    pub const depth_read_only: u32 = 4;
    pub const transfer_source: u32 = abi.IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
    pub const transfer_destination: u32 = abi.IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
};

/// Convert a fully validated D3D12 texture state edge to the legacy Vulkan
/// barrier representation used by the presenter's Vulkan 1.0 command path.
/// COMMON/PRESENT maps to GENERAL; this is conservative and avoids claiming
/// that Vulkan's UNDEFINED layout can preserve existing resource contents.
pub fn imageBarrier(
    image: abi.Image,
    before: u32,
    after: u32,
    range: ImageRange,
) Error!ImageBarrier {
    if (image == abi.null_handle) return error.NullImage;
    if (range.aspect_mask == 0 or range.level_count == 0 or range.layer_count == 0) {
        return error.InvalidSubresourceRange;
    }

    const mapped = try resource_state.mapTransition(before, after, .texture);
    if (!supported(mapped.before) or !supported(mapped.after)) return error.UnsupportedState;
    const source_layout = imageLayout(mapped.before.image_use) orelse return error.UnsupportedState;
    const destination_layout = imageLayout(mapped.after.image_use) orelse return error.UnsupportedState;
    const source_stage = stageMask(mapped.before.stages);
    const destination_stage = stageMask(mapped.after.stages);
    const src_access = accessMask(mapped.before.access);
    const dst_access = accessMask(mapped.after.access);

    return .{
        .src_stage_mask = if (source_stage == 0) VkStage.top else source_stage,
        .dst_stage_mask = if (destination_stage == 0) VkStage.bottom else destination_stage,
        .barrier = .{
            .src_access_mask = src_access,
            .dst_access_mask = dst_access,
            .old_layout = source_layout,
            .new_layout = destination_layout,
            .image = image,
            .subresource_range = .{
                .aspect_mask = range.aspect_mask,
                .base_mip_level = range.base_mip_level,
                .level_count = range.level_count,
                .base_array_layer = range.base_array_layer,
                .layer_count = range.layer_count,
            },
        },
    };
}

/// Record the translated barrier into a command buffer already in recording
/// state. Queue-family ownership transfer is intentionally not inferred; Xbox
/// queue ownership must be established by the D3D12 queue frontend first.
pub fn recordImageBarrier(
    dispatch: abi.PfnCmdPipelineBarrier,
    command_buffer: abi.CommandBuffer,
    image: abi.Image,
    before: u32,
    after: u32,
    range: ImageRange,
) Error!void {
    if (command_buffer == null) return error.NullImage;
    const translated = try imageBarrier(image, before, after, range);
    dispatch(
        command_buffer,
        translated.src_stage_mask,
        translated.dst_stage_mask,
        0,
        0,
        null,
        0,
        null,
        1,
        @ptrCast(&translated.barrier),
    );
}

fn supported(mapping: resource_state.Mapping) bool {
    const unsupported = resource_state.Stage.raytracing |
        resource_state.Stage.shading_rate |
        resource_state.Stage.video_decode |
        resource_state.Stage.video_process |
        resource_state.Stage.video_encode;
    return mapping.stages & unsupported == 0 and
        mapping.image_use != .video_processing;
}

fn imageLayout(use: resource_state.ImageUse) ?u32 {
    return switch (use) {
        .common_or_present, .general => VkImageLayout.general,
        .shader_read => VkImageLayout.shader_read_only,
        .color_attachment => VkImageLayout.color_attachment,
        .depth_attachment => VkImageLayout.depth_attachment,
        .depth_read_only => VkImageLayout.depth_read_only,
        .transfer_source, .resolve_source => VkImageLayout.transfer_source,
        .transfer_destination, .resolve_destination => VkImageLayout.transfer_destination,
        .not_applicable, .shading_rate_source, .video_processing => null,
    };
}

fn stageMask(stages: u32) u32 {
    const StateStage = resource_state.Stage;
    var result: u32 = 0;
    if ((stages & StateStage.vertex_input) != 0) result |= VkStage.vertex_input;
    if ((stages & (StateStage.non_pixel_shader | StateStage.pixel_shader)) != 0) {
        // D3D12's non-pixel category spans graphics and compute shader stages.
        result |= VkStage.all_graphics | VkStage.compute_shader;
    }
    if ((stages & StateStage.color_output) != 0) result |= VkStage.color_output;
    if ((stages & StateStage.depth_tests) != 0) result |= VkStage.early_fragment_tests | VkStage.late_fragment_tests;
    if ((stages & StateStage.indirect) != 0) result |= VkStage.draw_indirect;
    if ((stages & StateStage.transfer) != 0) result |= VkStage.transfer;
    if ((stages & StateStage.stream_output) != 0) result |= VkStage.all_commands;
    return result;
}

fn accessMask(access: u32) u32 {
    const StateAccess = resource_state.Access;
    var result: u32 = 0;
    if ((access & StateAccess.vertex_read) != 0) result |= VkAccess.vertex_read;
    if ((access & StateAccess.index_read) != 0) result |= VkAccess.index_read;
    if ((access & StateAccess.constant_read) != 0) result |= VkAccess.uniform_read;
    if ((access & StateAccess.shader_read) != 0) result |= VkAccess.shader_read;
    if ((access & StateAccess.shader_write) != 0) result |= VkAccess.shader_write;
    if ((access & StateAccess.color_attachment_write) != 0) result |= VkAccess.color_write;
    if ((access & StateAccess.depth_read) != 0) result |= VkAccess.depth_read;
    if ((access & StateAccess.depth_write) != 0) result |= VkAccess.depth_write;
    if ((access & StateAccess.indirect_read) != 0) result |= VkAccess.indirect_read;
    if ((access & StateAccess.transfer_read) != 0 or (access & StateAccess.resolve_read) != 0) result |= VkAccess.transfer_read;
    if ((access & StateAccess.transfer_write) != 0 or (access & StateAccess.resolve_write) != 0) result |= VkAccess.transfer_write;
    if ((access & StateAccess.stream_write) != 0 or
        (access & StateAccess.acceleration_structure_read) != 0 or
        (access & StateAccess.shading_rate_read) != 0 or
        (access & (StateAccess.video_read | StateAccess.video_write)) != 0)
    {
        result |= VkAccess.memory_read | VkAccess.memory_write;
    }
    return result;
}

test "D3D12 texture transitions become exact conservative Vulkan barriers" {
    const to_target = try imageBarrier(
        0x1234,
        resource_state.State.common,
        resource_state.State.render_target,
        .{ .level_count = 3, .layer_count = 2 },
    );
    try std.testing.expectEqual(VkStage.top, to_target.src_stage_mask);
    try std.testing.expectEqual(VkStage.color_output, to_target.dst_stage_mask);
    try std.testing.expectEqual(VkImageLayout.general, to_target.barrier.old_layout);
    try std.testing.expectEqual(VkImageLayout.color_attachment, to_target.barrier.new_layout);
    try std.testing.expectEqual(VkAccess.color_write, to_target.barrier.dst_access_mask);
    try std.testing.expectEqual(@as(u32, 3), to_target.barrier.subresource_range.level_count);
    try std.testing.expectEqual(@as(u32, 2), to_target.barrier.subresource_range.layer_count);

    const to_sample = try imageBarrier(
        0x1234,
        resource_state.State.render_target,
        resource_state.State.pixel_shader_resource,
        .{},
    );
    try std.testing.expectEqual(VkImageLayout.color_attachment, to_sample.barrier.old_layout);
    try std.testing.expectEqual(VkImageLayout.shader_read_only, to_sample.barrier.new_layout);
    try std.testing.expectEqual(VkAccess.color_write, to_sample.barrier.src_access_mask);
    try std.testing.expectEqual(VkAccess.shader_read, to_sample.barrier.dst_access_mask);
}

test "unsupported texture states and invalid barrier ranges fail closed" {
    try std.testing.expectError(
        error.UnsupportedState,
        imageBarrier(0x1234, resource_state.State.common, resource_state.State.video_decode_read, .{}),
    );
    try std.testing.expectError(
        error.StateRequiresBuffer,
        imageBarrier(0x1234, resource_state.State.common, resource_state.State.raytracing_acceleration_structure, .{}),
    );
    try std.testing.expectError(
        error.RaytracingStateCannotTransition,
        resource_state.mapTransition(
            resource_state.State.raytracing_acceleration_structure,
            resource_state.State.common,
            .buffer,
        ),
    );
    try std.testing.expectError(
        error.InvalidSubresourceRange,
        imageBarrier(0x1234, resource_state.State.common, resource_state.State.copy_dest, .{ .level_count = 0 }),
    );
    try std.testing.expectError(
        error.NullImage,
        imageBarrier(abi.null_handle, resource_state.State.common, resource_state.State.render_target, .{}),
    );
}

var recorded_barrier: ?abi.ImageMemoryBarrier = null;
var recorded_src_stage: u32 = 0;
var recorded_dst_stage: u32 = 0;

fn captureBarrier(
    command_buffer: abi.CommandBuffer,
    src_stage_mask: u32,
    dst_stage_mask: u32,
    dependency_flags: u32,
    memory_barrier_count: u32,
    memory_barriers: ?*const anyopaque,
    buffer_memory_barrier_count: u32,
    buffer_memory_barriers: ?*const anyopaque,
    image_memory_barrier_count: u32,
    image_memory_barriers: ?[*]const abi.ImageMemoryBarrier,
) callconv(.c) void {
    _ = command_buffer;
    _ = dependency_flags;
    _ = memory_barrier_count;
    _ = memory_barriers;
    _ = buffer_memory_barrier_count;
    _ = buffer_memory_barriers;
    std.debug.assert(image_memory_barrier_count == 1);
    recorded_src_stage = src_stage_mask;
    recorded_dst_stage = dst_stage_mask;
    recorded_barrier = image_memory_barriers.?[0];
}

test "recording sends the translated image transition to Vulkan" {
    recorded_barrier = null;
    try recordImageBarrier(
        captureBarrier,
        @ptrFromInt(0x5678),
        0x1234,
        resource_state.State.copy_dest,
        resource_state.State.pixel_shader_resource,
        .{},
    );
    try std.testing.expectEqual(VkStage.transfer, recorded_src_stage);
    try std.testing.expectEqual(VkStage.all_graphics | VkStage.compute_shader, recorded_dst_stage);
    try std.testing.expectEqual(@as(?abi.ImageMemoryBarrier, (try imageBarrier(
        0x1234,
        resource_state.State.copy_dest,
        resource_state.State.pixel_shader_resource,
        .{},
    )).barrier), recorded_barrier);
}
