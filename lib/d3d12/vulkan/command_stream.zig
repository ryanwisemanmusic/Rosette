//! Vulkan command recording and fence retirement for the D3D12 host adapter.
//!
//! This module owns real VkCommandPool/VkCommandBuffer/VkFence objects behind
//! Rosette-side wrappers. Guest COM pointers and guest memory never contain
//! Vulkan handles. It intentionally does not translate D3D12 commands; that
//! command decoder and its Xbox-specific semantics remain a separate layer.

const std = @import("std");
const resource_allocator = @import("d3d12_resource_allocator");
const d3d12_barrier = @import("d3d12_barrier");

const Vk = resource_allocator.Vk;
const CommandContext = resource_allocator.CommandContext;

pub const Error = std.mem.Allocator.Error || d3d12_barrier.Error || error{
    InvalidContext,
    QueueShuttingDown,
    QueueHasLiveAllocators,
    QueueCallFailed,
    InvalidSubmission,
    DuplicateCommandList,
    WrongQueue,
    InvalidCommandListState,
    StaleAllocatorGeneration,
    SubmissionInFlight,
    ActiveRecording,
    ActiveListOperation,
    LiveCommandLists,
    GenerationExhausted,
    AllocatorResetting,
};

const ListState = enum { initial, recording, closed, pending, invalid };

const Submission = struct {
    serial: u64,
    fence: Vk.Fence,
    lists: []*CommandList,
};

