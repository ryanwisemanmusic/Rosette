//! First-party i386 Mach-O execution path for legacy macOS applications.
//!
//! This runtime deliberately reuses Rosette's raw 32-bit x86 executor. Image
//! parsing, memory mapping, Mach-O imports, and host API policy stay here; the
//! instruction engine remains unaware of Mach-O and macOS loader details.

pub const std = @import("std");
pub const loader = @import("loader.zig");
const classic_reloc = @import("classic_reloc.zig");
const dyld_bind = @import("dyld_bind.zig");
const x86 = @import("x86_guest");
pub const sdl_adapter = @import("sdl_adapter.zig");
pub const posix_stdio = @import("posix_stdio.zig");
pub const guest_callbacks = @import("guest_callbacks.zig");
const debug_trace = @import("debug_trace.zig");
const mach_ipc = @import("mach_ipc.zig");
pub const libc_format = @import("libc_format.zig");
pub const libc_scan = @import("libc_scan.zig");
pub const steam_client_host = @import("steam_client_host.zig");
pub const libstdcxx_abi = @import("libstdcxx_abi.zig");
const native_crash = @import("process_core").native_crash;

pub const Executor = x86.instruction_operations.Executor;
pub const execution_engine = x86.execution_engine;

const guest_base: u32 = 0x0000_1000;
// Chromium-backed game UI startup can consume more than 128 MiB before the
// engine reaches its menu, so leave headroom in the 32-bit guest heap.
const guest_memory_size: u32 = 1024 * 1024 * 1024;
const guest_static_data_start: u32 = 0x00D0_0000;
const guest_heap_start: u32 = 0x1000_0000;
const stack_reserve: u32 = 1024 * 1024;
const import_target_start: u32 = 0x00F0_0000;
const first_dylib_slide: u32 = 0x0200_0000;
const last_dylib_address: u32 = 0x0F00_0000;
const maximum_steps: u64 = 80_000_000;
pub const maximum_initializer_steps: u64 = 2_000_000;
const initializer_return_sentinel: u32 = 0xFFFF_FFF0;
const steam_client_handle: u32 = 0xE000_0001;
pub const pthread_key_count: usize = 512;
const pthread_mutex_count: usize = 256;
pub const pthread_once_signature: u32 = 0x30B1_BCBA;
pub const pthread_once_control_size: u32 = 8;
pub const pthread_once_state_offset: u32 = 4;
pub const pthread_once_state_uninitialized: u32 = 0;
pub const pthread_once_state_running: u32 = 1;
pub const pthread_once_state_complete: u32 = 2;
const pthread_tsd_legacy_offset: u32 = 72;
const pthread_tsd_region_size: u32 = pthread_tsd_legacy_offset + @as(u32, pthread_key_count * 4);

pub const SteamInterfaceKind = enum { client, user, game_server, friends, utils, apps, unknown };

const SteamProxy = struct {
    guest_address: u32,
    native_interface: *anyopaque,
    kind: SteamInterfaceKind,
};

const GuestAllocation = struct {
    address: u32,
    size: u32,
};

pub const PthreadMutexType = enum(u32) {
    normal = 0,
    error_check = 1,
    recursive = 2,
};

pub const PthreadMutexEntry = struct {
    used: bool = false,
    address: u32 = 0,
    owner: u8 = 0,
    recursion: u32 = 0,
    kind: PthreadMutexType = .normal,
};

const PthreadMutexAttrEntry = struct {
    used: bool = false,
    address: u32 = 0,
    kind: PthreadMutexType = .normal,
};

pub const HostTimeval = extern struct { seconds: i64, microseconds: i64 };
pub extern "c" fn gettimeofday(time_value: *HostTimeval, timezone: ?*anyopaque) c_int;
pub extern "c" fn usleep(microseconds: c_uint) c_int;
pub extern "c" fn kill(pid: c_int, signal: c_int) c_int;
pub extern "c" fn clock_gettime_nsec_np(clock_id: c_int) u64;
pub extern "c" fn srand(seed: c_uint) void;
pub extern "c" fn sysctlbyname(
    name: [*:0]const u8,
    old_value: ?*anyopaque,
    old_length: *usize,
    new_value: ?*const anyopaque,
    new_length: usize,
) c_int;
pub extern "c" fn OSMemoryBarrier() void;
pub extern "c" fn rosette_macho_native_application_ensure() c_int;
pub const clock_uptime_raw: c_int = 8;

pub const DylibModule = struct {
    path: []u8,
    bytes: []u8,
    image: loader.Image,
    slide: u32,
    handle: u32,
    owner_index: ?usize = null,
    initialized: bool = false,

    fn deinit(self: *DylibModule, allocator: std.mem.Allocator) void {
        self.image.deinit();
        allocator.free(self.bytes);
        allocator.free(self.path);
    }
};

const DyldBindContext = struct {
    runtime: *Runtime,
    image: loader.Image,
    slide: u32,
    stream_kind: dyld_bind.StreamKind,
};

pub const RunOptions = struct {
    path: []const u8,
    args: []const []const u8 = &.{},
    instruction_limit: u64 = maximum_steps,
};

const runtime_compat = @import("runtime_compat.zig");

pub fn isI386MachO(data: []const u8) bool {
    if (data.len < 8) return false;
    const magic = std.mem.readInt(u32, data[0..4], .little);
    if (magic != loader.mh_magic and magic != loader.mh_cigam) return false;
    const endian: std.builtin.Endian = if (magic == loader.mh_magic) .little else .big;
    return std.mem.readInt(u32, data[4..8], endian) == loader.cpu_type_i386;
}

pub fn run(
    io: std.Io,
    allocator: std.mem.Allocator,
    image_path: []const u8,
    image_bytes: []const u8,
    args: []const []const u8,
) !u64 {
    return runWithOptions(io, allocator, image_bytes, .{ .path = image_path, .args = args });
}

