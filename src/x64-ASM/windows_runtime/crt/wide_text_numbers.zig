//! Wide-string conversion, guest strtol and CRT numeric rounding.

const rt_parent = @import("../../windows_runtime.zig");
const std = @import("std");
const tso_memory = @import("tso_memory");
const crt_compare = @import("crt_compare.zig");
const path_text_trace = @import("../files/path_text_trace.zig");

pub fn guestStdString(state: anytype, address: u64) ?[]const u8 {
    if (address == 0) return null;
    const data_address = state.read64(address);
    const length = state.read64(address +| 8);
    if (length > 64 * 1024) return null;
    if (length == 0) return &.{};

    // libstdc++'s 64-bit basic_string stores short strings in the 16-byte
    // inline buffer at object+16. Long strings store the data pointer in the
    // first word. The thrown cxxopts exception owns exactly this layout, so
    // reading it here lets a fatal exception boundary identify the malformed
    // option specification instead of reporting only its C++ type.
    const storage = if (length <= 15 or data_address == address +| 16)
        address +| 16
    else
        data_address;
    const source = state.guestMemoryConst(storage, length) orelse return null;
    const allocator = rt_parent.guest_snapshot_allocator orelse return null;
    const snapshot = allocator.alloc(u8, @intCast(length)) catch return null;
    tso_memory.copyInCoordinated(snapshot, source);
    return snapshot;
}

pub fn guestWideUnit(state: anytype, address: u64, index: usize) ?u16 {
    const byte_offset = std.math.mul(u64, @intCast(index), 2) catch return null;
    const unit_address = std.math.add(u64, address, byte_offset) catch return null;
    if (state.guestMemoryConst(unit_address, 2) == null) return null;
    return state.read16(unit_address);
}

pub fn guestWideCStringLength(state: anytype, address: u64, maximum_units: usize) ?usize {
    if (address == 0) return null;
    for (0..maximum_units) |index| {
        const unit = guestWideUnit(state, address, index) orelse return null;
        if (unit == 0) return index;
    }
    return null;
}

pub fn guestWideEqualsLiteral(state: anytype, address: u64, literal: []const u8) bool {
    const length = guestWideCStringLength(state, address, literal.len + 1) orelse return false;
    if (length != literal.len) return false;
    for (literal, 0..) |expected, index| {
        const actual = guestWideUnit(state, address, index) orelse return false;
        if (actual != expected) return false;
    }
    return true;
}

pub fn copyGuestWideString(state: anytype, destination: u64, capacity_units: u64, source: []const u8) u64 {
    if (destination == 0 or capacity_units == 0) return 0;
    const capacity: usize = @intCast(@min(capacity_units, std.math.maxInt(usize)));
    const available = @min(source.len, capacity - 1);
    for (source[0..available], 0..) |character, index| {
        state.write16(destination +| @as(u64, @intCast(index * 2)), character);
    }
    state.write16(destination +| @as(u64, @intCast(available * 2)), 0);
    return available;
}

/// Publish a wide path before returning it across a Windows ABI boundary.
/// Guest scalar loads forward from the active hybrid-TSO store buffer, but
/// libc++/libstdc++ string and filesystem helpers may inspect the same guest
/// buffer through vectorized or bulk reads that do not. These path APIs
/// publish immutable strings that are consumed immediately by those helpers,
/// so drain the calling executor's stores before returning the pointer.
pub fn publishGuestPathWrites() void {
    tso_memory.flushActiveStoreBufferFor(.runtime_call);
}

/// The processors the machine has, as GetSystemInfo and the system half
/// of GetProcessAffinityMask report them: the host's under the parallel
/// executor, one under the cooperative one (see
/// `ElfState.windows_process_affinity_mask`).
pub fn guestSystemAffinityMask(state: anytype) u64 {
    const State = @TypeOf(state.*);
    if (comptime @hasField(State, "windows_system_affinity_mask")) return state.windows_system_affinity_mask;
    return 1;
}

