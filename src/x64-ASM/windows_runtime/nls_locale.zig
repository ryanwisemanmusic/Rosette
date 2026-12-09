//! Win32 default locale-name query backed by the host's locale environment.
//! The returned BCP-47-style name is copied into guest UTF-16 memory; no host
//! pointers cross the guest ABI boundary.

const std = @import("std");

const LocaleName = struct {
    // LOCALE_NAME_MAX_LENGTH is 85 UTF-16 code units including the NUL.
    bytes: [84]u8 = @splat(0),
    len: usize = 0,

    fn slice(self: *const LocaleName) []const u8 {
        return self.bytes[0..self.len];
    }
};

const error_invalid_parameter: u32 = 87;
const error_insufficient_buffer: u32 = 122;
const locale_allow_neutral_names: u32 = 0x0800_0000;
const locale_invariant_lcid: u32 = 0x0000_007F;

pub fn handle(comptime api: type, state: anytype, name: []const u8, direct_return_rip: ?u64) bool {
    if (std.mem.eql(u8, name, "GetUserDefaultLocaleName")) {
        return handleGetUserDefaultLocaleName(api, state, direct_return_rip, configuredLocaleName());
    }
    if (std.mem.eql(u8, name, "LocaleNameToLCID")) {
        return handleLocaleNameToLcid(api, state, direct_return_rip);
    }
    return false;
}

fn handleGetUserDefaultLocaleName(comptime api: type, state: anytype, direct_return_rip: ?u64, locale_name: LocaleName) bool {
    const destination = api._arg(state, 0, direct_return_rip);
    const capacity: i32 = @bitCast(@as(u32, @truncate(api._arg(state, 1, direct_return_rip))));
    const needed_units = locale_name.len + 1;

    if (capacity <= 0 or destination == 0) {
        api._guestStateField(state, "windows_last_error").* = error_insufficient_buffer;
        api._guestStateField(state, "regs").*.rax = 0;
        api._finish(state, direct_return_rip);
        return true;
    }
    if (@as(usize, @intCast(capacity)) < needed_units) {
        api._guestStateField(state, "windows_last_error").* = error_insufficient_buffer;
        api._guestStateField(state, "regs").*.rax = 0;
        api._finish(state, direct_return_rip);
        return true;
    }

    const output_bytes = @as(u64, @intCast(needed_units)) * 2;
    if (state.guestMemory(destination, output_bytes) == null) {
        api._guestStateField(state, "windows_last_error").* = error_invalid_parameter;
        api._guestStateField(state, "regs").*.rax = 0;
        api._finish(state, direct_return_rip);
        return true;
    }

    for (locale_name.slice(), 0..) |unit, index| {
        state.write16(destination + @as(u64, @intCast(index * 2)), unit);
    }
    state.write16(destination + @as(u64, @intCast(locale_name.len * 2)), 0);
    api._publishGuestPathWrites();
    api._guestStateField(state, "windows_last_error").* = 0;
    api._guestStateField(state, "regs").*.rax = needed_units;
    if (state.diagnose_abi) {
        api._log.info("Windows GetUserDefaultLocaleName: value={s} source=host_locale", .{locale_name.slice()});
    }
    api._finish(state, direct_return_rip);
    return true;
}

fn handleLocaleNameToLcid(comptime api: type, state: anytype, direct_return_rip: ?u64) bool {
    const source = api._arg(state, 0, direct_return_rip);
    const flags: u32 = @truncate(api._arg(state, 1, direct_return_rip));
    if (flags != 0 and flags != locale_allow_neutral_names) {
        api._guestStateField(state, "windows_last_error").* = error_invalid_parameter;
        api._guestStateField(state, "regs").*.rax = 0;
        api._finish(state, direct_return_rip);
        return true;
    }

    const locale_name = if (source == 0) configuredLocaleName() else readGuestLocaleName(state, source) orelse {
        api._guestStateField(state, "windows_last_error").* = error_invalid_parameter;
        api._guestStateField(state, "regs").*.rax = 0;
        api._finish(state, direct_return_rip);
        return true;
    };
    const lcid = localeNameToLcid(locale_name.slice(), flags);
    api._guestStateField(state, "windows_last_error").* = if (lcid == 0) error_invalid_parameter else 0;
    api._guestStateField(state, "regs").*.rax = lcid;
    if (state.diagnose_abi) {
        api._log.info("Windows LocaleNameToLCID: value={s} lcid=0x{x} flags=0x{x}", .{ locale_name.slice(), lcid, flags });
    }
    api._finish(state, direct_return_rip);
    return true;
}

