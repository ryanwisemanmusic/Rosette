//! Bounded, application-local PE32 dependency loader for the raw x86 runner.
//!
//! This is intentionally separate from YukiLeopard's arbitrary-DLL worker.
//! LoadLibrary requests can map only a DLL beneath the selected executable's
//! directory, and imported capabilities are admitted only when the PE32 guest
//! has a corresponding contained Win32 thunk. The general in-process DLL
//! execution gate remains closed.

const std = @import("std");
const x86_asm = @import("x86_asm");
const Executor = x86_asm.instruction_operations.Executor;
const ModuleApi = Executor.ModuleApi;
const execution_engine = x86_asm.execution_engine;
const win32_thunks = x86_asm.win32_thunks;
const parser = @import("pe_parser.zig");
const imports = @import("imports/imports.zig");
const image_loader = @import("pe32_image_loader.zig");
const tls_runtime = @import("pe32_tls_runtime.zig");
const fmt = @import("pe_format.zig");
const clickteam_formatted_text = @import("dll_clickteam_formattedtext");

const max_file_bytes: std.Io.Limit = .limited(128 * 1024 * 1024);
const max_guest_path = 260;
const max_imports = 1024;
const max_export_names = 16 * 1024;
// Keep the application-local DLL arena above the bounded PE32 process heap.
// The shared boundary is also used by heap/runtime.zig to reject allocations
// before they can overlap mapped modules.
pub const module_arena_start: u32 = x86_asm.win32_thunks.pe32_guest_heap_limit;
const module_arena_size: u32 = 0x0200_0000;
const module_allocation_granularity: u32 = 0x0001_0000;
// DLLs share one bounded 32 MiB arena before the PE32 VirtualAlloc region.
// Variable-sized, 64 KiB-aligned reservations let installers load many small
// plugins without wasting a full 8 MiB slot on each one.
const max_modules = 32;
const module_arena_end: u32 = module_arena_start + module_arena_size;
const dll_entry_return: u32 = 0xFFFF_FE00;
const status_dll_init_failed: u32 = 0xC000_0142;
const coff_image_file_dll: u16 = 0x2000;
const data_dir_delay_import: usize = 13;

const ResolvedImport = struct {
    address: u32,
    value: u32,
};

fn formattedTextDiagnosticGetRunInfoThunk(executor: *Executor) void {
    clickteam_formatted_text.diagnosticGetRunInfo(executor);
}

pub fn requiredGuestMemory(base: u32) u32 {
    return if (base < module_arena_end) module_arena_end - base else 0;
}

test "application DLL arena stops before the PE32 virtual allocation arena" {
    try std.testing.expectEqual(@as(u32, 0x0B00_0000), module_arena_end);
    try std.testing.expectEqual(@as(u32, 0), requiredGuestMemory(module_arena_end));
    try std.testing.expect(module_arena_end <= 0x0B00_0000);
}

const Module = struct {
    base: u32,
    references: u32 = 1,
    path: []u8,
    guest_path: []u8,
    name: []u8,
    image: parser.Image,
    import_directory: imports.ImportDirectory,

    fn deinit(self: *Module, allocator: std.mem.Allocator) void {
        self.import_directory.deinit(allocator);
        allocator.free(self.image.sections);
        allocator.free(self.path);
        allocator.free(self.guest_path);
        allocator.free(self.name);
        self.* = undefined;
    }
};

fn isLegacyUninstallModuleAlias(handle: u32, module_name: []const u8) bool {
    return handle == 1 and std.ascii.eqlIgnoreCase(std.fs.path.basename(module_name), "uninstall.dll");
}

