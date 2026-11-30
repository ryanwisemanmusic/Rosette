//! Rosette-owned identities and fence-aware lifetime for Vulkan D3D12 resources.
//!
//! Guest GPU addresses and guest COM pointers must never contain Vulkan
//! handles. This registry gives the guest adapter a compact generation token,
//! retains the host object while command recording holds a lease, and delays
//! destruction until the completed queue serial has passed the resource's
//! last submitted use. The caller still owns command submission and fence
//! advancement; this module cannot infer GPU completion.

const std = @import("std");
const resource_allocator = @import("d3d12_resource_allocator");

pub const ResourceHandle = struct {
    /// One-based slot; zero is reserved as an invalid handle.
    index: u32,
    generation: u32,

    pub fn raw(self: ResourceHandle) u64 {
        return (@as(u64, self.generation) << 32) | self.index;
    }

    pub fn fromRaw(value: u64) ?ResourceHandle {
        const index: u32 = @truncate(value);
        const generation: u32 = @truncate(value >> 32);
        if (index == 0 or generation == 0) return null;
        return .{ .index = index, .generation = generation };
    }
};

pub const ResourceView = union(enum) {
    buffer: resource_allocator.BoundBuffer,
    image: resource_allocator.BoundImage,

    fn fromResource(resource: resource_allocator.Resource) ResourceView {
        return switch (resource) {
            .buffer => |buffer| .{ .buffer = buffer },
            .image => |image| .{ .image = image },
        };
    }
};

pub const Error = resource_allocator.Error || std.mem.Allocator.Error || error{
    InvalidHandle,
    StaleHandle,
    ResourceRetiring,
    LeaseCountExhausted,
    NoRecordableResource,
    SubmissionSerialRequired,
    ActiveUseLease,
};

const Slot = struct {
    generation: u32 = 0,
    resource: ?resource_allocator.Resource = null,
    active_leases: u32 = 0,
    last_submission_serial: u64 = 0,
    retiring: bool = false,
};

