#import <Foundation/Foundation.h>

NSData *encodeProfiles(NSDictionary *profiles, NSError **error);
NSDictionary *decodeProfiles(NSData *data, NSError **error);
