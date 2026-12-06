//! Vulkan resource allocation for admitted D3D12 buffer and image plans.
//!
//! This is the first host-object stage after `d3d12_resource_plan`: create the
//! VkBuffer/VkImage, query the driver's memory requirements, choose a memory
//! type from queried properties, allocate it, and bind it. It does not map
//! guest GPU virtual addresses, implement placed-resource aliasing, map host
//! upload memory, or make Xbox tiled resources executable. The caller must
//! retire queue work before destroying a returned resource.

const std = @import("std");
const resource_plan = @import("d3d12_resource_plan");
const abi = resource_plan.VulkanAbi;

pub const HeapClass = enum {
    /// D3D12 DEFAULT-like memory. Require device-local memory.
    device_local,
    /// D3D12 UPLOAD-like memory. Require host visibility; coherent is preferred.
    upload,
    /// D3D12 READBACK-like memory. Require host visibility; cached is preferred.
    readback,
};

pub const Dispatch = abi.ResourceDispatch;
pub const Device = abi.Device;
pub const ResourceContext = abi.ResourceContext;
pub const CommandContext = abi.CommandContext;
pub const CommandDispatch = abi.CommandDispatch;
pub const Description = resource_plan.Description;
pub const Vk = abi;

pub const Error = resource_plan.Error || error{
    BackendObjectCreationFailed,
    BackendMemoryAllocationFailed,
    BackendMemoryBindingFailed,
    InvalidMemoryRequirements,
    NoCompatibleMemoryType,
};

pub const BoundBuffer = struct {
    handle: abi.Buffer,
    memory: abi.DeviceMemory,
    memory_type_index: u32,
    allocation_size: u64,
    requirements_alignment: u64,
};

pub const BoundImage = struct {
    handle: abi.Image,
    memory: abi.DeviceMemory,
    memory_type_index: u32,
    allocation_size: u64,
    requirements_alignment: u64,
};

pub const AllocationInfo = struct {
    size_in_bytes: u64,
    alignment: u64,
};

pub const Resource = union(enum) {
    buffer: BoundBuffer,
    image: BoundImage,

    /// Destroy the resource before freeing its bound memory, as required by
    /// Vulkan. Queue-idle/fence retirement remains the owner's responsibility.
    pub fn deinit(self: *Resource, device: abi.Device, dispatch: Dispatch) void {
        switch (self.*) {
            .buffer => |bound| {
                dispatch.destroy_buffer(device, bound.handle, null);
                dispatch.free_memory(device, bound.memory, null);
            },
            .image => |bound| {
                dispatch.destroy_image(device, bound.handle, null);
                dispatch.free_memory(device, bound.memory, null);
            },
        }
        self.* = undefined;
    }
};

/// Create and bind one resource using the driver's reported memory type bits.
/// Memory type selection is deterministic and prefers coherent upload memory
/// and cached readback memory only after satisfying the required property.
pub fn create(
    device: abi.Device,
    physical_memory: abi.PhysicalDeviceMemoryProperties,
    description: resource_plan.Description,
    heap: HeapClass,
    dispatch: Dispatch,
) Error!Resource {
    const plan = try resource_plan.make(description);
    return switch (plan) {
        .buffer => |buffer| try createBuffer(device, physical_memory, buffer, heap, dispatch),
        .image => |image| try createImage(device, physical_memory, image, heap, dispatch),
    };
}

/// Allocate from a device context borrowed from the native presenter. The
/// context is intentionally refused until its instance/surface/device/queue/
/// swapchain chain is ready, so callers cannot turn a partial bring-up into a
/// usable D3D12 resource.
pub fn createFromContext(
    context: abi.ResourceContext,
    description: resource_plan.Description,
    heap: HeapClass,
) Error!Resource {
    return create(
        context.device,
        context.memory_properties,
        description,
        heap,
        context.dispatch,
    );
}

/// Query the active Vulkan adapter for the allocation needed by this
/// translated D3D12 resource. Buffers use D3D12's portable 64 KiB rule;
/// textures are created temporarily and sized from the driver's actual
/// VkMemoryRequirements, then immediately destroyed without allocating memory.
pub fn queryAllocationInfoFromContext(
    context: abi.ResourceContext,
    description: resource_plan.Description,
) Error!AllocationInfo {
    const plan = try resource_plan.make(description);
    return switch (plan) {
        .buffer => |buffer| .{
            .size_in_bytes = alignUp(buffer.size, buffer.guest_alignment) orelse return error.InvalidMemoryRequirements,
            .alignment = buffer.guest_alignment,
        },
        .image => |image| try queryImageAllocationInfo(context.device, image, context.dispatch),
    };
}