pub const Registry = struct {
    allocator: std.mem.Allocator,
    context: resource_allocator.ResourceContext,
    mutex: std.atomic.Mutex = .unlocked,
    slots: std.ArrayList(Slot) = .empty,

    pub fn init(allocator: std.mem.Allocator, context: resource_allocator.ResourceContext) Registry {
        return .{ .allocator = allocator, .context = context };
    }

    /// Create and bind the Vulkan resource before publishing its generation
    /// token. Failed table growth destroys the just-created object.
    pub fn create(
        self: *Registry,
        description: resource_allocator.Description,
        heap: resource_allocator.HeapClass,
    ) Error!ResourceHandle {
        var resource = try resource_allocator.createFromContext(self.context, description, heap);
        errdefer resource.deinit(self.context.device, self.context.dispatch);

        lock(&self.mutex);
        defer self.mutex.unlock();
        for (self.slots.items, 0..) |*slot, slot_index| {
            if (slot.resource != null or slot.generation == std.math.maxInt(u32)) continue;
            slot.generation += 1;
            slot.resource = resource;
            slot.active_leases = 0;
            slot.last_submission_serial = 0;
            slot.retiring = false;
            return .{ .index = @intCast(slot_index + 1), .generation = slot.generation };
        }

        if (self.slots.items.len >= std.math.maxInt(u32)) return error.OutOfMemory;
        try self.slots.append(self.allocator, .{ .generation = 1, .resource = resource });
        return .{ .index = @intCast(self.slots.items.len), .generation = 1 };
    }

    /// Resolve and pin a live resource for one CPU command-recording interval.
    /// A retiring resource rejects new leases but remains available to leases
    /// already acquired before `destroy` was requested.
    pub fn acquire(self: *Registry, handle: ResourceHandle) Error!Lease {
        lock(&self.mutex);
        defer self.mutex.unlock();
        const slot = try self.findSlot(handle);
        if (slot.retiring) return error.ResourceRetiring;
        if (slot.active_leases == std.math.maxInt(u32)) return error.LeaseCountExhausted;
        const resource = slot.resource orelse return error.StaleHandle;
        slot.active_leases += 1;
        return .{
            .registry = self,
            .handle = handle,
            .view = ResourceView.fromResource(resource),
            .active = true,
        };
    }

    /// Request destruction. The backend object is reclaimed by `collect` only
    /// after all recorder leases end and the completed serial reaches its last
    /// submitted use.
    pub fn destroy(self: *Registry, handle: ResourceHandle) Error!void {
        lock(&self.mutex);
        defer self.mutex.unlock();
        const slot = try self.findSlot(handle);
        if (slot.retiring) return error.ResourceRetiring;
        slot.retiring = true;
    }

    /// Reclaim all retired objects proven idle by the caller's fence tracker.
    /// Returns the number of resources destroyed.
    pub fn collect(self: *Registry, completed_submission_serial: u64) usize {
        var destroyed: usize = 0;
        var slot_index: usize = 0;
        while (true) : (slot_index += 1) {
            lock(&self.mutex);
            if (slot_index >= self.slots.items.len) {
                self.mutex.unlock();
                break;
            }
            const slot = &self.slots.items[slot_index];
            if (!slot.retiring or slot.active_leases != 0 or
                slot.last_submission_serial > completed_submission_serial)
            {
                self.mutex.unlock();
                continue;
            }
            var retired = slot.resource;
            slot.resource = null;
            slot.retiring = false;
            slot.last_submission_serial = 0;
            self.mutex.unlock();
            if (retired) |*resource| resource.deinit(self.context.device, self.context.dispatch);
            destroyed += 1;
        }
        return destroyed;
    }

    /// Tear down the table after the owning device has been made idle. This
    /// explicit name puts the queue-idle precondition at the call site.
    pub fn deinitAfterDeviceIdle(self: *Registry) Error!void {
        lock(&self.mutex);
        for (self.slots.items) |slot| {
            if (slot.active_leases != 0) {
                self.mutex.unlock();
                return error.ActiveUseLease;
            }
        }
        self.mutex.unlock();
        // The owner must have stopped concurrent registry calls as part of
        // device teardown, in addition to waiting for the queue to become idle.
        for (self.slots.items) |*slot| {
            if (slot.resource) |*resource| resource.deinit(self.context.device, self.context.dispatch);
            slot.resource = null;
        }
        self.slots.deinit(self.allocator);
        self.* = undefined;
    }

    fn findSlot(self: *Registry, handle: ResourceHandle) Error!*Slot {
        if (handle.index == 0 or handle.generation == 0) return error.InvalidHandle;
        const slot_index: usize = @as(usize, handle.index) - 1;
        if (slot_index >= self.slots.items.len) return error.StaleHandle;
        const slot = &self.slots.items[slot_index];
        if (slot.generation != handle.generation or slot.resource == null) return error.StaleHandle;
        return slot;
    }

    fn finishLease(self: *Registry, handle: ResourceHandle, serial: ?u64) Error!void {
        lock(&self.mutex);
        defer self.mutex.unlock();
        const slot = try self.findSlot(handle);
        if (slot.active_leases == 0) return error.NoRecordableResource;
        if (serial) |value| {
            if (value == 0) return error.SubmissionSerialRequired;
            slot.last_submission_serial = @max(slot.last_submission_serial, value);
        }
        slot.active_leases -= 1;
    }
};

fn lock(mutex: *std.atomic.Mutex) void {
    while (!mutex.tryLock()) std.atomic.spinLoopHint();
}

pub const Lease = struct {
    registry: *Registry,
    handle: ResourceHandle,
    view: ResourceView,
    active: bool,

    /// Finish a recording lease after the work is submitted with this queue
    /// serial. A later `collect` must use a completion value from that queue.
    pub fn submitted(self: *Lease, serial: u64) Error!void {
        if (!self.active) return error.NoRecordableResource;
        try self.registry.finishLease(self.handle, serial);
        self.active = false;
    }

    /// Finish a lease when recording was discarded and no queue work refers
    /// to the resource.
    pub fn discard(self: *Lease) Error!void {
        if (!self.active) return error.NoRecordableResource;
        try self.registry.finishLease(self.handle, null);
        self.active = false;
    }
};

