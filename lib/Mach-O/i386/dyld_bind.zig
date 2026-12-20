//! Bounded interpreter for the classic i386 Mach-O dyld bind streams.
//!
//! Bind streams patch symbol references anywhere in an image, including
//! C++ vtables in __DATA,__const. The indirect-symbol table only covers the
//! __nl_symbol_ptr and __la_symbol_ptr sections, so it is not a substitute.

const std = @import("std");

pub const Segment = struct {
    vmaddr: u32,
    vmsize: u32,
};

pub const Kind = enum(u8) {
    pointer = 1,
    text_absolute32 = 2,
    text_pcrel32 = 3,
};

pub const Binding = struct {
    location: u32,
    segment_index: u8,
    segment_offset: u32,
    kind: Kind,
    dylib_ordinal: i16,
    symbol: []const u8,
    symbol_flags: u8,
    addend: i64,
};

pub const StreamKind = enum { regular, weak, lazy };

pub const ApplyFn = *const fn (context: ?*anyopaque, binding: Binding) anyerror!void;

const bind_opcode_mask: u8 = 0xF0;
const bind_immediate_mask: u8 = 0x0F;
const bind_done: u8 = 0x00;
const bind_set_dylib_ordinal_imm: u8 = 0x10;
const bind_set_dylib_ordinal_uleb: u8 = 0x20;
const bind_set_dylib_special_imm: u8 = 0x30;
const bind_set_symbol_trailing_flags_imm: u8 = 0x40;
const bind_set_type_imm: u8 = 0x50;
const bind_set_addend_sleb: u8 = 0x60;
const bind_set_segment_and_offset_uleb: u8 = 0x70;
const bind_add_addr_uleb: u8 = 0x80;
const bind_do_bind: u8 = 0x90;
const bind_do_bind_add_addr_uleb: u8 = 0xA0;
const bind_do_bind_add_addr_imm_scaled: u8 = 0xB0;
const bind_do_bind_uleb_times_skipping_uleb: u8 = 0xC0;

const State = struct {
    dylib_ordinal: i16 = 0,
    symbol: ?[]const u8 = null,
    symbol_flags: u8 = 0,
    kind: Kind = .pointer,
    addend: i64 = 0,
    segment_index: u8 = 0,
    segment_offset: u64 = 0,

    fn reset(self: *State) void {
        self.* = .{};
    }
};

/// Applies one dyld bind stream and returns the number of locations visited.
/// For lazy streams each DONE opcode closes one record and resets its state;
/// the regular and weak streams end at their first DONE opcode.
pub fn apply(
    stream: []const u8,
    segments: anytype,
    slide: u32,
    stream_kind: StreamKind,
    context: ?*anyopaque,
    callback: ApplyFn,
) anyerror!usize {
    var state: State = .{};
    var cursor: usize = 0;
    var applied: usize = 0;

    while (cursor < stream.len) {
        const byte = stream[cursor];
        cursor += 1;
        const opcode = byte & bind_opcode_mask;
        const immediate = byte & bind_immediate_mask;

        switch (opcode) {
            bind_done => {
                if (stream_kind != .lazy or remainingIsPadding(stream[cursor..])) return applied;
                state.reset();
            },
            bind_set_dylib_ordinal_imm => state.dylib_ordinal = immediate,
            bind_set_dylib_ordinal_uleb => state.dylib_ordinal = try readOrdinalUleb(stream, &cursor),
            bind_set_dylib_special_imm => state.dylib_ordinal = specialOrdinal(immediate),
            bind_set_symbol_trailing_flags_imm => {
                const remaining = stream[cursor..];
                const terminator = std.mem.indexOfScalar(u8, remaining, 0) orelse return error.MissingSymbolTerminator;
                state.symbol_flags = immediate;
                state.symbol = remaining[0..terminator];
                cursor += terminator + 1;
            },
            bind_set_type_imm => state.kind = switch (immediate) {
                1 => .pointer,
                2 => .text_absolute32,
                3 => .text_pcrel32,
                else => return error.UnsupportedBindType,
            },
            bind_set_addend_sleb => state.addend = try readSleb(stream, &cursor),
            bind_set_segment_and_offset_uleb => {
                state.segment_index = immediate;
                state.segment_offset = try readUleb(stream, &cursor);
            },
            // dyld's ULEB delta is accumulated with native unsigned
            // arithmetic. Some linkers encode a backwards move as the
            // two's-complement ULEB value (for example, -24). The resulting
            // wrapped offset is still range-checked by emitBinding before it
            // can write guest memory.
            bind_add_addr_uleb => state.segment_offset +%= try readUleb(stream, &cursor),
            bind_do_bind => {
                try emitBinding(&state, segments, slide, context, callback);
                applied += 1;
                state.segment_offset +%= 4;
            },
            bind_do_bind_add_addr_uleb => {
                try emitBinding(&state, segments, slide, context, callback);
                applied += 1;
                // Some older dyld streams represent a backwards delta as a
                // two's-complement ULEB. Keep the pointer advance and delta
                // modular, like BIND_OPCODE_ADD_ADDR_ULEB; emitBinding checks
                // the resulting location before any guest memory is patched.
                state.segment_offset +%= 4 +% (try readUleb(stream, &cursor));
            },
            bind_do_bind_add_addr_imm_scaled => {
                try emitBinding(&state, segments, slide, context, callback);
                applied += 1;
                const skip = std.math.mul(u64, immediate, 4) catch return error.BindOffsetOverflow;
                state.segment_offset = try addOffset(state.segment_offset, 4 + skip);
            },
            bind_do_bind_uleb_times_skipping_uleb => {
                const count = try readUleb(stream, &cursor);
                const skip = try readUleb(stream, &cursor);
                for (0..count) |_| {
                    try emitBinding(&state, segments, slide, context, callback);
                    applied += 1;
                    state.segment_offset = try addOffset(state.segment_offset, 4 + skip);
                }
            },
            else => return error.UnsupportedBindOpcode,
        }
    }

    return applied;
}

