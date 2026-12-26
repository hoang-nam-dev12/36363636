#import "AuthToolBridge.h"
#import "../API/APIClient.h"

@interface AuthToolResult ()
@property (nonatomic, copy, readwrite) NSString *key;
@property (nonatomic, copy, readwrite) NSString *udid;
@property (nonatomic, copy, readwrite) NSString *packageName;
@property (nonatomic, copy, readwrite) NSString *expiredAt;
@property (nonatomic, copy, readwrite) NSString *expiredAtLocal;
@property (nonatomic, copy, readwrite) NSString *deviceModel;
@property (nonatomic, assign, readwrite) BOOL isActivated;
@end

@implementation AuthToolResult
@end

static NSString *AuthToolSafeString(const char * _Nullable cStr) {
    if (cStr == NULL) { return @""; }
    NSString *value = [NSString stringWithUTF8String:cStr];
    return value ?: @"";
}

@implementation AuthToolBridge

+ (void)presentPaidFlowWithToken:(NSString *)token
                        language:(NSString *)language
                      completion:(void (^)(AuthToolResult * _Nullable, NSError * _Nullable))completion {
    NSString *cleanToken = [token stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *cleanLang = language.length > 0 ? language : @"vi";

    if (cleanToken.length == 0 || [cleanToken isEqualToString:@"YOUR_AUTHTOOL_TOKEN"]) {
        NSError *err = [NSError errorWithDomain:@"com.authtool.bridge"
                                           code:1001
                                       userInfo:@{NSLocalizedDescriptionKey: @"Chưa cấu hình AuthToolToken trong Info.plist."}];
        completion(nil, err);
        return;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        __block BOOL finished = NO;
        NSObject *lock = [[NSObject alloc] init];

        void (^finishOnce)(AuthToolResult * _Nullable, NSError * _Nullable) = ^(AuthToolResult * _Nullable res, NSError * _Nullable err) {
            @synchronized (lock) {
                if (finished) { return; }
                finished = YES;
            }
            completion(res, err);
        };

        apiclient_set_token([cleanToken UTF8String]);
        apiclient_set_language([cleanLang UTF8String]);
        // Keep the SDK-managed login UI and mobileconfig UDID guide active.
        apiclient_hide_ui(false);
        apiclient_strict_mode(false);
        apiclient_silent_mode(false);
        apiclient_show_udid_guide(true);

        apiclient_paid(^{
            dispatch_async(dispatch_get_main_queue(), ^{
                AuthToolResult *result = [[AuthToolResult alloc] init];
                result.key = AuthToolSafeString(apiclient_get_key());
                result.udid = AuthToolSafeString(apiclient_get_udid());
                result.packageName = AuthToolSafeString(apiclient_get_package_name());
                result.expiredAt = AuthToolSafeString(apiclient_get_expired_at());
                result.expiredAtLocal = AuthToolSafeString(apiclient_get_expired_at_local());
                result.deviceModel = AuthToolSafeString(apiclient_get_device_model());
                result.isActivated = apiclient_is_activated() || result.key.length > 0;
                finishOnce(result, nil);
            });
        });
    });
}

+ (BOOL)handleOpenURL:(NSURL *)url {
    if (!url || url.isFileURL) { return NO; }
    NSString *scheme = url.scheme.lowercaseString;
    if (![scheme isEqualToString:@"threeoneosfive"]) { return NO; }
    if ([url.host.lowercaseString isEqualToString:@"import"]) { return NO; }

    NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    for (NSURLQueryItem *item in components.queryItems) {
        if ([item.name.lowercaseString isEqualToString:@"udid"] && item.value.length > 0) {
            apiclient_set_udid([item.value UTF8String]);
            return YES;
        }
    }
    return YES;
}

@end
