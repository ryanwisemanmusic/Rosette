//! Bounded guest-side implementation of UCRT wide string formatting.
//!
//! `__stdio_common_vswprintf[_s]` receives a guest `va_list`, a UTF-16 format
//! string, and a UTF-16 destination. It must never pass guest pointers or
//! guest format strings to the host C runtime. This module supports common
//! integer, pointer, character, and string conversions; unsupported floating
//! and `%n` conversions fail with the CRT error result instead of inventing
//! output or writing through an unchecked guest pointer.

const std = @import("std");

const max_buffer_chars: usize = 1024 * 1024;
const max_format_chars: usize = 64 * 1024;
const invalid_parameter: u32 = 22;

const Writer = struct {
    output: []u16,
    count: usize = 0,

    fn unit(self: *Writer, value: u16) void {
        if (self.count < self.output.len) self.output[self.count] = value;
        self.count +|= 1;
    }

    fn units(self: *Writer, value: []const u16) void {
        for (value) |code_unit| self.unit(code_unit);
    }

    fn ascii(self: *Writer, value: []const u8) void {
        for (value) |byte| self.unit(byte);
    }

    fn repeat(self: *Writer, value: u16, amount: usize) void {
        for (0..amount) |_| self.unit(value);
    }
};

const Length = enum { normal, short, char, long32, long64 };

pub fn handle(comptime api: type, state: anytype, name: []const u8, direct_return_rip: ?u64) bool {
    const secure = std.mem.eql(u8, name, "__stdio_common_vswprintf_s");
    if (!secure and !std.mem.eql(u8, name, "__stdio_common_vswprintf")) return false;

    const destination = api._arg(state, 1, direct_return_rip);
    const capacity = api._arg(state, 2, direct_return_rip);
    const format_address = api._arg(state, 3, direct_return_rip);
    const varargs = api._arg(state, 5, direct_return_rip);
    if (destination == 0 or capacity == 0 or capacity > max_buffer_chars) {
        return fail(api, state, destination, capacity, direct_return_rip);
    }

    const format = readWideString(state, format_address, max_format_chars, true) orelse
        return fail(api, state, destination, capacity, direct_return_rip);
    defer std.heap.page_allocator.free(format);
    const output_len: usize = @intCast(capacity);
    const output = std.heap.page_allocator.alloc(u16, output_len) catch
        return fail(api, state, destination, capacity, direct_return_rip);
    defer std.heap.page_allocator.free(output);

    var writer: Writer = .{ .output = output };
    if (!formatWide(state, format, varargs, &writer)) {
        if (state.diagnose_abi) {
            api._log.warn("UCRT wide formatter rejected guest format or argument: api={s} format_units={d} destination=0x{x} capacity={d}", .{
                name,
                format.len,
                destination,
                capacity,
            });
        }
        return fail(api, state, destination, capacity, direct_return_rip);
    }

    if (writer.count >= output_len) {
        // Both UCRT variants report truncation as -1. The secure form also
        // clears the buffer; applying that behavior to both is deterministic
        // and avoids exposing a misleading partial path/message.
        return fail(api, state, destination, capacity, direct_return_rip);
    }

    const bytes_to_write = (writer.count + 1) * @sizeOf(u16);
    const target = state.guestMemory(destination, @intCast(bytes_to_write)) orelse
        return fail(api, state, destination, capacity, direct_return_rip);
    for (0..writer.count) |index| {
        writeInt(u16, target, index * 2, output[index]);
    }
    writeInt(u16, target, writer.count * 2, 0);
    api._guestStateField(state, "regs").*.rax = @intCast(writer.count);
    api._finish(state, direct_return_rip);
    return true;
}

fn fail(api: anytype, state: anytype, destination: u64, capacity: u64, direct_return_rip: ?u64) bool {
    if (destination != 0 and capacity != 0 and capacity <= max_buffer_chars) {
        if (state.guestMemory(destination, 2)) |first| {
            writeInt(u16, first, 0, 0);
        }
    }
    api._guestStateField(state, "windows_last_error").* = invalid_parameter;
    api._guestStateField(state, "regs").*.rax = std.math.maxInt(u32); // EOF / -1 as a 32-bit CRT int.
    api._finish(state, direct_return_rip);
    return true;
}

