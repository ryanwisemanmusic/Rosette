//! String and memory imports: CRT strings, memory copies and conversions.

const rt_parent = @import("../../windows_runtime.zig");
const std = @import("std");
const tso_memory = @import("tso_memory");
const crt_string_mutation = @import("crt_string_mutation.zig");
const clock_names = @import("../kernel/clock_names.zig");
const crt_compare = @import("crt_compare.zig");
const wide_text_numbers = @import("wide_text_numbers.zig");
const path_text_trace = @import("../files/path_text_trace.zig");
const crt_try = @import("crt_try.zig");
const small_win32 = @import("../dispatch/small_win32.zig");
const gdi_user32 = @import("../graphics/gdi_user32.zig");

pub fn convertUnsignedLongToGuestString(state: anytype, direct_return_rip: ?u64) bool {
    const value: u32 = @truncate(rt_parent.arg(state, 0, direct_return_rip));
    const destination = rt_parent.arg(state, 1, direct_return_rip);
    const radix: u32 = @truncate(rt_parent.arg(state, 2, direct_return_rip));
    if (destination == 0 or radix < 2 or radix > 36) {
        rt_parent.guestStateField(state, "windows_last_error").* = 87; // ERROR_INVALID_PARAMETER
        rt_parent.guestStateField(state, "regs").*.rax = 0;
        rt_parent.finish(state, direct_return_rip);
        return true;
    }

    var digits: [32]u8 = undefined;
    var digit_count: usize = 0;
    var remaining = value;
    while (true) {
        const digit = remaining % radix;
        digits[digit_count] = if (digit < 10) @intCast('0' + digit) else @intCast('a' + (digit - 10));
        digit_count += 1;
        remaining /= radix;
        if (remaining == 0) break;
    }

    var output: [33]u8 = undefined;
    for (0..digit_count) |index| output[index] = digits[digit_count - index - 1];
    output[digit_count] = 0;
    if (!state.copyToGuest(destination, output[0 .. digit_count + 1])) {
        rt_parent.guestStateField(state, "windows_last_error").* = 998; // ERROR_NOACCESS
        rt_parent.guestStateField(state, "regs").*.rax = 0;
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    rt_parent.guestStateField(state, "windows_last_error").* = 0;
    rt_parent.guestStateField(state, "regs").*.rax = destination;
    rt_parent.finish(state, direct_return_rip);
    return true;
}

pub fn handleStringAndMemory(state: anytype, name: []const u8, direct_return_rip: ?u64) bool {
    if (crt_string_mutation.handle(rt_parent._core_import_api, state, name, direct_return_rip)) return true;
    if (std.mem.eql(u8, name, "_strrev")) {
        const address = rt_parent.arg(state, 0, direct_return_rip);
        const source = rt_parent.guestCString(state, address) orelse {
            rt_parent.guestStateField(state, "regs").*.rax = 0;
            rt_parent.guestStateField(state, "windows_last_error").* = 87; // ERROR_INVALID_PARAMETER
            rt_parent.finish(state, direct_return_rip);
            return true;
        };
        // The string snapshot is only used for its validated length. Read and
        // write the guest bytes through the ordered scalar API so a concurrent
        // guest worker cannot race an ordinary host `reverse` on guest memory.
        if (state.guestMemory(address, @intCast(source.len)) == null) {
            rt_parent.guestStateField(state, "regs").*.rax = 0;
            rt_parent.guestStateField(state, "windows_last_error").* = 998; // ERROR_NOACCESS
            rt_parent.finish(state, direct_return_rip);
            return true;
        }
        for (0..source.len / 2) |index| {
            const opposite = source.len - index - 1;
            const left = state.read8(address +| @as(u64, @intCast(index)));
            const right = state.read8(address +| @as(u64, @intCast(opposite)));
            state.write8(address +| @as(u64, @intCast(index)), right);
            state.write8(address +| @as(u64, @intCast(opposite)), left);
        }
        rt_parent.guestStateField(state, "regs").*.rax = address;
        rt_parent.guestStateField(state, "windows_last_error").* = 0;
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "atoi")) {
        const result = wide_text_numbers.guestStrtol(state, rt_parent.arg(state, 0, direct_return_rip), 0, 10);
        rt_parent.guestStateField(state, "regs").*.rax = if (result) |value| @bitCast(value) else 0;
        rt_parent.guestStateField(state, "windows_last_error").* = if (result == null) 87 else 0;
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "qsort")) {
        const State = @TypeOf(state.*);
        if (comptime @hasDecl(State, "beginWindowsQsort")) {
            return state.beginWindowsQsort(
                rt_parent.arg(state, 0, direct_return_rip),
                rt_parent.arg(state, 1, direct_return_rip),
                rt_parent.arg(state, 2, direct_return_rip),
                rt_parent.arg(state, 3, direct_return_rip),
                direct_return_rip,
            );
        }
    }
    if (@import("windows_bsearch").tryFunction(state, name, direct_return_rip, rt_parent.arg) or crt_try.tryCrtMath(state, name, direct_return_rip)) return true;
    if (crt_try.tryCrtStrings(state, name, direct_return_rip)) return true;
    if (small_win32.tryImm32(state, name, direct_return_rip)) return true;
    if (small_win32.trySmallWin32(state, name, direct_return_rip)) return true;
    if (small_win32.tryCrtTime(state, name, direct_return_rip)) return true;
    if (gdi_user32.tryGdi32(state, name, direct_return_rip)) return true;
    if (gdi_user32.tryUser32Extras(state, name, direct_return_rip)) return true;
    if (std.mem.eql(u8, name, "llrint") or std.mem.eql(u8, name, "llrintf")) {
        const value: f64 = if (std.mem.eql(u8, name, "llrint"))
            @bitCast(std.mem.readInt(u64, rt_parent.guestStateField(state, "xmm").*[0][0..8], .little))
        else
            @as(f64, @floatCast(@as(f32, @bitCast(std.mem.readInt(u32, rt_parent.guestStateField(state, "xmm").*[0][0..4], .little)))));
        rt_parent.guestStateField(state, "regs").*.rax = @bitCast(wide_text_numbers.guestRoundToI64(state, value));
        rt_parent.guestStateField(state, "windows_last_error").* = 0;
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "_ultoa")) return convertUnsignedLongToGuestString(state, direct_return_rip);

    if (std.mem.eql(u8, name, "strxfrm")) {
        // Xenia's cxxopts implementation uses std::regex, whose classic
        // locale traits call strxfrm while matching every option
        // specification. In the C locale the transformed representation is
        // the source bytes, and the return value is the full transformed
        // length even when the destination is too small. A zero-returning
        // degraded stub makes valid specs such as "help" fail regex_match.
        const source = rt_parent.guestCString(state, rt_parent.arg(state, 1, direct_return_rip)) orelse &.{};
        const destination = rt_parent.arg(state, 0, direct_return_rip);
        const capacity = rt_parent.arg(state, 2, direct_return_rip);
        if (destination != 0 and capacity != 0) {
            // strxfrm's count is a byte count, not a string-buffer size:
            // unlike strcpy-style helpers it may copy exactly `capacity`
            // bytes without a terminator when the transformed string is at
            // least that long. The return value is always the complete
            // transformed length. Xenia's C-locale regex path relies on this
            // distinction when it builds temporary collation strings.
            const capacity_usize: usize = if (capacity > std.math.maxInt(usize))
                std.math.maxInt(usize)
            else
                @intCast(capacity);
            const copy_count = @min(source.len, capacity_usize);
            if (copy_count != 0) {
                _ = rt_parent.copyGuestBytes(state, destination, source[0..copy_count]);
            }
            if (copy_count < capacity_usize) {
                const terminator_address = destination +| @as(u64, @intCast(copy_count));
                const terminator = [_]u8{0};
                _ = rt_parent.copyGuestBytes(state, terminator_address, &terminator);
            }
        }
        rt_parent.guestStateField(state, "regs").*.rax = source.len;
        if (state.diagnose_abi and source.len <= 32) {
            const first_byte: u8 = if (source.len != 0) source[0] else 0;
            rt_parent.log.info("Windows C-locale strxfrm: source='{s}' first_byte=0x{x} length={d} destination=0x{x} capacity={d} result={d}", .{
                source,
                first_byte,
                source.len,
                destination,
                capacity,
                source.len,
            });
        }
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "strcoll")) {
        // The Windows PE is intentionally launched in the classic C locale;
        // collation is therefore unsigned-byte lexicographic comparison.
        const lhs = rt_parent.guestCString(state, rt_parent.arg(state, 0, direct_return_rip)) orelse &.{};
        const rhs = rt_parent.guestCString(state, rt_parent.arg(state, 1, direct_return_rip)) orelse &.{};
        const count = @min(lhs.len, rhs.len);
        var result: i32 = 0;
        for (lhs[0..count], rhs[0..count]) |left, right| {
            if (left != right) {
                result = if (left < right) -1 else 1;
                break;
            }
        }
        if (result == 0 and lhs.len != rhs.len) result = if (lhs.len < rhs.len) -1 else 1;
        rt_parent.guestStateField(state, "regs").*.rax = @bitCast(@as(i64, result));
        rt_parent.finish(state, direct_return_rip);
        return true;
    }

    if (std.mem.eql(u8, name, "memcpy") or std.mem.eql(u8, name, "memmove")) {
        const destination_address = rt_parent.arg(state, 0, direct_return_rip);
        const source_address = rt_parent.arg(state, 1, direct_return_rip);
        const byte_count = rt_parent.arg(state, 2, direct_return_rip);
        // A zero-byte copy dereferences nothing and still returns the
        // destination; answering 0 for an address Rosette cannot map was a
        // null return from a function that cannot fail.
        if (byte_count == 0) {
            rt_parent.guestStateField(state, "regs").*.rax = destination_address;
            rt_parent.finish(state, direct_return_rip);
            return true;
        }
        const return_rip = direct_return_rip orelse state.read64(rt_parent.guestStateField(state, "regs").*.rsp);
        const code_cache_start: u64 = 0xA0000000;
        const code_cache_end: u64 = 0xC0000000;
        const trace_code_cache_copy = state.trace_windows_mappings and
            (destination_address >= code_cache_start and destination_address < code_cache_end or
                source_address >= code_cache_start and source_address < code_cache_end) and
            state.windows_code_copy_trace_events < 32;
        const code_cache_snapshot_count = @min(byte_count, @as(u64, 64));
        var code_cache_source_before_storage: [64]u8 = undefined;
        var code_cache_destination_before_storage: [64]u8 = undefined;
        const preview_length: usize = @intCast(code_cache_snapshot_count);
        const code_cache_source_before = if (trace_code_cache_copy)
            crt_compare.snapshotGuestBytes(state, source_address, code_cache_source_before_storage[0..preview_length]) orelse &.{}
        else
            &.{};
        const code_cache_destination_before = if (trace_code_cache_copy)
            crt_compare.snapshotGuestBytes(state, destination_address, code_cache_destination_before_storage[0..preview_length]) orelse &.{}
        else
            &.{};
        if (trace_code_cache_copy) {
            state.windows_code_copy_trace_events += 1;
            rt_parent.log.info("PE64 Windows code-cache copy before: op={s} return=0x{x} destination=0x{x} source=0x{x} count={d} source_bytes={any} destination_bytes={any}", .{
                name,
                return_rip,
                destination_address,
                source_address,
                byte_count,
                code_cache_source_before,
                code_cache_destination_before,
            });
        }
        const trace_string_copy = state.trace_string_memory and byte_count <= 256 and
            (return_rip == 0x140033701 or return_rip == 0x140033758 or
                return_rip == 0x1401176fd or return_rip == 0x140117786 or
                return_rip == 0x14013514a);
        var string_source_before_storage: [256]u8 = undefined;
        var string_destination_before_storage: [256]u8 = undefined;
        if (trace_string_copy) {
            rt_parent.log.info("PE StringBuffer memory before op={s} return=0x{x} destination=0x{x} source=0x{x} count={d} source_bytes={any} destination_bytes={any}", .{
                name,
                return_rip,
                destination_address,
                source_address,
                byte_count,
                crt_compare.snapshotGuestBytes(state, source_address, string_source_before_storage[0..@intCast(byte_count)]) orelse &.{},
                crt_compare.snapshotGuestBytes(state, destination_address, string_destination_before_storage[0..@intCast(byte_count)]) orelse &.{},
            });
        }
        const source = state.guestMemoryConst(rt_parent.arg(state, 1, direct_return_rip), rt_parent.arg(state, 2, direct_return_rip)) orelse {
            crt_compare.noteCrtMemoryUnreadable(state, source_address, byte_count, direct_return_rip);
            rt_parent.guestStateField(state, "regs").*.rax = 0;
            rt_parent.finish(state, direct_return_rip);
            return true;
        };
        const State = @TypeOf(state.*);
        if (comptime @hasDecl(State, "copyGuestRange")) {
            if (!state.copyGuestRange(destination_address, source_address, byte_count)) {
                crt_compare.noteCrtMemoryUnreadable(state, destination_address, byte_count, direct_return_rip);
                rt_parent.guestStateField(state, "regs").*.rax = 0;
                rt_parent.finish(state, direct_return_rip);
                return true;
            }
        } else {
            const destination = state.guestMemory(destination_address, byte_count) orelse {
                crt_compare.noteCrtMemoryUnreadable(state, destination_address, byte_count, direct_return_rip);
                rt_parent.guestStateField(state, "regs").*.rax = 0;
                rt_parent.finish(state, direct_return_rip);
                return true;
            };
            const move_backwards = std.mem.eql(u8, name, "memmove") and
                destination_address > source_address and
                destination_address - source_address < byte_count;
            if (comptime @hasField(State, "parallel_guest_execution")) {
                if (state.parallel_guest_execution) {
                    tso_memory.copyDirectionalCoordinated(destination, source, move_backwards);
                } else {
                    tso_memory.copyDirectional(destination, source, move_backwards);
                }
            } else {
                tso_memory.copyDirectional(destination, source, move_backwards);
            }
        }
        if (trace_code_cache_copy) {
            var source_after_storage: [64]u8 = undefined;
            var destination_after_storage: [64]u8 = undefined;
            rt_parent.log.info("PE64 Windows code-cache copy after: op={s} return=0x{x} destination=0x{x} source=0x{x} count={d} source_bytes={any} destination_bytes={any}", .{
                name,
                return_rip,
                destination_address,
                source_address,
                byte_count,
                crt_compare.snapshotGuestBytes(state, source_address, source_after_storage[0..preview_length]) orelse &.{},
                crt_compare.snapshotGuestBytes(state, destination_address, destination_after_storage[0..preview_length]) orelse &.{},
            });
        }
        if (trace_string_copy) {
            var source_after_storage: [256]u8 = undefined;
            var destination_after_storage: [256]u8 = undefined;
            rt_parent.log.info("PE StringBuffer memory after op={s} return=0x{x} destination=0x{x} source=0x{x} count={d} source_bytes={any} destination_bytes={any}", .{
                name,
                return_rip,
                destination_address,
                source_address,
                byte_count,
                crt_compare.snapshotGuestBytes(state, source_address, source_after_storage[0..@intCast(byte_count)]) orelse &.{},
                crt_compare.snapshotGuestBytes(state, destination_address, destination_after_storage[0..@intCast(byte_count)]) orelse &.{},
            });
        }
        rt_parent.guestStateField(state, "regs").*.rax = rt_parent.arg(state, 0, direct_return_rip);
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "memset")) {
        if (rt_parent.arg(state, 2, direct_return_rip) == 0) {
            rt_parent.guestStateField(state, "regs").*.rax = rt_parent.arg(state, 0, direct_return_rip);
            rt_parent.finish(state, direct_return_rip);
            return true;
        }
        const destination_address = rt_parent.arg(state, 0, direct_return_rip);
        const length = rt_parent.arg(state, 2, direct_return_rip);
        const fill_byte: u8 = @truncate(rt_parent.arg(state, 1, direct_return_rip));
        const State = @TypeOf(state.*);
        if (comptime @hasDecl(State, "fillGuestMemory")) {
            if (!state.fillGuestMemory(destination_address, length, fill_byte)) {
                crt_compare.noteCrtMemoryUnreadable(state, destination_address, length, direct_return_rip);
                rt_parent.guestStateField(state, "regs").*.rax = 0;
                rt_parent.finish(state, direct_return_rip);
                return true;
            }
        } else {
            const destination = state.guestMemory(destination_address, length) orelse {
                crt_compare.noteCrtMemoryUnreadable(state, destination_address, length, direct_return_rip);
                rt_parent.guestStateField(state, "regs").*.rax = 0;
                rt_parent.finish(state, direct_return_rip);
                return true;
            };
            if (comptime @hasField(State, "parallel_guest_execution")) {
                if (state.parallel_guest_execution) tso_memory.fillCoordinated(destination, fill_byte) else tso_memory.fill(destination, fill_byte);
            } else {
                tso_memory.fill(destination, fill_byte);
            }
        }
        rt_parent.guestStateField(state, "regs").*.rax = rt_parent.arg(state, 0, direct_return_rip);
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "memcmp")) {
        const compare_count = rt_parent.arg(state, 2, direct_return_rip);
        const left = rt_parent.arg(state, 0, direct_return_rip);
        const right = rt_parent.arg(state, 1, direct_return_rip);
        const left_valid = compare_count == 0 or state.guestMemoryConst(left, compare_count) != null;
        const right_valid = compare_count == 0 or state.guestMemoryConst(right, compare_count) != null;
        if (!left_valid) crt_compare.noteCrtMemoryUnreadable(state, left, compare_count, direct_return_rip);
        if (!right_valid) crt_compare.noteCrtMemoryUnreadable(state, right, compare_count, direct_return_rip);
        const result = if (left_valid and right_valid)
            crt_compare.compareGuestByteRanges(state, left, right, compare_count, false) orelse 0
        else
            0;
        rt_parent.guestStateField(state, "regs").*.rax = @bitCast(@as(i64, result));
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "strlen") or std.mem.eql(u8, name, "strnlen")) {
        const address = rt_parent.arg(state, 0, direct_return_rip);
        if (std.mem.eql(u8, name, "strnlen")) {
            rt_parent.guestStateField(state, "regs").*.rax = crt_compare.crtBoundedLength(state, address, @intCast(@min(rt_parent.arg(state, 1, direct_return_rip), clock_names.crt_string_scan_limit)));
        } else {
            const snapshot = rt_parent.crtCString(state, address);
            defer snapshot.deinit();
            rt_parent.guestStateField(state, "regs").*.rax = snapshot.bytes().len;
        }
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "wcslen")) {
        // MinGW's std::filesystem::path constructors receive UTF-16
        // wchar_t strings on Windows.  A zero-returning degraded import is
        // not equivalent to wcslen: it turns a valid executable path into
        // an empty path while still allowing the C++ filesystem layer to
        // report success.  Read the guest string with the same bounded
        // validation used by the other wide-character helpers.
        const length = wide_text_numbers.guestWideCStringLength(state, rt_parent.arg(state, 0, direct_return_rip), 64 * 1024) orelse {
            rt_parent.guestStateField(state, "regs").*.rax = 0;
            rt_parent.finish(state, direct_return_rip);
            return true;
        };
        rt_parent.guestStateField(state, "regs").*.rax = length;
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "strcmp") or std.mem.eql(u8, name, "strncmp")) {
        const lhs_snapshot = rt_parent.crtCString(state, rt_parent.arg(state, 0, direct_return_rip));
        defer lhs_snapshot.deinit();
        const rhs_snapshot = rt_parent.crtCString(state, rt_parent.arg(state, 1, direct_return_rip));
        defer rhs_snapshot.deinit();
        const lhs = lhs_snapshot.bytes();
        const rhs = rhs_snapshot.bytes();
        const bounded = std.mem.eql(u8, name, "strncmp");
        const limit: usize = if (bounded)
            @intCast(@min(rt_parent.arg(state, 2, direct_return_rip), std.math.maxInt(usize)))
        else
            std.math.maxInt(usize);
        const result = crt_compare.compareCrtStrings(lhs, rhs, limit);
        rt_parent.guestStateField(state, "regs").*.rax = @bitCast(@as(i64, result));
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "_stricmp") or std.mem.eql(u8, name, "_strcmpi") or
        std.mem.eql(u8, name, "stricmp") or std.mem.eql(u8, name, "_strnicmp") or
        std.mem.eql(u8, name, "strnicmp"))
    {
        // A comparison has no safe stub.  Zero is not "unimplemented" here,
        // it is "these are equal" -- so an unimplemented case-insensitive
        // compare silently makes every path, extension, and configuration
        // key match the first candidate the guest tries.
        const bounded = std.mem.eql(u8, name, "_strnicmp") or std.mem.eql(u8, name, "strnicmp");
        const limit: usize = if (bounded)
            @intCast(@min(rt_parent.arg(state, 2, direct_return_rip), 64 * 1024))
        else
            std.math.maxInt(usize);
        const lhs_snapshot = if (limit == 0) crt_compare.GuestCStringSnapshot{} else rt_parent.crtCString(state, rt_parent.arg(state, 0, direct_return_rip));
        defer lhs_snapshot.deinit();
        const rhs_snapshot = if (limit == 0) crt_compare.GuestCStringSnapshot{} else rt_parent.crtCString(state, rt_parent.arg(state, 1, direct_return_rip));
        defer rhs_snapshot.deinit();
        const lhs = lhs_snapshot.bytes();
        const rhs = rhs_snapshot.bytes();
        rt_parent.guestStateField(state, "regs").*.rax = @bitCast(@as(i64, crt_compare.caseInsensitiveCompare(lhs, rhs, limit)));
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "_memicmp")) {
        const left = rt_parent.arg(state, 0, direct_return_rip);
        const right = rt_parent.arg(state, 1, direct_return_rip);
        const count = @min(rt_parent.arg(state, 2, direct_return_rip), 64 * 1024);
        const left_valid = count == 0 or state.guestMemoryConst(left, count) != null;
        const right_valid = count == 0 or state.guestMemoryConst(right, count) != null;
        if (!left_valid) crt_compare.noteCrtMemoryUnreadable(state, left, count, direct_return_rip);
        if (!right_valid) crt_compare.noteCrtMemoryUnreadable(state, right, count, direct_return_rip);
        const result = if (left_valid and right_valid)
            crt_compare.compareGuestByteRanges(state, left, right, count, true) orelse 0
        else
            0;
        rt_parent.guestStateField(state, "regs").*.rax = @bitCast(@as(i64, result));
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "_wcsicmp") or std.mem.eql(u8, name, "wcsicmp") or
        std.mem.eql(u8, name, "_wcsnicmp") or std.mem.eql(u8, name, "wcsnicmp"))
    {
        const bounded = std.mem.eql(u8, name, "_wcsnicmp") or std.mem.eql(u8, name, "wcsnicmp");
        const limit: usize = if (bounded)
            @intCast(@min(rt_parent.arg(state, 2, direct_return_rip), 64 * 1024))
        else
            std.math.maxInt(usize);
        const left_address = rt_parent.arg(state, 0, direct_return_rip);
        const right_address = rt_parent.arg(state, 1, direct_return_rip);
        var result: i32 = 0;
        var index: usize = 0;
        while (index < limit and index < 64 * 1024) : (index += 1) {
            const left = wide_text_numbers.guestWideUnit(state, left_address, index) orelse break;
            const right = wide_text_numbers.guestWideUnit(state, right_address, index) orelse break;
            const a = if (left < 128) std.ascii.toLower(@intCast(left)) else left;
            const b = if (right < 128) std.ascii.toLower(@intCast(right)) else right;
            if (a != b) {
                result = @as(i32, @intCast(a)) - @as(i32, @intCast(b));
                break;
            }
            if (left == 0) break;
        }
        rt_parent.guestStateField(state, "regs").*.rax = @bitCast(@as(i64, result));
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "memchr")) {
        // Zero means "the byte is not in this buffer".  Answering that
        // without looking makes a parser skip content it should have found.
        const address = rt_parent.arg(state, 0, direct_return_rip);
        const needle: u8 = @truncate(rt_parent.arg(state, 1, direct_return_rip));
        const count: usize = @intCast(@min(rt_parent.arg(state, 2, direct_return_rip), 64 * 1024 * 1024));
        const bytes = if (address == 0) null else state.guestMemoryConst(address, count);
        var found: u64 = 0;
        if (bytes) |haystack| {
            if (tso_memory.findByteCoordinated(haystack, needle)) |index| {
                found = address +| @as(u64, @intCast(index));
            }
        }
        rt_parent.guestStateField(state, "regs").*.rax = found;
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "strcpy") or std.mem.eql(u8, name, "strncpy")) {
        const source_snapshot = rt_parent.crtCString(state, rt_parent.arg(state, 1, direct_return_rip));
        defer source_snapshot.deinit();
        const source = source_snapshot.bytes();
        const capacity = if (std.mem.eql(u8, name, "strncpy")) rt_parent.arg(state, 2, direct_return_rip) else source.len + 1;
        _ = path_text_trace.copyGuestString(state, rt_parent.arg(state, 0, direct_return_rip), capacity, source);
        rt_parent.guestStateField(state, "regs").*.rax = rt_parent.arg(state, 0, direct_return_rip);
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "strchr") or std.mem.eql(u8, name, "strrchr")) {
        const source_snapshot = rt_parent.crtCString(state, rt_parent.arg(state, 0, direct_return_rip));
        defer source_snapshot.deinit();
        const source = source_snapshot.bytes();
        const needle: u8 = @truncate(rt_parent.arg(state, 1, direct_return_rip));
        var result: ?usize = null;
        for (source, 0..) |ch, index| {
            if (ch == needle) {
                result = index;
                if (std.mem.eql(u8, name, "strchr")) break;
            }
        }
        rt_parent.guestStateField(state, "regs").*.rax = if (result) |index| rt_parent.arg(state, 0, direct_return_rip) + index else 0;
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    return false;
}
