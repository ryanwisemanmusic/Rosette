//! Kernel32 profile-file parsing shared by the PE32 API bridge.
//! The caller owns path policy and guest-memory decoding; this module only
//! interprets bytes already read through the guest file namespace.

const std = @import("std");

fn trimIniWhitespace(value: []const u8) []const u8 {
    return std.mem.trim(u8, value, " \t\r");
}

fn parseInteger(value: []const u8, default_value: u32) u32 {
    var token = trimIniWhitespace(value);
    if (std.mem.indexOfScalar(u8, token, ';')) |comment| token = trimIniWhitespace(token[0..comment]);
    if (token.len == 0) return default_value;

    var negative = false;
    if (token[0] == '+' or token[0] == '-') {
        negative = token[0] == '-';
        token = token[1..];
    }
    var base: u8 = 10;
    if (token.len >= 2 and token[0] == '0' and (token[1] == 'x' or token[1] == 'X')) {
        base = 16;
        token = token[2..];
    }
    if (token.len == 0) return default_value;
    const parsed = std.fmt.parseInt(u32, token, base) catch return default_value;
    return if (negative) 0 -% parsed else parsed;
}

/// Read an integer value from a bounded, already-opened INI file. Section and
/// key matching follows the case-insensitive behavior of Win32 profile APIs.
pub fn getPrivateProfileInt(data: []const u8, section: []const u8, key: []const u8, default_value: u32) u32 {
    var active_section = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw_line| {
        const line = trimIniWhitespace(raw_line);
        if (line.len == 0 or line[0] == ';' or line[0] == '#') continue;
        if (line[0] == '[') {
            const close = std.mem.indexOfScalarPos(u8, line, 1, ']') orelse {
                active_section = false;
                continue;
            };
            active_section = std.ascii.eqlIgnoreCase(trimIniWhitespace(line[1..close]), section);
            continue;
        }
        if (!active_section) continue;
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (!std.ascii.eqlIgnoreCase(trimIniWhitespace(line[0..equals]), key)) continue;
        return parseInteger(line[equals + 1 ..], default_value);
    }
    return default_value;
}
