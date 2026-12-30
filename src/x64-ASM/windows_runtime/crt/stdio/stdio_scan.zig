//! Bounded guest-memory implementation of the narrow UCRT
//! `__stdio_common_vsscanf` entry point.
//!
//! The UCRT common entry receives its `va_list` as guest memory. This module
//! parses that list and writes only to validated guest destinations; no guest
//! pointer is ever passed to the host CRT. The supported conversions cover
//! the C scalar/string scanf forms used by ordinary PE startup code. Wide
//! scans and locale-specific multibyte behavior remain explicit gaps.

const std = @import("std");

const max_format_bytes: usize = 64 * 1024;
const max_input_bytes: usize = 1024 * 1024;
const max_field_width: usize = 64 * 1024;
const max_va_list_arguments: usize = 256;
const eof: u64 = std.math.maxInt(u32);

const Length = enum { none, hh, h, l, ll, i32, i64, z, t, j, capital_l, w };

const ScanResult = struct {
    assignments: usize = 0,
    consumed: usize = 0,
    input_failure: bool = false,
};

pub fn handle(comptime api: type, state: anytype, name: []const u8, direct_return_rip: ?u64) bool {
    if (!std.mem.eql(u8, name, "__stdio_common_vsscanf")) return false;

    const options = api._arg(state, 0, direct_return_rip);
    const buffer_address = api._arg(state, 1, direct_return_rip);
    const requested_count = api._arg(state, 2, direct_return_rip);
    const format_address = api._arg(state, 3, direct_return_rip);
    const arguments_address = api._arg(state, 5, direct_return_rip);

    const input = if (requested_count == std.math.maxInt(u64))
        guestCString(state, buffer_address, max_input_bytes)
    else if (requested_count <= max_input_bytes)
        guestSpan(state, buffer_address, @intCast(requested_count))
    else
        null;
    const format = guestCString(state, format_address, max_format_bytes);

    var result: ScanResult = .{};
    var failure: ?[]const u8 = null;
    if (input == null) {
        failure = "input string is unreadable or exceeds the scan bound";
    } else if (format == null) {
        failure = "format string is unreadable or exceeds the scan bound";
    } else if (arguments_address == 0 or state.guestMemoryConst(arguments_address, 8) == null) {
        failure = "va_list pointer is unreadable";
    } else {
        scan(state, input.?, format.?, arguments_address, &result) catch |err| {
            failure = @errorName(err);
        };
    }

    const return_value: u64 = if (failure) |reason| blk: {
        if (state.diagnose_abi) {
            api._log.warn("UCRT vsscanf refused: reason={s} options=0x{x} input=0x{x} format=0x{x}", .{
                reason,
                options,
                buffer_address,
                format_address,
            });
        }
        break :blk eof;
    } else if (result.assignments == 0 and result.input_failure) eof else @intCast(result.assignments);

    api._guestStateField(state, "regs").*.rax = return_value;
    if (state.diagnose_abi) {
        api._log.info("UCRT vsscanf: options=0x{x} count=0x{x} consumed={d} assignments={d} result=0x{x}", .{
            options,
            requested_count,
            result.consumed,
            result.assignments,
            return_value,
        });
    }
    api._finish(state, direct_return_rip);
    return true;
}

