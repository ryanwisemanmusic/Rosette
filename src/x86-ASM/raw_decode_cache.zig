const std = @import("std");
const raw_decoder = @import("raw_decoder.zig");

pub const DecodedInstruction = raw_decoder.DecodedInstruction;

const cache_capacity = 4096;

const CacheEntry = struct {
    decoded: ?DecodedInstruction = null,
};

// Raw PE execution revisits a small set of instruction addresses in its hot
// loops. Keep the decoded form per host thread so repeated steps avoid parsing
// and formatting the same bytes. Every hit still compares the current guest
// bytes, so self-modifying code cannot reuse a stale decode.
threadlocal var cache: [cache_capacity]CacheEntry = [_]CacheEntry{.{}} ** cache_capacity;

fn cacheIndex(address: u32) usize {
    var mixed = address;
    mixed ^= mixed >> 16;
    mixed *%= 0x7FEB_352D;
    mixed ^= mixed >> 15;
    mixed *%= 0x846C_A68B;
    mixed ^= mixed >> 16;
    return @intCast(mixed & (cache_capacity - 1));
}

pub fn decode(address: u32, bytes: []const u8) !DecodedInstruction {
    if (bytes.len == 0) return raw_decoder.decodeInstruction(address, bytes);

    const entry = &cache[cacheIndex(address)];
    if (entry.decoded) |decoded| {
        const length: usize = decoded.len;
        if (decoded.address == address and length != 0 and length <= bytes.len and
            std.mem.eql(u8, decoded.bytes[0..length], bytes[0..length]))
        {
            return decoded;
        }
    }

    const decoded = try raw_decoder.decodeInstruction(address, bytes);
    entry.decoded = decoded;
    return decoded;
}
