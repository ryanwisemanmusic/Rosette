//! AVX/AVX2 masked vector loads and stores.
//!
//! Keep masked lanes as individual scalar guest accesses. This preserves the
//! guest memory protection, MMIO, TSO and fault machinery while ensuring an
//! inactive lane is never touched.

const std = @import("std");
const process = @import("../../process.zig");
const ElfState = process.ElfState;
const Internals = process.__ProcessInternals;
const DecodedInsn = Internals._DecodedInsn;
const Size = Internals._Size;
const lifecycle = Internals._process_impl_lifecycle;

const ReadMemory = *const fn (*ElfState, u64, Size) u64;
const WriteMemory = *const fn (*ElfState, u64, Size, u64) void;

pub fn execute(
    self: *ElfState,
    decoded: DecodedInsn,
    read_memory: ReadMemory,
    write_memory: WriteMemory,
) void {
    const is_store = switch (decoded.op) {
        .vmaskmovps_store, .vmaskmovpd_store, .vpmaskmovd_store, .vpmaskmovq_store => true,
        .vmaskmovps_load, .vmaskmovpd_load, .vpmaskmovd_load, .vpmaskmovq_load => false,
        else => unreachable,
    };
    const element_bytes: usize = switch (decoded.op) {
        .vmaskmovps_load, .vmaskmovps_store, .vpmaskmovd_load, .vpmaskmovd_store => 4,
        .vmaskmovpd_load, .vmaskmovpd_store, .vpmaskmovq_load, .vpmaskmovq_store => 8,
        else => unreachable,
    };
    const element_size: Size = if (element_bytes == 8) .bits64 else .bits32;
    const active_lane_count = (if (decoded.vector_256) @as(usize, 32) else 16) / element_bytes;
    const xmm = lifecycle.guestContextField(self, "xmm");
    const ymm_hi = lifecycle.guestContextField(self, "ymm_hi");
    const data_register = if (is_store) decoded.xmm_src else decoded.xmm_dst;
    const mask_register = if (is_store) decoded.xmm_src2 else decoded.xmm_src;
    var loaded: [32]u8 = [_]u8{0} ** 32;

    for (0..active_lane_count) |lane| {
        const lane_byte_offset = lane * element_bytes;
        const mask_lane = if (lane_byte_offset < 16)
            xmm.*[mask_register][lane_byte_offset..][0..element_bytes]
        else
            ymm_hi.*[mask_register][lane_byte_offset - 16 ..][0..element_bytes];
        const mask_bits: u64 = if (element_bytes == 8)
            std.mem.readInt(u64, mask_lane[0..8], .little)
        else
            std.mem.readInt(u32, mask_lane[0..4], .little);
        const sign_bit = @as(u64, 1) << @intCast(element_bytes * 8 - 1);
        if ((mask_bits & sign_bit) == 0) continue;

        const address = decoded.addr +% @as(u64, @intCast(lane_byte_offset));
        if (is_store) {
            const data_lane = if (lane_byte_offset < 16)
                xmm.*[data_register][lane_byte_offset..][0..element_bytes]
            else
                ymm_hi.*[data_register][lane_byte_offset - 16 ..][0..element_bytes];
            const value: u64 = if (element_bytes == 8)
                std.mem.readInt(u64, data_lane[0..8], .little)
            else
                std.mem.readInt(u32, data_lane[0..4], .little);
            write_memory(self, address, element_size, value);
        } else {
            const value = read_memory(self, address, element_size);
            if (element_bytes == 8) {
                std.mem.writeInt(u64, loaded[lane_byte_offset..][0..8], value, .little);
            } else {
                std.mem.writeInt(u32, loaded[lane_byte_offset..][0..4], @truncate(value), .little);
            }
        }

        // A protected active lane can schedule a guest exception. Stop issuing
        // later lanes; they are not observable once that fault is pending.
        if (lifecycle.guestContextField(self, "guest_access_violation_pending").*) break;
    }

    if (!is_store and !lifecycle.guestContextField(self, "guest_access_violation_pending").*) {
        @memcpy(&xmm.*[decoded.xmm_dst], loaded[0..16]);
        @memcpy(&ymm_hi.*[decoded.xmm_dst], loaded[16..32]);
    }
}
