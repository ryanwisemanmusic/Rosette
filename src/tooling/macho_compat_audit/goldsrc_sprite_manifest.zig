//! Bounded parser for GoldSrc HUD and weapon sprite manifest text files.
//!
//! This validates the declared entry count, record fields, safe relative
//! resource path, and integer rectangle. Resolving sprite files and their atlas
//! bounds is a separate bundle-level check; neither proves the engine loads the
//! manifest.

const std = @import("std");

pub const Entry = struct {
    line: usize,
    name: []const u8,
    resolution: u32,
    sprite: []const u8,
    x: u32,
    y: u32,
    width: u32,
    height: u32,
};

pub const Summary = struct {
    error_detail: ?[]const u8 = null,
    declared_entries: usize = 0,
    entries: []Entry = &.{},
};

const max_entries: usize = 100_000;

/// Parses a GoldSrc sprite manifest. Entry strings borrow `bytes`; the entry
/// slice itself is owned by `allocator`, including on a malformed input.
pub fn inspect(allocator: std.mem.Allocator, bytes: []const u8) !Summary {
    var entries: std.ArrayList(Entry) = .empty;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var line_number: usize = 0;
    var declared: ?usize = null;

    while (lines.next()) |raw_line| {
        line_number += 1;
        const line = stripComment(raw_line);
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;

        var fields = std.mem.tokenizeAny(u8, trimmed, " \t\r");
        const first = fields.next().?;
        if (declared == null) {
            if (fields.next() != null) return fail(allocator, &entries, 0, "manifest entry-count header has extra fields");
            const count = std.fmt.parseInt(usize, first, 10) catch return fail(allocator, &entries, 0, "manifest entry-count header is not an unsigned decimal integer");
            if (count > max_entries) return fail(allocator, &entries, count, "manifest entry count exceeds the bounded parser limit");
            declared = count;
            continue;
        }

        if (entries.items.len >= declared.?) return fail(allocator, &entries, declared.?, "manifest contains more records than its declared count");
        const fields_array = [_][]const u8{
            first,
            fields.next() orelse return fail(allocator, &entries, declared.?, "manifest record is missing fields"),
            fields.next() orelse return fail(allocator, &entries, declared.?, "manifest record is missing fields"),
            fields.next() orelse return fail(allocator, &entries, declared.?, "manifest record is missing fields"),
            fields.next() orelse return fail(allocator, &entries, declared.?, "manifest record is missing fields"),
            fields.next() orelse return fail(allocator, &entries, declared.?, "manifest record is missing fields"),
            fields.next() orelse return fail(allocator, &entries, declared.?, "manifest record is missing fields"),
        };
        if (fields.next() != null) return fail(allocator, &entries, declared.?, "manifest record has more than seven fields");
        if (!isIdentifier(fields_array[0])) return fail(allocator, &entries, declared.?, "manifest sprite label contains unsupported characters");
        if (!isSpriteResourcePath(fields_array[2])) return fail(allocator, &entries, declared.?, "manifest sprite resource path is unsafe or contains an unsupported character");

        const resolution = std.fmt.parseInt(u32, fields_array[1], 10) catch return fail(allocator, &entries, declared.?, "manifest resolution is not an unsigned decimal integer");
        const x = std.fmt.parseInt(u32, fields_array[3], 10) catch return fail(allocator, &entries, declared.?, "manifest rectangle x is not an unsigned decimal integer");
        const y = std.fmt.parseInt(u32, fields_array[4], 10) catch return fail(allocator, &entries, declared.?, "manifest rectangle y is not an unsigned decimal integer");
        const width = std.fmt.parseInt(u32, fields_array[5], 10) catch return fail(allocator, &entries, declared.?, "manifest rectangle width is not an unsigned decimal integer");
        const height = std.fmt.parseInt(u32, fields_array[6], 10) catch return fail(allocator, &entries, declared.?, "manifest rectangle height is not an unsigned decimal integer");
        if (resolution == 0 or width == 0 or height == 0) return fail(allocator, &entries, declared.?, "manifest resolution and rectangle dimensions must be nonzero");
        if (std.math.add(u32, x, width) catch null == null or std.math.add(u32, y, height) catch null == null) {
            return fail(allocator, &entries, declared.?, "manifest rectangle extent overflows 32-bit coordinates");
        }
        try entries.append(allocator, .{
            .line = line_number,
            .name = fields_array[0],
            .resolution = resolution,
            .sprite = fields_array[2],
            .x = x,
            .y = y,
            .width = width,
            .height = height,
        });
    }

    const expected = declared orelse return fail(allocator, &entries, 0, "manifest has no entry-count header");
    if (entries.items.len != expected) return fail(allocator, &entries, expected, "manifest record count does not match its declared count");
    return .{ .declared_entries = expected, .entries = try entries.toOwnedSlice(allocator) };
}