fn readWideString(state: anytype, address: u64, limit: usize, require_terminator: bool) ?[]u16 {
    if (address == 0 or address & 1 != 0) return null;
    var length: usize = 0;
    while (length < limit) : (length += 1) {
        const bytes = state.guestMemoryConst(address +| @as(u64, @intCast(length * 2)), 2) orelse return null;
        if (readInt(u16, bytes, 0) == 0) break;
    }
    if (length == limit and require_terminator) return null;
    const result = std.heap.page_allocator.alloc(u16, length) catch return null;
    for (0..length) |index| {
        const bytes = state.guestMemoryConst(address +| @as(u64, @intCast(index * 2)), 2) orelse {
            std.heap.page_allocator.free(result);
            return null;
        };
        result[index] = readInt(u16, bytes, 0);
    }
    return result;
}

fn formatWide(state: anytype, format: []const u16, varargs: u64, writer: *Writer) bool {
    var args = varargs;
    var index: usize = 0;
    while (index < format.len) {
        if (format[index] != '%') {
            writer.unit(format[index]);
            index += 1;
            continue;
        }
        index += 1;
        if (index == format.len) {
            writer.unit('%');
            break;
        }
        if (format[index] == '%') {
            writer.unit('%');
            index += 1;
            continue;
        }

        var left = false;
        var plus = false;
        var space = false;
        var alternate = false;
        var zero = false;
        while (index < format.len) : (index += 1) {
            switch (format[index]) {
                '-' => left = true,
                '+' => plus = true,
                ' ' => space = true,
                '#' => alternate = true,
                '0' => zero = true,
                else => break,
            }
        }

        var width: usize = 0;
        if (index < format.len and format[index] == '*') {
            const raw = nextArgument(state, &args) orelse return false;
            const signed_width: i32 = @bitCast(@as(u32, @truncate(raw)));
            if (signed_width < 0) {
                left = true;
                width = @intCast(-@as(i64, signed_width));
            } else {
                width = @intCast(signed_width);
            }
            index += 1;
        } else {
            while (index < format.len and isDigit(format[index])) : (index += 1) {
                width = @min(max_buffer_chars, width *| 10 +| (format[index] - '0'));
            }
        }

        var precision: ?usize = null;
        if (index < format.len and format[index] == '.') {
            index += 1;
            if (index < format.len and format[index] == '*') {
                const raw = nextArgument(state, &args) orelse return false;
                const signed_precision: i32 = @bitCast(@as(u32, @truncate(raw)));
                precision = if (signed_precision < 0) null else @min(max_buffer_chars, @as(usize, @intCast(signed_precision)));
                index += 1;
            } else {
                var value: usize = 0;
                while (index < format.len and isDigit(format[index])) : (index += 1) {
                    value = @min(max_buffer_chars, value *| 10 +| (format[index] - '0'));
                }
                precision = value;
            }
        }

        var length: Length = .normal;
        if (index < format.len) {
            switch (format[index]) {
                'h' => {
                    index += 1;
                    if (index < format.len and format[index] == 'h') {
                        index += 1;
                        length = .char;
                    } else length = .short;
                },
                'l' => {
                    index += 1;
                    if (index < format.len and format[index] == 'l') {
                        index += 1;
                        length = .long64;
                    } else length = .long32;
                },
                'z', 't', 'j', 'L' => {
                    index += 1;
                    length = .long64;
                },
                'w' => {
                    index += 1;
                    length = .long32;
                },
                'I' => {
                    if (index + 2 < format.len and format[index + 1] == '6' and format[index + 2] == '4') {
                        index += 3;
                        length = .long64;
                    } else if (index + 2 < format.len and format[index + 1] == '3' and format[index + 2] == '2') {
                        index += 3;
                        length = .long32;
                    }
                },
                else => {},
            }
        }
        if (index >= format.len) return false;
        const conversion = format[index];
        index += 1;

        switch (conversion) {
            's', 'S' => {
                const address = nextArgument(state, &args) orelse return false;
                const wide = if (conversion == 's') length != .short and length != .char else length == .long32 or length == .long64;
                if (wide) {
                    const text = readWideString(state, address, precision orelse max_format_chars, precision == null) orelse return false;
                    defer std.heap.page_allocator.free(text);
                    const visible = if (precision) |maximum| text[0..@min(text.len, maximum)] else text;
                    writeWidePadded(writer, visible, width, left);
                } else {
                    const text = readNarrowString(state, address, precision orelse max_format_chars) orelse return false;
                    writeNarrowPadded(writer, text, width, left);
                }
            },
            'c', 'C' => {
                const raw = nextArgument(state, &args) orelse return false;
                const wide = if (conversion == 'c') length != .short and length != .char else length == .long32 or length == .long64;
                if (wide) {
                    const code_unit: u16 = @truncate(raw);
                    writeWidePadded(writer, &.{code_unit}, width, left);
                } else {
                    const byte: u8 = @truncate(raw);
                    writeNarrowPadded(writer, &.{byte}, width, left);
                }
            },
            'd', 'i', 'u', 'o', 'x', 'X', 'p' => {
                const raw = nextArgument(state, &args) orelse return false;
                writeInteger(writer, raw, conversion, length, plus, space, alternate, zero, left, width, precision);
            },
            // UCRT disables %n unless a runtime option explicitly enables it.
            // This implementation declines it rather than allowing a format
            // string to write an arbitrary guest address.
            'n', 'a', 'A', 'e', 'E', 'f', 'F', 'g', 'G' => return false,
            else => {
                writer.unit('%');
                writer.unit(conversion);
            },
        }
    }
    return writer.count <= max_buffer_chars;
}

