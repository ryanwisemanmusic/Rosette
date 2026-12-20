//! Small, portable pieces of Kernel32 console-handle behavior.
//!
//! The PE runtime owns guest-memory and host-descriptor adaptation. This
//! module keeps Windows standard-handle identifiers, file-type values, and
//! UTF-16 console encoding rules in the Kernel32 package.

const std = @import("std");

pub const StandardStream = enum(u8) {
    input = 0,
    output = 1,
    error_output = 2,
};

pub const FileType = enum(u32) {
    unknown = 0,
    disk = 1,
    character = 2,
    pipe = 3,
};

pub const default_input_mode: u32 = 0x0007; // processed, line, echo
pub const default_output_mode: u32 = 0x0003; // processed, wrap at EOL
pub const valid_input_mode_mask: u32 = 0x03FF;
pub const valid_output_mode_mask: u32 = 0x001F;
pub const input_record_size: usize = 20;
pub const input_record_capacity: usize = 256;
const key_event_type: u16 = 0x0001;

pub const InputRecord = [input_record_size]u8;

/// Build the Win32 INPUT_RECORD byte layout for one keyboard transition.
/// KEY_EVENT_RECORD begins at byte offset 4 because the union is 4-byte
/// aligned in the Windows ABI.
pub fn keyInputRecord(code_unit: u16, key_down: bool) InputRecord {
    var record: InputRecord = @splat(0);
    putU16(&record, 0, key_event_type);
    putU32(&record, 4, @intFromBool(key_down));
    putU16(&record, 8, 1); // wRepeatCount
    const virtual_key = virtualKeyForConsoleCharacter(code_unit);
    putU16(&record, 10, virtual_key);
    putU16(&record, 14, if (key_down) code_unit else 0); // UnicodeChar
    if (key_down and code_unit >= 'A' and code_unit <= 'Z') putU32(&record, 16, 0x0010); // SHIFT_PRESSED
    return record;
}

fn virtualKeyForConsoleCharacter(code_unit: u16) u16 {
    return switch (code_unit) {
        'a'...'z' => code_unit - ('a' - 'A'),
        'A'...'Z', '0'...'9' => code_unit,
        '\r' => 0x0D, // VK_RETURN
        '\t' => 0x09, // VK_TAB
        0x08 => 0x08, // VK_BACK
        0x1B => 0x1B, // VK_ESCAPE
        else => 0,
    };
}

pub fn isKeyInputRecord(record: *const InputRecord) bool {
    return getU16(record, 0) == key_event_type;
}

pub fn keyInputIsDown(record: *const InputRecord) bool {
    return getU32(record, 4) != 0;
}

pub fn keyInputCodeUnit(record: *const InputRecord) u16 {
    return getU16(record, 14);
}

/// The ANSI INPUT_RECORD character field uses the active console OEM code
/// page. The current profile exposes CP437; unsupported Unicode characters
/// use the code page's replacement byte rather than leaking UTF-8 bytes.
pub fn keyInputAnsiCodeUnit(code_unit: u16) u16 {
    if (code_unit <= 0x7F) return code_unit;
    return '?';
}

pub fn setKeyInputCodeUnit(record: *InputRecord, code_unit: u16) void {
    putU16(record, 14, code_unit);
}

fn putU16(record: *InputRecord, offset: usize, value: u16) void {
    record[offset] = @truncate(value);
    record[offset + 1] = @truncate(value >> 8);
}

fn putU32(record: *InputRecord, offset: usize, value: u32) void {
    inline for (0..4) |index| record[offset + index] = @truncate(value >> @as(u5, @intCast(index * 8)));
}

fn getU16(record: *const InputRecord, offset: usize) u16 {
    return @as(u16, record[offset]) | (@as(u16, record[offset + 1]) << 8);
}

fn getU32(record: *const InputRecord, offset: usize) u32 {
    return @as(u32, record[offset]) |
        (@as(u32, record[offset + 1]) << 8) |
        (@as(u32, record[offset + 2]) << 16) |
        (@as(u32, record[offset + 3]) << 24);
}

pub fn defaultMode(stream: StandardStream) u32 {
    return if (stream == .input) default_input_mode else default_output_mode;
}

pub fn validMode(stream: StandardStream, mode: u32) bool {
    const mask = if (stream == .input) valid_input_mode_mask else valid_output_mode_mask;
    return mode & ~mask == 0;
}

/// Convert the signed STD_* values passed to GetStdHandle into a stable stream
/// index. The API parameter is a DWORD, so callers should bitcast its low 32
/// bits to i32 before calling this function.
pub fn streamIndex(standard_id: i32) ?StandardStream {
    return switch (standard_id) {
        -10 => .input,
        -11 => .output,
        -12 => .error_output,
        else => null,
    };
}

pub fn fileTypeForHost(mode: anytype, is_tty: bool) FileType {
    if (is_tty or std.c.S.ISCHR(mode)) return .character;
    if (std.c.S.ISFIFO(mode) or std.c.S.ISSOCK(mode)) return .pipe;
    return .disk;
}

pub fn streamIndexValue(stream: StandardStream) u8 {
    return @intFromEnum(stream);
}

