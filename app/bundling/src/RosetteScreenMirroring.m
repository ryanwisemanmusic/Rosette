#import "RosetteScreenMirroring.h"
#import "RosetteLibraryController.h"
#import "RosetteMirrorGeometry.h"
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOSurface/IOSurface.h>
#import <QuartzCore/QuartzCore.h>

static NSString *const GeometryRequest = @"org.rosette.runner.geometry-request";
static NSString *const GeometryUpdate = @"org.rosette.runner.geometry-update";

// A separate, chrome-free view of the library, drawn at the display's scale.
@interface RosetteMirrorLibraryView : NSView
@property(nonatomic, weak) RosetteLibraryController *library;
@end
@implementation RosetteMirrorLibraryView
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSRect bounds = self.bounds;
    if (self.library.gameRunning) {
        [NSColor.blackColor setFill];
        NSRectFill(bounds);
        return;
    }
    NSGradient *gradient = [[NSGradient alloc] initWithStartingColor:
        [NSColor colorWithSRGBRed:1 green:209/255.0 blue:1 alpha:1]
        endingColor:[NSColor colorWithSRGBRed:250/255.0 green:208/255.0 blue:196/255.0 alpha:1]];
    [gradient drawInRect:bounds angle:90];
    CGFloat scale = MIN(bounds.size.width / 1280, bounds.size.height / 720);
    if (scale <= 0) return;
    NSAffineTransform *transform = [NSAffineTransform transform];
    [transform translateXBy:(bounds.size.width - 1280 * scale)/2 yBy:(bounds.size.height - 720 * scale)/2];
    [transform scaleBy:scale];
    [NSGraphicsContext saveGraphicsState];
    [transform concat];
    NSDictionary *heading = @{NSFontAttributeName:[NSFont systemFontOfSize:44 weight:NSFontWeightSemibold],
                              NSForegroundColorAttributeName:NSColor.blackColor};
    [@"Game Library" drawAtPoint:NSMakePoint(64, 48) withAttributes:heading];
    NSDictionary *sub = @{NSFontAttributeName:[NSFont systemFontOfSize:21],
                          NSForegroundColorAttributeName:NSColor.darkGrayColor};
    [@"Select a title with your controller" drawAtPoint:NSMakePoint(66, 108) withAttributes:sub];
    NSArray *titles = self.library.titles ?: @[];
    NSInteger selected = self.library.selectedIndex;
    NSInteger first = MAX(0, selected - 7);
    for (NSInteger i = first; i < (NSInteger)titles.count && i < first + 9; i++) {
        NSRect row = NSMakeRect(64, 164 + (i - first) * 53, 1152, 48);
        BOOL chosen = i == selected;
        [(chosen ? [NSColor colorWithSRGBRed:0.22 green:0.24 blue:0.52 alpha:1] :
                   [NSColor colorWithWhite:1 alpha:0.55]) setFill];
        [[NSBezierPath bezierPathWithRoundedRect:row xRadius:8 yRadius:8] fill];
        NSString *name = titles[i][@"name"] ?: @"";
        NSDictionary *style = @{NSFontAttributeName:[NSFont systemFontOfSize:24 weight:chosen ? NSFontWeightSemibold : NSFontWeightRegular],
                                NSForegroundColorAttributeName:chosen ? NSColor.whiteColor : NSColor.blackColor};
        [name drawInRect:NSMakeRect(84, row.origin.y + 9, 1100, 36) withAttributes:style];
    }
    if (!titles.count) [@"Add an ISO in the Rosette Library window." drawAtPoint:NSMakePoint(66, 180) withAttributes:sub];
    [NSGraphicsContext restoreGraphicsState];
}
@end

// The mirror never takes keyboard focus or receives pointer input.
@interface RosetteMirrorWindow : NSWindow
@end
@implementation RosetteMirrorWindow
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

