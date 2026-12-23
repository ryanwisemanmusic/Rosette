// Win32 window messages have their own queue. SDL and XInput retain their
// existing input contracts. F12 toggles keyboard capture for text entry.
static BOOL g_win64_text_capture, g_win64_toggle_held;
static BOOL g_win64_keys[128];

// macOS virtual hardware key codes to Windows virtual keys (US physical
// layout). Text itself comes from AppKit's layout-aware characters.
static uint16_t RosetteMachOWin64VirtualKey(NSUInteger code) {
  static const uint16_t keys[128] = {
    [0]='A',[1]='S',[2]='D',[3]='F',[4]='H',[5]='G',[6]='Z',[7]='X',
    [8]='C',[9]='V',[11]='B',[12]='Q',[13]='W',[14]='E',[15]='R',
    [16]='Y',[17]='T',[18]='1',[19]='2',[20]='3',[21]='4',[22]='6',
    [23]='5',[24]=0xBB,[25]='9',[26]='7',[27]=0xBD,[28]='8',[29]='0',
    [30]=0xDD,[31]='O',[32]='U',[33]=0xDB,[34]='I',[35]='P',[36]=0x0D,
    [37]='L',[38]='J',[39]=0xDE,[40]='K',[41]=0xBA,[42]=0xDC,[43]=0xBC,
    [44]=0xBF,[45]='N',[46]='M',[47]=0xBE,[48]=0x09,[49]=0x20,
    [50]=0xC0,[51]=0x08,[53]=0x1B,[65]=0x6E,[67]=0x6A,[69]=0x6B,
    [71]=0x90,[75]=0x6F,[76]=0x0D,[78]=0x6D,[82]=0x60,[83]=0x61,
    [84]=0x62,[85]=0x63,[86]=0x64,[87]=0x65,[88]=0x66,[89]=0x67,
    [91]=0x68,[92]=0x69,[96]=0x74,[97]=0x75,[98]=0x76,[99]=0x72,
    [100]=0x77,[101]=0x78,[103]=0x7A,[105]=0x7C,[107]=0x7D,[109]=0x79,
    [111]=0x7B,[113]=0x7E,[114]=0x2D,[115]=0x24,[116]=0x21,[117]=0x2E,
    [118]=0x73,[119]=0x23,[120]=0x71,[121]=0x22,[122]=0x70,[123]=0x25,
    [124]=0x27,[125]=0x28,[126]=0x26
  };
  return code < 128 ? keys[code] : 0;
}

static void RosetteMachOQueueWin64KeyLocked(NSUInteger code, BOOL down,
                                            BOOL repeat, uint16_t modifiers,
                                            NSString *characters) {
  uint16_t vk = RosetteMachOWin64VirtualKey(code);
  if (!vk) return;
  RosetteMachOWin64KeyEvent value = {0};
  value.virtual_key = vk;
  value.scan_code = (uint16_t)code;
  value.down = down;
  value.repeat = repeat;
  value.modifiers = modifiers;
  if (down && characters) {
    NSUInteger n = MIN(characters.length, 8u);
    for (NSUInteger i = 0; i < n; ++i) {
      unichar c = [characters characterAtIndex:i];
      // Command/control shortcuts must not inject arbitrary control text.
      if ((c >= 0x20 && c != 0x7f) || c == '\r' || c == '\t' || c == '\b') {
        value.text[value.text_length++] = c;
      }
    }
  }
  RosetteMachOWin64InputEvent input = {0};
  input.kind = 1;
  input.key = value;
  RosetteMachOPostWin64Input(input);
}

static BOOL RosetteMachOHandleWin64KeyEvent(NSEvent *event, BOOL down) {
  if (!g_window || event.window != g_window) return NO;
  NSUInteger code = event.keyCode;
  pthread_mutex_lock(&g_keyboard_lock);
  if (code == 111) { // F12 is reserved for keyboard capture.
    if (down && !g_win64_toggle_held && !event.isARepeat) {
      g_win64_text_capture = !g_win64_text_capture;
      g_win64_toggle_held = YES;
      RosetteMachOQueueKeyboardReleasesLocked();
      RosetteMachOClearKeyboardStateLocked();
      for (NSUInteger key = 0; key < 128; ++key) {
        if (g_win64_keys[key]) RosetteMachOQueueWin64KeyLocked(key, NO, NO, 0, nil);
        g_win64_keys[key] = NO;
      }
      ++g_keyboard_packet;
      fprintf(stderr, "macho-processor: Win64 text capture %s (F12 toggles)\n",
              g_win64_text_capture ? "on" : "off");
    } else if (!down) {
      g_win64_toggle_held = NO;
    }
    pthread_mutex_unlock(&g_keyboard_lock);
    return YES;
  }
  BOOL capture = g_win64_text_capture;
  if (capture && code < 128) {
    NSEventModifierFlags flags = event.modifierFlags;
    uint16_t mods = 0;
    if (flags & NSEventModifierFlagShift) mods |= 0x0001;
    if (flags & NSEventModifierFlagControl) mods |= 0x0040;
    if (flags & NSEventModifierFlagOption) mods |= 0x0100;
    if (flags & NSEventModifierFlagCommand) mods |= 0x0400;
    if (flags & NSEventModifierFlagCapsLock) mods |= 0x2000;
    NSString *text = down && !(flags & (NSEventModifierFlagCommand |
                                       NSEventModifierFlagControl)) ?
                         event.characters : nil;
    RosetteMachOQueueWin64KeyLocked(code, down, event.isARepeat, mods, text);
    g_win64_keys[code] = down;
  }
  pthread_mutex_unlock(&g_keyboard_lock);
  return capture;
}

