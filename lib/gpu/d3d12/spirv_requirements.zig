//! Bounded SPIR-V capability inspection for D3D12 shader translation.
//!
//! This reads the module header, OpCapability, OpEntryPoint, and OpMemoryModel.
//! It is not a SPIR-V validator and never rewrites a shader. The backend uses
//! the result to reject a pipeline before asking a Vulkan driver for a feature
//! it does not expose.

const std = @import("std");

const spirv_magic: u32 = 0x0723_0203;
const op_memory_model: u16 = 14;
const op_capability: u16 = 17;
const op_entry_point: u16 = 15;

const ExecutionModel = struct {
    const task_nv: u32 = 5267;
    const mesh_nv: u32 = 5268;
    const task_ext: u32 = 5364;
    const mesh_ext: u32 = 5365;
};

pub const Capability = struct {
    pub const shader: u32 = 1;
    pub const geometry_shader: u32 = 2;
    pub const tessellation_shader: u32 = 3;
    pub const mesh_shading_nv: u32 = 5266;
    pub const mesh_shading_ext: u32 = 5283;
    pub const shader_non_uniform: u32 = 5301;
    pub const runtime_descriptor_array: u32 = 5302;
    pub const input_attachment_array_dynamic_indexing: u32 = 5303;
    pub const uniform_texel_buffer_array_dynamic_indexing: u32 = 5304;
    pub const storage_texel_buffer_array_dynamic_indexing: u32 = 5305;
    pub const uniform_buffer_array_non_uniform_indexing: u32 = 5306;
    pub const sampled_image_array_non_uniform_indexing: u32 = 5307;
    pub const storage_buffer_array_non_uniform_indexing: u32 = 5308;
    pub const storage_image_array_non_uniform_indexing: u32 = 5309;
    pub const input_attachment_array_non_uniform_indexing: u32 = 5310;
    pub const uniform_texel_buffer_array_non_uniform_indexing: u32 = 5311;
    pub const storage_texel_buffer_array_non_uniform_indexing: u32 = 5312;
    pub const vulkan_memory_model: u32 = 5345;
    pub const vulkan_memory_model_device_scope: u32 = 5346;
    pub const physical_storage_buffer_addresses: u32 = 5347;
};

pub const MemoryModel = enum(u32) {
    simple = 0,
    glsl450 = 1,
    opencl = 2,
    vulkan = 3,
    _,
};

pub const AddressingModel = enum(u32) {
    logical = 0,
    physical32 = 1,
    physical64 = 2,
    physical_storage_buffer64 = 5348,
    _,
};

pub const Requirements = struct {
    vulkan_memory_model: bool = false,
    device_scope_memory_model: bool = false,
    descriptor_indexing: bool = false,
    buffer_device_address: bool = false,
    geometry_shader: bool = false,
    tessellation_shader: bool = false,
    mesh_shader: bool = false,
    task_shader: bool = false,
    mesh_shading_nv: bool = false,
    mesh_shading_ext: bool = false,
    addressing_model: AddressingModel = .logical,
    memory_model: MemoryModel = .glsl450,
    memory_model_declared: bool = false,
    unmodeled_capability: bool = false,
    unsupported_addressing_model: bool = false,
    unsupported_memory_model: bool = false,
};

pub const AdapterFeatures = struct {
    vulkan_memory_model: bool = false,
    device_scope_memory_model: bool = false,
    descriptor_indexing: bool = false,
    buffer_device_address: bool = false,
    geometry_shader: bool = false,
    tessellation_shader: bool = false,
    mesh_shader: bool = false,
    task_shader: bool = false,
    mesh_shading_nv: bool = false,
    mesh_shading_ext: bool = false,
};