fn emitBinding(
    state: *const State,
    segments: anytype,
    slide: u32,
    context: ?*anyopaque,
    callback: ApplyFn,
) anyerror!void {
    const symbol = state.symbol orelse return error.BindSymbolNotSet;
    if (state.segment_index >= segments.len) return error.BindSegmentOutOfRange;
    const segment = segments[state.segment_index];
    if (state.segment_offset > segment.vmsize or segment.vmsize - state.segment_offset < 4) return error.BindLocationOutOfRange;
    const segment_base = std.math.add(u32, segment.vmaddr, slide) catch return error.BindAddressOverflow;
    const offset: u32 = @intCast(state.segment_offset);
    const location = std.math.add(u32, segment_base, offset) catch return error.BindAddressOverflow;
    try callback(context, .{
        .location = location,
        .segment_index = state.segment_index,
        .segment_offset = offset,
        .kind = state.kind,
        .dylib_ordinal = state.dylib_ordinal,
        .symbol = symbol,
        .symbol_flags = state.symbol_flags,
        .addend = state.addend,
    });
}

fn specialOrdinal(immediate: u8) i16 {
    if (immediate == 0) return 0;
    const signed_bits: u8 = immediate | 0xF0;
    return @as(i8, @bitCast(signed_bits));
}

fn addOffset(current: u64, increment: u64) error{BindOffsetOverflow}!u64 {
    return std.math.add(u64, current, increment) catch error.BindOffsetOverflow;
}

fn readOrdinalUleb(bytes: []const u8, cursor: *usize) error{ TruncatedUleb128, Uleb128Overflow, InvalidDylibOrdinal }!i16 {
    const value = try readUleb(bytes, cursor);
    if (value > std.math.maxInt(i16)) return error.InvalidDylibOrdinal;
    return @intCast(value);
}

fn readUleb(bytes: []const u8, cursor: *usize) error{ TruncatedUleb128, Uleb128Overflow }!u64 {
    var result: u128 = 0;
    var shift: u7 = 0;
    while (cursor.* < bytes.len) {
        const byte = bytes[cursor.*];
        cursor.* += 1;
        result |= @as(u128, byte & 0x7F) << shift;
        if (byte & 0x80 == 0) {
            if (result > std.math.maxInt(u64)) return error.Uleb128Overflow;
            return @intCast(result);
        }
        shift += 7;
        if (shift >= 70) return error.Uleb128Overflow;
    }
    return error.TruncatedUleb128;
}

fn readSleb(bytes: []const u8, cursor: *usize) error{ TruncatedSleb128, Sleb128Overflow }!i64 {
    var result: i128 = 0;
    var shift: u8 = 0;
    var byte: u8 = 0;
    var encoded_bytes: u8 = 0;
    while (cursor.* < bytes.len) {
        byte = bytes[cursor.*];
        cursor.* += 1;
        encoded_bytes += 1;
        if (encoded_bytes > 10) return error.Sleb128Overflow;
        result |= @as(i128, byte & 0x7F) << @intCast(shift);
        shift += 7;
        if (byte & 0x80 == 0) {
            if (byte & 0x40 != 0) result |= -(@as(i128, 1) << @intCast(shift));
            if (result < std.math.minInt(i64) or result > std.math.maxInt(i64)) return error.Sleb128Overflow;
            return @intCast(result);
        }
    }
    return error.TruncatedSleb128;
}

fn remainingIsPadding(bytes: []const u8) bool {
    for (bytes) |byte| if (byte != 0) return false;
    return true;
}

const TestBindings = struct {
    items: [8]Binding = undefined,
    len: usize = 0,

    fn push(context: ?*anyopaque, binding: Binding) anyerror!void {
        const self: *TestBindings = @ptrCast(@alignCast(context.?));
        if (self.len >= self.items.len) return error.TestBufferFull;
        self.items[self.len] = binding;
        self.len += 1;
    }
};