pub fn runWithOptions(
    io: std.Io,
    allocator: std.mem.Allocator,
    image_bytes: []const u8,
    options: RunOptions,
) !u64 {
    if (!isI386MachO(image_bytes)) return error.NotI386MachO;

    const instruction_limit = instructionLimitFromEnvironment(options.instruction_limit);

    var runtime = try Runtime.init(io, allocator, options.path);
    runtime.diagnostics.enabled = i386DiagnosticsEnabled();
    defer runtime.deinit();
    defer runtime.sdl.logSummary();
    var image = loader.parse(allocator, image_bytes) catch |err| {
        if (runtime.diagnostics.enabled) std.debug.print(
            "MACHO_I386_DEBUG_STAGE stage=parse-main result=failed path={s} bytes={d} error={s}\n",
            .{ options.path, image_bytes.len, @errorName(err) },
        );
        return err;
    };
    defer image.deinit();
    runtime.logImageDiagnostics("main", options.path, image, 0);
    runtime.loadMain(&image) catch |err| {
        if (runtime.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_STAGE stage=map-main result=failed error={s}\n", .{@errorName(err)});
        return err;
    };
    runtime.makeInitialStack(options.args) catch |err| {
        if (runtime.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_STAGE stage=initial-stack result=failed error={s}\n", .{@errorName(err)});
        return err;
    };
    runtime.executor.foreign_runtime_context = &runtime;
    runtime.loadExecutableDependencies(image) catch |err| {
        if (runtime.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_STAGE stage=load-main-dependencies result=failed error={s}\n", .{@errorName(err)});
        return err;
    };
    runtime.runInitializers(image, 0) catch |err| {
        if (runtime.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_STAGE stage=main-initializers result=failed error={s}\n", .{@errorName(err)});
        return err;
    };
    runtime.executor.regs.eip = runtime.main_entry;

    std.debug.print(
        "MACHO_I386: launch path={s} entry=0x{X:0>8} mapped={d} bytes args={d}\n",
        .{ options.path, runtime.main_entry, runtime.executor.mem.data.len, options.args.len },
    );
    var steps: u64 = 0;
    var thunks = x86.execution_engine.ThunkTable{};
    var pc_trace = PcTrace.fromEnvironment();
    runtime.active_thunks = &thunks;
    defer runtime.active_thunks = null;
    native_crash.recordPhase("i386_guest");
    while (steps < instruction_limit and !runtime.executor.terminated) : (steps += 1) {
        const regs = runtime.executor.regs;
        const trace_regs = debugRegisters(regs);
        if (runtime.diagnostics.enabled) {
            native_crash.recordGuestPosition(steps, regs.eip);
            if (steps % 4096 == 0) {
                native_crash.recordGuestProgress(steps, regs.eip, 0, runtime.moduleForAddress(regs.eip));
            }
        }
        runtime.diagnostics.recordInstruction(steps, regs.eip, trace_regs);
        runtime.diagnostics.logProgress(steps, regs.eip, trace_regs, runtime.moduleForAddress(regs.eip));
        pc_trace.observe(&runtime, steps);
        if (i386DyldTraceEnabled()) runtime.logFilesystemPathTransition(regs.eip);
        if (runtime.diagnostics.enabled and steps != 0 and steps % (debug_trace.progress_interval * 10) == 0) {
            runtime.logRecentInstructions(steps, 32);
        }
        if (i386TraceEnabled() and steps < 512) {
            const eip = runtime.executor.regs.eip;
            const decoded_instruction = x86.raw_decoder.decodeInstruction(eip, runtime.instructionWindow(eip)) catch null;
            if (decoded_instruction) |instruction| {
                std.debug.print(
                    "MACHO_I386_TRACE step={d} eip=0x{X:0>8} {s} eax=0x{X:0>8} ebx=0x{X:0>8} ecx=0x{X:0>8} edx=0x{X:0>8} esp=0x{X:0>8}\n",
                    .{ steps, eip, instruction.textSlice(), runtime.executor.regs.eax, runtime.executor.regs.ebx, runtime.executor.regs.ecx, runtime.executor.regs.edx, runtime.executor.regs.esp },
                );
            } else {
                std.debug.print("MACHO_I386_TRACE step={d} eip=0x{X:0>8} <decode-failed>\n", .{ steps, eip });
            }
        }
        if (!execution_engine.execNext(&runtime.executor, &thunks)) break;
    }

    runtime.logTerminalDiagnostics(steps);

    if (runtime.executor.terminated) {
        std.debug.print(
            "MACHO_I386: guest exit status={d} steps={d}\n",
            .{ runtime.executor.exit_code, steps },
        );
        return runtime.executor.exit_code;
    }
    if (steps == instruction_limit) {
        std.debug.print(
            "MACHO_I386: instruction limit reached steps={d} eip=0x{X:0>8}\n",
            .{ steps, runtime.executor.regs.eip },
        );
        return 124;
    }

    const decoded = x86.raw_decoder.decodeInstruction(
        runtime.executor.regs.eip,
        runtime.instructionWindow(runtime.executor.regs.eip),
    ) catch null;
    std.debug.print(
        "MACHO_I386: guest stopped steps={d} eip=0x{X:0>8} eax=0x{X:0>8} esp=0x{X:0>8} exception=0x{X:0>8}",
        .{ steps, runtime.executor.regs.eip, runtime.executor.regs.eax, runtime.executor.regs.esp, runtime.executor.regs.pending_exception },
    );
    if (decoded) |instruction| std.debug.print(" instruction={s} reason={s}", .{ instruction.textSlice(), instruction.unsupported_reason });
    std.debug.print("\n", .{});
    return 1;
}

/// Narrow, opt-in guest-state probe for investigating a known instruction
/// address. It is intentionally inactive unless a caller supplies a PC.
const PcTrace = struct {
    address: ?u32 = null,
    string_address: ?u32 = null,
    ebp_pointer_offset: ?i32 = null,
    ebp_dword_offset: ?i32 = null,
    ecx_dword_offset: ?i32 = null,
    esi_match: ?u32 = null,
    hits: u8 = 0,

    fn fromEnvironment() PcTrace {
        const pc_raw = std.c.getenv("ROSETTE_MACHO_I386_TRACE_PC") orelse return .{};
        const pc_text = std.mem.sliceTo(pc_raw, 0);
        const address = std.fmt.parseInt(u32, pc_text, 0) catch return .{};
        const string_address = if (std.c.getenv("ROSETTE_MACHO_I386_TRACE_CSTRING")) |raw|
            std.fmt.parseInt(u32, std.mem.sliceTo(raw, 0), 0) catch null
        else
            null;
        const ebp_pointer_offset = if (std.c.getenv("ROSETTE_MACHO_I386_TRACE_EBP_POINTER_OFFSET")) |raw|
            std.fmt.parseInt(i32, std.mem.sliceTo(raw, 0), 0) catch null
        else
            null;
        const esi_match = if (std.c.getenv("ROSETTE_MACHO_I386_TRACE_ESI")) |raw|
            std.fmt.parseInt(u32, std.mem.sliceTo(raw, 0), 0) catch null
        else
            null;
        const ebp_dword_offset = if (std.c.getenv("ROSETTE_MACHO_I386_TRACE_EBP_DWORD_OFFSET")) |raw|
            std.fmt.parseInt(i32, std.mem.sliceTo(raw, 0), 0) catch null
        else
            null;
        const ecx_dword_offset = if (std.c.getenv("ROSETTE_MACHO_I386_TRACE_ECX_DWORD_OFFSET")) |raw|
            std.fmt.parseInt(i32, std.mem.sliceTo(raw, 0), 0) catch null
        else
            null;
        return .{
            .address = address,
            .string_address = string_address,
            .ebp_pointer_offset = ebp_pointer_offset,
            .ebp_dword_offset = ebp_dword_offset,
            .ecx_dword_offset = ecx_dword_offset,
            .esi_match = esi_match,
        };
    }

    fn observe(self: *PcTrace, runtime: *Runtime, step: u64) void {
        if (self.hits >= 64) return;
        const address = self.address orelse return;
        const regs = runtime.executor.regs;
        if (regs.eip != address) return;
        if (self.esi_match) |expected| {
            if (regs.esi != expected) return;
        }
        self.hits += 1;

        if (x86.raw_decoder.decodeInstruction(regs.eip, runtime.instructionWindow(regs.eip)) catch null) |instruction| {
            std.debug.print(
                "MACHO_I386_DEBUG_PC_INSTRUCTION occurrence={d} eip=0x{X:0>8} module={s} instruction={s}\n",
                .{ self.hits, regs.eip, runtime.moduleForAddress(regs.eip), instruction.textSlice() },
            );
        }
        const context_count = @min(runtime.diagnostics.history_count, 64);
        const context_first = runtime.diagnostics.history_count - context_count;
        std.debug.print(
            "MACHO_I386_DEBUG_PC_CONTEXT occurrence={d} count={d} ordering=oldest-to-current\n",
            .{ self.hits, context_count },
        );
        for (context_first..runtime.diagnostics.history_count) |index| {
            const sample = runtime.diagnostics.sampleAt(index) orelse continue;
            const decoded = x86.raw_decoder.decodeInstruction(sample.eip, runtime.instructionWindow(sample.eip)) catch null;
            const text = if (decoded) |instruction| instruction.textSlice() else "<decode-failed>";
            std.debug.print(
                "MACHO_I386_DEBUG_PC_STEP step={d} eip=0x{X:0>8} instruction={s} eax=0x{X:0>8} ecx=0x{X:0>8} edx=0x{X:0>8} esi=0x{X:0>8} edi=0x{X:0>8} ebp=0x{X:0>8} esp=0x{X:0>8}\n",
                .{ sample.step, sample.eip, text, sample.regs.eax, sample.regs.ecx, sample.regs.edx, sample.regs.esi, sample.regs.edi, sample.regs.ebp, sample.regs.esp },
            );
        }

        const stack = runtime.guestSlice(regs.esp, 32);
        if (stack) |bytes| {
            std.debug.print(
                "MACHO_I386_DEBUG_PC_HIT occurrence={d} step={d} eip=0x{X:0>8} esp=0x{X:0>8} ebp=0x{X:0>8} eax=0x{X:0>8} ebx=0x{X:0>8} ecx=0x{X:0>8} edx=0x{X:0>8} esi=0x{X:0>8} edi=0x{X:0>8} stack={X:0>8},{X:0>8},{X:0>8},{X:0>8},{X:0>8},{X:0>8},{X:0>8},{X:0>8}\n",
                .{
                    self.hits,
                    step,
                    regs.eip,
                    regs.esp,
                    regs.ebp,
                    regs.eax,
                    regs.ebx,
                    regs.ecx,
                    regs.edx,
                    regs.esi,
                    regs.edi,
                    std.mem.readInt(u32, bytes[0..4], .little),
                    std.mem.readInt(u32, bytes[4..8], .little),
                    std.mem.readInt(u32, bytes[8..12], .little),
                    std.mem.readInt(u32, bytes[12..16], .little),
                    std.mem.readInt(u32, bytes[16..20], .little),
                    std.mem.readInt(u32, bytes[20..24], .little),
                    std.mem.readInt(u32, bytes[24..28], .little),
                    std.mem.readInt(u32, bytes[28..32], .little),
                },
            );
        } else {
            std.debug.print(
                "MACHO_I386_DEBUG_PC_HIT occurrence={d} step={d} eip=0x{X:0>8} esp=0x{X:0>8} eax=0x{X:0>8} stack=unreadable\n",
                .{ self.hits, step, regs.eip, regs.esp, regs.eax },
            );
        }

        std.debug.print(
            "MACHO_I386_DEBUG_PC_REGISTER_STRING occurrence={d} register=ebx address=0x{X:0>8} value='{s}'\n",
            .{ self.hits, regs.ebx, runtime.guestCStringPrefix(regs.ebx, 128) },
        );
        if (self.string_address) |string_address| {
            const value = runtime.guestCStringPrefix(string_address, 160);
            std.debug.print(
                "MACHO_I386_DEBUG_PC_STRING occurrence={d} address=0x{X:0>8} value='{s}'\n",
                .{ self.hits, string_address, value },
            );
        }
        if (self.ebp_pointer_offset) |offset| {
            const pointer_address_i64 = @as(i64, regs.ebp) + @as(i64, offset);
            if (pointer_address_i64 >= 0 and pointer_address_i64 <= std.math.maxInt(u32)) {
                const pointer_address: u32 = @intCast(pointer_address_i64);
                if (runtime.guestSlice(pointer_address, 4)) |bytes| {
                    const pointed_address = std.mem.readInt(u32, bytes[0..4], .little);
                    const value = runtime.guestCStringPrefix(pointed_address, 160);
                    std.debug.print(
                        "MACHO_I386_DEBUG_PC_EBP_STRING occurrence={d} ebp=0x{X:0>8} offset={d} pointer=0x{X:0>8} value='{s}'\n",
                        .{ self.hits, regs.ebp, offset, pointed_address, value },
                    );
                } else {
                    std.debug.print(
                        "MACHO_I386_DEBUG_PC_EBP_STRING occurrence={d} ebp=0x{X:0>8} offset={d} pointer_slot=unreadable\n",
                        .{ self.hits, regs.ebp, offset },
                    );
                }
            }
        }
        if (self.ebp_dword_offset) |offset| {
            const word_address_i64 = @as(i64, regs.ebp) + @as(i64, offset);
            if (word_address_i64 >= 0 and word_address_i64 <= std.math.maxInt(u32)) {
                const word_address: u32 = @intCast(word_address_i64);
                if (runtime.guestSlice(word_address, 4)) |bytes| {
                    const value = std.mem.readInt(u32, bytes[0..4], .little);
                    std.debug.print(
                        "MACHO_I386_DEBUG_PC_EBP_DWORD occurrence={d} ebp=0x{X:0>8} offset={d} address=0x{X:0>8} value=0x{X:0>8}\n",
                        .{ self.hits, regs.ebp, offset, word_address, value },
                    );
                }
            }
        }
        if (self.ecx_dword_offset) |offset| {
            const word_address_i64 = @as(i64, regs.ecx) + @as(i64, offset);
            if (word_address_i64 >= 0 and word_address_i64 <= std.math.maxInt(u32)) {
                const word_address: u32 = @intCast(word_address_i64);
                if (runtime.guestSlice(word_address, 4)) |bytes| {
                    const value = std.mem.readInt(u32, bytes[0..4], .little);
                    std.debug.print(
                        "MACHO_I386_DEBUG_PC_ECX_DWORD occurrence={d} ecx=0x{X:0>8} offset={d} address=0x{X:0>8} value=0x{X:0>8} target_module={s}\n",
                        .{ self.hits, regs.ecx, offset, word_address, value, runtime.moduleForAddress(value) },
                    );
                } else {
                    std.debug.print(
                        "MACHO_I386_DEBUG_PC_ECX_DWORD occurrence={d} ecx=0x{X:0>8} offset={d} address=0x{X:0>8} unreadable\n",
                        .{ self.hits, regs.ecx, offset, word_address },
                    );
                }
            }
        }
    }
};

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    executable_path: []u8,
    executable_directory: []u8,
    application_root: []u8,
    executor: Executor,
    main_image: ?loader.Image = null,
    dylib_modules: std.ArrayList(DylibModule) = .empty,
    guest_allocations: std.ArrayList(GuestAllocation) = .empty,
    main_entry: u32 = 0,
    static_cursor: u32 = guest_static_data_start,
    heap_cursor: u32 = guest_heap_start,
    next_import_target: u32 = import_target_start,
    next_dylib_slide: u32 = first_dylib_slide,
    import_count: u32 = 0,
    unimplemented_import_calls: u32 = 0,
    getopt_optind: u32 = 1,
    getopt_cluster_index: u32 = 0,
    getopt_optarg: u32 = 0,
    getopt_optopt: u32 = 0,
    guest_allocator_diagnostic_calls: u32 = 0,
    libstdcxx_empty_rep_address: u32 = 0,
    libstdcxx_import_calls: u32 = 0,
    mach_ipc_calls: u32 = 0,
    sscanf_import_calls: u32 = 0,
    steam_host: steam_client_host.Bridge = .{},
    steam_proxies: std.ArrayList(SteamProxy) = .empty,
    steam_import_names: std.ArrayList([]u8) = .empty,
    steam_global_client: ?*anyopaque = null,
    steam_global_user: u32 = 0,
    steam_global_pipe: u32 = 0,
    diagnostics: debug_trace.Trace = .{},
    alphasort_import_address: u32 = 0,
    active_thunks: ?*execution_engine.ThunkTable = null,
    guest_callback_depth: u8 = 0,
    pthread_tls_base_address: u32 = 0,
    pthread_tsd_offset: u32 = 0,
    next_pthread_key: u32 = 1,
    pthread_keys: [pthread_key_count]bool = [_]bool{false} ** pthread_key_count,
    pthread_key_destructors: [pthread_key_count]u32 = [_]u32{0} ** pthread_key_count,
    pthread_mutexes: [pthread_mutex_count]PthreadMutexEntry = [_]PthreadMutexEntry{.{}} ** pthread_mutex_count,
    pthread_mutex_attrs: [pthread_mutex_count]PthreadMutexAttrEntry = [_]PthreadMutexAttrEntry{.{}} ** pthread_mutex_count,
    last_error: [256]u8 = [_]u8{0} ** 256,
    last_error_len: usize = 0,
    locale_c_address: u32 = 0,
    stderr_pointer_address: u32 = 0,
    stdout_pointer_address: u32 = 0,
    stdin_pointer_address: u32 = 0,
    stack_guard_address: u32 = 0,
    default_rune_locale_address: u32 = 0,
    sdl: sdl_adapter.Runtime = .{},
    mach: mach_ipc.Bridge = .{},
    files: posix_stdio.Table,

    pub fn init(io: std.Io, allocator: std.mem.Allocator, executable_path: []const u8) !Runtime {
        var executor = Executor.init(allocator, guest_memory_size);
        executor.setRawX86PeMode();
        executor.mem.base = guest_base;

        const pthread_tsd_offset = if (hostKernelReleaseMajor() < 11) pthread_tsd_legacy_offset else 0;
        const pthread_tls_offset: usize = @intCast(guest_static_data_start - guest_base);
        const pthread_tls_end = pthread_tls_offset + pthread_tsd_region_size;
        if (pthread_tls_end > executor.mem.data.len) return error.ThreadLocalAllocationFailed;
        @memset(executor.mem.data[pthread_tls_offset..pthread_tls_end], 0);
        executor.regs.gs_desc.base = guest_static_data_start;
        executor.regs.gs_desc.limit = pthread_tsd_region_size - 1;

        const owned_path = try allocator.dupe(u8, executable_path);
        errdefer allocator.free(owned_path);
        const directory = std.fs.path.dirname(executable_path) orelse ".";
        const owned_directory = try allocator.dupe(u8, directory);
        errdefer allocator.free(owned_directory);
        const application_root = try findApplicationRoot(allocator, executable_path, directory);
        errdefer allocator.free(application_root);

        return .{
            .allocator = allocator,
            .io = io,
            .executable_path = owned_path,
            .executable_directory = owned_directory,
            .application_root = application_root,
            .executor = executor,
            .static_cursor = guest_static_data_start + pthread_tsd_region_size,
            .pthread_tls_base_address = guest_static_data_start,
            .pthread_tsd_offset = pthread_tsd_offset,
            .files = posix_stdio.Table.init(allocator),
        };
    }

    pub fn deinit(self: *Runtime) void {
        self.sdl.deinit();
        self.mach.deinit();
        self.steam_host.deinit();
        self.files.deinit();
        execution_engine.removeIatEntriesForExecutor(&self.executor);
        for (self.steam_import_names.items) |name| self.allocator.free(name);
        self.steam_import_names.deinit(self.allocator);
        self.steam_proxies.deinit(self.allocator);
        self.guest_allocations.deinit(self.allocator);
        for (self.dylib_modules.items) |*module| module.deinit(self.allocator);
        self.dylib_modules.deinit(self.allocator);
        self.executor.deinit();
        self.allocator.free(self.executable_path);
        self.allocator.free(self.executable_directory);
        self.allocator.free(self.application_root);
    }

    pub fn loadMain(self: *Runtime, image: *loader.Image) !void {
        if (image.file_type != loader.mh_execute) return error.NotMachOExecutable;
        self.main_image = image.*;
        try self.mapImage(image.*, 0);
        try self.applyRebases(image.*, 0);
        self.main_entry = image.entry_point;
        self.executor.regs.eip = image.entry_point;
        // The executable and its slid dylibs occupy disjoint ranges in the
        // same guest address space. Keep the broad guard envelope guest-wide;
        // executable text segments below still authorize only mapped code.
        self.executor.setLoadedImageSize(guest_memory_size);
        self.executor.clearCodeTextSegments();
        for (image.segments) |segment| {
            if (segment.vmsize == 0 or segment.initprot & 4 == 0) continue;
            self.executor.addCodeTextSegment(.init(
                segment.vmaddr,
                segment.vmsize,
                true,
                segment.name,
            ));
        }
        try self.bindIndirectSymbols(image.*, 0);
        try self.applyDyldBindsInImage(image.*, 0);
        if (self.diagnostics.enabled) std.debug.print(
            "MACHO_I386_DEBUG_STAGE stage=map-main result=complete code_segments={d} imports={d}\n",
            .{ self.executor.code_text_count, self.import_count },
        );
    }

    pub fn loadExecutableDependencies(self: *Runtime, image: loader.Image) !void {
        for (image.dylibs) |dependency| {
            if (self.diagnostics.enabled) std.debug.print(
                "MACHO_I386_DEBUG_DEPENDENCY name={s} owner=main status=loading application_root={s}\n",
                .{ dependency.name, self.application_root },
            );
            _ = self.loadDylib(dependency.name, null) catch |err| {
                if (dependency.weak or isSystemDylib(dependency.name)) continue;
                if (self.diagnostics.enabled) std.debug.print(
                    "MACHO_I386_DEBUG_DEPENDENCY name={s} owner=main status=failed error={s}\n",
                    .{ dependency.name, @errorName(err) },
                );
                return err;
            };
        }
    }

    pub fn logImageDiagnostics(self: *Runtime, role: []const u8, path: []const u8, image: loader.Image, slide: u32) void {
        if (!self.diagnostics.enabled) return;
        std.debug.print(
            "MACHO_I386_DEBUG_IMAGE role={s} path={s} file_type={d} flags=0x{X:0>8} entry=0x{X:0>8} slide=0x{X:0>8} segments={d} sections={d} symbols={d} dylibs={d} rpaths={d} unhandled_load_commands={d} rebase_bytes={d} classic_local_relocations={d} classic_external_relocations={d} bind_bytes={d} lazy_bind_bytes={d} uuid_present={} min_os={} sdk={} build_platform={}\n",
            .{ role, path, image.file_type, image.flags, image.entry_point, slide, image.segments.len, image.sections.len, image.symbols.len, image.dylibs.len, image.rpaths.len, image.unhandled_load_commands.len, image.dyld.rebase_size, image.local_relocations.count, image.external_relocations.count, image.dyld.bind_size, image.dyld.lazy_bind_size, image.uuid != null, image.min_os_version orelse 0, image.sdk_version orelse 0, image.build_platform orelse 0 },
        );
        for (image.segments) |segment| {
            std.debug.print(
                "MACHO_I386_DEBUG_SEGMENT role={s} name={s} vmaddr=0x{X:0>8} mapped=0x{X:0>8} vmsize=0x{X:0>8} fileoff=0x{X:0>8} filesize=0x{X:0>8} maxprot=0x{X:0>2} initprot=0x{X:0>2}\n",
                .{ role, segment.name, segment.vmaddr, segment.vmaddr +% slide, segment.vmsize, segment.fileoff, segment.filesize, segment.maxprot, segment.initprot },
            );
        }
        for (image.dylibs) |dylib| {
            std.debug.print("MACHO_I386_DEBUG_DEPENDENCY role={s} name={s} weak={} status=declared\n", .{ role, dylib.name, dylib.weak });
        }
        for (image.rpaths) |rpath| {
            std.debug.print("MACHO_I386_DEBUG_RPATH role={s} path={s}\n", .{ role, rpath });
        }
        for (image.unhandled_load_commands) |command| {
            std.debug.print("MACHO_I386_DEBUG_LOAD_COMMAND role={s} command=0x{X:0>8} size={d} status=unhandled\n", .{ role, command.command, command.size });
        }
    }

    pub fn moduleForAddress(self: *const Runtime, address: u32) []const u8 {
        if (address == 0) return "<null>";
        if (self.main_image) |image| {
            if (imageContainsAddress(image, 0, address)) return self.executable_path;
        }
        for (self.dylib_modules.items) |module| {
            if (imageContainsAddress(module.image, module.slide, address)) return module.path;
        }
        return "<unmapped-or-thunk>";
    }

    pub fn logTerminalDiagnostics(self: *Runtime, steps: u64) void {
        if (!self.diagnostics.enabled) return;
        const regs = self.executor.regs;
        const final_instruction = x86.raw_decoder.decodeInstruction(regs.eip, self.instructionWindow(regs.eip)) catch null;
        std.debug.print(
            "MACHO_I386_DEBUG_TERMINAL steps={d} eip=0x{X:0>8} module={s} eax=0x{X:0>8} ebx=0x{X:0>8} ecx=0x{X:0>8} edx=0x{X:0>8} esi=0x{X:0>8} edi=0x{X:0>8} ebp=0x{X:0>8} esp=0x{X:0>8} eflags=0x{X:0>8} exception=0x{X:0>8} raw_stop_eip=0x{X:0>8} exit_status={d} terminated={} imports={d} unsupported_imports={d}\n",
            .{ steps, regs.eip, self.moduleForAddress(regs.eip), regs.eax, regs.ebx, regs.ecx, regs.edx, regs.esi, regs.edi, regs.ebp, regs.esp, regs.flags.raw(), regs.pending_exception, self.executor.raw_stop_eip, self.executor.exit_code, self.executor.terminated, self.diagnostics.total_import_calls, self.diagnostics.total_unsupported_import_calls },
        );
        if (final_instruction) |instruction| {
            std.debug.print("MACHO_I386_DEBUG_TERMINAL_INSTRUCTION text={s} unsupported_reason={s}\n", .{ instruction.textSlice(), instruction.unsupported_reason });
        } else {
            std.debug.print("MACHO_I386_DEBUG_TERMINAL_INSTRUCTION decode=failed\n", .{});
        }
        std.debug.print("MACHO_I386_DEBUG_TRAIL count={d} ordering=oldest-to-newest\n", .{self.diagnostics.history_count});
        for (0..self.diagnostics.history_count) |index| {
            const sample = self.diagnostics.sampleAt(index) orelse continue;
            const decoded = x86.raw_decoder.decodeInstruction(sample.eip, self.instructionWindow(sample.eip)) catch null;
            const text = if (decoded) |instruction| instruction.textSlice() else "<decode-failed>";
            const reason = if (decoded) |instruction| instruction.unsupported_reason else "";
            std.debug.print(
                "MACHO_I386_DEBUG_STEP step={d} eip=0x{X:0>8} module={s} instruction={s} reason={s} eax=0x{X:0>8} ebx=0x{X:0>8} ecx=0x{X:0>8} edx=0x{X:0>8} esi=0x{X:0>8} edi=0x{X:0>8} ebp=0x{X:0>8} esp=0x{X:0>8} eflags=0x{X:0>8} exception=0x{X:0>8}\n",
                .{ sample.step, sample.eip, self.moduleForAddress(sample.eip), text, reason, sample.regs.eax, sample.regs.ebx, sample.regs.ecx, sample.regs.edx, sample.regs.esi, sample.regs.edi, sample.regs.ebp, sample.regs.esp, sample.regs.eflags, sample.regs.exception },
            );
        }
        self.diagnostics.logImportSummary();
        std.debug.print(
            "MACHO_I386_DEBUG_RUNTIME_MAP executable={s} loaded_dylibs={d} executable_segments={d} code_segments={d} allocated_guest_bytes={d} registered_imports={d} unimplemented_import_calls={d}\n",
            .{ self.executable_path, self.dylib_modules.items.len, if (self.main_image) |image| image.segments.len else 0, self.executor.code_text_count, self.executor.mem.data.len, self.import_count, self.unimplemented_import_calls },
        );
    }

    pub fn logRecentInstructions(self: *Runtime, steps: u64, limit: usize) void {
        const count = @min(limit, self.diagnostics.history_count);
        const first = self.diagnostics.history_count - count;
        std.debug.print("MACHO_I386_DEBUG_CHECKPOINT_TRAIL step={d} count={d} ordering=oldest-to-newest\n", .{ steps, count });
        for (first..self.diagnostics.history_count) |index| {
            const sample = self.diagnostics.sampleAt(index) orelse continue;
            const decoded = x86.raw_decoder.decodeInstruction(sample.eip, self.instructionWindow(sample.eip)) catch null;
            const text = if (decoded) |instruction| instruction.textSlice() else "<decode-failed>";
            const reason = if (decoded) |instruction| instruction.unsupported_reason else "";
            std.debug.print(
                "MACHO_I386_DEBUG_CHECKPOINT_STEP step={d} eip=0x{X:0>8} module={s} instruction={s} reason={s} eax=0x{X:0>8} ebx=0x{X:0>8} ecx=0x{X:0>8} edx=0x{X:0>8} esi=0x{X:0>8} edi=0x{X:0>8} ebp=0x{X:0>8} esp=0x{X:0>8} eflags=0x{X:0>8} exception=0x{X:0>8}\n",
                .{ sample.step, sample.eip, self.moduleForAddress(sample.eip), text, reason, sample.regs.eax, sample.regs.ebx, sample.regs.ecx, sample.regs.edx, sample.regs.esi, sample.regs.edi, sample.regs.ebp, sample.regs.esp, sample.regs.eflags, sample.regs.exception },
            );
        }
    }

    pub fn logFilesystemPathTransition(self: *Runtime, eip: u32) void {
        for (self.dylib_modules.items) |module| {
            if (!std.mem.eql(u8, std.fs.path.basename(module.path), "hw.dylib")) continue;
            const get_local_path_return = std.math.add(u32, module.slide, 0x7ECA) catch continue;
            const expand_filename_return = std.math.add(u32, module.slide, 0xB1FCB) catch continue;
            if (eip == get_local_path_return) {
                std.debug.print(
                    "MACHO_I386_DYLD op=filesystem-get-local-path input_ptr=0x{X:0>8} input={s} output_ptr=0x{X:0>8} output={s} result=0x{X:0>8}\n",
                    .{ self.executor.regs.esi, self.cString(self.executor.regs.esi), self.executor.regs.ebx, self.cString(self.executor.regs.ebx), self.executor.regs.eax },
                );
            } else if (eip == expand_filename_return) {
                std.debug.print(
                    "MACHO_I386_DYLD op=expand-filename path_ptr=0x{X:0>8} path={s}\n",
                    .{ self.executor.regs.esi, self.cString(self.executor.regs.esi) },
                );
            }
        }
    }

    pub fn mapImage(self: *Runtime, image: loader.Image, slide: u32) !void {
        for (image.segments, 0..) |segment, segment_index| {
            if (segment.filesize > segment.vmsize) return error.InvalidSegmentSize;
            if (segment.vmsize == 0) continue;
            const address = std.math.add(u32, segment.vmaddr, slide) catch return error.GuestAddressOverflow;
            if (self.diagnostics.enabled) std.debug.print(
                "MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=map-segment phase=begin index={d} name={s} address=0x{X:0>8} vm_size=0x{X:0>8} file_offset=0x{X:0>8} file_size=0x{X:0>8}\n",
                .{ image.dylib_id orelse "<main>", segment_index, segment.name, address, segment.vmsize, segment.fileoff, segment.filesize },
            );
            const target = self.guestSlice(address, segment.vmsize) orelse {
                // PAGEZERO and other non-file-backed reservations may be
                // intentionally outside the guest address space. File-backed
                // segments must always fit or the image is not loadable.
                if (segment.filesize == 0) continue;
                return error.SegmentOutsideGuestMemory;
            };
            if (segment.filesize != 0) {
                const bytes = image.fileRange(segment.fileoff, segment.filesize) orelse return error.TruncatedSegment;
                @memcpy(target[0..segment.filesize], bytes);
            }
            @memset(target[segment.filesize..], 0);
            if (self.diagnostics.enabled) std.debug.print(
                "MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=map-segment phase=complete index={d}\n",
                .{ image.dylib_id orelse "<main>", segment_index },
            );
        }
    }

    pub fn applyRebases(self: *Runtime, image: loader.Image, slide: u32) !void {
        if (image.dyld.rebase_size == 0 or slide == 0) return;
        const stream = image.fileRange(image.dyld.rebase_offset, image.dyld.rebase_size) orelse return error.TruncatedRebaseStream;
        var cursor: usize = 0;
        var rebase_kind: u8 = 0;
        var segment_index: u8 = 0;
        var segment_offset: u32 = 0;

        while (cursor < stream.len) {
            const byte = stream[cursor];
            cursor += 1;
            const opcode = byte & 0xF0;
            const immediate = byte & 0x0F;
            switch (opcode) {
                0x00 => return,
                0x10 => rebase_kind = immediate,
                0x20 => {
                    segment_index = immediate;
                    segment_offset = try readUleb(stream, &cursor);
                },
                0x30 => segment_offset = std.math.add(u32, segment_offset, try readUleb(stream, &cursor)) catch return error.RebaseOffsetOverflow,
                0x40 => {
                    const advance = std.math.mul(u32, immediate, 4) catch return error.RebaseOffsetOverflow;
                    segment_offset = std.math.add(u32, segment_offset, advance) catch return error.RebaseOffsetOverflow;
                },
                0x50 => for (0..immediate) |_| {
                    try self.rebasePointer(image, slide, rebase_kind, segment_index, &segment_offset);
                },
                0x60 => {
                    const count = try readUleb(stream, &cursor);
                    for (0..count) |_| try self.rebasePointer(image, slide, rebase_kind, segment_index, &segment_offset);
                },
                0x70 => {
                    try self.rebasePointer(image, slide, rebase_kind, segment_index, &segment_offset);
                    segment_offset = std.math.add(u32, segment_offset, try readUleb(stream, &cursor)) catch return error.RebaseOffsetOverflow;
                },
                0x80 => {
                    const count = try readUleb(stream, &cursor);
                    const skip = try readUleb(stream, &cursor);
                    for (0..count) |_| {
                        try self.rebasePointer(image, slide, rebase_kind, segment_index, &segment_offset);
                        segment_offset = std.math.add(u32, segment_offset, skip) catch return error.RebaseOffsetOverflow;
                    }
                },
                else => return error.UnsupportedRebaseOpcode,
            }
        }
    }

    pub fn rebasePointer(self: *Runtime, image: loader.Image, slide: u32, rebase_kind: u8, segment_index: u8, segment_offset: *u32) !void {
        // The i386 dyld format uses pointer rebases for data/function pointers
        // and TEXT_ABSOLUTE32 for absolute 32-bit immediates in code. Both
        // receive the image slide; PC-relative text rebases are invariant
        // under a uniform image slide.
        if (rebase_kind != 1 and rebase_kind != 2 and rebase_kind != 3) return error.UnsupportedRebaseType;
        if (segment_index >= image.segments.len) return error.InvalidRebaseSegment;
        const segment = image.segments[segment_index];
        if (segment_offset.* > segment.vmsize or segment.vmsize - segment_offset.* < 4) return error.RebaseOutsideSegment;
        const segment_address = std.math.add(u32, segment.vmaddr, slide) catch return error.GuestAddressOverflow;
        const address = std.math.add(u32, segment_address, segment_offset.*) catch return error.GuestAddressOverflow;
        const pointer_bytes = self.guestSlice(address, 4) orelse return error.RebaseOutsideGuestMemory;
        const value = std.mem.readInt(u32, pointer_bytes[0..4], .little);
        const rebased = if (rebase_kind == 3)
            value
        else
            std.math.add(u32, value, slide) catch return error.RebasedPointerOverflow;
        std.mem.writeInt(u32, pointer_bytes[0..4], rebased, .little);
        segment_offset.* = std.math.add(u32, segment_offset.*, 4) catch return error.RebaseOffsetOverflow;
    }

    /// Mach-O executables rely on __mod_init_func for C++ globals and other
    /// runtime setup. dyld normally invokes these before the process entry
    /// point, so do the same with the guest interpreter before jumping to
    /// Apple's start stub.
    pub fn runInitializers(self: *Runtime, image: loader.Image, slide: u32) !void {
        var initializer_count: usize = 0;
        for (image.sections) |section| {
            if (section.flags & loader.section_type_mask != loader.s_mod_init_func) continue;
            if (section.size % 4 != 0) return error.InvalidInitializerSection;
            for (0..section.size / 4) |index| {
                const slot = std.math.add(u32, std.math.add(u32, section.addr, slide) catch return error.GuestAddressOverflow, @as(u32, @intCast(index * 4))) catch return error.GuestAddressOverflow;
                const slot_bytes = self.guestSlice(slot, 4) orelse return error.InitializerSlotOutsideGuestMemory;
                const stored_target = std.mem.readInt(u32, slot_bytes[0..4], .little);
                const target = try resolveInitializerTarget(image.segments, slide, stored_target) orelse stored_target;
                if (target == 0) continue;
                if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_INITIALIZER phase=begin image={s} index={d} slot=0x{X:0>8} stored=0x{X:0>8} target=0x{X:0>8}\n", .{ image.dylib_id orelse "<main>", index, slot, stored_target, target });
                try self.runInitializer(image, slide, target);
                if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_INITIALIZER phase=complete image={s} index={d} target=0x{X:0>8}\n", .{ image.dylib_id orelse "<main>", index, target });
                initializer_count += 1;
            }
        }
        std.debug.print("MACHO_I386: initializers completed count={d}\n", .{initializer_count});
    }

    pub fn runInitializer(self: *Runtime, image: loader.Image, slide: u32, target: u32) !void {
        var executable_target = false;
        for (image.segments) |segment| {
            if (segment.initprot & 4 == 0 or segment.vmsize == 0) continue;
            const segment_start = std.math.add(u32, segment.vmaddr, slide) catch return error.GuestAddressOverflow;
            const segment_end = std.math.add(u32, segment_start, segment.vmsize) catch return error.GuestAddressOverflow;
            if (target >= segment_start and target < segment_end) {
                executable_target = true;
                break;
            }
        }
        if (!executable_target) {
            std.debug.print("MACHO_I386: initializer target outside image target=0x{X:0>8} slide=0x{X:0>8} file_type={d}\n", .{ target, slide, image.file_type });
            for (image.segments) |segment| {
                const segment_start = std.math.add(u32, segment.vmaddr, slide) catch continue;
                const segment_end = std.math.add(u32, segment_start, segment.vmsize) catch continue;
                std.debug.print("MACHO_I386: initializer segment name={s} vmaddr=0x{X:0>8} start=0x{X:0>8} end=0x{X:0>8} vm=0x{X:0>8} prot=0x{X:0>2}\n", .{ segment.name, segment.vmaddr, segment_start, segment_end, segment.vmsize, segment.initprot });
            }
            return error.InitializerOutsideExecutableImage;
        }

        const saved_regs = self.executor.regs;
        const saved_stop_eip = self.executor.raw_stop_eip;
        defer {
            self.executor.regs = saved_regs;
            self.executor.raw_stop_eip = saved_stop_eip;
        }

        var stack_pointer = saved_regs.esp & ~@as(u32, 0xF);
        stack_pointer -= 4;
        self.writeGuest32(stack_pointer, initializer_return_sentinel) orelse return error.InitializerStackOutsideGuestMemory;
        self.executor.regs.esp = stack_pointer;
        self.executor.regs.eip = target;
        self.executor.raw_stop_eip = initializer_return_sentinel;
        native_crash.recordPhase("i386_initializer");
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_INITIALIZER_RUN phase=begin target=0x{X:0>8} slide=0x{X:0>8}\n", .{ target, slide });

        var steps: u64 = 0;
        var recent_instruction_pcs: [32]u32 = undefined;
        var recent_instruction_count: usize = 0;
        var recent_instruction_next: usize = 0;
        var thunks = x86.execution_engine.ThunkTable{};
        const saved_thunks = self.active_thunks;
        self.active_thunks = &thunks;
        defer self.active_thunks = saved_thunks;
        while (steps < maximum_initializer_steps and
            self.executor.regs.eip != initializer_return_sentinel and
            !self.executor.terminated) : (steps += 1)
        {
            native_crash.recordGuestProgress(steps, self.executor.regs.eip, 0, self.moduleForAddress(self.executor.regs.eip));
            if (self.diagnostics.enabled) {
                recent_instruction_pcs[recent_instruction_next] = self.executor.regs.eip;
                recent_instruction_next = (recent_instruction_next + 1) % recent_instruction_pcs.len;
                recent_instruction_count = @min(recent_instruction_count + 1, recent_instruction_pcs.len);
                if (steps != 0 and steps % 1_000_000 == 0) std.debug.print("MACHO_I386_DEBUG_INITIALIZER_RUN phase=progress target=0x{X:0>8} steps={d} eip=0x{X:0>8}\n", .{ target, steps, self.executor.regs.eip });
                if (steps < 64) {
                    const current_eip = self.executor.regs.eip;
                    if (x86.raw_decoder.decodeInstruction(current_eip, self.instructionWindow(current_eip)) catch null) |instruction| {
                        std.debug.print("MACHO_I386_DEBUG_INITIALIZER_INSTRUCTION step={d} eip=0x{X:0>8} instruction={s} eax=0x{X:0>8} ebx=0x{X:0>8} ecx=0x{X:0>8} edx=0x{X:0>8} esi=0x{X:0>8} edi=0x{X:0>8} ebp=0x{X:0>8} esp=0x{X:0>8} eflags=0x{X:0>8}\n", .{ steps, current_eip, instruction.textSlice(), self.executor.regs.eax, self.executor.regs.ebx, self.executor.regs.ecx, self.executor.regs.edx, self.executor.regs.esi, self.executor.regs.edi, self.executor.regs.ebp, self.executor.regs.esp, self.executor.regs.flags.raw() });
                    } else {
                        std.debug.print("MACHO_I386_DEBUG_INITIALIZER_INSTRUCTION step={d} eip=0x{X:0>8} decode=failed\n", .{ steps, current_eip });
                    }
                }
            }
            if (!execution_engine.execNext(&self.executor, &thunks)) {
                const stopped_eip = self.executor.regs.eip;
                const decoded = x86.raw_decoder.decodeInstruction(stopped_eip, self.instructionWindow(stopped_eip)) catch null;
                if (decoded) |instruction| {
                    std.debug.print("MACHO_I386: initializer stopped target=0x{X:0>8} eip=0x{X:0>8} exception=0x{X:0>8} instruction={s} reason={s}\n", .{
                        target,
                        stopped_eip,
                        self.executor.regs.pending_exception,
                        instruction.textSlice(),
                        instruction.unsupported_reason,
                    });
                } else {
                    std.debug.print("MACHO_I386: initializer stopped target=0x{X:0>8} eip=0x{X:0>8} exception=0x{X:0>8} decode-failed\n", .{ target, stopped_eip, self.executor.regs.pending_exception });
                }
                return error.InitializerExecutionStopped;
            }
        }
        if (self.executor.terminated) return error.InitializerTerminatedProcess;
        if (self.executor.regs.eip != initializer_return_sentinel) {
            const stopped_eip = self.executor.regs.eip;
            const decoded = x86.raw_decoder.decodeInstruction(stopped_eip, self.instructionWindow(stopped_eip)) catch null;
            if (decoded) |instruction| {
                std.debug.print("MACHO_I386: initializer limit target=0x{X:0>8} eip=0x{X:0>8} steps={d} eax=0x{X:0>8} ebx=0x{X:0>8} ecx=0x{X:0>8} edx=0x{X:0>8} esi=0x{X:0>8} edi=0x{X:0>8} instruction={s}\n", .{
                    target,
                    stopped_eip,
                    steps,
                    self.executor.regs.eax,
                    self.executor.regs.ebx,
                    self.executor.regs.ecx,
                    self.executor.regs.edx,
                    self.executor.regs.esi,
                    self.executor.regs.edi,
                    instruction.textSlice(),
                });
            } else {
                std.debug.print("MACHO_I386: initializer limit target=0x{X:0>8} eip=0x{X:0>8} steps={d} decode-failed\n", .{ target, stopped_eip, steps });
            }
            if (self.diagnostics.enabled) {
                const first = if (recent_instruction_count == recent_instruction_pcs.len) recent_instruction_next else 0;
                for (0..recent_instruction_count) |index| {
                    const pc = recent_instruction_pcs[(first + index) % recent_instruction_pcs.len];
                    std.debug.print("MACHO_I386: initializer trail index={d} eip=0x{X:0>8}\n", .{ index, pc });
                }
                const esp = self.executor.regs.esp;
                if (self.guestSlice(esp, 32)) |stack| {
                    std.debug.print("MACHO_I386: initializer stack esp=0x{X:0>8} words={X:0>8},{X:0>8},{X:0>8},{X:0>8},{X:0>8},{X:0>8},{X:0>8},{X:0>8}\n", .{
                        esp,
                        std.mem.readInt(u32, stack[0..4], .little),
                        std.mem.readInt(u32, stack[4..8], .little),
                        std.mem.readInt(u32, stack[8..12], .little),
                        std.mem.readInt(u32, stack[12..16], .little),
                        std.mem.readInt(u32, stack[16..20], .little),
                        std.mem.readInt(u32, stack[20..24], .little),
                        std.mem.readInt(u32, stack[24..28], .little),
                        std.mem.readInt(u32, stack[28..32], .little),
                    });
                }
            }
            return error.InitializerInstructionLimit;
        }
        std.debug.print("MACHO_I386: initializer returned address=0x{X:0>8} steps={d}\n", .{ target, steps });
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_INITIALIZER_RUN phase=complete target=0x{X:0>8} steps={d}\n", .{ target, steps });
    }

    pub fn bindIndirectSymbols(self: *Runtime, image: loader.Image, slide: u32) !void {
        for (image.sections) |section| {
            const section_kind = section.flags & loader.section_type_mask;
            if (section_kind != loader.s_non_lazy_symbol_pointers and section_kind != loader.s_lazy_symbol_pointers) continue;
            if (section.size % 4 != 0) return error.InvalidSymbolPointerSection;
            const count = section.size / 4;
            if (i386DyldTraceEnabled()) std.debug.print(
                "MACHO_I386_DYLD op=bind-section name={s},{s} addr=0x{X:0>8} slide=0x{X:0>8} size=0x{X:0>8} flags=0x{X:0>8} indirect_index={d} entries={d}\n",
                .{ section.segment_name, section.name, section.addr, slide, section.size, section.flags, section.indirect_index, count },
            );
            for (0..count) |entry_index| {
                const indirect_index = std.math.add(u32, section.indirect_index, @intCast(entry_index)) catch return error.InvalidIndirectSymbolIndex;
                const symbol = image.symbolForIndirect(indirect_index) orelse continue;
                const trace_stack_guard = i386DyldTraceEnabled() and std.mem.eql(u8, symbol.name, "___stack_chk_guard");
                const slot = std.math.add(u32, std.math.add(u32, section.addr, slide) catch return error.GuestAddressOverflow, @as(u32, @intCast(entry_index * 4))) catch return error.GuestAddressOverflow;
                if (trace_stack_guard) std.debug.print(
                    "MACHO_I386_DYLD op=bind-symbol name={s} section={s},{s} indirect_index={d} entry={d} kind=0x{X:0>2} n_type=0x{X:0>2} external={d} undefined={d} slot=0x{X:0>8}\n",
                    .{ symbol.name, section.segment_name, section.name, indirect_index, entry_index, symbol.kind, symbol.kind & loader.n_type, @intFromBool(symbol.kind & loader.n_ext != 0), @intFromBool(symbol.isUndefinedExternal()), slot },
                );
                if (!symbol.isUndefinedExternal()) continue;
                if (section_kind == loader.s_non_lazy_symbol_pointers) {
                    if (self.systemDataAddress(symbol.name)) |address| {
                        self.writeGuest32(slot, address) orelse return error.SymbolSlotOutsideGuestMemory;
                        if (trace_stack_guard) std.debug.print("MACHO_I386_DYLD op=bind-result name={s} slot=0x{X:0>8} address=0x{X:0>8} value=0x{X:0>8} provider=system-data\n", .{ symbol.name, slot, address, address });
                        continue;
                    }
                }
                if (self.resolveExport(symbol.name)) |address| {
                    self.writeGuest32(slot, address) orelse return error.SymbolSlotOutsideGuestMemory;
                    continue;
                }
                const target = self.registerImport(symbol.name) catch return error.ImportRegistrationFailed;
                self.writeGuest32(slot, target) orelse return error.SymbolSlotOutsideGuestMemory;
                execution_engine.addIatEntryForExecutor(&self.executor, slot, symbol.name);
            }
        }
    }

    pub fn rebindResolvedImports(self: *Runtime) !void {
        if (self.main_image) |image| {
            self.bindResolvedImportsInImage(image, 0);
            try self.applyDyldBindsInImage(image, 0);
        }
        for (self.dylib_modules.items) |module| {
            self.bindResolvedImportsInImage(module.image, module.slide);
            try self.applyDyldBindsInImage(module.image, module.slide);
        }
    }

    pub fn applyDyldBindsInImage(self: *Runtime, image: loader.Image, slide: u32) !void {
        try self.applyDyldBindStream(image, slide, image.dyld.bind_offset, image.dyld.bind_size, .regular);
        try self.applyDyldBindStream(image, slide, image.dyld.weak_bind_offset, image.dyld.weak_bind_size, .weak);
        try self.applyDyldBindStream(image, slide, image.dyld.lazy_bind_offset, image.dyld.lazy_bind_size, .lazy);
    }

    pub fn applyDyldBindStream(
        self: *Runtime,
        image: loader.Image,
        slide: u32,
        stream_offset: u32,
        stream_size: u32,
        stream_kind: dyld_bind.StreamKind,
    ) !void {
        if (stream_size == 0) return;
        const stream = image.fileRange(stream_offset, stream_size) orelse return error.TruncatedBindStream;
        var context = DyldBindContext{
            .runtime = self,
            .image = image,
            .slide = slide,
            .stream_kind = stream_kind,
        };
        const count = try dyld_bind.apply(stream, image.segments, slide, stream_kind, &context, applyDyldBind);
        if (i386DyldTraceEnabled()) std.debug.print(
            "MACHO_I386_DYLD op=bind-stream kind={s} slide=0x{X:0>8} records={d} bytes={d}\n",
            .{ @tagName(stream_kind), slide, count, stream.len },
        );
    }

    pub fn applyDyldBind(opaque_context: ?*anyopaque, binding: dyld_bind.Binding) anyerror!void {
        const context: *DyldBindContext = @ptrCast(@alignCast(opaque_context orelse return error.MissingBindContext));
        const runtime = context.runtime;
        const target = try runtime.resolveDyldBindTarget(
            context.image,
            context.slide,
            binding.dylib_ordinal,
            binding.symbol,
            binding.symbol_flags,
            context.stream_kind,
        );
        const target_value: i128 = target orelse 0;
        const resolved: i128 = target_value + binding.addend;
        const stored: u32 = switch (binding.kind) {
            .pointer, .text_absolute32 => blk: {
                if (resolved < 0 or resolved > std.math.maxInt(u32)) return error.BoundAddressOutOfRange;
                break :blk @intCast(resolved);
            },
            .text_pcrel32 => blk: {
                const place_after_operand = @as(i128, binding.location) + 4;
                const displacement = resolved - place_after_operand;
                if (displacement < std.math.minInt(i32) or displacement > std.math.maxInt(i32)) return error.BindDisplacementOutOfRange;
                break :blk @bitCast(@as(i32, @intCast(displacement)));
            },
        };
        runtime.writeGuest32(binding.location, stored) orelse return error.BindLocationOutsideGuestMemory;
    }

    pub fn resolveDyldBindTarget(
        self: *Runtime,
        image: loader.Image,
        slide: u32,
        ordinal: i16,
        symbol: []const u8,
        symbol_flags: u8,
        stream_kind: dyld_bind.StreamKind,
    ) !?u32 {
        // SDL's exported implementations are guest i386 code. The Mach-O
        // runtime owns their host-facing window and OpenGL behavior, so bind
        // these names to its adapter even when the requested dependency
        // (usually libSDL) exports the symbol. Resolving the dependency first
        // would bypass the adapter and run SDL's unavailable Cocoa backend.
        if (sdl_adapter.shouldInterpose(symbol)) return @as(?u32, try self.registerImport(symbol));

        var resolved: ?u32 = null;
        if (ordinal > 0) {
            const dependency_index: usize = @intCast(ordinal - 1);
            if (dependency_index >= image.dylibs.len) return error.BindDylibOrdinalOutOfRange;
            const requested = image.dylibs[dependency_index].name;
            for (self.dylib_modules.items) |module| {
                if (!sameDylibIdentity(requested, module.path, module.image.dylib_id)) continue;
                resolved = findExport(module.image, module.slide, symbol);
                if (resolved != null) break;
            }
            // Some old images bind through a re-exporting dependency. Keep
            // dyld's dependency-first behavior and use the already-loaded
            // flat scope only when that dependency has no direct definition.
            if (resolved == null) resolved = self.resolveExport(symbol);
        } else switch (ordinal) {
            0 => resolved = findDefinedSymbol(image, slide, symbol),
            -1 => if (self.main_image) |main| {
                resolved = findExport(main, 0, symbol) orelse findDefinedSymbol(main, 0, symbol);
            },
            -2, -3 => resolved = self.resolveExport(symbol),
            else => return error.InvalidBindDylibOrdinal,
        }

        if (resolved) |address| return address;
        if (self.systemDataAddress(symbol)) |address| return address;
        const weak = (symbol_flags & 0x01) != 0 or stream_kind == .weak or ordinal == -3;
        if (weak) return null;
        return @as(?u32, try self.registerImport(symbol));
    }

    pub fn bindResolvedImportsInImage(self: *Runtime, image: loader.Image, slide: u32) void {
        for (image.sections) |section| {
            const section_kind = section.flags & loader.section_type_mask;
            if (section_kind != loader.s_non_lazy_symbol_pointers and section_kind != loader.s_lazy_symbol_pointers) continue;
            if (section.size % 4 != 0) continue;
            for (0..section.size / 4) |entry_index| {
                const indirect_index = std.math.add(u32, section.indirect_index, @intCast(entry_index)) catch continue;
                const symbol = image.symbolForIndirect(indirect_index) orelse continue;
                if (!symbol.isUndefinedExternal()) continue;
                const address = self.resolveExport(symbol.name) orelse continue;
                const slot = std.math.add(u32, section.addr, slide) catch continue;
                const entry_offset: u32 = @intCast(entry_index * 4);
                const final_slot = std.math.add(u32, slot, entry_offset) catch continue;
                self.writeGuest32(final_slot, address) orelse continue;
            }
        }
    }

    pub fn resolveExport(self: *Runtime, symbol_name: []const u8) ?u32 {
        if (sdl_adapter.shouldInterpose(symbol_name)) return self.registerImport(symbol_name) catch null;
        if (self.main_image) |image| {
            if (findExport(image, 0, symbol_name)) |address| return address;
        }
        for (self.dylib_modules.items) |module| {
            if (findExport(module.image, module.slide, symbol_name)) |address| return address;
        }
        if (self.systemDataAddress(symbol_name)) |address| return address;
        return null;
    }

    pub fn loadDylib(self: *Runtime, requested_path: []const u8, owner_index: ?usize) !u32 {
        if (i386DyldTraceEnabled()) std.debug.print(
            "MACHO_I386_DYLD op=load-request path={s} owner={any}\n",
            .{ requested_path, owner_index },
        );
        if (self.installedSteamClientPathForRequest(requested_path)) |steam_client_path| {
            defer self.allocator.free(steam_client_path);
            self.steam_host.open(self.allocator, steam_client_path) catch |err| {
                if (self.diagnostics.enabled) std.debug.print("MACHO_I386_STEAM_BRIDGE load=failed request={s} path={s} error={s}\n", .{ requested_path, steam_client_path, @errorName(err) });
                return err;
            };
            if (self.diagnostics.enabled) std.debug.print("MACHO_I386_STEAM_BRIDGE load=host-native request={s} path={s} guest_handle=0x{X:0>8}\n", .{ requested_path, steam_client_path, steam_client_handle });
            return steam_client_handle;
        }
        if (isSystemDylib(requested_path)) {
            if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_DEPENDENCY name={s} provider=virtual-system-library status=resolved\n", .{requested_path});
            return systemDylibHandle(requested_path);
        }

        // GoldSrc passes its active game directory to dlopen when it asks the
        // platform layer to load the game's code. On macOS the platform
        // library is declared by liblist.gam; resolve that declaration before
        // treating the path as a Mach-O image. This also keeps mod-library
        // selection data-driven for other GoldSrc games.
        if (try self.resolveGoldSrcGameLibrary(requested_path, owner_index)) |game_library| {
            defer self.allocator.free(game_library);
            if (self.diagnostics.enabled) std.debug.print(
                "MACHO_I386_GOLDSRC_LIBRARY directory={s} selected={s}\n",
                .{ requested_path, game_library },
            );
            return self.loadDylib(game_library, owner_index);
        }

        const candidates = self.resolveDylibPaths(requested_path, owner_index) catch |err| {
            if (self.diagnostics.enabled) std.debug.print(
                "MACHO_I386_DEBUG_DEPENDENCY name={s} owner_index={any} status=resolution-failed error={s}\n",
                .{ requested_path, owner_index, @errorName(err) },
            );
            return err;
        };
        defer {
            for (candidates) |candidate| self.allocator.free(candidate);
            self.allocator.free(candidates);
        }

        var selected_path: ?[]const u8 = null;
        var selected_bytes: ?[]u8 = null;
        for (candidates, 0..) |candidate, candidate_index| {
            for (self.dylib_modules.items) |module| {
                if (std.mem.eql(u8, module.path, candidate)) {
                    if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_DYLIB_CANDIDATE requested={s} index={d} path={s} status=already-loaded handle=0x{X:0>8}\n", .{ requested_path, candidate_index, candidate, module.handle });
                    return module.handle;
                }
            }

            // A run path may deliberately resolve an Apple framework or
            // system dylib. Keep those virtualized through the host policy;
            // never read the host's system image into the guest loader.
            if (isSystemDylib(candidate)) {
                if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_DYLIB_CANDIDATE requested={s} index={d} path={s} status=virtual-system-library\n", .{ requested_path, candidate_index, candidate });
                return systemDylibHandle(candidate);
            }

            // Keep the i386 loader's bundle boundary in force before reading a
            // candidate. In particular, an @rpath found outside the app must
            // not be silently skipped in favor of a same-named bundled file.
            if (!isWithinDirectory(self.application_root, candidate)) {
                if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_DYLIB_CANDIDATE requested={s} index={d} path={s} status=rejected-outside-app-boundary root={s}\n", .{ requested_path, candidate_index, candidate, self.application_root });
                return error.DylibOutsideApplicationDirectory;
            }
            const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, candidate, self.allocator, .limited(512 * 1024 * 1024)) catch |read_error| {
                if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_DYLIB_CANDIDATE requested={s} index={d} path={s} status=read-failed error={s}\n", .{ requested_path, candidate_index, candidate, @errorName(read_error) });
                if (read_error == error.FileNotFound) continue;
                return read_error;
            };
            if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_DYLIB_CANDIDATE requested={s} index={d} path={s} status=selected bytes={d}\n", .{ requested_path, candidate_index, candidate, bytes.len });
            selected_path = candidate;
            selected_bytes = bytes;
            break;
        }
        const path = selected_path orelse {
            if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_DEPENDENCY name={s} candidates={d} status=not-found\n", .{ requested_path, candidates.len });
            return error.FileNotFound;
        };
        var bytes = selected_bytes.?;
        var owns_bytes = true;
        errdefer if (owns_bytes) self.allocator.free(bytes);
        const selected_image = loader.selectI386Slice(bytes) orelse {
            const magic = if (bytes.len >= 4) std.mem.readInt(u32, bytes[0..4], .little) else 0;
            const cpu = if (bytes.len >= 8) std.mem.readInt(u32, bytes[4..8], .little) else 0;
            std.debug.print("MACHO_I386: rejected dylib path={s} bytes={d} magic=0x{X:0>8} cpu=0x{X:0>8}\n", .{ path, bytes.len, magic, cpu });
            return error.DylibIsNotI386MachO;
        };
        if (selected_image.ptr != bytes.ptr or selected_image.len != bytes.len) {
            const thin_image = try self.allocator.dupe(u8, selected_image);
            self.allocator.free(bytes);
            bytes = thin_image;
            std.debug.print("MACHO_I386: selected universal i386 slice name={s} bytes={d}\n", .{ std.fs.path.basename(path), bytes.len });
        }

        var image = try loader.parse(self.allocator, bytes);
        var owns_image = true;
        errdefer if (owns_image) image.deinit();
        if (image.file_type != loader.mh_dylib) return error.NotMachODylib;

        const slide = self.reserveDylibSlide(image) catch return error.DylibAddressSpaceExhausted;
        self.logImageDiagnostics("dylib", path, image, slide);
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=map-image phase=begin slide=0x{X:0>8}\n", .{ path, slide });
        try self.mapImage(image, slide);
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=map-image phase=complete\n", .{path});
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=apply-rebases phase=begin bytes={d}\n", .{ path, image.dyld.rebase_size });
        try self.applyRebases(image, slide);
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=apply-rebases phase=complete\n", .{path});
        if (image.dyld.rebase_size == 0 and image.local_relocations.count != 0) {
            if (self.diagnostics.enabled) std.debug.print(
                "MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=apply-classic-local-relocations phase=begin count={d} slide=0x{X:0>8}\n",
                .{ path, image.local_relocations.count, slide },
            );
            const applied = try classic_reloc.applyLocal(image, slide, self.executor.mem.base, self.executor.mem.data);
            std.debug.print(
                "MACHO_I386_DYLD op=classic-local-relocations image={s} records={d} applied={d} slide=0x{X:0>8}\n",
                .{ std.fs.path.basename(path), image.local_relocations.count, applied, slide },
            );
            if (self.diagnostics.enabled) std.debug.print(
                "MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=apply-classic-local-relocations phase=complete applied={d}\n",
                .{ path, applied },
            );
        }
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=register-code-segments phase=begin\n", .{path});
        for (image.segments, 0..) |segment, segment_index| {
            if (segment.vmsize == 0 or segment.initprot & 4 == 0) continue;
            const address = std.math.add(u32, segment.vmaddr, slide) catch return error.GuestAddressOverflow;
            self.executor.addCodeTextSegment(.init(address, segment.vmsize, true, segment.name));
            if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=register-code-segment phase=complete index={d} count={d}\n", .{ path, segment_index, self.executor.code_text_count });
        }
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=register-code-segments phase=complete\n", .{path});

        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=copy-module-path phase=begin\n", .{path});
        const owned_path = try self.allocator.dupe(u8, path);
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=copy-module-path phase=complete bytes={d}\n", .{ path, owned_path.len });
        var owns_path = true;
        errdefer if (owns_path) self.allocator.free(owned_path);
        const handle = slide;
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=append-module phase=begin modules={d}\n", .{ path, self.dylib_modules.items.len });
        try self.dylib_modules.append(self.allocator, .{
            .path = owned_path,
            .bytes = bytes,
            .image = image,
            .slide = slide,
            .handle = handle,
            .owner_index = owner_index,
        });
        // Ownership moves only after append succeeds; subsequent failures are
        // cleaned up with the runtime's module table.
        owns_bytes = false;
        owns_image = false;
        owns_path = false;
        const module_index = self.dylib_modules.items.len - 1;
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=append-module phase=complete index={d} modules={d}\n", .{ path, module_index, self.dylib_modules.items.len });

        var dependency_index: usize = 0;
        while (dependency_index < self.dylib_modules.items[module_index].image.dylibs.len) : (dependency_index += 1) {
            const dependency = self.dylib_modules.items[module_index].image.dylibs[dependency_index];
            if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=load-dependency phase=begin index={d} name={s}\n", .{ path, dependency_index, dependency.name });
            _ = self.loadDylib(dependency.name, module_index) catch |dependency_error| {
                if (dependency.weak or isSystemDylib(dependency.name)) continue;
                self.setErrorFmt("could not load dependency '{s}': {s}", .{ dependency.name, @errorName(dependency_error) });
                return dependency_error;
            };
            if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=load-dependency phase=complete index={d}\n", .{ path, dependency_index });
        }

        const loaded_image = self.dylib_modules.items[module_index].image;
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=bind-indirect-symbols phase=begin\n", .{path});
        try self.bindIndirectSymbols(loaded_image, slide);
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=bind-indirect-symbols phase=complete\n", .{path});
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=rebind-resolved-imports phase=begin\n", .{path});
        try self.rebindResolvedImports();
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=rebind-resolved-imports phase=complete\n", .{path});
        self.dylib_modules.items[module_index].initialized = true;
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=run-initializers phase=begin\n", .{path});
        try self.runInitializers(loaded_image, slide);
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_DEBUG_LOAD_STAGE image={s} stage=run-initializers phase=complete\n", .{path});
        if (std.mem.eql(u8, std.fs.path.basename(path), "vgui.dylib")) {
            try self.initializeVguiAllocatorCallbacks(loaded_image, slide);
        }
        std.debug.print(
            "MACHO_I386: dylib loaded name={s} handle=0x{X:0>8} slide=0x{X:0>8} exports={d}\n",
            .{ std.fs.path.basename(path), handle, slide, exportedSymbolCount(loaded_image) },
        );
        return handle;
    }

    pub fn resolveGoldSrcGameLibrary(self: *Runtime, requested_path: []const u8, owner_index: ?usize) !?[]u8 {
        const candidates = try self.resolveDylibPaths(requested_path, owner_index);
        defer {
            for (candidates) |candidate| self.allocator.free(candidate);
            self.allocator.free(candidates);
        }

        for (candidates) |candidate| {
            if (!isWithinDirectory(self.application_root, candidate)) return error.DylibOutsideApplicationDirectory;
            const info = std.Io.Dir.cwd().statFile(self.io, candidate, .{}) catch continue;
            if (info.kind != .directory) continue;

            const manifest_path = try std.fs.path.join(self.allocator, &.{ candidate, "liblist.gam" });
            defer self.allocator.free(manifest_path);
            const manifest = std.Io.Dir.cwd().readFileAlloc(self.io, manifest_path, self.allocator, .limited(1024 * 1024)) catch continue;
            defer self.allocator.free(manifest);

            const library_name = parseGoldSrcMacGameLibrary(manifest) orelse continue;
            if (library_name.len == 0 or std.fs.path.isAbsolute(library_name)) continue;
            const normalized_name = try self.allocator.dupe(u8, library_name);
            defer self.allocator.free(normalized_name);
            for (normalized_name) |*byte| if (byte.* == '\\') {
                byte.* = '/';
            };

            const library_path = try std.fs.path.resolve(self.allocator, &.{ candidate, normalized_name });
            errdefer self.allocator.free(library_path);
            if (!isWithinDirectory(self.executable_directory, library_path)) return error.GuestPathOutsideApplication;
            const library_info = std.Io.Dir.cwd().statFile(self.io, library_path, .{}) catch continue;
            if (library_info.kind != .file) continue;
            return library_path;
        }
        return null;
    }

    /// VGUI's legacy Mach-O build keeps its C++ new/delete dispatch pointers
    /// unset until the embedding engine calls these private setters. Its
    /// dependent hardware library can run constructors before the engine has
    /// a chance to make that call, though. Passing null uses VGUI's own
    /// imported malloc/free defaults, matching the setters' documented
    /// fallback behavior while still executing the guest implementation.
    pub fn initializeVguiAllocatorCallbacks(self: *Runtime, image: loader.Image, slide: u32) !void {
        const malloc_setter = findCallableSymbol(image.symbols, slide, "__Z14vgui_setMallocPFPvmE");
        const free_setter = findCallableSymbol(image.symbols, slide, "__Z12vgui_setFreePFvPvE");
        if (malloc_setter == null or free_setter == null) {
            std.debug.print(
                "MACHO_I386: VGUI allocator bootstrap skipped symbols={d} malloc_setter={} free_setter={}\n",
                .{ image.symbols.len, malloc_setter != null, free_setter != null },
            );
            for (image.symbols) |symbol| {
                if (std.mem.indexOf(u8, symbol.name, "vgui_setMalloc") == null and
                    std.mem.indexOf(u8, symbol.name, "vgui_setFree") == null) continue;
                std.debug.print(
                    "MACHO_I386: VGUI allocator candidate name={s} kind=0x{X:0>2} section={d} value=0x{X:0>8}\n",
                    .{ symbol.name, symbol.kind, symbol.section, symbol.value },
                );
            }
            return;
        }

        var local_thunks = execution_engine.ThunkTable{};
        const previous_thunks = self.active_thunks;
        if (previous_thunks == null) self.active_thunks = &local_thunks;
        defer self.active_thunks = previous_thunks;

        _ = self.callGuestOneArgument(malloc_setter.?, 0) orelse return error.VguiMallocSetterFailed;
        _ = self.callGuestOneArgument(free_setter.?, 0) orelse return error.VguiFreeSetterFailed;
        std.debug.print(
            "MACHO_I386: VGUI allocator callbacks initialized through guest setters malloc=0x{X:0>8} free=0x{X:0>8} source=library defaults\n",
            .{ malloc_setter.?, free_setter.? },
        );
    }

    pub fn resolveDylibPaths(self: *Runtime, requested_path: []const u8, owner_index: ?usize) ![][]u8 {
        var paths: std.ArrayList([]u8) = .empty;
        errdefer {
            for (paths.items) |path| self.allocator.free(path);
            paths.deinit(self.allocator);
        }

        if (std.mem.startsWith(u8, requested_path, "@rpath/")) {
            const suffix = requested_path[7..];
            if (suffix.len == 0) return error.EmptyDylibInstallName;

            // DYLD_LIBRARY_PATH is checked against the library filename
            // before the image's run-path stack. Steam's legacy macOS game
            // bundles use @rpath install names without LC_RPATH entries and
            // provide their colocated libraries through this environment
            // variable. Keep the application-root check in loadDylib so an
            // environment path cannot escape the guest bundle.
            if (std.c.getenv("DYLD_LIBRARY_PATH")) |search_path| {
                try appendLibrarySearchPathCandidates(
                    self.allocator,
                    &paths,
                    std.mem.sliceTo(search_path, 0),
                    std.fs.path.basename(suffix),
                );
            }

            var current_owner = owner_index;
            while (current_owner) |index| {
                if (index >= self.dylib_modules.items.len) return error.InvalidDylibOwner;
                const module = self.dylib_modules.items[index];
                try self.appendRunpathCandidates(&paths, module.image.rpaths, module.path, suffix);
                current_owner = module.owner_index;
            }
            if (self.main_image) |image| {
                try self.appendRunpathCandidates(&paths, image.rpaths, self.executable_path, suffix);
            }
            if (paths.items.len == 0) return error.DylibRunpathNotFound;
            return try paths.toOwnedSlice(self.allocator);
        }

        const owner_path = if (owner_index) |index| blk: {
            if (index >= self.dylib_modules.items.len) return error.InvalidDylibOwner;
            break :blk self.dylib_modules.items[index].path;
        } else self.executable_path;
        if (std.mem.startsWith(u8, requested_path, "@loader_path/")) {
            const owner_directory = std.fs.path.dirname(owner_path) orelse self.executable_directory;
            const suffix = requested_path[13..];
            try appendUniquePath(self.allocator, &paths, try std.fs.path.resolve(self.allocator, &.{ owner_directory, suffix }));

            // DYLD_LIBRARY_PATH is a relocation/search path even when an
            // install name carries an @loader_path token. Keep the image's
            // colocated path first, then try the caller's configured library
            // roots. Steam's game client dylibs rely on this for libraries
            // shipped at the application root rather than beside the client.
            if (std.c.getenv("DYLD_LIBRARY_PATH")) |search_path| {
                try appendLibrarySearchPathCandidates(
                    self.allocator,
                    &paths,
                    std.mem.sliceTo(search_path, 0),
                    suffix,
                );
            }
        } else if (std.mem.startsWith(u8, requested_path, "@executable_path/")) {
            try appendUniquePath(self.allocator, &paths, try std.fs.path.resolve(self.allocator, &.{ self.executable_directory, requested_path[17..] }));
        } else if (std.fs.path.isAbsolute(requested_path)) {
            try appendUniquePath(self.allocator, &paths, try std.fs.path.resolve(self.allocator, &.{requested_path}));
        } else {
            const owner_directory = std.fs.path.dirname(owner_path) orelse self.executable_directory;
            try appendUniquePath(self.allocator, &paths, try std.fs.path.resolve(self.allocator, &.{ owner_directory, requested_path }));

            // Retain the prior app-root basename fallback for legacy flat
            // installs, but never use it to bypass an explicit @rpath search.
            const basename = std.fs.path.basename(requested_path);
            if (basename.len != 0) {
                try appendUniquePath(self.allocator, &paths, try std.fs.path.resolve(self.allocator, &.{ self.executable_directory, basename }));
            }
        }
        return try paths.toOwnedSlice(self.allocator);
    }

    pub fn appendRunpathCandidates(
        self: *Runtime,
        paths: *std.ArrayList([]u8),
        rpaths: []const []u8,
        rpath_owner_path: []const u8,
        suffix: []const u8,
    ) !void {
        for (rpaths) |rpath| {
            const resolved_rpath = try self.resolveRunpath(rpath, rpath_owner_path);
            defer self.allocator.free(resolved_rpath);
            const candidate = try std.fs.path.resolve(self.allocator, &.{ resolved_rpath, suffix });
            try appendUniquePath(self.allocator, paths, candidate);
        }
    }

    pub fn resolveRunpath(self: *Runtime, rpath: []const u8, loader_path: []const u8) ![]u8 {
        if (std.mem.eql(u8, rpath, "@loader_path")) {
            return self.allocator.dupe(u8, std.fs.path.dirname(loader_path) orelse self.executable_directory);
        }
        if (std.mem.startsWith(u8, rpath, "@loader_path/")) {
            const directory = std.fs.path.dirname(loader_path) orelse self.executable_directory;
            return std.fs.path.resolve(self.allocator, &.{ directory, rpath[13..] });
        }
        if (std.mem.eql(u8, rpath, "@executable_path")) return self.allocator.dupe(u8, self.executable_directory);
        if (std.mem.startsWith(u8, rpath, "@executable_path/")) {
            return std.fs.path.resolve(self.allocator, &.{ self.executable_directory, rpath[17..] });
        }
        if (std.fs.path.isAbsolute(rpath)) return std.fs.path.resolve(self.allocator, &.{rpath});
        if (std.mem.startsWith(u8, rpath, "@rpath/")) return error.NestedRunpathTokenUnsupported;
        return error.RelativeRunpathUnsupported;
    }

    pub fn reserveDylibSlide(self: *Runtime, image: loader.Image) !u32 {
        const slide = std.mem.alignForward(u32, self.next_dylib_slide, 0x10000);
        var image_end: u32 = 0;
        for (image.segments) |segment| {
            const end = std.math.add(u32, segment.vmaddr, segment.vmsize) catch return error.DylibAddressSpaceExhausted;
            image_end = @max(image_end, end);
        }
        const span = std.mem.alignForward(u32, image_end, 0x10000);
        const next = std.math.add(u32, slide, span) catch return error.DylibAddressSpaceExhausted;
        self.next_dylib_slide = std.math.add(u32, next, 0x10000) catch return error.DylibAddressSpaceExhausted;
        if (self.next_dylib_slide >= last_dylib_address) return error.DylibAddressSpaceExhausted;
        return slide;
    }

    pub fn lookupDlsym(self: *Runtime, handle: u32, requested_name: []const u8) ?u32 {
        var name_storage: ?[]u8 = null;
        defer if (name_storage) |storage| self.allocator.free(storage);
        const symbol_name = if (requested_name.len != 0 and requested_name[0] == '_')
            requested_name
        else blk: {
            name_storage = std.fmt.allocPrint(self.allocator, "_{s}", .{requested_name}) catch return null;
            break :blk name_storage.?;
        };

        if (sdl_adapter.shouldInterpose(symbol_name)) return self.registerImport(symbol_name) catch null;

        if (handle == steam_client_handle) {
            if (std.mem.eql(u8, canonicalImportName(symbol_name), "CreateInterface")) {
                return self.registerImport("rosette_steam_create_interface") catch null;
            }
            return null;
        }

        if (handle == 0 or handle == 0xFFFF_FFFE or handle == 0xFFFF_FFFF) {
            if (self.resolveExport(symbol_name)) |address| return address;
            return self.registerImport(symbol_name) catch null;
        }
        for (self.dylib_modules.items, 0..) |module, module_index| {
            if (module.handle != handle) continue;
            if (findExport(module.image, module.slide, symbol_name)) |address| return address;
            // dlsym(handle, name) searches the requested image and its
            // dependency closure. Searching every loaded image here leaks
            // unrelated symbols across handles: GoldSrc's blob probe for
            // `F` was incorrectly satisfied by the engine's `_F` export,
            // which caused the client library load to be skipped.
            for (self.dylib_modules.items, 0..) |dependency, dependency_index| {
                if (dependency_index == module_index or
                    !isDylibDependencyOf(self.dylib_modules.items, module_index, dependency_index)) continue;
                if (findExport(dependency.image, dependency.slide, symbol_name)) |address| return address;
            }
            return null;
        }
        // System framework handles are virtual. Returning a synthetic import
        // target lets the shared macOS API policy decide what the call means.
        if (handle & 0xF000_0000 == 0xF000_0000) return self.registerImport(symbol_name) catch null;
        return null;
    }

    pub fn registerImport(self: *Runtime, name: []const u8) !u32 {
        try self.executor.import_table.put(name, importThunk);
        const target = self.next_import_target;
        self.next_import_target = std.math.add(u32, self.next_import_target, 4) catch return error.ImportTargetOverflow;
        self.import_count += 1;
        if (std.mem.eql(u8, canonicalImportName(name), "alphasort")) self.alphasort_import_address = target;
        execution_engine.addIatDirectTargetForExecutor(&self.executor, target, name);
        return target;
    }

    pub const installedSteamClientPathForRequest = runtime_compat.installedSteamClientPathForRequest;
    pub const registerSteamProxy = runtime_compat.registerSteamProxy;
    pub const hostSteamInterface = runtime_compat.hostSteamInterface;
    pub const dispatchSteamImport = runtime_compat.dispatchSteamImport;
    pub const dispatchSteamClient = runtime_compat.dispatchSteamClient;
    pub const dispatchSteamClientGetInterface = runtime_compat.dispatchSteamClientGetInterface;
    pub const dispatchSteamUser = runtime_compat.dispatchSteamUser;
    pub const dispatchSteamFriends = runtime_compat.dispatchSteamFriends;
    pub const dispatchSteamUtils = runtime_compat.dispatchSteamUtils;
    pub const dispatchSteamApps = runtime_compat.dispatchSteamApps;
    pub const dispatchLegacySteamAccessor = runtime_compat.dispatchLegacySteamAccessor;
    pub const logUnsupportedSteamMethod = runtime_compat.logUnsupportedSteamMethod;
    pub fn makeInitialStack(self: *Runtime, args: []const []const u8) !void {
        const memory_end = std.math.add(u32, self.executor.mem.base, @intCast(self.executor.mem.data.len)) catch return error.GuestAddressOverflow;
        var cursor = memory_end - stack_reserve;
        const argc: usize = args.len + 1;
        const argv = try self.allocator.alloc(u32, argc);
        defer self.allocator.free(argv);

        var index: usize = argc;
        while (index > 0) {
            index -= 1;
            const value = if (index == 0) self.executable_path else args[index - 1];
            cursor = try self.pushGuestCString(cursor, value);
            argv[index] = cursor;
        }
        cursor &= ~@as(u32, 0xF);
        const table_bytes = (argc + 2) * 4;
        const initial_stack = cursor - @as(u32, @intCast(table_bytes));
        self.writeGuest32(initial_stack, @intCast(argc)) orelse return error.StackOutsideGuestMemory;
        for (argv, 0..) |address, arg_index| {
            const slot = initial_stack + 4 + @as(u32, @intCast(arg_index * 4));
            self.writeGuest32(slot, address) orelse return error.StackOutsideGuestMemory;
        }
        self.writeGuest32(initial_stack + 4 + @as(u32, @intCast(argc * 4)), 0) orelse return error.StackOutsideGuestMemory;
        self.writeGuest32(initial_stack + 8 + @as(u32, @intCast(argc * 4)), 0) orelse return error.StackOutsideGuestMemory;
        self.executor.regs.esp = initial_stack;
        self.executor.mem.stack_hint = initial_stack;
    }

    pub fn pushGuestCString(self: *Runtime, cursor: u32, value: []const u8) !u32 {
        const size = std.math.add(u32, @intCast(value.len), 1) catch return error.StackOverflow;
        const address = cursor - size;
        const target = self.guestSlice(address, size) orelse return error.StackOutsideGuestMemory;
        @memcpy(target[0..value.len], value);
        target[value.len] = 0;
        return address;
    }

    pub fn importArg(self: *Runtime, index: u32) u32 {
        const offset = std.math.mul(u32, index, 4) catch return 0;
        const address = std.math.add(u32, self.executor.regs.esp, offset) catch return 0;
        return self.executor.mem.read32(address);
    }

    /// Model only the unavailable-host outcomes of Mach IPC calls. The guest
    /// must see an error when Rosette has no corresponding task, port, or
    /// bootstrap service; a fabricated success can make Steam's IPC polling
    /// loop spin forever before the application creates its window.
    pub fn dispatchMachImport(self: *Runtime, name: []const u8) bool {
        if (std.mem.eql(u8, name, "getpid")) {
            self.executor.regs.eax = @intCast(std.c.getpid());
            return true;
        }
        if (std.mem.eql(u8, name, "bootstrap_look_up")) {
            const output_port = self.importArg(2);
            var port: u32 = 0;
            var result = self.mach.lookupSteamService(self.cString(self.importArg(1)), &port);
            if (output_port == 0 or self.writeGuest32(output_port, port) == null) result = mach_ipc.kern_invalid_address;
            self.executor.regs.eax = result;
            self.logMachImport(name, result, port);
            return true;
        }
        if (std.mem.eql(u8, name, "mach_port_allocate")) {
            const output_port = self.importArg(2);
            var port: u32 = 0;
            var result = self.mach.allocateReceivePort(self.importArg(1), &port);
            if (output_port == 0 or self.writeGuest32(output_port, port) == null) result = mach_ipc.kern_invalid_address;
            self.executor.regs.eax = result;
            self.logMachImport(name, result, port);
            return true;
        }
        if (std.mem.eql(u8, name, "mach_msg")) {
            const options = self.importArg(1);
            const send_size = self.importArg(2);
            const receive_size = self.importArg(3);
            const receive_port = self.importArg(4);
            const buffer_size = @max(
                if (options & mach_ipc.mach_send_msg != 0) send_size else 0,
                if (options & mach_ipc.mach_rcv_msg != 0) receive_size else 0,
            );
            const buffer = self.guestSlice(self.importArg(0), buffer_size) orelse {
                self.executor.regs.eax = if (options & mach_ipc.mach_send_msg != 0) mach_ipc.mach_send_invalid_data else mach_ipc.mach_rcv_invalid_data;
                self.logMachImport(name, self.executor.regs.eax, receive_port);
                return true;
            };
            self.executor.regs.eax = self.mach.message(
                buffer,
                options,
                send_size,
                receive_size,
                receive_port,
                self.importArg(5),
                self.importArg(6),
            );
            self.logMachImport(name, self.executor.regs.eax, receive_port);
            return true;
        }
        if (std.mem.eql(u8, name, "mach_port_deallocate")) {
            self.executor.regs.eax = self.mach.deallocatePort(self.importArg(1));
            self.logMachImport(name, self.executor.regs.eax, self.importArg(1));
            return true;
        }
        if (std.mem.eql(u8, name, "mach_port_type")) {
            var port_type: u32 = 0;
            var result = self.mach.portType(self.importArg(1), &port_type);
            if (self.importArg(2) == 0 or self.writeGuest32(self.importArg(2), port_type) == null) result = mach_ipc.kern_invalid_address;
            self.executor.regs.eax = result;
            self.logMachImport(name, result, self.importArg(1));
            return true;
        }
        if (std.mem.eql(u8, name, "mach_port_destroy")) {
            self.executor.regs.eax = self.mach.destroyPort(self.importArg(1));
            self.logMachImport(name, self.executor.regs.eax, self.importArg(1));
            return true;
        }
        return false;
    }

    pub fn logMachImport(self: *Runtime, name: []const u8, result: u32, port: u32) void {
        self.mach_ipc_calls +|= 1;
        if (self.mach_ipc_calls <= 24) {
            std.debug.print(
                "MACHO_I386_MACH_IPC operation={s} result=0x{X:0>8} port=0x{X:0>8} policy=steam-ipc-allowlist\n",
                .{ name, result, port },
            );
        }
    }

    pub const dispatchImport = runtime_compat.dispatchImport;

    pub const handleScandir = runtime_compat.handleScandir;
    pub const handleMkdir = runtime_compat.handleMkdir;
    pub const handleUnlink = runtime_compat.handleUnlink;
    pub const handleMemoryCopy = runtime_compat.handleMemoryCopy;
    pub const handleMemorySet = runtime_compat.handleMemorySet;
    pub const handleMemsetPattern16 = runtime_compat.handleMemsetPattern16;
    pub const handleStrdup = runtime_compat.handleStrdup;
    pub const handleSnprintfChecked = runtime_compat.handleSnprintfChecked;
    pub const handleSprintfChecked = runtime_compat.handleSprintfChecked;
    pub const handleSscanf = runtime_compat.handleSscanf;
    pub const handleCeil = runtime_compat.handleCeil;
    pub const handlePow = runtime_compat.handlePow;
    pub const handleLdexp = runtime_compat.handleLdexp;
    pub const pushX87Result = runtime_compat.pushX87Result;
    pub const pushX87Value = runtime_compat.pushX87Value;
    pub const handleStat = runtime_compat.handleStat;
    pub const resolveGuestFilePath = runtime_compat.resolveGuestFilePath;
    pub const handleStringCopy = runtime_compat.handleStringCopy;
    pub const handleCheckedStringCopy = runtime_compat.handleCheckedStringCopy;
    pub const failFortifiedStringCall = runtime_compat.failFortifiedStringCall;
    pub const handleStringSearch = runtime_compat.handleStringSearch;
    pub const handleGetenv = runtime_compat.handleGetenv;
    pub const handleGettimeofday = runtime_compat.handleGettimeofday;
    pub const handleTime = runtime_compat.handleTime;
    pub const handleCalloc = runtime_compat.handleCalloc;
    pub const handleRealloc = runtime_compat.handleRealloc;
    pub const handleSnprintf = runtime_compat.handleSnprintf;
    pub const handleVsnprintf = runtime_compat.handleVsnprintf;
    pub const collectStackFormatArguments = runtime_compat.collectStackFormatArguments;
    pub const collectVaFormatArguments = runtime_compat.collectVaFormatArguments;
    pub const writeFormatted = runtime_compat.writeFormatted;
    pub const handleFputs = runtime_compat.handleFputs;
    pub const handlePrintf = runtime_compat.handlePrintf;

    pub const handleGetopt = runtime_compat.handleGetopt;
    pub const handleSysctl = runtime_compat.handleSysctl;
    pub const handleUsleep = runtime_compat.handleUsleep;
    pub const handleDivdi3 = runtime_compat.handleDivdi3;
    pub const handleUnsignedDivision = runtime_compat.handleUnsignedDivision;
    pub const handleFixunsdfdi = runtime_compat.handleFixunsdfdi;
    pub const handleStrtol = runtime_compat.handleStrtol;
    pub const handlePthreadKeyCreate = runtime_compat.handlePthreadKeyCreate;
    pub const handlePthreadOnce = runtime_compat.handlePthreadOnce;
    pub const handlePthreadSetSpecific = runtime_compat.handlePthreadSetSpecific;
    pub const handlePthreadGetSpecific = runtime_compat.handlePthreadGetSpecific;
    pub const handlePthreadKeyDelete = runtime_compat.handlePthreadKeyDelete;
    pub const handlePthreadMutexAttrInit = runtime_compat.handlePthreadMutexAttrInit;
    pub const handlePthreadMutexAttrDestroy = runtime_compat.handlePthreadMutexAttrDestroy;
    pub const handlePthreadMutexAttrSetType = runtime_compat.handlePthreadMutexAttrSetType;
    pub const handlePthreadMutexInit = runtime_compat.handlePthreadMutexInit;
    pub const handlePthreadMutexDestroy = runtime_compat.handlePthreadMutexDestroy;
    pub const findOrCreatePthreadMutex = runtime_compat.findOrCreatePthreadMutex;
    pub const handlePthreadMutexLock = runtime_compat.handlePthreadMutexLock;
    pub const handlePthreadMutexUnlock = runtime_compat.handlePthreadMutexUnlock;
    pub const handlePthreadCondTimedWait = runtime_compat.handlePthreadCondTimedWait;
    pub const pthreadKeyIsValid = runtime_compat.pthreadKeyIsValid;
    pub const pthreadTsdAddress = runtime_compat.pthreadTsdAddress;
    pub const callGuestOneArgument = runtime_compat.callGuestOneArgument;
    pub const isGuestExecutable = runtime_compat.isGuestExecutable;

    const Stream = enum { stdin, stdout, stderr };

    pub fn systemDataAddress(self: *Runtime, symbol: []const u8) ?u32 {
        if (std.mem.eql(u8, symbol, "___stack_chk_guard")) {
            if (self.stack_guard_address == 0) {
                self.stack_guard_address = self.allocStatic(4) orelse return null;
                // A stable, non-zero canary is sufficient for code that only
                // reads the platform guard; it remains private to this guest.
                _ = self.writeGuest32(self.stack_guard_address, 0xA5C3_91E7);
            }
            return self.stack_guard_address;
        }
        if (std.mem.eql(u8, symbol, "___stdinp")) return self.streamPointer(.stdin);
        if (std.mem.eql(u8, symbol, "___stdoutp")) return self.streamPointer(.stdout);
        if (std.mem.eql(u8, symbol, "___stderrp")) return self.streamPointer(.stderr);
        if (std.mem.eql(u8, symbol, "__DefaultRuneLocale")) {
            if (self.default_rune_locale_address == 0) {
                self.default_rune_locale_address = self.allocStatic(256) orelse return null;
            }
            return self.default_rune_locale_address;
        }
        if (libstdcxx_abi.isEmptyRepStorageSymbol(symbol)) {
            self.ensureLibstdcxxEmptyRep() orelse return null;
            return self.libstdcxx_empty_rep_address;
        }
        return null;
    }

    fn ensureLibstdcxxEmptyRep(self: *Runtime) ?void {
        if (self.libstdcxx_empty_rep_address == 0) {
            self.libstdcxx_empty_rep_address = self.allocStatic(libstdcxx_abi.empty_rep_storage_size) orelse return null;
        }
        const storage = self.guestSlice(self.libstdcxx_empty_rep_address, libstdcxx_abi.empty_rep_storage_size) orelse return null;
        @memset(storage, 0);
        std.mem.writeInt(u32, storage[8..12], @bitCast(@as(i32, -1)), .little);
        return {};
    }

    pub fn libstdcxxGuest(self: *Runtime) libstdcxx_abi.Guest {
        return .{
            .allocator = self.allocator,
            .context = self,
            .memory_base = self.executor.mem.base,
            .memory = self.executor.mem.data,
            .empty_rep_base = self.libstdcxx_empty_rep_address,
            .argument = readLibstdcxxArgument,
            .allocate_tracked = allocateLibstdcxxGuest,
            .forget_tracked = forgetLibstdcxxGuest,
        };
    }

    fn streamPointer(self: *Runtime, stream: Stream) ?u32 {
        const slot = switch (stream) {
            .stdin => &self.stdin_pointer_address,
            .stdout => &self.stdout_pointer_address,
            .stderr => &self.stderr_pointer_address,
        };
        if (slot.* == 0) {
            slot.* = self.allocStatic(4) orelse return null;
            _ = self.writeGuest32(slot.*, 0);
        }
        return slot.*;
    }

    pub fn guestSlice(self: *Runtime, address: u32, size: anytype) ?[]u8 {
        if (address < self.executor.mem.base) return null;
        const offset: usize = @intCast(address - self.executor.mem.base);
        const length: usize = @intCast(size);
        const end = std.math.add(usize, offset, length) catch return null;
        if (end > self.executor.mem.data.len) return null;
        return self.executor.mem.data[offset..end];
    }

    pub fn guestRemainingSlice(self: *Runtime, address: u32) ?[]u8 {
        if (address < self.executor.mem.base) return null;
        const offset: usize = @intCast(address - self.executor.mem.base);
        if (offset > self.executor.mem.data.len) return null;
        return self.executor.mem.data[offset..];
    }

    pub fn allocStatic(self: *Runtime, size: anytype) ?u32 {
        const requested: u32 = @intCast(size);
        const aligned = std.mem.alignForward(u32, self.static_cursor, 4);
        const end = std.math.add(u32, aligned, requested) catch return null;
        if (end > import_target_start or self.guestSlice(aligned, requested) == null) return null;
        const target = self.guestSlice(aligned, requested) orelse return null;
        @memset(target, 0);
        self.static_cursor = end;
        return aligned;
    }

    pub fn allocateGuest(self: *Runtime, size: anytype) ?u32 {
        const requested: u32 = @intCast(size);
        const aligned = std.mem.alignForward(u32, self.heap_cursor, 16);
        const end = std.math.add(u32, aligned, @max(requested, 1)) catch return null;
        if (self.guestSlice(aligned, @max(requested, 1)) == null) return null;
        const target = self.guestSlice(aligned, @max(requested, 1)) orelse return null;
        @memset(target, 0);
        self.heap_cursor = end;
        return aligned;
    }

    pub fn allocateGuestTracked(self: *Runtime, size: anytype) ?u32 {
        const requested: u32 = @intCast(size);
        const address = self.allocateGuest(requested) orelse return null;
        self.guest_allocations.append(self.allocator, .{ .address = address, .size = requested }) catch return null;
        return address;
    }

    pub fn forgetGuestAllocation(self: *Runtime, address: u32) void {
        for (self.guest_allocations.items, 0..) |allocation, index| {
            if (allocation.address != address) continue;
            _ = self.guest_allocations.swapRemove(index);
            return;
        }
    }

    pub fn guestAllocationSize(self: *const Runtime, address: u32) ?u32 {
        for (self.guest_allocations.items) |allocation| {
            if (allocation.address == address) return allocation.size;
        }
        return null;
    }

    pub fn cString(self: *Runtime, address: u32) []const u8 {
        const remaining = self.guestRemainingSlice(address) orelse return "";
        return std.mem.sliceTo(remaining, 0);
    }

    pub fn guestStringAddress(self: *Runtime, value: []const u8) ?u32 {
        const size = std.math.add(usize, value.len, 1) catch return null;
        const address = self.allocStatic(size) orelse return null;
        if (!self.writeGuestCStringAt(address, value)) return null;
        return address;
    }

    pub fn writeGuestCStringAt(self: *Runtime, address: u32, value: []const u8) bool {
        const size = std.math.add(usize, value.len, 1) catch return false;
        const target = self.guestSlice(address, size) orelse return false;
        @memcpy(target[0..value.len], value);
        target[value.len] = 0;
        return true;
    }

    pub fn guestCStringPrefix(self: *Runtime, address: u32, maximum: usize) []const u8 {
        const remaining = self.guestRemainingSlice(address) orelse return "<unmapped>";
        const bounded = remaining[0..@min(remaining.len, maximum)];
        return bounded[0 .. std.mem.indexOfScalar(u8, bounded, 0) orelse bounded.len];
    }

    pub fn writeGuest32(self: *Runtime, address: u32, value: u32) ?void {
        const target = self.guestSlice(address, 4) orelse return null;
        std.mem.writeInt(u32, target[0..4], value, .little);
        return {};
    }

    pub fn instructionWindow(self: *Runtime, address: u32) []const u8 {
        if (address < self.executor.mem.base) return &.{};
        const offset: usize = @intCast(address - self.executor.mem.base);
        if (offset >= self.executor.mem.data.len) return &.{};
        const available = self.executor.mem.data.len - offset;
        return self.executor.mem.data[offset .. offset + @min(available, x86.raw_decoder.max_instruction_len)];
    }

    pub fn setError(self: *Runtime, value: []const u8) void {
        const length = @min(value.len, self.last_error.len - 1);
        @memcpy(self.last_error[0..length], value[0..length]);
        self.last_error[length] = 0;
        self.last_error_len = length;
    }

    pub fn setErrorFmt(self: *Runtime, comptime format: []const u8, values: anytype) void {
        const text = std.fmt.allocPrint(self.allocator, format, values) catch return;
        defer self.allocator.free(text);
        self.setError(text);
    }
};

pub fn hostCpuFrequencyHz() ?u32 {
    const selectors = [_][:0]const u8{ "hw.cpufrequency", "hw.cpufrequency_max" };
    for (selectors) |selector| {
        var bytes: [8]u8 = undefined;
        var length: usize = bytes.len;
        if (sysctlbyname(selector, @ptrCast(&bytes), &length, null, 0) != 0) continue;
        const value: u64 = switch (length) {
            4 => std.mem.readInt(u32, bytes[0..4], .little),
            8 => std.mem.readInt(u64, bytes[0..8], .little),
            else => continue,
        };
        if (value == 0 or value > std.math.maxInt(u32)) continue;
        return @intCast(value);
    }
    return null;
}

pub const CheckedStringOperation = enum { copy, copy_n, append, append_n };

pub fn checkedStringCopy(destination: []u8, source: []const u8, operation: CheckedStringOperation, requested: ?usize) error{ BufferTooSmall, DestinationNotTerminated, MissingCount }!void {
    switch (operation) {
        .copy => {
            const needed = source.len + 1;
            if (needed > destination.len) return error.BufferTooSmall;
            @memcpy(destination[0..source.len], source);
            destination[source.len] = 0;
        },
        .copy_n => {
            const count = requested orelse return error.MissingCount;
            if (count > destination.len) return error.BufferTooSmall;
            const copied = @min(count, source.len);
            @memcpy(destination[0..copied], source[0..copied]);
            if (count > copied) @memset(destination[copied..count], 0);
        },
        .append, .append_n => {
            const current = std.mem.indexOfScalar(u8, destination, 0) orelse return error.DestinationNotTerminated;
            const count = if (operation == .append_n) @min(requested orelse return error.MissingCount, source.len) else source.len;
            const needed = std.math.add(usize, current, count) catch return error.BufferTooSmall;
            const terminated_needed = std.math.add(usize, needed, 1) catch return error.BufferTooSmall;
            if (terminated_needed > destination.len) return error.BufferTooSmall;
            @memcpy(destination[current..needed], source[0..count]);
            destination[needed] = 0;
        },
    }
}

fn debugRegisters(regs: anytype) debug_trace.Registers {
    return .{
        .eax = regs.eax,
        .ebx = regs.ebx,
        .ecx = regs.ecx,
        .edx = regs.edx,
        .esi = regs.esi,
        .edi = regs.edi,
        .ebp = regs.ebp,
        .esp = regs.esp,
        .eflags = regs.flags.raw(),
        .exception = regs.pending_exception,
    };
}

fn imageContainsAddress(image: loader.Image, slide: u32, address: u32) bool {
    for (image.segments) |segment| {
        if (segment.vmsize == 0) continue;
        const start = std.math.add(u32, segment.vmaddr, slide) catch continue;
        const offset = address -% start;
        if (address >= start and offset < segment.vmsize) return true;
    }
    return false;
}

pub fn i386TraceEnabled() bool {
    const value_ptr = std.c.getenv("ROSETTE_MACHO_I386_TRACE") orelse return false;
    const value = std.mem.sliceTo(value_ptr, 0);
    return std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "true");
}

pub fn i386DyldTraceEnabled() bool {
    const value = std.c.getenv("ROSETTE_MACHO_I386_DYLD_TRACE") orelse return false;
    const text = std.mem.sliceTo(value, 0);
    return std.mem.eql(u8, text, "1") or std.ascii.eqlIgnoreCase(text, "true") or std.ascii.eqlIgnoreCase(text, "yes");
}

fn i386DiagnosticsEnabled() bool {
    const value_ptr = std.c.getenv("ROSETTE_MACHO_I386_DEBUG") orelse return false;
    const value = std.mem.sliceTo(value_ptr, 0);
    return std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "true");
}

