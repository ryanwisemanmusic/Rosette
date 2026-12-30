//! Guest compatibility answers and C++ exception observation.

const rt_parent = @import("../../windows_runtime.zig");
const std = @import("std");
const tso_memory = @import("tso_memory");
const utf8_codec = @import("utf8_codec");

pub fn tryGuestCompatibility(state: anytype) bool {
    const State = @TypeOf(state.*);
    if (comptime @hasDecl(State, "lockWindowsRuntime")) {
        var runtime_guard = lockForDispatch(state);
        defer runtime_guard.unlock();
        return tryGuestCompatibilityUnlocked(state);
    }
    return tryGuestCompatibilityUnlocked(state);
}

/// The runtime lock an entry wrapper takes: a dispatch level, which only
/// routes the call into its handler, so a handler that must block (an empty
/// `GetMessage`) may let the lock go. A state without the distinction takes
/// its ordinary lock.
pub fn lockForDispatch(state: anytype) @TypeOf(state.lockWindowsRuntime()) {
    const State = @TypeOf(state.*);
    if (comptime @hasDecl(State, "lockWindowsRuntimeForDispatch")) return state.lockWindowsRuntimeForDispatch();
    return state.lockWindowsRuntime();
}

pub fn tryGuestCompatibilityUnlocked(state: anytype) bool {
    const State = @TypeOf(state.*);
    const prior_coordinated_access = tso_memory.setCoordinatedGuestAccess(if (comptime @hasField(State, "parallel_guest_execution")) state.parallel_guest_execution else false);
    defer _ = tso_memory.setCoordinatedGuestAccess(prior_coordinated_access);
    if (comptime @hasField(State, "allocator")) {
        var arena = std.heap.ArenaAllocator.init(state.allocator);
        const previous_allocator = rt_parent.guest_snapshot_allocator;
        rt_parent.guest_snapshot_allocator = arena.allocator();
        defer {
            rt_parent.guest_snapshot_allocator = previous_allocator;
            arena.deinit();
        }
        return tryGuestCompatibilityImpl(state);
    }
    return tryGuestCompatibilityImpl(state);
}

