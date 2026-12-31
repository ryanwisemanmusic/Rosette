#import <Cocoa/Cocoa.h>
@class RosetteLibraryController;
@interface RosetteScreenMirroring : NSWindowController
@property(nonatomic, readonly, getter=isActive) BOOL active;
- (instancetype)initWithLibrary:(RosetteLibraryController *)library;
- (void)showSettings:(id)sender;
@end
