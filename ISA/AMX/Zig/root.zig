//! Typed AMX schema registry; records are reverse-engineered and non-executing.

const std = @import("std");
pub const decoder = @import("experimental_decoder.zig");

pub const Instruction = struct { name: []const u8, family: []const u8, opcode: u5, source: []const u8, form_count: usize };

pub const i_set = @import("SET.zig");
pub const i_clr = @import("CLR.zig");
pub const i_ldx = @import("LDX.zig");
pub const i_ldy = @import("LDY.zig");
pub const i_stx = @import("STX.zig");
pub const i_sty = @import("STY.zig");
pub const i_ldz = @import("LDZ.zig");
pub const i_stz = @import("STZ.zig");
pub const i_ldzi = @import("LDZI.zig");
pub const i_stzi = @import("STZI.zig");
pub const i_fma64 = @import("FMA64.zig");
pub const i_fms64 = @import("FMS64.zig");
pub const i_fma32 = @import("FMA32.zig");
pub const i_fms32 = @import("FMS32.zig");
pub const i_fma16 = @import("FMA16.zig");
pub const i_fms16 = @import("FMS16.zig");
pub const i_mac16 = @import("MAC16.zig");
pub const i_vecint = @import("VECINT.zig");
pub const i_vecfp = @import("VECFP.zig");
pub const i_matint = @import("MATINT.zig");
pub const i_matfp = @import("MATFP.zig");
pub const i_extrx = @import("EXTRX.zig");
pub const i_extry = @import("EXTRY.zig");
pub const i_extrh = @import("EXTRH.zig");
pub const i_extrv = @import("EXTRV.zig");
pub const i_genlut = @import("GENLUT.zig");

pub const instructions = [_]Instruction{
    .{ .name = i_set.name, .family = i_set.family, .opcode = i_set.opcode, .source = i_set.source, .form_count = i_set.form_count },
    .{ .name = i_clr.name, .family = i_clr.family, .opcode = i_clr.opcode, .source = i_clr.source, .form_count = i_clr.form_count },
    .{ .name = i_ldx.name, .family = i_ldx.family, .opcode = i_ldx.opcode, .source = i_ldx.source, .form_count = i_ldx.form_count },
    .{ .name = i_ldy.name, .family = i_ldy.family, .opcode = i_ldy.opcode, .source = i_ldy.source, .form_count = i_ldy.form_count },
    .{ .name = i_stx.name, .family = i_stx.family, .opcode = i_stx.opcode, .source = i_stx.source, .form_count = i_stx.form_count },
    .{ .name = i_sty.name, .family = i_sty.family, .opcode = i_sty.opcode, .source = i_sty.source, .form_count = i_sty.form_count },
    .{ .name = i_ldz.name, .family = i_ldz.family, .opcode = i_ldz.opcode, .source = i_ldz.source, .form_count = i_ldz.form_count },
    .{ .name = i_stz.name, .family = i_stz.family, .opcode = i_stz.opcode, .source = i_stz.source, .form_count = i_stz.form_count },
    .{ .name = i_ldzi.name, .family = i_ldzi.family, .opcode = i_ldzi.opcode, .source = i_ldzi.source, .form_count = i_ldzi.form_count },
    .{ .name = i_stzi.name, .family = i_stzi.family, .opcode = i_stzi.opcode, .source = i_stzi.source, .form_count = i_stzi.form_count },
    .{ .name = i_fma64.name, .family = i_fma64.family, .opcode = i_fma64.opcode, .source = i_fma64.source, .form_count = i_fma64.form_count },
    .{ .name = i_fms64.name, .family = i_fms64.family, .opcode = i_fms64.opcode, .source = i_fms64.source, .form_count = i_fms64.form_count },
    .{ .name = i_fma32.name, .family = i_fma32.family, .opcode = i_fma32.opcode, .source = i_fma32.source, .form_count = i_fma32.form_count },
    .{ .name = i_fms32.name, .family = i_fms32.family, .opcode = i_fms32.opcode, .source = i_fms32.source, .form_count = i_fms32.form_count },
    .{ .name = i_fma16.name, .family = i_fma16.family, .opcode = i_fma16.opcode, .source = i_fma16.source, .form_count = i_fma16.form_count },
    .{ .name = i_fms16.name, .family = i_fms16.family, .opcode = i_fms16.opcode, .source = i_fms16.source, .form_count = i_fms16.form_count },
    .{ .name = i_mac16.name, .family = i_mac16.family, .opcode = i_mac16.opcode, .source = i_mac16.source, .form_count = i_mac16.form_count },
    .{ .name = i_vecint.name, .family = i_vecint.family, .opcode = i_vecint.opcode, .source = i_vecint.source, .form_count = i_vecint.form_count },
    .{ .name = i_vecfp.name, .family = i_vecfp.family, .opcode = i_vecfp.opcode, .source = i_vecfp.source, .form_count = i_vecfp.form_count },
    .{ .name = i_matint.name, .family = i_matint.family, .opcode = i_matint.opcode, .source = i_matint.source, .form_count = i_matint.form_count },
    .{ .name = i_matfp.name, .family = i_matfp.family, .opcode = i_matfp.opcode, .source = i_matfp.source, .form_count = i_matfp.form_count },
    .{ .name = i_extrx.name, .family = i_extrx.family, .opcode = i_extrx.opcode, .source = i_extrx.source, .form_count = i_extrx.form_count },
    .{ .name = i_extry.name, .family = i_extry.family, .opcode = i_extry.opcode, .source = i_extry.source, .form_count = i_extry.form_count },
    .{ .name = i_extrh.name, .family = i_extrh.family, .opcode = i_extrh.opcode, .source = i_extrh.source, .form_count = i_extrh.form_count },
    .{ .name = i_extrv.name, .family = i_extrv.family, .opcode = i_extrv.opcode, .source = i_extrv.source, .form_count = i_extrv.form_count },
    .{ .name = i_genlut.name, .family = i_genlut.family, .opcode = i_genlut.opcode, .source = i_genlut.source, .form_count = i_genlut.form_count },
};

pub const unique_opcode_count: usize = 23;
pub const mnemonic_contract_count: usize = 26;
pub const instruction_form_count: usize = 99;

test "AMX registry mirrors all detailed contracts and mode forms" {
    try std.testing.expectEqual(mnemonic_contract_count, instructions.len);
    var forms: usize = 0;
    for (instructions) |instruction| {
        try std.testing.expect(instruction.source.len > 1000);
        try std.testing.expect(instruction.form_count > 0);
        forms += instruction.form_count;
    }
    try std.testing.expectEqual(instruction_form_count, forms);
}
