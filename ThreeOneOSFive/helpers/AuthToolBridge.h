#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface AuthToolResult : NSObject
@property (nonatomic, copy, readonly) NSString *key;
@property (nonatomic, copy, readonly) NSString *udid;
@property (nonatomic, copy, readonly) NSString *packageName;
@property (nonatomic, copy, readonly) NSString *expiredAt;
@property (nonatomic, copy, readonly) NSString *expiredAtLocal;
@property (nonatomic, copy, readonly) NSString *deviceModel;
@property (nonatomic, assign, readonly) BOOL isActivated;
@end

@interface AuthToolBridge : NSObject
+ (void)authenticateWithKey:(NSString *)licenseKey
                      token:(NSString *)token
                   language:(NSString *)language
                 completion:(void (^)(AuthToolResult * _Nullable result, NSError * _Nullable error))completion;
@end

NS_ASSUME_NONNULL_END
