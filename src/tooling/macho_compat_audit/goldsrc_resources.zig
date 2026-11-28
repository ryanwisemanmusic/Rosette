//! Shared, bounded name handling for GoldSrc cross-file texture checks.
//!
//! A resolved name only proves that a scanned WAD3 directory advertises the
//! texture. It does not prove search order, lump decoding, renderer behavior,
//! or that the running game requests this map.

const std = @import("std");

pub const TextureName = [16]u8;

pub const Archive = struct {
    path: []const u8,
    texture_names: []const TextureName,
    is_wad3: bool,
    valid_container: bool,
};

pub const ArchiveLookup = union(enum) {
    missing,
    ambiguous,
    found: usize,
    found_wrong_format: usize,
};

/// GoldSrc map metadata often retains a mapper's Windows absolute path. For
/// inventory comparison, use only the final slash-delimited component and
/// compare it case-insensitively; this is a candidate match, not proof of the
/// engine's runtime search-path rules.
pub fn basename(path: []const u8) []const u8 {
    var start: usize = 0;
    for (path, 0..) |byte, index| {
        if (byte == '/' or byte == '\\') start = index + 1;
    }
    return path[start..];
}

pub fn findArchive(archives: []const Archive, listed_path: []const u8) ArchiveLookup {
    var best_len: usize = 0;
    var best: ?usize = null;
    var best_ambiguous = false;
    for (archives, 0..) |archive, index| {
        if (!pathHasSuffix(listed_path, archive.path)) continue;
        if (archive.path.len > best_len) {
            best_len = archive.path.len;
            best = index;
            best_ambiguous = false;
        } else if (archive.path.len == best_len) {
            best_ambiguous = true;
        }
    }
    if (best_len != 0) {
        if (best_ambiguous) return .ambiguous;
        const index = best.?;
        return if (archives[index].is_wad3 and archives[index].valid_container)
            .{ .found = index }
        else
            .{ .found_wrong_format = index };
    }

    // Builder-authored absolute paths can name another installation. If no
    // scanned relative path is a suffix, use basename only as weaker evidence;
    // duplicate basenames remain explicitly ambiguous.
    const wanted = basename(listed_path);
    if (wanted.len == 0) return .missing;

    var match: ?usize = null;
    for (archives, 0..) |archive, index| {
        if (!std.ascii.eqlIgnoreCase(basename(archive.path), wanted)) continue;
        if (match != null) return .ambiguous;
        match = index;
    }
    const index = match orelse return .missing;
    return if (archives[index].is_wad3 and archives[index].valid_container)
        .{ .found = index }
    else
        .{ .found_wrong_format = index };
}

pub fn pathHasSuffix(path: []const u8, suffix: []const u8) bool {
    if (suffix.len == 0 or path.len < suffix.len) return false;
    const start = path.len - suffix.len;
    if (start != 0 and !isSeparator(path[start - 1])) return false;
    for (suffix, 0..) |byte, index| {
        if (normalizedPathByte(path[start + index]) != normalizedPathByte(byte)) return false;
    }
    return true;
}

/// Normalize a model or sprite path collected from a BSP entity dictionary.
/// Unsafe, absolute, empty, or traversal-containing references are rejected
/// before allocation. The returned lowercase forward-slash path is only a
/// candidate lookup key; it does not prove GoldSrc search-path precedence.
pub fn normalizeEntityReferencePath(allocator: std.mem.Allocator, path: []const u8) !?[]const u8 {
    if (path.len == 0 or path[0] == '/' or path[0] == '\\' or std.mem.indexOfScalar(u8, path, 0) != null or
        std.mem.indexOfScalar(u8, path, ':') != null)
    {
        return null;
    }

    var component_start: usize = 0;
    for (path, 0..) |byte, index| {
        if (byte != '/' and byte != '\\') continue;
        if (index == component_start or std.mem.eql(u8, path[component_start..index], ".") or
            std.mem.eql(u8, path[component_start..index], ".."))
        {
            return null;
        }
        component_start = index + 1;
    }
    if (component_start == path.len or std.mem.eql(u8, path[component_start..], ".") or
        std.mem.eql(u8, path[component_start..], ".."))
    {
        return null;
    }

    const normalized = try std.ascii.allocLowerString(allocator, path);
    for (normalized) |*byte| if (byte.* == '\\') {
        byte.* = '/';
    };
    return normalized;
}

/// Normalize a relative KeyValues image path. Some Valve resource files use
/// doubled Windows separators inside quoted values. Collapse repeated
/// interior separators, then apply the entity-reference traversal/absolute
/// path checks; leading separators and dot traversal remain rejected.
pub fn normalizeKeyValueResourcePath(allocator: std.mem.Allocator, path: []const u8) !?[]const u8 {
    if (path.len == 0 or isSeparator(path[0])) return null;
    const compact = try allocator.alloc(u8, path.len);
    defer allocator.free(compact);
    var used: usize = 0;
    var previous_separator = false;
    for (path) |byte| {
        if (isSeparator(byte)) {
            if (previous_separator) continue;
            compact[used] = '/';
            used += 1;
            previous_separator = true;
        } else {
            compact[used] = byte;
            used += 1;
            previous_separator = false;
        }
    }
    return normalizeEntityReferencePath(allocator, compact[0..used]);
}