test "regular binds preserve dependency, addend, and slid segment location" {
    const stream = [_]u8{
        0x11, // SET_DYLIB_ORDINAL_IMM 1
        0x40, '_', 'F', 'o', 'o', 0, // SET_SYMBOL_TRAILING_FLAGS_IMM "_Foo"
        0x51, // SET_TYPE_IMM POINTER
        0x71, 0x20, // SET_SEGMENT_AND_OFFSET_ULEB segment 1, offset 32
        0x60, 0x7F, // SET_ADDEND_SLEB -1
        0x90, // DO_BIND
        0x00, // DONE
    };
    const segments = [_]Segment{ .{ .vmaddr = 0x1000, .vmsize = 0x100 }, .{ .vmaddr = 0x4000, .vmsize = 0x100 } };
    var bindings: TestBindings = .{};
    const count = try apply(&stream, &segments, 0x20000, .regular, &bindings, TestBindings.push);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(usize, 1), bindings.len);
    try std.testing.expectEqual(@as(u32, 0x24020), bindings.items[0].location);
    try std.testing.expectEqual(@as(i16, 1), bindings.items[0].dylib_ordinal);
    try std.testing.expectEqual(@as(i64, -1), bindings.items[0].addend);
    try std.testing.expectEqualStrings("_Foo", bindings.items[0].symbol);
}

test "bind batches honor scaled skips and weak lookup ordinals" {
    const stream = [_]u8{
        0x3E, // SET_DYLIB_SPECIAL_IMM -2 (flat lookup)
        0x41, '_', 'w', 'e', 'a', 'k', 0, // weak import symbol
        0x71, 0x04, // segment 1 offset 4
        0xA0, 0x03, // bind then skip pointer plus 3
        0xC0, 0x02, 0x04, // two binds, each skipping pointer plus 4
        0x00,
    };
    const segments = [_]Segment{ .{ .vmaddr = 0x0800, .vmsize = 0x100 }, .{ .vmaddr = 0x1000, .vmsize = 0x100 } };
    var bindings: TestBindings = .{};
    const count = try apply(&stream, &segments, 0x10000, .regular, &bindings, TestBindings.push);
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectEqual(@as(u32, 0x11004), bindings.items[0].location);
    try std.testing.expectEqual(@as(u32, 0x1100B), bindings.items[1].location);
    try std.testing.expectEqual(@as(u32, 0x11013), bindings.items[2].location);
    try std.testing.expectEqual(@as(i16, -2), bindings.items[2].dylib_ordinal);
    try std.testing.expectEqual(@as(u8, 1), bindings.items[2].symbol_flags);
}

test "regular bind stream supports backwards ULEB deltas and advances pointer binds" {
    const stream = [_]u8{
        0x40, '_', 'F', 0, // SET_SYMBOL_TRAILING_FLAGS_IMM
        0x70, 0x30, // SET_SEGMENT_AND_OFFSET_ULEB segment 0, offset 0x30
        0x90, // bind at 0x30, implicit advance to 0x34
        0x80, 0xE8, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01, // add -24 -> 0x1C
        0x90, // bind at 0x1C, implicit advance to 0x20
        0x90, // bind at 0x20, implicit advance to 0x24
        0x80, 0xF0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01, // add -16 -> 0x14
        0x90, // bind at 0x14
        0x00,
    };
    const segments = [_]Segment{.{ .vmaddr = 0x1000, .vmsize = 0x100 }};
    var bindings: TestBindings = .{};
    const count = try apply(&stream, &segments, 0, .regular, &bindings, TestBindings.push);
    try std.testing.expectEqual(@as(usize, 4), count);
    try std.testing.expectEqual(@as(u32, 0x1030), bindings.items[0].location);
    try std.testing.expectEqual(@as(u32, 0x101C), bindings.items[1].location);
    try std.testing.expectEqual(@as(u32, 0x1020), bindings.items[2].location);
    try std.testing.expectEqual(@as(u32, 0x1014), bindings.items[3].location);
}

test "lazy bind DONE separates records and resets symbol state" {
    const stream = [_]u8{
        0x11, 0x40, '_', 'A', 0, 0x70, 0x00, 0x90, 0x00,
        0x12, 0x40, '_', 'B', 0, 0x70, 0x04, 0x90, 0x00,
    };
    const segments = [_]Segment{.{ .vmaddr = 0x5000, .vmsize = 0x100 }};
    var bindings: TestBindings = .{};
    const count = try apply(&stream, &segments, 0, .lazy, &bindings, TestBindings.push);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqualStrings("_A", bindings.items[0].symbol);
    try std.testing.expectEqualStrings("_B", bindings.items[1].symbol);
    try std.testing.expectEqual(@as(i16, 2), bindings.items[1].dylib_ordinal);
}

test "malformed bind streams stop at bounded failures" {
    const segments = [_]Segment{.{ .vmaddr = 0x1000, .vmsize = 8 }};
    var bindings: TestBindings = .{};
    try std.testing.expectError(error.BindSymbolNotSet, apply(&.{0x90}, &segments, 0, .regular, &bindings, TestBindings.push));
    try std.testing.expectError(error.BindLocationOutOfRange, apply(&.{ 0x40, 'x', 0, 0x70, 0x08, 0x90 }, &segments, 0, .regular, &bindings, TestBindings.push));
    try std.testing.expectError(error.UnsupportedBindOpcode, apply(&.{0xD0}, &segments, 0, .regular, &bindings, TestBindings.push));
}