/// One real Vulkan queue and its monotonically increasing submission timeline.
/// Vulkan submissions are serialized here because VkQueue is externally
/// synchronized by the API. Pending fences are inspected in queue order.
pub const CommandQueue = struct {
    allocator: std.mem.Allocator,
    context: CommandContext,
    mutex: std.atomic.Mutex = .unlocked,
    pending: std.ArrayList(Submission) = .empty,
    next_serial: u64 = 1,
    completed_serial: u64 = 0,
    live_allocators: usize = 0,
    shutting_down: bool = false,

    pub fn init(allocator: std.mem.Allocator, context: CommandContext) Error!CommandQueue {
        if (context.device == null or context.queue == null) return error.InvalidContext;
        return .{ .allocator = allocator, .context = context };
    }

    /// Submit closed command lists in caller order. The list-state transition
    /// happens only after vkQueueSubmit succeeds, so a failed submit remains
    /// retryable and cannot masquerade as GPU work.
    pub fn submit(self: *CommandQueue, lists: []const *CommandList) Error!u64 {
        if (lists.len == 0 or lists.len > std.math.maxInt(u32)) return error.InvalidSubmission;
        const buffers = try self.allocator.alloc(Vk.CommandBuffer, lists.len);
        defer self.allocator.free(buffers);
        const retained_lists = try self.allocator.alloc(*CommandList, lists.len);
        errdefer self.allocator.free(retained_lists);
        @memcpy(retained_lists, lists);

        for (lists, 0..) |list, index| {
            for (lists[0..index]) |previous| {
                if (previous == list) return error.DuplicateCommandList;
            }
        }

        lock(&self.mutex);
        defer self.mutex.unlock();
        if (self.shutting_down) return error.QueueShuttingDown;
        if (self.next_serial == std.math.maxInt(u64)) return error.GenerationExhausted;
        try self.pending.ensureUnusedCapacity(self.allocator, 1);

        var locked_count: usize = 0;
        defer for (lists[0..locked_count]) |list| list.mutex.unlock();
        for (lists, 0..) |list, index| {
            lock(&list.mutex);
            locked_count += 1;
            if (list.queue != self) return error.WrongQueue;
            if (list.state != .closed or list.pending_submission) return error.InvalidCommandListState;
            try list.owner.validateForSubmit(list.allocator_generation);
            buffers[index] = list.handle;
        }

        var fence: Vk.Fence = Vk.null_handle;
        const fence_info = Vk.FenceCreateInfo{};
        if (self.context.dispatch.create_fence(self.context.device, &fence_info, null, &fence) != Vk.SUCCESS or
            fence == Vk.null_handle)
        {
            return error.QueueCallFailed;
        }
        errdefer self.context.dispatch.destroy_fence(self.context.device, fence, null);

        const submit_info = Vk.SubmitInfo{
            .command_buffer_count = @intCast(buffers.len),
            .command_buffers = buffers.ptr,
        };
        lock(self.context.queue_mutex);
        const submit_result = self.context.dispatch.queue_submit(self.context.queue, 1, @ptrCast(&submit_info), fence);
        self.context.queue_mutex.unlock();
        if (submit_result != Vk.SUCCESS) {
            return error.QueueCallFailed;
        }

        const serial = self.next_serial;
        self.next_serial += 1;
        self.pending.appendAssumeCapacity(.{ .serial = serial, .fence = fence, .lists = retained_lists });
        for (lists) |list| {
            list.state = .pending;
            list.pending_submission = true;
            list.last_submission_serial = serial;
            list.owner.noteSubmission(serial);
        }
        return serial;
    }

    /// Poll and retire completed submissions from the head of the real Vulkan
    /// queue. Later fences are not observed before earlier ones.
    pub fn collectCompleted(self: *CommandQueue) Error!u64 {
        lock(&self.mutex);
        defer self.mutex.unlock();
        while (self.pending.items.len != 0) {
            const submission = self.pending.items[0];
            const result = self.context.dispatch.get_fence_status(self.context.device, submission.fence);
            if (result == Vk.NOT_READY) break;
            if (result != Vk.SUCCESS) return error.QueueCallFailed;

            for (submission.lists) |list| {
                lock(&list.mutex);
                list.pending_submission = false;
                if (list.state == .pending) list.state = .closed;
                list.mutex.unlock();
            }
            self.context.dispatch.destroy_fence(self.context.device, submission.fence, null);
            self.allocator.free(submission.lists);
            self.completed_serial = submission.serial;
            _ = self.pending.orderedRemove(0);
        }
        return self.completed_serial;
    }

    /// Tear down only after all command allocators have released their lists.
    /// The queue is idled before any remaining fence bookkeeping is discarded.
    pub fn deinitAfterDeviceIdle(self: *CommandQueue) Error!void {
        lock(&self.mutex);
        if (self.live_allocators != 0) {
            self.mutex.unlock();
            return error.QueueHasLiveAllocators;
        }
        if (self.shutting_down) {
            self.mutex.unlock();
            return error.QueueShuttingDown;
        }
        self.shutting_down = true;
        self.mutex.unlock();

        lock(self.context.queue_mutex);
        const wait_result = self.context.dispatch.queue_wait_idle(self.context.queue);
        self.context.queue_mutex.unlock();
        if (wait_result != Vk.SUCCESS) {
            lock(&self.mutex);
            self.shutting_down = false;
            self.mutex.unlock();
            return error.QueueCallFailed;
        }

        lock(&self.mutex);
        for (self.pending.items) |submission| {
            for (submission.lists) |list| {
                lock(&list.mutex);
                list.pending_submission = false;
                if (list.state == .pending) list.state = .closed;
                list.mutex.unlock();
            }
            self.context.dispatch.destroy_fence(self.context.device, submission.fence, null);
            self.allocator.free(submission.lists);
            self.completed_serial = submission.serial;
        }
        self.pending.deinit(self.allocator);
        self.* = undefined;
    }

    fn registerAllocator(self: *CommandQueue) Error!void {
        lock(&self.mutex);
        defer self.mutex.unlock();
        if (self.shutting_down) return error.QueueShuttingDown;
        self.live_allocators += 1;
    }

    fn unregisterAllocator(self: *CommandQueue) void {
        lock(&self.mutex);
        std.debug.assert(self.live_allocators > 0);
        self.live_allocators -= 1;
        self.mutex.unlock();
    }
};

