//! Kernel32 module-handle and virtual-path support for GetModuleFileName.

const std = @import("std");

/// Selects the path Windows exposes for a module handle.
///
/// A null handle names the process image. Other handles must resolve through
/// the loaded-module registry; they must not silently fall back to the EXE.
pub fn moduleFileNamePath(
    module: u32,
    main_module: u32,
    image_path: []const u8,
    loaded_module_path: ?[]const u8,
) ?[]const u8 {
    if (module == 0 or module == main_module) {
        return if (image_path.len != 0) image_path else null;
    }

    const path = loaded_module_path orelse return null;
    return if (path.len != 0) path else null;
}

/// Map a selected host image path into the guest's confined current-directory
/// mount. The original host path remains separate for host resource access.
pub fn modulePathUnderGuestRoot(path: []const u8, guest_root: []const u8, destination: []u8) ?[]const u8 {
    if (path.len == 0 or guest_root.len == 0) return null;

    var basename_start: usize = 0;
    for (path, 0..) |character, index| {
        if (character == '/' or character == '\\') basename_start = index + 1;
    }
    const basename = path[basename_start..];
    if (basename.len == 0) return null;

    var written: usize = 0;
    for (guest_root) |character| {
        if (written == destination.len) return null;
        destination[written] = if (character == '/') '\\' else character;
        written += 1;
    }
    while (written > 0 and destination[written - 1] == '\\') written -= 1;
    if (written == 0 or written + 1 > destination.len) return null;
    destination[written] = '\\';
    written += 1;
    if (basename.len > destination.len - written) return null;
    @memcpy(destination[written .. written + basename.len], basename);
    written += basename.len;
    return destination[0..written];
}

/// Convert an absolute host path beneath an explicitly mounted host root to
/// that drive's guest Windows path. This preserves subdirectories and rejects
/// sibling-prefix matches such as `/Games2` for a `/Games` mount.
pub fn modulePathUnderHostRoot(path: []const u8, host_root: []const u8, guest_root: []const u8, destination: []u8) ?[]const u8 {
    if (path.len == 0 or host_root.len == 0 or guest_root.len == 0) return null;
    var root = host_root;
    while (root.len > 1 and root[root.len - 1] == '/') root = root[0 .. root.len - 1];
    if (!std.mem.startsWith(u8, path, root)) return null;

    const relative = if (path.len == root.len) "" else blk: {
        if (root.len != 1 or root[0] != '/') {
            if (path[root.len] != '/') return null;
        } else if (path[0] != '/') return null;
        break :blk path[root.len + @intFromBool(root.len != 1 or root[0] != '/') ..];
    };

    var written: usize = 0;
    for (guest_root) |character| {
        if (written == destination.len) return null;
        destination[written] = if (character == '/') '\\' else character;
        written += 1;
    }
    while (written > 0 and destination[written - 1] == '\\') written -= 1;
    if (written == 0) return null;
    if (relative.len == 0) {
        if (written + 1 > destination.len) return null;
        destination[written] = '\\';
        return destination[0 .. written + 1];
    }
    if (written + 1 > destination.len) return null;
    destination[written] = '\\';
    written += 1;
    if (relative.len > destination.len - written) return null;
    for (relative) |character| {
        if (character == '\\' or character == 0) return null;
        destination[written] = if (character == '/') '\\' else character;
        written += 1;
    }
    return destination[0..written];
}