fn appendUtf8(destination: []u8, used: *usize, code_point: u32) bool {
    const length: usize = if (code_point <= 0x7F) 1 else if (code_point <= 0x7FF) 2 else if (code_point <= 0xFFFF) 3 else 4;
    if (length > destination.len -| used.*) return false;
    switch (length) {
        1 => destination[used.*] = @intCast(code_point),
        2 => {
            destination[used.*] = @intCast(0xC0 | (code_point >> 6));
            destination[used.* + 1] = @intCast(0x80 | (code_point & 0x3F));
        },
        3 => {
            destination[used.*] = @intCast(0xE0 | (code_point >> 12));
            destination[used.* + 1] = @intCast(0x80 | ((code_point >> 6) & 0x3F));
            destination[used.* + 2] = @intCast(0x80 | (code_point & 0x3F));
        },
        4 => {
            destination[used.*] = @intCast(0xF0 | (code_point >> 18));
            destination[used.* + 1] = @intCast(0x80 | ((code_point >> 12) & 0x3F));
            destination[used.* + 2] = @intCast(0x80 | ((code_point >> 6) & 0x3F));
            destination[used.* + 3] = @intCast(0x80 | (code_point & 0x3F));
        },
        else => unreachable,
    }
    used.* += length;
    return true;
}

/// Encode a bounded UTF-16 span for the host console. Unpaired surrogates are
/// represented as U+FFFD, matching replacement behavior for invalid text.
pub fn utf16ToUtf8(units: []const u16, destination: []u8) ?[]const u8 {
    var used: usize = 0;
    var index: usize = 0;
    while (index < units.len) {
        const first = units[index];
        var code_point: u32 = first;
        if (first >= 0xD800 and first <= 0xDBFF) {
            if (index + 1 < units.len and units[index + 1] >= 0xDC00 and units[index + 1] <= 0xDFFF) {
                code_point = 0x10000 + ((@as(u32, first) - 0xD800) << 10) + (@as(u32, units[index + 1]) - 0xDC00);
                index += 1;
            } else {
                code_point = 0xFFFD;
            }
        } else if (first >= 0xDC00 and first <= 0xDFFF) {
            code_point = 0xFFFD;
        }
        if (!appendUtf8(destination, &used, code_point)) return null;
        index += 1;
    }
    return destination[0..used];
}

/// Return the byte width of one UTF-8 scalar's leading byte, or null for an
/// illegal lead byte. The console adapter reads exactly this many bytes so a
/// bounded UTF-16 read never consumes characters beyond its output capacity.
pub fn utf8SequenceLength(first: u8) ?usize {
    return switch (first) {
        0x00...0x7F => 1,
        0xC2...0xDF => 2,
        0xE0...0xEF => 3,
        0xF0...0xF4 => 4,
        else => null,
    };
}

/// Decode one complete, valid UTF-8 scalar. Overlong encodings, surrogate
/// values, invalid continuation bytes, and out-of-range values are rejected.
pub fn decodeUtf8Scalar(bytes: []const u8) ?u21 {
    if (bytes.len == 0) return null;
    const expected = utf8SequenceLength(bytes[0]) orelse return null;
    if (bytes.len != expected) return null;
    if (expected == 1) return bytes[0];
    for (bytes[1..]) |byte| if (byte & 0xC0 != 0x80) return null;

    var value: u32 = switch (expected) {
        2 => bytes[0] & 0x1F,
        3 => bytes[0] & 0x0F,
        4 => bytes[0] & 0x07,
        else => return null,
    };
    for (bytes[1..]) |byte| value = (value << 6) | (byte & 0x3F);
    if ((expected == 2 and value < 0x80) or
        (expected == 3 and value < 0x800) or
        (expected == 4 and value < 0x10000) or
        value > 0x10FFFF or (value >= 0xD800 and value <= 0xDFFF))
    {
        return null;
    }
    return @intCast(value);
}

/// Encode one Unicode scalar as UTF-16 code units. The returned count is one
/// for BMP values or two for supplementary values.
pub fn scalarToUtf16(code_point: u21, destination: []u16) ?usize {
    if (code_point > 0x10FFFF or (code_point >= 0xD800 and code_point <= 0xDFFF)) return null;
    if (code_point <= 0xFFFF) {
        if (destination.len < 1) return null;
        destination[0] = @intCast(code_point);
        return 1;
    }
    if (destination.len < 2) return null;
    const adjusted: u32 = @as(u32, code_point) - 0x10000;
    destination[0] = @intCast(0xD800 + (adjusted >> 10));
    destination[1] = @intCast(0xDC00 + (adjusted & 0x3FF));
    return 2;
}

test "standard stream identifiers and UTF-16 console encoding follow Win32 values" {
    try std.testing.expectEqual(StandardStream.input, streamIndex(-10).?);
    try std.testing.expectEqual(StandardStream.output, streamIndex(-11).?);
    try std.testing.expectEqual(StandardStream.error_output, streamIndex(-12).?);
    try std.testing.expect(streamIndex(-13) == null);

    const source = [_]u16{ 'A', 0xD83D, 0xDE80, 0xD800, 'B', 0xDC00 };
    var bytes: [16]u8 = undefined;
    const encoded = utf16ToUtf8(&source, &bytes).?;
    try std.testing.expectEqualStrings("A🚀�B�", encoded);
}
