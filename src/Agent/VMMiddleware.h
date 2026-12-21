#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString *const VMMiddlewareErrorDomain;

typedef NS_ENUM(NSInteger, VMMiddlewareErrorCode) {
  VMMiddlewareErrorRateLimited = 1,
};

/// 工具调用中间件：限流 + JSONL 审计。不含任何引擎逻辑。
@interface VMMiddleware : NSObject

+ (instancetype)shared;

@property (nonatomic, readonly) NSUInteger rateLimitPerSecond;

/// 当日审计文件路径（Application 沙盒内 VansonMod/Logs/agent-audit-YYYY-MM-DD.jsonl）。
@property (nonatomic, copy, readonly) NSString *auditLogPath;

/// 每个工具每秒最多 rateLimitPerSecond 次。
- (BOOL)allowTool:(NSString *)name error:(NSError **)err;

- (void)auditBegin:(NSString *)tool args:(nullable NSDictionary *)args;

- (void)auditEnd:(NSString *)tool
          result:(nullable id)result
           error:(nullable NSError *)error
      durationMs:(double)durationMs;

@end

NS_ASSUME_NONNULL_END
