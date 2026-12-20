//! Bounded scanf conversion for i386 Mach-O guests.
//!
//! The source and destination addresses remain guest addresses. This parser
//! handles the scalar/string conversions used by legacy game config parsers
//! without exposing guest pointers to host libc.

const std = @import("std");

const Length = enum { default, hh, h, l, ll, z, t, j, big_l };

pub fn scan(
    source: []const u8,
    format: []const u8,
    destinations: []const u32,
    memory: []u8,
    memory_base: u32,
) i32 {
    var source_index: usize = 0;
    var format_index: usize = 0;
    var argument_index: usize = 0;
    var assigned: i32 = 0;

    while (format_index < format.len) {
        const format_byte = format[format_index];
        if (isSpace(format_byte)) {
            while (format_index < format.len and isSpace(format[format_index])) : (format_index += 1) {}
            while (source_index < source.len and isSpace(source[source_index])) : (source_index += 1) {}
            continue;
        }
        if (format_byte != '%') {
            if (source_index >= source.len) return scanFailure(assigned, true);
            if (source[source_index] != format_byte) return assigned;
            source_index += 1;
            format_index += 1;
            continue;
        }

        format_index += 1;
        if (format_index >= format.len) return assigned;
        if (format[format_index] == '%') {
            if (source_index >= source.len) return scanFailure(assigned, true);
            if (source[source_index] != '%') return assigned;
            source_index += 1;
            format_index += 1;
            continue;
        }

        var suppress = false;
        if (format[format_index] == '*') {
            suppress = true;
            format_index += 1;
        }

        var width: usize = std.math.maxInt(usize);
        const width_start = format_index;
        while (format_index < format.len and std.ascii.isDigit(format[format_index])) : (format_index += 1) {}
        if (format_index != width_start) {
            width = std.fmt.parseInt(usize, format[width_start..format_index], 10) catch std.math.maxInt(usize);
            width = @max(width, 1);
        }

        const length = parseLength(format, &format_index);
        if (format_index >= format.len) return assigned;
        const conversion = format[format_index];
        format_index += 1;

        var scanset: []const u8 = "";
        var scanset_invert = false;
        if (conversion == '[') {
            const set_start = format_index;
            if (format_index < format.len and format[format_index] == '^') {
                scanset_invert = true;
                format_index += 1;
            }
            if (format_index < format.len and format[format_index] == ']') format_index += 1;
            while (format_index < format.len and format[format_index] != ']') : (format_index += 1) {}
            if (format_index >= format.len) return assigned;
            scanset = format[set_start..format_index];
            format_index += 1;
        }

        const skips_leading_space = conversion != 'c' and conversion != '[' and conversion != 'n';
        if (skips_leading_space) {
            while (source_index < source.len and isSpace(source[source_index])) : (source_index += 1) {}
        }

        if (conversion == 'n') {
            if (!suppress) {
                const destination = nextDestination(destinations, &argument_index) orelse return assigned;
                if (!storeUnsigned(memory, memory_base, destination, source_index, integerWidth(length))) return assigned;
            }
            continue;
        }

        if (conversion == 'c') {
            const count = if (width == std.math.maxInt(usize)) 1 else width;
            if (source_index > source.len or count > source.len - source_index) return scanFailure(assigned, true);
            if (!suppress) {
                const destination = nextDestination(destinations, &argument_index) orelse return assigned;
                if (!writeBytes(memory, memory_base, destination, source[source_index .. source_index + count])) return assigned;
            }
            source_index += count;
            if (!suppress) assigned += 1;
            continue;
        }

        if (conversion == 's' or conversion == '[') {
            const start = source_index;
            while (source_index < source.len and source_index - start < width) : (source_index += 1) {
                const byte = source[source_index];
                if (conversion == 's') {
                    if (isSpace(byte)) break;
                } else {
                    const contained = scansetContains(scanset, byte);
                    if (contained == scanset_invert) break;
                }
            }
            if (source_index == start) return scanFailure(assigned, source_index >= source.len);
            if (!suppress) {
                const destination = nextDestination(destinations, &argument_index) orelse return assigned;
                if (!writeCString(memory, memory_base, destination, source[start..source_index])) return assigned;
                assigned += 1;
            }
            continue;
        }

        if (isIntegerConversion(conversion)) {
            const start = source_index;
            while (source_index < source.len and source_index - start < width and
                isIntegerByte(source[source_index], conversion)) : (source_index += 1)
            {}
            if (source_index == start) return scanFailure(assigned, source_index >= source.len);
            const token = source[start..source_index];
            const base = integerBase(conversion, token);
            const signed_conversion = conversion == 'd' or conversion == 'i';
            var value: u64 = undefined;
            if (signed_conversion) {
                const parsed = std.fmt.parseInt(i64, token, base) catch return assigned;
                value = @bitCast(parsed);
            } else {
                value = std.fmt.parseInt(u64, token, base) catch return assigned;
            }
            if (!suppress) {
                const destination = nextDestination(destinations, &argument_index) orelse return assigned;
                if (!storeUnsigned(memory, memory_base, destination, value, integerWidth(length))) return assigned;
                assigned += 1;
            }
            continue;
        }

        if (isFloatConversion(conversion)) {
            const start = source_index;
            while (source_index < source.len and source_index - start < width and isFloatByte(source[source_index])) : (source_index += 1) {}
            if (source_index == start) return scanFailure(assigned, source_index >= source.len);
            const parsed = std.fmt.parseFloat(f64, source[start..source_index]) catch return assigned;
            if (!suppress) {
                const destination = nextDestination(destinations, &argument_index) orelse return assigned;
                const bytes = floatWidth(length);
                if (!storeFloat(memory, memory_base, destination, parsed, bytes)) return assigned;
                assigned += 1;
            }
            continue;
        }

        return assigned;
    }
    return assigned;
}

