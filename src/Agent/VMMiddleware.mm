#import "VMMiddleware.h"

#import "VMAuditLog.h"

NSString *const VMMiddlewareErrorDomain = @"com.vanson.mod.agent.middleware";

static const NSUInteger kVMDefaultRateLimit = 10;
static const NSUInteger kVMArgsSummaryCap = 512;

static NSString *VMTruncateText(NSString *text, NSUInteger cap) {
  if (text.length <= cap) return text;
  return [text substringToIndex:cap];
}

/// 只记录形状与规模，避免大结果把审计文件撑爆。
static NSString *VMAuditSummary(id value) {
  if (!value || value == [NSNull null]) return @"null";
  if ([value isKindOfClass:[NSDictionary class]]) {
    NSDictionary *dict = (NSDictionary *)value;
    NSArray *keys = [dict.allKeys sortedArrayUsingSelector:@selector(compare:)];
    NSString *text = [NSString stringWithFormat:@"dict(%lu){%@}",
                                                (unsigned long)dict.count,
                                                [keys componentsJoinedByString:@","]];
    return VMTruncateText(text, kVMArgsSummaryCap);
  }
  if ([value isKindOfClass:[NSArray class]]) {
    return [NSString stringWithFormat:@"array(%lu)", (unsigned long)[(NSArray *)value count]];
  }
  return VMTruncateText([value description] ?: @"", kVMArgsSummaryCap);
}

static NSString *VMReportHandleFromResult(id result) {
  if (![result isKindOfClass:[NSDictionary class]]) return nil;
  id handle = ((NSDictionary *)result)[@"handle"];
  return [handle isKindOfClass:[NSString class]] ? handle : nil;
}

@implementation VMMiddleware {
  NSLock *_rateLock;
  NSMutableDictionary<NSString *, NSMutableArray<NSNumber *> *> *_stamps;
}

+ (instancetype)shared {
  static VMMiddleware *instance;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    instance = [[VMMiddleware alloc] init];
  });
  return instance;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _rateLock = [[NSLock alloc] init];
    _stamps = [NSMutableDictionary dictionary];
  }
  return self;
}

- (NSUInteger)rateLimitPerSecond {
  return kVMDefaultRateLimit;
}

#pragma mark - RateLimit

- (BOOL)allowTool:(NSString *)name error:(NSError **)err {
  NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
  NSString *key = name ?: @"";
  [_rateLock lock];
  NSMutableArray<NSNumber *> *stamps = _stamps[key];
  if (!stamps) {
    stamps = [NSMutableArray array];
    _stamps[key] = stamps;
  }
  while (stamps.count > 0 && now - stamps.firstObject.doubleValue >= 1.0) {
    [stamps removeObjectAtIndex:0];
  }
  BOOL allowed = stamps.count < kVMDefaultRateLimit;
  if (allowed) [stamps addObject:@(now)];
  [_rateLock unlock];
  if (!allowed && err) {
    *err = [NSError errorWithDomain:VMMiddlewareErrorDomain
                               code:VMMiddlewareErrorRateLimited
                           userInfo:@{NSLocalizedDescriptionKey :
                                        [NSString stringWithFormat:@"tool '%@' exceeded %lu calls/sec",
                                                                   key, (unsigned long)kVMDefaultRateLimit]}];
  }
  return allowed;
}

#pragma mark - Audit

- (NSString *)auditLogPath {
  return [VMAuditLog shared].currentLogPath;
}

- (void)auditBegin:(NSString *)tool args:(NSDictionary *)args {
  [[VMAuditLog shared] appendToolCall:tool args:args];
}

- (void)auditEnd:(NSString *)tool
          result:(id)result
           error:(NSError *)error
      durationMs:(double)durationMs {
  [[VMAuditLog shared] appendToolResult:tool
                                     ok:(error == nil)
                             durationMs:durationMs
                                summary:VMAuditSummary(result)
                           reportHandle:VMReportHandleFromResult(result)
                                  error:error];
}

@end
