//! Kernel32's stable guest computer name.
//!
//! The PE guest sees a deterministic virtual machine name; host-specific
//! computer names are not exposed to Windows applications.

pub const ansi = "ROSETTE";
pub const wide = [_]u16{ 'R', 'O', 'S', 'E', 'T', 'T', 'E', 0 };
