#import "argument_commands.h"
#import "render_validation.h"

struct RosetteMetalArguments {
  __strong id<MTLDevice> device;
  __strong id<MTLBuffer> buffer;
  __strong NSArray *resources;
  __strong NSData *usages;
  NSUInteger index;
};
RosetteMetalArguments *rosette_metal_arguments_create(id<MTLDevice> device,
    id<MTLFunction> function, NSUInteger index, const RosetteMetalArgument *args, size_t count) {
  if (!device || !function || function.device != device || !args || !count || count > 64 || index >= 31) return NULL;
  id<MTLArgumentEncoder> encoder = [function newArgumentEncoderWithBufferIndex:index];
  if (!encoder || !encoder.encodedLength || encoder.encodedLength > 65536) return NULL;
  NSMutableArray *resources = [NSMutableArray array];
  MTLResourceUsage usages[64];
  for (size_t i = 0; i < count; ++i) {
    const RosetteMetalArgument a = args[i];
    if (a.index >= 256 || (!!a.buffer + !!a.texture + !!a.sampler) != 1 ||
        (a.buffer && (a.buffer.device != device || a.offset >= a.buffer.length)) ||
        (a.texture && a.texture.device != device) || (a.sampler && a.sampler.device != device) ||
        (a.offset && !a.buffer) || !a.usage || (a.usage & ~(MTLResourceUsageRead | MTLResourceUsageWrite))) return NULL;
    for (size_t j = 0; j < i; ++j) if (args[j].index == a.index) return NULL;
    [resources addObject:a.buffer ?: (id)(a.texture ?: (id)a.sampler)];
    usages[i] = a.usage;
  }
  id<MTLBuffer> buffer = [device newBufferWithLength:encoder.encodedLength options:MTLResourceStorageModeShared];
  if (!buffer) return NULL;
  [encoder setArgumentBuffer:buffer offset:0];
  for (size_t i = 0; i < count; ++i) {
    const RosetteMetalArgument a = args[i];
    if (a.buffer) [encoder setBuffer:a.buffer offset:a.offset atIndex:a.index];
    else if (a.texture) [encoder setTexture:a.texture atIndex:a.index];
    else [encoder setSamplerState:a.sampler atIndex:a.index];
  }
  RosetteMetalArguments *out = calloc(1, sizeof(*out));
  if (!out) return NULL;
  out->device = device; out->buffer = buffer; out->resources = resources;
  out->usages = [NSData dataWithBytes:usages length:count * sizeof(*usages)]; out->index = index;
  return out;
}
void rosette_metal_arguments_destroy(RosetteMetalArguments *p) {
  if (!p) return;
  p->resources = nil; p->usages = nil; p->buffer = nil; p->device = nil; free(p);
}
id<MTLBuffer> rosette_metal_arguments_buffer(RosetteMetalArguments *p) { return p ? p->buffer : nil; }
NSUInteger rosette_metal_arguments_index(RosetteMetalArguments *p) { return p ? p->index : NSUIntegerMax; }
id<MTLDevice> rosette_metal_arguments_device(RosetteMetalArguments *p) { return p ? p->device : nil; }
int rosette_metal_arguments_uses_texture(RosetteMetalArguments *p, id<MTLTexture> texture) {
  return p && texture && [p->resources containsObject:texture];
}
int rosette_metal_arguments_declare(RosetteMetalArguments *p, id<MTLRenderCommandEncoder> encoder, BOOL vertex) {
  if (!p || !encoder) return 0;
  const MTLResourceUsage *usage = p->usages.bytes;
  MTLRenderStages stages = vertex ? MTLRenderStageVertex : MTLRenderStageFragment;
  for (NSUInteger i = 0; i < p->resources.count; ++i) {
    id resource = p->resources[i];
    if ([resource conformsToProtocol:@protocol(MTLResource)])
      [encoder useResource:resource usage:usage[i] stages:stages];
  }
  return 1;
}
int rosette_metal_arguments_bind(RosetteMetalArguments *p, id<MTLRenderCommandEncoder> encoder, BOOL vertex) {
  if (!rosette_metal_arguments_declare(p, encoder, vertex)) return 0;
  if (vertex) [encoder setVertexBuffer:p->buffer offset:0 atIndex:p->index];
  else [encoder setFragmentBuffer:p->buffer offset:0 atIndex:p->index];
  return 1;
}

