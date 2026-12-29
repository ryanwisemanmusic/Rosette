// How long pipelines take to create from several threads at once.
//
// Synthetic shaders, each with its own constant so no cache can answer; nothing
// is drawn or submitted. Prints the time to create them all and one call's
// mean and longest time.
//
//   pipeline_concurrency --dir D [--threads N] [--pipelines N]
//   MVK=/path/to/libMoltenVK.dylib, MVK_CONFIG_* as for the driver
#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
#define FAIL(...) do { fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); exit(2); } while (0)
#define CHECK(x) do { VkResult r_ = (x); if (r_ != VK_SUCCESS) FAIL("%s = %d", #x, r_); } while (0)
#define FNS(X) X(CreateDevice) X(EnumeratePhysicalDevices) X(CreateRenderPass) X(CreateShaderModule) X(CreatePipelineLayout) X(CreateGraphicsPipelines) X(DestroyPipeline) X(DestroyDevice)
#define DECL(n) static PFN_vk##n n;
FNS(DECL)
static VkDevice dev; static VkRenderPass pass; static VkPipelineLayout layout; static VkShaderModule vs;
static uint32_t frag[1 << 18]; static size_t frag_bytes, patch; static atomic_int next; static int wanted = 48;
static uint64_t seed, spent[64], longest[64];
static uint64_t now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static size_t code(const char *dir, const char *name, uint32_t *to, size_t room) {
  char path[1024]; snprintf(path, sizeof path, "%s/%s", dir, name); FILE *f = fopen(path, "rb"); if (!f) FAIL("open %s", path);
  size_t n = fread(to, 1, room, f); fclose(f); return n;
}
static void *worker(void *context) {
  const size_t me = (size_t)context; uint32_t *mine = malloc(frag_bytes); memcpy(mine, frag, frag_bytes);
  for (int i; (i = atomic_fetch_add(&next, 1)) < wanted;) {
    float unique = 1.0f + (float)((seed + i * 7919ull) % 8000000ull) / 8000000.0f; memcpy(&mine[patch], &unique, 4);
    const uint64_t started = now();
    VkShaderModuleCreateInfo mc = {VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = frag_bytes, .pCode = mine}; VkShaderModule fs; CHECK(CreateShaderModule(dev, &mc, 0, &fs));
    VkPipelineShaderStageCreateInfo st[2] = {{VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_VERTEX_BIT, .module = vs, .pName = "main"}, {VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .module = fs, .pName = "main"}};
    VkPipelineVertexInputStateCreateInfo vi = {VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO};
    VkPipelineInputAssemblyStateCreateInfo ia = {VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST};
    VkViewport port = {0, 0, 64, 64, 0, 1}; VkRect2D area = {{0, 0}, {64, 64}};
    VkPipelineViewportStateCreateInfo vp = {VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, .viewportCount = 1, .pViewports = &port, .scissorCount = 1, .pScissors = &area};
    VkPipelineRasterizationStateCreateInfo rs = {VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, .lineWidth = 1};
    VkPipelineMultisampleStateCreateInfo ms = {VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, .rasterizationSamples = 1};
    VkPipelineColorBlendAttachmentState ba = {.colorWriteMask = 15};
    VkPipelineColorBlendStateCreateInfo cb = {VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, .attachmentCount = 1, .pAttachments = &ba};
    VkGraphicsPipelineCreateInfo gp = {VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO, .stageCount = 2, .pStages = st, .pVertexInputState = &vi, .pInputAssemblyState = &ia, .pViewportState = &vp, .pRasterizationState = &rs, .pMultisampleState = &ms, .pColorBlendState = &cb, .layout = layout, .renderPass = pass};
    VkPipeline pipeline; CHECK(CreateGraphicsPipelines(dev, 0, 1, &gp, 0, &pipeline));
    const uint64_t took = now() - started; spent[me] += took; if (took > longest[me]) longest[me] = took;
  }
  free(mine); return 0;
}
int main(int argc, char **argv) {
  const char *dir = "."; int threads = 9;
  for (int i = 1; i + 1 < argc; i += 2) if (!strcmp(argv[i], "--dir")) dir = argv[i + 1]; else if (!strcmp(argv[i], "--threads")) threads = atoi(argv[i + 1]); else if (!strcmp(argv[i], "--pipelines")) wanted = atoi(argv[i + 1]); else FAIL("unknown %s", argv[i]);
  if (threads < 1 || threads > 16 || wanted < 1 || wanted > 256) FAIL("1 to 16 threads, 1 to 256 pipelines");
  void *lib = dlopen(getenv("MVK") ? getenv("MVK") : "libMoltenVK.dylib", RTLD_NOW); if (!lib) FAIL("%s", dlerror());
  PFN_vkGetInstanceProcAddr gipa = (PFN_vkGetInstanceProcAddr)dlsym(lib, "vkGetInstanceProcAddr");
  VkApplicationInfo app = {VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_1}; VkInstanceCreateInfo ici = {VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app}; VkInstance inst;
  CHECK(((PFN_vkCreateInstance)gipa(0, "vkCreateInstance"))(&ici, 0, &inst));
#define LOAD(n) n = (PFN_vk##n)gipa(inst, "vk" #n); if (!n) FAIL("no vk" #n);
  FNS(LOAD)
  uint32_t one = 1; VkPhysicalDevice phys; if (EnumeratePhysicalDevices(inst, &one, &phys) < 0 || !one) FAIL("no device");
  float prio = 1; VkDeviceQueueCreateInfo qi = {VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &prio};
  VkDeviceCreateInfo di = {VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .queueCreateInfoCount = 1, .pQueueCreateInfos = &qi}; CHECK(CreateDevice(phys, &di, 0, &dev));
  VkAttachmentDescription at = {0, VK_FORMAT_R8G8B8A8_UNORM, 1, VK_ATTACHMENT_LOAD_OP_LOAD, VK_ATTACHMENT_STORE_OP_STORE, 2, 1, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL};
  VkAttachmentReference ref = {0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL}; VkSubpassDescription sub = {.colorAttachmentCount = 1, .pColorAttachments = &ref};
  VkRenderPassCreateInfo rc = {VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO, .attachmentCount = 1, .pAttachments = &at, .subpassCount = 1, .pSubpasses = &sub}; CHECK(CreateRenderPass(dev, &rc, 0, &pass));
  VkPipelineLayoutCreateInfo li = {VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO}; CHECK(CreatePipelineLayout(dev, &li, 0, &layout));
  static uint32_t vert[1 << 14]; size_t n = code(dir, "pipeline.vert.spv", vert, sizeof vert);
  VkShaderModuleCreateInfo mc = {VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = n, .pCode = vert}; CHECK(CreateShaderModule(dev, &mc, 0, &vs));
  frag_bytes = code(dir, "pipeline.frag.spv", frag, sizeof frag); const float magic = 1234.5f; uint32_t bits; memcpy(&bits, &magic, 4);
  for (size_t i = 5; i < frag_bytes / 4; i++) if (frag[i] == bits) { patch = i; break; }
  if (!patch) FAIL("the shader has no 1234.5");
  seed = now(); pthread_t t[16]; const uint64_t started = now();
  for (size_t i = 0; i < (size_t)threads; i++) pthread_create(&t[i], 0, worker, (void *)i);
  for (int i = 0; i < threads; i++) pthread_join(t[i], 0);
  const uint64_t all = now() - started; uint64_t sum = 0, most = 0; for (int i = 0; i < threads; i++) { sum += spent[i]; if (longest[i] > most) most = longest[i]; }
  printf("threads=%d pipelines=%d all_ms=%.0f mean_ms=%.1f longest_ms=%.1f submitted=0\n", threads, wanted, all / 1e6, sum / 1e6 / wanted, most / 1e6);
  DestroyDevice(dev, 0); return 0;
}
