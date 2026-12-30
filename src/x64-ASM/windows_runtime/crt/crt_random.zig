//! MSVC CRT rand/srand process state. The LCG state lives in the guest
//! process object and is updated atomically so concurrent guest callers do
//! not race through the host's translated execution threads.

const std = @import("std");

pub fn handle(comptime api: type, state: anytype, name: []const u8, direct_return_rip: ?u64) bool {
    if (std.mem.eql(u8, name, "srand")) {
        const seed: u32 = @truncate(api._arg(state, 0, direct_return_rip));
        @atomicStore(u32, &state.windows_crt_rand_state, seed, .monotonic);
        api._finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "rand")) {
        const seed = advanceSeed(&state.windows_crt_rand_state);
        api._guestStateField(state, "regs").*.rax = (seed >> 16) & 0x7fff;
        api._finish(state, direct_return_rip);
        return true;
    }
    return false;
}

fn advanceSeed(seed_pointer: *u32) u32 {
    var observed = @atomicLoad(u32, seed_pointer, .monotonic);
    while (true) {
        const next = observed *% 214013 +% 2531011;
        if (@cmpxchgWeak(u32, seed_pointer, observed, next, .monotonic, .monotonic) == null) return next;
        observed = @atomicLoad(u32, seed_pointer, .monotonic);
    }
}

const TestState = struct {
    regs: struct { rax: u64 = 0, rcx: u64 = 0, rip: u64 = 0 } = .{},
    windows_crt_rand_state: u32 = 1,
};

const TestApi = struct {
    fn _arg(state: anytype, index: usize, direct_return_rip: ?u64) u64 {
        _ = direct_return_rip;
        return if (index == 0) state.regs.rcx else 0; // guest_context: owner -- single-context test fixture
    }

    fn _guestStateField(state: anytype, comptime field: []const u8) @TypeOf(&@field(state.*, field)) {
        return &@field(state.*, field);
    }

    fn _finish(state: anytype, direct_return_rip: ?u64) void {
        state.regs.rip = direct_return_rip orelse 0; // guest_context: owner -- single-context test fixture
    }
};

test "MSVC rand follows the seeded 15-bit sequence and srand resets it" {
    var state = TestState{};
    try std.testing.expect(handle(TestApi, &state, "rand", null));
    try std.testing.expectEqual(@as(u64, 41), state.regs.rax); // guest_context: owner -- single-context test fixture
    try std.testing.expect(handle(TestApi, &state, "rand", null));
    try std.testing.expectEqual(@as(u64, 18467), state.regs.rax); // guest_context: owner -- single-context test fixture

    state.regs.rcx = 1; // guest_context: owner -- single-context test fixture
    try std.testing.expect(handle(TestApi, &state, "srand", 0x2000));
    try std.testing.expectEqual(@as(u64, 0x2000), state.regs.rip); // guest_context: owner -- single-context test fixture
    try std.testing.expect(handle(TestApi, &state, "rand", null));
    try std.testing.expectEqual(@as(u64, 41), state.regs.rax); // guest_context: owner -- single-context test fixture
}

test "MSVC rand wraps the seed in unsigned 32-bit arithmetic" {
    var seed: u32 = std.math.maxInt(u32);
    _ = advanceSeed(&seed);
    try std.testing.expectEqual(@as(u32, 2_316_998), seed);
}
