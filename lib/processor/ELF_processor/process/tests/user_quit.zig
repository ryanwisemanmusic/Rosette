//! The user closes the game while its threads run and one of them saves.
const P = @import("../../process.zig");
const I = P.__ProcessInternals;
const std = I._std;
const t = std.testing;
const quit = I._user_quit;
const ElfState = P.ElfState;

const image: u64 = 0x140000000;

/// Four threads that never end by themselves.
fn running() !*ElfState {
    const state = try t.allocator.create(ElfState);
    errdefer t.allocator.destroy(state);
    state.* = ElfState.initWithMemory(t.allocator, 8 * 1024 * 1024);
    errdefer state.deinit();
    state.mem_base = image;
    state.mem_size = state.mem.len;
    state.image_low = image;
    state.image_high = image + 0x10000;
    state.heap_next = image + 0x20000;
    state.guest_heap_limit = image + state.mem_size - 0x10000;
    state.windows_process_peb = image + 0x8000;
    state.windows_runtime_enabled = true;
    const endless = [_]u8{
        0x48, 0xFF, 0x01, // inc qword [rcx]
        0xEB, 0xFB, // jmp 0
    };
    @memcpy(state.mem[0x1000..][0..endless.len], &endless);
    state.configureWindowsExecutableRanges(&.{.{ .guest_base = image + 0x1000, .length = 0x1000 }});
    state.setParallelGuestExecution(true);
    for (0..4) |index| try t.expect(state.enqueueWindowsGuestThread(0xF000000000000001 + index, image + 0x1000, image + 0xA000 + index * 64, 64 * 1024, true));
    for (0..4) |_| _ = state.serviceWindowsGuestThreads(64);
    for (state.windows_guest_threads[0..4]) |*thread| try t.expect(thread.parallel_worker.isStarted());
    return state;
}

fn close(state: *ElfState) void {
    state.setParallelGuestExecution(false);
    state.deinit();
    t.allocator.destroy(state);
}

/// A saved game: `count` writes, `gap_ms` apart.
const Saver = struct {
    state: *ElfState,
    count: u64,
    gap_ms: i64,

    fn save(self: Saver) void {
        const gap: std.c.timespec = .{ .sec = 0, .nsec = self.gap_ms * std.time.ns_per_ms };
        for (0..self.count) |_| {
            _ = std.c.nanosleep(&gap, null);
            _ = @atomicRmw(u64, &self.state.windows_file_write_calls, .Add, 1, .monotonic);
        }
    }
};

test "user quit: a save in progress is let finish, then every thread is stopped" {
    const state = try running();
    defer close(state);
    const saver = try std.Thread.spawn(.{}, Saver.save, .{Saver{ .state = state, .count = 8, .gap_ms = 40 }});
    const outcome = quit.stop(state, .{});
    saver.join();
    try t.expect(outcome.wrote);
    // All eight, and the quiet after the last.
    try t.expect(outcome.writing_ns >= (8 * 40 + 250) * std.time.ns_per_ms);
    try t.expectEqual(@as(u32, 0), outcome.running);
    const counts = state.read64(image + 0xA000);
    try t.expect(counts != 0);
    try t.expectEqual(counts, state.read64(image + 0xA000));
}

test "user quit: a program that never stops writing is not waited for" {
    const state = try running();
    defer close(state);
    const saver = try std.Thread.spawn(.{}, Saver.save, .{Saver{ .state = state, .count = 40, .gap_ms = 10 }});
    const outcome = quit.stop(state, .{ .quiet_ns = 100 * std.time.ns_per_ms, .writing_ns = 200 * std.time.ns_per_ms });
    saver.join();
    try t.expect(outcome.wrote and outcome.writing_ns < 390 * std.time.ns_per_ms);
    try t.expectEqual(@as(u32, 0), outcome.running);
}
