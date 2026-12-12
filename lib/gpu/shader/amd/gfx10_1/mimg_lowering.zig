//! Typed, API-neutral lowering records for GFX10.1 MIMG instructions.
//!
//! The plan preserves the guest operand roles and encoded modifiers for a
//! later host backend. It does not decode a guest descriptor into a Metal or
//! Vulkan object, or claim that the instruction has executed.

const std = @import("std");
const isa = @import("gfx10_1_isa");
const semantics = @import("mimg_semantics.zig");

pub const max_address_words = 13;

pub const Error = error{
    UnknownOpcode,
    InvalidDataMask,
    InvalidAtomicDataMask,
    AddressOperandOverflow,
    UnsupportedOperationShape,
};

pub const Access = enum { read, write, read_write };

pub const AddressRole = enum {
    offset_xyz6,
    lod_bias,
    comparison_reference,
    derivative_x_horizontal,
    derivative_y_horizontal,
    derivative_z_horizontal,
    derivative_x_vertical,
    derivative_y_vertical,
    derivative_z_vertical,
    coordinate_x,
    coordinate_y,
    coordinate_z,
    array_slice,
    cube_face,
    multisample_index,
    mip_level,
    lod,
    lod_clamp,
};

pub const ScalarWidth = enum { bits16, bits32 };

/// A source VGPR may hold one 32-bit address value or a packed pair of 16-bit
/// values under A16. Roles are explicit so host lowerers do not infer order
/// from a texture dimension alone.
pub const AddressWord = struct {
    register: u8,
    first_role: AddressRole,
    first_width: ScalarWidth,
    second_role: ?AddressRole = null,
    second_width: ?ScalarWidth = null,
};

pub const Plan = struct {
    operation: isa.mimg.Opcode,
    operation_class: isa.mimg.OperationClass,
    access: Access,
    dimension: isa.mimg.Dimension,
    resource_sgpr_base: u7,
    sampler_sgpr_base: ?u7,
    data_vgpr: u8,
    dmask: u4,
    address_words: [max_address_words]AddressWord = undefined,
    address_word_count: u4 = 0,
    data_component_count: u3 = 0,
    data_result_component_count: ?u3 = null,
    data_input_vgpr_count: ?u3 = null,
    data_result_vgpr_count: ?u3 = null,
    data_result_format_dependent: bool = false,
    returns_data: bool = false,
    returns_atomic_old_value: bool = false,
    appends_tfe_status: bool = false,
    appends_lwe_status: bool = false,
    unnormalized: bool = false,
    glc: bool = false,
    dlc: bool = false,
    slc: bool = false,
    tfe: bool = false,
    lwe: bool = false,
    a16: bool = false,
    g16: bool = false,
    d16: bool = false,
    comparison_sample: bool = false,
    uses_offset: bool = false,
    lod_mode: semantics.LodMode = .none,
    lod_clamp: bool = false,

    pub fn addressWords(self: *const Plan) []const AddressWord {
        return self.address_words[0..self.address_word_count];
    }
};

const AddressList = struct {
    roles: [max_address_words * 2]AddressRole = undefined,
    count: usize = 0,

    fn append(self: *AddressList, role: AddressRole) Error!void {
        if (self.count == self.roles.len) return error.UnsupportedOperationShape;
        self.roles[self.count] = role;
        self.count += 1;
    }

    fn appendMany(self: *AddressList, items: []const AddressRole) Error!void {
        for (items) |item| try self.append(item);
    }
};

