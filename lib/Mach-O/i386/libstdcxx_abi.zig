//! Small guest-side compatibility surface for the pre-C++11 libstdc++ string ABI.
//!
//! The i386 ABI used by older macOS titles stores a pointer to characters in
//! each std::string object. A three-word representation header immediately
//! precedes the characters: length, capacity, and reference count.

const std = @import("std");

const rep_header_size: u32 = 12;
const maximum_string_size: u32 = 16 * 1024 * 1024;
const rb_node_size: u32 = 16;

pub const empty_rep_storage_size: u32 = 16;

pub const Guest = struct {
    allocator: std.mem.Allocator,
    context: *anyopaque,
    memory_base: u32,
    memory: []u8,
    empty_rep_base: u32,
    argument: *const fn (*anyopaque, u32) u32,
    allocate_tracked: *const fn (*anyopaque, u32) ?u32,
    forget_tracked: *const fn (*anyopaque, u32) void,
};

pub const Dispatch = struct {
    eax: u32,
    outcome: []const u8,
};

pub fn isEmptyRepStorageSymbol(symbol: []const u8) bool {
    return std.mem.eql(u8, canonicalName(symbol), "ZNSs4_Rep20_S_empty_rep_storageE");
}

pub fn handlesImport(raw_name: []const u8) bool {
    const name = canonicalName(raw_name);
    return std.mem.eql(u8, name, "ZNSt8ios_base4InitC1Ev") or
        std.mem.eql(u8, name, "ZNSsC1EPKcRKSaIcE") or
        std.mem.eql(u8, name, "ZNSsC1ERKSs") or
        std.mem.eql(u8, name, "ZNSs6assignEPKcm") or
        std.mem.eql(u8, name, "ZNSs6assignERKSs") or
        std.mem.eql(u8, name, "ZNSs6resizeEmc") or
        std.mem.eql(u8, name, "ZNSs12_M_leak_hardEv") or
        std.mem.eql(u8, name, "ZNSs6appendERKSs") or
        std.mem.eql(u8, name, "ZNSs6appendEPKcm") or
        std.mem.eql(u8, name, "ZNSs9push_backEc") or
        std.mem.eql(u8, name, "ZNKSs7compareERKSs") or
        std.mem.eql(u8, name, "ZNKSs7compareEmmRKSs") or
        std.mem.eql(u8, name, "ZNSsD2Ev") or
        std.mem.eql(u8, name, "ZSt29_Rb_tree_insert_and_rebalancebPSt18_Rb_tree_node_baseS0_RS_") or
        std.mem.eql(u8, name, "ZSt18_Rb_tree_decrementPSt18_Rb_tree_node_base") or
        std.mem.eql(u8, name, "ZSt18_Rb_tree_incrementPSt18_Rb_tree_node_base") or
        std.mem.eql(u8, name, "ZNSs4_Rep10_M_destroyERKSaIcE");
}