/// D3D12 command allocator ownership mapped to a Vulkan resettable command
/// pool. Pool reset is refused until all GPU work recorded from it has retired.
pub const CommandAllocator = struct {
    queue: *CommandQueue,
    pool: Vk.CommandPool,
    mutex: std.atomic.Mutex = .unlocked,
    generation: u32 = 1,
    live_lists: usize = 0,
    active_recordings: usize = 0,
    active_mutations: usize = 0,
    resetting: bool = false,
    last_submission_serial: u64 = 0,

    pub fn init(queue: *CommandQueue) Error!CommandAllocator {
        var pool: Vk.CommandPool = Vk.null_handle;
        const pool_info = Vk.CommandPoolCreateInfo{
            .flags = Vk.COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT,
            .queue_family_index = queue.context.queue_family,
        };
        if (queue.context.dispatch.create_command_pool(queue.context.device, &pool_info, null, &pool) != Vk.SUCCESS or
            pool == Vk.null_handle)
        {
            return error.QueueCallFailed;
        }
        errdefer queue.context.dispatch.destroy_command_pool(queue.context.device, pool, null);
        try queue.registerAllocator();
        return .{ .queue = queue, .pool = pool };
    }

    pub fn createList(self: *CommandAllocator) Error!CommandList {
        lock(&self.mutex);
        defer self.mutex.unlock();
        if (self.resetting) return error.AllocatorResetting;
        var list = CommandList{
            .owner = self,
            .queue = self.queue,
            .handle = null,
            .allocator_generation = self.generation,
        };
        const allocate_info = Vk.CommandBufferAllocateInfo{
            .command_pool = self.pool,
            .level = Vk.COMMAND_BUFFER_LEVEL_PRIMARY,
            .command_buffer_count = 1,
        };
        if (self.queue.context.dispatch.allocate_command_buffers(self.queue.context.device, &allocate_info, @ptrCast(&list.handle)) != Vk.SUCCESS or
            list.handle == null)
        {
            return error.QueueCallFailed;
        }
        self.live_lists += 1;
        return list;
    }

    pub fn reset(self: *CommandAllocator) Error!void {
        lock(&self.mutex);
        if (self.resetting) {
            self.mutex.unlock();
            return error.AllocatorResetting;
        }
        if (self.active_recordings != 0 or self.active_mutations != 0) {
            const active_recordings = self.active_recordings != 0;
            self.mutex.unlock();
            return if (active_recordings) error.ActiveRecording else error.ActiveListOperation;
        }
        self.resetting = true;
        self.mutex.unlock();
        errdefer self.clearResetting();

        const completed = try self.queue.collectCompleted();
        lock(&self.mutex);
        if (self.active_recordings != 0 or self.active_mutations != 0) {
            self.mutex.unlock();
            return error.ActiveRecording;
        }
        if (completed < self.last_submission_serial) {
            self.mutex.unlock();
            return error.SubmissionInFlight;
        }
        if (self.generation == std.math.maxInt(u32)) {
            self.mutex.unlock();
            return error.GenerationExhausted;
        }
        if (self.queue.context.dispatch.reset_command_pool(self.queue.context.device, self.pool, 0) != Vk.SUCCESS) {
            self.mutex.unlock();
            return error.QueueCallFailed;
        }
        self.generation += 1;
        self.resetting = false;
        self.mutex.unlock();
    }

    pub fn deinitAfterQueueIdle(self: *CommandAllocator) Error!void {
        const completed = try self.queue.collectCompleted();
        lock(&self.mutex);
        if (self.resetting) {
            self.mutex.unlock();
            return error.AllocatorResetting;
        }
        if (self.live_lists != 0) {
            self.mutex.unlock();
            return error.LiveCommandLists;
        }
        if (self.active_recordings != 0 or self.active_mutations != 0) {
            self.mutex.unlock();
            return error.ActiveRecording;
        }
        if (completed < self.last_submission_serial) {
            self.mutex.unlock();
            return error.SubmissionInFlight;
        }
        self.resetting = true;
        self.mutex.unlock();
        self.queue.context.dispatch.destroy_command_pool(self.queue.context.device, self.pool, null);
        self.queue.unregisterAllocator();
        self.* = undefined;
    }

    fn recordingStarted(self: *CommandAllocator, list_generation: *u32, list_state: *ListState) Error!void {
        lock(&self.mutex);
        if (self.resetting) {
            self.mutex.unlock();
            return error.AllocatorResetting;
        }
        if (list_generation.* != self.generation) {
            list_generation.* = self.generation;
            list_state.* = .initial;
        }
        if (list_state.* != .initial) {
            self.mutex.unlock();
            return error.InvalidCommandListState;
        }
        self.active_recordings += 1;
        self.mutex.unlock();
    }

    fn recordingEnded(self: *CommandAllocator) void {
        lock(&self.mutex);
        std.debug.assert(self.active_recordings > 0);
        self.active_recordings -= 1;
        self.mutex.unlock();
    }

    fn noteSubmission(self: *CommandAllocator, serial: u64) void {
        lock(&self.mutex);
        self.last_submission_serial = @max(self.last_submission_serial, serial);
        self.mutex.unlock();
    }

    fn listDestroyed(self: *CommandAllocator) void {
        lock(&self.mutex);
        std.debug.assert(self.live_lists > 0);
        self.live_lists -= 1;
        self.mutex.unlock();
    }

    fn validateForSubmit(self: *CommandAllocator, list_generation: u32) Error!void {
        lock(&self.mutex);
        defer self.mutex.unlock();
        if (self.resetting) return error.AllocatorResetting;
        if (list_generation != self.generation) return error.StaleAllocatorGeneration;
    }

    fn beginMutation(self: *CommandAllocator) Error!void {
        lock(&self.mutex);
        defer self.mutex.unlock();
        if (self.resetting) return error.AllocatorResetting;
        self.active_mutations += 1;
    }

    fn endMutation(self: *CommandAllocator) void {
        lock(&self.mutex);
        std.debug.assert(self.active_mutations > 0);
        self.active_mutations -= 1;
        self.mutex.unlock();
    }

    fn clearResetting(self: *CommandAllocator) void {
        lock(&self.mutex);
        self.resetting = false;
        self.mutex.unlock();
    }
};

