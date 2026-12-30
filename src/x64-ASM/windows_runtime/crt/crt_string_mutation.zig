//! Stateful C string writes that must be performed in guest memory.

const std = @import("std");

pub fn handle(comptime api: type, state: anytype, name: []const u8, direct_return_rip: ?u64) bool {
    if (std.mem.eql(u8, name, "strtok_s")) return handleStrtokS(api, state, direct_return_rip);
    if (std.mem.eql(u8, name, "wcscat_s")) return handleWcscatS(api, state, direct_return_rip);
    if (!std.mem.eql(u8, name, "strcat")) return false;

    const destination = api._arg(state, 0, direct_return_rip);
    const source_address = api._arg(state, 1, direct_return_rip);
    const destination_snapshot = api._crtCStringOrNull(state, destination) orelse {
        fail(api, state, direct_return_rip);
        return true;
    };
    defer api._deinitCrtCStringSnapshot(destination_snapshot);
    const source_snapshot = api._crtCStringOrNull(state, source_address) orelse {
        fail(api, state, direct_return_rip);
        return true;
    };
    defer api._deinitCrtCStringSnapshot(source_snapshot);

    const destination_bytes = api._crtCStringSnapshotBytes(destination_snapshot);
    const source_bytes = api._crtCStringSnapshotBytes(source_snapshot);
    const append_address = std.math.add(u64, destination, @intCast(destination_bytes.len)) catch {
        fail(api, state, direct_return_rip);
        return true;
    };
    const append_capacity = std.math.add(u64, @intCast(source_bytes.len), 1) catch {
        fail(api, state, direct_return_rip);
        return true;
    };

    // `strcat` has no capacity argument. Validate precisely the suffix it
    // writes, then use the runtime's coordinated guest writer so the append
    // stays visible to parallel guest readers and preserves guest TSO order.
    if (!api._guestRangeAvailable(state, append_address, append_capacity) or
        api._copyGuestString(state, append_address, append_capacity, source_bytes) != source_bytes.len)
    {
        api._noteCrtMemoryUnreadable(state, append_address, append_capacity, direct_return_rip);
        fail(api, state, direct_return_rip);
        return true;
    }

    api._guestStateField(state, "windows_last_error").* = 0;
    api._guestStateField(state, "regs").*.rax = destination;
    api._finish(state, direct_return_rip);
    return true;
}

fn handleWcscatS(comptime api: type, state: anytype, direct_return_rip: ?u64) bool {
    const destination = api._arg(state, 0, direct_return_rip);
    const capacity_units = api._arg(state, 1, direct_return_rip);
    const source = api._arg(state, 2, direct_return_rip);
    const errno_storage = state;

    if (destination == 0) {
        returnInvalidParameter(api, state, direct_return_rip, errno_storage, 22, false, 0);
        return true;
    }
    if (capacity_units == 0) {
        returnInvalidParameter(api, state, direct_return_rip, errno_storage, 34, false, 0);
        return true;
    }
    if (!api._guestRangeAvailable(state, destination, 2)) {
        returnInvalidParameter(api, state, direct_return_rip, errno_storage, 22, false, 0);
        return true;
    }

    // Scan only within the caller's declared destination capacity and a
    // bounded runtime ceiling. A missing terminator is an invalid parameter;
    // leave the caller's buffer untouched in that case.
    const scan_limit: u64 = 1 << 19;
    const bounded_capacity = @min(capacity_units, scan_limit);
    var destination_length: u64 = 0;
    var terminated = false;
    while (destination_length < bounded_capacity) : (destination_length += 1) {
        const unit = api._guestWideUnit(state, destination, @intCast(destination_length)) orelse {
            returnInvalidParameter(api, state, direct_return_rip, errno_storage, 22, false, 0);
            return true;
        };
        if (unit == 0) {
            terminated = true;
            break;
        }
    }
    if (!terminated) {
        returnInvalidParameter(api, state, direct_return_rip, errno_storage, 22, false, 0);
        return true;
    }

    if (source == 0) {
        returnInvalidParameter(api, state, direct_return_rip, errno_storage, 22, true, destination);
        return true;
    }

    const remaining_units = capacity_units - destination_length;
    const bounded_remaining = @min(remaining_units, scan_limit);
    var source_length: u64 = 0;
    var source_terminated = false;
    while (source_length < bounded_remaining) : (source_length += 1) {
        const unit = api._guestWideUnit(state, source, @intCast(source_length)) orelse {
            returnInvalidParameter(api, state, direct_return_rip, errno_storage, 22, true, destination);
            return true;
        };
        if (unit == 0) {
            source_terminated = true;
            break;
        }
    }
    if (!source_terminated) {
        // The destination has a valid terminator, but the source plus its
        // terminator cannot fit in the remaining declared elements.
        returnInvalidParameter(api, state, direct_return_rip, errno_storage, 34, true, destination);
        return true;
    }

    for (0..source_length) |index| {
        const unit = api._guestWideUnit(state, source, index) orelse {
            returnInvalidParameter(api, state, direct_return_rip, errno_storage, 22, true, destination);
            return true;
        };
        const output_index = destination_length + @as(u64, @intCast(index));
        const output_address = destination +| (output_index * 2);
        if (!api._guestRangeAvailable(state, output_address, 2)) {
            returnInvalidParameter(api, state, direct_return_rip, errno_storage, 22, true, destination);
            return true;
        }
        state.write16(output_address, unit);
    }
    const terminator_address = destination +| ((destination_length + source_length) * 2);
    if (!api._guestRangeAvailable(state, terminator_address, 2)) {
        returnInvalidParameter(api, state, direct_return_rip, errno_storage, 22, true, destination);
        return true;
    }
    state.write16(terminator_address, 0);

    api._guestStateField(state, "regs").*.rax = 0;
    api._finish(state, direct_return_rip);
    return true;
}

