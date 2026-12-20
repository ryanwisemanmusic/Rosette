//! SDL2 and compatibility OpenGL boundary for i386 Mach-O guests.
//!
//! Legacy macOS games ship i386 SDL builds whose Cocoa/Objective-C imports
//! cannot be called from Rosette's host process. This adapter keeps SDL's
//! guest ABI in the x86 interpreter while handing the actual window and
//! compatibility context to the shared native AppKit/OpenGL bridge.

const std = @import("std");
const guest_abi = @import("guest_abi");
const sdl_runtime = guest_abi.sdl_runtime;
const native_window_runtime = guest_abi.native_window_runtime;

const window_token_prefix: u32 = 0xFFF4_1000;
const gl_context_token: u32 = 0xFFF4_2001;
const sdl_event_size: usize = 56;
const sdl_display_mode_size: usize = 20;
const sdl_rect_size: usize = 16;

pub const Guest = struct {
    context: *anyopaque,
    memory_base: u32,
    memory: []u8,
    stack_pointer: u32,
    allocate: *const fn (*anyopaque, u32, u32) ?u32,
    is_executable: *const fn (*anyopaque, u32) bool,
    register_import: *const fn (*anyopaque, []const u8) ?u32,
};

const NativeKeyboardEvent = extern struct {
    virtual_key_code: u16 = 0,
    down: u8 = 0,
    repeat: u8 = 0,
    modifiers: u16 = 0,
    reserved: u16 = 0,
};

extern "c" fn rosette_macho_native_window_poll_keyboard_event(out: *NativeKeyboardEvent) c_int;
extern "c" fn rosette_macho_legacy_gl_context_create_named(width: u32, height: u32, title: [*:0]const u8) c_int;
extern "c" fn rosette_macho_legacy_gl_context_create_named_format(
    width: u32,
    height: u32,
    title: [*:0]const u8,
    color_bits: u32,
    alpha_bits: u32,
    depth_bits: u32,
    stencil_bits: u32,
) c_int;
extern "c" fn rosette_macho_legacy_gl_query_attribute(attribute: u32, value: *i32) c_int;
extern "c" fn rosette_macho_legacy_gl_make_current() c_int;
extern "c" fn rosette_macho_legacy_gl_clear_current() c_int;
extern "c" fn rosette_macho_legacy_gl_swap() c_int;
extern "c" fn rosette_macho_legacy_gl_context_delete() c_int;
extern "c" fn rosette_macho_legacy_gl_dispatch(
    name: [*:0]const u8,
    args: [*]const u64,
    memory: [*]u8,
    memory_size: usize,
    guest_base: u32,
) u64;
extern "c" fn clock_gettime_nsec_np(clock_id: c_int) u64;

const clock_uptime_raw: c_int = 8;

pub fn shouldInterpose(name: []const u8) bool {
    const canonical = canonicalName(name);
    return std.mem.startsWith(u8, canonical, "SDL_");
}

