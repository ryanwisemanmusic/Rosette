//! Process-local reversible encoding for 32-bit guest pointers.
//!
//! Windows leaves the exact transform opaque. This model uses a per-process
//! cookie and a rotate/XOR pair; it never encodes or returns host pointers.
pub fn encode(pointer: u32, cookie: u32) u32 {
    return std.math.rotl(u32, pointer ^ cookie, 9);
}

pub fn decode(encoded: u32, cookie: u32) u32 {
    return std.math.rotr(u32, encoded, 9) ^ cookie;
}

/// Reversible process-local compatibility transform for native-width guest
/// pointers. Windows intentionally leaves this representation opaque; this
/// helper only needs to preserve guest round trips and must never expose a
/// host pointer.
pub fn encode64(pointer: u64, cookie: u64) u64 {
    return std.math.rotl(u64, pointer ^ cookie, 17);
}

pub fn decode64(encoded: u64, cookie: u64) u64 {
    return std.math.rotr(u64, encoded, 17) ^ cookie;
}

const std = @import("std");
