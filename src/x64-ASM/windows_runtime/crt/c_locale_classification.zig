//! The C-locale classification shared by ordinary and parallel CRT dispatch.
const std = @import("std");

pub const c_locale_wctype_upper: u64 = 0x01;

pub const c_locale_wctype_lower: u64 = 0x02;

pub const c_locale_wctype_digit: u64 = 0x04;

pub const c_locale_wctype_space: u64 = 0x08;

pub const c_locale_wctype_punct: u64 = 0x10;

pub const c_locale_wctype_cntrl: u64 = 0x20;

pub const c_locale_wctype_blank: u64 = 0x40;

pub const c_locale_wctype_xdigit: u64 = 0x80;

pub const c_locale_wctype_alpha: u64 = 0x103;

pub const c_locale_wctype_alnum: u64 = c_locale_wctype_alpha | c_locale_wctype_digit;

pub const c_locale_wctype_graph: u64 = c_locale_wctype_punct | c_locale_wctype_alnum;

pub const c_locale_wctype_print: u64 = c_locale_wctype_blank | c_locale_wctype_graph;

pub fn cLocaleWctypeDescriptor(property: []const u8) u64 {
    if (std.mem.eql(u8, property, "alnum")) return c_locale_wctype_alnum;
    if (std.mem.eql(u8, property, "alpha")) return c_locale_wctype_alpha;
    if (std.mem.eql(u8, property, "blank")) return c_locale_wctype_blank;
    if (std.mem.eql(u8, property, "cntrl")) return c_locale_wctype_cntrl;
    if (std.mem.eql(u8, property, "digit")) return c_locale_wctype_digit;
    if (std.mem.eql(u8, property, "graph")) return c_locale_wctype_graph;
    if (std.mem.eql(u8, property, "lower")) return c_locale_wctype_lower;
    if (std.mem.eql(u8, property, "print")) return c_locale_wctype_print;
    if (std.mem.eql(u8, property, "punct")) return c_locale_wctype_punct;
    if (std.mem.eql(u8, property, "space")) return c_locale_wctype_space;
    if (std.mem.eql(u8, property, "upper")) return c_locale_wctype_upper;
    if (std.mem.eql(u8, property, "xdigit")) return c_locale_wctype_xdigit;
    return 0;
}

pub fn cLocaleIsWideClass(value: u64, descriptor: u64) bool {
    if (value > 0x7f) return false;
    const character: u8 = @intCast(value);
    const alpha = (character >= 'A' and character <= 'Z') or (character >= 'a' and character <= 'z');
    const digit = character >= '0' and character <= '9';
    const lower = character >= 'a' and character <= 'z';
    const upper = character >= 'A' and character <= 'Z';
    const space = character == ' ' or (character >= '\t' and character <= '\r');
    const graph = character >= 0x21 and character <= 0x7e;
    var classification: u64 = 0;
    if (upper) classification |= c_locale_wctype_upper;
    if (lower) classification |= c_locale_wctype_lower;
    if (alpha) classification |= 0x100;
    if (digit) classification |= c_locale_wctype_digit;
    if (space) classification |= c_locale_wctype_space;
    if (character == ' ' or character == '\t') classification |= c_locale_wctype_blank;
    if (graph and !(alpha or digit)) classification |= c_locale_wctype_punct;
    if (character < 0x20 or character == 0x7f) classification |= c_locale_wctype_cntrl;
    if (digit or (character >= 'A' and character <= 'F') or (character >= 'a' and character <= 'f')) {
        classification |= c_locale_wctype_xdigit;
    }
    return (classification & descriptor) != 0;
}
