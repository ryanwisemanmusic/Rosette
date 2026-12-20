//! Bounded formatting helpers for the 32-bit Darwin libc ABI.
//!
//! Variadic guest arguments are 32-bit stack words. They cannot be passed to
//! the 64-bit host libc, so imports such as snprintf/vsnprintf are formatted
//! in guest memory with explicit output and argument bounds.

const std = @import("std");

pub const FormatResult = struct {
    written: usize,
    required: usize,
};

const Writer = struct {
    buffer: []u8,
    required: usize = 0,

    fn appendByte(self: *Writer, byte: u8) void {
        if (self.required < self.buffer.len) self.buffer[self.required] = byte;
        self.required +|= 1;
    }

    fn appendSlice(self: *Writer, value: []const u8) void {
        const room = if (self.required < self.buffer.len) self.buffer.len - self.required else 0;
        const count = @min(room, value.len);
        if (count != 0) @memcpy(self.buffer[self.required .. self.required + count], value[0..count]);
        self.required +|= value.len;
    }

    fn appendRepeat(self: *Writer, byte: u8, count: usize) void {
        const room = if (self.required < self.buffer.len) self.buffer.len - self.required else 0;
        const written = @min(room, count);
        if (written != 0) @memset(self.buffer[self.required .. self.required + written], byte);
        self.required +|= count;
    }
};

/// Format a common C printf subset. `words` are raw 32-bit guest vararg words;
/// `strings[index]` is the guest string at the corresponding word, or empty
/// when that word is not a valid string pointer. The result follows
/// vsnprintf's would-have-written return convention.
pub fn format(
    destination: []u8,
    format_text: []const u8,
    words: []const u32,
    strings: []const []const u8,
) FormatResult {
    var writer = Writer{ .buffer = if (destination.len == 0) destination else destination[0 .. destination.len - 1] };
    var cursor: usize = 0;
    var argument: usize = 0;

    while (cursor < format_text.len) {
        if (format_text[cursor] != '%' or cursor + 1 >= format_text.len) {
            writer.appendByte(format_text[cursor]);
            cursor += 1;
            continue;
        }
        cursor += 1;
        if (format_text[cursor] == '%') {
            writer.appendByte('%');
            cursor += 1;
            continue;
        }

        var left = false;
        var plus = false;
        var space = false;
        var alternate = false;
        var zero = false;
        while (cursor < format_text.len) : (cursor += 1) {
            switch (format_text[cursor]) {
                '-' => left = true,
                '+' => plus = true,
                ' ' => space = true,
                '#' => alternate = true,
                '0' => zero = true,
                else => break,
            }
        }

        var width: usize = 0;
        if (cursor < format_text.len and format_text[cursor] == '*') {
            const raw_width = signedWord(words, argument);
            argument += 1;
            cursor += 1;
            if (raw_width < 0) {
                left = true;
                width = @intCast(-@as(i64, raw_width));
            } else width = @intCast(raw_width);
        } else {
            while (cursor < format_text.len and std.ascii.isDigit(format_text[cursor])) : (cursor += 1) {
                width = boundedDecimal(width, format_text[cursor] - '0');
            }
        }

        var precision: ?usize = null;
        if (cursor < format_text.len and format_text[cursor] == '.') {
            cursor += 1;
            if (cursor < format_text.len and format_text[cursor] == '*') {
                const raw_precision = signedWord(words, argument);
                argument += 1;
                cursor += 1;
                if (raw_precision >= 0) precision = @intCast(raw_precision);
            } else {
                var value: usize = 0;
                while (cursor < format_text.len and std.ascii.isDigit(format_text[cursor])) : (cursor += 1) {
                    value = boundedDecimal(value, format_text[cursor] - '0');
                }
                precision = value;
            }
        }

        var wide = false;
        if (cursor < format_text.len) {
            if (format_text[cursor] == 'h' or format_text[cursor] == 'l') {
                const length = format_text[cursor];
                cursor += 1;
                wide = length == 'l';
                if (cursor < format_text.len and format_text[cursor] == length) {
                    wide = length == 'l';
                    cursor += 1;
                }
            } else if (std.mem.indexOfScalar(u8, "ztjL", format_text[cursor]) != null) {
                wide = format_text[cursor] != 'L';
                cursor += 1;
            }
        }
        if (cursor >= format_text.len) break;

        const conversion = format_text[cursor];
        cursor += 1;
        if (conversion == 'm') {
            writer.appendSlice("Success");
            continue;
        }
        if (conversion == 'n') {
            argument += 1;
            continue;
        }

        const word_index = argument;
        const low = word(words, argument);
        var value: u64 = low;
        if (wide and argument + 1 < words.len) value |= @as(u64, words[argument + 1]) << 32;
        argument += if (wide) 2 else 1;

        switch (conversion) {
            's' => {
                const text = if (low == 0) "(null)" else stringAt(strings, word_index);
                const limited = if (precision) |limit| text[0..@min(text.len, limit)] else text;
                paddedSlice(&writer, limited, width, left, ' ');
            },
            'c' => {
                const byte: u8 = @truncate(low);
                if (!left and width > 1) writer.appendRepeat(' ', width - 1);
                writer.appendByte(byte);
                if (left and width > 1) writer.appendRepeat(' ', width - 1);
            },
            'd', 'i' => {
                const signed_value: i64 = if (wide) @bitCast(value) else signedWord(words, word_index);
                const magnitude: u64 = if (signed_value < 0) 0 -% @as(u64, @bitCast(signed_value)) else @intCast(signed_value);
                formatInteger(&writer, magnitude, 10, false, true, signed_value < 0, plus, space, alternate, zero, left, width, precision, false);
            },
            'u' => formatInteger(&writer, value, 10, false, false, false, false, false, alternate, zero, left, width, precision, false),
            'o' => formatInteger(&writer, value, 8, false, false, false, false, false, alternate, zero, left, width, precision, false),
            'x', 'X' => formatInteger(&writer, value, 16, false, false, false, false, false, alternate, zero, left, width, precision, conversion == 'X'),
            'p' => formatInteger(&writer, low, 16, true, false, false, false, false, true, zero, left, width, precision, false),
            else => {
                writer.appendByte('%');
                writer.appendByte(conversion);
            },
        }
    }

    if (destination.len != 0) destination[@min(writer.required, destination.len - 1)] = 0;
    return .{ .written = @min(writer.required, if (destination.len == 0) 0 else destination.len - 1), .required = writer.required };
}