test "small legacy module token is limited to the app-local uninstall module" {
    try std.testing.expect(isLegacyUninstallModuleAlias(1, "uninstall.dll"));
    try std.testing.expect(isLegacyUninstallModuleAlias(1, "C:/Windows/Temp/is-test/uninstall.dll"));
    try std.testing.expect(!isLegacyUninstallModuleAlias(1, "innocallback.dll"));
    try std.testing.expect(!isLegacyUninstallModuleAlias(0x0A00_0000, "uninstall.dll"));
}

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    executable_path: []const u8,
    /// Root used by the PE32 file bridge for private Windows temp paths.
    /// App-local DLL lookup still uses the executable's own directory.
    file_sandbox_root: ?[]const u8 = null,
    modules: [max_modules]?Module = [_]?Module{null} ** max_modules,
    next_slot: usize = 0,
    /// Static TLS slot zero is reserved for the primary image.
    next_static_tls_index: u32 = 1,
    next_module_base: u32 = module_arena_start,
    loading_paths: [max_modules]?[]const u8 = [_]?[]const u8{null} ** max_modules,
    loading_count: usize = 0,
    /// Some PE32 installer script runtimes retain the uninstall-support DLL
    /// as a one-based resource token rather than the HMODULE returned by the
    /// loader. Keep this compatibility alias tied to that exact app-local DLL.
    legacy_uninstall_module_alias: u32 = 0,
    formatted_text_probe_references: u32 = 0,
    formatted_text_probe_path: ?[]u8 = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, executable_path: []const u8) Runtime {
        return .{ .allocator = allocator, .io = io, .executable_path = executable_path };
    }

    pub fn initWithFileSandboxRoot(
        allocator: std.mem.Allocator,
        io: std.Io,
        executable_path: []const u8,
        file_sandbox_root: []const u8,
    ) Runtime {
        return .{
            .allocator = allocator,
            .io = io,
            .executable_path = executable_path,
            .file_sandbox_root = file_sandbox_root,
        };
    }

    pub fn deinit(self: *Runtime) void {
        for (&self.modules) |*slot| {
            if (slot.*) |*module| module.deinit(self.allocator);
            slot.* = null;
        }
        if (self.formatted_text_probe_path) |path| self.allocator.free(path);
        self.formatted_text_probe_path = null;
    }

    pub fn moduleApi(context: *anyopaque, executor: *Executor, api: ModuleApi, arg0: u32, arg1: u32) u32 {
        const self: *Runtime = @ptrCast(@alignCast(context));
        const result = switch (api) {
            .load_library_a => self.loadLibraryA(executor, arg0),
            .load_library_w => self.loadLibraryW(executor, arg0),
            .load_library_ex_a => self.loadLibraryExA(executor, arg0, arg1),
            .load_library_ex_w => self.loadLibraryExW(executor, arg0, arg1),
            .free_library => self.freeLibrary(executor, arg0),
            .get_proc_address => self.getProcAddress(executor, arg0, arg1),
            .get_module_handle_a => self.getModuleHandleA(executor, arg0),
            .get_module_handle_w => self.getModuleHandleW(executor, arg0),
            .get_module_handle_ex_w => self.getModuleHandleExW(executor, arg0, arg1),
        };
        if (moduleTraceEnabled()) {
            std.debug.print(
                "PE32_MODULE_API api={s} arg0=0x{X:0>8} arg1=0x{X:0>8} result=0x{X:0>8} eip=0x{X:0>8}\n",
                .{ @tagName(api), arg0, arg1, result, executor.regs.eip },
            );
        }
        return result;
    }

    pub fn lookupModulePath(context: *anyopaque, module_handle: u32) ?[]const u8 {
        const self: *Runtime = @ptrCast(@alignCast(context));
        const resolved_handle = if (module_handle == 1 and self.legacy_uninstall_module_alias != 0)
            self.legacy_uninstall_module_alias
        else
            module_handle;
        for (self.modules) |maybe_module| {
            const module = maybe_module orelse continue;
            if (module.base == resolved_handle) return module.guest_path;
        }
        if (resolved_handle == clickteam_formatted_text.diagnostic_handle) {
            return self.formatted_text_probe_path;
        }
        return null;
    }

    fn loadLibraryA(self: *Runtime, executor: *Executor, address: u32) u32 {
        const path = readGuestAnsi(executor, address) orelse {
            executor.win32_last_error = 87; // ERROR_INVALID_PARAMETER
            return 0;
        };
        return self.loadLibrary(executor, path) catch |err| {
            executor.win32_last_error = errorCode(err);
            std.log.warn("PE32 module loader refused LoadLibraryA path='{s}' reason={s}", .{ path, @errorName(err) });
            return 0;
        };
    }

    fn loadLibraryW(self: *Runtime, executor: *Executor, address: u32) u32 {
        const path = readGuestWideAscii(self.allocator, executor, address) orelse {
            executor.win32_last_error = 87;
            if (moduleTraceEnabled()) std.debug.print(
                "PE32_MODULE_LOAD_INVALID encoding=utf16 address=0x{X:0>8} eip=0x{X:0>8}\n",
                .{ address, executor.regs.eip },
            );
            return 0;
        };
        defer self.allocator.free(path);
        if (moduleTraceEnabled()) std.debug.print("PE32_MODULE_LOAD_REQUEST path={s} eip=0x{X:0>8}\n", .{ path, executor.regs.eip });
        return self.loadLibrary(executor, path) catch |err| {
            executor.win32_last_error = errorCode(err);
            std.log.warn("PE32 module loader refused LoadLibraryW path='{s}' reason={s}", .{ path, @errorName(err) });
            return 0;
        };
    }

    fn loadLibraryExW(self: *Runtime, executor: *Executor, address: u32, flags: u32) u32 {
        // LOAD_LIBRARY_SEARCH flags and data-file/image-resource modes need
        // distinct dependency and mapping semantics. Support the zero-flag
        // case through the normal application-local loader, and virtualize a
        // known Windows system module for the two search modes below. No host
        // DLL path is ever consulted.
        if (flags == 0) return self.loadLibraryW(executor, address);

        const path = readGuestWideAscii(self.allocator, executor, address) orelse {
            executor.win32_last_error = 87; // ERROR_INVALID_PARAMETER
            return 0;
        };
        defer self.allocator.free(path);
        if (flags == 0x0000_0008 or flags == 0x0000_0800) { // LOAD_WITH_ALTERED_SEARCH_PATH or LOAD_LIBRARY_SEARCH_SYSTEM32
            if (systemModuleHandle(path)) |handle| {
                executor.win32_last_error = 0;
                return handle;
            }
        }
        executor.win32_last_error = 50; // ERROR_NOT_SUPPORTED
        std.log.warn("PE32 LoadLibraryExW refused path='{s}' flags=0x{X}", .{ path, flags });
        return 0;
    }

    fn loadLibraryExA(self: *Runtime, executor: *Executor, address: u32, flags: u32) u32 {
        if (flags == 0) return self.loadLibraryA(executor, address);
        const path = readGuestAnsi(executor, address) orelse {
            executor.win32_last_error = 87;
            return 0;
        };
        if (flags == 0x0000_0008 or flags == 0x0000_0800) {
            if (systemModuleHandle(path)) |handle| {
                executor.win32_last_error = 0;
                return handle;
            }
        }
        executor.win32_last_error = 50;
        std.log.warn("PE32 LoadLibraryExA refused path='{s}' flags=0x{X}", .{ path, flags });
        return 0;
    }

    fn loadLibrary(self: *Runtime, executor: *Executor, raw_path: []const u8) !u32 {
        if (raw_path.len == 0) return error.EmptyModulePath;
        if (systemModuleHandle(raw_path)) |handle| {
            if (moduleTraceEnabled()) std.debug.print("PE32_MODULE_SYSTEM name={s} requested={s} handle=0x{X:0>8}\n", .{
                syntheticSystemModuleName(handle) orelse "?",
                raw_path,
                handle,
            });
            return handle;
        }

        const normalized = try normalizeWindowsPath(self.allocator, raw_path);
        defer self.allocator.free(normalized);
        const mapped_temp = try mapInstallerTempModulePath(self.allocator, normalized);
        defer if (mapped_temp) |mapped| self.allocator.free(mapped);
        const path_is_absolute = std.fs.path.isAbsolute(normalized) and mapped_temp == null;
        if (normalized.len == 0 or (isDriveQualifiedPath(normalized) and mapped_temp == null) or
            std.mem.startsWith(u8, normalized, "//")) return error.ModulePathOutsideApplication;
        if (!path_is_absolute) {
            const checked_path = if (mapped_temp) |mapped| mapped else normalized;
            var components = std.mem.splitScalar(u8, checked_path, '/');
            while (components.next()) |component| {
                if (std.mem.eql(u8, component, "..")) return error.ModulePathOutsideApplication;
            }
        }

        const parent_dir = self.moduleSearchRoot(mapped_temp != null);
        const relative_path = if (mapped_temp) |mapped| mapped else normalized;
        const joined = if (path_is_absolute)
            try self.allocator.dupe(u8, normalized)
        else
            try std.fs.path.join(self.allocator, &.{ parent_dir, relative_path });
        defer self.allocator.free(joined);
        const resolved_path = try std.fs.path.resolve(self.allocator, &.{joined});
        defer self.allocator.free(resolved_path);
        const parent_real = try realpathAlloc(self.allocator, parent_dir);
        defer self.allocator.free(parent_real);
        const is_formatted_text_probe = clickteam_formatted_text.emptyModuleProbeEnabled() and
            clickteam_formatted_text.matchesModulesPath(resolved_path);
        if (is_formatted_text_probe) {
            const requested_parent = std.fs.path.dirname(resolved_path) orelse return error.ModulePathOutsideApplication;
            const requested_parent_real = try realpathAlloc(self.allocator, requested_parent);
            defer self.allocator.free(requested_parent_real);
            if (!canonicalPathIsWithin(parent_real, requested_parent_real)) return error.ModulePathOutsideApplication;
        }
        const target_real = realpathAlloc(self.allocator, resolved_path) catch |err| {
            if (is_formatted_text_probe and err == error.HostPathNotFound) {
                return self.loadEmptyFormattedTextProbe(executor, normalized);
            }
            return err;
        };
        defer self.allocator.free(target_real);
        if (!canonicalPathIsWithin(parent_real, target_real)) return error.ModulePathOutsideApplication;

        const target_name = std.fs.path.basename(target_real);
        for (&self.modules) |*slot| {
            if (slot.*) |*module| {
                if (std.ascii.eqlIgnoreCase(module.name, target_name)) {
                    module.references +|= 1;
                    executor.win32_last_error = 0;
                    return module.base;
                }
            }
        }
        if (self.loading_count >= self.loading_paths.len) return error.ModuleDependencyDepthExceeded;
        for (self.loading_paths[0..self.loading_count]) |loading_path| {
            if (loading_path) |path| {
                if (std.ascii.eqlIgnoreCase(path, target_real)) return error.ModuleDependencyCycleUnsupported;
            }
        }
        if (self.next_slot >= self.modules.len) return error.ModuleLimitReached;

        self.loading_paths[self.loading_count] = target_real;
        self.loading_count += 1;
        defer {
            self.loading_count -= 1;
            self.loading_paths[self.loading_count] = null;
        }

        const bytes = try std.Io.Dir.cwd().readFileAlloc(self.io, target_real, self.allocator, max_file_bytes);
        defer self.allocator.free(bytes);

        var image = try parser.parse(self.allocator, bytes);
        errdefer self.allocator.free(image.sections);
        try validateModuleImage(&image);
        const reserved_size = std.mem.alignForward(u32, image.size_of_image, module_allocation_granularity);
        const allocation_end = std.math.add(u32, self.next_module_base, reserved_size) catch return error.ModuleArenaExhausted;
        if (allocation_end > module_arena_end) return error.ModuleArenaExhausted;
        const base = self.next_module_base;
        var import_directory = try imports.parseImportDirectory(self.allocator, bytes, &image);
        errdefer import_directory.deinit(self.allocator);

        if (import_directory.descriptors.len > max_imports) return error.ModuleImportLimitExceeded;
        // Reserve the parent's address range before recursively loading its
        // app-local dependencies, so children cannot map over this image.
        const slot_index = self.next_slot;
        self.next_slot += 1;
        self.next_module_base = allocation_end;

        var resolved_import_values: [max_imports]ResolvedImport = undefined;
        var resolved_import_count: usize = 0;
        var direct_imports: [max_imports]bool = [_]bool{false} ** max_imports;
        var attempted_dependencies: [max_imports][]const u8 = undefined;
        var attempted_dependency_count: usize = 0;
        var missing_count: usize = 0;
        var first_missing: ?imports.ImportDescriptor = null;
        for (import_directory.descriptors, 0..) |descriptor, import_index| {
            const name = descriptor.canonicalFunctionName();
            if (std.ascii.eqlIgnoreCase(descriptor.dll_name, "msvcrt.dll") and isKnownMsvcrtDataImport(name)) {
                const iat_address = base + descriptor.iat_rva;
                if (!win32_thunks.msvcrt_thunks.resolveDataImport(executor, name, iat_address)) return error.ModuleDataImportFailed;
                resolved_import_values[resolved_import_count] = .{ .address = iat_address, .value = executor.mem.read32(iat_address) };
                resolved_import_count += 1;
                direct_imports[import_index] = true;
                continue;
            }
            if (self.resolveLoadedModuleImport(executor, descriptor)) |address| {
                const iat_address = base + descriptor.iat_rva;
                resolved_import_values[resolved_import_count] = .{ .address = iat_address, .value = address };
                resolved_import_count += 1;
                direct_imports[import_index] = true;
                if (moduleTraceEnabled()) std.debug.print(
                    "PE32_MODULE_IMPORT_BIND dll={s} function={s} address=0x{X:0>8} source=loaded-module\n",
                    .{ descriptor.dll_name, name, address },
                );
                continue;
            }

            // An already loaded provider owns this binding. Resolve it before
            // consulting the process-wide thunk table so another DLL's
            // same-named fallback cannot shadow the provider's real export.
            if (executor.import_table.contains(name)) continue;

            // Windows DLL imports use the registered API thunks above. Other
            // dependencies are searched beside the importing image, matching
            // the application-local DLL layout used by Clickteam extensions.
            // The normal loader path still enforces executable-root containment.
            if (systemModuleHandle(descriptor.dll_name) == null and
                std.fs.path.basename(descriptor.dll_name).len != 0 and
                std.mem.indexOfAny(u8, descriptor.dll_name, "/\\") == null)
            {
                var already_attempted = false;
                for (attempted_dependencies[0..attempted_dependency_count]) |attempted| {
                    if (std.ascii.eqlIgnoreCase(attempted, descriptor.dll_name)) {
                        already_attempted = true;
                        break;
                    }
                }
                if (!already_attempted) {
                    attempted_dependencies[attempted_dependency_count] = descriptor.dll_name;
                    attempted_dependency_count += 1;
                    if (std.fs.path.dirname(target_real)) |module_directory| {
                        const dependency_path = try std.fs.path.join(self.allocator, &.{ module_directory, descriptor.dll_name });
                        defer self.allocator.free(dependency_path);
                        _ = self.loadLibrary(executor, dependency_path) catch |dependency_error| blk: {
                            if (moduleTraceEnabled()) std.debug.print(
                                "PE32_MODULE_DEPENDENCY_FAILED parent={s} dependency={s} reason={s}\n",
                                .{ target_name, descriptor.dll_name, @errorName(dependency_error) },
                            );
                            break :blk 0;
                        };
                    }
                }
                if (self.resolveLoadedModuleImport(executor, descriptor)) |address| {
                    const iat_address = base + descriptor.iat_rva;
                    resolved_import_values[resolved_import_count] = .{ .address = iat_address, .value = address };
                    resolved_import_count += 1;
                    direct_imports[import_index] = true;
                    if (moduleTraceEnabled()) std.debug.print(
                        "PE32_MODULE_IMPORT_BIND dll={s} function={s} address=0x{X:0>8} source=application-dependency\n",
                        .{ descriptor.dll_name, name, address },
                    );
                    continue;
                }
            }

            missing_count += 1;
            if (first_missing == null) first_missing = descriptor;
        }
        if (missing_count != 0) {
            const first = first_missing.?;
            std.log.warn("PE32 module loader found {d} unresolved imports; first={s}!{s}", .{
                missing_count,
                first.dll_name,
                first.canonicalFunctionName(),
            });
            if (moduleTraceEnabled()) {
                for (import_directory.descriptors) |descriptor| {
                    const name = descriptor.canonicalFunctionName();
                    if (std.ascii.eqlIgnoreCase(descriptor.dll_name, "msvcrt.dll") and isKnownMsvcrtDataImport(name)) continue;
                    if (executor.import_table.contains(name)) continue;
                    std.debug.print("PE32_MODULE_UNRESOLVED_IMPORT dll={s} function={s}\n", .{ descriptor.dll_name, name });
                }
            }
            return error.UnresolvedModuleImports;
        }

        const path_copy = try self.allocator.dupe(u8, target_real);
        errdefer self.allocator.free(path_copy);
        // Preserve the Windows path requested by the guest for module-name
        // APIs. Installer temp paths are virtualized under the selected app
        // directory on the host, but guests must still see C:\\Windows\\Temp.
        const guest_path_source = if (mapped_temp != null) normalized else resolved_path;
        const guest_path_copy = try self.allocator.dupe(u8, guest_path_source);
        errdefer self.allocator.free(guest_path_copy);
        const name_copy = try self.allocator.dupe(u8, target_name);
        errdefer self.allocator.free(name_copy);
        const mapped = image_loader.mapAtBase(executor, bytes, &image, base) catch |err| {
            return err;
        };
        const static_tls = try tls_runtime.initializeModule(executor, &image, mapped.base, self.next_static_tls_index);
        if (static_tls) |layout| {
            if (moduleTraceEnabled()) std.debug.print(
                "PE32_MODULE_STATIC_TLS name={s} index={d} block=0x{X:0>8} template_bytes={d} region_bytes={d}\n",
                .{ target_name, layout.module_index.?, layout.block.?, layout.template_size, layout.region_size },
            );
            self.next_static_tls_index += 1;
        }
        for (resolved_import_values[0..resolved_import_count]) |resolved_value| {
            executor.mem.write32(resolved_value.address, resolved_value.value);
        }
        for (import_directory.descriptors, 0..) |descriptor, import_index| {
            if (direct_imports[import_index]) continue;
            const iat_address = base + descriptor.iat_rva;
            execution_engine.addIatEntryForModule(executor, iat_address, descriptor.dll_name, descriptor.canonicalFunctionName());
        }

        const module = Module{
            .base = mapped.base,
            .path = path_copy,
            .guest_path = guest_path_copy,
            .name = name_copy,
            .image = image,
            .import_directory = import_directory,
        };
        self.modules[slot_index] = module;

        if (try tls_runtime.moduleCallbacks(executor, &self.modules[slot_index].?.image, mapped.base)) |callbacks| {
            if (moduleTraceEnabled()) std.debug.print(
                "PE32_MODULE_TLS_CALLBACKS name={s} count={d} array=0x{X:0>8}\n",
                .{ target_name, callbacks.count, callbacks.array_address },
            );
            if (!runTlsCallbacks(executor, mapped.base, callbacks, target_name)) {
                if (moduleTraceEnabled()) std.debug.print(
                    "PE32_MODULE_TLS_CALLBACKS_FAILED name={s} base=0x{X:0>8}\n",
                    .{ target_name, mapped.base },
                );
                executor.terminate(status_dll_init_failed);
                executor.win32_last_error = 1114; // ERROR_DLL_INIT_FAILED
                return 0;
            }
        }

        if (!runDllEntry(executor, mapped.base + image.entry_rva, mapped.base, target_name)) {
            executor.terminate(status_dll_init_failed);
            executor.win32_last_error = 1114; // ERROR_DLL_INIT_FAILED
            return 0;
        }
        executor.win32_last_error = 0;
        std.log.info("PE32 module loaded from application directory: name={s} base=0x{X:0>8} bytes={d}", .{
            target_name,
            base,
            image.size_of_image,
        });
        return base;
    }

    fn moduleSearchRoot(self: *const Runtime, mapped_installer_temp: bool) []const u8 {
        const executable_dir = std.fs.path.dirname(self.executable_path) orelse ".";
        return if (mapped_installer_temp) self.file_sandbox_root orelse executable_dir else executable_dir;
    }

    fn getModuleHandleA(self: *Runtime, executor: *Executor, address: u32) u32 {
        const name = readGuestAnsi(executor, address) orelse return 0;
        if (systemModuleHandle(name)) |handle| return handle;
        return self.findModuleByName(name) orelse 0;
    }

    fn getModuleHandleW(self: *Runtime, executor: *Executor, address: u32) u32 {
        const name = readGuestWideAscii(self.allocator, executor, address) orelse return 0;
        defer self.allocator.free(name);
        if (systemModuleHandle(name)) |handle| return handle;
        return self.findModuleByName(name) orelse 0;
    }

    fn getModuleHandleExW(self: *Runtime, executor: *Executor, name_or_address: u32, flags: u32) u32 {
        const handle = if ((flags & 0x0000_0004) != 0) blk: {
            // GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS changes the second
            // argument from a string pointer to an address inside the image.
            const address = name_or_address;
            const main_base = executor.pe32_main_module_base;
            if (main_base != 0 and address >= main_base and address - main_base < executor.pe32_main_module_size) {
                break :blk main_base;
            }
            for (self.modules) |maybe_module| {
                const module = maybe_module orelse continue;
                if (address >= module.base and address - module.base < module.image.size_of_image) break :blk module.base;
            }
            break :blk 0;
        } else blk: {
            const name = readGuestWideAscii(self.allocator, executor, name_or_address) orelse break :blk 0;
            defer self.allocator.free(name);
            if (systemModuleHandle(name)) |system_handle| break :blk system_handle;
            const requested_basename = std.fs.path.basename(name);
            const image_name = std.fs.path.basename(executor.pe32_image_path);
            if (executor.pe32_main_module_base != 0 and image_name.len != 0 and
                std.ascii.eqlIgnoreCase(requested_basename, image_name))
            {
                break :blk executor.pe32_main_module_base;
            }
            break :blk self.findModuleByName(name) orelse 0;
        };
        if (handle == 0) {
            executor.win32_last_error = 126; // ERROR_MOD_NOT_FOUND
            return 0;
        }
        // Mapped DLL images stay resident until process teardown. Track the
        // reference increase anyway so matching FreeLibrary calls see it.
        if ((flags & 0x0000_0002) == 0) {
            for (&self.modules) |*maybe_module| {
                const module = if (maybe_module.*) |*value| value else continue;
                if (module.base == handle) module.references +|= 1;
            }
            if (handle == clickteam_formatted_text.diagnostic_handle) self.formatted_text_probe_references +|= 1;
        }
        executor.win32_last_error = 0;
        return handle;
    }

    fn findModuleByName(self: *Runtime, name: []const u8) ?u32 {
        if (self.formatted_text_probe_path != null and clickteam_formatted_text.matchesModuleName(name)) {
            return clickteam_formatted_text.diagnostic_handle;
        }
        const basename = std.fs.path.basename(name);
        for (self.modules) |maybe_module| {
            const module = maybe_module orelse continue;
            if (std.ascii.eqlIgnoreCase(module.name, basename)) return module.base;
        }
        return null;
    }

    fn resolveLoadedModuleImport(
        self: *Runtime,
        executor: *Executor,
        descriptor: imports.ImportDescriptor,
    ) ?u32 {
        const requested_module = std.fs.path.basename(descriptor.dll_name);
        for (self.modules) |maybe_module| {
            const module = maybe_module orelse continue;
            if (!std.ascii.eqlIgnoreCase(module.name, requested_module)) continue;
            const export_rva = if (descriptor.ordinal) |ordinal|
                findExportByOrdinal(executor, module, ordinal)
            else
                findExportByName(executor, module, descriptor.canonicalFunctionName());
            const rva = export_rva orelse return null;
            const section = module.image.sectionForRva(rva) orelse return null;
            if (!section.isExecutable()) return null;
            return std.math.add(u32, module.base, rva) catch null;
        }
        return null;
    }

    fn freeLibrary(self: *Runtime, executor: *Executor, handle: u32) u32 {
        const resolved_handle = if (handle == 1 and self.legacy_uninstall_module_alias != 0)
            self.legacy_uninstall_module_alias
        else
            handle;
        for (&self.modules) |*slot| {
            const module = if (slot.*) |*value| value else continue;
            if (module.base != resolved_handle) continue;
            if (module.references != 0) module.references -= 1;
            // Keep the mapped image through process teardown so outstanding
            // function pointers and IAT entries remain valid.
            executor.win32_last_error = 0;
            return 1;
        }
        if (handle == clickteam_formatted_text.diagnostic_handle and self.formatted_text_probe_path != null) {
            if (self.formatted_text_probe_references != 0) self.formatted_text_probe_references -= 1;
            executor.win32_last_error = 0;
            return 1;
        }
        if (isSyntheticSystemHandle(handle)) {
            executor.win32_last_error = 0;
            return 1;
        }
        executor.win32_last_error = 6; // ERROR_INVALID_HANDLE
        return 0;
    }

    fn getProcAddress(self: *Runtime, executor: *Executor, module_handle: u32, procedure: u32) u32 {
        var resolved_handle = module_handle;
        const requested_name = if (procedure > 0xFFFF) readGuestAnsi(executor, procedure) else null;
        if (module_handle == clickteam_formatted_text.diagnostic_handle and self.formatted_text_probe_path != null) {
            const diagnostic_export = clickteam_formatted_text.resolveDiagnosticExport(requested_name);
            traceGetProcAddress(clickteam_formatted_text.dll_name, procedure, requested_name, diagnostic_export orelse 0);
            if (diagnostic_export) |address| {
                executor.win32_last_error = 0;
                if (moduleTraceEnabled()) std.debug.print(
                    "PE32_MODULE_EMPTY_PROBE_EXPORT dll={s} name={s} address=0x{X:0>8} ordinal=0x{X:0>4} eip=0x{X:0>8}\n",
                    .{ clickteam_formatted_text.dll_name, requested_name orelse "<ordinal>", address, procedure & 0xFFFF, executor.regs.eip },
                );
                return address;
            }
            if (moduleTraceEnabled()) std.debug.print(
                "PE32_MODULE_EMPTY_PROBE_EXPORT_MISSING dll={s} name={s} ordinal=0x{X:0>4} eip=0x{X:0>8}\n",
                .{ clickteam_formatted_text.dll_name, requested_name orelse "<ordinal>", procedure & 0xFFFF, executor.regs.eip },
            );
            executor.win32_last_error = 127; // ERROR_PROC_NOT_FOUND
            return 0;
        }
        if (module_handle == 1) {
            if (self.legacy_uninstall_module_alias != 0) {
                resolved_handle = self.legacy_uninstall_module_alias;
            } else if (requested_name) |name| {
                if (self.findModuleByName("uninstall.dll")) |uninstall_handle| {
                    for (self.modules) |maybe_module| {
                        const module = maybe_module orelse continue;
                        if (!isLegacyUninstallModuleAlias(module_handle, module.name)) continue;
                        const rva = findExportByName(executor, module, name) orelse continue;
                        const section = module.image.sectionForRva(rva) orelse continue;
                        if (!section.isExecutable()) continue;
                        self.legacy_uninstall_module_alias = uninstall_handle;
                        resolved_handle = uninstall_handle;
                        if (moduleTraceEnabled()) std.debug.print(
                            "PE32_MODULE_LEGACY_ALIAS token=0x{X:0>8} module={s} handle=0x{X:0>8} export={s}\n",
                            .{ module_handle, module.name, uninstall_handle, name },
                        );
                        break;
                    }
                }
            }
        }
        for (self.modules) |maybe_module| {
            const module = maybe_module orelse continue;
            if (module.base != resolved_handle) continue;
            const export_rva = if (procedure <= 0xFFFF)
                findExportByOrdinal(executor, module, @truncate(procedure))
            else blk: {
                const name = requested_name orelse return 0;
                break :blk findExportByName(executor, module, name);
            };
            const rva = export_rva orelse {
                traceGetProcAddress(module.name, procedure, requested_name, 0);
                return 0;
            };
            const section = module.image.sectionForRva(rva) orelse {
                traceGetProcAddress(module.name, procedure, requested_name, 0);
                return 0;
            };
            if (!section.isExecutable()) {
                traceGetProcAddress(module.name, procedure, requested_name, 0);
                return 0;
            }
            const address = module.base + rva;
            traceGetProcAddress(module.name, procedure, requested_name, address);
            return address;
        }
        // System-library handles use the runner's imported function thunks.
        if (isSyntheticSystemHandle(module_handle) and procedure > 0xFFFF) {
            const name = readGuestAnsi(executor, procedure) orelse return 0;
            const module_name = syntheticSystemModuleName(module_handle) orelse return 0;
            const result = execution_engine.lookupIatFunctionPointerForModule(executor, module_name, name) orelse
                execution_engine.lookupIatDirectFunctionPointerForModule(executor, module_name, name) orelse 0;
            traceGetProcAddress(module_name, procedure, name, result);
            return result;
        }
        traceGetProcAddress("<unknown-module>", procedure, requested_name, 0);
        if (moduleTraceEnabled()) {
            std.debug.print(
                "PE32_MODULE_GETPROC_UNKNOWN handle=0x{X:0>8} procedure=0x{X:0>8} name={s} " ++
                    "eip=0x{X:0>8} eax=0x{X:0>8} ebx=0x{X:0>8} ecx=0x{X:0>8} edx=0x{X:0>8} " ++
                    "esi=0x{X:0>8} edi=0x{X:0>8} esp=0x{X:0>8} ebp=0x{X:0>8}\n",
                .{
                    module_handle,
                    procedure,
                    requested_name orelse "<invalid-name>",
                    executor.regs.eip,
                    executor.regs.eax,
                    executor.regs.ebx,
                    executor.regs.ecx,
                    executor.regs.edx,
                    executor.regs.esi,
                    executor.regs.edi,
                    executor.regs.esp,
                    executor.regs.ebp,
                },
            );
            const stack_start = executor.regs.esp -| 16;
            const stack_end = @min(executor.regs.ebp +| 64, executor.regs.esp +| 256);
            var stack_address = stack_start;
            while (stack_address <= stack_end) : (stack_address +|= 4) {
                if (stack_address < executor.mem.base or
                    @as(u64, stack_address - executor.mem.base) + 4 > executor.mem.data.len) continue;
                const value = executor.mem.read32(stack_address);
                if (value == 1 or (value >= module_arena_start and value < module_arena_end and value % module_allocation_granularity == 0)) {
                    std.debug.print("PE32_MODULE_GETPROC_STACK address=0x{X:0>8} value=0x{X:0>8}\n", .{ stack_address, value });
                }
            }
            for (self.modules) |maybe_module| {
                const module = maybe_module orelse continue;
                std.debug.print("PE32_MODULE_GETPROC_LOADED name={s} handle=0x{X:0>8}\n", .{ module.name, module.base });
            }
        }
        return 0;
    }

    fn loadEmptyFormattedTextProbe(self: *Runtime, executor: *Executor, guest_path: []const u8) !u32 {
        if (self.formatted_text_probe_path == null) {
            self.formatted_text_probe_path = try self.allocator.dupe(u8, guest_path);
        }
        try executor.import_table.put(clickteam_formatted_text.get_run_info_name, formattedTextDiagnosticGetRunInfoThunk);
        execution_engine.addIatDirectTargetForModule(
            executor,
            clickteam_formatted_text.diagnostic_get_run_info_address,
            clickteam_formatted_text.dll_name,
            clickteam_formatted_text.get_run_info_name,
        );
        self.formatted_text_probe_references +|= 1;
        executor.win32_last_error = 0;
        if (moduleTraceEnabled()) std.debug.print(
            "PE32_MODULE_EMPTY_PROBE_LOAD dll={s} handle=0x{X:0>8} refs={d} guest_path={s}\n",
            .{ clickteam_formatted_text.dll_name, clickteam_formatted_text.diagnostic_handle, self.formatted_text_probe_references, guest_path },
        );
        return clickteam_formatted_text.diagnostic_handle;
    }
};