fn instructionLimitFromEnvironment(fallback: u64) u64 {
    const raw = std.c.getenv("ROSETTE_MACHO_I386_MAX_STEPS") orelse return fallback;
    const value = std.mem.trim(u8, std.mem.sliceTo(raw, 0), " \t\r\n");
    if (std.ascii.eqlIgnoreCase(value, "unlimited")) return std.math.maxInt(u64);
    return std.fmt.parseUnsigned(u64, value, 10) catch fallback;
}

pub fn waitUntilGuestDeadline(deadline_seconds: u32, deadline_nanoseconds: u32) i32 {
    const signed_seconds: i32 = @bitCast(deadline_seconds);
    if (signed_seconds < 0) return 22; // EINVAL
    const deadline_us = @as(u64, deadline_seconds) * 1_000_000 + deadline_nanoseconds / 1_000;

    while (true) {
        var host_time = HostTimeval{ .seconds = 0, .microseconds = 0 };
        if (gettimeofday(&host_time, null) != 0 or host_time.seconds < 0 or host_time.microseconds < 0) return 22;
        const now_us = @as(u64, @intCast(host_time.seconds)) * 1_000_000 + @as(u64, @intCast(host_time.microseconds));
        if (now_us >= deadline_us) return 60; // ETIMEDOUT

        // Darwin usleep accepts less than one second. Recheck the absolute
        // deadline after each bounded wait so EINTR and clock granularity do
        // not turn a timed condition wait into a false successful wakeup.
        const remaining_us = deadline_us - now_us;
        const sleep_us: c_uint = @intCast(@min(remaining_us, 999_999));
        _ = usleep(sleep_us);
    }
}

