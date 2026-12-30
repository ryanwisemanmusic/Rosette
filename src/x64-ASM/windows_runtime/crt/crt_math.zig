//! Scalar CRT floating-point imports. Host computation is exact for these
//! pure operations; all register and return-address effects remain delegated
//! through the Rosette Windows ABI adapter.
const std = @import("std");

/// Select CPU and thread-local import state from a bound Windows guest
/// execution context when one is active, while preserving the standalone
/// state shape used by the generic runtime helpers and tests.
fn guestStateField(state: anytype, comptime field: []const u8) *@FieldType(@TypeOf(state.*), field) {
    const State = @TypeOf(state.*);
    if (comptime @hasDecl(State, "windowsGuestContextField")) {
        return state.windowsGuestContextField(field);
    }
    return &@field(state.*, field);
}

// ---------------------------------------------------------------------------
// The C runtime's floating-point surface.
//
// These are the most dangerous names in the whole import table, and the least
// obviously so. A refused Win32 call tells the guest it failed; a maths
// function that returns the wrong number is indistinguishable from one that
// returned the right one, and the guest carries the answer forward into a
// matrix, a timing calculation or a shader constant. Twenty-two of them were
// falling through to the ABI fallback, which hands back a zero - a perfectly
// plausible value for `sin`, `atan` or `log10` and a completely wrong one.
//
// Every one is a pure function the host computes exactly, so there is no
// modelling decision here at all: the only reason they were missing is that
// nobody had written them down.
//
// Microsoft x64 passes the first four floating-point arguments in xmm0..xmm3
// and returns in xmm0. Integer and floating arguments share the four
// positions, so `scalbn(double, int)` takes its double in xmm0 and its int in
// edx - the second *slot*, not the second integer register.

fn guestDouble(state: anytype, slot: usize) f64 {
    return @bitCast(std.mem.readInt(u64, guestStateField(state, "xmm").*[slot][0..8], .little));
}

fn guestFloat(state: anytype, slot: usize) f32 {
    return @bitCast(std.mem.readInt(u32, guestStateField(state, "xmm").*[slot][0..4], .little));
}

pub fn returnGuestDouble(state: anytype, value: f64) void {
    // Only the low quadword is the result; the rest of the register is
    // architecturally undefined on return, and zeroing it keeps a later
    // vector read from seeing whatever the last call left there.
    @memset(guestStateField(state, "xmm").*[0][0..], 0);
    std.mem.writeInt(u64, guestStateField(state, "xmm").*[0][0..8], @bitCast(value), .little);
}

fn returnGuestFloat(state: anytype, value: f32) void {
    @memset(guestStateField(state, "xmm").*[0][0..], 0);
    std.mem.writeInt(u32, guestStateField(state, "xmm").*[0][0..4], @bitCast(value), .little);
}

/// Shared exact implementation for ordinary dispatch and the parallel lane.
pub fn tryExp2(comptime host: type, state: anytype, name: []const u8, direct_return_rip: ?u64) bool {
    if (std.mem.eql(u8, name, "exp2")) {
        returnGuestDouble(state, std.math.exp2(guestDouble(state, 0)));
        guestStateField(state, "windows_last_error").* = 0;
        host.completeCall(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "exp2f")) {
        returnGuestFloat(state, std.math.exp2(guestFloat(state, 0)));
        host.completeCall(state, direct_return_rip);
        return true;
    }
    return false;
}

pub fn tryLog10(comptime host: type, state: anytype, name: []const u8, direct_return_rip: ?u64) bool {
    if (std.mem.eql(u8, name, "log10f")) {
        returnGuestFloat(state, std.math.log10(guestFloat(state, 0)));
    } else if (std.mem.eql(u8, name, "log10")) {
        returnGuestDouble(state, std.math.log10(guestDouble(state, 0)));
    } else return false;
    guestStateField(state, "windows_last_error").* = 0;
    host.completeCall(state, direct_return_rip);
    return true;
}

pub fn tryLog2(comptime host: type, state: anytype, name: []const u8, direct_return_rip: ?u64) bool {
    if (!std.mem.eql(u8, name, "log2f")) return false;
    returnGuestFloat(state, std.math.log2(guestFloat(state, 0)));
    host.completeCall(state, direct_return_rip);
    return true;
}

