//! Small command-line parsing helpers for CRT startup entry points.

const std = @import("std");

/// Return the byte offset of the WinMain command-line tail after argv[0].
/// The input is the guest's already materialized ANSI command line.
pub fn narrowWinMainTailOffset(command_line: []const u8) usize {
    var index: usize = 0;
    var quoted = false;
    while (index < command_line.len) : (index += 1) {
        const character = command_line[index];
        if (character == '"') quoted = !quoted;
        if (character <= ' ' and !quoted) break;
    }
    while (index < command_line.len and command_line[index] <= ' ') : (index += 1) {}
    return index;
}

test "WinMain tail skips quoted executable paths and separating whitespace" {
    const command_line = "\"C:\\Program Files\\Game\\game.exe\"  -windowed --content \"a b\"";
    const tail = narrowWinMainTailOffset(command_line);
    try std.testing.expectEqualStrings("-windowed --content \"a b\"", command_line[tail..]);
}

test "WinMain tail accepts unquoted paths and an empty argument tail" {
    const command_line = "game.exe\t--mode=test";
    const tail = narrowWinMainTailOffset(command_line);
    try std.testing.expectEqualStrings("--mode=test", command_line[tail..]);
    try std.testing.expectEqual("game.exe".len, narrowWinMainTailOffset("game.exe"));
}
