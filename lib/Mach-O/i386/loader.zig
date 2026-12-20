//! Bounded parser for 32-bit Intel Mach-O images used by legacy macOS apps.
//! This module reads image layout and dyld metadata only; mapping and binding
//! are owned by the i386 execution runtime.

const std = @import("std");

pub const cpu_type_i386: u32 = 7;
pub const mh_magic: u32 = 0xFEEDFACE;
pub const mh_cigam: u32 = 0xCEFAEDFE;
pub const mh_execute: u32 = 2;
pub const mh_dylib: u32 = 6;
pub const mh_bundle: u32 = 8;
pub const lc_segment: u32 = 0x1;
pub const lc_symtab: u32 = 0x2;
pub const lc_unixthread: u32 = 0x5;
pub const lc_load_dylib: u32 = 0xC;
pub const lc_load_dylinker: u32 = 0xE;
pub const lc_load_weak_dylib: u32 = 0x80000018;
pub const lc_reexport_dylib: u32 = 0x8000001F;
pub const lc_lazy_load_dylib: u32 = 0x20;
pub const lc_load_upward_dylib: u32 = 0x80000023;
pub const lc_dysymtab: u32 = 0xB;
pub const lc_dyld_info: u32 = 0x22;
pub const lc_dyld_info_only: u32 = 0x80000022;
pub const lc_id_dylib: u32 = 0xD;
pub const lc_uuid: u32 = 0x1B;
pub const lc_version_min_macosx: u32 = 0x24;
pub const lc_function_starts: u32 = 0x26;
pub const lc_dyld_environment: u32 = 0x27;
pub const lc_data_in_code: u32 = 0x29;
pub const lc_code_signature: u32 = 0x1D;
pub const lc_segment_split_info: u32 = 0x1E;
pub const lc_rpath: u32 = 0x8000001C;
pub const lc_source_version: u32 = 0x2A;
pub const lc_build_version: u32 = 0x32;
pub const lc_main: u32 = 0x80000028;
pub const n_stab: u8 = 0xE0;
pub const n_type: u8 = 0x0E;
pub const n_ext: u8 = 0x01;
/// Mach-O `N_PEXT`: the symbol is externally referenced only within the
/// defining image and must not satisfy imports from another dylib.
pub const n_pext: u8 = 0x10;
pub const n_undef: u8 = 0x00;
pub const indirect_symbol_local: u32 = 0x80000000;
pub const indirect_symbol_abs: u32 = 0x40000000;
pub const section_type_mask: u32 = 0xFF;
pub const s_non_lazy_symbol_pointers: u32 = 0x6;
pub const s_lazy_symbol_pointers: u32 = 0x7;
pub const s_symbol_stubs: u32 = 0x8;
pub const s_mod_init_func: u32 = 0x9;
const fat_magic: u32 = 0xCAFEBABE;
const fat_magic_64: u32 = 0xCAFEBABF;

const i386_thread_state_flavor: u32 = 1;
const i386_thread_state_words: u32 = 16;
const i386_thread_state_eip_word: usize = 10;
const max_load_commands: u32 = 65_536;
const max_symbols: u32 = 2_000_000;
const max_indirect_symbols: u32 = 4_000_000;
const max_relocations: u32 = 4_000_000;
const max_function_starts: usize = 4_000_000;

pub const Segment = struct {
    name: []u8,
    vmaddr: u32,
    vmsize: u32,
    fileoff: u32,
    filesize: u32,
    maxprot: u32,
    initprot: u32,
};

pub const Section = struct {
    name: []u8,
    segment_name: []u8,
    addr: u32,
    size: u32,
    offset: u32,
    flags: u32,
    indirect_index: u32,
    reserved2: u32,
};

pub const Symbol = struct {
    name: []u8,
    kind: u8,
    section: u8,
    description: u16,
    value: u32,

    pub fn isUndefinedExternal(self: Symbol) bool {
        return self.kind & n_stab == 0 and self.kind & n_type == n_undef and self.kind & n_ext != 0;
    }
};

pub const Dylib = struct {
    name: []u8,
    weak: bool,
};

pub const UnhandledLoadCommand = struct {
    command: u32,
    size: u32,
};

pub const DataInCode = struct {
    file_offset: u32,
    length: u16,
    kind: u16,
};

const LinkeditRange = struct { offset: u32, size: u32 };

pub const LinkeditData = struct { offset: u32, size: u32 };

/// Classic `LC_DYSYMTAB` relocation tables. `count` is a record count;
/// each i386 `relocation_info` record occupies eight bytes.
pub const RelocationTable = struct {
    offset: u32 = 0,
    count: u32 = 0,
};

pub const DyldInfo = struct {
    rebase_offset: u32 = 0,
    rebase_size: u32 = 0,
    bind_offset: u32 = 0,
    bind_size: u32 = 0,
    weak_bind_offset: u32 = 0,
    weak_bind_size: u32 = 0,
    lazy_bind_offset: u32 = 0,
    lazy_bind_size: u32 = 0,
    export_offset: u32 = 0,
    export_size: u32 = 0,
};