fn fail(allocator: std.mem.Allocator, entries: *std.ArrayList(Entry), declared: usize, detail: []const u8) !Summary {
    return .{
        .error_detail = detail,
        .declared_entries = declared,
        .entries = try entries.toOwnedSlice(allocator),
    };
}

fn stripComment(line: []const u8) []const u8 {
    const comment = std.mem.indexOf(u8, line, "//") orelse return line;
    return line[0..comment];
}

fn isIdentifier(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
    }
    return true;
}

fn isSpriteResourcePath(value: []const u8) bool {
    if (value.len == 0 or value[0] == '/' or value[value.len - 1] == '/' or
        std.mem.indexOf(u8, value, "\\") != null or std.mem.indexOfScalar(u8, value, ':') != null or
        std.mem.indexOfScalar(u8, value, 0) != null or std.ascii.eqlIgnoreCase(std.fs.path.extension(value), ".spr")) return false;

    var parts = std.mem.splitScalar(u8, value, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or !isIdentifier(part)) return false;
    }
    return true;
}

test "GoldSrc sprite manifest parses counted atlas records and comments" {
    const bytes = "2 // declared records\nweapon 320 tfchud02 175 0 80 20\nweapon_s 640 tfchud02 0 0 170 45\n";
    const summary = try inspect(std.testing.allocator, bytes);
    defer std.testing.allocator.free(summary.entries);
    try std.testing.expect(summary.error_detail == null);
    try std.testing.expectEqual(@as(usize, 2), summary.declared_entries);
    try std.testing.expectEqual(@as(usize, 2), summary.entries.len);
    try std.testing.expectEqualStrings("tfchud02", summary.entries[0].sprite);
    try std.testing.expectEqual(@as(usize, 3), summary.entries[1].line);
    try std.testing.expectEqual(@as(u32, 640), summary.entries[1].resolution);
}

test "GoldSrc sprite manifest rejects count drift and malformed records" {
    const short = try inspect(std.testing.allocator, "2\nweapon 320 hud 0 0 10 10\n");
    defer std.testing.allocator.free(short.entries);
    try std.testing.expect(short.error_detail != null);
    try std.testing.expectEqual(@as(usize, 1), short.entries.len);

    const extra = try inspect(std.testing.allocator, "1\nweapon 320 hud 0 0 10 10\nweapon_s 320 hud 0 0 10 10\n");
    defer std.testing.allocator.free(extra.entries);
    try std.testing.expect(extra.error_detail != null);
    try std.testing.expectEqual(@as(usize, 1), extra.entries.len);

    const malformed = try inspect(std.testing.allocator, "1\nweapon 320 hud 0 0 10\n");
    defer std.testing.allocator.free(malformed.entries);
    try std.testing.expect(malformed.error_detail != null);
}

test "GoldSrc sprite manifest rejects unsafe names, zero dimensions, and overflow" {
    const cases = [_][]const u8{
        "1\nweapon 320 ../hud 0 0 10 10\n",
        "1\nweapon 320 2560/../hud 0 0 10 10\n",
        "1\nweapon 320 /hud 0 0 10 10\n",
        "1\nweapon 320 hud.spr 0 0 10 10\n",
        "1\nweapon 320 hud 0 0 0 10\n",
        "1\nweapon 320 hud 4294967295 0 2 1\n",
    };
    for (cases) |bytes| {
        const summary = try inspect(std.testing.allocator, bytes);
        defer std.testing.allocator.free(summary.entries);
        try std.testing.expect(summary.error_detail != null);
    }
}

test "GoldSrc sprite manifest allows safe nested atlas paths" {
    const summary = try inspect(std.testing.allocator, "1\nselection 2560 2560/hud_selection 0 0 510 135\n");
    defer std.testing.allocator.free(summary.entries);
    try std.testing.expect(summary.error_detail == null);
    try std.testing.expectEqualStrings("2560/hud_selection", summary.entries[0].sprite);
}