fn nextArgument(state: anytype, address: *u64) ?u64 {
    if (address.* == 0 or state.guestMemoryConst(address.*, 8) == null) return null;
    const value = state.read64(address.*);
    address.* +|= 8;
    return value;
}

fn readNarrowString(state: anytype, address: u64, limit: usize) ?[]const u8 {
    if (address == 0) return "(null)";
    var length: usize = 0;
    while (length < limit) : (length += 1) {
        const byte = state.guestMemoryConst(address +| @as(u64, @intCast(length)), 1) orelse return null;
        if (byte[0] == 0) return state.guestMemoryConst(address, length) orelse return null;
    }
    return state.guestMemoryConst(address, length);
}

fn writeWidePadded(writer: *Writer, text: []const u16, width: usize, left: bool) void {
    const padding = width -| text.len;
    if (!left) writer.repeat(' ', padding);
    writer.units(text);
    if (left) writer.repeat(' ', padding);
}

fn writeNarrowPadded(writer: *Writer, text: []const u8, width: usize, left: bool) void {
    const padding = width -| text.len;
    if (!left) writer.repeat(' ', padding);
    for (text) |byte| writer.unit(cp1252ToUnicode(byte));
    if (left) writer.repeat(' ', padding);
}

fn cp1252ToUnicode(byte: u8) u16 {
    const extended = [_]u16{
        0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
        0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
        0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
        0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
    };
    if (byte >= 0x80 and byte <= 0x9F) return extended[byte - 0x80];
    return byte;
}

fn writeInteger(
    writer: *Writer,
    raw: u64,
    conversion: u16,
    length: Length,
    plus: bool,
    space: bool,
    alternate: bool,
    zero: bool,
    left: bool,
    width: usize,
    precision: ?usize,
) void {
    const signed = conversion == 'd' or conversion == 'i';
    const bits: u7 = switch (length) {
        .char => 8,
        .short => 16,
        .normal, .long32 => 32,
        .long64 => 64,
    };
    const mask: u64 = if (bits == 64) std.math.maxInt(u64) else (@as(u64, 1) << @as(u6, @intCast(bits))) - 1;
    const narrowed = raw & mask;
    const sign_bit = @as(u64, 1) << @as(u6, @intCast(bits - 1));
    const negative = signed and (narrowed & sign_bit) != 0;
    const magnitude: u64 = if (negative) (0 -% narrowed) & mask else narrowed;
    const base: u8 = switch (conversion) {
        'o' => 8,
        'x', 'X', 'p' => 16,
        else => 10,
    };
    const uppercase = conversion == 'X';
    var reversed: [64]u8 = undefined;
    var digits: usize = 0;
    var remaining = magnitude;
    const alphabet = if (uppercase) "0123456789ABCDEF" else "0123456789abcdef";
    if (remaining != 0 or precision != 0) {
        while (remaining != 0) : (remaining /= base) {
            reversed[digits] = alphabet[@intCast(remaining % base)];
            digits += 1;
        }
    }
    const sign: ?u8 = if (negative) '-' else if (signed and plus) '+' else if (signed and space) ' ' else null;
    const prefix: []const u8 = if (conversion == 'p' or (alternate and base == 16 and magnitude != 0))
        (if (uppercase) "0X" else "0x")
    else if (alternate and base == 8 and (digits == 0 or reversed[digits -| 1] != '0'))
        "0"
    else
        "";
    const precision_zeroes = if (precision) |minimum| minimum -| digits else 0;
    const occupied = digits + precision_zeroes + prefix.len + @intFromBool(sign != null);
    const padding = width -| occupied;
    const width_zeroes = if (zero and !left and precision == null) padding else 0;
    const spaces = padding -| width_zeroes;

    if (!left) writer.repeat(' ', spaces);
    if (sign) |character| writer.unit(character);
    writer.ascii(prefix);
    writer.repeat('0', precision_zeroes + width_zeroes);
    var digit = digits;
    while (digit > 0) {
        digit -= 1;
        writer.unit(reversed[digit]);
    }
    if (left) writer.repeat(' ', spaces);
}

