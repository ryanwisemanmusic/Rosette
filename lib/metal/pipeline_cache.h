#ifndef ROSETTE_METAL_PIPELINE_CACHE_H
#define ROSETTE_METAL_PIPELINE_CACHE_H
#ifdef __OBJC__
#import <Metal/Metal.h>

// A cache owns one immutable shader library and one device. Its returned
// pipelines remain valid until the cache is released. The caller owns the cache.
typedef struct RosetteMetalPipelineCache RosetteMetalPipelineCache;
typedef struct {
  const char *vertex, *fragment;
  MTLPixelFormat color, depth;
  NSUInteger samples;
  uint64_t resource_layout, translator_version;
  MTLColorWriteMask write_mask;
  BOOL blend;
  BOOL indirect;
  MTLBlendOperation rgb_op, alpha_op;
  MTLBlendFactor src_rgb, dst_rgb, src_alpha, dst_alpha;
} RosetteMetalPipelineSpec;

RosetteMetalPipelineCache *rosette_metal_pipeline_cache_create(
    id<MTLDevice> device, id<MTLLibrary> library, NSString *source_identity);
void rosette_metal_pipeline_cache_destroy(RosetteMetalPipelineCache *cache);
// Persist newly added functions without waiting for cache destruction.
int rosette_metal_pipeline_cache_flush(RosetteMetalPipelineCache *cache);
id<MTLRenderPipelineState> rosette_metal_pipeline_get(
    RosetteMetalPipelineCache *cache, const RosetteMetalPipelineSpec *spec,
    NSError **error);
#endif
#endif
