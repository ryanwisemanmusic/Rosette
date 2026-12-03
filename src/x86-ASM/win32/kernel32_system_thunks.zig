//! Stable, guest-only Kernel32 machine and FILETIME services for PE32.
//!
//! Time conversion uses UTC consistently with the runner's existing timezone
//! contract. System information describes Rosette's one logical guest CPU,
//! never the host processor topology.
const std = @import("std");
const Executor = @import("../instruction_operations.zig").Executor;
const abi = @import("../abi_handshake.zig");

const filetime_ticks_per_second: u64 = 10_000_000;
const filetime_unix_epoch_seconds: i64 = 11_644_473_600;
const error_invalid_parameter: u32 = 87;
const error_noaccess: u32 = 998;
const current_process_pseudo_handle: u32 = std.math.maxInt(u32);

const Calendar = struct { year: i64, month: u32, day: u32 };

fn guestRange(ex: *Executor, address: u32, length: usize) ?[]u8 {
    if (address < ex.mem.base) return null;
    const offset: usize = @intCast(address - ex.mem.base);
    if (offset > ex.mem.data.len or length > ex.mem.data.len - offset) return null;
    return ex.mem.data[offset .. offset + length];
}

fn daysFromCivil(year_input: i64, month: u32, day: u32) i64 {
    var year = year_input;
    if (month <= 2) year -= 1;
    const era = @divFloor(year, 400);
    const year_of_era: u32 = @intCast(year - era * 400);
    const adjusted_month = if (month > 2) month - 3 else month + 9;
    const day_of_year = (153 * adjusted_month + 2) / 5 + day - 1;
    const day_of_era = year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year;
    return era * 146097 + @as(i64, day_of_era) - 719468;
}

fn civilFromDays(days_since_unix: i64) Calendar {
    const z = days_since_unix + 719468;
    const era = @divFloor(z, 146097);
    const day_of_era: u32 = @intCast(z - era * 146097);
    const year_of_era: u32 = @intCast((day_of_era - day_of_era / 1460 + day_of_era / 36524 - day_of_era / 146096) / 365);
    var year = @as(i64, year_of_era) + era * 400;
    const day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    const month_prime = (5 * day_of_year + 2) / 153;
    const day = day_of_year - (153 * month_prime + 2) / 5 + 1;
    const month = if (month_prime < 10) month_prime + 3 else month_prime - 9;
    if (month <= 2) year += 1;
    return .{ .year = year, .month = month, .day = day };
}

fn readFileTime(ex: *Executor, address: u32) ?u64 {
    if (guestRange(ex, address, 8) == null) return null;
    return @as(u64, ex.mem.read32(address)) | (@as(u64, ex.mem.read32(address + 4)) << 32);
}

fn writeFileTime(ex: *Executor, address: u32, ticks: u64) bool {
    if (guestRange(ex, address, 8) == null) return false;
    ex.mem.write32(address, @truncate(ticks));
    ex.mem.write32(address + 4, @truncate(ticks >> 32));
    return true;
}

fn fileTimeForUnix(unix_seconds: i64, extra_100ns: u64) ?u64 {
    const since_1601 = std.math.add(i64, unix_seconds, filetime_unix_epoch_seconds) catch return null;
    if (since_1601 < 0) return null;
    const seconds: u64 = @intCast(since_1601);
    return std.math.add(u64, seconds * filetime_ticks_per_second, extra_100ns) catch null;
}

fn unixPartsFromFileTime(ticks: u64) ?struct { seconds: i64, subsecond_ticks: u64 } {
    const seconds_since_1601: i64 = @intCast(ticks / filetime_ticks_per_second);
    const unix_seconds = seconds_since_1601 - filetime_unix_epoch_seconds;
    return .{ .seconds = unix_seconds, .subsecond_ticks = ticks % filetime_ticks_per_second };
}