/// The C runtime maths functions Rosette computes exactly.
///
/// Returns false for a name this does not own, so the caller carries on down
/// its chain.
pub fn tryFunction(comptime host: type, state: anytype, name: []const u8, direct_return_rip: ?u64) bool {
    if (tryExp2(host, state, name, direct_return_rip) or tryLog10(host, state, name, direct_return_rip) or tryLog2(host, state, name, direct_return_rip)) return true;

    if (std.mem.eql(u8, name, "atan2f")) {
        // `float atan2f(float y, float x)` receives its two arguments in the
        // low lanes of XMM0 and XMM1 under the Microsoft x64 ABI.
        returnGuestFloat(state, std.math.atan2(guestFloat(state, 0), guestFloat(state, 1)));
        host.completeCall(state, direct_return_rip);
        return true;
    }

    // The supplied OpenTyrian PE imports both CRT precisions. Keep float
    // results in XMM0's low lane and preserve the same Microsoft x64 ABI path
    // as the existing double implementations.
    if (std.mem.eql(u8, name, "atanf") or std.mem.eql(u8, name, "cosf") or
        std.mem.eql(u8, name, "roundf") or std.mem.eql(u8, name, "sinf") or
        std.mem.eql(u8, name, "sqrtf") or std.mem.eql(u8, name, "tanf"))
    {
        const value = guestFloat(state, 0);
        const result: f32 = if (std.mem.eql(u8, name, "atanf"))
            std.math.atan(value)
        else if (std.mem.eql(u8, name, "cosf"))
            std.math.cos(value)
        else if (std.mem.eql(u8, name, "roundf"))
            std.math.round(value)
        else if (std.mem.eql(u8, name, "sinf"))
            std.math.sin(value)
        else if (std.mem.eql(u8, name, "tanf"))
            std.math.tan(value)
        else
            @sqrt(value);
        returnGuestFloat(state, result);
        host.completeCall(state, direct_return_rip);
        return true;
    }

    if (std.mem.eql(u8, name, "sin")) {
        returnGuestDouble(state, std.math.sin(guestDouble(state, 0)));
        host.completeCall(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "tan")) {
        returnGuestDouble(state, std.math.tan(guestDouble(state, 0)));
        host.completeCall(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "pow")) {
        returnGuestDouble(state, std.math.pow(f64, guestDouble(state, 0), guestDouble(state, 1)));
        host.completeCall(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "powf")) {
        returnGuestFloat(state, std.math.pow(f32, guestFloat(state, 0), guestFloat(state, 1)));
        host.completeCall(state, direct_return_rip);
        return true;
    }
    const Unary = struct { name: []const u8, apply: *const fn (f64) f64 };
    const unary = [_]Unary{
        .{ .name = "acos", .apply = struct {
            fn f(x: f64) f64 {
                return std.math.acos(x);
            }
        }.f },
        .{ .name = "asin", .apply = struct {
            fn f(x: f64) f64 {
                return std.math.asin(x);
            }
        }.f },
        .{ .name = "atan", .apply = struct {
            fn f(x: f64) f64 {
                return std.math.atan(x);
            }
        }.f },
        .{ .name = "cbrt", .apply = struct {
            fn f(x: f64) f64 {
                return std.math.cbrt(x);
            }
        }.f },
        .{ .name = "cosh", .apply = struct {
            fn f(x: f64) f64 {
                return std.math.cosh(x);
            }
        }.f },
        .{ .name = "sinh", .apply = struct {
            fn f(x: f64) f64 {
                return std.math.sinh(x);
            }
        }.f },
        .{ .name = "tan", .apply = struct {
            fn f(x: f64) f64 {
                return std.math.tan(x);
            }
        }.f },
        .{ .name = "tanh", .apply = struct {
            fn f(x: f64) f64 {
                return std.math.tanh(x);
            }
        }.f },
    };
    for (unary) |entry| {
        if (!std.mem.eql(u8, name, entry.name)) continue;
        returnGuestDouble(state, entry.apply(guestDouble(state, 0)));
        guestStateField(state, "windows_last_error").* = 0;
        host.completeCall(state, direct_return_rip);
        return true;
    }

    if (std.mem.eql(u8, name, "hypot") or std.mem.eql(u8, name, "_hypot")) {
        // std.math.hypot avoids the overflow that a naive sqrt(x*x + y*y)
        // produces for large operands, which is the whole reason the C
        // library exposes it separately from sqrt.
        returnGuestDouble(state, std.math.hypot(guestDouble(state, 0), guestDouble(state, 1)));
        host.completeCall(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "nextafter")) {
        const from = guestDouble(state, 0);
        const toward = guestDouble(state, 1);
        returnGuestDouble(state, nextAfterDouble(from, toward));
        host.completeCall(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "_copysign") or std.mem.eql(u8, name, "copysign")) {
        returnGuestDouble(state, std.math.copysign(guestDouble(state, 0), guestDouble(state, 1)));
        host.completeCall(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "scalbn") or std.mem.eql(u8, name, "_scalb") or
        std.mem.eql(u8, name, "ldexp"))
    {
        // The exponent is an int in the *second argument slot*, which for a
        // call whose first argument is a double means edx.
        const exponent: i32 = @bitCast(@as(u32, @truncate(guestStateField(state, "regs").*.rdx)));
        returnGuestDouble(state, std.math.ldexp(guestDouble(state, 0), exponent));
        host.completeCall(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "frexp")) {
        // `double frexp(double value, int *exp)`: the significand comes back
        // in xmm0 and the exponent is written through the pointer. Dropping
        // the store leaves the caller reading its own uninitialised stack.
        const value = guestDouble(state, 0);
        const parts = std.math.frexp(value);
        const exponent_out = guestStateField(state, "regs").*.rdx;
        if (exponent_out != 0 and state.guestMemory(exponent_out, 4) != null) {
            state.write32(exponent_out, @bitCast(@as(i32, @intCast(parts.exponent))));
        }
        returnGuestDouble(state, parts.significand);
        host.completeCall(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "_finite")) {
        const value = guestDouble(state, 0);
        guestStateField(state, "regs").*.rax = if (std.math.isFinite(value)) 1 else 0;
        host.completeCall(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "_isnan")) {
        guestStateField(state, "regs").*.rax = if (std.math.isNan(guestDouble(state, 0))) 1 else 0;
        host.completeCall(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "lrintf")) {
        guestStateField(state, "regs").*.rax = @bitCast(host.roundToI64(state, @floatCast(guestFloat(state, 0))));
        host.completeCall(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "nanf")) {
        // `float nanf(const char *tag)`. The tag selects a payload; every
        // caller in practice passes "" and wants a quiet NaN.
        returnGuestFloat(state, std.math.nan(f32));
        host.completeCall(state, direct_return_rip);
        return true;
    }
    if (std.mem.eql(u8, name, "__setusermatherr")) {
        // Installs a callback the CRT invokes on a domain error. Rosette
        // computes with IEEE semantics and raises none, so there is nothing
        // to call back; accepting the registration is the honest answer,
        // because refusing it would make the CRT think it cannot report.
        host.returnZeroCall(state, direct_return_rip);
        return true;
    }
    return false;
}

