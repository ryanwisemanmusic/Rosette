//! i386 Mach-O import and compatibility methods factored from Runtime.
const parent = @import("runtime.zig");
const Runtime = parent.Runtime;
const std = parent.std;
const loader = parent.loader;
const sdl_adapter = parent.sdl_adapter;
const posix_stdio = parent.posix_stdio;
const guest_callbacks = parent.guest_callbacks;
const libc_format = parent.libc_format;
const libc_scan = parent.libc_scan;
const steam_client_host = parent.steam_client_host;
const libstdcxx_abi = parent.libstdcxx_abi;
const execution_engine = parent.execution_engine;
const maximum_initializer_steps = parent.maximum_initializer_steps;
const pthread_key_count = parent.pthread_key_count;
const pthread_once_signature = parent.pthread_once_signature;
const pthread_once_control_size = parent.pthread_once_control_size;
const pthread_once_state_offset = parent.pthread_once_state_offset;
const pthread_once_state_uninitialized = parent.pthread_once_state_uninitialized;
const pthread_once_state_running = parent.pthread_once_state_running;
const pthread_once_state_complete = parent.pthread_once_state_complete;
const SteamInterfaceKind = parent.SteamInterfaceKind;
const PthreadMutexType = parent.PthreadMutexType;
const PthreadMutexEntry = parent.PthreadMutexEntry;
const HostTimeval = parent.HostTimeval;
const clock_uptime_raw = parent.clock_uptime_raw;
const run = parent.run;
const hostCpuFrequencyHz = parent.hostCpuFrequencyHz;
const gettimeofday = parent.gettimeofday;
const usleep = parent.usleep;
const kill = parent.kill;
const clock_gettime_nsec_np = parent.clock_gettime_nsec_np;
const srand = parent.srand;
const sysctlbyname = parent.sysctlbyname;
const OSMemoryBarrier = parent.OSMemoryBarrier;
const rosette_macho_native_application_ensure = parent.rosette_macho_native_application_ensure;
const CheckedStringOperation = parent.CheckedStringOperation;
const checkedStringCopy = parent.checkedStringCopy;
const i386TraceEnabled = parent.i386TraceEnabled;
const i386DyldTraceEnabled = parent.i386DyldTraceEnabled;
const waitUntilGuestDeadline = parent.waitUntilGuestDeadline;
const allocateSdlGuestMemory = parent.allocateSdlGuestMemory;
const allocateGuestCallbackStack = parent.allocateGuestCallbackStack;
const isSdlGuestExecutable = parent.isSdlGuestExecutable;
const registerSdlGuestImport = parent.registerSdlGuestImport;
const isWithinDirectory = parent.isWithinDirectory;
const canonicalImportName = parent.canonicalImportName;
const steamInterfaceKind = parent.steamInterfaceKind;
const direntLessThan = parent.direntLessThan;
const isAllocationImport = parent.isAllocationImport;
const acquireCxaGuard = parent.acquireCxaGuard;
const releaseCxaGuard = parent.releaseCxaGuard;
const abortCxaGuard = parent.abortCxaGuard;
const compareStrings = parent.compareStrings;
const isGuestEnvironmentKey = parent.isGuestEnvironmentKey;
const parseInt = parent.parseInt;
const parseStrtol32 = parent.parseStrtol32;
const _shared = .{ std, loader, sdl_adapter, posix_stdio, guest_callbacks, libc_format, libc_scan, steam_client_host, libstdcxx_abi, execution_engine, maximum_initializer_steps, pthread_key_count, pthread_once_signature, pthread_once_control_size, pthread_once_state_offset, pthread_once_state_uninitialized, pthread_once_state_running, pthread_once_state_complete, SteamInterfaceKind, PthreadMutexType, PthreadMutexEntry, HostTimeval, clock_uptime_raw, run, hostCpuFrequencyHz, CheckedStringOperation, checkedStringCopy, i386TraceEnabled, i386DyldTraceEnabled, waitUntilGuestDeadline, allocateSdlGuestMemory, allocateGuestCallbackStack, isSdlGuestExecutable, registerSdlGuestImport, isWithinDirectory, canonicalImportName, steamInterfaceKind, direntLessThan, isAllocationImport, acquireCxaGuard, releaseCxaGuard, abortCxaGuard, compareStrings, isGuestEnvironmentKey, parseInt, parseStrtol32 };

pub fn installedSteamClientPathForRequest(self: *Runtime, request: []const u8) ?[]u8 {
    const home_ptr = std.c.getenv("HOME") orelse return null;
    const home = std.mem.sliceTo(home_ptr, 0);
    const expected = std.fs.path.resolve(self.allocator, &.{
        home,
        "Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steamclient.dylib",
    }) catch return null;

    // Steam's macOS steam_api library can pass the Steam runtime directory
    // to dlopen and rely on the platform loader to resolve its client
    // library. Accept only this exact per-user Steam directory and route it
    // through the same native Steam bridge as an explicit steamclient path.
    if (std.mem.eql(u8, request, expected)) return expected;
    const normalized_request = std.fs.path.resolve(self.allocator, &.{request}) catch {
        self.allocator.free(expected);
        return null;
    };
    defer self.allocator.free(normalized_request);
    const expected_directory = std.fs.path.dirname(expected) orelse {
        self.allocator.free(expected);
        return null;
    };
    if (std.mem.eql(u8, normalized_request, expected_directory)) return expected;
    self.allocator.free(expected);
    return null;
}

pub fn registerSteamProxy(self: *Runtime, native_interface: *anyopaque, kind: SteamInterfaceKind) ?u32 {
    for (self.steam_proxies.items) |proxy| {
        if (proxy.native_interface == native_interface and proxy.kind == kind) return proxy.guest_address;
    }

    const proxy_index: u32 = @intCast(self.steam_proxies.items.len);
    const slot_count: u32 = 64;
    const table = self.allocStatic(slot_count * 4) orelse return null;
    const object = self.allocStatic(4) orelse return null;
    for (0..slot_count) |slot| {
        const name = std.fmt.allocPrint(self.allocator, "rosette_steam_proxy_{d}_{d}", .{ proxy_index, slot }) catch return null;
        self.steam_import_names.append(self.allocator, name) catch {
            self.allocator.free(name);
            return null;
        };
        const target = self.registerImport(name) catch return null;
        self.writeGuest32(table + @as(u32, @intCast(slot * 4)), target) orelse return null;
    }
    self.writeGuest32(object, table) orelse return null;
    self.steam_proxies.append(self.allocator, .{
        .guest_address = object,
        .native_interface = native_interface,
        .kind = kind,
    }) catch return null;
    return object;
}

pub fn hostSteamInterface(self: *Runtime, version_address: u32) ?u32 {
    const requested = self.cString(version_address);
    if (requested.len == 0 or requested.len > 128) return null;
    const version = self.allocator.dupeZ(u8, requested) catch return null;
    defer self.allocator.free(version);

    var status: c_int = -1;
    const native_interface = self.steam_host.createInterface(version, &status) orelse {
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_STEAM_BRIDGE interface={s} status={d} result=null\n", .{ requested, status });
        return null;
    };
    const kind = steamInterfaceKind(requested) orelse {
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_STEAM_BRIDGE interface={s} status={d} result=unrecognized\n", .{ requested, status });
        return null;
    };
    const guest = self.registerSteamProxy(native_interface, kind) orelse return null;
    if (self.diagnostics.enabled) std.debug.print("MACHO_I386_STEAM_BRIDGE interface={s} kind={s} status={d} guest=0x{X:0>8}\n", .{ requested, @tagName(kind), status, guest });
    return guest;
}

pub fn dispatchSteamImport(self: *Runtime, name: []const u8) bool {
    if (std.mem.eql(u8, name, "rosette_steam_create_interface")) {
        self.executor.regs.eax = self.hostSteamInterface(self.importArg(0)) orelse 0;
        return true;
    }
    if (!std.mem.startsWith(u8, name, "rosette_steam_proxy_")) return false;
    const suffix = name["rosette_steam_proxy_".len..];
    const separator = std.mem.indexOfScalar(u8, suffix, '_') orelse return false;
    const proxy_index = std.fmt.parseInt(usize, suffix[0..separator], 10) catch return false;
    const slot = std.fmt.parseInt(usize, suffix[separator + 1 ..], 10) catch return false;
    if (proxy_index >= self.steam_proxies.items.len) return false;
    const proxy = self.steam_proxies.items[proxy_index];
    self.executor.regs.eax = 0;
    const trace_proxy_call = self.diagnostics.enabled and proxy.kind == .client and slot <= 4;
    if (trace_proxy_call) {
        std.debug.print(
            "MACHO_I386_STEAM_BRIDGE call kind=client slot={d} object=0x{X:0>8} esp=0x{X:0>8} ecx=0x{X:0>8} stack={X:0>8},{X:0>8},{X:0>8},{X:0>8}\n",
            .{
                slot,
                proxy.guest_address,
                self.executor.regs.esp,
                self.executor.regs.ecx,
                self.importArg(0),
                self.importArg(1),
                self.importArg(2),
                self.importArg(3),
            },
        );
    }
    switch (proxy.kind) {
        .client => self.dispatchSteamClient(proxy.native_interface, slot),
        .user => self.dispatchSteamUser(proxy.native_interface, slot),
        .friends => self.dispatchSteamFriends(proxy.native_interface, slot),
        .utils => self.dispatchSteamUtils(proxy.native_interface, slot),
        .apps => self.dispatchSteamApps(proxy.native_interface, slot),
        .unknown => self.logUnsupportedSteamMethod(proxy.kind, slot),
        .game_server => self.logUnsupportedSteamMethod(proxy.kind, slot),
    }
    if (trace_proxy_call) {
        std.debug.print(
            "MACHO_I386_STEAM_BRIDGE return kind=client slot={d} eax=0x{X:0>8} edx=0x{X:0>8}\n",
            .{ slot, self.executor.regs.eax, self.executor.regs.edx },
        );
    }
    return true;
}

pub fn dispatchSteamClient(self: *Runtime, interface: *anyopaque, slot: usize) void {
    switch (slot) {
        0 => self.executor.regs.eax = steam_client_host.Bridge.callU32_0(interface, 0),
        1 => self.executor.regs.eax = @intFromBool(steam_client_host.Bridge.callBool1(interface, 1, self.importArg(1))),
        2 => {
            self.steam_global_client = interface;
            self.steam_global_pipe = self.importArg(1);
            self.steam_global_user = steam_client_host.Bridge.callU32_1(interface, 2, self.steam_global_pipe);
            self.executor.regs.eax = self.steam_global_user;
            if (self.diagnostics.enabled) std.debug.print("MACHO_I386_STEAM_BRIDGE global-user user={d} pipe={d}\n", .{ self.steam_global_user, self.steam_global_pipe });
        },
        3 => {
            const pipe_address = self.importArg(1);
            var pipe: u32 = 0;
            const user = steam_client_host.Bridge.createLocalUser(interface, &pipe, self.importArg(2));
            self.executor.regs.eax = user;
            if (pipe_address != 0) _ = self.writeGuest32(pipe_address, pipe);
        },
        4 => steam_client_host.Bridge.callVoid2(interface, 4, self.importArg(1), self.importArg(2)),
        5, 6, 8, 10, 11, 12, 13, 14, 15, 16, 17, 18, 23, 24, 25, 26, 27 => self.dispatchSteamClientGetInterface(interface, slot, slot != 9),
        9 => self.dispatchSteamClientGetInterface(interface, slot, false),
        19 => steam_client_host.Bridge.callVoid0(interface, 19),
        20 => self.executor.regs.eax = steam_client_host.Bridge.callU32_0(interface, 20),
        22 => self.executor.regs.eax = @intFromBool(steam_client_host.Bridge.callBool0(interface, 22)),
        else => self.logUnsupportedSteamMethod(.client, slot),
    }
}