fn scan(state: anytype, input: []const u8, format: []const u8, arguments: u64, result: *ScanResult) ScanError!void {
    var format_index: usize = 0;
    var input_index: usize = 0;
    var argument_index: usize = 0;

    while (format_index < format.len) {
        const format_byte = format[format_index];
        if (isWhitespace(format_byte)) {
            while (format_index < format.len and isWhitespace(format[format_index])) : (format_index += 1) {}
            while (input_index < input.len and isWhitespace(input[input_index])) : (input_index += 1) {}
            continue;
        }
        if (format_byte != '%') {
            if (input_index >= input.len or input[input_index] == 0) {
                result.input_failure = true;
                break;
            }
            if (input[input_index] != format_byte) break;
            format_index += 1;
            input_index += 1;
            continue;
        }

        format_index += 1;
        if (format_index >= format.len) return error.MalformedFormat;
        if (format[format_index] == '%') {
            if (input_index >= input.len or input[input_index] != '%') {
                result.input_failure = input_index >= input.len;
                break;
            }
            format_index += 1;
            input_index += 1;
            continue;
        }

        var suppress = false;
        if (format[format_index] == '*') {
            suppress = true;
            format_index += 1;
        }

        var width: ?usize = null;
        if (format_index < format.len and isDigit(format[format_index])) {
            var parsed_width: usize = 0;
            while (format_index < format.len and isDigit(format[format_index])) : (format_index += 1) {
                parsed_width = @min(max_field_width + 1, parsed_width *| 10 +| (format[format_index] - '0'));
            }
            if (parsed_width == 0 or parsed_width > max_field_width) return error.FieldWidthOutOfRange;
            width = parsed_width;
        }

        const length = parseLength(format, &format_index) orelse return error.MalformedFormat;
        if (format_index >= format.len) return error.MalformedFormat;
        const conversion = format[format_index];
        format_index += 1;

        var scanset: ?[256]bool = null;
        var scanset_negated = false;
        if (conversion == '[') {
            const parsed = parseScanset(format, &format_index) orelse return error.MalformedScanset;
            scanset = parsed.members;
            scanset_negated = parsed.negated;
        }

        if (conversion != 'c' and conversion != '[' and conversion != 'n') {
            while (input_index < input.len and isWhitespace(input[input_index])) : (input_index += 1) {}
        }
        if (conversion == 'n') {
            if (!suppress) {
                const destination = nextArgument(state, arguments, &argument_index) orelse return error.ArgumentListUnreadable;
                if (!storeInteger(state, destination, input_index, length, true)) return error.DestinationUnreadable;
            }
            continue;
        }

        if (conversion == 'c') {
            const amount = width orelse 1;
            if (input_index +| amount > input.len) {
                result.input_failure = true;
                break;
            }
            if (std.mem.indexOfScalar(u8, input[input_index..][0..amount], 0) != null) {
                result.input_failure = true;
                break;
            }
            if (!suppress) {
                const destination = nextArgument(state, arguments, &argument_index) orelse return error.ArgumentListUnreadable;
                const output = state.guestMemory(destination, amount) orelse return error.DestinationUnreadable;
                @memcpy(output, input[input_index..][0..amount]);
                result.assignments += 1;
            }
            input_index += amount;
            continue;
        }

        if (conversion == 's' or conversion == '[') {
            const start = input_index;
            const limit = @min(input.len, input_index + (width orelse max_field_width));
            while (input_index < limit and input[input_index] != 0) : (input_index += 1) {
                const member = if (conversion == 's') !isWhitespace(input[input_index]) else blk: {
                    const is_member = scanset.?[input[input_index]];
                    break :blk if (scanset_negated) !is_member else is_member;
                };
                if (!member) break;
            }
            if (input_index == start) {
                result.input_failure = start >= input.len or input[start] == 0;
                break;
            }
            if (!suppress) {
                if (length == .w) return error.WideConversionUnsupported;
                const destination = nextArgument(state, arguments, &argument_index) orelse return error.ArgumentListUnreadable;
                const bytes = input_index - start;
                const output = state.guestMemory(destination, bytes + 1) orelse return error.DestinationUnreadable;
                @memcpy(output[0..bytes], input[start..input_index]);
                output[bytes] = 0;
                result.assignments += 1;
            }
            continue;
        }

        if (isIntegerConversion(conversion)) {
            const parsed = parseInteger(input, input_index, width orelse max_field_width, conversion) orelse {
                result.input_failure = input_index >= input.len or input[input_index] == 0;
                break;
            };
            input_index = parsed.end;
            if (!suppress) {
                const destination = nextArgument(state, arguments, &argument_index) orelse return error.ArgumentListUnreadable;
                const integer_length: Length = if (conversion == 'p' and length == .none) .i64 else length;
                if (!storeInteger(state, destination, parsed.value, integer_length, isSignedConversion(conversion))) return error.DestinationUnreadable;
                result.assignments += 1;
            }
            continue;
        }

        if (isFloatConversion(conversion)) {
            const parsed = parseFloatToken(input, input_index, width orelse max_field_width) orelse {
                result.input_failure = input_index >= input.len or input[input_index] == 0;
                break;
            };
            input_index = parsed.end;
            if (!suppress) {
                if (length == .capital_l or length == .w) return error.UnsupportedFloatLength;
                const destination = nextArgument(state, arguments, &argument_index) orelse return error.ArgumentListUnreadable;
                if (length == .l) {
                    if (!storeFloat64(state, destination, parsed.value)) return error.DestinationUnreadable;
                } else if (!storeFloat32(state, destination, @floatCast(parsed.value))) {
                    return error.DestinationUnreadable;
                }
                result.assignments += 1;
            }
            continue;
        }

        return error.UnsupportedConversion;
    }

    result.consumed = input_index;
}

