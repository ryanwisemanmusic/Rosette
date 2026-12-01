//! Bounded x86 PE32 structured-exception dispatch for the raw guest executor.
//!
//! Exception records, CONTEXT32 data, handler arguments, and unwind chains are
//! all guest addresses. Handler code runs through the same raw decoder as the
//! application. This is deliberately limited to the legacy FS:[0] chain used
//! by 32-bit Windows; it does not synthesize host exceptions or run host code.

const std = @import("std");
const Executor = @import("../instruction_operations.zig").Executor;
const reg_map = @import("../register_mapping.zig");
const heap = @import("../heap/runtime.zig");

pub const Step = *const fn (*Executor) bool;

const exception_record_size: u32 = 0x50;
const context32_size: u32 = 0x2CC;
const dispatcher_context_size: u32 = 0x40;
const scratch_size: u32 = exception_record_size + context32_size + dispatcher_context_size;
const max_exception_parameters: u32 = 15;
const max_seh_frames: usize = 64;
const max_handler_steps: usize = 1_000_000;

const exception_continue_execution: u32 = 0;
const exception_continue_search: u32 = 1;
const exception_unwinding: u32 = 0x2;
const exception_exit_unwind: u32 = 0x4;
const exception_target_unwind: u32 = 0x20;
const status_unhandled_exception: u32 = 0xC000_0144;
const status_noncontinuable_exception: u32 = 0xC000_0025;
const status_invalid_unwind_target: u32 = 0xC000_0028;
const status_access_violation: u32 = 0xC000_0005;

const ContextOffsets = struct {
    const flags: u32 = 0x00;
    const seg_gs: u32 = 0x8C;
    const seg_fs: u32 = 0x90;
    const seg_es: u32 = 0x94;
    const seg_ds: u32 = 0x98;
    const edi: u32 = 0x9C;
    const esi: u32 = 0xA0;
    const ebx: u32 = 0xA4;
    const edx: u32 = 0xA8;
    const ecx: u32 = 0xAC;
    const eax: u32 = 0xB0;
    const ebp: u32 = 0xB4;
    const eip: u32 = 0xB8;
    const seg_cs: u32 = 0xBC;
    const eflags: u32 = 0xC0;
    const esp: u32 = 0xC4;
    const seg_ss: u32 = 0xC8;
};

const Scratch = struct {
    record: u32,
    context: u32,
    dispatcher: u32,
};

const HandlerResult = union(enum) {
    returned: u32,
    stopped,
};

fn tracingEnabled() bool {
    const value_ptr = std.c.getenv("ROSETTE_PE32_EXEC_TRACE") orelse return false;
    const value = std.mem.sliceTo(value_ptr, 0);
    return std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "true");
}

fn guestRange(ex: *const Executor, address: u32, size: u32) bool {
    if (address < ex.mem.base) return false;
    const offset: usize = @intCast(address - ex.mem.base);
    return offset <= ex.mem.data.len and size <= ex.mem.data.len - offset;
}

fn stackRange(ex: *const Executor, address: u32, size: u32) bool {
    if (!guestRange(ex, address, size)) return false;
    if (ex.pe32_stack_size == 0) return true;
    const low = std.math.add(u32, ex.pe32_stack_start, 0x1000) catch return false;
    const high = std.math.add(u32, ex.pe32_stack_start, ex.pe32_stack_size) catch return false;
    return address >= low and @as(u64, address) + size <= high;
}

fn allocScratch(ex: *Executor) ?Scratch {
    const base = heap.alloc("PE32 structured exception state", heap.process_heap_handle, 0, scratch_size);
    if (base == 0 or !guestRange(ex, base, scratch_size)) return null;
    const context = base + exception_record_size;
    const dispatcher = context + context32_size;
    const bytes = ex.mem.data[base - ex.mem.base ..][0..scratch_size];
    @memset(bytes, 0);
    return .{ .record = base, .context = context, .dispatcher = dispatcher };
}