fn normalizedPathByte(byte: u8) u8 {
    return if (byte == '\\') '/' else std.ascii.toLower(byte);
}

fn isSeparator(byte: u8) bool {
    return byte == '/' or byte == '\\';
}

pub fn containsTexture(archive: Archive, wanted: TextureName) bool {
    if (!archive.is_wad3) return false;
    for (archive.texture_names) |candidate| {
        if (equalTextureName(candidate, wanted)) return true;
    }
    return false;
}

pub fn equalTextureName(left: TextureName, right: TextureName) bool {
    const left_len = nameLength(&left);
    const right_len = nameLength(&right);
    if (left_len == 0 or left_len != right_len) return false;
    return std.ascii.eqlIgnoreCase(left[0..left_len], right[0..right_len]);
}

pub fn nameSlice(name: *const TextureName) []const u8 {
    return name[0..nameLength(name)];
}

fn nameLength(name: []const u8) usize {
    return std.mem.indexOfScalar(u8, name, 0) orelse name.len;
}

test "GoldSrc resource names normalize Windows paths and case only for lookup" {
    try std.testing.expectEqualStrings("base.wad", basename("C:\\games\\Half-Life\\base.wad"));
    try std.testing.expectEqualStrings("base.wad", basename("tfc/base.wad"));
    var texture = [_]u8{0} ** 16;
    @memcpy(texture[0..7], "BRICK01");
    var lower = [_]u8{0} ** 16;
    @memcpy(lower[0..7], "brick01");
    try std.testing.expect(equalTextureName(texture, lower));
    try std.testing.expect(!equalTextureName([_]u8{0} ** 16, [_]u8{0} ** 16));
    try std.testing.expectEqualStrings("BRICK01", nameSlice(&texture));
}

test "GoldSrc path suffix matching respects components and Windows separators" {
    try std.testing.expect(pathHasSuffix("Half-Life\\TFC\\models\\Player.MDL", "tfc/models/player.mdl"));
    try std.testing.expect(pathHasSuffix("models/player.mdl", "PLAYER.MDL"));
    try std.testing.expect(!pathHasSuffix("models/player.mdl", "yer.mdl"));
    try std.testing.expect(!pathHasSuffix("models/player.mdl", "other/player.mdl"));
    try std.testing.expect(!pathHasSuffix("models/player.mdl", ""));
}

test "GoldSrc entity path normalization rejects traversal without allocating" {
    const allocator = std.testing.allocator;
    const unsafe_paths = [_][]const u8{
        "",
        "/models/player.mdl",
        "\\models\\player.mdl",
        "C:\\models\\player.mdl",
        "models/../player.mdl",
        "models/./player.mdl",
        "models//player.mdl",
        "models/player.mdl/",
        "models\\..\\player.mdl",
    };
    for (unsafe_paths) |path| {
        try std.testing.expect(try normalizeEntityReferencePath(allocator, path) == null);
    }

    const normalized = (try normalizeEntityReferencePath(allocator, "Models\\Player.MDL")).?;
    defer allocator.free(normalized);
    try std.testing.expectEqualStrings("models/player.mdl", normalized);
}

test "KeyValues resource paths collapse interior doubled separators fail-closed" {
    const allocator = std.testing.allocator;
    const normalized = (try normalizeKeyValueResourcePath(allocator, "resource\\\\VAC_shield")).?;
    defer allocator.free(normalized);
    try std.testing.expectEqualStrings("resource/vac_shield", normalized);
    try std.testing.expect(try normalizeKeyValueResourcePath(allocator, "\\\\server\\share") == null);
    try std.testing.expect(try normalizeKeyValueResourcePath(allocator, "resource\\\\..\\secret") == null);
}

test "GoldSrc WAD lookup keeps missing, ambiguous, and non-WAD3 distinct" {
    const archives = [_]Archive{
        .{ .path = "valve/BASE.WAD", .texture_names = &.{}, .is_wad3 = true, .valid_container = true },
        .{ .path = "tfc/other.wad", .texture_names = &.{}, .is_wad3 = false, .valid_container = true },
        .{ .path = "valve/decals.wad", .texture_names = &.{}, .is_wad3 = true, .valid_container = true },
        .{ .path = "tfc/decals.wad", .texture_names = &.{}, .is_wad3 = true, .valid_container = true },
    };
    try std.testing.expectEqual(@as(usize, 0), findArchive(&archives, "C:\\maps\\base.wad").found);
    try std.testing.expectEqual(@as(usize, 1), findArchive(&archives, "other.wad").found_wrong_format);
    try std.testing.expect(findArchive(&archives, "absent.wad") == .missing);
    try std.testing.expectEqual(@as(usize, 3), findArchive(&archives, "C:\\Half-Life\\tfc\\decals.wad").found);
    const duplicates = [_]Archive{
        archives[0],
        .{ .path = "tfc/base.wad", .texture_names = &.{}, .is_wad3 = true, .valid_container = true },
    };
    try std.testing.expect(findArchive(&duplicates, "base.wad") == .ambiguous);
}
