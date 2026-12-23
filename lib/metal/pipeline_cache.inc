#import "pipeline_cache.h"
#import "pipeline_archive.inc"

struct RosetteMetalPipelineCache {
  __strong id<MTLDevice> device;
  __strong id<MTLLibrary> library;
  __strong id<MTLBinaryArchive> archive;
  __strong NSURL *archive_path;
  BOOL archive_dirty;
  BOOL archive_loaded, archive_reported;
  uint64_t memory_hits, binary_hits, compiled;
  __strong NSMutableDictionary<NSString *, id<MTLRenderPipelineState>> *pipelines;
};

RosetteMetalPipelineCache *rosette_metal_pipeline_cache_create(
    id<MTLDevice> device, id<MTLLibrary> library, NSString *source_identity) {
  if (!device || !library || library.device != device) return NULL;
  RosetteMetalPipelineCache *cache = calloc(1, sizeof(*cache));
  if (!cache) return NULL;
  // ARC requires initialization and destruction of strong fields.
  cache->device = device;
  cache->library = library;
  NSURL *path = nil;
  cache->archive = RosetteMetalOpenArchive(device, source_identity, &path, &cache->archive_loaded);
  cache->archive_path = path;
  cache->pipelines = [NSMutableDictionary dictionary];
  return cache;
}

void rosette_metal_pipeline_cache_destroy(RosetteMetalPipelineCache *cache) {
  if (!cache) return;
  rosette_metal_pipeline_cache_flush(cache);
  cache->archive_path = nil;
  cache->pipelines = nil;
  cache->archive = nil;
  cache->library = nil;
  cache->device = nil;
  free(cache);
}

int rosette_metal_pipeline_cache_flush(RosetteMetalPipelineCache *cache) {
  if (!cache || !cache->archive || !cache->archive_path) return 0;
  @synchronized (cache->pipelines) {
    BOOL saved = NO;
    if (cache->archive_dirty) {
      if (!RosetteMetalSaveArchive(cache->archive, cache->archive_path)) return 0;
      cache->archive_dirty = NO;
      saved = YES;
    }
    if (!cache->archive_reported || saved) fprintf(stderr,
        "macho-processor: METAL GRAPHICS ARCHIVE: loaded=%s saved=%s memory_hits=%llu binary_hits=%llu compiled=%llu scope=host_owned\n",
        cache->archive_loaded ? "true" : "false", saved ? "true" : "false",
        (unsigned long long)cache->memory_hits, (unsigned long long)cache->binary_hits,
        (unsigned long long)cache->compiled);
    cache->archive_reported = YES;
    return 1;
  }
}

id<MTLRenderPipelineState> rosette_metal_pipeline_get(
    RosetteMetalPipelineCache *cache, const RosetteMetalPipelineSpec *spec,
    NSError **error) {
  if (!cache || !spec || !spec->vertex || !spec->fragment ||
      spec->color == MTLPixelFormatInvalid || !spec->samples) return nil;
  NSString *vertex = [NSString stringWithUTF8String:spec->vertex];
  NSString *fragment = [NSString stringWithUTF8String:spec->fragment];
  if (!vertex.length || !fragment.length) return nil;
  // Length-prefixed names and explicit fields avoid padding and collisions.
  NSString *key = [NSString stringWithFormat:
      @"%lu:%@%lu:%@:%lu:%lu:%lu:%lu:%d:%d:%lu:%lu:%lu:%lu:%lu:%lu:%llu:%llu",
      (unsigned long)vertex.length, vertex, (unsigned long)fragment.length, fragment,
      (unsigned long)spec->color, (unsigned long)spec->depth,
      (unsigned long)spec->samples, (unsigned long)spec->write_mask, spec->blend, spec->indirect,
      (unsigned long)spec->rgb_op, (unsigned long)spec->alpha_op,
      (unsigned long)spec->src_rgb, (unsigned long)spec->dst_rgb,
      (unsigned long)spec->src_alpha, (unsigned long)spec->dst_alpha,
      (unsigned long long)spec->resource_layout, (unsigned long long)spec->translator_version];
  @synchronized (cache->pipelines) {
    id<MTLRenderPipelineState> existing = cache->pipelines[key];
    if (existing) { ++cache->memory_hits; return existing; }
    id<MTLFunction> vf = [cache->library newFunctionWithName:vertex];
    id<MTLFunction> ff = [cache->library newFunctionWithName:fragment];
    if (!vf || !ff) return nil;
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = vf;
    desc.fragmentFunction = ff;
    desc.rasterSampleCount = spec->samples;
    desc.supportIndirectCommandBuffers = spec->indirect;
    desc.depthAttachmentPixelFormat = spec->depth;
    MTLRenderPipelineColorAttachmentDescriptor *color = desc.colorAttachments[0];
    color.pixelFormat = spec->color;
    color.writeMask = spec->write_mask;
    color.blendingEnabled = spec->blend;
    color.rgbBlendOperation = spec->rgb_op;
    color.alphaBlendOperation = spec->alpha_op;
    color.sourceRGBBlendFactor = spec->src_rgb;
    color.destinationRGBBlendFactor = spec->dst_rgb;
    color.sourceAlphaBlendFactor = spec->src_alpha;
    color.destinationAlphaBlendFactor = spec->dst_alpha;
    id<MTLRenderPipelineState> pipeline = nil;
    if (cache->archive) {
      desc.binaryArchives = @[cache->archive];
      NSError *archive_error = nil;
      pipeline = [cache->device newRenderPipelineStateWithDescriptor:desc
          options:MTLPipelineOptionFailOnBinaryArchiveMiss reflection:nil error:&archive_error];
      if (pipeline) ++cache->binary_hits;
      if (!pipeline) {
        if ([cache->archive addRenderPipelineFunctionsWithDescriptor:desc error:&archive_error])
          cache->archive_dirty = YES;
        else
          desc.binaryArchives = nil;
      }
    }
    if (!pipeline) {
      pipeline = [cache->device newRenderPipelineStateWithDescriptor:desc error:error];
      if (pipeline) ++cache->compiled;
    }
    if (pipeline) cache->pipelines[key] = pipeline;
    return pipeline;
  }
}