fn returnInvalidParameter(
    comptime api: type,
    state: anytype,
    direct_return_rip: ?u64,
    errno_storage: anytype,
    error_code: i32,
    clear_destination: bool,
    destination: u64,
) void {
    // The secure CRT returns errno_t, not a pointer/BOOL. For the documented
    // source-null and insufficient-room cases it also clears the destination
    // when the caller supplied writable storage.
    if (clear_destination and destination != 0 and api._guestRangeAvailable(state, destination, 2)) {
        state.write16(destination, 0);
    }
    api._setGuestErrno(errno_storage, @intCast(error_code));
    api._guestStateField(state, "regs").*.rax = @intCast(error_code);
    api._finish(state, direct_return_rip);
}

fn handleStrtokS(comptime api: type, state: anytype, direct_return_rip: ?u64) bool {
    const input = api._arg(state, 0, direct_return_rip);
    const delimiters_address = api._arg(state, 1, direct_return_rip);
    const context_address = api._arg(state, 2, direct_return_rip);
    if (context_address == 0 or !api._guestRangeAvailable(state, context_address, 8) or delimiters_address == 0) {
        failInvalidParameter(api, state, direct_return_rip);
        return true;
    }

    const delimiters_snapshot = api._crtCStringOrNull(state, delimiters_address) orelse {
        failInvalidParameter(api, state, direct_return_rip);
        return true;
    };
    defer api._deinitCrtCStringSnapshot(delimiters_snapshot);
    const delimiters = api._crtCStringSnapshotBytes(delimiters_snapshot);

    const source_address = if (input != 0) input else state.read64(context_address);
    if (source_address == 0) {
        failInvalidParameter(api, state, direct_return_rip);
        return true;
    }
    const source_snapshot = api._crtCStringOrNull(state, source_address) orelse {
        failInvalidParameter(api, state, direct_return_rip);
        return true;
    };
    defer api._deinitCrtCStringSnapshot(source_snapshot);
    const source = api._crtCStringSnapshotBytes(source_snapshot);
    const source_span = std.math.add(u64, @intCast(source.len), 1) catch {
        failInvalidParameter(api, state, direct_return_rip);
        return true;
    };
    if (!api._guestRangeAvailable(state, source_address, source_span)) {
        failInvalidParameter(api, state, direct_return_rip);
        return true;
    }

    // MSVC's secure tokenizer stores the continuation in the caller-owned
    // context pointer. It skips leading delimiters, overwrites the delimiter
    // after a token with NUL, and leaves the context pointing at the next
    // unconsumed byte. A NULL input resumes from that pointer.
    var token_start: usize = 0;
    while (token_start < source.len and contains(delimiters, source[token_start])) : (token_start += 1) {}
    if (token_start == source.len) {
        state.write64(context_address, source_address +| @as(u64, @intCast(source.len)));
        api._guestStateField(state, "regs").*.rax = 0;
        api._finish(state, direct_return_rip);
        return true;
    }

    var token_end = token_start;
    while (token_end < source.len and !contains(delimiters, source[token_end])) : (token_end += 1) {}
    var continuation = source_address +| @as(u64, @intCast(token_end));
    if (token_end < source.len) {
        state.write8(continuation, 0);
        continuation +|= 1;
    }
    state.write64(context_address, continuation);
    api._guestStateField(state, "regs").*.rax = source_address +| @as(u64, @intCast(token_start));
    api._finish(state, direct_return_rip);
    return true;
}

