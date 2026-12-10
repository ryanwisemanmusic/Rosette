//! Win32 file attribute projection for entries backed by the host filesystem.
const std = @import("std");

pub const read_only: u32 = 0x0000_0001;
pub const hidden: u32 = 0x0000_0002;
pub const directory: u32 = 0x0000_0010;
pub const normal: u32 = 0x0000_0080;

/// Project basic host metadata to FILE_ATTRIBUTE_* values.
///
/// POSIX hosts do not expose the Win32 System bit for these files. Dot-prefixed
/// names are hidden to Windows callers, including volume metadata such as
/// `.Spotlight-V100` and `.fseventsd`. FILE_ATTRIBUTE_NORMAL is emitted only
/// when no other attribute applies, as required by Win32.
pub fn fromHostMetadata(is_directory: bool, is_writable: bool, basename: []const u8) u32 {
    var attributes: u32 = 0;
    if (is_directory) attributes |= directory;
    if (!is_writable) attributes |= read_only;
    if (basename.len != 0 and basename[0] == '.') attributes |= hidden;
    return if (attributes == 0) normal else attributes;
}

test "FILE_ATTRIBUTE_NORMAL is emitted by itself" {
    try std.testing.expectEqual(normal, fromHostMetadata(false, true, "game.dat"));
    try std.testing.expectEqual(directory, fromHostMetadata(true, true, "Data"));
}

test "host dot metadata is hidden without FILE_ATTRIBUTE_NORMAL" {
    try std.testing.expectEqual(hidden, fromHostMetadata(false, true, ".fseventsd-uuid"));
    try std.testing.expectEqual(directory | hidden, fromHostMetadata(true, true, ".Spotlight-V100"));
    try std.testing.expectEqual(read_only | hidden, fromHostMetadata(false, false, ".DS_Store"));
    try std.testing.expectEqual(directory | read_only | hidden, fromHostMetadata(true, false, ".fseventsd"));
}
