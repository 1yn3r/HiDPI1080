#import <AppKit/AppKit.h>

@interface DDCPanel : NSWindowController
- (instancetype)initWithDisplay:(NSString *)identifier name:(NSString *)name;
- (void)refresh:(id)sender;
@end