fn traceGetProcAddress(module_name: []const u8, procedure: u32, requested_name: ?[]const u8, result: u32) void {
    if (!moduleTraceEnabled()) return;
    if (procedure <= 0xFFFF) {
        std.debug.print("PE32_MODULE_GETPROC module={s} ordinal={d} result=0x{X:0>8}\n", .{ module_name, procedure, result });
    } else {
        std.debug.print("PE32_MODULE_GETPROC module={s} name={s} result=0x{X:0>8}\n", .{ module_name, requested_name orelse "<invalid-name>", result });
    }
}

// YukiLeopard policy admission is deliberately disabled for this PE32
// application-local loader per user instruction. Keep PE format checks,
// import resolution, and host-path containment here; do not re-enable policy
// scanning on this path unless the user asks for it.
fn validateModuleImage(image: *const parser.Image) !void {
    if (image.isPe32Plus() or image.machine != fmt.coff.machine_i386) return error.UnsupportedModuleArchitecture;
    if ((image.coff_characteristics & coff_image_file_dll) == 0) return error.NotADll;
    // Modules use variable-size reservations within the shared arena; do not
    // impose an unrelated per-image ceiling that rejects larger application
    // libraries even when the arena still has room.
    if (image.size_of_image == 0 or image.size_of_image > module_arena_size) return error.ModuleExceedsGuestSlot;
    if (image.entry_rva == 0) return error.InvalidModuleEntryPoint;
    const entry_section = image.sectionForRva(image.entry_rva) orelse return error.InvalidModuleEntryPoint;
    if (!entry_section.isExecutable()) return error.InvalidModuleEntryPoint;
    if (image.dataDirectory(data_dir_delay_import) != null) return error.ModuleDelayImportsUnsupported;
    for (image.sections, 0..) |left, index| {
        const left_end = std.math.add(u64, left.virtual_address, left.mappedSize()) catch return error.InvalidImageLayout;
        for (image.sections[index + 1 ..]) |right| {
            const right_end = std.math.add(u64, right.virtual_address, right.mappedSize()) catch return error.InvalidImageLayout;
            if (left.virtual_address < right_end and right.virtual_address < left_end) return error.OverlappingModuleSections;
        }
    }
}