pub fn dispatchSteamClientGetInterface(self: *Runtime, interface: *anyopaque, slot: usize, has_user: bool) void {
    const version_address = self.importArg(if (has_user) 3 else 2);
    const version_text = self.cString(version_address);
    if (version_text.len == 0 or version_text.len > 128) return;
    const version = self.allocator.dupeZ(u8, version_text) catch return;
    defer self.allocator.free(version);
    const native = if (has_user)
        steam_client_host.Bridge.getInterface3(interface, slot, self.importArg(1), self.importArg(2), version)
    else
        steam_client_host.Bridge.getInterface2(interface, slot, self.importArg(1), version);
    const kind = steamInterfaceKind(version_text) orelse .unknown;
    if (native) |native_interface| {
        self.executor.regs.eax = self.registerSteamProxy(native_interface, kind) orelse 0;
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_STEAM_BRIDGE get-interface kind={s} version={s} guest=0x{X:0>8}\n", .{ @tagName(kind), version_text, self.executor.regs.eax });
    } else if (self.diagnostics.enabled) {
        std.debug.print("MACHO_I386_STEAM_BRIDGE get-interface kind={s} version={s} result=null\n", .{ @tagName(kind), version_text });
    }
}

pub fn dispatchSteamUser(self: *Runtime, interface: *anyopaque, slot: usize) void {
    switch (slot) {
        0 => self.executor.regs.eax = steam_client_host.Bridge.callU32_0(interface, 0),
        1 => self.executor.regs.eax = @intFromBool(steam_client_host.Bridge.callBool0(interface, 1)),
        2 => {
            const steam_id = steam_client_host.Bridge.callU64_0(interface, 2);
            self.executor.regs.eax = @truncate(steam_id);
            self.executor.regs.edx = @truncate(steam_id >> 32);
        },
        else => self.logUnsupportedSteamMethod(.user, slot),
    }
}

pub fn dispatchSteamFriends(self: *Runtime, interface: *anyopaque, slot: usize) void {
    switch (slot) {
        0 => {
            const name = steam_client_host.Bridge.callCString0(interface, 0) orelse return;
            self.executor.regs.eax = self.guestStringAddress(std.mem.span(name)) orelse 0;
        },
        2 => self.executor.regs.eax = steam_client_host.Bridge.callU32_0(interface, 2),
        3 => self.executor.regs.eax = steam_client_host.Bridge.callU32_1(interface, 3, self.importArg(1)),
        else => self.logUnsupportedSteamMethod(.friends, slot),
    }
}

pub fn dispatchSteamUtils(self: *Runtime, interface: *anyopaque, slot: usize) void {
    switch (slot) {
        2, 9 => self.executor.regs.eax = steam_client_host.Bridge.callU32_0(interface, slot),
        17 => self.executor.regs.eax = @intFromBool(steam_client_host.Bridge.callBool0(interface, 17)),
        23 => {
            const text = steam_client_host.Bridge.callCString0(interface, 23) orelse return;
            const copied = std.mem.span(text);
            self.executor.regs.eax = self.guestStringAddress(copied) orelse 0;
        },
        else => self.logUnsupportedSteamMethod(.utils, slot),
    }
}

pub fn dispatchSteamApps(self: *Runtime, interface: *anyopaque, slot: usize) void {
    switch (slot) {
        0 => self.executor.regs.eax = @intFromBool(steam_client_host.Bridge.callBool0(interface, 0)),
        4 => {
            const text = steam_client_host.Bridge.callCString0(interface, 4) orelse return;
            self.executor.regs.eax = self.guestStringAddress(std.mem.span(text)) orelse 0;
        },
        6 => self.executor.regs.eax = @intFromBool(steam_client_host.Bridge.callBool1(interface, 6, self.importArg(1))),
        else => self.logUnsupportedSteamMethod(.apps, slot),
    }
}

pub fn dispatchLegacySteamAccessor(self: *Runtime, kind: SteamInterfaceKind) void {
    const client = self.steam_global_client orelse {
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_STEAM_BRIDGE accessor={s} result=no-global-client\n", .{@tagName(kind)});
        self.executor.regs.eax = 0;
        return;
    };
    if (self.steam_global_user == 0 or self.steam_global_pipe == 0) {
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_STEAM_BRIDGE accessor={s} result=no-global-user\n", .{@tagName(kind)});
        self.executor.regs.eax = 0;
        return;
    }
    const version_text: []const u8 = switch (kind) {
        .apps => "STEAMAPPS_INTERFACE_VERSION008",
        .user => "SteamUser021",
        else => {
            self.executor.regs.eax = 0;
            return;
        },
    };
    const version = self.allocator.dupeZ(u8, version_text) catch {
        self.executor.regs.eax = 0;
        return;
    };
    defer self.allocator.free(version);
    const slot: usize = if (kind == .apps) 15 else 5;
    const native = steam_client_host.Bridge.getInterface3(client, slot, self.steam_global_user, self.steam_global_pipe, version) orelse {
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_STEAM_BRIDGE accessor={s} version={s} result=native-null\n", .{ @tagName(kind), version_text });
        self.executor.regs.eax = 0;
        return;
    };
    self.executor.regs.eax = self.registerSteamProxy(native, kind) orelse 0;
    if (self.diagnostics.enabled) std.debug.print("MACHO_I386_STEAM_BRIDGE accessor={s} version={s} guest=0x{X:0>8}\n", .{ @tagName(kind), version_text, self.executor.regs.eax });
}

pub fn logUnsupportedSteamMethod(self: *Runtime, kind: SteamInterfaceKind, slot: usize) void {
    if (self.diagnostics.enabled) std.debug.print("MACHO_I386_STEAM_BRIDGE method=unimplemented kind={s} slot={d}\n", .{ @tagName(kind), slot });
}

