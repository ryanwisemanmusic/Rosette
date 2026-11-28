//! Bounded structural parsing for the GoldSrc BSP entity lump.
//!
//! The token boundary rules match the public GoldSrc COM_Parse contract:
//! whitespace and line comments are skipped, quotes delimit strings, and
//! braces/parentheses/commas are standalone tokens. This checks syntax only;
//! it does not interpret entity fields, game DLL spawn functions, or runtime
//! asset-loading behavior.

const std = @import("std");

pub const Summary = struct {
    error_detail: ?[]const u8 = null,
    entity_count: usize = 0,
    key_value_count: usize = 0,
    worldspawn_count: usize = 0,
    worldspawn_wad_value: ?[]const u8 = null,
    worldspawn_wad_conflict: bool = false,
};

pub const ModelReference = struct {
    entity_index: usize,
    value: []const u8,
};

const TokenKind = enum { text, open, close, eof, invalid };
const Token = struct { kind: TokenKind, bytes: []const u8 = "" };

/// Parses brace-delimited entity dictionaries without allocating or changing
/// the input. Terminal NUL/whitespace padding is accepted; non-padding data
/// after the first NUL is rejected because the engine would stop there.
pub fn inspect(bytes: []const u8) Summary {
    var summary = Summary{};
    const meaningful_end = meaningfulEnd(bytes) orelse return fail(summary, "BSP entity lump contains non-padding bytes after its NUL terminator");
    var lexer = Lexer{ .bytes = bytes[0..meaningful_end] };

    while (true) {
        const opening = lexer.next();
        if (opening.kind == .eof) return summary;
        if (opening.kind != .open) return fail(summary, "BSP entity lump has a token where an entity opening brace is required");
        summary.entity_count += 1;
        var is_worldspawn = false;
        var entity_wad_value: ?[]const u8 = null;
        var entity_wad_conflict = false;

        while (true) {
            const key = lexer.next();
            switch (key.kind) {
                .close => {
                    if (is_worldspawn) {
                        summary.worldspawn_count += 1;
                        summary.worldspawn_wad_conflict = summary.worldspawn_wad_conflict or entity_wad_conflict;
                        if (entity_wad_value) |wad_value| {
                            if (summary.worldspawn_wad_value) |first_value| {
                                if (!std.mem.eql(u8, first_value, wad_value)) summary.worldspawn_wad_conflict = true;
                            } else {
                                summary.worldspawn_wad_value = wad_value;
                            }
                        }
                    }
                    break;
                },
                .text, .open => {},
                .eof => return fail(summary, "BSP entity ends before its closing brace"),
                .invalid => return fail(summary, "BSP entity field key is unterminated"),
            }

            const value = lexer.next();
            switch (value.kind) {
                .text, .open => {},
                .close => return fail(summary, "BSP entity field key has no paired value"),
                .eof => return fail(summary, "BSP entity field key is missing its value and closing brace"),
                .invalid => return fail(summary, "BSP entity field value is unterminated"),
            }
            if (key.kind == .text and value.kind == .text) {
                if (std.ascii.eqlIgnoreCase(key.bytes, "classname") and std.ascii.eqlIgnoreCase(value.bytes, "worldspawn")) {
                    is_worldspawn = true;
                } else if (std.ascii.eqlIgnoreCase(key.bytes, "wad")) {
                    if (entity_wad_value) |first_value| {
                        if (!std.mem.eql(u8, first_value, value.bytes)) entity_wad_conflict = true;
                    } else {
                        entity_wad_value = value.bytes;
                    }
                }
            }
            summary.key_value_count += 1;
        }
    }
}

/// Collects non-inline `model` entity values from a syntactically valid lump.
/// The returned strings borrow `bytes`. Inline BSP models (`*N`) are omitted;
/// path existence and GoldSrc search-path selection are resolved separately.
pub fn collectModelReferences(allocator: std.mem.Allocator, bytes: []const u8) !?[]ModelReference {
    if (inspect(bytes).error_detail != null) return null;
    const end = meaningfulEnd(bytes) orelse return null;
    var lexer = Lexer{ .bytes = bytes[0..end] };
    var references: std.ArrayList(ModelReference) = .empty;
    var entity_index: usize = 0;

    while (true) {
        const opening = lexer.next();
        if (opening.kind == .eof) return try references.toOwnedSlice(allocator);
        if (opening.kind != .open) return null;
        const current_entity = entity_index;
        entity_index += 1;

        while (true) {
            const key = lexer.next();
            if (key.kind == .close) break;
            if (key.kind == .eof or key.kind == .invalid) return null;
            const value = lexer.next();
            if (value.kind == .eof or value.kind == .invalid or value.kind == .close) return null;
            if (key.kind != .text or value.kind != .text or !std.ascii.eqlIgnoreCase(key.bytes, "model")) continue;
            if (value.bytes.len == 0 or value.bytes[0] == '*') continue;
            try references.append(allocator, .{ .entity_index = current_entity, .value = value.bytes });
        }
    }
}

fn meaningfulEnd(bytes: []const u8) ?usize {
    const nul = std.mem.indexOfScalar(u8, bytes, 0) orelse return bytes.len;
    for (bytes[nul..]) |byte| {
        if (byte != 0 and !std.ascii.isWhitespace(byte)) return null;
    }
    return nul;
}

fn fail(summary: Summary, detail: []const u8) Summary {
    var failed = summary;
    failed.error_detail = detail;
    return failed;
}

