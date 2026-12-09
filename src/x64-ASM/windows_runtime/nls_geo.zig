//! Win32 geographic-location queries backed by the host's public locale tag.
//! Guest buffers and results stay in guest memory; host locale strings are
//! reduced to validated ISO 3166-1 alpha-2 or UN M.49 territory codes.

const std = @import("std");

const GeoName = struct {
    bytes: [3]u8 = .{ 0, 0, 0 },
    len: usize = 0,

    fn slice(self: *const GeoName) []const u8 {
        return self.bytes[0..self.len];
    }
};

const error_invalid_parameter: u32 = 87;
const error_insufficient_buffer: u32 = 122;

pub fn handle(comptime api: type, state: anytype, name: []const u8, direct_return_rip: ?u64) bool {
    if (!std.mem.eql(u8, name, "GetUserDefaultGeoName")) return false;
    return handleWithGeoName(api, state, direct_return_rip, configuredGeoName());
}

fn handleWithGeoName(comptime api: type, state: anytype, direct_return_rip: ?u64, geo_name: GeoName) bool {
    const destination = api._arg(state, 0, direct_return_rip);
    const capacity_signed: i32 = @bitCast(@as(u32, @truncate(api._arg(state, 1, direct_return_rip))));
    if (capacity_signed < 0) {
        state.windows_last_error = error_invalid_parameter;
        state.regs.rax = 0;
        api._finish(state, direct_return_rip);
        return true;
    }

    const needed_units = geo_name.len + 1;
    const capacity: usize = @intCast(capacity_signed);
    if (capacity == 0) {
        // Windows permits the size probe without an output buffer.
        state.windows_last_error = 0;
        state.regs.rax = needed_units;
        api._finish(state, direct_return_rip);
        return true;
    }
    if (destination == 0) {
        state.windows_last_error = error_invalid_parameter;
        state.regs.rax = 0;
        api._finish(state, direct_return_rip);
        return true;
    }
    if (capacity < needed_units) {
        state.windows_last_error = error_insufficient_buffer;
        state.regs.rax = 0;
        api._finish(state, direct_return_rip);
        return true;
    }
    const output_bytes = std.math.mul(u64, @intCast(needed_units), 2) catch unreachable;
    if (state.guestMemory(destination, output_bytes) == null) {
        state.windows_last_error = error_invalid_parameter;
        state.regs.rax = 0;
        api._finish(state, direct_return_rip);
        return true;
    }

    for (geo_name.slice(), 0..) |unit, index| {
        state.write16(destination + @as(u64, @intCast(index * 2)), unit);
    }
    state.write16(destination + @as(u64, @intCast(geo_name.len * 2)), 0);
    api._publishGuestPathWrites();
    state.windows_last_error = 0;
    state.regs.rax = needed_units;
    if (state.diagnose_abi) {
        api._log.info("Windows GetUserDefaultGeoName: value={s} source=host_locale", .{geo_name.slice()});
    }
    api._finish(state, direct_return_rip);
    return true;
}

fn configuredGeoName() GeoName {
    if (std.c.getenv("ROSETTE_WINDOWS_GEO_NAME")) |configured| {
        if (parseGeoName(std.mem.span(configured))) |parsed| return parsed;
    }
    inline for (.{ "LC_ALL", "LC_MESSAGES", "LANG" }) |variable| {
        if (std.c.getenv(variable)) |locale| {
            if (parseGeoName(std.mem.span(locale))) |parsed| return parsed;
        }
    }
    // ISO 3166 leaves code XX for locations without an alpha-2 identifier;
    // UN M.49 001 is the deterministic global fallback for C/POSIX locales.
    return .{ .bytes = .{ '0', '0', '1' }, .len = 3 };
}

fn parseGeoName(locale: []const u8) ?GeoName {
    const end = std.mem.indexOfAny(u8, locale, ".@") orelse locale.len;
    const normalized = locale[0..end];
    const separator = std.mem.indexOfAny(u8, normalized, "_-") orelse return null;
    const region_start = separator + 1;
    if (region_start >= normalized.len) return null;
    const region_end = region_start + (std.mem.indexOfAny(u8, normalized[region_start..], "_-") orelse normalized.len - region_start);
    const region = normalized[region_start..region_end];
    if (region.len == 2 and std.ascii.isAlphabetic(region[0]) and std.ascii.isAlphabetic(region[1])) {
        return .{ .bytes = .{ std.ascii.toUpper(region[0]), std.ascii.toUpper(region[1]), 0 }, .len = 2 };
    }
    if (region.len == 3 and std.ascii.isDigit(region[0]) and std.ascii.isDigit(region[1]) and std.ascii.isDigit(region[2])) {
        return .{ .bytes = .{ region[0], region[1], region[2] }, .len = 3 };
    }
    return null;
}