pub const Runtime = struct {
    sdl: sdl_runtime.Runtime = .{},
    window: native_window_runtime.Runtime = .{},
    gl_context_created: bool = false,
    gl_context_current: bool = false,
    gl_context_requests: u64 = 0,
    gl_context_failures: u64 = 0,
    gl_swap_calls: u64 = 0,
    gl_swaps: u64 = 0,
    gl_dispatch_calls: u64 = 0,
    unsupported_calls: u64 = 0,
    gl_string_addresses: [5]u32 = .{ 0, 0, 0, 0, 0 },
    logical_width: u32 = 1280,
    logical_height: u32 = 720,
    mouse_visible: bool = true,
    relative_mouse: bool = false,
    last_modifiers: u16 = 0,
    title: [512:0]u8 = [_:0]u8{0} ** 512,
    gl_attributes: [32]i32 = initialGlAttributes(),

    pub fn deinit(self: *Runtime) void {
        if (self.gl_context_created) _ = rosette_macho_legacy_gl_context_delete();
        self.gl_context_created = false;
        self.gl_context_current = false;
        self.window.deinit();
    }

    /// Dispatch an SDL entrypoint through Rosette's guest-side SDL policy.
    /// `null` means this adapter does not own the symbol. SDL symbols are
    /// otherwise answered explicitly, including unsupported calls, so no
    /// 32-bit SDL implementation can fall into host Objective-C by accident.
    pub fn dispatch(self: *Runtime, guest: Guest, raw_name: []const u8) ?u32 {
        const name = canonicalName(raw_name);
        if (!std.mem.startsWith(u8, name, "SDL_")) return null;

        var state = GuestState{ .adapter = self, .guest = guest };
        state.loadRegisterArguments();
        if (std.mem.eql(u8, name, "SDL_CreateWindow") and sdlTraceEnabled()) {
            const title_pointer = argument(guest, 0);
            const title = guestCStringSlice(guest, title_pointer, 4096) orelse "<unreadable-or-unterminated>";
            const stack_word0 = if (guestSlice(guest, guest.stack_pointer, 4)) |stack_bytes|
                std.mem.readInt(u32, stack_bytes[0..4], .little)
            else
                0;
            std.debug.print(
                "MACHO_I386_SDL_CREATE_WINDOW abi=i386-cdecl esp=0x{X:0>8} stack_arg0=0x{X:0>8} title_ptr=0x{X:0>8} title='{s}' x={d} y={d} width={d} height={d} flags=0x{X:0>8}\n",
                .{
                    guest.stack_pointer,
                    stack_word0,
                    title_pointer,
                    title,
                    @as(i32, @bitCast(argument(guest, 1))),
                    @as(i32, @bitCast(argument(guest, 2))),
                    @as(i32, @bitCast(argument(guest, 3))),
                    @as(i32, @bitCast(argument(guest, 4))),
                    argument(guest, 5),
                },
            );
        }
        if (self.sdl.dispatch(&state, name)) |result| {
            const value: u64 = switch (result) {
                .handled => |handled| handled,
                .handled_void => 0,
            };
            if (std.mem.eql(u8, name, "SDL_CreateWindow") and self.sdl.window_active) {
                self.logical_width = self.sdl.window_width;
                self.logical_height = self.sdl.window_height;
            }
            return @truncate(value);
        }

        if (std.mem.eql(u8, name, "SDL_WaitEventTimeout")) {
            const event_pointer = argument(guest, 0);
            return @intFromBool(state.pollSdlEvent(event_pointer));
        }
        if (std.mem.eql(u8, name, "SDL_GL_LoadLibrary") or
            std.mem.eql(u8, name, "SDL_GL_UnloadLibrary")) return 0;
        if (std.mem.eql(u8, name, "SDL_GL_ResetAttributes")) {
            self.gl_attributes = initialGlAttributes();
            return 0;
        }
        if (std.mem.eql(u8, name, "SDL_GL_SetAttribute")) {
            const attribute = argument(guest, 0);
            const value: i32 = @bitCast(argument(guest, 1));
            if (attribute >= self.gl_attributes.len) return signed(-1);
            self.gl_attributes[attribute] = value;
            return 0;
        }
        if (std.mem.eql(u8, name, "SDL_GL_GetAttribute")) {
            const attribute = argument(guest, 0);
            const output = argument(guest, 1);
            if (attribute >= self.gl_attributes.len) return signed(-1);
            var value = self.gl_attributes[attribute];
            if (self.gl_context_created and attribute <= 7) {
                _ = rosette_macho_legacy_gl_query_attribute(attribute, &value);
            }
            if (!writeI32(guest, output, value)) return signed(-1);
            return 0;
        }
        if (std.mem.eql(u8, name, "SDL_GL_CreateContext")) return self.createGlContext(guest);
        if (std.mem.eql(u8, name, "SDL_GL_MakeCurrent")) return self.makeGlCurrent(guest);
        if (std.mem.eql(u8, name, "SDL_GL_GetCurrentWindow")) return if (self.gl_context_current) @truncate(self.sdl.window_token) else 0;
        if (std.mem.eql(u8, name, "SDL_GL_GetCurrentContext")) return if (self.gl_context_current) gl_context_token else 0;
        if (std.mem.eql(u8, name, "SDL_GL_GetDrawableSize")) {
            _ = writeI32(guest, argument(guest, 1), @intCast(self.logical_width));
            _ = writeI32(guest, argument(guest, 2), @intCast(self.logical_height));
            return 0;
        }
        if (std.mem.eql(u8, name, "SDL_GL_SetSwapInterval")) return 0;
        if (std.mem.eql(u8, name, "SDL_GL_GetSwapInterval")) return 1;
        if (std.mem.eql(u8, name, "SDL_GL_SwapWindow")) {
            const window = argument(guest, 0);
            const valid_window = self.validWindow(window);
            const context_current = self.gl_context_current;
            self.gl_swap_calls +|= 1;
            const native_result = if (valid_window and context_current) rosette_macho_legacy_gl_swap() else 0;
            if (native_result != 0) self.gl_swaps +|= 1;
            if (sdlTraceEnabled() and self.gl_swap_calls <= 16) {
                std.debug.print(
                    "MACHO_I386_SDL_GL_SWAP call={d} window=0x{X:0>8} valid_window={} context_current={} native_result={d} successful_swaps={d}\n",
                    .{ self.gl_swap_calls, window, valid_window, context_current, native_result, self.gl_swaps },
                );
            }
            return 0;
        }
        if (std.mem.eql(u8, name, "SDL_GL_DeleteContext")) {
            if (argument(guest, 0) != gl_context_token or !self.gl_context_created) return 0;
            const deleted = rosette_macho_legacy_gl_context_delete() != 0;
            if (deleted) {
                self.gl_context_created = false;
                self.gl_context_current = false;
            }
            return 0;
        }
        if (std.mem.eql(u8, name, "SDL_GL_GetProcAddress")) {
            const requested = guestCStringSlice(guest, argument(guest, 0), 128) orelse return 0;
            if (!std.mem.startsWith(u8, requested, "gl") or requested.len == 2) return 0;
            return guest.register_import(guest.context, requested) orelse 0;
        }
        if (std.mem.eql(u8, name, "SDL_GL_ExtensionSupported")) {
            const requested = guestCStringSlice(guest, argument(guest, 0), 256) orelse return 0;
            return @intFromBool(isSupportedGlExtension(requested));
        }
        if (std.mem.eql(u8, name, "SDL_GL_BindTexture") or std.mem.eql(u8, name, "SDL_GL_UnbindTexture")) return signed(-1);

        if (std.mem.eql(u8, name, "SDL_GetKeyFromScancode")) return keycodeForScancode(argument(guest, 0));
        if (std.mem.eql(u8, name, "SDL_GetModState")) return self.last_modifiers;
        if (std.mem.eql(u8, name, "SDL_GetMouseState") or std.mem.eql(u8, name, "SDL_GetRelativeMouseState")) {
            _ = writeI32(guest, argument(guest, 0), 0);
            _ = writeI32(guest, argument(guest, 1), 0);
            return 0;
        }
        if (std.mem.eql(u8, name, "SDL_SetRelativeMouseMode")) {
            self.relative_mouse = argument(guest, 0) != 0;
            return 0;
        }
        if (std.mem.eql(u8, name, "SDL_GetNumDisplayModes")) return 1;
        if (std.mem.eql(u8, name, "SDL_GetDisplayBounds")) {
            const output = guestSlice(guest, argument(guest, 1), sdl_rect_size) orelse return signed(-1);
            @memset(output, 0);
            writeU32At(output, 8, 1280);
            writeU32At(output, 12, 720);
            return 0;
        }
        if (std.mem.eql(u8, name, "SDL_GetDisplayMode") or std.mem.eql(u8, name, "SDL_GetDesktopDisplayMode")) {
            const output_address = if (std.mem.eql(u8, name, "SDL_GetDisplayMode")) argument(guest, 2) else argument(guest, 1);
            if (!writeDisplayMode(guest, output_address, self.logical_width, self.logical_height)) return signed(-1);
            return 0;
        }
        if (std.mem.eql(u8, name, "SDL_GetClosestDisplayMode")) {
            const requested_address = argument(guest, 1);
            const output_address = argument(guest, 2);
            const requested = guestSlice(guest, requested_address, sdl_display_mode_size) orelse return 0;
            const output = guestSlice(guest, output_address, sdl_display_mode_size) orelse return 0;
            @memcpy(output, requested);
            writeU32At(output, 4, self.logical_width);
            writeU32At(output, 8, self.logical_height);
            writeU32At(output, 16, 0);
            return output_address;
        }
        if (std.mem.eql(u8, name, "SDL_GetWindowPosition")) {
            _ = writeI32(guest, argument(guest, 1), 0);
            _ = writeI32(guest, argument(guest, 2), 0);
            return 0;
        }
        if (std.mem.eql(u8, name, "SDL_SetWindowPosition") or
            std.mem.eql(u8, name, "SDL_SetWindowGrab") or
            std.mem.eql(u8, name, "SDL_SetWindowIcon") or
            std.mem.eql(u8, name, "SDL_SetWindowDisplayMode") or
            std.mem.eql(u8, name, "SDL_SetHint") or
            std.mem.eql(u8, name, "SDL_PumpEvents") or
            std.mem.eql(u8, name, "SDL_FreeCursor") or
            std.mem.eql(u8, name, "SDL_FreeSurface") or
            std.mem.eql(u8, name, "SDL_SetCursor") or
            std.mem.eql(u8, name, "SDL_WarpMouseInWindow"))
        {
            _ = self.window.pumpEvents();
            return 0;
        }
        if (std.mem.eql(u8, name, "SDL_ShowCursor")) {
            return updateCursorVisibility(&self.mouse_visible, argument(guest, 0));
        }
        if (std.mem.eql(u8, name, "SDL_CreateSystemCursor") or std.mem.eql(u8, name, "SDL_CreateRGBSurfaceFrom")) return 0;
        if (std.mem.eql(u8, name, "SDL_ShowSimpleMessageBox")) {
            if (sdlTraceEnabled()) {
                const title = guestCStringSlice(guest, argument(guest, 1), 4096) orelse "<unreadable-or-unterminated>";
                const message = guestCStringSlice(guest, argument(guest, 2), 16384) orelse "<unreadable-or-unterminated>";
                std.debug.print(
                    "MACHO_I386_SDL_MESSAGE_BOX flags=0x{X:0>8} title='{s}' message='{s}' window=0x{X:0>8}\n",
                    .{ argument(guest, 0), title, message, argument(guest, 3) },
                );
            }
            return signed(-1);
        }

        self.unsupported_calls +|= 1;
        if (self.unsupported_calls <= 32) {
            std.debug.print("MACHO_I386_SDL: unsupported entrypoint name={s} count={d}; returned zero without entering guest SDL Cocoa code\n", .{ name, self.unsupported_calls });
        }
        return 0;
    }

    pub fn dispatchGl(self: *Runtime, guest: Guest, raw_name: []const u8) u32 {
        const name = canonicalName(raw_name);
        if (!std.mem.startsWith(u8, name, "gl")) return 0;
        var terminated_name: [128:0]u8 = [_:0]u8{0} ** 128;
        if (name.len >= terminated_name.len) return 0;
        @memcpy(terminated_name[0..name.len], name);
        var args = [_]u64{0} ** 20;
        var index: u32 = 0;
        while (index < args.len) : (index += 1) {
            const address = guest.stack_pointer +% index *% 4;
            const bytes = guestSlice(guest, address, 4) orelse break;
            args[index] = std.mem.readInt(u32, bytes[0..4], .little);
        }
        if (std.mem.eql(u8, name, "glGetString")) {
            const pname: u32 = @truncate(args[0]);
            const slot = glStringSlot(pname) orelse return 0;
            if (self.gl_string_addresses[slot] == 0) {
                self.gl_string_addresses[slot] = guest.allocate(guest.context, 16 * 1024, 16) orelse return 0;
            }
            // OpenGL's glGetString returns a pointer. The native string cannot
            // escape into a 32-bit guest address space, so copy it into stable
            // guest storage and pass that address to the C bridge as its
            // bounded output buffer.
            args[1] = self.gl_string_addresses[slot];
            const copied = rosette_macho_legacy_gl_dispatch(
                &terminated_name,
                &args,
                guest.memory.ptr,
                guest.memory.len,
                guest.memory_base,
            );
            self.gl_dispatch_calls +|= 1;
            return if (copied != 0) self.gl_string_addresses[slot] else 0;
        }
        const result = rosette_macho_legacy_gl_dispatch(
            &terminated_name,
            &args,
            guest.memory.ptr,
            guest.memory.len,
            guest.memory_base,
        );
        self.gl_dispatch_calls +|= 1;
        return @truncate(result);
    }

    pub fn logSummary(self: *const Runtime) void {
        self.sdl.logSummary();
        if (self.gl_context_requests == 0 and self.gl_dispatch_calls == 0 and self.unsupported_calls == 0) return;
        std.debug.print(
            "MACHO_I386_SDL: GL contexts(request/fail/active/current)={d}/{d}/{}/{} swap_calls={d} swaps={d} dispatch_calls={d} unsupported_sdl={d} logical_drawable={d}x{d}\n",
            .{ self.gl_context_requests, self.gl_context_failures, self.gl_context_created, self.gl_context_current, self.gl_swap_calls, self.gl_swaps, self.gl_dispatch_calls, self.unsupported_calls, self.logical_width, self.logical_height },
        );
    }

    fn createGlContext(self: *Runtime, guest: Guest) u32 {
        self.gl_context_requests +|= 1;
        if (!self.sdl.window_active or argument(guest, 0) != @as(u32, @truncate(self.sdl.window_token))) {
            self.gl_context_failures +|= 1;
            return 0;
        }
        var title_copy: [512:0]u8 = [_:0]u8{0} ** 512;
        const title_length = std.mem.indexOfScalar(u8, &self.title, 0) orelse self.title.len;
        @memcpy(title_copy[0..title_length], self.title[0..title_length]);
        const requested_color_bits = @max(
            self.gl_attributes[0] + self.gl_attributes[1] + self.gl_attributes[2] + self.gl_attributes[3],
            16,
        );
        const created = rosette_macho_legacy_gl_context_create_named_format(
            self.logical_width,
            self.logical_height,
            &title_copy,
            @intCast(requested_color_bits),
            @intCast(@max(self.gl_attributes[3], 0)),
            @intCast(@max(self.gl_attributes[6], 0)),
            @intCast(@max(self.gl_attributes[7], 0)),
        ) != 0;
        if (!created) {
            self.gl_context_failures +|= 1;
            return 0;
        }
        self.gl_context_created = true;
        self.gl_context_current = rosette_macho_legacy_gl_make_current() != 0;
        if (!self.gl_context_current) {
            _ = rosette_macho_legacy_gl_context_delete();
            self.gl_context_created = false;
            self.gl_context_failures +|= 1;
            return 0;
        }
        return gl_context_token;
    }

    fn makeGlCurrent(self: *Runtime, guest: Guest) u32 {
        const window = argument(guest, 0);
        const context = argument(guest, 1);
        if (window == 0 and context == 0) {
            const cleared = rosette_macho_legacy_gl_clear_current() != 0;
            self.gl_context_current = false;
            return @intFromBool(cleared);
        }
        if (!self.gl_context_created or window != @as(u32, @truncate(self.sdl.window_token)) or context != gl_context_token) return 0;
        self.gl_context_current = rosette_macho_legacy_gl_make_current() != 0;
        if (self.gl_context_current) {
            var args = [_]u64{ self.logical_width, self.logical_height } ++ [_]u64{0} ** 18;
            var name: [32:0]u8 = undefined;
            @memcpy(name[0..29], "rosetteConfigureViewportScale");
            name[29] = 0;
            _ = rosette_macho_legacy_gl_dispatch(&name, &args, guest.memory.ptr, guest.memory.len, guest.memory_base);
        }
        return @intFromBool(self.gl_context_current);
    }

    fn validWindow(self: *const Runtime, token: u32) bool {
        return self.sdl.window_active and token == @as(u32, @truncate(self.sdl.window_token));
    }
};

