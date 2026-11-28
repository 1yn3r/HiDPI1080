#import "SignedUpdate.h"
#import <Security/Security.h>

static NSString *signingTeam(SecStaticCodeRef code) {
    CFDictionaryRef info = NULL;
    if (SecCodeCopySigningInformation(code, kSecCSSigningInformation, &info) != errSecSuccess) return nil;
    NSDictionary *signing = CFBridgingRelease(info);
    return signing[(__bridge NSString *)kSecCodeInfoTeamIdentifier];
}

NSString *verifiedUpdateVersion(NSURL *installedApp, NSURL *candidateApp, NSError **error) {
    SecStaticCodeRef installed = NULL;
    SecStaticCodeRef candidate = NULL;
    SecRequirementRef requirement = NULL;
    NSString *version = nil;
    NSString *failure = nil;
    do {
        if (SecStaticCodeCreateWithPath((__bridge CFURLRef)installedApp, kSecCSDefaultFlags, &installed) != errSecSuccess ||
            !signingTeam(installed).length) {
            failure = @"Bản cài hiện tại không có Team ID. Tính năng này cần bản phát hành ký bằng Developer ID.";
            break;
        }
        if (SecCodeCopyDesignatedRequirement(installed, kSecCSDefaultFlags, &requirement) != errSecSuccess ||
            SecStaticCodeCreateWithPath((__bridge CFURLRef)candidateApp, kSecCSDefaultFlags, &candidate) != errSecSuccess ||
            SecStaticCodeCheckValidity(candidate, kSecCSStrictValidate | kSecCSCheckAllArchitectures |
                                       kSecCSCheckNestedCode, requirement) != errSecSuccess ||
            ![signingTeam(installed) isEqualToString:signingTeam(candidate)]) {
            failure = @"Gói cập nhật bị thay đổi hoặc không có cùng chữ ký với bản cài hiện tại.";
            break;
        }
        NSBundle *installedBundle = [NSBundle bundleWithURL:installedApp];
        NSBundle *candidateBundle = [NSBundle bundleWithURL:candidateApp];
        NSString *before = [installedBundle objectForInfoDictionaryKey:@"CFBundleVersion"];
        NSString *after = [candidateBundle objectForInfoDictionaryKey:@"CFBundleVersion"];
        if (![installedBundle.bundleIdentifier isEqualToString:candidateBundle.bundleIdentifier] ||
            !before.length || !after.length || [after compare:before options:NSNumericSearch] != NSOrderedDescending) {
            failure = @"Gói ứng dụng này không phải bản mới hơn của HiDPI 1080.";
            break;
        }
        version = [candidateBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: after;
    } while (0);
    if (requirement) CFRelease(requirement);
    if (candidate) CFRelease(candidate);
    if (installed) CFRelease(installed);
    if (failure && error)
        *error = [NSError errorWithDomain:@"HiDPISignedUpdate" code:1 userInfo:@{NSLocalizedDescriptionKey:failure}];
    return version;
}