const ScanError = error{
    MalformedFormat,
    MalformedScanset,
    FieldWidthOutOfRange,
    ArgumentListUnreadable,
    DestinationUnreadable,
    WideConversionUnsupported,
    UnsupportedFloatLength,
    UnsupportedConversion,
};

fn nextArgument(state: anytype, arguments: u64, index: *usize) ?u64 {
    if (index.* >= max_va_list_arguments) return null;
    const offset = index.* * 8;
    const address = arguments +| offset;
    if (state.guestMemoryConst(address, 8) == null) return null;
    index.* += 1;
    return state.read64(address);
}

fn guestSpan(state: anytype, address: u64, length: usize) ?[]const u8 {
    if (address == 0) return null;
    if (length == 0) return &.{};
    return state.guestMemoryConst(address, length);
}

fn guestCString(state: anytype, address: u64, maximum: usize) ?[]const u8 {
    if (address == 0) return null;
    var length: usize = 0;
    while (length < maximum) {
        const chunk_length = @min(256, maximum - length);
        if (state.guestMemoryConst(address +| length, chunk_length)) |chunk| {
            if (std.mem.indexOfScalar(u8, chunk, 0)) |terminator| {
                return state.guestMemoryConst(address, length + terminator);
            }
            length += chunk_length;
            continue;
        }
        const byte = state.guestMemoryConst(address +| length, 1) orelse return null;
        if (byte[0] == 0) return state.guestMemoryConst(address, length);
        length += 1;
    }
    return null;
}

fn parseLength(format: []const u8, index: *usize) ?Length {
    if (index.* >= format.len) return null;
    if (format[index.*] == 'h') {
        index.* += 1;
        if (index.* < format.len and format[index.*] == 'h') {
            index.* += 1;
            return .hh;
        }
        return .h;
    }
    if (format[index.*] == 'l') {
        index.* += 1;
        if (index.* < format.len and format[index.*] == 'l') {
            index.* += 1;
            return .ll;
        }
        return .l;
    }
    if (format[index.*] == 'I') {
        index.* += 1;
        if (index.* + 1 < format.len and format[index.*] == '3' and format[index.* + 1] == '2') {
            index.* += 2;
            return .i32;
        }
        if (index.* + 1 < format.len and format[index.*] == '6' and format[index.* + 1] == '4') {
            index.* += 2;
            return .i64;
        }
        return .i64;
    }
    if (format[index.*] == 'z') {
        index.* += 1;
        return .z;
    }
    if (format[index.*] == 't') {
        index.* += 1;
        return .t;
    }
    if (format[index.*] == 'j') {
        index.* += 1;
        return .j;
    }
    if (format[index.*] == 'L') {
        index.* += 1;
        return .capital_l;
    }
    if (format[index.*] == 'w') {
        index.* += 1;
        return .w;
    }
    return .none;
}

const Scanset = struct { members: [256]bool, negated: bool };

