#ifndef ROSETTE_METAL_PASS_MERGE_H
#define ROSETTE_METAL_PASS_MERGE_H
#include <stdint.h>

// The caller proves that no intervening command, external dependency, resolve,
// query, or non-attachment side effect requires an encoder boundary.
typedef struct {
  uintptr_t color, depth;
  uint32_t color_load, color_store, depth_load, depth_store;
  uint8_t dependency_free;
} RosetteMetalPassBoundary;

// Values match Metal's public load/store actions.
static inline int rosette_metal_pass_can_merge(
    RosetteMetalPassBoundary a, RosetteMetalPassBoundary b) {
  const uint32_t load = 1, store = 1;
  return b.dependency_free && a.color && a.color == b.color && a.depth == b.depth &&
      a.color_store == store && b.color_load == load &&
      (!a.depth || (a.depth_store == store && b.depth_load == load));
}

// The caller additionally proves no external observation or alias access
// between these passes. A clear replaces the entire attachment.
static inline int rosette_metal_pass_can_discard(uintptr_t attachment,
    uintptr_t next_attachment, uint32_t store, uint32_t next_load,
    uint8_t unobserved) {
  const uint32_t store_action = 1, clear_action = 2;
  return unobserved && attachment && attachment == next_attachment &&
      store == store_action && next_load == clear_action;
}
#endif