pub fn materializeGuestAnsi(state: anytype, source: []const u8) ?u64 {
    const address = state.guestAlloc(@intCast(source.len + 1), 1) orelse return null;
    _ = path_text_trace.copyGuestString(state, address, @intCast(source.len + 1), source);
    return address;
}

pub fn materializeGuestWide(state: anytype, source: []const u8) ?u64 {
    const units = std.math.add(usize, source.len, 1) catch return null;
    const bytes = std.math.mul(usize, units, 2) catch return null;
    const address = state.guestAlloc(@intCast(bytes), 2) orelse return null;
    _ = copyGuestWideString(state, address, @intCast(units), source);
    return address;
}

pub const WideCodePoint = struct {
    value: u32,
    consumed: usize,
};

pub fn guestWideCodePoint(state: anytype, address: u64, index: usize, unit_count: usize) ?WideCodePoint {
    const first = guestWideUnit(state, address, index) orelse return null;
    if (first >= 0xD800 and first <= 0xDBFF and index + 1 < unit_count) {
        const second = guestWideUnit(state, address, index + 1) orelse return null;
        if (second >= 0xDC00 and second <= 0xDFFF) {
            const high = @as(u32, first) - 0xD800;
            const low = @as(u32, second) - 0xDC00;
            return .{ .value = 0x10000 + (high << 10) + low, .consumed = 2 };
        }
        return .{ .value = 0xFFFD, .consumed = 1 };
    }
    if (first >= 0xDC00 and first <= 0xDFFF) return .{ .value = 0xFFFD, .consumed = 1 };
    return .{ .value = first, .consumed = 1 };
}

pub fn utf8CodePointLength(value: u32) usize {
    if (value <= 0x7F) return 1;
    if (value <= 0x7FF) return 2;
    if (value <= 0xFFFF) return 3;
    return 4;
}

pub fn writeUtf8CodePoint(state: anytype, destination: u64, value: u32) usize {
    var encoded: [4]u8 = undefined;
    const length = utf8CodePointLength(value);
    switch (length) {
        1 => encoded[0] = @intCast(value),
        2 => {
            encoded[0] = @intCast(0xC0 | (value >> 6));
            encoded[1] = @intCast(0x80 | (value & 0x3F));
        },
        3 => {
            encoded[0] = @intCast(0xE0 | (value >> 12));
            encoded[1] = @intCast(0x80 | ((value >> 6) & 0x3F));
            encoded[2] = @intCast(0x80 | (value & 0x3F));
        },
        4 => {
            encoded[0] = @intCast(0xF0 | (value >> 18));
            encoded[1] = @intCast(0x80 | ((value >> 12) & 0x3F));
            encoded[2] = @intCast(0x80 | ((value >> 6) & 0x3F));
            encoded[3] = @intCast(0x80 | (value & 0x3F));
        },
        else => unreachable,
    }
    for (encoded[0..length], 0..) |byte, index| {
        state.write8(destination +| @as(u64, @intCast(index)), byte);
    }
    return length;
}

