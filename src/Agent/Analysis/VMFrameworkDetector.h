#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 运行时框架指纹探测错误域。
extern NSString *const VMFrameworkDetectorErrorDomain;

typedef NS_ENUM(NSInteger, VMFrameworkDetectorErrorCode) {
  VMFrameworkDetectorErrorNotAttached = 1,
  VMFrameworkDetectorErrorEngineFailure = 2,
};

/// 基于加载模块名/路径识别目标 App 运行时框架（只读；不扫描/修改目标内存）。
/// 明确排除系统路径的 JavaScriptCore，避免误报为业务 Lua/JS 运行时。
@interface VMFrameworkDetector : NSObject

+ (nullable NSDictionary *)detectWithError:(NSError **)err;

@end

NS_ASSUME_NONNULL_END
