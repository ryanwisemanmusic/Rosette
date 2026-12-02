//! Backend-neutral D3D12 descriptor-heap addressing and copy validation.
//!
//! This module models guest descriptor handles as opaque integer addresses.
//! It validates heap ranges before a D3D12 frontend reads or writes guest
//! descriptors, and leaves descriptor payload interpretation to the frontend
//! and host adapter. It does not claim that a Metal descriptor/argument buffer
//! has been created.

const std = @import("std");

pub const HeapType = enum(u32) {
    cbv_srv_uav = 0,
    sampler = 1,
    render_target = 2,
    depth_stencil = 3,
};

pub const HeapFlag = struct {
    pub const none: u32 = 0;
    pub const shader_visible: u32 = 1;
    const known: u32 = shader_visible;
};

pub const Description = struct {
    heap_type: u32,
    descriptor_count: u32,
    flags: u32 = HeapFlag.none,
    node_mask: u32 = 0,
};

pub const Handles = struct {
    cpu_base: u64,
    gpu_base: u64 = 0,
    descriptor_increment: u32,
};

pub const HandleDomain = enum { cpu, gpu };

pub const ResolvedHandle = struct {
    index: u32,
    domain: HandleDomain,
};

pub const Error = error{
    UnknownHeapType,
    EmptyHeap,
    UnknownHeapFlags,
    ShaderVisibleHeapType,
    MissingCpuBase,
    MissingGpuBase,
    ZeroDescriptorIncrement,
    HeapAddressOverflow,
    HandleOutsideHeap,
    HandleNotAtDescriptorBoundary,
    GpuHandleUnavailable,
    EmptyRange,
    RangeOutsideHeap,
    HeapTypeMismatch,
};

pub const Heap = struct {
    description: Description,
    handles: Handles,
    heap_type: HeapType,
    shader_visible: bool,
    cpu_end: u64,
    gpu_end: ?u64,

    /// Validate the guest-visible handle arithmetic once, at heap creation.
    /// Every later handle operation is then bounded by this admitted range.
    pub fn init(description: Description, handles: Handles) Error!Heap {
        if (description.heap_type > @intFromEnum(HeapType.depth_stencil)) return error.UnknownHeapType;
        const heap_type: HeapType = @enumFromInt(description.heap_type);
        if (description.descriptor_count == 0) return error.EmptyHeap;
        if ((description.flags & ~HeapFlag.known) != 0) return error.UnknownHeapFlags;
        if (handles.cpu_base == 0) return error.MissingCpuBase;
        if (handles.descriptor_increment == 0) return error.ZeroDescriptorIncrement;

        const shader_visible = (description.flags & HeapFlag.shader_visible) != 0;
        if (shader_visible and heap_type != .cbv_srv_uav and heap_type != .sampler) {
            return error.ShaderVisibleHeapType;
        }
        if (shader_visible and handles.gpu_base == 0) return error.MissingGpuBase;

        const byte_length = std.math.mul(u64, description.descriptor_count, handles.descriptor_increment) catch
            return error.HeapAddressOverflow;
        const cpu_end = std.math.add(u64, handles.cpu_base, byte_length) catch return error.HeapAddressOverflow;
        const gpu_end = if (shader_visible)
            try checkedEnd(handles.gpu_base, byte_length)
        else
            null;

        return .{
            .description = description,
            .handles = handles,
            .heap_type = heap_type,
            .shader_visible = shader_visible,
            .cpu_end = cpu_end,
            .gpu_end = gpu_end,
        };
    }

    pub fn handleAt(self: Heap, domain: HandleDomain, index: u32) Error!u64 {
        if (index >= self.description.descriptor_count) return error.HandleOutsideHeap;
        const base = switch (domain) {
            .cpu => self.handles.cpu_base,
            .gpu => if (self.shader_visible) self.handles.gpu_base else return error.GpuHandleUnavailable,
        };
        const offset = std.math.mul(u64, index, @as(u64, self.handles.descriptor_increment)) catch return error.HeapAddressOverflow;
        return std.math.add(u64, base, offset) catch error.HeapAddressOverflow;
    }

    pub fn resolve(self: Heap, domain: HandleDomain, handle: u64) Error!ResolvedHandle {
        const base = switch (domain) {
            .cpu => self.handles.cpu_base,
            .gpu => if (self.gpu_end != null) self.handles.gpu_base else return error.GpuHandleUnavailable,
        };
        const end = switch (domain) {
            .cpu => self.cpu_end,
            .gpu => self.gpu_end orelse return error.GpuHandleUnavailable,
        };
        if (handle < base or handle >= end) return error.HandleOutsideHeap;
        const offset = handle - base;
        const increment: u64 = self.handles.descriptor_increment;
        if (offset % increment != 0) return error.HandleNotAtDescriptorBoundary;
        const index = offset / increment;
        if (index >= self.description.descriptor_count) return error.HandleOutsideHeap;
        return .{ .index = @intCast(index), .domain = domain };
    }

    /// Validate an entire descriptor range from its first slot. The returned
    /// range is half-open and safe to use for a frontend-side copy or update.
    pub fn resolveRange(self: Heap, domain: HandleDomain, first_handle: u64, count: u32) Error!ResolvedRange {
        if (count == 0) return error.EmptyRange;
        const first = try self.resolve(domain, first_handle);
        if (count > self.description.descriptor_count - first.index) return error.RangeOutsideHeap;
        return .{ .first = first, .count = count };
    }
};