/// Returns null for imports this shim does not own. The supported operations
/// preserve the legacy COW string object layout so guest inline methods can
/// continue to inspect or mutate their representations.
pub fn dispatch(guest: Guest, raw_name: []const u8) ?Dispatch {
    const name = canonicalName(raw_name);
    if (std.mem.eql(u8, name, "ZNSt8ios_base4InitC1Ev")) {
        // This constructor only establishes the standard stream globals. The
        // current guest path does not provide host iostream objects; keeping
        // the no-op explicit avoids routing a void constructor through an
        // unresolved import thunk.
        return .{ .eax = 0, .outcome = "ios-base-init-noop" };
    }
    if (std.mem.eql(u8, name, "ZNSsC1EPKcRKSaIcE")) {
        const object = guest.argument(guest.context, 0);
        const source = guest.argument(guest.context, 1);
        const bytes = cString(guest, source) orelse return .{ .eax = 0, .outcome = "invalid-c-string" };
        const result = constructFromBytes(guest, object, bytes) orelse return .{ .eax = 0, .outcome = "construct-c-string-failed" };
        return .{ .eax = result, .outcome = "construct-c-string" };
    }
    if (std.mem.eql(u8, name, "ZNSsC1ERKSs")) {
        const object = guest.argument(guest.context, 0);
        const source_object = guest.argument(guest.context, 1);
        const source = stringView(guest, source_object) orelse return .{ .eax = 0, .outcome = "invalid-source-string" };
        const result = constructFromBytes(guest, object, source.bytes) orelse return .{ .eax = 0, .outcome = "copy-construct-failed" };
        return .{ .eax = result, .outcome = "copy-construct" };
    }
    if (std.mem.eql(u8, name, "ZNSs6assignEPKcm")) {
        const object = guest.argument(guest.context, 0);
        const source_address = guest.argument(guest.context, 1);
        const length = guest.argument(guest.context, 2);
        if (length > maximum_string_size) return .{ .eax = 0, .outcome = "string-range-too-large" };
        const source = guestSlice(guest, source_address, length) orelse return .{ .eax = 0, .outcome = "invalid-source-range" };
        const result = assignBytes(guest, object, source) orelse return .{ .eax = 0, .outcome = "assign-c-string-range-failed" };
        return .{ .eax = result, .outcome = "assign-c-string-range" };
    }
    if (std.mem.eql(u8, name, "ZNSs6assignERKSs")) {
        const object = guest.argument(guest.context, 0);
        const source_object = guest.argument(guest.context, 1);
        if (object == source_object) return .{ .eax = object, .outcome = "self-assign" };
        const source = stringView(guest, source_object) orelse return .{ .eax = 0, .outcome = "invalid-source-string" };
        const result = assignBytes(guest, object, source.bytes) orelse return .{ .eax = 0, .outcome = "assign-string-failed" };
        return .{ .eax = result, .outcome = "assign-string" };
    }
    if (std.mem.eql(u8, name, "ZNSs6resizeEmc")) {
        const object = guest.argument(guest.context, 0);
        const requested_length = guest.argument(guest.context, 1);
        const fill_byte: u8 = @truncate(guest.argument(guest.context, 2));
        if (requested_length > maximum_string_size) {
            return .{ .eax = 0, .outcome = "resize-too-large" };
        }
        const current = stringView(guest, object) orelse return .{ .eax = 0, .outcome = "resize-invalid-string" };
        const target_length: usize = @intCast(requested_length);
        if (target_length <= current.bytes.len) {
            _ = assignBytes(guest, object, current.bytes[0..target_length]) orelse
                return .{ .eax = 0, .outcome = "resize-shrink-failed" };
            return .{ .eax = 0, .outcome = "resize-shrink" };
        }

        const resized = guest.allocator.alloc(u8, target_length) catch return .{ .eax = 0, .outcome = "resize-allocation-failed" };
        defer guest.allocator.free(resized);
        @memcpy(resized[0..current.bytes.len], current.bytes);
        @memset(resized[current.bytes.len..], fill_byte);
        _ = assignBytes(guest, object, resized) orelse return .{ .eax = 0, .outcome = "resize-grow-failed" };
        return .{ .eax = 0, .outcome = "resize-grow" };
    }
    if (std.mem.eql(u8, name, "ZNSs6appendERKSs")) {
        const object = guest.argument(guest.context, 0);
        const source_object = guest.argument(guest.context, 1);
        const destination = stringView(guest, object) orelse return .{ .eax = 0, .outcome = "append-invalid-destination" };
        const source = stringView(guest, source_object) orelse return .{ .eax = 0, .outcome = "append-invalid-source" };
        if (source.bytes.len == 0) return .{ .eax = object, .outcome = "append-empty" };
        const total_length = std.math.add(usize, destination.bytes.len, source.bytes.len) catch
            return .{ .eax = 0, .outcome = "append-length-overflow" };
        if (total_length > maximum_string_size) return .{ .eax = 0, .outcome = "append-too-large" };
        const combined = guest.allocator.alloc(u8, total_length) catch return .{ .eax = 0, .outcome = "append-allocation-failed" };
        defer guest.allocator.free(combined);
        @memcpy(combined[0..destination.bytes.len], destination.bytes);
        @memcpy(combined[destination.bytes.len..], source.bytes);
        const result = assignBytes(guest, object, combined) orelse return .{ .eax = 0, .outcome = "append-write-failed" };
        return .{ .eax = result, .outcome = "append-string" };
    }
    if (std.mem.eql(u8, name, "ZNSs6appendEPKcm")) {
        const object = guest.argument(guest.context, 0);
        const source_address = guest.argument(guest.context, 1);
        const source_length = guest.argument(guest.context, 2);
        if (source_length > maximum_string_size) return .{ .eax = 0, .outcome = "append-range-too-large" };
        const destination = stringView(guest, object) orelse return .{ .eax = 0, .outcome = "append-invalid-destination" };
        const source = guestSlice(guest, source_address, source_length) orelse return .{ .eax = 0, .outcome = "append-invalid-source-range" };
        if (source.len == 0) return .{ .eax = object, .outcome = "append-empty-range" };
        const total_length = std.math.add(usize, destination.bytes.len, source.len) catch
            return .{ .eax = 0, .outcome = "append-length-overflow" };
        if (total_length > maximum_string_size) return .{ .eax = 0, .outcome = "append-too-large" };
        const combined = guest.allocator.alloc(u8, total_length) catch return .{ .eax = 0, .outcome = "append-allocation-failed" };
        defer guest.allocator.free(combined);
        @memcpy(combined[0..destination.bytes.len], destination.bytes);
        @memcpy(combined[destination.bytes.len..], source);
        const result = assignBytes(guest, object, combined) orelse return .{ .eax = 0, .outcome = "append-write-failed" };
        return .{ .eax = result, .outcome = "append-c-string-range" };
    }
    if (std.mem.eql(u8, name, "ZNSs9push_backEc")) {
        const object = guest.argument(guest.context, 0);
        const character: u8 = @truncate(guest.argument(guest.context, 1));
        const destination = stringView(guest, object) orelse return .{ .eax = 0, .outcome = "push-back-invalid-destination" };
        const total_length = std.math.add(usize, destination.bytes.len, 1) catch
            return .{ .eax = 0, .outcome = "push-back-length-overflow" };
        if (total_length > maximum_string_size) return .{ .eax = 0, .outcome = "push-back-too-large" };
        const combined = guest.allocator.alloc(u8, total_length) catch
            return .{ .eax = 0, .outcome = "push-back-allocation-failed" };
        defer guest.allocator.free(combined);
        @memcpy(combined[0..destination.bytes.len], destination.bytes);
        combined[destination.bytes.len] = character;
        _ = assignBytes(guest, object, combined) orelse
            return .{ .eax = 0, .outcome = "push-back-write-failed" };
        return .{ .eax = 0, .outcome = "push-back-char" };
    }
    if (std.mem.eql(u8, name, "ZNKSs7compareERKSs")) {
        const lhs_object = guest.argument(guest.context, 0);
        const rhs_object = guest.argument(guest.context, 1);
        const lhs = stringView(guest, lhs_object) orelse return .{ .eax = 0, .outcome = "compare-invalid-left" };
        const rhs = stringView(guest, rhs_object) orelse return .{ .eax = 0, .outcome = "compare-invalid-right" };
        return .{ .eax = @bitCast(compareBytes(lhs.bytes, rhs.bytes)), .outcome = "compare-strings" };
    }
    if (std.mem.eql(u8, name, "ZNKSs7compareEmmRKSs")) {
        const lhs_object = guest.argument(guest.context, 0);
        const position: usize = guest.argument(guest.context, 1);
        const requested_length: usize = guest.argument(guest.context, 2);
        const rhs_object = guest.argument(guest.context, 3);
        const lhs = stringView(guest, lhs_object) orelse return .{ .eax = 0, .outcome = "compare-invalid-left" };
        const rhs = stringView(guest, rhs_object) orelse return .{ .eax = 0, .outcome = "compare-invalid-right" };
        if (position > lhs.bytes.len) return .{ .eax = 0, .outcome = "compare-position-out-of-range" };
        const remaining = lhs.bytes[position..];
        const compared_length = @min(requested_length, remaining.len);
        return .{ .eax = @bitCast(compareBytes(remaining[0..compared_length], rhs.bytes)), .outcome = "compare-substring" };
    }
    if (std.mem.eql(u8, name, "ZSt18_Rb_tree_decrementPSt18_Rb_tree_node_base")) {
        const node = guest.argument(guest.context, 0);
        const result = decrementRbTreeNode(guest, node);
        return .{ .eax = result orelse 0, .outcome = if (result != null) "rb-tree-decrement" else "rb-tree-decrement-invalid" };
    }
    if (std.mem.eql(u8, name, "ZSt18_Rb_tree_incrementPSt18_Rb_tree_node_base")) {
        const node = guest.argument(guest.context, 0);
        const result = incrementRbTreeNode(guest, node);
        return .{ .eax = result orelse 0, .outcome = if (result != null) "rb-tree-increment" else "rb-tree-increment-invalid" };
    }
    if (std.mem.eql(u8, name, "ZNSs12_M_leak_hardEv")) {
        const object = guest.argument(guest.context, 0);
        const view = stringView(guest, object) orelse return .{ .eax = 0, .outcome = "leak-invalid-string" };
        if (view.representation == guest.empty_rep_base) {
            return .{ .eax = 0, .outcome = "leak-empty-representation" };
        }
        const refcount_bytes = guestSlice(guest, view.representation + 8, 4) orelse
            return .{ .eax = 0, .outcome = "leak-invalid-representation" };
        const refcount: i32 = @bitCast(std.mem.readInt(u32, refcount_bytes[0..4], .little));
        if (refcount > 0) {
            const detached_data = makeStringData(guest, view.bytes) orelse
                return .{ .eax = 0, .outcome = "leak-detach-failed" };
            writeU32(guest, object, detached_data) orelse
                return .{ .eax = 0, .outcome = "leak-object-write-failed" };
            releaseStringData(guest, view.data);
            const detached_representation = detached_data - rep_header_size;
            const detached_refcount = guestSlice(guest, detached_representation + 8, 4) orelse
                return .{ .eax = 0, .outcome = "leak-detached-representation-invalid" };
            std.mem.writeInt(u32, detached_refcount[0..4], @bitCast(@as(i32, -1)), .little);
            return .{ .eax = 0, .outcome = "leak-detach" };
        }
        std.mem.writeInt(u32, refcount_bytes[0..4], @bitCast(@as(i32, -1)), .little);
        return .{ .eax = 0, .outcome = "leak-mark-unique" };
    }
    if (std.mem.eql(u8, name, "ZNSsD2Ev")) {
        const object = guest.argument(guest.context, 0);
        const object_bytes = guestSlice(guest, object, 4) orelse return .{ .eax = 0, .outcome = "destroy-invalid-object" };
        const data = std.mem.readInt(u32, object_bytes[0..4], .little);
        releaseStringData(guest, data);
        if (guest.empty_rep_base != 0) {
            writeU32(guest, object, guest.empty_rep_base + rep_header_size) orelse
                return .{ .eax = 0, .outcome = "destroy-reset-failed" };
        } else {
            writeU32(guest, object, 0) orelse return .{ .eax = 0, .outcome = "destroy-reset-failed" };
        }
        return .{ .eax = 0, .outcome = "destroy-string" };
    }
    if (std.mem.eql(u8, name, "ZSt29_Rb_tree_insert_and_rebalancebPSt18_Rb_tree_node_baseS0_RS_")) {
        const result = insertRbTreeNode(
            guest,
            guest.argument(guest.context, 0) != 0,
            guest.argument(guest.context, 1),
            guest.argument(guest.context, 2),
            guest.argument(guest.context, 3),
        );
        return .{ .eax = 0, .outcome = if (result) "rb-tree-insert" else "rb-tree-insert-invalid" };
    }
    if (std.mem.eql(u8, name, "ZNSs4_Rep10_M_destroyERKSaIcE")) {
        const representation = guest.argument(guest.context, 0);
        if (representation != guest.empty_rep_base and validRepresentation(guest, representation)) {
            guest.forget_tracked(guest.context, representation);
        }
        return .{ .eax = 0, .outcome = "destroy-representation" };
    }
    return null;
}