fn readGuestLocaleName(state: anytype, address: u64) ?LocaleName {
    var bytes: [84]u8 = undefined;
    var length: usize = 0;
    while (length < bytes.len) : (length += 1) {
        const guest = state.guestMemory(address + @as(u64, @intCast(length * 2)), 2) orelse return null;
        const pair: *const [2]u8 = @ptrCast(guest.ptr);
        const unit = std.mem.readInt(u16, pair, .little);
        if (unit == 0) {
            if (length == 0) return .{}; // LOCALE_NAME_INVARIANT
            return parseLocaleName(bytes[0..length]);
        }
        if (unit > 0x7f) return null;
        bytes[length] = @intCast(unit);
    }
    return null;
}

fn localeNameToLcid(locale: []const u8, flags: u32) u32 {
    if (locale.len == 0) return locale_invariant_lcid;
    const mappings = [_]struct { name: []const u8, lcid: u32 }{
        .{ .name = "ar-SA", .lcid = 0x0401 },
        .{ .name = "bg-BG", .lcid = 0x0402 },
        .{ .name = "ca-ES", .lcid = 0x0403 },
        .{ .name = "zh-TW", .lcid = 0x0404 },
        .{ .name = "cs-CZ", .lcid = 0x0405 },
        .{ .name = "da-DK", .lcid = 0x0406 },
        .{ .name = "de-DE", .lcid = 0x0407 },
        .{ .name = "el-GR", .lcid = 0x0408 },
        .{ .name = "en-US", .lcid = 0x0409 },
        .{ .name = "fi-FI", .lcid = 0x040B },
        .{ .name = "fr-FR", .lcid = 0x040C },
        .{ .name = "he-IL", .lcid = 0x040D },
        .{ .name = "hu-HU", .lcid = 0x040E },
        .{ .name = "is-IS", .lcid = 0x040F },
        .{ .name = "it-IT", .lcid = 0x0410 },
        .{ .name = "ja-JP", .lcid = 0x0411 },
        .{ .name = "ko-KR", .lcid = 0x0412 },
        .{ .name = "nl-NL", .lcid = 0x0413 },
        .{ .name = "nb-NO", .lcid = 0x0414 },
        .{ .name = "pl-PL", .lcid = 0x0415 },
        .{ .name = "pt-BR", .lcid = 0x0416 },
        .{ .name = "ro-RO", .lcid = 0x0418 },
        .{ .name = "ru-RU", .lcid = 0x0419 },
        .{ .name = "hr-HR", .lcid = 0x041A },
        .{ .name = "sk-SK", .lcid = 0x041B },
        .{ .name = "sq-AL", .lcid = 0x041C },
        .{ .name = "sv-SE", .lcid = 0x041D },
        .{ .name = "th-TH", .lcid = 0x041E },
        .{ .name = "tr-TR", .lcid = 0x041F },
        .{ .name = "ur-PK", .lcid = 0x0420 },
        .{ .name = "id-ID", .lcid = 0x0421 },
        .{ .name = "uk-UA", .lcid = 0x0422 },
        .{ .name = "be-BY", .lcid = 0x0423 },
        .{ .name = "sl-SI", .lcid = 0x0424 },
        .{ .name = "et-EE", .lcid = 0x0425 },
        .{ .name = "lv-LV", .lcid = 0x0426 },
        .{ .name = "lt-LT", .lcid = 0x0427 },
        .{ .name = "fa-IR", .lcid = 0x0429 },
        .{ .name = "vi-VN", .lcid = 0x042A },
        .{ .name = "hy-AM", .lcid = 0x042B },
        .{ .name = "az-Latn-AZ", .lcid = 0x042C },
        .{ .name = "eu-ES", .lcid = 0x042D },
        .{ .name = "mk-MK", .lcid = 0x042F },
        .{ .name = "af-ZA", .lcid = 0x0436 },
        .{ .name = "ka-GE", .lcid = 0x0437 },
        .{ .name = "fo-FO", .lcid = 0x0438 },
        .{ .name = "hi-IN", .lcid = 0x0439 },
        .{ .name = "ms-MY", .lcid = 0x043E },
        .{ .name = "kk-KZ", .lcid = 0x043F },
        .{ .name = "uz-Latn-UZ", .lcid = 0x0443 },
        .{ .name = "bn-IN", .lcid = 0x0445 },
        .{ .name = "sw-KE", .lcid = 0x0441 },
        .{ .name = "ta-IN", .lcid = 0x0449 },
        .{ .name = "en-GB", .lcid = 0x0809 },
        .{ .name = "en-AU", .lcid = 0x0C09 },
        .{ .name = "en-CA", .lcid = 0x1009 },
        .{ .name = "en-IN", .lcid = 0x4009 },
        .{ .name = "es-ES", .lcid = 0x0C0A },
        .{ .name = "es-MX", .lcid = 0x080A },
        .{ .name = "pt-PT", .lcid = 0x0816 },
        .{ .name = "zh-CN", .lcid = 0x0804 },
        .{ .name = "zh-HK", .lcid = 0x0C04 },
        .{ .name = "zh-SG", .lcid = 0x1004 },
    };
    for (mappings) |mapping| {
        if (std.ascii.eqlIgnoreCase(locale, mapping.name)) return mapping.lcid;
    }

    if (flags == locale_allow_neutral_names) {
        const neutral = [_]struct { name: []const u8, lcid: u32 }{
            .{ .name = "ar", .lcid = 0x0001 }, .{ .name = "zh", .lcid = 0x0004 },
            .{ .name = "cs", .lcid = 0x0005 }, .{ .name = "da", .lcid = 0x0006 },
            .{ .name = "de", .lcid = 0x0007 }, .{ .name = "el", .lcid = 0x0008 },
            .{ .name = "en", .lcid = 0x0009 }, .{ .name = "es", .lcid = 0x000A },
            .{ .name = "fi", .lcid = 0x000B }, .{ .name = "fr", .lcid = 0x000C },
            .{ .name = "he", .lcid = 0x000D }, .{ .name = "hu", .lcid = 0x000E },
            .{ .name = "it", .lcid = 0x0010 }, .{ .name = "ja", .lcid = 0x0011 },
            .{ .name = "ko", .lcid = 0x0012 }, .{ .name = "nl", .lcid = 0x0013 },
            .{ .name = "nb", .lcid = 0x0014 }, .{ .name = "pl", .lcid = 0x0015 },
            .{ .name = "pt", .lcid = 0x0016 }, .{ .name = "ro", .lcid = 0x0018 },
            .{ .name = "ru", .lcid = 0x0019 }, .{ .name = "sv", .lcid = 0x001D },
            .{ .name = "th", .lcid = 0x001E }, .{ .name = "tr", .lcid = 0x001F },
            .{ .name = "vi", .lcid = 0x002A }, .{ .name = "hi", .lcid = 0x0039 },
        };
        for (neutral) |mapping| {
            if (std.ascii.eqlIgnoreCase(locale, mapping.name)) return mapping.lcid;
        }
    }
    return 0;
}

