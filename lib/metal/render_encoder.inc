#import "render_encoder.h"
#import "render_validation.h"
#import "pass_merge.h"
#import "argument_commands.h"

static BOOL RosetteMetalValidArguments(RosetteMetalArguments *args,
    const RosetteMetalRenderBinding *bindings, id<MTLDevice> device,
    id<MTLTexture> color, id<MTLTexture> depth) {
  if (!args) return YES;
  NSUInteger index = rosette_metal_arguments_index(args);
  if (index >= ROSETTE_METAL_RENDER_SLOTS || rosette_metal_arguments_device(args) != device ||
      rosette_metal_arguments_uses_texture(args, color) ||
      rosette_metal_arguments_uses_texture(args, depth)) return NO;
  RosetteMetalRenderBinding b = bindings[index];
  return !b.buffer && !b.bytes && !b.texture && !b.offset && !b.length;
}

static BOOL RosetteMetalValidBinding(RosetteMetalRenderBinding b, id<MTLDevice> device) {
  if (b.buffer && b.bytes) return NO;
  if (!b.buffer && b.offset) return NO;
  if (b.buffer && (b.buffer.device != device || b.offset >= b.buffer.length)) return NO;
  if (b.bytes && (!b.length || b.length > 4096)) return NO;
  if (!b.bytes && b.length) return NO;
  if (b.texture && b.texture.device != device) return NO;
  return YES;
}

static BOOL RosetteMetalSameBufferBinding(RosetteMetalRenderBinding a,
                                         RosetteMetalRenderBinding b) {
  return a.buffer == b.buffer && a.offset == b.offset &&
         a.bytes == b.bytes && a.length == b.length;
}

