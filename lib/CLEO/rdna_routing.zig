//! CLEO routing for RDNA (GFX10.1 and GFX10.3) records.
//!
//! `generated.routes` preserves the backend named by each ISA mapping contract. That
//! value is a lowering plan, not a runtime dispatch claim. `runtimeBackend` chooses an
//! implemented four-lane host path, and `execute` refuses records without semantic
//! coverage. Elementwise wave operations use NEON-sized chunks; the experimental AMX
//! plans remain non-executable until a measured tile mapping proves the same semantics.

const std = @import("std");
pub const generated = @import("rdna_routes.zig");
pub const executor = @import("cleo_rdna_executor");

pub const Route = generated.Route;
pub const Backend = generated.Backend;
pub const RuntimeBackend = executor.RuntimeBackend;

/// Finds the route for one record. `family` disambiguates records that share a name
/// (V_NOP is both a VOP1 and a VOP3A record).
pub fn find(profile: []const u8, family: []const u8, name: []const u8) ?Route {
    for (generated.routes) |route| {
        if (std.mem.eql(u8, route.profile, profile) and
            std.mem.eql(u8, route.family, family) and
            std.mem.eql(u8, route.name, name))
        {
            return route;
        }
    }
    return null;
}

/// Counts routes planned for one backend.
pub fn countBackend(backend: Backend) usize {
    var count: usize = 0;
    for (generated.routes) |route| {
        if (route.backend == backend) count += 1;
    }
    return count;
}

/// True only when CLEO has a value-level executor for this exact source record.
pub fn isExecutable(route: Route) bool {
    return executor.supports(route.profile, route.family, route.name);
}

/// Selects the current runtime backend independently of the contract's symbolic plan.
/// NEON-sized SIMD is selected for lane-wise operations; AMX remains a candidate for
/// future tile-shaped work and is never selected without an executor.
pub fn runtimeBackend(route: Route) RuntimeBackend {
    if (!isExecutable(route)) return .unsupported;
    return executor.nativeBackend();
}

/// Executes one supported route. Unsupported source records return
/// `error.UnsupportedInstruction` and remain on the caller's compatibility path.
pub fn execute(route: Route, inputs: executor.Inputs) !executor.Wave {
    if (!isExecutable(route)) return error.UnsupportedInstruction;
    return executor.executeRecord(route.profile, route.family, route.name, inputs);
}

test "every RDNA1 and RDNA2 record has exactly one route" {
    try std.testing.expectEqual(@as(usize, 306), generated.routes.len);
}

test "symbolic AMX mappings do not become runtime dispatch claims" {
    try std.testing.expectEqual(@as(usize, 5), countBackend(.amx));
    const add = find("gfx10_1", "VOP2", "V_ADD_F32") orelse return error.MissingRoute;
    try std.testing.expectEqual(Backend.amx, add.backend);
    try std.testing.expectEqualStrings("ADD", add.rdna_type);
    try std.testing.expect(isExecutable(add));
    try std.testing.expectEqual(executor.nativeBackend(), runtimeBackend(add));
}

test "V_NOP resolves to its VOP1 and VOP3A records separately" {
    const vop1 = find("gfx10_1", "VOP1", "V_NOP") orelse return error.MissingRoute;
    const vop3a = find("gfx10_1", "VOP3A", "V_NOP") orelse return error.MissingRoute;
    try std.testing.expectEqualStrings("NOP", vop1.rdna_type);
    try std.testing.expectEqualStrings("NOP", vop3a.rdna_type);
}

test "every source record is either lane-implemented or explicitly deferred" {
    var executable_count: usize = 0;
    for (generated.routes) |route| {
        const executable = executor.supports(route.profile, route.family, route.name);
        try std.testing.expectEqual(executable, isExecutable(route));
        if (executable) {
            executable_count += 1;
            try std.testing.expect(runtimeBackend(route) != .unsupported);
        } else {
            try std.testing.expectEqual(RuntimeBackend.unsupported, runtimeBackend(route));
        }
    }
    try std.testing.expectEqual(@as(usize, 14), executable_count);
}

test "route dispatch executes the matched exact record" {
    const route = find("gfx10_1", "VOP2", "V_XOR_B32") orelse return error.MissingRoute;
    var src0 = executor.Wave{ .size = .wave32 };
    var src1 = executor.Wave{ .size = .wave32 };
    for (0..32) |lane| {
        src0.lanes[lane] = 0xf0f0_0000 | @as(u32, @intCast(lane));
        src1.lanes[lane] = 0x00ff_ffff;
    }
    const output = try execute(route, .{
        .src0 = src0,
        .src1 = src1,
        .src2 = .{ .size = .wave32 },
        .passthrough = .{ .size = .wave32 },
        .exec_mask = 0xffff_ffff,
    });
    for (0..32) |lane| try std.testing.expectEqual(src0.lanes[lane] ^ src1.lanes[lane], output.lanes[lane]);
}