const StringView = struct {
    data: u32,
    representation: u32,
    length: u32,
    bytes: []const u8,
};

fn constructFromBytes(guest: Guest, object: u32, source: []const u8) ?u32 {
    if (guestSlice(guest, object, 4) == null or source.len > @as(usize, maximum_string_size)) return null;
    const data = makeStringData(guest, source) orelse return null;
    writeU32(guest, object, data) orelse return null;
    return object;
}

fn assignBytes(guest: Guest, object: u32, source: []const u8) ?u32 {
    const object_bytes = guestSlice(guest, object, 4) orelse return null;
    if (source.len > @as(usize, maximum_string_size)) return null;
    const old_data = std.mem.readInt(u32, object_bytes[0..4], .little);

    // Copy before allocating or releasing the old representation: callers may
    // assign a substring that aliases the destination string itself.
    const source_copy = guest.allocator.dupe(u8, source) catch return null;
    defer guest.allocator.free(source_copy);

    const new_data = makeStringData(guest, source_copy) orelse return null;
    writeU32(guest, object, new_data) orelse return null;
    releaseStringData(guest, old_data);
    return object;
}

fn makeStringData(guest: Guest, source: []const u8) ?u32 {
    if (source.len == 0 and guest.empty_rep_base != 0) return guest.empty_rep_base + rep_header_size;

    const length: u32 = @intCast(source.len);
    const allocation_size = std.math.add(u32, rep_header_size, length) catch return null;
    const total_size = std.math.add(u32, allocation_size, 1) catch return null;
    const representation = guest.allocate_tracked(guest.context, total_size) orelse return null;
    const storage = guestSlice(guest, representation, total_size) orelse {
        guest.forget_tracked(guest.context, representation);
        return null;
    };
    std.mem.writeInt(u32, storage[0..4], length, .little);
    std.mem.writeInt(u32, storage[4..8], length, .little);
    std.mem.writeInt(u32, storage[8..12], 0, .little);
    @memcpy(storage[rep_header_size .. rep_header_size + length], source);
    storage[allocation_size] = 0;
    return representation + rep_header_size;
}