fn importThunk(executor: *Executor) void {
    const runtime_pointer = executor.foreign_runtime_context orelse return;
    const runtime: *Runtime = @ptrCast(@alignCast(runtime_pointer));
    runtime.dispatchImport(executor.active_import_name);
}

pub fn allocateSdlGuestMemory(context: *anyopaque, size: u32, alignment: u32) ?u32 {
    const runtime: *Runtime = @ptrCast(@alignCast(context));
    _ = alignment;
    return runtime.allocateGuest(size);
}

fn readLibstdcxxArgument(context: *anyopaque, index: u32) u32 {
    const runtime: *Runtime = @ptrCast(@alignCast(context));
    return runtime.importArg(index);
}

fn allocateLibstdcxxGuest(context: *anyopaque, size: u32) ?u32 {
    const runtime: *Runtime = @ptrCast(@alignCast(context));
    return runtime.allocateGuestTracked(size);
}

fn forgetLibstdcxxGuest(context: *anyopaque, address: u32) void {
    const runtime: *Runtime = @ptrCast(@alignCast(context));
    runtime.forgetGuestAllocation(address);
}

pub fn allocateGuestCallbackStack(context: *anyopaque, size: u32) ?u32 {
    const runtime: *Runtime = @ptrCast(@alignCast(context));
    return runtime.allocateGuest(size);
}

