#import <Foundation/Foundation.h>

@interface EnergyPolicy : NSObject
@property (readonly, copy) NSString *powerSource;
@property (readonly, copy) NSString *reason;
@property (readonly) NSInteger batteryPercent;
@property (readonly) uint16_t automaticRate;
@property (copy) void (^rateChanged)(void);
- (void)refresh;
- (void)stop;
@end
