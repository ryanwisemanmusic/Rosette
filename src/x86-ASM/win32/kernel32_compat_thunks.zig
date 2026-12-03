//! PE32 Kernel32 compatibility calls used by installer helper DLLs.
//! All memory remains in the bounded guest heap; no host heap pointers enter
//! the guest address space.
const std = @import("std");
const Executor = @import("../instruction_operations.zig").Executor;
const abi = @import("../abi_handshake.zig");
const heap = @import("../heap/runtime.zig");
const execution_engine = @import("../execution_engine.zig");

fn guestSlice(ex: *Executor, address: u32, length: usize) ?[]u8 {
    if (address < ex.mem.base) return null;
    const offset: usize = @intCast(address - ex.mem.base);
    if (offset > ex.mem.data.len or length > ex.mem.data.len - offset) return null;
    return ex.mem.data[offset .. offset + length];
}

fn heapReAlloc(ex: *Executor) void {
    const frame = abi.CallFrame.raw(ex, 4);
    const heap_handle = frame.arg(0);
    const flags = frame.arg(1);
    const old_address = frame.arg(2);
    const new_size = frame.arg(3);
    if (heap_handle != heap.process_heap_handle or old_address == 0 or
        flags & 0x10 != 0 or heap.querySize("HeapReAlloc", heap_handle, 0, old_address) == std.math.maxInt(u32))
    {
        ex.win32_last_error = 6;
        frame.finish(0);
        return;
    }
    const old_size = heap.querySize("HeapReAlloc", heap_handle, 0, old_address);
    const old_bytes = guestSlice(ex, old_address, old_size) orelse {
        ex.win32_last_error = 998;
        frame.finish(0);
        return;
    };
    const new_address = heap.alloc("HeapReAlloc", heap_handle, flags, new_size);
    const new_bytes = guestSlice(ex, new_address, @intCast(@max(new_size, 1))) orelse {
        if (new_address != 0) _ = heap.free("HeapReAlloc rollback", heap_handle, 0, new_address);
        ex.win32_last_error = 8;
        frame.finish(0);
        return;
    };
    if (flags & 0x8 != 0) @memset(new_bytes, 0);
    const copied: usize = @intCast(@min(old_size, new_size));
    @memcpy(new_bytes[0..copied], old_bytes[0..copied]);
    _ = heap.free("HeapReAlloc old block", heap_handle, 0, old_address);
    ex.win32_last_error = 0;
    frame.finish(new_address);
}

fn initializeCriticalSectionAndSpinCount(ex: *Executor) void {
    const frame = abi.CallFrame.raw(ex, 2);
    const address = frame.arg(0);
    const spin_count = frame.arg(1);
    const section = guestSlice(ex, address, 24) orelse {
        ex.win32_last_error = 998;
        frame.finish(0);
        return;
    };
    @memset(section, 0);
    std.mem.writeInt(u32, section[4..8], std.math.maxInt(u32), .little);
    std.mem.writeInt(u32, section[20..24], spin_count, .little);
    ex.win32_last_error = 0;
    frame.finish(1);
}

fn setStdHandle(ex: *Executor) void {
    const frame = abi.CallFrame.raw(ex, 2);
    const selector = frame.arg(0);
    const handle = frame.arg(1);
    const index: usize = switch (selector) {
        0xFFFF_FFF6 => 0,
        0xFFFF_FFF5 => 1,
        0xFFFF_FFF4 => 2,
        else => {
            ex.win32_last_error = 87;
            frame.finish(0);
            return;
        },
    };
    if (handle == 0 or handle == std.math.maxInt(u32)) {
        ex.win32_last_error = 6;
        frame.finish(0);
        return;
    }
    ex.pe32_std_handles[index] = handle;
    ex.win32_last_error = 0;
    frame.finish(1);
}

fn writeConsole(ex: *Executor, wide: bool) void {
    const frame = abi.CallFrame.raw(ex, 5);
    const handle = frame.arg(0);
    const buffer = frame.arg(1);
    const length = frame.arg(2);
    const written_address = frame.arg(3);
    if (length > 1_048_576 or (handle != ex.pe32_std_handles[1] and handle != ex.pe32_std_handles[2])) {
        ex.win32_last_error = 6;
        frame.finish(0);
        return;
    }
    const bytes_needed = std.math.mul(usize, @intCast(length), if (wide) 2 else 1) catch {
        ex.win32_last_error = 87;
        frame.finish(0);
        return;
    };
    if (guestSlice(ex, buffer, bytes_needed) == null) {
        ex.win32_last_error = 998;
        frame.finish(0);
        return;
    }
    if (written_address != 0) {
        const written = guestSlice(ex, written_address, 4) orelse {
            ex.win32_last_error = 998;
            frame.finish(0);
            return;
        };
        std.mem.writeInt(u32, written[0..4], length, .little);
    }
    ex.win32_last_error = 0;
    frame.finish(1);
}