struct RosetteMetalDrawCommands {
  __strong id<MTLIndirectCommandBuffer> commands;
  __strong NSArray *resources;
  __strong id<MTLDevice> device;
  NSUInteger count, width, height;
  MTLPixelFormat color;
};
static BOOL RosetteMetalIndirectArguments(RosetteMetalArguments *args,
    id<MTLDevice> device, const RosetteMetalRenderBinding *bindings, NSMutableArray *resources) {
  if (!args) return YES;
  if (args->device != device || args->index >= ROSETTE_METAL_RENDER_SLOTS) return NO;
  RosetteMetalRenderBinding b = bindings[args->index];
  if (b.buffer || b.bytes || b.texture || b.offset || b.length) return NO;
  const MTLResourceUsage *usages = args->usages.bytes;
  for (NSUInteger i = 0; i < args->resources.count; ++i) {
    // The indirect command's resource declaration below is read-only.
    if (usages[i] != MTLResourceUsageRead) return NO;
  }
  [resources addObject:args->buffer];
  [resources addObjectsFromArray:args->resources];
  return YES;
}
RosetteMetalDrawCommands *rosette_metal_draw_commands_create(id<MTLDevice> device,
    const RosetteMetalRenderDraw *draws, size_t count, NSUInteger width, NSUInteger height) {
  if (!device || !draws || !count || count > 256 || !width || !height) return NULL;
  // Ordered draws may depend on prior writes. Older systems cannot encode
  // the per-command barrier used by this implementation.
  if (@available(macOS 14.0, *)) {} else if (count > 1) return NULL;
  NSMutableArray *resources = [NSMutableArray array];
  for (size_t i = 0; i < count; ++i) {
    const RosetteMetalRenderDraw *d = &draws[i];
    if (!RosetteMetalIndirectArguments(d->vertex_arguments, device, d->vertex, resources) ||
        !RosetteMetalIndirectArguments(d->fragment_arguments, device, d->fragment, resources)) return NULL;
    if (!d->pipeline || !d->pipeline->state || d->pipeline->state.device != device ||
        !d->pipeline->state.supportIndirectCommandBuffers || !d->count || !d->instance_count ||
        d->pipeline->samples != 1 || d->pipeline->depth_format != MTLPixelFormatInvalid ||
        (i && d->pipeline->color_format != draws[0].pipeline->color_format) ||
        d->has_viewport || d->depth || d->scissor.x || d->scissor.y ||
        d->scissor.width != width || d->scissor.height != height ||
        d->cull || d->winding || d->fill || d->stencil_reference || d->depth_bias || d->slope_scale || d->depth_clamp ||
        d->blend_color[0] || d->blend_color[1] || d->blend_color[2] || d->blend_color[3] ||
        (d->primitive != MTLPrimitiveTypeTriangle && d->primitive != MTLPrimitiveTypeTriangleStrip &&
         d->primitive != MTLPrimitiveTypeLine && d->primitive != MTLPrimitiveTypePoint)) return NULL;
    if (d->indices) {
      NSUInteger stride = d->index_type == MTLIndexTypeUInt16 ? 2 : d->index_type == MTLIndexTypeUInt32 ? 4 : 0;
      if (d->indices.device != device || !rosette_metal_indices_valid(d->indices.length, d->index_offset, d->count, stride)) return NULL;
      [resources addObject:d->indices];
    }
    [resources addObject:d->pipeline->state];
    for (unsigned j = 0; j < ROSETTE_METAL_RENDER_SLOTS; ++j) {
      const RosetteMetalRenderBinding bindings[] = {d->vertex[j], d->fragment[j]};
      for (unsigned k = 0; k < 2; ++k) {
        RosetteMetalRenderBinding b = bindings[k];
        if (b.bytes || b.length || b.texture || (!b.buffer && b.offset) ||
            (b.buffer && (b.buffer.device != device || b.offset >= b.buffer.length))) return NULL;
        if (b.buffer) [resources addObject:b.buffer];
      }
    }
  }
  MTLIndirectCommandBufferDescriptor *desc = [MTLIndirectCommandBufferDescriptor new];
  desc.commandTypes = MTLIndirectCommandTypeDraw | MTLIndirectCommandTypeDrawIndexed;
  desc.inheritPipelineState = NO; desc.inheritBuffers = NO;
  desc.maxVertexBufferBindCount = ROSETTE_METAL_RENDER_SLOTS;
  desc.maxFragmentBufferBindCount = ROSETTE_METAL_RENDER_SLOTS;
  id<MTLIndirectCommandBuffer> icb = [device newIndirectCommandBufferWithDescriptor:desc maxCommandCount:count options:MTLResourceStorageModePrivate];
  if (!icb) return NULL;
  for (size_t i = 0; i < count; ++i) {
    const RosetteMetalRenderDraw *d = &draws[i];
    id<MTLIndirectRenderCommand> c = [icb indirectRenderCommandAtIndex:i];
    [c setRenderPipelineState:d->pipeline->state];
    if (d->vertex_arguments) [c setVertexBuffer:d->vertex_arguments->buffer offset:0 atIndex:d->vertex_arguments->index];
    if (d->fragment_arguments) [c setFragmentBuffer:d->fragment_arguments->buffer offset:0 atIndex:d->fragment_arguments->index];
    for (unsigned j = 0; j < ROSETTE_METAL_RENDER_SLOTS; ++j) {
      if (d->vertex[j].buffer) [c setVertexBuffer:d->vertex[j].buffer offset:d->vertex[j].offset atIndex:j];
      if (d->fragment[j].buffer) [c setFragmentBuffer:d->fragment[j].buffer offset:d->fragment[j].offset atIndex:j];
    }
    if (@available(macOS 14.0, *)) [c setBarrier];
    if (d->indices) [c drawIndexedPrimitives:d->primitive indexCount:d->count indexType:d->index_type
        indexBuffer:d->indices indexBufferOffset:d->index_offset instanceCount:d->instance_count
        baseVertex:d->base_vertex baseInstance:d->base_instance];
    else [c drawPrimitives:d->primitive vertexStart:d->vertex_start vertexCount:d->count
        instanceCount:d->instance_count baseInstance:d->base_instance];
  }
  RosetteMetalDrawCommands *out = calloc(1, sizeof(*out));
  if (!out) return NULL;
  out->commands = icb; out->resources = resources; out->count = count;
  out->device = device; out->width = width; out->height = height;
  out->color = draws[0].pipeline->color_format;
  return out;
}
void rosette_metal_draw_commands_destroy(RosetteMetalDrawCommands *p) {
  if (!p) return;
  p->commands = nil; p->resources = nil; p->device = nil; free(p);
}
int rosette_metal_draw_commands_encode(RosetteMetalDrawCommands *p, id<MTLRenderCommandEncoder> encoder) {
  if (!p || !encoder) return 0;
  [encoder useResource:p->commands usage:MTLResourceUsageRead stages:MTLRenderStageVertex | MTLRenderStageFragment];
  for (id r in p->resources) if ([r conformsToProtocol:@protocol(MTLResource)])
    [encoder useResource:r usage:MTLResourceUsageRead stages:MTLRenderStageVertex | MTLRenderStageFragment];
  [encoder executeCommandsInBuffer:p->commands withRange:NSMakeRange(0, p->count)];
  return 1;
}