pub const Image = struct {
    allocator: std.mem.Allocator,
    source: []const u8,
    file_type: u32,
    flags: u32,
    entry_point: u32,
    segments: []Segment,
    sections: []Section,
    symbols: []Symbol,
    dylibs: []Dylib,
    rpaths: [][]u8,
    dylinker_path: ?[]u8,
    dyld_environment: [][]u8,
    code_signature: ?LinkeditData,
    segment_split_info: ?LinkeditData,
    source_version: ?u64,
    unhandled_load_commands: []UnhandledLoadCommand,
    indirect_symbols: []u32,
    local_relocations: RelocationTable = .{},
    external_relocations: RelocationTable = .{},
    function_starts: []u32,
    data_in_code: []DataInCode,
    dylib_id: ?[]u8,
    uuid: ?[16]u8,
    min_os_version: ?u32,
    sdk_version: ?u32,
    build_platform: ?u32,
    dyld: DyldInfo,

    pub fn deinit(self: *Image) void {
        for (self.segments) |segment| self.allocator.free(segment.name);
        for (self.sections) |section| {
            self.allocator.free(section.name);
            self.allocator.free(section.segment_name);
        }
        for (self.symbols) |symbol| self.allocator.free(symbol.name);
        for (self.dylibs) |dylib| self.allocator.free(dylib.name);
        for (self.rpaths) |path| self.allocator.free(path);
        for (self.dyld_environment) |entry| self.allocator.free(entry);
        if (self.dylinker_path) |path| self.allocator.free(path);
        self.allocator.free(self.unhandled_load_commands);
        self.allocator.free(self.segments);
        self.allocator.free(self.sections);
        self.allocator.free(self.symbols);
        self.allocator.free(self.dylibs);
        self.allocator.free(self.rpaths);
        self.allocator.free(self.dyld_environment);
        self.allocator.free(self.indirect_symbols);
        self.allocator.free(self.function_starts);
        self.allocator.free(self.data_in_code);
        if (self.dylib_id) |name| self.allocator.free(name);
    }

    pub fn symbolForIndirect(self: Image, indirect_index: u32) ?Symbol {
        if (indirect_index >= self.indirect_symbols.len) return null;
        const symbol_index = self.indirect_symbols[indirect_index];
        if (symbol_index & (indirect_symbol_local | indirect_symbol_abs) != 0) return null;
        if (symbol_index >= self.symbols.len) return null;
        return self.symbols[symbol_index];
    }

    pub fn fileRange(self: Image, offset: u32, length: u32) ?[]const u8 {
        const start: usize = offset;
        const size: usize = length;
        if (start > self.source.len or size > self.source.len - start) return null;
        return self.source[start .. start + size];
    }
};

/// Select the i386 image from a thin or universal Mach-O file. Universal
/// archives are inspected as containers only; the returned bytes are a view
/// into the caller-owned input and are never executed as a container.
pub fn selectI386Slice(data: []const u8) ?[]const u8 {
    if (data.len < 8) return null;

    const thin_magic = read32(data, 0, .little);
    if ((thin_magic == mh_magic or thin_magic == mh_cigam) and
        read32(data, 4, if (thin_magic == mh_magic) .little else .big) == cpu_type_i386)
    {
        return data;
    }

    const big_magic = read32(data, 0, .big);
    const little_magic = read32(data, 0, .little);
    const endian: std.builtin.Endian = if (big_magic == fat_magic or big_magic == fat_magic_64)
        .big
    else if (little_magic == fat_magic or little_magic == fat_magic_64)
        .little
    else
        return null;
    const is_64 = (if (endian == .big) big_magic else little_magic) == fat_magic_64;
    const count: usize = read32(data, 4, endian);
    const entry_size: usize = if (is_64) 32 else 20;
    const table_bytes = std.math.mul(usize, count, entry_size) catch return null;
    if (table_bytes > data.len - 8) return null;

    for (0..count) |index| {
        const entry = 8 + index * entry_size;
        if (read32(data, entry, endian) != cpu_type_i386) continue;
        const slice_offset: u64 = if (is_64)
            std.mem.readInt(u64, data[entry + 8 ..][0..8], endian)
        else
            read32(data, entry + 8, endian);
        const slice_size: u64 = if (is_64)
            std.mem.readInt(u64, data[entry + 16 ..][0..8], endian)
        else
            read32(data, entry + 12, endian);
        if (slice_offset > std.math.maxInt(usize) or slice_size > std.math.maxInt(usize)) return null;
        const start: usize = @intCast(slice_offset);
        const size: usize = @intCast(slice_size);
        if (start > data.len or size > data.len - start) return null;
        const slice = data[start..][0..size];
        if (slice.len < 8) return null;
        const slice_magic = read32(slice, 0, .little);
        if ((slice_magic != mh_magic and slice_magic != mh_cigam) or
            read32(slice, 4, if (slice_magic == mh_magic) .little else .big) != cpu_type_i386)
        {
            return null;
        }
        return slice;
    }
    return null;
}

const SegmentBuilder = struct {
    items: std.ArrayList(Segment) = .empty,
    fn deinit(self: *SegmentBuilder, allocator: std.mem.Allocator) void {
        for (self.items.items) |segment| allocator.free(segment.name);
        self.items.deinit(allocator);
    }
};

const SectionBuilder = struct {
    items: std.ArrayList(Section) = .empty,
    fn deinit(self: *SectionBuilder, allocator: std.mem.Allocator) void {
        for (self.items.items) |section| {
            allocator.free(section.name);
            allocator.free(section.segment_name);
        }
        self.items.deinit(allocator);
    }
};

const DylibBuilder = struct {
    items: std.ArrayList(Dylib) = .empty,
    fn deinit(self: *DylibBuilder, allocator: std.mem.Allocator) void {
        for (self.items.items) |dylib| allocator.free(dylib.name);
        self.items.deinit(allocator);
    }
};

const UnhandledCommandBuilder = struct {
    items: std.ArrayList(UnhandledLoadCommand) = .empty,
};