fn parseLength(format: []const u8, index: *usize) Length {
    if (index.* >= format.len) return .default;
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
    const length: Length = switch (format[index.*]) {
        'z' => .z,
        't' => .t,
        'j' => .j,
        'L' => .big_l,
        else => return .default,
    };
    index.* += 1;
    return length;
}

fn nextDestination(destinations: []const u32, index: *usize) ?u32 {
    if (index.* >= destinations.len) return null;
    defer index.* += 1;
    return destinations[index.*];
}

fn writeBytes(memory: []u8, base: u32, address: u32, bytes: []const u8) bool {
    const target = guestSlice(memory, base, address, bytes.len) orelse return false;
    @memcpy(target, bytes);
    return true;
}

fn writeCString(memory: []u8, base: u32, address: u32, bytes: []const u8) bool {
    const target = guestSlice(memory, base, address, bytes.len + 1) orelse return false;
    @memcpy(target[0..bytes.len], bytes);
    target[bytes.len] = 0;
    return true;
}

fn storeUnsigned(memory: []u8, base: u32, address: u32, value: anytype, width: usize) bool {
    const raw: u64 = @intCast(value);
    const target = guestSlice(memory, base, address, width) orelse return false;
    switch (width) {
        1 => target[0] = @truncate(raw),
        2 => std.mem.writeInt(u16, target[0..2], @truncate(raw), .little),
        4 => std.mem.writeInt(u32, target[0..4], @truncate(raw), .little),
        8 => std.mem.writeInt(u64, target[0..8], raw, .little),
        else => return false,
    }
    return true;
}

fn storeFloat(memory: []u8, base: u32, address: u32, value: f64, width: usize) bool {
    const target = guestSlice(memory, base, address, width) orelse return false;
    if (width == 4) {
        const converted: f32 = @floatCast(value);
        std.mem.writeInt(u32, target[0..4], @bitCast(converted), .little);
        return true;
    }
    if (width == 8) {
        std.mem.writeInt(u64, target[0..8], @bitCast(value), .little);
        return true;
    }
    return false;
}

fn guestSlice(memory: []u8, base: u32, address: u32, length: usize) ?[]u8 {
    if (address < base) return null;
    const offset: usize = @intCast(address - base);
    if (offset > memory.len or length > memory.len - offset) return null;
    return memory[offset .. offset + length];
}

fn integerWidth(length: Length) usize {
    return switch (length) {
        .hh => 1,
        .h => 2,
        .ll, .j => 8,
        else => 4,
    };
}

fn floatWidth(length: Length) usize {
    return if (length == .l or length == .big_l) 8 else 4;
}

fn isIntegerConversion(conversion: u8) bool {
    return switch (conversion) {
        'd', 'i', 'u', 'o', 'x', 'X', 'p' => true,
        else => false,
    };
}

fn isFloatConversion(conversion: u8) bool {
    return switch (conversion) {
        'a', 'A', 'e', 'E', 'f', 'F', 'g', 'G' => true,
        else => false,
    };
}

fn integerBase(conversion: u8, token: []const u8) u8 {
    return switch (conversion) {
        'o' => 8,
        'x', 'X', 'p' => 16,
        'i' => blk: {
            var digits = token;
            if (digits.len != 0 and (digits[0] == '+' or digits[0] == '-')) digits = digits[1..];
            if (digits.len >= 2 and digits[0] == '0' and (digits[1] == 'x' or digits[1] == 'X')) break :blk 16;
            if (digits.len > 1 and digits[0] == '0') break :blk 8;
            break :blk 10;
        },
        else => 10,
    };
}

fn isIntegerByte(byte: u8, conversion: u8) bool {
    if (std.ascii.isDigit(byte) or byte == '+' or byte == '-') return true;
    return switch (conversion) {
        'x', 'X', 'p', 'i' => std.ascii.toLower(byte) >= 'a' and std.ascii.toLower(byte) <= 'f' or byte == 'x' or byte == 'X',
        else => false,
    };
}

fn isFloatByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '+' or byte == '-' or byte == '.';
}

fn scansetContains(set: []const u8, byte: u8) bool {
    if (set.len == 0) return false;
    var index: usize = 0;
    if (set[0] == '^') index = 1;
    if (index < set.len and set[index] == ']') {
        if (byte == ']') return true;
        index += 1;
    }
    while (index < set.len) {
        if (index + 2 < set.len and set[index + 1] == '-') {
            if (byte >= set[index] and byte <= set[index + 2]) return true;
            index += 3;
        } else {
            if (byte == set[index]) return true;
            index += 1;
        }
    }
    return false;
}

fn isSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r' or byte == 0x0B or byte == 0x0C;
}

fn scanFailure(assigned: i32, input_failure: bool) i32 {
    if (assigned != 0) return assigned;
    return if (input_failure) -1 else 0;
}