fn captureContext(ex: *Executor, context: u32, eip: u32, esp: u32) void {
    ex.mem.write32(context + ContextOffsets.flags, 0x0001_0007); // CONTEXT_i386 | CONTROL | INTEGER | SEGMENTS
    ex.mem.write32(context + ContextOffsets.seg_gs, ex.regs.gs);
    ex.mem.write32(context + ContextOffsets.seg_fs, ex.regs.fs);
    ex.mem.write32(context + ContextOffsets.seg_es, ex.regs.es);
    ex.mem.write32(context + ContextOffsets.seg_ds, ex.regs.ds);
    ex.mem.write32(context + ContextOffsets.edi, ex.regs.edi);
    ex.mem.write32(context + ContextOffsets.esi, ex.regs.esi);
    ex.mem.write32(context + ContextOffsets.ebx, ex.regs.ebx);
    ex.mem.write32(context + ContextOffsets.edx, ex.regs.edx);
    ex.mem.write32(context + ContextOffsets.ecx, ex.regs.ecx);
    ex.mem.write32(context + ContextOffsets.eax, ex.regs.eax);
    ex.mem.write32(context + ContextOffsets.ebp, ex.regs.ebp);
    ex.mem.write32(context + ContextOffsets.eip, eip);
    ex.mem.write32(context + ContextOffsets.seg_cs, ex.regs.cs);
    ex.mem.write32(context + ContextOffsets.eflags, ex.regs.flags.raw());
    ex.mem.write32(context + ContextOffsets.esp, esp);
    ex.mem.write32(context + ContextOffsets.seg_ss, ex.regs.ss);
}

fn restoreContext(ex: *Executor, context: u32) void {
    ex.regs.gs = ex.mem.read32(context + ContextOffsets.seg_gs);
    ex.regs.fs = ex.mem.read32(context + ContextOffsets.seg_fs);
    ex.regs.es = ex.mem.read32(context + ContextOffsets.seg_es);
    ex.regs.ds = ex.mem.read32(context + ContextOffsets.seg_ds);
    ex.regs.edi = ex.mem.read32(context + ContextOffsets.edi);
    ex.regs.esi = ex.mem.read32(context + ContextOffsets.esi);
    ex.regs.ebx = ex.mem.read32(context + ContextOffsets.ebx);
    ex.regs.edx = ex.mem.read32(context + ContextOffsets.edx);
    ex.regs.ecx = ex.mem.read32(context + ContextOffsets.ecx);
    ex.regs.eax = ex.mem.read32(context + ContextOffsets.eax);
    ex.regs.ebp = ex.mem.read32(context + ContextOffsets.ebp);
    ex.regs.eip = ex.mem.read32(context + ContextOffsets.eip);
    ex.regs.cs = ex.mem.read32(context + ContextOffsets.seg_cs);
    ex.regs.flags = reg_map.Flags.fromRaw(ex.mem.read32(context + ContextOffsets.eflags));
    ex.regs.esp = ex.mem.read32(context + ContextOffsets.esp);
    ex.regs.ss = ex.mem.read32(context + ContextOffsets.seg_ss);
}

fn writeExceptionRecord(ex: *Executor, record: u32, code: u32, flags: u32, address: u32, count: u32, parameters: u32) bool {
    if (!guestRange(ex, record, exception_record_size)) return false;
    if (count > max_exception_parameters) return false;
    if (count != 0 and !guestRange(ex, parameters, count * 4)) return false;
    ex.mem.write32(record, code);
    ex.mem.write32(record + 4, flags);
    ex.mem.write32(record + 8, 0); // ExceptionRecord chain
    ex.mem.write32(record + 12, address);
    ex.mem.write32(record + 16, count);
    for (0..count) |index| {
        ex.mem.write32(record + 20 + @as(u32, @intCast(index * 4)), ex.mem.read32(parameters + @as(u32, @intCast(index * 4))));
    }
    return true;
}