pub fn parse(allocator: std.mem.Allocator, data: []const u8) !Image {
    if (data.len < 28) return error.TruncatedMachO;
    const magic = read32(data, 0, .little);
    if (magic != mh_magic and magic != mh_cigam) return error.NotI386MachO;
    const endian: std.builtin.Endian = if (magic == mh_magic) .little else .big;
    const cpu = read32(data, 4, endian);
    if (cpu != cpu_type_i386) return error.NotI386MachO;
    const file_type = read32(data, 12, endian);
    if (file_type != mh_execute and file_type != mh_dylib and file_type != mh_bundle) return error.UnsupportedFileType;
    const command_count = read32(data, 16, endian);
    const command_size = read32(data, 20, endian);
    const flags = read32(data, 24, endian);
    if (command_count > max_load_commands) return error.TooManyLoadCommands;
    const commands_start: usize = 28;
    const commands_end = std.math.add(usize, commands_start, command_size) catch return error.TruncatedMachO;
    if (commands_end > data.len) return error.TruncatedMachO;

    var segments = SegmentBuilder{};
    defer segments.deinit(allocator);
    var sections = SectionBuilder{};
    defer sections.deinit(allocator);
    var dylibs = DylibBuilder{};
    defer dylibs.deinit(allocator);
    var rpaths: std.ArrayList([]u8) = .empty;
    errdefer {
        for (rpaths.items) |path| allocator.free(path);
        rpaths.deinit(allocator);
    }
    var dyld_environment: std.ArrayList([]u8) = .empty;
    errdefer {
        for (dyld_environment.items) |entry| allocator.free(entry);
        dyld_environment.deinit(allocator);
    }
    var unhandled_commands = UnhandledCommandBuilder{};
    defer unhandled_commands.items.deinit(allocator);
    var symtab_offset: u32 = 0;
    var symbol_count: u32 = 0;
    var string_offset: u32 = 0;
    var string_size: u32 = 0;
    var indirect_offset: u32 = 0;
    var indirect_count: u32 = 0;
    var local_relocations = RelocationTable{};
    var external_relocations = RelocationTable{};
    var dyld = DyldInfo{};
    var entry_point: u32 = 0;
    var entry_file_offset: ?u64 = null;
    var function_starts_range: ?LinkeditRange = null;
    var data_in_code_range: ?LinkeditRange = null;
    var code_signature_range: ?LinkeditRange = null;
    var segment_split_info_range: ?LinkeditRange = null;
    var dylib_id: ?[]u8 = null;
    errdefer if (dylib_id) |name| allocator.free(name);
    var uuid: ?[16]u8 = null;
    var min_os_version: ?u32 = null;
    var sdk_version: ?u32 = null;
    var build_platform: ?u32 = null;
    var dylinker_path: ?[]u8 = null;
    errdefer if (dylinker_path) |path| allocator.free(path);
    var source_version: ?u64 = null;
    var pos = commands_start;

    for (0..command_count) |_| {
        if (pos > commands_end or commands_end - pos < 8) return error.TruncatedLoadCommands;
        const cmd = read32(data, pos, endian);
        const cmdsize = read32(data, pos + 4, endian);
        if (cmdsize < 8 or cmdsize > commands_end - pos) return error.MalformedLoadCommand;
        const command_end = pos + cmdsize;

        switch (cmd) {
            lc_segment => {
                if (cmdsize < 56) return error.MalformedLoadCommand;
                const segment_name = fixedName(data[pos + 8 ..][0..16]);
                const vmaddr = read32(data, pos + 24, endian);
                const vmsize = read32(data, pos + 28, endian);
                const fileoff = read32(data, pos + 32, endian);
                const filesize = read32(data, pos + 36, endian);
                const maxprot = read32(data, pos + 40, endian);
                const initprot = read32(data, pos + 44, endian);
                const section_count = read32(data, pos + 48, endian);
                const section_bytes = std.math.mul(u32, section_count, 68) catch return error.MalformedLoadCommand;
                if (section_bytes > cmdsize - 56) return error.MalformedLoadCommand;
                try segments.items.append(allocator, .{
                    .name = try allocator.dupe(u8, segment_name),
                    .vmaddr = vmaddr,
                    .vmsize = vmsize,
                    .fileoff = fileoff,
                    .filesize = filesize,
                    .maxprot = maxprot,
                    .initprot = initprot,
                });
                var section_pos = pos + 56;
                for (0..section_count) |_| {
                    const section_name = fixedName(data[section_pos..][0..16]);
                    const owning_segment = fixedName(data[section_pos + 16 ..][0..16]);
                    try sections.items.append(allocator, .{
                        .name = try allocator.dupe(u8, section_name),
                        .segment_name = try allocator.dupe(u8, owning_segment),
                        .addr = read32(data, section_pos + 32, endian),
                        .size = read32(data, section_pos + 36, endian),
                        .offset = read32(data, section_pos + 40, endian),
                        .flags = read32(data, section_pos + 56, endian),
                        .indirect_index = read32(data, section_pos + 60, endian),
                        .reserved2 = read32(data, section_pos + 64, endian),
                    });
                    section_pos += 68;
                }
            },
            lc_symtab => {
                if (cmdsize < 24) return error.MalformedLoadCommand;
                symtab_offset = read32(data, pos + 8, endian);
                symbol_count = read32(data, pos + 12, endian);
                string_offset = read32(data, pos + 16, endian);
                string_size = read32(data, pos + 20, endian);
            },
            lc_dysymtab => {
                if (cmdsize < 80) return error.MalformedLoadCommand;
                indirect_offset = read32(data, pos + 56, endian);
                indirect_count = read32(data, pos + 60, endian);
                external_relocations = .{
                    .offset = read32(data, pos + 64, endian),
                    .count = read32(data, pos + 68, endian),
                };
                local_relocations = .{
                    .offset = read32(data, pos + 72, endian),
                    .count = read32(data, pos + 76, endian),
                };
            },
            lc_dyld_info, lc_dyld_info_only => {
                if (cmdsize < 48) return error.MalformedLoadCommand;
                dyld = .{
                    .rebase_offset = read32(data, pos + 8, endian),
                    .rebase_size = read32(data, pos + 12, endian),
                    .bind_offset = read32(data, pos + 16, endian),
                    .bind_size = read32(data, pos + 20, endian),
                    .weak_bind_offset = read32(data, pos + 24, endian),
                    .weak_bind_size = read32(data, pos + 28, endian),
                    .lazy_bind_offset = read32(data, pos + 32, endian),
                    .lazy_bind_size = read32(data, pos + 36, endian),
                    .export_offset = read32(data, pos + 40, endian),
                    .export_size = read32(data, pos + 44, endian),
                };
            },
            lc_load_dylib, lc_load_weak_dylib, lc_reexport_dylib, lc_lazy_load_dylib, lc_load_upward_dylib => {
                if (cmdsize < 24) return error.MalformedLoadCommand;
                const name_offset: usize = read32(data, pos + 8, endian);
                if (name_offset < 24 or name_offset >= cmdsize) return error.MalformedLoadCommand;
                const name_start = pos + name_offset;
                const name_bytes = data[name_start..command_end];
                const name_len = std.mem.indexOfScalar(u8, name_bytes, 0) orelse name_bytes.len;
                try dylibs.items.append(allocator, .{
                    .name = try allocator.dupe(u8, name_bytes[0..name_len]),
                    .weak = cmd == lc_load_weak_dylib,
                });
            },
            lc_unixthread => {
                if (cmdsize >= 80 and read32(data, pos + 8, endian) == i386_thread_state_flavor and
                    read32(data, pos + 12, endian) >= i386_thread_state_words)
                {
                    entry_point = read32(data, pos + 16 + i386_thread_state_eip_word * 4, endian);
                }
            },
            lc_main => {
                if (cmdsize < 24) return error.MalformedLoadCommand;
                entry_file_offset = read64(data, pos + 8, endian);
            },
            lc_id_dylib => {
                if (cmdsize < 24 or dylib_id != null) return error.MalformedLoadCommand;
                const name_offset: usize = read32(data, pos + 8, endian);
                if (name_offset < 24 or name_offset >= cmdsize) return error.MalformedLoadCommand;
                const name_bytes = data[pos + name_offset .. command_end];
                const name_len = std.mem.indexOfScalar(u8, name_bytes, 0) orelse name_bytes.len;
                dylib_id = try allocator.dupe(u8, name_bytes[0..name_len]);
            },
            lc_load_dylinker => {
                if (cmdsize < 12 or dylinker_path != null) return error.MalformedLoadCommand;
                dylinker_path = try loadCommandString(allocator, data, pos, cmdsize, endian, 12);
            },
            lc_rpath => {
                try rpaths.append(allocator, try loadCommandString(allocator, data, pos, cmdsize, endian, 12));
            },
            lc_dyld_environment => {
                try dyld_environment.append(allocator, try loadCommandString(allocator, data, pos, cmdsize, endian, 12));
            },
            lc_source_version => {
                if (cmdsize < 16) return error.MalformedLoadCommand;
                source_version = read64(data, pos + 8, endian);
            },
            lc_code_signature => {
                if (cmdsize < 16 or code_signature_range != null) return error.MalformedLoadCommand;
                code_signature_range = .{ .offset = read32(data, pos + 8, endian), .size = read32(data, pos + 12, endian) };
            },
            lc_segment_split_info => {
                if (cmdsize < 16 or segment_split_info_range != null) return error.MalformedLoadCommand;
                segment_split_info_range = .{ .offset = read32(data, pos + 8, endian), .size = read32(data, pos + 12, endian) };
                // The range is cataloged and bounds-checked below, but Rosette's
                // loader does not apply dyld's split-segment relocations yet.
                try unhandled_commands.items.append(allocator, .{ .command = cmd, .size = cmdsize });
            },
            lc_uuid => {
                if (cmdsize < 24) return error.MalformedLoadCommand;
                var id: [16]u8 = undefined;
                @memcpy(&id, data[pos + 8 ..][0..16]);
                uuid = id;
            },
            lc_version_min_macosx => {
                if (cmdsize < 16) return error.MalformedLoadCommand;
                min_os_version = read32(data, pos + 8, endian);
                sdk_version = read32(data, pos + 12, endian);
            },
            lc_build_version => {
                if (cmdsize < 24) return error.MalformedLoadCommand;
                build_platform = read32(data, pos + 8, endian);
                min_os_version = read32(data, pos + 12, endian);
                sdk_version = read32(data, pos + 16, endian);
            },
            lc_function_starts => {
                if (cmdsize < 16 or function_starts_range != null) return error.MalformedLoadCommand;
                function_starts_range = .{ .offset = read32(data, pos + 8, endian), .size = read32(data, pos + 12, endian) };
            },
            lc_data_in_code => {
                if (cmdsize < 16 or data_in_code_range != null) return error.MalformedLoadCommand;
                data_in_code_range = .{ .offset = read32(data, pos + 8, endian), .size = read32(data, pos + 12, endian) };
            },
            else => try unhandled_commands.items.append(allocator, .{ .command = cmd, .size = cmdsize }),
        }
        pos += cmdsize;
    }

    if (entry_file_offset) |file_offset| {
        if (file_offset > std.math.maxInt(u32)) return error.EntryPointOutOfRange;
        var mapped = false;
        for (segments.items.items) |segment| {
            if (file_offset >= segment.fileoff and file_offset - segment.fileoff < segment.filesize) {
                const address = std.math.add(u64, segment.vmaddr, file_offset - segment.fileoff) catch return error.EntryPointOutOfRange;
                if (address > std.math.maxInt(u32)) return error.EntryPointOutOfRange;
                entry_point = @intCast(address);
                mapped = true;
                break;
            }
        }
        if (!mapped) return error.EntryPointNotMapped;
    }
    if (file_type == mh_execute and entry_point == 0) return error.MissingEntryPoint;
    if (symbol_count > max_symbols or indirect_count > max_indirect_symbols) return error.MetadataLimitExceeded;
    const strings = checkedRange(data, string_offset, string_size) orelse return error.TruncatedStringTable;
    const symbol_bytes = std.math.mul(u32, symbol_count, 12) catch return error.MalformedSymbolTable;
    const raw_symbols = checkedRange(data, symtab_offset, symbol_bytes) orelse return error.TruncatedSymbolTable;
    const raw_indirect = checkedRange(data, indirect_offset, std.math.mul(u32, indirect_count, 4) catch return error.MalformedIndirectSymbolTable) orelse return error.TruncatedIndirectSymbolTable;
    if (local_relocations.count > max_relocations or external_relocations.count > max_relocations) return error.MetadataLimitExceeded;
    for ([_]RelocationTable{ local_relocations, external_relocations }) |table| {
        const table_bytes = std.math.mul(u32, table.count, 8) catch return error.MalformedRelocationTable;
        if (table.count != 0 and checkedRange(data, table.offset, table_bytes) == null) return error.TruncatedRelocationTable;
    }
    const code_signature: ?LinkeditData = if (code_signature_range) |range| blk: {
        _ = checkedRange(data, range.offset, range.size) orelse return error.TruncatedCodeSignature;
        break :blk .{ .offset = range.offset, .size = range.size };
    } else null;
    const segment_split_info: ?LinkeditData = if (segment_split_info_range) |range| blk: {
        _ = checkedRange(data, range.offset, range.size) orelse return error.TruncatedSegmentSplitInfo;
        break :blk .{ .offset = range.offset, .size = range.size };
    } else null;

    var symbols: std.ArrayList(Symbol) = .empty;
    errdefer {
        for (symbols.items) |symbol| allocator.free(symbol.name);
        symbols.deinit(allocator);
    }
    for (0..symbol_count) |index| {
        const base = index * 12;
        const string_index = read32(raw_symbols, base, endian);
        const kind = raw_symbols[base + 4];
        const section = raw_symbols[base + 5];
        const description = read16(raw_symbols, base + 6, endian);
        const value = read32(raw_symbols, base + 8, endian);
        if (string_index >= strings.len) return error.MalformedSymbolName;
        const symbol_tail = strings[string_index..];
        const symbol_len = std.mem.indexOfScalar(u8, symbol_tail, 0) orelse return error.MalformedSymbolName;
        try symbols.append(allocator, .{
            .name = try allocator.dupe(u8, symbol_tail[0..symbol_len]),
            .kind = kind,
            .section = section,
            .description = description,
            .value = value,
        });
    }

    var indirect_symbols: std.ArrayList(u32) = .empty;
    errdefer indirect_symbols.deinit(allocator);
    for (0..indirect_count) |index| {
        try indirect_symbols.append(allocator, read32(raw_indirect, index * 4, endian));
    }

    var function_starts: std.ArrayList(u32) = .empty;
    errdefer function_starts.deinit(allocator);
    if (function_starts_range) |range| {
        const encoded = checkedRange(data, range.offset, range.size) orelse return error.TruncatedFunctionStarts;
        var text_base: ?u32 = null;
        for (segments.items.items) |segment| {
            if (std.mem.eql(u8, segment.name, "__TEXT")) {
                text_base = segment.vmaddr;
                break;
            }
        }
        if (encoded.len != 0 and text_base == null) return error.FunctionStartsWithoutTextSegment;
        var cursor: usize = 0;
        var cumulative: u64 = 0;
        while (cursor < encoded.len) {
            const delta = try readUleb128(encoded, &cursor);
            if (delta == 0) break;
            cumulative = std.math.add(u64, cumulative, delta) catch return error.FunctionStartsOverflow;
            const address = std.math.add(u64, text_base.?, cumulative) catch return error.FunctionStartsOverflow;
            if (address > std.math.maxInt(u32)) return error.FunctionStartsOverflow;
            if (function_starts.items.len >= max_function_starts) return error.TooManyFunctionStarts;
            try function_starts.append(allocator, @intCast(address));
        }
    }

    var data_in_code: std.ArrayList(DataInCode) = .empty;
    errdefer data_in_code.deinit(allocator);
    if (data_in_code_range) |range| {
        const encoded = checkedRange(data, range.offset, range.size) orelse return error.TruncatedDataInCode;
        if (encoded.len % 8 != 0) return error.MalformedDataInCode;
        for (0..encoded.len / 8) |index| {
            const offset = index * 8;
            const file_offset = read32(encoded, offset, endian);
            const length = read16(encoded, offset + 4, endian);
            const kind = read16(encoded, offset + 6, endian);
            if (length == 0) return error.MalformedDataInCode;
            try data_in_code.append(allocator, .{ .file_offset = file_offset, .length = length, .kind = kind });
        }
    }

    var owned_segments: ?[]Segment = null;
    errdefer if (owned_segments) |items| {
        for (items) |segment| allocator.free(segment.name);
        allocator.free(items);
    };
    owned_segments = try segments.items.toOwnedSlice(allocator);

    var owned_sections: ?[]Section = null;
    errdefer if (owned_sections) |items| {
        for (items) |section| {
            allocator.free(section.name);
            allocator.free(section.segment_name);
        }
        allocator.free(items);
    };
    owned_sections = try sections.items.toOwnedSlice(allocator);

    var owned_symbols: ?[]Symbol = null;
    errdefer if (owned_symbols) |items| {
        for (items) |symbol| allocator.free(symbol.name);
        allocator.free(items);
    };
    owned_symbols = try symbols.toOwnedSlice(allocator);

    var owned_dylibs: ?[]Dylib = null;
    errdefer if (owned_dylibs) |items| {
        for (items) |dylib| allocator.free(dylib.name);
        allocator.free(items);
    };
    owned_dylibs = try dylibs.items.toOwnedSlice(allocator);

    var owned_rpaths: ?[][]u8 = null;
    errdefer if (owned_rpaths) |items| {
        for (items) |path| allocator.free(path);
        allocator.free(items);
    };
    owned_rpaths = try rpaths.toOwnedSlice(allocator);

    var owned_dyld_environment: ?[][]u8 = null;
    errdefer if (owned_dyld_environment) |items| {
        for (items) |entry| allocator.free(entry);
        allocator.free(items);
    };
    owned_dyld_environment = try dyld_environment.toOwnedSlice(allocator);

    var owned_unhandled_commands: ?[]UnhandledLoadCommand = null;
    errdefer if (owned_unhandled_commands) |items| allocator.free(items);
    owned_unhandled_commands = try unhandled_commands.items.toOwnedSlice(allocator);

    var owned_indirect_symbols: ?[]u32 = null;
    errdefer if (owned_indirect_symbols) |items| allocator.free(items);
    owned_indirect_symbols = try indirect_symbols.toOwnedSlice(allocator);

    var owned_function_starts: ?[]u32 = null;
    errdefer if (owned_function_starts) |items| allocator.free(items);
    owned_function_starts = try function_starts.toOwnedSlice(allocator);

    var owned_data_in_code: ?[]DataInCode = null;
    errdefer if (owned_data_in_code) |items| allocator.free(items);
    owned_data_in_code = try data_in_code.toOwnedSlice(allocator);

    return .{
        .allocator = allocator,
        .source = data,
        .file_type = file_type,
        .flags = flags,
        .entry_point = entry_point,
        .segments = owned_segments.?,
        .sections = owned_sections.?,
        .symbols = owned_symbols.?,
        .dylibs = owned_dylibs.?,
        .rpaths = owned_rpaths.?,
        .dylinker_path = dylinker_path,
        .dyld_environment = owned_dyld_environment.?,
        .code_signature = code_signature,
        .segment_split_info = segment_split_info,
        .source_version = source_version,
        .unhandled_load_commands = owned_unhandled_commands.?,
        .indirect_symbols = owned_indirect_symbols.?,
        .local_relocations = local_relocations,
        .external_relocations = external_relocations,
        .function_starts = owned_function_starts.?,
        .data_in_code = owned_data_in_code.?,
        .dylib_id = dylib_id,
        .uuid = uuid,
        .min_os_version = min_os_version,
        .sdk_version = sdk_version,
        .build_platform = build_platform,
        .dyld = dyld,
    };
}

