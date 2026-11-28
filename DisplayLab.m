#import "DisplayLab.h"
#import <QuartzCore/QuartzCore.h>

@interface LabWindow : NSWindow
@end

@implementation LabWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (void)cancelOperation:(id)sender { [self close]; }
@end

@interface PatternView : NSView
@property (copy) NSString *details;
@property (strong) CADisplayLink *motion;
@property CFTimeInterval phaseStart;
@property CGFloat motionPhase;
- (void)stopMotion;
@end

@implementation PatternView

- (BOOL)acceptsFirstResponder { return YES; }

- (void)keyDown:(NSEvent *)event {
    if (event.keyCode == 53) {
        [self.window close];
        return;
    }
    if ([event.charactersIgnoringModifiers.lowercaseString isEqualToString:@"m"]) {
        if (self.motion) {
            [self stopMotion];
        } else {
            self.phaseStart = CACurrentMediaTime();
            self.motion = [self displayLinkWithTarget:self selector:@selector(move:)];
            [self.motion addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        }
        return;
    }
    [super keyDown:event];
}

- (void)move:(CADisplayLink *)link {
    self.motionPhase = fmod((link.timestamp - self.phaseStart) * 0.6, 1.0);
    [self setNeedsDisplayInRect:[self motionTrack]];
}

- (void)stopMotion {
    [self.motion invalidate];
    self.motion = nil;
    self.motionPhase = 0;
    [self setNeedsDisplayInRect:[self motionTrack]];
}

- (NSRect)motionTrack {
    return NSMakeRect(32, 42, MAX(1, NSWidth(self.bounds) - 64), 48);
}

- (void)fill:(NSRect)rect color:(NSColor *)color {
    [color setFill];
    NSRectFill(rect);
}

- (void)drawRect:(NSRect)dirtyRect {
    NSRect track = [self motionTrack];
    if (NSContainsRect(track, dirtyRect)) {
        [self drawMotionTrack:track];
        return;
    }
    NSRect frame = self.bounds;
    [self fill:dirtyRect color:NSColor.blackColor];
    CGFloat width = NSWidth(frame);
    CGFloat height = NSHeight(frame);
    CGFloat pixel = 1.0 / self.window.backingScaleFactor;
    [self fill:NSMakeRect(0, 0, width, 2) color:NSColor.cyanColor];
    [self fill:NSMakeRect(0, height - 2, width, 2) color:NSColor.cyanColor];
    [self fill:NSMakeRect(0, 0, 2, height) color:NSColor.cyanColor];
    [self fill:NSMakeRect(width - 2, 0, 2, height) color:NSColor.cyanColor];

    NSDictionary *title = @{NSFontAttributeName:[NSFont boldSystemFontOfSize:22],
                            NSForegroundColorAttributeName:NSColor.whiteColor};
    NSDictionary *labels = @{NSFontAttributeName:[NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular],
                              NSForegroundColorAttributeName:NSColor.whiteColor};
    [@"Phòng thử độ nét" drawAtPoint:NSMakePoint(32, height - 60) withAttributes:title];
    [self.details drawAtPoint:NSMakePoint(32, height - 90) withAttributes:labels];
    [@"Esc: thoát   ·   ⌃⌥⌘H: so sánh 1x / 2x   ·   M: bật hoặc tắt mẫu chuyển động"
        drawAtPoint:NSMakePoint(32, height - 115) withAttributes:labels];
    [@"Viền cyan phải hiện đủ 4 cạnh. Xem thêm mục Information trên OSD để kiểm tra tín hiệu thực."
        drawAtPoint:NSMakePoint(32, height - 138) withAttributes:labels];

    [@"Một pixel render" drawAtPoint:NSMakePoint(32, height - 183) withAttributes:labels];
    [@"Một điểm giao diện" drawAtPoint:NSMakePoint(32, height - 263) withAttributes:labels];
    for (unsigned int row = 0; row < 2; row++) {
        CGFloat step = row ? 1 : pixel;
        CGFloat y = height - 243 - 80 * row;
        if (y < 110) break;
        CGFloat patternWidth = MIN(width - 64, 512);
        for (CGFloat x = 0; x < patternWidth; x += step * 2)
            [self fill:NSMakeRect(32 + x, y, step, 48) color:NSColor.whiteColor];
    }
    CGFloat textX = width >= 900 ? 580 : 32;
    CGFloat textY = width >= 900 ? height - 185 : height - 350;
    for (NSNumber *size in @[@9, @11, @13, @16, @20]) {
        if (textY < 100) break;
        NSString *line = [NSString stringWithFormat:@"%@ pt · Chữ Việt AaBb 0123 @#$", size];
        [line drawAtPoint:NSMakePoint(textX, textY) withAttributes:@{
            NSFontAttributeName:[NSFont systemFontOfSize:size.doubleValue],
            NSForegroundColorAttributeName:NSColor.whiteColor}];
        textY -= 30;
    }
    [self drawMotionTrack:track];
}

- (void)drawMotionTrack:(NSRect)track {
    [self fill:track color:[NSColor colorWithWhite:0.17 alpha:1]];
    CGFloat x = NSMinX(track) + self.motionPhase * MAX(0, NSWidth(track) - 16);
    [self fill:NSMakeRect(x, NSMinY(track), 16, NSHeight(track)) color:NSColor.whiteColor];
}
@end

@implementation DisplayLab

- (void)showOnScreen:(NSScreen *)screen details:(NSString *)details {
    if (!screen) return;
    if (!self.window) {
        LabWindow *window = [[LabWindow alloc] initWithContentRect:screen.frame
                                                        styleMask:NSWindowStyleMaskBorderless
                                                          backing:NSBackingStoreBuffered defer:NO];
        window.releasedWhenClosed = NO;
        window.title = @"Phòng thử độ nét";
        window.level = NSMainMenuWindowLevel + 1;
        window.collectionBehavior = NSWindowCollectionBehaviorMoveToActiveSpace;
        window.contentView = [[PatternView alloc] initWithFrame:NSMakeRect(0, 0, NSWidth(screen.frame), NSHeight(screen.frame))];
        self.window = window;
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(windowStopped:)
                                                   name:NSWindowDidResignKeyNotification object:window];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(windowStopped:)
                                                   name:NSWindowWillCloseNotification object:window];
    }
    [self updateScreen:screen details:details];
    [NSApp activate];
    [self.window makeKeyAndOrderFront:nil];
    [self.window makeFirstResponder:self.window.contentView];
}

- (void)updateScreen:(NSScreen *)screen details:(NSString *)details {
    if (!screen || !self.window) return;
    PatternView *view = (PatternView *)self.window.contentView;
    BOOL moved = !NSEqualRects(self.window.frame, screen.frame);
    if (moved) {
        [view stopMotion];
        [self.window setFrame:screen.frame display:YES];
    }
    if (!moved && [view.details isEqualToString:details]) return;
    view.details = details;
    [view setAccessibilityLabel:details];
    view.needsDisplay = YES;
}

- (void)windowStopped:(NSNotification *)notification {
    [(PatternView *)self.window.contentView stopMotion];
    if (![notification.name isEqualToString:NSWindowWillCloseNotification]) return;
    NSWindow *window = notification.object;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.window != window || window.isVisible) return;
        [NSNotificationCenter.defaultCenter removeObserver:self name:nil object:window];
        self.window = nil;
    });
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}
@end
