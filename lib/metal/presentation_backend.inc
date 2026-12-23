// Native compositor for Rosette-owned, CPU-readable frame handoffs.
// Called on the AppKit main thread. Vulkan images and queues never enter here.
#import "presentation_plan.h"

static id<MTLDevice> rosette_present_device;
static id<MTLRenderPipelineState> rosette_present_pipeline;
static id<MTLRenderPipelineState> rosette_present_argument_pipeline;
static id<MTLFunction> rosette_present_argument_function;
static RosetteMetalArgumentCache *rosette_present_arguments;
static id<MTLRenderPipelineState> rosette_present_indirect_pipeline;
static id<MTLBuffer> rosette_present_plan_buffer;
static RosetteMetalDrawCommands *rosette_present_commands;
static NSUInteger rosette_present_command_width, rosette_present_command_height;
static BOOL rosette_present_indirect_refused;
static RosetteMetalPipelineCache *rosette_present_cache;
static id<MTLTexture> rosette_present_texture;
static RosetteMetalUploadPool *rosette_present_uploads;
static RosetteMetalHeap *rosette_present_heap;
static BOOL rosette_present_pipeline_attempted;
static uint64_t rosette_present_native_count, rosette_present_fallback_count;
static uint64_t rosette_present_failure_count;
static uint64_t rosette_present_completion_wait_ns;

static void RosetteMetalPresentationReset(void) {
  rosette_metal_draw_commands_destroy(rosette_present_commands);
  rosette_present_commands = NULL;
  rosette_present_plan_buffer = nil;
  rosette_present_indirect_pipeline = nil;
  rosette_present_command_width = rosette_present_command_height = 0;
  rosette_present_indirect_refused = NO;
  rosette_present_texture = nil;
  rosette_metal_argument_cache_destroy(rosette_present_arguments);
  rosette_present_arguments = NULL;
  rosette_present_argument_function = nil;
  rosette_present_argument_pipeline = nil;
  rosette_metal_upload_destroy(rosette_present_uploads);
  rosette_present_uploads = NULL;
  rosette_metal_heap_destroy(rosette_present_heap);
  rosette_present_heap = NULL;
  rosette_present_pipeline = nil;
  rosette_metal_pipeline_cache_destroy(rosette_present_cache);
  rosette_present_cache = NULL;
  rosette_present_device = nil;
  rosette_present_pipeline_attempted = NO;
}

static NSString *RosetteMetalPresentationSource(void) {
  // Read the original byte values through linear UNORM textures. The source
  // formats labelled sRGB are intentionally treated as bytes, matching the
  // existing CPU frame handoff contract.
  return @"#include <metal_stdlib>\n"
          "using namespace metal;\n"
          "struct Plan { uint sw, sh, ox, oy, ow, oh, sx, sy, scale, flip; };\n"
          "struct PresentArguments { texture2d<float, access::read> src [[id(0)]]; };\n"
          "vertex float4 rosette_present_vertex(uint i [[vertex_id]]) {\n"
          "  float2 p = float2((i << 1) & 2, i & 2);\n"
          "  return float4(p * 2.0 - 1.0, 0.0, 1.0);\n"
          "}\n"
          "fragment float4 rosette_present_fragment(float4 pos [[position]],\n"
          "    texture2d<float, access::read> src [[texture(0)]],\n"
          "    constant Plan &p [[buffer(0)]]) {\n"
          "  uint2 q = uint2(pos.xy) - uint2(p.ox, p.oy);\n"
          "  uint x = p.scale ? q.x * p.sw / p.ow : p.sx + q.x;\n"
          "  uint y = p.scale ? q.y * p.sh / p.oh : p.sy + q.y;\n"
          "  if (p.flip) y = p.sh - 1 - y;\n"
          "  return src.read(uint2(x, y));\n"
          "}\n"
          "fragment float4 rosette_present_fragment_args(float4 pos [[position]],\n"
          "    constant PresentArguments &args [[buffer(1)]], constant Plan &p [[buffer(0)]]) {\n"
          "  uint2 q = uint2(pos.xy) - uint2(p.ox, p.oy);\n"
          "  uint x = p.scale ? q.x * p.sw / p.ow : p.sx + q.x;\n"
          "  uint y = p.scale ? q.y * p.sh / p.oh : p.sy + q.y;\n"
          "  if (p.flip) y = p.sh - 1 - y;\n"
          "  return args.src.read(uint2(x, y));\n"
          "}\n";
}