fn fixedName(bytes: []const u8) []const u8 {
    return bytes[0 .. std.mem.indexOfScalar(u8, bytes, 0) orelse bytes.len];
}

fn loadCommandString(
    allocator: std.mem.Allocator,
    data: []const u8,
    command_pos: usize,
    command_size: u32,
    endian: std.builtin.Endian,
    minimum_offset: u32,
) ![]u8 {
    if (command_size < minimum_offset) return error.MalformedLoadCommand;
    const name_offset: usize = read32(data, command_pos + 8, endian);
    if (name_offset < minimum_offset or name_offset >= command_size) return error.MalformedLoadCommand;
    const name_start = command_pos + name_offset;
    const name_end = command_pos + command_size;
    const name_bytes = data[name_start..name_end];
    const name_len = std.mem.indexOfScalar(u8, name_bytes, 0) orelse return error.MalformedLoadCommand;
    return allocator.dupe(u8, name_bytes[0..name_len]);
}

fn checkedRange(data: []const u8, offset: u32, size: u32) ?[]const u8 {
    const start: usize = offset;
    const length: usize = size;
    if (start > data.len or length > data.len - start) return null;
    return data[start .. start + length];
}

fn read16(data: []const u8, offset: usize, endian: std.builtin.Endian) u16 {
    return std.mem.readInt(u16, data[offset..][0..2], endian);
}

