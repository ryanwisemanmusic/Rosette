// Preserve the AppKit order of keyboard and pointer events. In particular,
// a click on Create must not overtake the last character typed in the field.
static pthread_mutex_t g_win64_input_lock = PTHREAD_MUTEX_INITIALIZER;
static RosetteMachOWin64InputEvent g_win64_input_queue[512];
static size_t g_win64_input_head, g_win64_input_count;

static void RosetteMachOPostWin64Input(RosetteMachOWin64InputEvent value) {
  pthread_mutex_lock(&g_win64_input_lock);
  if (value.kind == 2 && value.mouse.kind == 0 && g_win64_input_count) {
    size_t last = (g_win64_input_head + g_win64_input_count - 1) % 512;
    if (g_win64_input_queue[last].kind == 2 &&
        g_win64_input_queue[last].mouse.kind == 0) {
      g_win64_input_queue[last] = value;
      pthread_mutex_unlock(&g_win64_input_lock);
      return;
    }
  }
  if (g_win64_input_count == 512) {
    // Prefer dropping old motion over dropping a key or button transition.
    size_t offset = 0;
    while (offset < 512) {
      const RosetteMachOWin64InputEvent *entry =
          &g_win64_input_queue[(g_win64_input_head + offset) % 512];
      if (entry->kind == 2 && entry->mouse.kind == 0) break;
      ++offset;
    }
    if (offset == 512) offset = 0;
    for (size_t i = offset; i + 1 < 512; ++i)
      g_win64_input_queue[(g_win64_input_head + i) % 512] =
          g_win64_input_queue[(g_win64_input_head + i + 1) % 512];
    --g_win64_input_count;
  }
  g_win64_input_queue[(g_win64_input_head + g_win64_input_count++) % 512] = value;
  pthread_mutex_unlock(&g_win64_input_lock);
}

int rosette_macho_native_window_poll_win64_input_event(RosetteMachOWin64InputEvent *out) {
  if (!out) return 0;
  pthread_mutex_lock(&g_win64_input_lock);
  if (!g_win64_input_count) {
    pthread_mutex_unlock(&g_win64_input_lock);
    return 0;
  }
  *out = g_win64_input_queue[g_win64_input_head];
  g_win64_input_head = (g_win64_input_head + 1) % 512;
  --g_win64_input_count;
  pthread_mutex_unlock(&g_win64_input_lock);
  return 1;
}
