#ifndef ROSETTE_MACHO_NATIVE_WINDOW_TOOLBAR_H
#define ROSETTE_MACHO_NATIVE_WINDOW_TOOLBAR_H

#include <stdint.h>

// Rosette's menus in the macOS menu bar: screenshot, video, GFXR, FPS counter,
// brightness and fullscreen. Main thread only. The first call makes the menus;
// `window` may be null until the game's window exists.
#ifdef __OBJC__
@class NSWindow;
void rosette_macho_native_menu_install(NSWindow *window);
#else
void rosette_macho_native_menu_install(void *window);
#endif

// The number of the last picture, shown in the View menu. Main thread only.
void rosette_macho_native_menu_set_frame(uint64_t frame);

#endif
