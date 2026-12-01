//! Source-derived Win32 PascalScript procedure-record layout helpers.
//!
//! Inno Setup's 32-bit Pascal Script runtime stores `TProcRec.Name` as a
//! 256-byte ShortString followed by a 32-bit `MakeHash` value. Keep this
//! parser pure so memory-scan diagnostics can be tested without executing a
//! guest image or trusting a guessed heap pointer.
const std = @import("std");

pub const ProcRecordLayout = struct {
    pub const name_offset: usize = 0;
    pub const name_capacity: usize = 256;
    pub const hash_offset: usize = 256;
    pub const pointer_size: usize = 4;
    pub const proc_ptr_offset: usize = 260;
    pub const free_proc_offset: usize = 264;
    pub const ext1_offset: usize = 268;
    pub const ext2_offset: usize = 272;
    pub const size: usize = 276;
};

pub const ListLayout = struct {
    // Win32 TObject contributes the VMT pointer at offset zero.
    pub const data_offset: usize = 4;
    pub const capacity_offset: usize = 8;
    pub const count_offset: usize = 12;
    pub const fields_size: usize = 16;
    pub const initial_capacity: u32 = 16;
    pub const capacity_increment: u32 = 32;
};

/// 32-bit Delphi class fields from TPSExec's declaration. Object offsets
/// include the TObject VMT pointer; booleans are byte-sized and the following
/// method pointer is 4-byte aligned. The last field offset is the lookup list
/// used by TPSExec.ImportProc.
pub const ExecLayout = struct {
    pub const vmt_offset: usize = 0;
    pub const on_get_n_variant_offset: usize = 4;
    pub const on_set_n_variant_offset: usize = 8;
    pub const id_offset: usize = 12;
    pub const jump_flag_offset: usize = 16;
    pub const call_cleanup_offset: usize = 17;
    pub const on_exception_offset: usize = 20;
    pub const return_address_type_offset: usize = 24;
    pub const variant_type_offset: usize = 28;
    pub const variant_array_type_offset: usize = 32;
    pub const attribute_types_offset: usize = 36;
    pub const exception_stack_offset: usize = 40;
    pub const resources_offset: usize = 44;
    pub const exported_vars_offset: usize = 48;
    pub const types_offset: usize = 52;
    pub const procedures_offset: usize = 56;
    pub const global_vars_offset: usize = 60;
    pub const temp_vars_offset: usize = 64;
    pub const stack_offset: usize = 68;
    pub const main_proc_offset: usize = 72;
    pub const status_offset: usize = 76;
    pub const current_proc_offset: usize = 80;
    pub const data_offset: usize = 84;
    pub const data_length_offset: usize = 88;
    pub const current_position_offset: usize = 92;
    pub const current_stack_base_offset: usize = 96;
    pub const on_run_line_offset: usize = 100;
    pub const special_proc_list_offset: usize = 104;
    pub const registered_proc_list_offset: usize = 108;
    pub const minimum_size: usize = 112;
};

pub const RecordStatus = enum {
    valid,
    truncated,
    empty_name,
    invalid_name,
    hash_mismatch,
};

pub const Inspection = struct {
    status: RecordStatus,
    name_length: u8 = 0,
    stored_hash: ?u32 = null,
    computed_hash: ?u32 = null,

    pub fn name(self: Inspection, record: []const u8) ?[]const u8 {
        if (self.name_length == 0 or record.len < ProcRecordLayout.name_capacity) return null;
        return record[ProcRecordLayout.name_offset + 1 ..][0..self.name_length];
    }
};

/// Pascal Script's `MakeHash`: rotate the 32-bit accumulator left seven bits,
/// then add the next byte with 32-bit wraparound.
pub fn makeHash(bytes: []const u8) u32 {
    var hash: u32 = 0;
    for (bytes) |byte| hash = std.math.rotl(u32, hash, 7) +% byte;
    return hash;
}

