#include "rosette_dxil_spirv.h"

#include <array>
#include <cstdint>
#include <iostream>

namespace {
bool expectInvalidMapping(const char *label,
                          const rosette_dxil_semantic_location *mappings,
                          size_t count) {
    const uint8_t input = 0;
    void *output = reinterpret_cast<void *>(static_cast<uintptr_t>(1));
    size_t output_size = 7;
    std::array<char, 16> entry{};
    entry.fill('x');

    const int status = rosette_dxil_spirv_translate(
        &input, sizeof(input), mappings, count,
        &output, &output_size, entry.data(), entry.size());
    if (status != ROSETTE_DXIL_SPIRV_INVALID_ARGUMENT || output != nullptr ||
        output_size != 0 || entry[0] != '\0') {
        std::cerr << label << " did not fail closed (status=" << status
                  << ", output=" << output << ", size=" << output_size << ")\n";
        return false;
    }
    return true;
}
} // namespace

int main() {
    const rosette_dxil_semantic_location duplicate_semantics[] = {
        {"COLOR", 0, 0, 0, 0},
        {"color", 0, 1, 0, 0},
    };
    if (!expectInvalidMapping("case-insensitive duplicate semantic", duplicate_semantics, 2))
        return 1;

    const rosette_dxil_semantic_location invalid_component[] = {
        {"COLOR", 0, 0, 4, 0},
    };
    if (!expectInvalidMapping("component outside 0..3", invalid_component, 1))
        return 1;

    const rosette_dxil_semantic_location one_mapping[] = {
        {"COLOR", 0, 0, 0, 0},
    };
    if (!expectInvalidMapping("mapping list over configured bound", one_mapping, 257))
        return 1;

    std::cout << "DXIL translator API mapping contracts PASS\n";
    return 0;
}