fn configuredLocaleName() LocaleName {
    if (std.c.getenv("ROSETTE_WINDOWS_LOCALE_NAME")) |configured| {
        if (parseLocaleName(std.mem.span(configured))) |parsed| return parsed;
    }
    inline for (.{ "LC_ALL", "LC_MESSAGES", "LANG" }) |variable| {
        if (std.c.getenv(variable)) |locale| {
            if (parseLocaleName(std.mem.span(locale))) |parsed| return parsed;
        }
    }
    // C/POSIX environments do not identify a user language/region. Keep the
    // runtime deterministic and return the conventional English (US) default.
    return parseLocaleName("en_US").?;
}

fn parseLocaleName(locale: []const u8) ?LocaleName {
    const end = std.mem.indexOfAny(u8, locale, ".@") orelse locale.len;
    const normalized = locale[0..end];
    if (normalized.len == 0 or std.mem.eql(u8, normalized, "C") or std.mem.eql(u8, normalized, "POSIX")) return null;

    var result = LocaleName{};
    var segment_start: usize = 0;
    var segment_index: usize = 0;
    var index: usize = 0;
    while (index <= normalized.len) : (index += 1) {
        if (index != normalized.len and normalized[index] != '_' and normalized[index] != '-') {
            const byte = normalized[index];
            if (!std.ascii.isAlphanumeric(byte)) return null;
            continue;
        }

        const segment = normalized[segment_start..index];
        if (segment.len == 0 or segment.len > 8 or result.len + segment.len > result.bytes.len) return null;
        if (segment_index != 0) {
            if (result.len == result.bytes.len) return null;
            result.bytes[result.len] = '-';
            result.len += 1;
        }
        for (segment, 0..) |character, character_index| {
            if (segment_index == 0) {
                result.bytes[result.len] = std.ascii.toLower(character);
            } else if (segment.len == 2 and std.ascii.isAlphabetic(segment[0]) and std.ascii.isAlphabetic(segment[1])) {
                result.bytes[result.len] = std.ascii.toUpper(character);
            } else if (segment_index == 1 and segment.len == 4 and std.ascii.isAlphabetic(segment[0])) {
                result.bytes[result.len] = if (character_index == 0) std.ascii.toUpper(character) else std.ascii.toLower(character);
            } else {
                result.bytes[result.len] = character;
            }
            // A malformed leading digit is not a valid language tag.
            if (segment_index == 0 and character_index == 0 and !std.ascii.isAlphabetic(character)) return null;
            result.len += 1;
        }
        segment_index += 1;
        segment_start = index + 1;
    }
    if (segment_index == 0 or result.len + 1 > 85) return null;
    return result;
}