pub const Missing = struct {
    vulkan_memory_model: bool = false,
    device_scope_memory_model: bool = false,
    descriptor_indexing: bool = false,
    buffer_device_address: bool = false,
    geometry_shader: bool = false,
    tessellation_shader: bool = false,
    mesh_shader: bool = false,
    task_shader: bool = false,
    mesh_shading_nv: bool = false,
    mesh_shading_ext: bool = false,
    unmodeled_capability: bool = false,
    unsupported_addressing_model: bool = false,
    unsupported_memory_model: bool = false,

    pub fn any(self: Missing) bool {
        return self.vulkan_memory_model or self.device_scope_memory_model or
            self.descriptor_indexing or self.buffer_device_address or
            self.geometry_shader or self.tessellation_shader or self.mesh_shader or
            self.task_shader or self.mesh_shading_nv or self.mesh_shading_ext or
            self.unmodeled_capability or self.unsupported_addressing_model or
            self.unsupported_memory_model;
    }
};

pub const Module = struct {
    version: u32,
    generator: u32,
    id_bound: u32,
    requirements: Requirements,

    pub fn analyze(bytes: []const u8) Error!Module {
        if (bytes.len < 20 or bytes.len % 4 != 0) return error.InvalidHeader;

        const raw_magic = readLittle(bytes, 0);
        const byte_swapped = switch (raw_magic) {
            spirv_magic => false,
            0x0302_2307 => true,
            else => return error.InvalidMagic,
        };
        const version = readWord(bytes, 1, byte_swapped);
        if ((version & 0xFF00_00FF) != 0) return error.InvalidVersion;
        const major = (version >> 16) & 0xFF;
        const minor = (version >> 8) & 0xFF;
        if (major != 1 or minor > 6) return error.UnsupportedVersion;

        const generator = readWord(bytes, 2, byte_swapped);
        const id_bound = readWord(bytes, 3, byte_swapped);
        if (id_bound == 0) return error.InvalidIdBound;
        if (readWord(bytes, 4, byte_swapped) != 0) return error.InvalidSchema;

        var requirements = Requirements{};
        var word_index: usize = 5;
        const word_count = bytes.len / 4;
        while (word_index < word_count) {
            const instruction = readWord(bytes, word_index, byte_swapped);
            const opcode: u16 = @truncate(instruction);
            const instruction_words: usize = instruction >> 16;
            if (instruction_words == 0 or instruction_words > word_count - word_index) {
                return error.InvalidInstructionLength;
            }

            switch (opcode) {
                op_capability => {
                    if (instruction_words != 2) return error.InvalidCapabilityInstruction;
                    const capability = readWord(bytes, word_index + 1, byte_swapped);
                    applyCapability(&requirements, capability);
                },
                op_memory_model => {
                    if (instruction_words != 3) return error.InvalidMemoryModelInstruction;
                    if (requirements.memory_model_declared) return error.DuplicateMemoryModel;
                    requirements.addressing_model = @enumFromInt(readWord(bytes, word_index + 1, byte_swapped));
                    requirements.memory_model = @enumFromInt(readWord(bytes, word_index + 2, byte_swapped));
                    requirements.memory_model_declared = true;
                },
                op_entry_point => {
                    if (instruction_words < 4) return error.InvalidEntryPointInstruction;
                    switch (readWord(bytes, word_index + 1, byte_swapped)) {
                        ExecutionModel.task_nv, ExecutionModel.task_ext => requirements.task_shader = true,
                        ExecutionModel.mesh_nv, ExecutionModel.mesh_ext => requirements.mesh_shader = true,
                        else => {},
                    }
                },
                else => {},
            }
            word_index += instruction_words;
        }

        if (!requirements.memory_model_declared) return error.MissingMemoryModel;
        requirements.vulkan_memory_model = requirements.vulkan_memory_model or
            requirements.memory_model == .vulkan;
        requirements.buffer_device_address = requirements.buffer_device_address or
            requirements.addressing_model == .physical_storage_buffer64;
        requirements.unsupported_addressing_model = switch (requirements.addressing_model) {
            .logical, .physical_storage_buffer64 => false,
            .physical32, .physical64, _ => true,
        };
        requirements.unsupported_memory_model = switch (requirements.memory_model) {
            .glsl450, .vulkan => false,
            .simple, .opencl, _ => true,
        };
        return .{
            .version = version,
            .generator = generator,
            .id_bound = id_bound,
            .requirements = requirements,
        };
    }

    pub fn missingFeatures(self: Module, adapter: AdapterFeatures) Missing {
        const required = self.requirements;
        return .{
            .vulkan_memory_model = required.vulkan_memory_model and !adapter.vulkan_memory_model,
            .device_scope_memory_model = required.device_scope_memory_model and !adapter.device_scope_memory_model,
            .descriptor_indexing = required.descriptor_indexing and !adapter.descriptor_indexing,
            .buffer_device_address = required.buffer_device_address and !adapter.buffer_device_address,
            .geometry_shader = required.geometry_shader and !adapter.geometry_shader,
            .tessellation_shader = required.tessellation_shader and !adapter.tessellation_shader,
            .mesh_shader = required.mesh_shader and !adapter.mesh_shader,
            .task_shader = required.task_shader and !adapter.task_shader,
            .mesh_shading_nv = required.mesh_shading_nv and !adapter.mesh_shading_nv,
            .mesh_shading_ext = required.mesh_shading_ext and !adapter.mesh_shading_ext,
            .unmodeled_capability = required.unmodeled_capability,
            .unsupported_addressing_model = required.unsupported_addressing_model,
            .unsupported_memory_model = required.unsupported_memory_model,
        };
    }
};

