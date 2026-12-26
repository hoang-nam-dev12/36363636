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

static NSDictionary * _Nullable AuthToolParseJSON(const char * _Nullable cStr) {
    if (cStr == NULL) { return nil; }
    NSString *str = [NSString stringWithUTF8String:cStr];
    if (str.length == 0) { return nil; }
    NSData *data = [str dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) { return nil; }
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [obj isKindOfClass:[NSDictionary class]] ? (NSDictionary *)obj : nil;
}

static NSString *AuthToolPickString(NSDictionary * _Nullable dict, NSArray<NSString *> *keys) {
    if (!dict) { return @""; }
    for (NSString *key in keys) {
        id value = dict[key];
        if ([value isKindOfClass:[NSString class]]) {
            NSString *trimmed = [(NSString *)value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (trimmed.length > 0) { return trimmed; }
        } else if ([value isKindOfClass:[NSNumber class]]) {
            return [(NSNumber *)value stringValue];
        }
    }
    return @"";
}

static NSError *AuthToolMakeError(NSInteger code, const char * _Nullable errJson, NSString *fallback) {
    NSDictionary *dict = AuthToolParseJSON(errJson);
    NSString *message = AuthToolPickString(dict, @[@"message", @"msg", @"error", @"detail", @"description"]);
    if (message.length == 0) {
        NSString *raw = AuthToolSafeString(errJson);
        message = raw.length > 0 ? raw : fallback;
    }
    return [NSError errorWithDomain:@"com.authtool.bridge"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

@implementation AuthToolBridge

+ (void)authenticateWithKey:(NSString *)licenseKey
                      token:(NSString *)token
                   language:(NSString *)language
                 completion:(void (^)(AuthToolResult * _Nullable, NSError * _Nullable))completion {
    NSString *cleanKey = [licenseKey stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *cleanToken = [token stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *cleanLang = language.length > 0 ? language : @"vi";

    if (cleanToken.length == 0 || [cleanToken isEqualToString:@"YOUR_AUTHTOOL_TOKEN"]) {
        NSError *err = [NSError errorWithDomain:@"com.authtool.bridge"
                                           code:1001
                                       userInfo:@{NSLocalizedDescriptionKey: @"Chưa cấu hình AuthToolToken trong Info.plist."}];
        completion(nil, err);
        return;
    }

    if (cleanKey.length == 0) {
        NSError *err = [NSError errorWithDomain:@"com.authtool.bridge"
                                           code:1002
                                       userInfo:@{NSLocalizedDescriptionKey: @"Hãy nhập Key kích hoạt."}];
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

        void (^performLogin)(void) = ^{
            apiclient_on_login([cleanKey UTF8String], ^(const char *json) {
                NSDictionary *dict = AuthToolParseJSON(json);

                AuthToolResult *result = [[AuthToolResult alloc] init];
                NSString *resolvedKey = AuthToolSafeString(apiclient_get_key());
                if (resolvedKey.length == 0) {
                    resolvedKey = AuthToolPickString(dict, @[@"key", @"license_key", @"licenseKey"]);
                }
                result.key = resolvedKey.length > 0 ? resolvedKey : cleanKey;

                NSString *udid = AuthToolSafeString(apiclient_get_udid());
                if (udid.length == 0) {
                    udid = AuthToolPickString(dict, @[@"udid", @"device_id", @"deviceId"]);
                }
                result.udid = udid;

                NSString *pkg = AuthToolSafeString(apiclient_get_package_name());
                if (pkg.length == 0) {
                    pkg = AuthToolPickString(dict, @[@"package_name", @"packageName", @"app_name", @"appName", @"name"]);
                }
                result.packageName = pkg;

                NSString *exp = AuthToolSafeString(apiclient_get_expired_at());
                if (exp.length == 0) {
                    exp = AuthToolPickString(dict, @[@"expired_at", @"expiredAt", @"expires_at", @"expiresAt", @"expiry"]);
                }
                result.expiredAt = exp;

                NSString *expLocal = AuthToolSafeString(apiclient_get_expired_at_local());
                if (expLocal.length == 0) {
                    expLocal = AuthToolPickString(dict, @[@"expired_at_local", @"expiredAtLocal"]);
                }
                result.expiredAtLocal = expLocal;

                NSString *model = AuthToolSafeString(apiclient_get_device_model());
                result.deviceModel = model;
                result.isActivated = apiclient_is_activated() || result.key.length > 0;

                finishOnce(result, nil);
            }, ^(const char *errJson) {
                NSError *err = AuthToolMakeError(1003, errJson, @"Xác thực key qua authtool.app thất bại.");
                finishOnce(nil, err);
            });
        };

        apiclient_set_token([cleanToken UTF8String]);
        apiclient_set_language([cleanLang UTF8String]);
        apiclient_hide_ui(true);
        apiclient_strict_mode(false);
        apiclient_silent_mode(true);

        // Load package configuration (including UDID/IDFV identifier mode) before login.
        apiclient_on_check_package(^(const char *pkgJson) {
            (void)pkgJson;
            dispatch_async(dispatch_get_main_queue(), ^{
                performLogin();
            });
        }, ^(const char *pkgErrJson) {
            NSError *err = AuthToolMakeError(1004, pkgErrJson, @"Không thể kiểm tra cấu hình gói trên authtool.app.");
            finishOnce(nil, err);
        });
    });
}

@end