/// Build a bounded operand plan from the decoded instruction. SGPR bases are
/// compile-time register locations; the adapter still supplies the runtime
/// resource/sampler bindings separately.
pub fn lower(instruction: isa.mimg.Instruction) Error!Plan {
    const operation = instruction.operation orelse return error.UnknownOpcode;
    const class = instruction.operation_class orelse return error.UnknownOpcode;
    const traits = semantics.describe(instruction) orelse return error.UnknownOpcode;
    if (instruction.dmask == 0) return error.InvalidDataMask;
    if (class == .atomic and !validAtomicMask(operation, instruction.dmask)) return error.InvalidAtomicDataMask;

    var plan = Plan{
        .operation = operation,
        .operation_class = class,
        .access = accessFor(class),
        .dimension = instruction.dimension,
        .resource_sgpr_base = instruction.resource_sgpr_base,
        .sampler_sgpr_base = traits.sampler_sgpr_base,
        .data_vgpr = instruction.data_vgpr,
        .dmask = instruction.dmask,
        .data_component_count = @intCast(@popCount(instruction.dmask)),
        .data_result_format_dependent = isPackedOperation(operation),
        .returns_data = class != .store and (class != .atomic or instruction.glc),
        .returns_atomic_old_value = class == .atomic and instruction.glc,
        .appends_tfe_status = instruction.tfe and returnsImageData(class),
        .appends_lwe_status = instruction.lwe and traits.uses_sampler and returnsImageData(class),
        .unnormalized = instruction.unnormalized,
        .glc = instruction.glc,
        .dlc = instruction.dlc,
        .slc = instruction.slc,
        .tfe = instruction.tfe,
        .lwe = instruction.lwe,
        .a16 = instruction.a16,
        .g16 = isGradient16(operation),
        .d16 = instruction.d16,
        .comparison_sample = traits.comparison_sample,
        .uses_offset = traits.uses_offset,
        .lod_mode = traits.lod_mode,
        .lod_clamp = traits.lod_clamp,
    };

    const component_count = plan.data_component_count;
    if (class == .store or class == .atomic) {
        if (!plan.data_result_format_dependent) {
            plan.data_input_vgpr_count = if (instruction.d16) @intCast((component_count + 1) / 2) else component_count;
        }
    }
    if (class == .atomic) {
        plan.data_result_vgpr_count = if (instruction.glc) atomicReturnVgprCount(operation, instruction.dmask) else 0;
    } else if (class != .store) {
        if (!plan.data_result_format_dependent) {
            const result_components: u3 = if (class == .gather) 4 else component_count;
            plan.data_result_component_count = result_components;
            var count: u3 = if (instruction.d16) @intCast((result_components + 1) / 2) else result_components;
            if (plan.appends_tfe_status or plan.appends_lwe_status) count +|= 1;
            plan.data_result_vgpr_count = count;
        }
    }
    var address = AddressList{};
    try appendAddressRoles(&address, traits, instruction.dimension, operation, class);
    try packAddressWords(&plan, instruction, address);
    return plan;
}

fn accessFor(class: isa.mimg.OperationClass) Access {
    return switch (class) {
        .load, .sample, .gather, .query => .read,
        .store => .write,
        .atomic => .read_write,
    };
}

fn returnsImageData(class: isa.mimg.OperationClass) bool {
    return switch (class) {
        .load, .sample, .gather, .query => true,
        .store, .atomic => false,
    };
}

fn appendAddressRoles(
    address: *AddressList,
    traits: semantics.Semantics,
    dimension: isa.mimg.Dimension,
    operation: isa.mimg.Opcode,
    class: isa.mimg.OperationClass,
) Error!void {
    if (traits.uses_offset) try address.append(.offset_xyz6);
    if (traits.lod_mode == .bias) try address.append(.lod_bias);
    if (traits.comparison_sample) try address.append(.comparison_reference);

    if (traits.lod_mode == .explicit_gradients) {
        const axes: usize = switch (dimension) {
            .d1, .d1_array => 1,
            .d2, .d2_array => 2,
            .d3 => 3,
            .cube => return error.UnsupportedOperationShape,
            .d2_msaa, .d2_msaa_array => return error.UnsupportedOperationShape,
        };
        if (axes >= 1) try address.append(.derivative_x_horizontal);
        if (axes >= 2) try address.append(.derivative_y_horizontal);
        if (axes >= 3) try address.append(.derivative_z_horizontal);
        if (axes >= 1) try address.append(.derivative_x_vertical);
        if (axes >= 2) try address.append(.derivative_y_vertical);
        if (axes >= 3) try address.append(.derivative_z_vertical);
    }

    if (class == .query and operation == .image_get_resinfo) {
        try address.append(.mip_level);
        return;
    }

    try appendCoordinates(address, dimension, class);

    if (class == .load or class == .store) {
        if (isMipOperation(operation)) try address.append(.mip_level);
        return;
    }

    if (traits.lod_mode == .explicit_level) try address.append(.lod);
    if (traits.lod_clamp) try address.append(.lod_clamp);
}

