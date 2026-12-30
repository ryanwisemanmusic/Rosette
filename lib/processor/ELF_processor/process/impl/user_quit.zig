//! The user closed the game: bring its threads to rest before the process
//! ends, on the thread that runs the windows.
//!
//! Up to 2026-12-29 closing the window of a 64-bit program ended nothing. The
//! game went on unseen until it was quit from the Dock, and that ran the
//! destructors of the graphics driver under threads that were still inside
//! it: two of the runner's crash reports of that week are of this.

const std = @import("std");
const process = @import("../../process.zig");
const ElfState = process.ElfState;
const concurrency = process.__ProcessInternals._concurrency;

pub const Limits = struct {
    /// A saved game is several writes. Once this long has passed without one,
    /// the last file is taken to be whole.
    quiet_ns: u64 = 250 * std.time.ns_per_ms,
    /// A program that never stops writing (a log) gets this long.
    writing_ns: u64 = 1500 * std.time.ns_per_ms,
    /// A thread inside the driver may need seconds; it is left there.
    threads_ns: u64 = 1000 * std.time.ns_per_ms,
};

pub const Outcome = struct {
    /// How long the program was still allowed to write files.
    writing_ns: u64,
    wrote: bool,
    /// Threads that had not come to rest when the time was up.
    running: u32,
};

pub fn stop(self: *ElfState, limits: Limits) Outcome {
    const started = concurrency.monotonicNanoseconds();
    const wrote = finishWriting(self, limits);
    const stopping = concurrency.monotonicNanoseconds();
    self.parallel_guest_termination.store(true, .release);
    // Not joined: a thread that does not come back must not keep the user.
    for (self.windows_guest_threads) |*thread| if (thread.parallel_worker.isStarted()) thread.parallel_worker.requestStop();
    self.parallel_guest_wake_hub.notify();
    while (atWork(self) != 0 and concurrency.monotonicNanoseconds() -| stopping < limits.threads_ns) pause();
    return .{ .writing_ns = stopping -| started, .wrote = wrote, .running = atWork(self) };
}

fn finishWriting(self: *ElfState, limits: Limits) bool {
    const first = @atomicLoad(u64, &self.windows_file_write_calls, .monotonic);
    var seen = first;
    const started = concurrency.monotonicNanoseconds();
    var last = started;
    while (true) {
        const now = concurrency.monotonicNanoseconds();
        const writes = @atomicLoad(u64, &self.windows_file_write_calls, .monotonic);
        if (writes != seen) {
            seen = writes;
            last = now;
        }
        if (now -| last >= limits.quiet_ns or now -| started >= limits.writing_ns) return seen != first;
        pause();
    }
}

/// Guest threads whose host thread still runs, this one aside.
fn atWork(self: *ElfState) u32 {
    const gate = self.guest_execution_gate.snapshot();
    const mine: u32 = @intFromBool(self.guest_execution_gate.isCurrentThreadRegistered());
    return gate.executors -| mine;
}

fn pause() void {
    const time: std.c.timespec = .{ .sec = 0, .nsec = 5 * std.time.ns_per_ms };
    _ = std.c.nanosleep(&time, null);
}
