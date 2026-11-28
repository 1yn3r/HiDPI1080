#import "DDCPanel.h"
#import <signal.h>

static NSArray<NSString *> *controls(void) {
    return @[@"luminance", @"contrast", @"volume", @"input"];
}

static NSString *runDDC(NSString *identifier, NSString *command, NSString *control,
                       NSNumber *value, NSString **errorMessage) {
    NSURL *helper = [NSBundle.mainBundle URLForAuxiliaryExecutable:@"m1ddc"];
    if (!helper) {
        if (errorMessage) *errorMessage = @"Không tìm thấy công cụ DDC đi kèm.";
        return nil;
    }
    NSTask *task = [[NSTask alloc] init];
    NSPipe *pipe = [NSPipe pipe];
    NSMutableArray *arguments = [@[@"--read-wait", @"80", @"display", identifier, command, control] mutableCopy];
    if (value) [arguments addObject:value.stringValue];
    task.executableURL = helper;
    task.arguments = arguments;
    task.standardOutput = pipe;
    task.standardError = pipe;
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    task.terminationHandler = ^(NSTask *completed) {
        (void)completed;
        dispatch_semaphore_signal(finished);
    };
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) {
        if (errorMessage) *errorMessage = error.localizedDescription;
        return nil;
    }
    // Each command prints only a value or a short error. The timeout also
    // covers a stalled display driver; it never blocks AppKit's main thread.
    if (dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC))) {
        if (task.running) kill(task.processIdentifier, SIGKILL);
        if (errorMessage) *errorMessage = @"Màn không trả lời đúng hạn.";
        return nil;
    }
    NSData *data = pipe.fileHandleForReading.readDataToEndOfFile;
    NSString *output = [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (task.terminationStatus != 0) {
        if (errorMessage) *errorMessage = output.length ? output : @"Màn không chấp nhận lệnh DDC.";
        return nil;
    }
    return output;
}

static NSNumber *readValue(NSString *identifier, NSString *command, NSString *control) {
    NSString *output = runDDC(identifier, command, control, nil, nil);
    if (!output.length) return nil;
    NSScanner *scanner = [NSScanner scannerWithString:output];
    NSInteger value = 0;
    return [scanner scanInteger:&value] && scanner.isAtEnd && value >= 0 && value <= UINT16_MAX
        ? @(value) : nil;
}

@interface DDCPanel ()
@property (copy) NSString *identifier;
@property (strong) NSArray<NSTextField *> *fields;
@property (strong) NSArray<NSButton *> *applyButtons;
@property (strong) NSPopUpButton *inputs;
@property (strong) NSTextField *statusLabel;
@property (strong) NSButton *refreshButton;
@property (copy) NSDictionary<NSString *, NSNumber *> *maxima;
@property BOOL busy;
@property dispatch_queue_t worker;
@end

@implementation DDCPanel

- (instancetype)initWithDisplay:(NSString *)identifier name:(NSString *)name {
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 485, 260)
                                                   styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                     backing:NSBackingStoreBuffered defer:NO];
    self = [super initWithWindow:window];
    if (!self) return nil;
    self.identifier = identifier;
    self.worker = dispatch_queue_create("local.lyner.hidpi1080.ddc", DISPATCH_QUEUE_SERIAL);
    window.title = [@"Điều khiển màn hình — " stringByAppendingString:name];
    window.releasedWhenClosed = NO;
    NSArray *titles = @[@"Độ sáng", @"Tương phản", @"Âm lượng", @"Đầu vào"];
    NSMutableArray *fields = [NSMutableArray array];
    NSMutableArray *buttons = [NSMutableArray array];
    for (NSUInteger index = 0; index < titles.count; index++) {
        CGFloat y = 206 - 38 * index;
        NSTextField *label = [NSTextField labelWithString:titles[index]];
        label.frame = NSMakeRect(20, y, 115, 24);
        [window.contentView addSubview:label];
        if (index < 3) {
            NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(145, y, 174, 24)];
            [fields addObject:field];
            [window.contentView addSubview:field];
        } else {
            self.inputs = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(145, y, 174, 24) pullsDown:NO];
            [window.contentView addSubview:self.inputs];
        }
        NSButton *apply = [NSButton buttonWithTitle:@"Áp dụng" target:self action:@selector(apply:)];
        apply.tag = index;
        apply.frame = NSMakeRect(330, y - 3, 130, 30);
        [buttons addObject:apply];
        [window.contentView addSubview:apply];
    }
    self.fields = fields;
    self.applyButtons = buttons;
    self.statusLabel = [NSTextField wrappingLabelWithString:@""];
    self.statusLabel.frame = NSMakeRect(20, 10, 325, 53);
    [window.contentView addSubview:self.statusLabel];
    self.refreshButton = [NSButton buttonWithTitle:@"Đọc lại" target:self action:@selector(refresh:)];
    self.refreshButton.frame = NSMakeRect(345, 15, 115, 30);
    [window.contentView addSubview:self.refreshButton];
    [window center];
    return self;
}

