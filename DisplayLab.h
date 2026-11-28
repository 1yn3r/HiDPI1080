#import <AppKit/AppKit.h>

@interface DisplayLab : NSWindowController
- (void)showOnScreen:(NSScreen *)screen details:(NSString *)details;
- (void)updateScreen:(NSScreen *)screen details:(NSString *)details;
@end
