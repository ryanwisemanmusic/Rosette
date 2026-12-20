//! Kernel32 NLS exports whose behavior is shared across PE32 callers.
//!
//! Guest callback execution remains in the PE32 runtime. This module owns the
//! Kernel32-specific locale enumeration contract and the locale data Rosette
//! currently exposes.

const std = @import("std");

pub const Locale = struct {
    lcid: u32,
    callback_name: []const u16,
};

pub const EnumerateError = error{
    InvalidFlags,
    InvalidCallback,
    CallbackFailed,
};

const lcid_installed: u32 = 0x1;
const lcid_supported: u32 = 0x2;
const lcid_alternate_sorts: u32 = 0x4;

pub const default_lcid: u32 = 0x0409;
/// ANSI code page exposed by the current en-US guest locale.
pub const ansi_code_page: u32 = 1252;
/// OEM code page exposed by the current en-US guest locale.
pub const oem_code_page: u32 = 437;

pub const CodePageInfo = struct {
    max_char_size: u32,
    default_char: [2]u8 = .{ '?', 0 },
    lead_byte: [12]u8 = @splat(0),
};

/// SYSTEMTIME fields used by the Win32 FILETIME conversion APIs. The weekday
/// is carried for ABI clarity but is deliberately ignored when converting to
/// FILETIME, as the Windows API does.
pub const SystemTime = struct {
    year: u16,
    month: u16,
    day_of_week: u16,
    day: u16,
    hour: u16,
    minute: u16,
    second: u16,
    milliseconds: u16,
};

const ticks_per_second: i128 = 10_000_000;
const ticks_per_millisecond: i128 = 10_000;
const seconds_per_day: i128 = 86_400;
const unix_to_filetime_days: i128 = 134_774;

/// Convert a valid Gregorian SYSTEMTIME into 100-nanosecond Windows FILETIME
/// ticks. Returns null for invalid calendar fields or dates outside FILETIME's
/// unsigned 64-bit range.
pub fn systemTimeToFileTime(value: SystemTime) ?u64 {
    if (value.year < 1601 or value.month == 0 or value.month > 12 or value.day == 0 or
        value.day > daysInMonth(value.year, value.month) or value.hour > 23 or
        value.minute > 59 or value.second > 59 or value.milliseconds > 999)
    {
        return null;
    }

    const unix_days = daysFromCivil(value.year, value.month, value.day);
    const days_since_filetime_epoch = unix_days + unix_to_filetime_days;
    const seconds = days_since_filetime_epoch * seconds_per_day +
        @as(i128, value.hour) * 3600 + @as(i128, value.minute) * 60 + value.second;
    const ticks = seconds * ticks_per_second + @as(i128, value.milliseconds) * ticks_per_millisecond;
    if (ticks < 0 or ticks > std.math.maxInt(u64)) return null;
    return @intCast(ticks);
}

/// Rosette currently exposes a UTC guest time zone (zero bias), so converting
/// UTC FILETIME to local FILETIME is an identity operation. Keep bias handling
/// explicit so a future guest time-zone provider can use the same checked
/// arithmetic without changing the ABI adapter.
pub fn fileTimeToLocalFileTime(file_time: u64, bias_minutes: i32) ?u64 {
    const local_ticks = @as(i128, file_time) - @as(i128, bias_minutes) * 60 * ticks_per_second;
    if (local_ticks < 0 or local_ticks > std.math.maxInt(u64)) return null;
    return @intCast(local_ticks);
}

fn daysInMonth(year: u16, month: u16) u16 {
    return switch (month) {
        4, 6, 9, 11 => 30,
        2 => if (year % 400 == 0 or (year % 4 == 0 and year % 100 != 0)) 29 else 28,
        else => 31,
    };
}

/// Days since 1970-01-01 using the proleptic Gregorian calendar.
fn daysFromCivil(year_value: u16, month_value: u16, day_value: u16) i128 {
    var year: i128 = year_value;
    const month: i128 = month_value;
    const day: i128 = day_value;
    if (month <= 2) year -= 1;
    const era = @divFloor(year, 400);
    const year_of_era = year - era * 400;
    const shifted_month = month + (if (month > 2) @as(i128, -3) else 9);
    const day_of_year = @divFloor(153 * shifted_month + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) -
        @divFloor(year_of_era, 100) + day_of_year;
    return era * 146_097 + day_of_era - 719_468;
}