/// A primary Vulkan command buffer with explicit D3D12-like lifecycle states.
/// Commands themselves are supplied by a later validated Xbox decoder.
pub const CommandList = struct {
    owner: *CommandAllocator,
    queue: *CommandQueue,
    handle: Vk.CommandBuffer,
    allocator_generation: u32,
    state: ListState = .initial,
    pending_submission: bool = false,
    last_submission_serial: u64 = 0,
    mutex: std.atomic.Mutex = .unlocked,

    pub fn begin(self: *CommandList) Error!void {
        _ = try self.queue.collectCompleted();
        lock(&self.mutex);
        defer self.mutex.unlock();
        if (self.pending_submission) return error.SubmissionInFlight;
        try self.owner.recordingStarted(&self.allocator_generation, &self.state);
        const begin_info = Vk.CommandBufferBeginInfo{};
        if (self.queue.context.dispatch.begin_command_buffer(self.handle, &begin_info) != Vk.SUCCESS) {
            self.owner.recordingEnded();
            self.state = .invalid;
            return error.QueueCallFailed;
        }
        self.state = .recording;
    }

    pub fn end(self: *CommandList) Error!void {
        lock(&self.mutex);
        defer self.mutex.unlock();
        if (self.state != .recording) return error.InvalidCommandListState;
        const result = self.queue.context.dispatch.end_command_buffer(self.handle);
        self.owner.recordingEnded();
        if (result != Vk.SUCCESS) {
            self.state = .invalid;
            return error.QueueCallFailed;
        }
        self.state = .closed;
    }

    /// Record one already validated D3D12 texture transition on this Vulkan
    /// command buffer. The caller must hold a resource lease through submit
    /// and provide a range matching the guest subresource selection.
    pub fn recordImageTransition(
        self: *CommandList,
        image: Vk.Image,
        before: u32,
        after: u32,
        range: d3d12_barrier.ImageRange,
    ) Error!void {
        lock(&self.mutex);
        defer self.mutex.unlock();
        if (self.state != .recording) return error.InvalidCommandListState;
        try d3d12_barrier.recordImageBarrier(
            self.queue.context.dispatch.cmd_pipeline_barrier,
            self.handle,
            image,
            before,
            after,
            range,
        );
    }

    pub fn reset(self: *CommandList) Error!void {
        _ = try self.queue.collectCompleted();
        lock(&self.mutex);
        defer self.mutex.unlock();
        if (self.pending_submission) return error.SubmissionInFlight;
        if (self.state == .recording) return error.ActiveRecording;
        try self.owner.beginMutation();
        defer self.owner.endMutation();
        if (self.queue.context.dispatch.reset_command_buffer(self.handle, 0) != Vk.SUCCESS) {
            return error.QueueCallFailed;
        }
        self.state = .initial;
        self.allocator_generation = self.owner.generation;
    }

    pub fn deinitAfterQueueIdle(self: *CommandList) Error!void {
        _ = try self.queue.collectCompleted();
        lock(&self.mutex);
        if (self.pending_submission) {
            self.mutex.unlock();
            return error.SubmissionInFlight;
        }
        if (self.state == .recording) {
            self.mutex.unlock();
            return error.ActiveRecording;
        }
        self.owner.beginMutation() catch |err| {
            self.mutex.unlock();
            return err;
        };
        const handle = self.handle;
        self.mutex.unlock();
        self.queue.context.dispatch.free_command_buffers(self.queue.context.device, self.owner.pool, 1, @ptrCast(&handle));
        self.owner.listDestroyed();
        self.owner.endMutation();
        self.* = undefined;
    }
};

