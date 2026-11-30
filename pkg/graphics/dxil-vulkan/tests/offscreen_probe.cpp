#include "rosette_dxil_spirv.h"

#include <vulkan/vulkan.h>

#include <array>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
constexpr uint32_t image_width = 64;
constexpr uint32_t image_height = 64;
constexpr size_t max_fixture_bytes = 64u * 1024u * 1024u;
constexpr char portability_subset_extension_name[] = "VK_KHR_portability_subset";

void checkVk(VkResult result, const char *operation) {
    if (result != VK_SUCCESS)
        throw std::runtime_error(std::string(operation) + " failed with VkResult=" + std::to_string(result));
}

bool hasInstanceExtension(const char *extension_name) {
    uint32_t count = 0;
    checkVk(vkEnumerateInstanceExtensionProperties(nullptr, &count, nullptr),
            "vkEnumerateInstanceExtensionProperties(count)");
    std::vector<VkExtensionProperties> extensions(count);
    checkVk(vkEnumerateInstanceExtensionProperties(nullptr, &count, extensions.data()),
            "vkEnumerateInstanceExtensionProperties(list)");
    for (const VkExtensionProperties &extension : extensions) {
        if (std::strcmp(extension.extensionName, extension_name) == 0)
            return true;
    }
    return false;
}

bool hasDeviceExtension(VkPhysicalDevice physical_device, const char *extension_name) {
    uint32_t count = 0;
    checkVk(vkEnumerateDeviceExtensionProperties(physical_device, nullptr, &count, nullptr),
            "vkEnumerateDeviceExtensionProperties(count)");
    std::vector<VkExtensionProperties> extensions(count);
    checkVk(vkEnumerateDeviceExtensionProperties(physical_device, nullptr, &count, extensions.data()),
            "vkEnumerateDeviceExtensionProperties(list)");
    for (const VkExtensionProperties &extension : extensions) {
        if (std::strcmp(extension.extensionName, extension_name) == 0)
            return true;
    }
    return false;
}

std::vector<uint8_t> readFile(const char *path) {
    std::ifstream file(path, std::ios::binary | std::ios::ate);
    if (!file)
        throw std::runtime_error(std::string("could not open shader fixture: ") + path);
    const std::streamoff end = file.tellg();
    if (end <= 0 || static_cast<uint64_t>(end) > max_fixture_bytes)
        throw std::runtime_error("shader fixture size is outside the probe limit");
    std::vector<uint8_t> bytes(static_cast<size_t>(end));
    file.seekg(0);
    file.read(reinterpret_cast<char *>(bytes.data()), end);
    if (!file)
        throw std::runtime_error("could not read complete shader fixture");
    return bytes;
}

struct Shader {
    std::vector<uint32_t> words;
    std::string entry;
    std::string spirv_entry;
};

std::string findSpirvEntryPoint(const std::vector<uint32_t> &words) {
    if (words.size() < 5)
        return {};
    size_t offset = 5;
    while (offset < words.size()) {
        const uint32_t instruction = words[offset];
        const uint16_t word_count = static_cast<uint16_t>(instruction >> 16);
        const uint16_t opcode = static_cast<uint16_t>(instruction & 0xffffu);
        if (word_count == 0 || offset + word_count > words.size())
            return {};
        if (opcode == 15 && word_count >= 4) { // OpEntryPoint
            const char *name = reinterpret_cast<const char *>(&words[offset + 3]);
            const size_t available = static_cast<size_t>(word_count - 3) * sizeof(uint32_t);
            const void *terminator = std::memchr(name, 0, available);
            if (!terminator)
                return {};
            return std::string(name, static_cast<const char *>(terminator) - name);
        }
        offset += word_count;
    }
    return {};
}