pub const ResolvedRange = struct {
    first: ResolvedHandle,
    count: u32,

    pub fn endExclusive(self: ResolvedRange) u32 {
        return self.first.index + self.count;
    }
};

pub const Copy = struct {
    source: ResolvedRange,
    destination: ResolvedRange,
};

pub fn validateCopy(
    source_heap: Heap,
    source_handle: u64,
    destination_heap: Heap,
    destination_handle: u64,
    count: u32,
) Error!Copy {
    if (source_heap.heap_type != destination_heap.heap_type) return error.HeapTypeMismatch;
    return .{
        .source = try source_heap.resolveRange(.cpu, source_handle, count),
        .destination = try destination_heap.resolveRange(.cpu, destination_handle, count),
    };
}

fn checkedEnd(base: u64, length: u64) Error!u64 {
    return std.math.add(u64, base, length) catch error.HeapAddressOverflow;
}

test "heap admits CPU handles and only exposes GPU handles for shader-visible heaps" {
    const cpu_heap = try Heap.init(.{ .heap_type = 2, .descriptor_count = 4 }, .{
        .cpu_base = 0x1000,
        .descriptor_increment = 32,
    });
    try std.testing.expectEqual(@as(u64, 0x1040), try cpu_heap.handleAt(.cpu, 2));
    try std.testing.expectError(error.GpuHandleUnavailable, cpu_heap.handleAt(.gpu, 0));

    const shader_heap = try Heap.init(.{
        .heap_type = 0,
        .descriptor_count = 8,
        .flags = HeapFlag.shader_visible,
    }, .{ .cpu_base = 0x2000, .gpu_base = 0xA000, .descriptor_increment = 32 });
    try std.testing.expectEqual(@as(u64, 0xA0E0), try shader_heap.handleAt(.gpu, 7));
}

test "handle resolution rejects foreign, interior and one-past-end handles" {
    const heap = try Heap.init(.{ .heap_type = 0, .descriptor_count = 3 }, .{
        .cpu_base = 0x1000,
        .descriptor_increment = 32,
    });
    try std.testing.expectEqual(@as(u32, 1), (try heap.resolve(.cpu, 0x1020)).index);
    try std.testing.expectError(error.HandleNotAtDescriptorBoundary, heap.resolve(.cpu, 0x1010));
    try std.testing.expectError(error.HandleOutsideHeap, heap.resolve(.cpu, 0x1060));
    try std.testing.expectError(error.HandleOutsideHeap, heap.resolve(.cpu, 0x0FE0));
    try std.testing.expectError(error.HandleOutsideHeap, heap.handleAt(.cpu, 3));
}

test "descriptor range and copy validation preserve bounds and heap type" {
    const source = try Heap.init(.{ .heap_type = 0, .descriptor_count = 6 }, .{
        .cpu_base = 0x1000,
        .descriptor_increment = 16,
    });
    const destination = try Heap.init(.{ .heap_type = 0, .descriptor_count = 4 }, .{
        .cpu_base = 0x4000,
        .descriptor_increment = 16,
    });
    const copy = try validateCopy(source, 0x1020, destination, 0x4010, 3);
    try std.testing.expectEqual(@as(u32, 2), copy.source.first.index);
    try std.testing.expectEqual(@as(u32, 1), copy.destination.first.index);
    try std.testing.expectEqual(@as(u32, 5), copy.source.endExclusive());
    try std.testing.expectError(error.RangeOutsideHeap, source.resolveRange(.cpu, 0x1050, 2));
    try std.testing.expectError(error.EmptyRange, source.resolveRange(.cpu, 0x1000, 0));

    const sampler = try Heap.init(.{ .heap_type = 1, .descriptor_count = 4 }, .{
        .cpu_base = 0x8000,
        .descriptor_increment = 16,
    });
    try std.testing.expectError(error.HeapTypeMismatch, validateCopy(source, 0x1000, sampler, 0x8000, 1));
}

test "invalid heap shapes and overflowing handle ranges are rejected" {
    try std.testing.expectError(error.EmptyHeap, Heap.init(.{ .heap_type = 0, .descriptor_count = 0 }, .{
        .cpu_base = 1,
        .descriptor_increment = 1,
    }));
    try std.testing.expectError(error.ShaderVisibleHeapType, Heap.init(.{
        .heap_type = 2,
        .descriptor_count = 1,
        .flags = HeapFlag.shader_visible,
    }, .{ .cpu_base = 1, .gpu_base = 2, .descriptor_increment = 1 }));
    try std.testing.expectError(error.MissingGpuBase, Heap.init(.{
        .heap_type = 0,
        .descriptor_count = 1,
        .flags = HeapFlag.shader_visible,
    }, .{ .cpu_base = 1, .descriptor_increment = 1 }));
    try std.testing.expectError(error.HeapAddressOverflow, Heap.init(.{ .heap_type = 0, .descriptor_count = 2 }, .{
        .cpu_base = std.math.maxInt(u64) - 7,
        .descriptor_increment = 8,
    }));
}
