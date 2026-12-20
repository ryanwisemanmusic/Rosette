#ifndef ROSETTE_DXIL_SPIRV_H
#define ROSETTE_DXIL_SPIRV_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

enum rosette_dxil_spirv_status {
    ROSETTE_DXIL_SPIRV_OK = 0,
    ROSETTE_DXIL_SPIRV_INVALID_ARGUMENT = -100,
    ROSETTE_DXIL_SPIRV_INPUT_TOO_LARGE = -101,
    ROSETTE_DXIL_SPIRV_OUTPUT_TOO_LARGE = -102,
    ROSETTE_DXIL_SPIRV_OUT_OF_MEMORY = -103,
    ROSETTE_DXIL_SPIRV_ENTRY_BUFFER_TOO_SMALL = -104,
    ROSETTE_DXIL_SPIRV_INVALID_SPIRV_OUTPUT = -105,
    ROSETTE_DXIL_SPIRV_MULTIPLE_ENTRY_POINTS = -106,
    ROSETTE_DXIL_SPIRV_STAGE_MISMATCH = -107,
    ROSETTE_DXIL_SPIRV_UNSUPPORTED_STAGE = -108,
};

typedef struct rosette_dxil_semantic_location {
    const char *semantic;
    unsigned semantic_index;
    unsigned location;
    unsigned component;
    unsigned flags;
} rosette_dxil_semantic_location;

/* Translate a DXBC container carrying one DXIL shader to Vulkan 1.2-compatible SPIR-V.
 * The returned byte buffer belongs to this API and must be released with
 * rosette_dxil_spirv_free. The entry-point output is a NUL-terminated name.
 * Shader libraries and modules with multiple entry points must be specialized
 * before calling this single-stage interface.
 * The optional Vulkan memory model is disabled for the portable baseline;
 * callers must inspect the output's required capabilities before device use.
 * Translation errors from the upstream compiler are returned unchanged. */
int rosette_dxil_spirv_translate(
    const void *dxbc_bytes,
    size_t dxbc_size,
    const rosette_dxil_semantic_location *semantic_locations,
    size_t semantic_location_count,
    void **spirv_bytes_out,
    size_t *spirv_size_out,
    char *entry_point_out,
    size_t entry_point_capacity);

void rosette_dxil_spirv_free(void *buffer);

#ifdef __cplusplus
}
#endif

#endif