pub fn dispatchImport(self: *Runtime, name: []const u8) void {
    const canonical = canonicalImportName(name);
    const import_esp = self.executor.regs.esp;
    self.diagnostics.recordImport(
        canonical,
        self.executor.mem.read32(import_esp),
        self.executor.regs.eip,
        import_esp,
        self.importArg(1),
        self.importArg(2),
    );
    if (self.dispatchMachImport(canonical)) return;
    if (self.dispatchSteamImport(canonical)) return;
    if (libstdcxx_abi.handlesImport(canonical)) {
        const result = libstdcxx_abi.dispatch(self.libstdcxxGuest(), canonical) orelse unreachable;
        self.executor.regs.eax = result.eax;
        self.libstdcxx_import_calls +|= 1;
        if (self.diagnostics.enabled and self.libstdcxx_import_calls <= 32) {
            const callsite = self.executor.mem.read32(import_esp);
            std.debug.print(
                "MACHO_I386_LIBSTDCXX name={s} outcome={s} callsite=0x{X:0>8} module={s} this=0x{X:0>8} arg1=0x{X:0>8} arg2=0x{X:0>8} eax=0x{X:0>8}\n",
                .{ canonical, result.outcome, callsite, self.moduleForAddress(callsite), self.importArg(0), self.importArg(1), self.importArg(2), result.eax },
            );
        }
        return;
    }
    if (sdl_adapter.shouldInterpose(canonical)) {
        const guest = sdl_adapter.Guest{
            .context = self,
            .memory_base = self.executor.mem.base,
            .memory = self.executor.mem.data,
            .stack_pointer = self.executor.regs.esp,
            .allocate = allocateSdlGuestMemory,
            .is_executable = isSdlGuestExecutable,
            .register_import = registerSdlGuestImport,
        };
        self.executor.regs.eax = self.sdl.dispatch(guest, canonical) orelse 0;
        return;
    }
    if (std.mem.startsWith(u8, canonical, "gl")) {
        const guest = sdl_adapter.Guest{
            .context = self,
            .memory_base = self.executor.mem.base,
            .memory = self.executor.mem.data,
            .stack_pointer = self.executor.regs.esp,
            .allocate = allocateSdlGuestMemory,
            .is_executable = isSdlGuestExecutable,
            .register_import = registerSdlGuestImport,
        };
        self.executor.regs.eax = self.sdl.dispatchGl(guest, canonical);
        return;
    }
    if (i386TraceEnabled() and
        (std.mem.eql(u8, canonical, "strncat") or std.mem.eql(u8, canonical, "strrchr") or std.mem.eql(u8, canonical, "strlen") or std.mem.eql(u8, canonical, "strcat")))
    {
        const first = self.importArg(0);
        const second = self.importArg(1);
        std.debug.print("MACHO_I386_IMPORT name={s} arg0=0x{X:0>8} arg1=0x{X:0>8} arg2=0x{X:0>8} s0='{s}' s1='{s}'\n", .{
            canonical,
            first,
            second,
            self.importArg(2),
            self.cString(first),
            self.cString(second),
        });
    }
    self.executor.regs.eax = 0;
    if (std.mem.eql(u8, canonical, "exit") or std.mem.eql(u8, canonical, "_exit")) {
        self.executor.terminate(self.importArg(0));
        return;
    }
    if (std.mem.eql(u8, canonical, "getopt")) {
        self.handleGetopt();
        return;
    }
    if (std.mem.eql(u8, canonical, "pthread_once")) {
        self.handlePthreadOnce();
        return;
    }
    if (std.mem.eql(u8, canonical, "pthread_key_create")) {
        self.handlePthreadKeyCreate();
        return;
    }
    if (std.mem.eql(u8, canonical, "pthread_setspecific")) {
        self.handlePthreadSetSpecific();
        return;
    }
    if (std.mem.eql(u8, canonical, "pthread_getspecific")) {
        self.handlePthreadGetSpecific();
        return;
    }
    if (std.mem.eql(u8, canonical, "pthread_key_delete")) {
        self.handlePthreadKeyDelete();
        return;
    }
    if (std.mem.eql(u8, canonical, "pthread_mutexattr_init")) {
        self.handlePthreadMutexAttrInit();
        return;
    }
    if (std.mem.eql(u8, canonical, "pthread_mutexattr_destroy")) {
        self.handlePthreadMutexAttrDestroy();
        return;
    }
    if (std.mem.eql(u8, canonical, "pthread_mutexattr_settype")) {
        self.handlePthreadMutexAttrSetType();
        return;
    }
    if (std.mem.eql(u8, canonical, "pthread_mutex_init")) {
        self.handlePthreadMutexInit();
        return;
    }
    if (std.mem.eql(u8, canonical, "pthread_mutex_destroy")) {
        self.handlePthreadMutexDestroy();
        return;
    }
    if (std.mem.eql(u8, canonical, "pthread_mutex_lock")) {
        self.handlePthreadMutexLock(false);
        return;
    }
    if (std.mem.eql(u8, canonical, "pthread_mutex_trylock")) {
        self.handlePthreadMutexLock(true);
        return;
    }
    if (std.mem.eql(u8, canonical, "pthread_mutex_unlock")) {
        self.handlePthreadMutexUnlock();
        return;
    }
    if (std.mem.eql(u8, canonical, "pthread_cond_timedwait")) {
        self.handlePthreadCondTimedWait();
        return;
    }
    if (std.mem.eql(u8, canonical, "OSMemoryBarrier")) {
        OSMemoryBarrier();
        return;
    }
    if (std.mem.eql(u8, canonical, "setenv")) return;
    if (std.mem.eql(u8, canonical, "sysctl")) {
        self.handleSysctl();
        return;
    }
    if (std.mem.eql(u8, canonical, "usleep")) {
        self.handleUsleep();
        return;
    }
    if (std.mem.eql(u8, canonical, "divdi3")) {
        self.handleDivdi3();
        return;
    }
    if (std.mem.eql(u8, canonical, "udivdi3")) {
        self.handleUnsignedDivision(false);
        return;
    }
    if (std.mem.eql(u8, canonical, "umoddi3")) {
        self.handleUnsignedDivision(true);
        return;
    }
    if (std.mem.eql(u8, canonical, "fixunsdfdi")) {
        self.handleFixunsdfdi();
        return;
    }
    if (std.mem.eql(u8, canonical, "getenv")) {
        self.handleGetenv();
        return;
    }
    if (std.mem.eql(u8, canonical, "gettimeofday")) {
        self.handleGettimeofday();
        return;
    }
    if (std.mem.eql(u8, canonical, "mach_absolute_time")) {
        // The guest receives a monotonic nanosecond counter. The paired
        // mach_timebase_info shim reports 1:1, preserving elapsed-time
        // calculations without exposing host pointers or clock state.
        const ticks = clock_gettime_nsec_np(clock_uptime_raw);
        self.executor.regs.eax = @truncate(ticks);
        self.executor.regs.edx = @truncate(ticks >> 32);
        return;
    }
    if (std.mem.eql(u8, canonical, "mach_timebase_info")) {
        const destination = self.importArg(0);
        const output = self.guestSlice(destination, 8) orelse {
            self.executor.regs.eax = 1; // KERN_INVALID_ADDRESS
            return;
        };
        std.mem.writeInt(u32, output[0..4], 1, .little);
        std.mem.writeInt(u32, output[4..8], 1, .little);
        self.executor.regs.eax = 0;
        return;
    }
    if (std.mem.eql(u8, canonical, "time")) {
        self.handleTime();
        return;
    }
    if (std.mem.eql(u8, canonical, "srand")) {
        srand(self.importArg(0));
        return;
    }
    if (std.mem.eql(u8, canonical, "kill")) {
        const pid: c_int = @bitCast(self.importArg(0));
        const signal: c_int = @bitCast(self.importArg(1));
        // Signal delivery could kill the Rosette host or another process.
        // Signal zero is a read-only existence/permission probe and is
        // sufficient for Steam's process-aliveness checks.
        self.executor.regs.eax = if (pid > 0 and signal == 0) @bitCast(kill(pid, 0)) else std.math.maxInt(u32);
        return;
    }
    if (std.mem.eql(u8, canonical, "setlocale")) {
        if (self.locale_c_address == 0) self.locale_c_address = self.allocStatic("C\x00".len) orelse return;
        if (!self.writeGuestCStringAt(self.locale_c_address, "C")) {
            self.executor.regs.eax = 0;
            return;
        }
        self.executor.regs.eax = self.locale_c_address;
        return;
    }
    if (std.mem.eql(u8, canonical, "getcwd")) {
        const buffer = self.importArg(0);
        const size = self.importArg(1);
        if (size <= self.executable_directory.len or !self.writeGuestCStringAt(buffer, self.executable_directory)) {
            self.executor.regs.eax = 0;
            return;
        }
        self.executor.regs.eax = buffer;
        return;
    }
    if (std.mem.eql(u8, canonical, "strlen")) {
        self.executor.regs.eax = @intCast(self.cString(self.importArg(0)).len);
        return;
    }
    if (std.mem.eql(u8, canonical, "tolower")) {
        self.executor.regs.eax = posix_stdio.toLower(self.importArg(0));
        return;
    }
    if (std.mem.eql(u8, canonical, "toupper")) {
        self.executor.regs.eax = posix_stdio.toUpper(self.importArg(0));
        return;
    }
    if (std.mem.eql(u8, canonical, "strcmp") or std.mem.eql(u8, canonical, "strcasecmp")) {
        self.executor.regs.eax = compareStrings(self.cString(self.importArg(0)), self.cString(self.importArg(1)), std.mem.eql(u8, canonical, "strcasecmp"));
        return;
    }
    if (std.mem.eql(u8, canonical, "strncasecmp")) {
        const lhs = self.cString(self.importArg(0));
        const rhs = self.cString(self.importArg(1));
        const limit: usize = @intCast(self.importArg(2));
        const compared_len = @min(limit, @min(lhs.len, rhs.len));
        const result = compareStrings(lhs[0..compared_len], rhs[0..compared_len], true);
        self.executor.regs.eax = if (result == 0 and lhs.len != rhs.len and compared_len < limit)
            (if (lhs.len < rhs.len) std.math.maxInt(u32) else 1)
        else
            result;
        return;
    }
    if (std.mem.eql(u8, canonical, "strcpy") or std.mem.eql(u8, canonical, "strncpy") or std.mem.eql(u8, canonical, "strcat") or std.mem.eql(u8, canonical, "strncat")) {
        self.handleStringCopy(canonical);
        return;
    }
    if (std.mem.eql(u8, canonical, "strcpy_chk") or
        std.mem.eql(u8, canonical, "strncpy_chk") or
        std.mem.eql(u8, canonical, "strcat_chk") or
        std.mem.eql(u8, canonical, "strncat_chk"))
    {
        self.handleCheckedStringCopy(canonical);
        return;
    }
    if (std.mem.eql(u8, canonical, "strchr") or std.mem.eql(u8, canonical, "strrchr") or std.mem.eql(u8, canonical, "rindex")) {
        self.handleStringSearch(canonical);
        return;
    }
    if (std.mem.eql(u8, canonical, "strstr")) {
        const haystack_address = self.importArg(0);
        const haystack = self.cString(haystack_address);
        const needle = self.cString(self.importArg(1));
        self.executor.regs.eax = if (std.mem.indexOf(u8, haystack, needle)) |offset| haystack_address + @as(u32, @intCast(offset)) else 0;
        return;
    }
    if (std.mem.eql(u8, canonical, "strdup")) {
        self.handleStrdup();
        return;
    }
    if (std.mem.eql(u8, canonical, "sscanf")) {
        self.handleSscanf();
        return;
    }
    if (std.mem.eql(u8, canonical, "stat")) {
        self.handleStat();
        return;
    }
    if (std.mem.eql(u8, canonical, "scandir")) {
        self.handleScandir();
        return;
    }
    if (std.mem.eql(u8, canonical, "mkdir")) {
        self.handleMkdir();
        return;
    }
    if (std.mem.eql(u8, canonical, "unlink")) {
        self.handleUnlink();
        return;
    }
    if (std.mem.eql(u8, canonical, "memset")) {
        self.handleMemorySet();
        return;
    }
    if (std.mem.eql(u8, canonical, "memcpy") or std.mem.eql(u8, canonical, "memmove")) {
        self.handleMemoryCopy();
        return;
    }
    if (std.mem.eql(u8, canonical, "bzero")) {
        const length = self.importArg(1);
        if (self.guestSlice(self.importArg(0), length)) |target| @memset(target, 0);
        return;
    }
    if (std.mem.eql(u8, canonical, "memset_pattern16")) {
        self.handleMemsetPattern16();
        return;
    }
    if (isAllocationImport(canonical)) {
        self.executor.regs.eax = self.allocateGuestTracked(self.importArg(0)) orelse 0;
        return;
    }
    if (std.mem.eql(u8, canonical, "calloc")) {
        self.handleCalloc();
        return;
    }
    if (std.mem.eql(u8, canonical, "cxa_guard_acquire")) {
        const guard = self.guestSlice(self.importArg(0), 1) orelse {
            self.setError("__cxa_guard_acquire received an invalid guard address");
            return;
        };
        self.executor.regs.eax = @intFromBool(acquireCxaGuard(guard));
        return;
    }
    if (std.mem.eql(u8, canonical, "cxa_guard_release")) {
        if (self.guestSlice(self.importArg(0), 1)) |guard| releaseCxaGuard(guard);
        return;
    }
    if (std.mem.eql(u8, canonical, "cxa_guard_abort")) {
        if (self.guestSlice(self.importArg(0), 1)) |guard| abortCxaGuard(guard);
        return;
    }
    if (std.mem.eql(u8, canonical, "realloc")) {
        self.handleRealloc();
        return;
    }
    if (std.mem.eql(u8, canonical, "free") or std.mem.eql(u8, canonical, "operator delete") or std.mem.eql(u8, canonical, "operator delete[]")) {
        self.forgetGuestAllocation(self.importArg(0));
        return;
    }
    if (std.mem.eql(u8, canonical, "snprintf")) {
        self.handleSnprintf();
        return;
    }
    if (std.mem.eql(u8, canonical, "snprintf_chk")) {
        self.handleSnprintfChecked();
        return;
    }
    if (std.mem.eql(u8, canonical, "sprintf_chk")) {
        self.handleSprintfChecked();
        return;
    }
    if (std.mem.eql(u8, canonical, "ceil") or std.mem.eql(u8, canonical, "ceilf")) {
        self.handleCeil(canonical);
        return;
    }
    if (std.mem.eql(u8, canonical, "pow")) {
        self.handlePow();
        return;
    }
    if (std.mem.eql(u8, canonical, "ldexp")) {
        self.handleLdexp();
        return;
    }
    if (std.mem.eql(u8, canonical, "vsnprintf") or std.mem.eql(u8, canonical, "vsnprintf_chk")) {
        self.handleVsnprintf(canonical);
        return;
    }
    if (std.mem.eql(u8, canonical, "fputs")) {
        self.handleFputs();
        return;
    }
    if (std.mem.eql(u8, canonical, "fprintf") or std.mem.eql(u8, canonical, "printf")) {
        self.handlePrintf(canonical);
        return;
    }
    if (std.mem.eql(u8, canonical, "puts")) {
        const text = self.cString(self.importArg(0));
        std.debug.print("MACHO_I386_GUEST_OUTPUT {s}\n", .{text});
        self.executor.regs.eax = @intCast(text.len + 1);
        return;
    }
    if (std.mem.eql(u8, canonical, "fwrite")) {
        const size = self.importArg(1);
        const count = self.importArg(2);
        const bytes = std.math.mul(usize, size, count) catch {
            self.executor.regs.eax = 0;
            return;
        };
        const buffer = self.guestSlice(self.importArg(0), bytes) orelse {
            self.executor.regs.eax = 0;
            return;
        };
        self.executor.regs.eax = @truncate(self.files.write(self.importArg(3), buffer, size, count) orelse 0);
        return;
    }
    if (std.mem.eql(u8, canonical, "fread")) {
        const size = self.importArg(1);
        const count = self.importArg(2);
        const bytes = std.math.mul(usize, size, count) catch {
            self.executor.regs.eax = 0;
            return;
        };
        const buffer = self.guestSlice(self.importArg(0), bytes) orelse {
            self.executor.regs.eax = 0;
            return;
        };
        self.executor.regs.eax = @truncate(self.files.read(self.importArg(3), buffer, size, count) orelse 0);
        return;
    }
    if (std.mem.eql(u8, canonical, "fopen")) {
        const requested = self.cString(self.importArg(0));
        const mode = self.cString(self.importArg(1));
        const resolved = self.resolveGuestFilePath(requested) catch {
            self.executor.regs.eax = 0;
            return;
        };
        defer self.allocator.free(resolved);
        const path_z = self.allocator.dupeZ(u8, resolved) catch {
            self.executor.regs.eax = 0;
            return;
        };
        defer self.allocator.free(path_z);
        const mode_z = self.allocator.dupeZ(u8, mode) catch {
            self.executor.regs.eax = 0;
            return;
        };
        defer self.allocator.free(mode_z);
        self.executor.regs.eax = self.files.open(path_z, mode_z) orelse 0;
        return;
    }
    if (std.mem.eql(u8, canonical, "fclose")) {
        self.executor.regs.eax = @bitCast(self.files.close(self.importArg(0)) orelse -1);
        return;
    }
    if (std.mem.eql(u8, canonical, "feof")) {
        self.executor.regs.eax = @bitCast(self.files.eof(self.importArg(0)) orelse -1);
        return;
    }
    if (std.mem.eql(u8, canonical, "ferror")) {
        self.executor.regs.eax = @bitCast(self.files.hasError(self.importArg(0)) orelse -1);
        return;
    }
    if (std.mem.eql(u8, canonical, "fflush")) {
        const stream = self.importArg(0);
        self.executor.regs.eax = @bitCast(if (stream == 0) self.files.flushAll() else self.files.flush(stream) orelse -1);
        return;
    }
    if (std.mem.eql(u8, canonical, "fseek")) {
        const offset: i32 = @bitCast(self.importArg(1));
        self.executor.regs.eax = @bitCast(self.files.seek(self.importArg(0), offset, @bitCast(self.importArg(2))) orelse -1);
        return;
    }
    if (std.mem.eql(u8, canonical, "ftell")) {
        self.executor.regs.eax = self.files.tell(self.importArg(0)) orelse std.math.maxInt(u32);
        return;
    }
    if (std.mem.eql(u8, canonical, "fgetc")) {
        self.executor.regs.eax = @bitCast(self.files.getCharacter(self.importArg(0)) orelse -1);
        return;
    }
    if (std.mem.eql(u8, canonical, "fgets")) {
        const destination = self.importArg(0);
        const count: i32 = @bitCast(self.importArg(1));
        if (count <= 0) {
            self.executor.regs.eax = 0;
            return;
        }
        const buffer = self.guestSlice(destination, @as(u32, @intCast(count))) orelse {
            self.executor.regs.eax = 0;
            return;
        };
        self.executor.regs.eax = if (self.files.readLine(self.importArg(2), buffer) orelse false) destination else 0;
        return;
    }
    if (std.mem.eql(u8, canonical, "setvbuf")) {
        const mode: c_int = @bitCast(self.importArg(2));
        self.executor.regs.eax = @bitCast(self.files.setBuffering(self.importArg(0), mode, self.importArg(3)) orelse -1);
        return;
    }
    if (std.mem.eql(u8, canonical, "atoi")) {
        self.executor.regs.eax = parseInt(self.cString(self.importArg(0)));
        return;
    }
    if (std.mem.eql(u8, canonical, "strtol")) {
        self.handleStrtol();
        return;
    }
    if (std.mem.eql(u8, canonical, "dlerror")) {
        self.executor.regs.eax = if (self.last_error_len == 0) 0 else self.guestStringAddress(self.last_error[0..self.last_error_len]) orelse 0;
        self.last_error_len = 0;
        return;
    }
    if (std.mem.eql(u8, canonical, "dlopen")) {
        const path = self.cString(self.importArg(0));
        const flags = self.importArg(1);
        self.last_error_len = 0;
        self.executor.regs.eax = self.loadDylib(path, null) catch |err| blk: {
            self.setErrorFmt("dlopen('{s}') failed: {s}", .{ path, @errorName(err) });
            std.debug.print("MACHO_I386: dlopen failed path={s} error={s}\n", .{ path, @errorName(err) });
            if (i386DyldTraceEnabled()) std.debug.print(
                "MACHO_I386_DYLD op=dlopen path={s} flags=0x{X:0>8} result=failed error={s}\n",
                .{ path, flags, @errorName(err) },
            );
            break :blk 0;
        };
        if (i386DyldTraceEnabled()) std.debug.print(
            "MACHO_I386_DYLD op=dlopen path={s} flags=0x{X:0>8} result=0x{X:0>8}\n",
            .{ path, flags, self.executor.regs.eax },
        );
        return;
    }
    if (std.mem.eql(u8, canonical, "dlclose") or std.mem.eql(u8, canonical, "cxa_atexit")) return;
    if (std.mem.eql(u8, canonical, "dlsym")) {
        const handle = self.importArg(0);
        const symbol = self.cString(self.importArg(1));
        self.last_error_len = 0;
        self.executor.regs.eax = self.lookupDlsym(handle, symbol) orelse blk: {
            self.setErrorFmt("dlsym could not find '{s}'", .{symbol});
            if (i386DyldTraceEnabled()) std.debug.print(
                "MACHO_I386_DYLD op=dlsym handle=0x{X:0>8} symbol={s} result=missing\n",
                .{ handle, symbol },
            );
            break :blk 0;
        };
        if (i386DyldTraceEnabled()) std.debug.print(
            "MACHO_I386_DYLD op=dlsym handle=0x{X:0>8} symbol={s} result=0x{X:0>8}\n",
            .{ handle, symbol, self.executor.regs.eax },
        );
        return;
    }
    if (std.mem.eql(u8, canonical, "SteamApps")) {
        self.dispatchLegacySteamAccessor(.apps);
        return;
    }
    if (std.mem.eql(u8, canonical, "SteamUser")) {
        self.dispatchLegacySteamAccessor(.user);
        return;
    }
    if (std.mem.eql(u8, canonical, "stack_chk_fail")) {
        self.executor.terminate(127);
        return;
    }
    if (std.mem.eql(u8, canonical, "NSApplicationLoad")) {
        const ready = rosette_macho_native_application_ensure() != 0;
        self.executor.regs.eax = @intFromBool(ready);
        if (self.diagnostics.enabled) std.debug.print("MACHO_I386_COCOA_API name=NSApplicationLoad result={d} native_application_ready={}\n", .{ self.executor.regs.eax, ready });
        return;
    }
    if (std.mem.eql(u8, canonical, "TransformProcessType") or std.mem.eql(u8, canonical, "SetFrontProcess") or std.mem.eql(u8, canonical, "maskrune")) return;
    if (std.mem.eql(u8, canonical, "dyld_stub_binder")) return;

    if (std.mem.startsWith(u8, canonical, "Z")) {
        if (std.mem.eql(u8, canonical, "ZdlPv") or std.mem.eql(u8, canonical, "ZdaPv")) return;
    }
    // Make remaining framework and runtime gaps visible without flooding
    // logs on hot imports. The counter is per call; only its first entries
    // are printed so a missing font or graphics API cannot disappear into
    // a zero return value during a title's startup.
    self.setErrorFmt("unimplemented i386 import '{s}'", .{name});
    self.import_count += 1;
    self.unimplemented_import_calls +|= 1;
    self.diagnostics.recordUnsupportedImport(canonical);
    if (self.unimplemented_import_calls <= 96) {
        std.debug.print(
            "MACHO_I386_IMPORT: unimplemented name={s} count={d} return=eax_zero\n",
            .{ canonical, self.unimplemented_import_calls },
        );
    }
}