fn isDigit(value: u16) bool {
    return value >= '0' and value <= '9';
}

test "UCRT wide printf writes UTF-16 strings and formatted integers" {
    const State = struct {
        regs: struct { rax: u64 = 0, rcx: u64 = 0, rdx: u64 = 0, r8: u64 = 0, r9: u64 = 0, rsp: u64 = 0, rip: u64 = 0 } = .{},
        windows_last_error: u32 = 0,
        diagnose_abi: bool = false,
        bytes: [8192]u8 = @splat(0),

        fn guestMemory(self: *@This(), address: u64, count: u64) ?[]u8 {
            if (address < 0x1000) return null;
            const offset = address - 0x1000;
            if (offset > self.bytes.len or count > self.bytes.len - offset) return null;
            return self.bytes[@intCast(offset)..][0..@intCast(count)];
        }
        fn guestMemoryConst(self: *const @This(), address: u64, count: u64) ?[]const u8 {
            if (address < 0x1000) return null;
            const offset = address - 0x1000;
            if (offset > self.bytes.len or count > self.bytes.len - offset) return null;
            return self.bytes[@intCast(offset)..][0..@intCast(count)];
        }
        fn read64(self: *const @This(), address: u64) u64 {
            const bytes = self.guestMemoryConst(address, 8) orelse return 0;
            return readInt(u64, bytes, 0);
        }
    };
    const Api = struct {
        fn argument(state: anytype, index: usize, direct_return_rip: ?u64) u64 {
            return switch (index) {
                0 => state.regs.rcx,
                1 => state.regs.rdx,
                2 => state.regs.r8,
                3 => state.regs.r9,
                else => state.read64(state.regs.rsp + (if (direct_return_rip != null) @as(u64, 32) else 40) + (index - 4) * 8),
            };
        }
        fn finish(state: anytype, direct_return_rip: ?u64) void {
            state.regs.rip = direct_return_rip orelse state.read64(state.regs.rsp);
        }
        fn guestStateField(state: anytype, comptime field: []const u8) *@FieldType(@TypeOf(state.*), field) {
            return &@field(state.*, field);
        }
        pub const _arg = argument;
        pub const _finish = finish;
        pub const _guestStateField = guestStateField;
        pub const _log = std.log.scoped(.windows_runtime);
    };

    var state: State = .{};
    const format_addr: u64 = 0x1100;
    const wide_addr: u64 = 0x1200;
    const narrow_addr: u64 = 0x1300;
    const va_addr: u64 = 0x1400;
    const out_addr: u64 = 0x1500;
    try writeWideTestString(&state, format_addr, &.{ '%', 'l', 's', ' ', '%', '0', '4', 'X', ' ', '%', 'h', 's' });
    try writeWideTestString(&state, wide_addr, &.{ 'g', 'a', 'm', 'e' });
    @memcpy(state.guestMemory(narrow_addr, 5).?, "ready");
    state.guestMemory(narrow_addr + 5, 1).?[0] = 0;
    writeGuestInt(&state, va_addr, wide_addr);
    writeGuestInt(&state, va_addr + 8, @as(u64, 42));
    writeGuestInt(&state, va_addr + 16, narrow_addr);
    state.regs.rdx = out_addr;
    state.regs.r8 = 64;
    state.regs.r9 = format_addr;
    state.regs.rsp = 0x1800;
    writeGuestInt(&state, 0x1828, va_addr);

    try std.testing.expect(handle(Api, &state, "__stdio_common_vswprintf_s", 0x5000));
    try std.testing.expectEqual(@as(u64, 15), state.regs.rax);
    try std.testing.expectEqual(@as(u64, 0x5000), state.regs.rip);
    try expectWideTestString(&state, out_addr, "game 002A ready");
    try std.testing.expectEqual(@as(u16, 0), readInt(u16, state.guestMemoryConst(out_addr + 30, 2).?, 0));
}

