//! Narrow GFX10.1 MIMG-to-MSL instruction emission.
//!
//! This emits one operation into a caller-owned graphics-stage body. It only
//! accepts the plain 2D sample, explicit-level-zero sample, and typed 2D load
//! forms for which coordinate, result, and binding behavior are unambiguous.
//! Shader control flow, VGPR/SGPR execution, stage ABI, and pipeline creation
//! are supplied by the surrounding compiler and adapter.

const std = @import("std");
const isa = @import("gfx10_1_isa");
const lowering = @import("mimg_lowering.zig");
const bindings = @import("mimg_bindings.zig");

pub const ValueKind = bindings.ValueKind;

pub const Error = error{
    OutputTooSmall,
    BindingMismatch,
    UnsupportedOperation,
    UnsupportedDimension,
    UnsupportedDataMask,
    UnsupportedModifier,
    UnsupportedValueKind,
    UnsupportedOperandShape,
};

const Coordinates = struct {
    xy: [2]u8,
    array_slice: ?u8 = null,
};

pub const Writer = struct {
    buffer: []u8,
    length: usize = 0,

    pub fn written(self: *const Writer) []const u8 {
        return self.buffer[0..self.length];
    }

    pub fn write(self: *Writer, bytes: []const u8) Error!void {
        if (bytes.len > self.buffer.len -| self.length) return error.OutputTooSmall;
        @memcpy(self.buffer[self.length..][0..bytes.len], bytes);
        self.length += bytes.len;
    }

    pub fn print(self: *Writer, comptime format: []const u8, args: anytype) Error!void {
        if (self.length > self.buffer.len) return error.OutputTooSmall;
        const written_bytes = std.fmt.bufPrint(self.buffer[self.length..], format, args) catch
            return error.OutputTooSmall;
        self.length += written_bytes.len;
    }
};

/// Emit the MSL resource and sampler parameters needed by one instruction.
/// Parameter indices are supplied by the backend binding allocator; this
/// function never derives host binding numbers from guest SGPR positions.
pub fn emitParameters(
    writer: *Writer,
    plan: lowering.Plan,
    resolved: bindings.Resolved,
    value_kind: ValueKind,
) Error!void {
    try emitResourceParameter(writer, plan, resolved, value_kind);
    if (resolved.sampler_host_binding != null) {
        try writer.write(", ");
        try emitSamplerParameter(writer, plan, resolved);
    }
}

/// Emit one texture argument independently so a module-level parameter
/// collector can deduplicate resources shared by multiple MIMG operations.
pub fn emitResourceParameter(
    writer: *Writer,
    plan: lowering.Plan,
    resolved: bindings.Resolved,
    value_kind: ValueKind,
) Error!void {
    try validateBinding(plan, resolved);
    try validateOperation(plan, value_kind);

    const access = if (plan.operation_class == .sample) "sample" else "read";
    const metal_texture_type = switch (plan.dimension) {
        .d2 => "texture2d",
        .d2_array => "texture2d_array",
        else => return error.UnsupportedDimension,
    };
    try writer.print("{s}<{s}, access::{s}> _rosette_image_{d} [[texture({d})]]", .{
        metal_texture_type, metalType(value_kind), access, resolved.resource_host_binding, resolved.resource_host_binding,
    });
}

/// Emit a sampler argument independently from its texture argument.
pub fn emitSamplerParameter(
    writer: *Writer,
    plan: lowering.Plan,
    resolved: bindings.Resolved,
) Error!void {
    try validateBinding(plan, resolved);
    if (resolved.sampler_host_binding) |sampler_index| {
        try writer.print("sampler _rosette_sampler_{d} [[sampler({d})]]", .{ sampler_index, sampler_index });
    } else if (plan.operation_class == .sample) {
        return error.BindingMismatch;
    }
}