fn contains(set: []const u8, byte: u8) bool {
    return std.mem.indexOfScalar(u8, set, byte) != null;
}

fn failInvalidParameter(comptime api: type, state: anytype, direct_return_rip: ?u64) void {
    // EINVAL is the CRT contract for a NULL delimiter/context, or a NULL
    // initial string with no saved continuation. GetLastError is unrelated.
    api._setGuestErrno(state, 22);
    api._guestStateField(state, "regs").*.rax = 0;
    api._finish(state, direct_return_rip);
}

fn fail(comptime api: type, state: anytype, direct_return_rip: ?u64) void {
    api._guestStateField(state, "windows_last_error").* = 998; // ERROR_NOACCESS
    api._guestStateField(state, "regs").*.rax = 0;
    api._finish(state, direct_return_rip);
}

const TestMemory = struct {
    const base: u64 = 0x1000;
    bytes: [256]u8 = [_]u8{0} ** 256,

    fn offset(address: u64, length: u64) ?usize {
        if (address < base) return null;
        const start: usize = @intCast(address - base);
        const end = std.math.add(usize, start, @intCast(length)) catch return null;
        if (end > 256) return null;
        return start;
    }

    pub fn guestMemoryConst(self: *const TestMemory, address: u64, length: u64) ?[]const u8 {
        const start = offset(address, length) orelse return null;
        return self.bytes[start..][0..@intCast(length)];
    }

    pub fn guestMemory(self: *TestMemory, address: u64, length: u64) ?[]u8 {
        const start = offset(address, length) orelse return null;
        return self.bytes[start..][0..@intCast(length)];
    }

    pub fn guestCStringConst(self: *const TestMemory, address: u64, limit: usize) ?[]const u8 {
        const start = offset(address, 0) orelse return null;
        const available = self.bytes.len - start;
        const tail = self.guestMemoryConst(address, @intCast(@min(limit, available))) orelse return null;
        const length = std.mem.indexOfScalar(u8, tail, 0) orelse return null;
        return tail[0..length];
    }

    pub fn read64(self: *const TestMemory, address: u64) u64 {
        const bytes = self.guestMemoryConst(address, 8) orelse return 0;
        return std.mem.readInt(u64, bytes[0..8], .little);
    }

    pub fn write64(self: *TestMemory, address: u64, value: u64) void {
        const bytes = self.guestMemory(address, 8) orelse return;
        std.mem.writeInt(u64, bytes[0..8], value, .little);
    }

    pub fn write8(self: *TestMemory, address: u64, value: u8) void {
        const bytes = self.guestMemory(address, 1) orelse return;
        bytes[0] = value;
    }
};

const TestState = struct {
    const Registers = struct { rcx: u64 = 0, rdx: u64 = 0, r8: u64 = 0, rax: u64 = 0, rip: u64 = 0 };
    const CrtGlobals = struct { owner_errno_storage: i32 = 0 };

    mem: TestMemory = .{},
    regs: Registers = .{},
    windows_last_error: u32 = 0,
    windows_crt_globals: CrtGlobals = .{},

    pub fn guestMemoryConst(self: *const TestState, address: u64, length: u64) ?[]const u8 {
        return self.mem.guestMemoryConst(address, length);
    }
    pub fn guestMemory(self: *TestState, address: u64, length: u64) ?[]u8 {
        return self.mem.guestMemory(address, length);
    }
    pub fn guestCStringConst(self: *const TestState, address: u64, limit: usize) ?[]const u8 {
        return self.mem.guestCStringConst(address, limit);
    }
    pub fn read64(self: *const TestState, address: u64) u64 {
        return self.mem.read64(address);
    }
    pub fn write64(self: *TestState, address: u64, value: u64) void {
        self.mem.write64(address, value);
    }
    pub fn write8(self: *TestState, address: u64, value: u8) void {
        self.mem.write8(address, value);
    }
};

const TestSnapshot = struct { value: []const u8 };