fn releaseStringData(guest: Guest, data: u32) void {
    if (data < guest.memory_base + rep_header_size) return;
    const representation = data - rep_header_size;
    if (representation == guest.empty_rep_base or !validRepresentation(guest, representation)) return;
    const refcount_bytes = guestSlice(guest, representation + 8, 4) orelse return;
    const refcount: i32 = @bitCast(std.mem.readInt(u32, refcount_bytes[0..4], .little));
    if (refcount > 0) {
        std.mem.writeInt(u32, refcount_bytes[0..4], @bitCast(refcount - 1), .little);
    } else {
        guest.forget_tracked(guest.context, representation);
    }
}

fn stringView(guest: Guest, object: u32) ?StringView {
    const object_bytes = guestSlice(guest, object, 4) orelse return null;
    const data = std.mem.readInt(u32, object_bytes[0..4], .little);
    if (data < guest.memory_base + rep_header_size) return null;
    const representation = data - rep_header_size;
    const header = guestSlice(guest, representation, rep_header_size) orelse return null;
    const length = std.mem.readInt(u32, header[0..4], .little);
    const capacity = std.mem.readInt(u32, header[4..8], .little);
    if (length > capacity or length > maximum_string_size) return null;
    const bytes = guestSlice(guest, data, length) orelse return null;
    return .{ .data = data, .representation = representation, .length = length, .bytes = bytes };
}

