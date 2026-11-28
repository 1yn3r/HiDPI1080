#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/ps/IOPowerSources.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <dlfcn.h>
#import "DDCPanel.h"
#import "DisplayLab.h"
#import "EnergyPolicy.h"
#import "ProfileTransfer.h"
#import "SignedUpdate.h"

// CoreGraphics' virtual-display classes are not part of the public SDK.
// Resolve them by name so the rest of the app can still run without them.
@interface CGVirtualDisplayDescriptor : NSObject
@property (copy) NSString *name;
@property (strong) dispatch_queue_t queue;
@property CGSize sizeInMillimeters;
@property unsigned int maxPixelsWide;
@property unsigned int maxPixelsHigh;
@property unsigned int vendorID;
@property unsigned int productID;
@property unsigned int serialNum;
@property CGPoint redPrimary;
@property CGPoint greenPrimary;
@property CGPoint bluePrimary;
@property CGPoint whitePoint;
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width
                       height:(unsigned int)height
                  refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (copy) NSArray *modes;
@property unsigned int hiDPI;
@end

@interface CGVirtualDisplay : NSObject
@property (readonly) CGDirectDisplayID displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

static NSString *const profilesKey = @"DisplayProfiles";
static NSString *const selectedProfileKey = @"SelectedDisplay";
static NSString *const importedProfilesKey = @"ImportedDisplayProfiles";
static const NSInteger automaticRate = 1;

// WindowServer's mode description layout, documented by displayplacer.
typedef struct {
    uint32_t number, flags, width, height, depth;
    uint8_t reserved[170];
    uint16_t refreshRate;
    uint8_t reservedAfterRate[16];
    float scale;
} WindowServerMode;
_Static_assert(sizeof(WindowServerMode) == 0xd4, "Unexpected mode layout");

static int modeCount(CGDirectDisplayID display) {
    static void (*countModes)(CGDirectDisplayID, int *);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        countModes = dlsym(RTLD_DEFAULT, "CGSGetNumberOfDisplayModes");
    });
    int count = 0;
    if (countModes) countModes(display, &count);
    return count;
}

static WindowServerMode modeAt(CGDirectDisplayID display, int index) {
    static void (*describeMode)(CGDirectDisplayID, int, void *, int);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        describeMode = dlsym(RTLD_DEFAULT, "CGSGetDisplayModeDescriptionOfLength");
    });
    WindowServerMode mode = {0};
    if (describeMode && index >= 0) describeMode(display, index, &mode, sizeof(mode));
    return mode;
}

static WindowServerMode currentMode(CGDirectDisplayID display) {
    static void (*getCurrentMode)(CGDirectDisplayID, int *);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        getCurrentMode = dlsym(RTLD_DEFAULT, "CGSGetCurrentDisplayMode");
    });
    int index = -1;
    if (getCurrentMode) getCurrentMode(display, &index);
    return modeAt(display, index);
}

static BOOL modeMatches(WindowServerMode candidate, WindowServerMode requested) {
    return candidate.width == requested.width && candidate.height == requested.height &&
        candidate.scale == requested.scale &&
        (!requested.refreshRate || candidate.refreshRate == requested.refreshRate);
}

static WindowServerMode findMode(CGDirectDisplayID display, WindowServerMode requested) {
    int count = modeCount(display);
    for (int index = 0; index < count; index++) {
        WindowServerMode mode = modeAt(display, index);
        if (modeMatches(mode, requested)) return mode;
    }
    return (WindowServerMode){0};
}

static CGError setWindowServerMode(CGDirectDisplayID display, WindowServerMode mode) {
    static void (*setMode)(CGDisplayConfigRef, CGDirectDisplayID, int);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        setMode = dlsym(RTLD_DEFAULT, "CGSConfigureDisplayMode");
    });
    if (!setMode) return kCGErrorNotImplemented;
    CGDisplayConfigRef config;
    CGError error = CGBeginDisplayConfiguration(&config);
    if (error != kCGErrorSuccess) return error;
    setMode(config, display, mode.number);
    return CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
}

static NSString *displayIdentifier(CGDirectDisplayID display) {
    CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(display);
    if (!uuid) return nil;
    NSString *identifier = CFBridgingRelease(CFUUIDCreateString(NULL, uuid));
    CFRelease(uuid);
    return identifier;
}

static NSDictionary<NSString *, NSNumber *> *externalDisplays(void) {
    CGDirectDisplayID displays[32];
    uint32_t count = 0;
    NSMutableDictionary *connected = [NSMutableDictionary dictionary];
    if (CGGetOnlineDisplayList(32, displays, &count) != kCGErrorSuccess) return connected;
    for (uint32_t index = 0; index < count; index++) {
        CGDirectDisplayID display = displays[index];
        if (CGDisplayIsBuiltin(display) || CGDisplayUnitNumber(display) == UINT32_MAX ||
            CGDisplayVendorNumber(display) == 0x4c59) continue;
        NSString *identifier = displayIdentifier(display);
        if (identifier) connected[identifier] = @(display);
    }
    return connected;
}

static NSString *displayName(CGDirectDisplayID display) {
    for (NSScreen *screen in NSScreen.screens) {
        if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == display)
            return screen.localizedName;
    }
    return [NSString stringWithFormat:@"Màn hình %u", display];
}

static void printMode(const char *name, WindowServerMode mode) {
    printf("%s: %ux%u %.0fx (%ux%u) @ %u Hz\n", name, mode.width, mode.height,
           mode.scale, (unsigned int)(mode.width * mode.scale),
           (unsigned int)(mode.height * mode.scale), mode.refreshRate);
}

static NSArray *displayModes(CGDirectDisplayID display) {
    NSDictionary *options = @{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES};
    return CFBridgingRelease(CGDisplayCopyAllDisplayModes(display, (__bridge CFDictionaryRef)options));
}

static BOOL matchesRenderMode(CGDisplayModeRef mode, WindowServerMode size) {
    return CGDisplayModeGetWidth(mode) == size.width &&
        CGDisplayModeGetHeight(mode) == size.height &&
        CGDisplayModeGetPixelWidth(mode) == size.width * 2 &&
        CGDisplayModeGetPixelHeight(mode) == size.height * 2;
}

static CGError configure(CGDirectDisplayID display, CGDisplayModeRef mode,
                         BOOL changeMirror, CGDirectDisplayID source) {
    CGDisplayConfigRef config;
    CGError error = CGBeginDisplayConfiguration(&config);
    if (error != kCGErrorSuccess) return error;
    if (mode) error = CGConfigureDisplayWithDisplayMode(config, display, mode, NULL);
    if (error == kCGErrorSuccess && changeMirror)
        error = CGConfigureDisplayMirrorOfDisplay(config, display, source);
    if (error != kCGErrorSuccess) {
        CGCancelDisplayConfiguration(config);
        return error;
    }
    return CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
}