const GuestRegisters = struct {
    rdi: u64 = 0,
    rsi: u64 = 0,
    rdx: u64 = 0,
    rcx: u64 = 0,
    r8: u64 = 0,
    r9: u64 = 0,
};

const GuestState = struct {
    adapter: *Runtime,
    guest: Guest,
    regs: GuestRegisters = .{},
    guest_time: GuestClock = .{},

    fn loadRegisterArguments(self: *GuestState) void {
        self.regs.rdi = argument(self.guest, 0);
        self.regs.rsi = argument(self.guest, 1);
        self.regs.rdx = argument(self.guest, 2);
        self.regs.rcx = argument(self.guest, 3);
        self.regs.r8 = argument(self.guest, 4);
        self.regs.r9 = argument(self.guest, 5);
    }

    pub fn guestMemory(self: *GuestState, address: u64, length: u64) ?[]u8 {
        return guestSlice(self.guest, address, length);
    }

    pub fn guestCString(self: *GuestState, address: u64, limit: usize) ?[]const u8 {
        return guestCStringSlice(self.guest, address, limit);
    }

    pub fn guestAlloc(self: *GuestState, size: u64, alignment: u64) ?u64 {
        const allocated = self.guest.allocate(self.guest.context, @truncate(size), @truncate(alignment)) orelse return null;
        return allocated;
    }

    pub fn isExecutableAddress(self: *GuestState, address: u64) bool {
        if (address > std.math.maxInt(u32)) return false;
        return self.guest.is_executable(self.guest.context, @intCast(address));
    }

    pub fn sdlWindowToken(_: *GuestState, generation: u16) u64 {
        return window_token_prefix | @as(u32, generation);
    }

    pub fn setNativeWindowTitle(self: *GuestState, title: []const u8) bool {
        @memset(&self.adapter.title, 0);
        const count = @min(title.len, self.adapter.title.len - 1);
        @memcpy(self.adapter.title[0..count], title[0..count]);
        return self.adapter.window.setTitle(title);
    }

    /// The AppKit host surface remains at Rosette's stable logical window
    /// size. SDL's requested dimensions are kept as the guest drawable size
    /// and the GL boundary scales viewport calls to the host view.
    pub fn setNativeWindowSize(self: *GuestState, width: i32, height: i32) bool {
        _ = width;
        _ = height;
        return self.adapter.window.ensureApplication() and self.adapter.window.ensureWindow();
    }

    pub fn showNativeWindow(self: *GuestState) bool {
        return self.adapter.window.show();
    }

    pub fn hideNativeWindow(self: *GuestState) bool {
        return self.adapter.window.hide();
    }

    pub fn allowVisibleFallbackForHiddenWindow(_: *GuestState) bool {
        // The i386 guest shares Rosette's persistent on-screen Cocoa surface;
        // SDL_WINDOW_HIDDEN cannot be represented without hiding Rosette's
        // only presentation window. Keep the surface visible so the guest
        // can finish constructing its renderer.
        return true;
    }

    pub fn setNativeWindowFullscreen(self: *GuestState, fullscreen: bool) bool {
        return self.adapter.window.setFullscreen(fullscreen);
    }

    pub fn nativeWindowToken(self: *GuestState) u64 {
        _ = self;
        const window = native_window_runtime.describeWindow() orelse return 0;
        return window.window;
    }

    pub fn nativeViewToken(self: *GuestState) u64 {
        _ = self;
        const window = native_window_runtime.describeWindow() orelse return 0;
        return window.view;
    }

    pub fn nativeWindowWidth(self: *GuestState) u32 {
        return self.adapter.sdl.window_width;
    }

    pub fn nativeWindowHeight(self: *GuestState) u32 {
        return self.adapter.sdl.window_height;
    }

    pub fn pumpNativeWindowEvents(self: *GuestState) void {
        _ = self.adapter.window.pumpEvents();
    }

    pub fn pollSdlEvent(self: *GuestState, event_address: u64) bool {
        _ = self.adapter.window.pumpEvents();
        const output = guestSlice(self.guest, event_address, sdl_event_size) orelse return false;
        var native_event: NativeKeyboardEvent = .{};
        if (rosette_macho_native_window_poll_keyboard_event(&native_event) == 0) return false;
        const scancode = scancodeForMacVirtualKey(native_event.virtual_key_code);
        if (scancode == 0) return false;
        @memset(output, 0);
        const event_type: u32 = if (native_event.down != 0) 0x300 else 0x301;
        writeU32At(output, 0, event_type);
        writeU32At(output, 8, 1);
        output[12] = native_event.down;
        output[13] = native_event.repeat;
        writeU32At(output, 16, scancode);
        writeU32At(output, 20, keycodeForScancode(scancode));
        std.mem.writeInt(u16, output[24..26], native_event.modifiers, .little);
        self.adapter.last_modifiers = native_event.modifiers;
        return true;
    }

    pub fn registerOpaqueHandle(_: *GuestState, _: u64, _: []const u8) void {}
};

