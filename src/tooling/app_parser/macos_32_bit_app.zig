const std = @import("std");
const macho = @import("macho_parser.zig");
const fat = @import("fat_binary.zig");
const bundle = @import("bundle_parser.zig");
const plist = @import("plist_parser.zig");
const nib = @import("nib_converter.zig");
const icns = @import("icns_parser.zig");
const codesign = @import("codesign_parser.zig");
const scpt = @import("scpt_parser.zig");
const rsrc = @import("rsrc_parser.zig");
const strings = @import("strings_parser.zig");

pub const FileCategory = enum {
    macho_32_bit,
    macho_64_bit,
    universal_binary,
    plist,
    nib_archive,
    icns_icon,
    codesignature,
    applescript,
    resource_fork,
    strings_file,
    image,
    text,
    unknown,
};

pub const AnalyzedFile = struct {
    path: []const u8,
    category: FileCategory,
    size: u64,
    needs_conversion: bool,
    details: union(enum) {
        macho: ?macho.MachImage,
        universal: ?fat.UniversalBinary,
        icon: ?icns.IconFamily,
        codesig: ?codesign.CodeDirectory,
    },
    allocator: std.mem.Allocator,

    pub fn deinit(self: *AnalyzedFile) void {
        self.allocator.free(self.path);
        if (self.details == .macho) {
            if (self.details.macho) |*image| image.deinit();
        }
        if (self.details == .universal) {
            if (self.details.universal) |*binary| binary.deinit();
        }
        if (self.details == .icon) {
            if (self.details.icon) |*icon| icon.deinit();
        }
    }
};

pub const AppAnalysis = struct {
    bundle_layout: bundle.BundleLayout,
    files: []AnalyzedFile,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *AppAnalysis) void {
        self.bundle_layout.deinit();
        for (self.files) |*f| f.deinit();
        self.allocator.free(self.files);
    }

    pub fn count32BitExecutables(self: AppAnalysis) usize {
        var count: usize = 0;
        for (self.files) |f| {
            if (f.category == .macho_32_bit) count += 1;
        }
        return count;
    }

    pub fn countNeedingConversion(self: AppAnalysis) usize {
        var count: usize = 0;
        for (self.files) |f| {
            if (f.needs_conversion) count += 1;
        }
        return count;
    }
};

/// Inventory of executable images and data in a directory that is not itself
/// a conventional macOS app bundle (for example, a Steam game directory).
pub const DirectoryAnalysis = struct {
    files: []AnalyzedFile,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *DirectoryAnalysis) void {
        for (self.files) |*file| file.deinit();
        self.allocator.free(self.files);
    }

    pub fn count32BitImages(self: DirectoryAnalysis) usize {
        var count: usize = 0;
        for (self.files) |file| if (file.category == .macho_32_bit) {
            count += 1;
        };
        return count;
    }

    pub fn count64BitImages(self: DirectoryAnalysis) usize {
        var count: usize = 0;
        for (self.files) |file| if (file.category == .macho_64_bit) {
            count += 1;
        };
        return count;
    }
};

pub fn classifyFile(path: []const u8) FileCategory {
    if (std.mem.endsWith(u8, path, ".plist")) return .plist;
    if (std.mem.endsWith(u8, path, ".nib")) return .nib_archive;
    if (std.mem.endsWith(u8, path, ".xib")) return .plist;
    if (std.mem.endsWith(u8, path, ".icns")) return .icns_icon;
    if (std.mem.endsWith(u8, path, ".scpt")) return .applescript;
    if (std.mem.endsWith(u8, path, ".rsrc")) return .resource_fork;
    if (std.mem.endsWith(u8, path, ".strings")) return .strings_file;
    if (std.mem.endsWith(u8, path, ".png")) return .image;
    if (std.mem.endsWith(u8, path, ".jpg") or std.mem.endsWith(u8, path, ".jpeg")) return .image;
    if (std.mem.endsWith(u8, path, ".tiff") or std.mem.endsWith(u8, path, ".tif")) return .image;
    if (std.mem.endsWith(u8, path, ".pdf")) return .image;
    if (std.mem.endsWith(u8, path, ".html") or std.mem.endsWith(u8, path, ".htm")) return .text;
    if (std.mem.endsWith(u8, path, ".css")) return .text;
    if (std.mem.endsWith(u8, path, ".js")) return .text;
    if (std.mem.endsWith(u8, path, ".txt")) return .text;
    if (std.mem.endsWith(u8, path, ".rtf")) return .text;
    if (std.mem.endsWith(u8, path, ".xml")) return .text;
    if (std.mem.endsWith(u8, path, ".json")) return .text;
    if (std.mem.endsWith(u8, path, "_CodeSignature") or std.mem.endsWith(u8, path, "CodeResources")) return .codesignature;
    if (std.mem.endsWith(u8, path, "PkgInfo")) return .text;
    return .unknown;
}