int rosette_metal_encode_indirect_render(id<MTLCommandBuffer> command,
    const RosetteMetalRenderPass *pass, RosetteMetalDrawCommands *p) {
  if (!command || !pass || !p || !pass->color || pass->depth ||
      command.status != MTLCommandBufferStatusNotEnqueued || command.device != p->device ||
      pass->color.device != p->device || pass->color.width != p->width ||
      pass->color.height != p->height || pass->color.sampleCount != 1 || pass->color.pixelFormat != p->color ||
      (pass->color_load != MTLLoadActionLoad && pass->color_load != MTLLoadActionClear &&
       pass->color_load != MTLLoadActionDontCare) ||
      (pass->color_store != MTLStoreActionStore && pass->color_store != MTLStoreActionDontCare)) return 0;
  MTLRenderPassDescriptor *desc = [MTLRenderPassDescriptor renderPassDescriptor];
  desc.colorAttachments[0].texture = pass->color;
  desc.colorAttachments[0].loadAction = pass->color_load;
  desc.colorAttachments[0].storeAction = pass->color_store;
  desc.colorAttachments[0].clearColor = pass->clear_color;
  id<MTLRenderCommandEncoder> encoder = [command renderCommandEncoderWithDescriptor:desc];
  if (!encoder) return 0;
  int result = rosette_metal_draw_commands_encode(p, encoder);
  [encoder endEncoding];
  return result;
}