/// Parse the guest's argv using the BSD/POSIX getopt contract. In
/// particular, end-of-options is -1; returning the generic zero fallback
/// makes callers that loop until -1 spin forever.
pub fn handleGetopt(self: *Runtime) void {
    const argc = self.importArg(0);
    const argv = self.importArg(1);
    const optstring = self.cString(self.importArg(2));
    self.getopt_optarg = 0;
    self.executor.regs.eax = std.math.maxInt(u32);

    if (argc == 0 or argc > 1_000_000 or argv == 0 or optstring.len == 0) return;
    if (self.getopt_optind == 0) self.getopt_optind = 1;

    if (self.getopt_optind >= argc) {
        self.getopt_cluster_index = 0;
        return;
    }

    const option_index = self.getopt_optind;
    const argv_offset = std.math.mul(u32, option_index, 4) catch return;
    const argv_slot = std.math.add(u32, argv, argv_offset) catch return;
    if (self.guestSlice(argv_slot, 4) == null) return;
    const argument_address = self.executor.mem.read32(argv_slot);
    if (argument_address == 0) return;
    const argument = self.cString(argument_address);

    if (self.getopt_cluster_index == 0) {
        if (std.mem.eql(u8, argument, "--")) {
            self.getopt_optind += 1;
            return;
        }
        // Darwin's UNIX2003 getopt stops at the first positional
        // argument. Keep it in argv for the caller to consume.
        if (argument.len < 2 or argument[0] != '-') return;
        self.getopt_cluster_index = 1;
    }

    const character_index: usize = @intCast(self.getopt_cluster_index);
    if (character_index >= argument.len) {
        self.getopt_cluster_index = 0;
        self.getopt_optind += 1;
        self.handleGetopt();
        return;
    }

    const option = argument[character_index];
    self.getopt_cluster_index += 1;
    if (self.getopt_cluster_index >= argument.len) {
        self.getopt_cluster_index = 0;
        self.getopt_optind += 1;
    }

    const option_string = std.mem.trimStart(u8, optstring, "+-:");
    const option_offset = std.mem.indexOfScalar(u8, option_string, option);
    if (option_offset == null or option == ':') {
        self.getopt_optopt = option;
        self.executor.regs.eax = '?';
        return;
    }

    const expects_argument = option_offset.? + 1 < option_string.len and option_string[option_offset.? + 1] == ':';
    if (!expects_argument) {
        self.executor.regs.eax = option;
        return;
    }

    const optstring_has_leading_colon = optstring.len != 0 and optstring[0] == ':';
    const remaining_index: usize = @intCast(self.getopt_cluster_index);
    if (self.getopt_cluster_index != 0 and remaining_index < argument.len) {
        self.getopt_optarg = argument_address + @as(u32, @intCast(remaining_index));
        self.getopt_cluster_index = 0;
        self.getopt_optind += 1;
        self.executor.regs.eax = option;
        return;
    }

    if (self.getopt_optind < argc) {
        const next_offset = std.math.mul(u32, self.getopt_optind, 4) catch return;
        const next_slot = std.math.add(u32, argv, next_offset) catch return;
        if (self.guestSlice(next_slot, 4) == null) return;
        self.getopt_optarg = self.executor.mem.read32(next_slot);
        if (self.getopt_optarg != 0) {
            self.getopt_optind += 1;
            self.executor.regs.eax = option;
            return;
        }
    }

    self.getopt_optopt = option;
    self.executor.regs.eax = if (optstring_has_leading_colon) ':' else '?';
}