fn read32(data: []const u8, offset: usize, endian: std.builtin.Endian) u32 {
    return std.mem.readInt(u32, data[offset..][0..4], endian);
}

fn read64(data: []const u8, offset: usize, endian: std.builtin.Endian) u64 {
    return std.mem.readInt(u64, data[offset..][0..8], endian);
}

fn readUleb128(data: []const u8, cursor: *usize) !u32 {
    var value: u64 = 0;
    var shift: u6 = 0;
    while (cursor.* < data.len) {
        const byte = data[cursor.*];
        cursor.* += 1;
        const payload: u64 = byte & 0x7f;
        if (shift >= 32 or payload > (@as(u64, std.math.maxInt(u32)) >> shift)) return error.MalformedUleb128;
        value |= payload << shift;
        if (byte & 0x80 == 0) return @intCast(value);
        shift += 7;
    }
    return error.TruncatedUleb128;
}

test "function start ULEB128 deltas decode with bounds" {
    const encoded = [_]u8{ 0x80, 0x01, 0x7f, 0 };
    var cursor: usize = 0;
    try std.testing.expectEqual(@as(u32, 128), try readUleb128(&encoded, &cursor));
    try std.testing.expectEqual(@as(u32, 127), try readUleb128(&encoded, &cursor));
    try std.testing.expectEqual(@as(u32, 0), try readUleb128(&encoded, &cursor));
    var truncated_cursor: usize = 0;
    try std.testing.expectError(error.TruncatedUleb128, readUleb128(&.{0x80}, &truncated_cursor));
}

