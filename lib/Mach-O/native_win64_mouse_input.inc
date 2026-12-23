// Win64 UI input is delivered as client-area messages. It never enters the
// virtual controller's relative aiming path. AppKit owns producers, while
// guest message pumps may poll from any host thread.
static pthread_mutex_t g_win64_mouse_lock = PTHREAD_MUTEX_INITIALIZER;
static uint32_t g_win64_mouse_buttons;
static int32_t g_win64_mouse_x, g_win64_mouse_y;

static void RosetteMachOQueueWin64MouseEvent(NSEvent *event) {
  if (!g_view || event.window != g_window) return;
  uint32_t kind, mask = 0;
  switch (event.type) {
  case NSEventTypeMouseMoved:
  case NSEventTypeLeftMouseDragged:
  case NSEventTypeRightMouseDragged:
  case NSEventTypeOtherMouseDragged: kind = 0; break;
  case NSEventTypeLeftMouseDown: kind = 1; mask = 1; break;
  case NSEventTypeLeftMouseUp: kind = 2; mask = 1; break;
  case NSEventTypeRightMouseDown: kind = 3; mask = 2; break;
  case NSEventTypeRightMouseUp: kind = 4; mask = 2; break;
  case NSEventTypeOtherMouseDown:
  case NSEventTypeOtherMouseUp:
    if (event.buttonNumber != 2) return;
    kind = event.type == NSEventTypeOtherMouseDown ? 5 : 6;
    mask = 0x10;
    break;
  default: return;
  }
  NSPoint p = [g_view convertPoint:event.locationInWindow fromView:nil];
  NSRect bounds = g_view.bounds;
  if (!(NSWidth(bounds) > 0 && NSHeight(bounds) > 0)) return;
  // Window resizing scales the displayed image while the guest extent stays fixed.
  int32_t x = (int32_t)floor((p.x - NSMinX(bounds)) * g_width / NSWidth(bounds));
  int32_t y = (int32_t)floor((NSMaxY(bounds) - p.y) * g_height / NSHeight(bounds));
  BOOL inside = x >= 0 && y >= 0 && x < (int32_t)g_width && y < (int32_t)g_height;
  pthread_mutex_lock(&g_win64_mouse_lock);
  if ((!inside && !(kind && !(kind & 1) && (g_win64_mouse_buttons & mask)) &&
       !(kind == 0 && g_win64_mouse_buttons))) {
    pthread_mutex_unlock(&g_win64_mouse_lock);
    return;
  }
  g_win64_mouse_x = x;
  g_win64_mouse_y = y;
  if (kind & 1) g_win64_mouse_buttons |= mask;
  else if (kind) g_win64_mouse_buttons &= ~mask;
  RosetteMachOHostMouseEvent value = {x, y, kind, g_win64_mouse_buttons};
  RosetteMachOWin64InputEvent input = {0};
  input.kind = 2;
  input.mouse = value;
  RosetteMachOPostWin64Input(input);
  pthread_mutex_unlock(&g_win64_mouse_lock);
}

int rosette_macho_native_window_win64_mouse_state(int32_t *x, int32_t *y, uint32_t *buttons) {
  if (!x || !y || !buttons) return 0;
  pthread_mutex_lock(&g_win64_mouse_lock);
  *x = g_win64_mouse_x;
  *y = g_win64_mouse_y;
  *buttons = g_win64_mouse_buttons;
  pthread_mutex_unlock(&g_win64_mouse_lock);
  return 1;
}
