//! Guest-visible D3D12 GPU virtual-address range allocation.
//!
//! GPU virtual addresses are guest numbers, not host pointers. This allocator
//! reserves those numbers without allocating backing memory or claiming that
//! Vulkan/Metal can map the selected range. A D3D12 device frontend owns the
//! backing-resource mapping and must release a range only after its queue work
//! can no longer reference it.

const std = @import("std");

pub const Span = struct {
    address: u64,
    size: u64,

    pub fn end(self: Span) ?u64 {
        return std.math.add(u64, self.address, self.size) catch null;
    }
};

pub const Allocation = struct {
    id: u64,
    address: u64,
    /// Rounded reservation size. The tail after `requested_size` is padding.
    size: u64,
    requested_size: u64,

    pub fn span(self: Allocation) Span {
        return .{ .address = self.address, .size = self.size };
    }
};

pub const Error = error{
    InvalidAddressRange,
    InvalidPageSize,
    InvalidAlignment,
    ZeroSize,
    AddressOverflow,
    OutOfAddressSpace,
    ReservationUnavailable,
    UnknownAllocation,
    AllocationIdExhausted,
} || std.mem.Allocator.Error;

/// Sorted first-fit allocator for a guest GPU VA aperture. It is deliberately
/// separate from host memory allocation: physical bytes are acquired by the
/// selected backend only after a resource description has been admitted.
/// Callers serialize mutations at the D3D12 device boundary.
pub const AddressSpace = struct {
    allocator: std.mem.Allocator,
    aperture: Span,
    page_size: u64,
    free_spans: std.ArrayList(Span) = .empty,
    live_allocations: std.ArrayList(Allocation) = .empty,
    next_id: u64 = 1,

    pub fn init(allocator: std.mem.Allocator, base: u64, size: u64, page_size: u64) Error!AddressSpace {
        if (!isPowerOfTwo(page_size)) return error.InvalidPageSize;
        if (base == 0 or size == 0 or (base & (page_size - 1)) != 0 or (size & (page_size - 1)) != 0) return error.InvalidAddressRange;
        _ = std.math.add(u64, base, size) catch return error.AddressOverflow;

        var result = AddressSpace{
            .allocator = allocator,
            .aperture = .{ .address = base, .size = size },
            .page_size = page_size,
        };
        errdefer result.deinit();
        try result.free_spans.append(allocator, result.aperture);
        return result;
    }

    pub fn deinit(self: *AddressSpace) void {
        self.free_spans.deinit(self.allocator);
        self.live_allocations.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn allocate(self: *AddressSpace, requested_size: u64, alignment: u64) Error!Allocation {
        if (requested_size == 0) return error.ZeroSize;
        if (!isPowerOfTwo(alignment)) return error.InvalidAlignment;
        const effective_alignment = @max(alignment, self.page_size);
        const size = try roundUp(requested_size, self.page_size);

        for (self.free_spans.items, 0..) |free_span, index| {
            const address = try alignUp(free_span.address, effective_alignment);
            const free_end = free_span.end() orelse return error.AddressOverflow;
            const allocation_end = std.math.add(u64, address, size) catch continue;
            if (address < free_span.address or allocation_end > free_end) continue;
            return try self.claim(index, address, size, requested_size);
        }
        return error.OutOfAddressSpace;
    }

    /// Reserve an exact guest GPU VA, for APIs that place or alias resources at
    /// a caller-selected address. The reservation is rounded to the backend's
    /// page granularity but its starting address is never adjusted.
    pub fn reserve(self: *AddressSpace, address: u64, requested_size: u64) Error!Allocation {
        if (requested_size == 0) return error.ZeroSize;
        if ((address & (self.page_size - 1)) != 0) return error.InvalidAlignment;
        const size = try roundUp(requested_size, self.page_size);
        const end = std.math.add(u64, address, size) catch return error.AddressOverflow;

        for (self.free_spans.items, 0..) |free_span, index| {
            const free_end = free_span.end() orelse return error.AddressOverflow;
            if (address < free_span.address or end > free_end) continue;
            return try self.claim(index, address, size, requested_size);
        }
        return error.ReservationUnavailable;
    }

    /// Return a live allocation to the free list and coalesce its neighbors.
    /// The complete token is checked so a stale or altered handle cannot free
    /// a different resource's range.
    pub fn release(self: *AddressSpace, allocation: Allocation) Error!void {
        const live_index = self.findLive(allocation.id) orelse return error.UnknownAllocation;
        const live = self.live_allocations.items[live_index];
        if (!sameAllocation(live, allocation)) return error.UnknownAllocation;

        const span = live.span();
        const span_end = span.end() orelse return error.AddressOverflow;
        var insert_at: usize = 0;
        while (insert_at < self.free_spans.items.len and
            self.free_spans.items[insert_at].address < span.address) : (insert_at += 1)
        {}

        const previous_end = if (insert_at == 0) null else self.free_spans.items[insert_at - 1].end();
        if (previous_end) |end| {
            if (end > span.address) return error.UnknownAllocation;
        }
        if (insert_at < self.free_spans.items.len and span_end > self.free_spans.items[insert_at].address) {
            return error.UnknownAllocation;
        }

        const joins_previous = insert_at > 0 and previous_end.? == span.address;
        const joins_next = insert_at < self.free_spans.items.len and span_end == self.free_spans.items[insert_at].address;
        if (!joins_previous and !joins_next) try self.free_spans.ensureUnusedCapacity(self.allocator, 1);

        if (joins_previous and joins_next) {
            const next = self.free_spans.items[insert_at];
            const merged_size = std.math.add(u64, span_end - self.free_spans.items[insert_at - 1].address, next.size) catch
                return error.AddressOverflow;
            self.free_spans.items[insert_at - 1].size = merged_size;
            removeAt(&self.free_spans, insert_at);
        } else if (joins_previous) {
            self.free_spans.items[insert_at - 1].size = std.math.add(
                u64,
                self.free_spans.items[insert_at - 1].size,
                span.size,
            ) catch return error.AddressOverflow;
        } else if (joins_next) {
            self.free_spans.items[insert_at] = .{
                .address = span.address,
                .size = std.math.add(u64, span.size, self.free_spans.items[insert_at].size) catch
                    return error.AddressOverflow,
            };
        } else {
            insertAt(&self.free_spans, insert_at, span);
        }
        removeAt(&self.live_allocations, live_index);
    }

    pub fn liveCount(self: *const AddressSpace) usize {
        return self.live_allocations.items.len;
    }

    pub fn freeSpanCount(self: *const AddressSpace) usize {
        return self.free_spans.items.len;
    }

    pub fn owns(self: *const AddressSpace, allocation: Allocation) bool {
        const index = self.findLive(allocation.id) orelse return false;
        return sameAllocation(self.live_allocations.items[index], allocation);
    }

    fn claim(self: *AddressSpace, free_index: usize, address: u64, size: u64, requested_size: u64) Error!Allocation {
        if (self.next_id == 0) return error.AllocationIdExhausted;
        const free_span = self.free_spans.items[free_index];
        const free_end = free_span.end() orelse return error.AddressOverflow;
        const end = std.math.add(u64, address, size) catch return error.AddressOverflow;
        if (address < free_span.address or end > free_end) return error.OutOfAddressSpace;

        const allocation = Allocation{
            .id = self.next_id,
            .address = address,
            .size = size,
            .requested_size = requested_size,
        };
        const has_prefix = address > free_span.address;
        const has_suffix = end < free_end;
        try self.live_allocations.ensureUnusedCapacity(self.allocator, 1);
        if (has_prefix and has_suffix) try self.free_spans.ensureUnusedCapacity(self.allocator, 1);

        self.live_allocations.appendAssumeCapacity(allocation);
        self.next_id = self.next_id +% 1;
        if (has_prefix and has_suffix) {
            self.free_spans.items[free_index].size = address - free_span.address;
            insertAt(&self.free_spans, free_index + 1, .{ .address = end, .size = free_end - end });
        } else if (has_prefix) {
            self.free_spans.items[free_index].size = address - free_span.address;
        } else if (has_suffix) {
            self.free_spans.items[free_index] = .{ .address = end, .size = free_end - end };
        } else {
            removeAt(&self.free_spans, free_index);
        }
        return allocation;
    }

    fn findLive(self: *const AddressSpace, id: u64) ?usize {
        for (self.live_allocations.items, 0..) |allocation, index| {
            if (allocation.id == id) return index;
        }
        return null;
    }
};

fn isPowerOfTwo(value: u64) bool {
    return value != 0 and (value & (value - 1)) == 0;
}

fn alignUp(value: u64, alignment: u64) Error!u64 {
    const mask = alignment - 1;
    const bumped = std.math.add(u64, value, mask) catch return error.AddressOverflow;
    return bumped & ~mask;
}

fn roundUp(value: u64, alignment: u64) Error!u64 {
    return alignUp(value, alignment);
}

fn sameAllocation(left: Allocation, right: Allocation) bool {
    return left.id == right.id and left.address == right.address and
        left.size == right.size and left.requested_size == right.requested_size;
}

fn insertAt(list: anytype, index: usize, value: Span) void {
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

test "GPU VA allocation obeys page and resource alignment without host allocations" {
    var space = try AddressSpace.init(std.testing.allocator, 0x1_0000_0000, 0x20_0000, 0x10000);
    defer space.deinit();

    const first = try space.allocate(0x18000, 0x20000);
    try std.testing.expectEqual(@as(u64, 0x1_0000_0000), first.address);
    try std.testing.expectEqual(@as(u64, 0x20000), first.size);
    try std.testing.expectEqual(@as(u64, 0x18000), first.requested_size);

    const aligned = try space.allocate(0x1000, 0x40000);
    try std.testing.expectEqual(@as(u64, 0x1_0004_0000), aligned.address);
    try std.testing.expectEqual(@as(usize, 2), space.liveCount());
    try std.testing.expect(space.freeSpanCount() >= 2);
}

test "explicit reservations reject overlap and release coalesces adjacent ranges" {
    var space = try AddressSpace.init(std.testing.allocator, 0x2_0000_0000, 0x80000, 0x10000);
    defer space.deinit();

    const middle = try space.reserve(0x2_0002_0000, 0x10001);
    try std.testing.expectEqual(@as(u64, 0x20000), middle.size);
    try std.testing.expectError(error.ReservationUnavailable, space.reserve(0x2_0002_0000, 0x10000));
    try std.testing.expectError(error.InvalidAlignment, space.reserve(0x2_0001_0001, 0x1000));

    try space.release(middle);
    try std.testing.expectEqual(@as(usize, 0), space.liveCount());
    try std.testing.expectEqual(@as(usize, 1), space.freeSpanCount());
    try std.testing.expectEqual(space.aperture, space.free_spans.items[0]);
    try std.testing.expectError(error.UnknownAllocation, space.release(middle));
}

test "GPU VA allocator rejects invalid ranges and reports exhaustion without wrapping" {
    try std.testing.expectError(error.InvalidAddressRange, AddressSpace.init(std.testing.allocator, 0, 0x10000, 0x10000));
    try std.testing.expectError(error.InvalidAddressRange, AddressSpace.init(std.testing.allocator, 0x10000, 0x18000, 0x10000));
    try std.testing.expectError(error.InvalidPageSize, AddressSpace.init(std.testing.allocator, 0x10000, 0x10000, 0x3000));

    var space = try AddressSpace.init(std.testing.allocator, 0x3_0000_0000, 0x10000, 0x10000);
    defer space.deinit();
    _ = try space.allocate(0x10000, 0x10000);
    try std.testing.expectError(error.OutOfAddressSpace, space.allocate(0x10000, 0x10000));
    try std.testing.expectError(error.InvalidAlignment, space.allocate(0x1000, 3));
    try std.testing.expectError(error.ZeroSize, space.reserve(0x3_0001_0000, 0));
}

test "free coalescing restores fragmented gaps in either release order" {
    var space = try AddressSpace.init(std.testing.allocator, 0x4_0000_0000, 0x60000, 0x10000);
    defer space.deinit();

    const a = try space.allocate(0x10000, 0x10000);
    const b = try space.allocate(0x10000, 0x10000);
    const c = try space.allocate(0x10000, 0x10000);
    try space.release(b);
    try space.release(a);
    try space.release(c);
    try std.testing.expectEqual(@as(usize, 1), space.freeSpanCount());
    try std.testing.expectEqual(space.aperture, space.free_spans.items[0]);
}