static CGVirtualDisplay *createVirtualDisplay(CGDirectDisplayID monitor, WindowServerMode mode,
                                              NSString *identifier, uint16_t sourceRate) {
    Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    Class displayClass = NSClassFromString(@"CGVirtualDisplay");
    if (!descriptorClass || !settingsClass || !modeClass || !displayClass) return nil;

    CGVirtualDisplayDescriptor *descriptor = [[descriptorClass alloc] init];
    descriptor.name = @"HiDPI 1080";
    descriptor.queue = dispatch_get_main_queue();
    CGSize size = CGDisplayScreenSize(monitor);
    descriptor.sizeInMillimeters = size.width > 0 && size.height > 0 ? size : CGSizeMake(531, 299);
    descriptor.maxPixelsWide = mode.width * 2;
    descriptor.maxPixelsHigh = mode.height * 2;
    descriptor.vendorID = 0x4c59;
    descriptor.productID = 0x1080;
    uint32_t serial = 2166136261u;
    for (const unsigned char *byte = (const unsigned char *)identifier.UTF8String; *byte; byte++)
        serial = (serial ^ *byte) * 16777619u;
    descriptor.serialNum = (serial ^ (mode.width << 16) ^ mode.height) | 1u;
    descriptor.redPrimary = CGPointMake(0.640, 0.330);
    descriptor.greenPrimary = CGPointMake(0.300, 0.600);
    descriptor.bluePrimary = CGPointMake(0.150, 0.060);
    descriptor.whitePoint = CGPointMake(0.3127, 0.3290);

    CGVirtualDisplay *display = [[displayClass alloc] initWithDescriptor:descriptor];
    CGVirtualDisplaySettings *settings = [[settingsClass alloc] init];
    settings.hiDPI = 1;
    settings.modes = @[
        [[modeClass alloc] initWithWidth:mode.width * 2 height:mode.height * 2 refreshRate:sourceRate],
        [[modeClass alloc] initWithWidth:mode.width height:mode.height refreshRate:sourceRate]
    ];
    return [display applySettings:settings] ? display : nil;
}

static NSDictionary *modeSettings(WindowServerMode mode) {
    return @{@"Width": @(mode.width), @"Height": @(mode.height), @"Hz": @(mode.refreshRate)};
}

static WindowServerMode profileMode(NSDictionary *profile) {
    return (WindowServerMode){.width = [profile[@"Width"] unsignedIntValue],
                              .height = [profile[@"Height"] unsignedIntValue],
                              .refreshRate = [profile[@"Hz"] unsignedShortValue], .scale = 1};
}

static BOOL supportedSize(WindowServerMode mode) {
    return mode.scale == 1 && mode.width >= 640 && mode.height >= 480 &&
        mode.width <= 3840 && mode.height <= 2160 && mode.refreshRate > 0;
}

static NSString *modeTitle(WindowServerMode mode) {
    return [NSString stringWithFormat:@"%u × %u @ %u Hz", mode.width, mode.height, mode.refreshRate];
}

@interface DisplayApp : NSObject <NSApplicationDelegate, NSMenuDelegate>
@property (strong) NSStatusItem *statusItem;
@property (strong) NSMutableDictionary<NSString *, NSDictionary *> *profiles;
@property (copy) NSString *selected;
@property (strong) CGVirtualDisplay *virtualDisplay;
@property (strong) NSTimer *recoveryTimer;
@property (strong) NSTimer *previewTimer;
@property (strong) NSPanel *previewPanel;
@property (copy) NSDictionary *previewProfile;
@property (copy) NSString *previewPreviousFallback;
@property WindowServerMode restoreMode;
@property (strong) NSArray<NSDictionary *> *availableModes;
@property CGDirectDisplayID cachedModesDisplay;
@property (copy) NSString *failure;
@property (copy) NSString *rateFallback;
@property (strong) EnergyPolicy *energy;
@property (strong) DisplayLab *lab;
@property (strong) DDCPanel *ddc;
@property (copy) NSString *ddcDisplay;
@property (copy) NSDictionary *importedProfiles;
@property CFRunLoopSourceRef powerNotifications;
@property WindowServerMode originalMode;
@property WindowServerMode requested;
@property uint16_t sourceRate;
@property CGDirectDisplayID monitor;
@property NSUInteger activation;
@property BOOL starting;
@property BOOL sleeping;
@property BOOL terminating;
@property BOOL reportFailure;
@property BOOL watchingDisplays;
@property BOOL iconShowsHiDPI;
@property EventHotKeyRef hotKey;
@property EventHotKeyRef rescueHotKey;
@property EventHandlerRef keyHandler;
- (void)toggle:(id)sender;
- (void)rescue:(id)sender;
- (void)displayChanged:(CGDirectDisplayID)display flags:(CGDisplayChangeSummaryFlags)flags;
- (void)powerChanged;
@end

static void handlePowerChange(void *context) {
    [(__bridge DisplayApp *)context powerChanged];
}

static OSStatus handleHotKey(EventHandlerCallRef next, EventRef event, void *context) {
    (void)next;
    EventHotKeyID key = {0};
    if (GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL,
                          sizeof(key), NULL, &key) != noErr || key.signature != 'HDPI')
        return eventNotHandledErr;
    DisplayApp *app = (__bridge DisplayApp *)context;
    if (key.id == 1) [app toggle:nil];
    else if (key.id == 2) [app rescue:nil];
    else return eventNotHandledErr;
    return noErr;
}

static void handleDisplayChange(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *context) {
    if (flags & kCGDisplayBeginConfigurationFlag) return;
    CGDisplayChangeSummaryFlags topology = kCGDisplayAddFlag | kCGDisplayRemoveFlag |
        kCGDisplayEnabledFlag | kCGDisplayDisabledFlag;
    CGDisplayChangeSummaryFlags mode = kCGDisplayMirrorFlag | kCGDisplayUnMirrorFlag | kCGDisplaySetModeFlag;
    if (flags & (topology | mode)) {
        DisplayApp *app = (__bridge DisplayApp *)context;
        dispatch_async(dispatch_get_main_queue(), ^{
            if ((flags & topology) || display == app.monitor || display == app.virtualDisplay.displayID)
                [app displayChanged:display flags:flags];
        });
    }
}

