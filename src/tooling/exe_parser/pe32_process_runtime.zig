//! Small, bounded PE32 process model for bootstrap loaders that create a
//! suspended child, inject one PE32 DLL with LoadLibraryA, then resume it.
//! This is not a general Windows process or GUI implementation.
const std = @import("std");
const x86_asm = @import("x86_asm");
const Executor = x86_asm.instruction_operations.Executor;
const execution_engine = x86_asm.execution_engine;
const win32_thunks = x86_asm.win32_thunks;
const parser = @import("pe_parser.zig");
const fmt = @import("pe_format.zig");
const imports = @import("imports/imports.zig");
const image_loader = @import("pe32_image_loader.zig");
const child_module_runtime = @import("pe32_child_module_runtime.zig");
const command_line = @import("windows_command_line.zig");
const pe32_tls_runtime = @import("pe32_tls_runtime.zig");
const mandatory_trace = @import("mandatory_trace.zig");
const code_text = @import("entrypoint_code_text_segment");
const pascal_callback_context = x86_asm.pascal_callback_context;

const process_handle: u32 = 0xF00D_0001;
const main_thread_handle: u32 = 0xF00D_0002;
const remote_thread_handle: u32 = 0xF00D_0003;
const dll_entry_return: u32 = 0xFFFF_FF00;
const child_memory_base: u32 = 0x0040_0000;
// Keep bounded child-process PE32 allocations from colliding with the parent
// runner while leaving enough address space for installer plug-ins that
// reserve large no-access regions after loading several DLL images.
const child_memory_size: u32 = 0x1180_0000;
const child_memory_end: u32 = child_memory_base + child_memory_size;
const child_image_base: u32 = 0x0100_0000;
const child_dll_base: u32 = 0x1000_0000;
const remote_alloc_base: u32 = 0x1010_0000;
/// Bounded current-process VirtualAlloc arena, kept separate from the CRT
/// heap and the application-local DLL slots in pe32_module_runtime.
pub const virtual_memory_start: u32 = 0x0B00_0000;
pub const virtual_memory_end: u32 = 0x1300_0000;
const child_stack_reserve: u32 = 1024 * 1024 + 0x1000;
const max_image_bytes: std.Io.Limit = .limited(128 * 1024 * 1024);
const page_size: u32 = 0x1000;
const page_noaccess: u32 = 0x01;

fn logChildInstruction(executor: *const Executor) void {
    const eip = executor.regs.eip;
    if (!mandatory_trace.instructionAddressMatches(eip) or eip < executor.mem.base) return;
    const offset: usize = @intCast(eip - executor.mem.base);
    if (offset >= executor.mem.data.len) return;
    const window_len = @min(@as(usize, x86_asm.raw_decoder.max_instruction_len), executor.mem.data.len - offset);
    mandatory_trace.logInstructionBytes(eip, executor.mem.data[offset .. offset + window_len], executor);
}

const PageRange = struct { base: u32, size: u32 };

fn pageRange(address: u32, size: u32) ?PageRange {
    if (size == 0) return null;
    const start = address & ~(page_size - 1);
    const unrounded_end = @as(u64, address) + size;
    const rounded_end = (unrounded_end + (page_size - 1)) & ~@as(u64, page_size - 1);
    if (rounded_end > @as(u64, std.math.maxInt(u32)) + 1) return null;
    const page_count = (rounded_end - start) / page_size;
    if (page_count == 0 or page_count * page_size > std.math.maxInt(u32)) return null;
    return .{ .base = start, .size = @intCast(page_count * page_size) };
}

fn effectiveAllocationProtection(allocation_flags: u32, protection: u32) u32 {
    // MEM_RESERVE alone does not make committed bytes executable.
    return if ((allocation_flags & 0x1000) != 0) protection else page_noaccess;
}

fn fileTraceEnabled() bool {
    // Process handoff diagnostics are much smaller than per-file tracing.
    const setting = std.c.getenv("ROSETTE_PE32_PROCESS_TRACE") orelse
        std.c.getenv("ROSETTE_PE32_FILE_TRACE") orelse return false;
    return setting[0] == '1';
}

fn fileTrace(comptime format: []const u8, args: anytype) void {
    if (fileTraceEnabled()) std.debug.print(format, args);
}

fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn dumpChildImageIfRequested(io: std.Io, image_bytes: []const u8) void {
    const path_ptr = std.c.getenv("ROSETTE_PE32_CHILD_IMAGE_DUMP") orelse return;
    const path = std.mem.sliceTo(path_ptr, 0);
    if (path.len == 0) return;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = image_bytes }) catch |err| {
        std.debug.print("PE32_PROCESS child_image_dump_failed path='{s}' reason={s}\n", .{ path, @errorName(err) });
        return;
    };
    std.debug.print("PE32_PROCESS child_image_dump path='{s}' bytes={d}\n", .{ path, image_bytes.len });
}

pub fn requiredGuestMemory(base: u32) u32 {
    return if (base < virtual_memory_end) virtual_memory_end - base else 0;
}

fn windowTraceEnabled() bool {
    const value = std.c.getenv("ROSETTE_PE32_WINDOW_TRACE") orelse return false;
    return value[0] != 0 and value[0] != '0';
}

fn windowStepTraceEnabled() bool {
    const value = std.c.getenv("ROSETTE_PE32_WNDPROC_TRACE") orelse return false;
    return value[0] != 0 and value[0] != '0';
}

const WindowStepTrace = struct {
    eip: u32,
    eax: u32,
    ebx: u32,
    ecx: u32,
    edx: u32,
    esi: u32,
    edi: u32,
    ebp: u32,
    esp: u32,
    bytes: [8]u8,
};

fn virtualMemoryTraceEnabled() bool {
    // Memory-protection diagnostics stay independently available without
    // enabling the much noisier per-API runtime trace (which includes every
    // 4 KiB ReadFile operation in some installers).
    if (std.c.getenv("ROSETTE_PE32_MEMORY_TRACE")) |value| return value[0] == '1';
    const value = std.c.getenv("ROSETTE_PE32_RUNTIME_TRACE") orelse return false;
    return value[0] == '1';
}

const Region = struct { base: u32, size: u32 };

const Child = struct {
    executor: *Executor,
    image: parser.Image,
    image_bytes: []u8,
    import_directory: imports.ImportDirectory,
    image_path: []u8,
    command_line_bytes: []u8,
    dll_image: ?parser.Image = null,
    dll_bytes: ?[]u8 = null,
    dll_import_directory: ?imports.ImportDirectory = null,
    dll_path: ?[]u8 = null,
    regions: [256]Region = undefined,
    region_count: usize = 0,
    allocation_cursor: u32 = remote_alloc_base,
    suspended: bool = true,
    resumed: bool = false,
    remote_thread_created: bool = false,
    remote_thread_finished: bool = false,
    remote_thread_exit_code: u32 = 0,
    dll_attach_succeeded: bool = false,
    dll_attach_steps: usize = 0,
    run_steps: usize = 0,
    run_stopped_at: u32 = 0,
    active_window_message: u32 = 0,
    active_window_handle: u32 = 0,
    active_window_lparam: u32 = 0,

    fn deinit(self: *Child, allocator: std.mem.Allocator) void {
        if (self.executor.pe32_gl_context_created) {
            if (self.executor.pe32_window_host.legacy_gl_delete) |delete_context| {
                _ = delete_context(self.executor.pe32_window_host.context);
            }
        }
        if (self.dll_import_directory) |*directory| directory.deinit(allocator);
        if (self.dll_image) |image| allocator.free(image.sections);
        if (self.dll_bytes) |bytes| allocator.free(bytes);
        if (self.dll_path) |path| allocator.free(path);
        self.import_directory.deinit(allocator);
        allocator.free(self.image.sections);
        allocator.free(self.image_bytes);
        allocator.free(self.image_path);
        allocator.free(self.command_line_bytes);
        self.executor.deinit();
        allocator.destroy(self.executor);
        self.* = undefined;
    }

    fn addRegion(self: *Child, base: u32, size: u32) bool {
        if (size == 0 or self.region_count == self.regions.len) return false;
        const end = @as(u64, base) + size;
        if (base < child_memory_base or end > child_memory_end) return false;
        for (self.regions[0..self.region_count]) |region| {
            const other_end = @as(u64, region.base) + region.size;
            if (@as(u64, base) < other_end and @as(u64, region.base) < end) return false;
        }
        self.regions[self.region_count] = .{ .base = base, .size = size };
        self.region_count += 1;
        return true;
    }

    fn regionContains(self: *const Child, base: u32, size: u32) bool {
        const end = @as(u64, base) + size;
        for (self.regions[0..self.region_count]) |region| {
            const region_end = @as(u64, region.base) + region.size;
            if (base >= region.base and end <= region_end) return true;
        }
        return false;
    }
};

