#import "ProfileTransfer.h"

static BOOL isInteger(id value, NSInteger min, NSInteger max) {
    if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID())
        return NO;
    double number = [value doubleValue];
    return number >= min && number <= max && floor(number) == number;
}

static void profileError(NSError **error, NSString *message) {
    if (error) *error = [NSError errorWithDomain:@"HiDPIProfiles" code:1
                                       userInfo:@{NSLocalizedDescriptionKey:message}];
}

NSData *encodeProfiles(NSDictionary *profiles, NSError **error) {
    return [NSJSONSerialization dataWithJSONObject:@{@"version":@1, @"profiles":profiles}
                                           options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:error];
}

NSDictionary *decodeProfiles(NSData *data, NSError **error) {
    if (data.length > 128 * 1024) {
        profileError(error, @"Tệp hồ sơ vượt quá 128 KB.");
        return nil;
    }
    id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:error];
    if (!object) return nil;
    if (![object isKindOfClass:NSDictionary.class] || !isInteger(object[@"version"], 1, 1) ||
        ![object[@"profiles"] isKindOfClass:NSDictionary.class] || [object[@"profiles"] count] > 128) {
        profileError(error, @"Định dạng hồ sơ không được hỗ trợ.");
        return nil;
    }

    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    for (NSString *identifier in object[@"profiles"]) {
        NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:identifier];
        id profile = object[@"profiles"][identifier];
        if (!uuid || result[uuid.UUIDString] || ![profile isKindOfClass:NSDictionary.class]) {
            profileError(error, @"Hồ sơ chứa định danh màn hình không hợp lệ hoặc bị trùng.");
            return nil;
        }
        id name = profile[@"Name"];
        id enabled = profile[@"Enabled"];
        id rate = profile[@"SourceRate"] ?: @60;
        BOOL hasMode = profile[@"Width"] || profile[@"Height"] || profile[@"Hz"];
        if (![name isKindOfClass:NSString.class] || ![name length] || [name length] > 128 ||
            !enabled || CFGetTypeID((__bridge CFTypeRef)enabled) != CFBooleanGetTypeID() ||
            !isInteger(rate, 1, 100) || ![@[@1, @60, @100] containsObject:rate] ||
            (hasMode && (!isInteger(profile[@"Width"], 640, 3840) ||
                         !isInteger(profile[@"Height"], 480, 2160) || !isInteger(profile[@"Hz"], 1, 1000)))) {
            profileError(error, @"Hồ sơ chứa tên hoặc thông số màn hình không hợp lệ.");
            return nil;
        }
        NSMutableDictionary *validated = [@{@"Name":name, @"Enabled":@NO, @"SourceRate":rate} mutableCopy];
        if (hasMode) [validated addEntriesFromDictionary:@{
            @"Width":profile[@"Width"], @"Height":profile[@"Height"], @"Hz":profile[@"Hz"]}];
        result[uuid.UUIDString] = validated;
    }
    return result;
}