const Mock = struct {
    next_handle: u64 = 1,
    destroys: u32 = 0,
    frees: u32 = 0,
    binds: u32 = 0,
    requirements: resource_allocator.Vk.MemoryRequirements = .{
        .size = 4096,
        .alignment = 256,
        .memory_type_bits = 0b1,
    },

    fn from(device: resource_allocator.Device) *@This() {
        return @ptrCast(@alignCast(device.?));
    }

    fn createBuffer(device: resource_allocator.Device, _: *const resource_allocator.Vk.BufferCreateInfo, _: ?*const anyopaque, output: *resource_allocator.Vk.Buffer) callconv(.c) resource_allocator.Vk.Result {
        const mock = from(device);
        output.* = mock.next_handle;
        mock.next_handle += 1;
        return resource_allocator.Vk.SUCCESS;
    }

    fn destroyBuffer(device: resource_allocator.Device, _: resource_allocator.Vk.Buffer, _: ?*const anyopaque) callconv(.c) void {
        from(device).destroys += 1;
    }

    fn getBufferRequirements(device: resource_allocator.Device, _: resource_allocator.Vk.Buffer, output: *resource_allocator.Vk.MemoryRequirements) callconv(.c) void {
        output.* = from(device).requirements;
    }

    fn allocateMemory(device: resource_allocator.Device, _: *const resource_allocator.Vk.MemoryAllocateInfo, _: ?*const anyopaque, output: *resource_allocator.Vk.DeviceMemory) callconv(.c) resource_allocator.Vk.Result {
        const mock = from(device);
        output.* = mock.next_handle;
        mock.next_handle += 1;
        return resource_allocator.Vk.SUCCESS;
    }

    fn freeMemory(device: resource_allocator.Device, _: resource_allocator.Vk.DeviceMemory, _: ?*const anyopaque) callconv(.c) void {
        from(device).frees += 1;
    }

    fn bindBuffer(device: resource_allocator.Device, _: resource_allocator.Vk.Buffer, _: resource_allocator.Vk.DeviceMemory, _: u64) callconv(.c) resource_allocator.Vk.Result {
        from(device).binds += 1;
        return resource_allocator.Vk.SUCCESS;
    }

    fn dispatch() resource_allocator.Dispatch {
        return .{
            .create_buffer = createBuffer,
            .destroy_buffer = destroyBuffer,
            .get_buffer_memory_requirements = getBufferRequirements,
            .create_image = undefined,
            .destroy_image = undefined,
            .get_image_memory_requirements = undefined,
            .allocate_memory = allocateMemory,
            .free_memory = freeMemory,
            .bind_buffer_memory = bindBuffer,
            .bind_image_memory = undefined,
        };
    }

    fn context(mock: *Mock) resource_allocator.ResourceContext {
        const abi = resource_allocator.Vk;
        var memory = abi.PhysicalDeviceMemoryProperties{ .memory_type_count = 1 };
        memory.memory_types[0] = .{ .property_flags = abi.MEMORY_PROPERTY_DEVICE_LOCAL_BIT };
        return .{
            .physical_device = @ptrFromInt(1),
            .device = @ptrCast(mock),
            .graphics_queue = @ptrFromInt(1),
            .graphics_queue_family = 0,
            .memory_properties = memory,
            .dispatch = dispatch(),
        };
    }
};

fn testDescription() resource_allocator.Description {
    return .{
        .dimension = @import("d3d12_backend").resource_desc.Dimension.buffer,
        .width = 4096,
        .layout = @import("d3d12_backend").resource_desc.Layout.row_major,
    };
}

test "registry defers destruction until leases and submitted serials retire" {
    var mock = Mock{};
    var registry = Registry.init(std.testing.allocator, Mock.context(&mock));
    const handle = try registry.create(testDescription(), .device_local);
    var lease = try registry.acquire(handle);
    try std.testing.expectError(error.InvalidHandle, registry.acquire(.{ .index = 0, .generation = 1 }));
    try registry.destroy(handle);
    try std.testing.expectError(error.ResourceRetiring, registry.acquire(handle));
    try std.testing.expectEqual(@as(usize, 0), registry.collect(100));
    try lease.submitted(7);
    try std.testing.expectEqual(@as(usize, 0), registry.collect(6));
    try std.testing.expectEqual(@as(usize, 1), registry.collect(7));
    try std.testing.expectEqual(@as(u32, 1), mock.destroys);
    try std.testing.expectEqual(@as(u32, 1), mock.frees);
    try std.testing.expectError(error.StaleHandle, registry.acquire(handle));

    const replacement = try registry.create(testDescription(), .device_local);
    try std.testing.expectEqual(handle.index, replacement.index);
    try std.testing.expect(handle.generation != replacement.generation);
    try std.testing.expectError(error.StaleHandle, registry.destroy(handle));
    try registry.destroy(replacement);
    try std.testing.expectEqual(@as(usize, 1), registry.collect(0));
    try registry.deinitAfterDeviceIdle();
}

test "registry rejects device teardown while a recording lease remains active" {
    var mock = Mock{};
    var registry = Registry.init(std.testing.allocator, Mock.context(&mock));
    const handle = try registry.create(testDescription(), .device_local);
    var lease = try registry.acquire(handle);
    try std.testing.expectError(error.ActiveUseLease, registry.deinitAfterDeviceIdle());
    try lease.discard();
    try registry.deinitAfterDeviceIdle();
    try std.testing.expectEqual(@as(u32, 1), mock.destroys);
    try std.testing.expectEqual(@as(u32, 1), mock.frees);
}