/// Code pages for which the guest's ANSI/OEM conversion routines have an
/// explicit implementation. IsValidCodePage reports this installed profile;
/// it does not claim that every Windows code page is present on the host.
pub fn isValidCodePage(code_page: u32) bool {
    return switch (code_page) {
        1250, ansi_code_page, oem_code_page, 65001 => true,
        else => false,
    };
}

/// Return the CPINFO payload for supported code pages. CP_ACP (0) is an
/// accepted alias for GetCPInfo, and resolves to the configured ANSI page.
pub fn codePageInfo(code_page: u32) ?CodePageInfo {
    return switch (if (code_page == 0) ansi_code_page else code_page) {
        1250, ansi_code_page, oem_code_page => .{ .max_char_size = 1 },
        65001 => .{ .max_char_size = 4 },
        else => null,
    };
}

/// CTYPE1 classification for the ANSI/OEM locale data currently exposed to
/// guests. ASCII and Latin-1 are classified directly; other BMP characters
/// are marked defined without claiming locale-specific case or digit classes.
pub fn ctype1Flags(codepoint: u16) u16 {
    const c1_upper: u16 = 0x0001;
    const c1_lower: u16 = 0x0002;
    const c1_digit: u16 = 0x0004;
    const c1_space: u16 = 0x0008;
    const c1_punct: u16 = 0x0010;
    const c1_control: u16 = 0x0020;
    const c1_blank: u16 = 0x0040;
    const c1_hex: u16 = 0x0080;
    const c1_alpha: u16 = 0x0100;
    const c1_defined: u16 = 0x0200;

    var flags: u16 = c1_defined;
    if (codepoint <= 0x7F) {
        const byte: u8 = @intCast(codepoint);
        if (std.ascii.isUpper(byte)) flags |= c1_upper | c1_alpha;
        if (std.ascii.isLower(byte)) flags |= c1_lower | c1_alpha;
        if (std.ascii.isDigit(byte)) flags |= c1_digit;
        if (std.ascii.isHex(byte)) flags |= c1_hex;
        if (std.ascii.isWhitespace(byte)) flags |= c1_space;
        if (byte == ' ' or byte == '\t') flags |= c1_blank;
        if (byte < 0x20 or byte == 0x7F) flags |= c1_control;
        if (byte >= 0x21 and byte <= 0x7E and
            !std.ascii.isAlphanumeric(byte) and !std.ascii.isWhitespace(byte))
        {
            flags |= c1_punct;
        }
    } else if (codepoint <= 0xFF) {
        if ((codepoint >= 0x00C0 and codepoint <= 0x00D6) or (codepoint >= 0x00D8 and codepoint <= 0x00DE)) {
            flags |= c1_upper | c1_alpha;
        } else if ((codepoint >= 0x00DF and codepoint <= 0x00F6) or (codepoint >= 0x00F8 and codepoint <= 0x00FF)) {
            flags |= c1_lower | c1_alpha;
        }
    }
    return flags;
}

const en_us_name = [_]u16{ '0', '4', '0', '9', 0 };
const exposed_locales = [_]Locale{
    .{ .lcid = default_lcid, .callback_name = &en_us_name },
};

pub const LocaleInfoValue = union(enum) {
    text: []const u16,
    number: u32,
};

fn wideAscii(comptime value: []const u8) [value.len]u16 {
    var result: [value.len]u16 = undefined;
    for (value, 0..) |byte, index| result[index] = byte;
    return result;
}

const locale_name_en_us = wideAscii("en-US");
const locale_name_en = wideAscii("en");
const locale_iso_region = wideAscii("US");
const locale_abbrev_language = wideAscii("ENU");
const locale_abbrev_region = wideAscii("USA");
const locale_english = wideAscii("English");
const locale_english_region = wideAscii("English (United States)");
const locale_region = wideAscii("United States");
const locale_lcid_hex = wideAscii("0409");
const locale_ansi_codepage = wideAscii("1252");
const locale_oem_codepage = wideAscii("437");
const locale_decimal = wideAscii(".");
const locale_thousands = wideAscii(",");
const locale_grouping = wideAscii("3;0");
const locale_currency = wideAscii("$");
const locale_intl_currency = wideAscii("USD");
const locale_currency_decimal = wideAscii(".");
const locale_currency_thousands = wideAscii(",");
const locale_currency_grouping = wideAscii("3;0");
const locale_date_separator = wideAscii("/");
const locale_time_separator = wideAscii(":");
const locale_short_date = wideAscii("M/d/yyyy");
const locale_long_date = wideAscii("dddd, MMMM d, yyyy");
const locale_year_month = wideAscii("MMMM yyyy");
const locale_time_format = wideAscii("h:mm:ss tt");
const locale_am_designator = wideAscii("AM");
const locale_pm_designator = wideAscii("PM");
const locale_positive_sign = wideAscii("+");
const locale_negative_sign = wideAscii("-");

