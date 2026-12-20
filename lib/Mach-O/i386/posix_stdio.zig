//! Host stdio resources used by i386 Mach-O guests.
//!
//! Guest FILE pointers are opaque tokens. Guest code must use the imported
//! stdio functions; host FILE addresses are never exposed in the 32-bit guest
//! address space.

const std = @import("std");

extern "c" fn fseek(stream: *std.c.FILE, offset: c_long, whence: c_int) c_int;
extern "c" fn ftell(stream: *std.c.FILE) c_long;
extern "c" fn fgets(buffer: [*]u8, size: c_int, stream: *std.c.FILE) ?[*]u8;
extern "c" fn feof(stream: *std.c.FILE) c_int;
extern "c" fn ferror(stream: *std.c.FILE) c_int;
extern "c" fn fflush(stream: ?*std.c.FILE) c_int;
extern "c" fn setvbuf(stream: *std.c.FILE, buffer: ?[*]u8, mode: c_int, size: usize) c_int;
extern "c" fn fgetc(stream: *std.c.FILE) c_int;

const Entry = struct {
    token: u32,
    host: ?*std.c.FILE,
};

pub const Table = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,
    next_token: u32 = 0xFFF3_0000,

    pub fn init(allocator: std.mem.Allocator) Table {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Table) void {
        for (self.entries.items) |entry| {
            if (entry.host) |host_file| _ = std.c.fclose(host_file);
        }
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn open(self: *Table, path: [:0]const u8, mode: [:0]const u8) ?u32 {
        const host = std.c.fopen(path, mode) orelse return null;
        const token = self.next_token;
        self.next_token +|= 4;
        self.entries.append(self.allocator, .{ .token = token, .host = host }) catch {
            _ = std.c.fclose(host);
            return null;
        };
        return token;
    }

    pub fn close(self: *Table, token: u32) ?c_int {
        const entry = self.find(token) orelse return null;
        const host = entry.host orelse return -1;
        entry.host = null;
        return std.c.fclose(host);
    }

    pub fn read(self: *Table, token: u32, buffer: []u8, element_size: usize, element_count: usize) ?usize {
        const host_file = self.lookup(token) orelse return null;
        return std.c.fread(buffer.ptr, element_size, element_count, host_file);
    }

    pub fn write(self: *Table, token: u32, buffer: []const u8, element_size: usize, element_count: usize) ?usize {
        const host_file = self.lookup(token) orelse return null;
        return std.c.fwrite(buffer.ptr, element_size, element_count, host_file);
    }

    pub fn seek(self: *Table, token: u32, offset: i32, whence: c_int) ?c_int {
        const host_file = self.lookup(token) orelse return null;
        return fseek(host_file, offset, whence);
    }

    pub fn tell(self: *Table, token: u32) ?u32 {
        const host_file = self.lookup(token) orelse return null;
        return @bitCast(@as(i32, @truncate(ftell(host_file))));
    }

    pub fn eof(self: *Table, token: u32) ?c_int {
        const host_file = self.lookup(token) orelse return null;
        return feof(host_file);
    }

    pub fn hasError(self: *Table, token: u32) ?c_int {
        const host_file = self.lookup(token) orelse return null;
        return ferror(host_file);
    }

    pub fn flush(self: *Table, token: u32) ?c_int {
        const host_file = self.lookup(token) orelse return null;
        return fflush(host_file);
    }

    pub fn flushAll(self: *Table) c_int {
        var result: c_int = 0;
        for (self.entries.items) |entry| {
            if (entry.host) |host_file| {
                if (fflush(host_file) != 0) result = -1;
            }
        }
        return result;
    }

    pub fn getCharacter(self: *Table, token: u32) ?c_int {
        const host_file = self.lookup(token) orelse return null;
        return fgetc(host_file);
    }

    /// The supplied guest buffer cannot be passed to host libc. A null buffer
    /// asks libc to own the buffer while preserving the requested mode.
    pub fn setBuffering(self: *Table, token: u32, mode: c_int, size: usize) ?c_int {
        const host_file = self.lookup(token) orelse return null;
        return setvbuf(host_file, null, mode, size);
    }

    pub fn readLine(self: *Table, token: u32, buffer: []u8) ?bool {
        const host_file = self.lookup(token) orelse return null;
        if (buffer.len == 0 or buffer.len > std.math.maxInt(c_int)) return false;
        return fgets(buffer.ptr, @intCast(buffer.len), host_file) != null;
    }

    fn lookup(self: *Table, token: u32) ?*std.c.FILE {
        const entry = self.find(token) orelse return null;
        return entry.host;
    }

    fn find(self: *Table, token: u32) ?*Entry {
        for (self.entries.items) |*entry| {
            if (entry.token == token) return entry;
        }
        return null;
    }
};

pub fn toLower(value: u32) u32 {
    if (value == std.math.maxInt(u32)) return value; // EOF
    const byte: u8 = @truncate(value);
    return std.ascii.toLower(byte);
}

pub fn toUpper(value: u32) u32 {
    if (value == std.math.maxInt(u32)) return value; // EOF
    const byte: u8 = @truncate(value);
    return std.ascii.toUpper(byte);
}

test "ctype imports preserve non-ASCII bytes and EOF" {
    try std.testing.expectEqual(@as(u32, 'a'), toLower('A'));
    try std.testing.expectEqual(@as(u32, 'Z'), toUpper('z'));
    try std.testing.expectEqual(@as(u32, 0xE9), toLower(0xE9));
    try std.testing.expectEqual(std.math.maxInt(u32), toLower(std.math.maxInt(u32)));
}
