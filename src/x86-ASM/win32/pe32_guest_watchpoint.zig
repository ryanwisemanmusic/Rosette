//! Opt-in snapshot at one raw PE32 guest EIP, for focused runtime diagnosis.
const std = @import("std");
const Executor = @import("../instruction_operations.zig").Executor;

fn read32(ex: *const Executor, address: u32) ?u32 {
    if (address < ex.mem.base) return null;
    const offset: usize = @intCast(address - ex.mem.base);
    if (offset > ex.mem.data.len or ex.mem.data.len - offset < 4) return null;
    return std.mem.readInt(u32, ex.mem.data[offset..][0..4], .little);
}

fn addSigned(address: u32, offset: i32) ?u32 {
    if (offset < 0) return std.math.sub(u32, address, @intCast(-offset)) catch null;
    return std.math.add(u32, address, @intCast(offset)) catch null;
}

pub fn dumpBeforeStep(ex: *const Executor) void {
    const return_address = read32(ex, ex.regs.esp) orelse 0;
    const freemem_check = read32(ex, 0x0041_2740) orelse 0;
    std.debug.print(
        "PE32_GUEST_WATCH eip=0x{X:0>8} return=0x{X:0>8} eax=0x{X:0>8} ebx=0x{X:0>8} ecx=0x{X:0>8} edx=0x{X:0>8} esi=0x{X:0>8} edi=0x{X:0>8} esp=0x{X:0>8} ebp=0x{X:0>8} free_check=0x{X:0>8}\n",
        .{
            ex.regs.eip,
            return_address,
            ex.regs.eax,
            ex.regs.ebx,
            ex.regs.ecx,
            ex.regs.edx,
            ex.regs.esi,
            ex.regs.edi,
            ex.regs.esp,
            ex.regs.ebp,
            freemem_check,
        },
    );
    for ([_]i32{ -16, -12, -8, -4, 0, 4 }) |relative| {
        const address = addSigned(ex.regs.eax, relative) orelse continue;
        const value = read32(ex, address) orelse continue;
        std.debug.print("PE32_GUEST_WATCH_WORD base=eax offset={d} address=0x{X:0>8} value=0x{X:0>8}\n", .{
            relative,
            address,
            value,
        });
    }
    if (addSigned(ex.regs.eax, -4)) |metadata_address| {
        if (read32(ex, metadata_address)) |metadata| {
            std.debug.print("PE32_GUEST_WATCH_META pointer=0x{X:0>8}\n", .{metadata});
            for ([_]u32{ 0, 4, 8, 12, 16, 20, 24, 28 }) |relative| {
                const address = std.math.add(u32, metadata, relative) catch continue;
                const value = read32(ex, address) orelse continue;
                std.debug.print("PE32_GUEST_WATCH_META_WORD offset={d} address=0x{X:0>8} value=0x{X:0>8}\n", .{
                    relative,
                    address,
                    value,
                });
            }
        }
    }
}

test "watchpoint signed offsets stay within guest address width" {
    try std.testing.expectEqual(@as(?u32, 0x1000), addSigned(0x1010, -16));
    try std.testing.expectEqual(@as(?u32, 0x1014), addSigned(0x1010, 4));
    try std.testing.expectEqual(@as(?u32, null), addSigned(0, -1));
    try std.testing.expectEqual(@as(?u32, null), addSigned(std.math.maxInt(u32), 1));
}