const locale_monday = wideAscii("Monday");
const locale_tuesday = wideAscii("Tuesday");
const locale_wednesday = wideAscii("Wednesday");
const locale_thursday = wideAscii("Thursday");
const locale_friday = wideAscii("Friday");
const locale_saturday = wideAscii("Saturday");
const locale_sunday = wideAscii("Sunday");
const locale_abbrev_monday = wideAscii("Mon");
const locale_abbrev_tuesday = wideAscii("Tue");
const locale_abbrev_wednesday = wideAscii("Wed");
const locale_abbrev_thursday = wideAscii("Thu");
const locale_abbrev_friday = wideAscii("Fri");
const locale_abbrev_saturday = wideAscii("Sat");
const locale_abbrev_sunday = wideAscii("Sun");

const locale_january = wideAscii("January");
const locale_february = wideAscii("February");
const locale_march = wideAscii("March");
const locale_april = wideAscii("April");
const locale_may = wideAscii("May");
const locale_june = wideAscii("June");
const locale_july = wideAscii("July");
const locale_august = wideAscii("August");
const locale_september = wideAscii("September");
const locale_october = wideAscii("October");
const locale_november = wideAscii("November");
const locale_december = wideAscii("December");
const locale_abbrev_january = wideAscii("Jan");
const locale_abbrev_february = wideAscii("Feb");
const locale_abbrev_march = wideAscii("Mar");
const locale_abbrev_april = wideAscii("Apr");
const locale_abbrev_may = wideAscii("May");
const locale_abbrev_june = wideAscii("Jun");
const locale_abbrev_july = wideAscii("Jul");
const locale_abbrev_august = wideAscii("Aug");
const locale_abbrev_september = wideAscii("Sep");
const locale_abbrev_october = wideAscii("Oct");
const locale_abbrev_november = wideAscii("Nov");
const locale_abbrev_december = wideAscii("Dec");

/// Return the PE32 environment's configured user locale.
pub fn userDefaultLcid() u32 {
    return default_lcid;
}

/// Resolve the LCIDs exposed by the PE32 environment to the locale data used
/// by Kernel32's identifier-based NLS exports.
pub fn localeNameForLcid(lcid: u32) ?[]const u16 {
    return switch (lcid) {
        default_lcid, 0x0400, 0x0800 => &locale_name_en_us,
        else => null,
    };
}

/// Check an LCID against the locale data exposed to PE32 applications.
/// LOCALE_USER_DEFAULT and LOCALE_SYSTEM_DEFAULT resolve to the configured
/// en-US profile; zero and unknown identifiers are not valid locales.
pub fn isValidLocale(lcid: u32, flags: u32) bool {
    if (flags != lcid_installed and flags != lcid_supported) return false;
    return lcid == default_lcid or lcid == 0x0400 or lcid == 0x0800;
}

pub fn isValidLocaleLcid(lcid: u32) bool {
    return lcid == default_lcid or lcid == 0x0400 or lcid == 0x0800 or lcid == 0x007F;
}

pub fn caseMapMode(flags: u32) ?bool {
    const case_flags = flags & 0x300;
    if (case_flags != 0x100 and case_flags != 0x200) return null;
    const allowed_flags: u32 = 0x0000_0300 | 0x0100_0000;
    if (flags & ~allowed_flags != 0) return null;
    return case_flags == 0x200;
}

pub fn mapCase(codepoint: u21, uppercase: bool) u21 {
    if (uppercase) {
        if (codepoint >= 'a' and codepoint <= 'z') return codepoint - 0x20;
        if ((codepoint >= 0x00E0 and codepoint <= 0x00F6) or (codepoint >= 0x00F8 and codepoint <= 0x00FE)) return codepoint - 0x20;
        if (codepoint == 0x00FF) return 0x0178;
    } else {
        if (codepoint >= 'A' and codepoint <= 'Z') return codepoint + 0x20;
        if ((codepoint >= 0x00C0 and codepoint <= 0x00D6) or (codepoint >= 0x00D8 and codepoint <= 0x00DE)) return codepoint + 0x20;
        if (codepoint == 0x0178) return 0x00FF;
    }
    return codepoint;
}