pub const Error = error{
    InvalidHeader,
    InvalidMagic,
    InvalidVersion,
    UnsupportedVersion,
    InvalidIdBound,
    InvalidSchema,
    InvalidInstructionLength,
    InvalidCapabilityInstruction,
    InvalidMemoryModelInstruction,
    InvalidEntryPointInstruction,
    DuplicateMemoryModel,
    MissingMemoryModel,
};

fn applyCapability(requirements: *Requirements, capability: u32) void {
    switch (capability) {
        Capability.shader => {},
        Capability.geometry_shader => requirements.geometry_shader = true,
        Capability.tessellation_shader => requirements.tessellation_shader = true,
        Capability.mesh_shading_nv => requirements.mesh_shading_nv = true,
        Capability.mesh_shading_ext => requirements.mesh_shading_ext = true,
        Capability.shader_non_uniform,
        Capability.runtime_descriptor_array,
        Capability.input_attachment_array_dynamic_indexing,
        Capability.uniform_texel_buffer_array_dynamic_indexing,
        Capability.storage_texel_buffer_array_dynamic_indexing,
        Capability.uniform_buffer_array_non_uniform_indexing,
        Capability.sampled_image_array_non_uniform_indexing,
        Capability.storage_buffer_array_non_uniform_indexing,
        Capability.storage_image_array_non_uniform_indexing,
        Capability.input_attachment_array_non_uniform_indexing,
        Capability.uniform_texel_buffer_array_non_uniform_indexing,
        Capability.storage_texel_buffer_array_non_uniform_indexing,
        => requirements.descriptor_indexing = true,
        Capability.vulkan_memory_model => requirements.vulkan_memory_model = true,
        Capability.vulkan_memory_model_device_scope => {
            requirements.vulkan_memory_model = true;
            requirements.device_scope_memory_model = true;
        },
        Capability.physical_storage_buffer_addresses => requirements.buffer_device_address = true,
        else => requirements.unmodeled_capability = true,
    }
}

fn readLittle(bytes: []const u8, word_index: usize) u32 {
    return std.mem.readInt(u32, bytes[word_index * 4 ..][0..4], .little);
}

fn readWord(bytes: []const u8, word_index: usize, byte_swapped: bool) u32 {
    const value = readLittle(bytes, word_index);
    return if (byte_swapped) @byteSwap(value) else value;
}

fn instructionHeader(words: u16, opcode: u16) u32 {
    return (@as(u32, words) << 16) | opcode;
}

fn fixture(words: []const u32, output: []u8) []const u8 {
    std.debug.assert(output.len >= words.len * 4);
    for (words, 0..) |word, index| {
        std.mem.writeInt(u32, output[index * 4 ..][0..4], word, .little);
    }
    return output[0 .. words.len * 4];
}

