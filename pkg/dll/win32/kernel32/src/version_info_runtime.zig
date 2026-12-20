//! Kernel32 OSVERSIONINFOEX comparison rules.
//!
//! This is the version-check behavior for GetVersionEx/VerifyVersionInfo
//! callers. The host OS is not consulted; the guest sees Rosette's declared
//! Windows 10.0 compatibility profile.

pub const Field = struct {
    major: u64 = 0,
    minor: u64 = 0,
    build: u64 = 0,
    platform: u64 = 0,
    service_pack_major: u64 = 0,
    service_pack_minor: u64 = 0,
    suite_mask: u64 = 0,
    product_type: u64 = 0,
};

pub const current = Field{
    .major = 10,
    .minor = 0,
    .build = 22621,
    .platform = 2, // VER_PLATFORM_WIN32_NT
    .service_pack_major = 0,
    .service_pack_minor = 0,
    .suite_mask = 0x0100, // VER_SUITE_SINGLEUSERTS
    .product_type = 1, // VER_NT_WORKSTATION
};

pub const Result = enum { matches, old_version, invalid_parameter };

const VER_MINORVERSION: u32 = 0x0000_0001;
const VER_MAJORVERSION: u32 = 0x0000_0002;
const VER_BUILDNUMBER: u32 = 0x0000_0004;
const VER_PLATFORMID: u32 = 0x0000_0008;
const VER_SERVICEPACKMINOR: u32 = 0x0000_0010;
const VER_SERVICEPACKMAJOR: u32 = 0x0000_0020;
const VER_SUITENAME: u32 = 0x0000_0040;
const VER_PRODUCT_TYPE: u32 = 0x0000_0080;
const known_type_mask = VER_MINORVERSION | VER_MAJORVERSION | VER_BUILDNUMBER |
    VER_PLATFORMID | VER_SERVICEPACKMINOR | VER_SERVICEPACKMAJOR |
    VER_SUITENAME | VER_PRODUCT_TYPE;

/// Apply VerSetConditionMask to each defined OSVERSIONINFOEX member.
pub fn setConditionMask(initial: u64, type_mask: u32, condition: u8) u64 {
    var result = initial;
    inline for (0..8) |bit| {
        const flag = @as(u32, 1) << bit;
        if (type_mask & flag != 0) {
            const shift: u6 = @intCast(bit * 3);
            result = (result & ~(@as(u64, 0x7) << shift)) |
                (@as(u64, condition & 0x7) << shift);
        }
    }
    return result;
}

/// Compare the selected guest OSVERSIONINFOEX members with the virtual OS.
/// Major/minor/service-pack fields form one ordered version tuple: once an
/// earlier component differs and satisfies its comparison, later components
/// are not compared. Other selected fields are independent requirements.
pub fn verify(requested: Field, type_mask: u32, condition_mask: u64) Result {
    return verifyAgainst(requested, type_mask, condition_mask, current);
}

