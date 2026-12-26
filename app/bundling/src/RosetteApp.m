#import <Cocoa/Cocoa.h>
#import "RosetteLibraryController.h"

@interface RosetteAppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate, NSTextViewDelegate>
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) NSTextView *logView;
@property(nonatomic, strong) NSMutableArray<NSWindow *> *traceWindows;
@property(nonatomic, strong) NSURL *lastTraceURL;
@property(nonatomic, strong) RosetteLibraryController *libraryController;
@end

@implementation RosetteAppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    [self buildMenuBar];
    [self buildWindow];
    [self.window orderOut:nil];
    self.traceWindows = [NSMutableArray array];
    [self appendLine:@"Rosette is ready."];
    [self showLibrary:nil];
}

- (RosetteLibraryController *)ensureLibrary {
    if (!self.libraryController) {
        self.libraryController = [[RosetteLibraryController alloc] init];
        __weak typeof(self) weakSelf = self;
        self.libraryController.outputHandler = ^(NSString *line) { [weakSelf appendLine:line]; };
    }
    return self.libraryController;
}

- (void)showLibrary:(id)sender {
    (void)sender;
    [[self ensureLibrary] showWindow:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (void)showRunLog:(id)sender {
    (void)sender;
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    (void)sender;
    return NO;
}

- (BOOL)application:(NSApplication *)sender openFile:(NSString *)filename {
    (void)sender;
    [self openProgramAtPath:filename];
    return YES;
}

- (void)application:(NSApplication *)sender openFiles:(NSArray<NSString *> *)filenames {
    (void)sender;
    for (NSString *path in filenames) {
        [self openProgramAtPath:path];
    }
    [NSApp replyToOpenOrPrint:NSApplicationDelegateReplySuccess];
}

- (void)buildWindow {
    NSRect frame = NSMakeRect(0, 0, 820, 520);
    self.window = [[NSWindow alloc] initWithContentRect:frame
                                              styleMask:(NSWindowStyleMaskTitled |
                                                         NSWindowStyleMaskClosable |
                                                         NSWindowStyleMaskMiniaturizable |
                                                         NSWindowStyleMaskResizable)
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    [self.window setTitle:@"Rosette"];
    [self.window setDelegate:self];
    [self.window center];

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:[[self.window contentView] bounds]];
    [scroll setAutoresizingMask:(NSViewWidthSizable | NSViewHeightSizable)];
    [scroll setHasVerticalScroller:YES];
    [scroll setHasHorizontalScroller:NO];

    self.logView = [[NSTextView alloc] initWithFrame:[[self.window contentView] bounds]];
    [self.logView setEditable:NO];
    [self.logView setSelectable:YES];
    [self.logView setDelegate:self];
    [self.logView setFont:[NSFont monospacedSystemFontOfSize:13.0 weight:NSFontWeightRegular]];
    [self.logView setTextColor:[NSColor labelColor]];
    [self.logView setBackgroundColor:[NSColor textBackgroundColor]];
    [self.logView setTypingAttributes:[self logTextAttributes]];
    [self.logView setLinkTextAttributes:@{
        NSForegroundColorAttributeName: [NSColor linkColor],
        NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle),
    }];
    [self.logView setTextContainerInset:NSMakeSize(12.0, 12.0)];
    [[self.logView textContainer] setWidthTracksTextView:YES];
    [scroll setDocumentView:self.logView];

    [[self.window contentView] addSubview:scroll];
    [self.window makeKeyAndOrderFront:nil];
}

- (void)buildMenuBar {
    NSMenu *menubar = [[NSMenu alloc] initWithTitle:@""];
    [NSApp setMainMenu:menubar];

    NSMenuItem *appItem = [[NSMenuItem alloc] initWithTitle:@"" action:nil keyEquivalent:@""];
    [menubar addItem:appItem];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"Rosette"];
    [appItem setSubmenu:appMenu];
    [appMenu addItemWithTitle:@"About Rosette" action:@selector(showAbout:) keyEquivalent:@""].target = self;
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"Quit Rosette" action:@selector(terminate:) keyEquivalent:@"q"];

    NSMenuItem *fileItem = [[NSMenuItem alloc] initWithTitle:@"File" action:nil keyEquivalent:@""];
    [menubar addItem:fileItem];
    NSMenu *fileMenu = [[NSMenu alloc] initWithTitle:@"File"];
    [fileItem setSubmenu:fileMenu];
    NSMenuItem *openItem = [fileMenu addItemWithTitle:@"Open Executable or App..." action:@selector(openExecutable:) keyEquivalent:@"o"];
    [openItem setTarget:self];
    NSMenuItem *openAppItem = [fileMenu addItemWithTitle:@"Open Application Bundle..." action:@selector(openApplication:) keyEquivalent:@"O"];
    [openAppItem setTarget:self];
    [fileMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *installItem = [fileMenu addItemWithTitle:@"Install to Applications" action:@selector(installToApplications:) keyEquivalent:@""];
    [installItem setTarget:self];
    NSMenuItem *registerItem = [fileMenu addItemWithTitle:@"Register File Association" action:@selector(registerFileAssociation:) keyEquivalent:@""];
    [registerItem setTarget:self];
    [fileMenu addItem:[NSMenuItem separatorItem]];
    [fileMenu addItemWithTitle:@"Close Window" action:@selector(performClose:) keyEquivalent:@"w"];

    NSMenuItem *editItem = [[NSMenuItem alloc] initWithTitle:@"Edit" action:nil keyEquivalent:@""];
    [menubar addItem:editItem];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    [editItem setSubmenu:editMenu];
    [editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItem:[NSMenuItem separatorItem]];
    [editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];

    NSMenuItem *viewItem = [[NSMenuItem alloc] initWithTitle:@"View" action:nil keyEquivalent:@""];
    [menubar addItem:viewItem];
    NSMenu *viewMenu = [[NSMenu alloc] initWithTitle:@"View"];
    [viewItem setSubmenu:viewMenu];
    [viewMenu addItemWithTitle:@"Game Library" action:@selector(showLibrary:) keyEquivalent:@"1"].target = self;
    [viewMenu addItemWithTitle:@"Run Log" action:@selector(showRunLog:) keyEquivalent:@"2"].target = self;
    [viewMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *clearItem = [viewMenu addItemWithTitle:@"Clear Log" action:@selector(clearLog:) keyEquivalent:@"k"];
    [clearItem setTarget:self];

    NSMenuItem *windowItem = [[NSMenuItem alloc] initWithTitle:@"Window" action:nil keyEquivalent:@""];
    [menubar addItem:windowItem];
    NSMenu *windowMenu = [[NSMenu alloc] initWithTitle:@"Window"];
    [windowItem setSubmenu:windowMenu];
    [NSApp setWindowsMenu:windowMenu];
    NSMenuItem *traceItem = [windowMenu addItemWithTitle:@"Trace Window" action:@selector(openTraceWindow:) keyEquivalent:@"t"];
    [traceItem setTarget:self];
    [traceItem setKeyEquivalentModifierMask:(NSEventModifierFlagCommand | NSEventModifierFlagOption)];
    [windowMenu addItem:[NSMenuItem separatorItem]];
    [windowMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [windowMenu addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];

    NSMenuItem *helpItem = [[NSMenuItem alloc] initWithTitle:@"Help" action:nil keyEquivalent:@""];
    [menubar addItem:helpItem];
    NSMenu *helpMenu = [[NSMenu alloc] initWithTitle:@"Help"];
    [helpItem setSubmenu:helpMenu];
    NSMenuItem *helpAction = [helpMenu addItemWithTitle:@"Rosette Help" action:@selector(showHelp:) keyEquivalent:@"?"];
    [helpAction setTarget:self];
}

- (void)openExecutable:(id)sender {
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    [panel setAllowsMultipleSelection:NO];
    [panel setCanChooseDirectories:NO];
    [panel setCanChooseFiles:YES];
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse result) {
        if (result == NSModalResponseOK) {
            [self openProgramAtPath:[[panel URL] path]];
        }
    }];
}