fn parseScanset(format: []const u8, index: *usize) ?Scanset {
    if (index.* >= format.len) return null;
    var result = Scanset{ .members = [_]bool{false} ** 256, .negated = false };
    if (format[index.*] == '^') {
        result.negated = true;
        index.* += 1;
    }
    var has_item = false;
    var previous: ?u8 = null;
    if (index.* < format.len and format[index.*] == ']') {
        result.members[']'] = true;
        previous = ']';
        has_item = true;
        index.* += 1;
    }
    while (index.* < format.len and format[index.*] != ']') {
        const current = format[index.*];
        index.* += 1;
        if (current == '-' and previous != null and index.* < format.len and format[index.*] != ']') {
            const last = format[index.*];
            index.* += 1;
            const first = previous.?;
            if (first <= last) {
                var item: u16 = first;
                while (item <= last) : (item += 1) result.members[item] = true;
            } else {
                result.members[first] = true;
                result.members['-'] = true;
                result.members[last] = true;
            }
            previous = last;
            has_item = true;
        } else {
            result.members[current] = true;
            previous = current;
            has_item = true;
        }
    }
    if (index.* >= format.len or format[index.*] != ']' or !has_item) return null;
    index.* += 1;
    return result;
}

const ParsedInteger = struct { value: u64, end: usize };

fn parseInteger(input: []const u8, start: usize, width: usize, conversion: u8) ?ParsedInteger {
    const limit = @min(input.len, start + @min(width, input.len -| start));
    var index = start;
    var negative = false;
    if (index < limit and (input[index] == '+' or input[index] == '-')) {
        negative = input[index] == '-';
        index += 1;
    }

    var base: u8 = switch (conversion) {
        'o' => 8,
        'x', 'X', 'p' => 16,
        else => 10,
    };
    if (conversion == 'i') {
        if (index < limit and input[index] == '0') {
            base = 8;
            if (index + 2 < limit and input[index + 1] == 'x' or index + 2 < limit and input[index + 1] == 'X') {
                base = 16;
                index += 2;
            }
        }
    } else if (base == 16 and index + 1 < limit and input[index] == '0' and (input[index + 1] == 'x' or input[index + 1] == 'X')) {
        index += 2;
    }

    const digits_start = index;
    var value: u64 = 0;
    while (index < limit) : (index += 1) {
        const digit = digitValue(input[index]) orelse break;
        if (digit >= base) break;
        value = value *% base +% digit;
    }
    if (index == digits_start) return null;
    if (negative) value = 0 -% value;
    return .{ .value = value, .end = index };
}

fn digitValue(byte: u8) ?u8 {
    if (byte >= '0' and byte <= '9') return byte - '0';
    if (byte >= 'a' and byte <= 'f') return byte - 'a' + 10;
    if (byte >= 'A' and byte <= 'F') return byte - 'A' + 10;
    return null;
}

fn parseFloatToken(input: []const u8, start: usize, width: usize) ?struct { value: f64, end: usize } {
    const limit = @min(input.len, start + @min(width, input.len -| start));
    var end = start;
    while (end < limit and input[end] != 0 and !isWhitespace(input[end])) : (end += 1) {}
    while (end > start) : (end -= 1) {
        if (std.fmt.parseFloat(f64, input[start..end])) |value| {
            return .{ .value = value, .end = end };
        } else |_| {}
    }
    return null;
}

fn storeInteger(state: anytype, destination: u64, value: u64, length: Length, signed: bool) bool {
    _ = signed; // The bit pattern is identical for signed and unsigned stores.
    const bytes: usize = switch (length) {
        .hh => 1,
        .h => 2,
        .i32 => 4,
        .none, .l => 4, // Windows long is 32 bits.
        .ll, .i64, .z, .t, .j => 8,
        .capital_l, .w => return false,
    };
    const target = state.guestMemory(destination, bytes) orelse return false;
    writeLittleEndian(target, value);
    return true;
}

fn storeFloat32(state: anytype, destination: u64, value: f32) bool {
    const target = state.guestMemory(destination, 4) orelse return false;
    writeLittleEndian(target, @as(u32, @bitCast(value)));
    return true;
}

fn storeFloat64(state: anytype, destination: u64, value: f64) bool {
    const target = state.guestMemory(destination, 8) orelse return false;
    writeLittleEndian(target, @as(u64, @bitCast(value)));
    return true;
}

fn writeLittleEndian(target: []u8, value: u64) void {
    for (target, 0..) |*byte, index| byte.* = @truncate(value >> @intCast(index * 8));
}