const TestState = struct {
    regs: struct { rax: u64 = 0, rcx: u64 = 0, rdx: u64 = 0, rip: u64 = 0 } = .{},
    windows_last_error: u32 = 0,
    diagnose_abi: bool = false,
    bytes: [32]u8 = @splat(0),

    fn guestMemory(self: *@This(), address: u64, count: u64) ?[]u8 {
        if (address < 0x1000) return null;
        const offset = address - 0x1000;
        if (offset > self.bytes.len or count > self.bytes.len - offset) return null;
        return self.bytes[@intCast(offset)..][0..@intCast(count)];
    }

    fn write16(self: *@This(), address: u64, value: u16) void {
        const bytes = self.guestMemory(address, 2).?;
        const fixed: *[2]u8 = @ptrCast(bytes.ptr);
        std.mem.writeInt(u16, fixed, value, .little);
    }
};

const TestApi = struct {
    const _log = struct {
        fn info(_: []const u8, _: anytype) void {}
    };

    fn _arg(state: anytype, index: usize, direct_return_rip: ?u64) u64 {
        _ = direct_return_rip;
        return switch (index) {
            0 => state.regs.rcx,
            1 => state.regs.rdx,
            else => 0,
        };
    }

    fn _finish(state: anytype, direct_return_rip: ?u64) void {
        state.regs.rip = direct_return_rip orelse 0;
    }

    fn _publishGuestPathWrites() void {}
};

test "locale territory parsing accepts POSIX and BCP-47 region tags" {
    try std.testing.expectEqualStrings("US", parseGeoName("en_US.UTF-8").?.slice());
    try std.testing.expectEqualStrings("GB", parseGeoName("en-GB").?.slice());
    try std.testing.expectEqualStrings("419", parseGeoName("es_419@euro").?.slice());
    try std.testing.expect(parseGeoName("C.UTF-8") == null);
    try std.testing.expect(parseGeoName("en_USA") == null);
}

test "GetUserDefaultGeoName supports size probe and guest UTF-16 output" {
    var state = TestState{};
    const geo_name = GeoName{ .bytes = .{ 'U', 'S', 0 }, .len = 2 };
    state.regs.rcx = 0;
    state.regs.rdx = 0;
    try std.testing.expect(handleWithGeoName(TestApi, &state, 0x2000, geo_name));
    try std.testing.expectEqual(@as(u64, 3), state.regs.rax);
    try std.testing.expectEqual(@as(u64, 0x2000), state.regs.rip);

    state.regs.rcx = 0x1000;
    state.regs.rdx = 3;
    try std.testing.expect(handleWithGeoName(TestApi, &state, null, geo_name));
    try std.testing.expectEqual(@as(u64, 3), state.regs.rax);
    try std.testing.expectEqual(@as(u16, 'U'), std.mem.readInt(u16, state.bytes[0..2], .little));
    try std.testing.expectEqual(@as(u16, 'S'), std.mem.readInt(u16, state.bytes[2..4], .little));
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, state.bytes[4..6], .little));
}

test "GetUserDefaultGeoName reports invalid and undersized guest buffers" {
    var state = TestState{};
    const geo_name = GeoName{ .bytes = .{ 'U', 'S', 0 }, .len = 2 };
    state.regs.rcx = 0x1000;
    state.regs.rdx = 2;
    try std.testing.expect(handleWithGeoName(TestApi, &state, null, geo_name));
    try std.testing.expectEqual(@as(u64, 0), state.regs.rax);
    try std.testing.expectEqual(error_insufficient_buffer, state.windows_last_error);

    state.regs.rcx = 0;
    state.regs.rdx = 3;
    try std.testing.expect(handleWithGeoName(TestApi, &state, null, geo_name));
    try std.testing.expectEqual(error_invalid_parameter, state.windows_last_error);
}