fn equalsAsciiIgnoreCase(locale_name: []const u16, expected: []const u8) bool {
    if (locale_name.len != expected.len) return false;
    for (locale_name, expected) |unit, byte| {
        if (unit > 0x7F or std.ascii.toLower(@intCast(unit)) != std.ascii.toLower(byte)) return false;
    }
    return true;
}

/// Check locale names against the locale set exposed by this Kernel32
/// implementation. A null name is LOCALE_NAME_USER_DEFAULT; the empty name
/// is LOCALE_NAME_INVARIANT, and `!` is LOCALE_NAME_SYSTEM_DEFAULT.
pub fn isValidLocaleName(locale_name: ?[]const u16) bool {
    const name = locale_name orelse return true;
    if (name.len == 0) return true;
    return equalsAsciiIgnoreCase(name, "en-US") or equalsAsciiIgnoreCase(name, "!");
}

/// Map the PE32 locale names currently provided by Kernel32 to LCIDs.
/// LOCALE_ALLOW_NEUTRAL_NAMES (0x08000000) enables the language-only `en` tag.
pub fn localeNameToLcid(locale_name: ?[]const u16, flags: u32) ?u32 {
    const allow_neutral = flags & 0x0800_0000 != 0;
    if (flags & ~@as(u32, 0x0800_0000) != 0) return null;
    const name = locale_name orelse return default_lcid;
    if (name.len == 0) return 0x007F; // LOCALE_INVARIANT
    if (equalsAsciiIgnoreCase(name, "!") or equalsAsciiIgnoreCase(name, "en-US")) return default_lcid;
    if (allow_neutral and equalsAsciiIgnoreCase(name, "en")) return 0x0009;
    return null;
}