pub fn tryGuestCompatibilityImpl(state: anytype) bool {
    if (!state.windows_runtime_enabled) return false;

    // Xenia's Windows PE often links MinGW's pthread implementation into the
    // image.  Those routines do not pass through the import dispatcher, and
    // their semaphore loop cannot block the single Rosetta host thread.  The
    // PE intake publishes signature-discovered entry points so this remains
    // valid when a rebuilt image moves the routines.
    const State = @TypeOf(state.*);
    if (comptime @hasField(State, "windows_cxa_throw_entry") and
        @hasDecl(State, "noteWindowsCxaThrowObserved") and
        @hasDecl(State, "noteWindowsInvalidUtf8Throw"))
    {
        if (state.windows_cxa_throw_entry) |entry| {
            if (rt_parent.guestStateField(state, "regs").*.rip == entry) {
                observeWindowsCxaThrow(state);
                // The observer does not consume the exception. Let the
                // original guest __cxa_throw body run at this same address.
                return false;
            }
        }
    }
    if (comptime @hasField(State, "windows_codecvt_in_entry")) {
        if (tryUtf8Utf16CodecvtIn(state)) return true;
    }
    if (comptime @hasField(State, "windows_utf8_count_entry")) {
        if (state.windows_utf8_count_entry) |entry| {
            if (rt_parent.guestStateField(state, "regs").*.rip == entry) {
                observeXeniaUtf8Count(state);
                // This boundary is diagnostic-only. Returning false lets the
                // interpreter execute Xenia's original function body.
                return false;
            }
        }
    }
    if (comptime @hasField(State, "windows_pthread_cond_wait_entry") and
        @hasDecl(State, "waitWindowsGuestCondition"))
    {
        const use_native_condition = if (comptime @hasField(State, "windows_pthread_cond_native"))
            state.windows_pthread_cond_native
        else
            false;
        if (!use_native_condition) if (state.windows_pthread_cond_wait_entry) |entry| {
            if (rt_parent.guestStateField(state, "regs").*.rip == entry) {
                const result = state.waitWindowsGuestCondition(rt_parent.guestStateField(state, "regs").*.rcx, rt_parent.guestStateField(state, "regs").*.rdx);
                state.windows_condition_hook_events +|= 1;
                if (state.trace_windows_conditions and
                    (state.windows_condition_hook_events <= 8 or
                        (state.windows_condition_hook_events & (state.windows_condition_hook_events - 1)) == 0))
                {
                    rt_parent.log.info("PE64 condition hook: wait condition=0x{x} mutex=0x{x} result={s} thread=0x{x} step={d} blocked={d} unblocked={d}", .{
                        rt_parent.guestStateField(state, "regs").*.rcx,
                        rt_parent.guestStateField(state, "regs").*.rdx,
                        @tagName(result),
                        rt_parent.guestStateField(state, "active_guest_thread").*,
                        state.executed_steps,
                        state.windows_thread_blocks,
                        state.windows_thread_unblocks,
                    });
                }
                switch (result) {
                    .blocked => return true,
                    // Relock is offered only to the native pthread shim.
                    .resumed, .invalid, .relock => {
                        rt_parent.completeGuestConditionCall(state);
                        return true;
                    },
                }
            }
        };
    }
    if (comptime @hasField(State, "windows_pthread_cond_signal_entry") and
        @hasDecl(State, "signalWindowsGuestCondition"))
    {
        const use_native_condition = if (comptime @hasField(State, "windows_pthread_cond_native"))
            state.windows_pthread_cond_native
        else
            false;
        if (!use_native_condition) if (state.windows_pthread_cond_signal_entry) |entry| {
            if (rt_parent.guestStateField(state, "regs").*.rip == entry) {
                const woken = state.signalWindowsGuestCondition(rt_parent.guestStateField(state, "regs").*.rcx, false);
                state.windows_condition_hook_events +|= 1;
                if (state.trace_windows_conditions and
                    (state.windows_condition_hook_events <= 8 or
                        (state.windows_condition_hook_events & (state.windows_condition_hook_events - 1)) == 0))
                {
                    rt_parent.log.info("PE64 condition hook: signal condition=0x{x} woken={d} thread=0x{x} step={d}", .{
                        rt_parent.guestStateField(state, "regs").*.rcx,
                        woken,
                        rt_parent.guestStateField(state, "active_guest_thread").*,
                        state.executed_steps,
                    });
                }
                rt_parent.completeGuestConditionCall(state);
                return true;
            }
        };
    }
    if (comptime @hasField(State, "windows_pthread_cond_broadcast_entry") and
        @hasDecl(State, "signalWindowsGuestCondition"))
    {
        const use_native_condition = if (comptime @hasField(State, "windows_pthread_cond_native"))
            state.windows_pthread_cond_native
        else
            false;
        if (!use_native_condition) if (state.windows_pthread_cond_broadcast_entry) |entry| {
            if (rt_parent.guestStateField(state, "regs").*.rip == entry) {
                const woken = state.signalWindowsGuestCondition(rt_parent.guestStateField(state, "regs").*.rcx, true);
                state.windows_condition_hook_events +|= 1;
                if (state.trace_windows_conditions and
                    (state.windows_condition_hook_events <= 8 or
                        (state.windows_condition_hook_events & (state.windows_condition_hook_events - 1)) == 0))
                {
                    rt_parent.log.info("PE64 condition hook: broadcast condition=0x{x} woken={d} thread=0x{x} step={d}", .{
                        rt_parent.guestStateField(state, "regs").*.rcx,
                        woken,
                        rt_parent.guestStateField(state, "active_guest_thread").*,
                        state.executed_steps,
                    });
                }
                rt_parent.completeGuestConditionCall(state);
                return true;
            }
        };
    }

    const entry = state.windows_utf8_find_any_of_entry orelse return false;
    if (rt_parent.guestStateField(state, "regs").*.rip != entry) return false;

    const needle_view = rt_parent.guestStateField(state, "regs").*.rdx;
    if (state.guestMemoryConst(needle_view, 16) == null) return false;
    const needle_length = state.read64(needle_view);
    if (needle_length != 0) return false;

    const return_rip = state.read64(rt_parent.guestStateField(state, "regs").*.rsp);
    if (return_rip == 0 or state.addrToOffset(return_rip) == null) return false;

    // This runs at the function entry, before the guest prologue has pushed
    // callee-saved registers or reserved its local frame.
    rt_parent.guestStateField(state, "regs").*.rax = std.math.maxInt(u64);
    rt_parent.guestStateField(state, "regs").*.rsp +|= 8;
    rt_parent.guestStateField(state, "regs").*.rip = return_rip;
    state.windows_guest_compatibility_events +|= 1;
    // This is a recognized, deterministic compatibility repair. Keep the
    // first few observations and then emit only powers of two so a title
    // repeatedly taking the same path cannot drown out graphics milestones or
    // the eventual fault in either the terminal or the detailed run log.
    const event = state.windows_guest_compatibility_events;
    if (event <= 3 or (event & (event - 1)) == 0) {
        rt_parent.log.info("Windows guest compatibility: empty UTF-8 character set -> npos entry=0x{x} return=0x{x} events={d}", .{
            entry,
            return_rip,
            event,
        });
    }
    return true;
}

