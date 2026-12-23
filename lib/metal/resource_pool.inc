#import "resource_pool.h"
#import "upload_layout.h"
#include <time.h>

static uint64_t RosetteUploadClock(void) {
  struct timespec t;
  if (clock_gettime(CLOCK_MONOTONIC, &t)) return 0;
  return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
}

struct RosetteMetalUploadPool {
  __strong id<MTLDevice> device;
  struct {
    __strong id<MTLBuffer> buffer;
    __strong id<MTLCommandBuffer> command;
    uint64_t generation;
    BOOL reserved;
  } slots[3];
  RosetteMetalUploadStats stats;
};

// Pool operations are serialized by the owning encoding thread. The command
// buffer status is the GPU completion proof, including terminal errors.
RosetteMetalUploadPool *rosette_metal_upload_create(id<MTLDevice> device) {
  if (!device || !device.hasUnifiedMemory) return NULL;
  RosetteMetalUploadPool *p = calloc(1, sizeof(*p));
  if (p) p->device = device;
  return p;
}
void rosette_metal_upload_destroy(RosetteMetalUploadPool *p) {
  if (!p) return;
  for (unsigned i = 0; i < 3; ++i) {
    // The owner must cancel uncommitted leases before destruction.
    if (p->slots[i].command && !p->slots[i].reserved &&
        p->slots[i].command.status < MTLCommandBufferStatusCompleted)
      [p->slots[i].command waitUntilCompleted];
    p->slots[i].command = nil;
    p->slots[i].buffer = nil;
  }
  p->device = nil;
  free(p);
}
int rosette_metal_upload_texture(RosetteMetalUploadPool *p,
    id<MTLCommandBuffer> command, id<MTLTexture> dst, const void *source,
    size_t length, size_t pitch, size_t bpp, RosetteMetalUploadLease *lease) {
  if (!p || !command || !dst || !source || !lease || command.device != p->device ||
      dst.device != p->device || command.status != MTLCommandBufferStatusNotEnqueued ||
      dst.textureType != MTLTextureType2D || dst.sampleCount != 1 ||
      dst.storageMode != MTLStorageModePrivate ||
      !rosette_upload_format_matches(dst.pixelFormat, bpp)) {
    if (p) ++p->stats.invalid;
    return 0;
  }
  RosetteUploadLayout layout;
  if (!rosette_upload_layout(dst.width, dst.height, bpp, pitch, length, &layout)) {
    ++p->stats.invalid; return 0;
  }
  unsigned slot = 0;
  for (; slot < 3; ++slot) {
    if (p->slots[slot].reserved) continue;
    id<MTLCommandBuffer> old = p->slots[slot].command;
    if (old && old.status < MTLCommandBufferStatusCompleted) continue;
    p->slots[slot].command = nil;
    break;
  }
  if (slot == 3) { ++p->stats.busy; return 0; }
  id<MTLBuffer> buffer = p->slots[slot].buffer;
  if (!buffer || buffer.length < layout.total) {
    uint64_t start = RosetteUploadClock();
    buffer = [p->device newBufferWithLength:layout.total options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeTracked];
    p->stats.allocation_ns += RosetteUploadClock() - start;
    if (!buffer) return 0;
    p->slots[slot].buffer = buffer;
    ++p->stats.allocations;
  } else ++p->stats.reuses;
  if (p->slots[slot].generation == UINT64_MAX) return 0;
  id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
  if (!blit) return 0;
  uint64_t start = RosetteUploadClock();
  for (size_t y = 0; y < dst.height; ++y)
    memcpy((char *)buffer.contents + y * layout.row, (const char *)source + y * pitch, layout.copy);
  p->stats.copy_ns += RosetteUploadClock() - start;
  [blit copyFromBuffer:buffer sourceOffset:0 sourceBytesPerRow:layout.row
      sourceBytesPerImage:layout.total sourceSize:MTLSizeMake(dst.width, dst.height, 1)
      toTexture:dst destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
  [blit endEncoding];
  p->slots[slot].command = command;
  p->slots[slot].reserved = YES;
  lease->slot = slot;
  lease->generation = ++p->slots[slot].generation;
  p->stats.bytes += layout.copy * dst.height;
  ++p->stats.copies;
  return 1;
}
static int RosetteUploadFinish(RosetteMetalUploadPool *p, RosetteMetalUploadLease l, BOOL cancel) {
  if (!p || l.slot >= 3 || !p->slots[l.slot].reserved || p->slots[l.slot].generation != l.generation) return 0;
  if (cancel && p->slots[l.slot].command.status != MTLCommandBufferStatusNotEnqueued) return 0;
  // Cancel requires the caller to discard the entire uncommitted buffer.
  if (cancel) p->slots[l.slot].command = nil;
  else if (p->slots[l.slot].command.status < MTLCommandBufferStatusCommitted) return 0;
  p->slots[l.slot].reserved = NO;
  return 1;
}
int rosette_metal_upload_commit(RosetteMetalUploadPool *p, RosetteMetalUploadLease l) { return RosetteUploadFinish(p, l, NO); }
int rosette_metal_upload_cancel(RosetteMetalUploadPool *p, RosetteMetalUploadLease l) { return RosetteUploadFinish(p, l, YES); }
RosetteMetalUploadStats rosette_metal_upload_stats(RosetteMetalUploadPool *p) { return p ? p->stats : (RosetteMetalUploadStats){0}; }

struct RosetteMetalHeap {
  __strong id<MTLDevice> device;
  __strong id<MTLHeap> heap;
  struct { __strong id<MTLTexture> texture; __strong id<MTLCommandBuffer> command; } free[16];
  uint64_t allocations, reuses, fallbacks, pending;
};
RosetteMetalHeap *rosette_metal_heap_create(id<MTLDevice> device, size_t capacity) {
  if (!device || !capacity) return NULL;
  MTLHeapDescriptor *d = [MTLHeapDescriptor new];
  d.size = capacity; d.storageMode = MTLStorageModePrivate; d.hazardTrackingMode = MTLHazardTrackingModeTracked;
  id<MTLHeap> heap = [device newHeapWithDescriptor:d];
  if (!heap) return NULL;
  RosetteMetalHeap *p = calloc(1, sizeof(*p));
  if (p) { p->device = device; p->heap = heap; }
  return p;
}
void rosette_metal_heap_destroy(RosetteMetalHeap *p) {
  if (!p) return;
  for (unsigned i = 0; i < 16; ++i) { p->free[i].texture = nil; p->free[i].command = nil; }
  p->heap = nil; p->device = nil; free(p);
}
id<MTLTexture> rosette_metal_heap_texture(RosetteMetalHeap *p, MTLTextureDescriptor *d) {
  if (!p || !d || d.storageMode != MTLStorageModePrivate || d.textureType != MTLTextureType2D ||
      d.sampleCount != 1 || d.mipmapLevelCount != 1 || d.arrayLength != 1 ||
      d.resourceOptions & MTLResourceHazardTrackingModeUntracked) return nil;
  for (unsigned i = 0; i < 16; ++i) {
    id<MTLTexture> t = p->free[i].texture;
    if (!t) continue;
    id<MTLCommandBuffer> command = p->free[i].command;
    if (command && command.status < MTLCommandBufferStatusCompleted) continue;
    // A failed submission does not establish reusable contents.
    if (command && command.status != MTLCommandBufferStatusCompleted) {
      p->free[i].texture = nil; p->free[i].command = nil; continue;
    }
    if (t.width != d.width || t.height != d.height || t.pixelFormat != d.pixelFormat ||
        t.usage != d.usage || t.cpuCacheMode != d.cpuCacheMode ||
        t.hazardTrackingMode != d.hazardTrackingMode) continue;
    p->free[i].texture = nil; p->free[i].command = nil;
    ++p->reuses;
    return t;
  }
  MTLSizeAndAlign size = [p->device heapTextureSizeAndAlignWithDescriptor:d];
  id<MTLTexture> texture = nil;
  if (size.align && size.size <= [p->heap maxAvailableSizeWithAlignment:size.align])
    texture = [p->heap newTextureWithDescriptor:d];
  if (texture) ++p->allocations;
  else { ++p->fallbacks; texture = [p->device newTextureWithDescriptor:d]; }
  return texture;
}
int rosette_metal_heap_recycle_texture(RosetteMetalHeap *p, id<MTLTexture> t,
    id<MTLCommandBuffer> command) {
  if (!p || !t || t.device != p->device || t.heap != p->heap ||
      (command && (command.device != p->device || command.status < MTLCommandBufferStatusCommitted))) return 0;
  for (unsigned i = 0; i < 16; ++i) if (p->free[i].texture == t) return 0;
  for (unsigned i = 0; i < 16; ++i) {
    if (p->free[i].texture) continue;
    p->free[i].texture = t; p->free[i].command = command;
    if (command && command.status < MTLCommandBufferStatusCompleted) ++p->pending;
    return 1;
  }
  return 0;
}
RosetteMetalHeapStats rosette_metal_heap_stats(RosetteMetalHeap *p) {
  return p ? (RosetteMetalHeapStats){p->allocations, p->reuses, p->fallbacks, p->pending} : (RosetteMetalHeapStats){0};
}