fn queryImageAllocationInfo(
    device: abi.Device,
    plan: resource_plan.ImagePlan,
    dispatch: Dispatch,
) Error!AllocationInfo {
    var image: abi.Image = abi.null_handle;
    const create_info = imageCreateInfo(plan);
    if (dispatch.create_image(device, &create_info, null, &image) != abi.SUCCESS or image == abi.null_handle) {
        return error.BackendObjectCreationFailed;
    }
    defer dispatch.destroy_image(device, image, null);

    var requirements = abi.MemoryRequirements{};
    dispatch.get_image_memory_requirements(device, image, &requirements);
    if (requirements.size == 0 or requirements.alignment == 0 or
        !isPowerOfTwo(requirements.alignment) or requirements.memory_type_bits == 0)
    {
        return error.InvalidMemoryRequirements;
    }

    // D3D12 exposes 4 KiB, 64 KiB, and 4 MiB placement alignments. Honor both
    // the guest descriptor and the host driver's requirement; refuse a host
    // requirement that cannot be represented by the virtual D3D12 contract.
    const alignment = @max(plan.guest_alignment, requirements.alignment);
    if (!isPowerOfTwo(alignment) or alignment > 4 * 1024 * 1024) {
        return error.InvalidMemoryRequirements;
    }
    const size = alignUp(requirements.size, alignment) orelse return error.InvalidMemoryRequirements;
    return .{ .size_in_bytes = size, .alignment = alignment };
}

fn imageCreateInfo(plan: resource_plan.ImagePlan) abi.ImageCreateInfo {
    return .{
        .image_type = plan.image_type,
        .format = plan.format,
        .extent = .{ .width = plan.width, .height = plan.height, .depth = plan.depth },
        .mip_levels = plan.mip_levels,
        .array_layers = plan.array_layers,
        .samples = plan.samples,
        .tiling = plan.tiling,
        .usage = plan.usage,
    };
}

fn createBuffer(
    device: abi.Device,
    physical_memory: abi.PhysicalDeviceMemoryProperties,
    plan: resource_plan.BufferPlan,
    heap: HeapClass,
    dispatch: Dispatch,
) Error!Resource {
    var buffer: abi.Buffer = abi.null_handle;
    const create_info = abi.BufferCreateInfo{
        .size = plan.size,
        .usage = plan.usage,
    };
    if (dispatch.create_buffer(device, &create_info, null, &buffer) != abi.SUCCESS or buffer == abi.null_handle) {
        return error.BackendObjectCreationFailed;
    }
    errdefer dispatch.destroy_buffer(device, buffer, null);

    var requirements = abi.MemoryRequirements{};
    dispatch.get_buffer_memory_requirements(device, buffer, &requirements);
    const memory_type = try chooseMemoryType(physical_memory, requirements.memory_type_bits, heap);
    const memory = try allocateAndBind(
        device,
        requirements,
        memory_type,
        dispatch.allocate_memory,
        dispatch.free_memory,
        struct {
            fn bind(d: abi.Device, resource: abi.Buffer, memory_handle: abi.DeviceMemory, offset: u64, f: abi.PfnBindBufferMemory) abi.Result {
                return f(d, resource, memory_handle, offset);
            }
        }.bind,
        buffer,
        dispatch.bind_buffer_memory,
    );
    return .{ .buffer = .{
        .handle = buffer,
        .memory = memory,
        .memory_type_index = memory_type,
        .allocation_size = requirements.size,
        .requirements_alignment = requirements.alignment,
    } };
}

fn createImage(
    device: abi.Device,
    physical_memory: abi.PhysicalDeviceMemoryProperties,
    plan: resource_plan.ImagePlan,
    heap: HeapClass,
    dispatch: Dispatch,
) Error!Resource {
    var image: abi.Image = abi.null_handle;
    const create_info = imageCreateInfo(plan);
    if (dispatch.create_image(device, &create_info, null, &image) != abi.SUCCESS or image == abi.null_handle) {
        return error.BackendObjectCreationFailed;
    }
    errdefer dispatch.destroy_image(device, image, null);

    var requirements = abi.MemoryRequirements{};
    dispatch.get_image_memory_requirements(device, image, &requirements);
    const memory_type = try chooseMemoryType(physical_memory, requirements.memory_type_bits, heap);
    const memory = try allocateAndBind(
        device,
        requirements,
        memory_type,
        dispatch.allocate_memory,
        dispatch.free_memory,
        struct {
            fn bind(d: abi.Device, resource: abi.Image, memory_handle: abi.DeviceMemory, offset: u64, f: abi.PfnBindImageMemory) abi.Result {
                return f(d, resource, memory_handle, offset);
            }
        }.bind,
        image,
        dispatch.bind_image_memory,
    );
    return .{ .image = .{
        .handle = image,
        .memory = memory,
        .memory_type_index = memory_type,
        .allocation_size = requirements.size,
        .requirements_alignment = requirements.alignment,
    } };
}