pub const InvalidUtf8GuestByte = struct {
    offset: u64,
    byte: u8,
};

pub fn invalidUtf8GuestByte(state: anytype, data_address: u64, length: u64) ?InvalidUtf8GuestByte {
    var offset: u64 = 0;
    var bytes: [4]u8 = undefined;
    while (offset < length) {
        const available: usize = @intCast(@min(length - offset, 4));
        for (0..available) |index| {
            bytes[index] = state.read8(data_address +| offset +| @as(u64, @intCast(index)));
        }
        switch (utf8_codec.decodeOne(bytes[0..available], 0)) {
            .scalar => |scalar| offset += scalar.byte_length,
            .incomplete => return .{ .offset = offset, .byte = bytes[0] },
            .invalid => |bad_offset| {
                const bad_index: usize = @intCast(bad_offset);
                return .{ .offset = offset +| @as(u64, @intCast(bad_offset)), .byte = bytes[bad_index] };
            },
        }
    }
    return null;
}

pub fn observeXeniaUtf8Count(state: anytype) void {
    const State = @TypeOf(state.*);
    const call_number = if (comptime @hasDecl(State, "noteWindowsUtf8CountObserved"))
        state.noteWindowsUtf8CountObserved()
    else
        0;

    const regs = &rt_parent.guestStateField(state, "regs").*;
    const view_address = regs.rcx;
    const caller = if (state.guestMemoryConst(regs.rsp, 8) != null) state.read64(regs.rsp) else 0;
    var caller_storage: [256]u8 = undefined;
    const caller_text = if (caller == 0) "<unknown caller>" else state.describeGuestAddressOrUnnamed(caller, &caller_storage);
    if (view_address == 0 or state.guestMemoryConst(view_address, 16) == null) {
        if (call_number <= 8) {
            rt_parent.log.info("PE64 XENIA UTF-8 COUNT INPUT: call={d} view=0x{x} view_readable=false result=unreadable caller=0x{x} ({s}) step={d}", .{
                call_number,
                view_address,
                caller,
                caller_text,
                state.executed_steps,
            });
        }
        return;
    }
    // This PE uses the MinGW string_view object layout {length, data}.
    // Keep both raw words in diagnostics: interpreting this as {data,
    // length} turns a small length into a multi-gigabyte scan and hides the
    // exact malformed input we are trying to locate.
    const view_word0 = state.read64(view_address);
    const view_word1 = state.read64(view_address +| 8);
    const length = view_word0;
    const data_address = view_word1;
    // Configuration values and generated lines are small. Refuse an
    // unbounded diagnostic scan rather than letting corrupt view metadata
    // turn this observer into a source of extra work.
    if (length == 0 or length > 65_536 or data_address == 0) {
        if (call_number <= 8) {
            rt_parent.log.info("PE64 XENIA UTF-8 COUNT INPUT: call={d} view=0x{x} layout=length-data raw_words=[0x{x},0x{x}] data=0x{x} length={d} view_readable=true result={s} caller=0x{x} ({s}) step={d}", .{
                call_number,
                view_address,
                view_word0,
                view_word1,
                data_address,
                length,
                if (data_address == 0) "null-data" else if (length == 0) "empty" else "length-limit",
                caller,
                caller_text,
                state.executed_steps,
            });
        }
        return;
    }
    if (state.guestMemoryConst(data_address, length) == null) {
        if (call_number <= 8) {
            rt_parent.log.info("PE64 XENIA UTF-8 COUNT INPUT: call={d} view=0x{x} layout=length-data raw_words=[0x{x},0x{x}] data=0x{x} length={d} view_readable=true data_readable=false result=unreadable caller=0x{x} ({s}) step={d}", .{
                call_number,
                view_address,
                view_word0,
                view_word1,
                data_address,
                length,
                caller,
                caller_text,
                state.executed_steps,
            });
        }
        return;
    }

    const invalid = invalidUtf8GuestByte(state, data_address, length);
    if (call_number <= 8) {
        rt_parent.log.info("PE64 XENIA UTF-8 COUNT INPUT: call={d} view=0x{x} layout=length-data raw_words=[0x{x},0x{x}] data=0x{x} length={d} data_readable=true result={s} invalid_offset={d} invalid_byte=0x{x} caller=0x{x} ({s}) step={d}; the observer scans the entry snapshot then executes the original guest counter", .{
            call_number,
            view_address,
            view_word0,
            view_word1,
            data_address,
            length,
            if (invalid == null) "valid" else "malformed",
            if (invalid) |bad| bad.offset else 0,
            if (invalid) |bad| bad.byte else 0,
            caller,
            caller_text,
            state.executed_steps,
        });
    }
    const bad = invalid orelse return;
    if (comptime @hasDecl(State, "noteWindowsUtf8CountInvalidInput")) {
        state.noteWindowsUtf8CountInvalidInput(
            call_number,
            view_address,
            view_word0,
            view_word1,
            data_address,
            length,
            bad.offset,
            bad.byte,
            caller,
            regs.rsp,
        );
    }
}