fn appendCoordinates(address: *AddressList, dimension: isa.mimg.Dimension, class: isa.mimg.OperationClass) Error!void {
    switch (dimension) {
        .d1 => try address.append(.coordinate_x),
        .d1_array => {
            try address.append(.coordinate_x);
            try address.append(.array_slice);
        },
        .d2 => {
            try address.append(.coordinate_x);
            try address.append(.coordinate_y);
        },
        .d2_array => {
            try address.append(.coordinate_x);
            try address.append(.coordinate_y);
            try address.append(.array_slice);
        },
        .d3 => {
            try address.append(.coordinate_x);
            try address.append(.coordinate_y);
            try address.append(.coordinate_z);
        },
        .cube => {
            try address.append(.coordinate_x);
            try address.append(.coordinate_y);
            try address.append(.cube_face);
        },
        .d2_msaa => {
            if (class == .sample or class == .gather) return error.UnsupportedOperationShape;
            try address.append(.coordinate_x);
            try address.append(.coordinate_y);
            try address.append(.multisample_index);
        },
        .d2_msaa_array => {
            if (class == .sample or class == .gather) return error.UnsupportedOperationShape;
            try address.append(.coordinate_x);
            try address.append(.coordinate_y);
            try address.append(.array_slice);
            try address.append(.multisample_index);
        },
    }
}

fn isMipOperation(operation: isa.mimg.Opcode) bool {
    return switch (operation) {
        .image_load_mip, .image_load_mip_pck, .image_load_mip_pck_sgn, .image_store_mip, .image_store_mip_pck => true,
        else => false,
    };
}

fn isGradient16(operation: isa.mimg.Opcode) bool {
    return switch (operation) {
        .image_sample_d_g16,
        .image_sample_d_cl_g16,
        .image_sample_c_d_g16,
        .image_sample_c_d_cl_g16,
        .image_sample_d_o_g16,
        .image_sample_d_cl_o_g16,
        .image_sample_c_d_o_g16,
        .image_sample_c_d_cl_o_g16,
        => true,
        else => false,
    };
}

fn isPackedOperation(operation: isa.mimg.Opcode) bool {
    return switch (operation) {
        .image_load_pck, .image_load_pck_sgn, .image_load_mip_pck, .image_load_mip_pck_sgn, .image_store_pck, .image_store_mip_pck => true,
        else => false,
    };
}

fn atomicReturnVgprCount(operation: isa.mimg.Opcode, dmask: u4) u3 {
    // GFX10.1 MIMG uses DMASK to distinguish 32- and 64-bit atomic payloads.
    // Compare-swap consumes two payload values for 32-bit (DMASK=3) and four
    // for 64-bit (DMASK=15), but returns only the old scalar value.
    return switch (operation) {
        .image_atomic_cmpswap, .image_atomic_fcmpswap => if (dmask == 0x0f) 2 else 1,
        else => if (dmask == 0x03 or dmask == 0x0f) 2 else 1,
    };
}

fn validAtomicMask(operation: isa.mimg.Opcode, dmask: u4) bool {
    return switch (operation) {
        .image_atomic_cmpswap, .image_atomic_fcmpswap => dmask == 0x03 or dmask == 0x0f,
        else => dmask == 0x01 or dmask == 0x03,
    };
}

fn addressWidth(role: AddressRole, a16: bool, g16: bool) ScalarWidth {
    if (role == .offset_xyz6 or role == .comparison_reference) return .bits32;
    if (isGradientRole(role)) return if (a16 or g16) .bits16 else .bits32;
    return if (a16) .bits16 else .bits32;
}