pub fn handleSysctl(self: *Runtime) void {
    const name_address = self.importArg(0);
    const name_count = self.importArg(1);
    const old_value_address = self.importArg(2);
    const old_length_address = self.importArg(3);
    const new_value_address = self.importArg(4);
    const new_length = self.importArg(5);

    var result: i32 = -1;
    var required_length: u32 = 0;
    var guest_capacity: u32 = 0;
    var oid: [2]u32 = .{ 0, 0 };

    if (name_count == 2) {
        if (self.guestSlice(name_address, 8)) |name_bytes| {
            oid[0] = std.mem.readInt(u32, name_bytes[0..4], .little);
            oid[1] = std.mem.readInt(u32, name_bytes[4..8], .little);
        }
    }

    // CEF asks CTL_KERN/KERN_OSRELEASE during startup. Return the host
    // Darwin release as a guest-owned string; never expose host pointers.
    // The legacy CTL_HW/HW_CPU_FREQ selector is also needed by this i386
    // runtime. Apple Silicon no longer reports that deprecated selector,
    // so use a stable guest compatibility frequency when it is absent.
    // Other OIDs and writes are rejected instead of succeeding with an
    // unchanged output buffer, which can make callers dereference NULL.
    if (name_count == 2 and oid[0] == 1 and oid[1] == 2 and new_value_address == 0 and new_length == 0) {
        if (old_length_address != 0) {
            if (self.guestSlice(old_length_address, 4)) |length_bytes| {
                guest_capacity = std.mem.readInt(u32, length_bytes[0..4], .little);

                var release: [256]u8 = [_]u8{0} ** 256;
                var host_length: usize = release.len;
                const host_status = sysctlbyname(
                    "kern.osrelease",
                    @ptrCast(&release),
                    &host_length,
                    null,
                    0,
                );
                if (host_status == 0 and host_length <= release.len) {
                    const host_bytes = release[0..host_length];
                    const text_length = std.mem.indexOfScalar(u8, host_bytes, 0) orelse host_bytes.len;
                    const guest_length = text_length + 1;
                    required_length = @intCast(guest_length);

                    if (old_value_address == 0 or guest_capacity >= required_length) {
                        if (old_value_address != 0) {
                            if (self.guestSlice(old_value_address, required_length)) |destination| {
                                @memcpy(destination[0..text_length], host_bytes[0..text_length]);
                                destination[text_length] = 0;
                                result = 0;
                            }
                        } else {
                            result = 0;
                        }
                    }
                    _ = self.writeGuest32(old_length_address, required_length);
                }
            }
        }
    } else if (name_count == 2 and oid[0] == 6 and oid[1] == 15 and new_value_address == 0 and new_length == 0) {
        required_length = 4; // XNU declares HW_CPU_FREQ as CTLTYPE_INT.
        if (old_length_address != 0) {
            if (self.guestSlice(old_length_address, 4)) |length_bytes| {
                guest_capacity = std.mem.readInt(u32, length_bytes[0..4], .little);
                _ = self.writeGuest32(old_length_address, required_length);
                if (old_value_address == 0) {
                    result = 0;
                } else if (guest_capacity >= required_length) {
                    const host_frequency_hz = hostCpuFrequencyHz();
                    const frequency_hz = host_frequency_hz orelse 2_400_000_000;
                    if (self.writeGuest32(old_value_address, frequency_hz) != null) result = 0;
                    if (self.diagnostics.enabled) std.debug.print(
                        "MACHO_I386_SYSCTL_CPU_FREQUENCY hz={d} source={s}\n",
                        .{ frequency_hz, if (host_frequency_hz != null) "host" else "guest-compatibility" },
                    );
                }
            }
        }
    }

    self.executor.regs.eax = @bitCast(result);
    if (self.diagnostics.enabled) {
        std.debug.print(
            "MACHO_I386_SYSCTL oid={d}.{d} oldp=0x{X:0>8} oldlenp=0x{X:0>8} capacity={d} required={d} newp=0x{X:0>8} newlen={d} result={d}\n",
            .{ oid[0], oid[1], old_value_address, old_length_address, guest_capacity, required_length, new_value_address, new_length, result },
        );
    }
}

pub fn handleUsleep(self: *Runtime) void {
    const microseconds = self.importArg(0);
    if (microseconds >= 1_000_000) {
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    }
    self.executor.regs.eax = @bitCast(usleep(microseconds));
}

pub fn handleDivdi3(self: *Runtime) void {
    const dividend_bits = (@as(u64, self.importArg(1)) << 32) | self.importArg(0);
    const divisor_bits = (@as(u64, self.importArg(3)) << 32) | self.importArg(2);
    const dividend: i64 = @bitCast(dividend_bits);
    const divisor: i64 = @bitCast(divisor_bits);
    const quotient: i64 = if (divisor == 0)
        0
    else if (dividend == std.math.minInt(i64) and divisor == -1)
        std.math.minInt(i64)
    else
        @divTrunc(dividend, divisor);
    const result: u64 = @bitCast(quotient);
    self.executor.regs.eax = @truncate(result);
    self.executor.regs.edx = @truncate(result >> 32);
}

pub fn handleUnsignedDivision(self: *Runtime, remainder_only: bool) void {
    const dividend = (@as(u64, self.importArg(1)) << 32) | self.importArg(0);
    const divisor = (@as(u64, self.importArg(3)) << 32) | self.importArg(2);
    const result = if (divisor == 0)
        0
    else if (remainder_only)
        dividend % divisor
    else
        dividend / divisor;
    self.executor.regs.eax = @truncate(result);
    self.executor.regs.edx = @truncate(result >> 32);
}

pub fn handleFixunsdfdi(self: *Runtime) void {
    const bits = (@as(u64, self.importArg(1)) << 32) | self.importArg(0);
    const value: f64 = @bitCast(bits);
    const limit: f64 = 18_446_744_073_709_551_616.0;
    const result: u64 = if (!std.math.isFinite(value) or value <= 0)
        0
    else if (value >= limit)
        std.math.maxInt(u64)
    else
        @intFromFloat(value);
    self.executor.regs.eax = @truncate(result);
    self.executor.regs.edx = @truncate(result >> 32);
}

pub fn handleStrtol(self: *Runtime) void {
    const text_address = self.importArg(0);
    const end_pointer_address = self.importArg(1);
    const base: i32 = @bitCast(self.importArg(2));
    const parsed = parseStrtol32(self.cString(text_address), base);
    if (end_pointer_address != 0) {
        const end_address = std.math.add(u32, text_address, @intCast(parsed.end_offset)) catch text_address;
        _ = self.writeGuest32(end_pointer_address, end_address);
    }
    self.executor.regs.eax = @bitCast(parsed.value);
    if (self.diagnostics.enabled) {
        std.debug.print(
            "MACHO_I386_STRTOL base={d} input='{s}' value={d} end_offset={d} digits={} overflow={}\n",
            .{ base, self.cString(text_address), parsed.value, parsed.end_offset, parsed.had_digits, parsed.overflow },
        );
    }
}

pub fn handlePthreadKeyCreate(self: *Runtime) void {
    const output_address = self.importArg(0);
    const destructor = self.importArg(1);
    if (self.guestSlice(output_address, 4) == null) {
        self.executor.regs.eax = 22; // EINVAL
        return;
    }

    var probe_count: usize = 0;
    while (probe_count < pthread_key_count - 1) : (probe_count += 1) {
        const key = self.next_pthread_key;
        self.next_pthread_key = if (key + 1 >= @as(u32, pthread_key_count)) 1 else key + 1;
        const key_index: usize = @intCast(key);
        if (self.pthread_keys[key_index]) continue;

        const tsd_address = self.pthreadTsdAddress(key) orelse {
            self.executor.regs.eax = 22;
            return;
        };
        if (self.writeGuest32(tsd_address, 0) == null or self.writeGuest32(output_address, key) == null) {
            self.executor.regs.eax = 22;
            return;
        }
        self.pthread_keys[key_index] = true;
        self.pthread_key_destructors[key_index] = destructor;
        self.executor.regs.eax = 0;
        if (self.diagnostics.enabled) std.debug.print(
            "MACHO_I386_PTHREAD operation=key_create key={d} destructor=0x{X:0>8} result=0\n",
            .{ key, destructor },
        );
        return;
    }

    self.executor.regs.eax = 11; // EAGAIN
}

pub fn handlePthreadOnce(self: *Runtime) void {
    const control_address = self.importArg(0);
    const initializer = self.importArg(1);
    const control = self.guestSlice(control_address, pthread_once_control_size) orelse {
        self.executor.regs.eax = 22; // EINVAL
        return;
    };

    var signature = std.mem.readInt(u32, control[0..4], .little);
    var state = std.mem.readInt(u32, control[pthread_once_state_offset..][0..4], .little);
    if (signature == 0) {
        signature = pthread_once_signature;
        state = pthread_once_state_uninitialized;
        std.mem.writeInt(u32, control[0..4], signature, .little);
        std.mem.writeInt(u32, control[pthread_once_state_offset..][0..4], state, .little);
    }
    if (signature != pthread_once_signature) {
        self.executor.regs.eax = 22; // EINVAL
        return;
    }
    if (state == pthread_once_state_complete) {
        self.executor.regs.eax = 0;
        return;
    }
    if (state == pthread_once_state_running) {
        self.executor.regs.eax = 35; // EDEADLK for recursive initialization on this serialized guest thread.
        return;
    }
    if (state != pthread_once_state_uninitialized or initializer == 0) {
        self.executor.regs.eax = 22; // EINVAL
        return;
    }

    std.mem.writeInt(u32, control[pthread_once_state_offset..][0..4], pthread_once_state_running, .little);
    const initialized = self.callGuestOneArgument(initializer, 0) != null;
    state = if (initialized) pthread_once_state_complete else pthread_once_state_uninitialized;
    std.mem.writeInt(u32, control[pthread_once_state_offset..][0..4], state, .little);
    self.executor.regs.eax = if (initialized) 0 else 22; // EINVAL if guest callback could not run.
    if (self.diagnostics.enabled) std.debug.print(
        "MACHO_I386_PTHREAD operation=once control=0x{X:0>8} initializer=0x{X:0>8} result={d} state={d}\n",
        .{ control_address, initializer, self.executor.regs.eax, state },
    );
}

pub fn handlePthreadSetSpecific(self: *Runtime) void {
    const key = self.importArg(0);
    const value = self.importArg(1);
    if (!self.pthreadKeyIsValid(key)) {
        self.executor.regs.eax = 22; // EINVAL
        return;
    }
    const address = self.pthreadTsdAddress(key) orelse {
        self.executor.regs.eax = 22;
        return;
    };
    self.executor.regs.eax = if (self.writeGuest32(address, value) != null) 0 else 22;
    if (self.diagnostics.enabled) std.debug.print(
        "MACHO_I386_PTHREAD operation=setspecific key={d} value=0x{X:0>8} result={d}\n",
        .{ key, value, self.executor.regs.eax },
    );
}

pub fn handlePthreadGetSpecific(self: *Runtime) void {
    const key = self.importArg(0);
    if (!self.pthreadKeyIsValid(key)) {
        self.executor.regs.eax = 0;
        return;
    }
    const address = self.pthreadTsdAddress(key) orelse {
        self.executor.regs.eax = 0;
        return;
    };
    const bytes = self.guestSlice(address, 4) orelse {
        self.executor.regs.eax = 0;
        return;
    };
    self.executor.regs.eax = std.mem.readInt(u32, bytes[0..4], .little);
}

pub fn handlePthreadKeyDelete(self: *Runtime) void {
    const key = self.importArg(0);
    if (!self.pthreadKeyIsValid(key)) {
        self.executor.regs.eax = 22; // EINVAL
        return;
    }
    const key_index: usize = @intCast(key);
    self.pthread_keys[key_index] = false;
    self.pthread_key_destructors[key_index] = 0;
    if (self.pthreadTsdAddress(key)) |address| _ = self.writeGuest32(address, 0);
    self.executor.regs.eax = 0;
    if (self.diagnostics.enabled) std.debug.print(
        "MACHO_I386_PTHREAD operation=key_delete key={d} result=0\n",
        .{key},
    );
}

