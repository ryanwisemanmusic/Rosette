//! Bounded runtime evidence for one-off i386 Mach-O bring-up sessions.
//!
//! The recorder is inert unless explicitly enabled. It stores the last guest
//! instruction states in a fixed ring and a bounded set of import call sites;
//! it never allocates on the translated instruction path.

const std = @import("std");

pub const history_capacity = 96;
pub const import_capacity = 128;
pub const import_name_capacity = 80;
pub const progress_interval: u64 = 1_000_000;

pub const Registers = struct {
    eax: u32,
    ebx: u32,
    ecx: u32,
    edx: u32,
    esi: u32,
    edi: u32,
    ebp: u32,
    esp: u32,
    eflags: u32,
    exception: u32,
};

pub const InstructionSample = struct {
    step: u64 = 0,
    eip: u32 = 0,
    regs: Registers = .{
        .eax = 0,
        .ebx = 0,
        .ecx = 0,
        .edx = 0,
        .esi = 0,
        .edi = 0,
        .ebp = 0,
        .esp = 0,
        .eflags = 0,
        .exception = 0,
    },
};

pub const ImportSample = struct {
    name: [import_name_capacity]u8 = [_]u8{0} ** import_name_capacity,
    name_len: u8 = 0,
    calls: u64 = 0,
    unsupported_calls: u64 = 0,
    first_callsite: u32 = 0,
    last_callsite: u32 = 0,
    last_thunk_eip: u32 = 0,
    last_esp: u32 = 0,
    last_arg0: u32 = 0,
    last_arg1: u32 = 0,
};

pub const Trace = struct {
    enabled: bool = false,
    history: [history_capacity]InstructionSample = undefined,
    history_next: usize = 0,
    history_count: usize = 0,
    imports: [import_capacity]ImportSample = [_]ImportSample{.{}} ** import_capacity,
    unique_imports: usize = 0,
    total_import_calls: u64 = 0,
    total_unsupported_import_calls: u64 = 0,
    dropped_import_names: u64 = 0,

    pub fn recordInstruction(self: *Trace, step: u64, eip: u32, regs: Registers) void {
        if (!self.enabled) return;
        self.history[self.history_next] = .{ .step = step, .eip = eip, .regs = regs };
        self.history_next = (self.history_next + 1) % self.history.len;
        self.history_count = @min(self.history_count + 1, self.history.len);
    }

    pub fn sampleAt(self: *const Trace, chronological_index: usize) ?InstructionSample {
        if (chronological_index >= self.history_count) return null;
        const oldest = (self.history_next + self.history.len - self.history_count) % self.history.len;
        return self.history[(oldest + chronological_index) % self.history.len];
    }

    pub fn recordImport(
        self: *Trace,
        name: []const u8,
        callsite: u32,
        thunk_eip: u32,
        esp: u32,
        arg0: u32,
        arg1: u32,
    ) void {
        if (!self.enabled) return;
        self.total_import_calls +|= 1;
        const bounded_len = @min(name.len, import_name_capacity);
        for (self.imports[0..self.unique_imports]) |*item| {
            if (@as(usize, item.name_len) != bounded_len) continue;
            if (!std.mem.eql(u8, item.name[0..bounded_len], name[0..bounded_len])) continue;
            item.calls +|= 1;
            item.last_callsite = callsite;
            item.last_thunk_eip = thunk_eip;
            item.last_esp = esp;
            item.last_arg0 = arg0;
            item.last_arg1 = arg1;
            return;
        }
        if (self.unique_imports == self.imports.len) {
            self.dropped_import_names +|= 1;
            return;
        }
        var item = &self.imports[self.unique_imports];
        @memcpy(item.name[0..bounded_len], name[0..bounded_len]);
        item.name_len = @intCast(bounded_len);
        item.calls = 1;
        item.first_callsite = callsite;
        item.last_callsite = callsite;
        item.last_thunk_eip = thunk_eip;
        item.last_esp = esp;
        item.last_arg0 = arg0;
        item.last_arg1 = arg1;
        self.unique_imports += 1;
    }

    pub fn recordUnsupportedImport(self: *Trace, name: []const u8) void {
        if (!self.enabled) return;
        self.total_unsupported_import_calls +|= 1;
        const bounded_len = @min(name.len, import_name_capacity);
        for (self.imports[0..self.unique_imports]) |*item| {
            if (@as(usize, item.name_len) == bounded_len and std.mem.eql(u8, item.name[0..bounded_len], name[0..bounded_len])) {
                item.unsupported_calls +|= 1;
                return;
            }
        }
    }

    pub fn logProgress(self: *const Trace, step: u64, eip: u32, regs: Registers, module: []const u8) void {
        if (!self.enabled or step == 0 or step % progress_interval != 0) return;
        std.debug.print(
            "MACHO_I386_DEBUG_PROGRESS step={d} eip=0x{X:0>8} module={s} eax=0x{X:0>8} ebx=0x{X:0>8} ecx=0x{X:0>8} edx=0x{X:0>8} esi=0x{X:0>8} edi=0x{X:0>8} ebp=0x{X:0>8} esp=0x{X:0>8} eflags=0x{X:0>8} exception=0x{X:0>8} imports={d} unsupported_imports={d}\n",
            .{ step, eip, module, regs.eax, regs.ebx, regs.ecx, regs.edx, regs.esi, regs.edi, regs.ebp, regs.esp, regs.eflags, regs.exception, self.total_import_calls, self.total_unsupported_import_calls },
        );
        if (step % (progress_interval * 10) == 0) self.logImportSummary();
    }

    pub fn logImportSummary(self: *const Trace) void {
        if (!self.enabled) return;
        std.debug.print(
            "MACHO_I386_DEBUG_IMPORTS total={d} unsupported={d} distinct={d} overflow_names={d}\n",
            .{ self.total_import_calls, self.total_unsupported_import_calls, self.unique_imports, self.dropped_import_names },
        );
        var emitted: [import_capacity]bool = [_]bool{false} ** import_capacity;
        const output_count = @min(self.unique_imports, 48);
        for (0..output_count) |_| {
            var best: ?usize = null;
            for (0..self.unique_imports) |index| {
                if (emitted[index]) continue;
                if (best == null or self.imports[index].calls > self.imports[best.?].calls) best = index;
            }
            const index = best orelse break;
            emitted[index] = true;
            const item = self.imports[index];
            std.debug.print(
                "MACHO_I386_DEBUG_IMPORT name={s} calls={d} unsupported={d} first_callsite=0x{X:0>8} last_callsite=0x{X:0>8} thunk_eip=0x{X:0>8} esp=0x{X:0>8} args=0x{X:0>8},0x{X:0>8}\n",
                .{ item.name[0..item.name_len], item.calls, item.unsupported_calls, item.first_callsite, item.last_callsite, item.last_thunk_eip, item.last_esp, item.last_arg0, item.last_arg1 },
            );
        }
    }
};