@implementation DisplayApp

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    self.profiles = [[defaults dictionaryForKey:profilesKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    self.importedProfiles = [defaults dictionaryForKey:importedProfilesKey] ?: @{};
    BOOL needsSetup = self.profiles.count == 0 && ![defaults boolForKey:@"WelcomeShown"];
    self.selected = [defaults stringForKey:selectedProfileKey];
    self.statusItem = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    self.statusItem.button.imagePosition = NSImageOnly;
    self.statusItem.menu = [[NSMenu alloc] init];
    self.statusItem.menu.delegate = self;
    self.statusItem.menu.autoenablesItems = NO;

    EventTypeSpec eventType = {kEventClassKeyboard, kEventHotKeyPressed};
    EventHandlerRef handler = NULL;
    if (InstallEventHandler(GetApplicationEventTarget(), handleHotKey, 1, &eventType,
                            (__bridge void *)self, &handler) == noErr) {
        self.keyHandler = handler;
        EventHotKeyID key = {'HDPI', 1};
        EventHotKeyRef hotKey = NULL;
        if (RegisterEventHotKey(kVK_ANSI_H, controlKey | optionKey | cmdKey,
                                key, GetApplicationEventTarget(), 0, &hotKey) == noErr)
            self.hotKey = hotKey;
        key.id = 2;
        if (RegisterEventHotKey(kVK_ANSI_R, controlKey | optionKey | cmdKey,
                                key, GetApplicationEventTarget(), 0, &hotKey) == noErr)
            self.rescueHotKey = hotKey;
    }
    NSNotificationCenter *workspace = NSWorkspace.sharedWorkspace.notificationCenter;
    [workspace addObserver:self selector:@selector(willSleep:) name:NSWorkspaceWillSleepNotification object:nil];
    [workspace addObserver:self selector:@selector(didWake:) name:NSWorkspaceDidWakeNotification object:nil];
    [workspace addObserver:self selector:@selector(didWake:) name:NSWorkspaceScreensDidWakeNotification object:nil];
    self.watchingDisplays = CGDisplayRegisterReconfigurationCallback(handleDisplayChange, (__bridge void *)self)
        == kCGErrorSuccess;
    self.energy = [[EnergyPolicy alloc] init];
    [self.energy refresh];
    __weak DisplayApp *weakSelf = self;
    self.energy.rateChanged = ^{ [weakSelf energyRateChanged]; };
    NSNotificationCenter *notifications = NSNotificationCenter.defaultCenter;
    [notifications addObserver:self selector:@selector(energyEnvironmentChanged:)
                           name:NSProcessInfoThermalStateDidChangeNotification object:nil];
    [notifications addObserver:self selector:@selector(energyEnvironmentChanged:)
                           name:NSProcessInfoPowerStateDidChangeNotification object:nil];
    self.powerNotifications = IOPSNotificationCreateRunLoopSource(handlePowerChange, (__bridge void *)self);
    if (self.powerNotifications)
        CFRunLoopAddSource(CFRunLoopGetMain(), self.powerNotifications, kCFRunLoopCommonModes);
    [self selectDefaultDisplay];
    if ([NSProcessInfo.processInfo.arguments containsObject:@"--enable"] && self.selected)
        [self setWantsHiDPI:YES];
    [self updateIcon];
    [self scheduleRecovery];
    if (needsSetup) dispatch_async(dispatch_get_main_queue(), ^{ [self showSetup:nil]; });
}

- (NSDictionary *)profile {
    return self.previewProfile ?: (self.selected ? self.profiles[self.selected] : nil);
}

- (BOOL)wantsHiDPI {
    return [[self profile][@"Enabled"] boolValue];
}

- (NSInteger)sourceRatePolicy {
    NSInteger policy = [[self profile][@"SourceRate"] integerValue];
    return policy == automaticRate || policy == 100 ? policy : 60;
}

- (uint16_t)requestedSourceRate {
    NSInteger policy = [self sourceRatePolicy];
    if (policy == automaticRate) return self.energy.automaticRate;
    return (uint16_t)policy;
}

- (uint16_t)effectiveSourceRate {
    return self.rateFallback ? 60 : [self requestedSourceRate];
}

- (CGDirectDisplayID)selectedMonitor {
    return self.selected ? [externalDisplays()[self.selected] unsignedIntValue] : 0;
}

- (void)saveProfile:(NSDictionary *)profile {
    if (!self.selected) return;
    self.profiles[self.selected] = profile;
    [NSUserDefaults.standardUserDefaults setObject:self.profiles forKey:profilesKey];
}

- (void)setWantsHiDPI:(BOOL)enabled {
    NSMutableDictionary *profile = [[self profile] mutableCopy];
    profile[@"Enabled"] = @(enabled);
    [self saveProfile:profile];
}

- (void)selectDefaultDisplay {
    if (self.selected) return;
    NSDictionary *connected = externalDisplays();
    if (connected.count == 1) [self selectDisplay:connected.allKeys.firstObject];
}

- (void)selectDisplay:(NSString *)identifier {
    self.selected = identifier;
    [NSUserDefaults.standardUserDefaults setObject:identifier forKey:selectedProfileKey];
    self.availableModes = nil;
    if ([self profile]) return;
    CGDirectDisplayID display = [self selectedMonitor];
    WindowServerMode mode = currentMode(display);
    NSMutableDictionary *profile = [@{@"Name": displayName(display), @"Enabled": @NO} mutableCopy];
    if (supportedSize(mode)) [profile addEntriesFromDictionary:modeSettings(mode)];
    [self saveProfile:profile];
}

- (void)chooseDisplay:(NSMenuItem *)sender {
    if (self.starting || self.previewProfile || [self.selected isEqual:sender.representedObject]) return;
    [self stopMirror];
    self.failure = nil;
    self.rateFallback = nil;
    self.restoreMode = (WindowServerMode){0};
    [self.ddc close];
    self.ddc = nil;
    self.ddcDisplay = nil;
    [self selectDisplay:sender.representedObject];
    if (![self wantsHiDPI]) [self applyProfileAt1x];
    [self recover:nil];
}

- (NSArray<NSDictionary *> *)modesForDisplay:(CGDirectDisplayID)display {
    if (!display) return @[];
    if (self.cachedModesDisplay == display && self.availableModes) return self.availableModes;
    if (self.virtualDisplay) return @[];
    if (CGDisplayIsInMirrorSet(display)) return @[];
    NSMutableOrderedSet *unique = [NSMutableOrderedSet orderedSet];
    int count = modeCount(display);
    for (int i = 0; i < count; i++) {
        WindowServerMode mode = modeAt(display, i);
        if (supportedSize(mode)) [unique addObject:modeSettings(mode)];
    }
    self.availableModes = [unique.array sortedArrayUsingDescriptors:@[
        [NSSortDescriptor sortDescriptorWithKey:@"Width" ascending:NO],
        [NSSortDescriptor sortDescriptorWithKey:@"Height" ascending:NO],
        [NSSortDescriptor sortDescriptorWithKey:@"Hz" ascending:NO]
    ]];
    self.cachedModesDisplay = display;
    return self.availableModes;
}

- (NSMenuItem *)addItem:(NSString *)title action:(SEL)action toMenu:(NSMenu *)menu {
    NSMenuItem *item = [menu addItemWithTitle:title action:action keyEquivalent:@""];
    item.target = self;
    item.enabled = action != NULL;
    return item;
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    [menu removeAllItems];
    NSDictionary *profile = [self profile];
    NSDictionary *connected = externalDisplays();
    CGDirectDisplayID monitor = self.selected ? [connected[self.selected] unsignedIntValue] : 0;
    WindowServerMode mode = profileMode(profile);
    NSString *name = profile[@"Name"] ?: @"Chưa chọn màn hình ngoài";
    BOOL canChange = !self.starting && !self.previewProfile;
    NSString *state = self.starting ? @"Đang chuyển chế độ…" :
        self.virtualDisplay ? @"Đang bật 2x" : [self wantsHiDPI] && !monitor ? @"Đang chờ màn hình" : @"Đang tắt 2x";
    [self addItem:[NSString stringWithFormat:@"%@ — %@", name, state] action:NULL toMenu:menu];
    if (mode.width) [self addItem:modeTitle(mode) action:NULL toMenu:menu];
    if (self.failure) [self addItem:self.failure action:NULL toMenu:menu];
    [menu addItem:NSMenuItem.separatorItem];

    BOOL requested = [self wantsHiDPI];
    NSString *action = requested && !self.failure ? @"Chuyển về 1x" : @"Bật HiDPI 2x";
    if (self.hotKey) action = [action stringByAppendingString:@" (⌃⌥⌘H)"];
    NSMenuItem *toggle = [self addItem:action action:@selector(toggle:) toMenu:menu];
    toggle.enabled = canChange && (requested || (monitor && mode.width));
    if (!self.hotKey) {
        [self addItem:@"Phím tắt ⌃⌥⌘H không khả dụng" action:NULL toMenu:menu];
    }
    if (requested && self.failure && canChange)
        [self addItem:@"Tắt tự khôi phục 2x" action:@selector(disable:) toMenu:menu];
    if (self.previewProfile) {
        if (self.previewPanel) [self addItem:@"Giữ thay đổi" action:@selector(keepPreview:) toMenu:menu];
        [self addItem:@"Hoàn tác bản xem trước" action:@selector(cancelPreview:) toMenu:menu];
    }
    NSMenu *sourceRates = [[NSMenu alloc] init];
    NSMenuItem *automatic = [self addItem:@"Tự động — theo nguồn điện và nhiệt"
                                   action:@selector(chooseSourceRate:) toMenu:sourceRates];
    automatic.tag = automaticRate;
    NSMenuItem *reduced = [self addItem:@"Giảm tải — 60 Hz" action:@selector(chooseSourceRate:) toMenu:sourceRates];
    reduced.tag = 60;
    NSMenuItem *smooth = [self addItem:@"Mượt hơn — 100 Hz" action:@selector(chooseSourceRate:) toMenu:sourceRates];
    smooth.tag = 100;
    for (NSMenuItem *rateItem in sourceRates.itemArray)
        rateItem.state = [self sourceRatePolicy] == rateItem.tag ? NSControlStateValueOn : NSControlStateValueOff;
    NSString *sourceTitle = self.virtualDisplay && !self.starting
        ? [NSString stringWithFormat:@"Tần số nguồn HiDPI: %u Hz", self.sourceRate] : @"Tần số nguồn HiDPI";
    NSMenuItem *sourceItem = [self addItem:sourceTitle action:NULL toMenu:menu];
    sourceItem.submenu = sourceRates;
    sourceItem.enabled = profile && canChange;

    NSMenu *displays = [[NSMenu alloc] init];
    displays.autoenablesItems = NO;
    NSMutableSet *identifiers = [NSMutableSet setWithArray:self.profiles.allKeys];
    [identifiers addObjectsFromArray:connected.allKeys];
    for (NSString *identifier in [identifiers.allObjects sortedArrayUsingSelector:@selector(compare:)]) {
        CGDirectDisplayID display = [connected[identifier] unsignedIntValue];
        NSString *title = self.profiles[identifier][@"Name"] ?: displayName(display);
        if (!display) title = [title stringByAppendingString:@" (chưa kết nối)"];
        NSMenuItem *item = [self addItem:title action:@selector(chooseDisplay:) toMenu:displays];
        item.representedObject = identifier;
        item.state = [identifier isEqual:self.selected] ? NSControlStateValueOn : NSControlStateValueOff;
        item.enabled = canChange;
    }
    NSMenuItem *displaysItem = [self addItem:@"Hồ sơ màn hình" action:NULL toMenu:menu];
    displaysItem.submenu = displays;
    displaysItem.enabled = canChange && displays.numberOfItems > 0;

    NSMenu *modes = [[NSMenu alloc] init];
    modes.autoenablesItems = NO;
    for (NSDictionary *settings in [self modesForDisplay:monitor]) {
        WindowServerMode candidate = profileMode(settings);
        NSMenuItem *item = [self addItem:modeTitle(candidate) action:@selector(chooseMode:) toMenu:modes];
        item.representedObject = settings;
        item.state = modeMatches(candidate, mode) ? NSControlStateValueOn : NSControlStateValueOff;
        item.enabled = monitor && canChange;
    }
    NSMenuItem *modesItem = [self addItem:@"Độ phân giải và tần số quét" action:NULL toMenu:menu];
    modesItem.submenu = modes;
    modesItem.enabled = monitor && modes.numberOfItems > 0 && canChange;
    NSMenu *diagnostics = [[NSMenu alloc] init];
    diagnostics.autoenablesItems = NO;
    NSArray<NSString *> *details = [self diagnosticLines:monitor];
    for (NSString *line in details) [self addItem:line action:NULL toMenu:diagnostics];
    [diagnostics addItem:NSMenuItem.separatorItem];
    NSMenuItem *copy = [self addItem:@"Sao chép chẩn đoán" action:@selector(copyDiagnostics:) toMenu:diagnostics];
    copy.representedObject = [details componentsJoinedByString:@"\n"];
    NSMenuItem *diagnosticsItem = [self addItem:@"Chẩn đoán" action:NULL toMenu:menu];
    diagnosticsItem.submenu = diagnostics;
    diagnosticsItem.enabled = YES;
    [menu addItem:NSMenuItem.separatorItem];
    [self addItem:@"Phòng thử độ nét…" action:@selector(showLab:) toMenu:menu].enabled = monitor && canChange;
    [self addItem:@"Điều khiển màn (DDC/CI)…" action:@selector(showDDC:) toMenu:menu].enabled = monitor != 0;
    [self addTransferMenu:menu enabled:canChange monitor:monitor];
    [menu addItem:NSMenuItem.separatorItem];
    NSString *rescue = self.rescueHotKey ? @"Cứu hộ: về 1x (⌃⌥⌘R)" : @"Cứu hộ: về 1x";
    [self addItem:rescue action:@selector(rescue:) toMenu:menu].enabled = profile != nil;
    NSMenuItem *quit = [self addItem:@"Thoát HiDPI 1080" action:@selector(terminate:) toMenu:menu];
    quit.target = NSApp;
}

- (NSArray<NSString *> *)diagnosticLines:(CGDirectDisplayID)monitor {
    NSString *power = @"Không xác định";
    if ([self.energy.powerSource isEqualToString:@kIOPMACPowerKey]) power = @"Cắm sạc";
    else if ([self.energy.powerSource isEqualToString:@kIOPMBatteryPowerKey]) power = @"Pin";
    else if ([self.energy.powerSource isEqualToString:@kIOPMUPSPowerKey]) power = @"UPS";
    NSString *policy = [self sourceRatePolicy] == automaticRate ? @"Tự động" : @"Thủ công";
    NSMutableArray<NSString *> *details = [NSMutableArray arrayWithArray:@[
        [NSString stringWithFormat:@"Nguồn điện: %@", power],
        [NSString stringWithFormat:@"%@: yêu cầu %u Hz", policy, [self requestedSourceRate]]
    ]];
    if (self.energy.batteryPercent >= 0)
        [details addObject:[NSString stringWithFormat:@"Pin: %ld%%", (long)self.energy.batteryPercent]];
    if (!self.powerNotifications)
        [details addObject:@"Không theo dõi được thay đổi nguồn điện."];
    if ([self sourceRatePolicy] == automaticRate && self.energy.reason)
        [details addObject:[@"Giới hạn tự động: " stringByAppendingString:self.energy.reason]];
    WindowServerMode output = monitor ? currentMode(monitor) : (WindowServerMode){0};
    [details addObject:output.width ? [@"Màn ngoài: " stringByAppendingString:modeTitle(output)]
                                  : @"Màn ngoài: chưa đọc được mode"];
    CGDirectDisplayID source = self.virtualDisplay.displayID;
    if (source && monitor && CGDisplayMirrorsDisplay(monitor) == source) {
        WindowServerMode mode = currentMode(source);
        [details addObject:[NSString stringWithFormat:@"Nguồn HiDPI: %@ (%.0fx, %u × %u pixel)",
                            modeTitle(mode), mode.scale, (unsigned int)(mode.width * mode.scale),
                            (unsigned int)(mode.height * mode.scale)]];
    } else {
        [details addObject:self.starting ? @"HiDPI: đang chuyển chế độ" : @"HiDPI: chưa phản chiếu"];
    }
    if (self.rateFallback) [details addObject:[@"Về 60 Hz: " stringByAppendingString:self.rateFallback]];
    if (self.failure) [details addObject:[@"Lỗi: " stringByAppendingString:self.failure]];
    if (self.previewProfile) [details addObject:@"Đang xem trước; hồ sơ gốc vẫn được giữ."];
    return details;
}

- (void)copyDiagnostics:(NSMenuItem *)sender {
    NSPasteboard *pasteboard = NSPasteboard.generalPasteboard;
    [pasteboard clearContents];
    [pasteboard setString:sender.representedObject forType:NSPasteboardTypeString];
}

- (NSScreen *)labScreen:(CGDirectDisplayID)display {
    CGDirectDisplayID source = CGDisplayMirrorsDisplay(display) ?: display;
    for (NSScreen *screen in NSScreen.screens) {
        CGDirectDisplayID screenID = [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
        if (screenID == source || screenID == display) return screen;
    }
    return nil;
}

- (NSString *)labDetails:(CGDirectDisplayID)display {
    CGDirectDisplayID source = CGDisplayMirrorsDisplay(display) ?: display;
    WindowServerMode mode = currentMode(source);
    WindowServerMode output = currentMode(display);
    return [NSString stringWithFormat:@"Render %.0fx: %u × %u @ %u Hz  |  Đầu ra macOS: %@",
            mode.scale, (unsigned int)(mode.width * mode.scale),
            (unsigned int)(mode.height * mode.scale), mode.refreshRate, modeTitle(output)];
}

- (void)showLab:(id)sender {
    CGDirectDisplayID display = [self selectedMonitor];
    NSScreen *screen = display ? [self labScreen:display] : nil;
    if (!screen) {
        [self showMessage:@"Chưa mở được phòng thử" body:@"Không tìm thấy màn đang chọn trên desktop macOS."];
        return;
    }
    if (!self.lab) self.lab = [[DisplayLab alloc] initWithWindow:nil];
    [self.lab showOnScreen:screen details:[self labDetails:display]];
}

- (void)updateLab {
    if (!self.lab.window.isVisible) return;
    CGDirectDisplayID display = [self selectedMonitor];
    if (!display) {
        [self.lab close];
        return;
    }
    NSScreen *screen = [self labScreen:display];
    if (screen) [self.lab updateScreen:screen details:[self labDetails:display]];
}

- (void)showDDC:(id)sender {
    if (![self selectedMonitor]) return;
    if (![self.ddcDisplay isEqualToString:self.selected]) {
        [self.ddc close];
        NSString *name = [self profile][@"Name"] ?: @"Màn ngoài";
        self.ddc = [[DDCPanel alloc] initWithDisplay:self.selected name:name];
        self.ddcDisplay = self.selected;
    }
    [NSApp activate];
    [self.ddc showWindow:nil];
    [self.ddc refresh:nil];
}

- (void)addTransferMenu:(NSMenu *)menu enabled:(BOOL)enabled monitor:(CGDirectDisplayID)monitor {
    NSMenu *transfer = [[NSMenu alloc] init];
    transfer.autoenablesItems = NO;
    [self addItem:@"Thiết lập và hướng dẫn…" action:@selector(showSetup:) toMenu:transfer];
    [self addItem:@"Xuất hồ sơ…" action:@selector(exportProfiles:) toMenu:transfer].enabled =
        enabled && self.profiles.count > 0;
    [self addItem:@"Nhập hồ sơ…" action:@selector(importProfiles:) toMenu:transfer].enabled = enabled;
    [self addItem:@"Kiểm tra bản cập nhật đã ký…" action:@selector(checkUpdate:) toMenu:transfer].enabled = enabled;
    if (self.importedProfiles.count) [transfer addItem:NSMenuItem.separatorItem];
    for (NSString *identifier in [self.importedProfiles.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSDictionary *profile = self.importedProfiles[identifier];
        WindowServerMode mode = profileMode(profile);
        NSString *title = [NSString stringWithFormat:@"Thử hồ sơ %@ — %@", profile[@"Name"], modeTitle(mode)];
        NSMenuItem *item = [self addItem:title action:@selector(tryImportedProfile:) toMenu:transfer];
        item.representedObject = profile;
        item.enabled = enabled && monitor && supportedSize(mode);
    }
    NSMenuItem *item = [self addItem:@"Thiết lập và hồ sơ…" action:NULL toMenu:menu];
    item.submenu = transfer;
    item.enabled = YES;
}

- (void)showMessage:(NSString *)title body:(NSString *)body {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = title;
    alert.informativeText = body;
    [NSApp activate];
    [alert runModal];
}

- (void)showSetup:(id)sender {
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"WelcomeShown"];
    NSAlert *setup = [[NSAlert alloc] init];
    setup.messageText = @"Chào mừng đến HiDPI 1080";
    setup.informativeText = [self selectedMonitor]
        ? [NSString stringWithFormat:@"Đã tìm thấy %@. Mở biểu tượng màn hình trên thanh menu để chọn hồ sơ, bật 2x hoặc thử DDC/CI. Dùng ⌃⌥⌘R để về 1x khi cần.", [self profile][@"Name"]]
        : @"Kết nối màn ngoài, rồi chọn màn trong mục Hồ sơ màn hình trên thanh menu. Dùng ⌃⌥⌘R để về 1x khi cần.";
    [setup addButtonWithTitle:@"Xong"];
    [setup addButtonWithTitle:@"Đọc hướng dẫn"];
    [NSApp activate];
    if ([setup runModal] == NSAlertSecondButtonReturn) {
        NSURL *guide = [NSBundle.mainBundle URLForResource:@"README" withExtension:@"md"];
        if (guide) [NSWorkspace.sharedWorkspace openURL:guide];
    }
}

- (NSURL *)chooseProfileFile:(NSSavePanel *)panel {
    // A menu-bar-only app may not take keyboard focus for a system file picker.
    NSApplicationActivationPolicy previous = NSApp.activationPolicy;
    NSApp.activationPolicy = NSApplicationActivationPolicyRegular;
    [NSApp activate];
    NSModalResponse response = [panel runModal];
    NSApp.activationPolicy = previous;
    return response == NSModalResponseOK ? panel.URL : nil;
}

- (void)exportProfiles:(id)sender {
    if (self.previewProfile) return;
    NSSavePanel *panel = [NSSavePanel savePanel];
    panel.allowedContentTypes = @[UTTypeJSON];
    panel.nameFieldStringValue = @"HiDPI1080-hoso.json";
    NSURL *url = [self chooseProfileFile:panel];
    if (!url) return;
    NSError *error = nil;
    NSData *data = encodeProfiles(self.profiles, &error);
    if (!data || ![data writeToURL:url options:NSDataWritingAtomic error:&error])
        [self showMessage:@"Không xuất được hồ sơ" body:error.localizedDescription];
}

- (void)importProfiles:(id)sender {
    if (self.previewProfile) return;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.allowedContentTypes = @[UTTypeJSON];
    panel.allowsMultipleSelection = NO;
    NSURL *url = [self chooseProfileFile:panel];
    if (!url) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        NSFileHandle *file = [NSFileHandle fileHandleForReadingFromURL:url error:&error];
        NSData *data = [file readDataUpToLength:128 * 1024 + 1 error:&error];
        [file closeFile];
        NSDictionary *profiles = data ? decodeProfiles(data, &error) : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!profiles) {
                [self showMessage:@"Không nhập được hồ sơ" body:error.localizedDescription ?: @"Tệp không đọc được."];
                return;
            }
            self.importedProfiles = profiles;
            [NSUserDefaults.standardUserDefaults setObject:profiles forKey:importedProfilesKey];
            [self showMessage:@"Đã nhập hồ sơ"
                         body:@"Mở Thiết lập và hồ sơ, rồi chọn Thử hồ sơ để áp dụng cho màn đang chọn. Cấu hình hiện tại chưa đổi."];
        });
    });
}