fn canonicalPathIsWithin(parent: []const u8, target: []const u8) bool {
    if (std.mem.eql(u8, parent, "/")) return target.len > 1 and target[0] == '/';
    if (target.len <= parent.len or !std.mem.startsWith(u8, target, parent)) return false;
    return target[parent.len] == '/';
}

fn moduleTraceEnabled() bool {
    const setting = std.c.getenv("ROSETTE_PE32_MODULE_TRACE") orelse return false;
    return setting[0] == '1';
}

fn isKnownMsvcrtDataImport(name: []const u8) bool {
    return std.mem.eql(u8, name, "_adjust_fdiv") or
        std.mem.eql(u8, name, "_acmdln") or
        std.mem.eql(u8, name, "_iob");
}

const synthetic_system_module_base: u32 = 0x7700_0000;
const synthetic_system_module_stride: u32 = 0x0001_0000;
const synthetic_system_modules = [_][]const u8{
    // Keep these first eleven slots stable: older PE32 traces and test
    // fixtures may retain their synthetic handle values.
    "kernel32", "kernelbase", "user32",   "gdi32",    "msvcrt",  "oleaut32", "ole32",     "advapi32", "comctl32", "shell32", "uxtheme",
    // Additional Windows system libraries observed through dynamic loads.
    // They receive virtual module identities only; this never opens or maps a
    // host DLL. GetProcAddress succeeds only for an import already modeled
    // for that same DLL by the guest's IAT.
    "imm32",    "userenv",    "setupapi", "apphelp",  "propsys", "dwmapi",   "cryptbase", "oleacc",   "version",  "profapi", "comres",
    "clbcatq",  "ntmarta",    "ntdll",    "rstrtmgr", "msi",     "gdiplus",  "shlwapi",   "sfc",
    // Windows networking and trust libraries used by local game SDK DLLs.
    // These names remain virtual system modules; no host DLL is loaded.
         "bcrypt",   "crypt32", "iphlpapi",
    "mswsock",  "wininet",    "ws2_32",   "combase",  "mscoree",
};

