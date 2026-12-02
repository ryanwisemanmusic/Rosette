//! Backend-neutral interpretation of D3D12_RESOURCE_STATES.
//!
//! This module contains no Windows or host-API types. The Windows D3D12
//! frontend can translate guest state masks here, then let the selected GPU
//! adapter turn the semantic stages/access/layout into Vulkan or Metal
//! barriers. Unknown bits and combinations that D3D12 does not allow are
//! rejected instead of being silently weakened.

pub const ResourceKind = enum {
    unknown,
    buffer,
    texture,
};

/// Numeric values from D3D12_RESOURCE_STATES. COMMON and PRESENT are aliases.
pub const State = struct {
    pub const common: u32 = 0;
    pub const present: u32 = common;
    pub const vertex_and_constant_buffer: u32 = 0x0000_0001;
    pub const index_buffer: u32 = 0x0000_0002;
    pub const render_target: u32 = 0x0000_0004;
    pub const unordered_access: u32 = 0x0000_0008;
    pub const depth_write: u32 = 0x0000_0010;
    pub const depth_read: u32 = 0x0000_0020;
    pub const non_pixel_shader_resource: u32 = 0x0000_0040;
    pub const pixel_shader_resource: u32 = 0x0000_0080;
    pub const stream_out: u32 = 0x0000_0100;
    pub const indirect_argument: u32 = 0x0000_0200;
    pub const copy_dest: u32 = 0x0000_0400;
    pub const copy_source: u32 = 0x0000_0800;
    pub const resolve_dest: u32 = 0x0000_1000;
    pub const resolve_source: u32 = 0x0000_2000;
    pub const video_decode_read: u32 = 0x0001_0000;
    pub const video_decode_write: u32 = 0x0002_0000;
    pub const video_process_read: u32 = 0x0004_0000;
    pub const video_process_write: u32 = 0x0008_0000;
    pub const video_encode_read: u32 = 0x0020_0000;
    pub const raytracing_acceleration_structure: u32 = 0x0040_0000;
    pub const video_encode_write: u32 = 0x0080_0000;
    pub const shading_rate_source: u32 = 0x0100_0000;
    pub const predication: u32 = indirect_argument;
    pub const all_shader_resource: u32 = non_pixel_shader_resource | pixel_shader_resource;

    /// D3D12's documented read-only generic state mask.
    pub const generic_read: u32 = vertex_and_constant_buffer | index_buffer |
        non_pixel_shader_resource | pixel_shader_resource | indirect_argument | copy_source;

    const known: u32 = vertex_and_constant_buffer | index_buffer | render_target |
        unordered_access | depth_write | depth_read | non_pixel_shader_resource |
        pixel_shader_resource | stream_out | indirect_argument | copy_dest |
        copy_source | resolve_dest | resolve_source | video_decode_read |
        video_decode_write | video_process_read | video_process_write |
        video_encode_read | video_encode_write |
        raytracing_acceleration_structure | shading_rate_source;
};

/// Semantic pipeline stages. Values are Rosette-owned and intentionally do
/// not match Vulkan or Metal constants.
pub const Stage = struct {
    pub const vertex_input: u32 = 1 << 0;
    pub const non_pixel_shader: u32 = 1 << 1;
    pub const pixel_shader: u32 = 1 << 2;
    pub const color_output: u32 = 1 << 3;
    pub const depth_tests: u32 = 1 << 4;
    pub const stream_output: u32 = 1 << 5;
    pub const indirect: u32 = 1 << 6;
    pub const transfer: u32 = 1 << 7;
    pub const raytracing: u32 = 1 << 8;
    pub const shading_rate: u32 = 1 << 9;
    pub const video_decode: u32 = 1 << 10;
    pub const video_process: u32 = 1 << 11;
    pub const video_encode: u32 = 1 << 12;
};

/// Semantic memory accesses. An adapter maps these to its native barrier
/// representation after it has negotiated the required capabilities.
pub const Access = struct {
    pub const vertex_read: u32 = 1 << 0;
    pub const index_read: u32 = 1 << 1;
    pub const constant_read: u32 = 1 << 2;
    pub const shader_read: u32 = 1 << 3;
    pub const shader_write: u32 = 1 << 4;
    pub const color_attachment_write: u32 = 1 << 5;
    pub const depth_read: u32 = 1 << 6;
    pub const depth_write: u32 = 1 << 7;
    pub const stream_write: u32 = 1 << 8;
    pub const indirect_read: u32 = 1 << 9;
    pub const transfer_read: u32 = 1 << 10;
    pub const transfer_write: u32 = 1 << 11;
    pub const resolve_read: u32 = 1 << 12;
    pub const resolve_write: u32 = 1 << 13;
    pub const acceleration_structure_read: u32 = 1 << 14;
    pub const shading_rate_read: u32 = 1 << 15;
    pub const video_read: u32 = 1 << 16;
    pub const video_write: u32 = 1 << 17;
};