const TestState = struct {
    regs: struct { rax: u64 = 0, rcx: u64 = 0, rdx: u64 = 0, rip: u64 = 0 } = .{},
    windows_last_error: u32 = 0,
    diagnose_abi: bool = false,
    bytes: [64]u8 = @splat(0),

    fn guestMemory(self: *@This(), address: u64, count: u64) ?[]u8 {
        if (address < 0x1000) return null;
        const offset = address - 0x1000;
        if (offset > self.bytes.len or count > self.bytes.len - offset) return null;
        return self.bytes[@intCast(offset)..][0..@intCast(count)];
    }

    fn write16(self: *@This(), address: u64, value: u16) void {
        const bytes = self.guestMemory(address, 2).?;
        const fixed: *[2]u8 = @ptrCast(bytes.ptr);
        std.mem.writeInt(u16, fixed, value, .little);
    }

    fn writeWide(self: *@This(), address: u64, text: []const u8) void {
        for (text, 0..) |byte, index| self.write16(address + @as(u64, @intCast(index * 2)), byte);
        self.write16(address + @as(u64, @intCast(text.len * 2)), 0);
    }
};

const TestApi = struct {
    const _log = struct {
        fn info(_: []const u8, _: anytype) void {}
    };

    fn _arg(state: anytype, index: usize, direct_return_rip: ?u64) u64 {
        _ = direct_return_rip;
        return switch (index) {
            0 => state.regs.rcx,
            1 => state.regs.rdx,
            else => 0,
        };
    }

    fn _guestStateField(state: anytype, comptime field: []const u8) @TypeOf(&@field(state.*, field)) {
        return &@field(state.*, field);
    }

    fn _finish(state: anytype, direct_return_rip: ?u64) void {
        state.regs.rip = direct_return_rip orelse 0;
    }

    fn _publishGuestPathWrites() void {}
};