- (void)tryImportedProfile:(NSMenuItem *)sender {
    if (self.starting || self.previewProfile) return;
    CGDirectDisplayID display = [self selectedMonitor];
    if (!display) return;
    NSDictionary *source = sender.representedObject;
    NSMutableDictionary *profile = [[self profile] mutableCopy];
    [profile addEntriesFromDictionary:modeSettings(profileMode(source))];
    profile[@"SourceRate"] = source[@"SourceRate"];
    if (![profile isEqualToDictionary:[self profile]]) [self beginPreview:profile onDisplay:display];
}

- (void)checkUpdate:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.allowedContentTypes = @[UTTypeApplicationBundle];
    panel.allowsMultipleSelection = NO;
    NSURL *url = [self chooseProfileFile:panel];
    if (!url) return;
    NSURL *installed = NSBundle.mainBundle.bundleURL;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *error = nil;
        NSString *version = verifiedUpdateVersion(installed, url, &error);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (version)
                [self showMessage:[@"Chữ ký hợp lệ — phiên bản " stringByAppendingString:version]
                             body:@"Bạn có thể thoát HiDPI 1080 rồi thay bản cũ bằng bản mới trong Applications."];
            else [self showMessage:@"Không xác nhận được bản cập nhật" body:error.localizedDescription];
        });
    });
}