pub const Summary = struct {
    child_created: bool = false,
    child_resumed: bool = false,
    dll_loaded: bool = false,
    dll_attach_succeeded: bool = false,
    dll_attach_steps: usize = 0,
    child_steps: usize = 0,
    child_terminated: bool = false,
    child_exit_code: u32 = 0,
    stopped_at: u32 = 0,
    current_eip: u32 = 0,
    eax: u32 = 0,
    ebx: u32 = 0,
    ecx: u32 = 0,
    edx: u32 = 0,
    esi: u32 = 0,
    edi: u32 = 0,
    ebp: u32 = 0,
    esp: u32 = 0,
    eflags: u32 = 0,
    pending_exception: u32 = 0,
    active_window_message: u32 = 0,
    active_window_handle: u32 = 0,
    active_window_lparam: u32 = 0,
    ecx_0x50: u32 = 0,
    ecx_0x54: u32 = 0,
    stack_0: u32 = 0,
    stack_4: u32 = 0,
    stack_8: u32 = 0,
    stack_12: u32 = 0,
};

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    parent_image_path: []const u8,
    /// Host UI callbacks are injected by the outer runner; the PE32 emulator
    /// itself remains independent of AppKit and can still be tested headless.
    window_host: Executor.Pe32WindowHost = .{},
    child: ?Child = null,
    child_modules: ?child_module_runtime.Runtime = null,
    virtual_regions: [256]Region = undefined,
    virtual_region_count: usize = 0,
    create_process_calls: u32 = 0,
    virtual_alloc_calls: u32 = 0,
    write_memory_calls: u32 = 0,
    remote_thread_calls: u32 = 0,
    wait_calls: u32 = 0,
    resume_calls: u32 = 0,
    unsupported_calls: u32 = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, parent_image_path: []const u8) Runtime {
        return .{ .allocator = allocator, .io = io, .parent_image_path = parent_image_path };
    }

    pub fn hasInteractiveWindowHost(self: *const Runtime) bool {
        return self.window_host.pump_events != null and self.window_host.window_open != null;
    }

    pub fn deinit(self: *Runtime) void {
        if (self.child_modules) |*modules| modules.deinit();
        self.child_modules = null;
        if (self.child) |*child| child.deinit(self.allocator);
        self.child = null;
    }

    pub fn processApi(context: *anyopaque, executor: *Executor, api: Executor.ProcessApi) u32 {
        const self: *Runtime = @ptrCast(@alignCast(context));
        return switch (api) {
            .create_process_a => self.createProcessA(executor),
            .create_process_w => self.createProcessW(executor),
            .virtual_alloc => self.virtualAlloc(executor),
            .virtual_free => self.virtualFree(executor),
            .virtual_alloc_ex => self.virtualAllocEx(executor),
            .write_process_memory => self.writeProcessMemory(executor),
            .create_remote_thread => self.createRemoteThread(executor),
            .wait_for_single_object => self.waitForSingleObject(executor),
            .msg_wait_for_multiple_objects => self.msgWaitForMultipleObjects(executor),
            .get_exit_code_process => self.getExitCodeProcess(executor),
            .get_exit_code_thread => self.getExitCodeThread(executor),
            .resume_thread => self.resumeThread(executor),
            .close_handle => self.closeHandle(executor),
            .virtual_protect => self.virtualProtect(executor),
        };
    }

    pub fn runResumedChild(self: *Runtime, maximum_steps: usize) Summary {
        var summary = self.currentSummary();
        const child = if (self.child) |*value| value else return summary;
        if (!child.resumed or child.executor.terminated) return self.currentSummary();

        var thunks = execution_engine.ThunkTable{};
        const trace_child_instructions = mandatory_trace.instructionTracingEnabled();
        while (child.run_steps < maximum_steps and !child.executor.terminated) {
            if (child.executor.pe32_window_callback != null) {
                if (!runPendingWindowCallbacks(child, &thunks, maximum_steps)) break;
                continue;
            }
            child.run_stopped_at = child.executor.regs.eip;
            if (trace_child_instructions) logChildInstruction(child.executor);
            if (!execution_engine.execNext(child.executor, &thunks)) break;
            child.run_steps += 1;
        }
        summary = self.currentSummary();
        return summary;
    }

    /// Execute queued PE32 WNDPROC calls on the guest stack. USER32 imports
    /// cannot invoke guest code directly from their host thunk, so they enqueue
    /// bounded callbacks and the owning guest-thread loop drains them between
    /// instructions. A synthetic return address lets the ordinary raw decoder
    /// execute the callback without exposing host pointers to guest code.
    fn runPendingWindowCallbacks(child: *Child, thunks: *execution_engine.ThunkTable, maximum_steps: usize) bool {
        return runWindowCallbacksForExecutor(
            child.executor,
            thunks,
            maximum_steps,
            &child.run_steps,
            &child.run_stopped_at,
            &child.active_window_message,
            &child.active_window_handle,
            &child.active_window_lparam,
        );
    }

    /// Drain queued WNDPROC callbacks for any PE32 executor. The main image
    /// and resumed child processes use the same guest callback ABI and need
    /// the same between-instruction dispatch behavior.
    pub fn runWindowCallbacksForExecutor(
        executor: *Executor,
        thunks: *execution_engine.ThunkTable,
        maximum_steps: usize,
        run_steps: *usize,
        run_stopped_at: *u32,
        active_window_message: *u32,
        active_window_handle: *u32,
        active_window_lparam: *u32,
    ) bool {
        const callback_return: u32 = 0xFFFF_FF20;
        defer executor.finalizePendingPe32WindowDestruction();

        while (executor.popPe32WindowCallback()) |callback| {
            defer if (callback.callback_cleanup_address != 0) {
                win32_thunks.releaseGuestCallbackScratch(callback.callback_cleanup_address);
            };
            active_window_message.* = callback.message;
            active_window_handle.* = callback.window;
            active_window_lparam.* = callback.lparam;

            const generic_callback = callback.callback_procedure != 0;
            const completes_host_button_click = !generic_callback and callback.message == 0x0202;
            if (completes_host_button_click) {
                executor.pe32_active_mouse_click_window = callback.window;
                executor.pe32_active_mouse_click_notified = false;
            }
            const window = executor.findPe32WindowConst(callback.window);
            if (!generic_callback and window == null) continue;
            const procedure = if (generic_callback) callback.callback_procedure else window.?.procedure;
            if (procedure == 0) continue;
            if (!generic_callback) {
                if (executor.findPe32Window(callback.window)) |mutable_window| {
                    pascal_callback_context.capture(executor, mutable_window, procedure);
                }
            }
            var callback_context_lease = if (!generic_callback) blk: {
                const callback_window = executor.findPe32WindowConst(callback.window) orelse break :blk pascal_callback_context.Lease{};
                break :blk pascal_callback_context.beginForwarded(executor, callback_window, procedure);
            } else pascal_callback_context.Lease{};
            defer callback_context_lease.finish(executor);
            if (windowTraceEnabled()) {
                if (generic_callback) {
                    std.debug.print("PE32_WINDOW: callback enter hwnd=0x{X:0>8} proc=0x{X:0>8} argc={d}\n", .{
                        callback.window,
                        procedure,
                        callback.callback_arg_count,
                    });
                } else {
                    std.debug.print("PE32_WINDOW: WndProc enter msg=0x{X:0>4} hwnd=0x{X:0>8} proc=0x{X:0>8} wparam=0x{X:0>8} lparam=0x{X:0>8}\n", .{
                        callback.message,
                        callback.window,
                        procedure,
                        callback.wparam,
                        callback.lparam,
                    });
                }
            }

            const saved_registers = executor.regs;
            const saved_stop_eip = executor.raw_stop_eip;
            const callback_stack_size: u32 = if (generic_callback)
                4 + @as(u32, callback.callback_arg_count) * 4
            else if (callback.create_struct)
                20 + 48
            else
                20;
            const minimum_stack = std.math.add(u32, executor.mem.base, callback_stack_size) catch return false;
            if (saved_registers.esp < minimum_stack) return false;
            const stack = saved_registers.esp - callback_stack_size;
            if (parentSlice(executor, stack, callback_stack_size) == null) return false;

            var callback_lparam = callback.lparam;
            if (callback.create_struct and !generic_callback) {
                // Keep CREATESTRUCTW above the callback's downward-growing
                // stack frame. Both initial creation notifications must see
                // a non-null pointer whose first field is lpCreateParams.
                const create_struct = std.math.add(u32, stack, 20) catch return false;
                const bytes = parentSlice(executor, create_struct, 48) orelse return false;
                for (window.?.create_fields, 0..) |field, index| {
                    const offset = index * 4;
                    const field_bytes: *[4]u8 = @ptrCast(bytes[offset..].ptr);
                    std.mem.writeInt(u32, field_bytes, field, .little);
                }
                callback_lparam = create_struct;
            }

            executor.raw_stop_eip = callback_return;
            executor.regs.pending_exception = 0;
            executor.mem.write32(stack, callback_return);
            if (generic_callback) {
                if (@as(usize, callback.callback_arg_count) > callback.callback_args.len) return false;
                for (callback.callback_args[0..@as(usize, callback.callback_arg_count)], 0..) |arg_value, index| {
                    executor.mem.write32(stack + 4 + @as(u32, @intCast(index * 4)), arg_value);
                }
            } else {
                executor.mem.write32(stack + 4, callback.window);
                executor.mem.write32(stack + 8, callback.message);
                executor.mem.write32(stack + 12, callback.wparam);
                executor.mem.write32(stack + 16, callback_lparam);
            }
            executor.regs.esp = stack;
            executor.regs.eip = procedure;

            if (windowTraceEnabled() and callback.create_struct and !generic_callback) {
                const record = window.?;
                std.debug.print(
                    "PE32_WINDOW: create callback frame hwnd=0x{X:0>8} msg=0x{X:0>4} proc=0x{X:0>8} " ++
                        "lParam=0x{X:0>8} lpCreateParams=0x{X:0>8} hInstance=0x{X:0>8} " ++
                        "hMenu=0x{X:0>8} parent=0x{X:0>8} style=0x{X:0>8} class=0x{X:0>8} " ++
                        "saved_eax=0x{X:0>8} saved_ecx=0x{X:0>8} saved_edx=0x{X:0>8} saved_esp=0x{X:0>8}\n",
                    .{
                        callback.window,
                        callback.message,
                        procedure,
                        callback_lparam,
                        record.create_fields[0],
                        record.create_fields[1],
                        record.create_fields[2],
                        record.create_fields[3],
                        record.create_fields[8],
                        record.create_fields[10],
                        saved_registers.eax,
                        saved_registers.ecx,
                        saved_registers.edx,
                        saved_registers.esp,
                    },
                );
                if (parentSlice(executor, procedure, 16)) |code| {
                    std.debug.print(
                        "PE32_WINDOW: create callback code bytes=" ++
                            "{X:0>2}{X:0>2}{X:0>2}{X:0>2}{X:0>2}{X:0>2}{X:0>2}{X:0>2}" ++
                            "{X:0>2}{X:0>2}{X:0>2}{X:0>2}{X:0>2}{X:0>2}{X:0>2}{X:0>2} " ++
                            "entry_stack=0x{X:0>8} ret=0x{X:0>8} hwnd=0x{X:0>8} msg=0x{X:0>8} wParam=0x{X:0>8} lParam=0x{X:0>8}\n",
                        .{
                            code[0], code[1],                    code[2],                        code[3],                        code[4],                         code[5],                         code[6],  code[7],
                            code[8], code[9],                    code[10],                       code[11],                       code[12],                        code[13],                        code[14], code[15],
                            stack,   executor.mem.read32(stack), executor.mem.read32(stack + 4), executor.mem.read32(stack + 8), executor.mem.read32(stack + 12), executor.mem.read32(stack + 16),
                        },
                    );
                }
            }

            const trace_window_steps = windowStepTraceEnabled() and callback.create_struct and !generic_callback;
            var step_trace: [24]WindowStepTrace = undefined;
            var step_trace_count: usize = 0;
            var step_trace_next: usize = 0;

            var returned = false;
            const trace_child_instructions = mandatory_trace.instructionTracingEnabled();
            while (run_steps.* < maximum_steps and !executor.terminated) {
                if (executor.regs.eip == callback_return) {
                    returned = true;
                    break;
                }
                if (trace_window_steps) {
                    var entry: WindowStepTrace = .{
                        .eip = executor.regs.eip,
                        .eax = executor.regs.eax,
                        .ebx = executor.regs.ebx,
                        .ecx = executor.regs.ecx,
                        .edx = executor.regs.edx,
                        .esi = executor.regs.esi,
                        .edi = executor.regs.edi,
                        .ebp = executor.regs.ebp,
                        .esp = executor.regs.esp,
                        .bytes = [_]u8{0} ** 8,
                    };
                    if (parentSlice(executor, entry.eip, entry.bytes.len)) |bytes| {
                        @memcpy(&entry.bytes, bytes);
                    }
                    step_trace[step_trace_next] = entry;
                    step_trace_next = (step_trace_next + 1) % step_trace.len;
                    step_trace_count = @min(step_trace_count + 1, step_trace.len);
                }
                run_stopped_at.* = executor.regs.eip;
                if (trace_child_instructions) logChildInstruction(executor);
                if (!execution_engine.execNext(executor, thunks)) break;
                run_steps.* += 1;
            }

            executor.raw_stop_eip = saved_stop_eip;
            if (!returned) {
                if (windowTraceEnabled()) {
                    std.debug.print("PE32_WINDOW: WndProc failed msg=0x{X:0>4} eip=0x{X:0>8} exception=0x{X:0>8}\n", .{
                        callback.message,
                        executor.regs.eip,
                        executor.regs.pending_exception,
                    });
                }
                if (trace_window_steps) {
                    const start = (step_trace_next + step_trace.len - step_trace_count) % step_trace.len;
                    for (0..step_trace_count) |offset| {
                        const entry = step_trace[(start + offset) % step_trace.len];
                        std.debug.print(
                            "PE32_WINDOW_STEP hwnd=0x{X:0>8} msg=0x{X:0>4} eip=0x{X:0>8} bytes=" ++
                                "{X:0>2}{X:0>2}{X:0>2}{X:0>2}{X:0>2}{X:0>2}{X:0>2}{X:0>2} " ++
                                "eax=0x{X:0>8} ebx=0x{X:0>8} ecx=0x{X:0>8} edx=0x{X:0>8} " ++
                                "esi=0x{X:0>8} edi=0x{X:0>8} ebp=0x{X:0>8} esp=0x{X:0>8}\n",
                            .{
                                callback.window,
                                callback.message,
                                entry.eip,
                                entry.bytes[0],
                                entry.bytes[1],
                                entry.bytes[2],
                                entry.bytes[3],
                                entry.bytes[4],
                                entry.bytes[5],
                                entry.bytes[6],
                                entry.bytes[7],
                                entry.eax,
                                entry.ebx,
                                entry.ecx,
                                entry.edx,
                                entry.esi,
                                entry.edi,
                                entry.ebp,
                                entry.esp,
                            },
                        );
                    }
                }
                // Keep the failing callback's register/exception state visible
                // to the caller, and discard callbacks that could otherwise
                // repeatedly re-enter a broken WNDPROC on the next run.
                executor.clearPe32WindowCallbacks();
                return false;
            }

            const callback_result = executor.regs.eax;
            executor.regs = saved_registers;
            if (generic_callback) executor.regs.eax = callback_result;
            if (completes_host_button_click) {
                x86_asm.win32_thunks.completeHostButtonClick(executor, callback.window, callback.lparam);
                // Keep USER32's implicit capture lifetime when a custom
                // button procedure does not call SetCapture/ReleaseCapture.
                if (executor.pe32_capture_window == callback.window) executor.pe32_capture_window = 0;
                executor.pe32_active_mouse_click_window = 0;
                executor.pe32_active_mouse_click_notified = false;
            }
            if (!generic_callback and callback.message == 0x000F) {
                if (executor.findPe32Window(callback.window)) |paint_window| {
                    if (paint_window.paint_pending and !paint_window.paint_active) {
                        const fallback_painted = x86_asm.win32_thunks.gdi_surface.paintButtonFallback(executor, callback.window);
                        if (fallback_painted and windowTraceEnabled()) {
                            std.debug.print("PE32_WINDOW: USER32 button paint fallback hwnd=0x{X:0>8} title=\"{s}\" style=0x{X:0>8} check={d}\n", .{
                                callback.window,
                                paint_window.title[0..paint_window.title_length],
                                paint_window.style,
                                paint_window.button_check,
                            });
                        }
                    }
                }
            }
            if (windowTraceEnabled()) {
                if (generic_callback) {
                    std.debug.print("PE32_WINDOW: callback return hwnd=0x{X:0>8} result=0x{X:0>8}\n", .{ callback.window, callback_result });
                } else {
                    std.debug.print("PE32_WINDOW: WndProc return msg=0x{X:0>4}\n", .{callback.message});
                }
            }
            if (generic_callback and callback_result == 0) executor.clearPe32WindowCallbackFollowups();
            run_stopped_at.* = saved_registers.eip;
            active_window_message.* = 0;
            active_window_handle.* = 0;
            active_window_lparam.* = 0;
        }
        return true;
    }

    pub fn currentSummary(self: *const Runtime) Summary {
        const child = if (self.child) |*value| value else return .{};
        const executor = child.executor;
        return .{
            .child_created = true,
            .child_resumed = child.resumed,
            .dll_loaded = child.dll_image != null,
            .dll_attach_succeeded = child.dll_attach_succeeded,
            .dll_attach_steps = child.dll_attach_steps,
            .child_steps = child.run_steps,
            .child_terminated = child.executor.terminated,
            .child_exit_code = child.executor.exit_code,
            .stopped_at = child.run_stopped_at,
            .current_eip = executor.regs.eip,
            .eax = executor.regs.eax,
            .ebx = executor.regs.ebx,
            .ecx = executor.regs.ecx,
            .edx = executor.regs.edx,
            .esi = executor.regs.esi,
            .edi = executor.regs.edi,
            .ebp = executor.regs.ebp,
            .esp = executor.regs.esp,
            .eflags = executor.regs.flags.raw(),
            .pending_exception = executor.regs.pending_exception,
            .active_window_message = child.active_window_message,
            .active_window_handle = child.active_window_handle,
            .active_window_lparam = child.active_window_lparam,
            .ecx_0x50 = safeRead32(executor, executor.regs.ecx +% 0x50),
            .ecx_0x54 = safeRead32(executor, executor.regs.ecx +% 0x54),
            .stack_0 = safeRead32(executor, executor.regs.esp),
            .stack_4 = safeRead32(executor, executor.regs.esp +% 4),
            .stack_8 = safeRead32(executor, executor.regs.esp +% 8),
            .stack_12 = safeRead32(executor, executor.regs.esp +% 12),
        };
    }

    fn safeRead32(executor: *const Executor, address: u32) u32 {
        if (address < executor.mem.base) return 0;
        const offset: usize = @intCast(address - executor.mem.base);
        if (offset > executor.mem.data.len or 4 > executor.mem.data.len - offset) return 0;
        return std.mem.readInt(u32, executor.mem.data[offset..][0..4], .little);
    }

    fn parentRegionContains(self: *const Runtime, base: u32, size: u32) bool {
        const end = @as(u64, base) + size;
        for (self.virtual_regions[0..self.virtual_region_count]) |region| {
            const region_end = @as(u64, region.base) + region.size;
            if (base >= region.base and end <= region_end) return true;
        }
        return false;
    }

    fn parentRegionOverlaps(self: *const Runtime, base: u32, size: u32) bool {
        const end = @as(u64, base) + size;
        for (self.virtual_regions[0..self.virtual_region_count]) |region| {
            const region_end = @as(u64, region.base) + region.size;
            if (@as(u64, base) < region_end and @as(u64, region.base) < end) return true;
        }
        return false;
    }

    fn parentVirtualGap(self: *const Runtime, size: u32) ?u32 {
        var candidate = virtual_memory_start;
        while (candidate < virtual_memory_end) {
            if (size > virtual_memory_end - candidate) return null;
            var next_candidate = candidate;
            for (self.virtual_regions[0..self.virtual_region_count]) |region| {
                const region_end = @as(u64, region.base) + region.size;
                const candidate_end = @as(u64, candidate) + size;
                if (@as(u64, candidate) < region_end and @as(u64, region.base) < candidate_end) {
                    next_candidate = @intCast((region_end + 0xFFF) & ~@as(u64, 0xFFF));
                    break;
                }
            }
            if (next_candidate == candidate) return candidate;
            candidate = next_candidate;
        }
        return null;
    }

    fn argument(executor: *Executor, index: u32) u32 {
        return executor.mem.read32(executor.regs.esp + index * 4);
    }

    fn parentSlice(executor: *Executor, address: u32, length: usize) ?[]u8 {
        if (address < executor.mem.base) return null;
        const offset: usize = @intCast(address - executor.mem.base);
        if (offset > executor.mem.data.len or length > executor.mem.data.len - offset) return null;
        return executor.mem.data[offset .. offset + length];
    }

    fn guestCString(executor: *const Executor, address: u32, buffer: []u8) ?[]const u8 {
        if (address < executor.mem.base) return null;
        const offset: usize = @intCast(address - executor.mem.base);
        if (offset >= executor.mem.data.len) return null;
        var length: usize = 0;
        while (length < buffer.len and offset + length < executor.mem.data.len) : (length += 1) {
            const byte = executor.mem.data[offset + length];
            if (byte == 0) return buffer[0..length];
            buffer[length] = byte;
        }
        return null;
    }

    fn guestWideString(executor: *const Executor, address: u32, buffer: []u16) ?[]const u16 {
        if (address < executor.mem.base or address & 1 != 0) return null;
        const offset: usize = @intCast(address - executor.mem.base);
        if (offset >= executor.mem.data.len) return null;
        var length: usize = 0;
        while (length < buffer.len) : (length += 1) {
            const byte_offset = std.math.mul(usize, length, 2) catch return null;
            const absolute_offset = std.math.add(usize, offset, byte_offset) catch return null;
            if (absolute_offset > executor.mem.data.len or 2 > executor.mem.data.len - absolute_offset) return null;
            const unit = std.mem.readInt(u16, executor.mem.data[absolute_offset..][0..2], .little);
            if (unit == 0) return buffer[0..length];
            buffer[length] = unit;
        }
        return null;
    }

    fn commandImageToken(command: []const u8) []const u8 {
        const trimmed = std.mem.trimStart(u8, command, " \t\r\n");
        if (trimmed.len == 0) return trimmed;
        if (trimmed[0] == '"') {
            const end = std.mem.indexOfScalar(u8, trimmed[1..], '"') orelse return trimmed[1..];
            return trimmed[1 .. end + 1];
        }
        const end = std.mem.indexOfAny(u8, trimmed, " \t\r\n") orelse trimmed.len;
        return trimmed[0..end];
    }

    fn buildChildCommandLine(
        allocator: std.mem.Allocator,
        guest_image_path: []const u8,
        command_line_text: []const u8,
    ) ![]u8 {
        // CreateProcess passes lpCommandLine to the child as supplied. Keep
        // it byte-for-byte: rebuilding argv[0] from child_path would leak the
        // host staging path into the guest and can break self-extracting
        // installers' /SL5 source-file handoff.
        if (command_line_text.len != 0)
            return allocator.dupe(u8, command_line_text);
        return command_line.build(allocator, guest_image_path, &.{});
    }

    fn normalizeWindowsPath(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
        const normalized = try allocator.dupe(u8, raw);
        for (normalized) |*byte| if (byte.* == '\\') {
            byte.* = '/';
        };
        return normalized;
    }

    fn isDriveQualifiedPath(path: []const u8) bool {
        return path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':';
    }

    fn realpathAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
        const path_z = try allocator.dupeZ(u8, path);
        defer allocator.free(path_z);
        const buffer = try allocator.alloc(u8, std.posix.PATH_MAX);
        defer allocator.free(buffer);
        const resolved = std.c.realpath(path_z.ptr, buffer.ptr) orelse return error.HostPathNotFound;
        return allocator.dupe(u8, std.mem.sliceTo(resolved, 0));
    }

    fn canonicalPathIsWithin(parent: []const u8, target: []const u8) bool {
        if (std.mem.eql(u8, parent, "/")) return target.len > 1 and target[0] == '/';
        if (target.len <= parent.len or !std.mem.startsWith(u8, target, parent)) return false;
        return target[parent.len] == '/';
    }

    fn resolveGuestPath(self: *Runtime, parent: *Executor, raw: []const u8) ![]u8 {
        const normalized = try normalizeWindowsPath(self.allocator, raw);
        defer self.allocator.free(normalized);
        const sandboxed = parent.pe32_yukileopard_sandbox_root.len != 0;
        if (normalized.len == 0 or (sandboxed and std.mem.startsWith(u8, normalized, "//"))) {
            return error.ChildPathOutsideParentDirectory;
        }
        const parent_dir = std.fs.path.dirname(self.parent_image_path) orelse ".";
        const mapped_temp = try self.mapInstallerTempGuestPath(normalized);
        defer if (mapped_temp) |mapped| self.allocator.free(mapped);
        if (isDriveQualifiedPath(normalized) and mapped_temp == null) return error.ChildPathOutsideParentDirectory;
        const guest_relative = mapped_temp orelse normalized;
        const joined = if (mapped_temp == null and std.fs.path.isAbsolute(guest_relative))
            try self.allocator.dupe(u8, guest_relative)
        else
            try std.fs.path.join(self.allocator, &.{ parent_dir, guest_relative });
        defer self.allocator.free(joined);
        const resolved = try std.fs.path.resolve(self.allocator, &.{joined});
        defer self.allocator.free(resolved);
        const target_real = try realpathAlloc(self.allocator, resolved);
        errdefer self.allocator.free(target_real);
        if (sandboxed) {
            const sandbox_root = try realpathAlloc(self.allocator, parent.pe32_yukileopard_sandbox_root);
            defer self.allocator.free(sandbox_root);
            if (!canonicalPathIsWithin(sandbox_root, target_real)) return error.ChildPathOutsideParentDirectory;
        }
        return target_real;
    }

    fn mapInstallerTempGuestPath(self: *Runtime, path: []const u8) !?[]u8 {
        const prefix = "C:/Windows/Temp/";
        if (!std.ascii.startsWithIgnoreCase(path, prefix)) return null;
        const suffix = path[prefix.len..];
        const separator = std.mem.indexOfScalar(u8, suffix, '/') orelse return null;
        const folder = suffix[0..separator];
        if (folder.len < 12 or folder.len > 19 or
            !std.ascii.startsWithIgnoreCase(folder, "is-") or
            !std.ascii.endsWithIgnoreCase(folder, ".tmp")) return null;
        const random = folder[3 .. folder.len - 4];
        if (random.len < 5 or random.len > 12) return null;
        for (random) |byte| if (!std.ascii.isAlphanumeric(byte)) return null;
        const file_suffix = suffix[separator + 1 ..];
        if (file_suffix.len == 0) return null;
        var components = std.mem.splitScalar(u8, file_suffix, '/');
        while (components.next()) |component| {
            if (component.len == 0 or std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) return null;
        }
        return try std.fs.path.join(self.allocator, &.{ ".rosette-windows-temp", suffix });
    }

    fn createProcessA(self: *Runtime, parent: *Executor) u32 {
        self.create_process_calls += 1;
        const application_name_address = argument(parent, 0);
        const command_line_address = argument(parent, 1);
        var path_buffer: [4096]u8 = undefined;
        const command_line_text = if (command_line_address == 0) "" else guestCString(parent, command_line_address, &path_buffer) orelse {
            parent.win32_last_error = 87;
            return 0;
        };
        var app_buffer: [4096]u8 = undefined;
        const app_text = if (application_name_address == 0) null else guestCString(parent, application_name_address, &app_buffer) orelse {
            parent.win32_last_error = 87;
            return 0;
        };
        return self.createProcessFromText(parent, app_text, command_line_text);
    }

    fn createProcessW(self: *Runtime, parent: *Executor) u32 {
        self.create_process_calls += 1;
        const application_name_address = argument(parent, 0);
        const command_line_address = argument(parent, 1);
        var command_line_storage: [4096]u16 = undefined;
        const command_line_units = if (command_line_address == 0) null else guestWideString(parent, command_line_address, &command_line_storage) orelse {
            parent.win32_last_error = 87;
            return 0;
        };
        const command_line_text = if (command_line_units) |units|
            std.unicode.utf16LeToUtf8Alloc(self.allocator, units) catch {
                parent.win32_last_error = 8;
                return 0;
            }
        else
            self.allocator.dupe(u8, "") catch {
                parent.win32_last_error = 8;
                return 0;
            };
        defer self.allocator.free(command_line_text);

        var application_name_storage: [4096]u16 = undefined;
        const application_name_units = if (application_name_address == 0) null else guestWideString(parent, application_name_address, &application_name_storage) orelse {
            parent.win32_last_error = 87;
            return 0;
        };
        const application_name_text = if (application_name_units) |units|
            std.unicode.utf16LeToUtf8Alloc(self.allocator, units) catch {
                parent.win32_last_error = 8;
                return 0;
            }
        else
            null;
        defer if (application_name_text) |text| self.allocator.free(text);
        return self.createProcessFromText(parent, application_name_text, command_line_text);
    }

    fn createProcessFromText(self: *Runtime, parent: *Executor, application_name: ?[]const u8, command_line_text: []const u8) u32 {
        fileTrace(
            "PE32_PROCESS create_request caller_eip=0x{X:0>8} parent_image='{s}' app='{s}' command_line='{s}' creation_flags=0x{X:0>8}\n",
            .{ parent.regs.eip, parent.pe32_image_path, application_name orelse "<from-command-line>", command_line_text, argument(parent, 5) },
        );
        if (self.child != null) {
            fileTrace("PE32_PROCESS create_failure phase=existing_child caller_eip=0x{X:0>8}\n", .{parent.regs.eip});
            parent.win32_last_error = 87; // ERROR_INVALID_PARAMETER
            return 0;
        }
        const process_info_address = argument(parent, 9);
        if (process_info_address == 0 or parentSlice(parent, process_info_address, 16) == null) {
            fileTrace("PE32_PROCESS create_failure phase=process_information caller_eip=0x{X:0>8} process_info=0x{X:0>8}\n", .{ parent.regs.eip, process_info_address });
            parent.win32_last_error = 87;
            return 0;
        }
        const raw_path = application_name orelse commandImageToken(command_line_text);
        if (raw_path.len == 0) {
            fileTrace("PE32_PROCESS create_failure phase=empty_image_path caller_eip=0x{X:0>8}\n", .{parent.regs.eip});
            parent.win32_last_error = 87;
            return 0;
        }
        const child_path = self.resolveGuestPath(parent, raw_path) catch {
            fileTrace("PE32_PROCESS create_failure phase=resolve_path caller_eip=0x{X:0>8} raw_path='{s}'\n", .{ parent.regs.eip, raw_path });
            parent.win32_last_error = 2; // ERROR_FILE_NOT_FOUND
            return 0;
        };
        defer self.allocator.free(child_path);

        const image_bytes = std.Io.Dir.cwd().readFileAlloc(self.io, child_path, self.allocator, max_image_bytes) catch {
            fileTrace("PE32_PROCESS create_failure phase=read_image caller_eip=0x{X:0>8} path='{s}'\n", .{ parent.regs.eip, child_path });
            parent.win32_last_error = 2; // ERROR_FILE_NOT_FOUND
            return 0;
        };
        dumpChildImageIfRequested(self.io, image_bytes);
        const parsed_image = parser.parse(self.allocator, image_bytes) catch {
            fileTrace("PE32_PROCESS create_failure phase=parse_image caller_eip=0x{X:0>8} path='{s}' bytes={d}\n", .{ parent.regs.eip, child_path, image_bytes.len });
            self.allocator.free(image_bytes);
            parent.win32_last_error = 193; // ERROR_BAD_EXE_FORMAT
            return 0;
        };
        if (parsed_image.isPe32Plus() or parsed_image.machine != 0x014C) {
            fileTrace("PE32_PROCESS create_failure phase=architecture caller_eip=0x{X:0>8} path='{s}' machine=0x{X:0>4} pe32_plus={}\n", .{ parent.regs.eip, child_path, parsed_image.machine, parsed_image.isPe32Plus() });
            self.allocator.free(parsed_image.sections);
            self.allocator.free(image_bytes);
            parent.win32_last_error = 193;
            return 0;
        }
        var import_directory = imports.parseImportDirectory(self.allocator, image_bytes, &parsed_image) catch {
            fileTrace("PE32_PROCESS create_failure phase=imports caller_eip=0x{X:0>8} path='{s}'\n", .{ parent.regs.eip, child_path });
            self.allocator.free(parsed_image.sections);
            self.allocator.free(image_bytes);
            parent.win32_last_error = 193;
            return 0;
        };

        const child_executor = self.allocator.create(Executor) catch {
            fileTrace("PE32_PROCESS create_failure phase=executor_alloc caller_eip=0x{X:0>8} path='{s}'\n", .{ parent.regs.eip, child_path });
            import_directory.deinit(self.allocator);
            self.allocator.free(parsed_image.sections);
            self.allocator.free(image_bytes);
            parent.win32_last_error = 8; // ERROR_NOT_ENOUGH_MEMORY
            return 0;
        };
        child_executor.* = Executor.init(self.allocator, child_memory_size);
        child_executor.setRawX86PeMode();
        child_executor.mem.base = child_memory_base;
        child_executor.pe32_main_module_base = child_image_base;
        child_executor.pe32_main_module_size = parsed_image.size_of_image;
        child_executor.pe32_yukileopard_sandbox_root = parent.pe32_yukileopard_sandbox_root;
        child_executor.process_api_context = self;
        child_executor.process_api_handler = processApi;
        child_executor.pe32_window_host = self.window_host;
        win32_thunks.register_win32_console_thunks(child_executor);
        win32_thunks.register_dynamic_iat_targets(child_executor);
        // CreateProcess may load the child away from its preferred base, as
        // Windows does when the parent image already occupies that address.
        // The mapper applies PE32 HIGHLOW relocations and rejects images that
        // cannot safely be moved.
        const mapped = image_loader.mapAtBase(child_executor, image_bytes, &parsed_image, child_image_base) catch {
            fileTrace("PE32_PROCESS create_failure phase=image_map caller_eip=0x{X:0>8} path='{s}' base=0x{X:0>8}\n", .{ parent.regs.eip, child_path, child_image_base });
            child_executor.deinit();
            self.allocator.destroy(child_executor);
            import_directory.deinit(self.allocator);
            self.allocator.free(parsed_image.sections);
            self.allocator.free(image_bytes);
            parent.win32_last_error = 193;
            return 0;
        };

        const teb_size: u32 = 0x1000;
        const teb_base = child_image_base + parsed_image.size_of_image;
        const stack_base = teb_base + child_stack_reserve;
        child_executor.pe32_stack_start = teb_base;
        child_executor.pe32_stack_size = child_stack_reserve;
        child_executor.regs.eip = mapped.entry;
        child_executor.regs.esp = stack_base - 16;
        child_executor.regs.ebp = child_executor.regs.esp;
        child_executor.mem.stack_hint = child_executor.regs.esp;
        child_executor.regs.cs = 0x23;
        child_executor.regs.ds = 0x2B;
        child_executor.regs.ss = 0x2B;
        child_executor.regs.fs = 0x3B;
        child_executor.regs.fs_desc.base = teb_base;
        child_executor.regs.fs_desc.limit = teb_size - 1;
        child_executor.mem.write32(teb_base, std.math.maxInt(u32));
        child_executor.mem.write32(teb_base + 4, teb_base + teb_size);
        child_executor.mem.write32(teb_base + 8, stack_base);
        child_executor.mem.write32(teb_base + 0x18, teb_base);
        child_executor.mem.write32(teb_base + 0x20, 1);
        child_executor.mem.write32(teb_base + 0x24, 2);

        const tls_layout = pe32_tls_runtime.initialize(child_executor, &parsed_image, child_image_base) catch {
            fileTrace("PE32_PROCESS create_failure phase=tls caller_eip=0x{X:0>8} path='{s}' base=0x{X:0>8}\n", .{ parent.regs.eip, child_path, child_image_base });
            child_executor.deinit();
            self.allocator.destroy(child_executor);
            import_directory.deinit(self.allocator);
            self.allocator.free(parsed_image.sections);
            self.allocator.free(image_bytes);
            parent.win32_last_error = 193; // ERROR_BAD_EXE_FORMAT: unsupported or invalid static TLS layout.
            return 0;
        };

        const built_command_line = buildChildCommandLine(
            self.allocator,
            raw_path,
            command_line_text,
        ) catch {
            fileTrace("PE32_PROCESS create_failure phase=command_line caller_eip=0x{X:0>8} path='{s}'\n", .{ parent.regs.eip, child_path });
            child_executor.deinit();
            self.allocator.destroy(child_executor);
            import_directory.deinit(self.allocator);
            self.allocator.free(parsed_image.sections);
            self.allocator.free(image_bytes);
            parent.win32_last_error = 8;
            return 0;
        };
        const owned_path = self.allocator.dupe(u8, child_path) catch {
            fileTrace("PE32_PROCESS create_failure phase=path_copy caller_eip=0x{X:0>8} path='{s}'\n", .{ parent.regs.eip, child_path });
            self.allocator.free(built_command_line);
            child_executor.deinit();
            self.allocator.destroy(child_executor);
            import_directory.deinit(self.allocator);
            self.allocator.free(parsed_image.sections);
            self.allocator.free(image_bytes);
            parent.win32_last_error = 8;
            return 0;
        };
        child_executor.pe32_image_path = owned_path;
        // CreateProcess inherits the parent's current directory when
        // lpCurrentDirectory is null. A self-extracting parent may remove its
        // temporary image directory as soon as the child starts, so the child
        // must not use its image path as the compatibility-tree anchor.
        child_executor.pe32_working_directory = if (parent.pe32_working_directory.len != 0)
            parent.pe32_working_directory
        else if (parent.pe32_yukileopard_sandbox_root.len != 0)
            parent.pe32_yukileopard_sandbox_root
        else
            std.fs.path.dirname(parent.pe32_image_path) orelse ".";

        var child = Child{
            .executor = child_executor,
            .image = parsed_image,
            .image_bytes = image_bytes,
            .import_directory = import_directory,
            .image_path = owned_path,
            .command_line_bytes = built_command_line,
        };
        _ = child.addRegion(child_image_base, parsed_image.size_of_image);
        _ = child.addRegion(teb_base, child_stack_reserve);
        child_executor.pe32_command_line = child.command_line_bytes;
        if (fileTraceEnabled()) std.debug.print(
            "PE32_PROCESS child image='{s}' working_directory='{s}' command_line='{s}' image_base=0x{X:0>8} entry=0x{X:0>8} image_size=0x{X:0>8} sha256={s} tls_vector=0x{X:0>8} tls_block=0x{X:0>8} tls_template={d}\n",
            .{ child_path, child_executor.pe32_working_directory, child.command_line_bytes, child_image_base, mapped.entry, parsed_image.size_of_image, sha256Hex(image_bytes), tls_layout.vector, tls_layout.block orelse 0, tls_layout.template_size },
        );

        for (child.import_directory.descriptors) |descriptor| {
            execution_engine.addIatEntryForModule(child_executor, child_image_base + descriptor.iat_rva, descriptor.dll_name, descriptor.canonicalFunctionName());
        }
        const creation_flags = argument(parent, 5);
        child.suspended = (creation_flags & 0x4) != 0; // CREATE_SUSPENDED
        child.resumed = !child.suspended;
        self.child = child;
        if (self.child) |*child_process| {
            const module_search_root = if (child_process.executor.pe32_yukileopard_sandbox_root.len != 0)
                child_process.executor.pe32_yukileopard_sandbox_root
            else
                child_process.executor.pe32_working_directory;
            self.child_modules = child_module_runtime.Runtime.init(self.allocator, self.io, child_process.image_path, module_search_root);
            if (self.child_modules) |*modules| modules.bind(child_process.executor);
        }

        const process_info = parentSlice(parent, process_info_address, 16).?;
        std.mem.writeInt(u32, process_info[0..4], process_handle, .little);
        std.mem.writeInt(u32, process_info[4..8], main_thread_handle, .little);
        std.mem.writeInt(u32, process_info[8..12], 1, .little);
        std.mem.writeInt(u32, process_info[12..16], 2, .little);
        if (!child.suspended) {
            // CreateProcess without CREATE_SUSPENDED makes the child runnable
            // before the parent continues. Give it a bounded first slice so
            // self-extracting launchers cannot remove its bootstrap files
            // before the child reads its own setup resources.
            _ = self.runResumedChild(1_000_000);
        }
        fileTrace("PE32_PROCESS create_success child_image='{s}' image_base=0x{X:0>8} entry=0x{X:0>8} suspended={} child_run_steps={d}\n", .{ child_path, child_image_base, mapped.entry, self.child.?.suspended, self.child.?.run_steps });
        parent.win32_last_error = 0;
        return 1;
    }

    fn virtualAllocEx(self: *Runtime, parent: *Executor) u32 {
        self.virtual_alloc_calls += 1;
        const child = if (self.child) |*value| value else {
            parent.win32_last_error = 87;
            return 0;
        };
        if (argument(parent, 0) != process_handle) {
            parent.win32_last_error = 6; // ERROR_INVALID_HANDLE
            return 0;
        }
        const requested = argument(parent, 1);
        const size = argument(parent, 2);
        const allocation_type = argument(parent, 3);
        const protection = argument(parent, 4);
        if (size == 0 or (allocation_type & 0x3000) != 0x3000) {
            parent.win32_last_error = 87;
            return 0;
        }
        const aligned_size_u64 = (@as(u64, size) + 0xFFF) & ~@as(u64, 0xFFF);
        if (aligned_size_u64 > std.math.maxInt(u32)) {
            parent.win32_last_error = 8;
            return 0;
        }
        const aligned_size: u32 = @intCast(aligned_size_u64);
        const base = if (requested == 0) blk: {
            const aligned_base = (child.allocation_cursor + 0xFFF) & ~@as(u32, 0xFFF);
            break :blk aligned_base;
        } else requested & ~@as(u32, 0xFFF);
        if (!child.addRegion(base, aligned_size)) {
            parent.win32_last_error = 8;
            return 0;
        }
        const effective_protection = effectiveAllocationProtection(allocation_type, protection);
        if (!child.executor.setCodeTextProtection(base, aligned_size, effective_protection)) {
            child.region_count -= 1;
            parent.win32_last_error = 8;
            return 0;
        }
        child.allocation_cursor = std.math.add(u32, base, aligned_size) catch {
            _ = child.executor.removeCodeTextProtection(base, aligned_size);
            child.region_count -= 1;
            parent.win32_last_error = 8;
            return 0;
        };
        const offset: usize = @intCast(base - child.executor.mem.base);
        @memset(child.executor.mem.data[offset .. offset + aligned_size], 0);
        if (virtualMemoryTraceEnabled()) std.debug.print("PE32_VIRTUAL_ALLOC domain=child-ex base=0x{X:0>8} size=0x{X:0>8} flags=0x{X:0>8} protect=0x{X:0>8} executable={}\n", .{ base, aligned_size, allocation_type, effective_protection, code_text.protectionIsExecutable(effective_protection) });
        parent.win32_last_error = 0;
        return base;
    }

    fn virtualAlloc(self: *Runtime, executor: *Executor) u32 {
        self.virtual_alloc_calls += 1;
        const protection = argument(executor, 3);
        const child = if (self.child) |*value| value else return self.virtualAllocParent(executor, protection);
        if (child.executor != executor) {
            // CreateProcess keeps the loader alive while its child runs.
            // Calls made by that original loader still belong to its own
            // VirtualAlloc arena; the presence of a child must not redirect
            // or reject parent allocations.
            return self.virtualAllocParent(executor, protection);
        }

        const requested = argument(executor, 0);
        const size = argument(executor, 1);
        const allocation_type = argument(executor, 2);
        const allocation_flags = allocation_type & 0x3000;
        if (size == 0 or allocation_flags == 0) {
            executor.win32_last_error = 87; // ERROR_INVALID_PARAMETER
            return 0;
        }
        const rounded_size_u64 = (@as(u64, size) + 0xFFF) & ~@as(u64, 0xFFF);
        if (rounded_size_u64 > std.math.maxInt(u32)) {
            executor.win32_last_error = 8; // ERROR_NOT_ENOUGH_MEMORY
            return 0;
        }
        const rounded_size: u32 = @intCast(rounded_size_u64);
        const base = if (requested == 0) blk: {
            const aligned_base = (child.allocation_cursor + 0xFFF) & ~@as(u32, 0xFFF);
            break :blk aligned_base;
        } else requested & ~@as(u32, 0xFFF);

        // MEM_COMMIT may target an already reserved range. Treat that as a
        // commit within the child reservation; a fresh allocation still has
        // to claim a non-overlapping bounded region.
        if (allocation_flags == 0x1000 and requested != 0) {
            if (!child.regionContains(base, rounded_size)) {
                executor.win32_last_error = 8;
                return 0;
            }
        } else {
            if (!child.addRegion(base, rounded_size)) {
                if (virtualMemoryTraceEnabled()) std.debug.print(
                    "PE32_VIRTUAL_ALLOC_FAIL domain=child reason=range_or_overlap requested=0x{X:0>8} base=0x{X:0>8} size=0x{X:0>8} " ++
                        "cursor=0x{X:0>8} arena=0x{X:0>8}..0x{X:0>8} regions={d}/{d} eip=0x{X:0>8}\n",
                    .{ requested, base, rounded_size, child.allocation_cursor, child_memory_base, child_memory_end, child.region_count, child.regions.len, executor.regs.eip },
                );
                executor.win32_last_error = 8;
                return 0;
            }
            child.allocation_cursor = std.math.add(u32, base, rounded_size) catch {
                executor.win32_last_error = 8;
                return 0;
            };
        }
        const effective_protection = effectiveAllocationProtection(allocation_flags, protection);
        if (!executor.setCodeTextProtection(base, rounded_size, effective_protection)) {
            if (!(allocation_flags == 0x1000 and requested != 0)) child.region_count -= 1;
            executor.win32_last_error = 8;
            return 0;
        }
        const offset: usize = @intCast(base - executor.mem.base);
        @memset(executor.mem.data[offset .. offset + rounded_size], 0);
        if (virtualMemoryTraceEnabled()) std.debug.print("PE32_VIRTUAL_ALLOC domain=child base=0x{X:0>8} size=0x{X:0>8} flags=0x{X:0>8} protect=0x{X:0>8} executable={}\n", .{ base, rounded_size, allocation_type, effective_protection, code_text.protectionIsExecutable(effective_protection) });
        executor.win32_last_error = 0;
        return base;
    }

    fn virtualAllocParent(self: *Runtime, executor: *Executor, protection: u32) u32 {
        const requested = argument(executor, 0);
        const size = argument(executor, 1);
        const allocation_flags = argument(executor, 2) & 0x3000;
        if (size == 0 or allocation_flags == 0) {
            executor.win32_last_error = 87; // ERROR_INVALID_PARAMETER
            return 0;
        }
        const rounded_size_u64 = (@as(u64, size) + 0xFFF) & ~@as(u64, 0xFFF);
        if (rounded_size_u64 > std.math.maxInt(u32)) {
            executor.win32_last_error = 8; // ERROR_NOT_ENOUGH_MEMORY
            return 0;
        }
        const rounded_size: u32 = @intCast(rounded_size_u64);

        if (allocation_flags == 0x1000 and requested != 0) {
            const base = requested & ~@as(u32, 0xFFF);
            if (!parentRegionContains(self, base, rounded_size)) {
                executor.win32_last_error = 8;
                return 0;
            }
            const memory = parentSlice(executor, base, @intCast(rounded_size)) orelse {
                executor.win32_last_error = 8;
                return 0;
            };
            const effective_protection = effectiveAllocationProtection(allocation_flags, protection);
            if (!executor.setCodeTextProtection(base, rounded_size, effective_protection)) {
                executor.win32_last_error = 8;
                return 0;
            }
            @memset(memory, 0);
            if (virtualMemoryTraceEnabled()) std.debug.print("PE32_VIRTUAL_ALLOC domain=parent base=0x{X:0>8} size=0x{X:0>8} flags=0x{X:0>8} protect=0x{X:0>8} executable={}\n", .{ base, rounded_size, allocation_flags, effective_protection, code_text.protectionIsExecutable(effective_protection) });
            executor.win32_last_error = 0;
            return base;
        }

        // A NULL address with MEM_COMMIT is used by real PE32 runtimes to ask
        // for a fresh region. Back it with a bounded reserve+commit in our
        // guest arena; a non-NULL MEM_COMMIT still must target an existing
        // reservation, as above.
        const base = if (requested != 0)
            requested & ~@as(u32, 0xFFF)
        else
            parentVirtualGap(self, rounded_size) orelse {
                if (virtualMemoryTraceEnabled()) std.debug.print(
                    "PE32_VIRTUAL_ALLOC_FAIL domain=parent reason=arena_full requested=0x{X:0>8} size=0x{X:0>8} rounded=0x{X:0>8} " ++
                        "arena=0x{X:0>8}..0x{X:0>8} regions={d}/{d} eip=0x{X:0>8}\n",
                    .{ requested, size, rounded_size, virtual_memory_start, virtual_memory_end, self.virtual_region_count, self.virtual_regions.len, executor.regs.eip },
                );
                executor.win32_last_error = 8;
                return 0;
            };
        const end = @as(u64, base) + rounded_size;
        if (base < virtual_memory_start or end > virtual_memory_end or self.virtual_region_count == self.virtual_regions.len or parentRegionOverlaps(self, base, rounded_size)) {
            if (virtualMemoryTraceEnabled()) std.debug.print(
                "PE32_VIRTUAL_ALLOC_FAIL domain=parent reason=range_or_overlap requested=0x{X:0>8} base=0x{X:0>8} size=0x{X:0>8} " ++
                    "arena=0x{X:0>8}..0x{X:0>8} regions={d}/{d} overlaps={any} eip=0x{X:0>8}\n",
                .{ requested, base, rounded_size, virtual_memory_start, virtual_memory_end, self.virtual_region_count, self.virtual_regions.len, parentRegionOverlaps(self, base, rounded_size), executor.regs.eip },
            );
            executor.win32_last_error = 8;
            return 0;
        }
        const memory = parentSlice(executor, base, @intCast(rounded_size)) orelse {
            executor.win32_last_error = 8;
            return 0;
        };
        @memset(memory, 0);
        self.virtual_regions[self.virtual_region_count] = .{ .base = base, .size = rounded_size };
        self.virtual_region_count += 1;
        const effective_protection = effectiveAllocationProtection(allocation_flags, protection);
        if (!executor.setCodeTextProtection(base, rounded_size, effective_protection)) {
            self.virtual_region_count -= 1;
            executor.win32_last_error = 8;
            return 0;
        }
        if (virtualMemoryTraceEnabled()) std.debug.print("PE32_VIRTUAL_ALLOC domain=parent base=0x{X:0>8} size=0x{X:0>8} flags=0x{X:0>8} protect=0x{X:0>8} executable={}\n", .{ base, rounded_size, allocation_flags, effective_protection, code_text.protectionIsExecutable(effective_protection) });
        executor.win32_last_error = 0;
        return base;
    }

    fn virtualFree(self: *Runtime, executor: *Executor) u32 {
        const child = if (self.child) |*value| value else return self.virtualFreeParent(executor);
        if (child.executor != executor) {
            // The runtime services both address spaces. A parent free remains
            // valid after child creation and must be checked against the
            // parent's recorded reservations.
            return self.virtualFreeParent(executor);
        }

        const address = argument(executor, 0);
        const size = argument(executor, 1);
        const free_type = argument(executor, 2);
        if ((free_type & 0x8000) != 0) { // MEM_RELEASE
            if (size != 0) {
                executor.win32_last_error = 87;
                return 0;
            }
            for (child.regions[0..child.region_count], 0..) |region, index| {
                if (region.base != address) continue;
                const offset: usize = @intCast(region.base - executor.mem.base);
                @memset(executor.mem.data[offset .. offset + region.size], 0);
                _ = executor.removeCodeTextProtection(region.base, region.size);
                std.mem.copyForwards(Region, child.regions[index .. child.region_count - 1], child.regions[index + 1 .. child.region_count]);
                child.region_count -= 1;
                executor.win32_last_error = 0;
                return 1;
            }
            executor.win32_last_error = 487; // ERROR_INVALID_ADDRESS
            return 0;
        }
        if ((free_type & 0x4000) != 0) { // MEM_DECOMMIT
            const rounded_size_u64 = (@as(u64, size) + 0xFFF) & ~@as(u64, 0xFFF);
            if (size == 0 or rounded_size_u64 > std.math.maxInt(u32) or !child.regionContains(address, @intCast(rounded_size_u64))) {
                executor.win32_last_error = 487;
                return 0;
            }
            const offset: usize = @intCast(address - executor.mem.base);
            @memset(executor.mem.data[offset .. offset + @as(usize, @intCast(rounded_size_u64))], 0);
            _ = executor.setCodeTextProtection(address, @intCast(rounded_size_u64), page_noaccess);
            executor.win32_last_error = 0;
            return 1;
        }
        executor.win32_last_error = 87;
        return 0;
    }

    fn virtualFreeParent(self: *Runtime, executor: *Executor) u32 {
        const address = argument(executor, 0);
        const size = argument(executor, 1);
        const free_type = argument(executor, 2);
        if ((free_type & 0x8000) != 0) { // MEM_RELEASE
            if (size != 0) {
                executor.win32_last_error = 87;
                return 0;
            }
            for (self.virtual_regions[0..self.virtual_region_count], 0..) |region, index| {
                if (region.base != address) continue;
                const memory = parentSlice(executor, region.base, @intCast(region.size)) orelse {
                    executor.win32_last_error = 487;
                    return 0;
                };
                @memset(memory, 0);
                _ = executor.removeCodeTextProtection(region.base, region.size);
                std.mem.copyForwards(Region, self.virtual_regions[index .. self.virtual_region_count - 1], self.virtual_regions[index + 1 .. self.virtual_region_count]);
                self.virtual_region_count -= 1;
                executor.win32_last_error = 0;
                return 1;
            }
            executor.win32_last_error = 487; // ERROR_INVALID_ADDRESS
            return 0;
        }
        if ((free_type & 0x4000) != 0) { // MEM_DECOMMIT
            const rounded_size_u64 = (@as(u64, size) + 0xFFF) & ~@as(u64, 0xFFF);
            if (size == 0 or rounded_size_u64 > std.math.maxInt(u32)) {
                executor.win32_last_error = 487;
                return 0;
            }
            const rounded_size: u32 = @intCast(rounded_size_u64);
            if (!parentRegionContains(self, address, rounded_size)) {
                executor.win32_last_error = 487;
                return 0;
            }
            const memory = parentSlice(executor, address, @intCast(rounded_size)) orelse {
                executor.win32_last_error = 487;
                return 0;
            };
            @memset(memory, 0);
            _ = executor.setCodeTextProtection(address, rounded_size, page_noaccess);
            executor.win32_last_error = 0;
            return 1;
        }
        executor.win32_last_error = 87;
        return 0;
    }

    fn writeProcessMemory(self: *Runtime, parent: *Executor) u32 {
        self.write_memory_calls += 1;
        const child = if (self.child) |*value| value else {
            parent.win32_last_error = 87;
            return 0;
        };
        if (argument(parent, 0) != process_handle) {
            parent.win32_last_error = 6;
            return 0;
        }
        const remote_address = argument(parent, 1);
        const local_address = argument(parent, 2);
        const size_u32 = argument(parent, 3);
        const size: usize = @intCast(size_u32);
        const source = parentSlice(parent, local_address, size) orelse {
            parent.win32_last_error = 998; // ERROR_NOACCESS
            return 0;
        };
        if (!child.regionContains(remote_address, size_u32) or remote_address < child.executor.mem.base) {
            parent.win32_last_error = 998;
            return 0;
        }
        const remote_offset: usize = @intCast(remote_address - child.executor.mem.base);
        @memcpy(child.executor.mem.data[remote_offset .. remote_offset + size], source);
        const written_address = argument(parent, 4);
        if (written_address != 0) {
            const written = parentSlice(parent, written_address, 4) orelse {
                parent.win32_last_error = 998;
                return 0;
            };
            std.mem.writeInt(u32, written[0..4], size_u32, .little);
        }
        parent.win32_last_error = 0;
        return 1;
    }

    fn createRemoteThread(self: *Runtime, parent: *Executor) u32 {
        self.remote_thread_calls += 1;
        const child = if (self.child) |*value| value else {
            parent.win32_last_error = 87;
            return 0;
        };
        if (argument(parent, 0) != process_handle or child.remote_thread_created) {
            parent.win32_last_error = 6;
            return 0;
        }
        const start_address = argument(parent, 3);
        const parameter = argument(parent, 4);
        const load_library = execution_engine.lookupIatFunctionPointer(parent, "LoadLibraryA") orelse {
            parent.win32_last_error = 127; // ERROR_PROC_NOT_FOUND
            return 0;
        };
        if (start_address != load_library) {
            parent.win32_last_error = 87;
            return 0;
        }
        var remote_path_buffer: [4096]u8 = undefined;
        const remote_path = guestCString(child.executor, parameter, &remote_path_buffer) orelse {
            parent.win32_last_error = 998;
            return 0;
        };
        const dll_loaded = self.loadDll(child, remote_path) catch |err| blk: {
            std.log.warn("PE32 guest DLL load failed: {s}", .{@errorName(err)});
            break :blk false;
        };
        if (!dll_loaded) {
            parent.win32_last_error = 126; // ERROR_MOD_NOT_FOUND
            return 0;
        }
        child.remote_thread_created = true;
        child.remote_thread_finished = true;
        child.remote_thread_exit_code = child_dll_base;
        const thread_id_address = argument(parent, 6);
        if (thread_id_address != 0) {
            const out = parentSlice(parent, thread_id_address, 4) orelse {
                parent.win32_last_error = 998;
                return 0;
            };
            std.mem.writeInt(u32, out[0..4], 3, .little);
        }
        parent.win32_last_error = 0;
        return remote_thread_handle;
    }

    fn loadDll(self: *Runtime, child: *Child, raw_path: []const u8) anyerror!bool {
        // YukiLeopard admission is separate from ordinary trusted PE32 runs.
        // The explicit file root is empty unless an admitted YukiLeopard run
        // supplies one; imported code still executes as translated guest code.
        const full_path = try self.resolveDllPath(raw_path);
        errdefer self.allocator.free(full_path);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(self.io, full_path, self.allocator, max_image_bytes);
        errdefer self.allocator.free(bytes);

        var image = try parser.parse(self.allocator, bytes);
        errdefer self.allocator.free(image.sections);
        if (image.isPe32Plus() or image.machine != fmt.coff.machine_i386 or image.image_base != child_dll_base) return error.UnsupportedDllLayout;
        if ((image.coff_characteristics & 0x2000) == 0) return error.NotADll;
        const entry_section = image.sectionForRva(image.entry_rva) orelse return error.InvalidModuleEntryPoint;
        if (image.entry_rva == 0 or !entry_section.isExecutable()) return error.InvalidModuleEntryPoint;
        if (image.dataDirectory(9) != null) return error.ModuleTlsUnsupported;
        if (image.dataDirectory(13) != null) return error.ModuleDelayImportsUnsupported;
        var import_directory = try imports.parseImportDirectory(self.allocator, bytes, &image);
        errdefer import_directory.deinit(self.allocator);
        var missing_imports: usize = 0;
        var first_missing_import: ?imports.ImportDescriptor = null;
        for (import_directory.descriptors) |descriptor| {
            if (child.executor.import_table.contains(descriptor.canonicalFunctionName())) continue;
            missing_imports += 1;
            if (first_missing_import == null) first_missing_import = descriptor;
        }
        if (missing_imports != 0) {
            const first = first_missing_import.?;
            std.log.warn(
                "PE32 child DLL has {d} unresolved imports; first={s}!{s}",
                .{ missing_imports, first.dll_name, first.function_name },
            );
            for (import_directory.descriptors) |descriptor| {
                if (child.executor.import_table.contains(descriptor.canonicalFunctionName())) continue;
                std.log.warn("PE32 child DLL unresolved import: {s}!{s}", .{ descriptor.dll_name, descriptor.canonicalFunctionName() });
            }
            return error.UnresolvedDllImports;
        }
        if (!child.addRegion(child_dll_base, image.size_of_image)) return error.ChildAddressConflict;
        errdefer child.region_count -= 1;
        _ = try image_loader.mapPreferredBase(child.executor, bytes, &image, child_dll_base);
        for (import_directory.descriptors) |descriptor| {
            execution_engine.addIatEntryForModule(child.executor, child_dll_base + descriptor.iat_rva, descriptor.dll_name, descriptor.canonicalFunctionName());
        }

        child.dll_path = full_path;
        child.dll_bytes = bytes;
        child.dll_image = image;
        child.dll_import_directory = import_directory;
        child.dll_attach_succeeded = self.runDllEntry(child, child_dll_base + image.entry_rva);
        return child.dll_attach_succeeded;
    }

    /// Match PE32 application-local DLL lookup: guest names resolve beside the
    /// parent image and do not become arbitrary native host library paths.
    /// This is loader search behavior, separate from YukiLeopard file access
    /// containment for an admitted run.
    fn resolveDllPath(self: *Runtime, raw: []const u8) ![]u8 {
        const normalized = try normalizeWindowsPath(self.allocator, raw);
        defer self.allocator.free(normalized);
        if (normalized.len == 0 or std.fs.path.isAbsolute(normalized) or isDriveQualifiedPath(normalized) or
            std.mem.startsWith(u8, normalized, "//")) return error.DllPathOutsideParentDirectory;
        var components = std.mem.splitScalar(u8, normalized, '/');
        while (components.next()) |component| {
            if (std.mem.eql(u8, component, "..")) return error.DllPathOutsideParentDirectory;
        }

        const parent_dir = std.fs.path.dirname(self.parent_image_path) orelse ".";
        const joined = try std.fs.path.join(self.allocator, &.{ parent_dir, normalized });
        defer self.allocator.free(joined);
        const resolved = try std.fs.path.resolve(self.allocator, &.{joined});
        defer self.allocator.free(resolved);
        const parent_real = try realpathAlloc(self.allocator, parent_dir);
        defer self.allocator.free(parent_real);
        const target_real = try realpathAlloc(self.allocator, resolved);
        errdefer self.allocator.free(target_real);
        if (!canonicalPathIsWithin(parent_real, target_real)) {
            return error.DllPathOutsideParentDirectory;
        }
        return target_real;
    }

    fn runDllEntry(self: *Runtime, child: *Child, entry: u32) bool {
        _ = self;
        const executor = child.executor;
        const saved_registers = executor.regs;
        const saved_stop_eip = executor.raw_stop_eip;
        executor.raw_stop_eip = dll_entry_return;
        defer executor.raw_stop_eip = saved_stop_eip;
        const stack = executor.regs.esp - 32;
        executor.mem.write32(stack, dll_entry_return);
        executor.mem.write32(stack + 4, child_dll_base);
        executor.mem.write32(stack + 8, 1); // DLL_PROCESS_ATTACH
        executor.mem.write32(stack + 12, 0);
        executor.regs.esp = stack;
        executor.regs.eip = entry;
        executor.regs.pending_exception = 0;
        var thunks = execution_engine.ThunkTable{};
        var steps: usize = 0;
        while (steps < 100_000 and !executor.terminated and executor.regs.eip != dll_entry_return) : (steps += 1) {
            if (!execution_engine.execNext(executor, &thunks)) break;
        }
        child.dll_attach_steps = steps;
        const returned = !executor.terminated and executor.regs.eip == dll_entry_return and executor.regs.eax != 0;
        executor.regs = saved_registers;
        return returned;
    }

    fn waitForSingleObject(self: *Runtime, parent: *Executor) u32 {
        self.wait_calls += 1;
        const handle = argument(parent, 0);
        const timeout_ms = argument(parent, 1);
        const wait_timeout: u32 = 258; // WAIT_TIMEOUT
        if (handle == remote_thread_handle) {
            const child = if (self.child) |*value| value else {
                parent.win32_last_error = 6;
                return 0xFFFF_FFFF;
            };
            if (child.remote_thread_finished) return 0; // WAIT_OBJECT_0
            parent.win32_last_error = 0;
            return wait_timeout;
        }
        if (handle != process_handle and handle != main_thread_handle) {
            parent.win32_last_error = 6;
            return 0xFFFF_FFFF;
        }
        const child = if (self.child) |*value| value else {
            parent.win32_last_error = 6;
            return 0xFFFF_FFFF;
        };
        if (child.executor == parent) {
            parent.win32_last_error = 6;
            return 0xFFFF_FFFF;
        }
        if (child.executor.terminated) {
            parent.win32_last_error = 0;
            return 0; // WAIT_OBJECT_0
        }
        if (timeout_ms == std.math.maxInt(u32)) {
            _ = self.runResumedChild(std.math.maxInt(usize));
            if (self.child) |*updated| {
                if (updated.executor.terminated) {
                    parent.win32_last_error = 0;
                    return 0; // WAIT_OBJECT_0
                }
            }
        }
        // This process runtime cooperatively schedules its one child. An
        // active child is never reported as signaled; WAIT_TIMEOUT lets a
        // caller yield and poll again instead of tearing down child staging.
        parent.win32_last_error = 0;
        return wait_timeout;
    }

    fn msgWaitForMultipleObjects(self: *Runtime, parent: *Executor) u32 {
        self.wait_calls += 1;
        const count = argument(parent, 0);
        const handles_address = argument(parent, 1);
        const wait_all = argument(parent, 2) != 0;
        const timeout_ms = argument(parent, 3);
        const wake_mask = argument(parent, 4);
        const wait_failed: u32 = std.math.maxInt(u32);
        const wait_timeout: u32 = 258;
        if (count > 64 or (count != 0 and parentSlice(parent, handles_address, @as(usize, count) * 4) == null)) {
            parent.win32_last_error = if (count > 64) 87 else 998;
            return wait_failed;
        }

        var waits_for_child_process = false;
        if (count != 0) {
            for (0..count) |index| {
                const handle = parent.mem.read32(handles_address + @as(u32, @intCast(index * 4)));
                if (handle == process_handle or handle == main_thread_handle) {
                    waits_for_child_process = true;
                    break;
                }
            }
        }
        if (waits_for_child_process and timeout_ms == std.math.maxInt(u32)) {
            if (self.child) |*child| {
                if (child.executor != parent and !child.executor.terminated) {
                    fileTrace("PE32_PROCESS wait_multiple child_before=active timeout_ms={d} steps={d}\n", .{ timeout_ms, child.run_steps });
                    _ = self.runResumedChild(std.math.maxInt(usize));
                    if (self.child) |*updated| fileTrace("PE32_PROCESS wait_multiple child_after=terminated:{} timeout_ms={d} steps={d} eip=0x{X:0>8}\n", .{ updated.executor.terminated, timeout_ms, updated.run_steps, updated.executor.regs.eip });
                }
            }
        }

        var first_ready: ?u32 = null;
        var all_ready = true;
        for (0..count) |index| {
            const handle = parent.mem.read32(handles_address + @as(u32, @intCast(index * 4)));
            var is_ready = false;
            var known = false;
            if (handle == process_handle or handle == main_thread_handle) {
                known = true;
                if (self.child) |*child| is_ready = child.executor.terminated;
            } else if (handle == remote_thread_handle) {
                known = true;
                if (self.child) |*child| is_ready = child.remote_thread_finished;
            } else {
                for (&parent.pe32_events) |*event| {
                    if (event.active and event.handle == handle) {
                        known = true;
                        is_ready = event.signaled;
                        break;
                    }
                }
                if (!known) {
                    for (&parent.pe32_semaphores) |*semaphore| {
                        if (semaphore.active and semaphore.handle == handle) {
                            known = true;
                            is_ready = semaphore.count != 0;
                            break;
                        }
                    }
                }
            }
            if (!known) {
                parent.win32_last_error = 6; // ERROR_INVALID_HANDLE
                return wait_failed;
            }
            if (is_ready and first_ready == null) first_ready = @intCast(index);
            if (!is_ready) all_ready = false;
        }

        if ((wait_all and all_ready) or (!wait_all and first_ready != null)) {
            const selected_index: u32 = if (wait_all) 0 else first_ready.?;
            if (wait_all) {
                for (0..count) |index| {
                    const handle = parent.mem.read32(handles_address + @as(u32, @intCast(index * 4)));
                    consumeWaitHandle(parent, handle);
                }
            } else {
                const handle = parent.mem.read32(handles_address + selected_index * 4);
                consumeWaitHandle(parent, handle);
            }
            parent.win32_last_error = 0;
            return selected_index;
        }

        // MsgWaitForMultipleObjects reports the message-queue slot after all
        // handles. Poll the host event source once, then return without
        // blocking the single-threaded PE runner.
        if (parent.pe32_window_message_count != 0) {
            parent.win32_last_error = 0;
            return count;
        }
        if (parent.pe32_window_host.pump_events) |pump| {
            if (pump(parent.pe32_window_host.context) != 0 and wake_mask != 0) {
                parent.win32_last_error = 0;
                return count;
            }
        }
        if (waits_for_child_process and timeout_ms == std.math.maxInt(u32)) {
            // If the child runner yielded without terminating, return the
            // message-queue slot so the guest can pump its UI and call the
            // wait again. Returning WAIT_TIMEOUT here makes Inno Setup's
            // INFINITE wait look complete and causes SetupLdr to delete the
            // child's temporary image while it is still running.
            parent.win32_last_error = 0;
            return count;
        }
        parent.win32_last_error = 0;
        return wait_timeout;
    }

    fn consumeWaitHandle(parent: *Executor, handle: u32) void {
        for (&parent.pe32_events) |*event| {
            if (event.active and event.handle == handle) {
                if (!event.manual_reset) event.signaled = false;
                return;
            }
        }
        for (&parent.pe32_semaphores) |*semaphore| {
            if (semaphore.active and semaphore.handle == handle) {
                if (semaphore.count != 0) semaphore.count -= 1;
                return;
            }
        }
    }

    fn getExitCodeThread(self: *Runtime, parent: *Executor) u32 {
        const handle = argument(parent, 0);
        const output_address = argument(parent, 1);
        if (handle != remote_thread_handle) {
            parent.win32_last_error = 6;
            return 0;
        }
        const child = if (self.child) |*value| value else {
            parent.win32_last_error = 6;
            return 0;
        };
        const output = parentSlice(parent, output_address, 4) orelse {
            parent.win32_last_error = 998;
            return 0;
        };
        std.mem.writeInt(u32, output[0..4], child.remote_thread_exit_code, .little);
        parent.win32_last_error = 0;
        return 1;
    }

    fn getExitCodeProcess(self: *Runtime, parent: *Executor) u32 {
        const handle = argument(parent, 0);
        const output_address = argument(parent, 1);
        if (handle != process_handle) {
            parent.win32_last_error = 6; // ERROR_INVALID_HANDLE
            return 0;
        }
        const child = if (self.child) |*value| value else {
            parent.win32_last_error = 6;
            return 0;
        };
        const output = parentSlice(parent, output_address, 4) orelse {
            parent.win32_last_error = 998; // ERROR_NOACCESS
            return 0;
        };
        const exit_code = if (child.executor.terminated) child.executor.exit_code else 259; // STILL_ACTIVE
        std.mem.writeInt(u32, output[0..4], exit_code, .little);
        parent.win32_last_error = 0;
        return 1;
    }

    fn resumeThread(self: *Runtime, parent: *Executor) u32 {
        self.resume_calls += 1;
        if (argument(parent, 0) != main_thread_handle) {
            parent.win32_last_error = 6;
            return std.math.maxInt(u32);
        }
        const child = if (self.child) |*value| value else {
            parent.win32_last_error = 6;
            return std.math.maxInt(u32);
        };
        parent.win32_last_error = 0;
        if (!child.suspended) return 0;
        child.suspended = false;
        child.resumed = true;
        // Windows schedules a resumed child before its parent can continue
        // dismantling temporary bootstrap files. Run a bounded startup slice
        // here; the normal post-parent child loop continues the process later.
        _ = self.runResumedChild(500_000);
        return 1;
    }

    fn closeHandle(self: *Runtime, parent: *Executor) u32 {
        _ = self;
        const handle = argument(parent, 0);
        if (handle == process_handle or handle == main_thread_handle or handle == remote_thread_handle) {
            parent.win32_last_error = 0;
            return 1;
        }
        parent.win32_last_error = 6;
        return 0;
    }

    fn virtualProtect(self: *Runtime, executor: *Executor) u32 {
        _ = self;
        const address = argument(executor, 0);
        const size = argument(executor, 1);
        const new_protection = argument(executor, 2);
        const old_protect_address = argument(executor, 3);
        if (address < executor.mem.base or size == 0) {
            executor.win32_last_error = 998;
            return 0;
        }
        const offset: usize = @intCast(address - executor.mem.base);
        if (offset > executor.mem.data.len or size > executor.mem.data.len - offset) {
            executor.win32_last_error = 998;
            return 0;
        }
        var old_protect: ?[]u8 = null;
        const prior_protection = executor.codeTextProtectionAt(address) orelse 0x40;
        if (old_protect_address != 0) {
            const old = parentSlice(executor, old_protect_address, 4) orelse {
                executor.win32_last_error = 998;
                return 0;
            };
            old_protect = old;
        }
        const rounded = pageRange(address, size) orelse {
            executor.win32_last_error = 998;
            return 0;
        };
        const memory_end = @as(u64, executor.mem.base) + executor.mem.data.len;
        if (rounded.base < executor.mem.base or @as(u64, rounded.base) + rounded.size > memory_end) {
            executor.win32_last_error = 998;
            return 0;
        }
        if (!executor.setCodeTextProtection(rounded.base, rounded.size, new_protection)) {
            executor.win32_last_error = 8;
            return 0;
        }
        if (old_protect) |old| std.mem.writeInt(u32, old[0..4], prior_protection, .little);
        if (virtualMemoryTraceEnabled()) std.debug.print("PE32_VIRTUAL_PROTECT base=0x{X:0>8} size=0x{X:0>8} old=0x{X:0>8} new=0x{X:0>8} executable={}\n", .{ rounded.base, rounded.size, prior_protection, new_protection, code_text.protectionIsExecutable(new_protection) });
        executor.win32_last_error = 0;
        return 1;
    }
};