@interface RosetteScreenMirroring () <SCStreamOutput, SCStreamDelegate>
@property(nonatomic, weak) RosetteLibraryController *library;
@property(nonatomic, strong) NSPopUpButton *displayChoice;
@property(nonatomic, strong) NSPopUpButton *sizeChoice;
@property(nonatomic, strong) NSPopUpButton *rateChoice;
@property(nonatomic, strong) NSButton *toggle;
@property(nonatomic, strong) NSTextField *status;
@property(nonatomic, strong) RosetteMirrorWindow *mirror;
@property(nonatomic, strong) RosetteMirrorLibraryView *libraryView;
@property(nonatomic, strong) CALayer *picture;
@property(nonatomic, strong) SCStream *stream;
@property(nonatomic, strong) NSTimer *refresh;
@property(nonatomic, strong) NSMutableArray<NSScreen *> *displays;
@property(nonatomic) BOOL enabled;
@property(nonatomic) BOOL finding;
@property(nonatomic) CGWindowID capturedWindow;
@property(nonatomic) CGWindowID targetWindow;
@property(nonatomic) CGDirectDisplayID displayID;
@property(nonatomic) NSUInteger generation;
@property(nonatomic) CGRect crop;
@property(nonatomic) BOOL framePending;
@property(nonatomic) CVPixelBufferRef pendingBuffer;
@property(nonatomic, strong) SCStream *pendingStream;
@property(nonatomic, strong) dispatch_queue_t captureQueue;
@end

@implementation RosetteScreenMirroring
static CGDirectDisplayID RosetteDisplayID(NSScreen *screen) {
    return [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
}

- (BOOL)isActive { return self.enabled; }
- (instancetype)initWithLibrary:(RosetteLibraryController *)library {
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 490, 252)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
        backing:NSBackingStoreBuffered defer:NO];
    if (!(self = [super initWithWindow:window])) return nil;
    _library = library;
    _captureQueue = dispatch_queue_create("org.rosette.mirror.capture", DISPATCH_QUEUE_SERIAL);
    window.title = @"Screen Mirroring";
    [window center];
    NSView *view = window.contentView;
    NSArray *labels = @[@"Display", @"Resolution", @"Frame rate"];
    for (NSUInteger i = 0; i < labels.count; i++) {
        NSTextField *label = [NSTextField labelWithString:labels[i]];
        label.frame = NSMakeRect(24, 196 - i * 39, 105, 23);
        [view addSubview:label];
    }
    _displayChoice = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(134, 194, 330, 27)];
    _sizeChoice = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(134, 155, 330, 27)];
    [_sizeChoice addItemsWithTitles:@[@"1920 × 1080", @"2560 × 1440", @"3840 × 2160"]];
    [_sizeChoice selectItemAtIndex:2];
    _rateChoice = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(134, 116, 330, 27)];
    [_rateChoice addItemsWithTitles:@[@"30 FPS", @"60 FPS"]];
    [_rateChoice selectItemAtIndex:1];
    for (NSView *v in @[_displayChoice, _sizeChoice, _rateChoice]) [view addSubview:v];
    _status = [NSTextField wrappingLabelWithString:@"Connect the TV as an extended display in macOS Displays."];
    _status.frame = NSMakeRect(24, 47, 440, 61);
    _status.font = [NSFont systemFontOfSize:12];
    [view addSubview:_status];
    _toggle = [NSButton buttonWithTitle:@"Start Mirroring" target:self action:@selector(toggleMirroring:)];
    _toggle.frame = NSMakeRect(310, 10, 154, 32);
    [view addSubview:_toggle];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(screensChanged:)
        name:NSApplicationDidChangeScreenParametersNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(libraryChanged:)
        name:@"RosetteLibraryChanged" object:library];
    [NSDistributedNotificationCenter.defaultCenter addObserver:self selector:@selector(geometryChanged:)
        name:GeometryUpdate object:nil];
    [self refreshDisplays];
    return self;
}
- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [NSDistributedNotificationCenter.defaultCenter removeObserver:self];
    [_refresh invalidate];
    if (_pendingBuffer) CVPixelBufferRelease(_pendingBuffer);
}
- (void)showSettings:(id)sender {
    (void)sender;
    [self refreshDisplays];
    [self showWindow:nil];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}
