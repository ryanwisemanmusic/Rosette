//! CRT stdio streams: open, read, write, seek, flush and truncate.

const rt_parent = @import("../../../windows_runtime.zig");
const std = @import("std");
const stdio_flush = @import("stdio_flush.zig");
const append_mode = @import("append_mode.zig");
const guest_compat = @import("../guest_compat.zig");
const clock_names = @import("../../kernel/clock_names.zig");
const path_text_trace = @import("../../files/path_text_trace.zig");
const guest_path_to_host = @import("../../files/guest_path_to_host.zig");
const host_file_io = @import("../../files/host_file_io.zig");
const std_streams_console = @import("../../files/std_streams_console.zig");
const file_table = @import("../../files/file_table.zig");
const file_open = @import("../../files/file_open.zig");

pub fn openWindowsStdio(state: anytype, name: []const u8, direct_return_rip: ?u64) bool {
    const wide = std.mem.eql(u8, name, "_wfopen") or std.mem.eql(u8, name, "_wfsopen");
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = guest_path_to_host.guestPathToHost(state, rt_parent.arg(state, 0, direct_return_rip), wide, &path_buffer) orelse {
        file_table.failWindowsFileCall(state, direct_return_rip, 2); // ERROR_FILE_NOT_FOUND
        return true;
    };
    // _wfopen's mode is wide too. Reading it as a narrow string saw "a" in
    // L"a+b", so Xenia's shader and pipeline storage files opened
    // write-only and their first fread failed with ERROR_ACCESS_DENIED.
    var wide_mode_buffer: [16]u8 = undefined;
    const mode = (if (wide)
        file_open.guestWideModeString(state, rt_parent.arg(state, 1, direct_return_rip), &wide_mode_buffer)
    else
        rt_parent.guestCString(state, rt_parent.arg(state, 1, direct_return_rip))) orelse {
        file_table.failWindowsFileCall(state, direct_return_rip, 87); // ERROR_INVALID_PARAMETER
        return true;
    };
    if (mode.len == 0) {
        file_table.failWindowsFileCall(state, direct_return_rip, 87);
        return true;
    }
    const read_write = std.mem.indexOfScalar(u8, mode, '+') != null;
    const read = read_write or mode[0] == 'r';
    const write = read_write or mode[0] == 'w' or mode[0] == 'a';
    var file: ?std.Io.File = null;
    switch (mode[0]) {
        'r' => file = host_file_io.hostOpenFile(state, path, if (read_write) .read_write else .read_only),
        'w' => file = host_file_io.hostCreateFile(state, path, read_write, true, false),
        'a' => {
            file = host_file_io.hostOpenFile(state, path, if (read_write) .read_write else .write_only);
            if (file == null) file = host_file_io.hostCreateFile(state, path, read_write, false, false);
        },
        else => {},
    }
    const opened = file orelse {
        file_table.failWindowsFileCall(state, direct_return_rip, 2); // ERROR_FILE_NOT_FOUND
        return true;
    };
    const media_authorized = if (state.windows_host_media_path) |media_path|
        std.mem.eql(u8, path, media_path)
    else
        false;
    const handle = host_file_io.installWindowsFile(state, opened, read, write, media_authorized) orelse {
        file_table.failWindowsFileCall(state, direct_return_rip, 4); // ERROR_TOO_MANY_OPEN_FILES
        return true;
    };
    clock_names.rememberWindowsFilePath(state, handle, path);
    stdio_flush.applyMode(state, file_table.windowsFileSlot(state, handle).?, mode);
    if (media_authorized and state.windows_media_io_trace_events < 16) {
        state.windows_media_io_trace_events += 1;
        rt_parent.log.info("Windows media stdio handle: api={s} handle=0x{x} mode={s} readable={} writable={}", .{
            name,
            handle,
            mode,
            read,
            write,
        });
    }
    append_mode.opened(state, file_table.windowsFileSlot(state, handle).?, mode[0] == 'a', read);
    state.windows_file_open_calls +|= 1;
    rt_parent.guestStateField(state, "windows_last_error").* = 0;
    rt_parent.guestStateField(state, "regs").*.rax = handle;
    rt_parent.finish(state, direct_return_rip);
    return true;
}

pub fn windowsStdioSlot(state: anytype, fd: u32) ?*@TypeOf(state.windows_files[0]) {
    for (&state.windows_files) |*slot| {
        if (slot.file != null and slot.stdio_fd == fd) return slot;
    }
    return null;
}

