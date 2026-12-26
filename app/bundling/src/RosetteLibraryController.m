#import "RosetteLibraryController.h"
#import "RosetteGameLibrary.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

@interface RosetteLibraryGradient : NSView
@end
@implementation RosetteLibraryGradient
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSGradient *gradient = [[NSGradient alloc]
        initWithStartingColor:[NSColor colorWithSRGBRed:250/255.0 green:208/255.0 blue:196/255.0 alpha:1]
                  endingColor:[NSColor colorWithSRGBRed:255/255.0 green:209/255.0 blue:255/255.0 alpha:1]];
    [gradient drawFromPoint:NSMakePoint(0, 0) toPoint:NSMakePoint(0, NSHeight(self.bounds))
                    options:NSGradientDrawsBeforeStartingLocation | NSGradientDrawsAfterEndingLocation];
}
@end

@interface RosetteLibraryController () <NSTableViewDataSource, NSTableViewDelegate>
@property(nonatomic, strong) RosetteGameLibrary *library;
@property(nonatomic, copy) NSArray<NSDictionary<NSString *, NSString *> *> *titles;
@property(nonatomic, strong) NSTableView *table;
@property(nonatomic, strong) NSTextField *status;
@property(nonatomic, strong) NSButton *play;
@property(nonatomic, strong) NSTask *task;
@end

@implementation RosetteLibraryController

// Finder has a minimal PATH. Use the same interpreter for catalog and launch.
static NSString *LibraryPython(void) {
    for (NSString *candidate in @[@"/opt/homebrew/bin/python3", @"/usr/local/bin/python3", @"/usr/local/x86brew/bin/python3", @"/usr/bin/python3"]) {
        if (![NSFileManager.defaultManager isExecutableFileAtPath:candidate]) continue;
        NSTask *check = [[NSTask alloc] init];
        check.executableURL = [NSURL fileURLWithPath:candidate];
        check.arguments = @[@"-c", @"import sys; sys.exit(sys.version_info < (3, 11))"];
        check.standardOutput = NSFileHandle.fileHandleWithNullDevice;
        check.standardError = NSFileHandle.fileHandleWithNullDevice;
        if ([check launchAndReturnError:nil]) {
            [check waitUntilExit];
            if (check.terminationStatus == 0) return candidate;
        }
    }
    return nil;
}

- (instancetype)init {
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 760, 490)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                  NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    if (!(self = [super initWithWindow:window])) return nil;
    window.title = @"Rosette Library";
    window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    window.minSize = NSMakeSize(560, 370);
    [window center];
    NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    NSError *error = nil;
    self.library = [[RosetteGameLibrary alloc] initWithDataRoot:[support stringByAppendingPathComponent:@"Rosette"] error:&error];
    if (!self.library) {
        [self showError:error.localizedDescription ?: @"Could not open the library database."];
        return self;
    }
    [self seedLocalTitles];
    [self buildContents];
    [self reload];
    return self;
}

- (void)seedLocalTitles {
    if ([self.library setting:@"seed_v1"]) return;
    NSString *root = [self rosetteRoot];
    NSString *script = [root stringByAppendingPathComponent:@"tools/guest_runtime/scripts/library_catalog.py"];
    NSString *catalog = [NSBundle.mainBundle pathForResource:@"title_catalog" ofType:@"json"];
    NSString *python = LibraryPython();
    if (!python || !catalog || ![NSFileManager.defaultManager fileExistsAtPath:script]) return;
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:python];
    task.arguments = @[script, @"--catalog", catalog, @"--directory", [root stringByAppendingPathComponent:@"ISO_FILE"],
        @"--directory", [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"]];
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:nil]) return;
    NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    if (task.terminationStatus != 0) return;
    NSArray *rows = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![rows isKindOfClass:NSArray.class]) return;
    for (NSDictionary *row in rows) {
        if ([row[@"path"] isKindOfClass:NSString.class] && [row[@"name"] isKindOfClass:NSString.class])
            [self.library addPath:row[@"path"] name:row[@"name"] error:nil];
    }
    [self.library setSetting:@"seed_v1" value:@"1" error:nil];
}