/// Return the en-US locale data exposed by GetLocaleInfoEx. Unsupported
/// locale types remain explicit failures instead of receiving guessed data.
pub fn localeInfoValue(locale_name: ?[]const u16, locale_type: u32) ?LocaleInfoValue {
    if (!isValidLocaleName(locale_name)) return null;
    const allowed_type_bits: u32 = 0xE000_FFFF; // NOUSEROVERRIDE, USE_CP_ACP, RETURN_NUMBER, type
    if (locale_type & ~allowed_type_bits != 0) return null;
    const info_type = locale_type & 0xFFFF;
    if (locale_type & 0x2000_0000 != 0) {
        return switch (info_type) {
            0x0019, 0x001A => .{ .number = 2 }, // Currency and international currency digits.
            0x0052, 0x0053 => .{ .number = 2 }, // Sign precedes the currency symbol.
            0x0054, 0x0055 => .{ .number = 1 }, // Currency symbol precedes the value.
            0x0056, 0x0057 => .{ .number = 0 }, // No space between symbol and value.
            0x1009 => .{ .number = 1 }, // LOCALE_ICALENDARTYPE: Gregorian (localized).
            0x1004 => .{ .number = 1252 }, // LOCALE_IDEFAULTANSICODEPAGE
            else => null,
        };
    }
    return switch (info_type) {
        0x0001, 0x0009 => .{ .text = &locale_lcid_hex }, // ILANGUAGE / IDEFAULTLANGUAGE
        0x0002 => .{ .text = &locale_english_region }, // SLANGUAGE
        0x0003 => .{ .text = &locale_abbrev_language }, // SABBREVLANGNAME
        0x0006 => .{ .text = &locale_region }, // SCOUNTRY
        0x0007 => .{ .text = &locale_abbrev_region }, // SABBREVCTRYNAME
        0x000B => .{ .text = &locale_oem_codepage }, // IDEFAULTCODEPAGE
        0x000E => .{ .text = &locale_decimal }, // SDECIMAL
        0x000F => .{ .text = &locale_thousands }, // STHOUSAND
        0x0010 => .{ .text = &locale_grouping }, // SGROUPING
        0x0014 => .{ .text = &locale_currency }, // SCURRENCY
        0x0015 => .{ .text = &locale_intl_currency }, // SINTLSYMBOL
        0x0016 => .{ .text = &locale_currency_decimal }, // SMONDECIMALSEP
        0x0017 => .{ .text = &locale_currency_thousands }, // SMONTHOUSANDSEP
        0x0018 => .{ .text = &locale_currency_grouping }, // SMONGROUPING
        0x001D => .{ .text = &locale_date_separator }, // SDATE
        0x001E => .{ .text = &locale_time_separator }, // STIME
        0x001F => .{ .text = &locale_short_date }, // SSHORTDATE
        0x0020 => .{ .text = &locale_long_date }, // SLONGDATE
        0x1006 => .{ .text = &locale_year_month }, // SYEARMONTH
        0x002A => .{ .text = &locale_monday },
        0x002B => .{ .text = &locale_tuesday },
        0x002C => .{ .text = &locale_wednesday },
        0x002D => .{ .text = &locale_thursday },
        0x002E => .{ .text = &locale_friday },
        0x002F => .{ .text = &locale_saturday },
        0x0030 => .{ .text = &locale_sunday },
        0x0031 => .{ .text = &locale_abbrev_monday },
        0x0032 => .{ .text = &locale_abbrev_tuesday },
        0x0033 => .{ .text = &locale_abbrev_wednesday },
        0x0034 => .{ .text = &locale_abbrev_thursday },
        0x0035 => .{ .text = &locale_abbrev_friday },
        0x0036 => .{ .text = &locale_abbrev_saturday },
        0x0037 => .{ .text = &locale_abbrev_sunday },
        0x0038 => .{ .text = &locale_january },
        0x0039 => .{ .text = &locale_february },
        0x003A => .{ .text = &locale_march },
        0x003B => .{ .text = &locale_april },
        0x003C => .{ .text = &locale_may },
        0x003D => .{ .text = &locale_june },
        0x003E => .{ .text = &locale_july },
        0x003F => .{ .text = &locale_august },
        0x0040 => .{ .text = &locale_september },
        0x0041 => .{ .text = &locale_october },
        0x0042 => .{ .text = &locale_november },
        0x0043 => .{ .text = &locale_december },
        0x0044 => .{ .text = &locale_abbrev_january },
        0x0045 => .{ .text = &locale_abbrev_february },
        0x0046 => .{ .text = &locale_abbrev_march },
        0x0047 => .{ .text = &locale_abbrev_april },
        0x0048 => .{ .text = &locale_abbrev_may },
        0x0049 => .{ .text = &locale_abbrev_june },
        0x004A => .{ .text = &locale_abbrev_july },
        0x004B => .{ .text = &locale_abbrev_august },
        0x004C => .{ .text = &locale_abbrev_september },
        0x004D => .{ .text = &locale_abbrev_october },
        0x004E => .{ .text = &locale_abbrev_november },
        0x004F => .{ .text = &locale_abbrev_december },
        0x0050 => .{ .text = &locale_positive_sign }, // SPOSITIVESIGN
        0x0051 => .{ .text = &locale_negative_sign }, // SNEGATIVESIGN
        0x0028 => .{ .text = &locale_am_designator }, // S1159 / SAM
        0x0029 => .{ .text = &locale_pm_designator }, // S2359 / SPM
        0x0059 => .{ .text = &locale_name_en }, // SISO639LANGNAME
        0x005A => .{ .text = &locale_iso_region }, // SISO3166CTRYNAME
        0x005C => .{ .text = &locale_name_en_us }, // SNAME
        0x1001 => .{ .text = &locale_english }, // SENGLANGUAGE
        0x1002 => .{ .text = &locale_region }, // SENGCOUNTRY
        0x1004 => .{ .text = &locale_ansi_codepage }, // IDEFAULTANSICODEPAGE
        0x1003 => .{ .text = &locale_time_format }, // STIMEFORMAT
        else => null,
    };
}

/// Enumerate the guest-visible system locale set through the supplied
/// EnumLocalesProcW bridge. Rosette currently exposes the same en-US locale
/// reported by its other PE32 NLS APIs.
pub fn enumSystemLocalesW(
    context: anytype,
    callback_procedure: u32,
    flags: u32,
    invoke_callback: anytype,
) EnumerateError!void {
    const selector = flags & (lcid_installed | lcid_supported);
    if (flags & ~(lcid_installed | lcid_supported | lcid_alternate_sorts) != 0 or selector == (lcid_installed | lcid_supported)) {
        return error.InvalidFlags;
    }
    if (callback_procedure == 0) return error.InvalidCallback;

    // No alternate-sort locales are currently present in the guest locale
    // set, so the alternate-sorts-only query succeeds with no callback.
    if (selector == 0 and flags & lcid_alternate_sorts != 0) return;

    for (exposed_locales) |locale| {
        if (!try invoke_callback(context, callback_procedure, locale)) break;
    }
}