/// Neutral image-layout intent. `general` means several compatible
/// read/write uses are combined and the backend must choose a layout that
/// preserves those uses; it is not permission to omit synchronization.
pub const ImageUse = enum {
    not_applicable,
    common_or_present,
    shader_read,
    color_attachment,
    depth_attachment,
    depth_read_only,
    transfer_source,
    transfer_destination,
    resolve_source,
    resolve_destination,
    shading_rate_source,
    video_processing,
    general,
};

pub const Mapping = struct {
    stages: u32 = 0,
    access: u32 = 0,
    image_use: ImageUse = .not_applicable,
};

pub const BarrierMapping = struct {
    before: Mapping,
    after: Mapping,
};

pub const Error = error{
    UnknownStateBits,
    InvalidStateCombination,
    StateRequiresBuffer,
    StateRequiresTexture,
};

pub const TransitionError = Error || error{RaytracingStateCannotTransition};

const write_states = State.render_target | State.unordered_access |
    State.depth_write | State.stream_out | State.copy_dest | State.resolve_dest |
    State.video_decode_write | State.video_process_write | State.video_encode_write;
const exclusive_states = State.raytracing_acceleration_structure;
const video_states = State.video_decode_read | State.video_decode_write |
    State.video_process_read | State.video_process_write |
    State.video_encode_read | State.video_encode_write;
const buffer_only_states = State.vertex_and_constant_buffer | State.index_buffer |
    State.stream_out | State.indirect_argument | State.raytracing_acceleration_structure;
const texture_only_states = State.render_target | State.depth_write | State.depth_read |
    State.resolve_dest | State.resolve_source | State.shading_rate_source;

/// Interpret one state mask for a known resource kind. D3D12 read states may
/// be combined, but write states stand alone. `unknown` resource kind keeps
/// buffer-versus-texture validation for the caller that has descriptor data.
pub fn map(state: u32, kind: ResourceKind) Error!Mapping {
    if ((state & ~State.known) != 0) return error.UnknownStateBits;
    if (state == State.common) return .{
        .image_use = if (kind == .texture) .common_or_present else .not_applicable,
    };

    const writes = state & write_states;
    if (writes != 0 and (state & ~writes) != 0) return error.InvalidStateCombination;
    if (@popCount(writes) > 1) return error.InvalidStateCombination;
    const exclusive = state & exclusive_states;
    if (exclusive != 0 and (state != exclusive or @popCount(exclusive) > 1)) {
        return error.InvalidStateCombination;
    }

    if (kind == .buffer and (state & texture_only_states) != 0) return error.StateRequiresTexture;
    if (kind == .texture and (state & buffer_only_states) != 0) return error.StateRequiresBuffer;

    var result = Mapping{};
    if ((state & State.vertex_and_constant_buffer) != 0) {
        result.stages |= Stage.vertex_input;
        result.access |= Access.vertex_read | Access.constant_read;
    }
    if ((state & State.index_buffer) != 0) {
        result.stages |= Stage.vertex_input;
        result.access |= Access.index_read;
    }
    if ((state & State.render_target) != 0) {
        result.stages |= Stage.color_output;
        result.access |= Access.color_attachment_write;
        result.image_use = .color_attachment;
    }
    if ((state & State.unordered_access) != 0) {
        result.stages |= Stage.non_pixel_shader | Stage.pixel_shader;
        result.access |= Access.shader_read | Access.shader_write;
        if (kind == .texture) result.image_use = .general;
    }
    if ((state & State.depth_write) != 0) {
        result.stages |= Stage.depth_tests;
        result.access |= Access.depth_write;
        result.image_use = .depth_attachment;
    }
    if ((state & State.depth_read) != 0) {
        result.stages |= Stage.depth_tests;
        result.access |= Access.depth_read;
        result.image_use = .depth_read_only;
    }
    if ((state & State.non_pixel_shader_resource) != 0) {
        result.stages |= Stage.non_pixel_shader;
        result.access |= Access.shader_read;
        if (kind == .texture) result.image_use = .shader_read;
    }
    if ((state & State.pixel_shader_resource) != 0) {
        result.stages |= Stage.pixel_shader;
        result.access |= Access.shader_read;
        if (kind == .texture) result.image_use = .shader_read;
    }
    if ((state & State.stream_out) != 0) {
        result.stages |= Stage.stream_output;
        result.access |= Access.stream_write;
    }
    if ((state & State.indirect_argument) != 0) {
        result.stages |= Stage.indirect;
        result.access |= Access.indirect_read;
    }
    if ((state & State.copy_dest) != 0) {
        result.stages |= Stage.transfer;
        result.access |= Access.transfer_write;
        if (kind == .texture) result.image_use = .transfer_destination;
    }
    if ((state & State.copy_source) != 0) {
        result.stages |= Stage.transfer;
        result.access |= Access.transfer_read;
        if (kind == .texture) result.image_use = .transfer_source;
    }
    if ((state & State.resolve_dest) != 0) {
        result.stages |= Stage.transfer;
        result.access |= Access.resolve_write;
        result.image_use = .resolve_destination;
    }
    if ((state & State.resolve_source) != 0) {
        result.stages |= Stage.transfer;
        result.access |= Access.resolve_read;
        result.image_use = .resolve_source;
    }
    if ((state & State.raytracing_acceleration_structure) != 0) {
        result.stages |= Stage.raytracing;
        result.access |= Access.acceleration_structure_read;
    }
    if ((state & State.shading_rate_source) != 0) {
        result.stages |= Stage.shading_rate;
        result.access |= Access.shading_rate_read;
    }
    if ((state & (State.video_decode_read | State.video_process_read | State.video_encode_read)) != 0) {
        result.access |= Access.video_read;
    }
    if ((state & (State.video_decode_write | State.video_process_write | State.video_encode_write)) != 0) {
        result.access |= Access.video_write;
    }
    if ((state & (State.video_decode_read | State.video_decode_write)) != 0) {
        result.stages |= Stage.video_decode;
    }
    if ((state & (State.video_process_read | State.video_process_write)) != 0) {
        result.stages |= Stage.video_process;
    }
    if ((state & (State.video_encode_read | State.video_encode_write)) != 0) {
        result.stages |= Stage.video_encode;
    }

    if (kind == .texture) {
        const video = state & video_states;
        result.image_use = if (video != 0 and video == state) .video_processing else imageUse(state);
    }
    return result;
}