fn allocateAndBind(
    device: abi.Device,
    requirements: abi.MemoryRequirements,
    memory_type_index: u32,
    allocate_memory: abi.PfnAllocateMemory,
    free_memory: abi.PfnFreeMemory,
    comptime bind: anytype,
    resource_handle: anytype,
    bind_memory: anytype,
) Error!abi.DeviceMemory {
    if (requirements.size == 0 or requirements.alignment == 0 or
        !isPowerOfTwo(requirements.alignment) or requirements.memory_type_bits == 0)
    {
        return error.InvalidMemoryRequirements;
    }
    var memory: abi.DeviceMemory = abi.null_handle;
    const allocate_info = abi.MemoryAllocateInfo{
        .allocation_size = requirements.size,
        .memory_type_index = memory_type_index,
    };
    if (allocate_memory(device, &allocate_info, null, &memory) != abi.SUCCESS or memory == abi.null_handle) {
        return error.BackendMemoryAllocationFailed;
    }
    errdefer free_memory(device, memory, null);
    if (bind(device, resource_handle, memory, 0, bind_memory) != abi.SUCCESS) {
        return error.BackendMemoryBindingFailed;
    }
    return memory;
}

fn chooseMemoryType(
    properties: abi.PhysicalDeviceMemoryProperties,
    type_bits: u32,
    heap: HeapClass,
) Error!u32 {
    const required: u32 = switch (heap) {
        .device_local => abi.MEMORY_PROPERTY_DEVICE_LOCAL_BIT,
        .upload, .readback => abi.MEMORY_PROPERTY_HOST_VISIBLE_BIT,
    };
    const preferred: u32 = switch (heap) {
        .device_local => 0,
        .upload => abi.MEMORY_PROPERTY_HOST_COHERENT_BIT,
        .readback => abi.MEMORY_PROPERTY_HOST_CACHED_BIT,
    };
    var fallback: ?u32 = null;
    const count = @min(properties.memory_type_count, @as(u32, abi.MAX_MEMORY_TYPES));
    for (0..count) |raw_index| {
        const index: u32 = @intCast(raw_index);
        if ((type_bits & (@as(u32, 1) << @intCast(index))) == 0) continue;
        const flags = properties.memory_types[index].property_flags;
        if ((flags & required) != required) continue;
        if ((flags & preferred) == preferred) return index;
        if (fallback == null) fallback = index;
    }
    return fallback orelse error.NoCompatibleMemoryType;
}

fn isPowerOfTwo(value: u64) bool {
    return value != 0 and (value & (value - 1)) == 0;
}

fn alignUp(value: u64, alignment: u64) ?u64 {
    if (alignment == 0 or !isPowerOfTwo(alignment)) return null;
    const addition = std.math.add(u64, value, alignment - 1) catch return null;
    return addition & ~(alignment - 1);
}