- (void)chooseMode:(NSMenuItem *)sender {
    if (self.starting || self.previewProfile) return;
    CGDirectDisplayID display = [self selectedMonitor];
    if (!display) return;
    NSDictionary *settings = sender.representedObject;
    NSMutableDictionary *profile = [[self profile] mutableCopy];
    [profile addEntriesFromDictionary:settings];
    if ([profile isEqualToDictionary:[self profile]] && !self.failure) return;
    [self beginPreview:profile onDisplay:display];
}

- (BOOL)applyMode:(WindowServerMode)requested onDisplay:(CGDirectDisplayID)display {
    if (CGDisplayIsInMirrorSet(display)) return NO;
    if (modeMatches(currentMode(display), requested)) return YES;
    WindowServerMode mode = findMode(display, requested);
    return mode.width && setWindowServerMode(display, mode) == kCGErrorSuccess &&
        modeMatches(currentMode(display), requested);
}

- (void)beginPreview:(NSDictionary *)profile onDisplay:(CGDirectDisplayID)display {
    if (self.sleeping || self.terminating || CGDisplayIsAsleep(display)) return;
    if (CGDisplayIsInMirrorSet(display) && CGDisplayMirrorsDisplay(display) != self.virtualDisplay.displayID) {
        [self fail:@"Hãy tắt chế độ phản chiếu hiện tại trước." notify:YES];
        return;
    }
    WindowServerMode previous = self.virtualDisplay ? self.originalMode : currentMode(display);
    if (!previous.width) {
        [self fail:@"Không đọc được cấu hình hiện tại để hoàn tác." notify:YES];
        return;
    }
    self.restoreMode = previous;
    self.previewPreviousFallback = self.rateFallback;
    self.previewProfile = profile;
    self.failure = nil;
    self.rateFallback = nil;
    self.previewTimer = [NSTimer timerWithTimeInterval:15 target:self
                                             selector:@selector(cancelPreview:) userInfo:nil repeats:NO];
    [NSRunLoop.mainRunLoop addTimer:self.previewTimer forMode:NSRunLoopCommonModes];
    [self stopMirror];
    if (![self applyMode:profileMode(profile) onDisplay:display]) {
        [self fail:@"Không áp dụng được mode đã chọn." notify:YES];
        return;
    }
    if ([self wantsHiDPI]) [self startForMonitor:display notify:YES];
    else {
        [self updateLab];
        [self showPreview];
    }
}