pub fn handlePthreadMutexAttrInit(self: *Runtime) void {
    const address = self.importArg(0);
    if (self.guestSlice(address, 4) == null) {
        self.executor.regs.eax = 22; // EINVAL
        return;
    }
    for (&self.pthread_mutex_attrs) |*attr| {
        if (attr.used and attr.address == address) {
            attr.kind = .normal;
            self.executor.regs.eax = 0;
            return;
        }
    }
    for (&self.pthread_mutex_attrs) |*attr| {
        if (attr.used) continue;
        attr.* = .{ .used = true, .address = address };
        self.executor.regs.eax = 0;
        return;
    }
    self.executor.regs.eax = 11; // EAGAIN
}

pub fn handlePthreadMutexAttrDestroy(self: *Runtime) void {
    const address = self.importArg(0);
    for (&self.pthread_mutex_attrs) |*attr| {
        if (!attr.used or attr.address != address) continue;
        attr.* = .{};
        self.executor.regs.eax = 0;
        return;
    }
    self.executor.regs.eax = 22; // EINVAL
}

pub fn handlePthreadMutexAttrSetType(self: *Runtime) void {
    const address = self.importArg(0);
    const raw_kind = self.importArg(1);
    const kind: PthreadMutexType = switch (raw_kind) {
        0 => .normal,
        1 => .error_check,
        2 => .recursive,
        else => {
            self.executor.regs.eax = 22; // EINVAL
            return;
        },
    };
    for (&self.pthread_mutex_attrs) |*attr| {
        if (!attr.used or attr.address != address) continue;
        attr.kind = kind;
        self.executor.regs.eax = 0;
        return;
    }
    self.executor.regs.eax = 22; // EINVAL
}

pub fn handlePthreadMutexInit(self: *Runtime) void {
    const address = self.importArg(0);
    const attr_address = self.importArg(1);
    if (address == 0 or self.guestSlice(address, 4) == null) {
        self.executor.regs.eax = 22; // EINVAL
        return;
    }
    var kind: PthreadMutexType = .normal;
    if (attr_address != 0) {
        var found_attr = false;
        for (self.pthread_mutex_attrs) |attr| {
            if (!attr.used or attr.address != attr_address) continue;
            kind = attr.kind;
            found_attr = true;
            break;
        }
        if (!found_attr) {
            self.executor.regs.eax = 22; // EINVAL
            return;
        }
    }
    for (&self.pthread_mutexes) |*mutex| {
        if (mutex.used and mutex.address == address) {
            if (mutex.owner != 0) {
                self.executor.regs.eax = 16; // EBUSY
                return;
            }
            mutex.* = .{ .used = true, .address = address, .kind = kind };
            self.executor.regs.eax = 0;
            return;
        }
    }
    for (&self.pthread_mutexes) |*mutex| {
        if (mutex.used) continue;
        mutex.* = .{ .used = true, .address = address, .kind = kind };
        self.executor.regs.eax = 0;
        return;
    }
    self.executor.regs.eax = 11; // EAGAIN
}

pub fn handlePthreadMutexDestroy(self: *Runtime) void {
    const address = self.importArg(0);
    for (&self.pthread_mutexes) |*mutex| {
        if (!mutex.used or mutex.address != address) continue;
        if (mutex.owner != 0) {
            self.executor.regs.eax = 16; // EBUSY
            return;
        }
        mutex.* = .{};
        self.executor.regs.eax = 0;
        return;
    }
    self.executor.regs.eax = 22; // EINVAL
}

pub fn findOrCreatePthreadMutex(self: *Runtime, address: u32) ?*PthreadMutexEntry {
    if (address == 0 or self.guestSlice(address, 4) == null) return null;
    for (&self.pthread_mutexes) |*mutex| {
        if (mutex.used and mutex.address == address) return mutex;
    }
    // Darwin's static mutex initializers are opaque to the guest. The
    // i386 runtime executes guest calls serially, so a lazily registered
    // default mutex preserves init-by-use without exposing host pointers.
    for (&self.pthread_mutexes) |*mutex| {
        if (mutex.used) continue;
        mutex.* = .{ .used = true, .address = address };
        return mutex;
    }
    return null;
}

pub fn handlePthreadMutexLock(self: *Runtime, try_only: bool) void {
    const address = self.importArg(0);
    const mutex = self.findOrCreatePthreadMutex(address) orelse {
        self.executor.regs.eax = 11; // EAGAIN for a full table; invalid pointers are rejected below.
        if (address == 0 or self.guestSlice(address, 4) == null) self.executor.regs.eax = 22; // EINVAL
        return;
    };
    if (mutex.owner == 0) {
        mutex.owner = 1;
        mutex.recursion = 1;
        self.executor.regs.eax = 0;
        return;
    }
    if (mutex.kind == .recursive) {
        mutex.recursion +|= 1;
        self.executor.regs.eax = 0;
        return;
    }
    self.executor.regs.eax = if (try_only) 16 else if (mutex.kind == .error_check) 35 else 35; // EBUSY / EDEADLK
}

pub fn handlePthreadMutexUnlock(self: *Runtime) void {
    const address = self.importArg(0);
    for (&self.pthread_mutexes) |*mutex| {
        if (!mutex.used or mutex.address != address) continue;
        if (mutex.owner != 1 or mutex.recursion == 0) {
            self.executor.regs.eax = 1; // EPERM
            return;
        }
        if (mutex.recursion > 1) {
            mutex.recursion -= 1;
        } else {
            mutex.owner = 0;
            mutex.recursion = 0;
        }
        self.executor.regs.eax = 0;
        return;
    }
    self.executor.regs.eax = 22; // EINVAL
}

pub fn handlePthreadCondTimedWait(self: *Runtime) void {
    const condition_address = self.importArg(0);
    const mutex_address = self.importArg(1);
    const deadline_address = self.importArg(2);
    if (self.guestSlice(condition_address, 4) == null) {
        self.executor.regs.eax = 22; // EINVAL
        return;
    }
    const deadline = self.guestSlice(deadline_address, 8) orelse {
        self.executor.regs.eax = 22; // EINVAL
        return;
    };
    const seconds = std.mem.readInt(u32, deadline[0..4], .little);
    const nanoseconds = std.mem.readInt(u32, deadline[4..8], .little);
    if (nanoseconds >= 1_000_000_000) {
        self.executor.regs.eax = 22; // EINVAL
        return;
    }

    const mutex = self.findOrCreatePthreadMutex(mutex_address) orelse {
        self.executor.regs.eax = 22; // EINVAL
        return;
    };
    if (mutex.owner != 1 or mutex.recursion != 1) {
        self.executor.regs.eax = 1; // EPERM
        return;
    }

    // Guest pthreads are serialized by this Mach-O runtime. Release the
    // modeled mutex during the host deadline wait and reacquire it before
    // returning, matching the timeout path required by the guest.
    mutex.owner = 0;
    mutex.recursion = 0;
    const wait_result = waitUntilGuestDeadline(seconds, nanoseconds);
    mutex.owner = 1;
    mutex.recursion = 1;
    self.executor.regs.eax = @intCast(wait_result);
}

pub fn pthreadKeyIsValid(self: *Runtime, key: u32) bool {
    if (key == 0 or key >= pthread_key_count) return false;
    return self.pthread_keys[@intCast(key)];
}

pub fn pthreadTsdAddress(self: *Runtime, key: u32) ?u32 {
    if (self.pthread_tls_base_address == 0 or key >= pthread_key_count) return null;
    const slot_offset = std.math.mul(u32, key, 4) catch return null;
    const base = std.math.add(u32, self.pthread_tls_base_address, self.pthread_tsd_offset) catch return null;
    return std.math.add(u32, base, slot_offset) catch null;
}

pub fn callGuestOneArgument(self: *Runtime, target: u32, argument: u32) ?u32 {
    if (self.guest_callback_depth >= 8 or !self.isGuestExecutable(target)) return null;
    const thunks = self.active_thunks orelse return null;
    self.guest_callback_depth += 1;
    defer self.guest_callback_depth -= 1;
    return guest_callbacks.callOneArgument(
        &self.executor,
        thunks,
        execution_engine.execNext,
        self,
        allocateGuestCallbackStack,
        target,
        argument,
        maximum_initializer_steps,
    );
}

pub fn isGuestExecutable(self: *Runtime, address: u32) bool {
    for (self.executor.code_text_segments[0..self.executor.code_text_count]) |segment| {
        if (segment.executable and segment.size != 0 and segment.containsAddress(address)) return true;
    }
    return false;
}

pub fn handleScandir(self: *Runtime) void {
    const requested = self.cString(self.importArg(0));
    const output_address = self.importArg(1);
    const output = self.guestSlice(output_address, 4) orelse {
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    };
    const selector = self.importArg(2);
    const comparator = self.importArg(3);
    if (comparator != 0 and comparator != self.alphasort_import_address) {
        self.setError("scandir comparator is not supported by the i386 Mach-O bridge");
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    }

    const resolved = self.resolveGuestFilePath(requested) catch {
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    };
    defer self.allocator.free(resolved);
    const path_z = self.allocator.dupeZ(u8, resolved) catch {
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    };
    defer self.allocator.free(path_z);

    const directory = std.c.opendir(path_z) orelse {
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    };
    defer _ = std.c.closedir(directory);

    var entries: std.ArrayList(std.c.dirent) = .empty;
    defer entries.deinit(self.allocator);
    const callback_entry = if (selector == 0)
        0
    else
        self.allocateGuest(@sizeOf(std.c.dirent)) orelse {
            self.executor.regs.eax = std.math.maxInt(u32);
            return;
        };
    while (std.c.readdir(directory)) |entry| {
        // Keep scandir's POSIX-visible `.` and `..` entries. Copy each
        // record because readdir reuses its storage on the next call.
        const record = entry.*;
        if (selector != 0) {
            const guest_record = self.guestSlice(callback_entry, @sizeOf(std.c.dirent)) orelse {
                self.executor.regs.eax = std.math.maxInt(u32);
                return;
            };
            @memcpy(guest_record, std.mem.asBytes(&record));
            const selected = self.callGuestOneArgument(selector, callback_entry) orelse {
                self.setError("scandir guest selector could not complete");
                self.executor.regs.eax = std.math.maxInt(u32);
                return;
            };
            if (selected == 0) continue;
        }
        entries.append(self.allocator, record) catch {
            self.executor.regs.eax = std.math.maxInt(u32);
            return;
        };
        if (entries.items.len > 16_384) {
            self.setError("scandir directory entry limit exceeded");
            self.executor.regs.eax = std.math.maxInt(u32);
            return;
        }
    }
    if (comparator != 0) std.mem.sort(std.c.dirent, entries.items, {}, direntLessThan);

    const count = entries.items.len;
    if (count > std.math.maxInt(c_int)) {
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    }
    if (count == 0) {
        std.mem.writeInt(u32, output[0..4], 0, .little);
        self.executor.regs.eax = 0;
        return;
    }

    const pointer_bytes = std.math.mul(usize, count, 4) catch {
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    };
    const guest_pointer_bytes = std.math.cast(u32, pointer_bytes) orelse {
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    };
    const pointers_address = self.allocateGuest(guest_pointer_bytes) orelse {
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    };
    for (entries.items, 0..) |*entry, index| {
        const guest_entry = self.allocateGuest(@sizeOf(std.c.dirent)) orelse {
            self.executor.regs.eax = std.math.maxInt(u32);
            return;
        };
        const bytes = self.guestSlice(guest_entry, @sizeOf(std.c.dirent)) orelse {
            self.executor.regs.eax = std.math.maxInt(u32);
            return;
        };
        @memcpy(bytes, std.mem.asBytes(entry));
        const slot = pointers_address + @as(u32, @intCast(index * 4));
        self.writeGuest32(slot, guest_entry) orelse {
            self.executor.regs.eax = std.math.maxInt(u32);
            return;
        };
    }
    std.mem.writeInt(u32, output[0..4], pointers_address, .little);
    self.executor.regs.eax = @intCast(count);
}