fn writeConsoleA(ex: *Executor) void {
    writeConsole(ex, false);
}

fn writeConsoleW(ex: *Executor) void {
    writeConsole(ex, true);
}

fn writePrivateProfileStringA(ex: *Executor) void {
    const frame = abi.CallFrame.raw(ex, 4);
    // Installer helpers use this for optional profile persistence. This
    // compatibility runner keeps profile writes private to the guest and does
    // not mutate the host filesystem; acknowledge valid bounded string inputs.
    for (0..4) |index| {
        const address = frame.arg(@intCast(index));
        if (address == 0) continue; // Win32 NULL parameters also request flushes.
        const start = guestSlice(ex, address, 1) orelse {
            ex.win32_last_error = 998;
            frame.finish(0);
            return;
        };
        _ = start;
        var terminated = false;
        var cursor = address;
        for (0..4096) |_| {
            const byte = guestSlice(ex, cursor, 1) orelse break;
            if (byte[0] == 0) {
                terminated = true;
                break;
            }
            cursor +%= 1;
        }
        if (!terminated) {
            ex.win32_last_error = 87;
            frame.finish(0);
            return;
        }
    }
    ex.win32_last_error = 0;
    frame.finish(1);
}

fn getEnvironmentStringsA(ex: *Executor) void {
    const frame = abi.CallFrame.raw(ex, 0);
    if (ex.pe32_environment_a_address != 0) {
        frame.finish(ex.pe32_environment_a_address);
        return;
    }
    const address = heap.alloc("GetEnvironmentStrings", heap.process_heap_handle, 0, 2);
    const bytes = guestSlice(ex, address, 2) orelse {
        ex.win32_last_error = 8;
        frame.finish(0);
        return;
    };
    @memset(bytes, 0);
    ex.pe32_environment_a_address = address;
    ex.win32_last_error = 0;
    frame.finish(address);
}

pub fn register(ex: *Executor) void {
    ex.import_table.put("HeapReAlloc", heapReAlloc) catch {};
    ex.import_table.put("InitializeCriticalSectionAndSpinCount", initializeCriticalSectionAndSpinCount) catch {};
    ex.import_table.put("SetStdHandle", setStdHandle) catch {};
    ex.import_table.put("WriteConsoleA", writeConsoleA) catch {};
    ex.import_table.put("WriteConsoleW", writeConsoleW) catch {};
    ex.import_table.put("WritePrivateProfileStringA", writePrivateProfileStringA) catch {};
    ex.import_table.put("GetEnvironmentStrings", getEnvironmentStringsA) catch {};
}

pub fn registerDynamicTargets(ex: *const Executor) void {
    execution_engine.addIatDirectTargetForModule(ex, 0x7F20_0007, "kernel32.dll", "HeapReAlloc");
    execution_engine.addIatDirectTargetForModule(ex, 0x7F20_0008, "kernel32.dll", "InitializeCriticalSectionAndSpinCount");
    execution_engine.addIatDirectTargetForModule(ex, 0x7F20_0009, "kernel32.dll", "SetStdHandle");
    execution_engine.addIatDirectTargetForModule(ex, 0x7F20_000A, "kernel32.dll", "WriteConsoleA");
    execution_engine.addIatDirectTargetForModule(ex, 0x7F20_000B, "kernel32.dll", "WriteConsoleW");
    execution_engine.addIatDirectTargetForModule(ex, 0x7F20_000C, "kernel32.dll", "WritePrivateProfileStringA");
    execution_engine.addIatDirectTargetForModule(ex, 0x7F20_000D, "kernel32.dll", "GetEnvironmentStrings");
}

test "HeapReAlloc preserves guest bytes and writes through guest-owned storage" {
    var ex = Executor.init(std.testing.allocator, 4096);
    defer ex.deinit();
    ex.mem.base = 0x0200_0000;
    ex.regs.esp = ex.mem.base + 3072;
    const initial = heap.alloc("HeapReAlloc test", heap.process_heap_handle, 0, 8);
    const input = guestSlice(&ex, initial, 8).?;
    @memcpy(input, "rossette");
    register(&ex);
    ex.push(16);
    ex.push(initial);
    ex.push(0);
    ex.push(heap.process_heap_handle);
    ex.dispatch_import("HeapReAlloc");
    try std.testing.expect(ex.regs.eax != 0);
    try std.testing.expectEqualStrings("rossette", guestSlice(&ex, ex.regs.eax, 8).?);
}

const testing = std.testing;