Shader translate(const char *path,
                 const rosette_dxil_semantic_location *semantic_locations,
                 size_t semantic_location_count) {
    const std::vector<uint8_t> input = readFile(path);
    void *output = nullptr;
    size_t output_size = 0;
    std::array<char, 256> entry{};
    const int status = rosette_dxil_spirv_translate(
        input.data(), input.size(), semantic_locations, semantic_location_count,
        &output, &output_size, entry.data(), entry.size());
    if (status != ROSETTE_DXIL_SPIRV_OK) {
        throw std::runtime_error(std::string("DXIL translation failed: status=") + std::to_string(status) +
                                 " fixture=" + path);
    }
    if (!output || output_size < 5 * sizeof(uint32_t) || output_size % sizeof(uint32_t) != 0) {
        rosette_dxil_spirv_free(output);
        throw std::runtime_error("translator returned malformed SPIR-V storage");
    }
    Shader shader;
    shader.words.resize(output_size / sizeof(uint32_t));
    std::memcpy(shader.words.data(), output, output_size);
    shader.entry = entry.data();
    shader.spirv_entry = findSpirvEntryPoint(shader.words);
    rosette_dxil_spirv_free(output);
    if (shader.words.front() != 0x07230203u || shader.entry.empty() || shader.spirv_entry.empty())
        throw std::runtime_error("translator output has no SPIR-V magic or entry point");
    if (const char *dump_dir = std::getenv("ROSETTE_DXIL_SPIRV_DUMP_DIR")) {
        const std::string suffix = std::strstr(path, ".vs.") ? "vertex.spv" : "pixel.spv";
        const std::string dump_path = std::string(dump_dir) + "/" + suffix;
        std::ofstream dump(dump_path, std::ios::binary);
        dump.write(reinterpret_cast<const char *>(shader.words.data()),
                   static_cast<std::streamsize>(shader.words.size() * sizeof(uint32_t)));
        if (!dump)
            throw std::runtime_error("could not write requested SPIR-V diagnostic dump");
    }
    return shader;
}

uint32_t findMemoryType(
    VkPhysicalDevice physical_device,
    uint32_t type_bits,
    VkMemoryPropertyFlags required,
    VkMemoryPropertyFlags preferred = 0) {
    VkPhysicalDeviceMemoryProperties memory_properties{};
    vkGetPhysicalDeviceMemoryProperties(physical_device, &memory_properties);
    uint32_t fallback = UINT32_MAX;
    for (uint32_t index = 0; index < memory_properties.memoryTypeCount; ++index) {
        if ((type_bits & (1u << index)) == 0)
            continue;
        const VkMemoryPropertyFlags flags = memory_properties.memoryTypes[index].propertyFlags;
        if ((flags & required) != required)
            continue;
        if ((flags & preferred) == preferred)
            return index;
        if (fallback == UINT32_MAX)
            fallback = index;
    }
    if (fallback != UINT32_MAX)
        return fallback;
    throw std::runtime_error("Vulkan device has no compatible memory type");
}

VkShaderModule createShader(VkDevice device, const Shader &shader) {
    VkShaderModuleCreateInfo info{};
    info.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO;
    info.codeSize = shader.words.size() * sizeof(uint32_t);
    info.pCode = shader.words.data();
    VkShaderModule module = VK_NULL_HANDLE;
    checkVk(vkCreateShaderModule(device, &info, nullptr, &module), "vkCreateShaderModule");
    return module;
}

