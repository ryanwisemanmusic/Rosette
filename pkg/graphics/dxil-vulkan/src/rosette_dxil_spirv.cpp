#include "rosette_dxil_spirv.h"

#include "dxil_spirv_c.h"

#include <cstdint>
#include <cstdlib>
#include <cstring>

namespace {
constexpr size_t max_dxbc_input_bytes = 64u * 1024u * 1024u;
constexpr size_t max_spirv_output_bytes = 128u * 1024u * 1024u;
constexpr size_t max_semantic_locations = 256;
constexpr uint32_t spirv_magic = 0x07230203u;
constexpr uint16_t spirv_op_entry_point = 15;

struct ExpectedExecutionModels {
    uint32_t primary;
    uint32_t alternate;
};

bool expectedExecutionModels(dxil_spv_shader_stage stage, ExpectedExecutionModels *models) {
    if (!models)
        return false;
    switch (stage) {
    case DXIL_SPV_STAGE_VERTEX: *models = {0, 0}; return true;
    case DXIL_SPV_STAGE_HULL: *models = {1, 0}; return true;
    case DXIL_SPV_STAGE_DOMAIN: *models = {2, 0}; return true;
    case DXIL_SPV_STAGE_GEOMETRY: *models = {3, 0}; return true;
    case DXIL_SPV_STAGE_PIXEL: *models = {4, 0}; return true;
    case DXIL_SPV_STAGE_COMPUTE: *models = {5, 0}; return true;
    case DXIL_SPV_STAGE_RAY_GENERATION: *models = {5313, 0}; return true;
    case DXIL_SPV_STAGE_INTERSECTION: *models = {5314, 0}; return true;
    case DXIL_SPV_STAGE_ANY_HIT: *models = {5315, 0}; return true;
    case DXIL_SPV_STAGE_CLOSEST_HIT: *models = {5316, 0}; return true;
    case DXIL_SPV_STAGE_MISS: *models = {5317, 0}; return true;
    case DXIL_SPV_STAGE_CALLABLE: *models = {5318, 0}; return true;
    case DXIL_SPV_STAGE_AMPLIFICATION: *models = {5364, 5267}; return true;
    case DXIL_SPV_STAGE_MESH: *models = {5365, 5268}; return true;
    default: return false;
    }
}

bool executionModelMatches(uint32_t actual, ExpectedExecutionModels expected) {
    return actual == expected.primary || (expected.alternate != 0 && actual == expected.alternate);
}

bool semanticEqual(const char *left, const char *right) {
    if (!left || !right)
        return false;
    while (*left && *right) {
        unsigned char a = static_cast<unsigned char>(*left++);
        unsigned char b = static_cast<unsigned char>(*right++);
        if (a >= 'a' && a <= 'z')
            a = static_cast<unsigned char>(a - 'a' + 'A');
        if (b >= 'a' && b <= 'z')
            b = static_cast<unsigned char>(b - 'a' + 'A');
        if (a != b)
            return false;
    }
    return *left == '\0' && *right == '\0';
}

struct SemanticLocationList {
    size_t count;
    const rosette_dxil_semantic_location *entries;
};

dxil_spv_bool remapStageIO(void *userdata,
                          const dxil_spv_d3d_shader_stage_io *d3d_io,
                          dxil_spv_vulkan_shader_stage_io *vulkan_io) {
    if (!userdata || !d3d_io || !vulkan_io)
        return DXIL_SPV_FALSE;
    const auto *mapping = static_cast<const SemanticLocationList *>(userdata);
    for (size_t index = 0; index < mapping->count; ++index) {
        const rosette_dxil_semantic_location &entry = mapping->entries[index];
        if (semanticEqual(entry.semantic, d3d_io->semantic) &&
            entry.semantic_index == d3d_io->semantic_index) {
            vulkan_io->location = entry.location;
            vulkan_io->component = entry.component;
            vulkan_io->flags = entry.flags;
            return DXIL_SPV_TRUE;
        }
    }
    return DXIL_SPV_FALSE;
}

uint32_t readWordLe(const uint8_t *bytes) {
    return static_cast<uint32_t>(bytes[0]) |
           (static_cast<uint32_t>(bytes[1]) << 8) |
           (static_cast<uint32_t>(bytes[2]) << 16) |
           (static_cast<uint32_t>(bytes[3]) << 24);
}

int copySpirvEntryPoint(const void *spirv_data, size_t spirv_size,
                        ExpectedExecutionModels expected_stage,
                        char *entry_point_out, size_t entry_point_capacity) {
    const auto *bytes = static_cast<const uint8_t *>(spirv_data);
    if (!bytes || spirv_size < 5 * sizeof(uint32_t) || (spirv_size % sizeof(uint32_t)) != 0 ||
        readWordLe(bytes) != spirv_magic)
        return ROSETTE_DXIL_SPIRV_INVALID_SPIRV_OUTPUT;

    const uint32_t version = readWordLe(bytes + sizeof(uint32_t));
    const uint32_t id_bound = readWordLe(bytes + 3 * sizeof(uint32_t));
    const uint32_t schema = readWordLe(bytes + 4 * sizeof(uint32_t));
    if ((version & 0xffff0000u) != 0x00010000u || ((version >> 8) & 0xffu) > 5 ||
        id_bound == 0 || schema != 0)
        return ROSETTE_DXIL_SPIRV_INVALID_SPIRV_OUTPUT;

    const size_t total_words = spirv_size / sizeof(uint32_t);
    size_t word_offset = 5;
    bool found_entry_point = false;
    while (word_offset < total_words) {
        const uint32_t instruction = readWordLe(bytes + word_offset * sizeof(uint32_t));
        const uint16_t word_count = static_cast<uint16_t>(instruction >> 16);
        const uint16_t opcode = static_cast<uint16_t>(instruction & 0xffffu);
        if (word_count == 0 || word_count > total_words - word_offset)
            return ROSETTE_DXIL_SPIRV_INVALID_SPIRV_OUTPUT;
        if (opcode == spirv_op_entry_point) {
            if (found_entry_point)
                return ROSETTE_DXIL_SPIRV_MULTIPLE_ENTRY_POINTS;
            if (word_count < 4)
                return ROSETTE_DXIL_SPIRV_INVALID_SPIRV_OUTPUT;
            const uint32_t execution_model = readWordLe(bytes + (word_offset + 1) * sizeof(uint32_t));
            if (!executionModelMatches(execution_model, expected_stage))
                return ROSETTE_DXIL_SPIRV_STAGE_MISMATCH;
            const char *name = reinterpret_cast<const char *>(
                bytes + (word_offset + 3) * sizeof(uint32_t));
            const size_t available = static_cast<size_t>(word_count - 3) * sizeof(uint32_t);
            const void *terminator = std::memchr(name, 0, available);
            if (!terminator)
                return ROSETTE_DXIL_SPIRV_INVALID_SPIRV_OUTPUT;
            const size_t name_bytes = static_cast<const char *>(terminator) - name + 1;
            if (name_bytes <= 1)
                return ROSETTE_DXIL_SPIRV_INVALID_SPIRV_OUTPUT;
            if (name_bytes > entry_point_capacity)
                return ROSETTE_DXIL_SPIRV_ENTRY_BUFFER_TOO_SMALL;
            std::memcpy(entry_point_out, name, name_bytes);
            found_entry_point = true;
        }
        word_offset += word_count;
    }
    return found_entry_point ? ROSETTE_DXIL_SPIRV_OK : ROSETTE_DXIL_SPIRV_INVALID_SPIRV_OUTPUT;
}

class ThreadAllocatorScope {
public:
    ThreadAllocatorScope() { dxil_spv_begin_thread_allocator_context(); }
    ~ThreadAllocatorScope() { dxil_spv_end_thread_allocator_context(); }
    ThreadAllocatorScope(const ThreadAllocatorScope &) = delete;
    ThreadAllocatorScope &operator=(const ThreadAllocatorScope &) = delete;
};
} // namespace