const GuestClock = struct {
    pub fn now(_: *const GuestClock) u64 {
        return clock_gettime_nsec_np(clock_uptime_raw);
    }
};

fn initialGlAttributes() [32]i32 {
    var attributes = [_]i32{0} ** 32;
    attributes[0] = 8; // red
    attributes[1] = 8; // green
    attributes[2] = 8; // blue
    attributes[3] = 8; // alpha
    attributes[5] = 1; // double buffer
    attributes[6] = 24; // depth
    attributes[7] = 8; // stencil
    attributes[17] = 2; // compatibility context major
    attributes[18] = 1; // compatibility context minor
    return attributes;
}

fn canonicalName(name: []const u8) []const u8 {
    var canonical = name;
    while (canonical.len != 0 and canonical[0] == '_') canonical = canonical[1..];
    if (std.mem.indexOfScalar(u8, canonical, '$')) |suffix| canonical = canonical[0..suffix];
    return canonical;
}

fn argument(guest: Guest, index: u32) u32 {
    // Mach-O IAT dispatch removes the synthetic guest return address before
    // calling this adapter, so ESP points directly at cdecl argument 0.
    const offset = index *% 4;
    const address = std.math.add(u32, guest.stack_pointer, offset) catch return 0;
    const bytes = guestSlice(guest, address, 4) orelse return 0;
    return std.mem.readInt(u32, bytes[0..4], .little);
}