const test_api = struct {
    pub fn _arg(state: anytype, index: usize, _: ?u64) u64 {
        return switch (index) {
            0 => state.regs.rcx, // guest_context: owner -- single-context test fixture
            1 => state.regs.rdx, // guest_context: owner -- single-context test fixture
            2 => state.regs.r8, // guest_context: owner -- single-context test fixture
            else => 0,
        };
    }
    pub fn _guestRangeAvailable(state: anytype, address: u64, length: u64) bool {
        return state.guestMemoryConst(address, length) != null;
    }
    pub fn _copyGuestString(state: anytype, address: u64, capacity: u64, source: []const u8) usize {
        if (@as(u64, @intCast(source.len)) + 1 > capacity) return 0;
        const destination = state.guestMemory(address, @as(u64, @intCast(source.len)) + 1) orelse return 0;
        @memcpy(destination[0..source.len], source);
        destination[source.len] = 0;
        return source.len;
    }
    pub fn _noteCrtMemoryUnreadable(_: anytype, _: u64, _: u64, _: ?u64) void {}
    pub fn _crtCStringOrNull(state: anytype, address: u64) ?TestSnapshot {
        const value = state.guestCStringConst(address, 64 * 1024) orelse return null;
        return .{ .value = value };
    }
    pub fn _crtCStringSnapshotBytes(snapshot: TestSnapshot) []const u8 {
        return snapshot.value;
    }
    pub fn _deinitCrtCStringSnapshot(_: TestSnapshot) void {}
    pub fn _guestErrnoStorage(state: anytype) *i32 {
        return &state.windows_crt_globals.owner_errno_storage;
    }
    pub fn _setGuestErrno(state: anytype, value: u32) void {
        state.windows_crt_globals.owner_errno_storage = @intCast(value);
    }
    pub fn _guestStateField(state: anytype, comptime field: []const u8) *@FieldType(@TypeOf(state.*), field) {
        return &@field(state.*, field);
    }
    pub fn _finish(state: anytype, return_rip: ?u64) void {
        if (return_rip) |rip| state.regs.rip = rip; // guest_context: owner -- single-context test fixture
    }
};

test "strtok_s mutates delimiters and resumes through the caller context" {
    var state = TestState{};
    const input = "alpha,,beta;gamma\x00";
    const delimiters = ",;\x00";
    @memcpy(state.mem.bytes[0..input.len], input);
    @memcpy(state.mem.bytes[32..][0..delimiters.len], delimiters);
    state.regs = .{ .rcx = TestMemory.base, .rdx = TestMemory.base + 32, .r8 = TestMemory.base + 64 }; // guest_context: owner -- single-context test fixture

    try std.testing.expect(handle(test_api, &state, "strtok_s", 0xDEAD));
    try std.testing.expectEqual(TestMemory.base, state.regs.rax); // guest_context: owner -- single-context test fixture
    try std.testing.expectEqual(TestMemory.base + 6, state.mem.read64(TestMemory.base + 64));
    try std.testing.expectEqualStrings("alpha", state.mem.bytes[0..5]);
    try std.testing.expectEqual(@as(u8, 0), state.mem.bytes[5]);

    state.regs.rcx = 0; // guest_context: owner -- single-context test fixture
    try std.testing.expect(handle(test_api, &state, "strtok_s", 0xDEAD));
    try std.testing.expectEqual(TestMemory.base + 7, state.regs.rax); // guest_context: owner -- single-context test fixture
    try std.testing.expectEqual(TestMemory.base + 12, state.mem.read64(TestMemory.base + 64));
    try std.testing.expectEqualStrings("beta", state.mem.bytes[7..11]);
    try std.testing.expectEqual(@as(u8, 0), state.mem.bytes[11]);

    try std.testing.expect(handle(test_api, &state, "strtok_s", 0xDEAD));
    try std.testing.expectEqual(TestMemory.base + 12, state.regs.rax); // guest_context: owner -- single-context test fixture
    try std.testing.expectEqual(TestMemory.base + 17, state.mem.read64(TestMemory.base + 64));
}

test "strtok_s refuses invalid context without fabricating a token" {
    var state = TestState{};
    @memcpy(state.mem.bytes[0..4], "abc\x00");
    @memcpy(state.mem.bytes[16..18], ",\x00");
    state.regs = .{ .rcx = TestMemory.base, .rdx = TestMemory.base + 16, .r8 = 0 }; // guest_context: owner -- single-context test fixture

    try std.testing.expect(handle(test_api, &state, "strtok_s", 0xBEEF));
    try std.testing.expectEqual(@as(u64, 0), state.regs.rax); // guest_context: owner -- single-context test fixture
    try std.testing.expectEqual(@as(i32, 22), state.windows_crt_globals.owner_errno_storage);
    try std.testing.expectEqual(@as(u8, 'a'), state.mem.bytes[0]);
}