static BOOL RosetteMetalPresentationPipeline(id<MTLDevice> device) {
  if (rosette_present_device != device) {
    RosetteMetalPresentationReset();
    rosette_present_device = device;
  }
  if (rosette_present_pipeline_attempted) return rosette_present_pipeline != nil;
  rosette_present_pipeline_attempted = YES;
  if (![device supportsFamily:MTLGPUFamilyApple1]) return NO;
  rosette_present_uploads = rosette_metal_upload_create(device);
  rosette_present_heap = rosette_metal_heap_create(device, 64u * 1024u * 1024u);
  NSError *error = nil;
  NSString *source = RosetteMetalPresentationSource();
  id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
  if (!library) return NO;
  rosette_present_cache = rosette_metal_pipeline_cache_create(device, library, source);
  RosetteMetalPipelineSpec spec = {
    .vertex = "rosette_present_vertex", .fragment = "rosette_present_fragment",
    .color = MTLPixelFormatBGRA8Unorm, .depth = MTLPixelFormatInvalid,
    .samples = 1, .write_mask = MTLColorWriteMaskAll, .resource_layout = 1, .translator_version = 1
  };
  rosette_present_pipeline = rosette_metal_pipeline_get(rosette_present_cache, &spec, &error);
  // Keep the original pipeline available if argument encoding is unsupported.
  if (rosette_present_pipeline) {
    rosette_present_argument_function = [library newFunctionWithName:@"rosette_present_fragment_args"];
    if (rosette_present_argument_function) {
      spec.fragment = "rosette_present_fragment_args";
      spec.resource_layout = 2;
      rosette_present_argument_pipeline = rosette_metal_pipeline_get(rosette_present_cache, &spec, &error);
      if (rosette_present_argument_pipeline)
        rosette_present_arguments = rosette_metal_argument_cache_create(device);
      const char *indirect = getenv("ROSETTE_METAL_INDIRECT_COMMANDS");
      if (rosette_present_arguments && indirect && !strcmp(indirect, "1")) {
        spec.indirect = YES;
        rosette_present_indirect_pipeline = rosette_metal_pipeline_get(rosette_present_cache, &spec, &error);
      }
    }
  }
  // Save the compositor pipelines immediately so a later run can
  // use the archive even if the application exits without closing the window.
  if (rosette_present_pipeline) rosette_metal_pipeline_cache_flush(rosette_present_cache);
  if (!rosette_present_pipeline)
    fprintf(stderr, "macho-processor: METAL FRAME COMPOSITOR: pipeline unavailable: %s\n",
            error.localizedDescription.UTF8String ?: "unknown");
  return rosette_present_pipeline != nil;
}

