//! Explicit opt-in proxy ICD. Backend handles and dispatch tables pass through
//! unchanged. Never open the Vulkan loader as a backend.
const std = @import("std");
const bridge = @import("bridge.zig");

var mutex: std.c.pthread_mutex_t = .{};
var attempted = false;
var initialized = std.atomic.Value(bool).init(false);
var backend: ?bridge.Backend = null;
// Keep the driver loaded for the lifetime of every returned function pointer.
var library: ?*anyopaque = null;
extern "c" fn dlopen(?[*:0]const u8, c_int) ?*anyopaque;
extern "c" fn dlsym(?*anyopaque, [*:0]const u8) ?*anyopaque;
extern "c" fn dlclose(?*anyopaque) c_int;

fn getBackend() ?bridge.Backend {
    _ = std.c.pthread_mutex_lock(&mutex);
    defer _ = std.c.pthread_mutex_unlock(&mutex);
    if (attempted) return backend;
    attempted = true;
    const path = std.c.getenv("ROSETTE_VULKAN_ICD_BACKEND") orelse return null;
    if (!bridge.absoluteBackendPath(std.mem.span(path))) return null;
    // RTLD_NOW | RTLD_LOCAL on Darwin.
    const handle = dlopen(path, 0x2 | 0x4) orelse return null;
    const instance = dlsym(handle, "vk_icdGetInstanceProcAddr") orelse {
        _ = dlclose(handle);
        return null;
    };
    const physical = dlsym(handle, "vk_icdGetPhysicalDeviceProcAddr") orelse {
        _ = dlclose(handle);
        return null;
    };
    const negotiate = dlsym(handle, "vk_icdNegotiateLoaderICDInterfaceVersion") orelse {
        _ = dlclose(handle);
        return null;
    };
    // Catch aliases or symlinks resolving back to this bridge.
    if (instance == @as(*const anyopaque, @ptrCast(&vk_icdGetInstanceProcAddr))) {
        _ = dlclose(handle);
        return null;
    }
    library = handle;
    backend = .{
        .get_instance = @ptrCast(@alignCast(instance)),
        .get_physical = @ptrCast(@alignCast(physical)),
        .negotiate = @ptrCast(@alignCast(negotiate)),
    };
    return backend;
}

pub export fn vk_icdNegotiateLoaderICDInterfaceVersion(version: ?*u32) callconv(.c) bridge.Result {
    const value = version orelse return bridge.incompatible_driver;
    const driver = getBackend() orelse return bridge.incompatible_driver;
    return driver.negotiateVersion(value);
}

pub export fn vk_icdGetInstanceProcAddr(instance: ?*anyopaque, name: ?[*:0]const u8) callconv(.c) bridge.Proc {
    const symbol = name orelse return null;
    const text = std.mem.span(symbol);
    if (std.mem.eql(u8, text, "vk_icdNegotiateLoaderICDInterfaceVersion")) return @ptrCast(&vk_icdNegotiateLoaderICDInterfaceVersion);
    if (std.mem.eql(u8, text, "vk_icdGetPhysicalDeviceProcAddr")) return @ptrCast(&vk_icdGetPhysicalDeviceProcAddr);
    const driver = getBackend() orelse return null;
    return driver.get_instance(instance, symbol);
}

pub export fn vk_icdGetPhysicalDeviceProcAddr(instance: ?*anyopaque, name: ?[*:0]const u8) callconv(.c) bridge.Proc {
    const symbol = name orelse return null;
    const driver = getBackend() orelse return null;
    return driver.get_physical(instance, symbol);
}