test "UCRT secure wide printf clears destination on truncation or invalid pointer" {
    const State = struct {
        regs: struct { rax: u64 = 0, rcx: u64 = 0, rdx: u64 = 0, r8: u64 = 0, r9: u64 = 0, rsp: u64 = 0, rip: u64 = 0 } = .{},
        windows_last_error: u32 = 0,
        diagnose_abi: bool = false,
        bytes: [256]u8 = @splat(0),
        fn guestMemory(self: *@This(), address: u64, count: u64) ?[]u8 {
            if (address < 0x1000) return null;
            const offset = address - 0x1000;
            if (offset > self.bytes.len or count > self.bytes.len - offset) return null;
            return self.bytes[@intCast(offset)..][0..@intCast(count)];
        }
        fn guestMemoryConst(self: *const @This(), address: u64, count: u64) ?[]const u8 {
            if (address < 0x1000) return null;
            const offset = address - 0x1000;
            if (offset > self.bytes.len or count > self.bytes.len - offset) return null;
            return self.bytes[@intCast(offset)..][0..@intCast(count)];
        }
        fn read64(self: *const @This(), address: u64) u64 {
            const bytes = self.guestMemoryConst(address, 8) orelse return 0;
            return readInt(u64, bytes, 0);
        }
    };
    const Api = struct {
        fn argument(state: anytype, index: usize, direct_return_rip: ?u64) u64 {
            return switch (index) {
                1 => state.regs.rdx,
                2 => state.regs.r8,
                3 => state.regs.r9,
                else => state.read64(state.regs.rsp + (if (direct_return_rip != null) @as(u64, 32) else 40) + (index - 4) * 8),
            };
        }
        fn finish(state: anytype, direct_return_rip: ?u64) void {
            state.regs.rip = direct_return_rip orelse 0;
        }
        fn guestStateField(state: anytype, comptime field: []const u8) *@FieldType(@TypeOf(state.*), field) {
            return &@field(state.*, field);
        }
        pub const _arg = argument;
        pub const _finish = finish;
        pub const _guestStateField = guestStateField;
        pub const _log = std.log.scoped(.windows_runtime);
    };
    var state: State = .{};
    try writeWideTestString(&state, 0x1010, &.{ 't', 'o', 'o', 'l', 'o', 'n', 'g' });
    state.regs.rdx = 0x1080;
    state.regs.r8 = 4;
    state.regs.r9 = 0x1010;
    const initial_output = state.guestMemory(0x1080, 2).?;
    initial_output[0] = 0xAA;
    initial_output[1] = 0xBB;
    state.regs.rsp = 0x1100;
    try std.testing.expect(handle(Api, &state, "__stdio_common_vswprintf_s", 1));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u32)), state.regs.rax);
    try std.testing.expectEqual(@as(u16, 0), readInt(u16, state.guestMemoryConst(0x1080, 2).?, 0));
    try std.testing.expectEqual(invalid_parameter, state.windows_last_error);
}

fn writeWideTestString(state: anytype, address: u64, text: []const u16) !void {
    for (text, 0..) |code_unit, index| {
        writeGuestInt(state, address + @as(u64, @intCast(index * 2)), code_unit);
    }
    writeGuestInt(state, address + @as(u64, @intCast(text.len * 2)), @as(u16, 0));
}

fn expectWideTestString(state: anytype, address: u64, expected: []const u8) !void {
    for (expected, 0..) |byte, index| {
        try std.testing.expectEqual(@as(u16, byte), readInt(u16, state.guestMemoryConst(address + @as(u64, @intCast(index * 2)), 2).?, 0));
    }
}

fn writeGuestInt(state: anytype, address: u64, value: anytype) void {
    const bytes = state.guestMemory(address, @sizeOf(@TypeOf(value))) orelse unreachable;
    writeInt(@TypeOf(value), bytes, 0, value);
}

fn writeInt(comptime T: type, bytes: []u8, offset: usize, value: T) void {
    const fixed: *[@sizeOf(T)]u8 = @ptrCast(bytes[offset..].ptr);
    std.mem.writeInt(T, fixed, value, .little);
}

fn readInt(comptime T: type, bytes: []const u8, offset: usize) T {
    const fixed: *const [@sizeOf(T)]u8 = @ptrCast(bytes[offset..].ptr);
    return std.mem.readInt(T, fixed, .little);
}
