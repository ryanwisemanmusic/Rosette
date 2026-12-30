//! CRT string comparison and guest C-string snapshots.

const rt_parent = @import("../../windows_runtime.zig");
const std = @import("std");
const tso_memory = @import("tso_memory");

/// ASCII case-insensitive comparison with the C ordering contract: negative,
/// zero, or positive, comparing at most `limit` characters.
pub fn caseInsensitiveCompare(lhs: []const u8, rhs: []const u8, limit: usize) i32 {
    const count = @min(limit, @min(lhs.len, rhs.len));
    for (lhs[0..count], rhs[0..count]) |left, right| {
        const a = std.ascii.toLower(left);
        const b = std.ascii.toLower(right);
        if (a != b) return @as(i32, a) - @as(i32, b);
    }
    if (count == limit) return 0;
    if (lhs.len == rhs.len) return 0;
    return if (lhs.len < rhs.len) -1 else 1;
}

/// C strcmp/strncmp ordering over snapshots whose lengths exclude the NUL.
/// Reaching the requested bound is equality even when either full string has
/// additional bytes beyond that bound.
pub fn compareCrtStrings(lhs: []const u8, rhs: []const u8, limit: usize) i32 {
    const count = @min(limit, @min(lhs.len, rhs.len));
    for (lhs[0..count], rhs[0..count]) |left, right| {
        if (left != right) return @as(i32, left) - @as(i32, right);
    }
    if (count == limit) return 0;
    if (lhs.len == rhs.len) return 0;
    return if (lhs.len < rhs.len) -1 else 1;
}

test "bounded CRT string comparison stops at the requested count" {
    try std.testing.expectEqual(@as(i32, 0), compareCrtStrings("memory:$", "memory:", 7));
    try std.testing.expectEqual(@as(i32, 0), compareCrtStrings("anything", "different", 0));
    try std.testing.expect(compareCrtStrings("memory:$", "memory:", 8) > 0);
    try std.testing.expect(compareCrtStrings("abc", "abcd", 4) < 0);
    try std.testing.expectEqual(@as(i32, 0), compareCrtStrings("abcX", "abcY", 3));
    try std.testing.expect(compareCrtStrings("\xff", "\x01", 1) > 0);
}

pub const GuestCStringSnapshot = struct {
    borrowed: []const u8 = &.{},
    owned: ?[]u8 = null,
    allocator: ?std.mem.Allocator = null,
    length: usize = 0,

    pub fn bytes(self: GuestCStringSnapshot) []const u8 {
        if (self.owned) |storage| return storage[0..self.length];
        return self.borrowed[0..self.length];
    }

    pub fn deinit(self: GuestCStringSnapshot) void {
        if (self.owned) |storage| {
            if (self.allocator) |allocator| allocator.free(storage);
        }
    }
};

pub const GuestByteSnapshot = struct {
    borrowed: []const u8 = &.{},
    owned: ?[]u8 = null,
    allocator: ?std.mem.Allocator = null,
    length: usize = 0,

    pub fn bytes(self: GuestByteSnapshot) []const u8 {
        if (self.owned) |storage| return storage[0..self.length];
        return self.borrowed[0..self.length];
    }

    pub fn deinit(self: GuestByteSnapshot) void {
        if (self.owned) |storage| {
            if (self.allocator) |allocator| allocator.free(storage);
        }
    }
};

pub fn guestByteSnapshot(state: anytype, address: u64, count: u64) ?GuestByteSnapshot {
    if (count > std.math.maxInt(usize)) return null;
    if (count == 0) return .{};
    const source = state.guestMemoryConst(address, count) orelse return null;
    const State = @TypeOf(state.*);
    if (comptime @hasField(State, "allocator")) {
        const length: usize = @intCast(count);
        const allocator: std.mem.Allocator = state.allocator;
        const storage = allocator.alloc(u8, length) catch return null;
        if (length != 0) tso_memory.copyInCoordinated(storage, source);
        return .{ .owned = storage, .allocator = allocator, .length = length };
    }
    return .{ .borrowed = source, .length = source.len };
}