fn systemModuleHandle(name: []const u8) ?u32 {
    const basename = if (std.mem.lastIndexOfAny(u8, name, "/\\")) |separator|
        name[separator + 1 ..]
    else
        name;
    const stem = std.fs.path.stem(basename);
    if (isKernel32ApiSet(stem)) return synthetic_system_module_base;
    for (synthetic_system_modules, 0..) |known, index| {
        if (std.ascii.eqlIgnoreCase(stem, known)) return synthetic_system_module_base + @as(u32, @intCast(index)) * synthetic_system_module_stride;
    }
    return null;
}

fn isKernel32ApiSet(stem: []const u8) bool {
    const aliases = [_][]const u8{
        "api-ms-win-core-interlocked-l1-1-0",
        "api-ms-win-core-interlocked-l1-2-0",
        "api-ms-win-core-synch-l1-2-0",
        "api-ms-win-core-fibers-l1-1-1",
        "api-ms-win-core-localization-l1-2-1",
        "api-ms-win-core-string-l1-1-0",
        "api-ms-win-appmodel-runtime-l1-1-1",
        "ext-ms-win-kernel32-package-current-l1-1-0",
    };
    for (aliases) |alias| {
        if (std.ascii.eqlIgnoreCase(stem, alias)) return true;
    }
    return false;
}