/// Emit one validated sample or load into the caller's 32-bit VGPR bank.
/// Floating results are bit-cast so later AMD ALU instructions can interpret
/// the register bits without changing their representation.
pub fn emitInstruction(
    writer: *Writer,
    plan: lowering.Plan,
    resolved: bindings.Resolved,
    value_kind: ValueKind,
    vgpr_name: []const u8,
    word_offset: u32,
) Error!void {
    try validateBinding(plan, resolved);
    try validateOperation(plan, value_kind);
    if (vgpr_name.len == 0) return error.UnsupportedOperandShape;

    const coordinates = coordinateRegisters(plan) catch return error.UnsupportedOperandShape;
    const resource_name = resolved.resource_host_binding;
    const result_name = word_offset;
    const x = coordinates.xy[0];
    const y = coordinates.xy[1];

    switch (plan.operation) {
        .image_sample, .image_sample_lz => {
            const sampler_index = resolved.sampler_host_binding orelse return error.BindingMismatch;
            if (coordinates.array_slice) |array_slice| {
                if (plan.operation == .image_sample_lz) {
                    try writer.print("const float4 _rosette_mimg_{d} = _rosette_image_{d}.sample(_rosette_sampler_{d}, float2(as_type<float>({s}[{d}]), as_type<float>({s}[{d}])), uint({s}[{d}]), level(0.0f));\n", .{
                        result_name, resource_name, sampler_index, vgpr_name, x, vgpr_name, y, vgpr_name, array_slice,
                    });
                } else {
                    try writer.print("const float4 _rosette_mimg_{d} = _rosette_image_{d}.sample(_rosette_sampler_{d}, float2(as_type<float>({s}[{d}]), as_type<float>({s}[{d}])), uint({s}[{d}]));\n", .{
                        result_name, resource_name, sampler_index, vgpr_name, x, vgpr_name, y, vgpr_name, array_slice,
                    });
                }
            } else if (plan.operation == .image_sample_lz) {
                try writer.print("const float4 _rosette_mimg_{d} = _rosette_image_{d}.sample(_rosette_sampler_{d}, float2(as_type<float>({s}[{d}]), as_type<float>({s}[{d}])), level(0.0f));\n", .{
                    result_name, resource_name, sampler_index, vgpr_name, x, vgpr_name, y,
                });
            } else {
                try writer.print("const float4 _rosette_mimg_{d} = _rosette_image_{d}.sample(_rosette_sampler_{d}, float2(as_type<float>({s}[{d}]), as_type<float>({s}[{d}])));\n", .{
                    result_name, resource_name, sampler_index, vgpr_name, x, vgpr_name, y,
                });
            }
            try emitSelectedComponents(writer, plan, vgpr_name, result_name);
        },
        .image_load => {
            const result_type = switch (value_kind) {
                .floating => "float4",
                .signed_integer => "int4",
                .unsigned_integer => "uint4",
            };
            if (coordinates.array_slice) |array_slice| {
                try writer.print("const {s} _rosette_mimg_{d} = _rosette_image_{d}.read(uint2({s}[{d}], {s}[{d}]), uint({s}[{d}]));\n", .{
                    result_type, result_name, resource_name, vgpr_name, x, vgpr_name, y, vgpr_name, array_slice,
                });
            } else {
                try writer.print("const {s} _rosette_mimg_{d} = _rosette_image_{d}.read(uint2({s}[{d}], {s}[{d}]));\n", .{
                    result_type, result_name, resource_name, vgpr_name, x, vgpr_name, y,
                });
            }
            try emitSelectedComponents(writer, plan, vgpr_name, result_name);
        },
        else => return error.UnsupportedOperation,
    }
}

fn validateBinding(plan: lowering.Plan, resolved: bindings.Resolved) Error!void {
    if (resolved.resource_guest_sgpr_base != plan.resource_sgpr_base or
        resolved.sampler_guest_sgpr_base != plan.sampler_sgpr_base)
    {
        return error.BindingMismatch;
    }
}

fn validateOperation(plan: lowering.Plan, value_kind: ValueKind) Error!void {
    if (plan.dimension != .d2 and plan.dimension != .d2_array) return error.UnsupportedDimension;
    if (plan.dmask == 0 or plan.data_result_vgpr_count == null or
        plan.data_result_vgpr_count.? != @as(u3, @intCast(@popCount(plan.dmask))))
    {
        return error.UnsupportedDataMask;
    }
    // IMAGE_LOAD consumes integer texel coordinates; UNRM only selects
    // normalized-vs-unnormalized sampling coordinates and has no effect on
    // this integer-coordinate read path. Keep rejecting it for sampled paths,
    // where it changes the coordinate interpretation.
    const unnormalized_load = plan.operation_class == .load and plan.operation == .image_load;
    if (plan.a16 or plan.g16 or plan.d16 or plan.tfe or plan.lwe or (plan.unnormalized and !unnormalized_load) or
        plan.glc or plan.dlc or plan.slc or plan.comparison_sample or plan.uses_offset or
        plan.lod_clamp or plan.appends_tfe_status or plan.appends_lwe_status)
    {
        return error.UnsupportedModifier;
    }

    switch (plan.operation) {
        .image_sample, .image_sample_lz => {
            if (plan.operation_class != .sample or plan.sampler_sgpr_base == null) return error.UnsupportedOperation;
            if (value_kind != .floating) return error.UnsupportedValueKind;
        },
        .image_load => {
            if (plan.operation_class != .load or plan.sampler_sgpr_base != null) return error.UnsupportedOperation;
        },
        else => return error.UnsupportedOperation,
    }
}

