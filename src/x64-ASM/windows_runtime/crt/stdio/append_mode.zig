//! Append streams ("a", L"a+b", _O_APPEND).
//!
//! Windows keeps two promises for them: every write lands at the end of the
//! file whatever the position is, and an "a+" stream starts reading at the
//! beginning. Rosette put the position of an "a+" stream at the end instead,
//! so the first read returned nothing. Xenia opens its shader and pipeline
//! storage that way and reads the header first: it found "no header", cut
//! both files to zero bytes and learned every shader again during play, in
//! every run (2026-12-23).
const std = @import("std");

/// The CRT's _O_APPEND.
pub const O_APPEND: u32 = 0x0008;

/// Called once, after a stream or descriptor was opened.
pub fn opened(state: anytype, slot: anytype, append: bool, readable: bool) void {
    if (!append) return;
    if (comptime @hasField(@TypeOf(slot.*), "append")) slot.append = true;
    // Nothing can be read from a write-only stream, so its position only
    // shows in ftell; keep reporting where the next write goes.
    if (!readable) toEnd(state, slot);
}

/// Called before each write: an append stream writes at the end.
pub fn beforeWrite(state: anytype, slot: anytype) void {
    if (comptime !@hasField(@TypeOf(slot.*), "append")) return;
    if (slot.append) toEnd(state, slot);
}

fn toEnd(state: anytype, slot: anytype) void {
    const io = state.windows_host_io orelse return;
    const file = slot.file orelse return;
    if (file.stat(io)) |stat| slot.offset = stat.size else |_| {}
}