fn sdlTraceEnabled() bool {
    const value_ptr = std.c.getenv("ROSETTE_MACHO_I386_SDL_TRACE") orelse return false;
    const value = std.mem.sliceTo(value_ptr, 0);
    return std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "true");
}

fn guestSlice(guest: Guest, address: u64, length: u64) ?[]u8 {
    if (address < guest.memory_base or address > std.math.maxInt(u32)) return null;
    const offset: usize = @intCast(address - guest.memory_base);
    const size: usize = @intCast(length);
    if (offset > guest.memory.len or size > guest.memory.len - offset) return null;
    return guest.memory[offset .. offset + size];
}

fn guestCStringSlice(guest: Guest, address: u64, limit: usize) ?[]const u8 {
    if (address < guest.memory_base or address > std.math.maxInt(u32)) return null;
    const offset: usize = @intCast(address - guest.memory_base);
    if (offset >= guest.memory.len) return null;
    const bytes = guest.memory[offset .. offset + @min(limit, guest.memory.len - offset)];
    const end = std.mem.indexOfScalar(u8, bytes, 0) orelse return null;
    return bytes[0..end];
}

fn writeI32(guest: Guest, address: u64, value: i32) bool {
    const bytes = guestSlice(guest, address, 4) orelse return false;
    std.mem.writeInt(u32, bytes[0..4], @bitCast(value), .little);
    return true;
}

