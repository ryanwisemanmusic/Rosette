// Offline check for Rosette's DXIL-to-SPIR-V C ABI and Vulkan 1.2 baseline.
// This validates shader translation only; it does not create a D3D12 device,
// execute GPU work, or claim Xbox graphics support.

#include "rosette_dxil_spirv.h"

#include <cstdint>
#include <cstdio>
#include <fstream>
#include <iterator>
#include <vector>

namespace {

uint32_t readU32(const unsigned char *bytes) {
  return uint32_t(bytes[0]) | (uint32_t(bytes[1]) << 8) |
         (uint32_t(bytes[2]) << 16) | (uint32_t(bytes[3]) << 24);
}

bool usesPortableVulkan12MemoryModel(const unsigned char *bytes, size_t size) {
  if (!bytes || size < 20 || (size % sizeof(uint32_t)) != 0 ||
      readU32(bytes) != 0x07230203u)
    return false;

  bool found_memory_model = false;
  const size_t word_count = size / sizeof(uint32_t);
  for (size_t word_offset = 5; word_offset < word_count;) {
    const uint32_t instruction = readU32(bytes + word_offset * sizeof(uint32_t));
    const uint16_t count = static_cast<uint16_t>(instruction >> 16);
    const uint16_t opcode = static_cast<uint16_t>(instruction & 0xffffu);
    if (count == 0 || count > word_count - word_offset)
      return false;
    if (opcode == 14) { // OpMemoryModel
      const uint32_t addressing = count >= 2
          ? readU32(bytes + (word_offset + 1) * sizeof(uint32_t)) : 0xffffffffu;
      const uint32_t model = count >= 3
          ? readU32(bytes + (word_offset + 2) * sizeof(uint32_t)) : 0xffffffffu;
      if (count != 3 || found_memory_model || addressing != 0 || model != 1) {
        std::fprintf(stderr, "unexpected OpMemoryModel: count=%u addressing=%u model=%u\n",
                     count, addressing, model);
        return false; // Logical addressing + GLSL450 memory model.
      }
      found_memory_model = true;
    } else if (opcode == 17 && count == 2) { // OpCapability
      const uint32_t capability =
          readU32(bytes + (word_offset + 1) * sizeof(uint32_t));
      if (capability == 5345 || capability == 5346) {
        std::fprintf(stderr, "translator requires unsupported Vulkan memory-model capability %u\n",
                     capability);
        return false; // This baseline does not enable VulkanMemoryModel.
      }
    }
    word_offset += count;
  }
  return found_memory_model;
}

} // namespace

int main(int argc, char **argv) {
  if (argc != 3) {
    std::fprintf(stderr, "usage: %s input.dxil output.spv\n", argv[0]);
    return 64;
  }

  std::ifstream input(argv[1], std::ios::binary);
  if (!input) {
    std::fprintf(stderr, "failed to open DXIL fixture: %s\n", argv[1]);
    return 65;
  }
  std::vector<char> dxil((std::istreambuf_iterator<char>(input)), {});
  if (dxil.empty()) {
    std::fprintf(stderr, "failed to read DXIL fixture: %s\n", argv[1]);
    return 65;
  }

  void *spirv = nullptr;
  size_t spirv_size = 0;
  char entry_point[256] = {};
  const int result = rosette_dxil_spirv_translate(
      dxil.data(), dxil.size(), nullptr, 0, &spirv, &spirv_size,
      entry_point, sizeof(entry_point));
  if (result != ROSETTE_DXIL_SPIRV_OK) {
    std::fprintf(stderr, "Rosette DXIL translation failed: status=%d\n", result);
    return 1;
  }

  const auto *bytes = static_cast<const unsigned char *>(spirv);
  if (!bytes || spirv_size < 20 || (spirv_size % sizeof(uint32_t)) != 0) {
    std::fprintf(stderr, "wrapper returned no complete SPIR-V module\n");
    rosette_dxil_spirv_free(spirv);
    return 2;
  }
  const uint32_t magic = readU32(bytes);
  const uint32_t version = readU32(bytes + sizeof(uint32_t));
  if (magic != 0x07230203u || version > 0x00010500u || entry_point[0] == '\0') {
    std::fprintf(stderr,
                 "wrapper output is outside Vulkan 1.2 baseline: magic=0x%08x version=0x%08x entry='%s'\n",
                 magic, version, entry_point);
    rosette_dxil_spirv_free(spirv);
    return 3;
  }
  if (!usesPortableVulkan12MemoryModel(bytes, spirv_size)) {
    std::fprintf(stderr,
                 "wrapper output is not using the Vulkan 1.2 baseline memory model\n");
    rosette_dxil_spirv_free(spirv);
    return 4;
  }

  std::ofstream output(argv[2], std::ios::binary);
  output.write(static_cast<const char *>(spirv), static_cast<std::streamsize>(spirv_size));
  if (!output) {
    std::fprintf(stderr, "failed to write SPIR-V output: %s\n", argv[2]);
    rosette_dxil_spirv_free(spirv);
    return 5;
  }

  std::printf("Rosette DXIL wrapper PASS: entry=%s spirv=%u.%u bytes=%zu\n",
              entry_point, (version >> 16) & 0xff, (version >> 8) & 0xff,
              spirv_size);
  rosette_dxil_spirv_free(spirv);
  return 0;
}
