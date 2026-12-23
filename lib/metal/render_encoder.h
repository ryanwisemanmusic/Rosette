#ifndef ROSETTE_METAL_RENDER_ENCODER_H
#define ROSETTE_METAL_RENDER_ENCODER_H
#ifdef __OBJC__
#import <Metal/Metal.h>
#include <stdint.h>
#include <stddef.h>

// All references and inline bytes are immutable for the duration of encoding. The command buffer
// must retain references (the default). Resources must belong to its device.
// This interface accepts host-owned Metal objects only.
enum { ROSETTE_METAL_RENDER_SLOTS = 8 };
struct RosetteMetalArguments;
typedef struct {
  __unsafe_unretained id<MTLBuffer> buffer;
  NSUInteger offset;
  const void *bytes;
  NSUInteger length;
  __unsafe_unretained id<MTLTexture> texture;
} RosetteMetalRenderBinding;

typedef struct {
  __unsafe_unretained id<MTLRenderPipelineState> state;
  MTLPixelFormat color_format, depth_format;
  NSUInteger samples;
} RosetteMetalRenderPipeline;

typedef struct {
  const RosetteMetalRenderPipeline *pipeline;
  __unsafe_unretained id<MTLDepthStencilState> depth;
  MTLScissorRect scissor;
  MTLPrimitiveType primitive;
  NSUInteger vertex_start, count, instance_count, base_instance;
  NSInteger base_vertex;
  BOOL has_viewport;
  MTLViewport viewport;
  MTLCullMode cull;
  MTLWinding winding;
  MTLTriangleFillMode fill;
  uint32_t stencil_reference;
  double depth_bias, slope_scale, depth_clamp;
  float blend_color[4];
  __unsafe_unretained id<MTLBuffer> indices;
  NSUInteger index_offset;
  MTLIndexType index_type;
  RosetteMetalRenderBinding vertex[ROSETTE_METAL_RENDER_SLOTS];
  RosetteMetalRenderBinding fragment[ROSETTE_METAL_RENDER_SLOTS];
  // Optional immutable snapshots. Their buffer slots must be free in the
  // corresponding ordinary bindings. Resources are declared before drawing.
  struct RosetteMetalArguments *vertex_arguments, *fragment_arguments;
} RosetteMetalRenderDraw;

typedef struct {
  __unsafe_unretained id<MTLTexture> color;
  __unsafe_unretained id<MTLTexture> depth;
  MTLLoadAction color_load, depth_load;
  MTLStoreAction color_store, depth_store;
  MTLClearColor clear_color;
  double clear_depth;
} RosetteMetalRenderPass;

// Validates the entire plan before opening an encoder. On success, ends the
// encoder. On refusal, the caller owns the uncommitted command buffer and must
// discard it. The caller controls submission, synchronization and presentation.
int rosette_metal_encode_render(id<MTLCommandBuffer> command,
    const RosetteMetalRenderPass *pass, const RosetteMetalRenderDraw *draws,
    size_t count);

typedef struct {
  RosetteMetalRenderPass pass;
  const RosetteMetalRenderDraw *draws;
  size_t count;
  // Set only after the caller has proved attachment-only ordering is sufficient.
  BOOL dependency_free;
  // Previous attachments have no external observers or aliases between passes.
  BOOL previous_attachments_unobserved;
} RosetteMetalRenderBatch;
// Consecutive host-owned passes. No submission occurs here. A failure requires
// discarding the entire uncommitted command buffer.
int rosette_metal_encode_render_batches(id<MTLCommandBuffer> command,
    const RosetteMetalRenderBatch *batches, size_t count, size_t *encoders);
#endif
#endif