fn writeU32At(bytes: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[offset..][0..4], value, .little);
}

fn writeDisplayMode(guest: Guest, address: u64, width: u32, height: u32) bool {
    const bytes = guestSlice(guest, address, sdl_display_mode_size) orelse return false;
    @memset(bytes, 0);
    writeU32At(bytes, 0, 0x1515_1002); // SDL_PIXELFORMAT_RGB565 (legacy guest desktop mode)
    writeU32At(bytes, 4, width);
    writeU32At(bytes, 8, height);
    writeU32At(bytes, 12, 60);
    return true;
}

fn signed(value: i32) u32 {
    return @bitCast(value);
}

fn updateCursorVisibility(visible: *bool, requested: u32) u32 {
    const previous: u32 = @intFromBool(visible.*);
    // SDL_QUERY is exactly -1. Other negative values are ordinary nonzero
    // visibility requests and must not be mistaken for it.
    if (requested == std.math.maxInt(u32)) return previous;
    visible.* = requested != 0;
    return previous;
}

fn isSupportedGlExtension(name: []const u8) bool {
    // These extensions are either native OpenGL 4.1 features or explicit
    // compatibility aliases in native_legacy_gl_dispatch.m.
    const supported = [_][]const u8{
        "GL_ARB_multitexture",
        "GL_EXT_compiled_vertex_array",
        "GL_EXT_framebuffer_blit",
        "GL_EXT_framebuffer_multisample",
        "GL_EXT_framebuffer_object",
        "GL_EXT_paletted_texture",
        "GL_EXT_texture_object",
        "GL_SGIS_multitexture",
    };
    for (supported) |candidate| if (std.mem.eql(u8, name, candidate)) return true;
    return false;
}

