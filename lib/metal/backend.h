#ifndef ROSETTE_METAL_BACKEND_H
#define ROSETTE_METAL_BACKEND_H
#include <stdint.h>
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
// Host-owned Metal objects for a native backend. Handles are scoped to the
// backend and must never be passed to Vulkan or another backend.
typedef struct RosetteMetalBackend RosetteMetalBackend;
typedef uint64_t RosetteMetalHandle;
typedef struct {
    uint64_t pipeline_hits, pipeline_misses, heap_allocations, heap_failures;
    uint64_t archive_loaded, archive_saved, archive_failures;
} RosetteMetalBackendStats;
RosetteMetalBackend* rosette_backend_open(const char* library_path, const char* archive_path,
                                        uint64_t heap_bytes, char* error, size_t error_capacity);
void rosette_backend_close(RosetteMetalBackend* backend);
// Pipelines are cached by function name in this one immutable library.
// No function constants or alternate pipeline options are accepted.
RosetteMetalHandle rosette_backend_compute_pipeline(RosetteMetalBackend* backend, const char* function,
                                                    char* error, size_t error_capacity);
// Creates a pipeline that supports indirect commands.
RosetteMetalHandle rosette_backend_indirect_pipeline(RosetteMetalBackend* backend, const char* function,
                                                     char* error, size_t error_capacity);
// Allocate a buffer from the tracked private heap or the shared device pool.
// shared buffers are allocated directly on the device for CPU access.
RosetteMetalHandle rosette_backend_buffer(RosetteMetalBackend* backend, uint64_t length, int shared);
// Shared buffers can be copied only while no submitted work references them.
int rosette_backend_copy_buffer(RosetteMetalBackend* backend, RosetteMetalHandle buffer,
                                uint64_t offset, void* bytes, size_t length, int upload);
// Each binding uses a distinct consecutive Metal buffer index starting at zero.
// Submission is bounded to two outstanding command buffers. Zero means refused.
typedef struct { RosetteMetalHandle buffer; uint64_t offset; } RosetteMetalBinding;
typedef struct {
    RosetteMetalHandle pipeline;
    const RosetteMetalBinding* bindings;
    size_t binding_count;
    uint32_t groups[3], threads[3];
} RosetteMetalDispatch;
// Immutable, reusable indirect command buffer. At most 16 dispatches with
// 16 bindings each. Bindings are retained until the batch is released.
RosetteMetalHandle rosette_backend_indirect_batch(RosetteMetalBackend* backend,
                                                 const RosetteMetalDispatch* dispatches, size_t count);
int rosette_backend_release_batch(RosetteMetalBackend* backend, RosetteMetalHandle batch);
RosetteMetalHandle rosette_backend_submit_batch(RosetteMetalBackend* backend, RosetteMetalHandle batch);
RosetteMetalHandle rosette_backend_submit(RosetteMetalBackend* backend, RosetteMetalHandle pipeline,
                                          const RosetteMetalBinding* bindings, size_t count,
                                          const uint32_t groups[3], const uint32_t threads[3]);
// Returns 0 while pending, 1 on success, -1 on failure or an unknown token.
// A completed token is consumed by this call.
int rosette_backend_poll(RosetteMetalBackend* backend, RosetteMetalHandle token, uint64_t* gpu_ns);
int rosette_backend_release_buffer(RosetteMetalBackend* backend, RosetteMetalHandle buffer);
// Save the archive for the supplied device. A missing archive returns zero.
int rosette_backend_save_archive(RosetteMetalBackend* backend);
RosetteMetalBackendStats rosette_backend_stats(RosetteMetalBackend* backend);
#ifdef __cplusplus
}
#endif
#endif