const Lexer = struct {
    bytes: []const u8,
    cursor: usize = 0,

    fn next(self: *Lexer) Token {
        self.skipSpaceAndComments();
        if (self.cursor == self.bytes.len) return .{ .kind = .eof };

        const first = self.bytes[self.cursor];
        if (first == '{') {
            self.cursor += 1;
            return .{ .kind = .open, .bytes = self.bytes[self.cursor - 1 .. self.cursor] };
        }
        if (first == '}') {
            self.cursor += 1;
            return .{ .kind = .close, .bytes = self.bytes[self.cursor - 1 .. self.cursor] };
        }
        if (first == '"') return self.quoted();
        if (isSingleToken(first)) {
            self.cursor += 1;
            return .{ .kind = .text, .bytes = self.bytes[self.cursor - 1 .. self.cursor] };
        }

        const start = self.cursor;
        while (self.cursor < self.bytes.len) : (self.cursor += 1) {
            const byte = self.bytes[self.cursor];
            if (byte <= ' ' or isSingleToken(byte)) break;
        }
        const token = self.bytes[start..self.cursor];
        if (token.len == 0) return .{ .kind = .invalid };
        return .{ .kind = .text, .bytes = token };
    }

    fn quoted(self: *Lexer) Token {
        self.cursor += 1;
        const start = self.cursor;
        while (self.cursor < self.bytes.len and self.bytes[self.cursor] != '"') : (self.cursor += 1) {}
        if (self.cursor == self.bytes.len) return .{ .kind = .invalid };
        const token = self.bytes[start..self.cursor];
        self.cursor += 1;
        return .{ .kind = .text, .bytes = token };
    }

    fn skipSpaceAndComments(self: *Lexer) void {
        while (self.cursor < self.bytes.len) {
            if (self.bytes[self.cursor] <= ' ') {
                self.cursor += 1;
                continue;
            }
            if (self.bytes[self.cursor] == '/' and self.cursor + 1 < self.bytes.len and self.bytes[self.cursor + 1] == '/') {
                while (self.cursor < self.bytes.len and self.bytes[self.cursor] != '\n') self.cursor += 1;
                continue;
            }
            break;
        }
    }
};

fn isSingleToken(byte: u8) bool {
    return byte == ')' or byte == '(' or byte == '\'' or byte == ',';
}

test "GoldSrc entity lump parses quoted fields, comments, and NUL padding" {
    const bytes = "// map entities\n{\n\"classname\" \"worldspawn\"\n\"wad\" \"\\\\valve\\\\base.wad\"\n}\n{ \"classname\" \"light\" \"origin\" \"1 2 3\" }\x00\x00";
    const summary = inspect(bytes);
    try std.testing.expect(summary.error_detail == null);
    try std.testing.expectEqual(@as(usize, 2), summary.entity_count);
    try std.testing.expectEqual(@as(usize, 4), summary.key_value_count);
}

test "GoldSrc entity lump rejects unmatched braces and orphan fields" {
    try std.testing.expectEqualStrings(
        "BSP entity field key has no paired value",
        inspect("{ \"classname\" }").error_detail.?,
    );
    try std.testing.expectEqualStrings(
        "BSP entity ends before its closing brace",
        inspect("{ \"classname\" \"worldspawn\"").error_detail.?,
    );
    try std.testing.expectEqualStrings(
        "BSP entity lump has a token where an entity opening brace is required",
        inspect("}").error_detail.?,
    );
}

test "GoldSrc entity lump rejects data hidden after its first NUL" {
    try std.testing.expectEqualStrings(
        "BSP entity lump contains non-padding bytes after its NUL terminator",
        inspect("{ }\x00{ \"hidden\" \"data\" }").error_detail.?,
    );
}

test "GoldSrc entity parser retains worldspawn WAD metadata regardless of key order" {
    const summary = inspect("{ \"wad\" \"C:\\\\maps\\\\base.wad;\" \"classname\" \"worldspawn\" }");
    try std.testing.expectEqual(@as(usize, 1), summary.worldspawn_count);
    try std.testing.expectEqualStrings("C:\\\\maps\\\\base.wad;", summary.worldspawn_wad_value.?);
    try std.testing.expect(!summary.worldspawn_wad_conflict);

    const conflicting = inspect("{ \"classname\" \"worldspawn\" \"wad\" \"a.wad;\" \"wad\" \"b.wad;\" }");
    try std.testing.expect(conflicting.worldspawn_wad_conflict);
}

test "GoldSrc entity model references exclude inline brush models" {
    const entities = "{ \"classname\" \"worldspawn\" \"model\" \"*0\" } { \"classname\" \"cycler\" \"model\" \"models/rat.mdl\" } { \"classname\" \"env_sprite\" \"model\" \"sprites/glow01.spr\" }";
    const refs = (try collectModelReferences(std.testing.allocator, entities)).?;
    defer std.testing.allocator.free(refs);
    try std.testing.expectEqual(@as(usize, 2), refs.len);
    try std.testing.expectEqual(@as(usize, 1), refs[0].entity_index);
    try std.testing.expectEqualStrings("models/rat.mdl", refs[0].value);
    try std.testing.expectEqual(@as(usize, 2), refs[1].entity_index);
    try std.testing.expectEqualStrings("sprites/glow01.spr", refs[1].value);
}

test "GoldSrc entity model collection fails closed on malformed lumps" {
    try std.testing.expect((try collectModelReferences(std.testing.allocator, "{ \"model\" \"models/x.mdl\"")) == null);
}
