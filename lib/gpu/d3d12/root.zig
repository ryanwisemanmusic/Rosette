//! Shared, backend-neutral primitives for Windows Direct3D 12 translation.
//!
//! This module owns API semantics that should be reusable by every Windows
//! guest using D3D12. It does not contain Cocoa, Metal, Vulkan, Xenia
//! policy. Host adapters consume the neutral mappings after runtime
//! capability negotiation.

pub const resource_state = @import("resource_state.zig");
pub const barrier = @import("barrier.zig");
pub const dxgi_format = @import("dxgi_format.zig");
pub const resource_desc = @import("resource_desc.zig");
pub const resource_allocation_info = @import("resource_allocation_info.zig");
pub const view_compatibility = @import("view_compatibility.zig");
pub const dxbc_container = @import("dxbc_container.zig");
pub const dxil_program = @import("dxil_program.zig");
pub const spirv_requirements = @import("spirv_requirements.zig");
pub const pipeline_linkage = @import("pipeline_linkage.zig");
pub const pipeline_state = @import("pipeline_state.zig");
pub const descriptor_heap = @import("descriptor_heap.zig");
pub const descriptor_layout = @import("descriptor_layout.zig");
pub const shader_resource_view = @import("shader_resource_view.zig");
pub const render_target_view = @import("render_target_view.zig");
pub const constant_buffer_view = @import("constant_buffer_view.zig");
pub const unordered_access_view = @import("unordered_access_view.zig");
pub const root_signature = @import("root_signature.zig");
pub const root_signature_serialize = @import("root_signature_serialize.zig");
pub const gpu_virtual_address = @import("gpu_virtual_address.zig");
pub const gpu_address_map = @import("gpu_address_map.zig");
pub const gpu_virtual_memory = @import("gpu_virtual_memory.zig");
pub const xbox_memory_srv = @import("xbox/memory_srv.zig");
pub const xbox_memory_uav = @import("xbox/memory_uav.zig");
pub const xbox_committed_resource = @import("xbox/committed_resource.zig");
pub const xbox_texture_layout = @import("xbox/texture_layout.zig");

test {
    _ = resource_state;
    _ = barrier;
    _ = dxgi_format;
    _ = resource_desc;
    _ = resource_allocation_info;
    _ = view_compatibility;
    _ = dxbc_container;
    _ = dxil_program;
    _ = spirv_requirements;
    _ = pipeline_linkage;
    _ = pipeline_state;
    _ = descriptor_heap;
    _ = descriptor_layout;
    _ = shader_resource_view;
    _ = render_target_view;
    _ = constant_buffer_view;
    _ = unordered_access_view;
    _ = root_signature;
    _ = root_signature_serialize;
    _ = gpu_virtual_address;
    _ = gpu_address_map;
    _ = gpu_virtual_memory;
    _ = xbox_memory_srv;
    _ = xbox_memory_uav;
    _ = xbox_committed_resource;
    _ = xbox_texture_layout;
}