test "legacy GLSL memory model has no optional feature requirements" {
    var bytes: [40]u8 = undefined;
    const module_bytes = fixture(&.{
        spirv_magic,                         0x0001_0300, 7,                                     8, 0,
        instructionHeader(2, op_capability), 1,           instructionHeader(3, op_memory_model), 0, 1,
    }, &bytes);
    const module = try Module.analyze(module_bytes);
    try std.testing.expectEqual(@as(u32, 0x0001_0300), module.version);
    try std.testing.expectEqual(@as(u32, 7), module.generator);
    try std.testing.expect(module.requirements.memory_model_declared);
    try std.testing.expect(!module.requirements.vulkan_memory_model);
    try std.testing.expect(!module.missingFeatures(.{}).any());
}

test "Vulkan memory model and device scope are explicit adapter requirements" {
    var bytes: [48]u8 = undefined;
    const module_bytes = fixture(&.{
        spirv_magic,                         0x0001_0600,                    0,                                   8,                                           0,
        instructionHeader(2, op_capability), Capability.vulkan_memory_model, instructionHeader(2, op_capability), Capability.vulkan_memory_model_device_scope, instructionHeader(3, op_memory_model),
        0,                                   3,
    }, &bytes);
    const module = try Module.analyze(module_bytes);
    const missing = module.missingFeatures(.{});
    try std.testing.expect(missing.vulkan_memory_model);
    try std.testing.expect(missing.device_scope_memory_model);
    try std.testing.expect(missing.any());

    const supported = module.missingFeatures(.{
        .vulkan_memory_model = true,
        .device_scope_memory_model = true,
    });
    try std.testing.expect(!supported.any());
}

test "physical-storage-buffer addressing requires buffer device address" {
    var bytes: [32]u8 = undefined;
    const module_bytes = fixture(&.{
        spirv_magic,                           0x0001_0500,                                             0, 4, 0,
        instructionHeader(3, op_memory_model), @intFromEnum(AddressingModel.physical_storage_buffer64), 1,
    }, &bytes);
    const module = try Module.analyze(module_bytes);
    try std.testing.expect(module.requirements.buffer_device_address);
    try std.testing.expect(module.missingFeatures(.{}).buffer_device_address);
}

test "descriptor indexing, buffer addresses and optional stages are reported" {
    var bytes: [72]u8 = undefined;
    const module_bytes = fixture(&.{
        spirv_magic,                                  0x0001_0300,                         0,                                   16,                                                  0,
        instructionHeader(2, op_capability),          Capability.runtime_descriptor_array, instructionHeader(2, op_capability), Capability.sampled_image_array_non_uniform_indexing, instructionHeader(2, op_capability),
        Capability.physical_storage_buffer_addresses, instructionHeader(2, op_capability), Capability.geometry_shader,          instructionHeader(2, op_capability),                 Capability.tessellation_shader,
        instructionHeader(3, op_memory_model),        0,                                   1,
    }, &bytes);
    const module = try Module.analyze(module_bytes);
    const missing = module.missingFeatures(.{});
    try std.testing.expect(missing.descriptor_indexing);
    try std.testing.expect(missing.buffer_device_address);
    try std.testing.expect(missing.geometry_shader);
    try std.testing.expect(missing.tessellation_shader);
}

test "EXT and NV mesh/task stages and capabilities are reported separately" {
    const Variant = struct {
        capability: u32,
        task_model: u32,
        mesh_model: u32,
        nv: bool,
    };
    const variants = [_]Variant{
        .{ .capability = Capability.mesh_shading_ext, .task_model = ExecutionModel.task_ext, .mesh_model = ExecutionModel.mesh_ext, .nv = false },
        .{ .capability = Capability.mesh_shading_nv, .task_model = ExecutionModel.task_nv, .mesh_model = ExecutionModel.mesh_nv, .nv = true },
    };

    var bytes: [72]u8 = undefined;
    for (variants) |variant| {
        const module_bytes = fixture(&.{
            spirv_magic,                           0x0001_0600,                          0,                                    12,                 0,
            instructionHeader(2, op_capability),   variant.capability,                   instructionHeader(4, op_entry_point), variant.task_model, 5,
            0x0000_0074,                           instructionHeader(4, op_entry_point), variant.mesh_model,                   6,                  0x0000_006d,
            instructionHeader(3, op_memory_model), 0,                                    1,
        }, &bytes);
        const module = try Module.analyze(module_bytes);
        const missing = module.missingFeatures(.{});
        try std.testing.expect(module.requirements.task_shader);
        try std.testing.expect(module.requirements.mesh_shader);
        try std.testing.expectEqual(variant.nv, module.requirements.mesh_shading_nv);
        try std.testing.expectEqual(!variant.nv, module.requirements.mesh_shading_ext);
        try std.testing.expect(missing.task_shader);
        try std.testing.expect(missing.mesh_shader);
        try std.testing.expectEqual(variant.nv, missing.mesh_shading_nv);
        try std.testing.expectEqual(!variant.nv, missing.mesh_shading_ext);
        try std.testing.expect(missing.any());

        const supported = module.missingFeatures(.{
            .task_shader = true,
            .mesh_shader = true,
            .mesh_shading_nv = variant.nv,
            .mesh_shading_ext = !variant.nv,
        });
        try std.testing.expect(!supported.any());
    }
}

