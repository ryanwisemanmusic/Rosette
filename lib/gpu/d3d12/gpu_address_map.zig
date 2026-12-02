//! Checked mapping between guest GPU virtual addresses and backend resources.
//!
//! A mapped range stores a backend-owned resource token and byte offset. It
//! never casts the guest GPU address to a host pointer or exposes a Vulkan or
//! Metal handle to guest code. The D3D12 device frontend serializes updates
//! and delays unmapping until submitted queue work has retired.

const std = @import("std");

pub const Mapping = struct {
    id: u64,
    guest_address: u64,
    size: u64,
    resource: u64,
    resource_offset: u64,

    pub fn guestEnd(self: Mapping) u64 {
        return self.guest_address + self.size;
    }
};

pub const ResolvedAddress = struct {
    mapping_id: u64,
    resource: u64,
    offset: u64,
    size: u64,
};

pub const Error = error{
    ZeroSize,
    NullGuestAddress,
    NullResource,
    GuestAddressOverflow,
    ResourceRangeOverflow,
    ResourceRangeOutside,
    GuestRangeOverlap,
    UnmappedAddress,
    RangeCrossesMapping,
    UnknownMapping,
    MappingIdExhausted,
} || std.mem.Allocator.Error;

/// Sorted, non-overlapping guest VA map. A resource may be mapped into more
/// than one guest range; aliasing is an API-level decision made by the caller.
pub const AddressMap = struct {
    allocator: std.mem.Allocator,
    mappings: std.ArrayList(Mapping) = .empty,
    next_id: u64 = 1,

    pub fn init(allocator: std.mem.Allocator) AddressMap {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *AddressMap) void {
        self.mappings.deinit(self.allocator);
        self.* = undefined;
    }

    /// Map a guest VA interval to a bounded slice of one backend resource.
    pub fn map(
        self: *AddressMap,
        guest_address: u64,
        size: u64,
        resource: u64,
        resource_size: u64,
        resource_offset: u64,
    ) Error!Mapping {
        if (size == 0 or resource_size == 0) return error.ZeroSize;
        if (guest_address == 0) return error.NullGuestAddress;
        if (resource == 0) return error.NullResource;
        const guest_end = std.math.add(u64, guest_address, size) catch return error.GuestAddressOverflow;
        const resource_end = std.math.add(u64, resource_offset, size) catch return error.ResourceRangeOverflow;
        if (resource_end > resource_size) return error.ResourceRangeOutside;
        if (self.next_id == 0) return error.MappingIdExhausted;

        var insert_at: usize = 0;
        while (insert_at < self.mappings.items.len and
            self.mappings.items[insert_at].guest_address < guest_address) : (insert_at += 1)
        {}
        if (insert_at > 0 and self.mappings.items[insert_at - 1].guestEnd() > guest_address) {
            return error.GuestRangeOverlap;
        }
        if (insert_at < self.mappings.items.len and guest_end > self.mappings.items[insert_at].guest_address) {
            return error.GuestRangeOverlap;
        }

        try self.mappings.ensureUnusedCapacity(self.allocator, 1);
        const mapping = Mapping{
            .id = self.next_id,
            .guest_address = guest_address,
            .size = size,
            .resource = resource,
            .resource_offset = resource_offset,
        };
        insertAt(&self.mappings, insert_at, mapping);
        self.next_id +%= 1;
        return mapping;
    }

    /// Resolve an entire byte range inside one mapping. A range crossing two
    /// adjacent mappings is rejected so the caller cannot assume contiguity
    /// between distinct resources.
    pub fn resolve(self: *const AddressMap, guest_address: u64, size: u64) Error!ResolvedAddress {
        if (size == 0) return error.ZeroSize;
        if (guest_address == 0) return error.NullGuestAddress;
        const guest_end = std.math.add(u64, guest_address, size) catch return error.GuestAddressOverflow;

        for (self.mappings.items) |mapping| {
            if (guest_address < mapping.guest_address) break;
            if (guest_address >= mapping.guestEnd()) continue;
            if (guest_end > mapping.guestEnd()) return error.RangeCrossesMapping;
            const offset = std.math.add(u64, mapping.resource_offset, guest_address - mapping.guest_address) catch
                return error.ResourceRangeOverflow;
            return .{
                .mapping_id = mapping.id,
                .resource = mapping.resource,
                .offset = offset,
                .size = size,
            };
        }
        return error.UnmappedAddress;
    }

    /// Remove a complete mapping using its token; stale copies cannot remove a
    /// later mapping that happens to reuse the same guest address.
    pub fn unmap(self: *AddressMap, mapping: Mapping) Error!void {
        for (self.mappings.items, 0..) |live, index| {
            if (live.id != mapping.id) continue;
            if (!sameMapping(live, mapping)) return error.UnknownMapping;
            removeAt(&self.mappings, index);
            return;
        }
        return error.UnknownMapping;
    }

    pub fn owns(self: *const AddressMap, mapping: Mapping) bool {
        for (self.mappings.items) |live| {
            if (live.id == mapping.id) return sameMapping(live, mapping);
        }
        return false;
    }
};