fn syntheticSystemModuleName(handle: u32) ?[]const u8 {
    if (handle < synthetic_system_module_base) return null;
    const offset = handle - synthetic_system_module_base;
    if (offset % synthetic_system_module_stride != 0) return null;
    const index = offset / synthetic_system_module_stride;
    if (index >= synthetic_system_modules.len) return null;
    return synthetic_system_modules[index];
}

fn isSyntheticSystemHandle(handle: u32) bool {
    return syntheticSystemModuleName(handle) != null;
}

fn findExportByOrdinal(executor: *Executor, module: Module, ordinal: u16) ?u32 {
    const directory = module.image.dataDirectory(fmt.data_dir.entry_export) orelse return null;
    if (!module.image.rvaInImage(directory.virtual_address, 40)) return null;
    const export_table = module.base + directory.virtual_address;
    const ordinal_base = executor.mem.read32(export_table + 16);
    const function_count = executor.mem.read32(export_table + 20);
    const functions_rva = executor.mem.read32(export_table + 28);
    if (ordinal < ordinal_base) return null;
    const index = @as(u32, ordinal) - ordinal_base;
    if (index >= function_count or function_count > max_export_names) return null;
    const function_rva = executor.mem.read32(module.base + functions_rva + index * 4);
    if (function_rva == 0 or isForwardedExport(directory, function_rva)) return null;
    return function_rva;
}