- (void)refreshDisplays {
    NSScreen *old = self.displayChoice.selectedItem.representedObject;
    NSArray<NSScreen *> *screens = NSScreen.screens;
    self.displays = [NSMutableArray array];
    [self.displayChoice removeAllItems];
    for (NSScreen *screen in screens) {
        CGDirectDisplayID display = RosetteDisplayID(screen);
        // An external TV can be the primary display. Identify the built-in
        // panel by its display ID rather than by its position in the array.
        if (!display || CGDisplayIsBuiltin(display)) continue;
        [self.displays addObject:screen];
        [self.displayChoice addItemWithTitle:screen.localizedName ?: @"External display"];
        self.displayChoice.lastItem.representedObject = screen;
        if (screen == old) [self.displayChoice selectItem:self.displayChoice.lastItem];
    }
    self.toggle.enabled = self.enabled || self.displays.count > 0;
}
- (void)screensChanged:(NSNotification *)notification {
    (void)notification;
    [self refreshDisplays];
    if (!self.enabled) return;
    for (NSScreen *screen in self.displays) {
        if (RosetteDisplayID(screen) == self.displayID) {
            [self.mirror setFrame:screen.frame display:YES];
            self.picture.frame = self.libraryView.bounds;
            return;
        }
    }
    [self stopMirroring];
}
- (void)toggleMirroring:(id)sender {
    (void)sender;
    if (self.enabled) { [self stopMirroring]; return; }
    NSScreen *screen = self.displayChoice.selectedItem.representedObject;
    if (!screen) { self.status.stringValue = @"Connect an external display first."; return; }
    self.enabled = YES;
    self.displayID = RosetteDisplayID(screen);
    ++self.generation;
    self.mirror = [[RosetteMirrorWindow alloc] initWithContentRect:screen.frame
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO screen:screen];
    self.mirror.backgroundColor = NSColor.blackColor;
    self.mirror.opaque = YES;
    self.mirror.hasShadow = NO;
    self.mirror.ignoresMouseEvents = YES;
    self.mirror.releasedWhenClosed = NO;
    [self.mirror setFrame:screen.frame display:YES];
    self.libraryView = [[RosetteMirrorLibraryView alloc] initWithFrame:NSMakeRect(0, 0, screen.frame.size.width, screen.frame.size.height)];
    self.libraryView.library = self.library;
    self.libraryView.wantsLayer = YES;
    self.mirror.contentView = self.libraryView;
    self.picture = [CALayer layer];
    self.picture.backgroundColor = NSColor.blackColor.CGColor;
    self.picture.contentsGravity = kCAGravityResizeAspect;
    self.picture.frame = self.libraryView.bounds;
    self.picture.hidden = YES;
    [self.libraryView.layer addSublayer:self.picture];
    [self.mirror orderFrontRegardless];
    self.toggle.title = @"Stop Mirroring";
    self.displayChoice.enabled = self.sizeChoice.enabled = self.rateChoice.enabled = NO;
    self.status.stringValue = @"Mirroring library content. The game window is captured when a game starts.";
    [self.window orderOut:nil];
    [self.library.window makeKeyAndOrderFront:nil];
    __weak typeof(self) weakSelf = self;
    self.refresh = [NSTimer timerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) {
        (void)timer; [weakSelf updateSource];
    }];
    [NSRunLoop.mainRunLoop addTimer:self.refresh forMode:NSRunLoopCommonModes];
    [self updateSource];
}
- (void)stopCapture {
    ++self.generation;
    SCStream *stream = self.stream;
    self.stream = nil;
    self.capturedWindow = 0;
    self.targetWindow = 0;
    self.crop = CGRectNull;
    self.finding = NO;
    if (stream) [stream stopCaptureWithCompletionHandler:^(NSError *error) { (void)error; }];
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    self.picture.contents = nil;
    self.picture.hidden = YES;
    [CATransaction commit];
}
- (void)stopMirroring {
    self.enabled = NO;
    self.displayID = 0;
    [self.refresh invalidate]; self.refresh = nil;
    [self stopCapture];
    [self.mirror orderOut:nil]; [self.mirror close];
    self.mirror = nil; self.libraryView = nil; self.picture = nil;
    self.toggle.title = @"Start Mirroring";
    self.displayChoice.enabled = self.sizeChoice.enabled = self.rateChoice.enabled = YES;
    self.status.stringValue = @"Mirroring stopped.";
    [self refreshDisplays];
}
- (void)libraryChanged:(NSNotification *)notification {
    (void)notification;
    [self.libraryView setNeedsDisplay:YES];
    if (self.enabled) [self updateSource];
}
- (void)geometryChanged:(NSNotification *)notification {
    NSDictionary *info = notification.userInfo;
    if (!self.enabled || !self.library.gameRunning ||
        ![info[@"session"] isEqualToString:self.library.mirrorSession]) return;
    CGWindowID window = [info[@"window"] unsignedIntValue];
    if (!window) return;
    if (self.capturedWindow && window != self.capturedWindow) [self stopCapture];
    CGFloat w = [info[@"frameWidth"] doubleValue], h = [info[@"frameHeight"] doubleValue];
    CGRect crop;
    if (!RosetteMirrorCrop(CGRectMake([info[@"left"] doubleValue], [info[@"top"] doubleValue],
                                       [info[@"width"] doubleValue], [info[@"height"] doubleValue]),
                            CGSizeMake(w, h), &crop)) return;
    self.crop = crop;
    self.targetWindow = window;
    if (!self.stream && !self.finding) [self updateSource];
}
- (void)updateSource {
    if (!self.enabled) return;
    [self.libraryView setNeedsDisplay:YES];
    if (!self.library.gameRunning) {
        if (self.stream || self.finding) [self stopCapture];
        self.picture.hidden = YES;
        self.status.stringValue = @"Mirroring library content. The game window is captured when a game starts.";
        return;
    }
    [self.libraryView setNeedsDisplay:YES];
    if (self.stream) {
        [NSDistributedNotificationCenter.defaultCenter postNotificationName:GeometryRequest object:nil userInfo:nil deliverImmediately:YES];
        return;
    }
    if (self.finding) return;
    if (!self.targetWindow) {
        self.status.stringValue = @"Waiting for this library's Rosette Runner window…";
        [NSDistributedNotificationCenter.defaultCenter postNotificationName:GeometryRequest object:nil
            userInfo:nil deliverImmediately:YES];
        return;
    }
    if (!CGPreflightScreenCaptureAccess()) {
        self.status.stringValue = @"Game capture needs Screen Recording permission for Rosette. Use Rosette → Screen Recording Permissions, then reopen Rosette.";
        return;
    }
    self.finding = YES;
    NSUInteger generation = self.generation;
    __weak typeof(self) weakSelf = self;
    [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:NO
        completionHandler:^(SCShareableContent *content, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) self = weakSelf;
            if (!self || !self.enabled || generation != self.generation) return;
            self.finding = NO;
            if (error) { self.status.stringValue = error.localizedDescription; return; }
            SCWindow *best = nil;
            for (SCWindow *window in content.windows) {
                if (window.windowID != self.targetWindow ||
                    ![window.owningApplication.bundleIdentifier isEqualToString:@"org.rosette.runner"]) continue;
                best = window;
                break;
            }
            if (!best) { self.status.stringValue = @"Waiting for the Rosette Runner window…"; return; }
            [self startCapture:best generation:generation];
        });
    }];
}
- (void)startCapture:(SCWindow *)window generation:(NSUInteger)generation {
    SCStreamConfiguration *config = [[SCStreamConfiguration alloc] init];
    const CGSize sizes[] = {{1920,1080}, {2560,1440}, {3840,2160}};
    CGSize max = sizes[MAX(0, MIN(2, self.sizeChoice.indexOfSelectedItem))];
    CGFloat w = window.frame.size.width, h = window.frame.size.height;
    if (w <= 0 || h <= 0) return;
    CGFloat scale = MIN(max.width / w, max.height / h);
    config.width = MAX(2, (size_t)(w * scale) & ~(size_t)1);
    config.height = MAX(2, (size_t)(h * scale) & ~(size_t)1);
    config.pixelFormat = kCVPixelFormatType_32BGRA;
    config.queueDepth = 2;
    config.showsCursor = NO;
    config.scalesToFit = YES;
    config.minimumFrameInterval = CMTimeMake(1, self.rateChoice.indexOfSelectedItem == 0 ? 30 : 60);
    if (@available(macOS 14.0, *)) {
        config.preservesAspectRatio = YES;
        config.ignoreGlobalClipSingleWindow = YES;
        config.ignoreShadowsSingleWindow = YES;
    }
    SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:window];
    SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:config delegate:self];
    NSError *error = nil;
    if (![stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:self.captureQueue error:&error]) {
        self.status.stringValue = error.localizedDescription ?: @"Could not attach window capture.";
        return;
    }
    self.capturedWindow = window.windowID;
    self.stream = stream;
    [NSDistributedNotificationCenter.defaultCenter postNotificationName:GeometryRequest object:nil userInfo:nil deliverImmediately:YES];
    __weak typeof(self) weakSelf = self;
    [stream startCaptureWithCompletionHandler:^(NSError *startError) {
        if (!startError) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) self = weakSelf;
            if (self && self.generation == generation && self.stream == stream) {
                [self stopCapture];
                self.status.stringValue = startError.localizedDescription ?: @"Window capture did not start.";
            }
        });
    }];
    self.status.stringValue = @"Capturing the game window without the cursor or window frame.";
}
- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.stream != stream) return;
        [self stopCapture];
        self.status.stringValue = error.localizedDescription ?: @"Window capture stopped.";
    });
}
- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
    if (type != SCStreamOutputTypeScreen || !CMSampleBufferIsValid(sample)) return;
    NSArray *attachments = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, false);
    NSDictionary *info = attachments.firstObject;
    if ([info[SCStreamFrameInfoStatus] integerValue] != SCFrameStatusComplete) return;
    CVPixelBufferRef buffer = CMSampleBufferGetImageBuffer(sample);
    if (!buffer) return;
    // Keep at most one pending surface. Slow displays drop stale frames.
    @synchronized (self) {
        if (self.pendingBuffer) CVPixelBufferRelease(self.pendingBuffer);
        self.pendingBuffer = CVPixelBufferRetain(buffer);
        self.pendingStream = stream;
        if (self.framePending) return;
        self.framePending = YES;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        CVPixelBufferRef latest = NULL;
        SCStream *latestStream = nil;
        @synchronized (self) {
            latest = self.pendingBuffer;
            latestStream = self.pendingStream;
            self.pendingBuffer = NULL;
            self.pendingStream = nil;
            self.framePending = NO;
        }
        if (latest) {
            // A stream can finish after a replacement has started.
            if (self.enabled && self.stream == latestStream && !CGRectIsNull(self.crop)) {
                IOSurfaceRef surface = CVPixelBufferGetIOSurface(latest);
                if (surface) {
                    [CATransaction begin]; [CATransaction setDisableActions:YES];
                    CGRect frame, contents;
                    CGSize size = CGSizeMake(CVPixelBufferGetWidth(latest), CVPixelBufferGetHeight(latest));
                    if (RosetteMirrorPlacement(size, self.crop, self.libraryView.bounds, &frame, &contents)) {
                        self.picture.frame = frame;
                        self.picture.contentsRect = contents;
                        self.picture.contents = (__bridge id)surface;
                        self.picture.hidden = NO;
                    }
                    [CATransaction commit];
                }
            }
            CVPixelBufferRelease(latest);
        }
    });
}
@end