/// Convert a guest UTF-16 string using the Windows ABI's count semantics.
/// `-1` is represented by either a sign-extended u64 or a u32 all-ones value;
/// in that mode the terminating NUL is included in the returned byte count.
pub fn wideCharToUtf8(
    state: anytype,
    source: u64,
    requested_units: u64,
    destination: u64,
    destination_bytes: u64,
) ?u64 {
    if (source == 0 or requested_units == 0) return null;
    const null_terminated = requested_units == std.math.maxInt(u32) or requested_units == std.math.maxInt(u64);
    const unit_count = if (null_terminated)
        (guestWideCStringLength(state, source, 64 * 1024) orelse return null) + 1
    else blk: {
        const count = @as(usize, @intCast(@min(requested_units, std.math.maxInt(usize))));
        const bytes = std.math.mul(u64, @intCast(count), 2) catch return null;
        if (state.guestMemoryConst(source, bytes) == null) return null;
        break :blk count;
    };

    var required: usize = 0;
    var index: usize = 0;
    while (index < unit_count) {
        const code_point = guestWideCodePoint(state, source, index, unit_count) orelse return null;
        required += utf8CodePointLength(code_point.value);
        index += code_point.consumed;
    }
    if (destination == 0) return required;
    const capacity: usize = @intCast(@min(destination_bytes, std.math.maxInt(usize)));
    if (capacity < required) return 0;

    index = 0;
    var written: usize = 0;
    while (index < unit_count) {
        const code_point = guestWideCodePoint(state, source, index, unit_count) orelse return null;
        written += writeUtf8CodePoint(state, destination +| @as(u64, @intCast(written)), code_point.value);
        index += code_point.consumed;
    }
    return written;
}

pub fn multiByteToWide(
    state: anytype,
    source: u64,
    requested_bytes: u64,
    destination: u64,
    destination_units: u64,
) ?u64 {
    if (source == 0 or requested_bytes == 0) return null;
    const null_terminated = requested_bytes == std.math.maxInt(u32) or requested_bytes == std.math.maxInt(u64);
    const capacity: usize = @intCast(@min(destination_units, std.math.maxInt(usize)));
    if (null_terminated) {
        const snapshot = rt_parent.guestCStringSnapshot(state, source) orelse return null;
        defer snapshot.deinit();
        const input = snapshot.bytes();
        const required = input.len + 1;
        if (destination == 0) return required;
        if (capacity < required) return 0;
        for (input, 0..) |byte, index| state.write16(destination +| @as(u64, @intCast(index * 2)), byte);
        state.write16(destination +| @as(u64, @intCast(input.len * 2)), 0);
        return required;
    }

    const byte_count = @as(usize, @intCast(@min(requested_bytes, std.math.maxInt(usize))));
    const snapshot = crt_compare.guestByteSnapshot(state, source, @intCast(byte_count)) orelse return null;
    defer snapshot.deinit();
    const input = snapshot.bytes();
    const required = input.len;
    if (destination == 0) return required;
    if (capacity < required) return 0;
    for (input, 0..) |byte, index| state.write16(destination +| @as(u64, @intCast(index * 2)), byte);
    return required;
}

pub fn cachedGuestString(state: anytype, storage: *u64, wide: bool, source: []const u8) u64 {
    if (storage.* != 0) return storage.*;
    storage.* = if (wide) materializeGuestWide(state, source) orelse 0 else materializeGuestAnsi(state, source) orelse 0;
    return storage.*;
}

pub fn guestStrstr(state: anytype, haystack_address: u64, needle_address: u64) ?u64 {
    const haystack_snapshot = rt_parent.crtCStringOrNull(state, haystack_address) orelse return null;
    defer haystack_snapshot.deinit();
    const needle_snapshot = rt_parent.crtCStringOrNull(state, needle_address) orelse return null;
    defer needle_snapshot.deinit();
    const haystack = haystack_snapshot.bytes();
    const needle = needle_snapshot.bytes();
    const offset = std.mem.indexOf(u8, haystack, needle) orelse return 0;
    return haystack_address +| @as(u64, @intCast(offset));
}