fn invokeHandler(ex: *Executor, frame: u32, handler: u32, step: Step) HandlerResult {
    const saved_regs = ex.regs;
    // RET validates its destination against the executable image before the
    // dispatcher loop can observe it. Use a byte address adjacent to this
    // already validated handler entry as the private return marker.
    const handler_return_sentinel = std.math.add(u32, handler, 1) catch return .stopped;
    const handler_sp = std.math.sub(u32, saved_regs.esp, 0x40) catch return .stopped;
    if (!stackRange(ex, handler_sp, 20)) return .stopped;
    ex.mem.write32(handler_sp, handler_return_sentinel);
    ex.mem.write32(handler_sp + 4, ex.pe32_seh_record_address);
    ex.mem.write32(handler_sp + 8, frame);
    ex.mem.write32(handler_sp + 12, ex.pe32_seh_context_address);
    ex.mem.write32(handler_sp + 16, ex.pe32_seh_dispatcher_address);
    ex.regs.esp = handler_sp;
    ex.regs.eip = handler;

    var count: usize = 0;
    while (count < max_handler_steps and !ex.terminated) : (count += 1) {
        if (ex.regs.eip == handler_return_sentinel) {
            const disposition = ex.regs.eax;
            ex.regs = saved_regs;
            return .{ .returned = disposition };
        }
        if (!step(ex)) return .stopped;
    }
    if (tracingEnabled()) std.debug.print("PE32_SEH_HANDLER_STOP frame=0x{X:0>8} handler=0x{X:0>8} eip=0x{X:0>8} steps={d}\n", .{ frame, handler, ex.regs.eip, count });
    return .stopped;
}

fn exceptionHead(ex: *const Executor) ?u32 {
    const teb = ex.regs.fs_desc.base;
    if (!guestRange(ex, teb, 4)) return null;
    return ex.mem.read32(teb);
}

fn setExceptionHead(ex: *Executor, value: u32) bool {
    const teb = ex.regs.fs_desc.base;
    if (!guestRange(ex, teb, 4)) return false;
    ex.mem.write32(teb, value);
    return true;
}

fn validRegistration(ex: *const Executor, frame: u32) bool {
    return frame >= ex.mem.base and frame != std.math.maxInt(u32) and guestRange(ex, frame, 8);
}

fn logRaise(ex: *const Executor, code: u32, flags: u32, count: u32, head: u32, return_address: u32) void {
    if (!tracingEnabled()) return;
    std.debug.print("PE32_SEH_DISPATCH begin code=0x{X:0>8} flags=0x{X:0>8} parameters={d} return=0x{X:0>8} fs_head=0x{X:0>8}\n", .{ code, flags, count, return_address, head });
    _ = ex;
}