test "locale name parsing normalizes POSIX and BCP-47 forms" {
    try std.testing.expectEqualStrings("en-US", parseLocaleName("en_US.UTF-8").?.slice());
    try std.testing.expectEqualStrings("fr-FR", parseLocaleName("FR-fr").?.slice());
    try std.testing.expectEqualStrings("zh-Hant-TW", parseLocaleName("ZH_hant_tw").?.slice());
    try std.testing.expect(parseLocaleName("C.UTF-8") == null);
    try std.testing.expect(parseLocaleName("1n_US") == null);
    try std.testing.expect(parseLocaleName("en__US") == null);
}

test "GetUserDefaultLocaleName writes guest UTF-16 and returns the count including NUL" {
    var state = TestState{};
    state.regs.rcx = 0x1000;
    state.regs.rdx = 6;
    const locale = parseLocaleName("en_US").?;
    try std.testing.expect(handleGetUserDefaultLocaleName(TestApi, &state, 0x2000, locale));
    try std.testing.expectEqual(@as(u64, 6), state.regs.rax);
    try std.testing.expectEqual(@as(u64, 0x2000), state.regs.rip);
    try std.testing.expectEqual(@as(u16, 'e'), std.mem.readInt(u16, state.bytes[0..2], .little));
    try std.testing.expectEqual(@as(u16, '-'), std.mem.readInt(u16, state.bytes[4..6], .little));
    try std.testing.expectEqual(@as(u16, 'S'), std.mem.readInt(u16, state.bytes[8..10], .little));
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, state.bytes[10..12], .little));
    try std.testing.expectEqual(@as(u32, 0), state.windows_last_error);
}

test "GetUserDefaultLocaleName rejects an insufficient guest buffer" {
    var state = TestState{};
    state.regs.rcx = 0x1000;
    state.regs.rdx = 5;
    try std.testing.expect(handleGetUserDefaultLocaleName(TestApi, &state, null, parseLocaleName("en_US").?));
    try std.testing.expectEqual(@as(u64, 0), state.regs.rax);
    try std.testing.expectEqual(error_insufficient_buffer, state.windows_last_error);
}

test "LocaleNameToLCID maps the host default and requires explicit neutral-name flag" {
    try std.testing.expectEqual(@as(u32, 0x0409), localeNameToLcid("en-US", 0));
    try std.testing.expectEqual(@as(u32, 0x0411), localeNameToLcid("ja-JP", 0));
    try std.testing.expectEqual(@as(u32, 0x007F), localeNameToLcid("", 0));
    try std.testing.expectEqual(@as(u32, 0), localeNameToLcid("en", 0));
    try std.testing.expectEqual(@as(u32, 0x0009), localeNameToLcid("en", locale_allow_neutral_names));
    try std.testing.expectEqual(@as(u32, 0), localeNameToLcid("zz-ZZ", 0));
}

test "LocaleNameToLCID reads a guest UTF-16 locale and updates the active ABI state" {
    var state = TestState{};
    state.writeWide(0x1000, "en-US");
    state.regs.rcx = 0x1000;
    try std.testing.expect(handle(TestApi, &state, "LocaleNameToLCID", 0x2000));
    try std.testing.expectEqual(@as(u64, 0x0409), state.regs.rax);
    try std.testing.expectEqual(@as(u32, 0), state.windows_last_error);
    try std.testing.expectEqual(@as(u64, 0x2000), state.regs.rip);
}