fn isIntegerConversion(conversion: u8) bool {
    return switch (conversion) {
        'd', 'i', 'u', 'o', 'x', 'X', 'p' => true,
        else => false,
    };
}

fn isSignedConversion(conversion: u8) bool {
    return conversion == 'd' or conversion == 'i';
}

fn isFloatConversion(conversion: u8) bool {
    return switch (conversion) {
        'a', 'A', 'e', 'E', 'f', 'F', 'g', 'G' => true,
        else => false,
    };
}

fn isDigit(byte: u8) bool {
    return byte >= '0' and byte <= '9';
}

fn isWhitespace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r' or byte == 0x0b or byte == 0x0c;
}

test "UCRT vsscanf parses signed, base-detected, and string fields into guest destinations" {
    const State = struct {
        regs: Registers = .{ .rsp = 0x1000 },
        bytes: [4096]u8 = @splat(0),
        diagnose_abi: bool = false,
        const Registers = struct { rax: u64 = 0, rcx: u64 = 0, rdx: u64 = 0, r8: u64 = 0, r9: u64 = 0, rsp: u64 = 0, rip: u64 = 0 };
        pub fn guestMemory(self: *@This(), address: u64, count: u64) ?[]u8 {
            const offset = address -| 0x1000;
            if (address < 0x1000 or offset > self.bytes.len or count > self.bytes.len - offset) return null;
            return self.bytes[@intCast(offset)..][0..@intCast(count)];
        }
        pub fn guestMemoryConst(self: *const @This(), address: u64, count: u64) ?[]const u8 {
            const offset = address -| 0x1000;
            if (address < 0x1000 or offset > self.bytes.len or count > self.bytes.len - offset) return null;
            return self.bytes[@intCast(offset)..][0..@intCast(count)];
        }
        pub fn read64(self: *const @This(), address: u64) u64 {
            const bytes = self.guestMemoryConst(address, 8) orelse return 0;
            return std.mem.readInt(u64, @ptrCast(bytes.ptr), .little);
        }
    };
    const Api = struct {
        pub const _log = std.log.scoped(.stdio_scan_test);
        pub fn _arg(state: anytype, index: usize, direct_return_rip: ?u64) u64 {
            return switch (index) {
                0 => state.regs.rcx,
                1 => state.regs.rdx,
                2 => state.regs.r8,
                3 => state.regs.r9,
                else => state.read64(state.regs.rsp + (if (direct_return_rip != null) @as(u64, 32) else 40) + (index - 4) * 8),
            };
        }
        pub fn _guestStateField(state: anytype, comptime name: []const u8) *@FieldType(@TypeOf(state.*), name) {
            return &@field(state.*, name);
        }
        pub fn _finish(state: anytype, direct_return_rip: ?u64) void {
            state.regs.rip = direct_return_rip orelse state.read64(state.regs.rsp);
        }
    };

    var state: State = .{};
    @memcpy(state.guestMemory(0x1100, 14).?, "-42 0x2a name\x00");
    @memcpy(state.guestMemory(0x1180, 9).?, "%d %i %s\x00");
    writeLittleEndian(state.guestMemory(0x1300, 8).?, 0x1200);
    writeLittleEndian(state.guestMemory(0x1308, 8).?, 0x1208);
    writeLittleEndian(state.guestMemory(0x1310, 8).?, 0x1220);
    state.regs.rcx = 0;
    state.regs.rdx = 0x1100;
    state.regs.r8 = std.math.maxInt(u64);
    state.regs.r9 = 0x1180;
    state.regs.rsp = 0x1000;
    writeLittleEndian(state.guestMemory(0x1020, 8).?, 0); // locale
    writeLittleEndian(state.guestMemory(0x1028, 8).?, 0x1300); // va_list

    try std.testing.expect(handle(Api, &state, "__stdio_common_vsscanf", 0x5000));
    try std.testing.expectEqual(@as(u64, 3), state.regs.rax);
    try std.testing.expectEqual(@as(i32, -42), @as(i32, @bitCast(@as(u32, @truncate(state.read64(0x1200))))));
    try std.testing.expectEqual(@as(u32, 42), @as(u32, @truncate(state.read64(0x1208))));
    try std.testing.expectEqualStrings("name", state.guestMemoryConst(0x1220, 4).?);
    try std.testing.expectEqual(@as(u8, 0), state.guestMemoryConst(0x1224, 1).?[0]);
    try std.testing.expectEqual(@as(u64, 0x5000), state.regs.rip);
}