fn fileTimeToSystemTime(ex: *Executor) void {
    const frame = abi.CallFrame.raw(ex, 2);
    const value = readFileTime(ex, frame.arg(0)) orelse {
        ex.win32_last_error = error_noaccess;
        frame.finish(0);
        return;
    };
    const output = frame.arg(1);
    if (guestRange(ex, output, 16) == null) {
        ex.win32_last_error = error_noaccess;
        frame.finish(0);
        return;
    }
    const parts = unixPartsFromFileTime(value).?;
    const day = @divFloor(parts.seconds, 86_400);
    const seconds_of_day = @mod(parts.seconds, 86_400);
    const civil = civilFromDays(day);
    if (civil.year < 1601 or civil.year > 9999) {
        ex.win32_last_error = error_invalid_parameter;
        frame.finish(0);
        return;
    }
    ex.mem.write16(output, @intCast(civil.year));
    ex.mem.write16(output + 2, @intCast(civil.month));
    ex.mem.write16(output + 4, @intCast(@mod(day + 4, 7)));
    ex.mem.write16(output + 6, @intCast(civil.day));
    ex.mem.write16(output + 8, @intCast(@divTrunc(seconds_of_day, 3600)));
    ex.mem.write16(output + 10, @intCast(@mod(@divTrunc(seconds_of_day, 60), 60)));
    ex.mem.write16(output + 12, @intCast(@mod(seconds_of_day, 60)));
    ex.mem.write16(output + 14, @intCast(@divTrunc(parts.subsecond_ticks, 10_000)));
    ex.win32_last_error = 0;
    frame.finish(1);
}

fn dosDateTimeToFileTime(ex: *Executor) void {
    const frame = abi.CallFrame.raw(ex, 3);
    const date = frame.arg(0);
    const time = frame.arg(1);
    const output = frame.arg(2);
    const year: i64 = 1980 + @as(i64, @intCast((date >> 9) & 0x7F));
    const month = (date >> 5) & 0x0F;
    const day = date & 0x1F;
    const hour = (time >> 11) & 0x1F;
    const minute = (time >> 5) & 0x3F;
    const second = (time & 0x1F) * 2;
    if (month == 0 or month > 12 or day == 0 or day > 31 or hour > 23 or minute > 59 or second > 59 or
        guestRange(ex, output, 8) == null)
    {
        ex.win32_last_error = if (guestRange(ex, output, 8) == null) error_noaccess else error_invalid_parameter;
        frame.finish(0);
        return;
    }
    const days = daysFromCivil(year, month, day);
    const unix_seconds = days * 86_400 + @as(i64, hour) * 3600 + @as(i64, minute) * 60 + second;
    const ticks = fileTimeForUnix(unix_seconds, 0) orelse {
        ex.win32_last_error = error_invalid_parameter;
        frame.finish(0);
        return;
    };
    _ = writeFileTime(ex, output, ticks);
    ex.win32_last_error = 0;
    frame.finish(1);
}

fn fileTimeToDosDateTime(ex: *Executor) void {
    const frame = abi.CallFrame.raw(ex, 3);
    const value = readFileTime(ex, frame.arg(0)) orelse {
        ex.win32_last_error = error_noaccess;
        frame.finish(0);
        return;
    };
    const date_out = frame.arg(1);
    const time_out = frame.arg(2);
    if (guestRange(ex, date_out, 2) == null or guestRange(ex, time_out, 2) == null) {
        ex.win32_last_error = error_noaccess;
        frame.finish(0);
        return;
    }
    const parts = unixPartsFromFileTime(value).?;
    const day = @divFloor(parts.seconds, 86_400);
    const seconds_of_day = @mod(parts.seconds, 86_400);
    const civil = civilFromDays(day);
    if (civil.year < 1980 or civil.year > 2107) {
        ex.win32_last_error = error_invalid_parameter;
        frame.finish(0);
        return;
    }
    const date: u16 = (@as(u16, @intCast(civil.year - 1980)) << 9) |
        (@as(u16, @intCast(civil.month)) << 5) | @as(u16, @intCast(civil.day));
    const hour: u16 = @intCast(@divTrunc(seconds_of_day, 3600));
    const minute: u16 = @intCast(@mod(@divTrunc(seconds_of_day, 60), 60));
    const second: u16 = @intCast(@divTrunc(@mod(seconds_of_day, 60), 2));
    ex.mem.write16(date_out, date);
    ex.mem.write16(time_out, (hour << 11) | (minute << 5) | second);
    ex.win32_last_error = 0;
    frame.finish(1);
}