fn sameMapping(a: Mapping, b: Mapping) bool {
    return a.id == b.id and a.guest_address == b.guest_address and a.size == b.size and
        a.resource == b.resource and a.resource_offset == b.resource_offset;
}

fn insertAt(list: anytype, index: usize, value: Mapping) void {
    const old_len = list.items.len;
    list.items.len = old_len + 1;
    var cursor = old_len;
    while (cursor > index) : (cursor -= 1) list.items[cursor] = list.items[cursor - 1];
    list.items[index] = value;
}

fn removeAt(list: anytype, index: usize) void {
    var cursor = index;
    while (cursor + 1 < list.items.len) : (cursor += 1) list.items[cursor] = list.items[cursor + 1];
    list.items.len -= 1;
}

test "GPU VA map resolves bounded resource offsets without pointer casts" {
    var map = AddressMap.init(std.testing.allocator);
    defer map.deinit();

    const mapping = try map.map(0x1_0000_0000, 0x20000, 0xA11, 0x80000, 0x30000);
    const resolved = try map.resolve(0x1_0000_4000, 0x1000);
    try std.testing.expectEqual(mapping.id, resolved.mapping_id);
    try std.testing.expectEqual(@as(u64, 0xA11), resolved.resource);
    try std.testing.expectEqual(@as(u64, 0x34000), resolved.offset);
    try std.testing.expectEqual(@as(u64, 0x1000), resolved.size);
}

test "GPU VA map rejects overlap, crossing ranges, and backing overflow" {
    var map = AddressMap.init(std.testing.allocator);
    defer map.deinit();

    _ = try map.map(0x2_0000_0000, 0x1000, 1, 0x4000, 0x1000);
    _ = try map.map(0x2_0000_2000, 0x1000, 2, 0x4000, 0);
    try std.testing.expectError(error.GuestRangeOverlap, map.map(0x2_0000_0800, 0x1000, 3, 0x4000, 0));
    try std.testing.expectError(error.RangeCrossesMapping, map.resolve(0x2_0000_0F00, 0x1200));
    try std.testing.expectError(error.UnmappedAddress, map.resolve(0x2_0000_1000, 0x1000));
    try std.testing.expectError(error.ResourceRangeOutside, map.map(0x2_0000_4000, 0x1000, 4, 0x1000, 0x800));
}

test "GPU VA map unmap requires a live mapping token" {
    var map = AddressMap.init(std.testing.allocator);
    defer map.deinit();

    const first = try map.map(0x3_0000_0000, 0x1000, 0x55, 0x2000, 0);
    var stale = first;
    stale.resource = 0x66;
    try std.testing.expectError(error.UnknownMapping, map.unmap(stale));
    try map.unmap(first);
    const replacement = try map.map(0x3_0000_0000, 0x1000, 0x66, 0x2000, 0);
    try std.testing.expectError(error.UnknownMapping, map.unmap(first));
    try map.unmap(replacement);
}