fn coordinateRegisters(plan: lowering.Plan) Error!Coordinates {
    const words = plan.addressWords();
    if (words.len != 2 and words.len != 3) return error.UnsupportedOperandShape;
    if (words[0].first_role != .coordinate_x or words[1].first_role != .coordinate_y or
        words[0].first_width != .bits32 or words[1].first_width != .bits32 or
        words[0].second_role != null or words[1].second_role != null)
    {
        return error.UnsupportedOperandShape;
    }
    if (plan.dimension == .d2 and words.len != 2) return error.UnsupportedOperandShape;
    if (plan.dimension == .d2_array and (words.len != 3 or words[2].first_role != .array_slice or
        words[2].first_width != .bits32 or words[2].second_role != null))
    {
        return error.UnsupportedOperandShape;
    }
    return .{
        .xy = .{ words[0].register, words[1].register },
        .array_slice = if (words.len == 3) words[2].register else null,
    };
}

fn emitSelectedComponents(writer: *Writer, plan: lowering.Plan, vgpr_name: []const u8, result_name: u32) Error!void {
    const member_names = [_][]const u8{ "x", "y", "z", "w" };
    var result_index: u16 = 0;
    for (0..member_names.len) |component| {
        if (plan.dmask & (@as(u4, 1) << @intCast(component)) == 0) continue;
        try writer.print("{s}[{d}] = as_type<uint>(_rosette_mimg_{d}.{s});\n", .{
            vgpr_name, @as(u16, plan.data_vgpr) + result_index, result_name, member_names[component],
        });
        result_index += 1;
    }
}

fn metalType(value_kind: ValueKind) []const u8 {
    return switch (value_kind) {
        .floating => "float",
        .signed_integer => "int",
        .unsigned_integer => "uint",
    };
}

test "MIMG sample emits typed MSL bindings, coordinates, and VGPR bit results" {
    const instruction = try isa.mimg.decode(&.{ 0xf080_0f08, 0x0001_0f0d });
    const plan = try lowering.lower(instruction);
    const resolved: bindings.Resolved = .{
        .resource_host_binding = 3,
        .sampler_host_binding = 5,
        .resource_guest_sgpr_base = plan.resource_sgpr_base,
        .sampler_guest_sgpr_base = plan.sampler_sgpr_base,
    };
    var output: [2048]u8 = undefined;
    var writer = Writer{ .buffer = &output };
    try emitParameters(&writer, plan, resolved, .floating);
    try writer.write("\n");
    try emitInstruction(&writer, plan, resolved, .floating, "vgpr", 17);
    const text = writer.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "texture2d<float, access::sample> _rosette_image_3 [[texture(3)]]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "sampler _rosette_sampler_5 [[sampler(5)]]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "float2(as_type<float>(vgpr[13]), as_type<float>(vgpr[14]))") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "vgpr[15] = as_type<uint>(_rosette_mimg_17.x)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "vgpr[18] = as_type<uint>(_rosette_mimg_17.w)") != null);
}

test "MIMG zero-level sample uses explicit MSL LOD" {
    const instruction = try isa.mimg.decode(&.{ 0xf080_0f08 | (@as(u32, 0x27) << 18), 0x0001_0f0d });
    const plan = try lowering.lower(instruction);
    const resolved: bindings.Resolved = .{
        .resource_host_binding = 2,
        .sampler_host_binding = 4,
        .resource_guest_sgpr_base = plan.resource_sgpr_base,
        .sampler_guest_sgpr_base = plan.sampler_sgpr_base,
    };
    var output: [1024]u8 = undefined;
    var writer = Writer{ .buffer = &output };
    try emitInstruction(&writer, plan, resolved, .floating, "vgpr", 9);
    try std.testing.expect(std.mem.indexOf(u8, writer.written(), "level(0.0f)") != null);
}