pub fn isSdlGuestExecutable(context: *anyopaque, address: u32) bool {
    const runtime: *Runtime = @ptrCast(@alignCast(context));
    for (runtime.executor.code_text_segments[0..runtime.executor.code_text_count]) |segment| {
        if (segment.executable and segment.size != 0 and segment.containsAddress(address)) return true;
    }
    return false;
}

pub fn registerSdlGuestImport(context: *anyopaque, name: []const u8) ?u32 {
    const runtime: *Runtime = @ptrCast(@alignCast(context));
    return runtime.registerImport(name) catch null;
}

pub fn isPublicExport(symbol: loader.Symbol) bool {
    if (symbol.isUndefinedExternal() or symbol.kind & loader.n_ext == 0 or
        symbol.kind & loader.n_pext != 0)
    {
        return false;
    }
    const symbol_type = symbol.kind & loader.n_type;
    return symbol_type == 0x0E or symbol_type == 0x02;
}

fn findExport(image: loader.Image, slide: u32, name: []const u8) ?u32 {
    for (image.symbols) |symbol| {
        if (!isPublicExport(symbol)) continue;
        if (!std.mem.eql(u8, symbol.name, name)) continue;
        return std.math.add(u32, symbol.value, slide) catch null;
    }
    return null;
}

fn findDefinedSymbol(image: loader.Image, slide: u32, name: []const u8) ?u32 {
    for (image.symbols) |symbol| {
        if (symbol.isUndefinedExternal() or symbol.kind & loader.n_stab != 0) continue;
        if (!std.mem.eql(u8, symbol.name, name)) continue;
        const symbol_type = symbol.kind & loader.n_type;
        if (symbol_type != 0x0E and symbol_type != 0x02) continue;
        return if (symbol_type == 0x02)
            symbol.value
        else
            std.math.add(u32, symbol.value, slide) catch null;
    }
    return null;
}