/// Inspect only the Itanium C++ `utf8::invalid_utf8` exception at the exact
/// loader-discovered throw boundary. The RSP+0x38 word is reported as a
/// candidate only: the live exception path does not establish that it is a
/// saved RSI slot. A cursor is selected only when its dereferenced byte
/// matches the exception payload.
pub fn isUtf8NextSymbol(description: []const u8) bool {
    const prefix = "utf8::next";
    if (!std.mem.startsWith(u8, description, prefix)) return false;
    if (description.len == prefix.len) return true;
    // The PE symbol resolver may retain the template specialization
    // (`utf8::next<char const*>`) or collapse it to the unspecialized name
    // (`utf8::next+0x69`). Both identify the same throw frame.
    return description[prefix.len] == '<' or description[prefix.len] == '+';
}

pub fn shouldLogCxxThrowDetail(event: u64) bool {
    return event <= 8 or (event != 0 and (event & (event - 1)) == 0);
}

pub fn observeWindowsCxaThrow(state: anytype) void {
    state.noteWindowsCxaThrowObserved();
    const State = @TypeOf(state.*);
    const regs = &rt_parent.guestStateField(state, "regs").*;
    const thrown_object = regs.rcx;
    const type_info = regs.rdx;
    const event = if (comptime @hasField(State, "windows_cxa_throw_events")) state.windows_cxa_throw_events else 0;
    const type_info_readable = type_info != 0 and state.guestMemoryConst(type_info, 16) != null;
    const type_name_address = if (type_info_readable) state.read64(type_info +| 8) else 0;
    const type_name = if (type_name_address != 0) rt_parent.guestCString(state, type_name_address) else null;
    const throw_return = if (regs.rsp != 0 and state.guestMemoryConst(regs.rsp, 8) != null) state.read64(regs.rsp) else 0;

    // C++ exceptions are not themselves the root cause; record the original
    // guest throw site and object before MinGW forwards them through
    // RaiseException. A bounded raw snapshot is useful for exception types
    // whose ABI layout Rosetta has not modeled yet (including
    // filesystem_error's paths and error_code).
    if (shouldLogCxxThrowDetail(event)) {
        var object_words: [32]u64 = @splat(0);
        var object_word_count: usize = 0;
        while (object_word_count < object_words.len and thrown_object != 0) : (object_word_count += 1) {
            const address = thrown_object +| @as(u64, @intCast(object_word_count * 8));
            if (state.guestMemoryConst(address, 8) == null) break;
            object_words[object_word_count] = state.read64(address);
        }
        var stack_words: [12]u64 = @splat(0);
        var stack_word_count: usize = 0;
        while (stack_word_count < stack_words.len and regs.rsp != 0) : (stack_word_count += 1) {
            const address = regs.rsp +| @as(u64, @intCast(stack_word_count * 8));
            if (state.guestMemoryConst(address, 8) == null) break;
            stack_words[stack_word_count] = state.read64(address);
        }
        var site_storage: [256]u8 = undefined;
        const site_text = if (throw_return != 0)
            state.describeGuestAddressOrUnnamed(throw_return, &site_storage)
        else
            "<unresolved throw site>";
        const active_thread = if (comptime @hasField(State, "active_guest_thread")) rt_parent.guestStateField(state, "active_guest_thread").* else 0;
        const thread_slot = if (comptime @hasField(State, "windows_active_guest_thread_slot")) rt_parent.guestStateField(state, "windows_active_guest_thread_slot").* else null;
        const current_rip = regs.rip;
        var rip_storage: [256]u8 = undefined;
        const rip_text = if (current_rip != 0)
            state.describeGuestAddressOrUnnamed(current_rip, &rip_storage)
        else
            "<unresolved __cxa_throw entry>";
        rt_parent.log.warn("PE64 C++ THROW CAPTURE: event={d} entry=0x{x} ({s}) type={s} type_info=0x{x} object=0x{x} destructor=0x{x} throw_return=0x{x} ({s}) thread=0x{x} slot={any} rip=0x{x} rsp=0x{x} regs(rax/rcx/rdx/rsi/rdi/r8/r9/r12/r13)={x}/{x}/{x}/{x}/{x}/{x}/{x}/{x}/{x}; details emit for first eight throws then powers of two", .{
            event,
            current_rip,
            rip_text,
            type_name orelse "<unreadable type name>",
            type_info,
            thrown_object,
            regs.r8,
            throw_return,
            site_text,
            active_thread,
            thread_slot,
            current_rip,
            regs.rsp,
            regs.rax,
            regs.rcx,
            regs.rdx,
            regs.rsi,
            regs.rdi,
            regs.r8,
            regs.r9,
            regs.r12,
            regs.r13,
        });
        rt_parent.log.info("PE64 C++ THROW MEMORY: object_words={d}:{any} stack_words={d}:{any}; bounded guest snapshots only, addresses are guest virtual addresses", .{
            object_word_count,
            object_words[0..object_word_count],
            stack_word_count,
            stack_words[0..stack_word_count],
        });
        if (type_name) |name| {
            if (std.mem.indexOf(u8, name, "filesystem_error") != null and thrown_object != 0) {
                const message_pointer = if (object_word_count > 1) object_words[1] else 0;
                const message = if (message_pointer != 0) rt_parent.guestCString(state, message_pointer) orelse "<unreadable>" else "<unavailable>";
                rt_parent.log.warn("PE64 C++ FILESYSTEM ERROR CAPTURE: object=0x{x} message_ptr=0x{x} message='{s}' raw_fields(after_vptr)={any}; inspect throw_return for the filesystem operation that supplied the error_code", .{
                    thrown_object,
                    message_pointer,
                    message,
                    if (object_word_count > 1) object_words[1..object_word_count] else &.{},
                });
            }
        }
    }

    const name = type_name orelse return;
    if (std.mem.indexOf(u8, name, "invalid_utf8") == null) return;

    const invalid_octet = if (state.guestMemoryConst(thrown_object +| 8, 1) != null)
        state.read8(thrown_object +| 8)
    else
        0;
    // The return PC is inside utf8::next after the call to __cxa_throw and
    // keeps the function attribution exact in the PE symbol table.
    const throw_site = throw_return;
    var throw_site_storage: [256]u8 = undefined;
    const throw_site_text = if (throw_site != 0)
        state.describeGuestAddressOrUnnamed(throw_site, &throw_site_storage)
    else
        "<unresolved throw site>";
    const from_utf8_next = isUtf8NextSymbol(throw_site_text);

    var iterator_ref: u64 = 0;
    var source_address: u64 = 0;
    var source_byte: u8 = 0;
    var source_readable = false;
    var iterator_ref_consistent = false;
    var saved_rsi_readable = false;
    var saved_rsi: u64 = 0;
    var saved_source_address: u64 = 0;
    var saved_source_byte: u8 = 0;
    var saved_source_readable = false;
    var saved_source_matches = false;
    var live_source_address: u64 = 0;
    var live_source_byte: u8 = 0;
    var live_source_readable = false;
    var live_source_matches = false;
    var consumer: u64 = 0;
    if (from_utf8_next) {
        const saved_rsi_address = regs.rsp +| 0x38;
        saved_rsi_readable = state.guestMemoryConst(saved_rsi_address, 8) != null;
        if (saved_rsi_readable) saved_rsi = state.read64(saved_rsi_address);

        if (saved_rsi != 0 and state.guestMemoryConst(saved_rsi, 8) != null) {
            saved_source_address = state.read64(saved_rsi);
            saved_source_readable = saved_source_address != 0 and state.guestMemoryConst(saved_source_address, 1) != null;
            if (saved_source_readable) saved_source_byte = state.read8(saved_source_address);
            saved_source_matches = saved_source_readable and saved_source_byte == invalid_octet;
        }
        if (regs.rsi != 0 and state.guestMemoryConst(regs.rsi, 8) != null) {
            live_source_address = state.read64(regs.rsi);
            live_source_readable = live_source_address != 0 and state.guestMemoryConst(live_source_address, 1) != null;
            if (live_source_readable) live_source_byte = state.read8(live_source_address);
            live_source_matches = live_source_readable and live_source_byte == invalid_octet;
        }
        iterator_ref_consistent = saved_rsi_readable and saved_rsi == regs.rsi;

        // The frame word is a candidate, not a proven saved-register slot.
        // In particular, recent run evidence had a nonmatching value here
        // while live RSI dereferenced to the exact thrown octet. Do not report
        // an arbitrary readable pointer as the source when neither candidate
        // matches the exception payload.
        if (saved_source_matches) {
            iterator_ref = saved_rsi;
            source_address = saved_source_address;
            source_byte = saved_source_byte;
            source_readable = true;
        } else if (live_source_matches) {
            iterator_ref = regs.rsi;
            source_address = live_source_address;
            source_byte = live_source_byte;
            source_readable = true;
        }
        const consumer_return_address = regs.rsp +| 0x40;
        if (state.guestMemoryConst(consumer_return_address, 8) != null) {
            consumer = state.read64(consumer_return_address);
        }
    }
    state.noteWindowsInvalidUtf8Throw(
        thrown_object,
        name,
        invalid_octet,
        throw_site,
        iterator_ref,
        source_address,
        source_readable,
        source_byte,
        source_readable and source_byte == invalid_octet,
        consumer,
        iterator_ref_consistent,
        regs.rsi,
        regs.rsp +| 0x38,
        saved_rsi_readable,
        saved_rsi,
        saved_source_address,
        saved_source_readable,
        saved_source_byte,
        saved_source_matches,
        live_source_address,
        live_source_readable,
        live_source_byte,
        live_source_matches,
    );
}