fn findExportByName(executor: *Executor, module: Module, requested: []const u8) ?u32 {
    const directory = module.image.dataDirectory(fmt.data_dir.entry_export) orelse return null;
    if (!module.image.rvaInImage(directory.virtual_address, 40)) return null;
    const export_table = module.base + directory.virtual_address;
    const name_count = executor.mem.read32(export_table + 24);
    const names_rva = executor.mem.read32(export_table + 32);
    const ordinals_rva = executor.mem.read32(export_table + 36);
    const functions_rva = executor.mem.read32(export_table + 28);
    const function_count = executor.mem.read32(export_table + 20);
    if (name_count > max_export_names or function_count > max_export_names) return null;
    if (!module.image.rvaInImage(names_rva, name_count * 4) or
        !module.image.rvaInImage(ordinals_rva, name_count * 2) or
        !module.image.rvaInImage(functions_rva, function_count * 4)) return null;
    for (0..name_count) |index| {
        const name_rva = executor.mem.read32(module.base + names_rva + @as(u32, @intCast(index)) * 4);
        const name = readImageCString(executor, module, name_rva) orelse return null;
        if (!std.mem.eql(u8, requested, name)) continue;
        const function_index = executor.mem.read16(module.base + ordinals_rva + @as(u32, @intCast(index)) * 2);
        if (function_index >= function_count) return null;
        const function_rva = executor.mem.read32(module.base + functions_rva + @as(u32, function_index) * 4);
        if (function_rva == 0 or isForwardedExport(directory, function_rva)) return null;
        return function_rva;
    }
    return null;
}

fn isForwardedExport(directory: parser.DataDirectory, function_rva: u32) bool {
    const end = std.math.add(u32, directory.virtual_address, directory.size) catch return true;
    return function_rva >= directory.virtual_address and function_rva < end;
}

fn readImageCString(executor: *Executor, module: Module, rva: u32) ?[]const u8 {
    if (!module.image.rvaInImage(rva, 1)) return null;
    const max_len: usize = @min(executor.mem.data.len - @as(usize, @intCast(module.base - executor.mem.base + rva)), 4096);
    const address = module.base + rva;
    const offset: usize = @intCast(address - executor.mem.base);
    const image_remaining = module.image.size_of_image - rva;
    const span = executor.mem.data[offset .. offset + @min(max_len, image_remaining)];
    const len = std.mem.indexOfScalar(u8, span, 0) orelse return null;
    return span[0..len];
}

fn readGuestAnsi(executor: *Executor, address: u32) ?[]const u8 {
    if (address < executor.mem.base) return null;
    const offset: usize = @intCast(address - executor.mem.base);
    if (offset >= executor.mem.data.len) return null;
    const remaining = executor.mem.data[offset..][0..@min(executor.mem.data.len - offset, max_guest_path + 1)];
    const length = std.mem.indexOfScalar(u8, remaining, 0) orelse return null;
    return remaining[0..length];
}

fn readGuestWideAscii(allocator: std.mem.Allocator, executor: *Executor, address: u32) ?[]u8 {
    if (address < executor.mem.base) return null;
    const offset: usize = @intCast(address - executor.mem.base);
    if (offset >= executor.mem.data.len) return null;
    const remaining = executor.mem.data[offset..];
    var buffer: [max_guest_path]u8 = undefined;
    for (0..max_guest_path) |index| {
        const byte_offset = index * 2;
        if (byte_offset > remaining.len or remaining.len - byte_offset < 2) return null;
        const unit = std.mem.readInt(u16, remaining[byte_offset..][0..2], .little);
        if (unit == 0) return allocator.dupe(u8, buffer[0..index]) catch null;
        if (unit > 0x7F) return null;
        buffer[index] = @intCast(unit);
    }
    return null;
}

fn runDllEntry(executor: *Executor, entry: u32, module_base: u32, module_name: []const u8) bool {
    const saved_registers = executor.regs;
    const saved_stop_eip = executor.raw_stop_eip;
    const saved_pending_exception = executor.regs.pending_exception;
    const saved_terminated = executor.terminated;
    const saved_exit_code = executor.exit_code;
    executor.raw_stop_eip = dll_entry_return;
    defer executor.raw_stop_eip = saved_stop_eip;
    if (executor.regs.esp < executor.mem.base + 32) return false;
    const stack = executor.regs.esp - 32;
    executor.mem.write32(stack, dll_entry_return);
    executor.mem.write32(stack + 4, module_base);
    executor.mem.write32(stack + 8, 1); // DLL_PROCESS_ATTACH
    executor.mem.write32(stack + 12, 0);
    executor.regs.esp = stack;
    executor.regs.eip = entry;
    executor.regs.pending_exception = 0;
    var thunks = execution_engine.ThunkTable{};
    var steps: usize = 0;
    while (steps < 500_000 and !executor.terminated and executor.regs.eip != dll_entry_return) : (steps += 1) {
        if (!execution_engine.execNext(executor, &thunks)) break;
    }
    const initialized = !executor.terminated and executor.regs.pending_exception == 0 and
        executor.regs.eip == dll_entry_return and executor.regs.eax != 0;
    if (moduleTraceEnabled()) std.debug.print(
        "PE32_MODULE_DLL_INIT name={s} base=0x{X:0>8} entry=0x{X:0>8} steps={d} returned={any} initialized={any} " ++
            "eax=0x{X:0>8} eip=0x{X:0>8} pending_exception=0x{X:0>8} terminated={any} exit_code=0x{X:0>8}\n",
        .{ module_name, module_base, entry, steps, executor.regs.eip == dll_entry_return, initialized, executor.regs.eax, executor.regs.eip, executor.regs.pending_exception, executor.terminated, executor.exit_code },
    );
    executor.regs = saved_registers;
    if (saved_terminated) {
        executor.terminated = true;
        executor.exit_code = saved_exit_code;
    } else if (executor.terminated) {
        executor.terminated = false;
        executor.exit_code = saved_exit_code;
    }
    executor.regs.pending_exception = saved_pending_exception;
    return initialized;
}