void renderAndCheck(const Shader &vertex_shader, const Shader &pixel_shader) {
    VkInstance instance = VK_NULL_HANDLE;
    VkPhysicalDevice physical_device = VK_NULL_HANDLE;
    VkDevice device = VK_NULL_HANDLE;
    VkImage image = VK_NULL_HANDLE;
    VkDeviceMemory image_memory = VK_NULL_HANDLE;
    VkImageView image_view = VK_NULL_HANDLE;
    VkRenderPass render_pass = VK_NULL_HANDLE;
    VkFramebuffer framebuffer = VK_NULL_HANDLE;
    VkPipelineLayout pipeline_layout = VK_NULL_HANDLE;
    VkPipeline pipeline = VK_NULL_HANDLE;
    VkShaderModule vertex_module = VK_NULL_HANDLE;
    VkShaderModule pixel_module = VK_NULL_HANDLE;
    VkBuffer staging_buffer = VK_NULL_HANDLE;
    VkDeviceMemory staging_memory = VK_NULL_HANDLE;
    VkCommandPool command_pool = VK_NULL_HANDLE;
    VkFence fence = VK_NULL_HANDLE;

    try {
        VkApplicationInfo application{};
        application.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO;
        application.pApplicationName = "Rosette DXIL to MoltenVK offline probe";
        application.apiVersion = VK_API_VERSION_1_1;
        std::array<const char *, 1> portability_instance_extensions = {
            VK_KHR_PORTABILITY_ENUMERATION_EXTENSION_NAME};
        VkInstanceCreateInfo instance_info{};
        instance_info.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
        instance_info.pApplicationInfo = &application;
        if (hasInstanceExtension(VK_KHR_PORTABILITY_ENUMERATION_EXTENSION_NAME)) {
            instance_info.flags |= VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR;
            instance_info.enabledExtensionCount = 1;
            instance_info.ppEnabledExtensionNames = portability_instance_extensions.data();
        }
        checkVk(vkCreateInstance(&instance_info, nullptr, &instance), "vkCreateInstance");

        uint32_t physical_count = 0;
        checkVk(vkEnumeratePhysicalDevices(instance, &physical_count, nullptr), "vkEnumeratePhysicalDevices(count)");
        if (physical_count == 0)
            throw std::runtime_error("no Vulkan physical device is available");
        std::vector<VkPhysicalDevice> physical_devices(physical_count);
        checkVk(vkEnumeratePhysicalDevices(instance, &physical_count, physical_devices.data()),
                "vkEnumeratePhysicalDevices(list)");

        uint32_t queue_family = UINT32_MAX;
        for (VkPhysicalDevice candidate : physical_devices) {
            uint32_t family_count = 0;
            vkGetPhysicalDeviceQueueFamilyProperties(candidate, &family_count, nullptr);
            std::vector<VkQueueFamilyProperties> families(family_count);
            vkGetPhysicalDeviceQueueFamilyProperties(candidate, &family_count, families.data());
            for (uint32_t index = 0; index < family_count; ++index) {
                if (families[index].queueCount && (families[index].queueFlags & VK_QUEUE_GRAPHICS_BIT)) {
                    physical_device = candidate;
                    queue_family = index;
                    break;
                }
            }
            if (physical_device != VK_NULL_HANDLE)
                break;
        }
        if (physical_device == VK_NULL_HANDLE)
            throw std::runtime_error("no Vulkan graphics queue is available");

        VkPhysicalDeviceProperties device_properties{};
        vkGetPhysicalDeviceProperties(physical_device, &device_properties);
        if (VK_VERSION_MAJOR(device_properties.apiVersion) < 1 ||
            (VK_VERSION_MAJOR(device_properties.apiVersion) == 1 && VK_VERSION_MINOR(device_properties.apiVersion) < 1))
            throw std::runtime_error("selected Vulkan device does not expose Vulkan 1.1");

        const float queue_priority = 1.0f;
        VkDeviceQueueCreateInfo queue_info{};
        queue_info.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO;
        queue_info.queueFamilyIndex = queue_family;
        queue_info.queueCount = 1;
        queue_info.pQueuePriorities = &queue_priority;
        std::array<const char *, 1> portability_device_extensions = {
            portability_subset_extension_name};
        VkDeviceCreateInfo device_info{};
        device_info.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO;
        device_info.queueCreateInfoCount = 1;
        device_info.pQueueCreateInfos = &queue_info;
        if (hasDeviceExtension(physical_device, portability_subset_extension_name)) {
            device_info.enabledExtensionCount = 1;
            device_info.ppEnabledExtensionNames = portability_device_extensions.data();
        }
        checkVk(vkCreateDevice(physical_device, &device_info, nullptr, &device), "vkCreateDevice");
        VkQueue queue = VK_NULL_HANDLE;
        vkGetDeviceQueue(device, queue_family, 0, &queue);

        VkImageCreateInfo image_info{};
        image_info.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
        image_info.imageType = VK_IMAGE_TYPE_2D;
        image_info.format = VK_FORMAT_R8G8B8A8_UNORM;
        image_info.extent = {image_width, image_height, 1};
        image_info.mipLevels = 1;
        image_info.arrayLayers = 1;
        image_info.samples = VK_SAMPLE_COUNT_1_BIT;
        image_info.tiling = VK_IMAGE_TILING_OPTIMAL;
        image_info.usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
        image_info.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
        image_info.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
        checkVk(vkCreateImage(device, &image_info, nullptr, &image), "vkCreateImage");

        VkMemoryRequirements image_requirements{};
        vkGetImageMemoryRequirements(device, image, &image_requirements);
        VkMemoryAllocateInfo image_allocation{};
        image_allocation.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
        image_allocation.allocationSize = image_requirements.size;
        image_allocation.memoryTypeIndex = findMemoryType(
            physical_device, image_requirements.memoryTypeBits, 0, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
        checkVk(vkAllocateMemory(device, &image_allocation, nullptr, &image_memory), "vkAllocateMemory(image)");
        checkVk(vkBindImageMemory(device, image, image_memory, 0), "vkBindImageMemory");

        VkImageViewCreateInfo view_info{};
        view_info.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
        view_info.image = image;
        view_info.viewType = VK_IMAGE_VIEW_TYPE_2D;
        view_info.format = VK_FORMAT_R8G8B8A8_UNORM;
        view_info.subresourceRange.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
        view_info.subresourceRange.levelCount = 1;
        view_info.subresourceRange.layerCount = 1;
        checkVk(vkCreateImageView(device, &view_info, nullptr, &image_view), "vkCreateImageView");

        VkAttachmentDescription attachment{};
        attachment.format = VK_FORMAT_R8G8B8A8_UNORM;
        attachment.samples = VK_SAMPLE_COUNT_1_BIT;
        attachment.loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR;
        attachment.storeOp = VK_ATTACHMENT_STORE_OP_STORE;
        attachment.stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE;
        attachment.stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE;
        attachment.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
        attachment.finalLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
        VkAttachmentReference color_reference{};
        color_reference.attachment = 0;
        color_reference.layout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
        VkSubpassDescription subpass{};
        subpass.pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS;
        subpass.colorAttachmentCount = 1;
        subpass.pColorAttachments = &color_reference;
        VkSubpassDependency dependency{};
        dependency.srcSubpass = VK_SUBPASS_EXTERNAL;
        dependency.dstSubpass = 0;
        dependency.srcStageMask = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
        dependency.dstStageMask = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
        dependency.dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT;
        VkRenderPassCreateInfo render_pass_info{};
        render_pass_info.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO;
        render_pass_info.attachmentCount = 1;
        render_pass_info.pAttachments = &attachment;
        render_pass_info.subpassCount = 1;
        render_pass_info.pSubpasses = &subpass;
        render_pass_info.dependencyCount = 1;
        render_pass_info.pDependencies = &dependency;
        checkVk(vkCreateRenderPass(device, &render_pass_info, nullptr, &render_pass), "vkCreateRenderPass");

        VkFramebufferCreateInfo framebuffer_info{};
        framebuffer_info.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO;
        framebuffer_info.renderPass = render_pass;
        framebuffer_info.attachmentCount = 1;
        framebuffer_info.pAttachments = &image_view;
        framebuffer_info.width = image_width;
        framebuffer_info.height = image_height;
        framebuffer_info.layers = 1;
        checkVk(vkCreateFramebuffer(device, &framebuffer_info, nullptr, &framebuffer), "vkCreateFramebuffer");

        VkPipelineLayoutCreateInfo layout_info{};
        layout_info.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
        checkVk(vkCreatePipelineLayout(device, &layout_info, nullptr, &pipeline_layout), "vkCreatePipelineLayout");
        vertex_module = createShader(device, vertex_shader);
        pixel_module = createShader(device, pixel_shader);

        std::array<VkPipelineShaderStageCreateInfo, 2> stages{};
        stages[0].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
        stages[0].stage = VK_SHADER_STAGE_VERTEX_BIT;
        stages[0].module = vertex_module;
        stages[0].pName = vertex_shader.entry.c_str();
        stages[1].sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
        stages[1].stage = VK_SHADER_STAGE_FRAGMENT_BIT;
        stages[1].module = pixel_module;
        stages[1].pName = pixel_shader.entry.c_str();

        VkPipelineVertexInputStateCreateInfo vertex_input{};
        vertex_input.sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO;
        VkPipelineInputAssemblyStateCreateInfo input_assembly{};
        input_assembly.sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO;
        input_assembly.topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;
        VkViewport viewport{};
        viewport.width = static_cast<float>(image_width);
        viewport.height = static_cast<float>(image_height);
        viewport.maxDepth = 1.0f;
        VkRect2D scissor{};
        scissor.extent = {image_width, image_height};
        VkPipelineViewportStateCreateInfo viewport_state{};
        viewport_state.sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO;
        viewport_state.viewportCount = 1;
        viewport_state.pViewports = &viewport;
        viewport_state.scissorCount = 1;
        viewport_state.pScissors = &scissor;
        VkPipelineRasterizationStateCreateInfo rasterization{};
        rasterization.sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO;
        rasterization.polygonMode = VK_POLYGON_MODE_FILL;
        rasterization.cullMode = VK_CULL_MODE_NONE;
        rasterization.frontFace = VK_FRONT_FACE_COUNTER_CLOCKWISE;
        rasterization.lineWidth = 1.0f;
        VkPipelineMultisampleStateCreateInfo multisample{};
        multisample.sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO;
        multisample.rasterizationSamples = VK_SAMPLE_COUNT_1_BIT;
        VkPipelineColorBlendAttachmentState blend_attachment{};
        blend_attachment.colorWriteMask = VK_COLOR_COMPONENT_R_BIT | VK_COLOR_COMPONENT_G_BIT |
                                          VK_COLOR_COMPONENT_B_BIT | VK_COLOR_COMPONENT_A_BIT;
        VkPipelineColorBlendStateCreateInfo blend{};
        blend.sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO;
        blend.attachmentCount = 1;
        blend.pAttachments = &blend_attachment;
        VkGraphicsPipelineCreateInfo pipeline_info{};
        pipeline_info.sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO;
        pipeline_info.stageCount = static_cast<uint32_t>(stages.size());
        pipeline_info.pStages = stages.data();
        pipeline_info.pVertexInputState = &vertex_input;
        pipeline_info.pInputAssemblyState = &input_assembly;
        pipeline_info.pViewportState = &viewport_state;
        pipeline_info.pRasterizationState = &rasterization;
        pipeline_info.pMultisampleState = &multisample;
        pipeline_info.pColorBlendState = &blend;
        pipeline_info.layout = pipeline_layout;
        pipeline_info.renderPass = render_pass;
        pipeline_info.subpass = 0;
        checkVk(vkCreateGraphicsPipelines(device, VK_NULL_HANDLE, 1, &pipeline_info, nullptr, &pipeline),
                "vkCreateGraphicsPipelines");

        VkBufferCreateInfo buffer_info{};
        buffer_info.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO;
        buffer_info.size = image_width * image_height * 4;
        buffer_info.usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT;
        buffer_info.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
        checkVk(vkCreateBuffer(device, &buffer_info, nullptr, &staging_buffer), "vkCreateBuffer");
        VkMemoryRequirements buffer_requirements{};
        vkGetBufferMemoryRequirements(device, staging_buffer, &buffer_requirements);
        const VkMemoryPropertyFlags host_visible = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT;
        const VkMemoryPropertyFlags host_coherent = VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        const uint32_t staging_memory_type = findMemoryType(
            physical_device, buffer_requirements.memoryTypeBits, host_visible, host_coherent);
        VkPhysicalDeviceMemoryProperties memory_properties{};
        vkGetPhysicalDeviceMemoryProperties(physical_device, &memory_properties);
        const bool staging_is_coherent =
            (memory_properties.memoryTypes[staging_memory_type].propertyFlags & host_coherent) != 0;
        VkMemoryAllocateInfo buffer_allocation{};
        buffer_allocation.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
        buffer_allocation.allocationSize = buffer_requirements.size;
        buffer_allocation.memoryTypeIndex = staging_memory_type;
        checkVk(vkAllocateMemory(device, &buffer_allocation, nullptr, &staging_memory), "vkAllocateMemory(buffer)");
        checkVk(vkBindBufferMemory(device, staging_buffer, staging_memory, 0), "vkBindBufferMemory");

        VkCommandPoolCreateInfo pool_info{};
        pool_info.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO;
        pool_info.queueFamilyIndex = queue_family;
        checkVk(vkCreateCommandPool(device, &pool_info, nullptr, &command_pool), "vkCreateCommandPool");
        VkCommandBufferAllocateInfo command_allocation{};
        command_allocation.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO;
        command_allocation.commandPool = command_pool;
        command_allocation.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
        command_allocation.commandBufferCount = 1;
        VkCommandBuffer command_buffer = VK_NULL_HANDLE;
        checkVk(vkAllocateCommandBuffers(device, &command_allocation, &command_buffer), "vkAllocateCommandBuffers");
        VkCommandBufferBeginInfo command_begin{};
        command_begin.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO;
        checkVk(vkBeginCommandBuffer(command_buffer, &command_begin), "vkBeginCommandBuffer");
        VkClearValue clear{};
        clear.color = {{0.0f, 0.0f, 0.0f, 1.0f}};
        VkRenderPassBeginInfo render_begin{};
        render_begin.sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO;
        render_begin.renderPass = render_pass;
        render_begin.framebuffer = framebuffer;
        render_begin.renderArea.extent = {image_width, image_height};
        render_begin.clearValueCount = 1;
        render_begin.pClearValues = &clear;
        vkCmdBeginRenderPass(command_buffer, &render_begin, VK_SUBPASS_CONTENTS_INLINE);
        vkCmdBindPipeline(command_buffer, VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
        vkCmdDraw(command_buffer, 3, 1, 0, 0);
        vkCmdEndRenderPass(command_buffer);
        VkBufferImageCopy copy{};
        copy.imageSubresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
        copy.imageSubresource.layerCount = 1;
        copy.imageExtent = {image_width, image_height, 1};
        vkCmdCopyImageToBuffer(command_buffer, image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, staging_buffer, 1, &copy);
        checkVk(vkEndCommandBuffer(command_buffer), "vkEndCommandBuffer");
        VkFenceCreateInfo fence_info{};
        fence_info.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
        checkVk(vkCreateFence(device, &fence_info, nullptr, &fence), "vkCreateFence");
        VkSubmitInfo submit{};
        submit.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO;
        submit.commandBufferCount = 1;
        submit.pCommandBuffers = &command_buffer;
        checkVk(vkQueueSubmit(queue, 1, &submit, fence), "vkQueueSubmit");
        checkVk(vkWaitForFences(device, 1, &fence, VK_TRUE, UINT64_MAX), "vkWaitForFences");

        void *mapped = nullptr;
        checkVk(vkMapMemory(device, staging_memory, 0, VK_WHOLE_SIZE, 0, &mapped), "vkMapMemory");
        if (!staging_is_coherent) {
            VkMappedMemoryRange range{};
            range.sType = VK_STRUCTURE_TYPE_MAPPED_MEMORY_RANGE;
            range.memory = staging_memory;
            range.size = VK_WHOLE_SIZE;
            checkVk(vkInvalidateMappedMemoryRanges(device, 1, &range), "vkInvalidateMappedMemoryRanges");
        }
        const auto *pixels = static_cast<const uint8_t *>(mapped);
        const size_t center_index = (static_cast<size_t>(image_height / 2) * image_width + image_width / 2) * 4;
        const std::array<uint8_t, 4> center = {
            pixels[center_index], pixels[center_index + 1], pixels[center_index + 2], pixels[center_index + 3]};
        vkUnmapMemory(device, staging_memory);
        const unsigned rgb_sum = static_cast<unsigned>(center[0]) + center[1] + center[2];
        if (center[3] < 250 || rgb_sum < 180 || center[0] < 20 || center[1] < 20 || center[2] < 20)
            throw std::runtime_error("translated DXIL draw produced an unexpected center pixel");

        std::cout << "DXIL->SPIR-V->Vulkan offscreen draw PASS"
                  << " device=\"" << device_properties.deviceName << "\""
                  << " vertex_entry=" << vertex_shader.entry
                  << " pixel_entry=" << pixel_shader.entry
                  << " center_rgba=" << static_cast<unsigned>(center[0]) << ','
                  << static_cast<unsigned>(center[1]) << ',' << static_cast<unsigned>(center[2]) << ','
                  << static_cast<unsigned>(center[3]) << '\n';

        if (fence) vkDestroyFence(device, fence, nullptr);
        if (command_pool) vkDestroyCommandPool(device, command_pool, nullptr);
        if (staging_memory) vkFreeMemory(device, staging_memory, nullptr);
        if (staging_buffer) vkDestroyBuffer(device, staging_buffer, nullptr);
        if (pipeline) vkDestroyPipeline(device, pipeline, nullptr);
        if (pixel_module) vkDestroyShaderModule(device, pixel_module, nullptr);
        if (vertex_module) vkDestroyShaderModule(device, vertex_module, nullptr);
        if (pipeline_layout) vkDestroyPipelineLayout(device, pipeline_layout, nullptr);
        if (framebuffer) vkDestroyFramebuffer(device, framebuffer, nullptr);
        if (render_pass) vkDestroyRenderPass(device, render_pass, nullptr);
        if (image_view) vkDestroyImageView(device, image_view, nullptr);
        if (image_memory) vkFreeMemory(device, image_memory, nullptr);
        if (image) vkDestroyImage(device, image, nullptr);
        if (device) vkDestroyDevice(device, nullptr);
        if (instance) vkDestroyInstance(instance, nullptr);
    } catch (...) {
        if (fence) vkDestroyFence(device, fence, nullptr);
        if (command_pool) vkDestroyCommandPool(device, command_pool, nullptr);
        if (staging_memory) vkFreeMemory(device, staging_memory, nullptr);
        if (staging_buffer) vkDestroyBuffer(device, staging_buffer, nullptr);
        if (pipeline) vkDestroyPipeline(device, pipeline, nullptr);
        if (pixel_module) vkDestroyShaderModule(device, pixel_module, nullptr);
        if (vertex_module) vkDestroyShaderModule(device, vertex_module, nullptr);
        if (pipeline_layout) vkDestroyPipelineLayout(device, pipeline_layout, nullptr);
        if (framebuffer) vkDestroyFramebuffer(device, framebuffer, nullptr);
        if (render_pass) vkDestroyRenderPass(device, render_pass, nullptr);
        if (image_view) vkDestroyImageView(device, image_view, nullptr);
        if (image_memory) vkFreeMemory(device, image_memory, nullptr);
        if (image) vkDestroyImage(device, image, nullptr);
        if (device) vkDestroyDevice(device, nullptr);
        if (instance) vkDestroyInstance(instance, nullptr);
        throw;
    }
}
} // namespace

int main(int argc, char **argv) {
    if (argc != 3) {
        std::cerr << "usage: dxil-vulkan-offscreen-test <vertex.dxil> <pixel.dxil>\n";
        return 2;
    }
    try {
        const rosette_dxil_semantic_location semantic_locations[] = {
            {"COLOR", 0, 0, 0, 0},
        };
        const Shader vertex = translate(
            argv[1], semantic_locations, sizeof(semantic_locations) / sizeof(semantic_locations[0]));
        const Shader pixel = translate(
            argv[2], semantic_locations, sizeof(semantic_locations) / sizeof(semantic_locations[0]));
        std::cout << "shader entries: vertex api=\"" << vertex.entry << "\" spirv=\""
                  << vertex.spirv_entry << "\", pixel api=\"" << pixel.entry << "\" spirv=\""
                  << pixel.spirv_entry << "\"\n";
        renderAndCheck(vertex, pixel);
        return 0;
    } catch (const std::exception &error) {
        std::cerr << "DXIL Vulkan probe failed: " << error.what() << '\n';
        return 1;
    }
}