fn lock(mutex: *std.atomic.Mutex) void {
    while (!mutex.tryLock()) std.atomic.spinLoopHint();
}

// A deterministic fake Vulkan driver exercises state and fence ownership
// without opening a real device or dispatching GPU work.
const Mock = struct {
    var next_handle: u64 = 1;
    var fence_ready: bool = false;
    var submit_result: Vk.Result = Vk.SUCCESS;
    var begin_result: Vk.Result = Vk.SUCCESS;
    var end_result: Vk.Result = Vk.SUCCESS;
    var create_pool_count: usize = 0;
    var destroy_pool_count: usize = 0;
    var pool_reset_count: usize = 0;
    var allocate_count: usize = 0;
    var free_count: usize = 0;
    var begin_count: usize = 0;
    var end_count: usize = 0;
    var reset_list_count: usize = 0;
    var create_fence_count: usize = 0;
    var destroy_fence_count: usize = 0;
    var submit_count: usize = 0;
    var wait_idle_count: usize = 0;
    var queue_mutex: std.atomic.Mutex = .unlocked;

    fn clear() void {
        next_handle = 1;
        fence_ready = false;
        submit_result = Vk.SUCCESS;
        begin_result = Vk.SUCCESS;
        end_result = Vk.SUCCESS;
        create_pool_count = 0;
        destroy_pool_count = 0;
        pool_reset_count = 0;
        allocate_count = 0;
        free_count = 0;
        begin_count = 0;
        end_count = 0;
        reset_list_count = 0;
        create_fence_count = 0;
        destroy_fence_count = 0;
        submit_count = 0;
        wait_idle_count = 0;
        queue_mutex = .unlocked;
    }

    fn createPool(_: Vk.Device, _: *const Vk.CommandPoolCreateInfo, _: ?*const anyopaque, out: *Vk.CommandPool) callconv(.c) Vk.Result {
        create_pool_count += 1;
        out.* = next_handle;
        next_handle += 1;
        return Vk.SUCCESS;
    }
    fn destroyPool(_: Vk.Device, _: Vk.CommandPool, _: ?*const anyopaque) callconv(.c) void {
        destroy_pool_count += 1;
    }
    fn resetPool(_: Vk.Device, _: Vk.CommandPool, _: u32) callconv(.c) Vk.Result {
        pool_reset_count += 1;
        return Vk.SUCCESS;
    }
    fn allocate(_: Vk.Device, _: *const Vk.CommandBufferAllocateInfo, out: [*]Vk.CommandBuffer) callconv(.c) Vk.Result {
        allocate_count += 1;
        out[0] = @ptrFromInt(0x1000 + allocate_count * 16);
        return Vk.SUCCESS;
    }
    fn free(_: Vk.Device, _: Vk.CommandPool, count: u32, _: [*]const Vk.CommandBuffer) callconv(.c) void {
        free_count += count;
    }
    fn begin(_: Vk.CommandBuffer, _: *const Vk.CommandBufferBeginInfo) callconv(.c) Vk.Result {
        begin_count += 1;
        return begin_result;
    }
    fn end(_: Vk.CommandBuffer) callconv(.c) Vk.Result {
        end_count += 1;
        return end_result;
    }
    fn resetList(_: Vk.CommandBuffer, _: u32) callconv(.c) Vk.Result {
        reset_list_count += 1;
        return Vk.SUCCESS;
    }
    fn createFence(_: Vk.Device, _: *const Vk.FenceCreateInfo, _: ?*const anyopaque, out: *Vk.Fence) callconv(.c) Vk.Result {
        create_fence_count += 1;
        out.* = next_handle;
        next_handle += 1;
        return Vk.SUCCESS;
    }
    fn destroyFence(_: Vk.Device, _: Vk.Fence, _: ?*const anyopaque) callconv(.c) void {
        destroy_fence_count += 1;
    }
    fn fenceStatus(_: Vk.Device, _: Vk.Fence) callconv(.c) Vk.Result {
        return if (fence_ready) Vk.SUCCESS else Vk.NOT_READY;
    }
    fn queueSubmit(_: Vk.Queue, count: u32, infos: ?[*]const Vk.SubmitInfo, _: Vk.Fence) callconv(.c) Vk.Result {
        submit_count += 1;
        if (count != 1 or infos == null or infos.?[0].command_buffer_count == 0) return Vk.ERROR_INITIALIZATION_FAILED;
        return submit_result;
    }
    fn queueWaitIdle(_: Vk.Queue) callconv(.c) Vk.Result {
        wait_idle_count += 1;
        return Vk.SUCCESS;
    }

    fn cmdPipelineBarrier(
        _: Vk.CommandBuffer,
        _: u32,
        _: u32,
        _: u32,
        _: u32,
        _: ?*const anyopaque,
        _: u32,
        _: ?*const anyopaque,
        _: u32,
        _: ?[*]const Vk.ImageMemoryBarrier,
    ) callconv(.c) void {}

    fn context() CommandContext {
        return .{
            .device = @ptrFromInt(0x10),
            .queue = @ptrFromInt(0x20),
            .queue_family = 3,
            .queue_mutex = &queue_mutex,
            .dispatch = .{
                .create_command_pool = createPool,
                .destroy_command_pool = destroyPool,
                .reset_command_pool = resetPool,
                .allocate_command_buffers = allocate,
                .free_command_buffers = free,
                .begin_command_buffer = begin,
                .end_command_buffer = end,
                .reset_command_buffer = resetList,
                .create_fence = createFence,
                .destroy_fence = destroyFence,
                .get_fence_status = fenceStatus,
                .queue_submit = queueSubmit,
                .queue_wait_idle = queueWaitIdle,
                .cmd_pipeline_barrier = cmdPipelineBarrier,
            },
        };
    }
};

