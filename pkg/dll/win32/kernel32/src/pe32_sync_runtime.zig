//! Bounded process-local state for Kernel32 synchronization APIs in PE32.
//!
//! The PE32 executor currently schedules one guest thread. This module keeps
//! one-time initialization state guest-process-local and defines the storage
//! contract used by its condition-variable and SRW-lock adapters.

pub const init_once_capacity: usize = 64;
pub const init_once_word_size: usize = 4;
pub const condition_variable_size: usize = 4;
pub const srw_lock_size: usize = 4;
pub const condition_variable_shared_flag: u32 = 1;
pub const error_invalid_parameter: u32 = 87;
pub const error_noaccess: u32 = 998;
pub const error_timeout: u32 = 1460;

pub const InitOnceRecord = struct {
    active: bool = false,
    address: u32 = 0,
    running: bool = false,
    complete: bool = false,
    context: u32 = 0,
};

pub const InitOnceTable = struct {
    records: [init_once_capacity]InitOnceRecord = [_]InitOnceRecord{.{}} ** init_once_capacity,

    pub fn getOrCreate(self: *InitOnceTable, address: u32) ?*InitOnceRecord {
        for (&self.records) |*record| {
            if (record.active and record.address == address) return record;
        }
        for (&self.records) |*record| {
            if (record.active) continue;
            record.* = .{ .active = true, .address = address };
            return record;
        }
        return null;
    }
};

pub fn initializeConditionVariable(storage: []u8) bool {
    if (storage.len < condition_variable_size) return false;
    @memset(storage[0..condition_variable_size], 0);
    return true;
}

pub fn initializeSrwLock(storage: []u8) bool {
    if (storage.len < srw_lock_size) return false;
    @memset(storage[0..srw_lock_size], 0);
    return true;
}