/// Inspect a guest TProcRec-sized byte range without dereferencing any guest
/// pointers. Name bytes must be printable ASCII because the built-in function
/// names in this runtime are AnsiString identifiers.
pub fn inspect(record: []const u8) Inspection {
    if (record.len < ProcRecordLayout.size) return .{ .status = .truncated };
    const length = record[ProcRecordLayout.name_offset];
    if (length == 0) return .{ .status = .empty_name };
    const name_bytes = record[ProcRecordLayout.name_offset + 1 ..][0..length];
    for (name_bytes) |byte| {
        if (byte < 0x21 or byte > 0x7e) return .{ .status = .invalid_name, .name_length = length };
    }
    const stored = std.mem.readInt(u32, record[ProcRecordLayout.hash_offset..][0..4], .little);
    const computed = makeHash(name_bytes);
    return .{
        .status = if (stored == computed) .valid else .hash_mismatch,
        .name_length = length,
        .stored_hash = stored,
        .computed_hash = computed,
    };
}

pub fn matches(record: []const u8, requested_name: []const u8) bool {
    const result = inspect(record);
    if (result.status != .valid) return false;
    const record_name = result.name(record) orelse return false;
    return std.mem.eql(u8, record_name, requested_name);
}

pub fn capacityGrowthCanReach(capacity: u32, count: u32) bool {
    if (count > capacity or capacity < ListLayout.initial_capacity) return false;
    if (count == 0) return true;
    var reached = ListLayout.initial_capacity;
    while (reached < count and reached < capacity) : (reached += ListLayout.capacity_increment) {}
    return reached == capacity;
}

test "Pascal Script MakeHash matches the observed registry function hash" {
    try std.testing.expectEqual(@as(u32, 0x8AB9_3D57), makeHash("REGQUERYSTRINGVALUE"));
    try std.testing.expectEqual(makeHash("REGQUERYSTRINGVALUE"), makeHash("REGQUERYSTRINGVALUE"));
    try std.testing.expect(makeHash("RegQueryStringValue") != makeHash("REGQUERYSTRINGVALUE"));
}

test "TProcRec parser requires the exact name and matching stored hash" {
    var bytes = [_]u8{0} ** ProcRecordLayout.size;
    const identifier = "REGQUERYSTRINGVALUE";
    bytes[0] = @intCast(identifier.len);
    @memcpy(bytes[1 .. 1 + identifier.len], identifier);
    std.mem.writeInt(u32, bytes[ProcRecordLayout.hash_offset..][0..4], makeHash(identifier), .little);
    try std.testing.expect(matches(&bytes, identifier));
    try std.testing.expect(!matches(&bytes, "REGVALUEEXISTS"));

    bytes[ProcRecordLayout.hash_offset] ^= 1;
    try std.testing.expectEqual(RecordStatus.hash_mismatch, inspect(&bytes).status);
    try std.testing.expect(!matches(&bytes, identifier));
}

test "TProcRec parser classifies truncation, empty and malformed names" {
    try std.testing.expectEqual(RecordStatus.truncated, inspect(&[_]u8{0} ** (ProcRecordLayout.size - 1)).status);

    var bytes = [_]u8{0} ** ProcRecordLayout.size;
    try std.testing.expectEqual(RecordStatus.empty_name, inspect(&bytes).status);

    bytes[0] = 1;
    bytes[1] = ' ';
    try std.testing.expectEqual(RecordStatus.invalid_name, inspect(&bytes).status);
}

test "TPSList capacity growth accepts the observed 291 entries in 304 slots" {
    try std.testing.expect(capacityGrowthCanReach(304, 291));
    try std.testing.expect(!capacityGrowthCanReach(300, 291));
    try std.testing.expect(!capacityGrowthCanReach(304, 305));
}

test "TPSExec registered procedure field follows the documented Win32 field order" {
    try std.testing.expectEqual(@as(usize, 0x6c), ExecLayout.registered_proc_list_offset);
    try std.testing.expectEqual(@as(usize, 0x70), ExecLayout.minimum_size);
}