pub fn guestStrtol(state: anytype, source_address: u64, end_address: u64, requested_base: u64) ?i64 {
    const source_snapshot = rt_parent.crtCStringOrNull(state, source_address) orelse return null;
    defer source_snapshot.deinit();
    const source = source_snapshot.bytes();
    var index: usize = 0;
    while (index < source.len and (source[index] == ' ' or source[index] == '\t' or source[index] == '\n' or source[index] == '\r')) : (index += 1) {}
    const negative = index < source.len and source[index] == '-';
    if (index < source.len and (source[index] == '+' or negative)) index += 1;

    if (requested_base > std.math.maxInt(u32)) return null;
    var base: u32 = @intCast(requested_base);
    if (base == 0) {
        base = 10;
        if (index + 1 < source.len and source[index] == '0' and (source[index + 1] == 'x' or source[index + 1] == 'X')) {
            base = 16;
            index += 2;
        } else if (index < source.len and source[index] == '0') {
            base = 8;
        }
    }
    if (base < 2 or base > 36) return null;
    const digits_start = index;
    var value: u64 = 0;
    while (index < source.len) : (index += 1) {
        const character = source[index];
        const digit: ?u32 = if (character >= '0' and character <= '9')
            character - '0'
        else if (character >= 'a' and character <= 'z')
            character - 'a' + 10
        else if (character >= 'A' and character <= 'Z')
            character - 'A' + 10
        else
            null;
        if (digit == null or digit.? >= base) break;
        value = value * base + digit.?;
    }
    if (index == digits_start) {
        if (end_address != 0 and state.guestMemory(end_address, 8) != null) {
            state.write64(end_address, source_address);
        }
        return 0;
    }
    if (end_address != 0 and state.guestMemory(end_address, 8) != null) {
        state.write64(end_address, source_address +| @as(u64, @intCast(index)));
    }
    const signed_value: i64 = @intCast(@min(value, std.math.maxInt(i64)));
    return if (negative) -signed_value else signed_value;
}

/// Materialize the classic C locale's `struct lconv` in guest memory.  The
/// Windows PE route cannot return the host libc's lconv pointer: the guest
/// immediately dereferences `decimal_point`, and later locale users expect
/// every pointer field to remain valid for the process lifetime.  The record
/// uses the standard ten pointer fields followed by zeroed single-byte
/// currency/sign metadata; that is sufficient for both strtodg and the
/// libstdc++ locale traits used by Xenia.
pub fn roundNearestEven(value: f64) f64 {
    const lower = @floor(value);
    const fraction = value - lower;
    if (fraction < 0.5) return lower;
    if (fraction > 0.5) return lower + 1.0;
    const lower_integer: i64 = @intFromFloat(lower);
    return if (@rem(lower_integer, 2) == 0) lower else lower + 1.0;
}

pub fn guestRoundToI64(state: anytype, value: f64) i64 {
    // MXCSR.RC is bits 13:14: nearest-even, down, up, or toward zero.
    // Keep the conversion defined for exceptional values a CRT helper may
    // receive while parsing malformed metadata.
    if (value != value) return 0;
    const limit: f64 = 9223372036854775808.0;
    if (value >= limit) return std.math.maxInt(i64);
    if (value <= -limit) return std.math.minInt(i64);
    const rounding_mode: u32 = @truncate((rt_parent.guestStateField(state, "regs").*.mxcsr >> 13) & 0x3);
    const rounded = switch (rounding_mode) {
        0 => roundNearestEven(value),
        1 => @floor(value),
        2 => @ceil(value),
        3 => @trunc(value),
        else => unreachable,
    };
    return @intFromFloat(rounded);
}

pub fn cachedGuestCLocaleConv(state: anytype) u64 {
    const decimal_point = cachedGuestString(state, &state.windows_locale_decimal_point, false, ".");
    const empty_string = cachedGuestString(state, &state.windows_locale_empty_string, false, "");
    if (decimal_point == 0 or empty_string == 0) return 0;
    if (state.windows_localeconv_storage == 0) {
        const record = state.guestAlloc(128, 8) orelse return 0;
        if (!rt_parent.fillGuest(state, record, 128, 0)) return 0;
        for (0..10) |index| {
            state.write64(record +| @as(u64, @intCast(index * 8)), if (index == 0) decimal_point else empty_string);
        }
        state.windows_localeconv_storage = record;
    }
    return state.windows_localeconv_storage;
}