test "command list recording submits and retires against a real queue fence contract" {
    Mock.clear();
    var queue = try CommandQueue.init(std.testing.allocator, Mock.context());
    var command_allocator = try CommandAllocator.init(&queue);
    var list = try command_allocator.createList();
    try list.begin();
    try list.end();
    const serial = try queue.submit(&.{&list});
    try std.testing.expectEqual(@as(u64, 1), serial);
    try std.testing.expectError(error.SubmissionInFlight, list.reset());
    try std.testing.expectError(error.SubmissionInFlight, command_allocator.reset());
    try std.testing.expectEqual(@as(u64, 0), try queue.collectCompleted());

    Mock.fence_ready = true;
    try std.testing.expectEqual(@as(u64, 1), try queue.collectCompleted());
    try list.reset();
    try list.begin();
    try list.end();
    try command_allocator.reset();
    try list.begin(); // A pool reset invalidates the old list generation.
    try list.end();
    try std.testing.expectEqual(@as(usize, 3), Mock.begin_count);

    try list.deinitAfterQueueIdle();
    try command_allocator.deinitAfterQueueIdle();
    try queue.deinitAfterDeviceIdle();
    try std.testing.expectEqual(@as(usize, 1), Mock.create_pool_count);
    try std.testing.expectEqual(@as(usize, 1), Mock.destroy_pool_count);
    try std.testing.expectEqual(@as(usize, 1), Mock.destroy_fence_count);
    try std.testing.expectEqual(@as(usize, 1), Mock.wait_idle_count);
}

