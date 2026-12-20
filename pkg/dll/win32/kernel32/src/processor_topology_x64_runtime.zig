//! Bounded PE64 SYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX records.
//!
//! Rosette exposes one guest processor group. The records below describe the
//! topology the runtime can model (logical processors, one NUMA node, one
//! package, one group, one die, and one module). Cache records use a stable
//! virtual profile rather than claiming to describe the host CPU caches.

const std = @import("std");

const record_size: usize = 48;
const cache_record_size: usize = 56;
const group_record_size: usize = 80;
pub const max_processors: usize = 64;
const cache_records_per_processor: usize = 3;
const max_topology_bytes = max_processors * record_size + 4 * record_size + group_record_size +
    (max_processors * cache_records_per_processor + 1) * cache_record_size;
const relation_all: u32 = 0xFFFF;

pub const QueryStatus = enum {
    success,
    insufficient_buffer,
    invalid_parameter,
    not_supported,
};

const EncodedTopology = struct {
    bytes: [max_topology_bytes]u8 = [_]u8{0} ** max_topology_bytes,
    len: usize = 0,
};

fn normalizedProcessorCount(count: usize) usize {
    return @max(1, @min(count, max_processors));
}

fn activeMask(processor_count: usize) u64 {
    return if (processor_count == 64)
        std.math.maxInt(u64)
    else
        (@as(u64, 1) << @intCast(processor_count)) - 1;
}

pub fn highestNumaNodeNumber() u32 {
    return 0;
}

pub fn numaNodeProcessorMask(node: u8, host_processor_count: usize) ?u64 {
    if (node != 0) return null;
    return activeMask(normalizedProcessorCount(host_processor_count));
}

pub fn activeProcessorGroupCount() u16 {
    return 1;
}

pub fn activeProcessorCount(group: u16, host_processor_count: usize) ?u32 {
    if (group != 0 and group != 0xFFFF) return null;
    return @intCast(normalizedProcessorCount(host_processor_count));
}

pub fn maximumProcessorGroupCount() u16 {
    return 1;
}

pub fn maximumProcessorCount(group: u16, host_processor_count: usize) ?u32 {
    return activeProcessorCount(group, host_processor_count);
}

fn beginRecord(topology: *EncodedTopology, relationship: u32, size: usize) usize {
    const offset = topology.len;
    std.mem.writeInt(u32, topology.bytes[offset..][0..4], relationship, .little);
    std.mem.writeInt(u32, topology.bytes[offset + 4 ..][0..4], @intCast(size), .little);
    topology.len += size;
    return offset;
}

/// PROCESSOR_RELATIONSHIP is the shared union member for core, package, die,
/// and module records. Its single GROUP_AFFINITY starts at byte 32.
fn appendProcessorRelationship(topology: *EncodedTopology, relationship: u32, mask: u64) void {
    const offset = beginRecord(topology, relationship, record_size);
    std.mem.writeInt(u16, topology.bytes[offset + 30 ..][0..2], 1, .little); // GroupCount
    std.mem.writeInt(u64, topology.bytes[offset + 32 ..][0..8], mask, .little); // Mask
    std.mem.writeInt(u16, topology.bytes[offset + 40 ..][0..2], 0, .little); // Group
}

/// NUMA_NODE_RELATIONSHIP with one group mask and node zero.
fn appendNumaRelationship(topology: *EncodedTopology, mask: u64) void {
    const offset = beginRecord(topology, 1, record_size);
    std.mem.writeInt(u32, topology.bytes[offset + 8 ..][0..4], 0, .little); // NodeNumber
    std.mem.writeInt(u16, topology.bytes[offset + 30 ..][0..2], 1, .little); // GroupCount
    std.mem.writeInt(u64, topology.bytes[offset + 32 ..][0..8], mask, .little); // GroupMasks[0].Mask
    std.mem.writeInt(u16, topology.bytes[offset + 40 ..][0..2], 0, .little); // GroupMasks[0].Group
}

/// GROUP_RELATIONSHIP with a single active virtual group.
fn appendGroupRelationship(topology: *EncodedTopology, processor_count: usize, mask: u64) void {
    const offset = beginRecord(topology, 4, group_record_size);
    std.mem.writeInt(u16, topology.bytes[offset + 8 ..][0..2], 1, .little); // MaximumGroupCount
    std.mem.writeInt(u16, topology.bytes[offset + 10 ..][0..2], 1, .little); // ActiveGroupCount
    topology.bytes[offset + 32] = @intCast(processor_count); // MaximumProcessorCount
    topology.bytes[offset + 33] = @intCast(processor_count); // ActiveProcessorCount
    std.mem.writeInt(u64, topology.bytes[offset + 72 ..][0..8], mask, .little); // ActiveProcessorMask
}