- (void)showPreview {
    if (!self.previewProfile || self.previewPanel) return;
    NSPanel *panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 416, 146)
                                                styleMask:NSWindowStyleMaskTitled
                                                  backing:NSBackingStoreBuffered defer:NO];
    panel.title = @"Xem trước cấu hình màn hình";
    panel.hidesOnDeactivate = NO;
    panel.animationBehavior = NSWindowAnimationBehaviorNone;
    panel.releasedWhenClosed = NO;
    panel.level = NSFloatingWindowLevel;
    NSTextField *mode = [NSTextField labelWithString:modeTitle(profileMode([self profile]))];
    if ([self wantsHiDPI])
        mode.stringValue = [mode.stringValue stringByAppendingFormat:@" · HiDPI 2x @ %u Hz", self.sourceRate];
    mode.frame = NSMakeRect(20, 101, 376, 23);
    mode.font = [NSFont boldSystemFontOfSize:0];
    [panel.contentView addSubview:mode];
    NSTextField *hint = [NSTextField wrappingLabelWithString:
        @"Cấu hình sẽ tự hoàn tác nếu bạn không xác nhận trong vòng 15 giây kể từ lúc bắt đầu thử."];
    hint.frame = NSMakeRect(20, 53, 376, 44);
    [panel.contentView addSubview:hint];
    NSButton *cancel = [NSButton buttonWithTitle:@"Hoàn tác" target:self action:@selector(cancelPreview:)];
    cancel.frame = NSMakeRect(147, 13, 110, 32);
    cancel.keyEquivalent = @"\e";
    [panel.contentView addSubview:cancel];
    NSButton *keep = [NSButton buttonWithTitle:@"Giữ thay đổi" target:self action:@selector(keepPreview:)];
    keep.frame = NSMakeRect(260, 13, 136, 32);
    [panel.contentView addSubview:keep];
    NSScreen *screen = NSScreen.mainScreen;
    for (NSScreen *candidate in NSScreen.screens) {
        if (!CGDisplayIsBuiltin([candidate.deviceDescription[@"NSScreenNumber"] unsignedIntValue])) continue;
        screen = candidate;
        break;
    }
    if (screen) {
        CGRect bounds = screen.visibleFrame;
        [panel setFrameOrigin:NSMakePoint(CGRectGetMidX(bounds) - NSWidth(panel.frame) / 2,
                                          CGRectGetMidY(bounds) - NSHeight(panel.frame) / 2)];
    }
    self.previewPanel = panel;
    // Show on the built-in screen without taking keyboard focus from another app.
    [panel orderFrontRegardless];
}

- (void)clearPreview {
    [self.previewTimer invalidate];
    self.previewTimer = nil;
    [self.previewPanel close];
    self.previewPanel = nil;
    self.previewProfile = nil;
    self.previewPreviousFallback = nil;
}

- (void)keepPreview:(id)sender {
    if (!self.previewProfile || !self.previewPanel || self.starting) return;
    CGDirectDisplayID display = [self selectedMonitor];
    BOOL valid = display && ([self wantsHiDPI] ? display == self.monitor && [self mirrorIsCorrect]
        : !CGDisplayIsInMirrorSet(display) && modeMatches(currentMode(display), profileMode([self profile])));
    if (!valid) {
        [self cancelPreview:nil];
        return;
    }
    [self saveProfile:self.previewProfile];
    [self clearPreview];
    self.restoreMode = (WindowServerMode){0};
}

- (void)restorePreviousMode:(CGDirectDisplayID)display {
    if (!self.restoreMode.width || !display || self.sleeping || CGDisplayIsAsleep(display) ||
        CGDisplayIsInMirrorSet(display)) return;
    WindowServerMode previous = self.restoreMode;
    self.restoreMode = (WindowServerMode){0};
    if (![self applyMode:previous onDisplay:display])
        NSLog(@"Không khôi phục được mode trước khi xem thử: %@", modeTitle(previous));
}

- (void)rollbackPreview {
    NSString *previousFallback = self.previewPreviousFallback;
    [self clearPreview];
    self.failure = nil;
    self.rateFallback = previousFallback;
    [self stopMirror];
    [self restorePreviousMode:[self selectedMonitor]];
}

