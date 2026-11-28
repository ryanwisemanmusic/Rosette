//! Test root for the standalone bounded asset-format validators used by the
//! offline Mach-O compatibility audit.

const std = @import("std");
const asset_formats = @import("asset_formats.zig");
const goldsrc_bsp = @import("goldsrc_bsp.zig");
const goldsrc_entities = @import("goldsrc_entities.zig");
const goldsrc_mdl = @import("goldsrc_mdl.zig");
const goldsrc_nod = @import("goldsrc_nod.zig");
const goldsrc_wad = @import("goldsrc_wad.zig");
const goldsrc_resources = @import("goldsrc_resources.zig");
const goldsrc_sprite_manifest = @import("goldsrc_sprite_manifest.zig");

test {
    std.testing.refAllDecls(asset_formats);
    std.testing.refAllDecls(goldsrc_bsp);
    std.testing.refAllDecls(goldsrc_entities);
    std.testing.refAllDecls(goldsrc_mdl);
    std.testing.refAllDecls(goldsrc_nod);
    std.testing.refAllDecls(goldsrc_wad);
    std.testing.refAllDecls(goldsrc_resources);
    std.testing.refAllDecls(goldsrc_sprite_manifest);
}