const Mock = struct {
    next_handle: u64 = 1,
    creates: u32 = 0,
    destroys: u32 = 0,
    allocations: u32 = 0,
    frees: u32 = 0,
    binds: u32 = 0,
    fail_bind: bool = false,
    requirements: abi.MemoryRequirements = .{ .size = 8192, .alignment = 256, .memory_type_bits = 0b110 },
    last_buffer_info: abi.BufferCreateInfo = .{},
    last_image_info: abi.ImageCreateInfo = .{},

    fn from(device: abi.Device) *@This() {
        return @ptrCast(@alignCast(device.?));
    }

    fn mockCreateBuffer(device: abi.Device, info: *const abi.BufferCreateInfo, _: ?*const anyopaque, output: *abi.Buffer) callconv(.c) abi.Result {
        const mock = from(device);
        mock.creates += 1;
        mock.last_buffer_info = info.*;
        output.* = mock.next_handle;
        mock.next_handle += 1;
        return abi.SUCCESS;
    }

    fn destroyBuffer(device: abi.Device, _: abi.Buffer, _: ?*const anyopaque) callconv(.c) void {
        from(device).destroys += 1;
    }

    fn getBufferRequirements(device: abi.Device, _: abi.Buffer, output: *abi.MemoryRequirements) callconv(.c) void {
        output.* = from(device).requirements;
    }

    fn mockCreateImage(device: abi.Device, info: *const abi.ImageCreateInfo, _: ?*const anyopaque, output: *abi.Image) callconv(.c) abi.Result {
        const mock = from(device);
        mock.creates += 1;
        mock.last_image_info = info.*;
        output.* = mock.next_handle;
        mock.next_handle += 1;
        return abi.SUCCESS;
    }

    fn destroyImage(device: abi.Device, _: abi.Image, _: ?*const anyopaque) callconv(.c) void {
        from(device).destroys += 1;
    }

    fn getImageRequirements(device: abi.Device, _: abi.Image, output: *abi.MemoryRequirements) callconv(.c) void {
        output.* = from(device).requirements;
    }

    fn allocateMemory(device: abi.Device, info: *const abi.MemoryAllocateInfo, _: ?*const anyopaque, output: *abi.DeviceMemory) callconv(.c) abi.Result {
        const mock = from(device);
        mock.allocations += 1;
        output.* = mock.next_handle;
        mock.next_handle += 1;
        if (info.allocation_size == 0) return -2;
        return abi.SUCCESS;
    }

    fn freeMemory(device: abi.Device, _: abi.DeviceMemory, _: ?*const anyopaque) callconv(.c) void {
        from(device).frees += 1;
    }

    fn bindBuffer(device: abi.Device, _: abi.Buffer, _: abi.DeviceMemory, _: u64) callconv(.c) abi.Result {
        const mock = from(device);
        mock.binds += 1;
        return if (mock.fail_bind) -1 else abi.SUCCESS;
    }

    fn bindImage(device: abi.Device, _: abi.Image, _: abi.DeviceMemory, _: u64) callconv(.c) abi.Result {
        const mock = from(device);
        mock.binds += 1;
        return if (mock.fail_bind) -1 else abi.SUCCESS;
    }

    fn dispatch() Dispatch {
        return .{
            .create_buffer = mockCreateBuffer,
            .destroy_buffer = destroyBuffer,
            .get_buffer_memory_requirements = getBufferRequirements,
            .create_image = mockCreateImage,
            .destroy_image = destroyImage,
            .get_image_memory_requirements = getImageRequirements,
            .allocate_memory = allocateMemory,
            .free_memory = freeMemory,
            .bind_buffer_memory = bindBuffer,
            .bind_image_memory = bindImage,
        };
    }
};

fn mockMemoryProperties() abi.PhysicalDeviceMemoryProperties {
    var properties = abi.PhysicalDeviceMemoryProperties{ .memory_type_count = 3 };
    properties.memory_types[0] = .{ .property_flags = abi.MEMORY_PROPERTY_HOST_VISIBLE_BIT };
    properties.memory_types[1] = .{ .property_flags = abi.MEMORY_PROPERTY_DEVICE_LOCAL_BIT };
    properties.memory_types[2] = .{ .property_flags = abi.MEMORY_PROPERTY_HOST_VISIBLE_BIT |
        abi.MEMORY_PROPERTY_HOST_COHERENT_BIT | abi.MEMORY_PROPERTY_HOST_CACHED_BIT };
    return properties;
}

test "buffer allocation honors heap class and destroys Vulkan object before memory" {
    var mock = Mock{};
    const device: abi.Device = @ptrCast(&mock);
    var resource = try create(device, mockMemoryProperties(), .{
        .dimension = @import("d3d12_backend").resource_desc.Dimension.buffer,
        .width = 4096,
        .layout = @import("d3d12_backend").resource_desc.Layout.row_major,
    }, .upload, Mock.dispatch());
    try std.testing.expectEqual(@as(u32, 2), resource.buffer.memory_type_index);
    try std.testing.expectEqual(@as(u64, 8192), resource.buffer.allocation_size);
    try std.testing.expectEqual(@as(u32, 1), mock.creates);
    try std.testing.expectEqual(@as(u32, 1), mock.allocations);
    try std.testing.expectEqual(@as(u32, 1), mock.binds);
    resource.deinit(device, Mock.dispatch());
    try std.testing.expectEqual(@as(u32, 1), mock.destroys);
    try std.testing.expectEqual(@as(u32, 1), mock.frees);
}

