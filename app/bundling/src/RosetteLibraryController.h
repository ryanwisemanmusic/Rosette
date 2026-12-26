#import <Cocoa/Cocoa.h>

@interface RosetteLibraryController : NSWindowController
@property(nonatomic, copy) void (^outputHandler)(NSString *);
- (void)addISOAtPath:(NSString *)path;
- (void)chooseISOs:(id)sender;
- (void)showSettings:(id)sender;
@end
