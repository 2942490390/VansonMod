#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString *const VMKeychainErrorDomain;

typedef NS_ENUM(NSInteger, VMKeychainErrorCode) {
  VMKeychainErrorQueryFailed = 1,
  VMKeychainErrorWriteFailed = 2,
  VMKeychainErrorDeleteFailed = 3,
};

/// Keychain 最小封装：只支持 generic password 字符串读写，AccessGroup 留空（单应用）。
@interface VMKeychainHelper : NSObject

+ (nullable NSString *)stringForKey:(NSString *)key
                            service:(NSString *)service
                              error:(NSError * _Nullable * _Nullable)err;

+ (BOOL)setString:(NSString *)value
           forKey:(NSString *)key
          service:(NSString *)service
            error:(NSError * _Nullable * _Nullable)err;

+ (BOOL)deleteItemWithKey:(NSString *)key
                  service:(NSString *)service
                    error:(NSError * _Nullable * _Nullable)err;

@end

NS_ASSUME_NONNULL_END