fn validRepresentation(guest: Guest, representation: u32) bool {
    const header = guestSlice(guest, representation, rep_header_size) orelse return false;
    const length = std.mem.readInt(u32, header[0..4], .little);
    const capacity = std.mem.readInt(u32, header[4..8], .little);
    if (length > capacity or capacity > maximum_string_size) return false;
    const total = std.math.add(u32, rep_header_size, capacity) catch return false;
    const terminated = std.math.add(u32, total, 1) catch return false;
    return guestSlice(guest, representation, terminated) != null;
}

fn cString(guest: Guest, address: u32) ?[]const u8 {
    if (address < guest.memory_base) return null;
    const offset: usize = @intCast(address - guest.memory_base);
    if (offset >= guest.memory.len) return null;
    const available = guest.memory[offset..];
    const limit = @min(available.len, @as(usize, maximum_string_size) + 1);
    const bytes = available[0..limit];
    const length = std.mem.indexOfScalar(u8, bytes, 0) orelse return null;
    return bytes[0..length];
}

fn guestSlice(guest: Guest, address: u32, length: u32) ?[]u8 {
    if (address < guest.memory_base) return null;
    const offset: usize = @intCast(address - guest.memory_base);
    const count: usize = @intCast(length);
    if (offset > guest.memory.len or count > guest.memory.len - offset) return null;
    return guest.memory[offset .. offset + count];
}

