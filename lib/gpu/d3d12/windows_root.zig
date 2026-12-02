//! Minimal named-import surface for the D3D12 PE import dispatcher.
//!
//! The full Windows GPU adapter also imports `d3d12_backend` under this same
//! module name. This small root lets standalone ABI tests share the same
//! dispatcher source without compiling a second owner for the D3D12 contract
//! module.

pub const d3d12 = @import("d3d12_backend");

test {
    _ = d3d12;
}
