//! PE64 adapters for the Kernel32 name-based NLS contracts.
//!
//! The locale facts and supported locale set live in the Kernel32 package;
//! this module validates guest pointers and translates the Microsoft x64 ABI.
const std = @import("std");

const error_invalid_parameter: u32 = 87;
const error_insufficient_buffer: u32 = 122;
const error_invalid_flags: u32 = 1004;
const error_noaccess: u32 = 998;
const error_not_found: u32 = 1168;
const max_locale_name_units: usize = 85;
const max_format_units: usize = 256;
const max_compare_units: usize = 1 << 20;

const GuestWide = struct {
    units: [max_locale_name_units]u16 = undefined,
    len: usize = 0,
    terminated: bool = false,

    fn slice(self: *const GuestWide) []const u16 {
        return self.units[0..self.len];
    }
};

const SystemTime = struct {
    year: u16,
    month: u16,
    day_of_week: u16,
    day: u16,
    hour: u16,
    minute: u16,
    second: u16,
    milliseconds: u16,
};

const Formatted = struct {
    units: [max_format_units]u16 = undefined,
    len: usize = 0,

    fn appendUnit(self: *Formatted, unit: u16) bool {
        if (self.len + 1 >= self.units.len) return false;
        self.units[self.len] = unit;
        self.len += 1;
        return true;
    }

    fn appendAscii(self: *Formatted, value: []const u8) bool {
        for (value) |byte| if (!self.appendUnit(byte)) return false;
        return true;
    }

    fn appendNumber(self: *Formatted, value: u32, minimum_digits: usize) bool {
        var digits: [10]u8 = undefined;
        var count: usize = 0;
        var rest = value;
        while (rest != 0 or count == 0) : (count += 1) {
            digits[count] = @intCast('0' + rest % 10);
            rest /= 10;
        }
        while (count < minimum_digits) : (count += 1) digits[count] = '0';
        var index = count;
        while (index > 0) {
            index -= 1;
            if (!self.appendUnit(digits[index])) return false;
        }
        return true;
    }
};

pub fn handle(comptime api: type, state: anytype, name: []const u8, direct_return_rip: ?u64) bool {
    const kernel32_nls = api._kernel32_nls;
    if (std.mem.eql(u8, name, "FileTimeToSystemTime")) {
        handleFileTimeToSystemTime(api, state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "SystemTimeToFileTime")) {
        handleSystemTimeToFileTime(api, state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "FileTimeToLocalFileTime")) {
        handleFileTimeToLocalFileTime(api, state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "IsValidLocaleName")) {
        const address = api._arg(state, 0, direct_return_rip);
        const locale = if (address == 0) null else readWideCString(state, address, max_locale_name_units);
        const valid = if (locale) |parsed|
            address != 0 and parsed.terminated and kernel32_nls.isValidLocaleName(parsed.slice())
        else
            false;
        setLastError(api, state, if (valid) 0 else if (address != 0 and locale == null) error_noaccess else error_invalid_parameter);
        state.regs.rax = @intFromBool(valid);
        api._finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "GetLocaleInfoEx")) {
        const locale_address = api._arg(state, 0, direct_return_rip);
        const locale = readOptionalLocale(state, locale_address) orelse {
            setLastError(api, state, if (locale_address == 0) 0 else error_noaccess);
            state.regs.rax = 0;
            api._finish(state, direct_return_rip);
            return true;
        };
        if (locale_address != 0 and !locale.terminated) {
            setLastError(api, state, error_invalid_parameter);
            state.regs.rax = 0;
            api._finish(state, direct_return_rip);
            return true;
        }
        const result = writeLocaleInfo(api, state, locale.slice(), @truncate(api._arg(state, 1, direct_return_rip)), api._arg(state, 2, direct_return_rip), @truncate(api._arg(state, 3, direct_return_rip)));
        state.regs.rax = result;
        api._finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "LCIDToLocaleName")) {
        const lcid: u32 = @truncate(api._arg(state, 0, direct_return_rip));
        const output = api._arg(state, 1, direct_return_rip);
        const capacity_signed: i32 = @bitCast(@as(u32, @truncate(api._arg(state, 2, direct_return_rip))));
        const flags: u32 = @truncate(api._arg(state, 3, direct_return_rip));
        if (capacity_signed < 0 or flags & ~@as(u32, 0x0800_0000) != 0) {
            setLastError(api, state, if (flags & ~@as(u32, 0x0800_0000) != 0) error_invalid_flags else error_invalid_parameter);
            state.regs.rax = 0;
        } else if (kernel32_nls.localeNameForLcid(lcid)) |locale_name| {
            state.regs.rax = writeWideResult(api, state, output, @intCast(capacity_signed), locale_name);
        } else {
            setLastError(api, state, error_invalid_parameter);
            state.regs.rax = 0;
        }
        api._finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "CompareStringEx")) {
        handleCompareStringEx(api, state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "EnumSystemLocalesEx")) {
        handleEnumSystemLocalesEx(api, state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "GetDateFormatEx")) {
        handleFormat(api, state, direct_return_rip, true);
        return true;
    }
    if (std.mem.eql(u8, name, "GetDateFormatW")) {
        handleLegacyFormat(api, state, direct_return_rip, true);
        return true;
    }
    if (std.mem.eql(u8, name, "GetTimeFormatEx")) {
        handleFormat(api, state, direct_return_rip, false);
        return true;
    }
    if (std.mem.eql(u8, name, "GetTimeFormatW")) {
        handleLegacyFormat(api, state, direct_return_rip, false);
        return true;
    }
    if (std.mem.eql(u8, name, "AppPolicyGetProcessTerminationMethod")) {
        const token = api._arg(state, 0, direct_return_rip);
        const output = api._arg(state, 1, direct_return_rip);
        if (token == 0 or output == 0 or state.guestMemory(output, 4) == null) {
            setLastError(api, state, error_invalid_parameter);
            state.regs.rax = error_invalid_parameter;
        } else {
            // Desktop processes have no packaged-process policy. Windows
            // reports ERROR_NOT_FOUND for this token rather than inventing a
            // UWP policy; the output remains untouched on failure.
            setLastError(api, state, error_not_found);
            state.regs.rax = error_not_found;
        }
        api._finish(state, direct_return_rip);
        return true;
    }
    return false;
}