- (void)openApplication:(id)sender {
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    [panel setAllowsMultipleSelection:NO];
    [panel setCanChooseDirectories:NO];
    [panel setCanChooseFiles:YES];
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse result) {
        if (result == NSModalResponseOK) {
            [self openProgramAtPath:[[panel URL] path]];
        }
    }];
}

- (void)openProgramAtPath:(NSString *)path {
    if (path.length == 0) {
        return;
    }
    if ([path.pathExtension.lowercaseString isEqual:@"iso"]) {
        [self showLibrary:nil];
        [[self ensureLibrary] addISOAtPath:path];
        return;
    }
    if ([[[path pathExtension] lowercaseString] isEqualToString:@"app"]) {
        [self openApplicationAtPath:path];
        return;
    }
    [self openExecutableAtPath:path];
}

- (void)openExecutableAtPath:(NSString *)path {
    if (path.length == 0) {
        return;
    }
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [self appendLine:[NSString stringWithFormat:@"Opening %@", path]];
    self.lastTraceURL = [NSURL fileURLWithPath:[path stringByAppendingString:@".trace.log"]];
    [self runAuxiliaryExecutable:@"rosette_exe_runner" arguments:@[ @"--open", path ]];
}

- (void)openApplicationAtPath:(NSString *)path {
    if (path.length == 0) {
        return;
    }
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [self appendLine:[NSString stringWithFormat:@"Opening app bundle %@", path]];
    self.lastTraceURL = [self traceURLForApplicationAtPath:path];
    [self runAuxiliaryExecutable:@"rosette-cli" arguments:@[ @"--open-app", path ]];
}

