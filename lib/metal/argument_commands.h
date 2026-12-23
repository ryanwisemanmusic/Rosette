#ifndef ROSETTE_METAL_ARGUMENT_COMMANDS_H
#define ROSETTE_METAL_ARGUMENT_COMMANDS_H
#ifdef __OBJC__
#import "render_encoder.h"
// Immutable argument buffer encoded against a specific Metal function and
// buffer index. The snapshot retains its indirect resources until released.
typedef struct RosetteMetalArguments RosetteMetalArguments;
typedef struct {
  NSUInteger index;
  __unsafe_unretained id<MTLBuffer> buffer;
  NSUInteger offset;
  __unsafe_unretained id<MTLTexture> texture;
  __unsafe_unretained id<MTLSamplerState> sampler;
  MTLResourceUsage usage;
} RosetteMetalArgument;
RosetteMetalArguments *rosette_metal_arguments_create(id<MTLDevice> device,
    id<MTLFunction> function, NSUInteger index, const RosetteMetalArgument *args, size_t count);
void rosette_metal_arguments_destroy(RosetteMetalArguments *args);
int rosette_metal_arguments_bind(RosetteMetalArguments *args,
    id<MTLRenderCommandEncoder> encoder, BOOL vertex);
id<MTLBuffer> rosette_metal_arguments_buffer(RosetteMetalArguments *args);
NSUInteger rosette_metal_arguments_index(RosetteMetalArguments *args);
id<MTLDevice> rosette_metal_arguments_device(RosetteMetalArguments *args);
int rosette_metal_arguments_uses_texture(RosetteMetalArguments *args, id<MTLTexture> texture);
int rosette_metal_arguments_declare(RosetteMetalArguments *args,
    id<MTLRenderCommandEncoder> encoder, BOOL vertex);
// Bounded cache owns snapshots until destruction. Calls must be serialized.
// The caller supplies indices and resource types matching the function's ABI.
typedef struct RosetteMetalArgumentCache RosetteMetalArgumentCache;
RosetteMetalArgumentCache *rosette_metal_argument_cache_create(id<MTLDevice> device);
void rosette_metal_argument_cache_destroy(RosetteMetalArgumentCache *cache);
typedef struct { uint64_t hits, misses, refused; } RosetteMetalArgumentStats;
RosetteMetalArgumentStats rosette_metal_argument_cache_stats(RosetteMetalArgumentCache *cache);
RosetteMetalArguments *rosette_metal_argument_cache_get(RosetteMetalArgumentCache *cache,
    id<MTLFunction> function, NSUInteger index, const RosetteMetalArgument *args, size_t count);

// Immutable draw sequence. Only fixed, full-target viewport/scissor and
// buffer-backed bindings are admitted. The pipeline must opt into ICBs.
typedef struct RosetteMetalDrawCommands RosetteMetalDrawCommands;
RosetteMetalDrawCommands *rosette_metal_draw_commands_create(id<MTLDevice> device,
    const RosetteMetalRenderDraw *draws, size_t count, NSUInteger width, NSUInteger height);
void rosette_metal_draw_commands_destroy(RosetteMetalDrawCommands *commands);
int rosette_metal_draw_commands_encode(RosetteMetalDrawCommands *commands,
    id<MTLRenderCommandEncoder> encoder);
// Opens a color-only pass for a fixed-size, full-target command sequence.
// The caller owns submission and must discard the command buffer on refusal.
int rosette_metal_encode_indirect_render(id<MTLCommandBuffer> command,
    const RosetteMetalRenderPass *pass, RosetteMetalDrawCommands *commands);
#endif
#endif