test "i386 loader reads entry point, segments, sections, and dylib metadata" {
    var bytes = [_]u8{0} ** 256;
    std.mem.writeInt(u32, bytes[0..4], mh_magic, .little);
    std.mem.writeInt(u32, bytes[4..8], cpu_type_i386, .little);
    std.mem.writeInt(u32, bytes[12..16], mh_execute, .little);
    std.mem.writeInt(u32, bytes[16..20], 3, .little);
    std.mem.writeInt(u32, bytes[20..24], 56 + 80 + 32, .little);

    var offset: usize = 28;
    std.mem.writeInt(u32, bytes[offset..][0..4], lc_segment, .little);
    std.mem.writeInt(u32, bytes[offset + 4 ..][0..4], 56, .little);
    @memcpy(bytes[offset + 8 ..][0..6], "__TEXT");
    std.mem.writeInt(u32, bytes[offset + 24 ..][0..4], 0x1000, .little);
    std.mem.writeInt(u32, bytes[offset + 28 ..][0..4], 0x1000, .little);
    std.mem.writeInt(u32, bytes[offset + 36 ..][0..4], 0x1000, .little);
    std.mem.writeInt(u32, bytes[offset + 40 ..][0..4], 5, .little);
    std.mem.writeInt(u32, bytes[offset + 44 ..][0..4], 5, .little);
    std.mem.writeInt(u32, bytes[offset + 48 ..][0..4], 0, .little);
    offset += 56;

    std.mem.writeInt(u32, bytes[offset..][0..4], lc_unixthread, .little);
    std.mem.writeInt(u32, bytes[offset + 4 ..][0..4], 80, .little);
    std.mem.writeInt(u32, bytes[offset + 8 ..][0..4], i386_thread_state_flavor, .little);
    std.mem.writeInt(u32, bytes[offset + 12 ..][0..4], i386_thread_state_words, .little);
    std.mem.writeInt(u32, bytes[offset + 56 ..][0..4], 0x1af0, .little);
    offset += 80;

    const dylib_name = "/usr/lib/libSystem.B.dylib";
    const dylib_command_size: u32 = 24 + @as(u32, @intCast(dylib_name.len + 1));
    std.mem.writeInt(u32, bytes[offset..][0..4], lc_load_dylib, .little);
    std.mem.writeInt(u32, bytes[offset + 4 ..][0..4], dylib_command_size, .little);
    std.mem.writeInt(u32, bytes[offset + 8 ..][0..4], 24, .little);
    @memcpy(bytes[offset + 24 ..][0..dylib_name.len], dylib_name);
    const actual_end = offset + dylib_command_size;
    std.mem.writeInt(u32, bytes[20..24], @intCast(actual_end - 28), .little);

    var image = try parse(std.testing.allocator, bytes[0..actual_end]);
    defer image.deinit();
    try std.testing.expectEqual(@as(u32, 0x1af0), image.entry_point);
    try std.testing.expectEqual(@as(usize, 1), image.segments.len);
    try std.testing.expectEqualStrings("__TEXT", image.segments[0].name);
    try std.testing.expectEqual(@as(u32, 5), image.segments[0].initprot);
    try std.testing.expectEqual(@as(usize, 1), image.dylibs.len);
    try std.testing.expectEqualStrings(dylib_name, image.dylibs[0].name);
}