int rosette_metal_encode_render(id<MTLCommandBuffer> command,
    const RosetteMetalRenderPass *pass, const RosetteMetalRenderDraw *draws,
    size_t count) {
  if (!command || !pass || !pass->color || !draws || !count || count > 65536 ||
      command.status != MTLCommandBufferStatusNotEnqueued) return 0;
  id<MTLDevice> device = command.device;
  id<MTLTexture> color = pass->color, depth = pass->depth;
  if (color.device != device || color.textureType != MTLTextureType2D ||
      color.sampleCount != 1 || (depth && (depth.device != device ||
      depth.textureType != MTLTextureType2D || depth.width != color.width ||
      depth.height != color.height || depth.sampleCount != color.sampleCount))) return 0;
  if ((pass->color_load != MTLLoadActionLoad && pass->color_load != MTLLoadActionClear &&
       pass->color_load != MTLLoadActionDontCare) ||
      (pass->color_store != MTLStoreActionStore && pass->color_store != MTLStoreActionDontCare) ||
      (depth && ((pass->depth_load != MTLLoadActionLoad && pass->depth_load != MTLLoadActionClear &&
       pass->depth_load != MTLLoadActionDontCare) ||
       (pass->depth_store != MTLStoreActionStore && pass->depth_store != MTLStoreActionDontCare)))) return 0;
  for (size_t i = 0; i < count; ++i) {
    const RosetteMetalRenderDraw *d = &draws[i];
    MTLScissorRect s = d->scissor;
    if (!d->pipeline || !d->pipeline->state || d->pipeline->state.device != device ||
        d->pipeline->color_format != color.pixelFormat ||
        d->pipeline->depth_format != (depth ? depth.pixelFormat : MTLPixelFormatInvalid) ||
        d->pipeline->samples != color.sampleCount || (d->depth && (!depth || d->depth.device != device)) ||
        !d->count || !d->instance_count ||
        !RosetteMetalValidArguments(d->vertex_arguments, d->vertex, device, color, depth) ||
        !RosetteMetalValidArguments(d->fragment_arguments, d->fragment, device, color, depth) ||
        !rosette_metal_scissor_valid(color.width, color.height, s.x, s.y, s.width, s.height) ||
        d->cull > MTLCullModeBack || d->winding > MTLWindingCounterClockwise ||
        d->fill > MTLTriangleFillModeLines ||
        (d->has_viewport && (!(d->viewport.width > 0) || !(d->viewport.height > 0) ||
         !(d->viewport.znear >= 0 && d->viewport.znear <= 1) ||
         !(d->viewport.zfar >= 0 && d->viewport.zfar <= 1) ||
         !(d->viewport.originX >= 0 && d->viewport.originY >= 0) ||
         !(d->viewport.originX + d->viewport.width <= color.width &&
           d->viewport.originY + d->viewport.height <= color.height))) ||
        (d->primitive != MTLPrimitiveTypeTriangle && d->primitive != MTLPrimitiveTypeTriangleStrip &&
         d->primitive != MTLPrimitiveTypeLine && d->primitive != MTLPrimitiveTypePoint)) return 0;
    if (d->indices) {
      NSUInteger stride = d->index_type == MTLIndexTypeUInt16 ? 2 :
                          d->index_type == MTLIndexTypeUInt32 ? 4 : 0;
      if (d->indices.device != device ||
          !rosette_metal_indices_valid(d->indices.length, d->index_offset, d->count, stride)) return 0;
    }
    for (unsigned j = 0; j < ROSETTE_METAL_RENDER_SLOTS; ++j)
      if (!RosetteMetalValidBinding(d->vertex[j], device) ||
          !RosetteMetalValidBinding(d->fragment[j], device) ||
          d->vertex[j].texture == color || d->fragment[j].texture == color ||
          (depth && (d->vertex[j].texture == depth || d->fragment[j].texture == depth))) return 0;
  }
  MTLRenderPassDescriptor *desc = [MTLRenderPassDescriptor renderPassDescriptor];
  desc.colorAttachments[0].texture = color;
  desc.colorAttachments[0].loadAction = pass->color_load;
  desc.colorAttachments[0].storeAction = pass->color_store;
  desc.colorAttachments[0].clearColor = pass->clear_color;
  if (depth) {
    desc.depthAttachment.texture = depth;
    desc.depthAttachment.loadAction = pass->depth_load;
    desc.depthAttachment.storeAction = pass->depth_store;
    desc.depthAttachment.clearDepth = pass->clear_depth;
  }
  id<MTLRenderCommandEncoder> encoder = [command renderCommandEncoderWithDescriptor:desc];
  if (!encoder) return 0;
  id<MTLRenderPipelineState> pipeline = nil;
  id<MTLDepthStencilState> depth_state = nil;
  MTLScissorRect scissor = {0};
  // Dynamic state is explicit for each draw; compare against the last draw.
  const RosetteMetalRenderDraw *previous = NULL;
  RosetteMetalRenderBinding previous_vertex[ROSETTE_METAL_RENDER_SLOTS] = {0};
  RosetteMetalRenderBinding previous_fragment[ROSETTE_METAL_RENDER_SLOTS] = {0};
  RosetteMetalArguments *previous_va = NULL, *previous_fa = NULL;
  for (size_t i = 0; i < count; ++i) {
    const RosetteMetalRenderDraw *d = &draws[i];
    if (pipeline != d->pipeline->state) {
      pipeline = d->pipeline->state;
      [encoder setRenderPipelineState:pipeline];
    }
    if (depth_state != d->depth) {
      depth_state = d->depth;
      [encoder setDepthStencilState:depth_state];
    }
    if (memcmp(&scissor, &d->scissor, sizeof(scissor))) {
      scissor = d->scissor;
      [encoder setScissorRect:scissor];
    }
    if (d->has_viewport && (!previous || !previous->has_viewport ||
        memcmp(&previous->viewport, &d->viewport, sizeof(MTLViewport))))
      [encoder setViewport:d->viewport];
    if (!d->has_viewport && previous && previous->has_viewport)
      [encoder setViewport:(MTLViewport){0, 0, (double)color.width, (double)color.height, 0, 1}];
    if (!previous || previous->cull != d->cull) [encoder setCullMode:d->cull];
    if (!previous || previous->winding != d->winding) [encoder setFrontFacingWinding:d->winding];
    if (!previous || previous->fill != d->fill) [encoder setTriangleFillMode:d->fill];
    if (!previous || previous->stencil_reference != d->stencil_reference)
      [encoder setStencilReferenceValue:d->stencil_reference];
    if (!previous || previous->depth_bias != d->depth_bias ||
        previous->slope_scale != d->slope_scale || previous->depth_clamp != d->depth_clamp)
      [encoder setDepthBias:d->depth_bias slopeScale:d->slope_scale clamp:d->depth_clamp];
    if (!previous || memcmp(previous->blend_color, d->blend_color, sizeof(d->blend_color)))
      [encoder setBlendColorRed:d->blend_color[0] green:d->blend_color[1]
                           blue:d->blend_color[2] alpha:d->blend_color[3]];
    if (d->vertex_arguments && d->vertex_arguments != previous_va)
      rosette_metal_arguments_declare(d->vertex_arguments, encoder, YES);
    if (d->fragment_arguments && d->fragment_arguments != previous_fa)
      rosette_metal_arguments_declare(d->fragment_arguments, encoder, NO);
    previous_va = d->vertex_arguments;
    previous_fa = d->fragment_arguments;
    for (unsigned j = 0; j < ROSETTE_METAL_RENDER_SLOTS; ++j) {
      RosetteMetalRenderBinding v = d->vertex[j], f = d->fragment[j];
      if (d->vertex_arguments && j == rosette_metal_arguments_index(d->vertex_arguments))
        v.buffer = rosette_metal_arguments_buffer(d->vertex_arguments);
      if (d->fragment_arguments && j == rosette_metal_arguments_index(d->fragment_arguments))
        f.buffer = rosette_metal_arguments_buffer(d->fragment_arguments);
      if (!RosetteMetalSameBufferBinding(v, previous_vertex[j])) {
        if (v.bytes) [encoder setVertexBytes:v.bytes length:v.length atIndex:j];
        else [encoder setVertexBuffer:v.buffer offset:v.offset atIndex:j];
      }
      if (v.texture != previous_vertex[j].texture) [encoder setVertexTexture:v.texture atIndex:j];
      if (!RosetteMetalSameBufferBinding(f, previous_fragment[j])) {
        if (f.bytes) [encoder setFragmentBytes:f.bytes length:f.length atIndex:j];
        else [encoder setFragmentBuffer:f.buffer offset:f.offset atIndex:j];
      }
      if (f.texture != previous_fragment[j].texture) [encoder setFragmentTexture:f.texture atIndex:j];
      previous_vertex[j] = v;
      previous_fragment[j] = f;
    }
    if (d->indices)
      [encoder drawIndexedPrimitives:d->primitive indexCount:d->count indexType:d->index_type
                          indexBuffer:d->indices indexBufferOffset:d->index_offset
                        instanceCount:d->instance_count baseVertex:d->base_vertex
                        baseInstance:d->base_instance];
    else
      [encoder drawPrimitives:d->primitive vertexStart:d->vertex_start vertexCount:d->count
                instanceCount:d->instance_count baseInstance:d->base_instance];
    previous = d;
  }
  [encoder endEncoding];
  return 1;
}