/// CACHE_RELATIONSHIP using the runtime's documented virtual cache profile.
fn appendCacheRelationship(
    topology: *EncodedTopology,
    level: u8,
    associativity: u8,
    cache_size: u32,
    cache_type: u32,
    mask: u64,
) void {
    const offset = beginRecord(topology, 2, cache_record_size);
    topology.bytes[offset + 8] = level;
    topology.bytes[offset + 9] = associativity;
    std.mem.writeInt(u16, topology.bytes[offset + 10 ..][0..2], 64, .little); // LineSize
    std.mem.writeInt(u32, topology.bytes[offset + 12 ..][0..4], cache_size, .little);
    std.mem.writeInt(u32, topology.bytes[offset + 16 ..][0..4], cache_type, .little);
    std.mem.writeInt(u16, topology.bytes[offset + 38 ..][0..2], 1, .little); // GroupCount
    std.mem.writeInt(u64, topology.bytes[offset + 40 ..][0..8], mask, .little); // GroupMask.Mask
    std.mem.writeInt(u16, topology.bytes[offset + 48 ..][0..2], 0, .little); // GroupMask.Group
}

fn appendCacheRelationships(topology: *EncodedTopology, processor_count: usize, all_mask: u64) void {
    for (0..processor_count) |processor| {
        const mask = @as(u64, 1) << @intCast(processor);
        appendCacheRelationship(topology, 1, 8, 32 * 1024, 2, mask); // L1 data
        appendCacheRelationship(topology, 1, 8, 32 * 1024, 1, mask); // L1 instruction
        appendCacheRelationship(topology, 2, 8, 256 * 1024, 0, mask); // L2 unified
    }
    appendCacheRelationship(topology, 3, 16, 8 * 1024 * 1024, 0, all_mask); // shared L3
}

fn encode(relationship: u32, host_processor_count: usize) ?EncodedTopology {
    const processor_count = normalizedProcessorCount(host_processor_count);
    const mask = activeMask(processor_count);
    var topology = EncodedTopology{};

    switch (relationship) {
        0 => {
            for (0..processor_count) |processor| {
                appendProcessorRelationship(&topology, 0, @as(u64, 1) << @intCast(processor));
            }
        },
        1 => appendNumaRelationship(&topology, mask),
        2 => appendCacheRelationships(&topology, processor_count, mask),
        3 => appendProcessorRelationship(&topology, 3, mask),
        4 => appendGroupRelationship(&topology, processor_count, mask),
        5 => appendProcessorRelationship(&topology, 5, mask),
        7 => appendProcessorRelationship(&topology, 7, mask),
        relation_all => {
            for (0..processor_count) |processor| {
                appendProcessorRelationship(&topology, 0, @as(u64, 1) << @intCast(processor));
            }
            appendNumaRelationship(&topology, mask);
            appendCacheRelationships(&topology, processor_count, mask);
            appendProcessorRelationship(&topology, 3, mask);
            appendGroupRelationship(&topology, processor_count, mask);
            appendProcessorRelationship(&topology, 5, mask);
            appendProcessorRelationship(&topology, 7, mask);
        },
        // RelationNumaNodeEx is not modeled yet; it is not silently
        // represented as false data.
        6 => return null,
        else => return null,
    }
    return topology;
}

/// Implement the documented size-probe/fill contract using only guest
/// addresses. The byte records never contain host pointers.
pub fn query(
    state: anytype,
    relationship: u32,
    buffer: u64,
    returned_length: u64,
    host_processor_count: usize,
    guest_range_available: anytype,
    copy_guest_bytes: anytype,
) QueryStatus {
    if (returned_length == 0 or !guest_range_available(state, returned_length, 4)) return .invalid_parameter;
    const topology = encode(relationship, host_processor_count) orelse return .not_supported;
    const supplied_length = state.read32(returned_length);
    const required_length: u32 = @intCast(topology.len);
    state.write32(returned_length, required_length);

    if (buffer == 0 or supplied_length < required_length) return .insufficient_buffer;
    if (!guest_range_available(state, buffer, required_length)) return .invalid_parameter;
    if (!copy_guest_bytes(state, buffer, topology.bytes[0..topology.len])) return .invalid_parameter;
    return .success;
}