fn sameDylibIdentity(requested: []const u8, loaded_path: []const u8, loaded_id: ?[]const u8) bool {
    if (loaded_id) |id| if (std.mem.eql(u8, requested, id)) return true;
    const requested_name = std.fs.path.basename(requested);
    if (std.mem.eql(u8, requested_name, std.fs.path.basename(loaded_path))) return true;
    if (loaded_id) |id| return std.mem.eql(u8, requested_name, std.fs.path.basename(id));
    return false;
}

pub fn isDylibDependencyOf(modules: []const DylibModule, root_index: usize, candidate_index: usize) bool {
    if (root_index >= modules.len or candidate_index >= modules.len or root_index == candidate_index) return false;
    var current = candidate_index;
    var remaining = modules.len;
    while (remaining != 0) : (remaining -= 1) {
        const owner_index = modules[current].owner_index orelse return false;
        if (owner_index == root_index) return true;
        // Dependencies are appended after their owner is registered. This
        // also makes malformed/cyclic owner metadata fail closed.
        if (owner_index >= current) return false;
        current = owner_index;
    }
    return false;
}

pub fn findCallableSymbol(symbols: []const loader.Symbol, slide: u32, name: []const u8) ?u32 {
    for (symbols) |symbol| {
        if (symbol.isUndefinedExternal() or
            (symbol.kind & loader.n_ext == 0 and symbol.kind & loader.n_pext == 0)) continue;
        if (symbol.kind & loader.n_type != 0x0E or symbol.section == 0) continue;
        if (!std.mem.eql(u8, symbol.name, name)) continue;
        return std.math.add(u32, symbol.value, slide) catch null;
    }
    return null;
}