- (NSURL *)traceURLForApplicationAtPath:(NSString *)path {
    NSArray<NSString *> *dirs = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
    NSString *base = dirs.firstObject ?: NSTemporaryDirectory();
    NSString *traceDir = [[base stringByAppendingPathComponent:@"Rosette"] stringByAppendingPathComponent:@"Traces"];
    NSString *appName = [path lastPathComponent];
    if (appName.length == 0) {
        appName = @"Application.app";
    }
    NSString *traceName = [appName stringByAppendingString:@".trace.log"];
    return [NSURL fileURLWithPath:[traceDir stringByAppendingPathComponent:traceName]];
}

- (void)installToApplications:(id)sender {
    (void)sender;
    [self appendLine:@"Installing Rosette to /Applications"];
    [self runHelperWithArguments:@[ @"--install", @"/Applications" ]];
}

- (void)registerFileAssociation:(id)sender {
    (void)sender;
    [self appendLine:@"Registering Rosette with LaunchServices"];
    [self runHelperWithArguments:@[ @"--register" ]];
}

- (void)clearLog:(id)sender {
    (void)sender;
    [self.logView setString:@""];
    [self.logView setTypingAttributes:[self logTextAttributes]];
}

- (void)openTraceWindow:(id)sender {
    (void)sender;
    if (self.lastTraceURL) {
        [self openTraceWindowForURL:self.lastTraceURL];
        return;
    }

    NSOpenPanel *panel = [NSOpenPanel openPanel];
    [panel setAllowsMultipleSelection:NO];
    [panel setCanChooseDirectories:NO];
    [panel setCanChooseFiles:YES];
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse result) {
        if (result != NSModalResponseOK) return;
        NSURL *url = [panel URL];
        if (url) {
            [self openTraceWindowForURL:url];
        }
    }];
}

- (void)showAbout:(id)sender {
    (void)sender;
    NSAlert *alert = [[NSAlert alloc] init];
    [alert setMessageText:@"Rosette"];
    [alert setInformativeText:@"x86/x64/DOS translation shell for macOS."];
    [alert addButtonWithTitle:@"OK"];
    [alert beginSheetModalForWindow:self.window completionHandler:nil];
}