test "failed queue submission leaves a closed command list retryable and destroys its fence" {
    Mock.clear();
    var queue = try CommandQueue.init(std.testing.allocator, Mock.context());
    var command_allocator = try CommandAllocator.init(&queue);
    var list = try command_allocator.createList();
    try list.begin();
    try list.end();

    Mock.submit_result = Vk.ERROR_DEVICE_LOST;
    try std.testing.expectError(error.QueueCallFailed, queue.submit(&.{&list}));
    try std.testing.expectEqual(@as(usize, 1), Mock.destroy_fence_count);
    try std.testing.expectEqual(@as(usize, 0), queue.pending.items.len);

    Mock.submit_result = Vk.SUCCESS;
    _ = try queue.submit(&.{&list});
    Mock.fence_ready = true;
    _ = try queue.collectCompleted();
    try list.deinitAfterQueueIdle();
    try command_allocator.deinitAfterQueueIdle();
    try queue.deinitAfterDeviceIdle();
}

test "queue rejects empty and duplicate submissions and allocator teardown protects ownership" {
    Mock.clear();
    var queue = try CommandQueue.init(std.testing.allocator, Mock.context());
    try std.testing.expectError(error.InvalidSubmission, queue.submit(&.{}));
    var command_allocator = try CommandAllocator.init(&queue);
    var list = try command_allocator.createList();
    try std.testing.expectError(error.QueueHasLiveAllocators, queue.deinitAfterDeviceIdle());
    try list.begin();
    try list.end();
    try std.testing.expectError(error.DuplicateCommandList, queue.submit(&.{ &list, &list }));
    try list.deinitAfterQueueIdle();
    try command_allocator.deinitAfterQueueIdle();
    try queue.deinitAfterDeviceIdle();
}

test "recording failures poison the list until an explicit Vulkan reset succeeds" {
    Mock.clear();
    var queue = try CommandQueue.init(std.testing.allocator, Mock.context());
    var command_allocator = try CommandAllocator.init(&queue);
    var list = try command_allocator.createList();
    Mock.begin_result = Vk.ERROR_DEVICE_LOST;
    try std.testing.expectError(error.QueueCallFailed, list.begin());
    try std.testing.expectError(error.InvalidCommandListState, list.begin());
    try list.reset();

    Mock.begin_result = Vk.SUCCESS;
    try list.begin();
    Mock.end_result = Vk.ERROR_DEVICE_LOST;
    try std.testing.expectError(error.QueueCallFailed, list.end());
    try std.testing.expectError(error.InvalidCommandListState, queue.submit(&.{&list}));
    try list.reset();
    Mock.end_result = Vk.SUCCESS;
    try list.begin();
    try list.end();

    try list.deinitAfterQueueIdle();
    try command_allocator.deinitAfterQueueIdle();
    try queue.deinitAfterDeviceIdle();
}

test "invalid Vulkan context is refused before allocating a host pool" {
    Mock.clear();
    var context = Mock.context();
    context.queue = null;
    try std.testing.expectError(error.InvalidContext, CommandQueue.init(std.testing.allocator, context));
    try std.testing.expectEqual(@as(usize, 0), Mock.create_pool_count);
}