test "presenter resource context supplies the device dispatch for an admitted buffer" {
    var mock = Mock{};
    var physical_device_storage: u8 = 0;
    var queue_storage: u8 = 0;
    const context = abi.ResourceContext{
        .physical_device = @ptrCast(&physical_device_storage),
        .device = @ptrCast(&mock),
        .graphics_queue = @ptrCast(&queue_storage),
        .graphics_queue_family = 0,
        .memory_properties = mockMemoryProperties(),
        .dispatch = Mock.dispatch(),
    };

    var resource = try createFromContext(context, .{
        .dimension = @import("d3d12_backend").resource_desc.Dimension.buffer,
        .width = 2048,
        .layout = @import("d3d12_backend").resource_desc.Layout.row_major,
    }, .upload);
    try std.testing.expectEqual(@as(u32, 2), resource.buffer.memory_type_index);
    try std.testing.expectEqual(@as(u32, 1), mock.creates);
    try std.testing.expectEqual(@as(u32, 1), mock.binds);

    resource.deinit(context.device, context.dispatch);
    try std.testing.expectEqual(@as(u32, 1), mock.destroys);
    try std.testing.expectEqual(@as(u32, 1), mock.frees);
}

test "image allocation preserves planned extent and requires device-local memory" {
    var mock = Mock{};
    const device: abi.Device = @ptrCast(&mock);
    var resource = try create(device, mockMemoryProperties(), .{
        .dimension = @import("d3d12_backend").resource_desc.Dimension.texture_2d,
        .width = 256,
        .height = 128,
        .format = @import("d3d12_backend").dxgi_format.Dxgi.r8g8b8a8_unorm,
        .flags = @import("d3d12_backend").resource_desc.Flag.allow_render_target,
    }, .device_local, Mock.dispatch());
    try std.testing.expectEqual(@as(u32, 256), mock.last_image_info.extent.width);
    try std.testing.expectEqual(@as(u32, 128), mock.last_image_info.extent.height);
    try std.testing.expectEqual(@as(u32, 1), resource.image.memory_type_index);
    resource.deinit(device, Mock.dispatch());
    try std.testing.expectEqual(@as(u32, 1), mock.destroys);
    try std.testing.expectEqual(@as(u32, 1), mock.frees);
}

test "image allocation info comes from Vulkan requirements without allocating memory" {
    var mock = Mock{};
    var physical_device_storage: u8 = 0;
    var queue_storage: u8 = 0;
    const context = abi.ResourceContext{
        .physical_device = @ptrCast(&physical_device_storage),
        .device = @ptrCast(&mock),
        .graphics_queue = @ptrCast(&queue_storage),
        .graphics_queue_family = 0,
        .memory_properties = mockMemoryProperties(),
        .dispatch = Mock.dispatch(),
    };
    const info = try queryAllocationInfoFromContext(context, .{
        .dimension = @import("d3d12_backend").resource_desc.Dimension.texture_2d,
        .width = 1920,
        .height = 1080,
        .format = @import("d3d12_backend").dxgi_format.Dxgi.r8g8b8a8_unorm,
        .flags = @import("d3d12_backend").resource_desc.Flag.allow_render_target,
    });
    try std.testing.expectEqual(@as(u64, 65_536), info.size_in_bytes);
    try std.testing.expectEqual(@as(u64, 65_536), info.alignment);
    try std.testing.expectEqual(@as(u32, 1), mock.creates);
    try std.testing.expectEqual(@as(u32, 1), mock.destroys);
    try std.testing.expectEqual(@as(u32, 0), mock.allocations);
    try std.testing.expectEqual(@as(u32, 0), mock.binds);
}

test "failed memory bind rolls back allocation and resource" {
    var mock = Mock{ .fail_bind = true };
    const device: abi.Device = @ptrCast(&mock);
    try std.testing.expectError(error.BackendMemoryBindingFailed, create(device, mockMemoryProperties(), .{
        .dimension = @import("d3d12_backend").resource_desc.Dimension.buffer,
        .width = 64,
        .layout = @import("d3d12_backend").resource_desc.Layout.row_major,
    }, .upload, Mock.dispatch()));
    try std.testing.expectEqual(@as(u32, 1), mock.destroys);
    try std.testing.expectEqual(@as(u32, 1), mock.frees);
}

test "memory type selection refuses an incompatible host memory mask" {
    try std.testing.expectError(error.NoCompatibleMemoryType, chooseMemoryType(mockMemoryProperties(), 0b010, .upload));
}
