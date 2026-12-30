// The one way out of a running game: its window's close button, Quit in the
// menu or the Dock, and the library's Stop button all arrive here.
#pragma once
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>

// Ends the process and does not return. A program without one (32-bit, whose
// message loop asks rosette_macho_native_window_user_closed) ends itself.
static void (*g_quit_handler)(void);

void rosette_macho_native_set_quit_handler(void (*handler)(void)) {
  g_quit_handler = handler;
}

int rosette_macho_native_quit_ends_run(void) { return g_quit_handler != NULL; }

static void RosetteMachOUserQuit(void) {
  void (*handler)(void) = g_quit_handler;
  if (!handler) return;
  // Hiding the windows can bring the same request again.
  g_quit_handler = NULL;
  // The windows go first: the rest can take a second.
  for (NSWindow *window in NSApp.windows) [window orderOut:nil];
  [CATransaction flush];
  handler();
}

@interface RosetteMachOApplicationDelegate : NSObject <NSApplicationDelegate>
@end
@implementation RosetteMachOApplicationDelegate
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
  (void)sender;
  RosetteMachOUserQuit();
  return NSTerminateNow;
}
@end

static void RosetteMachOInstallQuit(NSApplication *application) {
  static RosetteMachOApplicationDelegate *delegate;
  if (application.delegate) return;
  delegate = [[RosetteMachOApplicationDelegate alloc] init];
  application.delegate = delegate;
}