test "i386 loader maps function starts and embedded data from linkedit metadata" {
    var bytes = [_]u8{0} ** 512;
    std.mem.writeInt(u32, bytes[0..4], mh_magic, .little);
    std.mem.writeInt(u32, bytes[4..8], cpu_type_i386, .little);
    std.mem.writeInt(u32, bytes[12..16], mh_execute, .little);
    std.mem.writeInt(u32, bytes[16..20], 7, .little);
    std.mem.writeInt(u32, bytes[20..24], 276, .little);

    var offset: usize = 28;
    std.mem.writeInt(u32, bytes[offset..][0..4], lc_segment, .little);
    std.mem.writeInt(u32, bytes[offset + 4 ..][0..4], 124, .little);
    @memcpy(bytes[offset + 8 ..][0..6], "__TEXT");
    std.mem.writeInt(u32, bytes[offset + 24 ..][0..4], 0x1000, .little);
    std.mem.writeInt(u32, bytes[offset + 28 ..][0..4], 0x1000, .little);
    std.mem.writeInt(u32, bytes[offset + 36 ..][0..4], @intCast(bytes.len), .little);
    std.mem.writeInt(u32, bytes[offset + 40 ..][0..4], 5, .little);
    std.mem.writeInt(u32, bytes[offset + 44 ..][0..4], 5, .little);
    std.mem.writeInt(u32, bytes[offset + 48 ..][0..4], 1, .little);
    @memcpy(bytes[offset + 56 ..][0..6], "__text");
    @memcpy(bytes[offset + 72 ..][0..6], "__TEXT");
    std.mem.writeInt(u32, bytes[offset + 88 ..][0..4], 0x1000, .little);
    std.mem.writeInt(u32, bytes[offset + 92 ..][0..4], 32, .little);
    std.mem.writeInt(u32, bytes[offset + 96 ..][0..4], 384, .little);
    std.mem.writeInt(u32, bytes[offset + 112 ..][0..4], 0x80000000, .little);
    offset += 124;

    std.mem.writeInt(u32, bytes[offset..][0..4], lc_main, .little);
    std.mem.writeInt(u32, bytes[offset + 4 ..][0..4], 24, .little);
    std.mem.writeInt(u64, bytes[offset + 8 ..][0..8], 384, .little);
    offset += 24;

    std.mem.writeInt(u32, bytes[offset..][0..4], lc_function_starts, .little);
    std.mem.writeInt(u32, bytes[offset + 4 ..][0..4], 16, .little);
    std.mem.writeInt(u32, bytes[offset + 8 ..][0..4], 304, .little);
    std.mem.writeInt(u32, bytes[offset + 12 ..][0..4], 3, .little);
    offset += 16;

    std.mem.writeInt(u32, bytes[offset..][0..4], lc_data_in_code, .little);
    std.mem.writeInt(u32, bytes[offset + 4 ..][0..4], 16, .little);
    std.mem.writeInt(u32, bytes[offset + 8 ..][0..4], 308, .little);
    std.mem.writeInt(u32, bytes[offset + 12 ..][0..4], 8, .little);
    offset += 16;

    std.mem.writeInt(u32, bytes[offset..][0..4], lc_uuid, .little);
    std.mem.writeInt(u32, bytes[offset + 4 ..][0..4], 24, .little);
    for (0..16) |index| bytes[offset + 8 + index] = @intCast(index);
    offset += 24;

    std.mem.writeInt(u32, bytes[offset..][0..4], lc_build_version, .little);
    std.mem.writeInt(u32, bytes[offset + 4 ..][0..4], 24, .little);
    std.mem.writeInt(u32, bytes[offset + 8 ..][0..4], 1, .little);
    std.mem.writeInt(u32, bytes[offset + 12 ..][0..4], 0x000A0D00, .little);
    std.mem.writeInt(u32, bytes[offset + 16 ..][0..4], 0x000E0200, .little);
    offset += 24;

    const dylib_id_name = "@rpath/libfixture.dylib";
    std.mem.writeInt(u32, bytes[offset..][0..4], lc_id_dylib, .little);
    std.mem.writeInt(u32, bytes[offset + 4 ..][0..4], 48, .little);
    std.mem.writeInt(u32, bytes[offset + 8 ..][0..4], 24, .little);
    @memcpy(bytes[offset + 24 ..][0..dylib_id_name.len], dylib_id_name);
    offset += 48;
    try std.testing.expectEqual(@as(usize, 304), offset);

    bytes[304..307].* = .{ 0x10, 0x10, 0 };
    std.mem.writeInt(u32, bytes[308..312], 392, .little);
    std.mem.writeInt(u16, bytes[312..314], 4, .little);
    std.mem.writeInt(u16, bytes[314..316], 1, .little);

    var image = try parse(std.testing.allocator, &bytes);
    defer image.deinit();
    try std.testing.expectEqual(@as(u32, 0x1180), image.entry_point);
    try std.testing.expectEqual(@as(usize, 2), image.function_starts.len);
    try std.testing.expectEqual(@as(u32, 0x1010), image.function_starts[0]);
    try std.testing.expectEqual(@as(u32, 0x1020), image.function_starts[1]);
    try std.testing.expectEqual(@as(usize, 1), image.data_in_code.len);
    try std.testing.expectEqual(@as(u32, 392), image.data_in_code[0].file_offset);
    try std.testing.expectEqual(@as(u16, 4), image.data_in_code[0].length);
    try std.testing.expectEqualStrings(dylib_id_name, image.dylib_id.?);
    try std.testing.expectEqual(@as(u8, 15), image.uuid.?[15]);
    try std.testing.expectEqual(@as(u32, 1), image.build_platform.?);
    try std.testing.expectEqual(@as(u32, 0x000A0D00), image.min_os_version.?);
    try std.testing.expectEqual(@as(u32, 0x000E0200), image.sdk_version.?);
}