fn compareFileTime(ex: *Executor) void {
    const frame = abi.CallFrame.raw(ex, 2);
    const lhs = readFileTime(ex, frame.arg(0)) orelse {
        ex.win32_last_error = error_noaccess;
        frame.finish(0);
        return;
    };
    const rhs = readFileTime(ex, frame.arg(1)) orelse {
        ex.win32_last_error = error_noaccess;
        frame.finish(0);
        return;
    };
    ex.win32_last_error = 0;
    frame.finish(if (lhs < rhs) std.math.maxInt(u32) else if (lhs > rhs) 1 else 0);
}

fn copyFileTime(ex: *Executor, local_to_utc: bool) void {
    const frame = abi.CallFrame.raw(ex, 2);
    const value = readFileTime(ex, frame.arg(0)) orelse {
        ex.win32_last_error = error_noaccess;
        frame.finish(0);
        return;
    };
    _ = local_to_utc; // Rosette currently exposes UTC as the guest local zone.
    if (!writeFileTime(ex, frame.arg(1), value)) {
        ex.win32_last_error = error_noaccess;
        frame.finish(0);
        return;
    }
    ex.win32_last_error = 0;
    frame.finish(1);
}

fn getSystemInfo(ex: *Executor) void {
    const frame = abi.CallFrame.raw(ex, 1);
    const output = frame.arg(0);
    if (guestRange(ex, output, 36) == null) {
        ex.win32_last_error = error_noaccess;
        frame.finish(0);
        return;
    }
    const max_address = std.math.add(u32, ex.mem.base, @intCast(ex.mem.data.len -| 1)) catch std.math.maxInt(u32);
    @memset(guestRange(ex, output, 36).?, 0);
    ex.mem.write32(output, 0); // PROCESSOR_ARCHITECTURE_INTEL
    ex.mem.write32(output + 4, 4096); // guest page size
    ex.mem.write32(output + 8, ex.mem.base);
    ex.mem.write32(output + 12, max_address);
    ex.mem.write32(output + 16, 1); // one virtual guest processor
    ex.mem.write32(output + 20, 1);
    ex.mem.write32(output + 24, 586);
    ex.mem.write32(output + 28, 65536);
    ex.mem.write16(output + 32, 6);
    ex.mem.write16(output + 34, 0);
    ex.win32_last_error = 0;
    frame.finish(0);
}

fn getProcessAffinityMask(ex: *Executor) void {
    const frame = abi.CallFrame.raw(ex, 3);
    if (frame.arg(0) != current_process_pseudo_handle or guestRange(ex, frame.arg(1), 4) == null or guestRange(ex, frame.arg(2), 4) == null) {
        ex.win32_last_error = error_invalid_parameter;
        frame.finish(0);
        return;
    }
    ex.mem.write32(frame.arg(1), 1);
    ex.mem.write32(frame.arg(2), 1);
    ex.win32_last_error = 0;
    frame.finish(1);
}

fn atomNamesEqual(left: []const u16, right: []const u16) bool {
    if (left.len != right.len) return false;
    for (left, right) |a, b| {
        const folded_a: u16 = if (a <= 0x7F) std.ascii.toLower(@intCast(a)) else a;
        const folded_b: u16 = if (b <= 0x7F) std.ascii.toLower(@intCast(b)) else b;
        if (folded_a != folded_b) return false;
    }
    return true;
}

fn readGlobalAtomName(ex: *Executor, address: u32, output: *[128]u16) ?usize {
    if (address == 0 or address & 1 != 0 or address < ex.mem.base) return null;
    for (0..output.len) |index| {
        const byte_offset = std.math.mul(u32, @intCast(index), 2) catch return null;
        const at = std.math.add(u32, address, byte_offset) catch return null;
        if (guestRange(ex, at, 2) == null) return null;
        const unit = ex.mem.read16(at);
        if (unit == 0) return index;
        output[index] = unit;
    }
    return null;
}

fn findGlobalAtom(ex: *Executor, name: []const u16) ?*Executor.Pe32GlobalAtomRecord {
    for (&ex.pe32_global_atoms) |*record| {
        if (!record.active or record.name_length != name.len) continue;
        if (atomNamesEqual(record.name[0..name.len], name)) return record;
    }
    return null;
}

