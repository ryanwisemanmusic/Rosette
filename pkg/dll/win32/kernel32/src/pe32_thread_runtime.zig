//! Guest-only Kernel32 thread handles for the PE32 execution bridge.
//!
//! The bridge executes bounded thread start routines cooperatively. Handles
//! are synthetic guest values and never refer to host threads or host handles.

pub const capacity: usize = 32;
pub const still_active: u32 = 259;

pub const Record = struct {
    active: bool = false,
    handle: u32 = 0,
    thread_id: u32 = 0,
    completed: bool = false,
    exit_code: u32 = still_active,
};

pub const Table = struct {
    records: [capacity]Record = [_]Record{.{}} ** capacity,
    next_handle: u32 = 0xF520_0001,
    next_thread_id: u32 = 2,

    pub fn create(self: *Table) ?*Record {
        const slot = for (&self.records) |*record| {
            if (!record.active) break record;
        } else return null;

        const handle = self.next_handle;
        self.next_handle +%= 1;
        if (self.next_handle < 0xF520_0001) self.next_handle = 0xF520_0001;

        var thread_id = self.next_thread_id;
        self.next_thread_id +%= 1;
        if (self.next_thread_id == 0) self.next_thread_id = 2;
        if (thread_id == 0 or thread_id == 1) {
            thread_id = self.next_thread_id;
            self.next_thread_id +%= 1;
            if (self.next_thread_id == 0) self.next_thread_id = 2;
        }

        slot.* = .{
            .active = true,
            .handle = handle,
            .thread_id = thread_id,
            .completed = false,
            .exit_code = still_active,
        };
        return slot;
    }

    pub fn find(self: *Table, handle: u32) ?*Record {
        for (&self.records) |*record| {
            if (record.active and record.handle == handle) return record;
        }
        return null;
    }

    pub fn findConst(self: *const Table, handle: u32) ?*const Record {
        for (&self.records) |*record| {
            if (record.active and record.handle == handle) return record;
        }
        return null;
    }
};
