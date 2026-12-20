//! Small cdecl callback calls into already mapped guest code.
//!
//! This is used for host APIs such as scandir that accept callbacks. It keeps
//! execution inside Rosette's normal x86 instruction engine and never calls a
//! guest address as a native host function pointer.

const std = @import("std");

pub const GuestAllocator = *const fn (*anyopaque, u32) ?u32;

const callback_stack_size: u32 = 64 * 1024;
const callback_return_sentinel: u32 = 0xFFFF_FFF0;

pub fn callOneArgument(
    executor: anytype,
    thunks: anytype,
    exec_next: anytype,
    allocator_context: *anyopaque,
    allocate_guest: GuestAllocator,
    target: u32,
    argument: u32,
    instruction_limit: u64,
) ?u32 {
    if (executor.terminated) return null;
    const stack_base = allocate_guest(allocator_context, callback_stack_size) orelse return null;
    const stack_end = stack_base + callback_stack_size;
    const stack_pointer = stack_end - 8;
    executor.mem.write32(stack_pointer, callback_return_sentinel);
    executor.mem.write32(stack_pointer + 4, argument);

    const saved_registers = executor.regs;
    const saved_stop = executor.raw_stop_eip;
    const saved_terminated = executor.terminated;
    const saved_exit_code = executor.exit_code;
    defer {
        executor.regs = saved_registers;
        executor.raw_stop_eip = saved_stop;
        executor.terminated = saved_terminated;
        executor.exit_code = saved_exit_code;
    }

    executor.regs.esp = stack_pointer;
    executor.regs.eip = target;
    executor.raw_stop_eip = callback_return_sentinel;

    var steps: u64 = 0;
    while (steps < instruction_limit and
        executor.regs.eip != callback_return_sentinel and
        !executor.terminated) : (steps += 1)
    {
        if (!exec_next(executor, thunks)) return null;
    }
    if (executor.terminated or executor.regs.eip != callback_return_sentinel) return null;
    return executor.regs.eax;
}

test "guest callback uses cdecl arguments and restores caller registers" {
    const Mock = struct {
        const Registers = struct { eax: u32, esp: u32, eip: u32 };
        const Memory = struct {
            addresses: [2]u32 = .{ 0, 0 },
            values: [2]u32 = .{ 0, 0 },
            writes: usize = 0,
            fn write32(self: *@This(), address: u32, value: u32) void {
                self.addresses[self.writes] = address;
                self.values[self.writes] = value;
                self.writes += 1;
            }
        };
        const Executor = struct {
            regs: Registers,
            raw_stop_eip: u32 = 0,
            terminated: bool = false,
            exit_code: u32 = 0,
            mem: Memory = .{},
        };
        const Allocator = struct {
            base: u32 = 0x1000,
            size: u32 = 0,
            fn allocate(context: *anyopaque, size: u32) ?u32 {
                const self: *@This() = @ptrCast(@alignCast(context));
                self.size = size;
                return self.base;
            }
        };
        const Thunks = struct {};

        fn execNext(executor: *Executor, _: *Thunks) bool {
            executor.regs.eax = 0x5A;
            executor.regs.eip = executor.raw_stop_eip;
            return true;
        }
    };

    var executor = Mock.Executor{ .regs = .{ .eax = 3, .esp = 0x8000, .eip = 0x2000 } };
    var thunks = Mock.Thunks{};
    var allocator = Mock.Allocator{};
    const result = callOneArgument(
        &executor,
        &thunks,
        Mock.execNext,
        &allocator,
        Mock.Allocator.allocate,
        0x4000,
        0x1234,
        32,
    );

    try std.testing.expectEqual(@as(?u32, 0x5A), result);
    try std.testing.expectEqual(@as(u32, 0x1000 + 64 * 1024 - 8), executor.mem.addresses[0]);
    try std.testing.expectEqual(callback_return_sentinel, executor.mem.values[0]);
    try std.testing.expectEqual(@as(u32, 0x1000 + 64 * 1024 - 4), executor.mem.addresses[1]);
    try std.testing.expectEqual(@as(u32, 0x1234), executor.mem.values[1]);
    try std.testing.expectEqual(@as(u32, 64 * 1024), allocator.size);
    try std.testing.expectEqual(@as(u32, 3), executor.regs.eax);
    try std.testing.expectEqual(@as(u32, 0x8000), executor.regs.esp);
    try std.testing.expectEqual(@as(u32, 0x2000), executor.regs.eip);
    try std.testing.expectEqual(@as(u32, 0), executor.raw_stop_eip);
}
