//! Narrow native Steam-client access for the i386 Mach-O guest bridge.
//!
//! This opens only the user's installed Steam client dylib. It exposes the
//! host interface pointer to the runtime, which then builds 32-bit guest
//! proxies; no host pointer is written into guest memory.

const std = @import("std");

const CreateInterfaceFn = *const fn ([*:0]const u8, ?*c_int) callconv(.c) ?*anyopaque;

pub const Bridge = struct {
    library: ?*anyopaque = null,
    create_interface: ?CreateInterfaceFn = null,
    opened_path: ?[]u8 = null,
    allocator: ?std.mem.Allocator = null,

    pub fn deinit(self: *Bridge) void {
        if (self.library) |library| _ = std.c.dlclose(library);
        if (self.opened_path) |path| self.allocator.?.free(path);
        self.* = .{};
    }

    pub fn open(self: *Bridge, allocator: std.mem.Allocator, path: []const u8) !void {
        if (self.library != null) {
            if (self.opened_path) |opened| {
                if (std.mem.eql(u8, opened, path)) return;
            }
            return error.SteamClientAlreadyOpened;
        }

        const path_z = try allocator.dupeZ(u8, path);
        defer allocator.free(path_z);
        const library = std.c.dlopen(path_z.ptr, .{ .NOW = true }) orelse return error.SteamClientDlopenFailed;
        errdefer _ = std.c.dlclose(library);

        const symbol = std.c.dlsym(library, "CreateInterface") orelse return error.SteamClientCreateInterfaceMissing;
        self.library = library;
        self.create_interface = @ptrCast(@alignCast(symbol));
        self.opened_path = try allocator.dupe(u8, path);
        self.allocator = allocator;
    }

    pub fn createInterface(self: *const Bridge, version: [:0]const u8, status: *c_int) ?*anyopaque {
        const create = self.create_interface orelse return null;
        status.* = -1;
        return create(version.ptr, status);
    }

    pub fn callU32_0(interface: *anyopaque, slot: usize) u32 {
        const Function = *const fn (*anyopaque) callconv(.c) u32;
        return method(Function, interface, slot)(interface);
    }

    pub fn callBool0(interface: *anyopaque, slot: usize) bool {
        const Function = *const fn (*anyopaque) callconv(.c) bool;
        return method(Function, interface, slot)(interface);
    }

    pub fn callVoid0(interface: *anyopaque, slot: usize) void {
        const Function = *const fn (*anyopaque) callconv(.c) void;
        method(Function, interface, slot)(interface);
    }

    pub fn callU32_1(interface: *anyopaque, slot: usize, arg1: u32) u32 {
        const Function = *const fn (*anyopaque, u32) callconv(.c) u32;
        return method(Function, interface, slot)(interface, arg1);
    }

    pub fn callBool1(interface: *anyopaque, slot: usize, arg1: u32) bool {
        const Function = *const fn (*anyopaque, u32) callconv(.c) bool;
        return method(Function, interface, slot)(interface, arg1);
    }

    pub fn callU64_0(interface: *anyopaque, slot: usize) u64 {
        const Function = *const fn (*anyopaque) callconv(.c) u64;
        return method(Function, interface, slot)(interface);
    }

    pub fn callVoid2(interface: *anyopaque, slot: usize, arg1: u32, arg2: u32) void {
        const Function = *const fn (*anyopaque, u32, u32) callconv(.c) void;
        method(Function, interface, slot)(interface, arg1, arg2);
    }

    pub fn createLocalUser(interface: *anyopaque, pipe_out: *u32, account_type: u32) u32 {
        const Function = *const fn (*anyopaque, *u32, u32) callconv(.c) u32;
        return method(Function, interface, 3)(interface, pipe_out, account_type);
    }

    pub fn getInterface3(interface: *anyopaque, slot: usize, arg1: u32, arg2: u32, version: [:0]const u8) ?*anyopaque {
        const Function = *const fn (*anyopaque, u32, u32, [*:0]const u8) callconv(.c) ?*anyopaque;
        return method(Function, interface, slot)(interface, arg1, arg2, version.ptr);
    }

    pub fn getInterface2(interface: *anyopaque, slot: usize, arg1: u32, version: [:0]const u8) ?*anyopaque {
        const Function = *const fn (*anyopaque, u32, [*:0]const u8) callconv(.c) ?*anyopaque;
        return method(Function, interface, slot)(interface, arg1, version.ptr);
    }

    pub fn callCString0(interface: *anyopaque, slot: usize) ?[*:0]const u8 {
        const Function = *const fn (*anyopaque) callconv(.c) ?[*:0]const u8;
        return method(Function, interface, slot)(interface);
    }

    fn method(comptime Function: type, interface: *anyopaque, slot: usize) Function {
        const first_word: *const *anyopaque = @ptrCast(@alignCast(interface));
        const table: [*]const *anyopaque = @ptrCast(@alignCast(first_word.*));
        return @ptrCast(@alignCast(table[slot]));
    }
};
