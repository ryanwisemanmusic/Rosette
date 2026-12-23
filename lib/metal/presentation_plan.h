#ifndef ROSETTE_METAL_PRESENTATION_PLAN_H
#define ROSETTE_METAL_PRESENTATION_PLAN_H

#include <stdint.h>

// Pixel-space contract shared by the Metal presenter and its offline tests.
// Formats use Vulkan's public numeric values. No Vulkan resources are owned here.
typedef struct {
  uint32_t source_width, source_height;
  uint32_t output_x, output_y, output_width, output_height;
  uint32_t source_x, source_y, scale, flip_y;
} RosetteMetalPresentationPlan;

static inline int rosette_metal_presentation_plan(
    uint32_t sw, uint32_t sh, uint32_t dw, uint32_t dh, uint32_t format,
    uint8_t orientation, uint8_t fit, RosetteMetalPresentationPlan *out) {
  if (!out || !sw || !sh || !dw || !dh || sw > 8192 || sh > 8192 ||
      dw > 8192 || dh > 8192 || orientation > 1 || fit > 2 ||
      (format != 37 && format != 43 && format != 44 && format != 50))
    return 0;
  RosetteMetalPresentationPlan p = {sw, sh, 0, 0, dw, dh, 0, 0, 1, orientation};
  if (fit == 2) {
    p.scale = 0;
    p.output_width = sw < dw ? sw : dw;
    p.output_height = sh < dh ? sh : dh;
    p.output_x = (dw - p.output_width) / 2;
    p.output_y = (dh - p.output_height) / 2;
    p.source_x = (sw - p.output_width) / 2;
    p.source_y = (sh - p.output_height) / 2;
  } else if (fit == 1) {
    if ((uint64_t)sw * dh > (uint64_t)dw * sh) {
      p.output_height = (uint32_t)((uint64_t)dw * sh / sw);
      if (!p.output_height) p.output_height = 1;
      p.output_y = (dh - p.output_height) / 2;
    } else {
      p.output_width = (uint32_t)((uint64_t)dh * sw / sh);
      if (!p.output_width) p.output_width = 1;
      p.output_x = (dw - p.output_width) / 2;
    }
  }
  *out = p;
  return 1;
}
#endif
