//! Minimal GPU namespace for the D3D12 Vulkan contracts' isolated tests.
//!
//! Production binds the same `gpu` import to the full Windows forwarder root.
//! This test-only root keeps the Vulkan ABI under its real package while
//! avoiding a second module owner for files nested under `lib/gpu`.

pub const vulkan = struct {
    pub const abi = @import("vulkan_abi");
};