fn handleCompareStringEx(comptime api: type, state: anytype, direct_return_rip: ?u64) void {
    const locale_address = api._arg(state, 0, direct_return_rip);
    const locale = readOptionalLocale(state, locale_address) orelse {
        setLastError(api, state, error_noaccess);
        state.regs.rax = 0;
        api._finish(state, direct_return_rip);
        return;
    };
    const nls = api._kernel32_nls;
    const flags: u32 = @truncate(api._arg(state, 1, direct_return_rip));
    const first_address = api._arg(state, 2, direct_return_rip);
    const first_count: i32 = @bitCast(@as(u32, @truncate(api._arg(state, 3, direct_return_rip))));
    const second_address = api._arg(state, 4, direct_return_rip);
    const second_count: i32 = @bitCast(@as(u32, @truncate(api._arg(state, 5, direct_return_rip))));
    if ((locale_address != 0 and !locale.terminated) or !nls.isValidLocaleName(locale.slice())) {
        setLastError(api, state, error_invalid_parameter);
        state.regs.rax = 0;
    } else if (flags & ~@as(u32, 0x11) != 0) {
        setLastError(api, state, error_invalid_flags);
        state.regs.rax = 0;
    } else if (api._arg(state, 6, direct_return_rip) != 0 or
        api._arg(state, 7, direct_return_rip) != 0 or api._arg(state, 8, direct_return_rip) != 0)
    {
        setLastError(api, state, error_invalid_parameter);
        state.regs.rax = 0;
    } else if (compareGuestStrings(state, first_address, first_count, second_address, second_count, flags & 0x11 != 0)) |result| {
        setLastError(api, state, 0);
        state.regs.rax = result;
    } else {
        setLastError(api, state, error_invalid_parameter);
        state.regs.rax = 0;
    }
    api._finish(state, direct_return_rip);
}