/// Implement kernel32!RaiseException by walking the guest's legacy x86 SEH
/// chain and invoking handlers as guest code. `args` points at the four
/// stdcall arguments, without a return address.
pub fn raise(ex: *Executor, args: u32, return_address: u32, step: Step) bool {
    if (!guestRange(ex, args, 16)) {
        ex.terminate(status_access_violation);
        return false;
    }
    const code = ex.mem.read32(args);
    const flags = ex.mem.read32(args + 4);
    const parameter_count = ex.mem.read32(args + 8);
    const parameter_address = ex.mem.read32(args + 12);
    if (parameter_count > max_exception_parameters) {
        ex.terminate(0xC000_000D); // STATUS_INVALID_PARAMETER
        return false;
    }
    const scratch = allocScratch(ex) orelse {
        ex.terminate(0xC000_0017); // STATUS_NO_MEMORY
        return false;
    };
    if (!writeExceptionRecord(ex, scratch.record, code, flags, return_address, parameter_count, parameter_address)) {
        ex.terminate(status_access_violation);
        return false;
    }
    const after_api_esp = std.math.add(u32, args, 16) catch {
        ex.terminate(status_access_violation);
        return false;
    };
    captureContext(ex, scratch.context, return_address, after_api_esp);

    const prior_record = ex.pe32_seh_record_address;
    const prior_context = ex.pe32_seh_context_address;
    const prior_dispatcher = ex.pe32_seh_dispatcher_address;
    const prior_depth = ex.pe32_seh_depth;
    ex.pe32_seh_record_address = scratch.record;
    ex.pe32_seh_context_address = scratch.context;
    ex.pe32_seh_dispatcher_address = scratch.dispatcher;
    ex.pe32_seh_depth = prior_depth +| 1;
    defer {
        ex.pe32_seh_record_address = prior_record;
        ex.pe32_seh_context_address = prior_context;
        ex.pe32_seh_dispatcher_address = prior_dispatcher;
        ex.pe32_seh_depth = prior_depth;
    }

    const initial_regs = ex.regs;
    var frame = exceptionHead(ex) orelse {
        ex.terminate(status_access_violation);
        return false;
    };
    logRaise(ex, code, flags, parameter_count, frame, return_address);
    var visited: [max_seh_frames]u32 = [_]u32{0} ** max_seh_frames;
    var visited_count: usize = 0;
    var handlers: usize = 0;
    while (frame != std.math.maxInt(u32) and frame != 0 and handlers < max_seh_frames) : (handlers += 1) {
        if (!validRegistration(ex, frame)) {
            if (tracingEnabled()) std.debug.print("PE32_SEH_DISPATCH invalid_frame=0x{X:0>8}\n", .{frame});
            ex.regs = initial_regs;
            ex.terminate(status_invalid_unwind_target);
            return false;
        }
        for (visited[0..visited_count]) |seen| {
            if (seen == frame) {
                if (tracingEnabled()) std.debug.print("PE32_SEH_DISPATCH cycle frame=0x{X:0>8}\n", .{frame});
                ex.regs = initial_regs;
                ex.terminate(status_invalid_unwind_target);
                return false;
            }
        }
        visited[visited_count] = frame;
        visited_count += 1;
        const next = ex.mem.read32(frame);
        const handler = ex.mem.read32(frame + 4);
        if (tracingEnabled()) std.debug.print("PE32_SEH_DISPATCH invoke frame=0x{X:0>8} handler=0x{X:0>8} next=0x{X:0>8}\n", .{ frame, handler, next });
        const result = invokeHandler(ex, frame, handler, step);
        if (result == .stopped) return false;
        const disposition = result.returned;
        if (tracingEnabled()) std.debug.print("PE32_SEH_DISPATCH result frame=0x{X:0>8} disposition={d} context_eip=0x{X:0>8} context_esp=0x{X:0>8}\n", .{
            frame,
            disposition,
            ex.mem.read32(scratch.context + ContextOffsets.eip),
            ex.mem.read32(scratch.context + ContextOffsets.esp),
        });
        if (disposition == exception_continue_execution) {
            if ((flags & 1) != 0) {
                ex.regs = initial_regs;
                ex.terminate(status_noncontinuable_exception);
                return false;
            }
            restoreContext(ex, scratch.context);
            return true;
        }
        if (disposition != exception_continue_search) {
            ex.regs = initial_regs;
            ex.terminate(status_unhandled_exception);
            return false;
        }

        // Dispatch walks the chain snapshot captured before invoking this
        // frame. A language handler may unlink its registration while it
        // returns ContinueSearch; restarting from the mutated TEB head would
        // revisit already-dispatched frames and manufacture a cycle.
        frame = next;
    }
    ex.regs = initial_regs;
    if (tracingEnabled()) std.debug.print("PE32_SEH_DISPATCH unhandled code=0x{X:0>8} frames={d}\n", .{ code, handlers });
    ex.terminate(status_unhandled_exception);
    return false;
}

