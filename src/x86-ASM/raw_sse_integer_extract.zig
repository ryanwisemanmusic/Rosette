//! Register-only SSE/MMX mask extraction for the raw i386 guest bridge.
//! These operations write a 32-bit GPR and leave EFLAGS and vector state
//! unchanged.

const std = @import("std");
const raw_decode = @import("raw_decoder.zig");
const reg_map = @import("register_mapping.zig");
const RegisterFile = reg_map.RegisterFile;

pub const ExecuteError = error{InvalidInstruction};

fn sourceBytes(regs: *const RegisterFile, decoded: raw_decode.DecodedInstruction) [16]u8 {
    const source = decoded.xmm_register.?;
    if (!decoded.mmx_form) return regs.fpu.xmm[source];
    var result = [_]u8{0} ** 16;
    std.mem.writeInt(u64, result[0..8], regs.fpu.mmx[source], .little);
    return result;
}

pub fn execute(regs: *RegisterFile, decoded: raw_decode.DecodedInstruction) ExecuteError!void {
    if (decoded.locked or decoded.repeated or decoded.width != .bits32) return error.InvalidInstruction;
    const destination = decoded.register orelse return error.InvalidInstruction;
    const source = decoded.xmm_register orelse return error.InvalidInstruction;
    if (source >= 8) return error.InvalidInstruction;
    const bytes = sourceBytes(regs, decoded);
    var result: u32 = 0;

    switch (decoded.op) {
        .movmsk => {
            const lane_bytes: usize = if (decoded.sse_packed_double) 8 else 4;
            const lane_count: usize = if (decoded.sse_packed_double) 2 else 4;
            for (0..lane_count) |lane| {
                result |= @as(u32, bytes[lane * lane_bytes + lane_bytes - 1] >> 7) << @intCast(lane);
            }
        },
        .pmovmskb => {
            const count: usize = if (decoded.mmx_form) 8 else 16;
            for (0..count) |lane| {
                result |= @as(u32, bytes[lane] >> 7) << @intCast(lane);
            }
        },
        .pextrw => {
            const lane_mask: u32 = if (decoded.mmx_form) 3 else 7;
            const lane: usize = @intCast(decoded.immediate & lane_mask);
            result = std.mem.readInt(u16, bytes[lane * 2 ..][0..2], .little);
        },
        else => return error.InvalidInstruction,
    }

    if (decoded.mmx_form) {
        // MMX aliases the x87 register file. Enter the modeled MMX state just
        // like the other MMX instructions so a later x87 instruction requires
        // EMMS/FEMMS before consuming the shared registers.
        regs.fpu.mmx_active = true;
        regs.fpu.x87_top = 0;
        regs.fpu.tag = 0;
        regs.fpu.status &= ~@as(u16, 0x3800);
    }
    regs.set(destination, result);
}

test "MOVMSKPS and MOVMSKPD extract only sign bits" {
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    regs.fpu.xmm[2] = .{ 0, 0, 0, 0x80, 0, 0, 0, 0, 0, 0, 0, 0x80, 0, 0, 0, 0x80 };
    regs.flags = reg_map.Flags.fromRaw(0x0000_08D7);

    const movmskps = try decoder.decodeInstruction(0x1000, &.{ 0x0F, 0x50, 0xD1 });
    try execute(&regs, movmskps);
    try std.testing.expectEqual(@as(u32, 0b1101), regs.ecx);
    try std.testing.expectEqual(@as(u32, 0x0000_08D7), regs.flags.raw());

    const movmskpd = try decoder.decodeInstruction(0x1003, &.{ 0x66, 0x0F, 0x50, 0xD1 });
    try execute(&regs, movmskpd);
    try std.testing.expectEqual(@as(u32, 0b10), regs.ecx);
}

test "PMOVMSKB and PEXTRW support MMX and XMM sources" {
    const decoder = @import("raw_decoder.zig");
    var regs: RegisterFile = .{};
    regs.fpu.mmx[3] = 0x8000_0080_0000_8000;
    const pmovmskb_mmx = try decoder.decodeInstruction(0x2000, &.{ 0x0F, 0xD7, 0xDB });
    try execute(&regs, pmovmskb_mmx);
    try std.testing.expectEqual(@as(u32, 0b1001_0010), regs.ebx);
    try std.testing.expect(regs.fpu.mmx_active);
    try std.testing.expectEqual(@as(u16, 0), regs.fpu.tag);
    try std.testing.expectEqual(@as(u8, 0), regs.fpu.x87_top);

    regs.fpu.xmm[1] = .{ 0x34, 0x12, 0x78, 0x56, 0xBC, 0x9A, 0xF0, 0xDE, 0, 0, 0, 0, 0, 0, 0, 0 };
    const pextrw_xmm = try decoder.decodeInstruction(0x2003, &.{ 0x66, 0x0F, 0xC5, 0xC9, 0x02 });
    try execute(&regs, pextrw_xmm);
    try std.testing.expectEqual(@as(u32, 0x9ABC), regs.ecx);
}
