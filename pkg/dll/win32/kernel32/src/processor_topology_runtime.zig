//! Kernel32's virtual processor topology exposed to PE32 guests.
//!
//! The current PE32 execution model has one guest processor and one directly
//! addressable guest thread. These values describe that guest model only;
//! they do not claim or change macOS host affinity.

pub const current_thread_pseudo_handle: u32 = 0xFFFF_FFFE;

pub const relation_processor_core: u32 = 0;
pub const relation_numa_node: u32 = 1;
pub const relation_cache: u32 = 2;
pub const relation_processor_package: u32 = 3;
pub const relation_group: u32 = 4;
pub const relation_processor_die: u32 = 5;
pub const relation_numa_node_ex: u32 = 6;
pub const relation_processor_module: u32 = 7;
pub const relation_all: u32 = 0xFFFF;

pub const processor_record_size: usize = 44;
pub const numa_record_size: usize = 44;
pub const cache_record_size: usize = 52;
pub const group_record_size: usize = 76;

pub const ProcessorNumber = extern struct {
    group: u16,
    number: u8,
    reserved: u8,
};

pub const GroupAffinity = extern struct {
    mask: u32,
    group: u16,
    reserved: [6]u8,
};

pub fn currentProcessorNumber() ProcessorNumber {
    return .{ .group = 0, .number = 0, .reserved = 0 };
}

pub fn threadGroupAffinity(thread_handle: u32) ?GroupAffinity {
    if (thread_handle != current_thread_pseudo_handle) return null;
    return .{ .mask = 1, .group = 0, .reserved = .{0} ** 6 };
}

pub fn setThreadGroupAffinity(thread_handle: u32, affinity: GroupAffinity) bool {
    if (thread_handle != current_thread_pseudo_handle) return false;
    // This PE32 runtime currently exposes one guest processor in group zero.
    // Accept only a nonempty mask contained in that virtual processor set.
    return affinity.group == 0 and affinity.mask == 1;
}

/// Size of records produced for the guest's single-processor topology.
/// Cache and group records are part of the virtual machine model; they never
/// expose host CPU counts or host affinity.
pub fn logicalProcessorInformationSize(relationship: u32) ?usize {
    return switch (relationship) {
        relation_processor_core,
        relation_processor_package,
        relation_processor_die,
        relation_processor_module,
        => processor_record_size,
        relation_numa_node, relation_numa_node_ex => numa_record_size,
        relation_cache => cache_record_size * 2,
        relation_group => group_record_size,
        relation_all => processor_record_size * 4 + numa_record_size + cache_record_size * 2 + group_record_size,
        else => null,
    };
}

fn writeU16(output: []u8, offset: usize, value: u16) void {
    output[offset] = @truncate(value);
    output[offset + 1] = @truncate(value >> 8);
}

fn writeU32(output: []u8, offset: usize, value: u32) void {
    output[offset] = @truncate(value);
    output[offset + 1] = @truncate(value >> 8);
    output[offset + 2] = @truncate(value >> 16);
    output[offset + 3] = @truncate(value >> 24);
}

fn writeHeader(output: []u8, offset: usize, relationship: u32, size: usize) void {
    writeU32(output, offset, relationship);
    writeU32(output, offset + 4, @intCast(size));
}

fn writeGroupAffinity(output: []u8, offset: usize) void {
    writeU32(output, offset, 1); // the only virtual processor is processor 0
    writeU16(output, offset + 4, 0);
}

fn writeProcessorRecord(output: []u8, offset: usize, relationship: u32) usize {
    writeHeader(output, offset, relationship, processor_record_size);
    // PROCESSOR_RELATIONSHIP: flags, efficiency, relative performance and
    // efficiency, 16 reserved bytes, GroupCount, then GROUP_AFFINITY.
    writeU16(output, offset + 30, 1);
    writeGroupAffinity(output, offset + 32);
    return offset + processor_record_size;
}

fn writeNumaRecord(output: []u8, offset: usize, relationship: u32) usize {
    writeHeader(output, offset, relationship, numa_record_size);
    // NUMA_NODE_RELATIONSHIP uses one affinity for the guest's sole node.
    writeU32(output, offset + 8, 0);
    writeU16(output, offset + 30, 1);
    writeGroupAffinity(output, offset + 32);
    return offset + numa_record_size;
}

fn writeCacheRecord(output: []u8, offset: usize, cache_type: u32) usize {
    writeHeader(output, offset, relation_cache, cache_record_size);
    output[offset + 8] = 1; // L1
    output[offset + 9] = 4; // four-way virtual cache
    writeU16(output, offset + 10, 32);
    writeU32(output, offset + 12, 16 * 1024);
    writeU32(output, offset + 16, cache_type); // instruction or data
    writeU16(output, offset + 38, 1);
    writeGroupAffinity(output, offset + 40);
    return offset + cache_record_size;
}

fn writeGroupRecord(output: []u8, offset: usize) usize {
    writeHeader(output, offset, relation_group, group_record_size);
    writeU16(output, offset + 8, 1); // MaximumGroupCount
    writeU16(output, offset + 10, 1); // ActiveGroupCount
    // PROCESSOR_GROUP_INFO begins at offset 32. Its 32-bit KAFFINITY is at
    // offset 72 in the complete record.
    output[offset + 32] = 1; // MaximumProcessorCount
    output[offset + 33] = 1; // ActiveProcessorCount
    writeU32(output, offset + 72, 1);
    return offset + group_record_size;
}

/// Encode the documented variable-length records for a single virtual CPU.
/// The output buffer must be at least logicalProcessorInformationSize bytes.
/// A null result means the relationship is not represented by this model.
pub fn writeLogicalProcessorInformation(relationship: u32, output: []u8) ?usize {
    const required = logicalProcessorInformationSize(relationship) orelse return null;
    if (output.len < required) return null;
    @memset(output[0..required], 0);

    if (relationship == relation_all) {
        var offset: usize = 0;
        offset = writeProcessorRecord(output, offset, relation_processor_core);
        offset = writeNumaRecord(output, offset, relation_numa_node_ex);
        offset = writeCacheRecord(output, offset, 2); // CacheData
        offset = writeCacheRecord(output, offset, 1); // CacheInstruction
        offset = writeProcessorRecord(output, offset, relation_processor_package);
        offset = writeGroupRecord(output, offset);
        offset = writeProcessorRecord(output, offset, relation_processor_die);
        offset = writeProcessorRecord(output, offset, relation_processor_module);
        return offset;
    }

    return switch (relationship) {
        relation_processor_core,
        relation_processor_package,
        relation_processor_die,
        relation_processor_module,
        => writeProcessorRecord(output, 0, relationship),
        relation_numa_node, relation_numa_node_ex => writeNumaRecord(output, 0, relationship),
        relation_cache => blk: {
            _ = writeCacheRecord(output, 0, 2);
            _ = writeCacheRecord(output, cache_record_size, 1);
            break :blk cache_record_size * 2;
        },
        relation_group => writeGroupRecord(output, 0),
        else => null,
    };
}