fn globalAddAtomW(ex: *Executor) void {
    const frame = abi.CallFrame.raw(ex, 1);
    const address = frame.arg(0);
    if (address <= 0xFFFF) {
        ex.win32_last_error = 0;
        frame.finish(address);
        return;
    }
    var name_storage = [_]u16{0} ** 128;
    const name_length = readGlobalAtomName(ex, address, &name_storage) orelse {
        ex.win32_last_error = error_noaccess;
        frame.finish(0);
        return;
    };
    if (name_length == 0) {
        ex.win32_last_error = error_invalid_parameter;
        frame.finish(0);
        return;
    }
    if (findGlobalAtom(ex, name_storage[0..name_length])) |existing| {
        existing.references +|= 1;
        ex.win32_last_error = 0;
        frame.finish(existing.atom);
        return;
    }
    const record = for (&ex.pe32_global_atoms) |*candidate| {
        if (!candidate.active) break candidate;
    } else {
        ex.win32_last_error = 8; // ERROR_NOT_ENOUGH_MEMORY
        frame.finish(0);
        return;
    };
    var atom = ex.pe32_next_global_atom;
    var selected: ?u16 = null;
    for (0..0x4000) |_| {
        if (atom < 0xC000) atom = 0xC000;
        var occupied = false;
        for (ex.pe32_global_atoms) |entry| {
            if (entry.active and entry.atom == atom) {
                occupied = true;
                break;
            }
        }
        if (!occupied) {
            selected = atom;
            break;
        }
        atom +%= 1;
    }
    const allocated_atom = selected orelse {
        ex.win32_last_error = 8;
        frame.finish(0);
        return;
    };
    ex.pe32_next_global_atom = allocated_atom +% 1;
    if (ex.pe32_next_global_atom < 0xC000) ex.pe32_next_global_atom = 0xC000;
    record.* = .{
        .active = true,
        .atom = allocated_atom,
        .references = 1,
        .name_length = @intCast(name_length),
        .name = name_storage,
    };
    ex.win32_last_error = 0;
    frame.finish(allocated_atom);
}

fn globalFindAtomW(ex: *Executor) void {
    const frame = abi.CallFrame.raw(ex, 1);
    const address = frame.arg(0);
    if (address <= 0xFFFF) {
        ex.win32_last_error = 0;
        frame.finish(address);
        return;
    }
    var name_storage = [_]u16{0} ** 128;
    const name_length = readGlobalAtomName(ex, address, &name_storage) orelse {
        ex.win32_last_error = error_noaccess;
        frame.finish(0);
        return;
    };
    if (findGlobalAtom(ex, name_storage[0..name_length])) |record| {
        ex.win32_last_error = 0;
        frame.finish(record.atom);
    } else {
        ex.win32_last_error = 2; // ERROR_FILE_NOT_FOUND
        frame.finish(0);
    }
}

fn globalDeleteAtom(ex: *Executor) void {
    const frame = abi.CallFrame.raw(ex, 1);
    const atom: u16 = @truncate(frame.arg(0));
    for (&ex.pe32_global_atoms) |*record| {
        if (!record.active or record.atom != atom) continue;
        if (record.references > 1) {
            record.references -= 1;
        } else {
            record.* = .{};
        }
        ex.win32_last_error = 0;
        frame.finish(0);
        return;
    }
    ex.win32_last_error = 0;
    frame.finish(atom);
}

pub fn register(ex: *Executor) void {
    ex.import_table.put("FileTimeToSystemTime", fileTimeToSystemTime) catch {};
    ex.import_table.put("DosDateTimeToFileTime", dosDateTimeToFileTime) catch {};
    ex.import_table.put("FileTimeToDosDateTime", fileTimeToDosDateTime) catch {};
    ex.import_table.put("LocalFileTimeToFileTime", struct {
        fn call(ctx: *Executor) void {
            copyFileTime(ctx, true);
        }
    }.call) catch {};
    ex.import_table.put("FileTimeToLocalFileTime", struct {
        fn call(ctx: *Executor) void {
            copyFileTime(ctx, false);
        }
    }.call) catch {};
    ex.import_table.put("CompareFileTime", compareFileTime) catch {};
    ex.import_table.put("GetSystemInfo", getSystemInfo) catch {};
    ex.import_table.put("GetProcessAffinityMask", getProcessAffinityMask) catch {};
    ex.import_table.put("GlobalAddAtomW", globalAddAtomW) catch {};
    ex.import_table.put("GlobalDeleteAtom", globalDeleteAtom) catch {};
    ex.import_table.put("GlobalFindAtomW", globalFindAtomW) catch {};
}