test "CreateProcess command-line token extraction respects quoted paths" {
    try std.testing.expectEqualStrings("/Games/Maze Game/ssmaze.scr", Runtime.commandImageToken("\"/Games/Maze Game/ssmaze.scr\" /s"));
    try std.testing.expectEqualStrings("ssmaze.scr", Runtime.commandImageToken("ssmaze.scr /s"));
}

test "process memory helpers reject addresses outside the owning executor" {
    var executor = Executor.init(std.testing.allocator, 0x1000);
    defer executor.deinit();
    executor.mem.base = 0x0040_0000;
    try std.testing.expect(Runtime.parentSlice(&executor, 0x0040_0FF0, 16) != null);
    try std.testing.expect(Runtime.parentSlice(&executor, 0x0040_0FF1, 16) == null);
    try std.testing.expect(Runtime.parentSlice(&executor, 0x003F_FFFF, 1) == null);
}

test "VirtualAlloc commits inside a child reservation and VirtualFree releases it" {
    const allocator = std.testing.allocator;
    const executor = try allocator.create(Executor);
    executor.* = Executor.init(allocator, child_memory_size);
    executor.setRawX86PeMode();
    executor.mem.base = child_memory_base;

    var child = Child{
        .executor = executor,
        .image = .{
            .pe_offset = 0,
            .machine = 0x014C,
            .coff_characteristics = 0,
            .optional_header_kind = .pe32,
            .optional_header_size = 0,
            .entry_rva = 0,
            .image_base = child_image_base,
            .subsystem = 0,
            .dll_characteristics = 0,
            .section_alignment = 0x1000,
            .file_alignment = 0x200,
            .size_of_image = 0,
            .size_of_headers = 0,
            .size_of_stack_reserve = 0,
            .size_of_stack_commit = 0,
            .size_of_heap_reserve = 0,
            .size_of_heap_commit = 0,
            .number_of_rva_and_sizes = 0,
            .data_directories = [_]parser.DataDirectory{.{}} ** parser.data_directory_count,
            .number_of_sections = 0,
            .sections = try allocator.alloc(parser.Section, 0),
        },
        .image_bytes = try allocator.alloc(u8, 0),
        .import_directory = .{ .descriptors = &.{}, .pointer_size = 4 },
        .image_path = try allocator.dupe(u8, "child.exe"),
        .command_line_bytes = try allocator.alloc(u8, 0),
    };
    var runtime = Runtime{ .allocator = allocator, .io = undefined, .parent_image_path = "loader.exe", .child = child };
    defer runtime.deinit();
    child = undefined;

    // The loader can continue tearing down its own heap after CreateProcess
    // has installed a child executor. Its current-process VirtualAlloc calls
    // must still use the parent arena, not the child arena.
    var parent = Executor.init(allocator, 0x0011_0000);
    defer parent.deinit();
    parent.setRawX86PeMode();
    parent.mem.base = 0x0A00_0000;
    const parent_stack = parent.mem.base + 0x1000;
    parent.regs.esp = parent_stack;
    parent.mem.write32(parent_stack, 0);
    parent.mem.write32(parent_stack + 4, 0x2000);
    parent.mem.write32(parent_stack + 8, 0x1000); // MEM_COMMIT
    parent.mem.write32(parent_stack + 12, 4); // PAGE_READWRITE
    const parent_reservation = runtime.virtualAlloc(&parent);
    try std.testing.expectEqual(virtual_memory_start, parent_reservation);
    try std.testing.expectEqual(@as(usize, 1), runtime.virtual_region_count);
    parent.mem.write8(parent_reservation, 0xA5);
    parent.mem.write32(parent_stack, parent_reservation);
    parent.mem.write32(parent_stack + 4, 0);
    parent.mem.write32(parent_stack + 8, 0x8000); // MEM_RELEASE
    try std.testing.expectEqual(@as(u32, 1), runtime.virtualFree(&parent));
    try std.testing.expectEqual(@as(usize, 0), runtime.virtual_region_count);
    try std.testing.expectEqual(@as(u8, 0), parent.mem.read8(parent_reservation));

    const stack = child_memory_base + 0x1000;
    executor.regs.esp = stack;
    executor.mem.write32(stack, 0);
    executor.mem.write32(stack + 4, 0x400000);
    executor.mem.write32(stack + 8, 0x2000); // MEM_RESERVE
    executor.mem.write32(stack + 12, 4); // PAGE_READWRITE
    const reservation = runtime.virtualAlloc(executor);
    try std.testing.expectEqual(remote_alloc_base, reservation);
    try std.testing.expectEqual(@as(usize, 1), runtime.child.?.region_count);
    try std.testing.expectEqual(code_text.CheckStatus.non_executable, code_text.checkInstructionPointer(executor.codeTextGuard(), reservation, 1).status);

    executor.mem.write32(stack, reservation + 0x1000);
    executor.mem.write32(stack + 4, 0x1000);
    executor.mem.write32(stack + 8, 0x1000); // MEM_COMMIT within the reservation
    executor.mem.write32(stack + 12, 4);
    try std.testing.expectEqual(reservation + 0x1000, runtime.virtualAlloc(executor));
    try std.testing.expectEqual(code_text.CheckStatus.non_executable, code_text.checkInstructionPointer(executor.codeTextGuard(), reservation + 0x1000, 1).status);

    executor.mem.write32(stack, reservation + 0x1000);
    executor.mem.write32(stack + 4, 0x200);
    executor.mem.write32(stack + 8, 0x20); // PAGE_EXECUTE_READ
    executor.mem.write32(stack + 12, stack + 16);
    try std.testing.expectEqual(@as(u32, 1), runtime.virtualProtect(executor));
    try std.testing.expectEqual(@as(u32, 4), executor.mem.read32(stack + 16));
    try std.testing.expect(code_text.checkInstructionPointer(executor.codeTextGuard(), reservation + 0x1000, 4).isValid());

    executor.mem.write32(stack + 8, 0x04); // Revoke execute permission.
    try std.testing.expectEqual(@as(u32, 1), runtime.virtualProtect(executor));
    try std.testing.expectEqual(code_text.CheckStatus.non_executable, code_text.checkInstructionPointer(executor.codeTextGuard(), reservation + 0x1000, 1).status);

    executor.mem.write8(reservation + 0x1000, 0xA5);
    executor.mem.write32(stack, reservation);
    executor.mem.write32(stack + 4, 0);
    executor.mem.write32(stack + 8, 0x8000); // MEM_RELEASE
    try std.testing.expectEqual(@as(u32, 1), runtime.virtualFree(executor));
    try std.testing.expectEqual(@as(usize, 0), runtime.child.?.region_count);
    try std.testing.expectEqual(@as(u8, 0), executor.mem.read8(reservation + 0x1000));
    try std.testing.expectEqual(@as(usize, 0), executor.code_text_protections.count);
}