- (void)updateControls {
    for (NSUInteger index = 0; index < controls().count; index++) {
        BOOL enabled = !self.busy && self.maxima[controls()[index]] != nil;
        self.applyButtons[index].enabled = enabled;
        if (index < self.fields.count) self.fields[index].enabled = enabled;
        else self.inputs.enabled = enabled;
    }
    self.refreshButton.enabled = !self.busy;
}

- (void)refresh:(id)sender {
    if (self.busy) return;
    self.busy = YES;
    self.statusLabel.stringValue = @"Đang đọc phản hồi DDC/CI…";
    [self updateControls];
    NSString *identifier = self.identifier;
    dispatch_async(self.worker, ^{
        NSMutableDictionary *values = [NSMutableDictionary dictionary];
        NSMutableDictionary *maxima = [NSMutableDictionary dictionary];
        for (NSString *control in controls()) {
            NSNumber *value = readValue(identifier, @"get", control);
            if (!value) continue;
            values[control] = value;
            NSNumber *max = [control isEqualToString:@"input"] ? @255 : readValue(identifier, @"max", control);
            if (max.integerValue > 0 && value.integerValue <= max.integerValue) maxima[control] = max;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [self showValues:values maxima:maxima]; });
    });
}

- (void)showValues:(NSDictionary *)values maxima:(NSDictionary *)maxima {
    self.maxima = maxima;
    for (NSUInteger index = 0; index < self.fields.count; index++) {
        NSString *control = controls()[index];
        self.fields[index].stringValue = [values[control] stringValue] ?: @"";
        self.fields[index].placeholderString = maxima[control]
            ? [NSString stringWithFormat:@"0–%@", maxima[control]] : @"Không có phản hồi";
        self.fields[index].toolTip = self.fields[index].placeholderString;
    }
    [self.inputs removeAllItems];
    NSArray *names = @[@"DisplayPort 1", @"DisplayPort 2", @"HDMI 1", @"HDMI 2", @"USB-C"];
    NSArray *codes = @[@15, @16, @17, @18, @27];
    for (NSUInteger i = 0; i < names.count; i++) {
        [self.inputs addItemWithTitle:names[i]];
        self.inputs.lastItem.tag = [codes[i] integerValue];
    }
    NSNumber *input = values[@"input"];
    if (input && ![self.inputs selectItemWithTag:input.integerValue]) {
        [self.inputs addItemWithTitle:[NSString stringWithFormat:@"Hiện tại (mã %@)", input]];
        self.inputs.lastItem.tag = input.integerValue;
        [self.inputs selectItem:self.inputs.lastItem];
    }
    self.busy = NO;
    [self updateControls];
    self.statusLabel.stringValue = maxima.count
        ? @"Chỉ các điều khiển được màn xác nhận mới bật. Đầu vào tùy theo cổng trên màn."
        : @"Không đọc được DDC/CI. Kiểm tra menu OSD, cáp hoặc hub; app chưa gửi lệnh ghi.";
}

- (void)apply:(NSButton *)sender {
    if (self.busy) return;
    NSUInteger index = (NSUInteger)sender.tag;
    NSString *control = controls()[index];
    NSNumber *max = self.maxima[control];
    if (!max) return;
    if (index < self.fields.count) {
        NSScanner *scanner = [NSScanner scannerWithString:self.fields[index].stringValue];
        NSInteger value = 0;
        if (![scanner scanInteger:&value] || !scanner.isAtEnd || value < 0 || value > max.integerValue) {
            self.statusLabel.stringValue = [NSString stringWithFormat:@"Nhập số nguyên từ 0 đến %@.", max];
            return;
        }
        [self writeValue:@(value) control:control field:self.fields[index]];
        return;
    }
    NSMenuItem *input = self.inputs.selectedItem;
    NSAlert *confirm = [[NSAlert alloc] init];
    confirm.messageText = [@"Chuyển màn sang " stringByAppendingString:input.title];
    confirm.informativeText = @"Màn có thể mất hình từ Mac. Nếu cần quay lại, chọn đầu vào cũ bằng nút trên màn.";
    [confirm addButtonWithTitle:@"Chuyển đầu vào"];
    [confirm addButtonWithTitle:@"Hủy"];
    [confirm beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response == NSAlertFirstButtonReturn) [self writeValue:@(input.tag) control:control field:nil];
    }];
}

- (void)writeValue:(NSNumber *)value control:(NSString *)control field:(NSTextField *)field {
    if (self.busy) return;
    self.busy = YES;
    [self updateControls];
    self.statusLabel.stringValue = @"Đang gửi lệnh DDC/CI…";
    NSString *identifier = self.identifier;
    dispatch_async(self.worker, ^{
        NSString *error = nil;
        BOOL sent = runDDC(identifier, @"set", control, value, &error) != nil;
        NSNumber *readback = sent ? readValue(identifier, @"get", control) : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            [self updateControls];
            if (readback && field) field.stringValue = readback.stringValue;
            if (!sent) self.statusLabel.stringValue = error ?: @"Không gửi được lệnh.";
            else if ([readback isEqualToNumber:value]) self.statusLabel.stringValue = @"Đã xác nhận trên màn.";
            else self.statusLabel.stringValue = @"Đã gửi lệnh nhưng màn chưa xác nhận giá trị mới.";
        });
    });
}
@end