fn isGradientRole(role: AddressRole) bool {
    return switch (role) {
        .derivative_x_horizontal,
        .derivative_y_horizontal,
        .derivative_z_horizontal,
        .derivative_x_vertical,
        .derivative_y_vertical,
        .derivative_z_vertical,
        => true,
        else => false,
    };
}

fn packAddressWords(plan: *Plan, instruction: isa.mimg.Instruction, address: AddressList) Error!void {
    var word_index: usize = 0;
    var role_index: usize = 0;
    while (role_index < address.count) {
        if (word_index >= max_address_words) return error.UnsupportedOperationShape;
        var register: u16 = instruction.address_vgpr;
        if (instruction.nsa_dword_count != 0) {
            if (word_index != 0) {
                const nsa_index = word_index - 1;
                if (nsa_index >= instruction.nsa_address_count) return error.UnsupportedOperationShape;
                register = instruction.nsa_address_vgprs[nsa_index];
            }
        } else {
            register += @intCast(word_index);
        }
        if (register > std.math.maxInt(u8)) return error.AddressOperandOverflow;

        const first = address.roles[role_index];
        const first_width = addressWidth(first, instruction.a16, isGradient16(instruction.operation.?));
        role_index += 1;
        var item = AddressWord{
            .register = @intCast(register),
            .first_role = first,
            .first_width = first_width,
        };
        if (first_width == .bits16 and role_index < address.count) {
            const second = address.roles[role_index];
            if (addressWidth(second, instruction.a16, isGradient16(instruction.operation.?)) == .bits16) {
                item.second_role = second;
                item.second_width = .bits16;
                role_index += 1;
            }
        }
        plan.address_words[word_index] = item;
        word_index += 1;
    }
    if (instruction.nsa_dword_count != 0 and word_index != 0 and word_index - 1 > instruction.nsa_address_count) return error.UnsupportedOperationShape;
    plan.address_word_count = @intCast(word_index);
}

test "MIMG 2D sample lowers to explicit resource, sampler, coordinates, and result" {
    const instruction = try isa.mimg.decode(&.{ 0xf080_0808, 0x0141_0c0d });
    const plan = try lower(instruction);
    try @import("std").testing.expectEqual(isa.mimg.Opcode.image_sample, plan.operation);
    try @import("std").testing.expectEqual(Access.read, plan.access);
    try @import("std").testing.expectEqual(@as(u7, 4), plan.resource_sgpr_base);
    try @import("std").testing.expectEqual(@as(?u7, 40), plan.sampler_sgpr_base);
    try std.testing.expectEqual(@as(u3, 1), plan.data_component_count);
    try std.testing.expectEqual(@as(?u3, null), plan.data_input_vgpr_count);
    try std.testing.expectEqual(@as(?u3, 1), plan.data_result_vgpr_count);
    try @import("std").testing.expectEqual(@as(u4, 2), plan.address_word_count);
    try @import("std").testing.expectEqual(AddressRole.coordinate_x, plan.addressWords()[0].first_role);
    try @import("std").testing.expectEqual(AddressRole.coordinate_y, plan.addressWords()[1].first_role);
}

test "MIMG comparison with offset and gradients retains documented operand order" {
    const first: u32 = 0xf000_0808 | (@as(u32, 0x3a) << 18);
    const instruction = try isa.mimg.decode(&.{ first, 0x0141_0c0d });
    const plan = try lower(instruction);
    const addresses = plan.addressWords();
    try std.testing.expectEqual(AddressRole.offset_xyz6, addresses[0].first_role);
    try std.testing.expectEqual(AddressRole.comparison_reference, addresses[1].first_role);
    try std.testing.expectEqual(AddressRole.derivative_x_horizontal, addresses[2].first_role);
    try std.testing.expectEqual(AddressRole.derivative_y_vertical, addresses[5].first_role);
    try std.testing.expectEqual(AddressRole.coordinate_x, addresses[6].first_role);
    try std.testing.expectEqual(AddressRole.coordinate_y, addresses[7].first_role);
}