/// Implement kernel32!RtlUnwind for the currently executing PE32 guest. The
/// function executes termination handlers for frames above TargetFrame,
/// advances TEB.ExceptionList, then resumes at TargetIp with stdcall cleanup.
/// `args` points at the four arguments after the IAT return address was popped.
pub fn unwind(ex: *Executor, args: u32, return_address: u32, step: Step) bool {
    if (!guestRange(ex, args, 16)) {
        ex.terminate(status_access_violation);
        return false;
    }
    const target_frame = ex.mem.read32(args);
    const target_ip_arg = ex.mem.read32(args + 4);
    const exception_record_arg = ex.mem.read32(args + 8);
    const return_value = ex.mem.read32(args + 12);
    const target_ip = if (target_ip_arg != 0) target_ip_arg else return_address;
    var exception_record = if (exception_record_arg != 0) exception_record_arg else ex.pe32_seh_record_address;
    var context = ex.pe32_seh_context_address;
    var dispatcher = ex.pe32_seh_dispatcher_address;
    if (exception_record == 0 or !guestRange(ex, exception_record, exception_record_size)) {
        const scratch = allocScratch(ex) orelse {
            ex.terminate(0xC000_0017);
            return false;
        };
        exception_record = scratch.record;
        context = scratch.context;
        dispatcher = scratch.dispatcher;
        if (!writeExceptionRecord(ex, exception_record, 0, exception_unwinding, target_ip, 0, 0)) {
            ex.terminate(status_access_violation);
            return false;
        }
        captureContext(ex, context, target_ip, std.math.add(u32, args, 16) catch args);
    }
    if (context == 0 or !guestRange(ex, context, context32_size)) {
        const scratch = allocScratch(ex) orelse {
            ex.terminate(0xC000_0017);
            return false;
        };
        context = scratch.context;
        dispatcher = scratch.dispatcher;
        captureContext(ex, context, target_ip, std.math.add(u32, args, 16) catch args);
    }

    const old_flags = ex.mem.read32(exception_record + 4);
    const unwind_flags = old_flags | exception_unwinding | exception_target_unwind;
    ex.mem.write32(exception_record + 4, unwind_flags);

    const start_frame = exceptionHead(ex) orelse {
        ex.terminate(status_access_violation);
        return false;
    };
    var cursor = start_frame;
    var found_target = target_frame == 0 or target_frame == std.math.maxInt(u32);
    var walked: [max_seh_frames]u32 = [_]u32{0} ** max_seh_frames;
    var walked_count: usize = 0;
    while (!found_target and cursor != 0 and cursor != std.math.maxInt(u32) and walked_count < max_seh_frames) {
        if (!validRegistration(ex, cursor)) {
            ex.terminate(status_invalid_unwind_target);
            return false;
        }
        if (cursor == target_frame) {
            found_target = true;
            break;
        }
        for (walked[0..walked_count]) |seen| {
            if (seen == cursor) {
                ex.terminate(status_invalid_unwind_target);
                return false;
            }
        }
        walked[walked_count] = cursor;
        walked_count += 1;
        const next = ex.mem.read32(cursor);
        const handler = ex.mem.read32(cursor + 4);
        if (!setExceptionHead(ex, next)) {
            ex.terminate(status_access_violation);
            return false;
        }
        if (handler != 0 and handler < ex.mem.base + ex.mem.data.len) {
            const result = invokeHandler(ex, cursor, handler, step);
            if (result == .stopped) return false;
        }
        cursor = next;
        found_target = cursor == target_frame;
    }
    if (!found_target) {
        ex.terminate(status_invalid_unwind_target);
        return false;
    }

    const final_head = if (target_frame == 0) std.math.maxInt(u32) else target_frame;
    if (!setExceptionHead(ex, final_head)) {
        ex.terminate(status_access_violation);
        return false;
    }
    const cleaned_esp = std.math.add(u32, args, 16) catch {
        ex.terminate(status_access_violation);
        return false;
    };
    ex.regs.eax = return_value;
    ex.regs.esp = cleaned_esp;
    ex.regs.eip = target_ip;
    if (tracingEnabled()) std.debug.print("PE32_SEH_UNWIND target_frame=0x{X:0>8} target_ip=0x{X:0>8} exception=0x{X:0>8} fs_head=0x{X:0>8}\n", .{ target_frame, target_ip, exception_record, final_head });
    return true;
}