fn glStringSlot(pname: u32) ?usize {
    return switch (pname) {
        0x1F00 => 0, // GL_VENDOR
        0x1F01 => 1, // GL_RENDERER
        0x1F02 => 2, // GL_VERSION
        0x1F03 => 3, // GL_EXTENSIONS
        0x8B8C => 4, // GL_SHADING_LANGUAGE_VERSION
        else => null,
    };
}

fn scancodeForMacVirtualKey(key: u16) u32 {
    return switch (key) {
        0 => 4,
        11 => 5,
        8 => 6,
        2 => 7,
        14 => 8,
        3 => 9,
        5 => 10,
        4 => 11,
        34 => 12,
        38 => 13,
        40 => 14,
        37 => 15,
        46 => 16,
        45 => 17,
        31 => 18,
        35 => 19,
        12 => 20,
        15 => 21,
        1 => 22,
        17 => 23,
        32 => 24,
        9 => 25,
        13 => 26,
        7 => 27,
        16 => 28,
        6 => 29,
        18 => 30,
        19 => 31,
        20 => 32,
        21 => 33,
        23 => 34,
        22 => 35,
        26 => 36,
        28 => 37,
        25 => 38,
        29 => 39,
        36 => 40,
        53 => 41,
        51 => 42,
        48 => 43,
        49 => 44,
        27 => 45,
        24 => 46,
        33 => 47,
        30 => 48,
        42 => 49,
        41 => 50,
        39 => 51,
        43 => 52,
        47 => 53,
        44 => 54,
        57 => 57,
        122 => 58,
        120 => 59,
        99 => 60,
        118 => 61,
        96 => 62,
        97 => 63,
        98 => 64,
        100 => 65,
        101 => 66,
        109 => 67,
        103 => 68,
        111 => 69,
        105 => 70,
        107 => 71,
        113 => 72,
        106 => 73,
        64 => 74,
        79 => 75,
        80 => 76,
        90 => 77,
        123 => 80,
        124 => 79,
        125 => 81,
        126 => 82,
        else => 0,
    };
}