fn handleEnumSystemLocalesEx(comptime api: type, state: anytype, direct_return_rip: ?u64) void {
    const callback = api._arg(state, 0, direct_return_rip);
    const flags: u32 = @truncate(api._arg(state, 1, direct_return_rip));
    const lparam = api._arg(state, 2, direct_return_rip);
    const reserved = api._arg(state, 3, direct_return_rip);
    if (callback == 0 or reserved != 0) {
        setLastError(api, state, error_invalid_parameter);
        state.regs.rax = 0;
        api._finish(state, direct_return_rip);
        return;
    }
    if (flags & ~@as(u32, 0x37) != 0) {
        setLastError(api, state, error_invalid_flags);
        state.regs.rax = 0;
        api._finish(state, direct_return_rip);
        return;
    }
    // This environment exposes one installed Windows-specific locale. Locale
    // filter sets that do not include it succeed without invoking the callback.
    const include_en_us = flags == 0 or flags & 0x1 != 0 or flags & 0x20 != 0;
    if (include_en_us) {
        const locale_name = api._kernel32_nls.localeNameForLcid(api._kernel32_nls.default_lcid) orelse unreachable;
        const bytes = (locale_name.len + 1) * @sizeOf(u16);
        const address = state.guestAlloc(bytes, 2) orelse {
            setLastError(api, state, error_noaccess);
            state.regs.rax = 0;
            api._finish(state, direct_return_rip);
            return;
        };
        for (locale_name, 0..) |unit, index| state.write16(address + @as(u64, @intCast(index * 2)), unit);
        state.write16(address + @as(u64, @intCast(locale_name.len * 2)), 0);
        api._publishGuestPathWrites();
        if (!api._beginWindowsGuestCallback(state, callback, .{ address, 0x21, lparam, 0 }, 1, direct_return_rip)) {
            setLastError(api, state, error_invalid_parameter);
            state.regs.rax = 0;
            api._finish(state, direct_return_rip);
        }
        return;
    }
    setLastError(api, state, 0);
    state.regs.rax = 1;
    api._finish(state, direct_return_rip);
}

fn handleFormat(comptime api: type, state: anytype, direct_return_rip: ?u64, is_date: bool) void {
    const name_address = api._arg(state, 0, direct_return_rip);
    const locale = readOptionalLocale(state, name_address) orelse {
        setLastError(api, state, error_noaccess);
        state.regs.rax = 0;
        api._finish(state, direct_return_rip);
        return;
    };
    if ((name_address != 0 and !locale.terminated) or !api._kernel32_nls.isValidLocaleName(locale.slice())) {
        setLastError(api, state, error_invalid_parameter);
        state.regs.rax = 0;
        api._finish(state, direct_return_rip);
        return;
    }
    const flags: u32 = @truncate(api._arg(state, 1, direct_return_rip));
    const structure_address = api._arg(state, 2, direct_return_rip);
    const format_address = api._arg(state, 3, direct_return_rip);
    const output = api._arg(state, 4, direct_return_rip);
    const capacity_signed: i32 = @bitCast(@as(u32, @truncate(api._arg(state, 5, direct_return_rip))));
    const calendar = if (is_date) api._arg(state, 6, direct_return_rip) else 0;
    const allowed_flags: u32 = if (is_date) 0x7F else 0x0F;
    if (capacity_signed < 0 or flags & ~allowed_flags != 0 or calendar != 0) {
        setLastError(api, state, if (flags & ~allowed_flags != 0) error_invalid_flags else error_invalid_parameter);
        state.regs.rax = 0;
        api._finish(state, direct_return_rip);
        return;
    }
    const value = readSystemTime(api, state, structure_address) orelse {
        setLastError(api, state, if (structure_address == 0) error_noaccess else error_invalid_parameter);
        state.regs.rax = 0;
        api._finish(state, direct_return_rip);
        return;
    };
    const format = if (format_address != 0) readFormat(state, format_address) else defaultFormat(api, is_date, flags);
    if (format == null) {
        setLastError(api, state, error_noaccess);
        state.regs.rax = 0;
        api._finish(state, direct_return_rip);
        return;
    }
    var formatted = Formatted{};
    const ok = if (is_date) formatDate(&formatted, value, format.?) else formatTime(&formatted, value, format.?, flags);
    if (!ok) {
        setLastError(api, state, error_invalid_parameter);
        state.regs.rax = 0;
        api._finish(state, direct_return_rip);
        return;
    }
    state.regs.rax = writeWideResult(api, state, output, @intCast(capacity_signed), formatted.units[0..formatted.len]);
    api._finish(state, direct_return_rip);
}