fn writeU32(guest: Guest, address: u32, value: u32) ?void {
    const bytes = guestSlice(guest, address, 4) orelse return null;
    std.mem.writeInt(u32, bytes[0..4], value, .little);
}

fn insertRbTreeNode(guest: Guest, insert_left: bool, node: u32, parent: u32, header: u32) bool {
    if (node == 0 or parent == 0 or header == 0 or
        guestSlice(guest, node, rb_node_size) == null or
        guestSlice(guest, parent, rb_node_size) == null or
        guestSlice(guest, header, rb_node_size) == null)
    {
        return false;
    }

    if (writeU32(guest, node, 0) == null or
        writeU32(guest, node + 4, parent) == null or
        writeU32(guest, node + 8, 0) == null or
        writeU32(guest, node + 12, 0) == null)
    {
        return false;
    }

    if (parent == header) {
        // The first node is simultaneously root, leftmost, and rightmost.
        // libstdc++'s header stores those three links separately.
        if (writeU32(guest, header + 4, node) == null or
            writeU32(guest, header + 8, node) == null or
            writeU32(guest, header + 12, node) == null)
        {
            return false;
        }
    } else if (insert_left) {
        if (writeU32(guest, parent + 8, node) == null) return false;
        if (readU32(guest, header + 8) == parent and writeU32(guest, header + 8, node) == null) return false;
    } else {
        if (writeU32(guest, parent + 12, node) == null) return false;
        if (readU32(guest, header + 12) == parent and writeU32(guest, header + 12, node) == null) return false;
    }

    var current = node;
    var rebalances: u8 = 0;
    while (current != readU32(guest, header + 4) and rebalances < 64) : (rebalances += 1) {
        const current_parent = readU32(guest, current + 4);
        if (current_parent == 0 or readU32(guest, current_parent) != 0) break;
        const grandparent = readU32(guest, current_parent + 4);
        if (grandparent == 0 or guestSlice(guest, grandparent, rb_node_size) == null) return false;

        if (current_parent == readU32(guest, grandparent + 8)) {
            const uncle = readU32(guest, grandparent + 12);
            if (uncle != 0 and guestSlice(guest, uncle, rb_node_size) != null and readU32(guest, uncle) == 0) {
                if (writeU32(guest, current_parent, 1) == null or
                    writeU32(guest, uncle, 1) == null or
                    writeU32(guest, grandparent, 0) == null)
                {
                    return false;
                }
                current = grandparent;
            } else {
                if (current == readU32(guest, current_parent + 12)) {
                    current = current_parent;
                    if (!rotateRbLeft(guest, current, header)) return false;
                }
                const adjusted_parent = readU32(guest, current + 4);
                const adjusted_grandparent = if (adjusted_parent != 0) readU32(guest, adjusted_parent + 4) else 0;
                if (adjusted_parent == 0 or adjusted_grandparent == 0 or
                    writeU32(guest, adjusted_parent, 1) == null or
                    writeU32(guest, adjusted_grandparent, 0) == null or
                    !rotateRbRight(guest, adjusted_grandparent, header))
                {
                    return false;
                }
            }
        } else {
            const uncle = readU32(guest, grandparent + 8);
            if (uncle != 0 and guestSlice(guest, uncle, rb_node_size) != null and readU32(guest, uncle) == 0) {
                if (writeU32(guest, current_parent, 1) == null or
                    writeU32(guest, uncle, 1) == null or
                    writeU32(guest, grandparent, 0) == null)
                {
                    return false;
                }
                current = grandparent;
            } else {
                if (current == readU32(guest, current_parent + 8)) {
                    current = current_parent;
                    if (!rotateRbRight(guest, current, header)) return false;
                }
                const adjusted_parent = readU32(guest, current + 4);
                const adjusted_grandparent = if (adjusted_parent != 0) readU32(guest, adjusted_parent + 4) else 0;
                if (adjusted_parent == 0 or adjusted_grandparent == 0 or
                    writeU32(guest, adjusted_parent, 1) == null or
                    writeU32(guest, adjusted_grandparent, 0) == null or
                    !rotateRbLeft(guest, adjusted_grandparent, header))
                {
                    return false;
                }
            }
        }
    }

    const root = readU32(guest, header + 4);
    return root != 0 and writeU32(guest, root, 1) != null;
}