struct RosetteMetalArgumentCache {
  __strong id<MTLDevice> device;
  struct {
    __strong id<MTLFunction> function;
    RosetteMetalArguments *snapshot;
    NSUInteger index;
    size_t count;
    RosetteMetalArgument args[64];
  } entries[64];
  size_t count;
  RosetteMetalArgumentStats stats;
};
RosetteMetalArgumentCache *rosette_metal_argument_cache_create(id<MTLDevice> device) {
  if (!device) return NULL;
  RosetteMetalArgumentCache *p = calloc(1, sizeof(*p));
  if (p) p->device = device;
  return p;
}
void rosette_metal_argument_cache_destroy(RosetteMetalArgumentCache *p) {
  if (!p) return;
  for (size_t i = 0; i < p->count; ++i) {
    rosette_metal_arguments_destroy(p->entries[i].snapshot);
    p->entries[i].function = nil;
  }
  p->device = nil; free(p);
}
RosetteMetalArguments *rosette_metal_argument_cache_get(RosetteMetalArgumentCache *p,
    id<MTLFunction> function, NSUInteger index, const RosetteMetalArgument *args, size_t count) {
  if (!p || !function || !args || !count || count > 64) return NULL;
  for (size_t i = 0; i < p->count; ++i) {
    if (p->entries[i].function != function || p->entries[i].index != index || p->entries[i].count != count) continue;
    size_t j = 0;
    for (; j < count; ++j) {
      RosetteMetalArgument a = args[j], b = p->entries[i].args[j];
      if (a.index != b.index || a.buffer != b.buffer || a.offset != b.offset ||
          a.texture != b.texture || a.sampler != b.sampler || a.usage != b.usage) break;
    }
    if (j == count) { ++p->stats.hits; return p->entries[i].snapshot; }
  }
  ++p->stats.misses;
  if (p->count == 64) { ++p->stats.refused; return NULL; }
  RosetteMetalArguments *snapshot = rosette_metal_arguments_create(p->device, function, index, args, count);
  if (!snapshot) { ++p->stats.refused; return NULL; }
  size_t i = p->count++;
  p->entries[i].function = function; p->entries[i].index = index;
  p->entries[i].count = count; p->entries[i].snapshot = snapshot;
  memcpy(p->entries[i].args, args, count * sizeof(*args));
  return snapshot;
}
RosetteMetalArgumentStats rosette_metal_argument_cache_stats(RosetteMetalArgumentCache *p) {
  return p ? p->stats : (RosetteMetalArgumentStats){0};
}