/// Identify a Mach-O architecture from its header without relying on the
/// filename. This catches extensionless executables and libraries with
/// platform-specific suffixes while leaving non-Mach-O data to classifyFile.
pub fn classifyBinaryBytes(data: []const u8) ?FileCategory {
    if (data.len < 4) return null;
    const magic_le = std.mem.readInt(u32, data[0..4], .little);
    const is_32 = magic_le == macho.MH_MAGIC or magic_le == macho.MH_CIGAM;
    const is_64 = magic_le == macho.MH_MAGIC_64 or magic_le == macho.MH_CIGAM_64;
    if (is_32 or is_64) {
        if (data.len < 8) return null;
        const endian: std.builtin.Endian = if (magic_le == macho.MH_MAGIC or magic_le == macho.MH_MAGIC_64) .little else .big;
        const cpu_type = std.mem.readInt(u32, data[4..8], endian);
        if (cpu_type == macho.CPU_TYPE_I386) return .macho_32_bit;
        if (cpu_type == macho.CPU_TYPE_X86_64 or cpu_type == macho.CPU_TYPE_ARM64) return .macho_64_bit;
        return .unknown;
    }

    const magic_be = std.mem.readInt(u32, data[0..4], .big);
    if (magic_be == fat.FAT_MAGIC or magic_be == fat.FAT_CIGAM or
        magic_be == fat.FAT_MAGIC_64 or magic_be == fat.FAT_CIGAM_64)
    {
        return .universal_binary;
    }
    return null;
}

const max_image_read: usize = 512 * 1024 * 1024;

fn isImageCandidate(path: []const u8, mode: u32) bool {
    return std.mem.endsWith(u8, path, ".dylib") or
        std.mem.endsWith(u8, path, ".so") or
        (mode & 0o111) != 0;
}

fn parseImageDetails(allocator: std.mem.Allocator, path: []u8, bytes: []const u8) AnalyzedFile {
    const guessed_category = classifyBinaryBytes(bytes) orelse classifyFile(path);
    var file = AnalyzedFile{
        .path = path,
        .category = guessed_category,
        .size = bytes.len,
        .needs_conversion = guessed_category == .macho_32_bit or guessed_category == .universal_binary,
        .details = .{ .macho = null },
        .allocator = allocator,
    };

    switch (guessed_category) {
        .macho_32_bit, .macho_64_bit => {
            file.details = .{ .macho = macho.parseMachO(allocator, bytes) catch {
                file.category = .unknown;
                file.needs_conversion = false;
                return file;
            } };
        },
        .universal_binary => {
            file.details = .{ .universal = fat.parseFatBinary(allocator, bytes) catch {
                file.category = .unknown;
                file.needs_conversion = false;
                return file;
            } };
        },
        else => {},
    }
    return file;
}

fn errorFile(allocator: std.mem.Allocator, path: []u8) AnalyzedFile {
    return .{
        .path = path,
        .category = .unknown,
        .size = 0,
        .needs_conversion = false,
        .details = .{ .macho = null },
        .allocator = allocator,
    };
}

fn appendOwned(files: *std.ArrayList(AnalyzedFile), allocator: std.mem.Allocator, file: AnalyzedFile) !void {
    files.append(allocator, file) catch |err| {
        var owned = file;
        owned.deinit();
        return err;
    };
}

