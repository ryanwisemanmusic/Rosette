//! Ending the process when the user closes the game's window, chooses Quit, or
//! quits it from the Dock or the library.
//!
//! The process leaves by `_exit`: `exit` would run the destructors of the
//! graphics driver, and a thread may still be compiling a shader in it.

const std = @import("std");
const builtin = @import("builtin");
const pe64_runtime = @import("pe64_runtime.zig");
const macos_launch = @import("macos_runner_launch.zig");

extern fn rosette_macho_native_set_quit_handler(handler: ?*const fn () callconv(.c) void) void;
extern "c" fn fflush(stream: ?*anyopaque) c_int;
extern "c" fn _exit(status: c_int) noreturn;

/// Longer than everything `end` waits for. What keeps it past this is a lock
/// a stopped thread holds, and the user has waited enough.
const patience_ns = 6 * std.time.ns_per_s;

/// Once a 64-bit program is about to run. A 32-bit one is told by its
/// message loop instead.
pub fn install() void {
    if (comptime builtin.target.os.tag != .macos) return;
    rosette_macho_native_set_quit_handler(end);
}

pub fn remove() void {
    if (comptime builtin.target.os.tag != .macos) return;
    rosette_macho_native_set_quit_handler(null);
}

fn end() callconv(.c) void {
    if (std.Thread.spawn(.{}, giveUp, .{})) |thread| thread.detach() else |_| {}
    pe64_runtime.finishForUser();
    _ = fflush(null);
    macos_launch.reportExit(true);
    _exit(0);
}

fn giveUp() void {
    const time: std.c.timespec = .{ .sec = patience_ns / std.time.ns_per_s, .nsec = 0 };
    _ = std.c.nanosleep(&time, null);
    macos_launch.reportExit(true);
    _exit(0);
}