fn handleLegacyFormat(comptime api: type, state: anytype, direct_return_rip: ?u64, is_date: bool) void {
    const locale: u32 = @truncate(api._arg(state, 0, direct_return_rip));
    const flags: u32 = @truncate(api._arg(state, 1, direct_return_rip));
    const structure_address = api._arg(state, 2, direct_return_rip);
    const format_address = api._arg(state, 3, direct_return_rip);
    const output = api._arg(state, 4, direct_return_rip);
    const capacity_signed: i32 = @bitCast(@as(u32, @truncate(api._arg(state, 5, direct_return_rip))));
    const allowed_flags: u32 = if (is_date) 0x7F else 0x0F;
    if (!api._kernel32_nls.isValidLocaleLcid(locale) or capacity_signed < 0 or flags & ~allowed_flags != 0) {
        setLastError(api, state, if (flags & ~allowed_flags != 0) error_invalid_flags else error_invalid_parameter);
        state.regs.rax = 0;
        api._finish(state, direct_return_rip);
        return;
    }
    const value = readSystemTime(api, state, structure_address) orelse {
        setLastError(api, state, if (structure_address == 0) error_noaccess else error_invalid_parameter);
        state.regs.rax = 0;
        api._finish(state, direct_return_rip);
        return;
    };
    const format = if (format_address != 0) readFormat(state, format_address) else defaultFormat(api, is_date, flags);
    if (format == null) {
        setLastError(api, state, if (format_address == 0) error_invalid_parameter else error_noaccess);
        state.regs.rax = 0;
        api._finish(state, direct_return_rip);
        return;
    }
    var formatted = Formatted{};
    const ok = if (is_date) formatDate(&formatted, value, format.?) else formatTime(&formatted, value, format.?, flags);
    if (!ok) {
        setLastError(api, state, error_invalid_parameter);
        state.regs.rax = 0;
        api._finish(state, direct_return_rip);
        return;
    }
    state.regs.rax = writeWideResult(api, state, output, @intCast(capacity_signed), formatted.units[0..formatted.len]);
    api._finish(state, direct_return_rip);
}

fn handleFileTimeToSystemTime(comptime api: type, state: anytype, direct_return_rip: ?u64) void {
    const file_time_address = api._arg(state, 0, direct_return_rip);
    const system_time_address = api._arg(state, 1, direct_return_rip);
    if (file_time_address == 0 or system_time_address == 0 or
        state.guestMemoryConst(file_time_address, 8) == null or state.guestMemory(system_time_address, 16) == null)
    {
        setLastError(api, state, error_noaccess);
        state.regs.rax = 0;
        api._finish(state, direct_return_rip);
        return;
    }

    const file_time_ticks = state.read64(file_time_address);
    const unix_ticks = @as(i128, @intCast(file_time_ticks)) - 116_444_736_000_000_000;
    const unix_seconds: i64 = @intCast(@divFloor(unix_ticks, 10_000_000));
    var value = systemTimeFromUnixSeconds(unix_seconds);
    value.milliseconds = @intCast(@mod(file_time_ticks, 10_000_000) / 10_000);
    state.write16(system_time_address, value.year);
    state.write16(system_time_address + 2, value.month);
    state.write16(system_time_address + 4, value.day_of_week);
    state.write16(system_time_address + 6, value.day);
    state.write16(system_time_address + 8, value.hour);
    state.write16(system_time_address + 10, value.minute);
    state.write16(system_time_address + 12, value.second);
    state.write16(system_time_address + 14, value.milliseconds);
    setLastError(api, state, 0);
    state.regs.rax = 1;
    api._finish(state, direct_return_rip);
}

fn handleSystemTimeToFileTime(comptime api: type, state: anytype, direct_return_rip: ?u64) void {
    const system_time_address = api._arg(state, 0, direct_return_rip);
    const file_time_address = api._arg(state, 1, direct_return_rip);
    if (system_time_address == 0 or file_time_address == 0 or
        state.guestMemoryConst(system_time_address, 16) == null or state.guestMemory(file_time_address, 8) == null)
    {
        setLastError(api, state, error_noaccess);
        state.regs.rax = 0;
        api._finish(state, direct_return_rip);
        return;
    }

    const value = api._kernel32_nls.SystemTime{
        .year = state.read16(system_time_address),
        .month = state.read16(system_time_address + 2),
        .day_of_week = state.read16(system_time_address + 4),
        .day = state.read16(system_time_address + 6),
        .hour = state.read16(system_time_address + 8),
        .minute = state.read16(system_time_address + 10),
        .second = state.read16(system_time_address + 12),
        .milliseconds = state.read16(system_time_address + 14),
    };
    if (api._kernel32_nls.systemTimeToFileTime(value)) |file_time| {
        state.write64(file_time_address, file_time);
        setLastError(api, state, 0);
        state.regs.rax = 1;
    } else {
        setLastError(api, state, error_invalid_parameter);
        state.regs.rax = 0;
    }
    api._finish(state, direct_return_rip);
}