fn rotateRbLeft(guest: Guest, node: u32, header: u32) bool {
    const pivot = readU32(guest, node + 12);
    if (pivot == 0 or guestSlice(guest, pivot, rb_node_size) == null) return false;
    const pivot_left = readU32(guest, pivot + 8);
    if (writeU32(guest, node + 12, pivot_left) == null) return false;
    if (pivot_left != 0 and writeU32(guest, pivot_left + 4, node) == null) return false;
    const parent = readU32(guest, node + 4);
    if (writeU32(guest, pivot + 4, parent) == null) return false;
    if (node == readU32(guest, header + 4)) {
        if (writeU32(guest, header + 4, pivot) == null) return false;
    } else if (parent != 0 and node == readU32(guest, parent + 8)) {
        if (writeU32(guest, parent + 8, pivot) == null) return false;
    } else if (parent == 0 or writeU32(guest, parent + 12, pivot) == null) {
        return false;
    }
    return writeU32(guest, pivot + 8, node) != null and writeU32(guest, node + 4, pivot) != null;
}

fn rotateRbRight(guest: Guest, node: u32, header: u32) bool {
    const pivot = readU32(guest, node + 8);
    if (pivot == 0 or guestSlice(guest, pivot, rb_node_size) == null) return false;
    const pivot_right = readU32(guest, pivot + 12);
    if (writeU32(guest, node + 8, pivot_right) == null) return false;
    if (pivot_right != 0 and writeU32(guest, pivot_right + 4, node) == null) return false;
    const parent = readU32(guest, node + 4);
    if (writeU32(guest, pivot + 4, parent) == null) return false;
    if (node == readU32(guest, header + 4)) {
        if (writeU32(guest, header + 4, pivot) == null) return false;
    } else if (parent != 0 and node == readU32(guest, parent + 12)) {
        if (writeU32(guest, parent + 12, pivot) == null) return false;
    } else if (parent == 0 or writeU32(guest, parent + 8, pivot) == null) {
        return false;
    }
    return writeU32(guest, pivot + 12, node) != null and writeU32(guest, node + 4, pivot) != null;
}