- (void)showHelp:(id)sender {
    (void)sender;
    NSAlert *alert = [[NSAlert alloc] init];
    [alert setMessageText:@"Rosette Help"];
    [alert setInformativeText:@"Use File > Open Executable or App to inspect Windows/DOS executables and macOS app bundles. App-bundle intake records a trace now; 32-bit macOS translation is still pending."];
    [alert addButtonWithTitle:@"OK"];
    [alert beginSheetModalForWindow:self.window completionHandler:nil];
}

- (void)runHelperWithArguments:(NSArray<NSString *> *)arguments {
    [self runAuxiliaryExecutable:@"rosette-cli" arguments:arguments];
}

- (void)runAuxiliaryExecutable:(NSString *)executableName arguments:(NSArray<NSString *> *)arguments {
    NSString *helper = [[NSBundle mainBundle] pathForAuxiliaryExecutable:executableName];
    if (helper.length == 0) {
        [self appendLine:[NSString stringWithFormat:@"error: bundled %@ helper was not found", executableName]];
        return;
    }

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSTask *task = [[NSTask alloc] init];
        [task setExecutableURL:[NSURL fileURLWithPath:helper]];
        [task setArguments:arguments];

        NSPipe *pipe = [NSPipe pipe];
        [task setStandardOutput:pipe];
        [task setStandardError:pipe];
        NSFileHandle *readHandle = [pipe fileHandleForReading];
        __block BOOL sawOutput = NO;

        [readHandle setReadabilityHandler:^(NSFileHandle *handle) {
            NSData *data = [handle availableData];
            if (data.length == 0) {
                return;
            }
            sawOutput = YES;
            NSString *output = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            if (output.length == 0) {
                output = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
            }
            if (output.length > 0) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self appendLine:output];
                });
            }
        }];

        NSError *error = nil;
        BOOL launched = [task launchAndReturnError:&error];
        if (!launched) {
            [readHandle setReadabilityHandler:nil];
            NSString *message = [NSString stringWithFormat:@"error: %@", [error localizedDescription]];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self appendLine:message];
            });
            return;
        }

        [task waitUntilExit];
        [readHandle setReadabilityHandler:nil];
        if (!sawOutput) {
            NSString *output = [NSString stringWithFormat:@"helper exited with status %d", [task terminationStatus]];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self appendLine:output];
            });
        }
    });
}

- (void)appendLine:(NSString *)line {
    if (line.length == 0) {
        return;
    }
    NSString *withNewline = [line hasSuffix:@"\n"] ? line : [line stringByAppendingString:@"\n"];
    NSAttributedString *attr = [self attributedLogString:withNewline];
    [[self.logView textStorage] appendAttributedString:attr];
    [self.logView scrollRangeToVisible:NSMakeRange([[self.logView string] length], 0)];
}

