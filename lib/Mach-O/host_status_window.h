#ifndef ROSETTE_HOST_STATUS_WINDOW_H
#define ROSETTE_HOST_STATUS_WINDOW_H

#ifdef __cplusplus
extern "C" {
#endif

// Display a host-native status window until the user closes it. This small
// AppKit boundary is usable by tools that need a native macOS window without
// depending on Rosette's guest graphics or Vulkan runtime.
//
// `title`, `summary`, and `details` are UTF-8 strings. Returns 1 if the
// application/window was created, 0 if AppKit could not create it.
int rosette_host_status_window_run(const char *title, const char *summary,
                                   const char *details);

#ifdef __cplusplus
}
#endif

#endif