pub fn verifyAgainst(requested: Field, type_mask: u32, condition_mask: u64, actual_os: Field) Result {
    if (type_mask == 0 or type_mask & ~known_type_mask != 0) return .invalid_parameter;

    const version_fields = [_]struct { flag: u32, requested: u64, actual: u64 }{
        .{ .flag = VER_MAJORVERSION, .requested = requested.major, .actual = actual_os.major },
        .{ .flag = VER_MINORVERSION, .requested = requested.minor, .actual = actual_os.minor },
        .{ .flag = VER_SERVICEPACKMAJOR, .requested = requested.service_pack_major, .actual = actual_os.service_pack_major },
        .{ .flag = VER_SERVICEPACKMINOR, .requested = requested.service_pack_minor, .actual = actual_os.service_pack_minor },
    };
    for (version_fields) |field| {
        if (type_mask & field.flag == 0) continue;
        const condition = conditionFor(condition_mask, field.flag);
        if (!isNumericCondition(condition)) return .invalid_parameter;
        if (field.actual == field.requested) continue;
        if (!numericCondition(field.actual, field.requested, condition)) return .old_version;
        // Windows orders these four components hierarchically. A greater
        // major version, for example, succeeds without comparing a lower
        // minor version against the request.
        break;
    }

    const independent = [_]struct { flag: u32, requested: u64, actual: u64 }{
        .{ .flag = VER_BUILDNUMBER, .requested = requested.build, .actual = actual_os.build },
        .{ .flag = VER_PLATFORMID, .requested = requested.platform, .actual = actual_os.platform },
        .{ .flag = VER_SUITENAME, .requested = requested.suite_mask, .actual = actual_os.suite_mask },
        .{ .flag = VER_PRODUCT_TYPE, .requested = requested.product_type, .actual = actual_os.product_type },
    };
    for (independent) |field| {
        if (type_mask & field.flag == 0) continue;
        const condition = conditionFor(condition_mask, field.flag);
        if (field.flag == VER_SUITENAME) {
            if (condition == 6) {
                if (field.actual & field.requested != field.requested) return .old_version;
            } else if (condition == 7) {
                if (field.actual & field.requested == 0) return .old_version;
            } else return .invalid_parameter;
        } else {
            if (!isNumericCondition(condition)) return .invalid_parameter;
            if (!numericCondition(field.actual, field.requested, condition)) return .old_version;
        }
    }
    return .matches;
}

fn conditionFor(condition_mask: u64, flag: u32) u8 {
    const index: u6 = @intCast(@ctz(flag));
    return @truncate((condition_mask >> (index * 3)) & 0x7);
}

fn isNumericCondition(condition: u8) bool {
    return condition >= 1 and condition <= 5;
}

fn numericCondition(actual: u64, requested: u64, condition: u8) bool {
    return switch (condition) {
        1 => actual == requested, // VER_EQUAL
        2 => actual > requested, // VER_GREATER
        3 => actual >= requested, // VER_GREATER_EQUAL
        4 => actual < requested, // VER_LESS
        5 => actual <= requested, // VER_LESS_EQUAL
        else => false,
    };
}

test "Windows 10 satisfies the XP SP2-or-later version tuple" {
    const mask = setConditionMask(0, 0x33, 3); // major/minor/SP major/minor >=
    const result = verify(.{
        .major = 5,
        .minor = 1,
        .service_pack_major = 2,
        .service_pack_minor = 0,
    }, 0x33, mask);
    try @import("std").testing.expectEqual(Result.matches, result);
}

test "version tuple compares lower components only when earlier ones match" {
    const mask = setConditionMask(0, 0x33, 3);
    try @import("std").testing.expectEqual(Result.old_version, verifyAgainst(.{
        .major = 5,
        .minor = 1,
        .service_pack_major = 2,
        .service_pack_minor = 0,
    }, 0x33, mask, .{ .major = 5, .minor = 0, .service_pack_major = 3, .service_pack_minor = 0 }));
}

test "suite mask AND requires all bits while OR requires any bit" {
    const and_mask = setConditionMask(0, VER_SUITENAME, 6);
    const or_mask = setConditionMask(0, VER_SUITENAME, 7);
    const required = Field{ .suite_mask = 0x0101 };
    try @import("std").testing.expectEqual(Result.old_version, verify(required, VER_SUITENAME, and_mask));
    try @import("std").testing.expectEqual(Result.matches, verify(.{ .suite_mask = 0x0101 }, VER_SUITENAME, or_mask));
}

test "unsupported flags and unset conditions are rejected" {
    try @import("std").testing.expectEqual(Result.invalid_parameter, verify(.{}, 0, 0));
    try @import("std").testing.expectEqual(Result.invalid_parameter, verify(.{}, VER_MAJORVERSION, 0));
    try @import("std").testing.expectEqual(Result.invalid_parameter, verify(.{}, 0x100, 0));
}