test "i386 loader catalogs dylinker, runpaths, environment, signature, and split info" {
    var bytes = [_]u8{0} ** 208;
    std.mem.writeInt(u32, bytes[0..4], mh_magic, .little);
    std.mem.writeInt(u32, bytes[4..8], cpu_type_i386, .little);
    std.mem.writeInt(u32, bytes[12..16], mh_dylib, .little);
    std.mem.writeInt(u32, bytes[16..20], 6, .little);
    std.mem.writeInt(u32, bytes[20..24], 148, .little);

    var offset: usize = 28;
    const dylinker = "/usr/lib/dyld";
    std.mem.writeInt(u32, bytes[offset..][0..4], lc_load_dylinker, .little);
    std.mem.writeInt(u32, bytes[offset + 4 ..][0..4], 28, .little);
    std.mem.writeInt(u32, bytes[offset + 8 ..][0..4], 12, .little);
    @memcpy(bytes[offset + 12 ..][0..dylinker.len], dylinker);
    offset += 28;

    const rpath = "@loader_path/Frameworks";
    std.mem.writeInt(u32, bytes[offset..][0..4], lc_rpath, .little);
    std.mem.writeInt(u32, bytes[offset + 4 ..][0..4], 36, .little);
    std.mem.writeInt(u32, bytes[offset + 8 ..][0..4], 12, .little);
    @memcpy(bytes[offset + 12 ..][0..rpath.len], rpath);
    offset += 36;

    const environment = "DYLD_PRINT_STATISTICS=1";
    std.mem.writeInt(u32, bytes[offset..][0..4], lc_dyld_environment, .little);
    std.mem.writeInt(u32, bytes[offset + 4 ..][0..4], 36, .little);
    std.mem.writeInt(u32, bytes[offset + 8 ..][0..4], 12, .little);
    @memcpy(bytes[offset + 12 ..][0..environment.len], environment);
    offset += 36;

    std.mem.writeInt(u32, bytes[offset..][0..4], lc_code_signature, .little);
    std.mem.writeInt(u32, bytes[offset + 4 ..][0..4], 16, .little);
    std.mem.writeInt(u32, bytes[offset + 8 ..][0..4], 200, .little);
    std.mem.writeInt(u32, bytes[offset + 12 ..][0..4], 4, .little);
    offset += 16;

    std.mem.writeInt(u32, bytes[offset..][0..4], lc_source_version, .little);
    std.mem.writeInt(u32, bytes[offset + 4 ..][0..4], 16, .little);
    std.mem.writeInt(u64, bytes[offset + 8 ..][0..8], 0x0001_0002_0003_0004, .little);
    offset += 16;

    std.mem.writeInt(u32, bytes[offset..][0..4], lc_segment_split_info, .little);
    std.mem.writeInt(u32, bytes[offset + 4 ..][0..4], 16, .little);
    std.mem.writeInt(u32, bytes[offset + 8 ..][0..4], 204, .little);
    std.mem.writeInt(u32, bytes[offset + 12 ..][0..4], 4, .little);
    offset += 16;
    try std.testing.expectEqual(@as(usize, 176), offset);
    bytes[200..208].* = .{ 0xFA, 0xDE, 0x0C, 0x02, 1, 2, 3, 4 };

    var image = try parse(std.testing.allocator, &bytes);
    defer image.deinit();
    try std.testing.expectEqualStrings(dylinker, image.dylinker_path.?);
    try std.testing.expectEqual(@as(usize, 1), image.rpaths.len);
    try std.testing.expectEqualStrings(rpath, image.rpaths[0]);
    try std.testing.expectEqual(@as(usize, 1), image.dyld_environment.len);
    try std.testing.expectEqualStrings(environment, image.dyld_environment[0]);
    try std.testing.expectEqual(@as(u32, 200), image.code_signature.?.offset);
    try std.testing.expectEqual(@as(u32, 4), image.code_signature.?.size);
    try std.testing.expectEqual(@as(u64, 0x0001_0002_0003_0004), image.source_version.?);
    try std.testing.expectEqual(@as(u32, 204), image.segment_split_info.?.offset);
    try std.testing.expectEqual(@as(usize, 1), image.unhandled_load_commands.len);
    try std.testing.expectEqual(lc_segment_split_info, image.unhandled_load_commands[0].command);
}

test "i386 loader rejects command tables that exceed the input" {
    var bytes = [_]u8{0} ** 28;
    std.mem.writeInt(u32, bytes[0..4], mh_magic, .little);
    std.mem.writeInt(u32, bytes[4..8], cpu_type_i386, .little);
    std.mem.writeInt(u32, bytes[12..16], mh_execute, .little);
    std.mem.writeInt(u32, bytes[20..24], 4, .little);
    try std.testing.expectError(error.TruncatedMachO, parse(std.testing.allocator, &bytes));
}

test "universal Mach-O selects the bounded i386 slice" {
    var bytes = [_]u8{0} ** 64;
    std.mem.writeInt(u32, bytes[0..4], fat_magic, .big);
    std.mem.writeInt(u32, bytes[4..8], 2, .big);
    // x86_64 slice at 48, then i386 slice at 56.
    std.mem.writeInt(u32, bytes[8..12], 0x0100_0007, .big);
    std.mem.writeInt(u32, bytes[16..20], 48, .big);
    std.mem.writeInt(u32, bytes[20..24], 8, .big);
    std.mem.writeInt(u32, bytes[28..32], cpu_type_i386, .big);
    std.mem.writeInt(u32, bytes[36..40], 56, .big);
    std.mem.writeInt(u32, bytes[40..44], 8, .big);
    std.mem.writeInt(u32, bytes[56..60], mh_magic, .little);
    std.mem.writeInt(u32, bytes[60..64], cpu_type_i386, .little);

    const selected = selectI386Slice(&bytes) orelse return error.TestExpectedI386Slice;
    try std.testing.expectEqual(@as(usize, 8), selected.len);
    try std.testing.expectEqual(mh_magic, read32(selected, 0, .little));
    try std.testing.expectEqual(cpu_type_i386, read32(selected, 4, .little));
}