fn handleFileTimeToLocalFileTime(comptime api: type, state: anytype, direct_return_rip: ?u64) void {
    const file_time_address = api._arg(state, 0, direct_return_rip);
    const local_file_time_address = api._arg(state, 1, direct_return_rip);
    if (file_time_address == 0 or local_file_time_address == 0 or
        state.guestMemoryConst(file_time_address, 8) == null or state.guestMemory(local_file_time_address, 8) == null)
    {
        setLastError(api, state, error_noaccess);
        state.regs.rax = 0;
        api._finish(state, direct_return_rip);
        return;
    }

    // The guest's current TIME_ZONE_INFORMATION has zero bias, so local time
    // is UTC. Read before writing to preserve the documented in-place case.
    const file_time = state.read64(file_time_address);
    const local_file_time = api._kernel32_nls.fileTimeToLocalFileTime(file_time, 0) orelse {
        setLastError(api, state, error_invalid_parameter);
        state.regs.rax = 0;
        api._finish(state, direct_return_rip);
        return;
    };
    state.write64(local_file_time_address, local_file_time);
    setLastError(api, state, 0);
    state.regs.rax = 1;
    api._finish(state, direct_return_rip);
}

fn readSystemTime(comptime api: type, state: anytype, address: u64) ?SystemTime {
    if (address == 0) {
        const file_time = @as(i128, @intCast(api._windowsGuestFileTime(state))) - 116_444_736_000_000_000;
        const seconds: i64 = @intCast(@divFloor(file_time, 10_000_000));
        return systemTimeFromUnixSeconds(seconds);
    }
    if (state.guestMemoryConst(address, 16) == null) return null;
    const result = SystemTime{
        .year = state.read16(address),
        .month = state.read16(address + 2),
        .day_of_week = state.read16(address + 4),
        .day = state.read16(address + 6),
        .hour = state.read16(address + 8),
        .minute = state.read16(address + 10),
        .second = state.read16(address + 12),
        .milliseconds = state.read16(address + 14),
    };
    if (result.year < 1601 or result.month == 0 or result.month > 12 or result.day == 0 or
        result.day > daysInMonth(result.year, result.month) or result.hour > 23 or result.minute > 59 or result.second > 59 or result.milliseconds > 999)
        return null;
    return result;
}

fn systemTimeFromUnixSeconds(seconds: i64) SystemTime {
    const days = @divFloor(seconds, 86_400);
    const seconds_in_day = @mod(seconds, 86_400);
    const shifted = days + 719_468;
    const era = @divFloor(shifted, 146_097);
    const doe = shifted - era * 146_097;
    const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36_524) - @divTrunc(doe, 146_096), 365);
    var year = yoe + era * 400;
    const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const mp = @divTrunc(5 * doy + 2, 153);
    const day = doy - @divTrunc(153 * mp + 2, 5) + 1;
    const month = mp + (if (mp < 10) @as(i64, 3) else -9);
    if (month <= 2) year += 1;
    const weekday = @mod(days + 4, 7);
    return .{
        .year = @intCast(year),
        .month = @intCast(month),
        .day_of_week = @intCast(weekday),
        .day = @intCast(day),
        .hour = @intCast(@divTrunc(seconds_in_day, 3600)),
        .minute = @intCast(@mod(@divTrunc(seconds_in_day, 60), 60)),
        .second = @intCast(@mod(seconds_in_day, 60)),
        .milliseconds = 0,
    };
}

fn daysInMonth(year: u16, month: u16) u16 {
    return switch (month) {
        4, 6, 9, 11 => 30,
        2 => if (year % 400 == 0 or (year % 4 == 0 and year % 100 != 0)) 29 else 28,
        else => 31,
    };
}