test "unmodeled capabilities and non-Vulkan memory models fail admission" {
    var bytes: [40]u8 = undefined;
    const unknown_capability = fixture(&.{
        spirv_magic,                         0x0001_0300, 0,                                     8, 0,
        instructionHeader(2, op_capability), 0x7fff_ffff, instructionHeader(3, op_memory_model), 0, 1,
    }, &bytes);
    const unknown = try Module.analyze(unknown_capability);
    try std.testing.expect(unknown.requirements.unmodeled_capability);
    try std.testing.expect(unknown.missingFeatures(.{}).unmodeled_capability);
    try std.testing.expect(unknown.missingFeatures(.{}).any());

    const opencl_memory_model = fixture(&.{
        spirv_magic,                           0x0001_0300, 0, 8, 0,
        instructionHeader(3, op_memory_model), 0,           2,
    }, &bytes);
    const opencl = try Module.analyze(opencl_memory_model);
    try std.testing.expect(opencl.requirements.unsupported_memory_model);
    try std.testing.expect(opencl.missingFeatures(.{}).unsupported_memory_model);
}

test "physical 32 and 64 addressing models are explicitly rejected" {
    var bytes: [32]u8 = undefined;
    for ([_]AddressingModel{ .physical32, .physical64 }) |addressing| {
        const module_bytes = fixture(&.{
            spirv_magic,                           0x0001_0300,              0, 4, 0,
            instructionHeader(3, op_memory_model), @intFromEnum(addressing), 1,
        }, &bytes);
        const module = try Module.analyze(module_bytes);
        try std.testing.expect(module.requirements.unsupported_addressing_model);
        try std.testing.expect(module.missingFeatures(.{}).unsupported_addressing_model);
    }
}

test "malformed module headers and instruction bounds fail closed" {
    var bytes: [32]u8 = undefined;
    var module_bytes = fixture(&.{ spirv_magic, 0x0001_0300, 0, 1, 0 }, &bytes);
    try std.testing.expectError(error.MissingMemoryModel, Module.analyze(module_bytes));

    module_bytes = fixture(&.{
        spirv_magic,                           0x0001_0300, 0, 1, 0,
        instructionHeader(4, op_memory_model), 0,           1,
    }, &bytes);
    try std.testing.expectError(error.InvalidInstructionLength, Module.analyze(module_bytes));

    module_bytes = fixture(&.{
        spirv_magic,                           0x0001_0700, 0, 1, 0,
        instructionHeader(3, op_memory_model), 0,           1,
    }, &bytes);
    try std.testing.expectError(error.UnsupportedVersion, Module.analyze(module_bytes));
}

test "byte-swapped module words are read without modifying input" {
    var bytes: [32]u8 = undefined;
    const words: []const u32 = &.{
        spirv_magic,                           0x0001_0000, 0, 1, 0,
        instructionHeader(3, op_memory_model), 0,           1,
    };
    const original = fixture(words, &bytes);
    var swapped: [32]u8 = undefined;
    for (words, 0..) |word, index| {
        std.mem.writeInt(u32, swapped[index * 4 ..][0..4], @byteSwap(word), .little);
    }
    const parsed = try Module.analyze(swapped[0 .. words.len * 4]);
    try std.testing.expectEqual(@as(u32, 0x0001_0000), parsed.version);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(words), original);
}