pub fn handleMkdir(self: *Runtime) void {
    const resolved = self.resolveGuestFilePath(self.cString(self.importArg(0))) catch {
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    };
    defer self.allocator.free(resolved);
    const path_z = self.allocator.dupeZ(u8, resolved) catch {
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    };
    defer self.allocator.free(path_z);
    self.executor.regs.eax = @bitCast(std.c.mkdir(path_z, @truncate(self.importArg(1))));
}

pub fn handleUnlink(self: *Runtime) void {
    const resolved = self.resolveGuestFilePath(self.cString(self.importArg(0))) catch {
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    };
    defer self.allocator.free(resolved);
    const path_z = self.allocator.dupeZ(u8, resolved) catch {
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    };
    defer self.allocator.free(path_z);
    self.executor.regs.eax = @bitCast(std.c.unlink(path_z));
}

pub fn handleMemoryCopy(self: *Runtime) void {
    const destination = self.importArg(0);
    const source = self.importArg(1);
    const length: usize = self.importArg(2);
    const dst = self.guestSlice(destination, length) orelse {
        self.executor.regs.eax = 0;
        return;
    };
    const src = self.guestSlice(source, length) orelse {
        self.executor.regs.eax = 0;
        return;
    };
    if (destination < source or destination >= source +| @as(u32, @intCast(length))) @memcpy(dst, src) else std.mem.copyBackwards(u8, dst, src);
    self.executor.regs.eax = destination;
}

pub fn handleMemorySet(self: *Runtime) void {
    const destination = self.importArg(0);
    const length: usize = self.importArg(2);
    if (length == 0) {
        self.executor.regs.eax = destination;
        return;
    }
    const target = self.guestSlice(destination, length) orelse {
        self.executor.regs.eax = 0;
        return;
    };
    @memset(target, @truncate(self.importArg(1)));
    self.executor.regs.eax = destination;
}

pub fn handleMemsetPattern16(self: *Runtime) void {
    const destination = self.importArg(0);
    const pattern_address = self.importArg(1);
    const length: usize = self.importArg(2);
    if (length == 0) return;
    const pattern_source = self.guestSlice(pattern_address, 16) orelse return;
    const target = self.guestSlice(destination, length) orelse return;
    var pattern: [16]u8 = undefined;
    @memcpy(&pattern, pattern_source);
    var offset: usize = 0;
    while (offset < target.len) {
        const count = @min(pattern.len, target.len - offset);
        @memcpy(target[offset .. offset + count], pattern[0..count]);
        offset += count;
    }
}

pub fn handleStrdup(self: *Runtime) void {
    const source_address = self.importArg(0);
    if (source_address == 0) {
        self.executor.regs.eax = 0;
        return;
    }
    const source = self.cString(source_address);
    const allocation_size = std.math.add(u32, @intCast(source.len), 1) catch {
        self.executor.regs.eax = 0;
        return;
    };
    const destination = self.allocateGuest(allocation_size) orelse {
        self.executor.regs.eax = 0;
        return;
    };
    const target = self.guestSlice(destination, allocation_size) orelse {
        self.executor.regs.eax = 0;
        return;
    };
    @memcpy(target[0..source.len], source);
    target[source.len] = 0;
    self.executor.regs.eax = destination;
}

pub fn handleSnprintfChecked(self: *Runtime) void {
    const destination = self.importArg(0);
    const requested_capacity: usize = self.importArg(1);
    const object_size: usize = self.importArg(3);
    const capacity = if (object_size == 0)
        requested_capacity
    else
        @min(requested_capacity, object_size);
    const format = self.cString(self.importArg(4));
    var words: [24]u32 = @splat(0);
    var strings: [24][]const u8 = @splat("");
    self.collectStackFormatArguments(5, &words, &strings);
    self.writeFormatted(destination, capacity, format, &words, &strings);
}

pub fn handleSprintfChecked(self: *Runtime) void {
    const destination = self.importArg(0);
    const object_size = self.importArg(2);
    const format = self.cString(self.importArg(3));
    const remaining = self.guestRemainingSlice(destination) orelse {
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    };
    // Darwin's fortified ABI uses SIZE_MAX when the compiler cannot infer
    // the destination object's size. Keep that case bounded by the guest
    // address space and a practical formatting ceiling.
    const capacity: usize = if (object_size == std.math.maxInt(u32))
        @min(remaining.len, 1024 * 1024)
    else
        @min(remaining.len, object_size);
    var words: [24]u32 = @splat(0);
    var strings: [24][]const u8 = @splat("");
    self.collectStackFormatArguments(4, &words, &strings);
    self.writeFormatted(destination, capacity, format, &words, &strings);
}

pub fn handleSscanf(self: *Runtime) void {
    const source_address = self.importArg(0);
    const format_address = self.importArg(1);
    const source = self.cString(source_address);
    const format = self.cString(format_address);
    var destinations: [24]u32 = undefined;
    for (&destinations, 0..) |*destination, index| {
        destination.* = self.importArg(@intCast(index + 2));
    }
    const assignments = libc_scan.scan(
        source,
        format,
        &destinations,
        self.executor.mem.data,
        self.executor.mem.base,
    );
    self.sscanf_import_calls +|= 1;
    if (self.sscanf_import_calls <= 48) {
        const source_sample = source[0..@min(source.len, 160)];
        const format_sample = format[0..@min(format.len, 96)];
        std.debug.print(
            "MACHO_I386_SSCANF call={d} input=0x{X:0>8} format=0x{X:0>8} assignments={d} input_text='{s}' format_text='{s}' destinations=0x{X:0>8},0x{X:0>8},0x{X:0>8},0x{X:0>8}\n",
            .{ self.sscanf_import_calls, source_address, format_address, assignments, source_sample, format_sample, destinations[0], destinations[1], destinations[2], destinations[3] },
        );
    }
    self.executor.regs.eax = @bitCast(assignments);
}

pub fn handleCeil(self: *Runtime, kind: []const u8) void {
    const is_float = std.mem.eql(u8, kind, "ceilf");
    const input = if (is_float)
        @as(f64, @floatCast(@as(f32, @bitCast(self.importArg(0)))))
    else
        @as(f64, @bitCast(@as(u64, self.importArg(0)) | (@as(u64, self.importArg(1)) << 32)));
    const rounded = @ceil(input);
    const result = if (is_float)
        @as(f64, @floatCast(@as(f32, @floatCast(rounded))))
    else
        rounded;
    self.pushX87Result(result);
}

pub fn handlePow(self: *Runtime) void {
    const base_bits = @as(u64, self.importArg(0)) | (@as(u64, self.importArg(1)) << 32);
    const exponent_bits = @as(u64, self.importArg(2)) | (@as(u64, self.importArg(3)) << 32);
    const base: f64 = @bitCast(base_bits);
    const exponent: f64 = @bitCast(exponent_bits);
    self.pushX87Result(std.math.pow(f64, base, exponent));
}

pub fn handleLdexp(self: *Runtime) void {
    const value_bits = @as(u64, self.importArg(0)) | (@as(u64, self.importArg(1)) << 32);
    const value: f64 = @bitCast(value_bits);
    const exponent: i32 = @bitCast(self.importArg(2));
    self.pushX87Result(std.math.ldexp(value, exponent));
}

pub fn pushX87Result(self: *Runtime, result: f64) void {
    pushX87Value(&self.executor.regs.fpu, result);
}

pub fn pushX87Value(fpu: anytype, result: f64) void {
    const top_index: u3 = @truncate(fpu.x87_top);
    const next_index = top_index -% 1;
    const shift: u4 = @as(u4, next_index) * 2;
    const tag: u16 = if (result == 0.0) 1 else if (std.math.isFinite(result)) 0 else 2;
    fpu.x87_stack[next_index] = result;
    fpu.tag = (fpu.tag & ~(@as(u16, 3) << shift)) | (tag << shift);
    fpu.x87_top = next_index;
    fpu.status = (fpu.status & ~@as(u16, 0x3800)) | (@as(u16, next_index) << 11);
}

pub fn handleStat(self: *Runtime) void {
    const requested = self.cString(self.importArg(0));
    const guest_stat = self.importArg(1);
    const target = self.guestSlice(guest_stat, 108) orelse {
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    };
    @memset(target, 0);

    const host_path = self.resolveGuestFilePath(requested) catch {
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    };
    defer self.allocator.free(host_path);
    const info = std.Io.Dir.cwd().statFile(self.io, host_path, .{}) catch {
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    };

    // Darwin's 32-bit stat$INODE64 layout: st_mode is at byte 4 and
    // st_size at byte 60. The filesystem dylib reads these fields when
    // deciding whether paths and packed archives exist.
    const mode: u16 = switch (info.kind) {
        .directory => 0o040000 | 0o555,
        .file => 0o100000 | 0o444,
        .sym_link => 0o120000 | 0o777,
        .block_device => 0o060000 | 0o600,
        .character_device => 0o020000 | 0o600,
        .named_pipe => 0o010000 | 0o600,
        .unix_domain_socket => 0o140000 | 0o600,
        else => 0,
    };
    std.mem.writeInt(u16, target[4..6], mode, .little);
    std.mem.writeInt(u16, target[6..8], 1, .little); // st_nlink
    std.mem.writeInt(u64, target[8..16], @intCast(info.inode), .little);
    std.mem.writeInt(u64, target[60..68], info.size, .little);
    std.mem.writeInt(u64, target[68..76], (info.size + 511) / 512, .little);
    std.mem.writeInt(u32, target[76..80], info.block_size, .little);
    self.executor.regs.eax = 0;
}

pub fn resolveGuestFilePath(self: *Runtime, requested_path: []const u8) ![]u8 {
    if (requested_path.len == 0) return error.EmptyGuestPath;
    const normalized = try self.allocator.dupe(u8, requested_path);
    defer self.allocator.free(normalized);
    for (normalized) |*byte| if (byte.* == '\\') {
        byte.* = '/';
    };
    const resolved = if (std.fs.path.isAbsolute(normalized))
        try std.fs.path.resolve(self.allocator, &.{normalized})
    else
        try std.fs.path.resolve(self.allocator, &.{ self.executable_directory, normalized });
    errdefer self.allocator.free(resolved);
    if (!isWithinDirectory(self.executable_directory, resolved)) return error.GuestPathOutsideApplication;
    return resolved;
}