- (NSAttributedString *)attributedLogString:(NSString *)text {
    NSMutableAttributedString *attr = [[NSMutableAttributedString alloc] initWithString:text attributes:[self logTextAttributes]];
    NSString *needle = @"trace: ";
    NSUInteger searchLocation = 0;
    while (searchLocation < text.length) {
        NSRange searchRange = NSMakeRange(searchLocation, text.length - searchLocation);
        NSRange marker = [text rangeOfString:needle options:0 range:searchRange];
        if (marker.location == NSNotFound) {
            break;
        }

        NSUInteger pathStart = NSMaxRange(marker);
        NSRange tailRange = NSMakeRange(pathStart, text.length - pathStart);
        NSRange newline = [text rangeOfCharacterFromSet:[NSCharacterSet newlineCharacterSet] options:0 range:tailRange];
        NSUInteger pathEnd = newline.location == NSNotFound ? text.length : newline.location;
        NSRange pathRange = NSMakeRange(pathStart, pathEnd - pathStart);
        NSString *rawPath = [text substringWithRange:pathRange];
        NSString *path = [rawPath stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (path.length > 0) {
            NSURL *url = [path hasPrefix:@"file://"] ? [NSURL URLWithString:path] : [NSURL fileURLWithPath:path];
            if (url) {
                self.lastTraceURL = url;
                [attr addAttribute:NSLinkAttributeName value:url range:pathRange];
                [attr addAttribute:NSForegroundColorAttributeName value:[NSColor linkColor] range:pathRange];
                [attr addAttribute:NSUnderlineStyleAttributeName value:@(NSUnderlineStyleSingle) range:pathRange];
            }
        }
        searchLocation = pathEnd;
    }
    return attr;
}

- (BOOL)textView:(NSTextView *)textView clickedOnLink:(id)link atIndex:(NSUInteger)charIndex {
    (void)textView;
    (void)charIndex;
    NSURL *url = [link isKindOfClass:[NSURL class]] ? (NSURL *)link : [NSURL URLWithString:[link description]];
    if (!url) {
        return NO;
    }
    [self openTraceWindowForURL:url];
    return YES;
}

- (void)openTraceWindowForURL:(NSURL *)url {
    self.lastTraceURL = url;
    NSError *error = nil;
    NSString *text = [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:&error];
    if (!text) {
        text = [NSString stringWithFormat:@"Could not open trace:\n%@\n\n%@", [url path], [error localizedDescription] ?: @"unknown error"];
    }

    NSWindow *traceWindow = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 860, 600)
                                                       styleMask:(NSWindowStyleMaskTitled |
                                                                  NSWindowStyleMaskClosable |
                                                                  NSWindowStyleMaskMiniaturizable |
                                                                  NSWindowStyleMaskResizable)
                                                         backing:NSBackingStoreBuffered
                                                           defer:NO];
    [traceWindow setTitle:[[url path] lastPathComponent] ?: @"trace.log"];
    [traceWindow setDelegate:self];
    [traceWindow center];

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:[[traceWindow contentView] bounds]];
    [scroll setAutoresizingMask:(NSViewWidthSizable | NSViewHeightSizable)];
    [scroll setHasVerticalScroller:YES];
    [scroll setHasHorizontalScroller:YES];

    NSTextView *traceView = [[NSTextView alloc] initWithFrame:[[traceWindow contentView] bounds]];
    [traceView setEditable:NO];
    [traceView setSelectable:YES];
    [traceView setHorizontallyResizable:YES];
    [traceView setTextColor:[NSColor labelColor]];
    [traceView setBackgroundColor:[NSColor textBackgroundColor]];
    [traceView setFont:[NSFont monospacedSystemFontOfSize:12.0 weight:NSFontWeightRegular]];
    [traceView setTextContainerInset:NSMakeSize(12.0, 12.0)];
    [traceView setString:text];
    [[traceView textContainer] setWidthTracksTextView:NO];
    [scroll setDocumentView:traceView];
    [[traceWindow contentView] addSubview:scroll];

    [self.traceWindows addObject:traceWindow];
    [traceWindow makeKeyAndOrderFront:nil];
}

- (void)windowWillClose:(NSNotification *)notification {
    NSWindow *closingWindow = [notification object];
    if (closingWindow != self.window) {
        [self.traceWindows removeObject:closingWindow];
    }
}

- (NSDictionary<NSAttributedStringKey, id> *)logTextAttributes {
    NSFont *font = self.logView.font ?: [NSFont monospacedSystemFontOfSize:13.0 weight:NSFontWeightRegular];
    return @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: [NSColor labelColor],
    };
}

@end

int main(int argc, const char *argv[]) {
    (void)argc;
    (void)argv;

    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        RosetteAppDelegate *delegate = [[RosetteAppDelegate alloc] init];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        [app setDelegate:delegate];
        [app run];
    }
    return 0;
}