pub fn noteWindowsFileReadProvenance(
    state: anytype,
    slot: anytype,
    api: []const u8,
    guest_start: u64,
    byte_count: usize,
    file_offset: u64,
) void {
    if (byte_count == 0) return;
    const State = @TypeOf(state.*);
    const Slot = @TypeOf(slot.*);
    if (comptime @hasDecl(State, "noteWindowsFileReadProvenance") and @hasDecl(Slot, "pathText")) {
        state.noteWindowsFileReadProvenance(
            guest_start,
            @intCast(byte_count),
            file_offset,
            api,
            slot.pathText(),
        );
    }
}

pub const CodecvtResult = enum(u8) { ok = 0, partial = 1, failure = 2 };

/// Rosetta-side implementation of MinGW/libstdc++'s
/// `codecvt_utf8_utf16<wchar_t>::do_in` boundary. The run log reaches this
/// routine with the valid ASCII source `portable.txt`, but the guest's own
/// codecvt returns `error` and turns that into a filesystem_error before
/// window creation. The PE loader arms this only for the exact COFF symbol;
/// all pointers remain guest addresses and conversion follows the codecvt
/// result and next-pointer rules.
pub fn tryUtf8Utf16CodecvtIn(state: anytype) bool {
    const entry = state.windows_codecvt_in_entry orelse return false;
    const regs = rt_parent.guestStateField(state, "regs");
    if (regs.*.rip != entry) return false;

    const stack = regs.*.rsp;
    if (stack > std.math.maxInt(u64) - 0x48 or state.guestMemoryConst(stack, 0x48) == null) return false;
    const return_rip = state.read64(stack);
    if (return_rip == 0 or state.addrToOffset(return_rip) == null) return false;

    // Microsoft x64 ABI: arguments five through eight are at RSP+0x28 ..
    // RSP+0x40 after the return address and 32-byte home area.
    const from_next_ref = state.read64(stack + 0x28);
    const to = state.read64(stack + 0x30);
    const to_end = state.read64(stack + 0x38);
    const to_next_ref = state.read64(stack + 0x40);
    if (from_next_ref == 0 or to_next_ref == 0 or
        !rt_parent.guestRangeAvailable(state, from_next_ref, 8) or !rt_parent.guestRangeAvailable(state, to_next_ref, 8))
    {
        return false;
    }

    const from = regs.*.r8;
    const from_end = regs.*.r9;
    if (from_end < from or to_end < to) return false;
    if (regs.*.rdx == 0 or !rt_parent.guestRangeAvailable(state, regs.*.rdx, 4)) return false;
    const input_length = from_end - from;
    var input: []const u8 = &.{};
    if (input_length != 0) input = state.guestMemoryConst(from, input_length) orelse return false;

    const output_bytes = to_end - to;
    if (output_bytes != 0 and !rt_parent.guestRangeAvailable(state, to, output_bytes)) return false;
    const output_capacity: usize = @intCast(output_bytes / 2);
    const facet = regs.*.rcx;
    if (facet == 0 or state.guestMemoryConst(facet, 0x20) == null) return false;
    // MinGW's facet stores `_Maxcode` and `codecvt_mode` at these offsets.
    const max_code_point = state.read32(facet + 0x18);
    const mode = state.read32(facet + 0x1c);

    var input_offset: usize = 0;
    if ((mode & 0x4) != 0 and input.len >= 3 and
        input[0] == 0xef and input[1] == 0xbb and input[2] == 0xbf)
    {
        input_offset = 3;
    }

    var output_units: usize = 0;
    var result: CodecvtResult = .ok;
    while (input_offset < input.len) {
        const scalar = switch (utf8_codec.decodeOne(input, input_offset)) {
            .scalar => |value| value,
            .incomplete => {
                result = .partial;
                break;
            },
            .invalid => {
                result = .failure;
                break;
            },
        };
        const code_point = scalar.code_point;
        if (code_point > max_code_point) {
            result = .failure;
            break;
        }

        const needed_units: usize = if (code_point > 0xffff) 2 else 1;
        if (needed_units > output_capacity -| output_units) {
            result = .partial;
            break;
        }

        if (code_point <= 0xffff) {
            state.write16(to + @as(u64, @intCast(output_units * 2)), @intCast(code_point));
        } else {
            const adjusted = code_point - 0x10000;
            state.write16(to + @as(u64, @intCast(output_units * 2)), @intCast(0xd800 + (adjusted >> 10)));
            state.write16(to + @as(u64, @intCast((output_units + 1) * 2)), @intCast(0xdc00 + (adjusted & 0x3ff)));
        }
        output_units += needed_units;
        input_offset += scalar.byte_length;
    }

    const from_next = from + @as(u64, @intCast(input_offset));
    const to_next = to + @as(u64, @intCast(output_units * 2));
    state.write64(from_next_ref, from_next);
    state.write64(to_next_ref, to_next);
    regs.*.rax = @intFromEnum(result);
    regs.*.rsp = stack + 8;
    regs.*.rip = return_rip;

    state.windows_codecvt_in_events +|= 1;
    const event = state.windows_codecvt_in_events;
    if (event <= 3 or (event & (event - 1)) == 0) {
        rt_parent.log.info("Windows guest compatibility: UTF-8 to UTF-16 codecvt result={s} input_bytes={d} output_units={d} entry=0x{x} events={d}", .{
            @tagName(result),
            input_offset,
            output_units,
            entry,
            event,
        });
    }
    return true;
}