pub fn handleStringCopy(self: *Runtime, kind: []const u8) void {
    const destination = self.importArg(0);
    const source = self.cString(self.importArg(1));
    if (std.mem.eql(u8, kind, "strcpy")) {
        const target = self.guestSlice(destination, source.len + 1) orelse {
            self.executor.regs.eax = 0;
            return;
        };
        @memcpy(target[0..source.len], source);
        target[source.len] = 0;
    } else if (std.mem.eql(u8, kind, "strncpy")) {
        const count: usize = self.importArg(2);
        const target = self.guestSlice(destination, count) orelse {
            self.executor.regs.eax = 0;
            return;
        };
        const copied = @min(count, source.len);
        @memcpy(target[0..copied], source[0..copied]);
        if (count > copied) @memset(target[copied..count], 0);
    } else {
        const current = self.cString(destination).len;
        const count: usize = if (std.mem.eql(u8, kind, "strncat")) @min(self.importArg(2), source.len) else source.len;
        const needed = std.math.add(usize, std.math.add(usize, current, count) catch {
            self.executor.regs.eax = 0;
            return;
        }, 1) catch {
            self.executor.regs.eax = 0;
            return;
        };
        const target = self.guestSlice(destination, needed) orelse {
            self.executor.regs.eax = 0;
            return;
        };
        @memcpy(target[current .. current + count], source[0..count]);
        target[current + count] = 0;
    }
    self.executor.regs.eax = destination;
}

pub fn handleCheckedStringCopy(self: *Runtime, kind: []const u8) void {
    const destination = self.importArg(0);
    const source = self.cString(self.importArg(1));
    const operation: CheckedStringOperation = if (std.mem.eql(u8, kind, "strcpy_chk")) .copy else if (std.mem.eql(u8, kind, "strncpy_chk")) .copy_n else if (std.mem.eql(u8, kind, "strcat_chk")) .append else .append_n;
    const is_n = operation == .copy_n or operation == .append_n;
    const capacity_arg: u32 = if (is_n) 3 else 2;
    const object_size: usize = self.importArg(capacity_arg);
    const requested: ?usize = if (is_n) self.importArg(2) else null;

    // Darwin fortified libc uses SIZE_MAX when compile-time object size is
    // unknown. Honor the call, but keep it bounded to Rosette's guest
    // address space rather than treating that sentinel as a 4 GiB span.
    const target = (if (object_size == @as(usize, std.math.maxInt(u32)))
        self.guestRemainingSlice(destination)
    else
        self.guestSlice(destination, object_size)) orelse {
        self.failFortifiedStringCall(kind, object_size, "destination-range-invalid");
        return;
    };
    checkedStringCopy(target, source, operation, requested) catch |err| {
        self.failFortifiedStringCall(kind, object_size, @errorName(err));
        return;
    };
    self.executor.regs.eax = destination;
}

pub fn failFortifiedStringCall(self: *Runtime, kind: []const u8, capacity: usize, reason: []const u8) void {
    std.debug.print(
        "MACHO_I386_FORTIFY operation={s} object_size={d} result=guest-abort reason={s}\n",
        .{ kind, capacity, reason },
    );
    self.setErrorFmt("fortified string operation {s} failed: {s}", .{ kind, reason });
    // __*_chk terminates the guest on an undersized or invalid destination.
    // Keep that failure inside the emulated process; it must never abort the
    // Rosette host.
    self.executor.terminate(134);
}

pub fn handleStringSearch(self: *Runtime, kind: []const u8) void {
    const address = self.importArg(0);
    const source = self.cString(address);
    const needle = @as(u8, @truncate(self.importArg(1)));
    if (std.mem.eql(u8, kind, "strchr")) {
        self.executor.regs.eax = if (std.mem.indexOfScalar(u8, source, needle)) |offset| address + @as(u32, @intCast(offset)) else 0;
        return;
    }
    self.executor.regs.eax = if (std.mem.lastIndexOfScalar(u8, source, needle)) |offset| address + @as(u32, @intCast(offset)) else 0;
}

pub fn handleGetenv(self: *Runtime) void {
    const key = self.cString(self.importArg(0));
    if (!isGuestEnvironmentKey(key)) {
        self.executor.regs.eax = 0;
        return;
    }
    const key_z = self.allocator.dupeZ(u8, key) catch {
        self.executor.regs.eax = 0;
        return;
    };
    defer self.allocator.free(key_z);
    const host_value = std.c.getenv(key_z) orelse {
        self.executor.regs.eax = 0;
        return;
    };
    self.executor.regs.eax = self.guestStringAddress(std.mem.span(host_value)) orelse 0;
}

pub fn handleGettimeofday(self: *Runtime) void {
    const destination = self.importArg(0);
    const output = self.guestSlice(destination, 8) orelse {
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    };
    var host_time = HostTimeval{ .seconds = 0, .microseconds = 0 };
    if (gettimeofday(&host_time, null) != 0) {
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    }
    std.mem.writeInt(u32, output[0..4], @truncate(@as(u64, @bitCast(host_time.seconds))), .little);
    std.mem.writeInt(u32, output[4..8], @truncate(@as(u64, @bitCast(host_time.microseconds))), .little);
    self.executor.regs.eax = 0;
}

pub fn handleTime(self: *Runtime) void {
    var host_time = HostTimeval{ .seconds = 0, .microseconds = 0 };
    if (gettimeofday(&host_time, null) != 0) {
        self.executor.regs.eax = std.math.maxInt(u32);
        self.executor.regs.edx = std.math.maxInt(u32);
        return;
    }
    const seconds: u64 = @bitCast(host_time.seconds);
    const destination = self.importArg(0);
    if (destination != 0) {
        const output = self.guestSlice(destination, 8) orelse {
            self.executor.regs.eax = std.math.maxInt(u32);
            self.executor.regs.edx = std.math.maxInt(u32);
            return;
        };
        std.mem.writeInt(u64, output[0..8], seconds, .little);
    }
    self.executor.regs.eax = @truncate(seconds);
    self.executor.regs.edx = @truncate(seconds >> 32);
}

pub fn handleCalloc(self: *Runtime) void {
    const count = self.importArg(0);
    const size = self.importArg(1);
    const total = std.math.mul(u32, count, size) catch {
        self.executor.regs.eax = 0;
        return;
    };
    self.executor.regs.eax = self.allocateGuestTracked(total) orelse 0;
}

pub fn handleRealloc(self: *Runtime) void {
    const old_address = self.importArg(0);
    const new_size = self.importArg(1);
    if (old_address == 0) {
        self.executor.regs.eax = self.allocateGuestTracked(new_size) orelse 0;
        return;
    }
    if (new_size == 0) {
        self.forgetGuestAllocation(old_address);
        self.executor.regs.eax = 0;
        return;
    }

    const old_size = self.guestAllocationSize(old_address) orelse {
        if (self.diagnostics.enabled) std.debug.print(
            "MACHO_I386_ALLOC realloc rejected untracked pointer=0x{X:0>8} size={d}\n",
            .{ old_address, new_size },
        );
        self.executor.regs.eax = 0;
        return;
    };
    const new_address = self.allocateGuestTracked(new_size) orelse {
        self.executor.regs.eax = 0;
        return;
    };

    const count = @min(old_size, new_size);
    if (count != 0) {
        const old = self.guestSlice(old_address, count) orelse {
            self.forgetGuestAllocation(new_address);
            self.executor.regs.eax = 0;
            return;
        };
        const target = self.guestSlice(new_address, count) orelse {
            self.forgetGuestAllocation(new_address);
            self.executor.regs.eax = 0;
            return;
        };
        const count_u32: u32 = @intCast(count);
        if (new_address < old_address or new_address >= old_address +| count_u32) {
            @memcpy(target, old);
        } else {
            std.mem.copyBackwards(u8, target, old);
        }
    }
    self.forgetGuestAllocation(old_address);
    self.executor.regs.eax = new_address;
}

pub fn handleSnprintf(self: *Runtime) void {
    const destination = self.importArg(0);
    const capacity: usize = self.importArg(1);
    const format = self.cString(self.importArg(2));
    var words: [24]u32 = @splat(0);
    var strings: [24][]const u8 = @splat("");
    self.collectStackFormatArguments(3, &words, &strings);
    self.writeFormatted(destination, capacity, format, &words, &strings);
}

pub fn handleVsnprintf(self: *Runtime, kind: []const u8) void {
    const destination = self.importArg(0);
    const capacity: usize = self.importArg(1);
    const is_checked = std.mem.eql(u8, kind, "vsnprintf_chk");
    const format_index: u32 = if (is_checked) 4 else 2;
    const va_list_index: u32 = if (is_checked) 5 else 3;
    const object_size: usize = if (is_checked) self.importArg(3) else 0;
    const format = self.cString(self.importArg(format_index));
    const effective_capacity = if (object_size != 0) @min(capacity, object_size) else capacity;
    const va_list = self.importArg(va_list_index);
    var words: [24]u32 = @splat(0);
    var strings: [24][]const u8 = @splat("");
    self.collectVaFormatArguments(va_list, &words, &strings);
    self.writeFormatted(destination, effective_capacity, format, &words, &strings);
}

pub fn collectStackFormatArguments(self: *Runtime, first: u32, words: *[24]u32, strings: *[24][]const u8) void {
    for (words, 0..) |*slot, index| {
        const stack_index = first + @as(u32, @intCast(index));
        const address = std.math.add(u32, self.executor.regs.esp, stack_index * 4) catch return;
        if (self.guestSlice(address, 4) == null) return;
        slot.* = self.executor.mem.read32(address);
        strings[index] = self.cString(slot.*);
    }
}

pub fn collectVaFormatArguments(self: *Runtime, va_list: u32, words: *[24]u32, strings: *[24][]const u8) void {
    for (words, 0..) |*slot, index| {
        const offset = std.math.mul(u32, @intCast(index), 4) catch return;
        const address = std.math.add(u32, va_list, offset) catch return;
        if (self.guestSlice(address, 4) == null) return;
        slot.* = self.executor.mem.read32(address);
        strings[index] = self.cString(slot.*);
    }
}

pub fn writeFormatted(self: *Runtime, destination: u32, capacity: usize, format: []const u8, words: []const u32, strings: []const []const u8) void {
    var empty: [0]u8 = .{};
    const target: []u8 = if (capacity == 0) empty[0..] else self.guestSlice(destination, capacity) orelse {
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    };
    const result = libc_format.format(target, format, words, strings);
    self.executor.regs.eax = @truncate(result.required);
}

pub fn handleFputs(self: *Runtime) void {
    const text = self.cString(self.importArg(0));
    const stream = self.importArg(1);
    if (stream == 1 or stream == 2) {
        std.debug.print("MACHO_I386_GUEST_OUTPUT stream={d} {s}", .{ stream, text });
    } else if (self.files.write(stream, text, 1, text.len) == null) {
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    }
    self.executor.regs.eax = 0;
}

pub fn handlePrintf(self: *Runtime, kind: []const u8) void {
    const is_fprintf = std.mem.eql(u8, kind, "fprintf");
    const stream = if (is_fprintf) self.importArg(0) else 2;
    const format_index: u32 = if (is_fprintf) 1 else 0;
    const format = self.cString(self.importArg(format_index));
    var words: [24]u32 = @splat(0);
    var strings: [24][]const u8 = @splat("");
    self.collectStackFormatArguments(format_index + 1, &words, &strings);
    var output: [8192]u8 = undefined;
    const result = libc_format.format(&output, format, &words, &strings);
    const text = output[0..result.written];
    if (stream == 1 or stream == 2) {
        std.debug.print("MACHO_I386_GUEST_OUTPUT stream={d} {s}", .{ stream, text });
    } else if (self.files.write(stream, text, 1, text.len) == null) {
        self.executor.regs.eax = std.math.maxInt(u32);
        return;
    }
    self.executor.regs.eax = @truncate(result.required);
}