// 0 means no work was committed and the CPU path may be used. -1 means
// submission occurred and failed. 1 means the drawable command completed.
static int RosetteMetalPresentOwnedFrame(id<MTLDevice> device,
    id<MTLCommandQueue> queue, id<CAMetalDrawable> drawable, const uint8_t *pixels,
    uint64_t pitch, uint32_t format, const RosetteMetalPresentationPlan *plan) {
  if (!device || !queue || !drawable || !pixels || !plan ||
      drawable.texture.pixelFormat != MTLPixelFormatBGRA8Unorm ||
      pitch > NSUIntegerMax || pitch % 4 || !RosetteMetalPresentationPipeline(device))
    return 0;
  MTLPixelFormat pixel_format = (format == 37 || format == 43)
      ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatBGRA8Unorm;
  if (!rosette_present_texture || rosette_present_texture.width != plan->source_width ||
      rosette_present_texture.height != plan->source_height ||
      rosette_present_texture.pixelFormat != pixel_format) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:pixel_format width:plan->source_width
                                    height:plan->source_height mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> texture = rosette_metal_heap_texture(rosette_present_heap, desc);
    if (!texture) texture = [device newTextureWithDescriptor:desc];
    if (!texture) return 0;
    // Previous compositor submissions have completed before this call.
    rosette_metal_heap_recycle_texture(rosette_present_heap, rosette_present_texture, nil);
    // Cached snapshots retain the old texture. Drop them when it changes.
    rosette_metal_draw_commands_destroy(rosette_present_commands);
    rosette_present_commands = NULL;
    rosette_present_plan_buffer = nil;
    rosette_present_indirect_refused = NO;
    rosette_metal_argument_cache_destroy(rosette_present_arguments);
    rosette_present_arguments = rosette_present_argument_pipeline ? rosette_metal_argument_cache_create(device) : NULL;
    rosette_present_texture = texture;
  }
  id<MTLCommandBuffer> command = [queue commandBuffer];
  if (!command) return 0;
  RosetteMetalUploadLease lease = {0};
  if (!plan->source_height || pitch > SIZE_MAX / plan->source_height || !rosette_metal_upload_texture(
      rosette_present_uploads, command, rosette_present_texture, pixels,
      (size_t)pitch * plan->source_height, (size_t)pitch, 4, &lease)) {
    RosetteMetalUploadStats stats = rosette_metal_upload_stats(rosette_present_uploads);
    if (stats.busy && (stats.busy == 1 || (stats.busy & 255) == 0))
      fprintf(stderr, "macho-processor: METAL HOST UPLOAD: busy=%llu invalid=%llu scope=host_compositor\n",
          (unsigned long long)stats.busy, (unsigned long long)stats.invalid);
    return 0;
  }
  RosetteMetalRenderPipeline pipeline = {
    .state = rosette_present_pipeline, .color_format = MTLPixelFormatBGRA8Unorm,
    .depth_format = MTLPixelFormatInvalid, .samples = 1
  };
  RosetteMetalRenderPass pass = {
    .color = drawable.texture, .color_load = MTLLoadActionClear,
    .color_store = MTLStoreActionStore, .clear_color = MTLClearColorMake(0, 0, 0, 0)
  };
  RosetteMetalRenderDraw draw = {
    .pipeline = &pipeline,
    .scissor = {plan->output_x, plan->output_y, plan->output_width, plan->output_height},
    .primitive = MTLPrimitiveTypeTriangle, .count = 3, .instance_count = 1
  };
  draw.fragment[0].texture = rosette_present_texture;
  draw.fragment[0].bytes = plan;
  draw.fragment[0].length = sizeof(*plan);
  if (rosette_present_arguments) {
    RosetteMetalArgument arg = {
      .index = 0, .texture = rosette_present_texture, .usage = MTLResourceUsageRead
    };
    RosetteMetalArguments *snapshot = rosette_metal_argument_cache_get(
        rosette_present_arguments, rosette_present_argument_function, 1, &arg, 1);
    if (snapshot) {
      pipeline.state = rosette_present_argument_pipeline;
      draw.fragment[0].texture = nil;
      draw.fragment_arguments = snapshot;
    }
  }
  BOOL encoded = NO;
  if (rosette_present_indirect_pipeline && draw.fragment_arguments &&
      !plan->output_x && !plan->output_y && plan->output_width == drawable.texture.width &&
      plan->output_height == drawable.texture.height) {
    NSUInteger width = drawable.texture.width, height = drawable.texture.height;
    if (rosette_present_commands && (width != rosette_present_command_width || height != rosette_present_command_height)) {
      rosette_metal_draw_commands_destroy(rosette_present_commands);
      rosette_present_commands = NULL;
      rosette_present_plan_buffer = nil;
    }
    if (!rosette_present_commands && !rosette_present_indirect_refused) {
      rosette_present_plan_buffer = [device newBufferWithLength:sizeof(*plan) options:MTLResourceStorageModeShared];
      if (rosette_present_plan_buffer) {
        RosetteMetalRenderPipeline indirect_pipeline = pipeline;
        indirect_pipeline.state = rosette_present_indirect_pipeline;
        RosetteMetalRenderDraw indirect_draw = draw;
        indirect_draw.pipeline = &indirect_pipeline;
        indirect_draw.fragment[0].bytes = NULL;
        indirect_draw.fragment[0].length = 0;
        indirect_draw.fragment[0].buffer = rosette_present_plan_buffer;
        rosette_present_commands = rosette_metal_draw_commands_create(device, &indirect_draw, 1, width, height);
        rosette_present_command_width = width;
        rosette_present_command_height = height;
      }
      if (!rosette_present_commands) rosette_present_indirect_refused = YES;
    }
    if (rosette_present_commands) {
      // The compositor waits for completion before returning, so the
      // preceding use of this shared buffer has already finished.
      memcpy(rosette_present_plan_buffer.contents, plan, sizeof(*plan));
      encoded = rosette_metal_encode_indirect_render(command, &pass, rosette_present_commands);
    }
  }
  if (!encoded) encoded = rosette_metal_encode_render(command, &pass, &draw, 1);
  if (!encoded) {
    rosette_metal_upload_cancel(rosette_present_uploads, lease);
    return 0;
  }
  [command presentDrawable:drawable];
  [command commit];
  rosette_metal_upload_commit(rosette_present_uploads, lease);
  // The existing handoff promises completion on return.
  uint64_t wait_start = RosetteUploadClock();
  [command waitUntilCompleted];
  rosette_present_completion_wait_ns += RosetteUploadClock() - wait_start;
  RosetteMetalUploadStats uploads = rosette_metal_upload_stats(rosette_present_uploads);
  RosetteMetalArgumentStats arguments = rosette_metal_argument_cache_stats(rosette_present_arguments);
  RosetteMetalHeapStats heap = rosette_metal_heap_stats(rosette_present_heap);
  if (uploads.copies == 1 || (uploads.copies & 255) == 0)
    fprintf(stderr, "macho-processor: METAL HOST UPLOAD: bytes=%llu copies=%llu allocations=%llu reuses=%llu busy=%llu invalid=%llu copy_ns=%llu allocation_ns=%llu completion_wait_ns=%llu argument_buffers=%d argument_hits=%llu argument_misses=%llu heap(alloc/reuse/fallback/pending)=%llu/%llu/%llu/%llu indirect=%d scope=host_compositor\n",
        (unsigned long long)uploads.bytes, (unsigned long long)uploads.copies,
        (unsigned long long)uploads.allocations, (unsigned long long)uploads.reuses,
        (unsigned long long)uploads.busy, (unsigned long long)uploads.invalid,
        (unsigned long long)uploads.copy_ns, (unsigned long long)uploads.allocation_ns,
        (unsigned long long)rosette_present_completion_wait_ns,
        draw.fragment_arguments != NULL, (unsigned long long)arguments.hits, (unsigned long long)arguments.misses,
        (unsigned long long)heap.allocations, (unsigned long long)heap.reuses,
        (unsigned long long)heap.fallbacks, (unsigned long long)heap.pending, encoded && rosette_present_commands != NULL &&
        !plan->output_x && !plan->output_y && plan->output_width == drawable.texture.width && plan->output_height == drawable.texture.height);
  return command.status == MTLCommandBufferStatusCompleted ? 1 : -1;
}