extern "C" int rosette_dxil_spirv_translate(
    const void *dxbc_bytes,
    size_t dxbc_size,
    const rosette_dxil_semantic_location *semantic_locations,
    size_t semantic_location_count,
    void **spirv_bytes_out,
    size_t *spirv_size_out,
    char *entry_point_out,
    size_t entry_point_capacity) {
    if (spirv_bytes_out)
        *spirv_bytes_out = nullptr;
    if (spirv_size_out)
        *spirv_size_out = 0;
    if (entry_point_out && entry_point_capacity)
        entry_point_out[0] = '\0';

    if (!dxbc_bytes || !dxbc_size || !spirv_bytes_out || !spirv_size_out ||
        !entry_point_out || !entry_point_capacity)
        return ROSETTE_DXIL_SPIRV_INVALID_ARGUMENT;
    if (dxbc_size > max_dxbc_input_bytes)
        return ROSETTE_DXIL_SPIRV_INPUT_TOO_LARGE;
    if (semantic_location_count > max_semantic_locations ||
        (semantic_location_count != 0 && !semantic_locations))
        return ROSETTE_DXIL_SPIRV_INVALID_ARGUMENT;
    for (size_t index = 0; index < semantic_location_count; ++index) {
        const rosette_dxil_semantic_location &entry = semantic_locations[index];
        if (!entry.semantic || !entry.semantic[0] || entry.component >= 4)
            return ROSETTE_DXIL_SPIRV_INVALID_ARGUMENT;
        for (size_t previous = 0; previous < index; ++previous) {
            if (semanticEqual(entry.semantic, semantic_locations[previous].semantic) &&
                entry.semantic_index == semantic_locations[previous].semantic_index)
                return ROSETTE_DXIL_SPIRV_INVALID_ARGUMENT;
        }
    }

    ThreadAllocatorScope allocator_scope;
    dxil_spv_parsed_blob parsed = nullptr;
    dxil_spv_converter converter = nullptr;
    void *output_copy = nullptr;
    int result = DXIL_SPV_ERROR_GENERIC;
    ExpectedExecutionModels expected_stage{};
    do {
        result = dxil_spv_parse_dxil_blob(dxbc_bytes, dxbc_size, &parsed);
        if (result != DXIL_SPV_SUCCESS)
            break;

        if (!expectedExecutionModels(dxil_spv_parsed_blob_get_shader_stage(parsed), &expected_stage)) {
            result = ROSETTE_DXIL_SPIRV_UNSUPPORTED_STAGE;
            break;
        }

        result = dxil_spv_create_converter(parsed, &converter);
        if (result != DXIL_SPV_SUCCESS)
            break;

        SemanticLocationList semantic_location_list = {
            semantic_location_count, semantic_locations};
        if (semantic_location_count != 0) {
            dxil_spv_converter_set_stage_input_remapper(
                converter, remapStageIO, &semantic_location_list);
            dxil_spv_converter_set_stage_output_remapper(
                converter, remapStageIO, &semantic_location_list);
        }

        /* Target the Vulkan 1.2 baseline with GLSL450 memory semantics. The
         * optional Vulkan memory-model feature remains disabled until a real
         * physical-device feature query enables it. */
        dxil_spv_option_vulkan_memory_model memory_model = {};
        memory_model.base.type = DXIL_SPV_OPTION_VULKAN_MEMORY_MODEL;
        memory_model.enabled = DXIL_SPV_FALSE;
        result = dxil_spv_converter_add_option(converter, &memory_model.base);
        if (result != DXIL_SPV_SUCCESS)
            break;

        result = dxil_spv_converter_run(converter);
        if (result != DXIL_SPV_SUCCESS)
            break;

        dxil_spv_compiled_spirv compiled = {};
        result = dxil_spv_converter_get_compiled_spirv(converter, &compiled);
        if (result != DXIL_SPV_SUCCESS)
            break;
        if (!compiled.data || !compiled.size || (compiled.size % sizeof(unsigned)) != 0) {
            result = DXIL_SPV_ERROR_FAILED_VALIDATION;
            break;
        }
        if (compiled.size > max_spirv_output_bytes) {
            result = ROSETTE_DXIL_SPIRV_OUTPUT_TOO_LARGE;
            break;
        }

        result = copySpirvEntryPoint(
            compiled.data, compiled.size, expected_stage, entry_point_out, entry_point_capacity);
        if (result != ROSETTE_DXIL_SPIRV_OK)
            break;

        output_copy = std::malloc(compiled.size);
        if (!output_copy) {
            result = ROSETTE_DXIL_SPIRV_OUT_OF_MEMORY;
            break;
        }
        std::memcpy(output_copy, compiled.data, compiled.size);
        *spirv_bytes_out = output_copy;
        *spirv_size_out = compiled.size;
        output_copy = nullptr;
        result = ROSETTE_DXIL_SPIRV_OK;
    } while (false);

    std::free(output_copy);
    if (converter)
        dxil_spv_converter_free(converter);
    if (parsed)
        dxil_spv_parsed_blob_free(parsed);
    return result;
}

extern "C" void rosette_dxil_spirv_free(void *buffer) {
    std::free(buffer);
}
