//! CRT math and string imports tried after the core tables.

const rt_parent = @import("../../windows_runtime.zig");
const std = @import("std");
const crt_math = @import("crt_math.zig");
const wide_text_numbers = @import("wide_text_numbers.zig");

pub fn tryCrtMath(state: anytype, name: []const u8, direct_return_rip: ?u64) bool {
    return crt_math.tryFunction(rt_parent.crt_math_host, state, name, direct_return_rip);
}

pub fn asciiLowerUnit(unit: u21) u21 {
    return if (unit >= 'A' and unit <= 'Z') unit + 32 else unit;
}

pub fn asciiUpperUnit(unit: u21) u21 {
    return if (unit >= 'a' and unit <= 'z') unit - 32 else unit;
}

/// The C runtime's string and conversion functions Rosette computes exactly.
pub fn tryCrtStrings(state: anytype, name: []const u8, direct_return_rip: ?u64) bool {
    if (std.mem.eql(u8, name, "strspn") or std.mem.eql(u8, name, "strcspn")) {
        // `strspn` counts the leading run of characters that ARE in the set;
        // `strcspn` counts the run that is NOT. Both return a length, and
        // both legitimately return zero - which is why a fallback that
        // returns zero is indistinguishable from a correct answer.
        const subject_snapshot = rt_parent.guestBytesOrEmpty(state, rt_parent.arg(state, 0, direct_return_rip));
        defer subject_snapshot.deinit();
        const set_snapshot = rt_parent.guestBytesOrEmpty(state, rt_parent.arg(state, 1, direct_return_rip));
        defer set_snapshot.deinit();
        const subject = subject_snapshot.bytes();
        const set = set_snapshot.bytes();
        const want_member = std.mem.eql(u8, name, "strspn");
        var length: u64 = 0;
        for (subject) |byte| {
            const member = std.mem.indexOfScalar(u8, set, byte) != null;
            if (member != want_member) break;
            length += 1;
        }
        rt_parent.guestStateField(state, "regs").*.rax = length;
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "strncat")) {
        // Appends at most n bytes and always terminates, so the destination
        // needs n+1 bytes of room. Returns the destination unchanged.
        const destination = rt_parent.arg(state, 0, direct_return_rip);
        const source_snapshot = rt_parent.guestBytesOrEmpty(state, rt_parent.arg(state, 1, direct_return_rip));
        defer source_snapshot.deinit();
        const source = source_snapshot.bytes();
        const limit = rt_parent.arg(state, 2, direct_return_rip);
        const destination_snapshot = rt_parent.guestBytesOrEmpty(state, destination);
        defer destination_snapshot.deinit();
        const existing = destination_snapshot.bytes().len;
        const copy = @min(source.len, if (limit > source.len) source.len else @as(usize, @intCast(limit)));
        const tail = destination +| existing;
        if (copy != 0) _ = state.copyToGuest(tail, source[0..copy]);
        state.write8(tail +| @as(u64, @intCast(copy)), 0);
        rt_parent.guestStateField(state, "regs").*.rax = destination;
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "_strdup")) {
        const source_snapshot = rt_parent.guestBytesOrEmpty(state, rt_parent.arg(state, 0, direct_return_rip));
        defer source_snapshot.deinit();
        const source = source_snapshot.bytes();
        const block_address = state.guestAlloc(source.len + 1, 16) orelse {
            rt_parent.guestStateField(state, "regs").*.rax = 0;
            rt_parent.guestStateField(state, "windows_last_error").* = 8; // ERROR_NOT_ENOUGH_MEMORY
            rt_parent.finish(state, direct_return_rip);
            return true;
        };
        _ = state.copyToGuest(block_address, source);
        state.write8(block_address +| @as(u64, @intCast(source.len)), 0);
        rt_parent.guestStateField(state, "regs").*.rax = block_address;
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "towlower") or std.mem.eql(u8, name, "towupper")) {
        const unit: u21 = @truncate(rt_parent.guestStateField(state, "regs").*.rcx);
        rt_parent.guestStateField(state, "regs").*.rax = if (std.mem.eql(u8, name, "towlower")) asciiLowerUnit(unit) else asciiUpperUnit(unit);
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "wcscmp") or std.mem.eql(u8, name, "wcscoll")) {
        // In the C locale collation is codepoint order, so the two are the
        // same function. Returns a sign, and zero means equal - never a
        // failure, which the declaration now records.
        const left = rt_parent.arg(state, 0, direct_return_rip);
        const right = rt_parent.arg(state, 1, direct_return_rip);
        var index: usize = 0;
        var result: i64 = 0;
        while (index < 0x10000) : (index += 1) {
            const a = wide_text_numbers.guestWideUnit(state, left, index) orelse 0;
            const b = wide_text_numbers.guestWideUnit(state, right, index) orelse 0;
            if (a != b) {
                result = if (a < b) -1 else 1;
                break;
            }
            if (a == 0) break;
        }
        rt_parent.guestStateField(state, "regs").*.rax = @bitCast(result);
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "wcscpy") or std.mem.eql(u8, name, "wcscat")) {
        const destination = rt_parent.arg(state, 0, direct_return_rip);
        const source = rt_parent.arg(state, 1, direct_return_rip);
        const start = if (std.mem.eql(u8, name, "wcscat"))
            wide_text_numbers.guestWideCStringLength(state, destination, 0x10000) orelse 0
        else
            0;
        var index: usize = 0;
        while (index < 0x10000) : (index += 1) {
            const unit = wide_text_numbers.guestWideUnit(state, source, index) orelse 0;
            const slot = destination +| @as(u64, (start + index) * 2);
            if (state.guestMemory(slot, 2) == null) break;
            state.write16(slot, unit);
            if (unit == 0) break;
        }
        rt_parent.guestStateField(state, "regs").*.rax = destination;
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "wcsxfrm")) {
        // The wide twin of `strxfrm`: in the C locale the transformation is
        // the identity, and the return value is the full transformed length
        // even when the destination is too small.
        const destination = rt_parent.arg(state, 0, direct_return_rip);
        const source = rt_parent.arg(state, 1, direct_return_rip);
        const capacity = rt_parent.arg(state, 2, direct_return_rip);
        const length = wide_text_numbers.guestWideCStringLength(state, source, 0x10000) orelse 0;
        var index: usize = 0;
        while (destination != 0 and index < length and @as(u64, index) < capacity) : (index += 1) {
            const slot = destination +| @as(u64, index * 2);
            if (state.guestMemory(slot, 2) == null) break;
            state.write16(slot, wide_text_numbers.guestWideUnit(state, source, index) orelse 0);
        }
        if (destination != 0 and @as(u64, index) < capacity) {
            const slot = destination +| @as(u64, index * 2);
            if (state.guestMemory(slot, 2) != null) state.write16(slot, 0);
        }
        rt_parent.guestStateField(state, "regs").*.rax = length;
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "mbrlen") or std.mem.eql(u8, name, "mbrtowc")) {
        // The C locale is single-byte, so a multibyte sequence is one byte
        // and the length of a character is one - or zero for the terminator,
        // which the standard distinguishes from an error (which is -1).
        const is_convert = std.mem.eql(u8, name, "mbrtowc");
        const source = if (is_convert) rt_parent.arg(state, 1, direct_return_rip) else rt_parent.arg(state, 0, direct_return_rip);
        const limit = if (is_convert) rt_parent.arg(state, 2, direct_return_rip) else rt_parent.arg(state, 1, direct_return_rip);
        if (source == 0 or limit == 0) {
            rt_parent.guestStateField(state, "regs").*.rax = 0;
            rt_parent.finish(state, direct_return_rip);
            return true;
        }
        const byte = if (state.guestMemoryConst(source, 1) != null) state.read8(source) else 0;
        if (is_convert) {
            const out = rt_parent.arg(state, 0, direct_return_rip);
            if (out != 0 and state.guestMemory(out, 2) != null) state.write16(out, byte);
        }
        rt_parent.guestStateField(state, "regs").*.rax = if (byte == 0) 0 else 1;
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "wcrtomb")) {
        const out = rt_parent.arg(state, 0, direct_return_rip);
        const unit: u16 = @truncate(rt_parent.arg(state, 1, direct_return_rip));
        if (unit > 0xFF) {
            // Not representable in a single-byte locale: EILSEQ, reported as
            // (size_t)-1 rather than as a short count.
            rt_parent.guestStateField(state, "regs").*.rax = std.math.maxInt(u64);
            rt_parent.finish(state, direct_return_rip);
            return true;
        }
        if (out != 0 and state.guestMemory(out, 1) != null) {
            state.write8(out, @truncate(unit));
        }
        rt_parent.guestStateField(state, "regs").*.rax = 1;
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "___mb_cur_max_func")) {
        rt_parent.guestStateField(state, "regs").*.rax = 1; // the C locale is single-byte
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "atof")) {
        const text_snapshot = rt_parent.guestBytesOrEmpty(state, rt_parent.arg(state, 0, direct_return_rip));
        defer text_snapshot.deinit();
        const text = text_snapshot.bytes();
        const trimmed = std.mem.trim(u8, text, " \t\n\r");
        const value = std.fmt.parseFloat(f64, trimmed) catch 0.0;
        rt_parent.returnGuestDouble(state, value);
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "strtoll") or std.mem.eql(u8, name, "strtoul") or
        std.mem.eql(u8, name, "strtoull"))
    {
        // All three share `strtol`'s parse; only the width and signedness of
        // the result differ, and an unparsable string yields zero for every
        // one of them - which is a legitimate result, not a failure.
        const parsed = wide_text_numbers.guestStrtol(
            state,
            rt_parent.arg(state, 0, direct_return_rip),
            rt_parent.arg(state, 1, direct_return_rip),
            rt_parent.arg(state, 2, direct_return_rip),
        );
        rt_parent.guestStateField(state, "regs").*.rax = if (parsed) |value| @bitCast(value) else 0;
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "rand_s")) {
        // `errno_t rand_s(unsigned *value)`: zero is success. The output is
        // required to be non-deterministic, and a stub that never wrote it
        // left the caller reading its own stack.
        const out = rt_parent.arg(state, 0, direct_return_rip);
        if (out == 0 or state.guestMemory(out, 4) == null) {
            rt_parent.guestStateField(state, "regs").*.rax = 22; // EINVAL
            rt_parent.finish(state, direct_return_rip);
            return true;
        }
        state.windows_random_state = state.windows_random_state *% 6364136223846793005 +% 1442695040888963407;
        state.write32(out, @truncate(state.windows_random_state >> 33));
        rt_parent.guestStateField(state, "regs").*.rax = 0;
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Win32 entry points that were reaching the ABI fallback.
//
// None of these is difficult; all of them were missing because a name list
// records that a name exists and not whether anything answers it. Each one
// below is modelled - Rosette computes the answer itself rather than calling
// the host - and each says what the model is, because a modelled answer the
// guest cannot distinguish from a real one has to be defensible.