/// The next representable double from `from` toward `toward`.
///
/// Written out rather than reached for in std, because the edge cases are the
/// only reason a caller uses this function: equal operands return the target
/// unchanged, a NaN on either side propagates, and stepping away from zero
/// must cross into the smallest subnormal rather than skipping it.
pub fn nextAfterDouble(from: f64, toward: f64) f64 {
    if (std.math.isNan(from) or std.math.isNan(toward)) return std.math.nan(f64);
    if (from == toward) return toward;
    if (from == 0.0) {
        const smallest: f64 = @bitCast(@as(u64, 1));
        return if (toward > 0.0) smallest else -smallest;
    }
    var bits: u64 = @bitCast(from);
    // Away from zero increments the magnitude; toward zero decrements it.
    if ((toward > from) == (from > 0.0)) bits += 1 else bits -= 1;
    return @bitCast(bits);
}

test "nextafter preserves equal values and steps from zero" {
    const positive_zero_step = nextAfterDouble(0.0, 1.0);
    const negative_zero_step = nextAfterDouble(0.0, -1.0);
    try std.testing.expectEqual(@as(u64, 1), @as(u64, @bitCast(positive_zero_step)));
    try std.testing.expectEqual(@as(u64, 0x8000_0000_0000_0001), @as(u64, @bitCast(negative_zero_step)));
    try std.testing.expectEqual(@as(f64, 1.0), nextAfterDouble(1.0, 1.0));
}

test "nextafter advances one representable value in either direction" {
    const above_one = nextAfterDouble(1.0, 2.0);
    const below_one = nextAfterDouble(1.0, 0.0);
    try std.testing.expect(above_one > 1.0);
    try std.testing.expect(below_one < 1.0);
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 1.0))) + 1, @as(u64, @bitCast(above_one)));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 1.0))) - 1, @as(u64, @bitCast(below_one)));
}

test "nextafter propagates NaN" {
    const result = nextAfterDouble(std.math.nan(f64), 0.0);
    try std.testing.expect(std.math.isNan(result));
}