- (NSString *)rosetteRoot {
    NSString *configured = [self.library setting:@"rosette_root"];
    if (configured.length) return configured;
    NSString *text = [NSString stringWithContentsOfFile:[NSHomeDirectory() stringByAppendingPathComponent:@".rosette/source-root"]
                                              encoding:NSUTF8StringEncoding error:nil];
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
}

- (NSString *)xeniaRoot {
    return [self.library setting:@"xenia_root"] ?: @"/Applications/xenia/xenia";
}

- (void)buildContents {
    RosetteLibraryGradient *background = [[RosetteLibraryGradient alloc] initWithFrame:self.window.contentView.bounds];
    background.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.window.contentView = background;
    NSTextField *heading = [NSTextField labelWithString:@"Game Library"];
    heading.font = [NSFont systemFontOfSize:27 weight:NSFontWeightSemibold];
    heading.frame = NSMakeRect(24, 434, 350, 36);
    heading.autoresizingMask = NSViewMinYMargin;
    [background addSubview:heading];
    NSTextField *subtitle = [NSTextField labelWithString:@"Add an ISO, select a title, and press Play."];
    subtitle.font = [NSFont systemFontOfSize:13];
    subtitle.frame = NSMakeRect(25, 409, 500, 20);
    subtitle.autoresizingMask = NSViewMinYMargin | NSViewWidthSizable;
    [background addSubview:subtitle];

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(24, 96, 712, 301)];
    scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    self.table = [[NSTableView alloc] initWithFrame:scroll.contentView.bounds];
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.rowHeight = 28;
    self.table.target = self;
    self.table.doubleAction = @selector(playSelected:);
    NSTableColumn *title = [[NSTableColumn alloc] initWithIdentifier:@"name"];
    title.title = @"Title";
    title.width = 240;
    NSTableColumn *path = [[NSTableColumn alloc] initWithIdentifier:@"path"];
    path.title = @"ISO location";
    path.width = 450;
    [self.table addTableColumn:title];
    [self.table addTableColumn:path];
    scroll.documentView = self.table;
    [background addSubview:scroll];

    NSArray *labels = @[@"Add ISO…", @"Play", @"Rename…", @"Remove", @"Settings…"];
    const SEL actions[] = {@selector(chooseISOs:), @selector(playSelected:), @selector(renameSelected:),
                           @selector(removeSelected:), @selector(showSettings:)};
    CGFloat x = 20;
    for (NSUInteger i = 0; i < labels.count; ++i) {
        NSButton *button = [NSButton buttonWithTitle:labels[i] target:self action:actions[i]];
        button.bezelStyle = NSBezelStyleRounded;
        [button sizeToFit];
        NSRect frame = button.frame;
        frame.origin = NSMakePoint(x, 53);
        button.frame = frame;
        button.autoresizingMask = NSViewMaxXMargin | NSViewMaxYMargin;
        [background addSubview:button];
        if (i == 1) self.play = button;
        x += NSWidth(frame) + 5;
    }
    self.status = [NSTextField labelWithString:@"Ready"];
    self.status.lineBreakMode = NSLineBreakByTruncatingMiddle;
    self.status.font = [NSFont systemFontOfSize:12];
    self.status.frame = NSMakeRect(25, 18, 708, 20);
    self.status.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    [background addSubview:self.status];
}

- (void)showError:(NSString *)message {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Rosette Library";
    alert.informativeText = message;
    [alert addButtonWithTitle:@"OK"];
    if (self.window.visible) [alert beginSheetModalForWindow:self.window completionHandler:nil];
    else [alert runModal];
}