pub fn snapshotGuestBytes(state: anytype, address: u64, destination: []u8) ?[]const u8 {
    if (destination.len == 0) return &.{};
    const State = @TypeOf(state.*);
    if (comptime @hasDecl(State, "copyFromGuest")) {
        if (!state.copyFromGuest(destination, address)) return null;
    } else {
        const source = state.guestMemoryConst(address, @intCast(destination.len)) orelse return null;
        tso_memory.copyInCoordinated(destination, source);
    }
    return destination;
}

pub fn compareGuestByteRanges(state: anytype, left: u64, right: u64, count: u64, ignore_ascii_case: bool) ?i32 {
    var left_buffer: [512]u8 = undefined;
    var right_buffer: [512]u8 = undefined;
    var offset: u64 = 0;
    while (offset < count) {
        const chunk_length: usize = @intCast(@min(count - offset, left_buffer.len));
        const left_address = std.math.add(u64, left, offset) catch return null;
        const right_address = std.math.add(u64, right, offset) catch return null;
        const left_source = state.guestMemoryConst(left_address, @intCast(chunk_length)) orelse return null;
        const right_source = state.guestMemoryConst(right_address, @intCast(chunk_length)) orelse return null;
        tso_memory.copyInCoordinated(left_buffer[0..chunk_length], left_source);
        tso_memory.copyInCoordinated(right_buffer[0..chunk_length], right_source);
        for (left_buffer[0..chunk_length], right_buffer[0..chunk_length]) |a, b| {
            const lhs = if (ignore_ascii_case) std.ascii.toLower(a) else a;
            const rhs = if (ignore_ascii_case) std.ascii.toLower(b) else b;
            if (lhs != rhs) return @as(i32, lhs) - @as(i32, rhs);
        }
        offset += chunk_length;
    }
    return 0;
}

pub fn deinitCrtCStringSnapshot(snapshot: GuestCStringSnapshot) void {
    snapshot.deinit();
}

pub fn crtCStringSnapshotBytes(snapshot: GuestCStringSnapshot) []const u8 {
    return snapshot.bytes();
}

/// `strnlen`: at most `maximum` bytes, and an unterminated buffer that long
/// is an answer rather than a fault.
pub fn crtBoundedLength(state: anytype, address: u64, maximum: usize) u64 {
    if (maximum == 0) return 0;
    const State = @TypeOf(state.*);
    if (comptime @hasDecl(State, "guestMemoryTailConst")) {
        const tail = state.guestMemoryTailConst(address, maximum) orelse {
            if (comptime @hasDecl(State, "noteWindowsCrtUnreadable")) state.noteWindowsCrtUnreadable(address, maximum);
            return 0;
        };
        return @as(u64, @intCast(tso_memory.findCStringEndCoordinated(tail) orelse tail.len));
    }
    const value = rt_parent.guestCString(state, address) orelse return 0;
    return @min(value.len, maximum);
}

/// A C runtime memory argument Rosette could not reach.
pub fn noteCrtMemoryUnreadable(state: anytype, address: u64, length: u64, direct_return_rip: ?u64) void {
    const State = @TypeOf(state.*);
    if (comptime @hasDecl(State, "noteWindowsCrtUnreadableFrom")) {
        // A direct IAT shortcut has not pushed its return address; any other
        // call into the import has, and it is at [rsp].
        const return_rip = direct_return_rip orelse state.read64(rt_parent.guestStateField(state, "regs").*.rsp);
        state.noteWindowsCrtUnreadableFrom(address, length, return_rip);
    } else if (comptime @hasDecl(State, "noteWindowsCrtUnreadable")) {
        state.noteWindowsCrtUnreadable(address, length);
    }
}