/// D3D12 creates acceleration-structure buffers in their dedicated state and
/// prohibits transitioning them into or out of it.
pub fn validateTransition(before: u32, after: u32, kind: ResourceKind) TransitionError!void {
    _ = try map(before, kind);
    _ = try map(after, kind);
    if ((before == State.raytracing_acceleration_structure) !=
        (after == State.raytracing_acceleration_structure))
    {
        return error.RaytracingStateCannotTransition;
    }
}

/// Map both ends of a legacy D3D12 transition barrier and enforce the
/// resource-state transition restrictions in one call.
pub fn mapTransition(before: u32, after: u32, kind: ResourceKind) TransitionError!BarrierMapping {
    try validateTransition(before, after, kind);
    return .{
        .before = try map(before, kind),
        .after = try map(after, kind),
    };
}

fn imageUse(state: u32) ImageUse {
    const shader = state & (State.pixel_shader_resource | State.non_pixel_shader_resource);
    const transfer = state & (State.copy_source | State.copy_dest);
    const resolve = state & (State.resolve_source | State.resolve_dest);
    const video = state & video_states;

    if (video != 0) return .general;
    if ((state & State.render_target) != 0) return .color_attachment;
    if ((state & State.depth_write) != 0) return .depth_attachment;
    if ((state & State.depth_read) != 0) {
        return if ((state & ~(State.depth_read | State.pixel_shader_resource | State.non_pixel_shader_resource)) == 0)
            .depth_read_only
        else
            .general;
    }
    if (state == State.shading_rate_source) return .shading_rate_source;
    if ((state & State.unordered_access) != 0) return .general;
    if (shader != 0 and transfer == 0 and resolve == 0 and (state & State.shading_rate_source) == 0) return .shader_read;
    if ((state & State.pixel_shader_resource) != 0 and transfer != 0) return .general;
    if ((state & State.non_pixel_shader_resource) != 0 and transfer != 0) return .general;
    if (shader == 0 and resolve == 0 and transfer == State.copy_source) return .transfer_source;
    if (shader == 0 and resolve == 0 and transfer == State.copy_dest) return .transfer_destination;
    if (shader == 0 and transfer == 0 and resolve == State.resolve_source) return .resolve_source;
    if (shader == 0 and transfer == 0 and resolve == State.resolve_dest) return .resolve_destination;
    return .general;
}