fn readU32(guest: Guest, address: u32) u32 {
    const bytes = guestSlice(guest, address, 4) orelse return 0;
    return std.mem.readInt(u32, bytes[0..4], .little);
}

fn compareBytes(lhs: []const u8, rhs: []const u8) i32 {
    const shared = @min(lhs.len, rhs.len);
    for (lhs[0..shared], rhs[0..shared]) |left, right| {
        if (left < right) return -1;
        if (left > right) return 1;
    }
    if (lhs.len < rhs.len) return -1;
    if (lhs.len > rhs.len) return 1;
    return 0;
}

fn decrementRbTreeNode(guest: Guest, node: u32) ?u32 {
    if (node == 0 or guestSlice(guest, node, rb_node_size) == null) return null;

    const parent = readU32(guest, node + 4);
    if (parent == 0 or guestSlice(guest, parent, rb_node_size) == null) return null;

    // The red header node's parent points to the root, whose parent points
    // back to the header. Decrementing end() returns the header's rightmost.
    if (readU32(guest, node) == 0 and readU32(guest, parent + 4) == node) {
        const rightmost = readU32(guest, node + 12);
        if (rightmost != 0 and guestSlice(guest, rightmost, rb_node_size) != null) return rightmost;
        return null;
    }

    const left = readU32(guest, node + 8);
    if (left != 0) {
        if (guestSlice(guest, left, rb_node_size) == null) return null;
        var current = left;
        var hops: usize = 0;
        const maximum_hops = guest.memory.len / @as(usize, rb_node_size) + 1;
        while (hops < maximum_hops) : (hops += 1) {
            const right = readU32(guest, current + 12);
            if (right == 0) return current;
            if (guestSlice(guest, right, rb_node_size) == null) return null;
            current = right;
        }
        return null;
    }

    var current = node;
    var ancestor = parent;
    var hops: usize = 0;
    const maximum_hops = guest.memory.len / @as(usize, rb_node_size) + 1;
    while (hops < maximum_hops) : (hops += 1) {
        if (ancestor == 0 or guestSlice(guest, ancestor, rb_node_size) == null) return null;
        if (current != readU32(guest, ancestor + 8)) return ancestor;
        current = ancestor;
        ancestor = readU32(guest, ancestor + 4);
    }
    return null;
}

fn incrementRbTreeNode(guest: Guest, node: u32) ?u32 {
    if (node == 0 or guestSlice(guest, node, rb_node_size) == null) return null;

    const right = readU32(guest, node + 12);
    if (right != 0) {
        if (guestSlice(guest, right, rb_node_size) == null) return null;
        var current = right;
        var hops: usize = 0;
        const maximum_hops = guest.memory.len / @as(usize, rb_node_size) + 1;
        while (hops < maximum_hops) : (hops += 1) {
            const left = readU32(guest, current + 8);
            if (left == 0) return current;
            if (guestSlice(guest, left, rb_node_size) == null) return null;
            current = left;
        }
        return null;
    }

    var current = node;
    var ancestor = readU32(guest, node + 4);
    var hops: usize = 0;
    const maximum_hops = guest.memory.len / @as(usize, rb_node_size) + 1;
    while (hops < maximum_hops) : (hops += 1) {
        if (ancestor == 0 or guestSlice(guest, ancestor, rb_node_size) == null) return null;
        if (current != readU32(guest, ancestor + 12)) {
            if (readU32(guest, current + 12) != ancestor) return ancestor;
            return current;
        }
        current = ancestor;
        ancestor = readU32(guest, ancestor + 4);
    }
    return null;
}

fn canonicalName(raw: []const u8) []const u8 {
    var name = raw;
    while (name.len != 0 and name[0] == '_') name = name[1..];
    if (std.mem.indexOfScalar(u8, name, '$')) |suffix| name = name[0..suffix];
    return name;
}