fn exportedSymbolCount(image: loader.Image) usize {
    var count: usize = 0;
    for (image.symbols) |symbol| if (isPublicExport(symbol)) {
        count += 1;
    };
    return count;
}

test "Mach-O private externals do not satisfy cross-image imports" {
    const public_function = loader.Symbol{
        .name = @constCast("_operator_new"[0..]),
        .kind = loader.n_ext | 0x0E,
        .section = 1,
        .description = 0,
        .value = 0x1000,
    };
    const private_function = loader.Symbol{
        .name = @constCast("_operator_new"[0..]),
        .kind = loader.n_ext | loader.n_pext | 0x0E,
        .section = 1,
        .description = 0,
        .value = 0x2000,
    };
    try std.testing.expect(isPublicExport(public_function));
    try std.testing.expect(!isPublicExport(private_function));
    try std.testing.expect(!isPublicExport(.{
        .name = @constCast("_operator_new"[0..]),
        .kind = loader.n_ext | loader.n_undef,
        .section = 0,
        .description = 0,
        .value = 0,
    }));
}

test "handle-based dlsym dependency search excludes unrelated dylibs" {
    const modules = [_]DylibModule{
        .{ .path = &.{}, .bytes = &.{}, .image = undefined, .slide = 0, .handle = 1 },
        .{ .path = &.{}, .bytes = &.{}, .image = undefined, .slide = 0, .handle = 2, .owner_index = 0 },
        .{ .path = &.{}, .bytes = &.{}, .image = undefined, .slide = 0, .handle = 3, .owner_index = 1 },
        .{ .path = &.{}, .bytes = &.{}, .image = undefined, .slide = 0, .handle = 4, .owner_index = null },
    };
    try std.testing.expect(isDylibDependencyOf(&modules, 0, 1));
    try std.testing.expect(isDylibDependencyOf(&modules, 0, 2));
    try std.testing.expect(!isDylibDependencyOf(&modules, 0, 3));
    try std.testing.expect(!isDylibDependencyOf(&modules, 0, 0));
}