fn word(words: []const u32, index: usize) u32 {
    return if (index < words.len) words[index] else 0;
}

fn signedWord(words: []const u32, index: usize) i32 {
    return @bitCast(word(words, index));
}

fn stringAt(strings: []const []const u8, index: usize) []const u8 {
    return if (index < strings.len) strings[index] else "";
}

fn boundedDecimal(value: usize, digit: u8) usize {
    return @min(value *| 10 +| digit, 1_000_000);
}

fn paddedSlice(writer: *Writer, value: []const u8, width: usize, left: bool, pad: u8) void {
    const padding = width -| value.len;
    if (!left) writer.appendRepeat(pad, padding);
    writer.appendSlice(value);
    if (left) writer.appendRepeat(' ', padding);
}

fn formatInteger(
    writer: *Writer,
    value: u64,
    radix: u8,
    pointer: bool,
    signed: bool,
    negative: bool,
    plus: bool,
    space: bool,
    alternate: bool,
    zero: bool,
    left: bool,
    width: usize,
    precision: ?usize,
    uppercase: bool,
) void {
    var scratch: [64]u8 = undefined;
    const digits = if (uppercase) "0123456789ABCDEF" else "0123456789abcdef";
    var number = value;
    var digit_count: usize = 0;
    if (number == 0) {
        if (precision == null or precision.? != 0) {
            scratch[digit_count] = '0';
            digit_count += 1;
        }
    } else {
        while (number != 0 and digit_count < scratch.len) : (digit_count += 1) {
            scratch[digit_count] = digits[@intCast(number % radix)];
            number /= radix;
        }
    }
    const min_digits = @max(digit_count, precision orelse 0);
    var prefix: [2]u8 = undefined;
    var prefix_len: usize = 0;
    if (negative) {
        prefix[prefix_len] = '-';
        prefix_len += 1;
    } else if (signed and plus) {
        prefix[prefix_len] = '+';
        prefix_len += 1;
    } else if (signed and space) {
        prefix[prefix_len] = ' ';
        prefix_len += 1;
    }
    if (pointer or (alternate and value != 0 and radix == 16)) {
        prefix[prefix_len] = '0';
        prefix[prefix_len + 1] = if (uppercase) 'X' else 'x';
        prefix_len += 2;
    } else if (alternate and radix == 8 and (digit_count == 0 or scratch[digit_count - 1] != '0')) {
        prefix[prefix_len] = '0';
        prefix_len += 1;
    }

    const total = prefix_len + min_digits;
    const pad_count = width -| total;
    const width_zeroes = zero and !left and precision == null;
    if (!left and !width_zeroes) writer.appendRepeat(' ', pad_count);
    writer.appendSlice(prefix[0..prefix_len]);
    if (width_zeroes) writer.appendRepeat('0', pad_count);
    writer.appendRepeat('0', min_digits -| digit_count);
    var cursor = digit_count;
    while (cursor > 0) {
        cursor -= 1;
        writer.appendByte(scratch[cursor]);
    }
    if (left) writer.appendRepeat(' ', pad_count);
}