- (void)reload {
    self.titles = [self.library titles] ?: @[];
    [self.table reloadData];
    if (self.titles.count && self.table.selectedRow < 0)
        [self.table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    (void)tableView;
    return self.titles.count;
}
- (id)tableView:(NSTableView *)tableView objectValueForTableColumn:(NSTableColumn *)column row:(NSInteger)row {
    (void)tableView;
    if (row < 0 || (NSUInteger)row >= self.titles.count) return nil;
    return self.titles[row][column.identifier];
}
- (NSDictionary *)selected {
    NSInteger row = self.table.selectedRow;
    return row >= 0 && (NSUInteger)row < self.titles.count ? self.titles[row] : nil;
}

- (void)addISOAtPath:(NSString *)path {
    NSString *standard = path.stringByExpandingTildeInPath.stringByStandardizingPath;
    if (![[standard.pathExtension lowercaseString] isEqual:@"iso"] ||
        ![NSFileManager.defaultManager fileExistsAtPath:standard]) {
        [self showError:@"Choose an existing ISO file."];
        return;
    }
    NSError *error = nil;
    NSString *name = standard.lastPathComponent.stringByDeletingPathExtension;
    NSString *python = LibraryPython();
    NSString *script = [[self rosetteRoot] stringByAppendingPathComponent:@"tools/guest_runtime/scripts/library_catalog.py"];
    NSString *catalog = [NSBundle.mainBundle pathForResource:@"title_catalog" ofType:@"json"];
    if (python && catalog && [NSFileManager.defaultManager fileExistsAtPath:script]) {
        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:python];
        task.arguments = @[script, @"--catalog", catalog, @"--describe", standard];
        NSPipe *pipe = [NSPipe pipe];
        task.standardOutput = pipe;
        task.standardError = NSFileHandle.fileHandleWithNullDevice;
        if ([task launchAndReturnError:nil]) {
            NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
            [task waitUntilExit];
            id description = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([description isKindOfClass:NSDictionary.class] && [description[@"name"] isKindOfClass:NSString.class])
                name = description[@"name"];
        }
    }
    if (![self.library addPath:standard name:name error:&error]) {
        [self showError:error.localizedDescription];
        return;
    }
    [self reload];
    NSUInteger index = [self.titles indexOfObjectPassingTest:^BOOL(NSDictionary *row, NSUInteger idx, BOOL *stop) {
        (void)idx; (void)stop;
        return [row[@"path"] isEqual:standard];
    }];
    if (index != NSNotFound) [self.table selectRowIndexes:[NSIndexSet indexSetWithIndex:index] byExtendingSelection:NO];
}
- (void)chooseISOs:(id)sender {
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = YES;
    panel.allowedContentTypes = @[[UTType typeWithFilenameExtension:@"iso"]];
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response == NSModalResponseOK) for (NSURL *url in panel.URLs) [self addISOAtPath:url.path];
    }];
}
- (void)renameSelected:(id)sender {
    (void)sender;
    NSDictionary *row = [self selected];
    if (!row) return;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Rename library entry";
    [alert addButtonWithTitle:@"Save"];
    [alert addButtonWithTitle:@"Cancel"];
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 310, 24)];
    field.stringValue = row[@"name"];
    alert.accessoryView = field;
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        NSString *name = [field.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (response != NSAlertFirstButtonReturn || !name.length) return;
        NSError *error = nil;
        if (![self.library renamePath:row[@"path"] name:name error:&error]) [self showError:error.localizedDescription];
        [self reload];
    }];
}
- (void)removeSelected:(id)sender {
    (void)sender;
    NSDictionary *row = [self selected];
    if (!row) return;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Remove this library entry?";
    alert.informativeText = @"The ISO file will remain on disk.";
    [alert addButtonWithTitle:@"Remove"];
    [alert addButtonWithTitle:@"Cancel"];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response != NSAlertFirstButtonReturn) return;
        NSError *error = nil;
        if (![self.library removePath:row[@"path"] error:&error]) [self showError:error.localizedDescription];
        [self reload];
    }];
}
- (void)showSettings:(id)sender {
    (void)sender;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Library Settings";
    alert.informativeText = @"These folders apply to every title. The Rosette runner and Xenia capsule must already be built.";
    [alert addButtonWithTitle:@"Save"];
    [alert addButtonWithTitle:@"Cancel"];
    NSView *view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 420, 100)];
    NSTextField *rLabel = [NSTextField labelWithString:@"Rosette folder"];
    rLabel.frame = NSMakeRect(0, 77, 410, 18);
    NSTextField *r = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 51, 420, 24)];
    r.stringValue = [self rosetteRoot];
    NSTextField *xLabel = [NSTextField labelWithString:@"Xenia folder"];
    xLabel.frame = NSMakeRect(0, 28, 410, 18);
    NSTextField *x = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 2, 420, 24)];
    x.stringValue = [self xeniaRoot];
    for (NSView *child in @[rLabel, r, xLabel, x]) [view addSubview:child];
    alert.accessoryView = view;
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response != NSAlertFirstButtonReturn) return;
        NSString *root = r.stringValue.stringByExpandingTildeInPath.stringByStandardizingPath;
        NSString *xenia = x.stringValue.stringByExpandingTildeInPath.stringByStandardizingPath;
        if (![NSFileManager.defaultManager fileExistsAtPath:[root stringByAppendingPathComponent:@"tools/guest_runtime/scripts/rosette-guest-run.sh"]] ||
            ![NSFileManager.defaultManager fileExistsAtPath:[xenia stringByAppendingPathComponent:@"CMakeLists.txt"]]) {
            [self showError:@"Choose valid Rosette and Xenia folders."];
            return;
        }
        [self.library setSetting:@"rosette_root" value:root error:nil];
        [self.library setSetting:@"xenia_root" value:xenia error:nil];
        [self seedLocalTitles];
        [self reload];
    }];
}

