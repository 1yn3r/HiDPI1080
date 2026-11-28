#import "EnergyPolicy.h"
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>

@interface EnergyPolicy ()
@property (readwrite, copy) NSString *powerSource;
@property (readwrite, copy) NSString *reason;
@property (readwrite) NSInteger batteryPercent;
@property (strong) NSTimer *cooldown;
@property BOOL lowBattery;
@end

static NSInteger batteryPercent(CFTypeRef snapshot) {
    if (!snapshot) return -1;
    NSArray *sources = CFBridgingRelease(IOPSCopyPowerSourcesList(snapshot));
    for (id source in sources) {
        NSDictionary *description = (__bridge NSDictionary *)IOPSGetPowerSourceDescription(snapshot, (__bridge CFTypeRef)source);
        if (![description[@kIOPSTypeKey] isEqual:@kIOPSInternalBatteryType]) continue;
        NSNumber *current = description[@kIOPSCurrentCapacityKey];
        NSInteger max = [description[@kIOPSMaxCapacityKey] integerValue];
        if (current && max > 0) return MIN(100, MAX(0, lround(100.0 * current.doubleValue / max)));
    }
    return -1;
}

@implementation EnergyPolicy

- (uint16_t)automaticRate {
    return [self.powerSource isEqualToString:@kIOPMACPowerKey] && !self.reason ? 100 : 60;
}

- (void)refresh {
    [self readEnvironmentAllowingCooldown:YES];
}

- (void)readEnvironmentAllowingCooldown:(BOOL)allowCooldown {
    CFTypeRef snapshot = IOPSCopyPowerSourcesInfo();
    NSString *source = snapshot ? [(__bridge NSString *)IOPSGetProvidingPowerSourceType(snapshot) copy] : nil;
    NSInteger percent = batteryPercent(snapshot);
    if (snapshot) CFRelease(snapshot);
    NSProcessInfo *process = NSProcessInfo.processInfo;
    [self applySource:source battery:percent thermal:process.thermalState
             lowPower:process.lowPowerModeEnabled allowCooldown:allowCooldown];
}

- (void)applySource:(NSString *)source battery:(NSInteger)percent thermal:(NSProcessInfoThermalState)thermal
           lowPower:(BOOL)lowPower allowCooldown:(BOOL)allowCooldown {
    uint16_t previousRate = self.automaticRate;
    BOOL wasConstrained = self.reason != nil;
    self.powerSource = source;
    self.batteryPercent = percent;

    if (self.batteryPercent >= 0)
        self.lowBattery = self.batteryPercent < (self.lowBattery ? 25 : 21);
    else self.lowBattery = NO;

    NSString *constraint = nil;
    if (thermal >= NSProcessInfoThermalStateSerious) constraint = @"macOS báo nhiệt cao";
    else if (lowPower) constraint = @"Chế độ nguồn điện thấp đang bật";
    else if (self.lowBattery)
        constraint = [NSString stringWithFormat:@"Pin yếu (%ld%%)", (long)self.batteryPercent];

    if (constraint || ![self.powerSource isEqualToString:@kIOPMACPowerKey]) {
        [self stop];
        self.reason = constraint;
    } else if (wasConstrained && allowCooldown) {
        self.reason = @"Chờ ổn định trước khi về 100 Hz";
        if (!self.cooldown) {
            self.cooldown = [NSTimer scheduledTimerWithTimeInterval:25 target:self
                                                          selector:@selector(endCooldown:) userInfo:nil repeats:NO];
            self.cooldown.tolerance = 1;
        }
    } else self.reason = nil;
    [self notifyIfRateChanged:previousRate];
}

- (void)endCooldown:(NSTimer *)timer {
    self.cooldown = nil;
    [self readEnvironmentAllowingCooldown:NO];
}

- (void)notifyIfRateChanged:(uint16_t)previousRate {
    if (self.rateChanged && self.automaticRate != previousRate) self.rateChanged();
}

- (void)stop {
    [self.cooldown invalidate];
    self.cooldown = nil;
}
@end