- (void)cancelPreview:(id)sender {
    if (!self.previewProfile) return;
    [self rollbackPreview];
    [self scheduleRecovery];
}

- (void)rescue:(id)sender {
    if (!self.selected) return;
    BOOL previewing = self.previewProfile != nil;
    if (previewing) [self clearPreview];
    [self setWantsHiDPI:NO];
    self.failure = nil;
    self.rateFallback = nil;
    [self stopMirror];
    [self restorePreviousMode:[self selectedMonitor]];
}

- (void)updateIcon {
    BOOL enabled = self.virtualDisplay && !self.starting;
    NSString *label = enabled ? @"HiDPI 1080 — đang bật 2x" : @"HiDPI 1080 — đang tắt";
    if (self.starting) label = @"HiDPI 1080 — đang chuyển chế độ";
    else if ([self wantsHiDPI] && !enabled) label = self.failure ?: @"HiDPI 1080 — đang chờ màn hình";
    NSStatusBarButton *button = self.statusItem.button;
    if (!button.image || self.iconShowsHiDPI != enabled) {
        button.image = [NSImage imageWithSystemSymbolName:enabled ? @"display.2" : @"display"
                                accessibilityDescription:nil];
        self.iconShowsHiDPI = enabled;
    }
    if ([button.toolTip isEqualToString:label]) return;
    button.toolTip = label;
    [button setAccessibilityLabel:label];
}

- (void)chooseSourceRate:(NSMenuItem *)sender {
    if (self.starting || self.previewProfile || ![self profile]) return;
    NSInteger rate = sender.tag;
    if (rate == [self sourceRatePolicy] && !self.rateFallback && !self.failure) return;
    NSMutableDictionary *profile = [[self profile] mutableCopy];
    profile[@"SourceRate"] = @(rate);
    [profile removeObjectForKey:@"ReducedRefresh"];
    CGDirectDisplayID monitor = [self selectedMonitor];
    uint16_t requestedRate = rate == automaticRate ? self.energy.automaticRate : (uint16_t)rate;
    if (monitor && [self wantsHiDPI] &&
        (!self.virtualDisplay || self.sourceRate != requestedRate)) {
        [self beginPreview:profile onDisplay:monitor];
        return;
    }
    [self saveProfile:profile];
    self.failure = nil;
    self.rateFallback = nil;
}

- (void)failActivation:(NSString *)message {
    BOOL notify = self.reportFailure;
    if (!self.previewProfile && self.sourceRate == 100 && [self selectedMonitor] == self.monitor) {
        CGDirectDisplayID monitor = self.monitor;
        // Retry once with the known-good rate if WindowServer rejects 100 Hz.
        self.rateFallback = message;
        [self stopMirror];
        NSLog(@"%@ Thử lại ở 60 Hz.", message);
        [self startForMonitor:monitor notify:notify];
        return;
    }
    [self fail:message notify:notify];
}

- (void)fail:(NSString *)message notify:(BOOL)notify {
    BOOL previewing = self.previewProfile != nil;
    if (previewing) {
        [self cancelPreview:nil];
        message = [message stringByAppendingString:@" Đã hoàn tác bản xem trước."];
    } else {
        self.failure = message;
        [self stopMirror];
    }
    NSLog(@"%@", message);
    if (!notify) return;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"HiDPI 1080";
    alert.informativeText = message;
    [NSApp activate];
    [alert runModal];
}

- (void)toggle:(id)sender {
    if (self.starting || self.previewProfile || self.sleeping || !self.selected) return;
    if ([self wantsHiDPI] && !self.failure) {
        [self disable:nil];
        return;
    }
    CGDirectDisplayID monitor = [self selectedMonitor];
    if (!monitor || ![self profile][@"Width"]) return;
    self.failure = nil;
    self.rateFallback = nil;
    [self setWantsHiDPI:YES];
    [self startForMonitor:monitor notify:YES];
}

- (void)disable:(id)sender {
    if (self.starting || self.previewProfile) return;
    [self setWantsHiDPI:NO];
    self.failure = nil;
    [self stopMirror];
    [self applyProfileAt1x];
}

- (void)applyProfileAt1x {
    CGDirectDisplayID monitor = [self selectedMonitor];
    if (!monitor || CGDisplayIsInMirrorSet(monitor)) return;
    WindowServerMode requested = profileMode([self profile]);
    if (supportedSize(requested) && ![self applyMode:requested onDisplay:monitor])
        [self fail:@"Không chọn được chế độ 1x đã lưu." notify:YES];
    [self updateLab];
}

- (void)startForMonitor:(CGDirectDisplayID)monitor notify:(BOOL)notify {
    if (self.sleeping || self.terminating || self.virtualDisplay || CGDisplayIsAsleep(monitor)) return;
    if (CGDisplayIsInMirrorSet(monitor)) {
        [self fail:@"Hãy tắt chế độ phản chiếu hiện tại trước." notify:notify];
        return;
    }
    WindowServerMode requested = profileMode([self profile]);
    WindowServerMode original = currentMode(monitor);
    if (!original.width || !supportedSize(requested) || !findMode(monitor, requested).width) {
        [self fail:@"Màn hình không còn cung cấp mode 1x đã lưu. Hãy chọn mode khác trong hồ sơ." notify:notify];
        return;
    }
    [self modesForDisplay:monitor];
    self.originalMode = original;
    self.requested = requested;
    self.sourceRate = [self effectiveSourceRate];
    self.monitor = monitor;
    self.starting = YES;
    self.reportFailure = notify;
    NSUInteger activation = ++self.activation;
    self.virtualDisplay = createVirtualDisplay(monitor, requested, self.selected, self.sourceRate);
    if (!self.virtualDisplay.displayID) {
        [self failActivation:@"macOS không tạo được màn hình ảo cho chế độ này."];
        return;
    }
    [self updateIcon];
    // Allow WindowServer to publish the virtual display's modes.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (self.activation == activation && !self.sleeping) [self startMirror];
    });
}

- (void)startMirror {
    if ([self selectedMonitor] != self.monitor) {
        [self stopMirror];
        return;
    }
    CGDirectDisplayID source = self.virtualDisplay.displayID;
    WindowServerMode render = self.requested;
    render.scale = 2;
    render.refreshRate = self.sourceRate;
    CGError error = kCGErrorSuccess;
    if (!modeMatches(currentMode(source), render)) {
        error = kCGErrorFailure;
        for (id candidate in displayModes(source)) {
            CGDisplayModeRef mode = (__bridge CGDisplayModeRef)candidate;
            if (!matchesRenderMode(mode, self.requested) ||
                fabs(CGDisplayModeGetRefreshRate(mode) - self.sourceRate) > 0.5) continue;
            error = configure(source, mode, NO, 0);
            break;
        }
    }
    if (error == kCGErrorSuccess) error = configure(self.monitor, NULL, YES, source);
    if (error != kCGErrorSuccess) {
        [self failActivation:[NSString stringWithFormat:@"Không thiết lập được phản chiếu 2x (%d).", error]];
        return;
    }
    NSUInteger activation = self.activation;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (self.activation == activation && !self.sleeping) [self fitMonitor];
    });
}

- (BOOL)mirrorIsCorrect {
    CGDirectDisplayID source = self.virtualDisplay.displayID;
    if (!source || CGDisplayMirrorsDisplay(self.monitor) != source) return NO;
    WindowServerMode render = self.requested;
    render.scale = 2;
    render.refreshRate = self.sourceRate;
    return modeMatches(currentMode(source), render) &&
        modeMatches(currentMode(self.monitor), self.requested);
}