test "current process VirtualAlloc is bounded and VirtualFree releases its region" {
    const allocator = std.testing.allocator;
    var executor = Executor.init(allocator, 0x0110_0000);
    defer executor.deinit();
    executor.setRawX86PeMode();
    executor.mem.base = 0x0A00_0000;

    var runtime = Runtime.init(allocator, undefined, "7z.exe");
    const stack = executor.mem.base + 0x1000;
    executor.regs.esp = stack;
    executor.mem.write32(stack, 0); // Let the guest choose a base.
    executor.mem.write32(stack + 4, 0x2000);
    executor.mem.write32(stack + 8, 0x1000); // MEM_COMMIT at NULL selects a bounded guest region.
    executor.mem.write32(stack + 12, 4); // PAGE_READWRITE
    const address = runtime.virtualAlloc(&executor);
    try std.testing.expectEqual(virtual_memory_start, address);
    try std.testing.expectEqual(@as(usize, 1), runtime.virtual_region_count);
    try std.testing.expectEqual(code_text.CheckStatus.non_executable, code_text.checkInstructionPointer(executor.codeTextGuard(), address, 1).status);

    executor.mem.write32(stack, address);
    executor.mem.write32(stack + 4, 0x1000);
    executor.mem.write32(stack + 8, 0x40); // PAGE_EXECUTE_READWRITE
    executor.mem.write32(stack + 12, stack + 16);
    try std.testing.expectEqual(@as(u32, 1), runtime.virtualProtect(&executor));
    try std.testing.expectEqual(@as(u32, 4), executor.mem.read32(stack + 16));
    try std.testing.expect(code_text.checkInstructionPointer(executor.codeTextGuard(), address, 1).isValid());

    executor.mem.write8(address, 0xA5);
    executor.mem.write32(stack, address);
    executor.mem.write32(stack + 4, 0);
    executor.mem.write32(stack + 8, 0x8000); // MEM_RELEASE
    try std.testing.expectEqual(@as(u32, 1), runtime.virtualFree(&executor));
    try std.testing.expectEqual(@as(usize, 0), runtime.virtual_region_count);
    try std.testing.expectEqual(@as(u8, 0), executor.mem.read8(address));
    try std.testing.expectEqual(@as(usize, 0), executor.code_text_protections.count);
}