test "UCRT vsscanf handles scansets, suppression, counts, widths, and input failure" {
    const State = struct {
        regs: Registers = .{ .rsp = 0x1000 },
        bytes: [4096]u8 = @splat(0),
        diagnose_abi: bool = false,
        const Registers = struct { rax: u64 = 0, rcx: u64 = 0, rdx: u64 = 0, r8: u64 = 0, r9: u64 = 0, rsp: u64 = 0, rip: u64 = 0 };
        pub fn guestMemory(self: *@This(), address: u64, count: u64) ?[]u8 {
            const offset = address -| 0x1000;
            if (address < 0x1000 or offset > self.bytes.len or count > self.bytes.len - offset) return null;
            return self.bytes[@intCast(offset)..][0..@intCast(count)];
        }
        pub fn guestMemoryConst(self: *const @This(), address: u64, count: u64) ?[]const u8 {
            const offset = address -| 0x1000;
            if (address < 0x1000 or offset > self.bytes.len or count > self.bytes.len - offset) return null;
            return self.bytes[@intCast(offset)..][0..@intCast(count)];
        }
        pub fn read64(self: *const @This(), address: u64) u64 {
            const bytes = self.guestMemoryConst(address, 8) orelse return 0;
            return std.mem.readInt(u64, @ptrCast(bytes.ptr), .little);
        }
    };
    const Api = struct {
        pub const _log = std.log.scoped(.stdio_scan_test);
        pub fn _arg(state: anytype, index: usize, direct_return_rip: ?u64) u64 {
            return switch (index) {
                0 => state.regs.rcx,
                1 => state.regs.rdx,
                2 => state.regs.r8,
                3 => state.regs.r9,
                else => state.read64(state.regs.rsp + (if (direct_return_rip != null) @as(u64, 32) else 40) + (index - 4) * 8),
            };
        }
        pub fn _guestStateField(state: anytype, comptime name: []const u8) *@FieldType(@TypeOf(state.*), name) {
            return &@field(state.*, name);
        }
        pub fn _finish(state: anytype, direct_return_rip: ?u64) void {
            state.regs.rip = direct_return_rip orelse state.read64(state.regs.rsp);
        }
    };

    var state: State = .{};
    @memcpy(state.guestMemory(0x1100, 8).?, "abc=27\x00x");
    @memcpy(state.guestMemory(0x1180, 15).?, "%*3[a-z]=%2d%n\x00");
    writeLittleEndian(state.guestMemory(0x1300, 8).?, 0x1200);
    writeLittleEndian(state.guestMemory(0x1308, 8).?, 0x1220);
    writeLittleEndian(state.guestMemory(0x1310, 8).?, 0x1230);
    state.regs.rdx = 0x1100;
    state.regs.r8 = std.math.maxInt(u64);
    state.regs.r9 = 0x1180;
    writeLittleEndian(state.guestMemory(0x1028, 8).?, 0x1300);

    try std.testing.expect(handle(Api, &state, "__stdio_common_vsscanf", 0x5000));
    try std.testing.expectEqual(@as(u64, 1), state.regs.rax);
    try std.testing.expectEqual(@as(u32, 27), @as(u32, @truncate(state.read64(0x1200))));
    try std.testing.expectEqual(@as(u32, 6), @as(u32, @truncate(state.read64(0x1220))));

    @memset(state.guestMemory(0x1100, 2).?, 0);
    @memcpy(state.guestMemory(0x1180, 3).?, "%d\x00");
    state.regs.rax = 0;
    try std.testing.expect(handle(Api, &state, "__stdio_common_vsscanf", 0x5000));
    try std.testing.expectEqual(eof, state.regs.rax);
}