- (void)fitMonitor {
    CGDirectDisplayID monitor = self.monitor;
    if ([self selectedMonitor] != monitor) {
        [self stopMirror];
        return;
    }
    if (!modeMatches(currentMode(monitor), self.requested)) {
        WindowServerMode mode = findMode(monitor, self.requested);
        if (mode.width) setWindowServerMode(monitor, mode);
    }
    if (![self mirrorIsCorrect]) {
        [self failActivation:@"macOS không giữ được nguồn 2x và mode đầu ra đã chọn."];
        return;
    }
    self.starting = NO;
    [self updateIcon];
    [self updateLab];
    if (self.previewProfile) [self showPreview];
    if (self.sourceRate != [self effectiveSourceRate]) [self scheduleRecovery];
}

- (void)stopMirror {
    self.activation++;
    self.starting = NO;
    CGDirectDisplayID monitor = self.monitor;
    CGDirectDisplayID source = self.virtualDisplay.displayID;
    BOOL connected = source && [self selectedMonitor] == monitor && !self.sleeping &&
        !CGDisplayIsAsleep(monitor);
    if (connected && CGDisplayMirrorsDisplay(monitor) == source)
        configure(monitor, NULL, YES, 0);
    self.virtualDisplay = nil;
    if (connected && !CGDisplayIsInMirrorSet(monitor) &&
        !modeMatches(currentMode(monitor), self.originalMode)) {
        WindowServerMode mode = findMode(monitor, self.originalMode);
        if (mode.width) setWindowServerMode(monitor, mode);
    }
    self.originalMode = (WindowServerMode){0};
    self.monitor = 0;
    [self updateIcon];
    [self updateLab];
}

- (void)scheduleRecovery {
    if (self.sleeping || self.terminating) return;
    if (self.selected && ![self wantsHiDPI] && !self.previewProfile && !self.restoreMode.width) return;
    if (self.recoveryTimer) {
        self.recoveryTimer.fireDate = [NSDate dateWithTimeIntervalSinceNow:0.8];
        return;
    }
    self.recoveryTimer = [NSTimer scheduledTimerWithTimeInterval:0.8 target:self
                                                        selector:@selector(recover:) userInfo:nil repeats:NO];
    self.recoveryTimer.tolerance = 0.1;
}

- (void)displayChanged:(CGDirectDisplayID)display flags:(CGDisplayChangeSummaryFlags)flags {
    if (self.terminating) return;
    if (display == self.cachedModesDisplay && (flags & (kCGDisplayAddFlag | kCGDisplayRemoveFlag)))
        self.availableModes = nil;
    if ((flags & kCGDisplayRemoveFlag) && display == self.monitor) [self stopMirror];
    if ((flags & kCGDisplayAddFlag) && display == [self selectedMonitor]) {
        self.failure = nil;
        self.rateFallback = nil;
    }
    if (self.starting) return;
    [self scheduleRecovery];
}

- (void)recover:(NSTimer *)timer {
    if (timer == self.recoveryTimer) self.recoveryTimer = nil;
    if (self.sleeping || self.terminating) return;
    [self selectDefaultDisplay];
    CGDirectDisplayID monitor = [self selectedMonitor];
    if (self.previewProfile) {
        if (!monitor || ([self wantsHiDPI] && !self.starting &&
            (self.sourceRate != [self effectiveSourceRate] || ![self mirrorIsCorrect])))
            [self cancelPreview:nil];
        return;
    }
    if (self.virtualDisplay && monitor != self.monitor) [self stopMirror];
    [self restorePreviousMode:monitor];
    if (!monitor) {
        self.failure = nil;
        self.rateFallback = nil;
    }
    if (monitor && !CGDisplayIsAsleep(monitor) && [self wantsHiDPI] && !self.failure && !self.starting) {
        if (self.virtualDisplay && (self.sourceRate != [self effectiveSourceRate] || ![self mirrorIsCorrect]))
            [self stopMirror];
        if (!self.virtualDisplay) [self startForMonitor:monitor notify:NO];
    }
    [self updateIcon];
    [self updateLab];
}

- (void)willSleep:(NSNotification *)notification {
    self.sleeping = YES;
    [self.recoveryTimer invalidate];
    self.recoveryTimer = nil;
    if (self.previewProfile) [self rollbackPreview];
    else if (self.starting) [self stopMirror];
}

- (void)didWake:(NSNotification *)notification {
    self.sleeping = NO;
    self.failure = nil;
    [self powerChanged];
    [self scheduleRecovery];
}

- (void)powerChanged {
    [self.energy refresh];
}

- (void)energyEnvironmentChanged:(NSNotification *)notification {
    dispatch_async(dispatch_get_main_queue(), ^{ if (!self.terminating) [self powerChanged]; });
}

- (void)energyRateChanged {
    if ([self sourceRatePolicy] != automaticRate || ![self wantsHiDPI]) return;
    if (self.previewProfile) {
        [self cancelPreview:nil];
        return;
    }
    self.failure = nil;
    self.rateFallback = nil;
    [self scheduleRecovery];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    self.terminating = YES;
    [self.recoveryTimer invalidate];
    [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:self];
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self.energy stop];
    [self.lab close];
    [self.ddc close];
    if (self.powerNotifications) {
        CFRunLoopSourceInvalidate(self.powerNotifications);
        CFRelease(self.powerNotifications);
        self.powerNotifications = NULL;
    }
    if (self.watchingDisplays)
        CGDisplayRemoveReconfigurationCallback(handleDisplayChange, (__bridge void *)self);
    if (self.hotKey) UnregisterEventHotKey(self.hotKey);
    if (self.rescueHotKey) UnregisterEventHotKey(self.rescueHotKey);
    if (self.keyHandler) RemoveEventHandler(self.keyHandler);
    if (self.previewProfile) [self rollbackPreview];
    else [self stopMirror];
}
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        BOOL list = argc == 2 && strcmp(argv[1], "--list") == 0;
        BOOL status = argc == 2 && strcmp(argv[1], "--status") == 0;
        if (list || status) {
            NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
            NSDictionary *connected = externalDisplays();
            NSString *selected = [defaults stringForKey:selectedProfileKey];
            CGDirectDisplayID monitor = selected ? [connected[selected] unsignedIntValue]
                : connected.count == 1 ? [connected.allValues.firstObject unsignedIntValue] : 0;
            if (!monitor) {
                fprintf(stderr, "Hãy kết nối và chọn màn hình ngoài trong menu HiDPI 1080.\n");
                return 1;
            }
            if (status) {
                NSString *name = selected ? [defaults dictionaryForKey:profilesKey][selected][@"Name"] : nil;
                printMode((name ?: displayName(monitor)).UTF8String, currentMode(monitor));
                CGDirectDisplayID source = CGDisplayMirrorsDisplay(monitor);
                if (source) printMode("Nguồn mirror", currentMode(source));
                else puts("Mirror: tắt");
                return 0;
            }
            int count = modeCount(monitor);
            for (int index = 0; index < count; index++) {
                WindowServerMode mode = modeAt(monitor, index);
                printf("%ux%u %.0fx @ %u Hz\n", mode.width, mode.height, mode.scale, mode.refreshRate);
            }
            return 0;
        }
        NSApplication *app = NSApplication.sharedApplication;
        app.activationPolicy = NSApplicationActivationPolicyAccessory;
        DisplayApp *delegate = [[DisplayApp alloc] init];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