fn runTlsCallbacks(
    executor: *Executor,
    module_base: u32,
    callbacks: tls_runtime.CallbackList,
    module_name: []const u8,
) bool {
    for (0..callbacks.count) |index| {
        const slot_offset = @as(u32, @intCast(index)) * @sizeOf(u32);
        const callback = executor.mem.read32(callbacks.array_address + slot_offset);
        const saved_registers = executor.regs;
        const saved_stop_eip = executor.raw_stop_eip;
        const saved_terminated = executor.terminated;
        const saved_exit_code = executor.exit_code;
        if (executor.regs.esp < executor.mem.base + 16) return false;

        executor.raw_stop_eip = dll_entry_return;
        const stack = executor.regs.esp - 16;
        executor.mem.write32(stack, dll_entry_return);
        executor.mem.write32(stack + 4, module_base);
        executor.mem.write32(stack + 8, 1); // DLL_PROCESS_ATTACH
        executor.mem.write32(stack + 12, 0);
        executor.regs.esp = stack;
        executor.regs.eip = callback;
        executor.regs.pending_exception = 0;

        var thunks = execution_engine.ThunkTable{};
        var steps: usize = 0;
        while (steps < 500_000 and !executor.terminated and executor.regs.eip != dll_entry_return) : (steps += 1) {
            if (!execution_engine.execNext(executor, &thunks)) break;
        }
        const returned = executor.regs.eip == dll_entry_return and executor.regs.pending_exception == 0 and !executor.terminated;
        if (moduleTraceEnabled()) std.debug.print(
            "PE32_MODULE_TLS_CALLBACK name={s} index={d} address=0x{X:0>8} steps={d} returned={any} eax=0x{X:0>8} pending_exception=0x{X:0>8}\n",
            .{ module_name, index, callback, steps, returned, executor.regs.eax, executor.regs.pending_exception },
        );
        executor.regs = saved_registers;
        executor.raw_stop_eip = saved_stop_eip;
        executor.terminated = saved_terminated;
        executor.exit_code = saved_exit_code;
        if (!returned) return false;
    }
    return true;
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

/// Map only the private temp trees exposed by the PE32 file bridge. Inno
/// Setup uses both `%TEMP%\is-xxxxx.tmp` and `C:\Windows\is-xxxxx.tmp`
/// when TEMP is unavailable. The mapped file remains below the selected
/// image directory and is still checked with canonicalPathIsWithin.
fn mapInstallerTempModulePath(allocator: std.mem.Allocator, path: []const u8) !?[]u8 {
    const windows_temp = "C:/Windows/Temp";
    if (std.ascii.startsWithIgnoreCase(path, windows_temp) and
        (path.len == windows_temp.len or path[windows_temp.len] == '/'))
    {
        const suffix = if (path.len == windows_temp.len) "" else path[windows_temp.len + 1 ..];
        if (suffix.len == 0) return null;
        var components = std.mem.splitScalar(u8, suffix, '/');
        while (components.next()) |component| {
            if (component.len == 0 or std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) return null;
        }
        return try std.fs.path.join(allocator, &.{ ".rosette-windows-temp", suffix });
    }

    const windows_root = "C:/Windows/";
    if (!std.ascii.startsWithIgnoreCase(path, windows_root)) return null;
    const suffix = path[windows_root.len..];
    const separator = std.mem.indexOfScalar(u8, suffix, '/') orelse return null;
    const folder = suffix[0..separator];
    if (folder.len < 12 or folder.len > 19 or
        !std.ascii.startsWithIgnoreCase(folder, "is-") or
        !std.ascii.endsWithIgnoreCase(folder, ".tmp")) return null;
    const random = folder[3 .. folder.len - 4];
    if (random.len < 5 or random.len > 12) return null;
    for (random) |byte| if (!std.ascii.isAlphanumeric(byte)) return null;
    const tail = suffix[separator + 1 ..];
    if (tail.len == 0) return null;
    var components = std.mem.splitScalar(u8, suffix, '/');
    while (components.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) return null;
    }
    return try std.fs.path.join(allocator, &.{ ".rosette-windows-temp", suffix });
}

fn realpathAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const buffer = try allocator.alloc(u8, std.posix.PATH_MAX);
    defer allocator.free(buffer);
    const resolved = std.c.realpath(path_z.ptr, buffer.ptr) orelse return error.HostPathNotFound;
    return allocator.dupe(u8, std.mem.sliceTo(resolved, 0));
}

fn errorCode(err: anyerror) u32 {
    return switch (err) {
        error.HostPathNotFound => 126, // ERROR_MOD_NOT_FOUND
        error.InvalidPeSignature, error.InvalidDosSignature, error.NotPe32I386, error.UnsupportedModuleArchitecture, error.NotADll => 193, // ERROR_BAD_EXE_FORMAT
        error.ModulePathOutsideApplication => 5, // ERROR_ACCESS_DENIED
        error.ModuleLimitReached, error.ModuleArenaExhausted, error.ModuleExceedsGuestSlot, error.ModuleImportLimitExceeded, error.ModuleDataImportFailed => 8, // ERROR_NOT_ENOUGH_MEMORY
        else => 126,
    };
}

test "synthetic system handles recognize Windows paths" {
    try std.testing.expectEqual(systemModuleHandle("C:\\Windows\\System32\\UXTHEME.dll"), systemModuleHandle("uxtheme"));
    try std.testing.expectEqual(systemModuleHandle("\\UXTHEME.dll"), systemModuleHandle("uxtheme.dll"));
    try std.testing.expectEqual(systemModuleHandle("C:\\Windows\\System32\\msi.dll"), systemModuleHandle("msi.dll"));
}

test "installer temp DLL lookup follows the file sandbox root" {
    const runtime = Runtime{
        .allocator = std.testing.allocator,
        .io = undefined,
        .executable_path = "/sandbox/child/setup.exe",
        .file_sandbox_root = "/sandbox",
    };
    const mapped_temp = (try mapInstallerTempModulePath(std.testing.allocator, "C:/Windows/Temp/is-A1B2C.tmp/_isetup/_shfoldr.dll")).?;
    defer std.testing.allocator.free(mapped_temp);

    try std.testing.expectEqualStrings("/sandbox", runtime.moduleSearchRoot(true));
    try std.testing.expectEqualStrings("/sandbox/child", runtime.moduleSearchRoot(false));
    const temp_target = try std.fs.path.join(std.testing.allocator, &.{ runtime.moduleSearchRoot(true), mapped_temp });
    defer std.testing.allocator.free(temp_target);
    try std.testing.expectEqualStrings("/sandbox/.rosette-windows-temp/is-A1B2C.tmp/_isetup/_shfoldr.dll", temp_target);
}