test "private defined guest functions remain callable for runtime-owned ABI setup" {
    const private_setter = loader.Symbol{
        .name = @constCast("__Z14vgui_setMallocPFPvmE"[0..]),
        .kind = loader.n_pext | 0x0E,
        .section = 1,
        .description = 0,
        .value = 0x1B4C0,
    };
    const undefined_setter = loader.Symbol{
        .name = @constCast("__Z14vgui_setMallocPFPvmE"[0..]),
        .kind = loader.n_ext | loader.n_undef,
        .section = 0,
        .description = 0,
        .value = 0,
    };

    try std.testing.expectEqual(
        @as(?u32, 0x033C_B4C0),
        findCallableSymbol(&.{private_setter}, 0x033B_0000, "__Z14vgui_setMallocPFPvmE"),
    );
    try std.testing.expectEqual(
        @as(?u32, null),
        findCallableSymbol(&.{undefined_setter}, 0x033B_0000, "__Z14vgui_setMallocPFPvmE"),
    );
}

fn addressInExecutableSegments(segments: []const loader.Segment, slide: u32, address: u32) !bool {
    for (segments) |segment| {
        if (segment.initprot & 4 == 0 or segment.vmsize == 0) continue;
        const start = try std.math.add(u32, segment.vmaddr, slide);
        const end = try std.math.add(u32, start, segment.vmsize);
        if (address >= start and address < end) return true;
    }
    return false;
}

/// Old i386 Mach-O images can have initializer entries without dyld rebase
/// opcodes. In that format the pointer remains image-relative in the mapped
/// section, while newer images already contain the slid pointer. Preserve
/// already-rebased values and slide only values that resolve inside this
/// image's un-slid executable segments.
pub fn resolveInitializerTarget(segments: []const loader.Segment, slide: u32, target: u32) !?u32 {
    if (try addressInExecutableSegments(segments, slide, target)) return target;
    if (slide != 0 and try addressInExecutableSegments(segments, 0, target)) {
        return try std.math.add(u32, target, slide);
    }
    return null;
}

fn isSystemDylib(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "/usr/lib/") or
        std.mem.startsWith(u8, path, "/System/Library/") or
        std.mem.startsWith(u8, path, "/Library/Apple/System/Library/");
}

fn systemDylibHandle(path: []const u8) u32 {
    const hash = std.hash.Wyhash.hash(0, path);
    return 0xF000_0000 | (@as(u32, @truncate(hash)) & 0x0FFF_FFFF);
}

fn appendUniquePath(allocator: std.mem.Allocator, paths: *std.ArrayList([]u8), owned_path: []u8) !void {
    for (paths.items) |existing| {
        if (std.mem.eql(u8, existing, owned_path)) {
            allocator.free(owned_path);
            return;
        }
    }
    errdefer allocator.free(owned_path);
    try paths.append(allocator, owned_path);
}

pub fn appendLibrarySearchPathCandidates(
    allocator: std.mem.Allocator,
    paths: *std.ArrayList([]u8),
    search_path: []const u8,
    suffix: []const u8,
) !void {
    var components = std.mem.splitScalar(u8, search_path, ':');
    while (components.next()) |directory| {
        // Empty DYLD_LIBRARY_PATH components mean the process working
        // directory to dyld. Rosette does not inherit a guest cwd here, so
        // omit them instead of silently searching the host runner's cwd.
        if (directory.len == 0) continue;
        const candidate = try std.fs.path.resolve(allocator, &.{ directory, suffix });
        try appendUniquePath(allocator, paths, candidate);
    }
}

fn findApplicationRoot(allocator: std.mem.Allocator, executable_path: []const u8, executable_directory: []const u8) ![]u8 {
    var cursor = std.fs.path.dirname(executable_path) orelse executable_directory;
    while (cursor.len != 0) {
        if (std.mem.endsWith(u8, std.fs.path.basename(cursor), ".app")) {
            return allocator.dupe(u8, cursor);
        }
        const parent = std.fs.path.dirname(cursor) orelse break;
        if (std.mem.eql(u8, parent, cursor)) break;
        cursor = parent;
    }
    return allocator.dupe(u8, executable_directory);
}

pub fn isWithinDirectory(directory: []const u8, path: []const u8) bool {
    if (std.mem.eql(u8, directory, path)) return true;
    if (!std.mem.startsWith(u8, path, directory)) return false;
    if (directory.len == 0) return false;
    if (directory[directory.len - 1] == std.fs.path.sep) return true;
    return path.len > directory.len and path[directory.len] == std.fs.path.sep;
}

fn parseGoldSrcMacGameLibrary(manifest: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, manifest, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '/' or line[0] == '#') continue;

        var key_end: usize = 0;
        while (key_end < line.len and !std.ascii.isWhitespace(line[key_end])) : (key_end += 1) {}
        if (key_end == 0 or !std.ascii.eqlIgnoreCase(line[0..key_end], "gamedll_osx")) continue;

        const value_start = std.mem.indexOfNone(u8, line[key_end..], " \t\r") orelse return null;
        const value = line[key_end + value_start ..];
        if (value.len == 0) return null;
        if (value[0] == '"') {
            const close_quote = std.mem.indexOfScalar(u8, value[1..], '"') orelse return null;
            return value[1 .. close_quote + 1];
        }

        const value_end = std.mem.indexOfAny(u8, value, " \t\r") orelse value.len;
        if (value_end == 0) return null;
        return value[0..value_end];
    }
    return null;
}

fn readUleb(bytes: []const u8, cursor: *usize) !u32 {
    var result: u32 = 0;
    var shift: u8 = 0;
    while (cursor.* < bytes.len) {
        const byte = bytes[cursor.*];
        cursor.* += 1;
        const payload: u32 = byte & 0x7F;
        if (shift >= 32 or (shift == 28 and payload > 0x0F)) return error.Uleb128Overflow;
        result |= payload << @intCast(shift);
        if (byte & 0x80 == 0) return result;
        shift += 7;
    }
    return error.TruncatedUleb128;
}

pub fn canonicalImportName(name: []const u8) []const u8 {
    var canonical = name;
    while (canonical.len != 0 and canonical[0] == '_') canonical = canonical[1..];
    if (std.mem.indexOfScalar(u8, canonical, '$')) |suffix| canonical = canonical[0..suffix];
    return canonical;
}

pub fn steamInterfaceKind(version: []const u8) ?SteamInterfaceKind {
    if (std.mem.startsWith(u8, version, "SteamClient")) return .client;
    if (std.mem.startsWith(u8, version, "SteamUser")) return .user;
    if (std.mem.startsWith(u8, version, "SteamGameServer")) return .game_server;
    if (std.mem.startsWith(u8, version, "SteamFriends") or std.mem.startsWith(u8, version, "STEAMFRIENDS_INTERFACE_VERSION")) return .friends;
    if (std.mem.startsWith(u8, version, "SteamUtils")) return .utils;
    if (std.mem.startsWith(u8, version, "SteamApps") or std.mem.startsWith(u8, version, "STEAMAPPS_INTERFACE_VERSION")) return .apps;
    if (version.len != 0) return .unknown;
    return null;
}

pub fn direntLessThan(_: void, lhs: std.c.dirent, rhs: std.c.dirent) bool {
    const lhs_name = std.mem.sliceTo(&lhs.name, 0);
    const rhs_name = std.mem.sliceTo(&rhs.name, 0);
    return std.mem.lessThan(u8, lhs_name, rhs_name);
}

pub fn isAllocationImport(name: []const u8) bool {
    return std.mem.eql(u8, name, "malloc") or
        std.mem.eql(u8, name, "operator new[]") or
        std.mem.eql(u8, name, "Znwm") or // operator new(unsigned long)
        std.mem.eql(u8, name, "Znam") or // operator new[](unsigned long)
        std.mem.eql(u8, name, "Znwj") or // operator new(unsigned int)
        std.mem.eql(u8, name, "Znaj"); // operator new[](unsigned int)
}

/// This Mach-O i386 executor currently runs one guest thread at a time. The
/// low guard byte therefore provides the ABI's initialized state plus a
/// temporary in-progress marker while a function-local static is constructed.
pub fn acquireCxaGuard(guard: []u8) bool {
    if (guard.len == 0 or guard[0] != 0) return false;
    guard[0] = 0xFF;
    return true;
}

pub fn releaseCxaGuard(guard: []u8) void {
    if (guard.len != 0) guard[0] = 1;
}

pub fn abortCxaGuard(guard: []u8) void {
    if (guard.len != 0) guard[0] = 0;
}

pub fn compareStrings(lhs: []const u8, rhs: []const u8, ignore_case: bool) u32 {
    const count = @min(lhs.len, rhs.len);
    for (lhs[0..count], rhs[0..count]) |left, right| {
        const a = if (ignore_case) std.ascii.toLower(left) else left;
        const b = if (ignore_case) std.ascii.toLower(right) else right;
        if (a != b) return if (a < b) std.math.maxInt(u32) else 1;
    }
    if (lhs.len == rhs.len) return 0;
    return if (lhs.len < rhs.len) std.math.maxInt(u32) else 1;
}

pub fn isGuestEnvironmentKey(key: []const u8) bool {
    const allowed = [_][]const u8{
        "HOME",
        "TMPDIR",
        "PATH",
        "LANG",
        "LC_ALL",
        "SteamAppId",
        "SteamGameId",
        "STEAM_COMPAT_CLIENT_INSTALL_PATH",
        "STEAM_COMPAT_DATA_PATH",
        "SDL_VIDEODRIVER",
        "SDL_AUDIODRIVER",
    };
    for (allowed) |candidate| {
        if (std.mem.eql(u8, key, candidate)) return true;
    }
    return false;
}

pub fn parseInt(text: []const u8) u32 {
    const trimmed = std.mem.trimStart(u8, text, " \t\r\n");
    const parsed = std.fmt.parseInt(i32, trimmed, 10) catch return 0;
    return @bitCast(parsed);
}

const Strtol32Result = struct {
    value: i32,
    end_offset: usize,
    had_digits: bool,
    overflow: bool,
};

pub fn parseStrtol32(text: []const u8, requested_base: i32) Strtol32Result {
    if (requested_base != 0 and (requested_base < 2 or requested_base > 36)) {
        return .{ .value = 0, .end_offset = 0, .had_digits = false, .overflow = false };
    }

    var index: usize = 0;
    while (index < text.len and isStrtolWhitespace(text[index])) : (index += 1) {}

    var negative = false;
    if (index < text.len and (text[index] == '+' or text[index] == '-')) {
        negative = text[index] == '-';
        index += 1;
    }

    var base: u8 = @intCast(if (requested_base == 0) 10 else requested_base);
    if (requested_base == 0) {
        if (index + 2 < text.len and text[index] == '0' and (text[index + 1] == 'x' or text[index + 1] == 'X') and digitValue(text[index + 2]) < 16) {
            base = 16;
            index += 2;
        } else if (index < text.len and text[index] == '0') {
            base = 8;
        }
    } else if (requested_base == 16 and
        index + 2 < text.len and
        text[index] == '0' and
        (text[index + 1] == 'x' or text[index + 1] == 'X') and
        digitValue(text[index + 2]) < 16)
    {
        index += 2;
    }

    const digits_start = index;
    const limit: u64 = if (negative) 0x8000_0000 else 0x7FFF_FFFF;
    var magnitude: u64 = 0;
    var overflow = false;
    while (index < text.len) : (index += 1) {
        const digit = digitValue(text[index]);
        if (digit >= base) break;
        if (magnitude > (limit -| digit) / base) {
            overflow = true;
        } else if (!overflow) {
            magnitude = magnitude * base + digit;
        }
    }

    const had_digits = index != digits_start;
    if (!had_digits) return .{ .value = 0, .end_offset = index, .had_digits = false, .overflow = false };
    const overflow_value: i64 = if (negative) std.math.minInt(i32) else std.math.maxInt(i32);
    const value: i64 = if (overflow) overflow_value else if (negative) -@as(i64, @intCast(magnitude)) else @as(i64, @intCast(magnitude));
    return .{ .value = @intCast(value), .end_offset = index, .had_digits = true, .overflow = overflow };
}

fn hostKernelReleaseMajor() u32 {
    var release: [64]u8 = undefined;
    var length = release.len;
    if (sysctlbyname("kern.osrelease", @ptrCast(&release), &length, null, 0) != 0 or length == 0 or length > release.len) return 0;
    var end: usize = 0;
    while (end < length and std.ascii.isDigit(release[end])) : (end += 1) {}
    if (end == 0) return 0;
    return std.fmt.parseInt(u32, release[0..end], 10) catch 0;
}

fn isStrtolWhitespace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r' or byte == 0x0B or byte == 0x0C;
}

fn digitValue(byte: u8) u8 {
    if (byte >= '0' and byte <= '9') return byte - '0';
    if (byte >= 'a' and byte <= 'z') return byte - 'a' + 10;
    if (byte >= 'A' and byte <= 'Z') return byte - 'A' + 10;
    return std.math.maxInt(u8);
}

test {
    _ = @import("runtime_tests.zig");
}