static RosetteMetalPassBoundary RosetteMetalBoundary(RosetteMetalRenderPass p, BOOL safe) {
  return (RosetteMetalPassBoundary){
    .color = (uintptr_t)(__bridge void *)p.color,
    .depth = (uintptr_t)(__bridge void *)p.depth,
    .color_load = p.color_load, .color_store = p.color_store,
    .depth_load = p.depth_load, .depth_store = p.depth_store,
    .dependency_free = safe
  };
}

int rosette_metal_encode_render_batches(id<MTLCommandBuffer> command,
    const RosetteMetalRenderBatch *batches, size_t count, size_t *encoders) {
  if (encoders) *encoders = 0;
  if (!command || !batches || !count || count > 256 ||
      command.status != MTLCommandBufferStatusNotEnqueued) return 0;
  size_t total = 0;
  for (size_t i = 0; i < count; ++i) {
    if (!batches[i].draws || !batches[i].count || batches[i].count > 65536 - total) return 0;
    total += batches[i].count;
  }
  RosetteMetalRenderDraw *joined = calloc(total, sizeof(*joined));
  if (!joined) return 0;
  size_t used = 0, opened = 0;
  int result = 1;
  for (size_t i = 0; i < count;) {
    RosetteMetalRenderPass pass = batches[i].pass;
    RosetteMetalPassBoundary boundary = RosetteMetalBoundary(pass, NO);
    size_t first = used, j = i;
    do {
      const RosetteMetalRenderBatch *batch = &batches[j];
      memcpy(joined + used, batch->draws, batch->count * sizeof(*joined));
      used += batch->count;
      pass.color_store = batch->pass.color_store;
      pass.depth_store = batch->pass.depth_store;
      ++j;
      if (j == count) break;
      RosetteMetalPassBoundary next = RosetteMetalBoundary(batches[j].pass, batches[j].dependency_free);
      boundary.color_store = pass.color_store;
      boundary.depth_store = pass.depth_store;
      if (!rosette_metal_pass_can_merge(boundary, next)) break;
    } while (1);
    // A following full clear makes the preceding store unnecessary when the
    // caller has also ruled out observers and aliases at this boundary.
    if (j < count && batches[j].dependency_free && batches[j].previous_attachments_unobserved) {
      RosetteMetalPassBoundary a = RosetteMetalBoundary(pass, NO);
      RosetteMetalPassBoundary b = RosetteMetalBoundary(batches[j].pass, YES);
      if (rosette_metal_pass_can_discard(a.color, b.color, a.color_store, b.color_load, 1))
        pass.color_store = MTLStoreActionDontCare;
      if (rosette_metal_pass_can_discard(a.depth, b.depth, a.depth_store, b.depth_load, 1))
        pass.depth_store = MTLStoreActionDontCare;
    }
    if (!rosette_metal_encode_render(command, &pass, joined + first, used - first)) {
      result = 0;
      break;
    }
    ++opened;
    i = j;
  }
  free(joined);
  if (encoders) *encoders = opened;
  return result;
}
