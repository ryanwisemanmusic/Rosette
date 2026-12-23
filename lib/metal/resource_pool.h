#ifndef ROSETTE_METAL_RESOURCE_POOL_H
#define ROSETTE_METAL_RESOURCE_POOL_H
#ifdef __OBJC__
#import <Metal/Metal.h>

// Host-owned resources only. A lease belongs to one uncommitted command
// buffer. Submit it with that buffer, or cancel it before committing.
typedef struct RosetteMetalUploadPool RosetteMetalUploadPool;
typedef struct { uint32_t slot; uint64_t generation; } RosetteMetalUploadLease;
typedef struct {
  uint64_t bytes, copies, allocations, reuses, busy, invalid;
  uint64_t copy_ns, allocation_ns;
} RosetteMetalUploadStats;
RosetteMetalUploadPool *rosette_metal_upload_create(id<MTLDevice> device);
void rosette_metal_upload_destroy(RosetteMetalUploadPool *pool);
// Copies rows into shared staging storage and encodes a blit to a private 2D
// texture. The destination must be owned by the caller and on the same device.
int rosette_metal_upload_texture(RosetteMetalUploadPool *pool,
    id<MTLCommandBuffer> command, id<MTLTexture> destination,
    const void *source, size_t length, size_t pitch, size_t bytes_per_pixel,
    RosetteMetalUploadLease *lease);
int rosette_metal_upload_commit(RosetteMetalUploadPool *pool, RosetteMetalUploadLease lease);
int rosette_metal_upload_cancel(RosetteMetalUploadPool *pool, RosetteMetalUploadLease lease);
RosetteMetalUploadStats rosette_metal_upload_stats(RosetteMetalUploadPool *pool);

// The private, tracked heap is bounded. Unsupported descriptors and exhaustion
// fall back to a normal device allocation. Returned textures are retained.
typedef struct RosetteMetalHeap RosetteMetalHeap;
RosetteMetalHeap *rosette_metal_heap_create(id<MTLDevice> device, size_t capacity);
void rosette_metal_heap_destroy(RosetteMetalHeap *heap);
id<MTLTexture> rosette_metal_heap_texture(RosetteMetalHeap *heap,
    MTLTextureDescriptor *descriptor) NS_RETURNS_RETAINED;
// Return a host-owned texture to the bounded pool. A non-null command
// protects it until completion. Null asserts there is no outstanding GPU use.
// The caller must relinquish its use after a successful return.
int rosette_metal_heap_recycle_texture(RosetteMetalHeap *heap, id<MTLTexture> texture,
    id<MTLCommandBuffer> command);
typedef struct { uint64_t allocations, reuses, fallbacks, pending; } RosetteMetalHeapStats;
RosetteMetalHeapStats rosette_metal_heap_stats(RosetteMetalHeap *heap);
#endif
#endif
