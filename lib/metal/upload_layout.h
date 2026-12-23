#ifndef ROSETTE_METAL_UPLOAD_LAYOUT_H
#define ROSETTE_METAL_UPLOAD_LAYOUT_H
#include <stddef.h>
#include <stdint.h>
typedef struct { size_t copy, row, total; } RosetteUploadLayout;
static inline int rosette_upload_layout(size_t width, size_t height, size_t bpp,
    size_t pitch, size_t length, RosetteUploadLayout *out) {
  if (!out || !width || !height || (bpp != 4) || width > 8192 || height > 8192 ||
      width > SIZE_MAX / bpp) return 0;
  size_t copy = width * bpp;
  if (pitch < copy || height - 1 > (SIZE_MAX - copy) / pitch ||
      (height - 1) * pitch + copy > length || copy > SIZE_MAX - 255) return 0;
  size_t row = (copy + 255) & ~(size_t)255;
  if (height > SIZE_MAX / row) return 0;
  *out = (RosetteUploadLayout){copy, row, row * height};
  return 1;
}
#ifdef __OBJC__
static inline int rosette_upload_format_matches(MTLPixelFormat format, size_t bpp) {
  return bpp == 4 && (format == MTLPixelFormatBGRA8Unorm || format == MTLPixelFormatRGBA8Unorm);
}
#endif
#endif