test "MIMG sparse sample masks pack selected channels into consecutive VGPRs" {
    const instruction = try isa.mimg.decode(&.{ 0xf080_0808, 0x0141_0c0d });
    const plan = try lowering.lower(instruction);
    const resolved: bindings.Resolved = .{
        .resource_host_binding = 3,
        .sampler_host_binding = 5,
        .resource_guest_sgpr_base = plan.resource_sgpr_base,
        .sampler_guest_sgpr_base = plan.sampler_sgpr_base,
    };
    var output: [1024]u8 = undefined;
    var writer = Writer{ .buffer = &output };
    try emitInstruction(&writer, plan, resolved, .floating, "vgpr", 8);
    const text = writer.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "vgpr[12] = as_type<uint>(_rosette_mimg_8.w)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "vgpr[13] = as_type<uint>(_rosette_mimg_8.") == null);
}

test "MIMG 2D-array sample and load preserve the array-slice address" {
    const sample_instruction = try isa.mimg.decode(&.{ 0xf080_0f28, 0x0001_0f0d });
    const sample_plan = try lowering.lower(sample_instruction);
    const sample_binding: bindings.Resolved = .{
        .resource_host_binding = 2,
        .sampler_host_binding = 4,
        .resource_guest_sgpr_base = sample_plan.resource_sgpr_base,
        .sampler_guest_sgpr_base = sample_plan.sampler_sgpr_base,
    };
    var sample_output: [1024]u8 = undefined;
    var sample_writer = Writer{ .buffer = &sample_output };
    try emitParameters(&sample_writer, sample_plan, sample_binding, .floating);
    try sample_writer.write("\n");
    try emitInstruction(&sample_writer, sample_plan, sample_binding, .floating, "vgpr", 31);
    try std.testing.expect(std.mem.indexOf(u8, sample_writer.written(), "texture2d_array<float, access::sample>") != null);
    try std.testing.expect(std.mem.indexOf(u8, sample_writer.written(), "float2(as_type<float>(vgpr[13]), as_type<float>(vgpr[14])), uint(vgpr[15])") != null);

    const load_instruction = try isa.mimg.decode(&.{ 0xf000_0f28, 0x0001_160d });
    const load_plan = try lowering.lower(load_instruction);
    const load_binding: bindings.Resolved = .{
        .resource_host_binding = 6,
        .sampler_host_binding = null,
        .resource_guest_sgpr_base = load_plan.resource_sgpr_base,
        .sampler_guest_sgpr_base = null,
    };
    var load_output: [1024]u8 = undefined;
    var load_writer = Writer{ .buffer = &load_output };
    try emitParameters(&load_writer, load_plan, load_binding, .unsigned_integer);
    try load_writer.write("\n");
    try emitInstruction(&load_writer, load_plan, load_binding, .unsigned_integer, "vgpr", 32);
    try std.testing.expect(std.mem.indexOf(u8, load_writer.written(), "texture2d_array<uint, access::read>") != null);
    try std.testing.expect(std.mem.indexOf(u8, load_writer.written(), ".read(uint2(vgpr[13], vgpr[14]), uint(vgpr[15]))") != null);
}

test "MIMG load emits an integer-coordinate typed MSL read" {
    const instruction = try isa.mimg.decode(&.{ 0xf000_0f08, 0x0001_160d });
    const plan = try lowering.lower(instruction);
    const resolved: bindings.Resolved = .{
        .resource_host_binding = 6,
        .sampler_host_binding = null,
        .resource_guest_sgpr_base = plan.resource_sgpr_base,
        .sampler_guest_sgpr_base = null,
    };
    var output: [1024]u8 = undefined;
    var writer = Writer{ .buffer = &output };
    try emitParameters(&writer, plan, resolved, .unsigned_integer);
    try writer.write("\n");
    try emitInstruction(&writer, plan, resolved, .unsigned_integer, "vgpr", 22);
    try std.testing.expect(std.mem.indexOf(u8, writer.written(), "texture2d<uint, access::read>") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.written(), ".read(uint2(vgpr[13], vgpr[14]))") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.written(), "vgpr[25] = as_type<uint>(_rosette_mimg_22.w)") != null);
}

test "MIMG MSL lowering rejects unverified formats, modifiers, masks, and bindings" {
    const base_instruction = try isa.mimg.decode(&.{ 0xf080_0f08, 0x0001_0f0d });
    const base = try lowering.lower(base_instruction);
    const resolved: bindings.Resolved = .{
        .resource_host_binding = 0,
        .sampler_host_binding = 0,
        .resource_guest_sgpr_base = base.resource_sgpr_base,
        .sampler_guest_sgpr_base = base.sampler_sgpr_base,
    };
    var output: [1024]u8 = undefined;
    var writer = Writer{ .buffer = &output };
    try std.testing.expectError(error.UnsupportedValueKind, emitInstruction(&writer, base, resolved, .signed_integer, "vgpr", 0));
    try std.testing.expectError(error.BindingMismatch, emitInstruction(&writer, base, .{ .resource_host_binding = 0, .sampler_host_binding = 0, .resource_guest_sgpr_base = 12, .sampler_guest_sgpr_base = base.sampler_sgpr_base }, .floating, "vgpr", 0));

    const offset_instruction = try isa.mimg.decode(&.{ 0xf000_0f08 | (@as(u32, 0x30) << 18), 0x0001_0f0d });
    const offset_plan = try lowering.lower(offset_instruction);
    const offset_resolved: bindings.Resolved = .{
        .resource_host_binding = 0,
        .sampler_host_binding = 0,
        .resource_guest_sgpr_base = offset_plan.resource_sgpr_base,
        .sampler_guest_sgpr_base = offset_plan.sampler_sgpr_base,
    };
    try std.testing.expectError(error.UnsupportedModifier, emitInstruction(&writer, offset_plan, offset_resolved, .floating, "vgpr", 0));
}