test "MIMG A16 pairs address values while keeping offset and comparison full width" {
    const first: u32 = 0xf000_0808 | (@as(u32, 0x3a) << 18);
    const second: u32 = 0x0141_0c0d | (@as(u32, 1) << 30);
    const instruction = try isa.mimg.decode(&.{ first, second });
    const plan = try lower(instruction);
    try std.testing.expectEqual(@as(u4, 5), plan.address_word_count);
    try std.testing.expectEqual(ScalarWidth.bits32, plan.addressWords()[0].first_width);
    try std.testing.expectEqual(ScalarWidth.bits32, plan.addressWords()[1].first_width);
    try std.testing.expectEqual(ScalarWidth.bits16, plan.addressWords()[2].first_width);
    try std.testing.expect(plan.addressWords()[2].second_role != null);
}

test "MIMG TFE appends status after data and atomics gate returned old values on GLC" {
    const sampled = try isa.mimg.decode(&.{ 0xf000_0808 | (@as(u32, 1) << 16), 0x0141_0c0d });
    const sample_plan = try lower(sampled);
    try @import("std").testing.expect(sample_plan.appends_tfe_status);
    try std.testing.expectEqual(@as(?u3, 2), sample_plan.data_result_vgpr_count);

    const atomic_no_return = try isa.mimg.decode(&.{ 0xf000_0108 | (@as(u32, 0x11) << 18), 0x0141_0c0d });
    const atomic_plan = try lower(atomic_no_return);
    try std.testing.expectEqual(Access.read_write, atomic_plan.access);
    try std.testing.expect(!atomic_plan.returns_atomic_old_value);
    try std.testing.expectEqual(@as(?u3, 1), atomic_plan.data_input_vgpr_count);
    try std.testing.expectEqual(@as(?u3, 0), atomic_plan.data_result_vgpr_count);
}

test "MIMG gather selects one channel but returns four texels" {
    const first: u32 = 0xf000_0808 | (@as(u32, 0x40) << 18);
    const instruction = try isa.mimg.decode(&.{ first, 0x0141_0c0d });
    const plan = try lower(instruction);
    try std.testing.expectEqual(isa.mimg.OperationClass.gather, plan.operation_class);
    try std.testing.expectEqual(@as(u3, 1), plan.data_component_count);
    try std.testing.expectEqual(@as(?u3, 4), plan.data_result_component_count);
    try std.testing.expectEqual(@as(?u3, 4), plan.data_result_vgpr_count);

    const d16_instruction = try isa.mimg.decode(&.{ first, 0x8141_0c0d });
    const d16_plan = try lower(d16_instruction);
    try std.testing.expectEqual(@as(?u3, 2), d16_plan.data_result_vgpr_count);
}

test "MIMG TFE and sampler LWE share one trailing status register" {
    const first: u32 = 0xf080_0808 | (@as(u32, 1) << 16) | (@as(u32, 1) << 17);
    const plan = try lower(try isa.mimg.decode(&.{ first, 0x0141_0c0d }));
    try std.testing.expect(plan.appends_tfe_status);
    try std.testing.expect(plan.appends_lwe_status);
    try std.testing.expectEqual(@as(?u3, 2), plan.data_result_vgpr_count);
}

test "MIMG G16 packs derivatives without narrowing coordinates" {
    const first: u32 = 0xf000_0809 | (@as(u32, 0x22) << 18);
    const instruction = try isa.mimg.decode(&.{ first, 0x0141_0c0d });
    const plan = try lower(instruction);
    try std.testing.expect(plan.g16);
    try std.testing.expect(!plan.a16);
    const addresses = plan.addressWords();
    try std.testing.expectEqual(ScalarWidth.bits16, addresses[0].first_width);
    try std.testing.expectEqual(ScalarWidth.bits16, addresses[0].second_width.?);
    try std.testing.expectEqual(ScalarWidth.bits32, addresses[2].first_width);
    try std.testing.expectEqual(AddressRole.coordinate_x, addresses[2].first_role);
}