fn keycodeForScancode(scancode: u32) u32 {
    if (scancode >= 4 and scancode <= 29) return @as(u32, 'a') + scancode - 4;
    if (scancode >= 30 and scancode <= 38) return @as(u32, '1') + scancode - 30;
    if (scancode == 39) return '0';
    return switch (scancode) {
        40 => 13,
        41 => 27,
        42 => 8,
        43 => 9,
        44 => 32,
        45 => '-',
        46 => '=',
        47 => '[',
        48 => ']',
        49 => '\\',
        50 => '#',
        51 => ';',
        52 => '\'',
        53 => '`',
        54 => ',',
        55 => '.',
        56 => '/',
        79...82 => 0x4000_0000 | scancode,
        else => 0,
    };
}

test "SDL i386 interposition is limited to SDL symbol namespace" {
    try std.testing.expect(shouldInterpose("_SDL_CreateWindow"));
    try std.testing.expect(shouldInterpose("__SDL_GL_CreateContext"));
    try std.testing.expect(!shouldInterpose("_glBegin"));
    try std.testing.expect(!shouldInterpose("_malloc"));
}

test "macOS virtual key codes map to SDL scancodes and keycodes" {
    try std.testing.expectEqual(@as(u32, 4), scancodeForMacVirtualKey(0)); // A
    try std.testing.expectEqual(@as(u32, 40), scancodeForMacVirtualKey(36)); // Return
    try std.testing.expectEqual(@as(u32, 0x4000_004F), keycodeForScancode(79)); // Right
    try std.testing.expectEqual(@as(u32, 'z'), keycodeForScancode(29));
}

test "SDL_ShowCursor treats only minus one as the query command" {
    var visible = true;
    try std.testing.expectEqual(@as(u32, 1), updateCursorVisibility(&visible, std.math.maxInt(u32)));
    try std.testing.expect(visible);
    try std.testing.expectEqual(@as(u32, 1), updateCursorVisibility(&visible, 0));
    try std.testing.expect(!visible);
    try std.testing.expectEqual(@as(u32, 0), updateCursorVisibility(&visible, 0xFFFF_FFFE));
    try std.testing.expect(visible);
}

test "SDL GL extension checks reflect native and emulated compatibility support" {
    try std.testing.expect(isSupportedGlExtension("GL_EXT_paletted_texture"));
    try std.testing.expect(isSupportedGlExtension("GL_SGIS_multitexture"));
    try std.testing.expect(isSupportedGlExtension("GL_ARB_multitexture"));
    try std.testing.expect(!isSupportedGlExtension("GL_EXT_gpu_shader4"));
}

test "GL string queries have stable guest slots for standard names" {
    try std.testing.expectEqual(@as(?usize, 0), glStringSlot(0x1F00));
    try std.testing.expectEqual(@as(?usize, 3), glStringSlot(0x1F03));
    try std.testing.expectEqual(@as(?usize, 4), glStringSlot(0x8B8C));
    try std.testing.expectEqual(@as(?usize, null), glStringSlot(0xDEAD));
}
