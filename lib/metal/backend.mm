#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "backend.h"
#include <cstdio>
#include <array>
#include <cstring>
#include <mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <unistd.h>

struct RosetteMetalBackend {
    id<MTLDevice> device;
    id<MTLLibrary> library;
    id<MTLCommandQueue> queue;
    struct Flight {
        uint64_t token = 0;
        uint64_t batch = 0;
        id<MTLCommandBuffer> command;
        std::array<uint64_t, 256> buffers = {};
        size_t count = 0;
    };
    struct Batch {
        id<MTLIndirectCommandBuffer> commands;
        std::array<uint64_t, 256> buffers = {};
        size_t count = 0, dispatches = 0;
    };
    std::array<Flight, 2> flights;
    id<MTLBinaryArchive> archive;
    id<MTLHeap> heap;
    NSString* archive_path;
    std::mutex mutex;
    std::unordered_map<std::string, uint64_t> names;
    std::unordered_map<uint64_t, id<MTLComputePipelineState>> pipelines;
    std::unordered_set<uint64_t> indirect_pipelines;
    std::unordered_map<uint64_t, id<MTLBuffer>> buffers;
    std::unordered_map<uint64_t, Batch> batches;
    uint64_t next = 1;
    RosetteMetalBackendStats stats = {};
};
static void report(char* output, size_t capacity, NSString* message) {
    if (output && capacity) snprintf(output, capacity, "%s", message.UTF8String ?: "Metal operation failed");
}
RosetteMetalBackend* rosette_backend_open(const char* library_path, const char* archive_path,
                                         uint64_t heap_bytes, char* error, size_t capacity) {
    @autoreleasepool {
        if (!library_path) { report(error, capacity, @"Missing Metal library path"); return nullptr; }
        auto b = new RosetteMetalBackend{};
        b->device = MTLCreateSystemDefaultDevice();
        NSError* failure = nil;
        if (b->device) {
            NSString* path = [NSString stringWithUTF8String:library_path];
            if (path) b->library = [b->device newLibraryWithURL:[NSURL fileURLWithPath:path] error:&failure];
        }
        if (b->device) b->queue = [b->device newCommandQueue];
        if (!b->device || !b->library || !b->queue) {
            report(error, capacity, failure.localizedDescription ?: @"Metal device or library unavailable");
            delete b; return nullptr;
        }
        if (archive_path) {
            b->archive_path = [NSString stringWithUTF8String:archive_path];
            if (b->archive_path.length) {
                auto descriptor = [MTLBinaryArchiveDescriptor new];
                if ([[NSFileManager defaultManager] fileExistsAtPath:b->archive_path])
                    descriptor.url = [NSURL fileURLWithPath:b->archive_path];
                failure = nil;
                b->archive = [b->device newBinaryArchiveWithDescriptor:descriptor error:&failure];
                if (b->archive && descriptor.url) ++b->stats.archive_loaded;
                if (!b->archive) {
                    ++b->stats.archive_failures;
                    // A stale archive must not prevent ordinary pipeline creation.
                    descriptor.url = nil;
                    b->archive = [b->device newBinaryArchiveWithDescriptor:descriptor error:&failure];
                }
            }
        }
        if (heap_bytes) {
            auto descriptor = [MTLHeapDescriptor new];
            descriptor.size = heap_bytes;
            descriptor.storageMode = MTLStorageModePrivate;
            descriptor.hazardTrackingMode = MTLHazardTrackingModeTracked;
            b->heap = [b->device newHeapWithDescriptor:descriptor];
            if (!b->heap) ++b->stats.heap_failures;
        }
        return b;
    }
}
void rosette_backend_close(RosetteMetalBackend* b) {
    if (!b) return;
    // Destruction is an explicit drain. No new calls may race with close.
    for (auto& flight : b->flights) if (flight.command) [flight.command waitUntilCompleted];
    delete b;
}
static RosetteMetalHandle compute_pipeline(RosetteMetalBackend* b, const char* name,
                                           bool indirect, char* error, size_t capacity) {
    if (!b || !name || !*name) return 0;
    @autoreleasepool {
        std::lock_guard lock(b->mutex);
        const std::string key = (indirect ? "indirect:" : "direct:") + std::string(name);
        auto it = b->names.find(key);
        if (it != b->names.end()) { ++b->stats.pipeline_hits; return it->second; }
        ++b->stats.pipeline_misses;
        NSString* function_name = [NSString stringWithUTF8String:name];
        id<MTLFunction> function = function_name ? [b->library newFunctionWithName:function_name] : nil;
        if (!function || function.functionType != MTLFunctionTypeKernel) {
            report(error, capacity, @"Compute function unavailable"); return 0;
        }
        auto descriptor = [MTLComputePipelineDescriptor new];
        descriptor.computeFunction = function;
        descriptor.supportIndirectCommandBuffers = indirect;
        if (b->archive) {
            descriptor.binaryArchives = @[b->archive];
            NSError* archive_error = nil;
            if (![b->archive addComputePipelineFunctionsWithDescriptor:descriptor error:&archive_error])
                ++b->stats.archive_failures;
        }
        NSError* failure = nil;
        auto pipeline = [b->device newComputePipelineStateWithDescriptor:descriptor options:MTLPipelineOptionNone reflection:nil error:&failure];
        if (!pipeline) { report(error, capacity, failure.localizedDescription); return 0; }
        if (b->next == 0) return 0;
        const auto handle = b->next++;
        b->names.emplace(key, handle);
        if (indirect) b->indirect_pipelines.emplace(handle);
        b->pipelines.emplace(handle, pipeline);
        return handle;
    }
}
RosetteMetalHandle rosette_backend_compute_pipeline(RosetteMetalBackend* b, const char* name,
                                                    char* error, size_t capacity) {
    return compute_pipeline(b, name, false, error, capacity);
}
RosetteMetalHandle rosette_backend_indirect_pipeline(RosetteMetalBackend* b, const char* name,
                                                     char* error, size_t capacity) {
    return compute_pipeline(b, name, true, error, capacity);
}
RosetteMetalHandle rosette_backend_buffer(RosetteMetalBackend* b, uint64_t length, int shared) {
    if (!b || !length || length > NSUIntegerMax) return 0;
    @autoreleasepool {
        std::lock_guard lock(b->mutex);
        id<MTLBuffer> buffer = nil;
        if (shared) {
            buffer = [b->device newBufferWithLength:length options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeTracked];
        } else if (b->heap) {
            // Heap allocation requires the device's size and alignment.
            const auto size = [b->device heapBufferSizeAndAlignWithLength:length options:MTLResourceStorageModePrivate];
            if (size.size <= [b->heap maxAvailableSizeWithAlignment:size.align])
                buffer = [b->heap newBufferWithLength:length options:MTLResourceStorageModePrivate];
        }
        if (!buffer || b->next == 0) { ++b->stats.heap_failures; return 0; }
        const auto handle = b->next++;
        b->buffers.emplace(handle, buffer);
        ++b->stats.heap_allocations;
        return handle;
    }
}
static bool in_flight(RosetteMetalBackend* b, uint64_t handle) {
    for (const auto& flight : b->flights)
        if (flight.token) for (size_t i = 0; i < flight.count; ++i)
            if (flight.buffers[i] == handle) return true;
    return false;
}
static bool valid_dispatch(RosetteMetalBackend* b, id<MTLComputePipelineState> pipeline,
                           const uint32_t groups[3], const uint32_t threads[3]) {
    if (!groups || !threads) return false;
    const auto limit = b->device.maxThreadsPerThreadgroup;
    if (!groups[0] || !groups[1] || !groups[2] || !threads[0] || !threads[1] || !threads[2] ||
        threads[0] > limit.width || threads[1] > limit.height || threads[2] > limit.depth) return false;
    const uint64_t xy = uint64_t(threads[0]) * threads[1];
    return xy <= pipeline.maxTotalThreadsPerThreadgroup && threads[2] <= pipeline.maxTotalThreadsPerThreadgroup / xy;
}
RosetteMetalHandle rosette_backend_indirect_batch(RosetteMetalBackend* b,
                                                 const RosetteMetalDispatch* dispatches, size_t count) {
    if (!b || !dispatches || !count || count > 16) return 0;
    @autoreleasepool {
        std::lock_guard lock(b->mutex);
        if (!b->next) return 0;
        RosetteMetalBackend::Batch batch{};
        for (size_t i = 0; i < count; ++i) {
            const auto& d = dispatches[i];
            auto p = b->pipelines.find(d.pipeline);
            if (p == b->pipelines.end() || !b->indirect_pipelines.count(d.pipeline) ||
                !valid_dispatch(b, p->second, d.groups, d.threads) || d.binding_count > 16 ||
                (d.binding_count && !d.bindings)) return 0;
            for (size_t j = 0; j < d.binding_count; ++j) {
                const auto binding = d.bindings[j];
                auto buffer = b->buffers.find(binding.buffer);
                if (buffer == b->buffers.end() || binding.offset >= buffer->second.length) return 0;
                batch.buffers[batch.count++] = binding.buffer;
            }
        }
        auto descriptor = [MTLIndirectCommandBufferDescriptor new];
        descriptor.commandTypes = MTLIndirectCommandTypeConcurrentDispatch;
        descriptor.inheritPipelineState = NO;
        descriptor.inheritBuffers = NO;
        descriptor.maxKernelBufferBindCount = 16;
        batch.commands = [b->device newIndirectCommandBufferWithDescriptor:descriptor maxCommandCount:count
                                                                    options:MTLResourceStorageModePrivate];
        if (!batch.commands) return 0;
        batch.dispatches = count;
        for (size_t i = 0; i < count; ++i) {
            const auto& d = dispatches[i];
            auto command = [batch.commands indirectComputeCommandAtIndex:i];
            [command setComputePipelineState:b->pipelines.at(d.pipeline)];
            for (size_t j = 0; j < d.binding_count; ++j)
                [command setKernelBuffer:b->buffers.at(d.bindings[j].buffer) offset:d.bindings[j].offset atIndex:j];
            // Preserve the caller's dispatch order for resource dependencies.
            [command setBarrier];
            [command concurrentDispatchThreadgroups:MTLSizeMake(d.groups[0], d.groups[1], d.groups[2])
                                threadsPerThreadgroup:MTLSizeMake(d.threads[0], d.threads[1], d.threads[2])];
        }
        const auto handle = b->next++;
        b->batches.emplace(handle, batch);
        return handle;
    }
}
RosetteMetalHandle rosette_backend_submit_batch(RosetteMetalBackend* b, RosetteMetalHandle handle) {
    if (!b || !handle) return 0;
    @autoreleasepool {
        std::lock_guard lock(b->mutex);
        auto it = b->batches.find(handle);
        if (it == b->batches.end() || !b->next) return 0;
        auto& batch = it->second;
        RosetteMetalBackend::Flight* flight = nullptr;
        for (auto& candidate : b->flights) if (!candidate.token) { flight = &candidate; break; }
        if (!flight) return 0;
        for (size_t i = 0; i < batch.count; ++i) if (in_flight(b, batch.buffers[i])) return 0;
        auto command = [b->queue commandBuffer];
        auto encoder = [command computeCommandEncoder];
        if (!command || !encoder) return 0;
        for (size_t i = 0; i < batch.count; ++i)
            [encoder useResource:b->buffers.at(batch.buffers[i]) usage:MTLResourceUsageRead | MTLResourceUsageWrite];
        [encoder executeCommandsInBuffer:batch.commands withRange:NSMakeRange(0, batch.dispatches)];
        [encoder endEncoding];
        flight->token = b->next++;
        flight->batch = handle;
        flight->command = command;
        flight->count = batch.count;
        flight->buffers = batch.buffers;
        [command commit];
        return flight->token;
    }
}
int rosette_backend_release_batch(RosetteMetalBackend* b, RosetteMetalHandle handle) {
    if (!b || !handle) return 0;
    std::lock_guard lock(b->mutex);
    for (const auto& flight : b->flights) if (flight.batch == handle) return 0;
    return b->batches.erase(handle) != 0;
}
int rosette_backend_copy_buffer(RosetteMetalBackend* b, RosetteMetalHandle handle,
                                uint64_t offset, void* bytes, size_t length, int upload) {
    if (!b || (!bytes && length)) return 0;
    std::lock_guard lock(b->mutex);
    auto it = b->buffers.find(handle);
    if (it == b->buffers.end() || in_flight(b, handle)) return 0;
    auto buffer = it->second;
    if (buffer.storageMode != MTLStorageModeShared || offset > buffer.length || length > buffer.length - offset) return 0;
    if (length) {
        auto ptr = static_cast<uint8_t*>(buffer.contents) + offset;
        if (upload) memcpy(ptr, bytes, length); else memcpy(bytes, ptr, length);
    }
    return 1;
}
RosetteMetalHandle rosette_backend_submit(RosetteMetalBackend* b, RosetteMetalHandle pipeline,
                                          const RosetteMetalBinding* bindings, size_t count,
                                          const uint32_t groups[3], const uint32_t threads[3]) {
    if (!b || !groups || !threads || count > 16 || (count && !bindings)) return 0;
    @autoreleasepool {
        std::lock_guard lock(b->mutex);
        auto p = b->pipelines.find(pipeline);
        if (p == b->pipelines.end() || !b->next) return 0;
        RosetteMetalBackend::Flight* flight = nullptr;
        for (auto& candidate : b->flights) if (!candidate.token) { flight = &candidate; break; }
        if (!flight) return 0;
        if (!valid_dispatch(b, p->second, groups, threads)) return 0;
        for (size_t i = 0; i < count; ++i) {
            auto buffer = b->buffers.find(bindings[i].buffer);
            if (buffer == b->buffers.end() || bindings[i].offset >= buffer->second.length) return 0;
            // Concurrent submissions may write the same buffer. The caller
            // must consume the first token before reusing that buffer.
            if (in_flight(b, bindings[i].buffer)) return 0;
        }
        auto command = [b->queue commandBuffer];
        auto encoder = [command computeCommandEncoder];
        if (!command || !encoder) return 0;
        [encoder setComputePipelineState:p->second];
        for (size_t i = 0; i < count; ++i)
            [encoder setBuffer:b->buffers.at(bindings[i].buffer) offset:bindings[i].offset atIndex:i];
        [encoder dispatchThreadgroups:MTLSizeMake(groups[0], groups[1], groups[2])
            threadsPerThreadgroup:MTLSizeMake(threads[0], threads[1], threads[2])];
        [encoder endEncoding];
        flight->token = b->next++;
        flight->command = command;
        flight->count = count;
        for (size_t i = 0; i < count; ++i) flight->buffers[i] = bindings[i].buffer;
        [command commit];
        return flight->token;
    }
}
int rosette_backend_poll(RosetteMetalBackend* b, RosetteMetalHandle token, uint64_t* gpu_ns) {
    if (!b || !token) return -1;
    std::lock_guard lock(b->mutex);
    for (auto& flight : b->flights) if (flight.token == token) {
        auto status = flight.command.status;
        if (status != MTLCommandBufferStatusCompleted && status != MTLCommandBufferStatusError) return 0;
        const double start = flight.command.GPUStartTime, end = flight.command.GPUEndTime;
        if (gpu_ns) {
            *gpu_ns = 0;
            const double ns = (end - start) * 1e9;
            if (start > 0 && end >= start && ns < 18446744073709551616.0) *gpu_ns = uint64_t(ns);
        }
        flight = {};
        return status == MTLCommandBufferStatusCompleted ? 1 : -1;
    }
    return -1;
}
int rosette_backend_release_buffer(RosetteMetalBackend* b, RosetteMetalHandle handle) {
    if (!b || !handle) return 0;
    std::lock_guard lock(b->mutex);
    if (in_flight(b, handle)) return 0;
    for (const auto& pair : b->batches)
        for (size_t i = 0; i < pair.second.count; ++i) if (pair.second.buffers[i] == handle) return 0;
    return b->buffers.erase(handle) != 0;
}
int rosette_backend_save_archive(RosetteMetalBackend* b) {
    if (!b) return 0;
    @autoreleasepool {
        std::lock_guard lock(b->mutex);
        if (!b->archive || !b->archive_path.length) return 0;
        NSString* temporary = [b->archive_path stringByAppendingFormat:@".tmp-%@", NSUUID.UUID.UUIDString];
        NSError* failure = nil;
        if (![b->archive serializeToURL:[NSURL fileURLWithPath:temporary] error:&failure]) {
            ++b->stats.archive_failures; return 0;
        }
        if (rename(temporary.fileSystemRepresentation, b->archive_path.fileSystemRepresentation) != 0) {
            unlink(temporary.fileSystemRepresentation);
            ++b->stats.archive_failures; return 0;
        }
        ++b->stats.archive_saved;
        return 1;
    }
}
RosetteMetalBackendStats rosette_backend_stats(RosetteMetalBackend* b) {
    if (!b) return {};
    std::lock_guard lock(b->mutex);
    return b->stats;
}