fn defaultFormat(comptime api: type, is_date: bool, flags: u32) ?[]const u16 {
    const nls = api._kernel32_nls;
    const kind: u32 = if (is_date)
        (if (flags & 0x2 != 0) 0x20 else if (flags & 0x8 != 0) 0x1006 else 0x1F)
    else
        0x1003;
    const value = nls.localeInfoValue(null, kind) orelse return null;
    return switch (value) {
        .text => |text| text,
        .number => null,
    };
}

fn formatDate(out: *Formatted, value: SystemTime, pattern: []const u16) bool {
    var index: usize = 0;
    while (index < pattern.len) {
        const unit = pattern[index];
        if (unit == '\'' or unit == '"') {
            index += 1;
            while (index < pattern.len and pattern[index] != unit) : (index += 1) if (!out.appendUnit(pattern[index])) return false;
            if (index < pattern.len) index += 1;
            continue;
        }
        if (unit != 'd' and unit != 'M' and unit != 'y') {
            if (!out.appendUnit(unit)) return false;
            index += 1;
            continue;
        }
        var end = index + 1;
        while (end < pattern.len and pattern[end] == unit) : (end += 1) {}
        const count = end - index;
        switch (unit) {
            'd' => if (count >= 3) {
                const name = if (value.day_of_week < 7) (if (count == 3) weekday_abbrev[value.day_of_week] else weekday_names[value.day_of_week]) else return false;
                if (!out.appendAscii(name)) return false;
            } else if (!out.appendNumber(value.day, if (count == 2) 2 else 1)) return false,
            'M' => if (count >= 3) {
                const name = if (value.month >= 1 and value.month <= 12) (if (count == 3) month_abbrev[value.month - 1] else month_names[value.month - 1]) else return false;
                if (!out.appendAscii(name)) return false;
            } else if (!out.appendNumber(value.month, if (count == 2) 2 else 1)) return false,
            'y' => if (count == 2) {
                if (!out.appendNumber(value.year % 100, 2)) return false;
            } else if (!out.appendNumber(value.year, if (count >= 4) 4 else 1)) return false,
            else => unreachable,
        }
        index = end;
    }
    return true;
}

fn formatTime(out: *Formatted, value: SystemTime, pattern: []const u16, flags: u32) bool {
    var index: usize = 0;
    while (index < pattern.len) {
        const unit = pattern[index];
        if (unit == '\'' or unit == '"') {
            index += 1;
            while (index < pattern.len and pattern[index] != unit) : (index += 1) if (!out.appendUnit(pattern[index])) return false;
            if (index < pattern.len) index += 1;
            continue;
        }
        if (unit != 'h' and unit != 'H' and unit != 'm' and unit != 's' and unit != 't') {
            if (!out.appendUnit(unit)) return false;
            index += 1;
            continue;
        }
        var end = index + 1;
        while (end < pattern.len and pattern[end] == unit) : (end += 1) {}
        const count = end - index;
        switch (unit) {
            'h' => {
                const hour = if (flags & 0x8 != 0) value.hour else if (value.hour % 12 == 0) 12 else value.hour % 12;
                if (!out.appendNumber(hour, if (count == 2) 2 else 1)) return false;
            },
            'H' => if (!out.appendNumber(value.hour, if (count == 2) 2 else 1)) return false,
            'm' => if (flags & 0x1 == 0 and !out.appendNumber(value.minute, if (count == 2) 2 else 1)) return false,
            's' => if (flags & 0x3 == 0 and !out.appendNumber(value.second, if (count == 2) 2 else 1)) return false,
            't' => if (flags & 0x4 == 0) {
                const marker = if (value.hour < 12) "AM" else "PM";
                if (!out.appendAscii(if (count == 1) marker[0..1] else marker)) return false;
            },
            else => unreachable,
        }
        index = end;
    }
    return true;
}

const month_names = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
const month_abbrev = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
const weekday_names = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
const weekday_abbrev = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };

fn readFormat(state: anytype, address: u64) ?[]const u16 {
    const parsed = readWideCString(state, address, max_format_units) orelse return null;
    if (!parsed.terminated) return null;
    return parsed.units[0..parsed.len];
}

fn readOptionalLocale(state: anytype, address: u64) ?GuestWide {
    if (address == 0) return .{ .terminated = true };
    return readWideCString(state, address, max_locale_name_units);
}