test "D3D12 generic read expands only to read semantics" {
    const buffer = try map(State.generic_read, .buffer);
    try @import("std").testing.expectEqual(
        Access.vertex_read | Access.index_read | Access.constant_read | Access.shader_read | Access.indirect_read | Access.transfer_read,
        buffer.access,
    );
    try @import("std").testing.expectEqual(
        Stage.vertex_input | Stage.non_pixel_shader | Stage.pixel_shader | Stage.indirect | Stage.transfer,
        buffer.stages,
    );
    try @import("std").testing.expectEqual(ImageUse.not_applicable, buffer.image_use);
}

test "read-only image states can be combined and retain a depth-read layout" {
    const image = try map(State.depth_read | State.pixel_shader_resource | State.non_pixel_shader_resource, .texture);
    try @import("std").testing.expectEqual(Access.depth_read | Access.shader_read, image.access);
    try @import("std").testing.expectEqual(ImageUse.depth_read_only, image.image_use);
}

test "image state combinations that need one layout fall back to general" {
    const image = try map(State.copy_source | State.pixel_shader_resource, .texture);
    try @import("std").testing.expectEqual(ImageUse.general, image.image_use);
}

test "write states cannot be weakened by combining incompatible uses" {
    try @import("std").testing.expectError(error.InvalidStateCombination, map(State.render_target | State.pixel_shader_resource, .texture));
    try @import("std").testing.expectError(error.InvalidStateCombination, map(State.copy_dest | State.copy_source, .buffer));
}

test "unknown bits and resource-kind mismatches are rejected" {
    try @import("std").testing.expectError(error.UnknownStateBits, map(1 << 31, .unknown));
    try @import("std").testing.expectError(error.StateRequiresTexture, map(State.depth_write, .buffer));
    try @import("std").testing.expectError(error.StateRequiresBuffer, map(State.vertex_and_constant_buffer, .texture));
}

test "common and present alias to the same neutral boundary state" {
    try @import("std").testing.expectEqual(State.common, State.present);
    try @import("std").testing.expectEqual(ImageUse.common_or_present, (try map(State.common, .texture)).image_use);
}

test "raytracing acceleration structure state is read-only and cannot be transitioned" {
    const state = try map(State.raytracing_acceleration_structure, .buffer);
    try @import("std").testing.expectEqual(Stage.raytracing, state.stages);
    try @import("std").testing.expectEqual(Access.acceleration_structure_read, state.access);
    try @import("std").testing.expectError(
        error.RaytracingStateCannotTransition,
        validateTransition(State.common, State.raytracing_acceleration_structure, .buffer),
    );
    try @import("std").testing.expectError(
        error.RaytracingStateCannotTransition,
        validateTransition(State.raytracing_acceleration_structure, State.common, .buffer),
    );
    try validateTransition(State.raytracing_acceleration_structure, State.raytracing_acceleration_structure, .buffer);
}

test "transition mapping returns neutral source and destination semantics" {
    const transition = try mapTransition(State.copy_dest, State.vertex_and_constant_buffer, .buffer);
    try @import("std").testing.expectEqual(Access.transfer_write, transition.before.access);
    try @import("std").testing.expectEqual(Access.vertex_read | Access.constant_read, transition.after.access);
    try @import("std").testing.expectError(
        error.RaytracingStateCannotTransition,
        mapTransition(State.raytracing_acceleration_structure, State.copy_source, .buffer),
    );
}

test "video states retain engine and access semantics for the selected backend" {
    const decode = try map(State.video_decode_read, .texture);
    try @import("std").testing.expectEqual(Stage.video_decode, decode.stages);
    try @import("std").testing.expectEqual(Access.video_read, decode.access);
    try @import("std").testing.expectEqual(ImageUse.video_processing, decode.image_use);

    const encode = try map(State.video_encode_write, .texture);
    try @import("std").testing.expectEqual(Stage.video_encode, encode.stages);
    try @import("std").testing.expectEqual(Access.video_write, encode.access);
    const combined_read = try map(State.video_decode_read | State.pixel_shader_resource, .texture);
    try @import("std").testing.expectEqual(Stage.video_decode | Stage.pixel_shader, combined_read.stages);
    try @import("std").testing.expectEqual(Access.video_read | Access.shader_read, combined_read.access);
    try @import("std").testing.expectEqual(ImageUse.general, combined_read.image_use);
}

test "render-target state requires a texture resource" {
    const texture = try map(State.render_target, .texture);
    try @import("std").testing.expectEqual(Access.color_attachment_write, texture.access);
    try @import("std").testing.expectEqual(ImageUse.color_attachment, texture.image_use);
    try @import("std").testing.expectError(error.StateRequiresTexture, map(State.render_target, .buffer));
}