pub fn failWindowsDescriptorCall(state: anytype, direct_return_rip: ?u64, errno_value: u32) void {
    @import("../crt_errno.zig").set(state, errno_value);
    rt_parent.guestStateField(state, "windows_last_error").* = errno_value;
    rt_parent.guestStateField(state, "regs").*.rax = std.math.maxInt(u64); // POSIX/CRT descriptor failure: -1
    file_table.noteWindowsFileFailure(state);
    rt_parent.finish(state, direct_return_rip);
}

/// Read or write through the descriptor returned by fileno(). MinGW's
/// libstdc++ implementation does not use fread/fwrite for basic_filebuf: it
/// opens a FILE*, obtains its descriptor, then calls _read/_write directly.
/// The descriptor must therefore resolve to the same confined slot and offset
/// as the FILE* handle; a zero-returning fallback makes every stream appear
/// empty and can turn a valid TOML file into a parse_error.
pub fn transferWindowsDescriptor(state: anytype, name: []const u8, direct_return_rip: ?u64) bool {
    const fd: u32 = @truncate(rt_parent.arg(state, 0, direct_return_rip));
    const requested = rt_parent.arg(state, 2, direct_return_rip);
    const slot = windowsStdioSlot(state, fd) orelse {
        failWindowsDescriptorCall(state, direct_return_rip, 9); // EBADF
        return true;
    };
    if (slot.media_authorized and state.windows_media_io_trace_events < 16) {
        state.windows_media_io_trace_events += 1;
        rt_parent.log.info("Windows media descriptor transfer: name={s} fd={d} requested={d} offset={d}", .{
            name,
            fd,
            requested,
            slot.offset,
        });
    }
    const is_read = std.mem.eql(u8, name, "read") or std.mem.eql(u8, name, "_read");
    if ((is_read and !slot.readable) or (!is_read and !slot.writable)) {
        failWindowsDescriptorCall(state, direct_return_rip, 9);
        return true;
    }
    if (requested == 0) {
        rt_parent.guestStateField(state, "regs").*.rax = 0;
        rt_parent.guestStateField(state, "windows_last_error").* = 0;
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (requested > std.math.maxInt(usize)) {
        failWindowsDescriptorCall(state, direct_return_rip, 22); // EINVAL
        return true;
    }
    const buffer_address = rt_parent.arg(state, 1, direct_return_rip);
    // Parallel execution forbids mutable guest slices. The read is staged in
    // host storage and copyToGuest performs the coordinated write below, so
    // validate its address through the non-borrowing output probe instead.
    const buffer_valid = if (is_read)
        rt_parent.guestRangeAvailable(state, buffer_address, requested)
    else
        state.guestMemoryConst(buffer_address, requested) != null;
    if (!buffer_valid) {
        failWindowsDescriptorCall(state, direct_return_rip, 14); // EFAULT
        return true;
    }
    const io = state.windows_host_io orelse {
        failWindowsDescriptorCall(state, direct_return_rip, 9);
        return true;
    };
    const transfer_bytes: usize = @intCast(requested);
    const buffer = state.allocator.alloc(u8, transfer_bytes) catch {
        failWindowsDescriptorCall(state, direct_return_rip, 12); // ENOMEM
        return true;
    };
    defer state.allocator.free(buffer);
    if (!is_read and !state.copyFromGuest(buffer, buffer_address)) {
        failWindowsDescriptorCall(state, direct_return_rip, 14); // EFAULT
        return true;
    }
    const file_offset_before_read = slot.offset;
    const completed: usize = if (is_read) blk: {
        const slices = [_][]u8{buffer};
        break :blk slot.file.?.readPositional(io, &slices, slot.offset) catch {
            failWindowsDescriptorCall(state, direct_return_rip, 5); // EIO
            return true;
        };
    } else blk: {
        if (slot.standard_stream != null and (fd == 1 or fd == 2)) {
            const GovernedState = @TypeOf(state.*);
            if (comptime @hasDecl(GovernedState, "writeWindowsGuestStandardOutput")) {
                break :blk state.writeWindowsGuestStandardOutput(slot.file.?.handle, fd, buffer);
            }
        }
        append_mode.beforeWrite(state, slot);
        path_text_trace.noteWindowsTextWriteIntegrity(state, slot, buffer);
        const slices = [_][]const u8{buffer};
        break :blk slot.file.?.writePositional(io, &slices, slot.offset) catch {
            failWindowsDescriptorCall(state, direct_return_rip, 5); // EIO
            return true;
        };
    };
    if (is_read and completed != 0 and !state.copyToGuest(buffer_address, buffer[0..completed])) {
        failWindowsDescriptorCall(state, direct_return_rip, 14); // EFAULT
        return true;
    }
    if (is_read) guest_compat.noteWindowsFileReadProvenance(state, slot, name, buffer_address, completed, file_offset_before_read);
    slot.offset +|= completed;
    if (is_read)
        state.windows_file_read_calls +|= 1
    else
        state.windows_file_write_calls +|= 1;
    if (!is_read and slot.standard_stream != null and (fd == 1 or fd == 2) and completed != 0) {
        const State = @TypeOf(state.*);
        if (comptime @hasDecl(State, "noteWindowsGuestOutput")) {
            state.noteWindowsGuestOutput(buffer[0..completed]);
        }
    }
    rt_parent.guestStateField(state, "windows_last_error").* = 0;
    rt_parent.guestStateField(state, "regs").*.rax = completed;
    if (slot.media_authorized and state.windows_media_io_trace_events < 16) {
        state.windows_media_io_trace_events += 1;
        const preview = buffer[0..@min(completed, @as(usize, 16))];
        rt_parent.log.info("Windows media descriptor transfer complete: name={s} fd={d} completed={d} offset={d} preview={any}", .{
            name,
            fd,
            completed,
            slot.offset,
            preview,
        });
    }
    if (state.diagnose_abi) {
        rt_parent.log.info("Windows descriptor I/O: name={s} fd={d} requested={d} completed={d} offset={d}", .{
            name,
            fd,
            requested,
            completed,
            slot.offset,
        });
    }
    rt_parent.finish(state, direct_return_rip);
    return true;
}

/// lseek64/_lseeki64 is the other half of libstdc++'s basic_file contract.
/// Keep the current offset in the Rosetta slot instead of relying on a host
/// descriptor cursor, since all reads and writes use positional I/O.
pub fn seekWindowsDescriptor(state: anytype, direct_return_rip: ?u64) bool {
    const fd: u32 = @truncate(rt_parent.arg(state, 0, direct_return_rip));
    const distance: i64 = @bitCast(rt_parent.arg(state, 1, direct_return_rip));
    const origin: u32 = @truncate(rt_parent.arg(state, 2, direct_return_rip));
    const slot = windowsStdioSlot(state, fd) orelse {
        failWindowsDescriptorCall(state, direct_return_rip, 9); // EBADF
        return true;
    };
    const io = state.windows_host_io orelse {
        failWindowsDescriptorCall(state, direct_return_rip, 9);
        return true;
    };
    const base: i64 = switch (origin) {
        0 => 0, // SEEK_SET
        1 => @intCast(slot.offset), // SEEK_CUR
        2 => blk: {
            const stat = slot.file.?.stat(io) catch {
                failWindowsDescriptorCall(state, direct_return_rip, 5);
                return true;
            };
            break :blk @intCast(stat.size);
        },
        else => {
            failWindowsDescriptorCall(state, direct_return_rip, 22); // EINVAL
            return true;
        },
    };
    const target = std.math.add(i64, base, distance) catch {
        failWindowsDescriptorCall(state, direct_return_rip, 22);
        return true;
    };
    if (target < 0) {
        failWindowsDescriptorCall(state, direct_return_rip, 22);
        return true;
    }
    slot.offset = @intCast(target);
    rt_parent.guestStateField(state, "windows_last_error").* = 0;
    rt_parent.guestStateField(state, "regs").*.rax = @bitCast(target);
    rt_parent.finish(state, direct_return_rip);
    return true;
}

pub fn lengthWindowsDescriptor(state: anytype, direct_return_rip: ?u64) bool {
    const fd: u32 = @truncate(rt_parent.arg(state, 0, direct_return_rip));
    const slot = windowsStdioSlot(state, fd) orelse {
        failWindowsDescriptorCall(state, direct_return_rip, 9); // EBADF
        return true;
    };
    const io = state.windows_host_io orelse {
        failWindowsDescriptorCall(state, direct_return_rip, 9);
        return true;
    };
    const stat = slot.file.?.stat(io) catch {
        failWindowsDescriptorCall(state, direct_return_rip, 5);
        return true;
    };
    rt_parent.guestStateField(state, "windows_last_error").* = 0;
    rt_parent.guestStateField(state, "regs").*.rax = @bitCast(@as(i64, @intCast(stat.size)));
    rt_parent.finish(state, direct_return_rip);
    return true;
}

pub fn openWindowsDescriptorAsStdio(state: anytype, direct_return_rip: ?u64) bool {
    const fd: u32 = @truncate(rt_parent.arg(state, 0, direct_return_rip));
    const slot = windowsStdioSlot(state, fd) orelse {
        failWindowsDescriptorCall(state, direct_return_rip, 9); // EBADF
        return true;
    };
    const mode = rt_parent.guestCString(state, rt_parent.arg(state, 1, direct_return_rip)) orelse {
        failWindowsDescriptorCall(state, direct_return_rip, 22); // EINVAL
        return true;
    };
    stdio_flush.applyMode(state, slot, mode);
    rt_parent.guestStateField(state, "windows_last_error").* = 0;
    rt_parent.guestStateField(state, "regs").*.rax = slot.guest_handle;
    rt_parent.finish(state, direct_return_rip);
    return true;
}

pub fn closeWindowsDescriptor(state: anytype, direct_return_rip: ?u64) bool {
    const fd: u32 = @truncate(rt_parent.arg(state, 0, direct_return_rip));
    const slot = windowsStdioSlot(state, fd) orelse {
        failWindowsDescriptorCall(state, direct_return_rip, 9); // EBADF
        return true;
    };
    const handle = slot.guest_handle;
    if (!file_table.closeWindowsFile(state, handle)) {
        failWindowsDescriptorCall(state, direct_return_rip, 5); // EIO
        return true;
    }
    rt_parent.guestStateField(state, "windows_last_error").* = 0;
    rt_parent.guestStateField(state, "regs").*.rax = 0;
    rt_parent.finish(state, direct_return_rip);
    return true;
}

pub fn setvbufWindowsStdio(state: anytype, direct_return_rip: ?u64) bool {
    // libstdc++ uses this to detach the C stdio buffer before it performs
    // descriptor I/O.  Rosetta's slot uses positional reads/writes, so there
    // is no host buffer to flush or replace.  The call still has to report
    // success: returning the generic zero stub would be indistinguishable
    // from success, but documenting the explicit contract here keeps future
    // buffering changes from accidentally invalidating the FILE*.
    rt_parent.guestStateField(state, "windows_last_error").* = 0;
    rt_parent.guestStateField(state, "regs").*.rax = 0;
    rt_parent.finish(state, direct_return_rip);
    return true;
}

pub fn queryWindowsStdioState(state: anytype, name: []const u8, direct_return_rip: ?u64) bool {
    const slot = file_table.windowsFileSlot(state, rt_parent.arg(state, 0, direct_return_rip)) orelse {
        file_table.failWindowsFileCall(state, direct_return_rip, 6); // ERROR_INVALID_HANDLE
        rt_parent.guestStateField(state, "regs").*.rax = 1;
        return true;
    };
    if (std.mem.eql(u8, name, "ferror")) {
        rt_parent.guestStateField(state, "regs").*.rax = 0;
    } else if (std.mem.eql(u8, name, "feof")) {
        const io = state.windows_host_io orelse unreachable;
        const at_end = if (slot.file.?.stat(io)) |stat| slot.offset >= stat.size else |_| false;
        rt_parent.guestStateField(state, "regs").*.rax = @intFromBool(at_end);
    } else {
        rt_parent.guestStateField(state, "regs").*.rax = std.math.maxInt(u32); // fgetc failure / EOF
        const io = state.windows_host_io orelse unreachable;
        var byte: [1]u8 = undefined;
        var slices = [_][]u8{byte[0..]};
        const completed = slot.file.?.readPositional(io, &slices, slot.offset) catch {
            file_table.failWindowsFileCall(state, direct_return_rip, 1117);
            return true;
        };
        if (completed != 0) {
            slot.offset += 1;
            state.windows_file_read_calls +|= 1;
            rt_parent.guestStateField(state, "regs").*.rax = byte[0];
        }
    }
    rt_parent.guestStateField(state, "windows_last_error").* = 0;
    rt_parent.finish(state, direct_return_rip);
    return true;
}

pub fn readWindowsStdioWide(state: anytype, direct_return_rip: ?u64) bool {
    const slot = file_table.windowsFileSlot(state, rt_parent.arg(state, 0, direct_return_rip)) orelse {
        rt_parent.guestStateField(state, "windows_last_error").* = 9; // EBADF / invalid CRT stream
        rt_parent.guestStateField(state, "regs").*.rax = std.math.maxInt(u32); // WEOF
        file_table.noteWindowsFileFailure(state);
        rt_parent.finish(state, direct_return_rip);
        return true;
    };
    if (!slot.readable) {
        rt_parent.guestStateField(state, "windows_last_error").* = 9;
        rt_parent.guestStateField(state, "regs").*.rax = std.math.maxInt(u32); // WEOF
        file_table.noteWindowsFileFailure(state);
        rt_parent.finish(state, direct_return_rip);
        return true;
    }

    // Xenia's Windows build uses UTF-8/ASCII configuration and diagnostic
    // streams. Read one byte without advancing past it on an I/O failure;
    // widening that byte is the deterministic C-locale behavior expected by
    // fgetwc for this bridge. A future locale layer can replace this helper
    // without changing the FILE* ownership contract.
    var byte: [1]u8 = undefined;
    const io = state.windows_host_io orelse unreachable;
    var slices = [_][]u8{byte[0..]};
    const completed = slot.file.?.readPositional(io, &slices, slot.offset) catch {
        file_table.failWindowsFileCall(state, direct_return_rip, 1117); // ERROR_IO_DEVICE
        rt_parent.guestStateField(state, "regs").*.rax = std.math.maxInt(u32);
        return true;
    };
    if (completed == 0) {
        rt_parent.guestStateField(state, "regs").*.rax = std.math.maxInt(u32); // WEOF
    } else {
        slot.offset +|= 1;
        state.windows_file_read_calls +|= 1;
        rt_parent.guestStateField(state, "regs").*.rax = byte[0];
    }
    rt_parent.guestStateField(state, "windows_last_error").* = 0;
    rt_parent.finish(state, direct_return_rip);
    return true;
}

/// Write a byte span through a FILE* slot, using streaming I/O for borrowed
/// stdin/stdout/stderr and positional I/O for ordinary guest-opened files.
/// The latter keeps the Windows current-file-pointer model deterministic;
/// the former cannot use pwrite because console/piped descriptors are
/// intentionally unseekable.
pub fn writeWindowsStdioBytes(
    state: anytype,
    slot: *@TypeOf(state.windows_files[0]),
    bytes: []const u8,
) ?usize {
    const io = state.windows_host_io orelse return null;
    const completed = if (slot.standard_stream != null) blk: {
        if (slot.stdio_fd == 1 or slot.stdio_fd == 2) {
            const GovernedState = @TypeOf(state.*);
            if (comptime @hasDecl(GovernedState, "writeWindowsGuestStandardOutput")) {
                break :blk state.writeWindowsGuestStandardOutput(slot.file.?.handle, slot.stdio_fd, bytes);
            }
        }
        var written: usize = 0;
        while (written < bytes.len) {
            const result = std.c.write(slot.file.?.handle, bytes.ptr + written, bytes.len - written);
            if (result < 0) return null;
            if (result == 0) break;
            written += @intCast(result);
        }
        break :blk written;
    } else blk: {
        append_mode.beforeWrite(state, slot);
        path_text_trace.noteWindowsTextWriteIntegrity(state, slot, bytes);
        const slices = [_][]const u8{bytes};
        break :blk slot.file.?.writePositional(io, &slices, slot.offset) catch return null;
    };
    slot.offset +|= completed;
    state.windows_file_write_calls +|= 1;
    if (slot.standard_stream != null and (slot.stdio_fd == 1 or slot.stdio_fd == 2) and completed != 0) {
        const State = @TypeOf(state.*);
        if (comptime @hasDecl(State, "noteWindowsGuestOutput")) {
            state.noteWindowsGuestOutput(bytes[0..completed]);
        }
    }
    return completed;
}

/// Complete the small character/string output family that shares the UCRT
/// FILE* contract.  These imports used to fall through to the generic
/// degraded zero-return path, so Xenia could silently lose diagnostics even
/// after its stream was valid.  Output is routed through the same borrowed
/// stream slots as fwrite and remains sparse in the Rosetta log.
pub fn writeWindowsStdio(state: anytype, name: []const u8, direct_return_rip: ?u64) bool {
    const string_output = std.mem.eql(u8, name, "fputs") or std.mem.eql(u8, name, "puts");
    const char_output = std.mem.eql(u8, name, "fputc") or
        std.mem.eql(u8, name, "putc") or
        std.mem.eql(u8, name, "putchar");
    const file_handle = if (std.mem.eql(u8, name, "fputs") or std.mem.eql(u8, name, "fputc") or std.mem.eql(u8, name, "putc"))
        rt_parent.arg(state, 1, direct_return_rip)
    else
        std_streams_console.installWindowsStandardStream(state, 1) orelse 0;
    const slot = file_table.windowsFileSlot(state, file_handle) orelse {
        if (state.diagnose_abi) rt_parent.log.info("Windows CRT output stream unresolved: api={s} FILE=0x{x} known=[0x{x},0x{x},0x{x}] caller=0x{x}", .{
            name,
            file_handle,
            state.windows_acrt_iob_storage[0],
            state.windows_acrt_iob_storage[1],
            state.windows_acrt_iob_storage[2],
            direct_return_rip orelse rt_parent.guestStateField(state, "regs").*.rip,
        });
        file_table.failWindowsFileCall(state, direct_return_rip, 6); // ERROR_INVALID_HANDLE
        return true;
    };
    if (!slot.writable) {
        file_table.failWindowsFileCall(state, direct_return_rip, 5); // ERROR_ACCESS_DENIED
        return true;
    }

    var one: [2]u8 = undefined;
    const bytes: []const u8 = if (string_output) blk: {
        const text = rt_parent.guestCString(state, rt_parent.arg(state, 0, direct_return_rip)) orelse {
            file_table.failWindowsFileCall(state, direct_return_rip, 998); // ERROR_NOACCESS
            return true;
        };
        if (std.mem.eql(u8, name, "puts")) {
            if (text.len + 1 > one.len) {
                // `puts` output can be longer than the small stack scratch;
                // its newline is emitted separately below.
                const completed = writeWindowsStdioBytes(state, slot, text) orelse {
                    file_table.failWindowsFileCall(state, direct_return_rip, 112);
                    return true;
                };
                const newline = writeWindowsStdioBytes(state, slot, "\n") orelse {
                    file_table.failWindowsFileCall(state, direct_return_rip, 112);
                    return true;
                };
                if (completed != text.len or newline != 1) {
                    file_table.failWindowsFileCall(state, direct_return_rip, 112);
                    return true;
                }
                rt_parent.guestStateField(state, "windows_last_error").* = 0;
                rt_parent.guestStateField(state, "regs").*.rax = 0;
                rt_parent.finish(state, direct_return_rip);
                return true;
            }
            @memcpy(one[0..text.len], text);
            one[text.len] = '\n';
            break :blk one[0 .. text.len + 1];
        }
        break :blk text;
    } else blk: {
        one[0] = @truncate(rt_parent.arg(state, 0, direct_return_rip));
        break :blk one[0..1];
    };
    const completed = writeWindowsStdioBytes(state, slot, bytes) orelse {
        file_table.failWindowsFileCall(state, direct_return_rip, 112); // write failure
        return true;
    };
    if (completed != bytes.len) {
        file_table.failWindowsFileCall(state, direct_return_rip, 112);
        return true;
    }
    rt_parent.guestStateField(state, "windows_last_error").* = 0;
    rt_parent.guestStateField(state, "regs").*.rax = if (char_output) @as(u64, one[0]) else 0;
    rt_parent.finish(state, direct_return_rip);
    return true;
}

pub fn transferWindowsStdio(state: anytype, name: []const u8, direct_return_rip: ?u64) bool {
    const size = rt_parent.arg(state, 1, direct_return_rip);
    const count = rt_parent.arg(state, 2, direct_return_rip);
    const total = std.math.mul(u64, size, count) catch {
        file_table.failWindowsFileCall(state, direct_return_rip, 87);
        return true;
    };
    const file_handle = rt_parent.arg(state, 3, direct_return_rip);
    const slot = file_table.windowsFileSlot(state, file_handle) orelse {
        file_table.failWindowsFileCall(state, direct_return_rip, 6); // ERROR_INVALID_HANDLE
        return true;
    };
    const is_read = std.mem.eql(u8, name, "fread");
    if ((is_read and !slot.readable) or (!is_read and !slot.writable)) {
        file_table.failWindowsFileCall(state, direct_return_rip, 5);
        return true;
    }
    if (size == 0 or total == 0) {
        rt_parent.guestStateField(state, "regs").*.rax = 0;
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    if (total > std.math.maxInt(usize)) {
        file_table.failWindowsFileCall(state, direct_return_rip, 87);
        return true;
    }
    const buffer_address = rt_parent.arg(state, 0, direct_return_rip);
    if (state.diagnose_abi) {
        rt_parent.log.info("Windows stdio transfer begin: name={s} buffer=0x{x} size={d} count={d} total={d} file=0x{x} readable={} writable={}", .{
            name,
            buffer_address,
            size,
            count,
            total,
            file_handle,
            slot.readable,
            slot.writable,
        });
    }
    // fread also stages its result before copyToGuest. A mutable guestMemory
    // probe always fails in parallel mode even when the destination is valid.
    const buffer_valid = if (is_read)
        rt_parent.guestRangeAvailable(state, buffer_address, total)
    else
        state.guestMemoryConst(buffer_address, total) != null;
    if (!buffer_valid) {
        file_table.failWindowsFileCall(state, direct_return_rip, 998);
        return true;
    }
    const transfer_bytes: usize = @intCast(total);
    const buffer = state.allocator.alloc(u8, transfer_bytes) catch {
        file_table.failWindowsFileCall(state, direct_return_rip, 8); // ERROR_NOT_ENOUGH_MEMORY
        return true;
    };
    defer state.allocator.free(buffer);
    if (!is_read and !state.copyFromGuest(buffer, buffer_address)) {
        file_table.failWindowsFileCall(state, direct_return_rip, 998);
        return true;
    }
    if (state.diagnose_abi) {
        const preview = if (is_read) &.{} else buffer[0..@min(buffer.len, 16)];
        rt_parent.log.info("Windows stdio transfer input: name={s} buffer=0x{x} preview={any}", .{
            name,
            buffer_address,
            preview,
        });
    }
    const io = state.windows_host_io orelse unreachable;
    const file_offset_before_read = slot.offset;
    const completed: usize = if (is_read) blk: {
        if (slot.standard_stream != null) {
            var read: usize = 0;
            while (read < buffer.len) {
                const result = std.c.read(slot.file.?.handle, buffer.ptr + read, buffer.len - read);
                if (result < 0) {
                    file_table.failWindowsFileCall(state, direct_return_rip, 1117);
                    return true;
                }
                if (result == 0) break;
                read += @intCast(result);
            }
            break :blk read;
        }
        const slices = [_][]u8{buffer};
        break :blk slot.file.?.readPositional(io, &slices, slot.offset) catch {
            file_table.failWindowsFileCall(state, direct_return_rip, 1117);
            return true;
        };
    } else blk: {
        if (slot.standard_stream != null) {
            if (slot.stdio_fd == 1 or slot.stdio_fd == 2) {
                const GovernedState = @TypeOf(state.*);
                if (comptime @hasDecl(GovernedState, "writeWindowsGuestStandardOutput")) {
                    break :blk state.writeWindowsGuestStandardOutput(slot.file.?.handle, slot.stdio_fd, buffer);
                }
            }
            var written: usize = 0;
            while (written < buffer.len) {
                const result = std.c.write(slot.file.?.handle, buffer.ptr + written, buffer.len - written);
                if (result < 0) {
                    file_table.failWindowsFileCall(state, direct_return_rip, 112);
                    return true;
                }
                if (result == 0) break;
                written += @intCast(result);
            }
            break :blk written;
        }
        append_mode.beforeWrite(state, slot);
        path_text_trace.noteWindowsTextWriteIntegrity(state, slot, buffer);
        const slices = [_][]const u8{buffer};
        break :blk slot.file.?.writePositional(io, &slices, slot.offset) catch {
            file_table.failWindowsFileCall(state, direct_return_rip, 112);
            return true;
        };
    };
    if (is_read and completed != 0 and !state.copyToGuest(buffer_address, buffer[0..completed])) {
        file_table.failWindowsFileCall(state, direct_return_rip, 998);
        return true;
    }
    if (is_read) guest_compat.noteWindowsFileReadProvenance(state, slot, name, buffer_address, completed, file_offset_before_read);
    slot.offset +|= completed;
    if (!is_read and completed != @as(usize, @intCast(total))) {
        // A short standard-stream write is the exact condition that sends
        // fmt::fwrite_all into its system_error reporter.  Keep it explicit
        // even when the host write returned no OS error, because silently
        // returning a short element count otherwise makes the later abort
        // look like a formatter defect.
        rt_parent.log.err("Windows stdio short write: name={s} FILE=0x{x} fd={d} requested={d} completed={d} standard={}", .{
            name,
            file_handle,
            slot.file.?.handle,
            total,
            completed,
            slot.standard_stream != null,
        });
    }
    state.windows_file_read_calls +|= if (is_read) 1 else 0;
    state.windows_file_write_calls +|= if (is_read) 0 else 1;
    if (!is_read and slot.standard_stream != null and
        (slot.stdio_fd == 1 or slot.stdio_fd == 2) and completed != 0)
    {
        const State = @TypeOf(state.*);
        if (comptime @hasDecl(State, "noteWindowsGuestOutput")) {
            state.noteWindowsGuestOutput(buffer[0..completed]);
        }
    }
    rt_parent.guestStateField(state, "windows_last_error").* = 0;
    rt_parent.guestStateField(state, "regs").*.rax = completed / @as(usize, @intCast(size));
    if (slot.media_authorized and state.windows_media_io_trace_events < 16) {
        state.windows_media_io_trace_events += 1;
        const preview = buffer[0..@min(completed, @as(usize, 16))];
        rt_parent.log.info("Windows media stdio transfer: name={s} file=0x{x} size={d} count={d} completed={d} offset={d} preview={any}", .{
            name,
            file_handle,
            size,
            count,
            completed,
            slot.offset,
            preview,
        });
    }
    if (state.diagnose_abi) {
        rt_parent.log.info("Windows stdio transfer complete: name={s} file=0x{x} completed={d} elements={d} offset={d}", .{
            name,
            file_handle,
            completed,
            rt_parent.guestStateField(state, "regs").*.rax,
            slot.offset,
        });
    }
    rt_parent.finish(state, direct_return_rip);
    return true;
}

pub fn seekWindowsStdio(state: anytype, direct_return_rip: ?u64) bool {
    const slot = file_table.windowsFileSlot(state, rt_parent.arg(state, 0, direct_return_rip)) orelse {
        rt_parent.guestStateField(state, "regs").*.rax = std.math.maxInt(u64);
        rt_parent.guestStateField(state, "windows_last_error").* = 6;
        file_table.noteWindowsFileFailure(state);
        rt_parent.finish(state, direct_return_rip);
        return true;
    };
    const distance: i64 = @bitCast(rt_parent.arg(state, 1, direct_return_rip));
    const origin: u32 = @truncate(rt_parent.arg(state, 2, direct_return_rip));
    const io = state.windows_host_io orelse unreachable;
    const base: i64 = switch (origin) {
        0 => 0,
        1 => @intCast(slot.offset),
        2 => blk: {
            const stat = slot.file.?.stat(io) catch {
                rt_parent.guestStateField(state, "regs").*.rax = std.math.maxInt(u64);
                rt_parent.guestStateField(state, "windows_last_error").* = 1117;
                file_table.noteWindowsFileFailure(state);
                rt_parent.finish(state, direct_return_rip);
                return true;
            };
            break :blk @intCast(stat.size);
        },
        else => {
            rt_parent.guestStateField(state, "regs").*.rax = std.math.maxInt(u64);
            rt_parent.guestStateField(state, "windows_last_error").* = 22; // EINVAL / CRT invalid parameter
            file_table.noteWindowsFileFailure(state);
            rt_parent.finish(state, direct_return_rip);
            return true;
        },
    };
    const target = std.math.add(i64, base, distance) catch {
        rt_parent.guestStateField(state, "regs").*.rax = std.math.maxInt(u64);
        rt_parent.guestStateField(state, "windows_last_error").* = 22;
        file_table.noteWindowsFileFailure(state);
        rt_parent.finish(state, direct_return_rip);
        return true;
    };
    if (target < 0) {
        rt_parent.guestStateField(state, "regs").*.rax = std.math.maxInt(u64);
        rt_parent.guestStateField(state, "windows_last_error").* = 22;
        file_table.noteWindowsFileFailure(state);
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    slot.offset = @intCast(target);
    rt_parent.guestStateField(state, "regs").*.rax = 0;
    rt_parent.guestStateField(state, "windows_last_error").* = 0;
    rt_parent.finish(state, direct_return_rip);
    return true;
}

pub fn flushWindowsStdio(state: anytype, direct_return_rip: ?u64) bool {
    return stdio_flush.call(state, direct_return_rip, rt_parent._core_import_api);
}

pub fn stdioFileInfo(state: anytype, name: []const u8, direct_return_rip: ?u64) bool {
    const slot = file_table.windowsFileSlot(state, rt_parent.arg(state, 0, direct_return_rip)) orelse {
        rt_parent.guestStateField(state, "regs").*.rax = std.math.maxInt(u64);
        rt_parent.guestStateField(state, "windows_last_error").* = 6;
        file_table.noteWindowsFileFailure(state);
        rt_parent.finish(state, direct_return_rip);
        return true;
    };
    if (std.mem.eql(u8, name, "_fileno")) {
        rt_parent.guestStateField(state, "regs").*.rax = slot.stdio_fd;
    } else {
        rt_parent.guestStateField(state, "regs").*.rax = slot.offset;
    }
    rt_parent.finish(state, direct_return_rip);
    return true;
}

pub fn truncateWindowsStdio(state: anytype, direct_return_rip: ?u64) bool {
    const slot = windowsStdioSlot(state, @truncate(rt_parent.arg(state, 0, direct_return_rip))) orelse {
        rt_parent.guestStateField(state, "windows_last_error").* = 9; // EBADF
        rt_parent.guestStateField(state, "regs").*.rax = 9;
        file_table.noteWindowsFileFailure(state);
        rt_parent.finish(state, direct_return_rip);
        return true;
    };
    const length: i64 = @bitCast(rt_parent.arg(state, 1, direct_return_rip));
    if (length < 0 or !slot.writable) {
        rt_parent.guestStateField(state, "windows_last_error").* = 22;
        rt_parent.guestStateField(state, "regs").*.rax = if (length < 0) 22 else 13;
        file_table.noteWindowsFileFailure(state);
        rt_parent.finish(state, direct_return_rip);
        return true;
    }
    const io = state.windows_host_io orelse unreachable;
    slot.file.?.setLength(io, @intCast(length)) catch {
        rt_parent.guestStateField(state, "windows_last_error").* = 5;
        rt_parent.guestStateField(state, "regs").*.rax = 5;
        file_table.noteWindowsFileFailure(state);
        rt_parent.finish(state, direct_return_rip);
        return true;
    };
    rt_parent.guestStateField(state, "regs").*.rax = 0;
    rt_parent.guestStateField(state, "windows_last_error").* = 0;
    rt_parent.finish(state, direct_return_rip);
    return true;
}