fn readWideCString(state: anytype, address: u64, maximum: usize) ?GuestWide {
    var value = GuestWide{};
    for (0..maximum) |index| {
        const at = address +| @as(u64, @intCast(index * 2));
        if (state.guestMemoryConst(at, 2) == null) return null;
        const unit = state.read16(at);
        if (unit == 0) {
            value.terminated = true;
            return value;
        }
        if (index >= value.units.len) return value;
        value.units[value.len] = unit;
        value.len += 1;
    }
    return value;
}

fn compareGuestStrings(state: anytype, first: u64, first_count: i32, second: u64, second_count: i32, ignore_case: bool) ?u32 {
    const first_len = guestStringLength(state, first, first_count) orelse return null;
    const second_len = guestStringLength(state, second, second_count) orelse return null;
    for (0..@min(first_len, second_len)) |index| {
        const a = state.read16(first +| @as(u64, @intCast(index * 2)));
        const b = state.read16(second +| @as(u64, @intCast(index * 2)));
        const lhs = if (ignore_case) apiCaseFold(state, a) else a;
        const rhs = if (ignore_case) apiCaseFold(state, b) else b;
        if (lhs < rhs) return 1;
        if (lhs > rhs) return 3;
    }
    if (first_len < second_len) return 1;
    if (first_len > second_len) return 3;
    return 2;
}

fn apiCaseFold(state: anytype, value: u16) u16 {
    _ = state;
    return @intCast(@import("dll_win32_kernel32_nls_runtime").mapCase(value, false));
}

fn guestStringLength(state: anytype, address: u64, count: i32) ?usize {
    if (address == 0 or count == 0 or count < -1) return null;
    if (count > 0) {
        const length: usize = @intCast(count);
        if (length > max_compare_units or state.guestMemoryConst(address, @as(u64, @intCast(length * 2))) == null) return null;
        return length;
    }
    for (0..max_compare_units) |index| {
        const at = address +| @as(u64, @intCast(index * 2));
        if (state.guestMemoryConst(at, 2) == null) return null;
        if (state.read16(at) == 0) return index;
    }
    return null;
}

fn writeLocaleInfo(comptime api: type, state: anytype, locale_name: ?[]const u16, locale_type: u32, output: u64, capacity: u32) u64 {
    const value = api._kernel32_nls.localeInfoValue(locale_name, locale_type) orelse {
        setLastError(api, state, error_invalid_flags);
        return 0;
    };
    if (capacity & 0x8000_0000 != 0) {
        setLastError(api, state, error_invalid_parameter);
        return 0;
    }
    if (capacity == 0) {
        setLastError(api, state, 0);
        return switch (value) {
            .text => |text| @intCast(text.len + 1),
            .number => 2,
        };
    }
    if (output == 0) {
        setLastError(api, state, error_invalid_parameter);
        return 0;
    }
    switch (value) {
        .text => |text| return writeWideResult(api, state, output, capacity, text),
        .number => |number| {
            if (capacity < 2) {
                setLastError(api, state, error_insufficient_buffer);
                return 0;
            }
            if (state.guestMemory(output, 4) == null) {
                setLastError(api, state, error_noaccess);
                return 0;
            }
            state.write32(output, number);
            api._publishGuestPathWrites();
            setLastError(api, state, 0);
            return 2;
        },
    }
}

fn writeWideResult(comptime api: type, state: anytype, output: u64, capacity: u32, text: []const u16) u64 {
    const needed: u64 = @intCast(text.len + 1);
    if (capacity == 0) {
        setLastError(api, state, 0);
        return needed;
    }
    if (output == 0) {
        setLastError(api, state, error_invalid_parameter);
        return 0;
    }
    if (capacity < needed) {
        setLastError(api, state, error_insufficient_buffer);
        return 0;
    }
    const byte_count = needed * 2;
    if (state.guestMemory(output, byte_count) == null) {
        setLastError(api, state, error_noaccess);
        return 0;
    }
    for (text, 0..) |unit, index| state.write16(output + @as(u64, @intCast(index * 2)), unit);
    state.write16(output + @as(u64, @intCast(text.len * 2)), 0);
    api._publishGuestPathWrites();
    setLastError(api, state, 0);
    return needed;
}

fn setLastError(comptime api: type, state: anytype, error_code: u32) void {
    api._guestStateField(state, "windows_last_error").* = error_code;
}