test "atan2f uses both Microsoft x64 floating argument slots and returns in XMM0" {
    const TestState = struct {
        xmm: [16][16]u8 = [_][16]u8{[_]u8{0} ** 16} ** 16,
        regs: struct { rax: u64 = 0, rdx: u64 = 0 } = .{},
        windows_last_error: u32 = 0,
        completed_return_rip: ?u64 = null,

        fn setFloat(self: *@This(), slot: usize, value: f32) void {
            std.mem.writeInt(u32, self.xmm[slot][0..4], @bitCast(value), .little);
        }

        fn getFloat(self: *@This(), slot: usize) f32 {
            return @bitCast(std.mem.readInt(u32, self.xmm[slot][0..4], .little));
        }

        fn guestMemory(_: *@This(), _: u64, _: usize) ?[]u8 {
            return null;
        }

        fn write32(_: *@This(), _: u64, _: u32) void {}
    };
    const TestHost = struct {
        fn completeCall(state: anytype, return_rip: ?u64) void {
            state.completed_return_rip = return_rip;
        }

        fn returnZeroCall(state: anytype, return_rip: ?u64) void {
            state.regs.rax = 0;
            completeCall(state, return_rip);
        }

        fn roundToI64(_: anytype, value: f64) i64 {
            return @intFromFloat(value);
        }
    };

    const cases = .{
        .{ .y = @as(f32, 1.0), .x = @as(f32, 1.0), .expected = @as(f32, std.math.pi) / 4.0 },
        .{ .y = @as(f32, 1.0), .x = @as(f32, -1.0), .expected = 3.0 * @as(f32, std.math.pi) / 4.0 },
        .{ .y = @as(f32, -1.0), .x = @as(f32, -1.0), .expected = -3.0 * @as(f32, std.math.pi) / 4.0 },
        .{ .y = @as(f32, -1.0), .x = @as(f32, 1.0), .expected = -@as(f32, std.math.pi) / 4.0 },
    };

    inline for (cases) |test_case| {
        var state = TestState{};
        state.setFloat(0, test_case.y);
        state.setFloat(1, test_case.x);
        try std.testing.expect(tryFunction(TestHost, &state, "atan2f", 0x1234));
        try std.testing.expectApproxEqAbs(test_case.expected, state.getFloat(0), 1e-6);
        try std.testing.expectEqual(@as(?u64, 0x1234), state.completed_return_rip);
        try std.testing.expectEqual(@as(u32, 0), state.windows_last_error);
        try std.testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, state.xmm[0][4..12], .little));
    }
}

test "log10 and log10f preserve their Microsoft x64 return widths" {
    const TestState = struct {
        xmm: [16][16]u8 = [_][16]u8{[_]u8{0} ** 16} ** 16,
        windows_last_error: u32 = 17,
        completed_return_rip: ?u64 = null,

        fn setFloat(self: *@This(), value: f32) void {
            std.mem.writeInt(u32, self.xmm[0][0..4], @bitCast(value), .little);
        }

        fn setDouble(self: *@This(), value: f64) void {
            std.mem.writeInt(u64, self.xmm[0][0..8], @bitCast(value), .little);
        }

        fn getFloat(self: *@This()) f32 {
            return @bitCast(std.mem.readInt(u32, self.xmm[0][0..4], .little));
        }

        fn getDouble(self: *@This()) f64 {
            return @bitCast(std.mem.readInt(u64, self.xmm[0][0..8], .little));
        }
    };
    const TestHost = struct {
        fn completeCall(state: anytype, return_rip: ?u64) void {
            state.completed_return_rip = return_rip;
        }
    };

    var float_state = TestState{};
    float_state.setFloat(100.0);
    try std.testing.expect(tryLog10(TestHost, &float_state, "log10f", 0x1234));
    try std.testing.expectEqual(@as(f32, 2.0), float_state.getFloat());
    try std.testing.expectEqual(@as(u32, 0), float_state.windows_last_error);
    try std.testing.expectEqual(@as(?u64, 0x1234), float_state.completed_return_rip);
    try std.testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, float_state.xmm[0][4..12], .little));

    var double_state = TestState{};
    double_state.setDouble(1000.0);
    try std.testing.expect(tryLog10(TestHost, &double_state, "log10", 0x5678));
    try std.testing.expectEqual(@as(f64, 3.0), double_state.getDouble());
    try std.testing.expectEqual(@as(u32, 0), double_state.windows_last_error);
    try std.testing.expectEqual(@as(?u64, 0x5678), double_state.completed_return_rip);
}
