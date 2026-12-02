//! Composed guest GPU VA allocator and backend-resource mapping.
//!
//! This service reserves guest-visible addresses and resolves them to bounded
//! backend resource slices. It does not allocate host GPU resources itself;
//! the D3D12 device frontend supplies an opaque resource token returned by a
//! Vulkan/Metal adapter. Device and queue ownership code must serialize calls.

const std = @import("std");
const gpu_address_map = @import("gpu_address_map.zig");
const gpu_virtual_address = @import("gpu_virtual_address.zig");

pub const Region = struct {
    allocation: gpu_virtual_address.Allocation,
    mapping: gpu_address_map.Mapping,
};

pub const Error = gpu_virtual_address.Error || gpu_address_map.Error;

pub const Space = struct {
    addresses: gpu_virtual_address.AddressSpace,
    mappings: gpu_address_map.AddressMap,

    pub fn init(
        allocator: std.mem.Allocator,
        base: u64,
        size: u64,
        page_size: u64,
    ) Error!Space {
        return .{
            .addresses = try gpu_virtual_address.AddressSpace.init(allocator, base, size, page_size),
            .mappings = gpu_address_map.AddressMap.init(allocator),
        };
    }

    pub fn deinit(self: *Space) void {
        self.mappings.deinit();
        self.addresses.deinit();
        self.* = undefined;
    }

    /// Reserve an aligned guest range and map its logical resource bytes.
    /// Allocator padding stays reserved but inaccessible through this mapping.
    pub fn allocate(
        self: *Space,
        requested_size: u64,
        alignment: u64,
        resource: u64,
        resource_size: u64,
        resource_offset: u64,
    ) Error!Region {
        const allocation = try self.addresses.allocate(requested_size, alignment);
        errdefer self.addresses.release(allocation) catch {};
        const mapping = try self.mappings.map(
            allocation.address,
            requested_size,
            resource,
            resource_size,
            resource_offset,
        );
        return .{ .allocation = allocation, .mapping = mapping };
    }

    /// Reserve a caller-selected guest address, commonly for placed resources.
    pub fn reserve(
        self: *Space,
        guest_address: u64,
        requested_size: u64,
        resource: u64,
        resource_size: u64,
        resource_offset: u64,
    ) Error!Region {
        const allocation = try self.addresses.reserve(guest_address, requested_size);
        errdefer self.addresses.release(allocation) catch {};
        const mapping = try self.mappings.map(
            allocation.address,
            requested_size,
            resource,
            resource_size,
            resource_offset,
        );
        return .{ .allocation = allocation, .mapping = mapping };
    }

    /// Remove the resource mapping before returning its guest VA reservation.
    pub fn release(self: *Space, region: Region) Error!void {
        if (!self.mappings.owns(region.mapping)) return error.UnknownMapping;
        if (!self.addresses.owns(region.allocation)) return error.UnknownAllocation;
        try self.mappings.unmap(region.mapping);
        try self.addresses.release(region.allocation);
    }

    pub fn resolve(self: *const Space, guest_address: u64, size: u64) Error!gpu_address_map.ResolvedAddress {
        return self.mappings.resolve(guest_address, size);
    }
};

test "virtual memory composes guest allocation, resource translation, and release" {
    var space = try Space.init(std.testing.allocator, 0x5_0000_0000, 0x40000, 0x10000);
    defer space.deinit();

    const region = try space.allocate(0x18000, 0x20000, 0xA0, 0x30000, 0x8000);
    try std.testing.expectEqual(@as(u64, 0x20000), region.allocation.size);
    const resolved = try space.resolve(region.allocation.address + 0x1000, 0x1000);
    try std.testing.expectEqual(@as(u64, 0xA0), resolved.resource);
    try std.testing.expectEqual(@as(u64, 0x9000), resolved.offset);
    try std.testing.expectError(error.UnmappedAddress, space.resolve(region.allocation.address + 0x18000, 1));

    try space.release(region);
    const replacement = try space.allocate(0x1000, 0x10000, 0xB0, 0x1000, 0);
    try std.testing.expectEqual(@as(u64, region.allocation.address), replacement.allocation.address);
    try space.release(replacement);
}

test "virtual memory rolls back a guest reservation when resource mapping is invalid" {
    var space = try Space.init(std.testing.allocator, 0x6_0000_0000, 0x10000, 0x10000);
    defer space.deinit();

    try std.testing.expectError(error.ResourceRangeOutside, space.allocate(0x1000, 0x1000, 0xC0, 0x1000, 1));
    try std.testing.expectEqual(@as(usize, 0), space.addresses.liveCount());
    const region = try space.allocate(0x1000, 0x1000, 0xC0, 0x1000, 0);
    try space.release(region);
}

test "virtual memory requires mapping and allocation tokens to match" {
    var space = try Space.init(std.testing.allocator, 0x7_0000_0000, 0x20000, 0x10000);
    defer space.deinit();

    const region = try space.reserve(0x7_0000_0000, 0x1000, 0xD0, 0x1000, 0);
    var altered = region;
    altered.mapping.resource = 0xD1;
    try std.testing.expectError(error.UnknownMapping, space.release(altered));
    altered = region;
    altered.allocation.size += 0x1000;
    try std.testing.expectError(error.UnknownAllocation, space.release(altered));
    try space.release(region);
}
