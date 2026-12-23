#ifndef ROSETTE_METAL_RENDER_VALIDATION_H
#define ROSETTE_METAL_RENDER_VALIDATION_H
#include <stdint.h>

// Overflow-safe checks shared with the offline contract tests.
static inline int rosette_metal_scissor_valid(uint64_t width, uint64_t height,
    uint64_t x, uint64_t y, uint64_t w, uint64_t h) {
  return w && h && x < width && y < height && w <= width - x && h <= height - y;
}
static inline int rosette_metal_indices_valid(uint64_t length, uint64_t offset,
    uint64_t count, uint64_t stride) {
  return (stride == 2 || stride == 4) && !(offset % stride) &&
      offset <= length && count && count <= (length - offset) / stride;
}
#endif