- (void)playSelected:(id)sender {
    (void)sender;
    NSDictionary *row = [self selected];
    if (!row || self.task) return;
    NSString *root = [self rosetteRoot];
    NSString *script = [root stringByAppendingPathComponent:@"tools/guest_runtime/scripts/launch_library_title.py"];
    if (![NSFileManager.defaultManager fileExistsAtPath:script]) {
        [self showError:@"Set the Rosette folder in Library Settings."];
        return;
    }
    NSString *python = LibraryPython();
    if (!python) { [self showError:@"Python 3.11 or newer is required by the Xenia launcher."]; return; }
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:python];
    task.arguments = @[script, @"--rosette-root", root, @"--xenia-root", [self xeniaRoot],
                       @"--data-root", self.library.dataRoot, @"--media", row[@"path"]];
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = pipe;
    NSFileHandle *reader = pipe.fileHandleForReading;
    __weak typeof(self) weakSelf = self;
    reader.readabilityHandler = ^(NSFileHandle *handle) {
        NSData *data = handle.availableData;
        if (!data.length) { handle.readabilityHandler = nil; return; }
        NSString *line = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!line) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) strong = weakSelf;
            if (strong.outputHandler) strong.outputHandler(line);
            NSString *last = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (last.length) strong.status.stringValue = last;
        });
    };
    task.terminationHandler = ^(NSTask *finished) {
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) strong = weakSelf;
            strong.task = nil;
            strong.play.enabled = YES;
            strong.status.stringValue = [NSString stringWithFormat:@"Game exited with status %d", finished.terminationStatus];
        });
    };
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) {
        reader.readabilityHandler = nil;
        [self showError:error.localizedDescription];
        return;
    }
    self.task = task;
    self.play.enabled = NO;
    self.status.stringValue = [NSString stringWithFormat:@"Launching %@…", row[@"name"]];
}
@end
