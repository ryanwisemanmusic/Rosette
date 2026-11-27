#import <AppKit/AppKit.h>

#include "host_status_window.h"

@interface RosetteHostStatusWindowDelegate : NSObject <NSApplicationDelegate>
@end

@implementation RosetteHostStatusWindowDelegate
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
  (void)sender;
  return YES;
}
@end

static NSString *RosetteHostString(const char *value, NSString *fallback) {
  if (!value) return fallback;
  NSString *result = [NSString stringWithUTF8String:value];
  return result ?: fallback;
}

static NSTextField *RosetteHostLabel(NSString *text, NSFont *font,
                                     NSColor *color) {
  NSTextField *label = [NSTextField labelWithString:text];
  label.font = font;
  label.textColor = color;
  label.lineBreakMode = NSLineBreakByWordWrapping;
  label.maximumNumberOfLines = 0;
  label.translatesAutoresizingMaskIntoConstraints = NO;
  return label;
}

extern "C" int rosette_host_status_window_run(const char *title,
                                               const char *summary,
                                               const char *details) {
  @autoreleasepool {
    NSApplication *application = [NSApplication sharedApplication];
    if (!application) return 0;

    [application setActivationPolicy:NSApplicationActivationPolicyRegular];
    [application finishLaunching];

    NSRect contentRect = NSMakeRect(0.0, 0.0, 900.0, 620.0);
    NSWindowStyleMask style = NSWindowStyleMaskTitled |
                              NSWindowStyleMaskClosable |
                              NSWindowStyleMaskMiniaturizable |
                              NSWindowStyleMaskResizable;
    NSWindow *window = [[NSWindow alloc] initWithContentRect:contentRect
                                                   styleMask:style
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
    if (!window) return 0;
    window.title = RosetteHostString(title, @"Rosette — Package status");
    window.releasedWhenClosed = NO;
    window.minSize = NSMakeSize(640.0, 420.0);
    window.contentView.wantsLayer = YES;
    window.contentView.layer.backgroundColor = NSColor.windowBackgroundColor.CGColor;

    NSView *content = window.contentView;
    NSTextField *heading = RosetteHostLabel(
        RosetteHostString(title, @"Package status"),
        [NSFont systemFontOfSize:27.0 weight:NSFontWeightSemibold],
        NSColor.labelColor);
    NSTextField *subheading = RosetteHostLabel(
        RosetteHostString(summary, @"Package inspection completed."),
        [NSFont systemFontOfSize:16.0 weight:NSFontWeightMedium],
        NSColor.secondaryLabelColor);

    NSTextView *body = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 820, 440)];
    body.string = RosetteHostString(details, @"");
    body.editable = NO;
    body.selectable = YES;
    body.richText = NO;
    body.drawsBackground = NO;
    body.textContainerInset = NSMakeSize(8.0, 10.0);
    body.font = [NSFont monospacedSystemFontOfSize:13.0
                                            weight:NSFontWeightRegular];
    body.textColor = NSColor.labelColor;
    body.textContainer.widthTracksTextView = YES;
    body.minSize = NSMakeSize(0.0, 0.0);
    body.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
    body.verticallyResizable = YES;
    body.horizontallyResizable = NO;
    body.autoresizingMask = NSViewWidthSizable;

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.hasVerticalScroller = YES;
    scroll.hasHorizontalScroller = NO;
    scroll.borderType = NSBezelBorder;
    scroll.documentView = body;

    [content addSubview:heading];
    [content addSubview:subheading];
    [content addSubview:scroll];
    [NSLayoutConstraint activateConstraints:@[
      [heading.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:32.0],
      [heading.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-32.0],
      [heading.topAnchor constraintEqualToAnchor:content.topAnchor constant:28.0],
      [subheading.leadingAnchor constraintEqualToAnchor:heading.leadingAnchor],
      [subheading.trailingAnchor constraintEqualToAnchor:heading.trailingAnchor],
      [subheading.topAnchor constraintEqualToAnchor:heading.bottomAnchor constant:12.0],
      [scroll.leadingAnchor constraintEqualToAnchor:heading.leadingAnchor],
      [scroll.trailingAnchor constraintEqualToAnchor:heading.trailingAnchor],
      [scroll.topAnchor constraintEqualToAnchor:subheading.bottomAnchor constant:20.0],
      [scroll.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-28.0],
    ]];

    RosetteHostStatusWindowDelegate *delegate =
        [[RosetteHostStatusWindowDelegate alloc] init];
    id<NSApplicationDelegate> previousDelegate = application.delegate;
    application.delegate = delegate;
    [window center];
    [window makeKeyAndOrderFront:nil];
    [application activateIgnoringOtherApps:YES];
    [application run];
    [window orderOut:nil];
    application.delegate = previousDelegate;
    return 1;
  }
}