fn scanDirectory(allocator: std.mem.Allocator, io: std.Io, root_path: []const u8) ![]AnalyzedFile {
    var files: std.ArrayList(AnalyzedFile) = .empty;
    errdefer {
        for (files.items) |*file| file.deinit();
        files.deinit(allocator);
    }

    var dir = if (std.fs.path.isAbsolute(root_path))
        try std.Io.Dir.openDirAbsolute(io, root_path, .{ .iterate = true })
    else
        try std.Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const full_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ root_path, entry.path });
        const stat = dir.statFile(io, entry.path, .{}) catch {
            try appendOwned(&files, allocator, errorFile(allocator, full_path));
            continue;
        };
        const size: usize = std.math.cast(usize, stat.size) orelse max_image_read + 1;
        const candidate = isImageCandidate(entry.path, @intCast(@intFromEnum(stat.permissions)));

        if (!candidate or size > max_image_read) {
            const category = classifyFile(entry.path);
            try appendOwned(&files, allocator, .{
                .path = full_path,
                .category = category,
                .size = stat.size,
                .needs_conversion = category == .nib_archive or category == .resource_fork,
                .details = .{ .macho = null },
                .allocator = allocator,
            });
            continue;
        }

        const bytes = dir.readFileAlloc(io, entry.path, allocator, .limited(max_image_read)) catch {
            try appendOwned(&files, allocator, errorFile(allocator, full_path));
            continue;
        };
        defer allocator.free(bytes);

        var analyzed = parseImageDetails(allocator, full_path, bytes);
        analyzed.size = stat.size;
        try appendOwned(&files, allocator, analyzed);
    }

    return files.toOwnedSlice(allocator);
}

pub fn analyzeDirectory(allocator: std.mem.Allocator, io: std.Io, directory_path: []const u8) !DirectoryAnalysis {
    return .{
        .files = try scanDirectory(allocator, io, directory_path),
        .allocator = allocator,
    };
}

pub fn analyzeApp(allocator: std.mem.Allocator, io: std.Io, app_path: []const u8) !AppAnalysis {
    const bl = try bundle.parseAppBundle(allocator, app_path);
    errdefer bl.deinit();
    const files = try scanDirectory(allocator, io, app_path);

    return AppAnalysis{
        .bundle_layout = bl,
        .files = files,
        .allocator = allocator,
    };
}

test "classify by extension" {
    try std.testing.expectEqual(FileCategory.plist, classifyFile("Info.plist"));
    try std.testing.expectEqual(FileCategory.nib_archive, classifyFile("MainMenu.nib"));
    try std.testing.expectEqual(FileCategory.icns_icon, classifyFile("app.icns"));
    try std.testing.expectEqual(FileCategory.applescript, classifyFile("script.scpt"));
    try std.testing.expectEqual(FileCategory.resource_fork, classifyFile("data.rsrc"));
    try std.testing.expectEqual(FileCategory.image, classifyFile("icon.png"));
    try std.testing.expectEqual(FileCategory.text, classifyFile("readme.txt"));
    try std.testing.expectEqual(FileCategory.unknown, classifyFile("data.bin"));
}

test "classify Applescript and resource fork" {
    try std.testing.expectEqual(FileCategory.applescript, classifyFile("script.scpt"));
    try std.testing.expectEqual(FileCategory.resource_fork, classifyFile("data.rsrc"));
}

test "binary classifier recognizes thin i386 and x86_64 Mach-O by header" {
    const i386_header = macho.MachHeader32{
        .magic = macho.MH_MAGIC,
        .cputype = macho.CPU_TYPE_I386,
        .cpusubtype = 3,
        .filetype = macho.MH_EXECUTE,
        .ncmds = 0,
        .sizeofcmds = 0,
        .flags = 0,
    };
    try std.testing.expectEqual(FileCategory.macho_32_bit, classifyBinaryBytes(std.mem.asBytes(&i386_header)));

    const x64 = macho.MachHeader64{
        .magic = macho.MH_MAGIC_64,
        .cputype = macho.CPU_TYPE_X86_64,
        .cpusubtype = 3,
        .filetype = macho.MH_EXECUTE,
        .ncmds = 0,
        .sizeofcmds = 0,
        .flags = 0,
        .reserved = 0,
    };
    try std.testing.expectEqual(FileCategory.macho_64_bit, classifyBinaryBytes(std.mem.asBytes(&x64)));
}
